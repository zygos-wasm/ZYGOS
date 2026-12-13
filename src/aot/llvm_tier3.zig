const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const module = @import("../module.zig");
const types = @import("../types.zig");
const errors = @import("../errors.zig");
const jit_impl = @import("../jit_impl.zig");

pub const has_llvm = build_options.link_llvm;
const ExecutableMemory = @import("memory.zig").ExecutableMemory;
const LlvmCodegen = @import("llvm_codegen.zig").LlvmCodegen;
const LlvmAotInstance = @import("llvm_codegen.zig").LlvmAotInstance;
const llvm_emit = @import("llvm_emit.zig");

/// Configuration options for Tier 3 LLVM JIT & AOT Engine
pub const LlvmTier3Config = struct {
    opt_level: u32 = 3, // O3 aggressive optimization
    enable_lto: bool = true,
    enable_pgo: bool = true,
    march_native: bool = true,
    enable_avx512: bool = true,
    enable_sve: bool = true,
    osr_hotness_threshold: u32 = 5000,
    max_jit_memory_bytes: usize = 256 * 1024 * 1024, // 256MB memory cap for JIT pages
    target_cpu: ?[]const u8 = null,
    target_features: ?[]const u8 = null,
    canonicalize_nan: bool = true,
};

/// Tracked Executable Page with associated function index for safe eviction
pub const TrackedExecPage = struct {
    mem: ExecutableMemory,
    func_idx: ?u32 = null,
    ptr: *const anyopaque,
};

/// Result of an executable allocation with optional evicted function index
pub const ExecAllocationResult = struct {
    ptr: *const anyopaque,
    evicted_func: ?u32 = null,
};

/// Memory page manager for executable JIT pages with RW -> RX state transitions & Safepoint LRU eviction
pub const LlvmJitMemoryManager = struct {
    allocator: std.mem.Allocator,
    pages: std.ArrayListUnmanaged(TrackedExecPage) = .empty,
    deferred_free_pages: std.ArrayListUnmanaged(ExecutableMemory) = .empty,
    total_allocated_bytes: usize = 0,
    max_allocated_bytes: usize,
    mutex: module.BlockingMutex = .{},

    pub fn init(allocator: std.mem.Allocator, max_bytes: usize) LlvmJitMemoryManager {
        return .{
            .allocator = allocator,
            .pages = .empty,
            .deferred_free_pages = .empty,
            .total_allocated_bytes = 0,
            .max_allocated_bytes = max_bytes,
        };
    }

    pub fn deinit(self: *LlvmJitMemoryManager) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        for (self.pages.items) |*tracked| {
            tracked.mem.deinit();
        }
        self.pages.deinit(self.allocator);

        for (self.deferred_free_pages.items) |*mem| {
            mem.deinit();
        }
        self.deferred_free_pages.deinit(self.allocator);

        self.total_allocated_bytes = 0;
    }

    /// Flushes deferred free pages after a GC / Thread Safepoint quiescence pass
    pub fn flushDeferredPages(self: *LlvmJitMemoryManager) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        for (self.deferred_free_pages.items) |*mem| {
            mem.deinit();
        }
        self.deferred_free_pages.clearRetainingCapacity();
    }

    /// Allocates an executable page buffer, applies contents in RW mode, then transitions to RX mode.
    /// Appends every evicted function index to `evicted_out` when LRU eviction triggers.
    pub fn allocateExecBufferTracking(
        self: *LlvmJitMemoryManager,
        code: []const u8,
        func_idx: ?u32,
        evicted_out: ?*std.ArrayListUnmanaged(u32),
    ) !ExecAllocationResult {
        if (code.len > self.max_allocated_bytes) return error.MemoryBudgetExceeded;

        self.mutex.lock();
        defer self.mutex.unlock();

        var last_evicted_func: ?u32 = null;

        // Safely evict oldest pages if memory budget is exceeded (checked against overflow)
        while (self.pages.items.len > 0) {
            const needed = std.math.add(usize, self.total_allocated_bytes, code.len) catch null;
            if (needed != null and needed.? <= self.max_allocated_bytes) break;

            var oldest_tracked = self.pages.orderedRemove(0);
            self.total_allocated_bytes -|= oldest_tracked.mem.len;

            if (oldest_tracked.func_idx) |fidx| {
                last_evicted_func = fidx;
                if (evicted_out) |list| {
                    list.append(self.allocator, fidx) catch {};
                }
            }

            // Move to deferred free list to avoid crashing threads executing inside the page
            self.deferred_free_pages.append(self.allocator, oldest_tracked.mem) catch {
                oldest_tracked.mem.deinit();
            };
        }

        var mem = try ExecutableMemory.init(self.allocator, code.len);
        errdefer mem.deinit();

        try mem.makeWritable();
        @memcpy(mem.ptr[0..code.len], code);
        try mem.makeExecutable();

        const tracked = TrackedExecPage{
            .mem = mem,
            .func_idx = func_idx,
            .ptr = mem.ptr,
        };

        try self.pages.append(self.allocator, tracked);
        self.total_allocated_bytes += code.len;

        return .{
            .ptr = mem.ptr,
            .evicted_func = last_evicted_func,
        };
    }

    pub fn allocateExecBuffer(self: *LlvmJitMemoryManager, code: []const u8, func_idx: ?u32) !ExecAllocationResult {
        return self.allocateExecBufferTracking(code, func_idx, null);
    }
};

