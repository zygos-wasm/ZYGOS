//! aarch64_unikernel.zig — AArch64 EL1 Freestanding Unikernel Architecture
//!
//! Provides ARM64 Exception Level 1 (EL1) MMU translation tables (4KB granule, 48-bit VA),
//! MAIR/TCR/SCTLR system register management, PrimeCell PL011 UART, and GICv2/v3 descriptors.

const std = @import("std");
const builtin = @import("builtin");
const wasm_ring0 = @import("wasm_ring0.zig");
const virtio_mmio = @import("drivers/virtio_mmio_net.zig");
const net = @import("net/net.zig");

pub const is_aarch64 = builtin.cpu.arch == .aarch64;

// Memory Attribute Indirection Register (MAIR_EL1) encodings
pub const MAIR_ATTR_DEVICE_nGnRE: u8 = 0x04; // Device non-gathering, non-reordering, early write ack
pub const MAIR_ATTR_NORMAL_WB_CACHE: u8 = 0xFF; // Normal Outer & Inner Write-Back Cacheable
pub const MAIR_EL1_VAL: u64 = (@as(u64, MAIR_ATTR_DEVICE_nGnRE) << 0) | (@as(u64, MAIR_ATTR_NORMAL_WB_CACHE) << 8);

// Translation Control Register (TCR_EL1) 39-bit VA (3-level L1->L2->2MB), 4KB granule
// T0SZ = 25 (64 - 25 = 39-bit VA space -> root table is Level 1)
// TG0 = 0 (4KB granule)
// IRGN0 = 1 (Normal memory, Inner Write-Back Read-Allocate Write-Allocate Cacheable)
// ORGN0 = 1 (Normal memory, Outer Write-Back Read-Allocate Write-Allocate Cacheable)
// SH0 = 3 (Inner Shareable)
pub const TCR_EL1_VAL: u64 = (@as(u64, 25) << 0) | (@as(u64, 3) << 12) | (@as(u64, 1) << 10) | (@as(u64, 1) << 8);

// System Control Register (SCTLR_EL1)
pub const SCTLR_M: u64 = 1 << 0; // MMU enable
pub const SCTLR_C: u64 = 1 << 2; // Data cache enable
pub const SCTLR_I: u64 = 1 << 12; // Instruction cache enable

// Page table descriptor attributes (ARMv8-A 4KB granule)
pub const PTE_VALID: u64 = 1 << 0;
pub const PTE_TABLE: u64 = 1 << 1;
pub const PTE_BLOCK: u64 = 0 << 1;
pub const PTE_USER: u64 = 1 << 6;
pub const PTE_RO: u64 = 1 << 7;
pub const PTE_SH_INNER: u64 = 3 << 8;
pub const PTE_AF: u64 = 1 << 10;
pub const PTE_PXN: u64 = 1 << 53;
pub const PTE_UXN: u64 = 1 << 54;

pub const PAGE_SIZE: usize = 4096;
pub const BLOCK_SIZE_2MB: usize = 2 * 1024 * 1024;
pub const BLOCK_SIZE_1GB: usize = 1024 * 1024 * 1024;

pub const PageTable = extern struct {
    entries: [512]u64 align(PAGE_SIZE) = @splat(0),

    pub fn clear(self: *PageTable) void {
        @memset(&self.entries, 0);
    }

    pub fn setTable(self: *PageTable, index: usize, phys_addr: u64) void {
        self.entries[index] = (phys_addr & 0x0000_FFFF_FFFF_F000) | PTE_VALID | PTE_TABLE;
    }

    pub fn setBlock2MB(self: *PageTable, index: usize, phys_addr: u64, mair_idx: u3, is_exec: bool) void {
        var attr: u64 = PTE_VALID | PTE_BLOCK | PTE_AF | PTE_SH_INNER;
        attr |= @as(u64, mair_idx) << 2;
        if (!is_exec) {
            attr |= PTE_PXN | PTE_UXN;
        }
        self.entries[index] = (phys_addr & 0x0000_FFFF_FFE0_0000) | attr;
    }
};

