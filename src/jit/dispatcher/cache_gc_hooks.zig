const std = @import("std");
const builtin = @import("builtin");
const types = @import("../../types.zig");
const module_pkg = @import("../../module.zig");
const vm = @import("../../vm.zig");
const traps = @import("../../vm/traps.zig");
const aot_mod = @import("../../aot.zig");
const aot_loader = @import("../../aot/loader.zig");
const disp = @import("../dispatcher.zig");
const perf_map_mod = @import("../perf_map.zig");
const osr_mod = @import("../osr.zig");
const gc_sp = @import("../gc_statepoints.zig");

const JitDispatcher = disp.JitDispatcher;
const JitTier = disp.JitTier;
const Store = vm.Store;

pub fn getSlabAndOptAllocatedBytes(self: *JitDispatcher) usize {
    var total: usize = 0;
    self.slab_alloc.mutex.lock();
    for (self.slab_alloc.slabs.items) |slab| {
        total += slab.size;
    }
    self.slab_alloc.mutex.unlock();

    self.lockShared();
    for (self.opt_memories.items) |m| {
        total += m.size;
    }
    self.unlockShared();
    return total;
}

pub fn needsCodeGc(self: *JitDispatcher) bool {
    if (self.obsolete_code_bytes >= self.obsolete_gc_threshold) return true;
    const rx_bytes = getSlabAndOptAllocatedBytes(self);
    return rx_bytes > self.code_gc.max_cache_size or self.code_gc.current_size > self.code_gc.max_cache_size;
}

pub fn maybeCollectCodeCache(self: *JitDispatcher, store: ?*Store, current_pc: ?usize) void {
    if (@atomicLoad(bool, &traps.is_in_jit, .acquire)) return;
    if (self.active_compilations.load(.acquire) != 0) return;

    const rx_bytes = getSlabAndOptAllocatedBytes(self);
    const rx_pressure = rx_bytes > self.code_gc.max_cache_size or self.code_gc.current_size > self.code_gc.max_cache_size;
    const obsolete_pressure = self.obsolete_code_bytes >= self.obsolete_gc_threshold;
    if (!rx_pressure and !obsolete_pressure) return;

    var active_pcs: std.ArrayList(usize) = .empty;
    defer active_pcs.deinit(self.allocator);
    var active_sm_pcs: std.ArrayList(usize) = .empty;
    defer active_sm_pcs.deinit(self.allocator);

    if (current_pc) |pc| {
        if (pc > 0x10000) active_pcs.append(self.allocator, pc) catch {};
    }

    self.lockShared();
    if (!rx_pressure) {
        // Under obsolete-code threshold only, keep live baseline pointers while sweeping dead slabs/opt pages.
        for (self.jit_code_ptrs) |*slot| {
            const p = slot.load(.acquire);
            if (p != 0) active_pcs.append(self.allocator, p) catch {};
        }
    }
    var sm_it = self.deopt_metadata.iterator();
    while (sm_it.next()) |entry| {
        if (entry.value_ptr.stack_map.has_osr_frame) {
            active_sm_pcs.append(self.allocator, entry.key_ptr.pc) catch {};
        }
    }
    self.unlockShared();

    if (store) |s| {
        s.safepoint_mgr.beginSafepoint(false);
        defer s.safepoint_mgr.endSafepoint();
        _ = self.code_gc.collectGarbageWithStackMaps(self, active_pcs.items, active_sm_pcs.items);
    } else {
        _ = self.code_gc.collectGarbageWithStackMaps(self, active_pcs.items, active_sm_pcs.items);
    }
    self.obsolete_code_bytes = 0;
}

pub fn enablePerfMap(self: *JitDispatcher, is_container: bool) !void {
    self.lock();
    defer self.unlock();
    self.enable_perf_map = true;
    if (self.perf_map == null) {
        self.perf_map = try perf_map_mod.PerfMapGenerator.init(self.allocator, is_container);
    }
    if (self.perf_map) |*pm| {
        for (self.compiled_funcs.items) |f| {
            if (f.is_lazy) continue;
            const addr = if (f.opt_ptr) |p| @intFromPtr(p) else @intFromPtr(self.jit_mem.ptr + f.code_offset);
            if (addr == 0) continue;
            var sym_buf: [64]u8 = undefined;
            const sym = std.fmt.bufPrint(&sym_buf, "wasm_fn_{d}_{s}", .{ f.func_idx, @tagName(f.tier) }) catch continue;
            pm.registerJitSymbol(addr, @max(f.code_size, 1), sym) catch {};
        }
    }
}

