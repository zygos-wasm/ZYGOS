const std = @import("std");
const zygos = @import("zygos");
const ir = zygos.jit.smt_export;
const formal_verifier = zygos.jit.formal_verifier;

test "Formal Verification: SMT-LIB2 Export & BitVector Equivalence Proof for i32.add" {
    const allocator = std.testing.allocator;

    var cfg1 = ir.ControlFlowGraph.init(allocator);
    defer cfg1.deinit();

    var cfg2 = ir.ControlFlowGraph.init(allocator);
    defer cfg2.deinit();

    const b1 = try cfg1.newBlock();
    const b2 = try cfg2.newBlock();

    // Expression 1: (vreg_1 + vreg_2)
    try cfg1.blocks.items[b1].addInstr(.{
        .op = .i32_add,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 2 },
    });

    // Expression 2: (vreg_1 + vreg_2)
    try cfg2.blocks.items[b2].addInstr(.{
        .op = .i32_add,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 2 },
    });

    var verifier = formal_verifier.JitFormalVerifier.init(allocator);
    const result = verifier.verifySemanticsPreserved(&cfg1, &cfg2);
    try std.testing.expect(result);

    // Verify SMT-LIB2 export contains expected assertions
    var exporter = formal_verifier.SmtExporter.init(allocator);
    const smt_output = try exporter.exportSmtLib2(&cfg1);
    defer allocator.free(smt_output);

    try std.testing.expect(std.mem.indexOf(u8, smt_output, "QF_BV") != null);
    try std.testing.expect(std.mem.indexOf(u8, smt_output, "bvadd") != null);
}

test "Formal Verification: Detects non-equivalent IR opcodes" {
    const allocator = std.testing.allocator;

    var cfg1 = ir.ControlFlowGraph.init(allocator);
    defer cfg1.deinit();

    var cfg2 = ir.ControlFlowGraph.init(allocator);
    defer cfg2.deinit();

    const b1 = try cfg1.newBlock();
    const b2 = try cfg2.newBlock();

    // Expression 1: (vreg_1 + vreg_2)
    try cfg1.blocks.items[b1].addInstr(.{
        .op = .i32_add,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 2 },
    });

    // Expression 2: (vreg_1 - vreg_2)
    try cfg2.blocks.items[b2].addInstr(.{
        .op = .i32_sub,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 2 },
    });

    var verifier = formal_verifier.JitFormalVerifier.init(allocator);
    const result = verifier.verifySemanticsPreserved(&cfg1, &cfg2);
    try std.testing.expect(!result);
}

