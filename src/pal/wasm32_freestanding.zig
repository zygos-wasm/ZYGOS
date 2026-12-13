// Platform Abstraction Layer - WASM32 Freestanding Implementation
const std = @import("std");
const builtin = @import("builtin");

pub const Wasm32FreestandingPAL = struct {
    pub const CONSOLE_BUFFER_BYTES: usize = 8192;
    var static_cycle_counter: u64 = 0;
    var console_buffer: [CONSOLE_BUFFER_BYTES]u8 = @splat(0);
    var console_buf_pos: usize = 0;
    var last_trap_code: u32 = 0;
    var last_trap_address: usize = 0;

    pub var cycle_step_ns: u64 = 1;

    pub fn setCycleStepNs(step: u64) void {
        cycle_step_ns = step;
    }

    pub fn getTimestampNs() i128 {
        static_cycle_counter += cycle_step_ns;
        // Configurable virtual clock step in freestanding environment
        return @intCast(static_cycle_counter);
    }

    pub fn writeConsole(bytes: []const u8) void {
        for (bytes) |b| {
            if (console_buf_pos < console_buffer.len) {
                console_buffer[console_buf_pos] = b;
                console_buf_pos += 1;
            } else {
                // Wrap ring-buffer if overflow occurs
                console_buf_pos = 0;
                console_buffer[console_buf_pos] = b;
                console_buf_pos += 1;
            }
        }
    }

    pub fn writeErr(bytes: []const u8) void {
        writeConsole(bytes);
    }

    pub fn recordTrap(code: u32, address: usize) void {
        last_trap_code = code;
        last_trap_address = address;
        writeConsole("[PAL-WASM32-TRAP]");
    }

    pub fn getLastTrapCode() u32 {
        return last_trap_code;
    }

    pub fn getLastTrapAddress() usize {
        return last_trap_address;
    }

    pub fn clearLastTrap() void {
        last_trap_code = 0;
        last_trap_address = 0;
    }

    pub fn handleTrap(code: u32, address: usize) void {
        recordTrap(code, address);
        if (comptime builtin.cpu.arch.isWasm()) {
            unreachable;
        }
    }

    pub fn getConsoleOutput() []const u8 {
        return console_buffer[0..console_buf_pos];
    }

    pub fn clearConsoleBuffer() void {
        console_buf_pos = 0;
    }
};
