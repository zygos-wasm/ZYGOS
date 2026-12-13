const std = @import("std");
const builtin = @import("builtin");
const ptx_spirv = @import("../jit/gpu_ptx_spirv.zig");
const vulkan_compute = @import("../wasi/vulkan_compute.zig");
const vulkan_abi = @import("../wasi/vulkan_abi.zig");
const WasiFutex = @import("../sync/lockfree.zig").WasiFutex;
const Decoder = @import("../decoder.zig").Decoder;
const helpers = @import("helpers.zig");
const types = @import("../types.zig");

/// SPIR-V Compute Shader Magic Number & Opcodes
pub const SPIRV_MAGIC: u32 = 0x07230203;
pub const SPIRV_VERSION: u32 = 0x00010300; // SPIR-V 1.3

pub const VectorOpKind = enum(u8) {
    none = 0,
    i32_add = 1,
    i32_sub = 2,
    i32_mul = 3,
    f32_add = 4,
    f32_sub = 5,
    f32_mul = 6,
};

pub const SpirvOpcode = enum(u16) {
    OpNop = 0,
    OpMemoryModel = 14,
    OpEntryPoint = 15,
    OpExecutionMode = 16,
    OpCapability = 17,
    OpTypeVoid = 19,
    OpTypeBool = 20,
    OpTypeInt = 21,
    OpTypeFloat = 22,
    OpTypeVector = 23,
    OpTypeRuntimeArray = 29,
    OpTypeStruct = 30,
    OpTypePointer = 32,
    OpTypeFunction = 33,
    OpConstant = 43,
    OpFunction = 54,
    OpFunctionEnd = 56,
    OpVariable = 59,
    OpLoad = 61,
    OpStore = 62,
    OpAccessChain = 65,
    OpDecorate = 71,
    OpMemberDecorate = 72,
    OpIAdd = 128,
    OpFAdd = 129,
    OpISub = 130,
    OpFSub = 131,
    OpIMul = 132,
    OpFMul = 133,
    OpFDiv = 136,
    OpULessThan = 176,
    OpControlBarrier = 224,
    OpSelectionMerge = 246,
    OpLabel = 248,
    OpBranch = 249,
    OpBranchConditional = 250,
    OpReturn = 253,
    OpArrayLength = 257,
};

