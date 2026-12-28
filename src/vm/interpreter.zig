const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const types = @import("../types.zig");
const errors = @import("../errors.zig");
const module = @import("../module.zig");
const decoder = @import("../decoder.zig");
const vm = @import("../vm.zig");
const gdb_root = @import("../gdb.zig");

pub const checkpoint_mod = @import("interpreter/checkpoint.zig");
pub const atomic_ops = @import("interpreter/atomic_ops.zig");
pub const numeric_ops = @import("interpreter/numeric_ops.zig");
const stack_bounds = @import("interpreter/stack_bounds.zig");

pub const Checkpoint = checkpoint_mod.Checkpoint;
pub const Relation = numeric_ops.Relation;
pub const FloatRelation = numeric_ops.FloatRelation;
pub const BinOp = numeric_ops.BinOp;
pub const UnOp = numeric_ops.UnOp;
pub const FloatBinOp = numeric_ops.FloatBinOp;
pub const FloatUnOp = numeric_ops.FloatUnOp;

const ValType = types.ValType;
const RefType = types.RefType;
const FuncType = types.FuncType;
const CompositeType = types.CompositeType;
const Value = types.Value;
const WasmError = errors.WasmError;
const Module = module.Module;
const Decoder = decoder.Decoder;
const Limits = module.Limits;

const Frame = vm.Frame;
const Stack = vm.Stack;
const FrameStack = vm.FrameStack;
const RuntimeControlFrame = vm.RuntimeControlFrame;
const Continuation = vm.Continuation;
const ExceptionInstance = vm.ExceptionInstance;

const Store = vm.Store;
const Instance = vm.Instance;
const FunctionInstance = vm.FunctionInstance;
const HostFn = vm.HostFn;
const ExternalValue = vm.ExternalValue;
const Waiter = vm.Waiter;
const MemoryInstance = vm.MemoryInstance;
const TableInstance = vm.TableInstance;
const requested_dispatch_strategy = if (@hasDecl(build_options, "dispatch_strategy")) build_options.dispatch_strategy else .direct_threaded;
const dispatch_strategy = if (builtin.mode == .debug) .switch_loop else requested_dispatch_strategy;
const threadYield = vm.threadYield;

const safeDivS = vm.safeDivS;
const safeDivU = vm.safeDivU;
const safeRemS = vm.safeRemS;
const safeRemU = vm.safeRemU;
const wasmMin = vm.wasmMin;
const wasmMax = vm.wasmMax;
const wasmNearest = vm.wasmNearest;
const wasmTruncS = vm.wasmTruncS;
const wasmTruncU = vm.wasmTruncU;
const wasmTruncSatS = vm.wasmTruncSatS;
const wasmTruncSatU = vm.wasmTruncSatU;
const buildJumpTable = vm.buildJumpTable;
const PAGE_SIZE = vm.PAGE_SIZE;
const MAX_CALL_STACK_DEPTH = vm.MAX_CALL_STACK_DEPTH;
const MAX_VM_NESTING_DEPTH = vm.MAX_VM_NESTING_DEPTH;
const defaultValue = vm.defaultValue;
const canonicalizeNaN32 = vm.canonicalizeNaN32;
const canonicalizeNaN64 = vm.canonicalizeNaN64;
pub threadlocal var active_interpreter: ?*Interpreter = null;

