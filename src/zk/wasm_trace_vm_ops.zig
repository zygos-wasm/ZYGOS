const std = @import("std");
const dec = @import("wasm_decoder.zig");
const pvk = @import("wasm_program_vk.zig");
const aw = @import("alu_witness.zig");
const vm_mod = @import("wasm_trace_vm.zig");

const TraceVm = vm_mod.TraceVm;
const CpuStepEvent = aw.CpuStepEvent;
const u64ToU16Limbs = aw.u64ToU16Limbs;
const u16LimbsToU64 = aw.u16LimbsToU64;

pub fn execCallIndirect(self: *TraceVm, inst: pvk.DecodedInstr, ev: *CpuStepEvent) !void {
    const elem_raw = try self.peekFromTop(0);
    const elem_idx: u32 = @truncate(elem_raw);
    ev.op0 = u64ToU16Limbs(elem_raw);
    TraceVm.recordRead(ev, 0, pvk.SPACE_STACK, self.sp - 1, elem_raw);
    if (elem_idx >= self.prog.table_elems.len) return error.UndefinedElement;
    const fidx = self.prog.table_elems[elem_idx] orelse return error.UninitializedElement;
    const callee = self.prog.funcs[fidx];
    const expected_ft = self.prog.types[@intCast(inst.imm_u64)];
    const actual_ft = self.prog.types[callee.type_idx];
    if (!std.mem.eql(dec.ValType, expected_ft.params, actual_ft.params) or
        !std.mem.eql(dec.ValType, expected_ft.results, actual_ft.results))
    {
        return error.IndirectCallTypeMismatch;
    }
    const sig_id: u16 = @intCast(inst.imm_u64);
    const table_val: u64 = (@as(u64, callee.entry_pc)) |
        (@as(u64, callee.total_locals) << 32) |
        ((@as(u64, sig_id) + 1) << 48);
    TraceVm.recordRead(ev, 1, pvk.SPACE_TABLE, elem_idx, table_val);

    var target_inst = inst;
    target_inst.target_pc = callee.entry_pc;
    target_inst.callee_params = callee.num_params;
    target_inst.callee_locals = callee.total_locals;
    target_inst.arity = callee.result_arity;
    ev.rom_case_idx = 0;
    ev.acc = .{ @intCast(callee.entry_pc & 0xFFFF), @intCast((callee.entry_pc >> 16) & 0xFFFF), 0, 0 };
    try execCall(self, target_inst, ev);
}

pub fn execCall(self: *TraceVm, inst: pvk.DecodedInstr, ev: *CpuStepEvent) !void {
    if (self.fp + 1 >= pvk.MAX_CALL_DEPTH) return error.CallStackOverflow;
    const pop_extra: u32 = if (inst.opcode == 0x11) 1 else 0;
    if (self.sp < inst.callee_params + pop_extra) return error.StackUnderflow;
    const new_fp = self.fp + 1;
    const caller_sp = self.sp - pop_extra - inst.callee_params;
    const caller_pc = inst.fallthrough_pc;
    try self.call_stack.put(self.allocator, new_fp, .{ .caller_pc = caller_pc, .caller_sp = caller_sp, .caller_bd = self.bd, .result_arity = inst.arity });
    const s0 = (@as(u64, caller_pc & 0xFFFF)) | (@as(u64, caller_pc >> 16) << 16) | (@as(u64, caller_sp & 0xFFFF) << 32) | (@as(u64, caller_sp >> 16) << 48);
    const s1 = @as(u64, self.bd) | (@as(u64, inst.arity) << 16);
    TraceVm.recordWrite(ev, 0, pvk.SPACE_CALL_STACK, new_fp * 2, s0);
    TraceVm.recordWrite(ev, 1, pvk.SPACE_CALL_STACK, new_fp * 2 + 1, s1);

    if (inst.callee_locals == 0) {
        self.sp = caller_sp;
        self.fp = new_fp;
        self.bd = 0;
        self.pc = inst.target_pc;
        try self.pushStep(ev);
        return;
    }
    ev.micro_limit = @intCast(inst.callee_locals);
    try self.pushStep(ev);

    for (0..inst.callee_locals) |k| {
        var mev = CpuStepEvent{
            .clk = self.clk,
            .micro_op = .call_param,
            .micro_idx = @intCast(k),
            .micro_limit = @intCast(inst.callee_locals),
            .pc = inst.pc,
            .sp = self.sp,
            .fp = self.fp,
            .bd = self.bd,
            .mem_pages = self.mem_pages,
            .inst_idx = ev.inst_idx,
            .rom_case_idx = ev.rom_case_idx,
            .acc = if (inst.opcode == 0x11) ev.acc else .{ 0, 0, 0, 0 },
        };
        const laddr = TraceVm.localAddr(new_fp, @intCast(k));
        var v: u64 = 0;
        if (k < inst.callee_params) {
            const saddr = caller_sp + @as(u32, @intCast(k));
            v = try self.readStackAt(saddr);
            TraceVm.recordRead(&mev, 0, pvk.SPACE_STACK, saddr, v);
        }
        mev.dst = u64ToU16Limbs(v);
        try self.locals.put(self.allocator, laddr, v);
        TraceVm.recordWrite(&mev, 0, pvk.SPACE_LOCAL, laddr, v);
        if (k + 1 == inst.callee_locals) {
            self.sp = caller_sp;
            self.fp = new_fp;
            self.bd = 0;
            self.pc = inst.target_pc;
        }
        try self.pushStep(&mev);
    }
}

