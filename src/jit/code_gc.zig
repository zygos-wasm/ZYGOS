const std = @import("std");
const jit_disp = @import("dispatcher.zig");
const mem_manager = @import("mem_manager.zig");
const JitDispatcher = jit_disp.JitDispatcher;

pub const JitCodeCacheGc = struct {
    max_cache_size: usize,
    current_size: usize = 0,

    pub fn init(max_cache_size: usize) JitCodeCacheGc {
        return .{
            .max_cache_size = max_cache_size,
        };
    }

    pub fn collectGarbage(self: *JitCodeCacheGc, dispatcher: *JitDispatcher, active_pcs: []const usize) usize {
        return self.collectGarbageWithStackMaps(dispatcher, active_pcs, &.{});
    }

    /// Collects dead compiled functions while preserving any function referenced by active
    /// execution PCs or active deopt/OSR stackmaps, then sweeps dead slab and opt RX pages.
    pub fn collectGarbageWithStackMaps(
        self: *JitCodeCacheGc,
        dispatcher: *JitDispatcher,
        active_pcs: []const usize,
        active_stackmap_pcs: []const usize,
    ) usize {
        dispatcher.lock();
        defer dispatcher.unlock();

        const jit_base = @intFromPtr(dispatcher.jit_mem.ptr);
        var freed_bytes: usize = 0;
        var i: usize = 0;
        while (i < dispatcher.compiled_funcs.items.len) {
            const func = dispatcher.compiled_funcs.items[i];
            const effective_size: usize = @max(func.code_size, if (func.is_lazy) @as(usize, 128) else 0);

            var is_active = false;
            const check_sets = [_][]const usize{ active_pcs, active_stackmap_pcs };
            for (check_sets) |pcs| {
                for (pcs) |active_pc| {
                    const in_rel_range = effective_size > 0 and active_pc >= func.code_offset and (active_pc - func.code_offset) < effective_size;
                    const abs_base = jit_base + func.code_offset;
                    const in_abs_range = effective_size > 0 and active_pc >= abs_base and (active_pc - abs_base) < effective_size;
                    const in_opt_range = if (func.opt_ptr) |opt_p| blk: {
                        const opt_base = @intFromPtr(opt_p);
                        break :blk effective_size > 0 and active_pc >= opt_base and (active_pc - opt_base) < effective_size;
                    } else false;
                    if (in_rel_range or in_abs_range or in_opt_range) {
                        is_active = true;
                        break;
                    }
                }
                if (is_active) break;
            }

            // Preserve functions with active stackmaps pinned via deopt_metadata unless expired
            if (!is_active and active_stackmap_pcs.len > 0) {
                var sm_it = dispatcher.deopt_metadata.iterator();
                while (sm_it.next()) |entry| {
                    if (entry.key_ptr.func_idx == func.func_idx) {
                        for (active_stackmap_pcs) |sm_pc| {
                            if (entry.key_ptr.pc == sm_pc or
                                (entry.value_ptr.stack_map.has_osr_frame and entry.value_ptr.pc == sm_pc))
                            {
                                is_active = true;
                                break;
                            }
                        }
                    }
                    if (is_active) break;
                }
            }

            if (!is_active and func.tier == .baseline) {
                freed_bytes += func.code_size;
                if (func.func_idx < dispatcher.jit_code_ptrs.len) {
                    dispatcher.jit_code_ptrs[func.func_idx].store(0, .release);
                }
                var deopt_it = dispatcher.deopt_metadata.iterator();
                while (deopt_it.next()) |entry| {
                    if (entry.key_ptr.func_idx == func.func_idx) {
                        var meta = entry.value_ptr.*;
                        const key = entry.key_ptr.*;
                        _ = dispatcher.deopt_metadata.remove(key);
                        meta.deinit();
                        deopt_it = dispatcher.deopt_metadata.iterator();
                    }
                }
                var osr_it = dispatcher.osr_entries.iterator();
                while (osr_it.next()) |entry| {
                    if (entry.key_ptr.func_idx == func.func_idx) {
                        var oe = entry.value_ptr.*;
                        const key = entry.key_ptr.*;
                        _ = dispatcher.osr_entries.remove(key);
                        oe.deinit();
                        osr_it = dispatcher.osr_entries.iterator();
                    }
                }
                dispatcher.allocator.free(func.exception_table);
                _ = dispatcher.compiled_funcs.orderedRemove(i);
            } else {
                i += 1;
            }
        }

        // Collect all surviving executable pointers to guide safe slab and opt RX reclamation.
        var active_ptrs = std.ArrayList([*]const u8).empty;
        defer active_ptrs.deinit(dispatcher.allocator);

        for (active_pcs) |pc| {
            if (pc > 0x10000) {
                active_ptrs.append(dispatcher.allocator, @ptrFromInt(pc)) catch {};
            }
        }
        for (dispatcher.compiled_funcs.items) |func| {
            if (func.opt_ptr) |p| {
                active_ptrs.append(dispatcher.allocator, p) catch {};
            }
            if (func.func_idx < dispatcher.jit_code_ptrs.len) {
                const slot = dispatcher.jit_code_ptrs[func.func_idx].load(.acquire);
                if (slot != 0) {
                    active_ptrs.append(dispatcher.allocator, @ptrFromInt(slot)) catch {};
                }
            }
        }
        var osr_val_it = dispatcher.osr_entries.valueIterator();
        while (osr_val_it.next()) |oe| {
            if (oe.entry_stub_ptr) |sp| {
                active_ptrs.append(dispatcher.allocator, sp) catch {};
            }
        }
        for (dispatcher.tier3_bridges.items) |b| {
            if (b.stub_ptr) |sp| {
                active_ptrs.append(dispatcher.allocator, sp) catch {};
            }
        }

        freed_bytes += dispatcher.slab_alloc.sweepDeadCodeBytes(active_ptrs.items);

        var opt_i: usize = 0;
        while (opt_i < dispatcher.opt_memories.items.len) {
            var opt_mem = &dispatcher.opt_memories.items[opt_i];
            const start = @intFromPtr(opt_mem.ptr);
            const end = start + opt_mem.size;
            var keep = false;
            for (active_ptrs.items) |ptr| {
                const p = @intFromPtr(ptr);
                if (p >= start and p < end) {
                    keep = true;
                    break;
                }
            }
            if (!keep) {
                freed_bytes += opt_mem.size;
                opt_mem.deinit();
                _ = dispatcher.opt_memories.orderedRemove(opt_i);
            } else {
                opt_i += 1;
            }
        }

        if (self.current_size >= freed_bytes) {
            self.current_size -= freed_bytes;
        } else {
            self.current_size = 0;
        }
        return freed_bytes;
    }

    /// Allocates RX slab space for JIT code, triggering GC collection when over budget.
    pub fn allocateSlabCode(
        self: *JitCodeCacheGc,
        slab_alloc: *mem_manager.JitSlabAllocator,
        dispatcher: ?*JitDispatcher,
        active_pcs: []const usize,
        code: []const u8,
    ) ![*]const u8 {
        if (self.current_size + code.len > self.max_cache_size) {
            if (dispatcher) |d| {
                _ = self.collectGarbage(d, active_pcs);
            } else {
                const empty_ptrs: []const [*]const u8 = &.{};
                const reclaimed = slab_alloc.sweepDeadCodeBytes(empty_ptrs);
                if (self.current_size >= reclaimed) {
                    self.current_size -= reclaimed;
                } else {
                    self.current_size = 0;
                }
            }
        }
        const ptr = try slab_alloc.allocateCode(code);
        self.current_size += code.len;
        return ptr;
    }
};
