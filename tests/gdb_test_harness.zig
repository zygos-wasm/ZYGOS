const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const gdb = zygos.gdb;

pub const WinSockAddr = if (builtin.os.tag == .macos) extern struct {
    len: u8 = 16,
    family: u8,
    port: u16,
    addr: u32,
    zero: [8]u8,
} else extern struct {
    family: u16,
    port: u16,
    addr: u32,
    zero: [8]u8,
};

pub const winsock = if (builtin.os.tag == .windows) struct {
    pub extern "ws2_32" fn socket(af: i32, tp: i32, proto: i32) callconv(.winapi) usize;
    pub extern "ws2_32" fn connect(s: usize, addr: *const anyopaque, addrlen: i32) callconv(.winapi) i32;
    extern "ws2_32" fn send(s: usize, buf: [*]const u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn recv(s: usize, buf: [*]u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn closesocket(s: usize) callconv(.winapi) i32;
    extern "ws2_32" fn setsockopt(s: usize, level: i32, optname: i32, optval: [*]const u8, optlen: i32) callconv(.winapi) i32;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;
} else struct {};

pub fn closeSocket(fd: usize) void {
    if (comptime builtin.os.tag == .windows) {
        _ = winsock.closesocket(fd);
    } else {
        const c = struct {
            pub extern "c" fn close(fd: c_int) c_int;
        };
        _ = c.close(@intCast(fd));
    }
}

pub fn sendRawBytes(fd: usize, data: []const u8) !void {
    if (comptime builtin.os.tag == .windows) {
        var sent: usize = 0;
        while (sent < data.len) {
            const n = winsock.send(fd, data.ptr + sent, @intCast(data.len - sent), 0);
            if (n <= 0) return error.SendFailed;
            sent += @intCast(n);
        }
    } else {
        const c = struct {
            pub extern "c" fn send(sockfd: c_int, b: [*]const u8, len: usize, flags: c_int) isize;
        };
        var sent: usize = 0;
        while (sent < data.len) {
            const n = c.send(@intCast(fd), data.ptr + sent, data.len - sent, 0);
            if (n <= 0) return error.SendFailed;
            sent += @intCast(n);
        }
    }
}

const RecvByteResult = union(enum) {
    byte: u8,
    peer_closed,
    intr,
    timeout,
    fatal,
};

fn recvByteRaw(fd: usize) RecvByteResult {
    var b: [1]u8 = undefined;
    if (comptime builtin.os.tag == .windows) {
        const n = winsock.recv(fd, &b, 1, 0);
        if (n > 0) return .{ .byte = b[0] };
        if (n == 0) return .peer_closed;
        const wsa_err = winsock.WSAGetLastError();
        if (wsa_err == 10004) return .intr;
        if (wsa_err == 10060 or wsa_err == 10035) return .timeout;
        return .fatal;
    } else {
        const c = struct {
            pub extern "c" fn recv(sockfd: c_int, b: [*]u8, len: usize, flags: c_int) isize;
        };
        const n = c.recv(@intCast(fd), &b, 1, 0);
        if (n > 0) return .{ .byte = b[0] };
        if (n == 0) return .peer_closed;
        const errno_val = std.c._errno().*;
        if (errno_val == @backingInt(std.posix.E.INTR)) return .intr;
        if (errno_val == @backingInt(std.posix.E.AGAIN)) return .timeout;
        if (comptime @hasField(std.posix.E, "WOULDBLOCK")) {
            if (errno_val == @backingInt(std.posix.E.WOULDBLOCK)) return .timeout;
        }
        return .fatal;
    }
}

pub fn recvByte(fd: usize) !u8 {
    while (true) {
        switch (recvByteRaw(fd)) {
            .byte => |ch| return ch,
            .intr => continue,
            .peer_closed, .timeout, .fatal => return error.RecvFailed,
        }
    }
}

fn sleepMsBackoff(ms: u32) void {
    if (comptime builtin.os.tag == .windows) {
        const k32 = struct {
            extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
        };
        k32.Sleep(ms);
    } else {
        const c = struct {
            const Timespec = extern struct { sec: isize, nsec: isize };
            extern "c" fn nanosleep(req: *const Timespec, rem: ?*Timespec) c_int;
        };
        const req = c.Timespec{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
        _ = c.nanosleep(&req, null);
    }
}

pub fn recvByteWithState(fd: usize, gdb_server: ?*gdb.GdbState, max_wait_ms: u64) !u8 {
    const start_ns = zygos.telemetry.getNsTimestamp();
    const max_wait_ns = max_wait_ms * 1_000_000;
    var backoff_ms: u32 = 5;
    while (true) {
        switch (recvByteRaw(fd)) {
            .byte => |ch| return ch,
            .intr => continue,
            .peer_closed, .fatal => return error.RecvFailed,
            .timeout => {
                if (gdb_server) |srv| {
                    if (!srv.running.load(.acquire)) return error.RecvFailed;
                }
                if (zygos.telemetry.getNsTimestamp() -| start_ns >= max_wait_ns) {
                    return error.RecvFailed;
                }
                sleepMsBackoff(backoff_ms);
                backoff_ms = @min(backoff_ms * 2, 50);
            },
        }
    }
}

fn recvGdbPacketRest(fd: usize, out_buf: []u8, gdb_server: ?*gdb.GdbState, max_wait_ms: u64) ![]const u8 {
    var len: usize = 0;
    var calc_sum: u8 = 0;
    while (true) {
        const b = try recvByteWithState(fd, gdb_server, max_wait_ms);
        if (b == '#') break;
        calc_sum +%= b;
        if (len >= out_buf.len) return error.BufferTooSmall;
        out_buf[len] = b;
        len += 1;
    }
    const c_hi = try recvByteWithState(fd, gdb_server, max_wait_ms);
    const c_lo = try recvByteWithState(fd, gdb_server, max_wait_ms);
    const expected_sum = try std.fmt.parseInt(u8, &[_]u8{ c_hi, c_lo }, 16);
    try std.testing.expectEqual(calc_sum, expected_sum);
    try sendRawBytes(fd, "+");
    return out_buf[0..len];
}

pub fn recvGdbPacketWithState(
    fd: usize,
    out_buf: []u8,
    expect_ack: bool,
    gdb_server: ?*gdb.GdbState,
    max_wait_ms: u64,
) ![]const u8 {
    if (expect_ack) {
        while (true) {
            const ack = try recvByteWithState(fd, gdb_server, max_wait_ms);
            if (ack == '+') break;
            if (ack == '-') return error.NackReceived;
        }
    }
    while (true) {
        if ((try recvByteWithState(fd, gdb_server, max_wait_ms)) == '$') break;
    }
    return recvGdbPacketRest(fd, out_buf, gdb_server, max_wait_ms);
}

pub fn pollGdbPacketUntilWorkerDone(
    fd: usize,
    out_buf: []u8,
    gdb_server: *gdb.GdbState,
    worker_completed: *const std.atomic.Value(bool),
    max_wait_ms: u64,
) !?[]const u8 {
    setRecvTimeout(fd, 200);
    defer setRecvTimeout(fd, 10000);
    const start_ns = zygos.telemetry.getNsTimestamp();
    const max_wait_ns = max_wait_ms * 1_000_000;
    var backoff_ms: u32 = 5;
    while (true) {
        switch (recvByteRaw(fd)) {
            .byte => |ch| {
                if (ch == '$') {
                    setRecvTimeout(fd, 10000);
                    return try recvGdbPacketRest(fd, out_buf, gdb_server, max_wait_ms);
                }
            },
            .intr => continue,
            .peer_closed, .fatal => return error.RecvFailed,
            .timeout => {
                if (worker_completed.load(.acquire)) return null;
                if (!gdb_server.running.load(.acquire)) return error.RecvFailed;
                if (zygos.telemetry.getNsTimestamp() -| start_ns >= max_wait_ns) return null;
                sleepMsBackoff(backoff_ms);
                backoff_ms = @min(backoff_ms * 2, 50);
            },
        }
    }
}

pub fn sendGdbPacket(fd: usize, payload: []const u8) !void {
    var checksum: u8 = 0;
    for (payload) |b| checksum +%= b;
    var buf: [8192]u8 = undefined;
    const pkt = try std.fmt.bufPrint(&buf, "${s}#{x:0>2}", .{ payload, checksum });
    try sendRawBytes(fd, pkt);
}

pub fn recvGdbPacket(fd: usize, out_buf: []u8, expect_ack: bool) ![]const u8 {
    if (expect_ack) {
        while (true) {
            const ack = try recvByte(fd);
            if (ack == '+') break;
            if (ack == '-') return error.NackReceived;
        }
    }
    while (true) {
        if ((try recvByte(fd)) == '$') break;
    }
    var len: usize = 0;
    var calc_sum: u8 = 0;
    while (true) {
        const b = try recvByte(fd);
        if (b == '#') break;
        calc_sum +%= b;
        if (len >= out_buf.len) return error.BufferTooSmall;
        out_buf[len] = b;
        len += 1;
    }
    const c_hi = try recvByte(fd);
    const c_lo = try recvByte(fd);
    const expected_sum = (try std.fmt.parseInt(u8, &[_]u8{ c_hi, c_lo }, 16));
    try std.testing.expectEqual(calc_sum, expected_sum);
    try sendRawBytes(fd, "+");
    return out_buf[0..len];
}

pub fn setRecvTimeout(fd: usize, timeout_ms: u32) void {
    if (comptime builtin.os.tag == .windows) {
        const tv_ms: u32 = timeout_ms;
        _ = winsock.setsockopt(fd, 0xffff, 0x1006, @ptrCast(&tv_ms), @sizeOf(u32));
    } else {
        const TimeVal = extern struct { tv_sec: isize, tv_usec: isize };
        const tv = TimeVal{
            .tv_sec = @intCast(timeout_ms / 1000),
            .tv_usec = @intCast((timeout_ms % 1000) * 1000),
        };
        const c = struct {
            pub extern "c" fn setsockopt(sockfd: c_int, level: c_int, optname: c_int, optval: *const anyopaque, optlen: u32) c_int;
        };
        _ = c.setsockopt(@intCast(fd), std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, &tv, @sizeOf(TimeVal));
    }
}

pub fn parseRegSlot(resp: []const u8, idx: usize) u64 {
    var v: u64 = 0;
    for (0..8) |j| {
        const pair = resp[idx * 16 + j * 2 .. idx * 16 + j * 2 + 2];
        const b = std.fmt.parseInt(u8, pair, 16) catch 0;
        v |= @as(u64, b) << @intCast(j * 8);
    }
    return v;
}

/// Reads nbytes of a register field out of a canonical 'g' reply:
/// the field starts at byte_off in the register image, which is hex
/// chars byte_off*2 in the reply, little-endian.
pub fn parseRegBytes(resp: []const u8, byte_off: usize, nbytes: usize) !u64 {
    var v: u64 = 0;
    for (0..nbytes) |j| {
        const pair = resp[(byte_off + j) * 2 .. (byte_off + j) * 2 + 2];
        const b = try std.fmt.parseInt(u8, pair, 16);
        v |= @as(u64, b) << @intCast(j * 8);
    }
    return v;
}

/// Writes a u64 into a canonical 'G' payload (the payload without
/// its leading 'G') at a register field's byte offset.
pub fn writeRegBytes(payload: []u8, byte_off: usize, value: u64) void {
    const digits = "0123456789abcdef";
    for (0..8) |j| {
        const b: u8 = @truncate(value >> @intCast(j * 8));
        payload[(byte_off + j) * 2] = digits[b >> 4];
        payload[(byte_off + j) * 2 + 1] = digits[b & 0xF];
    }
}

pub fn connectLoopbackGdbClient(port: u16) !usize {
    const is_win = comptime (builtin.os.tag == .windows);
    const client_fd: usize = if (is_win)
        winsock.socket(2, 1, 6)
    else
        @intCast(std.posix.system.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, std.posix.IPPROTO.TCP));
    try std.testing.expect(client_fd != std.math.maxInt(usize));
    errdefer closeSocket(client_fd);
    setRecvTimeout(client_fd, 3000);

    var addr: WinSockAddr = .{
        .family = 2,
        .port = std.mem.nativeToBig(u16, port),
        .addr = 0x0100007f,
        .zero = @splat(0),
    };
    var attempts: usize = 0;
    while (attempts < 50) : (attempts += 1) {
        const res: i32 = if (is_win)
            winsock.connect(client_fd, &addr, @sizeOf(WinSockAddr))
        else s: {
            const c = struct {
                pub extern "c" fn connect(sockfd: c_int, a: ?*const anyopaque, addrlen: u32) c_int;
            };
            break :s c.connect(@intCast(client_fd), @ptrCast(&addr), @sizeOf(WinSockAddr));
        };
        if (res == 0) return client_fd;
        std.Thread.yield() catch {};
    }
    return error.ConnectFailed;
}
