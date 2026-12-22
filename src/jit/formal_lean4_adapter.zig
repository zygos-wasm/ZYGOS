const std = @import("std");
const ir = @import("ir.zig");
const formal_lean4 = @import("formal_lean4.zig");
const module_pkg = @import("../module.zig");
const seq_mod = @import("formal_lean4_seq.zig");

const Lean4Exporter = formal_lean4.Lean4Exporter;
const SeqOp = seq_mod.SeqOp;

/// How one IR opcode projects onto the Lean SSA model. The model vocabulary
/// (SSAOp in formal_lean4.zig) has exactly seven constructors, so most
/// opcodes have no faithful projection and are reported, never approximated.
pub const OpClass = enum {
    add,
    sub,
    mul,
    div,
    load,
    store,
    phi,
    /// A control transfer. It projects through the block's successor record,
    /// which the adapter emits as one branch operation per successor.
    control,
    unrepresentable,
};

/// Classifies an IR opcode by exact identity. Anything whose semantics are
/// richer than the model constructor of the same name (an atomic
/// read-modify-write is not a plain add, a remainder is not a division, a
/// trapping conversion is not an arithmetic operation) is unrepresentable.
pub fn classifyOpcode(op: ir.IrOpcode) OpClass {
    return switch (op) {
        .i32_add, .i64_add, .f32_add, .f64_add => .add,
        .i32_sub, .i64_sub, .f32_sub, .f64_sub => .sub,
        .i32_mul, .i64_mul, .f32_mul, .f64_mul => .mul,
        .i32_div_s, .i32_div_u, .i64_div_s, .i64_div_u, .f32_div, .f64_div => .div,
        .i32_load,
        .i64_load,
        .f32_load,
        .f64_load,
        .i32_load8_s,
        .i32_load8_u,
        .i32_load16_s,
        .i32_load16_u,
        .i64_load8_s,
        .i64_load8_u,
        .i64_load16_s,
        .i64_load16_u,
        .i64_load32_s,
        .i64_load32_u,
        => .load,
        .i32_store,
        .i64_store,
        .f32_store,
        .f64_store,
        .i32_store8,
        .i32_store16,
        .i64_store8,
        .i64_store16,
        .i64_store32,
        => .store,
        .phi => .phi,
        .jump, .branch_if, .br_table => .control,
        .const_i32,
        .const_i64,
        .const_f32,
        .const_f64,
        .mov,
        .load_local,
        .store_local,
        .i32_rem_s,
        .i32_rem_u,
        .i32_and,
        .i32_or,
        .i32_xor,
        .i32_shl,
        .i32_shr_s,
        .i32_shr_u,
        .i32_rotl,
        .i32_rotr,
        .i32_clz,
        .i32_ctz,
        .i32_popcnt,
        .i32_eqz,
        .i64_rem_s,
        .i64_rem_u,
        .i64_and,
        .i64_or,
        .i64_xor,
        .i64_shl,
        .i64_shr_s,
        .i64_shr_u,
        .i64_rotl,
        .i64_rotr,
        .i64_clz,
        .i64_ctz,
        .i64_popcnt,
        .i64_eqz,
        .f32_min,
        .f32_max,
        .f32_copysign,
        .f32_abs,
        .f32_neg,
        .f32_sqrt,
        .f32_ceil,
        .f32_floor,
        .f32_trunc,
        .f32_nearest,
        .f64_min,
        .f64_max,
        .f64_copysign,
        .f64_abs,
        .f64_neg,
        .f64_sqrt,
        .f64_ceil,
        .f64_floor,
        .f64_trunc,
        .f64_nearest,
        .i32_eq,
        .i32_ne,
        .i32_lt_s,
        .i32_lt_u,
        .i32_gt_s,
        .i32_gt_u,
        .i32_le_s,
        .i32_le_u,
        .i32_ge_s,
        .i32_ge_u,
        .i64_eq,
        .i64_ne,
        .i64_lt_s,
        .i64_lt_u,
        .i64_gt_s,
        .i64_gt_u,
        .i64_le_s,
        .i64_le_u,
        .i64_ge_s,
        .i64_ge_u,
        .f32_eq,
        .f32_ne,
        .f32_lt,
        .f32_gt,
        .f32_le,
        .f32_ge,
        .f64_eq,
        .f64_ne,
        .f64_lt,
        .f64_gt,
        .f64_le,
        .f64_ge,
        .i32_wrap_i64,
        .i64_extend_i32_s,
        .i32_extend8_s,
        .i32_extend16_s,
        .i64_extend8_s,
        .i64_extend16_s,
        .i64_extend32_s,
        .i64_extend_i32_u,
        .f32_convert_i32_s,
        .f32_convert_i32_u,
        .f64_convert_i32_s,
        .f64_convert_i32_u,
        .f32_convert_i64_s,
        .f64_convert_i64_s,
        .i32_trunc_f32_s,
        .i32_trunc_f64_s,
        .f64_promote_f32,
        .f32_demote_f64,
        .i32_reinterpret_f32,
        .f32_reinterpret_i32,
        .i64_reinterpret_f64,
        .f64_reinterpret_i64,
        .memory_size,
        .memory_grow,
        .memory_copy,
        .memory_fill,
        .call,
        .call_indirect,
        .call_ref,
        .return_call,
        .return_call_indirect,
        .return_call_ref,
        .ret,
        .unreachable_trap,
        .select,
        .drop,
        .global_get,
        .global_set,
        .table_get,
        .table_set,
        .struct_new,
        .struct_get,
        .struct_set,
        .array_new,
        .array_get,
        .array_set,
        .array_len,
        .ref_test,
        .ref_cast,
        .ref_func,
        .ref_null,
        .ref_as_non_null,
        .nop,
        .simd_v128_load,
        .simd_v128_const,
        .simd_i8x16_add,
        .simd_v128_and,
        .simd_v128_or,
        .simd_v128_xor,
        .simd_v128_not,
        .f32_fma,
        .f64_fma,
        .simd_f32x4_fma,
        .avx512_vpopcntdq,
        .avx512_vpternlogd,
        .avx512_vpmaddwd,
        .atomic_wait32,
        .atomic_notify,
        .atomic_fence,
        .throw_exception,
        .rethrow_exception,
        .load_exception_param,
        .store_exception_param,
        .try_begin,
        .try_end,
        .clear_exception,
        .check_exception_tag,
        .check_exception_unwind,
        .gc_struct_new,
        .gc_array_new,
        .gc_struct_get,
        .gc_array_get,
        .gc_struct_set,
        .gc_array_set,
        .atomic_load,
        .atomic_load8_u,
        .atomic_load16_u,
        .atomic_load32_u,
        .atomic_store,
        .atomic_store8,
        .atomic_store16,
        .atomic_store32,
        .atomic_rmw_add,
        .atomic_rmw8_add_u,
        .atomic_rmw16_add_u,
        .atomic_rmw32_add_u,
        .tls_base,
        .other,
        => .unrepresentable,
    };
}

