const std = @import("std");

/// Industrial Loop Unrolling Engine for ZYGOS JIT.
/// Identifies counted loops in ControlFlowGraph, calculates trip counts,
/// remaps SSA virtual registers safely across unrolled iterations, and
/// handles non-multiple trip counts via epilogue remainder blocks.
pub const LoopUnrollEngine = struct {
    pub const UnrollFactor = enum(u8) {
        factor_2 = 2,
        factor_4 = 4,
        factor_8 = 8,
    };

    pub const CountedLoopInfo = struct {
        header_block_idx: usize,
        latch_block_idx: usize,
        induction_vreg: u32,
        step: i64,
        start_const: ?i64,
        limit_const: ?i64,
        trip_count: ?u64,
        cmp_op: ?u8 = null,
    };

    fn isBranchTo(instr: anytype, target_idx: usize) bool {
        if (instr.op != .jump and instr.op != .branch_if) return false;
        if (instr.extra == target_idx) return true;
        if (instr.op == .jump and instr.src1 == .imm_i32 and instr.src1.imm_i32 >= 0 and @as(usize, @intCast(instr.src1.imm_i32)) == target_idx) {
            return true;
        }
        return false;
    }

    fn resolveConstInCfg(cfg: anytype, vreg: u16) ?i64 {
        for (cfg.blocks.items) |bb| {
            for (bb.instructions.items) |ins| {
                if (ins.dst == .vreg and ins.dst.vreg == vreg) {
                    if (ins.op == .const_i32 and ins.src1 == .imm_i32) return @intCast(ins.src1.imm_i32);
                    if (ins.op == .const_i64 and ins.src1 == .imm_i64) return ins.src1.imm_i64;
                }
            }
        }
        return null;
    }

    fn resolveImmOrConst(cfg: anytype, op: anytype) ?i64 {
        return switch (op) {
            .imm_i32 => |v| @intCast(v),
            .imm_i64 => |v| v,
            .vreg => |vr| resolveConstInCfg(cfg, vr),
            else => null,
        };
    }

    fn isCmpOp(op: anytype) bool {
        return switch (op) {
            .i32_lt_s, .i32_lt_u, .i32_le_s, .i32_le_u, .i32_gt_s, .i32_gt_u, .i32_ge_s, .i32_ge_u, .i32_ne, .i64_lt_s, .i64_lt_u, .i64_le_s, .i64_le_u, .i64_gt_s, .i64_gt_u, .i64_ge_s, .i64_ge_u, .i64_ne => true,
            else => false,
        };
    }

    fn computeTripCount(op: anytype, stay_when_true: bool, start: i64, limit: i64, step: i64) ?u64 {
        if (step <= 0) return null;
        const is_lt = (op == .i32_lt_s or op == .i32_lt_u or op == .i64_lt_s or op == .i64_lt_u);
        const is_le = (op == .i32_le_s or op == .i32_le_u or op == .i64_le_s or op == .i64_le_u);
        const is_ge = (op == .i32_ge_s or op == .i32_ge_u or op == .i64_ge_s or op == .i64_ge_u);
        const is_gt = (op == .i32_gt_s or op == .i32_gt_u or op == .i64_gt_s or op == .i64_gt_u);
        const is_ne = (op == .i32_ne or op == .i64_ne);

        var exclusive_limit: ?i64 = null;
        if (stay_when_true) {
            if (is_lt) exclusive_limit = limit;
            if (is_le) exclusive_limit = std.math.add(i64, limit, 1) catch null;
            if (is_ne and limit > start and @rem(limit - start, step) == 0) exclusive_limit = limit;
        } else {
            if (is_ge) exclusive_limit = limit;
            if (is_gt) exclusive_limit = std.math.add(i64, limit, 1) catch null;
        }
        const eff = exclusive_limit orelse return null;
        if (eff <= start) return 0;
        const diff: u64 = @intCast(eff - start);
        const ustep: u64 = @intCast(step);
        return (diff + ustep - 1) / ustep;
    }

    /// Scans a loop header block (1-block or 2-block) to detect if it forms a counted loop.
    pub fn detectCountedLoop(cfg: anytype, header_idx: usize) ?CountedLoopInfo {
        if (header_idx >= cfg.blocks.items.len) return null;
        const header = &cfg.blocks.items[header_idx];

        var latch_idx: ?usize = null;
        for (header.instructions.items) |instr| {
            if (isBranchTo(instr, header_idx)) {
                latch_idx = header_idx;
                break;
            }
        }
        if (latch_idx == null) {
            for (header.successors) |s_opt| {
                const s = s_opt orelse continue;
                if (s != header_idx and s < cfg.blocks.items.len) {
                    const sb = &cfg.blocks.items[s];
                    if (sb.instructions.items.len > 0 and isBranchTo(sb.instructions.items[sb.instructions.items.len - 1], header_idx)) {
                        latch_idx = s;
                        break;
                    }
                }
            }
        }
        const l_idx = latch_idx orelse return null;
        const latch_bb = &cfg.blocks.items[l_idx];

        // Primary path: detect SSA phi induction variable (iv = phi(init, next), next = iv + step).
        for (header.instructions.items) |phi_instr| {
            if (phi_instr.op != .phi or phi_instr.dst != .vreg) continue;
            if (phi_instr.src1 != .vreg or phi_instr.src2 != .vreg) continue;
            const iv = phi_instr.dst.vreg;

            const pred1: u32 = @truncate(phi_instr.extra);
            const pred2: u32 = @truncate(phi_instr.extra >> 32);
            const use_src1_back = (pred1 == l_idx and pred2 != l_idx);
            const init_vr = if (use_src1_back) phi_instr.src2.vreg else phi_instr.src1.vreg;
            const back_vr = if (use_src1_back) phi_instr.src1.vreg else phi_instr.src2.vreg;

            var step_val: ?i64 = null;
            for (latch_bb.instructions.items) |ins| {
                if ((ins.op == .i32_add or ins.op == .i64_add) and ins.dst == .vreg and ins.dst.vreg == back_vr) {
                    if (ins.src1 == .vreg and ins.src1.vreg == iv) {
                        step_val = resolveImmOrConst(cfg, ins.src2);
                    } else if (ins.src2 == .vreg and ins.src2.vreg == iv) {
                        step_val = resolveImmOrConst(cfg, ins.src1);
                    }
                }
            }
            const step = step_val orelse continue;
            if (step <= 0) continue;

            const start_val = resolveConstInCfg(cfg, init_vr);

            // Search for loop-controlling comparison in latch or header.
            const search_blocks = [_]usize{ l_idx, header_idx };
            for (search_blocks) |sbi| {
                const sbb = &cfg.blocks.items[sbi];
                if (sbb.instructions.items.len == 0) continue;
                const br = sbb.instructions.items[sbb.instructions.items.len - 1];
                if (br.op != .branch_if or br.src1 != .vreg) continue;

                const stays_on_taken = if (sbi == l_idx)
                    isBranchTo(br, header_idx)
                else
                    (br.extra == l_idx or (sbb.successors[0] != null and sbb.successors[0].? == @as(u32, @intCast(l_idx))));
                const stay_when_true = if (br.invert_cond) !stays_on_taken else stays_on_taken;

                for (sbb.instructions.items) |cmp_ins| {
                    if (!isCmpOp(cmp_ins.op) or cmp_ins.dst != .vreg or cmp_ins.dst.vreg != br.src1.vreg) continue;
                    if (cmp_ins.src1 != .vreg) continue;
                    const tested = cmp_ins.src1.vreg;
                    if (tested != iv and tested != back_vr) continue;
                    const limit_val = resolveImmOrConst(cfg, cmp_ins.src2);
                    var trip_cnt: ?u64 = null;
                    if (start_val) |st| {
                        if (limit_val) |lim| {
                            trip_cnt = computeTripCount(cmp_ins.op, stay_when_true, st, lim, step);
                        }
                    }
                    return CountedLoopInfo{
                        .header_block_idx = header_idx,
                        .latch_block_idx = l_idx,
                        .induction_vreg = iv,
                        .step = step,
                        .start_const = start_val,
                        .limit_const = limit_val,
                        .trip_count = trip_cnt,
                        .cmp_op = @backingInt(cmp_ins.op),
                    };
                }
            }
        }

        // Fallback path for single-block unconditional self-loops without explicit phi nodes.
        if (l_idx != header_idx) return null;
        var induction_vr: ?u32 = null;
        var step_val: i64 = 1;
        var start_val: ?i64 = null;
        var limit_val: ?i64 = null;
        var cmp_op_tag: ?u8 = null;

        for (header.instructions.items) |instr| {
            if ((instr.op == .i32_add or instr.op == .i64_add) and induction_vr == null) {
                if (instr.dst == .vreg) {
                    induction_vr = instr.dst.vreg;
                    if (instr.src2 == .imm_i32) {
                        step_val = @intCast(instr.src2.imm_i32);
                    } else if (instr.src2 == .imm_i64) {
                        step_val = instr.src2.imm_i64;
                    }
                }
            } else if (instr.op == .const_i32 or instr.op == .const_i64) {
                if (instr.dst == .vreg) {
                    if (induction_vr == null) {
                        if (instr.src1 == .imm_i32) start_val = @intCast(instr.src1.imm_i32);
                        if (instr.src1 == .imm_i64) start_val = instr.src1.imm_i64;
                    } else {
                        if (instr.src1 == .imm_i32) limit_val = @intCast(instr.src1.imm_i32);
                        if (instr.src1 == .imm_i64) limit_val = instr.src1.imm_i64;
                    }
                }
            } else if (isCmpOp(instr.op)) {
                cmp_op_tag = @backingInt(instr.op);
                if (resolveImmOrConst(cfg, instr.src2)) |lim| limit_val = lim;
            }
        }

        if (induction_vr == null) return null;

        var trip_cnt: ?u64 = null;
        if (start_val) |st| {
            if (limit_val) |lim| {
                if (lim > st and step_val > 0) {
                    const diff: u64 = @as(u64, @bitCast(lim)) -% @as(u64, @bitCast(st));
                    const ustep: u64 = @intCast(step_val);
                    trip_cnt = diff / ustep;
                }
            }
        }

        return CountedLoopInfo{
            .header_block_idx = header_idx,
            .latch_block_idx = l_idx,
            .induction_vreg = induction_vr.?,
            .step = step_val,
            .start_const = start_val,
            .limit_const = limit_val,
            .trip_count = trip_cnt,
            .cmp_op = cmp_op_tag,
        };
    }

    fn hasSideEffects(op: anytype) bool {
        return switch (op) {
            .i32_store, .i64_store, .f32_store, .f64_store, .i32_store8, .i32_store16, .i64_store8, .i64_store16, .i64_store32, .i32_load, .i64_load, .f32_load, .f64_load, .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u, .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u, .i32_div_s, .i32_div_u, .i32_rem_s, .i32_rem_u, .i64_div_s, .i64_div_u, .i64_rem_s, .i64_rem_u, .call, .call_indirect, .call_ref, .return_call, .return_call_indirect, .return_call_ref, .global_set, .table_set, .memory_grow, .memory_copy, .memory_fill, .atomic_load, .atomic_store, .atomic_wait32, .atomic_notify, .atomic_fence, .throw_exception, .rethrow_exception, .unreachable_trap, .ret, .br_table, .store_local, .load_local => true,
            else => false,
        };
    }

    fn hasExtraVreg(op: anytype) bool {
        return switch (op) {
            .select, .f32_fma, .f64_fma => true,
            else => false,
        };
    }

    fn bumpNextVregPastExisting(cfg: anytype) void {
        var max_vr: u16 = 0;
        var any = false;
        for (cfg.blocks.items) |b| {
            for (b.instructions.items) |ins| {
                inline for (.{ ins.dst, ins.src1, ins.src2 }) |op| {
                    if (op == .vreg) {
                        max_vr = @max(max_vr, op.vreg);
                        any = true;
                    }
                }
            }
        }
        if (any and cfg.next_vreg <= max_vr) {
            cfg.next_vreg = max_vr +| 1;
        }
    }

    fn phiBackedgeVreg(phi_instr: anytype, latch_idx: usize) ?u16 {
        const pred1: u32 = @truncate(phi_instr.extra);
        const pred2: u32 = @truncate(phi_instr.extra >> 32);
        if (pred1 == latch_idx and pred2 != latch_idx) {
            return if (phi_instr.src1 == .vreg) phi_instr.src1.vreg else null;
        }
        return if (phi_instr.src2 == .vreg) phi_instr.src2.vreg else null;
    }

    fn cloneUnrolledSteps(
        allocator: std.mem.Allocator,
        cfg: anytype,
        body_insts: anytype,
        phis: anytype,
        latch_idx: usize,
        unroll_multiplier: usize,
        out_buf: anytype,
    ) !void {
        var vreg_map = std.AutoHashMap(u32, u32).init(allocator);
        defer vreg_map.deinit();
        var step_dsts = std.AutoHashMap(u32, u32).init(allocator);
        defer step_dsts.deinit();

        var step: usize = 0;
        while (step < unroll_multiplier) : (step += 1) {
            step_dsts.clearRetainingCapacity();
            for (body_insts) |instr| {
                var cloned = instr;
                if (cloned.src1 == .vreg) {
                    if (vreg_map.get(cloned.src1.vreg)) |m| cloned.src1.vreg = @intCast(m);
                }
                if (cloned.src2 == .vreg) {
                    if (vreg_map.get(cloned.src2.vreg)) |m| cloned.src2.vreg = @intCast(m);
                }
                if (hasExtraVreg(cloned.op) and cloned.extra <= std.math.maxInt(u16)) {
                    if (vreg_map.get(@intCast(cloned.extra))) |m| cloned.extra = m;
                }
                if (cloned.dst == .vreg) {
                    const orig_dst = cloned.dst.vreg;
                    const new_vreg = try cfg.allocVreg();
                    try step_dsts.put(orig_dst, new_vreg);
                    cloned.dst.vreg = new_vreg;
                }
                try out_buf.append(allocator, cloned);
            }

            var dit = step_dsts.iterator();
            while (dit.next()) |e| {
                try vreg_map.put(e.key_ptr.*, e.value_ptr.*);
            }
            for (phis) |phi_instr| {
                if (phi_instr.dst != .vreg) continue;
                if (phiBackedgeVreg(phi_instr, latch_idx)) |back_vr| {
                    const next_val = vreg_map.get(back_vr) orelse back_vr;
                    try vreg_map.put(phi_instr.dst.vreg, next_val);
                }
            }
        }

        // Write back final iteration vreg values to original loop-carried vregs.
        var written = std.AutoHashMap(u32, void).init(allocator);
        defer written.deinit();
        for (body_insts) |instr| {
            if (instr.dst == .vreg) {
                const orig_dst = instr.dst.vreg;
                if (written.contains(orig_dst)) continue;
                if (vreg_map.get(orig_dst)) |final_mapped| {
                    if (final_mapped != orig_dst) {
                        try out_buf.append(allocator, .{
                            .op = .mov,
                            .dst = .{ .vreg = orig_dst },
                            .src1 = .{ .vreg = @intCast(final_mapped) },
                            .src2 = .none,
                            .wasm_pc = instr.wasm_pc,
                        });
                        try written.put(orig_dst, {});
                    }
                }
            }
        }
    }

    fn rewriteMainBoundForRemainder(
        body_insts: anytype,
        cmp_vreg: u16,
        new_limit: i64,
    ) bool {
        for (body_insts) |*ins| {
            if (ins.dst == .vreg and ins.dst.vreg == cmp_vreg and isCmpOp(ins.op)) {
                if (ins.src2 == .imm_i32) {
                    if (new_limit < std.math.minInt(i32) or new_limit > std.math.maxInt(i32)) return false;
                    ins.src2 = .{ .imm_i32 = @intCast(new_limit) };
                    return true;
                } else if (ins.src2 == .imm_i64) {
                    ins.src2 = .{ .imm_i64 = new_limit };
                    return true;
                } else if (ins.src2 == .vreg) {
                    const is_i64 = @backingInt(ins.op) >= @backingInt(@TypeOf(ins.op).i64_eq);
                    if (!is_i64 and new_limit >= std.math.minInt(i32) and new_limit <= std.math.maxInt(i32)) {
                        ins.src2 = .{ .imm_i32 = @intCast(new_limit) };
                        return true;
                    } else if (is_i64) {
                        ins.src2 = .{ .imm_i64 = new_limit };
                        return true;
                    }
                    return false;
                }
            }
        }
        return false;
    }

    /// Performs safe SSA loop unrolling by cloning body instructions, remapping vregs,
    /// preserving SSA phi nodes at loop headers, and handling non-multiple trip counts via epilogue blocks.
    pub fn performLoopUnrolling(allocator: std.mem.Allocator, cfg: anytype, factor: UnrollFactor) !usize {
        var unrolled_loops: usize = 0;
        const unroll_multiplier: usize = @backingInt(factor);
        bumpNextVregPastExisting(cfg);
        const orig_block_count = cfg.blocks.items.len;

        for (0..orig_block_count) |block_idx| {
            const loop_info = detectCountedLoop(cfg, block_idx) orelse continue;
            const latch_idx = loop_info.latch_block_idx;

            if (latch_idx == block_idx) {
                const block = &cfg.blocks.items[block_idx];
                if (block.instructions.items.len < 4) continue;
                if (block_idx == 0 and !block.is_loop_header) continue;

                const InstrT = @TypeOf(block.instructions.items[0]);
                var phis: std.ArrayListUnmanaged(InstrT) = .empty;
                defer phis.deinit(allocator);
                var body_insts: std.ArrayListUnmanaged(InstrT) = .empty;
                defer body_insts.deinit(allocator);

                var terminal_branch: ?InstrT = null;
                var branch_count: usize = 0;
                var unsafe_body = false;

                for (block.instructions.items) |instr| {
                    if (instr.op == .phi) {
                        if (body_insts.items.len > 0) {
                            unsafe_body = true;
                            break;
                        }
                        try phis.append(allocator, instr);
                    } else if (instr.op == .jump or instr.op == .branch_if) {
                        branch_count += 1;
                        terminal_branch = instr;
                    } else if (hasSideEffects(instr.op)) {
                        unsafe_body = true;
                        break;
                    } else if (instr.op != .nop) {
                        try body_insts.append(allocator, instr);
                    }
                }

                if (unsafe_body or branch_count != 1 or terminal_branch == null or body_insts.items.len == 0) continue;

                var need_epilogue = false;
                var rem_trips: u64 = 0;
                if (terminal_branch.?.op == .branch_if) {
                    const tc = loop_info.trip_count orelse continue;
                    if (tc < unroll_multiplier) continue;
                    rem_trips = tc % unroll_multiplier;
                    if (rem_trips != 0) need_epilogue = true;
                } else if (loop_info.trip_count) |tc| {
                    if (tc < unroll_multiplier or (tc % unroll_multiplier != 0)) continue;
                }

                var orig_snapshot: std.ArrayListUnmanaged(InstrT) = .empty;
                defer orig_snapshot.deinit(allocator);
                if (need_epilogue) {
                    try orig_snapshot.appendSlice(allocator, block.instructions.items);
                    const start_c = loop_info.start_const orelse continue;
                    const main_trips = loop_info.trip_count.? - rem_trips;
                    const main_limit = std.math.add(i64, start_c, @as(i64, @intCast(main_trips)) * loop_info.step) catch continue;
                    if (terminal_branch.?.src1 != .vreg) continue;
                    if (!rewriteMainBoundForRemainder(body_insts.items, terminal_branch.?.src1.vreg, main_limit)) continue;
                }

                var unrolled_buf: std.ArrayListUnmanaged(InstrT) = .empty;
                defer unrolled_buf.deinit(allocator);
                try unrolled_buf.appendSlice(allocator, phis.items);
                try cloneUnrolledSteps(allocator, cfg, body_insts.items, phis.items, latch_idx, unroll_multiplier, &unrolled_buf);
                try unrolled_buf.append(allocator, terminal_branch.?);

                if (need_epilogue) {
                    const orig_exit = cfg.blocks.items[block_idx].successors[1];
                    const rem_id = try cfg.newBlock();
                    var rem_blk = &cfg.blocks.items[rem_id];
                    rem_blk.is_loop_header = true;
                    rem_blk.terminator = cfg.blocks.items[block_idx].terminator;
                    rem_blk.successors = .{ rem_id, orig_exit };
                    for (orig_snapshot.items) |ins| {
                        var r_ins = ins;
                        if (r_ins.op == .phi) {
                            const p1: u32 = @truncate(r_ins.extra);
                            const p2: u32 = @truncate(r_ins.extra >> 32);
                            const new_p1: u32 = if (p1 == block_idx) rem_id else @intCast(block_idx);
                            const new_p2: u32 = if (p2 == block_idx) rem_id else @intCast(block_idx);
                            r_ins.extra = @as(u64, new_p1) | (@as(u64, new_p2) << 32);
                        } else if (r_ins.op == .branch_if or r_ins.op == .jump) {
                            if (r_ins.extra == block_idx) r_ins.extra = rem_id;
                        }
                        try rem_blk.instructions.append(r_ins);
                    }
                    try rem_blk.predecessors.append(@intCast(block_idx));
                    try rem_blk.predecessors.append(rem_id);
                    cfg.blocks.items[block_idx].successors[1] = rem_id;
                }

                cfg.blocks.items[block_idx].instructions.clearRetainingCapacity();
                try cfg.blocks.items[block_idx].instructions.appendSlice(unrolled_buf.items);
                unrolled_loops += 1;
            } else {
                // 2-block counted loop: header checks exit, latch holds scalar arithmetic body and jumps back.
                const tc = loop_info.trip_count orelse continue;
                if (tc < unroll_multiplier or (tc % unroll_multiplier != 0)) continue;
                const header_bb = &cfg.blocks.items[block_idx];
                const latch_bb = &cfg.blocks.items[latch_idx];
                if (latch_bb.predecessors.items.len != 1 or latch_bb.predecessors.items[0] != block_idx) continue;

                const InstrT = @TypeOf(latch_bb.instructions.items[0]);
                var phis: std.ArrayListUnmanaged(InstrT) = .empty;
                defer phis.deinit(allocator);
                for (header_bb.instructions.items) |ins| {
                    if (ins.op == .phi) try phis.append(allocator, ins);
                }

                var body_insts: std.ArrayListUnmanaged(InstrT) = .empty;
                defer body_insts.deinit(allocator);
                var terminal_jump: ?InstrT = null;
                var branch_count: usize = 0;
                var unsafe_body = false;

                for (latch_bb.instructions.items) |instr| {
                    if (instr.op == .jump) {
                        branch_count += 1;
                        terminal_jump = instr;
                    } else if (instr.op == .branch_if or instr.op == .phi or hasSideEffects(instr.op)) {
                        unsafe_body = true;
                        break;
                    } else if (instr.op != .nop) {
                        try body_insts.append(allocator, instr);
                    }
                }
                if (unsafe_body or branch_count != 1 or terminal_jump == null or body_insts.items.len == 0) continue;

                var unrolled_buf: std.ArrayListUnmanaged(InstrT) = .empty;
                defer unrolled_buf.deinit(allocator);
                try cloneUnrolledSteps(allocator, cfg, body_insts.items, phis.items, latch_idx, unroll_multiplier, &unrolled_buf);
                try unrolled_buf.append(allocator, terminal_jump.?);

                latch_bb.instructions.clearRetainingCapacity();
                try latch_bb.instructions.appendSlice(unrolled_buf.items);
                unrolled_loops += 1;
            }
        }

        return unrolled_loops;
    }
};
