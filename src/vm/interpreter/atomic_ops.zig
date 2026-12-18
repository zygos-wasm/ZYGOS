//! atomic_ops.zig — Atomic memory and synchronization primitives for the interpreter

const std = @import("std");
const builtin = @import("builtin");
const vm = @import("../../vm.zig");
const bounds_check = @import("../bounds_check.zig");
const MemoryInstance = vm.MemoryInstance;

inline fn fromLE(comptime T: type, raw: T) T {
    return bounds_check.BoundsChecker.fromLittleEndianFor(builtin.cpu.arch.endian(), T, raw);
}

inline fn toLE(comptime T: type, value: T) T {
    return bounds_check.BoundsChecker.toLittleEndianFor(builtin.cpu.arch.endian(), T, value);
}

inline fn isNativeGuestAtomic(comptime T: type) bool {
    return @sizeOf(T) <= @sizeOf(usize) and @sizeOf(T) <= 8;
}

inline fn isStripedGuestAtomic64(comptime T: type) bool {
    return @sizeOf(T) == 8 and @sizeOf(usize) < 8;
}

pub fn readMemoryAtomic(interp: anytype, comptime T: type, mem: *MemoryInstance, address: u64) !T {
    const wp_hit = interp.watchpointHit(false, address, @sizeOf(T));
    if (mem.data_race_detector) |dr| {
        if (std.math.cast(usize, address)) |addr_usize| {
            dr.checkAccess(std.Thread.getCurrentId(), addr_usize, @sizeOf(T), false, true, interp.current_pc);
        }
    }
    mem.shared_state.rwlock.lockShared();
    defer mem.shared_state.rwlock.unlockShared();
    const size = @sizeOf(T);
    try mem.bounds_checker.checkAccess(address, size);
    if (address > mem.data.len or size > mem.data.len - address) return error.MemoryOutOfBounds;
    if (address % size != 0) return error.MemoryAddressNotAligned;
    const mask = mem.bounds_checker.getSpectreMask(address, size);
    const safe_address = address & mask;
    const safe_offset: usize = @intCast(safe_address);
    if (@intFromPtr(mem.data.ptr + safe_offset) % @alignOf(T) != 0) return error.MemoryAddressNotAligned;
    const ptr: *volatile T = @ptrCast(@alignCast(mem.data.ptr + safe_offset));
    const raw = if (comptime isNativeGuestAtomic(T))
        @atomicLoad(T, ptr, .seq_cst)
    else if (comptime isStripedGuestAtomic64(T)) blk: {
        const stripe = mem.shared_state.atomic64_stripes.stripe(safe_address);
        stripe.lock();
        defer stripe.unlock();
        break :blk ptr.*;
    } else blk: {
        const state = mem.shared_state;
        state.mutex.lock();
        defer state.mutex.unlock();
        break :blk ptr.*;
    };
    if (wp_hit) |hit| interp.reportWatchpointHit(hit);
    return fromLE(T, raw);
}

pub fn writeMemoryAtomic(interp: anytype, comptime T: type, mem: *MemoryInstance, address: u64, value: T) !void {
    const wp_hit = interp.watchpointHit(true, address, @sizeOf(T));
    if (mem.data_race_detector) |dr| {
        if (std.math.cast(usize, address)) |addr_usize| {
            dr.checkAccess(std.Thread.getCurrentId(), addr_usize, @sizeOf(T), true, true, interp.current_pc);
        }
    }
    mem.shared_state.rwlock.lockShared();
    defer mem.shared_state.rwlock.unlockShared();
    const size = @sizeOf(T);
    try mem.bounds_checker.checkAccess(address, size);
    if (address > mem.data.len or size > mem.data.len - address) return error.MemoryOutOfBounds;
    if (address % size != 0) return error.MemoryAddressNotAligned;
    const mask = mem.bounds_checker.getSpectreMask(address, size);
    const safe_address = address & mask;
    const safe_offset: usize = @intCast(safe_address);
    if (@intFromPtr(mem.data.ptr + safe_offset) % @alignOf(T) != 0) return error.MemoryAddressNotAligned;
    const ptr: *volatile T = @ptrCast(@alignCast(mem.data.ptr + safe_offset));
    const le_val = toLE(T, value);
    if (comptime isNativeGuestAtomic(T)) {
        @atomicStore(T, ptr, le_val, .seq_cst);
    } else if (comptime isStripedGuestAtomic64(T)) {
        const stripe = mem.shared_state.atomic64_stripes.stripe(safe_address);
        stripe.lock();
        defer stripe.unlock();
        ptr.* = le_val;
    } else {
        const state = mem.shared_state;
        state.mutex.lock();
        defer state.mutex.unlock();
        ptr.* = le_val;
    }
    mem.markMemoryWrite(@intCast(safe_address), size);
    if (wp_hit) |hit| interp.reportWatchpointHit(hit);
}

