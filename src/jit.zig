const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const types = @import("types.zig");
const module = @import("module.zig");
const errors = @import("errors.zig");
const validator = @import("validator.zig");
pub const has_native_jit_arch = switch (builtin.cpu.arch) {
    .x86_64, .aarch64, .riscv64, .loongarch64 => true,
    else => false,
};
pub const has_native_jit = has_native_jit_arch and !build_options.pure_interpreter and !build_options.wasm_freestanding_minimal and !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding;

pub const impl = if (has_native_jit) @import("jit/dispatcher.zig") else struct {};
pub const smt_export = if (has_native_jit) @import("jit/smt_export.zig") else struct {};
pub const formal_verifier_z3 = if (has_native_jit) @import("jit/formal_verifier_z3.zig") else struct {};
pub const codegen_x86_64 = if (has_native_jit) @import("jit/codegen_x86_64.zig") else struct {};
pub const codegen_arm64 = if (has_native_jit) @import("jit/codegen_arm64.zig") else struct {};
pub const codegen_riscv64 = if (has_native_jit) @import("jit/codegen_riscv64.zig") else struct {};
pub const codegen_loongarch64 = if (has_native_jit) @import("jit/codegen_loongarch64.zig") else struct {};
pub const ebpf_codegen = if (has_native_jit) @import("jit/ebpf_codegen.zig") else struct {};
pub const formal_lean4 = if (has_native_jit) @import("jit/formal_lean4.zig") else struct {};
pub const formal_lean4_adapter = if (has_native_jit) @import("jit/formal_lean4_adapter.zig") else struct {};
pub const gc_statepoints = if (has_native_jit) @import("jit/gc_statepoints.zig") else struct {};
pub const isle_dsl = if (has_native_jit) @import("jit/isle_dsl.zig") else struct {};
pub const spectre_mitigation = if (has_native_jit) @import("jit/spectre_mitigation.zig") else struct {};
pub const pgo_profiler = if (has_native_jit) @import("jit/pgo_profiler.zig") else struct {};
pub const gpu_ptx_spirv = if (has_native_jit) @import("jit/gpu_ptx_spirv.zig") else struct {};
pub const tier2_5_loop_opt = if (has_native_jit) @import("jit/tier2_5_loop_opt.zig") else struct {};
pub const neuro_jit = if (has_native_jit) @import("jit/neuro_jit.zig") else struct {};
pub const neuro_graph = if (has_native_jit) neuro_jit.neuro_graph else struct {};
pub const neuro_policy = if (has_native_jit) neuro_jit.neuro_policy else struct {};
pub const neuro_egraph = if (has_native_jit) neuro_jit.neuro_egraph else struct {};
pub const neuro_layout = if (has_native_jit) neuro_jit.neuro_layout else struct {};

pub const JitDispatcher = if (has_native_jit) impl.JitDispatcher else struct {
    pub fn init(allocator: std.mem.Allocator) !@This() {
        _ = allocator;
        return .{};
    }
    pub fn deinit(self: *@This()) void {
        _ = self;
    }
    pub fn compileFunction(self: *@This(), mod: *const module.Module, func_idx: u32) !?*anyopaque {
        _ = self;
        _ = mod;
        _ = func_idx;
        return null;
    }
};

pub const JitContext = if (has_native_jit) impl.JitContext else struct {};

const GlobalCache = if (has_native_jit) struct {
    var mutex: module.BlockingMutex = .{};
    var cache: ?std.StringHashMap(*impl.JitDispatcher) = null;
} else struct {};

fn hashLimits(hasher: *std.crypto.hash.sha2.Sha256, limits: module.Limits) void {
    var val: [4]u8 = undefined;
    hasher.update(&[_]u8{ @intFromBool(limits.is_64), @intFromBool(limits.shared) });
    std.mem.writeInt(u32, &val, limits.min, .little);
    hasher.update(&val);
    if (limits.max) |max| {
        hasher.update(&[_]u8{1});
        std.mem.writeInt(u32, &val, max, .little);
        hasher.update(&val);
    } else {
        hasher.update(&[_]u8{0});
    }
}

