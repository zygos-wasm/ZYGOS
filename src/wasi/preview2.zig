//! preview2.zig - WASI Preview 2 Host Implementation Facade
const builtin = @import("builtin");
const std = @import("std");
const async_net = @import("async.zig");
const vm = @import("../vm.zig");
const types = @import("../types.zig");
const webgpu = @import("webgpu.zig");
const wasi_nn = @import("wasi_nn.zig");
const WasmError = @import("../errors.zig").WasmError;

pub const p2_types = @import("preview2/types.zig");
pub const p2_webgpu = @import("preview2/webgpu.zig");
pub const p2_sockets = @import("preview2/sockets.zig");
pub const p2_socket_migration = @import("preview2/socket_migration.zig");
pub const p2_terminal = @import("preview2/terminal.zig");
pub const p2_poll = @import("preview2/poll.zig");

// Re-export public types
pub const DestructorFn = p2_types.DestructorFn;
pub const ResourceEntry = p2_types.ResourceEntry;
pub const ResourceTable = p2_types.ResourceTable;
pub const AsyncChannel = p2_types.AsyncChannel;
pub const IpAddressList = p2_types.IpAddressList;
pub const HttpIncomingHandler = p2_types.HttpIncomingHandler;
pub const sanitizeAnsiEscapeSequences = p2_terminal.sanitizeAnsiEscapeSequences;

// Re-export WebGPU host functions
pub const wgpuRequestAdapterHostFn = p2_webgpu.wgpuRequestAdapterHostFn;
pub const wgpuRequestDeviceHostFn = p2_webgpu.wgpuRequestDeviceHostFn;
pub const wgpuGetQueueHostFn = p2_webgpu.wgpuGetQueueHostFn;
pub const wgpuCreateBufferHostFn = p2_webgpu.wgpuCreateBufferHostFn;
pub const wgpuCreateShaderModuleHostFn = p2_webgpu.wgpuCreateShaderModuleHostFn;
pub const wgpuCreateComputePipelineHostFn = p2_webgpu.wgpuCreateComputePipelineHostFn;
pub const wgpuCreateBindGroupHostFn = p2_webgpu.wgpuCreateBindGroupHostFn;
pub const wgpuCreateCommandEncoderHostFn = p2_webgpu.wgpuCreateCommandEncoderHostFn;
pub const wgpuBeginComputePassHostFn = p2_webgpu.wgpuBeginComputePassHostFn;
pub const wgpuComputePassSetPipelineHostFn = p2_webgpu.wgpuComputePassSetPipelineHostFn;
pub const wgpuComputePassSetBindGroupHostFn = p2_webgpu.wgpuComputePassSetBindGroupHostFn;
pub const wgpuComputePassDispatchHostFn = p2_webgpu.wgpuComputePassDispatchHostFn;
pub const wgpuComputePassEndHostFn = p2_webgpu.wgpuComputePassEndHostFn;
pub const wgpuCommandEncoderFinishHostFn = p2_webgpu.wgpuCommandEncoderFinishHostFn;
pub const wgpuQueueSubmitHostFn = p2_webgpu.wgpuQueueSubmitHostFn;
pub const wgpuQueueSubmitAsyncHostFn = p2_webgpu.wgpuQueueSubmitAsyncHostFn;
pub const wgpuQueuePollSubmissionHostFn = p2_webgpu.wgpuQueuePollSubmissionHostFn;
pub const wgpuQueueWaitSubmissionHostFn = p2_webgpu.wgpuQueueWaitSubmissionHostFn;

// Re-export Sockets host functions
pub const sockConnectHostFn = p2_sockets.sockConnectHostFn;
pub const sockReadHostFn = p2_sockets.sockReadHostFn;
pub const sockWriteHostFn = p2_sockets.sockWriteHostFn;
pub const sockCloseHostFn = p2_sockets.sockCloseHostFn;
pub const sockSetSockOptHostFn = p2_sockets.sockSetSockOptHostFn;
pub const sockGetSockOptHostFn = p2_sockets.sockGetSockOptHostFn;
pub const httpHandleHostFn = p2_sockets.httpHandleHostFn;
pub const httpIncomingHandleHostFn = p2_sockets.httpIncomingHandleHostFn;
pub const udpConnectHostFn = p2_sockets.udpConnectHostFn;
pub const udpSendToHostFn = p2_sockets.udpSendToHostFn;
pub const udpRecvFromHostFn = p2_sockets.udpRecvFromHostFn;
pub const dnsResolveHostFn = p2_sockets.dnsResolveHostFn;
pub const dnsResolveNextHostFn = p2_sockets.dnsResolveNextHostFn;
pub const configureClientCertHostFn = p2_sockets.configureClientCertHostFn;
pub const sockListenHostFn = p2_sockets.sockListenHostFn;
pub const sockAcceptHostFn = p2_sockets.sockAcceptHostFn;
pub const configureProxyHostFn = p2_sockets.configureProxyHostFn;

