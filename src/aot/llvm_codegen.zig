const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const aot = @import("../aot.zig");
const module = @import("../module.zig");
const jit_impl = @import("../jit_impl.zig");
const llvm_instance = @import("llvm_instance.zig");
const llvm_emit = @import("llvm_emit.zig");
const llvm_emit_simd = @import("llvm_emit_simd.zig");
const llvm_emit_calls = @import("llvm_emit_calls.zig");
const bindings = @import("llvm_bindings.zig");
const c = bindings.c;

pub const has_llvm = build_options.link_llvm;

pub threadlocal var llvm_compile_jmp_buf: @import("../vm/traps.zig").JmpBuf = undefined;

pub fn llvmFatalErrorHandler(reason: [*c]const u8) callconv(.c) noreturn {
    _ = reason;
    @import("../vm/traps.zig").zygosLongJmp(&llvm_compile_jmp_buf, 1);
}

pub const LlvmAotInstance = llvm_instance.LlvmAotInstance;
pub const getOsTempDir = llvm_instance.getOsTempDir;
pub const host_trap_oob = llvm_instance.host_trap_oob;
pub const host_trap_epoch = llvm_instance.host_trap_epoch;
pub const host_trap_stack = llvm_instance.host_trap_stack;
pub const VmContext = aot.VmContext;

pub const CompileConfig = struct {
    opt_level: u32 = 2,
    target_triple: ?[:0]const u8 = null,
    target_cpu: ?[:0]const u8 = null,
    target_features: ?[:0]const u8 = null,
    enable_loop_vectorize: bool = true,
    enable_slp_vectorize: bool = true,
    enable_loop_unroll: bool = true,
    inliner_threshold: ?c_int = null,
    pgo_provider: ?llvm_emit.PgoProvider = null,
    canonicalize_nan: bool = true,
    lto_output_path: ?[]const u8 = null,
    lto_emit_shared: bool = false,
    lto_secret_key: ?[64]u8 = null,
    lto_cross_module: bool = false,
};

