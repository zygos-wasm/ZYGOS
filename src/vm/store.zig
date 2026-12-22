//! store.zig — WebAssembly runtime store and instance management facade

const std = @import("std");

pub const memory_store = @import("store/memory_store.zig");
pub const table_store = @import("store/table_store.zig");
pub const instance_store = @import("store/instance_store.zig");
pub const store_def = @import("store/store_def.zig");
pub const invoke_mod = @import("store/invoke.zig");
pub const linker_mod = @import("linker.zig");

// Memory and allocator exports
pub const QuotaAllocator = memory_store.QuotaAllocator;
pub const SpinRwLock = memory_store.SpinRwLock;
pub const Waiter = memory_store.Waiter;
pub const MemorySharedState = memory_store.MemorySharedState;
pub const MemoryInstance = memory_store.MemoryInstance;

// Table exports
pub const TableInstance = table_store.TableInstance;

// Instance and function exports
pub const HostFn = instance_store.HostFn;
pub const FunctionInstance = instance_store.FunctionInstance;
pub const GlobalInstance = instance_store.GlobalInstance;
pub const TagInstance = instance_store.TagInstance;
pub const ExternalValue = instance_store.ExternalValue;
pub const ExportInstance = instance_store.ExportInstance;
pub const Instance = instance_store.Instance;

// Constants and helpers
pub const PAGE_SIZE = instance_store.PAGE_SIZE;
pub const MAX_CALL_STACK_DEPTH = instance_store.MAX_CALL_STACK_DEPTH;
pub const MAX_VM_NESTING_DEPTH = instance_store.MAX_VM_NESTING_DEPTH;
pub const defaultValue = instance_store.defaultValue;
pub const cloneFuncType = instance_store.cloneFuncType;
pub const cloneCompositeType = instance_store.cloneCompositeType;
pub const cloneCompositeTypes = instance_store.cloneCompositeTypes;
pub const canonicalizeNaN32 = instance_store.canonicalizeNaN32;
pub const canonicalizeNaN64 = instance_store.canonicalizeNaN64;

// Store definition exports
pub const WasiHostContext = store_def.WasiHostContext;
pub const Metrics = store_def.Metrics;
pub const SafepointManager = store_def.SafepointManager;
pub const Store = store_def.Store;

// Linker and invocation exports
pub const Linker = linker_mod.Linker;
pub const createHostFunction = invoke_mod.createHostFunction;
pub const invokeFunction = invoke_mod.invokeFunction;
pub const invoke = invoke_mod.invoke;
pub const resumeExecution = invoke_mod.resumeExecution;
pub const isGuestTrapError = invoke_mod.isGuestTrapError;
pub const cleanupWasiOnTrap = invoke_mod.cleanupWasiOnTrap;
pub const instantiate = invoke_mod.instantiate;
pub const instantiateUnchecked = invoke_mod.instantiateUnchecked;

// Historical re-exports for backward compatibility
pub const vm_types = @import("../types.zig");
pub const Frame = vm_types.Frame;
pub const Stack = vm_types.Stack;
pub const FrameStack = vm_types.FrameStack;
pub const ExceptionInstance = @import("types.zig").ExceptionInstance;
pub const RuntimeControlFrame = vm_types.RuntimeControlFrame;

const continuation_mod = @import("continuation.zig");
pub const Continuation = continuation_mod.Continuation;
pub const fiberEntryPoint = continuation_mod.fiberEntryPoint;

const helpers = @import("helpers.zig");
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
pub const parseBlockSig = helpers.parseBlockSig;
pub const skipInstructionArgs = helpers.skipInstructionArgs;
pub const BlockSig = helpers.BlockSig;

pub const virtual_mem = @import("virtual_mem.zig");
pub const traps_windows = @import("traps_windows.zig");
pub const snapshot = @import("snapshot.zig");
pub const epoch = @import("epoch.zig");
pub const traps_mod = @import("traps.zig");
pub const Module = @import("../module.zig").Module;
