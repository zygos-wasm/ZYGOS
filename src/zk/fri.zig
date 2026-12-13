const std = @import("std");
const gl = @import("goldilocks.zig");

pub const Fp = gl.Fp;
pub const Fp2 = gl.Fp2;
pub const Hash = gl.Hash;
pub const MerkleTree = gl.MerkleTree;
pub const BatchMerkleProof = gl.BatchMerkleProof;
pub const Transcript = gl.Transcript;

pub const FriConfig = struct {
    blowup_factor: usize = 16,
    num_queries: usize = 28,
    max_remainder_len: usize = 64,
    grind_bits: u5 = 16,
    domain_offset: Fp = Fp.init(gl.GENERATOR),
};

pub const FriTableInput = struct {
    eval_len: usize,
    evals: []const Fp2,
};

pub const FriLayerOpening = struct {
    leaf_evals: []Fp2,
    batch_proof: BatchMerkleProof,

    pub fn deinit(self: *FriLayerOpening, allocator: std.mem.Allocator) void {
        allocator.free(self.leaf_evals);
        self.batch_proof.deinit(allocator);
    }
};

pub const FriProof = struct {
    layer_roots: []Hash,
    layer_proofs: []FriLayerOpening,
    remainder_coeffs: []Fp2,
    pow_nonce: u64,

    pub fn deinit(self: *FriProof, allocator: std.mem.Allocator) void {
        allocator.free(self.layer_roots);
        for (self.layer_proofs) |*op| op.deinit(allocator);
        allocator.free(self.layer_proofs);
        allocator.free(self.remainder_coeffs);
    }

    pub fn wireByteSize(self: *const FriProof) usize {
        var total: usize = @sizeOf(u64) + 12 + self.layer_roots.len * @sizeOf(Hash);
        total += self.remainder_coeffs.len * 16;
        for (self.layer_proofs) |op| {
            total += 8 + op.leaf_evals.len * 16 + op.batch_proof.siblings.len * @sizeOf(Hash);
        }
        return total;
    }

    pub fn serializedSize(self: *const FriProof) usize {
        return 6 + self.wireByteSize();
    }

    pub fn writeWire(self: *const FriProof, w: *gl.WireWriter) !void {
        try w.writeU64(self.pow_nonce);
        const roots_len = std.math.cast(u32, self.layer_roots.len) orelse return error.InvalidWireFormat;
        const ops_len = std.math.cast(u32, self.layer_proofs.len) orelse return error.InvalidWireFormat;
        const rem_len = std.math.cast(u32, self.remainder_coeffs.len) orelse return error.InvalidWireFormat;
        try w.writeU32(roots_len);
        for (self.layer_roots) |root| try w.writeHash(root);
        try w.writeU32(ops_len);
        for (self.layer_proofs) |op| {
            const ev_len = std.math.cast(u32, op.leaf_evals.len) orelse return error.InvalidWireFormat;
            try w.writeU32(ev_len);
            for (op.leaf_evals) |ev| try w.writeFp2(ev);
            try w.writeBatchMerkle(op.batch_proof);
        }
        try w.writeU32(rem_len);
        for (self.remainder_coeffs) |c| try w.writeFp2(c);
    }

    pub fn readWire(allocator: std.mem.Allocator, r: *gl.WireReader) !FriProof {
        const pow_nonce = try r.readU64();
        const roots_len = try r.readCheckedLen(32);
        if (roots_len > gl.TWO_ADICITY) return error.InvalidWireFormat;
        const layer_roots = try allocator.alloc(Hash, roots_len);
        errdefer allocator.free(layer_roots);
        for (0..roots_len) |i| layer_roots[i] = try r.readHash();

        const ops_len = try r.readCheckedLen(8);
        if (ops_len > gl.TWO_ADICITY or ops_len != roots_len) return error.InvalidWireFormat;
        const layer_proofs = try allocator.alloc(FriLayerOpening, ops_len);
        var built_ops: usize = 0;
        errdefer {
            for (layer_proofs[0..built_ops]) |*op| op.deinit(allocator);
            allocator.free(layer_proofs);
        }
        for (0..ops_len) |i| {
            const ev_len = try r.readCheckedLen(16);
            const leaf_evals = try allocator.alloc(Fp2, ev_len);
            errdefer allocator.free(leaf_evals);
            for (0..ev_len) |j| leaf_evals[j] = try r.readFp2();
            const bp = try r.readBatchMerkle(allocator);
            layer_proofs[i] = .{ .leaf_evals = leaf_evals, .batch_proof = bp };
            built_ops += 1;
        }

        const rem_len = try r.readCheckedLen(16);
        const remainder_coeffs = try allocator.alloc(Fp2, rem_len);
        errdefer allocator.free(remainder_coeffs);
        for (0..rem_len) |i| remainder_coeffs[i] = try r.readFp2();

        return .{
            .layer_roots = layer_roots,
            .layer_proofs = layer_proofs,
            .remainder_coeffs = remainder_coeffs,
            .pow_nonce = pow_nonce,
        };
    }

    pub fn toBytes(self: *const FriProof, allocator: std.mem.Allocator) ![]u8 {
        var w = gl.WireWriter.init(allocator);
        errdefer w.deinit();
        try w.writeBytes("ZYGF");
        try w.writeU16(1);
        try self.writeWire(&w);
        return w.toOwnedSlice();
    }

    pub fn fromBytes(allocator: std.mem.Allocator, data: []const u8) !FriProof {
        var r = gl.WireReader.init(data);
        const magic = try r.readBytes(4);
        if (!std.mem.eql(u8, magic, "ZYGF")) return error.InvalidWireFormat;
        if (try r.readU16() != 1) return error.InvalidWireFormat;
        var out = try readWire(allocator, &r);
        errdefer out.deinit(allocator);
        try r.ensureEof();
        return out;
    }
};

