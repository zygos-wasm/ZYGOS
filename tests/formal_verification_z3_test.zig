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

        try std.testing.expect((try verifier.verifyGvnPass(&cfg_b, &cfg_a)).isProved());
        try std.testing.expect((try verifier.verifyGvnPass(&cfg_b, &cfg_bad)) == .not_proved);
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

        try std.testing.expect((try verifier.verifyLicmPass(&cfg_before, &cfg_after, h_a)).isProved());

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

        try std.testing.expect(!(try verifier.verifyLicmPass(&cfg_before, &cfg_bad_licm, h_bad)).isProved());
    }

    // 3. BCE Static Elimination Proof (UNSAT safe vs SAT out-of-bounds counterexamples)
    try std.testing.expect((try verifier.verifyBceElimination(0, 1020, 0, 4, 4096)).isProved());
    try std.testing.expect(!(try verifier.verifyBceElimination(0, 4095, 16, 4, 4096)).isProved());
    try std.testing.expect(!(try verifier.verifyBceElimination(-1, 100, 0, 4, 4096)).isProved());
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
    try std.testing.expect((try verifier.proveEquivalence(&cfg_b, &cfg_bad)) == .not_proved);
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