pub fn recordPerfMapSymbol(
    self: *JitDispatcher,
    func_idx: u32,
    code_addr: usize,
    code_size: usize,
    tier: JitTier,
) void {
    if (!self.enable_perf_map or code_addr == 0) return;
    if (self.perf_map == null) {
        const in_mem_only = (comptime builtin.os.tag == .windows);
        self.perf_map = perf_map_mod.PerfMapGenerator.init(self.allocator, in_mem_only) catch return;
    }
    if (self.perf_map) |*pm| {
        var sym_buf: [64]u8 = undefined;
        const sym = std.fmt.bufPrint(&sym_buf, "wasm_fn_{d}_{s}", .{ func_idx, @tagName(tier) }) catch return;
        pm.registerJitSymbol(code_addr, @max(code_size, 1), sym) catch {};
    }
}

pub fn attachCompilationCache(
    self: *JitDispatcher,
    cache: *aot_mod.CompilationCache,
    secret_key: ?[64]u8,
    public_key: [32]u8,
) void {
    self.lock();
    defer self.unlock();
    self.compilation_cache = cache;
    self.cache_secret_key = secret_key;
    self.cache_public_key = public_key;
}

/// Returns true when a reference described by a value type and its
/// metadata can point at a GC-managed heap object: one of the abstract
/// GC heap types (any/eq/i31/struct/array/none), or a concrete
/// reference whose type definition is a struct or an array. Plain
/// funcref/externref values and concrete references to function types
/// are not GC references.
fn refTypeIsGc(vt: types.ValType, meta: types.RefMeta, all_types: []const types.CompositeType) bool {
    switch (vt) {
        .anyref, .eqref, .i31ref, .structref, .arrayref => return true,
        else => {},
    }
    const resolved = types.RefMeta.resolve(vt, meta);
    return switch (resolved.kind) {
        .abs_any, .abs_eq, .abs_i31, .abs_struct, .abs_array, .abs_none => true,
        .concrete => blk: {
            if (resolved.type_idx >= all_types.len) break :blk false;
            break :blk switch (all_types[resolved.type_idx].def) {
                .struct_type, .array => true,
                .func => false,
            };
        },
        else => false,
    };
}

fn funcTypeUsesGc(ft: types.FuncType, all_types: []const types.CompositeType) bool {
    for (ft.params, 0..) |p, i| {
        if (refTypeIsGc(p, ft.paramMetaAt(i), all_types)) return true;
    }
    for (ft.results, 0..) |r, i| {
        if (refTypeIsGc(r, ft.resultMetaAt(i), all_types)) return true;
    }
    return false;
}

/// Whether a module uses WebAssembly GC anywhere a GC reference can
/// be declared: struct/array type definitions, function signatures,
/// imported and defined globals, tables, element segments and
/// declared locals. The GC allocation opcodes (struct.new,
/// array.new, ...) always reference a struct or array type
/// definition, so the definition scan covers them. The `.zaot`
/// installation route below refuses such modules by name: it
/// installs tier3 entry points with no GC statepoints, and while
/// the AOT code generator has no GC support, installing a GC module
/// would run code the collector cannot see into (GC Phase 3.4).
pub fn moduleUsesGc(mod: *const module_pkg.Module) bool {
    const all_types = mod.types;
    for (all_types) |ct| {
        switch (ct.def) {
            .struct_type, .array => return true,
            .func => |ft| if (funcTypeUsesGc(ft, all_types)) return true,
        }
    }
    for (mod.imports) |imp| {
        switch (imp.desc) {
            .global => |gt| if (refTypeIsGc(gt.val_type, gt.ref_meta, all_types)) return true,
            .table => |tt| if (refTypeIsGc(tt.ref_type.toValType(), tt.ref_meta, all_types)) return true,
            .func, .memory, .tag => {},
        }
    }
    for (mod.globals) |g| {
        if (refTypeIsGc(g.type.val_type, g.type.ref_meta, all_types)) return true;
    }
    for (mod.tables) |t| {
        if (refTypeIsGc(t.ref_type.toValType(), t.ref_meta, all_types)) return true;
    }
    for (mod.elements) |el| {
        if (refTypeIsGc(el.ref_type.toValType(), el.ref_meta, all_types)) return true;
    }
    for (mod.codes) |body| {
        for (body.locals) |loc| {
            if (refTypeIsGc(loc.type, loc.ref_meta, all_types)) return true;
        }
    }
    return false;
}

