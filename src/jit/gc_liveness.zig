//! gc_liveness.zig -- Per-site GC root locations for the optimized
//! JIT tiers (GC Phase 3.2).
//!
//! On the baseline tier a function's GC roots are its heap-typed
//! locals. That is correct there: locals are memory-resident in this
//! JIT (the selector always lowers load_local/store_local to the
//! local's home stack slot), so one root list per function covers
//! every site of the function, and it is what the baseline has
//! always registered. Optimized code differs in the way that
//! matters: after the SSA pipeline, the values that carry heap
//! references from one safepoint to the next are SSA temporaries
//! living in registers, and which of them are live changes from
//! site to site. A function-wide list cannot name them.
//!
//! This module computes, for every safepoint instruction of the
//! final CFG (post-SSA, post-allocation), the root locations that
//! are live at that site:
//!
//!   - allocation sites (struct.new / array.new): the heap-typed
//!     locals live at the site (their home stack slots) plus the
//!     heap-reference vregs live at the site (register locations,
//!     through the allocator's reg_map). The generated code
//!     captures the register file into the JitContext right before
//!     the allocation helper call, and the frame publication
//!     rebuilds the register view from that capture, so register
//!     locations are readable for the innermost frame.
//!   - call sites: the heap-typed locals live across the call
//!     (home stack slots only). A suspended caller's registers
//!     cannot be read back -- the published frame chain carries
//!     only (statepoint id, frame pointer) per frame -- so call
//!     sites deliberately carry no register locations.
//!
//! A vreg counts as a heap reference when that is known from its
//! definition (a heap-typed local load, a GC allocation, a call
//! returning a heap reference, a reference-typed field read, ...)
//! or from a use that only a reference can feed (a store into a
//! heap-typed local, a reference-typed call argument or struct
//! field, ...). Both directions propagate to a fixpoint. A value
//! never proven to be a heap reference is not rooted: rooting an
//! integer would pin whatever object happens to carry its value
//! as an object id.

const std = @import("std");
const jit = @import("../jit_impl.zig");
const types = @import("../types.zig");
const module_pkg = @import("../module.zig");
const gc_sp = @import("gc_statepoints.zig");

const ControlFlowGraph = jit.ControlFlowGraph;
const IrInstr = jit.IrInstr;
const ValType = types.ValType;
const FuncType = types.FuncType;
const Module = module_pkg.Module;
const FuncBody = module_pkg.FuncBody;
const GcRootLocation = gc_sp.GcRootLocation;

const BitSet = std.DynamicBitSetUnmanaged;

/// The per-site root lists of one safepoint instruction. Either
/// list is empty when nothing of its kind is live at the site.
pub const SiteRoots = struct {
    alloc: []const GcRootLocation = &.{},
    call: []const GcRootLocation = &.{},
};

/// Root lists for every safepoint instruction of one compiled
/// function, keyed by (block id, instruction index) -- the same
/// coordinates the instruction selector walks. Entries are null
/// away from safepoints and at safepoints whose live set is empty;
/// a null entry makes the encoder fall back to the function's
/// shared root list at registration time.
pub const SiteRootMap = struct {
    allocator: std.mem.Allocator,
    blocks: []const []const ?SiteRoots = &.{},

    pub fn deinit(self: *SiteRootMap) void {
        for (self.blocks) |block| {
            for (block) |entry| {
                if (entry) |roots| {
                    if (roots.alloc.len > 0) self.allocator.free(roots.alloc);
                    if (roots.call.len > 0) self.allocator.free(roots.call);
                }
            }
            if (block.len > 0) self.allocator.free(block);
        }
        if (self.blocks.len > 0) self.allocator.free(self.blocks);
        self.blocks = &.{};
    }

    pub fn get(self: *const SiteRootMap, block_id: u32, instr_idx: usize) ?SiteRoots {
        if (block_id >= self.blocks.len) return null;
        const block = self.blocks[block_id];
        if (instr_idx >= block.len) return null;
        return block[instr_idx];
    }
};

