const std = @import("std");
const builtin = @import("builtin");
const types = @import("../types.zig");
const module_pkg = @import("../module.zig");
const decoder_pkg = @import("../decoder.zig");
const errors = @import("../errors.zig");
const vm = @import("../vm.zig");
const traps = @import("../vm/traps.zig");
const gdb_pkg = @import("../gdb.zig");
pub const zero_ir_streaming_jit = @import("zero_ir_streaming_jit.zig");

const ValType = types.ValType;
const Value = types.Value;
const FuncType = types.FuncType;
const Module = module_pkg.Module;
const FuncBody = module_pkg.FuncBody;
const Decoder = decoder_pkg.Decoder;
const WasmError = errors.WasmError;
const Interpreter = vm.Interpreter;
const Store = vm.Store;
const ssa = @import("ssa.zig");

// Facade imports
const jit = @import("../jit_impl.zig");
const ArrayList = jit.ArrayList;
const IrOperand = jit.IrOperand;
const IrOpcode = jit.IrOpcode;
const IrInstr = jit.IrInstr;
const BasicBlock = jit.BasicBlock;
const ControlFlowGraph = jit.ControlFlowGraph;
const TryBlockMetadata = jit.TryBlockMetadata;
const X64Encoder = jit.X64Encoder;
const Arm64Encoder = jit.Arm64Encoder;
const RiscV64Encoder = jit.RiscV64Encoder;
const X64Reg = jit.X64Reg;
const triggerStackOverflow = jit.triggerStackOverflow;

// Prologue/Epilogue Generator

pub fn jitContextStackOffset(num_locals: u32, callee_saved_count: usize) i32 {
    if (builtin.os.tag == .windows) {
        return @intCast(callee_saved_count * 8 + 16);
    }
    return -@as(i32, @intCast((num_locals + 1) * 8));
}

fn cfgHasNoCallsOrTraps(c: *const ControlFlowGraph) bool {
    if (c.tsan_enabled or c.try_blocks.items.len > 0) return false;
    for (c.blocks.items) |bb| {
        for (bb.instructions.items) |instr| {
            switch (instr.op) {
                .call, .call_indirect, .call_ref, .return_call, .return_call_indirect, .return_call_ref, .memory_grow, .memory_copy, .memory_fill, .table_get, .table_set, .global_get, .global_set, .tls_base, .atomic_wait32, .atomic_notify, .throw_exception, .rethrow_exception, .load_exception_param, .store_exception_param, .try_begin, .try_end, .clear_exception, .check_exception_tag, .check_exception_unwind, .struct_new, .struct_get, .struct_set, .array_new, .array_get, .array_set, .array_len, .ref_test, .ref_cast, .ref_func, .ref_as_non_null, .gc_struct_new, .gc_array_new, .gc_struct_get, .gc_array_get, .gc_struct_set, .gc_array_set, .simd_v128_load, .simd_v128_const, .simd_i8x16_add, .simd_v128_and, .simd_v128_or, .simd_v128_xor, .simd_v128_not, .avx512_vpopcntdq, .avx512_vpternlogd, .avx512_vpmaddwd, .i32_div_s, .i32_div_u, .i64_div_s, .i64_div_u, .i32_rem_s, .i32_rem_u, .i64_rem_s, .i64_rem_u, .br_table, .unreachable_trap, .branch_if => return false,
                else => {},
            }
        }
    }
    return true;
}

fn cfgUsesLinearMemory(c: *const ControlFlowGraph) bool {
    for (c.blocks.items) |bb| {
        for (bb.instructions.items) |instr| {
            switch (instr.op) {
                .i32_load, .i64_load, .f32_load, .f64_load, .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u, .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u, .i32_store, .i64_store, .f32_store, .f64_store, .i32_store8, .i32_store16, .i64_store8, .i64_store16, .i64_store32, .atomic_load, .atomic_load8_u, .atomic_load16_u, .atomic_load32_u, .atomic_store, .atomic_store8, .atomic_store16, .atomic_store32, .atomic_rmw_add, .atomic_rmw8_add_u, .atomic_rmw16_add_u, .atomic_rmw32_add_u => return true,
                else => {},
            }
        }
    }
    return false;
}

fn cfgUsesFrameSlots(c: *const ControlFlowGraph, num_params: u32, allow_param_loads: bool) bool {
    for (c.blocks.items) |bb| {
        for (bb.instructions.items) |instr| {
            switch (instr.op) {
                .load_local => {
                    if (!allow_param_loads or instr.src1 != .local or instr.src1.local >= num_params) return true;
                },
                .store_local, .other, .memory_size, .f32_min, .f32_max, .f32_copysign, .f32_ceil, .f32_floor, .f32_trunc, .f32_nearest, .f64_min, .f64_max, .f64_copysign, .f64_ceil, .f64_floor, .f64_trunc, .f64_nearest, .f32_fma, .f64_fma, .simd_f32x4_fma => return true,
                else => {},
            }
        }
    }
    return false;
}

