//! gc.zig — WebAssembly Garbage Collection (WasmGC) instructions (0xFB)

const std = @import("std");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const decoder_mod = @import("../../decoder.zig");
const vm_module = @import("../../vm.zig");
const helpers = @import("../helpers.zig");
const cross_boundary_feed = @import("../../gc/cross_boundary_feed.zig");

const Value = types.Value;
const WasmError = errors.WasmError;
const Decoder = decoder_mod.Decoder;
const Interpreter = vm_module.Interpreter;
const defaultValue = vm_module.defaultValue;

/// Struct allocation on the GcHeap: if the heap runs out, the Store's active
/// exception becomes the preallocated OOM exception before the error rises.
fn allocStructComOom(self: *Interpreter, type_idx: u32, fields: []const Value) !usize {
    return self.store.gc_heap.allocStruct(type_idx, fields) catch |err| {
        if (err == error.GcHeapExhausted or err == error.OutOfMemory) {
            self.store.raisePreallocatedOom();
        }
        return err;
    };
}

/// Array allocation on the GcHeap, with the same OOM exception raise.
fn allocArrayComOom(self: *Interpreter, type_idx: u32, len: usize, init_val: Value) !usize {
    return self.store.gc_heap.allocArray(type_idx, len, init_val) catch |err| {
        if (err == error.GcHeapExhausted or err == error.OutOfMemory) {
            self.store.raisePreallocatedOom();
        }
        return err;
    };
}

fn popI32AsUsize(self: *Interpreter) WasmError!usize {
    const val = try self.popValue();
    if (val != .i32) return error.TypeMismatch;
    return @as(usize, @as(u32, @bitCast(val.i32)));
}

fn maskPackedValue(storage: types.StorageType, val: Value) Value {
    if (val != .i32) return val;
    return switch (storage) {
        .i8 => .{ .i32 = val.i32 & 0xFF },
        .i16 => .{ .i32 = val.i32 & 0xFFFF },
        .val => val,
    };
}

fn elemByteSize(storage: types.StorageType) WasmError!usize {
    return switch (storage) {
        .i8 => 1,
        .i16 => 2,
        .val => |vt| switch (vt) {
            .i32, .f32 => 4,
            .i64, .f64 => 8,
            .v128 => 16,
            else => error.TypeMismatch,
        },
    };
}

fn decodeDataElement(storage: types.StorageType, bytes: []const u8) Value {
    return switch (storage) {
        .i8 => .{ .i32 = @as(i32, bytes[0]) },
        .i16 => .{ .i32 = @as(i32, std.mem.readInt(u16, bytes[0..2], .little)) },
        .val => |vt| switch (vt) {
            .i32 => .{ .i32 = std.mem.readInt(i32, bytes[0..4], .little) },
            .i64 => .{ .i64 = std.mem.readInt(i64, bytes[0..8], .little) },
            .f32 => .{ .f32 = @bitCast(std.mem.readInt(u32, bytes[0..4], .little)) },
            .f64 => .{ .f64 = @bitCast(std.mem.readInt(u64, bytes[0..8], .little)) },
            .v128 => .{ .v128 = std.mem.readInt(u128, bytes[0..16], .little) },
            else => unreachable,
        },
    };
}

fn resolveBranchTarget(
    target_frame: anytype,
    code: []const u8,
    jump_table: *const std.AutoHashMap(usize, usize),
) WasmError!usize {
    var target = jump_table.get(target_frame.pc) orelse return error.ValidationError;
    if (target_frame.opcode == 0x04 and target > 0 and code[target - 1] == 0x05) {
        target = jump_table.get(target - 1) orelse return error.ValidationError;
    } else if (target_frame.opcode == 0x06) {
        while (target < code.len and (code[target] == 0x07 or code[target] == 0x19 or code[target] == 0x18)) {
            target = jump_table.get(target) orelse return error.ValidationError;
        }
    }
    return target;
}

fn extendFieldValue(storage: types.StorageType, raw: Value, sign_extend: bool) Value {
    if (raw != .i32) return raw;
    return switch (storage) {
        .i8 => if (sign_extend)
            .{ .i32 = @as(i32, @as(i8, @truncate(raw.i32))) }
        else
            .{ .i32 = raw.i32 & 0xFF },
        .i16 => if (sign_extend)
            .{ .i32 = @as(i32, @as(i16, @truncate(raw.i32))) }
        else
            .{ .i32 = raw.i32 & 0xFFFF },
        .val => raw,
    };
}

