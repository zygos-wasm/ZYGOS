//! refs.zig — CFG construction for the reference null family:
//! ref.null (0xD0), ref.is_null (0xD1), ref.as_non_null (0xD4),
//! br_on_null (0xD5) and br_on_non_null (0xD6), split out of
//! builder.zig by the funcref-convention wave (Unit 2), plus
//! ref.eq (0xD3), wired by the ref.eq wave. Before this file the
//! opcodes had no CFG case, so any function containing one failed
//! CFG construction and ran only in the interpreter.
//!
//! The null raw each opcode consumes is the canonical convention
//! fixed by dispatcher/value_conv.zig (Unit 1 of the same front):
//! a funcref raw is the store address with -1 for null (address 0 is
//! a valid funcref); an externref raw is the id with -1 for null
//! (id 0 is valid); a heap reference raw is the object pointer with
//! 0 for null; an i31ref has no null (its raw is the value itself,
//! always >= 0, so the -1 sentinel below can never match it). This
//! file consumes that convention; it does not redefine it.
//!
//! ref.is_null, ref.as_non_null and the two conditional branches
//! need the sentinel of the value they test, and the CFG does not
//! record a reliable type per vreg outside OSR capture
//! (ControlFlowGraph.getVregType falls back to i32), so the sentinel
//! is recovered from the instruction that defined the vreg
//! (classifyRef). A value whose producer cannot be classified makes
//! the opcode unsupported, which skips JIT compilation of the
//! function exactly as before this file existed.

const std = @import("std");
const types = @import("../../types.zig");
const module_pkg = @import("../../module.zig");
const decoder_pkg = @import("../../decoder.zig");
const ir = @import("../ir.zig");
const blocks = @import("blocks.zig");

const FuncType = types.FuncType;
const Module = module_pkg.Module;
const FuncBody = module_pkg.FuncBody;
const Decoder = decoder_pkg.Decoder;
const ControlFlowGraph = ir.ControlFlowGraph;
const ArrayList = ir.ArrayList;
const ControlEntry = blocks.ControlEntry;
const IrOtherTag = @import("../selector/mach.zig").IrOtherTag;

/// The null data of one reference class: the raw a ref.null of the
/// class pushes, and the raw the null tests compare against. The two
/// differ only for i31ref, which has no null: ref.null pushes its
/// zero value, and the -1 sentinel is unrepresentable as an i31 raw,
/// so every null test on an i31 value is exact (never null).
const RefKind = struct {
    null_raw: i64,
    sentinel: i64,
    val_type: types.ValType,
};

fn kindOfValType(vt: types.ValType) ?RefKind {
    return switch (vt) {
        .funcref => .{ .null_raw = -1, .sentinel = -1, .val_type = .funcref },
        .externref => .{ .null_raw = -1, .sentinel = -1, .val_type = .externref },
        .anyref => .{ .null_raw = 0, .sentinel = 0, .val_type = .anyref },
        .eqref => .{ .null_raw = 0, .sentinel = 0, .val_type = .eqref },
        .i31ref => .{ .null_raw = 0, .sentinel = -1, .val_type = .i31ref },
        .structref => .{ .null_raw = 0, .sentinel = 0, .val_type = .structref },
        .arrayref => .{ .null_raw = 0, .sentinel = 0, .val_type = .arrayref },
        .contref => .{ .null_raw = 0, .sentinel = 0, .val_type = .contref },
        else => null,
    };
}

fn kindOfAbstractByte(byte: u32) ?RefKind {
    const vt: types.ValType = switch (byte) {
        0x70 => .funcref,
        0x6F => .externref,
        0x6E => .anyref,
        0x6D => .eqref,
        0x6C => .i31ref,
        0x6B => .structref,
        0x6A => .arrayref,
        0x69 => .anyref,
        0x68 => .contref,
        // The bottom heap types classify with the class of their own
        // hierarchy, like 0x69 above: none with any, noextern with
        // extern, nofunc with func, noexn with any (the exn class).
        0x71 => .anyref,
        0x72 => .externref,
        0x73 => .funcref,
        0x74 => .anyref,
        else => return null,
    };
    return kindOfValType(vt);
}