/// Looks up a cached `.zaot` artifact in `CompilationCache` via `AotModuleLoader`
/// (or compiles & caches when `cache_secret_key` is set) and installs native entry points.
pub fn lookupOrWarmCompilationCache(
    self: *JitDispatcher,
    store: *Store,
    source_bytes: ?[]const u8,
) !bool {
    self.lock();
    const mod = self.module orelse {
        self.unlock();
        return error.NoModule;
    };
    const cache = self.compilation_cache orelse {
        self.unlock();
        return false;
    };
    const pub_key = self.cache_public_key orelse {
        self.unlock();
        return false;
    };
    const sec_key = self.cache_secret_key;
    self.unlock();

    // The tier3 entries this route installs carry no GC statepoints,
    // and the AOT code generator has no GC support: refuse GC
    // modules by name instead of installing code the collector
    // cannot see into (GC Phase 3.4).
    if (moduleUsesGc(mod)) {
        return error.GcModuleRefusedByAotCache;
    }

    var loader = if (sec_key) |sk|
        aot_loader.AotModuleLoader.initWithCache(self.allocator, cache, sk, pub_key)
    else
        aot_loader.AotModuleLoader{
            .allocator = self.allocator,
            .cache = cache,
            .public_key = pub_key,
        };

    var aot_inst = if (sec_key != null)
        try loader.loadOrCompileModule(mod, source_bytes)
    else
        (try loader.tryLookupCachedModule(mod, source_bytes)) orelse return false;

    const cache_hit = loader.last_cache_hit;
    errdefer aot_inst.deinit();

    var imported_funcs: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .func) imported_funcs += 1;
    }
    const g_count: usize = if (store.active_instance) |inst|
        inst.global_addrs.len
    else
        mod.globals.len;

    for (mod.codes, 0..) |_, local_idx| {
        if (local_idx >= aot_inst.function_offsets.len or local_idx >= mod.functions.len) break;
        const type_idx = mod.functions[local_idx];
        if (type_idx >= mod.types.len or mod.types[type_idx].def != .func) continue;
        const ft = mod.types[type_idx].def.func;
        const func_idx = @as(u32, @intCast(local_idx)) + imported_funcs;

        const bridge = try self.allocator.create(osr_mod.Tier3BridgeEntry);
        var bridge_owned = true;
        errdefer if (bridge_owned) {
            bridge.deinit(self.allocator);
            self.allocator.destroy(bridge);
        };
        const duped_params = try self.allocator.dupe(types.ValType, ft.params);
        errdefer if (duped_params.len > 0) self.allocator.free(duped_params);
        const g_scratch: []i64 = if (g_count > 0) blk: {
            const s = try self.allocator.alloc(i64, g_count);
            @memset(s, 0);
            break :blk s;
        } else &.{};

        bridge.* = .{
            .meta = .{
                .allocator = self.allocator,
                .tier3_fn_ptr = aot_inst.memory.ptr + aot_inst.function_offsets[local_idx],
                .param_types = duped_params,
                .result_type = if (ft.results.len > 0) ft.results[0] else null,
                .module = mod,
                .globals_scratch = g_scratch,
            },
        };
        const stub_res = try osr_mod.emitTier3AbiBridgeStub(self.allocator, &self.slab_alloc, &bridge.meta);
        bridge.stub_ptr = stub_res.ptr;
        bridge.own_mem = stub_res.mem;

        self.lock();
        try self.tier3_bridges.append(bridge);
        bridge_owned = false;
        for (self.compiled_funcs.items) |*f| {
            if (f.func_idx == func_idx) {
                self.obsolete_code_bytes +|= f.code_size;
                f.tier = .tier3;
                f.opt_ptr = @constCast(stub_res.ptr);
                f.is_lazy = false;
                break;
            }
        }
        if (func_idx < self.jit_code_ptrs.len) {
            self.jit_code_ptrs[func_idx].store(@intFromPtr(stub_res.ptr), .release);
        }
        self.unlock();
        self.recordPerfMapSymbol(func_idx, @intFromPtr(stub_res.ptr), 64, .tier3);
    }

    self.lock();
    try self.cached_aot_instances.append(aot_inst);
    self.unlock();
    return cache_hit;
}