/// The decoded target of a cast-like instruction. The s33 heap type
/// immediate distinguishes an abstract heap type (negative; the low
/// seven bits are the abstract byte) from a concrete type index
/// (non-negative). The two must stay apart: abstract byte 0x6E (any)
/// and concrete index 110 are the same u32 once merged, and a merged
/// reading answers a concrete target with the abstract branch.
pub const CastTarget = union(enum) {
    abstract: u8,
    concrete: u32,
};

fn castTarget(rt: i32) CastTarget {
    if (rt < 0) {
        return .{ .abstract = @intCast(@as(u32, @bitCast(rt)) & 0x7F) };
    }
    return .{ .concrete = @bitCast(rt) };
}

/// The runtime exception value has no dedicated Value variant: the
/// exception handler pushes it as an anyref holding this sentinel
/// address (see handleExceptionPropagation in the interpreter EH
/// module). A host anyref that happens to hold the same address is
/// indistinguishable from a caught exception; that is the accepted
/// limitation of the sentinel representation.
const exception_ref_sentinel: usize = 1;

fn isExceptionValue(val: Value) bool {
    return switch (val) {
        .anyref => |r| r != null and @intFromPtr(r.?) == exception_ref_sentinel,
        else => false,
    };
}

pub fn executeGc(
    self: *Interpreter,
    byte: u8,
    dec: *Decoder,
    jump_table: *const std.AutoHashMap(usize, usize),
) WasmError!bool {
    if (byte != 0xFB) return false;
    if (self.frame_stack.frames.items.len == 0) return error.CallStackOverflow;
    const current_frame = self.frame_stack.frames.items[self.frame_stack.frames.items.len - 1];

    const sub_op = try dec.readVarUint(u32);
    switch (sub_op) {
        0x00, 0x01 => { // struct.new, struct.new_default
            const type_idx = try dec.readVarUint(u32);
            if (type_idx >= current_frame.module_instance.types.len) return error.ValidationError;
            const s_type = switch (current_frame.module_instance.types[type_idx].def) {
                .struct_type => |s| s,
                else => return error.TypeMismatch,
            };
            const fields = try self.allocator.alloc(Value, s_type.fields.len);
            defer self.allocator.free(fields);
            if (sub_op == 0x00) {
                var i: usize = s_type.fields.len;
                while (i > 0) {
                    i -= 1;
                    fields[i] = maskPackedValue(s_type.fields[i].storage, try self.popValue());
                }
            } else {
                for (fields, 0..) |*f, idx| {
                    const st = s_type.fields[idx].storage;
                    f.* = switch (st) {
                        .val => |vt| defaultValue(vt),
                        .i8, .i16 => .{ .i32 = 0 },
                    };
                }
            }
            const obj_id = try allocStructComOom(self, type_idx, fields);
            if (self.isNonEscaping(self.current_pc)) {
                try self.registerLocalAllocation(obj_id);
            }
            try self.pushValue(Value{ .structref = @ptrFromInt(obj_id) });
        },
        0x02, 0x03, 0x04 => { // struct.get, struct.get_s, struct.get_u
            const type_idx = try dec.readVarUint(u32);
            const field_idx = try dec.readVarUint(u32);
            if (type_idx >= current_frame.module_instance.types.len) return error.ValidationError;
            const s_type = switch (current_frame.module_instance.types[type_idx].def) {
                .struct_type => |s| s,
                else => return error.TypeMismatch,
            };
            if (field_idx >= s_type.fields.len) return error.ValidationError;
            const obj_val = try self.popValue();
            const obj_ptr = switch (obj_val) {
                .structref => |r| r,
                else => return error.TypeMismatch,
            } orelse return error.NullPointerDereference;
            const obj_id = @intFromPtr(obj_ptr);

            const item = self.store.gc_heap.getStruct(obj_id) catch return error.NullPointerDereference;
            const fields = item.fields;
            if (field_idx >= fields.len) {
                return error.MemoryOutOfBounds;
            }
            const res_val = if (sub_op == 0x02)
                fields[field_idx]
            else
                extendFieldValue(s_type.fields[field_idx].storage, fields[field_idx], sub_op == 0x03);
            try self.pushValue(res_val);
        },
        0x05 => { // struct.set
            const type_idx = try dec.readVarUint(u32);
            const field_idx = try dec.readVarUint(u32);
            if (type_idx >= current_frame.module_instance.types.len) return error.ValidationError;
            const s_type = switch (current_frame.module_instance.types[type_idx].def) {
                .struct_type => |s| s,
                else => return error.TypeMismatch,
            };
            if (field_idx >= s_type.fields.len) return error.ValidationError;
            const val = maskPackedValue(s_type.fields[field_idx].storage, try self.popValue());
            const obj_val = try self.popValue();
            const obj_ptr = switch (obj_val) {
                .structref => |r| r,
                else => return error.TypeMismatch,
            } orelse return error.NullPointerDereference;
            const obj_id = @intFromPtr(obj_ptr);

            const item = self.store.gc_heap.getStruct(obj_id) catch return error.NullPointerDereference;
            const fields = item.fields;
            if (field_idx >= fields.len) {
                return error.MemoryOutOfBounds;
            }
            const old_val = fields[field_idx];
            fields[field_idx] = val;
            if (self.store.gc_heap.getRefId(val)) |target_id| {
                self.store.gc_heap.writeBarrier(obj_id, target_id);
            }
            cross_boundary_feed.syncFieldWrite(&self.store.gc_heap, obj_id, old_val, val);
        },
        0x06, 0x07, 0x08 => { // array.new, array.new_default, array.new_fixed
            const type_idx = try dec.readVarUint(u32);
            if (type_idx >= current_frame.module_instance.types.len) return error.ValidationError;
            const a_type = switch (current_frame.module_instance.types[type_idx].def) {
                .array => |ar| ar,
                else => return error.TypeMismatch,
            };

            var len: usize = 0;
            var init_val: Value = .{ .i32 = 0 };
            const is_new = (sub_op == 0x06);
            const is_default = (sub_op == 0x07);
            const is_fixed = (sub_op == 0x08);

            if (is_new) {
                len = try popI32AsUsize(self);
                init_val = maskPackedValue(a_type.element.storage, try self.popValue());
            } else if (is_default) {
                len = try popI32AsUsize(self);
                init_val = switch (a_type.element.storage) {
                    .val => |vt| defaultValue(vt),
                    .i8, .i16 => .{ .i32 = 0 },
                };
            } else {
                len = try dec.readVarUint(u32);
            }
            if (len > 10_000_000) return error.GcHeapExhausted;

            const obj_id = if (is_fixed) blk: {
                const elements = try self.allocator.alloc(Value, len);
                defer self.allocator.free(elements);
                var i: usize = len;
                while (i > 0) {
                    i -= 1;
                    elements[i] = maskPackedValue(a_type.element.storage, try self.popValue());
                }
                const dummy: Value = if (len > 0) elements[0] else .{ .i32 = 0 };
                const id = try allocArrayComOom(self, type_idx, len, dummy);
                if (len >= 1) {
                    const heap_elems = self.store.gc_heap.getArray(id) catch return error.NullPointerDereference;
                    if (len > 1) {
                        @memcpy(heap_elems, elements);
                    }
                    for (heap_elems) |el| {
                        if (self.store.gc_heap.getRefId(el)) |target_id| {
                            self.store.gc_heap.writeBarrier(id, target_id);
                        }
                    }
                }
                break :blk id;
            } else try allocArrayComOom(self, type_idx, len, init_val);

            if (self.isNonEscaping(self.current_pc)) {
                try self.registerLocalAllocation(obj_id);
            }
            try self.pushValue(Value{ .arrayref = @ptrFromInt(obj_id) });
        },
        0x09 => { // array.new_data
            const type_idx = try dec.readVarUint(u32);
            const data_idx = try dec.readVarUint(u32);
            if (type_idx >= current_frame.module_instance.types.len) return error.ValidationError;
            if (data_idx >= current_frame.module_instance.module_datas.len) return error.ValidationError;
            const a_type = switch (current_frame.module_instance.types[type_idx].def) {
                .array => |ar| ar,
                else => return error.TypeMismatch,
            };
            const n = try popI32AsUsize(self);
            const s = try popI32AsUsize(self);
            if (n > 10_000_000) return error.GcHeapExhausted;
            const elem_size = try elemByteSize(a_type.element.storage);
            const byte_len = std.math.mul(usize, n, elem_size) catch return error.MemoryOutOfBounds;
            const s_end = std.math.add(usize, s, byte_len) catch return error.MemoryOutOfBounds;
            if (current_frame.module_instance.dropped_datas[data_idx]) {
                if (s_end > 0) return error.MemoryOutOfBounds;
            } else {
                const data = current_frame.module_instance.module_datas[data_idx];
                if (s_end > data.init_data.len) return error.MemoryOutOfBounds;
            }
            const obj_id = try allocArrayComOom(self, type_idx, n, .{ .i32 = 0 });
            if (n > 0) {
                const data = current_frame.module_instance.module_datas[data_idx];
                const dst_elements = self.store.gc_heap.getArray(obj_id) catch return error.NullPointerDereference;
                var i: usize = 0;
                while (i < n) : (i += 1) {
                    const offset = s + i * elem_size;
                    dst_elements[i] = decodeDataElement(a_type.element.storage, data.init_data[offset .. offset + elem_size]);
                }
            }
            if (self.isNonEscaping(self.current_pc)) {
                try self.registerLocalAllocation(obj_id);
            }
            try self.pushValue(Value{ .arrayref = @ptrFromInt(obj_id) });
        },
        0x0A => { // array.new_elem
            const type_idx = try dec.readVarUint(u32);
            const elem_idx = try dec.readVarUint(u32);
            if (type_idx >= current_frame.module_instance.types.len) return error.ValidationError;
            if (elem_idx >= current_frame.module_instance.module_elems.len) return error.ValidationError;
            const n = try popI32AsUsize(self);
            const s = try popI32AsUsize(self);
            if (n > 10_000_000) return error.GcHeapExhausted;
            const s_end = std.math.add(usize, s, n) catch return error.MemoryOutOfBounds;
            const elem = current_frame.module_instance.module_elems[elem_idx];
            const elem_len = @max(elem.func_indices.len, elem.init_exprs.len);
            if (current_frame.module_instance.dropped_elems[elem_idx]) {
                if (s_end > 0) return error.MemoryOutOfBounds;
            } else {
                if (s_end > elem_len) return error.MemoryOutOfBounds;
            }
            const obj_id = try allocArrayComOom(self, type_idx, n, .{ .funcref = null });
            if (n > 0) {
                const dst_elements = self.store.gc_heap.getArray(obj_id) catch return error.NullPointerDereference;
                var i: usize = 0;
                while (i < n) : (i += 1) {
                    if (elem.init_exprs.len > s + i and elem.init_exprs[s + i].len > 0) {
                        dst_elements[i] = try helpers.evaluateConstExpr(self.allocator, self.store, current_frame.module_instance, elem.init_exprs[s + i]);
                    } else if (elem.is_null.len > s + i and elem.is_null[s + i]) {
                        dst_elements[i] = .{ .funcref = null };
                    } else {
                        const f_idx = elem.func_indices[s + i];
                        if (f_idx >= current_frame.module_instance.func_addrs.len) return error.ValidationError;
                        dst_elements[i] = .{ .funcref = current_frame.module_instance.func_addrs[f_idx] };
                    }
                    if (self.store.gc_heap.getRefId(dst_elements[i])) |target_id| {
                        self.store.gc_heap.writeBarrier(obj_id, target_id);
                    }
                }
            }
            if (self.isNonEscaping(self.current_pc)) {
                try self.registerLocalAllocation(obj_id);
            }
            try self.pushValue(Value{ .arrayref = @ptrFromInt(obj_id) });
        },
        0x0B, 0x0C, 0x0D => { // array.get, array.get_s, array.get_u
            const type_idx = try dec.readVarUint(u32);
            if (type_idx >= current_frame.module_instance.types.len) return error.ValidationError;
            const a_type = switch (current_frame.module_instance.types[type_idx].def) {
                .array => |ar| ar,
                else => return error.TypeMismatch,
            };
            const idx = try popI32AsUsize(self);
            const obj_val = try self.popValue();
            const obj_ptr = switch (obj_val) {
                .arrayref => |r| r,
                else => return error.TypeMismatch,
            } orelse return error.NullPointerDereference;
            const obj_id = @intFromPtr(obj_ptr);

            const elements = self.store.gc_heap.getArray(obj_id) catch return error.NullPointerDereference;
            if (idx >= elements.len) {
                return error.MemoryOutOfBounds;
            }
            const is_plain_get = (sub_op == 0x0B);
            const is_signed_get = (sub_op == 0x0C);
            const res_val = if (is_plain_get)
                elements[idx]
            else
                extendFieldValue(a_type.element.storage, elements[idx], is_signed_get);
            try self.pushValue(res_val);
        },
        0x0E => { // array.set
            const type_idx = try dec.readVarUint(u32);
            if (type_idx >= current_frame.module_instance.types.len) return error.ValidationError;
            const a_type = switch (current_frame.module_instance.types[type_idx].def) {
                .array => |ar| ar,
                else => return error.TypeMismatch,
            };
            const val = maskPackedValue(a_type.element.storage, try self.popValue());
            const idx = try popI32AsUsize(self);
            const obj_val = try self.popValue();
            const obj_ptr = switch (obj_val) {
                .arrayref => |r| r,
                else => return error.TypeMismatch,
            } orelse return error.NullPointerDereference;
            const obj_id = @intFromPtr(obj_ptr);

            const elements = self.store.gc_heap.getArray(obj_id) catch return error.NullPointerDereference;
            if (idx >= elements.len) {
                return error.MemoryOutOfBounds;
            }
            const old_val = elements[idx];
            elements[idx] = val;
            if (self.store.gc_heap.getRefId(val)) |target_id| {
                self.store.gc_heap.writeBarrier(obj_id, target_id);
            }
            cross_boundary_feed.syncFieldWrite(&self.store.gc_heap, obj_id, old_val, val);
        },
        0x0F => { // array.len
            const obj_val = try self.popValue();
            const obj_ptr = switch (obj_val) {
                .arrayref => |r| r,
                else => return error.TypeMismatch,
            } orelse return error.NullPointerDereference;
            const obj_id = @intFromPtr(obj_ptr);
            const elements = self.store.gc_heap.getArray(obj_id) catch return error.NullPointerDereference;
            try self.pushValue(Value{ .i32 = @bitCast(@as(u32, @intCast(elements.len))) });
        },
        0x10 => { // array.fill
            const type_idx = try dec.readVarUint(u32);
            if (type_idx >= current_frame.module_instance.types.len) return error.ValidationError;
            const a_type = switch (current_frame.module_instance.types[type_idx].def) {
                .array => |ar| ar,
                else => return error.TypeMismatch,
            };
            const n = try popI32AsUsize(self);
            const val = maskPackedValue(a_type.element.storage, try self.popValue());
            const d = try popI32AsUsize(self);
            const obj_val = try self.popValue();
            const obj_ptr = switch (obj_val) {
                .arrayref => |r| r,
                else => return error.TypeMismatch,
            } orelse return error.NullPointerDereference;
            const obj_id = @intFromPtr(obj_ptr);
            const elements = self.store.gc_heap.getArray(obj_id) catch return error.NullPointerDereference;
            const d_end = std.math.add(usize, d, n) catch return error.MemoryOutOfBounds;
            if (d_end > elements.len) return error.MemoryOutOfBounds;
            if (n > 0) {
                @memset(elements[d..d_end], val);
                if (self.store.gc_heap.getRefId(val)) |target_id| {
                    self.store.gc_heap.writeBarrier(obj_id, target_id);
                }
            }
        },
        0x11 => { // array.copy
            const dst_type_idx = try dec.readVarUint(u32);
            const src_type_idx = try dec.readVarUint(u32);
            if (dst_type_idx >= current_frame.module_instance.types.len or src_type_idx >= current_frame.module_instance.types.len) return error.ValidationError;
            const n = try popI32AsUsize(self);
            const s = try popI32AsUsize(self);
            const src_val = try self.popValue();
            const d = try popI32AsUsize(self);
            const dst_val = try self.popValue();
            const src_ptr = switch (src_val) {
                .arrayref => |r| r,
                else => return error.TypeMismatch,
            } orelse return error.NullPointerDereference;
            const dst_ptr = switch (dst_val) {
                .arrayref => |r| r,
                else => return error.TypeMismatch,
            } orelse return error.NullPointerDereference;
            const src_id = @intFromPtr(src_ptr);
            const dst_id = @intFromPtr(dst_ptr);
            const src_elements = self.store.gc_heap.getArray(src_id) catch return error.NullPointerDereference;
            const dst_elements = self.store.gc_heap.getArray(dst_id) catch return error.NullPointerDereference;
            const s_end = std.math.add(usize, s, n) catch return error.MemoryOutOfBounds;
            const d_end = std.math.add(usize, d, n) catch return error.MemoryOutOfBounds;
            if (s_end > src_elements.len or d_end > dst_elements.len) return error.MemoryOutOfBounds;
            if (n > 0) {
                if (src_id == dst_id and d > s) {
                    std.mem.copyBackwards(Value, dst_elements[d..d_end], src_elements[s..s_end]);
                } else {
                    std.mem.copyForwards(Value, dst_elements[d..d_end], src_elements[s..s_end]);
                }
                for (dst_elements[d..d_end]) |v| {
                    if (self.store.gc_heap.getRefId(v)) |target_id| {
                        self.store.gc_heap.writeBarrier(dst_id, target_id);
                    }
                }
            }
        },
        0x12 => { // array.init_data
            const type_idx = try dec.readVarUint(u32);
            const data_idx = try dec.readVarUint(u32);
            if (type_idx >= current_frame.module_instance.types.len) return error.ValidationError;
            if (data_idx >= current_frame.module_instance.module_datas.len) return error.ValidationError;
            const a_type = switch (current_frame.module_instance.types[type_idx].def) {
                .array => |ar| ar,
                else => return error.TypeMismatch,
            };
            const n = try popI32AsUsize(self);
            const s = try popI32AsUsize(self);
            const d = try popI32AsUsize(self);
            const dst_val = try self.popValue();
            const dst_ptr = switch (dst_val) {
                .arrayref => |r| r,
                else => return error.TypeMismatch,
            } orelse return error.NullPointerDereference;
            const dst_id = @intFromPtr(dst_ptr);
            const dst_elements = self.store.gc_heap.getArray(dst_id) catch return error.NullPointerDereference;
            const elem_size = try elemByteSize(a_type.element.storage);
            const byte_len = std.math.mul(usize, n, elem_size) catch return error.MemoryOutOfBounds;
            const s_end = std.math.add(usize, s, byte_len) catch return error.MemoryOutOfBounds;
            const d_end = std.math.add(usize, d, n) catch return error.MemoryOutOfBounds;
            if (current_frame.module_instance.dropped_datas[data_idx]) {
                if (s_end > 0 or d_end > dst_elements.len) return error.MemoryOutOfBounds;
            } else {
                const data = current_frame.module_instance.module_datas[data_idx];
                if (s_end > data.init_data.len or d_end > dst_elements.len) return error.MemoryOutOfBounds;
                var i: usize = 0;
                while (i < n) : (i += 1) {
                    const offset = s + i * elem_size;
                    dst_elements[d + i] = decodeDataElement(a_type.element.storage, data.init_data[offset .. offset + elem_size]);
                }
            }
        },
        0x13 => { // array.init_elem
            const type_idx = try dec.readVarUint(u32);
            const elem_idx = try dec.readVarUint(u32);
            if (type_idx >= current_frame.module_instance.types.len) return error.ValidationError;
            if (elem_idx >= current_frame.module_instance.module_elems.len) return error.ValidationError;
            const n = try popI32AsUsize(self);
            const s = try popI32AsUsize(self);
            const d = try popI32AsUsize(self);
            const dst_val = try self.popValue();
            const dst_ptr = switch (dst_val) {
                .arrayref => |r| r,
                else => return error.TypeMismatch,
            } orelse return error.NullPointerDereference;
            const dst_id = @intFromPtr(dst_ptr);
            const dst_elements = self.store.gc_heap.getArray(dst_id) catch return error.NullPointerDereference;
            const s_end = std.math.add(usize, s, n) catch return error.MemoryOutOfBounds;
            const d_end = std.math.add(usize, d, n) catch return error.MemoryOutOfBounds;
            if (current_frame.module_instance.dropped_elems[elem_idx]) {
                if (s_end > 0 or d_end > dst_elements.len) return error.MemoryOutOfBounds;
            } else {
                const elem = current_frame.module_instance.module_elems[elem_idx];
                const elem_len = @max(elem.func_indices.len, elem.init_exprs.len);
                if (s_end > elem_len or d_end > dst_elements.len) return error.MemoryOutOfBounds;
                var i: usize = 0;
                while (i < n) : (i += 1) {
                    if (elem.init_exprs.len > s + i and elem.init_exprs[s + i].len > 0) {
                        dst_elements[d + i] = try helpers.evaluateConstExpr(self.allocator, self.store, current_frame.module_instance, elem.init_exprs[s + i]);
                    } else if (elem.is_null.len > s + i and elem.is_null[s + i]) {
                        dst_elements[d + i] = .{ .funcref = null };
                    } else {
                        const f_idx = elem.func_indices[s + i];
                        if (f_idx >= current_frame.module_instance.func_addrs.len) return error.ValidationError;
                        dst_elements[d + i] = .{ .funcref = current_frame.module_instance.func_addrs[f_idx] };
                    }
                    if (self.store.gc_heap.getRefId(dst_elements[d + i])) |target_id| {
                        self.store.gc_heap.writeBarrier(dst_id, target_id);
                    }
                }
            }
        },
        0x14, 0x15 => { // ref.test, ref.test null
            const rt = try dec.readVarInt(i32);
            const val = try self.popValue();
            const matches = checkCast(self, val, castTarget(rt), sub_op == 0x15, current_frame);
            try self.pushValue(Value{ .i32 = if (matches) 1 else 0 });
        },
        0x16, 0x17 => { // ref.cast, ref.cast null
            const rt = try dec.readVarInt(i32);
            const val = try self.popValue();
            const matches = checkCast(self, val, castTarget(rt), sub_op == 0x17, current_frame);
            if (!matches) {
                return error.RuntimePanic;
            }
            try self.pushValue(val);
        },
        0x18, 0x19 => { // br_on_cast, br_on_cast_fail
            const cast_flags = try dec.readByte();
            const label_idx = try dec.readVarUint(u32);
            _ = try dec.readVarInt(i32); // rt1
            const rt2 = try dec.readVarInt(i32); // rt2 target
            if (label_idx >= self.control_frames.items.len) return error.ValidationError;
            const val = try self.popValue();
            const target_nullable = (cast_flags & 0x02) != 0;
            const matches = checkCast(self, val, castTarget(rt2), target_nullable, current_frame);
            const take_branch = if (sub_op == 0x18) matches else !matches;
            if (take_branch) {
                const target_frame = self.control_frames.items[self.control_frames.items.len - 1 - label_idx];
                const target = try resolveBranchTarget(target_frame, dec.data, jump_table);
                const extra_arity: usize = if (target_frame.arity > 1) target_frame.arity - 1 else 0;
                const saved_vals = try self.allocator.alloc(Value, extra_arity);
                defer self.allocator.free(saved_vals);
                var i: usize = extra_arity;
                while (i > 0) {
                    i -= 1;
                    saved_vals[i] = try self.popValue();
                }
                self.stack.values.shrinkRetainingCapacity(target_frame.stack_size);
                for (saved_vals) |sv| {
                    try self.pushValue(sv);
                }
                try self.pushValue(val);
                const pop_count = if (target_frame.opcode == 0x03) label_idx else label_idx + 1;
                var j: usize = 0;
                while (j < pop_count) : (j += 1) {
                    var popped = self.control_frames.pop().?;
                    if (popped.caught_exception) |*exc| {
                        exc.deinit(self.allocator);
                    }
                    if (popped.catch_clauses.len > 0) {
                        self.allocator.free(popped.catch_clauses);
                    }
                }
                dec.pos = target;
            } else {
                try self.pushValue(val);
            }
        },
        0x1A => { // any.convert_extern
            const val = try self.popValue();
            // The externref stops being a handle the host domain can
            // hold and becomes a tracked guest reference again, which
            // ends one cross-boundary hold; releasing an id that was
            // never registered is a no-op in the collector.
            if (val == .externref) {
                if (val.externref) |ext_id| {
                    try self.store.gc_heap.releaseCrossBoundary(ext_id);
                }
            }
            const converted: Value = switch (val) {
                .externref => |e| if (e) |id| Value{ .anyref = @ptrFromInt(@as(usize, id) +% 1) } else Value{ .anyref = null },
                else => val,
            };
            try self.pushValue(converted);
        },
        0x1B => { // extern.convert_any
            const val = try self.popValue();
            const converted: Value = switch (val) {
                .anyref => |r| if (r) |ptr| Value{ .externref = @intCast(@intFromPtr(ptr) -% 1) } else Value{ .externref = null },
                .eqref, .structref, .arrayref => |r| if (r) |ptr| Value{ .externref = @intCast(@intFromPtr(ptr)) } else Value{ .externref = null },
                .i31ref => |i| Value{ .externref = @as(u32, i) },
                else => val,
            };
            // The result is a handle the host domain can hold across
            // collections; when it names a heap object, that object
            // enters the cross-boundary cycle graph.
            if (converted == .externref) {
                if (converted.externref) |ext_id| {
                    try cross_boundary_feed.registerConvertedObject(&self.store.gc_heap, ext_id);
                }
            }
            try self.pushValue(converted);
        },
        0x1C, 0x28 => { // ref.i31
            const val = try self.popValue();
            if (val != .i32) return error.TypeMismatch;
            try self.pushValue(Value{ .i31ref = @intCast(val.i32 & 0x7FFFFFFF) });
        },
        0x1D, 0x1E, 0x29, 0x2A => { // i31.get_s, i31.get_u
            const val = try self.popValue();
            if (val != .i31ref) return error.TypeMismatch;
            const is_signed = (sub_op == 0x1D or sub_op == 0x29);
            const res_i32: i32 = if (is_signed)
                @as(i32, @as(i31, @bitCast(val.i31ref)))
            else
                @as(i32, val.i31ref);
            try self.pushValue(Value{ .i32 = res_i32 });
        },
        else => return error.ValidationError,
    }

    return true;
}

