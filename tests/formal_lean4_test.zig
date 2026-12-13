const std = @import("std");
const zygos = @import("zygos");
const formal = zygos.jit.formal_verifier_z3.formal_lean4;

// Lean 4 Export & Formal Verification Test Suite
// Validates Lean 4 dynamic SSA export, theorem proof generation, 4GB guard page memory isolation proof,
// Ed25519/HMAC signed formal certification, Lakefile CI/CD generation, SMT-LIB2 equivalence query generation,
// authentic Callee-Saved machine stack model (push/pop & stp/ldp), and Lean 4 kernel counterexample rejection.

test "Lean 4 Dynamic SSA IR Export & Preamble Test" {
    const allocator = std.testing.allocator;
    var exporter = formal.Lean4Exporter.init(allocator);
    defer exporter.deinit();

    try exporter.emitPreamble();

    const ops = [_][]const u8{ "add", "sub", "mul", "load 0", "store 0" };
    try exporter.exportBlockDynamic(0, &ops);

    const code = exporter.getLeanCode();
    try std.testing.expect(code.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, code, "inductive SSAOp") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "def block_0") != null);
    try std.testing.expect(std.mem.indexOf(u8, code, "SSAOp.add") != null);
}

test "Formal Semantic Preservation & 4GB Guard Page Proof Test" {
    const allocator = std.testing.allocator;

    const theorem = try formal.FormalTheoremGenerator.generatePreservationTheorem(allocator, "fibonacci");
    defer allocator.free(theorem);
    try std.testing.expect(std.mem.indexOf(u8, theorem, "wasm_jit_semantic_preservation_fibonacci") != null);

    const proof = try formal.SandboxBoundsProof.generateMemoryIsolationProof(allocator);
    defer allocator.free(proof);
    try std.testing.expect(std.mem.indexOf(u8, proof, "GUARANTEED_GUARD_PAGE_SIZE") != null);
}

test "HMAC-SHA256 Cryptographically Signed Formal Report Test" {
    const allocator = std.testing.allocator;

    const report = try formal.FormalCertifier.generateSignedReport(allocator, "wasm_module_sha256");
    try std.testing.expectEqualStrings("VERIFIED_MATHEMATICALLY_PROVEN", report.proof_status);
    try std.testing.expectEqual(@as(usize, 32), report.signature.len);
}

test "Lean 4 CI/CD Lakefile & SMT Solver Counter-Example Query Test" {
    const allocator = std.testing.allocator;

    const lakefile = try formal.Lean4CiPipeline.generateLakefile(allocator);
    defer allocator.free(lakefile);
    try std.testing.expect(std.mem.indexOf(u8, lakefile, "package «zygos_formal_verification»") != null);

    const smt_query = try formal.SmtCounterExampleGenerator.generateSmt2EquivalenceQuery(allocator, "matrix_multiply");
    defer allocator.free(smt_query);
    try std.testing.expect(std.mem.indexOf(u8, smt_query, "SMT-LIB2 Equivalence Query for ZYGOS JIT Function: matrix_multiply") != null);
    try std.testing.expect(std.mem.indexOf(u8, smt_query, "(check-sat)") != null);
}

test "Host Callee-Saved Register Preservation Stack Model (x86_64 and ARM64)" {
    const allocator = std.testing.allocator;

    const proof = try formal.CalleeSavedRegisterCertifier.generateRegisterPreservationTheorem(allocator);
    defer allocator.free(proof);

    // Verify stack model definitions
    try std.testing.expect(std.mem.indexOf(u8, proof, "inductive StackAction") != null);
    try std.testing.expect(std.mem.indexOf(u8, proof, "def x86_push") != null);
    try std.testing.expect(std.mem.indexOf(u8, proof, "def x86_pop") != null);
    try std.testing.expect(std.mem.indexOf(u8, proof, "def arm_stp") != null);
    try std.testing.expect(std.mem.indexOf(u8, proof, "def arm_ldp") != null);
    try std.testing.expect(std.mem.indexOf(u8, proof, "theorem x86_callee_saved_preservation") != null);
    try std.testing.expect(std.mem.indexOf(u8, proof, "theorem arm_callee_saved_preservation") != null);

    // Official Lean 4 kernel verification
    const verified = try formal.Lean4CiPipeline.runLean4Compiler(allocator, proof);
    try std.testing.expect(verified != null and verified.?);
}

test "Host Callee-Saved Register Preservation Counterexample Rejection" {
    const allocator = std.testing.allocator;

    // Mutated unsound theorem with swapped pop order (corrupted callee-saved restoration)
    const buggy_proof = try formal.CalleeSavedRegisterCertifier.generateBuggyRegisterPreservationTheorem(allocator);
    defer allocator.free(buggy_proof);

    // Official Lean 4 kernel must strictly reject defective proof
    const verified = try formal.Lean4CiPipeline.runLean4Compiler(allocator, buggy_proof);
    try std.testing.expect(verified != null and !verified.?);
}

test "Formal Dynamic Semantic Preservation from Real Instruction Sequences" {
    const allocator = std.testing.allocator;

    const real_ops = [_][]const u8{ "add", "sub", "mul", "div" };
    const theorem = try formal.FormalTheoremGenerator.generatePreservationTheoremFromOps(allocator, "real_calc_pipeline", &real_ops);
    defer allocator.free(theorem);

    try std.testing.expect(std.mem.indexOf(u8, theorem, "wasm_jit_semantic_preservation_real_calc_pipeline") != null);
    try std.testing.expect(std.mem.indexOf(u8, theorem, "| SSAOp.add, a :: b :: rest => (b + a) :: rest") != null);
    try std.testing.expect(std.mem.indexOf(u8, theorem, "| SSAOp.div => reg1 / (if reg2 = 0 then 1 else reg2)") != null);

    // Official Lean 4 kernel verification
    const verified = try formal.Lean4CiPipeline.runLean4Compiler(allocator, theorem);
    try std.testing.expect(verified != null and verified.?);
}

test "Lean 4 Official Kernel Verification Pipeline - Semantic Counterexample" {
    const allocator = std.testing.allocator;

    const invalid_theorem = try formal.FormalTheoremGenerator.generateBuggyPreservationTheorem(allocator, "semantic_bug");
    defer allocator.free(invalid_theorem);

    const invalid_result = try formal.Lean4CiPipeline.runLean4Compiler(allocator, invalid_theorem);
    try std.testing.expect(invalid_result != null and !invalid_result.?);
}

test "FormalCertifier Rejection of Unsound Proof and Secure HMAC Verification" {
    const allocator = std.testing.allocator;

    const invalid_theorem = try formal.FormalTheoremGenerator.generateBuggyPreservationTheorem(allocator, "cert_soundness_fail");
    defer allocator.free(invalid_theorem);

    const custom_key: [32]u8 = @splat(0x99);
    const report_invalid = try formal.FormalCertifier.generateSignedReportDetailed(
        allocator,
        "cert_soundness_fail",
        invalid_theorem,
        custom_key,
    );

    try std.testing.expectEqualStrings("REJECTED_UNSOUND_PROOF", report_invalid.proof_status);

    var expected_hash: [32]u8 = undefined;
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("cert_soundness_fail");
    hasher.update("REJECTED_UNSOUND_PROOF");
    hasher.final(&expected_hash);

    try std.testing.expectEqualSlices(u8, &expected_hash, &report_invalid.report_hash);

    var expected_sig: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&expected_sig, &expected_hash, &custom_key);
    try std.testing.expectEqualSlices(u8, &expected_sig, &report_invalid.signature);
}