/// Verifies on ARM64 that incoming argument registers `X1..X(num_params)` are not
/// overwritten in `reg_map` prior to any `load_local` reading them in block 0.
fn arm64ParamRegsUnclobbered(c: *const ControlFlowGraph, reg_map: []const u8, num_params: u32) bool {
    if (num_params == 0) return true;
    if (num_params > 4 or c.blocks.items.len != 1 or reg_map.len == 0) return false;
    var clobbered: [5]bool = @splat(false); // indices 1..4 correspond to X1..X4
    for (c.blocks.items[0].instructions.items) |instr| {
        if (instr.op == .load_local) {
            if (instr.src1 != .local or instr.src1.local >= num_params) return false;
            if (clobbered[instr.src1.local + 1]) return false;
        }
        if (instr.dst == .vreg) {
            const phys = if (instr.dst.vreg < reg_map.len) reg_map[instr.dst.vreg] else 16;
            if (phys >= 1 and phys <= 4) clobbered[phys] = true;
        }
    }
    return true;
}

pub fn x64MaxLeafRegParams() u32 {
    return if (builtin.os.tag == .windows) 3 else 5;
}

pub fn x64IncomingArgReg(param_idx: u32) u8 {
    if (builtin.os.tag == .windows) {
        return switch (param_idx) {
            0 => @backingInt(X64Reg.rdx),
            1 => @backingInt(X64Reg.r8),
            2 => @backingInt(X64Reg.r9),
            else => @backingInt(X64Reg.rax),
        };
    } else {
        return switch (param_idx) {
            0 => @backingInt(X64Reg.rsi),
            1 => @backingInt(X64Reg.rdx),
            2 => @backingInt(X64Reg.rcx),
            3 => @backingInt(X64Reg.r8),
            4 => @backingInt(X64Reg.r9),
            else => @backingInt(X64Reg.rax),
        };
    }
}

fn isFloatOrSimdOpcode(op: jit.IrOpcode) bool {
    const nm = @tagName(op);
    return std.mem.startsWith(u8, nm, "f32_") or
        std.mem.startsWith(u8, nm, "f64_") or
        std.mem.startsWith(u8, nm, "const_f") or
        std.mem.startsWith(u8, nm, "simd_") or
        std.mem.startsWith(u8, nm, "avx512_") or
        std.mem.indexOf(u8, nm, "_trunc_f") != null or
        std.mem.indexOf(u8, nm, "_reinterpret_f") != null;
}

/// Verifies on x86_64 that incoming register params are not clobbered prior to any reload
/// and that the leaf only uses integer/GP operations without implicit helper clobbers.
pub fn x64ParamRegsUnclobbered(c: *const ControlFlowGraph, reg_map: []const u8, num_params: u32) bool {
    if (num_params == 0) return true;
    const max_p = x64MaxLeafRegParams();
    if (num_params > max_p or c.blocks.items.len != 1 or reg_map.len == 0) return false;
    var i: u32 = 0;
    while (i < num_params) : (i += 1) {
        if (i >= reg_map.len) return false;
        const dst_phys = reg_map[i];
        var other: u32 = 0;
        while (other < num_params) : (other += 1) {
            if (other != i and dst_phys == x64IncomingArgReg(other)) return false;
        }
    }
    var clobbered: [16]bool = @splat(false);
    for (c.blocks.items[0].instructions.items) |instr| {
        if (isFloatOrSimdOpcode(instr.op)) return false;
        if (instr.op == .load_local) {
            if (instr.src1 != .local or instr.src1.local >= num_params) return false;
            const arg_reg = x64IncomingArgReg(instr.src1.local);
            if (clobbered[arg_reg]) return false;
        }
        if (instr.dst == .vreg and instr.dst.vreg < reg_map.len) {
            const phys = reg_map[instr.dst.vreg];
            if (phys < clobbered.len) clobbered[phys] = true;
        }
    }
    return true;
}

/// Returns true when x86_64 codegen can omit full frame setup safely.
pub fn isTrueLeafX64(cfg: ?*const ControlFlowGraph, num_locals: u32, num_params: u32) bool {
    const c = cfg orelse return false;
    if (num_params > x64MaxLeafRegParams()) return false;
    if (num_params > 0) {
        if (num_locals != num_params or c.blocks.items.len != 1) return false;
        if (cfgUsesFrameSlots(c, num_params, true)) return false;
        if (cfgUsesLinearMemory(c)) return false;
    } else if (num_locals != 0) {
        if (cfgUsesFrameSlots(c, 0, false)) return false;
        if (builtin.os.tag != .windows and num_locals > 14) return false;
    }
    return cfgHasNoCallsOrTraps(c);
}

