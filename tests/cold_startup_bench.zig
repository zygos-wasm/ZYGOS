const std = @import("std");
const zygos = @import("zygos");

fn appendLebU32(list: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, value: u32) !void {
    var v = value;
    while (true) {
        var b: u8 = @intCast(v & 0x7F);
        v >>= 7;
        if (v != 0) b |= 0x80;
        try list.append(allocator, b);
        if (v == 0) break;
    }
}

/// Builds a valid multi-function WASM module >10 MiB to exercise streaming/parallel cold startup.
fn buildLargeValidWasmModule(allocator: std.mem.Allocator, min_bytes: usize) ![]u8 {
    var wasm: std.ArrayListUnmanaged(u8) = .empty;
    errdefer wasm.deinit(allocator);

    try wasm.appendSlice(allocator, &.{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, // type 0: () -> i32
    });

    // ~2,700 bytes per function body => ~3,880 functions yields >10.5 MiB valid Code Section (<100k limit)
    const body_template = [_]u8{
        0x00, // 0 locals
        0x41, 0x01, // i32.const 1
    };
    const nop_count: usize = 2700;
    const per_func_bytes: usize = body_template.len + nop_count + 4;
    const func_count: u32 = @intCast((min_bytes / per_func_bytes) + 1);

    // Function section (id=3)
    var sec3: std.ArrayListUnmanaged(u8) = .empty;
    defer sec3.deinit(allocator);
    try appendLebU32(&sec3, allocator, func_count);
    for (0..func_count) |_| {
        try sec3.append(allocator, 0x00); // type idx 0
    }
    try wasm.append(allocator, 0x03);
    try appendLebU32(&wasm, allocator, @intCast(sec3.items.len));
    try wasm.appendSlice(allocator, sec3.items);

    // Code section (id=10)
    var one_body: std.ArrayListUnmanaged(u8) = .empty;
    defer one_body.deinit(allocator);
    try one_body.appendSlice(allocator, &body_template);
    for (0..nop_count) |_| {
        try one_body.append(allocator, 0x01); // nop
    }
    try one_body.append(allocator, 0x0B); // end

    var encoded_body: std.ArrayListUnmanaged(u8) = .empty;
    defer encoded_body.deinit(allocator);
    try appendLebU32(&encoded_body, allocator, @intCast(one_body.items.len));
    try encoded_body.appendSlice(allocator, one_body.items);

    var sec10_header: std.ArrayListUnmanaged(u8) = .empty;
    defer sec10_header.deinit(allocator);
    try appendLebU32(&sec10_header, allocator, func_count);

    const sec10_payload_len: u32 = @intCast(sec10_header.items.len + @as(usize, func_count) * encoded_body.items.len);
    try wasm.append(allocator, 0x0A);
    try appendLebU32(&wasm, allocator, sec10_payload_len);
    try wasm.appendSlice(allocator, sec10_header.items);
    for (0..func_count) |_| {
        try wasm.appendSlice(allocator, encoded_body.items);
    }

    return try wasm.toOwnedSlice(allocator);
}

pub fn main() !void {
    const allocator = std.heap.page_allocator;

    std.debug.print("\n----------------------------------------------------------------------------------------------------\n", .{});
    std.debug.print("   ZYGOS COLD STARTUP & DECODER BENCHMARK SUITE (>10 MiB MODULE)   \n", .{});
    std.debug.print("----------------------------------------------------------------------------------------------------\n\n", .{});

    const wasm_bytes = try buildLargeValidWasmModule(allocator, 10 * 1024 * 1024);
    defer allocator.free(wasm_bytes);

    const start = zygos.debug.telemetry.getNsTimestamp();

    var dec = zygos.decoder.Decoder.init(wasm_bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var val = zygos.validator.Validator.init(allocator, &mod);
    try val.validate();

    const elapsed = zygos.debug.telemetry.getNsTimestamp() - start;
    const ms = @as(f64, @floatFromInt(elapsed)) / 1_000_000.0;

    std.debug.print("--- COLD STARTUP BENCHMARK RESULT ---\n", .{});
    std.debug.print("  [Module Size]          : {d:.2} MiB ({d} functions)\n", .{ @as(f64, @floatFromInt(wasm_bytes.len)) / (1024.0 * 1024.0), mod.codes.len });
    std.debug.print("  [Cold Startup Latency] : {d:.4} ms\n\n", .{ms});
}

test "Cold Startup >10MB Module Decode and Parallel Validate" {
    const allocator = std.testing.allocator;
    const wasm_bytes = try buildLargeValidWasmModule(allocator, 10 * 1024 * 1024);
    defer allocator.free(wasm_bytes);

    try std.testing.expect(wasm_bytes.len > 10 * 1024 * 1024);

    var dec = zygos.decoder.Decoder.init(wasm_bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    try std.testing.expect(mod.codes.len > 3_000);

    var val = zygos.validator.Validator.init(allocator, &mod);
    try val.validate();
}
