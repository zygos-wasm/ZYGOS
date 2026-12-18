const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const vm = zygos.vm;

test "ZYGOS - Dynamic Growth Page Pinning and io_uring Auto-Update" {
    const allocator = std.testing.allocator;
    var vmem = try vm.virtual_mem.VirtualMemory.init(allocator);
    defer vmem.deinit();

    // 1. Initialize and pin
    try vmem.grow(65536);
    try vmem.pinPages();
    try std.testing.expect(vmem.is_pinned);

    // 2. Perform grow with active pinning (dynamically updates pinning for entire linear memory)
    try vmem.grow(131072);
    try std.testing.expect(vmem.is_pinned);
    try std.testing.expectEqual(@as(usize, 131072), vmem.committed_size);

    // 3. Test buffer integrity
    if (comptime builtin.os.tag == .linux) {
        const res = vmem.registerIoUringBuffer(1234);
        try std.testing.expectError(error.SystemResources, res);
        try std.testing.expectEqual(@as(i32, -1), vmem.registered_rings[0]);
    } else {
        const res = vmem.registerIoUringBuffer(1234);
        try std.testing.expectError(error.Unsupported, res);
    }
}

test "ZYGOS - MemoryInstance io_uring Integration Thread-Safe" {
    const allocator = std.testing.allocator;
    var mem = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 2, .shared = true, .is_64 = false });
    defer mem.deinit(allocator);

    if (comptime builtin.os.tag == .linux) {
        const res = mem.registerIoUringBuffer(9999);
        try std.testing.expectError(error.SystemResources, res);
    } else {
        const res = mem.registerIoUringBuffer(9999);
        try std.testing.expectError(error.Unsupported, res);
    }
}

test "ZYGOS - Concurrency Mutex Stress Test on VirtualMemory" {
    const allocator = std.testing.allocator;
    var vmem = try vm.virtual_mem.VirtualMemory.init(allocator);
    defer vmem.deinit();

    try vmem.grow(65536);

    const Helper = struct {
        fn run(v: *vm.virtual_mem.VirtualMemory) void {
            var i: usize = 0;
            while (i < 100) : (i += 1) {
                if (comptime builtin.os.tag == .linux) {
                    _ = v.registerIoUringBuffer(1234) catch {};
                    v.unregisterIoUringBuffer(1234);
                } else {
                    _ = v.registerIoUringBuffer(1234) catch {};
                }
            }
        }
    };

    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, Helper.run, .{&vmem});
    }

    for (threads) |t| {
        t.join();
    }
}

test "ZYGOS - 8GB Virtual Guard Pages and Hardware OOB Trap Catch" {
    const allocator = std.testing.allocator;
    var vmem = try vm.virtual_mem.VirtualMemory.init(allocator);
    defer vmem.deinit();

    try vmem.grow(65536);
    try std.testing.expectEqual(@as(usize, 65536), vmem.committed_size);
    try std.testing.expectEqual(@as(usize, 8 * 1024 * 1024 * 1024), vmem.reserved_size);

    vmem.base_ptr[0] = 0xAA;
    vmem.base_ptr[65535] = 0x55;
    try std.testing.expectEqual(@as(u8, 0xAA), vmem.base_ptr[0]);
    try std.testing.expectEqual(@as(u8, 0x55), vmem.base_ptr[65535]);

    const traps = zygos.vm.traps;
    traps.initTraps();
    traps.clearLastTrapInfo();
    traps.is_in_jit = true;
    traps.active_memory_base = @intFromPtr(vmem.base_ptr);
    traps.active_memory_size = vmem.committed_size;
    defer {
        traps.is_in_jit = false;
        traps.active_memory_base = 0;
        traps.active_memory_size = 0;
    }

    const setjmp_res = traps.zygosSetJmp(&traps.active_jmp_buf);
    if (setjmp_res == 0) {
        const uncommitted_ptr: *volatile u8 = @ptrCast(&vmem.base_ptr[70000]);
        _ = uncommitted_ptr.*;
        return error.ExpectedHardwareTrap;
    } else {
        try std.testing.expectEqual(@as(i32, 1), setjmp_res);
        try std.testing.expectEqual(@intFromPtr(&vmem.base_ptr[70000]), traps.last_trap_info.fault_addr);
        try std.testing.expect(traps.last_trap_info.fault_pc != 0);
        try std.testing.expect(!traps.last_trap_info.in_jit_code);
    }
}