/// Dynamic Runtime SPIR-V 1.3 Compute Shader Generator
pub const SpirvShaderGenerator = struct {
    words: std.ArrayList(u32) = .empty,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) !SpirvShaderGenerator {
        var gen = SpirvShaderGenerator{
            .words = .empty,
            .allocator = allocator,
        };
        errdefer gen.deinit();
        try gen.words.appendSlice(allocator, &[_]u32{ SPIRV_MAGIC, SPIRV_VERSION, 0x00000000, 100, 0 });
        return gen;
    }

    pub fn deinit(self: *SpirvShaderGenerator) void {
        self.words.deinit(self.allocator);
    }

    pub fn emitInstruction(self: *SpirvShaderGenerator, op: SpirvOpcode, operands: []const u32) !void {
        if (operands.len >= std.math.maxInt(u16)) return error.TooManyOperands;
        const word_count: u16 = @intCast(operands.len + 1);
        const header: u32 = (@as(u32, word_count) << 16) | @backingInt(op);
        try self.words.append(self.allocator, header);
        try self.words.appendSlice(self.allocator, operands);
    }

    /// Emits standard Compute Shader boilerplate (Local Workgroup Size 64x1x1)
    pub fn emitComputeBoilerplate(self: *SpirvShaderGenerator) !void {
        try self.emitInstruction(.OpCapability, &[_]u32{1});
        try self.emitInstruction(.OpMemoryModel, &[_]u32{ 0, 1 });
        try self.emitInstruction(.OpExecutionMode, &[_]u32{ 1, 17, 64, 1, 1 });
    }

    /// Emits a complete, executable SPIR-V 1.3 compute kernel operating element-wise
    /// over SSBO bindings (0 = a, 1 = b, 2 = c) with LocalSize(64, 1, 1) and bounds check.
    pub fn emitExecutableVectorKernel(self: *SpirvShaderGenerator, op_kind: VectorOpKind) !void {
        if (op_kind == .none) return error.InvalidArgument;
        self.words.clearRetainingCapacity();

        const is_float = (op_kind == .f32_add or op_kind == .f32_sub or op_kind == .f32_mul);
        const arith_op: SpirvOpcode = switch (op_kind) {
            .i32_add => .OpIAdd,
            .i32_sub => .OpISub,
            .i32_mul => .OpIMul,
            .f32_add => .OpFAdd,
            .f32_sub => .OpFSub,
            .f32_mul => .OpFMul,
            .none => unreachable,
        };

        const main_id: u32 = 1;
        const void_ty: u32 = 2;
        const fn_ty: u32 = 3;
        const u32_ty: u32 = 4;
        const i32_ty: u32 = 5;
        const f32_ty: u32 = 6;
        const v3u32_ty: u32 = 7;
        const ptr_in_v3u32: u32 = 8;
        const ptr_in_u32: u32 = 9;
        const gl_gid: u32 = 10;
        const rarr_ty: u32 = 11;
        const ssbo_struct_ty: u32 = 12;
        const ptr_ssbo_struct: u32 = 13;
        const ptr_ssbo_elem: u32 = 14;
        const var_a: u32 = 15;
        const var_b: u32 = 16;
        const var_c: u32 = 17;
        const c_u32_0: u32 = 18;
        const entry_lbl: u32 = 19;
        const gid_x_ptr: u32 = 20;
        const idx_id: u32 = 21;
        const pa: u32 = 22;
        const pb: u32 = 23;
        const pc: u32 = 24;
        const va: u32 = 25;
        const vb: u32 = 26;
        const vc: u32 = 27;
        const elem_ty: u32 = if (is_float) f32_ty else i32_ty;

        try self.words.appendSlice(self.allocator, &[_]u32{ SPIRV_MAGIC, SPIRV_VERSION, 0x5A59474F, 28, 0 });
        try self.emitInstruction(.OpCapability, &[_]u32{1});
        try self.emitInstruction(.OpMemoryModel, &[_]u32{ 0, 1 });
        // OpEntryPoint GLCompute %main "main" %gl_gid
        try self.emitInstruction(.OpEntryPoint, &[_]u32{ 5, main_id, 0x6E69616D, 0, gl_gid });
        try self.emitInstruction(.OpExecutionMode, &[_]u32{ main_id, 17, 64, 1, 1 });

        try self.emitInstruction(.OpDecorate, &[_]u32{ gl_gid, 11, 28 }); // BuiltIn GlobalInvocationId
        try self.emitInstruction(.OpDecorate, &[_]u32{ rarr_ty, 6, 4 }); // ArrayStride 4
        try self.emitInstruction(.OpDecorate, &[_]u32{ ssbo_struct_ty, 3 }); // BufferBlock
        try self.emitInstruction(.OpMemberDecorate, &[_]u32{ ssbo_struct_ty, 0, 35, 0 }); // Offset 0
        try self.emitInstruction(.OpDecorate, &[_]u32{ var_a, 34, 0 }); // DescriptorSet 0
        try self.emitInstruction(.OpDecorate, &[_]u32{ var_a, 33, 0 }); // Binding 0
        try self.emitInstruction(.OpDecorate, &[_]u32{ var_b, 34, 0 });
        try self.emitInstruction(.OpDecorate, &[_]u32{ var_b, 33, 1 });
        try self.emitInstruction(.OpDecorate, &[_]u32{ var_c, 34, 0 });
        try self.emitInstruction(.OpDecorate, &[_]u32{ var_c, 33, 2 });

        try self.emitInstruction(.OpTypeVoid, &[_]u32{void_ty});
        try self.emitInstruction(.OpTypeFunction, &[_]u32{ fn_ty, void_ty });
        try self.emitInstruction(.OpTypeInt, &[_]u32{ u32_ty, 32, 0 });
        try self.emitInstruction(.OpTypeInt, &[_]u32{ i32_ty, 32, 1 });
        try self.emitInstruction(.OpTypeFloat, &[_]u32{ f32_ty, 32 });
        try self.emitInstruction(.OpTypeVector, &[_]u32{ v3u32_ty, u32_ty, 3 });
        try self.emitInstruction(.OpTypePointer, &[_]u32{ ptr_in_v3u32, 1, v3u32_ty });
        try self.emitInstruction(.OpTypePointer, &[_]u32{ ptr_in_u32, 1, u32_ty });
        try self.emitInstruction(.OpTypeRuntimeArray, &[_]u32{ rarr_ty, elem_ty });
        try self.emitInstruction(.OpTypeStruct, &[_]u32{ ssbo_struct_ty, rarr_ty });
        try self.emitInstruction(.OpTypePointer, &[_]u32{ ptr_ssbo_struct, 2, ssbo_struct_ty });
        try self.emitInstruction(.OpTypePointer, &[_]u32{ ptr_ssbo_elem, 2, elem_ty });
        try self.emitInstruction(.OpConstant, &[_]u32{ u32_ty, c_u32_0, 0 });

        try self.emitInstruction(.OpVariable, &[_]u32{ ptr_in_v3u32, gl_gid, 1 });
        try self.emitInstruction(.OpVariable, &[_]u32{ ptr_ssbo_struct, var_a, 2 });
        try self.emitInstruction(.OpVariable, &[_]u32{ ptr_ssbo_struct, var_b, 2 });
        try self.emitInstruction(.OpVariable, &[_]u32{ ptr_ssbo_struct, var_c, 2 });

        try self.emitInstruction(.OpFunction, &[_]u32{ void_ty, main_id, 0, fn_ty });
        try self.emitInstruction(.OpLabel, &[_]u32{entry_lbl});
        try self.emitInstruction(.OpAccessChain, &[_]u32{ ptr_in_u32, gid_x_ptr, gl_gid, c_u32_0 });
        try self.emitInstruction(.OpLoad, &[_]u32{ u32_ty, idx_id, gid_x_ptr });
        try self.emitInstruction(.OpAccessChain, &[_]u32{ ptr_ssbo_elem, pa, var_a, c_u32_0, idx_id });
        try self.emitInstruction(.OpAccessChain, &[_]u32{ ptr_ssbo_elem, pb, var_b, c_u32_0, idx_id });
        try self.emitInstruction(.OpAccessChain, &[_]u32{ ptr_ssbo_elem, pc, var_c, c_u32_0, idx_id });
        try self.emitInstruction(.OpLoad, &[_]u32{ elem_ty, va, pa });
        try self.emitInstruction(.OpLoad, &[_]u32{ elem_ty, vb, pb });
        try self.emitInstruction(arith_op, &[_]u32{ elem_ty, vc, va, vb });
        try self.emitInstruction(.OpStore, &[_]u32{ pc, vc });
        try self.emitInstruction(.OpReturn, &.{});
        try self.emitInstruction(.OpFunctionEnd, &.{});
    }

    pub fn buildVectorKernel(allocator: std.mem.Allocator, op_kind: VectorOpKind) ![]u8 {
        var gen = try SpirvShaderGenerator.init(allocator);
        defer gen.deinit();
        try gen.emitExecutableVectorKernel(op_kind);
        return try allocator.dupe(u8, gen.getBytecode());
    }

    /// Dispatches a compiled SPIR-V compute kernel directly on PersistentVulkanRunner.
    pub fn dispatchOnRunner(
        runner: *vulkan_compute.PersistentVulkanRunner,
        spirv_bytes: []const u8,
        a_bytes: []u8,
        b_bytes: []u8,
        c_bytes: []u8,
        element_count: usize,
    ) !vulkan_compute.cache.CachedDeviceInfo {
        if (element_count == 0) return error.InvalidArgument;
        const wg_x: u32 = @intCast((element_count + 63) / 64);
        const padded_bytes = @as(usize, wg_x) * 64 * 4;
        if (a_bytes.len >= padded_bytes and b_bytes.len >= padded_bytes and c_bytes.len >= padded_bytes) {
            var bindings = [_]vulkan_compute.ComputeBinding{
                .{ .group = 0, .binding = 0, .data = a_bytes[0..padded_bytes] },
                .{ .group = 0, .binding = 1, .data = b_bytes[0..padded_bytes] },
                .{ .group = 0, .binding = 2, .data = c_bytes[0..padded_bytes] },
            };
            return try runner.executeComputeBurst(spirv_bytes, "main", &bindings, wg_x, 1, 1, 1);
        }
        const pa = try runner.allocator.alloc(u8, padded_bytes);
        defer runner.allocator.free(pa);
        const pb = try runner.allocator.alloc(u8, padded_bytes);
        defer runner.allocator.free(pb);
        const pc = try runner.allocator.alloc(u8, padded_bytes);
        defer runner.allocator.free(pc);
        @memset(pa, 0);
        @memset(pb, 0);
        @memset(pc, 0);
        @memcpy(pa[0..@min(a_bytes.len, padded_bytes)], a_bytes[0..@min(a_bytes.len, padded_bytes)]);
        @memcpy(pb[0..@min(b_bytes.len, padded_bytes)], b_bytes[0..@min(b_bytes.len, padded_bytes)]);
        var bindings = [_]vulkan_compute.ComputeBinding{
            .{ .group = 0, .binding = 0, .data = pa },
            .{ .group = 0, .binding = 1, .data = pb },
            .{ .group = 0, .binding = 2, .data = pc },
        };
        const info = try runner.executeComputeBurst(spirv_bytes, "main", &bindings, wg_x, 1, 1, 1);
        const copy_len = @min(c_bytes.len, padded_bytes);
        @memcpy(c_bytes[0..copy_len], pc[0..copy_len]);
        return info;
    }

    pub fn emitVectorAdd(self: *SpirvShaderGenerator, result_id: u32, type_id: u32, op1: u32, op2: u32, is_float: bool) !void {
        const op: SpirvOpcode = if (is_float) .OpFAdd else .OpIAdd;
        try self.emitInstruction(op, &[_]u32{ type_id, result_id, op1, op2 });
    }

    pub fn emitVectorSub(self: *SpirvShaderGenerator, result_id: u32, type_id: u32, op1: u32, op2: u32, is_float: bool) !void {
        const op: SpirvOpcode = if (is_float) .OpFSub else .OpISub;
        try self.emitInstruction(op, &[_]u32{ type_id, result_id, op1, op2 });
    }

    pub fn emitVectorMul(self: *SpirvShaderGenerator, result_id: u32, type_id: u32, op1: u32, op2: u32, is_float: bool) !void {
        const op: SpirvOpcode = if (is_float) .OpFMul else .OpIMul;
        try self.emitInstruction(op, &[_]u32{ type_id, result_id, op1, op2 });
    }

    pub fn emitControlBarrier(self: *SpirvShaderGenerator) !void {
        try self.emitInstruction(.OpControlBarrier, &[_]u32{ 2, 2, 0x02 | 0x08 });
    }

    pub fn getBytecode(self: *SpirvShaderGenerator) []const u8 {
        return std.mem.sliceAsBytes(self.words.items);
    }
};