fn memOpByteWidth(sub_op: u8) u64 {
    return switch (sub_op) {
        6, 8 => 1,
        7, 9 => 2,
        0, 2 => 4,
        else => 8,
    };
}

pub fn execLoad(self: *TraceVm, inst: pvk.DecodedInstr, ev: *CpuStepEvent) !void {
    const base = try self.peekFromTop(0);
    ev.op0 = u64ToU16Limbs(base);
    TraceVm.recordRead(ev, 0, pvk.SPACE_STACK, self.sp - 1, base);
    const ea64 = @as(u64, @as(u32, @truncate(base))) + inst.imm_u64;
    const size = memOpByteWidth(inst.sub_op);
    const mem_lim = @as(u64, self.mem_pages) * pvk.WASM_PAGE_SIZE;
    if (ea64 + size > mem_lim) return error.MemoryOutOfBounds;
    const ea: u32 = @intCast(ea64);
    const n_limbs: u16 = @intCast((size + 1) / 2);
    ev.micro_limit = n_limbs;
    ev.next_ea = ea;
    ev.cmp_diff = u64ToU16Limbs(mem_lim - (ea64 + size));
    self.sp -= 1;
    try self.pushStep(ev);

    var acc = [4]u16{ 0, 0, 0, 0 };
    var cur_ea = ea;
    for (0..n_limbs) |k| {
        const b0: u8 = self.ram.get(cur_ea) orelse 0;
        const b1: u8 = if (size >= 2) (self.ram.get(cur_ea + 1) orelse 0) else 0;
        var next_acc = acc;
        next_acc[k] = @as(u16, b0) | (@as(u16, b1) << 8);
        var sign: u1 = 0;
        if (k + 1 == n_limbs and inst.is_signed) {
            const sign_byte = if (size == 1) b0 else b1;
            sign = @intCast((sign_byte >> 7) & 1);
            if (sign == 1) {
                if (size == 1) next_acc[0] |= 0xFF00;
                if (size <= 2) next_acc[1] = 0xFFFF;
                if (inst.is_64) {
                    next_acc[2] = 0xFFFF;
                    next_acc[3] = 0xFFFF;
                }
            }
        }
        var mev = CpuStepEvent{ .clk = self.clk, .micro_op = .load_limb, .micro_idx = @intCast(k), .micro_limit = n_limbs, .pc = inst.pc, .sp = self.sp, .fp = self.fp, .bd = self.bd, .mem_pages = self.mem_pages, .inst_idx = ev.inst_idx, .rom_case_idx = ev.rom_case_idx, .acc = acc, .next_acc = next_acc, .ea = cur_ea, .next_ea = cur_ea + @as(u32, if (size == 1) 1 else 2), .op0 = .{ b0, b1, 0, 0 }, .dst = next_acc, .sign_a = sign };
        TraceVm.recordRead(&mev, 0, pvk.SPACE_RAM, cur_ea, b0);
        if (size >= 2) TraceVm.recordRead(&mev, 1, pvk.SPACE_RAM, cur_ea + 1, b1);
        if (k + 1 == n_limbs) {
            const full = u16LimbsToU64(next_acc);
            try self.writeStackAt(self.sp, full);
            TraceVm.recordWrite(&mev, 0, pvk.SPACE_STACK, self.sp, full);
            self.sp += 1;
            self.pc = inst.fallthrough_pc;
        }
        try self.pushStep(&mev);
        acc = next_acc;
        cur_ea += if (size == 1) 1 else 2;
    }
}