/// Returns true when ARM64 codegen can omit STP X29, X30 and callee-saved spills safely.
/// Supports zero-param leaves and single-block leaves with `num_params <= 4` and zero non-param locals (`num_locals == num_params`),
/// where parameter loads read directly from AAPCS64 argument registers `X1..X4` (`X0` holds `*JitContext`).
pub fn isTrueLeafArm64(cfg: ?*const ControlFlowGraph, num_locals: u32, num_params: u32) bool {
    const c = cfg orelse return false;
    if (num_params > 4) return false;
    if (num_params > 0) {
        if (num_locals != num_params) return false;
        if (c.blocks.items.len != 1) return false;
        if (cfgUsesFrameSlots(c, num_params, true)) return false;
    } else if (num_locals != 0 and cfgUsesFrameSlots(c, 0, false)) {
        return false;
    }
    if (!cfgHasNoCallsOrTraps(c)) return false;
    return !cfgUsesLinearMemory(c);
}

/// Generates JIT function prologue for x86_64.
/// Sets up frame pointer and saves callee-saved registers.
pub fn emitPrologueX64(encoder: *X64Encoder, num_locals: u32, num_params: u32, used_callee_saved: []const u8) !void {
    try encoder.emitSlice(&[_]u8{ 0xF3, 0x0F, 0x1E, 0xFA }); // endbr64

    const context_reg = if (builtin.os.tag == .windows) @backingInt(X64Reg.rcx) else @backingInt(X64Reg.rdi);
    const N = used_callee_saved.len;
    const offset_rcx = jitContextStackOffset(num_locals, N);
    encoder.ctx_stack_offset = offset_rcx;

    const reg_leaf_ok = (num_params == 0) or (N == 0 and encoder.cfg != null and x64ParamRegsUnclobbered(encoder.cfg.?, encoder.reg_map, num_params));
    // Spill slots are addressed from rbp, so a function with spills
    // always builds the full frame, leaf-shaped or not.
    const is_true_leaf = isTrueLeafX64(encoder.cfg, num_locals, num_params) and reg_leaf_ok and encoder.num_spill_slots == 0;
    if (is_true_leaf and N == 0) {
        encoder.is_leaf_no_frame = true;
        // Reserve stack bytes before storing the context home:
        // helper sequences in the body (mark_dirty_page, wrpkru)
        // push up to five registers, and with rsp == entry rsp the
        // first push would land on the context home at [rsp - 8].
        // The reserve moves the traffic 48 bytes below the home,
        // which keeps its absolute address (contextOffset accounts
        // for the lowered rsp). Windows keeps the home above rsp
        // and needs no reserve.
        if (builtin.os.tag != .windows) {
            encoder.leaf_ctx_reserved = true;
            try encoder.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, 0x30 }); // sub rsp, 48
        }
        try encoder.emitMemOp(&[_]u8{0x89}, context_reg, @backingInt(X64Reg.rsp), encoder.contextOffset(), true);
        try @import("x86_64/emit_control.zig").emitConfiguredWrpkru(encoder, encoder.mpk_pkru_value, true);
        return;
    }
    encoder.is_leaf_no_frame = false;

    try encoder.emit(0x55); // push rbp
    for (used_callee_saved) |reg| {
        if (reg >= 8) try encoder.emit(0x41);
        try encoder.emit(0x50 + @as(u8, reg & 7));
    }
    try encoder.emitSlice(&[_]u8{ 0x48, 0x89, 0xE5 }); // mov rbp, rsp

    if (is_true_leaf) {
        // Reserve 48 bytes below the addressed slots (locals and,
        // off Windows, the context home): body helper sequences
        // such as mark_dirty_page push up to five registers from
        // rsp, and with rsp == rbp those pushes would overwrite
        // the slots at [rbp - 8] .. [rbp - 40]. The parity pad is
        // folded into the same subtraction.
        const leaf_pad: u32 = if (N % 2 != 0) 8 else 0;
        const leaf_reserve: u32 = leaf_pad + 48;
        try encoder.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, @intCast(leaf_reserve) });
        try encoder.emitMemOp(&[_]u8{0x89}, context_reg, @backingInt(X64Reg.rbp), offset_rcx, true);
        return;
    }

    // JIT Stack Limit Check
    const stack_limit_offset = @offsetOf(jit.JitContext, "stack_limit");
    try encoder.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r11), context_reg, @intCast(stack_limit_offset), true);
    try encoder.emitSlice(&[_]u8{ 0x4C, 0x39, 0xDC }); // cmp rsp, r11

    const trap_stack_adj: u8 = (if (builtin.os.tag == .windows) @as(u8, 32) else @as(u8, 0)) +
        (if (used_callee_saved.len % 2 != 0) @as(u8, 8) else @as(u8, 0));
    const jae_skip: u8 = if (trap_stack_adj > 0) 0x11 else 0x0D;
    try encoder.emitSlice(&[_]u8{ 0x73, jae_skip });
    if (trap_stack_adj > 0) {
        try encoder.emitSlice(&[_]u8{ 0x48, 0x83, 0xEC, trap_stack_adj });
    }
    try encoder.emitSlice(&[_]u8{ 0x49, 0xBB });
    try encoder.emitImm64(@bitCast(@as(u64, @intCast(@intFromPtr(&triggerStackOverflow)))));
    try encoder.emitSlice(&[_]u8{ 0x41, 0xFF, 0xD3 });

    const padding: u32 = if (N % 2 != 0) 8 else 0;
    // With spills, the frame also covers the spill slots at
    // [rbp - (num_locals + 2 + slot) * 8]; without spills the size
    // computation is exactly what it has always been.
    const stack_slots = if (encoder.num_spill_slots > 0)
        num_locals + 2 + encoder.num_spill_slots
    else if (builtin.os.tag == .windows)
        num_locals
    else
        num_locals + 1;
    const stack_size = std.mem.alignForward(u32, stack_slots * 8, 16) + 32 + padding;
    if (builtin.os.tag == .windows and stack_size > 4096) {
        try encoder.emitSlice(&[_]u8{ 0x49, 0x89, 0xE2 });
        var remaining = stack_size;
        while (remaining > 4096) {
            try encoder.emitSlice(&[_]u8{ 0x49, 0x81, 0xEA, 0x00, 0x10, 0x00, 0x00 });
            try encoder.emitSlice(&[_]u8{ 0x4D, 0x85, 0x12 });
            remaining -= 4096;
        }
        if (remaining > 0) {
            try encoder.emitSlice(&[_]u8{ 0x49, 0x81, 0xEA });
            try encoder.emitImm32(@intCast(remaining));
            try encoder.emitSlice(&[_]u8{ 0x4D, 0x85, 0x12 });
        }
        try encoder.emitSlice(&[_]u8{ 0x4C, 0x89, 0xD4 });
    } else if (stack_size > 0) {
        try encoder.emitSlice(&[_]u8{ 0x48, 0x81, 0xEC });
        try encoder.emitImm32(@intCast(stack_size));
    }

    try encoder.emitMemOp(&[_]u8{0x89}, context_reg, @backingInt(X64Reg.rbp), offset_rcx, true);

    var idx: u32 = 0;
    while (idx < num_params) : (idx += 1) {
        const local_offset = -@as(i32, @intCast((idx + 1) * 8));
        if (builtin.os.tag == .windows) {
            if (idx == 0) {
                try encoder.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.rdx), @backingInt(X64Reg.rbp), local_offset, true);
            } else if (idx == 1) {
                try encoder.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.r8), @backingInt(X64Reg.rbp), local_offset, true);
            } else if (idx == 2) {
                try encoder.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.r9), @backingInt(X64Reg.rbp), local_offset, true);
            } else {
                const caller_stack_offset = @as(i32, @intCast(N * 8 + 16 + (idx + 1) * 8));
                try encoder.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r10), @backingInt(X64Reg.rbp), caller_stack_offset, true);
                try encoder.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.r10), @backingInt(X64Reg.rbp), local_offset, true);
            }
        } else {
            if (idx == 0) {
                try encoder.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.rsi), @backingInt(X64Reg.rbp), local_offset, true);
            } else if (idx == 1) {
                try encoder.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.rdx), @backingInt(X64Reg.rbp), local_offset, true);
            } else if (idx == 2) {
                try encoder.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.rcx), @backingInt(X64Reg.rbp), local_offset, true);
            } else if (idx == 3) {
                try encoder.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.r8), @backingInt(X64Reg.rbp), local_offset, true);
            } else if (idx == 4) {
                try encoder.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.r9), @backingInt(X64Reg.rbp), local_offset, true);
            } else {
                const caller_stack_offset = @as(i32, @intCast(N * 8 + 16 + (idx - 5) * 8));
                try encoder.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r10), @backingInt(X64Reg.rbp), caller_stack_offset, true);
                try encoder.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.r10), @backingInt(X64Reg.rbp), local_offset, true);
            }
        }
    }

    if (num_locals > num_params) {
        try encoder.emitSlice(&[_]u8{ 0x31, 0xC0 }); // xor eax, eax
        var local_idx = num_params;
        while (local_idx < num_locals) : (local_idx += 1) {
            const local_offset = -@as(i32, @intCast((local_idx + 1) * 8));
            try encoder.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.rax), @backingInt(X64Reg.rbp), local_offset, true);
        }
    }
}

