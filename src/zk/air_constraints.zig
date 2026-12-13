const std = @import("std");
const gl = @import("goldilocks.zig");
const pvk = @import("wasm_program_vk.zig");
const schema = @import("trace_schema.zig");
const cpu = @import("air_cpu.zig");
const logup = @import("logup.zig");
const vm = @import("wasm_trace_vm.zig");
const tt = @import("trace_table.zig");

pub const Fp = schema.Fp;
pub const Fp2 = schema.Fp2;
const Ops2 = cpu.FieldOps(Fp2);

pub const ChipKind = enum(u8) {
    exec = 0,
    rom = 1,
    init_mem = 2,
    lookup = 3,
};

pub const ChallengeSet = struct {
    alpha: Fp2,
    gamma: Fp2,
    air_beta: Fp2,
    rho_trans: Fp2,
    rho_b0: Fp2,
    rho_blast: Fp2,
};

pub const ChipPartialSums = struct {
    exec: [schema.NUM_EXEC_AUX_COLS]Fp2,
    rom: [schema.NUM_ROM_AUX_COLS]Fp2,
    init: [schema.NUM_INIT_AUX_COLS]Fp2,
    lookup: [schema.NUM_LOOKUP_AUX_COLS]Fp2,
};

pub fn LdeView(comptime Elem: type) type {
    return struct {
        cols: []const []const Elem,
        row: usize,

        pub inline fn at(self: @This(), col: usize) Fp2 {
            return if (Elem == Fp2) self.cols[col][self.row] else Fp2.fromFp(self.cols[col][self.row]);
        }

        pub inline fn get(self: @This(), col: usize) Fp2 {
            return self.at(col);
        }
    };
}

pub const OodView = struct {
    vals: []const Fp2,

    pub inline fn at(self: @This(), col: usize) Fp2 {
        return self.vals[col];
    }

    pub inline fn get(self: @This(), col: usize) Fp2 {
        return self.vals[col];
    }
};

pub const RlcFolder = struct {
    beta: Fp2,
    rho_trans: Fp2,
    rho_b0: Fp2,
    rho_blast: Fp2,
    acc_same: Fp2 = Fp2.ZERO,
    acc_trans: Fp2 = Fp2.ZERO,
    acc_b0: Fp2 = Fp2.ZERO,
    acc_blast: Fp2 = Fp2.ZERO,

    pub inline fn init(ch: ChallengeSet) RlcFolder {
        return .{
            .beta = ch.air_beta,
            .rho_trans = ch.rho_trans,
            .rho_b0 = ch.rho_b0,
            .rho_blast = ch.rho_blast,
        };
    }

    pub inline fn addSame(self: *RlcFolder, v: Fp2) void {
        self.acc_same = Fp2.add(Fp2.mul(self.acc_same, self.beta), v);
    }

    pub inline fn addTrans(self: *RlcFolder, v: Fp2) void {
        self.acc_trans = Fp2.add(Fp2.mul(self.acc_trans, self.beta), v);
    }

    pub inline fn addB0(self: *RlcFolder, v: Fp2) void {
        self.acc_b0 = Fp2.add(Fp2.mul(self.acc_b0, self.beta), v);
    }

    pub inline fn addBlast(self: *RlcFolder, v: Fp2) void {
        self.acc_blast = Fp2.add(Fp2.mul(self.acc_blast, self.beta), v);
    }
};

