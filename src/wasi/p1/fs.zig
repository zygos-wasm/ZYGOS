const std = @import("std");
const builtin = @import("builtin");
const vm = @import("../../vm.zig");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const p1_types = @import("types.zig");
const fs_io = @import("fs_io.zig");
const path_mod = @import("path.zig");
const Value = types.Value;
const Store = vm.Store;
const WasmError = errors.WasmError;
const WasiError = p1_types.WasiError;
const WasiFd = p1_types.WasiFd;
const WasiContext = p1_types.WasiContext;
const WasiFileType = p1_types.WasiFileType;
const getMemory = fs_io.getMemory;
const encryptHostFile = fs_io.encryptHostFile;
const mapFileError = fs_io.mapFileError;

pub const syncRead = fs_io.syncRead;
pub const syncWrite = fs_io.syncWrite;
pub const decryptHostFile = fs_io.decryptHostFile;
pub const isPathSafe = fs_io.isPathSafe;
pub const getSafeRelativePath = fs_io.getSafeRelativePath;
pub const wasi_fd_write = fs_io.wasi_fd_write;
pub const wasi_fd_read = fs_io.wasi_fd_read;
pub const wasmSeek = fs_io.wasmSeek;
pub const wasi_fd_seek = fs_io.wasi_fd_seek;
pub const wasi_fd_tell = fs_io.wasi_fd_tell;
pub const wasi_path_open = path_mod.wasi_path_open;

pub fn wasi_fd_prestat_get(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    _ = allocator;
    const fd = args[0].i32;
    const prestat_ptr = @as(u32, @bitCast(args[1].i32));

    const mem = getMemory(store) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    };

    if (@as(u64, prestat_ptr) + 8 > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    const backend_opt = p1_types.resolveHostBackend(userdata, store);
    if (store.wasi_ctx == null or (backend_opt != null and @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?))).nested_forward_all)) {
        if (backend_opt) |backend| {
            if (backend.fd_prestat_get_fn) |cb| {
                var name_len: u32 = 0;
                const rc = cb(backend.opaque_ctx, fd, &name_len);
                if (rc == @backingInt(WasiError.success)) {
                    std.mem.writeInt(u32, mem[prestat_ptr..][0..4], 0, .little);
                    std.mem.writeInt(u32, mem[prestat_ptr + 4 ..][0..4], name_len, .little);
                }
                results[0] = .{ .i32 = @intCast(rc) };
                return;
            }
        }
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }
    const ctx = @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?)));

    ctx.lockFds();
    defer ctx.fd_mutex.unlock();

    if (fd < 0 or @as(usize, @intCast(fd)) >= ctx.fds.items.len) {
        if (backend_opt) |backend| {
            if (backend.fd_prestat_get_fn) |cb| {
                var name_len: u32 = 0;
                const rc = cb(backend.opaque_ctx, fd, &name_len);
                if (rc == @backingInt(WasiError.success)) {
                    std.mem.writeInt(u32, mem[prestat_ptr..][0..4], 0, .little);
                    std.mem.writeInt(u32, mem[prestat_ptr + 4 ..][0..4], name_len, .little);
                }
                results[0] = .{ .i32 = @intCast(rc) };
                return;
            }
        }
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    const maybe_fd = ctx.fds.items[@intCast(fd)];
    if (maybe_fd == null or maybe_fd.?.kind != .preopen_dir) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    const preopen = maybe_fd.?;

    std.mem.writeInt(u32, mem[prestat_ptr..][0..4], 0, .little);
    std.mem.writeInt(u32, mem[prestat_ptr + 4 ..][0..4], @intCast(preopen.guest_path.len), .little);

    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
}

