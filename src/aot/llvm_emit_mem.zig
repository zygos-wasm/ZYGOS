const std = @import("std");
const ir = @import("../jit/ir.zig");
const c = @import("llvm_bindings.zig").c;

fn emitBoundsCheck(ctx: anytype, offset_vreg: c.LLVMValueRef, inst_offset_val: u64, data_size: u64) !c.LLVMValueRef {
    const offset_i64 = if (ctx.is_mem64)
        offset_vreg
    else
        c.LLVMBuildZExt(ctx.builder, offset_vreg, ctx.i64_type, "offset_i64");
    const inst_offset = c.LLVMConstInt(ctx.i64_type, inst_offset_val, 0);
    const effective_offset = c.LLVMBuildAdd(ctx.builder, offset_i64, inst_offset, "eff_offset");
    const ov1 = c.LLVMBuildICmp(ctx.builder, c.LLVMIntULT, effective_offset, offset_i64, "ov_off");

    const size_val = c.LLVMConstInt(ctx.i64_type, data_size, 0);
    const check_val = c.LLVMBuildAdd(ctx.builder, effective_offset, size_val, "check_val");
    const ov2 = c.LLVMBuildICmp(ctx.builder, c.LLVMIntULT, check_val, effective_offset, "ov_sz");

    const mem_size_gep = c.LLVMBuildStructGEP2(ctx.builder, ctx.vmctx_struct_type, ctx.vmctx_param, 1, "mem_size_gep");
    const memory_size = c.LLVMBuildLoad2(ctx.builder, ctx.i64_type, mem_size_gep, "memory_size");
    const gt_mem = c.LLVMBuildICmp(ctx.builder, c.LLVMIntUGT, check_val, memory_size, "gt_mem");
    const is_oob = c.LLVMBuildOr(ctx.builder, c.LLVMBuildOr(ctx.builder, ov1, ov2, "ov_any"), gt_mem, "is_oob");

    const trap_bb = c.LLVMAppendBasicBlockInContext(ctx.context, ctx.llvm_func, "trap_oob") orelse return error.LlvmCodegenFailed;
    const ok_bb = c.LLVMAppendBasicBlockInContext(ctx.context, ctx.llvm_func, "mem_ok") orelse return error.LlvmCodegenFailed;
    _ = c.LLVMBuildCondBr(ctx.builder, is_oob, trap_bb, ok_bb);

    c.LLVMPositionBuilderAtEnd(ctx.builder, trap_bb);
    ctx.emitTrapCall(7);

    c.LLVMPositionBuilderAtEnd(ctx.builder, ok_bb);
    return effective_offset;
}

fn emitLinearPtr(ctx: anytype, addr_op: ir.IrOperand, mem_offset: u64, data_size: u64) !c.LLVMValueRef {
    const offset_ty = if (ctx.is_mem64) ctx.i64_type else ctx.i32_type;
    const offset_vreg = try ctx.loadOperand(addr_op, offset_ty);
    const effective_offset = try emitBoundsCheck(ctx, offset_vreg, mem_offset, data_size);

    const mem_base_gep = c.LLVMBuildStructGEP2(ctx.builder, ctx.vmctx_struct_type, ctx.vmctx_param, 0, "mem_base_gep");
    const memory_base = c.LLVMBuildLoad2(ctx.builder, ctx.ptr_type, mem_base_gep, "memory_base");
    return c.LLVMBuildGEP2(ctx.builder, ctx.i8_type, memory_base, &[_]c.LLVMValueRef{effective_offset}, 1, "phys_ptr");
}

fn configureMemAccess(mem_inst: c.LLVMValueRef, is_atomic: bool, data_size: u64) void {
    c.LLVMSetAlignment(mem_inst, if (is_atomic) @intCast(data_size) else 1);
    if (is_atomic) {
        c.LLVMSetOrdering(mem_inst, 7);
        c.LLVMSetVolatile(mem_inst, 1);
    }
}

pub fn emitLoad(ctx: anytype, instr: ir.IrInstr) !void {
    const data_size: u64 = switch (instr.op) {
        .i32_load8_s, .i32_load8_u, .i64_load8_s, .i64_load8_u, .atomic_load8_u => 1,
        .i32_load16_s, .i32_load16_u, .i64_load16_s, .i64_load16_u, .atomic_load16_u => 2,
        .i32_load, .f32_load, .i64_load32_s, .i64_load32_u, .atomic_load32_u => 4,
        else => 8,
    };
    const phys_ptr = try emitLinearPtr(ctx, instr.src1, instr.extra, data_size);

    // Load the exact verified access width to prevent reading past linear memory bounds.
    const mem_type = switch (instr.op) {
        .i32_load8_s, .i32_load8_u, .i64_load8_s, .i64_load8_u, .atomic_load8_u => ctx.i8_type,
        .i32_load16_s, .i32_load16_u, .i64_load16_s, .i64_load16_u, .atomic_load16_u => ctx.i16_type,
        .i32_load, .i64_load32_s, .i64_load32_u, .atomic_load32_u => ctx.i32_type,
        .f32_load => ctx.float_type,
        .f64_load => ctx.double_type,
        else => ctx.i64_type,
    };
    const typed_ptr = c.LLVMBuildBitCast(ctx.builder, phys_ptr, c.LLVMPointerType(mem_type, 0), "typed_ptr");
    const loaded_val = c.LLVMBuildLoad2(ctx.builder, mem_type, typed_ptr, "loaded_val");
    const is_atomic = switch (instr.op) {
        .atomic_load, .atomic_load8_u, .atomic_load16_u, .atomic_load32_u => true,
        else => false,
    };
    configureMemAccess(loaded_val, is_atomic, data_size);

    const dst_type = switch (instr.op) {
        .i64_load, .i64_load8_s, .i64_load8_u, .i64_load16_s, .i64_load16_u, .i64_load32_s, .i64_load32_u, .atomic_load => ctx.i64_type,
        .f32_load => ctx.float_type,
        .f64_load => ctx.double_type,
        else => ctx.i32_type,
    };
    const final_val = switch (instr.op) {
        .i32_load8_s, .i32_load16_s, .i64_load8_s, .i64_load16_s, .i64_load32_s => c.LLVMBuildSExt(ctx.builder, loaded_val, dst_type, "sext"),
        .i32_load8_u, .i32_load16_u, .i64_load8_u, .i64_load16_u, .i64_load32_u, .atomic_load8_u, .atomic_load16_u, .atomic_load32_u => c.LLVMBuildZExt(ctx.builder, loaded_val, dst_type, "zext"),
        else => loaded_val,
    };
    try ctx.storeVreg(instr.dst.vreg, final_val, dst_type);
}