fn kindOfTypeIndex(cfg: *const ControlFlowGraph, type_idx: u32) ?RefKind {
    const mod = cfg.module orelse return null;
    if (type_idx >= mod.types.len) return null;
    const def = mod.types[type_idx].def;
    if (def == .func) return kindOfValType(.funcref);
    if (def == .struct_type) return kindOfValType(.structref);
    if (def == .array) return kindOfValType(.arrayref);
    return null;
}

/// Reads the heap type operand of ref.null and resolves it to the
/// class data of the null it pushes. The operand is an s33: a
/// negative value encodes an abstract heap type in its low 7 bits
/// (mirroring primitives.readHeapTypeEx), a non-negative value is a
/// type index into the module, resolved through cfg.module because
/// the CFG decoder carries no type table of its own.
fn readNullKind(cfg: *const ControlFlowGraph, dec: *Decoder) !RefKind {
    const raw = try dec.readVarInt(i64);
    if (raw < 0) {
        const byte: u32 = @intCast(@as(u64, @bitCast(raw)) & 0x7F);
        return kindOfAbstractByte(byte) orelse error.UnsupportedOpcode;
    }
    if (raw > std.math.maxInt(u32)) return error.UnsupportedOpcode;
    return kindOfTypeIndex(cfg, @intCast(raw)) orelse error.UnsupportedOpcode;
}

fn localValType(func_type: FuncType, code: FuncBody, idx: u32) types.ValType {
    if (idx < func_type.params.len) return func_type.params[idx];
    var rem: u32 = idx - @as(u32, @intCast(func_type.params.len));
    for (code.locals) |loc| {
        if (rem < loc.count) return loc.type;
        rem -= loc.count;
    }
    return .i32;
}

fn globalValType(module: ?*const Module, idx: u32) types.ValType {
    const mod = module orelse return .i32;
    var imp_globals: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .global) {
            if (imp_globals == idx) return imp.desc.global.val_type;
            imp_globals += 1;
        }
    }
    if (idx >= imp_globals) {
        const local_idx = idx - imp_globals;
        if (local_idx < mod.globals.len) return mod.globals[local_idx].type.val_type;
    }
    return .i32;
}

fn storageToValType(st: types.StorageType) types.ValType {
    return switch (st) {
        .val => |vt| vt,
        .i8, .i16 => .i32,
    };
}

fn resolveCallSigByFuncIdx(mod: *const Module, func_idx: u32) ?FuncType {
    var func_import_count: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .func) {
            if (func_import_count == func_idx) {
                const type_idx = imp.desc.func;
                if (type_idx < mod.types.len and mod.types[type_idx].def == .func) {
                    return mod.types[type_idx].def.func;
                }
                return null;
            }
            func_import_count += 1;
        }
    }
    if (func_idx >= func_import_count) {
        const local_idx = func_idx - func_import_count;
        if (local_idx < mod.functions.len) {
            const type_idx = mod.functions[local_idx];
            if (type_idx < mod.types.len and mod.types[type_idx].def == .func) {
                return mod.types[type_idx].def.func;
            }
        }
    }
    return null;
}

fn resolveCallSigByTypeIdx(mod: *const Module, type_idx: u32) ?FuncType {
    if (type_idx >= mod.types.len) return null;
    const def = mod.types[type_idx].def;
    if (def == .func) return def.func;
    return null;
}

fn operandVreg(op: ir.IrOperand) ?u16 {
    return switch (op) {
        .vreg => |v| v,
        else => null,
    };
}

/// Recovers the reference class of the value in `vreg` from the
/// instruction that defined it. Vregs are allocated monotonically
/// and never reused during CFG construction, so the last instruction
/// (in block order) whose dst is `vreg` is its definition.
fn classifyRef(cfg: *const ControlFlowGraph, func_type: FuncType, code: FuncBody, vreg: u16, depth: u8) ?RefKind {
    if (depth > 16) return null;
    var bi = cfg.blocks.items.len;
    while (bi > 0) {
        bi -= 1;
        const instrs = cfg.blocks.items[bi].instructions.items;
        var ii = instrs.len;
        while (ii > 0) {
            ii -= 1;
            const ins = &instrs[ii];
            if (operandVreg(ins.dst)) |dv| {
                if (dv == vreg) return classifyDef(cfg, func_type, code, ins, depth);
            }
        }
    }
    return null;
}

