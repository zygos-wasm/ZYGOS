const std = @import("std");
const zygos = @import("zygos");
const webgpu = zygos.webgpu;

test "WGSL Parser: Recursive Descent AST Generation from WGSL Compute Shader" {
    const allocator = std.testing.allocator;

    const wgsl_source =
        \\@group(0) @binding(0) var<storage, read> a: array<f32>;
        \\@group(0) @binding(1) var<storage, read> b: array<f32>;
        \\@group(0) @binding(2) var<storage, read_write> c: array<f32>;
        \\
        \\@compute @workgroup_size(64, 1, 1)
        \\fn main(@builtin(global_invocation_id) global_id: vec3<u32>) {
        \\    let i = global_id.x;
        \\    c[i] = a[i] + b[i];
        \\}
    ;

    var parser = try webgpu.WgslParser.init(allocator, wgsl_source);
    var ast = try parser.parseModule();
    defer ast.deinit();

    // Verify storage buffer bindings
    try std.testing.expectEqual(@as(usize, 3), ast.bindings.len);
    try std.testing.expectEqual(@as(u32, 0), ast.bindings[0].group);
    try std.testing.expectEqual(@as(u32, 0), ast.bindings[0].binding);
    try std.testing.expectEqualStrings("a", ast.bindings[0].name);
    try std.testing.expectEqual(webgpu.StorageAccess.read_only, ast.bindings[0].access);

    try std.testing.expectEqual(@as(u32, 0), ast.bindings[2].group);
    try std.testing.expectEqual(@as(u32, 2), ast.bindings[2].binding);
    try std.testing.expectEqualStrings("c", ast.bindings[2].name);
    try std.testing.expectEqual(webgpu.StorageAccess.read_write, ast.bindings[2].access);

    // Verify compute entry point & workgroup size
    try std.testing.expectEqualStrings("main", ast.entry_point.name);
    try std.testing.expectEqual(@as(u32, 64), ast.entry_point.workgroup_size[0]);
    try std.testing.expectEqual(@as(u32, 1), ast.entry_point.workgroup_size[1]);
    try std.testing.expectEqual(@as(u32, 1), ast.entry_point.workgroup_size[2]);
    try std.testing.expectEqual(@as(usize, 2), ast.entry_point.statements.len);
}

test "SPIR-V 1.5 Compiler: Binary Bytecode Emission & Header Compliance" {
    const allocator = std.testing.allocator;

    const wgsl_source =
        \\@group(0) @binding(0) var<storage, read> a: array<f32>;
        \\@group(0) @binding(1) var<storage, read_write> c: array<f32>;
        \\
        \\@compute @workgroup_size(16, 16, 1)
        \\fn main(@builtin(global_invocation_id) id: vec3<u32>) {
        \\    let i = id.x;
        \\    c[i] = a[i] * 2.0;
        \\}
    ;

    var parser = try webgpu.WgslParser.init(allocator, wgsl_source);
    var ast = try parser.parseModule();
    defer ast.deinit();

    var compiler = webgpu.SpirvCompiler.init(allocator);
    defer compiler.deinit();

    const spirv_bytes = try compiler.compileWgsl(&ast);

    // Verify SPIR-V 1.5 Header:
    // Word 0: Magic (0x07230203)
    // Word 1: Version 1.5 (0x00010500)
    // Word 2: Generator ID (0x5A59474F)
    try std.testing.expect(spirv_bytes.len >= 20);
    const magic = std.mem.readInt(u32, spirv_bytes[0..4], .little);
    const version = std.mem.readInt(u32, spirv_bytes[4..8], .little);
    const generator = std.mem.readInt(u32, spirv_bytes[8..12], .little);

    try std.testing.expectEqual(webgpu.SpirvCompiler.SPIRV_MAGIC, magic);
    try std.testing.expectEqual(webgpu.SpirvCompiler.SPIRV_1_5_VERSION, version);
    try std.testing.expectEqual(@as(u32, 0x5A59474F), generator);
}

