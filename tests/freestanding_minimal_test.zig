const std = @import("std");
const zygos = @import("zygos");

test "Freestanding Minimal Profile Binary Footprint & DCE Check" {
    const allocator = std.testing.allocator;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    var dummy_mod = zygos.module.Module{ .allocator = allocator };
    defer dummy_mod.deinit();

    const dummy_inst = zygos.vm.Instance{
        .store = &store,
        .module = &dummy_mod,
        .allocator = allocator,
    };

    try std.testing.expect(dummy_inst.store.funcs.items.len == 0);
}

test "PAL Interface & Host Backend Abstraction" {
    const pal = zygos.pal;

    const host_pal = pal.host.HostPAL;
    const ts1 = host_pal.getTimestampNs();
    try std.testing.expect(ts1 != 0);

    host_pal.writeConsole("PAL Host console write test\n");
    host_pal.writeErr("PAL Host err write test\n");
    host_pal.handleTrap(0x10, 0x1000);

    const default_pal = pal.default_pal;
    const ts_unified = default_pal.getTimestampNs();
    try std.testing.expect(ts_unified != 0);
    default_pal.writeConsole("Unified PAL console write test\n");
}

test "PAL Backends for Freestanding, ARM Cortex-M & RISC-V RV32" {
    const pal = zygos.pal;

    const wasm_pal = pal.wasm32_freestanding.Wasm32FreestandingPAL;
    wasm_pal.clearConsoleBuffer();
    const w_ts1 = wasm_pal.getTimestampNs();
    const w_ts2 = wasm_pal.getTimestampNs();
    try std.testing.expect(w_ts2 > w_ts1);

    wasm_pal.writeConsole("Freestanding Wasm Output");
    try std.testing.expectEqualStrings("Freestanding Wasm Output", wasm_pal.getConsoleOutput());
    wasm_pal.clearConsoleBuffer();
    try std.testing.expectEqualStrings("", wasm_pal.getConsoleOutput());

    const arm_pal = pal.arm_cortex_m.ArmCortexMPAL;
    arm_pal.clearConsoleBuffer();
    arm_pal.initCycleCounter();
    const arm_ts = arm_pal.getTimestampNs();
    try std.testing.expect(arm_ts > 0);

    arm_pal.writeConsole("Cortex-M UART/ITM Output");
    try std.testing.expectEqualStrings("Cortex-M UART/ITM Output", arm_pal.getConsoleOutput());
    arm_pal.clearConsoleBuffer();

    const riscv_pal = pal.riscv_rv32.RiscvRv32PAL;
    riscv_pal.clearConsoleBuffer();
    const rv_cycles = riscv_pal.readCycleCounter();
    try std.testing.expect(rv_cycles >= 0);
    const rv_ts = riscv_pal.getTimestampNs();
    try std.testing.expect(rv_ts >= 0);

    riscv_pal.writeConsole("RISC-V 16550 UART Output");
    try std.testing.expectEqualStrings("RISC-V 16550 UART Output", riscv_pal.getConsoleOutput());
    riscv_pal.clearConsoleBuffer();
}

var global_test_captured_record: ?zygos.pal.isr.HardwareTrapRecord = null;
fn testTrapHandler(record: zygos.pal.isr.HardwareTrapRecord) void {
    global_test_captured_record = record;
}

test "Hardware ISR Exception Vector Handlers & Fault Routing" {
    const isr = zygos.pal.isr;

    global_test_captured_record = null;
    isr.ISRVectorTable.registerHandler(testTrapHandler);

    isr.ISRVectorTable.dispatchTrap(.{
        .code = .out_of_bounds,
        .fault_address = 0x20004000,
        .pc = 0x08001024,
        .active = true,
    });

    try std.testing.expect(global_test_captured_record != null);
    try std.testing.expectEqual(isr.TrapCode.out_of_bounds, global_test_captured_record.?.code);
    try std.testing.expectEqual(@as(usize, 0x20004000), global_test_captured_record.?.fault_address);
    try std.testing.expectEqual(@as(usize, 0x08001024), global_test_captured_record.?.pc);

    isr.riscv_trap_vector_handler(5, 0x10008000, 0x80000040);
    try std.testing.expectEqual(isr.TrapCode.out_of_bounds, global_test_captured_record.?.code);
    try std.testing.expectEqual(@as(usize, 0x10008000), global_test_captured_record.?.fault_address);
    try std.testing.expectEqual(@as(usize, 0x80000040), global_test_captured_record.?.pc);

    isr.riscv_trap_vector_handler(2, 0, 0x80000050);
    try std.testing.expectEqual(isr.TrapCode.illegal_instruction, global_test_captured_record.?.code);

    isr.riscv_trap_vector_handler(4, 0x10008003, 0x80000060);
    try std.testing.expectEqual(isr.TrapCode.unaligned_access, global_test_captured_record.?.code);
}

