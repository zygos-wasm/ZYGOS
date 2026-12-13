//! virtio_mmio_net.zig — VirtIO-Net MMIO (v1/v2) Bare-Metal Driver for AArch64

const std = @import("std");
const builtin = @import("builtin");
const virtio_net = @import("virtio_net.zig");

const Virtqueue = virtio_net.Virtqueue;
const VirtioNetHeader = virtio_net.VirtioNetHeader;
const QUEUE_SIZE = virtio_net.QUEUE_SIZE;

pub const VIRTIO_MMIO_MAGIC: u32 = 0x74726976;
pub const VIRTIO_MMIO_BASE_START: u64 = 0x0a00_0000;
pub const VIRTIO_MMIO_STRIDE: u64 = 0x200;
pub const VIRTIO_MMIO_SLOTS: usize = 32;

const REG_MAGIC: u32 = 0x000;
const REG_VERSION: u32 = 0x004;
const REG_DEVICE_ID: u32 = 0x008;
const REG_DEV_FEATURES: u32 = 0x010;
const REG_DEV_FEATURES_SEL: u32 = 0x014;
const REG_DRV_FEATURES: u32 = 0x020;
const REG_DRV_FEATURES_SEL: u32 = 0x024;
const REG_GUEST_PAGE_SIZE: u32 = 0x028;
const REG_QUEUE_SEL: u32 = 0x030;
const REG_QUEUE_NUM_MAX: u32 = 0x034;
const REG_QUEUE_NUM: u32 = 0x038;
const REG_QUEUE_ALIGN: u32 = 0x03C;
const REG_QUEUE_PFN: u32 = 0x040;
const REG_QUEUE_READY: u32 = 0x044;
const REG_QUEUE_NOTIFY: u32 = 0x050;
const REG_STATUS: u32 = 0x070;
const REG_QUEUE_DESC_LOW: u32 = 0x080;
const REG_QUEUE_DESC_HIGH: u32 = 0x084;
const REG_QUEUE_DRV_LOW: u32 = 0x090;
const REG_QUEUE_DRV_HIGH: u32 = 0x094;
const REG_QUEUE_DEV_LOW: u32 = 0x0A0;
const REG_QUEUE_DEV_HIGH: u32 = 0x0A4;
const REG_CONFIG_MAC: u32 = 0x100;

inline fn dmbIsh() void {
    if (comptime builtin.cpu.arch == .aarch64) {
        asm volatile ("dmb ish" ::: .{ .memory = true });
    } else if (comptime builtin.cpu.arch == .riscv64) {
        asm volatile ("fence rw, rw" ::: .{ .memory = true });
    }
}

const is_mmio_target = builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .riscv64;