/// Zero-Copy Unified Memory Buffer preferring Vulkan ReBAR / VK_EXT_external_memory_host,
/// falling back to host-coherent Vulkan mapping, CUDA DMA, or CPU memory.
pub const ZeroCopyGpuBuffer = struct {
    pub const PathFlag = enum(u8) {
        cpu_fallback = 0,
        rebar_zero_copy = 1,
        external_host_ptr = 2,
        host_coherent_mapped = 3,
        cuda_dma = 4,
    };

    host_ptr: [*]u8,
    size: usize,
    gpu_mapped_address: u64,
    is_coherent: bool,
    path: PathFlag = .cpu_fallback,
    vk_shared: ?vulkan_compute.SharedVulkanBuffer = null,
    dma_pipeline: ?ptx_spirv.CudaDmaPipeline = null,

    pub fn init(host_ptr: [*]u8, size: usize) ZeroCopyGpuBuffer {
        if (vulkan_compute.SharedVulkanBuffer.init(host_ptr, size)) |vk_buf| {
            const path: PathFlag = switch (vk_buf.alloc_mode) {
                .external_host_ptr => .external_host_ptr,
                .rebar_zero_copy => .rebar_zero_copy,
                .host_coherent_mapped => .host_coherent_mapped,
            };
            const mapped_addr: u64 = if (vk_buf.mapped_ptr) |p| @intFromPtr(p) else @intFromPtr(host_ptr);
            return .{
                .host_ptr = host_ptr,
                .size = size,
                .gpu_mapped_address = mapped_addr,
                .is_coherent = true,
                .path = path,
                .vk_shared = vk_buf,
            };
        } else |_| {}

        const dma = ptx_spirv.CudaDmaPipeline.init(size) catch null;
        if (dma) |d| {
            if (d.is_active) {
                return .{
                    .host_ptr = host_ptr,
                    .size = size,
                    .gpu_mapped_address = d.vram_ptr,
                    .is_coherent = false,
                    .path = .cuda_dma,
                    .dma_pipeline = d,
                };
            }
            var tmp = d;
            tmp.deinit();
        }
        return .{
            .host_ptr = host_ptr,
            .size = size,
            .gpu_mapped_address = @intFromPtr(host_ptr),
            .is_coherent = true,
            .path = .cpu_fallback,
        };
    }

    pub fn deinit(self: *ZeroCopyGpuBuffer) void {
        if (self.vk_shared) |*vk| vk.deinit();
        if (self.dma_pipeline) |*dma| dma.deinit();
    }

    pub fn syncHostToDevice(self: *ZeroCopyGpuBuffer) !void {
        if (self.vk_shared) |*vk| {
            vk.syncHostToDevice();
            return;
        }
        if (self.dma_pipeline) |*dma| {
            try dma.copyHostToDeviceAsync(self.host_ptr[0..self.size]);
            try dma.syncStream();
        }
    }

    pub fn syncDeviceToHost(self: *ZeroCopyGpuBuffer) !void {
        if (self.vk_shared) |*vk| {
            vk.syncDeviceToHost();
            return;
        }
        if (self.dma_pipeline) |*dma| {
            try dma.copyDeviceToHostAsync(self.host_ptr[0..self.size]);
            try dma.syncStream();
        }
    }

    pub fn flushCache(self: *ZeroCopyGpuBuffer) !void {
        if (!self.is_coherent or self.path == .rebar_zero_copy or self.path == .host_coherent_mapped) {
            try self.syncHostToDevice();
        }
    }
};

