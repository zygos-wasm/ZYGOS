const std = @import("std");
const zygos = @import("zygos");
const lean4 = zygos.formal_lean4;

// Lean 4 Proof Assistant & Formal Verification Test Suite (Industrial Scale)
// Validates Lean 4 AST construction, SSA graph export, memory isolation & stack overflow proofs,
// x86_64 & ARM64 callee-saved register preservation, lock-free progress & CAS loop proofs,
// GitHub Actions CI/CD workflows, signed formal certificates, SMT-LIB2 queries, non-interference, and Tri-Color GC invariant proofs.

test "Lean 4 SSA Graph Exporter & AST Formatting Test" {
    const allocator = std.testing.allocator;

    var exporter = lean4.Lean4Exporter.init(allocator);
    defer exporter.deinit();

    try exporter.emitPreamble();
    const ops = [_][]const u8{ "add", "load 0", "store 1" };
    try exporter.exportBlockDynamic(0, &ops);

    const code = exporter.getLeanCode();
    try std.testing.expect(std.mem.indexOf(u8, code, "def block_0 : SSABlock :=") != null);

    const expr = lean4.Lean4Expr{ .app = .{ .func = "eval_wasm", .args = &[_][]const u8{ "SSAOp.add", "1", "2" } } };
    const formatted = try expr.format(allocator);
    defer allocator.free(formatted);

    try std.testing.expectEqualStrings("(eval_wasm SSAOp.add 1 2)", formatted);
}

test "Sandbox Bounds & Stack Overflow Isolation Proof Generation Test" {
    const allocator = std.testing.allocator;

    const proof = try lean4.SandboxBoundsProof.generateMemoryIsolationProof(allocator);
    defer allocator.free(proof);

    try std.testing.expect(std.mem.indexOf(u8, proof, "theorem sandbox_memory_isolation") != null);
    try std.testing.expect(std.mem.indexOf(u8, proof, "theorem stack_overflow_guard_isolation") != null);
}

test "x86_64 & ARM64 Callee-Saved Host Register Preservation Theorem Generation Test" {
    const allocator = std.testing.allocator;

    const proof = try lean4.CalleeSavedRegisterCertifier.generateRegisterPreservationTheorem(allocator);
    defer allocator.free(proof);

    try std.testing.expect(std.mem.indexOf(u8, proof, "theorem x86_callee_saved_preservation") != null);
    try std.testing.expect(std.mem.indexOf(u8, proof, "theorem arm_callee_saved_preservation") != null);
}

test "Lock-Free Deadlock-Freedom & CAS Loop Termination Proof Test" {
    const allocator = std.testing.allocator;

    const proof = try lean4.LockFreeDeadlockProofEngine.generateLockFreeProgressTheorem(allocator);
    defer allocator.free(proof);

    try std.testing.expect(std.mem.indexOf(u8, proof, "theorem lock_free_progress_guarantee") != null);
    try std.testing.expect(std.mem.indexOf(u8, proof, "theorem cas_loop_termination_proof") != null);
}

test "Information Flow Security & Tri-Color GC Invariant Proof Test" {
    const allocator = std.testing.allocator;

    const taint_proof = try lean4.InformationFlowAnalyzer.generateNonInterferenceTheorem(allocator);
    defer allocator.free(taint_proof);
    try std.testing.expect(std.mem.indexOf(u8, taint_proof, "theorem non_interference_information_flow_security") != null);

    const gc_proof = try lean4.TriColorGcCertifier.generateGcInvariantProof(allocator);
    defer allocator.free(gc_proof);
    try std.testing.expect(std.mem.indexOf(u8, gc_proof, "theorem tri_color_gc_invariant") != null);
}

test "SMT-LIB2 Solver Query & GitHub Actions Workflow Generator Test" {
    const allocator = std.testing.allocator;

    const smt_query = try lean4.SmtCounterExampleGenerator.generateSmt2EquivalenceQuery(allocator, "wasm_add_func");
    defer allocator.free(smt_query);
    try std.testing.expect(std.mem.indexOf(u8, smt_query, "; SMT-LIB2 Equivalence Query for ZYGOS JIT Function: wasm_add_func") != null);

    const workflow = try lean4.Lean4CiPipeline.generateGithubActionsWorkflow(allocator);
    defer allocator.free(workflow);
    try std.testing.expect(std.mem.indexOf(u8, workflow, "name: Lean 4 Formal Verification CI") != null);
}

