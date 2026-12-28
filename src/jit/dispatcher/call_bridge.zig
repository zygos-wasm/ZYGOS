const std = @import("std");
const builtin = @import("builtin");
const types = @import("../../types.zig");
const module_pkg = @import("../../module.zig");
const vm = @import("../../vm.zig");
const disp = @import("../dispatcher.zig");

const select_ctrl = @import("../selector/control.zig");
const promoteRelaxedSimdToNative = @import("../instruction_selector.zig").promoteRelaxedSimdToNative;
const deopt_safety = @import("../deopt_safety.zig");
pub const bg_artifacts = @import("bg_artifacts.zig");
const osr_mod = @import("../osr.zig");
pub const ssa_passes = @import("ssa_passes.zig");
const cache_gc_hooks = @import("cache_gc_hooks.zig");
const FuncType = types.FuncType;
const Module = module_pkg.Module;
const FuncBody = module_pkg.FuncBody;
const ArrayList = disp.ArrayList;
const ControlFlowGraph = disp.ControlFlowGraph;
const JitMemory = disp.JitMemory;
const buildCfg = disp.buildCfg;
const buildCfgWithOsr = disp.buildCfgWithOsr;
const ssa = disp.ssa;
const eliminateRedundantBoundsChecks = disp.eliminateRedundantBoundsChecks;
const LinearScanAllocator = disp.LinearScanAllocator;
const X64Reg = disp.X64Reg;
const selectInstructionsX64 = disp.selectInstructionsX64;
const selectInstructionsArm64 = disp.selectInstructionsArm64;
const selectInstructionsRiscV64 = disp.selectInstructionsRiscV64;
const selectInstructionsLoongArch64 = disp.selectInstructionsLoongArch64;
const X64Encoder = disp.X64Encoder;
const Arm64Encoder = disp.Arm64Encoder;
const RiscV64Encoder = disp.RiscV64Encoder;
const LoongArch64MachEncoder = disp.LoongArch64MachEncoder;
const emitPrologueX64 = disp.emitPrologueX64;
const emitEpilogueX64 = disp.emitEpilogueX64;
const emitPrologueArm64 = disp.emitPrologueArm64;
const emitArm64ParamSave = disp.emitArm64ParamSave;
const emitEpilogueArm64 = disp.emitEpilogueArm64;
const emitPrologueRiscV64WithSpills = disp.emitPrologueRiscV64WithSpills;
const emitRiscV64ParamSave = disp.emitRiscV64ParamSave;
const emitEpilogueRiscV64 = disp.emitEpilogueRiscV64;
const emitPrologueLoongArch64WithSpills = disp.emitPrologueLoongArch64WithSpills;
const emitLoongArch64ParamSave = disp.emitLoongArch64ParamSave;
const emitEpilogueLoongArch64 = disp.emitEpilogueLoongArch64;
const DeoptKey = disp.DeoptKey;
const DeoptMetadata = disp.DeoptMetadata;
const freeDeoptMetadata = disp.freeDeoptMetadata;
const JitCompiledFunc = disp.JitCompiledFunc;
const JitDispatcher = disp.JitDispatcher;
const UnwindRegistration = disp.UnwindRegistration;
const InlineCacheEntry = disp.InlineCacheEntry;

fn selectMachForArch(
    allocator: std.mem.Allocator,
    cfg: *const ControlFlowGraph,
    reg_map: []const u8,
    imported_funcs: u32,
    num_locals: u32,
    ic_index_offset: u32,
    func_idx: u32,
    site_roots: ?*const gc_liveness.SiteRootMap,
) !ArrayList(disp.jit.MachInstr) {
    _ = promoteRelaxedSimdToNative(@constCast(cfg)); // promotion pass runs before selection, for every architecture
    return switch (builtin.cpu.arch) {
        .x86_64 => select_ctrl.selectInstructionsX64WithRoots(allocator, cfg, reg_map, imported_funcs, num_locals, ic_index_offset, func_idx, site_roots),
        .aarch64 => selectInstructionsArm64(allocator, cfg, reg_map, imported_funcs, num_locals, ic_index_offset),
        .riscv64 => selectInstructionsRiscV64(allocator, cfg, reg_map, imported_funcs, num_locals, ic_index_offset),
        .loongarch64 => selectInstructionsLoongArch64(allocator, cfg, reg_map, imported_funcs, num_locals, ic_index_offset),
        else => error.UnsupportedArchitecture,
    };
}

