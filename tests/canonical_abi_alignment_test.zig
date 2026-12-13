const std = @import("std");
const zygos = @import("zygos");
const ComponentType = zygos.component.ComponentType;
const TypeVerifier = zygos.component.TypeVerifier;

test "Canonical ABI - Layout Calculation & Alignment Rules" {
    // 1. Primitive types
    const t_i32 = ComponentType{ .primitive = .s32 };
    const l_i32 = t_i32.getLayout();
    try std.testing.expectEqual(@as(usize, 4), l_i32.size);
    try std.testing.expectEqual(@as(usize, 4), l_i32.alignment);

    const t_i64 = ComponentType{ .primitive = .s64 };
    const l_i64 = t_i64.getLayout();
    try std.testing.expectEqual(@as(usize, 8), l_i64.size);
    try std.testing.expectEqual(@as(usize, 8), l_i64.alignment);

    const t_str = ComponentType{ .primitive = .string };
    const l_str = t_str.getLayout();
    try std.testing.expectEqual(@as(usize, 8), l_str.size);
    try std.testing.expectEqual(@as(usize, 4), l_str.alignment);

    // 2. List type
    const t_list = ComponentType{ .list = .{ .element = &t_i32 } };
    const l_list = t_list.getLayout();
    try std.testing.expectEqual(@as(usize, 8), l_list.size);
    try std.testing.expectEqual(@as(usize, 4), l_list.alignment);
}

test "Canonical ABI JIT - Transition Trampoline Execution" {
    const allocator = std.testing.allocator;

    var jit = zygos.component.canonical_jit.CanonicalAbiJit.init(allocator);
    defer jit.deinit();

    const stub = try jit.compileTransitionStub("test_func");
    stub();

    const recursive_stub = try jit.compileRecursiveStub("recursive_test_func");
    recursive_stub();
}

test "Component Model - Structural Subtyping Verification" {
    const t1 = ComponentType{ .primitive = .s32 };
    const t2 = ComponentType{ .primitive = .s32 };
    const t3 = ComponentType{ .primitive = .u32 };

    try std.testing.expect(TypeVerifier.isSubtype(t1, t2));
    try std.testing.expect(!TypeVerifier.isSubtype(t1, t3));

    const opt1 = ComponentType{ .option = .{ .inner = &t1 } };
    const opt2 = ComponentType{ .option = .{ .inner = &t2 } };
    const opt3 = ComponentType{ .option = .{ .inner = &t3 } };

    try std.testing.expect(TypeVerifier.isSubtype(opt1, opt2));
    try std.testing.expect(!TypeVerifier.isSubtype(opt1, opt3));

    const res1 = ComponentType{ .result = .{ .ok = &t1, .err = null } };
    const res2 = ComponentType{ .result = .{ .ok = &t2, .err = null } };
    const res3 = ComponentType{ .result = .{ .ok = &t3, .err = null } };

    try std.testing.expect(TypeVerifier.isSubtype(res1, res2));
    try std.testing.expect(!TypeVerifier.isSubtype(res1, res3));
}
