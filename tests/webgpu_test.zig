//! webgpu_test.zig - WASI-WebGPU Zero-Copy host & engine test suite.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const vm = zygos.vm;
const types = zygos.types;
const webgpu = zygos.webgpu;

const Dx12Path = enum {
    hardware,
    software_warp,
    cpu_host_fallback,
};

const Dx12ProbeResult = struct {
    path: Dx12Path,
    name_buf: [256]u8 = @splat(0),
    name_len: usize = 0,

    fn name(self: *const Dx12ProbeResult) []const u8 {
        if (self.name_len == 0) return "none";
        return self.name_buf[0..self.name_len];
    }
};

fn probeDx12AdapterPath(prefer_hardware: bool) Dx12ProbeResult {
    var result = Dx12ProbeResult{ .path = .cpu_host_fallback };
    if (comptime builtin.os.tag != .windows) return result;

    const k32 = struct {
        extern "kernel32" fn LoadLibraryA(lpLibFileName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
        extern "kernel32" fn FreeLibrary(hLibModule: *anyopaque) callconv(.winapi) i32;
        extern "kernel32" fn GetProcAddress(hModule: *anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
    };
    const GUID = extern struct { Data1: u32, Data2: u16, Data3: u16, Data4: [8]u8 };
    const ComObj = extern struct { vtbl: [*]*const anyopaque };
    const DXGI_ADAPTER_DESC1 = extern struct {
        Description: [128]u16 = @splat(0),
        VendorId: u32 = 0,
        DeviceId: u32 = 0,
        SubSysId: u32 = 0,
        Revision: u32 = 0,
        DedicatedVideoMemory: usize = 0,
        DedicatedSystemMemory: usize = 0,
        SharedSystemMemory: usize = 0,
        AdapterLuid: extern struct { LowPart: u32 = 0, HighPart: i32 = 0 } = .{},
        Flags: u32 = 0,
    };
    const release = struct {
        fn call(obj: *ComObj) void {
            const f: *const fn (*ComObj) callconv(.winapi) u32 = @ptrCast(@alignCast(obj.vtbl[2]));
            _ = f(obj);
        }
    }.call;

    const h_d3d12 = k32.LoadLibraryA("d3d12.dll") orelse return result;
    defer _ = k32.FreeLibrary(h_d3d12);
    const h_d3dc = k32.LoadLibraryA("d3dcompiler_47.dll") orelse return result;
    defer _ = k32.FreeLibrary(h_d3dc);
    const h_dxgi = k32.LoadLibraryA("dxgi.dll") orelse return result;
    defer _ = k32.FreeLibrary(h_dxgi);

    const create_fac_ptr = k32.GetProcAddress(h_dxgi, "CreateDXGIFactory1") orelse return result;
    const CreateFactoryFn = *const fn (*const GUID, *?*ComObj) callconv(.winapi) i32;
    const create_fac: CreateFactoryFn = @ptrCast(@alignCast(create_fac_ptr));
    const iid_factory1 = GUID{ .Data1 = 0x770aae78, .Data2 = 0xf26f, .Data3 = 0x4dba, .Data4 = .{ 0xa8, 0x29, 0x25, 0x3c, 0x83, 0xd1, 0xb3, 0x87 } };

    var fac_opt: ?*ComObj = null;
    if (create_fac(&iid_factory1, &fac_opt) < 0 or fac_opt == null) return result;
    const fac = fac_opt.?;
    defer release(fac);

    const EnumAdapters1Fn = *const fn (*ComObj, u32, *?*ComObj) callconv(.winapi) i32;
    const GetDesc1Fn = *const fn (*ComObj, *DXGI_ADAPTER_DESC1) callconv(.winapi) i32;
    const enum_fn: EnumAdapters1Fn = @ptrCast(@alignCast(fac.vtbl[12]));

    var best_is_hw = false;
    var best_vram: usize = 0;
    var found = false;
    const max_idx: u32 = if (prefer_hardware) 16 else 1;
    var idx: u32 = 0;
    while (idx < max_idx) : (idx += 1) {
        var adp_opt: ?*ComObj = null;
        if (enum_fn(fac, idx, &adp_opt) < 0 or adp_opt == null) break;
        const adp = adp_opt.?;
        defer release(adp);

        var desc: DXGI_ADAPTER_DESC1 = .{};
        const get_desc: GetDesc1Fn = @ptrCast(@alignCast(adp.vtbl[10]));
        if (get_desc(adp, &desc) < 0) continue;

        const is_sw = (desc.Flags & 2) != 0;
        const is_better = !found or
            (prefer_hardware and !is_sw and !best_is_hw) or
            (prefer_hardware and !is_sw and best_is_hw and desc.DedicatedVideoMemory > best_vram);
        if (is_better) {
            found = true;
            best_is_hw = !is_sw;
            best_vram = desc.DedicatedVideoMemory;
            result.path = if (is_sw) .software_warp else .hardware;
            var ulen: usize = 0;
            while (ulen < desc.Description.len and desc.Description[ulen] != 0) : (ulen += 1) {}
            if (ulen > 0) {
                if (std.unicode.utf16LeToUtf8(&result.name_buf, desc.Description[0..ulen])) |n| {
                    result.name_len = n;
                } else |_| {
                    result.name_len = 0;
                }
            }
        }
    }
    return result;
}

test "WebGPU Zero-Copy Host Functions: Full Compute Pipeline & Resource Borrow Safety" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var el = zygos.async_net.EventLoop.init(allocator);
    defer el.deinit();

    var fw = try zygos.async_net.Firewall.init(allocator, .{});
    defer fw.deinit();

    var ctx = zygos.preview2.Preview2Context.init(allocator, &el, &fw);
    defer ctx.deinit();

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    try ctx.registerImports(&store, &linker);

    const mem_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store.mems.append(allocator, mem_inst);
    const mem_data = store.mems.items[0].data;

    // Layout: [0..16] input A f32[4], [16..32] output B f32[4], [64..] WGSL shader, [512..] entry "main", [600..] bind entries
    const inputs = [_]f32{ 1.5, 2.5, 3.5, 4.5 };
    for (inputs, 0..) |v, i| {
        std.mem.writeInt(u32, mem_data[i * 4 ..][0..4], @bitCast(v), .little);
    }
    @memset(mem_data[16..32], 0);

    const shader_src =
        \\@group(0) @binding(0) var<storage, read> src: array<f32>;
        \\@group(0) @binding(1) var<storage, read_write> dst: array<f32>;
        \\
        \\@compute @workgroup_size(1, 1, 1)
        \\fn main(@builtin(global_invocation_id) id: vec3<u32>) {
        \\    let i = id.x;
        \\    dst[i] = src[i] * 3.0 + 1.0;
        \\}
    ;
    @memcpy(mem_data[64 .. 64 + shader_src.len], shader_src);
    @memcpy(mem_data[512 .. 512 + 4], "main");

    var res: [1]types.Value = undefined;
    try zygos.preview2.wgpuRequestAdapterHostFn(&ctx, allocator, &store, &.{}, &res);
    const adapter = res[0].i32;
    try std.testing.expect(adapter > 0);

    try zygos.preview2.wgpuRequestDeviceHostFn(&ctx, allocator, &store, &.{.{ .i32 = adapter }}, &res);
    const device = res[0].i32;
    try std.testing.expect(device > 0);

    // Passing adapter handle instead of device handle must fail safely
    try zygos.preview2.wgpuGetQueueHostFn(&ctx, allocator, &store, &.{.{ .i32 = adapter }}, &res);
    try std.testing.expectEqual(@as(i32, -1), res[0].i32);

    try zygos.preview2.wgpuGetQueueHostFn(&ctx, allocator, &store, &.{.{ .i32 = device }}, &res);
    const queue = res[0].i32;
    try std.testing.expect(queue > 0);

    // Negative buffer size must return -1 safely instead of panicking
    try zygos.preview2.wgpuCreateBufferHostFn(&ctx, allocator, &store, &.{ .{ .i32 = device }, .{ .i32 = 0 }, .{ .i32 = -4 }, .{ .i32 = 0 } }, &res);
    try std.testing.expectEqual(@as(i32, -1), res[0].i32);

    try zygos.preview2.wgpuCreateBufferHostFn(&ctx, allocator, &store, &.{ .{ .i32 = device }, .{ .i32 = 0 }, .{ .i32 = 16 }, .{ .i32 = 0 } }, &res);
    const buf_src = res[0].i32;
    try zygos.preview2.wgpuCreateBufferHostFn(&ctx, allocator, &store, &.{ .{ .i32 = device }, .{ .i32 = 16 }, .{ .i32 = 16 }, .{ .i32 = 0 } }, &res);
    const buf_dst = res[0].i32;

    std.mem.writeInt(u32, mem_data[600..604], 0, .little);
    std.mem.writeInt(i32, mem_data[604..608], buf_src, .little);
    std.mem.writeInt(u32, mem_data[608..612], 1, .little);
    std.mem.writeInt(i32, mem_data[612..616], buf_dst, .little);

    try zygos.preview2.wgpuCreateBindGroupHostFn(&ctx, allocator, &store, &.{ .{ .i32 = device }, .{ .i32 = 600 }, .{ .i32 = 2 }, .{ .i32 = 0 } }, &res);
    const bind_group = res[0].i32;
    try std.testing.expect(bind_group > 0);

    try zygos.preview2.wgpuCreateShaderModuleHostFn(&ctx, allocator, &store, &.{ .{ .i32 = device }, .{ .i32 = 64 }, .{ .i32 = @intCast(shader_src.len) } }, &res);
    const shader = res[0].i32;
    try std.testing.expect(shader > 0);

    try zygos.preview2.wgpuCreateComputePipelineHostFn(&ctx, allocator, &store, &.{ .{ .i32 = device }, .{ .i32 = shader }, .{ .i32 = 512 }, .{ .i32 = 4 } }, &res);
    const pipeline = res[0].i32;
    try std.testing.expect(pipeline > 0);

    try zygos.preview2.wgpuCreateCommandEncoderHostFn(&ctx, allocator, &store, &.{.{ .i32 = device }}, &res);
    const encoder = res[0].i32;

    try zygos.preview2.wgpuBeginComputePassHostFn(&ctx, allocator, &store, &.{.{ .i32 = encoder }}, &res);
    const pass = res[0].i32;

    try zygos.preview2.wgpuComputePassSetPipelineHostFn(&ctx, allocator, &store, &.{ .{ .i32 = pass }, .{ .i32 = pipeline } }, &res);
    try std.testing.expectEqual(@as(i32, 0), res[0].i32);

    try zygos.preview2.wgpuComputePassSetBindGroupHostFn(&ctx, allocator, &store, &.{ .{ .i32 = pass }, .{ .i32 = 0 }, .{ .i32 = bind_group } }, &res);
    try std.testing.expectEqual(@as(i32, 0), res[0].i32);

    try zygos.preview2.wgpuComputePassDispatchHostFn(&ctx, allocator, &store, &.{ .{ .i32 = pass }, .{ .i32 = 4 }, .{ .i32 = 1 }, .{ .i32 = 1 } }, &res);
    try std.testing.expectEqual(@as(i32, 0), res[0].i32);

    try zygos.preview2.wgpuComputePassEndHostFn(&ctx, allocator, &store, &.{.{ .i32 = pass }}, &res);
    try zygos.preview2.wgpuCommandEncoderFinishHostFn(&ctx, allocator, &store, &.{.{ .i32 = encoder }}, &res);
    const cmd_buf = res[0].i32;

    // Premature drop of shader/pipeline/bind_group before QueueSubmit must keep them alive via borrows
    ctx.resources.remove(shader);
    ctx.resources.remove(pipeline);
    ctx.resources.remove(bind_group);

    try zygos.preview2.wgpuQueueSubmitHostFn(&ctx, allocator, &store, &.{ .{ .i32 = queue }, .{ .i32 = cmd_buf } }, &res);
    try std.testing.expectEqual(@as(i32, 0), res[0].i32);

    for (inputs, 0..) |v, i| {
        const out_f: f32 = @bitCast(std.mem.readInt(u32, mem_data[16 + i * 4 ..][0..4], .little));
        try std.testing.expectApproxEqAbs(v * 3.0 + 1.0, out_f, 1e-5);
    }
}

test "WebGPU Bounds & Access Security: Reject Buffer Overflow & Read-Only Writes" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();
    const mem_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store.mems.append(allocator, mem_inst);

    var buf_ro = webgpu.WebGpuBuffer{ .allocator = allocator, .guest_addr = 0, .size = 4, .usage = 0 };
    var entries = std.ArrayListUnmanaged(webgpu.WebGpuBindGroupEntry).empty;
    defer entries.deinit(allocator);
    try entries.append(allocator, .{ .binding = 0, .buffer = &buf_ro });
    var group = webgpu.WebGpuBindGroup{ .allocator = allocator, .entries = entries };

    const ro_write_wgsl =
        \\@group(0) @binding(0) var<storage, read> a: array<f32>;
        \\@compute @workgroup_size(1, 1, 1)
        \\fn main(@builtin(global_invocation_id) id: vec3<u32>) {
        \\    a[0] = 42.0;
        \\}
    ;
    var shader = webgpu.WebGpuShaderModule{
        .allocator = allocator,
        .wgsl_code = try allocator.dupe(u8, ro_write_wgsl),
    };
    defer shader.deinit();
    var pipeline = webgpu.WebGpuComputePipeline{
        .allocator = allocator,
        .entry_point = try allocator.dupe(u8, "main"),
        .shader = &shader,
    };
    defer pipeline.deinit();

    try std.testing.expectError(error.ReadOnlyBufferWrite, webgpu.executeCompute(&store, &pipeline, &group, 1, 1, 1));
}

