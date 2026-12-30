const std = @import("std");
const builtin = @import("builtin");
const vm = @import("../vm.zig");
const wasi_nn_accel = @import("../jit/wasi_nn_accel.zig");
const wasi_nn_partition = @import("../jit/wasi_nn_partition.zig");
const nn_backends = @import("nn_backends.zig");
const nn_context = @import("wasi_nn_context.zig");
const BlockingMutex = @import("../module.zig").BlockingMutex;
const WasiFutex = @import("../sync/lockfree.zig").WasiFutex;

// The base NN types live in wasi_nn_context.zig; these aliases keep
// the public names on this module unchanged.
pub const GraphEncoding = nn_context.GraphEncoding;
pub const ExecutionTarget = nn_context.ExecutionTarget;
pub const TensorType = nn_context.TensorType;
pub const TensorError = nn_context.TensorError;
pub const Tensor = nn_context.Tensor;
pub const Graph = nn_context.Graph;
pub const ExecutionContext = nn_context.ExecutionContext;
const InputSnapshot = nn_context.InputSnapshot;
const OutputResult = nn_context.OutputResult;

pub const ComputeTask = nn_context.ComputeTask;

pub const WasiNnEngine = struct {
    pub const ComputeTaskStatus = enum(u32) {
        pending = 0,
        running = 1,
        completed = 2,
        failed = 3,
    };
    const WORKER_COUNT: usize = 2;

    allocator: std.mem.Allocator,
    graphs: std.AutoHashMap(u32, Graph),
    contexts: std.AutoHashMap(u32, ExecutionContext),
    tasks: std.AutoHashMap(u64, *ComputeTask),
    task_queue: std.ArrayListUnmanaged(*ComputeTask) = .empty,
    workers: std.ArrayListUnmanaged(std.Thread) = .empty,
    next_graph_id: u32 = 1,
    next_ctx_id: u32 = 1,
    next_task_id: u64 = 1,
    mutex: BlockingMutex = .{},
    queue_mutex: BlockingMutex = .{},
    queue_futex: WasiFutex = .{},
    shutting_down: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    hw_gpu_dispatches: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    /// Opt-in switch for the row-partitioned CPU kernels and parallel
    /// input execution (item 529). Off by default; while off, compute
    /// takes the sequential kernels exactly as before.
    enable_partitioned_kernels: bool = false,
    /// Number of kernel calls routed to the partitioned kernels.
    partitioned_kernel_dispatches: std.atomic.Value(usize) = .init(0),
    /// Number of tasks whose inputs ran on two or more distinct
    /// threads under the switch.
    parallel_tensor_batches: std.atomic.Value(usize) = .init(0),
    backend_cache: nn_backends.NnBackendCache,

    pub fn backendCacheStats(self: *WasiNnEngine) nn_backends.NnBackendCache.CacheStats {
        return self.backend_cache.cacheStats();
    }

    fn lock(self: *WasiNnEngine) void {
        self.mutex.lock();
    }

    fn unlock(self: *WasiNnEngine) void {
        self.mutex.unlock();
    }

    pub fn init(allocator: std.mem.Allocator) WasiNnEngine {
        return .{
            .allocator = allocator,
            .graphs = std.AutoHashMap(u32, Graph).init(allocator),
            .contexts = std.AutoHashMap(u32, ExecutionContext).init(allocator),
            .tasks = std.AutoHashMap(u64, *ComputeTask).init(allocator),
            .backend_cache = nn_backends.NnBackendCache.init(allocator),
        };
    }

    pub fn deinit(self: *WasiNnEngine) void {
        self.shutting_down.store(true, .release);
        self.queue_mutex.lock();
        _ = self.queue_futex.value.fetchAdd(1, .acq_rel);
        _ = self.queue_futex.notify(std.math.maxInt(u32));
        self.queue_mutex.unlock();

        if (comptime !builtin.single_threaded) {
            for (self.workers.items) |w| {
                w.join();
            }
        }
        self.workers.deinit(self.allocator);

        self.lock();
        defer self.unlock();

        self.queue_mutex.lock();
        self.task_queue.deinit(self.allocator);
        self.queue_mutex.unlock();

        var t_it = self.tasks.valueIterator();
        while (t_it.next()) |t_ptr| {
            t_ptr.*.deinit();
            self.allocator.destroy(t_ptr.*);
        }
        self.tasks.deinit();

        var g_it = self.graphs.valueIterator();
        while (g_it.next()) |g| {
            self.allocator.free(g.model_bytes);
            if (g.quantized_weights) |qw| self.allocator.free(qw);
        }
        self.graphs.deinit();

        var c_it = self.contexts.valueIterator();
        while (c_it.next()) |c| {
            c.deinit();
        }
        self.contexts.deinit();
        self.backend_cache.deinit();
    }

    fn ensureWorkersStartedLocked(self: *WasiNnEngine) !void {
        if (comptime builtin.single_threaded) return;
        if (self.workers.items.len > 0 or self.shutting_down.load(.acquire)) return;
        var i: usize = 0;
        while (i < WORKER_COUNT) : (i += 1) {
            const th = try std.Thread.spawn(.{}, workerLoop, .{self});
            self.workers.append(self.allocator, th) catch |err| {
                self.shutting_down.store(true, .release);
                self.queue_mutex.lock();
                _ = self.queue_futex.value.fetchAdd(1, .acq_rel);
                _ = self.queue_futex.notify(std.math.maxInt(u32));
                self.queue_mutex.unlock();
                th.join();
                for (self.workers.items) |existing| existing.join();
                self.workers.deinit(self.allocator);
                self.workers = .empty;
                return err;
            };
        }
    }

    fn workerLoop(self: *WasiNnEngine) void {
        while (true) {
            var maybe_task: ?*ComputeTask = null;
            self.queue_mutex.lock();
            while (self.task_queue.items.len == 0 and !self.shutting_down.load(.acquire)) {
                const seq = self.queue_futex.value.load(.acquire);
                self.queue_mutex.unlock();
                _ = self.queue_futex.wait(seq, null) catch {};
                self.queue_mutex.lock();
            }
            if (self.task_queue.items.len > 0) {
                maybe_task = self.task_queue.orderedRemove(0);
            } else if (self.shutting_down.load(.acquire)) {
                self.queue_mutex.unlock();
                return;
            }
            self.queue_mutex.unlock();

            const task = maybe_task orelse continue;
            _ = task.status.value.cmpxchgStrong(
                @backingInt(ComputeTaskStatus.pending),
                @backingInt(ComputeTaskStatus.running),
                .acq_rel,
                .acquire,
            );

            self.executeTask(task) catch |err| {
                task.err = err;
                task.status.value.store(@backingInt(ComputeTaskStatus.failed), .release);
                _ = task.status.notify(std.math.maxInt(u32));
                continue;
            };

            task.status.value.store(@backingInt(ComputeTaskStatus.completed), .release);
            _ = task.status.notify(std.math.maxInt(u32));
        }
    }

    fn executeTask(self: *WasiNnEngine, task: *ComputeTask) !void {
        if (self.enable_partitioned_kernels and task.inputs.len >= 2) {
            try self.executeTaskParallelInputs(task);
        } else {
            for (task.inputs) |inp| {
                const res = try self.computeInput(task, inp);
                task.outputs.append(self.allocator, res) catch |err| {
                    self.freeOutputResult(res);
                    return err;
                };
            }
        }

        self.lock();
        defer self.unlock();
        if (self.contexts.getPtr(task.ctx_id)) |ctx| {
            for (task.outputs.items) |out| {
                if (ctx.outputs.fetchRemove(out.index)) |old| {
                    ExecutionContext.freeTensor(self.allocator, old.value);
                }
                try ctx.outputs.put(out.index, .{
                    .dimensions = out.dimensions,
                    .tensor_type = out.tensor_type,
                    .data = out.data,
                    .owns_data = true,
                });
            }
            task.outputs.clearRetainingCapacity();
        }
    }

    fn freeOutputResult(self: *WasiNnEngine, res: OutputResult) void {
        self.allocator.free(res.dimensions);
        self.allocator.free(res.data);
    }

    const InputOutcome = struct {
        result: ?OutputResult = null,
        err: ?anyerror = null,
    };

    const ParallelInputs = struct {
        engine: *WasiNnEngine,
        task: *ComputeTask,
        outcomes: []InputOutcome,
    };

    fn runParallelInput(ctx: ParallelInputs, index: usize) void {
        const inp = ctx.task.inputs[index];
        ctx.outcomes[index].result = ctx.engine.computeInput(ctx.task, inp) catch |err| {
            ctx.outcomes[index].err = err;
            return;
        };
    }

    /// Computes the inputs of one task concurrently on the dedicated
    /// executor of `wasi_nn_partition`. Each input writes only its own
    /// output buffers (see `computeInput`), so no two threads share a
    /// destination; the shared engine state a compute touches is the
    /// backend cache and the atomic counters, the same state concurrent
    /// tasks already share across the worker pool. Results are
    /// appended in input order after every thread has joined, and the
    /// first error in input order fails the task.
    fn executeTaskParallelInputs(self: *WasiNnEngine, task: *ComputeTask) !void {
        const count = task.inputs.len;
        const outcomes = try self.allocator.alloc(InputOutcome, count);
        defer self.allocator.free(outcomes);
        for (outcomes) |*o| o.* = .{};
        const thread_ids = try self.allocator.alloc(std.Thread.Id, count);
        defer self.allocator.free(thread_ids);

        const ctx = ParallelInputs{ .engine = self, .task = task, .outcomes = outcomes };
        wasi_nn_partition.runIndexParallel(ParallelInputs, runParallelInput, ctx, count, thread_ids);

        var distinct: usize = 0;
        for (thread_ids, 0..) |id, i| {
            var seen = false;
            for (thread_ids[0..i]) |prev| {
                if (prev == id) {
                    seen = true;
                    break;
                }
            }
            if (!seen) distinct += 1;
        }
        if (distinct >= 2) _ = self.parallel_tensor_batches.fetchAdd(1, .monotonic);

        for (outcomes) |o| {
            if (o.err) |err| {
                for (outcomes) |other| {
                    if (other.result) |res| self.freeOutputResult(res);
                }
                return err;
            }
        }
        var appended: usize = 0;
        errdefer {
            for (outcomes[appended..]) |o| {
                if (o.result) |res| self.freeOutputResult(res);
            }
        }
        for (outcomes) |o| {
            try task.outputs.append(self.allocator, o.result.?);
            appended += 1;
        }
    }

    /// Computes one input tensor of a task into a freshly allocated
    /// output result. This is the per-input body `executeTask` has
    /// always run; it stands alone so the parallel input path runs the
    /// identical body per input.
    fn computeInput(self: *WasiNnEngine, task: *ComputeTask, inp: InputSnapshot) !OutputResult {
        const elem_size = nn_context.tensorElementSize(inp.tensor_type);
        if (inp.data.len % elem_size != 0) return error.InvalidArgument;
        const count = inp.data.len / elem_size;

        const out_data = try self.allocator.alloc(u8, inp.data.len);
        errdefer self.allocator.free(out_data);
        const dims_copy = try self.allocator.dupe(u32, inp.dimensions);
        errdefer self.allocator.free(dims_copy);

        const out_f32 = try self.allocator.alloc(f32, count);
        defer self.allocator.free(out_f32);

        switch (inp.tensor_type) {
            .f32 => {
                const is_aligned = (@intFromPtr(inp.data.ptr) % @alignOf(f32)) == 0 and
                    comptime (builtin.cpu.arch.endian() == .little);
                if (is_aligned) {
                    const aligned_bytes: []align(@alignOf(f32)) const u8 = @alignCast(inp.data);
                    const in_f32_view = std.mem.bytesAsSlice(f32, aligned_bytes);
                    try self.runFloatCompute(inp.dimensions, in_f32_view, out_f32, task.model_bytes, task.encoding, task.target);
                } else {
                    const in_f32 = try self.allocator.alloc(f32, count);
                    defer self.allocator.free(in_f32);
                    for (in_f32, 0..) |*dst, i| {
                        dst.* = @bitCast(std.mem.readInt(u32, inp.data[i * 4 ..][0..4], .little));
                    }
                    try self.runFloatCompute(inp.dimensions, in_f32, out_f32, task.model_bytes, task.encoding, task.target);
                }
                for (out_f32, 0..) |src, i| {
                    std.mem.writeInt(u32, out_data[i * 4 ..][0..4], @bitCast(src), .little);
                }
            },
            .f16 => {
                const in_f32 = try self.allocator.alloc(f32, count);
                defer self.allocator.free(in_f32);
                for (in_f32, 0..) |*dst, i| {
                    const raw = std.mem.readInt(u16, inp.data[i * 2 ..][0..2], .little);
                    dst.* = @floatCast(@as(f16, @bitCast(raw)));
                }
                try self.runFloatCompute(inp.dimensions, in_f32, out_f32, task.model_bytes, task.encoding, task.target);
                for (out_f32, 0..) |src, i| {
                    const v16: f16 = @floatCast(src);
                    std.mem.writeInt(u16, out_data[i * 2 ..][0..2], @bitCast(v16), .little);
                }
            },
            .f64 => {
                const in_f32 = try self.allocator.alloc(f32, count);
                defer self.allocator.free(in_f32);
                for (in_f32, 0..) |*dst, i| {
                    const raw = std.mem.readInt(u64, inp.data[i * 8 ..][0..8], .little);
                    dst.* = @floatCast(@as(f64, @bitCast(raw)));
                }
                try self.runFloatCompute(inp.dimensions, in_f32, out_f32, task.model_bytes, task.encoding, task.target);
                for (out_f32, 0..) |src, i| {
                    const v64: f64 = @floatCast(src);
                    std.mem.writeInt(u64, out_data[i * 8 ..][0..8], @bitCast(v64), .little);
                }
            },
            .u8 => {
                const in_f32 = try self.allocator.alloc(f32, count);
                defer self.allocator.free(in_f32);
                for (in_f32, 0..) |*dst, i| {
                    dst.* = @as(f32, @floatFromInt(inp.data[i])) / 255.0;
                }
                try self.runFloatCompute(inp.dimensions, in_f32, out_f32, task.model_bytes, task.encoding, task.target);
                for (out_f32, 0..) |src, i| {
                    const clamped = std.math.clamp(src * 255.0, 0.0, 255.0);
                    out_data[i] = @intFromFloat(@round(clamped));
                }
            },
            .i8 => {
                const in_f32 = try self.allocator.alloc(f32, count);
                defer self.allocator.free(in_f32);
                for (in_f32, 0..) |*dst, i| {
                    const signed_val: i8 = @bitCast(inp.data[i]);
                    dst.* = @as(f32, @floatFromInt(signed_val)) / 128.0;
                }
                try self.runFloatCompute(inp.dimensions, in_f32, out_f32, task.model_bytes, task.encoding, task.target);
                for (out_f32, 0..) |src, i| {
                    const clamped = std.math.clamp(src * 128.0, -128.0, 127.0);
                    const signed_out: i8 = @intFromFloat(@round(clamped));
                    out_data[i] = @bitCast(signed_out);
                }
            },
            .i32 => {
                const in_f32 = try self.allocator.alloc(f32, count);
                defer self.allocator.free(in_f32);
                for (in_f32, 0..) |*dst, i| {
                    const raw = std.mem.readInt(i32, inp.data[i * 4 ..][0..4], .little);
                    dst.* = @as(f32, @floatFromInt(raw)) / 1000.0;
                }
                try self.runFloatCompute(inp.dimensions, in_f32, out_f32, task.model_bytes, task.encoding, task.target);
                for (out_f32, 0..) |src, i| {
                    const scaled = src * 1000.0;
                    const clamped = std.math.clamp(scaled, @as(f32, @floatFromInt(std.math.minInt(i32))), @as(f32, @floatFromInt(std.math.maxInt(i32))));
                    std.mem.writeInt(i32, out_data[i * 4 ..][0..4], @intFromFloat(@round(clamped)), .little);
                }
            },
            .i64 => {
                const in_f32 = try self.allocator.alloc(f32, count);
                defer self.allocator.free(in_f32);
                for (in_f32, 0..) |*dst, i| {
                    const raw = std.mem.readInt(i64, inp.data[i * 8 ..][0..8], .little);
                    dst.* = @as(f32, @floatFromInt(raw)) / 1000.0;
                }
                try self.runFloatCompute(inp.dimensions, in_f32, out_f32, task.model_bytes, task.encoding, task.target);
                for (out_f32, 0..) |src, i| {
                    const scaled: f64 = @as(f64, @floatCast(src)) * 1000.0;
                    const clamped = std.math.clamp(scaled, @as(f64, @floatFromInt(std.math.minInt(i64))), @as(f64, @floatFromInt(std.math.maxInt(i64))));
                    std.mem.writeInt(i64, out_data[i * 8 ..][0..8], @intFromFloat(@round(clamped)), .little);
                }
            },
        }

        return .{
            .index = inp.index,
            .dimensions = dims_copy,
            .tensor_type = inp.tensor_type,
            .data = out_data,
        };
    }

    /// Load WASI-NN graph model bytes with specified target backend.
    pub fn load(self: *WasiNnEngine, builder_bytes: []const u8, encoding: GraphEncoding, target: ExecutionTarget) !u32 {
        if (builder_bytes.len == 0) return error.InvalidEncoding;
        try nn_context.validateGraphConfig(encoding, target);

        self.lock();
        defer self.unlock();

        if (self.next_graph_id == std.math.maxInt(u32)) return error.TooManyGraphs;
        const id = self.next_graph_id;

        const bytes_copy = try self.allocator.dupe(u8, builder_bytes);
        errdefer self.allocator.free(bytes_copy);
        // Quantization trigger: the graph encoding (tflite quantizes at load).
        const quant = if (encoding == .tflite) nn_backends.quantizeGraphWeights(self.allocator, bytes_copy) else null;
        errdefer if (quant) |q| self.allocator.free(q.weights);
        try self.graphs.put(id, .{
            .id = id,
            .encoding = encoding,
            .target = target,
            .model_bytes = bytes_copy,
            .quantized_weights = if (quant) |q| q.weights else null,
            .quant_scale = if (quant) |q| q.scale else 0,
        });
        self.next_graph_id += 1;

        return id;
    }

    /// Initialize an execution context for an active graph.
    pub fn initExecutionContext(self: *WasiNnEngine, graph_id: u32) !u32 {
        self.lock();
        defer self.unlock();

        if (!self.graphs.contains(graph_id)) return error.GraphNotFound;
        if (self.next_ctx_id == std.math.maxInt(u32)) return error.TooManyContexts;

        const ctx_id = self.next_ctx_id;

        var ctx = ExecutionContext.init(self.allocator, ctx_id, graph_id);
        errdefer ctx.deinit();
        try self.contexts.put(ctx_id, ctx);
        self.next_ctx_id += 1;

        return ctx_id;
    }

    /// Copy guest tensor slice into owned host buffer to prevent UAF on guest memory.grow.
    pub fn setInput(self: *WasiNnEngine, ctx_id: u32, index: u32, dimensions: []const u32, tensor_type: TensorType, guest_slice: []const u8) !void {
        try nn_context.validateTensorDimensions(dimensions, tensor_type, guest_slice.len);

        self.lock();
        defer self.unlock();

        const ctx = self.contexts.getPtr(ctx_id) orelse return error.ContextNotFound;

        const dims_copy = try self.allocator.dupe(u32, dimensions);
        errdefer self.allocator.free(dims_copy);
        const data_copy = try self.allocator.dupe(u8, guest_slice);
        errdefer self.allocator.free(data_copy);

        if (ctx.inputs.fetchRemove(index)) |old| {
            ExecutionContext.freeTensor(self.allocator, old.value);
        }
        try ctx.inputs.put(index, .{
            .dimensions = dims_copy,
            .tensor_type = tensor_type,
            .data = data_copy,
            .owns_data = true,
        });
    }

    /// Zero-copy tensor input view directly over guest linear memory (`Store.mems`) when aligned.
    pub fn setInputFromGuestMemory(
        self: *WasiNnEngine,
        ctx_id: u32,
        index: u32,
        dimensions: []const u32,
        tensor_type: TensorType,
        store: *vm.Store,
        guest_ptr: u32,
        byte_len: usize,
    ) !void {
        if (store.mems.items.len == 0) return error.MemoryOutOfBounds;
        try nn_context.validateTensorDimensions(dimensions, tensor_type, byte_len);

        const mem = &store.mems.items[0];
        mem.shared_state.rwlock.lockShared();
        defer mem.shared_state.rwlock.unlockShared();

        const start: usize = guest_ptr;
        const end = std.math.add(usize, start, byte_len) catch return error.MemoryOutOfBounds;
        if (end > mem.data.len) return error.MemoryOutOfBounds;

        const guest_slice = mem.data[start..end];
        const req_align = nn_context.tensorElementSize(tensor_type);
        const is_aligned = (@intFromPtr(guest_slice.ptr) % req_align) == 0;

        self.lock();
        defer self.unlock();

        const ctx = self.contexts.getPtr(ctx_id) orelse return error.ContextNotFound;
        const dims_copy = try self.allocator.dupe(u32, dimensions);
        errdefer self.allocator.free(dims_copy);

        const data_slice: []u8 = if (is_aligned) guest_slice else try self.allocator.dupe(u8, guest_slice);
        errdefer if (!is_aligned) self.allocator.free(data_slice);

        if (ctx.inputs.fetchRemove(index)) |old| {
            ExecutionContext.freeTensor(self.allocator, old.value);
        }
        try ctx.inputs.put(index, .{
            .dimensions = dims_copy,
            .tensor_type = tensor_type,
            .data = data_slice,
            .owns_data = !is_aligned,
        });
    }

    /// Smallest row count routed to the partitioned kernels while the
    /// switch is on. The partition axis is the row count for both the
    /// fused GEMM (rows of the output) and softmax (rows of the
    /// tensor). Below the threshold the spawn cost of the dedicated
    /// executor outweighs the split; the value is a heuristic, not a
    /// measured optimum.
    const min_partition_rows: usize = 16;

    fn partitionedActive(self: *const WasiNnEngine, rows: usize) bool {
        return self.enable_partitioned_kernels and rows >= min_partition_rows;
    }

    fn partitionCount() usize {
        return std.Thread.getCpuCount() catch 4;
    }

    fn runFloatCompute(self: *WasiNnEngine, dimensions: []const u32, in_floats: []const f32, out_floats: []f32, model_bytes: []const u8, encoding: GraphEncoding, target: ExecutionTarget) !void {
        const count = in_floats.len;
        if (count == 0) return;

        if (self.backend_cache.runSerializedGraph(@backingInt(encoding), target != .cpu, model_bytes, dimensions, in_floats, out_floats) != null) {
            return;
        }

        if (model_bytes.len >= 16) {
            const weight_count = model_bytes.len / @sizeOf(f32);
            const weight_floats = try self.allocator.alloc(f32, weight_count);
            defer self.allocator.free(weight_floats);
            for (weight_floats, 0..) |*w, i| {
                const raw = std.mem.readInt(u32, model_bytes[i * 4 ..][0..4], .little);
                w.* = @bitCast(raw);
            }

            const k: usize = if (dimensions.len > 1) dimensions[1] else count;
            const m: usize = if (dimensions.len > 1) dimensions[0] else 1;
            const n: usize = if (k > 0 and weight_floats.len >= k) @min(weight_floats.len / k, k) else 1;
            const mk = std.math.mul(usize, m, k) catch return error.InvalidArgument;
            const kn = std.math.mul(usize, k, n) catch return error.InvalidArgument;
            const mn = std.math.mul(usize, m, n) catch return error.InvalidArgument;

            if (m > 0 and k > 0 and n > 0 and weight_floats.len >= kn and count >= mk and out_floats.len >= mn) {
                if (self.backend_cache.runGemmSiluAccelerated(@backingInt(target), m, n, k, in_floats[0..mk], weight_floats[0..kn], out_floats[0..mn])) |acc| {
                    if (acc == .cuda_ptx or acc == .vulkan_gpu) _ = self.hw_gpu_dispatches.fetchAdd(1, .release);
                    return;
                }
                if (self.partitionedActive(m)) {
                    _ = self.partitioned_kernel_dispatches.fetchAdd(1, .monotonic);
                    wasi_nn_partition.PartitionedTensorOps.fuseGemm(m, n, k, in_floats[0..mk], weight_floats[0..kn], null, .silu, out_floats[0..mn], partitionCount(), null);
                } else {
                    wasi_nn_accel.MultidimensionalTensorOps.fuseGemm(@intCast(m), @intCast(n), @intCast(k), in_floats[0..mk], weight_floats[0..kn], null, .silu, out_floats[0..mn]);
                }
                return;
            }
        }

        @memcpy(out_floats, in_floats);
        if (dimensions.len > 1 and dimensions[1] > 1) {
            const rows: usize = dimensions[0];
            const cols: usize = dimensions[1];
            const rc = std.math.mul(usize, rows, cols) catch return error.InvalidArgument;
            if (rows > 0 and rc <= out_floats.len) {
                if (self.partitionedActive(rows)) {
                    _ = self.partitioned_kernel_dispatches.fetchAdd(1, .monotonic);
                    wasi_nn_partition.PartitionedTensorOps.softmax(out_floats[0..rc], rows, cols, partitionCount(), null);
                } else {
                    wasi_nn_accel.MultidimensionalTensorOps.softmax(out_floats[0..rc], @intCast(rows), @intCast(cols));
                }
            }
        } else if (count > 1) {
            const count_u32 = std.math.cast(u32, count) orelse return error.InvalidArgument;
            wasi_nn_accel.MultidimensionalTensorOps.softmax(out_floats, 1, count_u32);
        }
    }

    /// Submit non-blocking inference task to background worker pool.
    pub fn submitComputeAsync(self: *WasiNnEngine, ctx_id: u32) !u64 {
        self.lock();
        defer self.unlock();

        const ctx = self.contexts.getPtr(ctx_id) orelse return error.ContextNotFound;
        const graph = self.graphs.get(ctx.graph_id) orelse return error.GraphNotFound;
        try nn_context.validateGraphConfig(graph.encoding, graph.target);
        if (ctx.inputs.count() == 0) return error.InvalidArgument;

        try self.ensureWorkersStartedLocked();

        const model_copy = try self.allocator.dupe(u8, graph.model_bytes);
        errdefer self.allocator.free(model_copy);

        const inputs = try self.allocator.alloc(InputSnapshot, ctx.inputs.count());
        var initialized: usize = 0;
        errdefer {
            for (inputs[0..initialized]) |inp| {
                self.allocator.free(inp.dimensions);
                if (inp.owns_data) {
                    self.allocator.free(@constCast(inp.data));
                }
            }
            self.allocator.free(inputs);
        }

        var in_it = ctx.inputs.iterator();
        while (in_it.next()) |entry| {
            const t = entry.value_ptr.*;
            const dims_copy = try self.allocator.dupe(u32, t.dimensions);
            errdefer self.allocator.free(dims_copy);
            const data_ref: []const u8 = if (t.owns_data) try self.allocator.dupe(u8, t.data) else t.data;
            inputs[initialized] = .{
                .index = entry.key_ptr.*,
                .dimensions = dims_copy,
                .tensor_type = t.tensor_type,
                .data = data_ref,
                .owns_data = t.owns_data,
            };
            initialized += 1;
        }

        const task = try self.allocator.create(ComputeTask);
        errdefer self.allocator.destroy(task);
        const task_id = self.next_task_id;
        self.next_task_id += 1;

        task.* = .{
            .id = task_id,
            .ctx_id = ctx_id,
            .encoding = graph.encoding,
            .target = graph.target,
            .model_bytes = model_copy,
            .inputs = inputs,
            .allocator = self.allocator,
        };

        try self.tasks.put(task_id, task);
        errdefer _ = self.tasks.remove(task_id);
        ctx.active_task_id = task_id;

        self.queue_mutex.lock();
        self.task_queue.append(self.allocator, task) catch |err| {
            self.queue_mutex.unlock();
            return err;
        };
        _ = self.queue_futex.value.fetchAdd(1, .acq_rel);
        _ = self.queue_futex.notify(1);
        self.queue_mutex.unlock();

        return task_id;
    }

    /// Non-blocking query of an async compute task's atomic status.
    pub fn pollComputeTask(self: *WasiNnEngine, task_id: u64) !ComputeTaskStatus {
        self.lock();
        defer self.unlock();
        const task = self.tasks.get(task_id) orelse return error.TaskNotFound;
        return @fromBackingInt(@intCast(task.status.value.load(.acquire)));
    }

    /// Block on futex until the async compute task reaches completed or failed state.
    pub fn awaitComputeTask(self: *WasiNnEngine, task_id: u64) !void {
        const task = blk: {
            self.lock();
            defer self.unlock();
            break :blk self.tasks.get(task_id) orelse return error.TaskNotFound;
        };

        while (true) {
            const cur = task.status.value.load(.acquire);
            if (cur == @backingInt(ComputeTaskStatus.completed)) return;
            if (cur == @backingInt(ComputeTaskStatus.failed)) {
                return task.err orelse error.RuntimeError;
            }
            _ = task.status.wait(cur, null) catch {};
        }
    }

    /// Asynchronous compute pipeline execution via background worker queue.
    pub fn computeAsync(self: *WasiNnEngine, ctx_id: u32) !void {
        const task_id = try self.submitComputeAsync(ctx_id);
        try self.awaitComputeTask(task_id);
    }

    /// Block until any active async task for the given execution context completes.
    pub fn awaitContext(self: *WasiNnEngine, ctx_id: u32) !void {
        var pending_task: ?u64 = null;
        {
            self.lock();
            defer self.unlock();
            const ctx = self.contexts.getPtr(ctx_id) orelse return error.ContextNotFound;
            pending_task = ctx.active_task_id;
        }
        if (pending_task) |tid| {
            try self.awaitComputeTask(tid);
        }
    }

    /// Copy output tensor from execution context to guest linear memory output buffer.
    pub fn getOutput(self: *WasiNnEngine, ctx_id: u32, index: u32, out_buffer: []u8) !usize {
        try self.awaitContext(ctx_id);

        self.lock();
        defer self.unlock();

        const ctx = self.contexts.getPtr(ctx_id) orelse return error.ContextNotFound;
        const out_tensor = ctx.outputs.get(index) orelse return error.OutputNotFound;

        const copy_len = @min(out_buffer.len, out_tensor.data.len);
        @memcpy(out_buffer[0..copy_len], out_tensor.data[0..copy_len]);

        return copy_len;
    }

    /// Read output tensor metadata (dimensions and type) for Preview 2 tensor retrieval.
    pub fn getOutputTensorInfo(self: *WasiNnEngine, ctx_id: u32, index: u32) !struct { dimensions: []const u32, tensor_type: TensorType, data_len: usize } {
        self.lock();
        defer self.unlock();
        const ctx = self.contexts.getPtr(ctx_id) orelse return error.ContextNotFound;
        const out_tensor = ctx.outputs.get(index) orelse return error.OutputNotFound;
        return .{
            .dimensions = out_tensor.dimensions,
            .tensor_type = out_tensor.tensor_type,
            .data_len = out_tensor.data.len,
        };
    }

    /// Remove a graph from the engine.
    pub fn unloadGraph(self: *WasiNnEngine, graph_id: u32) void {
        self.lock();
        defer self.unlock();
        if (self.graphs.fetchRemove(graph_id)) |kv| {
            self.allocator.free(kv.value.model_bytes);
            if (kv.value.quantized_weights) |qw| self.allocator.free(qw);
        }
    }

    /// Remove an execution context from the engine.
    pub fn destroyExecutionContext(self: *WasiNnEngine, ctx_id: u32) void {
        self.lock();
        defer self.unlock();
        if (self.contexts.fetchRemove(ctx_id)) |kv| {
            var c = kv.value;
            c.deinit();
        }
    }
};