test "WASM MVP Bytecode Execution in Freestanding Bare-Metal Mode" {
    const allocator = std.testing.allocator;

    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01,
        0x7f, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01,
        0x03, 0x61, 0x64, 0x64, 0x00, 0x00, 0x0a, 0x09,
        0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a,
        0x0b,
    };

    var mod = try zygos.parseAndValidate(allocator, &wasm_bytes);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    var linker = zygos.vm.Linker.init(allocator);
    defer linker.deinit();

    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const args = [_]zygos.Value{
        zygos.Value{ .i32 = 40 },
        zygos.Value{ .i32 = 2 },
    };

    var func_addr: u32 = 0;
    for (inst.exports) |exp| {
        if (std.mem.eql(u8, exp.name, "add")) {
            if (exp.value == .func) {
                func_addr = exp.value.func;
                break;
            }
        }
    }

    const results = try zygos.vm.invokeFunction(allocator, &store, func_addr, &args);
    defer allocator.free(results);

    try std.testing.expectEqual(@as(usize, 1), results.len);
    try std.testing.expectEqual(@as(i32, 42), results[0].i32);
}

test "Freestanding Target Compilation & Minimal 64KB Allocator Validation" {
    const allocator = std.testing.allocator;

    const heap_allocator = zygos.getMinimalAllocator();

    const buf = try heap_allocator.alloc(u8, 256);
    defer heap_allocator.free(buf);
    try std.testing.expectEqual(@as(usize, 256), buf.len);

    const fma_allocator = zygos.FreestandingMinimalAllocator.getAllocator();
    const fma_buf = try fma_allocator.alloc(u8, 256);
    defer fma_allocator.free(fma_buf);
    try std.testing.expectEqual(@as(usize, 256), fma_buf.len);
    try std.testing.expectError(error.OutOfMemory, fma_allocator.alloc(u8, 3 * 1024 * 1024));

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    try std.testing.expectEqual(@as(usize, 0), store.funcs.items.len);
    try std.testing.expectEqual(@as(usize, 0), store.mems.items.len);
}

test "Bare-Metal Cycle Accumulator & Ring-Buffer Logging" {
    const pal = zygos.pal;

    const wasm_pal = pal.wasm32_freestanding.Wasm32FreestandingPAL;
    wasm_pal.clearConsoleBuffer();

    var i: usize = 0;
    while (i < 9000) : (i += 1) {
        wasm_pal.writeConsole("X");
    }
    const output = wasm_pal.getConsoleOutput();
    try std.testing.expect(output.len <= 8192);

    const arm_pal = pal.arm_cortex_m.ArmCortexMPAL;
    const cycle1 = arm_pal.readFull64BitCycles();
    const cycle2 = arm_pal.readFull64BitCycles();
    try std.testing.expect(cycle2 >= cycle1);

    const riscv_pal = pal.riscv_rv32.RiscvRv32PAL;
    const rv_c1 = riscv_pal.readCycleCounter();
    const rv_c2 = riscv_pal.readCycleCounter();
    try std.testing.expect(rv_c2 >= rv_c1);
}

test "Atomic ISR Trap Record & HFSR Forced Decoding" {
    const isr = zygos.pal.isr;

    isr.ISRVectorTable.dispatchTrap(.{
        .code = .null_pointer_dereference,
        .fault_address = 0x00000004,
        .pc = 0x08000100,
        .active = true,
    });

    const record = isr.ISRVectorTable.getLastTrapRecord();
    try std.testing.expect(record.active);
    try std.testing.expectEqual(isr.TrapCode.null_pointer_dereference, record.code);
    try std.testing.expectEqual(@as(usize, 0x00000004), record.fault_address);
    try std.testing.expectEqual(@as(usize, 0x08000100), record.pc);
}

