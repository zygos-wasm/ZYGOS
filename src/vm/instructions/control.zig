//! control.zig — Control flow branching instructions (0x00 to 0x0F)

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
const ExceptionInstance = vm_module.ExceptionInstance;
const CatchClause = @import("../types.zig").CatchClause;
const unwind = @import("../cross_boundary_unwind.zig");
const parseBlockSig = helpers.parseBlockSig;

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

pub fn executeControl(
    self: *Interpreter,
    byte: u8,
    dec: *Decoder,
    jump_table: *std.AutoHashMap(usize, usize),
    hotness_counter: *u32,
    osr_threshold: u32,
) WasmError!bool {
    if (self.frame_stack.frames.items.len == 0) return error.CallStackOverflow;
    const current_frame = self.frame_stack.frames.items[self.frame_stack.frames.items.len - 1];

    switch (byte) {
        0x00 => { // unreachable
            return error.UnreachableInstruction;
        },
        0x01 => {}, // nop
        0x02 => { // block
            const block_pc = dec.pos - 1;
            const sig = try parseBlockSig(dec, current_frame.module_instance);
            const base_stack = std.math.sub(usize, self.stack.values.items.len, sig.params) catch return error.ValidationError;
            try self.control_frames.append(self.allocator, .{
                .pc = block_pc,
                .opcode = 0x02,
                .stack_size = base_stack,
                .arity = sig.results,
            });
        },
        0x03 => { // loop
            const loop_pc = dec.pos - 1;
            const sig = try parseBlockSig(dec, current_frame.module_instance);
            const base_stack = std.math.sub(usize, self.stack.values.items.len, sig.params) catch return error.ValidationError;
            try self.control_frames.append(self.allocator, .{
                .pc = loop_pc,
                .opcode = 0x03,
                .stack_size = base_stack,
                .arity = sig.params,
            });
        },
        0x04 => { // if
            const if_pc = dec.pos - 1;
            const sig = try parseBlockSig(dec, current_frame.module_instance);
            const cond = try self.popValue();
            if (cond != .i32) return error.TypeMismatch;
            self.recordPgoBranch(current_frame.module_instance, if_pc, cond.i32 != 0);

            const base_stack = std.math.sub(usize, self.stack.values.items.len, sig.params) catch return error.ValidationError;
            try self.control_frames.append(self.allocator, .{
                .pc = if_pc,
                .opcode = 0x04,
                .stack_size = base_stack,
                .arity = sig.results,
            });

            if (cond.i32 == 0) {
                const target = jump_table.get(if_pc) orelse return error.ValidationError;
                if (target > 0 and dec.data[target - 1] == 0x05) {
                    self.control_frames.items[self.control_frames.items.len - 1].opcode = 0x05;
                    self.control_frames.items[self.control_frames.items.len - 1].pc = target - 1;
                } else {
                    _ = self.control_frames.pop();
                }
                dec.pos = target;
            }
        },
        0x05 => { // else
            if (self.control_frames.items.len == 0) return error.ValidationError;
            const frame_idx = self.control_frames.items.len - 1;
            const if_frame = &self.control_frames.items[frame_idx];
            if (if_frame.opcode != 0x04) return error.ValidationError;

            if_frame.opcode = 0x05;
            const else_pc = dec.pos - 1;
            if_frame.pc = else_pc;

            _ = self.control_frames.pop();
            const target = jump_table.get(else_pc) orelse return error.ValidationError;
            dec.pos = target;
        },
        0x06, 0x1F => { // try, try_table
            const try_pc = dec.pos - 1;
            const sig = try parseBlockSig(dec, current_frame.module_instance);
            var clauses: []const CatchClause = &.{};
            if (byte == 0x1F) {
                const catch_count = try dec.readVarUint(u32);
                if (catch_count > 1024) return error.ValidationError;
                if (catch_count > 0) {
                    const allocated = try self.allocator.alloc(CatchClause, catch_count);
                    errdefer self.allocator.free(allocated);
                    var c_idx: u32 = 0;
                    while (c_idx < catch_count) : (c_idx += 1) {
                        const kind = try dec.readByte();
                        var tag_idx: u32 = 0;
                        if (kind == 0x00 or kind == 0x01) {
                            tag_idx = try dec.readVarUint(u32);
                        }
                        const label_idx = try dec.readVarUint(u32);
                        allocated[c_idx] = .{
                            .kind = kind,
                            .tag_idx = tag_idx,
                            .label_idx = label_idx,
                        };
                    }
                    clauses = allocated;
                }
            }
            errdefer if (clauses.len > 0) self.allocator.free(clauses);
            const base_stack = std.math.sub(usize, self.stack.values.items.len, sig.params) catch return error.ValidationError;
            try self.control_frames.append(self.allocator, .{
                .pc = try_pc,
                .opcode = byte,
                .stack_size = base_stack,
                .arity = sig.results,
                .try_pc = try_pc,
                .catch_clauses = clauses,
            });
        },
        0x07 => { // catch
            const tag_idx = try dec.readVarUint(u32);
            if (self.control_frames.items.len == 0) return error.ValidationError;
            const frame_idx = self.control_frames.items.len - 1;
            const try_frame = &self.control_frames.items[frame_idx];

            if (try_frame.opcode == 0x07 or try_frame.opcode == 0x19) {
                var target = try_frame.pc;
                while (jump_table.get(target)) |t| {
                    target = t;
                    if (target == 0 or dec.data[target - 1] == 0x0B) break;
                }
                dec.pos = target;
                return true;
            }

            if (try_frame.caught_exception) |exc| {
                if (tag_idx >= current_frame.module_instance.tag_addrs.len) return error.ValidationError;
                const expected_tag_addr = current_frame.module_instance.tag_addrs[tag_idx];
                if (exc.tag_addr == expected_tag_addr) {
                    for (exc.values) |v| {
                        try self.pushValue(v);
                    }
                    try_frame.opcode = 0x07;
                    try_frame.pc = self.current_pc;
                } else {
                    const next_target = jump_table.get(self.current_pc) orelse return error.ValidationError;
                    if (next_target < dec.data.len and (dec.data[next_target] == 0x07 or dec.data[next_target] == 0x19)) {
                        try_frame.pc = next_target;
                        dec.pos = next_target;
                    } else {
                        const popped = self.control_frames.pop().?;
                        if (popped.catch_clauses.len > 0) {
                            self.allocator.free(popped.catch_clauses);
                        }
                        if (self.store.active_exception) |*old| {
                            old.deinit(self.allocator);
                        }
                        self.store.active_exception = popped.caught_exception;
                        try self.handleExceptionPropagation(dec, jump_table.*);
                    }
                }
            } else {
                if (try_frame.opcode != 0x06) return error.ValidationError;
                const popped = self.control_frames.pop().?;
                if (popped.catch_clauses.len > 0) {
                    self.allocator.free(popped.catch_clauses);
                }
                var target = popped.pc;
                while (jump_table.get(target)) |t| {
                    target = t;
                    if (target == 0 or dec.data[target - 1] == 0x0B) break;
                }
                dec.pos = target;
            }
        },
        0x08 => { // throw
            const tag_idx = try dec.readVarUint(u32);
            if (tag_idx >= current_frame.module_instance.tag_addrs.len) return error.ValidationError;
            const tag_addr = current_frame.module_instance.tag_addrs[tag_idx];
            if (tag_addr >= self.store.tags.items.len) return error.ValidationError;
            const tag_inst = self.store.tags.items[tag_addr];
            if (tag_inst.type.type_idx >= current_frame.module_instance.types.len) return error.ValidationError;
            const tag_sig = current_frame.module_instance.types[tag_inst.type.type_idx];
            const tag_params_len = switch (tag_sig.def) {
                .func => |f| f.params.len,
                else => return error.ValidationError,
            };

            // Buffer ownership: while the exception has not been delivered to the Store,
            // an error frees vals/st; after delivery, the one who frees is the
            // Store (without the lock, the propagation error caused a double-free).
            var posse_local = true;
            const vals = try self.allocator.alloc(Value, tag_params_len);
            errdefer if (posse_local) self.allocator.free(vals);
            var i: usize = tag_params_len;
            while (i > 0) {
                i -= 1;
                vals[i] = try self.popValue();
            }

            // The exception trace comes from the unwinder (captureStackTrace): these are the
            // real interpreter frames, from the top to the bottom of the stack.
            var guest_trace = try unwind.captureStackTrace(self.allocator, self, tag_idx);
            defer guest_trace.deinit();
            const st = try self.allocator.alloc(usize, guest_trace.frames.len);
            errdefer if (posse_local) self.allocator.free(st);
            for (guest_trace.frames, 0..) |quadro, qi| {
                st[qi] = quadro.pc;
            }

            const exc = ExceptionInstance{
                .tag_addr = tag_addr,
                .values = vals,
                .stack_trace = st,
            };
            if (self.store.active_exception) |*old| {
                old.deinit(self.allocator);
            }
            self.store.active_exception = exc;
            posse_local = false;
            if (self.exception_unwind_stack) |eus| {
                eus.throwException(tag_addr, vals) catch {};
            }
            try self.handleExceptionPropagation(dec, jump_table.*);
            return true;
        },
        0x09 => { // rethrow
            const label_idx = try dec.readVarUint(u32);
            if (label_idx >= self.control_frames.items.len) return error.ValidationError;
            const target_frame = self.control_frames.items[self.control_frames.items.len - 1 - label_idx];
            if (target_frame.opcode != 0x07 and target_frame.opcode != 0x19) return error.ValidationError;
            const exc = target_frame.caught_exception orelse return error.ValidationError;

            // Ownership of the cloned values: until the exception is handed
            // to the store, an error frees the clone; after the handoff the
            // store is the only owner (without this guard, a failed
            // propagation left the store pointing at freed memory).
            var posse_local = true;
            const cloned_vals = try self.allocator.alloc(Value, exc.values.len);
            errdefer if (posse_local) self.allocator.free(cloned_vals);
            @memcpy(cloned_vals, exc.values);

            const new_exc = ExceptionInstance{
                .tag_addr = exc.tag_addr,
                .values = cloned_vals,
            };
            if (self.store.active_exception) |*old| {
                old.deinit(self.allocator);
            }
            self.store.active_exception = new_exc;
            posse_local = false;
            if (self.exception_unwind_stack) |eus| {
                eus.rethrowCurrent() catch {};
            }
            try self.handleExceptionPropagation(dec, jump_table.*);
            return true;
        },
        0x18 => { // delegate
            _ = try dec.readVarUint(u32);
            if (self.control_frames.items.len == 0) return error.ValidationError;
            var popped = self.control_frames.pop().?;
            if (popped.caught_exception) |*exc| {
                exc.deinit(self.allocator);
            }
            if (popped.catch_clauses.len > 0) {
                self.allocator.free(popped.catch_clauses);
            }
            if (self.control_frames.items.len == 0) {
                return true;
            }
        },
        0x19 => { // catch_all
            if (self.control_frames.items.len == 0) return error.ValidationError;
            const frame_idx = self.control_frames.items.len - 1;
            const try_frame = &self.control_frames.items[frame_idx];

            if (try_frame.opcode == 0x07 or try_frame.opcode == 0x19) {
                var target = try_frame.pc;
                while (jump_table.get(target)) |t| {
                    target = t;
                    if (target == 0 or dec.data[target - 1] == 0x0B) break;
                }
                dec.pos = target;
                return true;
            }

            if (try_frame.caught_exception) |exc| {
                _ = exc;
                try_frame.opcode = 0x19;
                try_frame.pc = self.current_pc;
            } else {
                if (try_frame.opcode != 0x06) return error.ValidationError;
                const popped = self.control_frames.pop().?;
                if (popped.catch_clauses.len > 0) {
                    self.allocator.free(popped.catch_clauses);
                }
                var target = popped.pc;
                while (jump_table.get(target)) |t| {
                    target = t;
                    if (target == 0 or dec.data[target - 1] == 0x0B) break;
                }
                dec.pos = target;
            }
        },
        0x0B => { // end
            if (self.control_frames.items.len == 0) return error.ValidationError;
            var popped = self.control_frames.pop().?;
            if (popped.catch_clauses.len > 0) {
                self.allocator.free(popped.catch_clauses);
            }

            if (popped.opcode == 0x06) {
                if (popped.caught_exception) |exc| {
                    if (self.store.active_exception) |*old| {
                        old.deinit(self.allocator);
                    }
                    self.store.active_exception = exc;
                    try self.handleExceptionPropagation(dec, jump_table.*);
                    return true;
                }
            } else if (popped.opcode == 0x07 or popped.opcode == 0x19) {
                if (popped.caught_exception) |*exc| {
                    exc.deinit(self.allocator);
                }
            }

            if (self.control_frames.items.len == 0) {
                return true;
            }
        },
        0x0C => { // br
            const label_idx = try dec.readVarUint(u32);
            if (label_idx >= self.control_frames.items.len) return error.ValidationError;
            const target_frame = self.control_frames.items[self.control_frames.items.len - 1 - label_idx];
            const target = try resolveBranchTarget(target_frame, dec.data, jump_table);

            const arity = target_frame.arity;
            var saved_vals = try self.allocator.alloc(Value, arity);
            defer self.allocator.free(saved_vals);

            var i: usize = arity;
            while (i > 0) {
                i -= 1;
                saved_vals[i] = try self.popValue();
            }

            self.stack.values.shrinkRetainingCapacity(target_frame.stack_size);

            for (saved_vals) |v| {
                try self.pushValue(v);
            }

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

            if (target <= self.current_pc) {
                hotness_counter.* +|= 1;
                if (hotness_counter.* >= osr_threshold) {
                    if (self.store.osr_callback) |cb| {
                        const osr_res = cb(self.store, self, target);
                        if (osr_res) {
                            return true;
                        }
                    }
                }
            }

            dec.pos = target;
        },
        0x0D => { // br_if
            const br_if_pc = dec.pos - 1;
            const label_idx = try dec.readVarUint(u32);
            const cond = try self.popValue();
            if (cond != .i32) return error.TypeMismatch;
            self.recordPgoBranch(current_frame.module_instance, br_if_pc, cond.i32 != 0);

            if (cond.i32 != 0) {
                if (label_idx >= self.control_frames.items.len) return error.ValidationError;
                const target_frame = self.control_frames.items[self.control_frames.items.len - 1 - label_idx];
                const target = try resolveBranchTarget(target_frame, dec.data, jump_table);

                const arity = target_frame.arity;
                var saved_vals = try self.allocator.alloc(Value, arity);
                defer self.allocator.free(saved_vals);

                var i: usize = arity;
                while (i > 0) {
                    i -= 1;
                    saved_vals[i] = try self.popValue();
                }

                self.stack.values.shrinkRetainingCapacity(target_frame.stack_size);

                for (saved_vals) |v| {
                    try self.pushValue(v);
                }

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

                if (target <= self.current_pc) {
                    hotness_counter.* +|= 1;
                    if (hotness_counter.* >= osr_threshold) {
                        if (self.store.osr_callback) |cb| {
                            const osr_res = cb(self.store, self, target);
                            if (osr_res) {
                                return true;
                            }
                        }
                    }
                }

                dec.pos = target;
            }
        },
        0x0E => { // br_table
            const target_count = try dec.readVarUint(u32);
            var targets = try self.allocator.alloc(u32, target_count);
            defer self.allocator.free(targets);
            var i: u32 = 0;
            while (i < target_count) : (i += 1) {
                targets[i] = try dec.readVarUint(u32);
            }
            const default_target = try dec.readVarUint(u32);

            const selector = try self.popValue();
            if (selector != .i32) return error.TypeMismatch;

            const label_idx = if (selector.i32 >= 0 and selector.i32 < target_count)
                targets[@intCast(selector.i32)]
            else
                default_target;

            if (label_idx >= self.control_frames.items.len) return error.ValidationError;
            const target_frame = self.control_frames.items[self.control_frames.items.len - 1 - label_idx];
            const target = try resolveBranchTarget(target_frame, dec.data, jump_table);

            const arity = target_frame.arity;
            var saved_vals = try self.allocator.alloc(Value, arity);
            defer self.allocator.free(saved_vals);

            var k: usize = arity;
            while (k > 0) {
                k -= 1;
                saved_vals[k] = try self.popValue();
            }

            self.stack.values.shrinkRetainingCapacity(target_frame.stack_size);

            for (saved_vals) |v| {
                try self.pushValue(v);
            }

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

            if (target <= self.current_pc) {
                hotness_counter.* +|= 1;
                if (hotness_counter.* >= osr_threshold) {
                    if (self.store.osr_callback) |cb| {
                        const osr_res = cb(self.store, self, target);
                        if (osr_res) {
                            return true;
                        }
                    }
                }
            }

            dec.pos = target;
        },
        0x0F => { // return
            if (self.control_frames.items.len == 0) return error.ValidationError;
            const target_frame = self.control_frames.items[0];
            const target = jump_table.get(target_frame.pc) orelse return error.ValidationError;

            const arity = target_frame.arity;
            var saved_vals = try self.allocator.alloc(Value, arity);
            defer self.allocator.free(saved_vals);

            var i: usize = arity;
            while (i > 0) {
                i -= 1;
                saved_vals[i] = try self.popValue();
            }

            self.stack.values.shrinkRetainingCapacity(target_frame.stack_size);

            for (saved_vals) |v| {
                try self.pushValue(v);
            }

            while (self.control_frames.items.len > 0) {
                var popped = self.control_frames.pop().?;
                if (popped.caught_exception) |*exc| {
                    exc.deinit(self.allocator);
                }
                if (popped.catch_clauses.len > 0) {
                    self.allocator.free(popped.catch_clauses);
                }
            }

            dec.pos = target;
        },
        0xD5 => { // br_on_null
            const label_idx = try dec.readVarUint(u32);
            const ref_val = try self.popValue();
            const is_null = switch (ref_val) {
                .funcref => |f| f == null,
                .externref => |e| e == null,
                .anyref => |r| r == null,
                .eqref => |r| r == null,
                .i31ref => false,
                .structref => |s| s == null,
                .arrayref => |a| a == null,
                .contref => |c| c == null,
                else => return error.TypeMismatch,
            };
            if (is_null) {
                if (label_idx >= self.control_frames.items.len) return error.ValidationError;
                const target_frame = self.control_frames.items[self.control_frames.items.len - 1 - label_idx];
                const target = try resolveBranchTarget(target_frame, dec.data, jump_table);

                const arity = target_frame.arity;
                var saved_vals = try self.allocator.alloc(Value, arity);
                defer self.allocator.free(saved_vals);

                var i: usize = arity;
                while (i > 0) {
                    i -= 1;
                    saved_vals[i] = try self.popValue();
                }

                self.stack.values.shrinkRetainingCapacity(target_frame.stack_size);

                for (saved_vals) |v| {
                    try self.pushValue(v);
                }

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
                try self.pushValue(ref_val);
            }
        },
        0xD6 => { // br_on_non_null
            const label_idx = try dec.readVarUint(u32);
            const ref_val = try self.popValue();
            const is_null = switch (ref_val) {
                .funcref => |f| f == null,
                .externref => |e| e == null,
                .anyref => |r| r == null,
                .eqref => |r| r == null,
                .i31ref => false,
                .structref => |s| s == null,
                .arrayref => |a| a == null,
                .contref => |c| c == null,
                else => return error.TypeMismatch,
            };
            if (!is_null) {
                if (label_idx >= self.control_frames.items.len) return error.ValidationError;
                const target_frame = self.control_frames.items[self.control_frames.items.len - 1 - label_idx];
                const target = try resolveBranchTarget(target_frame, dec.data, jump_table);

                try self.pushValue(ref_val);

                const arity = target_frame.arity;
                var saved_vals = try self.allocator.alloc(Value, arity);
                defer self.allocator.free(saved_vals);

                var i: usize = arity;
                while (i > 0) {
                    i -= 1;
                    saved_vals[i] = try self.popValue();
                }

                self.stack.values.shrinkRetainingCapacity(target_frame.stack_size);

                for (saved_vals) |v| {
                    try self.pushValue(v);
                }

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
            }
        },
        else => return false,
    }

    return true;
}
