const std = @import("std");
const gl = @import("goldilocks.zig");
const pvk = @import("wasm_program_vk.zig");
const aw = @import("alu_witness.zig");
const vm = @import("wasm_trace_vm.zig");
const schema = @import("trace_schema.zig");
const helpers = @import("trace_witness_helpers.zig");

pub const Fp = schema.Fp;

const MemEvent = struct {
    space: u8,
    addr: u32,
    mclk: u32,
    is_write: u8,
    limbs: [4]u16,
};

const BitEntry = struct {
    sub_op: u8,
    a: u16,
    b: u16,
    d: u16,
    mult: u64,
};

/// Materialized execution, memory-sorting, bitwise-witness, and lookup-multiplicity tables
/// across all chips required for 2-phase LogUp + STARK proving.
pub const MultiChipTrace = struct {
    allocator: std.mem.Allocator,
    exec_domain_len: usize,
    rom_domain_len: usize,
    init_mem_domain_len: usize,
    lookup_domain_len: usize,
    exec_cols: [schema.NUM_EXEC_MAIN_COLS][]Fp,
    rom_mult: []Fp,
    lookup_mult: [schema.NUM_LOOKUP_MULT_COLS][]Fp,
    pub_arg_mclk0_count: usize,
    total_cpu_steps: usize,
    total_mem_events: usize,
    total_bit_events: usize,

    pub fn build(
        allocator: std.mem.Allocator,
        prog: *const pvk.PreparedProgram,
        exec: *const vm.WasmExecutionTrace,
    ) !MultiChipTrace {
        if (exec.steps.len == 0) return error.EmptyTrace;

        const rom_idx_map = try buildRomIdxMap(allocator, prog.instrs);
        defer allocator.free(rom_idx_map);

        var mem_list: std.ArrayListUnmanaged(MemEvent) = .empty;
        defer mem_list.deinit(allocator);
        try collectMemEvents(allocator, prog, exec, &mem_list);
        std.mem.sort(MemEvent, mem_list.items, {}, lessMemEvent);
        for (1..mem_list.items.len) |i| {
            const prev = mem_list.items[i - 1];
            const curr = mem_list.items[i];
            if (prev.space == curr.space and prev.addr == curr.addr and prev.mclk == curr.mclk) {
                return error.DuplicateMemoryEvent;
            }
        }

        var bit_list: std.ArrayListUnmanaged(BitEntry) = .empty;
        defer bit_list.deinit(allocator);
        try collectUniqueBits(allocator, exec.bit_events, &bit_list);

        const max_active = @max(exec.steps.len, @max(mem_list.items.len, bit_list.items.len));
        const exec_len = @max(pvk.MIN_PREPROCESSED_LEN, std.math.ceilPowerOfTwo(usize, @max(max_active, 1)) catch return error.TraceTooLarge);

        var exec_cols: [schema.NUM_EXEC_MAIN_COLS][]Fp = undefined;
        var alloc_exec: usize = 0;
        errdefer for (exec_cols[0..alloc_exec]) |c| allocator.free(c);
        for (0..schema.NUM_EXEC_MAIN_COLS) |ci| {
            exec_cols[ci] = try allocator.alloc(Fp, exec_len);
            alloc_exec += 1;
            @memset(exec_cols[ci], Fp.ZERO);
        }

        const rom_len = prog.vk.rom_domain_len;
        const rom_mult = try allocator.alloc(Fp, rom_len);
        errdefer allocator.free(rom_mult);
        @memset(rom_mult, Fp.ZERO);

        var lookup_mult: [schema.NUM_LOOKUP_MULT_COLS][]Fp = undefined;
        var alloc_lm: usize = 0;
        errdefer for (lookup_mult[0..alloc_lm]) |c| allocator.free(c);
        for (0..schema.NUM_LOOKUP_MULT_COLS) |ci| {
            lookup_mult[ci] = try allocator.alloc(Fp, schema.LOOKUP_DOMAIN_LEN);
            alloc_lm += 1;
            @memset(lookup_mult[ci], Fp.ZERO);
        }

        populateCpuColumns(&exec_cols, exec_len, prog, exec, rom_idx_map, rom_mult, &lookup_mult);
        populateMemColumns(&exec_cols, mem_list.items, &lookup_mult);
        populateBitColumns(&exec_cols, bit_list.items, &lookup_mult);

        const pub_count = exec.export_info.num_params + exec.export_info.num_declared_locals;
        return .{
            .allocator = allocator,
            .exec_domain_len = exec_len,
            .rom_domain_len = rom_len,
            .init_mem_domain_len = prog.vk.init_mem_domain_len,
            .lookup_domain_len = schema.LOOKUP_DOMAIN_LEN,
            .exec_cols = exec_cols,
            .rom_mult = rom_mult,
            .lookup_mult = lookup_mult,
            .pub_arg_mclk0_count = pub_count,
            .total_cpu_steps = exec.steps.len,
            .total_mem_events = mem_list.items.len,
            .total_bit_events = bit_list.items.len,
        };
    }

    pub fn deinit(self: *MultiChipTrace) void {
        for (self.exec_cols) |c| self.allocator.free(c);
        self.allocator.free(self.rom_mult);
        for (self.lookup_mult) |c| self.allocator.free(c);
    }
};