pub fn emitStore(ctx: anytype, instr: ir.IrInstr) !void {
    const data_size: u64 = switch (instr.op) {
        .i32_store8, .i64_store8, .atomic_store8 => 1,
        .i32_store16, .i64_store16, .atomic_store16 => 2,
        .i32_store, .f32_store, .i64_store32, .atomic_store32 => 4,
        else => 8,
    };
    const phys_ptr = try emitLinearPtr(ctx, instr.src1, instr.extra, data_size);

    const src_type = switch (instr.op) {
        .i64_store, .i64_store8, .i64_store16, .i64_store32, .atomic_store => ctx.i64_type,
        .f32_store => ctx.float_type,
        .f64_store => ctx.double_type,
        else => ctx.i32_type,
    };
    const value_to_store = try ctx.loadOperand(instr.src2, src_type);
    const mem_type = switch (instr.op) {
        .i32_store8, .i64_store8, .atomic_store8 => ctx.i8_type,
        .i32_store16, .i64_store16, .atomic_store16 => ctx.i16_type,
        .i32_store, .i64_store32, .atomic_store32 => ctx.i32_type,
        .f32_store => ctx.float_type,
        .f64_store => ctx.double_type,
        else => ctx.i64_type,
    };
    const final_val = if (mem_type != src_type)
        c.LLVMBuildTrunc(ctx.builder, value_to_store, mem_type, "trunc_st")
    else
        value_to_store;
    const typed_ptr = c.LLVMBuildBitCast(ctx.builder, phys_ptr, c.LLVMPointerType(mem_type, 0), "typed_ptr");
    const st_inst = c.LLVMBuildStore(ctx.builder, final_val, typed_ptr);
    const is_atomic = switch (instr.op) {
        .atomic_store, .atomic_store8, .atomic_store16, .atomic_store32 => true,
        else => false,
    };
    configureMemAccess(st_inst, is_atomic, data_size);
}

pub fn emitAtomicRmwAdd(ctx: anytype, instr: ir.IrInstr) !void {
    const data_size: u64 = switch (instr.op) {
        .atomic_rmw8_add_u => 1,
        .atomic_rmw16_add_u => 2,
        .atomic_rmw32_add_u => 4,
        else => 8,
    };
    const phys_ptr = try emitLinearPtr(ctx, instr.src1, instr.extra, data_size);

    const target_type = switch (instr.op) {
        .atomic_rmw8_add_u => ctx.i8_type,
        .atomic_rmw16_add_u => ctx.i16_type,
        .atomic_rmw32_add_u => ctx.i32_type,
        else => ctx.i64_type,
    };
    const dst_type = if (instr.op == .atomic_rmw_add) ctx.i64_type else ctx.i32_type;
    const val_vreg = try ctx.loadOperand(instr.src2, dst_type);
    const cast_val = if (target_type != dst_type)
        c.LLVMBuildTrunc(ctx.builder, val_vreg, target_type, "rmw_trunc")
    else
        val_vreg;
    const typed_ptr = c.LLVMBuildBitCast(ctx.builder, phys_ptr, c.LLVMPointerType(target_type, 0), "typed_ptr");
    const old_val = c.LLVMBuildAtomicRMW(ctx.builder, 1, typed_ptr, cast_val, 7, 0);
    const final_val = if (target_type != dst_type)
        c.LLVMBuildZExt(ctx.builder, old_val, dst_type, "rmw_zext")
    else
        old_val;
    try ctx.storeVreg(instr.dst.vreg, final_val, dst_type);
}

pub fn emitV128Load(ctx: anytype, instr: ir.IrInstr) !void {
    const phys_ptr = try emitLinearPtr(ctx, instr.src1, instr.extra, 16);
    const typed_ptr = c.LLVMBuildBitCast(ctx.builder, phys_ptr, c.LLVMPointerType(ctx.v128_type, 0), "v128_ptr");
    const loaded = c.LLVMBuildLoad2(ctx.builder, ctx.v128_type, typed_ptr, "v128_load");
    c.LLVMSetAlignment(loaded, 1);
    try ctx.storeVreg(instr.dst.vreg, loaded, ctx.v128_type);
}
