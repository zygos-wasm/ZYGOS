//! uefi.zig — UEFI 2.10 Freestanding Bootloader for ZYGOS Bare-Metal Unikernel
//!
//! Provides UEFI entrypoint (efi_main), EFI system table bindings,
//! memory map extraction, graphics output initialization (GOP),
//! ACPI RSDP discovery, and atomic ExitBootServices handoff to Ring 0 Long Mode.

const std = @import("std");
const builtin = @import("builtin");
const unikernel = @import("../unikernel.zig");

pub const efi_cc: std.builtin.CallingConvention = if (builtin.os.tag == .windows or builtin.os.tag == .uefi) .winapi else .c;

pub const EFI_HANDLE = ?*anyopaque;
pub const EFI_STATUS = usize;

pub const EFI_SUCCESS: EFI_STATUS = 0;
pub const EFI_LOAD_ERROR: EFI_STATUS = 1 | (@as(usize, 1) << (@bitSizeOf(usize) - 1));
pub const EFI_INVALID_PARAMETER: EFI_STATUS = 2 | (@as(usize, 1) << (@bitSizeOf(usize) - 1));
pub const EFI_UNSUPPORTED: EFI_STATUS = 3 | (@as(usize, 1) << (@bitSizeOf(usize) - 1));
pub const EFI_BAD_BUFFER_SIZE: EFI_STATUS = 4 | (@as(usize, 1) << (@bitSizeOf(usize) - 1));
pub const EFI_BUFFER_TOO_SMALL: EFI_STATUS = 5 | (@as(usize, 1) << (@bitSizeOf(usize) - 1));
pub const EFI_NOT_READY: EFI_STATUS = 6 | (@as(usize, 1) << (@bitSizeOf(usize) - 1));
pub const EFI_DEVICE_ERROR: EFI_STATUS = 7 | (@as(usize, 1) << (@bitSizeOf(usize) - 1));
pub const EFI_OUT_OF_RESOURCES: EFI_STATUS = 9 | (@as(usize, 1) << (@bitSizeOf(usize) - 1));
pub const EFI_NOT_FOUND: EFI_STATUS = 14 | (@as(usize, 1) << (@bitSizeOf(usize) - 1));
pub const EFI_SECURITY_VIOLATION: EFI_STATUS = 26 | (@as(usize, 1) << (@bitSizeOf(usize) - 1));

pub const EFI_GUID = extern struct {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [8]u8,

    pub fn equals(self: EFI_GUID, other: EFI_GUID) bool {
        return self.data1 == other.data1 and
            self.data2 == other.data2 and
            self.data3 == other.data3 and
            std.mem.eql(u8, &self.data4, &other.data4);
    }
};

pub const ACPI_20_TABLE_GUID = EFI_GUID{
    .data1 = 0x8868e871,
    .data2 = 0xe4f1,
    .data3 = 0x11d3,
    .data4 = [_]u8{ 0xbc, 0x22, 0x00, 0x80, 0xc7, 0x3c, 0x88, 0x81 },
};

pub const ACPI_10_TABLE_GUID = EFI_GUID{
    .data1 = 0xeb9d2d30,
    .data2 = 0x2d88,
    .data3 = 0x11d3,
    .data4 = [_]u8{ 0x9a, 0x16, 0x00, 0x90, 0x27, 0x3f, 0xc1, 0x4d },
};

pub const EFI_GRAPHICS_OUTPUT_PROTOCOL_GUID = EFI_GUID{
    .data1 = 0x9042a9de,
    .data2 = 0x23dc,
    .data3 = 0x4a38,
    .data4 = [_]u8{ 0x96, 0xfb, 0x7a, 0xde, 0xd0, 0x80, 0x51, 0x6a },
};

pub const EFI_TABLE_HEADER = extern struct {
    signature: u64,
    revision: u32,
    header_size: u32,
    crc32: u32,
    reserved: u32,
};

pub const EFI_CONFIGURATION_TABLE = extern struct {
    vendor_guid: EFI_GUID,
    vendor_table: ?*anyopaque,
};

pub const EFI_SIMPLE_TEXT_OUTPUT_PROTOCOL = extern struct {
    reset: *const fn (?*const EFI_SIMPLE_TEXT_OUTPUT_PROTOCOL, bool) callconv(efi_cc) EFI_STATUS,
    output_string: *const fn (?*const EFI_SIMPLE_TEXT_OUTPUT_PROTOCOL, [*:0]const u16) callconv(efi_cc) EFI_STATUS,
    test_string: ?*anyopaque,
    query_mode: ?*anyopaque,
    set_mode: ?*anyopaque,
    set_attribute: ?*anyopaque,
    clear_screen: *const fn (?*const EFI_SIMPLE_TEXT_OUTPUT_PROTOCOL) callconv(efi_cc) EFI_STATUS,
    set_cursor_position: ?*anyopaque,
    enable_cursor: ?*anyopaque,
    mode: ?*anyopaque,
};

