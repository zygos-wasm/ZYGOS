const std = @import("std");
const module_pkg = @import("../../module.zig");
const vm = @import("../../vm.zig");
const disp = @import("../dispatcher.zig");
const tramp = @import("trampoline.zig");
const bg_artifacts = @import("bg_artifacts.zig");
const osr_mod = @import("../osr.zig");

const Module = module_pkg.Module;
const Store = vm.Store;
const jit = @import("../../jit_impl.zig");
const ArrayList = disp.ArrayList;
const CallPatch = disp.CallPatch;
const JitExceptionTableEntry = tramp.JitCompiledFunc.JitExceptionTableEntry;
const JitMemory = disp.JitMemory;
const DeoptMetadata = disp.DeoptMetadata;
const freeDeoptMetadata = disp.freeDeoptMetadata;
const JitDispatcher = tramp.JitDispatcher;

pub fn hasGdbBreakpointForFunc(store: *Store, func_idx: u32) bool {
    const gdb_ptr = store.gdb_state orelse return false;
    const active_inst = store.active_instance orelse return false;
    if (func_idx >= active_inst.func_addrs.len) return false;
    const func_addr = active_inst.func_addrs[func_idx];
    const gdb = @as(*@import("../../gdb.zig").GdbState, @ptrCast(@alignCast(gdb_ptr)));
    var it = gdb.breakpoints.keyIterator();
    while (it.next()) |bp_addr| {
        if ((bp_addr.* >> 32) == func_addr) return true;
    }
    return false;
}

pub fn ensureFuncSlotsLocked(self: *JitDispatcher, mod: *const Module) !void {
    var imported_funcs: usize = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .func) imported_funcs += 1;
    }
    const total_funcs = imported_funcs + mod.functions.len;
    if (total_funcs == 0) return;

    if (self.jit_code_ptrs.len == 0) {
        const ptrs = try self.allocator.alloc(std.atomic.Value(usize), total_funcs);
        for (ptrs) |*p| p.* = std.atomic.Value(usize).init(0);
        self.jit_code_ptrs = ptrs;
    }
    if (self.func_telemetry.len == 0) {
        const tel = try self.allocator.alloc(bg_artifacts.FuncPerfTelemetry, total_funcs);
        for (tel) |*t| t.* = .{};
        self.func_telemetry = tel;
    }
}

const jit_baseline = @import("../baseline.zig");

const gc_sp = @import("../gc_statepoints.zig");

fn publishBaselineCode(
    self: *JitDispatcher,
    func_idx: u32,
    spec: bg_artifacts.ModuleFuncSpec,
    machine_code: []const u8,
    prolog_size: u8,
    call_patches: []const CallPatch,
    deopt_meta: []const DeoptMetadata,
    exception_table: []const JitExceptionTableEntry,
    osr_entries: ?[]osr_mod.OsrEntry,
    gc_statepoints_in: []const gc_sp.GcStatepointSite,
    gc_root_locations: []const gc_sp.GcRootLocation,
) !bool {
    const mat = try osr_mod.materializeRxCodeWithMitigation(self.allocator, spec.type_idx, machine_code, func_idx);
    defer self.allocator.free(mat.buf);

    var opt_mem = try JitMemory.alloc(self.allocator, mat.buf.len);
    var opt_mem_owned = true;
    errdefer if (opt_mem_owned) opt_mem.deinit();

    if (call_patches.len > 0) {
        const entry_addr_tmp = @intFromPtr(opt_mem.ptr) + mat.entry_offset;
        if (!bg_artifacts.patchCallTargets(mat.buf[mat.entry_offset..], entry_addr_tmp, call_patches, self.jit_code_ptrs)) {
            opt_mem.deinit();
            opt_mem_owned = false;
            return false;
        }
    }

    _ = try opt_mem.writeCode(mat.buf);
    opt_mem.protectAndFlush() catch |err| {
        if (err == error.PermissionDenied or err == error.AccessDenied) {
            opt_mem.deinit();
            opt_mem_owned = false;
            return false;
        }
        return err;
    };
    if (opt_mem.interpreter_fallback) {
        opt_mem.deinit();
        opt_mem_owned = false;
        return false;
    }

    var cloned_deopt = ArrayList(DeoptMetadata).init(self.allocator);
    errdefer freeDeoptMetadata(&cloned_deopt);
    for (deopt_meta) |meta| {
        var cloned_map = try meta.stack_map.clone(self.allocator);
        errdefer cloned_map.deinit();
        try cloned_deopt.append(.{
            .pc = meta.pc,
            .stack_map = cloned_map,
        });
    }

    self.lock();
    defer self.unlock();
    for (self.compiled_funcs.items) |f| {
        if (f.func_idx == func_idx) {
            opt_mem.deinit();
            opt_mem_owned = false;
            freeDeoptMetadata(&cloned_deopt);
            return false;
        }
    }

    try self.opt_memories.append(opt_mem);
    opt_mem_owned = false;
    self.code_gc.current_size +|= opt_mem.size;

    const entry_ptr: [*]u8 = opt_mem.ptr + mat.entry_offset;
    const entry_addr = @intFromPtr(entry_ptr);
    const new_func: tramp.JitCompiledFunc = .{
        .code_offset = 0,
        .code_size = machine_code.len,
        .prolog_size = prolog_size,
        .func_idx = func_idx,
        .num_params = @intCast(spec.func_type.params.len),
        .has_return = spec.func_type.results.len > 0,
        .tier = .baseline,
        .opt_ptr = entry_ptr,
        .exception_table = exception_table,
        .ic_index_offset = 0,
        .gc_statepoints = gc_statepoints_in,
        .gc_root_locations = gc_root_locations,
    };
    try self.compiled_funcs.append(new_func);
    for (self.attached_stores.items) |attached| {
        JitDispatcher.registerStatepointsForFunc(new_func, attached);
    }

    if (func_idx < self.jit_code_ptrs.len) {
        self.jit_code_ptrs[func_idx].store(entry_addr, .release);
    }
    self.recordPerfMapSymbol(func_idx, entry_addr, machine_code.len, .baseline);
    bg_artifacts.installDeoptMetadata(self.allocator, &self.deopt_metadata, &cloned_deopt, func_idx);
    cloned_deopt.deinit();

    if (osr_entries) |oe| {
        bg_artifacts.installOsrEntries(&self.osr_entries, oe, entry_ptr);
    }
    return true;
}