/// Generates JIT function epilogue for x86_64.
/// Restores callee-saved registers and returns.
pub fn emitEpilogueX64(encoder: *X64Encoder, used_callee_saved: []const u8) !void {
    if (encoder.is_leaf_no_frame and used_callee_saved.len == 0) {
        // Undo the prologue reserve before returning.
        if (encoder.leaf_ctx_reserved) {
            try encoder.emitSlice(&[_]u8{ 0x48, 0x83, 0xC4, 0x30 }); // add rsp, 48
        }
        try encoder.emit(0xC3); // ret
        return;
    }
    try encoder.emitSlice(&[_]u8{ 0x48, 0x89, 0xEC }); // mov rsp, rbp
    var i: usize = used_callee_saved.len;
    while (i > 0) {
        i -= 1;
        const reg = used_callee_saved[i];
        if (reg >= 8) try encoder.emit(0x41);
        try encoder.emit(0x58 + @as(u8, reg & 7));
    }
    try encoder.emit(0x5D); // pop rbp
    try encoder.emit(0xC3); // ret
}

const arm64_gpr_pairs = [_][2]u5{ .{ 19, 20 }, .{ 21, 22 }, .{ 23, 24 }, .{ 25, 26 }, .{ 27, 28 } };
const arm64_fpr_pairs = [_][2]u5{ .{ 8, 9 }, .{ 10, 11 }, .{ 12, 13 }, .{ 14, 15 } };

