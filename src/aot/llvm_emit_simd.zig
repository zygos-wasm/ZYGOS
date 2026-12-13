const std = @import("std");
const module = @import("../module.zig");
const ir = @import("../jit/ir.zig");
const c = @import("llvm_bindings.zig").c;

fn isLocalV128(func_type: anytype, func: module.FuncBody, local_idx: u32) bool {
    if (local_idx < func_type.params.len) {
        return func_type.params[local_idx] == .v128;
    }
    var cur: u32 = @intCast(func_type.params.len);
    for (func.locals) |loc_group| {
        if (local_idx < cur + loc_group.count) {
            return loc_group.type == .v128;
        }
        cur += loc_group.count;
    }
    return false;
}

pub fn computeVregIsV128(
    allocator: std.mem.Allocator,
    mod: *const module.Module,
    cfg: *const ir.ControlFlowGraph,
    imported_funcs: u32,
    func_type: anytype,
    func: module.FuncBody,
) ![]bool {
    const flags = try allocator.alloc(bool, cfg.next_vreg);
    @memset(flags, false);
    for (cfg.vreg_types.items, 0..) |vt, idx| {
        if (idx < flags.len and vt == .v128) flags[idx] = true;
    }
    var changed = true;
    while (changed) {
        changed = false;
        for (cfg.blocks.items) |bb| {
            for (bb.instructions.items) |instr| {
                if (instr.dst != .vreg or instr.dst.vreg >= flags.len) continue;
                const d = instr.dst.vreg;
                if (flags[d]) continue;
                const is_vec = switch (instr.op) {
                    .load_local => isLocalV128(func_type, func, instr.src1.local),
                    .simd_v128_load, .simd_v128_const, .simd_i8x16_add, .simd_v128_and, .simd_v128_or, .simd_v128_xor, .simd_v128_not, .simd_f32x4_fma => true,
                    .mov => (instr.src1 == .vreg and instr.src1.vreg < flags.len and flags[instr.src1.vreg]) or instr.src1 == .imm_v128,
                    .select => (instr.src1 == .vreg and instr.src1.vreg < flags.len and flags[instr.src1.vreg]) or (instr.src2 == .vreg and instr.src2.vreg < flags.len and flags[instr.src2.vreg]),
                    .call => blk: {
                        const tidx = @as(u32, @intCast(instr.extra));
                        var ft_idx_opt: ?u32 = null;
                        if (tidx < imported_funcs) {
                            var cur: u32 = 0;
                            for (mod.imports) |imp| {
                                if (imp.desc == .func) {
                                    if (cur == tidx) {
                                        ft_idx_opt = imp.desc.func;
                                        break;
                                    }
                                    cur += 1;
                                }
                            }
                        } else {
                            const lidx = tidx - imported_funcs;
                            if (lidx < mod.functions.len) ft_idx_opt = mod.functions[lidx];
                        }
                        if (ft_idx_opt) |ft_idx| {
                            if (ft_idx < mod.types.len and mod.types[ft_idx].def == .func) {
                                const res = mod.types[ft_idx].def.func.results;
                                break :blk res.len > 0 and res[0] == .v128;
                            }
                        }
                        break :blk false;
                    },
                    else => false,
                };
                if (is_vec) {
                    flags[d] = true;
                    changed = true;
                }
            }
        }
    }
    return flags;
}

