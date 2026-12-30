// Unified Platform Abstraction Layer (PAL) Interface
const std = @import("std");
const builtin = @import("builtin");

pub const host = @import("host.zig");
pub const wasm32_freestanding = @import("wasm32_freestanding.zig");
pub const freestanding_entry = @import("freestanding_entry.zig");
pub const wasm_ring0_decoder = @import("wasm_ring0_decoder.zig");
pub const arm_cortex_m = @import("arm_cortex_m.zig");
pub const riscv_rv32 = @import("riscv_rv32.zig");
pub const isr = @import("isr.zig");
pub const bootloader = @import("bootloader/uefi.zig");
pub const unikernel = @import("unikernel.zig");
pub const virtio_net = @import("drivers/virtio_net.zig");
pub const aarch64_unikernel = @import("aarch64_unikernel.zig");
pub const riscv64_unikernel = @import("riscv64_unikernel.zig");
pub const pit = @import("pit.zig");

pub const PlatformKind = enum {
    host,
    wasm32_freestanding,
    arm_cortex_m,
    riscv_rv32,
    unikernel,
};

pub const active_platform: PlatformKind = if (builtin.os.tag == .freestanding or builtin.os.tag == .uefi)
    if (builtin.cpu.arch == .wasm32 or builtin.cpu.arch == .wasm64)
        .wasm32_freestanding
    else if (builtin.cpu.arch == .arm or builtin.cpu.arch == .thumb)
        .arm_cortex_m
    else if (builtin.cpu.arch == .riscv32)
        .riscv_rv32
    else if (builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .riscv64)
        .unikernel
    else
        .wasm32_freestanding
else
    .host;

pub const ActiveFreestandingPAL = switch (active_platform) {
    .arm_cortex_m => arm_cortex_m.ArmCortexMPAL,
    .riscv_rv32 => riscv_rv32.RiscvRv32PAL,
    else => wasm32_freestanding.Wasm32FreestandingPAL,
};

