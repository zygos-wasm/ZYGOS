const std = @import("std");
const gl = @import("goldilocks.zig");
const pvk = @import("wasm_program_vk.zig");
const schema = @import("trace_schema.zig");
const cpu = @import("air_cpu.zig");
const logup = @import("logup.zig");
const vm = @import("wasm_trace_vm.zig");
const tt = @import("trace_table.zig");
const ac = @import("air_constraints.zig");

const Fp = ac.Fp;
const Fp2 = ac.Fp2;
const ChallengeSet = ac.ChallengeSet;
const OodView = ac.OodView;
const RlcFolder = ac.RlcFolder;

fn extendCols(comptime Elem: type, alloc: std.mem.Allocator, src: []const []const Elem, blowup: usize, shift: Fp) ![][]Elem {
    const out = try alloc.alloc([]Elem, src.len);
    errdefer alloc.free(out);
    try gl.extendColsParallel(Elem, alloc, src, out, blowup, shift);
    return out;
}

fn freeCols(comptime Elem: type, alloc: std.mem.Allocator, cols: [][]Elem) void {
    for (cols) |c| alloc.free(c);
    alloc.free(cols);
}

fn evalAllChipConstraintsForTest(
    alloc: std.mem.Allocator,
    prog: *const pvk.PreparedProgram,
    lc: *const schema.LookupTableData,
    exec: *const vm.WasmExecutionTrace,
    tr: *const tt.MultiChipTrace,
    aux: *const logup.LogupAuxTables,
    ch: ChallengeSet,
) !void {
    const shift = Fp.init(gl.GENERATOR);
    const pub_in: cpu.PublicBoundaryInputs = .{
        .entry_pc = exec.export_info.entry_pc,
        .init_pages = prog.vk.init_pages,
        .max_pages = prog.vk.max_pages,
        .expected_output = blk: {
            const l = pvk.u64ToLimbs(exec.output_u64);
            break :blk .{ l[0], l[1], l[2], l[3] };
        },
        .exec_domain_len = tr.exec_domain_len,
        .rom_domain_len = tr.rom_domain_len,
        .init_domain_len = tr.init_mem_domain_len,
        .lookup_domain_len = tr.lookup_domain_len,
    };
    const b = schema.FRI_BLOWUP;

    const main_l = try extendCols(Fp, alloc, &tr.exec_cols, b, shift);
    defer freeCols(Fp, alloc, main_l);
    const exec_a = try extendCols(Fp2, alloc, &aux.exec_aux, b, shift);
    defer freeCols(Fp2, alloc, exec_a);
    const exec_d = try ac.buildDrifts(alloc, &aux.exec_sums, tr.exec_domain_len);
    defer alloc.free(exec_d);
    var qc_exec = try ac.computeChipQuotientChunksLde(alloc, tr.exec_domain_len, b, shift, ch, .{ .exec = .{
        .main_ldes = main_l,
        .aux_ldes = exec_a,
        .pub_in = pub_in,
        .drifts = exec_d,
    } });
    defer for (&qc_exec) |c| alloc.free(c);

    const rom_l = try extendCols(Fp, alloc, &prog.rom_cols, b, shift);
    defer freeCols(Fp, alloc, rom_l);
    const rmult_l = try extendCols(Fp, alloc, &[_][]const Fp{tr.rom_mult}, b, shift);
    defer freeCols(Fp, alloc, rmult_l);
    const rom_a = try extendCols(Fp2, alloc, &aux.rom_aux, b, shift);
    defer freeCols(Fp2, alloc, rom_a);
    const rom_d = try ac.buildDrifts(alloc, &aux.rom_sums, tr.rom_domain_len);
    defer alloc.free(rom_d);
    var qc_rom = try ac.computeChipQuotientChunksLde(alloc, tr.rom_domain_len, b, shift, ch, .{ .rom = .{
        .rom_ldes = rom_l,
        .mult_ldes = rmult_l,
        .aux_ldes = rom_a,
        .drift = rom_d[0],
    } });
    defer for (&qc_rom) |c| alloc.free(c);

    const init_l = try extendCols(Fp, alloc, &prog.init_mem_cols, b, shift);
    defer freeCols(Fp, alloc, init_l);
    const init_a = try extendCols(Fp2, alloc, &aux.init_aux, b, shift);
    defer freeCols(Fp2, alloc, init_a);
    const init_d = try ac.buildDrifts(alloc, &aux.init_sums, tr.init_mem_domain_len);
    defer alloc.free(init_d);
    var qc_init = try ac.computeChipQuotientChunksLde(alloc, tr.init_mem_domain_len, b, shift, ch, .{ .init_mem = .{
        .init_ldes = init_l,
        .aux_ldes = init_a,
        .drift = init_d[0],
    } });
    defer for (&qc_init) |c| alloc.free(c);

    const cnst_l = try extendCols(Fp, alloc, &lc.cols, b, shift);
    defer freeCols(Fp, alloc, cnst_l);
    const lmult_l = try extendCols(Fp, alloc, &tr.lookup_mult, b, shift);
    defer freeCols(Fp, alloc, lmult_l);
    const lkp_a = try extendCols(Fp2, alloc, &aux.lookup_aux, b, shift);
    defer freeCols(Fp2, alloc, lkp_a);
    const lkp_d = try ac.buildDrifts(alloc, &aux.lookup_sums, tr.lookup_domain_len);
    defer alloc.free(lkp_d);
    var qc_lkp = try ac.computeChipQuotientChunksLde(alloc, tr.lookup_domain_len, b, shift, ch, .{ .lookup = .{
        .cnst_ldes = cnst_l,
        .mult_ldes = lmult_l,
        .aux_ldes = lkp_a,
        .drifts = lkp_d,
    } });
    defer for (&qc_lkp) |c| alloc.free(c);
}

