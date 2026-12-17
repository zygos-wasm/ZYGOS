//! tests/unikernel_test.zig
//!
//! Unit and Integration Test Suite for ZYGOS Bare-Metal Unikernel Ring 0
//! Validates UEFI 2.10 bootloader handoff, 4-level PML4/PDPT/PD paging,
//! identity mapping of 4GB physical RAM, No-Execute protection, and VirtIO-Net descriptor rings.

const std = @import("std");
const zygos = @import("zygos");

const uefi = zygos.uefi_bootloader;
const unikernel = zygos.unikernel;
const virtio_net = zygos.virtio_net;

test "UEFI: GUID matching and ACPI RSDP discovery" {
    const guid1 = uefi.ACPI_20_TABLE_GUID;
    const guid2 = uefi.EFI_GUID{
        .data1 = 0x8868e871,
        .data2 = 0xe4f1,
        .data3 = 0x11d3,
        .data4 = [_]u8{ 0xbc, 0x22, 0x00, 0x80, 0xc7, 0x3c, 0x88, 0x81 },
    };
    try std.testing.expect(guid1.equals(guid2));

    const mismatch_guid = uefi.ACPI_10_TABLE_GUID;
    try std.testing.expect(!guid1.equals(mismatch_guid));

    // Construct mock EFI System Table with ACPI 2.0 configuration table
    var mock_rsdp: u64 = 0x000F_0000;
    const config_tables = [_]uefi.EFI_CONFIGURATION_TABLE{
        .{
            .vendor_guid = mismatch_guid,
            .vendor_table = null,
        },
        .{
            .vendor_guid = uefi.ACPI_20_TABLE_GUID,
            .vendor_table = @ptrCast(&mock_rsdp),
        },
    };

    const sys_table = uefi.EFI_SYSTEM_TABLE{
        .hdr = .{ .signature = 0, .revision = 0, .header_size = 0, .crc32 = 0, .reserved = 0 },
        .firmware_vendor = null,
        .firmware_revision = 0,
        .console_in_handle = null,
        .con_in = null,
        .console_out_handle = null,
        .con_out = null,
        .standard_error_handle = null,
        .std_err = null,
        .runtime_services = null,
        .boot_services = null,
        .number_of_table_entries = config_tables.len,
        .configuration_table = &config_tables,
    };

    const found_rsdp = uefi.findAcpiRsdp(&sys_table);
    try std.testing.expect(found_rsdp != null);
    try std.testing.expectEqual(@intFromPtr(&mock_rsdp), found_rsdp.?);
}

test "UEFI: Memory Map Iterator and Usable RAM calculation" {
    const desc_size = @sizeOf(uefi.EFI_MEMORY_DESCRIPTOR);
    var descriptors = [_]uefi.EFI_MEMORY_DESCRIPTOR{
        .{
            .memory_type = .EfiConventionalMemory,
            .physical_start = 0x100000,
            .virtual_start = 0,
            .number_of_pages = 256, // 1 MB
            .attribute = 0,
        },
        .{
            .memory_type = .EfiReservedMemoryType,
            .physical_start = 0x200000,
            .virtual_start = 0,
            .number_of_pages = 512, // 2 MB ignored
            .attribute = 0,
        },
        .{
            .memory_type = .EfiLoaderCode,
            .physical_start = 0x400000,
            .virtual_start = 0,
            .number_of_pages = 1024, // 4 MB usable
            .attribute = 0,
        },
        .{
            .memory_type = .EfiMemoryMappedIO,
            .physical_start = 0xF0000000,
            .virtual_start = 0,
            .number_of_pages = 4096, // 16 MB ignored
            .attribute = 0,
        },
    };

    const raw_bytes = std.mem.sliceAsBytes(&descriptors);
    var it = uefi.MemoryMapIterator.init(raw_bytes.ptr, raw_bytes.len, desc_size);

    var count: usize = 0;
    while (it.next()) |desc| {
        count += 1;
        if (count == 1) {
            try std.testing.expectEqual(uefi.EFI_MEMORY_TYPE.EfiConventionalMemory, desc.memory_type);
        }
    }
    try std.testing.expectEqual(@as(usize, 4), count);

    // Total usable: 256 pages (1MB) + 1024 pages (4MB) = 5 MB = 5242880 bytes
    const total_usable = uefi.calculateTotalUsableRam(raw_bytes.ptr, raw_bytes.len, desc_size);
    try std.testing.expectEqual(@as(u64, 5 * 1024 * 1024), total_usable);
}