// Re-export Terminal CLI host functions
pub const wasiCliGetTerminalStdinHostFn = p2_terminal.wasiCliGetTerminalStdinHostFn;
pub const wasiCliGetTerminalStdoutHostFn = p2_terminal.wasiCliGetTerminalStdoutHostFn;
pub const wasiCliGetTerminalStderrHostFn = p2_terminal.wasiCliGetTerminalStderrHostFn;
pub const wasiCliTerminalInputReadHostFn = p2_terminal.wasiCliTerminalInputReadHostFn;
pub const wasiCliTerminalOutputWriteHostFn = p2_terminal.wasiCliTerminalOutputWriteHostFn;

// Re-export WASI I/O Poll host functions
pub const PollableResource = p2_poll.PollableResource;
pub const wasiIoPollReadyHostFn = p2_poll.wasiIoPollReadyHostFn;
pub const wasiIoPollBlockHostFn = p2_poll.wasiIoPollBlockHostFn;
pub const wasiIoPollHostFn = p2_poll.wasiIoPollHostFn;
pub const wasiIoPollDropHostFn = p2_poll.wasiIoPollDropHostFn;
pub const wasiSocketsSubscribeHostFn = p2_poll.wasiSocketsSubscribeHostFn;
pub const wasiClocksSubscribeDurationHostFn = p2_poll.wasiClocksSubscribeDurationHostFn;

pub const WasiNnGraphResource = struct {
    graph_id: u32,
};

pub const WasiNnContextResource = struct {
    ctx_id: u32,
};

pub const WasiNnTaskResource = struct {
    task_id: u64,
};

pub const WasiNnTensorResource = struct {
    allocator: std.mem.Allocator,
    dimensions: []u32,
    tensor_type: wasi_nn.TensorType,
    guest_ptr: u32,
    byte_len: usize,
    host_data: ?[]u8 = null,

    pub fn deinit(self: *WasiNnTensorResource) void {
        self.allocator.free(self.dimensions);
        if (self.host_data) |hd| self.allocator.free(hd);
    }
};

fn nnGraphDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const g = @as(*WasiNnGraphResource, @ptrCast(@alignCast(ptr)));
    allocator.destroy(g);
}

fn nnContextDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const c = @as(*WasiNnContextResource, @ptrCast(@alignCast(ptr)));
    allocator.destroy(c);
}

fn nnTaskDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const t = @as(*WasiNnTaskResource, @ptrCast(@alignCast(ptr)));
    allocator.destroy(t);
}

fn nnTensorDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const t = @as(*WasiNnTensorResource, @ptrCast(@alignCast(ptr)));
    t.deinit();
    allocator.destroy(t);
}

fn writeGuestBytesRaw(store: *vm.Store, address: i32, source: []const u8) !void {
    if (store.mems.items.len == 0 or address < 0) return error.MemoryOutOfBounds;
    const mem = &store.mems.items[0];
    mem.shared_state.rwlock.lockShared();
    defer mem.shared_state.rwlock.unlockShared();
    const uaddr: usize = @intCast(address);
    if (uaddr > mem.data.len or source.len > mem.data.len - uaddr) return error.MemoryOutOfBounds;
    @memcpy(mem.data[uaddr..][0..source.len], source);
}

