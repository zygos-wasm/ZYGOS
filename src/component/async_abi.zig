const std = @import("std");
const builtin = @import("builtin");
const types = @import("../types.zig");
const Value = types.Value;
const vm = @import("../vm.zig");
const BlockingMutex = @import("../module.zig").BlockingMutex;

/// Wasm Component Model 3.0 Async Proposal - Canonical ABI Async Lift & Lower
pub const FutureStatus = enum {
    pending,
    ready,
    failed,
};

pub const FutureHandle = struct {
    id: u32,
    status: FutureStatus = .pending,
    value: ?Value = null,
    results: ?[]Value = null,
    error_code: ?u32 = null,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, id: u32) !*FutureHandle {
        const handle = try allocator.create(FutureHandle);
        handle.* = .{
            .id = id,
            .status = .pending,
            .value = null,
            .results = null,
            .error_code = null,
            .allocator = allocator,
        };
        return handle;
    }

    pub fn deinit(self: *FutureHandle) void {
        if (self.results) |res_slice| {
            self.allocator.free(res_slice);
        }
        self.allocator.destroy(self);
    }

    pub fn fulfill(self: *FutureHandle, val: Value) void {
        if (self.results) |old| {
            self.allocator.free(old);
            self.results = null;
        }
        self.value = val;
        self.status = .ready;
    }

    pub fn fulfillMultiple(self: *FutureHandle, vals: []const Value) !void {
        const owned = try self.allocator.dupe(Value, vals);
        if (self.results) |old| {
            self.allocator.free(old);
        }
        self.results = owned;
        self.value = if (owned.len > 0) owned[0] else Value{ .i32 = 0 };
        self.status = .ready;
    }

    pub fn reject(self: *FutureHandle, err_code: u32) void {
        self.error_code = err_code;
        self.status = .failed;
    }

    pub fn poll(self: *FutureHandle) !?Value {
        if (self.status == .ready) {
            return self.value;
        } else if (self.status == .failed) {
            return error.AsyncExecutionFailed;
        }
        return null;
    }

    pub fn pollAll(self: *FutureHandle, out_allocator: std.mem.Allocator) !?[]Value {
        if (self.status == .ready) {
            if (self.results) |res_slice| {
                return try out_allocator.dupe(Value, res_slice);
            }
            if (self.value) |v| {
                const one = try out_allocator.alloc(Value, 1);
                one[0] = v;
                return one;
            }
            return try out_allocator.alloc(Value, 0);
        } else if (self.status == .failed) {
            return error.AsyncExecutionFailed;
        }
        return null;
    }
};

pub const StreamHandle = struct {
    id: u32,
    items: std.ArrayListUnmanaged(Value),
    is_closed: bool = false,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, id: u32) !*StreamHandle {
        const handle = try allocator.create(StreamHandle);
        handle.* = .{
            .id = id,
            .items = .empty,
            .is_closed = false,
            .allocator = allocator,
        };
        return handle;
    }

    pub fn deinit(self: *StreamHandle) void {
        self.items.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn push(self: *StreamHandle, val: Value) !void {
        if (self.is_closed) return error.StreamClosed;
        try self.items.append(self.allocator, val);
    }

    pub fn readNext(self: *StreamHandle) ?Value {
        if (self.items.items.len > 0) {
            return self.items.orderedRemove(0);
        }
        return null;
    }

    pub fn close(self: *StreamHandle) void {
        self.is_closed = true;
    }
};

