//! types.zig — WebGPU buffers, pipelines, commands, bind groups, and async submissions

const std = @import("std");
const ResourceTable = @import("../preview2/types.zig").ResourceTable;
const BlockingMutex = @import("../../module.zig").BlockingMutex;
const WasiFutex = @import("../../sync/lockfree.zig").WasiFutex;
const vm = @import("../../vm.zig");

pub const MAX_BIND_GROUPS: usize = 8;

pub const WebGpuAdapter = struct {
    allocator: std.mem.Allocator,
};

pub const WebGpuDevice = struct {
    allocator: std.mem.Allocator,
};

pub const WebGpuSubmissionStatus = enum(u32) {
    pending = 0,
    running = 1,
    completed = 2,
    failed = 3,
};

pub const WebGpuSubmission = struct {
    allocator: std.mem.Allocator,
    status: WasiFutex = .{ .value = std.atomic.Value(u32).init(@backingInt(WebGpuSubmissionStatus.pending)) },
    err: ?anyerror = null,
    resources: ?*ResourceTable = null,
    cmd_buf_handle: i32 = -1,

    pub fn deinit(self: *WebGpuSubmission) void {
        if (self.resources) |rt| {
            if (self.cmd_buf_handle >= 0) {
                rt.releaseBorrow(self.cmd_buf_handle);
                self.cmd_buf_handle = -1;
            }
        }
    }
};

pub const WebGpuQueueJob = struct {
    store: *vm.Store,
    cmd_buf: *WebGpuCommandBuffer,
    submission: *WebGpuSubmission,
    resources: ?*ResourceTable = null,
    submission_handle: i32 = -1,
    execute_fn: *const fn (*vm.Store, *WebGpuComputePipeline, []const ?*WebGpuBindGroup, u32, u32, u32) anyerror!void,
};

pub const WebGpuQueue = struct {
    allocator: std.mem.Allocator,
    mutex: BlockingMutex = .{},
    futex: WasiFutex = .{},
    jobs: std.ArrayListUnmanaged(WebGpuQueueJob) = .empty,
    worker: ?std.Thread = null,
    shutting_down: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn workerLoop(self: *WebGpuQueue) void {
        while (true) {
            var maybe_job: ?WebGpuQueueJob = null;
            self.mutex.lock();
            while (self.jobs.items.len == 0 and !self.shutting_down.load(.acquire)) {
                const seq = self.futex.value.load(.acquire);
                self.mutex.unlock();
                _ = self.futex.wait(seq, null) catch {};
                self.mutex.lock();
            }
            if (self.jobs.items.len > 0) {
                maybe_job = self.jobs.orderedRemove(0);
            } else if (self.shutting_down.load(.acquire)) {
                self.mutex.unlock();
                return;
            }
            self.mutex.unlock();

            const job = maybe_job orelse continue;
            _ = job.submission.status.value.cmpxchgStrong(
                @backingInt(WebGpuSubmissionStatus.pending),
                @backingInt(WebGpuSubmissionStatus.running),
                .acq_rel,
                .acquire,
            );

            runJob(job) catch |err| {
                job.submission.err = err;
                job.submission.status.value.store(@backingInt(WebGpuSubmissionStatus.failed), .release);
                _ = job.submission.status.notify(std.math.maxInt(u32));
                if (job.resources) |rt| {
                    if (job.submission_handle >= 0) rt.releaseBorrow(job.submission_handle);
                }
                continue;
            };

            job.submission.status.value.store(@backingInt(WebGpuSubmissionStatus.completed), .release);
            _ = job.submission.status.notify(std.math.maxInt(u32));
            if (job.resources) |rt| {
                if (job.submission_handle >= 0) rt.releaseBorrow(job.submission_handle);
            }
        }
    }

    fn runJob(job: WebGpuQueueJob) !void {
        var current_pipeline: ?*WebGpuComputePipeline = null;
        var bind_groups: [MAX_BIND_GROUPS]?*WebGpuBindGroup = @splat(null);

        for (job.cmd_buf.commands) |cmd| {
            switch (cmd) {
                .set_pipeline => |p| current_pipeline = p,
                .set_bind_group => |bg_info| {
                    if (bg_info.index < MAX_BIND_GROUPS) {
                        bind_groups[bg_info.index] = bg_info.group;
                    }
                },
                .dispatch => |disp| {
                    const pipeline = current_pipeline orelse return error.MissingComputePipeline;
                    try job.execute_fn(job.store, pipeline, &bind_groups, disp.x, disp.y, disp.z);
                },
            }
        }
    }

    pub fn enqueue(self: *WebGpuQueue, job: WebGpuQueueJob) !void {
        self.mutex.lock();
        errdefer self.mutex.unlock();

        if (self.worker == null and !self.shutting_down.load(.acquire)) {
            self.worker = try std.Thread.spawn(.{}, workerLoop, .{self});
        }
        try self.jobs.append(self.allocator, job);
        _ = self.futex.value.fetchAdd(1, .acq_rel);
        _ = self.futex.notify(1);
        self.mutex.unlock();
    }

    pub fn deinit(self: *WebGpuQueue) void {
        self.shutting_down.store(true, .release);
        self.mutex.lock();
        _ = self.futex.value.fetchAdd(1, .acq_rel);
        _ = self.futex.notify(std.math.maxInt(u32));
        const th = self.worker;
        self.worker = null;
        self.mutex.unlock();

        if (th) |t| t.join();
        self.jobs.deinit(self.allocator);
    }
};

