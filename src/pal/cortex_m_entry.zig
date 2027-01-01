//! cortex_m_entry.zig - Bare-Metal Ring-0 Verification Firmware for ARM Cortex-M3 (mps2-an385)

const pal = @import("arm_cortex_m.zig").ArmCortexMPAL;
const decoder = @import("wasm_ring0_decoder.zig");
const vm_mod = @import("wasm_ring0_vm.zig");

const WasmModule = decoder.WasmModule;
const WasmValue = decoder.WasmValue;
const WasmVm = vm_mod.WasmVm;

extern var __data_start: u8;
extern var __data_end: u8;
extern const __data_load: u8;
extern var __bss_start: u8;
extern var __bss_end: u8;

const VectorTable = extern struct {
    initial_sp: u32,
    reset: *const fn () callconv(.c) noreturn,
};

export const vector_table linksection(".vectors") = VectorTable{
    .initial_sp = 0x20400000,
    .reset = &_start,
};

var vm_instance: WasmVm = .{};

fn initRamSections() void {
    const data_start: [*]u8 = @ptrCast(&__data_start);
    const data_end: [*]u8 = @ptrCast(&__data_end);
    const data_load: [*]const u8 = @ptrCast(&__data_load);
    const data_len = @intFromPtr(data_end) - @intFromPtr(data_start);
    for (0..data_len) |i| {
        data_start[i] = data_load[i];
    }

    const bss_start: [*]u8 = @ptrCast(&__bss_start);
    const bss_end: [*]u8 = @ptrCast(&__bss_end);
    const bss_len = @intFromPtr(bss_end) - @intFromPtr(bss_start);
    for (0..bss_len) |i| {
        bss_start[i] = 0;
    }
}

fn semihostingExit(code: u32) noreturn {
    var block = [2]u32{ 0x20026, code }; // ADP_Stopped_ApplicationExit
    asm volatile (
        \\mov r0, #0x20
        \\mov r1, %[blk]
        \\bkpt #0xAB
        :
        : [blk] "r" (&block),
        : .{ .r0 = true, .r1 = true, .memory = true });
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

// Module 1: i32 arithmetic (add, mul, div_s)
// f0 "arith"(a, b): ((a + b) * 2) / 2 -> tests add, mul, div_s
// f1 "div0"(a, b): a / b -> tests DivisionByZero trap when b == 0
const MOD_ARITH = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    // Type section: 1 type (i32, i32) -> i32
    0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01,
    0x7f,
    // Function section: f0=0, f1=0
    0x03, 0x03, 0x02, 0x00, 0x00,
    // Export section: "arith" -> 0, "div0" -> 1
    0x07, 0x10,
    0x02, 0x05, 'a',  'r',  'i',  't',  'h',  0x00,
    0x00, 0x04, 'd',  'i',  'v',  '0',  0x00, 0x01,
    // Code section:
    // body0 (12 bytes): 00 20 00 20 01 6a 41 02 6c 41 02 6d 0b (13 bytes = 0x0d)
    // body1 (7 bytes):  00 20 00 20 01 6d 0b (7 bytes = 0x07)
    // total: 1 + (1+13) + (1+7) = 23 = 0x17
    0x0a, 0x17, 0x02, 0x0d, 0x00, 0x20, 0x00, 0x20,
    0x01, 0x6a, 0x41, 0x02, 0x6c, 0x41, 0x02, 0x6d,
    0x0b, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6d,
    0x0b,
};

// Module 2: control flow (loop + br_if + if/else)
// f0 "sum_to"(n): returns 1 + 2 + ... + n (for n=10 -> 55)
const MOD_CONTROL = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    // Type section: (i32) -> i32
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f,
    // Function section: f0=0
    0x03, 0x02, 0x01, 0x00,
    // Export section: "sum_to" -> 0
    0x07, 0x0a, 0x01, 0x06,
    's',  'u',  'm',  '_',  't',  'o',  0x00, 0x00,
    // Code section:
    // locals: 1 decl of 2 i32 (local1=sum, local2=i)
    //   01 02 7f
    //   03 40               -- loop
    //     20 02 41 01 6a 22 02 -- i = i + 1 (tee)
    //     20 01 6a 21 01       -- sum = sum + i
    //     20 02 20 00 48 0d 00 -- br_if 0 (i < n)
    //   0b                  -- end loop
    //   20 01 0b            -- return sum
    // body len = 3 + 2 + 7 + 5 + 7 + 1 + 3 = 28 = 0x1c
    0x0a, 0x1e, 0x01, 0x1c, 0x01, 0x02, 0x7f, 0x03,
    0x40, 0x20, 0x02, 0x41, 0x01, 0x6a, 0x22, 0x02,
    0x20, 0x01, 0x6a, 0x21, 0x01, 0x20, 0x02, 0x20,
    0x00, 0x48, 0x0d, 0x00, 0x0b, 0x20, 0x01, 0x0b,
};

