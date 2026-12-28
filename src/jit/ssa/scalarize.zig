//! ssa/scalarize.zig - consumer of the escape analysis (project 238a, v1).
//!
//! Scalarizes struct allocations that provably do not escape: the heap
//! object disappears and each field becomes an ordinary SSA value. The
//! pass runs on the SSA graph after escape analysis and before the graph
//! is lowered back to a CFG, so the rewrite is architecture independent.
//!
//! V1 scope (anything outside it is refused, never approximated):
//! - struct_new / struct_new_default of struct types whose fields are all
//!   scalar (i8, i16, i32, i64, f32, f64, v128 storage);
//! - the allocation and every definition and use of its whole alias web
//!   live in a single basic block that is not a loop header and has no
//!   self-edge (this is what makes per-field versioning exact without
//!   phi nodes);
//! - uses are only struct_get / struct_set on the object itself.
//! Arrays, reference fields, cross-block webs, objects stored into other
//! objects and any non-whitelisted use stay on the heap.

const std = @import("std");
const jit_ir = @import("../ir.zig");
const types = @import("types.zig");
const module_pkg = @import("../../module.zig");
const wasm_types = @import("../../types.zig");

const SsaInstruction = types.SsaInstruction;
const SsaValue = types.SsaValue;
const CompactIrOperand = types.CompactIrOperand;
const BasicBlock = types.BasicBlock;
const Module = module_pkg.Module;
const IrOpcode = jit_ir.IrOpcode;

/// Master switch for the promotion. On by default on the production path;
/// tests flip it to compare behavior with the consumer disabled.
pub var promotion_enabled: std.atomic.Value(bool) = .init(true);

fn isStructNewOp(op: IrOpcode) bool {
    return op == .struct_new or op == .gc_struct_new;
}

fn isStructGetOp(op: IrOpcode) bool {
    return op == .struct_get or op == .gc_struct_get;
}

fn isStructSetOp(op: IrOpcode) bool {
    return op == .struct_set or op == .gc_struct_set;
}

fn isSinkOp(op: IrOpcode) bool {
    return switch (op) {
        .call, .call_indirect, .call_ref, .return_call, .return_call_indirect, .return_call_ref, .global_set, .table_set, .throw_exception, .rethrow_exception, .store_exception_param, .ret => true,
        else => false,
    };
}

fn storageIsScalar(storage: wasm_types.StorageType) bool {
    return switch (storage) {
        .i8, .i16 => true,
        .val => |vt| vt.isNumber(),
    };
}

fn storageSsaType(storage: wasm_types.StorageType) types.SsaType {
    return switch (storage) {
        .i8, .i16 => .i32,
        .val => |vt| switch (vt) {
            .i64 => .i64,
            .f32 => .f32,
            .f64 => .f64,
            .v128 => .v128,
            else => .i32,
        },
    };
}

/// The current SSA value of one field of the promoted object: either an
/// existing operand (a struct_new operand or a struct_set value) or the
/// zero default of a struct_new_default field that was never written.
const Version = union(enum) {
    operand: CompactIrOperand,
    zero: types.SsaType,
};

const Web = struct {
    alloc_inst: *SsaInstruction,
    block: *BasicBlock,
    type_idx: u32,
    fields: []const wasm_types.FieldType,
    is_default: bool,
    members: std.AutoHashMap(u32, void),
    poisoned: bool = false,
};

fn operandVreg(opnd: CompactIrOperand) ?u32 {
    if (opnd.tag != 1) return null;
    return @intCast(opnd.val);
}

fn hasPreservedMeta(ssa_ir: anytype, inst: *const SsaInstruction) bool {
    for (ssa_ir.preserved_meta.items) |pm| {
        if (pm.orig_wasm_pc == inst.orig_wasm_pc and
            pm.original_op == inst.original_op and
            pm.orig_dst.tag == inst.orig_dst.tag and
            pm.orig_dst.val == inst.orig_dst.val and
            pm.orig_extra == inst.orig_extra and
            pm.orig_alignment == inst.orig_alignment and
            pm.orig_mem_idx == inst.orig_mem_idx)
        {
            return true;
        }
    }
    return false;
}

