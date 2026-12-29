const std = @import("std");
const zygos = @import("zygos");

test "Formal Verification - ISLE DSL Rule Completeness & Soundness" {
    const allocator = std.testing.allocator;

    var compiler = zygos.jit.isle_dsl.IsleDslCompiler.init(allocator);
    defer compiler.deinit();

    try compiler.loadStandardRules();

    const is_sound = compiler.verifyAllRulesSound();
    try std.testing.expect(is_sound);

    const x86_rule = compiler.matchRule(.i32_add, .x86_64);
    try std.testing.expect(x86_rule != null);
    try std.testing.expectEqualStrings("x86_64_i32_add", x86_rule.?.name);
}

test "Formal Verification - Z3 SMT Equivalence Proofs" {
    const allocator = std.testing.allocator;

    var cfg1 = zygos.jit.ir.ControlFlowGraph.init(allocator);
    defer cfg1.deinit();

    var cfg2 = zygos.jit.ir.ControlFlowGraph.init(allocator);
    defer cfg2.deinit();

    const b1 = try cfg1.newBlock();
    const b2 = try cfg2.newBlock();

    try cfg1.blocks.items[b1].addInstr(.{
        .op = .i32_add,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 2 },
    });

    try cfg2.blocks.items[b2].addInstr(.{
        .op = .i32_add,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 2 },
    });

    var verifier = zygos.jit.formal_verifier_z3.FormalVerifierZ3.init(allocator);
    const result = try verifier.proveEquivalence(&cfg1, &cfg2);
    try std.testing.expect(result.provedByAnyParty());
}

test "Formal Verification - Z3 SMT Counterexample on Semantic Divergence" {
    const allocator = std.testing.allocator;

    var cfg1 = zygos.jit.ir.ControlFlowGraph.init(allocator);
    defer cfg1.deinit();

    var cfg2 = zygos.jit.ir.ControlFlowGraph.init(allocator);
    defer cfg2.deinit();

    const b1 = try cfg1.newBlock();
    const b2 = try cfg2.newBlock();

    // cfg1 computes (vreg_1 + vreg_2)
    try cfg1.blocks.items[b1].addInstr(.{
        .op = .i32_add,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 2 },
    });

    // cfg2 computes illegal mutation: (vreg_1 - vreg_2)
    try cfg2.blocks.items[b2].addInstr(.{
        .op = .i32_sub,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 2 },
    });

    var verifier = zygos.jit.formal_verifier_z3.FormalVerifierZ3.init(allocator);
    const is_equivalent = try verifier.proveEquivalence(&cfg1, &cfg2);
    // Solver must detect counterexample and reject equivalence
    try std.testing.expect(!is_equivalent.provedByAnyParty());
}

test "Formal Verification - Multi-Instruction Chain Semantic Verification" {
    const allocator = std.testing.allocator;

    var cfg1 = zygos.jit.ir.ControlFlowGraph.init(allocator);
    defer cfg1.deinit();

    var cfg2 = zygos.jit.ir.ControlFlowGraph.init(allocator);
    defer cfg2.deinit();

    const b1 = try cfg1.newBlock();
    const b2 = try cfg2.newBlock();

    // cfg1: vreg_3 = vreg_1 + vreg_2; vreg_4 = vreg_3 * vreg_1
    try cfg1.blocks.items[b1].addInstr(.{
        .op = .i32_add,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 2 },
    });
    try cfg1.blocks.items[b1].addInstr(.{
        .op = .i32_mul,
        .dst = .{ .vreg = 4 },
        .src1 = .{ .vreg = 3 },
        .src2 = .{ .vreg = 1 },
    });

    // cfg2: divergent chain: vreg_3 = vreg_1 + vreg_2; vreg_4 = vreg_3 + vreg_1
    try cfg2.blocks.items[b2].addInstr(.{
        .op = .i32_add,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 2 },
    });
    try cfg2.blocks.items[b2].addInstr(.{
        .op = .i32_add,
        .dst = .{ .vreg = 4 },
        .src1 = .{ .vreg = 3 },
        .src2 = .{ .vreg = 1 },
    });

    var verifier = zygos.jit.formal_verifier_z3.FormalVerifierZ3.init(allocator);
    const is_equivalent = try verifier.proveEquivalence(&cfg1, &cfg2);
    try std.testing.expect(!is_equivalent.provedByAnyParty());
}