pub const EFI_PIXEL_FORMAT = enum(u32) {
    PixelRedGreenBlueReserved8BitPerColor,
    PixelBlueGreenRedReserved8BitPerColor,
    PixelBitMask,
    PixelBltOnly,
    PixelFormatMax,
};

pub const EFI_PIXEL_BITMASK = extern struct {
    red_mask: u32 = 0,
    green_mask: u32 = 0,
    blue_mask: u32 = 0,
    reserved_mask: u32 = 0,
};

pub const EFI_GRAPHICS_OUTPUT_MODE_INFORMATION = extern struct {
    version: u32,
    horizontal_resolution: u32,
    vertical_resolution: u32,
    pixel_format: EFI_PIXEL_FORMAT,
    pixel_information: EFI_PIXEL_BITMASK,
    pixels_per_scan_line: u32,
};

pub const EFI_GRAPHICS_OUTPUT_PROTOCOL_MODE = extern struct {
    max_mode: u32,
    mode: u32,
    info: ?*const EFI_GRAPHICS_OUTPUT_MODE_INFORMATION,
    size_of_info: usize,
    frame_buffer_base: u64,
    frame_buffer_size: usize,
};

pub const EFI_GRAPHICS_OUTPUT_PROTOCOL = extern struct {
    query_mode: *const fn (?*const EFI_GRAPHICS_OUTPUT_PROTOCOL, u32, *usize, *?*const EFI_GRAPHICS_OUTPUT_MODE_INFORMATION) callconv(efi_cc) EFI_STATUS,
    set_mode: *const fn (?*const EFI_GRAPHICS_OUTPUT_PROTOCOL, u32) callconv(efi_cc) EFI_STATUS,
    blt: ?*anyopaque,
    mode: ?*const EFI_GRAPHICS_OUTPUT_PROTOCOL_MODE,
};

pub const EFI_MEMORY_TYPE = enum(u32) {
    EfiReservedMemoryType,
    EfiLoaderCode,
    EfiLoaderData,
    EfiBootServicesCode,
    EfiBootServicesData,
    EfiRuntimeServicesCode,
    EfiRuntimeServicesData,
    EfiConventionalMemory,
    EfiUnusableMemory,
    EfiACPIReclaimMemory,
    EfiACPIMemoryNVS,
    EfiMemoryMappedIO,
    EfiMemoryMappedIOPortSpace,
    EfiPalCode,
    EfiPersistentMemory,
    EfiMaxMemoryType,

    pub fn isUsable(self: EFI_MEMORY_TYPE) bool {
        return switch (self) {
            .EfiLoaderCode,
            .EfiLoaderData,
            .EfiBootServicesCode,
            .EfiBootServicesData,
            .EfiConventionalMemory,
            => true,
            else => false,
        };
    }
};

pub const EFI_MEMORY_DESCRIPTOR = extern struct {
    memory_type: EFI_MEMORY_TYPE,
    physical_start: u64,
    virtual_start: u64,
    number_of_pages: u64,
    attribute: u64,
};

pub const EFI_ALLOCATE_TYPE = enum(u32) {
    AllocateAnyPages,
    AllocateMaxAddress,
    AllocateAddress,
    MaxAllocateType,
};

pub const EFI_INTERFACE_TYPE = enum(u32) {
    EFI_NATIVE_INTERFACE,
};

pub const EFI_LOCATE_SEARCH_TYPE = enum(u32) {
    AllHandles,
    ByRegisterNotify,
    ByProtocol,
};

