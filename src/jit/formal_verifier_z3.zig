const std = @import("std");
const ir = @import("ir.zig");
const smt_export = @import("smt_export.zig");
const emit = @import("formal_verifier_z3_emit.zig");
const native = @import("formal_verifier_z3_native.zig");
const lowering = @import("formal_verifier_z3_lowering.zig");

pub const ControlFlowGraph = ir.ControlFlowGraph;
const SmtExporter = smt_export.SmtExporter;
pub const formal_lean4 = @import("formal_lean4.zig");

pub const Z3Config = native.Z3Config;
pub const Z3Context = native.Z3Context;
pub const Z3Symbol = native.Z3Symbol;
pub const Z3Ast = native.Z3Ast;
pub const Z3Sort = native.Z3Sort;
pub const Z3Solver = native.Z3Solver;
pub const Z3NativeApi = native.Z3NativeApi;
pub const SolverVerdict = native.SolverVerdict;
pub const ProofResult = native.ProofResult;
pub const SolverOutcome = native.SolverOutcome;
pub const SolverRoute = native.SolverRoute;
pub const SolverReport = native.SolverReport;
pub const VerificationState = native.VerificationState;
pub const parseSolverVerdict = native.parseSolverVerdict;
pub const classifySolverResponse = native.classifySolverResponse;
pub const proofResultForSolverOutcome = native.proofResultForSolverOutcome;
pub const IdentityProbeSet = native.IdentityProbeSet;
pub const buildIdentityProbes = native.buildIdentityProbes;
pub const verifySatProbeResponse = native.verifySatProbeResponse;

const BufferWriter = emit.BufferWriter;

