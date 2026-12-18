const std = @import("std");
const builtin = @import("builtin");
const jit_impl = @import("../jit_impl.zig");
const types = @import("../types.zig");
const module_pkg = @import("../module.zig");
const vm = @import("../vm.zig");
const traps = @import("../vm/traps.zig");
const disp = @import("dispatcher.zig");
const mem_manager = @import("mem_manager.zig");
const unwind = @import("unwind.zig");
const safepoints = @import("dispatcher/safepoints.zig");
const bg_artifacts = @import("dispatcher/bg_artifacts.zig");

const Value = types.Value;
const ValType = types.ValType;
const Interpreter = vm.Interpreter;
const StackMap = jit_impl.StackMap;
const CpuContext = jit_impl.CpuContext;
const DeoptMetadata = jit_impl.DeoptMetadata;

pub const Tier3BridgeMeta = bg_artifacts.Tier3BridgeMeta;
pub const Tier3BridgeEntry = bg_artifacts.Tier3BridgeEntry;
pub const jitContextToVmContext = bg_artifacts.jitContextToVmContext;
pub const syncVmContextToJitContext = bg_artifacts.syncVmContextToJitContext;
pub const invokeTier3WithJitContext = bg_artifacts.invokeTier3WithJitContext;
pub const emitTier3AbiBridgeStub = bg_artifacts.emitTier3AbiBridgeStub;
pub const dispatchOptimizeLlvm = bg_artifacts.dispatchOptimizeLlvm;

pub const OsrKey = struct {
    func_idx: u32,
    wasm_pc: usize,
};

pub const OsrEntry = struct {
    func_idx: u32,
    wasm_pc: usize,
    native_offset: usize,
    block_id: u32,
    num_locals: u32,
    num_params: u32,
    has_return: bool,
    return_type: ?ValType = null,
    ctx_stack_offset: i32,
    frame_alloc_size: u32,
    used_callee_saved: [16]u8 = @splat(0),
    used_callee_saved_len: u8 = 0,
    is_leaf_no_frame: bool = false,
    code_base: ?[*]const u8 = null,
    entry_stub_ptr: ?[*]const u8 = null,
    stack_map: StackMap,

    pub fn deinit(self: *OsrEntry) void {
        self.stack_map.deinit();
    }
};

pub const OsrTransferArgs = extern struct {
    jit_ctx: *disp.JitContext,
    target_addr: usize,
    locals_ptr: ?[*]const u64,
    locals_len: usize,
    reg_values: [16]u64 = @splat(0),
    reg_mask: u32 = 0,
};

pub fn valueToRawU64(v: Value) u64 {
    return switch (v) {
        .i32 => |x| @as(u64, @bitCast(@as(i64, x))),
        .i64 => |x| @bitCast(x),
        .f32 => |x| @as(u64, @as(u32, @bitCast(x))),
        .f64 => |x| @bitCast(x),
        .v128 => |x| @truncate(x),
        .funcref => |x| if (x) |idx| @as(u64, idx) else std.math.maxInt(u64),
        // Null externref uses the canonical -1 sentinel (see dispatcher/value_conv.zig): id 0 is a valid externref.
        .externref => |x| if (x) |idx| @as(u64, idx) else std.math.maxInt(u64),
        .anyref, .eqref, .structref, .arrayref => |x| if (x) |ref| @intFromPtr(ref) else 0,
        .contref => |x| if (x) |ref| @intFromPtr(ref) else 0,
        .i31ref => |x| @as(u64, @bitCast(@as(i64, x))),
    };
}

fn writeReg64(cpu_ctx: *CpuContext, reg: u8, val: u64) void {
    switch (reg) {
        0 => cpu_ctx.rax = val,
        1 => cpu_ctx.rcx = val,
        2 => cpu_ctx.rdx = val,
        3 => cpu_ctx.rbx = val,
        4 => cpu_ctx.rsp = val,
        5 => cpu_ctx.rbp = val,
        6 => cpu_ctx.rsi = val,
        7 => cpu_ctx.rdi = val,
        8 => cpu_ctx.r8 = val,
        9 => cpu_ctx.r9 = val,
        10 => cpu_ctx.r10 = val,
        11 => cpu_ctx.r11 = val,
        12 => cpu_ctx.r12 = val,
        13 => cpu_ctx.r13 = val,
        14 => cpu_ctx.r14 = val,
        15 => cpu_ctx.r15 = val,
        else => {},
    }
}