/// One opcode the model cannot represent, with how many instructions of it
/// the export met. Unrepresentable instructions are counted and named here,
/// never silently dropped.
pub const UnrepresentableCount = struct {
    op: ir.IrOpcode,
    count: usize = 0,
};

/// What one graph export did: blocks written to the exporter, instructions
/// projected onto the model, branch edges emitted, and every instruction
/// that had no projection, aggregated by opcode. The accounting closes:
/// instructions_projected + unrepresentableTotal() equals the number of
/// instructions in the graph.
pub const GraphExportReport = struct {
    blocks_exported: usize = 0,
    instructions_projected: usize = 0,
    branch_edges: usize = 0,
    unrepresentable: std.ArrayList(UnrepresentableCount) = .empty,

    pub fn deinit(self: *GraphExportReport, allocator: std.mem.Allocator) void {
        self.unrepresentable.deinit(allocator);
    }

    pub fn unrepresentableTotal(self: *const GraphExportReport) usize {
        var total: usize = 0;
        for (self.unrepresentable.items) |entry| total += entry.count;
        return total;
    }

    pub fn countFor(self: *const GraphExportReport, op: ir.IrOpcode) usize {
        for (self.unrepresentable.items) |entry| {
            if (entry.op == op) return entry.count;
        }
        return 0;
    }

    fn recordUnrepresentable(self: *GraphExportReport, allocator: std.mem.Allocator, op: ir.IrOpcode) !void {
        for (self.unrepresentable.items) |*entry| {
            if (entry.op == op) {
                entry.count += 1;
                return;
            }
        }
        try self.unrepresentable.append(allocator, .{ .op = op, .count = 1 });
    }
};

