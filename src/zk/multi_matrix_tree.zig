const std = @import("std");
const Sha256 = std.crypto.hash.sha2.Sha256;
const gl = @import("goldilocks.zig");

pub const Fp = gl.Fp;
pub const Fp2 = gl.Fp2;
pub const Hash = gl.Hash;
pub const BatchMerkleProof = gl.BatchMerkleProof;

const TAG_PAIR_LEAF: u8 = 0x21;
const TAG_MMCS_INTERNAL: u8 = 0x22;
const TAG_MMCS_INJECT: u8 = 0x23;

pub const MatrixInput = struct {
    eval_len: usize,
    fp_cols: []const []const Fp = &.{},
    fp2_cols: []const []const Fp2 = &.{},
};

fn bitRev(x: usize, bits: u6) usize {
    if (bits == 0) return 0;
    const rev = @bitReverse(x);
    return rev >> @intCast(@bitSizeOf(usize) - @as(usize, bits));
}

fn feedFp(h: *Sha256, v: Fp) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, v.val, .little);
    h.update(&buf);
}

fn feedFp2(h: *Sha256, v: Fp2) void {
    feedFp(h, v.c0);
    feedFp(h, v.c1);
}

fn feedU32(h: *Sha256, v: u32) void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, v, .little);
    h.update(&buf);
}

pub fn hashMatrixPair(
    fp_cols: []const []const Fp,
    fp2_cols: []const []const Fp2,
    pair_idx: usize,
    half_len: usize,
) Hash {
    var h = Sha256.init(.{});
    h.update(&[_]u8{TAG_PAIR_LEAF});
    feedU32(&h, @intCast(fp_cols.len));
    feedU32(&h, @intCast(fp2_cols.len));
    for (fp_cols) |col| feedFp(&h, col[pair_idx]);
    for (fp2_cols) |col| feedFp2(&h, col[pair_idx]);
    const twin = pair_idx + half_len;
    for (fp_cols) |col| feedFp(&h, col[twin]);
    for (fp2_cols) |col| feedFp2(&h, col[twin]);
    var out: Hash = undefined;
    h.final(&out);
    return out;
}

pub fn hashPairedFlatRows(
    fp_cols: usize,
    fp2_cols: usize,
    row_a_fp: []const Fp,
    row_a_fp2: []const Fp2,
    row_b_fp: []const Fp,
    row_b_fp2: []const Fp2,
) Hash {
    var h = Sha256.init(.{});
    h.update(&[_]u8{TAG_PAIR_LEAF});
    feedU32(&h, @intCast(fp_cols));
    feedU32(&h, @intCast(fp2_cols));
    for (row_a_fp) |v| feedFp(&h, v);
    for (row_a_fp2) |v| feedFp2(&h, v);
    for (row_b_fp) |v| feedFp(&h, v);
    for (row_b_fp2) |v| feedFp2(&h, v);
    var out: Hash = undefined;
    h.final(&out);
    return out;
}

fn hashInternal(left: Hash, right: Hash) Hash {
    var h = Sha256.init(.{});
    h.update(&[_]u8{TAG_MMCS_INTERNAL});
    h.update(&left);
    h.update(&right);
    var out: Hash = undefined;
    h.final(&out);
    return out;
}

fn hashInject(has_base: bool, base: Hash, table_idx: u32, leaf_hash: Hash) Hash {
    var h = Sha256.init(.{});
    h.update(&[_]u8{ TAG_MMCS_INJECT, @intFromBool(has_base) });
    feedU32(&h, table_idx);
    h.update(&base);
    h.update(&leaf_hash);
    var out: Hash = undefined;
    h.final(&out);
    return out;
}

inline fn pow2Usize(k: u6) usize {
    return @as(usize, 1) << @as(std.math.Log2Int(usize), @intCast(k));
}

fn levelOffset(k: u6) usize {
    return pow2Usize(k) - 1;
}

fn validateTableLens(eval_lens: []const usize) !u6 {
    if (eval_lens.len == 0) return error.EmptyMatrixSet;
    var max_half: usize = 0;
    for (eval_lens) |len| {
        if (len < 2 or !std.math.isPowerOfTwo(len)) return error.InvalidMatrixLength;
        const half = len >> 1;
        if (half > max_half) max_half = half;
    }
    return @intCast(@ctz(max_half));
}