/// The static class of a ref_test / ref_cast operand, for the
/// operand-class field of the instruction's extra word (the
/// ir.cast_operand_class_* values). Recovered with the same
/// classification the null tests use; a producer it cannot
/// classify yields null and the caller makes the opcode
/// unsupported, as the null family does. The heap class groups
/// the any-hierarchy kinds (anyref, eqref, structref, arrayref):
/// their raws share the GC object id form, and the helper
/// separates the values inside the class by the object lookup
/// and the raw readings written in cast_check.zig.
pub fn castOperandClass(cfg: *const ControlFlowGraph, func_type: FuncType, code: FuncBody, vreg: u16) ?u64 {
    const kind = classifyRef(cfg, func_type, code, vreg, 0) orelse return null;
    return switch (kind.val_type) {
        .funcref => ir.cast_operand_class_func,
        .externref => ir.cast_operand_class_extern,
        .i31ref => ir.cast_operand_class_i31,
        .contref => ir.cast_operand_class_cont,
        .anyref, .eqref, .structref, .arrayref => ir.cast_operand_class_heap,
        else => null,
    };
}

fn classifyDef(cfg: *const ControlFlowGraph, func_type: FuncType, code: FuncBody, ins: *const ir.IrInstr, depth: u8) ?RefKind {
    switch (ins.op) {
        .ref_null => {
            // The class tag travels in extra (see emitRefNull).
            if (ins.extra > 0xFF) return null;
            return kindOfValType(@as(types.ValType, @fromBackingInt(@intCast(@as(u8, @intCast(ins.extra))))));
        },
        // ref.func and table.get produce funcrefs by construction
        // (the builder itself types table.get results as funcref).
        .ref_func, .table_get => return kindOfValType(.funcref),
        .struct_new, .gc_struct_new => return kindOfValType(.structref),
        .array_new, .gc_array_new => return kindOfValType(.arrayref),
        .ref_as_non_null, .mov => {
            const src = operandVreg(ins.src1) orelse return null;
            return classifyRef(cfg, func_type, code, src, depth + 1);
        },
        .select => {
            const s1 = operandVreg(ins.src1) orelse return null;
            const s2 = operandVreg(ins.src2) orelse return null;
            const k1 = classifyRef(cfg, func_type, code, s1, depth + 1) orelse return null;
            const k2 = classifyRef(cfg, func_type, code, s2, depth + 1) orelse return null;
            if (k1.sentinel != k2.sentinel or k1.val_type != k2.val_type) return null;
            return k1;
        },
        .ref_cast => {
            // extra holds the cast target word (see ir.castTargetOf):
            // abstract targets carry the mark, so the two readings of
            // the same numeric value stay distinct.
            return switch (ir.castTargetOf(ins.extra)) {
                .abstract => |byte| kindOfAbstractByte(byte),
                .concrete => |idx| kindOfTypeIndex(cfg, idx),
            };
        },
        // A ref_test result is an i32, not a reference: there is no
        // class to recover from it, so classification declines here
        // by design rather than by omission.
        .ref_test => return null,
        .load_local => {
            return switch (ins.src1) {
                .local => |idx| kindOfValType(localValType(func_type, code, idx)),
                else => null,
            };
        },
        .global_get => {
            if (ins.extra > std.math.maxInt(u32)) return null;
            return kindOfValType(globalValType(cfg.module, @intCast(ins.extra)));
        },
        .call => {
            const mod = cfg.module orelse return null;
            if (ins.extra > std.math.maxInt(u32)) return null;
            const sig = resolveCallSigByFuncIdx(mod, @intCast(ins.extra)) orelse return null;
            if (sig.results.len == 0) return null;
            return kindOfValType(sig.results[0]);
        },
        .call_ref, .call_indirect => {
            const mod = cfg.module orelse return null;
            if (ins.extra > std.math.maxInt(u32)) return null;
            const sig = resolveCallSigByTypeIdx(mod, @intCast(ins.extra)) orelse return null;
            if (sig.results.len == 0) return null;
            return kindOfValType(sig.results[0]);
        },
        .struct_get, .gc_struct_get => {
            const mod = cfg.module orelse return null;
            const type_idx = ins.alignment & 0x3FFFFFFF;
            if (type_idx >= mod.types.len) return null;
            const def = mod.types[type_idx].def;
            if (def != .struct_type) return null;
            if (ins.extra >= def.struct_type.fields.len) return null;
            return kindOfValType(storageToValType(def.struct_type.fields[@intCast(ins.extra)].storage));
        },
        .array_get, .gc_array_get => {
            const mod = cfg.module orelse return null;
            if (ins.extra > std.math.maxInt(u32)) return null;
            const type_idx: u32 = @intCast(ins.extra);
            if (type_idx >= mod.types.len) return null;
            const def = mod.types[type_idx].def;
            if (def != .array) return null;
            return kindOfValType(storageToValType(def.array.element.storage));
        },
        .other => {
            // cont.new lowers to a tagged .other (emitWasmFxOp in
            // loops.zig); the value it defines is a contref. Every
            // other tagged .other stays unclassified.
            if (ins.alignment == IrOtherTag.wasmfx_cont_new) return kindOfValType(.contref);
            return null;
        },
        else => return null,
    }
}

