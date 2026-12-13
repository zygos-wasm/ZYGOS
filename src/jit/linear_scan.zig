const std = @import("std");
const jit = @import("../jit_impl.zig");
const ArrayList = jit.ArrayList;
const ControlFlowGraph = jit.ControlFlowGraph;
const X64Reg = jit.X64Reg;
const IrOperand = jit.IrOperand;

pub const LiveInterval = struct {
    vreg: u16,
    start: u32,
    end: u32,
    assigned_reg: ?u8 = null,
    spilled: bool = false,
};

pub const LinearScanAllocator = struct {
    allocator: std.mem.Allocator,
    available_regs: []const u8,
    reg_map: ArrayList(u8),
    has_spills: bool = false,

    pub const x64_allocatable = if (@import("builtin").os.tag == .windows) [_]u8{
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

    fn hasExtraVreg(op: jit.IrOpcode) bool {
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

    pub fn allocate(self: *LinearScanAllocator, cfg: *const ControlFlowGraph) ![]const u8 {
        return self.allocateForArch(@import("builtin").cpu.arch, cfg);
    }

    pub fn allocateForArch(self: *LinearScanAllocator, arch: std.Target.Cpu.Arch, cfg: *const ControlFlowGraph) ![]const u8 {
        self.has_spills = false;
        self.available_regs = jit.LinearScanAllocator.allocatableRegsForArch(arch, cfg);
        var max_vreg: u16 = 0;
        var has_vreg = false;
        for (cfg.blocks.items) |bb| {
            for (bb.instructions.items) |instr| {
                inline for (.{ instr.dst, instr.src1, instr.src2 }) |op| {
                    if (op == .vreg) {
                        max_vreg = @max(max_vreg, op.vreg);
                        has_vreg = true;
                    }
                }
                if (hasExtraVreg(instr.op) and instr.extra <= std.math.maxInt(u16)) {
                    max_vreg = @max(max_vreg, @as(u16, @intCast(instr.extra)));
                    has_vreg = true;
                }
                if (instr.arg_len > 0 and instr.arg_start < cfg.extra_args.items.len) {
                    const end_idx = @min(cfg.extra_args.items.len, instr.arg_start + instr.arg_len);
                    for (cfg.extra_args.items[instr.arg_start..end_idx]) |ev| {
                        max_vreg = @max(max_vreg, ev);
                        has_vreg = true;
                    }
                }
            }
        }
        const observed_vregs: u16 = if (has_vreg) max_vreg +| 1 else 0;
        const num_vregs: u16 = @max(cfg.next_vreg, observed_vregs);
        if (num_vregs == 0) return &[_]u8{};

        var intervals = ArrayList(LiveInterval).init(self.allocator);
        defer intervals.deinit();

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

        const use_layout = cfg.block_layout_order.items.len == n_blocks;
        var instr_idx: u32 = 0;
        for (0..n_blocks) |order_idx| {
            const raw_bi: usize = if (use_layout) cfg.block_layout_order.items[order_idx] else order_idx;
            const bi: usize = if (raw_bi < n_blocks) raw_bi else order_idx;
            const bb = cfg.blocks.items[bi];
            block_pos[bi] = order_idx;
            block_start[bi] = instr_idx;
            for (bb.instructions.items) |instr| {
                updateInterval(&intervals, instr.dst, instr_idx);
                updateInterval(&intervals, instr.src1, instr_idx);
                updateInterval(&intervals, instr.src2, instr_idx);
                if (hasExtraVreg(instr.op) and instr.extra <= std.math.maxInt(u16)) {
                    updateInterval(&intervals, .{ .vreg = @intCast(instr.extra) }, instr_idx);
                }
                if (instr.arg_len > 0 and instr.arg_start < cfg.extra_args.items.len) {
                    const end_idx = @min(cfg.extra_args.items.len, instr.arg_start + instr.arg_len);
                    for (cfg.extra_args.items[instr.arg_start..end_idx]) |ev| {
                        updateInterval(&intervals, .{ .vreg = ev }, instr_idx);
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

        var active_intervals = ArrayList(LiveInterval).init(self.allocator);
        defer active_intervals.deinit();
        for (intervals.items) |interval| {
            if (interval.start <= interval.end) {
                try active_intervals.append(interval);
            }
        }

        std.mem.sort(LiveInterval, active_intervals.items, {}, struct {
            fn lessThan(_: void, a: LiveInterval, b: LiveInterval) bool {
                return a.start < b.start;
            }
        }.lessThan);

        var active = ArrayList(LiveInterval).init(self.allocator);
        defer active.deinit();
        var free_regs = ArrayList(u8).init(self.allocator);
        defer free_regs.deinit();

        for (self.available_regs) |reg| {
            try free_regs.append(reg);
        }

        try self.reg_map.resize(num_vregs);
        @memset(self.reg_map.items, self.available_regs[0]);

        for (active_intervals.items) |*interval| {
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
            } else {
                if (active.items.len > 0) {
                    const last = active.items[active.items.len - 1];
                    if (last.end > interval.end and last.assigned_reg != null) {
                        interval.assigned_reg = last.assigned_reg;
                        self.reg_map.items[interval.vreg] = last.assigned_reg.?;
                        _ = active.pop();
                        self.has_spills = true;
                        self.reg_map.items[last.vreg] = self.available_regs[0];
                        try active.append(interval.*);
                        std.mem.sort(LiveInterval, active.items, {}, struct {
                            fn lessThan(_: void, a: LiveInterval, b: LiveInterval) bool {
                                return a.end < b.end;
                            }
                        }.lessThan);
                    } else {
                        interval.spilled = true;
                        self.has_spills = true;
                        self.reg_map.items[interval.vreg] = self.available_regs[0];
                    }
                } else {
                    interval.spilled = true;
                    self.has_spills = true;
                    self.reg_map.items[interval.vreg] = self.available_regs[0];
                }
            }
        }

        return self.reg_map.items;
    }
};

fn updateInterval(intervals: *ArrayList(LiveInterval), op: IrOperand, idx: u32) void {
    switch (op) {
        .vreg => |vr| {
            if (vr < intervals.items.len) {
                if (idx < intervals.items[vr].start) {
                    intervals.items[vr].start = idx;
                }
                if (idx > intervals.items[vr].end) {
                    intervals.items[vr].end = idx;
                }
            }
        },
        else => {},
    }
}