test "Cryptographically Signed Formal Verification Certificate Test" {
    const allocator = std.testing.allocator;

    const report = try lean4.FormalCertifier.generateSignedReport(allocator, "wasm_jit_semantic_preservation");

    try std.testing.expectEqualStrings("VERIFIED_MATHEMATICALLY_PROVEN", report.proof_status);
    try std.testing.expect(report.signature[0] != 0 or report.signature[1] != 0);
}

fn expectNoUnsoundEscapeHatches(code: []const u8) !void {
    try std.testing.expect(std.mem.indexOf(u8, code, "sorry") == null);
    try std.testing.expect(std.mem.indexOf(u8, code, "axiom ") == null);
}

test "Lean 4 CLI (--stdin) Live Verification of Generated Theorems" {
    const allocator = std.testing.allocator;
    try std.testing.expect(lean4.Lean4CiPipeline.isLeanAvailable(allocator));

    // 1. Exported SSA graph block
    var exporter = lean4.Lean4Exporter.init(allocator);
    defer exporter.deinit();
    try exporter.emitPreamble();
    const ops = [_][]const u8{ "add", "sub", "mul", "load 0", "store 1" };
    try exporter.exportBlockDynamic(0, &ops);
    const ssa_code = exporter.getLeanCode();
    try expectNoUnsoundEscapeHatches(ssa_code);
    try std.testing.expect(try lean4.Lean4CiPipeline.runLean4Stdin(allocator, ssa_code));

    // 2. Semantic preservation theorem
    const pres_proof = try lean4.FormalTheoremGenerator.generatePreservationTheorem(allocator, "live_verify");
    defer allocator.free(pres_proof);
    try expectNoUnsoundEscapeHatches(pres_proof);
    try std.testing.expect(try lean4.Lean4CiPipeline.runLean4Stdin(allocator, pres_proof));

    // 3. Sandbox memory isolation & stack guard proofs
    const sandbox_proof = try lean4.SandboxBoundsProof.generateMemoryIsolationProof(allocator);
    defer allocator.free(sandbox_proof);
    try expectNoUnsoundEscapeHatches(sandbox_proof);
    try std.testing.expect(try lean4.Lean4CiPipeline.runLean4Stdin(allocator, sandbox_proof));

    // 4. Callee-saved register preservation (x86_64 & ARM64)
    const callee_proof = try lean4.CalleeSavedRegisterCertifier.generateRegisterPreservationTheorem(allocator);
    defer allocator.free(callee_proof);
    try expectNoUnsoundEscapeHatches(callee_proof);
    try std.testing.expect(try lean4.Lean4CiPipeline.runLean4Stdin(allocator, callee_proof));

    // 5. Lock-free progress & bounded ring buffer proof
    const lockfree_proof = try lean4.LockFreeDeadlockProofEngine.generateLockFreeProgressTheorem(allocator);
    defer allocator.free(lockfree_proof);
    try expectNoUnsoundEscapeHatches(lockfree_proof);
    try std.testing.expect(try lean4.Lean4CiPipeline.runLean4Stdin(allocator, lockfree_proof));

    // 6. Non-interference information flow security proof
    const infoflow_proof = try lean4.InformationFlowAnalyzer.generateNonInterferenceTheorem(allocator);
    defer allocator.free(infoflow_proof);
    try expectNoUnsoundEscapeHatches(infoflow_proof);
    try std.testing.expect(try lean4.Lean4CiPipeline.runLean4Stdin(allocator, infoflow_proof));

    // 7. Tri-color GC invariant proof
    const gc_proof = try lean4.TriColorGcCertifier.generateGcInvariantProof(allocator);
    defer allocator.free(gc_proof);
    try expectNoUnsoundEscapeHatches(gc_proof);
    try std.testing.expect(try lean4.Lean4CiPipeline.runLean4Stdin(allocator, gc_proof));

    // 8. Unsound counterexample must be rejected (non-zero exit code)
    const buggy_proof = try lean4.CalleeSavedRegisterCertifier.generateBuggyRegisterPreservationTheorem(allocator);
    defer allocator.free(buggy_proof);
    try std.testing.expect(!(try lean4.Lean4CiPipeline.runLean4Stdin(allocator, buggy_proof)));
}