pub const EFI_BOOT_SERVICES = extern struct {
    hdr: EFI_TABLE_HEADER,
    raise_tpl: ?*anyopaque,
    restore_tpl: ?*anyopaque,
    allocate_pages: *const fn (EFI_ALLOCATE_TYPE, EFI_MEMORY_TYPE, usize, *u64) callconv(efi_cc) EFI_STATUS,
    free_pages: *const fn (u64, usize) callconv(efi_cc) EFI_STATUS,
    get_memory_map: *const fn (*usize, [*]u8, *usize, *usize, *u32) callconv(efi_cc) EFI_STATUS,
    allocate_pool: *const fn (EFI_MEMORY_TYPE, usize, *?*anyopaque) callconv(efi_cc) EFI_STATUS,
    free_pool: *const fn (*anyopaque) callconv(efi_cc) EFI_STATUS,
    create_event: ?*anyopaque,
    set_timer: ?*anyopaque,
    wait_for_event: ?*anyopaque,
    signal_event: ?*anyopaque,
    close_event: ?*anyopaque,
    check_event: ?*anyopaque,
    install_protocol_interface: ?*anyopaque,
    reinstall_protocol_interface: ?*anyopaque,
    uninstall_protocol_interface: ?*anyopaque,
    handle_protocol: *const fn (EFI_HANDLE, *const EFI_GUID, *?*anyopaque) callconv(efi_cc) EFI_STATUS,
    reserved: ?*anyopaque,
    register_protocol_notify: ?*anyopaque,
    locate_handle: ?*anyopaque,
    locate_device_path: ?*anyopaque,
    install_configuration_table: ?*anyopaque,
    load_image: ?*anyopaque,
    start_image: ?*anyopaque,
    exit: ?*anyopaque,
    unload_image: ?*anyopaque,
    exit_boot_services: *const fn (EFI_HANDLE, usize) callconv(efi_cc) EFI_STATUS,
    get_next_monotonic_count: ?*anyopaque,
    stall: *const fn (usize) callconv(efi_cc) EFI_STATUS,
    set_watchdog_timer: *const fn (usize, u64, usize, ?[*:0]const u16) callconv(efi_cc) EFI_STATUS,
    connect_controller: ?*anyopaque,
    disconnect_controller: ?*anyopaque,
    open_protocol: ?*anyopaque,
    close_protocol: ?*anyopaque,
    open_protocol_information: ?*anyopaque,
    protocols_per_handle: ?*anyopaque,
    locate_handle_buffer: *const fn (EFI_LOCATE_SEARCH_TYPE, ?*const EFI_GUID, ?*anyopaque, *usize, *?[*]EFI_HANDLE) callconv(efi_cc) EFI_STATUS,
    locate_protocol: *const fn (*const EFI_GUID, ?*anyopaque, *?*anyopaque) callconv(efi_cc) EFI_STATUS,
};

pub const EFI_RUNTIME_SERVICES = extern struct {
    hdr: EFI_TABLE_HEADER,
    get_time: ?*anyopaque,
    set_time: ?*anyopaque,
    get_wakeup_time: ?*anyopaque,
    set_wakeup_time: ?*anyopaque,
    set_virtual_address_map: ?*anyopaque,
    convert_pointer: ?*anyopaque,
    get_variable: ?*anyopaque,
    get_next_variable_name: ?*anyopaque,
    set_variable: ?*anyopaque,
    get_next_high_monotonic_count: ?*anyopaque,
    reset_system: *const fn (u32, EFI_STATUS, usize, ?*anyopaque) callconv(efi_cc) noreturn,
};

pub const EFI_SYSTEM_TABLE = extern struct {
    hdr: EFI_TABLE_HEADER,
    firmware_vendor: ?[*:0]const u16,
    firmware_revision: u32,
    console_in_handle: EFI_HANDLE,
    con_in: ?*anyopaque,
    console_out_handle: EFI_HANDLE,
    con_out: ?*const EFI_SIMPLE_TEXT_OUTPUT_PROTOCOL,
    standard_error_handle: EFI_HANDLE,
    std_err: ?*const EFI_SIMPLE_TEXT_OUTPUT_PROTOCOL,
    runtime_services: ?*const EFI_RUNTIME_SERVICES,
    boot_services: ?*const EFI_BOOT_SERVICES,
    number_of_table_entries: usize,
    configuration_table: ?[*]const EFI_CONFIGURATION_TABLE,
};

/// High-integrity Boot Information handed off from UEFI Bootloader to Ring 0 Kernel
pub const BootInfo = extern struct {
    magic: u64 = 0x5A59474F535F554B, // "ZYGOS_UK"
    version: u32 = 1,
    reserved: u32 = 0,
    memory_map_addr: u64 = 0,
    memory_map_size: u64 = 0,
    memory_descriptor_size: u64 = 0,
    memory_descriptor_version: u32 = 0,
    reserved2: u32 = 0,
    framebuffer_base: u64 = 0,
    framebuffer_size: u64 = 0,
    framebuffer_width: u32 = 0,
    framebuffer_height: u32 = 0,
    framebuffer_pitch: u32 = 0,
    pixel_format: u32 = 0,
    rsdp_address: u64 = 0,
    total_ram_bytes: u64 = 0,

    pub fn isValid(self: *const BootInfo) bool {
        return self.magic == 0x5A59474F535F554B and self.version == 1;
    }
};

