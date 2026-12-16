// Platform Abstraction Layer - ARM Cortex-M Bare-Metal Implementation
const std = @import("std");
const builtin = @import("builtin");
const isr = @import("isr.zig");

pub fn hasFpuOrMve() bool {
    if (builtin.cpu.arch != .arm and builtin.cpu.arch != .thumb) return false;
    return std.Target.arm.featureSetHas(builtin.cpu.features, .vfp2) or
        std.Target.arm.featureSetHas(builtin.cpu.features, .vfp3) or
        std.Target.arm.featureSetHas(builtin.cpu.features, .vfp3d16) or
        std.Target.arm.featureSetHas(builtin.cpu.features, .vfp4) or
        std.Target.arm.featureSetHas(builtin.cpu.features, .vfp4d16) or
        std.Target.arm.featureSetHas(builtin.cpu.features, .vfp4d16sp) or
        std.Target.arm.featureSetHas(builtin.cpu.features, .fp_armv8) or
        std.Target.arm.featureSetHas(builtin.cpu.features, .fp_armv8sp) or
        std.Target.arm.featureSetHas(builtin.cpu.features, .fp_armv8d16sp) or
        std.Target.arm.featureSetHas(builtin.cpu.features, .mve) or
        std.Target.arm.featureSetHas(builtin.cpu.features, .mve_fp);
}

pub const UartKind = enum {
    stellaris,
    cmsdk_apb,
};