pub fn compileBaselineFunction(self: *JitDispatcher, store: *Store, func_idx: u32) !void {
    if (self.jit_mem.interpreter_fallback) return;
    if (hasGdbBreakpointForFunc(store, func_idx)) return;

    self.lock();
    for (self.compiled_funcs.items) |f| {
        if (f.func_idx == func_idx) {
            self.unlock();
            return;
        }
    }
    if (self.compiling_set.contains(func_idx)) {
        self.unlock();
        return;
    }
    const mod = self.module orelse {
        self.unlock();
        return;
    };
    const spec = bg_artifacts.resolveModuleFuncSpec(mod, func_idx) catch |err| {
        self.unlock();
        return err;
    };
    if (spec.func_type.params.len > 6) {
        self.unlock();
        return;
    }
    ensureFuncSlotsLocked(self, mod) catch |err| {
        self.unlock();
        return err;
    };
    try self.compiling_set.put(func_idx, {});
    _ = self.active_compilations.fetchAdd(1, .seq_cst);
    self.unlock();

    defer {
        self.lock();
        _ = self.compiling_set.remove(func_idx);
        self.unlock();
        if (self.active_compilations.fetchSub(1, .seq_cst) == 1) {
            JitDispatcher.notifyIdleIfZero(self);
        }
    }

    if (!store.constant_time and !store.tsan_enabled) {
        if (try jit_baseline.tryCompileStreamingBaseline(self.allocator, spec.func_type, spec.code)) |streamed| {
            defer self.allocator.free(streamed.code);
            _ = try publishBaselineCode(self, func_idx, spec, streamed.code, 0, &.{}, &.{}, &.{}, null, &.{}, &.{});
            return;
        }
    }

    var osr_entries: ?[]osr_mod.OsrEntry = null;
    defer if (osr_entries) |oe| bg_artifacts.freeOsrEntriesSlice(self.allocator, oe);

    var compile_res = try disp.call_bridge.compileFunctionJitFull(
        self.allocator,
        spec.func_type,
        spec.code,
        spec.imported_funcs,
        func_idx,
        .baseline,
        spec.is_mem64,
        mod,
        store.constant_time,
        store.tsan_enabled,
        0,
        .{ .pgo = if (self.enable_pgo_branch_counters) &self.pgo_profiler else null, .coverage = if (self.enable_jit_coverage) &self.coverage_generator else null, .formal_export = if (self.enable_formal_export) &self.formal_exporter else null },
        &osr_entries,
    );
    defer freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();
    defer self.allocator.free(compile_res.code);
    var exception_table_owned = true;
    defer if (exception_table_owned) self.allocator.free(compile_res.exception_table);
    var gc_fields_owned = true;
    defer if (gc_fields_owned) {
        gc_sp.freeSites(self.allocator, compile_res.gc_statepoints);
        self.allocator.free(compile_res.gc_root_locations);
    };

    if (try publishBaselineCode(
        self,
        func_idx,
        spec,
        compile_res.code,
        compile_res.prolog_size,
        compile_res.call_patches.items,
        compile_res.deopt_metadata.items,
        compile_res.exception_table,
        osr_entries,
        compile_res.gc_statepoints,
        compile_res.gc_root_locations,
    )) {
        exception_table_owned = false;
        gc_fields_owned = false;
    }
}

pub fn onInterpreterEntry(self: *JitDispatcher, store: *Store, func_idx: u32) void {
    if (self.jit_mem.interpreter_fallback) return;
    if (hasGdbBreakpointForFunc(store, func_idx)) return;

    self.lock();
    for (self.compiled_funcs.items) |f| {
        if (f.func_idx == func_idx) {
            self.unlock();
            return;
        }
    }
    if (self.compiling_set.contains(func_idx)) {
        self.unlock();
        return;
    }
    const gop = self.interp_entry_counts.getOrPut(func_idx) catch {
        self.unlock();
        return;
    };
    if (!gop.found_existing) {
        gop.value_ptr.* = 1;
    } else {
        gop.value_ptr.* +|= 1;
    }
    const should_promote = gop.value_ptr.* >= self.interp_baseline_threshold;
    self.unlock();

    if (should_promote) {
        compileBaselineFunction(self, store, func_idx) catch {};
    }
}

pub fn jitRecordPgoBranch(
    jit_ctx: *disp.JitContext,
    func_idx: u32,
    wasm_pc_and_block: u64,
    taken_true: u64,
) callconv(.c) void {
    const disp_ptr = jit_ctx.jit_dispatcher orelse return;
    const self: *JitDispatcher = @ptrCast(@alignCast(disp_ptr));
    const block_id: u32 = @truncate(wasm_pc_and_block >> 32);
    const wasm_pc: u32 = @truncate(wasm_pc_and_block);
    self.pgo_profiler.recordBranchAndPcFast(func_idx, block_id, wasm_pc, taken_true != 0);
}
