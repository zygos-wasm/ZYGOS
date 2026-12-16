const std = @import("std");
const builtin = @import("builtin");
const BlockingMutex = @import("../module.zig").BlockingMutex;

/// Michael-Scott Lock-Free Queue Node
pub fn Node(comptime T: type) type {
    return struct {
        value: ?T = null,
        next: std.atomic.Value(?*Node(T)) = std.atomic.Value(?*Node(T)).init(null),
        retired_next: ?*Node(T) = null,
    };
}

/// Michael-Scott Lock-Free Queue for WASI Thread Message Passing with Hazard Pointer Reclamation
pub fn MichaelScottQueue(comptime T: type) type {
    return struct {
        const Self = @This();
        const NodeType = Node(T);
        const MAX_HAZARD_SLOTS: usize = 256;

        const HazardSlot = struct {
            in_use: std.atomic.Value(bool) align(64) = std.atomic.Value(bool).init(false),
            hp0: std.atomic.Value(?*NodeType) = std.atomic.Value(?*NodeType).init(null),
            hp1: std.atomic.Value(?*NodeType) = std.atomic.Value(?*NodeType).init(null),
            next_extra: ?*HazardSlot = null,
        };

        allocator: std.mem.Allocator,
        head: std.atomic.Value(*NodeType) align(64),
        tail: std.atomic.Value(*NodeType) align(64),
        hp_slots: []HazardSlot,
        extra_slots: std.atomic.Value(?*HazardSlot) align(64) = std.atomic.Value(?*HazardSlot).init(null),
        reclaim_mutex: BlockingMutex align(64) = .{},
        retired_head: ?*NodeType = null,
        retired_count: usize = 0,
        reclaim_threshold: usize = 64,

        pub fn init(allocator: std.mem.Allocator) !Self {
            const dummy = try allocator.create(NodeType);
            errdefer allocator.destroy(dummy);
            dummy.* = .{ .value = null, .next = std.atomic.Value(?*NodeType).init(null), .retired_next = null };

            const slots = try allocator.alloc(HazardSlot, MAX_HAZARD_SLOTS);
            for (slots) |*s| s.* = .{};

            return .{
                .allocator = allocator,
                .head = std.atomic.Value(*NodeType).init(dummy),
                .tail = std.atomic.Value(*NodeType).init(dummy),
                .hp_slots = slots,
            };
        }

        pub fn deinit(self: *Self) void {
            while (self.dequeue()) |_| {}
            const dummy = self.head.load(.monotonic);
            self.allocator.destroy(dummy);

            self.reclaim_mutex.lock();
            var cur = self.retired_head;
            self.retired_head = null;
            self.retired_count = 0;
            self.reclaim_mutex.unlock();

            while (cur) |node| {
                const next = node.retired_next;
                self.allocator.destroy(node);
                cur = next;
            }

            var extra = self.extra_slots.load(.acquire);
            while (extra) |slot| {
                const next = slot.next_extra;
                self.allocator.destroy(slot);
                extra = next;
            }
            self.allocator.free(self.hp_slots);
        }

        fn acquireSlot(self: *Self) !*HazardSlot {
            for (self.hp_slots) |*slot| {
                if (!slot.in_use.load(.monotonic)) {
                    if (slot.in_use.cmpxchgStrong(false, true, .acquire, .monotonic) == null) {
                        return slot;
                    }
                }
            }
            var cur = self.extra_slots.load(.acquire);
            while (cur) |slot| {
                if (!slot.in_use.load(.monotonic)) {
                    if (slot.in_use.cmpxchgStrong(false, true, .acquire, .monotonic) == null) {
                        return slot;
                    }
                }
                cur = slot.next_extra;
            }
            const overflow_slot = try self.allocator.create(HazardSlot);
            overflow_slot.* = .{ .in_use = std.atomic.Value(bool).init(true) };
            while (true) {
                const head_extra = self.extra_slots.load(.acquire);
                overflow_slot.next_extra = head_extra;
                if (self.extra_slots.cmpxchgWeak(head_extra, overflow_slot, .release, .acquire) == null) {
                    return overflow_slot;
                }
            }
        }

        fn releaseSlot(_: *Self, slot: *HazardSlot) void {
            slot.hp0.store(null, .release);
            slot.hp1.store(null, .release);
            slot.in_use.store(false, .release);
        }

        fn isHazardProtected(self: *const Self, target: *NodeType) bool {
            for (self.hp_slots) |*slot| {
                if (slot.hp0.load(.seq_cst) == target or slot.hp1.load(.seq_cst) == target) {
                    return true;
                }
            }
            var cur = self.extra_slots.load(.seq_cst);
            while (cur) |slot| {
                if (slot.hp0.load(.seq_cst) == target or slot.hp1.load(.seq_cst) == target) {
                    return true;
                }
                cur = slot.next_extra;
            }
            return false;
        }

        fn retireNode(self: *Self, node: *NodeType) void {
            self.reclaim_mutex.lock();
            node.retired_next = self.retired_head;
            self.retired_head = node;
            self.retired_count += 1;

            if (self.retired_count >= self.reclaim_threshold) {
                var list = self.retired_head;
                self.retired_head = null;
                const before_count = self.retired_count;
                self.retired_count = 0;

                while (list) |curr| {
                    const next = curr.retired_next;
                    if (self.isHazardProtected(curr)) {
                        curr.retired_next = self.retired_head;
                        self.retired_head = curr;
                        self.retired_count += 1;
                    } else {
                        self.allocator.destroy(curr);
                    }
                    list = next;
                }

                if (self.retired_count * 2 > before_count and self.reclaim_threshold < 4096) {
                    self.reclaim_threshold *= 2;
                } else if (self.retired_count < 32) {
                    self.reclaim_threshold = 64;
                }
            }
            self.reclaim_mutex.unlock();
        }

        pub fn enqueue(self: *Self, val: T) !void {
            const new_node = try self.allocator.create(NodeType);
            errdefer self.allocator.destroy(new_node);
            new_node.* = .{ .value = val, .next = std.atomic.Value(?*NodeType).init(null), .retired_next = null };

            const slot = try self.acquireSlot();
            defer self.releaseSlot(slot);

            while (true) {
                const tail_ptr = self.tail.load(.acquire);
                slot.hp0.store(tail_ptr, .seq_cst);
                if (tail_ptr != self.tail.load(.seq_cst)) continue;
                const next_ptr = tail_ptr.next.load(.acquire);

                if (tail_ptr == self.tail.load(.acquire)) {
                    if (next_ptr == null) {
                        if (tail_ptr.next.cmpxchgWeak(null, new_node, .acq_rel, .acquire) == null) {
                            _ = self.tail.cmpxchgStrong(tail_ptr, new_node, .acq_rel, .acquire);
                            return;
                        }
                    } else {
                        _ = self.tail.cmpxchgStrong(tail_ptr, next_ptr.?, .acq_rel, .acquire);
                    }
                }
            }
        }

        pub fn dequeue(self: *Self) ?T {
            const slot = self.acquireSlot() catch return null;
            defer self.releaseSlot(slot);

            while (true) {
                const head_ptr = self.head.load(.acquire);
                slot.hp0.store(head_ptr, .seq_cst);
                if (head_ptr != self.head.load(.seq_cst)) continue;
                const tail_ptr = self.tail.load(.acquire);
                const next_ptr = head_ptr.next.load(.acquire);

                if (head_ptr == self.head.load(.acquire)) {
                    if (head_ptr == tail_ptr) {
                        if (next_ptr == null) return null;
                        _ = self.tail.cmpxchgStrong(tail_ptr, next_ptr.?, .acq_rel, .acquire);
                    } else {
                        if (next_ptr) |next_node| {
                            slot.hp1.store(next_node, .seq_cst);
                            if (head_ptr != self.head.load(.seq_cst) or head_ptr.next.load(.seq_cst) != next_node) continue;
                            const val = next_node.value;
                            if (self.head.cmpxchgStrong(head_ptr, next_node, .seq_cst, .acquire) == null) {
                                next_node.value = null;
                                slot.hp0.store(null, .release);
                                slot.hp1.store(null, .release);
                                self.retireNode(head_ptr);
                                return val;
                            }
                        }
                    }
                }
            }
        }
    };
}

