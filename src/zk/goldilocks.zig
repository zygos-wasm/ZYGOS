const std = @import("std");
const mt_mod = @import("merkle_transcript.zig");

pub const parallelForRange = mt_mod.parallelForRange;
pub const optimalWorkers = mt_mod.optimalWorkers;
pub const MAX_PAR_WORKERS = mt_mod.MAX_PAR_WORKERS;

pub const MODULUS: u64 = 0xFFFFFFFF00000001;
pub const EPSILON: u64 = 0xFFFFFFFF;
pub const GENERATOR: u64 = 7;
pub const TWO_ADICITY: u32 = 32;
pub const TWO_ADIC_ROOT_OF_UNITY: u64 = 1753635133440165772;

pub const Fp = struct {
    val: u64,

    pub const ZERO = Fp{ .val = 0 };
    pub const ONE = Fp{ .val = 1 };

    pub fn init(v: u64) Fp {
        return .{ .val = if (v >= MODULUS) v - MODULUS else v };
    }

    pub fn fromU128(x: u128) Fp {
        const x_lo: u64 = @truncate(x);
        const x_mid: u64 = @as(u32, @truncate(x >> 64));
        const x_hi: u64 = @as(u32, @truncate(x >> 96));

        const sub_res = @subWithOverflow(x_lo, x_hi);
        const t1: u64 = if (sub_res[1] != 0) sub_res[0] - EPSILON else sub_res[0];

        const t2: u64 = (x_mid << 32) - x_mid;
        const add_res = @addWithOverflow(t1, t2);
        const t3: u64 = if (add_res[1] != 0) add_res[0] + EPSILON else add_res[0];

        return .{ .val = if (t3 >= MODULUS) t3 - MODULUS else t3 };
    }

    pub fn add(a: Fp, b: Fp) Fp {
        const a_c = if (a.val >= MODULUS) a.val - MODULUS else a.val;
        const b_c = if (b.val >= MODULUS) b.val - MODULUS else b.val;
        const rhs = MODULUS - b_c;
        return .{ .val = if (a_c >= rhs) a_c - rhs else a_c + b_c };
    }

    pub fn sub(a: Fp, b: Fp) Fp {
        const a_c = if (a.val >= MODULUS) a.val - MODULUS else a.val;
        const b_c = if (b.val >= MODULUS) b.val - MODULUS else b.val;
        return .{ .val = if (a_c >= b_c) a_c - b_c else (MODULUS - b_c) + a_c };
    }

    pub fn neg(a: Fp) Fp {
        const a_c = if (a.val >= MODULUS) a.val - MODULUS else a.val;
        return .{ .val = if (a_c == 0) 0 else MODULUS - a_c };
    }

    pub fn mul(a: Fp, b: Fp) Fp {
        return fromU128(@as(u128, a.val) * @as(u128, b.val));
    }

    pub fn mulFp(a: Fp, b: Fp) Fp {
        return mul(a, b);
    }

    pub fn sqr(a: Fp) Fp {
        return mul(a, a);
    }

    pub fn pow(base: Fp, exp: u64) Fp {
        var result = ONE;
        var b = init(base.val);
        var e = exp;
        while (e > 0) : (e >>= 1) {
            if ((e & 1) == 1) result = mul(result, b);
            b = sqr(b);
        }
        return result;
    }

    pub fn inv(a: Fp) Fp {
        const a_c = init(a.val);
        if (a_c.val == 0) return ZERO;
        return pow(a_c, MODULUS - 2);
    }

    pub fn div(a: Fp, b: Fp) error{DivisionByZero}!Fp {
        const b_c = init(b.val);
        if (b_c.val == 0) return error.DivisionByZero;
        return mul(a, inv(b_c));
    }

    pub fn eql(a: Fp, b: Fp) bool {
        return init(a.val).val == init(b.val).val;
    }
};