pub const RoundSpec = struct {
    cur_len: usize,
    step_log2: u5,
};

const INV_2 = Fp{ .val = 9223372034707292161 }; // (MODULUS + 1) / 2
const INV_SMALL_ROOTS: [5]Fp = blk: {
    @setEvalBranchQuota(10000);
    var table: [5]Fp = .{ Fp.ONE, Fp.ONE, Fp.ONE, Fp.ONE, Fp.ONE };
    for (1..5) |s| table[s] = Fp.inv(gl.getRootOfUnity(@intCast(s)));
    break :blk table;
};

fn containsLen(lens: []const usize, target: usize) bool {
    for (lens) |l| if (l == target) return true;
    return false;
}

fn pickStepLog2(round_idx: usize, cur_len: usize, max_rem: usize, table_lens: []const usize) u5 {
    if (round_idx == 0 or containsLen(table_lens, cur_len)) return 1;
    var stop_target = max_rem;
    for (table_lens) |tl| {
        if (tl < cur_len and tl > stop_target) stop_target = tl;
    }
    const gap: usize = @ctz(cur_len) - @ctz(stop_target);
    return switch (gap) {
        0, 1 => 1,
        2 => 2,
        3 => 3,
        4 => 4,
        5, 6 => 3,
        else => 4,
    };
}

pub fn computeSchedule(allocator: std.mem.Allocator, top_len: usize, config: FriConfig, table_lens: []const usize) ![]RoundSpec {
    var specs: std.ArrayListUnmanaged(RoundSpec) = .empty;
    errdefer specs.deinit(allocator);

    var cur_len = top_len;
    var r: usize = 0;
    while (cur_len > config.max_remainder_len) : (r += 1) {
        const step_log2 = pickStepLog2(r, cur_len, config.max_remainder_len, table_lens);
        try specs.append(allocator, .{ .cur_len = cur_len, .step_log2 = step_log2 });
        cur_len >>= step_log2;
    }
    return specs.toOwnedSlice(allocator);
}

inline fn fold2(f_x: Fp2, f_neg_x: Fp2, inv_2y: Fp, alpha: Fp2) Fp2 {
    const f_even = f_x.add(f_neg_x).mulFp(INV_2);
    const f_odd = f_x.sub(f_neg_x).mulFp(inv_2y);
    return f_even.add(alpha.mul(f_odd));
}

inline fn foldGroup(vals: []const Fp2, step_log2: u5, inv_2y: Fp, alpha: Fp2) Fp2 {
    var buf: [16]Fp2 = undefined;
    const len: usize = @as(usize, 1) << step_log2;
    @memcpy(buf[0..len], vals[0..len]);
    var s_cur: u6 = step_log2;
    var cur_inv_2y0 = inv_2y;
    var cur_alpha = alpha;
    const two = Fp.init(2);
    while (s_cur > 0) : (s_cur -= 1) {
        const half_g: usize = @as(usize, 1) << @intCast(s_cur - 1);
        const inv_z = INV_SMALL_ROOTS[@intCast(s_cur)];
        var cur_inv_2y = cur_inv_2y0;
        for (0..half_g) |j| {
            buf[j] = fold2(buf[j], buf[j + half_g], cur_inv_2y, cur_alpha);
            cur_inv_2y = Fp.mul(cur_inv_2y, inv_z);
        }
        cur_inv_2y0 = Fp.mul(two, Fp.sqr(cur_inv_2y0));
        cur_alpha = cur_alpha.sqr();
    }
    return buf[0];
}

