//! preview2/webgpu.zig - WASI WebGPU Host Integration
const std = @import("std");
const builtin = @import("builtin");
const vm = @import("../../vm.zig");
const types = @import("../../types.zig");
const webgpu = @import("../webgpu.zig");
const preview2_types = @import("types.zig");
const DestructorFn = preview2_types.DestructorFn;
const ResourceTable = preview2_types.ResourceTable;
const Value = types.Value;
const WasmError = @import("../../errors.zig").WasmError;
const preview2 = @import("../preview2.zig");
const Preview2Context = preview2.Preview2Context;
const readGuestMemory = Preview2Context.readGuestMemory;

pub fn adapterDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const adapter = @as(*webgpu.WebGpuAdapter, @ptrCast(@alignCast(ptr)));
    allocator.destroy(adapter);
}
pub fn deviceDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const device = @as(*webgpu.WebGpuDevice, @ptrCast(@alignCast(ptr)));
    allocator.destroy(device);
}
pub fn queueDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const queue = @as(*webgpu.WebGpuQueue, @ptrCast(@alignCast(ptr)));
    queue.deinit();
    allocator.destroy(queue);
}
pub fn submissionDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const sub = @as(*webgpu.types.WebGpuSubmission, @ptrCast(@alignCast(ptr)));
    sub.deinit();
    allocator.destroy(sub);
}
pub fn bufferDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const buffer = @as(*webgpu.WebGpuBuffer, @ptrCast(@alignCast(ptr)));
    allocator.destroy(buffer);
}
pub fn shaderModuleDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const shader = @as(*webgpu.WebGpuShaderModule, @ptrCast(@alignCast(ptr)));
    shader.deinit();
    allocator.destroy(shader);
}
pub fn computePipelineDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const pipeline = @as(*webgpu.WebGpuComputePipeline, @ptrCast(@alignCast(ptr)));
    pipeline.deinit();
    allocator.destroy(pipeline);
}
pub fn bindGroupDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const bg = @as(*webgpu.WebGpuBindGroup, @ptrCast(@alignCast(ptr)));
    bg.deinit();
    allocator.destroy(bg);
}
pub fn commandEncoderDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const enc = @as(*webgpu.WebGpuCommandEncoder, @ptrCast(@alignCast(ptr)));
    enc.deinit();
    allocator.destroy(enc);
}
pub fn commandBufferDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const buf = @as(*webgpu.WebGpuCommandBuffer, @ptrCast(@alignCast(ptr)));
    buf.deinit();
    allocator.destroy(buf);
}
pub fn computePassDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const pass = @as(*webgpu.WebGpuComputePass, @ptrCast(@alignCast(ptr)));
    pass.deinit();
    allocator.destroy(pass);
}

pub fn wgpuRequestAdapterHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    _ = args;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const adapter = self.allocator.create(webgpu.WebGpuAdapter) catch return error.OutOfMemory;
    adapter.* = .{ .allocator = self.allocator };
    const handle = self.resources.pushTyped(webgpu.WebGpuAdapter, adapter, adapterDestructor) catch {
        self.allocator.destroy(adapter);
        return error.OutOfMemory;
    };
    results[0] = .{ .i32 = handle };
}

pub fn wgpuRequestDeviceHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const adapter_handle = args[0].i32;
    _ = self.resources.getTyped(adapter_handle, webgpu.WebGpuAdapter) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const device = self.allocator.create(webgpu.WebGpuDevice) catch return error.OutOfMemory;
    device.* = .{ .allocator = self.allocator };
    const handle = self.resources.pushTyped(webgpu.WebGpuDevice, device, deviceDestructor) catch {
        self.allocator.destroy(device);
        return error.OutOfMemory;
    };
    results[0] = .{ .i32 = handle };
}

pub fn wgpuGetQueueHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const device_handle = args[0].i32;
    _ = self.resources.getTyped(device_handle, webgpu.WebGpuDevice) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const queue = self.allocator.create(webgpu.WebGpuQueue) catch return error.OutOfMemory;
    queue.* = .{ .allocator = self.allocator };
    const handle = self.resources.pushTyped(webgpu.WebGpuQueue, queue, queueDestructor) catch {
        self.allocator.destroy(queue);
        return error.OutOfMemory;
    };
    results[0] = .{ .i32 = handle };
}

