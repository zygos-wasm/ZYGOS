const std = @import("std");
const builtin = @import("builtin");
const module = @import("../module.zig");
const types = @import("../types.zig");
const aot = @import("../aot.zig");
const ops = @import("emit_arm64_ops.zig");
const calls = @import("emit_arm64_calls.zig");
const ExecutableMemory = @import("memory.zig").ExecutableMemory;
const AotInstance = @import("instance.zig").AotInstance;
pub const Arm64Encoder = @import("../jit/codegen_arm64.zig").Arm64Encoder;
const MachInstr = @import("../jit/selector/mach.zig").MachInstr;

// AAPCS64 backend for the native AOT compiler (units U1-U2).
//
// This mirrors the x86_64 emitter in compiler.zig/emit_ops.zig: wasm
// values travel on the native stack in 16-byte slots (value in the
// low 8 bytes), locals live in a frame addressed from the frame
// pointer, and the VmContext pointer is pinned in a callee-saved
// register for the whole function. The register mapping is the
// AAPCS64 counterpart of the SysV one:
//   vmctx       r14 -> x19 (callee-saved, saved at [x29-8])
//   frame base  rbp -> x29 (locals at [x29-16-idx*8], as on x86_64)
//   accumulator rax -> x0
//   operand     rcx -> x1
// Parameters follow AAPCS64: integers in X1..X7, floats in D0..D7
// (the two sequences advance independently), the rest on the caller's
// stack at [x29+16+k*8]. Results leave in X0 and, for float results,
// also in D0/S0, so both the integer invoke path and typed native
// callers read the right register.
//
// Instruction words come from the JIT's pure Arm64Encoder wherever it
// has a typed method. The words it has no method for (patchable
// branches, scalar FP ops, conversions, sign-extended loads) are
// assembled here from the ARM ARM encodings; every such word was
// verified before use by decoding it with Capstone, the independent
// check the house applies to hand-built bytes. Stack arithmetic never
// uses the shifted-register ADD/SUB forms (register 31 reads as XZR
// there, not SP); SP is reset from X29 with the extended form, as in
// the encoder's own prologue.
//
// Scope: the full scalar opcode surface -- integer and float
// arithmetic, comparisons, conversions (including the saturating
// truncations), sign extensions, memory with the x86_64 emitter's
// bounds checks, globals, select, structured control flow with the
// x86_64 emitter's patch model, and calls: local calls with an
// end-of-module BL patch and imported calls through the GOT at the
// end of the buffer (emit_arm64_calls.zig). thread.tls_base
// (0xFE 0x51) resolves through the context's runtime helper.
// v128 and the 0xFB/0xFD prefixes stay refused, as on x86_64.

pub const reg_acc: u5 = 0;
pub const reg_rhs: u5 = 1;
pub const reg_scr: u5 = 2;
pub const reg_vmctx: u5 = 19;
const reg_fp: u5 = 29;
const reg_sp: u5 = 31;
const reg_zero: u5 = 31;

pub const off_mem_base = @offsetOf(aot.VmContext, "memory_base");
pub const off_mem_size = @offsetOf(aot.VmContext, "memory_size");
pub const off_globals = @offsetOf(aot.VmContext, "globals");
pub const off_trap_oob = @offsetOf(aot.VmContext, "trap_oob_ptr");
pub const off_grow_fn = @offsetOf(aot.VmContext, "memory_grow_ptr");
pub const off_tls_base = @offsetOf(aot.VmContext, "tls_base_ptr");

pub fn emitPush(enc: *Arm64Encoder, reg: u5) !void {
    try enc.emitStpPreIndex(reg, reg_zero, reg_sp, -2); // STP reg, XZR, [SP, #-16]!
}

pub fn emitPop(enc: *Arm64Encoder, reg: u5) !void {
    try enc.emitLdpPostIndex(reg, reg_zero, reg_sp, 2); // LDP reg, XZR, [SP], #16
}

// Byte displacement of local idx from X29: the saved-vmctx slot sits
// at [X29-8] and locals follow below it, exactly as on x86_64.
fn localSlotDisp(idx: usize) !i64 {
    const byte_off = std.math.mul(usize, idx, 8) catch return error.TooManyLocals;
    const total_off = std.math.add(usize, 16, byte_off) catch return error.TooManyLocals;
    return -(std.math.cast(i64, total_off) orelse return error.TooManyLocals);
}

fn emitLoadLocal(enc: *Arm64Encoder, idx: usize) !void {
    try enc.emitLoadSignedOffset(reg_acc, reg_fp, try localSlotDisp(idx), true);
}

