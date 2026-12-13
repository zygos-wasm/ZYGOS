const builtin = @import("builtin");
const descriptors = @import("descriptors.zig");

pub const GdtDescriptor = descriptors.GdtDescriptor;

pub const is_bare_metal = builtin.cpu.arch == .x86_64 and (builtin.os.tag == .freestanding or builtin.os.tag == .uefi);

/// Native CPU Control Register and MSR Helpers
pub const CpuControl = struct {
    pub inline fn readCr0() u64 {
        if (is_bare_metal) {
            var val: u64 = 0;
            asm volatile ("mov %%cr0, %[val]"
                : [val] "=r" (val),
            );
            return val;
        }
        return 0;
    }

    pub inline fn writeCr0(val: u64) void {
        if (is_bare_metal) {
            asm volatile ("mov %[val], %%cr0"
                :
                : [val] "r" (val),
                : .{ .memory = true });
        }
    }

    pub inline fn readCr3() u64 {
        if (is_bare_metal) {
            var val: u64 = 0;
            asm volatile ("mov %%cr3, %[val]"
                : [val] "=r" (val),
            );
            return val;
        }
        return 0;
    }

    pub inline fn writeCr3(val: u64) void {
        if (is_bare_metal) {
            asm volatile ("mov %[val], %%cr3"
                :
                : [val] "r" (val),
                : .{ .memory = true });
        }
    }

    pub inline fn readCr4() u64 {
        if (is_bare_metal) {
            var val: u64 = 0;
            asm volatile ("mov %%cr4, %[val]"
                : [val] "=r" (val),
            );
            return val;
        }
        return 0;
    }

    pub inline fn writeCr4(val: u64) void {
        if (is_bare_metal) {
            asm volatile ("mov %[val], %%cr4"
                :
                : [val] "r" (val),
                : .{ .memory = true });
        }
    }

    pub inline fn readTsc() u64 {
        if (comptime builtin.cpu.arch == .x86_64) {
            var low: u32 = 0;
            var high: u32 = 0;
            asm volatile ("rdtsc"
                : [low] "={eax}" (low),
                  [high] "={edx}" (high),
            );
            return (@as(u64, high) << 32) | low;
        }
        return 0;
    }

    pub inline fn readMsr(msr: u32) u64 {
        if (is_bare_metal) {
            var low: u32 = 0;
            var high: u32 = 0;
            asm volatile ("rdmsr"
                : [low] "={eax}" (low),
                  [high] "={edx}" (high),
                : [msr] "{ecx}" (msr),
            );
            return (@as(u64, high) << 32) | low;
        }
        return 0;
    }

    pub inline fn writeMsr(msr: u32, val: u64) void {
        if (is_bare_metal) {
            const low: u32 = @truncate(val);
            const high: u32 = @truncate(val >> 32);
            asm volatile ("wrmsr"
                :
                : [msr] "{ecx}" (msr),
                  [low] "{eax}" (low),
                  [high] "{edx}" (high),
                : .{ .memory = true });
        }
    }

    pub inline fn inb(port: u16) u8 {
        if (is_bare_metal) {
            var val: u8 = 0;
            asm volatile ("inb %[port], %[val]"
                : [val] "={al}" (val),
                : [port] "{dx}" (port),
            );
            return val;
        }
        return 0;
    }

    pub inline fn outb(port: u16, val: u8) void {
        if (is_bare_metal) {
            asm volatile ("outb %[val], %[port]"
                :
                : [val] "{al}" (val),
                  [port] "{dx}" (port),
                : .{ .memory = true });
        }
    }

    pub inline fn cli() void {
        if (is_bare_metal) {
            asm volatile ("cli" ::: .{ .memory = true });
        }
    }

    pub inline fn sti() void {
        if (is_bare_metal) {
            asm volatile ("sti" ::: .{ .memory = true });
        }
    }

    pub inline fn hlt() noreturn {
        while (true) {
            if (is_bare_metal) {
                asm volatile ("hlt" ::: .{ .memory = true });
            }
        }
    }

    pub inline fn loadTr(sel: u16) void {
        if (is_bare_metal) {
            asm volatile ("ltr %[sel]"
                :
                : [sel] "r" (sel),
                : .{ .memory = true });
        }
    }

    pub inline fn reloadSegments() void {
        if (is_bare_metal) {
            asm volatile (
                \\mov $0x10, %%ax
                \\mov %%ax, %%ds
                \\mov %%ax, %%es
                \\mov %%ax, %%ss
                \\mov %%ax, %%fs
                \\mov %%ax, %%gs
                \\pushq $0x08
                \\leaq 1f(%%rip), %%rax
                \\pushq %%rax
                \\lretq
                \\1:
                ::: .{ .memory = true, .rax = true });
        }
    }

    pub inline fn invlpg(addr: u64) void {
        if (is_bare_metal) {
            asm volatile ("invlpg (%[addr])"
                :
                : [addr] "r" (addr),
                : .{ .memory = true });
        }
    }

    pub inline fn loadGdt(desc: *const GdtDescriptor) void {
        if (is_bare_metal) {
            asm volatile ("lgdt (%[desc])"
                :
                : [desc] "r" (desc),
                : .{ .memory = true });
        }
    }

    pub inline fn loadIdt(desc: *const GdtDescriptor) void {
        if (is_bare_metal) {
            asm volatile ("lidt (%[desc])"
                :
                : [desc] "r" (desc),
                : .{ .memory = true });
        }
    }

    pub inline fn enablePagingAndNx(pml4_phys: u64) void {
        // PAE bit 5 in CR4
        const cr4 = readCr4() | (1 << 5);
        writeCr4(cr4);

        // Load CR3 with identity page table root
        writeCr3(pml4_phys);

        // Enable Long Mode (bit 8) and No-Execute (bit 11) in IA32_EFER MSR (0xC0000080)
        const IA32_EFER: u32 = 0xC0000080;
        const efer = readMsr(IA32_EFER) | (1 << 8) | (1 << 11);
        writeMsr(IA32_EFER, efer);

        // Enable Paging (bit 31) and Write Protect (bit 16) in CR0
        const cr0 = readCr0() | (@as(u64, 1) << 31) | (@as(u64, 1) << 16) | 1;
        writeCr0(cr0);
    }
};