test "Formal Verification - Native Lowering Rule Equivalence (x86_64 and ARM64)" {
    const allocator = std.testing.allocator;
    var verifier = zygos.jit.formal_verifier_z3.FormalVerifierZ3.init(allocator);

    // x86_64 32-bit addition (zero-extended to 64-bit rax)
    const x86_i32 = try verifier.verifyLoweringEquivalence(.i32_add, "add eax, ebx", .x86_64);
    try std.testing.expect(x86_i32.provedByAnyParty());

    // ARM64 32-bit addition (zero-extended to 64-bit x0)
    const arm_i32 = try verifier.verifyLoweringEquivalence(.i32_add, "add w0, w1, w2", .arm64);
    try std.testing.expect(arm_i32.provedByAnyParty());

    // x86_64 64-bit addition
    const x86_i64 = try verifier.verifyLoweringEquivalence(.i64_add, "add rax, rbx", .x86_64);
    try std.testing.expect(x86_i64.provedByAnyParty());

    // ARM64 64-bit addition
    const arm_i64 = try verifier.verifyLoweringEquivalence(.i64_add, "add x0, x1, x2", .arm64);
    try std.testing.expect(arm_i64.provedByAnyParty());

    // Guarded memory load lowering
    const load_valid = try verifier.verifyLoweringEquivalence(.i32_load, "mov eax, dword ptr [r14 + rbx]", .x86_64);
    try std.testing.expect(load_valid.provedByAnyParty());
}

test "Formal Verification - Native Lowering Mutation Counterexample Rejection" {
    const allocator = std.testing.allocator;
    var verifier = zygos.jit.formal_verifier_z3.FormalVerifierZ3.init(allocator);

    // Mutation 1: Opcode mismatch (IR expects add, native rule performs sub)
    const bad_op = try verifier.verifyLoweringEquivalence(.i32_add, "sub eax, ebx", .x86_64);
    try std.testing.expect(!bad_op.provedByAnyParty());

    // Mutation 2: Width truncation (IR expects 64-bit add, native rule truncates to 32-bit eax)
    const bad_width_x86 = try verifier.verifyLoweringEquivalence(.i64_add, "add eax, ebx", .x86_64);
    try std.testing.expect(!bad_width_x86.provedByAnyParty());

    // Mutation 3: ARM64 width truncation (IR expects 64-bit add, native rule uses 32-bit w0)
    const bad_width_arm = try verifier.verifyLoweringEquivalence(.i64_add, "add w0, w1, w2", .arm64);
    try std.testing.expect(!bad_width_arm.provedByAnyParty());
}

test "Formal Verification - Table Bounds & Call Indirect Trapping Invariant" {
    const allocator = std.testing.allocator;
    var verifier = zygos.jit.formal_verifier_z3.FormalVerifierZ3.init(allocator);

    // When trapping on out-of-bounds access is ACTIVE: Z3 proves UNSAT (safe)
    const safe_with_trap = try verifier.verifyTableBoundsInvariant(true);
    try std.testing.expect(safe_with_trap.provedByAnyParty());

    // When trapping is BYPASSED / OMITTED: Z3 generates counterexample SAT (vulnerable)
    const unsafe_without_trap = try verifier.verifyTableBoundsInvariant(false);
    try std.testing.expect(!unsafe_without_trap.provedByAnyParty());
}

test "Formal Verification - Spectre v2 & BHI Speculation Fence Hardening" {
    const allocator = std.testing.allocator;

    var hardener = zygos.jit.spectre_mitigation.SpectreHardener.init(allocator, .full_bhi_hardened);

    var code_buf = std.ArrayList(u8).empty;
    defer code_buf.deinit(allocator);

    try hardener.emitSpeculationFence(&code_buf);

    try std.testing.expect(code_buf.items.len > 0);

    const fuzz_passed = try hardener.fuzzOpcodeSequence(code_buf.items);
    try std.testing.expect(fuzz_passed);
}

test "Formal Verification - Spectre v2 BHI Fuzzer Detects Unhardened Indirect Branch" {
    const allocator = std.testing.allocator;

    var hardener = zygos.jit.spectre_mitigation.SpectreHardener.init(allocator, .full_bhi_hardened);

    // Unhardened raw indirect call opcode sequence without lfence/isb
    const raw_indirect_jmp = [_]u8{ 0xFF, 0x24, 0x25, 0x00, 0x00, 0x00, 0x00 };

    const is_safe = try hardener.fuzzOpcodeSequence(&raw_indirect_jmp);
    try std.testing.expect(!is_safe); // Correctly flagged as vulnerable!
}

