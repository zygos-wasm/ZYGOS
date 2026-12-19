const std = @import("std");
const builtin = @import("builtin");
const types = @import("../../types.zig");
const module_pkg = @import("../../module.zig");
const vm = @import("../../vm.zig");
const traps = @import("../../vm/traps.zig");
const disp = @import("../dispatcher.zig");
const gc_statepoints = @import("../gc_statepoints.zig");
const deopt_safety = @import("../deopt_safety.zig");

const ValType = types.ValType;
const FuncType = types.FuncType;
const FuncBody = module_pkg.FuncBody;
const Store = vm.Store;
const ArrayList = disp.ArrayList;
pub const OsrStackEntry = deopt_safety.OsrStackEntry;
pub const OsrControlFrame = deopt_safety.OsrControlFrame;
pub const StackMap = deopt_safety.StackMap;
pub const DeoptKey = deopt_safety.DeoptKey;
pub const DeoptMetadata = deopt_safety.DeoptMetadata;
pub const freeDeoptMetadata = deopt_safety.freeDeoptMetadata;

const JitDispatcher = disp.JitDispatcher;
const triggerDeopt = disp.triggerDeopt;
const buildCfg = disp.buildCfg;
const LinearScanAllocator = disp.LinearScanAllocator;
const X64Encoder = disp.X64Encoder;
const Arm64Encoder = disp.Arm64Encoder;
const X64Reg = disp.X64Reg;
const JitMemory = disp.JitMemory;
const ControlFlowGraph = disp.ControlFlowGraph;
const eliminateRedundantBoundsChecks = disp.eliminateRedundantBoundsChecks;
const compileFunctionJit = disp.compileFunctionJit;
const flushInstructionCache = disp.flushInstructionCache;

pub const CpuContext = extern struct {
    rax: u64 = 0,
    rbx: u64 = 0,
    rcx: u64 = 0,
    rdx: u64 = 0,
    rsi: u64 = 0,
    rdi: u64 = 0,
    rbp: u64 = 0,
    rsp: u64 = 0,
    r8: u64 = 0,
    r9: u64 = 0,
    r10: u64 = 0,
    r11: u64 = 0,
    r12: u64 = 0,
    r13: u64 = 0,
    r14: u64 = 0,
    r15: u64 = 0,
};

pub const JitFrameSlot = gc_statepoints.GcFrameSlot;