pub const Fp2 = struct {
    c0: Fp,
    c1: Fp,

    pub const ZERO = Fp2{ .c0 = Fp.ZERO, .c1 = Fp.ZERO };
    pub const ONE = Fp2{ .c0 = Fp.ONE, .c1 = Fp.ZERO };

    pub fn init(c0: Fp, c1: Fp) Fp2 {
        return .{ .c0 = c0, .c1 = c1 };
    }

    pub fn fromFp(x: Fp) Fp2 {
        return .{ .c0 = x, .c1 = Fp.ZERO };
    }

    pub fn add(a: Fp2, b: Fp2) Fp2 {
        return .{ .c0 = Fp.add(a.c0, b.c0), .c1 = Fp.add(a.c1, b.c1) };
    }

    pub fn sub(a: Fp2, b: Fp2) Fp2 {
        return .{ .c0 = Fp.sub(a.c0, b.c0), .c1 = Fp.sub(a.c1, b.c1) };
    }

    pub fn neg(a: Fp2) Fp2 {
        return .{ .c0 = Fp.neg(a.c0), .c1 = Fp.neg(a.c1) };
    }

    pub fn addFp(a: Fp2, b: Fp) Fp2 {
        return .{ .c0 = Fp.add(a.c0, b), .c1 = a.c1 };
    }

    pub fn subFp(a: Fp2, b: Fp) Fp2 {
        return .{ .c0 = Fp.sub(a.c0, b), .c1 = a.c1 };
    }

    pub fn mulFp(a: Fp2, b: Fp) Fp2 {
        return .{ .c0 = Fp.mul(a.c0, b), .c1 = Fp.mul(a.c1, b) };
    }

    pub fn mul(a: Fp2, b: Fp2) Fp2 {
        const a0b0 = Fp.mul(a.c0, b.c0);
        const a1b1 = Fp.mul(a.c1, b.c1);
        const w_a1b1 = Fp.mul(Fp.init(GENERATOR), a1b1);
        return .{
            .c0 = Fp.add(a0b0, w_a1b1),
            .c1 = Fp.add(Fp.mul(a.c0, b.c1), Fp.mul(a.c1, b.c0)),
        };
    }

    pub fn sqr(a: Fp2) Fp2 {
        const a0_2 = Fp.sqr(a.c0);
        const a1_2 = Fp.sqr(a.c1);
        const two_a0a1 = Fp.mul(a.c0, a.c1);
        return .{
            .c0 = Fp.add(a0_2, Fp.mul(Fp.init(GENERATOR), a1_2)),
            .c1 = Fp.add(two_a0a1, two_a0a1),
        };
    }

    pub fn pow(base: Fp2, exp: u64) Fp2 {
        var result = ONE;
        var b = base;
        var e = exp;
        while (e > 0) : (e >>= 1) {
            if ((e & 1) == 1) result = mul(result, b);
            b = sqr(b);
        }
        return result;
    }

    pub fn inv(a: Fp2) Fp2 {
        if (Fp.eql(a.c0, Fp.ZERO) and Fp.eql(a.c1, Fp.ZERO)) return ZERO;
        const t0 = Fp.sqr(a.c0);
        const t1 = Fp.mul(Fp.init(GENERATOR), Fp.sqr(a.c1));
        const norm_inv = Fp.inv(Fp.sub(t0, t1));
        return .{
            .c0 = Fp.mul(a.c0, norm_inv),
            .c1 = Fp.mul(Fp.neg(a.c1), norm_inv),
        };
    }

    pub fn div(a: Fp2, b: Fp2) error{DivisionByZero}!Fp2 {
        if (b.eql(ZERO)) return error.DivisionByZero;
        return mul(a, inv(b));
    }

    pub fn batchInvInto(inputs: []const Fp2, out: []Fp2) !void {
        if (out.len != inputs.len) return error.InvalidBufferSize;
        if (inputs.len == 0) return;

        var acc = ONE;
        for (inputs, 0..) |v, i| {
            if (v.eql(ZERO)) return error.DivisionByZero;
            out[i] = acc;
            acc = mul(acc, v);
        }
        var inv_acc = inv(acc);
        var i = inputs.len;
        while (i > 0) {
            i -= 1;
            const prev_acc = out[i];
            out[i] = mul(inv_acc, prev_acc);
            inv_acc = mul(inv_acc, inputs[i]);
        }
    }

    pub fn batchInv(allocator: std.mem.Allocator, inputs: []const Fp2) ![]Fp2 {
        const out = try allocator.alloc(Fp2, inputs.len);
        errdefer allocator.free(out);
        try batchInvInto(inputs, out);
        return out;
    }

    pub fn eql(a: Fp2, b: Fp2) bool {
        return Fp.eql(a.c0, b.c0) and Fp.eql(a.c1, b.c1);
    }
};