fn hashRefMeta(hasher: *std.crypto.hash.sha2.Sha256, meta: types.RefMeta) void {
    var val: [4]u8 = undefined;
    hasher.update(&[_]u8{ @intFromBool(meta.nullable), @backingInt(meta.kind) });
    std.mem.writeInt(u32, &val, meta.type_idx, .little);
    hasher.update(&val);
}

fn hashFieldType(hasher: *std.crypto.hash.sha2.Sha256, field: types.FieldType) void {
    hasher.update(&[_]u8{@intFromBool(field.mutable)});
    switch (field.storage) {
        .i8 => hasher.update(&[_]u8{0}),
        .i16 => hasher.update(&[_]u8{1}),
        .val => |vt| hasher.update(&[_]u8{ 2, @backingInt(vt) }),
    }
    hashRefMeta(hasher, field.ref_meta);
}

fn hashUsize(hasher: *std.crypto.hash.sha2.Sha256, n: usize) void {
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, @intCast(n), .little);
    hasher.update(&buf);
}

fn hashModuleKey(
    mod: *const module.Module,
    constant_time: bool,
    tsan_enabled: bool,
) [64]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var val: [4]u8 = undefined;

    hasher.update(@tagName(builtin.cpu.arch));
    hasher.update(&[_]u8{0});
    hasher.update(@tagName(builtin.os.tag));
    hasher.update(&[_]u8{ @intFromBool(constant_time), @intFromBool(tsan_enabled) });

    hashUsize(&hasher, mod.types.len);
    for (mod.types) |ct| {
        hasher.update(&[_]u8{@intFromBool(ct.is_final)});
        std.mem.writeInt(u32, &val, ct.rec_group_id, .little);
        hasher.update(&val);
        hashUsize(&hasher, ct.super_types.len);
        for (ct.super_types) |st| {
            std.mem.writeInt(u32, &val, st, .little);
            hasher.update(&val);
        }
        switch (ct.def) {
            .func => |f| {
                hasher.update(&[_]u8{0});
                hashUsize(&hasher, f.params.len);
                for (f.params, 0..) |p, pi| {
                    hasher.update(&[_]u8{@backingInt(p)});
                    hashRefMeta(&hasher, f.paramMetaAt(pi));
                }
                hashUsize(&hasher, f.results.len);
                for (f.results, 0..) |r, ri| {
                    hasher.update(&[_]u8{@backingInt(r)});
                    hashRefMeta(&hasher, f.resultMetaAt(ri));
                }
            },
            .struct_type => |s| {
                hasher.update(&[_]u8{1});
                hashUsize(&hasher, s.fields.len);
                for (s.fields) |fld| {
                    hashFieldType(&hasher, fld);
                }
            },
            .array => |a| {
                hasher.update(&[_]u8{2});
                hashFieldType(&hasher, a.element);
            },
        }
    }

    hashUsize(&hasher, mod.imports.len);
    for (mod.imports) |imp| {
        hashUsize(&hasher, imp.module.len);
        hasher.update(imp.module);
        hashUsize(&hasher, imp.name.len);
        hasher.update(imp.name);
        switch (imp.desc) {
            .func => |type_idx| {
                hasher.update(&[_]u8{0});
                std.mem.writeInt(u32, &val, type_idx, .little);
                hasher.update(&val);
            },
            .table => |t| {
                hasher.update(&[_]u8{ 1, @backingInt(t.ref_type) });
                hashRefMeta(&hasher, t.ref_meta);
                hashLimits(&hasher, t.limits);
            },
            .memory => |m| {
                hasher.update(&[_]u8{2});
                hashLimits(&hasher, m.limits);
            },
            .global => |g| {
                hasher.update(&[_]u8{ 3, @backingInt(g.val_type), @intFromBool(g.mutable) });
                hashRefMeta(&hasher, g.ref_meta);
            },
            .tag => |tg| {
                hasher.update(&[_]u8{ 4, tg.attribute });
                std.mem.writeInt(u32, &val, tg.type_idx, .little);
                hasher.update(&val);
            },
        }
    }

    hashUsize(&hasher, mod.codes.len);
    for (mod.codes) |code| {
        hashUsize(&hasher, code.code.len);
        hasher.update(code.code);
        hashUsize(&hasher, code.locals.len);
        for (code.locals) |loc| {
            std.mem.writeInt(u32, &val, loc.count, .little);
            hasher.update(&val);
            std.mem.writeInt(u32, &val, @backingInt(loc.type), .little);
            hasher.update(&val);
            hashRefMeta(&hasher, loc.ref_meta);
        }
    }

    hashUsize(&hasher, mod.functions.len);
    for (mod.functions) |type_idx| {
        std.mem.writeInt(u32, &val, type_idx, .little);
        hasher.update(&val);
    }

    hashUsize(&hasher, mod.tables.len);
    for (mod.tables) |t| {
        std.mem.writeInt(u32, &val, @backingInt(t.ref_type), .little);
        hasher.update(&val);
        hashRefMeta(&hasher, t.ref_meta);
        hashLimits(&hasher, t.limits);
    }

    hashUsize(&hasher, mod.memories.len);
    for (mod.memories) |m| {
        hashLimits(&hasher, m.limits);
    }

    hashUsize(&hasher, mod.globals.len);
    for (mod.globals) |g| {
        hasher.update(&[_]u8{ @backingInt(g.type.val_type), @intFromBool(g.type.mutable) });
        hashRefMeta(&hasher, g.type.ref_meta);
        hashUsize(&hasher, g.init_expr.len);
        hasher.update(g.init_expr);
    }

    var hash_result: [32]u8 = undefined;
    hasher.final(&hash_result);
    return std.fmt.bytesToHex(&hash_result, .lower);
}

