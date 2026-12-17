//! gdb/native_breakpoints.zig - Native software breakpoints for the GDB
//! server: planting and removing trap bytes in JIT code, recognizing a
//! stop on a planted patch, the step-over that re-arms it on resume, and
//! retirement when the underlying code range leaves service.
const std = @import("std");
const vm = @import("../vm.zig");
const registers = @import("registers.zig");
const server = @import("server.zig");

const GdbState = server.GdbState;
const SoftwareBreakpointPatch = registers.SoftwareBreakpointPatch;

/// Stop and step-over state for planted native breakpoints. stopped_patch
/// is the address the parked thread stopped on, with its original bytes
/// already restored: the platform trap handler consumes and clears it
/// after the stop to rewind the thread PC onto the restored instruction,
/// and the resume path reads it while the thread is parked to arm the
/// step-over. step_over_patch is re-armed once the single step over the
/// restored instruction completes; a silent step-over (armed by a
/// continue) does not surface a second stop packet to the client.
pub const State = struct {
    stopped_patch: ?u64 = null,
    step_over_patch: ?u64 = null,
    step_over_silent: bool = false,
};

pub fn installLocked(gdb_state: *GdbState, native_addr: usize) !void {
    const key: u64 = @intCast(native_addr);
    if (gdb_state.sw_patches.contains(key)) return;
    try gdb_state.sw_patches.put(key, try SoftwareBreakpointPatch.patchNativeAddress(native_addr));
}

pub fn removeLocked(gdb_state: *GdbState, native_addr: usize) !void {
    if (gdb_state.sw_patches.fetchRemove(@intCast(native_addr))) |kv| {
        var patch = kv.value;
        try SoftwareBreakpointPatch.restoreNativeAddress(&patch);
    }
}

/// Drops every native patch record inside [base, base + size) without
/// writing any saved byte back. Runs when that code range is retired:
/// the range may already hold different code, so a late restore would
/// corrupt it. The patch simply stops existing, which also disarms the
/// restore loop in deinit and any pending step-over for the address.
pub fn retireInRange(gdb_state: *GdbState, base: usize, size: usize) void {
    if (size == 0) return;
    gdb_state.mutex.lock();
    defer gdb_state.mutex.unlock();
    const lo: u64 = @intCast(base);
    const hi: u64 = @intCast(base +| size);
    while (true) {
        var doomed: ?u64 = null;
        var it = gdb_state.sw_patches.keyIterator();
        while (it.next()) |key| {
            if (key.* >= lo and key.* < hi) {
                doomed = key.*;
                break;
            }
        }
        const key = doomed orelse break;
        _ = gdb_state.sw_patches.remove(key);
        if (gdb_state.native_bp_state.stopped_patch) |stopped| {
            if (stopped == key) gdb_state.native_bp_state.stopped_patch = null;
        }
        if (gdb_state.native_bp_state.step_over_patch) |pending| {
            if (pending == key) {
                gdb_state.native_bp_state.step_over_patch = null;
                gdb_state.native_bp_state.step_over_silent = false;
            }
        }
    }
}

pub fn codeRetiredHook(ctx: ?*anyopaque, base: usize, size: usize) void {
    const opaque_ctx = ctx orelse return;
    const gdb_state: *GdbState = @ptrCast(@alignCast(opaque_ctx));
    retireInRange(gdb_state, base, size);
}

/// If this stop is a planted native breakpoint, restores its original
/// bytes immediately and records the stop, so the platform trap handler
/// rewinds the thread PC onto the restored instruction and the resume
/// path can step over it and re-arm the patch. Returns the patch
/// address. Saved-PC conventions differ by platform (the saved PC may
/// point at the trap encoding or just past it), so both candidate keys
/// are tried.
pub fn noteStop(gdb_state: *GdbState, pc: u64) ?u64 {
    gdb_state.mutex.lock();
    defer gdb_state.mutex.unlock();
    const candidates = [2]u64{ pc, pc -% 1 };
    for (candidates) |candidate| {
        if (gdb_state.sw_patches.getPtr(candidate)) |patch| {
            if (patch.active) {
                SoftwareBreakpointPatch.restoreNativeAddress(patch) catch return null;
                gdb_state.native_bp_state.stopped_patch = candidate;
                return candidate;
            }
        }
    }
    return null;
}

pub const StepOverOutcome = enum { none, silent, report };

/// A pending step-over completes on the single-step trap: the stepped
/// instruction has executed exactly once, so re-arm its breakpoint. A
/// silent step-over (armed by a continue) reports no stop of its own; a
/// reported one (armed by a step) falls through to the normal stop path
/// but must not be recognized as a fresh breakpoint hit.
pub fn consumeStepOver(gdb_state: *GdbState, trap_code: u32) StepOverOutcome {
    const addr = gdb_state.native_bp_state.step_over_patch orelse return .none;
    gdb_state.native_bp_state.step_over_patch = null;
    const silent = gdb_state.native_bp_state.step_over_silent;
    gdb_state.native_bp_state.step_over_silent = false;
    if (trap_code != registers.WIN_EXCEPTION_SINGLE_STEP) return .none;
    gdb_state.mutex.lock();
    if (gdb_state.sw_patches.getPtr(addr)) |patch| {
        SoftwareBreakpointPatch.replantNativeAddress(patch) catch {};
    }
    gdb_state.mutex.unlock();
    if (silent) {
        gdb_state.single_step.store(false, .release);
        return .silent;
    }
    return .report;
}