pub const MultiMatrixTree = struct {
    max_k: u6,
    nodes: []Hash,
    eval_lens: []usize,

    pub fn deinit(self: *MultiMatrixTree, allocator: std.mem.Allocator) void {
        allocator.free(self.nodes);
        allocator.free(self.eval_lens);
    }

    pub fn root(self: *const MultiMatrixTree) Hash {
        return self.nodes[0];
    }

    pub fn build(allocator: std.mem.Allocator, matrices: []const MatrixInput) !MultiMatrixTree {
        if (matrices.len == 0) return error.EmptyMatrixSet;
        const lens = try allocator.alloc(usize, matrices.len);
        errdefer allocator.free(lens);
        for (matrices, 0..) |m, ti| {
            if (m.eval_len < 2 or !std.math.isPowerOfTwo(m.eval_len)) return error.InvalidMatrixLength;
            for (m.fp_cols) |c| if (c.len != m.eval_len) return error.InvalidMatrixColumnLen;
            for (m.fp2_cols) |c| if (c.len != m.eval_len) return error.InvalidMatrixColumnLen;
            lens[ti] = m.eval_len;
        }
        const max_k = try validateTableLens(lens);
        if (max_k >= @bitSizeOf(usize) - 2) return error.InvalidMatrixLength;
        const count_max = pow2Usize(max_k);
        const total_nodes = (count_max << 1) - 1;
        const nodes = try allocator.alloc(Hash, total_nodes);
        errdefer allocator.free(nodes);

        var step: usize = 0;
        while (step <= max_k) : (step += 1) {
            const k: u6 = @intCast(@as(usize, max_k) - step);
            const count = pow2Usize(k);
            const cur_slice = nodes[levelOffset(k) .. levelOffset(k) + count];
            var has_base = step > 0;
            if (has_base) {
                const child_k: u6 = k + 1;
                const child_slice = nodes[levelOffset(child_k) .. levelOffset(child_k) + (count << 1)];
                const IntCtx = struct { cur: []Hash, child: []const Hash };
                gl.parallelForRange(count, 2048, IntCtx{ .cur = cur_slice, .child = child_slice }, struct {
                    fn run(c: IntCtx, _: usize, start: usize, end: usize) void {
                        for (start..end) |pos| {
                            c.cur[pos] = hashInternal(c.child[pos << 1], c.child[(pos << 1) + 1]);
                        }
                    }
                }.run);
            } else {
                @memset(cur_slice, @as(Hash, @splat(0)));
            }
            for (matrices, 0..) |m, ti| {
                const k_t: u6 = @intCast(@ctz(m.eval_len >> 1));
                if (k_t != k) continue;
                const LeafCtx = struct {
                    cur: []Hash,
                    fp_cols: []const []const Fp,
                    fp2_cols: []const []const Fp2,
                    count: usize,
                    k: u6,
                    has_base: bool,
                    ti: u32,
                };
                gl.parallelForRange(count, 512, LeafCtx{
                    .cur = cur_slice,
                    .fp_cols = m.fp_cols,
                    .fp2_cols = m.fp2_cols,
                    .count = count,
                    .k = k,
                    .has_base = has_base,
                    .ti = @intCast(ti),
                }, struct {
                    fn run(c: LeafCtx, _: usize, start: usize, end: usize) void {
                        for (start..end) |pair_idx| {
                            const pos = bitRev(pair_idx, c.k);
                            const lh = hashMatrixPair(c.fp_cols, c.fp2_cols, pair_idx, c.count);
                            c.cur[pos] = hashInject(c.has_base, c.cur[pos], c.ti, lh);
                        }
                    }
                }.run);
                has_base = true;
            }
        }
        return .{ .max_k = max_k, .nodes = nodes, .eval_lens = lens };
    }

    pub fn openBatch(
        self: *const MultiMatrixTree,
        allocator: std.mem.Allocator,
        pair_indices_per_table: []const []const usize,
    ) !BatchMerkleProof {
        if (pair_indices_per_table.len != self.eval_lens.len) return error.InvalidQuerySet;
        var active = try initActivePositions(allocator, self.max_k, self.eval_lens, pair_indices_per_table);
        defer allocator.free(active);

        var siblings: std.ArrayListUnmanaged(Hash) = .empty;
        errdefer siblings.deinit(allocator);

        var parents = try allocator.alloc(usize, active.len);
        defer allocator.free(parents);

        var k: u6 = self.max_k;
        var cur_len = active.len;
        while (k > 0) : (k -= 1) {
            const lvl = self.nodes[levelOffset(k) .. levelOffset(k) + pow2Usize(k)];
            var i: usize = 0;
            var out_len: usize = 0;
            while (i < cur_len) {
                const pos = active[i];
                const sib = pos ^ 1;
                if ((pos & 1) == 0 and i + 1 < cur_len and active[i + 1] == sib) {
                    i += 2;
                } else {
                    try siblings.append(allocator, lvl[sib]);
                    i += 1;
                }
                parents[out_len] = pos >> 1;
                out_len += 1;
            }
            const next_k: u6 = k - 1;
            @memcpy(active[0..out_len], parents[0..out_len]);
            cur_len = out_len;
            try verifyTablesCoverActive(self.eval_lens, pair_indices_per_table, next_k, active[0..cur_len]);
        }
        return .{ .siblings = try siblings.toOwnedSlice(allocator) };
    }

    pub fn verifyBatch(
        allocator: std.mem.Allocator,
        expected_root: Hash,
        eval_lens: []const usize,
        pair_indices_per_table: []const []const usize,
        pair_hashes_per_table: []const []const Hash,
        proof: *const BatchMerkleProof,
    ) !void {
        const max_k = validateTableLens(eval_lens) catch return error.InvalidMerkleProof;
        if (pair_indices_per_table.len != eval_lens.len or pair_hashes_per_table.len != eval_lens.len) {
            return error.InvalidMerkleProof;
        }
        for (0..eval_lens.len) |ti| {
            if (pair_indices_per_table[ti].len != pair_hashes_per_table[ti].len) return error.InvalidMerkleProof;
        }

        const active = try initActiveNodes(allocator, max_k, eval_lens, pair_indices_per_table, pair_hashes_per_table);
        defer allocator.free(active);
        const parents = try allocator.alloc(ActiveNode, active.len);
        defer allocator.free(parents);

        var cur_len = active.len;
        var sib_cursor: usize = 0;
        var k: u6 = max_k;
        while (k > 0) : (k -= 1) {
            var i: usize = 0;
            var out_len: usize = 0;
            while (i < cur_len) {
                const pos = active[i].pos;
                const sib = pos ^ 1;
                var left: Hash = undefined;
                var right: Hash = undefined;
                if ((pos & 1) == 0 and i + 1 < cur_len and active[i + 1].pos == sib) {
                    left = active[i].hash;
                    right = active[i + 1].hash;
                    i += 2;
                } else {
                    if (sib_cursor >= proof.siblings.len) return error.InvalidMerkleProof;
                    const sib_h = proof.siblings[sib_cursor];
                    sib_cursor += 1;
                    if ((pos & 1) == 0) {
                        left = active[i].hash;
                        right = sib_h;
                    } else {
                        left = sib_h;
                        right = active[i].hash;
                    }
                    i += 1;
                }
                parents[out_len] = .{ .pos = pos >> 1, .hash = hashInternal(left, right) };
                out_len += 1;
            }
            const next_k: u6 = k - 1;
            @memcpy(active[0..out_len], parents[0..out_len]);
            cur_len = out_len;
            try injectLevelHashes(active[0..cur_len], eval_lens, pair_indices_per_table, pair_hashes_per_table, next_k);
        }
        if (cur_len != 1 or active[0].pos != 0 or sib_cursor != proof.siblings.len) return error.InvalidMerkleProof;
        if (!std.mem.eql(u8, &active[0].hash, &expected_root)) return error.InvalidMerkleProof;
    }
};

