const std = @import("std");
const vm = @import("../../vm.zig");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const p1_types = @import("types.zig");
const fs_io = @import("fs_io.zig");
const Value = types.Value;
const Store = vm.Store;
const WasmError = errors.WasmError;
const WasiError = p1_types.WasiError;
const WasiContext = p1_types.WasiContext;
const getMemory = fs_io.getMemory;

pub fn wasi_environ_sizes_get(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    _ = allocator;
    const environc_ptr = @as(u32, @bitCast(args[0].i32));
    const environ_buf_size_ptr = @as(u32, @bitCast(args[1].i32));

    const mem = getMemory(store) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    };

    if (@as(u64, environc_ptr) + 4 > mem.len or @as(u64, environ_buf_size_ptr) + 4 > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    var environc: u32 = 0;
    var environ_buf_size: u32 = 0;

    const backend_opt = p1_types.resolveHostBackend(userdata, store);
    if (store.wasi_ctx == null or (backend_opt != null and @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?))).nested_forward_all)) {
        if (backend_opt) |backend| {
            if (backend.environ_sizes_get_fn) |cb| {
                const rc = cb(backend.opaque_ctx, &environc, &environ_buf_size);
                if (rc == @backingInt(WasiError.success)) {
                    std.mem.writeInt(u32, mem[environc_ptr..][0..4], environc, .little);
                    std.mem.writeInt(u32, mem[environ_buf_size_ptr..][0..4], environ_buf_size, .little);
                }
                results[0] = .{ .i32 = @intCast(rc) };
                return;
            }
        }
    }

    if (store.wasi_ctx) |ctx_ptr| {
        const ctx = @as(*WasiContext, @ptrCast(@alignCast(ctx_ptr)));
        environc = std.math.cast(u32, ctx.env.items.len) orelse {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.overflow)) };
            return;
        };
        for (ctx.env.items) |e| {
            const add_len = std.math.cast(u32, e.len +| 1) orelse {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.overflow)) };
                return;
            };
            environ_buf_size = std.math.add(u32, environ_buf_size, add_len) catch {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.overflow)) };
                return;
            };
        }
    }

    std.mem.writeInt(u32, mem[environc_ptr..][0..4], environc, .little);
    std.mem.writeInt(u32, mem[environ_buf_size_ptr..][0..4], environ_buf_size, .little);

    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
}

pub fn wasi_environ_get(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    const environ_ptr = @as(u32, @bitCast(args[0].i32));
    const environ_buf_ptr = @as(u32, @bitCast(args[1].i32));

    const mem = getMemory(store) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    };

    const backend_opt = p1_types.resolveHostBackend(userdata, store);
    if (store.wasi_ctx == null or (backend_opt != null and @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?))).nested_forward_all)) {
        if (backend_opt) |backend| {
            if (backend.environ_sizes_get_fn != null and backend.environ_get_fn != null) {
                var count: u32 = 0;
                var buf_size: u32 = 0;
                const sz_rc = backend.environ_sizes_get_fn.?(backend.opaque_ctx, &count, &buf_size);
                if (sz_rc != @backingInt(WasiError.success)) {
                    results[0] = .{ .i32 = @intCast(sz_rc) };
                    return;
                }
                if (@as(u64, environ_ptr) + @as(u64, count) * 4 > mem.len or
                    @as(u64, environ_buf_ptr) + @as(u64, buf_size) > mem.len)
                {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                    return;
                }
                const ptrs = allocator.alloc(u32, count) catch {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.nomem)) };
                    return;
                };
                defer allocator.free(ptrs);
                const rc = backend.environ_get_fn.?(backend.opaque_ctx, ptrs, mem[environ_buf_ptr .. environ_buf_ptr + buf_size], environ_buf_ptr);
                if (rc == @backingInt(WasiError.success)) {
                    for (ptrs, 0..) |p, idx| {
                        std.mem.writeInt(u32, mem[environ_ptr + idx * 4 ..][0..4], p, .little);
                    }
                }
                results[0] = .{ .i32 = @intCast(rc) };
                return;
            }
        }
    }

    const ctx_ptr = store.wasi_ctx orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
        return;
    };
    const ctx = @as(*WasiContext, @ptrCast(@alignCast(ctx_ptr)));

    var current_buf_offset: u64 = environ_buf_ptr;
    for (ctx.env.items, 0..) |env_str, i| {
        const entry_offset = @as(u64, environ_ptr) + @as(u64, i) * 4;
        if (entry_offset + 4 > mem.len) {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
            return;
        }
        const buf_off_u32 = std.math.cast(u32, current_buf_offset) orelse {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
            return;
        };
        std.mem.writeInt(u32, mem[@intCast(entry_offset)..][0..4], buf_off_u32, .little);

        if (current_buf_offset + env_str.len + 1 > mem.len) {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
            return;
        }
        const start: usize = @intCast(current_buf_offset);
        @memcpy(mem[start .. start + env_str.len], env_str);
        mem[start + env_str.len] = 0;
        current_buf_offset += @as(u64, env_str.len) + 1;
    }

    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
}

