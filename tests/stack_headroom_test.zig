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

// ---------------------------------------------------------------------
// Continuation fibers (POSIX)
//
// Inside a continuation the interpreter runs on the continuation's own
// 1 MiB fiber stack, allocated on the heap, not on the OS thread stack.
// The headroom verdict measures that fiber, named by the store's active
// continuation; the harness below enters the fiber through the same
// state protocol the resume instruction uses (the store names the
// continuation being entered for the whole time its fiber executes).
// ---------------------------------------------------------------------

// f(n: i32) -> i32 = if n == 0 { 0 } else { 1 + f(n - 1) }
const count_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
    0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01,
    0x66, 0x00, 0x00, 0x0A, 0x17, 0x01, 0x15, 0x00,
    0x20, 0x00, 0x45, 0x04, 0x7F, 0x41, 0x00, 0x05,
    0x20, 0x00, 0x41, 0x01, 0x6B, 0x10, 0x00, 0x41,
    0x01, 0x6A, 0x0B, 0x0B,
};

const ContinuationOutcome = struct {
    state: zygos.vm.ContinuationState,
    last_error: ?anyerror,
    value: ?i32,
};

// Runs the counting function of count_wasm with the given argument
// inside a fresh POSIX continuation and reports what the fiber left
// behind: its final state, the interpreter's last error, and the
// returned value when it completed without an error.
fn runRecursionInContinuation(n: i32) !ContinuationOutcome {
    const allocator = std.testing.allocator;
    var mod = try zygos.parseAndValidate(allocator, &count_wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const func_addr = inst.func_addrs[0];
    const wasm_func = switch (store.funcs.items[func_addr]) {
        .wasm => |*w| w,
        else => return error.UnexpectedFunctionKind,
    };
    const locals = try allocator.alloc(zygos.Value, 1);
    locals[0] = .{ .i32 = n };
    // ownership of locals passes to the frame (FrameStack.deinit frees it)

    var interp = try allocator.create(zygos.vm.Interpreter);
    interp.* = zygos.vm.Interpreter.init(allocator, &store, func_addr);
    try interp.frame_stack.frames.append(allocator, .{
        .module_instance = wasm_func.module_instance,
        .locals = locals,
    });

    const cont = try allocator.create(zygos.vm.Continuation);
    cont.* = .{
        .ct_idx = 0,
        .interpreter = interp,
        .is_interpreter_allocated = true,
        .state = .created,
        .func_addr = func_addr,
        .allocator = allocator,
    };
    defer {
        cont.deinit();
        allocator.destroy(cont);
    }
    try cont.initPosixFiber();
    cont.main_context = &cont.parent_context;
    // Mirror the resume instruction's entry protocol: the store names
    // the continuation being entered for the whole time its fiber
    // executes, and the previous value is restored when it returns.
    const prev_cont = store.active_continuation;
    store.active_continuation = cont;
    zygos.vm.continuation_mod.switchNativeContext(&cont.parent_context, &cont.context);
    store.active_continuation = prev_cont;
    var value: ?i32 = null;
    if (cont.interpreter.last_error == null) {
        if (cont.interpreter.popValue()) |v| {
            value = v.i32;
        } else |_| {}
    }
    return .{ .state = cont.state, .last_error = cont.interpreter.last_error, .value = value };
}

test "stack headroom: deep recursion inside a POSIX continuation traps instead of crashing" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // f(100000) needs far more native stack than the continuation's
    // 1 MiB fiber stack holds. Measured against the fiber, the descent
    // is cut with CallStackOverflow while the reserve is still intact
    // and the fiber returns control normally. Before the fix, a frame
    // on the fiber fell outside the OS thread bounds, the verdict
    // exempted it as not applicable, the caller fell back to its 2 MiB
    // fixed budget -- larger than the fiber itself -- and the process
    // died natively when the descent ran past the end of the heap
    // allocation.
    const out = try runRecursionInContinuation(100000);
    try std.testing.expect(out.state == .returned);
    try std.testing.expect(out.last_error != null);
    try std.testing.expect(out.last_error.? == error.CallStackOverflow);
}

test "stack headroom: recursion inside a POSIX continuation runs deep and returns its value" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // Legitimate work deep inside the fiber still executes: the verdict
    // measures the fiber's real extent, it does not refuse the state.
    // Depth calibrated against the measured trap point of this build:
    // in a Debug build on x86_64 Linux the verdict starts trapping at
    // about 27 levels of this recursion (each level carries the full
    // native call chain), so 15 levels consume over half of the 1 MiB
    // fiber stack while keeping a wide margin on other platforms.
    const out = try runRecursionInContinuation(15);
    try std.testing.expect(out.state == .returned);
    try std.testing.expect(out.last_error == null);
    try std.testing.expectEqual(@as(?i32, 15), out.value);
}