/// SMT-LIB2 Formal Verification Engine for JIT SSA IR Optimization Passes (GVN, DCE, LICM).
/// Uses BitVector logic and symbolic SSA evaluation via authentic Z3 C API and solver subprocess.
pub const FormalVerifierZ3 = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) FormalVerifierZ3 {
        return .{ .allocator = allocator };
    }

    /// Formally proves whether two Control Flow Graphs (before and after optimization)
    /// produce identical register, local, memory, and return states for all inputs.
    /// Emits SMT-LIB2 equivalence queries searching for counterexamples via Z3.
    /// Fails closed on cyclic CFGs, opaque side effects, or unavailable solvers.
    /// The result names the deciding party: a solver proof is never
    /// indistinguishable from an internal fallback proof.
    fn is64BitIrOp(op: ir.IrOpcode) bool {
        return emit.is64BitIrOp(op);
    }

    pub fn proveEquivalence(self: *FormalVerifierZ3, cfg_before: *const ControlFlowGraph, cfg_after: *const ControlFlowGraph) !ProofResult {
        if (cfg_before.blocks.items.len == 0 and cfg_after.blocks.items.len == 0) return .proved_by_internal;
        if (cfg_before.blocks.items.len == 0 or cfg_after.blocks.items.len == 0) return .refuted_by_internal;

        // Fast native Z3 path for single-block 32-bit pure vreg CFGs
        if (self.proveViaZ3Native(cfg_before, cfg_after)) |native_res| {
            return if (native_res) .proved_by_solver else .refuted_by_solver;
        }

        // Acyclic CFG structural check + topological order (fail closed on loops/opaque ops)
        var topo_b = std.ArrayList(u32).empty;
        defer topo_b.deinit(self.allocator);
        if (!try self.analyzeAcyclicCfg(cfg_before, &topo_b)) return .inconclusive;

        var topo_a = std.ArrayList(u32).empty;
        defer topo_a.deinit(self.allocator);
        if (!try self.analyzeAcyclicCfg(cfg_after, &topo_a)) return .inconclusive;

        var widths_b = std.AutoHashMap(u16, u8).init(self.allocator);
        defer widths_b.deinit();
        var widths_a = std.AutoHashMap(u16, u8).init(self.allocator);
        defer widths_a.deinit();
        var shared_inputs = std.AutoHashMap(u32, u8).init(self.allocator);
        defer shared_inputs.deinit();
        var written_vregs = std.AutoHashMap(u16, u8).init(self.allocator);
        defer written_vregs.deinit();
        var written_locals = std.AutoHashMap(u32, u8).init(self.allocator);
        defer written_locals.deinit();
        var uses_mem = false;

        try collectCfgMetadata(cfg_before, &topo_b, &widths_b, &shared_inputs, &written_vregs, &written_locals, &uses_mem);
        try collectCfgMetadata(cfg_after, &topo_a, &widths_a, &shared_inputs, &written_vregs, &written_locals, &uses_mem);

        var smt_query = std.ArrayList(u8).empty;
        defer smt_query.deinit(self.allocator);
        var writer = BufferWriter{ .buf = &smt_query, .allocator = self.allocator };

        try writer.writeAll("; ZYGOS SMT-LIB2 Multi-Output Acyclic CFG Equivalence Query\n");
        try writer.writeAll(if (uses_mem) "(set-logic QF_ABV)\n" else "(set-logic QF_BV)\n");
        if (uses_mem) {
            try writer.writeAll("(declare-const mem_in (Array (_ BitVec 32) (_ BitVec 8)))\n");
            try emitMemoryHelpers(&writer);
        }

        var in_it = shared_inputs.iterator();
        while (in_it.next()) |entry| {
            const key = entry.key_ptr.*;
            const is_local = (key & 0x8000_0000) != 0;
            const idx = key & 0x7FFF_FFFF;
            const w = entry.value_ptr.*;
            if (is_local) {
                try writer.print("(declare-const local_in_{d} (_ BitVec {d}))\n", .{ idx, w });
            } else {
                try writer.print("(declare-const vreg_in_{d} (_ BitVec {d}))\n", .{ idx, w });
            }
        }
        try writer.writeAll("\n");

        var state_b = CfgSymState.init(self.allocator);
        defer state_b.deinit();
        var state_a = CfgSymState.init(self.allocator);
        defer state_a.deinit();

        self.emitCfgSmt(cfg_before, &topo_b, "b", &widths_b, &shared_inputs, uses_mem, &writer, &state_b) catch |err| switch (err) {
            error.UnsupportedOpcode, error.UnsupportedOperand => return .inconclusive,
            else => return err,
        };
        self.emitCfgSmt(cfg_after, &topo_a, "a", &widths_a, &shared_inputs, uses_mem, &writer, &state_a) catch |err| switch (err) {
            error.UnsupportedOpcode, error.UnsupportedOperand => return .inconclusive,
            else => return err,
        };

        var clauses = std.ArrayList([]const u8).empty;
        defer {
            for (clauses.items) |c| self.allocator.free(c);
            clauses.deinit(self.allocator);
        }

        const both_return = (state_b.ret_sym != null and state_a.ret_sym != null);
        // Compare return values if either CFG returns explicitly
        if (state_b.ret_sym != null or state_a.ret_sym != null) {
            if (state_b.ret_sym == null or state_a.ret_sym == null) return .refuted_by_internal;
            if (state_b.ret_width != state_a.ret_width) return .refuted_by_internal;
            try clauses.append(self.allocator, try std.fmt.allocPrint(self.allocator, "(= {s} {s})", .{ state_b.ret_sym.?, state_a.ret_sym.? }));
        }

        if (!both_return) {
            // Compare every modified virtual register across both CFGs when there is no explicit return
            var wv_it = written_vregs.iterator();
            while (wv_it.next()) |entry| {
                const r = entry.key_ptr.*;
                const wb = state_b.vreg_width.get(r) orelse (written_vregs.get(r) orelse 32);
                const wa = state_a.vreg_width.get(r) orelse (written_vregs.get(r) orelse 32);
                if (wb != wa) return .refuted_by_internal;
                const sym_b = state_b.vreg_sym.get(r) orelse state_b.initialVregSym(r);
                const sym_a = state_a.vreg_sym.get(r) orelse state_a.initialVregSym(r);
                if (sym_b == null or sym_a == null) return .refuted_by_internal;
                try clauses.append(self.allocator, try std.fmt.allocPrint(self.allocator, "(= {s} {s})", .{ sym_b.?, sym_a.? }));
            }
        }

        // Compare every modified local across both CFGs
        var wl_it = written_locals.iterator();
        while (wl_it.next()) |entry| {
            const l = entry.key_ptr.*;
            const sym_b = state_b.local_sym.get(l) orelse state_b.initialLocalSym(l);
            const sym_a = state_a.local_sym.get(l) orelse state_a.initialLocalSym(l);
            if (sym_b == null or sym_a == null) return .refuted_by_internal;
            try clauses.append(self.allocator, try std.fmt.allocPrint(self.allocator, "(= {s} {s})", .{ sym_b.?, sym_a.? }));
        }

        if (uses_mem) {
            try clauses.append(self.allocator, try std.fmt.allocPrint(self.allocator, "(= {s} {s})", .{ state_b.mem_sym, state_a.mem_sym }));
        }

        if (clauses.items.len == 0) return .proved_by_internal;

        try writer.writeAll("\n; Search for any output/local/memory counterexample\n");
        if (clauses.items.len == 1) {
            try writer.print("(assert (not {s}))\n", .{clauses.items[0]});
        } else {
            try writer.writeAll("(assert (not (and");
            for (clauses.items) |c| {
                try writer.print(" {s}", .{c});
            }
            try writer.writeAll(")))\n");
        }
        try writer.writeAll("(check-sat)\n");

        const report = self.solveSmtDetailed(smt_query.items);
        return switch (report.outcome) {
            .verdict => |verdict| if (verdict == .unsat) .proved_by_solver else .refuted_by_solver,
            .unknown_answer, .no_verdict => .inconclusive,
            .error_output, .exec_failure => .solver_error,
            .unavailable => switch (native.proveEquivalenceInternalFallback(self.allocator, cfg_before, cfg_after)) {
                .proved => .proved_by_internal,
                .refuted => .refuted_by_internal,
                .undecided => .solver_unavailable,
            },
        };
    }

    const BlockVisitState = enum { unvisited, visiting, visited };

    pub fn isSupportedSmtOpcode(op: ir.IrOpcode) bool {
        return switch (op) {
            .nop, .const_i32, .const_i64, .mov, .load_local, .store_local, .i32_add, .i32_sub, .i32_mul, .i32_div_s, .i32_div_u, .i32_rem_s, .i32_rem_u, .i32_and, .i32_or, .i32_xor, .i32_shl, .i32_shr_u, .i32_shr_s, .i32_eqz, .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u, .i64_add, .i64_sub, .i64_mul, .i64_div_s, .i64_div_u, .i64_rem_s, .i64_rem_u, .i64_and, .i64_or, .i64_xor, .i64_shl, .i64_shr_u, .i64_shr_s, .i64_eqz, .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u, .i32_wrap_i64, .i64_extend_i32_s, .i64_extend_i32_u, .i32_load, .i64_load, .i32_store, .i64_store, .select, .jump, .branch_if, .ret, .drop => true,
            else => false,
        };
    }

    fn analyzeAcyclicCfg(self: *FormalVerifierZ3, cfg: *const ControlFlowGraph, topo_out: *std.ArrayList(u32)) !bool {
        if (cfg.blocks.items.len == 0 or cfg.entry_block >= cfg.blocks.items.len) return false;
        const n = cfg.blocks.items.len;
        const states = try self.allocator.alloc(BlockVisitState, n);
        defer self.allocator.free(states);
        @memset(states, .unvisited);

        var postorder = std.ArrayList(u32).empty;
        defer postorder.deinit(self.allocator);

        const ok = try dfsCfgAcyclic(cfg, cfg.entry_block, states, &postorder);
        if (!ok) return false;

        // Require all non-empty blocks to be reachable when CFG has multiple blocks
        for (cfg.blocks.items, 0..) |blk, idx| {
            if (states[idx] == .unvisited and blk.instructions.items.len > 0) return false;
        }

        var idx = postorder.items.len;
        while (idx > 0) {
            idx -= 1;
            try topo_out.append(self.allocator, postorder.items[idx]);
        }
        return true;
    }

    fn blockEdges(cfg: *const ControlFlowGraph, blk_id: u32) [2]?u32 {
        const blk = &cfg.blocks.items[blk_id];
        if (blk.successors[0] != null or blk.successors[1] != null) {
            return blk.successors;
        }
        if (blk.instructions.items.len > 0) {
            const last = blk.instructions.items[blk.instructions.items.len - 1];
            switch (last.op) {
                .jump => {
                    const target: u32 = @intCast(last.extra);
                    if (target < cfg.blocks.items.len) return .{ target, null };
                },
                .branch_if => {
                    const target: u32 = @intCast(last.extra);
                    const fallthrough: ?u32 = if (blk_id + 1 < cfg.blocks.items.len) blk_id + 1 else null;
                    if (target < cfg.blocks.items.len) return .{ target, fallthrough };
                },
                .ret => return .{ null, null },
                else => {},
            }
        }
        return .{ null, null };
    }

    fn dfsCfgAcyclic(
        cfg: *const ControlFlowGraph,
        blk_id: u32,
        states: []BlockVisitState,
        postorder: *std.ArrayList(u32),
    ) !bool {
        if (blk_id >= cfg.blocks.items.len) return false;
        switch (states[blk_id]) {
            .visiting => return false,
            .visited => return true,
            .unvisited => {},
        }
        const blk = &cfg.blocks.items[blk_id];
        if (blk.is_loop_header or blk.terminator == .br_table or blk.terminator == .unreachable_trap) return false;
        for (blk.instructions.items) |instr| {
            if (!isSupportedSmtOpcode(instr.op)) return false;
        }

        states[blk_id] = .visiting;
        const succs = blockEdges(cfg, blk_id);
        for (succs) |maybe_s| {
            if (maybe_s) |s| {
                if (!try dfsCfgAcyclic(cfg, s, states, postorder)) return false;
            }
        }
        states[blk_id] = .visited;
        try postorder.append(cfg.allocator, blk_id);
        return true;
    }

    fn inferOpResultWidth(op: ir.IrOpcode, instr: ir.IrInstr) u8 {
        return switch (op) {
            .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u, .i32_eqz, .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u, .i64_eqz, .i32_wrap_i64, .i32_load => 32,
            else => if (is64BitIrOp(op) or instr.src1 == .imm_i64 or instr.src2 == .imm_i64) 64 else 32,
        };
    }

    fn collectCfgMetadata(
        cfg: *const ControlFlowGraph,
        topo: *const std.ArrayList(u32),
        vreg_widths: *std.AutoHashMap(u16, u8),
        shared_inputs: *std.AutoHashMap(u32, u8),
        written_vregs: *std.AutoHashMap(u16, u8),
        written_locals: *std.AutoHashMap(u32, u8),
        uses_mem: *bool,
    ) !void {
        for (topo.items) |blk_id| {
            const block = &cfg.blocks.items[blk_id];
            for (block.instructions.items) |instr| {
                switch (instr.op) {
                    .i32_load, .i64_load, .i32_store, .i64_store => uses_mem.* = true,
                    else => {},
                }
                const w = inferOpResultWidth(instr.op, instr);
                const in_w = emit.opInputWidth(instr.op, instr);
                if (instr.dst == .vreg) {
                    const r = instr.dst.vreg;
                    const prev_w = written_vregs.get(r) orelse 0;
                    if (w > prev_w) try written_vregs.put(r, w);
                    const cur = vreg_widths.get(r) orelse 0;
                    if (w > cur) try vreg_widths.put(r, w);
                    const prev_in = shared_inputs.get(@as(u32, r)) orelse 0;
                    if (w > prev_in) try shared_inputs.put(@as(u32, r), w);
                } else if (instr.op == .store_local and instr.dst == .local) {
                    const l = instr.dst.local & 0x7FFF_FFFF;
                    const lw: u8 = if (instr.src1 == .imm_i64 or (instr.src1 == .vreg and (vreg_widths.get(instr.src1.vreg) orelse 32) == 64)) 64 else 32;
                    const prev_lw = written_locals.get(l) orelse 0;
                    if (lw > prev_lw) try written_locals.put(l, lw);
                }

                const ops = [_]ir.IrOperand{ instr.src1, instr.src2 };
                for (ops, 0..) |op, op_idx| {
                    const op_w: u8 = if (instr.op == .i64_store and op_idx == 0) 32 else in_w;
                    switch (op) {
                        .vreg => |r| {
                            const cur = vreg_widths.get(r) orelse 0;
                            if (op_w > cur) try vreg_widths.put(r, op_w);
                            const prev_in = shared_inputs.get(@as(u32, r)) orelse 0;
                            if (op_w > prev_in) try shared_inputs.put(@as(u32, r), op_w);
                        },
                        .local => |l| {
                            const k: u32 = 0x8000_0000 | (l & 0x7FFF_FFFF);
                            const prev_in = shared_inputs.get(k) orelse 0;
                            if (op_w > prev_in) try shared_inputs.put(k, op_w);
                        },
                        else => {},
                    }
                }
                if (instr.op == .select and instr.extra <= std.math.maxInt(u16)) {
                    const cr: u16 = @intCast(instr.extra);
                    if ((vreg_widths.get(cr) orelse 0) < 32) try vreg_widths.put(cr, 32);
                    if ((shared_inputs.get(@as(u32, cr)) orelse 0) < 32) try shared_inputs.put(@as(u32, cr), 32);
                }
            }
        }
    }

    const CfgSymState = struct {
        allocator: std.mem.Allocator,
        vreg_sym: std.AutoHashMap(u16, []const u8),
        vreg_width: std.AutoHashMap(u16, u8),
        local_sym: std.AutoHashMap(u32, []const u8),
        local_width: std.AutoHashMap(u32, u8),
        init_vreg_syms: std.AutoHashMap(u16, []const u8),
        init_local_syms: std.AutoHashMap(u32, []const u8),
        mem_sym: []const u8,
        owned_mem: bool = false,
        ret_sym: ?[]const u8 = null,
        ret_width: u8 = 32,

        fn init(allocator: std.mem.Allocator) CfgSymState {
            return .{
                .allocator = allocator,
                .vreg_sym = std.AutoHashMap(u16, []const u8).init(allocator),
                .vreg_width = std.AutoHashMap(u16, u8).init(allocator),
                .local_sym = std.AutoHashMap(u32, []const u8).init(allocator),
                .local_width = std.AutoHashMap(u32, u8).init(allocator),
                .init_vreg_syms = std.AutoHashMap(u16, []const u8).init(allocator),
                .init_local_syms = std.AutoHashMap(u32, []const u8).init(allocator),
                .mem_sym = "mem_in",
            };
        }

        fn deinit(self: *CfgSymState) void {
            var vit = self.vreg_sym.valueIterator();
            while (vit.next()) |s| self.allocator.free(s.*);
            self.vreg_sym.deinit();
            self.vreg_width.deinit();

            var lit = self.local_sym.valueIterator();
            while (lit.next()) |s| self.allocator.free(s.*);
            self.local_sym.deinit();
            self.local_width.deinit();

            var ivit = self.init_vreg_syms.valueIterator();
            while (ivit.next()) |s| self.allocator.free(s.*);
            self.init_vreg_syms.deinit();

            var ilit = self.init_local_syms.valueIterator();
            while (ilit.next()) |s| self.allocator.free(s.*);
            self.init_local_syms.deinit();

            if (self.owned_mem) self.allocator.free(self.mem_sym);
            if (self.ret_sym) |s| self.allocator.free(s);
        }

        fn initialVregSym(self: *const CfgSymState, r: u16) ?[]const u8 {
            return self.init_vreg_syms.get(r);
        }

        fn initialLocalSym(self: *const CfgSymState, l: u32) ?[]const u8 {
            return self.init_local_syms.get(l);
        }
    };

    fn emitMemoryHelpers(writer: *BufferWriter) !void {
        try emit.emitMemoryHelpers(writer);
    }

    fn emitCfgSmt(
        self: *FormalVerifierZ3,
        cfg: *const ControlFlowGraph,
        topo: *const std.ArrayList(u32),
        prefix: []const u8,
        vreg_widths: *const std.AutoHashMap(u16, u8),
        shared_inputs: *const std.AutoHashMap(u32, u8),
        uses_mem: bool,
        writer: *BufferWriter,
        state: *CfgSymState,
    ) !void {
        var versions = std.AutoHashMap(u16, u32).init(self.allocator);
        defer versions.deinit();
        var local_vers = std.AutoHashMap(u32, u32).init(self.allocator);
        defer local_vers.deinit();
        var reach_exprs = std.AutoHashMap(u32, []const u8).init(self.allocator);
        defer {
            var rit = reach_exprs.valueIterator();
            while (rit.next()) |s| self.allocator.free(s.*);
            reach_exprs.deinit();
        }

        var vit = vreg_widths.iterator();
        while (vit.next()) |entry| {
            const r = entry.key_ptr.*;
            const w = entry.value_ptr.*;
            try versions.put(r, 0);
            const init_name = try std.fmt.allocPrint(self.allocator, "vreg_{s}_{d}_0", .{ prefix, r });
            try writer.print("(declare-const {s} (_ BitVec {d}))\n", .{ init_name, w });
            try writer.print("(assert (= {s} vreg_in_{d}))\n", .{ init_name, r });
            try state.vreg_width.put(r, w);
            try state.vreg_sym.put(r, init_name);
            try state.init_vreg_syms.put(r, try self.allocator.dupe(u8, init_name));
        }

        var in_it = shared_inputs.iterator();
        while (in_it.next()) |entry| {
            const key = entry.key_ptr.*;
            if ((key & 0x8000_0000) == 0) continue;
            const l = key & 0x7FFF_FFFF;
            const w = entry.value_ptr.*;
            try local_vers.put(l, 0);
            const l_name = try std.fmt.allocPrint(self.allocator, "local_{s}_{d}_0", .{ prefix, l });
            try writer.print("(declare-const {s} (_ BitVec {d}))\n", .{ l_name, w });
            try writer.print("(assert (= {s} local_in_{d}))\n", .{ l_name, l });
            try state.local_width.put(l, w);
            try state.local_sym.put(l, l_name);
            try state.init_local_syms.put(l, try self.allocator.dupe(u8, l_name));
        }

        try reach_exprs.put(cfg.entry_block, try self.allocator.dupe(u8, "true"));
        var mem_ver: u32 = 0;

        try writer.print("\n; SSA Instructions for CFG {s}\n", .{prefix});
        for (topo.items) |blk_id| {
            const block = &cfg.blocks.items[blk_id];
            const reach_cond = reach_exprs.get(blk_id) orelse "true";
            var has_term = false;

            for (block.instructions.items, 0..) |instr, instr_idx| {
                switch (instr.op) {
                    .nop, .drop => continue,
                    .jump => {
                        has_term = true;
                        const target: u32 = @intCast(instr.extra);
                        try addReachCondition(self.allocator, &reach_exprs, target, reach_cond);
                        continue;
                    },
                    .branch_if => {
                        has_term = true;
                        const cond_w: u8 = if (instr.src1 == .vreg) (state.vreg_width.get(instr.src1.vreg) orelse 32) else 32;
                        var cond_buf = std.ArrayList(u8).empty;
                        defer cond_buf.deinit(self.allocator);
                        var cw = BufferWriter{ .buf = &cond_buf, .allocator = self.allocator };
                        try emitSingleOperand(instr.src1, prefix, cond_w, &versions, &local_vers, &cw);
                        const pred_taken = if (instr.invert_cond)
                            try std.fmt.allocPrint(self.allocator, "(and {s} (= {s} (_ bv0 {d})))", .{ reach_cond, cond_buf.items, cond_w })
                        else
                            try std.fmt.allocPrint(self.allocator, "(and {s} (not (= {s} (_ bv0 {d}))))", .{ reach_cond, cond_buf.items, cond_w });
                        defer self.allocator.free(pred_taken);
                        const pred_fall = try std.fmt.allocPrint(self.allocator, "(and {s} (not {s}))", .{ reach_cond, pred_taken });
                        defer self.allocator.free(pred_fall);

                        const taken_t: u32 = @intCast(instr.extra);
                        try addReachCondition(self.allocator, &reach_exprs, taken_t, pred_taken);
                        const succs = blockEdges(cfg, blk_id);
                        if (succs[1]) |fall_t| {
                            if (fall_t != taken_t) {
                                try addReachCondition(self.allocator, &reach_exprs, fall_t, pred_fall);
                            } else {
                                try addReachCondition(self.allocator, &reach_exprs, fall_t, reach_cond);
                            }
                        } else if (succs[0]) |s0| {
                            if (s0 != taken_t) try addReachCondition(self.allocator, &reach_exprs, s0, pred_fall);
                        }
                        continue;
                    },
                    .ret => {
                        has_term = true;
                        if (instr.src1 != .none) {
                            const rw: u8 = if (instr.src1 == .vreg) (state.vreg_width.get(instr.src1.vreg) orelse 32) else 32;
                            var val_buf = std.ArrayList(u8).empty;
                            defer val_buf.deinit(self.allocator);
                            var vw = BufferWriter{ .buf = &val_buf, .allocator = self.allocator };
                            try emitSingleOperand(instr.src1, prefix, rw, &versions, &local_vers, &vw);
                            const ret_name = try std.fmt.allocPrint(self.allocator, "ret_{s}_{d}_{d}", .{ prefix, blk_id, instr_idx });
                            try writer.print("(declare-const {s} (_ BitVec {d}))\n", .{ ret_name, rw });
                            if (state.ret_sym) |prev_ret| {
                                try writer.print("(assert (= {s} (ite {s} {s} {s})))\n", .{ ret_name, reach_cond, val_buf.items, prev_ret });
                                self.allocator.free(prev_ret);
                            } else {
                                try writer.print("(assert (= {s} {s}))\n", .{ ret_name, val_buf.items });
                            }
                            state.ret_sym = ret_name;
                            state.ret_width = rw;
                        }
                        continue;
                    },
                    .i32_store, .i64_store => {
                        if (!uses_mem) return error.UnsupportedOpcode;
                        const sw: u8 = if (instr.op == .i64_store) 64 else 32;
                        const mem_helper = if (sw == 64) "z_mem_write64" else "z_mem_write32";
                        mem_ver += 1;
                        const next_mem = try std.fmt.allocPrint(self.allocator, "mem_{s}_{d}", .{ prefix, mem_ver });
                        try writer.print("(declare-const {s} (Array (_ BitVec 32) (_ BitVec 8)))\n", .{next_mem});

                        var addr_buf = std.ArrayList(u8).empty;
                        defer addr_buf.deinit(self.allocator);
                        var aw = BufferWriter{ .buf = &addr_buf, .allocator = self.allocator };
                        try emitMemAddrExpr(instr.src1, instr.extra, prefix, &versions, &local_vers, &aw);

                        var val_buf = std.ArrayList(u8).empty;
                        defer val_buf.deinit(self.allocator);
                        var vw = BufferWriter{ .buf = &val_buf, .allocator = self.allocator };
                        try emitSingleOperand(instr.src2, prefix, sw, &versions, &local_vers, &vw);

                        try writer.print("(assert (= {s} (ite {s} ({s} {s} {s} {s}) {s})))\n", .{
                            next_mem, reach_cond, mem_helper, state.mem_sym, addr_buf.items, val_buf.items, state.mem_sym,
                        });
                        if (state.owned_mem) self.allocator.free(state.mem_sym);
                        state.mem_sym = next_mem;
                        state.owned_mem = true;
                        continue;
                    },
                    .store_local => {
                        if (instr.dst != .local) return error.UnsupportedOperand;
                        const l = instr.dst.local & 0x7FFF_FFFF;
                        const lw = state.local_width.get(l) orelse 32;
                        const cur_lv = local_vers.get(l) orelse 0;
                        const next_lv = cur_lv + 1;
                        const next_name = try std.fmt.allocPrint(self.allocator, "local_{s}_{d}_{d}", .{ prefix, l, next_lv });
                        const prev_name = state.local_sym.get(l) orelse unreachable;
                        try writer.print("(declare-const {s} (_ BitVec {d}))\n", .{ next_name, lw });
                        var val_buf = std.ArrayList(u8).empty;
                        defer val_buf.deinit(self.allocator);
                        var vw = BufferWriter{ .buf = &val_buf, .allocator = self.allocator };
                        try emitSingleOperand(instr.src1, prefix, lw, &versions, &local_vers, &vw);
                        try writer.print("(assert (= {s} (ite {s} {s} {s})))\n", .{ next_name, reach_cond, val_buf.items, prev_name });
                        self.allocator.free(prev_name);
                        try state.local_sym.put(l, next_name);
                        try local_vers.put(l, next_lv);
                        continue;
                    },
                    else => {},
                }

                if (instr.dst == .none) continue;
                if (instr.dst != .vreg) return error.UnsupportedOperand;
                const dst_r = instr.dst.vreg;
                const w = vreg_widths.get(dst_r) orelse inferOpResultWidth(instr.op, instr);

                const cur_ver = versions.get(dst_r) orelse 0;
                const next_ver = cur_ver + 1;
                const next_name = try std.fmt.allocPrint(self.allocator, "vreg_{s}_{d}_{d}", .{ prefix, dst_r, next_ver });
                const prev_name = state.vreg_sym.get(dst_r) orelse unreachable;

                var expr_buf = std.ArrayList(u8).empty;
                defer expr_buf.deinit(self.allocator);
                var ew = BufferWriter{ .buf = &expr_buf, .allocator = self.allocator };
                try emitOperandSmt(instr, prefix, w, state.mem_sym, &versions, &local_vers, &ew);

                try writer.print("(declare-const {s} (_ BitVec {d}))\n", .{ next_name, w });
                if (std.mem.eql(u8, reach_cond, "true")) {
                    try writer.print("(assert (= {s} {s}))\n", .{ next_name, expr_buf.items });
                } else {
                    try writer.print("(assert (= {s} (ite {s} {s} {s})))\n", .{ next_name, reach_cond, expr_buf.items, prev_name });
                }

                self.allocator.free(prev_name);
                try state.vreg_sym.put(dst_r, next_name);
                try state.vreg_width.put(dst_r, w);
                try versions.put(dst_r, next_ver);
            }
            if (!has_term) {
                const succs = blockEdges(cfg, blk_id);
                if (succs[0]) |s0| {
                    try addReachCondition(self.allocator, &reach_exprs, s0, reach_cond);
                }
            }
        }
    }

    fn addReachCondition(
        allocator: std.mem.Allocator,
        map: *std.AutoHashMap(u32, []const u8),
        target: u32,
        cond: []const u8,
    ) !void {
        if (map.get(target)) |existing| {
            const merged = try std.fmt.allocPrint(allocator, "(or {s} {s})", .{ existing, cond });
            allocator.free(existing);
            try map.put(target, merged);
        } else {
            try map.put(target, try allocator.dupe(u8, cond));
        }
    }

    fn emitMemAddrExpr(base: ir.IrOperand, offset: u64, prefix: []const u8, versions: *const std.AutoHashMap(u16, u32), local_vers: *const std.AutoHashMap(u32, u32), writer: *BufferWriter) !void {
        try emit.emitMemAddrExpr(base, offset, prefix, versions, local_vers, writer);
    }

    fn emitOperandSmt(instr: ir.IrInstr, prefix: []const u8, width: u8, mem_sym: []const u8, versions: *const std.AutoHashMap(u16, u32), local_vers: *const std.AutoHashMap(u32, u32), writer: *BufferWriter) !void {
        try emit.emitOperandSmt(instr, prefix, width, mem_sym, versions, local_vers, writer);
    }

    fn emitSingleOperand(op: ir.IrOperand, prefix: []const u8, width: u8, versions: *const std.AutoHashMap(u16, u32), local_vers: *const std.AutoHashMap(u32, u32), writer: *BufferWriter) !void {
        try emit.emitSingleOperand(op, prefix, width, versions, local_vers, writer);
    }

    pub fn proveViaZ3Native(self: *FormalVerifierZ3, cfg1: *const ControlFlowGraph, cfg2: *const ControlFlowGraph) ?bool {
        _ = self;
        return native.proveViaZ3Native(cfg1, cfg2);
    }

    pub const NativeArch = lowering.NativeArch;

    pub fn verifyLoweringEquivalence(self: *FormalVerifierZ3, ir_op: ir.IrOpcode, native_opcode: []const u8, arch: NativeArch) !ProofResult {
        return lowering.verifyLoweringEquivalence(self.allocator, ir_op, native_opcode, arch);
    }

    pub fn verifyTableBoundsInvariant(self: *FormalVerifierZ3, has_explicit_trap_on_oob: bool) !ProofResult {
        return lowering.verifyTableBoundsInvariant(self.allocator, has_explicit_trap_on_oob);
    }

    pub fn findZ3Executable() ?[]const u8 {
        return lowering.findZ3Executable();
    }

    pub fn evalSmtLib2InMemory(allocator: std.mem.Allocator, smt_script: []const u8) ?SolverVerdict {
        return native.evalSmtLib2InMemory(allocator, smt_script);
    }

    pub fn solveSmtViaZ3SolverProcess(self: *FormalVerifierZ3, smt_script: []const u8) !?SolverVerdict {
        return lowering.solveSmtViaZ3SolverProcess(self.allocator, smt_script);
    }

    pub fn solveSmtViaZ3CliProcess(self: *FormalVerifierZ3, smt_script: []const u8) !?SolverVerdict {
        return lowering.solveSmtViaZ3CliProcess(self.allocator, smt_script);
    }

    /// Combined solver query with the outcome and route kept whole.
    pub fn solveSmtDetailed(self: *FormalVerifierZ3, smt_script: []const u8) SolverReport {
        return lowering.solveSmtDetailed(self.allocator, smt_script);
    }

    /// CLI-route solver query with the outcome and route kept whole.
    pub fn solveSmtCliDetailed(allocator: std.mem.Allocator, smt_script: []const u8) SolverReport {
        return lowering.solveSmtCliDetailed(allocator, smt_script);
    }

    /// True only when a solver genuinely answers: the native library
    /// passes the identity probes, or a validated CLI binary does.
    pub fn isZ3Available(allocator: std.mem.Allocator) bool {
        return lowering.isSolverAvailable(allocator);
    }

    /// Formally verifies GVN/CSE rewrites by proving full bitvector semantic equivalence.
    pub fn verifyGvnPass(self: *FormalVerifierZ3, cfg_before: *const ControlFlowGraph, cfg_after: *const ControlFlowGraph) !ProofResult {
        return self.proveEquivalence(cfg_before, cfg_after);
    }

    /// Formally verifies LICM hoisting from `loop_header` into its preheader by checking
    /// side-effect safety, loop-invariance, and 1-iteration acyclic trace equivalence via Z3.
    pub fn verifyLicmPass(
        self: *FormalVerifierZ3,
        cfg_before: *const ControlFlowGraph,
        cfg_after: *const ControlFlowGraph,
        loop_header_after: u32,
    ) !ProofResult {
        if (loop_header_after >= cfg_after.blocks.items.len) return .refuted_by_internal;
        const header_after = &cfg_after.blocks.items[loop_header_after];
        if (header_after.predecessors.items.len == 0) return .refuted_by_internal;
        const preheader_id = header_after.predecessors.items[0];
        if (preheader_id >= cfg_after.blocks.items.len) return .refuted_by_internal;

        var loop_writes = std.AutoHashMap(u16, void).init(self.allocator);
        defer loop_writes.deinit();
        var loop_mem_writes = false;
        for (header_after.instructions.items) |ins| {
            if (ins.dst == .vreg) try loop_writes.put(ins.dst.vreg, {});
            if (ins.op == .i32_store or ins.op == .i64_store) loop_mem_writes = true;
        }

        const ph_bb = &cfg_after.blocks.items[preheader_id];
        for (ph_bb.instructions.items) |ins| {
            if (ins.op == .jump or ins.op == .nop) continue;
            if (ins.op == .i32_store or ins.op == .i64_store or ins.op == .i32_div_s or ins.op == .i32_div_u or ins.op == .i32_rem_s or ins.op == .i32_rem_u or ins.op == .call or ins.op == .unreachable_trap) {
                return .refuted_by_internal;
            }
            if ((ins.op == .i32_load or ins.op == .i64_load) and loop_mem_writes) return .refuted_by_internal;
            if (ins.src1 == .vreg and loop_writes.contains(ins.src1.vreg)) return .refuted_by_internal;
            if (ins.src2 == .vreg and loop_writes.contains(ins.src2.vreg)) return .refuted_by_internal;
            if (ins.dst == .vreg and loop_writes.contains(ins.dst.vreg)) return .refuted_by_internal;
        }

        // Flatten single-pass acyclic trace (preheader + loop header body) for Z3 proof.
        var flat_b = ControlFlowGraph.init(self.allocator);
        defer flat_b.deinit();
        const fb0 = try flat_b.newBlock();
        for (cfg_before.blocks.items) |blk| {
            for (blk.instructions.items) |ins| {
                if (ins.op == .jump or ins.op == .branch_if or ins.op == .phi) continue;
                try flat_b.blocks.items[fb0].addInstr(ins);
            }
        }

        var flat_a = ControlFlowGraph.init(self.allocator);
        defer flat_a.deinit();
        const fa0 = try flat_a.newBlock();
        for (ph_bb.instructions.items) |ins| {
            if (ins.op == .jump or ins.op == .branch_if or ins.op == .phi) continue;
            try flat_a.blocks.items[fa0].addInstr(ins);
        }
        for (header_after.instructions.items) |ins| {
            if (ins.op == .jump or ins.op == .branch_if or ins.op == .phi) continue;
            try flat_a.blocks.items[fa0].addInstr(ins);
        }
        return self.proveEquivalence(&flat_b, &flat_a);
    }

    /// Formally proves via Z3 bitvector arithmetic that an eliminated bounds check (`skip_bounds_check`)
    /// for `base in [min_val, max_val]` at `(mem_offset, access_size)` cannot overflow or exceed `heap_limit`.
    pub fn verifyBceElimination(
        self: *FormalVerifierZ3,
        min_val: i64,
        max_val: i64,
        mem_offset: u64,
        access_size: u8,
        heap_limit: u64,
    ) !ProofResult {
        if (min_val < 0 or max_val < min_val or max_val > std.math.maxInt(u32)) return .inconclusive;

        var smt_query = std.ArrayList(u8).empty;
        defer smt_query.deinit(self.allocator);
        var writer = BufferWriter{ .buf = &smt_query, .allocator = self.allocator };

        try writer.writeAll("(set-logic QF_BV)\n");
        try writer.writeAll("(declare-const base (_ BitVec 32))\n");
        try writer.print("(assert (bvuge base (_ bv{d} 32)))\n", .{@as(u64, @intCast(min_val))});
        try writer.print("(assert (bvule base (_ bv{d} 32)))\n", .{@as(u64, @intCast(max_val))});
        try writer.writeAll("(define-fun base64 () (_ BitVec 64) ((_ zero_extend 32) base))\n");
        try writer.print("(define-fun eff () (_ BitVec 64) (bvadd base64 (_ bv{d} 64)))\n", .{mem_offset});
        try writer.print("(define-fun end_addr () (_ BitVec 64) (bvadd eff (_ bv{d} 64)))\n", .{access_size});
        try writer.print(
            "(assert (or (bvult eff base64) (bvult end_addr eff) (bvugt end_addr (_ bv{d} 64))))\n",
            .{heap_limit},
        );
        try writer.writeAll("(check-sat)\n");

        const report = self.solveSmtDetailed(smt_query.items);
        return switch (report.outcome) {
            .verdict => |verdict| if (verdict == .unsat) .proved_by_solver else .refuted_by_solver,
            .unknown_answer, .no_verdict => .inconclusive,
            .error_output, .exec_failure => .solver_error,
            .unavailable => if (native.verifyBceBoundInternalFallback(min_val, max_val, mem_offset, access_size, heap_limit))
                .proved_by_internal
            else
                .refuted_by_internal,
        };
    }
};