pub fn wasi_args_sizes_get(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    _ = allocator;
    const argc_ptr = @as(u32, @bitCast(args[0].i32));
    const arg_buf_size_ptr = @as(u32, @bitCast(args[1].i32));

    const mem = getMemory(store) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    };

    if (@as(u64, argc_ptr) + 4 > mem.len or @as(u64, arg_buf_size_ptr) + 4 > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    var argc: u32 = 0;
    var arg_buf_size: u32 = 0;

    const backend_opt = p1_types.resolveHostBackend(userdata, store);
    if (store.wasi_ctx == null or (backend_opt != null and @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?))).nested_forward_all)) {
        if (backend_opt) |backend| {
            if (backend.args_sizes_get_fn) |cb| {
                const rc = cb(backend.opaque_ctx, &argc, &arg_buf_size);
                if (rc == @backingInt(WasiError.success)) {
                    std.mem.writeInt(u32, mem[argc_ptr..][0..4], argc, .little);
                    std.mem.writeInt(u32, mem[arg_buf_size_ptr..][0..4], arg_buf_size, .little);
                }
                results[0] = .{ .i32 = @intCast(rc) };
                return;
            }
        }
    }

    if (store.wasi_ctx) |ctx_ptr| {
        const ctx = @as(*WasiContext, @ptrCast(@alignCast(ctx_ptr)));
        argc = std.math.cast(u32, ctx.args.items.len) orelse {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.overflow)) };
            return;
        };
        for (ctx.args.items) |a| {
            const add_len = std.math.cast(u32, a.len +| 1) orelse {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.overflow)) };
                return;
            };
            arg_buf_size = std.math.add(u32, arg_buf_size, add_len) catch {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.overflow)) };
                return;
            };
        }
    }

    std.mem.writeInt(u32, mem[argc_ptr..][0..4], argc, .little);
    std.mem.writeInt(u32, mem[arg_buf_size_ptr..][0..4], arg_buf_size, .little);

    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
}

pub fn wasi_args_get(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    const argv_ptr = @as(u32, @bitCast(args[0].i32));
    const argv_buf_ptr = @as(u32, @bitCast(args[1].i32));

    const mem = getMemory(store) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    };

    const backend_opt = p1_types.resolveHostBackend(userdata, store);
    if (store.wasi_ctx == null or (backend_opt != null and @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?))).nested_forward_all)) {
        if (backend_opt) |backend| {
            if (backend.args_sizes_get_fn != null and backend.args_get_fn != null) {
                var count: u32 = 0;
                var buf_size: u32 = 0;
                const sz_rc = backend.args_sizes_get_fn.?(backend.opaque_ctx, &count, &buf_size);
                if (sz_rc != @backingInt(WasiError.success)) {
                    results[0] = .{ .i32 = @intCast(sz_rc) };
                    return;
                }
                if (@as(u64, argv_ptr) + @as(u64, count) * 4 > mem.len or
                    @as(u64, argv_buf_ptr) + @as(u64, buf_size) > mem.len)
                {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                    return;
                }
                const ptrs = allocator.alloc(u32, count) catch {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.nomem)) };
                    return;
                };
                defer allocator.free(ptrs);
                const rc = backend.args_get_fn.?(backend.opaque_ctx, ptrs, mem[argv_buf_ptr .. argv_buf_ptr + buf_size], argv_buf_ptr);
                if (rc == @backingInt(WasiError.success)) {
                    for (ptrs, 0..) |p, idx| {
                        std.mem.writeInt(u32, mem[argv_ptr + idx * 4 ..][0..4], p, .little);
                    }
                }
                results[0] = .{ .i32 = @intCast(rc) };
                return;
            }
        }
    }

    const ctx_ptr = store.wasi_ctx orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
        return;
    };
    const ctx = @as(*WasiContext, @ptrCast(@alignCast(ctx_ptr)));

    var current_buf_offset: u64 = argv_buf_ptr;
    for (ctx.args.items, 0..) |arg_str, i| {
        const entry_offset = @as(u64, argv_ptr) + @as(u64, i) * 4;
        if (entry_offset + 4 > mem.len) {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
            return;
        }
        const buf_off_u32 = std.math.cast(u32, current_buf_offset) orelse {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
            return;
        };
        std.mem.writeInt(u32, mem[@intCast(entry_offset)..][0..4], buf_off_u32, .little);

        if (current_buf_offset + arg_str.len + 1 > mem.len) {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
            return;
        }
        const start: usize = @intCast(current_buf_offset);
        @memcpy(mem[start .. start + arg_str.len], arg_str);
        mem[start + arg_str.len] = 0;
        current_buf_offset += @as(u64, arg_str.len) + 1;
    }

    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
}