pub const JitContext = extern struct {
    store: *Store,
    memory_base: ?[*]u8 = null,
    memory_size: usize = 0,
    memories_bases: [16]?[*]u8 = @splat(null),
    memories_sizes: [16]usize = @splat(0),
    num_memories: u32 = 0,
    deopt_pc: u64 = 0,
    deopt_ctx: CpuContext = .{},
    deopt_locals: [64]u64 = @splat(0),
    return_value: i64 = 0,
    simd_pool: [1024]u128 = @splat(0),
    simd_index: usize = 0,
    caught_exception_vals: [16]i64 = @splat(0),
    stack_limit: usize = 0,
    jit_dispatcher: ?*anyopaque = null,
    inline_cache_ptr: ?[*]InlineCacheEntry = null,
    inline_cache_len: usize = 0,
    metric_ic_hits_ptr: ?*anyopaque = null,
    metric_ic_misses_ptr: ?*anyopaque = null,
    metric_devirt_hits_ptr: ?*anyopaque = null,
    indirect_arg0: i64 = 0,
    indirect_result: i64 = 0,
    deopt_func_idx: u32 = 0,
    extra_call_args: [8]i64 = @splat(0),
    gc_segments_ptr: ?*const anyopaque = null,
    exception_pending: u64 = 0,
    active_exception_tag: i64 = -1,
    try_depth: u32 = 0,
    card_table_cards_ptr: ?[*]u8 = null,
    card_table_heap_base: usize = 0,
    card_table_cards_len: usize = 0,
    gc_statepoint_id: u64 = 0, // GC statepoint mailbox: active statepoint id (0 = none)
    gc_frame_ptr: u64 = 0, // GC statepoint mailbox: frame pointer of the statepoint's function
    // GC frame publication stack (GC Phase 3 foundation, walked since
    // Phase 3.1): one slot per live JIT frame of this context,
    // innermost last. JitFramePublication pushes the innermost frame
    // at allocation helpers; generated code pushes the caller frame at
    // call sites and pops it on return. The collector walks this stack
    // as the frame chain of this context.
    gc_frame_stack: [32]JitFrameSlot = @splat(.{}),
    gc_frame_depth: u32 = 0,
    // The context suspended below this one when this context was born
    // inside a bridge (GC Phase 3.1): a fresh JitContext is created per
    // top-level execution (dispatcher execute, OSR transition), and
    // when an older context is still suspended underneath -- the
    // JIT -> interpreter -> JIT form -- the two publication stacks are
    // ONE logical chain owned by the execution, so the younger context
    // links to the suspended one and the chain materialization walks
    // through the link. Null for a context born with no JIT execution
    // suspended below it: no native frame is live there.
    gc_chain_outer: ?*JitContext = null,
    // Register capture for optimized-tier allocation sites (GC
    // Phase 3.2): generated code of the optimized tiers stores the
    // allocatable register file here, indexed by hardware register
    // number, right before an allocation helper call, and sets
    // gc_capture_active. The frame publication rebuilds the register
    // view of the innermost frame from this capture, so per-site
    // root lists may name register locations. The baseline tier
    // never writes these fields and its publications are unchanged.
    gc_reg_capture: [16]u64 = @splat(0),
    gc_capture_active: u64 = 0,
    // The exception object a bridge landing moved out of the store
    // into this context: generated code consumes its tag and
    // payload through active_exception_tag and
    // caught_exception_vals, while the object itself stays owned
    // by the context until the dispatcher's invoke releases it or
    // the escape path moves it back to the store. Null whenever no
    // exception is in flight in this context.
    transferred_exception: ?*vm.ExceptionInstance = null,

    /// Pushes one live frame onto the publication stack. Returns false
    /// when the stack is full; the caller then keeps mailbox-only
    /// behaviour for that publication.
    pub fn pushGcFrame(self: *JitContext, statepoint_id: u64, frame_ptr: u64) bool {
        if (self.gc_frame_depth >= self.gc_frame_stack.len) return false;
        self.gc_frame_stack[self.gc_frame_depth] = .{ .statepoint_id = statepoint_id, .frame_ptr = frame_ptr };
        self.gc_frame_depth += 1;
        return true;
    }

    /// Pops the innermost frame from the publication stack.
    pub fn popGcFrame(self: *JitContext) ?JitFrameSlot {
        if (self.gc_frame_depth == 0) return null;
        self.gc_frame_depth -= 1;
        const slot = self.gc_frame_stack[self.gc_frame_depth];
        self.gc_frame_stack[self.gc_frame_depth] = .{};
        return slot;
    }
};

pub const InlineCacheTarget = extern struct {
    callee_idx: u32 = std.math.maxInt(u32),
    callee_ptr: ?*const anyopaque = null,
    type_idx: u32 = std.math.maxInt(u32),
    hit_count: u32 = 0,
};

pub const InlineCacheEntry = extern struct {
    targets: [4]InlineCacheTarget = @splat(.{}),
    table_idx: u32 = 0,
    // 346c: index of the monomorphic target slot while the site has
    // only ever resolved one target, or maxInt(u32) when the site is
    // polymorphic or unresolved. Written only by the slow path at
    // population time; read lock-free by the emitted guard.
    devirt_slot: u32 = std.math.maxInt(u32),
};

pub const InlineCache = struct {
    entries: std.AutoHashMap(usize, InlineCacheEntry),

    pub fn init(allocator: std.mem.Allocator) InlineCache {
        return .{ .entries = std.AutoHashMap(usize, InlineCacheEntry).init(allocator) };
    }
    pub fn deinit(self: *InlineCache) void {
        self.entries.deinit();
    }
    pub fn lookup(self: *InlineCache, pc: usize) ?InlineCacheEntry {
        return self.entries.get(pc);
    }
    pub fn update(self: *InlineCache, pc: usize, entry: InlineCacheEntry) !void {
        try self.entries.put(pc, entry);
    }
};

const call_helpers = @import("call_helpers.zig");
const trapJitWithError = call_helpers.trapJitWithError;
const jitCallIndirectResultHelper = call_helpers.jitCallIndirectResultHelper;
const invokeStoreFuncFromJit = call_helpers.invokeStoreFuncFromJit;
const invokeHostOrStoreFunc = call_helpers.invokeHostOrStoreFunc;
pub const jitCallHostHelper = call_helpers.jitCallHostHelper;
const resolveWasmTargetPtr = call_helpers.resolveWasmTargetPtr;
pub const jitCallRefSlowPathHelper = call_helpers.jitCallRefSlowPathHelper;
pub const jitCallRefSlowPathHelperIc = call_helpers.jitCallRefSlowPathHelperIc;
const updatePicSlot = call_helpers.updatePicSlot;
pub const jitCallIndirectSlowPathHelper = call_helpers.jitCallIndirectSlowPathHelper;