pub fn checkCast(self: *Interpreter, val: Value, target: CastTarget, is_nullable: bool, current_frame: anytype) bool {
    const val_type = val.getType();

    const is_null = switch (val) {
        .structref => |r| r == null,
        .arrayref => |r| r == null,
        .anyref => |r| r == null,
        .eqref => |r| r == null,
        .contref => |r| r == null,
        .funcref => |r| r == null,
        .externref => |r| r == null,
        else => false,
    };
    if (is_null) {
        return is_nullable;
    }

    switch (target) {
        .abstract => |byte| switch (byte) {
            0x6E => return switch (val) { // any: only the any hierarchy matches
                .structref, .arrayref, .eqref, .i31ref => true,
                .anyref => !isExceptionValue(val),
                else => false,
            },
            0x6F => return val_type == .externref, // externref
            0x70 => return val_type == .funcref, // funcref
            0x6D => return val_type == .structref or val_type == .arrayref or val_type == .i31ref or val_type == .eqref, // eqref
            0x6B => return val_type == .structref, // structref
            0x6A => return val_type == .arrayref, // arrayref
            0x6C => return val_type == .i31ref, // i31ref
            0x69 => return isExceptionValue(val), // exnref
            0x68 => return val_type == .contref, // contref
            // The bottom heap types (none, noextern, nofunc, noexn)
            // have no non-null value; null was answered above.
            0x71, 0x72, 0x73, 0x74 => return false,
            else => return false,
        },
        .concrete => |type_idx| {
            if (type_idx >= current_frame.module_instance.types.len) return false;

            const target_comp_type = current_frame.module_instance.types[type_idx];

            switch (val) {
                .structref => |ptr| {
                    if (ptr == null) return is_nullable;
                    const obj_id = @intFromPtr(ptr.?);
                    const seg = obj_id / 65536;
                    const ent = obj_id % 65536;
                    if (seg >= 1024 or self.store.gc_heap.segments[seg] == null) return false;
                    const item = self.store.gc_heap.segments[seg].?[ent] orelse return false;

                    const value_type_idx = item.object.@"struct".type_idx;
                    if (value_type_idx == type_idx) return true;

                    if (target_comp_type.def != .struct_type) return false;
                    if (value_type_idx >= current_frame.module_instance.types.len) return false;
                    const val_comp_type = current_frame.module_instance.types[value_type_idx];
                    return val_comp_type.isSubtypeOf(target_comp_type, current_frame.module_instance.types);
                },
                .arrayref => |ptr| {
                    if (ptr == null) return is_nullable;
                    const obj_id = @intFromPtr(ptr.?);
                    const seg = obj_id / 65536;
                    const ent = obj_id % 65536;
                    if (seg >= 1024 or self.store.gc_heap.segments[seg] == null) return false;
                    const item = self.store.gc_heap.segments[seg].?[ent] orelse return false;

                    const value_type_idx = item.object.array.type_idx;
                    if (value_type_idx == type_idx) return true;

                    if (value_type_idx >= current_frame.module_instance.types.len) return false;
                    const val_comp_type = current_frame.module_instance.types[value_type_idx];
                    return val_comp_type.isSubtypeOf(target_comp_type, current_frame.module_instance.types);
                },
                .funcref => |addr| {
                    const func_addr = addr orelse return is_nullable;
                    if (target_comp_type.def != .func) return false;
                    if (func_addr >= self.store.funcs.items.len) return false;
                    return switch (self.store.funcs.items[func_addr]) {
                        .wasm => |w| blk: {
                            if (w.type_idx >= w.module_instance.types.len) break :blk false;
                            const val_comp_type = w.module_instance.types[w.type_idx];
                            if (w.module_instance.types.ptr == current_frame.module_instance.types.ptr and
                                w.module_instance.types.len == current_frame.module_instance.types.len)
                            {
                                break :blk val_comp_type.isSubtypeOf(target_comp_type, current_frame.module_instance.types);
                            }
                            // A function from another instance: its declared
                            // supertypes index its own module's type list, so
                            // only the exact declared type can be confirmed
                            // against this module's list.
                            break :blk types.CompositeType.areRecTypesEquivalent(current_frame.module_instance.types, type_idx, w.module_instance.types, w.type_idx);
                        },
                        .host => |h| switch (target_comp_type.def) {
                            .func => |f| f.equals(h.type),
                            else => false,
                        },
                    };
                },
                else => return false,
            }
        },
    }
}
