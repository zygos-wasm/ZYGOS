const std = @import("std");
const gl = @import("goldilocks.zig");
const schema = @import("trace_schema.zig");
const pvk = @import("wasm_program_vk.zig");
const cpu = @import("air_cpu.zig");
const ac = @import("air_constraints.zig");
const mmcs = @import("multi_matrix_tree.zig");
const st = @import("stark_types.zig");
const fri = @import("fri.zig");

pub const Fp = gl.Fp;
pub const Fp2 = gl.Fp2;
pub const Hash = gl.Hash;
pub const Transcript = gl.Transcript;

pub const StarkProof = st.StarkProof;
pub const OodEvalSet = st.OodEvalSet;
pub const PairedSliceData = st.PairedSliceData;
pub const ConstOpening = st.ConstOpening;
pub const Phase1Openings = st.Phase1Openings;
pub const Phase2Openings = st.Phase2Openings;
pub const Phase3Openings = st.Phase3Openings;

fn appendU64(tr: *Transcript, v: u64) void {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, v, .little);
    tr.appendBytes(&b);
}

pub fn absorbFriConfig(tr: *Transcript, cfg: fri.FriConfig) void {
    appendU64(tr, cfg.blowup_factor);
    appendU64(tr, cfg.num_queries);
    appendU64(tr, cfg.max_remainder_len);
    appendU64(tr, cfg.grind_bits);
    appendU64(tr, gl.Fp.init(cfg.domain_offset.val).val);
}

pub fn initPublicTranscript(
    vk: *const pvk.ProgramVk,
    exp: pvk.ExportInfo,
    lookup_root: Hash,
    exec_domain_len: usize,
    canon_args: []const u64,
    output_i64: i64,
    output_u64: u64,
) Transcript {
    return initPublicTranscriptWithConfig(vk, exp, lookup_root, exec_domain_len, canon_args, output_i64, output_u64, st.friConfig());
}

pub fn initPublicTranscriptWithConfig(
    vk: *const pvk.ProgramVk,
    exp: pvk.ExportInfo,
    lookup_root: Hash,
    exec_domain_len: usize,
    canon_args: []const u64,
    output_i64: i64,
    output_u64: u64,
    fri_cfg: fri.FriConfig,
) Transcript {
    var tr = Transcript.init(st.TRANSCRIPT_DOMAIN_LABEL);
    tr.appendHash(vk.vk_digest);
    tr.appendHash(lookup_root);
    absorbFriConfig(&tr, fri_cfg);
    tr.appendBytes(exp.name);
    appendU64(&tr, exp.func_idx);
    appendU64(&tr, exp.entry_pc);
    appendU64(&tr, vk.init_pages);
    appendU64(&tr, vk.max_pages);
    appendU64(&tr, exp.num_params);
    appendU64(&tr, exp.num_declared_locals);
    appendU64(&tr, exp.result_arity);
    appendU64(&tr, @intFromBool(exp.result_is_64));
    appendU64(&tr, canon_args.len);
    for (canon_args) |a| appendU64(&tr, a);
    appendU64(&tr, @bitCast(output_i64));
    appendU64(&tr, output_u64);
    appendU64(&tr, exec_domain_len);
    appendU64(&tr, vk.rom_domain_len);
    appendU64(&tr, vk.init_mem_domain_len);
    appendU64(&tr, schema.LOOKUP_DOMAIN_LEN);
    return tr;
}

pub fn absorbPhase2(
    tr: *Transcript,
    phase2_root: Hash,
    exec_sums: []const Fp2,
    rom_sums: []const Fp2,
    init_sums: []const Fp2,
    lookup_sums: []const Fp2,
) void {
    tr.appendHash(phase2_root);
    for (exec_sums) |s| tr.appendFp2(s);
    for (rom_sums) |s| tr.appendFp2(s);
    for (init_sums) |s| tr.appendFp2(s);
    for (lookup_sums) |s| tr.appendFp2(s);
}

pub fn absorbOodEvalSet(tr: *Transcript, ood: *const OodEvalSet) void {
    const groups = [_][]const Fp2{
        &ood.exec_main_curr,   &ood.exec_main_next,  &ood.exec_aux_curr,   &ood.exec_aux_next, &ood.exec_q_curr,
        &ood.rom_const_curr,   &ood.rom_mult_curr,   &ood.rom_aux_curr,    &ood.rom_aux_next,  &ood.rom_q_curr,
        &ood.init_const_curr,  &ood.init_aux_curr,   &ood.init_aux_next,   &ood.init_q_curr,   &ood.lookup_const_curr,
        &ood.lookup_mult_curr, &ood.lookup_aux_curr, &ood.lookup_aux_next, &ood.lookup_q_curr,
    };
    for (groups) |sl| {
        for (sl) |v| tr.appendFp2(v);
    }
}

