const std = @import("std");
const ir = @import("ir.zig");

pub const BufferWriter = struct {
    buf: *std.ArrayList(u8),
    allocator: std.mem.Allocator,

    pub fn writeAll(self: *BufferWriter, bytes: []const u8) !void {
        try self.buf.appendSlice(self.allocator, bytes);
    }

    pub fn print(self: *BufferWriter, comptime fmt: []const u8, args: anytype) !void {
        const formatted = try std.fmt.allocPrint(self.allocator, fmt, args);
        defer self.allocator.free(formatted);
        try self.buf.appendSlice(self.allocator, formatted);
    }
};

pub fn is64BitIrOp(op: ir.IrOpcode) bool {
    return switch (op) {
        .const_i64, .i64_add, .i64_sub, .i64_mul, .i64_div_s, .i64_div_u, .i64_rem_s, .i64_rem_u, .i64_and, .i64_or, .i64_xor, .i64_shl, .i64_shr_u, .i64_shr_s, .i64_load, .i64_store, .i64_extend_i32_s, .i64_extend_i32_u => true,
        else => false,
    };
}

pub fn opInputWidth(op: ir.IrOpcode, instr: ir.IrInstr) u8 {
    return switch (op) {
        .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u, .i64_eqz, .i32_wrap_i64, .i64_store => 64,
        .i64_extend_i32_s, .i64_extend_i32_u, .i32_load, .i64_load, .i32_store => 32,
        else => if (is64BitIrOp(op) or instr.src1 == .imm_i64 or instr.src2 == .imm_i64) 64 else 32,
    };
}

pub fn emitMemoryHelpers(writer: *BufferWriter) !void {
    try writer.writeAll(
        \\(define-fun z_mem_read32 ((m (Array (_ BitVec 32) (_ BitVec 8))) (addr (_ BitVec 32))) (_ BitVec 32)
        \\  (concat (select m (bvadd addr (_ bv3 32)))
        \\    (concat (select m (bvadd addr (_ bv2 32)))
        \\      (concat (select m (bvadd addr (_ bv1 32))) (select m addr)))))
        \\(define-fun z_mem_write32 ((m (Array (_ BitVec 32) (_ BitVec 8))) (addr (_ BitVec 32)) (v (_ BitVec 32))) (Array (_ BitVec 32) (_ BitVec 8))
        \\  (store (store (store (store m addr ((_ extract 7 0) v))
        \\    (bvadd addr (_ bv1 32)) ((_ extract 15 8) v))
        \\    (bvadd addr (_ bv2 32)) ((_ extract 23 16) v))
        \\    (bvadd addr (_ bv3 32)) ((_ extract 31 24) v)))
        \\(define-fun z_mem_read64 ((m (Array (_ BitVec 32) (_ BitVec 8))) (addr (_ BitVec 32))) (_ BitVec 64)
        \\  (concat (z_mem_read32 m (bvadd addr (_ bv4 32))) (z_mem_read32 m addr)))
        \\(define-fun z_mem_write64 ((m (Array (_ BitVec 32) (_ BitVec 8))) (addr (_ BitVec 32)) (v (_ BitVec 64))) (Array (_ BitVec 32) (_ BitVec 8))
        \\  (z_mem_write32 (z_mem_write32 m addr ((_ extract 31 0) v)) (bvadd addr (_ bv4 32)) ((_ extract 63 32) v)))
        \\
    );
}

pub fn emitMemAddrExpr(
    base: ir.IrOperand,
    offset: u64,
    prefix: []const u8,
    versions: *const std.AutoHashMap(u16, u32),
    local_vers: *const std.AutoHashMap(u32, u32),
    writer: *BufferWriter,
) !void {
    const off32: u32 = @truncate(offset);
    if (off32 == 0) {
        try emitSingleOperand(base, prefix, 32, versions, local_vers, writer);
    } else {
        try writer.writeAll("(bvadd ");
        try emitSingleOperand(base, prefix, 32, versions, local_vers, writer);
        try writer.print(" (_ bv{d} 32))", .{off32});
    }
}

