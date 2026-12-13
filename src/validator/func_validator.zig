//! func_validator.zig — Function body and instruction stream validator

const std = @import("std");
const types = @import("../types.zig");
const opcodes = @import("../opcodes.zig");
const errors = @import("../errors.zig");
const module = @import("../module.zig");
const decoder_mod = @import("../decoder.zig");
const val_types = @import("types.zig");
const opcodes_core = @import("opcodes_core.zig");
const opcodes_simd_atomic = @import("opcodes_simd_atomic.zig");
const opcodes_gc_misc = @import("opcodes_gc_misc.zig");

const ValType = types.ValType;
const Opcode = opcodes.Opcode;
const WasmError = errors.WasmError;
const ControlFrame = val_types.ControlFrame;
const Decoder = decoder_mod.Decoder;

pub fn isTopPolymorphic(val: anytype, type_stack: *const std.ArrayList(ValType), current_frame: anytype) bool {
    if (type_stack.items.len == current_frame.stack_size_at_start) {
        return current_frame.unreachable_state;
    }
    return val.peekMeta(type_stack.items.len - 1).is_poly;
}

pub fn popTypeEx(val: anytype, type_stack: *std.ArrayList(ValType), current_frame: anytype) WasmError!val_types.StackVal {
    if (type_stack.items.len == current_frame.stack_size_at_start) {
        if (current_frame.unreachable_state) {
            return .{ .val = .anyref, .meta = .{}, .is_poly = true };
        }
        return error.TypeMismatch;
    }
    const idx = type_stack.items.len - 1;
    const sm = val.peekMeta(idx);
    const popped = type_stack.pop() orelse return error.ValidationError;
    if (val.stack_meta.items.len > type_stack.items.len) {
        val.stack_meta.shrinkRetainingCapacity(type_stack.items.len);
    }
    return .{ .val = popped, .meta = sm.meta, .is_poly = sm.is_poly };
}

pub fn popExpectedEx(val: anytype, type_stack: *std.ArrayList(ValType), current_frame: anytype, expected: ValType, expected_meta: types.RefMeta) WasmError!void {
    const sv = try popTypeEx(val, type_stack, current_frame);
    if (sv.is_poly) return;
    if (!types.isValTypeSubtype(sv.val, sv.meta, expected, expected_meta, val.module.types, val.module.types)) {
        return error.TypeMismatch;
    }
}

pub fn popType(val: anytype, type_stack: *std.ArrayList(ValType), current_frame: anytype) WasmError!ValType {
    return (try popTypeEx(val, type_stack, current_frame)).val;
}

pub fn popExpected(val: anytype, type_stack: *std.ArrayList(ValType), current_frame: anytype, expected: ValType) WasmError!void {
    return popExpectedEx(val, type_stack, current_frame, expected, types.RefMeta.fromValType(expected));
}

pub fn validateFunction(val: anytype, func_idx: usize, code: module.FuncBody) WasmError!void {
    val.stack_meta = .empty;
    defer val.stack_meta.deinit(val.allocator);

    var locals_types = std.ArrayList(ValType).empty;
    defer locals_types.deinit(val.allocator);
    var locals_metas = std.ArrayList(types.RefMeta).empty;
    defer locals_metas.deinit(val.allocator);
    var init_flags = std.ArrayList(bool).empty;
    defer init_flags.deinit(val.allocator);
    var init_trail = std.ArrayList(u32).empty;
    defer init_trail.deinit(val.allocator);

    var imported_funcs: u32 = 0;
    for (val.module.imports) |imp| {
        if (imp.desc == .func) imported_funcs += 1;
    }

    const total_func_idx = @as(u32, @intCast(func_idx)) + imported_funcs;
    const func_type = try val.getFuncType(total_func_idx);

    try locals_types.appendSlice(val.allocator, func_type.params);
    for (func_type.params, 0..) |_, pi| {
        try locals_metas.append(val.allocator, func_type.paramMetaAt(pi));
        try init_flags.append(val.allocator, true);
    }

    var total_locals = func_type.params.len;
    for (code.locals) |loc| {
        if (loc.count > 10000) return error.ValidationError;
        const resolved_meta = types.RefMeta.resolve(loc.type, loc.ref_meta);
        if (resolved_meta.kind == .concrete and resolved_meta.type_idx >= val.module.types.len) {
            return error.ValidationError;
        }
        total_locals += loc.count;
        if (total_locals > 16384) return error.ValidationError;
        const defaultable = types.RefMeta.isDefaultable(loc.type, loc.ref_meta);
        var i: usize = 0;
        while (i < loc.count) : (i += 1) {
            try locals_types.append(val.allocator, loc.type);
            try locals_metas.append(val.allocator, resolved_meta);
            try init_flags.append(val.allocator, defaultable);
        }
    }

    var control_stack = std.ArrayList(ControlFrame).empty;
    defer control_stack.deinit(val.allocator);

    var type_stack = std.ArrayList(ValType).empty;
    defer type_stack.deinit(val.allocator);

    try control_stack.append(val.allocator, .{
        .opcode = Opcode.block,
        .start_types = func_type.params,
        .end_types = func_type.results,
        .start_metas = func_type.param_metas,
        .end_metas = func_type.result_metas,
        .stack_size_at_start = 0,
        .unreachable_state = false,
        .init_trail_start = 0,
    });

    var dec = Decoder.init(code.code);
    dec.module_types = val.module.types;

    var local_ctx = opcodes_core.LocalState{
        .metas = locals_metas.items,
        .init_flags = init_flags.items,
        .init_trail = &init_trail,
    };

    while (dec.pos < dec.data.len) {
        if (control_stack.items.len == 0) return error.ValidationError;
        const byte = try dec.readByte();
        if (try opcodes_core.validateCoreOpcodeEx(val, byte, &dec, &control_stack, &type_stack, &locals_types, &local_ctx)) {
            continue;
        }
        if (try opcodes_simd_atomic.validateSimdAtomicOpcode(val, byte, &dec, &control_stack, &type_stack)) {
            continue;
        }
        if (try opcodes_gc_misc.validateGcMiscOpcode(val, byte, &dec, &control_stack, &type_stack)) {
            continue;
        }
        return error.ValidationError;
    }

    if (control_stack.items.len != 0) {
        return error.ValidationError;
    }
}