pub fn sampleOodPoint(tr: *Transcript, max_domain_len: usize) Fp2 {
    const max_eval_len = max_domain_len * st.FRI_BLOWUP;
    const inv_shift = Fp2.fromFp(Fp.init(gl.GENERATOR).inv());
    while (true) {
        const z = tr.challengeFp2();
        if (z.eql(Fp2.ZERO)) continue;
        if (z.pow(@intCast(max_domain_len)).eql(Fp2.ONE)) continue;
        if (z.mul(inv_shift).pow(@intCast(max_eval_len)).eql(Fp2.ONE)) continue;
        return z;
    }
}

fn checkQuotientIdentity(folder: ac.RlcFolder, q_chunks: [4]Fp2, z: Fp2, domain_len: usize) !void {
    const expected = ac.evalQuotientFromFolder(folder, z, domain_len) catch return error.InvalidStarkProof;
    const z_n = z.pow(@intCast(domain_len));
    var got = q_chunks[3];
    var i: usize = 3;
    while (i > 0) {
        i -= 1;
        got = got.mul(z_n).add(q_chunks[i]);
    }
    if (!expected.eql(got)) return error.InvalidStarkProof;
}

pub fn makePublicBoundary(
    vk: *const pvk.ProgramVk,
    exp: pvk.ExportInfo,
    pub_out_u64: u64,
    exec_domain_len: usize,
) cpu.PublicBoundaryInputs {
    const limbs = pvk.u64ToLimbs(pub_out_u64);
    return .{
        .entry_pc = exp.entry_pc,
        .init_pages = vk.init_pages,
        .max_pages = vk.max_pages,
        .expected_output = .{ limbs[0], limbs[1], limbs[2], limbs[3] },
        .exec_domain_len = exec_domain_len,
        .rom_domain_len = vk.rom_domain_len,
        .init_domain_len = vk.init_mem_domain_len,
        .lookup_domain_len = schema.LOOKUP_DOMAIN_LEN,
    };
}

pub fn verifyOodAir(
    allocator: std.mem.Allocator,
    vk: *const pvk.ProgramVk,
    exp: pvk.ExportInfo,
    pub_out_u64: u64,
    proof: *const StarkProof,
    z: Fp2,
    ch: ac.ChallengeSet,
) !void {
    const exec_d = try ac.buildDrifts(allocator, &proof.exec_sums, proof.exec_domain_len);
    defer allocator.free(exec_d);
    const rom_d = try ac.buildDrifts(allocator, &proof.rom_sums, proof.rom_domain_len);
    defer allocator.free(rom_d);
    const init_d = try ac.buildDrifts(allocator, &proof.init_sums, proof.init_mem_domain_len);
    defer allocator.free(init_d);
    const lkp_d = try ac.buildDrifts(allocator, &proof.lookup_sums, proof.lookup_domain_len);
    defer allocator.free(lkp_d);

    const pub_in = makePublicBoundary(vk, exp, pub_out_u64, proof.exec_domain_len);
    var f_exec = ac.RlcFolder.init(ch);
    ac.evalExecChip(
        &f_exec,
        ac.OodView{ .vals = &proof.ood.exec_main_curr },
        ac.OodView{ .vals = &proof.ood.exec_main_next },
        ac.OodView{ .vals = &proof.ood.exec_aux_curr },
        ac.OodView{ .vals = &proof.ood.exec_aux_next },
        pub_in,
        ch,
        exec_d,
    );
    try checkQuotientIdentity(f_exec, proof.ood.exec_q_curr, z, proof.exec_domain_len);

    var f_rom = ac.RlcFolder.init(ch);
    ac.evalRomChip(
        &f_rom,
        ac.OodView{ .vals = &proof.ood.rom_const_curr },
        ac.OodView{ .vals = &proof.ood.rom_mult_curr },
        ac.OodView{ .vals = &proof.ood.rom_aux_curr },
        ac.OodView{ .vals = &proof.ood.rom_aux_next },
        ch,
        rom_d[0],
    );
    try checkQuotientIdentity(f_rom, proof.ood.rom_q_curr, z, proof.rom_domain_len);

    var f_init = ac.RlcFolder.init(ch);
    ac.evalInitChip(
        &f_init,
        ac.OodView{ .vals = &proof.ood.init_const_curr },
        ac.OodView{ .vals = &proof.ood.init_aux_curr },
        ac.OodView{ .vals = &proof.ood.init_aux_next },
        ch,
        init_d[0],
    );
    try checkQuotientIdentity(f_init, proof.ood.init_q_curr, z, proof.init_mem_domain_len);

    var f_lkp = ac.RlcFolder.init(ch);
    ac.evalLookupChip(
        &f_lkp,
        ac.OodView{ .vals = &proof.ood.lookup_const_curr },
        ac.OodView{ .vals = &proof.ood.lookup_mult_curr },
        ac.OodView{ .vals = &proof.ood.lookup_aux_curr },
        ac.OodView{ .vals = &proof.ood.lookup_aux_next },
        ch,
        lkp_d,
    );
    try checkQuotientIdentity(f_lkp, proof.ood.lookup_q_curr, z, proof.lookup_domain_len);
}

