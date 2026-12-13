const std = @import("std");
const dec = @import("wasm_decoder.zig");
const pvk = @import("wasm_program_vk.zig");
const aw = @import("alu_witness.zig");
const vm_ops = @import("wasm_trace_vm_ops.zig");

pub const MAX_TRACE_STEPS: usize = 2_000_000;
pub const MicroOp = aw.MicroOp;
pub const MemPortEvent = aw.MemPortEvent;
pub const AluBitEvent = aw.AluBitEvent;
pub const CpuStepEvent = aw.CpuStepEvent;
pub const u64ToU16Limbs = aw.u64ToU16Limbs;
pub const u16LimbsToU64 = aw.u16LimbsToU64;
pub const canonicalizeArg = aw.canonicalizeArg;
pub const canonicalizeOutputForReturn = aw.canonicalizeOutputForReturn;

pub const StateDigestHasher = struct {
    h: std.crypto.hash.sha2.Sha256,

    pub fn init(mem_pages: u32) StateDigestHasher {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        h.update("ZYGOS_ZK_STATE_V1");
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, mem_pages, .little);
        h.update(&b);
        return .{ .h = h };
    }

    pub fn updateMemByte(self: *StateDigestHasher, addr: u32, val: u8) void {
        if (val == 0) return;
        var b: [5]u8 = undefined;
        std.mem.writeInt(u32, b[0..4], addr, .little);
        b[4] = val;
        self.h.update(&b);
    }

    pub fn beginGlobals(self: *StateDigestHasher, count: usize) void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, @intCast(count), .little);
        self.h.update(&b);
    }

    pub fn updateGlobal(self: *StateDigestHasher, val_u64: u64, is_32: bool) void {
        var b: [8]u8 = undefined;
        const norm = if (is_32) val_u64 & 0xFFFFFFFF else val_u64;
        std.mem.writeInt(u64, &b, norm, .little);
        self.h.update(&b);
    }

    pub fn final(self: *StateDigestHasher) [32]u8 {
        var out: [32]u8 = undefined;
        self.h.final(&out);
        return out;
    }
};

pub const WasmExecutionTrace = struct {
    allocator: std.mem.Allocator,
    steps: []CpuStepEvent,
    bit_events: []AluBitEvent,
    export_info: pvk.ExportInfo,
    canonical_args: []u64,
    output: i64,
    output_u64: u64,
    final_mem_pages: u32,
    final_state_digest: [32]u8,

    pub fn deinit(self: *WasmExecutionTrace) void {
        self.allocator.free(self.steps);
        self.allocator.free(self.bit_events);
        self.allocator.free(self.canonical_args);
        self.allocator.free(self.export_info.name);
        if (self.export_info.param_is_64.len > 0) self.allocator.free(self.export_info.param_is_64);
    }
};

const CallFrame = struct {
    caller_pc: u32,
    caller_sp: u32,
    caller_bd: u32,
    result_arity: u8,
};

