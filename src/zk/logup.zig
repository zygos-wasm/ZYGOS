const std = @import("std");
const gl = @import("goldilocks.zig");
const pvk = @import("wasm_program_vk.zig");
const aw = @import("alu_witness.zig");
const vm = @import("wasm_trace_vm.zig");
const schema = @import("trace_schema.zig");
const tt = @import("trace_table.zig");

pub const Fp = schema.Fp;
pub const Fp2 = schema.Fp2;

pub fn ColsView(comptime Elem: type) type {
    return struct {
        cols: []const []const Elem,
        row: usize,

        pub inline fn get(self: @This(), col: usize) Fp2 {
            return if (Elem == Fp2) self.cols[col][self.row] else Fp2.fromFp(self.cols[col][self.row]);
        }
    };
}

pub const OodRowView = struct {
    vals: []const Fp2,

    pub inline fn get(self: @This(), col: usize) Fp2 {
        return self.vals[col];
    }
};

pub const SlotPair = struct {
    den: Fp2,
    num: Fp2,
};

pub fn SlotBatch(comptime max_slots: usize) type {
    return struct {
        count: usize,
        dens: [max_slots]Fp2,
        nums: [max_slots]Fp2,
    };
}

/// Complete Phase-2 LogUp running-sum columns and per-column grand totals over Fp2.
pub const LogupAuxTables = struct {
    allocator: std.mem.Allocator,
    exec_aux: [schema.NUM_EXEC_AUX_COLS][]Fp2,
    rom_aux: [schema.NUM_ROM_AUX_COLS][]Fp2,
    init_aux: [schema.NUM_INIT_AUX_COLS][]Fp2,
    lookup_aux: [schema.NUM_LOOKUP_AUX_COLS][]Fp2,
    exec_sums: [schema.NUM_EXEC_AUX_COLS]Fp2,
    rom_sums: [schema.NUM_ROM_AUX_COLS]Fp2,
    init_sums: [schema.NUM_INIT_AUX_COLS]Fp2,
    lookup_sums: [schema.NUM_LOOKUP_AUX_COLS]Fp2,

    pub fn build(
        allocator: std.mem.Allocator,
        prog: *const pvk.PreparedProgram,
        tr: *const tt.MultiChipTrace,
        lookup_const: *const schema.LookupTableData,
        alpha: Fp2,
        gamma: Fp2,
    ) !LogupAuxTables {
        var out: LogupAuxTables = undefined;
        out.allocator = allocator;

        var exec_done: usize = 0;
        var rom_done: usize = 0;
        var init_done: usize = 0;
        var lkp_done: usize = 0;
        errdefer {
            for (out.exec_aux[0..exec_done]) |c| allocator.free(c);
            for (out.rom_aux[0..rom_done]) |c| allocator.free(c);
            for (out.init_aux[0..init_done]) |c| allocator.free(c);
            for (out.lookup_aux[0..lkp_done]) |c| allocator.free(c);
        }

        for (0..schema.NUM_EXEC_AUX_COLS) |ci| {
            out.exec_aux[ci] = try allocator.alloc(Fp2, tr.exec_domain_len);
            exec_done += 1;
        }
        out.rom_aux[0] = try allocator.alloc(Fp2, tr.rom_domain_len);
        rom_done += 1;
        out.init_aux[0] = try allocator.alloc(Fp2, tr.init_mem_domain_len);
        init_done += 1;
        for (0..schema.NUM_LOOKUP_AUX_COLS) |ci| {
            out.lookup_aux[ci] = try allocator.alloc(Fp2, tr.lookup_domain_len);
            lkp_done += 1;
        }

        const n_workers = @max(gl.optimalWorkers(schema.NUM_EXEC_AUX_COLS, 1), gl.optimalWorkers(schema.NUM_LOOKUP_AUX_COLS, 1));
        const scratches = try allocator.alloc(AuxColScratch, n_workers);
        for (scratches) |*sc| sc.* = AuxColScratch.init(allocator);
        defer {
            for (scratches) |*sc| sc.deinit();
            allocator.free(scratches);
        }

        var exec_err: ?anyerror = null;
        var exec_err_lock = std.atomic.Value(bool).init(false);
        const ExecParCtx = struct {
            domain_len: usize,
            cols: *const [schema.NUM_EXEC_MAIN_COLS][]Fp,
            alpha: Fp2,
            gamma: Fp2,
            aux_cols: *[schema.NUM_EXEC_AUX_COLS][]Fp2,
            sums: *[schema.NUM_EXEC_AUX_COLS]Fp2,
            scratches: []AuxColScratch,
            err_flag: *std.atomic.Value(bool),
            err_val: *?anyerror,
        };
        gl.parallelForRange(schema.NUM_EXEC_AUX_COLS, 1, ExecParCtx{
            .domain_len = tr.exec_domain_len,
            .cols = &tr.exec_cols,
            .alpha = alpha,
            .gamma = gamma,
            .aux_cols = &out.exec_aux,
            .sums = &out.exec_sums,
            .scratches = scratches,
            .err_flag = &exec_err_lock,
            .err_val = &exec_err,
        }, struct {
            fn run(c: ExecParCtx, wid: usize, start: usize, end: usize) void {
                const sc = &c.scratches[wid % c.scratches.len];
                for (start..end) |ci| {
                    if (c.err_flag.load(.acquire)) return;
                    computeBatchAuxColumn(c.domain_len, ci, c.cols, c.alpha, c.gamma, c.aux_cols[ci], &c.sums[ci], extractExecBatch, sc) catch |e| {
                        if (!c.err_flag.swap(true, .acq_rel)) c.err_val.* = e;
                        return;
                    };
                }
            }
        }.run);
        if (exec_err) |e| return e;

        {
            const rom_pair = RomViews{ .rom = &prog.rom_cols, .mult = tr.rom_mult };
            try computeBatchAuxColumn(tr.rom_domain_len, 0, rom_pair, alpha, gamma, out.rom_aux[0], &out.rom_sums[0], extractRomBatch, &scratches[0]);
        }
        {
            try computeBatchAuxColumn(tr.init_mem_domain_len, 0, &prog.init_mem_cols, alpha, gamma, out.init_aux[0], &out.init_sums[0], extractInitBatch, &scratches[0]);
        }

        var lkp_err: ?anyerror = null;
        var lkp_err_lock = std.atomic.Value(bool).init(false);
        const lv = LookupViews{ .cnst = &lookup_const.cols, .mult = &tr.lookup_mult };
        const LkpParCtx = struct {
            domain_len: usize,
            lv: LookupViews,
            alpha: Fp2,
            gamma: Fp2,
            aux_cols: *[schema.NUM_LOOKUP_AUX_COLS][]Fp2,
            sums: *[schema.NUM_LOOKUP_AUX_COLS]Fp2,
            scratches: []AuxColScratch,
            err_flag: *std.atomic.Value(bool),
            err_val: *?anyerror,
        };
        gl.parallelForRange(schema.NUM_LOOKUP_AUX_COLS, 1, LkpParCtx{
            .domain_len = tr.lookup_domain_len,
            .lv = lv,
            .alpha = alpha,
            .gamma = gamma,
            .aux_cols = &out.lookup_aux,
            .sums = &out.lookup_sums,
            .scratches = scratches,
            .err_flag = &lkp_err_lock,
            .err_val = &lkp_err,
        }, struct {
            fn run(c: LkpParCtx, wid: usize, start: usize, end: usize) void {
                const sc = &c.scratches[wid % c.scratches.len];
                for (start..end) |ci| {
                    if (c.err_flag.load(.acquire)) return;
                    computeBatchAuxColumn(c.domain_len, ci, c.lv, c.alpha, c.gamma, c.aux_cols[ci], &c.sums[ci], extractLookupBatch, sc) catch |e| {
                        if (!c.err_flag.swap(true, .acq_rel)) c.err_val.* = e;
                        return;
                    };
                }
            }
        }.run);
        if (lkp_err) |e| return e;

        return out;
    }

    pub fn deinit(self: *LogupAuxTables) void {
        for (self.exec_aux) |c| self.allocator.free(c);
        for (self.rom_aux) |c| self.allocator.free(c);
        for (self.init_aux) |c| self.allocator.free(c);
        for (self.lookup_aux) |c| self.allocator.free(c);
    }

    pub fn totalChipSum(self: *const LogupAuxTables) Fp2 {
        return sumPartialTotals(&self.exec_sums, &self.rom_sums, &self.init_sums, &self.lookup_sums);
    }
};

