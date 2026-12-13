const std = @import("std");
const module = @import("../module.zig");
const types = @import("../types.zig");
const ir = @import("../jit/ir.zig");
const ssa = @import("../jit/ssa.zig");
const c = @import("llvm_bindings.zig").c;

fn resolveImportedFuncSig(mod: *const module.Module, import_func_idx: u32) !types.FuncType {
    var cur: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .func) {
            if (cur == import_func_idx) {
                const tidx = imp.desc.func;
                if (tidx >= mod.types.len or mod.types[tidx].def != .func) return error.LlvmCodegenFailed;
                return mod.types[tidx].def.func;
            }
            cur += 1;
        }
    }
    return error.LlvmCodegenFailed;
}

fn findImportedFuncName(mod: *const module.Module, import_func_idx: u32) ?[]const u8 {
    var cur: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .func) {
            if (cur == import_func_idx) return imp.name;
            cur += 1;
        }
    }
    return null;
}

fn buildLlvmFuncType(ctx: anytype, sig: types.FuncType) !struct {
    param_types: []c.LLVMTypeRef,
    ret_type: c.LLVMTypeRef,
    fty: c.LLVMTypeRef,
} {
    const param_types = try ctx.allocator.alloc(c.LLVMTypeRef, sig.params.len + 1);
    errdefer ctx.allocator.free(param_types);
    param_types[0] = ctx.ptr_type;
    for (sig.params, 0..) |pt, pi| {
        param_types[pi + 1] = ctx.wasmTypeToLlvm(pt);
    }
    const ret_lt = if (sig.results.len > 0) ctx.wasmTypeToLlvm(sig.results[0]) else ctx.i64_type;
    const fty = c.LLVMFunctionType(ret_lt, param_types.ptr, @intCast(param_types.len), 0);
    return .{ .param_types = param_types, .ret_type = ret_lt, .fty = fty };
}

fn loadCallArgs(ctx: anytype, instr: ir.IrInstr, param_types: []const c.LLVMTypeRef) ![]c.LLVMValueRef {
    const call_args = try ctx.allocator.alloc(c.LLVMValueRef, param_types.len);
    errdefer ctx.allocator.free(call_args);
    call_args[0] = ctx.vmctx_param;
    const param_count = param_types.len - 1;
    for (0..param_count) |pi| {
        const arg_vreg: u16 = if (pi == 0)
            instr.src1.vreg
        else if (pi == 1)
            instr.src2.vreg
        else blk: {
            const extra_idx = instr.arg_start + @as(u32, @intCast(pi - 2));
            if (extra_idx >= ctx.cfg.extra_args.items.len) return error.LlvmCodegenFailed;
            break :blk ctx.cfg.extra_args.items[extra_idx];
        };
        call_args[pi + 1] = try ctx.loadVreg(arg_vreg, param_types[pi + 1]);
    }
    return call_args;
}

