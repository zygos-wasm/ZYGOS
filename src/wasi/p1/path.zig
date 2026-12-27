const std = @import("std");
const builtin = @import("builtin");
const vm = @import("../../vm.zig");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const p1_types = @import("types.zig");
const fs_io = @import("fs_io.zig");
const Value = types.Value;
const Store = vm.Store;
const WasmError = errors.WasmError;
const WasiError = p1_types.WasiError;
const WasiFd = p1_types.WasiFd;
const WasiContext = p1_types.WasiContext;
const getMemory = fs_io.getMemory;
const getSafeRelativePath = fs_io.getSafeRelativePath;
const mapFileError = fs_io.mapFileError;
const syncRead = fs_io.syncRead;
const syncWrite = fs_io.syncWrite;
const decryptHostFile = fs_io.decryptHostFile;
const encryptHostFile = fs_io.encryptHostFile;

const RIGHTS_PATH_OPEN = p1_types.RIGHTS_PATH_OPEN;
const RIGHTS_PATH_CREATE_DIRECTORY = p1_types.RIGHTS_PATH_CREATE_DIRECTORY;
const RIGHTS_PATH_CREATE_FILE = p1_types.RIGHTS_PATH_CREATE_FILE;
const RIGHTS_FD_READ = p1_types.RIGHTS_FD_READ;
const RIGHTS_FD_WRITE = p1_types.RIGHTS_FD_WRITE;

/// Decide whether a symlink target would resolve outside the preopen.
/// Absolute targets are compared against the preopen's real path; relative
/// targets are walked against the depth of the directory that holds the
/// link, mirroring how the resolver itself treats both shapes.
fn symlinkTargetEscapes(base_abs_path: []const u8, raw_target: []const u8, current_depth: usize) bool {
    const is_abs_nt = raw_target.len >= 4 and
        std.mem.eql(u8, raw_target[0..4], "\\??\\");
    const is_abs_drive = raw_target.len >= 2 and raw_target[1] == ':';
    const is_abs_slash = raw_target.len > 0 and (raw_target[0] == '/' or raw_target[0] == '\\');

    if (is_abs_nt or is_abs_drive or is_abs_slash) {
        // Without the preopen's real path there is nothing to validate
        // against, so treat the target as escaping.
        if (base_abs_path.len == 0) return true;
        var abs = raw_target;
        if (is_abs_nt) abs = raw_target[4..];
        if (abs.len < base_abs_path.len) return true;
        if (abs.len > base_abs_path.len and abs[base_abs_path.len] != '/' and abs[base_abs_path.len] != '\\') {
            return true;
        }
        const prefix = abs[0..base_abs_path.len];
        const matches = if (comptime builtin.os.tag == .windows)
            std.ascii.eqlIgnoreCase(prefix, base_abs_path)
        else
            std.mem.eql(u8, prefix, base_abs_path);
        return !matches;
    }

    if (raw_target.len == 0) return true;

    var depth = current_depth;
    var it = std.mem.tokenizeAny(u8, raw_target, "/\\");
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, "..")) {
            if (depth == 0) return true;
            depth -= 1;
        } else if (!std.mem.eql(u8, comp, ".")) {
            depth += 1;
        }
    }
    return false;
}