fn buildRomIdxMap(allocator: std.mem.Allocator, instrs: []const pvk.DecodedInstr) ![]usize {
    const map = try allocator.alloc(usize, instrs.len);
    var cur: usize = 0;
    for (instrs, 0..) |inst, i| {
        map[i] = cur;
        cur += if (inst.opcode == 0x0E) @max(inst.br_cases.len, 1) else 1;
    }
    return map;
}

fn collectMemEvents(
    allocator: std.mem.Allocator,
    prog: *const pvk.PreparedProgram,
    exec: *const vm.WasmExecutionTrace,
    out: *std.ArrayListUnmanaged(MemEvent),
) !void {
    for (prog.init_mem_rows) |row| {
        if (row[pvk.InitMemCol.SEL].val == 0) continue;
        try out.append(allocator, .{
            .space = @intCast(row[pvk.InitMemCol.SPACE].val),
            .addr = @intCast(row[pvk.InitMemCol.ADDR].val),
            .mclk = 0,
            .is_write = 1,
            .limbs = .{
                @intCast(row[pvk.InitMemCol.L0].val),
                @intCast(row[pvk.InitMemCol.L1].val),
                @intCast(row[pvk.InitMemCol.L2].val),
                @intCast(row[pvk.InitMemCol.L3].val),
            },
        });
    }
    const total_locals = exec.export_info.num_params + exec.export_info.num_declared_locals;
    for (0..total_locals) |li| {
        const v: u64 = if (li < exec.canonical_args.len) exec.canonical_args[li] else 0;
        try out.append(allocator, .{
            .space = pvk.SPACE_LOCAL,
            .addr = pvk.MAX_LOCALS_PER_FUNC + @as(u32, @intCast(li)),
            .mclk = 0,
            .is_write = 1,
            .limbs = aw.u64ToU16Limbs(v),
        });
    }
    for (exec.steps) |ev| {
        for (ev.reads) |p| {
            if (!p.valid) continue;
            try out.append(allocator, .{ .space = p.space, .addr = p.addr, .mclk = p.mclk, .is_write = 0, .limbs = p.limbs });
        }
        for (ev.writes) |p| {
            if (!p.valid) continue;
            try out.append(allocator, .{ .space = p.space, .addr = p.addr, .mclk = p.mclk, .is_write = 1, .limbs = p.limbs });
        }
    }
}

fn lessMemEvent(_: void, a: MemEvent, b: MemEvent) bool {
    if (a.space != b.space) return a.space < b.space;
    if (a.addr != b.addr) return a.addr < b.addr;
    return a.mclk < b.mclk;
}

fn collectUniqueBits(
    allocator: std.mem.Allocator,
    events: []const aw.AluBitEvent,
    out: *std.ArrayListUnmanaged(BitEntry),
) !void {
    var index_map: std.AutoHashMapUnmanaged(u64, usize) = .empty;
    defer index_map.deinit(allocator);
    for (events) |e| {
        const key: u64 = (@as(u64, e.sub_op) << 48) | (@as(u64, e.a) << 32) | (@as(u64, e.b) << 16) | e.d;
        if (index_map.get(key)) |idx| {
            out.items[idx].mult += 1;
        } else {
            const idx = out.items.len;
            try index_map.put(allocator, key, idx);
            try out.append(allocator, .{ .sub_op = e.sub_op, .a = e.a, .b = e.b, .d = e.d, .mult = 1 });
        }
    }
}