pub fn sumPartialTotals(
    exec_sums: []const Fp2,
    rom_sums: []const Fp2,
    init_sums: []const Fp2,
    lookup_sums: []const Fp2,
) Fp2 {
    var acc = Fp2.ZERO;
    for (exec_sums) |x| acc = Fp2.add(acc, x);
    for (rom_sums) |x| acc = Fp2.add(acc, x);
    for (init_sums) |x| acc = Fp2.add(acc, x);
    for (lookup_sums) |x| acc = Fp2.add(acc, x);
    return acc;
}

const RomViews = struct {
    rom: []const []const Fp,
    mult: []const Fp,
};

const LookupViews = struct {
    cnst: []const []const Fp,
    mult: []const []const Fp,
};

const AuxColScratch = struct {
    allocator: std.mem.Allocator,
    batches: []SlotBatch(4) = &.{},
    dens: []Fp2 = &.{},
    invs: []Fp2 = &.{},
    row_terms: []Fp2 = &.{},

    fn init(allocator: std.mem.Allocator) AuxColScratch {
        return .{ .allocator = allocator };
    }

    fn deinit(self: *AuxColScratch) void {
        if (self.batches.len > 0) self.allocator.free(self.batches);
        if (self.dens.len > 0) self.allocator.free(self.dens);
        if (self.invs.len > 0) self.allocator.free(self.invs);
        if (self.row_terms.len > 0) self.allocator.free(self.row_terms);
    }

    fn ensureRows(self: *AuxColScratch, n: usize) !void {
        if (n > self.batches.len) {
            const new_b = try self.allocator.alloc(SlotBatch(4), n);
            errdefer self.allocator.free(new_b);
            const new_rt = try self.allocator.alloc(Fp2, n);
            if (self.batches.len > 0) self.allocator.free(self.batches);
            if (self.row_terms.len > 0) self.allocator.free(self.row_terms);
            self.batches = new_b;
            self.row_terms = new_rt;
        }
    }

    fn ensureDens(self: *AuxColScratch, n: usize) !void {
        if (n > self.dens.len) {
            const new_d = try self.allocator.alloc(Fp2, n);
            errdefer self.allocator.free(new_d);
            const new_i = try self.allocator.alloc(Fp2, n);
            if (self.dens.len > 0) self.allocator.free(self.dens);
            if (self.invs.len > 0) self.allocator.free(self.invs);
            self.dens = new_d;
            self.invs = new_i;
        }
    }
};

