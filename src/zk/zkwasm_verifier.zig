const std = @import("std");
const builtin = @import("builtin");

const goldilocks = @import("goldilocks.zig");
const trace_schema = @import("trace_schema.zig");
const wasm_program_vk = @import("wasm_program_vk.zig");
const air_constraints = @import("air_constraints.zig");
const logup = @import("logup.zig");
const fri = @import("fri.zig");
const stark_types = @import("stark_types.zig");
const deep_ali = @import("deep_ali.zig");
const prover = @import("zkwasm_prover.zig");

const Fp2 = goldilocks.Fp2;
const ProgramVk = wasm_program_vk.ProgramVk;
const PreparedProgram = wasm_program_vk.PreparedProgram;
const LookupTableData = trace_schema.LookupTableData;
const StarkProof = stark_types.StarkProof;
const FriProtocol = fri.FriProtocol;
const FRI_BLOWUP: usize = stark_types.FRI_BLOWUP;

const has_threads = builtin.os.tag != .freestanding and builtin.os.tag != .uefi and !builtin.cpu.arch.isWasm();

pub const ZkWasmVerifier = struct {
    pub fn verify(
        allocator: std.mem.Allocator,
        proof: *const StarkProof,
        vk: *const ProgramVk,
        lookup_data: *const LookupTableData,
        export_name: []const u8,
        args: []const i64,
        expected_output: i64,
    ) !bool {
        return verifyPolicy(allocator, proof, vk, lookup_data, export_name, args, expected_output, null);
    }

    pub fn verifyWithConfig(
        allocator: std.mem.Allocator,
        proof: *const StarkProof,
        vk: *const ProgramVk,
        lookup_data: *const LookupTableData,
        export_name: []const u8,
        args: []const i64,
        expected_output: i64,
        required_cfg: fri.FriConfig,
    ) !bool {
        return verifyPolicy(allocator, proof, vk, lookup_data, export_name, args, expected_output, required_cfg);
    }

    fn verifyPolicy(
        allocator: std.mem.Allocator,
        proof: *const StarkProof,
        vk: *const ProgramVk,
        lookup_data: *const LookupTableData,
        export_name: []const u8,
        args: []const i64,
        expected_output: i64,
        required_cfg: ?fri.FriConfig,
    ) !bool {
        if (!stark_types.isValidFriConfig(proof.fri_config)) return error.InvalidStarkProof;
        if (required_cfg) |req| {
            if (!stark_types.isValidFriConfig(req) or !stark_types.sameFriConfig(proof.fri_config, req)) {
                return error.InvalidStarkProof;
            }
        }
        const expected_vk_digest = wasm_program_vk.computeVkDigest(vk);
        if (!std.mem.eql(u8, &expected_vk_digest, &vk.vk_digest)) return error.InvalidStarkProof;
        if (!std.mem.eql(u8, &proof.vk_digest, &vk.vk_digest)) return error.InvalidStarkProof;
        if (!std.mem.eql(u8, &proof.lookup_root, &lookup_data.root)) return error.InvalidStarkProof;
        if (proof.public_output != expected_output) return error.InvalidStarkProof;

        const n = proof.exec_domain_len;
        const max_dom_lim = @as(usize, 1) << @min(28, @bitSizeOf(usize) - 5);
        if (n < 8 or n > max_dom_lim or !std.math.isPowerOfTwo(n)) return error.InvalidStarkProof;
        if (vk.rom_domain_len < 8 or vk.rom_domain_len > max_dom_lim or !std.math.isPowerOfTwo(vk.rom_domain_len)) return error.InvalidStarkProof;
        if (vk.init_mem_domain_len < 8 or vk.init_mem_domain_len > max_dom_lim or !std.math.isPowerOfTwo(vk.init_mem_domain_len)) return error.InvalidStarkProof;
        if (trace_schema.LOOKUP_DOMAIN_LEN < 8 or trace_schema.LOOKUP_DOMAIN_LEN > max_dom_lim or !std.math.isPowerOfTwo(trace_schema.LOOKUP_DOMAIN_LEN)) return error.InvalidStarkProof;
        if (vk.init_pages > vk.max_pages or vk.max_pages > @import("wasm_decoder.zig").MAX_PAGE_COUNT) return error.InvalidStarkProof;
        if (proof.rom_domain_len != vk.rom_domain_len or
            proof.init_mem_domain_len != vk.init_mem_domain_len or
            proof.lookup_domain_len != trace_schema.LOOKUP_DOMAIN_LEN) return error.InvalidStarkProof;

        const exp = vk.findExport(export_name) orelse return error.InvalidStarkProof;
        if (exp.result_arity > 1 or exp.entry_pc == 0) return error.InvalidStarkProof;
        const exp_locals = std.math.add(u32, exp.num_params, exp.num_declared_locals) catch return error.InvalidStarkProof;
        if (exp.num_params > wasm_program_vk.MAX_PARAMS_PER_FUNC or exp_locals > wasm_program_vk.MAX_LOCALS_PER_FUNC) return error.InvalidStarkProof;
        const canon_args = stark_types.canonicalizeArgs(allocator, exp, args) catch |e|
            return if (e == error.OutOfMemory) error.OutOfMemory else error.InvalidStarkProof;
        defer allocator.free(canon_args);
        const output_u64 = stark_types.canonicalizeOutput(expected_output, exp) catch return error.InvalidStarkProof;

        var transcript = deep_ali.initPublicTranscriptWithConfig(vk, exp, lookup_data.root, n, canon_args, expected_output, output_u64, proof.fri_config);
        transcript.appendHash(proof.phase1_root);
        const alpha = transcript.challengeFp2();
        const gamma = transcript.challengeFp2();

        const chip_sum = logup.sumPartialTotals(&proof.exec_sums, &proof.rom_sums, &proof.init_sums, &proof.lookup_sums);
        const pub_sum = logup.computePublicArgsLogupSum(exp, canon_args, alpha, gamma) catch return error.InvalidStarkProof;
        if (!chip_sum.add(pub_sum).eql(Fp2.ZERO)) return error.InvalidStarkProof;

        deep_ali.absorbPhase2(&transcript, proof.phase2_root, &proof.exec_sums, &proof.rom_sums, &proof.init_sums, &proof.lookup_sums);
        const air_beta = transcript.challengeFp2();
        const rho_trans = transcript.challengeFp2();
        const rho_b0 = transcript.challengeFp2();
        const rho_blast = transcript.challengeFp2();

        transcript.appendHash(proof.phase3_root);
        const max_dom = @max(n, @max(proof.rom_domain_len, @max(proof.init_mem_domain_len, proof.lookup_domain_len)));
        const z = deep_ali.sampleOodPoint(&transcript, max_dom);

        const ch = air_constraints.ChallengeSet{
            .alpha = alpha,
            .gamma = gamma,
            .air_beta = air_beta,
            .rho_trans = rho_trans,
            .rho_b0 = rho_b0,
            .rho_blast = rho_blast,
        };
        try deep_ali.verifyOodAir(allocator, vk, exp, output_u64, proof, z, ch);

        deep_ali.absorbOodEvalSet(&transcript, &proof.ood);
        const deep_alpha = transcript.challengeFp2();

        const eval_lens = [_]usize{
            n * FRI_BLOWUP,
            proof.rom_domain_len * FRI_BLOWUP,
            proof.init_mem_domain_len * FRI_BLOWUP,
            proof.lookup_domain_len * FRI_BLOWUP,
        };
        var oracle = deep_ali.DeepVerifierOracle{
            .allocator = allocator,
            .proof = proof,
            .vk = vk,
            .eval_lens = eval_lens,
            .z = z,
            .deep_alpha = deep_alpha,
        };
        defer oracle.deinit();

        FriProtocol.verifyWithOracle(allocator, proof.fri_config, &eval_lens, &oracle, &proof.fri_proof, &transcript) catch |e|
            return if (e == error.OutOfMemory) error.OutOfMemory else error.InvalidStarkProof;
        try oracle.verifyMmcs(allocator);
        return true;
    }

    pub fn verifyFromWasmBytes(
        allocator: std.mem.Allocator,
        proof: *const StarkProof,
        wasm_bytes: []const u8,
        export_name: []const u8,
        args: []const i64,
        expected_output: i64,
    ) !bool {
        var prog = try PreparedProgram.compile(allocator, wasm_bytes);
        defer prog.deinit();
        var lookup_data = try LookupTableData.build(allocator);
        defer lookup_data.deinit(allocator);
        return verify(allocator, proof, &prog.vk, &lookup_data, export_name, args, expected_output);
    }

    pub fn verifyFromWasmBytesWithConfig(
        allocator: std.mem.Allocator,
        proof: *const StarkProof,
        wasm_bytes: []const u8,
        export_name: []const u8,
        args: []const i64,
        expected_output: i64,
        required_cfg: fri.FriConfig,
    ) !bool {
        var prog = try PreparedProgram.compile(allocator, wasm_bytes);
        defer prog.deinit();
        var lookup_data = try LookupTableData.build(allocator);
        defer lookup_data.deinit(allocator);
        return verifyWithConfig(allocator, proof, &prog.vk, &lookup_data, export_name, args, expected_output, required_cfg);
    }
};

