const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const gdb = zygos.gdb;

const WinSockAddr = if (builtin.os.tag == .macos) extern struct {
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

const winsock = if (builtin.os.tag == .windows) struct {
    extern "ws2_32" fn socket(af: i32, tp: i32, proto: i32) callconv(.winapi) usize;
    extern "ws2_32" fn connect(s: usize, addr: *const anyopaque, addrlen: i32) callconv(.winapi) i32;
    extern "ws2_32" fn send(s: usize, buf: [*]const u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn recv(s: usize, buf: [*]u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn closesocket(s: usize) callconv(.winapi) i32;
    extern "ws2_32" fn setsockopt(s: usize, level: i32, optname: i32, optval: [*]const u8, optlen: i32) callconv(.winapi) i32;
    extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;
} else struct {};

fn closeSocket(fd: usize) void {
    if (comptime builtin.os.tag == .windows) {
        _ = winsock.closesocket(fd);
    } else {
        const c = struct {
            pub extern "c" fn close(fd: c_int) c_int;
        };
        _ = c.close(@intCast(fd));
    }
}

fn sendRawBytes(fd: usize, data: []const u8) !void {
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

fn recvByte(fd: usize) !u8 {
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

fn recvByteWithState(fd: usize, gdb_server: ?*gdb.GdbState, max_wait_ms: u64) !u8 {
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

fn recvGdbPacketWithState(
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

fn pollGdbPacketUntilWorkerDone(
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

fn sendGdbPacket(fd: usize, payload: []const u8) !void {
    var checksum: u8 = 0;
    for (payload) |b| checksum +%= b;
    var buf: [8192]u8 = undefined;
    const pkt = try std.fmt.bufPrint(&buf, "${s}#{x:0>2}", .{ payload, checksum });
    try sendRawBytes(fd, pkt);
}

fn recvGdbPacket(fd: usize, out_buf: []u8, expect_ack: bool) ![]const u8 {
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

fn setRecvTimeout(fd: usize, timeout_ms: u32) void {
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

fn parseRegSlot(resp: []const u8, idx: usize) u64 {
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
fn parseRegBytes(resp: []const u8, byte_off: usize, nbytes: usize) !u64 {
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
fn writeRegBytes(payload: []u8, byte_off: usize, value: u64) void {
    const digits = "0123456789abcdef";
    for (0..8) |j| {
        const b: u8 = @truncate(value >> @intCast(j * 8));
        payload[(byte_off + j) * 2] = digits[b >> 4];
        payload[(byte_off + j) * 2 + 1] = digits[b & 0xF];
    }
}

test "Hardware Debug Registers State Allocation" {
    var hw_regs = gdb.HardwareDebugRegisters{};
    try std.testing.expect(!hw_regs.hasActivePoints());

    const max_slots: usize = if (comptime builtin.cpu.arch == .aarch64) 16 else 4;
    for (0..max_slots) |idx| {
        const addr: u64 = 0x00007FFF00401000 + @as(u64, idx) * 0x1000;
        const slot = try hw_regs.setHardwareBreakpoint(addr);
        try std.testing.expectEqual(idx, slot);
    }
    try std.testing.expect(hw_regs.hasActivePoints());

    try std.testing.expectError(error.HardwareDebugRegistersFull, hw_regs.setHardwareBreakpoint(0x00007FFF004FF000));

    hw_regs.clearHardwarePoint(0x00007FFF00402000);
    const slot_reused = try hw_regs.setHardwareBreakpoint(0x00007FFF004FE000);
    try std.testing.expectEqual(@as(usize, 1), slot_reused);
}

test "Memory Hardware Watchpoints Configuration & DR6/SIGTRAP Mapping" {
    var hw_regs = gdb.HardwareDebugRegisters{};

    const slot = try hw_regs.setHardwareWatchpoint(0x10000, 4, true);
    try std.testing.expectEqual(@as(usize, 0), slot);
    try std.testing.expect(hw_regs.isWatchpointHit(0x10000, true));
    try std.testing.expect(!hw_regs.isWatchpointHit(0x10000, false));
    try std.testing.expect(!hw_regs.isWatchpointHit(0x20000, true));

    // Invalid size rejected
    try std.testing.expectError(error.InvalidWatchpointSize, hw_regs.setHardwareWatchpoint(0x30000, 0, true));

    // Verify DR6 B0 bit maps to write watchpoint on slot 0
    const wp_trap = hw_regs.mapHostTrap(gdb.registers.WIN_EXCEPTION_SINGLE_STEP, 0, 0x01, 0);
    try std.testing.expectEqual(gdb.registers.SIGTRAP, wp_trap.signal);
    try std.testing.expectEqual(gdb.TrapKind.write_watchpoint, wp_trap.kind);
    try std.testing.expectEqual(@as(u64, 0x10000), wp_trap.fault_addr);

    // Verify BS bit (bit 14) maps to single-step
    const step_trap = hw_regs.mapHostTrap(gdb.registers.WIN_EXCEPTION_SINGLE_STEP, 0, 0x4000, 0x1234);
    try std.testing.expectEqual(gdb.TrapKind.single_step, step_trap.kind);

    // Verify POSIX TRAP_BRKPT maps to software_breakpoint
    const brk_trap = hw_regs.mapHostTrap(gdb.registers.SIGTRAP, gdb.registers.POSIX_TRAP_BRKPT, 0, 0x5678);
    try std.testing.expectEqual(gdb.TrapKind.software_breakpoint, brk_trap.kind);

    hw_regs.clearHardwarePoint(0x10000);
    try std.testing.expect(!hw_regs.isWatchpointHit(0x10000, true));
    try std.testing.expect(!hw_regs.hasActivePoints());
}

test "Software Breakpoint Native Instruction Patching (int3 / brk #0)" {
    var code = [_]u8{ 0x90, 0x90, 0x90, 0x90, 0xC3, 0x00, 0x00, 0x00 };
    var patch = try gdb.SoftwareBreakpointPatch.patchCodeSlice(&code, 2);
    try std.testing.expect(patch.active);

    if (comptime builtin.cpu.arch == .aarch64) {
        try std.testing.expectEqualSlices(u8, &gdb.registers.ARM64_BRK0_BYTES, code[2..6]);
    } else {
        try std.testing.expectEqual(gdb.registers.X86_64_INT3, code[2]);
    }

    try gdb.SoftwareBreakpointPatch.restoreCodeSlice(&code, 2, &patch);
    try std.testing.expect(!patch.active);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x90, 0x90, 0x90, 0x90, 0xC3, 0x00, 0x00, 0x00 }, &code);
}

test "Hardware Exception Interceptor RSP Routing" {
    const allocator = std.testing.allocator;
    var gdb_state = try gdb.GdbState.init(allocator);
    defer gdb_state.deinit();

    try std.testing.expect(!gdb_state.isHardwareDebugActive());
    _ = try gdb_state.hw_regs.setHardwareWatchpoint(0x5000, 8, true);
    try std.testing.expect(gdb_state.isHardwareDebugActive());
    const hit = gdb_state.checkWatchpointHit(0x5000, 8, true) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 0x5000), hit.address);
    try std.testing.expect(hit.kind == .write);
}

test "Zero-Overhead Performance Bypass Verification" {
    const allocator = std.testing.allocator;
    var gdb_state = try gdb.GdbState.init(allocator);
    defer gdb_state.deinit();

    try std.testing.expect(!gdb_state.isHardwareDebugActive());
    var dummy_interp: usize = 0;
    try gdb_state.handleInstructionHook(&dummy_interp, 0x100);
    try std.testing.expect(!gdb_state.interp_paused.load(.acquire));
}

test "End-to-End GDB RSP TCP Server Hardware Debugging Protocol" {
    const allocator = std.testing.allocator;
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);
    try std.testing.expect(gdb_server.port != 0);

    const is_win = comptime (builtin.os.tag == .windows);
    const client_fd: usize = if (is_win)
        winsock.socket(2, 1, 6)
    else
        @intCast(std.posix.system.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, std.posix.IPPROTO.TCP));

    try std.testing.expect(client_fd != std.math.maxInt(usize));
    defer closeSocket(client_fd);
    setRecvTimeout(client_fd, 2000);

    var addr: WinSockAddr = .{
        .family = 2,
        .port = std.mem.nativeToBig(u16, gdb_server.port),
        .addr = 0x0100007f,
        .zero = @splat(0),
    };

    var connected = false;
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
        if (res == 0) {
            connected = true;
            break;
        }
        std.Thread.yield() catch {};
    }
    try std.testing.expect(connected);

    var pkt_buf: [2048]u8 = undefined;

    // Initial stop packet
    const p1 = try recvGdbPacket(client_fd, &pkt_buf, false);
    try std.testing.expectEqualStrings("S05", p1);

    // qSupported
    try sendGdbPacket(client_fd, "qSupported");
    const p2 = try recvGdbPacket(client_fd, &pkt_buf, true);
    try std.testing.expect(std.mem.indexOf(u8, p2, "hwbreak+") != null);

    if (comptime builtin.cpu.arch == .x86_64) {
        // The server advertises and serves the target description, so
        // a client with none of its own reads the canonical register
        // layout instead of guessing it from a shorter reply.
        try std.testing.expect(std.mem.indexOf(u8, p2, "qXfer:features:read+") != null);
        try sendGdbPacket(client_fd, "qXfer:features:read:target.xml:0,400");
        const xfer_head = try recvGdbPacket(client_fd, &pkt_buf, true);
        try std.testing.expect(xfer_head.len > 1 and xfer_head[0] == 'm');
        try std.testing.expect(std.mem.indexOf(u8, xfer_head, "<target") != null);
        try sendGdbPacket(client_fd, "qXfer:features:read:target.xml:ffffff,10");
        try std.testing.expectEqualStrings("l", try recvGdbPacket(client_fd, &pkt_buf, true));
    }

    // qfThreadInfo / qsThreadInfo
    try sendGdbPacket(client_fd, "qfThreadInfo");
    const p_ti1 = try recvGdbPacket(client_fd, &pkt_buf, true);
    try std.testing.expectEqualStrings("m1", p_ti1);

    try sendGdbPacket(client_fd, "qsThreadInfo");
    const p_ti2 = try recvGdbPacket(client_fd, &pkt_buf, true);
    try std.testing.expectEqualStrings("l", p_ti2);

    if (comptime builtin.cpu.arch == .x86_64) {
        // Register write 'G' and readback 'g' in the canonical x86-64
        // layout: rip is field 16, at hex chars 256..272 of the
        // payload, so PC = 0x42 is written there, and the readback is
        // the full 560-byte image (1120 hex chars).
        var g_payload: [1120 + 1]u8 = undefined;
        g_payload[0] = 'G';
        @memset(g_payload[1..], '0');
        g_payload[1 + 256] = '4';
        g_payload[1 + 257] = '2';
        try sendGdbPacket(client_fd, &g_payload);
        try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));

        try sendGdbPacket(client_fd, "g");
        const g_resp = try recvGdbPacket(client_fd, &pkt_buf, true);
        try std.testing.expectEqual(@as(usize, 1120), g_resp.len);
        try std.testing.expectEqualStrings("4200000000000000", g_resp[256..272]);
    } else {
        // Register write 'G' (PC = 0x42 in reg0) and readback 'g'
        var g_payload: [20 * 16 + 1]u8 = undefined;
        g_payload[0] = 'G';
        @memset(g_payload[1..], '0');
        g_payload[1] = '4';
        g_payload[2] = '2';
        try sendGdbPacket(client_fd, &g_payload);
        try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));

        try sendGdbPacket(client_fd, "g");
        const g_resp = try recvGdbPacket(client_fd, &pkt_buf, true);
        try std.testing.expectEqual(@as(usize, 20 * 16), g_resp.len);
        try std.testing.expectEqualStrings("4200000000000000", g_resp[0..16]);
    }

    // Invalid payload validation
    try sendGdbPacket(client_fd, "Z2,1000,0");
    try std.testing.expectEqualStrings("E01", try recvGdbPacket(client_fd, &pkt_buf, true));

    try sendGdbPacket(client_fd, "Gzzzz");
    try std.testing.expectEqualStrings("E01", try recvGdbPacket(client_fd, &pkt_buf, true));

    // Z2 write watchpoint & z2 clear
    try sendGdbPacket(client_fd, "Z2,1000,4");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expect(gdb_server.hw_regs.hasActivePoints());
    try std.testing.expect(gdb_server.hw_regs.isWatchpointHit(0x1000, true));

    try sendGdbPacket(client_fd, "z2,1000,4");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expect(!gdb_server.hw_regs.hasActivePoints());

    // Z3 read watchpoint & Z4 access watchpoint
    try sendGdbPacket(client_fd, "Z3,2000,4");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    const hit3 = gdb_server.checkWatchpointHit(0x2000, 4, false) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 0x2000), hit3.address);
    try std.testing.expect(hit3.kind == .read);

    try sendGdbPacket(client_fd, "z3,2000,4");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expect(!gdb_server.hw_regs.hasActivePoints());

    try sendGdbPacket(client_fd, "Z4,2000,4");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    const hit4r = gdb_server.checkWatchpointHit(0x2000, 4, false) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 0x2000), hit4r.address);
    try std.testing.expect(hit4r.kind == .access);
    const hit4w = gdb_server.checkWatchpointHit(0x2000, 4, true) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 0x2000), hit4w.address);
    try std.testing.expect(hit4w.kind == .access);

    try sendGdbPacket(client_fd, "z4,2000,4");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expect(!gdb_server.hw_regs.hasActivePoints());

    // Ctrl+C (0x03) sets interrupt_requested, then D detaches cleanly
    try sendRawBytes(client_fd, &[_]u8{0x03});
    try sendGdbPacket(client_fd, "D");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expect(gdb_server.interrupt_requested.load(.acquire));
}