pub const TraceVm = struct {
    allocator: std.mem.Allocator,
    prog: *const pvk.PreparedProgram,
    stack: std.ArrayListUnmanaged(u64) = .empty,
    locals: std.AutoHashMapUnmanaged(u32, u64) = .empty,
    globals: std.ArrayListUnmanaged(u64) = .empty,
    ram: std.AutoHashMapUnmanaged(u32, u8) = .empty,
    call_stack: std.AutoHashMapUnmanaged(u32, CallFrame) = .empty,
    block_stack: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    steps: std.ArrayListUnmanaged(CpuStepEvent) = .empty,
    bit_events: std.ArrayListUnmanaged(AluBitEvent) = .empty,
    pc_to_idx: std.AutoHashMapUnmanaged(u32, usize) = .empty,
    pc: u32 = 0,
    sp: u32 = 0,
    fp: u32 = 1,
    bd: u32 = 0,
    mem_pages: u32 = 0,
    clk: u32 = 1,
    step_count: usize = 0,
    max_steps: usize = MAX_TRACE_STEPS,
    record_trace: bool = true,

    fn init(allocator: std.mem.Allocator, prog: *const pvk.PreparedProgram, max_steps: usize) !TraceVm {
        var vm = TraceVm{ .allocator = allocator, .prog = prog, .mem_pages = prog.vk.init_pages, .max_steps = max_steps };
        errdefer vm.deinit();
        for (prog.globals) |g| try vm.globals.append(allocator, g.init_val);
        for (prog.init_ram_addrs, prog.init_ram_bytes) |addr, b| try vm.ram.put(allocator, addr, b);
        for (prog.instrs, 0..) |inst, idx| try vm.pc_to_idx.put(allocator, inst.pc, idx);
        return vm;
    }

    fn deinit(self: *TraceVm) void {
        self.stack.deinit(self.allocator);
        self.locals.deinit(self.allocator);
        self.globals.deinit(self.allocator);
        self.ram.deinit(self.allocator);
        self.call_stack.deinit(self.allocator);
        self.block_stack.deinit(self.allocator);
        self.steps.deinit(self.allocator);
        self.bit_events.deinit(self.allocator);
        self.pc_to_idx.deinit(self.allocator);
    }

    pub fn peekFromTop(self: *const TraceVm, offset: u32) !u64 {
        if (self.sp <= offset) return error.StackUnderflow;
        return self.stack.items[self.sp - 1 - offset];
    }

    pub fn readStackAt(self: *const TraceVm, idx: u32) !u64 {
        if (idx >= self.sp) return error.StackUnderflow;
        return self.stack.items[idx];
    }

    pub fn writeStackAt(self: *TraceVm, idx: u32, val: u64) !void {
        while (self.stack.items.len <= idx) try self.stack.append(self.allocator, 0);
        self.stack.items[idx] = val;
    }

    pub fn localAddr(fp: u32, idx: u32) u32 {
        return fp * pvk.MAX_LOCALS_PER_FUNC + idx;
    }

    fn blockAddr(fp: u32, depth: u32) u32 {
        return fp * pvk.MAX_BLOCK_DEPTH + depth;
    }

    fn pushStackFinish(self: *TraceVm, inst: pvk.DecodedInstr, ev: *CpuStepEvent, v: u64) !void {
        ev.dst = u64ToU16Limbs(v);
        try self.writeStackAt(self.sp, v);
        recordWrite(ev, 0, pvk.SPACE_STACK, self.sp, v);
        self.sp += 1;
        self.pc = inst.fallthrough_pc;
        try self.pushStep(ev);
    }

    pub fn recordRead(ev: *CpuStepEvent, port_idx: usize, space: u8, addr: u32, val: u64) void {
        ev.reads[port_idx] = .{ .valid = true, .space = space, .addr = addr, .mclk = ev.clk * 4 + 1, .is_write = false, .limbs = u64ToU16Limbs(val) };
    }

    pub fn recordWrite(ev: *CpuStepEvent, port_idx: usize, space: u8, addr: u32, val: u64) void {
        ev.writes[port_idx] = .{ .valid = true, .space = space, .addr = addr, .mclk = ev.clk * 4 + 2, .is_write = true, .limbs = u64ToU16Limbs(val) };
    }

    pub fn pushStep(self: *TraceVm, ev: *CpuStepEvent) !void {
        if (self.step_count >= self.max_steps) return error.TraceLimitExceeded;
        ev.next_pc = self.pc;
        ev.next_sp = self.sp;
        ev.next_fp = self.fp;
        ev.next_bd = self.bd;
        ev.next_mem_pages = self.mem_pages;
        if (self.record_trace) {
            try self.steps.append(self.allocator, ev.*);
        }
        self.step_count += 1;
        self.clk += 1;
    }

    pub fn executeExport(
        allocator: std.mem.Allocator,
        prog: *const pvk.PreparedProgram,
        export_name: []const u8,
        raw_args: []const i64,
    ) !WasmExecutionTrace {
        return executeExportWithLimit(allocator, prog, export_name, raw_args, MAX_TRACE_STEPS);
    }

    pub fn executeExportWithLimit(
        allocator: std.mem.Allocator,
        prog: *const pvk.PreparedProgram,
        export_name: []const u8,
        raw_args: []const i64,
        max_steps: usize,
    ) !WasmExecutionTrace {
        if (max_steps == 0) return error.TraceLimitExceeded;
        const exp = prog.vk.findExport(export_name) orelse return error.ExportNotFound;
        if (raw_args.len != exp.num_params) return error.ArityMismatch;

        var vm = try TraceVm.init(allocator, prog, max_steps);
        defer vm.deinit();

        const canon_args = try allocator.alloc(u64, raw_args.len);
        errdefer allocator.free(canon_args);
        for (raw_args, 0..) |a, i| {
            const v = canonicalizeArg(a, exp.param_is_64[i]);
            canon_args[i] = v;
            try vm.locals.put(allocator, localAddr(1, @intCast(i)), v);
        }
        const total_locals = exp.num_params + exp.num_declared_locals;
        for (exp.num_params..total_locals) |li| try vm.locals.put(allocator, localAddr(1, @intCast(li)), 0);

        vm.pc = exp.entry_pc;
        var result_u64: u64 = 0;

        while (vm.pc != 0) {
            const inst_idx = vm.pc_to_idx.get(vm.pc) orelse return error.InvalidPc;
            const inst = prog.instrs[inst_idx];
            var ev = CpuStepEvent{ .clk = vm.clk, .pc = vm.pc, .sp = vm.sp, .fp = vm.fp, .bd = vm.bd, .mem_pages = vm.mem_pages, .inst_idx = inst_idx };
            if (try vm.stepInstruction(inst, &ev, &result_u64)) break;
        }

        const out_i64: i64 = if (exp.result_arity == 0) 0 else if (exp.result_is_64) @bitCast(result_u64) else @as(i64, @as(i32, @bitCast(@as(u32, @truncate(result_u64)))));
        const dup_name = try allocator.dupe(u8, exp.name);
        errdefer allocator.free(dup_name);
        const dup_p64: []bool = if (exp.param_is_64.len > 0) try allocator.dupe(bool, exp.param_is_64) else &.{};
        errdefer if (dup_p64.len > 0) allocator.free(dup_p64);
        var state_hasher = StateDigestHasher.init(vm.mem_pages);
        const n_ram = vm.ram.count();
        if (n_ram > 0) {
            const keys = try allocator.alloc(u32, n_ram);
            defer allocator.free(keys);
            var ki: usize = 0;
            var it = vm.ram.iterator();
            while (it.next()) |e| {
                if (e.value_ptr.* != 0) {
                    keys[ki] = e.key_ptr.*;
                    ki += 1;
                }
            }
            const active = keys[0..ki];
            std.sort.pdq(u32, active, {}, std.sort.asc(u32));
            for (active) |addr| {
                state_hasher.updateMemByte(addr, vm.ram.get(addr).?);
            }
        }
        state_hasher.beginGlobals(vm.globals.items.len);
        for (vm.globals.items, 0..) |gval, gi| {
            state_hasher.updateGlobal(gval, prog.globals[gi].val_type == .i32);
        }
        const final_state_digest = state_hasher.final();

        var exp_copy = exp;
        exp_copy.name = dup_name;
        exp_copy.param_is_64 = dup_p64;
        const steps_slice = try vm.steps.toOwnedSlice(allocator);
        errdefer allocator.free(steps_slice);
        const bit_events_slice = try vm.bit_events.toOwnedSlice(allocator);
        errdefer allocator.free(bit_events_slice);
        return .{
            .allocator = allocator,
            .steps = steps_slice,
            .bit_events = bit_events_slice,
            .export_info = exp_copy,
            .canonical_args = canon_args,
            .output = out_i64,
            .output_u64 = result_u64,
            .final_mem_pages = vm.mem_pages,
            .final_state_digest = final_state_digest,
        };
    }

    pub const MAX_START_STEPS: usize = 1_000_000;

    pub fn applyStartFunc(
        allocator: std.mem.Allocator,
        types: []const dec.FuncType,
        funcs: []const pvk.FuncInfo,
        table_elems: []const ?u32,
        instrs: []const pvk.DecodedInstr,
        globals: []dec.GlobalInit,
        ram_map: *std.AutoHashMapUnmanaged(u32, u8),
        init_pages: *u32,
        max_pages: u32,
        start_func_idx: u32,
        max_steps: usize,
    ) !void {
        if (start_func_idx >= funcs.len) return error.FunctionNotFound;
        const sf = funcs[start_func_idx];
        const ft = types[sf.type_idx];
        if (ft.params.len != 0 or ft.results.len != 0) return error.InvalidStartFunctionType;

        var dummy_prog = pvk.PreparedProgram{
            .allocator = allocator,
            .types = @constCast(types),
            .funcs = @constCast(funcs),
            .globals = globals,
            .table_elems = @constCast(table_elems),
            .init_ram_bytes = &.{},
            .init_ram_addrs = &.{},
            .instrs = @constCast(instrs),
            .rom_rows = &.{},
            .init_mem_rows = &.{},
            .rom_cols = undefined,
            .init_mem_cols = undefined,
            .vk = .{
                .wasm_sha256 = @splat(0),
                .rom_root = @splat(0),
                .rom_domain_len = 8,
                .init_mem_root = @splat(0),
                .init_mem_domain_len = 8,
                .init_pages = init_pages.*,
                .max_pages = max_pages,
                .exports = &.{},
                .vk_digest = @splat(0),
            },
        };
        var vm = try TraceVm.init(allocator, &dummy_prog, max_steps);
        defer vm.deinit();
        vm.record_trace = false;

        var rit = ram_map.iterator();
        while (rit.next()) |e| try vm.ram.put(allocator, e.key_ptr.*, e.value_ptr.*);
        for (0..sf.total_locals) |li| try vm.locals.put(allocator, localAddr(1, @intCast(li)), 0);

        vm.pc = sf.entry_pc;
        var result_u64: u64 = 0;
        while (vm.pc != 0) {
            const inst_idx = vm.pc_to_idx.get(vm.pc) orelse return error.InvalidPc;
            const inst = instrs[inst_idx];
            var ev = CpuStepEvent{ .clk = vm.clk, .pc = vm.pc, .sp = vm.sp, .fp = vm.fp, .bd = vm.bd, .mem_pages = vm.mem_pages, .inst_idx = inst_idx };
            if (try vm.stepInstruction(inst, &ev, &result_u64)) break;
        }

        for (vm.globals.items, 0..) |gval, gi| globals[gi].init_val = gval;
        ram_map.clearRetainingCapacity();
        var vrit = vm.ram.iterator();
        while (vrit.next()) |e| {
            if (e.value_ptr.* != 0) try ram_map.put(allocator, e.key_ptr.*, e.value_ptr.*);
        }
        init_pages.* = vm.mem_pages;
    }

    fn execFunctionExit(self: *TraceVm, ev: *CpuStepEvent, sp_now: u32, arity: u8, port_read_start: usize, result_u64: *u64) !bool {
        var ret_val: u64 = 0;
        var rp = port_read_start;
        if (arity == 1) {
            ret_val = try self.readStackAt(if (sp_now > 0) sp_now - 1 else return error.StackUnderflow);
            ev.op1 = u64ToU16Limbs(ret_val);
            ev.dst = ev.op1;
            recordRead(ev, rp, pvk.SPACE_STACK, sp_now - 1, ret_val);
            rp += 1;
        }
        if (self.fp == 1) {
            self.pc = 0;
            self.sp = sp_now - arity;
            self.fp = 0;
            self.bd = 0;
            ev.halted_here = true;
            ev.out_val = u64ToU16Limbs(ret_val);
            result_u64.* = ret_val;
            try self.pushStep(ev);
            return true;
        }
        const cf = self.call_stack.get(self.fp) orelse return error.InvalidCallStack;
        const s0 = (@as(u64, cf.caller_pc & 0xFFFF)) | (@as(u64, cf.caller_pc >> 16) << 16) | (@as(u64, cf.caller_sp & 0xFFFF) << 32) | (@as(u64, cf.caller_sp >> 16) << 48);
        const s1 = @as(u64, cf.caller_bd) | (@as(u64, cf.result_arity) << 16);
        recordRead(ev, rp, pvk.SPACE_CALL_STACK, self.fp * 2, s0);
        recordRead(ev, rp + 1, pvk.SPACE_CALL_STACK, self.fp * 2 + 1, s1);
        self.fp -= 1;
        self.pc = cf.caller_pc;
        self.bd = cf.caller_bd;
        self.sp = cf.caller_sp;
        if (arity == 1) {
            try self.writeStackAt(cf.caller_sp, ret_val);
            recordWrite(ev, 0, pvk.SPACE_STACK, cf.caller_sp, ret_val);
            self.sp += 1;
        }
        try self.pushStep(ev);
        return false;
    }

    fn execLocalBranch(self: *TraceVm, ev: *CpuStepEvent, sp_now: u32, port_read_start: usize, target_pc: u32, target_depth: u32, arity: u8, read_depth: u32) !void {
        const baddr = blockAddr(self.fp, read_depth);
        const entry_sp = self.block_stack.get(baddr) orelse return error.InvalidBlockStack;
        ev.op2 = u64ToU16Limbs(entry_sp);
        recordRead(ev, port_read_start, pvk.SPACE_BLOCK_STACK, baddr, entry_sp);
        if (arity == 1) {
            if (sp_now == 0) return error.StackUnderflow;
            const v = try self.readStackAt(sp_now - 1);
            ev.dst = u64ToU16Limbs(v);
            recordRead(ev, port_read_start + 1, pvk.SPACE_STACK, sp_now - 1, v);
            try self.writeStackAt(entry_sp, v);
            recordWrite(ev, 0, pvk.SPACE_STACK, entry_sp, v);
            self.sp = entry_sp + 1;
        } else {
            self.sp = entry_sp;
        }
        self.pc = target_pc;
        self.bd = target_depth;
        try self.pushStep(ev);
    }

    fn stepInstruction(self: *TraceVm, inst: pvk.DecodedInstr, ev: *CpuStepEvent, result_u64: *u64) !bool {
        switch (inst.opcode) {
            0x00 => return error.UnreachableTrap,
            0x01 => {
                self.pc = inst.fallthrough_pc;
                try self.pushStep(ev);
            },
            0x02, 0x03 => {
                const new_bd = self.bd + 1;
                const baddr = blockAddr(self.fp, new_bd);
                try self.block_stack.put(self.allocator, baddr, self.sp);
                recordWrite(ev, 0, pvk.SPACE_BLOCK_STACK, baddr, self.sp);
                self.bd = new_bd;
                self.pc = inst.fallthrough_pc;
                try self.pushStep(ev);
            },
            0x04 => {
                const cond = try self.peekFromTop(0);
                ev.op0 = u64ToU16Limbs(cond);
                recordRead(ev, 0, pvk.SPACE_STACK, self.sp - 1, cond);
                aw.fillEqZeroWitness(ev, cond, false);
                self.sp -= 1;
                if ((cond & 0xFFFFFFFF) != 0 or inst.imm_u64 == 1) {
                    const new_bd = self.bd + 1;
                    const baddr = blockAddr(self.fp, new_bd);
                    try self.block_stack.put(self.allocator, baddr, self.sp);
                    recordWrite(ev, 0, pvk.SPACE_BLOCK_STACK, baddr, self.sp);
                    self.bd = new_bd;
                    self.pc = if ((cond & 0xFFFFFFFF) != 0) inst.fallthrough_pc else inst.target_pc;
                } else {
                    self.pc = inst.target_pc;
                }
                try self.pushStep(ev);
            },
            0x05 => try self.execLocalBranch(ev, self.sp, 0, inst.target_pc, inst.target_depth, inst.arity, inst.block_read_depth),
            0x0B => {
                if (inst.is_func_exit) return try self.execFunctionExit(ev, self.sp, inst.arity, 0, result_u64);
                try self.execLocalBranch(ev, self.sp, 0, inst.fallthrough_pc, inst.target_depth, inst.arity, inst.block_read_depth);
            },
            0x0C => {
                if (inst.is_func_exit) return try self.execFunctionExit(ev, self.sp, inst.arity, 0, result_u64);
                try self.execLocalBranch(ev, self.sp, 0, inst.target_pc, inst.target_depth, inst.arity, inst.block_read_depth);
            },
            0x0D => {
                const cond = try self.peekFromTop(0);
                ev.op0 = u64ToU16Limbs(cond);
                recordRead(ev, 0, pvk.SPACE_STACK, self.sp - 1, cond);
                aw.fillEqZeroWitness(ev, cond, false);
                self.sp -= 1;
                if ((cond & 0xFFFFFFFF) == 0) {
                    self.pc = inst.fallthrough_pc;
                    try self.pushStep(ev);
                } else if (inst.is_func_exit) {
                    return try self.execFunctionExit(ev, self.sp, inst.arity, 1, result_u64);
                } else {
                    try self.execLocalBranch(ev, self.sp, 1, inst.target_pc, inst.target_depth, inst.arity, inst.block_read_depth);
                }
            },
            0x0E => {
                const raw_idx = try self.peekFromTop(0);
                const idx32: u32 = @truncate(raw_idx);
                ev.op0 = u64ToU16Limbs(raw_idx);
                recordRead(ev, 0, pvk.SPACE_STACK, self.sp - 1, raw_idx);
                self.sp -= 1;
                const tbl_max: u32 = @intCast(inst.br_cases.len - 1);
                const cidx: u32 = @min(idx32, tbl_max);
                ev.is_default_br = if (idx32 >= tbl_max) 1 else 0;
                ev.rom_case_idx = cidx;
                ev.cmp_diff = u64ToU16Limbs(if (idx32 >= tbl_max) idx32 - tbl_max else tbl_max - 1 - idx32);
                const row = inst.br_cases[cidx];
                const is_exit = row[pvk.RomCol.IS_FUNC_EXIT].val == 1;
                const tgt_pc: u32 = @intCast(row[pvk.RomCol.TARGET_PC].val);
                const tgt_bd: u32 = @intCast(row[pvk.RomCol.TARGET_DEPTH].val);
                const arity: u8 = @intCast(row[pvk.RomCol.ARITY].val);
                const read_bd: u32 = @intCast(row[pvk.RomCol.IMM1].val);
                if (is_exit) return try self.execFunctionExit(ev, self.sp, arity, 1, result_u64);
                try self.execLocalBranch(ev, self.sp, 1, tgt_pc, tgt_bd, arity, read_bd);
            },
            0x0F => return try self.execFunctionExit(ev, self.sp, inst.arity, 0, result_u64),
            0x10 => try vm_ops.execCall(self, inst, ev),
            0x11 => try vm_ops.execCallIndirect(self, inst, ev),
            0x1A => {
                const v = try self.peekFromTop(0);
                ev.op0 = u64ToU16Limbs(v);
                recordRead(ev, 0, pvk.SPACE_STACK, self.sp - 1, v);
                self.sp -= 1;
                self.pc = inst.fallthrough_pc;
                try self.pushStep(ev);
            },
            0x1B, 0x1C => {
                const c = try self.peekFromTop(0);
                const v2 = try self.peekFromTop(1);
                const v1 = try self.peekFromTop(2);
                ev.op0 = u64ToU16Limbs(v1);
                ev.op1 = u64ToU16Limbs(v2);
                ev.op2 = u64ToU16Limbs(c);
                recordRead(ev, 0, pvk.SPACE_STACK, self.sp - 3, v1);
                recordRead(ev, 1, pvk.SPACE_STACK, self.sp - 2, v2);
                recordRead(ev, 2, pvk.SPACE_STACK, self.sp - 1, c);
                aw.fillEqZeroWitness(ev, c, false);
                const res = if ((c & 0xFFFFFFFF) != 0) v1 else v2;
                ev.dst = u64ToU16Limbs(res);
                self.sp -= 2;
                try self.writeStackAt(self.sp - 1, res);
                recordWrite(ev, 0, pvk.SPACE_STACK, self.sp - 1, res);
                self.pc = inst.fallthrough_pc;
                try self.pushStep(ev);
            },
            0x20 => {
                const laddr = localAddr(self.fp, @intCast(inst.imm_u64));
                const v = self.locals.get(laddr) orelse 0;
                recordRead(ev, 0, pvk.SPACE_LOCAL, laddr, v);
                try self.pushStackFinish(inst, ev, v);
            },
            0x21, 0x22 => {
                const laddr = localAddr(self.fp, @intCast(inst.imm_u64));
                const v = try self.peekFromTop(0);
                ev.op0 = u64ToU16Limbs(v);
                ev.dst = ev.op0;
                recordRead(ev, 0, pvk.SPACE_STACK, self.sp - 1, v);
                try self.locals.put(self.allocator, laddr, v);
                recordWrite(ev, 0, pvk.SPACE_LOCAL, laddr, v);
                if (inst.opcode == 0x21) self.sp -= 1;
                self.pc = inst.fallthrough_pc;
                try self.pushStep(ev);
            },
            0x23 => {
                const gidx: u32 = @intCast(inst.imm_u64);
                const v = self.globals.items[gidx];
                recordRead(ev, 0, pvk.SPACE_GLOBAL, gidx, v);
                try self.pushStackFinish(inst, ev, v);
            },
            0x24 => {
                const gidx: u32 = @intCast(inst.imm_u64);
                const v = try self.peekFromTop(0);
                ev.op0 = u64ToU16Limbs(v);
                ev.dst = ev.op0;
                recordRead(ev, 0, pvk.SPACE_STACK, self.sp - 1, v);
                self.globals.items[gidx] = v;
                recordWrite(ev, 0, pvk.SPACE_GLOBAL, gidx, v);
                self.sp -= 1;
                self.pc = inst.fallthrough_pc;
                try self.pushStep(ev);
            },
            0x28, 0x29, 0x2C...0x35 => try vm_ops.execLoad(self, inst, ev),
            0x36, 0x37, 0x3A...0x3E => try vm_ops.execStore(self, inst, ev),
            0x3F => try self.pushStackFinish(inst, ev, self.mem_pages),
            0x40 => {
                const delta = try self.peekFromTop(0);
                ev.op0 = u64ToU16Limbs(delta);
                recordRead(ev, 0, pvk.SPACE_STACK, self.sp - 1, delta);
                const delta32: u32 = @truncate(delta);
                const old_p = self.mem_pages;
                const new_p = @as(u64, old_p) + @as(u64, delta32);
                const ok = new_p <= self.prog.vk.max_pages;
                const res: u64 = if (ok) old_p else 0xFFFFFFFF;
                if (ok) self.mem_pages = @intCast(new_p);
                ev.lt_flag = @intFromBool(ok);
                ev.cmp_diff = u64ToU16Limbs(if (ok) self.prog.vk.max_pages - new_p else new_p - self.prog.vk.max_pages - 1);
                ev.dst = u64ToU16Limbs(res);
                try self.writeStackAt(self.sp - 1, res);
                recordWrite(ev, 0, pvk.SPACE_STACK, self.sp - 1, res);
                self.pc = inst.fallthrough_pc;
                try self.pushStep(ev);
            },
            0x41, 0x42 => try self.pushStackFinish(inst, ev, inst.imm_u64),
            0xFC => try vm_ops.execMemoryBulk(self, inst, ev),
            else => try vm_ops.execAluInstruction(self, inst, ev),
        }
        return false;
    }
};