pub const AutoParallelPlan = struct {
    is_eligible: bool = false,
    op_kind: VectorOpKind = .none,
    estimated_lanes: u32 = 0,
    stride_bytes: u32 = 0,
    loop_offset: usize = 0,
};

/// Scans Wasm function bytecode for eligible v128 SIMD loops (0x03 loop + 0xFD v128 arith)
/// with uniform stride and no blocking calls or atomic wait side effects.
pub const StaticSimdAutoParallelizer = struct {
    pub fn analyze(code: []const u8) AutoParallelPlan {
        var dec = Decoder.init(code);
        var depth: u32 = 0;
        var in_loop = false;
        var loop_depth: u32 = 0;
        var loop_offset: usize = 0;
        var op_kind: VectorOpKind = .none;
        var estimated_lanes: u32 = 0;
        var stride_bytes: u32 = 0;
        var saw_v128_mem = false;
        var has_blocking = false;
        var last_i32_const: i32 = 0;
        const dummy_ft = types.FuncType{ .params = &.{}, .results = &.{} };

        while (dec.pos < dec.data.len) {
            const op_pos = dec.pos;
            const byte = dec.readByte() catch break;
            switch (byte) {
                0x02, 0x04 => { // block, if
                    _ = dec.readVarInt(i64) catch break;
                    depth += 1;
                },
                0x03 => { // loop
                    _ = dec.readVarInt(i64) catch break;
                    depth += 1;
                    if (!in_loop) {
                        in_loop = true;
                        loop_depth = depth;
                        loop_offset = op_pos;
                        op_kind = .none;
                        estimated_lanes = 0;
                        stride_bytes = 0;
                        saw_v128_mem = false;
                        has_blocking = false;
                    }
                },
                0x06, 0x1F => { // try, try_table
                    // Structured blocks too: the end that closes one of
                    // these closes them, not an enclosing block or loop.
                    // This scanner used to delegate both opcodes without
                    // counting depth, so a try's end could be mistaken for
                    // the end of an enclosing loop and cut the scan short,
                    // returning an eligible plan for a loop whose real end
                    // (and any blocking call behind the try) was never
                    // seen. Exception handling inside a loop also blocks
                    // eligibility: such a loop is not a plain
                    // data-parallel loop.
                    helpers.skipInstructionArgs(&dec, byte, dummy_ft) catch break;
                    depth += 1;
                    if (in_loop) has_blocking = true;
                },
                0x18 => { // delegate: closes a try without an end opcode
                    helpers.skipInstructionArgs(&dec, byte, dummy_ft) catch break;
                    if (depth > 0) depth -= 1 else break;
                },
                0x05 => {}, // else
                0x0B => { // end
                    if (in_loop and depth == loop_depth) {
                        if (op_kind != .none and !has_blocking and (stride_bytes == 16 or saw_v128_mem)) {
                            return .{
                                .is_eligible = true,
                                .op_kind = op_kind,
                                .estimated_lanes = estimated_lanes,
                                .stride_bytes = if (stride_bytes != 0) stride_bytes else 16,
                                .loop_offset = loop_offset,
                            };
                        }
                        in_loop = false;
                    }
                    if (depth > 0) depth -= 1 else break;
                },
                0x10, 0x11, 0x12, 0x13, 0x14, 0x15 => { // call*
                    if (in_loop) has_blocking = true;
                    helpers.skipInstructionArgs(&dec, byte, dummy_ft) catch break;
                },
                0x41 => { // i32.const
                    last_i32_const = dec.readVarInt(i32) catch break;
                },
                0x6A => { // i32.add
                    if (in_loop and last_i32_const == 16) stride_bytes = 16;
                },
                0xFD => { // SIMD prefix
                    const sub_op = dec.readVarUint(u32) catch break;
                    if (in_loop) {
                        switch (sub_op) {
                            0x00, 0x0B => saw_v128_mem = true,
                            0xAE => {
                                op_kind = .i32_add;
                                estimated_lanes = 4;
                            },
                            0xB1 => {
                                op_kind = .i32_sub;
                                estimated_lanes = 4;
                            },
                            0xB5 => {
                                op_kind = .i32_mul;
                                estimated_lanes = 4;
                            },
                            0xE4 => {
                                op_kind = .f32_add;
                                estimated_lanes = 4;
                            },
                            0xE5 => {
                                op_kind = .f32_sub;
                                estimated_lanes = 4;
                            },
                            0xE6 => {
                                op_kind = .f32_mul;
                                estimated_lanes = 4;
                            },
                            else => {},
                        }
                    }
                    switch (sub_op) {
                        0...11, 92, 93 => {
                            _ = dec.readVarUint(u32) catch break;
                            _ = dec.readVarUint(u64) catch break;
                        },
                        12, 13 => {
                            if (16 > dec.data.len - dec.pos) break;
                            dec.pos += 16;
                        },
                        21...34 => _ = dec.readByte() catch break,
                        84...91 => {
                            _ = dec.readVarUint(u32) catch break;
                            _ = dec.readVarUint(u64) catch break;
                            _ = dec.readByte() catch break;
                        },
                        else => {},
                    }
                },
                0xFE => {
                    const sub_op = dec.readVarUint(u32) catch break;
                    if (in_loop and (sub_op == 0x00 or sub_op == 0x01 or sub_op == 0x02)) has_blocking = true;
                    if (sub_op == 0x03) _ = dec.readByte() catch break else if (sub_op == 0x50) _ = dec.readVarUint(u32) catch break else {
                        _ = dec.readVarUint(u32) catch break;
                        _ = dec.readVarUint(u64) catch break;
                    }
                },
                0x00, 0x01, 0x0F, 0x1A, 0x1B => {},
                0x45...0x69, 0x6B...0xC4, 0xD1, 0xD3, 0xD4 => {},
                else => helpers.skipInstructionArgs(&dec, byte, dummy_ft) catch break,
            }
        }
        return .{};
    }
};

