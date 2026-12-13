//! preview2/poll.zig - WASI Preview 2 `wasi:io/poll` Host Implementation
const std = @import("std");
const builtin = @import("builtin");
const vm = @import("../../vm.zig");
const types = @import("../../types.zig");
const preview2_types = @import("types.zig");
const sockets_mod = @import("sockets.zig");
const telemetry = @import("../../debug/telemetry.zig");
const preview2 = @import("../preview2.zig");

const Preview2Context = preview2.Preview2Context;
const SocketResource = sockets_mod.SocketResource;

pub const PollableKind = enum {
    socket,
    timer,
    manual,
};

pub const PollableResource = struct {
    kind: PollableKind,
    socket_handle: i32 = -1,
    want_read: bool = false,
    want_write: bool = false,
    deadline_ns: i128 = 0,
    ready_flag: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    timer_registered: bool = false,
    event_loop: ?*@import("../async.zig").EventLoop = null,
};

pub fn pollableDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const p = @as(*PollableResource, @ptrCast(@alignCast(ptr)));
    if (p.timer_registered) {
        if (p.event_loop) |el| {
            el.unregisterTimer();
        }
    }
    allocator.destroy(p);
}

fn checkSinglePollableReady(self: *Preview2Context, pollable: *PollableResource, now_ns: i128) bool {
    switch (pollable.kind) {
        .manual => return pollable.ready_flag.load(.acquire),
        .timer => {
            if (now_ns >= pollable.deadline_ns) {
                pollable.ready_flag.store(true, .release);
                return true;
            }
            return false;
        },
        .socket => {
            const sock_res = self.resources.getTyped(pollable.socket_handle, SocketResource) orelse return true;
            const sock = sock_res.socket;
            if (sock.state == .closed or sock.state == .closing) return true;
            if (sock.io_ready.load(.acquire)) return true;

            var fds = [_]std.posix.socket_t{sock.fd};
            var want_r = [_]bool{pollable.want_read};
            var want_w = [_]bool{pollable.want_write};
            var revents = [_]u8{0};
            const n = self.event_loop.pollDescriptors(&fds, &want_r, &want_w, &revents, 0) catch 0;
            return n > 0 and revents[0] != 0;
        },
    }
}

pub fn wasiSocketsSubscribeHostFn(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *vm.Store,
    args: []const types.Value,
    results: []types.Value,
) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const sock_handle = args[0].i32;
    const events_mask = if (args.len > 1) args[1].i32 else 1;

    _ = self.resources.getTyped(sock_handle, SocketResource) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };

    const p = self.allocator.create(PollableResource) catch return error.OutOfMemory;
    p.* = .{
        .kind = .socket,
        .socket_handle = sock_handle,
        .want_read = (events_mask & 1) != 0,
        .want_write = (events_mask & 2) != 0,
    };
    const handle = self.resources.pushTyped(PollableResource, p, pollableDestructor) catch {
        self.allocator.destroy(p);
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = handle };
}

pub fn wasiClocksSubscribeDurationHostFn(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *vm.Store,
    args: []const types.Value,
    results: []types.Value,
) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const duration_ns = args[0].i64;
    if (duration_ns < 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }

    self.event_loop.registerTimer() catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    errdefer self.event_loop.unregisterTimer();

    const p = self.allocator.create(PollableResource) catch return error.OutOfMemory;
    p.* = .{
        .kind = .timer,
        .deadline_ns = telemetry.getNsTimestamp() + @as(i128, duration_ns),
        .timer_registered = true,
        .event_loop = self.event_loop,
    };
    const handle = self.resources.pushTyped(PollableResource, p, pollableDestructor) catch {
        self.allocator.destroy(p);
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = handle };
}

pub fn wasiIoPollReadyHostFn(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *vm.Store,
    args: []const types.Value,
    results: []types.Value,
) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const handle = args[0].i32;

    const p = self.resources.getTyped(handle, PollableResource) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const ready = checkSinglePollableReady(self, p, telemetry.getNsTimestamp());
    results[0] = .{ .i32 = if (ready) 1 else 0 };
}

