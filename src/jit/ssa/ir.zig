//! ssa/ir.zig - SSA Graph and Optimization Pipeline
const std = @import("std");
const ir = @import("../ir.zig");
const telemetry = @import("../../debug/telemetry.zig");
const types = @import("types.zig");
pub const SsaType = types.SsaType;
pub const SsaOpcode = types.SsaOpcode;
pub const CompactIrOperand = types.CompactIrOperand;
pub const toCompact = types.toCompact;
pub const fromCompact = types.fromCompact;
pub const SsaValue = types.SsaValue;
pub const SsaInstruction = types.SsaInstruction;
pub const BasicBlock = types.BasicBlock;

pub const PreservedMeta = struct {
    orig_wasm_pc: u32,
    original_op: ?ir.IrOpcode,
    orig_dst: CompactIrOperand,
    orig_extra: u64,
    orig_alignment: u32,
    orig_mem_idx: u16,
    inlined_safepoint: u64,
    skip_bounds_check: bool,
    sib_scale: u2,
};

pub const SsaIr = struct {
    allocator: std.mem.Allocator,
    blocks: std.ArrayList(*BasicBlock) = .empty,
    extra_args: std.ArrayList(u16) = .empty,
    preserved_meta: std.ArrayList(PreservedMeta) = .empty,
    next_val_id: u32 = 0,
    max_loop_depth: u32 = 32,
    licm_instruction_budget: usize = 10000,
    dominance_step_budget: usize = 20000,
    compiler_timeout_ms: i64 = 100,
    start_time_ms: i64 = 0,

    pub fn init(allocator: std.mem.Allocator) SsaIr {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *SsaIr) void {
        for (self.blocks.items) |b| {
            b.deinit();
            self.allocator.destroy(b);
        }
        self.blocks.deinit(self.allocator);
        self.extra_args.deinit(self.allocator);
        self.preserved_meta.deinit(self.allocator);
    }

    pub fn createBlock(self: *SsaIr) !*BasicBlock {
        const b = try self.allocator.create(BasicBlock);
        errdefer self.allocator.destroy(b);
        b.* = BasicBlock.init(self.allocator, @intCast(self.blocks.items.len));
        try self.blocks.append(self.allocator, b);
        return b;
    }

    pub fn computeDominators(self: *SsaIr) !void {
        if (self.blocks.items.len == 0) return;

        for (self.blocks.items) |b| {
            b.idom = null;
            b.dom_children.clearRetainingCapacity();
        }

        const start_block = self.blocks.items[0];
        start_block.idom = start_block;

        var visited = try std.DynamicBitSet.initEmpty(self.allocator, self.blocks.items.len);
        defer visited.deinit();

        var post_order = std.ArrayList(*BasicBlock).empty;
        defer post_order.deinit(self.allocator);

        try self.buildPostOrder(start_block, &visited, &post_order);

        var post_order_index = try self.allocator.alloc(usize, self.blocks.items.len);
        defer self.allocator.free(post_order_index);
        @memset(post_order_index, 0);
        for (post_order.items, 0..) |b, idx| {
            post_order_index[b.id] = idx;
        }

        var changed = true;
        var iterations: usize = 0;
        const max_iterations = 1000;

        while (changed and iterations < max_iterations) {
            changed = false;
            iterations += 1;

            var i: usize = post_order.items.len;
            while (i > 0) {
                i -= 1;
                const b = post_order.items[i];
                if (b.id == start_block.id) continue;

                var new_idom: ?*BasicBlock = null;
                for (b.predecessors.items) |pred| {
                    if (pred.idom != null) {
                        new_idom = pred;
                        break;
                    }
                }

                if (new_idom) |first_pred| {
                    var resolved_idom = first_pred;
                    for (b.predecessors.items) |pred| {
                        if (pred.id == first_pred.id) continue;
                        if (pred.idom != null) {
                            resolved_idom = self.intersect(pred, resolved_idom, post_order_index);
                        }
                    }

                    if (b.idom != resolved_idom) {
                        b.idom = resolved_idom;
                        changed = true;
                    }
                }
            }
        }

        start_block.idom = null;

        for (self.blocks.items) |b| {
            if (b.idom) |parent| {
                try parent.dom_children.append(self.allocator, b);
            }
        }
    }

    fn buildPostOrder(self: *SsaIr, block: *BasicBlock, visited: *std.DynamicBitSet, post_order: *std.ArrayList(*BasicBlock)) !void {
        if (visited.isSet(block.id)) return;
        visited.set(block.id);
        for (block.successors.items) |succ| {
            try self.buildPostOrder(succ, visited, post_order);
        }
        try post_order.append(self.allocator, block);
    }

    fn intersect(self: *const SsaIr, b1: *BasicBlock, b2: *BasicBlock, post_order_index: []const usize) *BasicBlock {
        _ = self;
        var finger1 = b1;
        var finger2 = b2;
        while (post_order_index[finger1.id] != post_order_index[finger2.id]) {
            while (post_order_index[finger1.id] < post_order_index[finger2.id]) {
                finger1 = finger1.idom.?;
            }
            while (post_order_index[finger2.id] < post_order_index[finger1.id]) {
                finger2 = finger2.idom.?;
            }
        }
        return finger1;
    }

    const ConstDef = struct {
        imm: u64,
        block: *BasicBlock,
        instr_idx: usize,
    };

    fn isDominatedBy(def_block: *BasicBlock, def_idx: usize, use_block: *BasicBlock, use_idx: usize) bool {
        if (def_block.id == use_block.id) return def_idx < use_idx;
        var curr: ?*BasicBlock = use_block.idom;
        while (curr) |c| {
            if (c.id == def_block.id) return true;
            curr = c.idom;
        }
        return false;
    }

    pub fn getConstantValue(self: *const SsaIr, val: SsaValue) ?u64 {
        var found: ?u64 = null;
        for (self.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                if (inst.dst) |d| {
                    if (d.id == val.id) {
                        if (inst.op != .constant or found != null) return null;
                        found = inst.imm;
                    }
                }
            }
        }
        return found;
    }

    pub fn foldConstants(self: *SsaIr) void {
        var def_counts = std.AutoHashMap(u32, u32).init(self.allocator);
        defer def_counts.deinit();
        var const_defs = std.AutoHashMap(u32, ConstDef).init(self.allocator);
        defer const_defs.deinit();

        for (self.blocks.items) |block| {
            for (block.instructions.items, 0..) |inst, idx| {
                if (inst.dst) |d| {
                    const prev = def_counts.get(d.id) orelse 0;
                    def_counts.put(d.id, prev + 1) catch return;
                    if (inst.op == .constant and prev == 0) {
                        const_defs.put(d.id, .{
                            .imm = inst.imm,
                            .block = block,
                            .instr_idx = idx,
                        }) catch return;
                    } else if (prev > 0) {
                        _ = const_defs.remove(d.id);
                    }
                }
            }
        }

        for (self.blocks.items) |block| {
            var i: usize = 0;
            while (i < block.instructions.items.len) : (i += 1) {
                const inst = &block.instructions.items[i];
                if (inst.op != .add and inst.op != .sub and inst.op != .mul) continue;
                const dst_val = inst.dst orelse continue;
                if (dst_val.ty != .i32 and dst_val.ty != .i64) continue;
                if (inst.args[0]) |arg0| {
                    if ((def_counts.get(arg0.id) orelse 0) != 1) continue;
                    const c0 = const_defs.get(arg0.id) orelse continue;
                    if (!isDominatedBy(c0.block, c0.instr_idx, block, i)) continue;
                    if (inst.args[1]) |arg1| {
                        if ((def_counts.get(arg1.id) orelse 0) != 1) continue;
                        const c1 = const_defs.get(arg1.id) orelse continue;
                        if (!isDominatedBy(c1.block, c1.instr_idx, block, i)) continue;
                        const raw_res: u64 = switch (inst.op) {
                            .add => c0.imm +% c1.imm,
                            .sub => c0.imm -% c1.imm,
                            .mul => c0.imm *% c1.imm,
                            else => unreachable,
                        };
                        const masked_res: u64 = if (dst_val.ty == .i32)
                            @as(u64, @as(u32, @truncate(raw_res)))
                        else
                            raw_res;
                        inst.* = .{
                            .op = .constant,
                            .dst = inst.dst,
                            .imm = masked_res,
                        };
                    }
                }
            }
        }
    }

    fn isPureSsaArith(op: SsaOpcode) bool {
        return switch (op) {
            .add, .sub, .mul => true,
            else => false,
        };
    }

    const CseKey = struct {
        op: SsaOpcode,
        ty: SsaType,
        args: [3]?SsaValue,
        imm: u64,
    };

    pub fn eliminateCommonSubexpressions(self: *SsaIr, allocator: std.mem.Allocator) !void {
        _ = allocator;
        var def_counts = std.AutoHashMap(u32, u32).init(self.allocator);
        defer def_counts.deinit();
        for (self.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                if (inst.dst) |d| {
                    const prev = def_counts.get(d.id) orelse 0;
                    try def_counts.put(d.id, prev + 1);
                }
            }
        }

        var value_map = std.AutoHashMap(CseKey, SsaValue).init(self.allocator);
        defer value_map.deinit();

        var has_dom_tree = false;
        for (self.blocks.items) |block| {
            if (block.dom_children.items.len > 0) {
                has_dom_tree = true;
                break;
            }
        }

        if (has_dom_tree and self.blocks.items.len > 0) {
            try self.cseDomWalk(self.blocks.items[0], &value_map, &def_counts);
        } else {
            for (self.blocks.items) |block| {
                value_map.clearRetainingCapacity();
                try self.cseBlock(block, &value_map, null, &def_counts);
            }
        }
    }

    fn cseDomWalk(
        self: *SsaIr,
        block: *BasicBlock,
        value_map: *std.AutoHashMap(CseKey, SsaValue),
        def_counts: *const std.AutoHashMap(u32, u32),
    ) !void {
        var added_keys: std.ArrayList(CseKey) = .empty;
        defer {
            for (added_keys.items) |k| {
                _ = value_map.remove(k);
            }
            added_keys.deinit(self.allocator);
        }

        try self.cseBlock(block, value_map, &added_keys, def_counts);
        for (block.dom_children.items) |child| {
            try self.cseDomWalk(child, value_map, def_counts);
        }
    }

    fn cseBlock(
        self: *SsaIr,
        block: *BasicBlock,
        value_map: *std.AutoHashMap(CseKey, SsaValue),
        added_keys: ?*std.ArrayList(CseKey),
        def_counts: *const std.AutoHashMap(u32, u32),
    ) !void {
        var i: usize = 0;
        while (i < block.instructions.items.len) {
            const inst = &block.instructions.items[i];
            if (!isPureSsaArith(inst.op)) {
                i += 1;
                continue;
            }

            const dst = inst.dst orelse {
                i += 1;
                continue;
            };
            if ((def_counts.get(dst.id) orelse 0) != 1) {
                i += 1;
                continue;
            }
            var args_single = true;
            for (inst.args) |a_opt| {
                if (a_opt) |a| {
                    if ((def_counts.get(a.id) orelse 0) > 1) {
                        args_single = false;
                        break;
                    }
                }
            }
            if (!args_single) {
                i += 1;
                continue;
            }

            const key = CseKey{
                .op = inst.op,
                .ty = dst.ty,
                .args = inst.args,
                .imm = inst.imm,
            };

            if (value_map.get(key)) |existing_val| {
                try self.replaceValueUsages(dst, existing_val);
                _ = block.instructions.orderedRemove(i);
                continue;
            } else {
                try value_map.put(key, dst);
                if (added_keys) |keys| {
                    try keys.append(self.allocator, key);
                }
            }
            i += 1;
        }
    }

    fn hasExtraVregOp(orig_op: ir.IrOpcode) bool {
        return switch (orig_op) {
            .atomic_wait32, .select, .memory_copy, .memory_fill, .f32_fma, .f64_fma, .array_set, .gc_array_set => true,
            else => false,
        };
    }

    fn replaceValueUsages(self: *SsaIr, old: SsaValue, new: SsaValue) !void {
        for (self.blocks.items) |block| {
            for (block.instructions.items) |*inst| {
                for (&inst.args) |*arg| {
                    if (arg.*) |a| {
                        if (a.id == old.id) {
                            arg.* = new;
                        }
                    }
                }
                if (inst.orig_src1.tag == 1 and inst.orig_src1.val == old.id) {
                    inst.orig_src1.val = new.id;
                }
                if (inst.orig_src2.tag == 1 and inst.orig_src2.val == old.id) {
                    inst.orig_src2.val = new.id;
                }
                if (inst.original_op) |orig_op| {
                    if (hasExtraVregOp(orig_op) and inst.orig_extra == old.id) {
                        inst.orig_extra = new.id;
                    }
                }
                if (inst.orig_arg_len > 0 and inst.orig_arg_start < self.extra_args.items.len) {
                    const end_idx = @min(self.extra_args.items.len, @as(usize, inst.orig_arg_start) + @as(usize, inst.orig_arg_len));
                    for (self.extra_args.items[inst.orig_arg_start..end_idx]) |*ev| {
                        if (ev.* == old.id) ev.* = @intCast(new.id);
                    }
                }
            }
        }
    }

    fn isControlSsaInst(inst: SsaInstruction) bool {
        if (inst.op == .jump or inst.op == .branch or inst.op == .ret) return true;
        if (inst.op == .other) {
            if (inst.original_op) |orig| {
                return switch (orig) {
                    .jump, .branch_if, .br_table, .ret, .unreachable_trap, .throw_exception, .rethrow_exception => true,
                    else => false,
                };
            }
        }
        return false;
    }

    fn findPreHeaderInsertPos(ph: *const BasicBlock) usize {
        var pos = ph.instructions.items.len;
        if (pos > 0 and isControlSsaInst(ph.instructions.items[pos - 1])) {
            pos -= 1;
            if (pos > 0) {
                const prev = ph.instructions.items[pos - 1];
                if (prev.op == .other and prev.original_op != null) {
                    switch (prev.original_op.?) {
                        .i32_eqz, .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u, .i64_eqz, .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u, .f32_lt, .f32_gt, .f32_le, .f32_ge, .f64_lt, .f64_gt, .f64_le, .f64_ge => {
                            pos -= 1;
                        },
                        else => {},
                    }
                }
            }
        }
        return pos;
    }

    pub fn performLicm(self: *SsaIr, allocator: std.mem.Allocator) !void {
        self.start_time_ms = @intCast(telemetry.getNsTimestamp() / 1_000_000);

        var loop_blocks = std.AutoHashMap(u32, void).init(allocator);
        defer loop_blocks.deinit();

        var instructions_processed: usize = 0;
        var dom_steps: usize = 0;

        for (self.blocks.items) |block| {
            for (block.successors.items) |succ| {
                if (try self.dominates(succ, block, &dom_steps)) {
                    loop_blocks.clearRetainingCapacity();
                    var collect_steps: usize = 0;
                    try self.collectLoopBlocks(block, succ, &loop_blocks, &collect_steps);

                    var pre_header: ?*BasicBlock = null;
                    var outside_preds: usize = 0;
                    for (succ.predecessors.items) |pred| {
                        if (!loop_blocks.contains(pred.id)) {
                            pre_header = pred;
                            outside_preds += 1;
                        }
                    }

                    // Do not hoist if multiple entry edges or critical edge (branch/br_table preheader)
                    const safe_ph = (outside_preds == 1 and pre_header != null and
                        pre_header.?.successors.items.len <= 1 and
                        pre_header.?.terminator != .branch and
                        pre_header.?.terminator != .br_table);

                    if (safe_ph) {
                        const ph = pre_header.?;
                        var i: usize = 0;
                        while (i < succ.instructions.items.len) {
                            instructions_processed += 1;
                            if (instructions_processed > self.licm_instruction_budget) {
                                return error.CompilerBudgetExceeded;
                            }
                            if (@as(i64, @intCast(telemetry.getNsTimestamp() / 1_000_000)) - self.start_time_ms >= self.compiler_timeout_ms) {
                                return error.CompilerTimeout;
                            }

                            const inst = &succ.instructions.items[i];
                            var invariant = true;
                            for (inst.args) |arg| {
                                if (arg) |a| {
                                    if (self.isDefinedInLoop(a, &loop_blocks)) {
                                        invariant = false;
                                        break;
                                    }
                                }
                            }

                            const can_hoist = (inst.op == .add or inst.op == .sub or inst.op == .mul or inst.op == .constant);
                            if (invariant and can_hoist and inst.dst != null and
                                self.countDefsInLoop(inst.dst.?, &loop_blocks) == 1 and
                                self.countDefsTotal(inst.dst.?) == 1)
                            {
                                const insert_pos = findPreHeaderInsertPos(ph);
                                try ph.instructions.insert(allocator, insert_pos, inst.*);
                                _ = succ.instructions.orderedRemove(i);
                                continue;
                            }
                            i += 1;
                        }
                    }
                }
            }
        }
    }

    pub fn dominatesBlock(self: *const SsaIr, a: *BasicBlock, b: *BasicBlock, step_count: *usize) !bool {
        return self.dominates(a, b, step_count);
    }

    fn dominates(self: *const SsaIr, a: *BasicBlock, b: *BasicBlock, step_count: *usize) !bool {
        var curr: ?*BasicBlock = b;
        while (curr) |c| {
            step_count.* += 1;
            if (step_count.* > self.dominance_step_budget) {
                return error.CompilerBudgetExceeded;
            }
            if (@as(i64, @intCast(telemetry.getNsTimestamp() / 1_000_000)) - self.start_time_ms >= self.compiler_timeout_ms) {
                return error.CompilerTimeout;
            }
            if (c.id == a.id) return true;
            curr = c.idom;
        }
        return false;
    }

    fn collectLoopBlocks(
        self: *const SsaIr,
        pred: *BasicBlock,
        header: *BasicBlock,
        loop: *std.AutoHashMap(u32, void),
        step_count: *usize,
    ) !void {
        try loop.put(header.id, {});
        if (pred.id == header.id) return;

        try loop.put(pred.id, {});
        var stack: std.ArrayList(*BasicBlock) = .empty;
        defer stack.deinit(loop.allocator);
        try stack.append(loop.allocator, pred);

        while (stack.items.len > 0) {
            step_count.* += 1;
            if (step_count.* > self.dominance_step_budget) {
                return error.CompilerBudgetExceeded;
            }
            if (@as(i64, @intCast(telemetry.getNsTimestamp() / 1_000_000)) - self.start_time_ms >= self.compiler_timeout_ms) {
                return error.CompilerTimeout;
            }
            const curr = stack.pop().?;

            if (stack.items.len > self.max_loop_depth) {
                return error.CompilerBudgetExceeded;
            }

            for (curr.predecessors.items) |p| {
                if (!loop.contains(p.id) and try self.dominates(header, p, step_count)) {
                    try loop.put(p.id, {});
                    try stack.append(loop.allocator, p);
                }
            }
        }
    }

    fn isDefinedInLoop(self: *const SsaIr, val: SsaValue, loop: *const std.AutoHashMap(u32, void)) bool {
        return self.countDefsInLoop(val, loop) > 0;
    }

    fn countDefsInLoop(self: *const SsaIr, val: SsaValue, loop: *const std.AutoHashMap(u32, void)) usize {
        var count: usize = 0;
        for (self.blocks.items) |block| {
            if (!loop.contains(block.id)) continue;
            for (block.instructions.items) |inst| {
                if (inst.dst) |dst| {
                    if (dst.id == val.id) count += 1;
                }
            }
        }
        return count;
    }

    fn countDefsTotal(self: *const SsaIr, val: SsaValue) usize {
        var count: usize = 0;
        for (self.blocks.items) |block| {
            for (block.instructions.items) |inst| {
                if (inst.dst) |dst| {
                    if (dst.id == val.id) count += 1;
                }
            }
        }
        return count;
    }

    pub fn isPureRemovable(inst: *const SsaInstruction) bool {
        return switch (inst.op) {
            .constant, .add, .sub, .mul => true,
            .other => if (inst.original_op) |orig| switch (orig) {
                .const_i32, .const_i64, .const_f32, .const_f64, .mov, .load_local, .i32_add, .i32_sub, .i32_mul, .i32_and, .i32_or, .i32_xor, .i32_shl, .i32_shr_s, .i32_shr_u, .i32_rotl, .i32_rotr, .i32_clz, .i32_ctz, .i32_popcnt, .i32_eqz, .i64_add, .i64_sub, .i64_mul, .i64_and, .i64_or, .i64_xor, .i64_shl, .i64_shr_s, .i64_shr_u, .i64_rotl, .i64_rotr, .i64_clz, .i64_ctz, .i64_popcnt, .i64_eqz, .f32_add, .f32_sub, .f32_mul, .f32_div, .f64_add, .f64_sub, .f64_mul, .f64_div, .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u, .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u => true,
                else => false,
            } else false,
            else => false,
        };
    }

    fn incrementUseCount(uses: *std.AutoHashMap(u32, u32), val_id: u32) !void {
        const entry = try uses.getOrPut(val_id);
        if (!entry.found_existing) entry.value_ptr.* = 0;
        entry.value_ptr.* += 1;
    }

    pub fn performDce(self: *SsaIr, allocator: std.mem.Allocator) !void {
        var uses = std.AutoHashMap(u32, u32).init(allocator);
        defer uses.deinit();

        while (true) {
            uses.clearRetainingCapacity();
            for (self.blocks.items) |block| {
                for (block.instructions.items) |inst| {
                    for (inst.args) |arg| {
                        if (arg) |a| {
                            try incrementUseCount(&uses, a.id);
                        }
                    }
                    if (inst.op == .other) {
                        if (inst.orig_src1.tag == 1 and inst.args[0] == null) {
                            try incrementUseCount(&uses, @intCast(inst.orig_src1.val));
                        }
                        if (inst.orig_src2.tag == 1 and inst.args[1] == null) {
                            try incrementUseCount(&uses, @intCast(inst.orig_src2.val));
                        }
                        if (inst.original_op) |orig_op| {
                            if (hasExtraVregOp(orig_op) and inst.args[2] == null and inst.orig_extra <= std.math.maxInt(u16)) {
                                try incrementUseCount(&uses, @intCast(inst.orig_extra));
                            }
                        }
                    }
                    if (inst.orig_arg_len > 0 and inst.orig_arg_start < self.extra_args.items.len) {
                        const end_idx = @min(self.extra_args.items.len, @as(usize, inst.orig_arg_start) + @as(usize, inst.orig_arg_len));
                        for (self.extra_args.items[inst.orig_arg_start..end_idx]) |ev| {
                            try incrementUseCount(&uses, ev);
                        }
                    }
                }
            }

            var changed = false;
            for (self.blocks.items) |block| {
                var i: usize = 0;
                while (i < block.instructions.items.len) {
                    const inst = &block.instructions.items[i];
                    if (inst.dst) |dst| {
                        const num_uses = uses.get(dst.id) orelse 0;
                        if (num_uses == 0 and isPureRemovable(inst)) {
                            _ = block.instructions.orderedRemove(i);
                            changed = true;
                            continue;
                        }
                    }
                    i += 1;
                }
            }

            if (!changed) break;
        }
    }

    pub fn performEscapeAnalysis(self: *SsaIr, allocator: std.mem.Allocator) !void {
        return @import("escape.zig").performEscapeAnalysis(self, allocator);
    }

    pub fn performScalarization(self: *SsaIr, allocator: std.mem.Allocator, module: ?*const @import("../../module.zig").Module) !void {
        return @import("scalarize.zig").performScalarization(self, allocator, module);
    }

    pub fn elideRedundantFences(self: *SsaIr, allocator: std.mem.Allocator) !usize {
        return @import("fence_elision.zig").elideRedundantFences(self, allocator);
    }
};
