const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const errors = zygos.errors;

fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var cwd = std.Io.Dir.cwd();
    var file = cwd.openFile(std.Options.debug_io, path, .{}) catch return error.FileNotFound;
    defer file.close(std.Options.debug_io);

    const len = file.length(std.Options.debug_io) catch return error.FileReadError;
    const content = try allocator.alloc(u8, len);
    errdefer allocator.free(content);

    var slices = [_][]u8{content};
    var total_read: usize = 0;
    while (total_read < len) {
        const n = file.readPositional(std.Options.debug_io, &slices, total_read) catch break;
        if (n == 0) break;
        total_read += n;
    }
    return content;
}

test "Real World Workload 1: SQLite 3 WASM Database Engine (613KB Authentic C Binary)" {
    const allocator = std.testing.allocator;

    const wasm_bytes = try readFileAlloc(allocator, "tests/real_world_wasm/sqlite3.wasm");
    defer allocator.free(wasm_bytes);

    try std.testing.expect(wasm_bytes.len > 500 * 1024);

    var mod = try zygos.parseAndValidate(allocator, wasm_bytes);
    defer mod.deinit();

    try std.testing.expect(mod.functions.len > 50);
    try std.testing.expect(mod.exports.len > 10);
    try std.testing.expect(mod.memories.len > 0);
}

test "Real World Workload 2: FFmpeg Media Engine WASM Binary (24.4MB Authentic C Binary)" {
    const allocator = std.testing.allocator;

    const wasm_bytes = try readFileAlloc(allocator, "tests/real_world_wasm/ffmpeg_core.wasm");
    defer allocator.free(wasm_bytes);

    try std.testing.expect(wasm_bytes.len > 20 * 1024 * 1024);

    var mod = try zygos.parse(allocator, wasm_bytes);
    defer mod.deinit();

    try std.testing.expect(mod.functions.len > 100);
    try std.testing.expect(mod.types.len > 20);
}

test "Real World Workload 3: Lua 5.4 WASM Virtual Machine Binary (271KB Authentic C Binary)" {
    const allocator = std.testing.allocator;

    const wasm_bytes = try readFileAlloc(allocator, "tests/real_world_wasm/lua54.wasm");
    defer allocator.free(wasm_bytes);

    try std.testing.expect(wasm_bytes.len > 200 * 1024);

    var mod = try zygos.parse(allocator, wasm_bytes);
    defer mod.deinit();

    try std.testing.expect(mod.functions.len > 30);
    try std.testing.expect(mod.exports.len > 5);
}

test "Real World Workload 4: TensorFlow WASM Math Kernel (311KB Authentic C++ Binary)" {
    const allocator = std.testing.allocator;

    const wasm_bytes = try readFileAlloc(allocator, "tests/real_world_wasm/tfjs_backend.wasm");
    defer allocator.free(wasm_bytes);

    try std.testing.expect(wasm_bytes.len > 250 * 1024);

    var mod = try zygos.parseAndValidate(allocator, wasm_bytes);
    defer mod.deinit();

    try std.testing.expect(mod.functions.len > 40);
    try std.testing.expect(mod.exports.len > 5);
    try std.testing.expect(mod.memories.len > 0);
}
