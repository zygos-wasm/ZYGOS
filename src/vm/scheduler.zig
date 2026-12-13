const std = @import("std");
const module = @import("../module.zig");
const vm = @import("../vm.zig");
const Interpreter = vm.Interpreter;

pub const DeterministicThreadState = struct {
    tid: i32,
    interpreter: *Interpreter,
    logical_time: u64 = 0,
    instructions_executed: u64 = 0,
    is_blocked: bool = false,
    blocked_address: ?u64 = null,
};

pub const DeterministicGuestThreadScheduler = struct {
    allocator: std.mem.Allocator,
    threads: std.ArrayListUnmanaged(DeterministicThreadState),
    quantum: u64 = 1000,
    current_time: u64 = 0,
    mutex: module.BlockingMutex = .{},

    pub fn init(allocator: std.mem.Allocator, quantum: u64) DeterministicGuestThreadScheduler {
        return .{
            .allocator = allocator,
            .threads = .empty,
            .quantum = quantum,
            .current_time = 0,
        };
    }

    pub fn deinit(self: *DeterministicGuestThreadScheduler) void {
        self.threads.deinit(self.allocator);
    }

    pub fn registerThread(self: *DeterministicGuestThreadScheduler, tid: i32, interp: *Interpreter) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        try self.threads.append(self.allocator, .{
            .tid = tid,
            .interpreter = interp,
            .logical_time = self.current_time,
            .instructions_executed = 0,
            .is_blocked = false,
        });

        // Keep threads sorted deterministically by (logical_time, tid)
        self.sortThreads();
    }

    fn sortThreads(self: *DeterministicGuestThreadScheduler) void {
        const lessFn = struct {
            fn less(_: void, a: DeterministicThreadState, b: DeterministicThreadState) bool {
                if (a.logical_time != b.logical_time) {
                    return a.logical_time < b.logical_time;
                }
                return a.tid < b.tid;
            }
        }.less;
        std.mem.sort(DeterministicThreadState, self.threads.items, {}, lessFn);
    }

    pub fn blockThread(self: *DeterministicGuestThreadScheduler, tid: i32, address: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        for (self.threads.items) |*t| {
            if (t.tid == tid) {
                t.is_blocked = true;
                t.blocked_address = address;
                break;
            }
        }
    }

    pub fn unblockAddress(self: *DeterministicGuestThreadScheduler, address: u64, count: u32) u32 {
        self.mutex.lock();
        defer self.mutex.unlock();

        var unblocked: u32 = 0;
        for (self.threads.items) |*t| {
            if (t.is_blocked and t.blocked_address != null and t.blocked_address.? == address) {
                t.is_blocked = false;
                t.blocked_address = null;
                t.logical_time = self.current_time;
                unblocked += 1;
                if (unblocked >= count) break;
            }
        }
        self.sortThreads();
        return unblocked;
    }

    pub fn stepDeterministicQuanta(self: *DeterministicGuestThreadScheduler) !bool {
        self.mutex.lock();

        var next_idx: ?usize = null;
        for (self.threads.items, 0..) |t, idx| {
            if (!t.is_blocked) {
                next_idx = idx;
                break;
            }
        }

        if (next_idx == null) {
            self.mutex.unlock();
            return false; // All threads blocked or done
        }

        const idx = next_idx.?;
        const target_tid = self.threads.items[idx].tid;
        const task = self.threads.items[idx].interpreter;
        self.mutex.unlock();

        const old_deadline = task.store.epoch_deadline;
        task.store.epoch_deadline = task.store.epoch + self.quantum;
        const jump_table = task.suspended_jump_table orelse return error.ValidationError;

        const run_res = task.run(
            task.suspended_code,
            jump_table,
            task.suspended_results_len,
        );

        task.store.epoch_deadline = old_deadline;

        self.mutex.lock();
        defer self.mutex.unlock();

        var found_idx: ?usize = null;
        for (self.threads.items, 0..) |*t, i| {
            if (t.tid == target_tid) {
                found_idx = i;
                t.instructions_executed += self.quantum;
                t.logical_time += 1;
                break;
            }
        }
        self.current_time += 1;

        if (run_res) |_| {
            if (found_idx) |fi| {
                _ = self.threads.orderedRemove(fi);
            }
        } else |err| {
            if (err == error.Suspended or err == error.EpochDeadlineExceeded) {
                self.sortThreads();
            } else {
                return err;
            }
        }

        return self.threads.items.len > 0;
    }
};