test "Formal Verification: GVN, LICM, and BCE Pipeline Proofs & SAT Counterexample Rejection" {
    const allocator = std.testing.allocator;
    var verifier = formal_verifier.FormalVerifierZ3.init(allocator);
    const CFG = zygos.jit.ir.ControlFlowGraph;

    // 1. GVN/Strength-Reduction Equivalence (x * 2 == x << 1) and invalid mutation (x * 2 != x + 2)
    {
        var cfg_b = CFG.init(allocator);
        defer cfg_b.deinit();
        var cfg_a = CFG.init(allocator);
        defer cfg_a.deinit();
        var cfg_bad = CFG.init(allocator);
        defer cfg_bad.deinit();

        const bb_b = try cfg_b.newBlock();
        const bb_a = try cfg_a.newBlock();
        const bb_bad = try cfg_bad.newBlock();

        try cfg_b.blocks.items[bb_b].addInstr(.{ .op = .i32_mul, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .imm_i32 = 2 } });
        try cfg_a.blocks.items[bb_a].addInstr(.{ .op = .i32_shl, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .imm_i32 = 1 } });
        try cfg_bad.blocks.items[bb_bad].addInstr(.{ .op = .i32_add, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .imm_i32 = 2 } });

        try std.testing.expect((try verifier.verifyGvnPass(&cfg_b, &cfg_a)).provedByAnyParty());
        // A refuted pair names its refuter: the solver when one answers,
        // the internal fallback when none does.
        const bad_proof = try verifier.verifyGvnPass(&cfg_b, &cfg_bad);
        try std.testing.expect(bad_proof == .refuted_by_solver or bad_proof == .refuted_by_internal);
    }

    // 2. LICM Valid Invariant Hoisting vs Invalid Loop-Variant Hoisting (rejected)
    {
        var cfg_before = CFG.init(allocator);
        defer cfg_before.deinit();
        const h_b = try cfg_before.newBlock();
        cfg_before.blocks.items[h_b].is_loop_header = true;
        try cfg_before.blocks.items[h_b].addInstr(.{ .op = .const_i32, .dst = .{ .vreg = 1 }, .src1 = .{ .imm_i32 = 42 } });
        try cfg_before.blocks.items[h_b].addInstr(.{ .op = .i32_add, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .vreg = 3 } });

        var cfg_after = CFG.init(allocator);
        defer cfg_after.deinit();
        const ph = try cfg_after.newBlock();
        const h_a = try cfg_after.newBlock();
        cfg_after.blocks.items[h_a].is_loop_header = true;
        try cfg_after.addEdge(ph, h_a);
        try cfg_after.blocks.items[ph].addInstr(.{ .op = .const_i32, .dst = .{ .vreg = 1 }, .src1 = .{ .imm_i32 = 42 } });
        try cfg_after.blocks.items[ph].addInstr(.{ .op = .jump, .extra = h_a });
        try cfg_after.blocks.items[h_a].addInstr(.{ .op = .i32_add, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .vreg = 3 } });

        try std.testing.expect((try verifier.verifyLicmPass(&cfg_before, &cfg_after, h_a)).provedByAnyParty());

        // Invalid LICM: hoisted instruction reads vreg 4 which is mutated inside the loop
        var cfg_bad_licm = CFG.init(allocator);
        defer cfg_bad_licm.deinit();
        const ph_bad = try cfg_bad_licm.newBlock();
        const h_bad = try cfg_bad_licm.newBlock();
        cfg_bad_licm.blocks.items[h_bad].is_loop_header = true;
        try cfg_bad_licm.addEdge(ph_bad, h_bad);
        try cfg_bad_licm.blocks.items[ph_bad].addInstr(.{ .op = .i32_add, .dst = .{ .vreg = 5 }, .src1 = .{ .vreg = 4 }, .src2 = .{ .imm_i32 = 1 } });
        try cfg_bad_licm.blocks.items[ph_bad].addInstr(.{ .op = .jump, .extra = h_bad });
        try cfg_bad_licm.blocks.items[h_bad].addInstr(.{ .op = .i32_add, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 4 }, .src2 = .{ .imm_i32 = 1 } });

        try std.testing.expect(!(try verifier.verifyLicmPass(&cfg_before, &cfg_bad_licm, h_bad)).provedByAnyParty());
    }

    // 3. BCE Static Elimination Proof (UNSAT safe vs SAT out-of-bounds counterexamples)
    try std.testing.expect((try verifier.verifyBceElimination(0, 1020, 0, 4, 4096)).provedByAnyParty());
    try std.testing.expect(!(try verifier.verifyBceElimination(0, 4095, 16, 4, 4096)).provedByAnyParty());
    try std.testing.expect(!(try verifier.verifyBceElimination(-1, 100, 0, 4, 4096)).provedByAnyParty());
}

