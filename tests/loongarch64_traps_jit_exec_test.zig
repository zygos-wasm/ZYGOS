const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const vm = zygos.vm;

// Hardware trap recovery through the production signal handler, on the
// targets whose handler classifies faults through a per-architecture
// trap classifier (src/vm/traps_arch.zig). The battery is registered
// for loongarch64; the same file also builds and runs for riscv64 as a
// regression probe of the shared classifier module, whose riscv64
// branch predates this battery.
//
// Two recoveries are asserted:
//  1. a fault on an uncommitted page inside the active memory's 8 GB
//     reservation (the guard-page net), and
//  2. a fault past that reservation, which only the architecture
//     classifier branch can recover: the address is outside every
//     registered region and outside the active window, and the handler
//     writes traps.trap_fault_address on exactly two branches -- the
//     in-window branch, excluded here by construction, and the
//     classifier recovery asserted below.

const eight_gb: usize = 8 * 1024 * 1024 * 1024;

fn archHasTrapClassifier() bool {
    return builtin.cpu.arch == .loongarch64 or builtin.cpu.arch == .riscv64;
}

test "LoongArch 64 Traps: Guard Page Fault Inside the Reservation Recovers" {
    if (comptime !archHasTrapClassifier()) return;
    const allocator = std.testing.allocator;
    var vmem = try vm.virtual_mem.VirtualMemory.init(allocator);
    defer vmem.deinit();

    try vmem.grow(65536);
    try std.testing.expectEqual(@as(usize, 65536), vmem.committed_size);
    try std.testing.expectEqual(eight_gb, vmem.reserved_size);

    const traps = vm.traps;
    traps.initTraps();
    traps.clearLastTrapInfo();
    traps.is_in_jit = true;
    traps.active_memory_base = @intFromPtr(vmem.base_ptr);
    traps.active_memory_size = vmem.committed_size;
    defer {
        traps.is_in_jit = false;
        traps.active_memory_base = 0;
        traps.active_memory_size = 0;
    }

    const setjmp_res = traps.zygosSetJmp(&traps.active_jmp_buf);
    if (setjmp_res == 0) {
        const uncommitted_ptr: *volatile u8 = @ptrCast(&vmem.base_ptr[70000]);
        _ = uncommitted_ptr.*;
        return error.ExpectedHardwareTrap;
    } else {
        try std.testing.expectEqual(@as(i32, 1), setjmp_res);
        try std.testing.expectEqual(@intFromPtr(&vmem.base_ptr[70000]), traps.last_trap_info.fault_addr);
        try std.testing.expectEqual(@intFromPtr(&vmem.base_ptr[70000]), traps.trap_fault_address);
    }
}

test "LoongArch 64 Traps: Out-of-Window Fault Is Classified by the Arch Handler" {
    if (comptime !archHasTrapClassifier()) return;

    // A private 16 GB PROT_NONE reservation of our own: the fault target
    // sits past the handler's 8 GB active window yet inside the
    // reservation, so the fault is guaranteed and its address is exact.
    // Nothing here is registered with the trap region table.
    const reservation = try std.posix.mmap(
        null,
        2 * eight_gb,
        .{},
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    defer std.posix.munmap(reservation);

    const base = @intFromPtr(reservation.ptr);
    const fault_addr = base + eight_gb + 4096;

    const traps = vm.traps;
    traps.initTraps();
    traps.clearLastTrapInfo();
    traps.trap_fault_address = 0;
    traps.is_in_jit = true;
    traps.active_memory_base = base;
    traps.active_memory_size = 65536;
    defer {
        traps.is_in_jit = false;
        traps.active_memory_base = 0;
        traps.active_memory_size = 0;
    }

    const setjmp_res = traps.zygosSetJmp(&traps.active_jmp_buf);
    if (setjmp_res == 0) {
        const guard_ptr: *volatile u8 = @ptrFromInt(fault_addr);
        _ = guard_ptr.*;
        return error.ExpectedHardwareTrap;
    } else {
        try std.testing.expectEqual(@as(i32, 1), setjmp_res);
        try std.testing.expectEqual(fault_addr, traps.trap_fault_address);
        try std.testing.expectEqual(fault_addr, traps.last_trap_info.fault_addr);
    }
}