test "OS Thread Hardware Debug Register Synchronization" {
    try std.testing.expectEqual(@as(usize, 264), @sizeOf(gdb.HardwareDebugRegisters.UserHwdebugState));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(gdb.HardwareDebugRegisters.UserHwdebugReg));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(gdb.HardwareDebugRegisters.UserHwdebugState, "regs"));
    try std.testing.expectEqual(@as(usize, 0x402), gdb.HardwareDebugRegisters.NT_ARM_HW_BREAK);
    try std.testing.expectEqual(@as(usize, 0x403), gdb.HardwareDebugRegisters.NT_ARM_HW_WATCH);

    var hw_regs = gdb.HardwareDebugRegisters{};
    _ = try hw_regs.setHardwareWatchpoint(0x7FFF0000, 4, true);

    try hw_regs.syncHardwareRegistersToHostThread(0);
    try std.testing.expect(hw_regs.dr0 == 0x7FFF0000 or hw_regs.dbgwvr[0] == 0x7FFF0000);

    // Verify ARM64 UserHwdebugState encoding/decoding on all architectures (including x86_64 and QEMU).
    var arm_addrs: [16]u64 = @splat(0);
    var arm_ctrls: [16]u32 = @splat(0);
    arm_addrs[0] = 0x7FFF0000;
    arm_ctrls[0] = 1 | (0b10 << 3) | (0b00001111 << 5);
    var encoded = try gdb.HardwareDebugRegisters.encodeArm64HwDebugState(&arm_addrs, &arm_ctrls, 4);
    encoded.dbg_info = 4;
    var dec_addrs: [16]u64 = @splat(0);
    var dec_ctrls: [16]u32 = @splat(0);
    gdb.HardwareDebugRegisters.decodeArm64HwDebugState(
        &encoded,
        8 + 4 * @sizeOf(gdb.HardwareDebugRegisters.UserHwdebugReg),
        &dec_addrs,
        &dec_ctrls,
    );
    try std.testing.expectEqual(@as(u64, 0x7FFF0000), dec_addrs[0]);
    try std.testing.expect((dec_ctrls[0] & 1) != 0);
    try std.testing.expectEqual(@as(u32, 0b10), (dec_ctrls[0] >> 1) & 0b11);

    if (comptime builtin.os.tag == .linux and builtin.cpu.arch == .aarch64) {
        const raw_pid = std.c.fork();
        if (raw_pid == 0) {
            const pt_rc = std.os.linux.ptrace(std.os.linux.PTRACE.TRACEME, 0, 0, 0, 0);
            if (std.os.linux.errno(pt_rc) != .SUCCESS) {
                std.os.linux.exit_group(125);
            }
            std.posix.raise(std.posix.SIG.STOP) catch {};
            std.os.linux.exit_group(0);
        } else if (raw_pid > 0) {
            const child_pid: std.posix.pid_t = @intCast(raw_pid);
            var status: i32 = 0;
            const WUNTRACED: c_int = 2;
            _ = std.c.waitpid(child_pid, &status, WUNTRACED);
            const is_stopped = (status & 0x7F) == 0x7F;
            if (is_stopped) {
                defer {
                    _ = std.os.linux.ptrace(std.os.linux.PTRACE.KILL, child_pid, 0, 0, 0);
                    _ = std.c.waitpid(child_pid, &status, 0);
                }
                if (hw_regs.syncHardwareRegistersToHostThread(@intCast(child_pid))) {
                    const read_back = try gdb.HardwareDebugRegisters.readHardwareRegistersFromHostThread(@intCast(child_pid));
                    try std.testing.expectEqual(@as(u64, 0x7FFF0000), read_back.dbgwvr[0]);
                    const cleared = gdb.HardwareDebugRegisters{};
                    try cleared.syncHardwareRegistersToHostThread(@intCast(child_pid));
                } else |err| {
                    // Under QEMU user-mode emulation or restricted kernels, ptrace hw debug regsets return PtraceFailed.
                    try std.testing.expectEqual(error.PtraceFailed, err);
                }
            }
        }
    }

    if (comptime builtin.os.tag == .windows and builtin.cpu.arch == .x86_64) {
        const win32 = struct {
            pub extern "kernel32" fn OpenThread(dwDesiredAccess: u32, bInheritHandle: i32, dwThreadId: u32) callconv(.winapi) usize;
            pub extern "kernel32" fn SuspendThread(hThread: usize) callconv(.winapi) u32;
            pub extern "kernel32" fn ResumeThread(hThread: usize) callconv(.winapi) u32;
            pub extern "kernel32" fn CloseHandle(hObject: usize) callconv(.winapi) i32;
            pub extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
        };
        const Worker = struct {
            os_tid: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
            stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
            fn run(w: *@This()) void {
                w.os_tid.store(win32.GetCurrentThreadId(), .release);
                while (!w.stop.load(.acquire)) {
                    std.Thread.yield() catch {};
                }
            }
        };
        var worker = Worker{};
        const t = try std.Thread.spawn(.{}, Worker.run, .{&worker});
        defer {
            worker.stop.store(true, .release);
            t.join();
        }
        while (worker.os_tid.load(.acquire) == 0) std.Thread.yield() catch {};

        const THREAD_ALL_ACCESS: u32 = 0x001F03FF;
        const h = win32.OpenThread(THREAD_ALL_ACCESS, 0, worker.os_tid.load(.acquire));
        try std.testing.expect(h != 0);
        defer _ = win32.CloseHandle(h);

        _ = win32.SuspendThread(h);
        defer _ = win32.ResumeThread(h);

        try hw_regs.syncHardwareRegistersToHostThread(h);
        const read_back = try gdb.HardwareDebugRegisters.readHardwareRegistersFromHostThread(h);
        try std.testing.expectEqual(@as(u64, 0x7FFF0000), read_back.dr0);
        try std.testing.expect((read_back.dr7 & 0x1) != 0);

        const cleared = gdb.HardwareDebugRegisters{};
        try cleared.syncHardwareRegistersToHostThread(h);
    }
}

test "End-to-End Hardware SIGTRAP / EXCEPTION_BREAKPOINT -> GdbState.handleHardwareException" {
    if (comptime builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) return error.SkipZigTest;
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    if (comptime builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);
    try std.testing.expect(gdb_server.port != 0);

    const is_win = comptime (builtin.os.tag == .windows);
    const client_fd: usize = if (is_win)
        winsock.socket(2, 1, 6)
    else
        @intCast(std.posix.system.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, std.posix.IPPROTO.TCP));
    try std.testing.expect(client_fd != std.math.maxInt(usize));
    defer closeSocket(client_fd);
    setRecvTimeout(client_fd, 3000);

    var addr: WinSockAddr = .{
        .family = 2,
        .port = std.mem.nativeToBig(u16, gdb_server.port),
        .addr = 0x0100007f,
        .zero = @splat(0),
    };

    var connected = false;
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
        if (res == 0) {
            connected = true;
            break;
        }
        std.Thread.yield() catch {};
    }
    try std.testing.expect(connected);

    var pkt_buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings("S05", try recvGdbPacket(client_fd, &pkt_buf, false));

    zygos.traps.initTraps();

    const Worker = struct {
        store: *zygos.vm.Store,
        completed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            zygos.vm.setActiveStore(self.store);
            defer zygos.vm.setActiveStore(null);
            if (comptime builtin.os.tag == .windows or builtin.os.tag == .linux) {
                if (comptime builtin.cpu.arch == .x86_64) {
                    asm volatile ("int3");
                } else if (comptime builtin.cpu.arch == .aarch64) {
                    asm volatile ("brk #0");
                } else {
                    std.posix.raise(std.posix.SIG.TRAP) catch {};
                }
            } else {
                std.posix.raise(std.posix.SIG.TRAP) catch {};
            }
            self.completed.store(true, .release);
        }
    };

    var worker = Worker{ .store = &store };
    const t = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    var joined = false;
    defer if (!joined) t.join();

    // Hardware exception handler routes SIGTRAP/EXCEPTION_BREAKPOINT to GdbState and sends T05
    const stop_pkt = try recvGdbPacket(client_fd, &pkt_buf, false);
    try std.testing.expect(std.mem.startsWith(u8, stop_pkt, "T05"));
    try std.testing.expect(gdb_server.interp_paused.load(.acquire));

    // Resume target thread with continue 'c'
    try sendGdbPacket(client_fd, "c");
    while (true) {
        const ack = try recvByte(client_fd);
        if (ack == '+') break;
    }

    t.join();
    joined = true;
    try std.testing.expect(worker.completed.load(.acquire));

    try sendGdbPacket(client_fd, "D");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
}