/// Same rule as the baseline root computation in call_bridge.zig:
/// only references into the GC segment heap are collection roots
/// (funcref and externref live outside it, i31ref is inline).
fn isHeapRefType(vt: ValType) bool {
    return switch (vt) {
        .anyref, .eqref, .structref, .arrayref => true,
        else => false,
    };
}

fn isAllocSite(op: jit.IrOpcode) bool {
    return switch (op) {
        .struct_new, .gc_struct_new, .array_new, .gc_array_new => true,
        else => false,
    };
}

fn isCallSite(op: jit.IrOpcode) bool {
    return switch (op) {
        .call, .call_indirect, .call_ref, .return_call, .return_call_indirect, .return_call_ref => true,
        else => false,
    };
}

/// Ops whose `extra` field carries one more vreg operand. Mirrors
/// the convention of the linear scan allocator, which computes
/// live intervals from the same operand reading.
fn hasExtraVreg(op: jit.IrOpcode) bool {
    return switch (op) {
        .atomic_wait32, .select, .memory_copy, .memory_fill, .f32_fma, .f64_fma, .array_set, .gc_array_set => true,
        else => false,
    };
}

fn operandVreg(op: jit.IrOperand) ?u16 {
    return switch (op) {
        .vreg => |v| v,
        else => null,
    };
}

fn extraArgVreg(cfg: *const ControlFlowGraph, instr: IrInstr, i: usize) ?u16 {
    if (i >= instr.arg_len) return null;
    const idx = @as(usize, instr.arg_start) + i;
    if (idx >= cfg.extra_args.items.len) return null;
    return cfg.extra_args.items[idx];
}

// ------------------------------------------------------------ module types --

fn sigOfTypeIdx(module: ?*const Module, type_idx: u64) ?FuncType {
    const mod = module orelse return null;
    if (type_idx >= mod.types.len) return null;
    return switch (mod.types[@intCast(type_idx)].def) {
        .func => |ft| ft,
        else => null,
    };
}

fn sigOfFuncIdx(module: ?*const Module, func_idx: u64) ?FuncType {
    const mod = module orelse return null;
    if (func_idx >= mod.functions.len) return null;
    return sigOfTypeIdx(module, mod.functions[@intCast(func_idx)]);
}

fn storageValType(st: types.StorageType) ?ValType {
    return switch (st) {
        .val => |vt| vt,
        .i8, .i16 => null,
    };
}

fn structFieldValType(module: ?*const Module, type_idx: u64, field_idx: u64) ?ValType {
    const mod = module orelse return null;
    if (type_idx >= mod.types.len) return null;
    return switch (mod.types[@intCast(type_idx)].def) {
        .struct_type => |st| blk: {
            if (field_idx >= st.fields.len) break :blk null;
            break :blk storageValType(st.fields[@intCast(field_idx)].storage);
        },
        else => null,
    };
}

fn arrayElemValType(module: ?*const Module, type_idx: u64) ?ValType {
    const mod = module orelse return null;
    if (type_idx >= mod.types.len) return null;
    return switch (mod.types[@intCast(type_idx)].def) {
        .array => |at| storageValType(at.element.storage),
        else => null,
    };
}

// --------------------------------------------------------- reference types --

const RefInfo = struct {
    vreg_ref: []bool,
    local_types: []ValType,
    local_ref: []bool,
};

fn markVreg(info: *RefInfo, v: ?u16, changed: *bool) void {
    const idx = v orelse return;
    if (idx >= info.vreg_ref.len) return;
    if (!info.vreg_ref[idx]) {
        info.vreg_ref[idx] = true;
        changed.* = true;
    }
}

fn markOperand(info: *RefInfo, op: jit.IrOperand, changed: *bool) void {
    markVreg(info, operandVreg(op), changed);
}