fn openRelativePathSecurely(
    allocator: std.mem.Allocator,
    base_dir: std.Io.Dir,
    path_str: []const u8,
    is_directory: bool,
    create_file: bool,
    excl: bool,
    trunc: bool,
    right_read: bool,
    right_write: bool,
    follow_last_symlink: bool,
) !WasiFd {
    // Compute the real absolute path of the sandbox root once.
    // On Windows, readLink returns absolute NT paths; we need this to validate
    // that a symlink target falls inside the sandbox.
    var base_abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_abs_len: usize = base_dir.realPath(std.Options.debug_io, &base_abs_buf) catch 0;
    const base_abs_path: []const u8 = base_abs_buf[0..base_abs_len];

    // Work queue of path components remaining to resolve
    var work_queue = std.ArrayList([]const u8).empty;
    defer {
        for (work_queue.items) |item| {
            allocator.free(item);
        }
        work_queue.deinit(allocator);
    }

    // Tokenize initial path and populate the work queue
    var initial_it = std.mem.tokenizeAny(u8, path_str, "/\\");
    while (initial_it.next()) |comp| {
        if (std.mem.eql(u8, comp, ".") or comp.len == 0) continue;
        try work_queue.append(allocator, try allocator.dupe(u8, comp));
    }

    // Stack of components resolved so far, to track path depth/normalization
    var resolved_path = std.ArrayList([]const u8).empty;
    defer {
        for (resolved_path.items) |item| {
            allocator.free(item);
        }
        resolved_path.deinit(allocator);
    }

    var current_dir = base_dir;
    var current_dir_is_base = true;
    var symlink_deref_count: usize = 0;

    while (work_queue.items.len > 0) {
        const comp = work_queue.orderedRemove(0);
        defer allocator.free(comp);

        if (std.mem.eql(u8, comp, ".")) {
            continue;
        }

        if (std.mem.eql(u8, comp, "..")) {
            if (resolved_path.items.len == 0) {
                if (!current_dir_is_base) current_dir.close(std.Options.debug_io);
                return error.AccessDenied;
            }
            const popped = resolved_path.pop();
            if (popped) |p| {
                allocator.free(p);
            }

            // Re-open current_dir from base_dir to match new resolved_path
            if (!current_dir_is_base) {
                current_dir.close(std.Options.debug_io);
            }
            current_dir = base_dir;
            current_dir_is_base = true;

            for (resolved_path.items) |resolved_comp| {
                const next_dir = current_dir.openDir(std.Options.debug_io, resolved_comp, .{
                    .iterate = true,
                    .follow_symlinks = false,
                }) catch |err| {
                    if (!current_dir_is_base) current_dir.close(std.Options.debug_io);
                    return err;
                };
                if (!current_dir_is_base) {
                    current_dir.close(std.Options.debug_io);
                }
                current_dir = next_dir;
                current_dir_is_base = false;
            }
            continue;
        }

        const is_last = (work_queue.items.len == 0);

        // Check if component is a symlink
        var is_symlink = false;
        var link_target_buf: [2048]u8 = undefined;
        var link_target_len: usize = 0;

        if (!is_last or follow_last_symlink or create_file) {
            if (current_dir.readLink(std.Options.debug_io, comp, &link_target_buf)) |len| {
                is_symlink = true;
                link_target_len = len;
            } else |_| {}
        }

        if (is_symlink) {
            if (is_last and create_file and !follow_last_symlink) {
                // The creation branch below cannot promise the no-follow
                // behaviour the other branches get from openFile/openDir:
                // createFile has no follow_symlinks option and follows a
                // final symlink. Validate the inspected target instead: an
                // escaping target is denied like every other escape attempt,
                // and an inside target is refused the same way the other
                // branches refuse a final symlink the guest did not ask to
                // follow.
                const escapes = symlinkTargetEscapes(
                    base_abs_path,
                    link_target_buf[0..link_target_len],
                    resolved_path.items.len,
                );
                if (!current_dir_is_base) current_dir.close(std.Options.debug_io);
                return if (escapes) error.AccessDenied else error.SymLinkLoop;
            }
            symlink_deref_count += 1;
            if (symlink_deref_count > 40) {
                if (!current_dir_is_base) current_dir.close(std.Options.debug_io);
                return error.SymLinkLoop;
            }

            var raw_target = link_target_buf[0..link_target_len];

            // On Windows, readLink returns absolute NT paths like:
            //   \??\C:\path\to\target  or  C:\path\to\target
            // We must verify the target falls inside our sandbox root, then
            // extract the relative portion.
            const is_abs_nt = raw_target.len >= 4 and
                std.mem.eql(u8, raw_target[0..4], "\\??\\");
            const is_abs_drive = raw_target.len >= 2 and raw_target[1] == ':';
            const is_abs_slash = raw_target.len > 0 and (raw_target[0] == '/' or raw_target[0] == '\\');

            var effective_target: []const u8 = raw_target;

            if (is_abs_nt or is_abs_drive or is_abs_slash) {
                // Normalise: strip NT prefix \??\
                var abs = raw_target;
                if (is_abs_nt) abs = raw_target[4..];

                // Case-insensitive prefix check against sandbox root
                if (base_abs_path.len == 0) {
                    // Could not determine sandbox root — conservatively deny
                    if (!current_dir_is_base) current_dir.close(std.Options.debug_io);
                    return error.AccessDenied;
                }

                const matches = blk: {
                    if (abs.len < base_abs_path.len) break :blk false;
                    if (abs.len > base_abs_path.len and abs[base_abs_path.len] != '/' and abs[base_abs_path.len] != '\\') {
                        break :blk false;
                    }
                    const prefix = abs[0..base_abs_path.len];
                    if (comptime builtin.os.tag == .windows) {
                        break :blk std.ascii.eqlIgnoreCase(prefix, base_abs_path);
                    } else {
                        break :blk std.mem.eql(u8, prefix, base_abs_path);
                    }
                };

                if (!matches) {
                    if (!current_dir_is_base) current_dir.close(std.Options.debug_io);
                    return error.AccessDenied;
                }

                // Extract relative portion (skip the separator)
                var rel = abs[base_abs_path.len..];
                while (rel.len > 0 and (rel[0] == '/' or rel[0] == '\\')) {
                    rel = rel[1..];
                }

                if (rel.len == 0) {
                    // Symlink points at the sandbox root itself: reset path & current_dir to base_dir.
                    for (resolved_path.items) |p| allocator.free(p);
                    resolved_path.clearRetainingCapacity();
                    if (!current_dir_is_base) {
                        current_dir.close(std.Options.debug_io);
                        current_dir = base_dir;
                        current_dir_is_base = true;
                    }
                    continue;
                }

                // Replace raw_target with the relative portion; use buf space
                @memcpy(link_target_buf[0..rel.len], rel);
                link_target_len = rel.len;
                effective_target = link_target_buf[0..link_target_len];
            } else if (effective_target.len == 0) {
                if (!current_dir_is_base) current_dir.close(std.Options.debug_io);
                return error.AccessDenied;
            }

            // Tokenize the (now guaranteed relative) symlink target and
            // insert components at the FRONT of the work_queue
            var target_it = std.mem.tokenizeAny(u8, effective_target, "/\\");
            var temp_list = std.ArrayList([]const u8).empty;
            defer temp_list.deinit(allocator);
            var transferred: usize = 0;
            errdefer {
                for (temp_list.items[transferred..]) |item| {
                    allocator.free(item);
                }
            }

            while (target_it.next()) |target_comp| {
                if (std.mem.eql(u8, target_comp, ".") or target_comp.len == 0) continue;
                try temp_list.append(allocator, try allocator.dupe(u8, target_comp));
            }

            // Reset resolved_path to sandbox root and reopen directories from
            // the sandbox root, because the absolute target resets the traversal.
            if (is_abs_nt or is_abs_drive or is_abs_slash) {
                for (resolved_path.items) |p| allocator.free(p);
                resolved_path.clearRetainingCapacity();
                if (!current_dir_is_base) {
                    current_dir.close(std.Options.debug_io);
                    current_dir = base_dir;
                    current_dir_is_base = true;
                }
            }

            // Insert to front of work_queue in order
            for (temp_list.items, 0..) |item, idx| {
                try work_queue.insert(allocator, idx, item);
                transferred += 1;
            }
            temp_list.clearRetainingCapacity();
            continue;
        }

        // normal component
        if (is_last) {
            // Re-insert component to open below
            try work_queue.insert(allocator, 0, try allocator.dupe(u8, comp));
            break;
        } else {
            // Open intermediate directory
            const next_dir = current_dir.openDir(std.Options.debug_io, comp, .{
                .iterate = true,
                .follow_symlinks = false,
            }) catch |err| {
                if (!current_dir_is_base) current_dir.close(std.Options.debug_io);
                return err;
            };
            if (!current_dir_is_base) {
                current_dir.close(std.Options.debug_io);
            }
            current_dir = next_dir;
            current_dir_is_base = false;
            try resolved_path.append(allocator, try allocator.dupe(u8, comp));
        }
    }

    // Now we resolve the last component
    if (work_queue.items.len == 0) {
        // Path resolved to base directory itself
        if (!is_directory) {
            if (!current_dir_is_base) current_dir.close(std.Options.debug_io);
            return error.IsDir;
        }
        const host_dir = try base_dir.openDir(std.Options.debug_io, ".", .{
            .iterate = true,
        });
        if (!current_dir_is_base) current_dir.close(std.Options.debug_io);
        return WasiFd{
            .kind = .preopen_dir,
            .host_dir = host_dir,
        };
    }

    const last_comp = work_queue.items[0];

    if (is_directory) {
        const host_dir = current_dir.openDir(std.Options.debug_io, last_comp, .{
            .iterate = true,
            .follow_symlinks = false,
        }) catch |err| {
            if (!current_dir_is_base) current_dir.close(std.Options.debug_io);
            return err;
        };
        if (!current_dir_is_base) current_dir.close(std.Options.debug_io);
        return WasiFd{
            .kind = .preopen_dir,
            .host_dir = host_dir,
        };
    } else {
        var host_file: std.Io.File = undefined;
        if (create_file) {
            host_file = current_dir.createFile(std.Options.debug_io, last_comp, .{
                .read = right_read,
                .truncate = trunc,
                .exclusive = excl,
                .resolve_beneath = true,
            }) catch |err| {
                if (!current_dir_is_base) current_dir.close(std.Options.debug_io);
                return err;
            };
        } else {
            const mode: std.Io.Dir.OpenFileOptions.Mode = if (right_read and right_write)
                .read_write
            else if (right_write)
                .write_only
            else
                .read_only;

            host_file = current_dir.openFile(std.Options.debug_io, last_comp, .{
                .mode = mode,
                .follow_symlinks = false,
                .resolve_beneath = true,
            }) catch |err| {
                if (!current_dir_is_base) current_dir.close(std.Options.debug_io);
                return err;
            };
        }
        // Build the real resolved path for use as encryption AAD.
        // This is the actual file path after all symlinks have been resolved.
        var real_path_buf = std.ArrayList(u8).empty;
        for (resolved_path.items) |comp| {
            if (real_path_buf.items.len > 0) {
                real_path_buf.append(allocator, '/') catch {};
            }
            real_path_buf.appendSlice(allocator, comp) catch {};
        }
        if (real_path_buf.items.len > 0) {
            real_path_buf.append(allocator, '/') catch {};
        }
        real_path_buf.appendSlice(allocator, last_comp) catch {};
        const real_path = real_path_buf.toOwnedSlice(allocator) catch blk: {
            real_path_buf.deinit(allocator);
            break :blk "";
        };

        if (!current_dir_is_base) current_dir.close(std.Options.debug_io);
        return WasiFd{
            .kind = .file,
            .host_file = host_file,
            .resolved_host_path = real_path,
        };
    }
}