fn emitConstI64(cfg: *ControlFlowGraph, bb: *ir.BasicBlock, val: i64) !u16 {
    const dst = try cfg.allocVreg();
    try bb.addInstr(.{
        .op = .const_i64,
        .dst = .{ .vreg = dst },
        .src1 = .{ .imm_i64 = val },
    });
    try cfg.setVregType(dst, .i64);
    return dst;
}

/// Emits the null test of `ref_vreg` under `kind` and returns the
/// i32 condition vreg (1 when null). Heap classes test against 0
/// with i64.eqz; the -1 classes compare against the sentinel
/// constant, so a valid 0 (a store address or an externref id) is
/// never mistaken for null.
fn emitNullTest(cfg: *ControlFlowGraph, bb: *ir.BasicBlock, ref_vreg: u16, kind: RefKind) !u16 {
    const dst = try cfg.allocVreg();
    if (kind.sentinel == 0) {
        try bb.addInstr(.{
            .op = .i64_eqz,
            .dst = .{ .vreg = dst },
            .src1 = .{ .vreg = ref_vreg },
        });
    } else {
        const sentinel_v = try emitConstI64(cfg, bb, kind.sentinel);
        try bb.addInstr(.{
            .op = .i64_eq,
            .dst = .{ .vreg = dst },
            .src1 = .{ .vreg = ref_vreg },
            .src2 = .{ .vreg = sentinel_v },
        });
    }
    try cfg.setVregType(dst, .i32);
    return dst;
}

fn emitNonNullTest(cfg: *ControlFlowGraph, bb: *ir.BasicBlock, ref_vreg: u16, kind: RefKind) !u16 {
    const is_null = try emitNullTest(cfg, bb, ref_vreg, kind);
    const dst = try cfg.allocVreg();
    try bb.addInstr(.{
        .op = .i32_eqz,
        .dst = .{ .vreg = dst },
        .src1 = .{ .vreg = is_null },
    });
    try cfg.setVregType(dst, .i32);
    return dst;
}

pub fn emitRefNull(
    cfg: *ControlFlowGraph,
    current_block: u32,
    vstack: *ArrayList(u16),
    dec: *Decoder,
) !void {
    const kind = try readNullKind(cfg, dec);
    const dst = try cfg.allocVreg();
    const bb = cfg.getBlock(current_block);
    try bb.addInstr(.{
        .op = .ref_null,
        .dst = .{ .vreg = dst },
        .src1 = .{ .imm_i64 = kind.null_raw },
        .extra = @backingInt(kind.val_type),
    });
    try cfg.setVregType(dst, kind.val_type);
    try vstack.append(dst);
}

pub fn emitRefIsNull(
    cfg: *ControlFlowGraph,
    current_block: u32,
    vstack: *ArrayList(u16),
    func_type: FuncType,
    code: FuncBody,
) !void {
    if (vstack.items.len == 0) return;
    const ref_vreg = vstack.pop().?;
    const kind = classifyRef(cfg, func_type, code, ref_vreg, 0) orelse return error.UnsupportedOpcode;
    const bb = cfg.getBlock(current_block);
    const dst = try emitNullTest(cfg, bb, ref_vreg, kind);
    try vstack.append(dst);
}