test "ZYGOS - Trap CPU PC Recovery inside Registered JIT Code Region (VEH/POSIX)" {
    if (comptime !zygos.has_native_jit or (builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64)) {
        return;
    }

    const allocator = std.testing.allocator;
    var vmem = try vm.virtual_mem.VirtualMemory.init(allocator);
    defer vmem.deinit();
    try vmem.grow(65536);

    var exec_mem = try zygos.ExecutableMemory.init(allocator, 4096);
    defer exec_mem.deinit();
    try exec_mem.makeWritable();

    if (comptime builtin.cpu.arch == .x86_64) {
        if (comptime builtin.os.tag == .windows) {
            @memcpy(exec_mem.ptr[0..3], &[_]u8{ 0x8A, 0x01, 0xC3 }); // mov al, [rcx]; ret
        } else {
            @memcpy(exec_mem.ptr[0..3], &[_]u8{ 0x8A, 0x07, 0xC3 }); // mov al, [rdi]; ret
        }
    } else if (comptime builtin.cpu.arch == .aarch64) {
        std.mem.writeInt(u32, exec_mem.ptr[0..4], 0x39400000, .little); // ldrb w0, [x0]
        std.mem.writeInt(u32, exec_mem.ptr[4..8], 0xD65F03C0, .little); // ret
    }

    try exec_mem.makeExecutable();
    if (exec_mem.interpreter_fallback) return;

    const traps = zygos.vm.traps;
    const jit_base = @intFromPtr(exec_mem.ptr);
    try std.testing.expect(traps.isPcInCodeRegions(jit_base));
    try std.testing.expect(traps.isFaultPcInJitCode(jit_base));

    traps.initTraps();
    traps.clearLastTrapInfo();
    traps.setInJit(true);
    traps.active_memory_base = @intFromPtr(vmem.base_ptr);
    traps.active_memory_size = vmem.committed_size;
    defer {
        traps.setInJit(false);
        traps.active_memory_base = 0;
        traps.active_memory_size = 0;
    }

    const jit_load_fn: *const fn (*volatile u8) callconv(.c) u8 = @ptrCast(@alignCast(exec_mem.ptr));
    const fault_target: *volatile u8 = @ptrCast(&vmem.base_ptr[70000]);

    const setjmp_res = traps.zygosSetJmp(&traps.active_jmp_buf);
    if (setjmp_res == 0) {
        _ = jit_load_fn(fault_target);
        return error.ExpectedHardwareTrap;
    } else {
        try std.testing.expectEqual(@as(i32, 1), setjmp_res);
        const info = traps.last_trap_info;
        try std.testing.expectEqual(@intFromPtr(fault_target), info.fault_addr);
        try std.testing.expect(info.fault_pc >= jit_base);
        try std.testing.expect(info.fault_pc < jit_base + exec_mem.len);
        try std.testing.expect(info.in_jit_code);
    }
}

test "Hardware Traps - nested posixSignalHandler outside sandbox terminates without recursion" {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .freestanding or !builtin.link_libc) return;

    const c_proc = struct {
        extern "c" fn fork() std.c.pid_t;
        extern "c" fn waitpid(pid: std.c.pid_t, status: *c_int, options: c_int) std.c.pid_t;
    };

    const pid = c_proc.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        const traps = zygos.vm.traps;
        traps.initTraps();
        @atomicStore(bool, &traps.is_in_sandbox, false, .seq_cst);
        @atomicStore(bool, &traps.is_in_jit, false, .seq_cst);
        @atomicStore(bool, &traps.is_in_interpreter, false, .seq_cst);
        traps.in_trap_handler = true;
        var dummy_info = std.mem.zeroes(std.posix.siginfo_t);
        traps.posixSignalHandler(std.posix.SIG.ILL, &dummy_info, null);
        // Must never return.
        std.process.exit(99);
    }

    var status: c_int = 0;
    const waited = c_proc.waitpid(pid, &status, 0);
    try std.testing.expectEqual(pid, waited);
    // WIFEXITED: (status & 0x7f) == 0; WEXITSTATUS: (status >> 8) & 0xff.
    try std.testing.expectEqual(@as(c_int, 0), status & 0x7f);
    const expected_exit: c_int = 128 + @as(c_int, @intCast(@backingInt(std.posix.SIG.ILL)));
    try std.testing.expectEqual(expected_exit, (status >> 8) & 0xff);
}