fn freeOpenedWasiFd(allocator: std.mem.Allocator, f: *WasiFd) void {
    if (f.allocator == null) f.allocator = allocator;
    f.close();
}

pub fn wasi_path_open(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    _ = allocator;
    const dirfd = args[0].i32;
    const dirflags = args[1].i32;
    const path_ptr = @as(u32, @bitCast(args[2].i32));
    const path_len = @as(u32, @bitCast(args[3].i32));
    const oflags = args[4].i32;
    const rights_base = @as(u64, @bitCast(args[5].i64));
    const rights_inheriting = @as(u64, @bitCast(args[6].i64));
    const fdflags = args[7].i32;
    const result_fd_ptr = @as(u32, @bitCast(args[8].i32));

    const mem = getMemory(store) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    };

    if (@as(u64, path_ptr) + @as(u64, path_len) > mem.len or @as(u64, result_fd_ptr) + 4 > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    const backend_opt = p1_types.resolveHostBackend(userdata, store);
    if (store.wasi_ctx == null or (backend_opt != null and @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?))).nested_forward_all)) {
        if (backend_opt) |backend| {
            if (backend.path_open_fn) |cb| {
                const raw_path = mem[path_ptr .. path_ptr + path_len];
                if (getSafeRelativePath(raw_path) == null) {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.perm)) };
                    return;
                }
                var out_fd: i32 = -1;
                const rc = cb(
                    backend.opaque_ctx,
                    dirfd,
                    @bitCast(dirflags),
                    raw_path,
                    @truncate(@as(u32, @bitCast(oflags))),
                    rights_base,
                    rights_inheriting,
                    @truncate(@as(u32, @bitCast(fdflags))),
                    &out_fd,
                );
                if (rc == @backingInt(WasiError.success)) {
                    std.mem.writeInt(u32, mem[result_fd_ptr..][0..4], @bitCast(out_fd), .little);
                }
                results[0] = .{ .i32 = @intCast(rc) };
                return;
            }
        }
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }
    const ctx = @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?)));
    if (ctx.capability_guard) |guard| {
        const raw_path_for_guard = mem[path_ptr .. path_ptr + path_len];
        guard.authorizeFs(raw_path_for_guard) catch {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.perm)) };
            return;
        };
    }

    ctx.lockFds();
    defer ctx.fd_mutex.unlock();

    var active_fds: usize = 0;
    for (ctx.fds.items) |maybe_slot| {
        if (maybe_slot != null) {
            active_fds += 1;
        }
    }
    if (active_fds >= ctx.max_open_fds) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.mfile)) };
        return;
    }

    if (dirfd < 0 or @as(usize, @intCast(dirfd)) >= ctx.fds.items.len) {
        if (backend_opt) |backend| {
            if (backend.path_open_fn) |cb| {
                const raw_path = mem[path_ptr .. path_ptr + path_len];
                if (getSafeRelativePath(raw_path) == null) {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.perm)) };
                    return;
                }
                var out_fd: i32 = -1;
                const rc = cb(
                    backend.opaque_ctx,
                    dirfd,
                    @bitCast(dirflags),
                    raw_path,
                    @truncate(@as(u32, @bitCast(oflags))),
                    rights_base,
                    rights_inheriting,
                    @truncate(@as(u32, @bitCast(fdflags))),
                    &out_fd,
                );
                if (rc == @backingInt(WasiError.success)) {
                    std.mem.writeInt(u32, mem[result_fd_ptr..][0..4], @bitCast(out_fd), .little);
                }
                results[0] = .{ .i32 = @intCast(rc) };
                return;
            }
        }
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    const maybe_dir_fd = ctx.fds.items[@intCast(dirfd)];
    if (maybe_dir_fd == null or maybe_dir_fd.?.kind != .preopen_dir) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    const preopen = maybe_dir_fd.?;

    if ((preopen.rights_base & RIGHTS_PATH_OPEN) == 0) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.notcapable)) };
        return;
    }

    if (@as(u64, path_ptr) + @as(u64, path_len) > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    const raw_path = mem[path_ptr .. path_ptr + path_len];
    const safe_path = getSafeRelativePath(raw_path) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.perm)) };
        return;
    };

    const create_file = (oflags & 0x01) != 0;
    const excl = (oflags & 0x04) != 0;
    const trunc = (oflags & 0x08) != 0;
    const is_directory = (oflags & 0x02) != 0;

    if (create_file and (preopen.rights_base & RIGHTS_PATH_CREATE_FILE) == 0) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.notcapable)) };
        return;
    }

    if ((rights_base & ~preopen.rights_inheriting) != 0 or
        (rights_inheriting & ~preopen.rights_inheriting) != 0)
    {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.notcapable)) };
        return;
    }

    const final_rights_base = rights_base & preopen.rights_inheriting;
    const final_rights_inheriting = rights_inheriting & preopen.rights_inheriting;

    const right_read = (rights_base & RIGHTS_FD_READ) != 0;
    const right_write = (rights_base & RIGHTS_FD_WRITE) != 0;

    const follow_last_symlink = (dirflags & 1) != 0;

    if (is_directory and create_file) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    var opened_fd_val = openRelativePathSecurely(
        ctx.allocator,
        preopen.host_dir.?,
        safe_path,
        is_directory,
        create_file,
        excl,
        trunc,
        right_read,
        right_write,
        follow_last_symlink,
    ) catch |err| {
        results[0] = .{ .i32 = @intCast(@backingInt(mapFileError(err))) };
        return;
    };
    errdefer {
        switch (opened_fd_val.kind) {
            .preopen_dir => if (opened_fd_val.host_dir) |*d| d.close(std.Options.debug_io),
            .file => {
                if (opened_fd_val.resolved_host_path.len > 0) ctx.allocator.free(opened_fd_val.resolved_host_path);
                if (opened_fd_val.host_file) |*f| f.close(std.Options.debug_io);
            },
            else => {},
        }
    }

    const guest_copy = ctx.allocator.dupe(u8, safe_path) catch {
        freeOpenedWasiFd(ctx.allocator, &opened_fd_val);
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.nomem)) };
        return;
    };
    opened_fd_val.guest_path = guest_copy;
    if (opened_fd_val.kind == .file) {
        var c_buf = std.ArrayList(u8).empty;
        if (!trunc) {
            const stat_info = opened_fd_val.host_file.?.stat(std.Options.debug_io) catch |err| {
                freeOpenedWasiFd(ctx.allocator, &opened_fd_val);
                results[0] = .{ .i32 = @intCast(@backingInt(mapFileError(err))) };
                return;
            };
            if (stat_info.size > 50 * 1024 * 1024) {
                freeOpenedWasiFd(ctx.allocator, &opened_fd_val);
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.fbig)) };
                return;
            }
            if (stat_info.size > 0) {
                // Use resolved_host_path as AAD (it matches what was used at encrypt time)
                const decrypt_path = if (opened_fd_val.resolved_host_path.len > 0)
                    opened_fd_val.resolved_host_path
                else
                    safe_path;
                c_buf = decryptHostFile(ctx.allocator, opened_fd_val.host_file.?, ctx.crypto_key, decrypt_path) catch |err| {
                    freeOpenedWasiFd(ctx.allocator, &opened_fd_val);
                    results[0] = .{ .i32 = @intCast(@backingInt(mapFileError(err))) };
                    return;
                };
            }
        }
        opened_fd_val.crypto_buffer = c_buf;
        opened_fd_val.seek_offset = 0;
        opened_fd_val.dirty = create_file or trunc;
    }

    opened_fd_val.rights_base = final_rights_base;
    opened_fd_val.rights_inheriting = final_rights_inheriting;
    opened_fd_val.allocator = ctx.allocator;

    if (ctx.tenant_quota) |tq| {
        if (!tq.reserveWasiFd()) {
            freeOpenedWasiFd(ctx.allocator, &opened_fd_val);
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.nfile)) };
            return;
        }
        opened_fd_val.tenant_quota = tq;
    }

    var allocated_fd: ?usize = null;
    for (ctx.fds.items, 0..) |maybe_slot, idx| {
        if (idx >= 3 and maybe_slot == null) {
            allocated_fd = idx;
            break;
        }
    }

    const guest_fd = if (allocated_fd) |fd_idx| blk: {
        ctx.fds.items[fd_idx] = opened_fd_val;
        break :blk fd_idx;
    } else blk: {
        const fd_idx = ctx.fds.items.len;
        ctx.fds.append(ctx.allocator, opened_fd_val) catch |err| {
            if (ctx.tenant_quota) |tq| tq.releaseWasiFd();
            freeOpenedWasiFd(ctx.allocator, &opened_fd_val);
            results[0] = .{ .i32 = @intCast(@backingInt(mapFileError(err))) };
            return;
        };
        break :blk fd_idx;
    };

    if (@as(u64, result_fd_ptr) + 4 > mem.len) {
        if (ctx.tenant_quota) |tq| tq.releaseWasiFd();
        if (ctx.fds.items[guest_fd]) |*f| {
            freeOpenedWasiFd(ctx.allocator, f);
        }
        ctx.fds.items[guest_fd] = null;
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    std.mem.writeInt(u32, mem[result_fd_ptr..][0..4], @intCast(guest_fd), .little);
    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
}
