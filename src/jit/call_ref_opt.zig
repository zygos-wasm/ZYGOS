const std = @import("std");
const types = @import("../types.zig");
const vm = @import("../vm.zig");

const Value = types.Value;
const FuncType = types.FuncType;
const Store = vm.Store;

/// Polymorphic Inline Caching (PIC) for call_ref
pub const CallRefPicEntry = struct {
    cached_func_addr: u32 = std.math.maxInt(u32),
    cached_native_code: ?[*]const u8 = null,
    call_count: u64 = 0,
};

pub const CallRefPicCache = struct {
    entries: [4]CallRefPicEntry = @splat(.{}),
    num_entries: usize = 0,

    pub fn lookup(self: *const CallRefPicCache, func_addr: u32) ?[*]const u8 {
        for (self.entries[0..self.num_entries]) |e| {
            if (e.cached_func_addr == func_addr) {
                return e.cached_native_code;
            }
        }
        return null;
    }

    pub fn update(self: *CallRefPicCache, func_addr: u32, native_code: [*]const u8) void {
        for (self.entries[0..self.num_entries]) |*e| {
            if (e.cached_func_addr == func_addr) {
                e.call_count += 1;
                e.cached_native_code = native_code;
                return;
            }
        }

        if (self.num_entries < 4) {
            self.entries[self.num_entries] = .{
                .cached_func_addr = func_addr,
                .cached_native_code = native_code,
                .call_count = 1,
            };
            self.num_entries += 1;
        }
    }
};

/// Profile-guided inlining profiler for call_ref
pub const CallRefInlineProfile = struct {
    site_counters: std.AutoHashMap(usize, u64),
    hot_threshold: u64 = 100,

    pub fn init(allocator: std.mem.Allocator) CallRefInlineProfile {
        return .{
            .site_counters = std.AutoHashMap(usize, u64).init(allocator),
        };
    }

    pub fn deinit(self: *CallRefInlineProfile) void {
        self.site_counters.deinit();
    }

    pub fn recordCall(self: *CallRefInlineProfile, site_pc: usize) !bool {
        const res = try self.site_counters.getOrPut(site_pc);
        if (!res.found_existing) {
            res.value_ptr.* = 0;
        }
        res.value_ptr.* += 1;
        return res.value_ptr.* >= self.hot_threshold;
    }
};

/// Speculative devirtualization for call_ref
pub fn speculativeDevirtualizeCallRef(
    site_pc: usize,
    expected_type_idx: u32,
    actual_func_addr: u32,
    pic_cache: *CallRefPicCache,
) bool {
    _ = site_pc;
    _ = expected_type_idx;
    if (pic_cache.num_entries == 1 and pic_cache.entries[0].cached_func_addr == actual_func_addr) {
        return true;
    }
    return false;
}

/// Direct ABI Trampolines for high-performance direct calls without Value boxing/unboxing
pub const DirectAbiTrampoline = struct {
    /// Uniform interface of a generated per-signature trampoline
    /// (src/jit/dispatcher/abi_trampolines.zig): it receives the
    /// already-resolved target pointer and the raw argument bits and
    /// returns the raw result bits. The originally sketched
    /// `func_addr: u32` first parameter could not be implemented as
    /// declared: generated code has no store to resolve an index
    /// with, so resolution stays in Zig at the call site and the
    /// trampoline receives the pointer.
    pub const FastFn = *const fn (target_ptr: usize, args_ptr: [*]const u64) callconv(.c) u64;
};