fn connectLoopbackGdbClient(port: u16) !usize {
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

test "GDB RSP State Machine Overflow Drain, Command Limits & JIT Register Snapshot (182a, 183)" {
    const allocator = std.testing.allocator;
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);
    const client_fd = try connectLoopbackGdbClient(gdb_server.port);
    defer closeSocket(client_fd);

    var pkt_buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings("S05", try recvGdbPacket(client_fd, &pkt_buf, false));

    // 1. Bad checksum triggers '-' NACK, then valid fragmented packet succeeds
    try sendRawBytes(client_fd, "$qC#00");
    try std.testing.expectEqual(@as(u8, '-'), try recvByte(client_fd));
    try sendRawBytes(client_fd, "$q");
    try sendRawBytes(client_fd, "C#b4");
    try std.testing.expectEqualStrings("QC1", try recvGdbPacket(client_fd, &pkt_buf, true));

    // 2. Oversized > 4096B payload enters overflow_drain and returns E01 cleanly
    var big_pkt: [4200]u8 = undefined;
    big_pkt[0] = '$';
    big_pkt[1] = 'M';
    @memset(big_pkt[2..4150], '0');
    var sum: u8 = 0;
    for (big_pkt[1..4150]) |b| sum +%= b;
    _ = try std.fmt.bufPrint(big_pkt[4150..4153], "#{x:0>2}", .{sum});
    try sendRawBytes(client_fd, big_pkt[0..4153]);
    try std.testing.expectEqualStrings("E01", try recvGdbPacket(client_fd, &pkt_buf, true));

    // 3. Per-command size limit rejects oversized 'q' (> 512B) with E01 and recovers cleanly
    var long_q: [602]u8 = undefined;
    long_q[0] = 'q';
    @memset(long_q[1..], 'A');
    try sendGdbPacket(client_fd, &long_q);
    try std.testing.expectEqualStrings("E01", try recvGdbPacket(client_fd, &pkt_buf, true));

    try sendGdbPacket(client_fd, "qC");
    try std.testing.expectEqualStrings("QC1", try recvGdbPacket(client_fd, &pkt_buf, true));

    // 4. Passo 183: JIT register snapshot read/write via 'g' / 'G'
    if (comptime builtin.cpu.arch == .x86_64) {
        // Canonical x86-64 form: every internal slot carries a
        // distinct value, and each field of the 560-byte image must
        // read back the slot the canonical layout assigns to it --
        // the field-by-field check a rotated layout cannot pass.
        var jit_regs: [20]u64 = @splat(0);
        for (&jit_regs, 0..) |*slot, i| slot.* = 0x1000 + i;
        jit_regs[18] = 0xAABBCCDD_11223344;
        gdb_server.setJitRegSnapshot(&jit_regs);
        defer gdb_server.setJitRegSnapshot(null);

        try sendGdbPacket(client_fd, "g");
        const g_jit = try recvGdbPacket(client_fd, &pkt_buf, true);
        try std.testing.expectEqual(@as(usize, 1120), g_jit.len);
        try std.testing.expectEqual(@as(u64, 0x1003), try parseRegBytes(g_jit, 0, 8)); // rax <- slot 3
        try std.testing.expectEqual(@as(u64, 0x1006), try parseRegBytes(g_jit, 8, 8)); // rbx <- slot 6
        try std.testing.expectEqual(@as(u64, 0x1004), try parseRegBytes(g_jit, 16, 8)); // rcx <- slot 4
        try std.testing.expectEqual(@as(u64, 0x1005), try parseRegBytes(g_jit, 24, 8)); // rdx <- slot 5
        try std.testing.expectEqual(@as(u64, 0x1007), try parseRegBytes(g_jit, 32, 8)); // rsi <- slot 7
        try std.testing.expectEqual(@as(u64, 0x1008), try parseRegBytes(g_jit, 40, 8)); // rdi <- slot 8
        try std.testing.expectEqual(@as(u64, 0x1002), try parseRegBytes(g_jit, 48, 8)); // rbp <- slot 2
        try std.testing.expectEqual(@as(u64, 0x1001), try parseRegBytes(g_jit, 56, 8)); // rsp <- slot 1
        try std.testing.expectEqual(@as(u64, 0x1009), try parseRegBytes(g_jit, 64, 8)); // r8 <- slot 9
        try std.testing.expectEqual(@as(u64, 0x100F), try parseRegBytes(g_jit, 112, 8)); // r14 <- slot 15
        try std.testing.expectEqual(@as(u64, 0x1011), try parseRegBytes(g_jit, 120, 8)); // r15 <- slot 17
        try std.testing.expectEqual(@as(u64, 0x1010), try parseRegBytes(g_jit, 128, 8)); // rip <- slot 16
        try std.testing.expectEqual(@as(u64, 0x11223344), try parseRegBytes(g_jit, 136, 4)); // eflags <- low half of slot 18
        // Register groups the snapshot does not carry (segments,
        // x87, SSE) are reported unavailable, never fabricated.
        for (g_jit[280..288]) |ch| try std.testing.expect(ch == 'x');
        for (g_jit[552..560]) |ch| try std.testing.expect(ch == 'x');

        var g_write: [1120 + 1]u8 = undefined;
        g_write[0] = 'G';
        @memcpy(g_write[1..], g_jit);
        writeRegBytes(g_write[1..], 0, 0xDEADBEEF); // rax field
        writeRegBytes(g_write[1..], 128, 0x405678); // rip field
        @memset(g_write[1 + 240 .. 1 + 256], 'x'); // r15 field: not provided, must keep its value
        try sendGdbPacket(client_fd, &g_write);
        try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
        try std.testing.expectEqual(@as(u64, 0xDEADBEEF), jit_regs[3]);
        try std.testing.expectEqual(@as(u64, 0x405678), jit_regs[16]);
        try std.testing.expectEqual(@as(u64, 0x405678), jit_regs[0]);
        try std.testing.expectEqual(@as(u64, 0x1011), jit_regs[17]);
    } else {
        var jit_regs: [20]u64 = @splat(0);
        jit_regs[0] = 0x00000000_11223344;
        jit_regs[1] = 0x00007FFF_00001000;
        jit_regs[3] = 0x00000000_00000099;
        jit_regs[16] = 0x00000000_00401234;
        gdb_server.setJitRegSnapshot(&jit_regs);
        defer gdb_server.setJitRegSnapshot(null);

        try sendGdbPacket(client_fd, "g");
        const g_jit = try recvGdbPacket(client_fd, &pkt_buf, true);
        try std.testing.expectEqual(@as(usize, 20 * 16), g_jit.len);
        try std.testing.expectEqualStrings("4433221100000000", g_jit[0..16]);
        try std.testing.expectEqualStrings("3412400000000000", g_jit[16 * 16 .. 17 * 16]);

        var g_write: [20 * 16 + 1]u8 = undefined;
        g_write[0] = 'G';
        @memcpy(g_write[1..], g_jit);
        @memcpy(g_write[1 + 3 * 16 .. 1 + 4 * 16], "efbeadde00000000");
        @memcpy(g_write[1 + 16 * 16 .. 1 + 17 * 16], "7856400000000000");
        try sendGdbPacket(client_fd, &g_write);
        try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
        try std.testing.expectEqual(@as(u64, 0xDEADBEEF), jit_regs[3]);
        try std.testing.expectEqual(@as(u64, 0x405678), jit_regs[16]);
    }

    try sendGdbPacket(client_fd, "D");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
}

test "Passo 1062: Hardware Watchpoints Hot-Path Bypass, Software Fallback & Native Trap Routing" {
    const allocator = std.testing.allocator;
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);
    const client_fd = try connectLoopbackGdbClient(gdb_server.port);
    defer closeSocket(client_fd);

    var pkt_buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings("S05", try recvGdbPacket(client_fd, &pkt_buf, false));
    try std.testing.expect(!gdb_server.needsSoftwareWatchpointCheck());

    // Add write watchpoint on guest address 0x10; before CPU hw sync, software fallback is active
    try sendGdbPacket(client_fd, "Z2,10,4");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expect(gdb_server.needsSoftwareWatchpointCheck());
    try std.testing.expect(!gdb_server.needsInstructionHook());

    // syncHostThreadDebugContext(0) does not arm real CPU registers, preserving software fallback
    try gdb_server.syncHostThreadDebugContext(0);
    try std.testing.expect(gdb_server.needsSoftwareWatchpointCheck());

    // Test SIGTRAP / POSIX_TRAP_HWBKPT fault-address watchpoint routing via handleHardwareExceptionWithSiCode
    const TrapSender = struct {
        gdb_srv: *gdb.GdbState,
        fn runWrite(s: *@This()) void {
            s.gdb_srv.handleHardwareExceptionWithSiCode(null, 0x400100, gdb.registers.SIGTRAP, gdb.registers.POSIX_TRAP_HWBKPT, false, 0x10) catch {};
        }
        fn runAccess(s: *@This()) void {
            s.gdb_srv.handleHardwareException(null, 0x400200, gdb.registers.WIN_EXCEPTION_SINGLE_STEP, true, 0x20) catch {};
        }
    };
    var ts = TrapSender{ .gdb_srv = gdb_server };
    const t_wp = try std.Thread.spawn(.{}, TrapSender.runWrite, .{&ts});
    const wp_stop = try recvGdbPacket(client_fd, &pkt_buf, false);
    try std.testing.expectEqualStrings("T05watch:10;", wp_stop);
    try sendGdbPacket(client_fd, "c");
    try std.testing.expectEqual(@as(u8, '+'), try recvByte(client_fd));
    t_wp.join();

    try sendGdbPacket(client_fd, "z2,10,4");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expect(!gdb_server.needsSoftwareWatchpointCheck());

    try sendGdbPacket(client_fd, "Z4,20,4");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    const t_awp = try std.Thread.spawn(.{}, TrapSender.runAccess, .{&ts});
    const awp_stop = try recvGdbPacket(client_fd, &pkt_buf, false);
    try std.testing.expectEqualStrings("T05awatch:20;", awp_stop);
    try sendGdbPacket(client_fd, "c");
    try std.testing.expectEqual(@as(u8, '+'), try recvByte(client_fd));
    t_awp.join();

    try sendGdbPacket(client_fd, "z4,20,4");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));

    // Real Windows x86_64 hardware DR0 watchpoint trap -> EXCEPTION_SINGLE_STEP -> GdbState.handleHardwareException
    if (comptime builtin.os.tag == .windows and builtin.cpu.arch == .x86_64) {
        zygos.traps.initTraps();
        const win32 = struct {
            pub extern "kernel32" fn OpenThread(dwDesiredAccess: u32, bInheritHandle: i32, dwThreadId: u32) callconv(.winapi) usize;
            pub extern "kernel32" fn SuspendThread(hThread: usize) callconv(.winapi) u32;
            pub extern "kernel32" fn ResumeThread(hThread: usize) callconv(.winapi) u32;
            pub extern "kernel32" fn CloseHandle(hObject: usize) callconv(.winapi) i32;
            pub extern "kernel32" fn GetCurrentThreadId() callconv(.winapi) u32;
        };
        const HwWpWorker = struct {
            store_ptr: *zygos.vm.Store,
            os_tid: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
            armed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
            watched_word: u32 align(8) = 0,
            fn run(w: *@This()) void {
                zygos.vm.setActiveStore(w.store_ptr);
                defer zygos.vm.setActiveStore(null);
                w.os_tid.store(win32.GetCurrentThreadId(), .release);
                while (!w.armed.load(.acquire)) std.Thread.yield() catch {};
                const ptr: *volatile u32 = @ptrCast(&w.watched_word);
                ptr.* = 0xCAFEBABE;
            }
        };
        var hw_worker = HwWpWorker{ .store_ptr = &store };
        const t_hw = try std.Thread.spawn(.{}, HwWpWorker.run, .{&hw_worker});
        var joined_hw = false;
        defer if (!joined_hw) t_hw.join();
        while (hw_worker.os_tid.load(.acquire) == 0) std.Thread.yield() catch {};

        const watch_addr: u64 = @intFromPtr(&hw_worker.watched_word);
        var z2_buf: [64]u8 = undefined;
        const z2_cmd = try std.fmt.bufPrint(&z2_buf, "Z2,{x},4", .{watch_addr});
        try sendGdbPacket(client_fd, z2_cmd);
        try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));

        const h = win32.OpenThread(0x001F03FF, 0, hw_worker.os_tid.load(.acquire));
        try std.testing.expect(h != 0);
        defer _ = win32.CloseHandle(h);
        _ = win32.SuspendThread(h);
        try gdb_server.syncHostThreadDebugContext(h);
        try std.testing.expect(!gdb_server.needsSoftwareWatchpointCheck());
        _ = win32.ResumeThread(h);
        hw_worker.armed.store(true, .release);

        const real_stop = try recvGdbPacket(client_fd, &pkt_buf, false);
        var expected_buf: [64]u8 = undefined;
        const expected_stop = try std.fmt.bufPrint(&expected_buf, "T05watch:{x};", .{watch_addr});
        try std.testing.expectEqualStrings(expected_stop, real_stop);
        try sendGdbPacket(client_fd, "c");
        try std.testing.expectEqual(@as(u8, '+'), try recvByte(client_fd));
        t_hw.join();
        joined_hw = true;
        try std.testing.expectEqual(@as(u32, 0xCAFEBABE), hw_worker.watched_word);

        const z2_rm = try std.fmt.bufPrint(&z2_buf, "z2,{x},4", .{watch_addr});
        try sendGdbPacket(client_fd, z2_rm);
        try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    }

    try sendGdbPacket(client_fd, "D");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
}

