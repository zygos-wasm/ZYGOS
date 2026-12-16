const std = @import("std");
const BlockingMutex = @import("../../module.zig").BlockingMutex;

/// Component Model 3.0 Type Tag Identifiers
pub const CanonicalTypeTag = enum(u8) {
    bool = 0x01,
    s8 = 0x02,
    u8 = 0x03,
    s16 = 0x04,
    u16 = 0x05,
    s32 = 0x06,
    u32 = 0x07,
    s64 = 0x08,
    u64 = 0x09,
    f32 = 0x0A,
    f64 = 0x0B,
    char = 0x0C,
    string = 0x0D,
    list = 0x0E,
    record = 0x0F,
    variant = 0x10,
    enum_type = 0x11,
    option = 0x12,
    result = 0x13,
    future = 0x14,
    stream = 0x15,
    resource = 0x16,
};

/// Composite Resource Handle Descriptor & Nested Destructor
pub const ResourceHandle = struct {
    handle_id: u32,
    parent_handle: ?u32 = null,
    resource_type_tag: u32,
    ref_count: u32 = 1,
    destructor_fn: ?*const fn (handle_id: u32) void = null,
};

/// Zero-Copy Thread-Safe Ring Buffer Multiplexer (`stream<u8>`)
pub const ZeroCopyStreamMultiplexer = struct {
    ring_buffer: []u8,
    read_pos: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    write_pos: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    mutex: std.atomic.Mutex = .unlocked,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, capacity: usize) !ZeroCopyStreamMultiplexer {
        const cap = @max(capacity, 64);
        const buf = try allocator.alloc(u8, cap);
        return .{
            .ring_buffer = buf,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *ZeroCopyStreamMultiplexer) void {
        self.allocator.free(self.ring_buffer);
    }

    pub fn availableRead(self: *const ZeroCopyStreamMultiplexer) usize {
        const curr_r = self.read_pos.load(.acquire);
        const curr_w = self.write_pos.load(.acquire);
        return curr_w -| curr_r;
    }

    pub fn availableWrite(self: *const ZeroCopyStreamMultiplexer) usize {
        const used = self.availableRead();
        if (used >= self.ring_buffer.len) return 0;
        return self.ring_buffer.len - used;
    }

    pub fn close(self: *ZeroCopyStreamMultiplexer) void {
        self.closed.store(true, .release);
    }

    pub fn isClosed(self: *const ZeroCopyStreamMultiplexer) bool {
        return self.closed.load(.acquire);
    }

    /// Thread-safe zero-copy write chunk into ring buffer with wrap-around support
    pub fn writeChunkZeroCopy(self: *ZeroCopyStreamMultiplexer, data: []const u8) usize {
        if (self.isClosed() or data.len == 0) return 0;
        while (!self.mutex.tryLock()) {
            std.atomic.spinLoopHint();
        }
        defer self.mutex.unlock();

        const curr_w = self.write_pos.load(.monotonic);
        const curr_r = self.read_pos.load(.acquire);
        const capacity = self.ring_buffer.len;
        const used = curr_w -| curr_r;
        if (used >= capacity) return 0;

        const free_space = capacity - used;
        const to_write = @min(data.len, free_space);
        const target_offset = curr_w % capacity;
        const first_part = @min(to_write, capacity - target_offset);

        @memcpy(self.ring_buffer[target_offset .. target_offset + first_part], data[0..first_part]);
        if (to_write > first_part) {
            const second_part = to_write - first_part;
            @memcpy(self.ring_buffer[0..second_part], data[first_part..to_write]);
        }

        _ = self.write_pos.fetchAdd(to_write, .release);
        return to_write;
    }

    /// Thread-safe zero-copy read chunk from ring buffer with wrap-around support
    pub fn readChunkZeroCopy(self: *ZeroCopyStreamMultiplexer, dest: []u8) usize {
        if (dest.len == 0) return 0;
        while (!self.mutex.tryLock()) {
            std.atomic.spinLoopHint();
        }
        defer self.mutex.unlock();

        const curr_r = self.read_pos.load(.monotonic);
        const curr_w = self.write_pos.load(.acquire);
        const available = curr_w -| curr_r;
        if (available == 0) return 0;

        const capacity = self.ring_buffer.len;
        const to_read = @min(dest.len, available);
        const src_offset = curr_r % capacity;
        const first_part = @min(to_read, capacity - src_offset);

        @memcpy(dest[0..first_part], self.ring_buffer[src_offset .. src_offset + first_part]);
        if (to_read > first_part) {
            const second_part = to_read - first_part;
            @memcpy(dest[first_part..to_read], self.ring_buffer[0..second_part]);
        }

        _ = self.read_pos.fetchAdd(to_read, .release);
        return to_read;
    }
};