fn readReg64(cpu_ctx: *const CpuContext, reg: u8) u64 {
    return switch (reg) {
        0 => cpu_ctx.rax,
        1 => cpu_ctx.rcx,
        2 => cpu_ctx.rdx,
        3 => cpu_ctx.rbx,
        4 => cpu_ctx.rsp,
        5 => cpu_ctx.rbp,
        6 => cpu_ctx.rsi,
        7 => cpu_ctx.rdi,
        8 => cpu_ctx.r8,
        9 => cpu_ctx.r9,
        10 => cpu_ctx.r10,
        11 => cpu_ctx.r11,
        12 => cpu_ctx.r12,
        13 => cpu_ctx.r13,
        14 => cpu_ctx.r14,
        15 => cpu_ctx.r15,
        else => 0,
    };
}

pub fn rawToTypedValue(template: Value, val: u64) Value {
    return switch (template) {
        .i32 => .{ .i32 = @as(i32, @bitCast(@as(u32, @truncate(val)))) },
        .i64 => .{ .i64 = @as(i64, @bitCast(val)) },
        .f32 => .{ .f32 = @bitCast(@as(u32, @truncate(val))) },
        .f64 => .{ .f64 = @bitCast(val) },
        .v128 => .{ .v128 = @as(u128, val) },
        .funcref => .{ .funcref = if (val == std.math.maxInt(u64)) null else @truncate(val) },
        .externref => .{ .externref = if (val == std.math.maxInt(u64)) null else @truncate(val) },
        .anyref => .{ .anyref = if (val == 0 or val == std.math.maxInt(u64)) null else @ptrFromInt(@as(usize, @truncate(val))) },
        .eqref => .{ .eqref = if (val == 0 or val == std.math.maxInt(u64)) null else @ptrFromInt(@as(usize, @truncate(val))) },
        .structref => .{ .structref = if (val == 0 or val == std.math.maxInt(u64)) null else @ptrFromInt(@as(usize, @truncate(val))) },
        .arrayref => .{ .arrayref = if (val == 0 or val == std.math.maxInt(u64)) null else @ptrFromInt(@as(usize, @truncate(val))) },
        .contref => .{ .contref = if (val == 0 or val == std.math.maxInt(u64)) null else @ptrFromInt(@as(usize, @truncate(val))) },
        .i31ref => .{ .i31ref = @truncate(@as(u32, @bitCast(@as(i32, @truncate(@as(i64, @bitCast(val))))))) },
    };
}