pub fn computeDeepTableFromCols(
    allocator: std.mem.Allocator,
    eval_len: usize,
    z: Fp2,
    deep_alpha: Fp2,
    fp_curr_cols: []const []const Fp,
    fp_curr_ood: []const Fp2,
    fp2_curr_cols: []const []const Fp2,
    fp2_curr_ood: []const Fp2,
    fp_next_cols: []const []const Fp,
    fp_next_ood: []const Fp2,
    fp2_next_cols: []const []const Fp2,
    fp2_next_ood: []const Fp2,
) ![]Fp2 {
    if (eval_len < st.FRI_BLOWUP or !std.math.isPowerOfTwo(eval_len) or @ctz(eval_len) > gl.TWO_ADICITY) {
        return error.InvalidDomainSize;
    }
    const out = try allocator.alloc(Fp2, eval_len);
    var free_out = true;
    errdefer if (free_out) allocator.free(out);
    const num_zw = try allocator.alloc(Fp2, eval_len);
    defer allocator.free(num_zw);

    const w_curr_fp = try allocator.alloc(Fp2, fp_curr_cols.len);
    defer allocator.free(w_curr_fp);
    const w_curr_fp2 = try allocator.alloc(Fp2, fp2_curr_cols.len);
    defer allocator.free(w_curr_fp2);
    const w_next_fp = try allocator.alloc(Fp2, fp_next_cols.len);
    defer allocator.free(w_next_fp);
    const w_next_fp2 = try allocator.alloc(Fp2, fp2_next_cols.len);
    defer allocator.free(w_next_fp2);

    var w = Fp2.ONE;
    var const_z = Fp2.ZERO;
    for (fp_curr_ood, 0..) |ood_v, i| {
        w_curr_fp[i] = w;
        const_z = const_z.add(w.mul(ood_v));
        w = w.mul(deep_alpha);
    }
    for (fp2_curr_ood, 0..) |ood_v, i| {
        w_curr_fp2[i] = w;
        const_z = const_z.add(w.mul(ood_v));
        w = w.mul(deep_alpha);
    }
    var const_zw = Fp2.ZERO;
    for (fp_next_ood, 0..) |ood_v, i| {
        w_next_fp[i] = w;
        const_zw = const_zw.add(w.mul(ood_v));
        w = w.mul(deep_alpha);
    }
    for (fp2_next_ood, 0..) |ood_v, i| {
        w_next_fp2[i] = w;
        const_zw = const_zw.add(w.mul(ood_v));
        w = w.mul(deep_alpha);
    }

    const domain_len = eval_len / st.FRI_BLOWUP;
    const omega_m = gl.getRootOfUnity(@intCast(@ctz(eval_len)));
    const zw = z.mulFp(gl.getRootOfUnity(@intCast(@ctz(domain_len))));
    const shift = Fp.init(gl.GENERATOR);

    const denoms = try allocator.alloc(Fp2, eval_len * 2);
    var denoms_live = true;
    defer if (denoms_live) allocator.free(denoms);

    const PrepCtx = struct {
        eval_len: usize,
        num_z: []Fp2,
        num_zw: []Fp2,
        denoms: []Fp2,
        z: Fp2,
        zw: Fp2,
        shift: Fp,
        omega_m: Fp,
        fp_curr: []const []const Fp,
        w_curr_fp: []const Fp2,
        fp2_curr: []const []const Fp2,
        w_curr_fp2: []const Fp2,
        fp_next: []const []const Fp,
        w_next_fp: []const Fp2,
        fp2_next: []const []const Fp2,
        w_next_fp2: []const Fp2,
    };
    gl.parallelForRange(eval_len, 2048, PrepCtx{
        .eval_len = eval_len,
        .num_z = out,
        .num_zw = num_zw,
        .denoms = denoms,
        .z = z,
        .zw = zw,
        .shift = shift,
        .omega_m = omega_m,
        .fp_curr = fp_curr_cols,
        .w_curr_fp = w_curr_fp,
        .fp2_curr = fp2_curr_cols,
        .w_curr_fp2 = w_curr_fp2,
        .fp_next = fp_next_cols,
        .w_next_fp = w_next_fp,
        .fp2_next = fp2_next_cols,
        .w_next_fp2 = w_next_fp2,
    }, struct {
        fn run(c: PrepCtx, _: usize, start: usize, end: usize) void {
            var x = c.shift.mul(c.omega_m.pow(@intCast(start)));
            var t: usize = start;
            while (t < end) {
                const t_end = @min(t + 1024, end);
                @memset(c.num_z[t..t_end], Fp2.ZERO);
                @memset(c.num_zw[t..t_end], Fp2.ZERO);
                for (c.fp_curr, c.w_curr_fp) |col, wi| {
                    for (t..t_end) |k| c.num_z[k] = c.num_z[k].add(wi.mulFp(col[k]));
                }
                for (c.fp2_curr, c.w_curr_fp2) |col, wi| {
                    for (t..t_end) |k| c.num_z[k] = c.num_z[k].add(wi.mul(col[k]));
                }
                for (c.fp_next, c.w_next_fp) |col, wi| {
                    for (t..t_end) |k| c.num_zw[k] = c.num_zw[k].add(wi.mulFp(col[k]));
                }
                for (c.fp2_next, c.w_next_fp2) |col, wi| {
                    for (t..t_end) |k| c.num_zw[k] = c.num_zw[k].add(wi.mul(col[k]));
                }
                for (t..t_end) |k| {
                    const xf = Fp2.fromFp(x);
                    c.denoms[k] = xf.sub(c.z);
                    c.denoms[c.eval_len + k] = xf.sub(c.zw);
                    x = x.mul(c.omega_m);
                }
                t = t_end;
            }
        }
    }.run);

    const invs = try Fp2.batchInv(allocator, denoms);
    defer allocator.free(invs);
    allocator.free(denoms);
    denoms_live = false;

    const OutCtx = struct {
        eval_len: usize,
        num_zw: []const Fp2,
        invs: []const Fp2,
        out: []Fp2,
        const_z: Fp2,
        const_zw: Fp2,
    };
    gl.parallelForRange(eval_len, 2048, OutCtx{
        .eval_len = eval_len,
        .num_zw = num_zw,
        .invs = invs,
        .out = out,
        .const_z = const_z,
        .const_zw = const_zw,
    }, struct {
        fn run(c: OutCtx, _: usize, start: usize, end: usize) void {
            for (start..end) |k| {
                c.out[k] = c.out[k].sub(c.const_z).mul(c.invs[k]).add(c.num_zw[k].sub(c.const_zw).mul(c.invs[c.eval_len + k]));
            }
        }
    }.run);
    free_out = false;
    return out;
}

