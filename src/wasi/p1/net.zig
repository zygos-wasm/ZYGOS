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
const WasiContext = p1_types.WasiContext;
const getMemory = fs_io.getMemory;

pub fn wasi_sock_send(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    const sock_idx = args[0].i32;
    const iovs_ptr = @as(u32, @bitCast(args[1].i32));
    const iovs_len = @as(u32, @bitCast(args[2].i32));
    const nsent_ptr = @as(u32, @bitCast(args[3].i32));

    const mem = getMemory(store) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    };

    if (@as(u64, nsent_ptr) + 4 > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    const backend_opt = p1_types.resolveHostBackend(userdata, store);
    if (store.wasi_ctx == null or (backend_opt != null and @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?))).nested_forward_all)) {
        if (backend_opt) |backend| {
            if (backend.sock_send_fn) |cb| {
                const slices = allocator.alloc([]const u8, iovs_len) catch {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.nomem)) };
                    return;
                };
                defer allocator.free(slices);
                var idx: u32 = 0;
                while (idx < iovs_len) : (idx += 1) {
                    const iov_off_u64 = @as(u64, iovs_ptr) + @as(u64, idx) * 8;
                    if (iov_off_u64 + 8 > mem.len) {
                        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                        return;
                    }
                    const iov_off: usize = @intCast(iov_off_u64);
                    const bptr = std.mem.readInt(u32, mem[iov_off..][0..4], .little);
                    const blen = std.mem.readInt(u32, mem[iov_off + 4 ..][0..4], .little);
                    if (@as(u64, bptr) + @as(u64, blen) > mem.len) {
                        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                        return;
                    }
                    slices[idx] = mem[bptr .. bptr + blen];
                }
                var nsent: u32 = 0;
                const rc = cb(backend.opaque_ctx, sock_idx, slices, 0, &nsent);
                if (rc == @backingInt(WasiError.success)) {
                    std.mem.writeInt(u32, mem[nsent_ptr..][0..4], nsent, .little);
                }
                results[0] = .{ .i32 = @intCast(rc) };
                return;
            }
        }
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }
    const ctx = @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?)));

    ctx.lockSockets();
    defer ctx.socket_mutex.unlock();

    if (sock_idx < 0 or @as(usize, @intCast(sock_idx)) >= ctx.sockets.items.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    const socket = ctx.sockets.items[@intCast(sock_idx)];

    if (ctx.max_connections > 0 and ctx.sockets.items.len > ctx.max_connections) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    if (ctx.allowed_ips) |ips| {
        var allowed = false;
        for (ips) |ip| {
            if (std.mem.eql(u8, ip, socket.addr)) {
                allowed = true;
                break;
            }
        }
        if (!allowed) {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.perm)) };
            return;
        }
    }

    if (ctx.allowed_ports) |ports| {
        var allowed = false;
        for (ports) |port| {
            if (port == socket.port) {
                allowed = true;
                break;
            }
        }
        if (!allowed) {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.perm)) };
            return;
        }
    }

    if (socket.os_handle < 0) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    var total_sent: usize = 0;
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
        var bytes_sent: isize = 0;
        if (comptime builtin.os.tag == .windows) {
            const ws2_32 = struct {
                pub extern "ws2_32" fn send(s: std.posix.socket_t, b: [*]const u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
            };
            const s: std.posix.socket_t = @ptrFromInt(@as(usize, @intCast(socket.os_handle)));
            const chunk_len: c_int = @intCast(@min(buf.len, std.math.maxInt(c_int)));
            const r = ws2_32.send(s, buf.ptr, chunk_len, 0);
            if (r < 0) {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                return;
            }
            bytes_sent = r;
        } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
            const msg_flags: c_uint = if (@hasDecl(std.posix.MSG, "NOSIGNAL")) @intCast(std.posix.MSG.NOSIGNAL) else 0;
            const r = std.c.send(@intCast(socket.os_handle), buf.ptr, buf.len, msg_flags);
            if (r < 0) {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                return;
            }
            bytes_sent = @intCast(r);
        } else {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.nosys)) };
            return;
        }
        total_sent += @intCast(bytes_sent);
        if (bytes_sent < buf_len) break;
    }
    const total_sent_u32 = std.math.cast(u32, total_sent) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.overflow)) };
        return;
    };
    std.mem.writeInt(u32, mem[nsent_ptr..][0..4], total_sent_u32, .little);

    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
}

