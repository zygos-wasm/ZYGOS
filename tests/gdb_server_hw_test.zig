const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const gdb = zygos.gdb;
const harness = @import("gdb_test_harness.zig");
const WinSockAddr = harness.WinSockAddr;
const winsock = harness.winsock;
const closeSocket = harness.closeSocket;
const sendRawBytes = harness.sendRawBytes;
const recvByte = harness.recvByte;
const sendGdbPacket = harness.sendGdbPacket;
const recvGdbPacket = harness.recvGdbPacket;
const setRecvTimeout = harness.setRecvTimeout;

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
