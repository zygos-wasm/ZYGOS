const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const gdb = zygos.gdb;
const harness = @import("gdb_test_harness.zig");
const closeSocket = harness.closeSocket;
const sendRawBytes = harness.sendRawBytes;
const recvByte = harness.recvByte;
const sendGdbPacket = harness.sendGdbPacket;
const recvGdbPacket = harness.recvGdbPacket;
const parseRegBytes = harness.parseRegBytes;
const writeRegBytes = harness.writeRegBytes;
const connectLoopbackGdbClient = harness.connectLoopbackGdbClient;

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