pub fn wasiIoPollBlockHostFn(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *vm.Store,
    args: []const types.Value,
    results: []types.Value,
) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const handle = args[0].i32;

    const p = self.resources.getTyped(handle, PollableResource) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };

    switch (p.kind) {
        .manual => {
            results[0] = .{ .i32 = if (p.ready_flag.load(.acquire)) 0 else -1 };
        },
        .timer => {
            while (true) {
                const now = telemetry.getNsTimestamp();
                if (now >= p.deadline_ns) {
                    p.ready_flag.store(true, .release);
                    results[0] = .{ .i32 = 0 };
                    return;
                }
                const rem_ns = p.deadline_ns - now;
                const sleep_ms: i32 = @intCast(@min(@as(i128, 50), @max(@as(i128, 1), @divTrunc(rem_ns, 1_000_000))));
                _ = self.event_loop.poll(sleep_ms) catch {};
            }
        },
        .socket => {
            const sock_res = self.resources.getTyped(p.socket_handle, SocketResource) orelse {
                results[0] = .{ .i32 = 0 };
                return;
            };
            const sock = sock_res.socket;
            if (sock.state == .closed or sock.state == .closing or sock.io_ready.load(.acquire)) {
                results[0] = .{ .i32 = 0 };
                return;
            }
            var fds = [_]std.posix.socket_t{sock.fd};
            var want_r = [_]bool{p.want_read};
            var want_w = [_]bool{p.want_write};
            var revents = [_]u8{0};
            _ = self.event_loop.pollDescriptors(&fds, &want_r, &want_w, &revents, 5000) catch {
                results[0] = .{ .i32 = -1 };
                return;
            };
            results[0] = .{ .i32 = if (revents[0] != 0) 0 else -1 };
        },
    }
}

pub fn wasiIoPollDropHostFn(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *vm.Store,
    args: []const types.Value,
    results: []types.Value,
) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    self.resources.remove(args[0].i32);
    results[0] = .{ .i32 = 0 };
}