pub fn emitRefAsNonNull(
    cfg: *ControlFlowGraph,
    current_block: u32,
    vstack: *ArrayList(u16),
    func_type: FuncType,
    code: FuncBody,
) !void {
    if (vstack.items.len == 0) return;
    const ref_vreg = vstack.pop().?;
    const kind = classifyRef(cfg, func_type, code, ref_vreg, 0) orelse return error.UnsupportedOpcode;
    const dst = try cfg.allocVreg();
    const bb = cfg.getBlock(current_block);
    try bb.addInstr(.{
        .op = .ref_as_non_null,
        .dst = .{ .vreg = dst },
        .src1 = .{ .vreg = ref_vreg },
        .extra = @as(u64, @bitCast(kind.sentinel)),
    });
    try cfg.setVregType(dst, kind.val_type);
    try vstack.append(dst);
}

/// Shared body of br_on_null (0xD5) and br_on_non_null (0xD6),
/// mirroring the br_if arm of blocks.emitControlOrCallOp. The two
/// differ in the tested sense and in the stack contract: br_on_null
/// branches with the values below the reference and keeps the
/// reference on the fallthrough stack; br_on_non_null branches
/// carrying the reference itself and consumes it on fallthrough.
fn emitBrOnNullImpl(
    cfg: *ControlFlowGraph,
    current_block: *u32,
    vstack: *ArrayList(u16),
    control_stack: *ArrayList(ControlEntry),
    func_type: FuncType,
    code: FuncBody,
    dec: *Decoder,
    on_non_null: bool,
) !void {
    const label = try dec.readVarUint(u32);
    if (label >= control_stack.items.len) return;
    if (vstack.items.len == 0) return;
    const entry = control_stack.items[control_stack.items.len - 1 - label];
    const target = entry.target_block;
    const fallthrough = try cfg.newBlock();
    const ref_vreg = vstack.pop().?;
    const kind = classifyRef(cfg, func_type, code, ref_vreg, 0) orelse return error.UnsupportedOpcode;
    const bb = cfg.getBlock(current_block.*);
    const cond = if (on_non_null)
        try emitNonNullTest(cfg, bb, ref_vreg, kind)
    else
        try emitNullTest(cfg, bb, ref_vreg, kind);
    if (entry.kind != .loop) {
        if (entry.result_vreg) |rv| {
            if (on_non_null) {
                // The branch carries the reference itself.
                try bb.addInstr(.{
                    .op = .mov,
                    .dst = .{ .vreg = rv },
                    .src1 = .{ .vreg = ref_vreg },
                });
            } else if (vstack.items.len > 0) {
                // The branch carries the value below the reference
                // (the reference was already popped above).
                const val_vreg = vstack.items[vstack.items.len - 1];
                try bb.addInstr(.{
                    .op = .mov,
                    .dst = .{ .vreg = rv },
                    .src1 = .{ .vreg = val_vreg },
                });
            }
        }
    }
    try bb.addInstr(.{
        .op = .branch_if,
        .src1 = .{ .vreg = cond },
        .extra = target,
    });
    bb.terminator = .branch;
    bb.successors = .{ target, fallthrough };
    try cfg.addEdge(current_block.*, target);
    try cfg.addEdge(current_block.*, fallthrough);
    if (target <= current_block.*) {
        cfg.getBlock(target).is_loop_header = true;
    }
    current_block.* = fallthrough;
    if (!on_non_null) {
        // br_on_null keeps the reference on the fallthrough stack;
        // br_on_non_null consumes it there.
        try vstack.append(ref_vreg);
    }
}

pub fn emitBrOnNull(
    cfg: *ControlFlowGraph,
    current_block: *u32,
    vstack: *ArrayList(u16),
    control_stack: *ArrayList(ControlEntry),
    func_type: FuncType,
    code: FuncBody,
    dec: *Decoder,
) !void {
    return emitBrOnNullImpl(cfg, current_block, vstack, control_stack, func_type, code, dec, false);
}

