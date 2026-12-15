//! opcodes_gc_misc.zig — Validation of GC, WasmFX continuation, Reference and Misc opcodes

const std = @import("std");
const types = @import("../types.zig");
const errors = @import("../errors.zig");
const decoder_mod = @import("../decoder.zig");
const val_types = @import("types.zig");
const module_validator = @import("module_validator.zig");

const ValType = types.ValType;
const WasmError = errors.WasmError;
const ControlFrame = val_types.ControlFrame;
const Decoder = decoder_mod.Decoder;

pub fn validateGcMiscOpcode(
    val: anytype,
    byte: u8,
    dec: *Decoder,
    control_stack: *std.ArrayList(ControlFrame),
    type_stack: *std.ArrayList(ValType),
) WasmError!bool {
    const current_frame = &control_stack.items[control_stack.items.len - 1];

    switch (byte) {
        0xE0 => { // cont.new $ct
            const ct = try dec.readVarUint(u32);
            if (ct >= val.module.types.len) return error.ValidationError;
            _ = switch (val.module.types[ct].def) {
                .func => |f| f,
                else => return error.ValidationError,
            };
            try val.popExpected(type_stack, current_frame, .funcref);
            try type_stack.append(val.allocator, .contref);
        },
        0xE1 => { // cont.bind $ct $ct'
            const ct = try dec.readVarUint(u32);
            const ct_prime = try dec.readVarUint(u32);
            if (ct >= val.module.types.len or ct_prime >= val.module.types.len) return error.ValidationError;
            const sig = switch (val.module.types[ct].def) {
                .func => |f| f,
                else => return error.ValidationError,
            };
            const sig_prime = switch (val.module.types[ct_prime].def) {
                .func => |f| f,
                else => return error.ValidationError,
            };
            if (sig.results.len != sig_prime.results.len) return error.ValidationError;
            for (sig.results, sig_prime.results) |r1, r2| {
                if (r1 != r2) return error.ValidationError;
            }
            if (sig_prime.params.len > sig.params.len) return error.ValidationError;
            const bound_count = sig.params.len - sig_prime.params.len;
            for (sig_prime.params, sig.params[bound_count..]) |p1, p2| {
                if (p1 != p2) return error.ValidationError;
            }
            var idx: usize = bound_count;
            while (idx > 0) {
                idx -= 1;
                try val.popExpected(type_stack, current_frame, sig.params[idx]);
            }
            try val.popExpected(type_stack, current_frame, .contref);
            try type_stack.append(val.allocator, .contref);
        },
        0xE2 => { // suspend $t
            const t = try dec.readVarUint(u32);
            const tag_sig = try val.getTagType(t);
            var idx: usize = tag_sig.params.len;
            while (idx > 0) {
                idx -= 1;
                try val.popExpected(type_stack, current_frame, tag_sig.params[idx]);
            }
            try type_stack.appendSlice(val.allocator, tag_sig.results);
        },
        0xE3, 0xE4, 0xE5 => { // resume, resume_throw, resume_throw_ref
            const ct = try dec.readVarUint(u32);
            if (ct >= val.module.types.len) return error.ValidationError;
            const sig = switch (val.module.types[ct].def) {
                .func => |f| f,
                else => return error.ValidationError,
            };

            var tag_idx: ?u32 = null;
            if (byte == 0xE4) {
                tag_idx = try dec.readVarUint(u32);
            }

            const num_handlers = try dec.readVarUint(u32);
            var h_idx: u32 = 0;
            while (h_idx < num_handlers) : (h_idx += 1) {
                const kind = try dec.readByte();
                if (kind == 0x00) {
                    const handler_tag_idx = try dec.readVarUint(u32);
                    const label_depth = try dec.readVarUint(u32);
                    if (label_depth >= control_stack.items.len) return error.LabelDepthExceeded;
                    const target_frame = control_stack.items[control_stack.items.len - 1 - label_depth];
                    const expected_types = if (target_frame.opcode == .loop) target_frame.start_types else target_frame.end_types;
                    const tag_sig = try val.getTagType(handler_tag_idx);
                    if (expected_types.len != tag_sig.params.len + 1) return error.ValidationError;
                    for (tag_sig.params, expected_types[0..tag_sig.params.len]) |p1, p2| {
                        if (p1 != p2) return error.ValidationError;
                    }
                    if (expected_types[expected_types.len - 1] != .contref) return error.ValidationError;
                } else if (kind == 0x01) {
                    _ = try dec.readVarUint(u32);
                } else {
                    return error.ValidationError;
                }
            }

            try val.popExpected(type_stack, current_frame, .contref);

            var idx: usize = sig.params.len;
            while (idx > 0) {
                idx -= 1;
                try val.popExpected(type_stack, current_frame, sig.params[idx]);
            }

            if (tag_idx) |t_idx_val| {
                const tag_sig = try val.getTagType(t_idx_val);
                var t_idx: usize = tag_sig.params.len;
                while (t_idx > 0) {
                    t_idx -= 1;
                    try val.popExpected(type_stack, current_frame, tag_sig.params[t_idx]);
                }
            }

            try type_stack.appendSlice(val.allocator, sig.results);
        },
        0xE6 => { // switch $ct1 $t
            const ct = try dec.readVarUint(u32);
            const t = try dec.readVarUint(u32);
            if (ct >= val.module.types.len) return error.ValidationError;
            const cont_sig = switch (val.module.types[ct].def) {
                .func => |f| f,
                else => return error.ValidationError,
            };
            const tag_sig = try val.getTagType(t);
            if (cont_sig.params.len != tag_sig.params.len) return error.ValidationError;
            for (cont_sig.params, tag_sig.params) |cp, tp| {
                if (cp != tp) return error.ValidationError;
            }
            try val.popExpected(type_stack, current_frame, .contref);
            var idx: usize = tag_sig.params.len;
            while (idx > 0) {
                idx -= 1;
                try val.popExpected(type_stack, current_frame, tag_sig.params[idx]);
            }
            try type_stack.appendSlice(val.allocator, tag_sig.results);
        },
        0xD0 => { // ref.null
            const ex = try dec.readHeapTypeEx(true);
            if (ex.meta.kind == .concrete and ex.meta.type_idx >= val.module.types.len) return error.ValidationError;
            try val.pushTypeEx(type_stack, ex.rt.toValType(), ex.meta, false);
        },
        0xD1 => { // ref.is_null
            const sv = try val.popTypeEx(type_stack, current_frame);
            if (!sv.is_poly and !sv.val.isRef()) return error.TypeMismatch;
            try type_stack.append(val.allocator, .i32);
        },
        0xD2 => { // ref.func
            const ref_func_idx = try dec.readVarUint(u32);
            var total_funcs: u32 = 0;
            for (val.module.imports) |imp| {
                if (imp.desc == .func) total_funcs += 1;
            }
            total_funcs += @intCast(val.module.functions.len);
            if (ref_func_idx >= total_funcs) return error.ValidationError;
            if (!isFuncDeclared(val.module, ref_func_idx)) return error.ValidationError;
            const ft_idx = try val.getFuncTypeIdx(ref_func_idx);
            try val.pushTypeEx(type_stack, .funcref, .{ .nullable = false, .kind = .concrete, .type_idx = ft_idx }, false);
        },
        0xD3 => { // ref.eq
            try val.popExpected(type_stack, current_frame, .eqref);
            try val.popExpected(type_stack, current_frame, .eqref);
            try type_stack.append(val.allocator, .i32);
        },
        0xD4 => { // ref.as_non_null
            const sv = try val.popTypeEx(type_stack, current_frame);
            if (sv.is_poly) {
                try val.pushTypeEx(type_stack, .anyref, .{ .nullable = false, .kind = .abs_none }, true);
            } else {
                if (!sv.val.isRef()) return error.TypeMismatch;
                var m = types.RefMeta.resolve(sv.val, sv.meta);
                m.nullable = false;
                try val.pushTypeEx(type_stack, sv.val, m, false);
            }
        },
        0xD5 => { // br_on_null
            const label_depth = try dec.readVarUint(u32);
            if (label_depth >= control_stack.items.len) return error.LabelDepthExceeded;
            const target_frame = control_stack.items[control_stack.items.len - 1 - label_depth];
            const is_loop = (target_frame.opcode == .loop);
            const label_types = if (is_loop) target_frame.start_types else target_frame.end_types;

            const sv = try val.popTypeEx(type_stack, current_frame);
            if (!sv.is_poly and !sv.val.isRef()) return error.TypeMismatch;

            var i: usize = label_types.len;
            while (i > 0) {
                i -= 1;
                const exp_meta = if (is_loop) target_frame.startMetaAt(i) else target_frame.endMetaAt(i);
                try val.popExpectedEx(type_stack, current_frame, label_types[i], exp_meta);
            }
            for (label_types, 0..) |lt, li| {
                const lm = if (is_loop) target_frame.startMetaAt(li) else target_frame.endMetaAt(li);
                try val.pushTypeEx(type_stack, lt, lm, false);
            }

            if (sv.is_poly) {
                try val.pushTypeEx(type_stack, .anyref, .{ .nullable = false, .kind = .abs_none }, true);
            } else {
                var m = types.RefMeta.resolve(sv.val, sv.meta);
                m.nullable = false;
                try val.pushTypeEx(type_stack, sv.val, m, false);
            }
        },
        0xD6 => { // br_on_non_null
            const label_depth = try dec.readVarUint(u32);
            if (label_depth >= control_stack.items.len) return error.LabelDepthExceeded;
            const target_frame = control_stack.items[control_stack.items.len - 1 - label_depth];
            const is_loop = (target_frame.opcode == .loop);
            const label_types = if (is_loop) target_frame.start_types else target_frame.end_types;
            if (label_types.len == 0) return error.TypeMismatch;
            const last_idx = label_types.len - 1;
            const last_type = label_types[last_idx];
            if (!last_type.isRef()) return error.TypeMismatch;
            var pop_meta = if (is_loop) target_frame.startMetaAt(last_idx) else target_frame.endMetaAt(last_idx);
            pop_meta.nullable = true;

            try val.popExpectedEx(type_stack, current_frame, last_type, pop_meta);
            var i: usize = label_types.len - 1;
            while (i > 0) {
                i -= 1;
                const exp_meta = if (is_loop) target_frame.startMetaAt(i) else target_frame.endMetaAt(i);
                try val.popExpectedEx(type_stack, current_frame, label_types[i], exp_meta);
            }
            for (label_types[0 .. label_types.len - 1], 0..) |lt, li| {
                const lm = if (is_loop) target_frame.startMetaAt(li) else target_frame.endMetaAt(li);
                try val.pushTypeEx(type_stack, lt, lm, false);
            }
        },
        0xFC => {
            const sub_op = try dec.readVarUint(u32);
            switch (sub_op) {
                0...3 => { // i32.trunc_sat_f32/f64_s/u
                    const is_f32 = (sub_op == 0 or sub_op == 1);
                    try val.popExpected(type_stack, current_frame, if (is_f32) .f32 else .f64);
                    try type_stack.append(val.allocator, .i32);
                },
                4...7 => { // i64.trunc_sat_f32/f64_s/u
                    const is_f32 = (sub_op == 4 or sub_op == 5);
                    try val.popExpected(type_stack, current_frame, if (is_f32) .f32 else .f64);
                    try type_stack.append(val.allocator, .i64);
                },
                8 => { // memory.init segment
                    if (val.module.data_count == null) return error.MalformedSection;
                    const segment = try dec.readVarUint(u32);
                    const mem_idx = try dec.readVarUint(u32);
                    if (segment >= val.module.datas.len) return error.ValidationError;
                    const mem_type = try val.getMemoryType(mem_idx);
                    const is_64 = mem_type.limits.is_64;

                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, if (is_64) .i64 else .i32);
                },
                9 => { // data.drop segment
                    if (val.module.data_count == null) return error.MalformedSection;
                    const segment = try dec.readVarUint(u32);
                    if (segment >= val.module.datas.len) return error.ValidationError;
                },
                10 => { // memory.copy
                    const dest_mem = try dec.readVarUint(u32);
                    const src_mem = try dec.readVarUint(u32);
                    const dest_type = try val.getMemoryType(dest_mem);
                    const src_type = try val.getMemoryType(src_mem);
                    const dest_64 = dest_type.limits.is_64;
                    const src_64 = src_type.limits.is_64;

                    try val.popExpected(type_stack, current_frame, if (dest_64 and src_64) .i64 else .i32);
                    try val.popExpected(type_stack, current_frame, if (src_64) .i64 else .i32);
                    try val.popExpected(type_stack, current_frame, if (dest_64) .i64 else .i32);
                },
                11 => { // memory.fill
                    const mem_idx = try dec.readVarUint(u32);
                    const mem_type = try val.getMemoryType(mem_idx);
                    const is_64 = mem_type.limits.is_64;

                    try val.popExpected(type_stack, current_frame, if (is_64) .i64 else .i32);
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, if (is_64) .i64 else .i32);
                },
                12 => { // table.init element table
                    const element = try dec.readVarUint(u32);
                    const table = try dec.readVarUint(u32);
                    if (table >= module_validator.getTableCount(val.module)) return error.InvalidTableAccess;

                    if (element >= val.module.elements.len) return error.ValidationError;

                    const table_ref_type = try val.getTableRefType(table);
                    if (table_ref_type != val.module.elements[element].ref_type) return error.TypeMismatch;

                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .i32);
                },
                13 => { // elem.drop element
                    const element = try dec.readVarUint(u32);
                    if (element >= val.module.elements.len) return error.ValidationError;
                },
                14 => { // table.copy dest src
                    const dest = try dec.readVarUint(u32);
                    const src = try dec.readVarUint(u32);
                    const table_count = module_validator.getTableCount(val.module);
                    if (dest >= table_count or src >= table_count) return error.InvalidTableAccess;

                    const dest_ref_type = try val.getTableRefType(dest);
                    const src_ref_type = try val.getTableRefType(src);
                    if (dest_ref_type != src_ref_type) return error.TypeMismatch;

                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .i32);
                },
                15 => { // table.grow table
                    const table = try dec.readVarUint(u32);
                    if (table >= module_validator.getTableCount(val.module)) return error.InvalidTableAccess;

                    const ref_type = try val.getTableRefType(table);
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, ref_type.toValType());
                    try type_stack.append(val.allocator, .i32);
                },
                16 => { // table.size table
                    const table = try dec.readVarUint(u32);
                    if (table >= module_validator.getTableCount(val.module)) return error.InvalidTableAccess;

                    try type_stack.append(val.allocator, .i32);
                },
                17 => { // table.fill table
                    const table = try dec.readVarUint(u32);
                    if (table >= module_validator.getTableCount(val.module)) return error.InvalidTableAccess;

                    const ref_type = try val.getTableRefType(table);
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, ref_type.toValType());
                    try val.popExpected(type_stack, current_frame, .i32);
                },
                else => return error.ValidationError,
            }
        },
        0xFB => {
            const sub_op = try dec.readVarUint(u32);
            switch (sub_op) {
                0x00, 0x01 => { // struct.new, struct.new_default
                    const type_idx = try dec.readVarUint(u32);
                    if (type_idx >= val.module.types.len) return error.ValidationError;
                    const s_type = switch (val.module.types[type_idx].def) {
                        .struct_type => |s| s,
                        else => return error.ValidationError,
                    };
                    if (sub_op == 0x00) {
                        var i: usize = s_type.fields.len;
                        while (i > 0) {
                            i -= 1;
                            const field = s_type.fields[i];
                            const val_type = switch (field.storage) {
                                .i8, .i16 => .i32,
                                .val => |v| v,
                            };
                            try val.popExpectedEx(type_stack, current_frame, val_type, field.effectiveMeta());
                        }
                    }
                    try val.pushTypeEx(type_stack, .structref, .{ .nullable = false, .kind = .concrete, .type_idx = type_idx }, false);
                },
                0x02, 0x03, 0x04 => { // struct.get, struct.get_s, struct.get_u
                    const type_idx = try dec.readVarUint(u32);
                    const field_idx = try dec.readVarUint(u32);
                    if (type_idx >= val.module.types.len) return error.ValidationError;
                    const s_type = switch (val.module.types[type_idx].def) {
                        .struct_type => |s| s,
                        else => return error.ValidationError,
                    };
                    if (field_idx >= s_type.fields.len) return error.ValidationError;
                    try val.popExpected(type_stack, current_frame, .structref);
                    const field = s_type.fields[field_idx];
                    const val_type = switch (field.storage) {
                        .i8, .i16 => .i32,
                        .val => |v| v,
                    };
                    try val.pushTypeEx(type_stack, val_type, field.effectiveMeta(), false);
                },
                0x05 => { // struct.set
                    const type_idx = try dec.readVarUint(u32);
                    const field_idx = try dec.readVarUint(u32);
                    if (type_idx >= val.module.types.len) return error.ValidationError;
                    const s_type = switch (val.module.types[type_idx].def) {
                        .struct_type => |s| s,
                        else => return error.ValidationError,
                    };
                    if (field_idx >= s_type.fields.len) return error.ValidationError;
                    if (!s_type.fields[field_idx].mutable) return error.ValidationError;
                    const field = s_type.fields[field_idx];
                    const val_type = switch (field.storage) {
                        .i8, .i16 => .i32,
                        .val => |v| v,
                    };
                    try val.popExpectedEx(type_stack, current_frame, val_type, field.effectiveMeta());
                    try val.popExpected(type_stack, current_frame, .structref);
                },
                0x06, 0x07, 0x08, 0x10, 0x11, 0x12 => { // array.new, array.new_default, array.new_fixed
                    const type_idx = try dec.readVarUint(u32);
                    if (type_idx >= val.module.types.len) return error.ValidationError;
                    const a = switch (val.module.types[type_idx].def) {
                        .array => |ar| ar,
                        else => return error.ValidationError,
                    };
                    const val_type = switch (a.element.storage) {
                        .i8, .i16 => .i32,
                        .val => |v| v,
                    };
                    const elem_meta = a.element.effectiveMeta();
                    if (sub_op == 0x10 or sub_op == 0x06) {
                        try val.popExpected(type_stack, current_frame, .i32);
                        try val.popExpectedEx(type_stack, current_frame, val_type, elem_meta);
                    } else if (sub_op == 0x11 or sub_op == 0x07) {
                        try val.popExpected(type_stack, current_frame, .i32);
                    } else if (sub_op == 0x12 or sub_op == 0x08) {
                        const size = try dec.readVarUint(u32);
                        var i: usize = size;
                        while (i > 0) {
                            i -= 1;
                            try val.popExpectedEx(type_stack, current_frame, val_type, elem_meta);
                        }
                    }
                    try val.pushTypeEx(type_stack, .arrayref, .{ .nullable = false, .kind = .concrete, .type_idx = type_idx }, false);
                },
                0x09 => { // array.new_data
                    if (val.module.data_count == null) return error.MalformedSection;
                    const type_idx = try dec.readVarUint(u32);
                    const data_idx = try dec.readVarUint(u32);
                    if (type_idx >= val.module.types.len or data_idx >= val.module.datas.len) return error.ValidationError;
                    const a = switch (val.module.types[type_idx].def) {
                        .array => |ar| ar,
                        else => return error.ValidationError,
                    };
                    switch (a.element.storage) {
                        .i8, .i16 => {},
                        .val => |v| if (!v.isNumber()) return error.TypeMismatch,
                    }
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.pushTypeEx(type_stack, .arrayref, .{ .nullable = false, .kind = .concrete, .type_idx = type_idx }, false);
                },
                0x0A => { // array.new_elem
                    const type_idx = try dec.readVarUint(u32);
                    const elem_idx = try dec.readVarUint(u32);
                    if (type_idx >= val.module.types.len or elem_idx >= val.module.elements.len) return error.ValidationError;
                    const a = switch (val.module.types[type_idx].def) {
                        .array => |ar| ar,
                        else => return error.ValidationError,
                    };
                    switch (a.element.storage) {
                        .val => |v| if (!v.isRef()) return error.TypeMismatch,
                        else => return error.TypeMismatch,
                    }
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.pushTypeEx(type_stack, .arrayref, .{ .nullable = false, .kind = .concrete, .type_idx = type_idx }, false);
                },
                0x0B, 0x0C, 0x0D, 0x13, 0x14, 0x15 => { // array.get, array.get_s, array.get_u
                    const type_idx = try dec.readVarUint(u32);
                    if (type_idx >= val.module.types.len) return error.ValidationError;
                    const a = switch (val.module.types[type_idx].def) {
                        .array => |ar| ar,
                        else => return error.ValidationError,
                    };
                    const val_type = switch (a.element.storage) {
                        .i8, .i16 => .i32,
                        .val => |v| v,
                    };
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .arrayref);
                    try val.pushTypeEx(type_stack, val_type, a.element.effectiveMeta(), false);
                },
                0x0E, 0x16 => { // array.set
                    const type_idx = try dec.readVarUint(u32);
                    if (type_idx >= val.module.types.len) return error.ValidationError;
                    const a = switch (val.module.types[type_idx].def) {
                        .array => |ar| ar,
                        else => return error.ValidationError,
                    };
                    if (!a.element.mutable) return error.ValidationError;
                    const val_type = switch (a.element.storage) {
                        .i8, .i16 => .i32,
                        .val => |v| v,
                    };
                    try val.popExpectedEx(type_stack, current_frame, val_type, a.element.effectiveMeta());
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .arrayref);
                },
                0x0F, 0x17 => { // array.len
                    try val.popExpected(type_stack, current_frame, .arrayref);
                    try type_stack.append(val.allocator, .i32);
                },
                0x18 => { // array.fill
                    const type_idx = try dec.readVarUint(u32);
                    if (type_idx >= val.module.types.len) return error.ValidationError;
                    const a = switch (val.module.types[type_idx].def) {
                        .array => |ar| ar,
                        else => return error.ValidationError,
                    };
                    if (!a.element.mutable) return error.ValidationError;
                    const val_type = switch (a.element.storage) {
                        .i8, .i16 => .i32,
                        .val => |v| v,
                    };
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpectedEx(type_stack, current_frame, val_type, a.element.effectiveMeta());
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .arrayref);
                },
                0x19 => { // array.copy
                    const dst_type_idx = try dec.readVarUint(u32);
                    const src_type_idx = try dec.readVarUint(u32);
                    if (dst_type_idx >= val.module.types.len or src_type_idx >= val.module.types.len) return error.ValidationError;
                    const dst_arr = switch (val.module.types[dst_type_idx].def) {
                        .array => |ar| ar,
                        else => return error.ValidationError,
                    };
                    const src_arr = switch (val.module.types[src_type_idx].def) {
                        .array => |ar| ar,
                        else => return error.ValidationError,
                    };
                    if (!dst_arr.element.mutable) return error.ValidationError;
                    switch (dst_arr.element.storage) {
                        .i8 => if (src_arr.element.storage != .i8) return error.TypeMismatch,
                        .i16 => if (src_arr.element.storage != .i16) return error.TypeMismatch,
                        .val => |dt| {
                            if (src_arr.element.storage != .val) return error.TypeMismatch;
                            if (!types.isValTypeSubtype(src_arr.element.storage.val, src_arr.element.effectiveMeta(), dt, dst_arr.element.effectiveMeta(), val.module.types, val.module.types)) return error.TypeMismatch;
                        },
                    }
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .arrayref);
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .arrayref);
                },
                0x1A => { // array.init_data
                    if (val.module.data_count == null) return error.MalformedSection;
                    const type_idx = try dec.readVarUint(u32);
                    const data_idx = try dec.readVarUint(u32);
                    if (type_idx >= val.module.types.len or data_idx >= val.module.datas.len) return error.ValidationError;
                    const a = switch (val.module.types[type_idx].def) {
                        .array => |ar| ar,
                        else => return error.ValidationError,
                    };
                    if (!a.element.mutable) return error.ValidationError;
                    switch (a.element.storage) {
                        .i8, .i16 => {},
                        .val => |v| switch (v) {
                            .i32, .i64, .f32, .f64, .v128 => {},
                            else => return error.TypeMismatch,
                        },
                    }
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .arrayref);
                },
                0x1B => { // array.init_elem
                    const type_idx = try dec.readVarUint(u32);
                    const elem_idx = try dec.readVarUint(u32);
                    if (type_idx >= val.module.types.len or elem_idx >= val.module.elements.len) return error.ValidationError;
                    const a = switch (val.module.types[type_idx].def) {
                        .array => |ar| ar,
                        else => return error.ValidationError,
                    };
                    if (!a.element.mutable) return error.ValidationError;
                    switch (a.element.storage) {
                        .val => |v| if (!v.isRef()) return error.TypeMismatch,
                        else => return error.TypeMismatch,
                    }
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .i32);
                    try val.popExpected(type_stack, current_frame, .arrayref);
                },
                0x20, 0x21 => { // ref.test, ref.test null
                    switch (try readCastTarget(dec)) {
                        .concrete => |type_idx| {
                            if (type_idx >= val.module.types.len) return error.ValidationError;
                        },
                        .abstract_type => {},
                    }
                    if (!(current_frame.unreachable_state and type_stack.items.len == current_frame.stack_size_at_start)) {
                        const val_type = try val.popType(type_stack, current_frame);
                        if (!val_type.isRef()) return error.TypeMismatch;
                    }
                    try type_stack.append(val.allocator, .i32);
                },
                0x22, 0x23 => { // ref.cast, ref.cast null
                    const resolved_vt: types.ValType = switch (try readCastTarget(dec)) {
                        .concrete => |type_idx| blk: {
                            if (type_idx >= val.module.types.len) return error.ValidationError;
                            break :blk switch (val.module.types[type_idx].def) {
                                .struct_type => .structref,
                                .array => .arrayref,
                                .func => .funcref,
                            };
                        },
                        .abstract_type => |rt| rt.toValType(),
                    };
                    if (current_frame.unreachable_state and type_stack.items.len == current_frame.stack_size_at_start) {
                        try type_stack.append(val.allocator, resolved_vt);
                    } else {
                        const val_type = try val.popType(type_stack, current_frame);
                        if (!val_type.isRef()) return error.TypeMismatch;
                        try type_stack.append(val.allocator, resolved_vt);
                    }
                },
                0x24, 0x25 => { // br_on_cast, br_on_cast_fail
                    const cast_flags = try dec.readByte();
                    if (cast_flags > 3) return error.ValidationError;
                    const label_depth = try dec.readVarUint(u32);
                    if (label_depth >= control_stack.items.len) return error.LabelDepthExceeded;
                    _ = try dec.readVarInt(i32); // rt1 heap type
                    const rt2 = try dec.readVarInt(i32); // rt2 heap type
                    const target_frame = control_stack.items[control_stack.items.len - 1 - label_depth];
                    const label_types = if (target_frame.opcode == .loop) target_frame.start_types else target_frame.end_types;
                    if (label_types.len == 0) return error.TypeMismatch;

                    const rt2_vt: ValType = if (rt2 >= 0) blk: {
                        const tidx: usize = @intCast(rt2);
                        if (tidx >= val.module.types.len) return error.ValidationError;
                        break :blk switch (val.module.types[tidx].def) {
                            .func => .funcref,
                            .struct_type => .structref,
                            .array => .arrayref,
                        };
                    } else blk: {
                        const b: u8 = @intCast(@as(u32, @bitCast(rt2)) & 0x7F);
                        break :blk (types.RefType.fromByte(b) catch return error.ValidationError).toValType();
                    };

                    const sv = try val.popTypeEx(type_stack, current_frame);
                    if (!sv.is_poly and !sv.val.isRef()) return error.TypeMismatch;
                    var i: usize = label_types.len - 1;
                    while (i > 0) {
                        i -= 1;
                        const exp_meta = if (target_frame.opcode == .loop) target_frame.startMetaAt(i) else target_frame.endMetaAt(i);
                        try val.popExpectedEx(type_stack, current_frame, label_types[i], exp_meta);
                    }
                    for (label_types[0 .. label_types.len - 1], 0..) |lt, li| {
                        const lm = if (target_frame.opcode == .loop) target_frame.startMetaAt(li) else target_frame.endMetaAt(li);
                        try val.pushTypeEx(type_stack, lt, lm, false);
                    }
                    if (sv.is_poly) {
                        try val.pushTypeEx(type_stack, if (sub_op == 0x24) .anyref else rt2_vt, .{}, true);
                    } else {
                        try val.pushTypeEx(type_stack, if (sub_op == 0x24) sv.val else rt2_vt, if (sub_op == 0x24) sv.meta else .{}, false);
                    }
                },
                0x26 => { // any.convert_extern
                    try val.popExpected(type_stack, current_frame, .externref);
                    try type_stack.append(val.allocator, .anyref);
                },
                0x27 => { // extern.convert_any
                    try val.popExpected(type_stack, current_frame, .anyref);
                    try type_stack.append(val.allocator, .externref);
                },
                0x1C, 0x28 => { // ref.i31
                    try val.popExpected(type_stack, current_frame, .i32);
                    try type_stack.append(val.allocator, .i31ref);
                },
                0x1D, 0x1E, 0x29, 0x2A => { // i31.get_s, i31.get_u
                    try val.popExpected(type_stack, current_frame, .i31ref);
                    try type_stack.append(val.allocator, .i32);
                },
                else => return error.ValidationError,
            }
        },
        else => return false,
    }

    return true;
}