test "WasiWebGpuEngine: Real Buffer-Backed Dispatch & Invalid WGSL Error Propagation" {
    const allocator = std.testing.allocator;
    var engine = zygos.wasi.WasiWebGpuEngine.init(allocator, .vulkan);
    defer engine.deinit();

    const adapter = try engine.requestAdapter(.{});
    const device = try engine.requestDevice(adapter, .{});

    try std.testing.expectError(error.NoComputeEntryPointFound, engine.createShaderModule(device, "var x: f32;"));

    const wgsl =
        \\@group(0) @binding(0) var<storage, read> a: array<f32>;
        \\@group(0) @binding(1) var<storage, read> b: array<f32>;
        \\@group(0) @binding(2) var<storage, read_write> c: array<f32>;
        \\@compute @workgroup_size(4, 1, 1)
        \\fn add_vecs(@builtin(global_invocation_id) id: vec3<u32>) {
        \\    c[id.x] = a[id.x] + b[id.x];
        \\}
    ;
    const shader = try engine.createShaderModule(device, wgsl);
    const pipeline = try engine.createComputePipeline(device, shader, "add_vecs");

    const buf_a = try engine.createBuffer(device, &.{ 1.0, 2.0, 3.0, 4.0 });
    const buf_b = try engine.createBuffer(device, &.{ 10.0, 20.0, 30.0, 40.0 });
    const buf_c = try engine.createBuffer(device, &.{ 0.0, 0.0, 0.0, 0.0 });

    try engine.bindBuffer(0, buf_a);
    try engine.bindBuffer(1, buf_b);
    try engine.bindBuffer(2, buf_c);
    try engine.dispatchWorkgroupsAsync(pipeline, 1, 1, 1);

    var out: [4]f32 = undefined;
    _ = try engine.readBuffer(buf_c, &out);
    try std.testing.expectEqualSlices(f32, &.{ 11.0, 22.0, 33.0, 44.0 }, &out);
    if (zygos.vulkan_compute.probeDevice().available) {
        std.debug.print("\n[WebGPU-HW] Executed on physical GPU: {s} (dispatches={d})\n", .{
            engine.hardwareDeviceName(),
            engine.hw_gpu_dispatches.load(.acquire),
        });
        try std.testing.expect(engine.hw_gpu_dispatches.load(.acquire) >= 1);
    }
}