pub fn getRootOfUnity(log_n: u6) Fp {
    std.debug.assert(log_n <= TWO_ADICITY);
    var root = Fp.init(TWO_ADIC_ROOT_OF_UNITY);
    const squarings: u32 = TWO_ADICITY - @as(u32, log_n);
    var i: u32 = 0;
    while (i < squarings) : (i += 1) {
        root = Fp.sqr(root);
    }
    return root;
}

pub const V4U64 = @Vector(4, u64);
const V4U128 = @Vector(4, u128);
const MOD_V4: V4U64 = @splat(MODULUS);
const EPS_V4: V4U64 = @splat(EPSILON);
const SHIFT32_V4: @Vector(4, u6) = @splat(32);

pub inline fn fromU128Vec4(x: V4U128) V4U64 {
    const x_lo: V4U64 = @truncate(x);
    const x_mid: V4U64 = @as(@Vector(4, u32), @truncate(x >> @splat(64)));
    const x_hi: V4U64 = @as(@Vector(4, u32), @truncate(x >> @splat(96)));

    const sub_wrap = x_lo -% x_hi;
    const t1 = @select(u64, x_lo < x_hi, sub_wrap -% EPS_V4, sub_wrap);

    const t2 = (x_mid << SHIFT32_V4) -% x_mid;
    const sum_wrap = t1 +% t2;
    const t3 = @select(u64, sum_wrap < t1, sum_wrap +% EPS_V4, sum_wrap);

    return @select(u64, t3 >= MOD_V4, t3 -% MOD_V4, t3);
}

pub inline fn addVec4(a: V4U64, b: V4U64) V4U64 {
    const ac = @select(u64, a >= MOD_V4, a -% MOD_V4, a);
    const bc = @select(u64, b >= MOD_V4, b -% MOD_V4, b);
    const rhs = MOD_V4 -% bc;
    return @select(u64, ac >= rhs, ac -% rhs, ac +% bc);
}

pub inline fn subVec4(a: V4U64, b: V4U64) V4U64 {
    const ac = @select(u64, a >= MOD_V4, a -% MOD_V4, a);
    const bc = @select(u64, b >= MOD_V4, b -% MOD_V4, b);
    return @select(u64, ac >= bc, ac -% bc, (MOD_V4 -% bc) +% ac);
}

pub inline fn mulVec4(a: V4U64, b: V4U64) V4U64 {
    return fromU128Vec4(@as(V4U128, a) * @as(V4U128, b));
}

