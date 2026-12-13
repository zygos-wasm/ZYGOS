const std = @import("std");
const ir = @import("ir.zig");
pub const ControlFlowGraph = ir.ControlFlowGraph;
const BasicBlock = ir.BasicBlock;
const IrInstr = ir.IrInstr;
const IrOpcode = ir.IrOpcode;
const IrOperand = ir.IrOperand;

const BufferWriter = struct {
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

/// Generates valid SMT-LIB2 script format for a given JIT Control Flow Graph.
/// Used by formal verification passes to check semantic equivalence between SSA IR transformations.
pub const SmtExporter = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) SmtExporter {
        return .{ .allocator = allocator };
    }

    fn is64BitOp(op: IrOpcode) bool {
        return switch (op) {
            .const_i64,
            .i64_add,
            .i64_sub,
            .i64_mul,
            .i64_div_s,
            .i64_div_u,
            .i64_rem_s,
            .i64_rem_u,
            .i64_and,
            .i64_or,
            .i64_xor,
            .i64_shl,
            .i64_shr_u,
            .i64_shr_s,
            .i64_extend_i32_s,
            .i64_extend_i32_u,
            => true,
            else => false,
        };
    }

    fn is64BitInputOp(op: IrOpcode) bool {
        return is64BitOp(op) or switch (op) {
            .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u, .i64_eqz, .i32_wrap_i64 => true,
            else => false,
        };
    }

    /// Exports CFG SSA instructions into SMT-LIB2 string format.
    pub fn exportSmtLib2(self: *SmtExporter, cfg: *const ControlFlowGraph) ![]u8 {
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(self.allocator);

        var writer = BufferWriter{ .buf = &buf, .allocator = self.allocator };

        try writer.writeAll("; ZYGOS JIT SSA IR SMT-LIB2 Formal Specification Export\n");
        try writer.writeAll("(set-logic QF_BV)\n\n");

        var vreg_widths = std.AutoHashMap(u16, u8).init(self.allocator);
        defer vreg_widths.deinit();
        var local_widths = std.AutoHashMap(u32, u8).init(self.allocator);
        defer local_widths.deinit();

        const recordOperandWidth = struct {
            fn record(
                op: IrOperand,
                width: u8,
                vw: *std.AutoHashMap(u16, u8),
                lw: *std.AutoHashMap(u32, u8),
            ) !void {
                switch (op) {
                    .vreg => |reg| {
                        const existing = vw.get(reg) orelse 0;
                        if (width > existing) try vw.put(reg, width);
                    },
                    .local => |loc| {
                        const existing = lw.get(loc) orelse 0;
                        if (width > existing) try lw.put(loc, width);
                    },
                    else => {},
                }
            }
        }.record;

        for (cfg.blocks.items) |block| {
            for (block.instructions.items) |instr| {
                const dst_w: u8 = if (is64BitOp(instr.op) or instr.src1 == .imm_i64 or instr.src2 == .imm_i64) 64 else 32;
                const in_w: u8 = if (is64BitInputOp(instr.op) or instr.src1 == .imm_i64 or instr.src2 == .imm_i64) 64 else 32;
                try recordOperandWidth(instr.dst, dst_w, &vreg_widths, &local_widths);
                try recordOperandWidth(instr.src1, in_w, &vreg_widths, &local_widths);
                try recordOperandWidth(instr.src2, in_w, &vreg_widths, &local_widths);
            }
        }

        var vit = vreg_widths.iterator();
        while (vit.next()) |entry| {
            try writer.print("(declare-const vreg_{d} (_ BitVec {d}))\n", .{ entry.key_ptr.*, entry.value_ptr.* });
        }
        var lit = local_widths.iterator();
        while (lit.next()) |entry| {
            try writer.print("(declare-const local_{d} (_ BitVec {d}))\n", .{ entry.key_ptr.*, entry.value_ptr.* });
        }

        try writer.writeAll("\n; SSA IR Instruction Definitions & Semantic Constraints\n");

        for (cfg.blocks.items) |block| {
            try writer.print("; Block B{d}\n", .{block.id});
            for (block.instructions.items) |instr| {
                try self.emitInstrSmt(instr, &vreg_widths, &writer);
            }
        }

        try writer.writeAll("\n(check-sat)\n");
        return buf.toOwnedSlice(self.allocator);
    }

    fn emitOperand(self: *SmtExporter, op: IrOperand, width: u8, writer: anytype) !void {
        _ = self;
        switch (op) {
            .vreg => |r| try writer.print("vreg_{d}", .{r}),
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
            .local => |l| try writer.print("local_{d}", .{l}),
            else => return error.UnsupportedOperand,
        }
    }

    fn emitInstrSmt(self: *SmtExporter, instr: IrInstr, vreg_widths: *const std.AutoHashMap(u16, u8), writer: anytype) !void {
        if (instr.dst == .none or instr.op == .nop) return;
        const op_width: u8 = if (instr.dst == .vreg)
            (vreg_widths.get(instr.dst.vreg) orelse if (is64BitOp(instr.op)) @as(u8, 64) else @as(u8, 32))
        else if (is64BitOp(instr.op))
            64
        else
            32;

        const bin_op: ?[]const u8 = switch (instr.op) {
            .i32_add, .i64_add => "bvadd",
            .i32_sub, .i64_sub => "bvsub",
            .i32_mul, .i64_mul => "bvmul",
            .i32_and, .i64_and => "bvand",
            .i32_or, .i64_or => "bvor",
            .i32_xor, .i64_xor => "bvxor",
            .i32_shl, .i64_shl => "bvshl",
            .i32_shr_u, .i64_shr_u => "bvlshr",
            .i32_shr_s, .i64_shr_s => "bvashr",
            else => null,
        };

        if (bin_op) |smt_op| {
            const is_shift = (instr.op == .i32_shl or instr.op == .i32_shr_u or instr.op == .i32_shr_s or
                instr.op == .i64_shl or instr.op == .i64_shr_u or instr.op == .i64_shr_s);
            try writer.writeAll("(assert (= ");
            try self.emitOperand(instr.dst, op_width, writer);
            try writer.print(" ({s} ", .{smt_op});
            try self.emitOperand(instr.src1, op_width, writer);
            try writer.writeAll(" ");
            if (is_shift) {
                const shift_mask: u8 = if (op_width == 64) 63 else 31;
                try writer.writeAll("(bvand ");
                try self.emitOperand(instr.src2, op_width, writer);
                try writer.print(" (_ bv{d} {d}))", .{ shift_mask, op_width });
            } else {
                try self.emitOperand(instr.src2, op_width, writer);
            }
            try writer.writeAll(")))\n");
            return;
        }

        const cmp_w: u8 = if (is64BitInputOp(instr.op)) 64 else 32;
        switch (instr.op) {
            .const_i32, .const_i64, .mov, .load_local => {
                try writer.writeAll("(assert (= ");
                try self.emitOperand(instr.dst, op_width, writer);
                try writer.writeAll(" ");
                try self.emitOperand(instr.src1, op_width, writer);
                try writer.writeAll("))\n");
            },
            .i32_eq, .i64_eq => {
                try writer.writeAll("(assert (= ");
                try self.emitOperand(instr.dst, 32, writer);
                try writer.writeAll(" (ite (= ");
                try self.emitOperand(instr.src1, cmp_w, writer);
                try writer.writeAll(" ");
                try self.emitOperand(instr.src2, cmp_w, writer);
                try writer.writeAll(") (_ bv1 32) (_ bv0 32))))\n");
            },
            .i32_ne, .i64_ne => {
                try writer.writeAll("(assert (= ");
                try self.emitOperand(instr.dst, 32, writer);
                try writer.writeAll(" (ite (not (= ");
                try self.emitOperand(instr.src1, cmp_w, writer);
                try writer.writeAll(" ");
                try self.emitOperand(instr.src2, cmp_w, writer);
                try writer.writeAll(")) (_ bv1 32) (_ bv0 32))))\n");
            },
            else => return error.UnsupportedOpcode,
        }
    }
};

test "SmtExporter generates valid SMT-LIB2 output for basic SSA block" {
    const allocator = std.testing.allocator;
    var cfg = ir.ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const block_idx = try cfg.newBlock();
    var block = &cfg.blocks.items[block_idx];

    try block.addInstr(.{
        .op = .i32_add,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 1 },
        .src2 = .{ .vreg = 2 },
    });

    var exporter = SmtExporter.init(allocator);
    const smt = try exporter.exportSmtLib2(&cfg);
    defer allocator.free(smt);

    try std.testing.expect(std.mem.indexOf(u8, smt, "(declare-const vreg_1 (_ BitVec 32))") != null);
    try std.testing.expect(std.mem.indexOf(u8, smt, "(assert (= vreg_3 (bvadd vreg_1 vreg_2)))") != null);
}
