const std = @import("std");
const vm = @import("../../vm.zig");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const p1_types = @import("types.zig");
const host_io = @import("fs_host_io.zig");

const Value = types.Value;
const Store = vm.Store;
const WasmError = errors.WasmError;
const WasiError = p1_types.WasiError;
const WasiContext = p1_types.WasiContext;

const RIGHTS_FD_SEEK = p1_types.RIGHTS_FD_SEEK;
const RIGHTS_FD_TELL = p1_types.RIGHTS_FD_TELL;

pub fn wasi_fd_seek(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    _ = allocator;
    const fd = args[0].i32;
    const offset = args[1].i64;
    const whence = @as(u32, @bitCast(args[2].i32));
    const newoffset_ptr = @as(u32, @bitCast(args[3].i32));

    const mem = host_io.getMemory(store) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    };

    if (@as(u64, newoffset_ptr) + 8 > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    const backend_opt = p1_types.resolveHostBackend(userdata, store);
    if (store.wasi_ctx == null or (backend_opt != null and @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?))).nested_forward_all)) {
        if (backend_opt) |backend| {
            if (backend.fd_seek_fn) |seek_cb| {
                if (whence > 2) {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                    return;
                }
                var new_pos_u64: u64 = 0;
                const rc = seek_cb(backend.opaque_ctx, fd, offset, @intCast(whence), &new_pos_u64);
                if (rc == @backingInt(WasiError.success)) {
                    std.mem.writeInt(u64, mem[newoffset_ptr..][0..8], new_pos_u64, .little);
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
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    const maybe_fd = ctx.fds.items[@intCast(fd)];
    if (maybe_fd == null) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    const target_fd = &(ctx.fds.items[@intCast(fd)].?);

    if ((target_fd.rights_base & RIGHTS_FD_SEEK) == 0) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.notcapable)) };
        return;
    }

    if (target_fd.kind != .file) {
        if (target_fd.kind == .stdin or target_fd.kind == .stdout or target_fd.kind == .stderr or target_fd.kind == .socket) {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.spipe)) };
        } else {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        }
        return;
    }

    var new_pos: i64 = 0;
    if (target_fd.crypto_buffer) |*c_buf| {
        switch (whence) {
            0 => {
                if (offset < 0) {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                    return;
                }
                target_fd.seek_offset = @intCast(offset);
            },
            1 => {
                const cur = std.math.cast(i64, target_fd.seek_offset) orelse {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.overflow)) };
                    return;
                };
                const res = @addWithOverflow(cur, offset);
                if (res[1] != 0 or res[0] < 0) {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                    return;
                }
                target_fd.seek_offset = @intCast(res[0]);
            },
            2 => {
                const cur = std.math.cast(i64, c_buf.items.len) orelse {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.overflow)) };
                    return;
                };
                const res = @addWithOverflow(cur, offset);
                if (res[1] != 0 or res[0] < 0) {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                    return;
                }
                target_fd.seek_offset = @intCast(res[0]);
            },
            else => {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                return;
            },
        }
        new_pos = @intCast(target_fd.seek_offset);
    } else {
        const file = target_fd.host_file orelse {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
            return;
        };

        switch (whence) {
            0 => {
                if (offset < 0) {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                    return;
                }
                new_pos = host_io.wasmSeek(file, offset, 0) catch |err| {
                    results[0] = .{ .i32 = @intCast(@backingInt(host_io.mapFileError(err))) };
                    return;
                };
            },
            1 => {
                const cur = std.math.cast(i64, target_fd.seek_offset) orelse {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.overflow)) };
                    return;
                };
                const res = @addWithOverflow(cur, offset);
                if (res[1] != 0 or res[0] < 0) {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                    return;
                }
                new_pos = host_io.wasmSeek(file, res[0], 0) catch |err| {
                    results[0] = .{ .i32 = @intCast(@backingInt(host_io.mapFileError(err))) };
                    return;
                };
            },
            2 => {
                new_pos = host_io.wasmSeek(file, offset, 2) catch |err| {
                    results[0] = .{ .i32 = @intCast(@backingInt(host_io.mapFileError(err))) };
                    return;
                };
                if (new_pos < 0) {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                    return;
                }
            },
            else => {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                return;
            },
        }
        target_fd.seek_offset = @intCast(new_pos);
    }

    std.mem.writeInt(u64, mem[newoffset_ptr..][0..8], @intCast(new_pos), .little);
    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
}

pub fn wasi_fd_tell(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    _ = allocator;
    const fd = args[0].i32;
    const newoffset_ptr = @as(u32, @bitCast(args[1].i32));

    const mem = host_io.getMemory(store) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    };

    if (@as(u64, newoffset_ptr) + 8 > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    const backend_opt = p1_types.resolveHostBackend(userdata, store);
    if (store.wasi_ctx == null or (backend_opt != null and @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?))).nested_forward_all)) {
        if (backend_opt) |backend| {
            if (backend.fd_tell_fn) |tell_cb| {
                var new_pos_u64: u64 = 0;
                const rc = tell_cb(backend.opaque_ctx, fd, &new_pos_u64);
                if (rc == @backingInt(WasiError.success)) {
                    std.mem.writeInt(u64, mem[newoffset_ptr..][0..8], new_pos_u64, .little);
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
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    const maybe_fd = ctx.fds.items[@intCast(fd)];
    if (maybe_fd == null) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    const target_fd = &(ctx.fds.items[@intCast(fd)].?);

    if ((target_fd.rights_base & RIGHTS_FD_TELL) == 0) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.notcapable)) };
        return;
    }

    if (target_fd.kind != .file) {
        if (target_fd.kind == .stdin or target_fd.kind == .stdout or target_fd.kind == .stderr or target_fd.kind == .socket) {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.spipe)) };
        } else {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        }
        return;
    }

    var current_pos: i64 = 0;
    if (target_fd.crypto_buffer == null and target_fd.host_file == null) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }
    current_pos = std.math.cast(i64, target_fd.seek_offset) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.overflow)) };
        return;
    };

    std.mem.writeInt(u64, mem[newoffset_ptr..][0..8], @intCast(current_pos), .little);
    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
}