test "Passo 186: E2E Z0/z0 Opcode Patching & Read-Only Mmap Slice Safety" {
    const allocator = std.testing.allocator;
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    // Allocate WASM function bytecode inside a strictly READ-ONLY OS page (simulating mmap PROT_READ)
    const raw_code = [_]u8{
        0x20, 0x00, // PC 0: local.get 0
        0x41, 0x07, // PC 2: i32.const 7
        0x6A, // PC 4: i32.add
        0x0B, // PC 5: end
    };
    const ro_code: []const u8 = if (comptime builtin.os.tag == .windows) blk: {
        const k32 = struct {
            pub extern "kernel32" fn VirtualAlloc(lpAddress: ?*anyopaque, dwSize: usize, flAllocationType: u32, flProtect: u32) callconv(.winapi) ?*anyopaque;
            pub extern "kernel32" fn VirtualProtect(lpAddress: *anyopaque, dwSize: usize, flNewProtect: u32, lpflOldProtect: *u32) callconv(.winapi) i32;
            pub extern "kernel32" fn VirtualFree(lpAddress: *anyopaque, dwSize: usize, dwFreeType: u32) callconv(.winapi) i32;
        };
        const p: [*]u8 = @ptrCast(k32.VirtualAlloc(null, 4096, 0x3000, 0x04).?);
        @memcpy(p[0..raw_code.len], &raw_code);
        var old_prot: u32 = 0;
        try std.testing.expect(k32.VirtualProtect(p, 4096, 0x02, &old_prot) != 0); // PAGE_READONLY
        break :blk p[0..raw_code.len];
    } else &raw_code;
    defer if (comptime builtin.os.tag == .windows) {
        const k32 = struct {
            pub extern "kernel32" fn VirtualFree(lpAddress: *anyopaque, dwSize: usize, dwFreeType: u32) callconv(.winapi) i32;
        };
        _ = k32.VirtualFree(@ptrCast(@constCast(ro_code.ptr)), 0, 0x8000);
    };

    var params = [_]zygos.ValType{.i32};
    var results_t = [_]zygos.ValType{.i32};
    var types_list = [_]zygos.types.CompositeType{
        .{ .def = .{ .func = .{ .params = &params, .results = &results_t } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    var codes = [_]zygos.module.FuncBody{.{ .locals = &.{}, .code = ro_code }};
    var functions = [_]u32{0};
    var mod = zygos.Module{
        .allocator = allocator,
        .types = &types_list,
        .functions = &functions,
        .codes = &codes,
    };
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);
    const client_fd = try connectLoopbackGdbClient(gdb_server.port);
    defer closeSocket(client_fd);

    var pkt_buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings("S05", try recvGdbPacket(client_fd, &pkt_buf, false));

    // Z0 at PC=2 (i32.const 7, opcode 0x41) -> patches mutable copy slot to 0x00, ro_code stays untouched!
    try sendGdbPacket(client_fd, "Z0,2,0");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expectEqual(@as(?u8, 0x41), gdb_server.getOriginalOpcode(2));
    const patched = gdb_server.getPatchedCode(inst.func_addrs[0]).?;
    try std.testing.expectEqual(@as(u8, 0x00), patched[2]);
    try std.testing.expectEqual(@as(u8, 0x41), ro_code[2]);

    const Runner = struct {
        alloc: std.mem.Allocator,
        st: *zygos.vm.Store,
        fn_addr: u32,
        out: i32 = 0,
        fn run(r: *@This()) void {
            const res = zygos.invoke(r.alloc, r.st, r.fn_addr, &[_]zygos.Value{.{ .i32 = 35 }}) catch return;
            defer r.alloc.free(res);
            r.out = res[0].i32;
        }
    };
    var runner = Runner{ .alloc = allocator, .st = &store, .fn_addr = inst.func_addrs[0] };
    const t = try std.Thread.spawn(.{}, Runner.run, .{&runner});
    try std.testing.expectEqualStrings("T05", try recvGdbPacket(client_fd, &pkt_buf, false));

    // Resume over patched 0x00 slot -> must execute original 0x41 (i32.const 7) and return 42
    try sendGdbPacket(client_fd, "c");
    try std.testing.expectEqual(@as(u8, '+'), try recvByte(client_fd));
    t.join();
    try std.testing.expectEqual(@as(i32, 42), runner.out);

    // z0 restores mutable copy slot back to 0x41 and subsequent run completes without stopping
    try sendGdbPacket(client_fd, "z0,2,0");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expectEqual(@as(?u8, null), gdb_server.getOriginalOpcode(2));
    try std.testing.expectEqual(@as(u8, 0x41), patched[2]);

    const res2 = try zygos.invoke(allocator, &store, inst.func_addrs[0], &[_]zygos.Value{.{ .i32 = 10 }});
    defer allocator.free(res2);
    try std.testing.expectEqual(@as(i32, 17), res2[0].i32);

    try sendGdbPacket(client_fd, "D");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
}

test "Complete GDB RSP TCP Session (Handshake ?, g/G/p, m/M, Z0/z0, s/c, D)" {
    const allocator = std.testing.allocator;
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // Magic + version
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F, // Type: (i32) -> i32
        0x03, 0x02, 0x01, 0x00, // Func 0: type 0
        0x05, 0x03, 0x01, 0x00, 0x01, // Memory: min 1 page
        0x07, 0x10, 0x02, // Exports: "memory", "run"
        0x06, 'm',  'e',
        'm',  'o',  'r',
        'y',  0x02, 0x00,
        0x03, 'r',  'u',
        'n',  0x00, 0x00,
        0x0A, 0x19, 0x01, 0x17, 0x01, 0x01, 0x7F, // Code: 1 local i32
        0x20, 0x00, // PC 0: local.get 0
        0x41, 0x00, // PC 2: i32.const 0
        0x28, 0x02, 0x00, // PC 4: i32.load
        0x6A, // PC 7: i32.add
        0x21, 0x01, // PC 8: local.set 1
        0x41, 0x04, // PC 10: i32.const 4
        0x20, 0x01, // PC 12: local.get 1
        0x36, 0x02, 0x00, // PC 14: i32.store
        0x20, 0x01, // PC 17: local.get 1
        0x0B, // PC 19: end
    };

    var mod = try zygos.parseAndValidate(allocator, &wasm_bytes);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    // Seed linear memory[0..4] = 0x11223344
    std.mem.writeInt(u32, store.mems.items[0].data[0..4], 0x11223344, .little);

    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);

    const ClientCtx = struct {
        port: u16,
        ready_to_run: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        err: ?anyerror = null,

        fn run(ctx: *@This()) void {
            ctx.runInner() catch |e| {
                ctx.err = e;
                ctx.ready_to_run.store(true, .release);
            };
        }

        fn runInner(ctx: *@This()) !void {
            const client_fd = try connectLoopbackGdbClient(ctx.port);
            defer closeSocket(client_fd);

            var pkt_buf: [2048]u8 = undefined;
            try std.testing.expectEqualStrings("S05", try recvGdbPacket(client_fd, &pkt_buf, false));

            // Full RSP handshake & thread queries
            try sendGdbPacket(client_fd, "?");
            try std.testing.expectEqualStrings("S05", try recvGdbPacket(client_fd, &pkt_buf, true));

            try sendGdbPacket(client_fd, "qSupported");
            const qsup = try recvGdbPacket(client_fd, &pkt_buf, true);
            try std.testing.expect(std.mem.indexOf(u8, qsup, "swbreak+") != null);

            try sendGdbPacket(client_fd, "qAttached");
            try std.testing.expectEqualStrings("1", try recvGdbPacket(client_fd, &pkt_buf, true));

            try sendGdbPacket(client_fd, "Hg1");
            try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
            try sendGdbPacket(client_fd, "Hc1");
            try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
            try sendGdbPacket(client_fd, "T1");
            try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
            try sendGdbPacket(client_fd, "T99");
            try std.testing.expectEqualStrings("E01", try recvGdbPacket(client_fd, &pkt_buf, true));

            try sendGdbPacket(client_fd, "vCont?");
            try std.testing.expectEqualStrings("vCont;c;s", try recvGdbPacket(client_fd, &pkt_buf, true));

            // Insert breakpoint at PC=8 (local.set 1) before invoking target
            try sendGdbPacket(client_fd, "Z0,8,0");
            try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));

            ctx.ready_to_run.store(true, .release);

            // Wait for target hit at PC=8
            try std.testing.expectEqualStrings("T05", try recvGdbPacket(client_fd, &pkt_buf, false));

            // '?' while paused returns T05
            try sendGdbPacket(client_fd, "?");
            try std.testing.expectEqualStrings("T05", try recvGdbPacket(client_fd, &pkt_buf, true));

            // 'p0' single-register probe returns unsupported "" cleanly, falling back to 'g'
            try sendGdbPacket(client_fd, "p0");
            try std.testing.expectEqualStrings("", try recvGdbPacket(client_fd, &pkt_buf, true));

            if (comptime builtin.cpu.arch == .x86_64) {
                // 'g' in the canonical layout: the live interpreter's
                // PC=8, stack=1, frame=1, local0=0x10 land in the rip,
                // rsp, rbp and rax fields respectively.
                try sendGdbPacket(client_fd, "g");
                const g_resp = try recvGdbPacket(client_fd, &pkt_buf, true);
                try std.testing.expectEqual(@as(usize, 1120), g_resp.len);
                try std.testing.expectEqualStrings("0800000000000000", g_resp[256..272]); // rip = PC 8
                try std.testing.expectEqualStrings("0100000000000000", g_resp[112..128]); // rsp = stack len 1
                try std.testing.expectEqualStrings("0100000000000000", g_resp[96..112]); // rbp = frame depth 1
                try std.testing.expectEqualStrings("1000000000000000", g_resp[0..16]); // rax = local 0 = 0x10

                // 'G' updates local 0 (the rax field) to 0x20 while
                // keeping PC=8 (the rip field rides along unchanged).
                var g_write: [1120 + 1]u8 = undefined;
                g_write[0] = 'G';
                @memcpy(g_write[1..], g_resp);
                @memcpy(g_write[1..17], "2000000000000000");
                try sendGdbPacket(client_fd, &g_write);
                try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));

                try sendGdbPacket(client_fd, "g");
                const g_after = try recvGdbPacket(client_fd, &pkt_buf, true);
                try std.testing.expectEqualStrings("2000000000000000", g_after[0..16]);
            } else {
                // 'g' reads live interpreter PC=8, stack=1, frame=1, local0=0x10
                try sendGdbPacket(client_fd, "g");
                const g_resp = try recvGdbPacket(client_fd, &pkt_buf, true);
                try std.testing.expectEqual(@as(usize, 20 * 16), g_resp.len);
                try std.testing.expectEqualStrings("0800000000000000", g_resp[0..16]); // PC = 8
                try std.testing.expectEqualStrings("0100000000000000", g_resp[16..32]); // stack len = 1
                try std.testing.expectEqualStrings("0100000000000000", g_resp[32..48]); // frame depth = 1
                try std.testing.expectEqualStrings("1000000000000000", g_resp[48..64]); // local 0 = 0x10

                // 'G' updates local 0 to 0x20 while keeping PC=8
                var g_write: [20 * 16 + 1]u8 = undefined;
                g_write[0] = 'G';
                @memcpy(g_write[1..], g_resp);
                @memcpy(g_write[1 + 3 * 16 .. 1 + 4 * 16], "2000000000000000");
                try sendGdbPacket(client_fd, &g_write);
                try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));

                try sendGdbPacket(client_fd, "g");
                const g_after = try recvGdbPacket(client_fd, &pkt_buf, true);
                try std.testing.expectEqualStrings("2000000000000000", g_after[48..64]);
            }

            // 'm' reads guest linear memory [0..4] and 'M' writes [16..20]
            try sendGdbPacket(client_fd, "m0,4");
            try std.testing.expectEqualStrings("44332211", try recvGdbPacket(client_fd, &pkt_buf, true));

            try sendGdbPacket(client_fd, "M10,4:efbeadde");
            try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
            try sendGdbPacket(client_fd, "m10,4");
            try std.testing.expectEqualStrings("efbeadde", try recvGdbPacket(client_fd, &pkt_buf, true));

            // 's' single-step over PC=8 -> stops at PC=10 (0x0a)
            try sendGdbPacket(client_fd, "s");
            try std.testing.expectEqual(@as(u8, '+'), try recvByte(client_fd));
            try std.testing.expectEqualStrings("T05", try recvGdbPacket(client_fd, &pkt_buf, false));

            try sendGdbPacket(client_fd, "g");
            const g_step = try recvGdbPacket(client_fd, &pkt_buf, true);
            if (comptime builtin.cpu.arch == .x86_64) {
                try std.testing.expectEqualStrings("0a00000000000000", g_step[256..272]); // rip = PC 10
            } else {
                try std.testing.expectEqualStrings("0a00000000000000", g_step[0..16]); // PC = 10
            }

            // 'z0' remove breakpoint and 'c' continue to completion
            try sendGdbPacket(client_fd, "z0,8,0");
            try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));

            try sendGdbPacket(client_fd, "c");
            try std.testing.expectEqual(@as(u8, '+'), try recvByte(client_fd));

            // 'D' detach cleanly
            try sendGdbPacket(client_fd, "D");
            try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
        }
    };

    var client_ctx = ClientCtx{ .port = gdb_server.port };
    const client_thread = try std.Thread.spawn(.{}, ClientCtx.run, .{&client_ctx});
    var client_joined = false;
    defer if (!client_joined) client_thread.join();

    while (!client_ctx.ready_to_run.load(.acquire)) std.Thread.yield() catch {};

    const res = try inst.invokeFunctionName(allocator, &store, "run", &[_]zygos.Value{.{ .i32 = 0x10 }});
    defer allocator.free(res);

    client_thread.join();
    client_joined = true;
    if (client_ctx.err) |e| return e;

    try std.testing.expectEqual(@as(i32, 0x11223354), res[0].i32);
    try std.testing.expectEqual(@as(u32, 0x11223354), std.mem.readInt(u32, store.mems.items[0].data[4..8], .little));
    try std.testing.expectEqual(@as(u32, 0xDEADBEEF), std.mem.readInt(u32, store.mems.items[0].data[16..20], .little));
}

