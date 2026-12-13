const std = @import("std");
const zygos = @import("zygos");
const builtin = @import("builtin");

pub fn fuzz(data: [*c]const u8, size: usize) c_int {
    if (data == null or size == 0) return 0;
    const bytes = data[0..size];

    _ = zygos.component_model.ComponentHeader.parse(bytes) catch {};
    _ = zygos.wit_parser.WitPrimitiveType.parse(bytes);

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
