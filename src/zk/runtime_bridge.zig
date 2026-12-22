const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const types = @import("../types.zig");
const decoder_mod = @import("../decoder.zig");
const validator_mod = @import("../validator.zig");
const module_mod = @import("../module.zig");
const vm = @import("../vm.zig");
const jit_disp = @import("../jit/dispatcher.zig");
const pvk = @import("wasm_program_vk.zig");
const schema = @import("trace_schema.zig");
const prover = @import("zkwasm_prover.zig");
const stark_types = @import("stark_types.zig");
const wasm_trace_vm = @import("wasm_trace_vm.zig");

const ExecOutcome = struct {
    output: i64,
    final_mem_pages: u32,
    state_digest: [32]u8,
};

fn captureStoreState(store: *const vm.Store) struct { final_mem_pages: u32, state_digest: [32]u8 } {
    const mem_pages: u32 = if (store.mems.items.len > 0)
        @intCast(store.mems.items[0].data.len / pvk.WASM_PAGE_SIZE)
    else
        0;
    var hasher = wasm_trace_vm.StateDigestHasher.init(mem_pages);
    if (store.mems.items.len > 0) {
        for (store.mems.items[0].data, 0..) |byte, addr| {
            if (byte != 0) hasher.updateMemByte(@intCast(addr), byte);
        }
    }
    hasher.beginGlobals(store.globals.items.len);
    for (store.globals.items) |g| {
        switch (g.value) {
            .i32 => |v| hasher.updateGlobal(@as(u32, @bitCast(v)), true),
            .i64 => |v| hasher.updateGlobal(@bitCast(v), false),
            else => hasher.updateGlobal(0, false),
        }
    }
    return .{ .final_mem_pages = mem_pages, .state_digest = hasher.final() };
}

pub const ProvenVmResult = struct {
    output: i64,
    proof: prover.StarkProof,
    program_hash: [32]u8,

    pub fn deinit(self: *ProvenVmResult, allocator: std.mem.Allocator) void {
        self.proof.deinit(allocator);
    }
};

pub const supports_native_jit = !build_options.pure_interpreter and
    !builtin.cpu.arch.isWasm() and
    builtin.os.tag != .freestanding and
    builtin.os.tag != .uefi;

fn resolveExportFuncInfo(
    mod: *const module_mod.Module,
    export_name: []const u8,
) !struct { func_idx: u32, func_type: types.FuncType } {
    var imported_funcs: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .func) imported_funcs += 1;
    }

    for (mod.exports) |exp| {
        if (std.mem.eql(u8, exp.name, export_name)) {
            switch (exp.desc) {
                .func => |func_idx| {
                    if (func_idx < imported_funcs) return error.UnsupportedImportedFunction;
                    const local_idx = func_idx - imported_funcs;
                    if (local_idx >= mod.functions.len) return error.FunctionNotFound;
                    const type_idx = mod.functions[local_idx];
                    if (type_idx >= mod.types.len) return error.ValidationError;
                    const func_type = switch (mod.types[type_idx].def) {
                        .func => |f| f,
                        else => return error.ValidationError,
                    };
                    return .{ .func_idx = func_idx, .func_type = func_type };
                },
                else => return error.ExportNotFound,
            }
        }
    }
    return error.ExportNotFound;
}

fn buildVmArgs(
    allocator: std.mem.Allocator,
    func_type: types.FuncType,
    args: []const i64,
) ![]types.Value {
    if (args.len != func_type.params.len) return error.TypeMismatch;
    const val_args = try allocator.alloc(types.Value, args.len);
    errdefer allocator.free(val_args);
    for (args, func_type.params, 0..) |raw_arg, ptype, idx| {
        val_args[idx] = switch (ptype) {
            .i32 => .{ .i32 = @truncate(raw_arg) },
            .i64 => .{ .i64 = raw_arg },
            else => return error.UnsupportedParamType,
        };
    }
    return val_args;
}