test "all four chips produce exact degree-<4N quotient polynomials over Fp2 coset LDE" {
    const alloc = std.testing.allocator;
    const ops_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01, 0x06, 0x06, 0x01, 0x7F, 0x00, 0x41, 0x07, 0x0B,
        0x07, 0x07, 0x01, 0x03, 'o',  'p',  's',  0x00, 0x00, 0x0A, 0x15, 0x01, 0x13, 0x00, 0x41, 0x20, 0x28,
        0x02, 0x00, 0x20, 0x00, 0x6A, 0x20, 0x01, 0x75, 0x20, 0x01, 0x71, 0x23, 0x00, 0x6A, 0x0B,
    };
    var prog = try pvk.PreparedProgram.compile(alloc, &ops_wasm);
    defer prog.deinit();
    var lc = try schema.LookupTableData.build(alloc);
    defer lc.deinit(alloc);
    var exec = try vm.TraceVm.executeExport(alloc, &prog, "ops", &.{ -16, 3 });
    defer exec.deinit();
    var tr = try tt.MultiChipTrace.build(alloc, &prog, &exec);
    defer tr.deinit();

    const ch: ChallengeSet = .{
        .alpha = Fp2.init(Fp.init(1337), Fp.init(4201)),
        .gamma = Fp2.init(Fp.init(99991), Fp.init(77773)),
        .air_beta = Fp2.init(Fp.init(31337), Fp.init(65537)),
        .rho_trans = Fp2.init(Fp.init(19283), Fp.init(47561)),
        .rho_b0 = Fp2.init(Fp.init(58391), Fp.init(10429)),
        .rho_blast = Fp2.init(Fp.init(73819), Fp.init(29401)),
    };
    var aux = try logup.LogupAuxTables.build(alloc, &prog, &tr, &lc, ch.alpha, ch.gamma);
    defer aux.deinit();
    try evalAllChipConstraintsForTest(alloc, &prog, &lc, &exec, &tr, &aux, ch);

    // Verify OOD identity evalQuotientFromFolder(f, z, N) == sum_{c=0}^3 z^(c*N) Q_c(z).
    {
        const b = schema.FRI_BLOWUP;
        const shift = Fp.init(gl.GENERATOR);
        const inv_shift = Fp.inv(shift);
        const main_l = try extendCols(Fp, alloc, &tr.exec_cols, b, shift);
        defer freeCols(Fp, alloc, main_l);
        const exec_a = try extendCols(Fp2, alloc, &aux.exec_aux, b, shift);
        defer freeCols(Fp2, alloc, exec_a);
        const exec_d = try ac.buildDrifts(alloc, &aux.exec_sums, tr.exec_domain_len);
        defer alloc.free(exec_d);
        const l = pvk.u64ToLimbs(exec.output_u64);
        const pub_in: cpu.PublicBoundaryInputs = .{
            .entry_pc = exec.export_info.entry_pc,
            .init_pages = prog.vk.init_pages,
            .max_pages = prog.vk.max_pages,
            .expected_output = .{ l[0], l[1], l[2], l[3] },
            .exec_domain_len = tr.exec_domain_len,
            .rom_domain_len = tr.rom_domain_len,
            .init_domain_len = tr.init_mem_domain_len,
            .lookup_domain_len = tr.lookup_domain_len,
        };
        var qc = try ac.computeChipQuotientChunksLde(alloc, tr.exec_domain_len, b, shift, ch, .{ .exec = .{
            .main_ldes = main_l,
            .aux_ldes = exec_a,
            .pub_in = pub_in,
            .drifts = exec_d,
        } });
        defer for (&qc) |c| alloc.free(c);

        const z = Fp2.init(Fp.init(0x123456789ABCDEF), Fp.init(0x987654321));
        const w_n = gl.getRootOfUnity(@intCast(@ctz(tr.exec_domain_len)));
        const z_nxt = z.mulFp(w_n);
        var m_cur: [schema.NUM_EXEC_MAIN_COLS]Fp2 = undefined;
        var m_nxt: [schema.NUM_EXEC_MAIN_COLS]Fp2 = undefined;
        var a_cur_v: [schema.NUM_EXEC_AUX_COLS]Fp2 = undefined;
        var a_nxt_v: [schema.NUM_EXEC_AUX_COLS]Fp2 = undefined;
        const c_buf = try alloc.alloc(Fp, tr.exec_domain_len);
        defer alloc.free(c_buf);
        const c2_buf = try alloc.alloc(Fp2, tr.exec_domain_len);
        defer alloc.free(c2_buf);
        for (0..schema.NUM_EXEC_MAIN_COLS) |ci| {
            @memcpy(c_buf, tr.exec_cols[ci]);
            gl.inttInPlace(c_buf);
            m_cur[ci] = gl.evalBasePolyAtFp2(c_buf, z);
            m_nxt[ci] = gl.evalBasePolyAtFp2(c_buf, z_nxt);
        }
        for (0..schema.NUM_EXEC_AUX_COLS) |ci| {
            @memcpy(c2_buf, aux.exec_aux[ci]);
            gl.inttInPlaceFp2(c2_buf);
            a_cur_v[ci] = gl.evalExtPolyAtFp2(c2_buf, z);
            a_nxt_v[ci] = gl.evalExtPolyAtFp2(c2_buf, z_nxt);
        }
        var f_ood = RlcFolder.init(ch);
        ac.evalExecChip(&f_ood, OodView{ .vals = &m_cur }, OodView{ .vals = &m_nxt }, OodView{ .vals = &a_cur_v }, OodView{ .vals = &a_nxt_v }, pub_in, ch, exec_d);
        const q_ood = try ac.evalQuotientFromFolder(f_ood, z, tr.exec_domain_len);

        const q_full = try alloc.alloc(Fp2, tr.exec_domain_len * b);
        defer alloc.free(q_full);
        var q_recomb = Fp2.ZERO;
        var z_pow = Fp2.ONE;
        const z_n = Fp2.pow(z, tr.exec_domain_len);
        for (0..4) |ci| {
            @memcpy(q_full, qc[ci]);
            gl.inttInPlaceFp2(q_full);
            var sp = Fp.ONE;
            for (0..tr.exec_domain_len) |k| {
                q_full[k] = q_full[k].mulFp(sp);
                sp = Fp.mul(sp, inv_shift);
            }
            const eval_c = gl.evalExtPolyAtFp2(q_full[0..tr.exec_domain_len], z);
            q_recomb = q_recomb.add(eval_c.mul(z_pow));
            z_pow = z_pow.mul(z_n);
        }
        try std.testing.expect(q_ood.eql(q_recomb));
    }

    // Mutate uninitialized RAM read + padding ROM/POW2/LogUp aux -> all must fail quotient check.
    const mb = schema.NUM_CPU_COLS;
    var r_new_read: usize = 0;
    for (0..tr.exec_domain_len) |r| if (tr.exec_cols[mb + schema.MemCol.IS_NEW_READ][r].val == 1) {
        r_new_read = r;
        break;
    };
    const orig_l0 = tr.exec_cols[mb + schema.MemCol.L0][r_new_read];
    tr.exec_cols[mb + schema.MemCol.L0][r_new_read] = Fp.init(42);
    try std.testing.expectError(error.NonZeroQuotientRemainder, evalAllChipConstraintsForTest(alloc, &prog, &lc, &exec, &tr, &aux, ch));
    tr.exec_cols[mb + schema.MemCol.L0][r_new_read] = orig_l0;

    tr.rom_mult[tr.rom_domain_len - 1] = Fp.ONE;
    try std.testing.expectError(error.NonZeroQuotientRemainder, evalAllChipConstraintsForTest(alloc, &prog, &lc, &exec, &tr, &aux, ch));
    tr.rom_mult[tr.rom_domain_len - 1] = Fp.ZERO;

    tr.lookup_mult[schema.LookupMultCol.POW2][200] = Fp.ONE;
    try std.testing.expectError(error.NonZeroQuotientRemainder, evalAllChipConstraintsForTest(alloc, &prog, &lc, &exec, &tr, &aux, ch));
    tr.lookup_mult[schema.LookupMultCol.POW2][200] = Fp.ZERO;

    aux.exec_aux[0][0] = aux.exec_aux[0][0].add(Fp2.ONE);
    try std.testing.expectError(error.NonZeroQuotientRemainder, evalAllChipConstraintsForTest(alloc, &prog, &lc, &exec, &tr, &aux, ch));
}

