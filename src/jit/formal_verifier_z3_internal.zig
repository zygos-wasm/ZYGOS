const std = @import("std");
const ir = @import("ir.zig");

pub const ControlFlowGraph = ir.ControlFlowGraph;

/// Internal fallback prover: concrete bitvector evaluation plus a
/// canonical symbolic form for single-block CFGs. It never borrows a
/// solver verdict; its tri-state keeps a proof, a refutation, and an
/// undecidable query apart. Used only when no trusted solver route
/// answered.
pub fn verifyBceBoundInternalFallback(min_val: i64, max_val: i64, mem_offset: u64, access_size: u8, heap_limit: u64) bool {
    if (min_val < 0 or max_val < min_val or max_val > std.math.maxInt(u32)) return false;
    const max_u64: u64 = @intCast(max_val);
    const with_off = std.math.add(u64, max_u64, mem_offset) catch return false;
    const end_addr = std.math.add(u64, with_off, access_size) catch return false;
    return end_addr <= heap_limit;
}

const SymNode = union(enum) {
    vreg_in: u16,
    local_in: u32,
    imm: u64,
    bin: struct { op: ir.IrOpcode, lhs: u32, rhs: u32 },
    un: struct { op: ir.IrOpcode, arg: u32 },
    opaque_val: u32,
};