test "WebGPU Execution: Mathematical Evaluation of Matrix Multiplication Shader" {
    const allocator = std.testing.allocator;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    // Allocate 64KB guest linear memory
    const mem_inst = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store.mems.append(allocator, mem_inst);
    const guest_mem = store.mems.items[0].data;

    // A: 2x2 matrix at offset 0: [[1, 2], [3, 4]]
    // B: 2x2 matrix at offset 16: [[5, 6], [7, 8]]
    // C: 2x2 matrix at offset 32: output [[19, 22], [43, 50]]
    const a_vals = [_]f32{ 1.0, 2.0, 3.0, 4.0 };
    const b_vals = [_]f32{ 5.0, 6.0, 7.0, 8.0 };
    for (a_vals, 0..) |v, i| std.mem.writeInt(u32, guest_mem[i * 4 ..][0..4], @bitCast(v), .little);
    for (b_vals, 0..) |v, i| std.mem.writeInt(u32, guest_mem[16 + i * 4 ..][0..4], @bitCast(v), .little);
    @memset(guest_mem[32..48], 0);

    var buf_a = webgpu.WebGpuBuffer{ .allocator = allocator, .guest_addr = 0, .size = 16, .usage = 0 };
    var buf_b = webgpu.WebGpuBuffer{ .allocator = allocator, .guest_addr = 16, .size = 16, .usage = 0 };
    var buf_c = webgpu.WebGpuBuffer{ .allocator = allocator, .guest_addr = 32, .size = 16, .usage = 0 };

    var entries = std.ArrayListUnmanaged(webgpu.WebGpuBindGroupEntry).empty;
    defer entries.deinit(allocator);
    try entries.append(allocator, .{ .binding = 0, .buffer = &buf_a });
    try entries.append(allocator, .{ .binding = 1, .buffer = &buf_b });
    try entries.append(allocator, .{ .binding = 2, .buffer = &buf_c });

    var bind_group = webgpu.WebGpuBindGroup{ .allocator = allocator, .entries = entries };

    const matmul_shader_code =
        \\@group(0) @binding(0) var<storage, read> a: array<f32>;
        \\@group(0) @binding(1) var<storage, read> b: array<f32>;
        \\@group(0) @binding(2) var<storage, read_write> c: array<f32>;
        \\
        \\@compute @workgroup_size(1, 1, 1)
        \\fn main(@builtin(global_invocation_id) id: vec3<u32>) {
        \\    let row = id.y;
        \\    let col = id.x;
        \\    var sum: f32 = 0.0;
        \\    for (var k: u32 = 0; k < 2; k = k + 1) {
        \\        sum = sum + a[row * 2 + k] * b[k * 2 + col];
        \\    }
        \\    c[row * 2 + col] = sum;
        \\}
    ;

    var shader_mod = webgpu.WebGpuShaderModule{
        .allocator = allocator,
        .wgsl_code = try allocator.dupe(u8, matmul_shader_code),
    };
    defer shader_mod.deinit();

    var pipeline = webgpu.WebGpuComputePipeline{
        .allocator = allocator,
        .entry_point = try allocator.dupe(u8, "main"),
        .shader = &shader_mod,
    };
    defer pipeline.deinit();

    // Dispatch 2x2 workgroup grid: (x=2, y=2, z=1)
    try webgpu.executeCompute(&store, &pipeline, &bind_group, 2, 2, 1);

    // Verify that compiled SPIR-V 1.5 bytecode was preserved and not silently discarded
    try std.testing.expect(shader_mod.spirv_bytecode.len >= 20);
    const magic = std.mem.readInt(u32, shader_mod.spirv_bytecode[0..4], .little);
    try std.testing.expectEqual(webgpu.SpirvCompiler.SPIRV_MAGIC, magic);

    // Verify matrix multiplication result:
    // C[0,0] = 1*5 + 2*7 = 19
    // C[0,1] = 1*6 + 2*8 = 22
    // C[1,0] = 3*5 + 4*7 = 43
    // C[1,1] = 3*6 + 4*8 = 50
    const c00: f32 = @bitCast(std.mem.readInt(u32, guest_mem[32..36], .little));
    const c01: f32 = @bitCast(std.mem.readInt(u32, guest_mem[36..40], .little));
    const c10: f32 = @bitCast(std.mem.readInt(u32, guest_mem[40..44], .little));
    const c11: f32 = @bitCast(std.mem.readInt(u32, guest_mem[44..48], .little));

    try std.testing.expectEqual(@as(f32, 19.0), c00);
    try std.testing.expectEqual(@as(f32, 22.0), c01);
    try std.testing.expectEqual(@as(f32, 43.0), c10);
    try std.testing.expectEqual(@as(f32, 50.0), c11);

    // Test hardware GPU passthrough: execute live when a Vulkan GPU exists, else verify formal unavailable error
    var hw_pipeline = webgpu.WebGpuComputePipeline{
        .allocator = allocator,
        .entry_point = try allocator.dupe(u8, "main"),
        .shader = &shader_mod,
        .backend = .hardware_spirv_passthrough,
    };
    defer hw_pipeline.deinit();
    if (zygos.vulkan_compute.probeDevice().available) {
        @memset(guest_mem[32..48], 0);
        try webgpu.executeCompute(&store, &hw_pipeline, &bind_group, 2, 2, 1);
        const gpu_c00: f32 = @bitCast(std.mem.readInt(u32, guest_mem[32..36], .little));
        const gpu_c11: f32 = @bitCast(std.mem.readInt(u32, guest_mem[44..48], .little));
        try std.testing.expectEqual(@as(f32, 19.0), gpu_c00);
        try std.testing.expectEqual(@as(f32, 50.0), gpu_c11);
    } else {
        try std.testing.expectError(error.HardwareGpuPassthroughUnavailable, webgpu.executeCompute(&store, &hw_pipeline, &bind_group, 2, 2, 1));
    }
}