fn emitStoreLocal(enc: *Arm64Encoder, idx: usize) !void {
    try enc.emitStoreSignedOffset(reg_acc, reg_fp, try localSlotDisp(idx), true);
}

// Patchable branches: the rel32 model of the x86_64 emitter with the
// AArch64 immediate fields (B: imm26, B.cond/CBZ: imm19 in bits 23:5).
pub fn patchImm19(enc: *Arm64Encoder, pos: usize, target: usize) !void {
    const rel = @divExact(@as(i64, @intCast(target)) - @as(i64, @intCast(pos)), 4);
    const imm = std.math.cast(i32, rel) orelse return error.RelocationOverflow;
    if (imm < -(1 << 18) or imm >= (1 << 18)) return error.RelocationOverflow;
    const word = std.mem.readInt(u32, enc.code.items[pos..][0..4], .little);
    std.mem.writeInt(u32, enc.code.items[pos..][0..4], (word & 0xFF00_001F) | ((@as(u32, @bitCast(imm)) & 0x7FFFF) << 5), .little);
}

pub fn patchB26(enc: *Arm64Encoder, pos: usize, target: usize) !void {
    const rel = @divExact(@as(i64, @intCast(target)) - @as(i64, @intCast(pos)), 4);
    const imm = std.math.cast(i32, rel) orelse return error.RelocationOverflow;
    if (imm < -(1 << 25) or imm >= (1 << 25)) return error.RelocationOverflow;
    const word = std.mem.readInt(u32, enc.code.items[pos..][0..4], .little);
    std.mem.writeInt(u32, enc.code.items[pos..][0..4], (word & 0xFC00_0000) | (@as(u32, @bitCast(imm)) & 0x3FF_FFFF), .little);
}

pub fn emitB(enc: *Arm64Encoder) !usize {
    const pos = enc.code.items.len;
    try enc.emitWord(0x1400_0000);
    return pos;
}

pub fn emitBCond(enc: *Arm64Encoder, cond: u32) !usize {
    const pos = enc.code.items.len;
    try enc.emitWord(0x5400_0000 | cond);
    return pos;
}

pub fn emitCbz(enc: *Arm64Encoder, reg: u5, is64: bool) !usize {
    const pos = enc.code.items.len;
    try enc.emitWord((if (is64) @as(u32, 0xB400_0000) else 0x3400_0000) | @as(u32, reg));
    return pos;
}

// The trap sequence of the x86_64 emitter's emitTrapCall: call the
// VmContext trap handler with the VmContext as the only argument; it
// longjmps away, and the BRK is the backstop if it ever returned.
fn emitTrapCall(enc: *Arm64Encoder) !void {
    try enc.emitLdrOffset(16, reg_vmctx, off_trap_oob, true);
    try enc.emitMovReg(reg_acc, reg_vmctx, true);
    try enc.emitBlr(16);
    try enc.emitBrk(0);
}

// Emit a trap block at the current position, patch every recorded
// forward branch to it, then patch the skip branch past it.
pub fn emitTrapBlock(enc: *Arm64Encoder, patches: []const usize, skip_patch: usize) !void {
    const trap_pos = enc.code.items.len;
    for (patches) |p| try patchImm19(enc, p, trap_pos);
    try emitTrapCall(enc);
    try patchB26(enc, skip_patch, enc.code.items.len);
}

fn emitReturnEpilogue(enc: *Arm64Encoder, result: ?types.ValType) !void {
    if (result) |rt| {
        try emitPop(enc, reg_acc);
        switch (rt) {
            .f64 => try enc.emitWord(0x9E67_0000), // FMOV D0, X0
            .f32 => try enc.emitWord(0x1E27_0000), // FMOV S0, W0
            else => {},
        }
    } else {
        try enc.emitMovImm(reg_acc, 0, true);
    }
    // Restore the caller's X19 from its slot, then the encoder's
    // epilogue: MOV SP, X29; LDP X29, X30, [SP], #16; AUTIASP; RET.
    try enc.emitLoadSignedOffset(reg_vmctx, reg_fp, -8, true);
    try enc.emitEpilogAAPCS64();
}

// --- Control flow ---
// The frame and patch model of the x86_64 emitter: a branch unwinds
// the value stack to the target frame's entry depth plus its arity
// (results, or parameters for a loop), then jumps -- immediately for
// a loop header, through the frame's patch list for a block end.

const Frame = struct {
    kind: enum { block, loop, if_, else_ },
    header: usize = 0,
    entry_depth: usize = 0,
    params: usize = 0,
    results: usize = 0,
    end_patches: std.ArrayList(usize) = .empty,
};

