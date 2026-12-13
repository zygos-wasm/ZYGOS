const std = @import("std");
const gl = @import("goldilocks.zig");
const pvk = @import("wasm_program_vk.zig");

pub const MicroOp = enum(u8) {
    exec = 0,
    call_param = 1,
    load_limb = 2,
    store_limb = 3,
    mem_bulk = 4,
    pop_step = 5,

    pub fn slot(self: MicroOp) usize {
        return switch (self) {
            .exec => 0,
            .call_param, .mem_bulk => 1,
            .load_limb, .pop_step => 2,
            .store_limb => 3,
        };
    }
};

pub const MemPortEvent = struct {
    valid: bool = false,
    space: u8 = 0,
    addr: u32 = 0,
    mclk: u32 = 0,
    is_write: bool = false,
    limbs: [4]u16 = .{ 0, 0, 0, 0 },
};

pub const AluBitEvent = struct {
    sub_op: u8,
    a: u16,
    b: u16,
    d: u16,
};

pub const CpuStepEvent = struct {
    clk: u32,
    micro_op: MicroOp = .exec,
    micro_idx: u32 = 0,
    micro_limit: u32 = 0,
    pc: u32,
    sp: u32,
    fp: u32,
    bd: u32,
    mem_pages: u32,
    next_pc: u32 = 0,
    next_sp: u32 = 0,
    next_fp: u32 = 0,
    next_bd: u32 = 0,
    next_mem_pages: u32 = 0,
    rom_case_idx: u32 = 0,
    inst_idx: usize = 0,
    op0: [4]u16 = .{ 0, 0, 0, 0 },
    op1: [4]u16 = .{ 0, 0, 0, 0 },
    op2: [4]u16 = .{ 0, 0, 0, 0 },
    dst: [4]u16 = .{ 0, 0, 0, 0 },
    acc: [4]u16 = .{ 0, 0, 0, 0 },
    next_acc: [4]u16 = .{ 0, 0, 0, 0 },
    ea: u32 = 0,
    next_ea: u32 = 0,
    out_val: [4]u16 = .{ 0, 0, 0, 0 },
    halted_here: bool = false,
    reads: [4]MemPortEvent = @splat(.{}),
    writes: [2]MemPortEvent = @splat(.{}),
    alu_q: [4]u16 = .{ 0, 0, 0, 0 },
    alu_r: [4]u16 = .{ 0, 0, 0, 0 },
    cmp_diff: [4]u16 = .{ 0, 0, 0, 0 },
    mul_k_lo: [4]u16 = .{ 0, 0, 0, 0 },
    mul_k_hi: [4]u8 = .{ 0, 0, 0, 0 },
    alu_carries: [4]u8 = .{ 0, 0, 0, 0 },
    eq_flag: u8 = 0,
    lt_flag: u8 = 0,
    sign_a: u8 = 0,
    sign_x: u8 = 0,
    pow2_s: u8 = 0,
    shift_qtop: u8 = 0,
    is_default_br: u8 = 0,
    inv_lo: pvk.Fp = pvk.Fp.ZERO,
    inv_hi: pvk.Fp = pvk.Fp.ZERO,
    inv_nz_x: pvk.Fp = pvk.Fp.ZERO,
};

pub fn u64ToU16Limbs(v: u64) [4]u16 {
    return .{
        @intCast(v & 0xFFFF),
        @intCast((v >> 16) & 0xFFFF),
        @intCast((v >> 32) & 0xFFFF),
        @intCast((v >> 48) & 0xFFFF),
    };
}

pub fn u16LimbsToU64(l: [4]u16) u64 {
    return @as(u64, l[0]) | (@as(u64, l[1]) << 16) | (@as(u64, l[2]) << 32) | (@as(u64, l[3]) << 48);
}

pub fn canonicalizeArg(raw: i64, is_64: bool) u64 {
    return if (is_64) @bitCast(raw) else @as(u64, @as(u32, @truncate(@as(u64, @bitCast(raw)))));
}

pub fn canonicalizeOutputForReturn(raw: i64, exp: pvk.ExportInfo) u64 {
    if (exp.result_arity == 0) return 0;
    return canonicalizeArg(raw, exp.result_is_64);
}

pub fn fillMulCarries(ev: *CpuStepEvent, al: [4]u16, bl: [4]u16, dl: [4]u16, is_64: bool) void {
    var k: u64 = 0;
    const lim: usize = if (is_64) 4 else 2;
    for (0..lim) |col| {
        var acc: u64 = k;
        for (0..col + 1) |i| acc += @as(u64, al[i]) * @as(u64, bl[col - i]);
        k = (acc - dl[col]) >> 16;
        ev.mul_k_lo[col] = @intCast(k & 0xFFFF);
        ev.mul_k_hi[col] = @intCast(k >> 16);
    }
}