test "mem, bit, and logup constraints have degree at most 5 and reject chip forgeries" {
    const alloc = std.testing.allocator;
    const total_cols = schema.NUM_EXEC_MAIN_COLS + schema.NUM_EXEC_AUX_COLS;
    const a_cur = try alloc.alloc(Fp2, total_cols);
    defer alloc.free(a_cur);
    const b_cur = try alloc.alloc(Fp2, total_cols);
    defer alloc.free(b_cur);
    const a_nxt = try alloc.alloc(Fp2, total_cols);
    defer alloc.free(a_nxt);
    const b_nxt = try alloc.alloc(Fp2, total_cols);
    defer alloc.free(b_nxt);
    const pt_cur = try alloc.alloc(Fp2, total_cols);
    defer alloc.free(pt_cur);
    const pt_nxt = try alloc.alloc(Fp2, total_cols);
    defer alloc.free(pt_nxt);

    var prng = std.Random.DefaultPrng.init(0xA5A5F0F012345678);
    const rng = prng.random();
    for (0..total_cols) |i| {
        a_cur[i] = .{ .c0 = Fp.init(rng.int(u64)), .c1 = Fp.init(rng.int(u64)) };
        b_cur[i] = .{ .c0 = Fp.init(rng.int(u64)), .c1 = Fp.init(rng.int(u64)) };
        a_nxt[i] = .{ .c0 = Fp.init(rng.int(u64)), .c1 = Fp.init(rng.int(u64)) };
        b_nxt[i] = .{ .c0 = Fp.init(rng.int(u64)), .c1 = Fp.init(rng.int(u64)) };
    }
    const ch: ChallengeSet = .{
        .alpha = Fp2.init(Fp.init(71), Fp.init(83)),
        .gamma = Fp2.init(Fp.init(193), Fp.init(257)),
        .air_beta = Fp2.init(Fp.init(619), Fp.init(991)),
        .rho_trans = Fp2.init(Fp.init(1009), Fp.init(2017)),
        .rho_b0 = Fp2.init(Fp.init(3011), Fp.init(4003)),
        .rho_blast = Fp2.init(Fp.init(5009), Fp.init(6007)),
    };
    const weights = [_]struct { neg: bool, c: u64 }{
        .{ .neg = false, .c = 1 }, .{ .neg = true, .c = 6 },   .{ .neg = false, .c = 15 },
        .{ .neg = true, .c = 20 }, .{ .neg = false, .c = 15 }, .{ .neg = true, .c = 6 },
        .{ .neg = false, .c = 1 },
    };
    const pub_in: cpu.PublicBoundaryInputs = .{
        .entry_pc = 1,
        .init_pages = 1,
        .max_pages = 2,
        .expected_output = .{ Fp.ONE, Fp.ZERO, Fp.ZERO, Fp.ZERO },
        .exec_domain_len = 64,
        .rom_domain_len = 32,
        .init_domain_len = 16,
        .lookup_domain_len = 256,
    };
    var drifts: [schema.NUM_EXEC_AUX_COLS]Fp2 = undefined;
    for (0..drifts.len) |i| drifts[i] = Fp2.init(Fp.init(11 + i), Fp.init(23 + i));

    var diff_same = Fp2.ZERO;
    var diff_trans = Fp2.ZERO;
    var diff_b0 = Fp2.ZERO;
    var diff_blast = Fp2.ZERO;
    for (0..7) |ti| {
        const tf = Fp.init(ti);
        for (0..total_cols) |i| {
            pt_cur[i] = a_cur[i].add(b_cur[i].mulFp(tf));
            pt_nxt[i] = a_nxt[i].add(b_nxt[i].mulFp(tf));
        }
        const wf = Fp.init(weights[ti].c);
        const w = Fp2{ .c0 = if (weights[ti].neg) wf.neg() else wf, .c1 = Fp.ZERO };
        var f = RlcFolder.init(ch);
        ac.evalExecChip(
            &f,
            OodView{ .vals = pt_cur[0..schema.NUM_EXEC_MAIN_COLS] },
            OodView{ .vals = pt_nxt[0..schema.NUM_EXEC_MAIN_COLS] },
            OodView{ .vals = pt_cur[schema.NUM_EXEC_MAIN_COLS..] },
            OodView{ .vals = pt_nxt[schema.NUM_EXEC_MAIN_COLS..] },
            pub_in,
            ch,
            &drifts,
        );
        diff_same = Fp2.add(diff_same, Fp2.mul(f.acc_same, w));
        diff_trans = Fp2.add(diff_trans, Fp2.mul(f.acc_trans, w));
        diff_b0 = Fp2.add(diff_b0, Fp2.mul(f.acc_b0, w));
        diff_blast = Fp2.add(diff_blast, Fp2.mul(f.acc_blast, w));
    }
    try std.testing.expect(diff_same.eql(Fp2.ZERO));
    try std.testing.expect(diff_trans.eql(Fp2.ZERO));
    try std.testing.expect(diff_b0.eql(Fp2.ZERO));
    try std.testing.expect(diff_blast.eql(Fp2.ZERO));

    // Row-level forgery checks on MemCol & BitCol (RAW violation, EQ_ADDR w/o EQ_SPACE, BitCol invalid SUB_OP & nibble mismatch).
    const ram_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01, 0x07, 0x05, 0x01, 0x01, 'r',  0x00,
        0x00, 0x0A, 0x13, 0x01, 0x11, 0x00, 0x41, 0x10, 0x41, 0x2A, 0x36, 0x02, 0x00, 0x41, 0x10,
        0x28, 0x02, 0x00, 0x41, 0x0F, 0x71, 0x0B,
    };
    var prog = try pvk.PreparedProgram.compile(alloc, &ram_wasm);
    defer prog.deinit();
    var lc = try schema.LookupTableData.build(alloc);
    defer lc.deinit(alloc);
    var exec = try vm.TraceVm.executeExport(alloc, &prog, "r", &.{});
    defer exec.deinit();
    var tr = try tt.MultiChipTrace.build(alloc, &prog, &exec);
    defer tr.deinit();
    var aux = try logup.LogupAuxTables.build(alloc, &prog, &tr, &lc, ch.alpha, ch.gamma);
    defer aux.deinit();
    try evalAllChipConstraintsForTest(alloc, &prog, &lc, &exec, &tr, &aux, ch);

    const mb = schema.NUM_CPU_COLS;
    const bb = mb + schema.NUM_MEM_COLS;
    const mc = schema.MemCol;
    const bc = schema.BitCol;
    var r_eq: ?usize = null;
    for (0..tr.exec_domain_len - 1) |r| {
        if (tr.exec_cols[mb + mc.SEL][r].val == 1 and tr.exec_cols[mb + mc.EQ_ADDR][r].val == 1 and tr.exec_cols[mb + mc.IS_WRITE][r + 1].val == 0) {
            r_eq = r;
            break;
        }
    }
    const re = r_eq.?;
    const mutations = [_]struct { row: usize, col: usize, new_val: u64 }{
        .{ .row = re + 1, .col = mb + mc.L0, .new_val = tr.exec_cols[mb + mc.L0][re + 1].val + 1 },
        .{ .row = re, .col = mb + mc.EQ_SPACE, .new_val = 0 },
        .{ .row = re + 1, .col = mb + mc.IS_NEW_READ, .new_val = 1 },
        .{ .row = 0, .col = bb + bc.SUB_OP, .new_val = 3 },
        .{ .row = 0, .col = bb + bc.D, .new_val = tr.exec_cols[bb + bc.D][0].val ^ 1 },
    };
    for (mutations) |m| {
        const orig = tr.exec_cols[m.col][m.row];
        tr.exec_cols[m.col][m.row] = Fp.init(m.new_val);
        try std.testing.expectError(error.NonZeroQuotientRemainder, evalAllChipConstraintsForTest(alloc, &prog, &lc, &exec, &tr, &aux, ch));
        tr.exec_cols[m.col][m.row] = orig;
    }
}