pub fn rmwMemoryAtomic(interp: anytype, comptime T: type, comptime op: std.lang.AtomicRmwOp, mem: *MemoryInstance, address: u64, value: T) !T {
    const wp_hit = interp.watchpointHit(true, address, @sizeOf(T));
    if (mem.data_race_detector) |dr| {
        if (std.math.cast(usize, address)) |addr_usize| {
            dr.checkAccess(std.Thread.getCurrentId(), addr_usize, @sizeOf(T), true, true, interp.current_pc);
        }
    }
    mem.shared_state.rwlock.lockShared();
    defer mem.shared_state.rwlock.unlockShared();
    const size = @sizeOf(T);
    try mem.bounds_checker.checkAccess(address, size);
    if (address > mem.data.len or size > mem.data.len - address) return error.MemoryOutOfBounds;
    if (address % size != 0) return error.MemoryAddressNotAligned;
    const mask = mem.bounds_checker.getSpectreMask(address, size);
    const safe_address = address & mask;
    const safe_offset: usize = @intCast(safe_address);
    if (@intFromPtr(mem.data.ptr + safe_offset) % @alignOf(T) != 0) return error.MemoryAddressNotAligned;
    const ptr: *volatile T = @ptrCast(@alignCast(mem.data.ptr + safe_offset));
    const old_val = if (comptime isNativeGuestAtomic(T)) blk: {
        if (comptime builtin.cpu.arch.endian() != .little and @sizeOf(T) > 1 and (op == .Add or op == .Sub)) {
            var cur_le = @atomicLoad(T, ptr, .seq_cst);
            while (true) {
                const cur = fromLE(T, cur_le);
                const next = switch (op) {
                    .Add => cur +% value,
                    .Sub => cur -% value,
                    else => unreachable,
                };
                const next_le = toLE(T, next);
                if (@cmpxchgWeak(T, ptr, cur_le, next_le, .seq_cst, .seq_cst)) |observed_le| {
                    cur_le = observed_le;
                } else {
                    break :blk cur;
                }
            }
        }
        break :blk fromLE(T, @atomicRmw(T, ptr, op, toLE(T, value), .seq_cst));
    } else if (comptime isStripedGuestAtomic64(T)) blk: {
        const stripe = mem.shared_state.atomic64_stripes.stripe(safe_address);
        stripe.lock();
        defer stripe.unlock();
        const old = fromLE(T, ptr.*);
        const next = switch (op) {
            .Add => old +% value,
            .Sub => old -% value,
            .And => old & value,
            .Nand => ~(old & value),
            .Or => old | value,
            .Xor => old ^ value,
            .Xchg => value,
            .Max => @max(old, value),
            .Min => @min(old, value),
        };
        ptr.* = toLE(T, next);
        break :blk old;
    } else blk: {
        const state = mem.shared_state;
        state.mutex.lock();
        defer state.mutex.unlock();
        const old = fromLE(T, ptr.*);
        const next = switch (op) {
            .Add => old +% value,
            .Sub => old -% value,
            .And => old & value,
            .Nand => ~(old & value),
            .Or => old | value,
            .Xor => old ^ value,
            .Xchg => value,
            .Max => @max(old, value),
            .Min => @min(old, value),
        };
        ptr.* = toLE(T, next);
        break :blk old;
    };
    mem.markMemoryWrite(@intCast(safe_address), size);
    if (wp_hit) |hit| interp.reportWatchpointHit(hit);
    return old_val;
}