test "Native software breakpoint on JIT code stops in the JIT, resumes and removes cleanly (189)" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding or comptime builtin.single_threaded) return;
    if (!zygos.jit.has_native_jit) return;
    const allocator = std.testing.allocator;

    // func 0(a: i32, b: i32) -> i32: a * 7 + b
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x0C, 0x01,
        0x0A, 0x00, 0x20, 0x00, 0x41, 0x07, 0x6C, 0x20,
        0x01, 0x6A, 0x0B,
    };
    var dec = zygos.decoder.Decoder.init(&wasm_bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    var jit_mem = try zygos.jit.JitMemory.alloc(allocator, 64);
    jit_mem.protectAndFlush() catch |err| {
        if (err == error.PermissionDenied or err == error.AccessDenied) {
            jit_mem.deinit();
            return;
        }
        return err;
    };
    if (jit_mem.interpreter_fallback) {
        jit_mem.deinit();
        return;
    }

    var disp = zygos.jit.JitDispatcher.init(allocator, jit_mem);
    defer disp.deinit();
    disp.module = &mod;
    disp.interp_baseline_threshold = 4;
    disp.hotness_profiler.thresholds.baseline = 5;
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    // Compile func 0 to the baseline tier before any breakpoint exists.
    for (0..6) |_| {
        try std.testing.expectEqual(@as(i64, 37), try disp.invoke(&store, 0, &.{ 5, 2 }));
    }
    disp.waitUntilNoActiveCompilations();
    try std.testing.expectEqual(@as(usize, 1), disp.compiled_funcs.items.len);
    try std.testing.expectEqual(zygos.jit.impl.JitTier.baseline, disp.compiled_funcs.items[0].tier);
    // Pin the tier: no promotion may swap the code under the breakpoint.
    disp.hotness_profiler.thresholds.optimizing = std.math.maxInt(u32);
    disp.hotness_profiler.thresholds.tier3 = std.math.maxInt(u32);

    const native_addr = disp.jit_code_ptrs[0].load(.acquire);
    try std.testing.expect(native_addr != 0);
    const code_ptr: [*]const u8 = @ptrFromInt(native_addr);
    const orig_byte = code_ptr[0];

    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);
    const client_fd = try connectLoopbackGdbClient(gdb_server.port);
    defer closeSocket(client_fd);
    var pkt_buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings("S05", try recvGdbPacketWithState(client_fd, &pkt_buf, false, gdb_server, 30_000));
    setRecvTimeout(client_fd, 10000);

    zygos.traps.initTraps();

    const InvokeWorker = struct {
        disp: *zygos.jit.JitDispatcher,
        store: *zygos.vm.Store,
        result: i64 = 0,
        failed: bool = false,
        completed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            zygos.vm.setActiveStore(self.store);
            defer zygos.vm.setActiveStore(null);
            if (self.disp.invoke(self.store, 0, &.{ 5, 2 })) |res| {
                self.result = res;
            } else |_| {
                self.failed = true;
            }
            self.completed.store(true, .release);
        }
    };

    // Z0 on the native entry address takes the native route, not the wasm map.
    var cmd_buf: [64]u8 = undefined;
    const z0_cmd = try std.fmt.bufPrint(&cmd_buf, "Z0,{x},1", .{native_addr});
    try sendGdbPacket(client_fd, z0_cmd);
    try std.testing.expectEqualStrings("OK", try recvGdbPacketWithState(client_fd, &pkt_buf, true, gdb_server, 30_000));

    // First hit: wait for the stop packet or for the invocation to finish.
    // On a tree without the native route the worker completes with no stop.
    var worker1 = InvokeWorker{ .disp = &disp, .store = &store };
    const t1 = try std.Thread.spawn(.{}, InvokeWorker.run, .{&worker1});
    var joined1 = false;
    var stop1: ?[]const u8 = null;
    defer if (!joined1) {
        // A failed assertion while the worker is parked at the stop
        // must resume it before joining, or the join waits forever on
        // the parked thread.
        if (stop1 != null) {
            sendGdbPacket(client_fd, "c") catch {};
            _ = recvByteWithState(client_fd, gdb_server, 5_000) catch {};
        }
        t1.join();
    };
    stop1 = try pollGdbPacketUntilWorkerDone(client_fd, &pkt_buf, gdb_server, &worker1.completed, 30_000);
    // True on both trees at this point: the function is compiled, baseline.
    try std.testing.expectEqual(@as(usize, 1), disp.compiled_funcs.items.len);
    try std.testing.expectEqual(zygos.jit.impl.JitTier.baseline, disp.compiled_funcs.items[0].tier);
    // The negative of the interpreter escape: it stopped as JIT code.
    try std.testing.expect(stop1 != null);
    try std.testing.expect(std.mem.startsWith(u8, stop1.?, "T05"));
    // The native address never entered the wasm breakpoint map.
    try std.testing.expect(!gdb_server.breakpoints.contains(native_addr));
    // While parked at the breakpoint its original byte is already restored.
    try std.testing.expectEqual(orig_byte, code_ptr[0]);
    try sendGdbPacket(client_fd, "c");
    try std.testing.expectEqual(@as(u8, '+'), try recvByteWithState(client_fd, gdb_server, 30_000));
    t1.join();
    joined1 = true;
    try std.testing.expect(worker1.completed.load(.acquire));
    try std.testing.expect(!worker1.failed);
    try std.testing.expectEqual(@as(i64, 37), worker1.result);
    // The resume stepped over the restored instruction and re-armed the patch.
    try std.testing.expectEqual(@as(u8, 0xCC), code_ptr[0]);

    // Second hit: the breakpoint survived the first resume.
    var worker2 = InvokeWorker{ .disp = &disp, .store = &store };
    const t2 = try std.Thread.spawn(.{}, InvokeWorker.run, .{&worker2});
    var joined2 = false;
    var stop2: ?[]const u8 = null;
    defer if (!joined2) {
        // Same resume-before-join cleanup as the first hit.
        if (stop2 != null) {
            sendGdbPacket(client_fd, "c") catch {};
            _ = recvByteWithState(client_fd, gdb_server, 5_000) catch {};
        }
        t2.join();
    };
    stop2 = try recvGdbPacketWithState(client_fd, &pkt_buf, false, gdb_server, 30_000);
    try std.testing.expect(std.mem.startsWith(u8, stop2.?, "T05"));
    try sendGdbPacket(client_fd, "c");
    try std.testing.expectEqual(@as(u8, '+'), try recvByteWithState(client_fd, gdb_server, 30_000));
    t2.join();
    joined2 = true;
    try std.testing.expect(worker2.completed.load(.acquire));
    try std.testing.expect(!worker2.failed);
    try std.testing.expectEqual(@as(i64, 37), worker2.result);

    // z0 restores the original byte; a later invocation runs without a stop.
    const z0_rm = try std.fmt.bufPrint(&cmd_buf, "z0,{x},1", .{native_addr});
    try sendGdbPacket(client_fd, z0_rm);
    try std.testing.expectEqualStrings("OK", try recvGdbPacketWithState(client_fd, &pkt_buf, true, gdb_server, 30_000));
    try std.testing.expectEqual(orig_byte, code_ptr[0]);

    var worker3 = InvokeWorker{ .disp = &disp, .store = &store };
    const t3 = try std.Thread.spawn(.{}, InvokeWorker.run, .{&worker3});
    var joined3 = false;
    defer if (!joined3) t3.join();
    const w3_start_ns = zygos.telemetry.getNsTimestamp();
    while (!worker3.completed.load(.acquire) and (zygos.telemetry.getNsTimestamp() -| w3_start_ns) < 30_000_000_000) {
        std.Thread.yield() catch {};
    }
    try std.testing.expect(worker3.completed.load(.acquire));
    t3.join();
    joined3 = true;
    try std.testing.expect(!worker3.failed);
    try std.testing.expectEqual(@as(i64, 37), worker3.result);
    setRecvTimeout(client_fd, 300);
    try std.testing.expectError(error.RecvFailed, recvByte(client_fd));
    setRecvTimeout(client_fd, 10000);

    try sendGdbPacket(client_fd, "D");
    try std.testing.expectEqualStrings("OK", try recvGdbPacketWithState(client_fd, &pkt_buf, true, gdb_server, 30_000));
}

test "Native breakpoint retires when slab code is discarded and the address is reused (189)" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding or comptime builtin.single_threaded) return;
    if (!zygos.jit.has_native_jit) return;
    const allocator = std.testing.allocator;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);

    var jit_mem = try zygos.jit.JitMemory.alloc(allocator, 64);
    jit_mem.protectAndFlush() catch |err| {
        if (err == error.PermissionDenied or err == error.AccessDenied) {
            jit_mem.deinit();
            return;
        }
        return err;
    };
    if (jit_mem.interpreter_fallback) {
        jit_mem.deinit();
        return;
    }
    var disp = zygos.jit.JitDispatcher.init(allocator, jit_mem);
    defer disp.deinit();

    const code_a = [_]u8{ 0x55, 0x90, 0x90, 0xC3 };
    const addr_a = try disp.slab_alloc.allocateCode(&code_a);
    const addr_a_int = @intFromPtr(addr_a);
    try gdb_server.installNativeBreakpoint(addr_a_int);
    try std.testing.expectEqual(@as(u8, 0xCC), addr_a[0]);

    // Discarding the slab's contents retires the patch without any write.
    const reclaimed = disp.slab_alloc.sweepDeadCodeBytes(&.{});
    try std.testing.expectEqual(@as(usize, code_a.len), reclaimed);
    try std.testing.expect(!gdb_server.sw_patches.contains(addr_a_int));

    // New code reuses the same address; its first byte differs from the
    // byte the retired patch had saved.
    const code_b = [_]u8{ 0x53, 0x90, 0x90, 0xC3 };
    const addr_b = try disp.slab_alloc.allocateCode(&code_b);
    try std.testing.expectEqual(addr_a_int, @intFromPtr(addr_b));
    try std.testing.expectEqual(@as(u8, 0x53), addr_b[0]);

    // Neither removal nor teardown may write the saved byte over code B.
    try gdb_server.removeNativeBreakpoint(addr_a_int);
    gdb_server.deinit();
    store.gdb_state = null;
    try std.testing.expectEqual(@as(u8, 0x53), addr_b[0]);
}

test "Native breakpoint retires when its code region is unregistered (189)" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding or comptime builtin.single_threaded) return;
    if (!zygos.jit.has_native_jit) return;
    const allocator = std.testing.allocator;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);

    var mem = try zygos.jit.JitMemory.alloc(allocator, 4096);
    const code_a = [_]u8{ 0x55, 0x90, 0x90, 0xC3 };
    _ = try mem.writeCode(&code_a);
    try mem.protectAndFlush();
    const base = @intFromPtr(mem.ptr);
    try gdb_server.installNativeBreakpoint(base);
    try std.testing.expectEqual(@as(u8, 0xCC), mem.ptr[0]);

    // The same unregistration JitMemory.deinit performs retires the patch.
    zygos.vm.traps.unregisterJitCodeRegion(@intFromPtr(mem.ptr));
    try std.testing.expect(!gdb_server.sw_patches.contains(base));

    // Simulate new code reusing the address, then tear the server down.
    try mem.makeWritable();
    mem.ptr[0] = 0x53;
    gdb_server.deinit();
    store.gdb_state = null;
    try std.testing.expectEqual(@as(u8, 0x53), mem.ptr[0]);
    mem.deinit();
}

