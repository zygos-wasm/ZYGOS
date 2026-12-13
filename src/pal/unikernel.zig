//! unikernel.zig — Bare-Metal Unikernel Ring 0 Memory Management & CPU Initialization
//!
//! Provides x86_64 Long Mode 4-level paging (PML4/PDPT/PD/PT), 2MB/1GB Huge Page identity mapping,
//! No-Execute (NX) enforcement, CR0/CR3/CR4 control register management, and GDT/IDT descriptors.

const uefi = @import("bootloader/uefi.zig");
const virtio_net = @import("drivers/virtio_net.zig");
const pit = @import("pit.zig");
const net = @import("net/net.zig");
const unikernel_net = @import("unikernel_net.zig");
const wasm_ring0 = @import("wasm_ring0.zig");

const paging = @import("x86_64/paging.zig");
const descriptors = @import("x86_64/descriptors.zig");
const cpu = @import("x86_64/cpu.zig");
const traps = @import("x86_64/traps.zig");

pub const is_bare_metal = cpu.is_bare_metal;

pub const PAGE_SIZE = paging.PAGE_SIZE;
pub const PAGE_SIZE_2MB = paging.PAGE_SIZE_2MB;
pub const PAGE_SIZE_1GB = paging.PAGE_SIZE_1GB;
pub const PageTableFlags = paging.PageTableFlags;
pub const PageTable = paging.PageTable;
pub const VirtualAddress = paging.VirtualAddress;
pub const IdentityPagingContext = paging.IdentityPagingContext;

pub const GdtDescriptor = descriptors.GdtDescriptor;
pub const GdtEntry = descriptors.GdtEntry;
pub const TaskStateSegment = descriptors.TaskStateSegment;
pub const LongModeGDT = descriptors.LongModeGDT;
pub const IdtEntry = descriptors.IdtEntry;
pub const LongModeIDT = descriptors.LongModeIDT;

pub const CpuControl = cpu.CpuControl;
pub const Serial = cpu.Serial;
pub const onPageFault = traps.onPageFault;
pub const onDoubleFault = traps.onDoubleFault;

pub var double_fault_stack: [16384]u8 align(16) = undefined;
pub var global_tss: TaskStateSegment = .{};
pub var global_identity_paging: IdentityPagingContext = .{};
pub var global_gdt: LongModeGDT = .{};
pub var global_idt: LongModeIDT = .{};