pub fn execStore(self: *TraceVm, inst: pvk.DecodedInstr, ev: *CpuStepEvent) !void {
    const val = try self.peekFromTop(0);
    const base = try self.peekFromTop(1);
    ev.op0 = u64ToU16Limbs(base);
    ev.op1 = u64ToU16Limbs(val);
    TraceVm.recordRead(ev, 0, pvk.SPACE_STACK, self.sp - 2, base);
    TraceVm.recordRead(ev, 1, pvk.SPACE_STACK, self.sp - 1, val);
    const ea64 = @as(u64, @as(u32, @truncate(base))) + inst.imm_u64;
    const size = memOpByteWidth(inst.sub_op);
    const mem_lim = @as(u64, self.mem_pages) * pvk.WASM_PAGE_SIZE;
    if (ea64 + size > mem_lim) return error.MemoryOutOfBounds;
    const ea: u32 = @intCast(ea64);
    const n_limbs: u16 = @intCast((size + 1) / 2);
    ev.micro_limit = n_limbs;
    ev.next_ea = ea;
    ev.next_acc = u64ToU16Limbs(val);
    ev.cmp_diff = u64ToU16Limbs(mem_lim - (ea64 + size));
    self.sp -= 2;
    try self.pushStep(ev);

    var acc = ev.next_acc;
    var cur_ea = ea;
    for (0..n_limbs) |k| {
        const b0: u8 = @intCast(acc[0] & 0xFF);
        try self.ram.put(self.allocator, cur_ea, b0);
        const next_acc = [4]u16{ acc[1], acc[2], acc[3], 0 };
        var mev = CpuStepEvent{ .clk = self.clk, .micro_op = .store_limb, .micro_idx = @intCast(k), .micro_limit = n_limbs, .pc = inst.pc, .sp = self.sp, .fp = self.fp, .bd = self.bd, .mem_pages = self.mem_pages, .inst_idx = ev.inst_idx, .rom_case_idx = ev.rom_case_idx, .acc = acc, .next_acc = next_acc, .ea = cur_ea, .next_ea = cur_ea + @as(u32, if (size == 1) 1 else 2) };
        TraceVm.recordWrite(&mev, 0, pvk.SPACE_RAM, cur_ea, b0);
        if (size >= 2) {
            const b1: u8 = @intCast((acc[0] >> 8) & 0xFF);
            try self.ram.put(self.allocator, cur_ea + 1, b1);
            TraceVm.recordWrite(&mev, 1, pvk.SPACE_RAM, cur_ea + 1, b1);
        }
        if (k + 1 == n_limbs) self.pc = inst.fallthrough_pc;
        try self.pushStep(&mev);
        acc = next_acc;
        cur_ea += if (size == 1) 1 else 2;
    }
}