test "Native stop publishes the stopped thread's real register context (189)" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding or comptime builtin.single_threaded) return;
    if (!zygos.jit.has_native_jit) return;
    const allocator = std.testing.allocator;

    // func 0(a: i32, b: i32) -> i32: a * 7 + b
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x0C, 0x01,
        0x0A, 0x00, 0x20, 0x00, 0x41, 0x07, 0x6C, 0x20,
        0x01, 0x6A, 0x0B,
    };
    var dec = zygos.decoder.Decoder.init(&wasm_bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    var jit_mem = try zygos.jit.JitMemory.alloc(allocator, 64);
    jit_mem.protectAndFlush() catch |err| {
        if (err == error.PermissionDenied or err == error.AccessDenied) {
            jit_mem.deinit();
            return;
        }
        return err;
    };
    if (jit_mem.interpreter_fallback) {
        jit_mem.deinit();
        return;
    }

    var disp = zygos.jit.JitDispatcher.init(allocator, jit_mem);
    defer disp.deinit();
    disp.module = &mod;
    disp.interp_baseline_threshold = 4;
    disp.hotness_profiler.thresholds.baseline = 5;
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    for (0..6) |_| {
        try std.testing.expectEqual(@as(i64, 37), try disp.invoke(&store, 0, &.{ 5, 2 }));
    }
    disp.waitUntilNoActiveCompilations();
    try std.testing.expectEqual(@as(usize, 1), disp.compiled_funcs.items.len);
    disp.hotness_profiler.thresholds.optimizing = std.math.maxInt(u32);
    disp.hotness_profiler.thresholds.tier3 = std.math.maxInt(u32);

    const native_addr = disp.jit_code_ptrs[0].load(.acquire);
    try std.testing.expect(native_addr != 0);

    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);
    const client_fd = try connectLoopbackGdbClient(gdb_server.port);
    defer closeSocket(client_fd);
    var pkt_buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings("S05", try recvGdbPacketWithState(client_fd, &pkt_buf, false, gdb_server, 30_000));
    setRecvTimeout(client_fd, 10000);

    zygos.traps.initTraps();

    const SnapshotWorker = struct {
        disp: *zygos.jit.JitDispatcher,
        store: *zygos.vm.Store,
        result: i64 = 0,
        failed: bool = false,
        completed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        stack_anchor: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

        fn run(self: *@This()) void {
            zygos.vm.setActiveStore(self.store);
            defer zygos.vm.setActiveStore(null);
            var marker: u8 = 0;
            self.stack_anchor.store(@intFromPtr(&marker), .release);
            if (self.disp.invoke(self.store, 0, &.{ 5, 2 })) |res| {
                self.result = res;
            } else |_| {
                self.failed = true;
            }
            self.completed.store(true, .release);
        }
    };

    var cmd_buf: [64]u8 = undefined;
    const z0_cmd = try std.fmt.bufPrint(&cmd_buf, "Z0,{x},1", .{native_addr});
    try sendGdbPacket(client_fd, z0_cmd);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));

    var worker = SnapshotWorker{ .disp = &disp, .store = &store };
    const t1 = try std.Thread.spawn(.{}, SnapshotWorker.run, .{&worker});
    var joined = false;
    var stop_pkt: ?[]const u8 = null;
    defer if (!joined) {
        // A failed assertion while the worker is parked at the stop
        // must resume it before joining, or the join waits forever on
        // the parked thread.
        if (stop_pkt != null) {
            sendGdbPacket(client_fd, "c") catch {};
            _ = recvByte(client_fd) catch {};
        }
        t1.join();
    };
    setRecvTimeout(client_fd, 200);
    var poll_slices: usize = 0;
    while (poll_slices < 50) : (poll_slices += 1) {
        if (recvGdbPacket(client_fd, &pkt_buf, false)) |pkt| {
            stop_pkt = pkt;
            break;
        } else |_| {}
        if (worker.completed.load(.acquire)) break;
    }
    setRecvTimeout(client_fd, 10000);
    try std.testing.expect(stop_pkt != null);
    try std.testing.expect(std.mem.startsWith(u8, stop_pkt.?, "T05"));

    // The producer published the stopped thread's real context: both PC
    // slots hold the breakpoint address, and the stack pointer is a
    // live stack address just below the worker's own frame anchor. On
    // the base tree the snapshot stays null at a native stop and `g`
    // falls back to the synthetic file (zero stack slot).
    const snap = gdb_server.jit_reg_snapshot orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 20), snap.len);
    try std.testing.expectEqual(native_addr, snap[0]);
    try std.testing.expectEqual(native_addr, snap[16]);
    const sp = snap[1];
    const anchor = worker.stack_anchor.load(.acquire);
    try std.testing.expect(anchor != 0);
    try std.testing.expect(sp != 0);
    try std.testing.expect(sp < anchor);
    try std.testing.expect(anchor - sp < (1 << 20));
    try std.testing.expect(sp % 8 == 0);
    // x86_64 EFLAGS bit 1 is architecturally always set: a context a
    // producer invented or zeroed cannot satisfy this together with
    // the stack checks above.
    try std.testing.expect(snap[18] & 2 != 0);
    // The word at the top of the stopped stack is the return address
    // the compiled entry was called with: never zero.
    const ret_word: *const u64 = @ptrFromInt(@as(usize, @intCast(sp)));
    try std.testing.expect(ret_word.* != 0);

    // The same values come back over the wire in `g`.
    try sendGdbPacket(client_fd, "g");
    const g_resp = try recvGdbPacket(client_fd, &pkt_buf, true);
    if (comptime builtin.cpu.arch == .x86_64) {
        // Canonical layout: the program counter rides in the rip
        // field, the stack pointer in rsp, and the flags in the
        // 4-byte eflags field (the low half of the internal slot).
        try std.testing.expectEqual(@as(usize, 1120), g_resp.len);
        try std.testing.expectEqual(native_addr, try parseRegBytes(g_resp, 128, 8));
        try std.testing.expectEqual(sp, try parseRegBytes(g_resp, 56, 8));
        try std.testing.expectEqual(@as(u64, @as(u32, @truncate(snap[18]))), try parseRegBytes(g_resp, 136, 4));
    } else {
        try std.testing.expectEqual(@as(usize, 20 * 16), g_resp.len);
        try std.testing.expectEqual(native_addr, parseRegSlot(g_resp, 0));
        try std.testing.expectEqual(native_addr, parseRegSlot(g_resp, 16));
        try std.testing.expectEqual(sp, parseRegSlot(g_resp, 1));
        try std.testing.expectEqual(snap[18], parseRegSlot(g_resp, 18));
    }

    try sendGdbPacket(client_fd, "c");
    try std.testing.expectEqual(@as(u8, '+'), try recvByte(client_fd));
    t1.join();
    joined = true;
    try std.testing.expect(worker.completed.load(.acquire));
    try std.testing.expect(!worker.failed);
    try std.testing.expectEqual(@as(i64, 37), worker.result);

    // The resume cleared the publication: no stale context is served
    // once the stop is over.
    try std.testing.expect(gdb_server.jit_reg_snapshot == null);

    const z0_rm = try std.fmt.bufPrint(&cmd_buf, "z0,{x},1", .{native_addr});
    try sendGdbPacket(client_fd, z0_rm);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));

    try sendGdbPacket(client_fd, "D");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
}

test "Native m/M route serves JIT code memory and guards the write side (189)" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding or comptime builtin.single_threaded) return;
    if (!zygos.jit.has_native_jit) return;
    const allocator = std.testing.allocator;

    // func 0(a: i32, b: i32) -> i32: a * 7 + b
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x0C, 0x01,
        0x0A, 0x00, 0x20, 0x00, 0x41, 0x07, 0x6C, 0x20,
        0x01, 0x6A, 0x0B,
    };
    var dec = zygos.decoder.Decoder.init(&wasm_bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    var jit_mem = try zygos.jit.JitMemory.alloc(allocator, 64);
    jit_mem.protectAndFlush() catch |err| {
        if (err == error.PermissionDenied or err == error.AccessDenied) {
            jit_mem.deinit();
            return;
        }
        return err;
    };
    if (jit_mem.interpreter_fallback) {
        jit_mem.deinit();
        return;
    }

    var disp = zygos.jit.JitDispatcher.init(allocator, jit_mem);
    defer disp.deinit();
    disp.module = &mod;
    disp.interp_baseline_threshold = 4;
    disp.hotness_profiler.thresholds.baseline = 5;
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    for (0..6) |_| {
        try std.testing.expectEqual(@as(i64, 37), try disp.invoke(&store, 0, &.{ 5, 2 }));
    }
    disp.waitUntilNoActiveCompilations();
    try std.testing.expectEqual(@as(usize, 1), disp.compiled_funcs.items.len);
    disp.hotness_profiler.thresholds.optimizing = std.math.maxInt(u32);
    disp.hotness_profiler.thresholds.tier3 = std.math.maxInt(u32);

    const native_addr = disp.jit_code_ptrs[0].load(.acquire);
    try std.testing.expect(native_addr != 0);
    try std.testing.expect(zygos.traps.isPcInCodeRegions(native_addr + 16));
    const code_ptr: [*]const u8 = @ptrFromInt(native_addr);
    const orig_byte = code_ptr[0];
    const orig_byte16 = code_ptr[16];

    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);
    const client_fd = try connectLoopbackGdbClient(gdb_server.port);
    defer closeSocket(client_fd);
    var pkt_buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings("S05", try recvGdbPacketWithState(client_fd, &pkt_buf, false, gdb_server, 30_000));
    setRecvTimeout(client_fd, 10000);

    zygos.traps.initTraps();

    var cmd_buf: [96]u8 = undefined;
    const z0_cmd = try std.fmt.bufPrint(&cmd_buf, "Z0,{x},1", .{native_addr});
    try sendGdbPacket(client_fd, z0_cmd);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    const z0_cmd16 = try std.fmt.bufPrint(&cmd_buf, "Z0,{x},1", .{native_addr + 16});
    try sendGdbPacket(client_fd, z0_cmd16);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expectEqual(@as(u8, 0xCC), code_ptr[0]);
    try std.testing.expectEqual(@as(u8, 0xCC), code_ptr[16]);

    // The bytes the route must serve: the real code with the original
    // byte in place of each planted trap byte. This expectation holds
    // in both the armed and the stopped state (the declared read
    // semantics); on the base tree the request is refused with E01
    // because the interpreter route cannot serve a native address.
    var expected: [20]u8 = undefined;
    @memcpy(expected[0..20], code_ptr[0..20]);
    expected[0] = orig_byte;
    expected[16] = orig_byte16;
    var exp_hex: [40]u8 = undefined;
    for (expected, 0..) |b, i| {
        _ = try std.fmt.bufPrint(exp_hex[i * 2 ..], "{x:0>2}", .{b});
    }

    const m_cmd = try std.fmt.bufPrint(&cmd_buf, "m{x},14", .{native_addr});
    try sendGdbPacket(client_fd, m_cmd);
    try std.testing.expectEqualStrings(&exp_hex, try recvGdbPacket(client_fd, &pkt_buf, true));

    // A native write with no stop in effect is refused by both routes.
    const m_big = try std.fmt.bufPrint(&cmd_buf, "M{x},1:cc", .{native_addr});
    try sendGdbPacket(client_fd, m_big);
    try std.testing.expectEqualStrings("E01", try recvGdbPacket(client_fd, &pkt_buf, true));

    // An address in neither the JIT regions nor the guest memory is
    // refused on the read side too.
    try sendGdbPacket(client_fd, "m1000,4");
    try std.testing.expectEqualStrings("E01", try recvGdbPacket(client_fd, &pkt_buf, true));

    const InvokeWorker = struct {
        disp: *zygos.jit.JitDispatcher,
        store: *zygos.vm.Store,
        result: i64 = 0,
        failed: bool = false,
        completed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            zygos.vm.setActiveStore(self.store);
            defer zygos.vm.setActiveStore(null);
            if (self.disp.invoke(self.store, 0, &.{ 5, 2 })) |res| {
                self.result = res;
            } else |_| {
                self.failed = true;
            }
            self.completed.store(true, .release);
        }
    };

    var worker = InvokeWorker{ .disp = &disp, .store = &store };
    const t1 = try std.Thread.spawn(.{}, InvokeWorker.run, .{&worker});
    var joined = false;
    var stop_pkt: ?[]const u8 = null;
    defer if (!joined) {
        // A failed assertion while the worker is parked at the stop
        // must resume it before joining, or the join waits forever on
        // the parked thread.
        if (stop_pkt != null) {
            sendGdbPacket(client_fd, "c") catch {};
            _ = recvByte(client_fd) catch {};
        }
        t1.join();
    };
    setRecvTimeout(client_fd, 200);
    var poll_slices: usize = 0;
    while (poll_slices < 50) : (poll_slices += 1) {
        if (recvGdbPacket(client_fd, &pkt_buf, false)) |pkt| {
            stop_pkt = pkt;
            break;
        } else |_| {}
        if (worker.completed.load(.acquire)) break;
    }
    setRecvTimeout(client_fd, 10000);
    try std.testing.expect(stop_pkt != null);
    try std.testing.expect(std.mem.startsWith(u8, stop_pkt.?, "T05"));

    // Stopped at the entry patch: its byte is already restored in
    // memory, and the read route serves exactly the same bytes as in
    // the armed state. (The command is rebuilt here: cmd_buf has been
    // reused since the armed read, so the earlier slice is stale.)
    const m_cmd2 = try std.fmt.bufPrint(&cmd_buf, "m{x},14", .{native_addr});
    try sendGdbPacket(client_fd, m_cmd2);
    try std.testing.expectEqualStrings(&exp_hex, try recvGdbPacket(client_fd, &pkt_buf, true));

    // An idempotent write at an unpatched offset inside the region
    // goes through and reads back unchanged.
    const m_w8 = try std.fmt.bufPrint(&cmd_buf, "M{x},1:{x:0>2}", .{ native_addr + 8, expected[8] });
    try sendGdbPacket(client_fd, m_w8);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    const m_r8 = try std.fmt.bufPrint(&cmd_buf, "m{x},1", .{native_addr + 8});
    try sendGdbPacket(client_fd, m_r8);
    var exp8: [2]u8 = undefined;
    _ = try std.fmt.bufPrint(&exp8, "{x:0>2}", .{expected[8]});
    try std.testing.expectEqualStrings(&exp8, try recvGdbPacket(client_fd, &pkt_buf, true));

    // A write at the stopped patch address lands in memory and in the
    // patch's saved original bytes together; restoring the byte by the
    // same route leaves both in the original state.
    const m_w90 = try std.fmt.bufPrint(&cmd_buf, "M{x},1:90", .{native_addr});
    try sendGdbPacket(client_fd, m_w90);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expectEqual(@as(u8, 0x90), code_ptr[0]);
    try std.testing.expectEqual(@as(u8, 0x90), gdb_server.sw_patches.get(native_addr).?.orig_bytes[0]);
    const m_wback = try std.fmt.bufPrint(&cmd_buf, "M{x},1:{x:0>2}", .{ native_addr, orig_byte });
    try sendGdbPacket(client_fd, m_wback);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expectEqual(orig_byte, code_ptr[0]);
    try std.testing.expectEqual(orig_byte, gdb_server.sw_patches.get(native_addr).?.orig_bytes[0]);

    // A write under the still-armed second patch touches only its
    // saved original bytes: the trap byte stays planted in memory.
    const m_w16 = try std.fmt.bufPrint(&cmd_buf, "M{x},1:90", .{native_addr + 16});
    try sendGdbPacket(client_fd, m_w16);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expectEqual(@as(u8, 0xCC), code_ptr[16]);
    try std.testing.expectEqual(@as(u8, 0x90), gdb_server.sw_patches.get(native_addr + 16).?.orig_bytes[0]);
    const m_w16back = try std.fmt.bufPrint(&cmd_buf, "M{x},1:{x:0>2}", .{ native_addr + 16, orig_byte16 });
    try sendGdbPacket(client_fd, m_w16back);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expectEqual(orig_byte16, gdb_server.sw_patches.get(native_addr + 16).?.orig_bytes[0]);

    // A write outside every route is refused even during the stop.
    try sendGdbPacket(client_fd, "M1000,4:00000000");
    try std.testing.expectEqualStrings("E01", try recvGdbPacket(client_fd, &pkt_buf, true));

    // Removing the second patch restores its original byte; the parked
    // invocation then completes with the expected result, and the
    // entry patch is re-armed by the resume's step-over.
    const z0_rm16 = try std.fmt.bufPrint(&cmd_buf, "z0,{x},1", .{native_addr + 16});
    try sendGdbPacket(client_fd, z0_rm16);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expectEqual(orig_byte16, code_ptr[16]);

    try sendGdbPacket(client_fd, "c");
    try std.testing.expectEqual(@as(u8, '+'), try recvByte(client_fd));
    t1.join();
    joined = true;
    try std.testing.expect(worker.completed.load(.acquire));
    try std.testing.expect(!worker.failed);
    try std.testing.expectEqual(@as(i64, 37), worker.result);
    try std.testing.expectEqual(@as(u8, 0xCC), code_ptr[0]);

    const z0_rm = try std.fmt.bufPrint(&cmd_buf, "z0,{x},1", .{native_addr});
    try sendGdbPacket(client_fd, z0_rm);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expectEqual(orig_byte, code_ptr[0]);

    try sendGdbPacket(client_fd, "D");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
}

