//! memory.zig — WebAssembly memory instructions (0x28 to 0x40)

const std = @import("std");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const decoder_mod = @import("../../decoder.zig");
const vm_module = @import("../../vm.zig");

const Value = types.Value;
const WasmError = errors.WasmError;
const Decoder = decoder_mod.Decoder;
const Interpreter = vm_module.Interpreter;
const PAGE_SIZE = vm_module.PAGE_SIZE;

pub fn executeMemory(
    self: *Interpreter,
    byte: u8,
    dec: *Decoder,
) WasmError!bool {
    switch (byte) {
        // Memory loads
        0x28 => { // i32.load
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(i32, access.mem, access.address);
            try self.pushValue(.{ .i32 = val });
        },
        0x29 => { // i64.load
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(i64, access.mem, access.address);
            try self.pushValue(.{ .i64 = val });
        },
        0x2A => { // f32.load
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(u32, access.mem, access.address);
            try self.pushValue(.{ .f32 = @bitCast(val) });
        },
        0x2B => { // f64.load
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(u64, access.mem, access.address);
            try self.pushValue(.{ .f64 = @bitCast(val) });
        },
        0x2C => { // i32.load8_s
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(i8, access.mem, access.address);
            try self.pushValue(.{ .i32 = val });
        },
        0x2D => { // i32.load8_u
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(u8, access.mem, access.address);
            try self.pushValue(.{ .i32 = val });
        },
        0x2E => { // i32.load16_s
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(i16, access.mem, access.address);
            try self.pushValue(.{ .i32 = val });
        },
        0x2F => { // i32.load16_u
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(u16, access.mem, access.address);
            try self.pushValue(.{ .i32 = val });
        },
        0x30 => { // i64.load8_s
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(i8, access.mem, access.address);
            try self.pushValue(.{ .i64 = val });
        },
        0x31 => { // i64.load8_u
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(u8, access.mem, access.address);
            try self.pushValue(.{ .i64 = val });
        },
        0x32 => { // i64.load16_s
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(i16, access.mem, access.address);
            try self.pushValue(.{ .i64 = val });
        },
        0x33 => { // i64.load16_u
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(u16, access.mem, access.address);
            try self.pushValue(.{ .i64 = val });
        },
        0x34 => { // i64.load32_s
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(i32, access.mem, access.address);
            try self.pushValue(.{ .i64 = val });
        },
        0x35 => { // i64.load32_u
            const base_val = try self.popValue();
            const access = try self.getMemAccess(dec, base_val);
            const val = try self.readMemory(u32, access.mem, access.address);
            try self.pushValue(.{ .i64 = val });
        },

        // Memory stores
        0x36 => { // i32.store
            const val = try self.popValue();
            const base_val = try self.popValue();
            if (val != .i32) return error.TypeMismatch;
            const access = try self.getMemAccess(dec, base_val);
            try self.writeMemory(i32, access.mem, access.address, val.i32);
        },
        0x37 => { // i64.store
            const val = try self.popValue();
            const base_val = try self.popValue();
            if (val != .i64) return error.TypeMismatch;
            const access = try self.getMemAccess(dec, base_val);
            try self.writeMemory(i64, access.mem, access.address, val.i64);
        },
        0x38 => { // f32.store
            const val = try self.popValue();
            const base_val = try self.popValue();
            if (val != .f32) return error.TypeMismatch;
            const access = try self.getMemAccess(dec, base_val);
            try self.writeMemory(u32, access.mem, access.address, @bitCast(val.f32));
        },
        0x39 => { // f64.store
            const val = try self.popValue();
            const base_val = try self.popValue();
            if (val != .f64) return error.TypeMismatch;
            const access = try self.getMemAccess(dec, base_val);
            try self.writeMemory(u64, access.mem, access.address, @bitCast(val.f64));
        },
        0x3A => { // i32.store8
            const val = try self.popValue();
            const base_val = try self.popValue();
            if (val != .i32) return error.TypeMismatch;
            const access = try self.getMemAccess(dec, base_val);
            try self.writeMemory(u8, access.mem, access.address, @intCast(val.i32 & 0xFF));
        },
        0x3B => { // i32.store16
            const val = try self.popValue();
            const base_val = try self.popValue();
            if (val != .i32) return error.TypeMismatch;
            const access = try self.getMemAccess(dec, base_val);
            try self.writeMemory(u16, access.mem, access.address, @intCast(val.i32 & 0xFFFF));
        },
        0x3C => { // i64.store8
            const val = try self.popValue();
            const base_val = try self.popValue();
            if (val != .i64) return error.TypeMismatch;
            const access = try self.getMemAccess(dec, base_val);
            try self.writeMemory(u8, access.mem, access.address, @intCast(val.i64 & 0xFF));
        },
        0x3D => { // i64.store16
            const val = try self.popValue();
            const base_val = try self.popValue();
            if (val != .i64) return error.TypeMismatch;
            const access = try self.getMemAccess(dec, base_val);
            try self.writeMemory(u16, access.mem, access.address, @intCast(val.i64 & 0xFFFF));
        },
        0x3E => { // i64.store32
            const val = try self.popValue();
            const base_val = try self.popValue();
            if (val != .i64) return error.TypeMismatch;
            const access = try self.getMemAccess(dec, base_val);
            try self.writeMemory(u32, access.mem, access.address, @intCast(val.i64 & 0xFFFFFFFF));
        },

        // Memory size & grow
        0x3F => { // memory.size
            const mem_idx = try dec.readVarUint(u32);
            const mem = try self.getMemory(mem_idx);
            const pages = @divExact(mem.data.len, PAGE_SIZE);
            if (mem.limits.is_64) {
                try self.pushValue(.{ .i64 = @intCast(pages) });
            } else {
                try self.pushValue(.{ .i32 = @intCast(pages) });
            }
        },
        0x40 => { // memory.grow
            const mem_idx = try dec.readVarUint(u32);
            const mem = try self.getMemory(mem_idx);
            const delta_val = try self.popValue();
            if (mem.limits.is_64) {
                if (delta_val != .i64) return error.TypeMismatch;
                const delta = delta_val.i64;
                if (delta < 0) {
                    try self.pushValue(.{ .i64 = -1 });
                } else {
                    const prev_pages = try mem.grow(self.allocator, @intCast(delta));
                    if (prev_pages != -1) {
                        self.store.epoch +%= 1;
                        self.store.updateTelemetryLinearMem();
                        self.store.updateTelemetryHeap();
                    }
                    try self.pushValue(.{ .i64 = prev_pages });
                }
            } else {
                if (delta_val != .i32) return error.TypeMismatch;
                const delta = delta_val.i32;
                if (delta < 0) {
                    try self.pushValue(.{ .i32 = -1 });
                } else {
                    const prev_pages = try mem.grow(self.allocator, @intCast(delta));
                    if (prev_pages != -1) {
                        self.store.epoch +%= 1;
                        self.store.updateTelemetryLinearMem();
                        self.store.updateTelemetryHeap();
                    }
                    try self.pushValue(.{ .i32 = @intCast(prev_pages) });
                }
            }
        },

        else => return false,
    }

    return true;
}