test "UEFI: Defensive ExitBootServices retry loop on MapKey invalidation" {
    const MockState = struct {
        get_calls: usize = 0,
        exit_calls: usize = 0,
        current_map_key: usize = 100,

        fn mockGetMemoryMap(
            map_size: *usize,
            map_buffer: [*]u8,
            map_key: *usize,
            desc_size: *usize,
            desc_ver: *u32,
        ) callconv(uefi.efi_cc) uefi.EFI_STATUS {
            _ = map_buffer;
            map_size.* = 128;
            map_key.* = 101; // First pass produces 101
            desc_size.* = 32;
            desc_ver.* = 1;
            return uefi.EFI_SUCCESS;
        }

        fn mockExitBootServices(
            handle: uefi.EFI_HANDLE,
            map_key: usize,
        ) callconv(uefi.efi_cc) uefi.EFI_STATUS {
            _ = handle;
            // Simulate MapKey race on first attempt
            if (map_key == 101) {
                return uefi.EFI_INVALID_PARAMETER; // Firmware modified map between calls
            }
            return uefi.EFI_SUCCESS;
        }
    };

    _ = MockState;

    var map_buf: [1024]u8 align(16) = undefined;
    var out_map_size: usize = 0;
    var out_desc_size: usize = 0;
    var out_desc_ver: u32 = 0;

    // Test with mock Boot Services table
    const mock_bs = uefi.EFI_BOOT_SERVICES{
        .hdr = .{ .signature = 0, .revision = 0, .header_size = 0, .crc32 = 0, .reserved = 0 },
        .raise_tpl = null,
        .restore_tpl = null,
        .allocate_pages = undefined,
        .free_pages = undefined,
        .get_memory_map = struct {
            var counter: usize = 0;
            fn f(map_size: *usize, buf: [*]u8, key: *usize, desc_sz: *usize, ver: *u32) callconv(uefi.efi_cc) uefi.EFI_STATUS {
                _ = buf;
                counter += 1;
                map_size.* = 64;
                key.* = 200 + counter;
                desc_sz.* = 32;
                ver.* = 1;
                return uefi.EFI_SUCCESS;
            }
        }.f,
        .allocate_pool = undefined,
        .free_pool = undefined,
        .create_event = null,
        .set_timer = null,
        .wait_for_event = null,
        .signal_event = null,
        .close_event = null,
        .check_event = null,
        .install_protocol_interface = null,
        .reinstall_protocol_interface = null,
        .uninstall_protocol_interface = null,
        .handle_protocol = undefined,
        .reserved = null,
        .register_protocol_notify = null,
        .locate_handle = null,
        .locate_device_path = null,
        .install_configuration_table = null,
        .load_image = null,
        .start_image = null,
        .exit = null,
        .unload_image = null,
        .exit_boot_services = struct {
            var call_count: usize = 0;
            fn f(handle: uefi.EFI_HANDLE, key: usize) callconv(uefi.efi_cc) uefi.EFI_STATUS {
                _ = handle;
                call_count += 1;
                if (call_count == 1) {
                    return uefi.EFI_INVALID_PARAMETER; // Force retry
                }
                _ = key;
                return uefi.EFI_SUCCESS;
            }
        }.f,
        .get_next_monotonic_count = null,
        .stall = undefined,
        .set_watchdog_timer = undefined,
        .connect_controller = null,
        .disconnect_controller = null,
        .open_protocol = null,
        .close_protocol = null,
        .open_protocol_information = null,
        .protocols_per_handle = null,
        .locate_handle_buffer = undefined,
        .locate_protocol = undefined,
    };

    const status = uefi.exitBootServicesWithRetry(
        null,
        &mock_bs,
        &map_buf,
        map_buf.len,
        &out_map_size,
        &out_desc_size,
        &out_desc_ver,
    );

    try std.testing.expectEqual(uefi.EFI_SUCCESS, status);
    try std.testing.expectEqual(@as(usize, 64), out_map_size);
    try std.testing.expectEqual(@as(usize, 32), out_desc_size);
}

test "Paging: Virtual Address index decoding" {
    // Canonical test address: 0x0000_7F80_1234_5678
    const addr = unikernel.VirtualAddress.init(0x0000_7F80_1234_5678);

    // bits 47..39: (0x7F80_1234_5678 >> 39) & 0x1FF = 0x0FE = 254
    try std.testing.expectEqual(@as(usize, 255), addr.pml4Index());

    // offset: bits 11..0 = 0x678
    try std.testing.expectEqual(@as(usize, 0x678), addr.pageOffset());
}

