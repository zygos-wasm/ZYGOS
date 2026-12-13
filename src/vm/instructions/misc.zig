//! misc.zig — WebAssembly reference operations (0xD0..0xD2) and multi-byte misc prefix instructions (0xFC)

const std = @import("std");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const decoder_mod = @import("../../decoder.zig");
const vm_module = @import("../../vm.zig");
const helpers = @import("../helpers.zig");

const Value = types.Value;
const RefType = types.RefType;
const WasmError = errors.WasmError;
const Decoder = decoder_mod.Decoder;
const Interpreter = vm_module.Interpreter;
const TableInstance = vm_module.TableInstance;
const wasmTruncSatS = helpers.wasmTruncSatS;
const wasmTruncSatU = helpers.wasmTruncSatU;

fn popMemSizeOrOffset(val: Value, is_64: bool) WasmError!usize {
    if (is_64) {
        if (val != .i64) return error.TypeMismatch;
        return std.math.cast(usize, @as(u64, @bitCast(val.i64))) orelse error.MemoryOutOfBounds;
    } else {
        if (val != .i32) return error.TypeMismatch;
        return std.math.cast(usize, @as(u32, @bitCast(val.i32))) orelse error.MemoryOutOfBounds;
    }
}

fn popTableOffset(val: Value) WasmError!usize {
    if (val != .i32) return error.TypeMismatch;
    return std.math.cast(usize, @as(u32, @bitCast(val.i32))) orelse error.TableOutOfBounds;
}

fn popTableValue(self: *Interpreter, table: *const TableInstance, val: Value) WasmError!?u32 {
    // Check against the table's DECLARED element type, not just its class.
    if (!helpers.valueFitsDeclaredType(&self.store.gc_heap, val, table.ref_type.toValType(), table.ref_meta, table.owner_types)) {
        return error.TypeMismatch;
    }
    return switch (val) {
        .funcref => |f| f,
        .externref => |e| e,
        .i31ref => |v| @as(u32, v),
        .anyref => |r| if (r) |p| std.math.cast(u32, @intFromPtr(p)) orelse return error.TypeMismatch else null,
        .eqref => |r| if (r) |p| std.math.cast(u32, @intFromPtr(p)) orelse return error.TypeMismatch else null,
        .structref => |r| if (r) |p| std.math.cast(u32, @intFromPtr(p)) orelse return error.TypeMismatch else null,
        .arrayref => |r| if (r) |p| std.math.cast(u32, @intFromPtr(p)) orelse return error.TypeMismatch else null,
        .contref => |r| if (r) |p| std.math.cast(u32, @intFromPtr(p)) orelse return error.TypeMismatch else null,
        else => error.TypeMismatch,
    };
}

fn tableElemPtr(elem: ?u32) ?*anyopaque {
    const e = elem orelse return null;
    return @ptrFromInt(@as(usize, e));
}

fn refIsNull(ref_val: Value) WasmError!bool {
    return switch (ref_val) {
        .funcref => |f| f == null,
        .externref => |e| e == null,
        .anyref => |r| r == null,
        .eqref => |r| r == null,
        .i31ref => false,
        .structref => |s| s == null,
        .arrayref => |a| a == null,
        .contref => |c| c == null,
        else => error.TypeMismatch,
    };
}

fn refEq(v1: Value, v2: Value) WasmError!i32 {
    const n1 = try refIsNull(v1);
    const n2 = try refIsNull(v2);
    if (n1 and n2) return 1;
    if (n1 or n2) return 0;
    if (v1 == .i31ref and v2 == .i31ref) {
        return if (v1.i31ref == v2.i31ref) 1 else 0;
    }
    if (v1 == .i31ref or v2 == .i31ref) return 0;
    if (v1 == .funcref and v2 == .funcref) {
        return if (v1.funcref == v2.funcref) 1 else 0;
    }
    if (v1 == .externref and v2 == .externref) {
        return if (v1.externref == v2.externref) 1 else 0;
    }
    const p1: usize = switch (v1) {
        .anyref, .eqref, .structref, .arrayref, .contref => |r| @intFromPtr(r.?),
        else => return 0,
    };
    const p2: usize = switch (v2) {
        .anyref, .eqref, .structref, .arrayref, .contref => |r| @intFromPtr(r.?),
        else => return 0,
    };
    return if (p1 == p2) 1 else 0;
}