pub const LlvmCodegen = if (!has_llvm) struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) LlvmCodegen {
        return .{ .allocator = allocator };
    }

    pub fn compileModule(self: *LlvmCodegen, mod: *const module.Module, output_path: []const u8, secret_key: [64]u8) !void {
        return self.compileModuleWithConfig(mod, output_path, secret_key, .{});
    }

    pub fn compileModuleWithConfig(
        self: *LlvmCodegen,
        mod: *const module.Module,
        output_path: []const u8,
        secret_key: [64]u8,
        config: CompileConfig,
    ) !void {
        try aot.ensureSingleMemory(mod);
        _ = self;
        _ = output_path;
        _ = secret_key;
        _ = config;
        return error.LlvmBackendUnavailable;
    }

    pub fn linkModulesLto(
        self: *LlvmCodegen,
        modules: []const *const module.Module,
        config: CompileConfig,
    ) !void {
        for (modules) |mod| try aot.ensureSingleMemory(mod);
        _ = self;
        _ = config;
        return error.LlvmBackendUnavailable;
    }

    pub fn loadModule(self: *LlvmCodegen, input_path: []const u8, trusted_public_key: [32]u8) !LlvmAotInstance {
        _ = self;
        _ = input_path;
        _ = trusted_public_key;
        return error.LlvmBackendUnavailable;
    }

    pub fn emitModuleLlvmIr(self: *LlvmCodegen, mod: *const module.Module, config: CompileConfig) ![]u8 {
        try aot.ensureSingleMemory(mod);
        _ = self;
        _ = config;
        return error.LlvmBackendUnavailable;
    }
} else struct {
    allocator: std.mem.Allocator,

    const llvm_opt_api = struct {
        const LLVMPassBuilderOptionsRef = ?*anyopaque;
        const LLVMErrorRef = ?*anyopaque;
        extern fn LLVMCreatePassBuilderOptions() LLVMPassBuilderOptionsRef;
        extern fn LLVMDisposePassBuilderOptions(Options: LLVMPassBuilderOptionsRef) void;
        extern fn LLVMPassBuilderOptionsSetLoopInterleaving(Options: LLVMPassBuilderOptionsRef, LoopInterleaving: c_int) void;
        extern fn LLVMPassBuilderOptionsSetLoopVectorization(Options: LLVMPassBuilderOptionsRef, LoopVectorization: c_int) void;
        extern fn LLVMPassBuilderOptionsSetSLPVectorization(Options: LLVMPassBuilderOptionsRef, SLPVectorization: c_int) void;
        extern fn LLVMPassBuilderOptionsSetLoopUnrolling(Options: LLVMPassBuilderOptionsRef, LoopUnrolling: c_int) void;
        extern fn LLVMPassBuilderOptionsSetInlinerThreshold(Options: LLVMPassBuilderOptionsRef, Threshold: c_int) void;
        extern fn LLVMRunPasses(M: c.LLVMModuleRef, Passes: [*:0]const u8, TM: c.LLVMTargetMachineRef, Options: LLVMPassBuilderOptionsRef) LLVMErrorRef;
        extern fn LLVMConsumeError(Err: LLVMErrorRef) void;
        extern fn LLVMLinkModules2(Dest: c.LLVMModuleRef, Src: c.LLVMModuleRef) c_int;
    };

    pub fn init(allocator: std.mem.Allocator) LlvmCodegen {
        return .{ .allocator = allocator };
    }

    const CompileCleanupState = struct {
        context: c.LLVMContextRef = null,
        llvm_mod: c.LLVMModuleRef = null,
        builder: c.LLVMBuilderRef = null,
        machine: c.LLVMTargetMachineRef = null,
        triple: ?[*:0]u8 = null,
        host_cpu: ?[*:0]u8 = null,
        host_features: ?[*:0]u8 = null,
        err_msg: ?[*:0]u8 = null,
        obj_name: ?[]const u8 = null,
        out_name: ?[]const u8 = null,

        fn deinit(self: *CompileCleanupState) void {
            if (self.err_msg) |m| c.LLVMDisposeMessage(m);
            if (self.machine) |m| c.LLVMDisposeTargetMachine(m);
            if (self.host_features) |f| c.LLVMDisposeMessage(f);
            if (self.host_cpu) |cpu| c.LLVMDisposeMessage(cpu);
            if (self.triple) |t| c.LLVMDisposeMessage(t);
            if (self.builder) |b| c.LLVMDisposeBuilder(b);
            if (self.llvm_mod) |m| c.LLVMDisposeModule(m);
            if (self.context) |ctx| c.LLVMContextDispose(ctx);
            if (self.obj_name) |p| std.Io.Dir.cwd().deleteFile(std.Options.debug_io, p) catch {};
            if (self.out_name) |p| std.Io.Dir.cwd().deleteFile(std.Options.debug_io, p) catch {};
        }
    };

    fn wasmTypeToLlvm(
        val_type: @import("../types.zig").ValType,
        i32_type: c.LLVMTypeRef,
        i64_type: c.LLVMTypeRef,
        float_type: c.LLVMTypeRef,
        double_type: c.LLVMTypeRef,
        v128_type: c.LLVMTypeRef,
    ) c.LLVMTypeRef {
        return switch (val_type) {
            .i32 => i32_type,
            .i64 => i64_type,
            .f32 => float_type,
            .f64 => double_type,
            .v128 => v128_type,
            else => i64_type,
        };
    }

    fn countImportedFuncs(mod: *const module.Module) u32 {
        var count: u32 = 0;
        for (mod.imports) |imp| {
            if (imp.desc == .func) count += 1;
        }
        return count;
    }

    fn emitNullVmctxGuard(
        context: c.LLVMContextRef,
        llvm_mod: c.LLVMModuleRef,
        builder: c.LLVMBuilderRef,
        llvm_func: c.LLVMValueRef,
        vmctx_param: c.LLVMValueRef,
        i64_type: c.LLVMTypeRef,
        void_type: c.LLVMTypeRef,
    ) !void {
        const vmctx_i64 = c.LLVMBuildPtrToInt(builder, vmctx_param, i64_type, "vmctx_i64");
        const is_null = c.LLVMBuildICmp(builder, c.LLVMIntEQ, vmctx_i64, c.LLVMConstInt(i64_type, 0, 0), "vmctx_null");
        const null_bb = c.LLVMAppendBasicBlockInContext(context, llvm_func, "null_vmctx") orelse return error.LlvmCodegenFailed;
        const ok_bb = c.LLVMAppendBasicBlockInContext(context, llvm_func, "vmctx_ok") orelse return error.LlvmCodegenFailed;
        _ = c.LLVMBuildCondBr(builder, is_null, null_bb, ok_bb);

        c.LLVMPositionBuilderAtEnd(builder, null_bb);
        const trap_fty = c.LLVMFunctionType(void_type, &[_]c.LLVMTypeRef{}, 0, 0);
        const trap_fn = c.LLVMGetNamedFunction(llvm_mod, "llvm.trap") orelse c.LLVMAddFunction(llvm_mod, "llvm.trap", trap_fty).?;
        _ = c.LLVMBuildCall2(builder, trap_fty, trap_fn, &[_]c.LLVMValueRef{}, 0, "");
        _ = c.LLVMBuildUnreachable(builder);

        c.LLVMPositionBuilderAtEnd(builder, ok_bb);
    }

    fn emitEntryPrologue(
        emit_ctx: *const llvm_emit.EmitCtx,
        func: module.FuncBody,
        local_allocas: *std.ArrayListUnmanaged(c.LLVMValueRef),
        local_llvm_types: *std.ArrayListUnmanaged(c.LLVMTypeRef),
    ) !void {
        const builder = emit_ctx.builder;
        for (emit_ctx.func_type.params, 0..) |p, p_idx| {
            const ltype = emit_ctx.wasmTypeToLlvm(p);
            const alloca = c.LLVMBuildAlloca(builder, ltype, "param_slot");
            _ = c.LLVMBuildStore(builder, c.LLVMGetParam(emit_ctx.llvm_func, @intCast(p_idx + 1)), alloca);
            try local_allocas.append(emit_ctx.allocator, alloca);
            try local_llvm_types.append(emit_ctx.allocator, ltype);
        }
        for (func.locals) |loc_group| {
            const ltype = emit_ctx.wasmTypeToLlvm(loc_group.type);
            const zero_val = switch (loc_group.type) {
                .f32 => c.LLVMConstReal(emit_ctx.float_type, 0.0),
                .f64 => c.LLVMConstReal(emit_ctx.double_type, 0.0),
                .v128 => c.LLVMConstNull(ltype),
                else => c.LLVMConstInt(ltype, 0, 0),
            };
            var k: u32 = 0;
            while (k < loc_group.count) : (k += 1) {
                const alloca = c.LLVMBuildAlloca(builder, ltype, "local_slot");
                _ = c.LLVMBuildStore(builder, zero_val, alloca);
                try local_allocas.append(emit_ctx.allocator, alloca);
                try local_llvm_types.append(emit_ctx.allocator, ltype);
            }
        }

        try emitNullVmctxGuard(
            emit_ctx.context,
            emit_ctx.llvm_mod,
            builder,
            emit_ctx.llvm_func,
            emit_ctx.vmctx_param,
            emit_ctx.i64_type,
            emit_ctx.void_type,
        );

        const stack_depth_gep = c.LLVMBuildStructGEP2(builder, emit_ctx.vmctx_struct_type, emit_ctx.vmctx_param, 5, "stack_depth_gep");
        const stack_depth = c.LLVMBuildLoad2(builder, emit_ctx.i64_type, stack_depth_gep, "stack_depth");

        const max_stack = c.LLVMConstInt(emit_ctx.i64_type, aot.MAX_CALL_STACK_DEPTH, 0);
        const is_overflow = c.LLVMBuildICmp(builder, c.LLVMIntUGT, stack_depth, max_stack, "is_overflow");

        const stack_trap_bb = c.LLVMAppendBasicBlockInContext(emit_ctx.context, emit_ctx.llvm_func, "trap_stack") orelse return error.LlvmCodegenFailed;
        const stack_ok_bb = c.LLVMAppendBasicBlockInContext(emit_ctx.context, emit_ctx.llvm_func, "stack_ok") orelse return error.LlvmCodegenFailed;
        _ = c.LLVMBuildCondBr(builder, is_overflow, stack_trap_bb, stack_ok_bb);

        // Call trap_stack_ptr directly before incrementing stack_depth on entry.
        c.LLVMPositionBuilderAtEnd(builder, stack_trap_bb);
        const trap_stack_gep = c.LLVMBuildStructGEP2(builder, emit_ctx.vmctx_struct_type, emit_ctx.vmctx_param, 9, "trap_stack_gep");
        const trap_stack_fn = c.LLVMBuildLoad2(builder, emit_ctx.ptr_type, trap_stack_gep, "trap_stack_fn");
        const trap_fn_type = c.LLVMFunctionType(emit_ctx.void_type, &[_]c.LLVMTypeRef{emit_ctx.ptr_type}, 1, 0);
        _ = c.LLVMBuildCall2(builder, trap_fn_type, trap_stack_fn, &[_]c.LLVMValueRef{emit_ctx.vmctx_param}, 1, "");
        _ = c.LLVMBuildUnreachable(builder);

        c.LLVMPositionBuilderAtEnd(builder, stack_ok_bb);
        const one = c.LLVMConstInt(emit_ctx.i64_type, 1, 0);
        const new_depth = c.LLVMBuildAdd(builder, stack_depth, one, "new_depth");
        _ = c.LLVMBuildStore(builder, new_depth, stack_depth_gep);
    }

    fn emitLoopEpochCheck(emit_ctx: *const llvm_emit.EmitCtx) !void {
        const builder = emit_ctx.builder;
        const epoch_ptr_gep = c.LLVMBuildStructGEP2(builder, emit_ctx.vmctx_struct_type, emit_ctx.vmctx_param, 3, "epoch_ptr_gep");
        const epoch_ptr_val = c.LLVMBuildLoad2(builder, emit_ctx.ptr_type, epoch_ptr_gep, "epoch_ptr_val");
        const zero_ptr = c.LLVMConstInt(emit_ctx.i64_type, 0, 0);
        const has_epoch_ptr = c.LLVMBuildICmp(
            builder,
            c.LLVMIntNE,
            c.LLVMBuildPtrToInt(builder, epoch_ptr_val, emit_ctx.i64_type, "epoch_ptr_i64"),
            zero_ptr,
            "has_epoch_ptr",
        );

        const epoch_check_bb = c.LLVMAppendBasicBlockInContext(emit_ctx.context, emit_ctx.llvm_func, "epoch_check") orelse return error.LlvmCodegenFailed;
        const epoch_ok_bb = c.LLVMAppendBasicBlockInContext(emit_ctx.context, emit_ctx.llvm_func, "epoch_ok") orelse return error.LlvmCodegenFailed;
        _ = c.LLVMBuildCondBr(builder, has_epoch_ptr, epoch_check_bb, epoch_ok_bb);

        c.LLVMPositionBuilderAtEnd(builder, epoch_check_bb);
        const typed_epoch_ptr = c.LLVMBuildBitCast(builder, epoch_ptr_val, c.LLVMPointerType(emit_ctx.i64_type, 0), "typed_epoch_ptr");
        const cur_epoch = c.LLVMBuildLoad2(builder, emit_ctx.i64_type, typed_epoch_ptr, "cur_epoch");
        const deadline_gep = c.LLVMBuildStructGEP2(builder, emit_ctx.vmctx_struct_type, emit_ctx.vmctx_param, 4, "deadline_gep");
        const deadline = c.LLVMBuildLoad2(builder, emit_ctx.i64_type, deadline_gep, "deadline");
        const is_expired = c.LLVMBuildICmp(builder, c.LLVMIntUGT, cur_epoch, deadline, "is_expired");

        const epoch_trap_bb = c.LLVMAppendBasicBlockInContext(emit_ctx.context, emit_ctx.llvm_func, "trap_epoch") orelse return error.LlvmCodegenFailed;
        const epoch_continue_bb = c.LLVMAppendBasicBlockInContext(emit_ctx.context, emit_ctx.llvm_func, "epoch_continue") orelse return error.LlvmCodegenFailed;
        _ = c.LLVMBuildCondBr(builder, is_expired, epoch_trap_bb, epoch_continue_bb);

        c.LLVMPositionBuilderAtEnd(builder, epoch_trap_bb);
        emit_ctx.emitTrapCall(8);

        c.LLVMPositionBuilderAtEnd(builder, epoch_continue_bb);
        _ = c.LLVMBuildBr(builder, epoch_ok_bb);

        c.LLVMPositionBuilderAtEnd(builder, epoch_ok_bb);
    }

    pub fn compileModule(
        self: *LlvmCodegen,
        mod: *const module.Module,
        output_path: []const u8,
        secret_key: [64]u8,
    ) !void {
        return self.compileModuleWithConfig(mod, output_path, secret_key, .{});
    }

    fn initTargets() void {
        c.LLVMInitializeX86TargetInfo();
        c.LLVMInitializeX86Target();
        c.LLVMInitializeX86TargetMC();
        c.LLVMInitializeX86AsmPrinter();
        c.LLVMInitializeAArch64TargetInfo();
        c.LLVMInitializeAArch64Target();
        c.LLVMInitializeAArch64TargetMC();
        c.LLVMInitializeAArch64AsmPrinter();
        c.LLVMInitializeRISCVTargetInfo();
        c.LLVMInitializeRISCVTarget();
        c.LLVMInitializeRISCVTargetMC();
        c.LLVMInitializeRISCVAsmPrinter();
    }

    fn emitWasmModuleIntoLlvm(
        self: *LlvmCodegen,
        mod: *const module.Module,
        context: c.LLVMContextRef,
        llvm_mod: c.LLVMModuleRef,
        builder: c.LLVMBuilderRef,
        is_windows_target: bool,
        func_prefix: []const u8,
        config: CompileConfig,
    ) !void {
        const i1_type = c.LLVMInt1TypeInContext(context);
        const i8_type = c.LLVMInt8TypeInContext(context);
        const i16_type = c.LLVMInt16TypeInContext(context);
        const i32_type = c.LLVMInt32TypeInContext(context);
        const i64_type = c.LLVMInt64TypeInContext(context);
        const float_type = c.LLVMFloatTypeInContext(context);
        const double_type = c.LLVMDoubleTypeInContext(context);
        const void_type = c.LLVMVoidTypeInContext(context);
        const ptr_type = c.LLVMPointerType(i8_type, 0);
        const v128_type = c.LLVMVectorType(i8_type, 16);
        const v128_i32x4_type = c.LLVMVectorType(i32_type, 4);
        const v128_f32x4_type = c.LLVMVectorType(float_type, 4);

        const vmctx_struct_type = c.LLVMStructCreateNamed(context, "VmContext") orelse return error.LlvmCodegenFailed;
        var element_types = [_]c.LLVMTypeRef{
            ptr_type, // memory_base
            i64_type, // memory_size
            ptr_type, // globals
            ptr_type, // epoch_ptr
            i64_type, // epoch_deadline
            i64_type, // stack_depth
            ptr_type, // imported_funcs
            ptr_type, // trap_oob_ptr
            ptr_type, // trap_epoch_ptr
            ptr_type, // trap_stack_ptr
            ptr_type, // memory_grow_ptr
        };
        c.LLVMStructSetBody(vmctx_struct_type, &element_types, @intCast(element_types.len), 0);

        const imported_funcs = countImportedFuncs(mod);
        const llvm_funcs = try self.allocator.alloc(c.LLVMValueRef, mod.codes.len);
        defer self.allocator.free(llvm_funcs);

        for (mod.codes, 0..) |_, func_idx| {
            if (func_idx >= mod.functions.len) return error.LlvmCodegenFailed;
            const fn_type_idx = mod.functions[func_idx];
            if (fn_type_idx >= mod.types.len or mod.types[fn_type_idx].def != .func) return error.LlvmCodegenFailed;
            const func_type = mod.types[fn_type_idx].def.func;
            if (func_type.results.len > 1) return error.UnsupportedInstruction;

            var param_types = try self.allocator.alloc(c.LLVMTypeRef, func_type.params.len + 1);
            defer self.allocator.free(param_types);

            param_types[0] = ptr_type;
            for (func_type.params, 0..) |p, i| {
                param_types[i + 1] = wasmTypeToLlvm(p, i32_type, i64_type, float_type, double_type, v128_type);
            }
            const return_type = if (func_type.results.len > 0)
                wasmTypeToLlvm(func_type.results[0], i32_type, i64_type, float_type, double_type, v128_type)
            else
                i64_type;

            const llvm_func_type = c.LLVMFunctionType(return_type, param_types.ptr, @intCast(param_types.len), 0);
            var name_buf: [64]u8 = undefined;
            const name = try std.mem.printSentinel(&name_buf, "{s}_{d}", .{ func_prefix, func_idx }, 0);
            const llvm_func = c.LLVMAddFunction(llvm_mod, name.ptr, llvm_func_type) orelse return error.LlvmCodegenFailed;
            if (is_windows_target) {
                c.LLVMSetDLLStorageClass(llvm_func, c.LLVMDLLExportStorageClass);
            }
            if (comptime builtin.cpu.arch == .aarch64) {
                c.LLVMAddTargetDependentFunctionAttr(llvm_func, "branch-target-enforcement", "true");
            } else if (comptime builtin.cpu.arch == .x86_64) {
                c.LLVMAddTargetDependentFunctionAttr(llvm_func, "cf-protection-branch", "true");
            }
            llvm_funcs[func_idx] = llvm_func;
        }

        const is_mem64 = if (mod.memories.len > 0) mod.memories[0].limits.is_64 else false;

        for (mod.codes, 0..) |func, func_idx| {
            const fn_type_idx = mod.functions[func_idx];
            const func_type = mod.types[fn_type_idx].def.func;
            const llvm_func = llvm_funcs[func_idx];

            var cfg = try jit_impl.buildCfg(self.allocator, func_type, func, is_mem64, mod, false);
            defer cfg.deinit();

            var local_count: u32 = @intCast(func_type.params.len);
            for (func.locals) |lg| local_count += lg.count;
            _ = try llvm_emit_calls.elideCfgRedundantFences(self.allocator, &cfg, local_count);

            var local_allocas = std.ArrayListUnmanaged(c.LLVMValueRef).empty;
            defer local_allocas.deinit(self.allocator);
            var local_llvm_types = std.ArrayListUnmanaged(c.LLVMTypeRef).empty;
            defer local_llvm_types.deinit(self.allocator);

            const bb_map = try self.allocator.alloc(c.LLVMBasicBlockRef, cfg.blocks.items.len);
            defer self.allocator.free(bb_map);
            for (cfg.blocks.items, 0..) |bb, i| {
                var bb_name_buf: [32]u8 = undefined;
                const bb_name = try std.mem.printSentinel(&bb_name_buf, "bb_{d}", .{bb.id}, 0);
                bb_map[i] = c.LLVMAppendBasicBlockInContext(context, llvm_func, bb_name.ptr) orelse return error.LlvmCodegenFailed;
            }

            const vreg_slots = try self.allocator.alloc(c.LLVMValueRef, cfg.next_vreg);
            defer self.allocator.free(vreg_slots);
            const vreg_is_v128 = try llvm_emit_simd.computeVregIsV128(self.allocator, mod, &cfg, imported_funcs, func_type, func);
            defer self.allocator.free(vreg_is_v128);

            const vmctx_param = c.LLVMGetParam(llvm_func, 0);
            const emit_ctx = llvm_emit.EmitCtx{
                .allocator = self.allocator,
                .context = context,
                .llvm_mod = llvm_mod,
                .builder = builder,
                .llvm_func = llvm_func,
                .vmctx_struct_type = vmctx_struct_type,
                .vmctx_param = vmctx_param,
                .i1_type = i1_type,
                .i8_type = i8_type,
                .i16_type = i16_type,
                .i32_type = i32_type,
                .i64_type = i64_type,
                .float_type = float_type,
                .double_type = double_type,
                .void_type = void_type,
                .ptr_type = ptr_type,
                .v128_type = v128_type,
                .v128_i32x4_type = v128_i32x4_type,
                .v128_f32x4_type = v128_f32x4_type,
                .vreg_slots = vreg_slots,
                .vreg_is_v128 = vreg_is_v128,
                .local_allocas = local_allocas.items,
                .local_llvm_types = local_llvm_types.items,
                .bb_map = bb_map,
                .cfg = &cfg,
                .func_type = func_type,
                .mod = mod,
                .imported_funcs = imported_funcs,
                .is_mem64 = is_mem64,
                .func_idx = @intCast(func_idx),
                .func_prefix = func_prefix,
                .lto_cross_module = config.lto_cross_module,
                .pgo_provider = config.pgo_provider,
                .canonicalize_nan = config.canonicalize_nan,
            };

            if (bb_map.len > 0) {
                c.LLVMPositionBuilderAtEnd(builder, bb_map[0]);
                for (vreg_slots, 0..) |*slot, r_idx| {
                    const slot_ty = if (vreg_is_v128[r_idx]) v128_type else i64_type;
                    slot.* = c.LLVMBuildAlloca(builder, slot_ty, "vslot");
                }
            }

            for (cfg.blocks.items, 0..) |bb, i| {
                c.LLVMPositionBuilderAtEnd(builder, bb_map[i]);

                if (bb.id == 0) {
                    try emitEntryPrologue(&emit_ctx, func, &local_allocas, &local_llvm_types);
                }

                var block_ctx = emit_ctx;
                block_ctx.local_allocas = local_allocas.items;
                block_ctx.local_llvm_types = local_llvm_types.items;

                if (bb.is_loop_header) {
                    try emitLoopEpochCheck(&block_ctx);
                }

                for (bb.instructions.items) |instr| {
                    try block_ctx.emitInstruction(&bb, instr);
                }

                if (c.LLVMGetInsertBlock(builder)) |cur_bb| {
                    if (c.LLVMGetBasicBlockTerminator(cur_bb) == null) {
                        if (bb.terminator == .jump) {
                            if (bb.successors[0]) |target| {
                                if (target < bb_map.len) {
                                    _ = c.LLVMBuildBr(builder, bb_map[target]);
                                } else {
                                    _ = c.LLVMBuildUnreachable(builder);
                                }
                            } else {
                                _ = c.LLVMBuildUnreachable(builder);
                            }
                        } else if (i + 1 < cfg.blocks.items.len and bb.terminator == .fallthrough) {
                            _ = c.LLVMBuildBr(builder, bb_map[i + 1]);
                        } else {
                            _ = c.LLVMBuildUnreachable(builder);
                        }
                    }
                }
            }
        }
        if (config.lto_cross_module) {
            try llvm_emit_calls.emitCrossModuleLtoExports(
                self.allocator,
                mod,
                llvm_mod,
                builder,
                context,
                func_prefix,
                llvm_funcs,
                ptr_type,
                i32_type,
                i64_type,
                float_type,
                double_type,
                v128_type,
                wasmTypeToLlvm,
            );
        }
    }

    fn createConfiguredTargetMachine(cleanup: *CompileCleanupState, triple_ptr: [*:0]const u8, config: CompileConfig) !c.LLVMTargetMachineRef {
        var target: c.LLVMTargetRef = null;
        if (c.LLVMGetTargetFromTriple(triple_ptr, &target, &cleanup.err_msg) != 0) {
            return error.LlvmTargetNotSupported;
        }

        const host_cpu = c.LLVMGetHostCPUName();
        cleanup.host_cpu = host_cpu;
        const host_features = c.LLVMGetHostCPUFeatures();
        cleanup.host_features = host_features;

        const cpu_ptr: [*:0]const u8 = if (config.target_cpu) |cpu|
            (if (std.mem.eql(u8, cpu, "native")) (host_cpu orelse "generic") else cpu.ptr)
        else
            (host_cpu orelse "generic");
        const feat_ptr: [*:0]const u8 = if (config.target_features) |feat|
            (if (feat.len > 0) feat.ptr else (host_features orelse ""))
        else
            (host_features orelse "");

        const opt_level: c_int = switch (config.opt_level) {
            0 => c.LLVMCodeGenLevelNone,
            1 => c.LLVMCodeGenLevelLess,
            2 => c.LLVMCodeGenLevelDefault,
            else => c.LLVMCodeGenLevelAggressive,
        };

        const machine = c.LLVMCreateTargetMachine(
            target,
            triple_ptr,
            cpu_ptr,
            feat_ptr,
            opt_level,
            c.LLVMRelocPIC,
            c.LLVMCodeModelDefault,
        ) orelse return error.LlvmCodegenFailed;
        cleanup.machine = machine;
        return machine;
    }

    fn runOptimizationPasses(llvm_mod: c.LLVMModuleRef, machine: c.LLVMTargetMachineRef, config: CompileConfig) !void {
        const pb_opts = llvm_opt_api.LLVMCreatePassBuilderOptions() orelse return error.LlvmPassFailed;
        defer llvm_opt_api.LLVMDisposePassBuilderOptions(pb_opts);

        const enable_vec: c_int = if (config.opt_level >= 2 and config.enable_loop_vectorize) 1 else 0;
        const enable_slp: c_int = if (config.opt_level >= 2 and config.enable_slp_vectorize) 1 else 0;
        const enable_unroll: c_int = if (config.opt_level >= 2 and config.enable_loop_unroll) 1 else 0;

        llvm_opt_api.LLVMPassBuilderOptionsSetLoopVectorization(pb_opts, enable_vec);
        llvm_opt_api.LLVMPassBuilderOptionsSetLoopInterleaving(pb_opts, enable_vec);
        llvm_opt_api.LLVMPassBuilderOptionsSetSLPVectorization(pb_opts, enable_slp);
        llvm_opt_api.LLVMPassBuilderOptionsSetLoopUnrolling(pb_opts, enable_unroll);
        if (config.inliner_threshold) |thr| {
            llvm_opt_api.LLVMPassBuilderOptionsSetInlinerThreshold(pb_opts, thr);
        }

        const passes: [*:0]const u8 = switch (config.opt_level) {
            0 => "default<O0>",
            1 => "default<O1>",
            2 => "default<O2>",
            else => "default<O3>",
        };
        if (llvm_opt_api.LLVMRunPasses(llvm_mod, passes, machine, pb_opts)) |err_ref| {
            llvm_opt_api.LLVMConsumeError(err_ref);
            return error.LlvmPassFailed;
        }
    }

    pub fn linkModulesLto(
        self: *LlvmCodegen,
        modules: []const *const module.Module,
        config: CompileConfig,
    ) !void {
        if (modules.len == 0) return;
        for (modules) |mod| try aot.ensureSingleMemory(mod);
        initTargets();

        var cleanup = CompileCleanupState{};
        defer cleanup.deinit();

        c.LLVMInstallFatalErrorHandler(llvmFatalErrorHandler);
        defer c.LLVMResetFatalErrorHandler();

        const traps = @import("../vm/traps.zig");
        const prev_jmp_buf = llvm_compile_jmp_buf;
        defer llvm_compile_jmp_buf = prev_jmp_buf;
        if (traps.zygosSetJmp(&llvm_compile_jmp_buf) != 0) {
            return error.LlvmFatalCompilationError;
        }

        const context = c.LLVMContextCreate() orelse return error.LlvmInitFailed;
        cleanup.context = context;

        const dest_mod = c.LLVMModuleCreateWithNameInContext("zygos_lto_component", context) orelse return error.LlvmInitFailed;
        cleanup.llvm_mod = dest_mod;

        const default_triple = c.LLVMGetDefaultTargetTriple() orelse return error.LlvmCodegenFailed;
        cleanup.triple = default_triple;
        const triple_ptr: [*:0]const u8 = if (config.target_triple) |t| t.ptr else default_triple;
        const triple_slice = std.mem.span(triple_ptr);
        const is_windows_target = std.mem.indexOf(u8, triple_slice, "windows") != null;
        c.LLVMSetTarget(dest_mod, triple_ptr);
        const machine = try createConfiguredTargetMachine(&cleanup, triple_ptr, config);
        bindings.applyTargetDataLayout(dest_mod, machine);

        const builder = c.LLVMCreateBuilderInContext(context) orelse return error.LlvmInitFailed;
        cleanup.builder = builder;

        var lto_cfg = config;
        if (modules.len > 1) lto_cfg.lto_cross_module = true;

        for (modules, 0..) |mod, m_idx| {
            const src_mod = c.LLVMModuleCreateWithNameInContext("zygos_lto_unit", context) orelse return error.LlvmInitFailed;
            c.LLVMSetTarget(src_mod, triple_ptr);
            bindings.applyTargetDataLayout(src_mod, machine);
            var prefix_buf: [24]u8 = undefined;
            const prefix = if (m_idx == 0)
                "fn"
            else
                try std.fmt.bufPrint(&prefix_buf, "c{d}_fn", .{m_idx});
            self.emitWasmModuleIntoLlvm(mod, context, src_mod, builder, is_windows_target, prefix, lto_cfg) catch |err| {
                c.LLVMDisposeModule(src_mod);
                return err;
            };
            // LLVMLinkModules2 destroys src_mod unconditionally.
            if (llvm_opt_api.LLVMLinkModules2(dest_mod, src_mod) != 0) {
                return error.LlvmLtoLinkFailed;
            }
        }

        try runOptimizationPasses(dest_mod, machine, config);

        var rand_bytes: [8]u8 = undefined;
        std.Options.debug_io.random(&rand_bytes);
        const build_id = std.mem.readInt(u64, &rand_bytes, .little);
        var tmp_dir_buf: [512]u8 = undefined;
        const tmp_dir = llvm_instance.getOsTempDir(&tmp_dir_buf);
        var obj_name_buf: [1024]u8 = undefined;
        const obj_name = try std.mem.printSentinel(&obj_name_buf, "{s}/zygos_lto_{X}.obj", .{ tmp_dir, build_id }, 0);
        cleanup.obj_name = obj_name;

        if (c.LLVMTargetMachineEmitToFile(machine, dest_mod, obj_name.ptr, c.LLVMObjectFile, &cleanup.err_msg) != 0) {
            return error.LlvmEmitFailed;
        }

        if (config.lto_output_path) |out_path| {
            if (config.lto_emit_shared) {
                const ext = llvm_instance.sharedLibExt(triple_slice);
                var out_name_buf: [1024]u8 = undefined;
                const out_name = try std.fmt.bufPrint(&out_name_buf, "{s}/zygos_lto_{X}.{s}", .{ tmp_dir, build_id, ext });
                cleanup.out_name = out_name;
                try llvm_instance.linkObjToSharedLib(self.allocator, is_windows_target, obj_name, out_name);
                try llvm_instance.writeSignedOrRawFile(self.allocator, out_name, out_path, config.lto_secret_key);
            } else {
                try llvm_instance.writeSignedOrRawFile(self.allocator, obj_name, out_path, config.lto_secret_key);
            }
        }
    }

    pub fn emitModuleLlvmIr(self: *LlvmCodegen, mod: *const module.Module, config: CompileConfig) ![]u8 {
        try aot.ensureSingleMemory(mod);
        initTargets();
        var cleanup = CompileCleanupState{};
        defer cleanup.deinit();

        const context = c.LLVMContextCreate() orelse return error.LlvmInitFailed;
        cleanup.context = context;
        const llvm_mod = c.LLVMModuleCreateWithNameInContext("zygos_ir", context) orelse return error.LlvmInitFailed;
        cleanup.llvm_mod = llvm_mod;
        const default_triple = c.LLVMGetDefaultTargetTriple() orelse return error.LlvmCodegenFailed;
        cleanup.triple = default_triple;
        const triple_ptr: [*:0]const u8 = if (config.target_triple) |t| t.ptr else default_triple;
        const is_windows_target = std.mem.indexOf(u8, std.mem.span(triple_ptr), "windows") != null;
        c.LLVMSetTarget(llvm_mod, triple_ptr);
        const machine = try createConfiguredTargetMachine(&cleanup, triple_ptr, config);
        bindings.applyTargetDataLayout(llvm_mod, machine);
        const builder = c.LLVMCreateBuilderInContext(context) orelse return error.LlvmInitFailed;
        cleanup.builder = builder;

        try self.emitWasmModuleIntoLlvm(mod, context, llvm_mod, builder, is_windows_target, "fn", config);
        const raw_ptr = c.LLVMPrintModuleToString(llvm_mod) orelse return error.LlvmCodegenFailed;
        defer c.LLVMDisposeMessage(raw_ptr);
        return try self.allocator.dupe(u8, std.mem.span(raw_ptr));
    }

    pub fn compileModuleWithConfig(
        self: *LlvmCodegen,
        mod: *const module.Module,
        output_path: []const u8,
        secret_key: [64]u8,
        config: CompileConfig,
    ) !void {
        try aot.ensureSingleMemory(mod);
        initTargets();

        var cleanup = CompileCleanupState{};
        defer cleanup.deinit();

        c.LLVMInstallFatalErrorHandler(llvmFatalErrorHandler);
        defer c.LLVMResetFatalErrorHandler();

        const traps = @import("../vm/traps.zig");
        const prev_jmp_buf = llvm_compile_jmp_buf;
        defer llvm_compile_jmp_buf = prev_jmp_buf;

        if (traps.zygosSetJmp(&llvm_compile_jmp_buf) != 0) {
            return error.LlvmFatalCompilationError;
        }

        const context = c.LLVMContextCreate() orelse return error.LlvmInitFailed;
        cleanup.context = context;

        const llvm_mod = c.LLVMModuleCreateWithNameInContext("zygos_aot", context) orelse return error.LlvmInitFailed;
        cleanup.llvm_mod = llvm_mod;

        const default_triple = c.LLVMGetDefaultTargetTriple() orelse return error.LlvmCodegenFailed;
        cleanup.triple = default_triple;
        const triple_ptr: [*:0]const u8 = if (config.target_triple) |t| t.ptr else default_triple;
        const triple_slice = std.mem.span(triple_ptr);
        const is_windows_target = std.mem.indexOf(u8, triple_slice, "windows") != null;
        c.LLVMSetTarget(llvm_mod, triple_ptr);

        const builder = c.LLVMCreateBuilderInContext(context) orelse return error.LlvmInitFailed;
        cleanup.builder = builder;

        try self.emitWasmModuleIntoLlvm(mod, context, llvm_mod, builder, is_windows_target, "fn", config);

        var rand_bytes: [8]u8 = undefined;
        std.Options.debug_io.random(&rand_bytes);
        const build_id = std.mem.readInt(u64, &rand_bytes, .little);

        var tmp_dir_buf: [512]u8 = undefined;
        const tmp_dir = llvm_instance.getOsTempDir(&tmp_dir_buf);

        var obj_name_buf: [1024]u8 = undefined;
        const obj_name = try std.mem.printSentinel(&obj_name_buf, "{s}/zygos_aot_{X}.obj", .{ tmp_dir, build_id }, 0);
        cleanup.obj_name = obj_name;

        const machine = try createConfiguredTargetMachine(&cleanup, triple_ptr, config);
        bindings.applyTargetDataLayout(llvm_mod, machine);
        try runOptimizationPasses(llvm_mod, machine, config);

        if (c.LLVMTargetMachineEmitToFile(machine, llvm_mod, obj_name.ptr, c.LLVMObjectFile, &cleanup.err_msg) != 0) {
            return error.LlvmEmitFailed;
        }

        const ext = llvm_instance.sharedLibExt(triple_slice);
        var out_name_buf: [1024]u8 = undefined;
        const out_name = try std.fmt.bufPrint(&out_name_buf, "{s}/zygos_aot_{X}.{s}", .{ tmp_dir, build_id, ext });
        cleanup.out_name = out_name;

        try llvm_instance.linkObjToSharedLib(self.allocator, is_windows_target, obj_name, out_name);
        try llvm_instance.writeSignedOrRawFile(self.allocator, out_name, output_path, secret_key);
    }

    pub fn loadModule(self: *LlvmCodegen, input_path: []const u8, trusted_public_key: [32]u8) !LlvmAotInstance {
        return llvm_instance.loadSignedModule(self.allocator, input_path, trusted_public_key);
    }
};