fn readBlockArity(dec: *@import("../decoder.zig").Decoder, mod: *const module.Module, is_loop: bool) !struct { params: usize, results: usize } {
    const pos_before = dec.pos;
    const byte = try dec.readByte();
    if (byte == 0x40) return .{ .params = 0, .results = 0 };
    switch (byte) {
        0x7F, 0x7E, 0x7D, 0x7C, 0x7B, 0x70, 0x6F, 0x6E, 0x6D, 0x6C, 0x6B, 0x6A => return .{ .params = 0, .results = 1 },
        0x63, 0x64 => {
            _ = try dec.readVarInt(i64);
            return .{ .params = 0, .results = 1 };
        },
        else => {
            dec.pos = pos_before;
            const s33 = try dec.readVarInt(i64);
            if (s33 < 0 or @as(usize, @intCast(s33)) >= mod.types.len) return error.InvalidModule;
            const ct = mod.types[@intCast(s33)];
            if (ct.def != .func) return error.InvalidModule;
            const ft = ct.def.func;
            if (ft.results.len > 1 or (is_loop and ft.params.len > 1)) return error.Unsupported;
            return .{ .params = ft.params.len, .results = ft.results.len };
        },
    }
}

fn emitUnwind(enc: *Arm64Encoder, frame_size: usize, target: *const Frame) !void {
    const arity = if (target.kind == .loop) target.params else target.results;
    if (arity == 1) try emitPop(enc, reg_acc);
    const total = frame_size + target.entry_depth * 16;
    try enc.emitMovImm(16, @intCast(total), true);
    try enc.emitWord(0xCB30_63BF); // SUB SP, X29, X16
    if (arity == 1) try emitPush(enc, reg_acc);
}

fn isScalar(t: types.ValType) bool {
    return t == .i32 or t == .i64 or t == .f32 or t == .f64;
}