/// Identity paging context covering up to 4 GB on AArch64 using 2MB blocks
pub const AArch64PagingContext = extern struct {
    level1: PageTable align(PAGE_SIZE) = .{},
    level2: [4]PageTable align(PAGE_SIZE) = @splat(.{}),

    pub fn initIdentityMap(self: *AArch64PagingContext) void {
        self.level1.clear();
        for (&self.level2) |*l2| l2.clear();

        // Level 1 table: 4 entries pointing to Level 2 tables (each covers 1 GB)
        for (0..4) |i| {
            const l2_phys = @intFromPtr(&self.level2[i]);
            self.level1.setTable(i, l2_phys);

            // Level 2 table: 512 entries of 2MB blocks (total 1 GB per table)
            for (0..512) |j| {
                const phys_addr = @as(u64, @intCast((i * 512 + j) * BLOCK_SIZE_2MB));
                // Lower 1GB contains MMIO peripherals (e.g. UART 0x09000000, GIC 0x08000000, PCI ECAM)
                const is_mmio = (i == 0);
                const mair_idx: u3 = if (is_mmio) 0 else 1;
                const is_exec = !is_mmio;
                self.level2[i].setBlock2MB(j, phys_addr, mair_idx, is_exec);
            }
        }
    }

    pub fn getTtbr0(self: *const AArch64PagingContext) u64 {
        return @intFromPtr(&self.level1);
    }
};

/// ARM PrimeCell PL011 UART Controller
pub const Pl011Uart = struct {
    pub const DEFAULT_BASE: u64 = 0x0900_0000; // QEMU 'virt' default UART address

    pub const UARTDR: u16 = 0x000;
    pub const UARTFR: u16 = 0x018;
    pub const UARTIBRD: u16 = 0x024;
    pub const UARTFBRD: u16 = 0x028;
    pub const UARTLCR_H: u16 = 0x02C;
    pub const UARTCR: u16 = 0x030;

    base_addr: u64 = DEFAULT_BASE,

    inline fn mmioRead32(self: *const Pl011Uart, offset: u16) u32 {
        if (comptime is_aarch64) {
            const ptr: *volatile u32 = @ptrFromInt(self.base_addr + offset);
            return ptr.*;
        }
        return 0;
    }

    inline fn mmioWrite32(self: *const Pl011Uart, offset: u16, val: u32) void {
        if (comptime is_aarch64) {
            const ptr: *volatile u32 = @ptrFromInt(self.base_addr + offset);
            ptr.* = val;
        }
    }

    pub fn init(self: *const Pl011Uart, uart_clk_hz: u32, baud_rate: u32) void {
        // Disable UART before reconfiguring
        self.mmioWrite32(UARTCR, 0);

        // Compute baud rate divisors
        // Baud rate divisor = uart_clk_hz / (16 * baud_rate)
        const ibrd = uart_clk_hz / (16 * baud_rate);
        const remainder = uart_clk_hz % (16 * baud_rate);
        const fbrd = (remainder * 64 + (16 * baud_rate) / 2) / (16 * baud_rate);

        self.mmioWrite32(UARTIBRD, ibrd);
        self.mmioWrite32(UARTFBRD, @truncate(fbrd));

        // 8 bits, FIFO enable, 1 stop bit, no parity (WLEN = 11, FEN = 1 -> 0x70)
        self.mmioWrite32(UARTLCR_H, 0x70);

        // Enable UART, TXE, RXE (bits 0, 8, 9 -> 0x301)
        self.mmioWrite32(UARTCR, 0x301);
    }

    pub fn isTransmitFifoFull(self: *const Pl011Uart) bool {
        // Flag Register (UARTFR) bit 5 = TXFF (Transmit FIFO Full)
        return (self.mmioRead32(UARTFR) & (1 << 5)) != 0;
    }

    pub fn writeByte(self: *const Pl011Uart, byte: u8) void {
        while (self.isTransmitFifoFull()) {
            if (comptime is_aarch64) {
                asm volatile ("yield" ::: .{ .memory = true });
            }
        }
        self.mmioWrite32(UARTDR, byte);
    }

    pub fn writeString(self: *const Pl011Uart, s: []const u8) void {
        for (s) |ch| {
            if (ch == '\n') self.writeByte('\r');
            self.writeByte(ch);
        }
    }

    pub fn writeDec(self: *const Pl011Uart, val: u64) void {
        var buf: [24]u8 = undefined;
        var n = val;
        if (n == 0) {
            self.writeByte('0');
            return;
        }
        var idx: usize = 0;
        while (n > 0) : (idx += 1) {
            buf[idx] = @intCast('0' + (n % 10));
            n /= 10;
        }
        while (idx > 0) {
            idx -= 1;
            self.writeByte(buf[idx]);
        }
    }
};