const UnikernelStaticHeap = struct {
    const SIZE: usize = 16384;
    var buf: [SIZE]u8 align(16) = @splat(0);
    var fba: std.heap.FixedBufferAllocator = undefined;
    var inited: bool = false;
    var lock: std.atomic.Value(u8) = std.atomic.Value(u8).init(0);

    fn allocBytes(len: usize) ?[]u8 {
        if (len == 0) return null;
        while (lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
        defer lock.store(0, .release);
        if (!inited) {
            fba = std.heap.FixedBufferAllocator.init(&buf);
            inited = true;
        }
        return fba.allocator().alloc(u8, len) catch null;
    }

    fn freeBytes(bytes: []u8) void {
        if (bytes.len == 0) return;
        while (lock.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
        defer lock.store(0, .release);
        if (!inited) return;
        fba.allocator().free(bytes);
    }
};

const platform_tags = [5]PlatformKind{
    .host,
    .wasm32_freestanding,
    .arm_cortex_m,
    .riscv_rv32,
    .unikernel,
};

const OverAlignedHeader = struct {
    raw_ptr: [*]u8,
    raw_len: usize,
};

const pal_allocator_vtable = std.mem.Allocator.VTable{
    .alloc = palAlloc,
    .resize = std.mem.Allocator.noResize,
    .remap = std.mem.Allocator.noRemap,
    .free = palFree,
};

fn palFromCtx(ctx: *anyopaque) PAL {
    const tag_ptr: *const PlatformKind = @ptrCast(@alignCast(ctx));
    return .{ .platform = tag_ptr.* };
}

fn palAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    _ = ret_addr;
    const pal = palFromCtx(ctx);
    const align_bytes = alignment.toByteUnits();
    if (align_bytes <= 16) {
        const slice = pal.allocBytes(len) orelse return null;
        return slice.ptr;
    }
    const header_size = @sizeOf(OverAlignedHeader);
    const total = std.math.add(usize, len, align_bytes + header_size) catch return null;
    const raw = pal.allocBytes(total) orelse return null;
    const raw_addr = @intFromPtr(raw.ptr);
    const aligned_addr = std.mem.alignForward(usize, raw_addr + header_size, align_bytes);
    const hdr_ptr: *align(1) OverAlignedHeader = @ptrFromInt(aligned_addr - header_size);
    hdr_ptr.* = .{ .raw_ptr = raw.ptr, .raw_len = total };
    return @ptrFromInt(aligned_addr);
}

fn palFree(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    _ = ret_addr;
    const pal = palFromCtx(ctx);
    const align_bytes = alignment.toByteUnits();
    if (align_bytes <= 16) {
        pal.freeBytes(buf);
        return;
    }
    const header_size = @sizeOf(OverAlignedHeader);
    const hdr_ptr: *align(1) const OverAlignedHeader = @ptrFromInt(@intFromPtr(buf.ptr) - header_size);
    const hdr = hdr_ptr.*;
    pal.freeBytes(hdr.raw_ptr[0..hdr.raw_len]);
}

pub const PAL = struct {
    platform: PlatformKind = active_platform,

    pub fn allocBytes(self: PAL, len: usize) ?[]u8 {
        if (len == 0) return null;
        return switch (self.platform) {
            .host => std.heap.page_allocator.alloc(u8, len) catch null,
            .wasm32_freestanding => if (freestanding_entry.zygos_freestanding_alloc(len)) |ptr| ptr[0..len] else null,
            .arm_cortex_m => arm_cortex_m.ArmCortexMPAL.allocBytes(len),
            .riscv_rv32 => riscv_rv32.RiscvRv32PAL.allocBytes(len),
            .unikernel => UnikernelStaticHeap.allocBytes(len),
        };
    }

    pub fn freeBytes(self: PAL, bytes: []u8) void {
        if (bytes.len == 0) return;
        switch (self.platform) {
            .host => std.heap.page_allocator.free(bytes),
            .wasm32_freestanding => freestanding_entry.zygos_freestanding_free(bytes.ptr, bytes.len),
            .arm_cortex_m => arm_cortex_m.ArmCortexMPAL.freeBytes(bytes),
            .riscv_rv32 => riscv_rv32.RiscvRv32PAL.freeBytes(bytes),
            .unikernel => UnikernelStaticHeap.freeBytes(bytes),
        }
    }

    pub fn allocator(self: PAL) std.mem.Allocator {
        if (self.platform == .host) {
            return std.heap.page_allocator;
        }
        return .{
            .ptr = @ptrCast(@constCast(&platform_tags[@backingInt(self.platform)])),
            .vtable = &pal_allocator_vtable,
        };
    }

    pub fn getTimestampNs(self: PAL) i128 {
        return switch (self.platform) {
            .host => host.HostPAL.getTimestampNs(),
            .wasm32_freestanding => wasm32_freestanding.Wasm32FreestandingPAL.getTimestampNs(),
            .arm_cortex_m => arm_cortex_m.ArmCortexMPAL.getTimestampNs(),
            .riscv_rv32 => riscv_rv32.RiscvRv32PAL.getTimestampNs(),
            .unikernel => {
                if (comptime builtin.cpu.arch == .aarch64) {
                    return aarch64_unikernel.getTimestampNs();
                } else if (comptime builtin.cpu.arch == .riscv64) {
                    return riscv64_unikernel.getTimestampNs();
                } else {
                    return pit.getTimestampNs();
                }
            },
        };
    }

    pub fn writeConsole(self: PAL, bytes: []const u8) void {
        switch (self.platform) {
            .host => host.HostPAL.writeConsole(bytes),
            .wasm32_freestanding => wasm32_freestanding.Wasm32FreestandingPAL.writeConsole(bytes),
            .arm_cortex_m => arm_cortex_m.ArmCortexMPAL.writeConsole(bytes),
            .riscv_rv32 => riscv_rv32.RiscvRv32PAL.writeConsole(bytes),
            .unikernel => {
                if (comptime builtin.cpu.arch == .aarch64) {
                    aarch64_unikernel.uart.writeString(bytes);
                } else if (comptime builtin.cpu.arch == .riscv64) {
                    riscv64_unikernel.uart.writeString(bytes);
                } else {
                    for (bytes) |b| {
                        unikernel.Serial.writeByte(b);
                    }
                }
            },
        }
    }

    pub fn writeErr(self: PAL, bytes: []const u8) void {
        switch (self.platform) {
            .host => host.HostPAL.writeErr(bytes),
            .wasm32_freestanding => wasm32_freestanding.Wasm32FreestandingPAL.writeErr(bytes),
            .arm_cortex_m => arm_cortex_m.ArmCortexMPAL.writeErr(bytes),
            .riscv_rv32 => riscv_rv32.RiscvRv32PAL.writeErr(bytes),
            .unikernel => {
                if (comptime builtin.cpu.arch == .aarch64) {
                    aarch64_unikernel.uart.writeString(bytes);
                } else if (comptime builtin.cpu.arch == .riscv64) {
                    riscv64_unikernel.uart.writeString(bytes);
                } else {
                    for (bytes) |b| {
                        unikernel.Serial.writeByte(b);
                    }
                }
            },
        }
    }

    pub fn handleTrap(self: PAL, code: u32, address: usize) void {
        switch (self.platform) {
            .host => host.HostPAL.handleTrap(code, address),
            .wasm32_freestanding => wasm32_freestanding.Wasm32FreestandingPAL.handleTrap(code, address),
            .arm_cortex_m => arm_cortex_m.ArmCortexMPAL.handleTrap(code, address),
            .riscv_rv32 => riscv_rv32.RiscvRv32PAL.handleTrap(code, address),
            .unikernel => {
                const max_code = @backingInt(isr.TrapCode.hardware_fault);
                const trap_code: isr.TrapCode = if (code <= max_code) @fromBackingInt(@intCast(code)) else .hardware_fault;
                isr.ISRVectorTable.dispatchTrap(.{
                    .code = trap_code,
                    .fault_address = address,
                    .pc = 0,
                    .active = true,
                });
                if (comptime builtin.os.tag == .freestanding or builtin.os.tag == .uefi) {
                    self.writeErr("[ZYGOS-PAL-TRAP]\r\n");
                    if (comptime builtin.cpu.arch == .x86_64) {
                        unikernel.CpuControl.hlt();
                    } else if (comptime builtin.cpu.arch == .aarch64) {
                        while (true) asm volatile ("wfi" ::: .{ .memory = true });
                    } else if (comptime builtin.cpu.arch == .riscv64) {
                        while (true) asm volatile ("wfi" ::: .{ .memory = true });
                    }
                }
            },
        }
    }
};

// Static default PAL instance
pub const default_pal = PAL{ .platform = active_platform };

pub fn nanoTimestamp() i128 {
    return default_pal.getTimestampNs();
}

pub fn print(bytes: []const u8) void {
    default_pal.writeConsole(bytes);
}

pub fn printErr(bytes: []const u8) void {
    default_pal.writeErr(bytes);
}

pub fn allocBytes(len: usize) ?[]u8 {
    return default_pal.allocBytes(len);
}

pub fn freeBytes(bytes: []u8) void {
    default_pal.freeBytes(bytes);
}

pub fn allocator() std.mem.Allocator {
    return default_pal.allocator();
}