pub const MemoryMapIterator = struct {
    buffer: [*]const u8,
    map_size: usize,
    desc_size: usize,
    offset: usize = 0,

    pub fn init(buffer: [*]const u8, map_size: usize, desc_size: usize) MemoryMapIterator {
        return .{
            .buffer = buffer,
            .map_size = map_size,
            .desc_size = desc_size,
        };
    }

    pub fn next(self: *MemoryMapIterator) ?*const EFI_MEMORY_DESCRIPTOR {
        if (self.desc_size < @sizeOf(EFI_MEMORY_DESCRIPTOR)) return null;
        if (self.offset > self.map_size or self.desc_size > self.map_size - self.offset) return null;
        const ptr = @as(*const EFI_MEMORY_DESCRIPTOR, @ptrCast(@alignCast(&self.buffer[self.offset])));
        self.offset += self.desc_size;
        return ptr;
    }
};

/// Scans UEFI configuration tables for ACPI 2.0 or 1.0 RSDP table base address
pub fn findAcpiRsdp(system_table: *const EFI_SYSTEM_TABLE) ?u64 {
    const entries = system_table.number_of_table_entries;
    const tables = system_table.configuration_table orelse return null;

    var acpi10_addr: ?u64 = null;

    for (0..entries) |i| {
        const table = tables[i];
        if (table.vendor_guid.equals(ACPI_20_TABLE_GUID)) {
            if (table.vendor_table) |ptr| {
                return @intFromPtr(ptr);
            }
        }
        if (table.vendor_guid.equals(ACPI_10_TABLE_GUID)) {
            if (table.vendor_table) |ptr| {
                acpi10_addr = @intFromPtr(ptr);
            }
        }
    }

    return acpi10_addr;
}

/// Discovers and initializes the Graphics Output Protocol (GOP) linear framebuffer
pub fn findGop(boot_services: *const EFI_BOOT_SERVICES) ?*const EFI_GRAPHICS_OUTPUT_PROTOCOL {
    var gop_ptr: ?*anyopaque = null;
    const status = boot_services.locate_protocol(&EFI_GRAPHICS_OUTPUT_PROTOCOL_GUID, null, &gop_ptr);
    if (status != EFI_SUCCESS or gop_ptr == null) {
        return null;
    }
    return @as(*const EFI_GRAPHICS_OUTPUT_PROTOCOL, @ptrCast(@alignCast(gop_ptr)));
}

/// Accumulates all usable physical RAM from UEFI memory map descriptors
pub fn calculateTotalUsableRam(map_buffer: [*]const u8, map_size: usize, desc_size: usize) u64 {
    var it = MemoryMapIterator.init(map_buffer, map_size, desc_size);
    var total: u64 = 0;
    while (it.next()) |desc| {
        if (desc.memory_type.isUsable()) {
            const region_bytes = std.math.mul(u64, desc.number_of_pages, 4096) catch continue;
            total = total +| region_bytes;
        }
    }
    return total;
}

/// Performs a robust ExitBootServices handoff with automatic retry on MapKey invalidation
pub fn exitBootServicesWithRetry(
    image_handle: EFI_HANDLE,
    bs: *const EFI_BOOT_SERVICES,
    map_buffer: [*]u8,
    buffer_capacity: usize,
    out_map_size: *usize,
    out_desc_size: *usize,
    out_desc_ver: *u32,
) EFI_STATUS {
    var attempts: usize = 0;
    while (attempts < 5) : (attempts += 1) {
        var map_size: usize = buffer_capacity;
        var map_key: usize = 0;
        var desc_size: usize = 0;
        var desc_version: u32 = 0;

        const get_status = bs.get_memory_map(
            &map_size,
            map_buffer,
            &map_key,
            &desc_size,
            &desc_version,
        );

        if (get_status != EFI_SUCCESS) {
            out_map_size.* = map_size;
            return get_status;
        }

        const exit_status = bs.exit_boot_services(image_handle, map_key);
        if (exit_status == EFI_SUCCESS) {
            out_map_size.* = map_size;
            out_desc_size.* = desc_size;
            out_desc_ver.* = desc_version;
            return EFI_SUCCESS;
        }

        // If ExitBootServices failed due to invalid MapKey, retry
        if (exit_status != EFI_INVALID_PARAMETER) {
            return exit_status;
        }
    }

    return EFI_DEVICE_ERROR;
}

/// Memory map buffer capacity for UEFI boot handoff (64 KB holds >1000 memory descriptors)
pub var global_memory_map_buffer: [65536]u8 align(4096) = undefined;
pub var global_boot_info: BootInfo = .{};