pub fn evalMemConstraints(comptime F: type, f: anytype, cur: anytype, nxt: anytype) void {
    const Ops = cpu.FieldOps(F);
    const mb = schema.NUM_CPU_COLS;
    const mc = schema.MemCol;

    const sel = cur.at(mb + mc.SEL);
    const n_sel = nxt.at(mb + mc.SEL);
    const space = cur.at(mb + mc.SPACE);
    const n_space = nxt.at(mb + mc.SPACE);
    const addr = cur.at(mb + mc.ADDR);
    const n_addr = nxt.at(mb + mc.ADDR);
    const mclk = cur.at(mb + mc.MCLK);
    const n_mclk = nxt.at(mb + mc.MCLK);
    const is_write = cur.at(mb + mc.IS_WRITE);
    const n_is_write = nxt.at(mb + mc.IS_WRITE);
    const eq_space = cur.at(mb + mc.EQ_SPACE);
    const eq_addr = cur.at(mb + mc.EQ_ADDR);
    const is_new_read = cur.at(mb + mc.IS_NEW_READ);
    const n_is_new_read = nxt.at(mb + mc.IS_NEW_READ);

    for ([_]F{ sel, is_write, eq_space, eq_addr, is_new_read }) |bv| {
        f.addSame(bv.mul(Ops.ONE.sub(bv)));
    }
    const not_sel = Ops.ONE.sub(sel);
    for (1..schema.NUM_MEM_COLS) |off| f.addSame(not_sel.mul(cur.at(mb + off)));

    f.addSame(eq_addr.mul(Ops.ONE.sub(eq_space)));
    f.addSame(is_new_read.mul(is_write));
    for (0..4) |li| f.addSame(is_new_read.mul(cur.at(mb + mc.L0 + li)));

    const dl0 = cur.at(mb + mc.DIFF_L0);
    const dl1 = cur.at(mb + mc.DIFF_L1);
    const b_lo = cur.at(mb + mc.DIFF_B0).add(Ops.scale(cur.at(mb + mc.DIFF_B1), 256));
    const b_hi = cur.at(mb + mc.DIFF_B2).add(Ops.scale(cur.at(mb + mc.DIFF_B3), 256));
    f.addSame(sel.mul(dl0.sub(b_lo)));
    f.addSame(sel.mul(dl1.sub(b_hi)));

    f.addB0(sel.mul(Ops.ONE.sub(is_write)).mul(Ops.ONE.sub(is_new_read)));

    f.addTrans(not_sel.mul(n_sel));
    const end_active = sel.mul(Ops.ONE.sub(n_sel));
    for ([_]usize{ mc.EQ_SPACE, mc.EQ_ADDR, mc.DIFF_L0, mc.DIFF_L1, mc.DIFF_B0, mc.DIFF_B1, mc.DIFF_B2, mc.DIFF_B3 }) |col| {
        f.addTrans(end_active.mul(cur.at(mb + col)));
    }

    const act2 = sel.mul(n_sel);
    const diff_inc = dl0.add(Ops.scale(dl1, 65536)).add(Ops.ONE);
    f.addTrans(act2.mul(eq_space).mul(n_space.sub(space)));
    f.addTrans(act2.mul(Ops.ONE.sub(eq_space)).mul(n_space.sub(space).sub(diff_inc)));
    f.addTrans(act2.mul(eq_addr).mul(n_addr.sub(addr)));
    f.addTrans(act2.mul(eq_space).mul(Ops.ONE.sub(eq_addr)).mul(n_addr.sub(addr).sub(diff_inc)));
    f.addTrans(act2.mul(eq_addr).mul(n_mclk.sub(mclk).sub(diff_inc)));
    f.addTrans(act2.mul(n_is_new_read.sub(Ops.ONE.sub(eq_addr).mul(Ops.ONE.sub(n_is_write)))));

    const is_raw = act2.mul(eq_addr).mul(Ops.ONE.sub(n_is_write));
    for (0..4) |li| f.addTrans(is_raw.mul(nxt.at(mb + mc.L0 + li).sub(cur.at(mb + mc.L0 + li))));
}

