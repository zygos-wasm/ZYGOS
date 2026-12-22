//! Safety analysis and OSR frame reconstruction for JIT deoptimization traps.

const std = @import("std");
const types = @import("../types.zig");
const module_pkg = @import("../module.zig");
const ir = @import("ir.zig");

/// Maximum number of locals/parameters copied into `JitContext.deopt_locals`.
pub const MAX_CAPTURED_PARAMS: usize = 64;

pub const OsrStackEntry = struct {
    reg: u8,
    val_type: types.ValType,
};

pub const OsrControlFrame = ir.OsrControlFrame;

pub const StackMap = struct {
    vreg_to_reg: std.AutoHashMap(u32, u8),
    stack_offsets: std.AutoHashMap(u32, i32),
    osr_stack: ir.ArrayList(OsrStackEntry),
    osr_control: ir.ArrayList(OsrControlFrame),
    has_osr_frame: bool = false,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) StackMap {
        return .{
            .vreg_to_reg = std.AutoHashMap(u32, u8).init(allocator),
            .stack_offsets = std.AutoHashMap(u32, i32).init(allocator),
            .osr_stack = ir.ArrayList(OsrStackEntry).init(allocator),
            .osr_control = ir.ArrayList(OsrControlFrame).init(allocator),
            .has_osr_frame = false,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *StackMap) void {
        self.vreg_to_reg.deinit();
        self.stack_offsets.deinit();
        self.osr_stack.deinit();
        self.osr_control.deinit();
    }

    pub fn clone(self: *const StackMap, allocator: std.mem.Allocator) !StackMap {
        var cloned = StackMap.init(allocator);
        errdefer cloned.deinit();

        var it1 = self.vreg_to_reg.iterator();
        while (it1.next()) |entry| {
            try cloned.vreg_to_reg.put(entry.key_ptr.*, entry.value_ptr.*);
        }

        var it2 = self.stack_offsets.iterator();
        while (it2.next()) |entry| {
            try cloned.stack_offsets.put(entry.key_ptr.*, entry.value_ptr.*);
        }

        cloned.has_osr_frame = self.has_osr_frame;
        for (self.osr_stack.items) |slot| {
            try cloned.osr_stack.append(slot);
        }
        for (self.osr_control.items) |cf| {
            try cloned.osr_control.append(cf);
        }

        return cloned;
    }
};

pub const DeoptKey = struct {
    func_idx: u32,
    pc: usize,
};

pub const DeoptMetadata = struct {
    pc: usize,
    stack_map: StackMap,

    pub fn deinit(self: *DeoptMetadata) void {
        self.stack_map.deinit();
    }
};

pub fn freeDeoptMetadata(metadata: *ir.ArrayList(DeoptMetadata)) void {
    for (metadata.items) |*meta| {
        meta.deinit();
    }
    metadata.deinit();
}

/// Returns true if the machine instruction stream contains at least one deopt trap.
pub fn hasDeoptSite(mach_instrs: anytype) bool {
    for (mach_instrs) |mi| {
        if (mi.kind == .deopt_trap) return true;
    }
    return false;
}

/// Returns true if re-running the function from entry after a trap is indistinguishable from
/// resuming it: every executed instruction is free of observable effects and no parameter slot
/// is overwritten.
pub fn restartIsSound(cfg: *const ir.ControlFlowGraph, num_params: usize) bool {
    if (num_params > MAX_CAPTURED_PARAMS) return false;
    for (cfg.blocks.items) |bb| {
        for (bb.instructions.items) |ins| {
            if (ins.op == .store_local) {
                if (ins.dst != .local or ins.dst.local < num_params) return false;
                continue;
            }
            if (!isEffectFree(ins.op)) return false;
        }
    }
    return true;
}

pub fn hasV128Locals(func_type: types.FuncType, code: module_pkg.FuncBody) bool {
    for (func_type.params) |pt| {
        if (pt == .v128) return true;
    }
    for (code.locals) |loc| {
        if (loc.type == .v128) return true;
    }
    return false;
}

/// Returns true if every `.deopt_trap` in `mach_instrs` can be resumed mid-function at its
/// exact Wasm PC using `cfg`'s captured OSR snapshots.
pub fn osrResumeIsSound(
    cfg: *const ir.ControlFlowGraph,
    mach_instrs: anytype,
    has_reg_capture: bool,
    func_type: types.FuncType,
    code: module_pkg.FuncBody,
) bool {
    if (hasV128Locals(func_type, code)) return false;
    for (mach_instrs) |mi| {
        if (mi.kind != .deopt_trap) continue;
        const snap = cfg.findOsrSnapshot(@intCast(mi.jump_target)) orelse return false;
        if (!has_reg_capture and snap.vstack.len > 0) return false;
        for (snap.vstack) |slot| {
            if (slot.val_type == .v128) return false;
        }
    }
    return true;
}

/// Populates OSR operand-stack and control-frame descriptors on compiled `DeoptMetadata`.
pub fn attachOsrFrames(
    cfg: *const ir.ControlFlowGraph,
    deopt_metas: []DeoptMetadata,
    reg_map: []const u8,
) !void {
    for (deopt_metas) |*meta| {
        const snap = cfg.findOsrSnapshot(@intCast(meta.pc)) orelse continue;
        meta.stack_map.osr_stack.clearRetainingCapacity();
        meta.stack_map.osr_control.clearRetainingCapacity();

        for (snap.vstack) |slot| {
            const phys_reg: u8 = if (slot.vreg < reg_map.len)
                reg_map[slot.vreg]
            else if (meta.stack_map.vreg_to_reg.get(slot.vreg)) |mapped|
                mapped
            else
                return error.DeoptRestartUnsafe;
            try meta.stack_map.osr_stack.append(.{
                .reg = phys_reg,
                .val_type = slot.val_type,
            });
        }
        for (snap.control_frames) |cf| {
            try meta.stack_map.osr_control.append(cf);
        }
        meta.stack_map.has_osr_frame = true;
    }
}

fn isEffectFree(op: ir.IrOpcode) bool {
    switch (op) {
        .mov, .load_local, .global_get, .tls_base, .select, .branch_if, .jump, .ret, .nop, .drop, .unreachable_trap, .br_table => return true,
        else => {},
    }
    const name = @tagName(op);
    if (std.mem.indexOf(u8, name, "store") != null) return false;
    if (std.mem.indexOf(u8, name, "atomic") != null) return false;
    const pure_prefixes = [_][]const u8{ "const_", "i32_", "i64_", "f32_", "f64_" };
    for (pure_prefixes) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }
    return false;
}