fn sameAllocator(a: std.mem.Allocator, b: std.mem.Allocator) bool {
    return a.ptr == b.ptr and a.vtable == b.vtable;
}

pub fn removeFromGlobalCache(key: []const u8) void {
    if (comptime !has_native_jit) return;
    GlobalCache.mutex.lock();
    defer GlobalCache.mutex.unlock();
    if (GlobalCache.cache) |*c| {
        _ = c.remove(key);
        if (c.count() == 0) {
            c.deinit();
            GlobalCache.cache = null;
        }
    }
}

pub fn releaseGlobalCacheRef(disp: *JitDispatcher) bool {
    if (comptime !has_native_jit) return true;
    GlobalCache.mutex.lock();
    defer GlobalCache.mutex.unlock();
    const prev = disp.ref_count.fetchSub(1, .seq_cst);
    if (prev == 1) {
        if (disp.cache_key) |key| {
            if (GlobalCache.cache) |*c| {
                _ = c.remove(key);
                if (c.count() == 0) {
                    c.deinit();
                    GlobalCache.cache = null;
                }
            }
            std.heap.page_allocator.free(key);
            disp.cache_key = null;
        }
        return true;
    }
    return false;
}

pub fn compileModuleJit(allocator: std.mem.Allocator, mod: *const module.Module, constant_time: bool) !*JitDispatcher {
    var val = validator.Validator.init(allocator, mod);
    try val.validate();
    return compileModuleJitUnchecked(allocator, mod, constant_time, false);
}

pub fn compileModuleJitExt(allocator: std.mem.Allocator, mod: *const module.Module, constant_time: bool, tsan_enabled: bool) !*JitDispatcher {
    var val = validator.Validator.init(allocator, mod);
    try val.validate();
    return compileModuleJitUnchecked(allocator, mod, constant_time, tsan_enabled);
}