fn evalConcreteCfg(
    allocator: std.mem.Allocator,
    cfg: *const ControlFlowGraph,
    seed: u64,
    vregs_out: *std.AutoHashMap(u16, u64),
    locals_out: *std.AutoHashMap(u32, u64),
    mem_out: *std.AutoHashMap(u64, u64),
    ret_out: *?u64,
) !bool {
    var vregs = std.AutoHashMap(u16, u64).init(allocator);
    defer vregs.deinit();
    var locals = std.AutoHashMap(u32, u64).init(allocator);
    defer locals.deinit();

    const getOp = struct {
        fn val(op: ir.IrOperand, vr_map: *std.AutoHashMap(u16, u64), loc_map: *std.AutoHashMap(u32, u64), s: u64) !u64 {
            return switch (op) {
                .vreg => |r| blk: {
                    if (vr_map.get(r)) |v| break :blk v;
                    const init_v = (s ^ (@as(u64, r) *% 0x9E3779B97F4A7C15));
                    try vr_map.put(r, init_v);
                    break :blk init_v;
                },
                .local => |l| blk: {
                    const lid = l & 0x7FFF_FFFF;
                    if (loc_map.get(lid)) |v| break :blk v;
                    const init_v = (s ^ ((@as(u64, lid) +% 17) *% 0xBF58476D1CE4E5B9));
                    try loc_map.put(lid, init_v);
                    break :blk init_v;
                },
                .imm_i32 => |v| @as(u64, @as(u32, @bitCast(v))),
                .imm_i64 => |v| @bitCast(v),
                else => return error.UnsupportedOperand,
            };
        }
    };

    if (cfg.blocks.items.len == 0 or cfg.entry_block >= cfg.blocks.items.len) return false;
    var cur_blk: ?u32 = cfg.entry_block;
    var steps: usize = 0;
    while (cur_blk) |bid| : (steps += 1) {
        if (steps > cfg.blocks.items.len or bid >= cfg.blocks.items.len) return false;
        const bb = &cfg.blocks.items[bid];
        if (bb.is_loop_header) return false;
        var next_blk: ?u32 = bb.successors[0];
        for (bb.instructions.items) |ins| {
            switch (ins.op) {
                .nop, .drop => continue,
                .jump => {
                    next_blk = @intCast(ins.extra);
                    break;
                },
                .branch_if => {
                    const cond = try getOp.val(ins.src1, &vregs, &locals, seed);
                    const cond_nz = (@as(u32, @truncate(cond)) != 0);
                    const take = if (ins.invert_cond) !cond_nz else cond_nz;
                    next_blk = if (take) @intCast(ins.extra) else bb.successors[1];
                    break;
                },
                .ret => {
                    if (ins.src1 != .none) ret_out.* = try getOp.val(ins.src1, &vregs, &locals, seed);
                    next_blk = null;
                    break;
                },
                .store_local => {
                    const lid = ins.dst.local & 0x7FFF_FFFF;
                    const v = try getOp.val(ins.src1, &vregs, &locals, seed);
                    try locals.put(lid, v);
                    try locals_out.put(lid, v);
                },
                .i32_store, .i64_store => {
                    const base = try getOp.val(ins.src1, &vregs, &locals, seed);
                    const addr = (@as(u32, @truncate(base)) +% @as(u32, @truncate(ins.extra)));
                    const v = try getOp.val(ins.src2, &vregs, &locals, seed);
                    try mem_out.put(addr, v);
                },
                else => {
                    if (ins.dst != .vreg) return false;
                    const s1 = try getOp.val(ins.src1, &vregs, &locals, seed);
                    const s2 = if (ins.src2 != .none) try getOp.val(ins.src2, &vregs, &locals, seed) else 0;
                    const res: u64 = switch (ins.op) {
                        .mov, .const_i32, .const_i64, .load_local => s1,
                        .i32_add => @as(u32, @truncate(s1)) +% @as(u32, @truncate(s2)),
                        .i32_sub => @as(u32, @truncate(s1)) -% @as(u32, @truncate(s2)),
                        .i32_mul => @as(u32, @truncate(s1)) *% @as(u32, @truncate(s2)),
                        .i32_div_u => blk: {
                            const d = @as(u32, @truncate(s2));
                            if (d == 0) return false;
                            break :blk @as(u32, @truncate(s1)) / d;
                        },
                        .i32_rem_u => blk: {
                            const d = @as(u32, @truncate(s2));
                            if (d == 0) return false;
                            break :blk @as(u32, @truncate(s1)) % d;
                        },
                        .i32_and => @as(u32, @truncate(s1)) & @as(u32, @truncate(s2)),
                        .i32_or => @as(u32, @truncate(s1)) | @as(u32, @truncate(s2)),
                        .i32_xor => @as(u32, @truncate(s1)) ^ @as(u32, @truncate(s2)),
                        .i32_shl => @as(u32, @truncate(s1)) << @intCast(@as(u32, @truncate(s2)) & 31),
                        .i32_shr_u => @as(u32, @truncate(s1)) >> @intCast(@as(u32, @truncate(s2)) & 31),
                        .i32_shr_s => @as(u32, @bitCast(@as(i32, @bitCast(@as(u32, @truncate(s1)))) >> @intCast(@as(u32, @truncate(s2)) & 31))),
                        .i64_add => s1 +% s2,
                        .i64_sub => s1 -% s2,
                        .i64_mul => s1 *% s2,
                        .i64_div_u => blk: {
                            if (s2 == 0) return false;
                            break :blk s1 / s2;
                        },
                        .i64_rem_u => blk: {
                            if (s2 == 0) return false;
                            break :blk s1 % s2;
                        },
                        .i64_and => s1 & s2,
                        .i64_or => s1 | s2,
                        .i64_xor => s1 ^ s2,
                        .i64_shl => s1 << @intCast(s2 & 63),
                        .i64_shr_u => s1 >> @intCast(s2 & 63),
                        .i32_load, .i64_load => blk: {
                            const addr = (@as(u32, @truncate(s1)) +% @as(u32, @truncate(ins.extra)));
                            break :blk mem_out.get(addr) orelse (seed ^ addr);
                        },
                        else => return false,
                    };
                    try vregs.put(ins.dst.vreg, res);
                    try vregs_out.put(ins.dst.vreg, res);
                },
            }
        }
        cur_blk = next_blk;
    }
    return true;
}