pub fn execPopcnt(self: *TraceVm, inst: pvk.DecodedInstr, ev: *CpuStepEvent) !void {
    const a = try self.peekFromTop(0);
    ev.op0 = u64ToU16Limbs(a);
    TraceVm.recordRead(ev, 0, pvk.SPACE_STACK, self.sp - 1, a);
    const n_limbs: u32 = if (inst.is_64) 4 else 2;
    ev.micro_limit = n_limbs;
    ev.inv_lo = pvk.Fp.inv(pvk.Fp.init(n_limbs));
    const mask_a = if (inst.is_64) a else (a & 0xFFFFFFFF);
    var acc = u64ToU16Limbs(mask_a);
    ev.next_acc = acc;
    try self.pushStep(ev);
    var sum: u16 = 0;
    for (0..n_limbs) |k| {
        const b0: u8 = @intCast(acc[0] & 0xFF);
        const b1: u8 = @intCast((acc[0] >> 8) & 0xFF);
        const p0: u16 = @popCount(b0);
        const p1: u16 = @popCount(b1);
        const sum_next = sum + p0 + p1;
        const next_acc = [4]u16{ acc[1], acc[2], acc[3], 0 };
        const rem_m = n_limbs - 1 - @as(u32, @intCast(k));
        var pev = CpuStepEvent{
            .clk = self.clk,
            .micro_op = .pop_step,
            .micro_idx = @intCast(k),
            .micro_limit = n_limbs,
            .pc = inst.pc,
            .sp = self.sp,
            .fp = self.fp,
            .bd = self.bd,
            .mem_pages = self.mem_pages,
            .inst_idx = ev.inst_idx,
            .rom_case_idx = ev.rom_case_idx,
            .acc = acc,
            .next_acc = next_acc,
            .cmp_diff = .{ sum, 0, 0, 0 },
            .mul_k_lo = .{ b0, p0, b1, p1 },
            .inv_lo = if (rem_m == 0) pvk.Fp.ZERO else pvk.Fp.inv(pvk.Fp.init(rem_m)),
        };
        if (k + 1 == n_limbs) {
            pev.dst = .{ sum_next, 0, 0, 0 };
            try self.writeStackAt(self.sp - 1, sum_next);
            TraceVm.recordWrite(&pev, 0, pvk.SPACE_STACK, self.sp - 1, sum_next);
            self.pc = inst.fallthrough_pc;
        }
        try self.pushStep(&pev);
        acc = next_acc;
        sum = sum_next;
    }
}