pub fn executeMisc(
    self: *Interpreter,
    byte: u8,
    dec: *Decoder,
) WasmError!bool {
    if (self.frame_stack.frames.items.len == 0) return error.CallStackOverflow;
    const current_frame = self.frame_stack.frames.items[self.frame_stack.frames.items.len - 1];

    switch (byte) {
        0x25 => { // table.get
            const table_idx = try dec.readVarUint(u32);
            const idx_val = try self.popValue();
            const idx = try popTableOffset(idx_val);

            if (table_idx >= current_frame.module_instance.table_addrs.len) return error.InvalidTableAccess;
            const table_addr = current_frame.module_instance.table_addrs[table_idx];
            const table = &self.store.tables.items[table_addr];

            if (idx >= table.elements.len) return error.TableOutOfBounds;
            const elem = table.elements[idx];
            const val: Value = switch (table.ref_type) {
                .funcref => .{ .funcref = elem },
                .externref => .{ .externref = elem },
                .anyref => .{ .anyref = tableElemPtr(elem) },
                .eqref => .{ .eqref = tableElemPtr(elem) },
                .i31ref => .{ .i31ref = if (elem) |e| @as(u31, @truncate(e)) else 0 },
                .structref => .{ .structref = tableElemPtr(elem) },
                .arrayref => .{ .arrayref = tableElemPtr(elem) },
                .contref => .{ .contref = tableElemPtr(elem) },
            };
            try self.pushValue(val);
        },
        0x26 => { // table.set
            const table_idx = try dec.readVarUint(u32);
            const val = try self.popValue();
            const idx_val = try self.popValue();
            const idx = try popTableOffset(idx_val);

            if (table_idx >= current_frame.module_instance.table_addrs.len) return error.InvalidTableAccess;
            const table_addr = current_frame.module_instance.table_addrs[table_idx];
            const table = &self.store.tables.items[table_addr];

            if (idx >= table.elements.len) return error.TableOutOfBounds;
            const elem = try popTableValue(self, table, val);
            table.elements[idx] = elem;
            self.store.invalidateInlineCaches();
        },
        0xD0 => { // ref.null
            const ref_type = try dec.readHeapType();
            const val = switch (ref_type) {
                .funcref => Value{ .funcref = null },
                .externref => Value{ .externref = null },
                .anyref => Value{ .anyref = null },
                .eqref => Value{ .eqref = null },
                .i31ref => Value{ .i31ref = 0 },
                .structref => Value{ .structref = null },
                .arrayref => Value{ .arrayref = null },
                .contref => Value{ .contref = null },
            };
            try self.pushValue(val);
        },
        0xD1 => { // ref.is_null
            const ref_val = try self.popValue();
            const is_null = try refIsNull(ref_val);
            try self.pushValue(.{ .i32 = if (is_null) 1 else 0 });
        },
        0xD2 => { // ref.func
            const func_idx = try dec.readVarUint(u32);
            if (func_idx >= current_frame.module_instance.func_addrs.len) return error.ValidationError;
            const func_addr = current_frame.module_instance.func_addrs[func_idx];
            try self.pushValue(Value{ .funcref = func_addr });
        },
        0xD3 => { // ref.eq
            const v2 = try self.popValue();
            const v1 = try self.popValue();
            const eq = try refEq(v1, v2);
            try self.pushValue(.{ .i32 = eq });
        },
        0xD4 => { // ref.as_non_null
            const ref_val = try self.popValue();
            if (try refIsNull(ref_val)) return error.NullPointerDereference;
            try self.pushValue(ref_val);
        },
        0xFC => {
            const sub_op = try dec.readVarUint(u32);
            switch (sub_op) {
                0 => { // i32.trunc_sat_f32_s
                    const x = try self.popValue();
                    if (x != .f32) return error.TypeMismatch;
                    try self.pushValue(.{ .i32 = try wasmTruncSatS(i32, f32, x.f32) });
                },
                1 => { // i32.trunc_sat_f32_u
                    const x = try self.popValue();
                    if (x != .f32) return error.TypeMismatch;
                    try self.pushValue(.{ .i32 = @bitCast(try wasmTruncSatU(u32, f32, x.f32)) });
                },
                2 => { // i32.trunc_sat_f64_s
                    const x = try self.popValue();
                    if (x != .f64) return error.TypeMismatch;
                    try self.pushValue(.{ .i32 = try wasmTruncSatS(i32, f64, x.f64) });
                },
                3 => { // i32.trunc_sat_f64_u
                    const x = try self.popValue();
                    if (x != .f64) return error.TypeMismatch;
                    try self.pushValue(.{ .i32 = @bitCast(try wasmTruncSatU(u32, f64, x.f64)) });
                },
                4 => { // i64.trunc_sat_f32_s
                    const x = try self.popValue();
                    if (x != .f32) return error.TypeMismatch;
                    try self.pushValue(.{ .i64 = try wasmTruncSatS(i64, f32, x.f32) });
                },
                5 => { // i64.trunc_sat_f32_u
                    const x = try self.popValue();
                    if (x != .f32) return error.TypeMismatch;
                    try self.pushValue(.{ .i64 = @bitCast(try wasmTruncSatU(u64, f32, x.f32)) });
                },
                6 => { // i64.trunc_sat_f64_s
                    const x = try self.popValue();
                    if (x != .f64) return error.TypeMismatch;
                    try self.pushValue(.{ .i64 = try wasmTruncSatS(i64, f64, x.f64) });
                },
                7 => { // i64.trunc_sat_f64_u
                    const x = try self.popValue();
                    if (x != .f64) return error.TypeMismatch;
                    try self.pushValue(.{ .i64 = @bitCast(try wasmTruncSatU(u64, f64, x.f64)) });
                },
                8 => { // memory.init
                    const segment_index = try dec.readVarUint(u32);
                    const mem_idx = try dec.readVarUint(u32);

                    const n_val = try self.popValue();
                    const s_val = try self.popValue();
                    const d_val = try self.popValue();
                    const n = popMemSizeOrOffset(n_val, false) catch |err| return if (err == error.MemoryOutOfBounds) error.MemoryOutOfBounds else err;
                    const s = popMemSizeOrOffset(s_val, false) catch |err| return if (err == error.MemoryOutOfBounds) error.MemoryOutOfBounds else err;

                    const mem = try self.getMemory(mem_idx);
                    const d = try popMemSizeOrOffset(d_val, mem.limits.is_64);

                    if (segment_index >= current_frame.module_instance.module_datas.len) return error.ValidationError;
                    const s_end = std.math.add(usize, s, n) catch return error.MemoryOutOfBounds;
                    const d_end = std.math.add(usize, d, n) catch return error.MemoryOutOfBounds;

                    mem.shared_state.rwlock.lock();
                    defer mem.shared_state.rwlock.unlock();

                    if (current_frame.module_instance.dropped_datas[segment_index]) {
                        if (s_end > 0 or d_end > mem.data.len) return error.MemoryOutOfBounds;
                    } else {
                        const segment = current_frame.module_instance.module_datas[segment_index];
                        if (s_end > segment.init_data.len or d_end > mem.data.len) return error.MemoryOutOfBounds;
                        if (n > 0) {
                            @memcpy(mem.data[d..d_end], segment.init_data[s..s_end]);
                            mem.markMemoryWrite(d, n);
                        }
                    }
                },
                9 => { // data.drop
                    const segment_index = try dec.readVarUint(u32);
                    if (segment_index >= current_frame.module_instance.module_datas.len) return error.ValidationError;
                    current_frame.module_instance.dropped_datas[segment_index] = true;
                },
                10 => { // memory.copy
                    const dst_mem_idx = try dec.readVarUint(u32);
                    const src_mem_idx = try dec.readVarUint(u32);

                    const n_val = try self.popValue();
                    const s_val = try self.popValue();
                    const d_val = try self.popValue();

                    const dst_mem = try self.getMemory(dst_mem_idx);
                    const src_mem = try self.getMemory(src_mem_idx);

                    const n = try popMemSizeOrOffset(n_val, dst_mem.limits.is_64 and src_mem.limits.is_64);
                    const s = try popMemSizeOrOffset(s_val, src_mem.limits.is_64);
                    const d = try popMemSizeOrOffset(d_val, dst_mem.limits.is_64);

                    const s_end = std.math.add(usize, s, n) catch return error.MemoryOutOfBounds;
                    const d_end = std.math.add(usize, d, n) catch return error.MemoryOutOfBounds;

                    if (dst_mem.shared_state == src_mem.shared_state) {
                        dst_mem.shared_state.rwlock.lock();
                        defer dst_mem.shared_state.rwlock.unlock();
                        if (s_end > src_mem.data.len or d_end > dst_mem.data.len) return error.MemoryOutOfBounds;
                        if (n > 0) {
                            if (dst_mem.data.ptr == src_mem.data.ptr and d > s) {
                                std.mem.copyBackwards(u8, dst_mem.data[d..d_end], src_mem.data[s..s_end]);
                            } else {
                                std.mem.copyForwards(u8, dst_mem.data[d..d_end], src_mem.data[s..s_end]);
                            }
                            dst_mem.markMemoryWrite(d, n);
                        }
                    } else {
                        if (@intFromPtr(dst_mem.shared_state) < @intFromPtr(src_mem.shared_state)) {
                            dst_mem.shared_state.rwlock.lock();
                            src_mem.shared_state.rwlock.lock();
                        } else {
                            src_mem.shared_state.rwlock.lock();
                            dst_mem.shared_state.rwlock.lock();
                        }
                        defer {
                            dst_mem.shared_state.rwlock.unlock();
                            src_mem.shared_state.rwlock.unlock();
                        }
                        if (s_end > src_mem.data.len or d_end > dst_mem.data.len) return error.MemoryOutOfBounds;
                        if (n > 0) {
                            @memcpy(dst_mem.data[d..d_end], src_mem.data[s..s_end]);
                            dst_mem.markMemoryWrite(d, n);
                        }
                    }
                },
                11 => { // memory.fill
                    const mem_idx = try dec.readVarUint(u32);
                    const mem = try self.getMemory(mem_idx);

                    const n_val = try self.popValue();
                    const val_val = try self.popValue();
                    const d_val = try self.popValue();

                    if (val_val != .i32) return error.TypeMismatch;
                    const val = @as(u8, @intCast(val_val.i32 & 0xFF));

                    const n = try popMemSizeOrOffset(n_val, mem.limits.is_64);
                    const d = try popMemSizeOrOffset(d_val, mem.limits.is_64);
                    const d_end = std.math.add(usize, d, n) catch return error.MemoryOutOfBounds;

                    mem.shared_state.rwlock.lock();
                    defer mem.shared_state.rwlock.unlock();

                    if (d_end > mem.data.len) return error.MemoryOutOfBounds;
                    if (n > 0) {
                        @memset(mem.data[d..d_end], val);
                        mem.markMemoryWrite(d, n);
                    }
                },
                12 => { // table.init
                    const element_index = try dec.readVarUint(u32);
                    const table_idx = try dec.readVarUint(u32);

                    const n_val = try self.popValue();
                    const s_val = try self.popValue();
                    const d_val = try self.popValue();
                    const n = try popTableOffset(n_val);
                    const s = try popTableOffset(s_val);
                    const d = try popTableOffset(d_val);

                    if (table_idx >= current_frame.module_instance.table_addrs.len) return error.InvalidTableAccess;
                    const table_addr = current_frame.module_instance.table_addrs[table_idx];
                    const table = &self.store.tables.items[table_addr];

                    if (element_index >= current_frame.module_instance.module_elems.len) return error.ValidationError;
                    const s_end = std.math.add(usize, s, n) catch return error.TableOutOfBounds;
                    const d_end = std.math.add(usize, d, n) catch return error.TableOutOfBounds;

                    if (current_frame.module_instance.dropped_elems[element_index]) {
                        if (s_end > 0 or d_end > table.elements.len) return error.TableOutOfBounds;
                    } else {
                        const element = current_frame.module_instance.module_elems[element_index];
                        if (s_end > element.func_indices.len or d_end > table.elements.len) return error.TableOutOfBounds;
                        if (n > 0) {
                            for (0..n) |i| {
                                const elem_val: ?u32 = if (element.init_exprs.len > s + i and element.init_exprs[s + i].len > 0) blk: {
                                    const evaluated = try helpers.evaluateConstExpr(self.allocator, self.store, current_frame.module_instance, element.init_exprs[s + i]);
                                    break :blk switch (evaluated) {
                                        .funcref => |f| f,
                                        .externref => |e| e,
                                        else => null,
                                    };
                                } else if (element.is_null.len > s + i and element.is_null[s + i])
                                    null
                                else blk: {
                                    const f_idx = element.func_indices[s + i];
                                    if (f_idx >= current_frame.module_instance.func_addrs.len) return error.ValidationError;
                                    break :blk current_frame.module_instance.func_addrs[f_idx];
                                };
                                table.elements[d + i] = elem_val;
                            }
                            self.store.invalidateInlineCaches();
                        }
                    }
                },
                13 => { // elem.drop
                    const element_index = try dec.readVarUint(u32);
                    if (element_index >= current_frame.module_instance.module_elems.len) return error.ValidationError;
                    current_frame.module_instance.dropped_elems[element_index] = true;
                },
                14 => { // table.copy
                    const dest_idx = try dec.readVarUint(u32);
                    const src_idx = try dec.readVarUint(u32);

                    const n_val = try self.popValue();
                    const s_val = try self.popValue();
                    const d_val = try self.popValue();
                    const n = try popTableOffset(n_val);
                    const s = try popTableOffset(s_val);
                    const d = try popTableOffset(d_val);

                    if (dest_idx >= current_frame.module_instance.table_addrs.len or src_idx >= current_frame.module_instance.table_addrs.len) {
                        return error.InvalidTableAccess;
                    }
                    const dest_addr = current_frame.module_instance.table_addrs[dest_idx];
                    const src_addr = current_frame.module_instance.table_addrs[src_idx];
                    const dest_table = &self.store.tables.items[dest_addr];
                    const src_table = &self.store.tables.items[src_addr];

                    if (dest_table.ref_type != src_table.ref_type) return error.TypeMismatch;
                    const s_end = std.math.add(usize, s, n) catch return error.TableOutOfBounds;
                    const d_end = std.math.add(usize, d, n) catch return error.TableOutOfBounds;
                    if (s_end > src_table.elements.len or d_end > dest_table.elements.len) return error.TableOutOfBounds;

                    if (n > 0) {
                        if (dest_addr == src_addr and d > s) {
                            std.mem.copyBackwards(?u32, dest_table.elements[d..d_end], src_table.elements[s..s_end]);
                        } else {
                            std.mem.copyForwards(?u32, dest_table.elements[d..d_end], src_table.elements[s..s_end]);
                        }
                        self.store.invalidateInlineCaches();
                    }
                },
                15 => { // table.grow
                    const table_idx = try dec.readVarUint(u32);
                    const delta_val = try self.popValue();
                    if (delta_val != .i32) return error.TypeMismatch;
                    const delta_u32: u32 = @bitCast(delta_val.i32);
                    const val = try self.popValue();

                    if (table_idx >= current_frame.module_instance.table_addrs.len) return error.InvalidTableAccess;
                    const table_addr = current_frame.module_instance.table_addrs[table_idx];
                    const table = &self.store.tables.items[table_addr];

                    const init_val = try popTableValue(self, table, val);
                    const prev_size = try TableInstance.grow(self.allocator, table, delta_u32, init_val);
                    if (prev_size != -1) {
                        self.store.epoch +%= 1;
                        self.store.updateTelemetryHeap();
                    }
                    try self.pushValue(.{ .i32 = prev_size });
                },
                16 => { // table.size
                    const table_idx = try dec.readVarUint(u32);
                    if (table_idx >= current_frame.module_instance.table_addrs.len) return error.InvalidTableAccess;
                    const table_addr = current_frame.module_instance.table_addrs[table_idx];
                    const table = &self.store.tables.items[table_addr];
                    try self.pushValue(.{ .i32 = @bitCast(@as(u32, @intCast(table.elements.len))) });
                },
                17 => { // table.fill
                    const table_idx = try dec.readVarUint(u32);
                    const n_val = try self.popValue();
                    const val = try self.popValue();
                    const d_val = try self.popValue();
                    const n = try popTableOffset(n_val);
                    const d = try popTableOffset(d_val);

                    if (table_idx >= current_frame.module_instance.table_addrs.len) return error.InvalidTableAccess;
                    const table_addr = current_frame.module_instance.table_addrs[table_idx];
                    const table = &self.store.tables.items[table_addr];

                    const fill_val = try popTableValue(self, table, val);
                    const d_end = std.math.add(usize, d, n) catch return error.TableOutOfBounds;

                    if (d_end > table.elements.len) return error.TableOutOfBounds;
                    if (n > 0) {
                        @memset(table.elements[d..d_end], fill_val);
                        self.store.invalidateInlineCaches();
                    }
                },
                else => return error.ValidationError,
            }
        },
        else => return false,
    }

    return true;
}