/// Lock-Free Hash Table for Parallel Resource Handle Management
pub fn LockFreeHashTable(comptime K: type, comptime V: type) type {
    return struct {
        const Self = @This();
        const SlotState = enum(u32) { empty = 0, busy = 1, valid = 2, tombstone = 3 };

        pub const Entry = struct {
            key: K,
            value: V,
            state: std.atomic.Value(SlotState) align(64) = std.atomic.Value(SlotState).init(.empty),
            seq: @import("atomic64.zig").AtomicU64 = @import("atomic64.zig").AtomicU64.init(0),
        };

        entries: []Entry,
        allocator: std.mem.Allocator,
        capacity: usize,

        pub fn init(allocator: std.mem.Allocator, capacity: usize) !Self {
            if (capacity == 0) return error.InvalidCapacity;
            const entries = try allocator.alloc(Entry, capacity);
            for (entries) |*entry| {
                entry.state = std.atomic.Value(SlotState).init(.empty);
                entry.seq = @import("atomic64.zig").AtomicU64.init(0);
            }
            return .{
                .entries = entries,
                .allocator = allocator,
                .capacity = capacity,
            };
        }

        pub fn deinit(self: *Self) void {
            self.allocator.free(self.entries);
        }

        fn hashKey(key: K) usize {
            var hasher = std.hash.Wyhash.init(0);
            std.hash.autoHash(&hasher, key);
            return @intCast(hasher.final());
        }

        fn atomicWriteBytes(comptime Type: type, dst: *Type, val: Type) void {
            if (comptime @sizeOf(Type) == 0) return;
            var src_buf: [@sizeOf(Type)]u8 = undefined;
            @memcpy(&src_buf, std.mem.asBytes(&val));
            const dst_bytes: [*]u8 = @ptrCast(dst);
            for (0..@sizeOf(Type)) |idx| {
                @atomicStore(u8, &dst_bytes[idx], src_buf[idx], .release);
            }
        }

        fn atomicReadBytes(comptime Type: type, src: *const Type) Type {
            if (comptime @sizeOf(Type) == 0) return undefined;
            var out: Type = undefined;
            const src_bytes: [*]const u8 = @ptrCast(src);
            const out_bytes: [*]u8 = @ptrCast(&out);
            for (0..@sizeOf(Type)) |idx| {
                out_bytes[idx] = @atomicLoad(u8, &src_bytes[idx], .acquire);
            }
            return out;
        }

        pub fn put(self: *Self, key: K, val: V) !bool {
            const h = hashKey(key);
            var attempts: usize = 0;
            while (attempts < 4) : (attempts += 1) {
                var first_tombstone: ?usize = null;
                var restart = false;
                var i: usize = 0;
                while (i < self.capacity) : (i += 1) {
                    const idx = (h + i) % self.capacity;
                    const slot = &self.entries[idx];

                    while (true) {
                        const s1 = slot.seq.load(.acquire);
                        const state = slot.state.load(.acquire);
                        if (state == .empty) {
                            const target_idx = first_tombstone orelse idx;
                            const target_slot = &self.entries[target_idx];
                            const expected_state: SlotState = if (first_tombstone != null) .tombstone else .empty;
                            if (target_slot.state.cmpxchgStrong(expected_state, .busy, .acq_rel, .acquire) == null) {
                                _ = target_slot.seq.fetchAdd(1, .acq_rel);
                                atomicWriteBytes(K, &target_slot.key, key);
                                atomicWriteBytes(V, &target_slot.value, val);
                                _ = target_slot.seq.fetchAdd(1, .release);
                                target_slot.state.store(.valid, .release);
                                return true;
                            }
                            if (first_tombstone != null) {
                                restart = true;
                                break;
                            }
                            continue;
                        } else if (state == .tombstone) {
                            if (first_tombstone == null) first_tombstone = idx;
                            break;
                        } else if (state == .busy or (s1 & 1) != 0) {
                            std.atomic.spinLoopHint();
                            continue;
                        } else {
                            const slot_key = atomicReadBytes(K, &slot.key);
                            const s2 = slot.seq.load(.acquire);
                            if (s1 != s2 or slot.state.load(.acquire) != .valid) continue;
                            if (std.meta.eql(slot_key, key)) {
                                if (slot.state.cmpxchgStrong(.valid, .busy, .acq_rel, .acquire) == null) {
                                    _ = slot.seq.fetchAdd(1, .acq_rel);
                                    atomicWriteBytes(V, &slot.value, val);
                                    _ = slot.seq.fetchAdd(1, .release);
                                    slot.state.store(.valid, .release);
                                    return true;
                                }
                                continue;
                            }
                            break;
                        }
                    }
                    if (restart) break;
                }
                if (restart) continue;

                if (first_tombstone) |t_idx| {
                    const t_slot = &self.entries[t_idx];
                    while (t_slot.state.cmpxchgStrong(.tombstone, .busy, .acq_rel, .acquire) != null) {
                        const s = t_slot.state.load(.acquire);
                        if (s != .busy) break;
                        std.atomic.spinLoopHint();
                    } else {
                        _ = t_slot.seq.fetchAdd(1, .acq_rel);
                        atomicWriteBytes(K, &t_slot.key, key);
                        atomicWriteBytes(V, &t_slot.value, val);
                        _ = t_slot.seq.fetchAdd(1, .release);
                        t_slot.state.store(.valid, .release);
                        return true;
                    }
                    continue;
                }
                break;
            }
            return error.TableFull;
        }

        pub fn get(self: *Self, key: K) ?V {
            const h = hashKey(key);
            var i: usize = 0;
            while (i < self.capacity) : (i += 1) {
                const idx = (h + i) % self.capacity;
                const slot = &self.entries[idx];

                while (true) {
                    const s1 = slot.seq.load(.acquire);
                    const state = slot.state.load(.acquire);
                    if (state == .empty) return null;
                    if (state == .tombstone) break;
                    if (state == .busy or (s1 & 1) != 0) {
                        std.atomic.spinLoopHint();
                        continue;
                    }
                    const slot_key = atomicReadBytes(K, &slot.key);
                    const slot_val = atomicReadBytes(V, &slot.value);
                    const s2 = slot.seq.load(.acquire);
                    if (s1 != s2 or slot.state.load(.acquire) != .valid) continue;
                    if (std.meta.eql(slot_key, key)) {
                        return slot_val;
                    }
                    break;
                }
            }
            return null;
        }

        pub fn remove(self: *Self, key: K) bool {
            const h = hashKey(key);
            var i: usize = 0;
            while (i < self.capacity) : (i += 1) {
                const idx = (h + i) % self.capacity;
                const slot = &self.entries[idx];

                while (true) {
                    const s1 = slot.seq.load(.acquire);
                    const state = slot.state.load(.acquire);
                    if (state == .empty) return false;
                    if (state == .tombstone) break;
                    if (state == .busy or (s1 & 1) != 0) {
                        std.atomic.spinLoopHint();
                        continue;
                    }
                    const slot_key = atomicReadBytes(K, &slot.key);
                    const s2 = slot.seq.load(.acquire);
                    if (s1 != s2 or slot.state.load(.acquire) != .valid) continue;
                    if (!std.meta.eql(slot_key, key)) break;
                    if (slot.state.cmpxchgStrong(.valid, .busy, .acq_rel, .acquire) == null) {
                        _ = slot.seq.fetchAdd(1, .acq_rel);
                        slot.state.store(.tombstone, .release);
                        _ = slot.seq.fetchAdd(1, .release);
                        return true;
                    }
                }
            }
            return false;
        }
    };
}

