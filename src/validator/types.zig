//! types.zig — Internal types for WebAssembly bytecode validation

const std = @import("std");
const types = @import("../types.zig");
const opcodes = @import("../opcodes.zig");
const errors = @import("../errors.zig");
const module = @import("../module.zig");

pub const ValType = types.ValType;
pub const RefType = types.RefType;
pub const RefMeta = types.RefMeta;
pub const Opcode = opcodes.Opcode;
pub const WasmError = errors.WasmError;
pub const Module = module.Module;

pub const StackMeta = struct {
    meta: RefMeta = .{},
    is_poly: bool = false,
};

pub const StackVal = struct {
    val: ValType,
    meta: RefMeta = .{},
    is_poly: bool = false,
};

pub const ControlFrame = struct {
    opcode: Opcode,
    start_types: []const ValType,
    end_types: []const ValType,
    start_metas: []const RefMeta = &.{},
    end_metas: []const RefMeta = &.{},
    end_meta0: ?RefMeta = null,
    stack_size_at_start: usize,
    unreachable_state: bool,
    poly_count: usize = 0,
    init_trail_start: usize = 0,

    pub fn startMetaAt(self: ControlFrame, i: usize) RefMeta {
        if (i < self.start_metas.len) return RefMeta.resolve(self.start_types[i], self.start_metas[i]);
        return RefMeta.fromValType(self.start_types[i]);
    }

    pub fn endMetaAt(self: ControlFrame, i: usize) RefMeta {
        if (i < self.end_metas.len) return RefMeta.resolve(self.end_types[i], self.end_metas[i]);
        if (i == 0) {
            if (self.end_meta0) |m| return RefMeta.resolve(self.end_types[0], m);
        }
        return RefMeta.fromValType(self.end_types[i]);
    }
};
