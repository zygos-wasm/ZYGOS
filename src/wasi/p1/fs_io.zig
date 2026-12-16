const std = @import("std");
const builtin = @import("builtin");
const vm = @import("../../vm.zig");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const p1_types = @import("types.zig");
const host_io = @import("fs_host_io.zig");
const fs_seek = @import("fs_seek.zig");

const Value = types.Value;
const Store = vm.Store;
const WasmError = errors.WasmError;
const WasiError = p1_types.WasiError;
const WasiContext = p1_types.WasiContext;

const RIGHTS_FD_READ = p1_types.RIGHTS_FD_READ;
const RIGHTS_FD_WRITE = p1_types.RIGHTS_FD_WRITE;

pub const getMemory = host_io.getMemory;
pub const syncRead = host_io.syncRead;
pub const syncWrite = host_io.syncWrite;
pub const wasmSeek = host_io.wasmSeek;
pub const decryptHostFile = host_io.decryptHostFile;
pub const encryptHostFile = host_io.encryptHostFile;
pub const mapFileError = host_io.mapFileError;
pub const isPathSafe = host_io.isPathSafe;
pub const getSafeRelativePath = host_io.getSafeRelativePath;
pub const wasi_fd_seek = fs_seek.wasi_fd_seek;
pub const wasi_fd_tell = fs_seek.wasi_fd_tell;

fn forwardWriteToBackend(
    backend: *const p1_types.WasiHostBackend,
    allocator: std.mem.Allocator,
    mem: []u8,
    fd: i32,
    iovs_ptr: u32,
    iovs_len: u32,
    nwritten_ptr: u32,
    ctx_opt: ?*WasiContext,
) !i32 {
    const write_cb = backend.fd_write_fn orelse return @intCast(@backingInt(WasiError.nosys));
    if (@as(u64, nwritten_ptr) + 4 > mem.len) return @intCast(@backingInt(WasiError.inval));
    var slices = try allocator.alloc([]const u8, iovs_len);
    defer allocator.free(slices);
    var total_bytes: usize = 0;
    var i: u32 = 0;
    while (i < iovs_len) : (i += 1) {
        const iov_off_u64 = @as(u64, iovs_ptr) + @as(u64, i) * 8;
        if (iov_off_u64 + 8 > mem.len) return @intCast(@backingInt(WasiError.inval));
        const iov_off: usize = @intCast(iov_off_u64);
        const buf_ptr = std.mem.readInt(u32, mem[iov_off..][0..4], .little);
        const buf_len = std.mem.readInt(u32, mem[iov_off + 4 ..][0..4], .little);
        if (@as(u64, buf_ptr) + @as(u64, buf_len) > mem.len) return @intCast(@backingInt(WasiError.inval));
        if (ctx_opt) |c| {
            if (c.max_disk_write > 0 and c.total_written_bytes +| total_bytes +| buf_len > c.max_disk_write) {
                return @intCast(@backingInt(WasiError.nospc));
            }
        }
        slices[i] = mem[buf_ptr .. buf_ptr + buf_len];
        total_bytes +|= buf_len;
    }
    var nwritten: u32 = 0;
    const rc = write_cb(backend.opaque_ctx, fd, slices, &nwritten);
    if (rc == @backingInt(WasiError.success)) {
        if (ctx_opt) |c| c.total_written_bytes +|= nwritten;
        std.mem.writeInt(u32, mem[nwritten_ptr..][0..4], nwritten, .little);
    }
    return @intCast(rc);
}

fn forwardReadToBackend(
    backend: *const p1_types.WasiHostBackend,
    allocator: std.mem.Allocator,
    mem: []u8,
    fd: i32,
    iovs_ptr: u32,
    iovs_len: u32,
    nread_ptr: u32,
) !i32 {
    const read_cb = backend.fd_read_fn orelse return @intCast(@backingInt(WasiError.nosys));
    if (@as(u64, nread_ptr) + 4 > mem.len) return @intCast(@backingInt(WasiError.inval));
    var slices = try allocator.alloc([]u8, iovs_len);
    defer allocator.free(slices);
    var i: u32 = 0;
    while (i < iovs_len) : (i += 1) {
        const iov_off_u64 = @as(u64, iovs_ptr) + @as(u64, i) * 8;
        if (iov_off_u64 + 8 > mem.len) return @intCast(@backingInt(WasiError.inval));
        const iov_off: usize = @intCast(iov_off_u64);
        const buf_ptr = std.mem.readInt(u32, mem[iov_off..][0..4], .little);
        const buf_len = std.mem.readInt(u32, mem[iov_off + 4 ..][0..4], .little);
        if (@as(u64, buf_ptr) + @as(u64, buf_len) > mem.len) return @intCast(@backingInt(WasiError.inval));
        slices[i] = mem[buf_ptr .. buf_ptr + buf_len];
    }
    var nread: u32 = 0;
    const rc = read_cb(backend.opaque_ctx, fd, slices, &nread);
    if (rc == @backingInt(WasiError.success)) {
        std.mem.writeInt(u32, mem[nread_ptr..][0..4], nread, .little);
    }
    return @intCast(rc);
}