/// Collects the alias web of one allocation: the allocation value plus
/// every value defined from it by a mov or by a select whose two branch
/// values are both in the web. Anything less precise poisons the web.
fn collectWeb(ssa_ir: anytype, allocator: std.mem.Allocator, alloc_inst: *SsaInstruction) !Web {
    var web = Web{
        .alloc_inst = alloc_inst,
        .block = undefined,
        .type_idx = 0,
        .fields = &.{},
        .is_default = false,
        .members = std.AutoHashMap(u32, void).init(allocator),
    };
    try web.members.put(alloc_inst.dst.?.id, {});

    var changed = true;
    while (changed) {
        changed = false;
        for (ssa_ir.blocks.items) |block| {
            for (block.instructions.items) |*inst| {
                if (inst.op == .phi) {
                    for (inst.args) |arg| {
                        if (arg) |a| {
                            if (web.members.contains(a.id)) web.poisoned = true;
                        }
                    }
                    continue;
                }
                const orig = inst.original_op orelse continue;
                if (orig == .mov or orig == .ref_cast) {
                    // A cast observes the object and can trap; it is not a
                    // whitelisted use, so a web containing one is refused.
                    if (orig == .ref_cast) {
                        if (inst.args[0]) |src| {
                            if (web.members.contains(src.id)) web.poisoned = true;
                        }
                        continue;
                    }
                    if (inst.args[0]) |src| {
                        if (web.members.contains(src.id)) {
                            if (inst.dst) |dst| {
                                if (!web.members.contains(dst.id)) {
                                    try web.members.put(dst.id, {});
                                    changed = true;
                                }
                            }
                        }
                    }
                } else if (orig == .select) {
                    const in0 = if (inst.args[0]) |a| web.members.contains(a.id) else false;
                    const in1 = if (inst.args[1]) |a| web.members.contains(a.id) else false;
                    if (in0 and in1) {
                        if (inst.dst) |dst| {
                            if (!web.members.contains(dst.id)) {
                                try web.members.put(dst.id, {});
                                changed = true;
                            }
                        }
                    } else if (in0 or in1) {
                        // The result may be a different object.
                        web.poisoned = true;
                    }
                }
            }
        }
    }
    return web;
}