/// Emits an x86_64 OSR entry stub reproducing the exact prologue stack layout of
/// the compiled JIT function (`emitPrologueX64`), seeding locals and live registers,
/// and branching straight to `OsrTransferArgs.target_addr` so `emitEpilogueX64` returns cleanly.
pub fn emitOsrEntryStub(allocator: std.mem.Allocator, entry: *const OsrEntry) ![]u8 {
    if (comptime builtin.cpu.arch != .x86_64) return error.UnsupportedArchitecture;

    var enc = disp.X64Encoder.init(allocator);
    defer enc.deinit();

    const rbp_reg: u8 = @backingInt(disp.X64Reg.rbp);
    const rax_reg: u8 = @backingInt(disp.X64Reg.rax);
    const rcx_reg: u8 = @backingInt(disp.X64Reg.rcx);
    const rdx_reg: u8 = @backingInt(disp.X64Reg.rdx);
    const rdi_reg: u8 = @backingInt(disp.X64Reg.rdi);
    const r10_reg: u8 = @backingInt(disp.X64Reg.r10);
    const r11_reg: u8 = @backingInt(disp.X64Reg.r11);

    try enc.emitSlice(&[_]u8{ 0xF3, 0x0F, 0x1E, 0xFA }); // endbr64
    try enc.emit(0x55); // push rbp
    const n_saved = @min(entry.used_callee_saved_len, entry.used_callee_saved.len);
    for (entry.used_callee_saved[0..n_saved]) |reg| {
        if (reg >= 8) try enc.emit(0x41);
        try enc.emit(0x50 + (reg & 7));
    }
    try enc.emitSlice(&[_]u8{ 0x48, 0x89, 0xE5 }); // mov rbp, rsp

    const arg0_reg = if (builtin.os.tag == .windows) rcx_reg else rdi_reg;
    try enc.emitMovRegReg(r11_reg, arg0_reg, 64);

    if (entry.frame_alloc_size > 0) {
        if (builtin.os.tag == .windows and entry.frame_alloc_size > 4096) {
            try enc.emitSlice(&[_]u8{ 0x49, 0x89, 0xE2 }); // mov r10, rsp
            var rem = entry.frame_alloc_size;
            while (rem > 4096) {
                try enc.emitSlice(&[_]u8{ 0x49, 0x81, 0xEA, 0x00, 0x10, 0x00, 0x00 });
                try enc.emitSlice(&[_]u8{ 0x4D, 0x85, 0x12 });
                rem -= 4096;
            }
            if (rem > 0) {
                try enc.emitSlice(&[_]u8{ 0x49, 0x81, 0xEA });
                try enc.emitImm32(@intCast(rem));
                try enc.emitSlice(&[_]u8{ 0x4D, 0x85, 0x12 });
            }
            try enc.emitSlice(&[_]u8{ 0x4C, 0x89, 0xD4 }); // mov rsp, r10
        } else {
            try enc.emitSlice(&[_]u8{ 0x48, 0x81, 0xEC });
            try enc.emitImm32(@intCast(entry.frame_alloc_size));
        }
    }

    // Store jit_ctx at [rbp + entry.ctx_stack_offset]
    try enc.emitMemOp(&[_]u8{0x8B}, rax_reg, r11_reg, @intCast(@offsetOf(OsrTransferArgs, "jit_ctx")), true);
    try enc.emitMemOp(&[_]u8{0x89}, rax_reg, rbp_reg, entry.ctx_stack_offset, true);

    // Copy locals_len u64 locals from locals_ptr into [rbp - (i + 1) * 8]
    const lbl_locals_loop: u32 = 1;
    const lbl_locals_done: u32 = 2;
    try enc.emitMemOp(&[_]u8{0x8B}, rcx_reg, r11_reg, @intCast(@offsetOf(OsrTransferArgs, "locals_len")), true);
    try enc.emitSlice(&[_]u8{ 0x48, 0x85, 0xC9 }); // test rcx, rcx
    try enc.emitSlice(&[_]u8{ 0x0F, 0x84 });
    try enc.jump_patches.append(.{ .patch_pos = enc.code.items.len, .target_label = lbl_locals_done });
    try enc.emitImm32(0);

    // Use caller-saved R10/RDX/RAX across both Win64 and SysV ABIs so non-saved RSI/RDI stay intact.
    try enc.emitMemOp(&[_]u8{0x8B}, r10_reg, r11_reg, @intCast(@offsetOf(OsrTransferArgs, "locals_ptr")), true);
    try enc.emitMemOp(&[_]u8{0x8D}, rdx_reg, rbp_reg, -8, true); // lea rdx, [rbp - 8]

    try enc.label_offsets.put(lbl_locals_loop, enc.code.items.len);
    try enc.emitSlice(&[_]u8{ 0x49, 0x8B, 0x02 }); // mov rax, [r10]
    try enc.emitSlice(&[_]u8{ 0x48, 0x89, 0x02 }); // mov [rdx], rax
    try enc.emitSlice(&[_]u8{ 0x49, 0x83, 0xC2, 0x08 }); // add r10, 8
    try enc.emitSlice(&[_]u8{ 0x48, 0x83, 0xEA, 0x08 }); // sub rdx, 8
    try enc.emitSlice(&[_]u8{ 0x48, 0xFF, 0xC9 }); // dec rcx
    try enc.emitSlice(&[_]u8{ 0x0F, 0x85 });
    try enc.jump_patches.append(.{ .patch_pos = enc.code.items.len, .target_label = lbl_locals_loop });
    try enc.emitImm32(0);
    try enc.label_offsets.put(lbl_locals_done, enc.code.items.len);

    // Conditionally restore live virtual registers mapped by StackMap
    const gp_order = [_]u8{ 1, 2, 3, 6, 7, 8, 9, 10, 12, 13, 14, 15, 0 };
    const mask_off: i32 = @intCast(@offsetOf(OsrTransferArgs, "reg_mask"));
    const vals_base: i32 = @intCast(@offsetOf(OsrTransferArgs, "reg_values"));
    for (gp_order) |r| {
        const skip_lbl: u32 = 100 + @as(u32, r);
        try enc.emitSlice(&[_]u8{ 0x41, 0xF7, 0x83 }); // test dword ptr [r11 + mask_off], imm32
        try enc.emitImm32(mask_off);
        try enc.emitImm32(@bitCast(@as(u32, 1) << @intCast(r)));
        try enc.emitSlice(&[_]u8{ 0x0F, 0x84 });
        try enc.jump_patches.append(.{ .patch_pos = enc.code.items.len, .target_label = skip_lbl });
        try enc.emitImm32(0);
        try enc.emitMemOp(&[_]u8{0x8B}, r, r11_reg, vals_base + @as(i32, r) * 8, true);
        try enc.label_offsets.put(skip_lbl, enc.code.items.len);
    }

    // Jump straight to native loop entry point; JIT epilogue returns to Zig caller.
    try enc.emitMemOp(&[_]u8{0x8B}, r11_reg, r11_reg, @intCast(@offsetOf(OsrTransferArgs, "target_addr")), true);
    try enc.emitSlice(&[_]u8{ 0x41, 0xFF, 0xE3 }); // jmp r11

    try enc.resolveJumps();
    return try allocator.dupe(u8, enc.getCode());
}

