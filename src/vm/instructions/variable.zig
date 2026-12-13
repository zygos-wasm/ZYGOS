//! variable.zig — Parametric and variable instructions (0x1A..0x1B, 0x20..0x24)

const std = @import("std");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const decoder_mod = @import("../../decoder.zig");
const vm_module = @import("../../vm.zig");
const helpers = @import("../helpers.zig");

const Value = types.Value;
const WasmError = errors.WasmError;
const Decoder = decoder_mod.Decoder;
const Interpreter = vm_module.Interpreter;

pub fn executeVariable(
    self: *Interpreter,
    byte: u8,
    dec: *Decoder,
) WasmError!bool {
    if (self.frame_stack.frames.items.len == 0) return error.CallStackOverflow;
    const current_frame = self.frame_stack.frames.items[self.frame_stack.frames.items.len - 1];

    switch (byte) {
        // Parametric instructions
        0x1A => { // drop
            _ = try self.popValue();
        },
        0x1B, 0x1C => { // select / select t
            if (byte == 0x1C) {
                const count = try dec.readVarUint(u32);
                if (count != 1) return error.ValidationError;
                _ = try dec.readValType();
            }
            const cond = try self.popValue();
            if (cond != .i32) return error.TypeMismatch;
            const val2 = try self.popValue();
            const val1 = try self.popValue();
            if (!val1.getType().isSubtypeOf(val2.getType()) and !val2.getType().isSubtypeOf(val1.getType())) return error.TypeMismatch;
            try self.pushValue(if (cond.i32 != 0) val1 else val2);
        },

        // Variables
        0x20 => { // local.get
            const local_idx = try dec.readVarUint(u32);
            if (local_idx >= current_frame.locals.len) return error.ValidationError;
            try self.pushValue(current_frame.locals[local_idx]);
        },
        0x21 => { // local.set
            const local_idx = try dec.readVarUint(u32);
            if (local_idx >= current_frame.locals.len) return error.ValidationError;
            const val = try self.popValue();
            current_frame.locals[local_idx] = val;
        },
        0x22 => { // local.tee
            const local_idx = try dec.readVarUint(u32);
            if (local_idx >= current_frame.locals.len) return error.ValidationError;
            const val = try self.popValue();
            try self.pushValue(val);
            current_frame.locals[local_idx] = val;
        },
        0x23 => { // global.get
            const global_idx = try dec.readVarUint(u32);
            if (global_idx >= current_frame.module_instance.global_addrs.len) return error.InvalidGlobalAccess;
            const global_addr = current_frame.module_instance.global_addrs[global_idx];
            const val = self.store.globals.items[global_addr].value;
            try self.pushValue(val);
        },
        0x24 => { // global.set
            const global_idx = try dec.readVarUint(u32);
            if (global_idx >= current_frame.module_instance.global_addrs.len) return error.InvalidGlobalAccess;
            const global_addr = current_frame.module_instance.global_addrs[global_idx];
            var global_inst = &self.store.globals.items[global_addr];
            if (!global_inst.mutable) return error.InvalidGlobalAccess;
            const val = try self.popValue();
            // Check against the global's DECLARED type, not the type of the
            // value it currently holds.
            if (!helpers.valueFitsDeclaredType(&self.store.gc_heap, val, global_inst.val_type, global_inst.ref_meta, global_inst.owner_types)) return error.TypeMismatch;
            global_inst.value = val;
        },

        else => return false,
    }

    return true;
}
