const std = @import("std");
const builtin = @import("builtin");
const module_pkg = @import("../../module.zig");
const disp = @import("../dispatcher.zig");
const call_bridge = @import("call_bridge.zig");
const cache_gc_hooks = @import("cache_gc_hooks.zig");
const osr_mod = @import("../osr.zig");
const validator = @import("../../validator.zig");

const Module = module_pkg.Module;
const ArrayList = disp.ArrayList;
const JitCompiledFunc = disp.JitCompiledFunc;
const JitDispatcher = disp.JitDispatcher;
const JitMemory = disp.JitMemory;
const DeoptKey = disp.DeoptKey;
const DeoptMetadata = disp.DeoptMetadata;
const freeDeoptMetadata = disp.freeDeoptMetadata;
const InlineCacheEntry = disp.InlineCacheEntry;
const UnwindRegistration = disp.UnwindRegistration;
const CallPatch = call_bridge.CallPatch;
const CompiledFunctionResult = call_bridge.CompiledFunctionResult;
const gc_sp = @import("../gc_statepoints.zig");
const compileFunctionJitFull = call_bridge.compileFunctionJitFull;
const bg_artifacts = call_bridge.bg_artifacts;

/// Compiles an entire WASM module via the JIT pipeline and returns a ready Dispatcher.
pub fn compileModuleJit(allocator: std.mem.Allocator, mod: *const Module, constant_time: bool) !*JitDispatcher {
    var val = validator.Validator.init(allocator, mod);
    try val.validate();
    return compileModuleJitUnchecked(allocator, mod, constant_time, false);
}

pub fn compileModuleJitLazy(allocator: std.mem.Allocator, mod: *const Module, constant_time: bool) !*JitDispatcher {
    return compileModuleJitLazyExt(allocator, mod, constant_time, false);
}

pub fn compileModuleJitLazyExt(allocator: std.mem.Allocator, mod: *const Module, constant_time: bool, tsan_enabled: bool) !*JitDispatcher {
    return @import("../lazy_jit.zig").compileModuleJitLazy(allocator, mod, constant_time, tsan_enabled);
}

pub const BinaryImageJitResult = cache_gc_hooks.BinaryImageJitResult;
pub const compileModuleJitFromBinaryImage = cache_gc_hooks.compileModuleJitFromBinaryImage;

