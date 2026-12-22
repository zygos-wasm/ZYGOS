const std = @import("std");
const builtin = @import("builtin");

// 1. Types from vm/types.zig
pub const vm_types = @import("vm/types.zig");
pub const atomic_sync = @import("vm/atomic_sync.zig");
pub const Frame = vm_types.Frame;
pub const Stack = vm_types.Stack;
pub const FrameStack = vm_types.FrameStack;
pub const ExceptionInstance = vm_types.ExceptionInstance;
pub const RuntimeControlFrame = vm_types.RuntimeControlFrame;

// 2. Continuations from vm/continuation.zig
pub const continuation_mod = @import("vm/continuation.zig");
pub const Continuation = continuation_mod.Continuation;
pub const fiberEntryPoint = continuation_mod.fiberEntryPoint;

// 3. Helpers from vm/helpers.zig
pub const helpers = @import("vm/helpers.zig");
pub const safeDivS = helpers.safeDivS;
pub const safeDivU = helpers.safeDivU;
pub const safeRemS = helpers.safeRemS;
pub const safeRemU = helpers.safeRemU;
pub const wasmMin = helpers.wasmMin;
pub const wasmMax = helpers.wasmMax;
pub const wasmNearest = helpers.wasmNearest;
pub const wasmTruncS = helpers.wasmTruncS;
pub const wasmTruncU = helpers.wasmTruncU;
pub const wasmTruncSatS = helpers.wasmTruncSatS;
pub const wasmTruncSatU = helpers.wasmTruncSatU;
pub const buildJumpTable = helpers.buildJumpTable;
pub const evaluateConstExpr = helpers.evaluateConstExpr;
pub const evaluateConstExprWithVisited = helpers.evaluateConstExprWithVisited;
pub const parseBlockSig = helpers.parseBlockSig;
pub const skipInstructionArgs = helpers.skipInstructionArgs;
pub const BlockSig = helpers.BlockSig;

// 4. Interpreter from vm/interpreter.zig
pub const interpreter_mod = @import("vm/interpreter.zig");
pub const Interpreter = interpreter_mod.Interpreter;
pub const virtual_mem_cow = @import("vm/virtual_mem_cow.zig");
pub const w3c_2026 = @import("vm/w3c_2026.zig");

// 5. Scheduler from vm/scheduler.zig
pub const scheduler_mod = @import("vm/scheduler.zig");
pub const Scheduler = scheduler_mod.Scheduler;

// 6. Store and other core engine objects from vm/store.zig
pub const store_mod = @import("vm/store.zig");
pub const Metrics = store_mod.Metrics;
pub const QuotaAllocator = store_mod.QuotaAllocator;
pub const SpinRwLock = store_mod.SpinRwLock;
pub const Waiter = store_mod.Waiter;
pub const MemorySharedState = store_mod.MemorySharedState;
pub const MemoryInstance = store_mod.MemoryInstance;
pub const TableInstance = store_mod.TableInstance;
pub const GlobalInstance = store_mod.GlobalInstance;
pub const TagInstance = store_mod.TagInstance;
pub const ExternalValue = store_mod.ExternalValue;
pub const ExportInstance = store_mod.ExportInstance;
pub const Instance = store_mod.Instance;
pub const SafepointManager = store_mod.SafepointManager;
pub const Store = store_mod.Store;
pub const Linker = store_mod.Linker;
pub const HostFn = store_mod.HostFn;
pub const FunctionInstance = store_mod.FunctionInstance;
pub const Module = @import("module.zig").Module;
pub const invokeFunction = store_mod.invokeFunction;
pub const invoke = store_mod.invokeFunction;
pub const resumeExecution = store_mod.resumeExecution;
pub const isGuestTrapError = store_mod.isGuestTrapError;
pub const cleanupWasiOnTrap = store_mod.cleanupWasiOnTrap;
pub fn getActiveStore() ?*Store {
    const store_def = @import("vm/store/store_def.zig");
    return store_def.threadlocal_active_store;
}

pub fn setActiveStore(store: ?*Store) void {
    const store_def = @import("vm/store/store_def.zig");
    store_def.threadlocal_active_store = store;
}

pub const PAGE_SIZE = store_mod.PAGE_SIZE;
pub const MAX_CALL_STACK_DEPTH = store_mod.MAX_CALL_STACK_DEPTH;
pub const MAX_VM_NESTING_DEPTH = store_mod.MAX_VM_NESTING_DEPTH;

pub const defaultValue = store_mod.defaultValue;
pub const canonicalizeNaN32 = store_mod.canonicalizeNaN32;
pub const canonicalizeNaN64 = store_mod.canonicalizeNaN64;
pub const cloneFuncType = store_mod.cloneFuncType;
pub const cloneCompositeType = store_mod.cloneCompositeType;
pub const cloneCompositeTypes = store_mod.cloneCompositeTypes;
pub const FiberContext = continuation_mod.FiberContext;
pub const ContinuationState = continuation_mod.ContinuationState;

pub const instantiate = store_mod.instantiate;
pub const instantiateUnchecked = store_mod.instantiateUnchecked;
pub const createHostFunction = store_mod.createHostFunction;
pub const instantiateWithDataSegmentOffset = store_mod.instantiateWithDataSegmentOffset;

pub const threadYield = if (builtin.single_threaded or builtin.os.tag == .freestanding) struct {
    pub fn run() void {
        std.atomic.spinLoopHint();
    }
}.run else struct {
    pub fn run() void {
        std.Thread.yield() catch {};
    }
}.run;

// Re-exports of submodules for external modules
pub const virtual_mem = @import("vm/virtual_mem.zig");
pub const traps_windows = @import("vm/traps_windows.zig");
pub const snapshot = @import("vm/snapshot.zig");
pub const epoch = @import("vm/epoch.zig");
pub const traps_mod = @import("vm/traps.zig");
pub const traps = traps_mod;
pub const bounds_check = @import("vm/bounds_check.zig");
pub const BoundsChecker = bounds_check.BoundsChecker;
pub const barrier = @import("vm/barrier.zig");
pub const cpu = @import("vm/cpu.zig");
pub const allocator = @import("vm/allocator.zig");
pub const threads = @import("vm/threads.zig");
pub const deadlock = @import("vm/deadlock.zig");
pub const WaitForGraph = deadlock.WaitForGraph;
pub const DeterministicGuestThreadScheduler = scheduler_mod.DeterministicGuestThreadScheduler;
pub const record_replay = @import("vm/record_replay.zig");
pub const hardware_sandbox = @import("vm/hardware_sandbox.zig");
pub const HardwareSandbox = hardware_sandbox.HardwareSandbox;
pub const gpu_offload = @import("vm/gpu_offload.zig");
pub const live_migration = @import("vm/live_migration.zig");
pub const tenant_quota = @import("vm/tenant_quota.zig");
pub const TenantQuota = tenant_quota.TenantQuota;
pub const TenantLimits = tenant_quota.TenantLimits;