fn foldLayer(
    allocator: std.mem.Allocator,
    evals: []const Fp2,
    shift: Fp,
    step_log2: u5,
    alpha: Fp2,
    inv_2ys_buf: []Fp,
) ![]Fp2 {
    const stride = evals.len >> step_log2;
    const log_n: u6 = @intCast(@ctz(evals.len));
    const inv_w = Fp.inv(gl.getRootOfUnity(log_n));
    const inv_2s = Fp.inv(Fp.mul(Fp.init(2), shift));

    const inv_2ys = inv_2ys_buf[0..stride];
    const InvCtx = struct { inv_2ys: []Fp, inv_2s: Fp, inv_w: Fp };
    gl.parallelForRange(stride, 2048, InvCtx{ .inv_2ys = inv_2ys, .inv_2s = inv_2s, .inv_w = inv_w }, struct {
        fn run(c: InvCtx, _: usize, start: usize, end: usize) void {
            var cur = Fp.mul(c.inv_2s, Fp.pow(c.inv_w, @intCast(start)));
            for (start..end) |i| {
                c.inv_2ys[i] = cur;
                cur = Fp.mul(cur, c.inv_w);
            }
        }
    }.run);

    const out = try allocator.alloc(Fp2, stride);
    const FoldCtx = struct {
        evals: []const Fp2,
        inv_2ys: []const Fp,
        out: []Fp2,
        stride: usize,
        step_log2: u5,
        alpha: Fp2,
    };
    gl.parallelForRange(stride, 1024, FoldCtx{
        .evals = evals,
        .inv_2ys = inv_2ys,
        .out = out,
        .stride = stride,
        .step_log2 = step_log2,
        .alpha = alpha,
    }, struct {
        fn run(c: FoldCtx, _: usize, start: usize, end: usize) void {
            var buf: [16]Fp2 = undefined;
            const gsize = @as(usize, 1) << c.step_log2;
            for (start..end) |i| {
                for (0..gsize) |g| buf[g] = c.evals[i + g * c.stride];
                c.out[i] = foldGroup(buf[0..gsize], c.step_log2, c.inv_2ys[i], c.alpha);
            }
        }
    }.run);
    return out;
}

fn uniqueSortedUsize(allocator: std.mem.Allocator, items: []const usize) ![]usize {
    if (items.len == 0) return try allocator.alloc(usize, 0);
    const copy = try allocator.dupe(usize, items);
    errdefer allocator.free(copy);
    std.mem.sort(usize, copy, {}, std.sort.asc(usize));
    var u: usize = 0;
    for (copy) |v| {
        if (u == 0 or copy[u - 1] != v) {
            copy[u] = v;
            u += 1;
        }
    }
    return try allocator.realloc(copy, u);
}

fn findSorted(sorted: []const usize, target: usize) ?usize {
    return std.sort.binarySearch(usize, sorted, target, struct {
        fn cmp(k: usize, mid: usize) std.math.Order {
            return std.math.order(k, mid);
        }
    }.cmp);
}

fn validateInputs(config: FriConfig, table_lens: []const usize) !usize {
    if (table_lens.len == 0 or config.num_queries == 0) return error.InvalidFriConfig;
    if (config.blowup_factor < 2 or !std.math.isPowerOfTwo(config.blowup_factor)) return error.InvalidFriConfig;
    if (config.max_remainder_len < config.blowup_factor or !std.math.isPowerOfTwo(config.max_remainder_len)) return error.InvalidFriConfig;
    if (config.domain_offset.eql(Fp.ZERO)) return error.InvalidFriConfig;
    var top_len: usize = 0;
    for (table_lens) |tl| {
        if (tl == 0 or !std.math.isPowerOfTwo(tl) or tl <= config.max_remainder_len or @ctz(tl) > gl.TWO_ADICITY) {
            return error.InvalidDomainSize;
        }
        if (tl > top_len) top_len = tl;
    }
    if (top_len <= config.max_remainder_len) return error.InvalidFriConfig;
    return top_len;
}