fn writePort(cols: *[schema.NUM_EXEC_MAIN_COLS][]Fp, row: usize, pc: schema.PortCols, p: aw.MemPortEvent) void {
    if (!p.valid) return;
    cols[pc.en][row] = Fp.ONE;
    cols[pc.space][row] = Fp.init(p.space);
    cols[pc.addr][row] = Fp.init(p.addr);
    cols[pc.l0][row] = Fp.init(p.limbs[0]);
    cols[pc.l1][row] = Fp.init(p.limbs[1]);
    cols[pc.l2][row] = Fp.init(p.limbs[2]);
    cols[pc.l3][row] = Fp.init(p.limbs[3]);
}

fn populateCpuColumns(
    cols: *[schema.NUM_EXEC_MAIN_COLS][]Fp,
    exec_len: usize,
    prog: *const pvk.PreparedProgram,
    exec: *const vm.WasmExecutionTrace,
    rom_idx_map: []const usize,
    rom_mult: []Fp,
    lookup_mult: *[schema.NUM_LOOKUP_MULT_COLS][]Fp,
) void {
    const c = schema.CpuCol;
    const out_limbs = aw.u64ToU16Limbs(exec.output_u64);
    for (exec.steps, 0..) |ev, r| {
        const rom_idx = rom_idx_map[ev.inst_idx] + ev.rom_case_idx;
        const rom = prog.rom_rows[rom_idx];
        rom_mult[rom_idx].val += 1;

        cols[c.SEL_REAL][r] = Fp.ONE;
        const mop: usize = ev.micro_op.slot();
        cols[c.MICRO_OP][r] = Fp.init(mop);
        cols[c.SEL_MICRO0 + mop][r] = Fp.ONE;
        cols[c.MICRO_IDX][r] = Fp.init(ev.micro_idx);
        cols[c.MICRO_LIMIT][r] = Fp.init(ev.micro_limit);
        cols[c.CLK][r] = Fp.init(ev.clk);
        cols[c.PC][r] = Fp.init(ev.pc);
        cols[c.SP][r] = Fp.init(ev.sp);
        cols[c.FP][r] = Fp.init(ev.fp);
        cols[c.BD][r] = Fp.init(ev.bd);
        cols[c.MEM_PAGES][r] = Fp.init(ev.mem_pages);
        cols[c.EA][r] = Fp.init(ev.ea);
        for (0..4) |i| {
            cols[c.OUT0 + i][r] = Fp.init(ev.out_val[i]);
            cols[c.ACC0 + i][r] = Fp.init(ev.acc[i]);
            cols[c.DST0 + i][r] = Fp.init(ev.dst[i]);
            cols[c.ALU_Q0 + i][r] = Fp.init(ev.alu_q[i]);
            cols[c.ALU_R0 + i][r] = Fp.init(ev.alu_r[i]);
            cols[c.CMP_DIFF0 + i][r] = Fp.init(ev.cmp_diff[i]);
            cols[c.MUL_K_LO0 + i][r] = Fp.init(ev.mul_k_lo[i]);
            cols[c.MUL_K_HI0 + i][r] = Fp.init(ev.mul_k_hi[i]);
            cols[c.ALU_CARRY0 + i][r] = Fp.init(ev.alu_carries[i]);
        }
        cols[c.HALTED_HERE][r] = if (ev.halted_here) Fp.ONE else Fp.ZERO;

        cols[c.CASE_IDX][r] = rom[pvk.RomCol.CASE_IDX];
        cols[c.OPCODE][r] = rom[pvk.RomCol.OPCODE];
        cols[c.OP_CLASS][r] = rom[pvk.RomCol.OP_CLASS];
        cols[c.SUB_OP][r] = rom[pvk.RomCol.SUB_OP];
        cols[c.IS_64][r] = rom[pvk.RomCol.IS_64];
        cols[c.IS_SIGNED][r] = rom[pvk.RomCol.IS_SIGNED];
        cols[c.IMM0][r] = rom[pvk.RomCol.IMM0];
        cols[c.IMM1][r] = rom[pvk.RomCol.IMM1];
        cols[c.IMM2][r] = rom[pvk.RomCol.IMM2];
        cols[c.IMM3][r] = rom[pvk.RomCol.IMM3];
        cols[c.FALLTHROUGH_PC][r] = rom[pvk.RomCol.FALLTHROUGH_PC];
        cols[c.TARGET_PC][r] = rom[pvk.RomCol.TARGET_PC];
        cols[c.TARGET_DEPTH][r] = rom[pvk.RomCol.TARGET_DEPTH];
        cols[c.ARITY][r] = rom[pvk.RomCol.ARITY];
        cols[c.CALLEE_PARAMS][r] = rom[pvk.RomCol.CALLEE_PARAMS];
        cols[c.CALLEE_LOCALS][r] = rom[pvk.RomCol.CALLEE_LOCALS];
        cols[c.IS_FUNC_EXIT][r] = rom[pvk.RomCol.IS_FUNC_EXIT];

        const cls_idx: usize = @intCast(rom[pvk.RomCol.OP_CLASS].val);
        cols[c.SEL_CLS0 + cls_idx][r] = Fp.ONE;
        const op_cls: pvk.OpClass = @fromBackingInt(@intCast(cls_idx));
        const sub_op: u8 = @intCast(rom[pvk.RomCol.SUB_OP].val);
        const is_64 = rom[pvk.RomCol.IS_64].val == 1;
        const is_signed = rom[pvk.RomCol.IS_SIGNED].val == 1;
        const is_exec = ev.micro_op == .exec;
        const is_final = if (is_exec) (ev.micro_limit == 0) else (ev.micro_idx + 1 == ev.micro_limit);
        cols[c.IS_FINAL_MICRO][r] = if (is_final) Fp.ONE else Fp.ZERO;

        for (0..4) |pi| writePort(cols, r, c.readPort(pi), ev.reads[pi]);
        for (0..2) |pi| writePort(cols, r, c.writePort(pi), ev.writes[pi]);

        cols[c.EQ_FLAG][r] = Fp.init(ev.eq_flag);
        cols[c.LT_FLAG][r] = Fp.init(ev.lt_flag);
        cols[c.POW2_S][r] = Fp.init(ev.pow2_s);
        cols[c.SHIFT_QTOP][r] = Fp.init(ev.shift_qtop);
        cols[c.IS_DEFAULT_BR][r] = Fp.init(ev.is_default_br);
        cols[c.INV_LO][r] = ev.inv_lo;
        cols[c.INV_HI][r] = ev.inv_hi;
        cols[c.INV_NZ_X][r] = ev.inv_nz_x;

        const opcode: u8 = @intCast(rom[pvk.RomCol.OPCODE].val);
        const dst_limbs: [4]u16 = if (ev.micro_op == .store_limb)
            .{ ev.acc[0], 0, 0, 0 }
        else if (is_exec and (opcode == 0x02 or opcode == 0x03 or opcode == 0x04 or opcode == 0x10 or opcode == 0x11) and ev.writes[0].valid)
            ev.writes[0].limbs
        else
            ev.dst;
        for (0..4) |i| cols[c.DST0 + i][r] = Fp.init(dst_limbs[i]);
        helpers.writeLimbBytes(cols, r, c.DST_BYTES0, dst_limbs, true, lookup_mult);
        helpers.populateClassSpecificWitness(cols, r, ev, rom, op_cls, sub_op, is_64, is_signed, lookup_mult);
    }

    for (exec.steps.len..exec_len) |r| {
        for (0..4) |i| cols[c.OUT0 + i][r] = Fp.init(out_limbs[i]);
    }
}