/// Handles an interpreter OSR callback on a hot loop backedge by transferring
/// active frame locals and operand stack directly into native JIT loop execution.
pub fn dispatchHandleOsr(dispatcher: *disp.JitDispatcher, store: *vm.Store, interpreter: *Interpreter, target_pc: usize) bool {
    _ = store;
    if (comptime builtin.cpu.arch != .x86_64) return false;
    if (interpreter.frame_stack.frames.items.len == 0) return false;
    if (dispatcher.jit_mem.interpreter_fallback) return false;

    const frame = &interpreter.frame_stack.frames.items[interpreter.frame_stack.frames.items.len - 1];
    var func_idx: ?u32 = null;
    for (frame.module_instance.func_addrs, 0..) |fa, idx| {
        if (fa == frame.func_addr) {
            func_idx = @intCast(idx);
            break;
        }
    }
    const f_idx = func_idx orelse return false;

    dispatcher.lock();
    var entry_ptr = dispatcher.osr_entries.getPtr(.{ .func_idx = f_idx, .wasm_pc = target_pc });
    var is_lazy = false;
    for (dispatcher.compiled_funcs.items) |f| {
        if (f.func_idx == f_idx) {
            is_lazy = f.is_lazy;
            break;
        }
    }
    dispatcher.unlock();

    if (entry_ptr == null and is_lazy) {
        _ = dispatcher.compileLazyFunction(f_idx) catch return false;
        dispatcher.lock();
        entry_ptr = dispatcher.osr_entries.getPtr(.{ .func_idx = f_idx, .wasm_pc = target_pc });
        dispatcher.unlock();
    }

    const entry = entry_ptr orelse return false;
    const raw_res = executeOsrTransitionWithEntry(dispatcher.allocator, interpreter, entry, &dispatcher.slab_alloc, null) catch return false;

    if (entry.has_return) {
        const ret_val = if (entry.return_type) |rt|
            safepoints.i64ToValue(raw_res, rt)
        else
            Value{ .i32 = @bitCast(@as(u32, @truncate(@as(u64, @bitCast(raw_res))))) };
        interpreter.pushValue(ret_val) catch return false;
    }
    while (interpreter.control_frames.items.len > 0) {
        var popped = interpreter.control_frames.pop().?;
        const hit_func_sentinel = (popped.pc == std.math.maxInt(usize));
        if (popped.caught_exception) |*exc| exc.deinit(interpreter.allocator);
        if (popped.catch_clauses.len > 0) interpreter.allocator.free(popped.catch_clauses);
        if (hit_func_sentinel) break;
    }
    return true;
}

fn fillJitContextMemories(jit_ctx: *disp.JitContext, store: *vm.Store) void {
    const inst = store.active_instance orelse return;
    const num_mems: u32 = @intCast(@min(inst.mem_addrs.len, 16));
    jit_ctx.num_memories = num_mems;
    var i: usize = 0;
    while (i < num_mems) : (i += 1) {
        const mem = &store.mems.items[inst.mem_addrs[i]];
        jit_ctx.memories_bases[i] = mem.data.ptr;
        jit_ctx.memories_sizes[i] = mem.data.len;
    }
    if (num_mems > 0) {
        jit_ctx.memory_base = jit_ctx.memories_bases[0];
        jit_ctx.memory_size = jit_ctx.memories_sizes[0];
    }
}

