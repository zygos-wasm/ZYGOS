const std = @import("std");
const builtin = @import("builtin");
const types = @import("../types.zig");
const module_pkg = @import("../module.zig");
const decoder_pkg = @import("../decoder.zig");
const errors = @import("../errors.zig");
const vm = @import("../vm.zig");
const traps = @import("../vm/traps.zig");
const gdb_pkg = @import("../gdb.zig");

const ValType = types.ValType;
const Value = types.Value;
const FuncType = types.FuncType;
const Module = module_pkg.Module;
const FuncBody = module_pkg.FuncBody;
const Decoder = decoder_pkg.Decoder;
const WasmError = errors.WasmError;
const Interpreter = vm.Interpreter;
const Store = vm.Store;
const ssa = @import("ssa.zig");

// Facade imports
const jit = @import("../jit_impl.zig");
const ArrayList = jit.ArrayList;
const IrOperand = jit.IrOperand;
const IrOpcode = jit.IrOpcode;
const IrInstr = jit.IrInstr;
const BasicBlock = jit.BasicBlock;
const ControlFlowGraph = jit.ControlFlowGraph;
const X64Reg = jit.X64Reg;

// Linear Scan Register Allocator

/// Live interval of a virtual register with loop depth spill weighting.
const LiveInterval = struct {
    vreg: u16,
    start: u32,
    end: u32,
    use_count: u32 = 0,
    loop_depth: u8 = 0,
    assigned_reg: ?u8 = null,
    spilled: bool = false,

    pub fn spillWeight(self: LiveInterval) u64 {
        const depth_multiplier: u64 = @as(u64, 1) << @intCast(@min(self.loop_depth * 3, 30));
        return @as(u64, self.use_count + 1) * depth_multiplier;
    }
};