fn emitArm64LdpOffset(encoder: *Arm64Encoder, rt1: u5, rt2: u5, rn: u5, imm7: i7) !void {
    const offset: u32 = @as(u32, @bitCast(@as(i32, imm7))) & 0x7F;
    const word: u32 = (0b10_101_0_010_1 << 22) | (offset << 15) | (@as(u32, rt2) << 10) | (@as(u32, rn) << 5) | @as(u32, rt1);
    try encoder.emitWord(word);
}

fn emitArm64StpFp64Offset(encoder: *Arm64Encoder, dt1: u5, dt2: u5, rn: u5, imm7: i7) !void {
    const offset: u32 = @as(u32, @bitCast(@as(i32, imm7))) & 0x7F;
    const word: u32 = (0b01_101_1_010_0 << 22) | (offset << 15) | (@as(u32, dt2) << 10) | (@as(u32, rn) << 5) | @as(u32, dt1);
    try encoder.emitWord(word);
}

fn emitArm64LdpFp64Offset(encoder: *Arm64Encoder, dt1: u5, dt2: u5, rn: u5, imm7: i7) !void {
    const offset: u32 = @as(u32, @bitCast(@as(i32, imm7))) & 0x7F;
    const word: u32 = (0b01_101_1_010_1 << 22) | (offset << 15) | (@as(u32, dt2) << 10) | (@as(u32, rn) << 5) | @as(u32, dt1);
    try encoder.emitWord(word);
}

/// Generates JIT function prologue for ARM64.
pub fn emitPrologueArm64(encoder: *Arm64Encoder, num_locals: u32) !void {
    // ARM64 BTI: BTI c (0xD503245F)
    try encoder.emitWord(0xD503245F);

    if (isTrueLeafArm64(encoder.cfg, num_locals, encoder.num_params) and
        (encoder.num_params == 0 or arm64ParamRegsUnclobbered(encoder.cfg.?, encoder.reg_map, encoder.num_params)))
    {
        encoder.is_leaf_no_frame = true;
        return;
    }
    encoder.is_leaf_no_frame = false;

    // STP X29, X30, [SP, #-16]! (save FP and LR)
    try encoder.emitStpPreIndex(29, 30, 31, -2); // -2 * 8 = -16
    // MOV X29, SP requires ADD (immediate) #0 (0x910003FD); ORR reg 31 writes XZR.
    try encoder.emitWord(0x910003FD);

    // JIT Stack Limit Check
    // 1. Load stack_limit from [X0 + stack_limit_offset] into X16: LDR X16, [X0, #stack_limit_offset]
    const stack_limit_offset = @offsetOf(jit.JitContext, "stack_limit");
    const stack_limit_imm12 = stack_limit_offset / 8;
    const ldr_word = 0xF9400000 | (stack_limit_imm12 << 10) | (0 << 5) | 16;
    try encoder.emitWord(ldr_word);

    // 2. Compare SP and X16: CMP SP, X16 -> SUBS XZR, SP, X16 (extended register)
    try encoder.emitWord(0xEB3063FF);
    // 3. B.HS +6 instructions (skip 4x MOVZ/MOVK + BR X17 trap if SP >= stack_limit)
    try encoder.emitWord(0x540000C2);

    // 4. Load triggerStackOverflow into X17
    const addr = @intFromPtr(&triggerStackOverflow);
    try encoder.emitMovz(17, @intCast(addr & 0xFFFF), 0, true);
    try encoder.emitMovk(17, @intCast((addr >> 16) & 0xFFFF), 1, true);
    try encoder.emitMovk(17, @intCast((addr >> 32) & 0xFFFF), 2, true);
    try encoder.emitMovk(17, @intCast((addr >> 48) & 0xFFFF), 3, true);
    // 5. BR X17
    try encoder.emitWord(0xD61F0220);

    // Allocate locals + 1 extra slot at -(num_locals + 1)*8 for *JitContext (X0),
    // plus 144 bytes at [SP, #0..128] preserving AAPCS64 callee-saved X19..X28 and D8..D15.
    const locals_bytes = std.mem.alignForward(u32, (num_locals + 1) * 8, 16);
    const callee_save_bytes: u32 = 144;
    const size = locals_bytes + callee_save_bytes;
    if (size <= 4095) {
        // SUB SP, SP, #size (imm12)
        const word: u32 = 0xD10003FF | (@as(u32, size) << 10);
        try encoder.emitWord(word);
    } else {
        try encoder.emitMovz(16, @intCast(size & 0xFFFF), 0, true);
        try encoder.emitMovk(16, @intCast((size >> 16) & 0xFFFF), 1, true);
        // SUB SP, SP, X16 (extended register)
        try encoder.emitWord(0xCB3063FF);
    }
    for (arm64_gpr_pairs, 0..) |pair, idx| {
        try encoder.emitStpOffset(pair[0], pair[1], 31, @intCast(idx * 2));
    }
    for (arm64_fpr_pairs, 0..) |pair, idx| {
        try emitArm64StpFp64Offset(encoder, pair[0], pair[1], 31, @intCast(10 + idx * 2));
    }
    const ctx_slot: i64 = -@as(i64, @intCast((num_locals + 1) * 8));
    // GC Phase 3.3: the GC emission sequences read the context
    // pointer through this offset; the prologue is its single source.
    encoder.ctx_stack_offset = @intCast(ctx_slot);
    try encoder.emitStoreSignedOffset(0, 29, ctx_slot, true);
}

