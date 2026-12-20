const std = @import("std");
const builtin = @import("builtin");
const module = @import("../module.zig");
const types = @import("../types.zig");
const aot = @import("../aot.zig");
const ExecutableMemory = @import("memory.zig").ExecutableMemory;
const AotInstance = @import("instance.zig").AotInstance;
const Arm64Encoder = @import("../jit/codegen_arm64.zig").Arm64Encoder;
const MachInstr = @import("../jit/selector/mach.zig").MachInstr;

// AAPCS64 backend for the native AOT compiler (unit U1: skeleton).
//
// This mirrors the x86_64 emitter in compiler.zig/emit_ops.zig: wasm
// values travel on the native stack in 8-byte slots, locals live in a
// frame addressed from the frame pointer, and the VmContext pointer is
// pinned in a callee-saved register for the whole function. The
// register mapping is the AAPCS64 counterpart of the SysV one:
//   vmctx       r14 -> x19 (callee-saved, saved at [x29-8])
//   frame base  rbp -> x29 (locals at [x29-16-idx*8], as on x86_64)
//   accumulator rax -> x0
//   operand     rcx -> x1
// All instruction words are produced by the JIT's pure Arm64Encoder;
// this file never assembles an instruction word by hand. Stack-pointer
// arithmetic in particular goes through the encoder's own AAPCS64
// prologue/epilogue, because the plain shifted-register ADD/SUB forms
// read register 31 as XZR, not as SP.
//
// Scope of this unit: function skeleton (prologue/epilogue, parameter
// marshalling, zero-initialised locals), local.get/set/tee, drop, nop,
// i32/i64 constants, the basic integer register arithmetic (add, sub,
// mul, and, or, xor, shl, shr_s, shr_u), i32.wrap_i64, return and end.
// Anything else is refused at compile time: control flow, calls, memory
// and float operations arrive with the later units of this front.

const reg_acc: u5 = 0;
const reg_rhs: u5 = 1;
const reg_vmctx: u5 = 19;
const reg_fp: u5 = 29;
const reg_sp: u5 = 31;
const reg_zero: u5 = 31;

fn emitPush(enc: *Arm64Encoder, reg: u5) !void {
    // STP reg, XZR, [SP, #-16]!
    try enc.emitStpPreIndex(reg, reg_zero, reg_sp, -2);
}

fn emitPop(enc: *Arm64Encoder, reg: u5) !void {
    // LDP reg, XZR, [SP], #16
    try enc.emitLdpPostIndex(reg, reg_zero, reg_sp, 2);
}

// Byte displacement of local idx from X29: the saved-vmctx slot sits
// at [X29-8] and locals follow below it, exactly as on x86_64.
fn localSlotDisp(idx: usize) !i64 {
    const byte_off = std.math.mul(usize, idx, 8) catch return error.TooManyLocals;
    const total_off = std.math.add(usize, 16, byte_off) catch return error.TooManyLocals;
    const off_i64 = std.math.cast(i64, total_off) orelse return error.TooManyLocals;
    return -off_i64;
}

fn emitLoadLocal(enc: *Arm64Encoder, idx: usize) !void {
    try enc.emitLoadSignedOffset(reg_acc, reg_fp, try localSlotDisp(idx), true);
}

fn emitStoreLocal(enc: *Arm64Encoder, idx: usize) !void {
    try enc.emitStoreSignedOffset(reg_acc, reg_fp, try localSlotDisp(idx), true);
}

fn emitReturnEpilogue(enc: *Arm64Encoder, has_result: bool) !void {
    if (has_result) {
        try emitPop(enc, reg_acc);
    } else {
        try enc.emitMovImm(reg_acc, 0, true);
    }
    // Restore the caller's X19 from its slot, then the encoder's
    // epilogue: MOV SP, X29; LDP X29, X30, [SP], #16; AUTIASP; RET.
    try enc.emitLoadSignedOffset(reg_vmctx, reg_fp, -8, true);
    try enc.emitEpilogAAPCS64();
}