pub fn execMemoryBulk(self: *TraceVm, inst: pvk.DecodedInstr, ev: *CpuStepEvent) !void {
    const n_raw = try self.peekFromTop(0);
    const s_raw = try self.peekFromTop(1);
    const d_raw = try self.peekFromTop(2);
    ev.op0 = u64ToU16Limbs(d_raw);
    ev.op1 = u64ToU16Limbs(s_raw);
    ev.op2 = u64ToU16Limbs(n_raw);
    TraceVm.recordRead(ev, 0, pvk.SPACE_STACK, self.sp - 3, d_raw);
    TraceVm.recordRead(ev, 1, pvk.SPACE_STACK, self.sp - 2, s_raw);
    TraceVm.recordRead(ev, 2, pvk.SPACE_STACK, self.sp - 1, n_raw);
    const d32: u64 = @as(u32, @truncate(d_raw));
    const s32: u64 = @as(u32, @truncate(s_raw));
    const n32: u64 = @as(u32, @truncate(n_raw));
    const mem_lim = @as(u64, self.mem_pages) * pvk.WASM_PAGE_SIZE;
    if (d32 + n32 > mem_lim) return error.MemoryOutOfBounds;
    if (inst.sub_op == 10 and s32 + n32 > mem_lim) return error.MemoryOutOfBounds;
    if (self.step_count + 1 + n32 > self.max_steps) return error.TraceLimitExceeded;
    const is_fill = inst.sub_op == 11;
    ev.cmp_diff = u64ToU16Limbs(mem_lim - (d32 + n32));
    if (!is_fill) {
        ev.mul_k_lo = u64ToU16Limbs(mem_lim - (s32 + n32));
        ev.lt_flag = @intFromBool(d32 > s32);
        const dl = u64ToU16Limbs(if (d32 > s32) (d32 - s32 - 1) else (s32 - d32));
        ev.cmp_diff[2] = dl[0];
        ev.cmp_diff[3] = dl[1];
    } else {
        const val_u8: u16 = @intCast(s32 & 0xFF);
        ev.mul_k_lo = .{ val_u8, @intCast((s32 & 0xFFFF) >> 8), 255 - val_u8, 0 };
    }
    const is_bwd = ev.lt_flag == 1;
    const start_dst: u32 = if (is_bwd and n32 > 0) @intCast(d32 + n32 - 1) else @intCast(d32);
    const start_src: u32 = if (is_fill) @intCast(s32 & 0xFF) else if (is_bwd and n32 > 0) @intCast(s32 + n32 - 1) else @intCast(s32);
    const sdl = u64ToU16Limbs(start_dst);
    const ssl = u64ToU16Limbs(start_src);
    ev.next_acc = .{ sdl[0], sdl[1], ssl[0], ssl[1] };
    ev.acc = .{ 0, 0, ev.lt_flag, @intFromBool(is_fill) };
    ev.micro_limit = @intCast(n32);
    self.sp -= 3;
    if (n32 == 0) {
        self.pc = inst.fallthrough_pc;
        return try self.pushStep(ev);
    }
    ev.inv_lo = pvk.Fp.inv(pvk.Fp.init(n32));
    ev.next_ea = start_dst;
    try self.pushStep(ev);
    var cur_dst: i64 = start_dst;
    var cur_src: i64 = start_src;
    const step_dir: i64 = if (is_bwd) -1 else 1;
    const n_usize: usize = @intCast(n32);
    for (0..n_usize) |k| {
        const d_addr: u32 = @intCast(cur_dst);
        const s_addr: u32 = @intCast(cur_src);
        const b: u8 = if (is_fill) @intCast(start_src) else (self.ram.get(s_addr) orelse 0);
        try self.ram.put(self.allocator, d_addr, b);
        const sl = u64ToU16Limbs(s_addr);
        const rem_m = @as(u32, @intCast(n32 - 1 - k));
        var bev = CpuStepEvent{
            .clk = self.clk,
            .micro_op = .mem_bulk,
            .micro_idx = @intCast(k),
            .micro_limit = @intCast(n32),
            .pc = inst.pc,
            .sp = self.sp,
            .fp = self.fp,
            .bd = self.bd,
            .mem_pages = self.mem_pages,
            .inst_idx = ev.inst_idx,
            .rom_case_idx = ev.rom_case_idx,
            .ea = d_addr,
            .next_ea = if (rem_m == 0) 0 else @intCast(cur_dst + step_dir),
            .acc = .{ sl[0], sl[1], ev.lt_flag, @intFromBool(is_fill) },
            .inv_lo = if (rem_m == 0) pvk.Fp.ZERO else pvk.Fp.inv(pvk.Fp.init(rem_m)),
        };
        if (!is_fill) TraceVm.recordRead(&bev, 0, pvk.SPACE_RAM, s_addr, b);
        TraceVm.recordWrite(&bev, 0, pvk.SPACE_RAM, d_addr, b);
        if (rem_m == 0) self.pc = inst.fallthrough_pc;
        try self.pushStep(&bev);
        cur_dst += step_dir;
        if (!is_fill) cur_src += step_dir;
    }
}

pub fn execAluInstruction(self: *TraceVm, inst: pvk.DecodedInstr, ev: *CpuStepEvent) !void {
    if (inst.op_class == .alu_conv and inst.sub_op == 7) return try execPopcnt(self, inst, ev);
    const is_unary = inst.op_class == .alu_conv or (inst.op_class == .alu_cmp and inst.sub_op == 0);
    const a = if (is_unary) try self.peekFromTop(0) else try self.peekFromTop(1);
    const b: u64 = if (is_unary) 0 else try self.peekFromTop(0);
    ev.op0 = u64ToU16Limbs(a);
    ev.op1 = u64ToU16Limbs(b);
    if (is_unary) {
        TraceVm.recordRead(ev, 0, pvk.SPACE_STACK, self.sp - 1, a);
    } else {
        TraceVm.recordRead(ev, 0, pvk.SPACE_STACK, self.sp - 2, a);
        TraceVm.recordRead(ev, 1, pvk.SPACE_STACK, self.sp - 1, b);
        self.sp -= 1;
    }
    const res = try aw.computeAluResult(ev, inst, a, b, self.allocator, &self.bit_events);
    if (!self.record_trace) self.bit_events.clearRetainingCapacity();
    ev.dst = u64ToU16Limbs(res);
    try self.writeStackAt(self.sp - 1, res);
    TraceVm.recordWrite(ev, 0, pvk.SPACE_STACK, self.sp - 1, res);
    self.pc = inst.fallthrough_pc;
    try self.pushStep(ev);
}
