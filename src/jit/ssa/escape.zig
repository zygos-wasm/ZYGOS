const std = @import("std");
const ir = @import("../ir.zig");
const types = @import("types.zig");

const SsaInstruction = types.SsaInstruction;

fn isGcAllocOp(op: ir.IrOpcode) bool {
    return op == .struct_new or op == .gc_struct_new or op == .array_new or op == .gc_array_new;
}

fn isGcReadOp(op: ir.IrOpcode) bool {
    return op == .struct_get or op == .gc_struct_get or op == .array_get or op == .gc_array_get;
}

fn isGcWriteOp(op: ir.IrOpcode) bool {
    return op == .struct_set or op == .gc_struct_set or op == .array_set or op == .gc_array_set;
}

fn isEscapingSinkOp(op: ir.IrOpcode) bool {
    return switch (op) {
        .call, .call_indirect, .call_ref, .return_call, .return_call_indirect, .return_call_ref, .global_set, .table_set, .throw_exception, .rethrow_exception, .store_exception_param => true,
        else => false,
    };
}

pub fn performEscapeAnalysis(ssa_ir: anytype, allocator: std.mem.Allocator) !void {
    const Allocation = struct {
        inst: *SsaInstruction,
        escapes: bool = false,
        aliases: std.AutoHashMap(u32, void),
    };

    var allocations = std.AutoHashMap(u32, Allocation).init(allocator);
    defer {
        var iter = allocations.iterator();
        while (iter.next()) |entry| {
            entry.value_ptr.aliases.deinit();
        }
        allocations.deinit();
    }

    for (ssa_ir.blocks.items) |block| {
        for (block.instructions.items) |*inst| {
            if (inst.op == .other and inst.original_op != null and isGcAllocOp(inst.original_op.?)) {
                if (inst.dst) |dst| {
                    var aliases = std.AutoHashMap(u32, void).init(allocator);
                    var stored = false;
                    errdefer if (!stored) aliases.deinit();
                    try aliases.put(dst.id, {});
                    try allocations.put(dst.id, .{
                        .inst = inst,
                        .escapes = false,
                        .aliases = aliases,
                    });
                    stored = true;
                }
            }
        }
    }

    if (allocations.count() == 0) return;

    var changed = true;
    while (changed) {
        changed = false;
        for (ssa_ir.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                if (inst.op == .phi) {
                    var alloc_iter = allocations.iterator();
                    while (alloc_iter.next()) |alloc_entry| {
                        const alloc_id = alloc_entry.key_ptr.*;
                        var is_alias = false;
                        for (inst.args) |arg| {
                            if (arg) |a| {
                                if (allocations.getPtr(alloc_id).?.aliases.contains(a.id)) {
                                    is_alias = true;
                                    break;
                                }
                            }
                        }
                        if (is_alias and inst.dst != null) {
                            if (!allocations.getPtr(alloc_id).?.aliases.contains(inst.dst.?.id)) {
                                try allocations.getPtr(alloc_id).?.aliases.put(inst.dst.?.id, {});
                                changed = true;
                            }
                        }
                    }
                }
                if (inst.original_op != null and (inst.original_op.? == .mov or inst.original_op.? == .ref_cast)) {
                    var alloc_iter = allocations.iterator();
                    while (alloc_iter.next()) |alloc_entry| {
                        const alloc_id = alloc_entry.key_ptr.*;
                        if (inst.args[0]) |src| {
                            if (allocations.getPtr(alloc_id).?.aliases.contains(src.id)) {
                                if (inst.dst) |dst| {
                                    if (!allocations.getPtr(alloc_id).?.aliases.contains(dst.id)) {
                                        try allocations.getPtr(alloc_id).?.aliases.put(dst.id, {});
                                        changed = true;
                                    }
                                }
                            }
                        }
                    }
                }
                if (inst.op == .other and inst.original_op != null and inst.original_op.? == .select) {
                    var alloc_iter = allocations.iterator();
                    while (alloc_iter.next()) |alloc_entry| {
                        const alloc_id = alloc_entry.key_ptr.*;
                        var is_alias = false;
                        for (inst.args[0..2]) |arg| {
                            if (arg) |a| {
                                if (allocations.getPtr(alloc_id).?.aliases.contains(a.id)) {
                                    is_alias = true;
                                    break;
                                }
                            }
                        }
                        if (is_alias and inst.dst != null) {
                            if (!allocations.getPtr(alloc_id).?.aliases.contains(inst.dst.?.id)) {
                                try allocations.getPtr(alloc_id).?.aliases.put(inst.dst.?.id, {});
                                changed = true;
                            }
                        }
                    }
                }
                if (inst.op == .other and inst.original_op != null and isGcReadOp(inst.original_op.?)) {
                    if (inst.args[0]) |src_obj| {
                        if (inst.dst) |dst| {
                            var alloc_iter = allocations.iterator();
                            while (alloc_iter.next()) |alloc_entry| {
                                const alloc = alloc_entry.value_ptr;
                                if (alloc.aliases.contains(src_obj.id)) {
                                    var write_iter = allocations.iterator();
                                    while (write_iter.next()) |write_entry| {
                                        const write_alloc = write_entry.value_ptr;
                                        var is_written = false;
                                        for (ssa_ir.blocks.items) |b| {
                                            for (b.instructions.items) |w_inst| {
                                                if (w_inst.op == .other and w_inst.original_op != null and isGcWriteOp(w_inst.original_op.?)) {
                                                    const w_op = w_inst.original_op.?;
                                                    const dest_opt = w_inst.args[0];
                                                    const val_opt = if (w_op == .array_set or w_op == .gc_array_set) w_inst.args[2] else w_inst.args[1];
                                                    if (val_opt != null and dest_opt != null) {
                                                        if (write_alloc.aliases.contains(val_opt.?.id) and alloc.aliases.contains(dest_opt.?.id)) {
                                                            is_written = true;
                                                            break;
                                                        }
                                                    }
                                                }
                                            }
                                            if (is_written) break;
                                        }
                                        if (is_written and !write_alloc.aliases.contains(dst.id)) {
                                            try write_alloc.aliases.put(dst.id, {});
                                            changed = true;
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    var escapes_changed = true;
    while (escapes_changed) {
        escapes_changed = false;
        var alloc_iter = allocations.iterator();
        while (alloc_iter.next()) |alloc_entry| {
            const alloc = alloc_entry.value_ptr;
            if (alloc.escapes) continue;

            var escapes = false;
            for (ssa_ir.blocks.items) |block| {
                for (block.instructions.items) |inst| {
                    if (inst.op == .other and inst.original_op != null and isEscapingSinkOp(inst.original_op.?)) {
                        for (inst.args) |arg| {
                            if (arg) |a| {
                                if (alloc.aliases.contains(a.id)) escapes = true;
                            }
                        }
                        if (inst.orig_arg_len > 0 and inst.orig_arg_start < ssa_ir.extra_args.items.len) {
                            const end_idx = @min(ssa_ir.extra_args.items.len, @as(usize, inst.orig_arg_start) + @as(usize, inst.orig_arg_len));
                            for (ssa_ir.extra_args.items[inst.orig_arg_start..end_idx]) |ev| {
                                if (alloc.aliases.contains(ev)) escapes = true;
                            }
                        }
                    }

                    // A return is an escape sink. toSsa lowers CFG returns
                    // to .other instructions carrying original_op .ret, so
                    // matching only the SSA opcode would never fire on real
                    // graphs; check both spellings.
                    if (inst.op == .ret or (inst.original_op != null and inst.original_op.? == .ret)) {
                        for (inst.args) |arg| {
                            if (arg) |a| {
                                if (alloc.aliases.contains(a.id)) escapes = true;
                            }
                        }
                    }

                    if (inst.op == .other and inst.original_op != null and isGcWriteOp(inst.original_op.?)) {
                        const w_op = inst.original_op.?;
                        const dest_opt = inst.args[0];
                        const val_opt = if (w_op == .array_set or w_op == .gc_array_set) inst.args[2] else inst.args[1];
                        if (val_opt) |val| {
                            if (alloc.aliases.contains(val.id)) {
                                if (dest_opt) |dest_obj| {
                                    var dest_escapes = true;
                                    var dest_alloc_iter = allocations.iterator();
                                    while (dest_alloc_iter.next()) |dest_alloc_entry| {
                                        if (dest_alloc_entry.value_ptr.aliases.contains(dest_obj.id)) {
                                            dest_escapes = dest_alloc_entry.value_ptr.escapes;
                                            break;
                                        }
                                    }
                                    if (dest_escapes) escapes = true;
                                } else {
                                    escapes = true;
                                }
                            }
                        }
                    }
                }
            }

            if (escapes) {
                alloc.escapes = true;
                alloc.inst.escapes = true;
                escapes_changed = true;
            }
        }
    }

    // Persist the final verdict on every tracked allocation. The local map
    // is destroyed on return, so the instruction field is the only channel
    // a consumer can read afterwards; without this write-back a
    // non-escaping allocation keeps the conservative default (true).
    var persist_iter = allocations.iterator();
    while (persist_iter.next()) |entry| {
        entry.value_ptr.inst.escapes = entry.value_ptr.escapes;
    }
}