/// Validates one web against conditions C2-C8 of the design. Returns the
/// resolved field list when the web may be promoted.
fn validateWeb(ssa_ir: anytype, web: *Web, mod: *const Module) bool {
    const inst = web.alloc_inst;

    // C2: the type must resolve to a struct with scalar fields only.
    const type_idx: u32 = @truncate(inst.orig_extra);
    if (type_idx >= mod.types.len) return false;
    const fields: []const wasm_types.FieldType = switch (mod.types[type_idx].def) {
        .struct_type => |s| s.fields,
        else => return false,
    };
    for (fields) |f| {
        if (!storageIsScalar(f.storage)) return false;
    }
    web.type_idx = type_idx;
    web.fields = fields;
    web.is_default = (inst.orig_alignment & 0x8000_0000) != 0;
    if (web.is_default) {
        // A v128 zero cannot be materialized through the SSA -> CFG round
        // trip (the constant lives in a CFG-side table the SSA graph does
        // not carry), so default-form structs with v128 fields stay out.
        for (fields) |f| {
            if (f.storage == .val and f.storage.val == .v128) return false;
        }
        if (inst.orig_arg_len != 0) return false;
    } else {
        // C8: every field value must be present in the operands.
        if (fields.len >= 1 and inst.orig_src1.tag == 0) return false;
        if (fields.len >= 2 and inst.orig_src2.tag == 0) return false;
        const want_extra: u16 = if (fields.len > 2) @intCast(fields.len - 2) else 0;
        if (inst.orig_arg_len != want_extra) return false;
        if (@as(usize, inst.orig_arg_start) + @as(usize, inst.orig_arg_len) > ssa_ir.extra_args.items.len) return false;
    }

    // Locate the allocation block.
    var alloc_block: ?*BasicBlock = null;
    for (ssa_ir.blocks.items) |block| {
        for (block.instructions.items) |*bi| {
            if (bi == inst) alloc_block = block;
        }
    }
    web.block = alloc_block orelse return false;

    // C3 (block shape): not a loop header, no self-edge.
    if (web.block.is_loop_header) return false;
    for (web.block.successors.items) |succ| {
        if (succ == web.block) return false;
    }

    // C3 (definitions): every member is defined inside the block.
    for (ssa_ir.blocks.items) |block| {
        for (block.instructions.items) |*bi| {
            if (bi.dst) |dst| {
                if (web.members.contains(dst.id) and block != web.block) return false;
            }
        }
    }

    // C4/C6/C7: classify every appearance of every member in the graph.
    for (ssa_ir.blocks.items) |block| {
        for (block.instructions.items) |*bi| {
            if (bi == inst) continue;
            const in_home = block == web.block;

            // Operand slots, checked one by one so each appearance can be
            // classified by the role it plays in the instruction.
            const orig = bi.original_op;
            const is_get = orig != null and isStructGetOp(orig.?);
            const is_set = orig != null and isStructSetOp(orig.?);
            const is_mov = orig != null and orig.? == .mov;
            const is_select = orig != null and orig.? == .select;

            for (bi.args, 0..) |arg, slot| {
                const a = arg orelse continue;
                if (!web.members.contains(a.id)) continue;
                if (!in_home) return false;
                if (is_get and slot == 0) {
                    if (!checkGet(web, bi)) return false;
                } else if (is_set and slot == 0) {
                    if (!checkSet(web, bi)) return false;
                } else if (is_mov and slot == 0) {
                    // Web machinery: the alias definition itself.
                } else if (is_select and slot <= 1) {
                    // Web machinery: a branch value of the merge.
                } else {
                    return false;
                }
            }
            if (operandVreg(bi.orig_src1)) |v| {
                if (web.members.contains(v) and !is_get and !is_set and !is_mov and !is_select) return false;
                if (web.members.contains(v) and (is_get or is_set) and !in_home) return false;
            }
            if (operandVreg(bi.orig_src2)) |v| {
                // The object as a stored value (nested object) or as any
                // second operand is never a whitelisted use.
                if (web.members.contains(v)) return false;
            }
            // Extended arguments (call arguments, struct_new fields beyond
            // the second, ...) are value uses: never whitelisted.
            if (bi.orig_arg_len > 0 and bi.orig_arg_start < ssa_ir.extra_args.items.len) {
                const end = @min(ssa_ir.extra_args.items.len, @as(usize, bi.orig_arg_start) + @as(usize, bi.orig_arg_len));
                for (ssa_ir.extra_args.items[bi.orig_arg_start..end]) |ev| {
                    if (web.members.contains(ev)) return false;
                }
            }
        }
    }

    // C7: explicit second scan for escape sinks (defense in depth; the
    // whitelist above already refuses these, this scan must agree).
    for (ssa_ir.blocks.items) |block| {
        for (block.instructions.items) |*bi| {
            const is_sink = (bi.op == .ret) or (bi.original_op != null and isSinkOp(bi.original_op.?));
            if (!is_sink) continue;
            for (bi.args) |arg| {
                if (arg) |a| {
                    if (web.members.contains(a.id)) return false;
                }
            }
            if (bi.orig_arg_len > 0 and bi.orig_arg_start < ssa_ir.extra_args.items.len) {
                const end = @min(ssa_ir.extra_args.items.len, @as(usize, bi.orig_arg_start) + @as(usize, bi.orig_arg_len));
                for (ssa_ir.extra_args.items[bi.orig_arg_start..end]) |ev| {
                    if (web.members.contains(ev)) return false;
                }
            }
        }
    }

    // Instructions carrying preserved metadata (safepoints, bounds-check
    // skips) are not rewritten: their metadata is matched back by shape
    // during lowering and a rewrite would silently drop it.
    if (hasPreservedMeta(ssa_ir, inst)) return false;
    for (web.block.instructions.items) |*bi| {
        const orig = bi.original_op orelse continue;
        if ((isStructGetOp(orig) or isStructSetOp(orig)) and bi.args[0] != null and web.members.contains(bi.args[0].?.id)) {
            if (hasPreservedMeta(ssa_ir, bi)) return false;
        }
    }

    return true;
}