test "WGSL Parser & SPIR-V Compiler: Uniforms, If/Else, Bitwise/Mod Ops, Multi-Group" {
    const allocator = std.testing.allocator;
    const wgsl =
        \\struct Uniforms {
        \\    factor: u32,
        \\    bias: f32,
        \\}
        \\@group(0) @binding(0) var<uniform> u: Uniforms;
        \\@group(1) @binding(0) var<storage, read> src: array<u32>;
        \\@group(1) @binding(1) var<storage, read_write> dst: array<u32>;
        \\@compute @workgroup_size(8, 4, 2)
        \\fn main(@builtin(global_invocation_id) gid: vec3<u32>) {
        \\    let v = (src[gid.x] ^ 3u) | ((u.factor << 1u) & 15u);
        \\    if ((v % 2u) == 0u) {
        \\        dst[gid.x] = v >> 1u;
        \\    } else {
        \\        dst[gid.x] = v + 1u;
        \\    }
        \\}
    ;

    var parser = try webgpu.WgslParser.init(allocator, wgsl);
    var ast = try parser.parseModule();
    defer ast.deinit();

    try std.testing.expectEqual(@as(usize, 1), ast.structs.len);
    try std.testing.expectEqual(@as(usize, 3), ast.bindings.len);
    try std.testing.expectEqual(webgpu.ast.AddressSpace.uniform, ast.bindings[0].address_space);
    try std.testing.expectEqual(@as(u32, 8), ast.entry_point.workgroup_size[0]);
    try std.testing.expectEqual(@as(u32, 4), ast.entry_point.workgroup_size[1]);
    try std.testing.expectEqual(@as(u32, 2), ast.entry_point.workgroup_size[2]);

    var compiler = webgpu.SpirvCompiler.init(allocator);
    defer compiler.deinit();
    const spv = try compiler.compileWgsl(&ast);
    try std.testing.expect(spv.len >= 20);
    try std.testing.expectEqual(webgpu.SpirvCompiler.SPIRV_MAGIC, std.mem.readInt(u32, spv[0..4], .little));
}