/// Marks the call-argument vregs whose parameter type is a heap
/// reference. Argument positions follow the selector's reading:
/// for call/call_indirect the arguments are (src1, src2,
/// extra_args...); for call_ref, src1 is the function reference
/// itself and the arguments are (src2, extra_args...).
fn markCallArgs(
    info: *RefInfo,
    cfg: *const ControlFlowGraph,
    instr: IrInstr,
    sig: ?FuncType,
    changed: *bool,
) void {
    const ft = sig orelse return;
    const is_ref_call = (instr.op == .call_ref or instr.op == .return_call_ref);
    for (ft.params, 0..) |param, i| {
        if (!isHeapRefType(param)) continue;
        if (is_ref_call) {
            if (i == 0) {
                markOperand(info, instr.src2, changed);
            } else {
                markVreg(info, extraArgVreg(cfg, instr, i - 1), changed);
            }
        } else {
            switch (i) {
                0 => markOperand(info, instr.src1, changed),
                1 => markOperand(info, instr.src2, changed),
                else => markVreg(info, extraArgVreg(cfg, instr, i - 2), changed),
            }
        }
    }
}

/// One pass of reference-type inference over one instruction: uses
/// that only a reference can feed mark their operand, and the
/// definition takes the type its operation produces. Both only
/// ever prove MORE vregs to be references, so iterating the pass
/// over the whole function reaches a fixpoint.
fn inferInstr(
    info: *RefInfo,
    cfg: *const ControlFlowGraph,
    instr: IrInstr,
    module: ?*const Module,
    changed: *bool,
) void {
    switch (instr.op) {
        .store_local => {
            const idx: usize = @intCast(@min(instr.extra, std.math.maxInt(usize)));
            if (idx < info.local_ref.len and info.local_ref[idx]) {
                markOperand(info, instr.src1, changed);
            }
            // A store_local with a destination vreg is a copy of
            // the stored value (the tee shape).
            if (operandVreg(instr.src1)) |src| {
                if (src < info.vreg_ref.len and info.vreg_ref[src]) {
                    markOperand(info, instr.dst, changed);
                }
            }
        },
        .struct_set, .gc_struct_set => {
            markOperand(info, instr.src1, changed); // the object
            const type_idx = instr.alignment & 0x3FFFFFFF;
            if (structFieldValType(module, type_idx, instr.extra)) |vt| {
                if (isHeapRefType(vt)) markOperand(info, instr.src2, changed);
            }
        },
        .array_set, .gc_array_set => {
            markOperand(info, instr.src1, changed); // the array
            if (arrayElemValType(module, instr.alignment)) |vt| {
                if (isHeapRefType(vt) and instr.extra <= std.math.maxInt(u16)) {
                    markVreg(info, @intCast(instr.extra), changed); // the value rides in extra
                }
            }
        },
        .struct_get, .gc_struct_get, .array_get, .gc_array_get, .array_len => {
            markOperand(info, instr.src1, changed); // the object
        },
        .ref_test, .ref_cast => {
            markOperand(info, instr.src1, changed);
        },
        .global_set => {
            if (module) |mod| {
                if (instr.extra < mod.globals.len and isHeapRefType(mod.globals[@intCast(instr.extra)].type.val_type)) {
                    markOperand(info, instr.src1, changed);
                }
            }
        },
        .call => markCallArgs(info, cfg, instr, sigOfFuncIdx(module, instr.extra), changed),
        .return_call => markCallArgs(info, cfg, instr, sigOfFuncIdx(module, instr.extra), changed),
        .call_indirect => markCallArgs(info, cfg, instr, sigOfTypeIdx(module, instr.extra), changed),
        .return_call_indirect => markCallArgs(info, cfg, instr, sigOfTypeIdx(module, instr.extra), changed),
        .call_ref => markCallArgs(info, cfg, instr, sigOfTypeIdx(module, instr.extra), changed),
        .return_call_ref => markCallArgs(info, cfg, instr, sigOfTypeIdx(module, instr.extra), changed),
        else => {},
    }

    // Definition typing.
    const dst = operandVreg(instr.dst) orelse return;
    const dst_ref: ?bool = switch (instr.op) {
        .load_local => blk: {
            const idx: usize = @intCast(@min(instr.extra, std.math.maxInt(usize)));
            break :blk if (idx < info.local_ref.len) info.local_ref[idx] else null;
        },
        .struct_new, .gc_struct_new, .array_new, .gc_array_new, .ref_cast => true,
        .struct_get, .gc_struct_get => blk: {
            const type_idx = instr.alignment & 0x3FFFFFFF;
            const vt = structFieldValType(module, type_idx, instr.extra) orelse break :blk null;
            break :blk isHeapRefType(vt);
        },
        .array_get, .gc_array_get => blk: {
            const vt = arrayElemValType(module, instr.extra) orelse break :blk null;
            break :blk isHeapRefType(vt);
        },
        .call => blk: {
            const ft = sigOfFuncIdx(module, instr.extra) orelse break :blk null;
            break :blk if (ft.results.len > 0) isHeapRefType(ft.results[0]) else null;
        },
        .call_indirect, .call_ref => blk: {
            const ft = sigOfTypeIdx(module, instr.extra) orelse break :blk null;
            break :blk if (ft.results.len > 0) isHeapRefType(ft.results[0]) else null;
        },
        .global_get => blk: {
            const mod = module orelse break :blk null;
            if (instr.extra >= mod.globals.len) break :blk null;
            break :blk isHeapRefType(mod.globals[@intCast(instr.extra)].type.val_type);
        },
        // A guest TLS base is a linear-memory address, never a GC heap
        // reference, so it is never a collector root.
        .tls_base => false,
        // A funcref is a store address, never a GC heap reference, so
        // the value ref.func produces is never a collector root.
        .ref_func => false,
        // A null raw is never a live heap object, whichever class
        // produced it.
        .ref_null => false,
        // The result is the operand itself after the null check,
        // so it is a collector root exactly when the operand is.
        .ref_as_non_null => blk: {
            if (operandVreg(instr.src1)) |s1| {
                if (s1 < info.vreg_ref.len and info.vreg_ref[s1]) break :blk true;
            }
            break :blk null;
        },
        .select => blk: {
            // The result carries whichever arm is chosen.
            if (operandVreg(instr.src1)) |s1| {
                if (s1 < info.vreg_ref.len and info.vreg_ref[s1]) break :blk true;
            }
            if (operandVreg(instr.src2)) |s2| {
                if (s2 < info.vreg_ref.len and info.vreg_ref[s2]) break :blk true;
            }
            break :blk null;
        },
        else => null,
    };
    if (dst_ref) |is_ref| {
        if (is_ref) markVreg(info, dst, changed);
    }
}

