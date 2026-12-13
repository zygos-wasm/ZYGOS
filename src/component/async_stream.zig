const std = @import("std");
const BlockingMutex = @import("../module.zig").BlockingMutex;

/// WASI Async Streams & Futures Protocol Implementation
/// Provides bounded non-blocking stream channels and pending future resolution queues for Component Model interfaces.
pub const StreamState = enum {
    open,
    closed,
    errored,
};

pub const AsyncStream = struct {
    pub const DEFAULT_MAX_BUFFER_BYTES: usize = 16 * 1024 * 1024;

    allocator: std.mem.Allocator,
    buffer: std.ArrayList(u8),
    state: StreamState = .open,
    max_buffer_bytes: usize = DEFAULT_MAX_BUFFER_BYTES,
    mutex: BlockingMutex = .{},

    pub fn init(allocator: std.mem.Allocator) AsyncStream {
        return .{
            .allocator = allocator,
            .buffer = std.ArrayList(u8).empty,
        };
    }

    pub fn initWithMaxBuffer(allocator: std.mem.Allocator, max_buffer_bytes: usize) AsyncStream {
        return .{
            .allocator = allocator,
            .buffer = std.ArrayList(u8).empty,
            .max_buffer_bytes = max_buffer_bytes,
        };
    }

    pub fn write(self: *AsyncStream, data: []const u8) !usize {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.state != .open) return error.StreamClosed;
        const new_len = std.math.add(usize, self.buffer.items.len, data.len) catch return error.StreamBufferFull;
        if (new_len > self.max_buffer_bytes) return error.StreamBufferFull;
        try self.buffer.appendSlice(self.allocator, data);
        return data.len;
    }

    pub fn read(self: *AsyncStream, out_buf: []u8) !usize {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.buffer.items.len == 0) {
            if (self.state == .errored) return error.StreamErrored;
            if (self.state == .closed) return 0;
            return error.WouldBlock;
        }

        const copy_len = @min(out_buf.len, self.buffer.items.len);
        @memcpy(out_buf[0..copy_len], self.buffer.items[0..copy_len]);

        // Shift buffer remaining
        const remaining = self.buffer.items.len - copy_len;
        if (remaining > 0) {
            std.mem.copyForwards(u8, self.buffer.items[0..remaining], self.buffer.items[copy_len..]);
        }
        self.buffer.shrinkRetainingCapacity(remaining);

        return copy_len;
    }

    pub fn close(self: *AsyncStream) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.state = .closed;
    }

    pub fn setError(self: *AsyncStream) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.state = .errored;
    }

    pub fn deinit(self: *AsyncStream) void {
        self.buffer.deinit(self.allocator);
    }
};

pub const AsyncFuture = struct {
    allocator: std.mem.Allocator,
    result: ?[]const u8 = null,
    is_ready: bool = false,
    mutex: BlockingMutex = .{},

    pub fn init(allocator: std.mem.Allocator) AsyncFuture {
        return .{
            .allocator = allocator,
        };
    }

    pub fn resolve(self: *AsyncFuture, data: []const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.is_ready) return error.FutureAlreadyResolved;
        self.result = try self.allocator.dupe(u8, data);
        self.is_ready = true;
    }

    /// Polls the future and returns an owned copy of the resolved payload.
    /// Caller owns the returned slice and must free it with `out_allocator`.
    pub fn poll(self: *AsyncFuture, out_allocator: std.mem.Allocator) !?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (!self.is_ready) return null;
        const res = self.result orelse return null;
        return try out_allocator.dupe(u8, res);
    }

    /// Polls the future by copying the resolved payload into a caller-provided buffer.
    pub fn pollInto(self: *AsyncFuture, out_buf: []u8) !?usize {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (!self.is_ready) return null;
        const res = self.result orelse return null;
        if (out_buf.len < res.len) return error.BufferTooSmall;
        @memcpy(out_buf[0..res.len], res);
        return res.len;
    }

    pub fn deinit(self: *AsyncFuture) void {
        self.mutex.lock();
        const res = self.result;
        self.result = null;
        self.is_ready = false;
        self.mutex.unlock();

        if (res) |r| {
            self.allocator.free(r);
        }
    }
};

test "AsyncStream & AsyncFuture: non-blocking stream read, capacity cap, and safe future poll" {
    const allocator = std.testing.allocator;

    var stream = AsyncStream.initWithMaxBuffer(allocator, 32);
    defer stream.deinit();

    _ = try stream.write("Hello WASI Async Stream");
    try std.testing.expectError(error.StreamBufferFull, stream.write("Too much data!"));

    var buf: [32]u8 = undefined;
    const n = try stream.read(&buf);
    try std.testing.expectEqualSlices(u8, "Hello WASI Async Stream", buf[0..n]);

    var future = AsyncFuture.init(allocator);
    defer future.deinit();

    try std.testing.expect((try future.poll(allocator)) == null);
    try future.resolve("Future Payload");

    const polled = (try future.poll(allocator)).?;
    defer allocator.free(polled);
    try std.testing.expectEqualSlices(u8, "Future Payload", polled);

    var out: [32]u8 = undefined;
    const copied = (try future.pollInto(&out)).?;
    try std.testing.expectEqualSlices(u8, "Future Payload", out[0..copied]);
}
