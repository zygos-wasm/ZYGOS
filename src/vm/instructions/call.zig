//! call.zig — Function call and invocation instructions (0x10 to 0x15)

const std = @import("std");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const decoder_mod = @import("../../decoder.zig");
const vm_module = @import("../../vm.zig");

const Value = types.Value;
const WasmError = errors.WasmError;
const Decoder = decoder_mod.Decoder;
const FuncType = types.FuncType;
const Interpreter = vm_module.Interpreter;
const invokeFunction = vm_module.invokeFunction;
const defaultValue = vm_module.defaultValue;

fn invokeNormalCall(
    self: *Interpreter,
    dec: *Decoder,
    jump_table: std.AutoHashMap(usize, usize),
    func_addr: u32,
    func_type: FuncType,
) WasmError!void {
    const args = try self.allocator.alloc(Value, func_type.params.len);
    defer self.allocator.free(args);
    var i: usize = func_type.params.len;
    while (i > 0) {
        i -= 1;
        args[i] = try self.popValue();
    }

    if (self.frame_stack.frames.items.len > 0) {
        self.frame_stack.frames.items[self.frame_stack.frames.items.len - 1].pc = self.current_pc;
    }

    const results = invokeFunction(self.allocator, self.store, func_addr, args) catch |err| {
        if (err == error.UncaughtException) {
            try self.handleExceptionPropagation(dec, jump_table);
            return;
        }
        if (err == error.Suspended or err == error.EpochDeadlineExceeded) {
            for (args) |arg| {
                self.pushValue(arg) catch {};
            }
        }
        return err;
    };
    defer self.allocator.free(results);

    for (results) |r| {
        try self.pushValue(r);
    }
}

fn invokeNormalCallOrRewind(
    self: *Interpreter,
    dec: *Decoder,
    jump_table: std.AutoHashMap(usize, usize),
    func_addr: u32,
    func_type: FuncType,
    call_opcode_pc: usize,
    trailing_val: ?Value,
) WasmError!void {
    invokeNormalCall(self, dec, jump_table, func_addr, func_type) catch |err| {
        if (err == error.Suspended or err == error.EpochDeadlineExceeded) {
            if (trailing_val) |tv| self.pushValue(tv) catch {};
            dec.pos = call_opcode_pc;
        }
        return err;
    };
}

fn clearControlFrames(self: *Interpreter) void {
    for (self.control_frames.items) |*cf| {
        if (cf.caught_exception) |*exc| {
            exc.deinit(self.allocator);
        }
        if (cf.catch_clauses.len > 0) {
            self.allocator.free(cf.catch_clauses);
        }
    }
    self.control_frames.shrinkRetainingCapacity(0);
}

fn performTailCall(
    self: *Interpreter,
    dec: *Decoder,
    jump_table: *std.AutoHashMap(usize, usize),
    results_len: *usize,
    func_addr: u32,
    func_type: FuncType,
) WasmError!void {
    // Keep common tail-call argument staging on the stack so tight return_call
    // loops perform zero heap alloc/free cycles per hop (avoiding millions of
    // SafeAllocator.captureStackTrace DWARF unwinds on macOS debug builds).
    var stack_args: [32]Value = undefined;
    var heap_args: ?[]Value = null;
    defer if (heap_args) |h| self.allocator.free(h);
    const args: []Value = if (func_type.params.len <= stack_args.len)
        stack_args[0..func_type.params.len]
    else blk: {
        const h = try self.allocator.alloc(Value, func_type.params.len);
        heap_args = h;
        break :blk h;
    };
    var i: usize = func_type.params.len;
    while (i > 0) {
        i -= 1;
        args[i] = try self.popValue();
    }

    const frame_depth = self.frame_stack.frames.items.len;
    if (frame_depth == 0) return error.CallStackOverflow;
    const base_stack: usize = if (self.control_frames.items.len > 0) self.control_frames.items[0].stack_size else 0;
    const target_func = self.store.funcs.items[func_addr];

    switch (target_func) {
        .host => {
            self.cleanLocalAllocations(frame_depth);
            clearControlFrames(self);
            self.stack.values.shrinkRetainingCapacity(base_stack);
            const results = try invokeFunction(self.allocator, self.store, func_addr, args);
            defer self.allocator.free(results);
            for (results) |r| {
                try self.pushValue(r);
            }
        },
        .wasm => |w| {
            var num_locals: usize = func_type.params.len;
            for (w.code.locals) |loc| {
                num_locals = std.math.add(usize, num_locals, loc.count) catch return error.IntegerOverflow;
            }
            if (num_locals > 65536) return error.IntegerOverflow;

            const top_frame = &self.frame_stack.frames.items[frame_depth - 1];
            if (num_locals != top_frame.locals.len) {
                if (self.allocator.resize(top_frame.locals, num_locals)) {
                    top_frame.locals.len = num_locals;
                } else {
                    const new_locals = try self.allocator.alloc(Value, num_locals);
                    self.allocator.free(top_frame.locals);
                    top_frame.locals = new_locals;
                }
            }

            self.cleanLocalAllocations(frame_depth);
            clearControlFrames(self);
            self.stack.values.shrinkRetainingCapacity(base_stack);

            self.store.active_instance = w.module_instance;
            top_frame.module_instance = w.module_instance;
            top_frame.pc = 0;
            top_frame.func_addr = func_addr;

            const locals = top_frame.locals;
            @memcpy(locals[0..func_type.params.len], args);
            var offset: usize = func_type.params.len;
            for (w.code.locals) |loc| {
                const def = defaultValue(loc.type);
                var k: usize = 0;
                while (k < loc.count) : (k += 1) {
                    locals[offset] = def;
                    offset += 1;
                }
            }

            try self.control_frames.append(self.allocator, .{
                .pc = std.math.maxInt(usize),
                .opcode = 0x02,
                .stack_size = base_stack,
                .arity = @intCast(func_type.results.len),
            });
            jump_table.* = w.jump_table;
            results_len.* = func_type.results.len;
            self.func_addr = func_addr;
            dec.* = Decoder.init(w.code.code);
            // Keep the module types attached so concrete ref.null values in
            // the tail-called body are born with their declared class.
            dec.module_types = w.module_instance.types;
        },
    }
}