pub const ArmCortexMPAL = struct {
    // Hardware Memory-Mapped Register Addresses
    pub const DWT_CTRL: *volatile u32 = @ptrFromInt(0xE0001000);
    pub const DWT_CYCCNT: *volatile u32 = @ptrFromInt(0xE0001004);
    pub const DEMCR: *volatile u32 = @ptrFromInt(0xE000EDFC);

    pub const STELLARIS_UART0_BASE: usize = 0x4000C000;
    pub const CMSDK_UART0_BASE: usize = 0x40004000;

    pub var uart_enabled: bool = true;
    pub var uart_kind: UartKind = .stellaris;
    pub var uart_dr: *volatile u32 = @ptrFromInt(STELLARIS_UART0_BASE);
    pub var uart_fr: *volatile u32 = @ptrFromInt(STELLARIS_UART0_BASE + 0x18);

    pub fn configureUart(enabled: bool, dr_addr: usize, fr_addr: usize) void {
        uart_enabled = enabled;
        uart_kind = .stellaris;
        uart_dr = @ptrFromInt(dr_addr);
        uart_fr = @ptrFromInt(fr_addr);
    }

    pub fn configureStellarisUart(base_addr: usize) void {
        uart_enabled = true;
        uart_kind = .stellaris;
        uart_dr = @ptrFromInt(base_addr);
        uart_fr = @ptrFromInt(base_addr + 0x18);
    }

    pub fn configureCmsdkUart(base_addr: usize, bauddiv: u32) void {
        uart_enabled = true;
        uart_kind = .cmsdk_apb;
        uart_dr = @ptrFromInt(base_addr);
        uart_fr = @ptrFromInt(base_addr + 0x04);
        if (comptime (builtin.cpu.arch == .arm or builtin.cpu.arch == .thumb)) {
            const ctrl: *volatile u32 = @ptrFromInt(base_addr + 0x08);
            const baud: *volatile u32 = @ptrFromInt(base_addr + 0x10);
            baud.* = if (bauddiv >= 16) bauddiv else 16;
            ctrl.* = 1; // TX enable
        }
    }
    pub const ITM_PORT0: *volatile u8 = @ptrFromInt(0xE0000000); // ITM Stimulus Port 0 (byte access)
    pub const ITM_TCR: *volatile u32 = @ptrFromInt(0xE0000E80); // ITM Trace Control Register

    var last_dwt_cycles = std.atomic.Value(u32).init(0);
    // Protected by PRIMASK interrupt masking (cpsid i) in initCycleCounter/readFull64BitCycles.
    var dwt_overflows: u64 = 0;
    var simulated_cycles: if (@sizeOf(usize) >= 8) std.atomic.Value(u64) else u64 =
        if (@sizeOf(usize) >= 8) std.atomic.Value(u64).init(0) else 0;
    var console_buf: [4096]u8 = undefined;
    var console_pos: usize = 0;

    pub const CPACR: *volatile u32 = @ptrFromInt(0xE000ED88); // Coprocessor Access Control Register (FPU & Helium MVE)

    pub fn initCycleCounter() void {
        if (comptime (builtin.cpu.arch == .arm or builtin.cpu.arch == .thumb)) {
            if (comptime hasFpuOrMve()) {
                // Enable CP10 and CP11 coprocessors for FPU and ARM Helium (MVE) SIMD.
                CPACR.* |= (0xF << 20);
            }
            var primask: u32 = 0;
            asm volatile (
                \\mrs %[pm], primask
                \\cpsid i
                : [pm] "=r" (primask),
                :
                : .{ .memory = true });
            defer if ((primask & 1) == 0) {
                asm volatile ("cpsie i" ::: .{ .memory = true });
            };
            // Enable TRCENA in DEMCR
            DEMCR.* |= (1 << 24);
            // Reset and enable CYCCNT in DWT_CTRL
            DWT_CYCCNT.* = 0;
            DWT_CTRL.* |= 1;
            last_dwt_cycles.store(0, .release);
            dwt_overflows = 0;
        }
    }

    pub fn readFull64BitCycles() u64 {
        if (comptime (builtin.cpu.arch == .arm or builtin.cpu.arch == .thumb)) {
            var primask: u32 = 0;
            asm volatile (
                \\mrs %[pm], primask
                \\cpsid i
                : [pm] "=r" (primask),
                :
                : .{ .memory = true });
            defer if ((primask & 1) == 0) {
                asm volatile ("cpsie i" ::: .{ .memory = true });
            };
            const current = DWT_CYCCNT.*;
            const prev = last_dwt_cycles.swap(current, .acq_rel);
            if (current < prev) {
                dwt_overflows += 1;
            }
            return (dwt_overflows << 32) | @as(u64, current);
        } else {
            if (comptime @sizeOf(usize) >= 8) {
                return simulated_cycles.fetchAdd(10, .acq_rel) + 10;
            } else {
                simulated_cycles += 10;
                return simulated_cycles;
            }
        }
    }

    pub fn getTimestampNs() i128 {
        const total_cycles = readFull64BitCycles();
        // Assuming 100MHz core clock -> 10ns per cycle
        return @as(i128, total_cycles) * 10;
    }

    pub fn writeConsole(bytes: []const u8) void {
        for (bytes) |b| {
            if (@import("builtin").cpu.arch == .arm or @import("builtin").cpu.arch == .thumb) {
                // Check if ITM is enabled (DEMCR.TRCENA bit 24 & ITM_TCR.ITMENA bit 0)
                if ((DEMCR.* & (1 << 24)) != 0 and (ITM_TCR.* & 1) != 0) {
                    // Bounded wait until ITM Port 0 FIFO is ready
                    var itm_timeout: u32 = 10000;
                    while (ITM_PORT0.* == 0 and itm_timeout > 0) : (itm_timeout -= 1) {
                        std.atomic.spinLoopHint();
                    }
                    if (itm_timeout > 0) {
                        ITM_PORT0.* = b;
                    }
                }

                // Wait until UART Transmit FIFO is not full:
                // - Stellaris UARTFR bit 5 = TXFF
                // - CMSDK APB STATE bit 0 = TX buffer full
                if (uart_enabled) {
                    const tx_full_mask: u32 = switch (uart_kind) {
                        .stellaris => 1 << 5,
                        .cmsdk_apb => 1 << 0,
                    };
                    var timeout: u32 = 10000;
                    while ((uart_fr.* & tx_full_mask) != 0 and timeout > 0) : (timeout -= 1) {
                        std.atomic.spinLoopHint();
                    }
                    if (timeout > 0) {
                        uart_dr.* = b;
                    }
                }
            }

            if (console_pos < console_buf.len) {
                console_buf[console_pos] = b;
                console_pos += 1;
            }
        }
    }

    pub fn writeErr(bytes: []const u8) void {
        writeConsole(bytes);
    }

    pub fn handleTrap(code: u32, address: usize) void {
        const max_code = @backingInt(isr.TrapCode.hardware_fault);
        const trap_code: isr.TrapCode = if (code <= max_code) @fromBackingInt(@intCast(code)) else .hardware_fault;
        isr.ISRVectorTable.dispatchTrap(.{
            .code = trap_code,
            .fault_address = address,
            .pc = 0,
            .active = true,
        });
        if (@import("builtin").cpu.arch == .arm or @import("builtin").cpu.arch == .thumb) {
            asm volatile ("bkpt #0");
        }
    }

    pub fn getConsoleOutput() []const u8 {
        return console_buf[0..console_pos];
    }

    pub fn clearConsoleBuffer() void {
        console_pos = 0;
    }

    const BARE_HEAP_SIZE: usize = 16384;
    const BARE_ALIGN: usize = 16;
    const BARE_HDR_SIZE: usize = 16;

    const BareBlockHeader = struct {
        size_and_flag: usize,

        inline fn size(self: *const BareBlockHeader) usize {
            return self.size_and_flag & ~@as(usize, 1);
        }

        inline fn isAllocated(self: *const BareBlockHeader) bool {
            return (self.size_and_flag & 1) != 0;
        }

        inline fn set(self: *BareBlockHeader, block_size: usize, allocated: bool) void {
            self.size_and_flag = (block_size & ~@as(usize, 1)) | @intFromBool(allocated);
        }
    };

    var bare_heap: [BARE_HEAP_SIZE]u8 align(BARE_ALIGN) = @splat(0);
    var bare_heap_init: bool = false;
    var bare_heap_lock: std.atomic.Value(u8) = std.atomic.Value(u8).init(0);

    fn coalesceBare(offset: usize) void {
        const hdr: *BareBlockHeader = @ptrCast(@alignCast(&bare_heap[offset]));
        var blk_size = hdr.size();
        while (offset + blk_size + BARE_HDR_SIZE <= BARE_HEAP_SIZE) {
            const next_hdr: *BareBlockHeader = @ptrCast(@alignCast(&bare_heap[offset + blk_size]));
            const next_size = next_hdr.size();
            if (next_hdr.isAllocated() or next_size < BARE_HDR_SIZE or offset + blk_size + next_size > BARE_HEAP_SIZE) break;
            blk_size += next_size;
        }
        hdr.set(blk_size, false);
    }

    pub fn allocBytes(len: usize) ?[]u8 {
        if (len == 0 or len > BARE_HEAP_SIZE - BARE_HDR_SIZE) return null;
        while (bare_heap_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
        defer bare_heap_lock.store(0, .release);

        if (!bare_heap_init) {
            const root: *BareBlockHeader = @ptrCast(@alignCast(&bare_heap[0]));
            root.set(BARE_HEAP_SIZE, false);
            bare_heap_init = true;
        }

        const aligned_payload = std.mem.alignForward(usize, len, BARE_ALIGN);
        const req_size = BARE_HDR_SIZE + aligned_payload;
        if (req_size > BARE_HEAP_SIZE) return null;

        var offset: usize = 0;
        while (offset + BARE_HDR_SIZE <= BARE_HEAP_SIZE) {
            const hdr: *BareBlockHeader = @ptrCast(@alignCast(&bare_heap[offset]));
            var blk_size = hdr.size();
            if (blk_size < BARE_HDR_SIZE or offset + blk_size > BARE_HEAP_SIZE) return null;
            if (!hdr.isAllocated()) {
                coalesceBare(offset);
                blk_size = hdr.size();
                if (blk_size >= req_size) {
                    if (blk_size - req_size >= BARE_HDR_SIZE + BARE_ALIGN) {
                        const rem: *BareBlockHeader = @ptrCast(@alignCast(&bare_heap[offset + req_size]));
                        rem.set(blk_size - req_size, false);
                        hdr.set(req_size, true);
                    } else {
                        hdr.set(blk_size, true);
                    }
                    return bare_heap[offset + BARE_HDR_SIZE .. offset + BARE_HDR_SIZE + len];
                }
            }
            offset += blk_size;
        }
        return null;
    }

    pub fn freeBytes(bytes: []u8) void {
        if (bytes.len == 0) return;
        while (bare_heap_lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
        defer bare_heap_lock.store(0, .release);
        if (!bare_heap_init) return;

        const base_addr = @intFromPtr(&bare_heap[0]);
        const ptr_addr = @intFromPtr(bytes.ptr);
        if (ptr_addr < base_addr + BARE_HDR_SIZE or ptr_addr >= base_addr + BARE_HEAP_SIZE) return;
        const rel = ptr_addr - base_addr;
        var offset: usize = 0;
        while (offset + BARE_HDR_SIZE <= BARE_HEAP_SIZE) {
            const hdr: *BareBlockHeader = @ptrCast(@alignCast(&bare_heap[offset]));
            const blk_size = hdr.size();
            if (blk_size < BARE_HDR_SIZE or offset + blk_size > BARE_HEAP_SIZE) return;
            if (offset + BARE_HDR_SIZE == rel) {
                if (!hdr.isAllocated() or bytes.len > blk_size - BARE_HDR_SIZE) return;
                hdr.set(blk_size, false);
                coalesceBare(offset);
                return;
            }
            offset += blk_size;
        }
    }
};