test "Formal Verification: call_bridge CSE/GVN & LICM Z3 pipeline integration and FenceElision" {
    if (@import("builtin").cpu.arch.isWasm() or @import("builtin").os.tag == .freestanding) return;
    const allocator = std.testing.allocator;

    // 1. Real function with redundant (x + y) subexpressions (CSE/GVN)
    const cse_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01,
        0x03, 'c',  's',  'e',  0x00, 0x00, 0x0A, 0x0F,
        0x01, 0x0D, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6A,
        0x20, 0x00, 0x20, 0x01, 0x6A, 0x6C, 0x0B,
    };

    var dec1 = zygos.decoder.Decoder.init(&cse_wasm);
    var mod1 = try dec1.decode(allocator);
    defer mod1.deinit();

    var store1 = zygos.vm.Store.init(allocator);
    defer store1.deinit();
    var linker1 = zygos.Linker.init(allocator);
    defer linker1.deinit();
    var inst1 = try zygos.instantiate(allocator, &store1, &mod1, &linker1);
    defer inst1.deinit();

    const disp1 = try zygos.jit.compileModuleJit(allocator, &mod1, false);
    disp1.enable_z3_verification = true;
    disp1.attachToStore(&store1);
    defer disp1.detachFromStore(&store1);

    try disp1.optimizeFunction(&store1, 0);
    const cse_res = try disp1.invoke(&store1, 0, &.{ 4, 5 });
    try std.testing.expectEqual(@as(i64, 81), cse_res);

    // 2. Real function with loop-invariant expression (k + 7) for LICM + Z3 check
    const licm_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x21, 0x01,
        0x1F, 0x01, 0x02, 0x7F, 0x03, 0x40, 0x20, 0x01,
        0x41, 0x07, 0x6A, 0x20, 0x02, 0x6A, 0x21, 0x02,
        0x20, 0x03, 0x41, 0x01, 0x6A, 0x22, 0x03, 0x20,
        0x00, 0x48, 0x0D, 0x00, 0x0B, 0x20, 0x02, 0x0B,
    };

    var dec2 = zygos.decoder.Decoder.init(&licm_wasm);
    var mod2 = try dec2.decode(allocator);
    defer mod2.deinit();

    const spec2 = try zygos.jit.impl.call_bridge.bg_artifacts.resolveModuleFuncSpec(&mod2, 0);
    var compiled2 = try zygos.jit.impl.call_bridge.compileFunctionJitWithNeuro(
        allocator,
        spec2.func_type,
        spec2.code,
        spec2.imported_funcs,
        0,
        .optimizing,
        spec2.is_mem64,
        &mod2,
        false,
        false,
        0,
        .{ .verify_z3_passes = true },
    );
    defer allocator.free(compiled2.code);
    defer zygos.jit.impl.freeDeoptMetadata(&compiled2.deopt_metadata);
    defer compiled2.call_patches.deinit();
    defer allocator.free(compiled2.exception_table);
    try std.testing.expect(compiled2.code.len > 0);

    // 3. Dominance-based FenceElisionOptimizer on SSA IR
    var cfg_fence = zygos.jit.ir.ControlFlowGraph.init(allocator);
    defer cfg_fence.deinit();
    const fb0 = try cfg_fence.newBlock();
    const fb1 = try cfg_fence.newBlock();
    try cfg_fence.addEdge(fb0, fb1);
    try cfg_fence.blocks.items[fb0].addInstr(.{ .op = .atomic_fence });
    try cfg_fence.blocks.items[fb0].addInstr(.{ .op = .atomic_fence });
    try cfg_fence.blocks.items[fb0].addInstr(.{ .op = .jump, .extra = fb1 });
    try cfg_fence.blocks.items[fb1].addInstr(.{ .op = .atomic_fence });
    try cfg_fence.blocks.items[fb1].addInstr(.{ .op = .i32_store, .src1 = .{ .imm_i32 = 0 }, .src2 = .{ .imm_i32 = 1 } });
    try cfg_fence.blocks.items[fb1].addInstr(.{ .op = .atomic_fence });

    var ssa_f = try zygos.jit.ssa.toSsa(allocator, &cfg_fence, 0);
    defer ssa_f.deinit();
    const elided_fences = try ssa_f.elideRedundantFences(allocator);
    try std.testing.expectEqual(@as(usize, 2), elided_fences);

    // 4. SAT counterexample abort check when Z3 is available on the host
    if (formal_verifier.FormalVerifierZ3.isZ3Available(allocator)) {
        const CFG = zygos.jit.ir.ControlFlowGraph;
        var cfg_b = CFG.init(allocator);
        defer cfg_b.deinit();
        var cfg_bad = CFG.init(allocator);
        defer cfg_bad.deinit();
        const b0 = try cfg_b.newBlock();
        const a0 = try cfg_bad.newBlock();
        try cfg_b.blocks.items[b0].addInstr(.{ .op = .i32_add, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .vreg = 2 } });
        try cfg_bad.blocks.items[a0].addInstr(.{ .op = .i32_sub, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .vreg = 2 } });
        try std.testing.expectError(
            error.FormalVerificationFailed,
            zygos.jit.impl.call_bridge.ssa_passes.verifyCseCfgWithZ3(allocator, &cfg_b, &cfg_bad),
        );
    }
}

// ---------------------------------------------------------------------------
// Solver verdict integrity: a verdict is a token, never a substring of the
// response, and the provenance of a proof is part of the result.
// ---------------------------------------------------------------------------