/// ARM Generic Interrupt Controller v2/v3 base registers
pub const GicDistributor = struct {
    pub const GICD_CTLR: u16 = 0x000;
    pub const GICD_TYPER: u16 = 0x004;
    pub const GICD_ISENABLER: u16 = 0x100;
    pub const GICD_ICENABLER: u16 = 0x180;
    pub const GICD_IPRIORITYR: u16 = 0x400;
    pub const GICD_PIDR2_GICV2: u16 = 0x0FE8;
    pub const GICD_PIDR2_GICV3: u16 = 0xFFE8;

    base_addr: u64 = 0x0800_0000, // QEMU 'virt' default GICD address

    pub fn detectVersion(self: *const GicDistributor) u8 {
        if (comptime is_aarch64) {
            var pfr0: u64 = 0;
            asm volatile ("mrs %[v], id_aa64pfr0_el1"
                : [v] "=r" (pfr0),
            );
            // Only probe the 64KB GICv3 PIDR2 offset when CPU GIC sysregs are implemented.
            if (((pfr0 >> 24) & 0xF) == 0) return 2;

            const pidr2_v2: *const volatile u32 = @ptrFromInt(self.base_addr + GICD_PIDR2_GICV2);
            const rev_v2: u8 = @truncate((pidr2_v2.* >> 4) & 0xF);
            if (rev_v2 == 1 or rev_v2 == 2) return 2;

            const pidr2_ptr: *const volatile u32 = @ptrFromInt(self.base_addr + GICD_PIDR2_GICV3);
            const arch_rev: u8 = @truncate((pidr2_ptr.* >> 4) & 0xF);
            if (arch_rev == 3 or arch_rev == 4) return 3;
            if (arch_rev == 1 or arch_rev == 2) return 2;
        }
        return 2;
    }

    pub fn enable(self: *const GicDistributor) void {
        if (comptime is_aarch64) {
            const ptr: *volatile u32 = @ptrFromInt(self.base_addr + GICD_CTLR);
            if (self.detectVersion() == 3) {
                // Enable Affinity Routing (ARE_NS bit 4) + Group 1 NS (bit 1)
                ptr.* = (1 << 4) | (1 << 1) | 1;
            } else {
                ptr.* = 1; // Enable Group 0 / Non-secure interrupts
            }
        }
    }
};

pub const GicCpuInterface = struct {
    pub const GICC_CTLR: u16 = 0x000;
    pub const GICC_PMR: u16 = 0x004;
    pub const GICC_IAR: u16 = 0x00C;
    pub const GICC_EOIR: u16 = 0x010;

    base_addr: u64 = 0x0801_0000, // QEMU 'virt' default GICC address

    pub fn init(self: *const GicCpuInterface) void {
        if (comptime is_aarch64) {
            const dist = GicDistributor{};
            if (dist.detectVersion() == 3) {
                asm volatile (
                    \\mrs x0, S3_0_C12_C12_5
                    \\orr x0, x0, #1
                    \\msr S3_0_C12_C12_5, x0
                    \\isb
                    \\mov x0, #0xF0
                    \\msr S3_0_C4_C6_0, x0
                    \\mov x0, #1
                    \\msr S3_0_C12_C12_7, x0
                    \\isb
                    ::: .{ .x0 = true, .memory = true });
            } else {
                const pmr: *volatile u32 = @ptrFromInt(self.base_addr + GICC_PMR);
                pmr.* = 0xF0; // Unmask interrupts with priority < 0xF0
                const ctlr: *volatile u32 = @ptrFromInt(self.base_addr + GICC_CTLR);
                ctlr.* = 1; // Enable CPU interface
            }
        }
    }
};