fn compileFunction(
    enc: *Arm64Encoder,
    allocator: std.mem.Allocator,
    mod: *const module.Module,
    func: module.FuncBody,
    fn_type: types.FuncType,
    imported_funcs: u32,
    call_patches: *std.ArrayList(calls.CallPatch),
    got_patches: *std.ArrayList(calls.GotPatch),
) !void {
    if (fn_type.results.len > 1) return error.Unsupported;
    const result_type: ?types.ValType = if (fn_type.results.len == 1) fn_type.results[0] else null;
    if (result_type) |rt| {
        if (!isScalar(rt)) return error.Unsupported;
    }
    for (fn_type.params) |ptype| {
        if (!isScalar(ptype)) return error.Unsupported;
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

    // Marshal parameters into local slots, AAPCS64 order: integer
    // parameters in X1..X7, float parameters in D0..D7 (independent
    // sequences), the rest on the caller's stack at [X29+16+k*8].
    var gp_reg: usize = 1;
    var fp_reg: usize = 0;
    var stack_idx: usize = 0;
    for (fn_type.params, 0..) |ptype, p_idx| {
        const disp = try localSlotDisp(p_idx);
        switch (ptype) {
            .i32, .i64 => {
                if (gp_reg <= 7) {
                    if (ptype == .i32) {
                        try enc.emitMovReg(16, @intCast(gp_reg), false);
                        try enc.emitStoreSignedOffset(16, reg_fp, disp, true);
                    } else {
                        try enc.emitStoreSignedOffset(@intCast(gp_reg), reg_fp, disp, true);
                    }
                    gp_reg += 1;
                } else {
                    const off = 16 + @as(i64, @intCast(stack_idx * 8));
                    try enc.emitLoadSignedOffset(reg_acc, reg_fp, off, true);
                    if (ptype == .i32) try enc.emitMovReg(reg_acc, reg_acc, false);
                    try emitStoreLocal(enc, p_idx);
                    stack_idx += 1;
                }
            },
            .f32, .f64 => {
                if (fp_reg <= 7) {
                    if (ptype == .f64) {
                        try enc.emitWord(0x9E66_0000 | (@as(u32, @intCast(fp_reg)) << 5) | 16); // FMOV X16, Dn
                    } else {
                        try enc.emitWord(0x1E26_0000 | (@as(u32, @intCast(fp_reg)) << 5) | 16); // FMOV W16, Sn
                    }
                    try enc.emitStoreSignedOffset(16, reg_fp, disp, true);
                    fp_reg += 1;
                } else {
                    const off = 16 + @as(i64, @intCast(stack_idx * 8));
                    try enc.emitLoadSignedOffset(reg_acc, reg_fp, off, ptype == .f64);
                    try emitStoreLocal(enc, p_idx);
                    stack_idx += 1;
                }
            },
            else => return error.Unsupported,
        }
    }

    // Zero-initialise the declared (non-parameter) locals.
    if (total_locals > fn_type.params.len) {
        try enc.emitMovImm(reg_acc, 0, true);
        for (fn_type.params.len..total_locals) |l_idx| {
            try emitStoreLocal(enc, l_idx);
        }
    }

    var frames = std.ArrayList(Frame).empty;
    defer {
        for (frames.items) |*f| f.end_patches.deinit(allocator);
        frames.deinit(allocator);
    }
    try frames.append(allocator, .{ .kind = .block, .results = fn_type.results.len });
    var op_depth: usize = 0;

    var dec = @import("../decoder.zig").Decoder.init(func.code);
    var saw_end = false;
    while (dec.pos < dec.data.len) {
        const opcode = try dec.readByte();
        switch (opcode) {
            0x00 => try emitTrapCall(enc), // unreachable
            0x01 => {}, // nop
            0x02, 0x03 => { // block / loop
                const is_loop = opcode == 0x03;
                const ar = try readBlockArity(&dec, mod, is_loop);
                const base_depth = if (op_depth >= ar.params) op_depth - ar.params else 0;
                try frames.append(allocator, .{
                    .kind = if (is_loop) .loop else .block,
                    .header = enc.code.items.len,
                    .entry_depth = base_depth,
                    .params = ar.params,
                    .results = ar.results,
                });
            },
            0x04 => { // if
                const ar = try readBlockArity(&dec, mod, false);
                try emitPop(enc, reg_acc);
                if (op_depth > 0) op_depth -= 1;
                const patch = try emitCbz(enc, reg_acc, true);
                const base_depth = if (op_depth >= ar.params) op_depth - ar.params else 0;
                try frames.append(allocator, .{
                    .kind = .if_,
                    .header = patch,
                    .entry_depth = base_depth,
                    .params = ar.params,
                    .results = ar.results,
                });
            },
            0x05 => { // else
                if (frames.items.len == 0) return error.InvalidModule;
                const top = &frames.items[frames.items.len - 1];
                if (top.kind != .if_) return error.InvalidModule;
                const jmp_patch = try emitB(enc);
                try patchImm19(enc, top.header, enc.code.items.len);
                top.header = jmp_patch;
                top.kind = .else_;
                op_depth = top.entry_depth + top.params;
            },
            0x0B => { // end
                if (frames.items.len == 0) return error.InvalidModule;
                var popped = frames.pop().?;
                if (popped.kind == .if_) {
                    try patchImm19(enc, popped.header, enc.code.items.len);
                } else if (popped.kind == .else_) {
                    try patchB26(enc, popped.header, enc.code.items.len);
                }
                for (popped.end_patches.items) |p| try patchB26(enc, p, enc.code.items.len);
                popped.end_patches.deinit(allocator);
                op_depth = popped.entry_depth + popped.results;
                if (frames.items.len == 0) {
                    try emitReturnEpilogue(enc, result_type);
                    saw_end = true;
                    break;
                }
            },
            0x0C, 0x0D => { // br / br_if
                const depth = try dec.readVarUint(u32);
                if (depth >= frames.items.len) return error.InvalidBranchDepth;
                const target = &frames.items[frames.items.len - 1 - depth];
                var skip_patch: ?usize = null;
                if (opcode == 0x0D) {
                    try emitPop(enc, reg_acc);
                    if (op_depth > 0) op_depth -= 1;
                    skip_patch = try emitCbz(enc, reg_acc, true);
                }
                try emitUnwind(enc, frame_size, target);
                const patch_pos = try emitB(enc);
                if (target.kind == .loop) {
                    try patchB26(enc, patch_pos, target.header);
                } else {
                    try target.end_patches.append(allocator, patch_pos);
                }
                if (skip_patch) |sp| try patchImm19(enc, sp, enc.code.items.len);
            },
            0x0F => try emitReturnEpilogue(enc, result_type), // return
            0x10 => { // call
                const func_idx = try dec.readVarUint(u32);
                const info = try calls.emitCall(enc, allocator, mod, func_idx, imported_funcs, call_patches, got_patches);
                if (op_depth >= info.params) op_depth -= info.params else op_depth = 0;
                if (info.result != null) op_depth += 1;
            },
            0x1A => { // drop
                try emitPop(enc, reg_zero);
                if (op_depth > 0) op_depth -= 1;
            },
            0x1B, 0x1C => { // select / select (typed)
                if (opcode == 0x1C) {
                    const count = try dec.readVarUint(u32);
                    if (count != 1) return error.Unsupported;
                    _ = try dec.readByte();
                }
                try emitPop(enc, reg_scr); // condition
                try emitPop(enc, reg_rhs); // value if false
                try emitPop(enc, reg_acc); // value if true
                try enc.emitWord(0x7100_001F | (@as(u32, reg_scr) << 5)); // CMP Wscr, #0
                try enc.emitWord(0x9A81_1000 | (@as(u32, reg_rhs) << 16) | (@as(u32, reg_acc) << 5) | reg_acc); // CSEL acc, acc, rhs, NE
                try emitPush(enc, reg_acc);
                if (op_depth >= 2) op_depth -= 2 else op_depth = 0;
            },
            0x20 => { // local.get
                const idx = try dec.readVarUint(u32);
                if (idx >= total_locals) return error.InvalidLocalIndex;
                try emitLoadLocal(enc, idx);
                try emitPush(enc, reg_acc);
                op_depth += 1;
            },
            0x21 => { // local.set
                const idx = try dec.readVarUint(u32);
                if (idx >= total_locals) return error.InvalidLocalIndex;
                try emitPop(enc, reg_acc);
                try emitStoreLocal(enc, idx);
                if (op_depth > 0) op_depth -= 1;
            },
            0x22 => { // local.tee
                const idx = try dec.readVarUint(u32);
                if (idx >= total_locals) return error.InvalidLocalIndex;
                try enc.emitLdrOffset(reg_acc, reg_sp, 0, true);
                try emitStoreLocal(enc, idx);
            },
            0x23 => { // global.get
                const idx = try dec.readVarUint(u32);
                try ops.emitGlobalGet(enc, mod, idx);
                op_depth += 1;
            },
            0x24 => { // global.set
                const idx = try dec.readVarUint(u32);
                try ops.emitGlobalSet(enc, mod, idx);
                if (op_depth > 0) op_depth -= 1;
            },
            0xFE => { // threads prefix: only thread.tls_base
                const sub = try dec.readVarUint(u32);
                if (sub != 0x51 or mod.memories.len == 0) return error.UnsupportedOpcode;
                try ops.emitTlsBase(enc);
                op_depth += 1;
            },
            0x28, 0x29, 0x2A, 0x2B, 0x2C, 0x2D, 0x2E, 0x2F, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35 => {
                _ = try dec.readVarUint(u32);
                const offset = try dec.readVarUint(u32);
                try ops.emitLoad(enc, opcode, offset);
            },
            0x36, 0x37, 0x38, 0x39, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E => {
                _ = try dec.readVarUint(u32);
                const offset = try dec.readVarUint(u32);
                try ops.emitStore(enc, opcode, offset);
                if (op_depth >= 2) op_depth -= 2 else op_depth = 0;
            },
            0x3F => { // memory.size
                _ = try dec.readByte();
                try ops.emitMemorySize(enc);
                op_depth += 1;
            },
            0x40 => { // memory.grow
                _ = try dec.readByte();
                try ops.emitMemoryGrow(enc);
            },
            0x41 => { // i32.const (slot holds the sign-extended value)
                const val = try dec.readVarInt(i32);
                try enc.emitMovImm(reg_acc, @as(i64, val), true);
                try emitPush(enc, reg_acc);
                op_depth += 1;
            },
            0x42 => { // i64.const
                const val = try dec.readVarInt(i64);
                try enc.emitMovImm(reg_acc, val, true);
                try emitPush(enc, reg_acc);
                op_depth += 1;
            },
            0x43 => { // f32.const
                const raw = try dec.readBytes(4);
                const bits = std.mem.readInt(u32, raw[0..4], .little);
                try enc.emitMovImm(reg_acc, bits, false);
                try emitPush(enc, reg_acc);
                op_depth += 1;
            },
            0x44 => { // f64.const
                const raw = try dec.readBytes(8);
                const bits = std.mem.readInt(u64, raw[0..8], .little);
                try enc.emitMovImm(reg_acc, @as(i64, @bitCast(bits)), true);
                try emitPush(enc, reg_acc);
                op_depth += 1;
            },
            0x45 => try ops.emitEqz(enc, false),
            0x46 => try ops.emitIntCmp(enc, 0, false),
            0x47 => try ops.emitIntCmp(enc, 1, false),
            0x48 => try ops.emitIntCmp(enc, 11, false),
            0x49 => try ops.emitIntCmp(enc, 3, false),
            0x4A => try ops.emitIntCmp(enc, 12, false),
            0x4B => try ops.emitIntCmp(enc, 8, false),
            0x4C => try ops.emitIntCmp(enc, 13, false),
            0x4D => try ops.emitIntCmp(enc, 9, false),
            0x4E => try ops.emitIntCmp(enc, 10, false),
            0x4F => try ops.emitIntCmp(enc, 2, false),
            0x50 => try ops.emitEqz(enc, true),
            0x51 => try ops.emitIntCmp(enc, 0, true),
            0x52 => try ops.emitIntCmp(enc, 1, true),
            0x53 => try ops.emitIntCmp(enc, 11, true),
            0x54 => try ops.emitIntCmp(enc, 3, true),
            0x55 => try ops.emitIntCmp(enc, 12, true),
            0x56 => try ops.emitIntCmp(enc, 8, true),
            0x57 => try ops.emitIntCmp(enc, 13, true),
            0x58 => try ops.emitIntCmp(enc, 9, true),
            0x59 => try ops.emitIntCmp(enc, 10, true),
            0x5A => try ops.emitIntCmp(enc, 2, true),
            0x5B => try ops.emitFpCmp(enc, 0, false),
            0x5C => try ops.emitFpCmp(enc, 1, false),
            0x5D => try ops.emitFpCmp(enc, 4, false),
            0x5E => try ops.emitFpCmp(enc, 12, false),
            0x5F => try ops.emitFpCmp(enc, 9, false),
            0x60 => try ops.emitFpCmp(enc, 10, false),
            0x61 => try ops.emitFpCmp(enc, 0, true),
            0x62 => try ops.emitFpCmp(enc, 1, true),
            0x63 => try ops.emitFpCmp(enc, 4, true),
            0x64 => try ops.emitFpCmp(enc, 12, true),
            0x65 => try ops.emitFpCmp(enc, 9, true),
            0x66 => try ops.emitFpCmp(enc, 10, true),
            0x67, 0x68, 0x69 => try ops.emitIntUnOp(enc, opcode, false),
            0x6A => try ops.emitIntBinOp(enc, .add, false),
            0x6B => try ops.emitIntBinOp(enc, .sub, false),
            0x6C => try ops.emitIntBinOp(enc, .mul, false),
            0x6D => try ops.emitDivRem(enc, .div_s, false),
            0x6E => try ops.emitDivRem(enc, .div_u, false),
            0x6F => try ops.emitDivRem(enc, .rem_s, false),
            0x70 => try ops.emitDivRem(enc, .rem_u, false),
            0x71 => try ops.emitIntBinOp(enc, .and_, false),
            0x72 => try ops.emitIntBinOp(enc, .or_, false),
            0x73 => try ops.emitIntBinOp(enc, .xor, false),
            0x74 => try ops.emitIntBinOp(enc, .shl, false),
            0x75 => try ops.emitIntBinOp(enc, .shr_s, false),
            0x76 => try ops.emitIntBinOp(enc, .shr_u, false),
            0x77 => try ops.emitIntBinOp(enc, .rotl, false),
            0x78 => try ops.emitIntBinOp(enc, .rotr, false),
            0x79, 0x7A, 0x7B => try ops.emitIntUnOp(enc, opcode, true),
            0x7C => try ops.emitIntBinOp(enc, .add, true),
            0x7D => try ops.emitIntBinOp(enc, .sub, true),
            0x7E => try ops.emitIntBinOp(enc, .mul, true),
            0x7F => try ops.emitDivRem(enc, .div_s, true),
            0x80 => try ops.emitDivRem(enc, .div_u, true),
            0x81 => try ops.emitDivRem(enc, .rem_s, true),
            0x82 => try ops.emitDivRem(enc, .rem_u, true),
            0x83 => try ops.emitIntBinOp(enc, .and_, true),
            0x84 => try ops.emitIntBinOp(enc, .or_, true),
            0x85 => try ops.emitIntBinOp(enc, .xor, true),
            0x86 => try ops.emitIntBinOp(enc, .shl, true),
            0x87 => try ops.emitIntBinOp(enc, .shr_s, true),
            0x88 => try ops.emitIntBinOp(enc, .shr_u, true),
            0x89 => try ops.emitIntBinOp(enc, .rotl, true),
            0x8A => try ops.emitIntBinOp(enc, .rotr, true),
            0x8B => try ops.emitFpUnOp(enc, .abs, false),
            0x8C => try ops.emitFpUnOp(enc, .neg, false),
            0x8D => try ops.emitFpUnOp(enc, .ceil, false),
            0x8E => try ops.emitFpUnOp(enc, .floor, false),
            0x8F => try ops.emitFpUnOp(enc, .trunc, false),
            0x90 => try ops.emitFpUnOp(enc, .nearest, false),
            0x91 => try ops.emitFpUnOp(enc, .sqrt, false),
            0x92 => try ops.emitFpBinOp(enc, .add, false),
            0x93 => try ops.emitFpBinOp(enc, .sub, false),
            0x94 => try ops.emitFpBinOp(enc, .mul, false),
            0x95 => try ops.emitFpBinOp(enc, .div, false),
            0x96 => try ops.emitFpBinOp(enc, .min, false),
            0x97 => try ops.emitFpBinOp(enc, .max, false),
            0x98 => try ops.emitCopysign(enc, false),
            0x99 => try ops.emitFpUnOp(enc, .abs, true),
            0x9A => try ops.emitFpUnOp(enc, .neg, true),
            0x9B => try ops.emitFpUnOp(enc, .ceil, true),
            0x9C => try ops.emitFpUnOp(enc, .floor, true),
            0x9D => try ops.emitFpUnOp(enc, .trunc, true),
            0x9E => try ops.emitFpUnOp(enc, .nearest, true),
            0x9F => try ops.emitFpUnOp(enc, .sqrt, true),
            0xA0 => try ops.emitFpBinOp(enc, .add, true),
            0xA1 => try ops.emitFpBinOp(enc, .sub, true),
            0xA2 => try ops.emitFpBinOp(enc, .mul, true),
            0xA3 => try ops.emitFpBinOp(enc, .div, true),
            0xA4 => try ops.emitFpBinOp(enc, .min, true),
            0xA5 => try ops.emitFpBinOp(enc, .max, true),
            0xA6 => try ops.emitCopysign(enc, true),
            0xA7 => { // i32.wrap_i64
                try emitPop(enc, reg_acc);
                try enc.emitMovReg(reg_acc, reg_acc, false);
                try emitPush(enc, reg_acc);
            },
            0xA8 => try ops.emitTrunc(enc, false, false, true),
            0xA9 => try ops.emitTrunc(enc, false, false, false),
            0xAA => try ops.emitTrunc(enc, false, true, true),
            0xAB => try ops.emitTrunc(enc, false, true, false),
            0xAC => { // i64.extend_i32_s
                try emitPop(enc, reg_acc);
                try enc.emitWord(0x9340_7C00); // SXTW X0, W0
                try emitPush(enc, reg_acc);
            },
            0xAD => { // i64.extend_i32_u
                try emitPop(enc, reg_acc);
                try enc.emitMovReg(reg_acc, reg_acc, false);
                try emitPush(enc, reg_acc);
            },
            0xAE => try ops.emitTrunc(enc, true, false, true),
            0xAF => try ops.emitTrunc(enc, true, false, false),
            0xB0 => try ops.emitTrunc(enc, true, true, true),
            0xB1 => try ops.emitTrunc(enc, true, true, false),
            0xB2 => try ops.emitConvert(enc, false, false, true),
            0xB3 => try ops.emitConvert(enc, false, false, false),
            0xB4 => try ops.emitConvert(enc, false, true, true),
            0xB5 => try ops.emitConvert(enc, false, true, false),
            0xB6 => try ops.emitDemote(enc),
            0xB7 => try ops.emitConvert(enc, true, false, true),
            0xB8 => try ops.emitConvert(enc, true, false, false),
            0xB9 => try ops.emitConvert(enc, true, true, true),
            0xBA => try ops.emitConvert(enc, true, true, false),
            0xBB => try ops.emitPromote(enc),
            0xBC, 0xBD, 0xBE, 0xBF => {}, // reinterpret: the slot already holds the bits
            0xC0, 0xC1, 0xC2, 0xC3, 0xC4 => try ops.emitSignExtend(enc, opcode),
            0xFC => { // misc prefix: only the saturating truncations
                const sub = try dec.readVarUint(u32);
                switch (sub) {
                    0 => try ops.emitTruncSat(enc, false, false, true),
                    1 => try ops.emitTruncSat(enc, false, false, false),
                    2 => try ops.emitTruncSat(enc, false, true, true),
                    3 => try ops.emitTruncSat(enc, false, true, false),
                    4 => try ops.emitTruncSat(enc, true, false, true),
                    5 => try ops.emitTruncSat(enc, true, false, false),
                    6 => try ops.emitTruncSat(enc, true, true, true),
                    7 => try ops.emitTruncSat(enc, true, true, false),
                    else => return error.Unsupported,
                }
            },
            // br_table (0x0E), call_indirect (0x11) and the
            // tail-call opcodes (0x12, 0x13) stay refused, as on
            // x86_64; SIMD (0xFD) and GC (0xFB) prefixes likewise.
            0x0E, 0x11, 0x12, 0x13, 0xFB, 0xFD => return error.Unsupported,
            else => return error.UnsupportedOpcode,
        }
        // Stack-depth bookkeeping for the binary operators (the
        // unary and nullary cases above already account for
        // themselves or are net-zero).
        switch (opcode) {
            0x46...0x4F, 0x51...0x5A, 0x5B...0x66, 0x6A...0x70, 0x71...0x78, 0x7C...0x82, 0x83...0x8A, 0x92...0x98, 0xA0...0xA6 => {
                if (op_depth > 0) op_depth -= 1;
            },
            else => {},
        }
    }
    if (!saw_end) return error.InvalidModule;
    if (dec.pos != dec.data.len) return error.InvalidModule;
}

pub const CompiledArm64Code = struct {
    code: []u8,
    function_offsets: []usize,
    imported_funcs: u32,
    got_offset: usize,

    pub fn deinit(self: *CompiledArm64Code, allocator: std.mem.Allocator) void {
        allocator.free(self.code);
        allocator.free(self.function_offsets);
        self.* = undefined;
    }
};

/// Emits position-independent AAPCS64 machine code without mapping executable
/// memory, allowing non-AArch64 hosts to package real `elf-arm64` artifacts.
pub fn compileModuleCode(allocator: std.mem.Allocator, mod: *const module.Module) !CompiledArm64Code {
    var imported_funcs: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .func) imported_funcs += 1;
    }

    var enc = Arm64Encoder.init(allocator);
    defer enc.deinit();

    var func_offsets = std.ArrayList(usize).empty;
    errdefer func_offsets.deinit(allocator);

    var call_patches = std.ArrayList(calls.CallPatch).empty;
    defer call_patches.deinit(allocator);
    var got_patches = std.ArrayList(calls.GotPatch).empty;
    defer got_patches.deinit(allocator);

    for (mod.codes, 0..) |func, code_idx| {
        if (code_idx >= mod.functions.len) return error.InvalidModule;
        const fn_type_idx = mod.functions[code_idx];
        if (fn_type_idx >= mod.types.len or mod.types[fn_type_idx].def != .func) return error.InvalidModule;
        const fn_type = mod.types[fn_type_idx].def.func;

        try func_offsets.append(allocator, enc.code.items.len);
        try compileFunction(&enc, allocator, mod, func, fn_type, imported_funcs, &call_patches, &got_patches);
    }

    for (call_patches.items) |patch| {
        if (patch.target_func_idx < imported_funcs) return error.InvalidFunctionIndex;
        const local_idx = patch.target_func_idx - imported_funcs;
        if (local_idx >= func_offsets.items.len) return error.InvalidFunctionIndex;
        try patchB26(&enc, patch.patch_pos, func_offsets.items[local_idx]);
    }

    const got_offset = std.mem.alignForward(usize, enc.code.items.len, 16);
    for (got_patches.items) |patch| {
        try calls.applyGotPatch(&enc, patch, got_offset);
    }

    const machine_code = try enc.code.toOwnedSlice();
    errdefer allocator.free(machine_code);

    return .{
        .code = machine_code,
        .function_offsets = try func_offsets.toOwnedSlice(allocator),
        .imported_funcs = imported_funcs,
        .got_offset = got_offset,
    };
}

pub fn compileModule(allocator: std.mem.Allocator, mod: *const module.Module) !AotInstance {
    const compiled = try compileModuleCode(allocator, mod);
    defer allocator.free(compiled.code);
    errdefer allocator.free(compiled.function_offsets);

    const code_len = compiled.code.len;
    const got_size = compiled.imported_funcs * @sizeOf(usize);
    const got_offset = compiled.got_offset;
    const padding = got_offset - code_len;

    const total_size = @max(@as(usize, 1), got_offset + got_size);
    var exec_mem = try ExecutableMemory.init(allocator, total_size);
    errdefer exec_mem.deinit();
    if (code_len > 0) {
        @memcpy(exec_mem.ptr[0..code_len], compiled.code);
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
        .function_offsets = compiled.function_offsets,
        .allocator = allocator,
        .got_offset = got_offset,
        .imported_funcs = compiled.imported_funcs,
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
            .tls_base_ptr = aot.aotTlsBaseRuntimeHelper,
            .memory_max_pages = 65536,
        },
        .module = mod,
    };
}
