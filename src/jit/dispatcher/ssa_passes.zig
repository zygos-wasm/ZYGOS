const std = @import("std");
const disp = @import("../dispatcher.zig");
const z3_mod = @import("../formal_verifier_z3.zig");
const simd_opt = @import("../simd_opt.zig");

const ControlFlowGraph = disp.ControlFlowGraph;
const ssa = disp.ssa;
const FormalVerifierZ3 = z3_mod.FormalVerifierZ3;

fn copyCfgMetadata(dst: *ControlFlowGraph, src: *const ControlFlowGraph) !void {
    dst.entry_block = src.entry_block;
    dst.is_mem64 = src.is_mem64;
    dst.tsan_enabled = src.tsan_enabled;
    dst.spectre_mitigation = src.spectre_mitigation;
    dst.call_indirect_count = src.call_indirect_count;
    dst.module = src.module;
    dst.next_vreg = @max(dst.next_vreg, src.next_vreg);
    for (src.simd_consts.items) |val| {
        try dst.simd_consts.append(val);
    }
    for (src.try_blocks.items) |tb| {
        try dst.try_blocks.append(tb);
    }
    for (src.extra_args.items) |ea| {
        try dst.extra_args.append(ea);
    }
}

fn isSmtVerifiableAcyclicCfg(cfg: *const ControlFlowGraph) bool {
    if (cfg.blocks.items.len == 0) return false;
    for (cfg.blocks.items) |bb| {
        if (bb.is_loop_header or bb.terminator == .br_table or bb.terminator == .unreachable_trap) {
            return false;
        }
        for (bb.instructions.items) |instr| {
            if (!FormalVerifierZ3.isSupportedSmtOpcode(instr.op)) return false;
        }
    }
    return true;
}

fn isSmtVerifiableBlockOps(bb: *const disp.jit.BasicBlock) bool {
    for (bb.instructions.items) |instr| {
        if (instr.op == .jump or instr.op == .branch_if or instr.op == .phi) continue;
        if (!FormalVerifierZ3.isSupportedSmtOpcode(instr.op)) return false;
    }
    return true;
}

fn fromSsaToCfg(allocator: std.mem.Allocator, ssa_graph: *ssa.SsaIr) !ControlFlowGraph {
    const ssa_res = try ssa.fromSsa(allocator, ssa_graph);
    const opt_cfg_ptr: *ControlFlowGraph = @ptrCast(@alignCast(ssa_res));
    const res = opt_cfg_ptr.*;
    allocator.destroy(opt_cfg_ptr);
    return res;
}

/// Outcome of one opt-in verification gate: the proof ran and the
/// solver proved the rewrite, or the gate was skipped with the reason
/// kept explicit instead of collapsing into silence.
pub const GateCheck = enum {
    verified,
    skipped_unsupported,
    skipped_unavailable,
};

fn mergeGateCheck(state: *z3_mod.VerificationState, check: GateCheck) void {
    switch (check) {
        .verified => {},
        .skipped_unavailable => if (state.* == .verified) {
            state.* = .unverified_unavailable;
        },
        .skipped_unsupported => state.* = .unverified_unsupported,
    }
}

/// Runs formal Z3 verification of CSE/GVN equivalence when Z3 is available, aborting unless the solver proves it.
pub fn verifyCseCfgWithZ3(
    allocator: std.mem.Allocator,
    cfg_before: *const ControlFlowGraph,
    cfg_after: *const ControlFlowGraph,
) !GateCheck {
    if (!FormalVerifierZ3.isZ3Available(allocator)) return .skipped_unavailable;
    if (!isSmtVerifiableAcyclicCfg(cfg_before) or !isSmtVerifiableAcyclicCfg(cfg_after)) return .skipped_unsupported;

    var verifier = FormalVerifierZ3.init(allocator);
    const proof = verifier.verifyGvnPass(cfg_before, cfg_after) catch return error.FormalVerificationFailed;
    if (proof != .proved_by_solver) return error.FormalVerificationFailed;
    return .verified;
}

/// Runs formal Z3 verification of LICM hoisting for a preheader/header pair when Z3 is available, aborting unless the solver proves it.
pub fn verifyLicmPairWithZ3(
    allocator: std.mem.Allocator,
    preheader_before: *const disp.jit.BasicBlock,
    header_before: *const disp.jit.BasicBlock,
    preheader_after: *const disp.jit.BasicBlock,
    header_after: *const disp.jit.BasicBlock,
) !GateCheck {
    if (!FormalVerifierZ3.isZ3Available(allocator)) return .skipped_unavailable;
    if (!isSmtVerifiableBlockOps(preheader_before) or !isSmtVerifiableBlockOps(header_before) or
        !isSmtVerifiableBlockOps(preheader_after) or !isSmtVerifiableBlockOps(header_after))
    {
        return .skipped_unsupported;
    }

    var sub_before = ControlFlowGraph.init(allocator);
    defer sub_before.deinit();
    const ph_b = try sub_before.newBlock();
    const h_b = try sub_before.newBlock();
    sub_before.blocks.items[h_b].is_loop_header = true;
    try sub_before.addEdge(ph_b, h_b);
    for (preheader_before.instructions.items) |ins| try sub_before.blocks.items[ph_b].instructions.append(ins);
    for (header_before.instructions.items) |ins| try sub_before.blocks.items[h_b].instructions.append(ins);

    var sub_after = ControlFlowGraph.init(allocator);
    defer sub_after.deinit();
    const ph_a = try sub_after.newBlock();
    const h_a = try sub_after.newBlock();
    sub_after.blocks.items[h_a].is_loop_header = true;
    try sub_after.addEdge(ph_a, h_a);
    for (preheader_after.instructions.items) |ins| try sub_after.blocks.items[ph_a].instructions.append(ins);
    for (header_after.instructions.items) |ins| try sub_after.blocks.items[h_a].instructions.append(ins);

    var verifier = FormalVerifierZ3.init(allocator);
    const proof = verifier.verifyLicmPass(&sub_before, &sub_after, h_a) catch return error.FormalVerificationFailed;
    if (proof != .proved_by_solver) return error.FormalVerificationFailed;
    return .verified;
}