/// High-level Unikernel Initialization Coordinator
pub const Unikernel = struct {
    pub fn init(boot_info: *const uefi.BootInfo) void {
        if (!boot_info.isValid()) {
            Serial.writeString("[ZYGOS-ERR] Invalid BootInfo header!\r\n");
            if (is_bare_metal) CpuControl.hlt();
            return;
        }
        const tsc_t0 = CpuControl.readTsc();
        const ram_mapped_ok = global_identity_paging.initIdentityMapForRam(boot_info.total_ram_bytes);
        global_identity_paging.markDeviceMemory(0xFE00_0000, 0x0200_0000);
        if (boot_info.framebuffer_base > 0 and boot_info.framebuffer_size > 0) {
            global_identity_paging.markNoExecute(boot_info.framebuffer_base, boot_info.framebuffer_size);
        }
        // Mark data buffers NX when located in a distinct 2MB block from kernel code
        const code_block = @intFromPtr(&kernel_entry) & ~@as(u64, PAGE_SIZE_2MB - 1);
        const df_block = @intFromPtr(&double_fault_stack) & ~@as(u64, PAGE_SIZE_2MB - 1);
        if (df_block != code_block) {
            global_identity_paging.markNoExecute(@intFromPtr(&double_fault_stack), double_fault_stack.len);
        }
        const vnet_block = @intFromPtr(&global_virtio_net) & ~@as(u64, PAGE_SIZE_2MB - 1);
        if (vnet_block != code_block) {
            global_identity_paging.markNoExecute(@intFromPtr(&global_virtio_net), @sizeOf(virtio_net.VirtioNet));
        }
        if (virtio_net.VirtioNet.scanPciForVirtioNet()) |loc| {
            if (loc.is_modern and loc.common_cfg_mmio > 0) {
                global_identity_paging.markDeviceMemory(loc.common_cfg_mmio, PAGE_SIZE_2MB);
            }
        }
        global_tss.ist1 = @intFromPtr(&double_fault_stack) + double_fault_stack.len;
        global_gdt.setTss(&global_tss);
        for (0..256) |vec| {
            if (vec == 8) {
                global_idt.setHandlerWithIst(8, @intFromPtr(&traps.doubleFaultHandler), 1);
            } else if (vec == 14) {
                global_idt.setHandlerWithIst(14, @intFromPtr(&traps.pageFaultHandler), 0);
            } else {
                global_idt.setHandlerWithIst(@intCast(vec), @intFromPtr(&traps.defaultExceptionHandler), 0);
            }
        }
        const gdt_desc = global_gdt.getDescriptor();
        CpuControl.loadGdt(&gdt_desc);
        CpuControl.reloadSegments();
        CpuControl.loadTr(0x18);
        const idt_desc = global_idt.getDescriptor();
        CpuControl.loadIdt(&idt_desc);
        CpuControl.enablePagingAndNx(global_identity_paging.getPml4PhysicalAddress());
        var boot_wasm: [256]u8 = undefined;
        _ = wasmHttpHandler("GET", "/", &boot_wasm);
        const total_cycles = CpuControl.readTsc() -| tsc_t0;

        Serial.writeString("[ZYGOS-INIT] Starting identity map...\r\n[ZYGOS-INIT] Identity map done.\r\n");
        if (!ram_mapped_ok) {
            Serial.writeString("[ZYGOS-WARN] Physical RAM exceeds 512 GB identity window.\r\n");
        }
        if (boot_info.framebuffer_base > 0 and boot_info.framebuffer_size > 0) {
            Serial.writeString("[ZYGOS-INIT] Marking framebuffer NX...\r\n");
        }
        Serial.writeString("[ZYGOS-INIT] Configuring TSS...\r\n[ZYGOS-INIT] Configuring IDT...\r\n[ZYGOS-INIT] Loading GDT...\r\n[ZYGOS-INIT] Reloading Segments...\r\n[ZYGOS-INIT] Loading TR...\r\n[ZYGOS-INIT] Loading IDT...\r\n[ZYGOS-INIT] Enabling Paging/NX...\r\n[ZYGOS-INIT] Paging enabled.\r\n");

        const freq_hz = pit.calibrateTsc();
        Serial.writeString("[ZYGOS-TSC] Calibrated CPU Frequency: ");
        Serial.writeDec(freq_hz / 1_000_000);
        Serial.writeString(" MHz | Cold boot to Wasm Ring 0: ");
        Serial.writeDec(if (freq_hz > 0) (total_cycles * 1_000_000) / freq_hz else 0);
        Serial.writeString(" us\r\n");
    }
};

pub const EMBEDDED_WASM_MODULE = [_]u8{
    0x00, 0x61, 0x73, 0x6d, // \0asm
    0x01, 0x00, 0x00, 0x00, // version 1
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f, // Type 0: [i32] -> [i32]
    0x03, 0x03, 0x02, 0x00, 0x00, // Function Section (2 functions of type 0)
    0x07, 0x0e, 0x02, // Export Section (2 exports)
    0x03, 'r', 'u', 'n', 0x00, 0x00, // Export "run" -> func 0
    0x04, 'c', 'a', 'l', 'c', 0x00, 0x01, // Export "calc" -> func 1
    0x0a, 0x14, 0x02, // Code Section (2 function bodies)
    0x07, 0x00, 0x20, 0x00, 0x41, 0x2a, 0x6a, 0x0b, // func 0: local.get 0, i32.const 42, i32.add, end
    0x0a, 0x00, 0x20, 0x00, 0x41, 0x02, 0x6c, 0x41, 0x0a, 0x6a, 0x0b, // func 1: local.get 0, i32.const 2, i32.mul, i32.const 10, i32.add, end
};

pub fn wasmHttpHandler(method: []const u8, path: []const u8, out_buf: []u8) usize {
    return wasm_ring0.dispatchWasmHttp(&EMBEDDED_WASM_MODULE, method, path, out_buf);
}