fn populateMemColumns(
    cols: *[schema.NUM_EXEC_MAIN_COLS][]Fp,
    events: []const MemEvent,
    lookup_mult: *[schema.NUM_LOOKUP_MULT_COLS][]Fp,
) void {
    const base = schema.NUM_CPU_COLS;
    const mc = schema.MemCol;
    for (events, 0..) |ev, i| {
        cols[base + mc.SEL][i] = Fp.ONE;
        cols[base + mc.SPACE][i] = Fp.init(ev.space);
        cols[base + mc.ADDR][i] = Fp.init(ev.addr);
        cols[base + mc.MCLK][i] = Fp.init(ev.mclk);
        cols[base + mc.IS_WRITE][i] = Fp.init(ev.is_write);
        cols[base + mc.L0][i] = Fp.init(ev.limbs[0]);
        cols[base + mc.L1][i] = Fp.init(ev.limbs[1]);
        cols[base + mc.L2][i] = Fp.init(ev.limbs[2]);
        cols[base + mc.L3][i] = Fp.init(ev.limbs[3]);

        const is_new_addr = if (i == 0) true else (events[i - 1].space != ev.space or events[i - 1].addr != ev.addr);
        if (is_new_addr and ev.is_write == 0) cols[base + mc.IS_NEW_READ][i] = Fp.ONE;

        if (i + 1 < events.len) {
            const nxt = events[i + 1];
            const eq_space = ev.space == nxt.space;
            const eq_addr = eq_space and ev.addr == nxt.addr;
            cols[base + mc.EQ_SPACE][i] = if (eq_space) Fp.ONE else Fp.ZERO;
            cols[base + mc.EQ_ADDR][i] = if (eq_addr) Fp.ONE else Fp.ZERO;
            const diff: u32 = if (!eq_space) nxt.space - ev.space - 1 else if (!eq_addr) nxt.addr - ev.addr - 1 else nxt.mclk - ev.mclk - 1;
            cols[base + mc.DIFF_L0][i] = Fp.init(diff & 0xFFFF);
            cols[base + mc.DIFF_L1][i] = Fp.init((diff >> 16) & 0xFFFF);
            for (0..4) |bi| {
                const bv: u64 = (diff >> @intCast(bi * 8)) & 0xFF;
                cols[base + mc.DIFF_B0 + bi][i] = Fp.init(bv);
                helpers.incU8(lookup_mult, bv);
            }
        } else {
            // Last active row has DIFF_B0..3 == 0, which still emits U8(0) in MemAux.
            for (0..4) |_| helpers.incU8(lookup_mult, 0);
        }
    }
}

