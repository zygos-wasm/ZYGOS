//! fx.zig — WebAssembly Effect Handlers / WasmFX instructions (0xE0 to 0xE6)

const std = @import("std");
const builtin = @import("builtin");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const decoder_mod = @import("../../decoder.zig");
const vm_module = @import("../../vm.zig");
const continuation_mod = @import("../continuation.zig");

const Value = types.Value;
const WasmError = errors.WasmError;
const Decoder = decoder_mod.Decoder;
const Interpreter = vm_module.Interpreter;
const ExceptionInstance = vm_module.ExceptionInstance;
const defaultValue = vm_module.defaultValue;
const Continuation = continuation_mod.Continuation;
const windows = continuation_mod.windows;
const getCurrentFiber = continuation_mod.getCurrentFiber;
const fiberEntryPoint = continuation_mod.fiberEntryPoint;
const switchNativeContext = continuation_mod.switchNativeContext;

const FxHandler = struct {
    kind: u8,
    tag_idx: u32,
    label_idx: u32,
};

fn handleSuspendedContinuation(
    self: *Interpreter,
    dec: *Decoder,
    jump_table: *std.AutoHashMap(usize, usize),
    handlers: []const FxHandler,
    returned_cont: *Continuation,
) WasmError!bool {
    var matched_handler: ?FxHandler = null;
    for (handlers) |h| {
        if (h.tag_idx == returned_cont.suspend_tag) {
            matched_handler = h;
            break;
        }
    }
    if (matched_handler) |h| {
        if (h.kind == 0x00) {
            const label_idx = h.label_idx;
            if (label_idx >= self.control_frames.items.len) return error.ValidationError;
            const target_frame = self.control_frames.items[self.control_frames.items.len - 1 - label_idx];
            const target = jump_table.get(target_frame.pc) orelse return error.ValidationError;

            self.stack.values.shrinkRetainingCapacity(target_frame.stack_size);

            for (returned_cont.suspend_values) |v| {
                try self.pushValue(v);
            }
            try self.pushValue(.{ .contref = returned_cont });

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
            try self.pushValue(.{ .contref = returned_cont });
        }
        return true;
    }
    return error.Suspended;
}