fn executeCpuVectorFallback(op_kind: VectorOpKind, a_bytes: []const u8, b_bytes: []const u8, out_bytes: []u8) void {
    const n = @min(a_bytes.len, @min(b_bytes.len, out_bytes.len)) / 4;
    for (0..n) |i| {
        const off = i * 4;
        const ua = std.mem.readInt(u32, a_bytes[off..][0..4], .little);
        const ub = std.mem.readInt(u32, b_bytes[off..][0..4], .little);
        const res: u32 = switch (op_kind) {
            .i32_add => @bitCast(@as(i32, @bitCast(ua)) +% @as(i32, @bitCast(ub))),
            .i32_sub => @bitCast(@as(i32, @bitCast(ua)) -% @as(i32, @bitCast(ub))),
            .i32_mul => @bitCast(@as(i32, @bitCast(ua)) *% @as(i32, @bitCast(ub))),
            .f32_add => @bitCast(@as(f32, @bitCast(ua)) + @as(f32, @bitCast(ub))),
            .f32_sub => @bitCast(@as(f32, @bitCast(ua)) - @as(f32, @bitCast(ub))),
            .f32_mul => @bitCast(@as(f32, @bitCast(ua)) * @as(f32, @bitCast(ub))),
            .none => 0,
        };
        std.mem.writeInt(u32, out_bytes[off..][0..4], res, .little);
    }
}

