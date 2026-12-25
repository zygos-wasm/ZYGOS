const std = @import("std");

pub const ssa = @import("jit/ssa.zig");
pub const bce = @import("jit/bce.zig");
const jit_disp = @import("jit/dispatcher.zig");
pub const jitCallIndirectSlowPathHelper = jit_disp.jitCallIndirectSlowPathHelper;
pub const jitCallHostHelper = jit_disp.jitCallHostHelper;

pub threadlocal var current_dec_pc: u32 = 0;

pub const ir = @import("jit/ir.zig");
pub const ArrayList = ir.ArrayList;
pub const IrOperand = ir.IrOperand;
pub const IrOpcode = ir.IrOpcode;
pub const IrInstr = ir.IrInstr;
pub const BasicBlock = ir.BasicBlock;
pub const TryBlockMetadata = ir.TryBlockMetadata;
pub const ControlFlowGraph = ir.ControlFlowGraph;

pub const cfg_builder = @import("jit/cfg_builder.zig");
pub const buildCfg = cfg_builder.buildCfg;
pub const buildCfgWithOsr = cfg_builder.buildCfgWithOsr;

pub const instruction_selector = @import("jit/instruction_selector.zig");
pub const X64Reg = instruction_selector.X64Reg;
pub const Arm64Reg = instruction_selector.Arm64Reg;
pub const MachInstr = instruction_selector.MachInstr;
pub const MachInstrKind = instruction_selector.MachInstrKind;
pub const selectInstructionsX64 = instruction_selector.selectInstructionsX64;
pub const selectInstructionsArm64 = instruction_selector.selectInstructionsArm64;
pub const selectInstructionsRiscV64 = instruction_selector.selectInstructionsRiscV64;
pub const selectInstructionsLoongArch64 = instruction_selector.selectInstructionsLoongArch64;

pub const codegen_x64 = @import("jit/codegen_x86_64.zig");
pub const codegen_arm64 = @import("jit/codegen_arm64.zig");
pub const codegen_riscv64 = @import("jit/codegen_riscv64.zig");
pub const reg_alloc_module = @import("jit/reg_alloc.zig");
pub const unwind = @import("jit/unwind.zig");

pub const X64Encoder = codegen_x64.X64Encoder;
pub const Arm64Encoder = codegen_arm64.Arm64Encoder;
pub const RiscV64Encoder = codegen_arm64.RiscV64Encoder;
pub const LoongArch64MachEncoder = @import("jit/loongarch64/encoder.zig").LoongArch64MachEncoder;
pub const LinearScanAllocator = reg_alloc_module.LinearScanAllocator;
pub const GraphColoringAllocator = @import("jit/ssa/allocator.zig").GraphColoringAllocator;
pub const jit_tsan_check_access = @import("jit/runtime_helpers.zig").jit_tsan_check_access;
pub const triggerStackOverflow = jit_disp.triggerStackOverflow;

pub const isTrueLeafX64 = unwind.isTrueLeafX64;
pub const isTrueLeafArm64 = unwind.isTrueLeafArm64;
pub const emitPrologueX64 = unwind.emitPrologueX64;
pub const emitEpilogueX64 = unwind.emitEpilogueX64;
pub const jitContextStackOffset = unwind.jitContextStackOffset;
pub const emitPrologueArm64 = unwind.emitPrologueArm64;
pub const emitArm64ParamSave = unwind.emitArm64ParamSave;
pub const emitEpilogueArm64 = unwind.emitEpilogueArm64;
pub const emitPrologueRiscV64 = unwind.emitPrologueRiscV64;
pub const emitPrologueRiscV64WithSpills = unwind.emitPrologueRiscV64WithSpills;
pub const emitRiscV64ParamSave = unwind.emitRiscV64ParamSave;
pub const emitEpilogueRiscV64 = unwind.emitEpilogueRiscV64;
pub const emitPrologueLoongArch64 = unwind.emitPrologueLoongArch64;
pub const emitPrologueLoongArch64WithSpills = unwind.emitPrologueLoongArch64WithSpills;
pub const emitLoongArch64ParamSave = unwind.emitLoongArch64ParamSave;
pub const emitEpilogueLoongArch64 = unwind.emitEpilogueLoongArch64;
pub const UnwindRegistration = unwind.UnwindRegistration;

pub const glue_memory = @import("jit/glue/memory.zig");
pub const JitMemory = glue_memory.JitMemory;
pub const flushInstructionCache = glue_memory.flushInstructionCache;

pub const glue_dispatcher = @import("jit/glue/dispatcher_core.zig");
pub const JitCompiledFunc = glue_dispatcher.JitCompiledFunc;
pub const JitDispatcher = glue_dispatcher.JitDispatcher;
pub const HotnessProfiler = glue_dispatcher.HotnessProfiler;
pub const StackMap = glue_dispatcher.StackMap;
pub const DeoptKey = glue_dispatcher.DeoptKey;
pub const DeoptMetadata = glue_dispatcher.DeoptMetadata;
pub const freeDeoptMetadata = glue_dispatcher.freeDeoptMetadata;
pub const InlineCache = glue_dispatcher.InlineCache;