test "WasiWebGpuEngine: DirectX 12 Native Compute Shader Dispatch on Windows GPU" {
    const allocator = std.testing.allocator;
    const dx12_probe = probeDx12AdapterPath(false);
    var engine = zygos.wasi.WasiWebGpuEngine.init(allocator, .directx12);
    defer engine.deinit();

    const adapter = try engine.requestAdapter(.{});
    const device = try engine.requestDevice(adapter, .{ .backend = .directx12 });

    const wgsl =
        \\@group(0) @binding(0) var<storage, read> a: array<f32>;
        \\@group(0) @binding(1) var<storage, read> b: array<f32>;
        \\@group(0) @binding(2) var<storage, read_write> c: array<f32>;
        \\@compute @workgroup_size(4, 1, 1)
        \\fn dx_saxpy(@builtin(global_invocation_id) id: vec3<u32>) {
        \\    c[id.x] = a[id.x] * 2.0 + b[id.x];
        \\}
    ;
    const shader = try engine.createShaderModule(device, wgsl);
    const pipeline = try engine.createComputePipeline(device, shader, "dx_saxpy");

    const buf_a = try engine.createBuffer(device, &.{ 1.5, 2.5, 3.5, 4.5 });
    const buf_b = try engine.createBuffer(device, &.{ 10.0, 20.0, 30.0, 40.0 });
    const buf_c = try engine.createBuffer(device, &.{ 0.0, 0.0, 0.0, 0.0 });

    try engine.bindBuffer(0, buf_a);
    try engine.bindBuffer(1, buf_b);
    try engine.bindBuffer(2, buf_c);
    try engine.dispatchWorkgroupsAsync(pipeline, 1, 1, 1);

    var out: [4]f32 = undefined;
    _ = try engine.readBuffer(buf_c, &out);
    const dispatches = engine.hw_gpu_dispatches.load(.acquire);
    std.debug.print("\n[WebGPU-DX12-Compute] path={s} adapter={s} dispatches={d}\n", .{
        @tagName(dx12_probe.path),
        dx12_probe.name(),
        dispatches,
    });
    if (dx12_probe.path != .cpu_host_fallback) {
        try std.testing.expect(dispatches >= 1);
    } else {
        try std.testing.expectEqual(@as(usize, 0), dispatches);
    }
    try std.testing.expectEqualSlices(f32, &.{ 13.0, 25.0, 37.0, 49.0 }, &out);

    // Deterministic CPU software compute fallback verification (.null_backend)
    var sw_engine = zygos.wasi.WasiWebGpuEngine.init(allocator, .null_backend);
    defer sw_engine.deinit();
    const sw_adapter = try sw_engine.requestAdapter(.{});
    const sw_device = try sw_engine.requestDevice(sw_adapter, .{ .backend = .null_backend });
    const sw_shader = try sw_engine.createShaderModule(sw_device, wgsl);
    const sw_pipeline = try sw_engine.createComputePipeline(sw_device, sw_shader, "dx_saxpy");
    const sw_a = try sw_engine.createBuffer(sw_device, &.{ 1.5, 2.5, 3.5, 4.5 });
    const sw_b = try sw_engine.createBuffer(sw_device, &.{ 10.0, 20.0, 30.0, 40.0 });
    const sw_c = try sw_engine.createBuffer(sw_device, &.{ 0.0, 0.0, 0.0, 0.0 });
    try sw_engine.bindBuffer(0, sw_a);
    try sw_engine.bindBuffer(1, sw_b);
    try sw_engine.bindBuffer(2, sw_c);
    try sw_engine.dispatchWorkgroupsAsync(sw_pipeline, 1, 1, 1);

    var sw_out: [4]f32 = undefined;
    _ = try sw_engine.readBuffer(sw_c, &sw_out);
    std.debug.print("[WebGPU-DX12-Compute] path=cpu_software_fallback dispatches={d}\n", .{
        sw_engine.hw_gpu_dispatches.load(.acquire),
    });
    try std.testing.expectEqual(@as(usize, 0), sw_engine.hw_gpu_dispatches.load(.acquire));
    try std.testing.expectEqualSlices(f32, &.{ 13.0, 25.0, 37.0, 49.0 }, &sw_out);
}