/// Dynamic Asynchronous `future<T>` & `stream<T>` with WASM FX Stack Continuations
pub const AsyncState = enum(u8) {
    pending = 0,
    ready = 1,
    closed = 2,
    cancelled = 3,
};

pub const WasmFxAsyncResource = struct {
    resource_id: u32,
    state: std.atomic.Value(AsyncState) = std.atomic.Value(AsyncState).init(.pending),
    payload_buffer: [1024]u8 = undefined,
    dynamic_payload: ?[]u8 = null,
    payload_len: usize = 0,
    sequence_id: u64 = 0,
    allocator: ?std.mem.Allocator = null,
    mutex: BlockingMutex = .{},

    pub fn deinit(self: *WasmFxAsyncResource) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.dynamic_payload) |buf| {
            if (self.allocator) |alloc| {
                alloc.free(buf);
            }
            self.dynamic_payload = null;
        }
    }

    pub fn poll(self: *const WasmFxAsyncResource) AsyncState {
        return self.state.load(.acquire);
    }

    fn payloadSliceLocked(self: *const WasmFxAsyncResource) []const u8 {
        if (self.dynamic_payload) |buf| {
            return buf[0..self.payload_len];
        }
        return self.payload_buffer[0..self.payload_len];
    }

    pub fn getPayload(self: *const WasmFxAsyncResource) []const u8 {
        return self.payloadSliceLocked();
    }

    pub fn copyPayloadInto(self: *WasmFxAsyncResource, dest_buf: []u8) !usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        const src = self.payloadSliceLocked();
        if (src.len > dest_buf.len) return error.BufferTooSmall;
        @memcpy(dest_buf[0..src.len], src);
        return src.len;
    }

    pub fn dupPayload(self: *WasmFxAsyncResource, allocator: std.mem.Allocator) ![]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return try allocator.dupe(u8, self.payloadSliceLocked());
    }

    pub fn fulfill(self: *WasmFxAsyncResource, data: []const u8, seq: u64) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (data.len <= self.payload_buffer.len) {
            if (self.dynamic_payload) |old| {
                if (self.allocator) |alloc| alloc.free(old);
                self.dynamic_payload = null;
            }
            @memcpy(self.payload_buffer[0..data.len], data);
            self.payload_len = data.len;
        } else {
            const alloc = self.allocator orelse return error.PayloadTooLarge;
            const new_buf = try alloc.dupe(u8, data);
            if (self.dynamic_payload) |old| {
                alloc.free(old);
            }
            self.dynamic_payload = new_buf;
            self.payload_len = data.len;
        }
        self.sequence_id = seq;
        self.state.store(.ready, .release);
    }

    pub fn cancel(self: *WasmFxAsyncResource) void {
        self.state.store(.cancelled, .release);
    }
};

/// Deterministic I/O Event Loop with Sequence Queue
pub const AsyncIoEvent = struct {
    sequence_id: u64,
    resource_id: u32,
    payload_len: usize,
};

pub const DeterministicEventLoop = struct {
    logical_clock: @import("../../sync/atomic64.zig").AtomicU64 = @import("../../sync/atomic64.zig").AtomicU64.init(1),

    pub fn nextSequenceId(self: *DeterministicEventLoop) u64 {
        return self.logical_clock.fetchAdd(1, .monotonic);
    }

    pub fn sortEvents(events: []AsyncIoEvent) void {
        std.mem.sort(AsyncIoEvent, events, {}, struct {
            fn lessThan(_: void, lhs: AsyncIoEvent, rhs: AsyncIoEvent) bool {
                return lhs.sequence_id < rhs.sequence_id;
            }
        }.lessThan);
    }
};