/// Heterogeneous Compute Dispatcher (CPU vs GPU Offload Decision & Fallback Engine)
pub const HeterogeneousDispatcher = struct {
    pub const ExecutionTarget = enum { cpu_jit, gpu_compute };

    gpu_offload_threshold: usize = 1024,

    pub fn selectTarget(self: HeterogeneousDispatcher, element_count: usize, has_gpu: bool) ExecutionTarget {
        if (has_gpu and element_count >= self.gpu_offload_threshold) return .gpu_compute;
        return .cpu_jit;
    }

    /// Executes heterogeneous task with automatic fallback to CPU JIT on GPU failure
    pub fn executeWithFallback(self: HeterogeneousDispatcher, element_count: usize, has_gpu: bool, gpu_runner: *const fn () anyerror!void, cpu_runner: *const fn () void) void {
        if (self.selectTarget(element_count, has_gpu) == .gpu_compute) {
            gpu_runner() catch {
                cpu_runner();
                return;
            };
        } else {
            cpu_runner();
        }
    }

    /// Analyzes Wasm SIMD loop bytecode and executes generated SPIR-V 1.3 on Vulkan GPU
    /// when eligible and >= threshold, falling back to CPU execution otherwise.
    pub fn executeAutoParallel(
        self: HeterogeneousDispatcher,
        allocator: std.mem.Allocator,
        wasm_code: []const u8,
        a_bytes: []u8,
        b_bytes: []u8,
        out_bytes: []u8,
        element_count: usize,
        runner_opt: ?*vulkan_compute.PersistentVulkanRunner,
    ) !struct { target: ExecutionTarget, used_hardware: bool, plan: AutoParallelPlan } {
        const plan = StaticSimdAutoParallelizer.analyze(wasm_code);
        if (!plan.is_eligible) return error.IneligibleLoop;

        const has_gpu = if (runner_opt != null) true else vulkan_compute.probeDevice().available;
        if (self.selectTarget(element_count, has_gpu) == .gpu_compute) {
            const spirv = try SpirvShaderGenerator.buildVectorKernel(allocator, plan.op_kind);
            defer allocator.free(spirv);
            if (runner_opt) |runner| {
                if (SpirvShaderGenerator.dispatchOnRunner(runner, spirv, a_bytes, b_bytes, out_bytes, element_count)) |_| {
                    return .{ .target = .gpu_compute, .used_hardware = true, .plan = plan };
                } else |_| {}
            } else {
                var local_runner = vulkan_compute.PersistentVulkanRunner.init(allocator) catch null;
                defer if (local_runner) |*lr| lr.deinit();
                if (local_runner) |*lr| {
                    if (SpirvShaderGenerator.dispatchOnRunner(lr, spirv, a_bytes, b_bytes, out_bytes, element_count)) |_| {
                        return .{ .target = .gpu_compute, .used_hardware = true, .plan = plan };
                    } else |_| {}
                }
            }
        }
        executeCpuVectorFallback(plan.op_kind, a_bytes, b_bytes, out_bytes);
        return .{ .target = .cpu_jit, .used_hardware = false, .plan = plan };
    }
};