test "WasiWebGpuEngine & Metal MSL: Shader Transpilation and Dispatch Parity" {
    const allocator = std.testing.allocator;
    const wgsl =
        \\@group(0) @binding(0) var<storage, read> a: array<f32>;
        \\@group(0) @binding(1) var<storage, read> b: array<f32>;
        \\@group(0) @binding(2) var<storage, read_write> c: array<f32>;
        \\@compute @workgroup_size(4, 1, 1)
        \\fn msl_saxpy(@builtin(global_invocation_id) id: vec3<u32>) {
        \\    c[id.x] = a[id.x] * 2.0 + b[id.x];
        \\}
    ;

    var parser = try webgpu.WgslParser.init(allocator, wgsl);
    var ast_mod = try parser.parseModule();
    defer ast_mod.deinit();

    const msl = try zygos.metal_compute.transpileWgslToMsl(allocator, &ast_mod);
    defer allocator.free(msl);
    try std.testing.expect(std.mem.indexOf(u8, msl, "#include <metal_stdlib>") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl, "kernel void msl_saxpy(") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl, "[[buffer(0)]]") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl, "[[thread_position_in_grid]]") != null);

    var engine = zygos.wasi.WasiWebGpuEngine.init(allocator, .metal);
    defer engine.deinit();
    const adapter = try engine.requestAdapter(.{});
    const device = try engine.requestDevice(adapter, .{ .backend = .metal });
    const shader = try engine.createShaderModule(device, wgsl);
    const pipeline = try engine.createComputePipeline(device, shader, "msl_saxpy");
    const buf_a = try engine.createBuffer(device, &.{ 1.5, 2.5, 3.5, 4.5 });
    const buf_b = try engine.createBuffer(device, &.{ 10.0, 20.0, 30.0, 40.0 });
    const buf_c = try engine.createBuffer(device, &.{ 0.0, 0.0, 0.0, 0.0 });
    try engine.bindBuffer(0, buf_a);
    try engine.bindBuffer(1, buf_b);
    try engine.bindBuffer(2, buf_c);
    try engine.dispatchWorkgroupsAsync(pipeline, 1, 1, 1);

    var out: [4]f32 = undefined;
    _ = try engine.readBuffer(buf_c, &out);
    try std.testing.expectEqualSlices(f32, &.{ 13.0, 25.0, 37.0, 49.0 }, &out);
}