inline fn nttButterflyRange(comptime T: type, values: []T, k: usize, half: usize, j_start: usize, j_end: usize, w_init: Fp, w_m: Fp) void {
    var w = w_init;
    var j = j_start;
    if (j_end - j_start >= 4) {
        const w0 = w;
        const w1 = Fp.mul(w0, w_m);
        const w2 = Fp.mul(w1, w_m);
        const w3 = Fp.mul(w2, w_m);
        const w_m2 = Fp.mul(w_m, w_m);
        const w_step = Fp.mul(w_m2, w_m2);
        var w_vec: V4U64 = .{ w0.val, w1.val, w2.val, w3.val };
        const w_step_v: V4U64 = @splat(w_step.val);
        while (j + 4 <= j_end) : (j += 4) {
            if (T == Fp) {
                const u_slice = values[k + j ..][0..4];
                const x_slice = values[k + j + half ..][0..4];
                const u_v: V4U64 = .{ u_slice[0].val, u_slice[1].val, u_slice[2].val, u_slice[3].val };
                const x_v: V4U64 = .{ x_slice[0].val, x_slice[1].val, x_slice[2].val, x_slice[3].val };
                const v_v = mulVec4(x_v, w_vec);
                const sum_arr: [4]u64 = addVec4(u_v, v_v);
                const diff_arr: [4]u64 = subVec4(u_v, v_v);
                inline for (0..4) |lane| {
                    u_slice[lane].val = sum_arr[lane];
                    x_slice[lane].val = diff_arr[lane];
                }
            } else {
                const u_slice = values[k + j ..][0..4];
                const x_slice = values[k + j + half ..][0..4];
                const u_c0: V4U64 = .{ u_slice[0].c0.val, u_slice[1].c0.val, u_slice[2].c0.val, u_slice[3].c0.val };
                const u_c1: V4U64 = .{ u_slice[0].c1.val, u_slice[1].c1.val, u_slice[2].c1.val, u_slice[3].c1.val };
                const x_c0: V4U64 = .{ x_slice[0].c0.val, x_slice[1].c0.val, x_slice[2].c0.val, x_slice[3].c0.val };
                const x_c1: V4U64 = .{ x_slice[0].c1.val, x_slice[1].c1.val, x_slice[2].c1.val, x_slice[3].c1.val };
                const v_c0 = mulVec4(x_c0, w_vec);
                const v_c1 = mulVec4(x_c1, w_vec);
                const s0: [4]u64 = addVec4(u_c0, v_c0);
                const s1: [4]u64 = addVec4(u_c1, v_c1);
                const d0: [4]u64 = subVec4(u_c0, v_c0);
                const d1: [4]u64 = subVec4(u_c1, v_c1);
                inline for (0..4) |lane| {
                    u_slice[lane] = .{ .c0 = .{ .val = s0[lane] }, .c1 = .{ .val = s1[lane] } };
                    x_slice[lane] = .{ .c0 = .{ .val = d0[lane] }, .c1 = .{ .val = d1[lane] } };
                }
            }
            w_vec = mulVec4(w_vec, w_step_v);
        }
        w = Fp{ .val = w_vec[0] };
    }
    while (j < j_end) : (j += 1) {
        const u = values[k + j];
        const v = T.mulFp(values[k + j + half], w);
        values[k + j] = T.add(u, v);
        values[k + j + half] = T.sub(u, v);
        w = Fp.mul(w, w_m);
    }
}

fn nttCore(comptime T: type, values: []T, inverse: bool) void {
    const n = values.len;
    if (n <= 1) return;
    std.debug.assert(std.math.isPowerOfTwo(n));
    const log_n: u6 = @intCast(@ctz(n));
    std.debug.assert(log_n <= TWO_ADICITY and log_n < @bitSizeOf(usize));
    const ShiftInt = std.math.Log2Int(usize);
    const shift: ShiftInt = @intCast(@bitSizeOf(usize) - @as(usize, log_n));

    for (0..n) |i| {
        const rev = @bitReverse(i) >> shift;
        if (i < rev) std.mem.swap(T, &values[i], &values[rev]);
    }

    var s: u6 = 1;
    while (s <= log_n) : (s += 1) {
        const m: usize = @as(usize, 1) << @as(ShiftInt, @intCast(s));
        const half: usize = m >> 1;
        const root = getRootOfUnity(s);
        const w_m = if (inverse) Fp.inv(root) else root;

        var k: usize = 0;
        while (k < n) : (k += m) {
            nttButterflyRange(T, values, k, half, 0, half, Fp.ONE, w_m);
        }
        if (s == log_n) break;
    }

    if (inverse) {
        const n_inv = Fp.inv(Fp.init(@intCast(n)));
        for (values) |*v| v.* = T.mulFp(v.*, n_inv);
    }
}

pub fn nttInPlace(values: []Fp) void {
    nttCore(Fp, values, false);
}

pub fn inttInPlace(values: []Fp) void {
    nttCore(Fp, values, true);
}

pub fn nttInPlaceFp2(values: []Fp2) void {
    nttCore(Fp2, values, false);
}

pub fn inttInPlaceFp2(values: []Fp2) void {
    nttCore(Fp2, values, true);
}

