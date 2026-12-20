const std = @import("std");
const builtin = @import("builtin");
const llvm_codegen = @import("../../aot/llvm_codegen.zig");
const aot_mod = @import("../../aot.zig");
const module_pkg = @import("../../module.zig");
const vm = @import("../../vm.zig");
const bg_compiler_mod = @import("../bg_compiler.zig");
const disp = @import("../dispatcher.zig");
const mem_manager = @import("../mem_manager.zig");
const osr_mod = @import("../osr.zig");
const lazy_jit_mod = @import("../lazy_jit.zig");
const safepoints = @import("safepoints.zig");
const host_stubs = @import("host_stubs.zig");
const cache_gc_hooks = @import("cache_gc_hooks.zig");
const perf_map_mod = @import("../perf_map.zig");
const gc_mod = @import("../../gc.zig");

const Module = module_pkg.Module;
const Interpreter = vm.Interpreter;
const Store = vm.Store;
const BgCompiler = bg_compiler_mod.BgCompiler;
const BgCompilerSnapshot = bg_compiler_mod.BgCompilerSnapshot;
const CompileJob = bg_compiler_mod.CompileJob;
const ArrayList = disp.ArrayList;
const JitMemory = disp.JitMemory;
const JitTier = disp.JitTier;
const DeoptKey = disp.DeoptKey;
const DeoptMetadata = disp.DeoptMetadata;
const HotnessProfiler = disp.HotnessProfiler;
const InlineCacheEntry = disp.InlineCacheEntry;
const freeDeoptMetadata = disp.freeDeoptMetadata;
const PgoProfiler = @import("../pgo_profiler.zig").PgoProfiler;
const JitCodeCoverageGenerator = @import("../coverage.zig").JitCodeCoverageGenerator;
const FormalGraphExporter = @import("../formal_lean4_adapter.zig").FormalGraphExporter;
const QuantizedGnnPolicy = @import("../neuro_policy.zig").QuantizedGnnPolicy;
const bg_artifacts = @import("bg_artifacts.zig");
const tier_promotion = @import("tier_promotion.zig");
const compileFunctionJitWithNeuro = disp.compileFunctionJitWithNeuro;
const executeOsrTransition = disp.executeOsrTransition;

const gc_sp = @import("../gc_statepoints.zig");

pub const JitCompiledFunc = @import("compiled_func.zig").JitCompiledFunc;