test "WebGPU Async Queue & Multi-Binding Uniform/IfElse/BitOps/WorkgroupSize Shader" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var el = zygos.async_net.EventLoop.init(allocator);
    defer el.deinit();
    var fw = try zygos.async_net.Firewall.init(allocator, .{});
    defer fw.deinit();
    var ctx = zygos.preview2.Preview2Context.init(allocator, &el, &fw);
    defer ctx.deinit();

    var store = vm.Store.init(allocator);
    defer store.deinit();
    const mem_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store.mems.append(allocator, mem_inst);
    const mem = store.mems.items[0].data;

    // Group 0: binding 0 = a[4] (@0), binding 1 = b[4] (@16), binding 2 = uniform Params { scale: f32, mask: u32 } (@32)
    // Group 1: binding 0 = c[4] (@64), binding 1 = out[4] (@80)
    const a_vals = [_]f32{ 1.0, 2.0, 3.0, 4.0 };
    const b_vals = [_]f32{ 10.0, 20.0, 30.0, 40.0 };
    const c_vals = [_]f32{ 100.0, 200.0, 300.0, 400.0 };
    for (a_vals, 0..) |v, i| std.mem.writeInt(u32, mem[i * 4 ..][0..4], @bitCast(v), .little);
    for (b_vals, 0..) |v, i| std.mem.writeInt(u32, mem[16 + i * 4 ..][0..4], @bitCast(v), .little);
    std.mem.writeInt(u32, mem[32..36], @bitCast(@as(f32, 2.0)), .little); // Params.scale
    std.mem.writeInt(u32, mem[36..40], 1, .little); // Params.mask
    for (c_vals, 0..) |v, i| std.mem.writeInt(u32, mem[64 + i * 4 ..][0..4], @bitCast(v), .little);
    @memset(mem[80..96], 0);

    const shader_src =
        \\struct Params {
        \\    scale: f32,
        \\    mask: u32,
        \\}
        \\@group(0) @binding(0) var<storage, read> a: array<f32>;
        \\@group(0) @binding(1) var<storage, read> b: array<f32>;
        \\@group(0) @binding(2) var<uniform> params: Params;
        \\@group(1) @binding(0) var<storage, read> c: array<f32>;
        \\@group(1) @binding(1) var<storage, read_write> out: array<f32>;
        \\
        \\@compute @workgroup_size(2, 2, 1)
        \\fn main(@builtin(global_invocation_id) id: vec3<u32>) {
        \\    let idx = id.y * 2u + id.x;
        \\    if ((idx & params.mask) == 0u) {
        \\        out[idx] = (a[idx] + b[idx]) * params.scale;
        \\    } else {
        \\        let shifted = (idx << 1u) % 5u;
        \\        out[idx] = c[idx] + shifted;
        \\    }
        \\}
    ;
    @memcpy(mem[256 .. 256 + shader_src.len], shader_src);
    @memcpy(mem[1024..1028], "main");

    var res: [1]types.Value = undefined;
    try zygos.preview2.wgpuRequestAdapterHostFn(&ctx, allocator, &store, &.{}, &res);
    const adapter = res[0].i32;
    try zygos.preview2.wgpuRequestDeviceHostFn(&ctx, allocator, &store, &.{.{ .i32 = adapter }}, &res);
    const device = res[0].i32;
    try zygos.preview2.wgpuGetQueueHostFn(&ctx, allocator, &store, &.{.{ .i32 = device }}, &res);
    const queue = res[0].i32;

    try zygos.preview2.wgpuCreateBufferHostFn(&ctx, allocator, &store, &.{ .{ .i32 = device }, .{ .i32 = 0 }, .{ .i32 = 16 }, .{ .i32 = 0 } }, &res);
    const buf_a = res[0].i32;
    try zygos.preview2.wgpuCreateBufferHostFn(&ctx, allocator, &store, &.{ .{ .i32 = device }, .{ .i32 = 16 }, .{ .i32 = 16 }, .{ .i32 = 0 } }, &res);
    const buf_b = res[0].i32;
    try zygos.preview2.wgpuCreateBufferHostFn(&ctx, allocator, &store, &.{ .{ .i32 = device }, .{ .i32 = 32 }, .{ .i32 = 8 }, .{ .i32 = 0 } }, &res);
    const buf_u = res[0].i32;
    try zygos.preview2.wgpuCreateBufferHostFn(&ctx, allocator, &store, &.{ .{ .i32 = device }, .{ .i32 = 64 }, .{ .i32 = 16 }, .{ .i32 = 0 } }, &res);
    const buf_c = res[0].i32;
    try zygos.preview2.wgpuCreateBufferHostFn(&ctx, allocator, &store, &.{ .{ .i32 = device }, .{ .i32 = 80 }, .{ .i32 = 16 }, .{ .i32 = 0 } }, &res);
    const buf_out = res[0].i32;

    // Group 0 entries at guest offset 1200 (3 entries * 8 bytes)
    std.mem.writeInt(u32, mem[1200..1204], 0, .little);
    std.mem.writeInt(i32, mem[1204..1208], buf_a, .little);
    std.mem.writeInt(u32, mem[1208..1212], 1, .little);
    std.mem.writeInt(i32, mem[1212..1216], buf_b, .little);
    std.mem.writeInt(u32, mem[1216..1220], 2, .little);
    std.mem.writeInt(i32, mem[1220..1224], buf_u, .little);
    try zygos.preview2.wgpuCreateBindGroupHostFn(&ctx, allocator, &store, &.{ .{ .i32 = device }, .{ .i32 = 1200 }, .{ .i32 = 3 }, .{ .i32 = 0 } }, &res);
    const bg0 = res[0].i32;

    // Group 1 entries at guest offset 1300 (2 entries * 8 bytes)
    std.mem.writeInt(u32, mem[1300..1304], 0, .little);
    std.mem.writeInt(i32, mem[1304..1308], buf_c, .little);
    std.mem.writeInt(u32, mem[1308..1312], 1, .little);
    std.mem.writeInt(i32, mem[1312..1316], buf_out, .little);
    try zygos.preview2.wgpuCreateBindGroupHostFn(&ctx, allocator, &store, &.{ .{ .i32 = device }, .{ .i32 = 1300 }, .{ .i32 = 2 }, .{ .i32 = 0 } }, &res);
    const bg1 = res[0].i32;

    try zygos.preview2.wgpuCreateShaderModuleHostFn(&ctx, allocator, &store, &.{ .{ .i32 = device }, .{ .i32 = 256 }, .{ .i32 = @intCast(shader_src.len) } }, &res);
    const shader = res[0].i32;
    try zygos.preview2.wgpuCreateComputePipelineHostFn(&ctx, allocator, &store, &.{ .{ .i32 = device }, .{ .i32 = shader }, .{ .i32 = 1024 }, .{ .i32 = 4 } }, &res);
    const pipeline = res[0].i32;

    try zygos.preview2.wgpuCreateCommandEncoderHostFn(&ctx, allocator, &store, &.{.{ .i32 = device }}, &res);
    const encoder = res[0].i32;
    try zygos.preview2.wgpuBeginComputePassHostFn(&ctx, allocator, &store, &.{.{ .i32 = encoder }}, &res);
    const pass = res[0].i32;
    try zygos.preview2.wgpuComputePassSetPipelineHostFn(&ctx, allocator, &store, &.{ .{ .i32 = pass }, .{ .i32 = pipeline } }, &res);
    try zygos.preview2.wgpuComputePassSetBindGroupHostFn(&ctx, allocator, &store, &.{ .{ .i32 = pass }, .{ .i32 = 0 }, .{ .i32 = bg0 } }, &res);
    try zygos.preview2.wgpuComputePassSetBindGroupHostFn(&ctx, allocator, &store, &.{ .{ .i32 = pass }, .{ .i32 = 1 }, .{ .i32 = bg1 } }, &res);
    try zygos.preview2.wgpuComputePassDispatchHostFn(&ctx, allocator, &store, &.{ .{ .i32 = pass }, .{ .i32 = 1 }, .{ .i32 = 1 }, .{ .i32 = 1 } }, &res);
    try zygos.preview2.wgpuComputePassEndHostFn(&ctx, allocator, &store, &.{.{ .i32 = pass }}, &res);
    try zygos.preview2.wgpuCommandEncoderFinishHostFn(&ctx, allocator, &store, &.{.{ .i32 = encoder }}, &res);
    const cmd_buf = res[0].i32;

    // Submit asynchronously and wait via submission handle
    try zygos.preview2.wgpuQueueSubmitAsyncHostFn(&ctx, allocator, &store, &.{ .{ .i32 = queue }, .{ .i32 = cmd_buf } }, &res);
    const sub_handle = res[0].i32;
    try std.testing.expect(sub_handle > 0);
    try zygos.preview2.wgpuQueuePollSubmissionHostFn(&ctx, allocator, &store, &.{.{ .i32 = sub_handle }}, &res);
    try std.testing.expect(res[0].i32 >= 0 and res[0].i32 <= 2);
    try zygos.preview2.wgpuQueueWaitSubmissionHostFn(&ctx, allocator, &store, &.{.{ .i32 = sub_handle }}, &res);
    try std.testing.expectEqual(@as(i32, 0), res[0].i32);

    // idx=0: (1+10)*2 = 22
    // idx=1: 200 + ((1<<1)%5) = 202
    // idx=2: (3+30)*2 = 66
    // idx=3: 400 + ((3<<1)%5) = 401
    const expected = [_]f32{ 22.0, 202.0, 66.0, 401.0 };
    for (expected, 0..) |exp, i| {
        const got: f32 = @bitCast(std.mem.readInt(u32, mem[80 + i * 4 ..][0..4], .little));
        try std.testing.expectApproxEqAbs(exp, got, 1e-5);
    }
}