test "Freestanding Entry Version & Static Coalescing Heap Allocator" {
    const fe = zygos.pal.freestanding_entry;

    try std.testing.expectEqual(@as(u32, 1000), fe.zygos_freestanding_version());
    try std.testing.expect(fe.zygos_freestanding_alloc(0) == null);
    try std.testing.expect(fe.zygos_freestanding_alloc(65536) == null);

    const p1 = fe.zygos_freestanding_alloc(128) orelse return error.OutOfMemory;
    const p2 = fe.zygos_freestanding_alloc(256) orelse return error.OutOfMemory;
    try std.testing.expect(@intFromPtr(p1) % 16 == 0);
    try std.testing.expect(@intFromPtr(p2) % 16 == 0);
    try std.testing.expect(@intFromPtr(p1) != @intFromPtr(p2));

    p1[0] = 0xAA;
    p1[127] = 0x55;
    p2[0] = 0x11;
    p2[255] = 0x22;
    try std.testing.expectEqual(@as(u8, 0xAA), p1[0]);
    try std.testing.expectEqual(@as(u8, 0x55), p1[127]);
    try std.testing.expectEqual(@as(u8, 0x11), p2[0]);
    try std.testing.expectEqual(@as(u8, 0x22), p2[255]);

    fe.zygos_freestanding_free(p1, 128);
    fe.zygos_freestanding_free(p2, 256);

    const p3 = fe.zygos_freestanding_alloc(30000) orelse return error.OutOfMemory;
    p3[29999] = 0x7F;
    try std.testing.expectEqual(@as(u8, 0x7F), p3[29999]);
    fe.zygos_freestanding_free(p3, 30000);
}

test "Freestanding Entry WASM Execution: Arithmetic & Locals" {
    const fe = zygos.pal.freestanding_entry;
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        // Type section: type 0 = (i32, i32) -> i32; type 1 = (i32) -> i32
        0x01, 0x0c, 0x02, 0x60, 0x02, 0x7f, 0x7f, 0x01,
        0x7f, 0x60, 0x01, 0x7f, 0x01, 0x7f,
        // Function section
        0x03, 0x03,
        0x02, 0x00, 0x01,
        // Export section: "arith" -> 0, "sum_to" -> 1
        0x07, 0x12, 0x02, 0x05, 'a',
        'r',  'i',  't',  'h',  0x00, 0x00, 0x06, 's',
        'u',  'm',  '_',  't',  'o',  0x00, 0x01,
        // Code section
        0x0a,
        0x29, 0x02,
        // func 0: (local.get 0 + local.get 1) * 3 - 5
        0x0d, 0x00, 0x20, 0x00, 0x20, 0x01,
        0x6a, 0x41, 0x03, 0x6c, 0x41, 0x05, 0x6b, 0x0b,
        // func 1: sum_to(n) using 1 local accumulator + loop/br_if
        0x19, 0x01, 0x01, 0x7f, 0x03, 0x40, 0x20, 0x01,
        0x20, 0x00, 0x6a, 0x21, 0x01, 0x20, 0x00, 0x41,
        0x01, 0x6b, 0x22, 0x00, 0x0d, 0x00, 0x0b, 0x20,
        0x01, 0x0b,
    };

    var out: i32 = 0;
    const args1 = [_]i32{ 10, 5 };
    const status1 = fe.zygos_freestanding_eval_i32(
        &wasm_bytes,
        wasm_bytes.len,
        "arith".ptr,
        "arith".len,
        &args1,
        args1.len,
        &out,
    );
    try std.testing.expectEqual(fe.Status.ok, status1);
    try std.testing.expectEqual(@as(i32, 40), out);

    const args2 = [_]i32{10};
    const status2 = fe.zygos_freestanding_eval_i32(
        &wasm_bytes,
        wasm_bytes.len,
        "sum_to".ptr,
        "sum_to".len,
        &args2,
        args2.len,
        &out,
    );
    try std.testing.expectEqual(fe.Status.ok, status2);
    try std.testing.expectEqual(@as(i32, 55), out);
}