fn buildSingleBlockCanonical(
    allocator: std.mem.Allocator,
    cfg: *const ControlFlowGraph,
    nodes: *std.ArrayList(SymNode),
    vreg_map: *std.AutoHashMap(u16, u32),
) !bool {
    if (cfg.blocks.items.len != 1 or cfg.blocks.items[0].is_loop_header) return false;
    var mem_map = std.AutoHashMap(u64, u32).init(allocator);
    defer mem_map.deinit();

    const internSym = struct {
        fn getOrAdd(alloc: std.mem.Allocator, ns: *std.ArrayList(SymNode), n: SymNode) !u32 {
            for (ns.items, 0..) |ex, idx| {
                if (std.meta.eql(ex, n)) return @intCast(idx);
            }
            try ns.append(alloc, n);
            return @intCast(ns.items.len - 1);
        }
        fn operand(alloc: std.mem.Allocator, ns: *std.ArrayList(SymNode), vm: *std.AutoHashMap(u16, u32), op: ir.IrOperand) !?u32 {
            return switch (op) {
                .vreg => |r| vm.get(r) orelse try getOrAdd(alloc, ns, .{ .vreg_in = r }),
                .imm_i32 => |v| try getOrAdd(alloc, ns, .{ .imm = @as(u32, @bitCast(v)) }),
                .imm_i64 => |v| try getOrAdd(alloc, ns, .{ .imm = @bitCast(v) }),
                else => null,
            };
        }
    };

    for (cfg.blocks.items[0].instructions.items) |ins| {
        if (ins.op == .nop or ins.op == .drop) continue;
        if (ins.op == .i32_store or ins.op == .i64_store) {
            const addr_id = (try internSym.operand(allocator, nodes, vreg_map, ins.src1)) orelse return false;
            const val_id = (try internSym.operand(allocator, nodes, vreg_map, ins.src2)) orelse return false;
            const key = (@as(u64, addr_id) << 32) | @as(u32, @truncate(ins.extra));
            try mem_map.put(key, val_id);
            continue;
        }
        if (ins.dst != .vreg) return false;
        const s1 = (try internSym.operand(allocator, nodes, vreg_map, ins.src1)) orelse return false;
        const id: u32 = switch (ins.op) {
            .mov, .const_i32, .const_i64 => s1,
            .i32_load, .i64_load => blk: {
                const key = (@as(u64, s1) << 32) | @as(u32, @truncate(ins.extra));
                break :blk mem_map.get(key) orelse return false;
            },
            .i32_add, .i32_sub, .i32_mul, .i32_div_u, .i32_rem_u, .i32_and, .i32_or, .i32_xor, .i32_shl, .i32_shr_u, .i32_shr_s => blk: {
                var s2 = (try internSym.operand(allocator, nodes, vreg_map, ins.src2)) orelse return false;
                var a = s1;
                const n1 = nodes.items[a];
                const n2 = nodes.items[s2];
                // Algebraic identities & canonicalization
                if (ins.op == .i32_add) {
                    if (n2 == .imm and n2.imm == 0) break :blk a;
                    if (n1 == .imm and n1.imm == 0) break :blk s2;
                    if (a == s2) {
                        const one = try internSym.getOrAdd(allocator, nodes, .{ .imm = 1 });
                        break :blk try internSym.getOrAdd(allocator, nodes, .{ .bin = .{ .op = .i32_shl, .lhs = a, .rhs = one } });
                    }
                } else if (ins.op == .i32_mul) {
                    if (n2 == .imm and n2.imm == 1) break :blk a;
                    if (n1 == .imm and n1.imm == 1) break :blk s2;
                    if ((n2 == .imm and n2.imm == 0) or (n1 == .imm and n1.imm == 0)) {
                        break :blk try internSym.getOrAdd(allocator, nodes, .{ .imm = 0 });
                    }
                    if (n2 == .imm and n2.imm > 0 and (n2.imm & (n2.imm - 1)) == 0) {
                        const sh = try internSym.getOrAdd(allocator, nodes, .{ .imm = @ctz(@as(u32, @truncate(n2.imm))) });
                        break :blk try internSym.getOrAdd(allocator, nodes, .{ .bin = .{ .op = .i32_shl, .lhs = a, .rhs = sh } });
                    }
                    if (n1 == .imm and n1.imm > 0 and (n1.imm & (n1.imm - 1)) == 0) {
                        const sh = try internSym.getOrAdd(allocator, nodes, .{ .imm = @ctz(@as(u32, @truncate(n1.imm))) });
                        break :blk try internSym.getOrAdd(allocator, nodes, .{ .bin = .{ .op = .i32_shl, .lhs = s2, .rhs = sh } });
                    }
                } else if (ins.op == .i32_div_u) {
                    if (n2 == .imm and n2.imm == 1) break :blk a;
                    if (n2 == .imm and n2.imm > 0 and (n2.imm & (n2.imm - 1)) == 0) {
                        const sh = try internSym.getOrAdd(allocator, nodes, .{ .imm = @ctz(@as(u32, @truncate(n2.imm))) });
                        break :blk try internSym.getOrAdd(allocator, nodes, .{ .bin = .{ .op = .i32_shr_u, .lhs = a, .rhs = sh } });
                    }
                } else if (ins.op == .i32_rem_u) {
                    if (n2 == .imm and n2.imm > 0 and (n2.imm & (n2.imm - 1)) == 0) {
                        const mask = try internSym.getOrAdd(allocator, nodes, .{ .imm = n2.imm - 1 });
                        break :blk try internSym.getOrAdd(allocator, nodes, .{ .bin = .{ .op = .i32_and, .lhs = a, .rhs = mask } });
                    }
                } else if (ins.op == .i32_xor and a == s2) {
                    break :blk try internSym.getOrAdd(allocator, nodes, .{ .imm = 0 });
                }
                if (ins.op == .i32_add or ins.op == .i32_mul or ins.op == .i32_and or ins.op == .i32_or or ins.op == .i32_xor) {
                    if (s2 < a) {
                        const tmp = a;
                        a = s2;
                        s2 = tmp;
                    }
                }
                break :blk try internSym.getOrAdd(allocator, nodes, .{ .bin = .{ .op = ins.op, .lhs = a, .rhs = s2 } });
            },
            else => return false,
        };
        try vreg_map.put(ins.dst.vreg, id);
    }
    return true;
}