const ActiveNode = struct {
    pos: usize,
    hash: Hash,
};

fn validateStrictPairs(indices: []const usize, half_len: usize) !void {
    if (indices.len == 0) return error.InvalidMerkleProof;
    for (indices, 0..) |idx, i| {
        if (idx >= half_len) return error.InvalidMerkleProof;
        if (i > 0 and idx <= indices[i - 1]) return error.InvalidMerkleProof;
    }
}

fn findPos(nodes: []const ActiveNode, target: usize) ?usize {
    var lo: usize = 0;
    var hi: usize = nodes.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (nodes[mid].pos == target) return mid else if (nodes[mid].pos < target) lo = mid + 1 else hi = mid;
    }
    return null;
}

fn findUsize(arr: []const usize, target: usize) bool {
    var lo: usize = 0;
    var hi: usize = arr.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (arr[mid] == target) return true else if (arr[mid] < target) lo = mid + 1 else hi = mid;
    }
    return false;
}

fn initActivePositions(
    allocator: std.mem.Allocator,
    max_k: u6,
    eval_lens: []const usize,
    pair_indices_per_table: []const []const usize,
) ![]usize {
    const max_half = pow2Usize(max_k);
    var first_t: ?usize = null;
    for (eval_lens, 0..) |len, ti| {
        if ((len >> 1) == max_half) {
            try validateStrictPairs(pair_indices_per_table[ti], max_half);
            if (first_t == null) first_t = ti;
        }
    }
    const t0 = first_t orelse return error.InvalidQuerySet;
    const out = try allocator.alloc(usize, pair_indices_per_table[t0].len);
    errdefer allocator.free(out);
    for (pair_indices_per_table[t0], 0..) |p, i| out[i] = bitRev(p, max_k);
    std.mem.sort(usize, out, {}, std.sort.asc(usize));
    try verifyTablesCoverActive(eval_lens, pair_indices_per_table, max_k, out);
    return out;
}