pub fn wasi_fd_write(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    const fd = args[0].i32;
    const iovs_ptr = @as(u32, @bitCast(args[1].i32));
    const iovs_len = @as(u32, @bitCast(args[2].i32));
    const nwritten_ptr = @as(u32, @bitCast(args[3].i32));

    const mem = getMemory(store) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    };

    const backend_opt = p1_types.resolveHostBackend(userdata, store);
    if (store.wasi_ctx == null) {
        if (backend_opt) |backend| {
            if (backend.fd_write_fn != null) {
                const rc = forwardWriteToBackend(backend, allocator, mem, fd, iovs_ptr, iovs_len, nwritten_ptr, null) catch {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.nomem)) };
                    return;
                };
                results[0] = .{ .i32 = rc };
                return;
            }
        }
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }
    const ctx = @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?)));
    if (backend_opt) |backend| {
        if (ctx.nested_forward_all and backend.fd_write_fn != null) {
            const rc = forwardWriteToBackend(backend, allocator, mem, fd, iovs_ptr, iovs_len, nwritten_ptr, ctx) catch {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.nomem)) };
                return;
            };
            results[0] = .{ .i32 = rc };
            return;
        }
    }

    ctx.lockFds();
    defer ctx.fd_mutex.unlock();

    if (fd < 0 or @as(usize, @intCast(fd)) >= ctx.fds.items.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    const maybe_fd = ctx.fds.items[@intCast(fd)];
    if (maybe_fd == null) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    const target_fd = &(ctx.fds.items[@intCast(fd)].?);

    if ((target_fd.rights_base & RIGHTS_FD_WRITE) == 0) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.notcapable)) };
        return;
    }

    if (@as(u64, nwritten_ptr) + 4 > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    var total_written: usize = 0;
    var i: u32 = 0;
    while (i < iovs_len) : (i += 1) {
        const iov_offset_u64 = @as(u64, iovs_ptr) + @as(u64, i) * 8;
        if (iov_offset_u64 + 8 > mem.len) {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
            return;
        }
        const iov_offset: usize = @intCast(iov_offset_u64);
        const buf_ptr = std.mem.readInt(u32, mem[iov_offset..][0..4], .little);
        const buf_len = std.mem.readInt(u32, mem[iov_offset + 4 ..][0..4], .little);

        if (@as(u64, buf_ptr) + @as(u64, buf_len) > mem.len) {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
            return;
        }

        const buf = mem[buf_ptr .. buf_ptr + buf_len];

        if (ctx.max_disk_write > 0 and ctx.total_written_bytes +| buf_len > ctx.max_disk_write) {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.nospc)) };
            return;
        }

        if (target_fd.kind == .file) {
            if (target_fd.crypto_buffer) |*c_buf| {
                const write_end_u64 = target_fd.seek_offset +| buf_len;
                if (write_end_u64 > 50 * 1024 * 1024) {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.fbig)) };
                    return;
                }
                const old_len = c_buf.items.len;
                const old_seek = target_fd.seek_offset;
                const write_end: usize = @intCast(write_end_u64);
                if (write_end > old_len) {
                    try c_buf.resize(ctx.allocator, write_end);
                    if (old_seek > old_len) {
                        const zero_end: usize = @intCast(old_seek);
                        @memset(c_buf.items[old_len..zero_end], 0);
                    }
                }
                @memcpy(c_buf.items[@as(usize, @intCast(old_seek))..][0..buf_len], buf);
                target_fd.seek_offset += buf_len;
                target_fd.dirty = true;

                // Write-Through: encrypt and write back immediately for durability
                const aad = if (target_fd.resolved_host_path.len > 0) target_fd.resolved_host_path else target_fd.guest_path;
                encryptHostFile(ctx.allocator, target_fd.host_file.?, c_buf.items, ctx.crypto_key, aad) catch |err| {
                    target_fd.seek_offset = old_seek;
                    if (write_end > old_len) {
                        c_buf.shrinkRetainingCapacity(old_len);
                    }
                    results[0] = .{ .i32 = @intCast(@backingInt(mapFileError(err))) };
                    return;
                };
                target_fd.dirty = false;
            } else {
                syncWrite(target_fd.host_file.?, target_fd.seek_offset, buf) catch |err| {
                    results[0] = .{ .i32 = @intCast(@backingInt(mapFileError(err))) };
                    return;
                };
                target_fd.seek_offset += buf_len;
            }
            ctx.total_written_bytes +|= buf_len;
            ctx.total_disk_written +|= buf_len;
            total_written += buf_len;
        } else if (ctx.io.write_fn) |write_fn| {
            const written = write_fn(ctx.io.opaque_ctx orelse ctx, @intCast(fd), buf);
            if (written < 0) {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                return;
            }
            const uwritten: usize = @intCast(written);
            ctx.total_written_bytes +|= uwritten;
            total_written += uwritten;
        } else {
            switch (target_fd.kind) {
                .stdout => {
                    if (backend_opt) |backend| {
                        if (backend.fd_write_fn) |write_cb| {
                            var single = [_][]const u8{buf};
                            var nwritten: u32 = 0;
                            const rc = write_cb(backend.opaque_ctx, fd, &single, &nwritten);
                            if (rc != @backingInt(WasiError.success)) {
                                results[0] = .{ .i32 = @intCast(rc) };
                                return;
                            }
                            ctx.total_written_bytes +|= nwritten;
                            total_written += nwritten;
                            continue;
                        }
                    }
                    if (comptime !builtin.is_test and builtin.os.tag != .wasi) {
                        const file = std.Io.File.stdout();
                        file.writeStreamingAll(std.Options.debug_io, buf) catch {
                            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                            return;
                        };
                    }
                    ctx.total_written_bytes +|= buf_len;
                    total_written += buf_len;
                },
                .stderr => {
                    if (backend_opt) |backend| {
                        if (backend.fd_write_fn) |write_cb| {
                            var single = [_][]const u8{buf};
                            var nwritten: u32 = 0;
                            const rc = write_cb(backend.opaque_ctx, fd, &single, &nwritten);
                            if (rc != @backingInt(WasiError.success)) {
                                results[0] = .{ .i32 = @intCast(rc) };
                                return;
                            }
                            ctx.total_written_bytes +|= nwritten;
                            total_written += nwritten;
                            continue;
                        }
                    }
                    if (comptime !builtin.is_test and builtin.os.tag != .wasi) {
                        const file = std.Io.File.stderr();
                        file.writeStreamingAll(std.Options.debug_io, buf) catch {
                            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                            return;
                        };
                    }
                    ctx.total_written_bytes +|= buf_len;
                    total_written += buf_len;
                },
                else => {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
                    return;
                },
            }
        }
    }

    const total_written_u32 = std.math.cast(u32, total_written) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.overflow)) };
        return;
    };
    if (@as(u64, nwritten_ptr) + 4 > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }
    std.mem.writeInt(u32, mem[nwritten_ptr..][0..4], total_written_u32, .little);

    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
}

