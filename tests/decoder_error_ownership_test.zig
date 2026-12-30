const std = @import("std");
const zygos = @import("zygos");

const Decoder = zygos.Decoder;
const ComponentDecoder = zygos.component.ComponentDecoder;
const has_native_jit = zygos.has_native_jit;

fn runCoreDecodeExpectError(bytes: []const u8, expected: anyerror) !void {
    var dec = Decoder.init(bytes);
    try std.testing.expectError(expected, dec.decode(std.testing.allocator));
}

// Item 1: 8-case super_types ownership probe in src/decoder/sections.zig.

test "decoder super_types leak case 1: non-final sub with invalid composite form" {
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x50, 0x01, 0x00, 0xAA,
    };
    try runCoreDecodeExpectError(&wasm, error.MalformedSection);
}

test "decoder super_types leak case 2: final sub truncated before composite form" {
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x4F, 0x02, 0x00, 0x01,
    };
    try runCoreDecodeExpectError(&wasm, error.UnexpectedEOF);
}

test "decoder super_types leak case 3: non-final sub with invalid func param valtype" {
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x50, 0x01, 0x00, 0x60, 0x01,
        0x99,
    };
    try runCoreDecodeExpectError(&wasm, error.MalformedSection);
}

test "decoder super_types control 1: valid non-final func subtype" {
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0A, 0x02, 0x60, 0x00, 0x00, 0x50, 0x01,
        0x00, 0x60, 0x00, 0x00,
    };
    var dec = Decoder.init(&wasm);
    var mod = try dec.decode(std.testing.allocator);
    defer mod.deinit();

    try std.testing.expectEqual(@as(usize, 2), mod.types.len);
    try std.testing.expect(!mod.types[1].is_final);
    try std.testing.expectEqualSlices(u32, &.{0}, mod.types[1].super_types);
}

test "decoder super_types control 2: valid final struct subtype" {
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x08, 0x02, 0x5F, 0x00, 0x4F, 0x01, 0x00,
        0x5F, 0x00,
    };
    var dec = Decoder.init(&wasm);
    var mod = try dec.decode(std.testing.allocator);
    defer mod.deinit();

    try std.testing.expectEqual(@as(usize, 2), mod.types.len);
    try std.testing.expect(mod.types[1].is_final);
    try std.testing.expectEqualSlices(u32, &.{0}, mod.types[1].super_types);
}

test "decoder super_types control 3: valid plain func type" {
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
    };
    var dec = Decoder.init(&wasm);
    var mod = try dec.decode(std.testing.allocator);
    defer mod.deinit();

    try std.testing.expectEqual(@as(usize, 1), mod.types.len);
    try std.testing.expect(mod.types[0].is_final);
    try std.testing.expectEqual(@as(usize, 0), mod.types[0].super_types.len);
}

test "decoder super_types control 4: truncated varuint inside supertype loop" {
    // Two bytes remain so the length check passes, then the second supertype
    // LEB128 has its continuation bit set and triggers UnexpectedEOF inside the if block.
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x50, 0x02, 0x00, 0x80,
    };
    try runCoreDecodeExpectError(&wasm, error.UnexpectedEOF);
}

test "decoder super_types control 5: zero super_count with invalid composite form" {
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x50, 0x00, 0xAA,
    };
    try runCoreDecodeExpectError(&wasm, error.MalformedSection);
}

test "decoder super_types OOM sweep inside decodeSingleType" {
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0C, 0x02, 0x60, 0x00, 0x00, 0x50, 0x01,
        0x00, 0x60, 0x01, 0x7F, 0x01, 0x7F,
    };
    var count_fa = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    {
        var dec = Decoder.init(&wasm);
        var mod = try dec.decode(count_fa.allocator());
        defer mod.deinit();
    }
    const total = count_fa.alloc_index;
    try std.testing.expect(total > 0);

    var fail_idx: usize = 0;
    while (fail_idx < total) : (fail_idx += 1) {
        var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_idx });
        var dec = Decoder.init(&wasm);
        if (dec.decode(fa.allocator())) |mod_val| {
            var mod = mod_val;
            mod.deinit();
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}

// Item 2: component decodeAliasSection post-transfer tracking append OOM.

const core_func_alias_component = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00,
    0x06, 0x0A, 0x01, // section 6 (alias), len=10, count=1
    0x00, 0x00, // sort: core func
    0x01, // target: export_of_core_instance
    0x00, // instance idx 0
    0x04,
    'm',
    'a',
    'i',
    'n',
};

const comp_func_alias_component = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00,
    0x06, 0x09, 0x01, // section 6 (alias), len=9, count=1
    0x01, // sort: func
    0x00, // target: export_of_instance
    0x00, // instance idx 0
    0x04,
    'w',
    'o',
    'r',
    'k',
};

test "component alias decode valid baseline" {
    {
        var dec = ComponentDecoder.init(&core_func_alias_component);
        var comp = try dec.decode(std.testing.allocator);
        defer comp.deinit();
        try std.testing.expectEqual(@as(usize, 1), comp.aliases.items.len);
        try std.testing.expectEqual(@as(usize, 1), comp.core_funcs.items.len);
        try std.testing.expectEqualStrings("main", comp.aliases.items[0].target.export_of_core_instance.name);
    }
    {
        var dec = ComponentDecoder.init(&comp_func_alias_component);
        var comp = try dec.decode(std.testing.allocator);
        defer comp.deinit();
        try std.testing.expectEqual(@as(usize, 1), comp.aliases.items.len);
        try std.testing.expectEqual(@as(usize, 1), comp.funcs.items.len);
        try std.testing.expectEqualStrings("work", comp.aliases.items[0].target.export_of_instance.name);
    }
}