fn monotonicNowNs() u64 {
    if (comptime builtin.os.tag == .linux) {
        var ts: std.os.linux.timespec = undefined;
        _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
        return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
    } else if (comptime builtin.os.tag == .windows) {
        var counter: std.os.windows.LARGE_INTEGER = undefined;
        var freq: std.os.windows.LARGE_INTEGER = undefined;
        _ = std.os.windows.ntdll.RtlQueryPerformanceCounter(&counter);
        _ = std.os.windows.ntdll.RtlQueryPerformanceFrequency(&freq);
        if (freq <= 0) return 0;
        const prod: u128 = @as(u128, @intCast(counter)) * 1_000_000_000;
        return @intCast(prod / @as(u128, @intCast(freq)));
    } else {
        var ts: std.c.timespec = undefined;
        if (std.c.clock_gettime(std.posix.CLOCK.MONOTONIC, &ts) == 0) {
            return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
        }
        return 0;
    }
}

/// User-space Futex Primitives for WASI Threads (`memory.atomic.wait` / `notify`)
pub const WasiFutex = struct {
    value: std.atomic.Value(u32) align(64) = std.atomic.Value(u32).init(0),
    waiters: std.atomic.Value(u32) align(64) = std.atomic.Value(u32).init(0),

    /// Waits while `value == expected`. `timeout_ns == null` or `< 0` waits indefinitely.
    pub fn wait(self: *WasiFutex, expected: u32, timeout_ns: ?i64) !bool {
        if (self.value.load(.acquire) != expected) return true;
        if (timeout_ns) |ns| {
            if (ns == 0) return false;
        }

        _ = self.waiters.fetchAdd(1, .acq_rel);
        defer _ = self.waiters.fetchSub(1, .acq_rel);

        const is_infinite = timeout_ns == null or timeout_ns.? < 0;

        if (comptime builtin.os.tag == .linux) {
            const FUTEX_WAIT_BITSET: usize = 9;
            const FUTEX_BITSET_MATCH_ANY: usize = 0xFFFFFFFF;
            var abs_ts: std.os.linux.timespec = undefined;
            var ts_ptr: usize = 0;
            if (!is_infinite) {
                const now_ns = monotonicNowNs();
                const deadline_ns = now_ns +| @as(u64, @intCast(timeout_ns.?));
                abs_ts = .{
                    .sec = @intCast(deadline_ns / 1_000_000_000),
                    .nsec = @intCast(deadline_ns % 1_000_000_000),
                };
                ts_ptr = @intFromPtr(&abs_ts);
            }

            while (self.value.load(.acquire) == expected) {
                const rc = std.os.linux.syscall6(
                    std.os.linux.SYS.futex,
                    @intFromPtr(&self.value.raw),
                    FUTEX_WAIT_BITSET,
                    expected,
                    ts_ptr,
                    0,
                    FUTEX_BITSET_MATCH_ANY,
                );
                const err = std.os.linux.errno(rc);
                if (err == .TIMEDOUT) return false;
                if (err == .AGAIN) return true;
                if (err == .SUCCESS) return true;
            }
            return true;
        } else if (comptime builtin.os.tag == .windows) {
            const deadline_ns: u64 = if (is_infinite) 0 else monotonicNowNs() +| @as(u64, @intCast(timeout_ns.?));
            while (self.value.load(.acquire) == expected) {
                var timeout_100ns: std.os.windows.LARGE_INTEGER = undefined;
                const timeout_ptr: ?*const std.os.windows.LARGE_INTEGER = if (is_infinite) null else blk: {
                    const now = monotonicNowNs();
                    if (now >= deadline_ns) return false;
                    const rem_ns = deadline_ns - now;
                    const units_100ns = @max(@as(u64, 1), rem_ns / 100);
                    timeout_100ns = -@as(i64, @intCast(@min(units_100ns, @as(u64, std.math.maxInt(i64)))));
                    break :blk &timeout_100ns;
                };

                var exp_val = expected;
                const status = std.os.windows.ntdll.RtlWaitOnAddress(
                    &self.value.raw,
                    &exp_val,
                    @sizeOf(u32),
                    timeout_ptr,
                );
                if (status == .TIMEOUT) return false;
                if (self.value.load(.acquire) != expected) return true;
            }
            return true;
        } else {
            const deadline_ns: u64 = if (is_infinite) 0 else monotonicNowNs() +| @as(u64, @intCast(timeout_ns.?));
            while (self.value.load(.acquire) == expected) {
                if (!is_infinite and monotonicNowNs() >= deadline_ns) return false;
                var req: std.c.timespec = .{ .sec = 0, .nsec = 50_000 };
                if (!is_infinite) {
                    const rem = deadline_ns -| monotonicNowNs();
                    if (rem < 50_000) req.nsec = @intCast(@max(@as(u64, 1), rem));
                }
                _ = std.c.nanosleep(&req, null);
            }
            return true;
        }
    }

    pub fn notify(self: *WasiFutex, count: u32) u32 {
        if (count == 0) return 0;
        if (comptime builtin.os.tag == .linux) {
            const wake_max: i32 = @intCast(@min(count, std.math.maxInt(i32)));
            const rc = std.os.linux.syscall6(
                std.os.linux.SYS.futex,
                @intFromPtr(&self.value.raw),
                1, // FUTEX_WAKE
                @bitCast(@as(isize, wake_max)),
                0,
                0,
                0,
            );
            const signed_rc: isize = @bitCast(rc);
            return if (signed_rc > 0) @intCast(signed_rc) else 0;
        } else if (comptime builtin.os.tag == .windows) {
            const active = self.waiters.load(.acquire);
            if (count == 1) {
                std.os.windows.ntdll.RtlWakeAddressSingle(&self.value.raw);
            } else {
                std.os.windows.ntdll.RtlWakeAddressAll(&self.value.raw);
            }
            return @min(count, active);
        } else {
            return 0;
        }
    }
};

