const std = @import("std");
const module = @import("../module.zig");

/// Stop-The-World GC Synchronizer:
/// Coordinates global thread pauses across all active execution threads for full GC collection sweeps
/// using OS futex sleep/wake primitives with acquire/release memory ordering.
pub const StwSynchronizer = struct {
    requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    pause_word: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    threads_paused: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    total_threads: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn init() StwSynchronizer {
        return .{};
    }

    /// Registers a new active thread in the STW coordinator
    pub fn registerThread(self: *StwSynchronizer) void {
        _ = self.total_threads.fetchAdd(1, .acq_rel);
    }

    /// Unregisters a thread on termination and notifies coordinator if waiting
    pub fn unregisterThread(self: *StwSynchronizer) void {
        var cur = self.total_threads.load(.acquire);
        while (cur > 0) {
            if (self.total_threads.cmpxchgWeak(cur, cur - 1, .acq_rel, .acquire)) |actual| {
                cur = actual;
            } else {
                break;
            }
        }
        module.futexWake(&self.threads_paused, true);
    }

    /// Acquires a cooperative Stop-The-World pause if any mutator threads are registered.
    pub fn beginPause(self: *StwSynchronizer, caller_is_registered: bool) bool {
        if (self.total_threads.load(.acquire) == 0) return false;
        while (true) {
            while (true) {
                const paused = self.threads_paused.load(.acquire);
                if (paused == 0) break;
                if (self.pause_word.load(.acquire) != 0) {
                    self.yieldIfRequested();
                } else {
                    module.futexWait(&self.threads_paused, paused);
                }
            }
            if (self.total_threads.load(.acquire) == 0) return false;
            if (self.pause_word.cmpxchgStrong(0, 1, .acq_rel, .monotonic) == null) break;
            self.yieldIfRequested();
        }
        self.requested.store(true, .release);
        if (caller_is_registered) {
            _ = self.threads_paused.fetchAdd(1, .acq_rel);
            module.futexWake(&self.threads_paused, true);
        }
        self.waitForAllPaused();
        return true;
    }

    /// Releases a cooperative Stop-The-World pause started by `beginPause`.
    pub fn endPause(self: *StwSynchronizer, caller_is_registered: bool) void {
        if (caller_is_registered) {
            _ = self.threads_paused.fetchSub(1, .acq_rel);
            module.futexWake(&self.threads_paused, true);
        }
        self.resumeAll();
    }

    /// Triggers a global Stop-The-World pause request
    pub fn requestPause(self: *StwSynchronizer) void {
        self.requested.store(true, .release);
        self.pause_word.store(1, .release);
    }

    /// Blocks the GC coordinator until all registered threads have reached a safepoint
    pub fn waitForAllPaused(self: *StwSynchronizer) void {
        while (true) {
            const total = self.total_threads.load(.acquire);
            const paused = self.threads_paused.load(.acquire);
            if (paused >= total) break;
            module.futexWait(&self.threads_paused, paused);
        }
    }

    /// Safepoint check called by active VM threads
    pub fn yieldIfRequested(self: *StwSynchronizer) void {
        if (self.pause_word.load(.acquire) != 0) {
            _ = self.threads_paused.fetchAdd(1, .acq_rel);
            module.futexWake(&self.threads_paused, true);
            defer {
                _ = self.threads_paused.fetchSub(1, .acq_rel);
                module.futexWake(&self.threads_paused, true);
            }
            while (self.pause_word.load(.acquire) != 0) {
                module.futexWait(&self.pause_word, 1);
            }
        }
    }

    /// Resumes all paused threads after GC sweep completes
    pub fn resumeAll(self: *StwSynchronizer) void {
        self.requested.store(false, .release);
        self.pause_word.store(0, .release);
        module.futexWake(&self.pause_word, true);
    }
};

test "StwSynchronizer: pause, waitForAllPaused, and resume across threads" {
    var stw = StwSynchronizer.init();
    stw.registerThread();

    var entered = std.atomic.Value(bool).init(false);
    var finished = std.atomic.Value(bool).init(false);

    const Worker = struct {
        fn run(s: *StwSynchronizer, e: *std.atomic.Value(bool), f: *std.atomic.Value(bool)) void {
            while (!s.requested.load(.acquire)) {
                std.atomic.spinLoopHint();
            }
            e.store(true, .release);
            s.yieldIfRequested();
            f.store(true, .release);
            s.unregisterThread();
        }
    };

    const t = try std.Thread.spawn(.{}, Worker.run, .{ &stw, &entered, &finished });
    stw.requestPause();
    stw.waitForAllPaused();
    try std.testing.expect(entered.load(.acquire));
    try std.testing.expect(!finished.load(.acquire));

    stw.resumeAll();
    t.join();
    try std.testing.expect(finished.load(.acquire));
}