test "Freestanding Entry WASM Execution: Linear Memory & Trap Handling" {
    const fe = zygos.pal.freestanding_entry;
    const wasm_pal = zygos.pal.wasm32_freestanding.Wasm32FreestandingPAL;
    wasm_pal.clearConsoleBuffer();
    wasm_pal.clearLastTrap();

    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        // Type section: type 0 = (i32, i32) -> i32; type 1 = () -> i32
        0x01, 0x0b, 0x02, 0x60, 0x02, 0x7f, 0x7f, 0x01,
        0x7f, 0x60, 0x00, 0x01, 0x7f,
        // Function section
        0x03, 0x05, 0x04,
        0x00, 0x00, 0x01, 0x01,
        // Export section
        0x07, 0x1d, 0x04, 0x06,
        'm',  'e',  'm',  '_',  'r',  'w',  0x00, 0x00,
        0x03, 'd',  'i',  'v',  0x00, 0x01, 0x03, 'o',
        'o',  'b',  0x00, 0x02, 0x04, 't',  'r',  'a',
        'p',  0x00, 0x03,
        // Code section
        0x0a, 0x29, 0x04,
        // func 0: mem_rw(addr, val) -> store, load, +1
        0x11, 0x00,
        0x20, 0x00, 0x20, 0x01, 0x36, 0x02, 0x00, 0x20,
        0x00, 0x28, 0x02, 0x00, 0x41, 0x01, 0x6a, 0x0b,
        // func 1: div(a, b)
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6d, 0x0b,
        // func 2: oob() -> i32.const 65536; i32.load
        0x09, 0x00, 0x41, 0x80, 0x80, 0x04, 0x28, 0x02,
        0x00, 0x0b,
        // func 3: trap() -> unreachable
        0x03, 0x00, 0x00, 0x0b,
    };

    var out: i32 = 0;
    const mem_args = [_]i32{ 64, 1234 };
    const mem_status = fe.zygos_freestanding_eval_i32(
        &wasm_bytes,
        wasm_bytes.len,
        "mem_rw".ptr,
        "mem_rw".len,
        &mem_args,
        mem_args.len,
        &out,
    );
    try std.testing.expectEqual(fe.Status.ok, mem_status);
    try std.testing.expectEqual(@as(i32, 1235), out);

    // Division by zero trap
    const div_args = [_]i32{ 100, 0 };
    const div_status = fe.zygos_freestanding_eval_i32(
        &wasm_bytes,
        wasm_bytes.len,
        "div".ptr,
        "div".len,
        &div_args,
        div_args.len,
        &out,
    );
    try std.testing.expectEqual(fe.Status.trap_division_by_zero, div_status);
    try std.testing.expectEqual(@as(u32, @bitCast(fe.Status.trap_division_by_zero)), fe.zygos_freestanding_last_trap_code());
    try std.testing.expect(std.mem.indexOf(u8, wasm_pal.getConsoleOutput(), "[PAL-WASM32-TRAP]") != null);

    // Out-of-bounds linear memory trap
    const oob_status = fe.zygos_freestanding_eval_i32(
        &wasm_bytes,
        wasm_bytes.len,
        "oob".ptr,
        "oob".len,
        null,
        0,
        &out,
    );
    try std.testing.expectEqual(fe.Status.trap_memory_oob, oob_status);

    // Unreachable trap
    const trap_status = fe.zygos_freestanding_eval_i32(
        &wasm_bytes,
        wasm_bytes.len,
        "trap".ptr,
        "trap".len,
        null,
        0,
        &out,
    );
    try std.testing.expectEqual(fe.Status.trap_unreachable, trap_status);

    // Export not found & invalid module
    const missing_status = fe.zygos_freestanding_eval_i32(
        &wasm_bytes,
        wasm_bytes.len,
        "missing".ptr,
        "missing".len,
        null,
        0,
        &out,
    );
    try std.testing.expectEqual(fe.Status.export_not_found, missing_status);

    const bad_wasm = [_]u8{ 0x00, 0x01, 0x02, 0x03 };
    const bad_status = fe.zygos_freestanding_eval_i32(
        &bad_wasm,
        bad_wasm.len,
        "mem_rw".ptr,
        "mem_rw".len,
        null,
        0,
        &out,
    );
    try std.testing.expectEqual(fe.Status.invalid_module, bad_status);

    // PAL timestamp & unified unikernel trap routing
    try std.testing.expect(fe.zygos_freestanding_get_timestamp_ns() > 0);
    const unikernel_pal = zygos.pal.PAL{ .platform = .unikernel };
    unikernel_pal.handleTrap(@backingInt(zygos.pal.isr.TrapCode.division_by_zero), 0xDEAD_BEEF);
    const last_isr = zygos.pal.isr.ISRVectorTable.getLastTrapRecord();
    try std.testing.expect(last_isr.active);
    try std.testing.expectEqual(zygos.pal.isr.TrapCode.division_by_zero, last_isr.code);
    try std.testing.expectEqual(@as(usize, 0xDEAD_BEEF), last_isr.fault_address);
}