test "Paging: 4-Level Identity Paging for 4GB RAM with 2MB Huge Pages" {
    var paging = unikernel.IdentityPagingContext{};
    paging.initIdentityMap4GB();

    // 1. PML4 index 0 must be present and point to PDPT
    try std.testing.expect(paging.pml4.isPresent(0));
    try std.testing.expectEqual(@intFromPtr(&paging.pdpt), paging.pml4.getPhysicalAddress(0));

    // 2. PDPT entries 0..3 must each cover 1 GB with present flags
    for (0..4) |i| {
        try std.testing.expect(paging.pdpt.isPresent(i));
        try std.testing.expectEqual(@intFromPtr(&paging.pds[i]), paging.pdpt.getPhysicalAddress(i));
    }

    // 3. Inspect Page Directory 0 (First 1 GB)
    // Entry 0: 0MB..2MB
    try std.testing.expect(paging.pds[0].isPresent(0));
    try std.testing.expect(paging.pds[0].isHuge(0));
    try std.testing.expectEqual(@as(u64, 0), paging.pds[0].getPhysicalAddress(0));

    // Entry 1: 2MB..4MB
    try std.testing.expect(paging.pds[0].isPresent(1));
    try std.testing.expect(paging.pds[0].isHuge(1));
    try std.testing.expectEqual(@as(u64, 2 * 1024 * 1024), paging.pds[0].getPhysicalAddress(1));

    // Inspect Page Directory 3 (Last GB, e.g. entry 511 -> ~4GB - 2MB)
    const expected_last_addr: u64 = (3 * 512 + 511) * unikernel.PAGE_SIZE_2MB;
    try std.testing.expectEqual(expected_last_addr, paging.pds[3].getPhysicalAddress(511));

    // 4. Test No-Execute protection application
    const framebuffer_addr: u64 = 0xE000_0000; // 3.5 GB (covered by PD 3)
    paging.markNoExecute(framebuffer_addr, 16 * 1024 * 1024); // 16 MB

    const v = unikernel.VirtualAddress.init(framebuffer_addr);
    const pd_idx = v.pdIndex();
    const entry_raw = paging.pds[3].entries[pd_idx];
    try std.testing.expect((entry_raw & unikernel.PageTableFlags.NO_EXECUTE) != 0);
}

test "Paging: Long Mode GDT and IDT Descriptors" {
    // x86_64 Long Mode LGDT/LIDT requires an exact 10-byte memory descriptor
    try std.testing.expectEqual(@as(usize, 10), @sizeOf(unikernel.GdtDescriptor));

    var gdt = unikernel.LongModeGDT{};
    const gdt_desc = gdt.getDescriptor();
    try std.testing.expect(gdt_desc.limit > 0);
    try std.testing.expectEqual(@intFromPtr(&gdt), gdt_desc.getBase());

    var idt = unikernel.LongModeIDT{};
    idt.setHandler(14, 0x0000_0000_0040_1000); // Vector 14: #PF Page Fault Handler
    try std.testing.expectEqual(@as(u16, 0x1000), idt.entries[14].offset_low);
    try std.testing.expectEqual(@as(u16, 0x0040), idt.entries[14].offset_mid);
    try std.testing.expectEqual(@as(u32, 0), idt.entries[14].offset_high);
    try std.testing.expectEqual(@as(u8, 0x8E), idt.entries[14].type_attributes);

    const idt_desc = idt.getDescriptor();
    try std.testing.expectEqual(@intFromPtr(&idt), idt_desc.getBase());
}

test "Unikernel: TSS descriptor configuration and IST1 assignment" {
    try std.testing.expectEqual(@as(usize, 104), @sizeOf(unikernel.TaskStateSegment));
    try std.testing.expectEqual(@as(usize, 36), @offsetOf(unikernel.TaskStateSegment, "ist1"));
    try std.testing.expectEqual(@as(usize, 102), @offsetOf(unikernel.TaskStateSegment, "iomap_base"));

    var tss = unikernel.TaskStateSegment{};
    var test_stack: [4096]u8 align(16) = undefined;
    tss.ist1 = @intFromPtr(&test_stack) + test_stack.len;

    var gdt = unikernel.LongModeGDT{};
    gdt.setTss(&tss);

    // Selector 0x18 low 64 bits must encode available 64-bit TSS (Type 0x9, Present=1)
    const type_attr = (gdt.tss_low >> 40) & 0xFF;
    try std.testing.expectEqual(@as(u64, 0x89), type_attr);

    // Limit check
    const limit = (gdt.tss_low & 0xFFFF) | (((gdt.tss_low >> 48) & 0x0F) << 16);
    try std.testing.expectEqual(@as(u64, @sizeOf(unikernel.TaskStateSegment) - 1), limit);

    // High 64 bits must contain base upper 32 bits
    const base = (gdt.tss_low >> 16 & 0xFFFF) |
        ((gdt.tss_low >> 32 & 0xFF) << 16) |
        ((gdt.tss_low >> 56 & 0xFF) << 24) |
        (gdt.tss_high << 32);
    try std.testing.expectEqual(@intFromPtr(&tss), base);
}