fn nttCoreParallel(comptime T: type, values: []T, inverse: bool) void {
    const n = values.len;
    const workers = optimalWorkers(n, 1024);
    if (n < 4096 or workers <= 1) {
        nttCore(T, values, inverse);
        return;
    }
    std.debug.assert(std.math.isPowerOfTwo(n));
    const log_n: u6 = @intCast(@ctz(n));
    std.debug.assert(log_n <= TWO_ADICITY and log_n < @bitSizeOf(usize));
    const ShiftInt = std.math.Log2Int(usize);
    const shift: ShiftInt = @intCast(@bitSizeOf(usize) - @as(usize, log_n));

    const RevCtx = struct { values: []T, shift: ShiftInt };
    parallelForRange(n, 1024, RevCtx{ .values = values, .shift = shift }, struct {
        fn run(c: RevCtx, _: usize, start: usize, end: usize) void {
            for (start..end) |i| {
                const rev = @bitReverse(i) >> c.shift;
                if (i < rev) std.mem.swap(T, &c.values[i], &c.values[rev]);
            }
        }
    }.run);

    var s: u6 = 1;
    while (s <= log_n) : (s += 1) {
        const m: usize = @as(usize, 1) << @as(ShiftInt, @intCast(s));
        const half: usize = m >> 1;
        const num_groups = n / m;
        const root = getRootOfUnity(s);
        const w_m = if (inverse) Fp.inv(root) else root;

        if (num_groups >= 4) {
            const GroupCtx = struct { values: []T, m: usize, half: usize, w_m: Fp };
            parallelForRange(num_groups, 1, GroupCtx{ .values = values, .m = m, .half = half, .w_m = w_m }, struct {
                fn run(c: GroupCtx, _: usize, start: usize, end: usize) void {
                    for (start..end) |bi| {
                        nttButterflyRange(T, c.values, bi * c.m, c.half, 0, c.half, Fp.ONE, c.w_m);
                    }
                }
            }.run);
        } else if (half >= 1024) {
            const InnerCtx = struct { values: []T, k: usize, half: usize, w_m: Fp };
            var bi: usize = 0;
            while (bi < num_groups) : (bi += 1) {
                const k = bi * m;
                parallelForRange(half, 512, InnerCtx{ .values = values, .k = k, .half = half, .w_m = w_m }, struct {
                    fn run(c: InnerCtx, _: usize, start: usize, end: usize) void {
                        nttButterflyRange(T, c.values, c.k, c.half, start, end, Fp.pow(c.w_m, @as(u64, start)), c.w_m);
                    }
                }.run);
            }
        } else {
            var k: usize = 0;
            while (k < n) : (k += m) {
                nttButterflyRange(T, values, k, half, 0, half, Fp.ONE, w_m);
            }
        }
        if (s == log_n) break;
    }

    if (inverse) {
        const n_inv = Fp.inv(Fp.init(@intCast(n)));
        const ScaleCtx = struct { values: []T, n_inv: Fp };
        parallelForRange(n, 1024, ScaleCtx{ .values = values, .n_inv = n_inv }, struct {
            fn run(c: ScaleCtx, _: usize, start: usize, end: usize) void {
                for (start..end) |i| c.values[i] = T.mulFp(c.values[i], c.n_inv);
            }
        }.run);
    }
}

pub fn nttInPlaceFp2Parallel(values: []Fp2) void {
    nttCoreParallel(Fp2, values, false);
}

pub fn inttInPlaceFp2Parallel(values: []Fp2) void {
    nttCoreParallel(Fp2, values, true);
}

fn extendCosetLdeIntoGeneric(
    comptime T: type,
    poly_evals: []const T,
    blowup_factor: usize,
    shift: Fp,
    coeffs_scratch: []T,
    out_lde: []T,
) !void {
    if (poly_evals.len == 0 or !std.math.isPowerOfTwo(poly_evals.len)) return error.InvalidDomainSize;
    if (blowup_factor == 0 or !std.math.isPowerOfTwo(blowup_factor)) return error.InvalidBlowupFactor;
    const domain_log2: usize = @ctz(poly_evals.len);
    const blowup_log2: usize = @ctz(blowup_factor);
    if (domain_log2 + blowup_log2 > TWO_ADICITY) return error.InvalidDomainSize;
    const ext_len = poly_evals.len * blowup_factor;
    if (coeffs_scratch.len < poly_evals.len or out_lde.len != ext_len) return error.InvalidBufferSize;

    const coeffs = coeffs_scratch[0..poly_evals.len];
    @memcpy(coeffs, poly_evals);
    nttCore(T, coeffs, true);

    @memset(out_lde, T.ZERO);
    var shift_pow = Fp.ONE;
    for (coeffs, 0..) |c, k| {
        out_lde[k] = T.mulFp(c, shift_pow);
        shift_pow = Fp.mul(shift_pow, shift);
    }

    nttCore(T, out_lde, false);
}