pub fn evalBitConstraints(comptime F: type, f: anytype, cur: anytype, nxt: anytype) void {
    const Ops = cpu.FieldOps(F);
    const bb = schema.NUM_CPU_COLS + schema.NUM_MEM_COLS;
    const bc = schema.BitCol;

    const sel = cur.at(bb + bc.SEL);
    const not_sel = Ops.ONE.sub(sel);
    f.addSame(sel.mul(not_sel));
    f.addTrans(not_sel.mul(nxt.at(bb + bc.SEL)));
    for (1..schema.NUM_BIT_COLS) |off| f.addSame(not_sel.mul(cur.at(bb + off)));

    const sub = cur.at(bb + bc.SUB_OP);
    f.addSame(sel.mul(sub).mul(sub.sub(Ops.ONE)).mul(sub.sub(Ops.fromU64(2))));

    for ([_]struct { val: usize, nib0: usize }{
        .{ .val = bc.A, .nib0 = bc.AN0 },
        .{ .val = bc.B, .nib0 = bc.BN0 },
        .{ .val = bc.D, .nib0 = bc.RN0 },
    }) |pair| {
        const rec = cur.at(bb + pair.nib0)
            .add(Ops.scale(cur.at(bb + pair.nib0 + 1), 16))
            .add(Ops.scale(cur.at(bb + pair.nib0 + 2), 256))
            .add(Ops.scale(cur.at(bb + pair.nib0 + 3), 4096));
        f.addSame(sel.mul(cur.at(bb + pair.val).sub(rec)));
    }
}

pub fn evalExecChip(
    f: *RlcFolder,
    main_cur: anytype,
    main_nxt: anytype,
    aux_cur: anytype,
    aux_nxt: anytype,
    pub_in: cpu.PublicBoundaryInputs,
    ch: ChallengeSet,
    drifts: []const Fp2,
) void {
    cpu.evalCpuBoundaryConstraints(Fp2, f, main_cur, pub_in);
    cpu.evalCpuRowConstraints(Fp2, f, main_cur, main_nxt, pub_in);
    evalMemConstraints(Fp2, f, main_cur, main_nxt);
    evalBitConstraints(Fp2, f, main_cur, main_nxt);
    for (0..schema.NUM_EXEC_AUX_COLS) |ci| {
        f.addB0(aux_cur.at(ci));
        const batch = logup.execBatchAtView(ci, main_cur, ch.alpha, ch.gamma);
        f.addSame(logup.evalLogupBatchIdentity(batch, aux_cur.at(ci), aux_nxt.at(ci), drifts[ci]));
    }
}

pub fn evalRomChip(
    f: *RlcFolder,
    rom_cur: anytype,
    mult_cur: anytype,
    aux_cur: anytype,
    aux_nxt: anytype,
    ch: ChallengeSet,
    drift: Fp2,
) void {
    f.addSame(Ops2.ONE.sub(rom_cur.get(pvk.RomCol.SEL)).mul(mult_cur.get(0)));
    f.addB0(aux_cur.get(0));
    const batch = logup.romBatchAtView(rom_cur, mult_cur.get(0), ch.alpha, ch.gamma);
    f.addSame(logup.evalLogupBatchIdentity(batch, aux_cur.get(0), aux_nxt.get(0), drift));
}

pub fn evalInitChip(
    f: *RlcFolder,
    init_cur: anytype,
    aux_cur: anytype,
    aux_nxt: anytype,
    ch: ChallengeSet,
    drift: Fp2,
) void {
    f.addB0(aux_cur.get(0));
    const batch = logup.initBatchAtView(init_cur, ch.alpha, ch.gamma);
    f.addSame(logup.evalLogupBatchIdentity(batch, aux_cur.get(0), aux_nxt.get(0), drift));
}

pub fn evalLookupChip(
    f: *RlcFolder,
    cnst_cur: anytype,
    mult_cur: anytype,
    aux_cur: anytype,
    aux_nxt: anytype,
    ch: ChallengeSet,
    drifts: []const Fp2,
) void {
    const lc = schema.LookupConstCol;
    const lm = schema.LookupMultCol;
    f.addSame(Ops2.ONE.sub(cnst_cur.get(lc.POW2_SEL)).mul(mult_cur.get(lm.POW2)));
    for (0..schema.NUM_LOOKUP_AUX_COLS) |ci| {
        f.addB0(aux_cur.get(ci));
        const batch = logup.lookupBatchAtView(ci, cnst_cur, mult_cur, ch.alpha, ch.gamma);
        f.addSame(logup.evalLogupBatchIdentity(batch, aux_cur.get(ci), aux_nxt.get(ci), drifts[ci]));
    }
}

