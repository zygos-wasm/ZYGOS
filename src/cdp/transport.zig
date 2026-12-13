//! cdp/transport.zig - CDP Low-Level Network Transport and Protocol Framing
const std = @import("std");
const vm = @import("../vm.zig");
const builtin = @import("builtin");
const types = @import("../types.zig");
const Value = types.Value;
const Opcode = @import("../opcodes.zig").Opcode;

pub const SocketHandle = usize;
pub const INVALID_HANDLE: SocketHandle = std.math.maxInt(usize);

const winsock = struct {
    extern "ws2_32" fn WSAStartup(wVersionRequired: u16, lpWSAData: *anyopaque) callconv(.winapi) i32;
    extern "ws2_32" fn WSACleanup() callconv(.winapi) i32;
    extern "ws2_32" fn socket(af: i32, tp: i32, proto: i32) callconv(.winapi) usize;
    extern "ws2_32" fn bind(s: usize, addr: *const anyopaque, addrlen: i32) callconv(.winapi) i32;
    extern "ws2_32" fn listen(s: usize, backlog: i32) callconv(.winapi) i32;
    extern "ws2_32" fn accept(s: usize, addr: ?*anyopaque, addrlen: ?*i32) callconv(.winapi) usize;
    extern "ws2_32" fn connect(s: usize, addr: *const anyopaque, addrlen: i32) callconv(.winapi) i32;
    extern "ws2_32" fn send(s: usize, buf: [*]const u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn recv(s: usize, buf: [*]u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn closesocket(s: usize) callconv(.winapi) i32;
    extern "ws2_32" fn setsockopt(s: usize, level: i32, optname: i32, optval: [*]const u8, optlen: i32) callconv(.winapi) i32;
    extern "ws2_32" fn shutdown(s: usize, how: i32) callconv(.winapi) i32;
    extern "ws2_32" fn getsockname(s: usize, addr: *anyopaque, addrlen: *i32) callconv(.winapi) i32;
};

const WinSockAddr = extern struct {
    family: u16,
    port: u16,
    addr: u32,
    zero: [8]u8,
};

pub fn netSocket() !SocketHandle {
    if (comptime builtin.os.tag == .freestanding) {
        return error.SocketError;
    } else if (comptime builtin.os.tag == .windows) {
        var wsaData: [512]u8 = undefined;
        if (winsock.WSAStartup(0x0202, &wsaData) != 0) return error.SocketError;
        const s = winsock.socket(2, 1, 6); // AF_INET=2, SOCK_STREAM=1, IPPROTO_TCP=6
        if (s == INVALID_HANDLE) {
            _ = winsock.WSACleanup();
            return error.SocketError;
        }
        return s;
    } else {
        const s = std.posix.system.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, std.posix.IPPROTO.TCP);
        if (comptime @typeInfo(@TypeOf(s)).int.signedness == .unsigned) {
            if (std.os.linux.errno(s) != .SUCCESS) return error.SocketError;
            return @intCast(s);
        } else {
            if (s < 0) return error.SocketError;
            return @intCast(s);
        }
    }
}

pub fn netGetSockPort(fd: SocketHandle) u16 {
    if (comptime builtin.os.tag == .windows) {
        var addr: WinSockAddr = undefined;
        var len: i32 = @sizeOf(WinSockAddr);
        if (winsock.getsockname(fd, @ptrCast(&addr), &len) == 0) {
            return std.mem.bigToNative(u16, addr.port);
        }
    } else {
        var addr: std.posix.sockaddr.in = undefined;
        var len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.in);
        const c = struct {
            pub extern "c" fn getsockname(sockfd: std.posix.socket_t, addr: ?*anyopaque, addrlen: *std.posix.socklen_t) c_int;
        };
        if (c.getsockname(@intCast(fd), @ptrCast(&addr), &len) == 0) {
            return std.mem.bigToNative(u16, addr.port);
        }
    }
    return 0;
}