/// Lowers direct local calls, cross-module LTO calls, and VmContext imported calls into LLVM IR.
pub fn emitCall(ctx: anytype, instr: ir.IrInstr) !void {
    const target_idx: u32 = std.math.cast(u32, instr.extra) orelse return error.LlvmCodegenFailed;
    const is_import = target_idx < ctx.imported_funcs;

    const callee_sig: types.FuncType = if (is_import)
        try resolveImportedFuncSig(ctx.mod, target_idx)
    else blk: {
        const local_idx = target_idx - ctx.imported_funcs;
        if (local_idx >= ctx.mod.codes.len or local_idx >= ctx.mod.functions.len) return error.LlvmCodegenFailed;
        const tidx = ctx.mod.functions[local_idx];
        if (tidx >= ctx.mod.types.len or ctx.mod.types[tidx].def != .func) return error.LlvmCodegenFailed;
        break :blk ctx.mod.types[tidx].def.func;
    };
    if (callee_sig.results.len > 1) return error.UnsupportedInstruction;

    const sig_info = try buildLlvmFuncType(ctx, callee_sig);
    defer ctx.allocator.free(sig_info.param_types);
    const call_args = try loadCallArgs(ctx, instr, sig_info.param_types);
    defer ctx.allocator.free(call_args);

    const call_res = if (!is_import) blk: {
        const local_idx = target_idx - ctx.imported_funcs;
        var fname_buf: [48]u8 = undefined;
        const fname = try std.mem.printSentinel(&fname_buf, "{s}_{d}", .{ ctx.func_prefix, local_idx }, 0);
        const callee_fn = c.LLVMGetNamedFunction(ctx.llvm_mod, fname.ptr) orelse return error.LlvmCodegenFailed;
        break :blk c.LLVMBuildCall2(ctx.builder, sig_info.fty, callee_fn, call_args.ptr, @intCast(call_args.len), "call_res");
    } else if (ctx.lto_cross_module) blk: {
        const exp_name = findImportedFuncName(ctx.mod, target_idx) orelse return error.LlvmCodegenFailed;
        var sym_buf: [160]u8 = undefined;
        const sym = try std.mem.printSentinel(&sym_buf, "zygos_wasm_export_{s}", .{exp_name}, 0);
        const callee_fn = c.LLVMGetNamedFunction(ctx.llvm_mod, sym.ptr) orelse
            (c.LLVMAddFunction(ctx.llvm_mod, sym.ptr, sig_info.fty) orelse return error.LlvmCodegenFailed);
        break :blk c.LLVMBuildCall2(ctx.builder, sig_info.fty, callee_fn, call_args.ptr, @intCast(call_args.len), "lto_call_res");
    } else blk: {
        // Indirect call through VmContext.imported_funcs[target_idx] (field 6 in VmContext).
        const imp_arr_gep = c.LLVMBuildStructGEP2(ctx.builder, ctx.vmctx_struct_type, ctx.vmctx_param, 6, "imp_arr_gep");
        const imp_arr = c.LLVMBuildLoad2(ctx.builder, ctx.ptr_type, imp_arr_gep, "imp_arr");
        const arr_is_null = c.LLVMBuildICmp(ctx.builder, c.LLVMIntEQ, imp_arr, c.LLVMConstNull(ctx.ptr_type), "imp_arr_null");
        const trap_bb = c.LLVMAppendBasicBlockInContext(ctx.context, ctx.llvm_func, "imp_null_trap") orelse return error.LlvmCodegenFailed;
        const load_fn_bb = c.LLVMAppendBasicBlockInContext(ctx.context, ctx.llvm_func, "imp_load_fn") orelse return error.LlvmCodegenFailed;
        _ = c.LLVMBuildCondBr(ctx.builder, arr_is_null, trap_bb, load_fn_bb);

        c.LLVMPositionBuilderAtEnd(ctx.builder, trap_bb);
        ctx.emitTrapCall(7);

        c.LLVMPositionBuilderAtEnd(ctx.builder, load_fn_bb);
        const idx_val = c.LLVMConstInt(ctx.i64_type, target_idx, 0);
        const slot_gep = c.LLVMBuildGEP2(ctx.builder, ctx.ptr_type, imp_arr, &[_]c.LLVMValueRef{idx_val}, 1, "imp_slot_gep");
        const fn_ptr = c.LLVMBuildLoad2(ctx.builder, ctx.ptr_type, slot_gep, "imp_fn_ptr");
        const fn_is_null = c.LLVMBuildICmp(ctx.builder, c.LLVMIntEQ, fn_ptr, c.LLVMConstNull(ctx.ptr_type), "imp_fn_null");
        const fn_trap_bb = c.LLVMAppendBasicBlockInContext(ctx.context, ctx.llvm_func, "imp_fn_null_trap") orelse return error.LlvmCodegenFailed;
        const ok_bb = c.LLVMAppendBasicBlockInContext(ctx.context, ctx.llvm_func, "imp_call_ok") orelse return error.LlvmCodegenFailed;
        _ = c.LLVMBuildCondBr(ctx.builder, fn_is_null, fn_trap_bb, ok_bb);

        c.LLVMPositionBuilderAtEnd(ctx.builder, fn_trap_bb);
        ctx.emitTrapCall(7);

        c.LLVMPositionBuilderAtEnd(ctx.builder, ok_bb);
        break :blk c.LLVMBuildCall2(ctx.builder, sig_info.fty, fn_ptr, call_args.ptr, @intCast(call_args.len), "imp_call_res");
    };

    if (callee_sig.results.len > 0) {
        try ctx.storeVreg(instr.dst.vreg, call_res, sig_info.ret_type);
    }
}

