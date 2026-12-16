// Platform Abstraction Layer - RISC-V RV32 Bare-Metal Implementation
const std = @import("std");
const isr = @import("isr.zig");

pub const RiscvRv32PAL = struct {
    // Memory Mapped I/O for 16550 UART
    pub var uart_enabled: bool = true;
    pub var uart_thr: *volatile u8 = @ptrFromInt(0x10000000); // Transmit Holding Register
    pub var uart_lsr: *volatile u8 = @ptrFromInt(0x10000005); // Line Status Register (Bit 5 = THRE)

    pub fn configureUart(enabled: bool, thr_addr: usize, lsr_addr: usize) void {
        uart_enabled = enabled;
        uart_thr = @ptrFromInt(thr_addr);
        uart_lsr = @ptrFromInt(lsr_addr);
    }

    // MTIME Memory-Mapped Timer Register
    pub const MTIME_MMIO: *volatile u64 = @ptrFromInt(0x0200BFF8);

    var simulated_cycles: if (@sizeOf(usize) >= 8) std.atomic.Value(u64) else u64 =
        if (@sizeOf(usize) >= 8) std.atomic.Value(u64).init(0) else 0;
    var console_buf: [4096]u8 = undefined;
    var console_pos: usize = 0;

    pub fn readCycleCounter() u64 {
        if (@import("builtin").cpu.arch == .riscv32) {
            var cycle_low: u32 = 0;
            var cycle_high1: u32 = 0;
            var cycle_high2: u32 = 0;
            while (true) {
                asm volatile ("rdcycleh %[out]"
                    : [out] "=r" (cycle_high1),
                );
                asm volatile ("rdcycle %[out]"
                    : [out] "=r" (cycle_low),
                );
                asm volatile ("rdcycleh %[out]"
                    : [out] "=r" (cycle_high2),
                );
                if (cycle_high1 == cycle_high2) break;
            }
            return (@as(u64, cycle_high1) << 32) | @as(u64, cycle_low);
        } else if (@import("builtin").cpu.arch == .riscv64) {
            var cycles: u64 = 0;
            asm volatile ("rdcycle %[out]"
                : [out] "=r" (cycles),
            );
            return cycles;
        } else {
            if (comptime @sizeOf(usize) >= 8) {
                return simulated_cycles.fetchAdd(1, .acq_rel) + 1;
            } else {
                simulated_cycles += 1;
                return simulated_cycles;
            }
        }
    }

    pub fn readRvvVectorLengthBytes() usize {
        const builtin = @import("builtin");
        if (comptime (builtin.cpu.arch == .riscv64 or builtin.cpu.arch == .riscv32)) {
            if (comptime std.Target.riscv.featureSetHas(builtin.cpu.features, .v)) {
                var vlenb: usize = 0;
                asm volatile ("csrr %[out], vlenb"
                    : [out] "=r" (vlenb),
                );
                return vlenb;
            }
            if (comptime builtin.os.tag == .freestanding) {
                var misa: usize = 0;
                asm volatile ("csrr %[out], misa"
                    : [out] "=r" (misa),
                );
                if ((misa & (@as(usize, 1) << 21)) != 0) {
                    var vlenb: usize = 0;
                    asm volatile ("csrr %[out], vlenb"
                        : [out] "=r" (vlenb),
                    );
                    return vlenb;
                }
            }
        }
        return 16; // 128-bit fallback
    }

    pub fn getTimestampNs() i128 {
        const cycles = readCycleCounter();
        // Assuming 50MHz oscillator -> 20ns per tick
        return @as(i128, cycles) * 20;
    }

    pub fn writeConsole(bytes: []const u8) void {
        for (bytes) |b| {
            if (@import("builtin").cpu.arch == .riscv32 or @import("builtin").cpu.arch == .riscv64) {
                if (uart_enabled) {
                    var timeout: u32 = 10000;
                    while ((uart_lsr.* & (1 << 5)) == 0 and timeout > 0) : (timeout -= 1) {
                        std.atomic.spinLoopHint();
                    }
                    if (timeout > 0) {
                        uart_thr.* = b;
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
        if (@import("builtin").cpu.arch == .riscv32 or @import("builtin").cpu.arch == .riscv64) {
            asm volatile ("ebreak");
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