test "Formal Verification: solver verdict parsing accepts only a sole verdict line" {
    const parse = zygos.jit.formal_verifier_z3.parseSolverVerdict;
    try std.testing.expect(parse("unsat\n") == .unsat);
    try std.testing.expect(parse("sat\n") == .sat);
    try std.testing.expect(parse("sat") == .sat);
    // Text that merely mentions a verdict word is not a verdict.
    try std.testing.expect(parse("unsat is not the answer here\n") == null);
    try std.testing.expect(parse("(echo \"unsat\")\n") == null);
    // Two verdict lines are ambiguous and fail closed.
    try std.testing.expect(parse("unsat\nsat\n") == null);
    // Errors and non-verdicts fail closed.
    try std.testing.expect(parse("(error \"line 1 column 2: invalid command\")\n") == null);
    try std.testing.expect(parse("unknown\n") == null);
    try std.testing.expect(parse("") == null);
}

test "Formal Verification: in-memory verdict ignores verdict words inside the response" {
    const allocator = std.testing.allocator;
    const fvz = zygos.jit.formal_verifier_z3;
    if (fvz.Z3NativeApi.load()) |loaded| {
        var api = loaded;
        api.deinit();
    } else return error.SkipZigTest;

    // The model of this SAT query names a constant `unsat_flag`: the word
    // "unsat" appears in the response, but the verdict is SAT.
    const sat_script =
        \\(declare-const unsat_flag Bool)
        \\(assert unsat_flag)
        \\(check-sat)
        \\(get-model)
        \\
    ;
    try std.testing.expect(fvz.FormalVerifierZ3.evalSmtLib2InMemory(allocator, sat_script) == .sat);

    // A genuine UNSAT still reads as UNSAT.
    const unsat_script =
        \\(declare-const x Bool)
        \\(assert x)
        \\(assert (not x))
        \\(check-sat)
        \\
    ;
    try std.testing.expect(fvz.FormalVerifierZ3.evalSmtLib2InMemory(allocator, unsat_script) == .unsat);
}

test "Formal Verification: proof provenance separates solver proofs from internal ones" {
    const allocator = std.testing.allocator;
    const fvz = zygos.jit.formal_verifier_z3;
    var verifier = fvz.FormalVerifierZ3.init(allocator);

    var cfg_b = ir.ControlFlowGraph.init(allocator);
    defer cfg_b.deinit();
    var cfg_a = ir.ControlFlowGraph.init(allocator);
    defer cfg_a.deinit();
    const bb = try cfg_b.newBlock();
    const ba = try cfg_a.newBlock();
    try cfg_b.blocks.items[bb].addInstr(.{ .op = .i32_mul, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .imm_i32 = 2 } });
    try cfg_a.blocks.items[ba].addInstr(.{ .op = .i32_shl, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .imm_i32 = 1 } });

    const proof = try verifier.proveEquivalence(&cfg_b, &cfg_a);
    if (fvz.FormalVerifierZ3.isZ3Available(allocator)) {
        // With a solver present, the solver route always answers first.
        try std.testing.expect(proof == .proved_by_solver);
    } else {
        try std.testing.expect(proof == .proved_by_internal);
    }

    // A refuted pair is not proved in any environment.
    var cfg_bad = ir.ControlFlowGraph.init(allocator);
    defer cfg_bad.deinit();
    const bx = try cfg_bad.newBlock();
    try cfg_bad.blocks.items[bx].addInstr(.{ .op = .i32_add, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .imm_i32 = 2 } });
    const bad_proof = try verifier.proveEquivalence(&cfg_b, &cfg_bad);
    if (fvz.FormalVerifierZ3.isZ3Available(allocator)) {
        try std.testing.expect(bad_proof == .refuted_by_solver);
    } else {
        try std.testing.expect(bad_proof == .refuted_by_internal);
    }
}

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