fn computeRefInfo(
    allocator: std.mem.Allocator,
    cfg: *const ControlFlowGraph,
    order: []const u32,
    func_type: FuncType,
    code: FuncBody,
    module: ?*const Module,
) !RefInfo {
    var num_vregs: usize = cfg.next_vreg;
    for (cfg.blocks.items) |bb| {
        for (bb.instructions.items) |instr| {
            for ([_]jit.IrOperand{ instr.dst, instr.src1, instr.src2 }) |op| {
                if (operandVreg(op)) |v| num_vregs = @max(num_vregs, @as(usize, v) + 1);
            }
            if (hasExtraVreg(instr.op) and instr.extra <= std.math.maxInt(u16)) {
                num_vregs = @max(num_vregs, @as(usize, @intCast(instr.extra)) + 1);
            }
            if (instr.arg_start < cfg.extra_args.items.len) {
                const end = @min(cfg.extra_args.items.len, @as(usize, instr.arg_start) + instr.arg_len);
                for (cfg.extra_args.items[instr.arg_start..end]) |ev| {
                    num_vregs = @max(num_vregs, @as(usize, ev) + 1);
                }
            }
        }
    }

    var num_locals: usize = func_type.params.len;
    for (code.locals) |group| num_locals += group.count;

    const local_types = try allocator.alloc(ValType, num_locals);
    errdefer allocator.free(local_types);
    const local_ref = try allocator.alloc(bool, num_locals);
    errdefer allocator.free(local_ref);
    {
        var i: usize = 0;
        for (func_type.params) |vt| {
            local_types[i] = vt;
            local_ref[i] = isHeapRefType(vt);
            i += 1;
        }
        for (code.locals) |group| {
            for (0..group.count) |_| {
                local_types[i] = group.type;
                local_ref[i] = isHeapRefType(group.type);
                i += 1;
            }
        }
    }

    const vreg_ref = try allocator.alloc(bool, num_vregs);
    errdefer allocator.free(vreg_ref);
    @memset(vreg_ref, false);

    var info = RefInfo{
        .vreg_ref = vreg_ref,
        .local_types = local_types,
        .local_ref = local_ref,
    };

    var changed = true;
    while (changed) {
        changed = false;
        for (order) |block_id| {
            const bb = cfg.blocks.items[block_id];
            for (bb.instructions.items) |instr| {
                inferInstr(&info, cfg, instr, module, &changed);
            }
        }
    }
    return info;
}