test "Paging: 16 GB identity mapping with 2MB huge pages" {
    var paging = unikernel.IdentityPagingContext{};
    paging.initIdentityMap16GB();

    // Check all 16 PDPT entries are populated and point to the 16 page directories
    for (0..16) |i| {
        try std.testing.expect(paging.pdpt.isPresent(i));
        try std.testing.expectEqual(@intFromPtr(&paging.pds[i]), paging.pdpt.getPhysicalAddress(i));
        if (i == 15) {
            const last_phys = (15 * 512 + 511) * unikernel.PAGE_SIZE_2MB;
            try std.testing.expectEqual(last_phys, paging.pds[15].getPhysicalAddress(511));
        }
    }
}

test "VirtIO-Net: Virtqueue ring allocation, saturing wrap and release" {
    var vq = virtio_net.Virtqueue{};
    vq.init();

    try std.testing.expectEqual(@as(u16, virtio_net.QUEUE_SIZE), vq.num_free);

    // Allocate all 128 descriptors
    var allocated: [virtio_net.QUEUE_SIZE]u16 = undefined;
    for (0..virtio_net.QUEUE_SIZE) |i| {
        const desc = vq.allocateDescriptor();
        try std.testing.expect(desc != null);
        allocated[i] = desc.?;
    }

    try std.testing.expectEqual(@as(u16, 0), vq.num_free);
    try std.testing.expect(vq.allocateDescriptor() == null);

    // Release all descriptors back to pool
    for (allocated) |id| {
        vq.freeDescriptor(id);
    }
    try std.testing.expectEqual(@as(u16, virtio_net.QUEUE_SIZE), vq.num_free);

    // Re-allocation succeeds
    const desc_again = vq.allocateDescriptor();
    try std.testing.expect(desc_again != null);
}

test "VirtIO-Net: Packet transmission and reception framing" {
    var net = virtio_net.VirtioNet.init();

    // Verify header struct strictly conforms to VirtIO 1.2 modern standard (12 bytes)
    // while fallback header size dynamically returns 10 bytes for legacy mode
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(virtio_net.VirtioNetHeader));
    try std.testing.expectEqual(@as(usize, 10), net.getHeaderSize());

    // Test send packet with chained VirtIO header and payload descriptors
    const small_payload = [_]u8{ 0xAA, 0xBB, 0xCC, 0xDD };
    try net.sendPacket(&small_payload);

    // 2 descriptors must have been consumed: descriptor 0 (header) and descriptor 1 (data)
    try std.testing.expectEqual(@as(u16, virtio_net.QUEUE_SIZE - 2), net.tx_queue.num_free);
    const hdr_desc = net.tx_queue.descriptors[0];
    try std.testing.expectEqual(@as(u32, 10), hdr_desc.len);
    try std.testing.expect((hdr_desc.flags & virtio_net.VRING_DESC_F_NEXT) != 0);
    try std.testing.expectEqual(@as(u16, 1), hdr_desc.next);

    const data_desc = net.tx_queue.descriptors[1];
    try std.testing.expectEqual(@as(u32, 4), data_desc.len);
    try std.testing.expectEqual(@as(u16, 0), data_desc.flags);

    // Sending oversized packet (>1514 MTU) must be rejected
    var oversized: [2000]u8 = undefined;
    const send_err = net.sendPacket(&oversized);
    try std.testing.expectError(error.PacketTooLarge, send_err);

    // Verify polling returns null when used ring is empty
    var rx_buf: [1514]u8 = undefined;
    try std.testing.expect(net.pollPacket(&rx_buf) == null);

    // Simulate incoming packet delivered by hypervisor: 10 bytes VirtIO header + 4 bytes Ethernet frame
    const test_rx_desc: u16 = 5;
    @memset(net.rx_packet_buffers[test_rx_desc][0..10], 0); // 10-byte header
    net.rx_packet_buffers[test_rx_desc][10] = 0xDE;
    net.rx_packet_buffers[test_rx_desc][11] = 0xAD;
    net.rx_packet_buffers[test_rx_desc][12] = 0xBE;
    net.rx_packet_buffers[test_rx_desc][13] = 0xEF;

    // Hypervisor commits used ring element
    net.rx_queue.used.ring[0] = .{ .id = test_rx_desc, .len = 14 };
    net.rx_queue.used.idx = 1;

    const received_len = net.pollPacket(&rx_buf);
    try std.testing.expect(received_len != null);
    try std.testing.expectEqual(@as(usize, 4), received_len.?);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xDE, 0xAD, 0xBE, 0xEF }, rx_buf[0..4]);
}

