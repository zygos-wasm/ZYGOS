//! Permanent regression for the POSIX native stack headroom calibration.
//!
//! The interpreter's headroom check used a fixed 2 MiB native stack budget
//! on every non-Windows platform, while the Windows branch measured against
//! the real limits of the current thread. Legitimate deep recursion that
//! fits the real thread stack trapped early on POSIX: the official W3C
//! call.wast even/odd assertions at depths 77..200 returned
//! CallStackOverflow on Linux while passing on Windows. The POSIX branch
//! now measures the real thread stack bounds (src/vm/interpreter/
//! stack_bounds.zig) with the same 64 KiB reserve the Windows branch
//! always kept.
//!
//! Both directions are pinned here:
//! - deep mutual recursion (even/odd, the exact depths and expected values
//!   of the official call.wast manifest) returns its spec values;
//! - runaway recursion still traps with CallStackOverflow (the
//!   assert_exhaustion contract), on the main thread and inside a spawned
//!   thread with a small stack, where the trap must be relative to that
//!   thread's own real bounds and never a native crash.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

// Minimal even/odd pair with the same bodies as call.wast.0.wasm funcs
// 40/41. Expected values are the official manifest's (call.wast.json):
// even(100)=44, even(77)=99, odd(200)=99, odd(77)=44.
const evenodd_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60,
    0x01, 0x7F, 0x01, 0x7F, 0x03, 0x03, 0x02, 0x00, 0x00, 0x07, 0x0E, 0x02,
    0x04, 0x65, 0x76, 0x65, 0x6E, 0x00, 0x00, 0x03, 0x6F, 0x64, 0x64, 0x00,
    0x01, 0x0A, 0x28, 0x02, 0x12, 0x00, 0x20, 0x00, 0x45, 0x04, 0x7F, 0x41,
    0x2C, 0x05, 0x20, 0x00, 0x41, 0x01, 0x6B, 0x10, 0x01, 0x0B, 0x0B, 0x13,
    0x00, 0x20, 0x00, 0x45, 0x04, 0x7F, 0x41, 0xE3, 0x00, 0x05, 0x20, 0x00,
    0x41, 0x01, 0x6B, 0x10, 0x00, 0x0B, 0x0B,
};

// Func 0 calls itself forever; funcs 1 and 2 call each other forever.
// Exports: "runaway" = 0, "mutual" = 1.
const runaway_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x04, 0x01, 0x60,
    0x00, 0x00, 0x03, 0x04, 0x03, 0x00, 0x00, 0x00, 0x07, 0x14, 0x02, 0x07,
    0x72, 0x75, 0x6E, 0x61, 0x77, 0x61, 0x79, 0x00, 0x00, 0x06, 0x6D, 0x75,
    0x74, 0x75, 0x61, 0x6C, 0x00, 0x01, 0x0A, 0x10, 0x03, 0x04, 0x00, 0x10,
    0x00, 0x0B, 0x04, 0x00, 0x10, 0x02, 0x0B, 0x04, 0x00, 0x10, 0x01, 0x0B,
};

fn invokeI32(wasm: []const u8, func_idx: u32, arg: i32) !i32 {
    const allocator = std.testing.allocator;
    var mod = try zygos.parseAndValidate(allocator, wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;
    var args = [_]zygos.Value{.{ .i32 = arg }};
    var results = [_]zygos.Value{.{ .i32 = -777 }};
    try inst.invoke(func_idx, &args, &results);
    return results[0].i32;
}

fn invokeVoid(wasm: []const u8, func_idx: u32) !void {
    const allocator = std.testing.allocator;
    var mod = try zygos.parseAndValidate(allocator, wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;
    var no_args = [_]zygos.Value{};
    var no_results = [_]zygos.Value{};
    try inst.invoke(func_idx, &no_args, &no_results);
}

test "stack headroom: deep mutual recursion even/odd returns spec values" {
    // The four deep assertions of the official call.wast manifest; all of
    // them trapped with CallStackOverflow under the fixed 2 MiB budget on
    // Linux. even = func 0, odd = func 1.
    try std.testing.expectEqual(@as(i32, 44), try invokeI32(&evenodd_wasm, 0, 100));
    try std.testing.expectEqual(@as(i32, 99), try invokeI32(&evenodd_wasm, 0, 77));
    try std.testing.expectEqual(@as(i32, 99), try invokeI32(&evenodd_wasm, 1, 200));
    try std.testing.expectEqual(@as(i32, 44), try invokeI32(&evenodd_wasm, 1, 77));
}

test "stack headroom: runaway recursion traps, never crashes" {
    // assert_exhaustion contract: unbounded recursion is a trap.
    try std.testing.expectError(error.CallStackOverflow, invokeVoid(&runaway_wasm, 0));
    try std.testing.expectError(error.CallStackOverflow, invokeVoid(&runaway_wasm, 1));
}

const ThreadProbe = struct {
    wasm: []const u8,
    func_idx: u32,
    arg: i32,
    is_void: bool,
    outcome: union(enum) { value: i32, trapped, failed: anyerror } = .{ .value = -1 },

    fn run(self: *ThreadProbe) void {
        if (self.is_void) {
            if (invokeVoid(self.wasm, self.func_idx)) {
                self.outcome = .{ .failed = error.UnexpectedSuccess };
            } else |err| {
                self.outcome = if (err == error.CallStackOverflow) .trapped else .{ .failed = err };
            }
        } else {
            if (invokeI32(self.wasm, self.func_idx, self.arg)) |v| {
                self.outcome = .{ .value = v };
            } else |err| {
                self.outcome = .{ .failed = err };
            }
        }
    }
};

test "stack headroom: deep recursion passes on a spawned thread" {
    if (builtin.os.tag == .freestanding) return error.SkipZigTest;
    // Default spawned-thread stack: the headroom measurement must be taken
    // on the executing thread, not inherited from the main thread.
    var probe = ThreadProbe{ .wasm = &evenodd_wasm, .func_idx = 1, .arg = 200, .is_void = false };
    const t = try std.Thread.spawn(.{}, ThreadProbe.run, .{&probe});
    t.join();
    switch (probe.outcome) {
        .value => |v| try std.testing.expectEqual(@as(i32, 99), v),
        else => return error.TestUnexpectedResult,
    }
}

test "stack headroom: runaway traps inside a small-stack spawned thread" {
    if (builtin.os.tag == .freestanding) return error.SkipZigTest;
    // 1 MiB stack: the trap must fire relative to this thread's own real
    // bounds, long before its physical limit; a crash here fails the test
    // process, not just the test.
    var probe = ThreadProbe{ .wasm = &runaway_wasm, .func_idx = 0, .arg = 0, .is_void = true };
    const t = try std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, ThreadProbe.run, .{&probe});
    t.join();
    try std.testing.expect(probe.outcome == .trapped);
}