pub fn netClose(fd: SocketHandle) void {
    if (fd == INVALID_HANDLE) return;
    if (comptime builtin.os.tag == .windows) {
        _ = winsock.closesocket(fd);
        _ = winsock.WSACleanup();
    } else {
        const c = struct {
            pub extern "c" fn close(fd: std.posix.socket_t) c_int;
        };
        _ = c.close(@intCast(fd));
    }
}

pub fn netShutdown(fd: SocketHandle) void {
    if (fd == INVALID_HANDLE) return;
    if (comptime builtin.os.tag == .windows) {
        _ = winsock.shutdown(fd, 2); // SD_BOTH
    } else {
        const c = struct {
            pub extern "c" fn shutdown(sockfd: std.posix.socket_t, how: c_int) c_int;
        };
        _ = c.shutdown(@intCast(fd), 2); // SHUT_RDWR
    }
}

pub fn netBind(fd: SocketHandle, port: u16) !void {
    if (comptime builtin.os.tag == .windows) {
        const opt: i32 = 1;
        _ = winsock.setsockopt(fd, 0xffff, 4, @ptrCast(&opt), 4); // SOL_SOCKET, SO_REUSEADDR
        var addr: WinSockAddr = .{
            .family = 2,
            .port = std.mem.nativeToBig(u16, port),
            .addr = 0x0100007f, // 127.0.0.1 (Loopback strictly)
            .zero = @splat(0),
        };
        if (winsock.bind(fd, &addr, @sizeOf(WinSockAddr)) != 0) return error.BindError;
        if (winsock.listen(fd, 5) != 0) return error.ListenError;
    } else {
        const opt: i32 = 1;
        const fd_i32: i32 = @intCast(fd);
        try std.posix.setsockopt(fd_i32, std.posix.SOL.SOCKET, std.posix.SO.REUSEADDR, std.mem.asBytes(&opt));
        var addr = std.posix.sockaddr.in{
            .family = std.posix.AF.INET,
            .port = std.mem.nativeToBig(u16, port),
            .addr = 0x0100007f, // 127.0.0.1 (Loopback strictly)
            .zero = @splat(0),
        };
        const c = struct {
            pub extern "c" fn bind(sockfd: std.posix.socket_t, addr: ?*const anyopaque, addrlen: std.posix.socklen_t) c_int;
            pub extern "c" fn listen(sockfd: std.posix.socket_t, backlog: c_int) c_int;
        };
        if (c.bind(fd_i32, @ptrCast(&addr), @sizeOf(@TypeOf(addr))) < 0) return error.BindError;
        if (c.listen(fd_i32, 5) < 0) return error.ListenError;
    }
}

pub fn netAccept(fd: SocketHandle) !SocketHandle {
    if (comptime builtin.os.tag == .windows) {
        const client = winsock.accept(fd, null, null);
        if (client == INVALID_HANDLE) return error.AcceptError;
        var wsaData: [512]u8 = undefined;
        if (winsock.WSAStartup(0x0202, &wsaData) != 0) {
            _ = winsock.closesocket(client);
            return error.AcceptError;
        }
        return client;
    } else {
        var cli_addr: std.posix.sockaddr = undefined;
        var cli_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr);
        const c = struct {
            pub extern "c" fn accept(sockfd: std.posix.socket_t, addr: ?*anyopaque, addrlen: ?*std.posix.socklen_t) std.posix.socket_t;
        };
        const s = c.accept(@intCast(fd), &cli_addr, &cli_len);
        if (s == -1) return error.AcceptError;
        return @intCast(s);
    }
}