/// Result of the SSA pipeline plus the state of its opt-in Z3
/// verification, so a caller can tell a verified run from one whose
/// verification was requested but skipped, and why.
pub const OptimizeReport = struct {
    cfg: ControlFlowGraph,
    verification: z3_mod.VerificationState,
};

/// Runs the SSA optimization pipeline (constant folding, dominance-based fence elision,
/// CSE/GVN, LICM, DCE, escape analysis) and optional Z3 verification of GVN/LICM passes.
pub fn optimizeSsaAndLower(
    allocator: std.mem.Allocator,
    cfg: *const ControlFlowGraph,
    num_locals: u32,
    verify_z3_passes: bool,
) !ControlFlowGraph {
    const report = try optimizeSsaAndLowerWithReport(allocator, cfg, num_locals, verify_z3_passes);
    return report.cfg;
}

/// `optimizeSsaAndLower` with the verification state reported.
pub fn optimizeSsaAndLowerWithReport(
    allocator: std.mem.Allocator,
    cfg: *const ControlFlowGraph,
    num_locals: u32,
    verify_z3_passes: bool,
) !OptimizeReport {
    var ssa_graph = try ssa.toSsa(allocator, cfg, num_locals);
    defer ssa_graph.deinit();

    ssa_graph.foldConstants();
    _ = try ssa_graph.elideRedundantFences(allocator);

    const z3_active = verify_z3_passes and FormalVerifierZ3.isZ3Available(allocator);
    var verification: z3_mod.VerificationState = if (!verify_z3_passes)
        .not_requested
    else if (z3_active)
        .verified
    else
        .unverified_unavailable;

    var pre_cse_cfg: ?ControlFlowGraph = if (z3_active) try fromSsaToCfg(allocator, &ssa_graph) else null;
    defer if (pre_cse_cfg) |*c| c.deinit();
    if (pre_cse_cfg) |*c| c.entry_block = cfg.entry_block;

    try ssa_graph.eliminateCommonSubexpressions(allocator);

    if (pre_cse_cfg) |*before_cse| {
        var post_cse_cfg = try fromSsaToCfg(allocator, &ssa_graph);
        defer post_cse_cfg.deinit();
        post_cse_cfg.entry_block = cfg.entry_block;
        const cse_check = try verifyCseCfgWithZ3(allocator, before_cse, &post_cse_cfg);
        mergeGateCheck(&verification, cse_check);
    }

    var pre_licm_cfg: ?ControlFlowGraph = if (z3_active) try fromSsaToCfg(allocator, &ssa_graph) else null;
    defer if (pre_licm_cfg) |*c| c.deinit();

    try ssa_graph.performLicm(allocator);

    var opt_cfg = try fromSsaToCfg(allocator, &ssa_graph);
    errdefer opt_cfg.deinit();

    if (pre_licm_cfg) |*before_licm| {
        for (opt_cfg.blocks.items, 0..) |*h_after, h_idx| {
            if (!h_after.is_loop_header or h_idx >= before_licm.blocks.items.len) continue;
            const h_before = &before_licm.blocks.items[h_idx];
            if (h_after.instructions.items.len >= h_before.instructions.items.len) continue;

            for (h_after.predecessors.items) |pred_id| {
                if (pred_id >= opt_cfg.blocks.items.len or pred_id >= before_licm.blocks.items.len) continue;
                const ph_after = &opt_cfg.blocks.items[pred_id];
                const ph_before = &before_licm.blocks.items[pred_id];
                if (ph_after.instructions.items.len > ph_before.instructions.items.len) {
                    const licm_check = try verifyLicmPairWithZ3(allocator, ph_before, h_before, ph_after, h_after);
                    mergeGateCheck(&verification, licm_check);
                    break;
                }
            }
        }
    }

    try ssa_graph.performDce(allocator);
    try ssa_graph.performEscapeAnalysis(allocator);
    if (ssa.scalarize.promotion_enabled.load(.seq_cst)) {
        try ssa_graph.performScalarization(allocator, cfg.module);
    }

    opt_cfg.deinit();
    opt_cfg = try fromSsaToCfg(allocator, &ssa_graph);
    try copyCfgMetadata(&opt_cfg, cfg);
    _ = simd_opt.autoSuperVectorize(&opt_cfg, null);
    _ = simd_opt.optimizeSimdCfg(&opt_cfg);
    return .{ .cfg = opt_cfg, .verification = verification };
}