test "WasiWebGpuEngine: Non-Blocking submitDispatchAsync, waitSubmission, and Uniform Write Guard" {
    const allocator = std.testing.allocator;
    var engine = zygos.wasi.WasiWebGpuEngine.init(allocator, .vulkan);
    defer engine.deinit();

    const adapter = try engine.requestAdapter(.{});
    const device = try engine.requestDevice(adapter, .{});

    const wgsl =
        \\@group(0) @binding(0) var<storage, read> a: array<f32>;
        \\@group(0) @binding(1) var<uniform> u: f32;
        \\@group(1) @binding(0) var<storage, read_write> out: array<f32>;
        \\@compute @workgroup_size(4, 1, 1)
        \\fn main(@builtin(global_invocation_id) id: vec3<u32>) {
        \\    if ((id.x % 2u) == 0u) {
        \\        out[id.x] = a[id.x] * u;
        \\    } else {
        \\        out[id.x] = a[id.x] + u;
        \\    }
        \\}
    ;
    const shader = try engine.createShaderModule(device, wgsl);
    const pipeline = try engine.createComputePipeline(device, shader, "main");

    const buf_a = try engine.createBuffer(device, &.{ 2.0, 3.0, 4.0, 5.0 });
    const buf_u = try engine.createBuffer(device, &.{10.0});
    const buf_out = try engine.createBuffer(device, &.{ 0.0, 0.0, 0.0, 0.0 });

    try engine.bindBufferAt(0, 0, buf_a);
    try engine.bindBufferAt(0, 1, buf_u);
    try engine.bindBufferAt(1, 0, buf_out);

    const sub_id = try engine.submitDispatchAsync(pipeline, 1, 1, 1);
    const st = try engine.pollSubmission(sub_id);
    try std.testing.expect(st == .pending or st == .running or st == .completed);
    try engine.waitSubmission(sub_id);
    try std.testing.expectEqual(zygos.wasi.WasiWebGpuEngine.SubmissionStatus.completed, try engine.pollSubmission(sub_id));

    var out: [4]f32 = undefined;
    _ = try engine.readBuffer(buf_out, &out);
    try std.testing.expectEqualSlices(f32, &.{ 20.0, 13.0, 40.0, 15.0 }, &out);

    // Uniform buffer must reject writes
    const bad_wgsl =
        \\@group(0) @binding(0) var<uniform> u: array<f32>;
        \\@compute @workgroup_size(1, 1, 1)
        \\fn main(@builtin(global_invocation_id) id: vec3<u32>) {
        \\    u[0] = 1.0;
        \\}
    ;
    const bad_shader = try engine.createShaderModule(device, bad_wgsl);
    const bad_pipe = try engine.createComputePipeline(device, bad_shader, "main");
    try engine.bindBufferAt(0, 0, buf_u);
    const bad_sub = try engine.submitDispatchAsync(bad_pipe, 1, 1, 1);
    try std.testing.expectError(error.ReadOnlyBufferWrite, engine.waitSubmission(bad_sub));
}

