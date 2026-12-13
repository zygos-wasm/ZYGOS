//! preview2/types.zig - WASI Preview 2 Resource Table and Data Structures
const std = @import("std");
const BlockingMutex = @import("../../module.zig").BlockingMutex;
const lockfree = @import("../../sync/lockfree.zig");

pub const DestructorFn = *const fn (std.mem.Allocator, *anyopaque) void;

pub const ResourceEntry = struct {
    ptr: *anyopaque,
    dtor: ?DestructorFn = null,
    type_tag: []const u8 = "",
    ref_count: u32 = 1,
    is_borrowed: bool = false,
    dropped: bool = false,
    generation: u32 = 1,
};

/// Thread-safe resource table for Component Model.
/// Maps handles (i32) to active WIT objects with Borrowing and Reference Counting support.
pub const ResourceTable = struct {
    allocator: std.mem.Allocator,
    entries: std.AutoHashMap(i32, ResourceEntry),
    next_handle: i32 = 1,
    generation: u32 = 1,
    mutex: BlockingMutex = .{},

    pub fn init(allocator: std.mem.Allocator) ResourceTable {
        return .{
            .allocator = allocator,
            .entries = std.AutoHashMap(i32, ResourceEntry).init(allocator),
        };
    }

    pub fn deinit(self: *ResourceTable) void {
        while (true) {
            self.mutex.lock();
            var it = self.entries.iterator();
            const next_entry = it.next();
            if (next_entry == null) {
                self.entries.deinit();
                self.mutex.unlock();
                return;
            }
            const kv = next_entry.?;
            const handle = kv.key_ptr.*;
            const ptr = kv.value_ptr.ptr;
            const dtor = kv.value_ptr.dtor;
            _ = self.entries.remove(handle);
            self.mutex.unlock();
            if (dtor) |d| {
                d(self.allocator, ptr);
            }
        }
    }

    pub fn clearDynamicResources(self: *ResourceTable) void {
        while (true) {
            self.mutex.lock();
            var it = self.entries.iterator();
            const next_entry = it.next();
            if (next_entry == null) {
                self.entries.clearRetainingCapacity();
                self.next_handle = 1;
                self.generation +%= 1;
                self.mutex.unlock();
                return;
            }
            const kv = next_entry.?;
            const handle = kv.key_ptr.*;
            const ptr = kv.value_ptr.ptr;
            const dtor = kv.value_ptr.dtor;
            _ = self.entries.remove(handle);
            self.mutex.unlock();
            if (dtor) |d| {
                d(self.allocator, ptr);
            }
        }
    }

    pub fn push(self: *ResourceTable, ptr: *anyopaque, dtor: ?DestructorFn) !i32 {
        return self.pushWithTag(ptr, dtor, "");
    }

    pub fn pushTyped(self: *ResourceTable, comptime T: type, ptr: *T, dtor: ?DestructorFn) !i32 {
        return self.pushWithTag(ptr, dtor, @typeName(T));
    }

    fn pushWithTag(self: *ResourceTable, ptr: *anyopaque, dtor: ?DestructorFn, type_tag: []const u8) !i32 {
        self.mutex.lock();
        defer self.mutex.unlock();
        const idx = self.next_handle;
        try self.entries.put(idx, .{
            .ptr = ptr,
            .dtor = dtor,
            .type_tag = type_tag,
            .ref_count = 1,
            .is_borrowed = false,
            .dropped = false,
            .generation = self.generation,
        });
        self.next_handle += 1;
        return idx;
    }

    pub fn borrow(self: *ResourceTable, handle: i32) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.entries.getPtr(handle)) |entry| {
            if (entry.generation == self.generation and !entry.dropped) {
                entry.ref_count += 1;
                entry.is_borrowed = true;
                return true;
            }
        }
        return false;
    }

    pub fn releaseBorrow(self: *ResourceTable, handle: i32) void {
        var dtor_to_call: ?DestructorFn = null;
        var ptr_to_free: *anyopaque = undefined;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.entries.getPtr(handle)) |entry| {
                if (entry.generation == self.generation) {
                    if (entry.ref_count > 1) {
                        entry.ref_count -= 1;
                    }
                    if (entry.ref_count <= 1) {
                        entry.is_borrowed = false;
                        if (entry.dropped) {
                            dtor_to_call = entry.dtor;
                            ptr_to_free = entry.ptr;
                            _ = self.entries.remove(handle);
                        }
                    }
                }
            }
        }
        if (dtor_to_call) |d| {
            d(self.allocator, ptr_to_free);
        }
    }

    pub fn get(self: *ResourceTable, handle: i32) ?*anyopaque {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.entries.get(handle)) |entry| {
            if (entry.generation == self.generation and !entry.dropped) {
                return entry.ptr;
            }
        }
        return null;
    }

    pub fn isType(type_tag: []const u8, comptime T: type) bool {
        return std.mem.eql(u8, type_tag, @typeName(T));
    }

    pub fn getTyped(self: *ResourceTable, handle: i32, comptime T: type) ?*T {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.entries.get(handle)) |entry| {
            if (entry.generation == self.generation and !entry.dropped and isType(entry.type_tag, T)) {
                return @as(*T, @ptrCast(@alignCast(entry.ptr)));
            }
        }
        return null;
    }

    pub fn countTyped(self: *ResourceTable, comptime T: type) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        var count: usize = 0;
        var it = self.entries.valueIterator();
        while (it.next()) |entry| {
            if (entry.generation == self.generation and !entry.dropped and isType(entry.type_tag, T)) {
                count += 1;
            }
        }
        return count;
    }

    pub fn getWithDtor(self: *ResourceTable, handle: i32) ?struct { ptr: *anyopaque, dtor: ?DestructorFn, type_tag: []const u8 } {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.entries.get(handle)) |entry| {
            if (entry.generation == self.generation and !entry.dropped) {
                return .{ .ptr = entry.ptr, .dtor = entry.dtor, .type_tag = entry.type_tag };
            }
        }
        return null;
    }

    pub fn remove(self: *ResourceTable, handle: i32) void {
        var dtor_to_call: ?DestructorFn = null;
        var ptr_to_free: *anyopaque = undefined;
        {
            self.mutex.lock();
            defer self.mutex.unlock();
            if (self.entries.getPtr(handle)) |entry| {
                if (entry.generation == self.generation) {
                    if (entry.is_borrowed or entry.ref_count > 1) {
                        entry.dropped = true;
                        return;
                    }
                    dtor_to_call = entry.dtor;
                    ptr_to_free = entry.ptr;
                    _ = self.entries.remove(handle);
                }
            }
        }
        if (dtor_to_call) |d| {
            d(self.allocator, ptr_to_free);
        }
    }
};

