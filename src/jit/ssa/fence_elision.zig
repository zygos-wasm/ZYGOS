const std = @import("std");
const builtin = @import("builtin");
const lockfree = @import("../../sync/lockfree.zig");
const types = @import("types.zig");
const ir_mod = @import("ir.zig");

const SsaIr = ir_mod.SsaIr;
const BasicBlock = types.BasicBlock;
const SsaInstruction = types.SsaInstruction;

fn isFenceBarrierFreeSsa(inst: *const SsaInstruction) bool {
    if (inst.op == .phi or inst.op == .jump) return true;
    if (SsaIr.isPureRemovable(inst)) return true;
    if (inst.op == .other) {
        if (inst.original_op) |orig| {
            return switch (orig) {
                .nop, .jump, .drop, .select, .f32_abs, .f32_neg, .f64_abs, .f64_neg, .i32_wrap_i64, .i64_extend_i32_s, .i64_extend_i32_u, .i32_extend8_s, .i32_extend16_s, .i64_extend8_s, .i64_extend16_s, .i64_extend32_s, .f32_convert_i32_s, .f32_convert_i32_u, .f64_convert_i32_s, .f64_convert_i32_u, .f32_convert_i64_s, .f64_convert_i64_s, .f64_promote_f32, .f32_demote_f64, .i32_reinterpret_f32, .f32_reinterpret_i32, .i64_reinterpret_f64, .f64_reinterpret_i64, .simd_v128_const, .simd_i8x16_add, .simd_v128_and, .simd_v128_or, .simd_v128_xor, .simd_v128_not, .f32_fma, .f64_fma, .simd_f32x4_fma => true,
                else => false,
            };
        }
    }
    return false;
}

/// Elides redundant `.fence` instructions across dominating paths using CFG availability and `FenceElisionOptimizer`.
pub fn elideRedundantFences(self: *SsaIr, allocator: std.mem.Allocator) !usize {
    const n = self.blocks.items.len;
    if (n == 0) return 0;
    try self.computeDominators();

    const reachable = try allocator.alloc(bool, n);
    defer allocator.free(reachable);
    @memset(reachable, false);

    var worklist: std.ArrayList(*BasicBlock) = .empty;
    defer worklist.deinit(allocator);
    reachable[0] = true;
    try worklist.append(allocator, self.blocks.items[0]);
    while (worklist.pop()) |blk| {
        for (blk.successors.items) |succ| {
            if (!reachable[succ.id]) {
                reachable[succ.id] = true;
                try worklist.append(allocator, succ);
            }
        }
    }

    const fence_in = try allocator.alloc(bool, n);
    defer allocator.free(fence_in);
    const fence_out = try allocator.alloc(bool, n);
    defer allocator.free(fence_out);
    @memset(fence_in, false);
    @memset(fence_out, true);

    var changed = true;
    var iter: usize = 0;
    while (changed and iter < n + 4) : (iter += 1) {
        changed = false;
        for (self.blocks.items) |blk| {
            if (!reachable[blk.id]) {
                fence_out[blk.id] = false;
                continue;
            }
            var in_active = (blk.id != 0 and blk.predecessors.items.len > 0);
            if (in_active) {
                var has_dom_pred = false;
                var dom_steps: usize = 0;
                for (blk.predecessors.items) |pred| {
                    if (!reachable[pred.id]) continue;
                    if (!fence_out[pred.id]) {
                        in_active = false;
                        break;
                    }
                    if (self.dominatesBlock(pred, blk, &dom_steps) catch false) {
                        has_dom_pred = true;
                    }
                }
                if (in_active and blk.idom != null and !has_dom_pred and !fence_out[blk.idom.?.id]) {
                    in_active = false;
                }
            }
            fence_in[blk.id] = in_active;

            var active = in_active;
            for (blk.instructions.items) |*inst| {
                if (inst.op == .fence) {
                    active = true;
                } else if (!isFenceBarrierFreeSsa(inst)) {
                    active = false;
                }
            }
            if (fence_out[blk.id] != active) {
                fence_out[blk.id] = active;
                changed = true;
            }
        }
    }

    var eliminated: usize = 0;
    for (self.blocks.items) |blk| {
        if (!reachable[blk.id]) continue;
        var active = fence_in[blk.id];
        var i: usize = 0;
        while (i < blk.instructions.items.len) {
            const inst = &blk.instructions.items[i];
            if (inst.op == .fence) {
                const order: std.lang.AtomicOrder = if (inst.orig_extra == 1) .acq_rel else .seq_cst;
                const tso_elide = (order != .seq_cst and lockfree.FenceElisionOptimizer.canElideFence(builtin.cpu.arch, order, order));
                if (active or tso_elide) {
                    _ = blk.instructions.orderedRemove(i);
                    eliminated += 1;
                    continue;
                }
                active = true;
            } else if (!isFenceBarrierFreeSsa(inst)) {
                active = false;
            }
            i += 1;
        }
    }
    return eliminated;
}