/// Verdict of the internal fallback prover: a proof, a refutation
/// (concrete counterexample or differing canonical forms), or undecided
/// when the query's shape cannot be evaluated internally at all.
pub const InternalVerdict = enum { proved, refuted, undecided };

/// Honest internal fallback prover used only when neither libz3 nor the z3 CLI is available.
/// Rejects any counterexample found via concrete bitvector evaluation and otherwise requires canonical symbolic proof.
/// A query it cannot evaluate reports undecided instead of borrowing the answer of a different outcome.
pub fn proveEquivalenceInternalFallback(
    allocator: std.mem.Allocator,
    cfg_before: *const ControlFlowGraph,
    cfg_after: *const ControlFlowGraph,
) InternalVerdict {
    const seeds = [_]u64{ 0, 1, 2, 0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFF, 0x1234_5678, 0xDEAD_BEEF };
    for (seeds) |seed| {
        var vb = std.AutoHashMap(u16, u64).init(allocator);
        defer vb.deinit();
        var va = std.AutoHashMap(u16, u64).init(allocator);
        defer va.deinit();
        var lb = std.AutoHashMap(u32, u64).init(allocator);
        defer lb.deinit();
        var la = std.AutoHashMap(u32, u64).init(allocator);
        defer la.deinit();
        var mb = std.AutoHashMap(u64, u64).init(allocator);
        defer mb.deinit();
        var ma = std.AutoHashMap(u64, u64).init(allocator);
        defer ma.deinit();
        var rb: ?u64 = null;
        var ra: ?u64 = null;

        const ok_b = evalConcreteCfg(allocator, cfg_before, seed, &vb, &lb, &mb, &rb) catch return .undecided;
        const ok_a = evalConcreteCfg(allocator, cfg_after, seed, &va, &la, &ma, &ra) catch return .undecided;
        if (!ok_b or !ok_a) return .undecided;
        if (rb != ra) return .refuted;

        var vit = vb.iterator();
        while (vit.next()) |e| {
            const av = va.get(e.key_ptr.*) orelse (seed ^ (@as(u64, e.key_ptr.*) *% 0x9E3779B97F4A7C15));
            if (av != e.value_ptr.*) return .refuted;
        }
        var lit = lb.iterator();
        while (lit.next()) |e| {
            const av = la.get(e.key_ptr.*) orelse (seed ^ ((@as(u64, e.key_ptr.*) +% 17) *% 0xBF58476D1CE4E5B9));
            if (av != e.value_ptr.*) return .refuted;
        }
        var mit = mb.iterator();
        while (mit.next()) |e| {
            const av = ma.get(e.key_ptr.*) orelse (seed ^ e.key_ptr.*);
            if (av != e.value_ptr.*) return .refuted;
        }
    }

    var nodes = std.ArrayList(SymNode).empty;
    defer nodes.deinit(allocator);
    var map_b = std.AutoHashMap(u16, u32).init(allocator);
    defer map_b.deinit();
    var map_a = std.AutoHashMap(u16, u32).init(allocator);
    defer map_a.deinit();

    const sym_b = buildSingleBlockCanonical(allocator, cfg_before, &nodes, &map_b) catch return .undecided;
    const sym_a = buildSingleBlockCanonical(allocator, cfg_after, &nodes, &map_a) catch return .undecided;
    if (!sym_b or !sym_a) return .undecided;

    var it = map_b.iterator();
    while (it.next()) |e| {
        const a_id = map_a.get(e.key_ptr.*) orelse return .refuted;
        if (a_id != e.value_ptr.*) return .refuted;
    }
    var it2 = map_a.iterator();
    while (it2.next()) |e| {
        const b_id = map_b.get(e.key_ptr.*) orelse return .refuted;
        if (b_id != e.value_ptr.*) return .refuted;
    }
    return .proved;
}