test "PIT: Timer calibration and nanosecond conversions" {
    const pit_mod = zygos.pit;
    const freq = pit_mod.calibrateTsc();
    try std.testing.expect(freq >= 100_000_000);

    // Convert 2_000_000 cycles at 2 GHz (should be exactly 1_000_000 ns = 1 ms)
    const ns = pit_mod.cyclesToNs(2_000_000, 2_000_000_000);
    try std.testing.expectEqual(@as(i128, 1_000_000), ns);

    // Dynamic timestamp check
    const uptime = pit_mod.getTimestampNs();
    try std.testing.expect(uptime >= 0);
}

test "Net: ARP Request and Reply generation" {
    const net_mod = zygos.net;
    var stack = net_mod.TcpIpStack.init(
        [_]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 },
        [_]u8{ 10, 0, 2, 15 },
        [_]u8{ 10, 0, 2, 2 },
        80,
    );

    // Construct ARP Request frame for 10.0.2.15 from 10.0.2.2 (Gateway MAC AA:BB:CC:DD:EE:FF)
    var req_frame: [42]u8 = undefined;
    @memset(req_frame[0..6], 0xFF); // Broadcast
    @memcpy(req_frame[6..12], &[_]u8{ 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF });
    req_frame[12] = 0x08;
    req_frame[13] = 0x06;

    const arp_req: *net_mod.wire.ArpHeader = @ptrCast(@alignCast(req_frame[14..42].ptr));
    arp_req.hw_type = [_]u8{ 0, 1 };
    arp_req.proto_type = [_]u8{ 0x08, 0x00 };
    arp_req.hw_len = 6;
    arp_req.proto_len = 4;
    arp_req.setOpcode(net_mod.wire.ARP_OP_REQUEST);
    arp_req.sender_mac = [_]u8{ 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF };
    arp_req.sender_ip = [_]u8{ 10, 0, 2, 2 };
    arp_req.target_mac = [_]u8{ 0, 0, 0, 0, 0, 0 };
    arp_req.target_ip = [_]u8{ 10, 0, 2, 15 };

    var out_buf: [1514]u8 = undefined;
    const resp_len = stack.processPacket(&req_frame, &out_buf);
    try std.testing.expect(resp_len != null);
    try std.testing.expectEqual(@as(usize, 42), resp_len.?);

    const eth_resp: *const net_mod.wire.EthernetHeader = @ptrCast(@alignCast(out_buf[0..14].ptr));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF }, &eth_resp.dst_mac);
    try std.testing.expectEqualSlices(u8, &stack.mac_address, &eth_resp.src_mac);

    const arp_resp: *const net_mod.wire.ArpHeader = @ptrCast(@alignCast(out_buf[14..42].ptr));
    try std.testing.expectEqual(net_mod.wire.ARP_OP_REPLY, arp_resp.getOpcode());
    try std.testing.expectEqualSlices(u8, &stack.mac_address, &arp_resp.sender_mac);
    try std.testing.expectEqualSlices(u8, &stack.ip_address, &arp_resp.sender_ip);
}

test "Net: ICMP Ping Echo Request and Reply" {
    const net_mod = zygos.net;
    var stack = net_mod.TcpIpStack.init(
        [_]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 },
        [_]u8{ 10, 0, 2, 15 },
        [_]u8{ 10, 0, 2, 2 },
        80,
    );

    // Build Ping Echo Request (14 eth + 20 ip + 8 icmp = 42 bytes)
    var ping_frame: [42]u8 = undefined;
    @memcpy(ping_frame[0..6], &stack.mac_address);
    @memcpy(ping_frame[6..12], &[_]u8{ 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF });
    ping_frame[12] = 0x08;
    ping_frame[13] = 0x00; // IPv4

    const ip_hdr: *net_mod.wire.Ipv4Header = @ptrCast(@alignCast(ping_frame[14..34].ptr));
    ip_hdr.* = .{
        .ver_ihl = 0x45,
        .tos = 0,
        .total_len = [_]u8{ 0, 28 }, // 20 IP + 8 ICMP
        .id = [_]u8{ 0, 1 },
        .flags_frag = [_]u8{ 0, 0 },
        .ttl = 64,
        .protocol = net_mod.wire.IP_PROTO_ICMP,
        .checksum = [_]u8{ 0, 0 },
        .src_ip = [_]u8{ 10, 0, 2, 2 },
        .dst_ip = [_]u8{ 10, 0, 2, 15 },
    };
    ip_hdr.calculateAndSetChecksum();

    const icmp_hdr: *net_mod.wire.IcmpHeader = @ptrCast(@alignCast(ping_frame[34..42].ptr));
    icmp_hdr.type = 8; // Echo Request
    icmp_hdr.code = 0;
    icmp_hdr.checksum = [_]u8{ 0, 0 };
    icmp_hdr.identifier = [_]u8{ 0x12, 0x34 };
    icmp_hdr.sequence = [_]u8{ 0x00, 0x01 };
    const csum = net_mod.wire.computeInternetChecksum(ping_frame[34..42]);
    net_mod.wire.writeBe16(&icmp_hdr.checksum, csum);

    var out_buf: [1514]u8 = undefined;
    const resp_len = stack.processPacket(&ping_frame, &out_buf);
    try std.testing.expect(resp_len != null);
    try std.testing.expectEqual(@as(usize, 42), resp_len.?);

    const out_icmp: *const net_mod.wire.IcmpHeader = @ptrCast(@alignCast(out_buf[34..42].ptr));
    try std.testing.expectEqual(@as(u8, 0), out_icmp.type); // Echo Reply
    try std.testing.expectEqual(@as(u8, 0), out_icmp.code);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x12, 0x34 }, &out_icmp.identifier);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0x01 }, &out_icmp.sequence);
}