fn computeBatchAuxColumn(
    domain_len: usize,
    col_idx: usize,
    ctx: anytype,
    alpha: Fp2,
    gamma: Fp2,
    out_col: []Fp2,
    out_sum: *Fp2,
    comptime extractor: anytype,
    scratch: *AuxColScratch,
) !void {
    try scratch.ensureRows(domain_len);
    const batches = scratch.batches[0..domain_len];
    var total_dens: usize = 0;
    for (0..domain_len) |r| {
        batches[r] = extractor(col_idx, ctx, r, alpha, gamma);
        total_dens += batches[r].count;
    }
    try scratch.ensureDens(total_dens);
    const dens_flat = scratch.dens[0..total_dens];
    const inv_flat = scratch.invs[0..total_dens];
    var di: usize = 0;
    for (batches) |b| {
        for (0..b.count) |j| {
            dens_flat[di] = b.dens[j];
            di += 1;
        }
    }
    try Fp2.batchInvInto(dens_flat, inv_flat);

    const row_terms = scratch.row_terms[0..domain_len];
    var total = Fp2.ZERO;
    di = 0;
    for (batches, 0..) |b, r| {
        var term = Fp2.ZERO;
        for (0..b.count) |j| {
            term = Fp2.add(term, Fp2.mul(b.nums[j], inv_flat[di]));
            di += 1;
        }
        row_terms[r] = term;
        total = Fp2.add(total, term);
    }
    out_sum.* = total;

    const inv_n = Fp2.fromFp(Fp.inv(Fp.init(domain_len)));
    const drift = Fp2.mul(total, inv_n);
    var running = Fp2.ZERO;
    for (0..domain_len) |r| {
        out_col[r] = running;
        running = Fp2.sub(Fp2.add(running, row_terms[r]), drift);
    }
}

fn extractExecBatch(col_idx: usize, cols: []const []const Fp, row: usize, alpha: Fp2, gamma: Fp2) SlotBatch(4) {
    return execBatchAtView(col_idx, ColsView(Fp){ .cols = cols, .row = row }, alpha, gamma);
}

fn extractRomBatch(_: usize, ctx: RomViews, row: usize, alpha: Fp2, gamma: Fp2) SlotBatch(4) {
    return romBatchAtView(ColsView(Fp){ .cols = ctx.rom, .row = row }, Fp2.fromFp(ctx.mult[row]), alpha, gamma);
}

fn extractInitBatch(_: usize, cols: []const []const Fp, row: usize, alpha: Fp2, gamma: Fp2) SlotBatch(4) {
    return initBatchAtView(ColsView(Fp){ .cols = cols, .row = row }, alpha, gamma);
}

fn extractLookupBatch(col_idx: usize, ctx: LookupViews, row: usize, alpha: Fp2, gamma: Fp2) SlotBatch(4) {
    return lookupBatchAtView(col_idx, ColsView(Fp){ .cols = ctx.cnst, .row = row }, ColsView(Fp){ .cols = ctx.mult, .row = row }, alpha, gamma);
}

pub fn romBatchAtView(rom: anytype, mult: Fp2, alpha: Fp2, gamma: Fp2) SlotBatch(4) {
    var fields: [19]Fp2 = undefined;
    for (0..19) |i| fields[i] = rom.get(1 + i);
    var b = SlotBatch(4){ .count = 1, .dens = undefined, .nums = undefined };
    b.dens[0] = Fp2.sub(gamma, schema.evalRomTuple(alpha, fields));
    b.nums[0] = Fp2.mul(rom.get(pvk.RomCol.SEL), mult);
    return b;
}

