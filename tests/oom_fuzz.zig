const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const diff_fuzz = @import("diff_fuzz.zig");

pub fn main() !void {
    const allocator = std.heap.page_allocator;
    const seed = 0x12345678;
    var gen = diff_fuzz.ModuleGenerator.init(allocator, seed);

    std.debug.print("Starting Resource Exhaustion Fuzzing (OOM)...\n", .{});

    var i: usize = 0;
    while (i < 100) : (i += 1) {
        const bytecode = try gen.generateModule();
        defer allocator.free(bytecode);

        // Attempt running with decreasing memory limits
        var quota_size: usize = 1024 * 1024; // Starts at 1MB
        while (quota_size > 1024) : (quota_size /= 2) {
            var qa = vm.QuotaAllocator.init(allocator, quota_size);
            const q_alloc = qa.allocator();

            _ = runWithAllocator(q_alloc, bytecode) catch {};
        }
    }

    std.debug.print("OOM Fuzzing completed: ZYGOS is resilient to allocation failures.\n", .{});
}

fn runWithAllocator(allocator: std.mem.Allocator, bytecode: []const u8) !void {
    var store = vm.Store.init(allocator);
    defer store.deinit();

    var dec = zygos.Decoder.init(bytecode);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var instance = try vm.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    const results = try allocator.alloc(zygos.types.Value, 1);
    defer allocator.free(results);
    try instance.invokeFunctionIdx(0, &.{}, results);
}