/// Emits native LLVM `<16 x i8>` / `<4 x float>` vector SIMD and FMA instructions.
pub fn emitSimdOrFma(ctx: anytype, instr: ir.IrInstr) !void {
    switch (instr.op) {
        .simd_v128_const => {
            const val: u128 = if (instr.src1 == .imm_v128)
                instr.src1.imm_v128
            else if (instr.extra < ctx.cfg.simd_consts.items.len)
                ctx.cfg.simd_consts.items[instr.extra]
            else
                return error.LlvmCodegenFailed;
            const vec = ctx.constV128(val);
            try ctx.storeVreg(instr.dst.vreg, vec, ctx.v128_type);
        },
        .simd_i8x16_add, .simd_v128_and, .simd_v128_or, .simd_v128_xor => {
            const lhs = try ctx.loadOperand(instr.src1, ctx.v128_type);
            const rhs = try ctx.loadOperand(instr.src2, ctx.v128_type);
            const res = switch (instr.op) {
                .simd_i8x16_add => c.LLVMBuildAdd(ctx.builder, lhs, rhs, "vadd_i8x16"),
                .simd_v128_and => c.LLVMBuildAnd(ctx.builder, lhs, rhs, "vand_v128"),
                .simd_v128_or => c.LLVMBuildOr(ctx.builder, lhs, rhs, "vor_v128"),
                .simd_v128_xor => c.LLVMBuildXor(ctx.builder, lhs, rhs, "vxor_v128"),
                else => unreachable,
            };
            try ctx.storeVreg(instr.dst.vreg, res, ctx.v128_type);
        },
        .simd_v128_not => {
            const lhs = try ctx.loadOperand(instr.src1, ctx.v128_type);
            const all_ones = ctx.constV128(std.math.maxInt(u128));
            const res = c.LLVMBuildXor(ctx.builder, lhs, all_ones, "vnot_v128");
            try ctx.storeVreg(instr.dst.vreg, res, ctx.v128_type);
        },
        .f32_fma, .f64_fma => {
            const is_f64 = (instr.op == .f64_fma);
            const fty = if (is_f64) ctx.double_type else ctx.float_type;
            const a = try ctx.loadOperand(instr.src1, fty);
            const b = try ctx.loadOperand(instr.src2, fty);
            const third = if (instr.extra < ctx.vreg_slots.len)
                try ctx.loadVreg(@intCast(instr.extra), fty)
            else
                c.LLVMConstReal(fty, 0.0);
            try ctx.storeVreg(instr.dst.vreg, ctx.emitFmaCanonicalized(a, b, third, is_f64), fty);
        },
        .simd_f32x4_fma => {
            const vty = ctx.v128_f32x4_type;
            const a = c.LLVMBuildBitCast(ctx.builder, try ctx.loadOperand(instr.src1, ctx.v128_type), vty, "fma_a");
            const b = c.LLVMBuildBitCast(ctx.builder, try ctx.loadOperand(instr.src2, ctx.v128_type), vty, "fma_b");
            const third = if (instr.extra < ctx.vreg_slots.len)
                c.LLVMBuildBitCast(ctx.builder, try ctx.loadVreg(@intCast(instr.extra), ctx.v128_type), vty, "fma_c")
            else
                c.LLVMConstNull(vty);
            const fma_fty = c.LLVMFunctionType(vty, &[_]c.LLVMTypeRef{ vty, vty, vty }, 3, 0);
            const fma_fn = c.LLVMGetNamedFunction(ctx.llvm_mod, "llvm.fma.v4f32") orelse c.LLVMAddFunction(ctx.llvm_mod, "llvm.fma.v4f32", fma_fty).?;
            const res_vec = c.LLVMBuildCall2(ctx.builder, fma_fty, fma_fn, &[_]c.LLVMValueRef{ a, b, third }, 3, "vfma");
            const final_vec = if (ctx.canonicalize_nan) blk: {
                const is_nan = c.LLVMBuildFCmp(ctx.builder, c.LLVMRealUNE, res_vec, res_vec, "v_is_nan");
                const qnan_scalar = c.LLVMConstReal(ctx.float_type, @as(f64, @floatCast(@as(f32, @bitCast(@as(u32, 0x7FC00000))))));
                var qlanes = [_]c.LLVMValueRef{ qnan_scalar, qnan_scalar, qnan_scalar, qnan_scalar };
                const qnan_vec = c.LLVMConstVector(&qlanes, 4);
                break :blk c.LLVMBuildSelect(ctx.builder, is_nan, qnan_vec, res_vec, "v_canon_nan");
            } else res_vec;
            try ctx.storeVreg(instr.dst.vreg, c.LLVMBuildBitCast(ctx.builder, final_vec, ctx.v128_type, "vfma_i8x16"), ctx.v128_type);
        },
        else => return error.UnsupportedInstruction,
    }
}