fn buildJitArgs(
    allocator: std.mem.Allocator,
    func_type: types.FuncType,
    args: []const i64,
) ![]i64 {
    if (args.len != func_type.params.len) return error.TypeMismatch;
    const out = try allocator.alloc(i64, args.len);
    errdefer allocator.free(out);
    for (args, func_type.params, 0..) |raw_arg, ptype, idx| {
        out[idx] = switch (ptype) {
            .i32 => @as(i64, @as(i32, @truncate(raw_arg))),
            .i64 => raw_arg,
            else => return error.UnsupportedParamType,
        };
    }
    return out;
}

fn normalizeOutput(raw_val: i64, func_type: types.FuncType) !i64 {
    if (func_type.results.len > 1) return error.UnsupportedResultType;
    if (func_type.results.len == 0) return 0;
    return switch (func_type.results[0]) {
        .i32 => @as(i64, @as(i32, @truncate(raw_val))),
        .i64 => raw_val,
        else => error.UnsupportedResultType,
    };
}

fn valueToCanonicalI64(vals: []const types.Value, func_type: types.FuncType) !i64 {
    if (func_type.results.len > 1) return error.UnsupportedResultType;
    if (func_type.results.len == 0 or vals.len == 0) return 0;
    return switch (vals[0]) {
        .i32 => |v| @as(i64, v),
        .i64 => |v| v,
        else => error.UnsupportedResultType,
    };
}

fn execInstanceVm(
    allocator: std.mem.Allocator,
    mod: *const module_mod.Module,
    export_name: []const u8,
    export_func_type: types.FuncType,
    args: []const i64,
) !ExecOutcome {
    var store = vm.Store.init(allocator);
    defer store.deinit();
    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    const instance = try vm.instantiateUnchecked(allocator, &store, mod, &linker);
    defer instance.deinit();
    store.active_instance = instance;

    const val_args = try buildVmArgs(allocator, export_func_type, args);
    defer allocator.free(val_args);

    const results = try instance.invokeFunctionName(allocator, &store, export_name, val_args);
    defer allocator.free(results);

    const output = try valueToCanonicalI64(results, export_func_type);
    const st = captureStoreState(&store);
    return .{ .output = output, .final_mem_pages = st.final_mem_pages, .state_digest = st.state_digest };
}

fn execInstanceJit(
    allocator: std.mem.Allocator,
    mod: *const module_mod.Module,
    disp: *jit_disp.JitDispatcher,
    export_name: []const u8,
    func_idx: u32,
    export_func_type: types.FuncType,
    args: []const i64,
) !ExecOutcome {
    const jit_args = try buildJitArgs(allocator, export_func_type, args);
    defer allocator.free(jit_args);
    if (jit_args.len > 4) {
        return execInstanceVm(allocator, mod, export_name, export_func_type, args);
    }

    disp.lockBridge();
    defer disp.unlockBridge();

    var store = vm.Store.init(allocator);
    defer store.deinit();
    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    const instance = try vm.instantiateUnchecked(allocator, &store, mod, &linker);
    defer instance.deinit();
    store.active_instance = instance;
    disp.attachToStore(&store);
    defer disp.detachFromStore(&store);

    const raw_res = try disp.invoke(&store, func_idx, jit_args);
    const output = try normalizeOutput(raw_res, export_func_type);
    const st = captureStoreState(&store);
    return .{ .output = output, .final_mem_pages = st.final_mem_pages, .state_digest = st.state_digest };
}