pub fn initBatchAtView(init_v: anytype, alpha: Fp2, gamma: Fp2) SlotBatch(4) {
    const t = schema.evalMemTuple(
        alpha,
        init_v.get(pvk.InitMemCol.SPACE),
        init_v.get(pvk.InitMemCol.ADDR),
        Fp2.ZERO,
        Fp2.ONE,
        init_v.get(pvk.InitMemCol.L0),
        init_v.get(pvk.InitMemCol.L1),
        init_v.get(pvk.InitMemCol.L2),
        init_v.get(pvk.InitMemCol.L3),
    );
    var b = SlotBatch(4){ .count = 1, .dens = undefined, .nums = undefined };
    b.dens[0] = Fp2.sub(gamma, t);
    b.nums[0] = Fp2.neg(init_v.get(pvk.InitMemCol.SEL));
    return b;
}

pub fn lookupBatchAtView(col_idx: usize, cnst: anytype, mult: anytype, alpha: Fp2, gamma: Fp2) SlotBatch(4) {
    const lc = schema.LookupConstCol;
    const lm = schema.LookupMultCol;
    var b = SlotBatch(4){ .count = 0, .dens = undefined, .nums = undefined };
    if (col_idx == 0) {
        b.count = 3;
        b.dens[0] = Fp2.sub(gamma, schema.evalU8Tuple(alpha, cnst.get(lc.K)));
        b.nums[0] = mult.get(lm.U8);
        b.dens[1] = Fp2.sub(gamma, schema.evalNibTuple(alpha, Fp2.fromFp(Fp.init(schema.BUS_LOOKUP_AND)), cnst.get(lc.A4), cnst.get(lc.B4), cnst.get(lc.AND4)));
        b.nums[1] = mult.get(lm.AND);
        b.dens[2] = Fp2.sub(gamma, schema.evalNibTuple(alpha, Fp2.fromFp(Fp.init(schema.BUS_LOOKUP_OR)), cnst.get(lc.A4), cnst.get(lc.B4), cnst.get(lc.OR4)));
        b.nums[2] = mult.get(lm.OR);
    } else {
        b.count = 3;
        b.dens[0] = Fp2.sub(gamma, schema.evalNibTuple(alpha, Fp2.fromFp(Fp.init(schema.BUS_LOOKUP_XOR)), cnst.get(lc.A4), cnst.get(lc.B4), cnst.get(lc.XOR4)));
        b.nums[0] = mult.get(lm.XOR);
        b.dens[1] = Fp2.sub(gamma, schema.evalPow2Tuple(alpha, cnst.get(lc.K), cnst.get(lc.POW2_L0), cnst.get(lc.POW2_L1), cnst.get(lc.POW2_L2), cnst.get(lc.POW2_L3)));
        b.nums[1] = Fp2.mul(cnst.get(lc.POW2_SEL), mult.get(lm.POW2));
        b.dens[2] = Fp2.sub(gamma, schema.evalPop8Tuple(alpha, cnst.get(lc.K), cnst.get(lc.POPCNT8)));
        b.nums[2] = mult.get(lm.POPCNT);
    }
    return b;
}

fn portTupleAtView(v: anytype, pc: schema.PortCols, mclk: Fp2, is_write: Fp2, alpha: Fp2) Fp2 {
    return schema.evalMemTuple(alpha, v.get(pc.space), v.get(pc.addr), mclk, is_write, v.get(pc.l0), v.get(pc.l1), v.get(pc.l2), v.get(pc.l3));
}

fn setU8Slot(b: *SlotBatch(4), idx: usize, v: anytype, byte_col: usize, en_col: usize, alpha: Fp2, gamma: Fp2) void {
    b.dens[idx] = Fp2.sub(gamma, schema.evalU8Tuple(alpha, v.get(byte_col)));
    b.nums[idx] = Fp2.neg(v.get(en_col));
}

