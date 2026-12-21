//! Call emission for the AOT AArch64 backend: argument marshalling
//! from the value stack into AAPCS64 locations, local calls (BL with
//! an end-of-module patch) and imported calls (the GOT slot at the
//! end of the code buffer, reached with ADRP+LDR and called with
//! BLR). Split from emit_arm64.zig for the per-file line ceiling,
//! mirroring how the x86_64 backend keeps its call marshalling in
//! emit_ops.zig beside compiler.zig. The sequence mirrors
//! emitPrepareCallArgs/emitRestoreRspAfterCall: the post-pop stack
//! pointer is saved in the outgoing frame and restored after the
//! call, so the value stack below the arguments is untouched.
//!
//! Locations follow AAPCS64 with independent integer and float
//! sequences. A local (internal) call passes the VmContext in X0 --
//! the callee's prologue pins it in X19 -- so its integer sequence
//! starts at X1; an imported function is a plain C callee, so its
//! integer sequence starts at X0, exactly as the x86_64 emitter
//! distinguishes the two cases. Arguments that run out of registers
//! go to the outgoing area in parameter order. Hand-built words are
//! assembled from the ARM ARM encodings and were verified by
//! Capstone disassembly before use.

const std = @import("std");
const core = @import("emit_arm64.zig");
const module = @import("../module.zig");
const types = @import("../types.zig");

const Arm64Encoder = core.Arm64Encoder;
const reg_acc = core.reg_acc;
const reg_vmctx = core.reg_vmctx;
const emitPush = core.emitPush;

// X16 holds the value-stack pointer on entry to the call sequence
// (the source of every argument load); X17 is the scratch for float
// loads, the saved-pointer computation and the GOT slot address.
const reg_src: u5 = 16;
const reg_tmp: u5 = 17;
const reg_sp: u5 = 31;

pub const CallPatch = struct {
    patch_pos: usize,
    target_func_idx: u32,
};

pub const GotPatch = struct {
    page_pos: usize,
    ldr_pos: usize,
    import_idx: u32,
};

const ArgLoc = union(enum) {
    gp: u5,
    fp: u5,
    stack: u32,
};

pub const CallInfo = struct {
    params: usize,
    result: ?types.ValType,
};

fn calleeType(mod: *const module.Module, func_idx: u32, imported_funcs: u32) !types.FuncType {
    if (func_idx < imported_funcs) {
        var idx: u32 = 0;
        for (mod.imports) |imp| {
            if (imp.desc == .func) {
                if (idx == func_idx) {
                    const type_idx = imp.desc.func;
                    if (type_idx >= mod.types.len or mod.types[type_idx].def != .func) {
                        return error.InvalidModule;
                    }
                    return mod.types[type_idx].def.func;
                }
                idx += 1;
            }
        }
        return error.InvalidModule;
    }
    const local_idx = func_idx - imported_funcs;
    if (local_idx >= mod.functions.len) return error.InvalidFunctionIndex;
    const type_idx = mod.functions[local_idx];
    if (type_idx >= mod.types.len or mod.types[type_idx].def != .func) return error.InvalidModule;
    return mod.types[type_idx].def.func;
}

/// Patch an ADRP+LDR pair recorded by emitCall so it loads the GOT
/// slot of `patch.import_idx`, once the module's GOT offset is known.
pub fn applyGotPatch(enc: *Arm64Encoder, patch: GotPatch, got_offset: usize) !void {
    const slot = got_offset + @as(usize, patch.import_idx) * @sizeOf(usize);
    const pc_page = patch.page_pos & ~@as(usize, 0xFFF);
    const slot_page = slot & ~@as(usize, 0xFFF);
    const page_diff = @as(i64, @intCast(slot_page)) - @as(i64, @intCast(pc_page));
    const imm21 = @divExact(page_diff, 4096);
    if (imm21 < -(1 << 20) or imm21 >= (1 << 20)) return error.RelocationOverflow;
    const imm: u32 = @bitCast(@as(i32, @intCast(imm21)));
    const page_insn: u32 = 0x9000_0000 | ((imm & 0x3) << 29) | (((imm >> 2) & 0x7FFFF) << 5) | reg_tmp;
    std.mem.writeInt(u32, enc.code.items[patch.page_pos..][0..4], page_insn, .little);
    const ldr: u32 = 0xF940_0000 | ((@as(u32, @intCast(slot & 0xFFF)) / 8) << 10) | (@as(u32, reg_tmp) << 5) | reg_tmp;
    std.mem.writeInt(u32, enc.code.items[patch.ldr_pos..][0..4], ldr, .little);
}