fn checkGet(web: *const Web, inst: *const SsaInstruction) bool {
    // C6: constant field index inside the field count, and the access
    // must name the same struct type as the allocation.
    const field_idx: u32 = @truncate(inst.orig_extra);
    if (field_idx >= web.fields.len) return false;
    if ((inst.orig_alignment & 0x3FFF_FFFF) != web.type_idx) return false;
    return true;
}

fn checkSet(web: *const Web, inst: *const SsaInstruction) bool {
    const field_idx: u32 = @truncate(inst.orig_extra);
    if (field_idx >= web.fields.len) return false;
    if (inst.orig_alignment != web.type_idx) return false;
    return true;
}

/// Rewrites one validated web in its home block: the allocation becomes a
/// move of the first field (or a zero constant), each struct_get becomes
/// a move of the current field version (with the packed-field extension
/// the runtime helper would have applied), and each struct_set becomes a
/// nop that only advances the field version.
fn rewriteWeb(ssa_ir: anytype, allocator: std.mem.Allocator, web: *Web) !void {
    const fields = web.fields;
    const versions = try allocator.alloc(Version, fields.len);
    defer allocator.free(versions);

    const alloc = web.alloc_inst;
    if (web.is_default) {
        for (fields, 0..) |f, i| {
            versions[i] = .{ .zero = storageSsaType(f.storage) };
        }
    } else {
        for (fields, 0..) |_, i| {
            versions[i] = .{ .operand = fieldOperand(ssa_ir, alloc, i) };
        }
    }

    // The allocation itself: keep its dst defined (dead alias definitions
    // still read it) with a value nobody can observe.
    if (fields.len >= 1 and versions[0] == .operand) {
        alloc.original_op = .mov;
        alloc.orig_src1 = versions[0].operand;
        alloc.orig_src2 = .{};
        alloc.orig_arg_len = 0;
        alloc.args = .{ ssaValueOf(versions[0].operand, alloc.dst.?.ty), null, null };
    } else {
        alloc.op = .constant;
        alloc.imm = 0;
        alloc.original_op = null;
        if (alloc.dst) |*d| d.ty = .i32;
        alloc.orig_src1 = .{};
        alloc.orig_src2 = .{};
        alloc.orig_arg_len = 0;
        alloc.args = .{ null, null, null };
    }

    for (web.block.instructions.items) |*inst| {
        const orig = inst.original_op orelse continue;
        if (isStructGetOp(orig)) {
            const obj = inst.args[0] orelse continue;
            if (!web.members.contains(obj.id)) continue;
            const field_idx: usize = @truncate(inst.orig_extra);
            rewriteGet(inst, fields[field_idx].storage, versions[field_idx]);
        } else if (isStructSetOp(orig)) {
            const obj = inst.args[0] orelse continue;
            if (!web.members.contains(obj.id)) continue;
            const field_idx: usize = @truncate(inst.orig_extra);
            versions[field_idx] = .{ .operand = inst.orig_src2 };
            inst.original_op = .nop;
            inst.orig_src1 = .{};
            inst.orig_src2 = .{};
            inst.orig_arg_len = 0;
            inst.args = .{ null, null, null };
        }
    }
}