const IntBinKind = enum { add, sub, mul, and_, or_, xor, shl, shr_s, shr_u };

fn emitIntBinOp(enc: *Arm64Encoder, kind: IntBinKind, is64: bool) !void {
    try emitPop(enc, reg_rhs);
    try emitPop(enc, reg_acc);
    switch (kind) {
        .add => try enc.emitAddReg(reg_acc, reg_acc, reg_rhs, is64),
        .sub => try enc.emitSubReg(reg_acc, reg_acc, reg_rhs, is64),
        .mul => try enc.encode(.{ .kind = .mul_reg, .rd = reg_acc, .rn = reg_acc, .rm = reg_rhs, .op_size = if (is64) 64 else 32 }),
        .and_ => try enc.encode(.{ .kind = .and_reg, .rd = reg_acc, .rn = reg_acc, .rm = reg_rhs, .op_size = if (is64) 64 else 32 }),
        .or_ => try enc.encode(.{ .kind = .or_reg, .rd = reg_acc, .rn = reg_acc, .rm = reg_rhs, .op_size = if (is64) 64 else 32 }),
        .xor => try enc.encode(.{ .kind = .xor_reg, .rd = reg_acc, .rn = reg_acc, .rm = reg_rhs, .op_size = if (is64) 64 else 32 }),
        .shl => try enc.encode(.{ .kind = .shl_reg, .rd = reg_acc, .rn = reg_acc, .rm = reg_rhs, .op_size = if (is64) 64 else 32 }),
        .shr_s => try enc.encode(.{ .kind = .shr_s_reg, .rd = reg_acc, .rn = reg_acc, .rm = reg_rhs, .op_size = if (is64) 64 else 32 }),
        .shr_u => try enc.encode(.{ .kind = .shr_u_reg, .rd = reg_acc, .rn = reg_acc, .rm = reg_rhs, .op_size = if (is64) 64 else 32 }),
    }
    try emitPush(enc, reg_acc);
}

fn isFloatClass(t: types.ValType) bool {
    return t == .f32 or t == .f64 or t == .v128;
}