pub fn wasi_fd_prestat_dir_name(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    _ = allocator;
    const fd = args[0].i32;
    const path_ptr = @as(u32, @bitCast(args[1].i32));
    const path_len = @as(u32, @bitCast(args[2].i32));

    const mem = getMemory(store) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    };

    if (@as(u64, path_ptr) + @as(u64, path_len) > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    const backend_opt = p1_types.resolveHostBackend(userdata, store);
    if (store.wasi_ctx == null or (backend_opt != null and @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?))).nested_forward_all)) {
        if (backend_opt) |backend| {
            if (backend.fd_prestat_dir_name_fn) |cb| {
                const rc = cb(backend.opaque_ctx, fd, mem[path_ptr .. path_ptr + path_len]);
                results[0] = .{ .i32 = @intCast(rc) };
                return;
            }
        }
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }
    const ctx = @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?)));

    ctx.lockFds();
    defer ctx.fd_mutex.unlock();

    if (fd < 0 or @as(usize, @intCast(fd)) >= ctx.fds.items.len) {
        if (backend_opt) |backend| {
            if (backend.fd_prestat_dir_name_fn) |cb| {
                const rc = cb(backend.opaque_ctx, fd, mem[path_ptr .. path_ptr + path_len]);
                results[0] = .{ .i32 = @intCast(rc) };
                return;
            }
        }
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    const maybe_fd = ctx.fds.items[@intCast(fd)];
    if (maybe_fd == null or maybe_fd.?.kind != .preopen_dir) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    const preopen = maybe_fd.?;

    if (path_len != preopen.guest_path.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    @memcpy(mem[path_ptr .. path_ptr + path_len], preopen.guest_path);

    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
}

pub fn wasi_fd_close(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    _ = allocator;
    const fd = args[0].i32;

    const backend_opt = p1_types.resolveHostBackend(userdata, store);
    if (store.wasi_ctx == null or (backend_opt != null and @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?))).nested_forward_all)) {
        if (backend_opt) |backend| {
            if (backend.fd_close_fn) |cb| {
                const rc = cb(backend.opaque_ctx, fd);
                results[0] = .{ .i32 = @intCast(rc) };
                return;
            }
        }
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }
    const ctx = @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?)));

    ctx.lockFds();
    defer ctx.fd_mutex.unlock();

    if (fd < 0 or @as(usize, @intCast(fd)) >= ctx.fds.items.len) {
        if (backend_opt) |backend| {
            if (backend.fd_close_fn) |cb| {
                const rc = cb(backend.opaque_ctx, fd);
                results[0] = .{ .i32 = @intCast(rc) };
                return;
            }
        }
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    if (ctx.fds.items[@intCast(fd)]) |*f| {
        switch (f.kind) {
            .preopen_dir => {
                ctx.allocator.free(f.guest_path);
                f.host_dir.?.close(std.Options.debug_io);
            },
            .file => {
                if (f.crypto_buffer) |*c_buf| {
                    if (f.dirty) {
                        const aad = if (f.resolved_host_path.len > 0) f.resolved_host_path else f.guest_path;
                        encryptHostFile(ctx.allocator, f.host_file.?, c_buf.items, ctx.crypto_key, aad) catch |err| {
                            if (c_buf.items.len > 0) std.crypto.secureZero(u8, c_buf.items);
                            if (c_buf.capacity > 0) c_buf.deinit(ctx.allocator);
                            ctx.allocator.free(f.guest_path);
                            if (f.resolved_host_path.len > 0) ctx.allocator.free(f.resolved_host_path);
                            f.host_file.?.close(std.Options.debug_io);
                            ctx.fds.items[@intCast(fd)] = null;
                            if (ctx.tenant_quota) |tq| tq.releaseWasiFd();
                            results[0] = .{ .i32 = @intCast(@backingInt(mapFileError(err))) };
                            return;
                        };
                    }
                    if (c_buf.items.len > 0) std.crypto.secureZero(u8, c_buf.items);
                    if (c_buf.capacity > 0) c_buf.deinit(ctx.allocator);
                }
                ctx.allocator.free(f.guest_path);
                if (f.resolved_host_path.len > 0) ctx.allocator.free(f.resolved_host_path);
                f.host_file.?.close(std.Options.debug_io);
            },
            else => {
                if (f.allocator == null) f.allocator = ctx.allocator;
                f.close();
            },
        }
        ctx.fds.items[@intCast(fd)] = null;
        if (ctx.tenant_quota) |tq| {
            tq.releaseWasiFd();
        }
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
    } else {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
    }
}

