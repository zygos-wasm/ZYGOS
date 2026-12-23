//! guest_tls.zig — Guest thread-local storage (item 331c, unit U1).
//!
//! A module declares its guest TLS image by exporting three immutable
//! numeric globals, using the names the LLVM/wasi-libc TLS ABI uses:
//! `__tls_size` (block size in bytes), `__tls_align` (required alignment,
//! default 16) and `__tls_base` (address of the main thread's static TLS
//! area, whose contents are the initial image of every per-thread block).
//!
//! The main execution context uses the static area directly. Every thread
//! created through `thread.spawn` receives its own block inside the
//! instance's memory 0, carved from a bump arena anchored at the end of
//! that memory. The arena cursor lives in the memory's shared state, so
//! blocks never collide across instances sharing one memory. The guest
//! reads its own base with the `thread.tls_base` operation (0xFE 0x51).
//!
//! When a thread exits, its block returns to a recycled-block list in
//! the shared state, and a later allocation with the same size and a
//! compatible alignment reuses it instead of advancing the cursor
//! (unit U3). The cursor itself never moves backwards and the memory
//! never shrinks.
//!
//! Allocation records the block's layout (size, alignment and memory)
//! in the returned `Allocation`, and release works from those recorded
//! values: the exit path of a thread returns its block without reading
//! the instance again.

const std = @import("std");
const vm = @import("../vm.zig");
const memory_store = @import("store/memory_store.zig");
const WasmError = @import("../errors.zig").WasmError;

const Store = vm.Store;
const Instance = vm.Instance;
const GlobalInstance = vm.GlobalInstance;

pub const Layout = struct {
    size: u64,
    alignment: u64,
    static_base: u64,
};

/// One allocated per-thread TLS block, recorded at allocation time:
/// the block base plus the layout values it was carved with and the
/// index of the memory it belongs to. A zero base means no block was
/// allocated (the module declares no usable TLS image, or the instance
/// has no memory); the remaining fields are then zero as well.
pub const Allocation = struct {
    base: u64,
    size: u64 = 0,
    alignment: u64 = 0,
    mem_idx: usize = 0,
};

const max_alignment: u64 = 1 << 20;
const default_alignment: u64 = 16;

fn exportedGlobal(store: *Store, instance: *Instance, name: []const u8) ?GlobalInstance {
    for (instance.exports) |exp| {
        if (!std.mem.eql(u8, exp.name, name)) continue;
        switch (exp.value) {
            .global => |addr| {
                if (addr >= store.globals.items.len) return null;
                return store.globals.items[addr];
            },
            else => return null,
        }
    }
    return null;
}

fn declaredValue(g: GlobalInstance) ?u64 {
    if (g.mutable) return null;
    return switch (g.value) {
        .i32 => |v| if (v < 0) null else @intCast(v),
        .i64 => |v| if (v < 0) null else @intCast(v),
        else => null,
    };
}

fn roundUpToPowerOfTwo(v: u64) ?u64 {
    if (v == 0) return 1;
    if (v > max_alignment) return null;
    var p: u64 = 1;
    while (p < v) : (p <<= 1) {}
    return p;
}

/// The module's TLS declaration, or null when the module does not declare
/// a usable TLS image (no `__tls_size`, a zero size, a mutable or
/// non-numeric declaration global, or an out-of-range alignment).
pub fn layout(store: *Store, instance: *Instance) ?Layout {
    const size_g = exportedGlobal(store, instance, "__tls_size") orelse return null;
    const size = declaredValue(size_g) orelse return null;
    if (size == 0) return null;

    var alignment: u64 = default_alignment;
    if (exportedGlobal(store, instance, "__tls_align")) |align_g| {
        const declared = declaredValue(align_g) orelse return null;
        alignment = roundUpToPowerOfTwo(declared) orelse return null;
    }

    var static_base: u64 = 0;
    if (exportedGlobal(store, instance, "__tls_base")) |base_g| {
        static_base = declaredValue(base_g) orelse return null;
    }

    return .{ .size = size, .alignment = alignment, .static_base = static_base };
}

/// Base of the main execution context's TLS area: the module's static
/// area address, or 0 when the module declares no TLS image.
pub fn staticBase(store: *Store, instance: *Instance) u64 {
    const lay = layout(store, instance) orelse return 0;
    return lay.static_base;
}