pub fn nnGraphLoadHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const builder_ptr = args[0].i32;
    const builder_len = args[1].i32;
    if (builder_ptr < 0 or builder_len <= 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    const encoding_u8 = std.math.cast(u8, args[2].i32) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const target_u8 = std.math.cast(u8, args[3].i32) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const encoding = std.enums.fromInt(wasi_nn.GraphEncoding, encoding_u8) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const target = std.enums.fromInt(wasi_nn.ExecutionTarget, target_u8) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };

    const len_usize: usize = @intCast(builder_len);
    const bytes = self.allocator.alloc(u8, len_usize) catch return error.OutOfMemory;
    defer self.allocator.free(bytes);

    Preview2Context.readGuestMemory(store, builder_ptr, len_usize, bytes) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };

    const graph_id = self.nn_engine.load(bytes, encoding, target) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const res = self.allocator.create(WasiNnGraphResource) catch return error.OutOfMemory;
    res.* = .{ .graph_id = graph_id };
    const handle = self.resources.pushTyped(WasiNnGraphResource, res, nnGraphDestructor) catch {
        self.allocator.destroy(res);
        return error.OutOfMemory;
    };
    results[0] = .{ .i32 = handle };
}

pub fn nnGraphInitExecCtxHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const graph_res = self.resources.getTyped(args[0].i32, WasiNnGraphResource) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const ctx_id = self.nn_engine.initExecutionContext(graph_res.graph_id) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const res = self.allocator.create(WasiNnContextResource) catch return error.OutOfMemory;
    res.* = .{ .ctx_id = ctx_id };
    const handle = self.resources.pushTyped(WasiNnContextResource, res, nnContextDestructor) catch {
        self.allocator.destroy(res);
        return error.OutOfMemory;
    };
    results[0] = .{ .i32 = handle };
}

pub fn nnGraphDropHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    if (self.resources.getTyped(args[0].i32, WasiNnGraphResource)) |g| {
        self.nn_engine.unloadGraph(g.graph_id);
        self.resources.remove(args[0].i32);
        results[0] = .{ .i32 = 0 };
        return;
    }
    results[0] = .{ .i32 = -1 };
}

pub fn nnTensorNewHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const dims_ptr = args[0].i32;
    const dims_count = args[1].i32;
    const type_i32 = args[2].i32;
    const data_ptr = args[3].i32;
    const data_len = args[4].i32;

    if (dims_ptr < 0 or dims_count < 0 or dims_count > 16 or data_ptr < 0 or data_len < 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    const type_u8 = std.math.cast(u8, type_i32) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const tensor_type = std.enums.fromInt(wasi_nn.TensorType, type_u8) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };

    const count_usize: usize = @intCast(dims_count);
    const dims_bytes_len = count_usize * 4;
    const dims_raw = self.allocator.alloc(u8, dims_bytes_len) catch return error.OutOfMemory;
    defer self.allocator.free(dims_raw);
    if (dims_bytes_len > 0) {
        Preview2Context.readGuestMemory(store, dims_ptr, dims_bytes_len, dims_raw) catch {
            results[0] = .{ .i32 = -1 };
            return;
        };
    }

    const dims = self.allocator.alloc(u32, count_usize) catch return error.OutOfMemory;
    errdefer self.allocator.free(dims);
    for (dims, 0..) |*d, i| {
        d.* = std.mem.readInt(u32, dims_raw[i * 4 ..][0..4], .little);
    }

    const udata_ptr: u32 = @intCast(data_ptr);
    const udata_len: usize = @intCast(data_len);
    if (store.mems.items.len == 0) {
        self.allocator.free(dims);
        results[0] = .{ .i32 = -1 };
        return;
    }
    {
        const mem = &store.mems.items[0];
        mem.shared_state.rwlock.lockShared();
        defer mem.shared_state.rwlock.unlockShared();
        const end = std.math.add(usize, udata_ptr, udata_len) catch {
            self.allocator.free(dims);
            results[0] = .{ .i32 = -1 };
            return;
        };
        if (end > mem.data.len) {
            self.allocator.free(dims);
            results[0] = .{ .i32 = -1 };
            return;
        }
    }

    const tensor_res = self.allocator.create(WasiNnTensorResource) catch {
        self.allocator.free(dims);
        return error.OutOfMemory;
    };
    tensor_res.* = .{
        .allocator = self.allocator,
        .dimensions = dims,
        .tensor_type = tensor_type,
        .guest_ptr = udata_ptr,
        .byte_len = udata_len,
    };
    const handle = self.resources.pushTyped(WasiNnTensorResource, tensor_res, nnTensorDestructor) catch {
        tensor_res.deinit();
        self.allocator.destroy(tensor_res);
        return error.OutOfMemory;
    };
    results[0] = .{ .i32 = handle };
}