/// Memory Order Fence Elision Optimizer for Tier 2/3 JIT
pub const FenceElisionOptimizer = struct {
    /// Determines whether a physical memory barrier (mfence / dmb) can be safely elided
    pub fn canElideFence(comptime arch: std.Target.Cpu.Arch, prev_order: std.lang.AtomicOrder, next_order: std.lang.AtomicOrder) bool {
        if (prev_order == .seq_cst or next_order == .seq_cst) return false;
        if (arch == .x86_64) {
            return true;
        }
        return false;
    }
};

/// Bounded Lock-Free MPMC Ring Buffer (Vyukov sequence-tagged slots, ABA-safe)
pub fn LockFreeRingBuffer(comptime T: type) type {
    return struct {
        const Self = @This();
        const Slot = struct {
            seq: std.atomic.Value(usize) align(64),
            val: T,
        };

        allocator: std.mem.Allocator,
        slots: []Slot,
        mask: usize,
        enqueue_pos: std.atomic.Value(usize) align(64) = std.atomic.Value(usize).init(0),
        dequeue_pos: std.atomic.Value(usize) align(64) = std.atomic.Value(usize).init(0),

        pub fn init(allocator: std.mem.Allocator, capacity_pow2: usize) !Self {
            if (capacity_pow2 < 2 or !std.math.isPowerOfTwo(capacity_pow2)) {
                return error.InvalidCapacity;
            }
            const slots = try allocator.alloc(Slot, capacity_pow2);
            for (slots, 0..) |*s, idx| {
                s.* = .{
                    .seq = std.atomic.Value(usize).init(idx),
                    .val = undefined,
                };
            }
            return .{
                .allocator = allocator,
                .slots = slots,
                .mask = capacity_pow2 - 1,
            };
        }

        pub fn deinit(self: *Self) void {
            self.allocator.free(self.slots);
        }

        pub fn push(self: *Self, item: T) bool {
            var pos = self.enqueue_pos.load(.monotonic);
            while (true) {
                const slot = &self.slots[pos & self.mask];
                const seq = slot.seq.load(.acquire);
                const diff: isize = @as(isize, @bitCast(seq)) -% @as(isize, @bitCast(pos));
                if (diff == 0) {
                    if (self.enqueue_pos.cmpxchgWeak(pos, pos +% 1, .monotonic, .monotonic)) |actual| {
                        pos = actual;
                    } else {
                        slot.val = item;
                        slot.seq.store(pos +% 1, .release);
                        return true;
                    }
                } else if (diff < 0) {
                    return false;
                } else {
                    pos = self.enqueue_pos.load(.monotonic);
                }
            }
        }

        pub fn pop(self: *Self) ?T {
            var pos = self.dequeue_pos.load(.monotonic);
            while (true) {
                const slot = &self.slots[pos & self.mask];
                const seq = slot.seq.load(.acquire);
                const diff: isize = @as(isize, @bitCast(seq)) -% @as(isize, @bitCast(pos +% 1));
                if (diff == 0) {
                    if (self.dequeue_pos.cmpxchgWeak(pos, pos +% 1, .monotonic, .monotonic)) |actual| {
                        pos = actual;
                    } else {
                        const val = slot.val;
                        slot.seq.store(pos +% self.mask +% 1, .release);
                        return val;
                    }
                } else if (diff < 0) {
                    return null;
                } else {
                    pos = self.dequeue_pos.load(.monotonic);
                }
            }
        }
    };
}