test "Net: TCP 3-Way Handshake and HTTP/1.1 200 OK delivery" {
    const net_mod = zygos.net;
    var stack = net_mod.TcpIpStack.init(
        [_]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 },
        [_]u8{ 10, 0, 2, 15 },
        [_]u8{ 10, 0, 2, 2 },
        80,
    );

    // 1. Send TCP SYN to port 80
    var syn_frame: [54]u8 = undefined; // 14 eth + 20 ip + 20 tcp
    @memcpy(syn_frame[0..6], &stack.mac_address);
    @memcpy(syn_frame[6..12], &[_]u8{ 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF });
    syn_frame[12] = 0x08;
    syn_frame[13] = 0x00;

    const syn_ip: *net_mod.wire.Ipv4Header = @ptrCast(@alignCast(syn_frame[14..34].ptr));
    syn_ip.* = .{
        .ver_ihl = 0x45,
        .tos = 0,
        .total_len = [_]u8{ 0, 40 },
        .id = [_]u8{ 0, 1 },
        .flags_frag = [_]u8{ 0, 0 },
        .ttl = 64,
        .protocol = net_mod.wire.IP_PROTO_TCP,
        .checksum = [_]u8{ 0, 0 },
        .src_ip = [_]u8{ 10, 0, 2, 2 },
        .dst_ip = [_]u8{ 10, 0, 2, 15 },
    };
    syn_ip.calculateAndSetChecksum();

    const syn_tcp: *net_mod.wire.TcpHeader = @ptrCast(@alignCast(syn_frame[34..54].ptr));
    syn_tcp.* = .{
        .src_port = [_]u8{ 0xC0, 0x01 }, // Port 49153
        .dst_port = [_]u8{ 0x00, 0x50 }, // Port 80
        .seq_num = [_]u8{ 0x00, 0x00, 0x10, 0x00 },
        .ack_num = [_]u8{ 0, 0, 0, 0 },
        .offset_flags = [_]u8{ 0x50, 0x02 }, // SYN flag
        .window_size = [_]u8{ 0xFF, 0xFF },
        .checksum = [_]u8{ 0, 0 },
        .urgent_ptr = [_]u8{ 0, 0 },
    };
    const syn_csum = net_mod.wire.computeTcpChecksum(syn_ip.src_ip, syn_ip.dst_ip, syn_frame[34..54]);
    net_mod.wire.writeBe16(&syn_tcp.checksum, syn_csum);

    var out_buf: [1514]u8 = undefined;
    const syn_ack_len = stack.processPacket(&syn_frame, &out_buf);
    try std.testing.expect(syn_ack_len != null);
    try std.testing.expectEqual(@as(usize, 54), syn_ack_len.?);

    const syn_ack_tcp: *const net_mod.wire.TcpHeader = @ptrCast(@alignCast(out_buf[34..54].ptr));
    try std.testing.expectEqual(@as(u16, net_mod.wire.TCP_FLAG_SYN | net_mod.wire.TCP_FLAG_ACK), syn_ack_tcp.getFlags());
    try std.testing.expectEqual(@as(u32, 0x1001), syn_ack_tcp.getAckNum());

    // 2. Send TCP ACK completing 3-way handshake
    var ack_frame: [54]u8 = undefined;
    @memcpy(&ack_frame, &syn_frame);
    const ack_tcp: *net_mod.wire.TcpHeader = @ptrCast(@alignCast(ack_frame[34..54].ptr));
    ack_tcp.setSeqNum(0x1001);
    ack_tcp.setAckNum(syn_ack_tcp.getSeqNum() + 1);
    ack_tcp.setHeaderLengthAndFlags(20, net_mod.wire.TCP_FLAG_ACK);
    ack_tcp.checksum = [_]u8{ 0, 0 };
    net_mod.wire.writeBe16(&ack_tcp.checksum, net_mod.wire.computeTcpChecksum(syn_ip.src_ip, syn_ip.dst_ip, ack_frame[34..54]));

    const ack_res = stack.processPacket(&ack_frame, &out_buf);
    try std.testing.expect(ack_res == null); // Pure ACK receives no reply segment

    // 3. Send HTTP Request: GET / HTTP/1.1
    const http_req_payload = "GET / HTTP/1.1\r\nHost: 10.0.2.15\r\n\r\n";
    var http_frame: [54 + http_req_payload.len]u8 = undefined;
    @memcpy(http_frame[0..54], &ack_frame);
    @memcpy(http_frame[54..], http_req_payload);

    const http_ip: *net_mod.wire.Ipv4Header = @ptrCast(@alignCast(http_frame[14..34].ptr));
    http_ip.setTotalLength(@intCast(40 + http_req_payload.len));
    http_ip.calculateAndSetChecksum();

    const http_tcp: *net_mod.wire.TcpHeader = @ptrCast(@alignCast(http_frame[34..54].ptr));
    http_tcp.setHeaderLengthAndFlags(20, net_mod.wire.TCP_FLAG_PSH | net_mod.wire.TCP_FLAG_ACK);
    http_tcp.checksum = [_]u8{ 0, 0 };
    net_mod.wire.writeBe16(&http_tcp.checksum, net_mod.wire.computeTcpChecksum(http_ip.src_ip, http_ip.dst_ip, http_frame[34..]));

    const http_resp_len = stack.processPacket(&http_frame, &out_buf);
    try std.testing.expect(http_resp_len != null);
    try std.testing.expect(http_resp_len.? > 54);

    const resp_data = out_buf[54..http_resp_len.?];
    try std.testing.expect(std.mem.indexOf(u8, resp_data, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp_data, "Hello from ZYGOS Bare-Metal Unikernel!") != null);
}

