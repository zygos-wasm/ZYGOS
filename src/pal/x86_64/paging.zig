const std = @import("std");
const cpu = @import("cpu.zig");

pub const PAGE_SIZE: usize = 4096;
pub const PAGE_SIZE_2MB: usize = 2 * 1024 * 1024;
pub const PAGE_SIZE_1GB: usize = 1024 * 1024 * 1024;

pub const PageTableFlags = struct {
    pub const PRESENT: u64 = 1 << 0;
    pub const WRITABLE: u64 = 1 << 1;
    pub const USER: u64 = 1 << 2;
    pub const WRITE_THROUGH: u64 = 1 << 3;
    pub const CACHE_DISABLE: u64 = 1 << 4;
    pub const ACCESSED: u64 = 1 << 5;
    pub const DIRTY: u64 = 1 << 6;
    pub const HUGE_PAGE: u64 = 1 << 7;
    pub const GLOBAL: u64 = 1 << 8;
    pub const NO_EXECUTE: u64 = @as(u64, 1) << 63;
};

pub const PageTable = extern struct {
    entries: [512]u64 align(PAGE_SIZE) = @splat(0),

    pub fn clear(self: *PageTable) void {
        @memset(&self.entries, 0);
    }

    pub fn setEntry(self: *PageTable, index: usize, phys_addr: u64, flags: u64) void {
        const addr_mask: u64 = 0x000F_FFFF_FFFF_F000;
        self.entries[index] = (phys_addr & addr_mask) | (flags & ~addr_mask);
    }

    pub fn getEntry(self: *const PageTable, index: usize) u64 {
        return self.entries[index];
    }

    pub fn isPresent(self: *const PageTable, index: usize) bool {
        return (self.entries[index] & PageTableFlags.PRESENT) != 0;
    }

    pub fn isHuge(self: *const PageTable, index: usize) bool {
        return (self.entries[index] & PageTableFlags.HUGE_PAGE) != 0;
    }

    pub fn getPhysicalAddress(self: *const PageTable, index: usize) u64 {
        return self.entries[index] & 0x000F_FFFF_FFFF_F000;
    }
};

pub const VirtualAddress = struct {
    val: u64,

    pub fn init(addr: u64) VirtualAddress {
        return .{ .val = addr };
    }

    pub inline fn pml4Index(self: VirtualAddress) usize {
        return @intCast((self.val >> 39) & 0x1FF);
    }

    pub inline fn pdptIndex(self: VirtualAddress) usize {
        return @intCast((self.val >> 30) & 0x1FF);
    }

    pub inline fn pdIndex(self: VirtualAddress) usize {
        return @intCast((self.val >> 21) & 0x1FF);
    }

    pub inline fn ptIndex(self: VirtualAddress) usize {
        return @intCast((self.val >> 12) & 0x1FF);
    }

    pub inline fn pageOffset(self: VirtualAddress) usize {
        return @intCast(self.val & 0xFFF);
    }
};