pub fn emitBrOnNonNull(
    cfg: *ControlFlowGraph,
    current_block: *u32,
    vstack: *ArrayList(u16),
    control_stack: *ArrayList(ControlEntry),
    func_type: FuncType,
    code: FuncBody,
    dec: *Decoder,
) !void {
    return emitBrOnNullImpl(cfg, current_block, vstack, control_stack, func_type, code, dec, true);
}

/// The equality class of one ref.eq operand, decided statically from
/// its producer. ref.eq compares two eqref values, and the
/// interpreter decides by the Value tag: two heap references compare
/// by pointer, two i31 values compare by value, and a heap reference
/// is never equal to an i31 value. The raw words alone cannot decide
/// the crossed pair: a heap null and the i31 value 0 share the raw 0
/// yet are not equal. The class does not travel with the raw through
/// any bridge, so it is recovered here, at CFG construction, from the
/// defining instruction, mirroring classifyRef.
const EqClass = enum { heap, i31, ambiguous, not_eq };

/// Maps a declared reference type to its equality class. A slot
/// declared eqref is ambiguous: at runtime it carries heap references
/// and i31 values alike, so no static class exists for its contents.
fn eqClassOfDeclared(vt: types.ValType) ?EqClass {
    return switch (vt) {
        .funcref, .externref => .not_eq,
        .i31ref => .i31,
        .eqref => .ambiguous,
        .anyref, .structref, .arrayref, .contref => .heap,
        else => null,
    };
}

/// Maps the class of a ref.null to its equality class. Unlike a
/// declared slot, a null has a known class: ref.null eq is a heap
/// null, never an i31 value.
fn eqClassOfNull(vt: types.ValType) ?EqClass {
    return switch (vt) {
        .funcref, .externref => .not_eq,
        .i31ref => .i31,
        .eqref, .anyref, .structref, .arrayref, .contref => .heap,
        else => null,
    };
}

fn classifyEqClass(cfg: *const ControlFlowGraph, func_type: FuncType, code: FuncBody, vreg: u16, depth: u8) ?EqClass {
    if (depth > 16) return null;
    var bi = cfg.blocks.items.len;
    while (bi > 0) {
        bi -= 1;
        const instrs = cfg.blocks.items[bi].instructions.items;
        var ii = instrs.len;
        while (ii > 0) {
            ii -= 1;
            const ins = &instrs[ii];
            if (operandVreg(ins.dst)) |dv| {
                if (dv == vreg) return eqClassOfDef(cfg, func_type, code, ins, depth);
            }
        }
    }
    return null;
}

