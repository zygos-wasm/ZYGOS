const std = @import("std");
const zygos = @import("zygos");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    std.debug.print("[INFO] Starting Zygos Basic Example...\n", .{});

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    // A simple WebAssembly module that adds two numbers:
    // (module
    //   (func (export "add") (param i32 i32) (result i32)
    //     local.get 0
    //     local.get 1
    //     i32.add)
    // )
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01,
        0x7f, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01,
        0x03, 0x61, 0x64, 0x64, 0x00, 0x00, 0x0a, 0x09,
        0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a,
        0x0b,
    };

    std.debug.print("[INFO] Parsing WebAssembly module...\n", .{});
    var module = try zygos.parseAndValidate(allocator, &wasm_bytes);
    defer module.deinit();

    std.debug.print("[INFO] Instantiating module...\n", .{});
    var instance = try zygos.instantiate(allocator, &store, &module, &linker);
    defer instance.deinit();

    std.debug.print("[INFO] Invoking 'add(15, 27)'...\n", .{});
    const args = [_]zygos.Value{ .{ .i32 = 15 }, .{ .i32 = 27 } };

    const results = try instance.invokeFunctionName(allocator, &store, "add", &args);
    defer allocator.free(results);

    if (results.len == 0) {
        return error.MissingReturnValue;
    }

    switch (results[0]) {
        .i32 => |sum| std.debug.print("[SUCCESS] Result: {d} + {d} = {d}\n", .{ args[0].i32, args[1].i32, sum }),
        else => return error.UnexpectedReturnType,
    }
}