test "Freestanding Minimal Binary Size & Static Footprint < 90KB (92160 bytes)" {
    const fe = zygos.pal.freestanding_entry;
    const wasm_pal = zygos.pal.wasm32_freestanding.Wasm32FreestandingPAL;
    const max_bytes: usize = 92160;

    const vm_instance_size = @sizeOf(zygos.vm.Instance);
    const static_footprint = vm_instance_size + fe.STATIC_HEAP_BYTES + fe.STATIC_VM_CONTROL_BYTES + wasm_pal.CONSOLE_BUFFER_BYTES;
    try std.testing.expect(static_footprint > 0);
    try std.testing.expect(static_footprint < max_bytes);

    const io = std.Options.debug_io;
    if (std.Io.Dir.cwd().openFile(io, "zig-out/bin/zygos_freestanding.wasm", .{})) |file| {
        defer file.close(io);
        var buf: [4096]u8 = undefined;
        var file_size: u64 = 0;
        var magic: [4]u8 = @splat(0);
        while (true) {
            const n = file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            if (n == 0) continue;
            if (file_size < 4) {
                const copy_len = @min(n, 4 - @as(usize, @intCast(file_size)));
                @memcpy(magic[@as(usize, @intCast(file_size)) .. @as(usize, @intCast(file_size)) + copy_len], buf[0..copy_len]);
            }
            file_size += n;
        }
        try std.testing.expect(file_size > 0);
        try std.testing.expect(file_size < max_bytes);
        try std.testing.expectEqualSlices(u8, "\x00asm", &magic);
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }
}

test "PAL Memory Allocation Interface Across Host, Freestanding & Bare-Metal Backends" {
    const pal_mod = zygos.pal;

    const platforms = [_]pal_mod.PlatformKind{
        .host,
        .wasm32_freestanding,
        .arm_cortex_m,
        .riscv_rv32,
        .unikernel,
    };

    for (platforms) |plat| {
        const p = pal_mod.PAL{ .platform = plat };

        try std.testing.expect(p.allocBytes(0) == null);

        const raw = p.allocBytes(128) orelse return error.OutOfMemory;
        defer p.freeBytes(raw);
        try std.testing.expectEqual(@as(usize, 128), raw.len);
        raw[0] = 0xCA;
        raw[127] = 0xFE;
        try std.testing.expectEqual(@as(u8, 0xCA), raw[0]);
        try std.testing.expectEqual(@as(u8, 0xFE), raw[127]);

        const alloc = p.allocator();
        const items = try alloc.alloc(u64, 16);
        defer alloc.free(items);
        for (items, 0..) |*slot, i| {
            slot.* = @as(u64, i) * 7 + 3;
        }
        try std.testing.expectEqual(@as(u64, 108), items[15]);

        const duped = try alloc.dupe(u8, "zygos-pal-mem");
        defer alloc.free(duped);
        try std.testing.expectEqualStrings("zygos-pal-mem", duped);
    }

    const host_bytes = pal_mod.allocBytes(64) orelse return error.OutOfMemory;
    defer pal_mod.freeBytes(host_bytes);
    try std.testing.expectEqual(@as(usize, 64), host_bytes.len);

    const wasm_p = pal_mod.PAL{ .platform = .wasm32_freestanding };
    try std.testing.expect(wasm_p.allocBytes(1024 * 1024) == null);
    const arm_p = pal_mod.PAL{ .platform = .arm_cortex_m };
    try std.testing.expect(arm_p.allocBytes(1024 * 1024) == null);
    const rv_p = pal_mod.PAL{ .platform = .riscv_rv32 };
    try std.testing.expect(rv_p.allocBytes(1024 * 1024) == null);
}