pub const glue_pipeline = @import("jit/glue/pipeline.zig");
pub const CallPatch = glue_pipeline.CallPatch;
pub const CompiledFunctionResult = glue_pipeline.CompiledFunctionResult;
pub const JitTier = glue_pipeline.JitTier;
pub const compileFunctionJit = glue_pipeline.compileFunctionJit;
pub const compileModuleJit = glue_pipeline.compileModuleJit;

pub const CpuContext = jit_disp.CpuContext;
pub const JitContext = jit_disp.JitContext;
pub const InlineCacheTarget = jit_disp.InlineCacheTarget;
pub const InlineCacheEntry = jit_disp.InlineCacheEntry;

pub const eliminateRedundantBoundsChecks = bce.eliminateRedundantBoundsChecks;
pub const JitCodeCacheGc = @import("jit/code_gc.zig").JitCodeCacheGc;

pub const osr = @import("jit/osr.zig");
pub const executeOsrTransition = osr.executeOsrTransition;
pub const executeDeoptTransition = osr.executeDeoptTransition;
pub const applyJitSprayingMitigation = osr.applyJitSprayingMitigation;

pub const glue_helpers = @import("jit/glue/helpers.zig");
pub const triggerDeopt = glue_helpers.triggerDeopt;
pub const jitDeoptInPlace = glue_helpers.jitDeoptInPlace;
pub const jitDeoptArm64 = glue_helpers.jitDeoptArm64;
pub const triggerEpochDeadline = glue_helpers.triggerEpochDeadline;
pub const triggerOobTrap = glue_helpers.triggerOobTrap;
pub const triggerDivZeroTrap = glue_helpers.triggerDivZeroTrap;
pub const triggerIntOverflowTrap = glue_helpers.triggerIntOverflowTrap;
pub const jit_v128_const = glue_helpers.jit_v128_const;
pub const jit_v128_load = glue_helpers.jit_v128_load;
pub const jit_i8x16_add = glue_helpers.jit_i8x16_add;
pub const jit_i32x4_add = glue_helpers.jit_i32x4_add;
pub const jit_i8x16_shuffle = glue_helpers.jit_i8x16_shuffle;
pub const jit_relaxed_dot_i8x16_i7x16_s = glue_helpers.jit_relaxed_dot_i8x16_i7x16_s;
pub const jit_dot_i16x8_s = glue_helpers.jit_dot_i16x8_s;
pub const jit_relaxed_dot_i8x16_i7x16_add_s = glue_helpers.jit_relaxed_dot_i8x16_i7x16_add_s;
pub const jit_v128_and = glue_helpers.jit_v128_and;
pub const jit_v128_or = glue_helpers.jit_v128_or;
pub const jit_v128_xor = glue_helpers.jit_v128_xor;
pub const jit_v128_not = glue_helpers.jit_v128_not;
pub const jit_wait32 = glue_helpers.jit_wait32;
pub const jit_notify = glue_helpers.jit_notify;
pub const jit_memory_copy = glue_helpers.jit_memory_copy;
pub const jit_memory_fill = glue_helpers.jit_memory_fill;
pub const inlineComponentCall = glue_helpers.inlineComponentCall;
pub const jit_throw_exception = glue_helpers.jit_throw_exception;
pub const jit_gc_struct_new = glue_helpers.jit_gc_struct_new;
pub const jit_gc_struct_new_many = glue_helpers.jit_gc_struct_new_many;
pub const jit_gc_struct_get = glue_helpers.jit_gc_struct_get;
pub const jit_gc_struct_set = glue_helpers.jit_gc_struct_set;
pub const jit_gc_array_new = glue_helpers.jit_gc_array_new;
pub const jit_gc_array_get = glue_helpers.jit_gc_array_get;
pub const jit_gc_array_set = glue_helpers.jit_gc_array_set;
pub const jit_gc_array_len = glue_helpers.jit_gc_array_len;
pub const jit_global_get = glue_helpers.jit_global_get;
pub const jit_global_set = glue_helpers.jit_global_set;
pub const jit_tls_base = glue_helpers.jit_tls_base;
pub const jit_ref_func = glue_helpers.jit_ref_func;
pub const jit_ref_as_non_null = glue_helpers.jit_ref_as_non_null;
pub const jit_gc_ref_test = glue_helpers.jit_gc_ref_test;
pub const jit_gc_ref_cast = glue_helpers.jit_gc_ref_cast;
pub const jitCallRefSlowPathHelper = jit_disp.jitCallRefSlowPathHelper;
pub const jitCallRefSlowPathHelperIc = jit_disp.jitCallRefSlowPathHelperIc;

test {
    _ = @import("jit/glue/tests.zig");
}