pub fn execBatchAtView(col_idx: usize, v: anytype, alpha: Fp2, gamma: Fp2) SlotBatch(4) {
    const c = schema.CpuCol;
    const mb = schema.NUM_CPU_COLS;
    const mc = schema.MemCol;
    const bb = schema.NUM_CPU_COLS + schema.NUM_MEM_COLS;
    const bc = schema.BitCol;
    var b = SlotBatch(4){ .count = 4, .dens = undefined, .nums = undefined };

    if (col_idx < schema.NUM_CPU_AUX_COLS) {
        const clk = v.get(c.CLK);
        const r_mclk = Fp2.add(Fp2.mulFp(clk, Fp.init(4)), Fp2.ONE);
        const w_mclk = Fp2.add(Fp2.mulFp(clk, Fp.init(4)), Fp2.fromFp(Fp.init(2)));
        switch (col_idx) {
            0 => {
                const rf = [19]Fp2{
                    v.get(c.PC),            v.get(c.CASE_IDX),      v.get(c.OPCODE),       v.get(c.OP_CLASS),
                    v.get(c.SUB_OP),        v.get(c.IS_64),         v.get(c.IS_SIGNED),    v.get(c.IMM0),
                    v.get(c.IMM1),          v.get(c.IMM2),          v.get(c.IMM3),         v.get(c.FALLTHROUGH_PC),
                    v.get(c.TARGET_PC),     v.get(c.BD),            v.get(c.TARGET_DEPTH), v.get(c.ARITY),
                    v.get(c.CALLEE_PARAMS), v.get(c.CALLEE_LOCALS), v.get(c.IS_FUNC_EXIT),
                };
                b.dens[0] = Fp2.sub(gamma, schema.evalRomTuple(alpha, rf));
                b.nums[0] = Fp2.neg(v.get(c.SEL_REAL));
                for (0..3) |pi| {
                    const p = c.readPort(pi);
                    b.dens[1 + pi] = Fp2.sub(gamma, portTupleAtView(v, p, r_mclk, Fp2.ZERO, alpha));
                    b.nums[1 + pi] = Fp2.neg(v.get(p.en));
                }
            },
            1 => {
                const pr3 = c.readPort(3);
                b.dens[0] = Fp2.sub(gamma, portTupleAtView(v, pr3, r_mclk, Fp2.ZERO, alpha));
                b.nums[0] = Fp2.neg(v.get(pr3.en));
                for (0..2) |pi| {
                    const pw = c.writePort(pi);
                    b.dens[1 + pi] = Fp2.sub(gamma, portTupleAtView(v, pw, w_mclk, Fp2.ONE, alpha));
                    b.nums[1 + pi] = Fp2.neg(v.get(pw.en));
                }
                b.dens[3] = Fp2.sub(gamma, schema.evalPow2Tuple(alpha, v.get(c.POW2_S), v.get(c.POW2_P0), v.get(c.POW2_P1), v.get(c.POW2_P2), v.get(c.POW2_P3)));
                b.nums[3] = Fp2.neg(v.get(c.EN_POW2));
            },
            2 => {
                const sub = v.get(c.SUB_OP);
                const r0 = c.readPort(0);
                const r1 = c.readPort(1);
                b.dens[0] = Fp2.sub(gamma, schema.evalBitTuple(alpha, sub, v.get(r0.l0), v.get(r1.l0), v.get(c.DST0)));
                b.nums[0] = Fp2.neg(v.get(c.EN_BIT_LO));
                b.dens[1] = Fp2.sub(gamma, schema.evalBitTuple(alpha, sub, v.get(r0.l1), v.get(r1.l1), v.get(c.DST1)));
                b.nums[1] = Fp2.neg(v.get(c.EN_BIT_LO));
                b.dens[2] = Fp2.sub(gamma, schema.evalBitTuple(alpha, sub, v.get(r0.l2), v.get(r1.l2), v.get(c.DST2)));
                b.nums[2] = Fp2.neg(v.get(c.EN_BIT_HI));
                b.dens[3] = Fp2.sub(gamma, schema.evalBitTuple(alpha, sub, v.get(r0.l3), v.get(r1.l3), v.get(c.DST3)));
                b.nums[3] = Fp2.neg(v.get(c.EN_BIT_HI));
            },
            3, 4 => for (0..4) |j| setU8Slot(&b, j, v, c.DST_BYTES0 + (col_idx - 3) * 4 + j, c.SEL_REAL, alpha, gamma),
            5, 6 => for (0..4) |j| setU8Slot(&b, j, v, c.CMP_BYTES0 + (col_idx - 5) * 4 + j, c.EN_CMP_BYTES, alpha, gamma),
            7, 8 => for (0..4) |j| setU8Slot(&b, j, v, c.Q_BYTES0 + (col_idx - 7) * 4 + j, c.EN_Q_BYTES, alpha, gamma),
            9, 10 => for (0..4) |j| setU8Slot(&b, j, v, c.R_BYTES0 + (col_idx - 9) * 4 + j, c.EN_R_BYTES, alpha, gamma),
            11, 12 => for (0..4) |j| setU8Slot(&b, j, v, c.MUL_K_BYTES0 + (col_idx - 11) * 4 + j, c.EN_MUL_K, alpha, gamma),
            13 => for (0..4) |j| setU8Slot(&b, j, v, c.MUL_K_HI0 + j, c.EN_MUL_K, alpha, gamma),
            14 => {
                for (0..3) |j| setU8Slot(&b, j, v, c.SIGN_BYTES0 + j, c.EN_SIGN_A, alpha, gamma);
                setU8Slot(&b, 3, v, c.SIGN_BYTES0 + 3, c.EN_SIGN_X, alpha, gamma);
            },
            15 => {
                setU8Slot(&b, 0, v, c.SIGN_BYTES0 + 4, c.EN_SIGN_X, alpha, gamma);
                setU8Slot(&b, 1, v, c.SIGN_BYTES0 + 5, c.EN_SIGN_X, alpha, gamma);
                setU8Slot(&b, 2, v, c.SHIFT_BYTES0, c.EN_SHIFT_BYTES, alpha, gamma);
                setU8Slot(&b, 3, v, c.SHIFT_BYTES0 + 1, c.EN_SHIFT_BYTES, alpha, gamma);
            },
            16 => {
                setU8Slot(&b, 0, v, c.SHIFT_BYTES0 + 2, c.EN_SHIFT_BYTES, alpha, gamma);
                setU8Slot(&b, 1, v, c.SHIFT_BYTES0 + 3, c.EN_SHIFT_I32, alpha, gamma);
                setU8Slot(&b, 2, v, c.ACC_BYTES0, c.EN_ACC_BYTES, alpha, gamma);
                setU8Slot(&b, 3, v, c.ACC_BYTES0 + 1, c.EN_ACC_BYTES, alpha, gamma);
            },
            17 => for (0..4) |j| setU8Slot(&b, j, v, c.ACC_BYTES0 + 2 + j, c.EN_ACC_BYTES, alpha, gamma),
            18 => {
                const is_pop = Fp2.mul(v.get(c.SEL_CLS0 + 14), v.get(c.SEL_MICRO0 + 2));
                b.count = 4;
                setU8Slot(&b, 0, v, c.ACC_BYTES0 + 6, c.EN_ACC_BYTES, alpha, gamma);
                setU8Slot(&b, 1, v, c.ACC_BYTES0 + 7, c.EN_ACC_BYTES, alpha, gamma);
                b.dens[2] = Fp2.sub(gamma, schema.evalPop8Tuple(alpha, v.get(c.MUL_K_LO0), v.get(c.MUL_K_LO0 + 1)));
                b.nums[2] = Fp2.neg(is_pop);
                b.dens[3] = Fp2.sub(gamma, schema.evalPop8Tuple(alpha, v.get(c.MUL_K_LO0 + 2), v.get(c.MUL_K_LO0 + 3)));
                b.nums[3] = Fp2.neg(is_pop);
            },
            else => unreachable,
        }
    } else if (col_idx < schema.NUM_CPU_AUX_COLS + schema.NUM_MEM_AUX_COLS) {
        const mi = col_idx - schema.NUM_CPU_AUX_COLS;
        if (mi == 0) {
            b.count = 3;
            const mt = schema.evalMemTuple(alpha, v.get(mb + mc.SPACE), v.get(mb + mc.ADDR), v.get(mb + mc.MCLK), v.get(mb + mc.IS_WRITE), v.get(mb + mc.L0), v.get(mb + mc.L1), v.get(mb + mc.L2), v.get(mb + mc.L3));
            b.dens[0] = Fp2.sub(gamma, mt);
            b.nums[0] = v.get(mb + mc.SEL);
            setU8Slot(&b, 1, v, mb + mc.DIFF_B0, mb + mc.SEL, alpha, gamma);
            setU8Slot(&b, 2, v, mb + mc.DIFF_B1, mb + mc.SEL, alpha, gamma);
        } else {
            b.count = 2;
            setU8Slot(&b, 0, v, mb + mc.DIFF_B2, mb + mc.SEL, alpha, gamma);
            setU8Slot(&b, 1, v, mb + mc.DIFF_B3, mb + mc.SEL, alpha, gamma);
        }
    } else {
        const bi = col_idx - schema.NUM_CPU_AUX_COLS - schema.NUM_MEM_AUX_COLS;
        const bus_nib = Fp2.add(Fp2.fromFp(Fp.init(5)), v.get(bb + bc.SUB_OP));
        if (bi == 0) {
            b.count = 3;
            b.dens[0] = Fp2.sub(gamma, schema.evalBitTuple(alpha, v.get(bb + bc.SUB_OP), v.get(bb + bc.A), v.get(bb + bc.B), v.get(bb + bc.D)));
            b.nums[0] = v.get(bb + bc.MULT);
            for (0..2) |ni| {
                b.dens[1 + ni] = Fp2.sub(gamma, schema.evalNibTuple(alpha, bus_nib, v.get(bb + bc.AN0 + ni), v.get(bb + bc.BN0 + ni), v.get(bb + bc.RN0 + ni)));
                b.nums[1 + ni] = Fp2.neg(v.get(bb + bc.SEL));
            }
        } else {
            b.count = 2;
            for (0..2) |ni| {
                b.dens[ni] = Fp2.sub(gamma, schema.evalNibTuple(alpha, bus_nib, v.get(bb + bc.AN0 + 2 + ni), v.get(bb + bc.BN0 + 2 + ni), v.get(bb + bc.RN0 + 2 + ni)));
                b.nums[ni] = Fp2.neg(v.get(bb + bc.SEL));
            }
        }
    }
    return b;
}