/// Executes a real native OSR transition using an explicit compiled `OsrEntry`.
pub fn executeOsrTransitionWithEntry(
    allocator: std.mem.Allocator,
    interpreter: *const Interpreter,
    entry: *OsrEntry,
    slab_alloc: ?*mem_manager.JitSlabAllocator,
    jit_code_ptr_override: ?[*]const u8,
) !i64 {
    if (comptime builtin.cpu.arch != .x86_64) return error.UnsupportedArchitecture;
    if (interpreter.frame_stack.frames.items.len == 0) return error.InvalidFrameState;

    const frame = &interpreter.frame_stack.frames.items[interpreter.frame_stack.frames.items.len - 1];
    const code_base = jit_code_ptr_override orelse entry.code_base orelse return error.InvalidOsrTarget;
    const target_addr = @intFromPtr(code_base) + entry.native_offset;

    var tmp_stub_mem: ?disp.JitMemory = null;
    defer if (tmp_stub_mem) |*m| m.deinit();

    const stub_ptr: [*]const u8 = if (entry.entry_stub_ptr) |sp|
        sp
    else blk: {
        const stub_bytes = try emitOsrEntryStub(allocator, entry);
        defer allocator.free(stub_bytes);
        if (slab_alloc) |sa| {
            const sp = try sa.allocateCode(stub_bytes);
            entry.entry_stub_ptr = sp;
            break :blk sp;
        }
        var mem = try disp.JitMemory.alloc(allocator, stub_bytes.len);
        errdefer mem.deinit();
        _ = try mem.writeCode(stub_bytes);
        try mem.protectAndFlush();
        if (mem.interpreter_fallback) return error.PermissionDenied;
        tmp_stub_mem = mem;
        break :blk mem.ptr;
    };

    const locals_count = @max(frame.locals.len, entry.num_locals);
    var stack_locals_buf: [64]u64 = @splat(0);
    var heap_locals: ?[]u64 = null;
    defer if (heap_locals) |hl| allocator.free(hl);

    const locals_slice: []u64 = if (locals_count <= stack_locals_buf.len)
        stack_locals_buf[0..locals_count]
    else blk: {
        const hl = try allocator.alloc(u64, locals_count);
        @memset(hl, 0);
        heap_locals = hl;
        break :blk hl;
    };
    for (frame.locals, 0..) |lv, idx| {
        locals_slice[idx] = valueToRawU64(lv);
    }

    var reg_values: [16]u64 = @splat(0);
    var reg_mask: u32 = 0;

    var vreg_it = entry.stack_map.vreg_to_reg.iterator();
    while (vreg_it.next()) |kv| {
        const vreg = kv.key_ptr.*;
        const phys = kv.value_ptr.*;
        if (phys >= 16 or phys == 4 or phys == 5 or phys == 11) continue;
        const raw: u64 = if (vreg < frame.locals.len)
            locals_slice[vreg]
        else if (vreg - frame.locals.len < interpreter.stack.values.items.len)
            valueToRawU64(interpreter.stack.values.items[vreg - frame.locals.len])
        else
            continue;
        reg_values[phys] = raw;
        reg_mask |= (@as(u32, 1) << @intCast(phys));
    }

    if (entry.stack_map.osr_stack.items.len > 0 and
        interpreter.stack.values.items.len >= entry.stack_map.osr_stack.items.len)
    {
        const base = interpreter.stack.values.items.len - entry.stack_map.osr_stack.items.len;
        for (entry.stack_map.osr_stack.items, 0..) |slot, si| {
            if (slot.reg >= 16 or slot.reg == 4 or slot.reg == 5 or slot.reg == 11) continue;
            const bit = @as(u32, 1) << @intCast(slot.reg);
            if ((reg_mask & bit) == 0) {
                reg_values[slot.reg] = valueToRawU64(interpreter.stack.values.items[base + si]);
                reg_mask |= bit;
            }
        }
    }

    const store = interpreter.store;
    var jit_ctx = disp.JitContext{
        .store = store,
        .jit_dispatcher = store.jit_dispatcher,
        .inline_cache_ptr = if (store.jit_inline_caches) |c| @ptrCast(@alignCast(c)) else null,
        .inline_cache_len = store.jit_inline_caches_len,
        .metric_ic_hits_ptr = &store.metrics.jit_ic_hits.raw,
        .metric_ic_misses_ptr = &store.metrics.jit_ic_misses.raw,
        .metric_devirt_hits_ptr = &store.metrics.jit_devirt_hits.raw,
        .deopt_func_idx = entry.func_idx,
        .gc_segments_ptr = &store.gc_heap.segments,
    };
    fillJitContextMemories(&jit_ctx, store);
    const sp_addr = @intFromPtr(&jit_ctx);
    jit_ctx.stack_limit = if (sp_addr > 512 * 1024) sp_addr - 512 * 1024 else 0;

    var transfer = OsrTransferArgs{
        .jit_ctx = &jit_ctx,
        .target_addr = target_addr,
        .locals_ptr = if (locals_slice.len > 0) locals_slice.ptr else null,
        .locals_len = locals_slice.len,
        .reg_values = reg_values,
        .reg_mask = reg_mask,
    };

    const prev_jmp_buf = traps.active_jmp_buf;
    const prev_jit_ctx = traps.active_jit_context;
    // GC Phase 3.1: an OSR entry born while another context is
    // suspended joins the same frame chain as that context.
    if (prev_jit_ctx) |outer_ctx| {
        if (outer_ctx != &jit_ctx) jit_ctx.gc_chain_outer = outer_ctx;
    }
    const prev_in_jit = @atomicLoad(bool, &traps.is_in_jit, .acquire);
    const prev_mem_base = traps.active_memory_base;
    const prev_mem_size = traps.active_memory_size;
    traps.setInJit(false);
    traps.active_jit_context = &jit_ctx;
    if (jit_ctx.memory_base) |base| {
        traps.active_memory_base = @intFromPtr(base);
        traps.active_memory_size = jit_ctx.memory_size;
    }
    defer {
        traps.setInJit(false);
        traps.active_jmp_buf = prev_jmp_buf;
        traps.active_jit_context = prev_jit_ctx;
        traps.active_memory_base = prev_mem_base;
        traps.active_memory_size = prev_mem_size;
        if (!prev_in_jit) traps.triggerHardwareSafepointPageFault(false);
        traps.setInJit(prev_in_jit);
    }

    const fpu_state = safepoints.FpuControl.saveAndSetup();
    defer safepoints.FpuControl.restore(fpu_state);

    traps.pending_trap_error = null;
    const sj = traps.zygosSetJmp(&traps.active_jmp_buf);
    if (sj != 0) {
        traps.setInJit(false);
        if (sj == 1) {
            if (traps.pending_trap_error) |e| {
                traps.pending_trap_error = null;
                return e;
            }
            return error.MemoryOutOfBounds;
        }
        return switch (sj) {
            3 => error.EpochDeadlineExceeded,
            4 => error.StackOverflow,
            5 => error.DivisionByZero,
            6 => error.IntegerOverflow,
            else => error.MemoryOutOfBounds,
        };
    }

    traps.setInJit(true);
    const stub_fn: *const fn (*OsrTransferArgs) callconv(.c) i64 = @ptrCast(@alignCast(stub_ptr));
    return stub_fn(&transfer);
}

