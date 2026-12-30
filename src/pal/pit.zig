//! pit.zig — Intel 8254 Programmable Interval Timer (PIT) & TSC Calibration
//!
//! Calibrates x86_64 Time Stamp Counter (TSC) against PIT Channel 2 (port 0x42)
//! to obtain exact CPU clock frequency and wall-clock nanoseconds in Ring 0 Long Mode.

const std = @import("std");
const builtin = @import("builtin");

pub const PIT_CHANNEL0_DATA: u16 = 0x40;
pub const PIT_CHANNEL2_DATA: u16 = 0x42;
pub const PIT_COMMAND_REG: u16 = 0x43;
pub const SYSTEM_PORT_B: u16 = 0x61;

pub const PIT_BASE_FREQUENCY_HZ: u64 = 1193182;
pub const CALIBRATION_TICKS: u16 = 11932; // ~10 milliseconds (1193182 / 100)

pub const is_bare_metal = builtin.cpu.arch == .x86_64 and (builtin.os.tag == .freestanding or builtin.os.tag == .uefi);

inline fn inb(port: u16) u8 {
    if (comptime is_bare_metal) {
        var val: u8 = 0;
        asm volatile ("inb %[port], %[val]"
            : [val] "={al}" (val),
            : [port] "{dx}" (port),
        );
        return val;
    }
    return 0;
}

inline fn outb(port: u16, val: u8) void {
    if (comptime is_bare_metal) {
        asm volatile ("outb %[val], %[port]"
            :
            : [val] "{al}" (val),
              [port] "{dx}" (port),
            : .{ .memory = true });
    }
}

inline fn readTsc() u64 {
    if (comptime builtin.cpu.arch == .x86_64) {
        var low: u32 = 0;
        var high: u32 = 0;
        asm volatile (
            \\lfence
            \\rdtsc
            \\lfence
            : [low] "={eax}" (low),
              [high] "={edx}" (high),
            :
            : .{ .memory = true });
        return (@as(u64, high) << 32) | low;
    }
    return 0;
}

pub var global_cpu_freq_hz: u64 = 2_000_000_000; // Default 2.0 GHz fallback

inline fn loadFreqHz() u64 {
    if (comptime builtin.single_threaded or @sizeOf(usize) < 8) {
        return global_cpu_freq_hz;
    }
    return @atomicLoad(u64, &global_cpu_freq_hz, .acquire);
}

inline fn storeFreqHz(val: u64) void {
    if (comptime builtin.single_threaded or @sizeOf(usize) < 8) {
        global_cpu_freq_hz = val;
        return;
    }
    @atomicStore(u64, &global_cpu_freq_hz, val, .release);
}

/// Calibrates TSC using Intel 8254 PIT Channel 2 over a 10ms window
pub fn calibrateTsc() u64 {
    if (comptime !is_bare_metal) {
        return loadFreqHz();
    }

    // 1. Program PIT Channel 2: Mode 0 (interrupt on terminal count), binary, lobyte/hibyte
    // Control Word: 10 (Channel 2) | 11 (Access Lo/Hi) | 000 (Mode 0) | 0 (Binary) = 0xB0
    outb(PIT_COMMAND_REG, 0xB0);

    // Write 16-bit divisor (11932 ticks = 10ms)
    outb(PIT_CHANNEL2_DATA, @truncate(CALIBRATION_TICKS & 0xFF));
    outb(PIT_CHANNEL2_DATA, @truncate((CALIBRATION_TICKS >> 8) & 0xFF));

    // 2. Disable Gate 2 before starting (clear bit 0 and speaker bit 1 of Port B)
    const port_b_orig = inb(SYSTEM_PORT_B);
    outb(SYSTEM_PORT_B, port_b_orig & ~@as(u8, 0x03));

    // 3. Capture starting TSC and enable Gate 2 (bit 0 = 1, bit 1 = 0)
    const start_tsc = readTsc();
    outb(SYSTEM_PORT_B, (port_b_orig & ~@as(u8, 0x02)) | 0x01);

    // 4. Poll Port B bit 5 (Timer 2 Output status) until it goes high (terminal count reached)
    var timeout_counter: u32 = 50_000_000;
    while ((inb(SYSTEM_PORT_B) & 0x20) == 0 and timeout_counter > 0) {
        timeout_counter -= 1;
        asm volatile ("pause" ::: .{ .memory = true });
    }

    const end_tsc = readTsc();

    // 5. Disable Gate 2
    outb(SYSTEM_PORT_B, port_b_orig & ~@as(u8, 0x03));

    if (end_tsc > start_tsc and timeout_counter > 0) {
        const elapsed_cycles = end_tsc - start_tsc;
        if (std.math.mul(u64, elapsed_cycles, 100)) |measured_freq| {
            if (measured_freq >= 100_000_000 and measured_freq <= 10_000_000_000) {
                storeFreqHz(measured_freq);
                return measured_freq;
            }
        } else |_| {}
    }

    return loadFreqHz();
}

/// Converts raw TSC cycles to wall-clock nanoseconds using calibrated frequency
pub fn cyclesToNs(cycles: u64, freq_hz: u64) i128 {
    const f = if (freq_hz > 0) freq_hz else 1_000_000_000;
    return @divTrunc(@as(i128, @intCast(cycles)) * 1_000_000_000, @as(i128, @intCast(f)));
}

/// Returns calibrated uptime in nanoseconds in Ring 0 Long Mode
pub fn getTimestampNs() i128 {
    return cyclesToNs(readTsc(), loadFreqHz());
}