pub fn netSendAll(fd: SocketHandle, data: []const u8) !void {
    if (comptime builtin.os.tag == .windows) {
        var sent: usize = 0;
        while (sent < data.len) {
            const chunk_len: i32 = @intCast(@min(data.len - sent, @as(usize, std.math.maxInt(i32))));
            const n = winsock.send(fd, data.ptr + sent, chunk_len, 0);
            if (n <= 0) return error.SendError;
            sent += @intCast(n);
        }
    } else {
        var sent: usize = 0;
        const c = struct {
            pub extern "c" fn send(sockfd: std.posix.socket_t, buf: [*]const u8, len: usize, flags: c_int) isize;
        };
        while (sent < data.len) {
            const n = c.send(@intCast(fd), data.ptr + sent, data.len - sent, 0);
            if (n <= 0) return error.SendError;
            sent += @intCast(n);
        }
    }
}

pub fn netRecv(fd: SocketHandle, buf: []u8) !usize {
    if (comptime builtin.os.tag == .windows) {
        const chunk_len: i32 = @intCast(@min(buf.len, @as(usize, std.math.maxInt(i32))));
        const n = winsock.recv(fd, buf.ptr, chunk_len, 0);
        if (n < 0) return error.RecvError;
        return @intCast(n);
    } else {
        const c = struct {
            pub extern "c" fn recv(sockfd: std.posix.socket_t, buf: [*]u8, len: usize, flags: c_int) isize;
        };
        const n = c.recv(@intCast(fd), buf.ptr, buf.len, 0);
        if (n < 0) return error.RecvError;
        return @intCast(n);
    }
}

pub fn netConnect127(fd: SocketHandle, port: u16) void {
    if (comptime builtin.os.tag == .windows) {
        var addr: WinSockAddr = .{
            .family = 2,
            .port = std.mem.nativeToBig(u16, port),
            .addr = 0x0100007f, // 127.0.0.1
            .zero = @splat(0),
        };
        _ = winsock.connect(fd, &addr, @sizeOf(WinSockAddr));
    } else {
        var addr = std.posix.sockaddr.in{
            .family = std.posix.AF.INET,
            .port = std.mem.nativeToBig(u16, port),
            .addr = 0x0100007f,
            .zero = @splat(0),
        };
        const c = struct {
            pub extern "c" fn connect(sockfd: std.posix.socket_t, addr: ?*const anyopaque, addrlen: std.posix.socklen_t) c_int;
        };
        _ = c.connect(@intCast(fd), @ptrCast(&addr), @sizeOf(@TypeOf(addr)));
    }
}

// ── LEB128 Helpers ──
pub fn readUleb128(code: []const u8, pc: *usize) u32 {
    var result: u32 = 0;
    var shift: u8 = 0;
    while (pc.* < code.len) {
        const byte = code[pc.*];
        pc.* += 1;
        result |= @as(u32, byte & 0x7f) << @intCast(shift);
        if ((byte & 0x80) == 0) break;
        shift += 7;
        if (shift >= 32) break;
    }
    return result;
}

pub fn readIleb128(code: []const u8, pc: *usize) i32 {
    var result: i32 = 0;
    var shift: u8 = 0;
    var byte: u8 = 0;
    while (pc.* < code.len) {
        byte = code[pc.*];
        pc.* += 1;
        result |= @as(i32, byte & 0x7f) << @intCast(shift);
        if ((byte & 0x80) == 0) break;
        shift += 7;
        if (shift >= 32) break;
    }
    if (shift < 32 and (byte & 0x40) != 0) {
        result |= -(@as(i32, 1) << @intCast(shift));
    }
    return result;
}

fn readMemArg(code: []const u8, pc: *usize, writer: anytype) !void {
    // Spec memarg order: align, then the memory index when the 0x40
    // flag is set (multi-memory), then the offset.
    const align_val = readUleb128(code, pc);
    if ((align_val & 0x40) != 0) {
        const mem_idx = readUleb128(code, pc);
        const offset_val = readUleb128(code, pc);
        try writer.print(" align={d} mem={d} offset={d}", .{ align_val & 0x3F, mem_idx, offset_val });
    } else {
        const offset_val = readUleb128(code, pc);
        try writer.print(" align={d} offset={d}", .{ align_val, offset_val });
    }
}