/// Transfers an active interpreter frame into compiled native JIT code at `pc`.
pub fn executeOsrTransition(
    allocator: std.mem.Allocator,
    interpreter: *const Interpreter,
    pc: usize,
    stack_map: *const StackMap,
    jit_code_ptr: [*]const u8,
) !i64 {
    if (interpreter.frame_stack.frames.items.len == 0) return error.InvalidFrameState;
    const frame = &interpreter.frame_stack.frames.items[interpreter.frame_stack.frames.items.len - 1];

    var func_idx: u32 = frame.func_addr;
    for (frame.module_instance.func_addrs, 0..) |fa, idx| {
        if (fa == frame.func_addr) {
            func_idx = @intCast(idx);
            break;
        }
    }

    if (interpreter.store.jit_dispatcher) |d_ptr| {
        const dispatcher: *disp.JitDispatcher = @ptrCast(@alignCast(d_ptr));
        dispatcher.lock();
        const found = dispatcher.osr_entries.getPtr(.{ .func_idx = func_idx, .wasm_pc = pc });
        dispatcher.unlock();
        if (found) |entry| {
            const override_ptr: ?[*]const u8 = if (entry.code_base == null) jit_code_ptr else null;
            return try executeOsrTransitionWithEntry(allocator, interpreter, entry, &dispatcher.slab_alloc, override_ptr);
        }
    }

    var cloned = try stack_map.clone(allocator);
    defer cloned.deinit();

    var synth = OsrEntry{
        .func_idx = func_idx,
        .wasm_pc = pc,
        .native_offset = 0,
        .block_id = 0,
        .num_locals = @intCast(frame.locals.len),
        .num_params = 0,
        .has_return = true,
        .ctx_stack_offset = unwind.jitContextStackOffset(@intCast(frame.locals.len), 0),
        .frame_alloc_size = std.mem.alignForward(
            u32,
            @as(u32, @intCast(if (builtin.os.tag == .windows) frame.locals.len else frame.locals.len + 1)) * 8,
            16,
        ) + 32,
        .code_base = jit_code_ptr,
        .stack_map = cloned,
    };
    return try executeOsrTransitionWithEntry(allocator, interpreter, &synth, null, jit_code_ptr);
}