fn verifyTablesCoverActive(
    eval_lens: []const usize,
    pair_indices_per_table: []const []const usize,
    k: u6,
    active_pos: []const usize,
) !void {
    const half_len = pow2Usize(k);
    for (eval_lens, 0..) |len, ti| {
        if ((len >> 1) != half_len) continue;
        try validateStrictPairs(pair_indices_per_table[ti], half_len);
        if (pair_indices_per_table[ti].len != active_pos.len) return error.InvalidMerkleProof;
        for (pair_indices_per_table[ti]) |p| {
            if (!findUsize(active_pos, bitRev(p, k))) return error.InvalidMerkleProof;
        }
    }
}

fn initActiveNodes(
    allocator: std.mem.Allocator,
    max_k: u6,
    eval_lens: []const usize,
    pair_indices_per_table: []const []const usize,
    pair_hashes_per_table: []const []const Hash,
) ![]ActiveNode {
    const max_half = pow2Usize(max_k);
    var first_t: ?usize = null;
    for (eval_lens, 0..) |len, ti| {
        if ((len >> 1) == max_half) {
            validateStrictPairs(pair_indices_per_table[ti], max_half) catch return error.InvalidMerkleProof;
            if (first_t == null) first_t = ti;
        }
    }
    const t0 = first_t orelse return error.InvalidMerkleProof;
    const nodes = try allocator.alloc(ActiveNode, pair_indices_per_table[t0].len);
    errdefer allocator.free(nodes);
    for (pair_indices_per_table[t0], 0..) |p, i| {
        nodes[i] = .{
            .pos = bitRev(p, max_k),
            .hash = hashInject(false, @splat(0), @intCast(t0), pair_hashes_per_table[t0][i]),
        };
    }
    std.mem.sort(ActiveNode, nodes, {}, struct {
        fn less(_: void, a: ActiveNode, b: ActiveNode) bool {
            return a.pos < b.pos;
        }
    }.less);
    for (eval_lens, 0..) |len, ti| {
        if ((len >> 1) != max_half or ti == t0) continue;
        if (pair_indices_per_table[ti].len != nodes.len) return error.InvalidMerkleProof;
        for (pair_indices_per_table[ti], 0..) |p, i| {
            const idx = findPos(nodes, bitRev(p, max_k)) orelse return error.InvalidMerkleProof;
            nodes[idx].hash = hashInject(true, nodes[idx].hash, @intCast(ti), pair_hashes_per_table[ti][i]);
        }
    }
    return nodes;
}

fn injectLevelHashes(
    nodes: []ActiveNode,
    eval_lens: []const usize,
    pair_indices_per_table: []const []const usize,
    pair_hashes_per_table: []const []const Hash,
    k: u6,
) !void {
    const half_len = pow2Usize(k);
    for (eval_lens, 0..) |len, ti| {
        if ((len >> 1) != half_len) continue;
        validateStrictPairs(pair_indices_per_table[ti], half_len) catch return error.InvalidMerkleProof;
        if (pair_indices_per_table[ti].len != nodes.len) return error.InvalidMerkleProof;
        for (pair_indices_per_table[ti], 0..) |p, i| {
            const idx = findPos(nodes, bitRev(p, k)) orelse return error.InvalidMerkleProof;
            nodes[idx].hash = hashInject(true, nodes[idx].hash, @intCast(ti), pair_hashes_per_table[ti][i]);
        }
    }
}