/// Non-blocking lock-free communication channel for WASI async and thread message passing.
pub const AsyncChannel = struct {
    allocator: std.mem.Allocator,
    queue: lockfree.MichaelScottQueue([]const u8),

    pub fn init(allocator: std.mem.Allocator) !*AsyncChannel {
        const self = try allocator.create(AsyncChannel);
        errdefer allocator.destroy(self);
        const q = try lockfree.MichaelScottQueue([]const u8).init(allocator);
        self.* = .{
            .allocator = allocator,
            .queue = q,
        };
        return self;
    }

    pub fn deinit(self: *AsyncChannel) void {
        while (self.queue.dequeue()) |item| {
            self.allocator.free(item);
        }
        self.queue.deinit();
        self.allocator.destroy(self);
    }

    pub fn push(self: *AsyncChannel, data: []const u8) !void {
        const dup = try self.allocator.dupe(u8, data);
        errdefer self.allocator.free(dup);
        try self.queue.enqueue(dup);
    }

    pub fn tryPop(self: *AsyncChannel) ?[]const u8 {
        return self.queue.dequeue();
    }
};
pub const IpAddressList = struct {
    allocator: std.mem.Allocator,
    shared: *Shared,
    index: usize = 0,

    pub const Shared = struct {
        allocator: std.mem.Allocator,
        mutex: BlockingMutex = .{},
        addresses: std.ArrayList(std.Io.net.IpAddress) = .empty,
        ref_count: usize = 2,
        completed: bool = false,
        err: ?anyerror = null,
    };
};