fn readBlockTypeDisasm(code: []const u8, pc: *usize, writer: anytype) !void {
    if (pc.* >= code.len) return;
    const bt = code[pc.*];
    pc.* += 1;
    if (bt == 0x63 or bt == 0x64) {
        const ht = readIleb128(code, pc);
        try writer.print(" (ref 0x{x:0>2} {d})", .{ bt, ht });
    } else if (bt == 0x40 or (bt >= 0x68 and bt <= 0x7F)) {
        try writer.print(" (type 0x{x:0>2})", .{bt});
    } else {
        pc.* -= 1;
        const type_idx = readIleb128(code, pc);
        try writer.print(" (type {d})", .{type_idx});
    }
}

fn readFxHandlersDisasm(code: []const u8, pc: *usize, writer: anytype) !void {
    const num_handlers = readUleb128(code, pc);
    try writer.print(" handlers={d}", .{num_handlers});
    var i: u32 = 0;
    while (i < num_handlers and pc.* < code.len) : (i += 1) {
        const kind = code[pc.*];
        pc.* += 1;
        if (kind == 0x00) {
            _ = readUleb128(code, pc);
            _ = readUleb128(code, pc);
        } else if (kind == 0x01) {
            _ = readUleb128(code, pc);
        }
    }
}

// ── Disassembler ──
pub fn disassembleInstruction(code: []const u8, pc: *usize, writer: anytype) !void {
    if (pc.* >= code.len) return;
    const byte = code[pc.*];
    pc.* += 1;

    switch (byte) {
        0xD0 => { // ref.null
            const ht = readIleb128(code, pc);
            try writer.print("ref.null {d}", .{ht});
            return;
        },
        0xD1 => {
            try writer.writeAll("ref.is_null");
            return;
        },
        0xD2 => {
            const idx = readUleb128(code, pc);
            try writer.print("ref.func {d}", .{idx});
            return;
        },
        0xD3 => {
            try writer.writeAll("ref.eq");
            return;
        },
        0xD4 => {
            try writer.writeAll("ref.as_non_null");
            return;
        },
        0xD5 => {
            const lbl = readUleb128(code, pc);
            try writer.print("br_on_null {d}", .{lbl});
            return;
        },
        0xD6 => {
            const lbl = readUleb128(code, pc);
            try writer.print("br_on_non_null {d}", .{lbl});
            return;
        },
        0x14 => {
            const idx = readUleb128(code, pc);
            try writer.print("call_ref {d}", .{idx});
            return;
        },
        0x15 => {
            const idx = readUleb128(code, pc);
            try writer.print("return_call_ref {d}", .{idx});
            return;
        },
        0x25 => {
            const idx = readUleb128(code, pc);
            try writer.print("table.get {d}", .{idx});
            return;
        },
        0x26 => {
            const idx = readUleb128(code, pc);
            try writer.print("table.set {d}", .{idx});
            return;
        },
        0xE0 => {
            const idx = readUleb128(code, pc);
            try writer.print("cont.new {d}", .{idx});
            return;
        },
        0xE1 => {
            const idx1 = readUleb128(code, pc);
            const idx2 = readUleb128(code, pc);
            try writer.print("cont.bind {d} {d}", .{ idx1, idx2 });
            return;
        },
        0xE2 => {
            const idx = readUleb128(code, pc);
            try writer.print("suspend {d}", .{idx});
            return;
        },
        0xE3 => {
            const idx = readUleb128(code, pc);
            try writer.print("resume {d}", .{idx});
            try readFxHandlersDisasm(code, pc, writer);
            return;
        },
        0xE4 => {
            const idx = readUleb128(code, pc);
            const tag = readUleb128(code, pc);
            try writer.print("resume_throw {d} {d}", .{ idx, tag });
            try readFxHandlersDisasm(code, pc, writer);
            return;
        },
        0xE5 => {
            const idx = readUleb128(code, pc);
            try writer.print("resume_throw_ref {d}", .{idx});
            try readFxHandlersDisasm(code, pc, writer);
            return;
        },
        0xE6 => {
            const idx1 = readUleb128(code, pc);
            const idx2 = readUleb128(code, pc);
            try writer.print("switch {d} {d}", .{ idx1, idx2 });
            return;
        },
        else => {},
    }

    const op = @as(Opcode, @fromBackingInt(@intCast(byte)));

    switch (op) {
        .@"unreachable", .nop, .block, .loop, .@"if", .@"else", .@"try", .@"catch", .throw, .rethrow, .end, .br, .br_if, .br_table, .@"return", .call, .call_indirect, .return_call, .return_call_indirect, .delegate, .catch_all, .try_table, .drop, .select, .select_t, .local_get, .local_set, .local_tee, .global_get, .global_set, .i32_load, .i64_load, .f32_load, .f64_load, .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u, .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u, .i32_store, .i64_store, .f32_store, .f64_store, .i32_store8, .i32_store16, .i64_store8, .i64_store16, .i64_store32, .memory_size, .memory_grow, .i32_const, .i64_const, .f32_const, .f64_const, .i32_eqz, .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u, .i64_eqz, .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u, .f32_eq, .f32_ne, .f32_lt, .f32_gt, .f32_le, .f32_ge, .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge, .i32_clz, .i32_ctz, .i32_popcnt, .i32_add, .i32_sub, .i32_mul, .i32_div_s, .i32_div_u, .i32_rem_s, .i32_rem_u, .i32_and, .i32_or, .i32_xor, .i32_shl, .i32_shr_s, .i32_shr_u, .i32_rotl, .i32_rotr, .i64_clz, .i64_ctz, .i64_popcnt, .i64_add, .i64_sub, .i64_mul, .i64_div_s, .i64_div_u, .i64_rem_s, .i64_rem_u, .i64_and, .i64_or, .i64_xor, .i64_shl, .i64_shr_s, .i64_shr_u, .i64_rotl, .i64_rotr, .f32_abs, .f32_neg, .f32_ceil, .f32_floor, .f32_trunc, .f32_nearest, .f32_sqrt, .f32_add, .f32_sub, .f32_mul, .f32_div, .f32_min, .f32_max, .f32_copysign, .f64_abs, .f64_neg, .f64_ceil, .f64_floor, .f64_trunc, .f64_nearest, .f64_sqrt, .f64_add, .f64_sub, .f64_mul, .f64_div, .f64_min, .f64_max, .f64_copysign, .i32_wrap_i64, .i32_trunc_f32_s, .i32_trunc_f32_u, .i32_trunc_f64_s, .i32_trunc_f64_u, .i64_extend_i32_s, .i64_extend_i32_u, .i64_trunc_f32_s, .i64_trunc_f32_u, .i64_trunc_f64_s, .i64_trunc_f64_u, .f32_convert_i32_s, .f32_convert_i32_u, .f32_convert_i64_s, .f32_convert_i64_u, .f32_demote_f64, .f64_convert_i32_s, .f64_convert_i32_u, .f64_convert_i64_s, .f64_convert_i64_u, .f64_promote_f32, .i32_reinterpret_f32, .i64_reinterpret_f64, .f32_reinterpret_i32, .f64_reinterpret_i64, .prefix_gc, .prefix_atomic, .prefix_bulk, .prefix_simd, .i32_extend8_s, .i32_extend16_s, .i64_extend8_s, .i64_extend16_s, .i64_extend32_s => {
            try writer.print("{s}", .{@tagName(op)});
        },
        // `else`, not `_`: the named WasmFX opcodes (cont_new and
        // friends) are not listed above — they return earlier, in the
        // byte switch — and an enum switch only compiles when every
        // named value is handled or an `else` prong is present.
        else => {
            try writer.print("db 0x{x:0>2}", .{byte});
            return;
        },
    }

    switch (op) {
        .block, .loop, .@"if", .@"try" => {
            try readBlockTypeDisasm(code, pc, writer);
        },
        .try_table => {
            try readBlockTypeDisasm(code, pc, writer);
            const catch_count = readUleb128(code, pc);
            try writer.print(" catches={d}", .{catch_count});
            var c_idx: u32 = 0;
            while (c_idx < catch_count and pc.* < code.len) : (c_idx += 1) {
                const kind = code[pc.*];
                pc.* += 1;
                if (kind == 0x00 or kind == 0x01) {
                    _ = readUleb128(code, pc);
                }
                _ = readUleb128(code, pc);
            }
        },
        .select_t => {
            const count = readUleb128(code, pc);
            try writer.print(" ({d})", .{count});
            var i: u32 = 0;
            while (i < count and pc.* < code.len) : (i += 1) {
                const vt = code[pc.*];
                pc.* += 1;
                if (vt == 0x63 or vt == 0x64) {
                    _ = readIleb128(code, pc);
                }
            }
        },
        .br, .br_if, .@"catch", .throw, .rethrow, .delegate, .return_call => {
            const idx = readUleb128(code, pc);
            try writer.print(" {d}", .{idx});
        },
        .br_table => {
            const count = readUleb128(code, pc);
            try writer.writeAll(" [");
            var i: u32 = 0;
            while (i < count and pc.* < code.len) : (i += 1) {
                const target = readUleb128(code, pc);
                if (i > 0) try writer.writeAll(", ");
                try writer.print("{d}", .{target});
            }
            const default_target = if (pc.* < code.len) readUleb128(code, pc) else 0;
            try writer.print("] default {d}", .{default_target});
        },
        .call => {
            const func_idx = readUleb128(code, pc);
            try writer.print(" {d}", .{func_idx});
        },
        .call_indirect, .return_call_indirect => {
            const type_idx = readUleb128(code, pc);
            const table_idx = readUleb128(code, pc);
            try writer.print(" type {d} table {d}", .{ type_idx, table_idx });
        },
        .local_get, .local_set, .local_tee, .global_get, .global_set, .memory_size, .memory_grow => {
            const idx = readUleb128(code, pc);
            try writer.print(" {d}", .{idx});
        },
        .i32_load, .i64_load, .f32_load, .f64_load, .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u, .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u, .i32_store, .i64_store, .f32_store, .f64_store, .i32_store8, .i32_store16, .i64_store8, .i64_store16, .i64_store32 => {
            try readMemArg(code, pc, writer);
        },
        .i32_const => {
            const val = readIleb128(code, pc);
            try writer.print(" {d}", .{val});
        },
        .i64_const => {
            var result: i64 = 0;
            var shift: u8 = 0;
            var b: u8 = 0;
            while (pc.* < code.len) {
                b = code[pc.*];
                pc.* += 1;
                if (shift < 64) {
                    result |= @as(i64, b & 0x7f) << @intCast(shift);
                }
                if ((b & 0x80) == 0) break;
                shift += 7;
                if (shift >= 64) break;
            }
            if (shift < 64 and (b & 0x40) != 0) {
                result |= -(@as(i64, 1) << @intCast(shift));
            }
            try writer.print(" {d}", .{result});
        },
        .f32_const => {
            if (pc.* + 4 <= code.len) {
                const bits = std.mem.readInt(u32, code[pc.*..][0..4], .little);
                pc.* += 4;
                try writer.print(" {d}", .{@as(f32, @bitCast(bits))});
            }
        },
        .f64_const => {
            if (pc.* + 8 <= code.len) {
                const bits = std.mem.readInt(u64, code[pc.*..][0..8], .little);
                pc.* += 8;
                try writer.print(" {d}", .{@as(f64, @bitCast(bits))});
            }
        },
        .prefix_gc => {
            const sub_op = readUleb128(code, pc);
            try writer.print(".0x{x:0>2}", .{sub_op});
            switch (sub_op) {
                0x00, 0x01, 0x06, 0x07, 0x0B, 0x0C, 0x0D, 0x0E, 0x10, 0x11, 0x13, 0x14, 0x15, 0x16, 0x18 => {
                    const idx = readUleb128(code, pc);
                    try writer.print(" {d}", .{idx});
                },
                0x20, 0x21, 0x22, 0x23 => {
                    const ht = readIleb128(code, pc);
                    try writer.print(" {d}", .{ht});
                },
                0x02, 0x03, 0x04, 0x05, 0x08, 0x09, 0x0A, 0x12, 0x19, 0x1A, 0x1B => {
                    const idx1 = readUleb128(code, pc);
                    const idx2 = readUleb128(code, pc);
                    try writer.print(" {d} {d}", .{ idx1, idx2 });
                },
                0x24, 0x25 => {
                    if (pc.* < code.len) pc.* += 1;
                    const lbl = readUleb128(code, pc);
                    const rt1 = readIleb128(code, pc);
                    const rt2 = readIleb128(code, pc);
                    try writer.print(" {d} {d} {d}", .{ lbl, rt1, rt2 });
                },
                else => {},
            }
        },
        .prefix_bulk => {
            const sub_op = readUleb128(code, pc);
            try writer.print(".{d}", .{sub_op});
            switch (sub_op) {
                0...7 => {},
                8, 10, 12, 14 => {
                    const idx1 = readUleb128(code, pc);
                    const idx2 = readUleb128(code, pc);
                    try writer.print(" {d} {d}", .{ idx1, idx2 });
                },
                9, 11, 13, 15, 16, 17 => {
                    const idx = readUleb128(code, pc);
                    try writer.print(" {d}", .{idx});
                },
                else => {},
            }
        },
        .prefix_simd => {
            const sub_op = readUleb128(code, pc);
            try writer.print(".0x{x:0>2}", .{sub_op});
            switch (sub_op) {
                0...11, 92, 93 => try readMemArg(code, pc, writer),
                12, 13 => {
                    const adv = @min(@as(usize, 16), code.len - pc.*);
                    pc.* += adv;
                },
                21...34 => {
                    if (pc.* < code.len) {
                        const lane = code[pc.*];
                        pc.* += 1;
                        try writer.print(" lane={d}", .{lane});
                    }
                },
                84...91 => {
                    try readMemArg(code, pc, writer);
                    if (pc.* < code.len) {
                        const lane = code[pc.*];
                        pc.* += 1;
                        try writer.print(" lane={d}", .{lane});
                    }
                },
                else => {},
            }
        },
        .prefix_atomic => {
            const sub_op = readUleb128(code, pc);
            try writer.print(".0x{x:0>2}", .{sub_op});
            if (sub_op == 0x03) {
                if (pc.* < code.len) pc.* += 1;
            } else if (sub_op == 0x50) {
                const idx = readUleb128(code, pc);
                try writer.print(" {d}", .{idx});
            } else {
                try readMemArg(code, pc, writer);
            }
        },
        else => {},
    }
}