pub fn compileModuleJitExt(allocator: std.mem.Allocator, mod: *const Module, constant_time: bool, tsan_enabled: bool) !*JitDispatcher {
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
pub fn compileModuleJitUnchecked(allocator: std.mem.Allocator, mod: *const Module, constant_time: bool, tsan_enabled: bool) !*JitDispatcher {
    // The eager entry points compile with the dispatcher default for
    // branch counters (see JitDispatcher.enable_pgo_branch_counters).
    return compileModuleJitImpl(allocator, mod, constant_time, tsan_enabled, false, false, false);
}

/// Compiles an entire module with an explicit branch counter setting.
/// The returned dispatcher's enable_pgo_branch_counters field carries
/// the same setting, so later compiles through it stay consistent.
pub fn compileModuleJitWithPgo(allocator: std.mem.Allocator, mod: *const Module, constant_time: bool, pgo_branch_counters: bool) !*JitDispatcher {
    return compileModuleJitImpl(allocator, mod, constant_time, false, pgo_branch_counters, false, false);
}

/// Compiles an entire module with an explicit JIT coverage setting.
/// The returned dispatcher's enable_jit_coverage field carries
/// the same setting, so later compiles through it stay consistent.
pub fn compileModuleJitWithCoverage(allocator: std.mem.Allocator, mod: *const Module, constant_time: bool, jit_coverage: bool) !*JitDispatcher {
    return compileModuleJitImpl(allocator, mod, constant_time, false, false, jit_coverage, false);
}

/// Compiles an entire module with an explicit formal export setting.
/// The returned dispatcher's enable_formal_export field carries
/// the same setting, so later compiles through it stay consistent.
pub fn compileModuleJitWithFormalExport(allocator: std.mem.Allocator, mod: *const Module, constant_time: bool, formal_export: bool) !*JitDispatcher {
    return compileModuleJitImpl(allocator, mod, constant_time, false, false, false, formal_export);
}

fn compileModuleJitImpl(allocator: std.mem.Allocator, mod: *const Module, constant_time: bool, tsan_enabled: bool, pgo_branch_counters: bool, jit_coverage: bool, formal_export: bool) !*JitDispatcher {
    var total_code = ArrayList(u8).init(allocator);
    defer total_code.deinit();

    var funcs = ArrayList(JitCompiledFunc).init(allocator);
    defer funcs.deinit();
    errdefer {
        for (funcs.items) |f| {
            allocator.free(f.exception_table);
        }
    }

    var imported_funcs: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .func) imported_funcs += 1;
    }

    var dispatcher_deopt_metadata = std.AutoHashMap(DeoptKey, DeoptMetadata).init(allocator);
    errdefer {
        var it = dispatcher_deopt_metadata.valueIterator();
        while (it.next()) |meta| {
            meta.deinit();
        }
        dispatcher_deopt_metadata.deinit();
    }

    var module_call_patches = ArrayList(CallPatch).init(allocator);
    defer module_call_patches.deinit();

    const CompiledPiece = struct {
        func_idx: u32,
        type_idx: u32,
        param_count: usize,
        has_return: bool,
        ic_offset: u32,
        result: CompiledFunctionResult,
        osr_entries: []osr_mod.OsrEntry = &.{},

        fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
            alloc.free(self.result.code);
            freeDeoptMetadata(&self.result.deopt_metadata);
            self.result.call_patches.deinit();
            alloc.free(self.result.exception_table);
            gc_sp.freeSites(alloc, self.result.gc_statepoints);
            alloc.free(self.result.gc_root_locations);
            bg_artifacts.freeOsrEntriesSlice(alloc, self.osr_entries);
            self.osr_entries = &.{};
        }
    };

    const PieceOsrInstall = struct {
        entry_offset: usize,
        entries: []osr_mod.OsrEntry,
    };
    var piece_osrs = ArrayList(PieceOsrInstall).init(allocator);
    defer {
        for (piece_osrs.items) |po| {
            bg_artifacts.freeOsrEntriesSlice(allocator, po.entries);
        }
        piece_osrs.deinit();
    }

    const pieces = try allocator.alloc(?CompiledPiece, mod.codes.len);
    defer allocator.free(pieces);
    @memset(pieces, null);
    defer {
        for (pieces) |*maybe_piece| {
            if (maybe_piece.*) |*piece| {
                piece.deinit(allocator);
                maybe_piece.* = null;
            }
        }
    }

    var total_ic_count: u32 = 0;
    var mod_pgo = @import("../pgo_profiler.zig").PgoProfiler.init(allocator);
    var mod_pgo_owned = true;
    errdefer if (mod_pgo_owned) mod_pgo.deinit();
    var mod_coverage = @import("../coverage.zig").JitCodeCoverageGenerator.init(allocator);
    var mod_coverage_owned = true;
    errdefer if (mod_coverage_owned) mod_coverage.deinit();
    var mod_formal = @import("../formal_lean4_adapter.zig").FormalGraphExporter.init(allocator);
    var mod_formal_owned = true;
    errdefer if (mod_formal_owned) mod_formal.deinit();
    for (mod.codes, 0..) |code, i| {
        const type_idx = mod.functions[i];
        const func_type_def = mod.types[type_idx];
        const func_type = switch (func_type_def.def) {
            .func => |f| f,
            else => return error.ValidationError,
        };
        const func_idx = @as(u32, @intCast(i)) + imported_funcs;

        const is_mem64 = if (mod.memories.len > 0) mod.memories[0].limits.is_64 else false;
        var osr_entries: ?[]osr_mod.OsrEntry = null;
        errdefer if (osr_entries) |oe| bg_artifacts.freeOsrEntriesSlice(allocator, oe);
        const compile_result = compileFunctionJitFull(allocator, func_type, code, imported_funcs, func_idx, .baseline, is_mem64, mod, constant_time, tsan_enabled, total_ic_count, .{ .pgo = if (pgo_branch_counters) &mod_pgo else null, .coverage = if (jit_coverage) &mod_coverage else null, .formal_export = if (formal_export) &mod_formal else null }, &osr_entries) catch continue;

        const ic_offset = total_ic_count;
        total_ic_count += compile_result.call_indirect_count;
        pieces[i] = .{
            .func_idx = func_idx,
            .type_idx = type_idx,
            .param_count = func_type.params.len,
            .has_return = func_type.results.len > 0,
            .ic_offset = ic_offset,
            .result = compile_result,
            .osr_entries = osr_entries orelse &.{},
        };
    }

    // Drop callers whose direct-call targets failed compilation so they use interpreter fallback.
    var changed = true;
    while (changed) {
        changed = false;
        for (pieces) |*maybe_piece| {
            const piece = &(maybe_piece.* orelse continue);
            for (piece.result.call_patches.items) |patch| {
                const target_valid = if (patch.target_func_idx >= imported_funcs) blk: {
                    const local_idx: usize = @intCast(patch.target_func_idx - imported_funcs);
                    break :blk local_idx < pieces.len and pieces[local_idx] != null;
                } else false;
                if (!target_valid) {
                    piece.deinit(allocator);
                    maybe_piece.* = null;
                    changed = true;
                    break;
                }
            }
        }
    }

    for (pieces) |*maybe_piece| {
        const piece = &(maybe_piece.* orelse continue);
        if (comptime builtin.cpu.arch == .x86_64) if (!constant_time) {
            _ = try osr_mod.emitJitRxGuardSled(allocator, &total_code, piece.func_idx);
        };
        const offset = total_code.items.len;

        var sig_buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &sig_buf, piece.type_idx, .little);
        try total_code.appendSlice(&sig_buf);

        const entry_offset = offset + 4;

        for (piece.result.deopt_metadata.items) |meta| {
            var cloned_map = try meta.stack_map.clone(allocator);
            errdefer cloned_map.deinit();
            const key = DeoptKey{ .func_idx = piece.func_idx, .pc = meta.pc };
            if (dispatcher_deopt_metadata.fetchRemove(key)) |old| {
                var old_meta = old.value;
                old_meta.deinit();
            }
            try dispatcher_deopt_metadata.put(key, .{ .pc = meta.pc, .stack_map = cloned_map });
        }

        for (piece.result.call_patches.items) |patch| {
            try module_call_patches.append(.{
                .patch_pos = entry_offset + patch.patch_pos,
                .target_func_idx = patch.target_func_idx,
            });
        }

        try total_code.appendSlice(piece.result.code);
        try funcs.append(.{
            .code_offset = entry_offset,
            .code_size = piece.result.code.len,
            .prolog_size = piece.result.prolog_size,
            .func_idx = piece.func_idx,
            .num_params = @intCast(piece.param_count),
            .has_return = piece.has_return,
            .tier = .baseline,
            .opt_ptr = null,
            .exception_table = piece.result.exception_table,
            .ic_index_offset = piece.ic_offset,
            .gc_statepoints = piece.result.gc_statepoints,
            .gc_root_locations = piece.result.gc_root_locations,
        });
        piece.result.exception_table = &.{};
        piece.result.gc_statepoints = &.{};
        piece.result.gc_root_locations = &.{};
        if (piece.osr_entries.len > 0) {
            try piece_osrs.append(.{ .entry_offset = entry_offset, .entries = piece.osr_entries });
            piece.osr_entries = &.{};
        }
        piece.deinit(allocator);
        maybe_piece.* = null;
    }

    if (total_code.items.len == 0) {
        var jit_mem = try JitMemory.alloc(allocator, 4096);
        errdefer jit_mem.deinit();
        try jit_mem.protectAndFlush();

        const dispatcher = try allocator.create(JitDispatcher);
        dispatcher.* = JitDispatcher.init(allocator, jit_mem);
        dispatcher.enable_pgo_branch_counters = pgo_branch_counters;
        dispatcher.pgo_profiler.deinit();
        dispatcher.pgo_profiler = mod_pgo;
        mod_pgo_owned = false;
        dispatcher.enable_jit_coverage = jit_coverage;
        dispatcher.coverage_generator.deinit();
        dispatcher.coverage_generator = mod_coverage;
        mod_coverage_owned = false;
        dispatcher.enable_formal_export = formal_export;
        dispatcher.formal_exporter.deinit();
        dispatcher.formal_exporter = mod_formal;
        mod_formal_owned = false;
        dispatcher.module = mod;
        dispatcher.deopt_metadata = dispatcher_deopt_metadata;
        return dispatcher;
    }

    try bg_artifacts.patchModuleCallOffsets(total_code.items, funcs.items, module_call_patches.items);

    var base_rva_rt_funcs: usize = 0;
    var rt_funcs_count: u32 = 0;
    if (builtin.os.tag == .windows and funcs.items.len > 0) {
        const uw = try bg_artifacts.appendWindowsUnwindTable(&total_code, funcs.items);
        base_rva_rt_funcs = uw.base_rva;
        rt_funcs_count = uw.count;
    }

    var jit_mem = try JitMemory.alloc(allocator, total_code.items.len);
    var mem_owned_by_dispatcher = false;
    errdefer if (!mem_owned_by_dispatcher) jit_mem.deinit();
    _ = try jit_mem.writeCode(total_code.items);

    var unwind = UnwindRegistration.init(allocator);
    if (builtin.os.tag == .windows) {
        if (rt_funcs_count > 0) {
            unwind.registerWindowsTable(@intFromPtr(jit_mem.ptr), base_rva_rt_funcs, rt_funcs_count) catch {};
        }
    } else {
        unwind.register(@intFromPtr(jit_mem.ptr), total_code.items.len) catch {};
    }
    jit_mem.unwind_reg = unwind;
    try jit_mem.protectAndFlush();

    const dispatcher = try allocator.create(JitDispatcher);
    var disp_cleanup = true;
    errdefer if (disp_cleanup) {
        dispatcher.deinit();
        allocator.destroy(dispatcher);
    };
    dispatcher.* = JitDispatcher.init(allocator, jit_mem);
    dispatcher.enable_pgo_branch_counters = pgo_branch_counters;
    dispatcher.pgo_profiler.deinit();
    dispatcher.pgo_profiler = mod_pgo;
    mod_pgo_owned = false;
    dispatcher.enable_jit_coverage = jit_coverage;
    dispatcher.coverage_generator.deinit();
    dispatcher.coverage_generator = mod_coverage;
    mod_coverage_owned = false;
    dispatcher.enable_formal_export = formal_export;
    dispatcher.formal_exporter.deinit();
    dispatcher.formal_exporter = mod_formal;
    mod_formal_owned = false;
    mem_owned_by_dispatcher = true;
    dispatcher.module = mod;
    dispatcher.deopt_metadata = dispatcher_deopt_metadata;

    const total_funcs = mod.functions.len + imported_funcs;
    const code_ptrs = try allocator.alloc(std.atomic.Value(usize), total_funcs);
    for (code_ptrs) |*p| p.* = std.atomic.Value(usize).init(0);
    dispatcher.jit_code_ptrs = code_ptrs;

    const bg_art = @import("bg_artifacts.zig");
    const telemetry_slots = try allocator.alloc(bg_art.FuncPerfTelemetry, total_funcs);
    for (telemetry_slots) |*slot| slot.* = .{};
    dispatcher.func_telemetry = telemetry_slots;

    const inline_cache_entries = try allocator.alloc(InlineCacheEntry, total_ic_count);
    for (inline_cache_entries) |*entry| entry.* = InlineCacheEntry{};
    dispatcher.inline_cache_entries = inline_cache_entries;

    for (piece_osrs.items) |po| {
        bg_artifacts.installOsrEntries(&dispatcher.osr_entries, po.entries, dispatcher.jit_mem.ptr + po.entry_offset);
    }

    if (!dispatcher.jit_mem.interpreter_fallback) {
        for (funcs.items) |func| try dispatcher.registerFunc(func);
    } else {
        for (funcs.items) |func| try dispatcher.compiled_funcs.append(func);
    }
    disp_cleanup = false;
    return dispatcher;
}
