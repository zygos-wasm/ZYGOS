//! const_expr.zig — Constant expression evaluation for WASM globals, segments, and WasmGC initializers

const std = @import("std");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const decoder = @import("../../decoder.zig");
const vm_module = @import("../../vm.zig");
const cross_boundary_feed = @import("../../gc/cross_boundary_feed.zig");

const Value = types.Value;
const WasmError = errors.WasmError;
const Decoder = decoder.Decoder;
const Store = vm_module.Store;
const Instance = vm_module.Instance;

pub const MAX_CONST_EXPR_ALLOC_ELEMENTS: usize = 65_536;
pub const MAX_CONST_EXPR_ALLOC_OBJECTS: usize = 4_096;

fn reserveConstExprAlloc(total_objects: *usize, total_elements: *usize, elem_count: usize) WasmError!void {
    if (total_objects.* >= MAX_CONST_EXPR_ALLOC_OBJECTS) return error.GcHeapExhausted;
    const next_elements = std.math.add(usize, total_elements.*, elem_count) catch return error.GcHeapExhausted;
    if (next_elements > MAX_CONST_EXPR_ALLOC_ELEMENTS) return error.GcHeapExhausted;
    total_objects.* += 1;
    total_elements.* = next_elements;
}

pub fn evaluateConstExpr(allocator: std.mem.Allocator, store: *Store, instance: *Instance, expr: []const u8) WasmError!Value {
    return evaluateConstExprWithVisited(allocator, store, instance, expr, &.{});
}