pub fn executeCall(
    self: *Interpreter,
    byte: u8,
    dec: *Decoder,
    jump_table: *std.AutoHashMap(usize, usize),
    results_len: *usize,
) WasmError!bool {
    if (self.frame_stack.frames.items.len == 0) return error.CallStackOverflow;
    const current_frame = self.frame_stack.frames.items[self.frame_stack.frames.items.len - 1];
    const call_opcode_pc = dec.pos - 1;

    switch (byte) {
        0x10 => { // call
            const func_idx = try dec.readVarUint(u32);
            if (func_idx >= current_frame.module_instance.func_addrs.len) return error.ValidationError;
            const func_addr = current_frame.module_instance.func_addrs[func_idx];
            const target_func = self.store.funcs.items[func_addr];

            const func_type = switch (target_func) {
                .wasm => |w| w.type,
                .host => |h| h.type,
            };

            try invokeNormalCallOrRewind(self, dec, jump_table.*, func_addr, func_type, call_opcode_pc, null);
        },
        0x11 => { // call_indirect
            const type_idx = try dec.readVarUint(u32);
            const table_idx = try dec.readVarUint(u32);

            if (table_idx >= current_frame.module_instance.table_addrs.len) return error.InvalidTableAccess;
            const table_addr = current_frame.module_instance.table_addrs[table_idx];
            const table = self.store.tables.items[table_addr];

            const elem_idx_val = try self.popValue();
            if (elem_idx_val != .i32) return error.TypeMismatch;
            const elem_idx = elem_idx_val.i32;

            if (elem_idx < 0 or elem_idx >= table.elements.len) return error.TableOutOfBounds;
            const cond = @intFromBool(elem_idx >= 0 and elem_idx < table.elements.len);
            const mask = 0 -% @as(usize, cond);
            const safe_elem_idx = @as(usize, @intCast(elem_idx)) & mask;
            const func_addr = table.elements[safe_elem_idx] orelse return error.UninitializedElement;

            const target_func = self.store.funcs.items[func_addr];
            const func_type = switch (target_func) {
                .wasm => |w| w.type,
                .host => |h| h.type,
            };

            if (type_idx >= current_frame.module_instance.types.len) return error.ValidationError;
            const expected_type = switch (current_frame.module_instance.types[type_idx].def) {
                .func => |f| f,
                else => return error.ValidationError,
            };
            switch (target_func) {
                .wasm => |w| {
                    if (!types.CompositeType.areRecTypesEquivalent(
                        current_frame.module_instance.types,
                        type_idx,
                        w.module_instance.types,
                        w.type_idx,
                    )) return error.IndirectCallTypeMismatch;
                },
                .host => {
                    if (!expected_type.equals(func_type)) return error.IndirectCallTypeMismatch;
                },
            }

            try invokeNormalCallOrRewind(self, dec, jump_table.*, func_addr, func_type, call_opcode_pc, elem_idx_val);
        },
        0x14 => { // call_ref
            const type_idx = try dec.readVarUint(u32);
            const ref_val = try self.popValue();
            const func_addr = switch (ref_val) {
                .funcref => |f| f,
                else => return error.TypeMismatch,
            } orelse return error.NullPointerDereference;

            const target_func = self.store.funcs.items[func_addr];
            const func_type = switch (target_func) {
                .wasm => |w| w.type,
                .host => |h| h.type,
            };

            if (type_idx >= current_frame.module_instance.types.len) return error.ValidationError;
            const expected_type = switch (current_frame.module_instance.types[type_idx].def) {
                .func => |f| f,
                else => return error.ValidationError,
            };
            switch (target_func) {
                .wasm => |w| {
                    if (!types.CompositeType.areRecTypesEquivalent(
                        current_frame.module_instance.types,
                        type_idx,
                        w.module_instance.types,
                        w.type_idx,
                    )) return error.IndirectCallTypeMismatch;
                },
                .host => {
                    if (!expected_type.equals(func_type)) return error.IndirectCallTypeMismatch;
                },
            }

            try invokeNormalCallOrRewind(self, dec, jump_table.*, func_addr, func_type, call_opcode_pc, ref_val);
        },
        0x15 => { // return_call_ref
            const type_idx = try dec.readVarUint(u32);
            const ref_val = try self.popValue();
            const func_addr = switch (ref_val) {
                .funcref => |f| f,
                else => return error.TypeMismatch,
            } orelse return error.NullPointerDereference;

            const target_func = self.store.funcs.items[func_addr];
            const func_type = switch (target_func) {
                .wasm => |w| w.type,
                .host => |h| h.type,
            };

            if (type_idx >= current_frame.module_instance.types.len) return error.ValidationError;
            const expected_type = switch (current_frame.module_instance.types[type_idx].def) {
                .func => |f| f,
                else => return error.ValidationError,
            };
            switch (target_func) {
                .wasm => |w| {
                    if (!types.CompositeType.areRecTypesEquivalent(
                        current_frame.module_instance.types,
                        type_idx,
                        w.module_instance.types,
                        w.type_idx,
                    )) return error.IndirectCallTypeMismatch;
                },
                .host => {
                    if (!expected_type.equals(func_type)) return error.IndirectCallTypeMismatch;
                },
            }

            try performTailCall(self, dec, jump_table, results_len, func_addr, func_type);
        },
        0x12 => { // return_call
            const func_idx = try dec.readVarUint(u32);
            if (func_idx >= current_frame.module_instance.func_addrs.len) return error.ValidationError;
            const func_addr = current_frame.module_instance.func_addrs[func_idx];
            const target_func = self.store.funcs.items[func_addr];

            const func_type = switch (target_func) {
                .wasm => |w| w.type,
                .host => |h| h.type,
            };

            try performTailCall(self, dec, jump_table, results_len, func_addr, func_type);
        },
        0x13 => { // return_call_indirect
            const type_idx = try dec.readVarUint(u32);
            const table_idx = try dec.readVarUint(u32);

            if (table_idx >= current_frame.module_instance.table_addrs.len) return error.InvalidTableAccess;
            const table_addr = current_frame.module_instance.table_addrs[table_idx];
            const table = self.store.tables.items[table_addr];

            const elem_idx_val = try self.popValue();
            if (elem_idx_val != .i32) return error.TypeMismatch;
            const elem_idx = elem_idx_val.i32;

            if (elem_idx < 0 or elem_idx >= table.elements.len) return error.TableOutOfBounds;
            const cond = @intFromBool(elem_idx >= 0 and elem_idx < table.elements.len);
            const mask = 0 -% @as(usize, cond);
            const safe_elem_idx = @as(usize, @intCast(elem_idx)) & mask;
            const func_addr = table.elements[safe_elem_idx] orelse return error.UninitializedElement;

            const target_func = self.store.funcs.items[func_addr];
            const func_type = switch (target_func) {
                .wasm => |w| w.type,
                .host => |h| h.type,
            };

            if (type_idx >= current_frame.module_instance.types.len) return error.ValidationError;
            const expected_type = switch (current_frame.module_instance.types[type_idx].def) {
                .func => |f| f,
                else => return error.ValidationError,
            };
            switch (target_func) {
                .wasm => |w| {
                    if (!types.CompositeType.areRecTypesEquivalent(
                        current_frame.module_instance.types,
                        type_idx,
                        w.module_instance.types,
                        w.type_idx,
                    )) return error.IndirectCallTypeMismatch;
                },
                .host => {
                    if (!expected_type.equals(func_type)) return error.IndirectCallTypeMismatch;
                },
            }

            try performTailCall(self, dec, jump_table, results_len, func_addr, func_type);
        },
        else => return false,
    }

    return true;
}