test "component alias core_funcs append OOM does not double-free" {
    var count_fa = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    {
        var dec = ComponentDecoder.init(&core_func_alias_component);
        var comp = try dec.decode(count_fa.allocator());
        defer comp.deinit();
    }
    try std.testing.expectEqual(@as(usize, 3), count_fa.alloc_index);

    var fail_idx: usize = 0;
    while (fail_idx < count_fa.alloc_index) : (fail_idx += 1) {
        var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_idx });
        var dec = ComponentDecoder.init(&core_func_alias_component);
        try std.testing.expectError(error.OutOfMemory, dec.decode(fa.allocator()));
    }
}

test "component alias funcs append OOM does not double-free" {
    var count_fa = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    {
        var dec = ComponentDecoder.init(&comp_func_alias_component);
        var comp = try dec.decode(count_fa.allocator());
        defer comp.deinit();
    }
    try std.testing.expectEqual(@as(usize, 3), count_fa.alloc_index);

    var fail_idx: usize = 0;
    while (fail_idx < count_fa.alloc_index) : (fail_idx += 1) {
        var fa = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_idx });
        var dec = ComponentDecoder.init(&comp_func_alias_component);
        try std.testing.expectError(error.OutOfMemory, dec.decode(fa.allocator()));
    }
}

// Sibling 1: wit_parser function parameter errdefers after append.

test "wit parser malformed param list does not double-free" {
    const bad_wit = "interface bad { f: func(a: u32 b: u32); }";
    try std.testing.expectError(error.UnexpectedToken, zygos.wit_parser.parseWitFile(std.testing.allocator, bad_wit));

    const valid_wit = "interface ok { f: func(a: u32, b: string) -> u32; }";
    var iface = try zygos.wit_parser.parseWitFile(std.testing.allocator, valid_wit);
    defer iface.deinit();
    try std.testing.expectEqual(@as(usize, 1), iface.functions.items.len);
    try std.testing.expectEqual(@as(usize, 2), iface.functions.items[0].params.len);
}

// Sibling 2: flat v3 binary image materializer slice errdefers.

test "flat binary image materializer frees types_arr and exps on invalid kind" {
    if (comptime !has_native_jit) return;
    const flat = zygos.aot.binary_image.flat;

    const bad_type align(4) = [_]flat.FlatFuncTypeEntry{.{
        .kind = 99,
        .is_final = 1,
        .rec_group_id = 0,
        .params_off = 0,
        .params_len = 0,
        .results_off = 0,
        .results_len = 0,
    }};
    const view_bad_type = flat.FlatBinaryView{
        .data = &.{},
        .header = .{ .version = 3, .type_count = 1 },
        .dir = .{ .reserved = flat.FLAT_DIR_FLAG_PURE_DIRECT, .types_count = 1 },
        .functions = &.{},
        .memories = &.{},
        .types = &bad_type,
        .exports = &.{},
        .codes = &.{},
        .locals = &.{},
    };
    try std.testing.expectError(error.InvalidBinaryImage, flat.materializeModuleFromFlatView(std.testing.allocator, view_bad_type));

    const bad_export align(4) = [_]flat.FlatExportEntry{.{
        .name_off = 0,
        .name_len = 0,
        .kind = 99,
        .index = 0,
    }};
    const view_bad_export = flat.FlatBinaryView{
        .data = &.{},
        .header = .{ .version = 3 },
        .dir = .{ .reserved = flat.FLAT_DIR_FLAG_PURE_DIRECT, .exports_count = 1 },
        .functions = &.{},
        .memories = &.{},
        .types = &.{},
        .exports = &bad_export,
        .codes = &.{},
        .locals = &.{},
    };
    try std.testing.expectError(error.InvalidBinaryImage, flat.materializeModuleFromFlatView(std.testing.allocator, view_bad_export));
}

// Sibling 3: zero-copy v2 binary image error path frees previously decoded heap slices.

test "zero-copy binary image loader frees decoded sections on late truncation" {
    if (comptime !has_native_jit) return;
    const allocator = std.testing.allocator;
    const loader = zygos.aot.binary_image.BinaryImageLoader;

    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00,
        0x01, 0x0A, 0x10, 0x01, 0x0E, 0x00, 0x20, 0x00,
        0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
        0x01, 0x01, 0x0B,
    };
    var dec = Decoder.init(&wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_dir_len = try tmp.dir.realPath(std.testing.io, &path_buf);
    const base_dir = path_buf[0..base_dir_len];
    const valid_path = try std.fs.path.join(allocator, &.{ base_dir, "valid.zmod" });
    defer allocator.free(valid_path);
    const trunc_path = try std.fs.path.join(allocator, &.{ base_dir, "trunc.zmod" });
    defer allocator.free(trunc_path);

    try loader.saveBinaryImage(allocator, &mod, valid_path);
    const full = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, valid_path, allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(full);
    try std.testing.expect(full.len > 4);

    var trunc_file = try std.Io.Dir.cwd().createFile(std.Options.debug_io, trunc_path, .{});
    defer trunc_file.close(std.Options.debug_io);
    try trunc_file.writeStreamingAll(std.Options.debug_io, full[0 .. full.len - 2]);

    try std.testing.expectError(error.TruncatedBinaryImage, loader.mapBinaryImageZeroCopyExt(allocator, trunc_path, false));
}