/// Emits cross-module exported wrapper symbols `zygos_wasm_export_<name>` for LTO linking.
pub fn emitCrossModuleLtoExports(
    allocator: std.mem.Allocator,
    mod: *const module.Module,
    llvm_mod: c.LLVMModuleRef,
    builder: c.LLVMBuilderRef,
    context: c.LLVMContextRef,
    func_prefix: []const u8,
    llvm_funcs: []const c.LLVMValueRef,
    ptr_type: c.LLVMTypeRef,
    i32_type: c.LLVMTypeRef,
    i64_type: c.LLVMTypeRef,
    float_type: c.LLVMTypeRef,
    double_type: c.LLVMTypeRef,
    v128_type: c.LLVMTypeRef,
    wasmTypeToLlvmFn: *const fn (types.ValType, c.LLVMTypeRef, c.LLVMTypeRef, c.LLVMTypeRef, c.LLVMTypeRef, c.LLVMTypeRef) c.LLVMTypeRef,
) !void {
    const imported_funcs = countImported(mod);
    for (mod.exports) |exp| {
        if (exp.desc != .func) continue;
        const exp_idx = exp.desc.func;
        if (exp_idx < imported_funcs) continue;
        const local_idx = exp_idx - imported_funcs;
        if (local_idx >= llvm_funcs.len or local_idx >= mod.functions.len) continue;
        const tidx = mod.functions[local_idx];
        if (tidx >= mod.types.len or mod.types[tidx].def != .func) continue;
        const func_type = mod.types[tidx].def.func;
        if (func_type.results.len > 1) continue;

        var sym_buf: [160]u8 = undefined;
        const sym = std.mem.printSentinel(&sym_buf, "zygos_wasm_export_{s}", .{exp.name}, 0) catch continue;
        if (c.LLVMGetNamedFunction(llvm_mod, sym.ptr) != null) continue;

        var fname_buf: [48]u8 = undefined;
        const target_name = try std.mem.printSentinel(&fname_buf, "{s}_{d}", .{ func_prefix, local_idx }, 0);
        const target_fn = c.LLVMGetNamedFunction(llvm_mod, target_name.ptr) orelse continue;

        const param_types = try allocator.alloc(c.LLVMTypeRef, func_type.params.len + 1);
        defer allocator.free(param_types);
        param_types[0] = ptr_type;
        for (func_type.params, 0..) |pt, pi| {
            param_types[pi + 1] = wasmTypeToLlvmFn(pt, i32_type, i64_type, float_type, double_type, v128_type);
        }
        const ret_ty = if (func_type.results.len > 0)
            wasmTypeToLlvmFn(func_type.results[0], i32_type, i64_type, float_type, double_type, v128_type)
        else
            i64_type;
        const fty = c.LLVMFunctionType(ret_ty, param_types.ptr, @intCast(param_types.len), 0);
        const wrapper = c.LLVMAddFunction(llvm_mod, sym.ptr, fty) orelse continue;

        const entry_bb = c.LLVMAppendBasicBlockInContext(context, wrapper, "entry") orelse continue;
        c.LLVMPositionBuilderAtEnd(builder, entry_bb);
        const args = try allocator.alloc(c.LLVMValueRef, param_types.len);
        defer allocator.free(args);
        for (0..param_types.len) |pi| {
            args[pi] = c.LLVMGetParam(wrapper, @intCast(pi));
        }
        const res = c.LLVMBuildCall2(builder, fty, target_fn, args.ptr, @intCast(args.len), "lto_wrap_call");
        _ = c.LLVMBuildRet(builder, res);
    }
}

fn countImported(mod: *const module.Module) u32 {
    var cnt: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .func) cnt += 1;
    }
    return cnt;
}

/// Runs SSA dominance-based FenceElision over `cfg` and converts redundant `.atomic_fence` ops to `.nop`.
pub fn elideCfgRedundantFences(allocator: std.mem.Allocator, cfg: *ir.ControlFlowGraph, num_locals: u32) !usize {
    var has_fence = false;
    for (cfg.blocks.items) |bb| {
        for (bb.instructions.items) |instr| {
            if (instr.op == .atomic_fence) {
                has_fence = true;
                break;
            }
        }
        if (has_fence) break;
    }
    if (!has_fence) return 0;

    var ssa_ir = try ssa.toSsa(allocator, cfg, num_locals);
    defer ssa_ir.deinit();
    const elided = try ssa_ir.elideRedundantFences(allocator);
    if (elided == 0) return 0;

    // Preserve only the surviving fence occurrences in each basic block in order.
    for (cfg.blocks.items, 0..) |*bb, bb_idx| {
        if (bb_idx >= ssa_ir.blocks.items.len) break;
        const ssa_bb = ssa_ir.blocks.items[bb_idx];
        var surviving_pcs: std.ArrayList(u32) = .empty;
        defer surviving_pcs.deinit(allocator);
        for (ssa_bb.instructions.items) |s_inst| {
            if (s_inst.op == .fence) {
                try surviving_pcs.append(allocator, s_inst.orig_wasm_pc);
            }
        }

        var match_cursor: usize = 0;
        for (bb.instructions.items) |*c_inst| {
            if (c_inst.op != .atomic_fence) continue;
            if (match_cursor < surviving_pcs.items.len and surviving_pcs.items[match_cursor] == c_inst.wasm_pc) {
                match_cursor += 1;
            } else {
                c_inst.op = .nop;
            }
        }
    }
    return elided;
}