pub fn buildDrifts(allocator: std.mem.Allocator, sums: []const Fp2, domain_len: usize) ![]Fp2 {
    const out = try allocator.alloc(Fp2, sums.len);
    const inv_n = Fp2.fromFp(Fp.inv(Fp.init(domain_len)));
    for (sums, 0..) |s, i| out[i] = Fp2.mul(s, inv_n);
    return out;
}

pub fn evalQuotientFromFolder(f: RlcFolder, x: Fp2, domain_len: usize) !Fp2 {
    const log_n: u5 = @intCast(@ctz(domain_len));
    const w_n = gl.getRootOfUnity(log_n);
    const w_last = Fp2.fromFp(Fp.inv(w_n));
    const z_h = Fp2.sub(Fp2.pow(x, domain_len), Fp2.ONE);
    const x_m1 = Fp2.sub(x, Fp2.ONE);
    const x_mlast = Fp2.sub(x, w_last);
    if (z_h.eql(Fp2.ZERO) or x_m1.eql(Fp2.ZERO) or x_mlast.eql(Fp2.ZERO)) {
        return error.EvaluationPointInTraceDomain;
    }
    const numer_bulk = Fp2.add(f.acc_same, Fp2.mul(f.rho_trans, Fp2.mul(x_mlast, f.acc_trans)));
    const t_bulk = try Fp2.div(numer_bulk, z_h);
    const t_b0 = try Fp2.div(Fp2.mul(f.rho_b0, f.acc_b0), x_m1);
    const t_last = try Fp2.div(Fp2.mul(f.rho_blast, f.acc_blast), x_mlast);
    return Fp2.add(t_bulk, Fp2.add(t_b0, t_last));
}

pub const ChipLdeInputs = union(ChipKind) {
    exec: struct {
        main_ldes: []const []const Fp,
        aux_ldes: []const []const Fp2,
        pub_in: cpu.PublicBoundaryInputs,
        drifts: []const Fp2,
    },
    rom: struct {
        rom_ldes: []const []const Fp,
        mult_ldes: []const []const Fp,
        aux_ldes: []const []const Fp2,
        drift: Fp2,
    },
    init_mem: struct {
        init_ldes: []const []const Fp,
        aux_ldes: []const []const Fp2,
        drift: Fp2,
    },
    lookup: struct {
        cnst_ldes: []const []const Fp,
        mult_ldes: []const []const Fp,
        aux_ldes: []const []const Fp2,
        drifts: []const Fp2,
    },
};

fn batchInvFp(allocator: std.mem.Allocator, inputs: []const Fp) ![]Fp {
    const out = try allocator.alloc(Fp, inputs.len);
    errdefer allocator.free(out);
    if (inputs.len == 0) return out;
    var acc = Fp.ONE;
    for (inputs, 0..) |v, i| {
        if (v.val == 0) return error.DivisionByZero;
        out[i] = acc;
        acc = Fp.mul(acc, v);
    }
    var inv_acc = Fp.inv(acc);
    var i = inputs.len;
    while (i > 0) {
        i -= 1;
        out[i] = Fp.mul(inv_acc, out[i]);
        inv_acc = Fp.mul(inv_acc, inputs[i]);
    }
    return out;
}

pub fn computeChipQuotientChunksLde(
    allocator: std.mem.Allocator,
    domain_len: usize,
    blowup: usize,
    shift: Fp,
    ch: ChallengeSet,
    inputs: ChipLdeInputs,
) ![4][]Fp2 {
    return computeChipQuotientChunksLdeChecked(allocator, domain_len, blowup, shift, ch, inputs, true);
}