fn eqClassOfDef(cfg: *const ControlFlowGraph, func_type: FuncType, code: FuncBody, ins: *const ir.IrInstr, depth: u8) ?EqClass {
    switch (ins.op) {
        .ref_null => {
            // The class tag travels in extra (see emitRefNull).
            if (ins.extra > 0xFF) return null;
            return eqClassOfNull(@as(types.ValType, @fromBackingInt(@intCast(@as(u8, @intCast(ins.extra))))));
        },
        // ref.func and table.get produce funcrefs, which the
        // validator keeps out of ref.eq entirely.
        .ref_func, .table_get => return .not_eq,
        .struct_new, .gc_struct_new, .array_new, .gc_array_new => return .heap,
        .ref_as_non_null, .mov => {
            const src = operandVreg(ins.src1) orelse return null;
            return classifyEqClass(cfg, func_type, code, src, depth + 1);
        },
        .select => {
            const s1 = operandVreg(ins.src1) orelse return null;
            const s2 = operandVreg(ins.src2) orelse return null;
            const c1 = classifyEqClass(cfg, func_type, code, s1, depth + 1) orelse return null;
            const c2 = classifyEqClass(cfg, func_type, code, s2, depth + 1) orelse return null;
            if (c1 == .not_eq or c2 == .not_eq) return .not_eq;
            if (c1 == c2) return c1;
            // Arms of different known classes, or an ambiguous arm:
            // the value in the slot can be of either class.
            return .ambiguous;
        },
        .ref_cast => {
            // Same marked target word as classifyDef.
            const kind = switch (ir.castTargetOf(ins.extra)) {
                .abstract => |byte| kindOfAbstractByte(byte) orelse return null,
                .concrete => |idx| kindOfTypeIndex(cfg, idx) orelse return null,
            };
            return eqClassOfDeclared(kind.val_type);
        },
        // A ref_test result is an i32: never an eq-class operand in a
        // valid module (the validator keeps i32 out of ref.eq), and
        // not_eq declines the compile exactly like a null class here.
        .ref_test => return .not_eq,
        .load_local => {
            return switch (ins.src1) {
                .local => |idx| eqClassOfDeclared(localValType(func_type, code, idx)),
                else => null,
            };
        },
        .global_get => {
            if (ins.extra > std.math.maxInt(u32)) return null;
            return eqClassOfDeclared(globalValType(cfg.module, @intCast(ins.extra)));
        },
        .call => {
            const mod = cfg.module orelse return null;
            if (ins.extra > std.math.maxInt(u32)) return null;
            const sig = resolveCallSigByFuncIdx(mod, @intCast(ins.extra)) orelse return null;
            if (sig.results.len == 0) return null;
            return eqClassOfDeclared(sig.results[0]);
        },
        .call_ref, .call_indirect => {
            const mod = cfg.module orelse return null;
            if (ins.extra > std.math.maxInt(u32)) return null;
            const sig = resolveCallSigByTypeIdx(mod, @intCast(ins.extra)) orelse return null;
            if (sig.results.len == 0) return null;
            return eqClassOfDeclared(sig.results[0]);
        },
        .struct_get, .gc_struct_get => {
            const mod = cfg.module orelse return null;
            const type_idx = ins.alignment & 0x3FFFFFFF;
            if (type_idx >= mod.types.len) return null;
            const def = mod.types[type_idx].def;
            if (def != .struct_type) return null;
            if (ins.extra >= def.struct_type.fields.len) return null;
            return eqClassOfDeclared(storageToValType(def.struct_type.fields[@intCast(ins.extra)].storage));
        },
        .array_get, .gc_array_get => {
            const mod = cfg.module orelse return null;
            if (ins.extra > std.math.maxInt(u32)) return null;
            const type_idx: u32 = @intCast(ins.extra);
            if (type_idx >= mod.types.len) return null;
            const def = mod.types[type_idx].def;
            if (def != .array) return null;
            return eqClassOfDeclared(storageToValType(def.array.element.storage));
        },
        else => return null,
    }
}

/// ref.eq (0xD3): pops two eqref operands and pushes the i32
/// comparison. Both operands must have a statically known equality
/// class: two heap references compare their pointer raws, two i31
/// values compare their value raws, and a crossed heap x i31 pair is
/// never equal, so it folds to the constant 0 (comparing the raws
/// would wrongly equate a heap null with the i31 value 0). An
/// operand whose class is ambiguous (a declared eqref slot) or not
/// an eq class at all (funcref / externref producers) makes the
/// opcode unsupported, and the function stays in the interpreter,
/// exactly as before this opcode had a CFG case.
pub fn emitRefEq(
    cfg: *ControlFlowGraph,
    current_block: u32,
    vstack: *ArrayList(u16),
    func_type: FuncType,
    code: FuncBody,
) !void {
    if (vstack.items.len < 2) return;
    const b = vstack.pop().?;
    const a = vstack.pop().?;
    const class_a = classifyEqClass(cfg, func_type, code, a, 0) orelse return error.UnsupportedOpcode;
    const class_b = classifyEqClass(cfg, func_type, code, b, 0) orelse return error.UnsupportedOpcode;
    if (class_a == .ambiguous or class_a == .not_eq or class_b == .ambiguous or class_b == .not_eq) {
        return error.UnsupportedOpcode;
    }
    const bb = cfg.getBlock(current_block);
    const dst = try cfg.allocVreg();
    if (class_a != class_b) {
        try bb.addInstr(.{
            .op = .const_i32,
            .dst = .{ .vreg = dst },
            .src1 = .{ .imm_i32 = 0 },
        });
    } else {
        try bb.addInstr(.{
            .op = .i64_eq,
            .dst = .{ .vreg = dst },
            .src1 = .{ .vreg = a },
            .src2 = .{ .vreg = b },
        });
    }
    try cfg.setVregType(dst, .i32);
    try vstack.append(dst);
}