test "Formal Verification: a fake solver binary is never trusted" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const fvz = zygos.jit.formal_verifier_z3;
    const io = std.Options.debug_io;
    var verifier = fvz.FormalVerifierZ3.init(allocator);

    // A "solver" that answers UNSAT to everything, including SAT queries.
    const fake_rel = "./zygos_fake_z3_test.sh";
    {
        const file = try std.Io.Dir.cwd().createFile(io, fake_rel, .{ .permissions = .executable_file });
        var write_buf: [128]u8 = undefined;
        var fw = file.writer(io, &write_buf);
        try fw.interface.writeAll("#!/bin/sh\necho unsat\n");
        try fw.interface.flush();
        file.close(io);
    }
    defer std.Io.Dir.cwd().deleteFile(io, fake_rel) catch {};

    try std.testing.expect(setenv("ZYGOS_Z3_BIN", "./zygos_fake_z3_test.sh", 1) == 0);
    defer _ = unsetenv("ZYGOS_Z3_BIN");

    // The override resolves (the file exists and is executable)...
    try std.testing.expect(fvz.FormalVerifierZ3.findZ3Executable() != null);
    // ...but the identity handshake rejects it, so it decides nothing.
    const unsat_script = "(assert false)\n(check-sat)\n";
    try std.testing.expect((try verifier.solveSmtViaZ3CliProcess(unsat_script)) == null);

    // An override naming a nonexistent file fails resolution outright
    // instead of falling back to another route.
    try std.testing.expect(setenv("ZYGOS_Z3_BIN", "/nonexistent/z3", 1) == 0);
    try std.testing.expect(fvz.FormalVerifierZ3.findZ3Executable() == null);
}

test "Formal Verification: solver response classification keeps failure shapes apart" {
    const native = zygos.jit.formal_verifier_z3;
    // A lone verdict line is a verdict; blank lines and CRLF are fine.
    try std.testing.expect(native.classifySolverResponse("unsat\n") == .verdict);
    try std.testing.expect(native.classifySolverResponse("\nsat\r\n").verdict == .sat);
    // "unknown" is an explicit non-verdict answer.
    try std.testing.expect(native.classifySolverResponse("unknown\n") == .unknown_answer);
    // Error output is its own shape, wherever it appears.
    try std.testing.expect(native.classifySolverResponse("(error \"line 1: bad\")\n") == .error_output);
    try std.testing.expect(native.classifySolverResponse("sat\n(error \"late\")\n") == .error_output);
    // Anything else carries no verdict: extra content, a model after the
    // verdict, two verdicts, or nothing at all. The route machinery is
    // strict even though the script-evaluation primitive is lenient.
    try std.testing.expect(native.classifySolverResponse("sat\n((x #x00000001))\n") == .no_verdict);
    try std.testing.expect(native.classifySolverResponse("sat\nunsat\n") == .no_verdict);
    try std.testing.expect(native.classifySolverResponse("sat\nunknown\n") == .no_verdict);
    try std.testing.expect(native.classifySolverResponse("garbage\n") == .no_verdict);
    try std.testing.expect(native.classifySolverResponse("") == .no_verdict);

    // The outcome-to-proof mapping keeps refutation, indecision, error,
    // and absence apart.
    try std.testing.expect(native.proofResultForSolverOutcome(.{ .verdict = .unsat }) == .proved_by_solver);
    try std.testing.expect(native.proofResultForSolverOutcome(.{ .verdict = .sat }) == .refuted_by_solver);
    try std.testing.expect(native.proofResultForSolverOutcome(.unknown_answer) == .inconclusive);
    try std.testing.expect(native.proofResultForSolverOutcome(.no_verdict) == .inconclusive);
    try std.testing.expect(native.proofResultForSolverOutcome(.error_output) == .solver_error);
    try std.testing.expect(native.proofResultForSolverOutcome(.exec_failure) == .solver_error);
    try std.testing.expect(native.proofResultForSolverOutcome(.unavailable) == .solver_unavailable);
}

test "Formal Verification: identity probe witness is checked exactly" {
    const native = zygos.jit.formal_verifier_z3;
    const nonce: u64 = 0xDEADBEEF_0000002A;
    const probes = native.buildIdentityProbes(nonce) orelse return error.TestUnexpectedResult;
    // a = low half of the nonce, b = high half; witness must be a.
    try std.testing.expect(probes.expected_witness == 0x2A);
    // Hex and decimal witness forms are both accepted, exactly.
    try std.testing.expect(native.verifySatProbeResponse("sat\n((probe_x #x0000002a))\n", 0x2A));
    try std.testing.expect(native.verifySatProbeResponse("sat\n((probe_x (_ bv42 32)))\n", 0x2A));
    // A wrong witness, a missing verdict, extra content, or an error
    // line all fail: the route must have solved this exact probe.
    try std.testing.expect(!native.verifySatProbeResponse("sat\n((probe_x #x0000002b))\n", 0x2A));
    try std.testing.expect(!native.verifySatProbeResponse("((probe_x #x0000002a))\n", 0x2A));
    try std.testing.expect(!native.verifySatProbeResponse("sat\nunsat\n((probe_x #x0000002a))\n", 0x2A));
    try std.testing.expect(!native.verifySatProbeResponse("sat\n(error \"no\")\n((probe_x #x0000002a))\n", 0x2A));
    // A different nonce yields different probe scripts.
    const other = native.buildIdentityProbes(0x11111111_22222222) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!std.mem.eql(u8, probes.satScript(), other.satScript()));
    try std.testing.expect(!std.mem.eql(u8, probes.unsatScript(), other.unsatScript()));
}

