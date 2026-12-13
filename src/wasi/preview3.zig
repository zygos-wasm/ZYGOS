const std = @import("std");
const http_engine = @import("http_engine.zig");
const wasmfx_fibers = @import("../wasmfx/fibers.zig");

pub const streams = @import("preview3/streams.zig");
pub const resources = @import("preview3/resources.zig");
pub const capability = @import("preview3/capability.zig");

pub const CanonicalTypeTag = streams.CanonicalTypeTag;
pub const ResourceHandle = streams.ResourceHandle;
pub const ZeroCopyStreamMultiplexer = streams.ZeroCopyStreamMultiplexer;
pub const AsyncState = streams.AsyncState;
pub const WasmFxAsyncResource = streams.WasmFxAsyncResource;
pub const AsyncIoEvent = streams.AsyncIoEvent;
pub const DeterministicEventLoop = streams.DeterministicEventLoop;
pub const ComponentResourceTable = resources.ComponentResourceTable;
pub const CanonicalAbi3Engine = capability.CanonicalAbi3Engine;
pub const WasiCapabilityGuard = capability.WasiCapabilityGuard;
pub const LanguageTarget = capability.LanguageTarget;
pub const LanguageBindingAdapter = capability.LanguageBindingAdapter;
pub const HttpHeader = capability.HttpHeader;

