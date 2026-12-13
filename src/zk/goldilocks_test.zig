const std = @import("std");
const gl = @import("goldilocks.zig");

const MODULUS = gl.MODULUS;
const EPSILON = gl.EPSILON;
const GENERATOR = gl.GENERATOR;
const TWO_ADIC_ROOT_OF_UNITY = gl.TWO_ADIC_ROOT_OF_UNITY;
const Fp = gl.Fp;
const Fp2 = gl.Fp2;
const Hash = gl.Hash;
const MerkleTree = gl.MerkleTree;
const Transcript = gl.Transcript;

test "goldilocks prime identity and 128-bit reduction" {
    const two_pow_64: u128 = @as(u128, 1) << 64;
    try std.testing.expectEqual(EPSILON, Fp.fromU128(two_pow_64).val);
    const two_pow_96: u128 = @as(u128, 1) << 96;
    try std.testing.expectEqual(MODULUS - 1, Fp.fromU128(two_pow_96).val);

    const edge_cases = [_]u128{
        0,                     1,                         MODULUS - 1,    MODULUS,    MODULUS + 1,    std.math.maxInt(u64),
        two_pow_64,            two_pow_64 + EPSILON,      two_pow_96 - 1, two_pow_96, two_pow_96 + 1, @as(u128, MODULUS - 1) * @as(u128, MODULUS - 1),
        std.math.maxInt(u128), std.math.maxInt(u128) - 1,
    };
    for (edge_cases) |x| {
        const expected: u64 = @intCast(x % @as(u128, MODULUS));
        try std.testing.expectEqual(expected, Fp.fromU128(x).val);
    }
}

test "goldilocks root of unity order and field inversion" {
    const root = Fp.init(TWO_ADIC_ROOT_OF_UNITY);
    try std.testing.expectEqual(MODULUS - 1, Fp.pow(root, @as(u64, 1) << 31).val);
    try std.testing.expectEqual(@as(u64, 1), Fp.pow(root, @as(u64, 1) << 32).val);
    try std.testing.expectEqual(@as(u64, 0), Fp.inv(Fp.ZERO).val);
    try std.testing.expectError(error.DivisionByZero, Fp.div(Fp.ONE, Fp.ZERO));

    for ([_]u64{ 1, 2, 7, 42, 0x123456789ABCDEF0, MODULUS - 2, MODULUS - 1 }) |s| {
        const elem = Fp.init(s);
        try std.testing.expect(Fp.eql(Fp.mul(elem, Fp.inv(elem)), Fp.ONE));
    }
}

test "quadratic extension Fp2 arithmetic, batchInv, pow, and coset LDE" {
    const allocator = std.testing.allocator;
    const a = Fp2.init(Fp.init(19), Fp.init(37));
    const b = Fp2.init(Fp.init(101), Fp.init(MODULUS - 13));

    try std.testing.expect(Fp2.eql(Fp2.sub(Fp2.add(a, b), b), a));
    try std.testing.expect(Fp2.eql(Fp2.mul(a, Fp2.inv(a)), Fp2.ONE));
    try std.testing.expect(Fp2.eql(Fp2.sqr(a), Fp2.mul(a, a)));
    try std.testing.expect(Fp2.eql(Fp2.pow(a, 5), a.mul(a).mul(a).mul(a).mul(a)));
    try std.testing.expect(Fp2.eql(try Fp2.div(a, b), a.mul(b.inv())));
    try std.testing.expectError(error.DivisionByZero, Fp2.div(a, Fp2.ZERO));

    const vals = [_]Fp2{ a, b, a.add(b), Fp2.init(Fp.init(777), Fp.init(888)) };
    const invs = try Fp2.batchInv(allocator, &vals);
    defer allocator.free(invs);
    for (vals, invs) |v, iv| try std.testing.expect(v.mul(iv).eql(Fp2.ONE));

    var base_coeffs = [_]Fp{ Fp.init(3), Fp.init(14), Fp.init(15), Fp.init(92) };
    const fp2_coeffs = [_]Fp2{ Fp2.fromFp(base_coeffs[0]), Fp2.fromFp(base_coeffs[1]), Fp2.fromFp(base_coeffs[2]), Fp2.fromFp(base_coeffs[3]) };
    try std.testing.expect(gl.evalBasePolyAtFp2(&base_coeffs, a).eql(gl.evalExtPolyAtFp2(&fp2_coeffs, a)));

    var ext_evals = [_]Fp2{ a, b, a.add(b), a.sub(b) };
    const orig_ext = ext_evals;
    gl.nttInPlaceFp2(&ext_evals);
    const lde_ext = try gl.extendCosetLdeFp2(allocator, &ext_evals, 4, Fp.init(GENERATOR));
    defer allocator.free(lde_ext);
    try std.testing.expectEqual(@as(usize, 16), lde_ext.len);
    gl.inttInPlaceFp2(&ext_evals);
    for (orig_ext, ext_evals) |e, g| try std.testing.expect(e.eql(g));
}

