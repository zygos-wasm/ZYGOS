//! virtio_net.zig — VirtIO-Net PCI Driver and Bare-Metal Ethernet Dispatcher
//!
//! Implements VirtIO 1.2 network device specification over PCI Split Virtqueues.
//! Supports PCI bus discovery, hardware MAC retrieval, zero-copy packet transmission (TX),
//! and high-throughput interrupt/polling reception (RX) into ZYGOS WASI Preview 3 buffers.

const std = @import("std");
const builtin = @import("builtin");

pub const VIRTIO_PCI_VENDOR_ID: u16 = 0x1AF4;
pub const VIRTIO_NET_DEVICE_ID_LEGACY: u16 = 0x1000;
pub const VIRTIO_NET_DEVICE_ID_MODERN: u16 = 0x1041;

// VirtIO Device Status Bits
pub const VIRTIO_STATUS_ACKNOWLEDGE: u8 = 1;
pub const VIRTIO_STATUS_DRIVER: u8 = 2;
pub const VIRTIO_STATUS_DRIVER_OK: u8 = 4;
pub const VIRTIO_STATUS_FEATURES_OK: u8 = 8;
pub const VIRTIO_STATUS_DEVICE_NEEDS_RESET: u8 = 64;
pub const VIRTIO_STATUS_FAILED: u8 = 128;

// VirtIO Network Features
pub const VIRTIO_NET_F_CSUM: u64 = 1 << 0;
pub const VIRTIO_NET_F_GUEST_CSUM: u64 = 1 << 1;
pub const VIRTIO_NET_F_MAC: u64 = 1 << 5;
pub const VIRTIO_NET_F_STATUS: u64 = 1 << 16;

// Virtqueue Descriptor Flags
pub const VRING_DESC_F_NEXT: u16 = 1;
pub const VRING_DESC_F_WRITE: u16 = 2;
pub const VRING_DESC_F_INDIRECT: u16 = 4;

pub const QUEUE_SIZE: u16 = 256; // Standard VirtIO 1.2 legacy ring capacity (power of 2)

inline fn memoryBarrier() void {
    if (comptime builtin.cpu.arch == .x86_64) {
        asm volatile ("" ::: .{ .memory = true });
    } else if (comptime builtin.cpu.arch == .aarch64) {
        asm volatile ("dmb ish" ::: .{ .memory = true });
    } else {
        asm volatile ("" ::: .{ .memory = true });
    }
}

pub const VRingDesc = extern struct {
    addr: u64 = 0,
    len: u32 = 0,
    flags: u16 = 0,
    next: u16 = 0,
};

pub const VRingAvail = extern struct {
    flags: u16 = 0,
    idx: u16 = 0,
    ring: [QUEUE_SIZE]u16 = @splat(0),
    used_event: u16 = 0,
};

pub const VRingUsedElem = extern struct {
    id: u32 = 0,
    len: u32 = 0,
};

pub const VRingUsed = extern struct {
    flags: u16 = 0,
    idx: u16 = 0,
    ring: [QUEUE_SIZE]VRingUsedElem = @splat(.{}),
    avail_event: u16 = 0,
};

pub const VirtioNetHeader = extern struct {
    flags: u8 = 0,
    gso_type: u8 = 0,
    hdr_len: u16 = 0,
    gso_size: u16 = 0,
    csum_start: u16 = 0,
    csum_offset: u16 = 0,
    num_buffers: u16 = 0,
};

comptime {
    std.debug.assert(@sizeOf(VirtioNetHeader) == 12);
}

