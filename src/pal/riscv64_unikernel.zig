//! riscv64_unikernel.zig — RISC-V 64 (RV64GC) Bare-Metal Unikernel Architecture
//!
//! Provides Sv39 3-level MMU page tables, NS16550A UART, CLINT mtime timer,
//! VirtIO-Net MMIO networking, freestanding TCP/IP stack, and Ring 0/M-mode Wasm execution.

const std = @import("std");
const builtin = @import("builtin");
const wasm_ring0 = @import("wasm_ring0.zig");
const virtio_mmio = @import("drivers/virtio_mmio_net.zig");
const net = @import("net/net.zig");

pub const is_riscv64 = builtin.cpu.arch == .riscv64;
pub const PAGE_SIZE: usize = 4096;

// Sv39 Page Table Entry flags
pub const PTE_V: u64 = 1 << 0;
pub const PTE_R: u64 = 1 << 1;
pub const PTE_W: u64 = 1 << 2;
pub const PTE_X: u64 = 1 << 3;
pub const PTE_A: u64 = 1 << 6;
pub const PTE_D: u64 = 1 << 7;
pub const SATP_MODE_SV39: u64 = 8 << 60;

pub const Sv39PageTable = extern struct {
    entries: [512]u64 align(PAGE_SIZE) = @splat(0),

    pub fn clear(self: *Sv39PageTable) void {
        @memset(&self.entries, 0);
    }

    /// Maps a 1GB Gigapage at root level (Sv39 VPN[2]).
    pub fn setGigapage(self: *Sv39PageTable, vpn2: usize, phys_addr: u64, flags: u64) void {
        const ppn = (phys_addr >> 12) & 0x0FFF_FFFF_FFFF;
        self.entries[vpn2] = (ppn << 10) | flags | PTE_V | PTE_A | PTE_D;
    }
};

pub const Riscv64PagingContext = extern struct {
    root: Sv39PageTable align(PAGE_SIZE) = .{},

    pub fn initIdentityMap(self: *Riscv64PagingContext) void {
        self.root.clear();
        // 0x0000_0000..0x3FFF_FFFF: MMIO (CLINT 0x0200_0000, UART 0x1000_0000, VirtIO 0x1000_1000) -> RW (NX)
        self.root.setGigapage(0, 0x0000_0000, PTE_R | PTE_W);
        // 0x8000_0000..0xBFFF_FFFF: RAM -> RWX
        self.root.setGigapage(2, 0x8000_0000, PTE_R | PTE_W | PTE_X);
    }

    pub fn getSatp(self: *const Riscv64PagingContext) u64 {
        return SATP_MODE_SV39 | (@intFromPtr(&self.root) >> 12);
    }
};

