const std = @import("std");
const dec = @import("wasm_decoder.zig");

const ValType = dec.ValType;

const Frame = struct {
    kind: enum { func, block, loop, @"if" },
    start_height: usize,
    arity: u8,
    res_type: ?ValType,
    is_unreachable: bool = false,
    seen_else: bool = false,
};

const Stack = struct {
    allocator: std.mem.Allocator,
    vals: std.ArrayListUnmanaged(?ValType) = .empty,
    ctrl: std.ArrayListUnmanaged(Frame) = .empty,

    fn deinit(self: *Stack) void {
        self.vals.deinit(self.allocator);
        self.ctrl.deinit(self.allocator);
    }

    fn topCtrl(self: *Stack) *Frame {
        return &self.ctrl.items[self.ctrl.items.len - 1];
    }

    fn popAny(self: *Stack) !?ValType {
        const frame = self.topCtrl();
        if (self.vals.items.len == frame.start_height) {
            if (frame.is_unreachable) return null;
            return error.TypeMismatch;
        }
        return self.vals.pop().?;
    }

    fn popExpected(self: *Stack, expected: ValType) !ValType {
        const v = try self.popAny();
        if (v) |actual| {
            if (actual != expected) return error.TypeMismatch;
        }
        return expected;
    }

    fn push(self: *Stack, v: ?ValType) !void {
        try self.vals.append(self.allocator, v);
    }

    fn pushVal(self: *Stack, vt: ValType) !void {
        try self.vals.append(self.allocator, vt);
    }

    fn markUnreachable(self: *Stack) void {
        const frame = self.topCtrl();
        self.vals.shrinkRetainingCapacity(frame.start_height);
        frame.is_unreachable = true;
    }

    fn labelType(self: *const Stack, depth: u32) !?ValType {
        if (depth >= self.ctrl.items.len) return error.InvalidBranchLabel;
        const frame = self.ctrl.items[self.ctrl.items.len - 1 - @as(usize, depth)];
        return if (frame.kind == .loop) null else frame.res_type;
    }
};

fn validateBinaryOp(st: *Stack, a_type: ValType, b_type: ValType, out_type: ValType) !void {
    _ = try st.popExpected(b_type);
    _ = try st.popExpected(a_type);
    try st.pushVal(out_type);
}

fn validateUnaryOp(st: *Stack, in_type: ValType, out_type: ValType) !void {
    _ = try st.popExpected(in_type);
    try st.pushVal(out_type);
}

