// WASI-NN execution context and snapshot types.
// Split from wasi_nn.zig: the parent file hit the 800-line ceiling when
// it received the load-time quantization wiring (item 526).
const std = @import("std");
const wasi_nn = @import("wasi_nn.zig");

const Tensor = wasi_nn.Tensor;
const TensorType = wasi_nn.TensorType;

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