const FpGroup = struct { vals: []const Fp, ood: []const Fp2 };
const Fp2Group = struct { vals: []const Fp2, ood: []const Fp2 };

fn evalDeepPoint(
    inv_z: Fp2,
    inv_zw: Fp2,
    deep_alpha: Fp2,
    curr_fp: []const FpGroup,
    curr_fp2: []const Fp2Group,
    next_fp: []const FpGroup,
    next_fp2: []const Fp2Group,
) Fp2 {
    var w = Fp2.ONE;
    var num_z = Fp2.ZERO;
    for (curr_fp) |grp| {
        for (grp.vals, grp.ood) |v, ood_v| {
            num_z = num_z.add(w.mul(Fp2.fromFp(v).sub(ood_v)));
            w = w.mul(deep_alpha);
        }
    }
    for (curr_fp2) |grp| {
        for (grp.vals, grp.ood) |v, ood_v| {
            num_z = num_z.add(w.mul(v.sub(ood_v)));
            w = w.mul(deep_alpha);
        }
    }
    var num_zw = Fp2.ZERO;
    for (next_fp) |grp| {
        for (grp.vals, grp.ood) |v, ood_v| {
            num_zw = num_zw.add(w.mul(Fp2.fromFp(v).sub(ood_v)));
            w = w.mul(deep_alpha);
        }
    }
    for (next_fp2) |grp| {
        for (grp.vals, grp.ood) |v, ood_v| {
            num_zw = num_zw.add(w.mul(v.sub(ood_v)));
            w = w.mul(deep_alpha);
        }
    }
    return num_z.mul(inv_z).add(num_zw.mul(inv_zw));
}