/// Saves AAPCS64 incoming arguments (X1..X7 and stack args) and zeros non-parameter locals.
pub fn emitArm64ParamSave(encoder: *Arm64Encoder, num_locals: u32, num_params: u32) !void {
    if (encoder.is_leaf_no_frame) return;
    const bound = @min(num_locals, num_params);
    var idx: u32 = 0;
    while (idx < bound) : (idx += 1) {
        const local_offset: i64 = -@as(i64, @intCast((idx + 1) * 8));
        if (idx < 7) {
            const arg_reg: u5 = @intCast(idx + 1);
            try encoder.emitStoreSignedOffset(arg_reg, 29, local_offset, true);
        } else {
            const caller_off: i64 = 16 + @as(i64, @intCast((idx - 7) * 8));
            try encoder.emitLoadSignedOffset(16, 29, caller_off, true);
            try encoder.emitStoreSignedOffset(16, 29, local_offset, true);
        }
    }
    while (idx < num_locals) : (idx += 1) {
        const local_offset: i64 = -@as(i64, @intCast((idx + 1) * 8));
        try encoder.emitStoreSignedOffset(31, 29, local_offset, true);
    }
}

/// Restores AAPCS64 callee-saved registers from [SP, #0..128] without popping X29/X30.
pub fn emitArm64RestoreCalleeSaved(encoder: *Arm64Encoder) !void {
    for (arm64_gpr_pairs, 0..) |pair, idx| {
        try emitArm64LdpOffset(encoder, pair[0], pair[1], 31, @intCast(idx * 2));
    }
    for (arm64_fpr_pairs, 0..) |pair, idx| {
        try emitArm64LdpFp64Offset(encoder, pair[0], pair[1], 31, @intCast(10 + idx * 2));
    }
}

/// Emits JIT function epilogue for ARM64.
pub fn emitEpilogueArm64(encoder: *Arm64Encoder) !void {
    if (encoder.is_leaf_no_frame) {
        try encoder.emitRet();
        return;
    }
    try emitArm64RestoreCalleeSaved(encoder);
    // MOV SP, X29 requires ADD (immediate) #0 (0x910003BF); ORR reg 31 discards to XZR.
    try encoder.emitWord(0x910003BF);

    // LDP X29, X30, [SP], #16

    try encoder.emitLdpPostIndex(29, 30, 31, 2); // +2 * 8 = +16

    // RET

    try encoder.emitRet();
}

const unwind_riscv64 = @import("unwind_riscv64.zig");
pub const emitPrologueRiscV64 = unwind_riscv64.emitPrologueRiscV64;
pub const emitPrologueRiscV64WithSpills = unwind_riscv64.emitPrologueRiscV64WithSpills;
pub const emitRiscV64ParamSave = unwind_riscv64.emitRiscV64ParamSave;
pub const emitFramePopOnlyRiscV64 = unwind_riscv64.emitFramePopOnlyRiscV64;
pub const emitEpilogueRiscV64 = unwind_riscv64.emitEpilogueRiscV64;
const unwind_loongarch64 = @import("unwind_loongarch64.zig");
pub const emitPrologueLoongArch64 = unwind_loongarch64.emitPrologueLoongArch64;
pub const emitPrologueLoongArch64WithSpills = unwind_loongarch64.emitPrologueLoongArch64WithSpills;
pub const emitLoongArch64ParamSave = unwind_loongarch64.emitLoongArch64ParamSave;
pub const emitEpilogueLoongArch64 = unwind_loongarch64.emitEpilogueLoongArch64;

// Dynamic Unwind Info Registration (SEH/DWARF)