fn validateFunc(mod: *const dec.ParsedModule, func: dec.FuncInfo) !void {
    const ft = mod.types.items[func.type_idx];
    const ret_type: ?ValType = if (ft.results.len > 0) ft.results[0] else null;
    var st = Stack{ .allocator = mod.allocator };
    defer st.deinit();

    try st.ctrl.append(st.allocator, .{
        .kind = .func,
        .start_height = 0,
        .arity = func.result_arity,
        .res_type = ret_type,
    });

    const stop = func.instr_start + func.instr_count;
    for (mod.instrs.items[func.instr_start..stop]) |inst| {
        if (st.ctrl.items.len == 0) return error.InvalidControlFlow;
        const op = inst.opcode;
        switch (op) {
            0x00 => st.markUnreachable(),
            0x01 => {},
            0x02, 0x03 => {
                if (st.ctrl.items.len >= dec.MAX_BLOCK_DEPTH) return error.BlockDepthExceeded;
                const bt: ?ValType = if (inst.arity == 0) null else if (inst.is_64) .i64 else .i32;
                try st.ctrl.append(st.allocator, .{
                    .kind = if (op == 0x02) .block else .loop,
                    .start_height = st.vals.items.len,
                    .arity = inst.arity,
                    .res_type = bt,
                });
            },
            0x04 => {
                _ = try st.popExpected(.i32);
                if (st.ctrl.items.len >= dec.MAX_BLOCK_DEPTH) return error.BlockDepthExceeded;
                const bt: ?ValType = if (inst.arity == 0) null else if (inst.is_64) .i64 else .i32;
                try st.ctrl.append(st.allocator, .{
                    .kind = .@"if",
                    .start_height = st.vals.items.len,
                    .arity = inst.arity,
                    .res_type = bt,
                });
            },
            0x05 => {
                if (st.ctrl.items.len <= 1) return error.UnexpectedElse;
                const cur_top = st.topCtrl();
                if (cur_top.kind != .@"if") return error.UnexpectedElse;
                if (cur_top.seen_else) return error.DuplicateElse;
                if (cur_top.res_type) |rt| _ = try st.popExpected(rt);
                if (st.vals.items.len != cur_top.start_height) return error.TypeMismatch;
                st.topCtrl().is_unreachable = false;
                st.topCtrl().seen_else = true;
            },
            0x0B => {
                if (st.ctrl.items.len == 0) return error.InvalidControlFlow;
                const top = st.topCtrl().*;
                if (top.res_type) |rt| _ = try st.popExpected(rt);
                if (st.vals.items.len != top.start_height) return error.TypeMismatch;
                if (top.kind == .@"if" and !top.seen_else and top.res_type != null) return error.TypeMismatch;
                _ = st.ctrl.pop();
                if (top.kind != .func) if (top.res_type) |rt| try st.pushVal(rt);
            },
            0x0C => {
                const lt = try st.labelType(@intCast(inst.imm_u64));
                if (lt) |t| _ = try st.popExpected(t);
                st.markUnreachable();
            },
            0x0D => {
                const lt = try st.labelType(@intCast(inst.imm_u64));
                _ = try st.popExpected(.i32);
                if (lt) |t| {
                    _ = try st.popExpected(t);
                    try st.pushVal(t);
                }
            },
            0x0E => {
                _ = try st.popExpected(.i32);
                if (inst.raw_targets.len == 0) return error.InvalidControlFlow;
                const def_lt = try st.labelType(inst.raw_targets[inst.raw_targets.len - 1]);
                for (inst.raw_targets) |lbl| {
                    if ((try st.labelType(lbl)) != def_lt) return error.TypeMismatch;
                }
                if (def_lt) |t| _ = try st.popExpected(t);
                st.markUnreachable();
            },
            0x0F => {
                if (ret_type) |rt| _ = try st.popExpected(rt);
                st.markUnreachable();
            },
            0x10 => {
                if (inst.imm_u64 >= mod.funcs.items.len) return error.FunctionNotFound;
                const cft = mod.types.items[mod.funcs.items[@intCast(inst.imm_u64)].type_idx];
                var i = cft.params.len;
                while (i > 0) {
                    i -= 1;
                    _ = try st.popExpected(cft.params[i]);
                }
                for (cft.results) |r| try st.pushVal(r);
            },
            0x11 => {
                if (!mod.has_table) return error.TableNotDefined;
                if (inst.imm_u64 >= mod.types.items.len) return error.TypeIndexOutOfBounds;
                const cft = mod.types.items[@intCast(inst.imm_u64)];
                _ = try st.popExpected(.i32);
                var i = cft.params.len;
                while (i > 0) {
                    i -= 1;
                    _ = try st.popExpected(cft.params[i]);
                }
                for (cft.results) |r| try st.pushVal(r);
            },
            0x1A => _ = try st.popAny(),
            0x1B => {
                _ = try st.popExpected(.i32);
                const t2 = try st.popAny();
                const t1 = try st.popAny();
                if (t1 != null and t2 != null and t1.? != t2.?) return error.TypeMismatch;
                try st.push(t1 orelse t2);
            },
            0x1C => {
                const exp_t: ValType = if (inst.is_64) .i64 else .i32;
                _ = try st.popExpected(.i32);
                _ = try st.popExpected(exp_t);
                _ = try st.popExpected(exp_t);
                try st.pushVal(exp_t);
            },
            0x20 => {
                if (inst.imm_u64 >= func.local_types.len) return error.LocalIndexOutOfBounds;
                try st.pushVal(func.local_types[@intCast(inst.imm_u64)]);
            },
            0x21 => {
                if (inst.imm_u64 >= func.local_types.len) return error.LocalIndexOutOfBounds;
                _ = try st.popExpected(func.local_types[@intCast(inst.imm_u64)]);
            },
            0x22 => {
                if (inst.imm_u64 >= func.local_types.len) return error.LocalIndexOutOfBounds;
                const lt = func.local_types[@intCast(inst.imm_u64)];
                _ = try st.popExpected(lt);
                try st.pushVal(lt);
            },
            0x23 => {
                if (inst.imm_u64 >= mod.globals.items.len) return error.GlobalIndexOutOfBounds;
                try st.pushVal(mod.globals.items[@intCast(inst.imm_u64)].val_type);
            },
            0x24 => {
                if (inst.imm_u64 >= mod.globals.items.len) return error.GlobalIndexOutOfBounds;
                const g = mod.globals.items[@intCast(inst.imm_u64)];
                if (!g.mutable) return error.ImmutableGlobal;
                _ = try st.popExpected(g.val_type);
            },
            0x28, 0x29, 0x2C...0x35 => {
                if (!mod.has_memory) return error.MemoryNotDefined;
                try validateUnaryOp(&st, .i32, if (inst.is_64) .i64 else .i32);
            },
            0x36, 0x37, 0x3A...0x3E => {
                if (!mod.has_memory) return error.MemoryNotDefined;
                _ = try st.popExpected(if (inst.is_64) .i64 else .i32);
                _ = try st.popExpected(.i32);
            },
            0x3F => {
                if (!mod.has_memory) return error.MemoryNotDefined;
                try st.pushVal(.i32);
            },
            0x40 => {
                if (!mod.has_memory) return error.MemoryNotDefined;
                try validateUnaryOp(&st, .i32, .i32);
            },
            0xFC => {
                if (!mod.has_memory) return error.MemoryNotDefined;
                _ = try st.popExpected(.i32);
                _ = try st.popExpected(.i32);
                _ = try st.popExpected(.i32);
            },
            0x41 => try st.pushVal(.i32),
            0x42 => try st.pushVal(.i64),
            0x45 => try validateUnaryOp(&st, .i32, .i32),
            0x46...0x4F => try validateBinaryOp(&st, .i32, .i32, .i32),
            0x50 => try validateUnaryOp(&st, .i64, .i32),
            0x51...0x5A => try validateBinaryOp(&st, .i64, .i64, .i32),
            0x67...0x69, 0xC0, 0xC1 => try validateUnaryOp(&st, .i32, .i32),
            0x6A...0x78 => try validateBinaryOp(&st, .i32, .i32, .i32),
            0x79...0x7B, 0xC2, 0xC3, 0xC4 => try validateUnaryOp(&st, .i64, .i64),
            0x7C...0x8A => try validateBinaryOp(&st, .i64, .i64, .i64),
            0xA7 => try validateUnaryOp(&st, .i64, .i32),
            0xAC, 0xAD => try validateUnaryOp(&st, .i32, .i64),
            else => return error.UnsupportedOpcode,
        }
    }
    if (st.ctrl.items.len != 0 or st.vals.items.len != 0) return error.InvalidControlFlow;
}