pub fn extractUniquePairs(allocator: std.mem.Allocator, pts: []const usize, half_len: usize) ![]usize {
    if (pts.len == 0 or half_len == 0) return error.InvalidStarkProof;
    const tmp = try allocator.alloc(usize, pts.len);
    defer allocator.free(tmp);
    for (pts, 0..) |pt, i| {
        if (pt >= (half_len << 1)) return error.InvalidStarkProof;
        if (i > 0 and pt <= pts[i - 1]) return error.InvalidStarkProof;
        tmp[i] = pt % half_len;
    }
    std.mem.sort(usize, tmp, {}, std.sort.asc(usize));
    var write_idx: usize = 0;
    for (tmp) |v| {
        if (write_idx == 0 or v != tmp[write_idx - 1]) {
            tmp[write_idx] = v;
            write_idx += 1;
        }
    }
    return allocator.dupe(usize, tmp[0..write_idx]);
}

fn findSlot(sorted: []const usize, target: usize) ?usize {
    var lo: usize = 0;
    var hi: usize = sorted.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (sorted[mid] == target) return mid else if (sorted[mid] < target) lo = mid + 1 else hi = mid;
    }
    return null;
}

pub const DeepVerifierOracle = struct {
    allocator: std.mem.Allocator,
    proof: *const StarkProof,
    vk: *const pvk.ProgramVk,
    eval_lens: [4]usize,
    z: Fp2,
    deep_alpha: Fp2,
    pairs: [4]?[]usize = .{ null, null, null, null },
    h_p1: [4]?[]Hash = .{ null, null, null, null },
    h_p2: [4]?[]Hash = .{ null, null, null, null },
    h_p3: [4]?[]Hash = .{ null, null, null, null },

    pub fn deinit(self: *DeepVerifierOracle) void {
        for (self.pairs) |p| if (p) |s| self.allocator.free(s);
        for (self.h_p1) |h| if (h) |s| self.allocator.free(s);
        for (self.h_p2) |h| if (h) |s| self.allocator.free(s);
        for (self.h_p3) |h| if (h) |s| self.allocator.free(s);
    }

    pub fn queryTablePoints(
        self: *DeepVerifierOracle,
        allocator: std.mem.Allocator,
        table_idx: usize,
        eval_len: usize,
        pts: []const usize,
    ) ![]Fp2 {
        if (table_idx >= 4 or self.pairs[table_idx] != null or eval_len != self.eval_lens[table_idx] or
            eval_len < st.FRI_BLOWUP or !std.math.isPowerOfTwo(eval_len) or @ctz(eval_len) > gl.TWO_ADICITY)
        {
            return error.InvalidStarkProof;
        }
        const half_len = eval_len >> 1;
        const p = try extractUniquePairs(self.allocator, pts, half_len);
        self.pairs[table_idx] = p;

        switch (table_idx) {
            0 => {
                if (self.proof.phase1_open.exec_main.fp_cols != schema.NUM_EXEC_MAIN_COLS or
                    self.proof.phase1_open.exec_main.fp2_cols != 0 or
                    self.proof.phase2_open.exec_aux.fp_cols != 0 or
                    self.proof.phase2_open.exec_aux.fp2_cols != schema.NUM_EXEC_AUX_COLS or
                    self.proof.phase3_open.exec_q.fp_cols != 0 or
                    self.proof.phase3_open.exec_q.fp2_cols != 4) return error.InvalidStarkProof;
                self.h_p1[0] = try self.proof.phase1_open.exec_main.computePairHashes(self.allocator, p.len);
                self.h_p2[0] = try self.proof.phase2_open.exec_aux.computePairHashes(self.allocator, p.len);
                self.h_p3[0] = try self.proof.phase3_open.exec_q.computePairHashes(self.allocator, p.len);
            },
            1 => {
                try self.proof.rom_const_open.verify(allocator, self.vk.rom_root, half_len, p, pvk.NUM_ROM_COLS);
                if (self.proof.phase1_open.rom_mult.fp_cols != schema.NUM_ROM_MULT_COLS or
                    self.proof.phase1_open.rom_mult.fp2_cols != 0 or
                    self.proof.phase2_open.rom_aux.fp_cols != 0 or
                    self.proof.phase2_open.rom_aux.fp2_cols != schema.NUM_ROM_AUX_COLS or
                    self.proof.phase3_open.rom_q.fp_cols != 0 or
                    self.proof.phase3_open.rom_q.fp2_cols != 4) return error.InvalidStarkProof;
                self.h_p1[1] = try self.proof.phase1_open.rom_mult.computePairHashes(self.allocator, p.len);
                self.h_p2[1] = try self.proof.phase2_open.rom_aux.computePairHashes(self.allocator, p.len);
                self.h_p3[1] = try self.proof.phase3_open.rom_q.computePairHashes(self.allocator, p.len);
            },
            2 => {
                try self.proof.init_const_open.verify(allocator, self.vk.init_mem_root, half_len, p, pvk.NUM_INIT_MEM_COLS);
                if (self.proof.phase2_open.init_aux.fp_cols != 0 or
                    self.proof.phase2_open.init_aux.fp2_cols != schema.NUM_INIT_AUX_COLS or
                    self.proof.phase3_open.init_q.fp_cols != 0 or
                    self.proof.phase3_open.init_q.fp2_cols != 4) return error.InvalidStarkProof;
                self.h_p2[2] = try self.proof.phase2_open.init_aux.computePairHashes(self.allocator, p.len);
                self.h_p3[2] = try self.proof.phase3_open.init_q.computePairHashes(self.allocator, p.len);
            },
            3 => {
                try self.proof.lookup_const_open.verify(allocator, self.proof.lookup_root, half_len, p, schema.NUM_LOOKUP_CONST_COLS);
                if (self.proof.phase1_open.lookup_mult.fp_cols != schema.NUM_LOOKUP_MULT_COLS or
                    self.proof.phase1_open.lookup_mult.fp2_cols != 0 or
                    self.proof.phase2_open.lookup_aux.fp_cols != 0 or
                    self.proof.phase2_open.lookup_aux.fp2_cols != schema.NUM_LOOKUP_AUX_COLS or
                    self.proof.phase3_open.lookup_q.fp_cols != 0 or
                    self.proof.phase3_open.lookup_q.fp2_cols != 4) return error.InvalidStarkProof;
                self.h_p1[3] = try self.proof.phase1_open.lookup_mult.computePairHashes(self.allocator, p.len);
                self.h_p2[3] = try self.proof.phase2_open.lookup_aux.computePairHashes(self.allocator, p.len);
                self.h_p3[3] = try self.proof.phase3_open.lookup_q.computePairHashes(self.allocator, p.len);
            },
            else => unreachable,
        }

        const domain_len = eval_len / st.FRI_BLOWUP;
        const omega_m = gl.getRootOfUnity(@intCast(@ctz(eval_len)));
        const zw = self.z.mulFp(gl.getRootOfUnity(@intCast(@ctz(domain_len))));
        const shift = Fp.init(gl.GENERATOR);

        const denoms = try allocator.alloc(Fp2, pts.len * 2);
        defer allocator.free(denoms);
        for (pts, 0..) |pt, i| {
            const xf = Fp2.fromFp(shift.mul(omega_m.pow(@intCast(pt))));
            denoms[i] = xf.sub(self.z);
            denoms[pts.len + i] = xf.sub(zw);
        }
        const invs = try Fp2.batchInv(allocator, denoms);
        defer allocator.free(invs);

        const out = try allocator.alloc(Fp2, pts.len);
        errdefer allocator.free(out);
        const ood = &self.proof.ood;
        for (pts, 0..) |pt, i| {
            const slot = findSlot(p, pt % half_len) orelse return error.InvalidStarkProof;
            const sec = pt >= half_len;
            out[i] = switch (table_idx) {
                0 => evalDeepPoint(
                    invs[i],
                    invs[pts.len + i],
                    self.deep_alpha,
                    &.{.{ .vals = self.proof.phase1_open.exec_main.rowFp(slot, sec), .ood = &ood.exec_main_curr }},
                    &.{ .{ .vals = self.proof.phase2_open.exec_aux.rowFp2(slot, sec), .ood = &ood.exec_aux_curr }, .{ .vals = self.proof.phase3_open.exec_q.rowFp2(slot, sec), .ood = &ood.exec_q_curr } },
                    &.{.{ .vals = self.proof.phase1_open.exec_main.rowFp(slot, sec), .ood = &ood.exec_main_next }},
                    &.{.{ .vals = self.proof.phase2_open.exec_aux.rowFp2(slot, sec), .ood = &ood.exec_aux_next }},
                ),
                1 => blk: {
                    const crow = self.proof.rom_const_open.row(slot, sec, p.len);
                    break :blk evalDeepPoint(
                        invs[i],
                        invs[pts.len + i],
                        self.deep_alpha,
                        &.{ .{ .vals = crow, .ood = &ood.rom_const_curr }, .{ .vals = self.proof.phase1_open.rom_mult.rowFp(slot, sec), .ood = &ood.rom_mult_curr } },
                        &.{ .{ .vals = self.proof.phase2_open.rom_aux.rowFp2(slot, sec), .ood = &ood.rom_aux_curr }, .{ .vals = self.proof.phase3_open.rom_q.rowFp2(slot, sec), .ood = &ood.rom_q_curr } },
                        &.{},
                        &.{.{ .vals = self.proof.phase2_open.rom_aux.rowFp2(slot, sec), .ood = &ood.rom_aux_next }},
                    );
                },
                2 => blk: {
                    const crow = self.proof.init_const_open.row(slot, sec, p.len);
                    break :blk evalDeepPoint(
                        invs[i],
                        invs[pts.len + i],
                        self.deep_alpha,
                        &.{.{ .vals = crow, .ood = &ood.init_const_curr }},
                        &.{ .{ .vals = self.proof.phase2_open.init_aux.rowFp2(slot, sec), .ood = &ood.init_aux_curr }, .{ .vals = self.proof.phase3_open.init_q.rowFp2(slot, sec), .ood = &ood.init_q_curr } },
                        &.{},
                        &.{.{ .vals = self.proof.phase2_open.init_aux.rowFp2(slot, sec), .ood = &ood.init_aux_next }},
                    );
                },
                3 => blk: {
                    const crow = self.proof.lookup_const_open.row(slot, sec, p.len);
                    break :blk evalDeepPoint(
                        invs[i],
                        invs[pts.len + i],
                        self.deep_alpha,
                        &.{ .{ .vals = crow, .ood = &ood.lookup_const_curr }, .{ .vals = self.proof.phase1_open.lookup_mult.rowFp(slot, sec), .ood = &ood.lookup_mult_curr } },
                        &.{ .{ .vals = self.proof.phase2_open.lookup_aux.rowFp2(slot, sec), .ood = &ood.lookup_aux_curr }, .{ .vals = self.proof.phase3_open.lookup_q.rowFp2(slot, sec), .ood = &ood.lookup_q_curr } },
                        &.{},
                        &.{.{ .vals = self.proof.phase2_open.lookup_aux.rowFp2(slot, sec), .ood = &ood.lookup_aux_next }},
                    );
                },
                else => unreachable,
            };
        }
        return out;
    }

    pub fn verifyMmcs(self: *const DeepVerifierOracle, allocator: std.mem.Allocator) !void {
        for (0..4) |ti| if (self.pairs[ti] == null) return error.InvalidStarkProof;
        const p1_lens = [_]usize{ self.eval_lens[0], self.eval_lens[1], self.eval_lens[3] };
        const p1_pairs = [_][]const usize{ self.pairs[0].?, self.pairs[1].?, self.pairs[3].? };
        const p1_hashes = [_][]const Hash{ self.h_p1[0].?, self.h_p1[1].?, self.h_p1[3].? };
        mmcs.MultiMatrixTree.verifyBatch(allocator, self.proof.phase1_root, &p1_lens, &p1_pairs, &p1_hashes, &self.proof.phase1_open.merkle) catch |e|
            return if (e == error.OutOfMemory) error.OutOfMemory else error.InvalidStarkProof;

        const p2_pairs = [_][]const usize{ self.pairs[0].?, self.pairs[1].?, self.pairs[2].?, self.pairs[3].? };
        const p2_hashes = [_][]const Hash{ self.h_p2[0].?, self.h_p2[1].?, self.h_p2[2].?, self.h_p2[3].? };
        mmcs.MultiMatrixTree.verifyBatch(allocator, self.proof.phase2_root, &self.eval_lens, &p2_pairs, &p2_hashes, &self.proof.phase2_open.merkle) catch |e|
            return if (e == error.OutOfMemory) error.OutOfMemory else error.InvalidStarkProof;

        const p3_hashes = [_][]const Hash{ self.h_p3[0].?, self.h_p3[1].?, self.h_p3[2].?, self.h_p3[3].? };
        mmcs.MultiMatrixTree.verifyBatch(allocator, self.proof.phase3_root, &self.eval_lens, &p2_pairs, &p3_hashes, &self.proof.phase3_open.merkle) catch |e|
            return if (e == error.OutOfMemory) error.OutOfMemory else error.InvalidStarkProof;
    }
};