/// Canonical UEFI entry point for ZYGOS Bare-Metal Unikernel
pub export fn efi_main(
    image_handle: EFI_HANDLE,
    system_table: *const EFI_SYSTEM_TABLE,
) callconv(efi_cc) EFI_STATUS {
    unikernel.Serial.init();
    unikernel.Serial.writeString("\r\n[ZYGOS-UEFI] Bootloader initialized.\r\n");

    const bs = system_table.boot_services orelse return EFI_LOAD_ERROR;

    // 1. Disable watchdog timer
    _ = bs.set_watchdog_timer(0, 0, 0, null);

    // 2. Discover ACPI RSDP pointer
    const rsdp_addr = findAcpiRsdp(system_table) orelse 0;
    global_boot_info.rsdp_address = rsdp_addr;

    // 3. Locate Graphics Output Protocol (GOP)
    if (findGop(bs)) |gop| {
        if (gop.mode) |mode| {
            global_boot_info.framebuffer_base = mode.frame_buffer_base;
            global_boot_info.framebuffer_size = mode.frame_buffer_size;
            if (mode.info) |info| {
                global_boot_info.framebuffer_width = info.horizontal_resolution;
                global_boot_info.framebuffer_height = info.vertical_resolution;
                global_boot_info.framebuffer_pitch = info.pixels_per_scan_line;
                global_boot_info.pixel_format = @backingInt(info.pixel_format);
            }
        }
    }

    // 4. Pre-probe memory map size to guarantee sufficient buffer allocation before ExitBootServices
    var probe_map_size: usize = global_memory_map_buffer.len;
    var probe_map_key: usize = 0;
    var probe_desc_size: usize = 0;
    var probe_desc_ver: u32 = 0;
    const probe_res = bs.get_memory_map(&probe_map_size, &global_memory_map_buffer, &probe_map_key, &probe_desc_size, &probe_desc_ver);

    var target_map_buffer: [*]u8 = &global_memory_map_buffer;
    var target_map_capacity: usize = global_memory_map_buffer.len;
    var dyn_pool: ?*anyopaque = null;
    var exit_succeeded = false;
    errdefer if (!exit_succeeded) {
        if (dyn_pool) |ptr| _ = bs.free_pool(ptr);
    };

    if (probe_res == EFI_BUFFER_TOO_SMALL and probe_map_size > 0) {
        const needed = probe_map_size + 16384;
        if (bs.allocate_pool(.EfiLoaderData, needed, &dyn_pool) == EFI_SUCCESS) {
            if (dyn_pool) |ptr| {
                target_map_buffer = @ptrCast(ptr);
                target_map_capacity = needed;
            }
        }
    }

    var map_size: usize = 0;
    var desc_size: usize = 0;
    var desc_ver: u32 = 0;

    const exit_res = exitBootServicesWithRetry(
        image_handle,
        bs,
        target_map_buffer,
        target_map_capacity,
        &map_size,
        &desc_size,
        &desc_ver,
    );

    if (exit_res != EFI_SUCCESS) {
        if (dyn_pool) |ptr| _ = bs.free_pool(ptr);
        unikernel.Serial.writeString("[ZYGOS-UEFI] ExitBootServices failed with code: ");
        unikernel.Serial.writeHex(exit_res);
        unikernel.Serial.writeString("\r\n");
        return exit_res;
    }
    exit_succeeded = true;

    unikernel.Serial.writeString("[ZYGOS-UEFI] ExitBootServices succeeded. Finalizing BootInfo...\r\n");

    // 5. Finalize BootInfo in Ring 0 Long Mode memory
    global_boot_info.memory_map_addr = @intFromPtr(target_map_buffer);
    global_boot_info.memory_map_size = map_size;
    global_boot_info.memory_descriptor_size = desc_size;
    global_boot_info.memory_descriptor_version = desc_ver;
    if (desc_size > 0) {
        global_boot_info.total_ram_bytes = calculateTotalUsableRam(target_map_buffer, map_size, desc_size);
    }

    unikernel.Serial.writeString("[ZYGOS-UEFI] Jumping to Ring 0 Kernel Entry...\r\n");

    // 6. Direct handoff to Ring 0 Kernel Entry (ExitBootServices terminated firmware execution)
    unikernel.kernel_entry(&global_boot_info);
}

pub fn main() void {
    if (comptime @hasDecl(std.os, "uefi")) {
        const u = std.os.uefi;
        _ = efi_main(u.handle, @ptrCast(u.system_table));
    }
}