/// Projects one block's instructions onto the model, in emission
/// order, recording the outcome in the report: every instruction is
/// either projected here or counted by name as unrepresentable.
/// Control transfers emit no operation of their own; their targets are
/// appended from the block's successor record, the one place every
/// transfer kind records its targets. The phi payload borrows nothing:
/// the predecessor list is copied into the sequence.
fn projectBlockOps(
    allocator: std.mem.Allocator,
    bb: *const ir.BasicBlock,
    report: *GraphExportReport,
    seq: *std.ArrayList(SeqOp),
) !void {
    for (bb.instructions.items) |instr| {
        const class = classifyOpcode(instr.op);
        switch (class) {
            .add => try seq.append(allocator, .add),
            .sub => try seq.append(allocator, .sub),
            .mul => try seq.append(allocator, .mul),
            .div => try seq.append(allocator, .div),
            .load => try seq.append(allocator, .{ .load = instr.extra }),
            .store => try seq.append(allocator, .{ .store = instr.extra }),
            .phi => try seq.append(allocator, .{ .phi = try allocator.dupe(u32, bb.predecessors.items) }),
            // A control transfer emits no operation of its own; its
            // targets are emitted below from the successor record.
            .control => {},
            .unrepresentable => try report.recordUnrepresentable(allocator, instr.op),
        }
        if (class != .unrepresentable) report.instructions_projected += 1;
    }

    for (bb.successors) |maybe_succ| {
        if (maybe_succ) |succ| {
            try seq.append(allocator, .{ .branch = succ });
            report.branch_edges += 1;
        }
    }
    for (bb.extra_successors.items) |succ| {
        try seq.append(allocator, .{ .branch = succ });
        report.branch_edges += 1;
    }
}

/// Projects a control-flow graph into the Lean exporter, one definition per
/// block, named block_<func_id>_<block id> so several functions can share a
/// single output. The caller emits the model preamble first. Operands other
/// than the memory offset (load/store) and the predecessor list (phi) have no
/// counterpart in the model and are not carried over; control transfers are
/// emitted from the block's successor record, the one place every transfer
/// kind records its targets.
pub fn exportGraph(
    allocator: std.mem.Allocator,
    exporter: *Lean4Exporter,
    func_id: usize,
    cfg: *const ir.ControlFlowGraph,
) !GraphExportReport {
    var report = GraphExportReport{};
    errdefer report.deinit(allocator);

    var op_names: std.ArrayList([]const u8) = .empty;
    defer {
        for (op_names.items) |name| allocator.free(name);
        op_names.deinit(allocator);
    }

    var seq: std.ArrayList(SeqOp) = .empty;
    defer {
        seq_mod.freeSeqPayloads(allocator, seq.items);
        seq.deinit(allocator);
    }

    for (cfg.blocks.items) |*bb| {
        for (op_names.items) |name| allocator.free(name);
        op_names.clearRetainingCapacity();
        seq_mod.freeSeqPayloads(allocator, seq.items);
        seq.clearRetainingCapacity();

        try projectBlockOps(allocator, bb, &report, &seq);
        for (seq.items) |op| {
            try op_names.append(allocator, try op.nameText(allocator));
        }

        try exporter.exportBlockDynamicQualified(func_id, bb.id, op_names.items);
        report.blocks_exported += 1;
    }

    return report;
}

/// The projection of one function's graph as the theorem generator
/// consumes it: the projected operation sequence, in emission order,
/// alongside the export report of the same walk. The two artifacts of
/// one projection cannot disagree: they come from the same walk.
pub const GraphProjection = struct {
    seq: []SeqOp = &.{},
    report: GraphExportReport = .{},

    pub fn deinit(self: *GraphProjection, allocator: std.mem.Allocator) void {
        seq_mod.freeSeqPayloads(allocator, self.seq);
        if (self.seq.len > 0) allocator.free(self.seq);
        self.report.deinit(allocator);
    }
};

/// Projects a whole graph without writing it anywhere: the sequence
/// and the report of the projection, for callers (the theorem
/// generator) that consume the projection itself rather than the
/// exported block definitions.
pub fn projectGraph(
    allocator: std.mem.Allocator,
    cfg: *const ir.ControlFlowGraph,
) !GraphProjection {
    var projection = GraphProjection{};
    errdefer projection.deinit(allocator);

    var seq: std.ArrayList(SeqOp) = .empty;
    defer {
        seq_mod.freeSeqPayloads(allocator, seq.items);
        seq.deinit(allocator);
    }

    for (cfg.blocks.items) |*bb| {
        try projectBlockOps(allocator, bb, &projection.report, &seq);
        projection.report.blocks_exported += 1;
    }

    projection.seq = try seq.toOwnedSlice(allocator);
    return projection;
}