pub const AsyncProverJob = struct {
    allocator: std.mem.Allocator,
    wasm_bytes: []u8,
    export_name: []u8,
    args: []i64,
    thread: if (has_threads) ?std.Thread else void = if (has_threads) null else {},
    join_state: std.atomic.Value(u32) = std.atomic.Value(u32).init(if (has_threads) 0 else 2),
    state: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    result_proof: ?StarkProof = null,
    result_err: ?anyerror = null,

    pub fn spawn(allocator: std.mem.Allocator, wasm_bytes: []const u8, export_name: []const u8, args: []const i64) !*AsyncProverJob {
        const job = try allocator.create(AsyncProverJob);
        errdefer allocator.destroy(job);
        const wasm_copy = try allocator.dupe(u8, wasm_bytes);
        errdefer allocator.free(wasm_copy);
        const export_copy = try allocator.dupe(u8, export_name);
        errdefer allocator.free(export_copy);
        const args_copy = try allocator.dupe(i64, args);
        errdefer allocator.free(args_copy);

        job.* = .{ .allocator = allocator, .wasm_bytes = wasm_copy, .export_name = export_copy, .args = args_copy };
        if (has_threads) {
            job.thread = try std.Thread.spawn(.{}, workerRun, .{job});
        } else {
            workerRun(job);
        }
        return job;
    }

    fn workerRun(self: *AsyncProverJob) void {
        if (prover.ZkWasmProver.proveModuleExecution(self.allocator, self.wasm_bytes, self.export_name, self.args)) |proof| {
            self.result_proof = proof;
        } else |err| self.result_err = err;
        self.state.store(1, .release);
    }

    fn futexWait(ptr: *const std.atomic.Value(u32), expected: u32) void {
        const os_tag = builtin.os.tag;
        if (comptime os_tag == .linux) {
            _ = std.os.linux.syscall6(std.os.linux.SYS.futex, @intFromPtr(&ptr.raw), 0, expected, 0, 0, 0);
        } else if (comptime os_tag == .windows) {
            var exp = expected;
            _ = std.os.windows.ntdll.RtlWaitOnAddress(&ptr.raw, &exp, @sizeOf(u32), null);
        } else {
            std.atomic.spinLoopHint();
            if (comptime os_tag != .freestanding and os_tag != .uefi) {
                std.Thread.yield() catch {};
            }
        }
    }

    fn futexWakeAll(ptr: *const std.atomic.Value(u32)) void {
        const os_tag = builtin.os.tag;
        if (comptime os_tag == .linux) {
            _ = std.os.linux.syscall6(std.os.linux.SYS.futex, @intFromPtr(&ptr.raw), 1, std.math.maxInt(i32), 0, 0, 0);
        } else if (comptime os_tag == .windows) {
            std.os.windows.ntdll.RtlWakeAddressAll(&ptr.raw);
        }
    }

    fn joinWorker(self: *AsyncProverJob) void {
        if (!has_threads) return;
        if (self.join_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
            if (self.thread) |t| {
                t.join();
                self.thread = null;
            }
            self.join_state.store(2, .release);
            futexWakeAll(&self.join_state);
            return;
        }
        while (self.join_state.load(.acquire) != 2) {
            futexWait(&self.join_state, 1);
        }
    }

    pub fn isCompleted(self: *const AsyncProverJob) bool {
        return self.state.load(.acquire) >= 1;
    }

    pub fn waitAndTakeProof(self: *AsyncProverJob) !StarkProof {
        self.joinWorker();
        if (self.state.cmpxchgStrong(1, 2, .acq_rel, .acquire) != null) return error.ProofAlreadyTaken;
        if (self.result_err) |err| return err;
        if (self.result_proof) |proof| {
            self.result_proof = null;
            return proof;
        }
        return error.ProofAlreadyTaken;
    }

    pub fn deinit(self: *AsyncProverJob) void {
        self.destroy();
    }

    pub fn destroy(self: *AsyncProverJob) void {
        self.joinWorker();
        _ = self.state.swap(2, .acq_rel);
        if (self.result_proof) |*p| {
            p.deinit(self.allocator);
            self.result_proof = null;
        }
        const alloc = self.allocator;
        alloc.free(self.args);
        alloc.free(self.export_name);
        alloc.free(self.wasm_bytes);
        alloc.destroy(self);
    }
};