pub fn wasi_fd_fdstat_get(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    _ = allocator;
    const fd = args[0].i32;
    const fdstat_ptr = @as(u32, @bitCast(args[1].i32));

    const mem = getMemory(store) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    };

    if (@as(u64, fdstat_ptr) + 24 > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    const backend_opt = p1_types.resolveHostBackend(userdata, store);
    if (store.wasi_ctx == null or (backend_opt != null and @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?))).nested_forward_all)) {
        if (backend_opt) |backend| {
            if (backend.fd_fdstat_get_fn) |cb| {
                var filetype: u8 = 0;
                var flags: u16 = 0;
                var rights_base: u64 = 0;
                var rights_inheriting: u64 = 0;
                const rc = cb(backend.opaque_ctx, fd, &filetype, &flags, &rights_base, &rights_inheriting);
                if (rc == @backingInt(WasiError.success)) {
                    mem[fdstat_ptr] = filetype;
                    mem[fdstat_ptr + 1] = 0;
                    std.mem.writeInt(u16, mem[fdstat_ptr + 2 .. fdstat_ptr + 4][0..2], flags, .little);
                    std.mem.writeInt(u32, mem[fdstat_ptr + 4 .. fdstat_ptr + 8][0..4], 0, .little);
                    std.mem.writeInt(u64, mem[fdstat_ptr + 8 .. fdstat_ptr + 16][0..8], rights_base, .little);
                    std.mem.writeInt(u64, mem[fdstat_ptr + 16 .. fdstat_ptr + 24][0..8], rights_inheriting, .little);
                }
                results[0] = .{ .i32 = @intCast(rc) };
                return;
            }
        }
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }
    const ctx = @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?)));

    ctx.lockFds();
    defer ctx.fd_mutex.unlock();

    if (fd < 0 or @as(usize, @intCast(fd)) >= ctx.fds.items.len) {
        if (backend_opt) |backend| {
            if (backend.fd_fdstat_get_fn) |cb| {
                var filetype: u8 = 0;
                var flags: u16 = 0;
                var rights_base: u64 = 0;
                var rights_inheriting: u64 = 0;
                const rc = cb(backend.opaque_ctx, fd, &filetype, &flags, &rights_base, &rights_inheriting);
                if (rc == @backingInt(WasiError.success)) {
                    mem[fdstat_ptr] = filetype;
                    mem[fdstat_ptr + 1] = 0;
                    std.mem.writeInt(u16, mem[fdstat_ptr + 2 .. fdstat_ptr + 4][0..2], flags, .little);
                    std.mem.writeInt(u32, mem[fdstat_ptr + 4 .. fdstat_ptr + 8][0..4], 0, .little);
                    std.mem.writeInt(u64, mem[fdstat_ptr + 8 .. fdstat_ptr + 16][0..8], rights_base, .little);
                    std.mem.writeInt(u64, mem[fdstat_ptr + 16 .. fdstat_ptr + 24][0..8], rights_inheriting, .little);
                }
                results[0] = .{ .i32 = @intCast(rc) };
                return;
            }
        }
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    const maybe_fd = ctx.fds.items[@intCast(fd)];
    if (maybe_fd == null) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    const target_fd = maybe_fd.?;

    if (@as(u64, fdstat_ptr) + 24 > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    var filetype: u8 = 0;
    const flags: u16 = 0;
    const rights_base = target_fd.rights_base;
    const rights_inheriting = target_fd.rights_inheriting;

    switch (target_fd.kind) {
        .stdin => {
            filetype = @backingInt(WasiFileType.character_device);
        },
        .stdout, .stderr => {
            filetype = @backingInt(WasiFileType.character_device);
        },
        .preopen_dir => {
            filetype = @backingInt(WasiFileType.directory);
        },
        .file => {
            filetype = @backingInt(WasiFileType.regular_file);
        },
        .socket => {
            filetype = @backingInt(WasiFileType.socket_stream);
        },
    }

    mem[fdstat_ptr] = filetype;
    mem[fdstat_ptr + 1] = 0;
    std.mem.writeInt(u16, mem[fdstat_ptr + 2 .. fdstat_ptr + 4][0..2], flags, .little);
    std.mem.writeInt(u32, mem[fdstat_ptr + 4 .. fdstat_ptr + 8][0..4], 0, .little);
    std.mem.writeInt(u64, mem[fdstat_ptr + 8 .. fdstat_ptr + 16][0..8], rights_base, .little);
    std.mem.writeInt(u64, mem[fdstat_ptr + 16 .. fdstat_ptr + 24][0..8], rights_inheriting, .little);

    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
}