/// Compiles a module that the caller has already validated.
///
/// This is the internal route for callers that ran the validator on
/// the same module themselves and must not pay for a second
/// validation. Compiling an unvalidated module can emit code for
/// programs the specification rejects.
pub fn compileModuleJitUnchecked(allocator: std.mem.Allocator, mod: *const module.Module, constant_time: bool, tsan_enabled: bool) !*JitDispatcher {
    if (comptime has_native_jit) {
        if (@atomicLoad(?*anyopaque, &mod.jit_dispatcher, .acquire)) |disp_ptr| {
            const disp = @as(*impl.JitDispatcher, @ptrCast(@alignCast(disp_ptr)));
            if (sameAllocator(disp.allocator, allocator) and disp.tryAddRef()) {
                return disp;
            }
        }

        const hash_hex = hashModuleKey(mod, constant_time, tsan_enabled);

        {
            GlobalCache.mutex.lock();
            defer GlobalCache.mutex.unlock();

            if (GlobalCache.cache) |*c| {
                if (c.get(&hash_hex)) |existing_disp| {
                    if (sameAllocator(existing_disp.allocator, allocator) and existing_disp.tryAddRef()) {
                        if (existing_disp.module != mod) {
                            existing_disp.shared_in_cache.store(true, .release);
                        }
                        const mut_mod = @constCast(mod);
                        @atomicStore(?*anyopaque, &mut_mod.jit_dispatcher, existing_disp, .release);
                        return existing_disp;
                    }
                }
            }
        }

        // Compile outside GlobalCache lock to avoid holding mutex across JIT compilation
        const disp = try impl.compileModuleJitUnchecked(allocator, mod, constant_time, tsan_enabled);
        var disp_owned = true;
        errdefer if (disp_owned) {
            disp.deinit();
            allocator.destroy(disp);
        };

        const key = try std.heap.page_allocator.dupe(u8, &hash_hex);
        var key_owned_by_cache = false;
        errdefer if (!key_owned_by_cache) std.heap.page_allocator.free(key);

        var raced_existing: ?*impl.JitDispatcher = null;
        {
            GlobalCache.mutex.lock();
            defer GlobalCache.mutex.unlock();

            if (GlobalCache.cache == null) {
                GlobalCache.cache = std.StringHashMap(*impl.JitDispatcher).init(std.heap.page_allocator);
            }

            if (GlobalCache.cache.?.get(&hash_hex)) |existing_disp| {
                if (sameAllocator(existing_disp.allocator, allocator) and existing_disp.tryAddRef()) {
                    if (existing_disp.module != mod) {
                        existing_disp.shared_in_cache.store(true, .release);
                    }
                    const mut_mod = @constCast(mod);
                    @atomicStore(?*anyopaque, &mut_mod.jit_dispatcher, existing_disp, .release);
                    raced_existing = existing_disp;
                } else {
                    const mut_mod = @constCast(mod);
                    @atomicStore(?*anyopaque, &mut_mod.jit_dispatcher, disp, .release);
                }
            } else {
                try GlobalCache.cache.?.put(key, disp);
                key_owned_by_cache = true;
                disp.cache_key = key;

                const mut_mod = @constCast(mod);
                @atomicStore(?*anyopaque, &mut_mod.jit_dispatcher, disp, .release);
            }
        }

        if (raced_existing) |existing_disp| {
            std.heap.page_allocator.free(key);
            disp.deinit();
            allocator.destroy(disp);
            disp_owned = false;
            return existing_disp;
        }
        disp_owned = false;
        return disp;
    } else {
        return error.Unsupported;
    }
}

// Explicit re-exports for test compatibility and JIT compliance
pub const buildCfg = if (has_native_jit) impl.buildCfg else struct {};
pub const X64Encoder = if (has_native_jit) impl.X64Encoder else struct {};
pub const Arm64Encoder = if (has_native_jit) impl.Arm64Encoder else struct {};
pub const isTrueLeafArm64 = if (has_native_jit) impl.isTrueLeafArm64 else struct {};
pub const emitPrologueArm64 = if (has_native_jit) impl.emitPrologueArm64 else struct {};
pub const emitEpilogueArm64 = if (has_native_jit) impl.emitEpilogueArm64 else struct {};
pub const emitPrologueX64 = if (has_native_jit) impl.emitPrologueX64 else struct {};
pub const emitEpilogueX64 = if (has_native_jit) impl.emitEpilogueX64 else struct {};
pub const X64Reg = if (has_native_jit) impl.X64Reg else struct {};
pub const compileFunctionJit = if (has_native_jit) impl.compileFunctionJit else struct {};
pub const JitMemory = if (has_native_jit) impl.JitMemory else struct {
    pub fn deinit(self: *@This()) void {
        _ = self;
    }
};
pub const HotnessProfiler = if (has_native_jit) impl.HotnessProfiler else struct {
    pub fn deinit(self: *@This()) void {
        _ = self;
    }
};
pub const StackMap = if (has_native_jit) impl.StackMap else struct {};
pub const DeoptMetadata = if (has_native_jit) impl.DeoptMetadata else struct {};
pub const CpuContext = if (has_native_jit) impl.CpuContext else struct {};
pub const executeDeoptTransition = if (has_native_jit) impl.executeDeoptTransition else struct {};
pub const InlineCache = if (has_native_jit) impl.InlineCache else struct {};
pub const InlineCacheTarget = if (has_native_jit) impl.InlineCacheTarget else struct {};
pub const InlineCacheEntry = if (has_native_jit) impl.InlineCacheEntry else struct {};
pub const eliminateRedundantBoundsChecks = if (has_native_jit) impl.eliminateRedundantBoundsChecks else struct {};
pub const JitCodeCacheGc = if (has_native_jit) impl.JitCodeCacheGc else struct {};
pub const applyJitSprayingMitigation = if (has_native_jit) impl.applyJitSprayingMitigation else struct {};
pub const UnwindRegistration = if (has_native_jit) impl.UnwindRegistration else struct {};
pub const flushInstructionCache = if (has_native_jit) impl.flushInstructionCache else struct {};
pub const ssa = if (has_native_jit) impl.ssa else struct {};
pub const reg_alloc = if (has_native_jit) @import("jit/reg_alloc.zig") else struct {};
pub const ir = if (has_native_jit) @import("jit/ir.zig") else struct {};
pub const peephole_superoptimizer = if (has_native_jit) @import("jit/peephole_superoptimizer.zig") else struct {};
pub const instruction_selector = if (has_native_jit) @import("jit/instruction_selector.zig") else struct {};
pub const loop_unroll = if (has_native_jit) @import("jit/loop_unroll.zig") else struct {};
pub const inliner = if (has_native_jit) @import("jit/inliner.zig") else struct {};
pub const call_ref_opt = if (has_native_jit) @import("jit/call_ref_opt.zig") else struct {};
pub const abi_trampolines = if (has_native_jit) @import("jit/dispatcher/abi_trampolines.zig") else struct {};
pub const ArrayList = if (has_native_jit) impl.ArrayList else struct {};