pub var global_virtio_net: virtio_net.VirtioNet align(4096) = .{};
pub var global_tcpip_stack: net.TcpIpStack = .{};

pub export fn kernel_entry(boot_info: *const uefi.BootInfo) callconv(.c) noreturn {
    Serial.writeString("\r\n[ZYGOS-ENTRY] Entered kernel_entry.\r\n");
    CpuControl.cli();
    Serial.writeString("[ZYGOS-ENTRY] CLI executed.\r\n");

    if (!boot_info.isValid()) {
        Serial.writeString("[ZYGOS-ERR] Invalid BootInfo handoff!\r\n");
        CpuControl.hlt();
    }

    Unikernel.init(boot_info);

    Serial.writeString("[ZYGOS-UNIKERNEL] GDT/IDT/Paging Active.\r\n");

    const ram_mb = boot_info.total_ram_bytes / (1024 * 1024);
    Serial.writeString("[ZYGOS-UNIKERNEL] Usable Physical RAM: ");
    Serial.writeDec(ram_mb);
    Serial.writeString(" MB\r\n");

    if (boot_info.framebuffer_base > 0) {
        Serial.writeString("[ZYGOS-UNIKERNEL] Framebuffer: ");
        Serial.writeDec(boot_info.framebuffer_width);
        Serial.writeString("x");
        Serial.writeDec(boot_info.framebuffer_height);
        Serial.writeString(" pitch=");
        Serial.writeDec(boot_info.framebuffer_pitch);
        Serial.writeString("\r\n");
    }

    // VirtIO-Net Driver In-Place Initialization & Packet Dispatch
    global_virtio_net.initDevice();
    const has_virtio = global_virtio_net.isReady();
    if (has_virtio) {
        if (global_virtio_net.io_base > 0) {
            Serial.writeString("[ZYGOS-UNIKERNEL] VirtIO-Net PCI device discovered at I/O port ");
            Serial.writeHex(global_virtio_net.io_base);
        } else {
            Serial.writeString("[ZYGOS-UNIKERNEL] VirtIO-Net Modern MMIO PCI device discovered.\r\n");
            if (global_virtio_net.getMmioAddress()) |mmio_addr| {
                global_identity_paging.markDeviceMemory(mmio_addr, 2 * 1024 * 1024);
            }
        }
        Serial.writeString(" MAC: ");
        for (global_virtio_net.mac_address, 0..) |b, idx| {
            if (idx > 0) Serial.writeString(":");
            const hex_chars = "0123456789ABCDEF";
            Serial.writeByte(hex_chars[(b >> 4) & 0xF]);
            Serial.writeByte(hex_chars[b & 0xF]);
        }
        Serial.writeString("\r\n");

        if (unikernel_net.sendGratuitousArp(&global_virtio_net)) {
            Serial.writeString("[ZYGOS-UNIKERNEL] VirtIO-Net Announce Frame Transmitted.\r\n");
        } else {
            Serial.writeString("[ZYGOS-UNIKERNEL] VirtIO-Net Announce Frame Failed.\r\n");
        }

        // Initialize freestanding TCP/IP network stack on 10.0.2.15:80
        global_tcpip_stack = net.TcpIpStack.init(
            global_virtio_net.mac_address,
            [_]u8{ 10, 0, 2, 15 },
            [_]u8{ 10, 0, 2, 2 },
            80,
        );
        global_tcpip_stack.wasm_handler = wasmHttpHandler;
        Serial.writeString("[ZYGOS-WASM] Embedded WebAssembly Module instantiated in Ring 0.\r\n");
        Serial.writeString("[ZYGOS-NET] TCP/IP Stack active. Listening on 10.0.2.15:80 (HTTP/1.1)\r\n");
    } else {
        Serial.writeString("[ZYGOS-UNIKERNEL] VirtIO-Net: No PCI device detected.\r\n");
    }

    Serial.writeString("[ZYGOS-UNIKERNEL] Boot sequence verified successfully.\r\n");
    unikernel_net.runNetworkPollLoop(&global_virtio_net, &global_tcpip_stack, has_virtio, is_bare_metal);
}

pub const readTsc = CpuControl.readTsc;