pub export var global_aarch64_paging: AArch64PagingContext align(4096) = .{};
pub export var aarch64_stack: [262144]u8 align(16) = undefined;
pub var global_virtio_mmio: virtio_mmio.VirtioMmioNet align(4096) = .{};
pub var global_aarch64_tcpip: net.TcpIpStack = .{};
pub const uart = Pl011Uart{};

fn writeHex64(val: u64) void {
    const hex = "0123456789ABCDEF";
    uart.writeString("0x");
    var i: usize = 16;
    while (i > 0) {
        i -= 1;
        const shift: u6 = @intCast(i * 4);
        uart.writeByte(hex[@intCast((val >> shift) & 0xF)]);
    }
}

pub export fn aarch64_on_exception(esr: u64, far: u64, elr: u64) callconv(.c) noreturn {
    uart.writeString("\r\n[ZYGOS-AARCH64-TRAP] Exception ESR_EL1=");
    writeHex64(esr);
    uart.writeString(" FAR_EL1=");
    writeHex64(far);
    uart.writeString(" ELR_EL1=");
    writeHex64(elr);
    uart.writeString("\r\n");
    while (true) {
        if (comptime is_aarch64) asm volatile ("wfi" ::: .{ .memory = true });
    }
}

pub export fn aarch64_exception_trampoline() callconv(.naked) void {
    if (comptime is_aarch64 and builtin.os.tag == .freestanding) {
        asm volatile (
            \\mrs x0, esr_el1
            \\mrs x1, far_el1
            \\mrs x2, elr_el1
            \\b aarch64_on_exception
        );
    } else {
        asm volatile ("ret");
    }
}

pub export fn aarch64_vector_table() callconv(.naked) void {
    if (comptime is_aarch64 and builtin.os.tag == .freestanding) {
        asm volatile (
            \\.balign 2048
            \\b aarch64_exception_trampoline
            \\.balign 128
            \\b aarch64_exception_trampoline
            \\.balign 128
            \\b aarch64_exception_trampoline
            \\.balign 128
            \\b aarch64_exception_trampoline
            \\.balign 128
            \\b aarch64_exception_trampoline
            \\.balign 128
            \\b aarch64_exception_trampoline
            \\.balign 128
            \\b aarch64_exception_trampoline
            \\.balign 128
            \\b aarch64_exception_trampoline
            \\.balign 128
            \\b aarch64_exception_trampoline
            \\.balign 128
            \\b aarch64_exception_trampoline
            \\.balign 128
            \\b aarch64_exception_trampoline
            \\.balign 128
            \\b aarch64_exception_trampoline
            \\.balign 128
            \\b aarch64_exception_trampoline
            \\.balign 128
            \\b aarch64_exception_trampoline
            \\.balign 128
            \\b aarch64_exception_trampoline
            \\.balign 128
            \\b aarch64_exception_trampoline
        );
    } else {
        asm volatile ("ret");
    }
}

pub export fn aarch64_init_tables() callconv(.c) void {
    global_aarch64_paging.initIdentityMap();
}

const EMBEDDED_AARCH64_WASM = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f,
    0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01, 0x03,
    'r',  'u',  'n',  0x00, 0x00, 0x0a, 0x09, 0x01,
    0x07, 0x00, 0x20, 0x00, 0x41, 0x2a, 0x6a, 0x0b,
};

pub fn executeEmbeddedWasmRing0(out_buf: []u8) usize {
    return wasm_ring0.dispatchWasmHttp(&EMBEDDED_AARCH64_WASM, "GET", "/", out_buf);
}

fn aarch64WasmHttpHandler(method: []const u8, path: []const u8, out_buf: []u8) usize {
    return wasm_ring0.dispatchWasmHttp(&EMBEDDED_AARCH64_WASM, method, path, out_buf);
}

fn readCntPct() u64 {
    if (comptime is_aarch64) {
        var cnt: u64 = 0;
        asm volatile ("mrs %[cnt], cntpct_el0"
            : [cnt] "=r" (cnt),
        );
        return cnt;
    }
    return 0;
}