pub fn executeDeoptTransition(
    interpreter: *Interpreter,
    deopt_meta: *const DeoptMetadata,
    cpu_ctx: *const CpuContext,
    deopt_locals: []const u64,
) !void {
    if (interpreter.frame_stack.frames.items.len == 0) return error.InvalidFrameState;
    const frame_idx = interpreter.frame_stack.frames.items.len - 1;
    const frame = &interpreter.frame_stack.frames.items[frame_idx];

    var it = deopt_meta.stack_map.vreg_to_reg.iterator();
    while (it.next()) |entry| {
        const vreg = entry.key_ptr.*;
        const reg = entry.value_ptr.*;
        const raw_val = readReg64(cpu_ctx, reg);

        if (vreg < frame.locals.len) {
            frame.locals[vreg] = rawToTypedValue(frame.locals[vreg], raw_val);
        } else {
            const stack_idx = vreg - frame.locals.len;
            while (interpreter.stack.values.items.len <= stack_idx) {
                try interpreter.pushValue(.{ .i32 = 0 });
            }
            interpreter.stack.values.items[stack_idx] = rawToTypedValue(interpreter.stack.values.items[stack_idx], raw_val);
        }
    }

    for (0..frame.locals.len) |local_idx| {
        if (local_idx >= deopt_locals.len) break;
        if (!deopt_meta.stack_map.vreg_to_reg.contains(@intCast(local_idx))) {
            frame.locals[local_idx] = rawToTypedValue(frame.locals[local_idx], deopt_locals[local_idx]);
        }
    }

    interpreter.current_pc = deopt_meta.pc;
}

var jit_spray_seq: std.atomic.Value(u64) = std.atomic.Value(u64).init(1);

fn nextJitSprayRand(seed: u64) struct { rand: std.Random.DefaultPrng, seq: u64 } {
    const seq = jit_spray_seq.fetchAdd(1, .monotonic);
    const host_entropy = @intFromPtr(&jit_spray_seq);
    var material: [24]u8 = undefined;
    std.mem.writeInt(u64, material[0..8], seed, .little);
    std.mem.writeInt(u64, material[8..16], seq *% 0x9E3779B97F4A7C15, .little);
    std.mem.writeInt(u64, material[16..24], @as(u64, host_entropy), .little);
    const mixed = std.hash.Wyhash.hash(0x5a5a5a5a, &material);
    return .{ .rand = std.Random.DefaultPrng.init(mixed), .seq = seq };
}

pub fn computeJitGuardSledLen(seed: u64) usize {
    if (comptime builtin.cpu.arch != .x86_64) return 0;
    var prng_state = nextJitSprayRand(seed);
    const rand = prng_state.rand.random();
    return ((prng_state.seq % 8) * 16) + rand.intRangeAtMost(usize, 8, 23);
}

pub fn emitJitRxGuardSled(allocator: std.mem.Allocator, code_buffer: anytype, seed: u64) !usize {
    const sled_len = computeJitGuardSledLen(seed);
    if (sled_len == 0) return 0;
    const BufferType = @TypeOf(code_buffer.*);
    const is_managed = @hasField(BufferType, "allocator");
    for (0..sled_len) |_| {
        if (is_managed) {
            try code_buffer.append(0xCC);
        } else {
            try code_buffer.append(allocator, 0xCC);
        }
    }
    return sled_len;
}