test "ntt and intt roundtrip and coset lde evaluation" {
    const allocator = std.testing.allocator;
    const coeffs = [_]Fp{
        Fp.init(3),  Fp.init(14), Fp.init(15), Fp.init(92),
        Fp.init(65), Fp.init(35), Fp.init(89), Fp.init(79),
    };
    var evals = coeffs;
    gl.nttInPlace(&evals);

    const omega = gl.getRootOfUnity(3);
    var x = Fp.ONE;
    for (0..coeffs.len) |i| {
        try std.testing.expect(Fp.eql(evals[i], gl.evalPolyAt(&coeffs, x)));
        x = Fp.mul(x, omega);
    }

    const shift = Fp.init(GENERATOR);
    const lde = try gl.extendCosetLde(allocator, &evals, 4, shift);
    defer allocator.free(lde);
    const omega_lde = gl.getRootOfUnity(5);
    var coset_x = shift;
    for (0..lde.len) |i| {
        try std.testing.expect(Fp.eql(lde[i], gl.evalPolyAt(&coeffs, coset_x)));
        coset_x = Fp.mul(coset_x, omega_lde);
    }
    gl.inttInPlace(&evals);
    for (coeffs, 0..) |c, i| try std.testing.expect(Fp.eql(c, evals[i]));
}