pub fn wasi_sock_recv(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    const sock_idx = args[0].i32;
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

    const backend_opt = p1_types.resolveHostBackend(userdata, store);
    if (store.wasi_ctx == null or (backend_opt != null and @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?))).nested_forward_all)) {
        if (backend_opt) |backend| {
            if (backend.sock_recv_fn) |cb| {
                const slices = allocator.alloc([]u8, iovs_len) catch {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.nomem)) };
                    return;
                };
                defer allocator.free(slices);
                var idx: u32 = 0;
                while (idx < iovs_len) : (idx += 1) {
                    const iov_off_u64 = @as(u64, iovs_ptr) + @as(u64, idx) * 8;
                    if (iov_off_u64 + 8 > mem.len) {
                        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                        return;
                    }
                    const iov_off: usize = @intCast(iov_off_u64);
                    const bptr = std.mem.readInt(u32, mem[iov_off..][0..4], .little);
                    const blen = std.mem.readInt(u32, mem[iov_off + 4 ..][0..4], .little);
                    if (@as(u64, bptr) + @as(u64, blen) > mem.len) {
                        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                        return;
                    }
                    slices[idx] = mem[bptr .. bptr + blen];
                }
                var nread: u32 = 0;
                const rc = cb(backend.opaque_ctx, sock_idx, slices, 0, &nread);
                if (rc == @backingInt(WasiError.success)) {
                    std.mem.writeInt(u32, mem[nread_ptr..][0..4], nread, .little);
                }
                results[0] = .{ .i32 = @intCast(rc) };
                return;
            }
        }
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }
    const ctx = @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?)));

    ctx.lockSockets();
    defer ctx.socket_mutex.unlock();

    if (sock_idx < 0 or @as(usize, @intCast(sock_idx)) >= ctx.sockets.items.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
    }

    const socket = ctx.sockets.items[@intCast(sock_idx)];

    if (ctx.max_connections > 0 and ctx.sockets.items.len > ctx.max_connections) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    if (ctx.allowed_ips) |ips| {
        var allowed = false;
        for (ips) |ip| {
            if (std.mem.eql(u8, ip, socket.addr)) {
                allowed = true;
                break;
            }
        }
        if (!allowed) {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.perm)) };
            return;
        }
    }

    if (ctx.allowed_ports) |ports| {
        var allowed = false;
        for (ports) |port| {
            if (port == socket.port) {
                allowed = true;
                break;
            }
        }
        if (!allowed) {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.perm)) };
            return;
        }
    }

    if (socket.os_handle < 0) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.badf)) };
        return;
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
        var bytes_read: isize = 0;
        if (comptime builtin.os.tag == .windows) {
            const ws2_32 = struct {
                pub extern "ws2_32" fn recv(s: std.posix.socket_t, b: [*]u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
            };
            const s: std.posix.socket_t = @ptrFromInt(@as(usize, @intCast(socket.os_handle)));
            const chunk_len: c_int = @intCast(@min(buf.len, std.math.maxInt(c_int)));
            const r = ws2_32.recv(s, buf.ptr, chunk_len, 0);
            if (r < 0) {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                return;
            }
            bytes_read = r;
        } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
            const r = std.c.recv(@intCast(socket.os_handle), buf.ptr, buf.len, 0);
            if (r < 0) {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                return;
            }
            bytes_read = r;
        } else {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.nosys)) };
            return;
        }
        total_read += @intCast(bytes_read);
        if (bytes_read < buf_len) break;
    }
    const total_read_u32 = std.math.cast(u32, total_read) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.overflow)) };
        return;
    };
    std.mem.writeInt(u32, mem[nread_ptr..][0..4], total_read_u32, .little);

    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
}