fn populateBitColumns(
    cols: *[schema.NUM_EXEC_MAIN_COLS][]Fp,
    bits: []const BitEntry,
    lookup_mult: *[schema.NUM_LOOKUP_MULT_COLS][]Fp,
) void {
    const base = schema.NUM_CPU_COLS + schema.NUM_MEM_COLS;
    const bc = schema.BitCol;
    for (bits, 0..) |entry, i| {
        cols[base + bc.SEL][i] = Fp.ONE;
        cols[base + bc.MULT][i] = Fp.init(entry.mult);
        cols[base + bc.SUB_OP][i] = Fp.init(entry.sub_op);
        cols[base + bc.A][i] = Fp.init(entry.a);
        cols[base + bc.B][i] = Fp.init(entry.b);
        cols[base + bc.D][i] = Fp.init(entry.d);

        const mcol: usize = switch (entry.sub_op) {
            0 => schema.LookupMultCol.AND,
            1 => schema.LookupMultCol.OR,
            else => schema.LookupMultCol.XOR,
        };
        for (0..4) |ni| {
            const sh: u4 = @intCast(ni * 4);
            const a4: u64 = (entry.a >> sh) & 0xF;
            const b4: u64 = (entry.b >> sh) & 0xF;
            const r4: u64 = (entry.d >> sh) & 0xF;
            cols[base + bc.AN0 + ni][i] = Fp.init(a4);
            cols[base + bc.BN0 + ni][i] = Fp.init(b4);
            cols[base + bc.RN0 + ni][i] = Fp.init(r4);
            lookup_mult[mcol][@intCast(a4 + 16 * b4)].val += 1;
        }
    }
}

fn sumCol(col: []const Fp) u64 {
    var s: u64 = 0;
    for (col) |x| s += x.val;
    return s;
}

