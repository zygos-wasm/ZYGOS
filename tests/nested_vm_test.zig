const std = @import("std");
const zygos = @import("zygos");

fn recursiveHostFn(
    _: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *zygos.Store,
    args: []const zygos.Value,
    results: []zygos.Value,
) zygos.WasmError!void {
    const current_depth = args[0].i32;
    const target_depth = args[1].i32;
    const func_addr = @as(u32, @bitCast(args[2].i32));

    if (current_depth >= target_depth) {
        results[0] = .{ .i32 = current_depth };
        return;
    }

    // Recursively call function with depth + 1
    var next_args = [_]zygos.Value{
        .{ .i32 = current_depth + 1 },
        .{ .i32 = target_depth },
        .{ .i32 = @bitCast(func_addr) },
    };

    // Triggers recursive zygos.invoke, incrementing vm_nesting_depth
    const res = try zygos.invoke(allocator, store, func_addr, &next_args);
    defer allocator.free(res);

    results[0] = res[0];
}

test "ZYGOS - VM Nested Recursion and Depth Bounds" {
    const allocator = std.testing.allocator;

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    // Register recursive host function in store
    var params = [_]zygos.ValType{ .i32, .i32, .i32 };
    var result_types = [_]zygos.ValType{.i32};
    const func_type = zygos.FuncType{ .params = &params, .results = &result_types };

    try store.funcs.append(allocator, .{
        .host = .{
            .type = try zygos.vm.cloneFuncType(allocator, func_type),
            .func = recursiveHostFn,
        },
    });
    const func_addr = @as(u32, @intCast(store.funcs.items.len - 1));

    // 1. Validate safe recursion within configured depth limits (e.g. 5 levels)
    {
        var args = [_]zygos.Value{
            .{ .i32 = 0 }, // current_depth
            .{ .i32 = 5 }, // target_depth
            .{ .i32 = @bitCast(func_addr) },
        };

        const res = try zygos.invoke(allocator, &store, func_addr, &args);
        defer allocator.free(res);

        try std.testing.expectEqual(@as(i32, 5), res[0].i32);
    }

    // 2. Validate overflow mitigation with exceeded nesting limit (260 levels > MAX_VM_NESTING_DEPTH=256)
    {
        var args = [_]zygos.Value{
            .{ .i32 = 0 }, // current_depth
            .{ .i32 = 260 }, // target_depth
            .{ .i32 = @bitCast(func_addr) },
        };

        const res_err = zygos.invoke(allocator, &store, func_addr, &args);
        try std.testing.expectError(error.CallStackOverflow, res_err);
    }
}