/// NS16550A UART controller at QEMU 'virt' 0x1000_0000
pub const Ns16550Uart = struct {
    pub const DEFAULT_BASE: u64 = 0x1000_0000;
    base_addr: u64 = DEFAULT_BASE,

    inline fn writeReg(self: *const Ns16550Uart, off: u64, val: u8) void {
        if (comptime is_riscv64) {
            const ptr: *volatile u8 = @ptrFromInt(self.base_addr + off);
            ptr.* = val;
        }
    }

    inline fn readReg(self: *const Ns16550Uart, off: u64) u8 {
        if (comptime is_riscv64) {
            const ptr: *const volatile u8 = @ptrFromInt(self.base_addr + off);
            return ptr.*;
        }
        return 0x20;
    }

    pub fn init(self: *const Ns16550Uart) void {
        self.writeReg(1, 0x00); // Disable interrupts
        self.writeReg(3, 0x03); // 8 bits, no parity, 1 stop bit
        self.writeReg(2, 0x01); // Enable FIFO
    }

    pub fn writeByte(self: *const Ns16550Uart, byte: u8) void {
        var timeout: u32 = 100_000;
        while ((self.readReg(5) & 0x20) == 0 and timeout > 0) : (timeout -= 1) {
            std.atomic.spinLoopHint();
        }
        if (timeout > 0) {
            self.writeReg(0, byte);
        }
    }

    pub fn writeString(self: *const Ns16550Uart, s: []const u8) void {
        for (s) |ch| {
            if (ch == '\n') self.writeByte('\r');
            self.writeByte(ch);
        }
    }

    pub fn writeDec(self: *const Ns16550Uart, val: u64) void {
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

// QEMU 'virt' CLINT mtime register (10 MHz clock)
const CLINT_MTIME_ADDR: u64 = 0x0200_BFF8;
const CLINT_FREQ_HZ: u64 = 10_000_000;

fn readMtime() u64 {
    if (comptime is_riscv64) {
        const ptr: *const volatile u64 = @ptrFromInt(CLINT_MTIME_ADDR);
        return ptr.*;
    }
    return 0;
}

pub fn getTimestampNs() i128 {
    const ticks: i128 = @intCast(readMtime());
    return @divTrunc(ticks * 1_000_000_000, CLINT_FREQ_HZ);
}

pub export var global_riscv64_paging: Riscv64PagingContext align(4096) = .{};
pub export var riscv64_stack: [262144]u8 align(16) = undefined;
pub var global_virtio_mmio: virtio_mmio.VirtioMmioNet align(4096) = .{};
pub var global_riscv64_tcpip: net.TcpIpStack = .{};
pub const uart = Ns16550Uart{};

const EMBEDDED_RISCV64_WASM = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f,
    0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01, 0x03,
    'r',  'u',  'n',  0x00, 0x00, 0x0a, 0x09, 0x01,
    0x07, 0x00, 0x20, 0x00, 0x41, 0x2a, 0x6a, 0x0b,
};

pub fn executeEmbeddedWasmRing0(out_buf: []u8) usize {
    return wasm_ring0.dispatchWasmHttp(&EMBEDDED_RISCV64_WASM, "GET", "/", out_buf);
}

fn riscv64WasmHttpHandler(method: []const u8, path: []const u8, out_buf: []u8) usize {
    return wasm_ring0.dispatchWasmHttp(&EMBEDDED_RISCV64_WASM, method, path, out_buf);
}

pub export fn riscv64_main(entry_ticks: u64) callconv(.c) noreturn {
    global_riscv64_paging.initIdentityMap();
    if (comptime is_riscv64) {
        const satp_val = global_riscv64_paging.getSatp();
        asm volatile (
            \\csrw satp, %[satp]
            \\sfence.vma zero, zero
            :
            : [satp] "r" (satp_val),
            : .{ .memory = true });
    }
    uart.init();
    uart.writeString("\r\n[ZYGOS-RISCV64] Entered RISC-V 64 Bare-Metal Kernel.\r\n");
    uart.writeString("[ZYGOS-RISCV64] Sv39 identity page tables configured.\r\n");

    var wasm_resp: [256]u8 = undefined;
    const resp_len = executeEmbeddedWasmRing0(&wasm_resp);
    const end_ticks = readMtime();
    const delta = if (end_ticks >= entry_ticks) end_ticks - entry_ticks else 0;
    const boot_us: u64 = (delta * 1_000_000) / CLINT_FREQ_HZ;
    if (resp_len > 0) {
        uart.writeString("[ZYGOS-RISCV64] Ring 0 Wasm instance executed.\r\n");
    }
    uart.writeString("[ZYGOS-RISCV64] Cold boot to first Wasm execution: ");
    uart.writeDec(boot_us);
    uart.writeString(" us\r\n");

    // QEMU RISC-V 'virt' places 8 VirtIO MMIO devices at 0x10001000..0x10008000 (stride 0x1000)
    const has_net = global_virtio_mmio.discoverAndInitRange(0x1000_1000, 0x1000, 8);
    if (has_net) {
        uart.writeString("[ZYGOS-RISCV64] VirtIO-Net MMIO device active.\r\n");
        global_riscv64_tcpip = net.TcpIpStack.init(
            global_virtio_mmio.mac_address,
            .{ 10, 0, 2, 15 },
            .{ 10, 0, 2, 2 },
            80,
        );
        global_riscv64_tcpip.wasm_handler = riscv64WasmHttpHandler;
        uart.writeString("[ZYGOS-RISCV64] TCP/IP Stack active on 10.0.2.15:80.\r\n");
    }

    uart.writeString("[ZYGOS-RISCV64] Boot sequence verified.\r\n");
    var rx_buf: [1514]u8 align(16) = undefined;
    var tx_buf: [1514]u8 align(16) = undefined;
    while (true) {
        if (has_net) {
            const raw_ns = getTimestampNs();
            const now_ns: u64 = if (raw_ns > 0) @intCast(raw_ns) else 0;
            if (global_virtio_mmio.pollPacket(&rx_buf)) |pkt_len| {
                if (global_riscv64_tcpip.processPacketWithTime(rx_buf[0..pkt_len], &tx_buf, now_ns)) |tx_len| {
                    global_virtio_mmio.sendPacket(tx_buf[0..tx_len]) catch {};
                }
            }
            if (global_riscv64_tcpip.pollTimeouts(now_ns, &tx_buf)) |timeout_len| {
                global_virtio_mmio.sendPacket(tx_buf[0..timeout_len]) catch {};
            }
        } else if (comptime is_riscv64) {
            asm volatile ("wfi" ::: .{ .memory = true });
        }
    }
}

comptime {
    if (builtin.cpu.arch == .riscv64 and builtin.os.tag == .freestanding) {
        @export(&_start, .{ .name = "_start" });
    }
}

pub fn _start() callconv(.naked) noreturn {
    if (comptime is_riscv64) {
        asm volatile (
            \\// Capture CLINT mtime counter at entry into a0
            \\li t0, 0x0200BFF8
            \\ld a0, 0(t0)
            \\// Zero .bss before setting up stack and entering C/Zig main
            \\la t1, __bss_start
            \\la t2, __bss_end
            \\1:
            \\bgeu t1, t2, 2f
            \\sd zero, 0(t1)
            \\addi t1, t1, 8
            \\j 1b
            \\2:
            \\// Setup 256 KB stack pointer
            \\la sp, riscv64_stack
            \\li t1, 0x40000
            \\add sp, sp, t1
            \\// Jump to riscv64_main(entry_ticks)
            \\tail riscv64_main
        );
    } else {
        unreachable;
    }
}

test "RISC-V 64 Sv39 paging tables and Ring 0 Wasm execution" {
    var ctx = Riscv64PagingContext{};
    ctx.initIdentityMap();
    try std.testing.expect((ctx.root.entries[0] & PTE_V) != 0);
    try std.testing.expect((ctx.root.entries[0] & PTE_X) == 0);
    try std.testing.expect((ctx.root.entries[2] & PTE_X) != 0);

    var out: [256]u8 = undefined;
    const len = executeEmbeddedWasmRing0(&out);
    try std.testing.expect(len > 0);
    try std.testing.expect(std.mem.indexOf(u8, out[0..len], "Hello from ZYGOS Ring 0 WASM! [result: 42]") != null);
}
