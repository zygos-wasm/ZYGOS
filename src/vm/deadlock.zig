const std = @import("std");

/// Dynamic Wait-For Graph (WFG) Guest Deadlock Detector
pub const WaitForGraph = struct {
    allocator: std.mem.Allocator,
    // Maps resource address to holder thread ID
    holders: std.AutoHashMap(u64, i32),
    // Maps waiter thread ID to address it is waiting on
    waiters: std.AutoHashMap(i32, u64),
    mutex: std.atomic.Mutex = .unlocked,

    pub fn init(allocator: std.mem.Allocator) WaitForGraph {
        return .{
            .allocator = allocator,
            .holders = std.AutoHashMap(u64, i32).init(allocator),
            .waiters = std.AutoHashMap(i32, u64).init(allocator),
        };
    }

    pub fn deinit(self: *WaitForGraph) void {
        self.holders.deinit();
        self.waiters.deinit();
    }

    fn lock(self: *WaitForGraph) void {
        while (!self.mutex.tryLock()) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *WaitForGraph) void {
        self.mutex.unlock();
    }

    pub fn recordAcquire(self: *WaitForGraph, tid: i32, address: u64) !void {
        self.lock();
        defer self.unlock();

        // Clear any wait state for this tid
        _ = self.waiters.remove(tid);
        try self.holders.put(address, tid);
    }

    pub fn recordRelease(self: *WaitForGraph, tid: i32, address: u64) void {
        self.lock();
        defer self.unlock();

        if (self.holders.get(address)) |holder| {
            if (holder == tid) {
                _ = self.holders.remove(address);
            }
        }
    }

    pub fn recordWait(self: *WaitForGraph, waiter_tid: i32, address: u64) !void {
        self.lock();
        defer self.unlock();

        try self.waiters.put(waiter_tid, address);

        // Check for cycle in the dynamic wait-for graph
        if (try self.hasCycleInternal(waiter_tid)) {
            return error.GuestDeadlockDetected;
        }
    }

    pub fn clearWait(self: *WaitForGraph, waiter_tid: i32) void {
        self.lock();
        defer self.unlock();

        _ = self.waiters.remove(waiter_tid);
    }

    fn hasCycleInternal(self: *WaitForGraph, start_tid: i32) !bool {
        var visited = std.AutoHashMap(i32, void).init(self.allocator);
        defer visited.deinit();

        var current = start_tid;
        while (true) {
            if (visited.contains(current)) {
                // We reached a previously visited node in this chain -> Deadlock cycle detected!
                return true;
            }
            try visited.put(current, {});

            // Find address current is waiting for
            const addr = self.waiters.get(current) orelse break;

            // Find thread holding addr
            const holder = self.holders.get(addr) orelse break;

            current = holder;
        }

        return false;
    }

    pub fn checkGlobalDeadlock(self: *WaitForGraph) !bool {
        self.lock();
        defer self.unlock();

        var it = self.waiters.keyIterator();
        while (it.next()) |tid_ptr| {
            if (try self.hasCycleInternal(tid_ptr.*)) {
                return true;
            }
        }
        return false;
    }
};