pub fn fillEqZeroWitness(ev: *CpuStepEvent, a: u64, is_64: bool) void {
    const al = u64ToU16Limbs(a);
    const d_lo = @as(u64, al[0]) + 65536 * @as(u64, al[1]);
    const d_hi: u64 = if (is_64) @as(u64, al[2]) + 65536 * @as(u64, al[3]) else 0;
    ev.inv_lo = if (d_lo == 0) pvk.Fp.ZERO else pvk.Fp.inv(pvk.Fp.init(d_lo));
    ev.inv_hi = if (d_hi == 0) pvk.Fp.ZERO else pvk.Fp.inv(pvk.Fp.init(d_hi));
    ev.eq_flag = if (d_lo == 0 and d_hi == 0) 1 else 0;
}

pub fn fillCmpDiff(ev: *CpuStepEvent, l_val: u64, r_val: u64, lt: bool) void {
    ev.lt_flag = @intFromBool(lt);
    const diff = if (lt) r_val - l_val - 1 else l_val - r_val;
    ev.cmp_diff = u64ToU16Limbs(diff);
}

pub fn computeCmp(ev: *CpuStepEvent, a: u64, b_in: u64, inst: pvk.DecodedInstr) u64 {
    const b = if (inst.sub_op == 0) 0 else b_in;
    const al = u64ToU16Limbs(a);
    const bl = u64ToU16Limbs(b);
    const diff_lo = (@as(i128, al[0]) - bl[0]) + 65536 * (@as(i128, al[1]) - bl[1]);
    const diff_hi: i128 = if (inst.is_64) (@as(i128, al[2]) - bl[2]) + 65536 * (@as(i128, al[3]) - bl[3]) else 0;
    const mod_p: i128 = gl.MODULUS;
    ev.inv_lo = if (diff_lo == 0) pvk.Fp.ZERO else pvk.Fp.inv(pvk.Fp.init(@intCast(@mod(diff_lo, mod_p))));
    ev.inv_hi = if (diff_hi == 0) pvk.Fp.ZERO else pvk.Fp.inv(pvk.Fp.init(@intCast(@mod(diff_hi, mod_p))));
    ev.eq_flag = @intFromBool(a == b);

    const sign_mask: u64 = if (inst.is_64) 0x8000_0000_0000_0000 else 0x8000_0000;
    ev.sign_a = @intFromBool((a & sign_mask) != 0);
    ev.sign_x = @intFromBool((b & sign_mask) != 0);
    const ua = if (inst.is_signed) a ^ sign_mask else a;
    const ub = if (inst.is_signed) b ^ sign_mask else b;
    const is_lt = ua < ub;
    fillCmpDiff(ev, ua, ub, is_lt);

    const is_eq = a == b;
    return switch (inst.sub_op) {
        0, 1 => @intFromBool(is_eq),
        2 => @intFromBool(!is_eq),
        3, 4 => @intFromBool(is_lt),
        5, 6 => @intFromBool(!is_lt and !is_eq),
        7, 8 => @intFromBool(is_lt or is_eq),
        else => @intFromBool(!is_lt),
    };
}

