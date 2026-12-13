const std = @import("std");
const module = @import("../module.zig");
const types = @import("../types.zig");
const ir = @import("../jit/ir.zig");
const c = @import("llvm_bindings.zig").c;
const mem = @import("llvm_emit_mem.zig");
const simd_emit = @import("llvm_emit_simd.zig");
const calls_emit = @import("llvm_emit_calls.zig");

/// PGO branch weight pair passed to LLVM `!prof` metadata emitter.
pub const BranchWeight = struct {
    taken: u32,
    not_taken: u32,
};

/// Callback interface decoupling `PgoExecutionStats` from LLVM IR emission.
pub const PgoProvider = struct {
    ctx: *const anyopaque,
    hasDataFn: *const fn (ctx: *const anyopaque, branch_id: u64) bool,
    getWeightsFn: *const fn (ctx: *const anyopaque, branch_id: u64) BranchWeight,
};

/// Holds shared LLVM types, per-function entry slots, and module metadata needed to lower IR instructions.
pub const EmitCtx = struct {
    allocator: std.mem.Allocator,
    context: c.LLVMContextRef,
    llvm_mod: c.LLVMModuleRef,
    builder: c.LLVMBuilderRef,
    llvm_func: c.LLVMValueRef,
    vmctx_struct_type: c.LLVMTypeRef,
    vmctx_param: c.LLVMValueRef,
    i1_type: c.LLVMTypeRef,
    i8_type: c.LLVMTypeRef,
    i16_type: c.LLVMTypeRef,
    i32_type: c.LLVMTypeRef,
    i64_type: c.LLVMTypeRef,
    float_type: c.LLVMTypeRef,
    double_type: c.LLVMTypeRef,
    void_type: c.LLVMTypeRef,
    ptr_type: c.LLVMTypeRef,
    v128_type: c.LLVMTypeRef,
    v128_i32x4_type: c.LLVMTypeRef,
    v128_f32x4_type: c.LLVMTypeRef,
    vreg_slots: []const c.LLVMValueRef,
    vreg_is_v128: []const bool = &.{},
    local_allocas: []const c.LLVMValueRef,
    local_llvm_types: []const c.LLVMTypeRef,
    bb_map: []const c.LLVMBasicBlockRef,
    cfg: *const ir.ControlFlowGraph,
    func_type: types.FuncType,
    mod: *const module.Module,
    imported_funcs: u32,
    is_mem64: bool,
    func_idx: u32 = 0,
    func_prefix: []const u8 = "fn",
    lto_cross_module: bool = false,
    pgo_provider: ?PgoProvider = null,
    canonicalize_nan: bool = true,

    pub fn wasmTypeToLlvm(self: *const EmitCtx, val_type: types.ValType) c.LLVMTypeRef {
        return switch (val_type) {
            .i32 => self.i32_type,
            .i64 => self.i64_type,
            .f32 => self.float_type,
            .f64 => self.double_type,
            .v128 => self.v128_type,
            else => self.i64_type,
        };
    }

    pub fn isVregV128(self: *const EmitCtx, vreg: u16) bool {
        return vreg < self.vreg_is_v128.len and self.vreg_is_v128[vreg];
    }

    fn isV128LlvmType(self: *const EmitCtx, ty: c.LLVMTypeRef) bool {
        return ty == self.v128_type or ty == self.v128_i32x4_type or ty == self.v128_f32x4_type;
    }

    pub fn constV128(self: *const EmitCtx, val: u128) c.LLVMValueRef {
        const bytes = std.mem.toBytes(std.mem.nativeToLittle(u128, val));
        var lanes: [16]c.LLVMValueRef = undefined;
        for (bytes, 0..) |b, idx| {
            lanes[idx] = c.LLVMConstInt(self.i8_type, b, 0);
        }
        return c.LLVMConstVector(&lanes, 16);
    }

    pub fn storeVreg(self: *const EmitCtx, vreg: u16, val: c.LLVMValueRef, val_type: c.LLVMTypeRef) !void {
        if (vreg >= self.vreg_slots.len) return error.LlvmCodegenFailed;
        if (self.isV128LlvmType(val_type) or self.isVregV128(vreg)) {
            if (!self.isVregV128(vreg)) return error.LlvmCodegenFailed;
            const vec_val = if (val_type == self.v128_type)
                val
            else if (self.isV128LlvmType(val_type))
                c.LLVMBuildBitCast(self.builder, val, self.v128_type, "v128_store_cast")
            else
                return error.LlvmCodegenFailed;
            _ = c.LLVMBuildStore(self.builder, vec_val, self.vreg_slots[vreg]);
            return;
        }
        const encoded = if (val_type == self.i64_type)
            val
        else if (val_type == self.i32_type or val_type == self.i1_type or val_type == self.i8_type or val_type == self.i16_type)
            c.LLVMBuildZExt(self.builder, val, self.i64_type, "vreg_zext")
        else if (val_type == self.float_type) blk: {
            const bits32 = c.LLVMBuildBitCast(self.builder, val, self.i32_type, "f32_bits");
            break :blk c.LLVMBuildZExt(self.builder, bits32, self.i64_type, "f32_zext");
        } else if (val_type == self.double_type)
            c.LLVMBuildBitCast(self.builder, val, self.i64_type, "f64_bits")
        else if (val_type == self.ptr_type)
            c.LLVMBuildPtrToInt(self.builder, val, self.i64_type, "ptr_bits")
        else
            val;
        _ = c.LLVMBuildStore(self.builder, encoded, self.vreg_slots[vreg]);
    }

    pub fn loadVreg(self: *const EmitCtx, vreg: u16, expected_type: c.LLVMTypeRef) !c.LLVMValueRef {
        if (vreg >= self.vreg_slots.len) return error.LlvmCodegenFailed;
        if (self.isVregV128(vreg)) {
            const raw_vec = c.LLVMBuildLoad2(self.builder, self.v128_type, self.vreg_slots[vreg], "vreg_v128");
            if (expected_type == self.v128_type) return raw_vec;
            if (self.isV128LlvmType(expected_type)) {
                return c.LLVMBuildBitCast(self.builder, raw_vec, expected_type, "v128_load_cast");
            }
            return error.LlvmCodegenFailed;
        }
        if (self.isV128LlvmType(expected_type)) return error.LlvmCodegenFailed;
        const raw = c.LLVMBuildLoad2(self.builder, self.i64_type, self.vreg_slots[vreg], "vreg_raw");
        if (expected_type == self.i64_type) return raw;
        if (expected_type == self.i32_type or expected_type == self.i8_type or expected_type == self.i16_type or expected_type == self.i1_type) {
            return c.LLVMBuildTrunc(self.builder, raw, expected_type, "vreg_trunc");
        }
        if (expected_type == self.float_type) {
            const bits32 = c.LLVMBuildTrunc(self.builder, raw, self.i32_type, "f32_trunc");
            return c.LLVMBuildBitCast(self.builder, bits32, self.float_type, "f32_cast");
        }
        if (expected_type == self.double_type) {
            return c.LLVMBuildBitCast(self.builder, raw, self.double_type, "f64_cast");
        }
        if (expected_type == self.ptr_type) {
            return c.LLVMBuildIntToPtr(self.builder, raw, self.ptr_type, "ptr_cast");
        }
        return raw;
    }

    pub fn loadRawOperand(self: *const EmitCtx, op: ir.IrOperand) !c.LLVMValueRef {
        return switch (op) {
            .vreg => |r| try self.loadVreg(r, self.i64_type),
            .imm_i32 => |v| c.LLVMConstInt(self.i64_type, @as(u64, @as(u32, @bitCast(v))), 0),
            .imm_i64 => |v| c.LLVMConstInt(self.i64_type, @bitCast(v), 0),
            .imm_f32 => |v| c.LLVMConstInt(self.i64_type, @as(u64, @as(u32, @bitCast(v))), 0),
            .imm_f64 => |v| c.LLVMConstInt(self.i64_type, @as(u64, @bitCast(v)), 0),
            else => error.LlvmCodegenFailed,
        };
    }

    pub fn loadOperand(self: *const EmitCtx, op: ir.IrOperand, ty: c.LLVMTypeRef) !c.LLVMValueRef {
        return switch (op) {
            .vreg => |r| try self.loadVreg(r, ty),
            .imm_i32 => |v| c.LLVMConstInt(ty, @as(u64, @as(u32, @bitCast(v))), 0),
            .imm_i64 => |v| c.LLVMConstInt(ty, @bitCast(v), 0),
            .imm_f32 => |v| c.LLVMConstReal(ty, v),
            .imm_f64 => |v| c.LLVMConstReal(ty, v),
            .imm_v128 => |v| blk: {
                const vec = self.constV128(v);
                break :blk if (ty == self.v128_type) vec else c.LLVMBuildBitCast(self.builder, vec, ty, "v128_imm_cast");
            },
            else => error.LlvmCodegenFailed,
        };
    }

    pub fn emitDecrementStackDepth(self: *const EmitCtx) void {
        const gep = c.LLVMBuildStructGEP2(self.builder, self.vmctx_struct_type, self.vmctx_param, 5, "stack_depth_gep");
        const depth = c.LLVMBuildLoad2(self.builder, self.i64_type, gep, "stack_depth");
        const one = c.LLVMConstInt(self.i64_type, 1, 0);
        const updated = c.LLVMBuildSub(self.builder, depth, one, "new_depth");
        _ = c.LLVMBuildStore(self.builder, updated, gep);
    }

    fn attachBranchWeights(self: *const EmitCtx, br_inst: c.LLVMValueRef, taken_w: u32, not_taken_w: u32) void {
        const llvm_md = struct {
            extern fn LLVMGetMDKindIDInContext(C: c.LLVMContextRef, Name: [*]const u8, SLen: c_uint) c_uint;
            extern fn LLVMMDStringInContext2(C: c.LLVMContextRef, Str: [*]const u8, SLen: usize) ?*anyopaque;
            extern fn LLVMValueAsMetadata(Val: c.LLVMValueRef) ?*anyopaque;
            extern fn LLVMMDNodeInContext2(C: c.LLVMContextRef, MDs: [*]?*anyopaque, Count: usize) ?*anyopaque;
            extern fn LLVMMetadataAsValue(C: c.LLVMContextRef, MD: ?*anyopaque) c.LLVMValueRef;
            extern fn LLVMSetMetadata(Val: c.LLVMValueRef, KindID: c_uint, Node: c.LLVMValueRef) void;
        };
        const prof_kind = llvm_md.LLVMGetMDKindIDInContext(self.context, "prof", 4);
        const bw_str = llvm_md.LLVMMDStringInContext2(self.context, "branch_weights", 14) orelse return;
        const t_val = llvm_md.LLVMValueAsMetadata(c.LLVMConstInt(self.i32_type, taken_w, 0)) orelse return;
        const f_val = llvm_md.LLVMValueAsMetadata(c.LLVMConstInt(self.i32_type, not_taken_w, 0)) orelse return;
        var elems = [_]?*anyopaque{ bw_str, t_val, f_val };
        const md_node = llvm_md.LLVMMDNodeInContext2(self.context, &elems, elems.len) orelse return;
        const md_val = llvm_md.LLVMMetadataAsValue(self.context, md_node);
        llvm_md.LLVMSetMetadata(br_inst, prof_kind, md_val);
    }

    pub fn emitTrapCall(self: *const EmitCtx, vmctx_trap_field_idx: u32) void {
        self.emitDecrementStackDepth();
        const trap_gep = c.LLVMBuildStructGEP2(self.builder, self.vmctx_struct_type, self.vmctx_param, vmctx_trap_field_idx, "trap_fn_gep");
        const trap_fn = c.LLVMBuildLoad2(self.builder, self.ptr_type, trap_gep, "trap_fn");
        const trap_fn_type = c.LLVMFunctionType(self.void_type, &[_]c.LLVMTypeRef{self.ptr_type}, 1, 0);
        _ = c.LLVMBuildCall2(self.builder, trap_fn_type, trap_fn, &[_]c.LLVMValueRef{self.vmctx_param}, 1, "");
        _ = c.LLVMBuildUnreachable(self.builder);
    }

    fn canonicalNan(self: *const EmitCtx, is_f64: bool) c.LLVMValueRef {
        if (is_f64) {
            return c.LLVMConstReal(self.double_type, @bitCast(@as(u64, 0x7FF8000000000000)));
        }
        return c.LLVMConstReal(self.float_type, @as(f64, @floatCast(@as(f32, @bitCast(@as(u32, 0x7FC00000))))));
    }

    pub fn canonicalizeFloat(self: *const EmitCtx, val: c.LLVMValueRef, is_f64: bool) c.LLVMValueRef {
        if (!self.canonicalize_nan) return val;
        const is_nan = c.LLVMBuildFCmp(self.builder, c.LLVMRealUNE, val, val, "is_nan");
        return c.LLVMBuildSelect(self.builder, is_nan, self.canonicalNan(is_f64), val, "canon_nan");
    }

    /// Lowers a scalar FMA `(a * b + c)` via `llvm.fma.{f32,f64}` and canonicalizes NaN results.
    pub fn emitFmaCanonicalized(
        self: *const EmitCtx,
        a: c.LLVMValueRef,
        b: c.LLVMValueRef,
        c_val: c.LLVMValueRef,
        is_f64: bool,
    ) c.LLVMValueRef {
        const fty = if (is_f64) self.double_type else self.float_type;
        const name: [*:0]const u8 = if (is_f64) "llvm.fma.f64" else "llvm.fma.f32";
        const fma_fty = c.LLVMFunctionType(fty, &[_]c.LLVMTypeRef{ fty, fty, fty }, 3, 0);
        const fma_fn = c.LLVMGetNamedFunction(self.llvm_mod, name) orelse c.LLVMAddFunction(self.llvm_mod, name, fma_fty).?;
        const res = c.LLVMBuildCall2(self.builder, fma_fty, fma_fn, &[_]c.LLVMValueRef{ a, b, c_val }, 3, "fma_canon");
        return self.canonicalizeFloat(res, is_f64);
    }

    /// Canonicalizes NaN payloads using `llvm.fma.{f32,f64}(val, 1.0, -0.0)` followed by canonical qNaN selection.
    pub fn canonicalizeFloatFma(self: *const EmitCtx, val: c.LLVMValueRef, is_f64: bool) c.LLVMValueRef {
        if (!self.canonicalize_nan) return val;
        const fty = if (is_f64) self.double_type else self.float_type;
        const one = c.LLVMConstReal(fty, 1.0);
        const neg_zero = c.LLVMConstReal(fty, -0.0);
        return self.emitFmaCanonicalized(val, one, neg_zero, is_f64);
    }

    fn getOrAddUnaryIntrinsic(self: *const EmitCtx, name: [*:0]const u8, ty: c.LLVMTypeRef) struct { func: c.LLVMValueRef, fty: c.LLVMTypeRef } {
        const fty = c.LLVMFunctionType(ty, &[_]c.LLVMTypeRef{ty}, 1, 0);
        const f = c.LLVMGetNamedFunction(self.llvm_mod, name) orelse c.LLVMAddFunction(self.llvm_mod, name, fty).?;
        return .{ .func = f, .fty = fty };
    }

    fn emitDivRem(self: *const EmitCtx, instr: ir.IrInstr) !void {
        const is_i64 = switch (instr.op) {
            .i64_div_s, .i64_div_u, .i64_rem_s, .i64_rem_u => true,
            else => false,
        };
        const is_signed = switch (instr.op) {
            .i32_div_s, .i32_rem_s, .i64_div_s, .i64_rem_s => true,
            else => false,
        };
        const is_rem = switch (instr.op) {
            .i32_rem_s, .i32_rem_u, .i64_rem_s, .i64_rem_u => true,
            else => false,
        };
        const ty = if (is_i64) self.i64_type else self.i32_type;
        const lhs = try self.loadOperand(instr.src1, ty);
        const rhs = try self.loadOperand(instr.src2, ty);
        const zero = c.LLVMConstInt(ty, 0, 0);
        const is_div_zero = c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, rhs, zero, "div_zero");

        const trap_zero_bb = c.LLVMAppendBasicBlockInContext(self.context, self.llvm_func, "trap_div0") orelse return error.LlvmCodegenFailed;
        const nonzero_bb = c.LLVMAppendBasicBlockInContext(self.context, self.llvm_func, "div_nz") orelse return error.LlvmCodegenFailed;
        _ = c.LLVMBuildCondBr(self.builder, is_div_zero, trap_zero_bb, nonzero_bb);

        c.LLVMPositionBuilderAtEnd(self.builder, trap_zero_bb);
        self.emitTrapCall(7);

        c.LLVMPositionBuilderAtEnd(self.builder, nonzero_bb);

        if (is_signed) {
            const min_bits: u64 = if (is_i64) @as(u64, 1) << 63 else @as(u64, 0x80000000);
            const all_ones: u64 = if (is_i64) std.math.maxInt(u64) else 0xFFFFFFFF;
            const min_val = c.LLVMConstInt(ty, min_bits, 0);
            const neg_one = c.LLVMConstInt(ty, all_ones, 0);
            const lhs_is_min = c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, lhs, min_val, "lhs_min");
            const rhs_is_neg1 = c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, rhs, neg_one, "rhs_neg1");
            const is_ovf = c.LLVMBuildAnd(self.builder, lhs_is_min, rhs_is_neg1, "sdiv_ovf");

            const ovf_bb = c.LLVMAppendBasicBlockInContext(self.context, self.llvm_func, "div_ovf") orelse return error.LlvmCodegenFailed;
            const safe_bb = c.LLVMAppendBasicBlockInContext(self.context, self.llvm_func, "div_safe") orelse return error.LlvmCodegenFailed;
            const merge_bb = c.LLVMAppendBasicBlockInContext(self.context, self.llvm_func, "div_merge") orelse return error.LlvmCodegenFailed;
            _ = c.LLVMBuildCondBr(self.builder, is_ovf, ovf_bb, safe_bb);

            c.LLVMPositionBuilderAtEnd(self.builder, ovf_bb);
            if (!is_rem) {
                self.emitTrapCall(7);
            } else {
                // Wasm srem preserves zero on INT_MIN % -1 without trapping.
                try self.storeVreg(instr.dst.vreg, zero, ty);
                _ = c.LLVMBuildBr(self.builder, merge_bb);
            }

            c.LLVMPositionBuilderAtEnd(self.builder, safe_bb);
            const q = if (is_rem) c.LLVMBuildSRem(self.builder, lhs, rhs, "srem_tmp") else c.LLVMBuildSDiv(self.builder, lhs, rhs, "sdiv_tmp");
            try self.storeVreg(instr.dst.vreg, q, ty);
            _ = c.LLVMBuildBr(self.builder, merge_bb);

            c.LLVMPositionBuilderAtEnd(self.builder, merge_bb);
        } else {
            const q = if (is_rem) c.LLVMBuildURem(self.builder, lhs, rhs, "urem_tmp") else c.LLVMBuildUDiv(self.builder, lhs, rhs, "udiv_tmp");
            try self.storeVreg(instr.dst.vreg, q, ty);
        }
    }

    pub fn emitInstruction(self: *const EmitCtx, bb: *const ir.BasicBlock, instr: ir.IrInstr) !void {
        switch (instr.op) {
            .nop, .drop => {},
            .const_i32 => {
                const val = c.LLVMConstInt(self.i32_type, @as(u64, @as(u32, @bitCast(instr.src1.imm_i32))), 0);
                try self.storeVreg(instr.dst.vreg, val, self.i32_type);
            },
            .const_i64 => {
                const val = c.LLVMConstInt(self.i64_type, @bitCast(instr.src1.imm_i64), 0);
                try self.storeVreg(instr.dst.vreg, val, self.i64_type);
            },
            .const_f32 => {
                const val = c.LLVMConstReal(self.float_type, instr.src1.imm_f32);
                try self.storeVreg(instr.dst.vreg, val, self.float_type);
            },
            .const_f64 => {
                const val = c.LLVMConstReal(self.double_type, instr.src1.imm_f64);
                try self.storeVreg(instr.dst.vreg, val, self.double_type);
            },
            .mov => {
                if (instr.dst == .vreg and self.isVregV128(instr.dst.vreg)) {
                    const vec = try self.loadOperand(instr.src1, self.v128_type);
                    try self.storeVreg(instr.dst.vreg, vec, self.v128_type);
                } else {
                    const raw = try self.loadRawOperand(instr.src1);
                    try self.storeVreg(instr.dst.vreg, raw, self.i64_type);
                }
            },
            .select => {
                const cond_vreg: u16 = std.math.cast(u16, instr.extra) orelse return error.LlvmCodegenFailed;
                const cond_i32 = try self.loadVreg(cond_vreg, self.i32_type);
                const is_nz = c.LLVMBuildICmp(self.builder, c.LLVMIntNE, cond_i32, c.LLVMConstInt(self.i32_type, 0, 0), "sel_cond");
                if (instr.dst == .vreg and self.isVregV128(instr.dst.vreg)) {
                    const v1 = try self.loadOperand(instr.src1, self.v128_type);
                    const v2 = try self.loadOperand(instr.src2, self.v128_type);
                    const chosen = c.LLVMBuildSelect(self.builder, is_nz, v1, v2, "sel_v128");
                    try self.storeVreg(instr.dst.vreg, chosen, self.v128_type);
                } else {
                    const v1 = try self.loadRawOperand(instr.src1);
                    const v2 = try self.loadRawOperand(instr.src2);
                    const chosen = c.LLVMBuildSelect(self.builder, is_nz, v1, v2, "sel_val");
                    try self.storeVreg(instr.dst.vreg, chosen, self.i64_type);
                }
            },
            .i32_add, .i32_sub, .i32_mul, .i32_and, .i32_or, .i32_xor, .i32_shl, .i32_shr_s, .i32_shr_u => {
                const lhs = try self.loadOperand(instr.src1, self.i32_type);
                const rhs = try self.loadOperand(instr.src2, self.i32_type);
                const res = switch (instr.op) {
                    .i32_add => c.LLVMBuildAdd(self.builder, lhs, rhs, "add32"),
                    .i32_sub => c.LLVMBuildSub(self.builder, lhs, rhs, "sub32"),
                    .i32_mul => c.LLVMBuildMul(self.builder, lhs, rhs, "mul32"),
                    .i32_and => c.LLVMBuildAnd(self.builder, lhs, rhs, "and32"),
                    .i32_or => c.LLVMBuildOr(self.builder, lhs, rhs, "or32"),
                    .i32_xor => c.LLVMBuildXor(self.builder, lhs, rhs, "xor32"),
                    .i32_shl => c.LLVMBuildShl(self.builder, lhs, c.LLVMBuildAnd(self.builder, rhs, c.LLVMConstInt(self.i32_type, 31, 0), "sh32"), "shl32"),
                    .i32_shr_s => c.LLVMBuildAShr(self.builder, lhs, c.LLVMBuildAnd(self.builder, rhs, c.LLVMConstInt(self.i32_type, 31, 0), "sh32"), "ashr32"),
                    .i32_shr_u => c.LLVMBuildLShr(self.builder, lhs, c.LLVMBuildAnd(self.builder, rhs, c.LLVMConstInt(self.i32_type, 31, 0), "sh32"), "lshr32"),
                    else => unreachable,
                };
                try self.storeVreg(instr.dst.vreg, res, self.i32_type);
            },
            .i64_add, .i64_sub, .i64_mul, .i64_and, .i64_or, .i64_xor, .i64_shl, .i64_shr_s, .i64_shr_u => {
                const lhs = try self.loadOperand(instr.src1, self.i64_type);
                const rhs = try self.loadOperand(instr.src2, self.i64_type);
                const res = switch (instr.op) {
                    .i64_add => c.LLVMBuildAdd(self.builder, lhs, rhs, "add64"),
                    .i64_sub => c.LLVMBuildSub(self.builder, lhs, rhs, "sub64"),
                    .i64_mul => c.LLVMBuildMul(self.builder, lhs, rhs, "mul64"),
                    .i64_and => c.LLVMBuildAnd(self.builder, lhs, rhs, "and64"),
                    .i64_or => c.LLVMBuildOr(self.builder, lhs, rhs, "or64"),
                    .i64_xor => c.LLVMBuildXor(self.builder, lhs, rhs, "xor64"),
                    .i64_shl => c.LLVMBuildShl(self.builder, lhs, c.LLVMBuildAnd(self.builder, rhs, c.LLVMConstInt(self.i64_type, 63, 0), "sh64"), "shl64"),
                    .i64_shr_s => c.LLVMBuildAShr(self.builder, lhs, c.LLVMBuildAnd(self.builder, rhs, c.LLVMConstInt(self.i64_type, 63, 0), "sh64"), "ashr64"),
                    .i64_shr_u => c.LLVMBuildLShr(self.builder, lhs, c.LLVMBuildAnd(self.builder, rhs, c.LLVMConstInt(self.i64_type, 63, 0), "sh64"), "lshr64"),
                    else => unreachable,
                };
                try self.storeVreg(instr.dst.vreg, res, self.i64_type);
            },
            .i32_div_s, .i32_div_u, .i32_rem_s, .i32_rem_u, .i64_div_s, .i64_div_u, .i64_rem_s, .i64_rem_u => {
                try self.emitDivRem(instr);
            },
            .i32_rotl, .i32_rotr, .i64_rotl, .i64_rotr => {
                const is_i64 = (instr.op == .i64_rotl or instr.op == .i64_rotr);
                const ty = if (is_i64) self.i64_type else self.i32_type;
                const mask_bits: u64 = if (is_i64) 63 else 31;
                const width: u64 = if (is_i64) 64 else 32;
                const lhs = try self.loadOperand(instr.src1, ty);
                const rhs = try self.loadOperand(instr.src2, ty);
                const k = c.LLVMBuildAnd(self.builder, rhs, c.LLVMConstInt(ty, mask_bits, 0), "rot_k");
                const inv_k = c.LLVMBuildAnd(self.builder, c.LLVMBuildSub(self.builder, c.LLVMConstInt(ty, width, 0), k, "inv"), c.LLVMConstInt(ty, mask_bits, 0), "rot_inv");
                const res = if (instr.op == .i32_rotl or instr.op == .i64_rotl)
                    c.LLVMBuildOr(self.builder, c.LLVMBuildShl(self.builder, lhs, k, "rl1"), c.LLVMBuildLShr(self.builder, lhs, inv_k, "rl2"), "rotl")
                else
                    c.LLVMBuildOr(self.builder, c.LLVMBuildLShr(self.builder, lhs, k, "rr1"), c.LLVMBuildShl(self.builder, lhs, inv_k, "rr2"), "rotr");
                try self.storeVreg(instr.dst.vreg, res, ty);
            },
            .i32_clz, .i32_ctz, .i32_popcnt, .i64_clz, .i64_ctz, .i64_popcnt => {
                const is_i64 = switch (instr.op) {
                    .i64_clz, .i64_ctz, .i64_popcnt => true,
                    else => false,
                };
                const ty = if (is_i64) self.i64_type else self.i32_type;
                const val = try self.loadOperand(instr.src1, ty);
                const res = switch (instr.op) {
                    .i32_popcnt, .i64_popcnt => blk: {
                        const intr = self.getOrAddUnaryIntrinsic(if (is_i64) "llvm.ctpop.i64" else "llvm.ctpop.i32", ty);
                        break :blk c.LLVMBuildCall2(self.builder, intr.fty, intr.func, &[_]c.LLVMValueRef{val}, 1, "popcnt");
                    },
                    .i32_clz, .i64_clz, .i32_ctz, .i64_ctz => blk: {
                        const is_clz = (instr.op == .i32_clz or instr.op == .i64_clz);
                        const name: [*:0]const u8 = if (is_clz) (if (is_i64) "llvm.ctlz.i64" else "llvm.ctlz.i32") else (if (is_i64) "llvm.cttz.i64" else "llvm.cttz.i32");
                        const fty = c.LLVMFunctionType(ty, &[_]c.LLVMTypeRef{ ty, self.i1_type }, 2, 0);
                        const f = c.LLVMGetNamedFunction(self.llvm_mod, name) orelse c.LLVMAddFunction(self.llvm_mod, name, fty).?;
                        const zero_undef = c.LLVMConstInt(self.i1_type, 0, 0);
                        break :blk c.LLVMBuildCall2(self.builder, fty, f, &[_]c.LLVMValueRef{ val, zero_undef }, 2, "bitcnt");
                    },
                    else => unreachable,
                };
                try self.storeVreg(instr.dst.vreg, res, ty);
            },
            .i32_eqz, .i64_eqz => {
                const ty = if (instr.op == .i64_eqz) self.i64_type else self.i32_type;
                const val = try self.loadOperand(instr.src1, ty);
                const cmp = c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, val, c.LLVMConstInt(ty, 0, 0), "eqz");
                try self.storeVreg(instr.dst.vreg, c.LLVMBuildZExt(self.builder, cmp, self.i32_type, "eqz_i32"), self.i32_type);
            },
            .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u, .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u => {
                const is_i64 = @backingInt(instr.op) >= @backingInt(ir.IrOpcode.i64_eq);
                const ty = if (is_i64) self.i64_type else self.i32_type;
                const pred: c_int = switch (instr.op) {
                    .i32_eq, .i64_eq => c.LLVMIntEQ,
                    .i32_ne, .i64_ne => c.LLVMIntNE,
                    .i32_lt_s, .i64_lt_s => c.LLVMIntSLT,
                    .i32_lt_u, .i64_lt_u => c.LLVMIntULT,
                    .i32_gt_s, .i64_gt_s => c.LLVMIntSGT,
                    .i32_gt_u, .i64_gt_u => c.LLVMIntUGT,
                    .i32_le_s, .i64_le_s => c.LLVMIntSLE,
                    .i32_le_u, .i64_le_u => c.LLVMIntULE,
                    .i32_ge_s, .i64_ge_s => c.LLVMIntSGE,
                    .i32_ge_u, .i64_ge_u => c.LLVMIntUGE,
                    else => unreachable,
                };
                const lhs = try self.loadOperand(instr.src1, ty);
                const rhs = try self.loadOperand(instr.src2, ty);
                const cmp = c.LLVMBuildICmp(self.builder, pred, lhs, rhs, "icmp");
                try self.storeVreg(instr.dst.vreg, c.LLVMBuildZExt(self.builder, cmp, self.i32_type, "icmp_i32"), self.i32_type);
            },
            .f32_eq, .f32_ne, .f32_lt, .f32_gt, .f32_le, .f32_ge, .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge => {
                const is_f64 = @backingInt(instr.op) >= @backingInt(ir.IrOpcode.f64_eq);
                const ty = if (is_f64) self.double_type else self.float_type;
                const pred: c_int = switch (instr.op) {
                    .f32_eq, .f64_eq => c.LLVMRealOEQ,
                    .f32_ne, .f64_ne => c.LLVMRealUNE,
                    .f32_lt, .f64_lt => c.LLVMRealOLT,
                    .f32_gt, .f64_gt => c.LLVMRealOGT,
                    .f32_le, .f64_le => c.LLVMRealOLE,
                    .f32_ge, .f64_ge => c.LLVMRealOGE,
                    else => unreachable,
                };
                const lhs = try self.loadOperand(instr.src1, ty);
                const rhs = try self.loadOperand(instr.src2, ty);
                const cmp = c.LLVMBuildFCmp(self.builder, pred, lhs, rhs, "fcmp");
                try self.storeVreg(instr.dst.vreg, c.LLVMBuildZExt(self.builder, cmp, self.i32_type, "fcmp_i32"), self.i32_type);
            },
            .f32_add, .f32_sub, .f32_mul, .f32_div, .f64_add, .f64_sub, .f64_mul, .f64_div => {
                const is_f64 = switch (instr.op) {
                    .f64_add, .f64_sub, .f64_mul, .f64_div => true,
                    else => false,
                };
                const ty = if (is_f64) self.double_type else self.float_type;
                const lhs = try self.loadOperand(instr.src1, ty);
                const rhs = try self.loadOperand(instr.src2, ty);
                const res = switch (instr.op) {
                    .f32_add, .f64_add => c.LLVMBuildFAdd(self.builder, lhs, rhs, "fadd"),
                    .f32_sub, .f64_sub => c.LLVMBuildFSub(self.builder, lhs, rhs, "fsub"),
                    .f32_mul, .f64_mul => c.LLVMBuildFMul(self.builder, lhs, rhs, "fmul"),
                    .f32_div, .f64_div => c.LLVMBuildFDiv(self.builder, lhs, rhs, "fdiv"),
                    else => unreachable,
                };
                try self.storeVreg(instr.dst.vreg, self.canonicalizeFloatFma(res, is_f64), ty);
            },
            .f32_abs, .f64_abs, .f32_neg, .f64_neg => {
                const is_f64 = (instr.op == .f64_abs or instr.op == .f64_neg);
                const fty = if (is_f64) self.double_type else self.float_type;
                const ity = if (is_f64) self.i64_type else self.i32_type;
                const val = try self.loadOperand(instr.src1, fty);
                const int_val = c.LLVMBuildBitCast(self.builder, val, ity, "fint");
                const mask_bits: u64 = if (instr.op == .f32_abs)
                    0x7FFFFFFF
                else if (instr.op == .f64_abs)
                    0x7FFFFFFFFFFFFFFF
                else if (instr.op == .f32_neg)
                    0x80000000
                else
                    0x8000000000000000;
                const mask = c.LLVMConstInt(ity, mask_bits, 0);
                const masked = if (instr.op == .f32_abs or instr.op == .f64_abs)
                    c.LLVMBuildAnd(self.builder, int_val, mask, "fabs")
                else
                    c.LLVMBuildXor(self.builder, int_val, mask, "fneg");
                try self.storeVreg(instr.dst.vreg, c.LLVMBuildBitCast(self.builder, masked, fty, "fres"), fty);
            },
            .f32_copysign, .f64_copysign => {
                const is_f64 = (instr.op == .f64_copysign);
                const fty = if (is_f64) self.double_type else self.float_type;
                const ity = if (is_f64) self.i64_type else self.i32_type;
                const lhs = try self.loadOperand(instr.src1, fty);
                const rhs = try self.loadOperand(instr.src2, fty);
                const lhs_i = c.LLVMBuildBitCast(self.builder, lhs, ity, "lhs_i");
                const rhs_i = c.LLVMBuildBitCast(self.builder, rhs, ity, "rhs_i");
                const mag_mask = c.LLVMConstInt(ity, if (is_f64) 0x7FFFFFFFFFFFFFFF else 0x7FFFFFFF, 0);
                const sign_mask = c.LLVMConstInt(ity, if (is_f64) 0x8000000000000000 else 0x80000000, 0);
                const combined = c.LLVMBuildOr(
                    self.builder,
                    c.LLVMBuildAnd(self.builder, lhs_i, mag_mask, "lhs_mag"),
                    c.LLVMBuildAnd(self.builder, rhs_i, sign_mask, "rhs_sign"),
                    "copysign_bits",
                );
                try self.storeVreg(instr.dst.vreg, c.LLVMBuildBitCast(self.builder, combined, fty, "copysign_f"), fty);
            },
            .f32_sqrt, .f64_sqrt, .f32_ceil, .f64_ceil, .f32_floor, .f64_floor, .f32_trunc, .f64_trunc, .f32_nearest, .f64_nearest => {
                const is_f64 = switch (instr.op) {
                    .f64_sqrt, .f64_ceil, .f64_floor, .f64_trunc, .f64_nearest => true,
                    else => false,
                };
                const fty = if (is_f64) self.double_type else self.float_type;
                const name: [*:0]const u8 = switch (instr.op) {
                    .f32_sqrt => "llvm.sqrt.f32",
                    .f64_sqrt => "llvm.sqrt.f64",
                    .f32_ceil => "llvm.ceil.f32",
                    .f64_ceil => "llvm.ceil.f64",
                    .f32_floor => "llvm.floor.f32",
                    .f64_floor => "llvm.floor.f64",
                    .f32_trunc => "llvm.trunc.f32",
                    .f64_trunc => "llvm.trunc.f64",
                    .f32_nearest => "llvm.roundeven.f32",
                    .f64_nearest => "llvm.roundeven.f64",
                    else => unreachable,
                };
                const val = try self.loadOperand(instr.src1, fty);
                const intr = self.getOrAddUnaryIntrinsic(name, fty);
                const res = c.LLVMBuildCall2(self.builder, intr.fty, intr.func, &[_]c.LLVMValueRef{val}, 1, "fintr");
                try self.storeVreg(instr.dst.vreg, self.canonicalizeFloatFma(res, is_f64), fty);
            },
            .f32_min, .f64_min, .f32_max, .f64_max => {
                const is_f64 = (instr.op == .f64_min or instr.op == .f64_max);
                const is_max = (instr.op == .f32_max or instr.op == .f64_max);
                const fty = if (is_f64) self.double_type else self.float_type;
                const ity = if (is_f64) self.i64_type else self.i32_type;
                const lhs = try self.loadOperand(instr.src1, fty);
                const rhs = try self.loadOperand(instr.src2, fty);
                const cmp_lt = if (is_max)
                    c.LLVMBuildFCmp(self.builder, c.LLVMRealULT, rhs, lhs, "cmp_lt")
                else
                    c.LLVMBuildFCmp(self.builder, c.LLVMRealULT, lhs, rhs, "cmp_lt");
                const res1 = c.LLVMBuildSelect(self.builder, cmp_lt, lhs, rhs, "res1");
                if (!self.canonicalize_nan) {
                    try self.storeVreg(instr.dst.vreg, res1, fty);
                    return;
                }
                const lhs_i = c.LLVMBuildBitCast(self.builder, lhs, ity, "li");
                const rhs_i = c.LLVMBuildBitCast(self.builder, rhs, ity, "ri");
                const eq_i = if (is_max) c.LLVMBuildAnd(self.builder, lhs_i, rhs_i, "eqi") else c.LLVMBuildOr(self.builder, lhs_i, rhs_i, "eqi");
                const eq_v = c.LLVMBuildBitCast(self.builder, eq_i, fty, "eqv");
                const cmp_eq = c.LLVMBuildFCmp(self.builder, c.LLVMRealOEQ, lhs, rhs, "cmpeq");
                const res2 = c.LLVMBuildSelect(self.builder, cmp_eq, eq_v, res1, "res2");
                const nan_any = c.LLVMBuildOr(
                    self.builder,
                    c.LLVMBuildFCmp(self.builder, c.LLVMRealUNE, lhs, lhs, "nanl"),
                    c.LLVMBuildFCmp(self.builder, c.LLVMRealUNE, rhs, rhs, "nanr"),
                    "nana",
                );
                const final = c.LLVMBuildSelect(self.builder, nan_any, self.canonicalNan(is_f64), res2, "fminmax");
                try self.storeVreg(instr.dst.vreg, final, fty);
            },
            .i32_wrap_i64 => try self.storeVreg(instr.dst.vreg, c.LLVMBuildTrunc(self.builder, try self.loadOperand(instr.src1, self.i64_type), self.i32_type, "wrap"), self.i32_type),
            .i64_extend_i32_s => try self.storeVreg(instr.dst.vreg, c.LLVMBuildSExt(self.builder, try self.loadOperand(instr.src1, self.i32_type), self.i64_type, "sext"), self.i64_type),
            .i64_extend_i32_u => try self.storeVreg(instr.dst.vreg, c.LLVMBuildZExt(self.builder, try self.loadOperand(instr.src1, self.i32_type), self.i64_type, "zext"), self.i64_type),
            .i32_extend8_s, .i32_extend16_s, .i64_extend8_s, .i64_extend16_s, .i64_extend32_s => {
                const dst_ty = if (instr.op == .i32_extend8_s or instr.op == .i32_extend16_s) self.i32_type else self.i64_type;
                const src_t = switch (instr.op) {
                    .i32_extend8_s, .i64_extend8_s => self.i8_type,
                    .i32_extend16_s, .i64_extend16_s => self.i16_type,
                    else => self.i32_type,
                };
                const v = try self.loadOperand(instr.src1, dst_ty);
                const tr = c.LLVMBuildTrunc(self.builder, v, src_t, "tr");
                try self.storeVreg(instr.dst.vreg, c.LLVMBuildSExt(self.builder, tr, dst_ty, "sext_w"), dst_ty);
            },
            .f32_convert_i32_s, .f32_convert_i32_u, .f64_convert_i32_s, .f64_convert_i32_u, .f32_convert_i64_s, .f64_convert_i64_s => {
                const src_ty = switch (instr.op) {
                    .f32_convert_i64_s, .f64_convert_i64_s => self.i64_type,
                    else => self.i32_type,
                };
                const dst_ty = switch (instr.op) {
                    .f32_convert_i32_s, .f32_convert_i32_u, .f32_convert_i64_s => self.float_type,
                    else => self.double_type,
                };
                const v = try self.loadOperand(instr.src1, src_ty);
                const res = switch (instr.op) {
                    .f32_convert_i32_u, .f64_convert_i32_u => c.LLVMBuildUIToFP(self.builder, v, dst_ty, "uitofp"),
                    else => c.LLVMBuildSIToFP(self.builder, v, dst_ty, "sitofp"),
                };
                try self.storeVreg(instr.dst.vreg, res, dst_ty);
            },
            .f64_promote_f32 => {
                const v = try self.loadOperand(instr.src1, self.float_type);
                try self.storeVreg(instr.dst.vreg, self.canonicalizeFloatFma(c.LLVMBuildFPExt(self.builder, v, self.double_type, "promote"), true), self.double_type);
            },
            .f32_demote_f64 => {
                const v = try self.loadOperand(instr.src1, self.double_type);
                try self.storeVreg(instr.dst.vreg, self.canonicalizeFloatFma(c.LLVMBuildFPTrunc(self.builder, v, self.float_type, "demote"), false), self.float_type);
            },
            .i32_reinterpret_f32, .f32_reinterpret_i32, .i64_reinterpret_f64, .f64_reinterpret_i64 => {
                // Raw bits already match the canonical 64-bit slot encoding.
                const raw = try self.loadRawOperand(instr.src1);
                try self.storeVreg(instr.dst.vreg, raw, self.i64_type);
            },
            .load_local => {
                const local_idx = instr.src1.local;
                if (local_idx >= self.local_allocas.len) return error.LlvmCodegenFailed;
                const ty = self.local_llvm_types[local_idx];
                const loaded = c.LLVMBuildLoad2(self.builder, ty, self.local_allocas[local_idx], "local_val");
                try self.storeVreg(instr.dst.vreg, loaded, ty);
            },
            .store_local => {
                const local_idx = instr.dst.local;
                if (local_idx >= self.local_allocas.len) return error.LlvmCodegenFailed;
                const ty = self.local_llvm_types[local_idx];
                const val = try self.loadOperand(instr.src1, ty);
                _ = c.LLVMBuildStore(self.builder, val, self.local_allocas[local_idx]);
            },
            .global_get, .global_set => {
                const globals_gep = c.LLVMBuildStructGEP2(self.builder, self.vmctx_struct_type, self.vmctx_param, 2, "globals_gep");
                const globals_ptr = c.LLVMBuildLoad2(self.builder, self.ptr_type, globals_gep, "globals_ptr");
                const zero_i64 = c.LLVMConstInt(self.i64_type, 0, 0);
                const is_null = c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, c.LLVMBuildPtrToInt(self.builder, globals_ptr, self.i64_type, "gp_i64"), zero_i64, "g_null");
                const trap_bb = c.LLVMAppendBasicBlockInContext(self.context, self.llvm_func, "trap_glob") orelse return error.LlvmCodegenFailed;
                const ok_bb = c.LLVMAppendBasicBlockInContext(self.context, self.llvm_func, "glob_ok") orelse return error.LlvmCodegenFailed;
                _ = c.LLVMBuildCondBr(self.builder, is_null, trap_bb, ok_bb);

                c.LLVMPositionBuilderAtEnd(self.builder, trap_bb);
                self.emitTrapCall(7);

                c.LLVMPositionBuilderAtEnd(self.builder, ok_bb);
                const idx_val = c.LLVMConstInt(self.i64_type, instr.extra, 0);
                const elem_ptr = c.LLVMBuildGEP2(self.builder, self.i64_type, globals_ptr, &[_]c.LLVMValueRef{idx_val}, 1, "glob_slot");
                if (instr.op == .global_get) {
                    const loaded = c.LLVMBuildLoad2(self.builder, self.i64_type, elem_ptr, "glob_val");
                    try self.storeVreg(instr.dst.vreg, loaded, self.i64_type);
                } else {
                    const raw = try self.loadRawOperand(instr.src1);
                    _ = c.LLVMBuildStore(self.builder, raw, elem_ptr);
                }
            },
            .memory_size => {
                const mem_size_gep = c.LLVMBuildStructGEP2(self.builder, self.vmctx_struct_type, self.vmctx_param, 1, "mem_sz_gep");
                const mem_bytes = c.LLVMBuildLoad2(self.builder, self.i64_type, mem_size_gep, "mem_bytes");
                const pages64 = c.LLVMBuildLShr(self.builder, mem_bytes, c.LLVMConstInt(self.i64_type, 16, 0), "pages64");
                const res = if (self.is_mem64) pages64 else c.LLVMBuildTrunc(self.builder, pages64, self.i32_type, "pages32");
                try self.storeVreg(instr.dst.vreg, res, if (self.is_mem64) self.i64_type else self.i32_type);
            },
            .memory_grow => {
                const delta = try self.loadOperand(instr.src1, self.i32_type);
                const grow_gep = c.LLVMBuildStructGEP2(self.builder, self.vmctx_struct_type, self.vmctx_param, 10, "grow_gep");
                const grow_fn = c.LLVMBuildLoad2(self.builder, self.ptr_type, grow_gep, "grow_fn");
                const zero_i64 = c.LLVMConstInt(self.i64_type, 0, 0);
                const has_fn = c.LLVMBuildICmp(self.builder, c.LLVMIntNE, c.LLVMBuildPtrToInt(self.builder, grow_fn, self.i64_type, "grow_i64"), zero_i64, "has_grow");
                const call_bb = c.LLVMAppendBasicBlockInContext(self.context, self.llvm_func, "grow_call") orelse return error.LlvmCodegenFailed;
                const fail_bb = c.LLVMAppendBasicBlockInContext(self.context, self.llvm_func, "grow_fail") orelse return error.LlvmCodegenFailed;
                const done_bb = c.LLVMAppendBasicBlockInContext(self.context, self.llvm_func, "grow_done") orelse return error.LlvmCodegenFailed;
                _ = c.LLVMBuildCondBr(self.builder, has_fn, call_bb, fail_bb);

                c.LLVMPositionBuilderAtEnd(self.builder, call_bb);
                const grow_fty = c.LLVMFunctionType(self.i32_type, &[_]c.LLVMTypeRef{ self.ptr_type, self.i32_type }, 2, 0);
                const prev_pages = c.LLVMBuildCall2(self.builder, grow_fty, grow_fn, &[_]c.LLVMValueRef{ self.vmctx_param, delta }, 2, "prev_pages");
                try self.storeVreg(instr.dst.vreg, prev_pages, self.i32_type);
                _ = c.LLVMBuildBr(self.builder, done_bb);

                c.LLVMPositionBuilderAtEnd(self.builder, fail_bb);
                try self.storeVreg(instr.dst.vreg, c.LLVMConstInt(self.i32_type, 0xFFFFFFFF, 0), self.i32_type);
                _ = c.LLVMBuildBr(self.builder, done_bb);

                c.LLVMPositionBuilderAtEnd(self.builder, done_bb);
            },
            .i32_load, .i64_load, .f32_load, .f64_load, .i32_load8_s, .i32_load8_u, .i32_load16_s, .i32_load16_u, .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u, .atomic_load, .atomic_load8_u, .atomic_load16_u, .atomic_load32_u => {
                try mem.emitLoad(self, instr);
            },
            .i32_store, .i64_store, .f32_store, .f64_store, .i32_store8, .i32_store16, .i64_store8, .i64_store16, .i64_store32, .atomic_store, .atomic_store8, .atomic_store16, .atomic_store32 => {
                try mem.emitStore(self, instr);
            },
            .jump => {
                if (instr.extra >= self.bb_map.len) return error.LlvmCodegenFailed;
                _ = c.LLVMBuildBr(self.builder, self.bb_map[instr.extra]);
            },
            .branch_if => {
                if (instr.extra >= self.bb_map.len) return error.LlvmCodegenFailed;
                const fallthrough_idx = bb.successors[1] orelse return error.LlvmCodegenFailed;
                if (fallthrough_idx >= self.bb_map.len) return error.LlvmCodegenFailed;
                const cond = try self.loadOperand(instr.src1, self.i32_type);
                const zero = c.LLVMConstInt(self.i32_type, 0, 0);
                const pred = if (instr.invert_cond) c.LLVMIntEQ else c.LLVMIntNE;
                const cond_i1 = c.LLVMBuildICmp(self.builder, pred, cond, zero, "cond_cmp");
                const br_inst = c.LLVMBuildCondBr(self.builder, cond_i1, self.bb_map[instr.extra], self.bb_map[fallthrough_idx]);
                if (self.pgo_provider) |pgo| {
                    const composite_id = (@as(u64, self.func_idx) << 32) | @as(u64, instr.wasm_pc);
                    const lookup_id: ?u64 = if (pgo.hasDataFn(pgo.ctx, composite_id))
                        composite_id
                    else if (pgo.hasDataFn(pgo.ctx, instr.wasm_pc))
                        @as(u64, instr.wasm_pc)
                    else if (pgo.hasDataFn(pgo.ctx, bb.id))
                        @as(u64, bb.id)
                    else
                        null;
                    if (lookup_id) |bid| {
                        const w = pgo.getWeightsFn(pgo.ctx, bid);
                        const tw = if (instr.invert_cond) w.not_taken else w.taken;
                        const ntw = if (instr.invert_cond) w.taken else w.not_taken;
                        self.attachBranchWeights(br_inst, tw, ntw);
                    }
                }
            },
            .call => {
                try calls_emit.emitCall(self, instr);
            },
            .ret => {
                self.emitDecrementStackDepth();
                if (self.func_type.results.len > 0 and instr.src1 != .none) {
                    const ret_ty = self.wasmTypeToLlvm(self.func_type.results[0]);
                    const ret_val = try self.loadOperand(instr.src1, ret_ty);
                    _ = c.LLVMBuildRet(self.builder, ret_val);
                } else if (self.func_type.results.len > 0) {
                    const ret_ty = self.wasmTypeToLlvm(self.func_type.results[0]);
                    _ = c.LLVMBuildRet(self.builder, c.LLVMConstNull(ret_ty));
                } else {
                    const zero = c.LLVMConstInt(self.i64_type, 0, 0);
                    _ = c.LLVMBuildRet(self.builder, zero);
                }
            },
            .unreachable_trap => {
                self.emitTrapCall(7);
            },
            .atomic_fence => {
                _ = c.LLVMBuildFence(self.builder, 7, 0, "");
            },
            .atomic_rmw_add, .atomic_rmw8_add_u, .atomic_rmw16_add_u, .atomic_rmw32_add_u => {
                try mem.emitAtomicRmwAdd(self, instr);
            },
            .simd_v128_load => {
                try mem.emitV128Load(self, instr);
            },
            .simd_v128_const, .simd_i8x16_add, .simd_v128_and, .simd_v128_or, .simd_v128_xor, .simd_v128_not, .f32_fma, .f64_fma, .simd_f32x4_fma => {
                try simd_emit.emitSimdOrFma(self, instr);
            },
            else => return error.UnsupportedInstruction,
        }
    }
};