pub const AsyncCanonicalAbiManager = struct {
    allocator: std.mem.Allocator,
    futures: std.AutoHashMap(u32, *FutureHandle),
    streams: std.AutoHashMap(u32, *StreamHandle),
    next_future_id: u32 = 1,
    next_stream_id: u32 = 1,
    mutex: BlockingMutex = .{},
    wait_seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    shutting_down: bool = false,

    pub fn init(allocator: std.mem.Allocator) AsyncCanonicalAbiManager {
        return .{
            .allocator = allocator,
            .futures = std.AutoHashMap(u32, *FutureHandle).init(allocator),
            .streams = std.AutoHashMap(u32, *StreamHandle).init(allocator),
            .next_future_id = 1,
            .next_stream_id = 1,
        };
    }

    fn wakeWaiters(self: *AsyncCanonicalAbiManager) void {
        _ = self.wait_seq.fetchAdd(1, .release);
        if (comptime builtin.os.tag == .linux) {
            _ = std.os.linux.syscall6(
                std.os.linux.SYS.futex,
                @intFromPtr(&self.wait_seq.raw),
                1,
                @as(usize, std.math.maxInt(i32)),
                0,
                0,
                0,
            );
        } else if (comptime builtin.os.tag == .windows) {
            std.os.windows.ntdll.RtlWakeAddressAll(&self.wait_seq.raw);
        }
    }

    fn waitForChange(self: *AsyncCanonicalAbiManager, seen_seq: u32) void {
        if (self.wait_seq.load(.acquire) != seen_seq) return;
        if (comptime builtin.os.tag == .linux) {
            _ = std.os.linux.syscall6(
                std.os.linux.SYS.futex,
                @intFromPtr(&self.wait_seq.raw),
                0,
                seen_seq,
                0,
                0,
                0,
            );
        } else if (comptime builtin.os.tag == .windows) {
            var expected = seen_seq;
            _ = std.os.windows.ntdll.RtlWaitOnAddress(&self.wait_seq.raw, &expected, @sizeOf(u32), null);
        } else {
            std.Thread.yield() catch {};
        }
    }

    pub fn deinit(self: *AsyncCanonicalAbiManager) void {
        self.lock();
        self.shutting_down = true;
        self.wakeWaiters();

        var fut_it = self.futures.valueIterator();
        while (fut_it.next()) |handle| {
            handle.*.deinit();
        }
        self.futures.deinit();

        var strm_it = self.streams.valueIterator();
        while (strm_it.next()) |handle| {
            handle.*.deinit();
        }
        self.streams.deinit();
        self.unlock();
    }

    pub fn lock(self: *AsyncCanonicalAbiManager) void {
        self.mutex.lock();
    }

    pub fn unlock(self: *AsyncCanonicalAbiManager) void {
        self.mutex.unlock();
    }

    pub fn futureNew(self: *AsyncCanonicalAbiManager) !u32 {
        self.lock();
        defer self.unlock();

        while (self.next_future_id == 0 or self.futures.contains(self.next_future_id)) {
            self.next_future_id = self.next_future_id +% 1;
        }

        const id = self.next_future_id;
        self.next_future_id = self.next_future_id +% 1;

        const handle = try FutureHandle.init(self.allocator, id);
        errdefer handle.deinit();
        try self.futures.put(id, handle);
        return id;
    }

    pub fn futureDrop(self: *AsyncCanonicalAbiManager, id: u32) !void {
        self.lock();
        const kv = self.futures.fetchRemove(id) orelse {
            self.unlock();
            return error.InvalidFutureHandle;
        };
        self.wakeWaiters();
        self.unlock();
        kv.value.deinit();
    }

    pub fn futureFulfill(self: *AsyncCanonicalAbiManager, id: u32, val: Value) !void {
        self.lock();
        defer self.unlock();

        const handle = self.futures.get(id) orelse return error.InvalidFutureHandle;
        handle.fulfill(val);
        self.wakeWaiters();
    }

    pub fn futureFulfillMultiple(self: *AsyncCanonicalAbiManager, id: u32, vals: []const Value) !void {
        self.lock();
        defer self.unlock();

        const handle = self.futures.get(id) orelse return error.InvalidFutureHandle;
        try handle.fulfillMultiple(vals);
        self.wakeWaiters();
    }

    pub fn futureReject(self: *AsyncCanonicalAbiManager, id: u32, err_code: u32) !void {
        self.lock();
        defer self.unlock();

        const handle = self.futures.get(id) orelse return error.InvalidFutureHandle;
        handle.reject(err_code);
        self.wakeWaiters();
    }

    pub fn futurePoll(self: *AsyncCanonicalAbiManager, id: u32) !?Value {
        self.lock();
        defer self.unlock();

        const handle = self.futures.get(id) orelse return error.InvalidFutureHandle;
        return try handle.poll();
    }

    pub fn futurePollAll(self: *AsyncCanonicalAbiManager, id: u32, out_allocator: std.mem.Allocator) !?[]Value {
        self.lock();
        defer self.unlock();

        const handle = self.futures.get(id) orelse return error.InvalidFutureHandle;
        return try handle.pollAll(out_allocator);
    }

    pub fn streamNew(self: *AsyncCanonicalAbiManager) !u32 {
        self.lock();
        defer self.unlock();

        while (self.next_stream_id == 0 or self.streams.contains(self.next_stream_id)) {
            self.next_stream_id = self.next_stream_id +% 1;
        }

        const id = self.next_stream_id;
        self.next_stream_id = self.next_stream_id +% 1;

        const handle = try StreamHandle.init(self.allocator, id);
        errdefer handle.deinit();
        try self.streams.put(id, handle);
        return id;
    }

    pub fn streamDrop(self: *AsyncCanonicalAbiManager, id: u32) !void {
        self.lock();
        const kv = self.streams.fetchRemove(id) orelse {
            self.unlock();
            return error.InvalidStreamHandle;
        };
        self.unlock();
        kv.value.deinit();
    }

    pub fn streamPush(self: *AsyncCanonicalAbiManager, id: u32, val: Value) !void {
        self.lock();
        defer self.unlock();

        const handle = self.streams.get(id) orelse return error.InvalidStreamHandle;
        try handle.push(val);
    }

    pub fn streamRead(self: *AsyncCanonicalAbiManager, id: u32) !?Value {
        self.lock();
        defer self.unlock();

        const handle = self.streams.get(id) orelse return error.InvalidStreamHandle;
        return handle.readNext();
    }

    /// Async Lift: Wraps invocation of a store function into a FutureHandle.
    /// Supports 0, 1, or multiple results (available via `futurePollAll` / `asyncLowerAll`).
    pub fn asyncLift(self: *AsyncCanonicalAbiManager, store: *vm.Store, func_addr: u32, args: []const Value) !u32 {
        if (func_addr >= store.funcs.items.len) return error.InvalidFunctionAddress;

        const fut_id = try self.futureNew();
        errdefer _ = self.futureDrop(fut_id) catch {};

        const exec_res = vm.invokeFunction(store.allocator, store, func_addr, args);
        if (exec_res) |results| {
            defer store.allocator.free(results);
            try self.futureFulfillMultiple(fut_id, results);
        } else |_| {
            self.lock();
            if (self.futures.get(fut_id)) |h| {
                h.reject(1);
                self.wakeWaiters();
            }
            self.unlock();
        }

        return fut_id;
    }

    /// Async Lower: Lowers a FutureHandle into a synchronous value using OS-backed blocking wait
    pub fn asyncLower(self: *AsyncCanonicalAbiManager, fut_id: u32) !Value {
        while (true) {
            self.lock();
            if (self.shutting_down) {
                self.unlock();
                return error.InvalidFutureHandle;
            }
            const handle = self.futures.get(fut_id) orelse {
                self.unlock();
                return error.InvalidFutureHandle;
            };
            if (handle.poll() catch |err| {
                self.unlock();
                return err;
            }) |val| {
                self.unlock();
                return val;
            }
            const seen_seq = self.wait_seq.load(.acquire);
            self.unlock();
            self.waitForChange(seen_seq);
        }
    }

    /// Async Lower All: Lowers a multi-value FutureHandle into all returned values.
    /// Caller owns the returned slice and must free it with `out_allocator`.
    pub fn asyncLowerAll(self: *AsyncCanonicalAbiManager, fut_id: u32, out_allocator: std.mem.Allocator) ![]Value {
        while (true) {
            self.lock();
            if (self.shutting_down) {
                self.unlock();
                return error.InvalidFutureHandle;
            }
            const handle = self.futures.get(fut_id) orelse {
                self.unlock();
                return error.InvalidFutureHandle;
            };
            if (handle.pollAll(out_allocator) catch |err| {
                self.unlock();
                return err;
            }) |vals| {
                self.unlock();
                return vals;
            }
            const seen_seq = self.wait_seq.load(.acquire);
            self.unlock();
            self.waitForChange(seen_seq);
        }
    }
};