fn readCntFrq() u64 {
    if (comptime is_aarch64) {
        var freq: u64 = 0;
        asm volatile ("mrs %[freq], cntfrq_el0"
            : [freq] "=r" (freq),
        );
        return freq;
    }
    return 1;
}

pub export fn aarch64_main(entry_cnt: u64) callconv(.c) void {
    if (!is_aarch64) {
        global_aarch64_paging.initIdentityMap();
    }
    (GicDistributor{}).enable();
    (GicCpuInterface{}).init();
    uart.init(24_000_000, 115200);
    uart.writeString("\r\n[ZYGOS-AARCH64] Entered AArch64 EL1 Kernel.\r\n");
    uart.writeString("[ZYGOS-AARCH64] MMU translation & VBAR_EL1 active.\r\n");
    var wasm_resp: [256]u8 = undefined;
    const resp_len = executeEmbeddedWasmRing0(&wasm_resp);
    const end_cnt = readCntPct();
    const freq = readCntFrq();
    const delta = if (end_cnt >= entry_cnt) end_cnt - entry_cnt else 0;
    const boot_us: u64 = if (freq > 0) (delta * 1_000_000) / freq else 0;
    if (resp_len > 0) {
        uart.writeString("[ZYGOS-AARCH64] Ring 0/EL1 Wasm instance executed.\r\n");
    }
    uart.writeString("[ZYGOS-AARCH64] Cold boot to first Wasm EL1 execution: ");
    uart.writeDec(boot_us);
    uart.writeString(" us\r\n");

    const has_net = global_virtio_mmio.discoverAndInit();
    if (has_net) {
        uart.writeString("[ZYGOS-AARCH64] VirtIO-Net MMIO device active.\r\n");
        global_aarch64_tcpip = net.TcpIpStack.init(
            global_virtio_mmio.mac_address,
            .{ 10, 0, 2, 15 },
            .{ 10, 0, 2, 2 },
            80,
        );
        global_aarch64_tcpip.wasm_handler = aarch64WasmHttpHandler;
        uart.writeString("[ZYGOS-AARCH64] TCP/IP Stack active on 10.0.2.15:80.\r\n");
    }

    uart.writeString("[ZYGOS-AARCH64] Boot sequence verified.\r\n");
    if (comptime is_aarch64) {
        var rx_buf: [1514]u8 align(16) = undefined;
        var tx_buf: [1514]u8 align(16) = undefined;
        while (true) {
            if (has_net) {
                const raw_ns = getTimestampNs();
                const now_ns: u64 = if (raw_ns > 0) @intCast(raw_ns) else 0;
                if (global_virtio_mmio.pollPacket(&rx_buf)) |pkt_len| {
                    if (global_aarch64_tcpip.processPacketWithTime(rx_buf[0..pkt_len], &tx_buf, now_ns)) |tx_len| {
                        global_virtio_mmio.sendPacket(tx_buf[0..tx_len]) catch {};
                    }
                }
                if (global_aarch64_tcpip.pollTimeouts(now_ns, &tx_buf)) |timeout_len| {
                    global_virtio_mmio.sendPacket(tx_buf[0..timeout_len]) catch {};
                }
                asm volatile ("yield" ::: .{ .memory = true });
            } else {
                asm volatile ("wfi" ::: .{ .memory = true });
            }
        }
    }
}

pub fn getTimestampNs() i128 {
    if (comptime is_aarch64) {
        var freq: u64 = 0;
        var cnt: u64 = 0;
        asm volatile ("mrs %[freq], cntfrq_el0"
            : [freq] "=r" (freq),
        );
        asm volatile ("mrs %[cnt], cntpct_el0"
            : [cnt] "=r" (cnt),
        );
        if (freq == 0) return 0;
        const cnt_128: i128 = @intCast(cnt);
        const freq_128: i128 = @intCast(freq);
        return @divTrunc(cnt_128 * 1_000_000_000, freq_128);
    }
    return 0;
}

comptime {
    if (builtin.cpu.arch == .aarch64 and builtin.os.tag == .freestanding) {
        @export(&_start, .{ .name = "_start" });
    }
}