test "DEEP polynomial from computeDeepTableFromCols matches pointwise evalDeepPoint" {
    const alloc = std.testing.allocator;
    const N: usize = 8;
    const M: usize = N * st.FRI_BLOWUP;
    const shift = Fp.init(gl.GENERATOR);

    const fp_poly = try alloc.alloc(Fp, N);
    const fp2_poly = try alloc.alloc(Fp2, N);
    defer {
        alloc.free(fp_poly);
        alloc.free(fp2_poly);
    }
    for (0..N) |i| {
        fp_poly[i] = Fp.init(i * 7 + 3);
        fp2_poly[i] = Fp2.init(Fp.init(i + 5), Fp.init(i * 2 + 11));
    }
    const fp_lde = try gl.extendCosetLde(alloc, fp_poly, st.FRI_BLOWUP, shift);
    const fp2_lde = try gl.extendCosetLdeFp2(alloc, fp2_poly, st.FRI_BLOWUP, shift);
    defer {
        alloc.free(fp_lde);
        alloc.free(fp2_lde);
    }

    const c_fp = try alloc.dupe(Fp, fp_poly);
    defer alloc.free(c_fp);
    gl.inttInPlace(c_fp);
    const c_fp2 = try alloc.dupe(Fp2, fp2_poly);
    defer alloc.free(c_fp2);
    gl.inttInPlaceFp2(c_fp2);

    const z = Fp2.init(Fp.init(9999991), Fp.init(1234567));
    const zw = z.mulFp(gl.getRootOfUnity(@intCast(@ctz(N))));
    const deep_alpha = Fp2.init(Fp.init(42), Fp.init(77));

    const ood_z_fp = gl.evalBasePolyAtFp2(c_fp, z);
    const ood_z_fp2 = gl.evalExtPolyAtFp2(c_fp2, z);
    const ood_zw_fp = gl.evalBasePolyAtFp2(c_fp, zw);
    const ood_zw_fp2 = gl.evalExtPolyAtFp2(c_fp2, zw);

    const table = try computeDeepTableFromCols(alloc, M, z, deep_alpha, &.{fp_lde}, &.{ood_z_fp}, &.{fp2_lde}, &.{ood_z_fp2}, &.{fp_lde}, &.{ood_zw_fp}, &.{fp2_lde}, &.{ood_zw_fp2});
    defer alloc.free(table);

    const omega_m = gl.getRootOfUnity(@intCast(@ctz(M)));
    const pt: usize = 13;
    const x = shift.mul(omega_m.pow(pt));
    const inv_z = Fp2.fromFp(x).sub(z).inv();
    const inv_zw = Fp2.fromFp(x).sub(zw).inv();
    const pt_val = evalDeepPoint(inv_z, inv_zw, deep_alpha, &.{.{ .vals = &.{fp_lde[pt]}, .ood = &.{ood_z_fp} }}, &.{.{ .vals = &.{fp2_lde[pt]}, .ood = &.{ood_z_fp2} }}, &.{.{ .vals = &.{fp_lde[pt]}, .ood = &.{ood_zw_fp} }}, &.{.{ .vals = &.{fp2_lde[pt]}, .ood = &.{ood_zw_fp2} }});
    try std.testing.expect(table[pt].eql(pt_val));

    const coeffs = try alloc.dupe(Fp2, table);
    defer alloc.free(coeffs);
    gl.inttInPlaceFp2(coeffs);
    for (N - 1..M) |k| try std.testing.expect(coeffs[k].eql(Fp2.ZERO));
}