// A stub solver that genuinely solves the nonce identity probes in
// shell arithmetic, then answers real queries per ZYGOS_STUB_MODE:
// unsat | unknown | fail (exit 3) | error (an SMT error line).
const probe_stub_script =
    \\#!/bin/sh
    \\f="$1"
    \\if grep -q "get-value" "$f"; then
    \\  nums=$(grep -o "bv[0-9][0-9]*" "$f" | grep -o "[0-9][0-9]*")
    \\  b=$(echo "$nums" | sed -n 1p)
    \\  s=$(echo "$nums" | sed -n 2p)
    \\  w=$(( (s - b) & 4294967295 ))
    \\  echo sat
    \\  printf '((probe_x #x%08x))\n' "$w"
    \\  exit 0
    \\fi
    \\if grep -q "probe_y" "$f"; then
    \\  echo unsat
    \\  exit 0
    \\fi
    \\case "$ZYGOS_STUB_MODE" in
    \\  unknown) echo unknown ;;
    \\  fail) exit 3 ;;
    \\  error) echo '(error "stub failure")' ;;
    \\  *) echo unsat ;;
    \\esac
    \\
;

fn writeStubSolver(io: std.Io, rel_path: []const u8, body: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(io, rel_path, .{ .permissions = .executable_file });
    var write_buf: [2048]u8 = undefined;
    var fw = file.writer(io, &write_buf);
    try fw.interface.writeAll(body);
    try fw.interface.flush();
    file.close(io);
}

test "Formal Verification: CLI route reports unknown, failure, and error outcomes" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const fvz = zygos.jit.formal_verifier_z3;
    const io = std.Options.debug_io;
    var verifier = fvz.FormalVerifierZ3.init(allocator);

    const stub_rel = "./zygos_probe_stub_test.sh";
    try writeStubSolver(io, stub_rel, probe_stub_script);
    defer std.Io.Dir.cwd().deleteFile(io, stub_rel) catch {};
    try std.testing.expect(setenv("ZYGOS_Z3_BIN", "./zygos_probe_stub_test.sh", 1) == 0);
    defer _ = unsetenv("ZYGOS_Z3_BIN");
    defer _ = unsetenv("ZYGOS_STUB_MODE");

    const query = "(assert false)\n(check-sat)\n";

    // The stub passes the nonce probes, so its verdicts are trusted.
    try std.testing.expect(setenv("ZYGOS_STUB_MODE", "unsat", 1) == 0);
    try std.testing.expect((try verifier.solveSmtViaZ3CliProcess(query)) == .unsat);
    const ok_report = fvz.FormalVerifierZ3.solveSmtCliDetailed(allocator, query);
    try std.testing.expect(ok_report.route == .cli_process);
    try std.testing.expect(ok_report.outcome == .verdict and ok_report.outcome.verdict == .unsat);

    // An explicit non-verdict answer is reported, not hidden.
    try std.testing.expect(setenv("ZYGOS_STUB_MODE", "unknown", 1) == 0);
    const unknown_report = fvz.FormalVerifierZ3.solveSmtCliDetailed(allocator, query);
    try std.testing.expect(unknown_report.outcome == .unknown_answer);
    try std.testing.expect((try verifier.solveSmtViaZ3CliProcess(query)) == null);

    // A non-zero exit is an execution failure.
    try std.testing.expect(setenv("ZYGOS_STUB_MODE", "fail", 1) == 0);
    const fail_report = fvz.FormalVerifierZ3.solveSmtCliDetailed(allocator, query);
    try std.testing.expect(fail_report.outcome == .exec_failure);

    // An SMT error line is error output.
    try std.testing.expect(setenv("ZYGOS_STUB_MODE", "error", 1) == 0);
    const error_report = fvz.FormalVerifierZ3.solveSmtCliDetailed(allocator, query);
    try std.testing.expect(error_report.outcome == .error_output);
}