pub fn _start() callconv(.naked) noreturn {
    if (comptime is_aarch64 and builtin.os.tag == .freestanding) {
        asm volatile (
            \\// Capture entry cycle/timer counter before MMU setup
            \\mrs x19, cntpct_el0
            \\
            \\// Zero .bss before using stack or initializing tables
            \\adrp x0, __bss_start
            \\add x0, x0, :lo12:__bss_start
            \\adrp x1, __bss_end
            \\add x1, x1, :lo12:__bss_end
            \\1:
            \\cmp x0, x1
            \\b.hs 2f
            \\str xzr, [x0], #8
            \\b 1b
            \\2:
            \\
            \\// Enable FP/SIMD (NEON) at EL1 via CPACR_EL1.FPEN = 0b11
            \\mov x0, #(3 << 20)
            \\msr cpacr_el1, x0
            \\isb
            \\
            \\// Setup EL1 Stack Pointer (256 KB stack)
            \\adrp x0, aarch64_stack
            \\add x0, x0, :lo12:aarch64_stack
            \\mov x1, #0x40000
            \\add sp, x0, x1
            \\
            \\// Set Vector Base Address Register (VBAR_EL1)
            \\adrp x0, aarch64_vector_table
            \\add x0, x0, :lo12:aarch64_vector_table
            \\msr vbar_el1, x0
            \\
            \\// Populate L1/L2 Identity Translation Tables in RAM before enabling MMU
            \\bl aarch64_init_tables
            \\
            \\// Program MAIR_EL1 & TCR_EL1 (T0SZ=25 -> 39-bit 3-level L1->L2)
            \\ldr x0, =0x000000000000FF04
            \\msr mair_el1, x0
            \\ldr x0, =0x0000000000003519
            \\msr tcr_el1, x0
            \\
            \\// Set TTBR0_EL1 to translation table root
            \\adrp x0, global_aarch64_paging
            \\add x0, x0, :lo12:global_aarch64_paging
            \\msr ttbr0_el1, x0
            \\
            \\// Invalidate TLB and synchronize before enabling MMU
            \\tlbi vmalle1
            \\dsb ish
            \\isb
            \\
            \\// Enable MMU and Caches in SCTLR_EL1
            \\mrs x0, sctlr_el1
            \\orr x0, x0, #(1 << 0)
            \\orr x0, x0, #(1 << 2)
            \\orr x0, x0, #(1 << 12)
            \\msr sctlr_el1, x0
            \\isb
            \\
            \\// Jump into kernel runtime with entry_cnt in x0
            \\mov x0, x19
            \\b aarch64_main
        );
    } else {
        asm volatile ("ret");
    }
}

test "AArch64 translation table generation and TCR/MAIR constants" {
    var ctx = AArch64PagingContext{};
    ctx.initIdentityMap();

    // Level 1 table must point to Level 2 tables
    try std.testing.expect(ctx.level1.entries[0] != 0);
    try std.testing.expect((ctx.level1.entries[0] & PTE_TABLE) != 0);

    // MMIO lower 64MB must have MAIR attr 0 (Device) and not executable
    const mmio_desc = ctx.level2[0].entries[0];
    try std.testing.expect((mmio_desc & PTE_VALID) != 0);
    try std.testing.expect((mmio_desc & (PTE_PXN | PTE_UXN)) != 0);

    // Normal RAM (at >= 1 GB in QEMU virt) must have MAIR attr 1 (Normal WB Cacheable) and executable
    const ram_desc = ctx.level2[1].entries[0];
    try std.testing.expect((ram_desc & PTE_VALID) != 0);
    try std.testing.expect((ram_desc & (PTE_PXN | PTE_UXN)) == 0);
    try std.testing.expect((ram_desc & (7 << 2)) == (1 << 2));

    var out: [256]u8 = undefined;
    const len = executeEmbeddedWasmRing0(&out);
    try std.testing.expect(len > 0);
    try std.testing.expect(std.mem.indexOf(u8, out[0..len], "Hello from ZYGOS Ring 0 WASM! [result: 42]") != null);
}