const gc_sp = @import("../gc_statepoints.zig");
const gc_liveness = @import("../gc_liveness.zig");

pub const CallPatch = struct {
    patch_pos: usize,
    target_func_idx: u32,
};

pub const CompiledFunctionResult = struct {
    code: []const u8,
    deopt_metadata: ArrayList(DeoptMetadata),
    call_patches: ArrayList(CallPatch),
    exception_table: []const JitCompiledFunc.JitExceptionTableEntry = &.{},
    /// GC statepoint sites emitted in this function's code; empty
    /// when the function emitted none. On the optimized x86_64
    /// tiers each site carries its own root list, computed by
    /// liveness over the SSA pipeline (GC Phase 3.2); on the
    /// baseline tier of every architecture the sites share the
    /// function's root list below (GC Phase 3.3).
    gc_statepoints: []const gc_sp.GcStatepointSite = &.{},
    /// Root locations shared by every statepoint of this function
    /// that does not carry its own list: in this JIT locals are
    /// memory-resident, so each heap-typed local is a stack slot at
    /// (local index + 1) * 8 below the frame pointer.
    gc_root_locations: []const gc_sp.GcRootLocation = &.{},
    call_indirect_count: u32 = 0,
    prolog_size: u8 = 0,
    neuro_embedding: [64]i8 = @splat(0),
    has_neuro_embedding: bool = false,
};

pub const JitTier = enum {
    baseline,
    optimizing,
    tier3,
};

/// True for the local types whose values are GC heap references
/// managed by the segment table. funcref and externref live outside
/// the GC heap, and i31ref carries its value inline, so none of them
/// is a collection root.
fn isHeapRefLocalType(vt: types.ValType) bool {
    return switch (vt) {
        .anyref, .eqref, .structref, .arrayref => true,
        else => false,
    };
}

/// Computes the root locations of a function's heap-typed locals
/// (parameters first, then the declared local groups). Every local is
/// memory-resident in this JIT, living at (index + 1) * 8 below the
/// frame pointer, so each heap-typed local contributes one stack_slot
/// location, in local-index order.
fn computeGcRootLocations(
    allocator: std.mem.Allocator,
    func_type: FuncType,
    code: FuncBody,
) ![]const gc_sp.GcRootLocation {
    var count: usize = 0;
    for (func_type.params) |vt| {
        if (isHeapRefLocalType(vt)) count += 1;
    }
    for (code.locals) |group| {
        if (isHeapRefLocalType(group.type)) count += group.count;
    }
    if (count == 0) return &.{};
    const locations = try allocator.alloc(gc_sp.GcRootLocation, count);
    errdefer allocator.free(locations);
    var out: usize = 0;
    var local_idx: u32 = 0;
    for (func_type.params) |vt| {
        if (isHeapRefLocalType(vt)) {
            locations[out] = .{ .kind = .stack_slot, .index = (local_idx + 1) * 8 };
            out += 1;
        }
        local_idx += 1;
    }
    for (code.locals) |group| {
        var n: u32 = 0;
        while (n < group.count) : (n += 1) {
            if (isHeapRefLocalType(group.type)) {
                locations[out] = .{ .kind = .stack_slot, .index = (local_idx + 1) * 8 };
                out += 1;
            }
            local_idx += 1;
        }
    }
    return locations;
}

pub fn compileFunctionJit(
    allocator: std.mem.Allocator,
    func_type: FuncType,
    code: FuncBody,
    imported_funcs: u32,
    tier: JitTier,
    is_mem64: bool,
    module: ?*const Module,
    constant_time: bool,
) !CompiledFunctionResult {
    return compileFunctionJitExt(allocator, func_type, code, imported_funcs, tier, is_mem64, module, constant_time, false);
}

