const std = @import("std");
const builtin = @import("builtin");
const BlockingMutex = @import("../module.zig").BlockingMutex;
const Interpreter = @import("interpreter.zig").Interpreter;
const Value = @import("../types.zig").Value;

pub const RecordReplayMode = enum {
    none,
    record,
    replay,
};

pub const EventType = enum(u8) {
    wasi_clock = 1,
    wasi_random = 2,
    wasi_read = 3,
    thread_switch = 4,
};

pub const EventItem = union(EventType) {
    wasi_clock: struct {
        time: u64,
    },
    wasi_random: struct {
        bytes: []const u8,
    },
    wasi_read: struct {
        fd: i32,
        bytes: []const u8,
    },
    thread_switch: struct {
        tid: i32,
        steps: u32,
    },
};

pub const RecordReplayManager = struct {
    mode: RecordReplayMode = .none,
    allocator: std.mem.Allocator,
    events: std.ArrayList(EventItem) = .empty,
    current_replay_idx: usize = 0,

    // Concurrency scheduling synchronization
    mutex: BlockingMutex = .{},
    global_run_lock: BlockingMutex = .{},
    sched_seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    record_error: ?std.mem.Allocator.Error = null,

    // Recording tracking
    current_tid: i32 = -1,
    steps_since_switch: u32 = 0,
    slice_limit: u32 = 500, // Switch thread every 500 steps

    // Replay tracking
    active_tid_replay: i32 = -1,
    steps_left_replay: u32 = 0,
    replay_completed: bool = false,

    pub fn init(allocator: std.mem.Allocator, mode: RecordReplayMode) !*RecordReplayManager {
        const self = try allocator.create(RecordReplayManager);
        self.* = .{
            .mode = mode,
            .allocator = allocator,
        };
        return self;
    }

    pub fn deinit(self: *RecordReplayManager) void {
        for (self.events.items) |event| {
            switch (event) {
                .wasi_random => |r| self.allocator.free(r.bytes),
                .wasi_read => |r| self.allocator.free(r.bytes),
                else => {},
            }
        }
        self.events.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn wakeSchedChange(self: *RecordReplayManager) void {
        _ = self.sched_seq.fetchAdd(1, .release);
        if (comptime builtin.os.tag == .linux) {
            _ = std.os.linux.syscall6(
                std.os.linux.SYS.futex,
                @intFromPtr(&self.sched_seq.raw),
                1,
                @as(usize, std.math.maxInt(i32)),
                0,
                0,
                0,
            );
        } else if (comptime builtin.os.tag == .windows) {
            std.os.windows.ntdll.RtlWakeAddressAll(&self.sched_seq.raw);
        }
    }

    fn waitSchedChange(self: *RecordReplayManager, seen_seq: u32) void {
        if (self.sched_seq.load(.acquire) != seen_seq) return;
        if (comptime builtin.os.tag == .linux) {
            _ = std.os.linux.syscall6(
                std.os.linux.SYS.futex,
                @intFromPtr(&self.sched_seq.raw),
                0,
                seen_seq,
                0,
                0,
                0,
            );
        } else if (comptime builtin.os.tag == .windows) {
            var expected = seen_seq;
            _ = std.os.windows.ntdll.RtlWaitOnAddress(&self.sched_seq.raw, &expected, @sizeOf(u32), null);
        } else {
            std.Thread.yield() catch {};
        }
    }

    pub fn addEvent(self: *RecordReplayManager, event: EventItem) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.events.append(self.allocator, event);
    }

    // Binary Serialization / Deserialization
    pub fn saveToFile(self: *RecordReplayManager, path: []const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.record_error) |err| return err;

        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(self.allocator);

        // Magic header
        try buf.appendSlice(self.allocator, "ZWTR");

        // Version (u32)
        var u32_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &u32_buf, 1, .little);
        try buf.appendSlice(self.allocator, &u32_buf);

        // Event count (u32)
        std.mem.writeInt(u32, &u32_buf, @intCast(self.events.items.len), .little);
        try buf.appendSlice(self.allocator, &u32_buf);

        for (self.events.items) |event| {
            try buf.append(self.allocator, @backingInt(event));
            switch (event) {
                .wasi_clock => |c| {
                    var u64_buf: [8]u8 = undefined;
                    std.mem.writeInt(u64, &u64_buf, c.time, .little);
                    try buf.appendSlice(self.allocator, &u64_buf);
                },
                .wasi_random => |r| {
                    std.mem.writeInt(u32, &u32_buf, @intCast(r.bytes.len), .little);
                    try buf.appendSlice(self.allocator, &u32_buf);
                    try buf.appendSlice(self.allocator, r.bytes);
                },
                .wasi_read => |r| {
                    var i32_buf: [4]u8 = undefined;
                    std.mem.writeInt(i32, &i32_buf, r.fd, .little);
                    try buf.appendSlice(self.allocator, &i32_buf);

                    std.mem.writeInt(u32, &u32_buf, @intCast(r.bytes.len), .little);
                    try buf.appendSlice(self.allocator, &u32_buf);
                    try buf.appendSlice(self.allocator, r.bytes);
                },
                .thread_switch => |ts| {
                    var i32_buf: [4]u8 = undefined;
                    std.mem.writeInt(i32, &i32_buf, ts.tid, .little);
                    try buf.appendSlice(self.allocator, &i32_buf);

                    std.mem.writeInt(u32, &u32_buf, ts.steps, .little);
                    try buf.appendSlice(self.allocator, &u32_buf);
                },
            }
        }

        const file = try std.Io.Dir.cwd().createFile(std.Options.debug_io, path, .{});
        defer file.close(std.Options.debug_io);
        try file.writeStreamingAll(std.Options.debug_io, buf.items);
    }

    pub fn loadFromFile(self: *RecordReplayManager, path: []const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        for (self.events.items) |event| {
            switch (event) {
                .wasi_random => |r| self.allocator.free(r.bytes),
                .wasi_read => |r| self.allocator.free(r.bytes),
                else => {},
            }
        }
        self.events.clearAndFree(self.allocator);

        const data = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, path, self.allocator, std.Io.Limit.limited(1024 * 1024 * 10));
        defer self.allocator.free(data);

        var reader = SliceReader{ .data = data };

        var header: [4]u8 = undefined;
        try reader.readNoEof(&header);
        if (!std.mem.eql(u8, &header, "ZWTR")) return error.InvalidTraceHeader;

        const version = try reader.readInt(u32, .little);
        if (version != 1) return error.UnsupportedTraceVersion;

        const event_count = try reader.readInt(u32, .little);
        var i: u32 = 0;
        while (i < event_count) : (i += 1) {
            const tag_byte = try reader.readByte();
            if (tag_byte < 1 or tag_byte > 4) return error.InvalidTraceTag;
            const tag: EventType = @fromBackingInt(@intCast(tag_byte));
            switch (tag) {
                .wasi_clock => {
                    const time = try reader.readInt(u64, .little);
                    try self.events.append(self.allocator, .{ .wasi_clock = .{ .time = time } });
                },
                .wasi_random => {
                    const len = try reader.readInt(u32, .little);
                    if (len > 1024 * 1024) return error.InvalidTraceData;
                    const bytes = try self.allocator.alloc(u8, len);
                    errdefer self.allocator.free(bytes);
                    try reader.readNoEof(bytes);
                    try self.events.append(self.allocator, .{ .wasi_random = .{ .bytes = bytes } });
                },
                .wasi_read => {
                    const fd = try reader.readInt(i32, .little);
                    const len = try reader.readInt(u32, .little);
                    if (len > 1024 * 1024) return error.InvalidTraceData;
                    const bytes = try self.allocator.alloc(u8, len);
                    errdefer self.allocator.free(bytes);
                    try reader.readNoEof(bytes);
                    try self.events.append(self.allocator, .{ .wasi_read = .{ .fd = fd, .bytes = bytes } });
                },
                .thread_switch => {
                    const tid = try reader.readInt(i32, .little);
                    const steps = try reader.readInt(u32, .little);
                    try self.events.append(self.allocator, .{ .thread_switch = .{ .tid = tid, .steps = steps } });
                },
            }
        }
        self.current_replay_idx = 0;
    }

    // Intercept Hooks
    pub fn enterInterpreter(self: *RecordReplayManager, interp: *Interpreter) void {
        if (self.mode == .none) return;
        self.global_run_lock.lock();
        if (self.mode == .record) {
            self.mutex.lock();
            self.current_tid = interp.thread_id;
            self.mutex.unlock();
        }
    }

    pub fn exitInterpreter(self: *RecordReplayManager, interp: *Interpreter) void {
        if (self.mode == .none) return;
        if (self.mode == .record) {
            self.mutex.lock();
            if (self.steps_since_switch > 0) {
                self.events.append(self.allocator, .{ .thread_switch = .{ .tid = interp.thread_id, .steps = self.steps_since_switch } }) catch |err| {
                    if (self.record_error == null) self.record_error = err;
                };
                self.steps_since_switch = 0;
            }
            self.mutex.unlock();
        } else if (self.mode == .replay) {
            self.mutex.lock();
            if (self.current_replay_idx >= self.events.items.len and self.steps_left_replay == 0) {
                self.replay_completed = true;
            }
            self.mutex.unlock();
            self.wakeSchedChange();
        }
        self.global_run_lock.unlock();
    }

    pub fn onInstruction(self: *RecordReplayManager, interp: *Interpreter) std.mem.Allocator.Error!void {
        if (self.mode == .none) return;

        if (self.mode == .record) {
            var should_yield = false;
            self.mutex.lock();
            if (self.record_error) |err| {
                self.mutex.unlock();
                return err;
            }
            self.steps_since_switch += 1;
            if (self.steps_since_switch >= self.slice_limit) {
                self.events.append(self.allocator, .{ .thread_switch = .{ .tid = interp.thread_id, .steps = self.steps_since_switch } }) catch |err| {
                    self.record_error = err;
                    self.mutex.unlock();
                    return err;
                };
                self.steps_since_switch = 0;
                should_yield = true;
            }
            self.mutex.unlock();

            if (should_yield) {
                self.global_run_lock.unlock();
                std.Thread.yield() catch {};
                self.global_run_lock.lock();
                self.mutex.lock();
                self.current_tid = interp.thread_id;
                self.mutex.unlock();
            }
        } else if (self.mode == .replay) {
            while (true) {
                self.mutex.lock();
                if (self.steps_left_replay > 0 and self.active_tid_replay == interp.thread_id) {
                    self.steps_left_replay -= 1;
                    const slice_done = (self.steps_left_replay == 0);
                    if (slice_done and self.current_replay_idx >= self.events.items.len) {
                        self.replay_completed = true;
                    }
                    self.mutex.unlock();
                    if (slice_done) {
                        self.wakeSchedChange();
                        self.global_run_lock.unlock();
                        std.Thread.yield() catch {};
                        self.global_run_lock.lock();
                    }
                    break;
                }

                if (self.steps_left_replay == 0) {
                    if (self.current_replay_idx >= self.events.items.len) {
                        self.replay_completed = true;
                        self.mutex.unlock();
                        self.wakeSchedChange();
                        break;
                    }

                    const event = self.events.items[self.current_replay_idx];
                    if (event == .thread_switch) {
                        self.current_replay_idx += 1;
                        self.active_tid_replay = event.thread_switch.tid;
                        self.steps_left_replay = event.thread_switch.steps;
                        self.mutex.unlock();
                        self.wakeSchedChange();
                        continue;
                    } else {
                        self.mutex.unlock();
                        break;
                    }
                }

                const seen_seq = self.sched_seq.load(.acquire);
                self.mutex.unlock();
                self.global_run_lock.unlock();
                self.waitSchedChange(seen_seq);
                self.global_run_lock.lock();
            }
        }
    }

    // WASI Interceptions
    pub fn recordWasiCallStart(self: *RecordReplayManager, interp: *Interpreter) void {
        if (self.mode != .record) return;
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.steps_since_switch > 0) {
            self.events.append(self.allocator, .{ .thread_switch = .{ .tid = interp.thread_id, .steps = self.steps_since_switch } }) catch |err| {
                if (self.record_error == null) self.record_error = err;
                return;
            };
            self.steps_since_switch = 0;
        }
    }

    pub fn recordClock(self: *RecordReplayManager, time: u64) !void {
        if (self.mode != .record) return;
        try self.addEvent(.{ .wasi_clock = .{ .time = time } });
    }

    pub fn replayClock(self: *RecordReplayManager) !u64 {
        self.mutex.lock();
        defer self.mutex.unlock();

        while (self.current_replay_idx < self.events.items.len) {
            const event = self.events.items[self.current_replay_idx];
            if (event == .wasi_clock) {
                self.current_replay_idx += 1;
                return event.wasi_clock.time;
            } else if (event == .thread_switch) {
                self.active_tid_replay = event.thread_switch.tid;
                self.steps_left_replay = event.thread_switch.steps;
                self.current_replay_idx += 1;
                self.wakeSchedChange();
                continue;
            } else {
                return error.ReplayClockDivergence;
            }
        }
        return error.ReplayClockEnd;
    }

    pub fn recordRandom(self: *RecordReplayManager, bytes: []const u8) !void {
        if (self.mode != .record) return;
        const copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(copy);
        try self.addEvent(.{ .wasi_random = .{ .bytes = copy } });
    }

    pub fn replayRandom(self: *RecordReplayManager, out_bytes: []u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        while (self.current_replay_idx < self.events.items.len) {
            const event = self.events.items[self.current_replay_idx];
            if (event == .wasi_random) {
                self.current_replay_idx += 1;
                if (event.wasi_random.bytes.len != out_bytes.len) return error.ReplayRandomLenMismatch;
                @memcpy(out_bytes, event.wasi_random.bytes);
                return;
            } else if (event == .thread_switch) {
                self.active_tid_replay = event.thread_switch.tid;
                self.steps_left_replay = event.thread_switch.steps;
                self.current_replay_idx += 1;
                self.wakeSchedChange();
                continue;
            } else {
                return error.ReplayRandomDivergence;
            }
        }
        return error.ReplayRandomEnd;
    }

    pub fn recordRead(self: *RecordReplayManager, fd: i32, bytes: []const u8) !void {
        if (self.mode != .record) return;
        const copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(copy);
        try self.addEvent(.{ .wasi_read = .{ .fd = fd, .bytes = copy } });
    }

    pub fn replayRead(self: *RecordReplayManager, fd: i32, out_bytes: []u8) !usize {
        self.mutex.lock();
        defer self.mutex.unlock();

        while (self.current_replay_idx < self.events.items.len) {
            const event = self.events.items[self.current_replay_idx];
            if (event == .wasi_read) {
                self.current_replay_idx += 1;
                if (event.wasi_read.fd != fd) return error.ReplayReadFdMismatch;
                const copy_len = @min(out_bytes.len, event.wasi_read.bytes.len);
                @memcpy(out_bytes[0..copy_len], event.wasi_read.bytes[0..copy_len]);
                return copy_len;
            } else if (event == .thread_switch) {
                self.active_tid_replay = event.thread_switch.tid;
                self.steps_left_replay = event.thread_switch.steps;
                self.current_replay_idx += 1;
                self.wakeSchedChange();
                continue;
            } else {
                return error.ReplayReadDivergence;
            }
        }
        return error.ReplayReadEnd;
    }
};

const SliceReader = struct {
    data: []const u8,
    cursor: usize = 0,

    pub fn readByte(self: *SliceReader) !u8 {
        if (self.cursor >= self.data.len) return error.EndOfStream;
        const val = self.data[self.cursor];
        self.cursor += 1;
        return val;
    }

    pub fn readNoEof(self: *SliceReader, buf: []u8) !void {
        const res = @addWithOverflow(self.cursor, buf.len);
        if (res[1] != 0 or res[0] > self.data.len) return error.EndOfStream;
        @memcpy(buf, self.data[self.cursor..res[0]]);
        self.cursor = res[0];
    }

    pub fn readInt(self: *SliceReader, comptime T: type, endian: std.lang.Endian) !T {
        const size = @divExact(@typeInfo(T).int.bits, 8);
        var buf: [size]u8 = undefined;
        try self.readNoEof(&buf);
        return std.mem.readInt(T, &buf, endian);
    }
};