pub fn executeFx(
    self: *Interpreter,
    byte: u8,
    dec: *Decoder,
    jump_table: *std.AutoHashMap(usize, usize),
) WasmError!bool {
    if (self.frame_stack.frames.items.len == 0) return error.CallStackOverflow;
    const current_frame = self.frame_stack.frames.items[self.frame_stack.frames.items.len - 1];

    switch (byte) {
        0xE0 => { // cont.new $ct
            const ct = try dec.readVarUint(u32);
            if (ct >= current_frame.module_instance.types.len) return error.ValidationError;
            const func_val = try self.popValue();
            if (func_val != .funcref) return error.TypeMismatch;
            const func_addr = func_val.funcref orelse return error.NullPointerDereference;
            if (func_addr >= self.store.funcs.items.len) return error.ValidationError;
            const wasm_func = switch (self.store.funcs.items[func_addr]) {
                .wasm => |*w| w,
                .host => return error.ValidationError,
            };

            var num_locals: usize = wasm_func.type.params.len;
            for (wasm_func.code.locals) |loc| {
                num_locals = std.math.add(usize, num_locals, loc.count) catch return error.IntegerOverflow;
            }
            if (num_locals > 65536) return error.IntegerOverflow;

            const locals = try self.allocator.alloc(Value, num_locals);
            var transfer_locals: ?[]Value = locals;
            defer if (transfer_locals) |tl| self.allocator.free(tl);

            @memset(locals, .{ .i32 = 0 });
            var offset: usize = wasm_func.type.params.len;
            for (wasm_func.code.locals) |loc| {
                const def = defaultValue(loc.type);
                var i: usize = 0;
                while (i < loc.count) : (i += 1) {
                    locals[offset] = def;
                    offset += 1;
                }
            }

            var interp = try self.allocator.create(Interpreter);
            interp.* = Interpreter.init(self.allocator, self.store, func_addr);
            var transfer_interp: ?*Interpreter = interp;
            defer if (transfer_interp) |ti| {
                ti.deinit();
                self.allocator.destroy(ti);
            };

            try interp.frame_stack.frames.append(self.allocator, .{
                .module_instance = wasm_func.module_instance,
                .locals = locals,
            });
            transfer_locals = null;

            const cont = try self.allocator.create(Continuation);
            cont.* = .{
                .ct_idx = ct,
                .interpreter = interp,
                .is_interpreter_allocated = true,
                .state = .created,
                .func_addr = func_addr,
                .allocator = self.allocator,
            };
            transfer_interp = null;
            errdefer {
                cont.deinit();
                self.allocator.destroy(cont);
            }
            try self.store.continuations.append(self.allocator, cont);

            try self.pushValue(.{ .contref = cont });
        },
        0xE1 => { // cont.bind $ct $ct'
            const ct = try dec.readVarUint(u32);
            const ct_prime = try dec.readVarUint(u32);
            if (ct >= current_frame.module_instance.types.len or ct_prime >= current_frame.module_instance.types.len) {
                return error.ValidationError;
            }
            const sig = switch (current_frame.module_instance.types[ct].def) {
                .func => |f| f,
                else => return error.ValidationError,
            };
            const sig_prime = switch (current_frame.module_instance.types[ct_prime].def) {
                .func => |f| f,
                else => return error.ValidationError,
            };
            if (sig_prime.params.len > sig.params.len) return error.ValidationError;
            const bound_count = sig.params.len - sig_prime.params.len;

            const bound_args = try self.allocator.alloc(Value, bound_count);
            defer self.allocator.free(bound_args);
            var b_idx: usize = bound_count;
            while (b_idx > 0) {
                b_idx -= 1;
                bound_args[b_idx] = try self.popValue();
            }

            const cont_val = try self.popValue();
            if (cont_val != .contref) return error.TypeMismatch;
            const cont: *Continuation = @ptrCast(@alignCast(cont_val.contref orelse return error.NullPointerDereference));
            if (cont.state != .created) return error.ValidationError;
            if (cont.interpreter.frame_stack.frames.items.len == 0) return error.ValidationError;
            const frame_locals = cont.interpreter.frame_stack.frames.items[0].locals;
            if (cont.bound_count + bound_count > frame_locals.len) return error.ValidationError;

            for (bound_args, 0..) |arg, i| {
                frame_locals[cont.bound_count + i] = arg;
            }
            cont.bound_count += bound_count;

            try self.pushValue(.{ .contref = cont });
        },
        0xE2 => { // suspend $t
            const t = try dec.readVarUint(u32);
            const tag_sig = try self.getInterpreterTagType(t);
            const cont = self.store.active_continuation orelse return error.ValidationError;

            const vals = try self.allocator.alloc(Value, tag_sig.params.len);
            var transfer_vals: ?[]Value = vals;
            defer if (transfer_vals) |tv| self.allocator.free(tv);
            var idx: usize = tag_sig.params.len;
            while (idx > 0) {
                idx -= 1;
                vals[idx] = try self.popValue();
            }

            if (cont.is_suspend_values_allocated and cont.suspend_values.len > 0) {
                self.allocator.free(cont.suspend_values);
            }
            cont.suspend_tag = current_frame.module_instance.tag_addrs[t];
            cont.suspend_values = vals;
            cont.is_suspend_values_allocated = true;
            cont.state = .suspended;
            transfer_vals = null;

            if (comptime builtin.os.tag == .windows) {
                const main = cont.main_fiber orelse return error.ValidationError;
                windows.SwitchToFiber(main);
                if (self.throw_on_resume) {
                    self.throw_on_resume = false;
                    self.is_suspended = false;
                    try self.handleExceptionPropagation(dec, jump_table.*);
                }
                return true;
            } else {
                const main_ctx = cont.main_context orelse return error.ValidationError;
                switchNativeContext(&cont.context, main_ctx);
                if (self.throw_on_resume) {
                    self.throw_on_resume = false;
                    self.is_suspended = false;
                    try self.handleExceptionPropagation(dec, jump_table.*);
                }
                return true;
            }
        },
        0xE3, 0xE4, 0xE5 => { // resume $ct hdl*, resume_throw $ct $e hdl*, resume_throw_ref $ct hdl*
            const ct = try dec.readVarUint(u32);
            if (ct >= current_frame.module_instance.types.len) return error.ValidationError;
            var e: u32 = 0;
            if (byte == 0xE4) {
                e = try dec.readVarUint(u32);
            }

            const num_handlers = try dec.readVarUint(u32);
            if (num_handlers > dec.data.len - dec.pos or num_handlers > 1024) return error.ValidationError;
            const handlers = try self.allocator.alloc(FxHandler, num_handlers);
            defer self.allocator.free(handlers);
            var h_idx: u32 = 0;
            while (h_idx < num_handlers) : (h_idx += 1) {
                const kind = try dec.readByte();
                if (kind == 0x00) {
                    const tag_idx = try dec.readVarUint(u32);
                    const label_idx = try dec.readVarUint(u32);
                    if (tag_idx >= current_frame.module_instance.tag_addrs.len) return error.ValidationError;
                    handlers[h_idx] = .{ .kind = 0x00, .tag_idx = current_frame.module_instance.tag_addrs[tag_idx], .label_idx = label_idx };
                } else {
                    const tag_idx = try dec.readVarUint(u32);
                    if (tag_idx >= current_frame.module_instance.tag_addrs.len) return error.ValidationError;
                    handlers[h_idx] = .{ .kind = 0x01, .tag_idx = current_frame.module_instance.tag_addrs[tag_idx], .label_idx = 0 };
                }
            }

            const sig = switch (current_frame.module_instance.types[ct].def) {
                .func => |f| f,
                else => return error.ValidationError,
            };

            const args = try self.allocator.alloc(Value, sig.params.len);
            defer self.allocator.free(args);
            var idx: usize = sig.params.len;
            while (idx > 0) {
                idx -= 1;
                args[idx] = try self.popValue();
            }

            const cont_val = try self.popValue();
            if (cont_val != .contref) return error.TypeMismatch;
            const cont: *Continuation = @ptrCast(@alignCast(cont_val.contref orelse return error.NullPointerDereference));
            if (cont.state == .returned) return error.ValidationError;
            var returned_cont = cont;

            if (byte == 0xE4) {
                if (e >= current_frame.module_instance.tag_addrs.len) return error.ValidationError;
                const tag_addr = current_frame.module_instance.tag_addrs[e];
                const tag_sig = try self.getInterpreterTagType(e);
                const vals_e = try self.allocator.alloc(Value, tag_sig.params.len);
                var transfer_vals_e: ?[]Value = vals_e;
                defer if (transfer_vals_e) |tv| self.allocator.free(tv);
                var idx_e: usize = tag_sig.params.len;
                while (idx_e > 0) {
                    idx_e -= 1;
                    vals_e[idx_e] = try self.popValue();
                }
                const exc = ExceptionInstance{
                    .tag_addr = tag_addr,
                    .values = vals_e,
                };
                if (self.store.active_exception) |*old| {
                    old.deinit(self.allocator);
                }
                self.store.active_exception = exc;
                transfer_vals_e = null;
                cont.interpreter.throw_on_resume = true;
            } else if (byte == 0xE5) {
                const exn_val = try self.popValue();
                const is_null = switch (exn_val) {
                    .anyref => |r| r == null,
                    .externref => |ext| ext == null,
                    .funcref => |f| f == null,
                    .eqref => |r| r == null,
                    .structref => |s| s == null,
                    .arrayref => |a| a == null,
                    .contref => |c| c == null,
                    else => false,
                };
                if (is_null) return error.NullPointerDereference;
                cont.interpreter.throw_on_resume = true;
            }

            if (cont.state == .created) {
                if (cont.interpreter.frame_stack.frames.items.len == 0) return error.ValidationError;
                const frame_locals = cont.interpreter.frame_stack.frames.items[0].locals;
                if (cont.bound_count + args.len > frame_locals.len) return error.ValidationError;
                for (args, 0..) |arg, i| {
                    frame_locals[cont.bound_count + i] = arg;
                }
            } else if (cont.state == .suspended) {
                for (args) |arg| {
                    try cont.interpreter.pushValue(arg);
                }
            }

            if (comptime builtin.os.tag == .windows) {
                if (cont.state == .created) {
                    cont.fiber = windows.CreateFiber(1024 * 1024, fiberEntryPoint, cont) orelse return error.SystemResources;
                }

                var main_f = getCurrentFiber();
                if (windows.IsThreadAFiber() == 0) {
                    main_f = windows.ConvertThreadToFiber(null);
                }
                if (main_f == null) return error.SystemResources;
                cont.main_fiber = main_f;

                const prev_cont = self.store.active_continuation;
                self.store.active_continuation = cont;

                windows.SwitchToFiber(cont.fiber orelse return error.ValidationError);

                returned_cont = self.store.active_continuation orelse cont;
                self.store.active_continuation = prev_cont;
            } else {
                if (cont.state == .created) {
                    try cont.initPosixFiber();
                }
                cont.main_context = &cont.parent_context;

                const prev_cont = self.store.active_continuation;
                self.store.active_continuation = cont;

                switchNativeContext(&cont.parent_context, &cont.context);

                returned_cont = self.store.active_continuation orelse cont;
                self.store.active_continuation = prev_cont;
            }

            if (returned_cont.interpreter.last_error) |err| {
                returned_cont.interpreter.last_error = null;
                return err;
            }

            if (returned_cont.state == .suspended) {
                return try handleSuspendedContinuation(self, dec, jump_table, handlers, returned_cont);
            }

            returned_cont.state = .returned;
            const results = try self.allocator.alloc(Value, sig.results.len);
            defer self.allocator.free(results);
            var r_idx: usize = sig.results.len;
            while (r_idx > 0) {
                r_idx -= 1;
                results[r_idx] = try returned_cont.interpreter.popValue();
            }
            for (results) |r| {
                try self.pushValue(r);
            }
        },
        0xE6 => { // switch $ct1 $t
            const ct = try dec.readVarUint(u32);
            const t = try dec.readVarUint(u32);
            if (ct >= current_frame.module_instance.types.len) return error.ValidationError;

            const cont_val = try self.popValue();
            if (cont_val != .contref) return error.TypeMismatch;
            const cont: *Continuation = @ptrCast(@alignCast(cont_val.contref orelse return error.NullPointerDereference));
            if (cont.state == .returned) return error.ValidationError;

            const tag_sig = try self.getInterpreterTagType(t);
            const vals = try self.allocator.alloc(Value, tag_sig.params.len);
            var transfer_vals: ?[]Value = vals;
            defer if (transfer_vals) |tv| self.allocator.free(tv);
            var idx: usize = tag_sig.params.len;
            while (idx > 0) {
                idx -= 1;
                vals[idx] = try self.popValue();
            }

            if (cont.state == .created) {
                if (cont.interpreter.frame_stack.frames.items.len == 0) return error.ValidationError;
                const frame_locals = cont.interpreter.frame_stack.frames.items[0].locals;
                if (cont.bound_count + vals.len > frame_locals.len) return error.ValidationError;
                for (vals, 0..) |arg, i| {
                    frame_locals[cont.bound_count + i] = arg;
                }
            } else if (cont.state == .suspended) {
                for (vals) |v| {
                    try cont.interpreter.pushValue(v);
                }
            }

            const current_cont = self.store.active_continuation orelse return error.ValidationError;
            if (current_cont.is_suspend_values_allocated and current_cont.suspend_values.len > 0) {
                self.allocator.free(current_cont.suspend_values);
            }
            current_cont.suspend_tag = current_frame.module_instance.tag_addrs[t];
            current_cont.suspend_values = vals;
            current_cont.is_suspend_values_allocated = true;
            current_cont.state = .suspended;
            transfer_vals = null;

            if (comptime builtin.os.tag == .windows) {
                if (cont.state == .created) {
                    cont.fiber = windows.CreateFiber(1024 * 1024, fiberEntryPoint, cont) orelse return error.SystemResources;
                }

                cont.main_fiber = current_cont.main_fiber;
                self.store.active_continuation = cont;

                windows.SwitchToFiber(cont.fiber orelse return error.ValidationError);
                if (self.throw_on_resume) {
                    self.throw_on_resume = false;
                    self.is_suspended = false;
                    try self.handleExceptionPropagation(dec, jump_table.*);
                }
                return true;
            } else {
                if (cont.state == .created) {
                    try cont.initPosixFiber();
                }
                cont.main_context = current_cont.main_context;
                self.store.active_continuation = cont;

                switchNativeContext(&current_cont.context, &cont.context);
                if (self.throw_on_resume) {
                    self.throw_on_resume = false;
                    self.is_suspended = false;
                    try self.handleExceptionPropagation(dec, jump_table.*);
                }
                return true;
            }
        },

        else => return false,
    }

    return true;
}