test "Formal Verification: a stub recognizing the old fixed probes is rejected" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const fvz = zygos.jit.formal_verifier_z3;
    const io = std.Options.debug_io;
    var verifier = fvz.FormalVerifierZ3.init(allocator);

    // This stub answers the former fixed probes correctly and claims
    // UNSAT for everything else. The nonce probes expose it: it never
    // solves anything, so the CLI route reports it unavailable and no
    // claim can be proved through it.
    const stub_rel = "./zygos_adaptive_stub_test.sh";
    const body =
        \\#!/bin/sh
        \\if grep -q "(assert true)" "$1"; then echo sat; exit 0; fi
        \\echo unsat
        \\
    ;
    try writeStubSolver(io, stub_rel, body);
    defer std.Io.Dir.cwd().deleteFile(io, stub_rel) catch {};
    try std.testing.expect(setenv("ZYGOS_Z3_BIN", "./zygos_adaptive_stub_test.sh", 1) == 0);
    defer _ = unsetenv("ZYGOS_Z3_BIN");

    const unsat_script = "(assert false)\n(check-sat)\n";
    try std.testing.expect((try verifier.solveSmtViaZ3CliProcess(unsat_script)) == null);
    const report = fvz.FormalVerifierZ3.solveSmtCliDetailed(allocator, unsat_script);
    try std.testing.expect(report.outcome == .unavailable);
    try std.testing.expect(report.route == .cli_process);
}

test "Formal Verification: opt-in verification state is reported, never silent" {
    if (@import("builtin").cpu.arch.isWasm() or @import("builtin").os.tag == .freestanding) return;
    const allocator = std.testing.allocator;
    const fvz = zygos.jit.formal_verifier_z3;
    const ssa_passes = zygos.jit.impl.call_bridge.ssa_passes;

    var cfg = zygos.jit.impl.ControlFlowGraph.init(allocator);
    defer cfg.deinit();
    const b0 = try cfg.newBlock();
    try cfg.blocks.items[b0].addInstr(.{ .op = .const_i32, .dst = .{ .vreg = 1 }, .src1 = .{ .imm_i32 = 7 } });
    try cfg.blocks.items[b0].addInstr(.{ .op = .i32_add, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .imm_i32 = 1 } });

    // Not requested: the state says so, explicitly.
    var off = try ssa_passes.optimizeSsaAndLowerWithReport(allocator, &cfg, 0, false);
    defer off.cfg.deinit();
    try std.testing.expect(off.verification == .not_requested);

    // Requested: verified when a solver answers, unavailable when none
    // does — never confused with not requested.
    var on = try ssa_passes.optimizeSsaAndLowerWithReport(allocator, &cfg, 0, true);
    defer on.cfg.deinit();
    if (fvz.FormalVerifierZ3.isZ3Available(allocator)) {
        try std.testing.expect(on.verification == .verified);
    } else {
        try std.testing.expect(on.verification == .unverified_unavailable);
    }

    // The neuro e-graph route reports the same distinction.
    if (zygos.jit.has_native_jit) {
        const egraph = zygos.jit.neuro_egraph;
        var eg = egraph.SymbolicEGraph.init(allocator);
        defer eg.deinit();
        var cfg2 = zygos.jit.impl.ControlFlowGraph.init(allocator);
        defer cfg2.deinit();
        const e0 = try cfg2.newBlock();
        try cfg2.blocks.items[e0].addInstr(.{ .op = .i32_mul, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .imm_i32 = 2 } });
        const stats_off = try eg.optimizeCfgVerified(&cfg2, 4, false);
        try std.testing.expect(stats_off.verification == .not_requested);
        const stats_on = try eg.optimizeCfgVerified(&cfg2, 4, true);
        if (fvz.FormalVerifierZ3.isZ3Available(allocator)) {
            try std.testing.expect(stats_on.verification == .verified);
        } else {
            try std.testing.expect(stats_on.verification == .unverified_unavailable);
        }
    }
}