fn extendCosetLdeWithScratchGeneric(
    comptime T: type,
    allocator: std.mem.Allocator,
    poly_evals: []const T,
    blowup_factor: usize,
    shift: Fp,
    coeffs_scratch: []T,
) ![]T {
    if (poly_evals.len == 0 or !std.math.isPowerOfTwo(poly_evals.len)) return error.InvalidDomainSize;
    if (blowup_factor == 0 or !std.math.isPowerOfTwo(blowup_factor)) return error.InvalidBlowupFactor;
    const domain_log2: usize = @ctz(poly_evals.len);
    const blowup_log2: usize = @ctz(blowup_factor);
    if (domain_log2 + blowup_log2 > TWO_ADICITY) return error.InvalidDomainSize;
    if (coeffs_scratch.len < poly_evals.len) return error.InvalidBufferSize;

    const lde = try allocator.alloc(T, poly_evals.len * blowup_factor);
    errdefer allocator.free(lde);
    try extendCosetLdeIntoGeneric(T, poly_evals, blowup_factor, shift, coeffs_scratch, lde);
    return lde;
}

fn extendCosetLdeGeneric(
    comptime T: type,
    allocator: std.mem.Allocator,
    poly_evals: []const T,
    blowup_factor: usize,
    shift: Fp,
) ![]T {
    if (poly_evals.len == 0 or !std.math.isPowerOfTwo(poly_evals.len)) return error.InvalidDomainSize;
    const coeffs = try allocator.alloc(T, poly_evals.len);
    defer allocator.free(coeffs);
    return extendCosetLdeWithScratchGeneric(T, allocator, poly_evals, blowup_factor, shift, coeffs);
}

pub fn extendCosetLdeInto(poly_evals: []const Fp, blowup_factor: usize, shift: Fp, coeffs_scratch: []Fp, out_lde: []Fp) !void {
    return extendCosetLdeIntoGeneric(Fp, poly_evals, blowup_factor, shift, coeffs_scratch, out_lde);
}

pub fn extendCosetLdeFp2Into(poly_evals: []const Fp2, blowup_factor: usize, shift: Fp, coeffs_scratch: []Fp2, out_lde: []Fp2) !void {
    return extendCosetLdeIntoGeneric(Fp2, poly_evals, blowup_factor, shift, coeffs_scratch, out_lde);
}

pub fn extendCosetLdeWithScratch(allocator: std.mem.Allocator, poly_evals: []const Fp, blowup_factor: usize, shift: Fp, coeffs_scratch: []Fp) ![]Fp {
    return extendCosetLdeWithScratchGeneric(Fp, allocator, poly_evals, blowup_factor, shift, coeffs_scratch);
}

pub fn extendCosetLdeFp2WithScratch(allocator: std.mem.Allocator, poly_evals: []const Fp2, blowup_factor: usize, shift: Fp, coeffs_scratch: []Fp2) ![]Fp2 {
    return extendCosetLdeWithScratchGeneric(Fp2, allocator, poly_evals, blowup_factor, shift, coeffs_scratch);
}

pub fn extendCosetLde(allocator: std.mem.Allocator, poly_evals: []const Fp, blowup_factor: usize, shift: Fp) ![]Fp {
    return extendCosetLdeGeneric(Fp, allocator, poly_evals, blowup_factor, shift);
}

pub fn extendCosetLdeFp2(allocator: std.mem.Allocator, poly_evals: []const Fp2, blowup_factor: usize, shift: Fp) ![]Fp2 {
    return extendCosetLdeGeneric(Fp2, allocator, poly_evals, blowup_factor, shift);
}

