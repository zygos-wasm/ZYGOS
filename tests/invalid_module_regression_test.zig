// Regression tests for the invalid-module front.
//
// A module whose function body consumes a value below the base of a
// block frame is invalid: the validation algorithm forbids popping
// below the height at which the frame started. The forms below are
// built byte by byte around that single defect, in four shapes that
// used to reach three different outcomes through the low-level engine
// entries: a panic in the interpreter's branch unwind (form A), silent
// execution returning a plausible value (forms B and C), and a clean
// runtime error raised by an operand pop (form E). A fifth form (MEM)
// carries a different single defect, a load from a memory the module
// does not declare.
//
// The pinned contract, per form:
//   - the project's validator rejects the bytes, with the error the
//     defect implies (the self-check: a form the validator accepted
//     would make every other assertion in this file vacuous);
//   - every public engine entry (interpreter instantiate, AOT
//     compile, both JIT compile layers) rejects the module with that
//     same error, before any execution;
//   - through the internal unchecked instantiate route, reserved for
//     callers that already validated, executing the exported function
//     returns error.ValidationError: never a panic, never a value.
// The valid control (form D, the same computation with the conversion
// outside the block) passes every door and returns 6 in both engines.
//
// MEM exports no function, so it pins only the validator and frontier
// legs; the runtime guard for a load with no declared memory is
// already pinned by the sandbox tests.

const std = @import("std");
const zygos = @import("zygos");
const Value = zygos.types.Value;

// (f64) -> i64: local.get 0; block (result i64);
// i64.trunc_sat_f64_s; br 0; end. The conversion inside the block
// consumes the f64 that sits below the block base, so the branch
// unwind finds the stack below the height recorded for the frame.
const bytes_a = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60, 0x01, 0x7c, 0x01, 0x7e, 0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 0x66, 0x00, 0x00, 0x0a, 0x0d, 0x01, 0x0b, 0x00, 0x20, 0x00, 0x02, 0x7e, 0xfc, 0x06, 0x0c, 0x00, 0x0b, 0x0b };
// Form A plus i64.const 5 before the branch and i64.add after the
// block: the constant rebalances the stack height before the unwind.
const bytes_b = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60, 0x01, 0x7c, 0x01, 0x7e, 0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 0x66, 0x00, 0x00, 0x0a, 0x10, 0x01, 0x0e, 0x00, 0x20, 0x00, 0x02, 0x7e, 0xfc, 0x06, 0x42, 0x05, 0x0c, 0x00, 0x0b, 0x7c, 0x0b };
// Form A without the branch: the underflow falls through the block
// end instead of unwinding.
const bytes_c = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60, 0x01, 0x7c, 0x01, 0x7e, 0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 0x66, 0x00, 0x00, 0x0a, 0x0b, 0x01, 0x09, 0x00, 0x20, 0x00, 0x02, 0x7e, 0xfc, 0x06, 0x0b, 0x0b };
// Valid control: the conversion runs before the block opens, so
// nothing is consumed below the frame base. f(1.5) = trunc(1.5) + 5.
const bytes_d = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60, 0x01, 0x7c, 0x01, 0x7e, 0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 0x66, 0x00, 0x00, 0x0a, 0x10, 0x01, 0x0e, 0x00, 0x20, 0x00, 0xfc, 0x06, 0x02, 0x7e, 0x42, 0x05, 0x0c, 0x00, 0x0b, 0x7c, 0x0b };
// (i64) -> i64: local.get 0; block (result i64); i64.add; br 0; end.
// The add needs two operands and finds one below the frame base.
const bytes_e = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60, 0x01, 0x7e, 0x01, 0x7e, 0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 0x66, 0x00, 0x00, 0x0a, 0x0c, 0x01, 0x0a, 0x00, 0x20, 0x00, 0x02, 0x7e, 0x7c, 0x0c, 0x00, 0x0b, 0x0b };
// () -> i32 whose body loads from a memory the module does not
// declare: the only defect is the missing memory.
const bytes_mem = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x00, 0x0a, 0x09, 0x01, 0x07, 0x00, 0x41, 0x00, 0x28, 0x00, 0x00, 0x0b };

fn decode(allocator: std.mem.Allocator, bytes: []const u8) !zygos.module.Module {
    var dec = zygos.Decoder.init(bytes);
    return dec.decode(allocator);
}

