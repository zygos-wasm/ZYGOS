//! riscv32_entry.zig - Bare-Metal Ring-0 Verification Firmware for RISC-V 32 (QEMU virt)

const pal = @import("riscv_rv32.zig").RiscvRv32PAL;
const decoder = @import("wasm_ring0_decoder.zig");
const vm_mod = @import("wasm_ring0_vm.zig");

const WasmModule = decoder.WasmModule;
const WasmValue = decoder.WasmValue;
const WasmVm = vm_mod.WasmVm;

extern var __bss_start: u8;
extern var __bss_end: u8;

// QEMU virt SiFive Test Finisher MMIO address.
const SIFIVE_TEST_FINISHER: *volatile u32 = @ptrFromInt(0x00100000);
const FINISHER_PASS: u32 = 0x5555;
const FINISHER_FAIL: u32 = 0x3333;

var vm_instance: WasmVm = .{};

pub export fn _start() linksection(".text.boot") callconv(.naked) noreturn {
    asm volatile (
        \\la sp, _stack_top
        \\j kernelMain
    );
}

fn zeroBss() void {
    const bss_start: [*]u8 = @ptrCast(&__bss_start);
    const bss_end: [*]u8 = @ptrCast(&__bss_end);
    const bss_len = @intFromPtr(bss_end) - @intFromPtr(bss_start);
    for (0..bss_len) |i| {
        bss_start[i] = 0;
    }
}

fn qemuExit(code: u16) noreturn {
    if (code == 0) {
        SIFIVE_TEST_FINISHER.* = FINISHER_PASS;
    } else {
        SIFIVE_TEST_FINISHER.* = (@as(u32, code) << 16) | FINISHER_FAIL;
    }
    while (true) {
        asm volatile ("wfi" ::: .{ .memory = true });
    }
}

fn evalExport(wasm_bytes: []const u8, name: []const u8, args: []const WasmValue) !i32 {
    const mod = try WasmModule.init(wasm_bytes);
    const func_idx = try mod.findExport(name);
    const code = try mod.getFunctionCode(func_idx);
    vm_instance.sp = 0;
    vm_instance.locals_count = 0;
    vm_instance.block_depth = 0;
    vm_instance.call_depth = 0;
    vm_instance.module = &mod;
    defer vm_instance.module = null;
    @memset(&vm_instance.memory, 0);
    const res = try vm_instance.executeFunction(code, args);
    return try res.asI32();
}

// Module 1: i32 arithmetic (add, mul, div_s) + div0 trap
const MOD_ARITH = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01,
    0x7f, 0x03, 0x03, 0x02, 0x00, 0x00, 0x07, 0x10,
    0x02, 0x05, 'a',  'r',  'i',  't',  'h',  0x00,
    0x00, 0x04, 'd',  'i',  'v',  '0',  0x00, 0x01,
    0x0a, 0x17, 0x02, 0x0d, 0x00, 0x20, 0x00, 0x20,
    0x01, 0x6a, 0x41, 0x02, 0x6c, 0x41, 0x02, 0x6d,
    0x0b, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6d,
    0x0b,
};

// Module 2: control flow (loop + br_if summing 1..n -> 55 for n=10)
const MOD_CONTROL = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f,
    0x03, 0x02, 0x01, 0x00, 0x07, 0x0a, 0x01, 0x06,
    's',  'u',  'm',  '_',  't',  'o',  0x00, 0x00,
    0x0a, 0x1e, 0x01, 0x1c, 0x01, 0x02, 0x7f, 0x03,
    0x40, 0x20, 0x02, 0x41, 0x01, 0x6a, 0x22, 0x02,
    0x20, 0x01, 0x6a, 0x21, 0x01, 0x20, 0x02, 0x20,
    0x00, 0x48, 0x0d, 0x00, 0x0b, 0x20, 0x01, 0x0b,
};

// Module 3: linear memory 64 KiB load/store + OOB trap + unreachable trap
const MOD_MEMORY = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x0c, 0x02, 0x60, 0x02, 0x7f, 0x7f, 0x01,
    0x7f, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x04, 0x03,
    0x00, 0x00, 0x01, 0x05, 0x03, 0x01, 0x00, 0x01,
    0x07, 0x1c, 0x03, 0x06, 'm',  'e',  'm',  '_',
    'r',  'w',  0x00, 0x00, 0x06, 'm',  'e',  'm',
    '_',  'b',  '0',  0x00, 0x01, 0x06, 't',  'r',
    'a',  'p',  '_',  'u',  0x00, 0x02, 0x0a, 0x23,
    0x03, 0x0e, 0x00, 0x20, 0x00, 0x20, 0x01, 0x36,
    0x02, 0x00, 0x20, 0x00, 0x28, 0x02, 0x00, 0x0b,
    0x0e, 0x00, 0x20, 0x00, 0x20, 0x01, 0x36, 0x02,
    0x00, 0x20, 0x00, 0x2d, 0x00, 0x00, 0x0b, 0x03,
    0x00, 0x00, 0x0b,
};

