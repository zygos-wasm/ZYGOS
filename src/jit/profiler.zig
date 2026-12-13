const std = @import("std");
const module = @import("../module.zig");

pub const MultiTierThresholds = struct {
    baseline: u32 = 10,
    optimizing: u32 = 100,
    tier3: u32 = 1000,
};

pub const HotnessProfiler = struct {
    counters: std.AutoHashMap(usize, u32),
    thresholds: MultiTierThresholds,
    mutex: module.BlockingMutex = .{},

    fn lock(self: *HotnessProfiler) void {
        self.mutex.lock();
    }

    fn unlock(self: *HotnessProfiler) void {
        self.mutex.unlock();
    }

    pub fn init(allocator: std.mem.Allocator, threshold: u32) HotnessProfiler {
        return .{
            .counters = std.AutoHashMap(usize, u32).init(allocator),
            .thresholds = .{
                .baseline = threshold,
                .optimizing = threshold *| 10,
                .tier3 = threshold *| 100,
            },
        };
    }

    pub fn initWithThresholds(allocator: std.mem.Allocator, thresholds: MultiTierThresholds) HotnessProfiler {
        return .{
            .counters = std.AutoHashMap(usize, u32).init(allocator),
            .thresholds = thresholds,
        };
    }

    pub fn deinit(self: *HotnessProfiler) void {
        self.lock();
        defer self.unlock();
        self.counters.deinit();
    }

    pub fn getCount(self: *HotnessProfiler, key: usize) u32 {
        self.lock();
        defer self.unlock();
        return self.counters.get(key) orelse 0;
    }

    pub fn increment(self: *HotnessProfiler, key: usize) !bool {
        self.lock();
        defer self.unlock();
        const res = try self.counters.getOrPut(key);
        if (!res.found_existing) {
            res.value_ptr.* = 0;
        }
        res.value_ptr.* = res.value_ptr.* +| 1;
        return res.value_ptr.* >= self.thresholds.baseline;
    }

    pub fn incrementAndCheckTier(self: *HotnessProfiler, key: usize) !?u32 {
        self.lock();
        defer self.unlock();
        const res = try self.counters.getOrPut(key);
        if (!res.found_existing) {
            res.value_ptr.* = 0;
        }
        res.value_ptr.* = res.value_ptr.* +| 1;
        const c = res.value_ptr.*;
        if (c == self.thresholds.tier3) return 3;
        if (c == self.thresholds.optimizing) return 2;
        if (c == self.thresholds.baseline) return 1;
        return null;
    }
};
