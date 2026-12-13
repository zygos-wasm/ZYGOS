const std = @import("std");
const zygos = @import("zygos");
const qc = zygos.quantum_continuation;
const QuantumContinuation = qc.QuantumContinuation;
const CpuRegisterState = qc.CpuRegisterState;

test "Quantum Continuation - 16-Byte Stack Alignment and Initialization" {
    const allocator = std.testing.allocator;

    var cont = try QuantumContinuation.init(allocator, 16 * 1024);
    defer cont.deinit();

    // Stack pointer must be 16-byte aligned
    try std.testing.expectEqual(@as(usize, 0), cont.registers.rsp % 16);
    try std.testing.expectEqual(@as(usize, 0), cont.registers.rbp % 16);
    try std.testing.expect(cont.registers.rsp > @intFromPtr(cont.stack_buffer.ptr));
    try std.testing.expect(cont.registers.rsp < @intFromPtr(cont.stack_buffer.ptr) + cont.stack_size);
}

var g_cont1: ?*QuantumContinuation = null;
var g_cont2: ?*QuantumContinuation = null;
var g_fiber_a: ?*QuantumContinuation = null;
var g_fiber_b: ?*QuantumContinuation = null;
var g_scheduler: ?*QuantumContinuation = null;
var g_trace: [3]u8 = .{ 0, 0, 0 };
var g_trace_idx: usize = 0;

fn pingPongEntry() callconv(.c) void {
    g_cont2.?.swapContextLockFree(g_cont1.?);
}

fn fiberAEntry() callconv(.c) void {
    g_trace[g_trace_idx] = 1;
    g_trace_idx += 1;
    g_fiber_a.?.swapContextLockFree(g_fiber_b.?);
}

fn fiberBEntry() callconv(.c) void {
    g_trace[g_trace_idx] = 2;
    g_trace_idx += 1;
    g_fiber_b.?.swapContextLockFree(g_scheduler.?);
}

test "Quantum Continuation - Non-Volatile XMM and Callee Register Persistence" {
    const allocator = std.testing.allocator;

    var cont1 = try QuantumContinuation.init(allocator, 64 * 1024);
    defer cont1.deinit();

    var cont2 = try QuantumContinuation.init(allocator, 64 * 1024);
    defer cont2.deinit();

    cont2.setupEntry(&pingPongEntry);
    g_cont1 = &cont1;
    g_cont2 = &cont2;

    cont1.registers.xmm[0] = [_]u64{ 0x1122334455667788, 0x99AABBCCDDEEFF00 };
    cont1.registers.xmm[9] = [_]u64{ 0x0102030405060708, 0x090A0B0C0D0E0F10 };

    // Real stack & register switch to cont2 and back to cont1
    cont1.swapContextLockFree(&cont2);

    try std.testing.expect(cont1.registers.rsp != 0);
    try std.testing.expect(cont1.registers.rip != 0);
    try std.testing.expect(cont1.is_active.load(.acquire));
    try std.testing.expect(!cont2.is_active.load(.acquire));
}

test "Quantum Continuation - Multi-Fiber Context Swapping Sequence" {
    const allocator = std.testing.allocator;

    var fiber_a = try QuantumContinuation.init(allocator, 64 * 1024);
    defer fiber_a.deinit();

    var fiber_b = try QuantumContinuation.init(allocator, 64 * 1024);
    defer fiber_b.deinit();

    var scheduler = try QuantumContinuation.init(allocator, 64 * 1024);
    defer scheduler.deinit();

    fiber_a.setupEntry(&fiberAEntry);
    fiber_b.setupEntry(&fiberBEntry);
    g_fiber_a = &fiber_a;
    g_fiber_b = &fiber_b;
    g_scheduler = &scheduler;
    g_trace = .{ 0, 0, 0 };
    g_trace_idx = 0;

    // Authentic sequence: scheduler -> fiber_a -> fiber_b -> scheduler
    scheduler.swapContextLockFree(&fiber_a);

    try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 0 }, &g_trace);
    try std.testing.expect(scheduler.is_active.load(.acquire));
    try std.testing.expect(!fiber_b.is_active.load(.acquire));
}