fn extendCosetLdeIntoParallelGeneric(
    comptime T: type,
    poly_evals: []const T,
    blowup_factor: usize,
    shift: Fp,
    coeffs_scratch: []T,
    out_lde: []T,
) !void {
    if (poly_evals.len == 0 or !std.math.isPowerOfTwo(poly_evals.len)) return error.InvalidDomainSize;
    if (blowup_factor == 0 or !std.math.isPowerOfTwo(blowup_factor)) return error.InvalidBlowupFactor;
    const domain_log2: usize = @ctz(poly_evals.len);
    const blowup_log2: usize = @ctz(blowup_factor);
    if (domain_log2 + blowup_log2 > TWO_ADICITY) return error.InvalidDomainSize;
    const ext_len = poly_evals.len * blowup_factor;
    if (coeffs_scratch.len < poly_evals.len or out_lde.len != ext_len) return error.InvalidBufferSize;

    const coeffs = coeffs_scratch[0..poly_evals.len];
    @memcpy(coeffs, poly_evals);
    nttCoreParallel(T, coeffs, true);

    @memset(out_lde, T.ZERO);
    const ShiftCtx = struct { coeffs: []const T, out_lde: []T, shift: Fp };
    parallelForRange(coeffs.len, 1024, ShiftCtx{ .coeffs = coeffs, .out_lde = out_lde, .shift = shift }, struct {
        fn run(c: ShiftCtx, _: usize, start: usize, end: usize) void {
            var sp = Fp.pow(c.shift, @intCast(start));
            for (start..end) |k| {
                c.out_lde[k] = T.mulFp(c.coeffs[k], sp);
                sp = Fp.mul(sp, c.shift);
            }
        }
    }.run);

    nttCoreParallel(T, out_lde, false);
}

pub fn extendColsParallel(
    comptime T: type,
    allocator: std.mem.Allocator,
    cols: anytype,
    out: [][]T,
    blowup_factor: usize,
    shift: Fp,
) !void {
    if (cols.len != out.len) return error.InvalidBufferSize;
    if (cols.len == 0) return;
    const domain_len = cols[0].len;
    if (domain_len == 0 or !std.math.isPowerOfTwo(domain_len)) return error.InvalidDomainSize;
    for (cols) |c| if (c.len != domain_len) return error.InvalidDomainSize;
    if (blowup_factor == 0 or !std.math.isPowerOfTwo(blowup_factor)) return error.InvalidBlowupFactor;
    if (@ctz(domain_len) + @ctz(blowup_factor) > TWO_ADICITY) return error.InvalidDomainSize;

    const ext_len = domain_len * blowup_factor;
    var built: usize = 0;
    errdefer for (out[0..built]) |s| allocator.free(s);
    for (0..cols.len) |i| {
        out[i] = try allocator.alloc(T, ext_len);
        built += 1;
    }

    const min_per_worker = if (domain_len < 64) cols.len else 1;
    const workers = optimalWorkers(cols.len, min_per_worker);
    if (cols.len < optimalWorkers(ext_len, 1024) and ext_len >= 4096) {
        const scratch = try allocator.alloc(T, domain_len);
        defer allocator.free(scratch);
        for (0..cols.len) |i| {
            try extendCosetLdeIntoParallelGeneric(T, cols[i], blowup_factor, shift, scratch, out[i]);
        }
        return;
    }

    var scratches: [MAX_PAR_WORKERS][]T = undefined;
    var s_built: usize = 0;
    defer for (scratches[0..s_built]) |s| allocator.free(s);
    for (0..workers) |w| {
        scratches[w] = try allocator.alloc(T, domain_len);
        s_built += 1;
    }

    const Ctx = struct {
        cols: @TypeOf(cols),
        out: [][]T,
        scratches: []const []T,
        blowup: usize,
        shift: Fp,
    };
    parallelForRange(cols.len, min_per_worker, Ctx{
        .cols = cols,
        .out = out,
        .scratches = scratches[0..workers],
        .blowup = blowup_factor,
        .shift = shift,
    }, struct {
        fn run(c: Ctx, wid: usize, start: usize, end: usize) void {
            for (start..end) |i| {
                extendCosetLdeIntoGeneric(T, c.cols[i], c.blowup, c.shift, c.scratches[wid], c.out[i]) catch unreachable;
            }
        }
    }.run);
}