test "WasiWebGpuEngine: Unified Persistent GPU Cache Parity (DX12 & Metal)" {
    const allocator = std.testing.allocator;

    if (builtin.os.tag != .windows) {
        try std.testing.expectError(error.Dx12Unavailable, zygos.dx12_cache.PersistentDx12Runner.init(allocator));
    }
    if (builtin.os.tag != .macos) {
        try std.testing.expectError(error.MetalUnavailable, zygos.metal_compute.PersistentMetalRunner.init(allocator));
    }

    var dx_eng = zygos.wasi.WasiWebGpuEngine.init(allocator, .directx12);
    defer dx_eng.deinit();
    const adp = try dx_eng.requestAdapter(.{});
    const dev = try dx_eng.requestDevice(adp, .{});
    const wgsl =
        \\@group(0) @binding(0) var<storage, read> a: array<f32>;
        \\@group(0) @binding(1) var<storage, read_write> out: array<f32>;
        \\@compute @workgroup_size(4, 1, 1)
        \\fn main(@builtin(global_invocation_id) id: vec3<u32>) {
        \\    out[id.x] = a[id.x] * 3.0;
        \\}
    ;
    const sh = try dx_eng.createShaderModule(dev, wgsl);
    const pipe = try dx_eng.createComputePipeline(dev, sh, "main");
    const ba = try dx_eng.createBuffer(dev, &.{ 1.0, 2.0, 3.0, 4.0 });
    const bo = try dx_eng.createBuffer(dev, &.{ 0.0, 0.0, 0.0, 0.0 });
    try dx_eng.bindBufferAt(0, 0, ba);
    try dx_eng.bindBufferAt(0, 1, bo);

    const s1 = try dx_eng.submitDispatchAsync(pipe, 1, 1, 1);
    try dx_eng.waitSubmission(s1);
    const s2 = try dx_eng.submitDispatchAsync(pipe, 1, 1, 1);
    try dx_eng.waitSubmission(s2);

    var out: [4]f32 = undefined;
    _ = try dx_eng.readBuffer(bo, &out);
    try std.testing.expectEqualSlices(f32, &.{ 3.0, 6.0, 9.0, 12.0 }, &out);

    const stats = dx_eng.gpuCacheStats();
    if (builtin.os.tag == .windows and dx_eng.hw_gpu_dispatches.load(.acquire) == 2) {
        try std.testing.expectEqual(@as(usize, 1), stats.misses);
        try std.testing.expectEqual(@as(usize, 1), stats.hits);
    }
}

test "WasiWebGpuEngine: Real Vulkan Graphics RenderPipeline, RenderPass Draw & RGBA8 Readback" {
    const allocator = std.testing.allocator;
    const gfx_wgsl =
        \\@vertex
        \\fn vs_main(@builtin(vertex_index) idx: u32) -> @builtin(position) vec4<f32> {
        \\    var pos = array<vec2<f32>, 3>(
        \\        vec2<f32>(0.0, -0.5),
        \\        vec2<f32>(-0.5, 0.5),
        \\        vec2<f32>(0.5, 0.5)
        \\    );
        \\    return vec4<f32>(pos[idx], 0.0, 1.0);
        \\}
        \\@fragment
        \\fn fs_main() -> @location(0) vec4<f32> {
        \\    return vec4<f32>(1.0, 0.25, 0.5, 1.0);
        \\}
    ;

    const width: u32 = 64;
    const height: u32 = 64;
    var pixels: [width * height * 4]u8 = undefined;

    // 1. Hardware Vulkan render pass (falls back to deterministic rasterizer if headless)
    {
        var engine = zygos.wasi.WasiWebGpuEngine.init(allocator, .vulkan);
        defer engine.deinit();

        const adapter = try engine.requestAdapter(.{});
        const device = try engine.requestDevice(adapter, .{});
        const shader = try engine.createShaderModule(device, gfx_wgsl);
        const tex = try engine.createTexture(device, .{ .width = width, .height = height, .format = .rgba8_unorm });
        const pipe = try engine.createRenderPipeline(device, .{
            .vertex_shader_id = shader,
            .vertex_entry_point = "vs_main",
            .fragment_shader_id = shader,
            .fragment_entry_point = "fs_main",
        });

        const pass = try engine.beginRenderPass(device, .{
            .color_texture_id = tex,
            .clear_color = .{ 0.0, 0.0, 0.0, 1.0 },
        });
        try engine.renderPassSetPipeline(pass, pipe);
        try engine.renderPassDraw(pass, 3, 1, 0, 0);
        try engine.endRenderPass(pass);

        const n_bytes = try engine.readTexturePixels(tex, &pixels);
        try std.testing.expectEqual(pixels.len, n_bytes);

        // Corner pixel (0, 0) outside triangle must match clear color (0, 0, 0, 255)
        try std.testing.expectEqual(@as(u8, 0), pixels[0]);
        try std.testing.expectEqual(@as(u8, 0), pixels[1]);
        try std.testing.expectEqual(@as(u8, 0), pixels[2]);
        try std.testing.expectEqual(@as(u8, 255), pixels[3]);

        // Center pixel (32, 32) inside triangle must match fragment color (255, ~64, ~128, 255)
        const center_off = (32 * width + 32) * 4;
        try std.testing.expectEqual(@as(u8, 255), pixels[center_off + 0]);
        try std.testing.expect(pixels[center_off + 1] >= 63 and pixels[center_off + 1] <= 64);
        try std.testing.expect(pixels[center_off + 2] >= 127 and pixels[center_off + 2] <= 128);
        try std.testing.expectEqual(@as(u8, 255), pixels[center_off + 3]);

        if (zygos.vulkan_compute.probeDevice().available) {
            std.debug.print(
                "\n[WebGPU-Gfx-HW] RenderPass RGBA8 64x64 center=({d},{d},{d},{d}) hw_renders={d}\n",
                .{
                    pixels[center_off + 0],
                    pixels[center_off + 1],
                    pixels[center_off + 2],
                    pixels[center_off + 3],
                    engine.graphics.hw_render_dispatches,
                },
            );
            try std.testing.expect(engine.graphics.hw_render_dispatches >= 1);
        }
    }

    // 2. Deterministic software rasterizer fallback verification (.null_backend)
    {
        var sw_engine = zygos.wasi.WasiWebGpuEngine.init(allocator, .null_backend);
        defer sw_engine.deinit();

        const adapter = try sw_engine.requestAdapter(.{});
        const device = try sw_engine.requestDevice(adapter, .{ .backend = .null_backend });
        const shader = try sw_engine.createShaderModule(device, gfx_wgsl);
        const tex = try sw_engine.createTexture(device, .{ .width = width, .height = height });
        const pipe = try sw_engine.createRenderPipeline(device, .{
            .vertex_shader_id = shader,
            .fragment_shader_id = shader,
        });
        const pass = try sw_engine.beginRenderPass(device, .{ .color_texture_id = tex });
        try sw_engine.renderPassSetPipeline(pass, pipe);
        try sw_engine.renderPassDraw(pass, 3, 1, 0, 0);
        try sw_engine.endRenderPass(pass);

        var sw_pixels: [width * height * 4]u8 = undefined;
        _ = try sw_engine.readTexturePixels(tex, &sw_pixels);
        try std.testing.expectEqual(@as(usize, 0), sw_engine.graphics.hw_render_dispatches);
        try std.testing.expectEqual(@as(u8, 0), sw_pixels[0]);
        const center_off = (32 * width + 32) * 4;
        try std.testing.expectEqual(@as(u8, 255), sw_pixels[center_off + 0]);
        try std.testing.expectEqual(@as(u8, 64), sw_pixels[center_off + 1]);
        try std.testing.expectEqual(@as(u8, 128), sw_pixels[center_off + 2]);
        try std.testing.expectEqual(@as(u8, 255), sw_pixels[center_off + 3]);
    }
}

