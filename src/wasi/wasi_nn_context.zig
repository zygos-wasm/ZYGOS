// WASI-NN base types, execution context and snapshot types.
// Split from wasi_nn.zig: the parent file hit the 800-line ceiling when
// it received the load-time quantization wiring (item 526), and the
// base types moved here when the partitioned-kernel wiring (item 529)
// needed the room in the parent file again.
const std = @import("std");
const wasi_nn = @import("wasi_nn.zig");
const WasiFutex = @import("../sync/lockfree.zig").WasiFutex;

pub const GraphEncoding = enum(u8) {
    openvino = 0,
    onnx = 1,
    tflite = 2,
    pytorch = 3,
};

/// WASI-NN execution target selector.
///
/// Primary execution attempts real GPU/accelerator paths first (`nn_backends.tryVulkanGemmSilu` on
/// physical Vulkan GPUs such as AMD Radeon RX 6800 XT / NVIDIA RTX, `Accelerate.framework` on macOS,
/// plus dynamic probes for TensorRT/CUDA, ONNX Runtime, OpenVINO, and CoreML), falling back to
/// `wasi_nn_accel.MultidimensionalTensorOps` CPU kernels only when native hardware is absent.
pub const ExecutionTarget = enum(u8) {
    cpu = 0,
    gpu = 1,
    tpu = 2,
    autodetect = 3,
    tensorrt = 4,
    coreml = 5,
};

pub const TensorType = enum(u8) {
    f16 = 0,
    f32 = 1,
    f64 = 2,
    u8 = 3,
    i32 = 4,
    i64 = 5,
    i8 = 6,
};

pub const TensorError = enum(u16) {
    success = 0,
    invalid_argument = 1,
    invalid_encoding = 2,
    busy = 3,
    runtime_error = 4,
    unsupported_execution_target = 5,
};

pub const Tensor = struct {
    dimensions: []const u32,
    tensor_type: TensorType,
    data: []u8,
    owns_data: bool = true,
};

pub const Graph = struct {
    id: u32,
    encoding: GraphEncoding,
    target: ExecutionTarget,
    model_bytes: []const u8,
    // Weights quantized to int8 at load (tflite graphs only, see `load`).
    quantized_weights: ?[]i8 = null,
    quant_scale: f32 = 0,
};

pub const ExecutionContext = struct {
    id: u32,
    graph_id: u32,
    inputs: std.AutoHashMap(u32, Tensor),
    outputs: std.AutoHashMap(u32, Tensor),
    active_task_id: ?u64 = null,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, id: u32, graph_id: u32) ExecutionContext {
        return .{
            .id = id,
            .graph_id = graph_id,
            .inputs = std.AutoHashMap(u32, Tensor).init(allocator),
            .outputs = std.AutoHashMap(u32, Tensor).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn freeTensor(allocator: std.mem.Allocator, t: Tensor) void {
        allocator.free(t.dimensions);
        if (t.owns_data) {
            allocator.free(t.data);
        }
    }

    pub fn deinit(self: *ExecutionContext) void {
        var in_it = self.inputs.valueIterator();
        while (in_it.next()) |t| {
            freeTensor(self.allocator, t.*);
        }
        self.inputs.deinit();

        var out_it = self.outputs.valueIterator();
        while (out_it.next()) |t| {
            freeTensor(self.allocator, t.*);
        }
        self.outputs.deinit();
    }
};

pub const InputSnapshot = struct {
    index: u32,
    dimensions: []u32,
    tensor_type: TensorType,
    data: []const u8,
    owns_data: bool,
};

pub const OutputResult = struct {
    index: u32,
    dimensions: []u32,
    tensor_type: TensorType,
    data: []u8,
};

pub const ComputeTask = struct {
    id: u64,
    ctx_id: u32,
    status: WasiFutex = .{ .value = std.atomic.Value(u32).init(@backingInt(wasi_nn.WasiNnEngine.ComputeTaskStatus.pending)) },
    err: ?anyerror = null,
    encoding: GraphEncoding = .onnx,
    target: ExecutionTarget = .cpu,
    model_bytes: []u8,
    inputs: []InputSnapshot,
    outputs: std.ArrayListUnmanaged(OutputResult) = .empty,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ComputeTask) void {
        self.allocator.free(self.model_bytes);
        for (self.inputs) |inp| {
            self.allocator.free(inp.dimensions);
            if (inp.owns_data) {
                self.allocator.free(@constCast(inp.data));
            }
        }
        self.allocator.free(self.inputs);
        for (self.outputs.items) |out| {
            self.allocator.free(out.dimensions);
            self.allocator.free(out.data);
        }
        self.outputs.deinit(self.allocator);
    }
};

pub fn tensorElementSize(tensor_type: TensorType) usize {
    return switch (tensor_type) {
        .u8, .i8 => 1,
        .f16 => 2,
        .f32, .i32 => 4,
        .f64, .i64 => 8,
    };
}

pub fn validateTensorDimensions(dimensions: []const u32, tensor_type: TensorType, byte_len: usize) !void {
    const elem_size = tensorElementSize(tensor_type);
    if (byte_len % elem_size != 0) return error.InvalidArgument;
    if (dimensions.len > 0) {
        var elems: usize = 1;
        for (dimensions) |d| {
            elems = std.math.mul(usize, elems, d) catch return error.InvalidArgument;
        }
        const required_bytes = std.math.mul(usize, elems, elem_size) catch return error.InvalidArgument;
        if (byte_len < required_bytes) return error.InvalidArgument;
    }
}

pub fn validateGraphConfig(encoding: GraphEncoding, target: ExecutionTarget) !void {
    _ = std.enums.fromInt(GraphEncoding, @backingInt(encoding)) orelse return error.InvalidEncoding;
    const t = std.enums.fromInt(ExecutionTarget, @backingInt(target)) orelse return error.UnsupportedExecutionTarget;
    switch (t) {
        .cpu, .gpu, .autodetect, .tensorrt, .coreml => {},
        .tpu => return error.UnsupportedExecutionTarget,
    }
}