test "FormalVerifierZ3 internal fallback proves power-of-two mul/div_u/rem_u strength reductions" {
    const alloc = std.testing.allocator;
    var cfg_b = ControlFlowGraph.init(alloc);
    defer cfg_b.deinit();
    const b0 = try cfg_b.newBlock();
    try cfg_b.blocks.items[b0].addInstr(.{ .op = .i32_mul, .dst = .{ .vreg = 1 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .imm_i32 = 16 } });
    try cfg_b.blocks.items[b0].addInstr(.{ .op = .i32_div_u, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .imm_i32 = 8 } });
    try cfg_b.blocks.items[b0].addInstr(.{ .op = .i32_rem_u, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .imm_i32 = 32 } });

    var cfg_a = ControlFlowGraph.init(alloc);
    defer cfg_a.deinit();
    const a0 = try cfg_a.newBlock();
    try cfg_a.blocks.items[a0].addInstr(.{ .op = .i32_shl, .dst = .{ .vreg = 1 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .imm_i32 = 4 } });
    try cfg_a.blocks.items[a0].addInstr(.{ .op = .i32_shr_u, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .imm_i32 = 3 } });
    try cfg_a.blocks.items[a0].addInstr(.{ .op = .i32_and, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .imm_i32 = 31 } });

    try std.testing.expect(proveEquivalenceInternalFallback(alloc, &cfg_b, &cfg_a) == .proved);

    // Non-equivalent mutation must be rejected.
    cfg_a.blocks.items[a0].instructions.items[2].src2 = .{ .imm_i32 = 15 };
    try std.testing.expect(proveEquivalenceInternalFallback(alloc, &cfg_b, &cfg_a) == .refuted);
}