fn expectExport(alloc: std.mem.Allocator, wasm: []const u8, name: []const u8, args: []const i64, want: i64) !void {
    var prog = try pvk.PreparedProgram.compile(alloc, wasm);
    defer prog.deinit();
    var tr = try TraceVm.executeExport(alloc, &prog, name, args);
    defer tr.deinit();
    try std.testing.expectEqual(want, tr.output);
}

test "trace vm executes fib, ops, call, sparse call_indirect, bulk-mem, rotate, and bitcount" {
    const alloc = std.testing.allocator;
    const fib_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01, 0x03, 'f',  'i',  'b',  0x00, 0x00, 0x0A, 0x33, 0x01,
        0x31, 0x01, 0x03, 0x7F, 0x41, 0x00, 0x21, 0x01, 0x41, 0x01, 0x21, 0x02, 0x02, 0x40, 0x03, 0x40,
        0x20, 0x00, 0x45, 0x0D, 0x01, 0x20, 0x01, 0x20, 0x02, 0x6A, 0x21, 0x03, 0x20, 0x02, 0x21, 0x01,
        0x20, 0x03, 0x21, 0x02, 0x20, 0x00, 0x41, 0x01, 0x6B, 0x21, 0x00, 0x0C, 0x00, 0x0B, 0x0B, 0x20,
        0x01, 0x0B,
    };
    try expectExport(alloc, &fib_wasm, "fib", &.{10}, 55);

    const call_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x0A, 0x02, 0x60, 0x01, 0x7E, 0x01, 0x7E, 0x60, 0x00, 0x01, 0x7E,
        0x03, 0x03, 0x02, 0x00, 0x01, 0x05, 0x04, 0x01, 0x01, 0x01, 0x02, 0x07, 0x07, 0x01, 0x03, 'r',  'u',  'n',  0x00, 0x00,
        0x0A, 0x1F, 0x02, 0x18, 0x00, 0x20, 0x00, 0x10, 0x01, 0x7E, 0x42, 0x03, 0x7F, 0x41, 0x01, 0x40, 0x00, 0xAD, 0x7C, 0x42,
        0x7F, 0x20, 0x00, 0x42, 0x00, 0x55, 0x1B, 0x0B, 0x04, 0x00, 0x42, 0x0A, 0x0B,
    };
    try expectExport(alloc, &call_wasm, "run", &.{7}, @divTrunc(70, 3) + 1);
    try expectExport(alloc, &call_wasm, "run", &.{-5}, -1);

    const sparse_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x0A, 0x02, 0x60, 0x01, 0x7F, 0x01, 0x7F, 0x60, 0x00, 0x01, 0x7F,
        0x03, 0x04, 0x03, 0x00, 0x01, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x03, 0x07, 0x06, 0x01, 0x02, 'g',  'o',  0x00, 0x00,
        0x09, 0x0C, 0x01, 0x04, 0x41, 0x01, 0x0B, 0x02, 0xD2, 0x01, 0x0B, 0xD2, 0x02, 0x0B, 0x0A, 0x1D, 0x03, 0x09, 0x00, 0x41,
        0x07, 0x20, 0x00, 0x11, 0x00, 0x00, 0x0B, 0x04, 0x00, 0x41, 0x63, 0x0B, 0x0C, 0x01, 0x01, 0x7F, 0x20, 0x00, 0x20, 0x01,
        0x6A, 0x41, 0x05, 0x6A, 0x0B,
    };
    var sp_prog = try pvk.PreparedProgram.compile(alloc, &sparse_wasm);
    defer sp_prog.deinit();
    var sp_tr = try TraceVm.executeExport(alloc, &sp_prog, "go", &.{2});
    defer sp_tr.deinit();
    try std.testing.expectEqual(@as(i64, 12), sp_tr.output);
    try std.testing.expectEqual(@as(u32, 0), sp_tr.steps[2].rom_case_idx);
    try std.testing.expectError(error.UninitializedElement, TraceVm.executeExport(alloc, &sp_prog, "go", &.{0}));
    try std.testing.expectError(error.IndirectCallTypeMismatch, TraceVm.executeExport(alloc, &sp_prog, "go", &.{1}));

    const adv_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01, 0x07, 0x07, 0x01, 0x03, 'a',  'd',  'v',
        0x00, 0x00, 0x0A, 0x3E, 0x01, 0x3C, 0x00, 0x41, 0x00, 0x41, 0x12, 0x41, 0x04, 0xFC, 0x0B, 0x00,
        0x41, 0x01, 0x41, 0x35, 0x3A, 0x00, 0x00, 0x41, 0x02, 0x41, 0x00, 0x41, 0x03, 0xFC, 0x0A, 0x00,
        0x00, 0x41, 0x00, 0x20, 0x00, 0x41, 0x00, 0xFC, 0x0A, 0x00, 0x00, 0x41, 0x02, 0x28, 0x02, 0x00,
        0x41, 0x07, 0x77, 0x41, 0x03, 0x78, 0x22, 0x00, 0x67, 0x20, 0x00, 0x68, 0x6A, 0x20, 0x00, 0x69,
        0x6A, 0x0B,
    };
    const v: u32 = @as(u32, 0x0012_3512) << 4;
    try expectExport(alloc, &adv_wasm, "adv", &.{0}, @clz(v) + @ctz(v) + @popCount(v));
    var adv_prog = try pvk.PreparedProgram.compile(alloc, &adv_wasm);
    defer adv_prog.deinit();
    try std.testing.expectError(error.MemoryOutOfBounds, TraceVm.executeExport(alloc, &adv_prog, "adv", &.{65537}));
}
