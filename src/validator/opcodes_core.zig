//! opcodes_core.zig — Validation of WebAssembly core opcodes (control, variable, memory, numeric)

const std = @import("std");
const types = @import("../types.zig");
const opcodes = @import("../opcodes.zig");
const errors = @import("../errors.zig");
const decoder_mod = @import("../decoder.zig");
const val_types = @import("types.zig");
const module_validator = @import("module_validator.zig");

const ValType = types.ValType;
const Opcode = opcodes.Opcode;
const WasmError = errors.WasmError;
const ControlFrame = val_types.ControlFrame;
const Decoder = decoder_mod.Decoder;

pub const MAX_CONTROL_DEPTH: usize = 1024;

pub const LocalState = struct {
    metas: []const types.RefMeta,
    init_flags: []bool,
    init_trail: *std.ArrayList(u32),
};

pub fn validateCoreOpcode(
    val: anytype,
    byte: u8,
    dec: *Decoder,
    control_stack: *std.ArrayList(ControlFrame),
    type_stack: *std.ArrayList(ValType),
    locals_types: *const std.ArrayList(ValType),
) WasmError!bool {
    var empty_trail = std.ArrayList(u32).empty;
    var dummy_state = LocalState{
        .metas = &.{},
        .init_flags = &.{},
        .init_trail = &empty_trail,
    };
    return validateCoreOpcodeEx(val, byte, dec, control_stack, type_stack, locals_types, &dummy_state);
}

const frame_helpers = @import("frame_helpers.zig");
const unwindLocalInits = frame_helpers.unwindLocalInits;
const pushFrameOutputs = frame_helpers.pushFrameOutputs;

