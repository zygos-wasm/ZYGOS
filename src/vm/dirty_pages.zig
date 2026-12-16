const std = @import("std");
const builtin = @import("builtin");
const AtomicU64 = @import("../sync/atomic64.zig").AtomicU64;

pub const WASM_PAGE_SIZE: usize = 65536;
pub const MAX_WASM_PAGES: usize = 65536; // 4GB max memory
pub const BITSET_WORDS: usize = MAX_WASM_PAGES / 64; // 1024 u64 words (8KB bitset)

/// High-Performance O(1) Atomic Dirty Page Bitset for WASM Linear Memory Tracking
pub const DirtyPageBitset = struct {
    words: [BITSET_WORDS]AtomicU64 = @splat(AtomicU64.init(0)),
    dirty_word_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn init() DirtyPageBitset {
        var b = DirtyPageBitset{};
        b.clear();
        return b;
    }

    /// Atomically marks a WASM page (64KB) as dirty in O(1) time
    pub fn markDirty(self: *DirtyPageBitset, page_idx: usize) void {
        if (page_idx >= MAX_WASM_PAGES) return;
        const word_idx = page_idx / 64;
        const bit_idx: u6 = @intCast(page_idx % 64);
        const bit_mask: u64 = @as(u64, 1) << bit_idx;

        const prev = self.words[word_idx].fetchOr(bit_mask, .monotonic);
        if (prev == 0) {
            _ = self.dirty_word_count.fetchAdd(1, .monotonic);
        }
    }

    /// Atomically marks a memory byte range dirty in O(1) time per page
    pub fn markDirtyByteRange(self: *DirtyPageBitset, byte_offset: usize, len: usize) void {
        if (len == 0) return;
        const start_page = byte_offset / WASM_PAGE_SIZE;
        const end_page = (byte_offset + len - 1) / WASM_PAGE_SIZE;

        var p = start_page;
        while (p <= end_page) : (p += 1) {
            self.markDirty(p);
        }
    }

    /// Returns true if a page is marked dirty
    pub fn isDirty(self: *const DirtyPageBitset, page_idx: usize) bool {
        if (page_idx >= MAX_WASM_PAGES) return false;
        const word_idx = page_idx / 64;
        const bit_idx: u6 = @intCast(page_idx % 64);
        const bit_mask: u64 = @as(u64, 1) << bit_idx;
        return (self.words[word_idx].load(.monotonic) & bit_mask) != 0;
    }

    /// Clears all dirty page bits in O(dirty_words)
    pub fn clear(self: *DirtyPageBitset) void {
        for (&self.words) |*w| {
            w.store(0, .monotonic);
        }
        self.dirty_word_count.store(0, .monotonic);
    }

    /// Decommits dirty RSS pages back to the OS Kernel without relinquishing Virtual Address Space
    pub fn decommitDirtyPagesOs(self: *DirtyPageBitset, base_ptr: [*]u8, max_pages: usize) void {
        const pages_to_check = @min(max_pages, MAX_WASM_PAGES);
        var page_idx: usize = 0;

        while (page_idx < pages_to_check) {
            const word_idx = page_idx / 64;
            const word_val = self.words[word_idx].load(.monotonic);
            if (word_val == 0) {
                page_idx += 64;
                continue;
            }

            var bit: u6 = 0;
            while (bit < 64 and (page_idx + bit) < pages_to_check) : (bit += 1) {
                if ((word_val & (@as(u64, 1) << bit)) != 0) {
                    const p_idx = page_idx + bit;
                    const addr = base_ptr + p_idx * WASM_PAGE_SIZE;
                    decommitPageNative(addr, WASM_PAGE_SIZE);
                }
            }
            page_idx += 64;
        }
        self.clear();
    }
};

fn decommitPageNative(ptr: [*]u8, size: usize) void {
    if (builtin.os.tag == .windows) {
        const win = struct {
            pub const MEM_DECOMMIT = 0x4000;
            pub extern "kernel32" fn VirtualFree(lpAddress: ?*anyopaque, dwSize: usize, dwFreeType: u32) callconv(.winapi) std.os.windows.BOOL;
        };
        _ = win.VirtualFree(ptr, size, win.MEM_DECOMMIT);
    } else if (builtin.os.tag == .linux or builtin.os.tag == .macos) {
        const posix = struct {
            pub const MADV_DONTNEED = 4;
            pub extern "c" fn madvise(addr: ?*anyopaque, len: usize, advice: c_int) c_int;
        };
        _ = posix.madvise(ptr, size, posix.MADV_DONTNEED);
    }
}