pub const MaterializedRxBuffer = struct {
    buf: []u8,
    entry_offset: usize,
};

pub fn materializeRxCodeWithMitigation(
    allocator: std.mem.Allocator,
    type_idx: u32,
    machine_code: []const u8,
    seed: u64,
) !MaterializedRxBuffer {
    const sled_len = computeJitGuardSledLen(seed);
    const entry_offset = sled_len + 4;
    const buf = try allocator.alloc(u8, entry_offset + machine_code.len);
    if (sled_len > 0) @memset(buf[0..sled_len], 0xCC);
    std.mem.writeInt(u32, buf[sled_len..][0..4], type_idx, .little);
    @memcpy(buf[entry_offset..], machine_code);
    return .{ .buf = buf, .entry_offset = entry_offset };
}

pub fn populateJitContextCardTable(jit_ctx: *disp.JitContext, store: *const vm.Store) void {
    const card_table = @import("../gc/card_table.zig");
    const active_ct = card_table.getGlobalCardTable() orelse (if (store.gc_heap.card_table) |*ct| ct else null);
    if (active_ct) |ct| {
        if (ct.cards.len > 0) {
            jit_ctx.card_table_cards_ptr = ct.cards.ptr;
            jit_ctx.card_table_heap_base = ct.heap_base;
            jit_ctx.card_table_cards_len = ct.cards.len;
            return;
        }
    }
    jit_ctx.card_table_cards_ptr = null;
    jit_ctx.card_table_heap_base = 0;
    jit_ctx.card_table_cards_len = 0;
}

pub fn applyJitSprayingMitigation(allocator: std.mem.Allocator, code_buffer: anytype, original_constant: u32) !void {
    if (comptime builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) {
        return error.UnsupportedArchitecture;
    }
    var prng_state = nextJitSprayRand(@as(u64, original_constant) ^ @intFromPtr(&original_constant));
    const rand = prng_state.rand.random();
    const num_nops = rand.intRangeAtMost(u8, 1, 7);
    const BufferType = @TypeOf(code_buffer.*);
    const is_managed = @hasField(BufferType, "allocator");

    const mask = rand.int(u32);
    const part1 = original_constant ^ mask;
    const part2 = mask;

    if (comptime builtin.cpu.arch == .aarch64) {
        const emitWord = struct {
            fn put(alloc: std.mem.Allocator, buf: anytype, w: u32) !void {
                var b: [4]u8 = undefined;
                std.mem.writeInt(u32, &b, w, .little);
                if (is_managed) {
                    try buf.appendSlice(&b);
                } else {
                    try buf.appendSlice(alloc, &b);
                }
            }
        }.put;
        for (0..num_nops) |_| try emitWord(allocator, code_buffer, 0xD503201F); // NOP
        try emitWord(allocator, code_buffer, 0x52800000 | ((part1 & 0xFFFF) << 5)); // MOVZ W0, #lo16
        try emitWord(allocator, code_buffer, 0x72A00000 | (((part1 >> 16) & 0xFFFF) << 5)); // MOVK W0, #hi16, LSL #16
        try emitWord(allocator, code_buffer, 0x52800010 | ((part2 & 0xFFFF) << 5)); // MOVZ W16, #lo16
        try emitWord(allocator, code_buffer, 0x72A00010 | (((part2 >> 16) & 0xFFFF) << 5)); // MOVK W16, #hi16, LSL #16
        try emitWord(allocator, code_buffer, 0x4A100000); // EOR W0, W0, W16
        return;
    }

    for (0..num_nops) |_| {
        if (is_managed) {
            try code_buffer.append(0x90);
        } else {
            try code_buffer.append(allocator, 0x90);
        }
    }

    var bytes1: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes1, part1, .little);
    var bytes2: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes2, part2, .little);

    if (is_managed) {
        try code_buffer.append(0xB8);
        try code_buffer.appendSlice(&bytes1);
        try code_buffer.append(0x35);
        try code_buffer.appendSlice(&bytes2);
    } else {
        try code_buffer.append(allocator, 0xB8);
        try code_buffer.appendSlice(allocator, &bytes1);
        try code_buffer.append(allocator, 0x35);
        try code_buffer.appendSlice(allocator, &bytes2);
    }
}