pub const FriProtocol = struct {
    pub fn prove(
        allocator: std.mem.Allocator,
        config: FriConfig,
        tables: []const FriTableInput,
        transcript: *Transcript,
    ) !FriProof {
        const t_lens = try allocator.alloc(usize, tables.len);
        defer allocator.free(t_lens);
        for (tables, 0..) |t, i| {
            if (t.evals.len != t.eval_len) return error.ColumnLengthMismatch;
            t_lens[i] = t.eval_len;
        }
        const top_len = try validateInputs(config, t_lens);
        const schedule = try computeSchedule(allocator, top_len, config, t_lens);
        defer allocator.free(schedule);

        const num_committed = if (schedule.len > 0) schedule.len - 1 else 0;
        const layer_roots = try allocator.alloc(Hash, num_committed);
        errdefer allocator.free(layer_roots);
        var trees = try allocator.alloc(MerkleTree, num_committed);
        var built_trees: usize = 0;
        var built_layers: usize = 0;
        var saved_layers = try allocator.alloc([]Fp2, num_committed);
        errdefer {
            for (trees[0..built_trees]) |*t| t.deinit(allocator);
            allocator.free(trees);
            for (saved_layers[0..built_layers]) |sl| allocator.free(sl);
            allocator.free(saved_layers);
        }

        const max_stride = if (schedule.len > 0) top_len >> schedule[0].step_log2 else 0;
        const inv_2ys_scratch = try allocator.alloc(Fp, max_stride);
        defer allocator.free(inv_2ys_scratch);
        const inj_scratch_len = if (schedule.len > 1) schedule[1].cur_len else 0;
        const inj_scratch = try allocator.alloc(Fp2, inj_scratch_len);
        defer allocator.free(inj_scratch);

        var cur_evals = try allocator.alloc(Fp2, top_len);
        @memset(cur_evals, Fp2.ZERO);
        var cur_free = true;
        errdefer if (cur_free) allocator.free(cur_evals);

        var cur_shift = config.domain_offset;
        for (schedule, 0..) |spec, r| {
            var fold_src: []const Fp2 = cur_evals;
            if (r >= 1) {
                saved_layers[r - 1] = cur_evals;
                built_layers += 1;
                cur_free = false;
                trees[r - 1] = try MerkleTree.buildGroupedFromFp2Slice(allocator, cur_evals, spec.step_log2);
                built_trees += 1;
                layer_roots[r - 1] = trees[r - 1].root();
                transcript.appendHash(layer_roots[r - 1]);
            }
            var has_injection = false;
            for (tables) |t| {
                if (t.eval_len == spec.cur_len) {
                    if (r >= 1 and !has_injection) {
                        @memcpy(inj_scratch[0..spec.cur_len], saved_layers[r - 1]);
                        fold_src = inj_scratch[0..spec.cur_len];
                        has_injection = true;
                    }
                    const dst_slice = if (r == 0) cur_evals else inj_scratch[0..spec.cur_len];
                    const eta = transcript.challengeFp2();
                    if (spec.cur_len >= 4096) {
                        const InjCtx = struct { dst: []Fp2, src: []const Fp2, eta: Fp2 };
                        gl.parallelForRange(spec.cur_len, 2048, InjCtx{ .dst = dst_slice, .src = t.evals, .eta = eta }, struct {
                            fn run(c: InjCtx, _: usize, start: usize, end: usize) void {
                                for (start..end) |k| c.dst[k] = c.dst[k].add(c.eta.mul(c.src[k]));
                            }
                        }.run);
                    } else {
                        for (dst_slice, t.evals) |*dst, v| dst.* = dst.add(eta.mul(v));
                    }
                }
            }
            const alpha = transcript.challengeFp2();
            const next_evals = try foldLayer(allocator, fold_src, cur_shift, spec.step_log2, alpha, inv_2ys_scratch);
            if (cur_free) allocator.free(cur_evals);
            cur_evals = next_evals;
            cur_free = true;
            cur_shift = Fp.pow(cur_shift, @as(u64, 1) << spec.step_log2);
        }

        // Low-degree remainder check and coefficient extraction.
        const rem_len = cur_evals.len;
        gl.inttInPlaceFp2(cur_evals);
        const inv_rem_shift = Fp.inv(cur_shift);
        var sp = Fp.ONE;
        for (0..rem_len) |k| {
            cur_evals[k] = cur_evals[k].mulFp(sp);
            sp = Fp.mul(sp, inv_rem_shift);
        }
        const rem_deg = rem_len / config.blowup_factor;
        for (cur_evals[rem_deg..rem_len]) |hi| {
            if (!hi.eql(Fp2.ZERO)) return error.HighDegreeRemainder;
        }
        const rem_coeffs = try allocator.dupe(Fp2, cur_evals[0..rem_deg]);
        allocator.free(cur_evals);
        cur_free = false;
        errdefer allocator.free(rem_coeffs);
        for (rem_coeffs) |c| transcript.appendFp2(c);

        const pow_nonce = transcript.grindPow(config.grind_bits);
        const layer_proofs = try allocator.alloc(FriLayerOpening, num_committed);
        var built_openings: usize = 0;
        errdefer {
            for (layer_proofs[0..built_openings]) |*op| op.deinit(allocator);
            allocator.free(layer_proofs);
        }

        if (schedule.len > 0) {
            const q_bound = top_len >> schedule[0].step_log2;
            const q_idxs = try allocator.alloc(usize, config.num_queries);
            defer allocator.free(q_idxs);
            for (0..config.num_queries) |k| q_idxs[k] = transcript.challengeIndex(q_bound);

            for (1..schedule.len) |r| {
                const stride = schedule[r].cur_len >> schedule[r].step_log2;
                const gsize = @as(usize, 1) << schedule[r].step_log2;
                for (q_idxs) |*q| q.* %= stride;
                const uniq = try uniqueSortedUsize(allocator, q_idxs);
                defer allocator.free(uniq);

                const leaf_evals = try allocator.alloc(Fp2, uniq.len * gsize);
                errdefer allocator.free(leaf_evals);
                for (uniq, 0..) |gi, ui| {
                    for (0..gsize) |g| leaf_evals[ui * gsize + g] = saved_layers[r - 1][gi + g * stride];
                }
                var bp = try trees[r - 1].openBatch(allocator, uniq);
                errdefer bp.deinit(allocator);
                layer_proofs[r - 1] = .{ .leaf_evals = leaf_evals, .batch_proof = bp };
                built_openings += 1;
            }
        }
        for (trees[0..built_trees]) |*t| t.deinit(allocator);
        allocator.free(trees);
        for (saved_layers[0..built_layers]) |sl| allocator.free(sl);
        allocator.free(saved_layers);

        return .{
            .layer_roots = layer_roots,
            .layer_proofs = layer_proofs,
            .remainder_coeffs = rem_coeffs,
            .pow_nonce = pow_nonce,
        };
    }

    pub fn verifyWithOracle(
        allocator: std.mem.Allocator,
        config: FriConfig,
        table_lens: []const usize,
        oracle: anytype,
        proof: *const FriProof,
        transcript: *Transcript,
    ) !void {
        const top_len = try validateInputs(config, table_lens);
        const schedule = try computeSchedule(allocator, top_len, config, table_lens);
        defer allocator.free(schedule);

        const num_committed = if (schedule.len > 0) schedule.len - 1 else 0;
        if (proof.layer_roots.len != num_committed or proof.layer_proofs.len != num_committed) return error.InvalidFriProof;

        var expected_rem = top_len;
        for (schedule) |spec| expected_rem >>= spec.step_log2;
        if (proof.remainder_coeffs.len != expected_rem / config.blowup_factor) return error.InvalidFriProof;

        const alphas = try allocator.alloc(Fp2, schedule.len);
        defer allocator.free(alphas);
        const etas = try allocator.alloc(Fp2, table_lens.len);
        defer allocator.free(etas);

        for (schedule, 0..) |spec, r| {
            if (r >= 1) transcript.appendHash(proof.layer_roots[r - 1]);
            for (table_lens, 0..) |tl, ti| {
                if (tl == spec.cur_len) etas[ti] = transcript.challengeFp2();
            }
            alphas[r] = transcript.challengeFp2();
        }
        for (proof.remainder_coeffs) |c| transcript.appendFp2(c);
        if (!transcript.verifyPow(proof.pow_nonce, config.grind_bits)) return error.InvalidFriProof;

        if (schedule.len == 0) return;

        const q_bound = top_len >> schedule[0].step_log2;
        const q_orig = try allocator.alloc(usize, config.num_queries);
        defer allocator.free(q_orig);
        for (0..config.num_queries) |k| q_orig[k] = transcript.challengeIndex(q_bound);

        const layer_uniqs = try allocator.alloc([]usize, schedule.len);
        var built_u: usize = 0;
        defer {
            for (layer_uniqs[0..built_u]) |u| allocator.free(u);
            allocator.free(layer_uniqs);
        }
        {
            const q_tmp = try allocator.dupe(usize, q_orig);
            defer allocator.free(q_tmp);
            for (schedule, 0..) |spec, r| {
                const stride = spec.cur_len >> spec.step_log2;
                for (q_tmp) |*q| q.* %= stride;
                layer_uniqs[r] = try uniqueSortedUsize(allocator, q_tmp);
                built_u += 1;

                if (r >= 1) {
                    const gsize = @as(usize, 1) << spec.step_log2;
                    const uniq = layer_uniqs[r];
                    const op = proof.layer_proofs[r - 1];
                    if (op.leaf_evals.len != uniq.len * gsize) return error.InvalidFriProof;
                    const l_hashes = try allocator.alloc(Hash, uniq.len);
                    defer allocator.free(l_hashes);
                    for (0..uniq.len) |ui| l_hashes[ui] = MerkleTree.hashGroupedFp2(op.leaf_evals[ui * gsize .. (ui + 1) * gsize]);
                    if (!MerkleTree.verifyBatch(allocator, proof.layer_roots[r - 1], stride, uniq, l_hashes, op.batch_proof)) {
                        return error.InvalidFriProof;
                    }
                }
            }
        }

        // Open and evaluate each table once at all required query coset indices.
        const TableQueryCache = struct { idxs: []usize, vals: []Fp2 };
        const t_cache = try allocator.alloc(TableQueryCache, table_lens.len);
        var built_tc: usize = 0;
        defer {
            for (t_cache[0..built_tc]) |tc| {
                allocator.free(tc.idxs);
                allocator.free(tc.vals);
            }
            allocator.free(t_cache);
        }
        for (table_lens, 0..) |tl, ti| {
            var r_match: ?usize = null;
            for (schedule, 0..) |spec, r| {
                if (spec.cur_len == tl) {
                    r_match = r;
                    break;
                }
            }
            const rm = r_match orelse return error.InvalidFriProof;
            const spec = schedule[rm];
            const stride = spec.cur_len >> spec.step_log2;
            const gsize = @as(usize, 1) << spec.step_log2;
            const uniq_g = layer_uniqs[rm];
            const raw_pts = try allocator.alloc(usize, uniq_g.len * gsize);
            defer allocator.free(raw_pts);
            for (uniq_g, 0..) |gi, ui| {
                for (0..gsize) |g| raw_pts[ui * gsize + g] = gi + g * stride;
            }
            const u_pts = try uniqueSortedUsize(allocator, raw_pts);
            errdefer allocator.free(u_pts);
            const vals = try oracle.queryTablePoints(allocator, ti, tl, u_pts);
            if (vals.len != u_pts.len) {
                allocator.free(vals);
                return error.InvalidFriProof;
            }
            t_cache[ti] = .{ .idxs = u_pts, .vals = vals };
            built_tc += 1;
        }

        // Verify folding (up to radix-16) along every sampled query trajectory.
        const two = Fp.init(2);
        for (q_orig) |q0| {
            var idx = q0;
            var expected_val = Fp2.ZERO;
            var cur_shift = config.domain_offset;
            for (schedule, 0..) |spec, r| {
                const stride = spec.cur_len >> spec.step_log2;
                const gsize = @as(usize, 1) << spec.step_log2;
                const grp_idx = idx % stride;
                const lane = idx / stride;
                const ui = findSorted(layer_uniqs[r], grp_idx) orelse return error.InvalidFriProof;

                var grp: [16]Fp2 = undefined;
                if (r == 0) {
                    @memset(grp[0..gsize], Fp2.ZERO);
                } else {
                    const op = proof.layer_proofs[r - 1];
                    const base_vals = op.leaf_evals[ui * gsize .. (ui + 1) * gsize];
                    if (!base_vals[lane].eql(expected_val)) return error.InvalidFriProof;
                    @memcpy(grp[0..gsize], base_vals);
                }
                for (table_lens, 0..) |tl, ti| {
                    if (tl == spec.cur_len) {
                        for (0..gsize) |g| {
                            const pt_idx = grp_idx + g * stride;
                            const pi = findSorted(t_cache[ti].idxs, pt_idx) orelse return error.InvalidFriProof;
                            grp[g] = grp[g].add(etas[ti].mul(t_cache[ti].vals[pi]));
                        }
                    }
                }
                const log_cur: u6 = @intCast(@ctz(spec.cur_len));
                const y = Fp.mul(cur_shift, Fp.pow(gl.getRootOfUnity(log_cur), grp_idx));
                const inv_2y = Fp.inv(Fp.mul(two, y));
                expected_val = foldGroup(grp[0..gsize], spec.step_log2, inv_2y, alphas[r]);
                idx = grp_idx;
                cur_shift = Fp.pow(cur_shift, @as(u64, 1) << spec.step_log2);
            }
            const log_rem: u6 = @intCast(@ctz(expected_rem));
            const rem_x = Fp2.fromFp(Fp.mul(cur_shift, Fp.pow(gl.getRootOfUnity(log_rem), idx)));
            if (!gl.evalExtPolyAtFp2(proof.remainder_coeffs, rem_x).eql(expected_val)) return error.InvalidFriProof;
        }
    }
};