// ---------------------------------------------------------------- liveness --

/// Applies one instruction's uses and definition to a live set
/// walking BACKWARD: on entry `live` holds the set live after the
/// instruction; on return it holds the set live before it. Bit
/// layout: [0, num_vregs) are vregs, [num_vregs, num_vregs +
/// num_locals) are locals.
fn applyBackward(
    live: *BitSet,
    cfg: *const ControlFlowGraph,
    instr: IrInstr,
    num_vregs: usize,
    num_locals: usize,
) void {
    // Definition first (walking backward kills the defined value),
    // then the uses (they become live).
    if (operandVreg(instr.dst)) |v| live.unset(v);
    if (instr.op == .store_local and instr.extra < num_locals) {
        live.unset(num_vregs + @as(usize, @intCast(instr.extra)));
    }
    if (operandVreg(instr.src1)) |v| live.set(v);
    if (operandVreg(instr.src2)) |v| live.set(v);
    if (hasExtraVreg(instr.op) and instr.extra <= std.math.maxInt(u16)) {
        live.set(@intCast(instr.extra));
    }
    if (instr.arg_len > 0) {
        const end = @min(cfg.extra_args.items.len, @as(usize, instr.arg_start) + instr.arg_len);
        if (instr.arg_start < end) {
            for (cfg.extra_args.items[instr.arg_start..end]) |ev| live.set(ev);
        }
    }
    if (instr.op == .load_local and instr.extra < num_locals) {
        live.set(num_vregs + @as(usize, @intCast(instr.extra)));
    }
}

/// Same as applyBackward but only records the block-level summary:
/// a use counts only when the value was not defined earlier in
/// the block, a definition always counts.
fn applySummary(
    use: *BitSet,
    def: *BitSet,
    cfg: *const ControlFlowGraph,
    instr: IrInstr,
    num_vregs: usize,
    num_locals: usize,
) void {
    const noteUse = struct {
        fn f(u: *BitSet, d: *BitSet, bit: usize) void {
            if (!d.isSet(bit)) u.set(bit);
        }
    }.f;
    if (operandVreg(instr.src1)) |v| noteUse(use, def, v);
    if (operandVreg(instr.src2)) |v| noteUse(use, def, v);
    if (hasExtraVreg(instr.op) and instr.extra <= std.math.maxInt(u16)) {
        noteUse(use, def, @intCast(instr.extra));
    }
    if (instr.arg_len > 0) {
        const end = @min(cfg.extra_args.items.len, @as(usize, instr.arg_start) + instr.arg_len);
        if (instr.arg_start < end) {
            for (cfg.extra_args.items[instr.arg_start..end]) |ev| noteUse(use, def, ev);
        }
    }
    if (instr.op == .load_local and instr.extra < num_locals) {
        noteUse(use, def, num_vregs + @as(usize, @intCast(instr.extra)));
    }
    if (operandVreg(instr.dst)) |v| def.set(v);
    if (instr.op == .store_local and instr.extra < num_locals) {
        def.set(num_vregs + @as(usize, @intCast(instr.extra)));
    }
}

fn bitsetDifference(a: *BitSet, b: *const BitSet) void {
    var it = b.iterator(.{});
    while (it.next()) |bit| a.unset(bit);
}