pub const WebGpuBuffer = struct {
    allocator: std.mem.Allocator,
    guest_addr: i32,
    size: usize,
    usage: u32,
    mapped: bool = false,
};

pub const WebGpuShaderModule = struct {
    allocator: std.mem.Allocator,
    wgsl_code: []const u8,
    spirv_bytecode: []const u8 = "",
    mutex: BlockingMutex = .{},

    pub fn deinit(self: *WebGpuShaderModule) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.allocator.free(self.wgsl_code);
        if (self.spirv_bytecode.len > 0) {
            self.allocator.free(self.spirv_bytecode);
            self.spirv_bytecode = "";
        }
    }
};

pub const ExecutionBackend = enum {
    software_ast_interpreter,
    hardware_spirv_passthrough,
};

pub const WebGpuComputePipeline = struct {
    allocator: std.mem.Allocator,
    entry_point: []const u8,
    shader: *WebGpuShaderModule,
    backend: ExecutionBackend = .software_ast_interpreter,
    resources: ?*ResourceTable = null,
    shader_handle: i32 = -1,

    pub fn deinit(self: *WebGpuComputePipeline) void {
        if (self.resources) |rt| {
            if (self.shader_handle >= 0) {
                rt.releaseBorrow(self.shader_handle);
                self.shader_handle = -1;
            }
        }
        self.allocator.free(self.entry_point);
    }
};

pub const WebGpuBindGroupEntry = struct {
    binding: u32,
    buffer: *WebGpuBuffer,
};

pub const WebGpuBindGroup = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayListUnmanaged(WebGpuBindGroupEntry),
    resources: ?*ResourceTable = null,
    borrowed_buffers: std.ArrayListUnmanaged(i32) = .empty,

    pub fn deinit(self: *WebGpuBindGroup) void {
        if (self.resources) |rt| {
            for (self.borrowed_buffers.items) |h| {
                rt.releaseBorrow(h);
            }
        }
        self.borrowed_buffers.deinit(self.allocator);
        self.entries.deinit(self.allocator);
    }
};

pub const WebGpuCommand = union(enum) {
    set_pipeline: *WebGpuComputePipeline,
    set_bind_group: struct {
        index: u32,
        group: *WebGpuBindGroup,
    },
    dispatch: struct {
        x: u32,
        y: u32,
        z: u32,
    },
};

pub const WebGpuCommandEncoder = struct {
    allocator: std.mem.Allocator,
    commands: std.ArrayListUnmanaged(WebGpuCommand),
    resources: ?*ResourceTable = null,
    borrowed_handles: std.ArrayListUnmanaged(i32) = .empty,

    pub fn borrowResource(self: *WebGpuCommandEncoder, rt: *ResourceTable, handle: i32) !void {
        if (!rt.borrow(handle)) return error.InvalidHandle;
        errdefer rt.releaseBorrow(handle);
        self.resources = rt;
        try self.borrowed_handles.append(self.allocator, handle);
    }

    pub fn deinit(self: *WebGpuCommandEncoder) void {
        if (self.resources) |rt| {
            for (self.borrowed_handles.items) |h| {
                rt.releaseBorrow(h);
            }
        }
        self.borrowed_handles.deinit(self.allocator);
        self.commands.deinit(self.allocator);
    }
};

pub const WebGpuCommandBuffer = struct {
    allocator: std.mem.Allocator,
    commands: []WebGpuCommand,
    resources: ?*ResourceTable = null,
    borrowed_handles: []i32 = &.{},

    pub fn deinit(self: *WebGpuCommandBuffer) void {
        if (self.resources) |rt| {
            for (self.borrowed_handles) |h| {
                rt.releaseBorrow(h);
            }
        }
        if (self.borrowed_handles.len > 0) {
            self.allocator.free(self.borrowed_handles);
        }
        self.allocator.free(self.commands);
    }
};

pub const WebGpuComputePass = struct {
    allocator: std.mem.Allocator,
    encoder: *WebGpuCommandEncoder,
    resources: ?*ResourceTable = null,
    encoder_handle: i32 = -1,

    pub fn deinit(self: *WebGpuComputePass) void {
        if (self.resources) |rt| {
            if (self.encoder_handle >= 0) {
                rt.releaseBorrow(self.encoder_handle);
                self.encoder_handle = -1;
            }
        }
    }
};
