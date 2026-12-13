const std = @import("std");
const zygos = @import("zygos");
const builtin = @import("builtin");

pub fn fuzz(data: [*c]const u8, size: usize) c_int {
    if (data == null or size == 0) return 0;
    const bytes = data[0..size];

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var mod = zygos.parseAndValidate(allocator, bytes) catch return 0;
    defer mod.deinit();

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    zygos.wasi.linkWasi(allocator, &store, &linker) catch return 0;

    var inst = zygos.instantiate(allocator, &store, &mod, &linker) catch return 0;
    defer inst.deinit();

    _ = inst.invokeFunctionName(allocator, &store, "_start", &.{}) catch return 0;

    return 0;
}

comptime {
    if (!builtin.is_test) {
        @export(&LLVMFuzzerTestOneInput, .{ .name = "LLVMFuzzerTestOneInput", .linkage = .strong });
    }
}

fn LLVMFuzzerTestOneInput(data: [*c]const u8, size: usize) callconv(.c) c_int {
    return fuzz(data, size);
}