/// Generates the preservation theorems for one function's graph,
/// feeding the theorem generator with the graph's own projection.
/// This is the graph-fed entry point of the generator: no operation
/// name is ever written by hand for a real function.
pub fn generateGraphTheorem(
    allocator: std.mem.Allocator,
    func_name: []const u8,
    cfg: *const ir.ControlFlowGraph,
) ![]const u8 {
    var projection = try projectGraph(allocator, cfg);
    defer projection.deinit(allocator);
    return formal_lean4.FormalTheoremGenerator.generatePreservationTheoremFromSeq(allocator, func_name, projection.seq);
}

/// Production owner of the formal export: holds the Lean exporter and
/// one projection report per exported function, and answers aggregate
/// questions over the reports. A function is exported at most once:
/// recompiling it (tier promotion, background compile) counts in
/// skipped_recompiles instead of exporting again, because a second
/// export would redefine the same Lean block names in one artifact.
pub const FormalGraphExporter = struct {
    pub const FuncReport = struct {
        func_idx: u32,
        report: GraphExportReport,
    };

    allocator: std.mem.Allocator,
    exporter: formal_lean4.Lean4Exporter,
    func_reports: std.ArrayList(FuncReport) = .empty,
    exported_funcs: std.AutoHashMap(u32, void),
    skipped_recompiles: usize = 0,
    mutex: module_pkg.BlockingMutex = .{},
    preamble_emitted: bool = false,

    pub fn init(allocator: std.mem.Allocator) FormalGraphExporter {
        return .{
            .allocator = allocator,
            .exporter = formal_lean4.Lean4Exporter.init(allocator),
            .exported_funcs = std.AutoHashMap(u32, void).init(allocator),
        };
    }

    pub fn deinit(self: *FormalGraphExporter) void {
        for (self.func_reports.items) |*entry| entry.report.deinit(self.allocator);
        self.func_reports.deinit(self.allocator);
        self.exported_funcs.deinit();
        self.exporter.deinit();
    }

    /// Exports one function's CFG into the shared artifact and records
    /// its report. A function that was already exported is counted in
    /// skipped_recompiles and not exported again.
    pub fn exportCfg(self: *FormalGraphExporter, func_idx: u32, cfg: *const ir.ControlFlowGraph) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.exported_funcs.contains(func_idx)) {
            self.skipped_recompiles += 1;
            return;
        }
        try self.exported_funcs.put(func_idx, {});
        errdefer _ = self.exported_funcs.remove(func_idx);
        if (!self.preamble_emitted) {
            try self.exporter.emitPreamble();
            self.preamble_emitted = true;
        }
        var report = try exportGraph(self.allocator, &self.exporter, func_idx, cfg);
        errdefer report.deinit(self.allocator);
        try self.func_reports.append(self.allocator, .{ .func_idx = func_idx, .report = report });
    }

    pub fn reportForFunc(self: *const FormalGraphExporter, func_idx: u32) ?*const GraphExportReport {
        for (self.func_reports.items) |*entry| {
            if (entry.func_idx == func_idx) return &entry.report;
        }
        return null;
    }

    pub fn getLeanCode(self: *const FormalGraphExporter) []const u8 {
        return self.exporter.output.items;
    }

    pub fn totalBlocks(self: *const FormalGraphExporter) usize {
        var total: usize = 0;
        for (self.func_reports.items) |*entry| total += entry.report.blocks_exported;
        return total;
    }

    pub fn totalProjected(self: *const FormalGraphExporter) usize {
        var total: usize = 0;
        for (self.func_reports.items) |*entry| total += entry.report.instructions_projected;
        return total;
    }

    pub fn unrepresentableTotal(self: *const FormalGraphExporter) usize {
        var total: usize = 0;
        for (self.func_reports.items) |*entry| total += entry.report.unrepresentableTotal();
        return total;
    }

    pub fn countFor(self: *const FormalGraphExporter, op: ir.IrOpcode) usize {
        var total: usize = 0;
        for (self.func_reports.items) |*entry| total += entry.report.countFor(op);
        return total;
    }
};