pub fn cmpxchgMemoryAtomic(interp: anytype, comptime T: type, mem: *MemoryInstance, address: u64, expected: T, replacement: T) !T {
    const wp_hit = interp.watchpointHit(true, address, @sizeOf(T));
    if (mem.data_race_detector) |dr| {
        if (std.math.cast(usize, address)) |addr_usize| {
            dr.checkAccess(std.Thread.getCurrentId(), addr_usize, @sizeOf(T), true, true, interp.current_pc);
        }
    }
    mem.shared_state.rwlock.lockShared();
    defer mem.shared_state.rwlock.unlockShared();
    const size = @sizeOf(T);
    try mem.bounds_checker.checkAccess(address, size);
    if (address > mem.data.len or size > mem.data.len - address) return error.MemoryOutOfBounds;
    if (address % size != 0) return error.MemoryAddressNotAligned;
    const mask = mem.bounds_checker.getSpectreMask(address, size);
    const safe_address = address & mask;
    const safe_offset: usize = @intCast(safe_address);
    if (@intFromPtr(mem.data.ptr + safe_offset) % @alignOf(T) != 0) return error.MemoryAddressNotAligned;
    const ptr: *volatile T = @ptrCast(@alignCast(mem.data.ptr + safe_offset));
    const exp_le = toLE(T, expected);
    const rep_le = toLE(T, replacement);
    if (comptime isNativeGuestAtomic(T)) {
        if (@cmpxchgStrong(T, ptr, exp_le, rep_le, .seq_cst, .seq_cst)) |old_le| {
            return fromLE(T, old_le);
        } else {
            mem.markMemoryWrite(@intCast(safe_address), size);
            if (wp_hit) |hit| interp.reportWatchpointHit(hit);
            return expected;
        }
    } else if (comptime isStripedGuestAtomic64(T)) {
        const stripe = mem.shared_state.atomic64_stripes.stripe(safe_address);
        stripe.lock();
        defer stripe.unlock();
        const old = fromLE(T, ptr.*);
        if (old == expected) {
            ptr.* = rep_le;
            mem.markMemoryWrite(@intCast(safe_address), size);
            if (wp_hit) |hit| interp.reportWatchpointHit(hit);
            return expected;
        } else {
            return old;
        }
    } else {
        const state = mem.shared_state;
        state.mutex.lock();
        defer state.mutex.unlock();
        const old = fromLE(T, ptr.*);
        if (old == expected) {
            ptr.* = rep_le;
            mem.markMemoryWrite(@intCast(safe_address), size);
            if (wp_hit) |hit| interp.reportWatchpointHit(hit);
            return expected;
        } else {
            return old;
        }
    }
}