// ── WebSocket accept calculation ──
pub fn computeWebSocketAccept(key: []const u8, out_buf: *[28]u8) !void {
    const magic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
    var input_buf: [128]u8 = undefined;
    if (key.len > input_buf.len - magic.len) return error.KeyTooLong;
    @memcpy(input_buf[0..key.len], key);
    @memcpy(input_buf[key.len .. key.len + magic.len], magic);
    const input = input_buf[0 .. key.len + magic.len];

    var sha1 = std.crypto.hash.Sha1.init(.{});
    sha1.update(input);
    var hash: [20]u8 = undefined;
    sha1.final(&hash);

    _ = std.base64.standard.Encoder.encode(out_buf, &hash);
}

// ── WebSocket Frame Transmitter ──
pub fn sendWebSocketFrameOpcode(fd: SocketHandle, opcode: u8, payload: []const u8) !void {
    var header: [10]u8 = undefined;
    header[0] = 0x80 | (opcode & 0x0F); // FIN + opcode
    var header_len: usize = 2;
    if (payload.len < 126) {
        header[1] = @intCast(payload.len);
    } else if (payload.len <= 65535) {
        header[1] = 126;
        std.mem.writeInt(u16, header[2..4], @intCast(payload.len), .big);
        header_len = 4;
    } else {
        header[1] = 127;
        std.mem.writeInt(u64, header[2..10], payload.len, .big);
        header_len = 10;
    }
    try netSendAll(fd, header[0..header_len]);
    if (payload.len > 0) {
        try netSendAll(fd, payload);
    }
}