/// A memory-aligned Split Virtqueue structure
pub const Virtqueue = extern struct {
    descriptors: [QUEUE_SIZE]VRingDesc align(4096) = @splat(.{}),
    avail: VRingAvail align(4) = .{},
    used: VRingUsed align(4096) = .{},

    free_head: u16 = 0,
    num_free: u16 = QUEUE_SIZE,
    last_used_idx: u16 = 0,
    active_size: u16 = QUEUE_SIZE,
    queue_mask: u16 = QUEUE_SIZE - 1,

    pub fn initWithSize(self: *Virtqueue, q_size: u16) void {
        const effective: u16 = if (q_size > 0 and q_size <= QUEUE_SIZE and (q_size & (q_size - 1)) == 0) q_size else QUEUE_SIZE;
        self.active_size = effective;
        self.queue_mask = effective - 1;
        for (0..effective - 1) |i| {
            self.descriptors[i].next = @intCast(i + 1);
            self.descriptors[i].flags = 0;
        }
        self.descriptors[effective - 1].next = 0;
        self.descriptors[effective - 1].flags = 0;
        self.avail.flags = 0;
        self.avail.idx = 0;
        self.used.flags = 0;
        self.used.idx = 0;
        self.free_head = 0;
        self.num_free = effective;
        self.last_used_idx = 0;
    }

    pub fn init(self: *Virtqueue) void {
        self.initWithSize(QUEUE_SIZE);
    }

    pub fn allocateDescriptor(self: *Virtqueue) ?u16 {
        if (self.num_free == 0) return null;
        const id = self.free_head;
        if (id >= self.active_size) return null;
        self.free_head = self.descriptors[id].next;
        self.num_free -= 1;
        return id;
    }

    pub fn freeDescriptor(self: *Virtqueue, id: u16) void {
        const masked_id = id & self.queue_mask;
        self.descriptors[masked_id].next = self.free_head;
        self.descriptors[masked_id].flags = 0;
        self.free_head = masked_id;
        if (self.num_free < self.active_size) {
            self.num_free += 1;
        }
    }
};

pub const is_bare_metal = builtin.cpu.arch == .x86_64 and (builtin.os.tag == .freestanding or builtin.os.tag == .uefi);