fn testMultiResultHostFn(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *vm.Store,
    args: []const Value,
    results: []Value,
) @import("../errors.zig").WasmError!void {
    _ = userdata;
    _ = allocator;
    _ = store;
    results[0] = .{ .i32 = args[0].i32 + 1 };
    results[1] = .{ .i64 = @as(i64, args[0].i32) * 10 };
}

fn testTrapHostFn(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *vm.Store,
    args: []const Value,
    results: []Value,
) @import("../errors.zig").WasmError!void {
    _ = userdata;
    _ = allocator;
    _ = store;
    _ = args;
    _ = results;
    return error.UnreachableInstruction;
}

test "AsyncCanonicalAbiManager: asyncLift with multi-result and trap" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var mgr = AsyncCanonicalAbiManager.init(allocator);
    defer mgr.deinit();

    const params = [_]types.ValType{.i32};
    const res_types = [_]types.ValType{ .i32, .i64 };
    const func_addr = try vm.createHostFunction(
        allocator,
        &store,
        .{ .params = &params, .results = &res_types },
        testMultiResultHostFn,
        null,
    );

    const fut_id = try mgr.asyncLift(&store, func_addr, &.{.{ .i32 = 41 }});
    const all_vals = try mgr.asyncLowerAll(fut_id, allocator);
    defer allocator.free(all_vals);
    try std.testing.expectEqual(@as(usize, 2), all_vals.len);
    try std.testing.expectEqual(@as(i32, 42), all_vals[0].i32);
    try std.testing.expectEqual(@as(i64, 410), all_vals[1].i64);

    const trap_addr = try vm.createHostFunction(
        allocator,
        &store,
        .{ .params = &.{}, .results = &.{} },
        testTrapHostFn,
        null,
    );
    const trap_fut = try mgr.asyncLift(&store, trap_addr, &.{});
    try std.testing.expectError(error.AsyncExecutionFailed, mgr.asyncLower(trap_fut));
    try std.testing.expectError(error.InvalidFunctionAddress, mgr.asyncLift(&store, 9999, &.{}));
}