/// Emit a call to `func_idx` (opcode 0x10): marshal the arguments
/// off the value stack, call, restore the stack pointer and push
/// the result. Patch records for the call target are appended to
/// the caller's lists and resolved at the end of the module.
pub fn emitCall(
    enc: *Arm64Encoder,
    allocator: std.mem.Allocator,
    mod: *const module.Module,
    func_idx: u32,
    imported_funcs: u32,
    call_patches: *std.ArrayList(CallPatch),
    got_patches: *std.ArrayList(GotPatch),
) !CallInfo {
    const is_internal = func_idx >= imported_funcs;
    const callee = try calleeType(mod, func_idx, imported_funcs);
    if (callee.results.len > 1) return error.Unsupported;
    const params = callee.params;

    var locs = try allocator.alloc(ArgLoc, params.len);
    defer allocator.free(locs);
    var gp_next: usize = if (is_internal) 1 else 0;
    var fp_next: usize = 0;
    var stack_slots: u32 = 0;
    for (params, 0..) |pt, i| {
        if (pt == .f32 or pt == .f64) {
            if (fp_next < 8) {
                locs[i] = .{ .fp = @intCast(fp_next) };
                fp_next += 1;
            } else {
                locs[i] = .{ .stack = stack_slots };
                stack_slots += 1;
            }
        } else if (gp_next < 8) {
            locs[i] = .{ .gp = @intCast(gp_next) };
            gp_next += 1;
        } else {
            locs[i] = .{ .stack = stack_slots };
            stack_slots += 1;
        }
    }
    // One extra slot at the top of the outgoing frame saves the
    // post-pop stack pointer; the frame keeps SP 16-byte aligned.
    const frame_bytes = std.mem.alignForward(usize, (@as(usize, stack_slots) + 1) * 8, 16);
    const pop_bytes = params.len * 16;

    // MOV X16, SP: the argument sources are the topmost value slots,
    // argument i at [X16 + (n-1-i)*16], value in the low 8 bytes.
    try enc.emitWord(0x9100_03F0);

    // Register arguments first, while the stack is untouched.
    for (params, 0..) |pt, i| {
        const src_off: i64 = @intCast((params.len - 1 - i) * 16);
        switch (locs[i]) {
            .gp => |reg| try enc.emitLoadSignedOffset(reg, reg_src, src_off, true),
            .fp => |reg| {
                try enc.emitLoadSignedOffset(reg_tmp, reg_src, src_off, true);
                if (pt == .f64) {
                    try enc.emitWord(0x9E67_0000 | (@as(u32, reg_tmp) << 5) | @as(u32, reg)); // FMOV Dd, X17
                } else {
                    try enc.emitWord(0x1E27_0000 | (@as(u32, reg_tmp) << 5) | @as(u32, reg)); // FMOV Sd, W17
                }
            },
            .stack => {},
        }
    }

    // Save the post-pop stack pointer in the frame's top slot,
    // addressed from the unmoved stack pointer: [X16 - 8] is the
    // same address as [SP2 + frame_bytes - 8].
    if (pop_bytes <= 4095) {
        try enc.emitWord(0x9100_0000 | (@as(u32, @intCast(pop_bytes)) << 10) | (@as(u32, reg_src) << 5) | reg_tmp); // ADD X17, X16, #pop_bytes
    } else {
        try enc.emitMovImm(reg_tmp, @intCast(pop_bytes), true);
        try enc.emitAddReg(reg_tmp, reg_src, reg_tmp, true);
    }
    try enc.emitStoreSignedOffset(reg_tmp, reg_src, -8, true);

    // Stack arguments into the outgoing area, still addressed from
    // X16: slot k lands at [X16 - frame_bytes + k*8].
    for (params, 0..) |_, i| {
        switch (locs[i]) {
            .stack => |slot| {
                const src_off: i64 = @intCast((params.len - 1 - i) * 16);
                const dst_off = -@as(i64, @intCast(frame_bytes)) + @as(i64, @intCast(slot)) * 8;
                try enc.emitLoadSignedOffset(reg_tmp, reg_src, src_off, true);
                try enc.emitStoreSignedOffset(reg_tmp, reg_src, dst_off, true);
            },
            else => {},
        }
    }

    // Drop the stack to the outgoing frame base.
    if (frame_bytes <= 4095) {
        try enc.emitWord(0xD100_0000 | (@as(u32, @intCast(frame_bytes)) << 10) | (@as(u32, reg_sp) << 5) | reg_sp); // SUB SP, SP, #frame_bytes
    } else {
        try enc.emitMovImm(reg_tmp, @intCast(frame_bytes), true);
        try enc.emitWord(0xCB31_63FF); // SUB SP, SP, X17
    }

    if (is_internal) {
        try enc.emitMovReg(reg_acc, reg_vmctx, true); // MOV X0, X19 (vmctx)
        const patch_pos = enc.code.items.len;
        try enc.emitWord(0x9400_0000); // BL .
        try call_patches.append(allocator, .{ .patch_pos = patch_pos, .target_func_idx = func_idx });
    } else {
        const page_pos = enc.code.items.len;
        try enc.emitWord(0x9000_0000 | @as(u32, reg_tmp)); // ADRP X17, .
        const ldr_pos = enc.code.items.len;
        try enc.emitWord(0xF940_0000 | (@as(u32, reg_tmp) << 5) | @as(u32, reg_tmp)); // LDR X17, [X17]
        try enc.emitBlr(reg_tmp);
        try got_patches.append(allocator, .{ .page_pos = page_pos, .ldr_pos = ldr_pos, .import_idx = func_idx });
    }

    // Restore the post-pop stack pointer saved in the frame.
    try enc.emitLoadSignedOffset(reg_tmp, reg_sp, @intCast(frame_bytes - 8), true);
    try enc.emitWord(0x9100_023F); // MOV SP, X17

    if (callee.results.len > 0) {
        const rt = callee.results[0];
        if (rt == .f64) {
            try enc.emitWord(0x9E66_0000); // FMOV X0, D0
        } else if (rt == .f32) {
            try enc.emitWord(0x1E26_0000); // FMOV W0, S0
        }
        try emitPush(enc, reg_acc);
        return .{ .params = params.len, .result = rt };
    }
    return .{ .params = params.len, .result = null };
}