/// Compiled JIT Function Dispatcher.
/// Manages safe context transitions between Zig runtime and
/// native machine code, with control recovery on returns and traps.
pub const JitDispatcher = struct {
    allocator: std.mem.Allocator,
    /// Executable memory buffer containing compiled JIT code
    jit_mem: JitMemory,
    /// Table of compiled functions
    compiled_funcs: ArrayList(JitCompiledFunc),
    deopt_metadata: std.AutoHashMap(DeoptKey, DeoptMetadata),
    module: ?*const Module = null,
    hotness_profiler: HotnessProfiler,
    opt_memories: ArrayList(JitMemory),
    rw_lock: vm.SpinRwLock = .{},
    compiling_set: std.AutoHashMap(u32, void),
    active_compilations: std.atomic.Value(u32),
    inline_cache_entries: []InlineCacheEntry = &.{},
    jit_code_ptrs: []std.atomic.Value(usize) = &.{},
    ref_count: std.atomic.Value(u32) = std.atomic.Value(u32).init(1),
    shared_in_cache: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    cache_key: ?[]const u8 = null,
    /// Background JIT compilation pool. Null before initBgCompiler().
    bg_pool: ?*BgCompiler = null,
    /// Active store for bg_pool callbacks. Set in attachToStore().
    bg_store: ?*vm.Store = null,
    bg_constant_time: bool = true,
    bg_tsan_enabled: bool = false,
    attached_stores: ArrayList(*vm.Store),
    bridge_mutex: module_pkg.BlockingMutex = .{},
    pic_lock: module_pkg.BlockingMutex = .{},
    pgo_profiler: PgoProfiler,
    /// Branch counter switch: when false, no tier receives the profiler,
    /// so no inline counters are emitted and no branch callback is set.
    enable_pgo_branch_counters: bool = false,
    coverage_generator: JitCodeCoverageGenerator,
    /// JIT coverage switch: when false, no compile receives the
    /// coverage generator, so no blocks are registered.
    enable_jit_coverage: bool = false,
    formal_exporter: FormalGraphExporter,
    /// Formal export switch: when false, no compile receives the
    /// formal exporter, so no CFG is projected to Lean.
    enable_formal_export: bool = false,
    neuro_policy: QuantizedGnnPolicy,
    policy_mutex: module_pkg.BlockingMutex = .{},
    func_telemetry: []bg_artifacts.FuncPerfTelemetry = &.{},
    pending_bg_artifacts: bg_artifacts.PendingBgArtifactMap,
    slab_alloc: mem_manager.JitSlabAllocator,
    lazy_jit: lazy_jit_mod.LazyJitCompiler,
    osr_entries: std.AutoHashMap(osr_mod.OsrKey, osr_mod.OsrEntry),
    tier3_engine: ?*aot_mod.LlvmTier3Engine = null,
    tier3_bridges: ArrayList(*osr_mod.Tier3BridgeEntry),
    cached_aot_instances: ArrayList(aot_mod.AotInstance),
    code_gc: disp.JitCodeCacheGc = disp.JitCodeCacheGc.init(16 * 1024 * 1024),
    obsolete_code_bytes: usize = 0,
    obsolete_gc_threshold: usize = 64 * 1024,
    enable_perf_map: bool = false,
    perf_map: ?perf_map_mod.PerfMapGenerator = null,
    enable_z3_verification: bool = false,
    compilation_cache: ?*aot_mod.CompilationCache = null,
    cache_secret_key: ?[64]u8 = null,
    cache_public_key: ?[32]u8 = null,
    interp_baseline_threshold: u32 = 8,
    interp_entry_counts: std.AutoHashMap(u32, u32),

    pub fn lockBridge(self: *JitDispatcher) void {
        self.bridge_mutex.lock();
    }

    pub fn unlockBridge(self: *JitDispatcher) void {
        self.bridge_mutex.unlock();
    }

    pub fn init(allocator: std.mem.Allocator, jit_mem: JitMemory) JitDispatcher {
        return .{
            .allocator = allocator,
            .jit_mem = jit_mem,
            .compiled_funcs = ArrayList(JitCompiledFunc).init(allocator),
            .deopt_metadata = std.AutoHashMap(DeoptKey, DeoptMetadata).init(allocator),
            .module = null,
            .hotness_profiler = HotnessProfiler.init(allocator, 15),
            .opt_memories = ArrayList(JitMemory).init(allocator),
            .rw_lock = .{},
            .compiling_set = std.AutoHashMap(u32, void).init(allocator),
            .active_compilations = std.atomic.Value(u32).init(0),
            .inline_cache_entries = &.{},
            .bg_pool = null,
            .bg_store = null,
            .attached_stores = ArrayList(*vm.Store).init(allocator),
            .pgo_profiler = PgoProfiler.init(allocator),
            .coverage_generator = JitCodeCoverageGenerator.init(allocator),
            .formal_exporter = FormalGraphExporter.init(allocator),
            .neuro_policy = QuantizedGnnPolicy.init(allocator),
            .pending_bg_artifacts = bg_artifacts.PendingBgArtifactMap.init(allocator),
            .slab_alloc = mem_manager.JitSlabAllocator.init(allocator),
            .lazy_jit = lazy_jit_mod.LazyJitCompiler.init(allocator),
            .osr_entries = std.AutoHashMap(osr_mod.OsrKey, osr_mod.OsrEntry).init(allocator),
            .tier3_bridges = ArrayList(*osr_mod.Tier3BridgeEntry).init(allocator),
            .cached_aot_instances = ArrayList(aot_mod.AotInstance).init(allocator),
            .interp_entry_counts = std.AutoHashMap(u32, u32).init(allocator),
        };
    }

    /// Initializes background JIT compilation thread pool.
    pub fn initBgCompiler(self: *JitDispatcher, num_threads: u32) !void {
        if (comptime builtin.single_threaded) return;
        self.lock();
        defer self.unlock();
        if (self.bg_pool != null) return;

        const n = if (num_threads == 0)
            bg_compiler_mod.recommendedWorkerCount()
        else
            @min(num_threads, bg_compiler_mod.MAX_WORKER_THREADS);

        if (n == 0) return;

        const dispatcher_ref = bg_compiler_mod.DispatcherRef{
            .ptr = self,
            .compile_fn = bgCompileFn,
            .publish_fn = bgPublishFn,
            .remove_fn = bgRemoveFn,
        };

        const pool = try BgCompiler.init(self.allocator, dispatcher_ref, n);
        self.bg_pool = pool;
    }

    /// Shuts down and frees the background compilation pool.
    pub fn deinitBgCompiler(self: *JitDispatcher) void {
        self.lock();
        const pool = self.bg_pool;
        self.bg_pool = null;
        self.unlock();
        if (pool) |p| {
            p.deinit();
            self.allocator.destroy(p);
        }
    }

    /// Returns background compilation pool metrics if initialized.
    pub fn getBgCompilerMetrics(self: *const JitDispatcher) ?BgCompilerSnapshot {
        if (self.bg_pool) |pool| {
            return pool.getMetrics();
        }
        return null;
    }

    fn bgCompileFn(
        ptr: *anyopaque,
        func_idx: u32,
        tier: CompileJob.TargetTier,
        allocator: std.mem.Allocator,
    ) anyerror![]u8 {
        const self: *JitDispatcher = @ptrCast(@alignCast(ptr));
        const mod = self.module orelse return error.NoModule;
        const spec = try bg_artifacts.resolveModuleFuncSpec(mod, func_idx);

        const jit_tier: JitTier = switch (tier) {
            .optimizing => .optimizing,
            .tier3 => .tier3,
        };

        self.lockShared();
        var ic_index_offset: u32 = 0;
        for (self.compiled_funcs.items) |f| {
            if (f.func_idx == func_idx) {
                ic_index_offset = f.ic_index_offset;
                break;
            }
        }
        const store_ct = self.bg_constant_time;
        const store_tsan = self.bg_tsan_enabled;
        const z3_verify = self.enable_z3_verification;
        self.unlockShared();

        var compile_res = try compileFunctionJitWithNeuro(
            allocator,
            spec.func_type,
            spec.code,
            spec.imported_funcs,
            func_idx,
            jit_tier,
            spec.is_mem64,
            mod,
            store_ct,
            store_tsan,
            ic_index_offset,
            .{
                .pgo = if (self.enable_pgo_branch_counters) &self.pgo_profiler else null,
                .coverage = if (self.enable_jit_coverage) &self.coverage_generator else null,
                .formal_export = if (self.enable_formal_export) &self.formal_exporter else null,
                .policy = &self.neuro_policy,
                .policy_mutex = &self.policy_mutex,
                .verify_z3_passes = z3_verify,
            },
        );
        errdefer {
            freeDeoptMetadata(&compile_res.deopt_metadata);
            compile_res.call_patches.deinit();
            if (compile_res.exception_table.len > 0) allocator.free(compile_res.exception_table);
            gc_sp.freeSites(allocator, compile_res.gc_statepoints);
            if (compile_res.gc_root_locations.len > 0) allocator.free(compile_res.gc_root_locations);
            allocator.free(compile_res.code);
        }

        var code_buf = try allocator.alloc(u8, 4 + compile_res.code.len);
        errdefer allocator.free(code_buf);
        std.mem.writeInt(u32, code_buf[0..4], spec.type_idx, .little);
        @memcpy(code_buf[4..], compile_res.code);
        allocator.free(compile_res.code);

        try self.pending_bg_artifacts.store(self.allocator, func_idx, @backingInt(tier), .{
            .call_patches = compile_res.call_patches,
            .deopt_metadata = compile_res.deopt_metadata,
            .exception_table = compile_res.exception_table,
            .neuro_embedding = compile_res.neuro_embedding,
            .has_neuro_embedding = compile_res.has_neuro_embedding,
            // The pending artifact carries the GC statepoints too
            // (GC Phase 3.2): publishing installs them in place of
            // the baseline ones.
            .gc_statepoints = compile_res.gc_statepoints,
            .gc_root_locations = compile_res.gc_root_locations,
        });

        return code_buf;
    }

    fn bgPublishFn(
        ptr: *anyopaque,
        func_idx: u32,
        tier: CompileJob.TargetTier,
        code: [*]u8,
        code_len: usize,
        compile_ns: u64,
    ) void {
        const self: *JitDispatcher = @ptrCast(@alignCast(ptr));
        cache_gc_hooks.dispatchBgPublish(self, func_idx, tier, code, code_len, compile_ns);
    }

    fn bgRemoveFn(
        ptr: *anyopaque,
        func_idx: u32,
        tier: CompileJob.TargetTier,
    ) void {
        const self: *JitDispatcher = @ptrCast(@alignCast(ptr));
        self.pending_bg_artifacts.remove(self.allocator, func_idx, @backingInt(tier));
        self.lock();
        _ = self.compiling_set.remove(func_idx);
        self.unlock();
        if (self.active_compilations.fetchSub(1, .seq_cst) == 1) {
            notifyIdleIfZero(self);
        }
    }

    pub fn notifyIdleIfZero(self: *JitDispatcher) void {
        module_pkg.futexWake(&self.active_compilations, true);
    }

    pub fn waitUntilNoActiveCompilations(self: *JitDispatcher) void {
        while (true) {
            const cur = self.active_compilations.load(.seq_cst);
            if (cur == 0) return;
            module_pkg.futexWait(&self.active_compilations, cur);
        }
    }

    pub fn tryAddRef(self: *JitDispatcher) bool {
        while (true) {
            const cur = self.ref_count.load(.acquire);
            if (cur == 0) return false;
            if (self.ref_count.cmpxchgWeak(cur, cur + 1, .acq_rel, .acquire) == null) {
                return true;
            }
        }
    }

    pub fn decRef(self: *JitDispatcher) bool {
        if (self.cache_key != null) {
            const jit_mod = @import("../../jit.zig");
            return jit_mod.releaseGlobalCacheRef(self);
        }
        return self.ref_count.fetchSub(1, .seq_cst) == 1;
    }

    pub fn deinit(self: *JitDispatcher) void {
        if (!self.shared_in_cache.load(.acquire)) {
            if (self.module) |mod| {
                const current_disp = @atomicLoad(?*anyopaque, &mod.jit_dispatcher, .acquire);
                if (current_disp == @as(?*anyopaque, @ptrCast(self))) {
                    @atomicStore(?*anyopaque, @constCast(&mod.jit_dispatcher), null, .release);
                }
            }
        }

        if (self.cache_key) |key| {
            const jit_mod = @import("../../jit.zig");
            jit_mod.removeFromGlobalCache(key);
            std.heap.page_allocator.free(key);
            self.cache_key = null;
        }

        self.deinitBgCompiler();
        self.waitUntilNoActiveCompilations();
        self.lock();
        for (self.attached_stores.items) |s| {
            if (s.jit_dispatcher == @as(?*anyopaque, @ptrCast(self))) {
                s.jit_dispatcher = null;
                s.osr_callback = null;
                s.pgo_branch_callback = null;
            }
            s.jit_dispatcher_backref = null;
        }
        self.bg_store = null;
        self.attached_stores.deinit();
        self.interp_entry_counts.deinit();
        self.unlock();
        cache_gc_hooks.deinitDispatcherResources(self);
    }

    pub fn invalidateInlineCaches(self: *JitDispatcher) void {
        for (self.inline_cache_entries) |*entry| {
            for (&entry.targets) |*t| {
                @atomicStore(u32, &t.callee_idx, std.math.maxInt(u32), .release);
                t.callee_ptr = null;
                t.type_idx = std.math.maxInt(u32);
            }
        }
    }

    pub fn lock(self: *JitDispatcher) void {
        self.rw_lock.lock();
    }

    pub fn unlock(self: *JitDispatcher) void {
        self.rw_lock.unlock();
    }

    pub fn lockShared(self: *JitDispatcher) void {
        self.rw_lock.lockShared();
    }

    pub fn unlockShared(self: *JitDispatcher) void {
        self.rw_lock.unlockShared();
    }

    /// Registers a compiled function's GC statepoints in one attached
    /// store's heap, so a collection fired from inside the function
    /// can find the roots of its live frame. Registered code offsets
    /// are absolute: the address of the code that runs (the
    /// optimized allocation after promotion, the dispatcher buffer
    /// otherwise) plus the in-function offset.
    pub fn registerStatepointsForFunc(func: JitCompiledFunc, store: *Store) void {
        // One batch per function: the heap recompresses its RLE
        // statepoint table once, not once per site (GC Phase 3.1).
        const code_base = if (func.opt_ptr) |p| @intFromPtr(p) else func.code_offset;
        gc_mod.jit_registration.registerBatch(&store.gc_heap, func.gc_statepoints, code_base, func.gc_root_locations) catch {};
    }

    /// Removes a compiled function's GC statepoints from one
    /// attached store's heap (GC Phase 3.2): when promotion
    /// replaces a function's code, its old sites leave the table
    /// so the table never describes code that no longer runs.
    pub fn unregisterStatepointsForFunc(func: JitCompiledFunc, store: *Store) void {
        gc_mod.jit_registration.unregisterBatch(&store.gc_heap, func.gc_statepoints);
    }

    /// Registers a compiled function in the dispatcher.
    pub fn registerFunc(self: *JitDispatcher, func: JitCompiledFunc) !void {
        self.lock();
        defer self.unlock();
        try self.compiled_funcs.append(func);
        for (self.attached_stores.items) |attached| {
            registerStatepointsForFunc(func, attached);
        }
        const tracked_size = @max(func.code_size, if (func.is_lazy) @as(usize, 128) else 0);
        self.code_gc.current_size +|= tracked_size;

        if (func.func_idx < self.jit_code_ptrs.len) {
            const ptr = func.opt_ptr orelse self.jit_mem.ptr + func.code_offset;
            self.jit_code_ptrs[func.func_idx].store(@intFromPtr(ptr), .release);
            self.recordPerfMapSymbol(func.func_idx, @intFromPtr(ptr), func.code_size, func.tier);
        }
    }

    pub fn optimizeFunction(self: *JitDispatcher, store: *vm.Store, func_idx: u32) !void {
        self.lock();
        var ic_index_offset: u32 = 0;
        for (self.compiled_funcs.items) |f| {
            if (f.func_idx == func_idx) {
                if (f.tier == .optimizing or f.tier == .tier3) {
                    self.unlock();
                    return;
                }
                ic_index_offset = f.ic_index_offset;
                break;
            }
        }

        const mod = self.module orelse {
            self.unlock();
            return;
        };
        const spec = bg_artifacts.resolveModuleFuncSpec(mod, func_idx) catch |err| {
            self.unlock();
            return err;
        };
        const z3_verify = self.enable_z3_verification;
        self.unlock();

        var compile_res = try compileFunctionJitWithNeuro(
            self.allocator,
            spec.func_type,
            spec.code,
            spec.imported_funcs,
            func_idx,
            .optimizing,
            spec.is_mem64,
            mod,
            store.constant_time,
            store.tsan_enabled,
            ic_index_offset,
            .{
                .pgo = if (self.enable_pgo_branch_counters) &self.pgo_profiler else null,
                .coverage = if (self.enable_jit_coverage) &self.coverage_generator else null,
                .formal_export = if (self.enable_formal_export) &self.formal_exporter else null,
                .policy = &self.neuro_policy,
                .policy_mutex = &self.policy_mutex,
                .verify_z3_passes = z3_verify,
            },
        );
        defer freeDeoptMetadata(&compile_res.deopt_metadata);
        defer compile_res.call_patches.deinit();
        defer self.allocator.free(compile_res.code);
        var gc_fields_owned = true;
        defer if (gc_fields_owned) {
            gc_sp.freeSites(self.allocator, compile_res.gc_statepoints);
            if (compile_res.gc_root_locations.len > 0) self.allocator.free(compile_res.gc_root_locations);
        };
        var exception_table_owned = true;
        defer if (exception_table_owned) self.allocator.free(compile_res.exception_table);

        const mat = try osr_mod.materializeRxCodeWithMitigation(self.allocator, spec.type_idx, compile_res.code, func_idx);
        defer self.allocator.free(mat.buf);

        var opt_mem = try JitMemory.alloc(self.allocator, mat.buf.len);
        var opt_mem_owned = true;
        errdefer if (opt_mem_owned) opt_mem.deinit();

        if (compile_res.call_patches.items.len > 0) {
            const opt_entry = @intFromPtr(opt_mem.ptr) + mat.entry_offset;
            if (!bg_artifacts.patchCallTargets(mat.buf[mat.entry_offset..], opt_entry, compile_res.call_patches.items, self.jit_code_ptrs)) {
                opt_mem.deinit();
                opt_mem_owned = false;
                return;
            }
        }

        _ = try opt_mem.writeCode(mat.buf);
        opt_mem.protectAndFlush() catch |err| {
            if (err == error.PermissionDenied or err == error.AccessDenied) {
                opt_mem.deinit();
                opt_mem_owned = false;
                return;
            }
            return err;
        };
        if (opt_mem.interpreter_fallback) {
            opt_mem.deinit();
            opt_mem_owned = false;
            return;
        }

        var cloned_deopt = ArrayList(DeoptMetadata).init(self.allocator);
        errdefer freeDeoptMetadata(&cloned_deopt);
        for (compile_res.deopt_metadata.items) |meta| {
            var cloned_map = try meta.stack_map.clone(self.allocator);
            errdefer cloned_map.deinit();
            try cloned_deopt.append(.{
                .pc = meta.pc,
                .stack_map = cloned_map,
            });
        }

        var opt_entry_addr: usize = 0;
        {
            self.lock();
            defer self.unlock();

            var target_f: ?*JitCompiledFunc = null;
            for (self.compiled_funcs.items) |*f| {
                if (f.func_idx == func_idx) {
                    if (f.tier == .optimizing or f.tier == .tier3) {
                        opt_mem.deinit();
                        opt_mem_owned = false;
                        freeDeoptMetadata(&cloned_deopt);
                        return;
                    }
                    target_f = f;
                    break;
                }
            }
            const f = target_f orelse {
                opt_mem.deinit();
                opt_mem_owned = false;
                freeDeoptMetadata(&cloned_deopt);
                return;
            };

            try self.opt_memories.append(opt_mem);
            opt_mem_owned = false;

            if (f.opt_ptr != null or f.tier != .baseline) {
                self.obsolete_code_bytes +|= f.code_size;
            }
            self.code_gc.current_size +|= opt_mem.size;

            self.allocator.free(f.exception_table);
            f.exception_table = compile_res.exception_table;
            exception_table_owned = false;
            f.tier = .optimizing;
            f.opt_ptr = opt_mem.ptr + mat.entry_offset;
            f.code_size = compile_res.code.len;
            // GC Phase 3.2: the statepoint table follows the code
            // that actually runs. Retire the baseline sites from
            // every attached store, release them, install the
            // optimized sites in their place and register those.
            for (self.attached_stores.items) |attached| {
                unregisterStatepointsForFunc(f.*, attached);
            }
            gc_sp.freeSites(self.allocator, f.gc_statepoints);
            if (f.gc_root_locations.len > 0) self.allocator.free(f.gc_root_locations);
            f.gc_statepoints = compile_res.gc_statepoints;
            f.gc_root_locations = compile_res.gc_root_locations;
            gc_fields_owned = false;
            for (self.attached_stores.items) |attached| {
                registerStatepointsForFunc(f.*, attached);
            }
            opt_entry_addr = @intFromPtr(f.opt_ptr.?);
            if (compile_res.has_neuro_embedding) {
                f.neuro_embedding = compile_res.neuro_embedding;
                f.has_neuro_embedding = true;
            }
            if (f.func_idx < self.jit_code_ptrs.len) {
                self.jit_code_ptrs[f.func_idx].store(opt_entry_addr, .release);
            }
            if (f.func_idx < self.func_telemetry.len) {
                self.func_telemetry[f.func_idx].opt_feedback_done.store(0, .release);
            }
            self.recordPerfMapSymbol(f.func_idx, opt_entry_addr, f.code_size, f.tier);

            if (self.enable_jit_coverage) self.coverage_generator.markFunctionPromoted(func_idx);
            bg_artifacts.installDeoptMetadata(self.allocator, &self.deopt_metadata, &cloned_deopt, func_idx);
            cloned_deopt.deinit();
        }
        if (opt_entry_addr != 0) self.maybeCollectCodeCache(store, opt_entry_addr);
    }

    pub fn optimizeFunctionBg(dispatcher: *JitDispatcher, store: *vm.Store, func_idx: u32) void {
        dispatcher.optimizeFunction(store, func_idx) catch {};
        dispatcher.lock();
        _ = dispatcher.compiling_set.remove(func_idx);
        dispatcher.unlock();
        if (dispatcher.active_compilations.fetchSub(1, .seq_cst) == 1) {
            notifyIdleIfZero(dispatcher);
        }
    }

    pub fn optimizeFunctionLlvmBg(dispatcher: *JitDispatcher, store: *vm.Store, func_idx: u32) void {
        dispatcher.optimizeFunctionLlvm(store, func_idx) catch {};
        dispatcher.lock();
        _ = dispatcher.compiling_set.remove(func_idx + 100000);
        dispatcher.unlock();
        if (dispatcher.active_compilations.fetchSub(1, .seq_cst) == 1) {
            notifyIdleIfZero(dispatcher);
        }
    }

    pub fn compileLazyFunction(self: *JitDispatcher, func_idx: u32) !*const anyopaque {
        self.lazy_jit.slab_alloc = &self.slab_alloc;
        return try self.lazy_jit.compileForDispatcher(self, func_idx, self.bg_constant_time, self.bg_tsan_enabled);
    }

    pub fn optimizeFunctionLlvm(self: *JitDispatcher, store: *vm.Store, func_idx: u32) !void {
        return osr_mod.dispatchOptimizeLlvm(self, store, func_idx);
    }

    fn generateHostStubs(self: *JitDispatcher, store: *Store) !void {
        try host_stubs.generateHostStubs(self.module, store);
    }

    /// Wires this dispatcher's handleOsr callback into the given Store.
    pub fn attachToStore(self: *JitDispatcher, store: *Store) void {
        const Trampoline = struct {
            fn osrCallback(s: *Store, interp: *Interpreter, pc: usize) bool {
                const disp_ptr: *JitDispatcher = @ptrCast(@alignCast(s.jit_dispatcher orelse return false));
                return disp_ptr.handleOsr(s, interp, pc);
            }

            fn pgoBranchCallback(s: *Store, func_idx: u32, wasm_pc: u32, taken_true: bool) void {
                const disp_ptr: *JitDispatcher = @ptrCast(@alignCast(s.jit_dispatcher orelse return));
                disp_ptr.pgo_profiler.recordBranchAtPc(func_idx, wasm_pc, taken_true) catch {};
            }
        };
        self.lock();
        self.bg_store = store;
        self.bg_constant_time = store.constant_time;
        self.bg_tsan_enabled = store.tsan_enabled;
        var already_attached = false;
        for (self.attached_stores.items) |s| {
            if (s == store) {
                already_attached = true;
                break;
            }
        }
        if (already_attached) {
            store.jit_dispatcher_backref = self;
        } else if (self.attached_stores.append(store)) |_| {
            store.jit_dispatcher_backref = self;
            for (self.compiled_funcs.items) |f| {
                registerStatepointsForFunc(f, store);
            }
        } else |_| {
            self.bg_store = null;
        }
        if (self.module) |mod| {
            self.ensureFuncSlotsLocked(mod) catch {};
        }
        self.unlock();
        store.jit_dispatcher = self;
        store.osr_callback = Trampoline.osrCallback;
        store.pgo_branch_callback = if (self.enable_pgo_branch_counters) Trampoline.pgoBranchCallback else null;

        if (self.inline_cache_entries.len > 0) {
            if (store.jit_inline_caches == null or store.jit_inline_caches_len < self.inline_cache_entries.len) {
                if (store.jit_inline_caches) |old_ptr| {
                    const old_slice = @as([*]InlineCacheEntry, @ptrCast(@alignCast(old_ptr)))[0..store.jit_inline_caches_len];
                    store.allocator.free(old_slice);
                    store.jit_inline_caches = null;
                    store.jit_inline_caches_len = 0;
                }
                const entries = store.allocator.alloc(InlineCacheEntry, self.inline_cache_entries.len) catch return;
                for (entries) |*entry| {
                    entry.* = InlineCacheEntry{};
                }
                store.jit_inline_caches = entries.ptr;
                store.jit_inline_caches_len = entries.len;
            }
        }

        self.generateHostStubs(store) catch {};
        self.initBgCompiler(0) catch {};
    }

    /// Waits for active background jobs and detaches transient Store references cleanly.
    pub fn detachFromStore(self: *JitDispatcher, store: *Store) void {
        self.lock();
        var idx: usize = 0;
        while (idx < self.attached_stores.items.len) {
            if (self.attached_stores.items[idx] == store) {
                _ = self.attached_stores.unmanaged.swapRemove(idx);
                self.attached_stores.items = self.attached_stores.unmanaged.items;
                break;
            }
            idx += 1;
        }
        if (self.bg_store == store) self.bg_store = null;
        store.jit_dispatcher_backref = null;
        if (store.jit_dispatcher == @as(?*anyopaque, @ptrCast(self))) {
            store.jit_dispatcher = null;
            store.osr_callback = null;
            store.pgo_branch_callback = null;
        }
        self.unlock();
        self.waitUntilNoActiveCompilations();
    }

    pub fn handleOsr(self: *JitDispatcher, store: *Store, interpreter: *Interpreter, target_pc: usize) bool {
        return osr_mod.dispatchHandleOsr(self, store, interpreter, target_pc);
    }

    pub fn recordObservedSpeedupFeedback(
        self: *JitDispatcher,
        global_emb: [64]i8,
        real_speedup_pct: i32,
    ) void {
        self.policy_mutex.lock();
        defer self.policy_mutex.unlock();
        self.neuro_policy.updateOnlineFeedbackWithContext(global_emb, real_speedup_pct);
    }

    pub fn enablePerfMap(self: *JitDispatcher, is_container: bool) !void {
        return cache_gc_hooks.enablePerfMap(self, is_container);
    }

    pub fn recordPerfMapSymbol(self: *JitDispatcher, func_idx: u32, code_addr: usize, code_size: usize, tier: JitTier) void {
        cache_gc_hooks.recordPerfMapSymbol(self, func_idx, code_addr, code_size, tier);
    }

    pub fn attachCompilationCache(self: *JitDispatcher, cache: *aot_mod.CompilationCache, secret_key: ?[64]u8, public_key: [32]u8) void {
        cache_gc_hooks.attachCompilationCache(self, cache, secret_key, public_key);
    }

    pub fn lookupOrWarmCompilationCache(self: *JitDispatcher, store: *Store, source_bytes: ?[]const u8) !bool {
        return cache_gc_hooks.lookupOrWarmCompilationCache(self, store, source_bytes);
    }

    pub fn needsCodeGc(self: *JitDispatcher) bool {
        return cache_gc_hooks.needsCodeGc(self);
    }

    pub fn maybeCollectCodeCache(self: *JitDispatcher, store: ?*Store, current_pc: ?usize) void {
        cache_gc_hooks.maybeCollectCodeCache(self, store, current_pc);
    }

    pub fn invoke(self: *JitDispatcher, store: *Store, func_idx: u32, args: []const i64) !i64 {
        return safepoints.invokeWithTraps(self, store, func_idx, args);
    }

    pub fn compileBaselineFunction(self: *JitDispatcher, store: *Store, func_idx: u32) !void {
        return tier_promotion.compileBaselineFunction(self, store, func_idx);
    }

    pub fn onInterpreterEntry(self: *JitDispatcher, store: *Store, func_idx: u32) void {
        tier_promotion.onInterpreterEntry(self, store, func_idx);
    }

    pub fn jitRecordPgoBranch(
        jit_ctx: *disp.JitContext,
        func_idx: u32,
        wasm_pc_and_block: u64,
        taken_true: u64,
    ) callconv(.c) void {
        tier_promotion.jitRecordPgoBranch(jit_ctx, func_idx, wasm_pc_and_block, taken_true);
    }

    pub fn ensureFuncSlotsLocked(self: *JitDispatcher, mod: *const Module) !void {
        return tier_promotion.ensureFuncSlotsLocked(self, mod);
    }
};