pub fn deinitDispatcherResources(self: *JitDispatcher) void {
    self.pending_bg_artifacts.deinitAll(self.allocator);
    self.compiling_set.deinit();
    for (self.compiled_funcs.items) |f| {
        self.allocator.free(f.exception_table);
        gc_sp.freeSites(self.allocator, f.gc_statepoints);
        self.allocator.free(f.gc_root_locations);
    }
    self.compiled_funcs.deinit();
    var it = self.deopt_metadata.valueIterator();
    while (it.next()) |meta| meta.deinit();
    self.deopt_metadata.deinit();
    var osr_it = self.osr_entries.valueIterator();
    while (osr_it.next()) |oe| oe.deinit();
    self.osr_entries.deinit();
    for (self.tier3_bridges.items) |bridge| {
        bridge.deinit(self.allocator);
        self.allocator.destroy(bridge);
    }
    self.tier3_bridges.deinit();
    for (self.cached_aot_instances.items) |*ai| ai.deinit();
    self.cached_aot_instances.deinit();
    if (self.tier3_engine) |eng| {
        eng.deinit();
        self.allocator.destroy(eng);
    }
    if (self.perf_map) |*pm| {
        pm.deinit();
        self.perf_map = null;
    }
    self.lazy_jit.deinit();
    self.slab_alloc.deinit();
    self.jit_mem.deinit();
    for (self.opt_memories.items) |*m| m.deinit();
    self.opt_memories.deinit();
    self.hotness_profiler.deinit();
    self.pgo_profiler.deinit();
    self.coverage_generator.deinit();
    self.formal_exporter.deinit();
    self.allocator.free(self.inline_cache_entries);
    self.allocator.free(self.jit_code_ptrs);
    self.allocator.free(self.func_telemetry);
}