/// WASI Preview 3 Specification Engine (`wasi:http/proxy` & `wasi:cli/command` 3.0)
pub const WasiPreview3Engine = struct {
    resources: ComponentResourceTable,
    multiplexer: ZeroCopyStreamMultiplexer,
    event_loop: DeterministicEventLoop,
    fiber_scheduler: wasmfx_fibers.WasmFxFiberScheduler,
    capability: WasiCapabilityGuard,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, stream_capacity: usize) !WasiPreview3Engine {
        var res_table = ComponentResourceTable.init(allocator);
        errdefer res_table.deinit();

        var mux = try ZeroCopyStreamMultiplexer.init(allocator, stream_capacity);
        errdefer mux.deinit();

        var sched = try wasmfx_fibers.WasmFxFiberScheduler.init(allocator);
        errdefer sched.deinit();

        return .{
            .resources = res_table,
            .multiplexer = mux,
            .event_loop = .{},
            .fiber_scheduler = sched,
            .capability = .{},
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *WasiPreview3Engine) void {
        self.fiber_scheduler.deinit();
        self.resources.deinit();
        self.multiplexer.deinit();
    }

    fn resolveStream(self: *WasiPreview3Engine, stream_handle: u32) !*ZeroCopyStreamMultiplexer {
        if (stream_handle == 0) return &self.multiplexer;
        return self.resources.retainStream(stream_handle) orelse error.InvalidStreamHandle;
    }

    /// Canonical ABI 3.0 `stream.write` integrated with WasmFX fibers
    pub fn stream_write(self: *WasiPreview3Engine, stream_handle: u32, data: []const u8) !usize {
        const mux = try self.resolveStream(stream_handle);
        defer if (stream_handle != 0) self.resources.releaseResource(stream_handle);

        const written = mux.writeChunkZeroCopy(data);
        if (written > 0) {
            _ = self.fiber_scheduler.notifyResourceReady(stream_handle);
        }
        return written;
    }

    /// Canonical ABI 3.0 `stream.read` integrated with WasmFX fibers
    pub fn stream_read(self: *WasiPreview3Engine, stream_handle: u32, out_buf: []u8) !usize {
        const mux = try self.resolveStream(stream_handle);
        defer if (stream_handle != 0) self.resources.releaseResource(stream_handle);

        var n = mux.readChunkZeroCopy(out_buf);
        if (n == 0 and !mux.isClosed()) {
            const active_tid = self.fiber_scheduler.active_task_id.load(.acquire);
            if (active_tid != 0) {
                try self.fiber_scheduler.suspendOnResource(active_tid, stream_handle);
                n = mux.readChunkZeroCopy(out_buf);
            }
        }
        return n;
    }

    fn awaitFutureReady(self: *WasiPreview3Engine, future_handle: u32, fut: *WasmFxAsyncResource) !void {
        while (fut.poll() == .pending) {
            const active_tid = self.fiber_scheduler.active_task_id.load(.acquire);
            if (active_tid != 0) {
                try self.fiber_scheduler.suspendOnResource(active_tid, future_handle);
                if (fut.poll() != .pending) break;
            }
            const progressed = try self.fiber_scheduler.pollReadyTasks();
            if (progressed == 0 and fut.poll() == .pending) {
                return error.FuturePending;
            }
        }
        if (fut.poll() == .cancelled) return error.FutureCancelled;
    }

    /// Canonical ABI 3.0 `future.await` into caller buffer while resource is retained and locked
    pub fn future_await_into(self: *WasiPreview3Engine, future_handle: u32, dest_buf: []u8) !usize {
        const fut = self.resources.retainFuture(future_handle) orelse return error.InvalidFutureHandle;
        defer self.resources.releaseResource(future_handle);

        try self.awaitFutureReady(future_handle, fut);
        return try fut.copyPayloadInto(dest_buf);
    }

    /// Canonical ABI 3.0 `future.await` duplicating payload while resource is retained and locked
    pub fn future_await_dup(self: *WasiPreview3Engine, allocator: std.mem.Allocator, future_handle: u32) ![]u8 {
        const fut = self.resources.retainFuture(future_handle) orelse return error.InvalidFutureHandle;
        defer self.resources.releaseResource(future_handle);

        try self.awaitFutureReady(future_handle, fut);
        return try fut.dupPayload(allocator);
    }

    /// Canonical ABI 3.0 `future.await` with WasmFX cooperative suspension (caller owns returned slice)
    pub fn future_await(self: *WasiPreview3Engine, future_handle: u32) ![]u8 {
        return try self.future_await_dup(self.allocator, future_handle);
    }

    pub fn future_fulfill(self: *WasiPreview3Engine, future_handle: u32, payload: []const u8) !void {
        const fut = self.resources.retainFuture(future_handle) orelse return error.InvalidFutureHandle;
        defer self.resources.releaseResource(future_handle);

        const seq = self.event_loop.nextSequenceId();
        try fut.fulfill(payload, seq);
        _ = self.fiber_scheduler.notifyResourceReady(future_handle);
    }

    /// Canonical ABI 3.0 `async.poll` over a set of stream/future subscriptions
    pub fn async_poll(self: *WasiPreview3Engine, handles: []const u32, ready_out: []bool) !usize {
        if (ready_out.len < handles.len) return error.BufferTooSmall;
        _ = try self.fiber_scheduler.pollReadyTasks();

        var ready_count: usize = 0;
        self.resources.mutex.lock();
        defer self.resources.mutex.unlock();
        for (handles, 0..) |h, i| {
            var is_ready = false;
            if (h == 0) {
                is_ready = self.multiplexer.availableRead() > 0 or self.multiplexer.isClosed();
            } else if (self.resources.streams.get(h)) |strm| {
                is_ready = strm.availableRead() > 0 or strm.isClosed();
            } else if (self.resources.futures.get(h)) |fut| {
                is_ready = fut.poll() == .ready or fut.poll() == .cancelled;
            }
            ready_out[i] = is_ready;
            if (is_ready) ready_count += 1;
        }
        return ready_count;
    }

    /// `wasi:http/proxy` 3.0 Handler dispatch over real sockets
    pub fn handleHttpRequest(self: *WasiPreview3Engine, url: []const u8, body: []const u8) ![]const u8 {
        try self.capability.authorizeHttp(url);

        var local_stream = try ZeroCopyStreamMultiplexer.init(self.allocator, @max(body.len, 64));
        defer local_stream.deinit();

        var streamed_body = std.ArrayList(u8).empty;
        defer streamed_body.deinit(self.allocator);

        var offset: usize = 0;
        var chunk_buf: [4096]u8 = undefined;
        while (offset < body.len) {
            const nw = local_stream.writeChunkZeroCopy(body[offset..]);
            if (nw == 0) break;
            offset += nw;
            while (true) {
                const nr = local_stream.readChunkZeroCopy(&chunk_buf);
                if (nr == 0) break;
                try streamed_body.appendSlice(self.allocator, chunk_buf[0..nr]);
            }
        }
        local_stream.close();

        var http_eng = http_engine.WasiHttpEngine.init(self.allocator);
        defer http_eng.deinit();

        return try http_eng.processHttpRequest(url, "POST", streamed_body.items);
    }
};
