//! instructions.zig — WebAssembly instruction dispatcher

const std = @import("std");
const types = @import("../types.zig");
const errors = @import("../errors.zig");
const decoder = @import("../decoder.zig");
const vm_module = @import("../vm.zig");

pub const control_mod = @import("instructions/control.zig");
pub const call_mod = @import("instructions/call.zig");
pub const variable_mod = @import("instructions/variable.zig");
pub const memory_mod = @import("instructions/memory.zig");
pub const numeric_mod = @import("instructions/numeric.zig");
pub const fx_mod = @import("instructions/fx.zig");
pub const simd_mod = @import("instructions/simd.zig");
pub const atomic_mod = @import("instructions/atomic.zig");
pub const misc_mod = @import("instructions/misc.zig");
pub const gc_mod = @import("instructions/gc.zig");

pub const executeControl = control_mod.executeControl;
pub const executeCall = call_mod.executeCall;
pub const executeVariable = variable_mod.executeVariable;
pub const executeMemory = memory_mod.executeMemory;
pub const executeNumeric = numeric_mod.executeNumeric;
pub const executeFx = fx_mod.executeFx;
pub const executeSimd = simd_mod.executeSimd;
pub const executeAtomic = atomic_mod.executeAtomic;
pub const executeMisc = misc_mod.executeMisc;
pub const executeGc = gc_mod.executeGc;
pub const checkCast = gc_mod.checkCast;

const Decoder = decoder.Decoder;
const Interpreter = vm_module.Interpreter;
const WasmError = errors.WasmError;

pub fn executeInstruction(
    self: *Interpreter,
    byte: u8,
    dec_ptr: *Decoder,
    jump_table_ptr: *std.AutoHashMap(usize, usize),
    results_len_ptr: *usize,
    hotness_counter_ptr: *u32,
) WasmError!void {
    @setEvalBranchQuota(100_000);
    const osr_threshold: u32 = 50;

    if (try executeControl(self, byte, dec_ptr, jump_table_ptr, hotness_counter_ptr, osr_threshold)) return;
    if (try executeCall(self, byte, dec_ptr, jump_table_ptr, results_len_ptr)) return;
    if (try executeVariable(self, byte, dec_ptr)) return;
    if (try executeMemory(self, byte, dec_ptr)) return;
    if (try executeNumeric(self, byte, dec_ptr)) return;
    if (try executeFx(self, byte, dec_ptr, jump_table_ptr)) return;
    if (try executeSimd(self, byte, dec_ptr)) return;
    if (try executeAtomic(self, byte, dec_ptr)) return;
    if (try executeMisc(self, byte, dec_ptr)) return;
    if (try executeGc(self, byte, dec_ptr, jump_table_ptr)) return;

    return error.UnreachableInstruction;
}