fn buildTestPolyLde(alloc: std.mem.Allocator, deg: usize, lde_len: usize, seed: u64, shift: Fp) ![]Fp2 {
    const coeffs = try alloc.alloc(Fp2, lde_len);
    defer alloc.free(coeffs);
    @memset(coeffs, Fp2.ZERO);
    for (0..deg) |k| {
        coeffs[k] = Fp2.init(Fp.init(seed + k * 13 + 7), Fp.init(seed * 3 + k * 29 + 11));
    }
    var sp = Fp.ONE;
    for (0..deg) |k| {
        coeffs[k] = coeffs[k].mulFp(sp);
        sp = Fp.mul(sp, shift);
    }
    const out = try alloc.dupe(Fp2, coeffs);
    gl.nttInPlaceFp2(out);
    return out;
}

test "radix-4 variable-height FRI proves multi-size tables and rejects high-degree forgery" {
    const alloc = std.testing.allocator;
    const cfg: FriConfig = .{ .blowup_factor = 16, .num_queries = 28, .max_remainder_len = 64, .grind_bits = 8 };
    const e0 = try buildTestPolyLde(alloc, 128, 2048, 17, cfg.domain_offset); // N=128 -> M=2048
    defer alloc.free(e0);
    const e1 = try buildTestPolyLde(alloc, 32, 512, 91, cfg.domain_offset); // N=32 -> M=512 (odd step)
    defer alloc.free(e1);
    const e2 = try buildTestPolyLde(alloc, 16, 256, 203, cfg.domain_offset); // N=16 -> M=256
    defer alloc.free(e2);

    const tables = [_]FriTableInput{
        .{ .eval_len = 2048, .evals = e0 },
        .{ .eval_len = 512, .evals = e1 },
        .{ .eval_len = 256, .evals = e2 },
    };
    const t_lens = [_]usize{ 2048, 512, 256 };
    var tp = Transcript.init("ZYGOS-FRI-TEST");
    var proof = try FriProtocol.prove(alloc, cfg, &tables, &tp);
    defer proof.deinit(alloc);

    const SliceOracle = struct {
        ts: []const FriTableInput,
        pub fn queryTablePoints(self: @This(), a: std.mem.Allocator, ti: usize, _: usize, pts: []const usize) ![]Fp2 {
            const vals = try a.alloc(Fp2, pts.len);
            for (pts, 0..) |pt, i| vals[i] = self.ts[ti].evals[pt];
            return vals;
        }
    };
    var tv = Transcript.init("ZYGOS-FRI-TEST");
    try FriProtocol.verifyWithOracle(alloc, cfg, &t_lens, SliceOracle{ .ts = &tables }, &proof, &tv);

    // Tamper remainder coefficient, layer leaf, PoW nonce -> verify must fail.
    proof.remainder_coeffs[0].c0.val +%= 1;
    var tv_bad = Transcript.init("ZYGOS-FRI-TEST");
    try std.testing.expectError(error.InvalidFriProof, FriProtocol.verifyWithOracle(alloc, cfg, &t_lens, SliceOracle{ .ts = &tables }, &proof, &tv_bad));
    proof.remainder_coeffs[0].c0.val -%= 1;

    proof.layer_proofs[0].leaf_evals[0].c0.val +%= 1;
    var tv_leaf = Transcript.init("ZYGOS-FRI-TEST");
    try std.testing.expectError(error.InvalidFriProof, FriProtocol.verifyWithOracle(alloc, cfg, &t_lens, SliceOracle{ .ts = &tables }, &proof, &tv_leaf));
    proof.layer_proofs[0].leaf_evals[0].c0.val -%= 1;

    proof.pow_nonce ^= 1;
    var tv_pow = Transcript.init("ZYGOS-FRI-TEST");
    try std.testing.expectError(error.InvalidFriProof, FriProtocol.verifyWithOracle(alloc, cfg, &t_lens, SliceOracle{ .ts = &tables }, &proof, &tv_pow));

    // Inject high-degree polynomial into smaller table e1 (deg >= 32) -> prover must fail high-degree remainder.
    const bad_e1 = try buildTestPolyLde(alloc, 45, 512, 91, cfg.domain_offset);
    defer alloc.free(bad_e1);
    const bad_tables = [_]FriTableInput{
        .{ .eval_len = 2048, .evals = e0 },
        .{ .eval_len = 512, .evals = bad_e1 },
        .{ .eval_len = 256, .evals = e2 },
    };
    var tp_bad = Transcript.init("ZYGOS-FRI-TEST");
    try std.testing.expectError(error.HighDegreeRemainder, FriProtocol.prove(alloc, cfg, &bad_tables, &tp_bad));

    // Boundary rejections: tl == max_remainder_len, num_queries == 0, blowup < 2, domain_offset == 0.
    const eq_rem = try buildTestPolyLde(alloc, 4, cfg.max_remainder_len, 1, cfg.domain_offset);
    defer alloc.free(eq_rem);
    var tp_eq = Transcript.init("ZYGOS-BOUNDARY");
    try std.testing.expectError(
        error.InvalidDomainSize,
        FriProtocol.prove(alloc, cfg, &[_]FriTableInput{
            .{ .eval_len = 2048, .evals = e0 },
            .{ .eval_len = cfg.max_remainder_len, .evals = eq_rem },
        }, &tp_eq),
    );
    var tv_eq = Transcript.init("ZYGOS-BOUNDARY");
    try std.testing.expectError(
        error.InvalidDomainSize,
        FriProtocol.verifyWithOracle(alloc, cfg, &[_]usize{ 2048, cfg.max_remainder_len }, SliceOracle{ .ts = &tables }, &proof, &tv_eq),
    );
    var cfg_zero_q = cfg;
    cfg_zero_q.num_queries = 0;
    try std.testing.expectError(error.InvalidFriConfig, FriProtocol.prove(alloc, cfg_zero_q, &tables, &tp_eq));
    var cfg_small_b = cfg;
    cfg_small_b.blowup_factor = 1;
    try std.testing.expectError(error.InvalidFriConfig, FriProtocol.prove(alloc, cfg_small_b, &tables, &tp_eq));
    var cfg_zero_off = cfg;
    cfg_zero_off.domain_offset = Fp.ZERO;
    try std.testing.expectError(error.InvalidFriConfig, FriProtocol.prove(alloc, cfg_zero_off, &tables, &tp_eq));

    // Large domain (>= 4096) triggers parallel foldLayer and grouped Merkle hashing.
    const big_e = try buildTestPolyLde(alloc, 256, 4096, 333, cfg.domain_offset);
    defer alloc.free(big_e);
    const big_t = [_]FriTableInput{.{ .eval_len = 4096, .evals = big_e }};
    var tp_big = Transcript.init("ZYGOS-FRI-BIG");
    var big_proof = try FriProtocol.prove(alloc, cfg, &big_t, &tp_big);
    defer big_proof.deinit(alloc);
    var tv_big = Transcript.init("ZYGOS-FRI-BIG");
    try FriProtocol.verifyWithOracle(alloc, cfg, &[_]usize{4096}, SliceOracle{ .ts = &big_t }, &big_proof, &tv_big);

    // Variable-radix schedule uses step_log2=3 and 4 on larger gaps without skipping injected tables.
    const sched = try computeSchedule(alloc, 65536, cfg, &[_]usize{ 65536, 4096, 128 });
    defer alloc.free(sched);
    var saw_step3_or_4 = false;
    var saw_4096 = false;
    var saw_128 = false;
    for (sched) |sp| {
        if (sp.step_log2 >= 3) saw_step3_or_4 = true;
        if (sp.cur_len == 4096) saw_4096 = true;
        if (sp.cur_len == 128) saw_128 = true;
    }
    try std.testing.expect(saw_step3_or_4 and saw_4096 and saw_128);

    const e_16k = try buildTestPolyLde(alloc, 1024, 16384, 701, cfg.domain_offset);
    defer alloc.free(e_16k);
    const t_16k = [_]FriTableInput{
        .{ .eval_len = 16384, .evals = e_16k },
        .{ .eval_len = 512, .evals = e1 },
    };
    var tp_16k = Transcript.init("ZYGOS-FRI-RADIX16");
    var p_16k = try FriProtocol.prove(alloc, cfg, &t_16k, &tp_16k);
    defer p_16k.deinit(alloc);
    var tv_16k = Transcript.init("ZYGOS-FRI-RADIX16");
    try FriProtocol.verifyWithOracle(alloc, cfg, &[_]usize{ 16384, 512 }, SliceOracle{ .ts = &t_16k }, &p_16k, &tv_16k);
}