pub const Interpreter = struct {
    allocator: std.mem.Allocator,
    store: *Store,
    stack: Stack = .{},
    frame_stack: FrameStack = .{},
    control_frames: std.ArrayList(RuntimeControlFrame) = .empty,
    current_pc: usize = 0,
    is_suspended: bool = false,
    suspended_pc: usize = 0,
    suspended_code: []const u8 = &.{},
    suspended_jump_table: ?std.AutoHashMap(usize, usize) = null,
    suspended_results_len: usize = 0,
    suspended_epoch: u64 = 0,
    func_addr: u32 = 0,
    cached_func_addr: u32 = std.math.maxInt(u32),
    cached_func_idx: ?u32 = null,
    throw_on_resume: bool = false,
    last_error: ?WasmError = null,
    thread_id: i32 = 0,
    native_stack_base: usize = 0,
    parent_interpreter: ?*Interpreter = null,
    local_allocations: std.ArrayListUnmanaged(std.ArrayListUnmanaged(usize)) = .empty,

    pub const ExecutionContext = struct {
        interpreter: *Interpreter,
        decoder: *Decoder,
        jump_table: *std.AutoHashMap(usize, usize),
        results_len: *usize,
        hotness_counter: *u32,
    };

    pub noinline fn preExecuteCheck(self: *Interpreter, current_pc: usize) WasmError!void {
        try self.checkNativeStackHeadroom();
        self.store.safepoint_mgr.poll();
        self.current_pc = current_pc;
        self.store.metrics.incInstr();
        if (self.store.record_replay) |rr| {
            try rr.onInstruction(self);
        }
        if (comptime !build_options.wasm_freestanding_minimal) {
            if (self.gdbState()) |gdb| {
                if (gdb.needsInstructionHook()) {
                    gdb.handleInstructionHook(self, current_pc) catch {};
                }
            }
        }
        var current_fuel_store: ?*@import("store.zig").Store = self.store;
        while (current_fuel_store) |s| : (current_fuel_store = s.parent) {
            if (s.fuel) |*fuel| {
                if (fuel.* == 0) return error.OutOfFuel;
                fuel.* -= 1;
            }
        }
        var current_epoch_store: ?*@import("store.zig").Store = self.store;
        while (current_epoch_store) |s| : (current_epoch_store = s.parent) {
            if (s.epoch_ptr) |ptr| {
                if (ptr.* >= s.epoch_deadline) {
                    return error.EpochDeadlineExceeded;
                }
            }
        }
        if (self.frame_stack.frames.items.len > MAX_CALL_STACK_DEPTH) {
            return error.CallStackOverflow;
        }
    }

    pub const dispatch_table = initDispatchTable();

    fn initDispatchTable() [256]*const fn (ctx: *ExecutionContext) WasmError!void {
        @setEvalBranchQuota(100_000);
        var table: [256]*const fn (ctx: *ExecutionContext) WasmError!void = undefined;
        for (0..256) |i| {
            table[i] = struct {
                fn handle(ctx: *ExecutionContext) WasmError!void {
                    try ctx.interpreter.preExecuteCheck(ctx.decoder.pos - 1);
                    try ctx.interpreter.executeInstruction(
                        @intCast(i),
                        ctx.decoder,
                        ctx.jump_table,
                        ctx.results_len,
                        ctx.hotness_counter,
                    );

                    if (ctx.interpreter.control_frames.items.len == 0 or ctx.decoder.pos >= ctx.decoder.data.len) return;
                    const next_byte = try ctx.decoder.readByte();
                    return @call(.auto, Interpreter.dispatch_table[next_byte], .{ctx});
                }
            }.handle;
        }
        return table;
    }

    pub fn init(allocator: std.mem.Allocator, store: *Store, func_addr: u32) Interpreter {
        return .{
            .allocator = allocator,
            .store = store,
            .func_addr = func_addr,
        };
    }

    pub fn deinit(self: *Interpreter) void {
        if (active_interpreter == self) {
            active_interpreter = null;
        }
        if (self.store.gc_heap.collect_garbage_ctx == @as(?*anyopaque, self)) {
            self.store.gc_heap.collect_garbage_ctx = null;
            self.store.gc_heap.collect_garbage_fn = null;
        }
        for (self.control_frames.items) |*cf| {
            if (cf.caught_exception) |*exc| {
                exc.deinit(self.allocator);
            }
            if (cf.catch_clauses.len > 0) {
                self.allocator.free(cf.catch_clauses);
            }
        }
        self.stack.deinit(self.allocator);
        self.frame_stack.deinit(self.allocator);
        self.control_frames.deinit(self.allocator);
        for (self.local_allocations.items) |*list| {
            list.deinit(self.allocator);
        }
        self.local_allocations.deinit(self.allocator);
    }

    pub fn isNonEscaping(self: *const Interpreter, pc: usize) bool {
        const func = self.store.funcs.items[self.func_addr];
        const code = switch (func) {
            .wasm => |w| w.code,
            else => return false,
        };
        if (code.non_escaping_pcs) |pcs| {
            for (pcs) |non_esc_pc| {
                if (non_esc_pc == pc) return true;
            }
        }
        return false;
    }

    pub fn checkNativeStackHeadroom(self: *Interpreter) WasmError!void {
        const current_sp = @frameAddress();
        if (comptime builtin.os.tag == .windows) {
            const WinStack = struct {
                extern "kernel32" fn GetCurrentThreadStackLimits(low_limit: *usize, high_limit: *usize) callconv(.winapi) void;
            };
            var low_limit: usize = 0;
            var high_limit: usize = 0;
            WinStack.GetCurrentThreadStackLimits(&low_limit, &high_limit);
            if (low_limit != 0 and current_sp > low_limit) {
                if (current_sp - low_limit < stack_bounds.native_stack_reserve_bytes) {
                    return error.CallStackOverflow;
                }
                return;
            }
        }
        if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
            // POSIX parity with the Windows branch: measure against the
            // real bounds of the executing stack (the active continuation's
            // fiber stack, or the OS thread stack). not_applicable falls through.
            const cont_stack: ?[]const u8 = if (self.store.active_continuation) |cont| cont.stack_memory else null;
            switch (stack_bounds.posixHeadroomVerdict(current_sp, cont_stack)) {
                .overflow => return error.CallStackOverflow,
                .ok => return,
                .not_applicable => {},
            }
        }
        if (self.native_stack_base == 0) return;
        const used_stack = if (self.native_stack_base >= current_sp)
            self.native_stack_base - current_sp
        else
            current_sp - self.native_stack_base;
        const max_native_stack: usize = 2 * 1024 * 1024;
        if (used_stack > max_native_stack) {
            return error.CallStackOverflow;
        }
    }

    pub fn registerLocalAllocation(self: *Interpreter, id: usize) !void {
        const frame_depth = self.frame_stack.frames.items.len;
        if (frame_depth == 0) return;
        while (self.local_allocations.items.len < frame_depth) {
            try self.local_allocations.append(self.allocator, .empty);
        }
        try self.local_allocations.items[frame_depth - 1].append(self.allocator, id);
    }

    pub fn cleanLocalAllocations(self: *Interpreter, frame_depth: usize) void {
        if (frame_depth == 0) return;
        if (self.local_allocations.items.len >= frame_depth) {
            var list = &self.local_allocations.items[frame_depth - 1];
            for (list.items) |id| {
                self.store.gc_heap.freeLocalObject(id);
            }
            list.deinit(self.allocator);
            _ = self.local_allocations.orderedRemove(frame_depth - 1);
        }
    }

    pub const Checkpoint = checkpoint_mod.Checkpoint;

    pub inline fn createCheckpoint(self: *const Interpreter, allocator: std.mem.Allocator) !checkpoint_mod.Checkpoint {
        return checkpoint_mod.createCheckpoint(self, allocator);
    }

    pub inline fn rollback(self: *Interpreter, checkpoint: checkpoint_mod.Checkpoint) !void {
        return checkpoint_mod.rollback(self, checkpoint);
    }

    fn gdbState(self: *Interpreter) ?*gdb_root.GdbState {
        return if (self.store.gdb_state) |p| @as(*gdb_root.GdbState, @ptrCast(@alignCast(p))) else null;
    }

    /// Asks the debugger whether a memory access hits a software
    /// watchpoint, without stopping; the hit is reported after the
    /// access lands (reportWatchpointHit), so a write stop shows the
    /// client the stored value, not the value it replaced.
    pub inline fn watchpointHit(self: *Interpreter, is_write: bool, address: u64, size: usize) ?gdb_root.GdbState.WatchHit {
        if (comptime build_options.wasm_freestanding_minimal) return null;
        const gdb = self.gdbState() orelse return null;
        if (gdb.needsSoftwareWatchpointCheck()) return gdb.checkWatchpointHit(address, size, is_write);
        return null;
    }

    pub fn reportWatchpointHit(self: *Interpreter, hit: gdb_root.GdbState.WatchHit) void {
        const gdb = self.gdbState() orelse return;
        gdb.triggerWatchpointStop(self, self.current_pc, hit);
    }

    pub inline fn recordPgoBranch(self: *Interpreter, module_inst: *const Instance, wasm_pc: usize, taken_true: bool) void {
        const cb = self.store.pgo_branch_callback orelse return;
        const func_idx = self.resolveFuncIdx(module_inst) orelse return;
        cb(self.store, func_idx, @intCast(wasm_pc), taken_true);
    }

    fn resolveFuncIdx(self: *Interpreter, module_inst: *const Instance) ?u32 {
        if (self.cached_func_addr == self.func_addr) {
            return self.cached_func_idx;
        }
        const addrs = module_inst.func_addrs;
        var resolved: ?u32 = null;
        if (self.func_addr < addrs.len and addrs[self.func_addr] == self.func_addr) {
            resolved = self.func_addr;
        } else {
            for (addrs, 0..) |addr, idx| {
                if (addr == self.func_addr) {
                    resolved = @intCast(idx);
                    break;
                }
            }
        }
        self.cached_func_addr = self.func_addr;
        self.cached_func_idx = resolved;
        return resolved;
    }

    pub inline fn pushValue(self: *Interpreter, val: Value) !void {
        try self.stack.values.append(self.allocator, val);
    }

    pub inline fn popValue(self: *Interpreter) !Value {
        const floor: usize = if (self.control_frames.items.len > 0) self.control_frames.items[self.control_frames.items.len - 1].stack_size else 0;
        return self.stack.popAbove(floor);
    }

    pub inline fn getMemory(self: *Interpreter, mem_idx: u32) !*MemoryInstance {
        if (self.frame_stack.frames.items.len == 0) return error.CallStackOverflow;
        const current_frame = self.frame_stack.frames.items[self.frame_stack.frames.items.len - 1];
        if (mem_idx >= current_frame.module_instance.mem_addrs.len) return error.InvalidMemoryAccess;
        const mem_addr = current_frame.module_instance.mem_addrs[mem_idx];
        return &self.store.mems.items[mem_addr];
    }

    pub fn getInterpreterTagType(self: *Interpreter, tag_idx: u32) !FuncType {
        if (self.frame_stack.frames.items.len == 0) return error.CallStackOverflow;
        const current_frame = self.frame_stack.frames.items[self.frame_stack.frames.items.len - 1];
        const inst = current_frame.module_instance;
        if (tag_idx >= inst.tag_addrs.len) return error.ValidationError;
        const tag_addr = inst.tag_addrs[tag_idx];
        if (tag_addr >= self.store.tags.items.len) return error.ValidationError;
        const tag = self.store.tags.items[tag_addr];
        if (tag.type.type_idx >= inst.types.len) return error.ValidationError;
        return switch (inst.types[tag.type.type_idx].def) {
            .func => |f| f,
            else => return error.ValidationError,
        };
    }

    const MemAccess = struct {
        mem: *MemoryInstance,
        address: u64,
    };

    pub inline fn getMemAccess(self: *Interpreter, dec: anytype, base_val: Value) !MemAccess {
        // Spec memarg order: align, then the memory index when the 0x40
        // flag is set (multi-memory), then the offset.
        const align_val = try dec.readVarUint(u32);
        const mem_idx = if ((align_val & 0x40) != 0) try dec.readVarUint(u32) else 0;
        const offset = try dec.readVarUint(u64);
        const mem = try self.getMemory(mem_idx);

        const base_addr: u64 = if (mem.limits.is_64) blk: {
            if (base_val != .i64) return error.TypeMismatch;
            break :blk @bitCast(base_val.i64);
        } else blk: {
            if (base_val != .i32) return error.TypeMismatch;
            break :blk @as(u64, @as(u32, @bitCast(base_val.i32)));
        };

        const address = base_addr +% offset;
        if (address < base_addr) return error.MemoryOutOfBounds;

        return MemAccess{
            .mem = mem,
            .address = address,
        };
    }

    pub inline fn getAtomicAddr(mem: *MemoryInstance, addr: Value, offset: u64) !u64 {
        const base_addr: u64 = if (mem.limits.is_64) blk: {
            if (addr != .i64) return error.TypeMismatch;
            break :blk @bitCast(addr.i64);
        } else blk: {
            if (addr != .i32) return error.TypeMismatch;
            break :blk @as(u64, @as(u32, @bitCast(addr.i32)));
        };
        const address = base_addr +% offset;
        if (address < base_addr) return error.MemoryOutOfBounds;
        return address;
    }

    pub inline fn readMemory(self: *Interpreter, comptime T: type, mem: *MemoryInstance, address: u64) !T {
        const wp_hit = self.watchpointHit(false, address, @sizeOf(T));
        if (mem.data_race_detector) |dr| {
            if (std.math.cast(usize, address)) |addr_usize| {
                dr.checkAccess(std.Thread.getCurrentId(), addr_usize, @sizeOf(T), false, false, self.current_pc);
            }
        }
        mem.shared_state.rwlock.lockShared();
        defer mem.shared_state.rwlock.unlockShared();
        if (address > mem.data.len or @sizeOf(T) > mem.data.len - address) return error.MemoryOutOfBounds;
        const value = mem.bounds_checker.readUnaligned(T, address);
        if (wp_hit) |hit| self.reportWatchpointHit(hit);
        return value;
    }

    pub inline fn writeMemory(self: *Interpreter, comptime T: type, mem: *MemoryInstance, address: u64, value: T) !void {
        const wp_hit = self.watchpointHit(true, address, @sizeOf(T));
        if (mem.data_race_detector) |dr| {
            if (std.math.cast(usize, address)) |addr_usize| {
                dr.checkAccess(std.Thread.getCurrentId(), addr_usize, @sizeOf(T), true, false, self.current_pc);
            }
        }
        mem.shared_state.rwlock.lockShared();
        defer mem.shared_state.rwlock.unlockShared();
        if (address > mem.data.len or @sizeOf(T) > mem.data.len - address) return error.MemoryOutOfBounds;
        try mem.bounds_checker.writeUnaligned(T, address, value);
        mem.markMemoryWrite(@intCast(address), @sizeOf(T));
        if (wp_hit) |hit| self.reportWatchpointHit(hit);
    }

    pub inline fn readMemoryAtomic(self: *Interpreter, comptime T: type, mem: *MemoryInstance, address: u64) !T {
        return atomic_ops.readMemoryAtomic(self, T, mem, address);
    }

    pub inline fn writeMemoryAtomic(self: *Interpreter, comptime T: type, mem: *MemoryInstance, address: u64, value: T) !void {
        return atomic_ops.writeMemoryAtomic(self, T, mem, address, value);
    }

    pub inline fn rmwMemoryAtomic(self: *Interpreter, comptime T: type, comptime op: std.lang.AtomicRmwOp, mem: *MemoryInstance, address: u64, value: T) !T {
        return atomic_ops.rmwMemoryAtomic(self, T, op, mem, address, value);
    }

    pub inline fn cmpxchgMemoryAtomic(self: *Interpreter, comptime T: type, mem: *MemoryInstance, address: u64, expected: T, replacement: T) !T {
        return atomic_ops.cmpxchgMemoryAtomic(self, T, mem, address, expected, replacement);
    }

    pub inline fn rmwMemoryAtomicI32(self: *Interpreter, sub_op: u32, mem: *MemoryInstance, address: u64, val: i32) !i32 {
        return atomic_ops.rmwMemoryAtomicI32(self, sub_op, mem, address, val);
    }

    pub inline fn rmwMemoryAtomicI64(self: *Interpreter, sub_op: u32, mem: *MemoryInstance, address: u64, val: i64) !i64 {
        return atomic_ops.rmwMemoryAtomicI64(self, sub_op, mem, address, val);
    }

    pub inline fn cmpxchgMemoryAtomicI32(self: *Interpreter, sub_op: u32, mem: *MemoryInstance, address: u64, expected: i32, replacement: i32) !i32 {
        return atomic_ops.cmpxchgMemoryAtomicI32(self, sub_op, mem, address, expected, replacement);
    }

    pub inline fn cmpxchgMemoryAtomicI64(self: *Interpreter, sub_op: u32, mem: *MemoryInstance, address: u64, expected: i64, replacement: i64) !i64 {
        return atomic_ops.cmpxchgMemoryAtomicI64(self, sub_op, mem, address, expected, replacement);
    }

    pub inline fn waitMemory(self: *Interpreter, comptime T: type, mem: *MemoryInstance, address: u64, expected: T, timeout_ns: i64) !i32 {
        if (self.store.deadlock_detector) |dd| {
            try dd.recordWait(self.thread_id, address);
        }
        defer if (self.store.deadlock_detector) |dd| {
            dd.clearWait(self.thread_id);
        };
        if (self.store.scheduler) |sched_ptr| {
            const sched: *@import("scheduler.zig").DeterministicGuestThreadScheduler = @ptrCast(@alignCast(sched_ptr));
            sched.blockThread(self.thread_id, address);
        }
        return atomic_ops.waitMemory(mem, address, expected, timeout_ns);
    }

    pub inline fn notifyMemory(self: *Interpreter, mem: *MemoryInstance, address: u64, count: i32) !i32 {
        const woken = try atomic_ops.notifyMemory(mem, address, count);
        if (self.store.scheduler) |sched_ptr| {
            if (count > 0) {
                const sched: *@import("scheduler.zig").DeterministicGuestThreadScheduler = @ptrCast(@alignCast(sched_ptr));
                _ = sched.unblockAddress(address, @intCast(count));
            }
        }
        return woken;
    }

    pub inline fn compareI32(self: *Interpreter, rel: Relation) !void {
        return numeric_ops.compareI32(self, rel);
    }

    pub inline fn compareI64(self: *Interpreter, rel: Relation) !void {
        return numeric_ops.compareI64(self, rel);
    }

    pub inline fn compareF32(self: *Interpreter, rel: FloatRelation) !void {
        return numeric_ops.compareF32(self, rel);
    }

    pub inline fn compareF64(self: *Interpreter, rel: FloatRelation) !void {
        return numeric_ops.compareF64(self, rel);
    }

    pub inline fn binOpI32(self: *Interpreter, op: BinOp) !void {
        return numeric_ops.binOpI32(self, op);
    }

    pub inline fn binOpI64(self: *Interpreter, op: BinOp) !void {
        return numeric_ops.binOpI64(self, op);
    }

    pub inline fn unOpI32(self: *Interpreter, op: UnOp) !void {
        return numeric_ops.unOpI32(self, op);
    }

    pub inline fn unOpI64(self: *Interpreter, op: UnOp) !void {
        return numeric_ops.unOpI64(self, op);
    }

    pub inline fn canonizeF32(v: f32) f32 {
        return numeric_ops.canonizeF32(v);
    }

    pub inline fn canonizeF64(v: f64) f64 {
        return numeric_ops.canonizeF64(v);
    }

    pub inline fn binOpF32(self: *Interpreter, op: FloatBinOp) !void {
        return numeric_ops.binOpF32(self, op);
    }

    pub inline fn binOpF64(self: *Interpreter, op: FloatBinOp) !void {
        return numeric_ops.binOpF64(self, op);
    }

    pub inline fn unOpF32(self: *Interpreter, op: FloatUnOp) !void {
        return numeric_ops.unOpF32(self, op);
    }

    pub inline fn unOpF64(self: *Interpreter, op: FloatUnOp) !void {
        return numeric_ops.unOpF64(self, op);
    }

    pub fn run(self: *Interpreter, initial_code: []const u8, initial_jump_table: std.AutoHashMap(usize, usize), initial_results_len: usize) WasmError!void {
        const prev_active = active_interpreter;
        active_interpreter = self;
        defer active_interpreter = prev_active;

        const prev_parent = self.parent_interpreter;
        self.parent_interpreter = if (prev_active != self) prev_active else null;
        defer self.parent_interpreter = prev_parent;

        const prev_stack_base = self.native_stack_base;
        if (self.native_stack_base == 0) {
            self.native_stack_base = if (prev_active) |pa| (if (pa.native_stack_base != 0) pa.native_stack_base else @frameAddress()) else @frameAddress();
        }
        defer self.native_stack_base = prev_stack_base;

        var hotness_counter: u32 = 0;
        const osr_threshold: u32 = 50;
        _ = osr_threshold;
        const code = if (comptime !build_options.wasm_freestanding_minimal) blk: {
            if (self.gdbState()) |gdb| {
                if (gdb.getPatchedCode(self.func_addr)) |patched| break :blk patched;
            }
            break :blk initial_code;
        } else initial_code;
        var jump_table = initial_jump_table;
        var results_len = initial_results_len;
        self.store.safepoint_mgr.registerThread();
        defer self.store.safepoint_mgr.unregisterThread();

        // Hardware debug state arming for this thread (hw_arming.zig):
        // the interpreter entry pairs with the dispatcher entry so a
        // thread that only ever interprets still arms itself. The exit
        // defer is registered at function scope on purpose: a defer
        // inside a nested block would run at the end of that block,
        // disarming the thread again before any guest code executes.
        var hw_gdb: ?*gdb_root.GdbState = null;
        if (comptime !build_options.wasm_freestanding_minimal) hw_gdb = self.gdbState();
        if (hw_gdb) |gdb| gdb_root.hw_arming.enterExecution(gdb);
        defer if (hw_gdb) |gdb| gdb_root.hw_arming.exitExecution(gdb);

        // Protection-key access (Linux MPK / POR_EL0) for this host thread:
        // registering grants access to every store memory's key, and the
        // window restores each key's previous access state when the execute
        // ends — save/restore over ALL memories, never the old pairing that
        // granted only memory 0 and then sealed the thread absolutely
        // (which broke later host work on this thread, e.g. instantiation).
        self.store.grantMemoryKeyAccess();
        var sandbox_window = self.store.openMemoryKeyWindow();
        defer sandbox_window.close();

        if (self.store.record_replay) |rr| {
            rr.enterInterpreter(self);
        }
        defer {
            if (self.store.record_replay) |rr| {
                rr.exitInterpreter(self);
            }
        }

        const prev_gc_fn = self.store.gc_heap.collect_garbage_fn;
        const prev_gc_ctx = self.store.gc_heap.collect_garbage_ctx;
        self.store.gc_heap.collect_garbage_fn = struct {
            fn gc(ctx: ?*anyopaque) WasmError!void {
                const interp: *Interpreter = @ptrCast(@alignCast(ctx orelse return));
                try interp.collectGarbage();
            }
        }.gc;
        self.store.gc_heap.collect_garbage_ctx = self;
        defer {
            self.store.gc_heap.collect_garbage_fn = prev_gc_fn;
            self.store.gc_heap.collect_garbage_ctx = prev_gc_ctx;
        }

        var dec = Decoder.init(code);
        // Attach the module types of the frame being entered so a concrete
        // ref.null is born with its declared class, not a funcref tag.
        if (self.frame_stack.frames.items.len > 0) {
            const top_frame = self.frame_stack.frames.items[self.frame_stack.frames.items.len - 1];
            dec.module_types = top_frame.module_instance.types;
        }

        if (self.throw_on_resume) {
            self.throw_on_resume = false;
            self.is_suspended = false;
            try self.handleExceptionPropagation(&dec, jump_table);
        } else if (self.is_suspended) {
            dec.pos = self.suspended_pc;
            self.is_suspended = false;
        } else {
            try self.control_frames.append(self.allocator, .{
                .pc = std.math.maxInt(usize),
                .opcode = 0x02,
                .stack_size = 0,
                .arity = @intCast(results_len),
            });
        }

        defer {
            if (!self.is_suspended) {
                if (self.control_frames.items.len > 0) {
                    var popped = self.control_frames.pop().?;
                    if (popped.caught_exception) |*exc| {
                        exc.deinit(self.allocator);
                    }
                    if (popped.catch_clauses.len > 0) {
                        self.allocator.free(popped.catch_clauses);
                    }
                }
            }
        }

        const exec_res: WasmError!void = if (dec.pos < dec.data.len) blk: {
            if (comptime dispatch_strategy == .direct_threaded) {
                const next_byte = dec.readByte() catch |err| break :blk err;
                var ctx = ExecutionContext{
                    .interpreter = self,
                    .decoder = &dec,
                    .jump_table = &jump_table,
                    .results_len = &results_len,
                    .hotness_counter = &hotness_counter,
                };
                break :blk Interpreter.dispatch_table[next_byte](&ctx);
            } else {
                while (dec.pos < dec.data.len) {
                    const next_byte = dec.readByte() catch |err| break :blk err;
                    self.preExecuteCheck(dec.pos - 1) catch |err| break :blk err;
                    self.executeInstruction(next_byte, &dec, &jump_table, &results_len, &hotness_counter) catch |err| break :blk err;
                    if (self.control_frames.items.len == 0) break;
                }
                break :blk {};
            }
        } else {};

        exec_res catch |err| {
            if (err == error.Suspended or err == error.EpochDeadlineExceeded) {
                self.is_suspended = true;
                self.suspended_pc = dec.pos;
                self.suspended_code = dec.data;
                self.suspended_jump_table = jump_table;
                self.suspended_results_len = results_len;
                self.suspended_epoch = self.store.epoch;
            }
            return err;
        };
    }

    pub fn resumeExecution(self: *Interpreter) WasmError!void {
        return self.run(self.suspended_code, self.suspended_jump_table orelse return error.ValidationError, self.suspended_results_len);
    }

    pub fn executeInstruction(
        self: *Interpreter,
        byte: u8,
        dec_ptr: *Decoder,
        jump_table_ptr: *std.AutoHashMap(usize, usize),
        results_len_ptr: *usize,
        hotness_counter_ptr: *u32,
    ) WasmError!void {
        var effective_byte = byte;
        if (comptime !@import("build_options").wasm_freestanding_minimal) {
            if (byte == 0x00) {
                if (self.store.gdb_state) |opaque_gdb| {
                    const GdbState = @import("../gdb.zig").GdbState;
                    const gdb = @as(*GdbState, @ptrCast(@alignCast(opaque_gdb)));
                    const pc = dec_ptr.pos - 1;
                    if (gdb.resolvePatchedOpcode(self.func_addr, pc)) |orig| {
                        effective_byte = orig;
                    } else if (pc < dec_ptr.data.len and dec_ptr.data[pc] != 0x00) {
                        effective_byte = dec_ptr.data[pc];
                    }
                }
            }
        }
        return @import("instructions.zig").executeInstruction(
            self,
            effective_byte,
            dec_ptr,
            jump_table_ptr,
            results_len_ptr,
            hotness_counter_ptr,
        );
    }

    pub fn getBacktrace(self: *Interpreter, allocator: std.mem.Allocator) ![]usize {
        var pcs = std.ArrayList(usize).empty;
        errdefer pcs.deinit(allocator);
        try pcs.append(allocator, self.current_pc);
        var curr: ?*const Interpreter = self;
        while (curr) |interp| : (curr = interp.parent_interpreter) {
            var i: usize = interp.frame_stack.frames.items.len;
            while (i > 0) {
                i -= 1;
                try pcs.append(allocator, interp.frame_stack.frames.items[i].pc);
            }
        }
        return pcs.toOwnedSlice(allocator);
    }

    pub fn printBacktrace(
        self: *Interpreter,
        dwarf_ctx: if (@import("build_options").wasm_freestanding_minimal) ?*const anyopaque else ?*const @import("../dwarf.zig").DwarfContext,
    ) void {
        const allocator = @import("allocator.zig").getDefaultAllocator();
        const pcs = self.getBacktrace(allocator) catch return;
        defer allocator.free(pcs);
        std.debug.print("ZYGOS Backtrace:\n", .{});
        for (pcs, 0..) |pc, i| {
            if (comptime !@import("build_options").wasm_freestanding_minimal) {
                if (dwarf_ctx) |ctx| {
                    if (ctx.resolveSymbol(pc)) |info| {
                        std.debug.print("  #{d}: 0x{x} {s}:{d}\n", .{ i, pc, info.file, info.line });
                        continue;
                    }
                }
            }
            std.debug.print("  #{d}: 0x{x} (no debug info)\n", .{ i, pc });
        }
    }

    pub fn collectGarbage(self: *Interpreter) WasmError!void {
        self.store.safepoint_mgr.beginSafepoint(true);
        defer self.store.safepoint_mgr.endSafepoint();

        var roots = std.ArrayList(Value).empty;
        defer roots.deinit(self.allocator);

        var curr: ?*Interpreter = self;
        while (curr) |interp| : (curr = interp.parent_interpreter) {
            try roots.appendSlice(self.allocator, interp.stack.values.items);
            for (interp.frame_stack.frames.items) |frame| {
                try roots.appendSlice(self.allocator, frame.locals);
            }
        }

        // Store-held roots (globals, table elements, pinned JIT references):
        // a reference reachable only from the store is still live.
        try self.store.appendStoreRoots(&roots, self.allocator);

        // A collection fired while JIT frames are suspended below
        // also walks their roots (the published frame chain since
        // GC Phase 3.1, a single published frame before it); JIT
        // locals are not reachable from any interpreter frame.
        if (self.store.gc_heap.jit_frame_chain.len > 0) {
            try self.store.gc_heap.collectGarbageWithJitChain(roots.items, self.store.gc_heap.jit_frame_chain);
        } else if (self.store.gc_heap.jit_active_frame) |jit_frame| {
            try self.store.gc_heap.collectGarbageWithJitRoots(roots.items, &jit_frame);
        } else {
            try self.store.gc_heap.collectGarbage(roots.items);
        }
    }

    pub fn handleExceptionPropagation(self: *Interpreter, dec: *Decoder, jump_table: std.AutoHashMap(usize, usize)) WasmError!void {
        return @import("interpreter/eh.zig").handleExceptionPropagation(self, dec, jump_table);
    }
};