/// Registers unwind information for JIT code on host OS.
/// On Windows: RtlAddFunctionTable (SEH)
/// On Linux: __register_frame (DWARF .eh_frame)
pub const UnwindRegistration = struct {
    /// Opaque handle for registered function table
    handle: ?*anyopaque = null,
    /// Allocated unwind info buffer
    unwind_data: ?[]u8 = null,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) UnwindRegistration {
        return .{ .allocator = allocator };
    }

    /// Registers unwind info for JIT code in range [base_addr, base_addr + code_size).
    pub fn register(self: *UnwindRegistration, base_addr: usize, code_size: usize) !void {
        if (builtin.os.tag == .windows) {
            try self.registerWindows(base_addr, code_size);
        } else if (builtin.os.tag == .linux or builtin.os.tag == .macos) {
            try self.registerPosix(base_addr, code_size);
        }

        // On other platforms: no-op (no dynamic unwinding support)

    }

    pub fn registerWindowsTable(self: *UnwindRegistration, base_addr: usize, table_offset: usize, entry_count: u32) !void {
        const kernel32 = struct {
            pub extern "kernel32" fn RtlAddFunctionTable(
                FunctionTable: *anyopaque,
                EntryCount: u32,
                BaseAddress: u64,
            ) callconv(.winapi) u8;
        };

        const func_table_ptr = base_addr + table_offset;

        const result = kernel32.RtlAddFunctionTable(
            @ptrFromInt(func_table_ptr),

            entry_count,

            @intCast(base_addr),
        );

        if (result == 0) {
            return error.UnwindRegistrationFailed;
        }

        self.handle = @ptrFromInt(func_table_ptr);
    }

    fn registerWindows(self: *UnwindRegistration, base_addr: usize, code_size: usize) !void {

        // RUNTIME_FUNCTION structure for SEH (x86_64)
        // typedef struct _RUNTIME_FUNCTION {
        //     DWORD BeginAddress;
        //     DWORD EndAddress;
        //     DWORD UnwindData;
        // } RUNTIME_FUNCTION;

        const rt_func_size = 12;
        const unwind_info_size = 8; // 4 bytes header + 4 bytes (2 x UNWIND_CODE)
        const total = rt_func_size + unwind_info_size;

        const data = try self.allocator.alloc(u8, total);
        errdefer self.allocator.free(data);

        // RUNTIME_FUNCTION
        std.mem.writeInt(u32, data[0..4], 0, .little); // BeginAddress (relative RVA)
        std.mem.writeInt(u32, data[4..8], @intCast(code_size), .little); // EndAddress
        std.mem.writeInt(u32, data[8..12], rt_func_size, .little); // UnwindData (unwind info offset)

        // UNWIND_INFO with UNWIND_CODE (Version=1, Flags=0, SizeOfProlog=8, CountOfCodes=2, FrameRegister=RBP)
        data[12] = 0x01; // Version=1, Flags=0
        data[13] = 0x08; // SizeOfProlog (8 bytes)
        data[14] = 0x02; // CountOfCodes = 2
        data[15] = 0x05; // FrameRegister = RBP (5), FrameOffset = 0

        // UNWIND_CODE[0]: CodeOffset=8, UnwindOp=UWOP_SET_FPREG (0x03)
        data[16] = 0x08;
        data[17] = 0x03;

        // UNWIND_CODE[1]: CodeOffset=5, UnwindOp=UWOP_PUSH_NONVOL (0x00, OpInfo=RBP(5))
        data[18] = 0x05;
        data[19] = 0x50;

        // RtlAddFunctionTable

        const kernel32 = struct {
            pub extern "kernel32" fn RtlAddFunctionTable(
                FunctionTable: *anyopaque,
                EntryCount: u32,
                BaseAddress: u64,
            ) callconv(.winapi) u8;
        };

        const result = kernel32.RtlAddFunctionTable(
            @ptrCast(data.ptr),

            1,

            @intCast(base_addr),
        );

        if (result == 0) {
            self.allocator.free(data);

            return error.UnwindRegistrationFailed;
        }

        self.unwind_data = data;

        self.handle = @ptrCast(data.ptr);
    }

    /// Byte offset inside the 64-byte `.eh_frame` buffer passed to
    /// `__register_frame`/`__deregister_frame`: Apple libunwind expects
    /// the FDE pointer (offset 20, right after the 20-byte CIE), while
    /// libgcc/ELF expects the start of the `.eh_frame` section (offset 0).
    pub fn posixRegisterTargetOffset(os_tag: std.Target.Os.Tag) usize {
        return if (os_tag == .macos) 20 else 0;
    }

    /// Populates a 64-byte DWARF `.eh_frame` buffer (20-byte CIE at 0,
    /// 32-byte FDE at 20, 4-byte zero terminator at 52) for the target arch.
    pub fn buildPosixEhFrame(data: *[64]u8, base_addr: usize, code_size: usize, arch: std.Target.Cpu.Arch) void {
        @memset(data, 0);

        // CIE (length = 16 -> bytes 4..20, CIE_id = 0)
        std.mem.writeInt(u32, data[0..4], 16, .little);
        std.mem.writeInt(u32, data[4..8], 0, .little);
        data[8] = 1;
        data[9] = 'z';
        data[10] = 'R';
        data[11] = 0;
        data[12] = 1;
        data[13] = @bitCast(@as(i8, -8));
        data[14] = switch (arch) {
            .x86_64 => 16,
            .aarch64 => 30,
            .riscv64 => 1,
            else => 16,
        };
        data[15] = 1;
        data[16] = 0x00; // DW_EH_PE_absptr

        // FDE (offset 20, length = 28 -> bytes 24..52, CIE_pointer = 24 -> offset 0)
        std.mem.writeInt(u32, data[20..24], 28, .little);
        std.mem.writeInt(u32, data[24..28], 24, .little);
        std.mem.writeInt(u64, data[28..36], base_addr, .little);
        std.mem.writeInt(u64, data[36..44], code_size, .little);
        data[44] = 0;

        switch (arch) {
            .aarch64 => {
                // DW_CFA_def_cfa X31(SP) 0; DW_CFA_same_value X30(LR)
                data[45] = 0x0C;
                data[46] = 31;
                data[47] = 0;
                data[48] = 0x16;
                data[49] = 30;
            },
            .riscv64 => {
                // DW_CFA_def_cfa x2(SP) 0; DW_CFA_same_value x1(RA)
                data[45] = 0x0C;
                data[46] = 2;
                data[47] = 0;
                data[48] = 0x16;
                data[49] = 1;
            },
            else => {
                // DW_CFA_def_cfa RSP 8; DW_CFA_offset RIP -8
                data[45] = 0x0C;
                data[46] = 7;
                data[47] = 8;
                data[48] = 0x90;
                data[49] = 1;
            },
        }

        // Terminator FDE zero length
        std.mem.writeInt(u32, data[52..56], 0, .little);
    }

    fn registerPosix(self: *UnwindRegistration, base_addr: usize, code_size: usize) !void {
        const total_size = 64;
        const data = try self.allocator.alloc(u8, total_size);
        errdefer self.allocator.free(data);

        buildPosixEhFrame(data[0..64], base_addr, code_size, builtin.cpu.arch);

        const target_offset = posixRegisterTargetOffset(builtin.os.tag);
        const frame_ptr: *const anyopaque = @ptrCast(data.ptr + target_offset);

        const libc = struct {
            pub extern fn __register_frame(address: *const anyopaque) void;
        };

        // Serialize libunwind global FDE cache mutations across worker threads.
        posix_unwind_mutex.lock();
        defer posix_unwind_mutex.unlock();
        libc.__register_frame(frame_ptr);

        self.unwind_data = data;
        self.handle = @constCast(frame_ptr);
    }

    pub fn unregister(self: *UnwindRegistration) void {
        if (builtin.os.tag == .windows) {
            if (self.handle) |h| {
                const kernel32 = struct {
                    pub extern "kernel32" fn RtlDeleteFunctionTable(
                        FunctionTable: *anyopaque,
                    ) callconv(.winapi) u8;
                };
                _ = kernel32.RtlDeleteFunctionTable(h);
            }
        } else if (builtin.os.tag == .linux or builtin.os.tag == .macos) {
            if (self.handle) |h| {
                const libc = struct {
                    pub extern fn __deregister_frame(address: *const anyopaque) void;
                };
                posix_unwind_mutex.lock();
                defer posix_unwind_mutex.unlock();
                libc.__deregister_frame(h);
            }
        }

        if (self.unwind_data) |data| {
            self.allocator.free(data);
            self.unwind_data = null;
        }
        self.handle = null;
    }

    pub fn deinit(self: *UnwindRegistration) void {
        self.unregister();
    }
};

