//! atomic.zig — WebAssembly Threads and Atomic Memory instructions (0xFE)

const std = @import("std");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const decoder_mod = @import("../../decoder.zig");
const vm_module = @import("../../vm.zig");
const guest_tls = @import("../guest_tls.zig");

const Value = types.Value;
const WasmError = errors.WasmError;
const Decoder = decoder_mod.Decoder;
const Interpreter = vm_module.Interpreter;
const getAtomicAddr = Interpreter.getAtomicAddr;

pub fn executeAtomic(
    self: *Interpreter,
    byte: u8,
    dec: *Decoder,
) WasmError!bool {
    if (byte != 0xFE) return false;
    if (self.frame_stack.frames.items.len == 0) return error.CallStackOverflow;
    const current_frame = self.frame_stack.frames.items[self.frame_stack.frames.items.len - 1];

    const sub_op = try dec.readVarUint(u32);
    if (sub_op == 0x03) { // atomic.fence
        _ = try dec.readByte();
        var fence_dummy: u8 = 0;
        _ = @atomicRmw(u8, &fence_dummy, .Xchg, 1, .seq_cst);
        return true;
    } else if (sub_op == 0x50) { // thread.spawn (custom extension, preserving 0x11 for i64.atomic.load)
        const func_idx = try dec.readVarUint(u32);
        const active_inst = current_frame.module_instance;
        if (func_idx >= active_inst.func_addrs.len) return error.ValidationError;
        const func_addr = active_inst.func_addrs[func_idx];
        const wasm_func = self.store.funcs.items[func_addr];
        const target_sig = switch (wasm_func) {
            .wasm => |w| w.type,
            .host => |h| h.type,
        };

        var arg: ?i32 = null;
        if (target_sig.params.len == 1) {
            const val = try self.popValue();
            if (val != .i32) return error.TypeMismatch;
            arg = val.i32;
        }

        const tid = try self.store.thread_manager.spawn(self.allocator, self.store, active_inst, func_idx, arg);
        try self.pushValue(.{ .i32 = tid });
    } else if (sub_op == 0x51) { // thread.tls_base (custom extension)
        const active_inst = current_frame.module_instance;
        const base = self.store.thread_manager.tlsBaseFor(self.thread_id, active_inst) orelse
            guest_tls.staticBase(self.store, active_inst);
        if (active_inst.mem_addrs.len > 0) {
            const mem = self.store.mems.items[active_inst.mem_addrs[0]];
            if (mem.limits.is_64) {
                try self.pushValue(.{ .i64 = @intCast(base) });
            } else {
                try self.pushValue(.{ .i32 = @intCast(base) });
            }
        } else {
            try self.pushValue(.{ .i32 = 0 });
        }
    } else {
        // Spec memarg order: align, then the memory index when the 0x40
        // flag is set (multi-memory), then the offset.
        const align_val = try dec.readVarUint(u32);
        const mem_idx = if ((align_val & 0x40) != 0) try dec.readVarUint(u32) else 0;
        const offset = try dec.readVarUint(u64);
        const mem = try self.getMemory(mem_idx);

        switch (sub_op) {
            0x00 => { // memory.atomic.notify
                const count = try self.popValue();
                const addr = try self.popValue();
                if (count != .i32) return error.TypeMismatch;
                const address = try getAtomicAddr(mem, addr, offset);

                const num_woken = try self.notifyMemory(mem, address, count.i32);
                try self.pushValue(.{ .i32 = num_woken });
            },
            0x01 => { // memory.atomic.wait32
                const timeout = try self.popValue();
                const expected = try self.popValue();
                const addr = try self.popValue();
                if (timeout != .i64 or expected != .i32) return error.TypeMismatch;
                if (!mem.limits.shared) return error.InvalidMemoryAccess;
                const address = try getAtomicAddr(mem, addr, offset);

                const status = try self.waitMemory(i32, mem, address, expected.i32, timeout.i64);
                try self.pushValue(.{ .i32 = status });
            },
            0x02 => { // memory.atomic.wait64
                const timeout = try self.popValue();
                const expected = try self.popValue();
                const addr = try self.popValue();
                if (timeout != .i64 or expected != .i64) return error.TypeMismatch;
                if (!mem.limits.shared) return error.InvalidMemoryAccess;
                const address = try getAtomicAddr(mem, addr, offset);

                const status = try self.waitMemory(i64, mem, address, expected.i64, timeout.i64);
                try self.pushValue(.{ .i32 = status });
            },
            0x10 => { // i32.atomic.load
                const addr = try self.popValue();
                const address = try getAtomicAddr(mem, addr, offset);
                const val = try self.readMemoryAtomic(i32, mem, address);
                try self.pushValue(.{ .i32 = val });
            },
            0x11 => { // i64.atomic.load
                const addr = try self.popValue();
                const address = try getAtomicAddr(mem, addr, offset);
                const val = try self.readMemoryAtomic(i64, mem, address);
                try self.pushValue(.{ .i64 = val });
            },
            0x12 => { // i32.atomic.load8_u
                const addr = try self.popValue();
                const address = try getAtomicAddr(mem, addr, offset);
                const val = try self.readMemoryAtomic(u8, mem, address);
                try self.pushValue(.{ .i32 = @as(i32, val) });
            },
            0x13 => { // i32.atomic.load16_u
                const addr = try self.popValue();
                const address = try getAtomicAddr(mem, addr, offset);
                const val = try self.readMemoryAtomic(u16, mem, address);
                try self.pushValue(.{ .i32 = @as(i32, val) });
            },
            0x14 => { // i64.atomic.load8_u
                const addr = try self.popValue();
                const address = try getAtomicAddr(mem, addr, offset);
                const val = try self.readMemoryAtomic(u8, mem, address);
                try self.pushValue(.{ .i64 = @as(i64, val) });
            },
            0x15 => { // i64.atomic.load16_u
                const addr = try self.popValue();
                const address = try getAtomicAddr(mem, addr, offset);
                const val = try self.readMemoryAtomic(u16, mem, address);
                try self.pushValue(.{ .i64 = @as(i64, val) });
            },
            0x16 => { // i64.atomic.load32_u
                const addr = try self.popValue();
                const address = try getAtomicAddr(mem, addr, offset);
                const val = try self.readMemoryAtomic(u32, mem, address);
                try self.pushValue(.{ .i64 = @as(i64, val) });
            },
            0x17 => { // i32.atomic.store
                const val = try self.popValue();
                const addr = try self.popValue();
                if (val != .i32) return error.TypeMismatch;
                const address = try getAtomicAddr(mem, addr, offset);
                try self.writeMemoryAtomic(i32, mem, address, val.i32);
            },
            0x18 => { // i64.atomic.store
                const val = try self.popValue();
                const addr = try self.popValue();
                if (val != .i64) return error.TypeMismatch;
                const address = try getAtomicAddr(mem, addr, offset);
                try self.writeMemoryAtomic(i64, mem, address, val.i64);
            },
            0x19 => { // i32.atomic.store8
                const val = try self.popValue();
                const addr = try self.popValue();
                if (val != .i32) return error.TypeMismatch;
                const address = try getAtomicAddr(mem, addr, offset);
                try self.writeMemoryAtomic(u8, mem, address, @intCast(val.i32 & 0xFF));
            },
            0x1A => { // i32.atomic.store16
                const val = try self.popValue();
                const addr = try self.popValue();
                if (val != .i32) return error.TypeMismatch;
                const address = try getAtomicAddr(mem, addr, offset);
                try self.writeMemoryAtomic(u16, mem, address, @intCast(val.i32 & 0xFFFF));
            },
            0x1B => { // i64.atomic.store8
                const val = try self.popValue();
                const addr = try self.popValue();
                if (val != .i64) return error.TypeMismatch;
                const address = try getAtomicAddr(mem, addr, offset);
                try self.writeMemoryAtomic(u8, mem, address, @intCast(val.i64 & 0xFF));
            },
            0x1C => { // i64.atomic.store16
                const val = try self.popValue();
                const addr = try self.popValue();
                if (val != .i64) return error.TypeMismatch;
                const address = try getAtomicAddr(mem, addr, offset);
                try self.writeMemoryAtomic(u16, mem, address, @intCast(val.i64 & 0xFFFF));
            },
            0x1D => { // i64.atomic.store32
                const val = try self.popValue();
                const addr = try self.popValue();
                if (val != .i64) return error.TypeMismatch;
                const address = try getAtomicAddr(mem, addr, offset);
                try self.writeMemoryAtomic(u32, mem, address, @intCast(val.i64 & 0xFFFFFFFF));
            },

            // RMW i32 operations
            0x1E, 0x20, 0x21, 0x25, 0x27, 0x28, 0x2C, 0x2E, 0x2F, 0x33, 0x35, 0x36, 0x3A, 0x3C, 0x3D, 0x41, 0x43, 0x44 => {
                const val = try self.popValue();
                const addr = try self.popValue();
                if (val != .i32) return error.TypeMismatch;
                const address = try getAtomicAddr(mem, addr, offset);

                const res = try self.rmwMemoryAtomicI32(sub_op, mem, address, val.i32);
                try self.pushValue(.{ .i32 = res });
            },

            // RMW i64 operations
            0x1F, 0x22, 0x23, 0x24, 0x26, 0x29, 0x2A, 0x2B, 0x2D, 0x30, 0x31, 0x32, 0x34, 0x37, 0x38, 0x39, 0x3B, 0x3E, 0x3F, 0x40, 0x42, 0x45, 0x46, 0x47 => {
                const val = try self.popValue();
                const addr = try self.popValue();
                if (val != .i64) return error.TypeMismatch;
                const address = try getAtomicAddr(mem, addr, offset);

                const res = try self.rmwMemoryAtomicI64(sub_op, mem, address, val.i64);
                try self.pushValue(.{ .i64 = res });
            },

            // cmpxchg i32 operations
            0x48, 0x4A, 0x4B => {
                const replacement = try self.popValue();
                const expected = try self.popValue();
                const addr = try self.popValue();
                if (replacement != .i32 or expected != .i32) return error.TypeMismatch;
                const address = try getAtomicAddr(mem, addr, offset);

                const res = try self.cmpxchgMemoryAtomicI32(sub_op, mem, address, expected.i32, replacement.i32);
                // Guest lock via cmpxchg (0->held / held->0) feeds the deadlock
                // detector's wait graph, when it exists.
                if (sub_op == 0x48 and res == expected.i32) {
                    if (self.store.deadlock_detector) |graph| {
                        if (expected.i32 == 0 and replacement.i32 != 0) {
                            graph.recordAcquire(self.thread_id, address) catch {};
                        } else if (expected.i32 != 0 and replacement.i32 == 0) {
                            graph.recordRelease(self.thread_id, address);
                        }
                    }
                }
                try self.pushValue(.{ .i32 = res });
            },

            // cmpxchg i64 operations
            0x49, 0x4C, 0x4D, 0x4E => {
                const replacement = try self.popValue();
                const expected = try self.popValue();
                const addr = try self.popValue();
                if (replacement != .i64 or expected != .i64) return error.TypeMismatch;
                const address = try getAtomicAddr(mem, addr, offset);

                const res = try self.cmpxchgMemoryAtomicI64(sub_op, mem, address, expected.i64, replacement.i64);
                // Same guest lock record, at 64-bit width.
                if (sub_op == 0x49 and res == expected.i64) {
                    if (self.store.deadlock_detector) |graph| {
                        if (expected.i64 == 0 and replacement.i64 != 0) {
                            graph.recordAcquire(self.thread_id, address) catch {};
                        } else if (expected.i64 != 0 and replacement.i64 == 0) {
                            graph.recordRelease(self.thread_id, address);
                        }
                    }
                }
                try self.pushValue(.{ .i64 = res });
            },

            else => return error.ValidationError,
        }
    }

    return true;
}