/// Evaluates the degree-<=5 LogUp cyclic transition constraint for a slot batch:
/// `(s_nxt - s_cur + drift) * prod_j d_j - sum_j (n_j * prod_{m!=j} d_m)`.
pub fn evalLogupBatchIdentity(b: SlotBatch(4), s_cur: Fp2, s_nxt: Fp2, drift: Fp2) Fp2 {
    var prod_all = Fp2.ONE;
    for (0..b.count) |j| prod_all = Fp2.mul(prod_all, b.dens[j]);
    var rhs = Fp2.ZERO;
    for (0..b.count) |j| {
        var prod_excl = b.nums[j];
        for (0..b.count) |m| {
            if (m != j) prod_excl = Fp2.mul(prod_excl, b.dens[m]);
        }
        rhs = Fp2.add(rhs, prod_excl);
    }
    const lhs = Fp2.mul(Fp2.add(Fp2.sub(s_nxt, s_cur), drift), prod_all);
    return Fp2.sub(lhs, rhs);
}

/// Verifier-side O(total_locals) LogUp contribution of root public args at mclk=0.
pub fn computePublicArgsLogupSum(
    exp: pvk.ExportInfo,
    canon_args: []const u64,
    alpha: Fp2,
    gamma: Fp2,
) !Fp2 {
    if (canon_args.len != exp.num_params) return error.ArityMismatch;
    const total_locals = std.math.add(u32, exp.num_params, exp.num_declared_locals) catch return error.TooManyLocals;
    if (total_locals > pvk.MAX_LOCALS_PER_FUNC) return error.TooManyLocals;
    var acc = Fp2.ZERO;
    for (0..total_locals) |li| {
        const val: u64 = if (li < canon_args.len) canon_args[li] else 0;
        const limbs = pvk.u64ToLimbs(val);
        const tup = schema.evalMemTuple(
            alpha,
            Fp2.fromFp(Fp.init(pvk.SPACE_LOCAL)),
            Fp2.fromFp(Fp.init(pvk.MAX_LOCALS_PER_FUNC + @as(u32, @intCast(li)))),
            Fp2.ZERO,
            Fp2.ONE,
            Fp2.fromFp(limbs[0]),
            Fp2.fromFp(limbs[1]),
            Fp2.fromFp(limbs[2]),
            Fp2.fromFp(limbs[3]),
        );
        const den = Fp2.sub(gamma, tup);
        acc = Fp2.sub(acc, try Fp2.div(Fp2.ONE, den));
    }
    return acc;
}