/// Spectre v4 Speculative Store Bypass Mitigations
pub const SpectreV4Mitigation = struct {
    /// Emits CPU instruction serialization fence to mitigate Speculative Store Bypass
    pub fn getSpeculativeFenceBytes(comptime arch: std.Target.Cpu.Arch) []const u8 {
        if (arch == .x86_64) {
            // lfence (0x0F, 0xAE, 0xE8)
            return &[_]u8{ 0x0F, 0xAE, 0xE8 };
        } else if (arch == .aarch64) {
            // isb (0xDF, 0x3F, 0x03, 0xD5)
            return &[_]u8{ 0xDF, 0x3F, 0x03, 0xD5 };
        }
        return &[_]u8{};
    }
};

test "MichaelScottQueue lock-free enqueue and dequeue" {
    const allocator = std.testing.allocator;
    var q = try MichaelScottQueue(u32).init(allocator);
    defer q.deinit();

    try q.enqueue(42);
    try q.enqueue(100);

    try std.testing.expectEqual(@as(?u32, 42), q.dequeue());
    try std.testing.expectEqual(@as(?u32, 100), q.dequeue());
    try std.testing.expectEqual(@as(?u32, null), q.dequeue());
}

test "LockFreeHashTable concurrent lookup, large struct values, and remove" {
    const allocator = std.testing.allocator;
    const BigVal = struct { a: u64, b: u64, c: u64 };
    var ht = try LockFreeHashTable(u32, BigVal).init(allocator, 16);
    defer ht.deinit();

    _ = try ht.put(1, .{ .a = 10, .b = 20, .c = 30 });
    _ = try ht.put(2, .{ .a = 40, .b = 50, .c = 60 });

    const got1 = ht.get(1);
    try std.testing.expect(got1 != null);
    try std.testing.expectEqual(@as(u64, 30), got1.?.c);
    try std.testing.expectEqual(@as(?BigVal, null), ht.get(99));

    try std.testing.expect(ht.remove(1));
    try std.testing.expect(!ht.remove(1));
    try std.testing.expectEqual(@as(?BigVal, null), ht.get(1));
    try std.testing.expectEqual(@as(u64, 60), ht.get(2).?.c);
}

test "Lock-free structures cache-line padding 64B alignment and hot-field separation" {
    const Q = MichaelScottQueue(u32);
    try std.testing.expect(@alignOf(Q) >= 64);
    try std.testing.expect(@offsetOf(Q, "tail") - @offsetOf(Q, "head") >= 64);
    try std.testing.expect(@offsetOf(Q, "extra_slots") - @offsetOf(Q, "tail") >= 64);

    const HT = LockFreeHashTable(u32, u64);
    try std.testing.expect(@alignOf(HT.Entry) >= 64);
    try std.testing.expect(@sizeOf(HT.Entry) >= 64);

    try std.testing.expect(@alignOf(WasiFutex) >= 64);
    try std.testing.expect(@offsetOf(WasiFutex, "waiters") - @offsetOf(WasiFutex, "value") >= 64);

    const RB = LockFreeRingBuffer(u32);
    try std.testing.expect(@alignOf(RB) >= 64);
    try std.testing.expect(@offsetOf(RB, "dequeue_pos") - @offsetOf(RB, "enqueue_pos") >= 64);
}