fn compileFunction(
    enc: *Arm64Encoder,
    func: module.FuncBody,
    fn_type: types.FuncType,
) !void {
    if (fn_type.results.len > 1) return error.Unsupported;
    const has_result = fn_type.results.len > 0;
    if (has_result and isFloatClass(fn_type.results[0])) return error.Unsupported;
    for (fn_type.params) |ptype| {
        if (isFloatClass(ptype)) return error.Unsupported;
    }

    var declared_locals: usize = 0;
    for (func.locals) |loc_group| {
        declared_locals = std.math.add(usize, declared_locals, loc_group.count) catch return error.TooManyLocals;
    }
    const total_locals = std.math.add(usize, fn_type.params.len, declared_locals) catch return error.TooManyLocals;
    const local_bytes = std.math.mul(usize, total_locals, 8) catch return error.TooManyLocals;
    const raw_frame = std.math.add(usize, 8, local_bytes) catch return error.TooManyLocals;
    const frame_size = std.mem.alignForward(usize, raw_frame, 16);
    const frame_size_u32 = std.math.cast(u32, frame_size) orelse return error.TooManyLocals;

    // Prologue (encoder's AAPCS64 sequence): BTI c, PACIASP,
    // STP X29, X30, [SP, #-16]!, MOV X29, SP, SUB SP, SP, #frame_size.
    // Then save the caller's X19 into its slot and pin the VmContext.
    try enc.emitPrologAAPCS64(frame_size_u32);
    try enc.emitStoreSignedOffset(reg_vmctx, reg_fp, -8, true);
    try enc.emitMovReg(reg_vmctx, reg_acc, true); // MOV X19, X0 (vmctx)

    // Marshal parameters into local slots. AAPCS64: X0 holds the
    // VmContext pointer, integer parameters follow in X1..X7 and then
    // on the caller's stack (read through the X29 anchor: the first
    // stack argument sits at [X29+16]). Float-class parameters were
    // refused above.
    var gp_reg: usize = 1;
    var stack_idx: usize = 0;
    for (fn_type.params, 0..) |_, p_idx| {
        if (gp_reg <= 7) {
            try enc.emitStoreSignedOffset(@intCast(gp_reg), reg_fp, try localSlotDisp(p_idx), true);
            gp_reg += 1;
        } else {
            const stack_off = std.math.add(i64, 16, (std.math.cast(i64, stack_idx * 8) orelse return error.TooManyLocals)) catch return error.TooManyLocals;
            try enc.emitLoadSignedOffset(reg_acc, reg_fp, stack_off, true);
            try emitStoreLocal(enc, p_idx);
            stack_idx += 1;
        }
    }

    // Zero-initialise the declared (non-parameter) locals.
    if (total_locals > fn_type.params.len) {
        try enc.emitMovImm(reg_acc, 0, true);
        for (fn_type.params.len..total_locals) |l_idx| {
            try emitStoreLocal(enc, l_idx);
        }
    }

    var dec = @import("../decoder.zig").Decoder.init(func.code);
    var saw_end = false;
    while (dec.pos < dec.data.len) {
        const opcode = try dec.readByte();
        switch (opcode) {
            0x01 => {}, // nop
            0x0B => { // end of the function body
                try emitReturnEpilogue(enc, has_result);
                saw_end = true;
                break;
            },
            0x0F => try emitReturnEpilogue(enc, has_result), // return
            0x1A => try emitPop(enc, reg_zero), // drop
            0x20 => { // local.get
                const idx = try dec.readVarUint(u32);
                if (idx >= total_locals) return error.InvalidLocalIndex;
                try emitLoadLocal(enc, idx);
                try emitPush(enc, reg_acc);
            },
            0x21 => { // local.set
                const idx = try dec.readVarUint(u32);
                if (idx >= total_locals) return error.InvalidLocalIndex;
                try emitPop(enc, reg_acc);
                try emitStoreLocal(enc, idx);
            },
            0x22 => { // local.tee
                const idx = try dec.readVarUint(u32);
                if (idx >= total_locals) return error.InvalidLocalIndex;
                try enc.emitLdrOffset(reg_acc, reg_sp, 0, true);
                try emitStoreLocal(enc, idx);
            },
            0x41 => { // i32.const (slot holds the sign-extended value)
                const val = try dec.readVarInt(i32);
                try enc.emitMovImm(reg_acc, @as(i64, val), true);
                try emitPush(enc, reg_acc);
            },
            0x42 => { // i64.const
                const val = try dec.readVarInt(i64);
                try enc.emitMovImm(reg_acc, val, true);
                try emitPush(enc, reg_acc);
            },
            0x6A => try emitIntBinOp(enc, .add, false),
            0x7C => try emitIntBinOp(enc, .add, true),
            0x6B => try emitIntBinOp(enc, .sub, false),
            0x7D => try emitIntBinOp(enc, .sub, true),
            0x6C => try emitIntBinOp(enc, .mul, false),
            0x7E => try emitIntBinOp(enc, .mul, true),
            0x71 => try emitIntBinOp(enc, .and_, false),
            0x83 => try emitIntBinOp(enc, .and_, true),
            0x72 => try emitIntBinOp(enc, .or_, false),
            0x84 => try emitIntBinOp(enc, .or_, true),
            0x73 => try emitIntBinOp(enc, .xor, false),
            0x85 => try emitIntBinOp(enc, .xor, true),
            0x74 => try emitIntBinOp(enc, .shl, false),
            0x86 => try emitIntBinOp(enc, .shl, true),
            0x75 => try emitIntBinOp(enc, .shr_s, false),
            0x87 => try emitIntBinOp(enc, .shr_s, true),
            0x76 => try emitIntBinOp(enc, .shr_u, false),
            0x88 => try emitIntBinOp(enc, .shr_u, true),
            0xA7 => { // i32.wrap_i64
                try emitPop(enc, reg_acc);
                try enc.emitMovReg(reg_acc, reg_acc, false);
                try emitPush(enc, reg_acc);
            },
            // Control flow, branches, calls and the select family are
            // refused in this unit; they arrive with the later units.
            0x00, 0x02, 0x03, 0x04, 0x05, 0x0C, 0x0D, 0x0E, 0x10, 0x11, 0x12, 0x13, 0x1B, 0x1C, 0x1D => return error.Unsupported,
            else => return error.UnsupportedOpcode,
        }
    }
    if (!saw_end) return error.InvalidModule;
    if (dec.pos != dec.data.len) return error.InvalidModule;
}