pub fn wasi_fd_read(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    const fd = args[0].i32;
    const iovs_ptr = @as(u32, @bitCast(args[1].i32));
    const iovs_len = @as(u32, @bitCast(args[2].i32));
    const nread_ptr = @as(u32, @bitCast(args[3].i32));

    const mem = getMemory(store) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    };

    if (@as(u64, nread_ptr) + 4 > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    if (store.record_replay) |rr| {
        if (rr.mode == .replay) {
            var total_read: usize = 0;
            var i: u32 = 0;
            while (i < iovs_len) : (i += 1) {
                const iov_offset_u64 = @as(u64, iovs_ptr) + @as(u64, i) * 8;
                if (iov_offset_u64 + 8 > mem.len) {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                    return;
                }
                const iov_offset: usize = @intCast(iov_offset_u64);
                const buf_ptr = std.mem.readInt(u32, mem[iov_offset..][0..4], .little);
                const buf_len = std.mem.readInt(u32, mem[iov_offset + 4 ..][0..4], .little);
                if (@as(u64, buf_ptr) + @as(u64, buf_len) > mem.len) {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                    return;
                }
                const buf = mem[buf_ptr .. buf_ptr + buf_len];
                const n = rr.replayRead(fd, buf) catch {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                    return;
                };
                total_read += n;
                if (n < buf_len) {
                    break;
                }
            }
            const replay_read_u32 = std.math.cast(u32, total_read) orelse {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.overflow)) };
                return;
            };
            std.mem.writeInt(u32, mem[nread_ptr..][0..4], replay_read_u32, .little);
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
            return;
        }
    }

    const backend_opt = p1_types.resolveHostBackend(userdata, store);
    if (store.wasi_ctx == null) {
        if (backend_opt) |backend| {
            if (backend.fd_read_fn != null) {
                const rc = forwardReadToBackend(backend, allocator, mem, fd, iovs_ptr, iovs_len, nread_ptr) catch {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.nomem)) };
                    return;
                };
                results[0] = .{ .i32 = rc };
                return;
            }
        }
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }
    const ctx = @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?)));
    if (backend_opt) |backend| {
        if (ctx.nested_forward_all and backend.fd_read_fn != null) {
            const rc = forwardReadToBackend(backend, allocator, mem, fd, iovs_ptr, iovs_len, nread_ptr) catch {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.nomem)) };
                return;
            };
            results[0] = .{ .i32 = rc };
            return;
        }
    }

    ctx.lockFds();
    defer ctx.fd_mutex.unlock();

    if (fd < 0 or @as(usize, @intCast(fd)) >= ctx.fds.items.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    const maybe_fd = ctx.fds.items[@intCast(fd)];
    if (maybe_fd == null) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    const target_fd = &(ctx.fds.items[@intCast(fd)].?);

    if ((target_fd.rights_base & RIGHTS_FD_READ) == 0) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.notcapable)) };
        return;
    }

    if (target_fd.kind == .stdin and ctx.io.read_fn == null) {
        if (backend_opt) |backend| {
            if (backend.fd_read_fn != null) {
                const rc = forwardReadToBackend(backend, allocator, mem, fd, iovs_ptr, iovs_len, nread_ptr) catch {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.nomem)) };
                    return;
                };
                results[0] = .{ .i32 = rc };
                return;
            }
        }
        std.mem.writeInt(u32, mem[nread_ptr..][0..4], 0, .little);
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
        return;
    }

    if (ctx.io.read_fn) |_| {} else if (target_fd.kind != .file) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    if (store.record_replay) |rr| {
        if (rr.mode == .record) {
            const interp_mod = @import("../../vm/interpreter.zig");
            if (interp_mod.active_interpreter) |interp| {
                rr.recordWasiCallStart(interp);
            }
        }
    }

    var total_read: usize = 0;
    var i: u32 = 0;
    while (i < iovs_len) : (i += 1) {
        const iov_offset_u64 = @as(u64, iovs_ptr) + @as(u64, i) * 8;
        if (iov_offset_u64 + 8 > mem.len) {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
            return;
        }
        const iov_offset: usize = @intCast(iov_offset_u64);
        const buf_ptr = std.mem.readInt(u32, mem[iov_offset..][0..4], .little);
        const buf_len = std.mem.readInt(u32, mem[iov_offset + 4 ..][0..4], .little);

        if (@as(u64, buf_ptr) + @as(u64, buf_len) > mem.len) {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
            return;
        }

        const buf = mem[buf_ptr .. buf_ptr + buf_len];

        if (target_fd.kind == .file) {
            if (target_fd.crypto_buffer) |*c_buf| {
                const avail: usize = if (target_fd.seek_offset < c_buf.items.len)
                    c_buf.items.len - @as(usize, @intCast(target_fd.seek_offset))
                else
                    0;
                const n: usize = @min(buf_len, avail);
                if (n > 0) {
                    const seek_idx: usize = @intCast(target_fd.seek_offset);
                    @memcpy(buf[0..n], c_buf.items[seek_idx..][0..n]);
                    target_fd.seek_offset += n;
                }
                total_read += n;
                if (store.record_replay) |rr| {
                    if (rr.mode == .record) {
                        rr.recordRead(fd, buf[0..n]) catch {
                            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                            return;
                        };
                    }
                }
                if (n < buf_len) {
                    break;
                }
            } else {
                const n = syncRead(target_fd.host_file.?, target_fd.seek_offset, buf) catch |err| {
                    results[0] = .{ .i32 = @intCast(@backingInt(mapFileError(err))) };
                    return;
                };
                target_fd.seek_offset += n;
                total_read += n;
                if (store.record_replay) |rr| {
                    if (rr.mode == .record) {
                        rr.recordRead(fd, buf[0..n]) catch {
                            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                            return;
                        };
                    }
                }
                if (n < buf_len) {
                    break;
                }
            }
        } else if (ctx.io.read_fn) |read_fn| {
            const n = read_fn(ctx.io.opaque_ctx orelse ctx, @intCast(fd), buf);
            if (n < 0) {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                return;
            }
            const un = @as(usize, @intCast(n));
            total_read += un;
            if (store.record_replay) |rr| {
                if (rr.mode == .record) {
                    rr.recordRead(fd, buf[0..un]) catch {
                        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                        return;
                    };
                }
            }
            if (un < buf_len) {
                break;
            }
        } else {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
            return;
        }
    }

    const total_read_u32 = std.math.cast(u32, total_read) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.overflow)) };
        return;
    };
    if (@as(u64, nread_ptr) + 4 > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }
    std.mem.writeInt(u32, mem[nread_ptr..][0..4], total_read_u32, .little);

    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
}