pub fn compileFunctionJitExt(
    allocator: std.mem.Allocator,
    func_type: FuncType,
    code: FuncBody,
    imported_funcs: u32,
    tier: JitTier,
    is_mem64: bool,
    module: ?*const Module,
    constant_time: bool,
    tsan_enabled: bool,
) !CompiledFunctionResult {
    return compileFunctionJitWithIcOffsetExt(
        allocator,
        func_type,
        code,
        imported_funcs,
        imported_funcs,
        tier,
        is_mem64,
        module,
        constant_time,
        tsan_enabled,
        0,
    );
}

pub fn compileFunctionJitWithIcOffset(
    allocator: std.mem.Allocator,
    func_type: FuncType,
    code: FuncBody,
    imported_funcs: u32,
    func_idx: u32,
    tier: JitTier,
    is_mem64: bool,
    module: ?*const Module,
    constant_time: bool,
    ic_index_offset: u32,
) !CompiledFunctionResult {
    return compileFunctionJitWithIcOffsetExt(
        allocator,
        func_type,
        code,
        imported_funcs,
        func_idx,
        tier,
        is_mem64,
        module,
        constant_time,
        false,
        ic_index_offset,
    );
}

pub const NeuroCompileCtx = struct {
    pgo: ?*const @import("../pgo_profiler.zig").PgoProfiler = null,
    coverage: ?*@import("../coverage.zig").JitCodeCoverageGenerator = null,
    formal_export: ?*@import("../formal_lean4_adapter.zig").FormalGraphExporter = null,
    policy: ?*@import("../neuro_policy.zig").QuantizedGnnPolicy = null,
    policy_mutex: ?*module_pkg.BlockingMutex = null,
    verify_z3_passes: bool = false,
    /// Optional out-pointer receiving the SSA pipeline's verification
    /// state for this compile, so a requested-but-skipped verification
    /// is visible to the caller instead of silent.
    z3_verification_out: ?*@import("../formal_verifier_z3.zig").VerificationState = null,
};

pub fn compileFunctionJitWithIcOffsetExt(
    allocator: std.mem.Allocator,
    func_type: FuncType,
    code: FuncBody,
    imported_funcs: u32,
    func_idx: u32,
    tier: JitTier,
    is_mem64: bool,
    module: ?*const Module,
    constant_time: bool,
    tsan_enabled: bool,
    ic_index_offset: u32,
) !CompiledFunctionResult {
    return compileFunctionJitWithNeuro(
        allocator,
        func_type,
        code,
        imported_funcs,
        func_idx,
        tier,
        is_mem64,
        module,
        constant_time,
        tsan_enabled,
        ic_index_offset,
        .{},
    );
}

pub fn compileFunctionJitWithNeuro(
    allocator: std.mem.Allocator,
    func_type: FuncType,
    code: FuncBody,
    imported_funcs: u32,
    func_idx: u32,
    tier: JitTier,
    is_mem64: bool,
    module: ?*const Module,
    constant_time: bool,
    tsan_enabled: bool,
    ic_index_offset: u32,
    neuro_ctx: NeuroCompileCtx,
) !CompiledFunctionResult {
    return compileFunctionJitFull(
        allocator,
        func_type,
        code,
        imported_funcs,
        func_idx,
        tier,
        is_mem64,
        module,
        constant_time,
        tsan_enabled,
        ic_index_offset,
        neuro_ctx,
        null,
    );
}