pub fn evaluateConstExprWithVisited(allocator: std.mem.Allocator, store: *Store, instance: *Instance, expr: []const u8, visited_globals: []const u32) WasmError!Value {
    var dec = Decoder.init(expr);
    // The decoder needs the module types so a concrete ref.null is born with
    // its declared class (structref/arrayref/funcref), not a funcref tag.
    dec.module_types = instance.types;
    var stack_buf: [64]Value = undefined;
    var stack_len: usize = 0;
    var alloc_objects: usize = 0;
    var alloc_elements: usize = 0;
    while (dec.pos < dec.data.len) {
        const byte = try dec.readByte();
        switch (byte) {
            0x41 => {
                const v = try dec.readVarInt(i32);
                if (stack_len >= stack_buf.len) return error.IntegerOverflow;
                stack_buf[stack_len] = Value{ .i32 = v };
                stack_len += 1;
            },
            0x42 => {
                const v = try dec.readVarInt(i64);
                if (stack_len >= stack_buf.len) return error.IntegerOverflow;
                stack_buf[stack_len] = Value{ .i64 = v };
                stack_len += 1;
            },
            0x43 => {
                if (dec.pos + 4 > dec.data.len) return error.UnexpectedEOF;
                const v = @as(f32, @bitCast(std.mem.readInt(u32, dec.data[dec.pos..][0..4], .little)));
                dec.pos += 4;
                if (stack_len >= stack_buf.len) return error.IntegerOverflow;
                stack_buf[stack_len] = Value{ .f32 = v };
                stack_len += 1;
            },
            0x44 => {
                if (dec.pos + 8 > dec.data.len) return error.UnexpectedEOF;
                const v = @as(f64, @bitCast(std.mem.readInt(u64, dec.data[dec.pos..][0..8], .little)));
                dec.pos += 8;
                if (stack_len >= stack_buf.len) return error.IntegerOverflow;
                stack_buf[stack_len] = Value{ .f64 = v };
                stack_len += 1;
            },
            0x23 => {
                const idx = try dec.readVarUint(u32);
                if (idx >= instance.global_addrs.len) return error.InvalidGlobalAccess;
                const global_addr = instance.global_addrs[idx];
                for (visited_globals) |vg| {
                    if (vg == global_addr) return error.CircularGlobalDependency;
                }
                if (global_addr >= store.globals.items.len) return error.InvalidGlobalAccess;
                if (stack_len >= stack_buf.len) return error.IntegerOverflow;
                stack_buf[stack_len] = store.globals.items[global_addr].value;
                stack_len += 1;
            },
            0xD0 => {
                const ref_type = try dec.readHeapType();
                const val_null = switch (ref_type) {
                    .funcref => Value{ .funcref = null },
                    .externref => Value{ .externref = null },
                    .anyref => Value{ .anyref = null },
                    .eqref => Value{ .eqref = null },
                    .i31ref => Value{ .i31ref = 0 },
                    .structref => Value{ .structref = null },
                    .arrayref => Value{ .arrayref = null },
                    .contref => Value{ .contref = null },
                };
                if (stack_len >= stack_buf.len) return error.IntegerOverflow;
                stack_buf[stack_len] = val_null;
                stack_len += 1;
            },
            0xD2 => {
                const func_idx = try dec.readVarUint(u32);
                if (func_idx >= instance.func_addrs.len) return error.ValidationError;
                const func_addr = instance.func_addrs[func_idx];
                if (stack_len >= stack_buf.len) return error.IntegerOverflow;
                stack_buf[stack_len] = Value{ .funcref = func_addr };
                stack_len += 1;
            },
            0xFB => {
                const sub_op = try dec.readVarUint(u32);
                switch (sub_op) {
                    0x00, 0x01 => {
                        const type_idx = try dec.readVarUint(u32);
                        if (type_idx >= instance.types.len) return error.ValidationError;
                        const s_type = switch (instance.types[type_idx].def) {
                            .struct_type => |s| s,
                            else => return error.TypeMismatch,
                        };
                        try reserveConstExprAlloc(&alloc_objects, &alloc_elements, s_type.fields.len);
                        const fields = try allocator.alloc(Value, s_type.fields.len);
                        defer allocator.free(fields);
                        if (sub_op == 0x00) {
                            if (stack_len < s_type.fields.len) return error.ValidationError;
                            var i: usize = s_type.fields.len;
                            while (i > 0) {
                                i -= 1;
                                stack_len -= 1;
                                const raw = stack_buf[stack_len];
                                fields[i] = switch (s_type.fields[i].storage) {
                                    .i8 => if (raw == .i32) .{ .i32 = raw.i32 & 0xFF } else raw,
                                    .i16 => if (raw == .i32) .{ .i32 = raw.i32 & 0xFFFF } else raw,
                                    .val => raw,
                                };
                            }
                        } else {
                            for (fields, 0..) |*f, idx| {
                                f.* = switch (s_type.fields[idx].storage) {
                                    .val => |vt| vm_module.defaultValue(vt),
                                    .i8, .i16 => .{ .i32 = 0 },
                                };
                            }
                        }
                        const obj_id = try store.gc_heap.allocStruct(type_idx, fields);
                        if (stack_len >= stack_buf.len) return error.IntegerOverflow;
                        stack_buf[stack_len] = Value{ .structref = @ptrFromInt(obj_id) };
                        stack_len += 1;
                    },
                    0x06, 0x07, 0x08 => {
                        const type_idx = try dec.readVarUint(u32);
                        if (type_idx >= instance.types.len) return error.ValidationError;
                        const a_type = switch (instance.types[type_idx].def) {
                            .array => |ar| ar,
                            else => return error.TypeMismatch,
                        };
                        const is_new = (sub_op == 0x06);
                        const is_default = (sub_op == 0x07);
                        if (is_new or is_default) {
                            if (stack_len < 1) return error.ValidationError;
                            stack_len -= 1;
                            const len_val = stack_buf[stack_len];
                            if (len_val != .i32) return error.TypeMismatch;
                            const len = @as(usize, @as(u32, @bitCast(len_val.i32)));
                            try reserveConstExprAlloc(&alloc_objects, &alloc_elements, len);
                            var init_val: Value = .{ .i32 = 0 };
                            if (is_new) {
                                if (stack_len < 1) return error.ValidationError;
                                stack_len -= 1;
                                const raw = stack_buf[stack_len];
                                init_val = switch (a_type.element.storage) {
                                    .i8 => if (raw == .i32) .{ .i32 = raw.i32 & 0xFF } else raw,
                                    .i16 => if (raw == .i32) .{ .i32 = raw.i32 & 0xFFFF } else raw,
                                    .val => raw,
                                };
                            } else {
                                init_val = switch (a_type.element.storage) {
                                    .val => |vt| vm_module.defaultValue(vt),
                                    .i8, .i16 => .{ .i32 = 0 },
                                };
                            }
                            const obj_id = try store.gc_heap.allocArray(type_idx, len, init_val);
                            if (stack_len >= stack_buf.len) return error.IntegerOverflow;
                            stack_buf[stack_len] = Value{ .arrayref = @ptrFromInt(obj_id) };
                            stack_len += 1;
                        } else {
                            const len = try dec.readVarUint(u32);
                            if (stack_len < len) return error.ValidationError;
                            try reserveConstExprAlloc(&alloc_objects, &alloc_elements, len);
                            const elements = try allocator.alloc(Value, len);
                            defer allocator.free(elements);
                            var i: usize = len;
                            while (i > 0) {
                                i -= 1;
                                stack_len -= 1;
                                const raw = stack_buf[stack_len];
                                elements[i] = switch (a_type.element.storage) {
                                    .i8 => if (raw == .i32) .{ .i32 = raw.i32 & 0xFF } else raw,
                                    .i16 => if (raw == .i32) .{ .i32 = raw.i32 & 0xFFFF } else raw,
                                    .val => raw,
                                };
                            }
                            const dummy: Value = if (len > 0) elements[0] else .{ .i32 = 0 };
                            const obj_id = try store.gc_heap.allocArray(type_idx, len, dummy);
                            if (len >= 1) {
                                const heap_elems = store.gc_heap.getArray(obj_id) catch return error.NullPointerDereference;
                                if (len > 1) @memcpy(heap_elems, elements);
                                for (heap_elems) |el| {
                                    if (store.gc_heap.getRefId(el)) |target_id| {
                                        store.gc_heap.writeBarrier(obj_id, target_id);
                                    }
                                }
                            }
                            if (stack_len >= stack_buf.len) return error.IntegerOverflow;
                            stack_buf[stack_len] = Value{ .arrayref = @ptrFromInt(obj_id) };
                            stack_len += 1;
                        }
                    },
                    0x1C, 0x28 => {
                        if (stack_len < 1) return error.ValidationError;
                        const v = stack_buf[stack_len - 1];
                        if (v != .i32) return error.TypeMismatch;
                        stack_buf[stack_len - 1] = Value{ .i31ref = @intCast(v.i32 & 0x7FFFFFFF) };
                    },
                    0x1A => {
                        if (stack_len < 1) return error.ValidationError;
                        const v = stack_buf[stack_len - 1];
                        // The interpreter's any.convert_extern, with
                        // the same cross-boundary release: one hold on
                        // the named object ends here.
                        if (v == .externref) {
                            if (v.externref) |ext_id| {
                                try store.gc_heap.releaseCrossBoundary(ext_id);
                            }
                        }
                        stack_buf[stack_len - 1] = switch (v) {
                            .externref => |e| if (e) |id| Value{ .anyref = @ptrFromInt(@as(usize, id) +% 1) } else Value{ .anyref = null },
                            else => v,
                        };
                    },
                    0x1B => {
                        if (stack_len < 1) return error.ValidationError;
                        const v = stack_buf[stack_len - 1];
                        stack_buf[stack_len - 1] = switch (v) {
                            .anyref => |r| if (r) |ptr| Value{ .externref = @intCast(@intFromPtr(ptr) -% 1) } else Value{ .externref = null },
                            .eqref, .structref, .arrayref => |r| if (r) |ptr| Value{ .externref = @intCast(@intFromPtr(ptr)) } else Value{ .externref = null },
                            .i31ref => |i| Value{ .externref = @as(u32, i) },
                            else => v,
                        };
                        // The interpreter's extern.convert_any, with
                        // the same cross-boundary registration: a heap
                        // object named by the resulting externref
                        // enters the cycle graph.
                        if (stack_buf[stack_len - 1] == .externref) {
                            if (stack_buf[stack_len - 1].externref) |ext_id| {
                                try cross_boundary_feed.registerConvertedObject(&store.gc_heap, ext_id);
                            }
                        }
                    },
                    else => return error.ValidationError,
                }
            },
            0xFD => {
                const sub_op = try dec.readVarUint(u32);
                if (sub_op != 12) return error.ValidationError;
                if (dec.pos + 16 > dec.data.len) return error.UnexpectedEOF;
                const bytes = dec.data[dec.pos .. dec.pos + 16];
                dec.pos += 16;
                if (stack_len >= stack_buf.len) return error.IntegerOverflow;
                stack_buf[stack_len] = Value{ .v128 = std.mem.readInt(u128, bytes[0..16], .little) };
                stack_len += 1;
            },
            0x6A => {
                if (stack_len < 2) return error.ValidationError;
                const b = stack_buf[stack_len - 1];
                const a = stack_buf[stack_len - 2];
                if (a != .i32 or b != .i32) return error.ValidationError;
                stack_buf[stack_len - 2] = Value{ .i32 = a.i32 +% b.i32 };
                stack_len -= 1;
            },
            0x6B => {
                if (stack_len < 2) return error.ValidationError;
                const b = stack_buf[stack_len - 1];
                const a = stack_buf[stack_len - 2];
                if (a != .i32 or b != .i32) return error.ValidationError;
                stack_buf[stack_len - 2] = Value{ .i32 = a.i32 -% b.i32 };
                stack_len -= 1;
            },
            0x6C => {
                if (stack_len < 2) return error.ValidationError;
                const b = stack_buf[stack_len - 1];
                const a = stack_buf[stack_len - 2];
                if (a != .i32 or b != .i32) return error.ValidationError;
                stack_buf[stack_len - 2] = Value{ .i32 = a.i32 *% b.i32 };
                stack_len -= 1;
            },
            0x7C => {
                if (stack_len < 2) return error.ValidationError;
                const b = stack_buf[stack_len - 1];
                const a = stack_buf[stack_len - 2];
                if (a != .i64 or b != .i64) return error.ValidationError;
                stack_buf[stack_len - 2] = Value{ .i64 = a.i64 +% b.i64 };
                stack_len -= 1;
            },
            0x7D => {
                if (stack_len < 2) return error.ValidationError;
                const b = stack_buf[stack_len - 1];
                const a = stack_buf[stack_len - 2];
                if (a != .i64 or b != .i64) return error.ValidationError;
                stack_buf[stack_len - 2] = Value{ .i64 = a.i64 -% b.i64 };
                stack_len -= 1;
            },
            0x7E => {
                if (stack_len < 2) return error.ValidationError;
                const b = stack_buf[stack_len - 1];
                const a = stack_buf[stack_len - 2];
                if (a != .i64 or b != .i64) return error.ValidationError;
                stack_buf[stack_len - 2] = Value{ .i64 = a.i64 *% b.i64 };
                stack_len -= 1;
            },
            0x0B => break,
            else => return error.ValidationError,
        }
    }
    if (stack_len != 1) return error.ValidationError;
    return stack_buf[0];
}