export fn kernelMain() callconv(.c) noreturn {
    zeroBss();
    pal.configureUart(true, 0x10000000, 0x10000005);
    pal.writeConsole("[ZYGOS-RISCV32] Booted on QEMU virt (16550 UART0).\n");

    // 1. PAL cycle counter + allocator check
    const c1 = pal.readCycleCounter();
    const blk = pal.allocBytes(128) orelse {
        pal.writeConsole("[ZYGOS-RISCV32] FAIL: pal.allocBytes\n");
        qemuExit(1);
    };
    blk[0] = 0xA5;
    blk[127] = 0x5A;
    if (blk[0] != 0xA5 or blk[127] != 0x5A) {
        pal.writeConsole("[ZYGOS-RISCV32] FAIL: pal.alloc_rw\n");
        qemuExit(2);
    }
    pal.freeBytes(blk);
    const c2 = pal.readCycleCounter();
    if (c2 < c1) {
        pal.writeConsole("[ZYGOS-RISCV32] FAIL: pal.rdcycle_monotonic\n");
        qemuExit(3);
    }
    pal.writeConsole("[ZYGOS-RISCV32] PAL console, rdcycle, and allocator OK.\n");

    // 2. Ring-0 Wasm arithmetic
    const arith_res = evalExport(&MOD_ARITH, "arith", &.{ .{ .i32 = 20 }, .{ .i32 = 22 } }) catch {
        pal.writeConsole("[ZYGOS-RISCV32] FAIL: wasm_arith\n");
        qemuExit(4);
    };
    if (arith_res != 42) {
        pal.writeConsole("[ZYGOS-RISCV32] FAIL: wasm_arith_value\n");
        qemuExit(5);
    }
    pal.writeConsole("[ZYGOS-RISCV32] Ring-0 Wasm arithmetic OK (42).\n");

    // 3. Ring-0 Wasm control flow
    const ctrl_res = evalExport(&MOD_CONTROL, "sum_to", &.{.{ .i32 = 10 }}) catch {
        pal.writeConsole("[ZYGOS-RISCV32] FAIL: wasm_control\n");
        qemuExit(6);
    };
    if (ctrl_res != 55) {
        pal.writeConsole("[ZYGOS-RISCV32] FAIL: wasm_control_value\n");
        qemuExit(7);
    }
    pal.writeConsole("[ZYGOS-RISCV32] Ring-0 Wasm control flow OK (55).\n");

    // 4. Ring-0 Wasm linear memory 64 KiB
    const mem_res = evalExport(&MOD_MEMORY, "mem_rw", &.{ .{ .i32 = 65532 }, .{ .i32 = 0x01020304 } }) catch {
        pal.writeConsole("[ZYGOS-RISCV32] FAIL: wasm_mem_rw\n");
        qemuExit(8);
    };
    const b0_res = evalExport(&MOD_MEMORY, "mem_b0", &.{ .{ .i32 = 0 }, .{ .i32 = 0x01020304 } }) catch {
        pal.writeConsole("[ZYGOS-RISCV32] FAIL: wasm_mem_b0\n");
        qemuExit(9);
    };
    if (mem_res != 0x01020304 or b0_res != 0x04) {
        pal.writeConsole("[ZYGOS-RISCV32] FAIL: wasm_mem_value\n");
        qemuExit(10);
    }
    pal.writeConsole("[ZYGOS-RISCV32] Ring-0 Wasm linear memory 64KiB OK.\n");

    // 5. Ring-0 Wasm traps
    if (evalExport(&MOD_ARITH, "div0", &.{ .{ .i32 = 10 }, .{ .i32 = 0 } })) |_| {
        pal.writeConsole("[ZYGOS-RISCV32] FAIL: expected DivisionByZero\n");
        qemuExit(11);
    } else |err| {
        if (err != error.DivisionByZero) {
            pal.writeConsole("[ZYGOS-RISCV32] FAIL: wrong div0 error\n");
            qemuExit(12);
        }
    }

    if (evalExport(&MOD_MEMORY, "mem_rw", &.{ .{ .i32 = 65536 }, .{ .i32 = 1 } })) |_| {
        pal.writeConsole("[ZYGOS-RISCV32] FAIL: expected MemoryOutOfBounds\n");
        qemuExit(13);
    } else |err| {
        if (err != error.MemoryOutOfBounds) {
            pal.writeConsole("[ZYGOS-RISCV32] FAIL: wrong oob error\n");
            qemuExit(14);
        }
    }

    if (evalExport(&MOD_MEMORY, "trap_u", &.{})) |_| {
        pal.writeConsole("[ZYGOS-RISCV32] FAIL: expected Trap\n");
        qemuExit(15);
    } else |err| {
        if (err != error.Trap) {
            pal.writeConsole("[ZYGOS-RISCV32] FAIL: wrong unreachable error\n");
            qemuExit(16);
        }
    }
    pal.writeConsole("[ZYGOS-RISCV32] Ring-0 Wasm traps (div0, oob, unreachable) OK.\n");

    pal.writeConsole("[ZYGOS-RISCV32] Verification battery passed.\n");
    qemuExit(0);
}