// Module 3: linear memory load/store + OOB trap + unreachable trap
// f0 "mem_rw"(addr, val): i32.store(addr, val); return i32.load(addr)
// f1 "mem_b0"(addr, val): i32.store(addr, val); return i32.load8_u(addr)
// f2 "trap_unreach"(): unreachable
const MOD_MEMORY = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    // Type section: t0=(i32,i32)->i32; t1=()->i32
    0x01, 0x0c, 0x02, 0x60, 0x02, 0x7f, 0x7f, 0x01,
    0x7f, 0x60, 0x00, 0x01, 0x7f,
    // Function section: f0=0, f1=0, f2=1
    0x03, 0x04, 0x03,
    0x00, 0x00, 0x01,
    // Memory section: 1 memory, min=1
    0x05, 0x03, 0x01, 0x00, 0x01,
    // Export section: "mem_rw"(6)->0, "mem_b0"(6)->1, "trap_u"(6)->2
    0x07, 0x1c, 0x03, 0x06, 'm',  'e',  'm',  '_',
    'r',  'w',  0x00, 0x00, 0x06, 'm',  'e',  'm',
    '_',  'b',  '0',  0x00, 0x01, 0x06, 't',  'r',
    'a',  'p',  '_',  'u',  0x00, 0x02,
    // Code section:
    // body0 (14 = 0x0e): 00 20 00 20 01 36 02 00 20 00 28 02 00 0b
    // body1 (14 = 0x0e): 00 20 00 20 01 36 02 00 20 00 2d 00 00 0b
    // body2 (3  = 0x03): 00 00 0b
    // total: 1 + (1+14) + (1+14) + (1+3) = 35 = 0x23
    0x0a, 0x23,
    0x03, 0x0e, 0x00, 0x20, 0x00, 0x20, 0x01, 0x36,
    0x02, 0x00, 0x20, 0x00, 0x28, 0x02, 0x00, 0x0b,
    0x0e, 0x00, 0x20, 0x00, 0x20, 0x01, 0x36, 0x02,
    0x00, 0x20, 0x00, 0x2d, 0x00, 0x00, 0x0b, 0x03,
    0x00, 0x00, 0x0b,
};