test "logup running sums vanish across all chips with public args and detect tampering" {
    const alloc = std.testing.allocator;
    const fib_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01, 0x03,
        'f',  'i',  'b',  0x00, 0x00, 0x0A, 0x33, 0x01,
        0x31, 0x01, 0x03, 0x7F, 0x41, 0x00, 0x21, 0x01,
        0x41, 0x01, 0x21, 0x02, 0x02, 0x40, 0x03, 0x40,
        0x20, 0x00, 0x45, 0x0D, 0x01, 0x20, 0x01, 0x20,
        0x02, 0x6A, 0x21, 0x03, 0x20, 0x02, 0x21, 0x01,
        0x20, 0x03, 0x21, 0x02, 0x20, 0x00, 0x41, 0x01,
        0x6B, 0x21, 0x00, 0x0C, 0x00, 0x0B, 0x0B, 0x20,
        0x01, 0x0B,
    };
    var prog = try pvk.PreparedProgram.compile(alloc, &fib_wasm);
    defer prog.deinit();
    var lc = try schema.LookupTableData.build(alloc);
    defer lc.deinit(alloc);
    var exec = try vm.TraceVm.executeExport(alloc, &prog, "fib", &.{10});
    defer exec.deinit();
    var tr = try tt.MultiChipTrace.build(alloc, &prog, &exec);
    defer tr.deinit();

    const alpha = Fp2.init(Fp.init(1337), Fp.init(4201));
    const gamma = Fp2.init(Fp.init(99991), Fp.init(77773));
    var aux = try LogupAuxTables.build(alloc, &prog, &tr, &lc, alpha, gamma);
    defer aux.deinit();

    const pub_sum = try computePublicArgsLogupSum(exec.export_info, exec.canonical_args, alpha, gamma);
    try std.testing.expect(Fp2.add(aux.totalChipSum(), pub_sum).eql(Fp2.ZERO));

    const bad_pub = try computePublicArgsLogupSum(exec.export_info, &.{9}, alpha, gamma);
    try std.testing.expect(!Fp2.add(aux.totalChipSum(), bad_pub).eql(Fp2.ZERO));

    const inv_ne = Fp2.fromFp(Fp.inv(Fp.init(tr.exec_domain_len)));
    for (0..schema.NUM_EXEC_AUX_COLS) |ci| {
        const drift = Fp2.mul(aux.exec_sums[ci], inv_ne);
        for (0..tr.exec_domain_len) |r| {
            const nxt = (r + 1) % tr.exec_domain_len;
            const b = execBatchAtView(ci, ColsView(Fp){ .cols = &tr.exec_cols, .row = r }, alpha, gamma);
            try std.testing.expect(evalLogupBatchIdentity(b, aux.exec_aux[ci][r], aux.exec_aux[ci][nxt], drift).eql(Fp2.ZERO));
        }
    }
    const rom_drift = Fp2.mul(aux.rom_sums[0], Fp2.fromFp(Fp.inv(Fp.init(tr.rom_domain_len))));
    for (0..tr.rom_domain_len) |r| {
        const nxt = (r + 1) % tr.rom_domain_len;
        const b = romBatchAtView(ColsView(Fp){ .cols = &prog.rom_cols, .row = r }, Fp2.fromFp(tr.rom_mult[r]), alpha, gamma);
        try std.testing.expect(evalLogupBatchIdentity(b, aux.rom_aux[0][r], aux.rom_aux[0][nxt], rom_drift).eql(Fp2.ZERO));
    }
    const init_drift = Fp2.mul(aux.init_sums[0], Fp2.fromFp(Fp.inv(Fp.init(tr.init_mem_domain_len))));
    for (0..tr.init_mem_domain_len) |r| {
        const nxt = (r + 1) % tr.init_mem_domain_len;
        const b = initBatchAtView(ColsView(Fp){ .cols = &prog.init_mem_cols, .row = r }, alpha, gamma);
        try std.testing.expect(evalLogupBatchIdentity(b, aux.init_aux[0][r], aux.init_aux[0][nxt], init_drift).eql(Fp2.ZERO));
    }
    const lkp_inv_n = Fp2.fromFp(Fp.inv(Fp.init(tr.lookup_domain_len)));
    for (0..schema.NUM_LOOKUP_AUX_COLS) |ci| {
        const drift = Fp2.mul(aux.lookup_sums[ci], lkp_inv_n);
        for (0..tr.lookup_domain_len) |r| {
            const nxt = (r + 1) % tr.lookup_domain_len;
            const b = lookupBatchAtView(ci, ColsView(Fp){ .cols = &lc.cols, .row = r }, ColsView(Fp){ .cols = &tr.lookup_mult, .row = r }, alpha, gamma);
            try std.testing.expect(evalLogupBatchIdentity(b, aux.lookup_aux[ci][r], aux.lookup_aux[ci][nxt], drift).eql(Fp2.ZERO));
        }
    }

    const ext_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01,
        0x00, 0x01, 0x06, 0x06, 0x01, 0x7F, 0x00, 0x41,
        0x07, 0x0B, 0x07, 0x07, 0x01, 0x03, 'o',  'p',
        's',  0x00, 0x00, 0x0A, 0x0F, 0x01, 0x0D, 0x00,
        0x20, 0x00, 0x20, 0x01, 0x75, 0x20, 0x01, 0x71,
        0x23, 0x00, 0x6A, 0x0B,
    };
    var p2 = try pvk.PreparedProgram.compile(alloc, &ext_wasm);
    defer p2.deinit();
    var ex2 = try vm.TraceVm.executeExport(alloc, &p2, "ops", &.{ -16, 2 });
    defer ex2.deinit();
    var tr2 = try tt.MultiChipTrace.build(alloc, &p2, &ex2);
    defer tr2.deinit();
    var aux2 = try LogupAuxTables.build(alloc, &p2, &tr2, &lc, alpha, gamma);
    defer aux2.deinit();
    const pub2 = try computePublicArgsLogupSum(ex2.export_info, ex2.canonical_args, alpha, gamma);
    try std.testing.expect(Fp2.add(aux2.totalChipSum(), pub2).eql(Fp2.ZERO));

    tr2.lookup_mult[schema.LookupMultCol.AND][0].val += 1;
    var aux2_bad = try LogupAuxTables.build(alloc, &p2, &tr2, &lc, alpha, gamma);
    defer aux2_bad.deinit();
    try std.testing.expect(!Fp2.add(aux2_bad.totalChipSum(), pub2).eql(Fp2.ZERO));

    const pop_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 'p',  0x00, 0x00, 0x0A, 0x07, 0x01, 0x05, 0x00,
        0x20, 0x00, 0x69, 0x0B,
    };
    var p3 = try pvk.PreparedProgram.compile(alloc, &pop_wasm);
    defer p3.deinit();
    var ex3 = try vm.TraceVm.executeExport(alloc, &p3, "p", &.{0x12345678});
    defer ex3.deinit();
    var tr3 = try tt.MultiChipTrace.build(alloc, &p3, &ex3);
    defer tr3.deinit();
    var aux3 = try LogupAuxTables.build(alloc, &p3, &tr3, &lc, alpha, gamma);
    defer aux3.deinit();
    const pub3 = try computePublicArgsLogupSum(ex3.export_info, ex3.canonical_args, alpha, gamma);
    try std.testing.expect(Fp2.add(aux3.totalChipSum(), pub3).eql(Fp2.ZERO));
}