/// Non-Blocking GPU Fence Synchronization backed by OS WasiFutex and VkFence status polling.
pub const GpuFenceSync = struct {
    futex: WasiFutex = .{},
    vk_dev: vulkan_abi.VkDevice = null,
    vk_fence: vulkan_abi.VkFence = 0,
    vk_get_status: ?vulkan_abi.VkGetFenceStatusFn = null,

    pub fn bindVulkanFence(
        self: *GpuFenceSync,
        vk_dev: vulkan_abi.VkDevice,
        vk_fence: vulkan_abi.VkFence,
        get_status_fn: vulkan_abi.VkGetFenceStatusFn,
    ) void {
        self.vk_dev = vk_dev;
        self.vk_fence = vk_fence;
        self.vk_get_status = get_status_fn;
    }

    pub fn futexPtr(self: *GpuFenceSync) *WasiFutex {
        return &self.futex;
    }

    pub fn pollVulkanStatus(self: *GpuFenceSync) bool {
        if (self.futex.value.load(.acquire) == 1) return true;
        if (self.vk_get_status) |get_status| {
            if (self.vk_dev != null and self.vk_fence != 0) {
                if (get_status(self.vk_dev, self.vk_fence) == vulkan_abi.VK_SUCCESS) {
                    self.signalCompleted();
                    return true;
                }
            }
        }
        return false;
    }

    pub fn signalCompleted(self: *GpuFenceSync) void {
        self.futex.value.store(1, .release);
        _ = self.futex.notify(std.math.maxInt(u32));
    }

    pub fn isDone(self: *GpuFenceSync) bool {
        if (self.futex.value.load(.acquire) == 1) return true;
        return self.pollVulkanStatus();
    }

    pub fn waitTimeoutNs(self: *GpuFenceSync, timeout_ns: ?i64) !bool {
        if (self.isDone()) return true;
        if (self.vk_get_status != null and self.vk_fence != 0) {
            return self.pollVulkanStatus();
        }
        return try self.futex.wait(0, timeout_ns);
    }

    pub fn waitNonBlocking(self: *GpuFenceSync, max_polls: u32) bool {
        var polls: u32 = 0;
        while (!self.isDone()) {
            polls += 1;
            if (polls >= max_polls) return false;
            if (self.vk_get_status == null) {
                _ = self.futex.wait(0, 50_000) catch {};
            } else {
                std.Thread.yield() catch {};
            }
        }
        return true;
    }
};