fn buildRootList(
    allocator: std.mem.Allocator,
    live: *const BitSet,
    info: *const RefInfo,
    reg_map: []const u8,
    num_vregs: usize,
    num_locals: usize,
    include_registers: bool,
) ![]const GcRootLocation {
    var count: usize = 0;
    {
        var it = live.iterator(.{});
        while (it.next()) |bit| {
            if (bit >= num_vregs) {
                const local_idx = bit - num_vregs;
                if (local_idx < info.local_ref.len and info.local_ref[local_idx]) count += 1;
            } else if (include_registers) {
                if (bit < info.vreg_ref.len and info.vreg_ref[bit] and bit < reg_map.len) {
                    const reg = reg_map[bit];
                    if (reg != 4 and reg != 5) count += 1; // rsp/rbp are never assigned
                }
            }
        }
    }
    if (count == 0) return &.{};
    const list = try allocator.alloc(GcRootLocation, count);
    errdefer allocator.free(list);
    var out: usize = 0;
    var it = live.iterator(.{});
    while (it.next()) |bit| {
        if (bit >= num_vregs) {
            const local_idx = bit - num_vregs;
            if (local_idx < info.local_ref.len and info.local_ref[local_idx]) {
                list[out] = .{ .kind = .stack_slot, .index = @intCast((local_idx + 1) * 8) };
                out += 1;
            }
        } else if (include_registers) {
            if (bit < info.vreg_ref.len and info.vreg_ref[bit] and bit < reg_map.len) {
                const reg = reg_map[bit];
                if (reg >= 0x80) {
                    // A spill tag is not a register: the value lives
                    // in the frame slot the tag names, under the one
                    // formula every spill consumer shares. Listing
                    // the raw tag as a register would lose the root
                    // in silence (the RLE stack-map encoding drops
                    // register indices above 31, and the walker reads
                    // a 32-entry register file).
                    list[out] = .{ .kind = .stack_slot, .index = @intCast((num_locals + 2 + (reg & 0x7F)) * 8) };
                    out += 1;
                } else if (reg != 4 and reg != 5) {
                    list[out] = .{ .kind = .register, .index = reg };
                    out += 1;
                }
            }
        }
    }
    return list;
}