test "Hardware points planted through the server arm the executing thread and fire (189)" {
    // The production self-sync executes on Windows x86_64 only; on the
    // other platforms arming through this caller is a named ceiling and
    // this test does not run.
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag != .windows or comptime builtin.single_threaded) return;
    if (!zygos.jit.has_native_jit) return;
    const allocator = std.testing.allocator;

    // func 0(v: i32) -> i32: mem[64..68] = v (little endian); return v
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00,
        0x01, 0x07, 0x0B, 0x02, 0x01, 0x66, 0x00, 0x00,
        0x03, 0x6D, 0x65, 0x6D, 0x02, 0x00, 0x0A, 0x0E,
        0x01, 0x0C, 0x00, 0x41, 0xC0, 0x00, 0x20, 0x00,
        0x36, 0x02, 0x00, 0x20, 0x00, 0x0B,
    };
    var dec = zygos.decoder.Decoder.init(&wasm_bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    var jit_mem = try zygos.jit.JitMemory.alloc(allocator, 64);
    jit_mem.protectAndFlush() catch |err| {
        if (err == error.PermissionDenied or err == error.AccessDenied) {
            jit_mem.deinit();
            return;
        }
        return err;
    };
    if (jit_mem.interpreter_fallback) {
        jit_mem.deinit();
        return;
    }

    var disp = zygos.jit.JitDispatcher.init(allocator, jit_mem);
    defer disp.deinit();
    disp.module = &mod;
    disp.interp_baseline_threshold = 4;
    disp.hotness_profiler.thresholds.baseline = 5;
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    // Compile func 0 before any point exists.
    for (0..6) |_| {
        try std.testing.expectEqual(@as(i64, 0), try disp.invoke(&store, 0, &.{0}));
    }
    disp.waitUntilNoActiveCompilations();
    try std.testing.expectEqual(@as(usize, 1), disp.compiled_funcs.items.len);
    disp.hotness_profiler.thresholds.optimizing = std.math.maxInt(u32);
    disp.hotness_profiler.thresholds.tier3 = std.math.maxInt(u32);

    const native_addr = disp.jit_code_ptrs[0].load(.acquire);
    try std.testing.expect(native_addr != 0);
    // The host address the compiled store writes through: the same
    // pointer the dispatcher loads into the JIT context.
    const mem_base = store.mems.items[inst.mem_addrs[0]].data.ptr;
    const watched_addr: u64 = @intFromPtr(mem_base) + 0x40;

    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);
    const client_fd = try connectLoopbackGdbClient(gdb_server.port);
    defer closeSocket(client_fd);
    var pkt_buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings("S05", try recvGdbPacketWithState(client_fd, &pkt_buf, false, gdb_server, 30_000));
    setRecvTimeout(client_fd, 10000);

    zygos.traps.initTraps();

    const InvokeWorker = struct {
        disp: *zygos.jit.JitDispatcher,
        store: *zygos.vm.Store,
        arg: i64,
        result: i64 = 0,
        failed: bool = false,
        completed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            zygos.vm.setActiveStore(self.store);
            defer zygos.vm.setActiveStore(null);
            if (self.disp.invoke(self.store, 0, &.{self.arg})) |res| {
                self.result = res;
            } else |_| {
                self.failed = true;
            }
            self.completed.store(true, .release);
        }
    };

    var cmd_buf: [96]u8 = undefined;

    // Phase A: a hardware breakpoint on the compiled entry, planted
    // through the packet path. On the base tree the packet is answered
    // OK but no production caller ever arms the executing thread, so
    // the invocation completes with no stop.
    const z1_cmd = try std.fmt.bufPrint(&cmd_buf, "Z1,{x},1", .{native_addr});
    try sendGdbPacket(client_fd, z1_cmd);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));

    var worker1 = InvokeWorker{ .disp = &disp, .store = &store, .arg = 0x0B0B0B0B };
    const t1 = try std.Thread.spawn(.{}, InvokeWorker.run, .{&worker1});
    var joined1 = false;
    var stop1: ?[]const u8 = null;
    defer if (!joined1) {
        if (stop1 != null) {
            sendGdbPacket(client_fd, "c") catch {};
            _ = recvByte(client_fd) catch {};
        }
        t1.join();
    };
    setRecvTimeout(client_fd, 200);
    var poll_slices: usize = 0;
    while (poll_slices < 50) : (poll_slices += 1) {
        if (recvGdbPacket(client_fd, &pkt_buf, false)) |pkt| {
            stop1 = pkt;
            break;
        } else |_| {}
        if (worker1.completed.load(.acquire)) break;
    }
    setRecvTimeout(client_fd, 10000);
    try std.testing.expect(stop1 != null);
    try std.testing.expect(std.mem.startsWith(u8, stop1.?, "T05"));
    try std.testing.expect(std.mem.indexOf(u8, stop1.?, "watch:") == null);
    try std.testing.expect(!worker1.completed.load(.acquire));

    // Removing the point while the thread is parked disarms it: the
    // resume path re-syncs the parked thread before guest code runs
    // again, so the invocation completes with no second stop.
    const z1_rm = try std.fmt.bufPrint(&cmd_buf, "z1,{x},1", .{native_addr});
    try sendGdbPacket(client_fd, z1_rm);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try sendGdbPacket(client_fd, "c");
    try std.testing.expectEqual(@as(u8, '+'), try recvByte(client_fd));
    t1.join();
    joined1 = true;
    try std.testing.expect(worker1.completed.load(.acquire));
    try std.testing.expect(!worker1.failed);
    try std.testing.expectEqual(@as(i64, 0x0B0B0B0B), worker1.result);

    // Phase B: a write watchpoint on the guest word, planted the same
    // way. The data trap fires after the store lands, so the word
    // already holds the written value while the thread is parked.
    const z2_cmd = try std.fmt.bufPrint(&cmd_buf, "Z2,{x},4", .{watched_addr});
    try sendGdbPacket(client_fd, z2_cmd);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));

    var worker2 = InvokeWorker{ .disp = &disp, .store = &store, .arg = 0x11223344 };
    const t2 = try std.Thread.spawn(.{}, InvokeWorker.run, .{&worker2});
    var joined2 = false;
    var stop2: ?[]const u8 = null;
    defer if (!joined2) {
        if (stop2 != null) {
            sendGdbPacket(client_fd, "c") catch {};
            _ = recvByte(client_fd) catch {};
        }
        t2.join();
    };
    setRecvTimeout(client_fd, 200);
    poll_slices = 0;
    while (poll_slices < 50) : (poll_slices += 1) {
        if (recvGdbPacket(client_fd, &pkt_buf, false)) |pkt| {
            stop2 = pkt;
            break;
        } else |_| {}
        if (worker2.completed.load(.acquire)) break;
    }
    setRecvTimeout(client_fd, 10000);
    try std.testing.expect(stop2 != null);
    var watch_prefix: [32]u8 = undefined;
    const watch_prefix_str = try std.fmt.bufPrint(&watch_prefix, "T05watch:{x};", .{watched_addr});
    try std.testing.expect(std.mem.startsWith(u8, stop2.?, watch_prefix_str));
    try std.testing.expectEqual(@as(u32, 0x11223344), std.mem.readInt(u32, mem_base[0x40..0x44], .little));

    const z2_rm = try std.fmt.bufPrint(&cmd_buf, "z2,{x},4", .{watched_addr});
    try sendGdbPacket(client_fd, z2_rm);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try sendGdbPacket(client_fd, "c");
    try std.testing.expectEqual(@as(u8, '+'), try recvByte(client_fd));
    t2.join();
    joined2 = true;
    try std.testing.expect(worker2.completed.load(.acquire));
    try std.testing.expect(!worker2.failed);
    try std.testing.expectEqual(@as(i64, 0x11223344), worker2.result);

    // Phase C: with both points removed, a fresh invocation runs to
    // completion with no stop at all: the removals disarmed the
    // executing threads, not just the server state.
    var worker3 = InvokeWorker{ .disp = &disp, .store = &store, .arg = 0x55667788 };
    const t3 = try std.Thread.spawn(.{}, InvokeWorker.run, .{&worker3});
    var joined3 = false;
    defer if (!joined3) {
        if (!worker3.completed.load(.acquire)) {
            sendGdbPacket(client_fd, "c") catch {};
            _ = recvByte(client_fd) catch {};
        }
        t3.join();
    };
    var spins: usize = 0;
    while (!worker3.completed.load(.acquire) and spins < 500_000) : (spins += 1) {
        std.Thread.yield() catch {};
    }
    try std.testing.expect(worker3.completed.load(.acquire));
    t3.join();
    joined3 = true;
    try std.testing.expect(!worker3.failed);
    try std.testing.expectEqual(@as(i64, 0x55667788), worker3.result);
    try std.testing.expectEqual(@as(u32, 0x55667788), std.mem.readInt(u32, mem_base[0x40..0x44], .little));
    setRecvTimeout(client_fd, 300);
    try std.testing.expectError(error.RecvFailed, recvByte(client_fd));

    try sendGdbPacket(client_fd, "D");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
}