pub fn emitOperandSmt(
    instr: ir.IrInstr,
    prefix: []const u8,
    width: u8,
    mem_sym: []const u8,
    versions: *const std.AutoHashMap(u16, u32),
    local_vers: *const std.AutoHashMap(u32, u32),
    writer: *BufferWriter,
) !void {
    const op = instr.op;
    const bin_str: ?[]const u8 = switch (op) {
        .i32_add, .i64_add => "bvadd",
        .i32_sub, .i64_sub => "bvsub",
        .i32_mul, .i64_mul => "bvmul",
        .i32_div_s, .i64_div_s => "bvsdiv",
        .i32_div_u, .i64_div_u => "bvudiv",
        .i32_rem_s, .i64_rem_s => "bvsrem",
        .i32_rem_u, .i64_rem_u => "bvurem",
        .i32_and, .i64_and => "bvand",
        .i32_or, .i64_or => "bvor",
        .i32_xor, .i64_xor => "bvxor",
        .i32_shl, .i64_shl => "bvshl",
        .i32_shr_u, .i64_shr_u => "bvlshr",
        .i32_shr_s, .i64_shr_s => "bvashr",
        else => null,
    };

    if (bin_str) |s| {
        const is_shift = (op == .i32_shl or op == .i32_shr_u or op == .i32_shr_s or
            op == .i64_shl or op == .i64_shr_u or op == .i64_shr_s);
        try writer.print("({s} ", .{s});
        try emitSingleOperand(instr.src1, prefix, width, versions, local_vers, writer);
        try writer.writeAll(" ");
        if (is_shift) {
            const shift_mask: u8 = if (width == 64) 63 else 31;
            try writer.writeAll("(bvand ");
            try emitSingleOperand(instr.src2, prefix, width, versions, local_vers, writer);
            try writer.print(" (_ bv{d} {d}))", .{ shift_mask, width });
        } else {
            try emitSingleOperand(instr.src2, prefix, width, versions, local_vers, writer);
        }
        try writer.writeAll(")");
        return;
    }

    const cmp_width: u8 = switch (op) {
        .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u, .i64_eqz => 64,
        else => 32,
    };
    const cmp_pred: ?[]const u8 = switch (op) {
        .i32_eq, .i64_eq => "=",
        .i32_lt_s, .i64_lt_s => "bvslt",
        .i32_lt_u, .i64_lt_u => "bvult",
        .i32_gt_s, .i64_gt_s => "bvsgt",
        .i32_gt_u, .i64_gt_u => "bvugt",
        .i32_le_s, .i64_le_s => "bvsle",
        .i32_le_u, .i64_le_u => "bvule",
        .i32_ge_s, .i64_ge_s => "bvsge",
        .i32_ge_u, .i64_ge_u => "bvuge",
        else => null,
    };
    if (cmp_pred) |p| {
        try writer.print("(ite ({s} ", .{p});
        try emitSingleOperand(instr.src1, prefix, cmp_width, versions, local_vers, writer);
        try writer.writeAll(" ");
        try emitSingleOperand(instr.src2, prefix, cmp_width, versions, local_vers, writer);
        try writer.print(") (_ bv1 {d}) (_ bv0 {d}))", .{ width, width });
        return;
    }

    switch (op) {
        .i32_ne, .i64_ne => {
            try writer.writeAll("(ite (not (= ");
            try emitSingleOperand(instr.src1, prefix, cmp_width, versions, local_vers, writer);
            try writer.writeAll(" ");
            try emitSingleOperand(instr.src2, prefix, cmp_width, versions, local_vers, writer);
            try writer.print(")) (_ bv1 {d}) (_ bv0 {d}))", .{ width, width });
        },
        .i32_eqz, .i64_eqz => {
            try writer.writeAll("(ite (= ");
            try emitSingleOperand(instr.src1, prefix, cmp_width, versions, local_vers, writer);
            try writer.print(" (_ bv0 {d})) (_ bv1 {d}) (_ bv0 {d}))", .{ cmp_width, width, width });
        },
        .i32_wrap_i64 => {
            try writer.writeAll("((_ extract 31 0) ");
            try emitSingleOperand(instr.src1, prefix, 64, versions, local_vers, writer);
            try writer.writeAll(")");
        },
        .i64_extend_i32_s => {
            try writer.writeAll("((_ sign_extend 32) ");
            try emitSingleOperand(instr.src1, prefix, 32, versions, local_vers, writer);
            try writer.writeAll(")");
        },
        .i64_extend_i32_u => {
            try writer.writeAll("((_ zero_extend 32) ");
            try emitSingleOperand(instr.src1, prefix, 32, versions, local_vers, writer);
            try writer.writeAll(")");
        },
        .mov, .const_i32, .const_i64, .load_local => {
            try emitSingleOperand(instr.src1, prefix, width, versions, local_vers, writer);
        },
        .i32_load => {
            try writer.print("(z_mem_read32 {s} ", .{mem_sym});
            if (instr.src2 != .none) {
                try writer.writeAll("(bvadd ");
                try emitSingleOperand(instr.src1, prefix, 32, versions, local_vers, writer);
                try writer.writeAll(" ");
                try emitSingleOperand(instr.src2, prefix, 32, versions, local_vers, writer);
                try writer.writeAll(")");
            } else {
                try emitMemAddrExpr(instr.src1, instr.extra, prefix, versions, local_vers, writer);
            }
            try writer.writeAll(")");
        },
        .i64_load => {
            try writer.print("(z_mem_read64 {s} ", .{mem_sym});
            if (instr.src2 != .none) {
                try writer.writeAll("(bvadd ");
                try emitSingleOperand(instr.src1, prefix, 32, versions, local_vers, writer);
                try writer.writeAll(" ");
                try emitSingleOperand(instr.src2, prefix, 32, versions, local_vers, writer);
                try writer.writeAll(")");
            } else {
                try emitMemAddrExpr(instr.src1, instr.extra, prefix, versions, local_vers, writer);
            }
            try writer.writeAll(")");
        },
        .select => {
            const cond_op = ir.IrOperand{ .vreg = @intCast(instr.extra) };
            try writer.writeAll("(ite (not (= ");
            try emitSingleOperand(cond_op, prefix, 32, versions, local_vers, writer);
            try writer.writeAll(" (_ bv0 32))) ");
            try emitSingleOperand(instr.src1, prefix, width, versions, local_vers, writer);
            try writer.writeAll(" ");
            try emitSingleOperand(instr.src2, prefix, width, versions, local_vers, writer);
            try writer.writeAll(")");
        },
        else => return error.UnsupportedOpcode,
    }
}

pub fn emitSingleOperand(
    op: ir.IrOperand,
    prefix: []const u8,
    width: u8,
    versions: *const std.AutoHashMap(u16, u32),
    local_vers: *const std.AutoHashMap(u32, u32),
    writer: *BufferWriter,
) !void {
    switch (op) {
        .vreg => |r| {
            const ver = versions.get(r) orelse 0;
            try writer.print("vreg_{s}_{d}_{d}", .{ prefix, r, ver });
        },
        .imm_i32 => |val| {
            const uval: u64 = @as(u32, @bitCast(val));
            try writer.print("(_ bv{d} {d})", .{ uval, width });
        },
        .imm_i64 => |val| {
            const uval: u64 = @bitCast(val);
            if (width == 32) {
                try writer.print("(_ bv{d} 32)", .{@as(u32, @truncate(uval))});
            } else {
                try writer.print("(_ bv{d} 64)", .{uval});
            }
        },
        .local => |l| {
            const l_idx = l & 0x7FFF_FFFF;
            const ver = local_vers.get(l_idx) orelse 0;
            try writer.print("local_{s}_{d}_{d}", .{ prefix, l_idx, ver });
        },
        else => return error.UnsupportedOperand,
    }
}