const test_fib_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
    0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00,
    0x01, 0x07, 0x07, 0x01, 0x03, 'f',  'i',  'b',
    0x00, 0x00, 0x0A, 0x33, 0x01, 0x31, 0x01, 0x03,
    0x7F, 0x41, 0x00, 0x21, 0x01, 0x41, 0x01, 0x21,
    0x02, 0x02, 0x40, 0x03, 0x40, 0x20, 0x00, 0x45,
    0x0D, 0x01, 0x20, 0x01, 0x20, 0x02, 0x6A, 0x21,
    0x03, 0x20, 0x02, 0x21, 0x01, 0x20, 0x03, 0x21,
    0x02, 0x20, 0x00, 0x41, 0x01, 0x6B, 0x21, 0x00,
    0x0C, 0x00, 0x0B, 0x0B, 0x20, 0x01, 0x0B,
};

test "ZkWasmProver and ZkWasmVerifier end-to-end succinct STARK and soundness" {
    const allocator = std.testing.allocator;
    var prog = try PreparedProgram.compile(allocator, &test_fib_wasm);
    defer prog.deinit();
    var lkp = try LookupTableData.build(allocator);
    defer lkp.deinit(allocator);

    var proof = try prover.ZkWasmProver.provePrepared(allocator, &prog, &lkp, "fib", &[_]i64{8});
    defer proof.deinit(allocator);

    try std.testing.expectEqual(@as(i64, 21), proof.public_output);
    try std.testing.expect(proof.serializedSize() < 250 * 1024);
    try std.testing.expect(try ZkWasmVerifier.verify(allocator, &proof, &prog.vk, &lkp, "fib", &[_]i64{8}, 21));

    // Wrong output, wrong args, wrong export, tampered OOD, tampered FRI remainder.
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(allocator, &proof, &prog.vk, &lkp, "fib", &[_]i64{8}, 22));
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(allocator, &proof, &prog.vk, &lkp, "fib", &[_]i64{9}, 21));
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(allocator, &proof, &prog.vk, &lkp, "other", &[_]i64{8}, 21));

    var bad_ood = proof;
    bad_ood.ood.exec_main_curr[0].c0.val +%= 1;
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(allocator, &bad_ood, &prog.vk, &lkp, "fib", &[_]i64{8}, 21));

    var bad_fri = proof;
    bad_fri.fri_proof.remainder_coeffs[0].c0.val +%= 1;
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(allocator, &bad_fri, &prog.vk, &lkp, "fib", &[_]i64{8}, 21));

    // Tampered VK fields with unchanged vk_digest must be rejected.
    var bad_vk = try prog.vk.clone(allocator);
    defer bad_vk.deinit(allocator);
    bad_vk.rom_root[0] ^= 1;
    try std.testing.expectError(error.InvalidStarkProof, ZkWasmVerifier.verify(allocator, &proof, &bad_vk, &lkp, "fib", &[_]i64{8}, 21));
}