pub fn nnTensorDimensionsHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const tensor = self.resources.getTyped(args[0].i32, WasiNnTensorResource) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const out_ptr = args[1].i32;
    const out_cap = args[2].i32;
    if (out_ptr < 0 or out_cap < 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    const byte_need = tensor.dimensions.len * 4;
    if (@as(usize, @intCast(out_cap)) < byte_need) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    const tmp = self.allocator.alloc(u8, byte_need) catch return error.OutOfMemory;
    defer self.allocator.free(tmp);
    for (tensor.dimensions, 0..) |d, i| {
        std.mem.writeInt(u32, tmp[i * 4 ..][0..4], d, .little);
    }
    writeGuestBytesRaw(store, out_ptr, tmp) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = @intCast(tensor.dimensions.len) };
}

pub fn nnTensorDataTypeHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const tensor = self.resources.getTyped(args[0].i32, WasiNnTensorResource) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = @backingInt(tensor.tensor_type) };
}

pub fn nnTensorDataHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const tensor = self.resources.getTyped(args[0].i32, WasiNnTensorResource) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const out_ptr = args[1].i32;
    const out_cap = args[2].i32;
    if (out_ptr < 0 or out_cap < 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    const copy_len = @min(@as(usize, @intCast(out_cap)), tensor.byte_len);
    if (tensor.host_data) |hd| {
        writeGuestBytesRaw(store, out_ptr, hd[0..copy_len]) catch {
            results[0] = .{ .i32 = -1 };
            return;
        };
        results[0] = .{ .i32 = @intCast(copy_len) };
        return;
    }
    const tmp = self.allocator.alloc(u8, copy_len) catch return error.OutOfMemory;
    defer self.allocator.free(tmp);
    Preview2Context.readGuestMemory(store, @intCast(tensor.guest_ptr), copy_len, tmp) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    writeGuestBytesRaw(store, out_ptr, tmp) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = @intCast(copy_len) };
}

pub fn nnTensorDropHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    if (self.resources.getTyped(args[0].i32, WasiNnTensorResource) != null) {
        self.resources.remove(args[0].i32);
        results[0] = .{ .i32 = 0 };
        return;
    }
    results[0] = .{ .i32 = -1 };
}

pub fn nnInferenceSetInputHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const ctx_res = self.resources.getTyped(args[0].i32, WasiNnContextResource) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    if (args[1].i32 < 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    const index: u32 = @intCast(args[1].i32);
    const tensor = self.resources.getTyped(args[2].i32, WasiNnTensorResource) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };

    if (tensor.host_data) |hd| {
        self.nn_engine.setInput(ctx_res.ctx_id, index, tensor.dimensions, tensor.tensor_type, hd) catch {
            results[0] = .{ .i32 = -1 };
            return;
        };
    } else {
        self.nn_engine.setInputFromGuestMemory(
            ctx_res.ctx_id,
            index,
            tensor.dimensions,
            tensor.tensor_type,
            store,
            tensor.guest_ptr,
            tensor.byte_len,
        ) catch {
            results[0] = .{ .i32 = -1 };
            return;
        };
    }
    results[0] = .{ .i32 = 0 };
}

pub fn nnInferenceComputeHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const ctx_res = self.resources.getTyped(args[0].i32, WasiNnContextResource) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    self.nn_engine.computeAsync(ctx_res.ctx_id) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = 0 };
}

pub fn nnInferenceComputeAsyncHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const ctx_res = self.resources.getTyped(args[0].i32, WasiNnContextResource) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const task_id = self.nn_engine.submitComputeAsync(ctx_res.ctx_id) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const task_res = self.allocator.create(WasiNnTaskResource) catch return error.OutOfMemory;
    task_res.* = .{ .task_id = task_id };
    const handle = self.resources.pushTyped(WasiNnTaskResource, task_res, nnTaskDestructor) catch {
        self.allocator.destroy(task_res);
        return error.OutOfMemory;
    };
    results[0] = .{ .i32 = handle };
}

pub fn nnInferencePollComputeHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const task_res = self.resources.getTyped(args[0].i32, WasiNnTaskResource) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const st = self.nn_engine.pollComputeTask(task_res.task_id) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = @intCast(@backingInt(st)) };
}

pub fn nnInferenceAwaitComputeHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const task_handle = args[0].i32;
    const task_res = self.resources.getTyped(task_handle, WasiNnTaskResource) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    self.nn_engine.awaitComputeTask(task_res.task_id) catch {
        self.resources.remove(task_handle);
        results[0] = .{ .i32 = -1 };
        return;
    };
    self.resources.remove(task_handle);
    results[0] = .{ .i32 = 0 };
}