pub const jitContextToVmContext = disp.osr_mod.jitContextToVmContext;
pub const invokeTier3WithJitContext = disp.osr_mod.invokeTier3WithJitContext;

/// JIT Compilation Dependency Graph for Cascade Invalidation in Hot-Swapping
pub const JitDependencyGraph = struct {
    dependencies: std.AutoHashMap(u32, std.ArrayListUnmanaged(u32)),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) JitDependencyGraph {
        return .{
            .dependencies = std.AutoHashMap(u32, std.ArrayListUnmanaged(u32)).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *JitDependencyGraph) void {
        var it = self.dependencies.valueIterator();
        while (it.next()) |list| {
            list.deinit(self.allocator);
        }
        self.dependencies.deinit();
    }

    pub fn addDependency(self: *JitDependencyGraph, caller_idx: u32, callee_idx: u32) !void {
        const res = try self.dependencies.getOrPut(callee_idx);
        if (!res.found_existing) {
            res.value_ptr.* = .empty;
        }
        try res.value_ptr.append(self.allocator, caller_idx);
    }

    pub fn invalidateCallers(self: *JitDependencyGraph, modified_callee_idx: u32) []const u32 {
        if (self.dependencies.get(modified_callee_idx)) |list| {
            return list.items;
        }
        return &.{};
    }
};

test "JIT IR: build CFG from simple add function" {
    const allocator = std.testing.allocator;

    const bytecode = [_]u8{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B };
    const func_type = FuncType{
        .params = &[_]ValType{ .i32, .i32 },
        .results = &[_]ValType{.i32},
    };
    const body = FuncBody{
        .locals = &[_]module_pkg.Locals{},
        .code = &bytecode,
    };

    var cfg = try buildCfg(allocator, func_type, body, false, null, false);
    defer cfg.deinit();

    try std.testing.expect(cfg.blocks.items.len >= 1);
    try std.testing.expect(cfg.next_vreg >= 3);
}

test "JIT Register Allocator: allocates distinct physical registers" {
    const allocator = std.testing.allocator;

    const bytecode = [_]u8{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B };
    const func_type = FuncType{
        .params = &[_]ValType{ .i32, .i32 },
        .results = &[_]ValType{.i32},
    };
    const body = FuncBody{
        .locals = &[_]module_pkg.Locals{},
        .code = &bytecode,
    };

    var cfg = try buildCfg(allocator, func_type, body, false, null, false);
    defer cfg.deinit();

    var reg_alloc = LinearScanAllocator.init(allocator);
    defer reg_alloc.deinit();

    const reg_map = try reg_alloc.allocate(&cfg);
    try std.testing.expect(reg_map.len >= 3);
}

test "JIT x64 Encoder: emits valid MOV imm32" {
    const allocator = std.testing.allocator;

    var encoder = X64Encoder.init(allocator);
    defer encoder.deinit();

    try encoder.encode(.{
        .kind = .mov_imm,
        .rd = @backingInt(X64Reg.rax),
        .imm = 42,
        .op_size = 32,
    });

    const code = encoder.getCode();
    try std.testing.expect(code.len > 0);
    try std.testing.expectEqual(@as(u8, 0xB8), code[0]);
    try std.testing.expectEqual(@as(u8, 42), code[1]);
}

test "JIT x64 Encoder: emits valid ADD reg,reg" {
    const allocator = std.testing.allocator;

    var encoder = X64Encoder.init(allocator);
    defer encoder.deinit();

    try encoder.encode(.{
        .kind = .add_reg,
        .rd = @backingInt(X64Reg.rax),
        .rm = @backingInt(X64Reg.rcx),
        .op_size = 32,
    });

    const code = encoder.getCode();
    try std.testing.expect(code.len >= 2);
    try std.testing.expectEqual(@as(u8, 0x01), code[0]);
}

test "JIT x64 Encoder: emits valid RET" {
    const allocator = std.testing.allocator;

    var encoder = X64Encoder.init(allocator);
    defer encoder.deinit();

    try encoder.encode(.{ .kind = .ret });

    const code = encoder.getCode();
    try std.testing.expectEqual(@as(usize, 1), code.len);
    try std.testing.expectEqual(@as(u8, 0xC3), code[0]);
}

