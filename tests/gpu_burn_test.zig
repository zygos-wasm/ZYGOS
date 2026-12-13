const std = @import("std");
const zygos = @import("zygos");

const burn_seconds: u64 = 90;
const vec_len: usize = 4_194_304;
const repeats: u32 = 8;

const burn_wgsl =
    \\@group(0) @binding(0) var<storage, read> a: array<f32>;
    \\@group(0) @binding(1) var<storage, read> b: array<f32>;
    \\@group(0) @binding(2) var<storage, read_write> out: array<f32>;
    \\@compute @workgroup_size(256, 1, 1)
    \\fn main(@builtin(global_invocation_id) id: vec3<u32>) {
    \\    let idx = id.x;
    \\    let x = a[idx];
    \\    let y = b[idx];
    \\    var s0: f32 = x;
    \\    var s1: f32 = x + 0.1;
    \\    var s2: f32 = x + 0.2;
    \\    var s3: f32 = x + 0.3;
    \\    var s4: f32 = x + 0.4;
    \\    var s5: f32 = x + 0.5;
    \\    var s6: f32 = x + 0.6;
    \\    var s7: f32 = x + 0.7;
    \\    for (var k: u32 = 0u; k < 1024u; k = k + 1u) {
    \\        s0 = s0 * 1.000001 + y;
    \\        s1 = s1 * 1.000001 + y;
    \\        s2 = s2 * 1.000001 + y;
    \\        s3 = s3 * 1.000001 + y;
    \\        s4 = s4 * 1.000001 + y;
    \\        s5 = s5 * 1.000001 + y;
    \\        s6 = s6 * 1.000001 + y;
    \\        s7 = s7 * 1.000001 + y;
    \\    }
    \\    out[idx] = s0 + s1 + s2 + s3 + s4 + s5 + s6 + s7;
    \\}
;

test "GPU sustained burn on physical Vulkan device" {
    const allocator = std.testing.allocator;
    const dev = zygos.vulkan_compute.probeDevice();
    _ = dev;

    var runner = try zygos.vulkan_compute.PersistentVulkanRunner.init(allocator);
    defer runner.deinit();

    var parser = try zygos.webgpu.WgslParser.init(allocator, burn_wgsl);
    var ast_mod = try parser.parseModule();
    defer ast_mod.deinit();
    var spirv_comp = zygos.webgpu.SpirvCompiler.init(allocator);
    defer spirv_comp.deinit();
    const spirv_bytes = try spirv_comp.compileWgsl(&ast_mod);

    const a_buf = try allocator.alloc(f32, vec_len);
    defer allocator.free(a_buf);
    const b_buf = try allocator.alloc(f32, vec_len);
    defer allocator.free(b_buf);
    const out_buf = try allocator.alloc(f32, vec_len);
    defer allocator.free(out_buf);
    for (a_buf, b_buf, 0..) |*av, *bv, idx| {
        av.* = @as(f32, @floatFromInt(idx & 63)) * 0.01;
        bv.* = 0.0001;
    }
    @memset(out_buf, 0.0);

    var bindings = [_]zygos.vulkan_compute.ComputeBinding{
        .{ .group = 0, .binding = 0, .data = std.mem.sliceAsBytes(a_buf) },
        .{ .group = 0, .binding = 1, .data = std.mem.sliceAsBytes(b_buf) },
        .{ .group = 0, .binding = 2, .data = std.mem.sliceAsBytes(out_buf) },
    };

    _ = try runner.executeComputeBurst(spirv_bytes, "main", &bindings, @intCast(vec_len / 256), 1, 1, 1);

    const flops_per_call: f64 = @as(f64, @floatFromInt(@as(u64, vec_len) * 1024 * 8 * 2 * @as(u64, repeats)));
    const budget_ns: u64 = burn_seconds * std.time.ns_per_s;
    const t0 = zygos.telemetry.getNsTimestamp();
    var last_report = t0;
    var calls: u64 = 0;
    std.debug.print("[GPU-BURN] iniciando {d}s de carga sustentada\n", .{burn_seconds});
    while (true) {
        const call_t0 = zygos.telemetry.getNsTimestamp();
        _ = try runner.executeComputeBurst(spirv_bytes, "main", &bindings, @intCast(vec_len / 256), 1, 1, repeats);
        const now = zygos.telemetry.getNsTimestamp();
        calls += 1;
        if (now -| last_report >= 10 * std.time.ns_per_s) {
            const call_ns = @max(1, now -| call_t0);
            std.debug.print("[GPU-BURN] t={d}s calls={d} ~{d:.2} TFLOP/s\n", .{ (now -| t0) / std.time.ns_per_s, calls, flops_per_call / @as(f64, @floatFromInt(call_ns)) / 1_000.0 });
            last_report = now;
        }
        if (now -| t0 >= budget_ns) break;
    }
    const total_ns = @max(1, zygos.telemetry.getNsTimestamp() -| t0);
    std.debug.print("[GPU-BURN] fim: {d} chamadas em {d} s, media ~{d:.2} TFLOP/s\n", .{ calls, total_ns / std.time.ns_per_s, flops_per_call * @as(f64, @floatFromInt(calls)) / @as(f64, @floatFromInt(total_ns)) / 1_000.0 });
    try std.testing.expect(std.math.isFinite(out_buf[0]) and out_buf[0] > 3.0);
}