pub fn dispatchBgPublish(
    self: *JitDispatcher,
    func_idx: u32,
    tier: disp.CompileJob.TargetTier,
    code: [*]u8,
    code_len: usize,
    compile_ns: u64,
) void {
    const bg_artifacts = @import("bg_artifacts.zig");
    var artifact_opt = self.pending_bg_artifacts.take(func_idx, @backingInt(tier));
    defer if (artifact_opt) |*art| art.deinit(self.allocator);

    const full_slice = code[0..code_len];
    if (code_len < 4) {
        self.allocator.free(full_slice);
        return;
    }

    const type_idx = std.mem.readInt(u32, full_slice[0..4], .little);
    const mat = osr_mod.materializeRxCodeWithMitigation(self.allocator, type_idx, full_slice[4..], func_idx) catch {
        self.allocator.free(full_slice);
        return;
    };
    self.allocator.free(full_slice);
    defer self.allocator.free(mat.buf);

    var opt_mem = disp.JitMemory.alloc(self.allocator, mat.buf.len) catch return;
    if (artifact_opt) |*art| {
        if (art.call_patches.items.len > 0) {
            self.lockShared();
            const ok = bg_artifacts.patchCallTargets(
                mat.buf[mat.entry_offset..],
                @intFromPtr(opt_mem.ptr) + mat.entry_offset,
                art.call_patches.items,
                self.jit_code_ptrs,
            );
            self.unlockShared();
            if (!ok) {
                opt_mem.deinit();
                return;
            }
        }
    }
    _ = opt_mem.writeCode(mat.buf) catch {
        opt_mem.deinit();
        return;
    };
    opt_mem.protectAndFlush() catch {
        opt_mem.deinit();
        return;
    };
    if (opt_mem.interpreter_fallback) {
        opt_mem.deinit();
        return;
    }

    const opt_ptr = opt_mem.ptr + mat.entry_offset;

    self.lock();
    defer self.unlock();

    var target_func: ?*disp.JitCompiledFunc = null;
    for (self.compiled_funcs.items) |*f| {
        if (f.func_idx == func_idx) {
            if (f.tier == .tier3 or (tier == .optimizing and f.tier == .optimizing)) {
                opt_mem.deinit();
                return;
            }
            target_func = f;
            break;
        }
    }
    if (target_func == null) {
        opt_mem.deinit();
        return;
    }

    self.opt_memories.append(opt_mem) catch {
        opt_mem.deinit();
        return;
    };

    const f = target_func.?;
    if (f.opt_ptr != null or f.tier != .baseline) {
        self.obsolete_code_bytes +|= f.code_size;
    }
    self.code_gc.current_size +|= opt_mem.size;
    f.tier = if (tier == .tier3) .tier3 else .optimizing;
    f.opt_ptr = opt_ptr;
    f.code_size = code_len - 4;
    if (artifact_opt) |*art| {
        if (art.exception_table.len > 0) {
            self.allocator.free(f.exception_table);
            f.exception_table = art.exception_table;
            art.exception_table = &.{};
        }
        if (art.has_neuro_embedding) {
            f.neuro_embedding = art.neuro_embedding;
            f.has_neuro_embedding = true;
        }
        // GC Phase 3.2: the statepoint table follows the code
        // that actually runs. Retire the previous sites from
        // every attached store, release them, install the
        // artifact's sites in their place and register those.
        for (self.attached_stores.items) |attached| {
            JitDispatcher.unregisterStatepointsForFunc(f.*, attached);
        }
        gc_sp.freeSites(self.allocator, f.gc_statepoints);
        if (f.gc_root_locations.len > 0) self.allocator.free(f.gc_root_locations);
        f.gc_statepoints = art.gc_statepoints;
        art.gc_statepoints = &.{};
        f.gc_root_locations = art.gc_root_locations;
        art.gc_root_locations = &.{};
        for (self.attached_stores.items) |attached| {
            JitDispatcher.registerStatepointsForFunc(f.*, attached);
        }
        bg_artifacts.installDeoptMetadata(self.allocator, &self.deopt_metadata, &art.deopt_metadata, func_idx);
    } else {
        // No artifact: the new code carries no statepoints, so
        // the previous sites retire without replacement.
        for (self.attached_stores.items) |attached| {
            JitDispatcher.unregisterStatepointsForFunc(f.*, attached);
        }
        gc_sp.freeSites(self.allocator, f.gc_statepoints);
        f.gc_statepoints = &.{};
        if (f.gc_root_locations.len > 0) self.allocator.free(f.gc_root_locations);
        f.gc_root_locations = &.{};
    }
    if (f.func_idx < self.jit_code_ptrs.len) {
        self.jit_code_ptrs[f.func_idx].store(@intFromPtr(opt_ptr), .release);
    }
    if (f.func_idx < self.func_telemetry.len) {
        self.func_telemetry[f.func_idx].opt_feedback_done.store(0, .release);
    }
    self.recordPerfMapSymbol(f.func_idx, @intFromPtr(opt_ptr), f.code_size, f.tier);

    if (self.bg_store) |store| {
        store.metrics.incBgJitCompleted(compile_ns);
    }
}

pub const BinaryImageJitResult = struct {
    dispatcher: *JitDispatcher,
    mapped_image: *aot_mod.binary_image.MappedBinaryImage,

    pub fn deinit(self: *BinaryImageJitResult, allocator: std.mem.Allocator) void {
        self.dispatcher.deinit();
        allocator.destroy(self.dispatcher);
        self.mapped_image.deinit();
        allocator.destroy(self.mapped_image);
    }
};

/// Maps a `.zygos_mod` binary image via zero-copy OS mmap and compiles a `JitDispatcher`
/// with optional `CompilationCache` attachment.
pub fn compileModuleJitFromBinaryImage(
    allocator: std.mem.Allocator,
    zygos_mod_path: []const u8,
    constant_time: bool,
    tsan_enabled: bool,
    cache_opt: ?*aot_mod.CompilationCache,
    cache_keys: ?struct { secret: ?[64]u8, public: [32]u8 },
) !BinaryImageJitResult {
    const mapped = try allocator.create(aot_mod.binary_image.MappedBinaryImage);
    errdefer allocator.destroy(mapped);
    mapped.* = try aot_mod.binary_image.BinaryImageLoader.mapBinaryImageZeroCopy(allocator, zygos_mod_path);
    errdefer mapped.deinit();
    const dispatcher = try disp.call_bridge.compileModuleJitUnchecked(allocator, &mapped.mod, constant_time, tsan_enabled);
    if (cache_opt) |cache| {
        if (cache_keys) |keys| {
            dispatcher.attachCompilationCache(cache, keys.secret, keys.public);
        }
    }
    return .{ .dispatcher = dispatcher, .mapped_image = mapped };
}