/// Evaluates chip AIR constraints across the LDE coset and splits Q(X) into 4 chunks.
/// Honest provers must pass `enforce_remainder_zero = true`; `false` is reserved for
/// adversarial proof-forgery harnesses testing verifier-side rejection.
pub fn computeChipQuotientChunksLdeChecked(
    allocator: std.mem.Allocator,
    domain_len: usize,
    blowup: usize,
    shift: Fp,
    ch: ChallengeSet,
    inputs: ChipLdeInputs,
    enforce_remainder_zero: bool,
) ![4][]Fp2 {
    if (domain_len < 4 or !std.math.isPowerOfTwo(domain_len)) return error.InvalidDomainSize;
    if (blowup < 2 or !std.math.isPowerOfTwo(blowup)) return error.InvalidBlowupFactor;
    if (@ctz(domain_len) + @ctz(blowup) > gl.TWO_ADICITY) return error.InvalidDomainSize;
    const m = domain_len * blowup;
    const log_n: u6 = @intCast(@ctz(domain_len));
    const log_m: u6 = @intCast(@ctz(m));
    const log_b: u6 = @intCast(@ctz(blowup));

    const w_n = gl.getRootOfUnity(log_n);
    const w_m = gl.getRootOfUnity(log_m);
    const w_b = gl.getRootOfUnity(log_b);
    const w_last = Fp.inv(w_n);

    // Precompute denominators [0..m): (x_j - 1), [m..2*m): (x_j - w_last), [2*m..2*m+blowup): (x_b^N - 1).
    var dens_live = true;
    const dens = try allocator.alloc(Fp, 2 * m + blowup);
    defer if (dens_live) allocator.free(dens);

    const DenCtx = struct { dens: []Fp, m: usize, shift: Fp, w_m: Fp, w_last: Fp };
    gl.parallelForRange(m, 2048, DenCtx{ .dens = dens, .m = m, .shift = shift, .w_m = w_m, .w_last = w_last }, struct {
        fn run(c: DenCtx, _: usize, start: usize, end: usize) void {
            var x = Fp.mul(c.shift, Fp.pow(c.w_m, @intCast(start)));
            for (start..end) |j| {
                c.dens[j] = Fp.sub(x, Fp.ONE);
                c.dens[c.m + j] = Fp.sub(x, c.w_last);
                x = Fp.mul(x, c.w_m);
            }
        }
    }.run);
    var x_n = Fp.pow(shift, domain_len);
    for (0..blowup) |bi| {
        dens[2 * m + bi] = Fp.sub(x_n, Fp.ONE);
        x_n = Fp.mul(x_n, w_b);
    }
    var invs_live = true;
    const invs = try batchInvFp(allocator, dens);
    defer if (invs_live) allocator.free(invs);

    const q_evals = try allocator.alloc(Fp2, m);
    defer allocator.free(q_evals);

    const EvalCtx = struct {
        m: usize,
        blowup: usize,
        ch: ChallengeSet,
        inputs: ChipLdeInputs,
        dens: []const Fp,
        invs: []const Fp,
        q_evals: []Fp2,
    };
    gl.parallelForRange(m, 1024, EvalCtx{
        .m = m,
        .blowup = blowup,
        .ch = ch,
        .inputs = inputs,
        .dens = dens,
        .invs = invs,
        .q_evals = q_evals,
    }, struct {
        fn run(c: EvalCtx, _: usize, start: usize, end: usize) void {
            for (start..end) |j| {
                const nxt_j = (j + c.blowup) % c.m;
                var f = RlcFolder.init(c.ch);
                switch (c.inputs) {
                    .exec => |e| evalExecChip(&f, LdeView(Fp){ .cols = e.main_ldes, .row = j }, LdeView(Fp){ .cols = e.main_ldes, .row = nxt_j }, LdeView(Fp2){ .cols = e.aux_ldes, .row = j }, LdeView(Fp2){ .cols = e.aux_ldes, .row = nxt_j }, e.pub_in, c.ch, e.drifts),
                    .rom => |r| evalRomChip(&f, LdeView(Fp){ .cols = r.rom_ldes, .row = j }, LdeView(Fp){ .cols = r.mult_ldes, .row = j }, LdeView(Fp2){ .cols = r.aux_ldes, .row = j }, LdeView(Fp2){ .cols = r.aux_ldes, .row = nxt_j }, c.ch, r.drift),
                    .init_mem => |im| evalInitChip(&f, LdeView(Fp){ .cols = im.init_ldes, .row = j }, LdeView(Fp2){ .cols = im.aux_ldes, .row = j }, LdeView(Fp2){ .cols = im.aux_ldes, .row = nxt_j }, c.ch, im.drift),
                    .lookup => |lk| evalLookupChip(&f, LdeView(Fp){ .cols = lk.cnst_ldes, .row = j }, LdeView(Fp){ .cols = lk.mult_ldes, .row = j }, LdeView(Fp2){ .cols = lk.aux_ldes, .row = j }, LdeView(Fp2){ .cols = lk.aux_ldes, .row = nxt_j }, c.ch, lk.drifts),
                }
                const xm_last = c.dens[c.m + j];
                const scaled_trans = Fp2.mul(f.rho_trans, Fp2.mulFp(f.acc_trans, xm_last));
                const bulk = Fp2.add(f.acc_same, scaled_trans);
                const q_bulk = Fp2.mulFp(bulk, c.invs[2 * c.m + (j & (c.blowup - 1))]);
                const q_b0 = Fp2.mulFp(Fp2.mul(f.rho_b0, f.acc_b0), c.invs[j]);
                const q_blast = Fp2.mulFp(Fp2.mul(f.rho_blast, f.acc_blast), c.invs[c.m + j]);
                c.q_evals[j] = Fp2.add(q_bulk, Fp2.add(q_b0, q_blast));
            }
        }
    }.run);

    // Free denominator arrays before allocating the 4 quotient chunk LDEs.
    allocator.free(invs);
    invs_live = false;
    allocator.free(dens);
    dens_live = false;

    // Coset INTT: recover coefficients of Q(X) and assert degree < 4 * domain_len.
    gl.inttInPlaceFp2Parallel(q_evals);
    const inv_shift = Fp.inv(shift);
    const UnshiftCtx = struct { q: []Fp2, inv_shift: Fp };
    gl.parallelForRange(m, 2048, UnshiftCtx{ .q = q_evals, .inv_shift = inv_shift }, struct {
        fn run(c: UnshiftCtx, _: usize, start: usize, end: usize) void {
            var sp = Fp.pow(c.inv_shift, @intCast(start));
            for (start..end) |k| {
                c.q[k] = c.q[k].mulFp(sp);
                sp = Fp.mul(sp, c.inv_shift);
            }
        }
    }.run);
    const max_deg = 4 * domain_len;
    if (enforce_remainder_zero) {
        for (q_evals[max_deg..m]) |hi_c| {
            if (!hi_c.eql(Fp2.ZERO)) return error.NonZeroQuotientRemainder;
        }
    }

    var chunks: [4][]Fp2 = undefined;
    var built: usize = 0;
    errdefer for (chunks[0..built]) |c| allocator.free(c);
    for (0..4) |ci| {
        const chunk_lde = try allocator.alloc(Fp2, m);
        chunks[ci] = chunk_lde;
        built += 1;
        @memset(chunk_lde, Fp2.ZERO);
        const ShiftCtx = struct { dst: []Fp2, src: []const Fp2, shift: Fp };
        gl.parallelForRange(domain_len, 2048, ShiftCtx{
            .dst = chunk_lde[0..domain_len],
            .src = q_evals[ci * domain_len .. (ci + 1) * domain_len],
            .shift = shift,
        }, struct {
            fn run(c: ShiftCtx, _: usize, start: usize, end: usize) void {
                var s_pow = Fp.pow(c.shift, @intCast(start));
                for (start..end) |k| {
                    c.dst[k] = c.src[k].mulFp(s_pow);
                    s_pow = Fp.mul(s_pow, c.shift);
                }
            }
        }.run);
        gl.nttInPlaceFp2Parallel(chunk_lde);
    }
    return chunks;
}

test {
    _ = @import("air_constraints_test.zig");
}