const CastTarget = union(enum) {
    concrete: u32,
    abstract_type: types.RefType,
};

/// Reads the heap type target of a ref.test or ref.cast instruction.
/// In the binary format a heap type is an s33: a non-negative value is
/// a concrete type index, and a negative value encodes an abstract
/// heap type in its low seven bits (the same normalization the
/// interpreter and the JIT apply in decodeCastHeapType). A negative
/// value below -0x40 cannot encode an abstract heap type, and an
/// abstract byte outside the known set is not a heap type at all.
fn readCastTarget(dec: *Decoder) WasmError!CastTarget {
    const ht = try dec.readVarInt(i32);
    if (ht >= 0) return .{ .concrete = @intCast(ht) };
    if (ht < -0x40) return error.ValidationError;
    const byte: u8 = @intCast(@as(u32, @bitCast(ht)) & 0x7F);
    const rt = types.RefType.fromByte(byte) catch return error.ValidationError;
    return .{ .abstract_type = rt };
}

fn constExprHasRefFunc(expr: []const u8, target_idx: u32) bool {
    const dec_mod = @import("../decoder.zig");
    var dec = dec_mod.Decoder.init(expr);
    while (dec.pos < dec.data.len) {
        const op = dec.readByte() catch return false;
        switch (op) {
            0x0B => return false,
            0x41, 0x42, 0x23 => _ = dec.readVarInt(i64) catch return false,
            0xD2 => {
                const idx = dec.readVarUint(u32) catch return false;
                if (idx == target_idx) return true;
            },
            0x43 => {
                if (dec.pos + 4 > dec.data.len) return false;
                dec.pos += 4;
            },
            0x44 => {
                if (dec.pos + 8 > dec.data.len) return false;
                dec.pos += 8;
            },
            0xD0 => {
                _ = dec.readVarInt(i64) catch return false;
            },
            0xFB => {
                const sub_op = dec.readVarUint(u32) catch return false;
                switch (sub_op) {
                    0x00, 0x01, 0x06, 0x07, 0x10, 0x11 => _ = dec.readVarUint(u32) catch return false,
                    0x08, 0x09, 0x0A, 0x12 => {
                        _ = dec.readVarUint(u32) catch return false;
                        _ = dec.readVarUint(u32) catch return false;
                    },
                    else => {},
                }
            },
            0xFD => {
                const op2 = dec.readVarUint(u32) catch return false;
                if (op2 == 0x0C) {
                    if (dec.pos + 16 > dec.data.len) return false;
                    dec.pos += 16;
                }
            },
            else => {},
        }
    }
    return false;
}

fn isFuncDeclared(mod: *const @import("../module.zig").Module, func_idx: u32) bool {
    for (mod.exports) |exp| {
        if (exp.desc == .func and exp.desc.func == func_idx) return true;
    }
    for (mod.globals) |g| {
        if (constExprHasRefFunc(g.init_expr, func_idx)) return true;
    }
    for (mod.elements) |el| {
        if (el.init_exprs.len > 0) {
            for (el.init_exprs) |expr| {
                if (constExprHasRefFunc(expr, func_idx)) return true;
            }
        } else {
            for (el.func_indices, 0..) |idx, i| {
                const is_n = i < el.is_null.len and el.is_null[i];
                if (!is_n and idx == func_idx) return true;
            }
        }
    }
    return false;
}