pub fn rmwMemoryAtomicI32(interp: anytype, sub_op: u32, mem: *MemoryInstance, address: u64, val: i32) !i32 {
    return switch (sub_op) {
        0x1E => try rmwMemoryAtomic(interp, i32, .Add, mem, address, val),
        0x20 => @as(i32, @bitCast(@as(u32, try rmwMemoryAtomic(interp, u8, .Add, mem, address, @intCast(val & 0xFF))))),
        0x21 => @as(i32, @bitCast(@as(u32, try rmwMemoryAtomic(interp, u16, .Add, mem, address, @intCast(val & 0xFFFF))))),
        0x25 => try rmwMemoryAtomic(interp, i32, .Sub, mem, address, val),
        0x27 => @as(i32, @bitCast(@as(u32, try rmwMemoryAtomic(interp, u8, .Sub, mem, address, @intCast(val & 0xFF))))),
        0x28 => @as(i32, @bitCast(@as(u32, try rmwMemoryAtomic(interp, u16, .Sub, mem, address, @intCast(val & 0xFFFF))))),
        0x2C => try rmwMemoryAtomic(interp, i32, .And, mem, address, val),
        0x2E => @as(i32, @bitCast(@as(u32, try rmwMemoryAtomic(interp, u8, .And, mem, address, @intCast(val & 0xFF))))),
        0x2F => @as(i32, @bitCast(@as(u32, try rmwMemoryAtomic(interp, u16, .And, mem, address, @intCast(val & 0xFFFF))))),
        0x33 => try rmwMemoryAtomic(interp, i32, .Or, mem, address, val),
        0x35 => @as(i32, @bitCast(@as(u32, try rmwMemoryAtomic(interp, u8, .Or, mem, address, @intCast(val & 0xFF))))),
        0x36 => @as(i32, @bitCast(@as(u32, try rmwMemoryAtomic(interp, u16, .Or, mem, address, @intCast(val & 0xFFFF))))),
        0x3A => try rmwMemoryAtomic(interp, i32, .Xor, mem, address, val),
        0x3C => @as(i32, @bitCast(@as(u32, try rmwMemoryAtomic(interp, u8, .Xor, mem, address, @intCast(val & 0xFF))))),
        0x3D => @as(i32, @bitCast(@as(u32, try rmwMemoryAtomic(interp, u16, .Xor, mem, address, @intCast(val & 0xFFFF))))),
        0x41 => try rmwMemoryAtomic(interp, i32, .Xchg, mem, address, val),
        0x43 => @as(i32, @bitCast(@as(u32, try rmwMemoryAtomic(interp, u8, .Xchg, mem, address, @intCast(val & 0xFF))))),
        0x44 => @as(i32, @bitCast(@as(u32, try rmwMemoryAtomic(interp, u16, .Xchg, mem, address, @intCast(val & 0xFFFF))))),
        else => return error.ValidationError,
    };
}

pub fn rmwMemoryAtomicI64(interp: anytype, sub_op: u32, mem: *MemoryInstance, address: u64, val: i64) !i64 {
    return switch (sub_op) {
        0x1F => try rmwMemoryAtomic(interp, i64, .Add, mem, address, val),
        0x22 => @as(i64, @bitCast(@as(u64, try rmwMemoryAtomic(interp, u8, .Add, mem, address, @intCast(val & 0xFF))))),
        0x23 => @as(i64, @bitCast(@as(u64, try rmwMemoryAtomic(interp, u16, .Add, mem, address, @intCast(val & 0xFFFF))))),
        0x24 => @as(i64, @bitCast(@as(u64, try rmwMemoryAtomic(interp, u32, .Add, mem, address, @intCast(val & 0xFFFFFFFF))))),
        0x26 => try rmwMemoryAtomic(interp, i64, .Sub, mem, address, val),
        0x29 => @as(i64, @bitCast(@as(u64, try rmwMemoryAtomic(interp, u8, .Sub, mem, address, @intCast(val & 0xFF))))),
        0x2A => @as(i64, @bitCast(@as(u64, try rmwMemoryAtomic(interp, u16, .Sub, mem, address, @intCast(val & 0xFFFF))))),
        0x2B => @as(i64, @bitCast(@as(u64, try rmwMemoryAtomic(interp, u32, .Sub, mem, address, @intCast(val & 0xFFFFFFFF))))),
        0x2D => try rmwMemoryAtomic(interp, i64, .And, mem, address, val),
        0x30 => @as(i64, @bitCast(@as(u64, try rmwMemoryAtomic(interp, u8, .And, mem, address, @intCast(val & 0xFF))))),
        0x31 => @as(i64, @bitCast(@as(u64, try rmwMemoryAtomic(interp, u16, .And, mem, address, @intCast(val & 0xFFFF))))),
        0x32 => @as(i64, @bitCast(@as(u64, try rmwMemoryAtomic(interp, u32, .And, mem, address, @intCast(val & 0xFFFFFFFF))))),
        0x34 => try rmwMemoryAtomic(interp, i64, .Or, mem, address, val),
        0x37 => @as(i64, @bitCast(@as(u64, try rmwMemoryAtomic(interp, u8, .Or, mem, address, @intCast(val & 0xFF))))),
        0x38 => @as(i64, @bitCast(@as(u64, try rmwMemoryAtomic(interp, u16, .Or, mem, address, @intCast(val & 0xFFFF))))),
        0x39 => @as(i64, @bitCast(@as(u64, try rmwMemoryAtomic(interp, u32, .Or, mem, address, @intCast(val & 0xFFFFFFFF))))),
        0x3B => try rmwMemoryAtomic(interp, i64, .Xor, mem, address, val),
        0x3E => @as(i64, @bitCast(@as(u64, try rmwMemoryAtomic(interp, u8, .Xor, mem, address, @intCast(val & 0xFF))))),
        0x3F => @as(i64, @bitCast(@as(u64, try rmwMemoryAtomic(interp, u16, .Xor, mem, address, @intCast(val & 0xFFFF))))),
        0x40 => @as(i64, @bitCast(@as(u64, try rmwMemoryAtomic(interp, u32, .Xor, mem, address, @intCast(val & 0xFFFFFFFF))))),
        0x42 => try rmwMemoryAtomic(interp, i64, .Xchg, mem, address, val),
        0x45 => @as(i64, @bitCast(@as(u64, try rmwMemoryAtomic(interp, u8, .Xchg, mem, address, @intCast(val & 0xFF))))),
        0x46 => @as(i64, @bitCast(@as(u64, try rmwMemoryAtomic(interp, u16, .Xchg, mem, address, @intCast(val & 0xFFFF))))),
        0x47 => @as(i64, @bitCast(@as(u64, try rmwMemoryAtomic(interp, u32, .Xchg, mem, address, @intCast(val & 0xFFFFFFFF))))),
        else => return error.ValidationError,
    };
}