/// Computes the per-site root lists of one function from its final
/// CFG and register allocation. See the module comment for the
/// model. The caller owns the returned map.
pub fn computeSiteRoots(
    allocator: std.mem.Allocator,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    func_type: FuncType,
    code: FuncBody,
    module: ?*const Module,
) !SiteRootMap {
    const n_blocks = cfg.blocks.items.len;

    // Block order: the layout order when it covers every block,
    // else block index order -- the same reading the instruction
    // selector and the allocators use.
    const order = try allocator.alloc(u32, n_blocks);
    defer allocator.free(order);
    if (cfg.block_layout_order.items.len == n_blocks) {
        @memcpy(order, cfg.block_layout_order.items);
    } else {
        for (order, 0..) |*slot, i| slot.* = @intCast(i);
    }

    var info = try computeRefInfo(allocator, cfg, order, func_type, code, module);
    defer allocator.free(info.vreg_ref);
    defer allocator.free(info.local_types);
    defer allocator.free(info.local_ref);

    const num_vregs: usize = info.vreg_ref.len;
    const num_locals: usize = info.local_types.len;
    const total = num_vregs + num_locals;

    const blocks_out = try allocator.alloc([]const ?SiteRoots, n_blocks);
    errdefer allocator.free(blocks_out);
    for (blocks_out) |*b| b.* = &.{};
    var result = SiteRootMap{ .allocator = allocator, .blocks = blocks_out };
    errdefer result.deinit();

    if (total == 0 or n_blocks == 0) return result;

    // Block summaries and the backward fixpoint over live sets.
    const block_use = try allocator.alloc(BitSet, n_blocks);
    defer {
        for (block_use) |*s| s.deinit(allocator);
        allocator.free(block_use);
    }
    const block_def = try allocator.alloc(BitSet, n_blocks);
    defer {
        for (block_def) |*s| s.deinit(allocator);
        allocator.free(block_def);
    }
    const live_in = try allocator.alloc(BitSet, n_blocks);
    defer {
        for (live_in) |*s| s.deinit(allocator);
        allocator.free(live_in);
    }
    const live_out = try allocator.alloc(BitSet, n_blocks);
    defer {
        for (live_out) |*s| s.deinit(allocator);
        allocator.free(live_out);
    }
    for (0..n_blocks) |i| {
        block_use[i] = try BitSet.initEmpty(allocator, total);
        block_def[i] = try BitSet.initEmpty(allocator, total);
        live_in[i] = try BitSet.initEmpty(allocator, total);
        live_out[i] = try BitSet.initEmpty(allocator, total);
        const bb = cfg.blocks.items[i];
        for (bb.instructions.items) |instr| {
            applySummary(&block_use[i], &block_def[i], cfg, instr, num_vregs, num_locals);
        }
    }

    var changed = true;
    while (changed) {
        changed = false;
        var oi: usize = n_blocks;
        while (oi > 0) {
            oi -= 1;
            const block_id = order[oi];
            const bb = cfg.blocks.items[block_id];
            // live_out = union of the successors' live_in.
            var new_out = try BitSet.initEmpty(allocator, total);
            var succ_it = SuccessorIterator{ .bb = &bb };
            while (succ_it.next()) |succ| {
                if (succ < n_blocks) new_out.setUnion(live_in[succ]);
            }
            if (!new_out.eql(live_out[block_id])) {
                live_out[block_id].deinit(allocator);
                live_out[block_id] = new_out;
                changed = true;
            } else {
                new_out.deinit(allocator);
            }
            // live_in = use + (live_out - def).
            var new_in = try live_out[block_id].clone(allocator);
            bitsetDifference(&new_in, &block_def[block_id]);
            new_in.setUnion(block_use[block_id]);
            if (!new_in.eql(live_in[block_id])) {
                live_in[block_id].deinit(allocator);
                live_in[block_id] = new_in;
                changed = true;
            } else {
                new_in.deinit(allocator);
            }
        }
    }

    // Snapshot pass: walk each block backward from its live_out
    // and record the root lists of its safepoint instructions.
    for (0..n_blocks) |block_id| {
        const bb = cfg.blocks.items[block_id];
        if (bb.instructions.items.len == 0) continue;
        const entries = try allocator.alloc(?SiteRoots, bb.instructions.items.len);
        for (entries) |*e| e.* = null;
        blocks_out[block_id] = entries;

        var live = try live_out[block_id].clone(allocator);
        defer live.deinit(allocator);
        var i: usize = bb.instructions.items.len;
        while (i > 0) {
            i -= 1;
            const instr = bb.instructions.items[i];
            if (isAllocSite(instr.op) or isCallSite(instr.op)) {
                // The set live before this instruction: its uses
                // joined with (what was live after it, minus its
                // definition).
                var before = try live.clone(allocator);
                defer before.deinit(allocator);
                applyBackward(&before, cfg, instr, num_vregs, num_locals);
                if (isAllocSite(instr.op)) {
                    const roots = try buildRootList(allocator, &before, &info, reg_map, num_vregs, num_locals, true);
                    if (roots.len > 0) entries[i] = .{ .alloc = roots };
                } else {
                    // Call sites root the locals live on either
                    // side of the call; registers of a suspended
                    // caller are not readable, so none are listed.
                    var across = try live.clone(allocator);
                    defer across.deinit(allocator);
                    across.setUnion(before);
                    const roots = try buildRootList(allocator, &across, &info, reg_map, num_vregs, num_locals, false);
                    if (roots.len > 0) entries[i] = .{ .call = roots };
                }
                live.deinit(allocator);
                live = try before.clone(allocator);
            } else {
                applyBackward(&live, cfg, instr, num_vregs, num_locals);
            }
        }
    }

    return result;
}

const SuccessorIterator = struct {
    bb: *const jit.BasicBlock,
    idx: usize = 0,

    fn next(self: *SuccessorIterator) ?u32 {
        while (true) {
            const i = self.idx;
            self.idx += 1;
            if (i < 2) {
                if (self.bb.successors[i]) |succ| return succ;
            } else if (i - 2 < self.bb.extra_successors.items.len) {
                return self.bb.extra_successors.items[i - 2];
            } else {
                return null;
            }
        }
    }
};