pub fn nnInferenceGetOutputHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const ctx_res = self.resources.getTyped(args[0].i32, WasiNnContextResource) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    if (args[1].i32 < 0 or args[2].i32 < 0 or args[3].i32 < 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    const index: u32 = @intCast(args[1].i32);
    const out_ptr: usize = @intCast(args[2].i32);
    const out_cap: usize = @intCast(args[3].i32);

    self.nn_engine.awaitContext(ctx_res.ctx_id) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };

    if (store.mems.items.len == 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    const mem = &store.mems.items[0];
    mem.shared_state.rwlock.lockShared();
    defer mem.shared_state.rwlock.unlockShared();

    const end = std.math.add(usize, out_ptr, out_cap) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    if (end > mem.data.len) {
        results[0] = .{ .i32 = -1 };
        return;
    }

    const copied = self.nn_engine.getOutput(ctx_res.ctx_id, index, mem.data[out_ptr..end]) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = @intCast(copied) };
}

pub fn nnInferenceDropCtxHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    if (self.resources.getTyped(args[0].i32, WasiNnContextResource)) |c| {
        self.nn_engine.destroyExecutionContext(c.ctx_id);
        self.resources.remove(args[0].i32);
        results[0] = .{ .i32 = 0 };
        return;
    }
    results[0] = .{ .i32 = -1 };
}

pub const WasiSocketCapabilities = struct {
    allow_tcp: bool = true,
    allow_udp: bool = true,
    allow_listen: bool = true,
    max_sockets: usize = 1024,
};

/// A connection that arrived by live migration and waits to be
/// claimed: when the guest connects to the recorded peer endpoint,
/// the connect returns this socket instead of a new connection (the
/// shape of socket activation).
pub const AdoptedSocket = struct {
    socket: *async_net.AsyncSocket,
    peer_ipv4: [4]u8,
    peer_port: u16,
};

