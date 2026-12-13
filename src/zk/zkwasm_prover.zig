const std = @import("std");
const builtin = @import("builtin");

pub const goldilocks = @import("goldilocks.zig");
pub const trace_schema = @import("trace_schema.zig");
pub const trace_table = @import("trace_table.zig");
pub const wasm_decoder = @import("wasm_decoder.zig");
pub const wasm_validator = @import("wasm_validator.zig");
pub const wasm_program_vk = @import("wasm_program_vk.zig");
pub const wasm_trace_vm = @import("wasm_trace_vm.zig");
pub const air_constraints = @import("air_constraints.zig");
pub const logup = @import("logup.zig");
pub const fri = @import("fri.zig");
pub const multi_matrix_tree = @import("multi_matrix_tree.zig");
pub const stark_types = @import("stark_types.zig");
pub const deep_ali = @import("deep_ali.zig");

pub const Fp = goldilocks.Fp;
pub const Fp2 = goldilocks.Fp2;
pub const Hash = goldilocks.Hash;
pub const MerkleProof = goldilocks.MerkleProof;
pub const BatchMerkleProof = goldilocks.BatchMerkleProof;
pub const MerkleTree = goldilocks.MerkleTree;
pub const Transcript = goldilocks.Transcript;

pub const ProgramVk = wasm_program_vk.ProgramVk;
pub const PreparedProgram = wasm_program_vk.PreparedProgram;
pub const LookupTableData = trace_schema.LookupTableData;
pub const MultiChipTrace = trace_table.MultiChipTrace;
pub const StarkProof = stark_types.StarkProof;
pub const FriConfig = fri.FriConfig;
pub const FriProof = fri.FriProof;
pub const FriProtocol = fri.FriProtocol;

pub const FRI_BLOWUP: usize = stark_types.FRI_BLOWUP;
pub const DEFAULT_NUM_QUERIES: usize = stark_types.DEFAULT_NUM_QUERIES;
pub const TRANSCRIPT_DOMAIN_LABEL = stark_types.TRANSCRIPT_DOMAIN_LABEL;

const prover_helpers = @import("prover_helpers.zig");
const has_threads = builtin.os.tag != .freestanding and builtin.os.tag != .uefi and !builtin.cpu.arch.isWasm();

const freeSliceGroup = prover_helpers.freeSliceGroup;
const extendColsFp = prover_helpers.extendColsFp;
const extendColsFp2 = prover_helpers.extendColsFp2;
const evalFpColsOod = prover_helpers.evalFpColsOod;
const evalFp2ColsOod = prover_helpers.evalFp2ColsOod;
const evalQuotientChunksOod = prover_helpers.evalQuotientChunksOod;
const toConstSlicesFp = prover_helpers.toConstSlicesFp;
const toConstSlicesFp2 = prover_helpers.toConstSlicesFp2;
const RecorderOracle = prover_helpers.RecorderOracle;

pub const ProverOptions = prover_helpers.ProverOptions;