test "AArch64 Unikernel: MMU page tables, MAIR attributes, and PL011 UART framing" {
    const aarch64 = zygos.aarch64_unikernel;

    // Verify system register values conform to ARMv8-A specifications
    try std.testing.expectEqual(@as(u64, 0x000000000000FF04), aarch64.MAIR_EL1_VAL);
    try std.testing.expect((aarch64.TCR_EL1_VAL & 0x3F) == 25); // 39-bit VA (64 - 25)

    // Identity mapping context
    var paging = aarch64.AArch64PagingContext{};
    paging.initIdentityMap();

    // Level 1 entries point to 4 Level 2 tables (covering 4 GB)
    for (0..4) |i| {
        const pte = paging.level1.entries[i];
        try std.testing.expect((pte & aarch64.PTE_VALID) != 0);
        try std.testing.expect((pte & aarch64.PTE_TABLE) != 0);
    }

    // First entry in Level 2 table 0 (0..2MB) must be Device MMIO (MAIR idx 0, non-executable)
    const mmio_pte = paging.level2[0].entries[0];
    try std.testing.expect((mmio_pte & aarch64.PTE_VALID) != 0);
    try std.testing.expect((mmio_pte & (aarch64.PTE_PXN | aarch64.PTE_UXN)) != 0); // Non-exec

    // Entry for UART 0x0900_0000 (table 0, entry 72 = 144MB / 2MB) must also be Device MMIO
    const uart_pte = paging.level2[0].entries[72];
    try std.testing.expect((uart_pte & aarch64.PTE_VALID) != 0);
    try std.testing.expectEqual(@as(u64, 0), uart_pte & (7 << 2)); // MAIR idx 0 (Device)
    try std.testing.expect((uart_pte & (aarch64.PTE_PXN | aarch64.PTE_UXN)) != 0); // Non-exec

    // RAM entry (e.g. 1GB boundary, table 1 entry 0) must be Normal memory (MAIR idx 1, executable)
    const ram_pte = paging.level2[1].entries[0];
    try std.testing.expect((ram_pte & aarch64.PTE_VALID) != 0);
    try std.testing.expectEqual(@as(u64, 1 << 2), ram_pte & (7 << 2)); // MAIR idx 1
    try std.testing.expect((ram_pte & aarch64.PTE_PXN) == 0); // Executable

    // PL011 UART default base address
    const uart = aarch64.Pl011Uart{};
    try std.testing.expectEqual(@as(u64, 0x0900_0000), uart.base_addr);
}

