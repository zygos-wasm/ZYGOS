//! eh.zig — WebAssembly exception unwinding and try_table/try dispatch for Interpreter

const std = @import("std");
const errors = @import("../../errors.zig");
const decoder = @import("../../decoder.zig");

const WasmError = errors.WasmError;
const Decoder = decoder.Decoder;

pub fn handleExceptionPropagation(self: anytype, dec: *Decoder, jump_table: std.AutoHashMap(usize, usize)) WasmError!void {
    const exc = self.store.active_exception orelse return error.ValidationError;
    if (self.frame_stack.frames.items.len == 0) return error.CallStackOverflow;
    const current_frame = self.frame_stack.frames.items[self.frame_stack.frames.items.len - 1];

    var i: usize = self.control_frames.items.len;
    while (i > 0) {
        i -= 1;
        const frame = &self.control_frames.items[i];
        if (frame.opcode == 0x1F) { // try_table
            for (frame.catch_clauses) |clause| {
                const matched = switch (clause.kind) {
                    0x00, 0x01 => clause.tag_idx < current_frame.module_instance.tag_addrs.len and
                        current_frame.module_instance.tag_addrs[clause.tag_idx] == exc.tag_addr,
                    0x02, 0x03 => true,
                    else => false,
                };
                if (matched) {
                    if (clause.label_idx >= i) return error.ValidationError;
                    const target_idx = i - 1 - clause.label_idx;
                    for (self.control_frames.items[target_idx + 1 ..]) |*unwound| {
                        if (unwound.caught_exception) |*caught| {
                            caught.deinit(self.allocator);
                        }
                        if (unwound.catch_clauses.len > 0) {
                            self.allocator.free(unwound.catch_clauses);
                        }
                    }
                    self.control_frames.shrinkRetainingCapacity(target_idx + 1);
                    const target_frame = self.control_frames.items[target_idx];
                    var target = jump_table.get(target_frame.pc) orelse return error.ValidationError;
                    if (target_frame.opcode == 0x04 and target > 0 and dec.data[target - 1] == 0x05) {
                        target = jump_table.get(target - 1) orelse return error.ValidationError;
                    } else if (target_frame.opcode == 0x06) {
                        while (target < dec.data.len and (dec.data[target] == 0x07 or dec.data[target] == 0x19 or dec.data[target] == 0x18)) {
                            target = jump_table.get(target) orelse return error.ValidationError;
                        }
                    }
                    self.stack.values.shrinkRetainingCapacity(target_frame.stack_size);
                    if (clause.kind == 0x00 or clause.kind == 0x01) {
                        for (exc.values) |v| {
                            try self.pushValue(v);
                        }
                    }
                    if (clause.kind == 0x01 or clause.kind == 0x03) {
                        try self.pushValue(.{ .anyref = @ptrFromInt(1) });
                    }
                    // Every clause kind consumes the object. The
                    // ref kinds hand the guest the sentinel
                    // reference above, a plain value that does not
                    // alias the object, so the slot is cleared
                    // exactly like the by-value kinds: a caught
                    // exception stays caught, and nothing
                    // downstream can mistake the retained object
                    // for one still in flight.
                    var mut_exc = exc;
                    mut_exc.deinit(self.allocator);
                    self.store.active_exception = null;
                    if (target_frame.opcode != 0x03) {
                        const popped = self.control_frames.pop().?;
                        if (popped.caught_exception) |*caught| {
                            var mc = caught.*;
                            mc.deinit(self.allocator);
                        }
                        if (popped.catch_clauses.len > 0) {
                            self.allocator.free(popped.catch_clauses);
                        }
                    }
                    dec.pos = target;
                    return;
                }
            }
        } else if (frame.opcode == 0x06) { // try block
            const target = jump_table.get(frame.pc) orelse return error.ValidationError;
            if (target < dec.data.len and dec.data[target] == 0x18) { // delegate
                var temp_dec = Decoder.init(dec.data);
                temp_dec.pos = target + 1;
                const delegate_depth = try temp_dec.readVarUint(u32);
                if (delegate_depth >= i) break;
                i -= delegate_depth;
                continue;
            }
            for (self.control_frames.items[i + 1 ..]) |*unwound| {
                if (unwound.caught_exception) |*caught| {
                    caught.deinit(self.allocator);
                }
                if (unwound.catch_clauses.len > 0) {
                    self.allocator.free(unwound.catch_clauses);
                }
            }
            self.control_frames.shrinkRetainingCapacity(i + 1);
            const try_frame = &self.control_frames.items[i];
            self.stack.values.shrinkRetainingCapacity(try_frame.stack_size);
            if (try_frame.caught_exception) |*old_caught| {
                old_caught.deinit(self.allocator);
            }
            try_frame.caught_exception = exc;
            self.store.active_exception = null;
            dec.pos = target;
            return;
        }
    }
    return error.UncaughtException;
}