pub const ZkWasmProver = struct {
    pub fn proveModuleExecution(
        allocator: std.mem.Allocator,
        wasm_bytes: []const u8,
        export_name: []const u8,
        args: []const i64,
    ) !StarkProof {
        return proveModuleExecutionWithConfig(allocator, wasm_bytes, export_name, args, stark_types.friConfig());
    }

    pub fn proveModuleExecutionWithConfig(
        allocator: std.mem.Allocator,
        wasm_bytes: []const u8,
        export_name: []const u8,
        args: []const i64,
        fri_cfg: fri.FriConfig,
    ) !StarkProof {
        return proveModuleExecutionWithOptions(allocator, wasm_bytes, export_name, args, .{ .fri_config = fri_cfg });
    }

    pub fn proveModuleExecutionWithOptions(
        allocator: std.mem.Allocator,
        wasm_bytes: []const u8,
        export_name: []const u8,
        args: []const i64,
        opts: ProverOptions,
    ) !StarkProof {
        var prog = try PreparedProgram.compile(allocator, wasm_bytes);
        defer prog.deinit();
        var lookup_data = try LookupTableData.build(allocator);
        defer lookup_data.deinit(allocator);
        return provePreparedWithOptions(allocator, &prog, &lookup_data, export_name, args, opts);
    }

    pub fn provePrepared(
        allocator: std.mem.Allocator,
        prog: *const PreparedProgram,
        lookup_data: *const LookupTableData,
        export_name: []const u8,
        args: []const i64,
    ) !StarkProof {
        return provePreparedWithConfig(allocator, prog, lookup_data, export_name, args, stark_types.friConfig());
    }

    pub fn provePreparedWithConfig(
        allocator: std.mem.Allocator,
        prog: *const PreparedProgram,
        lookup_data: *const LookupTableData,
        export_name: []const u8,
        args: []const i64,
        fri_cfg: fri.FriConfig,
    ) !StarkProof {
        return provePreparedCheckingState(allocator, prog, lookup_data, export_name, args, fri_cfg, null, null, null);
    }

    pub fn provePreparedWithOptions(
        allocator: std.mem.Allocator,
        prog: *const PreparedProgram,
        lookup_data: *const LookupTableData,
        export_name: []const u8,
        args: []const i64,
        opts: ProverOptions,
    ) !StarkProof {
        return provePreparedCheckingStateWithOptions(allocator, prog, lookup_data, export_name, args, opts, null, null, null);
    }

    pub fn provePreparedCheckingState(
        allocator: std.mem.Allocator,
        prog: *const PreparedProgram,
        lookup_data: *const LookupTableData,
        export_name: []const u8,
        args: []const i64,
        fri_cfg: fri.FriConfig,
        expected_output: ?i64,
        expected_mem_pages: ?u32,
        expected_state_digest: ?[32]u8,
    ) !StarkProof {
        return provePreparedCheckingStateWithOptions(allocator, prog, lookup_data, export_name, args, .{ .fri_config = fri_cfg }, expected_output, expected_mem_pages, expected_state_digest);
    }

    pub fn provePreparedCheckingStateWithOptions(
        allocator: std.mem.Allocator,
        prog: *const PreparedProgram,
        lookup_data: *const LookupTableData,
        export_name: []const u8,
        args: []const i64,
        opts: ProverOptions,
        expected_output: ?i64,
        expected_mem_pages: ?u32,
        expected_state_digest: ?[32]u8,
    ) !StarkProof {
        if (!stark_types.isValidFriConfig(opts.fri_config)) return error.InvalidFriConfig;
        var exec_out: i64 = 0;
        var trace = blk: {
            var exec = try wasm_trace_vm.TraceVm.executeExportWithLimit(allocator, prog, export_name, args, opts.max_trace_steps);
            defer exec.deinit();
            if (expected_output) |exp_out| if (exec.output != exp_out) return error.StateMismatch;
            if (expected_mem_pages) |exp_pages| if (exec.final_mem_pages != exp_pages) return error.StateMismatch;
            if (expected_state_digest) |exp_dig| if (!std.mem.eql(u8, &exec.final_state_digest, &exp_dig)) return error.StateMismatch;
            exec_out = exec.output;
            break :blk try MultiChipTrace.build(allocator, prog, &exec);
        };
        defer trace.deinit();
        return proveTraceInternal(allocator, prog, lookup_data, &trace, export_name, args, exec_out, true, opts.fri_config);
    }

    pub fn proveTrace(
        allocator: std.mem.Allocator,
        prog: *const PreparedProgram,
        lookup_data: *const LookupTableData,
        trace: *const MultiChipTrace,
        export_name: []const u8,
        raw_args: []const i64,
        output_i64: i64,
    ) !StarkProof {
        return proveTraceWithConfig(allocator, prog, lookup_data, trace, export_name, raw_args, output_i64, stark_types.friConfig());
    }

    pub fn proveTraceWithConfig(
        allocator: std.mem.Allocator,
        prog: *const PreparedProgram,
        lookup_data: *const LookupTableData,
        trace: *const MultiChipTrace,
        export_name: []const u8,
        raw_args: []const i64,
        output_i64: i64,
        fri_cfg: fri.FriConfig,
    ) !StarkProof {
        if (!stark_types.isValidFriConfig(fri_cfg)) return error.InvalidFriConfig;
        return proveTraceInternal(allocator, prog, lookup_data, trace, export_name, raw_args, output_i64, true, fri_cfg);
    }

    /// Generates a STARK proof bypassing prover-side algebraic pre-checks so
    /// adversarial suites can verify `ZkWasmVerifier.verify` independently rejects forged traces.
    pub fn proveTraceUnchecked(
        allocator: std.mem.Allocator,
        prog: *const PreparedProgram,
        lookup_data: *const LookupTableData,
        trace: *const MultiChipTrace,
        export_name: []const u8,
        raw_args: []const i64,
        output_i64: i64,
    ) !StarkProof {
        return proveTraceInternal(allocator, prog, lookup_data, trace, export_name, raw_args, output_i64, false, stark_types.friConfig());
    }

    /// Generates a STARK proof with caller-supplied FriConfig bypassing security policy floor
    /// for adversarial downgrade rejection tests.
    pub fn proveTraceUncheckedWithConfig(
        allocator: std.mem.Allocator,
        prog: *const PreparedProgram,
        lookup_data: *const LookupTableData,
        trace: *const MultiChipTrace,
        export_name: []const u8,
        raw_args: []const i64,
        output_i64: i64,
        fri_cfg: fri.FriConfig,
    ) !StarkProof {
        return proveTraceInternal(allocator, prog, lookup_data, trace, export_name, raw_args, output_i64, false, fri_cfg);
    }

    fn proveTraceInternal(
        allocator: std.mem.Allocator,
        prog: *const PreparedProgram,
        lookup_data: *const LookupTableData,
        trace: *const MultiChipTrace,
        export_name: []const u8,
        raw_args: []const i64,
        output_i64: i64,
        enforce_soundness_precheck: bool,
        fri_cfg: fri.FriConfig,
    ) !StarkProof {
        if (fri_cfg.blowup_factor != FRI_BLOWUP or
            fri_cfg.num_queries == 0 or
            fri_cfg.max_remainder_len < FRI_BLOWUP or
            !std.math.isPowerOfTwo(fri_cfg.max_remainder_len) or
            !fri_cfg.domain_offset.eql(Fp.init(goldilocks.GENERATOR)))
        {
            return error.InvalidFriConfig;
        }
        const exp = prog.vk.findExport(export_name) orelse return error.ExportNotFound;
        const exec_len = trace.exec_domain_len;
        const rom_len = trace.rom_domain_len;
        const init_len = trace.init_mem_domain_len;
        const lkp_len = trace.lookup_domain_len;
        if (exec_len < 8 or !std.math.isPowerOfTwo(exec_len)) return error.InvalidTraceLength;
        if (rom_len != prog.vk.rom_domain_len or init_len != prog.vk.init_mem_domain_len or lkp_len != trace_schema.LOOKUP_DOMAIN_LEN) {
            return error.InvalidTraceLength;
        }

        const canon_args = try stark_types.canonicalizeArgs(allocator, exp, raw_args);
        defer allocator.free(canon_args);
        const output_u64 = try stark_types.canonicalizeOutput(output_i64, exp);

        const shift = Fp.init(goldilocks.GENERATOR);
        const eval_exec = exec_len * FRI_BLOWUP;
        const eval_rom = rom_len * FRI_BLOWUP;
        const eval_init = init_len * FRI_BLOWUP;
        const eval_lkp = lkp_len * FRI_BLOWUP;

        // Phase 1: Main traces, multiplicities, and preprocessed LDEs.
        var exec_main_live = true;
        var exec_main_lde = try extendColsFp(trace_schema.NUM_EXEC_MAIN_COLS, allocator, &trace.exec_cols, shift);
        defer if (exec_main_live) freeSliceGroup(Fp, allocator, &exec_main_lde);

        var rom_mult_slice = [1][]Fp{trace.rom_mult};
        var rom_mult_live = true;
        var rom_mult_lde = try extendColsFp(trace_schema.NUM_ROM_MULT_COLS, allocator, &rom_mult_slice, shift);
        defer if (rom_mult_live) freeSliceGroup(Fp, allocator, &rom_mult_lde);

        var lkp_mult_live = true;
        var lkp_mult_lde = try extendColsFp(trace_schema.NUM_LOOKUP_MULT_COLS, allocator, &trace.lookup_mult, shift);
        defer if (lkp_mult_live) freeSliceGroup(Fp, allocator, &lkp_mult_lde);

        var rom_const_live = true;
        var rom_const_lde = try extendColsFp(wasm_program_vk.NUM_ROM_COLS, allocator, &prog.rom_cols, shift);
        defer if (rom_const_live) freeSliceGroup(Fp, allocator, &rom_const_lde);
        var rom_const_cs = toConstSlicesFp(wasm_program_vk.NUM_ROM_COLS, &rom_const_lde);
        var rom_const_tree_live = true;
        var rom_const_tree = try MerkleTree.buildPairedFromRowSlices(allocator, &rom_const_cs, eval_rom);
        defer if (rom_const_tree_live) rom_const_tree.deinit(allocator);

        var init_const_live = true;
        var init_const_lde = try extendColsFp(wasm_program_vk.NUM_INIT_MEM_COLS, allocator, &prog.init_mem_cols, shift);
        defer if (init_const_live) freeSliceGroup(Fp, allocator, &init_const_lde);
        var init_const_cs = toConstSlicesFp(wasm_program_vk.NUM_INIT_MEM_COLS, &init_const_lde);
        var init_const_tree_live = true;
        var init_const_tree = try MerkleTree.buildPairedFromRowSlices(allocator, &init_const_cs, eval_init);
        defer if (init_const_tree_live) init_const_tree.deinit(allocator);

        var lkp_const_live = true;
        var lkp_const_lde = try extendColsFp(trace_schema.NUM_LOOKUP_CONST_COLS, allocator, &lookup_data.cols, shift);
        defer if (lkp_const_live) freeSliceGroup(Fp, allocator, &lkp_const_lde);
        var lkp_const_cs = toConstSlicesFp(trace_schema.NUM_LOOKUP_CONST_COLS, &lkp_const_lde);
        var lkp_const_tree_live = true;
        var lkp_const_tree = try MerkleTree.buildPairedFromRowSlices(allocator, &lkp_const_cs, eval_lkp);
        defer if (lkp_const_tree_live) lkp_const_tree.deinit(allocator);

        var exec_main_cs = toConstSlicesFp(trace_schema.NUM_EXEC_MAIN_COLS, &exec_main_lde);
        var rom_mult_cs = toConstSlicesFp(trace_schema.NUM_ROM_MULT_COLS, &rom_mult_lde);
        var lkp_mult_cs = toConstSlicesFp(trace_schema.NUM_LOOKUP_MULT_COLS, &lkp_mult_lde);
        const p1_mats = [_]multi_matrix_tree.MatrixInput{
            .{ .eval_len = eval_exec, .fp_cols = &exec_main_cs },
            .{ .eval_len = eval_rom, .fp_cols = &rom_mult_cs },
            .{ .eval_len = eval_lkp, .fp_cols = &lkp_mult_cs },
        };
        var p1_tree_live = true;
        var p1_tree = try multi_matrix_tree.MultiMatrixTree.build(allocator, &p1_mats);
        defer if (p1_tree_live) p1_tree.deinit(allocator);
        const p1_root = p1_tree.root();

        var transcript = deep_ali.initPublicTranscriptWithConfig(&prog.vk, exp, lookup_data.root, exec_len, canon_args, output_i64, output_u64, fri_cfg);
        transcript.appendHash(p1_root);
        const alpha = transcript.challengeFp2();
        const gamma = transcript.challengeFp2();

        // Phase 2: LogUp auxiliary columns and global balance.
        var aux_live = true;
        var aux = try logup.LogupAuxTables.build(allocator, prog, trace, lookup_data, alpha, gamma);
        defer if (aux_live) aux.deinit();
        if (enforce_soundness_precheck) {
            const chip_sum = logup.sumPartialTotals(&aux.exec_sums, &aux.rom_sums, &aux.init_sums, &aux.lookup_sums);
            const pub_sum = try logup.computePublicArgsLogupSum(exp, canon_args, alpha, gamma);
            if (!chip_sum.add(pub_sum).eql(Fp2.ZERO)) return error.InvalidTraceWitness;
        }
        const exec_sums = aux.exec_sums;
        const rom_sums = aux.rom_sums;
        const init_sums = aux.init_sums;
        const lookup_sums = aux.lookup_sums;

        var exec_aux_live = true;
        var exec_aux_lde = try extendColsFp2(trace_schema.NUM_EXEC_AUX_COLS, allocator, &aux.exec_aux, shift);
        defer if (exec_aux_live) freeSliceGroup(Fp2, allocator, &exec_aux_lde);
        var rom_aux_live = true;
        var rom_aux_lde = try extendColsFp2(trace_schema.NUM_ROM_AUX_COLS, allocator, &aux.rom_aux, shift);
        defer if (rom_aux_live) freeSliceGroup(Fp2, allocator, &rom_aux_lde);
        var init_aux_live = true;
        var init_aux_lde = try extendColsFp2(trace_schema.NUM_INIT_AUX_COLS, allocator, &aux.init_aux, shift);
        defer if (init_aux_live) freeSliceGroup(Fp2, allocator, &init_aux_lde);
        var lkp_aux_live = true;
        var lkp_aux_lde = try extendColsFp2(trace_schema.NUM_LOOKUP_AUX_COLS, allocator, &aux.lookup_aux, shift);
        defer if (lkp_aux_live) freeSliceGroup(Fp2, allocator, &lkp_aux_lde);

        var exec_aux_cs = toConstSlicesFp2(trace_schema.NUM_EXEC_AUX_COLS, &exec_aux_lde);
        var rom_aux_cs = toConstSlicesFp2(trace_schema.NUM_ROM_AUX_COLS, &rom_aux_lde);
        var init_aux_cs = toConstSlicesFp2(trace_schema.NUM_INIT_AUX_COLS, &init_aux_lde);
        var lkp_aux_cs = toConstSlicesFp2(trace_schema.NUM_LOOKUP_AUX_COLS, &lkp_aux_lde);
        const p2_mats = [_]multi_matrix_tree.MatrixInput{
            .{ .eval_len = eval_exec, .fp2_cols = &exec_aux_cs },
            .{ .eval_len = eval_rom, .fp2_cols = &rom_aux_cs },
            .{ .eval_len = eval_init, .fp2_cols = &init_aux_cs },
            .{ .eval_len = eval_lkp, .fp2_cols = &lkp_aux_cs },
        };
        var p2_tree_live = true;
        var p2_tree = try multi_matrix_tree.MultiMatrixTree.build(allocator, &p2_mats);
        defer if (p2_tree_live) p2_tree.deinit(allocator);
        const p2_root = p2_tree.root();

        deep_ali.absorbPhase2(&transcript, p2_root, &exec_sums, &rom_sums, &init_sums, &lookup_sums);
        const air_beta = transcript.challengeFp2();
        const rho_trans = transcript.challengeFp2();
        const rho_b0 = transcript.challengeFp2();
        const rho_blast = transcript.challengeFp2();

        // Phase 3: Constraint quotient chunks per chip.
        const ch = air_constraints.ChallengeSet{
            .alpha = alpha,
            .gamma = gamma,
            .air_beta = air_beta,
            .rho_trans = rho_trans,
            .rho_b0 = rho_b0,
            .rho_blast = rho_blast,
        };
        const pub_in = deep_ali.makePublicBoundary(&prog.vk, exp, output_u64, exec_len);

        var exec_q_live = true;
        var rom_q_live = true;
        var init_q_live = true;
        var lkp_q_live = true;
        var exec_q_lde: [4][]Fp2 = undefined;
        var rom_q_lde: [4][]Fp2 = undefined;
        var init_q_lde: [4][]Fp2 = undefined;
        var lkp_q_lde: [4][]Fp2 = undefined;
        {
            const exec_drifts = try air_constraints.buildDrifts(allocator, &exec_sums, exec_len);
            defer allocator.free(exec_drifts);
            exec_q_lde = try air_constraints.computeChipQuotientChunksLdeChecked(allocator, exec_len, FRI_BLOWUP, shift, ch, .{ .exec = .{
                .main_ldes = &exec_main_cs,
                .aux_ldes = &exec_aux_cs,
                .pub_in = pub_in,
                .drifts = exec_drifts,
            } }, enforce_soundness_precheck);
        }
        defer if (exec_q_live) freeSliceGroup(Fp2, allocator, &exec_q_lde);
        {
            const rom_drifts = try air_constraints.buildDrifts(allocator, &rom_sums, rom_len);
            defer allocator.free(rom_drifts);
            rom_q_lde = try air_constraints.computeChipQuotientChunksLdeChecked(allocator, rom_len, FRI_BLOWUP, shift, ch, .{ .rom = .{
                .rom_ldes = &rom_const_cs,
                .mult_ldes = &rom_mult_cs,
                .aux_ldes = &rom_aux_cs,
                .drift = rom_drifts[0],
            } }, enforce_soundness_precheck);
        }
        defer if (rom_q_live) freeSliceGroup(Fp2, allocator, &rom_q_lde);
        {
            const init_drifts = try air_constraints.buildDrifts(allocator, &init_sums, init_len);
            defer allocator.free(init_drifts);
            init_q_lde = try air_constraints.computeChipQuotientChunksLdeChecked(allocator, init_len, FRI_BLOWUP, shift, ch, .{ .init_mem = .{
                .init_ldes = &init_const_cs,
                .aux_ldes = &init_aux_cs,
                .drift = init_drifts[0],
            } }, enforce_soundness_precheck);
        }
        defer if (init_q_live) freeSliceGroup(Fp2, allocator, &init_q_lde);
        {
            const lkp_drifts = try air_constraints.buildDrifts(allocator, &lookup_sums, lkp_len);
            defer allocator.free(lkp_drifts);
            lkp_q_lde = try air_constraints.computeChipQuotientChunksLdeChecked(allocator, lkp_len, FRI_BLOWUP, shift, ch, .{ .lookup = .{
                .cnst_ldes = &lkp_const_cs,
                .mult_ldes = &lkp_mult_cs,
                .aux_ldes = &lkp_aux_cs,
                .drifts = lkp_drifts,
            } }, enforce_soundness_precheck);
        }
        defer if (lkp_q_live) freeSliceGroup(Fp2, allocator, &lkp_q_lde);

        var exec_q_cs = toConstSlicesFp2(4, &exec_q_lde);
        var rom_q_cs = toConstSlicesFp2(4, &rom_q_lde);
        var init_q_cs = toConstSlicesFp2(4, &init_q_lde);
        var lkp_q_cs = toConstSlicesFp2(4, &lkp_q_lde);
        const p3_mats = [_]multi_matrix_tree.MatrixInput{
            .{ .eval_len = eval_exec, .fp2_cols = &exec_q_cs },
            .{ .eval_len = eval_rom, .fp2_cols = &rom_q_cs },
            .{ .eval_len = eval_init, .fp2_cols = &init_q_cs },
            .{ .eval_len = eval_lkp, .fp2_cols = &lkp_q_cs },
        };
        var p3_tree_live = true;
        var p3_tree = try multi_matrix_tree.MultiMatrixTree.build(allocator, &p3_mats);
        defer if (p3_tree_live) p3_tree.deinit(allocator);
        const p3_root = p3_tree.root();

        transcript.appendHash(p3_root);
        const max_dom = @max(exec_len, @max(rom_len, @max(init_len, lkp_len)));
        const z = deep_ali.sampleOodPoint(&transcript, max_dom);

        // Phase 4: OOD evaluations across all 4 chips.
        var ood: stark_types.OodEvalSet = undefined;
        const zw_exec = z.mulFp(goldilocks.getRootOfUnity(@intCast(@ctz(exec_len))));
        const zw_rom = z.mulFp(goldilocks.getRootOfUnity(@intCast(@ctz(rom_len))));
        const zw_init = z.mulFp(goldilocks.getRootOfUnity(@intCast(@ctz(init_len))));
        const zw_lkp = z.mulFp(goldilocks.getRootOfUnity(@intCast(@ctz(lkp_len))));

        var trace_exec_cs: [trace_schema.NUM_EXEC_MAIN_COLS][]const Fp = undefined;
        for (0..trace_schema.NUM_EXEC_MAIN_COLS) |i| trace_exec_cs[i] = trace.exec_cols[i];
        try evalFpColsOod(allocator, &trace_exec_cs, exec_len, z, zw_exec, &ood.exec_main_curr, &ood.exec_main_next);
        try evalFp2ColsOod(allocator, &aux.exec_aux, exec_len, z, zw_exec, &ood.exec_aux_curr, &ood.exec_aux_next);
        ood.exec_q_curr = try evalQuotientChunksOod(allocator, &exec_q_lde, exec_len, z, shift);

        var rom_base_cs: [wasm_program_vk.NUM_ROM_COLS][]const Fp = undefined;
        for (0..wasm_program_vk.NUM_ROM_COLS) |i| rom_base_cs[i] = prog.rom_cols[i];
        try evalFpColsOod(allocator, &rom_base_cs, rom_len, z, zw_rom, &ood.rom_const_curr, null);
        try evalFpColsOod(allocator, &.{trace.rom_mult}, rom_len, z, zw_rom, &ood.rom_mult_curr, null);
        try evalFp2ColsOod(allocator, &aux.rom_aux, rom_len, z, zw_rom, &ood.rom_aux_curr, &ood.rom_aux_next);
        ood.rom_q_curr = try evalQuotientChunksOod(allocator, &rom_q_lde, rom_len, z, shift);

        var init_base_cs: [wasm_program_vk.NUM_INIT_MEM_COLS][]const Fp = undefined;
        for (0..wasm_program_vk.NUM_INIT_MEM_COLS) |i| init_base_cs[i] = prog.init_mem_cols[i];
        try evalFpColsOod(allocator, &init_base_cs, init_len, z, zw_init, &ood.init_const_curr, null);
        try evalFp2ColsOod(allocator, &aux.init_aux, init_len, z, zw_init, &ood.init_aux_curr, &ood.init_aux_next);
        ood.init_q_curr = try evalQuotientChunksOod(allocator, &init_q_lde, init_len, z, shift);

        var lkp_base_cs: [trace_schema.NUM_LOOKUP_CONST_COLS][]const Fp = undefined;
        for (0..trace_schema.NUM_LOOKUP_CONST_COLS) |i| lkp_base_cs[i] = lookup_data.cols[i];
        var lkp_m_base_cs: [trace_schema.NUM_LOOKUP_MULT_COLS][]const Fp = undefined;
        for (0..trace_schema.NUM_LOOKUP_MULT_COLS) |i| lkp_m_base_cs[i] = trace.lookup_mult[i];
        try evalFpColsOod(allocator, &lkp_base_cs, lkp_len, z, zw_lkp, &ood.lookup_const_curr, null);
        try evalFpColsOod(allocator, &lkp_m_base_cs, lkp_len, z, zw_lkp, &ood.lookup_mult_curr, null);
        try evalFp2ColsOod(allocator, &aux.lookup_aux, lkp_len, z, zw_lkp, &ood.lookup_aux_curr, &ood.lookup_aux_next);
        ood.lookup_q_curr = try evalQuotientChunksOod(allocator, &lkp_q_lde, lkp_len, z, shift);

        // Free Phase-2 base aux columns immediately after OOD evaluation.
        aux.deinit();
        aux_live = false;

        deep_ali.absorbOodEvalSet(&transcript, &ood);
        const deep_alpha = transcript.challengeFp2();

        // Phase 5: DEEP evaluation tables and multi-table FRI.
        var deep_live = true;
        const deep_exec = try deep_ali.computeDeepTableFromCols(allocator, eval_exec, z, deep_alpha, &exec_main_cs, &ood.exec_main_curr, &(.{} ++ exec_aux_cs ++ exec_q_cs), &(.{} ++ ood.exec_aux_curr ++ ood.exec_q_curr), &exec_main_cs, &ood.exec_main_next, &exec_aux_cs, &ood.exec_aux_next);
        defer if (deep_live) allocator.free(deep_exec);

        const deep_rom = try deep_ali.computeDeepTableFromCols(allocator, eval_rom, z, deep_alpha, &(.{} ++ rom_const_cs ++ rom_mult_cs), &(.{} ++ ood.rom_const_curr ++ ood.rom_mult_curr), &(.{} ++ rom_aux_cs ++ rom_q_cs), &(.{} ++ ood.rom_aux_curr ++ ood.rom_q_curr), &.{}, &.{}, &rom_aux_cs, &ood.rom_aux_next);
        defer if (deep_live) allocator.free(deep_rom);

        const deep_init = try deep_ali.computeDeepTableFromCols(allocator, eval_init, z, deep_alpha, &init_const_cs, &ood.init_const_curr, &(.{} ++ init_aux_cs ++ init_q_cs), &(.{} ++ ood.init_aux_curr ++ ood.init_q_curr), &.{}, &.{}, &init_aux_cs, &ood.init_aux_next);
        defer if (deep_live) allocator.free(deep_init);

        const deep_lkp = try deep_ali.computeDeepTableFromCols(allocator, eval_lkp, z, deep_alpha, &(.{} ++ lkp_const_cs ++ lkp_mult_cs), &(.{} ++ ood.lookup_const_curr ++ ood.lookup_mult_curr), &(.{} ++ lkp_aux_cs ++ lkp_q_cs), &(.{} ++ ood.lookup_aux_curr ++ ood.lookup_q_curr), &.{}, &.{}, &lkp_aux_cs, &ood.lookup_aux_next);
        defer if (deep_live) allocator.free(deep_lkp);

        var pairs: [4][]usize = undefined;
        var pairs_done: usize = 0;
        defer for (pairs[0..pairs_done]) |s| allocator.free(s);
        var u_pts: [4]?[]usize = .{ null, null, null, null };
        defer for (u_pts) |p| if (p) |s| allocator.free(s);

        const fri_inputs = [_]fri.FriTableInput{
            .{ .eval_len = eval_exec, .evals = deep_exec },
            .{ .eval_len = eval_rom, .evals = deep_rom },
            .{ .eval_len = eval_init, .evals = deep_init },
            .{ .eval_len = eval_lkp, .evals = deep_lkp },
        };
        var verify_tr = transcript;
        var fri_proof = try FriProtocol.prove(allocator, fri_cfg, &fri_inputs, &transcript);
        errdefer fri_proof.deinit(allocator);

        const deep_slices = [_][]const Fp2{ deep_exec, deep_rom, deep_init, deep_lkp };
        const t_lens = [_]usize{ eval_exec, eval_rom, eval_init, eval_lkp };
        const rec = RecorderOracle{ .allocator = allocator, .tables = &deep_slices, .pts = &u_pts };
        try FriProtocol.verifyWithOracle(allocator, fri_cfg, &t_lens, rec, &fri_proof, &verify_tr);

        allocator.free(deep_exec);
        allocator.free(deep_rom);
        allocator.free(deep_init);
        allocator.free(deep_lkp);
        deep_live = false;

        for (0..4) |ti| {
            pairs[ti] = try deep_ali.extractUniquePairs(allocator, u_pts[ti].?, t_lens[ti] >> 1);
            pairs_done += 1;
        }

        // Open Phase 1..3 MMCS batches and Const table batches, freeing each LDE & tree right after use.
        var p1_em = try stark_types.PairedSliceData.extract(allocator, &exec_main_cs, &.{}, pairs[0], eval_exec >> 1);
        errdefer p1_em.deinit(allocator);
        freeSliceGroup(Fp, allocator, &exec_main_lde);
        exec_main_live = false;

        var p1_rm = try stark_types.PairedSliceData.extract(allocator, &rom_mult_cs, &.{}, pairs[1], eval_rom >> 1);
        errdefer p1_rm.deinit(allocator);
        freeSliceGroup(Fp, allocator, &rom_mult_lde);
        rom_mult_live = false;

        var p1_lm = try stark_types.PairedSliceData.extract(allocator, &lkp_mult_cs, &.{}, pairs[3], eval_lkp >> 1);
        errdefer p1_lm.deinit(allocator);
        freeSliceGroup(Fp, allocator, &lkp_mult_lde);
        lkp_mult_live = false;

        var p1_merkle = try p1_tree.openBatch(allocator, &.{ pairs[0], pairs[1], pairs[3] });
        errdefer p1_merkle.deinit(allocator);
        p1_tree.deinit(allocator);
        p1_tree_live = false;

        var p2_ea = try stark_types.PairedSliceData.extract(allocator, &.{}, &exec_aux_cs, pairs[0], eval_exec >> 1);
        errdefer p2_ea.deinit(allocator);
        freeSliceGroup(Fp2, allocator, &exec_aux_lde);
        exec_aux_live = false;

        var p2_ra = try stark_types.PairedSliceData.extract(allocator, &.{}, &rom_aux_cs, pairs[1], eval_rom >> 1);
        errdefer p2_ra.deinit(allocator);
        freeSliceGroup(Fp2, allocator, &rom_aux_lde);
        rom_aux_live = false;

        var p2_ia = try stark_types.PairedSliceData.extract(allocator, &.{}, &init_aux_cs, pairs[2], eval_init >> 1);
        errdefer p2_ia.deinit(allocator);
        freeSliceGroup(Fp2, allocator, &init_aux_lde);
        init_aux_live = false;

        var p2_la = try stark_types.PairedSliceData.extract(allocator, &.{}, &lkp_aux_cs, pairs[3], eval_lkp >> 1);
        errdefer p2_la.deinit(allocator);
        freeSliceGroup(Fp2, allocator, &lkp_aux_lde);
        lkp_aux_live = false;

        var p2_merkle = try p2_tree.openBatch(allocator, &.{ pairs[0], pairs[1], pairs[2], pairs[3] });
        errdefer p2_merkle.deinit(allocator);
        p2_tree.deinit(allocator);
        p2_tree_live = false;

        var p3_eq = try stark_types.PairedSliceData.extract(allocator, &.{}, &exec_q_cs, pairs[0], eval_exec >> 1);
        errdefer p3_eq.deinit(allocator);
        freeSliceGroup(Fp2, allocator, &exec_q_lde);
        exec_q_live = false;

        var p3_rq = try stark_types.PairedSliceData.extract(allocator, &.{}, &rom_q_cs, pairs[1], eval_rom >> 1);
        errdefer p3_rq.deinit(allocator);
        freeSliceGroup(Fp2, allocator, &rom_q_lde);
        rom_q_live = false;

        var p3_iq = try stark_types.PairedSliceData.extract(allocator, &.{}, &init_q_cs, pairs[2], eval_init >> 1);
        errdefer p3_iq.deinit(allocator);
        freeSliceGroup(Fp2, allocator, &init_q_lde);
        init_q_live = false;

        var p3_lq = try stark_types.PairedSliceData.extract(allocator, &.{}, &lkp_q_cs, pairs[3], eval_lkp >> 1);
        errdefer p3_lq.deinit(allocator);
        freeSliceGroup(Fp2, allocator, &lkp_q_lde);
        lkp_q_live = false;

        var p3_merkle = try p3_tree.openBatch(allocator, &.{ pairs[0], pairs[1], pairs[2], pairs[3] });
        errdefer p3_merkle.deinit(allocator);
        p3_tree.deinit(allocator);
        p3_tree_live = false;

        var rc_open = try stark_types.ConstOpening.open(allocator, &rom_const_tree, &rom_const_cs, pairs[1], eval_rom >> 1);
        errdefer rc_open.deinit(allocator);
        rom_const_tree.deinit(allocator);
        rom_const_tree_live = false;
        freeSliceGroup(Fp, allocator, &rom_const_lde);
        rom_const_live = false;

        var ic_open = try stark_types.ConstOpening.open(allocator, &init_const_tree, &init_const_cs, pairs[2], eval_init >> 1);
        errdefer ic_open.deinit(allocator);
        init_const_tree.deinit(allocator);
        init_const_tree_live = false;
        freeSliceGroup(Fp, allocator, &init_const_lde);
        init_const_live = false;

        var lc_open = try stark_types.ConstOpening.open(allocator, &lkp_const_tree, &lkp_const_cs, pairs[3], eval_lkp >> 1);
        errdefer lc_open.deinit(allocator);
        lkp_const_tree.deinit(allocator);
        lkp_const_tree_live = false;
        freeSliceGroup(Fp, allocator, &lkp_const_lde);
        lkp_const_live = false;

        const out_proof = StarkProof{
            .vk_digest = prog.vk.vk_digest,
            .lookup_root = lookup_data.root,
            .exec_domain_len = exec_len,
            .rom_domain_len = rom_len,
            .init_mem_domain_len = init_len,
            .lookup_domain_len = lkp_len,
            .public_output = output_i64,
            .fri_config = fri_cfg,
            .phase1_root = p1_root,
            .phase2_root = p2_root,
            .phase3_root = p3_root,
            .exec_sums = exec_sums,
            .rom_sums = rom_sums,
            .init_sums = init_sums,
            .lookup_sums = lookup_sums,
            .ood = ood,
            .fri_proof = fri_proof,
            .phase1_open = .{ .exec_main = p1_em, .rom_mult = p1_rm, .lookup_mult = p1_lm, .merkle = p1_merkle },
            .phase2_open = .{ .exec_aux = p2_ea, .rom_aux = p2_ra, .init_aux = p2_ia, .lookup_aux = p2_la, .merkle = p2_merkle },
            .phase3_open = .{ .exec_q = p3_eq, .rom_q = p3_rq, .init_q = p3_iq, .lookup_q = p3_lq, .merkle = p3_merkle },
            .rom_const_open = rc_open,
            .init_const_open = ic_open,
            .lookup_const_open = lc_open,
        };

        if (enforce_soundness_precheck) {
            // Confirm OOD AIR holds before releasing non-forged proof.
            try deep_ali.verifyOodAir(allocator, &prog.vk, exp, output_u64, &out_proof, z, ch);
        }
        return out_proof;
    }
};

pub const zkwasm_verifier = @import("zkwasm_verifier.zig");
pub const ZkWasmVerifier = zkwasm_verifier.ZkWasmVerifier;
pub const AsyncProverJob = zkwasm_verifier.AsyncProverJob;

test {
    _ = zkwasm_verifier;
}