test "WasiWebGpuEngine: Real DirectX 12 Graphics RenderPipeline, RenderPass Draw & RGBA8 Readback" {
    const allocator = std.testing.allocator;
    const dx12_probe = probeDx12AdapterPath(true);
    const gfx_wgsl =
        \\@vertex
        \\fn vs_main(@builtin(vertex_index) idx: u32) -> @builtin(position) vec4<f32> {
        \\    var pos = array<vec2<f32>, 3>(
        \\        vec2<f32>(0.0, -0.5),
        \\        vec2<f32>(-0.5, 0.5),
        \\        vec2<f32>(0.5, 0.5)
        \\    );
        \\    return vec4<f32>(pos[idx], 0.0, 1.0);
        \\}
        \\@fragment
        \\fn fs_main() -> @location(0) vec4<f32> {
        \\    return vec4<f32>(1.0, 0.25, 0.5, 1.0);
        \\}
    ;

    const width: u32 = 64;
    const height: u32 = 64;
    var pixels: [width * height * 4]u8 = undefined;

    var engine = zygos.wasi.WasiWebGpuEngine.init(allocator, .directx12);
    defer engine.deinit();

    const adapter = try engine.requestAdapter(.{});
    const device = try engine.requestDevice(adapter, .{ .backend = .directx12 });
    const shader = try engine.createShaderModule(device, gfx_wgsl);
    const tex = try engine.createTexture(device, .{ .width = width, .height = height, .format = .rgba8_unorm });
    const pipe = try engine.createRenderPipeline(device, .{
        .vertex_shader_id = shader,
        .vertex_entry_point = "vs_main",
        .fragment_shader_id = shader,
        .fragment_entry_point = "fs_main",
    });

    const pass = try engine.beginRenderPass(device, .{
        .color_texture_id = tex,
        .clear_color = .{ 0.0, 0.0, 0.0, 1.0 },
    });
    try engine.renderPassSetPipeline(pass, pipe);
    try engine.renderPassDraw(pass, 3, 1, 0, 0);
    try engine.endRenderPass(pass);

    const n_bytes = try engine.readTexturePixels(tex, &pixels);
    try std.testing.expectEqual(pixels.len, n_bytes);

    // Corner pixel (0, 0) outside triangle must match clear color (0, 0, 0, 255)
    try std.testing.expectEqual(@as(u8, 0), pixels[0]);
    try std.testing.expectEqual(@as(u8, 0), pixels[1]);
    try std.testing.expectEqual(@as(u8, 0), pixels[2]);
    try std.testing.expectEqual(@as(u8, 255), pixels[3]);

    // Center pixel (32, 32) inside triangle must match fragment color (255, ~64, ~128, 255)
    const center_off = (32 * width + 32) * 4;
    try std.testing.expectEqual(@as(u8, 255), pixels[center_off + 0]);
    try std.testing.expect(pixels[center_off + 1] >= 63 and pixels[center_off + 1] <= 64);
    try std.testing.expect(pixels[center_off + 2] >= 127 and pixels[center_off + 2] <= 128);
    try std.testing.expectEqual(@as(u8, 255), pixels[center_off + 3]);

    std.debug.print(
        "\n[WebGPU-DX12-Gfx] path={s} adapter={s} center=({d},{d},{d},{d}) hw_renders={d}\n",
        .{
            @tagName(dx12_probe.path),
            dx12_probe.name(),
            pixels[center_off + 0],
            pixels[center_off + 1],
            pixels[center_off + 2],
            pixels[center_off + 3],
            engine.graphics.hw_render_dispatches,
        },
    );
    if (dx12_probe.path != .cpu_host_fallback) {
        try std.testing.expect(engine.graphics.hw_render_dispatches >= 1);
    } else {
        try std.testing.expectEqual(@as(usize, 0), engine.graphics.hw_render_dispatches);
    }
}