pub fn compileFunctionJitFull(
    allocator: std.mem.Allocator,
    func_type: FuncType,
    code: FuncBody,
    imported_funcs: u32,
    func_idx: u32,
    tier: JitTier,
    is_mem64: bool,
    module: ?*const Module,
    constant_time: bool,
    tsan_enabled: bool,
    ic_index_offset: u32,
    neuro_ctx: NeuroCompileCtx,
    out_osr_entries: ?*?[]osr_mod.OsrEntry,
) !CompiledFunctionResult {
    const start_time = @import("../../debug/telemetry.zig").getNsTimestamp();
    @import("../../vm/traps.zig").initHardwareSafepointPage() catch {};
    const capture_loops = out_osr_entries != null and std.mem.indexOfScalar(u8, code.code, 0x03) != null;
    var cfg = if (capture_loops)
        try buildCfgWithOsr(allocator, func_type, code, is_mem64, module, constant_time, &.{})
    else
        try buildCfg(allocator, func_type, code, is_mem64, module, constant_time);
    cfg.tsan_enabled = tsan_enabled;
    if (neuro_ctx.coverage) |cov| {
        try cov.registerCfgBlocks(func_idx, &cfg);
    }
    if (neuro_ctx.formal_export) |fe| {
        try fe.exportCfg(func_idx, &cfg);
    }
    defer cfg.deinit();

    var num_locals: u32 = @intCast(func_type.params.len);
    for (code.locals) |loc| {
        num_locals = std.math.add(u32, num_locals, loc.count) catch return error.ValidationError;
    }
    if (num_locals > 65536) return error.ValidationError;

    var opt_cfg_holder: ?ControlFlowGraph = null;
    defer if (opt_cfg_holder) |*c| c.deinit();

    if (tier == .optimizing or tier == .tier3) {
        const ssa_report = try ssa_passes.optimizeSsaAndLowerWithReport(allocator, &cfg, num_locals, neuro_ctx.verify_z3_passes);
        if (neuro_ctx.z3_verification_out) |out| out.* = ssa_report.verification;
        opt_cfg_holder = ssa_report.cfg;
    }

    const active_cfg = if (opt_cfg_holder) |*c| c else &cfg;

    var spill_weights: ?[]u16 = null;
    defer if (spill_weights) |sw| allocator.free(sw);

    var neuro_embedding: [64]i8 = @splat(0);
    var has_neuro_embedding = false;
    if (tier == .optimizing or tier == .tier3) {
        const bce_mod = @import("../bce.zig");
        _ = eliminateRedundantBoundsChecks(allocator, @constCast(active_cfg)) catch {};
        var stack_mem_limits: [16]bce_mod.MemoryLimit = undefined;
        var heap_mem_limits: ?[]bce_mod.MemoryLimit = null;
        defer if (heap_mem_limits) |slice| allocator.free(slice);
        const bce_mem_limits: []const bce_mod.MemoryLimit = if (module) |mod|
            bce_mod.collectDeclaredMemoryLimits(allocator, mod, &stack_mem_limits, &heap_mem_limits) catch &.{}
        else
            &.{};
        _ = bce_mod.eliminateBoundsChecksStatic(allocator, @constCast(active_cfg), bce_mem_limits) catch {};

        var neuro_jit = @import("../neuro_jit.zig").NeuroSymbolicJit.init(allocator);
        neuro_jit.verify_egraph_z3 = (tier == .tier3);
        defer neuro_jit.deinit();
        if (neuro_ctx.policy) |p| {
            if (neuro_ctx.policy_mutex) |pm| pm.lock();
            neuro_jit.policy = p.*;
            neuro_jit.policy.allocator = allocator;
            if (neuro_ctx.policy_mutex) |pm| pm.unlock();
        }
        const max_sw_vregs = @max(@as(usize, active_cfg.next_vreg) + 512, 512);
        spill_weights = allocator.alloc(u16, max_sw_vregs) catch null;
        if (neuro_jit.optimizeCfg(@constCast(active_cfg), func_idx, module, imported_funcs, neuro_ctx.pgo, spill_weights)) |nj_metrics| {
            neuro_embedding = nj_metrics.global_embedding;
            has_neuro_embedding = true;
            if (neuro_ctx.policy) |p| {
                if (neuro_ctx.policy_mutex) |pm| pm.lock();
                p.updateOnlineFeedbackWithContext(
                    nj_metrics.global_embedding,
                    @intCast(@min(nj_metrics.stallReductionPct(), 16)),
                );
                if (neuro_ctx.policy_mutex) |pm| pm.unlock();
            }
        } else |_| {}
    }

    var reg_alloc_ls = LinearScanAllocator.init(allocator);
    defer reg_alloc_ls.deinit();
    var reg_alloc_gc = ssa.GraphColoringAllocator.init(allocator);
    defer reg_alloc_gc.deinit();

    const use_gc_alloc = ((tier == .optimizing or tier == .tier3) and active_cfg.next_vreg < 1000);
    const reg_map = if (use_gc_alloc)
        try reg_alloc_gc.allocateWithWeights(active_cfg, spill_weights)
    else
        try reg_alloc_ls.allocate(active_cfg);

    const num_spill_slots: u32 = if (use_gc_alloc) reg_alloc_gc.num_spill_slots else reg_alloc_ls.num_spill_slots;
    if (use_gc_alloc) {
        if (reg_alloc_gc.spilled_vregs.items.len > 0) return error.RegisterSpillRequired;
    } else {
        if (reg_alloc_ls.has_spills) return error.RegisterSpillRequired;
    }

    // GC Phase 3.2: on the optimized tiers the safepoint roots are
    // per site -- SSA temporaries carrying heap references live in
    // registers, and which of them are live changes from site to
    // site -- so compute the liveness root map over the final CFG
    // and register allocation before selection. The baseline tier
    // keeps its function-wide root list and no map. A liveness
    // failure degrades to the shared list at registration time,
    // never to a failed compilation.
    var site_map: ?gc_liveness.SiteRootMap = null;
    defer if (site_map) |*m| m.deinit();
    if (tier != .baseline) {
        site_map = gc_liveness.computeSiteRoots(allocator, active_cfg, reg_map, func_type, code, module) catch null;
    }

    var base_mach = try selectMachForArch(allocator, active_cfg, reg_map, imported_funcs, num_locals, ic_index_offset, func_idx, if (site_map) |*m| m else null);
    defer base_mach.deinit();

    var osr_cfg_holder: ?ControlFlowGraph = null;
    defer if (osr_cfg_holder) |*oc| oc.deinit();
    var osr_site_map: ?gc_liveness.SiteRootMap = null;
    defer if (osr_site_map) |*m| m.deinit();
    var osr_alloc = LinearScanAllocator.init(allocator);
    defer osr_alloc.deinit();
    var osr_mach_holder: ?ArrayList(disp.jit.MachInstr) = null;
    defer if (osr_mach_holder) |*om| om.deinit();

    var encode_cfg: *const ControlFlowGraph = active_cfg;
    var encode_reg_map: []const u8 = reg_map;
    var encode_mach = base_mach.items;
    var encode_spill_slots: u32 = num_spill_slots;

    if (deopt_safety.hasDeoptSite(encode_mach) and !deopt_safety.restartIsSound(active_cfg, func_type.params.len)) {
        osr_cfg_holder = try buildCfgWithOsr(allocator, func_type, code, is_mem64, module, constant_time, &.{});
        const oc = &osr_cfg_holder.?;
        oc.tsan_enabled = tsan_enabled;
        const osr_reg_map = try osr_alloc.allocate(oc);
        if (osr_alloc.has_spills) return error.RegisterSpillRequired;
        // The rebuilt CFG is in baseline form, but this function's
        // tier is still an optimized one: its sites take the
        // liveness roots of the rebuilt CFG and allocation.
        if (tier != .baseline) {
            osr_site_map = gc_liveness.computeSiteRoots(allocator, oc, osr_reg_map, func_type, code, module) catch null;
        }
        osr_mach_holder = try selectMachForArch(allocator, oc, osr_reg_map, imported_funcs, num_locals, ic_index_offset, func_idx, if (osr_site_map) |*m| m else null);
        if (!deopt_safety.osrResumeIsSound(
            oc,
            osr_mach_holder.?.items,
            builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .riscv64,
            func_type,
            code,
        )) {
            return error.DeoptRestartUnsafe;
        }
        encode_cfg = oc;
        encode_reg_map = osr_reg_map;
        encode_mach = osr_mach_holder.?.items;
        encode_spill_slots = osr_alloc.num_spill_slots;
    }

    if (comptime builtin.cpu.arch == .x86_64) {
        var callee_saved_used = ArrayList(u8).init(allocator);
        defer callee_saved_used.deinit();
        try select_ctrl.computeCalleeSavedRegsX64(encode_cfg, encode_reg_map, false, &callee_saved_used);

        // Every tier registers the function's heap-typed locals:
        // locals are memory-resident in all tiers, so the list is
        // the shared fallback of every site and the whole story at
        // call sites. The optimized tiers add per-site lists on
        // top of it through the liveness map (GC Phase 3.2).
        const gc_root_locations: []const gc_sp.GcRootLocation =
            try computeGcRootLocations(allocator, func_type, code);
        var gc_roots_owned = gc_root_locations.len > 0;
        defer if (gc_roots_owned) allocator.free(gc_root_locations);

        var encoder = X64Encoder.init(allocator);
        encoder.num_spill_slots = encode_spill_slots;
        encoder.gc_root_count = @intCast(gc_root_locations.len);
        encoder.gc_capture_regs = (tier != .baseline);
        encoder.cfg = encode_cfg;
        encoder.reg_map = encode_reg_map;
        encoder.callee_saved_count = @intCast(callee_saved_used.items.len);
        encoder.used_callee_saved = callee_saved_used.items;
        encoder.func_idx = func_idx;
        encoder.pgo_profiler = if (neuro_ctx.pgo) |p| @constCast(p) else null;
        encoder.pgo_pc_only = (tier == .optimizing);
        // Coverage counters are keyed by the body CFG's block ids,
        // which the baseline encoder sees unchanged; the optimizing
        // tiers encode a rebuilt SSA graph whose block ids are a
        // different namespace, so they emit no entry increments.
        encoder.coverage_generator = if (tier == .baseline) neuro_ctx.coverage else null;
        defer encoder.deinit();

        try emitPrologueX64(&encoder, num_locals, @intCast(func_type.params.len), callee_saved_used.items);
        if (comptime builtin.cpu.arch == .x86_64) if (!constant_time) osr_mod.applyJitSprayingMitigation(allocator, &encoder.code, func_idx ^ 0x517cc1b7) catch {};
        const prolog_size = encoder.code.items.len;

        var i: u32 = 0;
        while (i < @as(u32, @intCast(func_type.params.len))) : (i += 1) {
            if (i < encode_reg_map.len) {
                const phys_reg = encode_reg_map[i];
                if (encoder.is_leaf_no_frame) {
                    const arg_reg = @import("../unwind.zig").x64IncomingArgReg(i);
                    if (phys_reg != arg_reg) try encoder.emitMovRegReg(phys_reg, arg_reg, 64);
                } else if (phys_reg >= 0x80) {
                    const local_offset = -@as(i32, @intCast((i + 1) * 8));
                    const spill_offset = -@as(i32, @intCast((num_locals + 2 + (phys_reg & 0x7F)) * 8));
                    try encoder.emitMemOp(&[_]u8{0x8B}, @backingInt(X64Reg.r10), @backingInt(X64Reg.rbp), local_offset, true);
                    try encoder.emitMemOp(&[_]u8{0x89}, @backingInt(X64Reg.r10), @backingInt(X64Reg.rbp), spill_offset, true);
                } else {
                    const local_offset = -@as(i32, @intCast((i + 1) * 8));
                    try encoder.emitMemOp(&[_]u8{0x8B}, phys_reg, @backingInt(X64Reg.rbp), local_offset, true);
                }
            }
        }

        for (encode_mach) |mi| {
            try encoder.encode(mi);
        }

        try encoder.encode(.{
            .kind = .label,
            .jump_target = 0xFFFFFFFE,
        });

        try encoder.encode(.{
            .kind = .label,
            .jump_target = 0xFFFFFFFF,
        });

        try emitEpilogueX64(&encoder, callee_saved_used.items);
        try encoder.resolveJumps();

        if (out_osr_entries) |out_ptr| {
            const is_leaf = @import("../unwind.zig").isTrueLeafX64(encode_cfg, num_locals, @intCast(func_type.params.len));
            out_ptr.* = if (encode_spill_slots > 0) &.{} else try bg_artifacts.collectOsrLoopEntries(
                allocator,
                func_idx,
                @intCast(func_type.params.len),
                num_locals,
                func_type,
                encode_cfg,
                encode_reg_map,
                &encoder.label_offsets,
                callee_saved_used.items,
                encoder.ctx_stack_offset,
                is_leaf,
            );
        }

        const result = try allocator.alloc(u8, encoder.code.items.len);
        @memcpy(result, encoder.code.items);

        const deopt_meta_list = encoder.deopt_metadata;
        encoder.deopt_metadata = ArrayList(DeoptMetadata).init(allocator);
        if (osr_cfg_holder != null) {
            try deopt_safety.attachOsrFrames(encode_cfg, deopt_meta_list.items, encode_reg_map);
        }

        const call_patches_list = encoder.call_patches;
        encoder.call_patches = ArrayList(CallPatch).init(allocator);

        const exception_table = try bg_artifacts.buildExceptionTable(allocator, encode_cfg, &encoder.label_offsets);

        const duration = @import("../../debug/telemetry.zig").getNsTimestamp() - start_time;
        _ = @import("../../debug/telemetry.zig").global_jit_compilation_time_ns.fetchAdd(@intCast(duration), .monotonic);
        if (comptime !@import("build_options").wasm_freestanding_minimal) {
            const prom = @import("../../metrics/prometheus.zig");
            prom.global_metrics.jit_compilations_total.inc();
            prom.global_metrics.jit_compile_latency_us.observe(@as(f64, @floatFromInt(duration)) / 1000.0);
        }

        const gc_sites = try encoder.gc_statepoints.toOwnedSlice();
        gc_roots_owned = false;
        return CompiledFunctionResult{
            .code = result,
            .deopt_metadata = deopt_meta_list,
            .call_patches = call_patches_list,
            .exception_table = exception_table,
            .call_indirect_count = encode_cfg.call_indirect_count,
            .prolog_size = @intCast(@min(prolog_size, 255)),
            .neuro_embedding = neuro_embedding,
            .has_neuro_embedding = has_neuro_embedding,
            .gc_statepoints = gc_sites,
            .gc_root_locations = gc_root_locations,
        };
    } else if (comptime builtin.cpu.arch == .aarch64 or builtin.cpu.arch == .riscv64 or builtin.cpu.arch == .loongarch64) {
        const EncoderT = if (comptime builtin.cpu.arch == .aarch64) Arm64Encoder else if (comptime builtin.cpu.arch == .riscv64) RiscV64Encoder else LoongArch64MachEncoder;
        const emitParamSaveFn = if (comptime builtin.cpu.arch == .aarch64) emitArm64ParamSave else if (comptime builtin.cpu.arch == .riscv64) emitRiscV64ParamSave else emitLoongArch64ParamSave;
        const emitEpilogueFn = if (comptime builtin.cpu.arch == .aarch64) emitEpilogueArm64 else if (comptime builtin.cpu.arch == .riscv64) emitEpilogueRiscV64 else emitEpilogueLoongArch64;

        // Every tier registers the function's heap-typed locals, as
        // on x86_64: locals are memory-resident in all tiers and the
        // frame convention is the same, so the shared root list is
        // valid on these architectures too (GC Phase 3.3). The sites
        // register with this list; per-site lists are the x86_64
        // optimized tiers' refinement (GC Phase 3.2).
        const gc_root_locations: []const gc_sp.GcRootLocation =
            try computeGcRootLocations(allocator, func_type, code);
        var gc_roots_owned = gc_root_locations.len > 0;
        defer if (gc_roots_owned) allocator.free(gc_root_locations);

        var encoder = EncoderT.init(allocator);
        encoder.gc_root_count = @intCast(gc_root_locations.len);
        encoder.reg_map = encode_reg_map;
        encoder.cfg = encode_cfg;
        encoder.func_idx = func_idx;
        encoder.coverage_generator = if (tier == .baseline) neuro_ctx.coverage else null;
        defer encoder.deinit();

        if (comptime builtin.cpu.arch == .aarch64) {
            encoder.num_params = @intCast(func_type.params.len);
            try emitPrologueArm64(&encoder, num_locals);
        } else if (comptime builtin.cpu.arch == .riscv64) {
            try emitPrologueRiscV64WithSpills(&encoder, num_locals, encode_spill_slots);
        } else {
            try emitPrologueLoongArch64WithSpills(&encoder, num_locals, encode_spill_slots);
        }
        try emitParamSaveFn(&encoder, num_locals, @intCast(func_type.params.len));

        for (encode_mach) |mi| {
            try encoder.encode(mi);
        }

        try encoder.encode(.{
            .kind = .label,
            .jump_target = 0xFFFFFFFE,
        });
        try encoder.encode(.{
            .kind = .label,
            .jump_target = 0xFFFFFFFF,
        });

        try emitEpilogueFn(&encoder);
        try encoder.resolveJumps();

        const result = try allocator.alloc(u8, encoder.code.items.len);
        @memcpy(result, encoder.code.items);

        const exception_table = try bg_artifacts.buildExceptionTable(allocator, encode_cfg, &encoder.label_offsets);

        const deopt_meta = encoder.deopt_metadata;
        encoder.deopt_metadata = ArrayList(DeoptMetadata).init(allocator);
        if (osr_cfg_holder != null) {
            try deopt_safety.attachOsrFrames(encode_cfg, deopt_meta.items, encode_reg_map);
        }

        const call_patches = encoder.call_patches;
        encoder.call_patches = ArrayList(CallPatch).init(allocator);

        const gc_sites = try encoder.gc_statepoints.toOwnedSlice();
        gc_roots_owned = false;

        const duration = @import("../../debug/telemetry.zig").getNsTimestamp() - start_time;
        _ = @import("../../debug/telemetry.zig").global_jit_compilation_time_ns.fetchAdd(@intCast(duration), .monotonic);
        if (comptime !@import("build_options").wasm_freestanding_minimal) {
            const prom = @import("../../metrics/prometheus.zig");
            prom.global_metrics.jit_compilations_total.inc();
            prom.global_metrics.jit_compile_latency_us.observe(@as(f64, @floatFromInt(duration)) / 1000.0);
        }

        return CompiledFunctionResult{
            .code = result,
            .deopt_metadata = deopt_meta,
            .call_patches = call_patches,
            .exception_table = exception_table,
            .gc_statepoints = gc_sites,
            .gc_root_locations = gc_root_locations,
            .call_indirect_count = encode_cfg.call_indirect_count,
            .neuro_embedding = neuro_embedding,
            .has_neuro_embedding = has_neuro_embedding,
        };
    } else {
        return error.UnsupportedArchitecture;
    }
}

const module_compile = @import("module_compile.zig");
pub const compileModuleJit = module_compile.compileModuleJit;
pub const compileModuleJitLazy = module_compile.compileModuleJitLazy;
pub const compileModuleJitLazyExt = module_compile.compileModuleJitLazyExt;
pub const BinaryImageJitResult = module_compile.BinaryImageJitResult;
pub const compileModuleJitFromBinaryImage = module_compile.compileModuleJitFromBinaryImage;
pub const compileModuleJitExt = module_compile.compileModuleJitExt;
pub const compileModuleJitUnchecked = module_compile.compileModuleJitUnchecked;
pub const compileModuleJitWithPgo = module_compile.compileModuleJitWithPgo;
pub const compileModuleJitWithCoverage = module_compile.compileModuleJitWithCoverage;
pub const compileModuleJitWithFormalExport = module_compile.compileModuleJitWithFormalExport;