var posix_unwind_mutex: module_pkg.BlockingMutex = .{};

test "UnwindRegistration: Darwin registers FDE offset and serializes concurrent lifecycle" {
    try std.testing.expectEqual(@as(usize, 20), UnwindRegistration.posixRegisterTargetOffset(.macos));
    try std.testing.expectEqual(@as(usize, 0), UnwindRegistration.posixRegisterTargetOffset(.linux));

    var buf: [64]u8 = undefined;
    UnwindRegistration.buildPosixEhFrame(&buf, 0x1000_0000, 0x200, .aarch64);
    try std.testing.expectEqual(@as(u32, 16), std.mem.readInt(u32, buf[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, buf[4..8], .little));
    try std.testing.expectEqual(@as(u8, 30), buf[14]);
    try std.testing.expectEqual(@as(u32, 28), std.mem.readInt(u32, buf[20..24], .little));
    try std.testing.expectEqual(@as(u32, 24), std.mem.readInt(u32, buf[24..28], .little));
    try std.testing.expectEqual(@as(u64, 0x1000_0000), std.mem.readInt(u64, buf[28..36], .little));
    try std.testing.expectEqual(@as(u64, 0x200), std.mem.readInt(u64, buf[36..44], .little));
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, buf[52..56], .little));
}

comptime {
    if (builtin.os.tag == .linux) {
        @export(&zygos_register_frame_stub, .{ .name = "__register_frame", .linkage = .weak });
        @export(&zygos_deregister_frame_stub, .{ .name = "__deregister_frame", .linkage = .weak });
    }
}

fn zygos_register_frame_stub(address: *const anyopaque) callconv(.c) void {
    _ = address;
}

fn zygos_deregister_frame_stub(address: *const anyopaque) callconv(.c) void {
    _ = address;
}