pub fn computeShift(ev: *CpuStepEvent, a: u64, b: u64, inst: pvk.DecodedInstr) u64 {
    const mask_mod: u16 = if (inst.is_64) 64 else 32;
    const s_raw: u6 = if (inst.is_64) @intCast(b & 63) else @intCast(b & 31);
    if (inst.sub_op == 3 or inst.sub_op == 4) {
        const w: u7 = if (inst.is_64) 64 else 32;
        const s_eff: u6 = if (inst.sub_op == 3 and s_raw != 0) @intCast(w - s_raw) else s_raw;
        const p: u64 = @as(u64, 1) << s_eff;
        ev.pow2_s = s_eff;
        ev.shift_qtop = @intCast(((b & 0xFF) - s_raw) / mask_mod);
        ev.eq_flag = @intFromBool(s_eff == 0);
        ev.inv_lo = if (s_eff == 0) pvk.Fp.ZERO else pvk.Fp.inv(pvk.Fp.init(s_eff));
        const full_mask: u64 = if (inst.is_64) 0xFFFF_FFFF_FFFF_FFFF else 0xFFFFFFFF;
        const a_m = a & full_mask;
        const q = a_m / p;
        const rem = a_m % p;
        const hi_part = if (s_eff == 0) @as(u64, 0) else (rem << @intCast(w - s_eff)) & full_mask;
        const res = q | hi_part;
        ev.alu_r = u64ToU16Limbs(rem);
        fillCmpDiff(ev, rem, p, true);
        ev.lt_flag = 0;
        const dl = u64ToU16Limbs(res);
        const pl = u64ToU16Limbs(p);
        const al = u64ToU16Limbs(a_m);
        const reml = ev.alu_r;
        const n_limbs: usize = if (inst.is_64) 4 else 2;
        var prev_k: u64 = 0;
        for (0..(n_limbs * 2 - 1)) |col| {
            var prod: u64 = prev_k + (if (col < n_limbs) @as(u64, reml[col]) else 0);
            for (0..n_limbs) |i| {
                if (col >= i and col - i < n_limbs) prod += @as(u64, dl[i]) * pl[col - i];
            }
            const exp: u64 = if (col < n_limbs) al[col] else reml[col - n_limbs];
            const k_next = (prod - exp) >> 16;
            if (col < 4) ev.mul_k_lo[col] = @intCast(k_next) else ev.alu_q[col - 4] = @intCast(k_next);
            prev_k = k_next;
        }
        return res;
    }

    const s: u6 = s_raw;
    const p: u64 = @as(u64, 1) << s;
    ev.pow2_s = s;
    ev.shift_qtop = @intCast(((b & 0xFF) - s) / mask_mod);

    if (inst.sub_op == 0) {
        const res = if (inst.is_64) a *% p else (a *% p) & 0xFFFFFFFF;
        fillMulCarries(ev, u64ToU16Limbs(a), u64ToU16Limbs(p), u64ToU16Limbs(res), inst.is_64);
        return res;
    }
    const sign_mask: u64 = if (inst.is_64) 0x8000_0000_0000_0000 else 0x8000_0000;
    const neg = inst.is_signed and (a & sign_mask) != 0;
    ev.sign_a = @intFromBool(neg);
    const full_mask: u64 = if (inst.is_64) 0xFFFF_FFFF_FFFF_FFFF else 0xFFFFFFFF;
    const in_u = if (neg) (~a) & full_mask else a;
    const q = in_u / p;
    const r = in_u % p;
    ev.alu_q = u64ToU16Limbs(q);
    ev.alu_r = u64ToU16Limbs(r);
    fillMulCarries(ev, ev.alu_q, u64ToU16Limbs(p), u64ToU16Limbs(q *% p), inst.is_64);
    fillCmpDiff(ev, r, p, true);
    return if (neg) (~q) & full_mask else q;
}

pub fn computeDivRem(ev: *CpuStepEvent, a: u64, b: u64, inst: pvk.DecodedInstr) !u64 {
    if (b == 0) return error.DivisionByZero;
    const full_mask: u64 = if (inst.is_64) 0xFFFF_FFFF_FFFF_FFFF else 0xFFFFFFFF;
    const sign_mask: u64 = if (inst.is_64) 0x8000_0000_0000_0000 else 0x8000_0000;
    const is_rem = inst.sub_op >= 2;
    const neg_a = inst.is_signed and (a & sign_mask) != 0;
    const neg_x = inst.is_signed and (b & sign_mask) != 0;
    if (inst.is_signed and !is_rem and a == sign_mask and b == full_mask) return error.IntegerOverflow;

    ev.sign_a = @intFromBool(neg_a);
    ev.sign_x = @intFromBool(neg_x);
    const abs_a = if (neg_a) (0 -% a) & full_mask else a;
    const abs_x = if (neg_x) (0 -% b) & full_mask else b;
    const abs_q = abs_a / abs_x;
    const abs_r = abs_a % abs_x;
    const bl = u64ToU16Limbs(abs_x);
    const bx_sum = @as(u64, bl[0]) + bl[1] + bl[2] + bl[3];
    ev.inv_nz_x = pvk.Fp.inv(pvk.Fp.init(bx_sum));

    ev.alu_q = u64ToU16Limbs(abs_q);
    ev.alu_r = u64ToU16Limbs(abs_r);
    fillMulCarries(ev, ev.alu_q, u64ToU16Limbs(abs_x), u64ToU16Limbs(abs_q *% abs_x), inst.is_64);
    fillCmpDiff(ev, abs_r, abs_x, true);

    const q_signed = if (neg_a != neg_x) (0 -% abs_q) & full_mask else abs_q;
    const r_signed = if (neg_a) (0 -% abs_r) & full_mask else abs_r;
    return if (is_rem) r_signed else q_signed;
}