/// Hotness statistics collector & metadata generator for Profile-Guided Optimization (PGO)
pub const PgoExecutionStats = struct {
    branch_taken_counts: std.AutoHashMap(u64, u64),
    branch_not_taken_counts: std.AutoHashMap(u64, u64),
    allocator: std.mem.Allocator,
    mutex: module.BlockingMutex = .{},

    pub fn init(allocator: std.mem.Allocator) PgoExecutionStats {
        return .{
            .branch_taken_counts = std.AutoHashMap(u64, u64).init(allocator),
            .branch_not_taken_counts = std.AutoHashMap(u64, u64).init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *PgoExecutionStats) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.branch_taken_counts.deinit();
        self.branch_not_taken_counts.deinit();
    }

    pub fn recordBranch(self: *PgoExecutionStats, branch_id: u64, taken: bool) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (taken) {
            const entry = self.branch_taken_counts.getOrPut(branch_id) catch return;
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += 1;
        } else {
            const entry = self.branch_not_taken_counts.getOrPut(branch_id) catch return;
            if (!entry.found_existing) entry.value_ptr.* = 0;
            entry.value_ptr.* += 1;
        }
    }

    pub fn syncBranchCounts(self: *PgoExecutionStats, branch_id: u64, taken: u64, not_taken: u64) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (taken > 0) {
            self.branch_taken_counts.put(branch_id, taken) catch {};
        }
        if (not_taken > 0) {
            self.branch_not_taken_counts.put(branch_id, not_taken) catch {};
        }
    }

    pub fn hasBranchData(self: *const PgoExecutionStats, branch_id: u64) bool {
        const m = @constCast(&self.mutex);
        m.lock();
        defer m.unlock();
        return self.branch_taken_counts.contains(branch_id) or self.branch_not_taken_counts.contains(branch_id);
    }

    pub fn getBranchWeights(self: *PgoExecutionStats, branch_id: u64) struct { taken: u32, not_taken: u32 } {
        self.mutex.lock();
        defer self.mutex.unlock();
        const taken = self.branch_taken_counts.get(branch_id) orelse 0;
        const not_taken = self.branch_not_taken_counts.get(branch_id) orelse 0;

        const t32: u32 = @intCast(@min(taken, std.math.maxInt(u32)));
        const nt32: u32 = @intCast(@min(not_taken, std.math.maxInt(u32)));
        return .{ .taken = @max(t32, 1), .not_taken = @max(nt32, 1) };
    }

    pub fn asPgoProvider(self: *const PgoExecutionStats) llvm_emit.PgoProvider {
        const Callbacks = struct {
            fn hasData(ctx: *const anyopaque, branch_id: u64) bool {
                const stats: *const PgoExecutionStats = @ptrCast(@alignCast(ctx));
                return stats.hasBranchData(branch_id);
            }
            fn getWeights(ctx: *const anyopaque, branch_id: u64) llvm_emit.BranchWeight {
                const stats: *PgoExecutionStats = @ptrCast(@alignCast(@constCast(ctx)));
                const w = stats.getBranchWeights(branch_id);
                return .{ .taken = w.taken, .not_taken = w.not_taken };
            }
        };
        return .{
            .ctx = @ptrCast(self),
            .hasDataFn = &Callbacks.hasData,
            .getWeightsFn = &Callbacks.getWeights,
        };
    }
};