/// Hardware PCI I/O Port Helper
pub const Pci = struct {
    const PCI_CONFIG_ADDRESS: u16 = 0xCF8;
    const PCI_CONFIG_DATA: u16 = 0xCFC;

    pub inline fn inb(port: u16) u8 {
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

    pub inline fn outb(port: u16, val: u8) void {
        if (comptime is_bare_metal) {
            asm volatile ("outb %[val], %[port]"
                :
                : [val] "{al}" (val),
                  [port] "{dx}" (port),
                : .{ .memory = true });
        }
    }

    pub inline fn inw(port: u16) u16 {
        if (comptime is_bare_metal) {
            var val: u16 = 0;
            asm volatile ("inw %[port], %[val]"
                : [val] "={ax}" (val),
                : [port] "{dx}" (port),
            );
            return val;
        }
        return 0;
    }

    pub inline fn outw(port: u16, val: u16) void {
        if (comptime is_bare_metal) {
            asm volatile ("outw %[val], %[port]"
                :
                : [val] "{ax}" (val),
                  [port] "{dx}" (port),
                : .{ .memory = true });
        }
    }

    pub inline fn inl(port: u16) u32 {
        if (comptime is_bare_metal) {
            var val: u32 = 0;
            asm volatile ("inl %[port], %[val]"
                : [val] "={eax}" (val),
                : [port] "{dx}" (port),
            );
            return val;
        }
        return 0;
    }

    pub inline fn outl(port: u16, val: u32) void {
        if (comptime is_bare_metal) {
            asm volatile ("outl %[val], %[port]"
                :
                : [val] "{eax}" (val),
                  [port] "{dx}" (port),
                : .{ .memory = true });
        }
    }

    pub fn readConfig32(bus: u8, slot: u5, func: u3, offset: u8) u32 {
        const address = (@as(u32, 1) << 31) |
            (@as(u32, bus) << 16) |
            (@as(u32, slot) << 11) |
            (@as(u32, func) << 8) |
            (@as(u32, offset) & 0xFC);
        outl(PCI_CONFIG_ADDRESS, address);
        return inl(PCI_CONFIG_DATA);
    }

    pub fn writeConfig32(bus: u8, slot: u5, func: u3, offset: u8, val: u32) void {
        const address = (@as(u32, 1) << 31) |
            (@as(u32, bus) << 16) |
            (@as(u32, slot) << 11) |
            (@as(u32, func) << 8) |
            (@as(u32, offset) & 0xFC);
        outl(PCI_CONFIG_ADDRESS, address);
        outl(PCI_CONFIG_DATA, val);
    }
};

pub const VirtioPciCommonCfg = extern struct {
    device_feature_select: u32 = 0,
    device_feature: u32 = 0,
    driver_feature_select: u32 = 0,
    driver_feature: u32 = 0,
    config_msix_vector: u16 = 0,
    num_queues: u16 = 0,
    device_status: u8 = 0,
    config_generation: u8 = 0,
    queue_select: u16 = 0,
    queue_size: u16 = 0,
    queue_msix_vector: u16 = 0,
    queue_enable: u16 = 0,
    queue_notify_off: u16 = 0,
    queue_desc_lo: u32 = 0,
    queue_desc_hi: u32 = 0,
    queue_driver_lo: u32 = 0,
    queue_driver_hi: u32 = 0,
    queue_device_lo: u32 = 0,
    queue_device_hi: u32 = 0,
    queue_notif_config_data: u16 = 0,
    queue_reset: u16 = 0,
};

pub const PciDeviceLocation = struct {
    bus: u8,
    slot: u5,
    func: u3,
    io_base: u16,
    is_modern: bool = false,
    common_cfg_mmio: u64 = 0,
    notify_cfg_mmio: u64 = 0,
    isr_cfg_mmio: u64 = 0,
    device_cfg_mmio: u64 = 0,
    notify_off_multiplier: u32 = 0,
};

/// High-performance VirtIO-Net Driver for Bare-Metal Unikernel
pub const VirtioNet = struct {
    pci_loc: ?PciDeviceLocation = null,
    io_base: u16 = 0,
    initialized: bool = false,
    rx_notify_offset: u16 = 0,
    tx_notify_offset: u16 = 0,
    mac_address: [6]u8 = [_]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 },
    rx_queue: Virtqueue align(4096) = .{},
    tx_queue: Virtqueue align(4096) = .{},
    rx_packet_buffers: [QUEUE_SIZE][2048]u8 align(16) = @splat(@splat(0)),
    rx_headers: [QUEUE_SIZE]VirtioNetHeader = @splat(.{}),
    tx_headers: [QUEUE_SIZE]VirtioNetHeader = @splat(.{}),
    tx_packet_buffers: [QUEUE_SIZE][1514]u8 align(16) = @splat(@splat(0)),

    pub fn isReady(self: *const VirtioNet) bool {
        if (!self.initialized) return false;
        if (self.io_base > 0) return true;
        if (self.pci_loc) |loc| {
            if (loc.is_modern and loc.common_cfg_mmio > 0) return true;
        }
        return false;
    }

    pub fn getHeaderSize(self: *const VirtioNet) usize {
        if (self.io_base == 0 and self.pci_loc != null and self.pci_loc.?.is_modern) {
            return 12; // VirtIO 1.2 Modern MMIO requires 12-byte header with num_buffers
        }
        return 10; // Legacy transitional mode
    }

    pub fn getMmioAddress(self: *const VirtioNet) ?u64 {
        if (self.pci_loc) |loc| {
            if (loc.is_modern and loc.common_cfg_mmio > 0) {
                return loc.common_cfg_mmio;
            }
        }
        return null;
    }

    /// Discovers VirtIO Network device across PCI bus (scanning both single and multi-function slots)
    pub fn scanPciForVirtioNet() ?PciDeviceLocation {
        for (0..8) |bus_idx| {
            const bus: u8 = @intCast(bus_idx);
            for (0..32) |slot_idx| {
                const slot: u5 = @intCast(slot_idx);
                const vendor_device = Pci.readConfig32(bus, slot, 0, 0);
                const vendor: u16 = @truncate(vendor_device);
                if (vendor == 0xFFFF) continue;

                // Read Header Type (offset 0x0C, byte 2) to check if multi-function device (bit 7)
                const header_type_reg = Pci.readConfig32(bus, slot, 0, 0x0C);
                const header_type: u8 = @truncate((header_type_reg >> 16) & 0xFF);
                const is_multi_func = (header_type & 0x80) != 0;
                const max_func: u3 = if (is_multi_func) 7 else 0;

                var func: u3 = 0;
                while (true) : (func += 1) {
                    const dev_reg = Pci.readConfig32(bus, slot, func, 0);
                    const fn_vendor: u16 = @truncate(dev_reg);
                    if (fn_vendor == VIRTIO_PCI_VENDOR_ID) {
                        const device: u16 = @truncate(dev_reg >> 16);
                        if (device == VIRTIO_NET_DEVICE_ID_LEGACY or device == VIRTIO_NET_DEVICE_ID_MODERN) {
                            var loc = PciDeviceLocation{
                                .bus = bus,
                                .slot = slot,
                                .func = func,
                                .io_base = 0,
                            };
                            var reprogrammed_bars: [6]?u64 = @splat(null);
                            var next_mmio_alloc: u32 = 0xFEB0_0000;

                            // Check PCI Status Register for Capabilities List (bit 4)
                            const status_reg = Pci.readConfig32(bus, slot, func, 0x04);
                            const pci_status: u16 = @truncate(status_reg >> 16);
                            if ((pci_status & (1 << 4)) != 0) {
                                const cap_ptr_reg = Pci.readConfig32(bus, slot, func, 0x34);
                                var cap_offset: u8 = @truncate(cap_ptr_reg & 0xFC);
                                var depth: usize = 0;
                                while (cap_offset >= 0x40 and depth < 48) : (depth += 1) {
                                    const cap_hdr = Pci.readConfig32(bus, slot, func, cap_offset);
                                    const cap_id: u8 = @truncate(cap_hdr & 0xFF);
                                    const cap_next: u8 = @truncate((cap_hdr >> 8) & 0xFC);
                                    const cfg_type: u8 = @truncate((cap_hdr >> 24) & 0xFF);

                                    if (cap_id == 0x09) { // Vendor-specific PCI capability
                                        const bar_info = Pci.readConfig32(bus, slot, func, cap_offset + 4);
                                        const bar_idx: u8 = @truncate(bar_info & 0xFF);
                                        const bar_off = Pci.readConfig32(bus, slot, func, cap_offset + 8);
                                        if (bar_idx < 6) {
                                            const bar_val = Pci.readConfig32(bus, slot, func, @as(u8, 0x10 + bar_idx * 4));
                                            if ((bar_val & 1) == 0) { // MMIO BAR
                                                const is_64bit = ((bar_val >> 1) & 3) == 2;
                                                var mmio_base = @as(u64, bar_val & ~@as(u32, 0xF));
                                                if (is_64bit and bar_idx < 5) {
                                                    const bar_hi = Pci.readConfig32(bus, slot, func, @as(u8, 0x10 + (bar_idx + 1) * 4));
                                                    mmio_base |= (@as(u64, bar_hi) << 32);
                                                }
                                                // If allocated above 4 GB by firmware, reprogram BAR into non-overlapping 32-bit MMIO slots
                                                if (mmio_base >= 0x1_0000_0000) {
                                                    if (reprogrammed_bars[bar_idx]) |assigned| {
                                                        mmio_base = assigned;
                                                    } else if (next_mmio_alloc <= 0xFEB8_0000) {
                                                        const target_mmio: u32 = next_mmio_alloc;
                                                        next_mmio_alloc += 0x0002_0000;
                                                        const cmd = Pci.readConfig32(bus, slot, func, 0x04);
                                                        Pci.writeConfig32(bus, slot, func, 0x04, cmd & ~@as(u32, 0x03));
                                                        Pci.writeConfig32(bus, slot, func, @as(u8, 0x10 + bar_idx * 4), target_mmio | (bar_val & 0xF));
                                                        if (is_64bit and bar_idx < 5) {
                                                            Pci.writeConfig32(bus, slot, func, @as(u8, 0x10 + (bar_idx + 1) * 4), 0);
                                                        }
                                                        Pci.writeConfig32(bus, slot, func, 0x04, cmd | 0x07);
                                                        mmio_base = target_mmio;
                                                        reprogrammed_bars[bar_idx] = mmio_base;
                                                    }
                                                }

                                                const struct_addr = mmio_base + bar_off;
                                                switch (cfg_type) {
                                                    1 => {
                                                        loc.common_cfg_mmio = struct_addr;
                                                        loc.is_modern = true;
                                                    },
                                                    2 => {
                                                        loc.notify_cfg_mmio = struct_addr;
                                                        loc.notify_off_multiplier = Pci.readConfig32(bus, slot, func, cap_offset + 16);
                                                    },
                                                    3 => loc.isr_cfg_mmio = struct_addr,
                                                    4 => loc.device_cfg_mmio = struct_addr,
                                                    else => {},
                                                }
                                            }
                                        }
                                    }
                                    if (cap_next == 0) break;
                                    cap_offset = cap_next;
                                }
                            }

                            // Also discover Legacy I/O port from BAR0 if available
                            const bar0 = Pci.readConfig32(bus, slot, func, 0x10);
                            if ((bar0 & 1) != 0) {
                                loc.io_base = @truncate(bar0 & ~@as(u32, 0x3));
                            }

                            return loc;
                        }
                    }
                    if (func >= max_func) break;
                }
            }
        }
        return null;
    }

    pub fn initDevice(self: *VirtioNet) void {
        self.rx_queue.init();
        self.tx_queue.init();

        if (scanPciForVirtioNet()) |loc| {
            self.pci_loc = loc;
            self.io_base = loc.io_base;
            self.resetAndConfigureDevice();
        }
    }

    pub fn init() VirtioNet {
        var dev = VirtioNet{};
        dev.initDevice();
        return dev;
    }

    pub fn notifyQueue(self: *VirtioNet, queue_idx: u16) void {
        if (self.io_base > 0) {
            Pci.outw(self.io_base + 16, queue_idx);
            return;
        }
        if (self.pci_loc) |loc| {
            if (loc.is_modern and loc.notify_cfg_mmio > 0) {
                const off = if (queue_idx == 0) self.rx_notify_offset else self.tx_notify_offset;
                const notify_addr = loc.notify_cfg_mmio + (@as(u64, off) * loc.notify_off_multiplier);
                const notify_ptr = @as(*volatile u16, @ptrFromInt(notify_addr));
                notify_ptr.* = queue_idx;
                return;
            }
        }
    }

    /// Configures legacy or modern VirtIO device registers and sets up Split Virtqueues
    fn resetAndConfigureDevice(self: *VirtioNet) void {
        // Enable Bus Master, Memory Space, and I/O Space in PCI Command register
        if (self.pci_loc) |loc| {
            const cmd = Pci.readConfig32(loc.bus, loc.slot, loc.func, 0x04);
            Pci.writeConfig32(loc.bus, loc.slot, loc.func, 0x04, cmd | 0x07);

            // VirtIO 1.2 Pure Modern MMIO Configuration path (when no Legacy I/O BAR is exposed)
            if (self.io_base == 0 and loc.is_modern and loc.common_cfg_mmio > 0) {
                const cfg = @as(*volatile VirtioPciCommonCfg, @ptrFromInt(loc.common_cfg_mmio));
                cfg.device_status = 0; // Reset per VirtIO 1.2 §3.1.1
                var reset_spins: usize = 0;
                while (cfg.device_status != 0 and reset_spins < 100_000) : (reset_spins += 1) {
                    memoryBarrier();
                }
                if (cfg.device_status != 0) return;
                var status: u8 = VIRTIO_STATUS_ACKNOWLEDGE | VIRTIO_STATUS_DRIVER;
                cfg.device_status = status;

                // Feature negotiation: Word 0 (Device features 0..31)
                cfg.device_feature_select = 0;
                cfg.driver_feature_select = 0;
                cfg.driver_feature = @truncate(cfg.device_feature & (VIRTIO_NET_F_MAC | VIRTIO_NET_F_STATUS));

                // Feature negotiation: Word 1 (Device features 32..63, including VIRTIO_F_VERSION_1 bit 0)
                cfg.device_feature_select = 1;
                cfg.driver_feature_select = 1;
                cfg.driver_feature = @truncate(cfg.device_feature & 1);

                status |= VIRTIO_STATUS_FEATURES_OK;
                cfg.device_status = status;
                if ((cfg.device_status & VIRTIO_STATUS_FEATURES_OK) == 0) {
                    cfg.device_status = VIRTIO_STATUS_FAILED;
                    return;
                }

                if (loc.device_cfg_mmio > 0) {
                    const mac_ptr = @as([*]volatile u8, @ptrFromInt(loc.device_cfg_mmio));
                    for (0..6) |i| {
                        self.mac_address[i] = mac_ptr[i];
                    }
                }

                // Configure RX Queue (0)
                cfg.queue_select = 0;
                if (cfg.queue_size == 0) return;
                const neg_rx = @min(cfg.queue_size, QUEUE_SIZE);
                if ((neg_rx & (neg_rx - 1)) != 0) return;
                cfg.queue_size = neg_rx;
                self.rx_queue.initWithSize(neg_rx);
                self.rx_notify_offset = cfg.queue_notify_off;
                const rx_desc_phys = @intFromPtr(&self.rx_queue.descriptors);
                cfg.queue_desc_lo = @truncate(rx_desc_phys);
                cfg.queue_desc_hi = @truncate(rx_desc_phys >> 32);
                const rx_driver_phys = @intFromPtr(&self.rx_queue.avail);
                cfg.queue_driver_lo = @truncate(rx_driver_phys);
                cfg.queue_driver_hi = @truncate(rx_driver_phys >> 32);
                const rx_device_phys = @intFromPtr(&self.rx_queue.used);
                cfg.queue_device_lo = @truncate(rx_device_phys);
                cfg.queue_device_hi = @truncate(rx_device_phys >> 32);
                cfg.queue_enable = 1;

                // Configure TX Queue (1)
                cfg.queue_select = 1;
                if (cfg.queue_size == 0) return;
                const neg_tx = @min(cfg.queue_size, QUEUE_SIZE);
                if ((neg_tx & (neg_tx - 1)) != 0) return;
                cfg.queue_size = neg_tx;
                self.tx_queue.initWithSize(neg_tx);
                self.tx_notify_offset = cfg.queue_notify_off;
                const tx_desc_phys = @intFromPtr(&self.tx_queue.descriptors);
                cfg.queue_desc_lo = @truncate(tx_desc_phys);
                cfg.queue_desc_hi = @truncate(tx_desc_phys >> 32);
                const tx_driver_phys = @intFromPtr(&self.tx_queue.avail);
                cfg.queue_driver_lo = @truncate(tx_driver_phys);
                cfg.queue_driver_hi = @truncate(tx_driver_phys >> 32);
                const tx_device_phys = @intFromPtr(&self.tx_queue.used);
                cfg.queue_device_lo = @truncate(tx_device_phys);
                cfg.queue_device_hi = @truncate(tx_device_phys >> 32);
                cfg.queue_enable = 1;

                status |= VIRTIO_STATUS_DRIVER_OK;
                cfg.device_status = status;

                self.refillRxBuffers();
                self.initialized = true;
                return;
            }
        }

        const io = self.io_base;
        if (io == 0) return;

        // 1. Reset device
        Pci.outb(io + 18, 0);

        // 2. Acknowledge and set Driver status
        var status: u8 = VIRTIO_STATUS_ACKNOWLEDGE | VIRTIO_STATUS_DRIVER;
        Pci.outb(io + 18, status);

        // 3. Negotiate features
        const host_features = Pci.inl(io + 0);
        const guest_features: u32 = @truncate(host_features & (VIRTIO_NET_F_MAC | VIRTIO_NET_F_STATUS));
        Pci.outl(io + 4, guest_features);

        // 4. Read MAC Address from device config (offset 20 in legacy PCI)
        for (0..6) |i| {
            self.mac_address[i] = Pci.inb(io + 20 + @as(u16, @intCast(i)));
        }

        // 5. Configure RX Queue (Queue 0) - Legacy PCI assumes exact 256-slot used-ring page alignment
        Pci.outw(io + 14, 0); // Select queue 0
        const rx_q_size = Pci.inw(io + 12); // Query device queue size
        if (rx_q_size != QUEUE_SIZE) return;
        const rx_pfn = @as(u32, @truncate(@intFromPtr(&self.rx_queue) / 4096));
        Pci.outl(io + 8, rx_pfn);

        // 6. Configure TX Queue (Queue 1)
        Pci.outw(io + 14, 1); // Select queue 1
        const tx_q_size = Pci.inw(io + 12); // Query device queue size
        if (tx_q_size != QUEUE_SIZE) return;
        const tx_pfn = @as(u32, @truncate(@intFromPtr(&self.tx_queue) / 4096));
        Pci.outl(io + 8, tx_pfn);

        // 7. Mark Driver OK
        status |= VIRTIO_STATUS_DRIVER_OK;
        Pci.outb(io + 18, status);

        // 8. Populate initial RX buffer ring AFTER Driver OK is set
        self.refillRxBuffers();
        self.initialized = true;
    }

    /// Fills RX descriptors with available packet receive buffers
    pub fn refillRxBuffers(self: *VirtioNet) void {
        while (self.rx_queue.allocateDescriptor()) |desc_id| {
            const buf_ptr = &self.rx_packet_buffers[desc_id];
            self.rx_queue.descriptors[desc_id].addr = @intFromPtr(buf_ptr);
            self.rx_queue.descriptors[desc_id].len = @intCast(buf_ptr.len);
            self.rx_queue.descriptors[desc_id].flags = VRING_DESC_F_WRITE;

            const avail_idx = self.rx_queue.avail.idx;
            const ring_pos = avail_idx & self.rx_queue.queue_mask;
            self.rx_queue.avail.ring[ring_pos] = desc_id;

            // Memory fence before updating avail.idx
            memoryBarrier();
            self.rx_queue.avail.idx = avail_idx +% 1;
        }

        // Notify device of new RX buffers
        self.notifyQueue(0);
    }

    /// Reclaims completed TX descriptors from the Used Ring
    pub fn reclaimTxBuffers(self: *VirtioNet) void {
        const used_idx = @atomicLoad(u16, &self.tx_queue.used.idx, .acquire);
        while (self.tx_queue.last_used_idx != used_idx) {
            const ring_pos = self.tx_queue.last_used_idx & self.tx_queue.queue_mask;
            const used_elem = self.tx_queue.used.ring[ring_pos];
            const hdr_id: u16 = @truncate(used_elem.id);
            if (hdr_id < self.tx_queue.active_size) {
                const data_id = self.tx_queue.descriptors[hdr_id].next;
                self.tx_queue.freeDescriptor(hdr_id);
                if (data_id < self.tx_queue.active_size) {
                    self.tx_queue.freeDescriptor(data_id);
                }
            }
            self.tx_queue.last_used_idx +%= 1;
        }
    }

    /// Sends an Ethernet frame over the TX Virtqueue using chained descriptors (VirtIO header + payload)
    pub fn sendPacket(self: *VirtioNet, payload: []const u8) !void {
        if (payload.len > 1514) return error.PacketTooLarge;
        self.reclaimTxBuffers();

        if (self.tx_queue.num_free < 2) return error.TxQueueFull;

        // 1. Allocate descriptor for 10-byte VirtioNetHeader
        const hdr_desc_id = self.tx_queue.allocateDescriptor() orelse return error.TxQueueFull;
        errdefer self.tx_queue.freeDescriptor(hdr_desc_id);

        // 2. Allocate descriptor for Ethernet payload
        const data_desc_id = self.tx_queue.allocateDescriptor() orelse return error.TxQueueFull;
        errdefer self.tx_queue.freeDescriptor(data_desc_id);

        // Configure header descriptor
        const hdr_len = self.getHeaderSize();
        self.tx_headers[hdr_desc_id] = .{};
        self.tx_queue.descriptors[hdr_desc_id].addr = @intFromPtr(&self.tx_headers[hdr_desc_id]);
        self.tx_queue.descriptors[hdr_desc_id].len = @intCast(hdr_len);
        self.tx_queue.descriptors[hdr_desc_id].flags = VRING_DESC_F_NEXT;
        self.tx_queue.descriptors[hdr_desc_id].next = data_desc_id;

        // Copy payload to driver-owned internal buffer to guarantee safe lifetime across async DMA
        @memcpy(self.tx_packet_buffers[data_desc_id][0..payload.len], payload);

        // Configure data descriptor
        self.tx_queue.descriptors[data_desc_id].addr = @intFromPtr(&self.tx_packet_buffers[data_desc_id]);
        self.tx_queue.descriptors[data_desc_id].len = @intCast(payload.len);
        self.tx_queue.descriptors[data_desc_id].flags = 0;
        self.tx_queue.descriptors[data_desc_id].next = 0;

        // Put head descriptor into Available Ring
        const avail_idx = self.tx_queue.avail.idx;
        const ring_pos = avail_idx & self.tx_queue.queue_mask;
        self.tx_queue.avail.ring[ring_pos] = hdr_desc_id;

        memoryBarrier();
        self.tx_queue.avail.idx = avail_idx +% 1;

        self.notifyQueue(1);
    }

    /// Polls RX queue for incoming Ethernet frames, stripping VirtIO network header
    pub fn pollPacket(self: *VirtioNet, out_buf: []u8) ?usize {
        const used_idx = @atomicLoad(u16, &self.rx_queue.used.idx, .acquire);
        if (used_idx == self.rx_queue.last_used_idx) {
            return null;
        }

        const ring_pos = self.rx_queue.last_used_idx & self.rx_queue.queue_mask;
        const used_elem = self.rx_queue.used.ring[ring_pos];
        const desc_id: u16 = @truncate(used_elem.id);
        const total_len = used_elem.len;

        self.rx_queue.last_used_idx +%= 1;

        const header_size = self.getHeaderSize();
        var copy_len: usize = 0;

        if (desc_id < self.rx_queue.active_size) {
            const safe_len = @min(@as(usize, total_len), self.rx_packet_buffers[desc_id].len);
            if (safe_len > header_size) {
                const payload_len = safe_len - header_size;
                copy_len = @min(out_buf.len, payload_len);
                const src = &self.rx_packet_buffers[desc_id];
                @memcpy(out_buf[0..copy_len], src[header_size .. header_size + copy_len]);
            }
            self.rx_queue.freeDescriptor(desc_id);
        }

        self.refillRxBuffers();
        return if (copy_len > 0) copy_len else null;
    }
};

pub var global_virtio_net = VirtioNet{};
