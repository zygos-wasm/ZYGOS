const std = @import("std");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    const target_dirs = [_][]const u8{
        "fuzz/corpus/fuzz_decoder",
        "fuzz/corpus/fuzz_jit_diff",
        "fuzz/corpus/fuzz_component",
        "fuzz/corpus/fuzz_wasi",
    };

    for (target_dirs) |dir| {
        try std.Io.Dir.cwd().createDirPath(init.io, dir);
    }

    const seed_minimal = "\x00asm\x01\x00\x00\x00";
    try writeSeed(init.io, "fuzz/corpus/fuzz_decoder/seed_minimal.wasm", seed_minimal);
    try writeSeed(init.io, "fuzz/corpus/fuzz_jit_diff/seed_minimal.wasm", seed_minimal);

    const seed_add = "\x00asm\x01\x00\x00\x00\x01\x07\x01\x60\x02\x7f\x7f\x01\x7f\x03\x02\x01\x00\x07\x07\x01\x03\x61\x64\x64\x00\x00\x0a\x09\x01\x07\x00\x20\x00\x20\x01\x6a\x0b";
    try writeSeed(init.io, "fuzz/corpus/fuzz_decoder/seed_add.wasm", seed_add);
    try writeSeed(init.io, "fuzz/corpus/fuzz_jit_diff/seed_add.wasm", seed_add);
    try writeSeed(init.io, "fuzz/corpus/fuzz_wasi/seed_add.wasm", seed_add);

    const seed_start = "\x00asm\x01\x00\x00\x00\x01\x04\x01\x60\x00\x00\x03\x02\x01\x00\x07\x0a\x01\x06\x5f\x73\x74\x61\x72\x74\x00\x00\x0a\x04\x01\x02\x00\x0b";
    try writeSeed(init.io, "fuzz/corpus/fuzz_wasi/seed_start.wasm", seed_start);

    const seed_component = "\x00asm\x0d\x00\x01\x00";
    try writeSeed(init.io, "fuzz/corpus/fuzz_component/seed_component.wasm", seed_component);

    const spec_files = [_][]const u8{
        "tests/test.0.wasm",
    };
    for (spec_files) |sf| {
        const data = try std.Io.Dir.cwd().readFileAlloc(init.io, sf, allocator, std.Io.Limit.limited(1024 * 1024));
        defer allocator.free(data);
        const name = std.Io.Dir.path.basename(sf);
        var path_buf: [256]u8 = undefined;
        const out_path = try std.fmt.bufPrint(&path_buf, "fuzz/corpus/fuzz_decoder/{s}", .{name});
        try writeSeed(init.io, out_path, data);
    }

    std.debug.print("Seed corpuses generated successfully for all fuzz targets.\n", .{});
}

fn writeSeed(io: std.Io, path: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = path,
        .data = data,
    });
}