fn fieldOperand(ssa_ir: anytype, alloc: *const SsaInstruction, idx: usize) CompactIrOperand {
    if (idx == 0) return alloc.orig_src1;
    if (idx == 1) return alloc.orig_src2;
    const pos = @as(usize, alloc.orig_arg_start) + (idx - 2);
    return types.toCompact(.{ .vreg = ssa_ir.extra_args.items[pos] });
}

fn ssaValueOf(opnd: CompactIrOperand, ty: types.SsaType) ?SsaValue {
    const v = operandVreg(opnd) orelse return null;
    return .{ .id = v, .ty = ty };
}

fn rewriteGet(inst: *SsaInstruction, storage: wasm_types.StorageType, version: Version) void {
    const sign_mode: u32 = inst.orig_alignment >> 30;
    const dst_ty: types.SsaType = if (inst.dst) |d| d.ty else .i32;
    switch (version) {
        .zero => |ty| {
            // The extension of a zero default is zero; a plain constant
            // is exact for every packed and unpacked case.
            inst.op = .constant;
            inst.imm = 0;
            inst.original_op = null;
            if (inst.dst) |*d| d.ty = if (sign_mode != 0) .i32 else ty;
            inst.orig_src1 = .{};
            inst.orig_src2 = .{};
            inst.orig_arg_len = 0;
            inst.args = .{ null, null, null };
        },
        .operand => |opnd| {
            const ext: ?enum { signed, unsigned } = if ((storage == .i8 or storage == .i16) and sign_mode != 0)
                (if (sign_mode == 1) .signed else .unsigned)
            else
                null;
            if (ext) |p| {
                switch (p) {
                    .signed => {
                        inst.original_op = if (storage == .i8) .i32_extend8_s else .i32_extend16_s;
                        inst.orig_src1 = opnd;
                        inst.orig_src2 = .{};
                    },
                    .unsigned => {
                        inst.original_op = .i32_and;
                        inst.orig_src1 = opnd;
                        inst.orig_src2 = types.toCompact(.{ .imm_i32 = if (storage == .i8) @as(i32, 0xFF) else @as(i32, 0xFFFF) });
                    },
                }
            } else {
                inst.original_op = .mov;
                inst.orig_src1 = opnd;
                inst.orig_src2 = .{};
            }
            inst.orig_arg_len = 0;
            inst.args = .{ ssaValueOf(opnd, dst_ty), null, null };
        },
    }
}

pub fn performScalarization(ssa_ir: anytype, allocator: std.mem.Allocator, module: ?*const Module) !void {
    // C2 needs the module to resolve struct types; without one the pass
    // is a no-op, never an error.
    const mod = module orelse return;

    var webs: std.ArrayList(*Web) = .empty;
    defer {
        for (webs.items) |w| {
            w.members.deinit();
            allocator.destroy(w);
        }
        webs.deinit(allocator);
    }

    // C1: candidates are allocations whose persisted verdict is false.
    for (ssa_ir.blocks.items) |block| {
        for (block.instructions.items) |*inst| {
            if (inst.op != .other) continue;
            const orig = inst.original_op orelse continue;
            if (!isStructNewOp(orig)) continue;
            if (inst.dst == null or inst.escapes) continue;

            const web = try allocator.create(Web);
            web.* = try collectWeb(ssa_ir, allocator, inst);
            try webs.append(allocator, web);
        }
    }
    if (webs.items.len == 0) return;

    // Overlapping webs (one value claimed by two allocations) promote
    // nothing: the merge cannot be modeled exactly in v1.
    for (webs.items, 0..) |a, i| {
        for (webs.items[i + 1 ..]) |b| {
            var it = a.members.keyIterator();
            while (it.next()) |k| {
                if (b.members.contains(k.*)) {
                    a.poisoned = true;
                    b.poisoned = true;
                }
            }
        }
    }

    for (webs.items) |web| {
        if (web.poisoned) continue;
        if (!validateWeb(ssa_ir, web, mod)) continue;
        try rewriteWeb(ssa_ir, allocator, web);
    }
}