fn runVmExport(
    allocator: std.mem.Allocator,
    wasm_bytes: []const u8,
    export_name: []const u8,
    args: []const i64,
) !ExecOutcome {
    var dec = decoder_mod.Decoder.init(wasm_bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var val = validator_mod.Validator.init(allocator, &mod);
    try val.validate();

    const export_info = try resolveExportFuncInfo(&mod, export_name);
    return try execInstanceVm(allocator, &mod, export_name, export_info.func_type, args);
}

fn runJitExport(
    allocator: std.mem.Allocator,
    wasm_bytes: []const u8,
    export_name: []const u8,
    args: []const i64,
) !ExecOutcome {
    var dec = decoder_mod.Decoder.init(wasm_bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var val = validator_mod.Validator.init(allocator, &mod);
    try val.validate();

    const export_info = try resolveExportFuncInfo(&mod, export_name);
    const disp = try jit_disp.compileModuleJitUnchecked(allocator, &mod, false, false);
    defer {
        disp.deinit();
        allocator.destroy(disp);
    }

    return try execInstanceJit(allocator, &mod, disp, export_name, export_info.func_idx, export_info.func_type, args);
}

/// Pre-decoded, validated, JIT-compiled, and ZK-preprocessed runtime bridge context
/// eliminating per-call module decoding, validation, JIT compilation, and ProgramVk setup.
pub const PreparedRuntimeBridge = struct {
    allocator: std.mem.Allocator,
    mod: *module_mod.Module,
    prog: pvk.PreparedProgram,
    lookup_data: schema.LookupTableData,
    disp: ?*jit_disp.JitDispatcher,
    program_hash: [32]u8,

    pub fn init(allocator: std.mem.Allocator, wasm_bytes: []const u8) !PreparedRuntimeBridge {
        const mod = try allocator.create(module_mod.Module);
        errdefer allocator.destroy(mod);

        var dec = decoder_mod.Decoder.init(wasm_bytes);
        mod.* = try dec.decode(allocator);
        errdefer mod.deinit();

        var val = validator_mod.Validator.init(allocator, mod);
        try val.validate();

        var prog = try pvk.PreparedProgram.compile(allocator, wasm_bytes);
        errdefer prog.deinit();

        var lookup_data = try schema.LookupTableData.build(allocator);
        errdefer lookup_data.deinit(allocator);

        var disp: ?*jit_disp.JitDispatcher = null;
        if (comptime supports_native_jit) {
            disp = try jit_disp.compileModuleJitUnchecked(allocator, mod, false, false);
        }
        errdefer if (disp) |d| {
            d.deinit();
            allocator.destroy(d);
        };

        var program_hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(wasm_bytes, &program_hash, .{});

        return .{
            .allocator = allocator,
            .mod = mod,
            .prog = prog,
            .lookup_data = lookup_data,
            .disp = disp,
            .program_hash = program_hash,
        };
    }

    pub fn deinit(self: *PreparedRuntimeBridge) void {
        if (self.disp) |d| {
            d.deinit();
            self.allocator.destroy(d);
        }
        self.lookup_data.deinit(self.allocator);
        self.prog.deinit();
        self.mod.deinit();
        self.allocator.destroy(self.mod);
    }

    pub fn proveVm(self: *const PreparedRuntimeBridge, export_name: []const u8, args: []const i64) !ProvenVmResult {
        return self.proveVmWithConfig(export_name, args, stark_types.friConfig());
    }

    pub fn proveVmWithConfig(self: *const PreparedRuntimeBridge, export_name: []const u8, args: []const i64, fri_cfg: prover.FriConfig) !ProvenVmResult {
        return self.proveVmWithOptions(export_name, args, .{ .fri_config = fri_cfg });
    }

    pub fn proveVmWithOptions(self: *const PreparedRuntimeBridge, export_name: []const u8, args: []const i64, opts: prover.ProverOptions) !ProvenVmResult {
        const export_info = try resolveExportFuncInfo(self.mod, export_name);
        const outcome = try execInstanceVm(self.allocator, self.mod, export_name, export_info.func_type, args);
        const proof = prover.ZkWasmProver.provePreparedCheckingStateWithOptions(
            self.allocator,
            &self.prog,
            &self.lookup_data,
            export_name,
            args,
            opts,
            outcome.output,
            outcome.final_mem_pages,
            outcome.state_digest,
        ) catch |e| return if (e == error.StateMismatch) error.VmTraceMismatch else e;
        return .{ .output = outcome.output, .proof = proof, .program_hash = self.program_hash };
    }

    pub fn proveJit(self: *const PreparedRuntimeBridge, export_name: []const u8, args: []const i64) !ProvenVmResult {
        return self.proveJitWithOptions(export_name, args, .{});
    }

    pub fn proveJitWithConfig(self: *const PreparedRuntimeBridge, export_name: []const u8, args: []const i64, fri_cfg: prover.FriConfig) !ProvenVmResult {
        return self.proveJitWithOptions(export_name, args, .{ .fri_config = fri_cfg });
    }

    pub fn proveJitWithOptions(self: *const PreparedRuntimeBridge, export_name: []const u8, args: []const i64, opts: prover.ProverOptions) !ProvenVmResult {
        const disp = self.disp orelse return self.proveVmWithOptions(export_name, args, opts);
        const export_info = try resolveExportFuncInfo(self.mod, export_name);
        const outcome = try execInstanceJit(self.allocator, self.mod, disp, export_name, export_info.func_idx, export_info.func_type, args);
        const proof = prover.ZkWasmProver.provePreparedCheckingStateWithOptions(
            self.allocator,
            &self.prog,
            &self.lookup_data,
            export_name,
            args,
            opts,
            outcome.output,
            outcome.final_mem_pages,
            outcome.state_digest,
        ) catch |e| return if (e == error.StateMismatch) error.JitTraceMismatch else e;
        return .{ .output = outcome.output, .proof = proof, .program_hash = self.program_hash };
    }
};

pub fn proveVmExecution(
    allocator: std.mem.Allocator,
    wasm_bytes: []const u8,
    export_name: []const u8,
    args: []const i64,
) !ProvenVmResult {
    return proveVmExecutionWithOptions(allocator, wasm_bytes, export_name, args, .{});
}

pub fn proveVmExecutionWithConfig(
    allocator: std.mem.Allocator,
    wasm_bytes: []const u8,
    export_name: []const u8,
    args: []const i64,
    fri_cfg: prover.FriConfig,
) !ProvenVmResult {
    return proveVmExecutionWithOptions(allocator, wasm_bytes, export_name, args, .{ .fri_config = fri_cfg });
}

pub fn proveVmExecutionWithOptions(
    allocator: std.mem.Allocator,
    wasm_bytes: []const u8,
    export_name: []const u8,
    args: []const i64,
    opts: prover.ProverOptions,
) !ProvenVmResult {
    var prog = try pvk.PreparedProgram.compile(allocator, wasm_bytes);
    defer prog.deinit();
    var lookup_data = try schema.LookupTableData.build(allocator);
    defer lookup_data.deinit(allocator);
    return provePreparedVmExecutionWithOptions(allocator, wasm_bytes, &prog, &lookup_data, export_name, args, opts);
}

pub fn provePreparedVmExecution(
    allocator: std.mem.Allocator,
    wasm_bytes: []const u8,
    prog: *const pvk.PreparedProgram,
    lookup_data: *const schema.LookupTableData,
    export_name: []const u8,
    args: []const i64,
) !ProvenVmResult {
    return provePreparedVmExecutionWithOptions(allocator, wasm_bytes, prog, lookup_data, export_name, args, .{});
}

pub fn provePreparedVmExecutionWithConfig(
    allocator: std.mem.Allocator,
    wasm_bytes: []const u8,
    prog: *const pvk.PreparedProgram,
    lookup_data: *const schema.LookupTableData,
    export_name: []const u8,
    args: []const i64,
    fri_cfg: prover.FriConfig,
) !ProvenVmResult {
    return provePreparedVmExecutionWithOptions(allocator, wasm_bytes, prog, lookup_data, export_name, args, .{ .fri_config = fri_cfg });
}

pub fn provePreparedVmExecutionWithOptions(
    allocator: std.mem.Allocator,
    wasm_bytes: []const u8,
    prog: *const pvk.PreparedProgram,
    lookup_data: *const schema.LookupTableData,
    export_name: []const u8,
    args: []const i64,
    opts: prover.ProverOptions,
) !ProvenVmResult {
    var program_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(wasm_bytes, &program_hash, .{});
    if (!std.mem.eql(u8, &program_hash, &prog.vk.wasm_sha256)) return error.ProgramVkMismatch;

    const outcome = try runVmExport(allocator, wasm_bytes, export_name, args);
    const proof = prover.ZkWasmProver.provePreparedCheckingStateWithOptions(
        allocator,
        prog,
        lookup_data,
        export_name,
        args,
        opts,
        outcome.output,
        outcome.final_mem_pages,
        outcome.state_digest,
    ) catch |e| return if (e == error.StateMismatch) error.VmTraceMismatch else e;
    return .{ .output = outcome.output, .proof = proof, .program_hash = program_hash };
}

pub fn proveJitExecution(
    allocator: std.mem.Allocator,
    wasm_bytes: []const u8,
    export_name: []const u8,
    args: []const i64,
) !ProvenVmResult {
    return proveJitExecutionWithOptions(allocator, wasm_bytes, export_name, args, .{});
}

pub fn proveJitExecutionWithConfig(
    allocator: std.mem.Allocator,
    wasm_bytes: []const u8,
    export_name: []const u8,
    args: []const i64,
    fri_cfg: prover.FriConfig,
) !ProvenVmResult {
    return proveJitExecutionWithOptions(allocator, wasm_bytes, export_name, args, .{ .fri_config = fri_cfg });
}

pub fn proveJitExecutionWithOptions(
    allocator: std.mem.Allocator,
    wasm_bytes: []const u8,
    export_name: []const u8,
    args: []const i64,
    opts: prover.ProverOptions,
) !ProvenVmResult {
    if (comptime !supports_native_jit) {
        return proveVmExecutionWithOptions(allocator, wasm_bytes, export_name, args, opts);
    }
    var prog = try pvk.PreparedProgram.compile(allocator, wasm_bytes);
    defer prog.deinit();
    var lookup_data = try schema.LookupTableData.build(allocator);
    defer lookup_data.deinit(allocator);
    return provePreparedJitExecutionWithOptions(allocator, wasm_bytes, &prog, &lookup_data, export_name, args, opts);
}

pub fn provePreparedJitExecution(
    allocator: std.mem.Allocator,
    wasm_bytes: []const u8,
    prog: *const pvk.PreparedProgram,
    lookup_data: *const schema.LookupTableData,
    export_name: []const u8,
    args: []const i64,
) !ProvenVmResult {
    return provePreparedJitExecutionWithOptions(allocator, wasm_bytes, prog, lookup_data, export_name, args, .{});
}

pub fn provePreparedJitExecutionWithConfig(
    allocator: std.mem.Allocator,
    wasm_bytes: []const u8,
    prog: *const pvk.PreparedProgram,
    lookup_data: *const schema.LookupTableData,
    export_name: []const u8,
    args: []const i64,
    fri_cfg: prover.FriConfig,
) !ProvenVmResult {
    return provePreparedJitExecutionWithOptions(allocator, wasm_bytes, prog, lookup_data, export_name, args, .{ .fri_config = fri_cfg });
}

pub fn provePreparedJitExecutionWithOptions(
    allocator: std.mem.Allocator,
    wasm_bytes: []const u8,
    prog: *const pvk.PreparedProgram,
    lookup_data: *const schema.LookupTableData,
    export_name: []const u8,
    args: []const i64,
    opts: prover.ProverOptions,
) !ProvenVmResult {
    if (comptime !supports_native_jit) {
        return provePreparedVmExecutionWithOptions(allocator, wasm_bytes, prog, lookup_data, export_name, args, opts);
    }
    var program_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(wasm_bytes, &program_hash, .{});
    if (!std.mem.eql(u8, &program_hash, &prog.vk.wasm_sha256)) return error.ProgramVkMismatch;

    const outcome = try runJitExport(allocator, wasm_bytes, export_name, args);
    const proof = prover.ZkWasmProver.provePreparedCheckingStateWithOptions(
        allocator,
        prog,
        lookup_data,
        export_name,
        args,
        opts,
        outcome.output,
        outcome.final_mem_pages,
        outcome.state_digest,
    ) catch |e| return if (e == error.StateMismatch) error.JitTraceMismatch else e;
    return .{ .output = outcome.output, .proof = proof, .program_hash = program_hash };
}