pub fn cmpxchgMemoryAtomicI32(interp: anytype, sub_op: u32, mem: *MemoryInstance, address: u64, expected: i32, replacement: i32) !i32 {
    return switch (sub_op) {
        0x48 => try cmpxchgMemoryAtomic(interp, i32, mem, address, expected, replacement),
        0x4A => @as(i32, @bitCast(@as(u32, try cmpxchgMemoryAtomic(interp, u8, mem, address, @intCast(expected & 0xFF), @intCast(replacement & 0xFF))))),
        0x4B => @as(i32, @bitCast(@as(u32, try cmpxchgMemoryAtomic(interp, u16, mem, address, @intCast(expected & 0xFFFF), @intCast(replacement & 0xFFFF))))),
        else => return error.ValidationError,
    };
}

pub fn cmpxchgMemoryAtomicI64(interp: anytype, sub_op: u32, mem: *MemoryInstance, address: u64, expected: i64, replacement: i64) !i64 {
    return switch (sub_op) {
        0x49 => try cmpxchgMemoryAtomic(interp, i64, mem, address, expected, replacement),
        0x4C => @as(i64, @bitCast(@as(u64, try cmpxchgMemoryAtomic(interp, u8, mem, address, @intCast(expected & 0xFF), @intCast(replacement & 0xFF))))),
        0x4D => @as(i64, @bitCast(@as(u64, try cmpxchgMemoryAtomic(interp, u16, mem, address, @intCast(expected & 0xFFFF), @intCast(replacement & 0xFFFF))))),
        0x4E => @as(i64, @bitCast(@as(u64, try cmpxchgMemoryAtomic(interp, u32, mem, address, @intCast(expected & 0xFFFFFFFF), @intCast(replacement & 0xFFFFFFFF))))),
        else => return error.ValidationError,
    };
}

pub fn waitMemory(mem: *MemoryInstance, address: u64, expected: anytype, timeout_ns: i64) !i32 {
    return @import("../atomic_sync.zig").waitMemory(@TypeOf(expected), mem, address, expected, timeout_ns);
}

pub fn notifyMemory(mem: *MemoryInstance, address: u64, count: i32) !i32 {
    return @import("../atomic_sync.zig").notifyMemory(mem, address, count);
}