test "MultiMatrixTree commits mixed and equal heights and rejects tampering" {
    const alloc = std.testing.allocator;
    const M0: usize = 64;
    const M1: usize = 64;
    const M2: usize = 16;
    const M3: usize = 8;

    const c0_a = try alloc.alloc(Fp, M0);
    const c0_b = try alloc.alloc(Fp, M0);
    const c1 = try alloc.alloc(Fp2, M1);
    const c2 = try alloc.alloc(Fp, M2);
    const c3 = try alloc.alloc(Fp2, M3);
    defer {
        alloc.free(c0_a);
        alloc.free(c0_b);
        alloc.free(c1);
        alloc.free(c2);
        alloc.free(c3);
    }
    for (0..M0) |i| {
        c0_a[i] = Fp.init(i * 3 + 1);
        c0_b[i] = Fp.init(i * 7 + 5);
        c1[i] = Fp2.init(Fp.init(i + 11), Fp.init(i + 29));
    }
    for (0..M2) |i| c2[i] = Fp.init(i * 13 + 2);
    for (0..M3) |i| c3[i] = Fp2.init(Fp.init(i + 100), Fp.init(i + 200));

    const matrices = [_]MatrixInput{
        .{ .eval_len = M0, .fp_cols = &.{ c0_a, c0_b } },
        .{ .eval_len = M1, .fp2_cols = &.{c1} },
        .{ .eval_len = M2, .fp_cols = &.{c2} },
        .{ .eval_len = M3, .fp2_cols = &.{c3} },
    };
    var tree = try MultiMatrixTree.build(alloc, &matrices);
    defer tree.deinit(alloc);

    const p0 = [_]usize{ 1, 9, 17, 29 };
    const p2 = [_]usize{ 1, 5 };
    const p3 = [_]usize{1};
    const pairs = [_][]const usize{ &p0, &p0, &p2, &p3 };
    var proof = try tree.openBatch(alloc, &pairs);
    defer proof.deinit(alloc);

    var h0: [p0.len]Hash = undefined;
    var h1: [p0.len]Hash = undefined;
    var h2: [p2.len]Hash = undefined;
    var h3: [p3.len]Hash = undefined;
    for (p0, 0..) |pi, idx| {
        h0[idx] = hashMatrixPair(matrices[0].fp_cols, &.{}, pi, M0 / 2);
        h1[idx] = hashMatrixPair(&.{}, matrices[1].fp2_cols, pi, M1 / 2);
    }
    for (p2, 0..) |pi, idx| h2[idx] = hashMatrixPair(matrices[2].fp_cols, &.{}, pi, M2 / 2);
    for (p3, 0..) |pi, idx| h3[idx] = hashMatrixPair(&.{}, matrices[3].fp2_cols, pi, M3 / 2);

    const lens = [_]usize{ M0, M1, M2, M3 };
    const leaf_hashes = [_][]const Hash{ &h0, &h1, &h2, &h3 };
    try MultiMatrixTree.verifyBatch(alloc, tree.root(), &lens, &pairs, &leaf_hashes, &proof);

    // Tamper small table hash
    var h2_bad = h2;
    h2_bad[0][0] ^= 1;
    const leaf_bad = [_][]const Hash{ &h0, &h1, &h2_bad, &h3 };
    try std.testing.expectError(
        error.InvalidMerkleProof,
        MultiMatrixTree.verifyBatch(alloc, tree.root(), &lens, &pairs, &leaf_bad, &proof),
    );

    // Missing query coverage on equal-height table
    const p1_short = [_]usize{ 1, 5, 17 };
    const pairs_short = [_][]const usize{ &p0, &p1_short, &p2, &p3 };
    const hashes_short = [_][]const Hash{ &h0, h1[0..3], &h2, &h3 };
    try std.testing.expectError(
        error.InvalidMerkleProof,
        MultiMatrixTree.verifyBatch(alloc, tree.root(), &lens, &pairs_short, &hashes_short, &proof),
    );

    // Trailing sibling tampering
    const ext_sibs = try alloc.alloc(Hash, proof.siblings.len + 1);
    defer alloc.free(ext_sibs);
    @memcpy(ext_sibs[0..proof.siblings.len], proof.siblings);
    ext_sibs[proof.siblings.len] = @splat(0xAA);
    const bad_proof = BatchMerkleProof{ .siblings = ext_sibs };
    try std.testing.expectError(
        error.InvalidMerkleProof,
        MultiMatrixTree.verifyBatch(alloc, tree.root(), &lens, &pairs, &leaf_hashes, &bad_proof),
    );

    // Oversized column rejection (exact length required)
    const oversized_col = try alloc.alloc(Fp, M2 + 4);
    defer alloc.free(oversized_col);
    @memset(oversized_col, Fp.ONE);
    try std.testing.expectError(
        error.InvalidMatrixColumnLen,
        MultiMatrixTree.build(alloc, &[_]MatrixInput{.{ .eval_len = M2, .fp_cols = &.{oversized_col} }}),
    );
}