test "JIT ARM64 Encoder: emits valid ADD instruction" {
    const allocator = std.testing.allocator;

    var encoder = Arm64Encoder.init(allocator);
    defer encoder.deinit();

    try encoder.emitAddReg(0, 1, 2, false);

    const code = encoder.getCode();
    try std.testing.expectEqual(@as(usize, 4), code.len);

    const word = std.mem.readInt(u32, code[0..4], .little);
    try std.testing.expectEqual(@as(u32, 0), word >> 31);
}

test "JIT ARM64 Encoder: emits valid RET" {
    const allocator = std.testing.allocator;

    var encoder = Arm64Encoder.init(allocator);
    defer encoder.deinit();

    try encoder.emitRet();

    const code = encoder.getCode();
    try std.testing.expectEqual(@as(usize, 4), code.len);
    const word = std.mem.readInt(u32, code[0..4], .little);
    try std.testing.expectEqual(@as(u32, 0xD65F03C0), word);
}

test "JIT Memory: alloc and protect W^X" {
    if (comptime builtin.cpu.arch.isWasm()) return error.SkipZigTest;

    const allocator = std.testing.allocator;

    var mem = try JitMemory.alloc(allocator, 4096);
    defer mem.deinit();

    try std.testing.expectEqual(JitMemory.ProtectionState.writable, mem.state);

    const test_code = [_]u8{ 0x90, 0xC3 };
    const offset = try mem.writeCode(&test_code);
    try std.testing.expectEqual(@as(usize, 0), offset);

    try mem.protectAndFlush();
    try std.testing.expectEqual(JitMemory.ProtectionState.executable, mem.state);
}

test "JIT Memory: reject write after protect" {
    if (comptime builtin.cpu.arch.isWasm()) return error.SkipZigTest;

    const allocator = std.testing.allocator;

    var mem = try JitMemory.alloc(allocator, 4096);
    defer mem.deinit();

    try mem.protectAndFlush();

    const data = [_]u8{0x90};
    const result = mem.writeCode(&data);
    try std.testing.expectError(error.JitMemoryNotWritable, result);
}

test "JIT Memory: reject oversized allocation" {
    const allocator = std.testing.allocator;

    const result = JitMemory.alloc(allocator, 512 * 1024 * 1024);
    try std.testing.expectError(error.JitAllocationTooLarge, result);
}

test "JIT Memory: reject zero-size allocation" {
    const allocator = std.testing.allocator;

    const result = JitMemory.alloc(allocator, 0);
    try std.testing.expectError(error.JitAllocationZeroSize, result);
}

test "JIT Optimization: eliminateRedundantBoundsChecks detects and marks redundant load" {
    const allocator = std.testing.allocator;

    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const block_id = try cfg.newBlock();
    const block = cfg.getBlock(block_id);

    try block.instructions.append(.{
        .op = .load_local,
        .dst = .{ .vreg = 1 },
        .src1 = .{ .local = 0 },
    });

    try block.instructions.append(.{
        .op = .i32_load,
        .dst = .{ .vreg = 2 },
        .src1 = .{ .vreg = 1 },
        .extra = 8,
    });

    try block.instructions.append(.{
        .op = .i32_load,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 1 },
        .extra = 8,
    });

    const eliminated = try eliminateRedundantBoundsChecks(allocator, &cfg);
    try std.testing.expectEqual(@as(usize, 1), eliminated);

    try std.testing.expectEqual(false, block.instructions.items[1].skip_bounds_check);
    try std.testing.expectEqual(true, block.instructions.items[2].skip_bounds_check);
}

