const std = @import("std");
const zygos = @import("zygos");
const builtin = @import("builtin");

pub fn fuzz(data: [*c]const u8, size: usize) c_int {
    if (data == null or size == 0) return 0;
    const bytes = data[0..size];

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var dec = zygos.Decoder.init(bytes);
    var mod = dec.decode(allocator) catch return 0;
    defer mod.deinit();

    var val = zygos.Validator.init(allocator, &mod);
    val.validate() catch return 0;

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
