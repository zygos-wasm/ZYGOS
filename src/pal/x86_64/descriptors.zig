const std = @import("std");

/// GDT and IDT Structures for Long Mode Ring 0 Execution
/// LGDT and LIDT require an exact 10-byte memory operand (2 bytes limit + 8 bytes linear base)
pub const GdtDescriptor = extern struct {
    limit: u16,
    base: [8]u8,

    pub fn init(limit: u16, base_addr: u64) GdtDescriptor {
        return .{
            .limit = limit,
            .base = @bitCast(base_addr),
        };
    }

    pub fn getBase(self: *const GdtDescriptor) u64 {
        return @bitCast(self.base);
    }
};

comptime {
    std.debug.assert(@sizeOf(GdtDescriptor) == 10);
}

pub const GdtEntry = packed struct(u64) {
    limit_low: u16 = 0xFFFF,
    base_low: u24 = 0,
    accessed: bool = false,
    read_write: bool = true,
    conforming_expand_down: bool = false,
    executable: bool = false,
    descriptor_type: bool = true, // 1 = code/data
    privilege_level: u2 = 0, // Ring 0
    present: bool = true,
    limit_high: u4 = 0xF,
    available: bool = false,
    long_mode: bool = false,
    default_operation_size: bool = false,
    granularity: bool = true,
    base_high: u8 = 0,
};

pub const TaskStateSegment = extern struct {
    reserved0: u32 = 0,
    rsp0: u64 align(4) = 0,
    rsp1: u64 align(4) = 0,
    rsp2: u64 align(4) = 0,
    reserved1: u64 align(4) = 0,
    ist1: u64 align(4) = 0,
    ist2: u64 align(4) = 0,
    ist3: u64 align(4) = 0,
    ist4: u64 align(4) = 0,
    ist5: u64 align(4) = 0,
    ist6: u64 align(4) = 0,
    ist7: u64 align(4) = 0,
    reserved2: u64 align(4) = 0,
    reserved3: u16 = 0,
    iomap_base: u16 = @sizeOf(TaskStateSegment),
};

comptime {
    std.debug.assert(@sizeOf(TaskStateSegment) == 104);
    std.debug.assert(@offsetOf(TaskStateSegment, "rsp0") == 4);
    std.debug.assert(@offsetOf(TaskStateSegment, "ist1") == 36);
    std.debug.assert(@offsetOf(TaskStateSegment, "iomap_base") == 102);
}

pub const LongModeGDT = extern struct {
    null_desc: u64 = 0,
    kernel_code: u64 = 0x00AF9A000000FFFF, // CS = 0x08 (Long Mode, Ring 0, Executable, Readable)
    kernel_data: u64 = 0x00CF92000000FFFF, // DS/SS = 0x10 (Ring 0, Writable)
    tss_low: u64 = 0, // Selector 0x18 (Low 64 bits of TSS descriptor)
    tss_high: u64 = 0, // Selector 0x18 + 8 (High 64 bits of TSS descriptor)

    pub fn setTss(self: *LongModeGDT, tss_ptr: *const TaskStateSegment) void {
        const base = @intFromPtr(tss_ptr);
        const limit: u32 = @sizeOf(TaskStateSegment) - 1;

        var low: u64 = (limit & 0xFFFF);
        low |= @as(u64, base & 0xFFFF) << 16;
        low |= @as(u64, (base >> 16) & 0xFF) << 32;
        low |= @as(u64, 0x89) << 40; // 64-bit TSS (Available, Ring 0)
        low |= @as(u64, (limit >> 16) & 0x0F) << 48;
        low |= @as(u64, (base >> 24) & 0xFF) << 56;

        const high: u64 = (base >> 32) & 0xFFFF_FFFF;

        self.tss_low = low;
        self.tss_high = high;
    }

    pub fn getDescriptor(self: *const LongModeGDT) GdtDescriptor {
        return GdtDescriptor.init(@sizeOf(LongModeGDT) - 1, @intFromPtr(self));
    }
};

pub const IdtEntry = extern struct {
    offset_low: u16 = 0,
    segment_selector: u16 = 0x08,
    ist: u8 = 0,
    type_attributes: u8 = 0x8E, // Present, Ring 0, 64-bit Interrupt Gate
    offset_mid: u16 = 0,
    offset_high: u32 = 0,
    reserved: u32 = 0,

    pub fn setHandler(self: *IdtEntry, handler_fn: u64) void {
        self.setHandlerWithIst(handler_fn, 0);
    }

    pub fn setHandlerWithIst(self: *IdtEntry, handler_fn: u64, ist_index: u8) void {
        self.offset_low = @truncate(handler_fn);
        self.offset_mid = @truncate(handler_fn >> 16);
        self.offset_high = @truncate(handler_fn >> 32);
        self.segment_selector = 0x08;
        self.ist = ist_index;
        self.type_attributes = 0x8E;
        self.reserved = 0;
    }
};

pub const LongModeIDT = extern struct {
    entries: [256]IdtEntry = @splat(.{}),

    pub fn setHandler(self: *LongModeIDT, vector: u8, handler: u64) void {
        self.entries[vector].setHandler(handler);
    }

    pub fn setHandlerWithIst(self: *LongModeIDT, vector: u8, handler: u64, ist: u8) void {
        self.entries[vector].setHandlerWithIst(handler, ist);
    }

    pub fn getDescriptor(self: *const LongModeIDT) GdtDescriptor {
        return GdtDescriptor.init(@sizeOf(LongModeIDT) - 1, @intFromPtr(self));
    }
};