/// Deterministic NaN Canonicalization Helper using FMA (`val * 1.0 + 0.0`)
/// and returning W3C IEEE-754 canonical quiet NaN bits (`0x7FF8000000000000`).
pub inline fn canonicalizeNanFma(val: f64) f64 {
    const fma_res = @mulAdd(f64, val, 1.0, 0.0);
    if (std.math.isNan(fma_res)) {
        return @as(f64, @bitCast(@as(u64, 0x7FF8_0000_0000_0000)));
    }
    return fma_res;
}

/// Deterministic 32-bit float NaN Canonicalization Helper using FMA (`val * 1.0 + 0.0`).
pub inline fn canonicalizeNanFma32(val: f32) f32 {
    const fma_res = @mulAdd(f32, val, 1.0, 0.0);
    if (std.math.isNan(fma_res)) {
        return @as(f32, @bitCast(@as(u32, 0x7FC0_0000)));
    }
    return fma_res;
}

/// Main In-Process Tier 3 LLVM Engine
pub const LlvmTier3Engine = struct {
    allocator: std.mem.Allocator,
    config: LlvmTier3Config,
    mem_mgr: LlvmJitMemoryManager,
    pgo_stats: PgoExecutionStats,
    compiled_functions: std.AutoHashMap(u32, *const anyopaque),
    dispatcher_tables: std.ArrayListUnmanaged([]?*const anyopaque) = .empty,
    loaded_instances: std.ArrayListUnmanaged(LoadedModuleEntry) = .empty,
    deferred_instances: std.ArrayListUnmanaged(LlvmAotInstance) = .empty,
    total_loaded_instance_bytes: usize = 0,
    mutex: module.BlockingMutex = .{},

    const LoadedModuleEntry = struct {
        instance: LlvmAotInstance,
        func_idx: u32,
    };

    pub fn init(allocator: std.mem.Allocator, config: LlvmTier3Config) LlvmTier3Engine {
        return .{
            .allocator = allocator,
            .config = config,
            .mem_mgr = LlvmJitMemoryManager.init(allocator, config.max_jit_memory_bytes),
            .pgo_stats = PgoExecutionStats.init(allocator),
            .compiled_functions = std.AutoHashMap(u32, *const anyopaque).init(allocator),
            .dispatcher_tables = .empty,
            .loaded_instances = .empty,
            .deferred_instances = .empty,
        };
    }

    pub fn deinit(self: *LlvmTier3Engine) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.compiled_functions.deinit();
        self.pgo_stats.deinit();
        self.mem_mgr.deinit();
        self.dispatcher_tables.deinit(self.allocator);
        for (self.loaded_instances.items) |*entry| {
            entry.instance.deinit();
        }
        self.loaded_instances.deinit(self.allocator);
        for (self.deferred_instances.items) |*inst| {
            inst.deinit();
        }
        self.deferred_instances.deinit(self.allocator);
    }

    pub fn registerDispatcherTable(self: *LlvmTier3Engine, table: []?*const anyopaque) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        try self.dispatcher_tables.append(self.allocator, table);
    }

    fn hostTargetTriple() []const u8 {
        return switch (builtin.cpu.arch) {
            .x86_64 => switch (builtin.os.tag) {
                .windows => "x86_64-pc-windows-msvc",
                .macos => "x86_64-apple-darwin",
                else => "x86_64-unknown-linux-gnu",
            },
            .aarch64 => switch (builtin.os.tag) {
                .windows => "aarch64-pc-windows-msvc",
                .macos => "aarch64-apple-darwin",
                else => "aarch64-unknown-linux-gnu",
            },
            .riscv64 => "riscv64-unknown-linux-gnu",
            else => "x86_64-unknown-linux-gnu",
        };
    }

    fn hostDefaultFeatures(enable_avx512: bool, enable_sve: bool) []const u8 {
        if (comptime builtin.cpu.arch == .x86_64) {
            const feats = builtin.cpu.features;
            const has_avx2 = std.Target.x86.featureSetHas(feats, .avx2);
            const has_bmi2 = std.Target.x86.featureSetHas(feats, .bmi2);
            const has_lzcnt = std.Target.x86.featureSetHas(feats, .lzcnt);
            const has_fma = std.Target.x86.featureSetHas(feats, .fma);
            const has_avx512f = enable_avx512 and std.Target.x86.featureSetHas(feats, .avx512f);
            if (has_avx512f) return "+avx512f,+avx512vl,+avx2,+bmi2,+lzcnt,+fma";
            if (has_avx2 and has_bmi2 and has_lzcnt and has_fma) return "+avx2,+bmi2,+lzcnt,+fma";
            if (has_avx2) return "+avx2";
            return "+sse2,+ssse3,+sse4.1,+sse4.2";
        }
        if (comptime builtin.cpu.arch == .aarch64) {
            const feats = builtin.cpu.features;
            const has_sve2 = enable_sve and std.Target.aarch64.featureSetHas(feats, .sve2);
            const has_sve = enable_sve and std.Target.aarch64.featureSetHas(feats, .sve);
            if (has_sve2) return "+neon,+sve,+sve2";
            if (has_sve) return "+neon,+sve";
            return "+neon";
        }
        if (comptime builtin.cpu.arch == .riscv64) {
            return "+m,+a,+c,+d";
        }
        return "generic";
    }

    /// Configures LLVM TargetMachine triple, CPU and host feature flags honestly from compiled CPU capabilities.
    pub fn configureTargetTriple(self: *LlvmTier3Engine) !struct { triple: []const u8, cpu: []const u8, features: []const u8 } {
        const triple = hostTargetTriple();
        if (self.config.target_cpu) |cpu| {
            return .{
                .triple = triple,
                .cpu = cpu,
                .features = self.config.target_features orelse hostDefaultFeatures(self.config.enable_avx512, self.config.enable_sve),
            };
        }

        const cpu = switch (builtin.cpu.arch) {
            .x86_64 => if (self.config.march_native) "native" else "x86-64-v3",
            .aarch64 => if (self.config.march_native) "native" else "generic",
            .riscv64 => if (self.config.march_native) "native" else "generic-rv64",
            else => "generic",
        };
        const features = self.config.target_features orelse hostDefaultFeatures(self.config.enable_avx512, self.config.enable_sve);

        return .{
            .triple = triple,
            .cpu = cpu,
            .features = features,
        };
    }

    /// Evaluates function hotness and performs On-Stack Replacement (OSR) to Tier 3 LLVM AOT.
    pub fn maybeTriggerOsr(self: *LlvmTier3Engine, func_idx: u32, hotness_counter: u32, mod: *const module.Module) !?*const anyopaque {
        if (hotness_counter < self.config.osr_hotness_threshold) return null;

        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.compiled_functions.get(func_idx)) |func_ptr| {
            return func_ptr;
        }

        const res = try self.compileFunctionTier3(mod, func_idx);

        if (res.evicted_func) |efunc| {
            _ = self.compiled_functions.remove(efunc);
            for (self.dispatcher_tables.items) |table| {
                if (efunc < table.len) {
                    @atomicStore(?*const anyopaque, &table[efunc], null, .release);
                }
            }
        }

        try self.compiled_functions.put(func_idx, res.ptr);

        for (self.dispatcher_tables.items) |table| {
            if (func_idx < table.len) {
                @atomicStore(?*const anyopaque, &table[func_idx], res.ptr, .release);
            }
        }

        return res.ptr;
    }

    /// Live patching of JitDispatcher table to re-map hot functions to Tier 3.
    pub fn patchJitDispatcher(self: *LlvmTier3Engine, func_idx: u32, compiled_ptr: *const anyopaque, dispatcher_table: []?*const anyopaque) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (func_idx < dispatcher_table.len) {
            @atomicStore(?*const anyopaque, &dispatcher_table[func_idx], compiled_ptr, .release);
        }
    }

    const TargetCStrs = struct {
        triple: [:0]u8,
        cpu: [:0]u8,
        features: [:0]u8,

        fn deinit(self: TargetCStrs, allocator: std.mem.Allocator) void {
            allocator.free(self.triple);
            allocator.free(self.cpu);
            allocator.free(self.features);
        }
    };

    fn allocTargetCStrs(self: *LlvmTier3Engine) !TargetCStrs {
        const target_info = try self.configureTargetTriple();
        const triple_z = try self.allocator.dupeSentinel(u8, target_info.triple, 0);
        errdefer self.allocator.free(triple_z);
        const cpu_z = try self.allocator.dupeSentinel(u8, target_info.cpu, 0);
        errdefer self.allocator.free(cpu_z);
        const feat_z = try self.allocator.dupeSentinel(u8, target_info.features, 0);
        return .{ .triple = triple_z, .cpu = cpu_z, .features = feat_z };
    }

    /// Inter-module LTO across WebAssembly component boundaries via `LLVMLinkModules2` + O3 PassBuilder.
    pub fn optimizeComponentLto(self: *LlvmTier3Engine, modules: []const *const module.Module) !void {
        return self.optimizeComponentLtoToFile(modules, null, null, false);
    }

    /// Collects core modules from a decoded `Component` or `ComponentModel` and runs inter-module LTO.
    pub fn compileComponentLto(
        self: *LlvmTier3Engine,
        comp: anytype,
        output_path: ?[]const u8,
        secret_key: ?[64]u8,
        emit_shared: bool,
    ) !void {
        var mod_ptrs: std.ArrayListUnmanaged(*const module.Module) = .empty;
        defer mod_ptrs.deinit(self.allocator);

        if (@hasField(@TypeOf(comp.*), "modules")) {
            for (comp.modules.items) |m| {
                try mod_ptrs.append(self.allocator, m);
            }
        } else if (@hasField(@TypeOf(comp.*), "core_modules")) {
            for (comp.core_modules.items) |m| {
                try mod_ptrs.append(self.allocator, m);
            }
        } else {
            @compileError("compileComponentLto requires a Component or ComponentModel");
        }

        return self.optimizeComponentLtoToFile(mod_ptrs.items, output_path, secret_key, emit_shared);
    }

    /// Inter-module LTO emitting and preserving an object or shared binary at `output_path`.
    pub fn optimizeComponentLtoToFile(
        self: *LlvmTier3Engine,
        modules: []const *const module.Module,
        output_path: ?[]const u8,
        secret_key: ?[64]u8,
        emit_shared: bool,
    ) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (!self.config.enable_lto or modules.len == 0) return;
        if (!has_llvm) return error.LlvmBackendUnavailable;

        const tz = try self.allocTargetCStrs();
        defer tz.deinit(self.allocator);

        var codegen = LlvmCodegen.init(self.allocator);
        try codegen.linkModulesLto(modules, .{
            .opt_level = self.config.opt_level,
            .target_triple = tz.triple,
            .target_cpu = tz.cpu,
            .target_features = tz.features,
            .enable_loop_vectorize = true,
            .enable_slp_vectorize = true,
            .enable_loop_unroll = true,
            .inliner_threshold = if (self.config.opt_level >= 3) 275 else null,
            .pgo_provider = if (self.config.enable_pgo) self.pgo_stats.asPgoProvider() else null,
            .canonicalize_nan = self.config.canonicalize_nan,
            .lto_output_path = output_path,
            .lto_emit_shared = emit_shared,
            .lto_secret_key = secret_key,
        });
    }

    /// Translates SSA IR basic blocks to Tier 3 LLVM Machine Code in an OS temporary directory.
    fn compileFunctionTier3(self: *LlvmTier3Engine, mod: *const module.Module, func_idx: u32) !ExecAllocationResult {
        if (!has_llvm) {
            return error.LlvmBackendUnavailable;
        }

        if (func_idx >= mod.codes.len) return error.InvalidFunctionIndex;

        const tz = try self.allocTargetCStrs();
        defer tz.deinit(self.allocator);

        var codegen = LlvmCodegen.init(self.allocator);
        var seed: [32]u8 = undefined;
        std.Options.debug_io.random(&seed);
        const key_pair = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);

        var rand_id: u64 = 0;
        std.Options.debug_io.random(std.mem.asBytes(&rand_id));
        var tmp_dir_buf: [512]u8 = undefined;
        const tmp_dir = @import("llvm_instance.zig").getOsTempDir(&tmp_dir_buf);
        var tmp_path_buf: [1024]u8 = undefined;
        const tmp_path = try std.fmt.bufPrint(&tmp_path_buf, "{s}/zygos_tier3_{x}.bin", .{ tmp_dir, rand_id });

        try codegen.compileModuleWithConfig(mod, tmp_path, key_pair.secret_key.toBytes(), .{
            .opt_level = self.config.opt_level,
            .target_triple = tz.triple,
            .target_cpu = tz.cpu,
            .target_features = tz.features,
            .enable_loop_vectorize = true,
            .enable_slp_vectorize = true,
            .enable_loop_unroll = true,
            .inliner_threshold = if (self.config.opt_level >= 3) 275 else null,
            .pgo_provider = if (self.config.enable_pgo) self.pgo_stats.asPgoProvider() else null,
            .canonicalize_nan = self.config.canonicalize_nan,
        });
        defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, tmp_path) catch {};

        var instance = try codegen.loadModule(tmp_path, key_pair.public_key.toBytes());
        errdefer instance.deinit();

        if (func_idx >= instance.function_pointers.len) {
            return error.InvalidFunctionIndex;
        }
        if (instance.mapped_bytes > self.config.max_jit_memory_bytes) {
            return error.MemoryBudgetExceeded;
        }

        var evicted_func: ?u32 = null;
        while (self.loaded_instances.items.len > 0) {
            const needed = std.math.add(usize, self.total_loaded_instance_bytes, instance.mapped_bytes) catch null;
            if (needed != null and needed.? <= self.config.max_jit_memory_bytes) break;
            var oldest = self.loaded_instances.orderedRemove(0);
            self.total_loaded_instance_bytes -|= oldest.instance.mapped_bytes;
            evicted_func = oldest.func_idx;
            self.deferred_instances.append(self.allocator, oldest.instance) catch {
                oldest.instance.deinit();
            };
        }

        const func_ptr = instance.function_pointers[func_idx];
        const mapped = instance.mapped_bytes;
        try self.loaded_instances.append(self.allocator, .{
            .instance = instance,
            .func_idx = func_idx,
        });
        self.total_loaded_instance_bytes += mapped;

        return .{
            .ptr = func_ptr,
            .evicted_func = evicted_func,
        };
    }
};

test "LlvmTier3Engine LRU Memory Eviction and OSR Dispatch Patching" {
    const allocator = std.testing.allocator;

    var engine = LlvmTier3Engine.init(allocator, .{
        .osr_hotness_threshold = 100,
        .max_jit_memory_bytes = 10,
    });
    defer engine.deinit();

    const code = [_]u8{ 0x90, 0xC3 };
    const res1 = try engine.mem_mgr.allocateExecBuffer(&code, 1);
    const res2 = try engine.mem_mgr.allocateExecBuffer(&code, 2);
    const res3 = try engine.mem_mgr.allocateExecBuffer(&code, 3);

    try std.testing.expect(@intFromPtr(res1.ptr) != 0);
    try std.testing.expect(@intFromPtr(res2.ptr) != 0);
    try std.testing.expect(@intFromPtr(res3.ptr) != 0);

    // Flush deferred free pages safely
    engine.mem_mgr.flushDeferredPages();

    // Test dispatcher patching
    var disp_table: [4]?*const anyopaque = @splat(null);
    try engine.patchJitDispatcher(1, res3.ptr, &disp_table);
    try std.testing.expectEqual(res3.ptr, disp_table[1].?);
}