// Background JIT Compiler
pub const bg_compiler = if (has_native_jit) impl.bg_compiler_mod else struct {};
pub const BgCompiler = if (has_native_jit) impl.BgCompiler else struct {
    pub fn init(_: std.mem.Allocator, _: anytype, _: u32) !@This() {
        return .{};
    }
    pub fn deinit(_: *@This()) void {}
    pub fn submit(_: *@This(), _: anytype) bool {
        return false;
    }
};
pub const BgCompilerMetrics = if (has_native_jit) impl.BgCompilerMetrics else struct {};
pub const BgCompilerSnapshot = if (has_native_jit) impl.BgCompilerSnapshot else struct {};
pub const BgCompileTargetTier = if (has_native_jit)
    impl.CompileJob.TargetTier
else
    enum { optimizing, tier3 };
pub const CompileJob = if (has_native_jit) impl.CompileJob else struct {
    func_idx: u32 = 0,
    hotness_snapshot: u32 = 0,
    target_tier: BgCompileTargetTier = .optimizing,
};
pub const recommendedWorkerCount = if (has_native_jit) impl.recommendedWorkerCount else struct {
    pub fn call() u32 {
        return 0;
    }
}.call;
pub const JobQueue = if (has_native_jit) impl.bg_compiler_mod.JobQueue else struct {};
pub const BgSemaphore = if (has_native_jit) impl.bg_compiler_mod.BgSemaphore else struct {};
pub const threadSleep = if (has_native_jit) impl.bg_compiler_mod.threadSleep else struct {
    pub fn call(_: u64) void {}
}.call;
pub const DispatcherRef = if (has_native_jit) impl.DispatcherRef else struct {};
pub const MAX_QUEUE_DEPTH = if (has_native_jit) impl.MAX_QUEUE_DEPTH else 512;
pub const MAX_WORKER_THREADS = if (has_native_jit) impl.MAX_WORKER_THREADS else 8;

pub const perf_map = if (has_native_jit) @import("jit/perf_map.zig") else struct {};
pub const PerfMapGenerator = if (has_native_jit) perf_map.PerfMapGenerator else struct {};
pub const coverage = if (has_native_jit) @import("jit/coverage.zig") else struct {};

pub const formal_verifier = if (has_native_jit) @import("jit/formal_verifier.zig") else struct {};
pub const simd_opt = if (has_native_jit) @import("jit/simd_opt.zig") else struct {};
pub const LazyJitCompiler = if (has_native_jit) @import("jit/lazy_jit.zig").LazyJitCompiler else struct {};