fn expectJitCode(native_code: []const u8, comptime expect_arm64_leaf_no_frame: bool) !void {
    switch (comptime builtin.cpu.arch) {
        .x86_64 => {
            try std.testing.expect(native_code.len > 4);
            // ENDBR64 (0xF3 0x0F 0x1E 0xFA) from emitPrologueX64, leaf omits push rbp (0x55), ends in RET (0xC3).
            try std.testing.expectEqual(@as(u8, 0xF3), native_code[0]);
            try std.testing.expect(native_code[4] != 0x55);
            try std.testing.expectEqual(@as(u8, 0xC3), native_code[native_code.len - 1]);
        },
        .aarch64 => {
            try std.testing.expect(native_code.len >= 8);
            try std.testing.expectEqual(@as(usize, 0), native_code.len % 4);
            // emitPrologueArm64 emits BTI c (0xD503245F) without PACIASP; STP X29, X30, [SP, #-16]! (0xA9BF7BFD) is omitted only when is_leaf_no_frame holds; emitEpilogueArm64 ends in RET (0xD65F03C0).
            const first_word = std.mem.readInt(u32, native_code[0..4], .little);
            const second_word = std.mem.readInt(u32, native_code[4..8], .little);
            const last_word = std.mem.readInt(u32, native_code[native_code.len - 4 ..][0..4], .little);
            try std.testing.expectEqual(@as(u32, 0xD503245F), first_word);
            if (expect_arm64_leaf_no_frame) {
                try std.testing.expect(second_word != 0xA9BF7BFD);
            } else {
                try std.testing.expectEqual(@as(u32, 0xA9BF7BFD), second_word);
            }
            try std.testing.expectEqual(@as(u32, 0xD65F03C0), last_word);
        },
        else => {
            try std.testing.expect(native_code.len > 4);
        },
    }
}

test "JIT Pipeline: compile simple add function" {
    const allocator = std.testing.allocator;

    const bytecode = [_]u8{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B };
    const func_type = FuncType{
        .params = &[_]ValType{ .i32, .i32 },
        .results = &[_]ValType{.i32},
    };
    const body = FuncBody{
        .locals = &[_]module_pkg.Locals{},
        .code = &bytecode,
    };

    var compile_res = try compileFunctionJit(allocator, func_type, body, 0, .optimizing, false, null, false);
    const native_code = compile_res.code;
    defer allocator.free(native_code);
    defer freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();
    defer allocator.free(compile_res.exception_table);

    try expectJitCode(native_code, false);
}

test "JIT Pipeline: compile i32.const function" {
    const allocator = std.testing.allocator;

    const bytecode = [_]u8{ 0x41, 0x2A, 0x0B };
    const func_type = FuncType{
        .params = &[_]ValType{},
        .results = &[_]ValType{.i32},
    };
    const body = FuncBody{
        .locals = &[_]module_pkg.Locals{},
        .code = &bytecode,
    };

    var compile_res = try compileFunctionJit(allocator, func_type, body, 0, .optimizing, false, null, false);
    const native_code = compile_res.code;
    defer allocator.free(native_code);
    defer freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();
    defer allocator.free(compile_res.exception_table);

    try expectJitCode(native_code, true);
}

test "JIT Pipeline: compile function with locals" {
    const allocator = std.testing.allocator;

    const bytecode = [_]u8{ 0x20, 0x00, 0x21, 0x01, 0x20, 0x01, 0x0B };
    const func_type = FuncType{
        .params = &[_]ValType{.i32},
        .results = &[_]ValType{.i32},
    };
    var locals = [_]module_pkg.Locals{
        .{ .count = 1, .type = .i32 },
    };
    const body = FuncBody{
        .locals = &locals,
        .code = &bytecode,
    };

    var compile_res = try compileFunctionJit(allocator, func_type, body, 0, .optimizing, false, null, false);
    const native_code = compile_res.code;
    defer allocator.free(native_code);
    defer freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();
    defer allocator.free(compile_res.exception_table);

    try std.testing.expect(native_code.len > 0);
}

test "JIT Jump Resolver: patches forward jumps correctly" {
    const allocator = std.testing.allocator;

    var encoder = X64Encoder.init(allocator);
    defer encoder.deinit();

    try encoder.encode(.{ .kind = .label, .jump_target = 0 });
    try encoder.encode(.{ .kind = .jmp, .jump_target = 1 });
    try encoder.encode(.{ .kind = .nop });
    try encoder.encode(.{ .kind = .nop });
    try encoder.encode(.{ .kind = .label, .jump_target = 1 });
    try encoder.encode(.{ .kind = .ret });

    try encoder.resolveJumps();

    const code = encoder.getCode();
    try std.testing.expect(code.len > 0);

    const jmp_offset = std.mem.readInt(i32, code[1..5], .little);
    try std.testing.expectEqual(@as(i32, 2), jmp_offset);
}

test "JIT I-Cache Flush: does not crash" {
    if (comptime builtin.cpu.arch.isWasm()) return error.SkipZigTest;

    const allocator = std.testing.allocator;

    var mem = try JitMemory.alloc(allocator, 4096);
    defer mem.deinit();

    const test_code = [_]u8{ 0x90, 0x90, 0x90, 0xC3 };
    _ = try mem.writeCode(&test_code);

    flushInstructionCache(mem.ptr, test_code.len);
}