pub fn validate(mod: *const dec.ParsedModule) !void {
    if (mod.globals.items.len > dec.MAX_GLOBALS) return error.GlobalLimitExceeded;
    var seen_names: std.StringHashMapUnmanaged(void) = .empty;
    defer seen_names.deinit(mod.allocator);
    for (mod.exports.items) |exp| {
        const gop = try seen_names.getOrPut(mod.allocator, exp.name);
        if (gop.found_existing) return error.DuplicateExport;
    }
    for (mod.funcs.items) |func| try validateFunc(mod, func);
}

test "wasm validator rejects type mismatches, invalid alignment, duplicate exports, and accepts polymorphic tails" {
    const alloc = std.testing.allocator;
    const bad_type_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03,
        0x02, 0x01, 0x00, 0x0A, 0x09, 0x01, 0x07, 0x00,
        0x42, 0x01, 0x41, 0x02, 0x6A, 0x0B,
    };
    try std.testing.expectError(error.TypeMismatch, dec.ParsedModule.parse(alloc, &bad_type_wasm));

    const bad_align_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03,
        0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01,
        0x0A, 0x09, 0x01, 0x07, 0x00, 0x41, 0x00, 0x2C,
        0x01, 0x00, 0x0B,
    };
    try std.testing.expectError(error.InvalidAlignment, dec.ParsedModule.parse(alloc, &bad_align_wasm));

    const dup_exp_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00, 0x07, 0x09, 0x02, 0x01, 'f',  0x00,
        0x00, 0x01, 'f',  0x00, 0x00, 0x0A, 0x04, 0x01,
        0x02, 0x00, 0x0B,
    };
    try std.testing.expectError(error.DuplicateExport, dec.ParsedModule.parse(alloc, &dup_exp_wasm));

    const poly_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03,
        0x02, 0x01, 0x00, 0x0A, 0x0B, 0x01, 0x09, 0x00,
        0x41, 0x07, 0x0F, 0x1A, 0x41, 0x00, 0x1B, 0x0B,
    };
    var mod = try dec.ParsedModule.parse(alloc, &poly_wasm);
    defer mod.deinit();
    try std.testing.expectEqual(@as(usize, 1), mod.funcs.items.len);
}