pub fn lockShared(shared: *IpAddressList.Shared) void {
    shared.mutex.lock();
}

pub fn unlockShared(shared: *IpAddressList.Shared) void {
    shared.mutex.unlock();
}

pub fn ipAddressListDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    _ = allocator;
    const list = @as(*IpAddressList, @ptrCast(@alignCast(ptr)));
    const shared = list.shared;
    lockShared(shared);
    const refs = shared.ref_count - 1;
    shared.ref_count = refs;
    unlockShared(shared);
    if (refs == 0) {
        shared.addresses.deinit(shared.allocator);
        shared.allocator.destroy(shared);
    }
    list.allocator.destroy(list);
}

pub fn onDnsResolve(allocator: std.mem.Allocator, addr: ?std.Io.net.IpAddress, err: ?anyerror, ctx: ?*anyopaque) void {
    _ = allocator;
    const shared = @as(*IpAddressList.Shared, @ptrCast(@alignCast(ctx orelse return)));
    lockShared(shared);
    defer {
        const refs = shared.ref_count - 1;
        shared.ref_count = refs;
        unlockShared(shared);
        if (refs == 0) {
            shared.addresses.deinit(shared.allocator);
            shared.allocator.destroy(shared);
        }
    }

    if (err) |e| {
        shared.err = e;
    } else if (addr) |a| {
        shared.addresses.append(shared.allocator, a) catch {};
    }
    shared.completed = true;
}

/// WASI Preview 2 Native HTTP Incoming Handler Server Binding (wasi:http/incoming-handler)
pub const HttpIncomingHandler = struct {
    pub const PendingResponse = struct {
        status_code: u16 = 200,
        body: std.ArrayListUnmanaged(u8) = .empty,
    };

    allocator: std.mem.Allocator,
    mutex: BlockingMutex = .{},
    responses: std.AutoHashMapUnmanaged(i32, PendingResponse) = .empty,

    pub fn init(allocator: std.mem.Allocator) HttpIncomingHandler {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *HttpIncomingHandler) void {
        self.mutex.lock();
        var it = self.responses.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.body.deinit(self.allocator);
        }
        self.responses.deinit(self.allocator);
        self.mutex.unlock();
    }

    /// Primary incoming-handler route handle function
    pub fn handle(self: *HttpIncomingHandler, request_handle: i32, response_outparam_handle: i32) !i32 {
        if (request_handle < 0 or response_outparam_handle < 0) return error.InvalidHandle;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (!self.responses.contains(response_outparam_handle)) {
            try self.responses.put(self.allocator, response_outparam_handle, .{});
        }
        return 0;
    }

    /// Streams a body chunk for WASI Preview 2 HTTP incoming-handler responses
    pub fn streamChunk(self: *HttpIncomingHandler, response_handle: i32, chunk: []const u8) !usize {
        if (response_handle < 0) return error.InvalidHandle;
        self.mutex.lock();
        defer self.mutex.unlock();
        const gop = try self.responses.getOrPut(self.allocator, response_handle);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{};
        }
        try gop.value_ptr.body.appendSlice(self.allocator, chunk);
        return chunk.len;
    }

    pub fn takeResponseBody(self: *HttpIncomingHandler, response_handle: i32, allocator: std.mem.Allocator) !?[]u8 {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.responses.fetchRemove(response_handle)) |kv| {
            var pending = kv.value;
            defer pending.body.deinit(self.allocator);
            return try allocator.dupe(u8, pending.body.items);
        }
        return null;
    }
};