pub fn sendWebSocketFrame(fd: SocketHandle, payload: []const u8) !void {
    try sendWebSocketFrameOpcode(fd, 0x01, payload);
}

// ── Value Formatter ──
pub fn formatValue(val: Value, buf: []u8) []const u8 {
    return switch (val) {
        .i32 => |v| std.fmt.bufPrint(buf, "{d}", .{v}) catch "0",
        .i64 => |v| std.fmt.bufPrint(buf, "{d}", .{v}) catch "0",
        .f32 => |v| std.fmt.bufPrint(buf, "{d}", .{v}) catch "0.0",
        .f64 => |v| std.fmt.bufPrint(buf, "{d}", .{v}) catch "0.0",
        .v128 => |v| std.fmt.bufPrint(buf, "v128:{x}", .{v}) catch "v128",
        .funcref => |v| if (v) |idx| std.fmt.bufPrint(buf, "funcref({d})", .{idx}) catch "funcref" else "null",
        .externref => |v| if (v) |idx| std.fmt.bufPrint(buf, "externref({d})", .{idx}) catch "externref" else "null",
        .i31ref => |v| std.fmt.bufPrint(buf, "i31({d})", .{v}) catch "i31",
        else => "ref",
    };
}

pub fn sleepMs(ms: u32) void {
    if (comptime builtin.os.tag == .windows) {
        const kernel32 = struct {
            pub extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
        };
        kernel32.Sleep(ms);
    } else {
        // In this Zig version std.posix has no nanosleep, and the C
        // timespec layout differs per target: Linux names the fields
        // `sec`/`nsec`, the other POSIX targets use `tv_sec`/`tv_nsec`.
        // Call the C nanosleep with the same duration in the layout of
        // the target.
        var ts: std.c.timespec = undefined;
        if (builtin.os.tag == .linux) {
            ts = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
        } else {
            ts = .{ .tv_sec = @intCast(ms / 1000), .tv_nsec = @intCast((ms % 1000) * 1_000_000) };
        }
        _ = std.c.nanosleep(&ts, null);
    }
}

pub fn mutexLock(m: *std.atomic.Mutex) void {
    while (!m.tryLock()) {
        std.Thread.yield() catch {};
    }
}

pub const ArrayListWriter = struct {
    list: *std.ArrayListUnmanaged(u8),
    allocator: std.mem.Allocator,

    pub const Error = error{OutOfMemory};

    pub fn writeAll(self: ArrayListWriter, bytes: []const u8) Error!void {
        try self.list.appendSlice(self.allocator, bytes);
    }

    pub fn writeByte(self: ArrayListWriter, byte: u8) Error!void {
        try self.list.append(self.allocator, byte);
    }

    pub fn print(self: ArrayListWriter, comptime fmt: []const u8, args: anytype) Error!void {
        const formatted = std.fmt.allocPrint(self.allocator, fmt, args) catch return error.OutOfMemory;
        defer self.allocator.free(formatted);
        try self.list.appendSlice(self.allocator, formatted);
    }
};

// ── CDP Bridge ──