test "Formal Verification - Multi-Output Divergence, Memory Store-Load, Acyclic Branching, and Strict Lowering" {
    const allocator = std.testing.allocator;
    var verifier = zygos.jit.formal_verifier_z3.FormalVerifierZ3.init(allocator);
    const CFG = zygos.jit.ir.ControlFlowGraph;

    // 1. Multi-output divergence: earlier written vreg differs even though last_dst matches
    {
        var cfg_b = CFG.init(allocator);
        defer cfg_b.deinit();
        var cfg_a = CFG.init(allocator);
        defer cfg_a.deinit();
        const b0 = try cfg_b.newBlock();
        const a0 = try cfg_a.newBlock();

        try cfg_b.blocks.items[b0].addInstr(.{ .op = .i32_add, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .vreg = 2 } });
        try cfg_b.blocks.items[b0].addInstr(.{ .op = .mov, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 1 } });

        try cfg_a.blocks.items[a0].addInstr(.{ .op = .i32_sub, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 1 }, .src2 = .{ .vreg = 2 } });
        try cfg_a.blocks.items[a0].addInstr(.{ .op = .mov, .dst = .{ .vreg = 4 }, .src1 = .{ .vreg = 1 } });

        try std.testing.expect(!(try verifier.proveEquivalence(&cfg_b, &cfg_a)).provedByAnyParty());
    }

    // 2. Memory store-to-load forwarding equivalence
    {
        var cfg_b = CFG.init(allocator);
        defer cfg_b.deinit();
        var cfg_a = CFG.init(allocator);
        defer cfg_a.deinit();
        const b0 = try cfg_b.newBlock();
        const a0 = try cfg_a.newBlock();

        try cfg_b.blocks.items[b0].addInstr(.{ .op = .i32_store, .src1 = .{ .vreg = 1 }, .src2 = .{ .vreg = 2 } });
        try cfg_b.blocks.items[b0].addInstr(.{ .op = .i32_load, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 1 } });

        try cfg_a.blocks.items[a0].addInstr(.{ .op = .i32_store, .src1 = .{ .vreg = 1 }, .src2 = .{ .vreg = 2 } });
        try cfg_a.blocks.items[a0].addInstr(.{ .op = .mov, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 2 } });

        try std.testing.expect((try verifier.proveEquivalence(&cfg_b, &cfg_a)).provedByAnyParty());
    }

    // 3. Acyclic diamond CFG equivalence vs shift
    {
        var cfg_b = CFG.init(allocator);
        defer cfg_b.deinit();
        const entry = try cfg_b.newBlock();
        const then_b = try cfg_b.newBlock();
        const else_b = try cfg_b.newBlock();
        const merge_b = try cfg_b.newBlock();

        try cfg_b.blocks.items[entry].addInstr(.{ .op = .branch_if, .src1 = .{ .vreg = 1 }, .extra = then_b });
        try cfg_b.addEdge(entry, then_b);
        try cfg_b.addEdge(entry, else_b);

        try cfg_b.blocks.items[then_b].addInstr(.{ .op = .i32_add, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 2 }, .src2 = .{ .vreg = 2 } });
        try cfg_b.blocks.items[then_b].addInstr(.{ .op = .jump, .extra = merge_b });
        try cfg_b.addEdge(then_b, merge_b);

        try cfg_b.blocks.items[else_b].addInstr(.{ .op = .i32_mul, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 2 }, .src2 = .{ .imm_i32 = 2 } });
        try cfg_b.blocks.items[else_b].addInstr(.{ .op = .jump, .extra = merge_b });
        try cfg_b.addEdge(else_b, merge_b);

        try cfg_b.blocks.items[merge_b].addInstr(.{ .op = .nop });

        var cfg_a = CFG.init(allocator);
        defer cfg_a.deinit();
        const a0 = try cfg_a.newBlock();
        try cfg_a.blocks.items[a0].addInstr(.{ .op = .i32_shl, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 2 }, .src2 = .{ .imm_i32 = 1 } });

        try std.testing.expect((try verifier.proveEquivalence(&cfg_b, &cfg_a)).provedByAnyParty());
    }

    // 4. Strict architectural register & memory operand validation in verifyLoweringEquivalence
    try std.testing.expect(!(try verifier.verifyLoweringEquivalence(.i32_add, "add eax, invalid_reg", .x86_64)).provedByAnyParty());
    try std.testing.expect(!(try verifier.verifyLoweringEquivalence(.i64_add, "add rax, ebx", .x86_64)).provedByAnyParty());
    try std.testing.expect(!(try verifier.verifyLoweringEquivalence(.i32_load, "mov eax, ebx", .x86_64)).provedByAnyParty());
    try std.testing.expect((try verifier.verifyLoweringEquivalence(.i32_add, "addw a0, a1, a2", .riscv64)).provedByAnyParty());
}