pub fn wasiIoPollHostFn(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *vm.Store,
    args: []const types.Value,
    results: []types.Value,
) @import("../../errors.zig").WasmError!void {
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const handles_ptr = args[0].i32;
    const handles_len = args[1].i32;
    const out_ptr = args[2].i32;

    if (handles_len == 0) {
        results[0] = .{ .i32 = 0 };
        return;
    }
    if (handles_ptr < 0 or handles_len < 0 or out_ptr < 0 or store.mems.items.len == 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    const count: usize = @intCast(handles_len);
    if (count > 1024) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    const h_addr: usize = @intCast(handles_ptr);
    const o_addr: usize = @intCast(out_ptr);
    const byte_len = count * 4;

    const handles = allocator.alloc(i32, count) catch return error.OutOfMemory;
    defer allocator.free(handles);
    {
        const mem = &store.mems.items[0];
        mem.shared_state.rwlock.lockShared();
        defer mem.shared_state.rwlock.unlockShared();
        if (h_addr > mem.data.len or byte_len > mem.data.len - h_addr or
            o_addr > mem.data.len or byte_len > mem.data.len - o_addr)
        {
            results[0] = .{ .i32 = -1 };
            return;
        }
        for (0..count) |i| {
            handles[i] = std.mem.readInt(i32, mem.data[h_addr + i * 4 ..][0..4], .little);
        }
    }

    const ready_flags = allocator.alloc(bool, count) catch return error.OutOfMemory;
    defer allocator.free(ready_flags);
    @memset(ready_flags, false);

    var sock_fds = std.ArrayListUnmanaged(std.posix.socket_t).empty;
    defer sock_fds.deinit(allocator);
    var sock_read = std.ArrayListUnmanaged(bool).empty;
    defer sock_read.deinit(allocator);
    var sock_write = std.ArrayListUnmanaged(bool).empty;
    defer sock_write.deinit(allocator);
    var sock_indices = std.ArrayListUnmanaged(usize).empty;
    defer sock_indices.deinit(allocator);

    const now_ns = telemetry.getNsTimestamp();
    var nearest_deadline_ms: i32 = -1;
    var ready_count: usize = 0;

    for (handles, 0..) |h, i| {
        const p = self.resources.getTyped(h, PollableResource) orelse {
            results[0] = .{ .i32 = -1 };
            return;
        };
        switch (p.kind) {
            .manual => {
                if (p.ready_flag.load(.acquire)) {
                    ready_flags[i] = true;
                    ready_count += 1;
                }
            },
            .timer => {
                if (now_ns >= p.deadline_ns) {
                    p.ready_flag.store(true, .release);
                    ready_flags[i] = true;
                    ready_count += 1;
                } else {
                    const rem_ms: i32 = @intCast(@min(@as(i128, std.math.maxInt(i32)), @divTrunc(p.deadline_ns - now_ns, 1_000_000)));
                    if (nearest_deadline_ms < 0 or rem_ms < nearest_deadline_ms) {
                        nearest_deadline_ms = rem_ms;
                    }
                }
            },
            .socket => {
                const sock_res = self.resources.getTyped(p.socket_handle, SocketResource) orelse {
                    ready_flags[i] = true;
                    ready_count += 1;
                    continue;
                };
                if (sock_res.socket.state == .closed or sock_res.socket.state == .closing or sock_res.socket.io_ready.load(.acquire)) {
                    ready_flags[i] = true;
                    ready_count += 1;
                } else {
                    sock_fds.append(allocator, sock_res.socket.fd) catch return error.OutOfMemory;
                    sock_read.append(allocator, p.want_read) catch return error.OutOfMemory;
                    sock_write.append(allocator, p.want_write) catch return error.OutOfMemory;
                    sock_indices.append(allocator, i) catch return error.OutOfMemory;
                }
            },
        }
    }

    if (sock_fds.items.len > 0) {
        const revents = allocator.alloc(u8, sock_fds.items.len) catch return error.OutOfMemory;
        defer allocator.free(revents);
        const wait_ms: i32 = if (ready_count > 0) 0 else if (nearest_deadline_ms >= 0) nearest_deadline_ms else 50;
        _ = self.event_loop.pollDescriptors(sock_fds.items, sock_read.items, sock_write.items, revents, wait_ms) catch 0;
        for (revents, sock_indices.items) |rev, orig_idx| {
            if (rev != 0 and !ready_flags[orig_idx]) {
                ready_flags[orig_idx] = true;
                ready_count += 1;
            }
        }
    } else if (ready_count == 0 and nearest_deadline_ms >= 0) {
        const capped = @min(nearest_deadline_ms, 50);
        if (capped > 0) _ = self.event_loop.poll(capped) catch {};
        const after_ns = telemetry.getNsTimestamp();
        for (handles, 0..) |h, i| {
            if (self.resources.getTyped(h, PollableResource)) |p| {
                if (p.kind == .timer and after_ns >= p.deadline_ns and !ready_flags[i]) {
                    p.ready_flag.store(true, .release);
                    ready_flags[i] = true;
                    ready_count += 1;
                }
            }
        }
    }

    {
        const mem = &store.mems.items[0];
        mem.shared_state.rwlock.lockShared();
        defer mem.shared_state.rwlock.unlockShared();
        if (o_addr > mem.data.len or byte_len > mem.data.len - o_addr) {
            results[0] = .{ .i32 = -1 };
            return;
        }
        var out_idx: usize = 0;
        for (ready_flags, 0..) |is_ready, i| {
            if (is_ready) {
                std.mem.writeInt(u32, mem.data[o_addr + out_idx * 4 ..][0..4], @intCast(i), .little);
                out_idx += 1;
            }
        }
    }

    results[0] = .{ .i32 = @intCast(ready_count) };
}
