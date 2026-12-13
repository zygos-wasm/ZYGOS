//! atomic_ops.zig — Atomic memory and synchronization primitives for the interpreter

const std = @import("std");
const vm = @import("../../vm.zig");
const MemoryInstance = vm.MemoryInstance;

pub fn writeMemoryAtomic(interp: anytype, comptime T: type, mem: *MemoryInstance, address: u64, value: T) !void {
    interp.checkWatchpoint(true, address, @sizeOf(T));
    if (mem.data_race_detector) |dr| {
        dr.checkAccess(std.Thread.getCurrentId(), address, @sizeOf(T), true, true, interp.current_pc);
    }
    mem.shared_state.rwlock.lockShared();
    defer mem.shared_state.rwlock.unlockShared();
    const size = @sizeOf(T);
    try mem.bounds_checker.checkAccess(address, size);
    if (address > mem.data.len or size > mem.data.len - address) return error.MemoryOutOfBounds;
    if (address % size != 0) return error.MemoryAddressNotAligned;
    const mask = mem.bounds_checker.getSpectreMask(address, size);
    const safe_address = address & mask;
    if (@intFromPtr(mem.data.ptr + safe_address) % @alignOf(T) != 0) return error.MemoryAddressNotAligned;
    const ptr: *volatile T = @ptrCast(@alignCast(mem.data.ptr + safe_address));
    if (comptime @sizeOf(T) <= 8) {
        @atomicStore(T, ptr, value, .seq_cst);
    } else {
        const state = mem.shared_state;
        state.mutex.lock();
        defer state.mutex.unlock();
        ptr.* = value;
    }
    mem.markMemoryWrite(@intCast(safe_address), size);
}

pub fn rmwMemoryAtomic(interp: anytype, comptime T: type, comptime op: std.lang.AtomicRmwOp, mem: *MemoryInstance, address: u64, value: T) !T {
    interp.checkWatchpoint(true, address, @sizeOf(T));
    if (mem.data_race_detector) |dr| {
        dr.checkAccess(std.Thread.getCurrentId(), address, @sizeOf(T), true, true, interp.current_pc);
    }
    mem.shared_state.rwlock.lockShared();
    defer mem.shared_state.rwlock.unlockShared();
    const size = @sizeOf(T);
    try mem.bounds_checker.checkAccess(address, size);
    if (address > mem.data.len or size > mem.data.len - address) return error.MemoryOutOfBounds;
    if (address % size != 0) return error.MemoryAddressNotAligned;
    const mask = mem.bounds_checker.getSpectreMask(address, size);
    const safe_address = address & mask;
    if (@intFromPtr(mem.data.ptr + safe_address) % @alignOf(T) != 0) return error.MemoryAddressNotAligned;
    const ptr: *volatile T = @ptrCast(@alignCast(mem.data.ptr + safe_address));
    const old_val = if (comptime @sizeOf(T) <= 8)
        @atomicRmw(T, ptr, op, value, .seq_cst)
    else blk: {
        const state = mem.shared_state;
        state.mutex.lock();
        defer state.mutex.unlock();
        const old = ptr.*;
        ptr.* = switch (op) {
            .Add => old +% value,
            .Sub => old -% value,
            .And => old & value,
            .Or => old | value,
            .Xor => old ^ value,
            .Xchg => value,
            else => value,
        };
        break :blk old;
    };
    mem.markMemoryWrite(@intCast(safe_address), size);
    return old_val;
}

pub fn cmpxchgMemoryAtomic(interp: anytype, comptime T: type, mem: *MemoryInstance, address: u64, expected: T, replacement: T) !T {
    interp.checkWatchpoint(true, address, @sizeOf(T));
    if (mem.data_race_detector) |dr| {
        dr.checkAccess(std.Thread.getCurrentId(), address, @sizeOf(T), true, true, interp.current_pc);
    }
    mem.shared_state.rwlock.lockShared();
    defer mem.shared_state.rwlock.unlockShared();
    const size = @sizeOf(T);
    try mem.bounds_checker.checkAccess(address, size);
    if (address > mem.data.len or size > mem.data.len - address) return error.MemoryOutOfBounds;
    if (address % size != 0) return error.MemoryAddressNotAligned;
    const mask = mem.bounds_checker.getSpectreMask(address, size);
    const safe_address = address & mask;
    if (@intFromPtr(mem.data.ptr + safe_address) % @alignOf(T) != 0) return error.MemoryAddressNotAligned;
    const ptr: *volatile T = @ptrCast(@alignCast(mem.data.ptr + safe_address));
    if (comptime @sizeOf(T) <= 8) {
        if (@cmpxchgStrong(T, ptr, expected, replacement, .seq_cst, .seq_cst)) |old_val| {
            return old_val;
        } else {
            mem.markMemoryWrite(@intCast(safe_address), size);
            return expected;
        }
    } else {
        const state = mem.shared_state;
        state.mutex.lock();
        defer state.mutex.unlock();
        const old = ptr.*;
        if (old == expected) {
            ptr.* = replacement;
            mem.markMemoryWrite(@intCast(safe_address), size);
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