/// Pre-allocated page tables for identity-mapping physical RAM with 2 MB huge pages (up to 16 GB)
pub const IdentityPagingContext = struct {
    pml4: PageTable align(PAGE_SIZE) = .{},
    pdpt: PageTable align(PAGE_SIZE) = .{},
    pds: [16]PageTable align(PAGE_SIZE) = @splat(.{}),

    pub fn initIdentityMap4GB(self: *IdentityPagingContext) void {
        self.initIdentityMapLimit(4);
    }

    pub fn initIdentityMap16GB(self: *IdentityPagingContext) void {
        self.initIdentityMapLimit(16);
    }

    pub fn initIdentityMap(self: *IdentityPagingContext) void {
        self.initIdentityMap16GB();
    }

    /// Maps up to 16 GB with 2 MB huge pages and extends up to 512 GB using 1 GB PDPT huge pages.
    /// Returns false if `total_ram_bytes` exceeds the 512 GB single-PML4-entry identity map window.
    pub fn initIdentityMapForRam(self: *IdentityPagingContext, total_ram_bytes: u64) bool {
        self.initIdentityMap16GB();
        const sixteen_gb: u64 = 16 * PAGE_SIZE_1GB;
        if (total_ram_bytes <= sixteen_gb) return true;

        const needed_gb: usize = @intCast(@min(512, (total_ram_bytes + PAGE_SIZE_1GB - 1) / PAGE_SIZE_1GB));
        for (16..needed_gb) |gb_idx| {
            const phys_addr: u64 = @as(u64, @intCast(gb_idx)) * PAGE_SIZE_1GB;
            self.pdpt.setEntry(
                gb_idx,
                phys_addr,
                PageTableFlags.PRESENT | PageTableFlags.WRITABLE | PageTableFlags.HUGE_PAGE | PageTableFlags.NO_EXECUTE,
            );
        }
        return total_ram_bytes <= 512 * PAGE_SIZE_1GB;
    }

    fn initIdentityMapLimit(self: *IdentityPagingContext, num_gb: usize) void {
        self.pml4.clear();
        self.pdpt.clear();
        for (&self.pds) |*pd| pd.clear();

        // 1. PML4 entry 0 points to PDPT
        const pdpt_phys = @intFromPtr(&self.pdpt);
        self.pml4.setEntry(0, pdpt_phys, PageTableFlags.PRESENT | PageTableFlags.WRITABLE);

        // 2. PDPT entries point to Page Directories (each covers 1 GB)
        const limit = @min(num_gb, self.pds.len);
        for (0..limit) |i| {
            const pd_phys = @intFromPtr(&self.pds[i]);
            self.pdpt.setEntry(i, pd_phys, PageTableFlags.PRESENT | PageTableFlags.WRITABLE);

            // 3. Each PD contains 512 entries of 2 MB huge pages (512 * 2 MB = 1 GB)
            for (0..512) |j| {
                const phys_addr = @as(u64, @intCast((i * 512 + j) * PAGE_SIZE_2MB));
                self.pds[i].setEntry(j, phys_addr, PageTableFlags.PRESENT | PageTableFlags.WRITABLE | PageTableFlags.HUGE_PAGE);
            }
        }
    }

    fn markPageFlags(self: *IdentityPagingContext, start_addr: u64, size: usize, flags: u64) void {
        if (size == 0) return;
        const end = std.math.add(u64, start_addr, @as(u64, size)) catch return;
        var curr = start_addr & ~@as(u64, PAGE_SIZE_2MB - 1);
        while (curr < end) {
            const v = VirtualAddress.init(curr);
            if (v.pml4Index() == 0) {
                const pdpt_idx = v.pdptIndex();
                if (pdpt_idx < self.pds.len) {
                    const pd_idx = v.pdIndex();
                    self.pds[pdpt_idx].entries[pd_idx] |= flags;
                    cpu.CpuControl.invlpg(curr);
                }
            }
            curr = std.math.add(u64, curr, PAGE_SIZE_2MB) catch break;
        }
    }

    /// Protects a memory range with No-Execute bit and invalidates corresponding TLB entries
    pub fn markNoExecute(self: *IdentityPagingContext, start_addr: u64, size: usize) void {
        self.markPageFlags(start_addr, size, PageTableFlags.NO_EXECUTE);
    }

    /// Marks a memory range as MMIO Device Memory (Cache Disable + No Execute) and invalidates TLB
    pub fn markDeviceMemory(self: *IdentityPagingContext, start_addr: u64, size: usize) void {
        self.markPageFlags(start_addr, size, PageTableFlags.CACHE_DISABLE | PageTableFlags.NO_EXECUTE);
    }

    pub fn getPml4PhysicalAddress(self: *const IdentityPagingContext) u64 {
        return @intFromPtr(&self.pml4);
    }
};