/// Linear Scan Register Allocator.
/// Maps virtual registers to physical x86_64 registers,
/// minimizing stack spills and preserving register allocation across loops.
pub const LinearScanAllocator = struct {
    allocator: std.mem.Allocator,
    /// Physical registers available for allocation (excluding RSP, RBP, R9, R10, R11)
    available_regs: []const u8,
    /// Final register mapping: vreg -> physical register (or RISC-V FP / spill slot tag)
    reg_map: ArrayList(u8),
    has_spills: bool = false,
    num_spill_slots: u32 = 0,

    pub const RISCV64_FP_BASE: u8 = 32;
    pub const RISCV64_SPILL_BASE: u8 = 0x80;
    pub const RISCV64_MAX_SPILLS: u32 = 127;

    pub const LA64_FP_BASE: u8 = 32;
    pub const LA64_SPILL_BASE: u8 = 0x80;
    pub const LA64_MAX_SPILLS: u32 = 127;

    /// Default allocatable registers for x86_64 leaf functions (R9, R10, R11 reserved as codegen scratch)
    pub const x64_allocatable = if (builtin.os.tag == .windows) [_]u8{
        @backingInt(X64Reg.rax), @backingInt(X64Reg.rcx), @backingInt(X64Reg.rdx),
        @backingInt(X64Reg.rbx), @backingInt(X64Reg.rsi), @backingInt(X64Reg.rdi),
        @backingInt(X64Reg.r8),  @backingInt(X64Reg.r12), @backingInt(X64Reg.r13),
        @backingInt(X64Reg.r14), @backingInt(X64Reg.r15),
    } else [_]u8{
        @backingInt(X64Reg.rax), @backingInt(X64Reg.r8),  @backingInt(X64Reg.rcx),
        @backingInt(X64Reg.rdx), @backingInt(X64Reg.rbx), @backingInt(X64Reg.rsi),
        @backingInt(X64Reg.rdi), @backingInt(X64Reg.r12), @backingInt(X64Reg.r13),
        @backingInt(X64Reg.r14), @backingInt(X64Reg.r15),
    };

    /// Callee-saved allocatable registers for functions containing calls.
    pub const x64_callee_saved = if (builtin.os.tag == .windows) [_]u8{
        @backingInt(X64Reg.rbx), @backingInt(X64Reg.rsi), @backingInt(X64Reg.rdi),
        @backingInt(X64Reg.r12), @backingInt(X64Reg.r13), @backingInt(X64Reg.r14),
        @backingInt(X64Reg.r15),
    } else [_]u8{
        @backingInt(X64Reg.rbx),
        @backingInt(X64Reg.r12),
        @backingInt(X64Reg.r13),
        @backingInt(X64Reg.r14),
        @backingInt(X64Reg.r15),
    };

    /// Allocatable registers for ARM64 leaf functions (X0-X7, X9-X12).
    /// Excludes X8 (scratch/XR), X13-X17 (encoder/call-bridge scratch), X18 (platform reg),
    /// X19-X28 (callee-saved), X29 (FP), X30 (LR), SP/XZR.
    pub const arm64_allocatable = [_]u8{
        0, 1,  2,  3,  4, 5, 6, 7,
        9, 10, 11, 12,
    };

    /// Callee-saved allocatable registers for ARM64 functions containing calls (X19-X28).
    pub const arm64_callee_saved = [_]u8{
        19, 20, 21, 22, 23, 24, 25, 26, 27, 28,
    };

    /// Allocatable registers for RISC-V 64 leaf functions (a0-a7, t3-t4).
    /// Excludes x0 (zero), x1 (ra), x2 (sp), x3 (gp), x4 (tp), x8 (s0/fp),
    /// and reserved encoder/selector scratch registers t0 (x5), t1 (x6), t2 (x7), t5 (x30), t6 (x31).
    pub const riscv64_allocatable = [_]u8{
        10, 11, 12, 13, 14, 15, 16, 17, 28, 29,
    };

    /// Callee-saved allocatable registers for RISC-V 64 functions containing calls (s1, s2-s11).
    pub const riscv64_callee_saved = [_]u8{
        9, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27,
    };

    /// Dedicated FP registers for RISC-V 64 leaf functions (fa0-fa7, ft0-ft7).
    /// Encoded as RISCV64_FP_BASE (32) + hw_freg. Reserves ft8-ft11 (f28-f31) as encoder scratch.
    pub const riscv64_fp_allocatable = [_]u8{
        42, 43, 44, 45, 46, 47, 48, 49,
        32, 33, 34, 35, 36, 37, 38, 39,
    };

    /// Callee-saved FP registers for RISC-V 64 functions containing calls (fs0-fs11).
    pub const riscv64_fp_callee_saved = [_]u8{
        40, 41, 50, 51, 52, 53, 54, 55, 56, 57, 58, 59,
    };

    /// Allocatable GPRs for LoongArch64 LP64D leaf functions: $a0-$a7 (r4..r11) and $t0-$t7 (r12..r19).
    /// Excludes $zero (r0), $ra (r1), $tp (r2), $sp (r3), $t8 (r20, the
    /// encoder's second scratch), r21 (the encoder's first scratch),
    /// and $fp (r22).
    pub const la64_allocatable = [_]u8{
        4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19,
    };

    /// Callee-saved GPRs for LoongArch64 LP64D functions containing calls: $s0-$s8 (r23..r31), excluding $fp (r22).
    pub const la64_callee_saved = [_]u8{
        23, 24, 25, 26, 27, 28, 29, 30, 31,
    };

    /// Allocatable FPRs for LoongArch64 LP64D leaf functions: $f0-$f23 encoded as LA64_FP_BASE (32) + hw_freg.
    pub const la64_fp_allocatable = [_]u8{
        32, 33, 34, 35, 36, 37, 38, 39, 40, 41, 42, 43,
        44, 45, 46, 47, 48, 49, 50, 51, 52, 53, 54, 55,
    };

    /// Callee-saved FPRs for LoongArch64 LP64D functions containing calls: $fs0-$fs5 ($f24-$f29).
    /// $f30/$f31 are the encoder's FP scratch registers and are never allocated.
    pub const la64_fp_callee_saved = [_]u8{
        56, 57, 58, 59, 60, 61,
    };

    pub fn cfgContainsCall(cfg: *const ControlFlowGraph) bool {
        if (cfg.try_blocks.items.len > 0) return true;
        for (cfg.blocks.items) |bb| {
            for (bb.instructions.items) |instr| {
                switch (instr.op) {
                    .call,
                    .call_indirect,
                    .call_ref,
                    .return_call,
                    .return_call_indirect,
                    .return_call_ref,
                    .memory_grow,
                    .memory_copy,
                    .memory_fill,
                    .table_get,
                    .table_set,
                    .global_get,
                    .global_set,
                    .tls_base,
                    .atomic_wait32,
                    .atomic_notify,
                    .simd_v128_load,
                    .simd_v128_const,
                    .simd_i8x16_add,
                    .simd_v128_and,
                    .simd_v128_or,
                    .simd_v128_xor,
                    .simd_v128_not,
                    .throw_exception,
                    .rethrow_exception,
                    .load_exception_param,
                    .store_exception_param,
                    .try_begin,
                    .try_end,
                    .clear_exception,
                    .check_exception_tag,
                    .check_exception_unwind,
                    .struct_new,
                    .struct_get,
                    .struct_set,
                    .array_new,
                    .array_get,
                    .array_set,
                    .array_len,
                    .ref_test,
                    .ref_cast,
                    .gc_struct_new,
                    .gc_array_new,
                    .gc_struct_get,
                    .gc_array_get,
                    .gc_struct_set,
                    .gc_array_set,
                    => return true,
                    else => {},
                }
            }
        }
        return false;
    }

    pub fn allocatableGprRegsForCfg(cfg: *const ControlFlowGraph, riscv64_mode: bool) []const u8 {
        if (riscv64_mode) return allocatableRegsForArch(.riscv64, cfg);
        return allocatableRegsForCfg(cfg);
    }

    pub fn allocatableFpRegsForCfgRiscV64(cfg: *const ControlFlowGraph) []const u8 {
        return allocatableFpRegsForArch(.riscv64, cfg);
    }

    pub fn allocatableFpRegsForArch(arch: std.Target.Cpu.Arch, cfg: *const ControlFlowGraph) []const u8 {
        const has_call = cfgContainsCall(cfg);
        return switch (arch) {
            .riscv64 => if (has_call) &riscv64_fp_callee_saved else &riscv64_fp_allocatable,
            .loongarch64 => if (has_call) &la64_fp_callee_saved else &la64_fp_allocatable,
            else => &.{},
        };
    }

    pub fn allocatableRegsForArch(arch: std.Target.Cpu.Arch, cfg: *const ControlFlowGraph) []const u8 {
        const has_call = cfgContainsCall(cfg);
        return switch (arch) {
            .x86_64 => if (has_call)
                &x64_callee_saved
            else if (comptime builtin.cpu.arch == .x86_64)
                (if (@import("../vm/cpu.zig").hasFeature(.apx)) &x64_apx_allocatable else &x64_allocatable)
            else
                &x64_allocatable,
            .aarch64 => if (has_call) &arm64_callee_saved else &arm64_allocatable,
            .riscv64 => if (has_call) &riscv64_callee_saved else &riscv64_allocatable,
            .loongarch64 => if (has_call) &la64_callee_saved else &la64_allocatable,
            else => &x64_allocatable,
        };
    }

    pub fn classifyRiscV64FpVregs(allocator: std.mem.Allocator, cfg: *const ControlFlowGraph, is_fp_vreg: []bool) !void {
        const num_vregs = is_fp_vreg.len;
        @memset(is_fp_vreg, false);
        if (num_vregs == 0) return;

        var banned_fp = try allocator.alloc(bool, num_vregs);
        defer allocator.free(banned_fp);
        @memset(banned_fp, false);

        for (cfg.blocks.items) |bb| {
            for (bb.instructions.items) |instr| {
                if (instr.dst == .vreg and instr.dst.vreg < num_vregs) {
                    const dv = instr.dst.vreg;
                    if (isPureFpDef(instr.op)) {
                        is_fp_vreg[dv] = true;
                    } else {
                        banned_fp[dv] = true;
                    }
                }
                if (instr.src1 == .vreg and instr.src1.vreg < num_vregs) {
                    if (!isFpReadAllowed(instr.op, false)) banned_fp[instr.src1.vreg] = true;
                }
                if (instr.src2 == .vreg and instr.src2.vreg < num_vregs) {
                    if (!isFpReadAllowed(instr.op, true)) banned_fp[instr.src2.vreg] = true;
                }
                if (hasExtraVreg(instr.op) and instr.extra < num_vregs) {
                    banned_fp[@intCast(instr.extra)] = true;
                }
                if (instr.arg_len > 0) {
                    const end_idx = @min(cfg.extra_args.items.len, @as(usize, instr.arg_start) + @as(usize, instr.arg_len));
                    for (cfg.extra_args.items[instr.arg_start..end_idx]) |ev| {
                        if (ev < num_vregs) banned_fp[ev] = true;
                    }
                }
            }
        }
        for (cfg.osr_snapshots.items) |snap| {
            for (snap.vstack) |slot| {
                if (slot.vreg < num_vregs and slot.val_type != .f32 and slot.val_type != .f64) {
                    banned_fp[slot.vreg] = true;
                }
            }
        }
        for (0..num_vregs) |vi| {
            if (banned_fp[vi]) is_fp_vreg[vi] = false;
        }
    }

    pub fn allocatableRegsForCfg(cfg: *const ControlFlowGraph) []const u8 {
        return allocatableRegsForArch(builtin.cpu.arch, cfg);
    }

    pub const x64_apx_allocatable = x64_allocatable ++ [_]u8{
        16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31,
    };

    pub fn hasExtraVreg(op: IrOpcode) bool {
        return switch (op) {
            .atomic_wait32, .select, .memory_copy, .memory_fill, .f32_fma, .f64_fma, .array_set, .gc_array_set => true,
            else => false,
        };
    }

    pub fn init(allocator: std.mem.Allocator) LinearScanAllocator {
        return .{
            .allocator = allocator,
            .available_regs = &x64_allocatable,
            .reg_map = ArrayList(u8).init(allocator),
            .has_spills = false,
        };
    }

    pub fn deinit(self: *LinearScanAllocator) void {
        self.reg_map.deinit();
    }

    /// Performs linear scan register allocation over the CFG for the host architecture.
    /// Returns vreg -> physical register mapping.
    pub fn allocate(self: *LinearScanAllocator, cfg: *const ControlFlowGraph) ![]const u8 {
        return self.allocateForArch(builtin.cpu.arch, cfg);
    }

    /// Performs linear scan register allocation over the CFG for an explicit target architecture.
    pub fn allocateForArch(self: *LinearScanAllocator, arch: std.Target.Cpu.Arch, cfg: *const ControlFlowGraph) ![]const u8 {
        return self.allocateGeneric(cfg, arch);
    }

    /// Dual-bank (GPR + dedicated f0..f31) RISC-V 64 linear-scan allocator with stack spill slots.
    pub fn allocateRiscV64(self: *LinearScanAllocator, cfg: *const ControlFlowGraph) ![]const u8 {
        return self.allocateGeneric(cfg, .riscv64);
    }

    fn isPureFpDef(op: IrOpcode) bool {
        return switch (op) {
            .const_f32,
            .const_f64,
            .f32_load,
            .f64_load,
            .f32_add,
            .f32_sub,
            .f32_mul,
            .f32_div,
            .f32_abs,
            .f32_neg,
            .f32_sqrt,
            .f64_add,
            .f64_sub,
            .f64_mul,
            .f64_div,
            .f64_abs,
            .f64_neg,
            .f64_sqrt,
            .f64_promote_f32,
            .f32_demote_f64,
            .f32_convert_i32_s,
            .f32_convert_i32_u,
            .f32_convert_i64_s,
            .f64_convert_i32_s,
            .f64_convert_i32_u,
            .f64_convert_i64_s,
            .f32_reinterpret_i32,
            .f64_reinterpret_i64,
            => true,
            else => false,
        };
    }

    fn isFpReadAllowed(op: IrOpcode, is_src2: bool) bool {
        return switch (op) {
            .f32_add,
            .f32_sub,
            .f32_mul,
            .f32_div,
            .f32_abs,
            .f32_neg,
            .f32_sqrt,
            .f64_add,
            .f64_sub,
            .f64_mul,
            .f64_div,
            .f64_abs,
            .f64_neg,
            .f64_sqrt,
            .f32_eq,
            .f32_ne,
            .f32_lt,
            .f32_gt,
            .f32_le,
            .f32_ge,
            .f64_eq,
            .f64_ne,
            .f64_lt,
            .f64_gt,
            .f64_le,
            .f64_ge,
            .f64_promote_f32,
            .f32_demote_f64,
            .i32_trunc_f32_s,
            .i32_trunc_f64_s,
            .i32_reinterpret_f32,
            .i64_reinterpret_f64,
            .ret,
            => true,
            .f32_store, .f64_store => is_src2,
            else => false,
        };
    }

    fn allocateGeneric(self: *LinearScanAllocator, cfg: *const ControlFlowGraph, arch: std.Target.Cpu.Arch) ![]const u8 {
        self.has_spills = false;
        self.num_spill_slots = 0;
        const dual_bank = (arch == .riscv64 or arch == .loongarch64);
        // Architectures whose selector and prologue give a spill tag
        // a real frame slot: the dual-bank pair (FP bank in a second
        // pass) and x86_64 (single pass, slots in the frame). arm64
        // keeps refusing spills in this version.
        const spill_slots_ok = dual_bank or arch == .x86_64;
        self.available_regs = allocatableRegsForArch(arch, cfg);
        var max_vreg: u16 = 0;
        var has_vreg = false;
        for (cfg.blocks.items) |bb| {
            for (bb.instructions.items) |instr| {
                const ops = [_]IrOperand{ instr.dst, instr.src1, instr.src2 };
                for (ops) |op| {
                    if (op == .vreg) {
                        if (op.vreg >= max_vreg) max_vreg = op.vreg;
                        has_vreg = true;
                    }
                }
                if (hasExtraVreg(instr.op) and instr.extra <= std.math.maxInt(u16)) {
                    const v: u16 = @intCast(instr.extra);
                    if (v >= max_vreg) max_vreg = v;
                    has_vreg = true;
                }
                if (instr.arg_len > 0) {
                    const end_idx = @min(cfg.extra_args.items.len, instr.arg_start + instr.arg_len);
                    if (instr.arg_start < end_idx) {
                        for (cfg.extra_args.items[instr.arg_start..end_idx]) |ev| {
                            if (ev >= max_vreg) max_vreg = ev;
                            has_vreg = true;
                        }
                    }
                }
            }
        }
        const observed_vregs: u16 = if (has_vreg) max_vreg +| 1 else 0;
        const num_vregs: u16 = @max(cfg.next_vreg, observed_vregs);
        if (num_vregs == 0) return &[_]u8{};

        const is_fp_vreg = try self.allocator.alloc(bool, num_vregs);
        defer self.allocator.free(is_fp_vreg);
        @memset(is_fp_vreg, false);

        if (dual_bank) {
            try classifyRiscV64FpVregs(self.allocator, cfg, is_fp_vreg);
        }

        // 1. Compute Live Intervals and loop depth weighting for all virtual registers
        var intervals = ArrayList(LiveInterval).init(self.allocator);
        defer intervals.deinit();

        // Initialize with empty intervals
        for (0..num_vregs) |i| {
            try intervals.append(.{
                .vreg = @intCast(i),
                .start = std.math.maxInt(u32),
                .end = 0,
            });
        }

        const n_blocks = cfg.blocks.items.len;
        var block_start = try self.allocator.alloc(u32, n_blocks);
        defer self.allocator.free(block_start);
        var block_end = try self.allocator.alloc(u32, n_blocks);
        defer self.allocator.free(block_end);
        var block_pos = try self.allocator.alloc(usize, n_blocks);
        defer self.allocator.free(block_pos);

        // Scan all instructions in physical layout order to compute lifetime ranges and loop nesting
        const use_layout = cfg.block_layout_order.items.len == n_blocks;
        var instr_idx: u32 = 0;
        for (0..n_blocks) |order_idx| {
            const raw_bi: usize = if (use_layout) cfg.block_layout_order.items[order_idx] else order_idx;
            const bi: usize = if (raw_bi < n_blocks) raw_bi else order_idx;
            const bb = cfg.blocks.items[bi];
            block_pos[bi] = order_idx;
            block_start[bi] = instr_idx;
            const current_loop_depth: u8 = if (bb.is_loop_header) 1 else 0;
            for (bb.instructions.items) |instr| {
                // Update live intervals and loop weights for each operand
                updateInterval(&intervals, instr.dst, instr_idx, current_loop_depth);
                updateInterval(&intervals, instr.src1, instr_idx, current_loop_depth);
                updateInterval(&intervals, instr.src2, instr_idx, current_loop_depth);
                if (hasExtraVreg(instr.op) and instr.extra <= std.math.maxInt(u16)) {
                    updateInterval(&intervals, .{ .vreg = @intCast(instr.extra) }, instr_idx, current_loop_depth);
                }
                if (instr.arg_len > 0) {
                    const end_idx = @min(cfg.extra_args.items.len, instr.arg_start + instr.arg_len);
                    if (instr.arg_start < end_idx) {
                        for (cfg.extra_args.items[instr.arg_start..end_idx]) |ev| {
                            updateInterval(&intervals, .{ .vreg = ev }, instr_idx, current_loop_depth);
                        }
                    }
                }
                instr_idx += 1;
            }
            block_end[bi] = if (bb.instructions.items.len > 0)
                instr_idx - 1
            else if (instr_idx > 0)
                instr_idx - 1
            else
                0;
        }

        // Extend live intervals of OSR operand stack vregs up to their deopt point instruction.
        for (cfg.osr_snapshots.items) |snap| {
            if (snap.block_id < n_blocks) {
                const target_idx = block_start[snap.block_id] + snap.instr_idx_in_block;
                const snap_depth: u8 = if (cfg.blocks.items[snap.block_id].is_loop_header) 1 else 0;
                for (snap.vstack) |slot| {
                    updateInterval(&intervals, .{ .vreg = slot.vreg }, target_idx, snap_depth);
                }
            }
        }

        for (cfg.blocks.items, 0..) |bb, bi| {
            for (bb.successors) |succ_opt| {
                const succ = succ_opt orelse continue;
                if (succ < n_blocks and block_pos[succ] <= block_pos[bi] and !(succ == bi and bb.instructions.items.len == 0)) {
                    const h_start = block_start[succ];
                    const l_end = block_end[bi];
                    if (l_end >= h_start) {
                        for (intervals.items) |*iv| {
                            if (iv.start <= iv.end and iv.start <= h_start and iv.end >= h_start) {
                                if (l_end > iv.end) iv.end = l_end;
                            }
                        }
                    }
                }
            }
            for (bb.extra_successors.items) |succ| {
                if (succ < n_blocks and block_pos[succ] <= block_pos[bi] and !(succ == bi and bb.instructions.items.len == 0)) {
                    const h_start = block_start[succ];
                    const l_end = block_end[bi];
                    if (l_end >= h_start) {
                        for (intervals.items) |*iv| {
                            if (iv.start <= iv.end and iv.start <= h_start and iv.end >= h_start) {
                                if (l_end > iv.end) iv.end = l_end;
                            }
                        }
                    }
                }
            }
        }

        // Filter active intervals that appear in the instruction stream
        var active_intervals = ArrayList(LiveInterval).init(self.allocator);
        defer active_intervals.deinit();

        for (intervals.items) |interval| {
            if (interval.start <= interval.end) {
                try active_intervals.append(interval);
            }
        }

        // 2. Sort intervals by start point
        std.mem.sort(LiveInterval, active_intervals.items, {}, struct {
            fn lessThan(_: void, a: LiveInterval, b: LiveInterval) bool {
                return a.start < b.start;
            }
        }.lessThan);

        // 3. Linear Scan Register Allocation loop
        const fp_pool: []const u8 = allocatableFpRegsForArch(arch, cfg);
        try self.reg_map.resize(num_vregs);
        @memset(self.reg_map.items, self.available_regs[0]);

        var pass: u8 = 0;
        const num_passes: u8 = if (dual_bank) 2 else 1;
        while (pass < num_passes) : (pass += 1) {
            const want_fp = (pass == 1);
            const pool = if (want_fp) fp_pool else self.available_regs;

            var active = ArrayList(LiveInterval).init(self.allocator);
            defer active.deinit();

            var free_regs = ArrayList(u8).init(self.allocator);
            defer free_regs.deinit();
            for (pool) |reg| {
                try free_regs.append(reg);
            }

            for (active_intervals.items) |*interval| {
                if (is_fp_vreg[interval.vreg] != want_fp) continue;

                var i: usize = 0;
                while (i < active.items.len) {
                    if (active.items[i].end < interval.start) {
                        if (active.items[i].assigned_reg) |reg| {
                            try free_regs.append(reg);
                        }
                        _ = active.orderedRemove(i);
                    } else {
                        i += 1;
                    }
                }

                if (free_regs.items.len > 0) {
                    const reg = free_regs.pop().?;
                    interval.assigned_reg = reg;
                    self.reg_map.items[interval.vreg] = reg;
                    try active.append(interval.*);
                    std.mem.sort(LiveInterval, active.items, {}, struct {
                        fn lessThan(_: void, a: LiveInterval, b: LiveInterval) bool {
                            return a.end < b.end;
                        }
                    }.lessThan);
                } else if (active.items.len > 0) {
                    var min_weight_idx: usize = 0;
                    var min_weight = active.items[0].spillWeight();
                    for (active.items[1..], 1..) |act_item, act_idx| {
                        const w = act_item.spillWeight();
                        if (w < min_weight) {
                            min_weight = w;
                            min_weight_idx = act_idx;
                        }
                    }
                    const cold_item = &active.items[min_weight_idx];
                    if (cold_item.spillWeight() < interval.spillWeight()) {
                        interval.assigned_reg = cold_item.assigned_reg;
                        self.reg_map.items[interval.vreg] = cold_item.assigned_reg.?;
                        cold_item.spilled = true;
                        if (spill_slots_ok and self.num_spill_slots < RISCV64_MAX_SPILLS) {
                            self.reg_map.items[cold_item.vreg] = RISCV64_SPILL_BASE | @as(u8, @intCast(self.num_spill_slots));
                            self.num_spill_slots += 1;
                        } else {
                            self.has_spills = true;
                            self.reg_map.items[cold_item.vreg] = pool[0];
                        }
                        _ = active.orderedRemove(min_weight_idx);
                        try active.append(interval.*);
                        std.mem.sort(LiveInterval, active.items, {}, struct {
                            fn lessThan(_: void, a: LiveInterval, b: LiveInterval) bool {
                                return a.end < b.end;
                            }
                        }.lessThan);
                    } else {
                        interval.spilled = true;
                        if (spill_slots_ok and self.num_spill_slots < RISCV64_MAX_SPILLS) {
                            self.reg_map.items[interval.vreg] = RISCV64_SPILL_BASE | @as(u8, @intCast(self.num_spill_slots));
                            self.num_spill_slots += 1;
                        } else {
                            self.has_spills = true;
                        }
                    }
                } else {
                    interval.spilled = true;
                    if (spill_slots_ok and self.num_spill_slots < RISCV64_MAX_SPILLS) {
                        self.reg_map.items[interval.vreg] = RISCV64_SPILL_BASE | @as(u8, @intCast(self.num_spill_slots));
                        self.num_spill_slots += 1;
                    } else {
                        self.has_spills = true;
                    }
                }
            }
        }

        return self.reg_map.items;
    }

    fn updateInterval(intervals: *ArrayList(LiveInterval), operand: IrOperand, idx: u32, loop_depth: u8) void {
        switch (operand) {
            .vreg => |v| {
                if (v < intervals.items.len) {
                    if (idx < intervals.items[v].start) intervals.items[v].start = idx;
                    if (idx > intervals.items[v].end) intervals.items[v].end = idx;
                    intervals.items[v].use_count += 1;
                    if (loop_depth > intervals.items[v].loop_depth) {
                        intervals.items[v].loop_depth = loop_depth;
                    }
                }
            },
            else => {},
        }
    }
};