pub fn evalColsOodParallel(
    comptime T: type,
    allocator: std.mem.Allocator,
    cols: anytype,
    domain_len: usize,
    z: Fp2,
    zw: Fp2,
    curr_out: []Fp2,
    next_out: ?[]Fp2,
) !void {
    if (curr_out.len != cols.len) return error.InvalidBufferSize;
    if (next_out) |no| if (no.len != cols.len) return error.InvalidBufferSize;
    if (cols.len == 0) return;
    if (domain_len == 0 or !std.math.isPowerOfTwo(domain_len)) return error.InvalidDomainSize;
    for (cols) |c| if (c.len < domain_len) return error.InvalidDomainSize;
    const min_per_worker = if (domain_len < 64) cols.len else 1;
    const workers = optimalWorkers(cols.len, min_per_worker);
    var polys: [MAX_PAR_WORKERS][]T = undefined;
    var p_built: usize = 0;
    defer for (polys[0..p_built]) |p| allocator.free(p);
    for (0..workers) |w| {
        polys[w] = try allocator.alloc(T, domain_len);
        p_built += 1;
    }

    const Ctx = struct {
        cols: @TypeOf(cols),
        polys: []const []T,
        domain_len: usize,
        z: Fp2,
        zw: Fp2,
        curr_out: []Fp2,
        next_out: ?[]Fp2,
    };
    parallelForRange(cols.len, min_per_worker, Ctx{
        .cols = cols,
        .polys = polys[0..workers],
        .domain_len = domain_len,
        .z = z,
        .zw = zw,
        .curr_out = curr_out,
        .next_out = next_out,
    }, struct {
        fn run(c: Ctx, wid: usize, start: usize, end: usize) void {
            const poly = c.polys[wid];
            for (start..end) |ci| {
                @memcpy(poly, c.cols[ci][0..c.domain_len]);
                nttCore(T, poly, true);
                var acc0 = Fp2.ZERO;
                var acc1 = Fp2.ZERO;
                var i = poly.len;
                while (i > 0) {
                    i -= 1;
                    if (T == Fp) {
                        acc0 = acc0.mul(c.z).addFp(poly[i]);
                        if (c.next_out != null) acc1 = acc1.mul(c.zw).addFp(poly[i]);
                    } else {
                        acc0 = acc0.mul(c.z).add(poly[i]);
                        if (c.next_out != null) acc1 = acc1.mul(c.zw).add(poly[i]);
                    }
                }
                c.curr_out[ci] = acc0;
                if (c.next_out) |no| no[ci] = acc1;
            }
        }
    }.run);
}

pub fn evalPolyAt(coeffs: []const Fp, x: Fp) Fp {
    var acc = Fp.ZERO;
    var i = coeffs.len;
    while (i > 0) {
        i -= 1;
        acc = Fp.add(Fp.mul(acc, x), coeffs[i]);
    }
    return acc;
}

pub fn evalBasePolyAtFp2(coeffs: []const Fp, x: Fp2) Fp2 {
    var acc = Fp2.ZERO;
    var i = coeffs.len;
    while (i > 0) {
        i -= 1;
        acc = Fp2.addFp(Fp2.mul(acc, x), coeffs[i]);
    }
    return acc;
}

pub fn evalExtPolyAtFp2(coeffs: []const Fp2, x: Fp2) Fp2 {
    var acc = Fp2.ZERO;
    var i = coeffs.len;
    while (i > 0) {
        i -= 1;
        acc = Fp2.add(Fp2.mul(acc, x), coeffs[i]);
    }
    return acc;
}

const mt = mt_mod.make(Fp, Fp2, GENERATOR);
pub const Hash = mt_mod.Hash;
pub const MerkleProof = mt_mod.MerkleProof;
pub const BatchMerkleProof = mt_mod.BatchMerkleProof;
pub const MerkleTree = mt.MerkleTree;
pub const Transcript = mt.Transcript;
pub const WireWriter = mt.WireWriter;
pub const WireReader = mt.WireReader;

test {
    _ = @import("goldilocks_test.zig");
}