pub const VirtioMmioNet = struct {
    mmio_base: u64 = 0,
    version: u32 = 0,
    mac_address: [6]u8 = .{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x57 },
    rx_queue: Virtqueue align(4096) = .{},
    tx_queue: Virtqueue align(4096) = .{},
    rx_buffers: [QUEUE_SIZE][1536]u8 align(4096) = @splat(@splat(0)),
    tx_buffers: [QUEUE_SIZE][1536]u8 align(4096) = @splat(@splat(0)),
    last_rx_used_idx: u16 = 0,
    last_tx_used_idx: u16 = 0,
    tx_next_desc: u16 = 0,
    initialized: bool = false,

    inline fn read32(self: *const VirtioMmioNet, off: u32) u32 {
        if (comptime !is_mmio_target) return 0;
        const ptr: *const volatile u32 = @ptrFromInt(self.mmio_base + off);
        return ptr.*;
    }

    inline fn write32(self: *const VirtioMmioNet, off: u32, val: u32) void {
        if (comptime !is_mmio_target) return;
        const ptr: *volatile u32 = @ptrFromInt(self.mmio_base + off);
        ptr.* = val;
    }

    inline fn read8(self: *const VirtioMmioNet, off: u32) u8 {
        if (comptime !is_mmio_target) return 0;
        const ptr: *const volatile u8 = @ptrFromInt(self.mmio_base + off);
        return ptr.*;
    }

    pub fn discoverAndInit(self: *VirtioMmioNet) bool {
        return self.discoverAndInitRange(VIRTIO_MMIO_BASE_START, VIRTIO_MMIO_STRIDE, VIRTIO_MMIO_SLOTS);
    }

    pub fn discoverAndInitRange(self: *VirtioMmioNet, base_start: u64, stride: u64, slots: usize) bool {
        if (comptime !is_mmio_target) return false;
        var slot: usize = 0;
        while (slot < slots) : (slot += 1) {
            self.mmio_base = base_start + @as(u64, slot) * stride;
            if (self.read32(REG_MAGIC) != VIRTIO_MMIO_MAGIC) continue;
            if (self.read32(REG_DEVICE_ID) != 1) continue;
            self.version = self.read32(REG_VERSION);
            if (self.version != 1 and self.version != 2) continue;
            return self.initDevice();
        }
        self.mmio_base = 0;
        return false;
    }

    fn initDevice(self: *VirtioMmioNet) bool {
        self.write32(REG_STATUS, 0);
        dmbIsh();
        var reset_spins: usize = 0;
        while (self.read32(REG_STATUS) != 0 and reset_spins < 100_000) : (reset_spins += 1) {
            std.atomic.spinLoopHint();
        }
        if (self.read32(REG_STATUS) != 0) return false;
        self.write32(REG_STATUS, virtio_net.VIRTIO_STATUS_ACKNOWLEDGE);
        self.write32(REG_STATUS, virtio_net.VIRTIO_STATUS_ACKNOWLEDGE | virtio_net.VIRTIO_STATUS_DRIVER);

        if (self.version == 1) {
            self.write32(REG_GUEST_PAGE_SIZE, 4096);
            const feats = self.read32(REG_DEV_FEATURES);
            self.write32(REG_DRV_FEATURES, feats & @as(u32, @truncate(virtio_net.VIRTIO_NET_F_MAC)));
        } else {
            self.write32(REG_DEV_FEATURES_SEL, 0);
            const f0 = self.read32(REG_DEV_FEATURES);
            self.write32(REG_DRV_FEATURES_SEL, 0);
            self.write32(REG_DRV_FEATURES, f0 & @as(u32, @truncate(virtio_net.VIRTIO_NET_F_MAC)));
            self.write32(REG_DEV_FEATURES_SEL, 1);
            const f1 = self.read32(REG_DEV_FEATURES);
            self.write32(REG_DRV_FEATURES_SEL, 1);
            self.write32(REG_DRV_FEATURES, f1 & 1); // VIRTIO_F_VERSION_1 (bit 32)
            self.write32(REG_STATUS, virtio_net.VIRTIO_STATUS_ACKNOWLEDGE | virtio_net.VIRTIO_STATUS_DRIVER | virtio_net.VIRTIO_STATUS_FEATURES_OK);
            dmbIsh();
            if ((self.read32(REG_STATUS) & virtio_net.VIRTIO_STATUS_FEATURES_OK) == 0) {
                self.write32(REG_STATUS, virtio_net.VIRTIO_STATUS_FAILED);
                return false;
            }
        }

        for (0..6) |i| {
            self.mac_address[i] = self.read8(REG_CONFIG_MAC + @as(u32, @intCast(i)));
        }

        if (!self.setupQueue(0, &self.rx_queue)) return false;
        if (!self.setupQueue(1, &self.tx_queue)) return false;

        // Populate all RX descriptors
        for (0..QUEUE_SIZE) |i| {
            self.rx_queue.descriptors[i] = .{
                .addr = @intFromPtr(&self.rx_buffers[i]),
                .len = 1536,
                .flags = virtio_net.VRING_DESC_F_WRITE,
                .next = 0,
            };
            self.rx_queue.avail.ring[i] = @intCast(i);
        }
        dmbIsh();
        self.rx_queue.avail.idx = QUEUE_SIZE;
        dmbIsh();
        self.write32(REG_QUEUE_NOTIFY, 0);

        const ok_status: u32 = virtio_net.VIRTIO_STATUS_ACKNOWLEDGE | virtio_net.VIRTIO_STATUS_DRIVER |
            (if (self.version == 2) @as(u32, virtio_net.VIRTIO_STATUS_FEATURES_OK) else 0) |
            virtio_net.VIRTIO_STATUS_DRIVER_OK;
        self.write32(REG_STATUS, ok_status);
        dmbIsh();
        self.initialized = true;
        return true;
    }

    fn setupQueue(self: *VirtioMmioNet, q_idx: u32, q: *Virtqueue) bool {
        self.write32(REG_QUEUE_SEL, q_idx);
        const max_sz = self.read32(REG_QUEUE_NUM_MAX);
        if (max_sz < QUEUE_SIZE) return false;
        self.write32(REG_QUEUE_NUM, QUEUE_SIZE);
        if (self.version == 1) {
            self.write32(REG_QUEUE_ALIGN, 4096);
            self.write32(REG_QUEUE_PFN, @intCast(@intFromPtr(q) >> 12));
        } else {
            const desc_addr = @intFromPtr(&q.descriptors);
            const avail_addr = @intFromPtr(&q.avail);
            const used_addr = @intFromPtr(&q.used);
            self.write32(REG_QUEUE_DESC_LOW, @truncate(desc_addr));
            self.write32(REG_QUEUE_DESC_HIGH, @truncate(desc_addr >> 32));
            self.write32(REG_QUEUE_DRV_LOW, @truncate(avail_addr));
            self.write32(REG_QUEUE_DRV_HIGH, @truncate(avail_addr >> 32));
            self.write32(REG_QUEUE_DEV_LOW, @truncate(used_addr));
            self.write32(REG_QUEUE_DEV_HIGH, @truncate(used_addr >> 32));
            self.write32(REG_QUEUE_READY, 1);
        }
        return true;
    }

    pub fn sendPacket(self: *VirtioMmioNet, data: []const u8) !void {
        if (!self.initialized) return error.NotReady;
        if (data.len > 1514) return error.PacketTooLarge;
        dmbIsh();
        const used_idx = @atomicLoad(u16, &self.tx_queue.used.idx, .acquire);
        while (self.last_tx_used_idx != used_idx) {
            self.last_tx_used_idx +%= 1;
        }
        const in_flight = self.tx_queue.avail.idx -% self.last_tx_used_idx;
        if (in_flight >= QUEUE_SIZE) return error.TxQueueFull;

        const idx = self.tx_next_desc;
        self.tx_next_desc = (self.tx_next_desc + 1) % QUEUE_SIZE;
        const hdr_size: usize = if (self.version == 1) 10 else @sizeOf(VirtioNetHeader);
        @memset(self.tx_buffers[idx][0..hdr_size], 0);
        @memcpy(self.tx_buffers[idx][hdr_size .. hdr_size + data.len], data);
        self.tx_queue.descriptors[idx] = .{
            .addr = @intFromPtr(&self.tx_buffers[idx]),
            .len = @intCast(hdr_size + data.len),
            .flags = 0,
            .next = 0,
        };
        const avail_slot = self.tx_queue.avail.idx % QUEUE_SIZE;
        self.tx_queue.avail.ring[avail_slot] = idx;
        dmbIsh();
        self.tx_queue.avail.idx +%= 1;
        dmbIsh();
        self.write32(REG_QUEUE_NOTIFY, 1);
    }

    pub fn pollPacket(self: *VirtioMmioNet, out_buf: []u8) ?usize {
        if (!self.initialized) return null;
        dmbIsh();
        const used_idx = @atomicLoad(u16, &self.rx_queue.used.idx, .acquire);
        if (self.last_rx_used_idx == used_idx) return null;
        const used_slot = self.last_rx_used_idx % QUEUE_SIZE;
        const elem = self.rx_queue.used.ring[used_slot];
        self.last_rx_used_idx +%= 1;

        const desc_idx: usize = @intCast(elem.id % QUEUE_SIZE);
        const hdr_size: usize = if (self.version == 1) 10 else @sizeOf(VirtioNetHeader);
        const safe_len = @min(@as(usize, elem.len), self.rx_buffers[desc_idx].len);
        var copy_len: usize = 0;
        if (safe_len > hdr_size) {
            const payload_len = safe_len - hdr_size;
            copy_len = @min(payload_len, out_buf.len);
            @memcpy(out_buf[0..copy_len], self.rx_buffers[desc_idx][hdr_size .. hdr_size + copy_len]);
        }

        const avail_slot = self.rx_queue.avail.idx % QUEUE_SIZE;
        self.rx_queue.avail.ring[avail_slot] = @intCast(desc_idx);
        dmbIsh();
        self.rx_queue.avail.idx +%= 1;
        dmbIsh();
        self.write32(REG_QUEUE_NOTIFY, 0);
        return if (copy_len > 0) copy_len else null;
    }
};