/// Allocate and initialize one per-thread TLS block in the instance's
/// memory 0. Returns a zeroed record (base 0) when the module declares
/// no TLS image or the instance has no memory. The block is initialized
/// from the static area (its in-bounds prefix) with the remainder
/// zeroed.
pub fn allocateBlock(allocator: std.mem.Allocator, store: *Store, instance: *Instance) WasmError!Allocation {
    const lay = layout(store, instance) orelse return .{ .base = 0 };
    if (instance.mem_addrs.len == 0) return .{ .base = 0 };
    const mem = &store.mems.items[instance.mem_addrs[0]];

    mem.shared_state.mutex.lock();
    defer mem.shared_state.mutex.unlock();

    // A block recycled by an exited thread (unit U3) is reused when its
    // size matches the declared image size exactly and its base
    // satisfies the declared alignment; anything else falls through to
    // the bump cursor below. A reused block is re-initialized by the
    // same template copy and zero fill as a freshly carved one.
    var base: u64 = undefined;
    var end: u64 = undefined;
    var reused = false;
    var free_idx: usize = 0;
    while (free_idx < mem.shared_state.tls_free_count) : (free_idx += 1) {
        const blk = mem.shared_state.tls_free_blocks[free_idx];
        if (blk.size == lay.size and blk.base % lay.alignment == 0) {
            base = blk.base;
            end = blk.base + lay.size;
            mem.shared_state.tls_free_count -= 1;
            mem.shared_state.tls_free_blocks[free_idx] =
                mem.shared_state.tls_free_blocks[mem.shared_state.tls_free_count];
            mem.shared_state.tls_free_blocks[mem.shared_state.tls_free_count] = .{};
            reused = true;
            break;
        }
    }

    if (!reused) {
        if (mem.shared_state.tls_cursor == 0) {
            mem.shared_state.tls_cursor = mem.data.len;
        }
        base = (mem.shared_state.tls_cursor + (lay.alignment - 1)) & ~(lay.alignment - 1);
        end = std.math.add(u64, base, lay.size) catch return error.OutOfMemory;

        if (end > mem.data.len) {
            const missing = end - mem.data.len;
            const pages = (missing + memory_store.PAGE_SIZE - 1) / memory_store.PAGE_SIZE;
            const old_pages = mem.grow(allocator, pages) catch return error.OutOfMemory;
            if (old_pages < 0) return error.OutOfMemory;
        }
        mem.shared_state.tls_cursor = end;
    }

    var copied: u64 = 0;
    if (lay.static_base < mem.data.len) {
        copied = @min(lay.size, mem.data.len - lay.static_base);
        if (copied > 0) {
            @memcpy(
                mem.data[@intCast(base)..@intCast(base + copied)],
                mem.data[@intCast(lay.static_base)..@intCast(lay.static_base + copied)],
            );
        }
    }
    if (copied < lay.size) {
        @memset(mem.data[@intCast(base + copied)..@intCast(end)], 0);
    }
    return .{
        .base = base,
        .size = lay.size,
        .alignment = lay.alignment,
        .mem_idx = instance.mem_addrs[0],
    };
}

/// Return one per-thread TLS block to the memory's recycled-block list
/// (item 331c, unit U3), so a later allocation with the same size and a
/// compatible alignment can reuse it instead of advancing the arena
/// cursor. Called when the owning thread exits and when a spawn fails
/// after its block was allocated. The size and alignment are the values
/// recorded when the block was allocated, so this path never reads the
/// instance: a thread releases its block on its way out, before the
/// active-thread count drops, and the release cannot depend on the
/// instance still being intact at that point. A base of 0 (no TLS
/// image), a block outside the carved arena, an already-recycled block
/// and a full list are all ignored: the block then simply stays
/// consumed.
pub fn releaseBlock(store: *Store, mem_idx: usize, base: u64, size: u64, alignment: u64) void {
    if (base == 0 or size == 0) return;
    const mem = &store.mems.items[mem_idx];

    mem.shared_state.mutex.lock();
    defer mem.shared_state.mutex.unlock();

    const end = std.math.add(u64, base, size) catch return;
    if (end > mem.shared_state.tls_cursor) return;
    if (base % alignment != 0) return;
    for (mem.shared_state.tls_free_blocks[0..mem.shared_state.tls_free_count]) |blk| {
        if (blk.base == base) return;
    }
    if (mem.shared_state.tls_free_count >= memory_store.MemorySharedState.max_tls_free_blocks) return;
    mem.shared_state.tls_free_blocks[mem.shared_state.tls_free_count] = .{ .base = base, .size = size };
    mem.shared_state.tls_free_count += 1;
}