pub fn compileModule(allocator: std.mem.Allocator, mod: *const module.Module) !AotInstance {
    var imported_funcs: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .func) imported_funcs += 1;
    }

    var enc = Arm64Encoder.init(allocator);
    defer enc.deinit();

    var func_offsets = std.ArrayList(usize).empty;
    defer func_offsets.deinit(allocator);

    for (mod.codes, 0..) |func, code_idx| {
        if (code_idx >= mod.functions.len) return error.InvalidModule;
        const fn_type_idx = mod.functions[code_idx];
        if (fn_type_idx >= mod.types.len or mod.types[fn_type_idx].def != .func) return error.InvalidModule;
        const fn_type = mod.types[fn_type_idx].def.func;

        try func_offsets.append(allocator, enc.code.items.len);
        try compileFunction(&enc, func, fn_type);
    }

    const machine_code = try enc.code.toOwnedSlice();
    defer allocator.free(machine_code);

    const code_len = machine_code.len;
    const got_size = imported_funcs * @sizeOf(usize);
    const got_offset = std.mem.alignForward(usize, code_len, 16);
    const padding = got_offset - code_len;

    const total_size = @max(@as(usize, 1), got_offset + got_size);
    var exec_mem = try ExecutableMemory.init(allocator, total_size);
    errdefer exec_mem.deinit();
    if (code_len > 0) {
        @memcpy(exec_mem.ptr[0..code_len], machine_code);
    } else {
        // Empty module: a lone RET keeps the mapping callable-shaped,
        // mirroring the x86_64 path's single 0xC3 byte.
        const ret_word = [4]u8{ 0xC0, 0x03, 0x5F, 0xD6 };
        @memcpy(exec_mem.ptr[0..4], &ret_word);
    }
    if (padding > 0) {
        // Pad up to the GOT with the AArch64 NOP word (0xD503201F).
        var pad_pos: usize = code_len;
        while (pad_pos < got_offset) : (pad_pos += 4) {
            const nop_word = [4]u8{ 0x1F, 0x20, 0x03, 0xD5 };
            @memcpy(exec_mem.ptr[pad_pos .. pad_pos + 4], &nop_word);
        }
    }
    if (got_size > 0) {
        @memset(exec_mem.ptr[got_offset..total_size], 0);
    }
    try exec_mem.makeExecutable();

    return AotInstance{
        .memory = exec_mem,
        .function_offsets = try func_offsets.toOwnedSlice(allocator),
        .allocator = allocator,
        .got_offset = got_offset,
        .imported_funcs = imported_funcs,
        .default_vmctx = .{
            .memory_base = null,
            .memory_size = 0,
            .globals = null,
            .epoch_ptr = null,
            .epoch_deadline = 0,
            .stack_depth = 0,
            .imported_funcs = null,
            .trap_oob_ptr = aot.trapOobHandler,
            .trap_epoch_ptr = aot.trapEpochHandler,
            .trap_stack_ptr = aot.trapStackHandler,
            .memory_grow_ptr = aot.aotMemoryGrowRuntimeHelper,
            .memory_max_pages = 65536,
        },
        .module = mod,
    };
}