pub const Preview2Context = struct {
    allocator: std.mem.Allocator,
    event_loop: *async_net.EventLoop,
    firewall: *async_net.Firewall,
    resources: ResourceTable,
    nn_engine: wasi_nn.WasiNnEngine,
    incoming_handler: ?*HttpIncomingHandler = null,
    client_cert_path: ?[]const u8 = null,
    client_key_path: ?[]const u8 = null,
    tenant_quota: ?*@import("../vm/tenant_quota.zig").TenantQuota = null,
    max_sockets: usize = 1024,
    socket_caps: WasiSocketCapabilities = .{},
    capability_guard: ?@import("preview3/capability.zig").WasiCapabilityGuard = null,
    ebpf_offload_prog_fd: ?i32 = null,
    ebpf_verified_insns: usize = 0,
    /// Connections adopted by live migration, waiting for the guest's
    /// matching connect call. Owned by the context; unclaimed sockets
    /// are closed at deinit.
    adopted_sockets: std.ArrayList(AdoptedSocket) = .empty,

    pub fn init(allocator: std.mem.Allocator, el: *async_net.EventLoop, fw: *async_net.Firewall) Preview2Context {
        return .{
            .allocator = allocator,
            .event_loop = el,
            .firewall = fw,
            .resources = ResourceTable.init(allocator),
            .nn_engine = wasi_nn.WasiNnEngine.init(allocator),
            .incoming_handler = null,
            .client_cert_path = null,
            .client_key_path = null,
        };
    }

    pub fn deinit(self: *Preview2Context) void {
        for (self.adopted_sockets.items) |adopted| adopted.socket.deinit();
        self.adopted_sockets.deinit(self.allocator);
        self.nn_engine.deinit();
        self.resources.deinit();
        self.event_loop.reset();
        if (self.client_cert_path) |cert| {
            self.allocator.free(cert);
        }
        if (self.client_key_path) |key| {
            self.allocator.free(key);
        }
    }

    pub fn setTenantQuota(self: *Preview2Context, quota: ?*@import("../vm/tenant_quota.zig").TenantQuota) void {
        self.tenant_quota = quota;
    }

    pub fn setSocketCapabilities(self: *Preview2Context, caps: WasiSocketCapabilities) void {
        self.socket_caps = caps;
        self.max_sockets = caps.max_sockets;
    }

    pub fn setCapabilityGuard(self: *Preview2Context, guard: @import("preview3/capability.zig").WasiCapabilityGuard) void {
        self.capability_guard = guard;
    }

    pub fn offloadFirewallToKernel(self: *Preview2Context) !usize {
        const ebpf_bridge = @import("ebpf_bridge.zig");
        const ebpf = @import("../jit/ebpf_codegen.zig");
        var enc = try ebpf_bridge.compileFirewallToEbpf(self.allocator, self.firewall, .xdp);
        defer enc.deinit();
        try ebpf.EbpfVerifier.verifyProgram(enc.instructions.items);
        if (ebpf.KernelFirewallOffloader.loadProgramWithType(&enc, ebpf.BPF_PROG_TYPE_XDP)) |fd| {
            self.ebpf_offload_prog_fd = fd;
        } else |_| {}
        return enc.instructions.items.len;
    }

    pub fn cleanupOnTrap(self: *Preview2Context) void {
        self.resources.clearDynamicResources();
        self.event_loop.reset();
    }

    pub fn reserveSocketQuota(self: *Preview2Context) bool {
        const active = self.resources.countTyped(p2_sockets.SocketResource);
        const fw_limit = self.firewall.config.max_connections;
        if (fw_limit > 0 and active >= fw_limit) return false;
        if (self.max_sockets > 0 and active >= self.max_sockets) return false;
        if (self.tenant_quota) |tq| {
            if (!tq.reserveSocket()) return false;
        }
        return true;
    }

    pub fn setDynamicRateLimit(self: *Preview2Context, limit_events_per_sec: usize) void {
        self.event_loop.setRateLimitEventsPerSec(limit_events_per_sec);
    }

    pub fn readGuestMemory(store: *vm.Store, address: i32, length: usize, dest: []u8) !void {
        if (store.mems.items.len == 0) return error.MemoryOutOfBounds;
        const mem = &store.mems.items[0];
        mem.shared_state.rwlock.lockShared();
        defer mem.shared_state.rwlock.unlockShared();
        if (address < 0) return error.MemoryOutOfBounds;
        const uaddr: usize = @intCast(address);
        if (uaddr > mem.data.len or length > mem.data.len - uaddr or length > dest.len) {
            return error.MemoryOutOfBounds;
        }
        @memcpy(dest[0..length], mem.data[uaddr..][0..length]);
    }

    pub fn writeGuestMemory(store: *vm.Store, address: i32, length: usize, source: []const u8) !void {
        try @import("canonical_abi.zig").CanonicalAbi.canonLowerString(store, address, length, source);
    }

    pub fn readGuestString(store: *vm.Store, address: i32, buf: []u8) ![]const u8 {
        if (buf.len == 0) return error.NameTooLong;
        if (store.mems.items.len == 0) return error.MemoryOutOfBounds;
        const mem = &store.mems.items[0];
        mem.shared_state.rwlock.lockShared();
        defer mem.shared_state.rwlock.unlockShared();
        if (address < 0) return error.MemoryOutOfBounds;
        const uaddr: usize = @intCast(address);
        if (uaddr >= mem.data.len) return error.MemoryOutOfBounds;
        var len: usize = 0;
        const avail = mem.data.len - uaddr;
        const max_len = @min(buf.len - 1, avail);
        while (len < max_len and mem.data[uaddr + len] != 0) : (len += 1) {}
        if (len == max_len) {
            if (len < avail and mem.data[uaddr + len] == 0) {
                // NUL terminator found right at buf capacity boundary
            } else {
                return error.NameTooLong;
            }
        }
        @memcpy(buf[0..len], mem.data[uaddr..][0..len]);
        buf[len] = 0;
        return buf[0..len];
    }

    pub fn registerImports(self: *Preview2Context, store: *vm.Store, linker: anytype) !void {
        self.ebpf_verified_insns = self.offloadFirewallToKernel() catch 0;
        if (store.wasi_version == 1) {
            if (store.wasi_ctx) |ctx_ptr| {
                const WasiContext = @import("../wasi.zig").WasiContext;
                const ctx = @as(*WasiContext, @ptrCast(@alignCast(ctx_ptr)));
                ctx.event_loop = self.event_loop;
            }
        }
        // Networking APIs (WASI 0.2 Sockets)
        try linker.define("wasi:sockets/tcp", "connect", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} }, sockConnectHostFn, self) });
        try linker.define("wasi:sockets/tcp", "read", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{.i32} }, sockReadHostFn, self) });
        try linker.define("wasi:sockets/tcp", "write", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{.i32} }, sockWriteHostFn, self) });
        try linker.define("wasi:sockets/tcp", "close", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, sockCloseHostFn, self) });
        try linker.define("wasi:sockets/tcp", "set_sock_opt", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32, .i32, .i32 }, .results = &.{.i32} }, sockSetSockOptHostFn, self) });
        try linker.define("wasi:sockets/tcp", "get_sock_opt", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32, .i32, .i32 }, .results = &.{.i32} }, sockGetSockOptHostFn, self) });
        try linker.define("wasi:sockets/tcp", "listen", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{.i32} }, sockListenHostFn, self) });
        try linker.define("wasi:sockets/tcp", "accept", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, sockAcceptHostFn, self) });
        try linker.define("wasi:sockets/udp", "connect", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} }, udpConnectHostFn, self) });
        try linker.define("wasi:sockets/udp", "send_to", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32, .i32, .i32 }, .results = &.{.i32} }, udpSendToHostFn, self) });
        try linker.define("wasi:sockets/udp", "recv_from", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{.i32} }, udpRecvFromHostFn, self) });
        try linker.define("wasi:http/outgoing-handler", "handle", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, httpHandleHostFn, self) });
        try linker.define("wasi:http/incoming-handler", "handle", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} }, httpIncomingHandleHostFn, self) });
        try linker.define("wasi:sockets/ip-name-lookup", "resolve-addresses", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} }, dnsResolveHostFn, self) });
        try linker.define("wasi:sockets/ip-name-lookup", "resolve-next-address", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} }, dnsResolveNextHostFn, self) });
        try linker.define("wasi:http/mtls", "configure_client_cert", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} }, configureClientCertHostFn, self) });
        try linker.define("wasi:sockets/firewall", "configure_proxy", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} }, configureProxyHostFn, self) });
        // WASI WebGPU Support
        try linker.define("wasi:webgpu/webgpu", "request_adapter", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{}, .results = &.{.i32} }, wgpuRequestAdapterHostFn, self) });
        try linker.define("wasi:webgpu/adapter", "request_device", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, wgpuRequestDeviceHostFn, self) });
        try linker.define("wasi:webgpu/device", "get_queue", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, wgpuGetQueueHostFn, self) });
        try linker.define("wasi:webgpu/device", "create_buffer", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32, .i32 }, .results = &.{.i32} }, wgpuCreateBufferHostFn, self) });
        try linker.define("wasi:webgpu/device", "create_shader_module", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{.i32} }, wgpuCreateShaderModuleHostFn, self) });
        try linker.define("wasi:webgpu/device", "create_compute_pipeline", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32, .i32 }, .results = &.{.i32} }, wgpuCreateComputePipelineHostFn, self) });
        try linker.define("wasi:webgpu/device", "create_bind_group", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32, .i32 }, .results = &.{.i32} }, wgpuCreateBindGroupHostFn, self) });
        try linker.define("wasi:webgpu/device", "create_command_encoder", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, wgpuCreateCommandEncoderHostFn, self) });
        try linker.define("wasi:webgpu/command_encoder", "begin_compute_pass", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, wgpuBeginComputePassHostFn, self) });
        try linker.define("wasi:webgpu/command_encoder", "finish", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, wgpuCommandEncoderFinishHostFn, self) });
        try linker.define("wasi:webgpu/compute_pass", "set_pipeline", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} }, wgpuComputePassSetPipelineHostFn, self) });
        try linker.define("wasi:webgpu/compute_pass", "set_bind_group", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{.i32} }, wgpuComputePassSetBindGroupHostFn, self) });
        try linker.define("wasi:webgpu/compute_pass", "dispatch_workgroups", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32, .i32 }, .results = &.{.i32} }, wgpuComputePassDispatchHostFn, self) });
        try linker.define("wasi:webgpu/compute_pass", "end", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, wgpuComputePassEndHostFn, self) });
        try linker.define("wasi:webgpu/queue", "submit", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} }, wgpuQueueSubmitHostFn, self) });
        try linker.define("wasi:webgpu/queue", "submit_async", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} }, wgpuQueueSubmitAsyncHostFn, self) });
        try linker.define("wasi:webgpu/queue", "poll_submission", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, wgpuQueuePollSubmissionHostFn, self) });
        try linker.define("wasi:webgpu/queue", "wait_submission", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, wgpuQueueWaitSubmissionHostFn, self) });
        // WASI-NN Preview 2 Bindings
        try linker.define("wasi:nn/graph", "load", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32, .i32 }, .results = &.{.i32} }, nnGraphLoadHostFn, self) });
        try linker.define("wasi:nn/graph", "[method]graph.init-execution-context", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, nnGraphInitExecCtxHostFn, self) });
        try linker.define("wasi:nn/graph", "[resource-drop]graph", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, nnGraphDropHostFn, self) });
        try linker.define("wasi:nn/tensor", "[constructor]tensor", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32, .i32, .i32 }, .results = &.{.i32} }, nnTensorNewHostFn, self) });
        try linker.define("wasi:nn/tensor", "[method]tensor.dimensions", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{.i32} }, nnTensorDimensionsHostFn, self) });
        try linker.define("wasi:nn/tensor", "[method]tensor.data-type", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, nnTensorDataTypeHostFn, self) });
        try linker.define("wasi:nn/tensor", "[method]tensor.data", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{.i32} }, nnTensorDataHostFn, self) });
        try linker.define("wasi:nn/tensor", "[resource-drop]tensor", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, nnTensorDropHostFn, self) });
        try linker.define("wasi:nn/inference", "[method]graph-execution-context.set-input", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{.i32} }, nnInferenceSetInputHostFn, self) });
        try linker.define("wasi:nn/inference", "[method]graph-execution-context.compute", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, nnInferenceComputeHostFn, self) });
        try linker.define("wasi:nn/inference", "[method]graph-execution-context.compute-async", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, nnInferenceComputeAsyncHostFn, self) });
        try linker.define("wasi:nn/inference", "[method]graph-execution-context.poll-compute", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, nnInferencePollComputeHostFn, self) });
        try linker.define("wasi:nn/inference", "[method]graph-execution-context.await-compute", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, nnInferenceAwaitComputeHostFn, self) });
        try linker.define("wasi:nn/inference", "[method]graph-execution-context.get-output", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32, .i32 }, .results = &.{.i32} }, nnInferenceGetOutputHostFn, self) });
        try linker.define("wasi:nn/inference", "[resource-drop]graph-execution-context", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, nnInferenceDropCtxHostFn, self) });
        // WASI CLI Terminal Emulation
        try linker.define("wasi:cli/terminal-stdin", "get-terminal-stdin", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{}, .results = &.{.i32} }, wasiCliGetTerminalStdinHostFn, self) });
        try linker.define("wasi:cli/terminal-stdout", "get-terminal-stdout", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{}, .results = &.{.i32} }, wasiCliGetTerminalStdoutHostFn, self) });
        try linker.define("wasi:cli/terminal-stderr", "get-terminal-stderr", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{}, .results = &.{.i32} }, wasiCliGetTerminalStderrHostFn, self) });
        try linker.define("wasi:cli/terminal-input", "read", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{.i32} }, wasiCliTerminalInputReadHostFn, self) });
        try linker.define("wasi:cli/terminal-output", "write", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{.i32} }, wasiCliTerminalOutputWriteHostFn, self) });
        // WASI I/O Poll & Subscriptions (wasi:io/poll)
        try linker.define("wasi:io/poll", "poll", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{.i32} }, wasiIoPollHostFn, self) });
        try linker.define("wasi:io/poll", "[method]pollable.ready", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, wasiIoPollReadyHostFn, self) });
        try linker.define("wasi:io/poll", "[method]pollable.block", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, wasiIoPollBlockHostFn, self) });
        try linker.define("wasi:io/poll", "[resource-drop]pollable", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i32}, .results = &.{.i32} }, wasiIoPollDropHostFn, self) });
        try linker.define("wasi:sockets/tcp", "subscribe", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{ .i32, .i32 }, .results = &.{.i32} }, wasiSocketsSubscribeHostFn, self) });
        try linker.define("wasi:clocks/monotonic-clock", "subscribe-duration", .{ .func = try vm.createHostFunction(self.allocator, store, .{ .params = &.{.i64}, .results = &.{.i32} }, wasiClocksSubscribeDurationHostFn, self) });
    }
};