pub fn wgpuCreateBufferHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const device_handle = args[0].i32;
    const addr = args[1].i32;
    const size_i32 = args[2].i32;
    if (addr < 0 or size_i32 < 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    const size = @as(usize, @intCast(size_i32));
    const usage = @as(u32, @bitCast(args[3].i32));
    _ = self.resources.getTyped(device_handle, webgpu.WebGpuDevice) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const buf = self.allocator.create(webgpu.WebGpuBuffer) catch return error.OutOfMemory;
    buf.* = .{ .allocator = self.allocator, .guest_addr = addr, .size = size, .usage = usage, .mapped = false };
    const handle = self.resources.pushTyped(webgpu.WebGpuBuffer, buf, bufferDestructor) catch {
        self.allocator.destroy(buf);
        return error.OutOfMemory;
    };
    results[0] = .{ .i32 = handle };
}

fn createShaderModuleImpl(self: *Preview2Context, store: *vm.Store, device_handle: i32, code_ptr: i32, code_len: i32) !i32 {
    if (code_ptr < 0 or code_len < 0) return error.InvalidArgument;
    _ = self.resources.getTyped(device_handle, webgpu.WebGpuDevice) orelse return error.InvalidHandle;
    const code_usize: usize = @intCast(code_len);
    const code_buf = try self.allocator.alloc(u8, code_usize);
    errdefer self.allocator.free(code_buf);
    try readGuestMemory(store, code_ptr, code_usize, code_buf);
    const shader = try self.allocator.create(webgpu.WebGpuShaderModule);
    errdefer self.allocator.destroy(shader);
    shader.* = .{ .allocator = self.allocator, .wgsl_code = code_buf, .spirv_bytecode = "" };
    return try self.resources.pushTyped(webgpu.WebGpuShaderModule, shader, shaderModuleDestructor);
}

pub fn wgpuCreateShaderModuleHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    results[0] = .{ .i32 = createShaderModuleImpl(self, store, args[0].i32, args[1].i32, args[2].i32) catch -1 };
}

fn createComputePipelineImpl(self: *Preview2Context, store: *vm.Store, device_handle: i32, shader_handle: i32, entry_ptr: i32, entry_len: i32) !i32 {
    if (entry_ptr < 0 or entry_len < 0) return error.InvalidArgument;
    _ = self.resources.getTyped(device_handle, webgpu.WebGpuDevice) orelse return error.InvalidHandle;
    const shader = self.resources.getTyped(shader_handle, webgpu.WebGpuShaderModule) orelse return error.InvalidHandle;
    const entry_usize: usize = @intCast(entry_len);
    const entry_buf = try self.allocator.alloc(u8, entry_usize);
    errdefer self.allocator.free(entry_buf);
    try readGuestMemory(store, entry_ptr, entry_usize, entry_buf);
    if (!self.resources.borrow(shader_handle)) return error.InvalidHandle;
    errdefer self.resources.releaseBorrow(shader_handle);

    const pipeline = try self.allocator.create(webgpu.WebGpuComputePipeline);
    errdefer self.allocator.destroy(pipeline);
    pipeline.* = .{
        .allocator = self.allocator,
        .entry_point = entry_buf,
        .shader = shader,
        .backend = .software_ast_interpreter,
        .resources = &self.resources,
        .shader_handle = shader_handle,
    };
    return try self.resources.pushTyped(webgpu.WebGpuComputePipeline, pipeline, computePipelineDestructor);
}

pub fn wgpuCreateComputePipelineHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    results[0] = .{ .i32 = createComputePipelineImpl(self, store, args[0].i32, args[1].i32, args[2].i32, args[3].i32) catch -1 };
}

fn createBindGroupImpl(self: *Preview2Context, store: *vm.Store, args: []const types.Value) !i32 {
    const device_handle = args[0].i32;
    _ = self.resources.getTyped(device_handle, webgpu.WebGpuDevice) orelse return error.InvalidHandle;
    const bg = try self.allocator.create(webgpu.WebGpuBindGroup);
    bg.* = .{ .allocator = self.allocator, .entries = .empty, .resources = &self.resources };
    errdefer {
        bg.deinit();
        self.allocator.destroy(bg);
    }

    if (args.len >= 3 and args[1].i32 > 0 and args[2].i32 > 0) {
        const entry_count: usize = @intCast(args[2].i32);
        if (store.mems.items.len == 0 or entry_count > 256) return error.InvalidArgument;
        const byte_len = std.math.mul(usize, entry_count, 8) catch return error.InvalidArgument;
        const raw = try self.allocator.alloc(u8, byte_len);
        defer self.allocator.free(raw);
        try readGuestMemory(store, args[1].i32, byte_len, raw);

        var i: usize = 0;
        while (i < entry_count) : (i += 1) {
            const binding = std.mem.readInt(u32, raw[i * 8 ..][0..4], .little);
            const buf_handle = std.mem.readInt(i32, raw[i * 8 + 4 ..][0..4], .little);
            const buf = self.resources.getTyped(buf_handle, webgpu.WebGpuBuffer) orelse return error.InvalidHandle;
            if (!self.resources.borrow(buf_handle)) return error.InvalidHandle;
            errdefer self.resources.releaseBorrow(buf_handle);
            try bg.borrowed_buffers.append(self.allocator, buf_handle);
            try bg.entries.append(self.allocator, .{ .binding = binding, .buffer = buf });
        }
    }

    return try self.resources.pushTyped(webgpu.WebGpuBindGroup, bg, bindGroupDestructor);
}

pub fn wgpuCreateBindGroupHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const handle = createBindGroupImpl(self, store, args) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = handle };
}

pub fn wgpuCreateCommandEncoderHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const device_handle = args[0].i32;

    _ = self.resources.getTyped(device_handle, webgpu.WebGpuDevice) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };

    const encoder = self.allocator.create(webgpu.WebGpuCommandEncoder) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    encoder.* = .{
        .allocator = self.allocator,
        .commands = std.ArrayListUnmanaged(webgpu.WebGpuCommand).empty,
    };

    const handle = self.resources.pushTyped(webgpu.WebGpuCommandEncoder, encoder, commandEncoderDestructor) catch {
        encoder.deinit();
        self.allocator.destroy(encoder);
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = handle };
}

pub fn wgpuBeginComputePassHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const encoder_handle = args[0].i32;
    const encoder = self.resources.getTyped(encoder_handle, webgpu.WebGpuCommandEncoder) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    if (!self.resources.borrow(encoder_handle)) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    errdefer self.resources.releaseBorrow(encoder_handle);
    const pass = self.allocator.create(webgpu.WebGpuComputePass) catch return error.OutOfMemory;
    pass.* = .{
        .allocator = self.allocator,
        .encoder = encoder,
        .resources = &self.resources,
        .encoder_handle = encoder_handle,
    };
    const handle = self.resources.pushTyped(webgpu.WebGpuComputePass, pass, computePassDestructor) catch {
        self.allocator.destroy(pass);
        return error.OutOfMemory;
    };
    results[0] = .{ .i32 = handle };
}

pub fn wgpuComputePassSetPipelineHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const pass_handle = args[0].i32;
    const pipeline_handle = args[1].i32;
    const pass = self.resources.getTyped(pass_handle, webgpu.WebGpuComputePass) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const pipeline = self.resources.getTyped(pipeline_handle, webgpu.WebGpuComputePipeline) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    pass.encoder.borrowResource(&self.resources, pipeline_handle) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    pass.encoder.commands.append(pass.encoder.allocator, .{ .set_pipeline = pipeline }) catch return error.OutOfMemory;
    results[0] = .{ .i32 = 0 };
}

pub fn wgpuComputePassSetBindGroupHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const pass_handle = args[0].i32;
    const index = @as(u32, @bitCast(args[1].i32));
    const group_handle = args[2].i32;
    const pass = self.resources.getTyped(pass_handle, webgpu.WebGpuComputePass) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const group = self.resources.getTyped(group_handle, webgpu.WebGpuBindGroup) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    pass.encoder.borrowResource(&self.resources, group_handle) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    pass.encoder.commands.append(pass.encoder.allocator, .{ .set_bind_group = .{ .index = index, .group = group } }) catch return error.OutOfMemory;
    results[0] = .{ .i32 = 0 };
}

pub fn wgpuComputePassDispatchHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const pass_handle = args[0].i32;
    const x = @as(u32, @bitCast(args[1].i32));
    const y = @as(u32, @bitCast(args[2].i32));
    const z = @as(u32, @bitCast(args[3].i32));
    const pass = self.resources.getTyped(pass_handle, webgpu.WebGpuComputePass) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    pass.encoder.commands.append(pass.encoder.allocator, .{ .dispatch = .{ .x = x, .y = y, .z = z } }) catch return error.OutOfMemory;
    results[0] = .{ .i32 = 0 };
}

pub fn wgpuComputePassEndHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const pass_handle = args[0].i32;
    _ = self.resources.getTyped(pass_handle, webgpu.WebGpuComputePass) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    self.resources.remove(pass_handle);
    results[0] = .{ .i32 = 0 };
}

pub fn wgpuCommandEncoderFinishHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const encoder_handle = args[0].i32;

    const encoder = self.resources.getTyped(encoder_handle, webgpu.WebGpuCommandEncoder) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };

    const cmd_buf = self.allocator.create(webgpu.WebGpuCommandBuffer) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };

    const cmds = encoder.commands.toOwnedSlice(self.allocator) catch {
        self.allocator.destroy(cmd_buf);
        results[0] = .{ .i32 = -1 };
        return;
    };
    const borrowed = encoder.borrowed_handles.toOwnedSlice(self.allocator) catch {
        self.allocator.free(cmds);
        self.allocator.destroy(cmd_buf);
        results[0] = .{ .i32 = -1 };
        return;
    };

    cmd_buf.* = .{
        .allocator = self.allocator,
        .commands = cmds,
        .resources = encoder.resources,
        .borrowed_handles = borrowed,
    };

    const handle = self.resources.pushTyped(webgpu.WebGpuCommandBuffer, cmd_buf, commandBufferDestructor) catch {
        cmd_buf.deinit();
        self.allocator.destroy(cmd_buf);
        results[0] = .{ .i32 = -1 };
        return;
    };

    self.resources.remove(encoder_handle);
    results[0] = .{ .i32 = handle };
}

fn submitAsyncImpl(self: *Preview2Context, store: *vm.Store, queue_handle: i32, cmd_buf_handle: i32) !i32 {
    const queue = self.resources.getTyped(queue_handle, webgpu.WebGpuQueue) orelse return error.InvalidHandle;
    const cmd_buf = self.resources.getTyped(cmd_buf_handle, webgpu.WebGpuCommandBuffer) orelse return error.InvalidHandle;

    if (!self.resources.borrow(cmd_buf_handle)) return error.InvalidHandle;
    errdefer self.resources.releaseBorrow(cmd_buf_handle);

    const sub = try self.allocator.create(webgpu.types.WebGpuSubmission);
    sub.* = .{
        .allocator = self.allocator,
        .resources = &self.resources,
        .cmd_buf_handle = cmd_buf_handle,
    };
    const sub_handle = self.resources.pushTyped(webgpu.types.WebGpuSubmission, sub, submissionDestructor) catch |err| {
        sub.deinit();
        self.allocator.destroy(sub);
        return err;
    };
    errdefer self.resources.remove(sub_handle);

    if (!self.resources.borrow(sub_handle)) return error.InvalidHandle;
    errdefer self.resources.releaseBorrow(sub_handle);

    try queue.enqueue(.{
        .store = store,
        .cmd_buf = cmd_buf,
        .submission = sub,
        .resources = &self.resources,
        .submission_handle = sub_handle,
        .execute_fn = webgpu.engine.executeComputeMultiGroup,
    });

    self.resources.remove(cmd_buf_handle);
    return sub_handle;
}

fn waitSubmissionImpl(self: *Preview2Context, sub_handle: i32) !void {
    const sub = self.resources.getTyped(sub_handle, webgpu.types.WebGpuSubmission) orelse return error.InvalidHandle;
    while (true) {
        const cur = sub.status.value.load(.acquire);
        if (cur == @backingInt(webgpu.types.WebGpuSubmissionStatus.completed)) return;
        if (cur == @backingInt(webgpu.types.WebGpuSubmissionStatus.failed)) {
            return sub.err orelse error.DispatchFailed;
        }
        _ = sub.status.wait(cur, null) catch {};
    }
}

pub fn wgpuQueueSubmitAsyncHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const handle = submitAsyncImpl(self, store, args[0].i32, args[1].i32) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = handle };
}

pub fn wgpuQueuePollSubmissionHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const sub = self.resources.getTyped(args[0].i32, webgpu.types.WebGpuSubmission) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = @intCast(sub.status.value.load(.acquire)) };
}

pub fn wgpuQueueWaitSubmissionHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const sub_handle = args[0].i32;
    waitSubmissionImpl(self, sub_handle) catch {
        self.resources.remove(sub_handle);
        results[0] = .{ .i32 = -1 };
        return;
    };
    self.resources.remove(sub_handle);
    results[0] = .{ .i32 = 0 };
}

pub fn wgpuQueueSubmitHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const sub_handle = submitAsyncImpl(self, store, args[0].i32, args[1].i32) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        results[0] = .{ .i32 = -1 };
        return;
    };
    defer self.resources.remove(sub_handle);

    waitSubmissionImpl(self, sub_handle) catch |err| {
        if (err == error.MissingComputePipeline) return error.RuntimePanic;
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = 0 };
}