test "merkle tree commitments, paired/grouped trees, and transcript PoW" {
    const allocator = std.testing.allocator;
    const col0 = [_]Fp{ Fp.init(10), Fp.init(20), Fp.init(30), Fp.init(40) };
    const col1 = [_]Fp{ Fp.init(11), Fp.init(21), Fp.init(31), Fp.init(41) };
    const cols = [_][]const Fp{ &col0, &col1 };

    var tree = try MerkleTree.buildFromRowSlices(allocator, &cols, 4);
    defer tree.deinit(allocator);
    for (0..4) |idx| {
        var proof = try tree.open(allocator, idx);
        defer proof.deinit(allocator);
        try std.testing.expectEqualSlices(u8, &MerkleTree.hashRow(&cols, idx), &proof.leaf_hash);
        try std.testing.expect(MerkleTree.verifyProof(tree.root(), proof));
    }

    var paired = try MerkleTree.buildPairedFromRowSlices(allocator, &cols, 4);
    defer paired.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), paired.leaf_count);
    var p_proof = try paired.open(allocator, 1);
    defer p_proof.deinit(allocator);
    const rx = [_]Fp{ col0[1], col1[1] };
    const rnx = [_]Fp{ col0[3], col1[3] };
    try std.testing.expectEqualSlices(u8, &MerkleTree.hashPairedRows(&rx, &rnx), &p_proof.leaf_hash);
    try std.testing.expect(MerkleTree.verifyProof(paired.root(), p_proof));

    const fp2_slice = [_]Fp2{
        Fp2.init(Fp.init(1), Fp.init(2)), Fp2.init(Fp.init(3), Fp.init(4)),
        Fp2.init(Fp.init(5), Fp.init(6)), Fp2.init(Fp.init(7), Fp.init(8)),
    };
    var g_tree = try MerkleTree.buildGroupedFromFp2Slice(allocator, &fp2_slice, 2);
    defer g_tree.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), g_tree.leaf_count);

    var big_col: [32]Fp = undefined;
    for (0..32) |i| big_col[i] = Fp.init(100 + i);
    var big_tree = try MerkleTree.buildFromRowSlices(allocator, &[_][]const Fp{&big_col}, 32);
    defer big_tree.deinit(allocator);
    const q_idxs = [_]usize{ 29, 3, 29, 0, 17, 16 };
    var q_hashes: [q_idxs.len]Hash = undefined;
    for (q_idxs, 0..) |qi, k| q_hashes[k] = MerkleTree.hashRow(&[_][]const Fp{&big_col}, qi);
    var bp = try big_tree.openBatch(allocator, &q_idxs);
    defer bp.deinit(allocator);
    try std.testing.expect(MerkleTree.verifyBatch(allocator, big_tree.root(), 32, &q_idxs, &q_hashes, bp));
    q_hashes[0][0] ^= 1;
    try std.testing.expect(!MerkleTree.verifyBatch(allocator, big_tree.root(), 32, &q_idxs, &q_hashes, bp));

    var p2_tree = try MerkleTree.buildPairedFromFp2Slices(allocator, &[_][]const Fp2{&fp2_slice}, 4);
    defer p2_tree.deinit(allocator);
    const p2_h = [_]Hash{MerkleTree.hashPairedRowsFp2(&[_]Fp2{fp2_slice[1]}, &[_]Fp2{fp2_slice[3]})};
    var p2_bp = try p2_tree.openBatch(allocator, &[_]usize{1});
    defer p2_bp.deinit(allocator);
    try std.testing.expect(MerkleTree.verifyBatch(allocator, p2_tree.root(), 2, &[_]usize{1}, &p2_h, p2_bp));

    var t1 = Transcript.init("ZYGOS-TEST-DOMAIN");
    var t2 = Transcript.init("ZYGOS-TEST-DOMAIN");
    t1.appendFp2(fp2_slice[0]);
    t2.appendFp2(fp2_slice[0]);
    const nonce = t1.grindPow(8);
    try std.testing.expect(t2.verifyPow(nonce, 8));
    try std.testing.expect(t1.challengeFp2().eql(t2.challengeFp2()));

    // Parallel PoW (>= 12 bits) deterministic lowest nonce check
    var t3 = Transcript.init("ZYGOS-POW12");
    var t4 = Transcript.init("ZYGOS-POW12");
    const n12 = t3.grindPow(12);
    try std.testing.expect(t4.verifyPow(n12, 12));
    var earlier: u64 = 0;
    while (earlier < n12) : (earlier += 1) {
        var check = Transcript.init("ZYGOS-POW12");
        try std.testing.expect(!check.verifyPow(earlier, 12));
    }

    // Invalid group size error should not leak allocated nodes
    try std.testing.expectError(error.InvalidGroupSize, MerkleTree.buildGroupedFromFp2Slice(allocator, &fp2_slice, 5));

    // Root of unity up to TWO_ADICITY = 32 (log_n = 32 fits in u6 without u5 truncation)
    const w32 = gl.getRootOfUnity(32);
    try std.testing.expectEqual(@as(u64, TWO_ADIC_ROOT_OF_UNITY), w32.val);
    try std.testing.expect(Fp.eql(Fp.ONE, Fp.pow(w32, @as(u64, 1) << 32)));
    try std.testing.expect(!Fp.eql(Fp.ONE, Fp.pow(w32, @as(u64, 1) << 31)));

    // Scratchpad LDE matches allocating extendCosetLde bit-for-bit
    const scratch_evals = [_]Fp{
        Fp.init(1), Fp.init(2), Fp.init(3), Fp.init(4),
        Fp.init(5), Fp.init(6), Fp.init(7), Fp.init(8),
    };
    var scratch: [8]Fp = undefined;
    var out_lde: [32]Fp = undefined;
    try gl.extendCosetLdeInto(&scratch_evals, 4, Fp.init(GENERATOR), &scratch, &out_lde);
    const ref_lde = try gl.extendCosetLde(allocator, &scratch_evals, 4, Fp.init(GENERATOR));
    defer allocator.free(ref_lde);
    try std.testing.expectEqualSlices(Fp, ref_lde, &out_lde);

    // Parallel Merkle tree (4096 leaves -> triggers parallel leaf & internal hashing)
    const big4k = try allocator.alloc(Fp, 4096);
    defer allocator.free(big4k);
    for (big4k, 0..) |*v, idx| v.* = Fp.init(idx * 13 + 7);
    var mt4k = try MerkleTree.buildFromFieldSlice(allocator, big4k);
    defer mt4k.deinit(allocator);
    var p4k = try mt4k.open(allocator, 3141);
    defer p4k.deinit(allocator);
    try std.testing.expect(MerkleTree.verifyProof(mt4k.root(), p4k));

    // Parallel large Fp2 NTT / INTT equivalence vs sequential at N=8192
    const seq8k = try allocator.alloc(Fp2, 8192);
    defer allocator.free(seq8k);
    const par8k = try allocator.alloc(Fp2, 8192);
    defer allocator.free(par8k);
    for (0..8192) |i| {
        const v = Fp2.init(Fp.init(i * 17 + 3), Fp.init(i * 31 + 9));
        seq8k[i] = v;
        par8k[i] = v;
    }
    gl.nttInPlaceFp2(seq8k);
    gl.nttInPlaceFp2Parallel(par8k);
    for (seq8k, par8k) |s, p| try std.testing.expect(s.eql(p));
    gl.inttInPlaceFp2(seq8k);
    gl.inttInPlaceFp2Parallel(par8k);
    for (0..8192) |i| {
        const orig = Fp2.init(Fp.init(i * 17 + 3), Fp.init(i * 31 + 9));
        try std.testing.expect(seq8k[i].eql(orig));
        try std.testing.expect(par8k[i].eql(orig));
    }

    // SIMD 4-lane arithmetic and parallel Fp LDE extension equivalence (cols.len = 1 < workers)
    var prng = std.Random.DefaultPrng.init(0x51D601D10C544444);
    const rng = prng.random();
    const edge_vals = [_]u64{ 0, 1, EPSILON, MODULUS - 1, MODULUS, MODULUS + 1, std.math.maxInt(u64) };
    for (0..256) |round| {
        var va: [4]u64 = undefined;
        var vb: [4]u64 = undefined;
        for (0..4) |lane| {
            va[lane] = if (round < 8) edge_vals[(round + lane) % edge_vals.len] else rng.int(u64);
            vb[lane] = if (round < 8) edge_vals[(round * 3 + lane) % edge_vals.len] else rng.int(u64);
        }
        const sum_v: [4]u64 = gl.addVec4(va, vb);
        const sub_v: [4]u64 = gl.subVec4(va, vb);
        const mul_v: [4]u64 = gl.mulVec4(va, vb);
        for (0..4) |lane| {
            const sa = Fp{ .val = va[lane] };
            const sb = Fp{ .val = vb[lane] };
            try std.testing.expectEqual(Fp.add(sa, sb).val, sum_v[lane]);
            try std.testing.expectEqual(Fp.sub(sa, sb).val, sub_v[lane]);
            const prod_mod: u64 = @intCast((@as(u128, va[lane]) * @as(u128, vb[lane])) % @as(u128, MODULUS));
            try std.testing.expectEqual(prod_mod, mul_v[lane]);
        }
    }

    const col_src = try allocator.alloc(Fp, 1024);
    defer allocator.free(col_src);
    for (col_src, 0..) |*v, i| v.* = Fp.init(i * 41 + 19);
    const seq_ext = try gl.extendCosetLde(allocator, col_src, 16, Fp.init(GENERATOR));
    defer allocator.free(seq_ext);
    var par_out: [1][]Fp = undefined;
    try gl.extendColsParallel(Fp, allocator, &[_][]const Fp{col_src}, &par_out, 16, Fp.init(GENERATOR));
    defer allocator.free(par_out[0]);
    try std.testing.expectEqualSlices(Fp, seq_ext, par_out[0]);

    var ood_curr: [2]Fp2 = undefined;
    var ood_next_bad: [2]Fp2 = undefined;
    const ood_cols = [_][]const Fp{col_src};
    try std.testing.expectError(
        error.InvalidBufferSize,
        gl.evalColsOodParallel(Fp, allocator, &ood_cols, 1024, Fp2.ONE, Fp2.ONE, &ood_curr, null),
    );
    try std.testing.expectError(
        error.InvalidBufferSize,
        gl.evalColsOodParallel(Fp, allocator, &ood_cols, 1024, Fp2.ONE, Fp2.ONE, ood_curr[0..1], &ood_next_bad),
    );
}