test "multi-chip trace preserves exact LogUp multiplicity balances across all instructions" {
    const alloc = std.testing.allocator;
    const complex_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x0A, 0x02, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x60, 0x00, 0x01, 0x7E, 0x03, 0x03, 0x02, 0x00, 0x01, 0x05, 0x04, 0x01, 0x01, 0x01, 0x04, 0x06,
        0x06, 0x01, 0x7F, 0x01, 0x41, 0x05, 0x0B, 0x07, 0x07, 0x01, 0x03, 'r',  'u',  'n',  0x00, 0x00,
        0x0A, 0x33, 0x02, 0x2C, 0x00, 0x41, 0x20, 0x20, 0x00, 0x36, 0x02, 0x00, 0x41, 0x20, 0x28, 0x02,
        0x00, 0x41, 0x02, 0x76, 0x41, 0x03, 0x71, 0x23, 0x00, 0x6A, 0x10, 0x01, 0xA7, 0x6A, 0x41, 0x7D,
        0x6D, 0x02, 0x40, 0x20, 0x00, 0x0E, 0x01, 0x00, 0x00, 0x0B, 0x41, 0x01, 0x40, 0x00, 0x1A, 0x0B,
        0x04, 0x00, 0x42, 0x11, 0x0B,
    };
    var prog = try pvk.PreparedProgram.compile(alloc, &complex_wasm);
    defer prog.deinit();
    var exec = try vm.TraceVm.executeExport(alloc, &prog, "run", &.{16});
    defer exec.deinit();

    var tr = try MultiChipTrace.build(alloc, &prog, &exec);
    defer tr.deinit();

    const c = schema.CpuCol;
    const mb = schema.NUM_CPU_COLS;
    const bb = schema.NUM_CPU_COLS + schema.NUM_MEM_COLS;

    try std.testing.expectEqual(@as(u64, tr.total_cpu_steps), sumCol(tr.rom_mult));

    var cpu_ports: u64 = 0;
    for (0..tr.exec_domain_len) |r| {
        for (0..4) |pi| cpu_ports += tr.exec_cols[c.readPort(pi).en][r].val;
        for (0..2) |pi| cpu_ports += tr.exec_cols[c.writePort(pi).en][r].val;
    }
    var init_rows: u64 = 0;
    for (prog.init_mem_rows) |row| init_rows += row[pvk.InitMemCol.SEL].val;
    const mem_rows = sumCol(tr.exec_cols[mb + schema.MemCol.SEL]);
    try std.testing.expectEqual(cpu_ports + init_rows + tr.pub_arg_mclk0_count, mem_rows);

    var cpu_bits: u64 = 0;
    for (0..tr.exec_domain_len) |r| {
        cpu_bits += 2 * tr.exec_cols[c.EN_BIT_LO][r].val + 2 * tr.exec_cols[c.EN_BIT_HI][r].val;
    }
    try std.testing.expectEqual(cpu_bits, sumCol(tr.exec_cols[bb + schema.BitCol.MULT]));

    const nib_total = sumCol(tr.lookup_mult[schema.LookupMultCol.AND]) + sumCol(tr.lookup_mult[schema.LookupMultCol.OR]) + sumCol(tr.lookup_mult[schema.LookupMultCol.XOR]);
    try std.testing.expectEqual(4 * tr.total_bit_events, nib_total);

    var expected_u8: u64 = 0;
    for (0..tr.exec_domain_len) |r| {
        if (tr.exec_cols[c.SEL_REAL][r].val == 1) {
            expected_u8 += 8;
            expected_u8 += 8 * tr.exec_cols[c.EN_CMP_BYTES][r].val;
            expected_u8 += 8 * tr.exec_cols[c.EN_Q_BYTES][r].val;
            expected_u8 += 8 * tr.exec_cols[c.EN_R_BYTES][r].val;
            expected_u8 += 12 * tr.exec_cols[c.EN_MUL_K][r].val;
            expected_u8 += 3 * tr.exec_cols[c.EN_SIGN_A][r].val;
            expected_u8 += 3 * tr.exec_cols[c.EN_SIGN_X][r].val;
            expected_u8 += 3 * tr.exec_cols[c.EN_SHIFT_BYTES][r].val;
            expected_u8 += tr.exec_cols[c.EN_SHIFT_I32][r].val;
            expected_u8 += 8 * tr.exec_cols[c.EN_ACC_BYTES][r].val;
        }
        expected_u8 += 4 * tr.exec_cols[mb + schema.MemCol.SEL][r].val;
    }
    try std.testing.expectEqual(expected_u8, sumCol(tr.lookup_mult[schema.LookupMultCol.U8]));
    try std.testing.expectEqual(sumCol(tr.exec_cols[c.EN_POW2]), sumCol(tr.lookup_mult[schema.LookupMultCol.POW2]));
}