fn expectFrontierRejection(bytes: []const u8, expected: anyerror) !void {
    const allocator = std.testing.allocator;
    const pa = std.heap.page_allocator;
    {
        var mod = try decode(allocator, bytes);
        defer mod.deinit();
        var store = zygos.vm.Store.init(allocator);
        defer store.deinit();
        var linker = zygos.Linker.init(allocator);
        defer linker.deinit();
        try std.testing.expectError(expected, zygos.instantiate(allocator, &store, &mod, &linker));
    }
    if (zygos.has_native_jit) {
        {
            var mod = try decode(pa, bytes);
            defer mod.deinit();
            try std.testing.expectError(expected, zygos.compileModule(pa, &mod));
        }
        {
            var mod = try decode(pa, bytes);
            defer mod.deinit();
            try std.testing.expectError(expected, zygos.jit.compileModuleJit(pa, &mod, false));
        }
        {
            var mod = try decode(pa, bytes);
            defer mod.deinit();
            try std.testing.expectError(expected, zygos.jit.compileModuleJitExt(pa, &mod, false, false));
        }
        {
            var mod = try decode(pa, bytes);
            defer mod.deinit();
            try std.testing.expectError(expected, zygos.jit.impl.compileModuleJit(pa, &mod, false));
        }
        {
            var mod = try decode(pa, bytes);
            defer mod.deinit();
            try std.testing.expectError(expected, zygos.jit.impl.compileModuleJitExt(pa, &mod, false, false));
        }
    }
}

fn internalOutcome(bytes: []const u8, arg: Value) !i64 {
    const allocator = std.testing.allocator;
    var mod = try decode(allocator, bytes);
    defer mod.deinit();
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.vm.instantiateUnchecked(allocator, &store, &mod, &linker);
    defer inst.deinit();
    const res = try inst.invokeFunctionName(allocator, &store, "f", &.{arg});
    defer allocator.free(res);
    if (res.len != 1) return error.WrongResultCount;
    return switch (res[0]) {
        .i64 => |v| v,
        else => error.WrongResultTag,
    };
}

test "form A: validator and public frontiers reject" {
    try std.testing.expectError(error.TypeMismatch, zygos.parseAndValidate(std.testing.allocator, &bytes_a));
    try expectFrontierRejection(&bytes_a, error.TypeMismatch);
}

test "form A: internal route returns ValidationError" {
    try std.testing.expectError(error.ValidationError, internalOutcome(&bytes_a, Value{ .f64 = 1.5 }));
}

test "form B: validator and public frontiers reject" {
    try std.testing.expectError(error.TypeMismatch, zygos.parseAndValidate(std.testing.allocator, &bytes_b));
    try expectFrontierRejection(&bytes_b, error.TypeMismatch);
}

test "form B: internal route returns ValidationError" {
    try std.testing.expectError(error.ValidationError, internalOutcome(&bytes_b, Value{ .f64 = 1.5 }));
}

test "form C: validator and public frontiers reject" {
    try std.testing.expectError(error.TypeMismatch, zygos.parseAndValidate(std.testing.allocator, &bytes_c));
    try expectFrontierRejection(&bytes_c, error.TypeMismatch);
}

test "form C: internal route returns ValidationError" {
    try std.testing.expectError(error.ValidationError, internalOutcome(&bytes_c, Value{ .f64 = 1.5 }));
}

test "form E: validator and public frontiers reject" {
    try std.testing.expectError(error.TypeMismatch, zygos.parseAndValidate(std.testing.allocator, &bytes_e));
    try expectFrontierRejection(&bytes_e, error.TypeMismatch);
}

test "form E: internal route returns ValidationError" {
    try std.testing.expectError(error.ValidationError, internalOutcome(&bytes_e, Value{ .i64 = 7 }));
}

test "form MEM: validator and public frontiers reject" {
    try std.testing.expectError(error.InvalidMemoryAccess, zygos.parseAndValidate(std.testing.allocator, &bytes_mem));
    try expectFrontierRejection(&bytes_mem, error.InvalidMemoryAccess);
}

test "valid control passes every door and returns 6" {
    const allocator = std.testing.allocator;
    const pa = std.heap.page_allocator;
    {
        var mod = try zygos.parseAndValidate(allocator, &bytes_d);
        defer mod.deinit();
        var store = zygos.vm.Store.init(allocator);
        defer store.deinit();
        var linker = zygos.Linker.init(allocator);
        defer linker.deinit();
        var inst = try zygos.vm.instantiateUnchecked(allocator, &store, &mod, &linker);
        defer inst.deinit();
        const res = try inst.invokeFunctionName(allocator, &store, "f", &.{Value{ .f64 = 1.5 }});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(usize, 1), res.len);
        try std.testing.expectEqual(@as(i64, 6), res[0].i64);
    }
    {
        var mod = try decode(allocator, &bytes_d);
        defer mod.deinit();
        var store = zygos.vm.Store.init(allocator);
        defer store.deinit();
        var linker = zygos.Linker.init(allocator);
        defer linker.deinit();
        var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
        defer inst.deinit();
        const res = try inst.invokeFunctionName(allocator, &store, "f", &.{Value{ .f64 = 1.5 }});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(usize, 1), res.len);
        try std.testing.expectEqual(@as(i64, 6), res[0].i64);
    }
    if (zygos.has_native_jit) {
        var mod = try decode(pa, &bytes_d);
        defer mod.deinit();
        var inst = try zygos.compileModule(pa, &mod);
        defer inst.deinit();
        const r = try inst.invoke(0, &.{@as(i64, @bitCast(@as(f64, 1.5)))});
        try std.testing.expectEqual(@as(i64, 6), r);
    }
}