pub export fn _start() callconv(.c) noreturn {
    initRamSections();
    pal.configureCmsdkUart(pal.CMSDK_UART0_BASE, 16);
    pal.initCycleCounter();
    pal.writeConsole("[ZYGOS-CORTEX-M] Booted on mps2-an385 (CMSDK UART0).\n");

    // 1. PAL cycle counter + allocator check
    const c1 = pal.readFull64BitCycles();
    const blk = pal.allocBytes(128) orelse {
        pal.writeConsole("[ZYGOS-CORTEX-M] FAIL: pal.allocBytes\n");
        semihostingExit(1);
    };
    blk[0] = 0xA5;
    blk[127] = 0x5A;
    if (blk[0] != 0xA5 or blk[127] != 0x5A) {
        pal.writeConsole("[ZYGOS-CORTEX-M] FAIL: pal.alloc_rw\n");
        semihostingExit(2);
    }
    pal.freeBytes(blk);
    const c2 = pal.readFull64BitCycles();
    if (c2 < c1) {
        pal.writeConsole("[ZYGOS-CORTEX-M] FAIL: pal.cycles_monotonic\n");
        semihostingExit(3);
    }
    pal.writeConsole("[ZYGOS-CORTEX-M] PAL console, cycles, and allocator OK.\n");

    // 2. Ring-0 Wasm arithmetic
    const arith_res = evalExport(&MOD_ARITH, "arith", &.{ .{ .i32 = 20 }, .{ .i32 = 22 } }) catch {
        pal.writeConsole("[ZYGOS-CORTEX-M] FAIL: wasm_arith\n");
        semihostingExit(4);
    };
    if (arith_res != 42) {
        pal.writeConsole("[ZYGOS-CORTEX-M] FAIL: wasm_arith_value\n");
        semihostingExit(5);
    }
    pal.writeConsole("[ZYGOS-CORTEX-M] Ring-0 Wasm arithmetic OK (42).\n");

    // 3. Ring-0 Wasm control flow (loop 1..10 = 55)
    const ctrl_res = evalExport(&MOD_CONTROL, "sum_to", &.{.{ .i32 = 10 }}) catch {
        pal.writeConsole("[ZYGOS-CORTEX-M] FAIL: wasm_control\n");
        semihostingExit(6);
    };
    if (ctrl_res != 55) {
        pal.writeConsole("[ZYGOS-CORTEX-M] FAIL: wasm_control_value\n");
        semihostingExit(7);
    }
    pal.writeConsole("[ZYGOS-CORTEX-M] Ring-0 Wasm control flow OK (55).\n");

    // 4. Ring-0 Wasm linear memory load/store (64 KiB page top slot + LE byte0)
    const mem_res = evalExport(&MOD_MEMORY, "mem_rw", &.{ .{ .i32 = 65532 }, .{ .i32 = 0x01020304 } }) catch {
        pal.writeConsole("[ZYGOS-CORTEX-M] FAIL: wasm_mem_rw\n");
        semihostingExit(8);
    };
    const b0_res = evalExport(&MOD_MEMORY, "mem_b0", &.{ .{ .i32 = 0 }, .{ .i32 = 0x01020304 } }) catch {
        pal.writeConsole("[ZYGOS-CORTEX-M] FAIL: wasm_mem_b0\n");
        semihostingExit(9);
    };
    if (mem_res != 0x01020304 or b0_res != 0x04) {
        pal.writeConsole("[ZYGOS-CORTEX-M] FAIL: wasm_mem_value\n");
        semihostingExit(10);
    }
    pal.writeConsole("[ZYGOS-CORTEX-M] Ring-0 Wasm linear memory 64KiB OK.\n");

    // 5. Ring-0 Wasm expected traps (DivisionByZero, MemoryOutOfBounds, Trap/unreachable)
    if (evalExport(&MOD_ARITH, "div0", &.{ .{ .i32 = 10 }, .{ .i32 = 0 } })) |_| {
        pal.writeConsole("[ZYGOS-CORTEX-M] FAIL: expected DivisionByZero\n");
        semihostingExit(11);
    } else |err| {
        if (err != error.DivisionByZero) {
            pal.writeConsole("[ZYGOS-CORTEX-M] FAIL: wrong div0 error\n");
            semihostingExit(12);
        }
    }

    if (evalExport(&MOD_MEMORY, "mem_rw", &.{ .{ .i32 = 65536 }, .{ .i32 = 1 } })) |_| {
        pal.writeConsole("[ZYGOS-CORTEX-M] FAIL: expected MemoryOutOfBounds\n");
        semihostingExit(13);
    } else |err| {
        if (err != error.MemoryOutOfBounds) {
            pal.writeConsole("[ZYGOS-CORTEX-M] FAIL: wrong oob error\n");
            semihostingExit(14);
        }
    }

    if (evalExport(&MOD_MEMORY, "trap_u", &.{})) |_| {
        pal.writeConsole("[ZYGOS-CORTEX-M] FAIL: expected Trap\n");
        semihostingExit(15);
    } else |err| {
        if (err != error.Trap) {
            pal.writeConsole("[ZYGOS-CORTEX-M] FAIL: wrong unreachable error\n");
            semihostingExit(16);
        }
    }
    pal.writeConsole("[ZYGOS-CORTEX-M] Ring-0 Wasm traps (div0, oob, unreachable) OK.\n");

    pal.writeConsole("[ZYGOS-CORTEX-M] Verification battery passed.\n");
    semihostingExit(0);
}