pub fn validateCoreOpcodeEx(
    val: anytype,
    byte: u8,
    dec: *Decoder,
    control_stack: *std.ArrayList(ControlFrame),
    type_stack: *std.ArrayList(ValType),
    locals_types: *const std.ArrayList(ValType),
    local_ctx: *LocalState,
) WasmError!bool {
    const current_frame = &control_stack.items[control_stack.items.len - 1];

    switch (byte) {
        0x00 => { // unreachable
            val.shrinkStack(type_stack, current_frame.stack_size_at_start);
            current_frame.poly_count = 0;
            current_frame.unreachable_state = true;
        },
        0x01 => {}, // nop
        0x02, 0x03, 0x04, 0x06, 0x1F => { // block, loop, if, try, try_table
            if (control_stack.items.len >= MAX_CONTROL_DEPTH) {
                return error.ValidationError;
            }
            const op = if (byte == 0x1F) Opcode.try_table else @as(Opcode, @fromBackingInt(@intCast(byte)));
            const bt_ex = try module_validator.readBlockTypeEx(dec, val.module);
            const sig = bt_ex.sig;

            if (byte == 0x1F) {
                const catch_count = try dec.readVarUint(u32);
                var c_idx: u32 = 0;
                while (c_idx < catch_count) : (c_idx += 1) {
                    const kind = try dec.readByte();
                    var tag_params: []const ValType = &.{};
                    var tag_metas: []const types.RefMeta = &.{};
                    if (kind == 0x00 or kind == 0x01) {
                        const tag_idx = try dec.readVarUint(u32);
                        const tag_sig = try val.getTagType(tag_idx);
                        tag_params = tag_sig.params;
                        tag_metas = tag_sig.param_metas;
                    } else if (kind != 0x02 and kind != 0x03) {
                        return error.MalformedSection;
                    }
                    const label_depth = try dec.readVarUint(u32);
                    if (label_depth >= control_stack.items.len) return error.LabelDepthExceeded;
                    const target_frame = control_stack.items[control_stack.items.len - 1 - label_depth];
                    const is_loop = (target_frame.opcode == .loop);
                    const expected_types = if (is_loop) target_frame.start_types else target_frame.end_types;
                    const needs_exnref = (kind == 0x01 or kind == 0x03);
                    const expected_len = tag_params.len + @as(usize, if (needs_exnref) 1 else 0);
                    if (expected_types.len != expected_len) return error.TypeMismatch;
                    for (tag_params, 0..) |tp, ti| {
                        const tp_meta = if (ti < tag_metas.len) types.RefMeta.resolve(tp, tag_metas[ti]) else types.RefMeta.fromValType(tp);
                        const exp_meta = if (is_loop) target_frame.startMetaAt(ti) else target_frame.endMetaAt(ti);
                        if (!types.isValTypeSubtype(tp, tp_meta, expected_types[ti], exp_meta, val.module.types, val.module.types)) {
                            return error.TypeMismatch;
                        }
                    }
                    if (needs_exnref) {
                        const exn_meta = types.RefMeta{ .nullable = true, .kind = .abs_exn };
                        const exp_meta = if (is_loop) target_frame.startMetaAt(expected_len - 1) else target_frame.endMetaAt(expected_len - 1);
                        if (!types.isValTypeSubtype(.anyref, exn_meta, expected_types[expected_len - 1], exp_meta, val.module.types, val.module.types)) {
                            return error.TypeMismatch;
                        }
                    }
                }
            }

            if (op == .@"if") {
                try val.popExpected(type_stack, current_frame, .i32);
            }

            var i: usize = sig.params.len;
            while (i > 0) {
                i -= 1;
                try val.popExpectedEx(type_stack, current_frame, sig.params[i], sig.paramMetaAt(i));
            }

            try control_stack.append(val.allocator, .{
                .opcode = op,
                .start_types = sig.params,
                .end_types = sig.results,
                .start_metas = sig.param_metas,
                .end_metas = sig.result_metas,
                .end_meta0 = bt_ex.result_meta0,
                .stack_size_at_start = type_stack.items.len,
                .unreachable_state = false,
                .init_trail_start = local_ctx.init_trail.items.len,
            });

            try val.pushTypesWithMetas(type_stack, sig.params, sig.param_metas);
        },
        0x05 => { // else
            const popped = control_stack.pop() orelse return error.ValidationError;
            if (popped.opcode != .@"if") return error.ValidationError;
            unwindLocalInits(local_ctx, popped.init_trail_start);

            var i: usize = popped.end_types.len;
            while (i > 0) {
                i -= 1;
                try val.popExpectedEx(type_stack, &popped, popped.end_types[i], popped.endMetaAt(i));
            }
            if (type_stack.items.len != popped.stack_size_at_start) {
                return error.TypeMismatch;
            }

            try control_stack.append(val.allocator, .{
                .opcode = Opcode.@"else",
                .start_types = popped.start_types,
                .end_types = popped.end_types,
                .start_metas = popped.start_metas,
                .end_metas = popped.end_metas,
                .end_meta0 = popped.end_meta0,
                .stack_size_at_start = popped.stack_size_at_start,
                .unreachable_state = false,
                .init_trail_start = popped.init_trail_start,
            });

            try pushFrameOutputs(val, type_stack, popped, true);
        },
        0x07, 0x19 => { // catch, catch_all
            const popped = control_stack.pop() orelse return error.ValidationError;
            if (popped.opcode != .@"try" and popped.opcode != .@"catch" and popped.opcode != .catch_all) {
                return error.ValidationError;
            }

            var i: usize = popped.end_types.len;
            while (i > 0) {
                i -= 1;
                try val.popExpectedEx(type_stack, &popped, popped.end_types[i], popped.endMetaAt(i));
            }
            if (type_stack.items.len != popped.stack_size_at_start) {
                return error.TypeMismatch;
            }

            // The catch frame must carry the same start/end metas as the try
            // frame it replaces, or a concrete ref result loses its meta on
            // the way out of the frame.
            try control_stack.append(val.allocator, .{
                .opcode = if (byte == 0x07) .@"catch" else .catch_all,
                .start_types = popped.start_types,
                .end_types = popped.end_types,
                .start_metas = popped.start_metas,
                .end_metas = popped.end_metas,
                .end_meta0 = popped.end_meta0,
                .stack_size_at_start = popped.stack_size_at_start,
                .unreachable_state = false,
                .init_trail_start = popped.init_trail_start,
            });

            if (byte == 0x07) {
                const tag_idx = try dec.readVarUint(u32);
                const tag_sig = try val.getTagType(tag_idx);
                try val.pushTypesWithMetas(type_stack, tag_sig.params, tag_sig.param_metas);
            }
        },
        0x08 => { // throw
            const tag_idx = try dec.readVarUint(u32);
            const tag_sig = try val.getTagType(tag_idx);
            var i: usize = tag_sig.params.len;
            while (i > 0) {
                i -= 1;
                try val.popExpected(type_stack, current_frame, tag_sig.params[i]);
            }
            val.shrinkStack(type_stack, current_frame.stack_size_at_start);
            current_frame.poly_count = 0;
            current_frame.unreachable_state = true;
        },
        0x09 => { // rethrow
            const label_depth = try dec.readVarUint(u32);
            if (label_depth >= control_stack.items.len) return error.LabelDepthExceeded;
            const target_frame = control_stack.items[control_stack.items.len - 1 - label_depth];
            if (target_frame.opcode != .@"catch" and target_frame.opcode != .catch_all) {
                return error.ValidationError;
            }
            val.shrinkStack(type_stack, current_frame.stack_size_at_start);
            current_frame.poly_count = 0;
            current_frame.unreachable_state = true;
        },
        0x12 => { // return_call
            const func_idx = try dec.readVarUint(u32);
            const func_type = try val.getFuncType(func_idx);

            var i: usize = func_type.params.len;
            while (i > 0) {
                i -= 1;
                try val.popExpectedEx(type_stack, current_frame, func_type.params[i], func_type.paramMetaAt(i));
            }

            const root_frame = control_stack.items[0];
            if (func_type.results.len != root_frame.end_types.len) return error.TypeMismatch;
            for (func_type.results, 0..) |r1, ri| {
                if (!types.isValTypeSubtype(r1, func_type.resultMetaAt(ri), root_frame.end_types[ri], root_frame.endMetaAt(ri), val.module.types, val.module.types)) {
                    return error.TypeMismatch;
                }
            }

            val.shrinkStack(type_stack, current_frame.stack_size_at_start);
            current_frame.poly_count = 0;
            current_frame.unreachable_state = true;
        },
        0x13 => { // return_call_indirect
            const type_idx = try dec.readVarUint(u32);
            const table_idx = try dec.readVarUint(u32);

            if (table_idx >= module_validator.getTableCount(val.module)) return error.InvalidTableAccess;

            const table_ref_type = try val.getTableRefType(table_idx);
            if (table_ref_type != .funcref) return error.TypeMismatch;

            if (type_idx >= val.module.types.len) return error.ValidationError;
            const expected_type = switch (val.module.types[type_idx].def) {
                .func => |f| f,
                else => return error.ValidationError,
            };

            try val.popExpected(type_stack, current_frame, .i32);

            var i: usize = expected_type.params.len;
            while (i > 0) {
                i -= 1;
                try val.popExpectedEx(type_stack, current_frame, expected_type.params[i], expected_type.paramMetaAt(i));
            }

            const root_frame = control_stack.items[0];
            if (expected_type.results.len != root_frame.end_types.len) return error.TypeMismatch;
            for (expected_type.results, 0..) |r1, ri| {
                if (!types.isValTypeSubtype(r1, expected_type.resultMetaAt(ri), root_frame.end_types[ri], root_frame.endMetaAt(ri), val.module.types, val.module.types)) {
                    return error.TypeMismatch;
                }
            }

            val.shrinkStack(type_stack, current_frame.stack_size_at_start);
            current_frame.poly_count = 0;
            current_frame.unreachable_state = true;
        },
        0x14 => { // call_ref
            const type_idx = try dec.readVarUint(u32);
            if (type_idx >= val.module.types.len) return error.ValidationError;
            const expected_type = switch (val.module.types[type_idx].def) {
                .func => |f| f,
                else => return error.ValidationError,
            };

            try val.popExpectedEx(type_stack, current_frame, .funcref, .{ .nullable = true, .kind = .concrete, .type_idx = type_idx });

            var i: usize = expected_type.params.len;
            while (i > 0) {
                i -= 1;
                try val.popExpectedEx(type_stack, current_frame, expected_type.params[i], expected_type.paramMetaAt(i));
            }
            try val.pushTypesWithMetas(type_stack, expected_type.results, expected_type.result_metas);
        },
        0x15 => { // return_call_ref
            const type_idx = try dec.readVarUint(u32);
            if (type_idx >= val.module.types.len) return error.ValidationError;
            const expected_type = switch (val.module.types[type_idx].def) {
                .func => |f| f,
                else => return error.ValidationError,
            };

            try val.popExpectedEx(type_stack, current_frame, .funcref, .{ .nullable = true, .kind = .concrete, .type_idx = type_idx });

            var i: usize = expected_type.params.len;
            while (i > 0) {
                i -= 1;
                try val.popExpectedEx(type_stack, current_frame, expected_type.params[i], expected_type.paramMetaAt(i));
            }

            const root_frame = control_stack.items[0];
            if (expected_type.results.len != root_frame.end_types.len) return error.TypeMismatch;
            for (expected_type.results, 0..) |r1, ri| {
                if (!types.isValTypeSubtype(r1, expected_type.resultMetaAt(ri), root_frame.end_types[ri], root_frame.endMetaAt(ri), val.module.types, val.module.types)) {
                    return error.TypeMismatch;
                }
            }

            val.shrinkStack(type_stack, current_frame.stack_size_at_start);
            current_frame.poly_count = 0;
            current_frame.unreachable_state = true;
        },
        0x18 => { // delegate
            const label_depth = try dec.readVarUint(u32);
            const popped = control_stack.pop() orelse return error.ValidationError;
            if (popped.opcode != .@"try") return error.ValidationError;
            unwindLocalInits(local_ctx, popped.init_trail_start);

            if (label_depth >= control_stack.items.len) return error.LabelDepthExceeded;

            var i: usize = popped.end_types.len;
            while (i > 0) {
                i -= 1;
                try val.popExpectedEx(type_stack, &popped, popped.end_types[i], popped.endMetaAt(i));
            }
            if (type_stack.items.len != popped.stack_size_at_start) {
                return error.TypeMismatch;
            }

            try pushFrameOutputs(val, type_stack, popped, false);
        },
        0x0B => { // end
            const popped = control_stack.pop() orelse return error.ValidationError;
            unwindLocalInits(local_ctx, popped.init_trail_start);

            var i: usize = popped.end_types.len;
            while (i > 0) {
                i -= 1;
                try val.popExpectedEx(type_stack, &popped, popped.end_types[i], popped.endMetaAt(i));
            }
            if (type_stack.items.len != popped.stack_size_at_start) {
                return error.TypeMismatch;
            }

            if (popped.opcode == .@"if") {
                if (popped.start_types.len != popped.end_types.len) return error.TypeMismatch;
                for (popped.start_types, 0..) |st, si| {
                    if (!popped.startMetaAt(si).isEqual(st, popped.endMetaAt(si), popped.end_types[si])) {
                        return error.TypeMismatch;
                    }
                }
            }

            try pushFrameOutputs(val, type_stack, popped, false);
        },
        0x0C, 0x0D => { // br, br_if
            const label_depth = try dec.readVarUint(u32);
            if (label_depth >= control_stack.items.len) {
                return error.LabelDepthExceeded;
            }

            const target_frame = control_stack.items[control_stack.items.len - 1 - label_depth];
            const is_loop = (target_frame.opcode == .loop);
            const expected_types = if (is_loop) target_frame.start_types else target_frame.end_types;

            if (byte == 0x0D) {
                try val.popExpected(type_stack, current_frame, .i32);
            }

            var i: usize = expected_types.len;
            while (i > 0) {
                i -= 1;
                const exp_meta = if (is_loop) target_frame.startMetaAt(i) else target_frame.endMetaAt(i);
                try val.popExpectedEx(type_stack, current_frame, expected_types[i], exp_meta);
            }

            if (byte == 0x0C) {
                val.shrinkStack(type_stack, current_frame.stack_size_at_start);
                current_frame.poly_count = 0;
                current_frame.unreachable_state = true;
            } else {
                try pushFrameOutputs(val, type_stack, target_frame, is_loop);
            }
        },
        0x0E => { // br_table
            const count = try dec.readVarUint(u32);
            if (count > dec.data.len - dec.pos) return error.MalformedSection;

            const targets = try val.allocator.alloc(u32, count + 1);
            defer val.allocator.free(targets);

            var idx: usize = 0;
            while (idx < count) : (idx += 1) {
                targets[idx] = try dec.readVarUint(u32);
            }
            targets[count] = try dec.readVarUint(u32);

            try val.popExpected(type_stack, current_frame, .i32);

            if (targets[count] >= control_stack.items.len) return error.LabelDepthExceeded;
            const default_frame = control_stack.items[control_stack.items.len - 1 - targets[count]];
            const arity = if (default_frame.opcode == .loop) default_frame.start_types.len else default_frame.end_types.len;

            for (targets) |t| {
                if (t >= control_stack.items.len) return error.LabelDepthExceeded;
                const tf = control_stack.items[control_stack.items.len - 1 - t];
                const t_len = if (tf.opcode == .loop) tf.start_types.len else tf.end_types.len;
                if (t_len != arity) return error.TypeMismatch;
            }

            const popped_vals = try val.allocator.alloc(val_types.StackVal, arity);
            defer val.allocator.free(popped_vals);
            var pi: usize = arity;
            while (pi > 0) {
                pi -= 1;
                popped_vals[pi] = try val.popTypeEx(type_stack, current_frame);
            }

            for (targets) |t| {
                const tf = control_stack.items[control_stack.items.len - 1 - t];
                const is_loop = (tf.opcode == .loop);
                const expected_types = if (is_loop) tf.start_types else tf.end_types;
                for (expected_types, 0..) |et, ei| {
                    if (popped_vals[ei].is_poly) continue;
                    const em = if (is_loop) tf.startMetaAt(ei) else tf.endMetaAt(ei);
                    if (!types.isValTypeSubtype(popped_vals[ei].val, popped_vals[ei].meta, et, em, val.module.types, val.module.types)) {
                        return error.TypeMismatch;
                    }
                }
            }

            val.shrinkStack(type_stack, current_frame.stack_size_at_start);
            current_frame.poly_count = 0;
            current_frame.unreachable_state = true;
        },
        0x0F => { // return
            const root_frame = control_stack.items[0];
            var i: usize = root_frame.end_types.len;
            while (i > 0) {
                i -= 1;
                try val.popExpectedEx(type_stack, current_frame, root_frame.end_types[i], root_frame.endMetaAt(i));
            }
            val.shrinkStack(type_stack, current_frame.stack_size_at_start);
            current_frame.poly_count = 0;
            current_frame.unreachable_state = true;
        },
        0x10 => { // call
            const func_idx = try dec.readVarUint(u32);
            const func_type = try val.getFuncType(func_idx);

            var i: usize = func_type.params.len;
            while (i > 0) {
                i -= 1;
                try val.popExpectedEx(type_stack, current_frame, func_type.params[i], func_type.paramMetaAt(i));
            }
            try val.pushTypesWithMetas(type_stack, func_type.results, func_type.result_metas);
        },
        0x11 => { // call_indirect
            const type_idx = try dec.readVarUint(u32);
            const table_idx = try dec.readVarUint(u32);

            if (table_idx >= module_validator.getTableCount(val.module)) return error.InvalidTableAccess;

            const table_ref_type = try val.getTableRefType(table_idx);
            if (table_ref_type != .funcref) return error.TypeMismatch;

            if (type_idx >= val.module.types.len) return error.ValidationError;
            const expected_type = switch (val.module.types[type_idx].def) {
                .func => |f| f,
                else => return error.ValidationError,
            };

            try val.popExpected(type_stack, current_frame, .i32);

            var i: usize = expected_type.params.len;
            while (i > 0) {
                i -= 1;
                try val.popExpectedEx(type_stack, current_frame, expected_type.params[i], expected_type.paramMetaAt(i));
            }
            try val.pushTypesWithMetas(type_stack, expected_type.results, expected_type.result_metas);
        },
        0x1A => { // drop
            _ = try val.popTypeEx(type_stack, current_frame);
        },
        0x1B, 0x1C => { // select / select t
            if (byte == 0x1C) {
                const count = try dec.readVarUint(u32);
                if (count != 1) return error.ValidationError;
                const vx = try dec.readValTypeEx();
                if (vx.meta.kind == .concrete and vx.meta.type_idx >= val.module.types.len) return error.ValidationError;
                try val.popExpected(type_stack, current_frame, .i32);
                try val.popExpectedEx(type_stack, current_frame, vx.vt, vx.meta);
                try val.popExpectedEx(type_stack, current_frame, vx.vt, vx.meta);
                try val.pushTypeEx(type_stack, vx.vt, vx.meta, false);
            } else {
                try val.popExpected(type_stack, current_frame, .i32);
                const sv2 = try val.popTypeEx(type_stack, current_frame);
                const sv1 = try val.popTypeEx(type_stack, current_frame);

                if (sv1.is_poly and sv2.is_poly) {
                    try val.pushTypeEx(type_stack, .i32, .{}, true);
                } else if (sv1.is_poly) {
                    if (!sv2.val.isNumber()) return error.TypeMismatch;
                    try val.pushTypeEx(type_stack, sv2.val, sv2.meta, false);
                } else if (sv2.is_poly) {
                    if (!sv1.val.isNumber()) return error.TypeMismatch;
                    try val.pushTypeEx(type_stack, sv1.val, sv1.meta, false);
                } else {
                    if (sv1.val != sv2.val or !sv1.val.isNumber()) return error.TypeMismatch;
                    try val.pushTypeEx(type_stack, sv1.val, sv1.meta, false);
                }
            }
        },
        0x20 => { // local.get
            const local_idx = try dec.readVarUint(u32);
            if (local_idx >= locals_types.items.len) return error.ValidationError;
            if (local_idx < local_ctx.init_flags.len and !local_ctx.init_flags[local_idx]) {
                return error.ValidationError;
            }
            const meta = if (local_idx < local_ctx.metas.len) local_ctx.metas[local_idx] else types.RefMeta.fromValType(locals_types.items[local_idx]);
            try val.pushTypeEx(type_stack, locals_types.items[local_idx], meta, false);
        },
        0x21 => { // local.set
            const local_idx = try dec.readVarUint(u32);
            if (local_idx >= locals_types.items.len) return error.ValidationError;
            const meta = if (local_idx < local_ctx.metas.len) local_ctx.metas[local_idx] else types.RefMeta.fromValType(locals_types.items[local_idx]);
            try val.popExpectedEx(type_stack, current_frame, locals_types.items[local_idx], meta);
            if (local_idx < local_ctx.init_flags.len and !local_ctx.init_flags[local_idx]) {
                local_ctx.init_flags[local_idx] = true;
                try local_ctx.init_trail.append(val.allocator, local_idx);
            }
        },
        0x22 => { // local.tee
            const local_idx = try dec.readVarUint(u32);
            if (local_idx >= locals_types.items.len) return error.ValidationError;
            const meta = if (local_idx < local_ctx.metas.len) local_ctx.metas[local_idx] else types.RefMeta.fromValType(locals_types.items[local_idx]);
            try val.popExpectedEx(type_stack, current_frame, locals_types.items[local_idx], meta);
            if (local_idx < local_ctx.init_flags.len and !local_ctx.init_flags[local_idx]) {
                local_ctx.init_flags[local_idx] = true;
                try local_ctx.init_trail.append(val.allocator, local_idx);
            }
            try val.pushTypeEx(type_stack, locals_types.items[local_idx], meta, false);
        },
        0x23 => { // global.get
            const global_idx = try dec.readVarUint(u32);
            const global_type = try val.getGlobalType(global_idx);
            try val.pushTypeEx(type_stack, global_type.val_type, global_type.ref_meta, false);
        },
        0x24 => { // global.set
            const global_idx = try dec.readVarUint(u32);
            const global_type = try val.getGlobalType(global_idx);
            if (!global_type.mutable) return error.InvalidGlobalAccess;
            try val.popExpectedEx(type_stack, current_frame, global_type.val_type, global_type.ref_meta);
        },
        0x25 => { // table.get
            const table_idx = try dec.readVarUint(u32);
            if (table_idx >= module_validator.getTableCount(val.module)) return error.InvalidTableAccess;

            const table_ref_type = try val.getTableRefType(table_idx);
            const table_ref_meta = try val.getTableRefMeta(table_idx);
            try val.popExpected(type_stack, current_frame, .i32);
            try val.pushTypeEx(type_stack, table_ref_type.toValType(), table_ref_meta, false);
        },
        0x26 => { // table.set
            const table_idx = try dec.readVarUint(u32);
            if (table_idx >= module_validator.getTableCount(val.module)) return error.InvalidTableAccess;

            const table_ref_type = try val.getTableRefType(table_idx);
            const table_ref_meta = try val.getTableRefMeta(table_idx);
            try val.popExpectedEx(type_stack, current_frame, table_ref_type.toValType(), table_ref_meta);
            try val.popExpected(type_stack, current_frame, .i32);
        },
        0x28, 0x29, 0x2A, 0x2B, 0x2C, 0x2D, 0x2E, 0x2F, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35 => { // loads
            if (!val.hasMemory()) return error.InvalidMemoryAccess;
            const raw_align = try dec.readVarUint(u32);
            const mem_idx: u32 = if ((raw_align & 0x40) != 0) try dec.readVarUint(u32) else 0;
            const align_val = raw_align & ~@as(u32, 0x40);
            const offset_val = try dec.readVarUint(u64);

            const max_align: u32 = switch (byte) {
                0x2C, 0x2D, 0x30, 0x31 => 0,
                0x2E, 0x2F, 0x32, 0x33 => 1,
                0x28, 0x2A, 0x34, 0x35 => 2,
                0x29, 0x2B => 3,
                else => unreachable,
            };
            if (align_val > max_align) return error.ValidationError;

            const mem_type = try val.getMemoryType(mem_idx);
            if (!mem_type.limits.is_64 and offset_val > std.math.maxInt(u32)) return error.MalformedSection;
            try val.popExpected(type_stack, current_frame, if (mem_type.limits.is_64) .i64 else .i32);
            const ret_type: ValType = switch (byte) {
                0x28, 0x2C, 0x2D, 0x2E, 0x2F => .i32,
                0x29, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35 => .i64,
                0x2A => .f32,
                0x2B => .f64,
                else => unreachable,
            };
            try type_stack.append(val.allocator, ret_type);
        },
        0x36, 0x37, 0x38, 0x39, 0x3A, 0x3B, 0x3C, 0x3D, 0x3E => { // stores
            if (!val.hasMemory()) return error.InvalidMemoryAccess;
            const raw_align = try dec.readVarUint(u32);
            const mem_idx: u32 = if ((raw_align & 0x40) != 0) try dec.readVarUint(u32) else 0;
            const align_val = raw_align & ~@as(u32, 0x40);
            const offset_val = try dec.readVarUint(u64);

            const max_align: u32 = switch (byte) {
                0x3A, 0x3C => 0,
                0x3B, 0x3D => 1,
                0x36, 0x38, 0x3E => 2,
                0x37, 0x39 => 3,
                else => unreachable,
            };
            if (align_val > max_align) return error.ValidationError;

            const val_type: ValType = switch (byte) {
                0x36, 0x3A, 0x3B => .i32,
                0x37, 0x3C, 0x3D, 0x3E => .i64,
                0x38 => .f32,
                0x39 => .f64,
                else => unreachable,
            };
            try val.popExpected(type_stack, current_frame, val_type);
            const mem_type = try val.getMemoryType(mem_idx);
            if (!mem_type.limits.is_64 and offset_val > std.math.maxInt(u32)) return error.MalformedSection;
            try val.popExpected(type_stack, current_frame, if (mem_type.limits.is_64) .i64 else .i32);
        },
        0x3F => { // memory.size
            if (!val.hasMemory()) return error.InvalidMemoryAccess;
            const mem_idx = try dec.readVarUint(u32);
            const mem_type = try val.getMemoryType(mem_idx);
            try type_stack.append(val.allocator, if (mem_type.limits.is_64) .i64 else .i32);
        },
        0x40 => { // memory.grow
            if (!val.hasMemory()) return error.InvalidMemoryAccess;
            const mem_idx = try dec.readVarUint(u32);
            const mem_type = try val.getMemoryType(mem_idx);
            const addr_type: ValType = if (mem_type.limits.is_64) .i64 else .i32;
            try val.popExpected(type_stack, current_frame, addr_type);
            try type_stack.append(val.allocator, addr_type);
        },
        0x41 => { // i32.const
            _ = try dec.readVarInt(i32);
            try type_stack.append(val.allocator, .i32);
        },
        0x42 => { // i64.const
            _ = try dec.readVarInt(i64);
            try type_stack.append(val.allocator, .i64);
        },
        0x43 => { // f32.const
            _ = try dec.readBytes(4);
            try type_stack.append(val.allocator, .f32);
        },
        0x44 => { // f64.const
            _ = try dec.readBytes(8);
            try type_stack.append(val.allocator, .f64);
        },
        0x45 => { // i32.eqz
            try val.popExpected(type_stack, current_frame, .i32);
            try type_stack.append(val.allocator, .i32);
        },
        0x46...0x4F, 0x67...0x78 => { // i32 binops / unops
            if (byte >= 0x67 and byte <= 0x69) {
                try val.popExpected(type_stack, current_frame, .i32);
            } else {
                try val.popExpected(type_stack, current_frame, .i32);
                try val.popExpected(type_stack, current_frame, .i32);
            }
            try type_stack.append(val.allocator, .i32);
        },
        0x50 => { // i64.eqz
            try val.popExpected(type_stack, current_frame, .i64);
            try type_stack.append(val.allocator, .i32);
        },
        0x51...0x5A, 0x79...0x8A => { // i64 binops / unops / relops
            if (byte >= 0x79 and byte <= 0x7B) {
                try val.popExpected(type_stack, current_frame, .i64);
                try type_stack.append(val.allocator, .i64);
            } else if (byte >= 0x51 and byte <= 0x5A) {
                try val.popExpected(type_stack, current_frame, .i64);
                try val.popExpected(type_stack, current_frame, .i64);
                try type_stack.append(val.allocator, .i32);
            } else {
                try val.popExpected(type_stack, current_frame, .i64);
                try val.popExpected(type_stack, current_frame, .i64);
                try type_stack.append(val.allocator, .i64);
            }
        },
        0x5B...0x60, 0x8B...0x98 => { // f32 binops / unops / relops
            if (byte >= 0x8B and byte <= 0x91) {
                try val.popExpected(type_stack, current_frame, .f32);
                try type_stack.append(val.allocator, .f32);
            } else if (byte >= 0x5B and byte <= 0x60) {
                try val.popExpected(type_stack, current_frame, .f32);
                try val.popExpected(type_stack, current_frame, .f32);
                try type_stack.append(val.allocator, .i32);
            } else {
                try val.popExpected(type_stack, current_frame, .f32);
                try val.popExpected(type_stack, current_frame, .f32);
                try type_stack.append(val.allocator, .f32);
            }
        },
        0x61...0x66, 0x99...0xA6 => { // f64 binops / unops / relops
            if (byte >= 0x99 and byte <= 0x9F) {
                try val.popExpected(type_stack, current_frame, .f64);
                try type_stack.append(val.allocator, .f64);
            } else if (byte >= 0x61 and byte <= 0x66) {
                try val.popExpected(type_stack, current_frame, .f64);
                try val.popExpected(type_stack, current_frame, .f64);
                try type_stack.append(val.allocator, .i32);
            } else {
                try val.popExpected(type_stack, current_frame, .f64);
                try val.popExpected(type_stack, current_frame, .f64);
                try type_stack.append(val.allocator, .f64);
            }
        },
        0xA7 => { // i32.wrap.i64
            try val.popExpected(type_stack, current_frame, .i64);
            try type_stack.append(val.allocator, .i32);
        },
        0xA8, 0xA9, 0xAA, 0xAB => { // i32.trunc.f32/f64
            try val.popExpected(type_stack, current_frame, if (byte == 0xA8 or byte == 0xA9) .f32 else .f64);
            try type_stack.append(val.allocator, .i32);
        },
        0xAC, 0xAD => { // i64.extend.i32
            try val.popExpected(type_stack, current_frame, .i32);
            try type_stack.append(val.allocator, .i64);
        },
        0xAE, 0xAF, 0xB0, 0xB1 => { // i64.trunc.f32/f64
            try val.popExpected(type_stack, current_frame, if (byte == 0xAE or byte == 0xAF) .f32 else .f64);
            try type_stack.append(val.allocator, .i64);
        },
        0xB2, 0xB3, 0xB4, 0xB5 => { // f32.convert
            try val.popExpected(type_stack, current_frame, if (byte == 0xB2 or byte == 0xB3) .i32 else .i64);
            try type_stack.append(val.allocator, .f32);
        },
        0xB6 => { // f32.demote.f64
            try val.popExpected(type_stack, current_frame, .f64);
            try type_stack.append(val.allocator, .f32);
        },
        0xB7, 0xB8, 0xB9, 0xBA => { // f64.convert
            try val.popExpected(type_stack, current_frame, if (byte == 0xB7 or byte == 0xB8) .i32 else .i64);
            try type_stack.append(val.allocator, .f64);
        },
        0xBB => { // f64.promote.f32
            try val.popExpected(type_stack, current_frame, .f32);
            try type_stack.append(val.allocator, .f64);
        },
        0xBC => { // i32.reinterpret.f32
            try val.popExpected(type_stack, current_frame, .f32);
            try type_stack.append(val.allocator, .i32);
        },
        0xBD => { // i64.reinterpret.f64
            try val.popExpected(type_stack, current_frame, .f64);
            try type_stack.append(val.allocator, .i64);
        },
        0xBE => { // f32.reinterpret.i32
            try val.popExpected(type_stack, current_frame, .i32);
            try type_stack.append(val.allocator, .f32);
        },
        0xBF => { // f64.reinterpret.i64
            try val.popExpected(type_stack, current_frame, .i64);
            try type_stack.append(val.allocator, .f64);
        },
        0xC0, 0xC1 => { // i32.extend8_s, i32.extend16_s
            try val.popExpected(type_stack, current_frame, .i32);
            try type_stack.append(val.allocator, .i32);
        },
        0xC2, 0xC3, 0xC4 => { // i64.extend8_s, i64.extend16_s, i64.extend32_s
            try val.popExpected(type_stack, current_frame, .i64);
            try type_stack.append(val.allocator, .i64);
        },
        else => return false,
    }

    return true;
}