test "Hardware arming is per thread: a stale executing thread keeps the software watchpoint check (189)" {
    // The per-thread generation only moves on the Windows x86_64
    // self-sync; elsewhere this test does not run.
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag != .windows or comptime builtin.single_threaded) return;
    const allocator = std.testing.allocator;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);
    const client_fd = try connectLoopbackGdbClient(gdb_server.port);
    defer closeSocket(client_fd);
    var pkt_buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings("S05", try recvGdbPacketWithState(client_fd, &pkt_buf, false, gdb_server, 30_000));
    setRecvTimeout(client_fd, 10000);

    const Probe = struct {
        gdb_state: *gdb.GdbState,
        gate: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        inside: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        check_inside: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            gdb.hw_arming.enterExecution(self.gdb_state);
            self.inside.store(true, .release);
            while (!self.gate.load(.acquire)) std.Thread.yield() catch {};
            self.check_inside.store(self.gdb_state.needsSoftwareWatchpointCheck(), .release);
            gdb.hw_arming.exitExecution(self.gdb_state);
            self.done.store(true, .release);
        }

        fn waitInside(self: *@This()) void {
            var spins: usize = 0;
            while (!self.inside.load(.acquire) and spins < 500_000) : (spins += 1) {
                std.Thread.yield() catch {};
            }
        }

        fn waitDone(self: *@This()) void {
            var spins: usize = 0;
            while (!self.done.load(.acquire) and spins < 500_000) : (spins += 1) {
                std.Thread.yield() catch {};
            }
        }
    };

    // Thread T enters execution before any point exists and stays in.
    var probe_t = Probe{ .gdb_state = gdb_server };
    const tt = try std.Thread.spawn(.{}, Probe.run, .{&probe_t});
    probe_t.waitInside();
    try std.testing.expect(probe_t.inside.load(.acquire));

    // Plant a write watchpoint through the packet path.
    try sendGdbPacket(client_fd, "Z2,1000,4");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    // Nobody armed yet: the check is on.
    try std.testing.expect(gdb_server.needsSoftwareWatchpointCheck());

    // Thread W enters after the plant and arms itself at the entry.
    var probe_w = Probe{ .gdb_state = gdb_server };
    const tw = try std.Thread.spawn(.{}, Probe.run, .{&probe_w});
    probe_w.waitInside();
    try std.testing.expect(probe_w.inside.load(.acquire));
    // The global flags now read armed; a caller outside any execution
    // (this main thread) keeps the flag semantics the manual sync was
    // built on, so its check is off.
    try std.testing.expect(!gdb_server.needsSoftwareWatchpointCheck());

    // T never re-synced after the plant: inside its execution the
    // software check stays on even though the global flags read armed.
    probe_t.gate.store(true, .release);
    probe_t.waitDone();
    tt.join();
    try std.testing.expect(probe_t.check_inside.load(.acquire));

    // W synced the current state at its entry: its check is off, the
    // bypass is real on the thread whose registers hold the point.
    probe_w.gate.store(true, .release);
    probe_w.waitDone();
    tw.join();
    try std.testing.expect(!probe_w.check_inside.load(.acquire));

    // Removal leaves no point behind: the check is off everywhere.
    try sendGdbPacket(client_fd, "z2,1000,4");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expect(!gdb_server.needsSoftwareWatchpointCheck());

    try sendGdbPacket(client_fd, "D");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
}

test "T11-U10: a stop produced mid-packet is delivered after the in-flight reply" {
    const allocator = std.testing.allocator;
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);
    const client_fd = try connectLoopbackGdbClient(gdb_server.port);
    defer closeSocket(client_fd);
    var pkt_buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings("S05", try recvGdbPacket(client_fd, &pkt_buf, false));

    // A large 'M' packet sent in two halves: after the first half the
    // server's parser sits inside the payload, and the packet is owed
    // a reply (the write route has no paused interpreter, so the
    // reply is the E01 refusal).
    var payload_buf: [4100]u8 = undefined;
    const m_prefix = "M40,7d0:";
    @memcpy(payload_buf[0..m_prefix.len], m_prefix);
    @memset(payload_buf[m_prefix.len .. m_prefix.len + 4000], 'a');
    const payload = payload_buf[0 .. m_prefix.len + 4000];
    var checksum: u8 = 0;
    for (payload) |b| checksum +%= b;
    var packet_buf: [4200]u8 = undefined;
    const packet = try std.fmt.bufPrint(&packet_buf, "${s}#{x:0>2}", .{ payload, checksum });
    const split = packet.len / 2;
    try sendRawBytes(client_fd, packet[0..split]);

    // The stop fires while the packet is half read. The executing
    // thread used to write the stop reply straight to the socket, so
    // it landed ahead of the reply the half-read packet was owed --
    // the interleave that made a real client discard the stop when
    // it arrived in place of an expected ack.
    const Stopper = struct {
        srv: *gdb.GdbState,
        fn run(s: *@This()) void {
            s.srv.triggerStop(null, 0x1000, 5) catch {};
        }
    };
    var stopper = Stopper{ .srv = gdb_server };
    const t_stop = try std.Thread.spawn(.{}, Stopper.run, .{&stopper});
    var spins: usize = 0;
    while (!gdb_server.interp_paused.load(.acquire) and spins < 100000) : (spins += 1) std.Thread.yield() catch {};
    try std.testing.expect(gdb_server.interp_paused.load(.acquire));
    // Give a direct socket send from the stop path time to land
    // before the packet completes; on the corrected server nothing
    // is sent from there at all.
    var settle_spins: usize = 0;
    while (settle_spins < 100_000) : (settle_spins += 1) std.Thread.yield() catch {};

    try sendRawBytes(client_fd, packet[split..]);

    // Read the raw byte stream until both replies have arrived, then
    // judge their order: the in-flight packet's reply first, the
    // held stop reply after it.
    var stream: [256]u8 = undefined;
    var stream_len: usize = 0;
    setRecvTimeout(client_fd, 200);
    var slices: usize = 0;
    while (slices < 50) : (slices += 1) {
        if (std.mem.indexOf(u8, stream[0..stream_len], "$E01#") != null and std.mem.indexOf(u8, stream[0..stream_len], "$T05#") != null) break;
        if (recvByte(client_fd)) |b| {
            stream[stream_len] = b;
            stream_len += 1;
        } else |_| {}
    }
    // Drain whatever is left of the two packets so the cleanup below
    // reads a quiet stream.
    var quiet: usize = 0;
    while (quiet < 3) {
        if (recvByte(client_fd)) |_| {
            quiet = 0;
        } else |_| {
            quiet += 1;
        }
    }
    setRecvTimeout(client_fd, 10000);
    const e01_at = std.mem.indexOf(u8, stream[0..stream_len], "$E01#") orelse return error.TestUnexpectedResult;
    const t05_at = std.mem.indexOf(u8, stream[0..stream_len], "$T05#") orelse return error.TestUnexpectedResult;
    try std.testing.expect(e01_at < t05_at);

    try sendGdbPacket(client_fd, "c");
    try std.testing.expectEqual(@as(u8, '+'), try recvByte(client_fd));
    t_stop.join();
    try sendGdbPacket(client_fd, "D");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
}

test "T11-U10: Z1 hardware execution point fires where debug registers cannot self-sync" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding or comptime builtin.single_threaded) return;
    // On platforms with the self-sync (Windows x86_64) the registry
    // entry alone is the plant and the U9 session proof covers it;
    // this test covers the platforms where that route is inert.
    if (gdb.hw_arming.self_sync_supported) return;
    if (!zygos.jit.has_native_jit) return;
    const allocator = std.testing.allocator;

    // func 0(a: i32, b: i32) -> i32: a * 7 + b
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x0C, 0x01,
        0x0A, 0x00, 0x20, 0x00, 0x41, 0x07, 0x6C, 0x20,
        0x01, 0x6A, 0x0B,
    };
    var dec = zygos.decoder.Decoder.init(&wasm_bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    var jit_mem = try zygos.jit.JitMemory.alloc(allocator, 64);
    jit_mem.protectAndFlush() catch |err| {
        if (err == error.PermissionDenied or err == error.AccessDenied) {
            jit_mem.deinit();
            return;
        }
        return err;
    };
    if (jit_mem.interpreter_fallback) {
        jit_mem.deinit();
        return;
    }

    var disp = zygos.jit.JitDispatcher.init(allocator, jit_mem);
    defer disp.deinit();
    disp.module = &mod;
    disp.interp_baseline_threshold = 4;
    disp.hotness_profiler.thresholds.baseline = 5;
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    // Compile func 0 to the baseline tier before any point exists.
    for (0..6) |_| {
        try std.testing.expectEqual(@as(i64, 37), try disp.invoke(&store, 0, &.{ 5, 2 }));
    }
    disp.waitUntilNoActiveCompilations();
    try std.testing.expectEqual(@as(usize, 1), disp.compiled_funcs.items.len);
    try std.testing.expectEqual(zygos.jit.impl.JitTier.baseline, disp.compiled_funcs.items[0].tier);
    // Pin the tier: no promotion may swap the code under the point.
    disp.hotness_profiler.thresholds.optimizing = std.math.maxInt(u32);
    disp.hotness_profiler.thresholds.tier3 = std.math.maxInt(u32);

    const native_addr = disp.jit_code_ptrs[0].load(.acquire);
    try std.testing.expect(native_addr != 0);

    const gdb_server = try gdb.GdbState.start(allocator, &store, 0);
    const client_fd = try connectLoopbackGdbClient(gdb_server.port);
    defer closeSocket(client_fd);
    var pkt_buf: [2048]u8 = undefined;
    try std.testing.expectEqualStrings("S05", try recvGdbPacketWithState(client_fd, &pkt_buf, false, gdb_server, 30_000));
    setRecvTimeout(client_fd, 10000);

    zygos.traps.initTraps();

    const InvokeWorker = struct {
        disp: *zygos.jit.JitDispatcher,
        store: *zygos.vm.Store,
        result: i64 = 0,
        failed: bool = false,
        completed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn run(self: *@This()) void {
            zygos.vm.setActiveStore(self.store);
            defer zygos.vm.setActiveStore(null);
            if (self.disp.invoke(self.store, 0, &.{ 5, 2 })) |res| {
                self.result = res;
            } else |_| {
                self.failed = true;
            }
            self.completed.store(true, .release);
        }
    };

    // Z1 on the native entry address: the registry entry alone was
    // accepted, answered OK and never fired on this platform; the
    // plant must also exist in the software patch map, which is what
    // makes the point fire here.
    var cmd_buf: [64]u8 = undefined;
    const z1_cmd = try std.fmt.bufPrint(&cmd_buf, "Z1,{x},1", .{native_addr});
    try sendGdbPacket(client_fd, z1_cmd);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expect(gdb_server.sw_patches.contains(native_addr));

    var worker = InvokeWorker{ .disp = &disp, .store = &store };
    const t1 = try std.Thread.spawn(.{}, InvokeWorker.run, .{&worker});
    var joined = false;
    var stop_pkt: ?[]const u8 = null;
    defer if (!joined) {
        if (stop_pkt != null) {
            sendGdbPacket(client_fd, "c") catch {};
            _ = recvByte(client_fd) catch {};
        }
        t1.join();
    };
    setRecvTimeout(client_fd, 200);
    var poll_slices: usize = 0;
    while (poll_slices < 50) : (poll_slices += 1) {
        if (recvGdbPacket(client_fd, &pkt_buf, false)) |pkt| {
            stop_pkt = pkt;
            break;
        } else |_| {}
        if (worker.completed.load(.acquire)) break;
    }
    setRecvTimeout(client_fd, 10000);
    try std.testing.expect(stop_pkt != null);
    try std.testing.expect(std.mem.startsWith(u8, stop_pkt.?, "T05"));

    // Removal during the stop takes the patch back out.
    const z1_rm = try std.fmt.bufPrint(&cmd_buf, "z1,{x},1", .{native_addr});
    try sendGdbPacket(client_fd, z1_rm);
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
    try std.testing.expect(!gdb_server.sw_patches.contains(native_addr));

    try sendGdbPacket(client_fd, "c");
    try std.testing.expectEqual(@as(u8, '+'), try recvByte(client_fd));
    t1.join();
    joined = true;
    try std.testing.expect(worker.completed.load(.acquire));
    try std.testing.expect(!worker.failed);
    try std.testing.expectEqual(@as(i64, 37), worker.result);

    try sendGdbPacket(client_fd, "D");
    try std.testing.expectEqualStrings("OK", try recvGdbPacket(client_fd, &pkt_buf, true));
}