pub const Serial = struct {
    pub const COM1: u16 = 0x3F8;

    pub fn init() void {
        if (is_bare_metal) {
            CpuControl.outb(COM1 + 1, 0x00); // Disable interrupts
            CpuControl.outb(COM1 + 3, 0x80); // Enable DLAB (set baud rate divisor)
            CpuControl.outb(COM1 + 0, 0x01); // Divisor 1 (115200 baud)
            CpuControl.outb(COM1 + 1, 0x00);
            CpuControl.outb(COM1 + 3, 0x03); // 8 bits, no parity, 1 stop bit (8N1)
            CpuControl.outb(COM1 + 2, 0xC7); // Enable FIFO, clear TX/RX queues, 14-byte threshold
            CpuControl.outb(COM1 + 4, 0x0B); // RTS/DSR set
        }
    }

    pub fn isTransmitEmpty() bool {
        if (is_bare_metal) {
            return (CpuControl.inb(COM1 + 5) & 0x20) != 0;
        }
        return true;
    }

    pub fn writeByte(b: u8) void {
        if (is_bare_metal) {
            while (!isTransmitEmpty()) {
                asm volatile ("pause" ::: .{ .memory = true });
            }
            CpuControl.outb(COM1, b);
        }
    }

    pub fn writeString(s: []const u8) void {
        for (s) |ch| {
            if (ch == '\n') writeByte('\r');
            writeByte(ch);
        }
    }

    pub fn writeHex(val: u64) void {
        const hex_digits = "0123456789ABCDEF";
        writeString("0x");
        var i: usize = 16;
        while (i > 0) {
            i -= 1;
            const shift: u6 = @intCast(i * 4);
            const nibble: usize = @intCast((val >> shift) & 0xF);
            writeByte(hex_digits[nibble]);
        }
    }

    pub fn writeDec(val: u64) void {
        if (val == 0) {
            writeByte('0');
            return;
        }
        var buf: [20]u8 = undefined;
        var len: usize = 0;
        var n = val;
        while (n > 0) : (n /= 10) {
            buf[len] = @intCast('0' + (n % 10));
            len += 1;
        }
        while (len > 0) {
            len -= 1;
            writeByte(buf[len]);
        }
    }
};