test "VirtIO-Net: Modern MMIO PCI capability decoding and dual-dispatch readiness" {
    const vnet = zygos.virtio_net;

    // Verify OASIS VirtIO 1.2 Common Config struct size (60 bytes with two-part 32-bit registers)
    try std.testing.expectEqual(@as(usize, 60), @sizeOf(vnet.VirtioPciCommonCfg));

    // 1. Legacy only readiness
    var dev_legacy = vnet.VirtioNet{
        .io_base = 0xC000,
        .initialized = true,
    };
    try std.testing.expect(dev_legacy.isReady());

    // 2. Modern MMIO only readiness (without legacy I/O port)
    var dev_modern = vnet.VirtioNet{
        .io_base = 0,
        .initialized = true,
        .pci_loc = .{
            .bus = 0,
            .slot = 3,
            .func = 0,
            .io_base = 0,
            .is_modern = true,
            .common_cfg_mmio = 0xFEB0_0000,
            .notify_cfg_mmio = 0xFEB0_3000,
        },
    };
    try std.testing.expect(dev_modern.isReady());

    // 3. Uninitialized device (even with io_base set) must not be ready
    const dev_uninit = vnet.VirtioNet{ .io_base = 0xC000 };
    try std.testing.expect(!dev_uninit.isReady());
    const dev_empty = vnet.VirtioNet{};
    try std.testing.expect(!dev_empty.isReady());
}

test "TcpIpStack: Corrupted IPv4 and TCP checksum rejection" {
    const net_mod = zygos.net;
    var stack = net_mod.TcpIpStack.init(
        [_]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 },
        [_]u8{ 10, 0, 2, 15 },
        [_]u8{ 10, 0, 2, 2 },
        80,
    );

    var frame: [54]u8 align(16) = undefined;
    const eth: *net_mod.wire.EthernetHeader = @ptrCast(@alignCast(frame[0..14].ptr));
    eth.dst_mac = stack.mac_address;
    eth.src_mac = [_]u8{ 0x02, 0x00, 0x00, 0x00, 0x00, 0x01 };
    eth.setEtherType(net_mod.wire.ETHERTYPE_IPV4);

    const ip: *net_mod.wire.Ipv4Header = @ptrCast(@alignCast(frame[14..34].ptr));
    ip.* = .{
        .ver_ihl = 0x45,
        .tos = 0,
        .total_len = [_]u8{ 0, 0 },
        .id = [_]u8{ 0, 1 },
        .flags_frag = [_]u8{ 0x40, 0 },
        .ttl = 64,
        .protocol = net_mod.wire.IP_PROTO_TCP,
        .checksum = [_]u8{ 0, 0 },
        .src_ip = [_]u8{ 10, 0, 2, 2 },
        .dst_ip = stack.ip_address,
    };
    ip.setTotalLength(40);
    ip.calculateAndSetChecksum();

    const tcp_hdr: *net_mod.wire.TcpHeader = @ptrCast(@alignCast(frame[34..54].ptr));
    tcp_hdr.* = .{
        .src_port = [_]u8{ 0xC0, 0x01 }, // 49153
        .dst_port = [_]u8{ 0x00, 0x50 }, // 80
        .seq_num = [_]u8{ 0, 0, 0, 1 },
        .ack_num = [_]u8{ 0, 0, 0, 0 },
        .offset_flags = [_]u8{ 0x50, 0x02 }, // SYN
        .window_size = [_]u8{ 0x10, 0x00 },
        .checksum = [_]u8{ 0, 0 },
        .urgent_ptr = [_]u8{ 0, 0 },
    };
    const valid_tcp_csum = net_mod.wire.computeTcpChecksum(ip.src_ip, ip.dst_ip, frame[34..54]);
    net_mod.wire.writeBe16(&tcp_hdr.checksum, valid_tcp_csum);

    var out_buf: [1514]u8 = undefined;

    // 1. Corrupted IPv4 Checksum must be rejected
    ip.checksum[0] ^= 0xFF;
    try std.testing.expect(stack.processPacket(&frame, &out_buf) == null);
    ip.calculateAndSetChecksum(); // restore

    // 2. Corrupted TCP Checksum must be rejected
    tcp_hdr.checksum[0] ^= 0xFF;
    try std.testing.expect(stack.processPacket(&frame, &out_buf) == null);
    net_mod.wire.writeBe16(&tcp_hdr.checksum, valid_tcp_csum); // restore

    // 3. Valid SYN packet must succeed and generate SYN-ACK
    const resp_len = stack.processPacket(&frame, &out_buf);
    try std.testing.expect(resp_len != null);
    try std.testing.expect(resp_len.? >= 54);
}