/// Computes the effective single-step flag for a resume. When the parked
/// thread stopped on a planted breakpoint whose record still exists, the
/// resume becomes a step-over of the restored instruction regardless of
/// the requested mode; the step trap then re-arms the patch.
pub fn resumeStep(gdb_state: *GdbState, single_step_next: bool) bool {
    if (!gdb_state.running.load(.acquire) or !gdb_state.has_client.load(.acquire)) return single_step_next;
    const addr = gdb_state.native_bp_state.stopped_patch orelse return single_step_next;
    gdb_state.mutex.lock();
    const still_inserted = gdb_state.sw_patches.contains(addr);
    gdb_state.mutex.unlock();
    if (!still_inserted) return single_step_next;
    gdb_state.native_bp_state.step_over_patch = addr;
    gdb_state.native_bp_state.step_over_silent = !single_step_next;
    return true;
}

/// Routing test for the native m/M route: the end of the registered
/// JIT code region containing addr, when the whole range
/// [addr, addr + len) lies inside that one region; null otherwise.
/// Guest addresses keep the interpreter route; native addresses
/// outside every JIT code region are served by neither route.
fn nativeRangeEnd(addr: u64, len: usize) ?usize {
    if (len == 0) return null;
    const a = std.math.cast(usize, addr) orelse return null;
    const end = vm.traps.codeRegionEnd(a) orelse return null;
    const range_end = std.math.add(usize, a, len) catch return null;
    return if (range_end <= end) end else null;
}

fn activePatchAt(gdb_state: *GdbState, addr: usize) bool {
    var it = gdb_state.sw_patches.iterator();
    while (it.next()) |entry| {
        const patch = entry.value_ptr;
        if (!patch.active) continue;
        const base: usize = @intCast(entry.key_ptr.*);
        if (addr >= base and addr - base < patch.patch_len) return true;
    }
    return false;
}

/// Serves an `m` read from process memory when the range lies inside a
/// registered JIT code region. A byte covered by a planted patch is
/// served from the patch's saved original bytes, never from memory, so
/// the client always sees the true instruction bytes and never the
/// trap encoding, whether the patch is armed or its thread is parked
/// at the stop (when memory already holds the original byte again).
/// Runs under the state mutex, the same serialization the patch
/// machinery and region retirement already use.
pub fn readCodeBytes(gdb_state: *GdbState, addr: u64, out: []u8) bool {
    gdb_state.mutex.lock();
    defer gdb_state.mutex.unlock();
    if (nativeRangeEnd(addr, out.len) == null) return false;
    const base: usize = @intCast(addr);
    const src: [*]const u8 = @ptrFromInt(base);
    @memcpy(out, src[0..out.len]);
    var it = gdb_state.sw_patches.iterator();
    while (it.next()) |entry| {
        const patch = entry.value_ptr;
        const p_base: usize = @intCast(entry.key_ptr.*);
        const lo = @max(p_base, base);
        const hi = @min(p_base + patch.patch_len, base + out.len);
        if (lo < hi) @memcpy(out[lo - base .. hi - base], patch.orig_bytes[lo - p_base .. hi - p_base]);
    }
    return true;
}

/// Serves an `M` write into process memory under the same region guard
/// as the read route, and only while a stop is in effect (the posture
/// the guest route already enforces through the paused interpreter).
/// A byte covered by an armed patch is not written to memory at all:
/// the trap encoding stays planted, and the write lands in the patch's
/// saved original bytes, so a later restore lands the new byte instead
/// of resurrecting the pre-write one. A byte covered by a patch whose
/// thread is parked at the stop goes to both memory and the saved
/// bytes, keeping the two in step.
pub fn writeCodeBytes(gdb_state: *GdbState, addr: u64, data: []const u8) bool {
    if (!gdb_state.interp_paused.load(.acquire)) return false;
    gdb_state.mutex.lock();
    defer gdb_state.mutex.unlock();
    if (nativeRangeEnd(addr, data.len) == null) return false;
    const base: usize = @intCast(addr);
    var i: usize = 0;
    while (i < data.len) {
        if (activePatchAt(gdb_state, base + i)) {
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < data.len and !activePatchAt(gdb_state, base + j)) : (j += 1) {}
        registers.writeCodeBytes(base + i, data[i..j]) catch return false;
        i = j;
    }
    var it = gdb_state.sw_patches.iterator();
    while (it.next()) |entry| {
        const patch = entry.value_ptr;
        const p_base: usize = @intCast(entry.key_ptr.*);
        const lo = @max(p_base, base);
        const hi = @min(p_base + patch.patch_len, base + data.len);
        if (lo < hi) @memcpy(patch.orig_bytes[lo - p_base .. hi - p_base], data[lo - base .. hi - base]);
    }
    return true;
}
