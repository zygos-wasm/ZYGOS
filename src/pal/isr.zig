// Platform Abstraction Layer - Hardware Exception Vector & ISR Handlers
const std = @import("std");
const builtin = @import("builtin");

pub const TrapCode = enum(u32) {
    none = 0,
    out_of_bounds = 1,
    null_pointer_dereference = 2,
    unaligned_access = 3,
    illegal_instruction = 4,
    stack_overflow = 5,
    division_by_zero = 6,
    integer_overflow = 7,
    hardware_fault = 8,
};

pub const HardwareTrapRecord = struct {
    code: TrapCode,
    fault_address: usize,
    pc: usize,
    active: bool = false,
};

pub var global_trap_code: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);
pub var global_fault_address: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);
pub var global_pc: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);

pub const ISRVectorTable = struct {
    pub const TrapHandlerFn = *const fn (record: HardwareTrapRecord) void;
    var custom_handler_ptr = std.atomic.Value(usize).init(0);

    pub fn registerHandler(handler: TrapHandlerFn) void {
        custom_handler_ptr.store(@intFromPtr(handler), .release);
    }

    pub fn dispatchTrap(record: HardwareTrapRecord) void {
        global_trap_code.store(@backingInt(record.code), .release);
        global_fault_address.store(record.fault_address, .release);
        global_pc.store(record.pc, .release);

        const raw_ptr = custom_handler_ptr.load(.acquire);
        if (raw_ptr != 0) {
            const handler: TrapHandlerFn = @ptrFromInt(raw_ptr);
            handler(record);
        }
    }

    pub fn getLastTrapRecord() HardwareTrapRecord {
        const code_raw = global_trap_code.load(.acquire);
        const max_code = @backingInt(TrapCode.hardware_fault);
        const code: TrapCode = if (code_raw <= max_code) @fromBackingInt(@intCast(code_raw)) else .hardware_fault;
        return .{
            .code = code,
            .fault_address = global_fault_address.load(.acquire),
            .pc = global_pc.load(.acquire),
            .active = code_raw != 0,
        };
    }
};

// ARM Cortex-M Hardware Fault Status Registers
pub const ARM_CFSR: *volatile u32 = @ptrFromInt(0xE000ED28);
pub const ARM_HFSR: *volatile u32 = @ptrFromInt(0xE000ED2C);
pub const ARM_MMFAR: *volatile u32 = @ptrFromInt(0xE000ED34);
pub const ARM_BFAR: *volatile u32 = @ptrFromInt(0xE000ED38);

pub export fn HardFault_Handler() callconv(.c) void {
    if (comptime !builtin.cpu.arch.isArm() and !builtin.cpu.arch.isThumb()) return;
    const hfsr = ARM_HFSR.*;
    const cfsr = ARM_CFSR.*;
    var code: TrapCode = .hardware_fault;
    var fault_addr: usize = 0;

    if ((hfsr & (1 << 30)) != 0) { // FORCED HardFault
        if ((cfsr & 0x80) != 0) { // MMARVALID
            code = .out_of_bounds;
            fault_addr = ARM_MMFAR.*;
        } else if ((cfsr & 0x8000) != 0) { // BFARVALID
            code = .out_of_bounds;
            fault_addr = ARM_BFAR.*;
        } else if ((cfsr & (1 << 24)) != 0) { // UNDEFINSTR
            code = .illegal_instruction;
        } else if ((cfsr & (1 << 25)) != 0) { // INVSTATE
            code = .illegal_instruction;
        } else if ((cfsr & (1 << 27)) != 0) { // UNALIGNED
            code = .unaligned_access;
        } else if ((cfsr & (1 << 28)) != 0) { // DIVBYZERO
            code = .division_by_zero;
        }
    }

    ISRVectorTable.dispatchTrap(.{
        .code = code,
        .fault_address = fault_addr,
        .pc = 0,
        .active = true,
    });
    ARM_CFSR.* = cfsr; // W1C
    ARM_HFSR.* = hfsr; // W1C
}

pub export fn MemManage_Handler() callconv(.c) void {
    if (comptime !builtin.cpu.arch.isArm() and !builtin.cpu.arch.isThumb()) return;
    const cfsr = ARM_CFSR.*;
    const fault_addr: usize = if ((cfsr & 0x80) != 0) ARM_MMFAR.* else 0;
    ISRVectorTable.dispatchTrap(.{
        .code = if (fault_addr < 0x1000) .null_pointer_dereference else .out_of_bounds,
        .fault_address = fault_addr,
        .pc = 0,
        .active = true,
    });
    ARM_CFSR.* = cfsr & 0xFF; // W1C MemManage bits
}

pub export fn BusFault_Handler() callconv(.c) void {
    if (comptime !builtin.cpu.arch.isArm() and !builtin.cpu.arch.isThumb()) return;
    const cfsr = ARM_CFSR.*;
    const fault_addr: usize = if ((cfsr & 0x8000) != 0) ARM_BFAR.* else 0;
    ISRVectorTable.dispatchTrap(.{
        .code = .out_of_bounds,
        .fault_address = fault_addr,
        .pc = 0,
        .active = true,
    });
    ARM_CFSR.* = cfsr & 0xFF00; // W1C BusFault bits
}

pub export fn UsageFault_Handler() callconv(.c) void {
    if (comptime !builtin.cpu.arch.isArm() and !builtin.cpu.arch.isThumb()) return;
    const cfsr = ARM_CFSR.*;
    const code: TrapCode = if ((cfsr & (1 << 28)) != 0)
        .division_by_zero
    else if ((cfsr & (1 << 27)) != 0)
        .unaligned_access
    else
        .illegal_instruction;

    ISRVectorTable.dispatchTrap(.{
        .code = code,
        .fault_address = 0,
        .pc = 0,
        .active = true,
    });
    ARM_CFSR.* = cfsr & 0xFFFF_0000; // W1C UsageFault bits
}

// RISC-V Bare-Metal Trap Handler
pub export fn riscv_trap_vector_handler(mcause: usize, mtval: usize, mepc: usize) callconv(.c) void {
    const code: TrapCode = switch (mcause) {
        2 => .illegal_instruction,
        4, 6 => .unaligned_access,
        5, 7 => if (mtval < 0x1000) .null_pointer_dereference else .out_of_bounds,
        1 => .out_of_bounds, // Instruction access fault
        else => .hardware_fault,
    };

    ISRVectorTable.dispatchTrap(.{
        .code = code,
        .fault_address = mtval,
        .pc = mepc,
        .active = true,
    });
}

pub export fn riscv_trap_entry() callconv(.naked) void {
    if (comptime builtin.cpu.arch == .riscv32 or builtin.cpu.arch == .riscv64) {
        asm volatile (
            \\csrr a0, mcause
            \\csrr a1, mtval
            \\csrr a2, mepc
            \\call riscv_trap_vector_handler
            \\csrr t0, mepc
            \\addi t0, t0, 4
            \\csrw mepc, t0
            \\mret
        );
    } else {
        asm volatile ("ret");
    }
}