pub fn computeAluResult(
    ev: *CpuStepEvent,
    inst: pvk.DecodedInstr,
    a_raw: u64,
    b_raw: u64,
    allocator: std.mem.Allocator,
    bit_events: *std.ArrayListUnmanaged(AluBitEvent),
) !u64 {
    const a = if (inst.is_64) a_raw else (a_raw & 0xFFFFFFFF);
    const b = if (inst.is_64) b_raw else (b_raw & 0xFFFFFFFF);
    switch (inst.op_class) {
        .alu_addsub => {
            const res = if (inst.sub_op == 0) a +% b else a -% b;
            const out = if (inst.is_64) res else (res & 0xFFFFFFFF);
            const al = u64ToU16Limbs(a);
            const bl = u64ToU16Limbs(b);
            const dl = u64ToU16Limbs(out);
            var c: u32 = 0;
            const lim: usize = if (inst.is_64) 4 else 2;
            for (0..lim) |i| {
                const sum: u32 = if (inst.sub_op == 0) @as(u32, al[i]) + bl[i] + c else @as(u32, dl[i]) + bl[i] + c;
                c = sum >> 16;
                ev.alu_carries[i] = @intCast(c);
            }
            return out;
        },
        .alu_mul => {
            const out = if (inst.is_64) a *% b else ((a *% b) & 0xFFFFFFFF);
            fillMulCarries(ev, u64ToU16Limbs(a), u64ToU16Limbs(b), u64ToU16Limbs(out), inst.is_64);
            return out;
        },
        .alu_divrem => return try computeDivRem(ev, a, b, inst),
        .alu_bit => {
            const res = switch (inst.sub_op) {
                0 => a & b,
                1 => a | b,
                else => a ^ b,
            };
            const out = if (inst.is_64) res else (res & 0xFFFFFFFF);
            const al = u64ToU16Limbs(a);
            const bl = u64ToU16Limbs(b);
            const dl = u64ToU16Limbs(out);
            const lim: usize = if (inst.is_64) 4 else 2;
            for (0..lim) |i| try bit_events.append(allocator, .{ .sub_op = inst.sub_op, .a = al[i], .b = bl[i], .d = dl[i] });
            return out;
        },
        .alu_shift => return computeShift(ev, a, b, inst),
        .alu_cmp => return computeCmp(ev, a, b, inst),
        .alu_conv => {
            if (inst.sub_op == 0 or inst.sub_op == 2) return a_raw & 0xFFFFFFFF;
            if (inst.sub_op == 3) {
                const a8: i8 = @bitCast(@as(u8, @truncate(a_raw)));
                ev.sign_a = @intFromBool(a8 < 0);
                return if (inst.is_64) @bitCast(@as(i64, a8)) else @as(u64, @as(u32, @bitCast(@as(i32, a8))));
            }
            if (inst.sub_op == 4) {
                const a16: i16 = @bitCast(@as(u16, @truncate(a_raw)));
                ev.sign_a = @intFromBool(a16 < 0);
                return if (inst.is_64) @bitCast(@as(i64, a16)) else @as(u64, @as(u32, @bitCast(@as(i32, a16))));
            }
            if (inst.sub_op == 5 or inst.sub_op == 6) {
                const al = u64ToU16Limbs(a);
                const hi_sum: u64 = if (inst.is_64) @as(u64, al[2]) + al[3] else 0;
                const sum_nz: u64 = @as(u64, al[0]) + al[1] + hi_sum;
                ev.inv_hi = pvk.Fp.init(hi_sum);
                ev.eq_flag = @intFromBool(sum_nz == 0);
                ev.inv_lo = if (sum_nz == 0) pvk.Fp.ZERO else pvk.Fp.inv(pvk.Fp.init(sum_nz));
                const w: u64 = if (inst.is_64) 64 else 32;
                if (a == 0) return w;
                if (inst.sub_op == 5) {
                    const clz_val: u64 = if (inst.is_64) @clz(a) else @clz(@as(u32, @truncate(a)));
                    const k: u6 = @intCast(w - 1 - clz_val);
                    const p: u64 = @as(u64, 1) << k;
                    const diff = a - p;
                    const rem_k = p - 1 - diff;
                    ev.pow2_s = k;
                    ev.cmp_diff = u64ToU16Limbs(diff);
                    ev.mul_k_lo = u64ToU16Limbs(rem_k);
                    ev.alu_carries[0] = @intCast(((p & 0xFFFF_FFFF) + (diff & 0xFFFF_FFFF)) >> 32);
                    ev.alu_carries[1] = @intCast(((diff & 0xFFFF_FFFF) + (rem_k & 0xFFFF_FFFF) + 1) >> 32);
                    return clz_val;
                }
                const k: u6 = @intCast(if (inst.is_64) @ctz(a) else @ctz(@as(u32, @truncate(a))));
                const p: u64 = @as(u64, 1) << k;
                const q_odd = a >> k;
                ev.pow2_s = k;
                ev.acc = u64ToU16Limbs(q_odd);
                ev.cmp_diff[0] = @intCast(((q_odd & 0xFFFF) - 1) >> 1);
                fillMulCarries(ev, ev.acc, u64ToU16Limbs(p), u64ToU16Limbs(a), inst.is_64);
                return k;
            }
            const a32: i32 = @bitCast(@as(u32, @truncate(a_raw)));
            ev.sign_a = @intFromBool(a32 < 0);
            return @bitCast(@as(i64, a32));
        },
        else => return error.InvalidOpcode,
    }
}
