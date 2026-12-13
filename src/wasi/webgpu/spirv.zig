//! spirv.zig — SPIR-V 1.5 bytecode compiler for WebGPU WGSL compute shaders

const std = @import("std");
const ast = @import("ast.zig");
const WgslModule = ast.WgslModule;
const WgslExpr = ast.WgslExpr;
const WgslStmt = ast.WgslStmt;
const WgslDataType = ast.WgslDataType;
const BinaryOp = ast.BinaryOp;

pub const SpirvCompiler = struct {
    pub const SPIRV_MAGIC: u32 = 0x07230203;
    pub const SPIRV_1_5_VERSION: u32 = 0x00010500;

    words: std.ArrayList(u32),
    allocator: std.mem.Allocator,
    next_id: u32 = 1,

    pub fn init(allocator: std.mem.Allocator) SpirvCompiler {
        return .{
            .words = std.ArrayList(u32).empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *SpirvCompiler) void {
        self.words.deinit(self.allocator);
    }

    fn allocId(self: *SpirvCompiler) u32 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    fn emitTo(list: *std.ArrayList(u32), allocator: std.mem.Allocator, op: u16, operands: []const u32) !void {
        const count: u16 = @intCast(operands.len + 1);
        const header: u32 = (@as(u32, count) << 16) | @as(u32, op);
        try list.append(allocator, header);
        try list.appendSlice(allocator, operands);
    }

    fn appendLiteralString(self: *SpirvCompiler, text: []const u8) !void {
        var i: usize = 0;
        while (i < text.len) : (i += 4) {
            var word: u32 = 0;
            const remain = @min(4, text.len - i);
            for (0..remain) |j| {
                word |= @as(u32, text[i + j]) << @intCast(j * 8);
            }
            try self.words.append(self.allocator, word);
        }
        if (text.len % 4 == 0) {
            try self.words.append(self.allocator, 0);
        }
    }

    const TypedVal = struct {
        id: u32,
        ty: WgslDataType,
    };

    const LocalVar = struct {
        var_id: u32,
        ty: WgslDataType,
    };

    const BindingInfo = struct {
        var_id: u32,
        elem_ty: WgslDataType,
        ptr_elem_id: u32,
        storage_class: u32,
        struct_name: []const u8,
        struct_id: u32,
    };

    const EmitCtx = struct {
        comp: *SpirvCompiler,
        wgsl: *const WgslModule,
        consts: *std.ArrayList(u32),
        fn_vars: *std.ArrayList(u32),
        body: *std.ArrayList(u32),
        locals: std.StringHashMap(LocalVar),
        bindings: std.StringHashMap(BindingInfo),
        bool_ty: u32,
        f32_ty: u32,
        u32_ty: u32,
        i32_ty: u32,
        v3u32_ty: u32,
        ptr_fn_f32: u32,
        ptr_fn_u32: u32,
        ptr_fn_i32: u32,
        ptr_fn_bool: u32,
        gl_gid_var: u32,
        gl_lid_var: u32,
        gl_wid_var: u32,
        const_u32_0: u32,
        const_u32_1: u32,
        const_bool_true: u32,
        const_bool_false: u32,
        extra_ptrs: *std.ArrayList(u32),
        returned: bool = false,

        fn typeId(self: *const EmitCtx, dt: WgslDataType) u32 {
            return switch (dt) {
                .f32_t, .array_f32 => self.f32_ty,
                .u32_t, .array_u32 => self.u32_ty,
                .i32_t, .array_i32 => self.i32_ty,
                .bool_t => self.bool_ty,
                .vec3_u32 => self.v3u32_ty,
                .struct_t => self.f32_ty,
            };
        }

        fn fnPtrTypeId(self: *const EmitCtx, dt: WgslDataType) u32 {
            return switch (dt) {
                .f32_t, .array_f32 => self.ptr_fn_f32,
                .u32_t, .array_u32, .vec3_u32 => self.ptr_fn_u32,
                .i32_t, .array_i32 => self.ptr_fn_i32,
                .bool_t => self.ptr_fn_bool,
                .struct_t => self.ptr_fn_f32,
            };
        }

        fn emitConstU32(self: *EmitCtx, val: u32) !u32 {
            const id = self.comp.allocId();
            try emitTo(self.consts, self.comp.allocator, 43, &[_]u32{ self.u32_ty, id, val });
            return id;
        }

        fn emitConstI32(self: *EmitCtx, val: i32) !u32 {
            const id = self.comp.allocId();
            try emitTo(self.consts, self.comp.allocator, 43, &[_]u32{ self.i32_ty, id, @bitCast(val) });
            return id;
        }

        fn emitConstF32(self: *EmitCtx, val: f32) !u32 {
            const id = self.comp.allocId();
            try emitTo(self.consts, self.comp.allocator, 43, &[_]u32{ self.f32_ty, id, @bitCast(val) });
            return id;
        }

        fn convertToBool(self: *EmitCtx, val: TypedVal) !u32 {
            if (val.ty == .bool_t) return val.id;
            const res_id = self.comp.allocId();
            switch (val.ty) {
                .f32_t, .array_f32 => {
                    const zero = try self.emitConstF32(0.0);
                    try emitTo(self.body, self.comp.allocator, 182, &[_]u32{ self.bool_ty, res_id, val.id, zero });
                },
                else => {
                    const zero = if (val.ty == .i32_t or val.ty == .array_i32) try self.emitConstI32(0) else self.const_u32_0;
                    try emitTo(self.body, self.comp.allocator, 171, &[_]u32{ self.bool_ty, res_id, val.id, zero });
                },
            }
            return res_id;
        }

        fn convertTo(self: *EmitCtx, val: TypedVal, target: WgslDataType) !u32 {
            if (val.ty == target) return val.id;
            if (target == .bool_t) return self.convertToBool(val);
            if (val.ty == .bool_t) {
                const as_u32 = self.comp.allocId();
                try emitTo(self.body, self.comp.allocator, 169, &[_]u32{ self.u32_ty, as_u32, val.id, self.const_u32_1, self.const_u32_0 });
                return self.convertTo(.{ .id = as_u32, .ty = .u32_t }, target);
            }
            const res_id = self.comp.allocId();
            switch (target) {
                .f32_t, .array_f32 => {
                    const op: u16 = switch (val.ty) {
                        .u32_t, .array_u32 => 112,
                        .i32_t, .array_i32 => 111,
                        else => return val.id,
                    };
                    try emitTo(self.body, self.comp.allocator, op, &[_]u32{ self.f32_ty, res_id, val.id });
                    return res_id;
                },
                .u32_t, .array_u32 => {
                    const op: u16 = switch (val.ty) {
                        .f32_t, .array_f32 => 109,
                        .i32_t, .array_i32 => 124,
                        else => return val.id,
                    };
                    try emitTo(self.body, self.comp.allocator, op, &[_]u32{ self.u32_ty, res_id, val.id });
                    return res_id;
                },
                .i32_t, .array_i32 => {
                    const op: u16 = switch (val.ty) {
                        .f32_t, .array_f32 => 110,
                        .u32_t, .array_u32 => 124,
                        else => return val.id,
                    };
                    try emitTo(self.body, self.comp.allocator, op, &[_]u32{ self.i32_ty, res_id, val.id });
                    return res_id;
                },
                else => return val.id,
            }
        }

        fn emitExpr(self: *EmitCtx, expr: *const WgslExpr) anyerror!TypedVal {
            switch (expr.*) {
                .literal_float => |f| {
                    const id = try self.emitConstF32(@floatCast(f));
                    return .{ .id = id, .ty = .f32_t };
                },
                .literal_int => |i| {
                    const id = try self.emitConstI32(@truncate(i));
                    return .{ .id = id, .ty = .i32_t };
                },
                .literal_bool => |b| {
                    return .{ .id = if (b) self.const_bool_true else self.const_bool_false, .ty = .bool_t };
                },
                .identifier => |name| {
                    if (self.locals.get(name)) |lv| {
                        const res_id = self.comp.allocId();
                        try emitTo(self.body, self.comp.allocator, 61, &[_]u32{ self.typeId(lv.ty), res_id, lv.var_id });
                        return .{ .id = res_id, .ty = lv.ty };
                    }
                    if (self.bindings.get(name)) |binfo| {
                        const ptr_id = self.comp.allocId();
                        try emitTo(self.body, self.comp.allocator, 65, &[_]u32{
                            binfo.ptr_elem_id,
                            ptr_id,
                            binfo.var_id,
                            self.const_u32_0,
                        });
                        const load_id = self.comp.allocId();
                        try emitTo(self.body, self.comp.allocator, 61, &[_]u32{ self.typeId(binfo.elem_ty), load_id, ptr_id });
                        return .{ .id = load_id, .ty = binfo.elem_ty };
                    }
                    return .{ .id = self.const_u32_0, .ty = .u32_t };
                },
                .member_access => |m| {
                    if (self.bindings.get(m.base)) |binfo| {
                        if (binfo.elem_ty == .struct_t) {
                            for (self.wgsl.structs) |sdef| {
                                if (std.mem.eql(u8, sdef.name, binfo.struct_name)) {
                                    for (sdef.fields, 0..) |fld, fidx| {
                                        if (std.mem.eql(u8, fld.name, m.member)) {
                                            const fidx_const = try self.emitConstU32(@intCast(fidx));
                                            const ptr_ty = self.comp.allocId();
                                            try emitTo(self.extra_ptrs, self.comp.allocator, 32, &[_]u32{ ptr_ty, binfo.storage_class, self.typeId(fld.data_type) });
                                            const ptr_id = self.comp.allocId();
                                            try emitTo(self.body, self.comp.allocator, 65, &[_]u32{
                                                ptr_ty,
                                                ptr_id,
                                                binfo.var_id,
                                                fidx_const,
                                            });
                                            const load_id = self.comp.allocId();
                                            try emitTo(self.body, self.comp.allocator, 61, &[_]u32{ self.typeId(fld.data_type), load_id, ptr_id });
                                            return .{ .id = load_id, .ty = fld.data_type };
                                        }
                                    }
                                }
                            }
                        }
                    }
                    const builtin_var: u32 = if (self.wgsl.entry_point.local_param_name.len > 0 and std.mem.eql(u8, m.base, self.wgsl.entry_point.local_param_name))
                        self.gl_lid_var
                    else if (self.wgsl.entry_point.workgroup_param_name.len > 0 and std.mem.eql(u8, m.base, self.wgsl.entry_point.workgroup_param_name))
                        self.gl_wid_var
                    else
                        self.gl_gid_var;
                    const vec_id = self.comp.allocId();
                    try emitTo(self.body, self.comp.allocator, 61, &[_]u32{ self.v3u32_ty, vec_id, builtin_var });
                    const comp_idx: u32 = if (std.mem.eql(u8, m.member, "x"))
                        0
                    else if (std.mem.eql(u8, m.member, "y"))
                        1
                    else
                        2;
                    const res_id = self.comp.allocId();
                    try emitTo(self.body, self.comp.allocator, 81, &[_]u32{ self.u32_ty, res_id, vec_id, comp_idx });
                    return .{ .id = res_id, .ty = .u32_t };
                },
                .array_index => |ai| {
                    const binfo = self.bindings.get(ai.array_name) orelse return error.MissingBindGroupEntry;
                    const idx_val = try self.emitExpr(ai.index_expr);
                    const idx_u32 = try self.convertTo(idx_val, .u32_t);
                    const ptr_id = self.comp.allocId();
                    try emitTo(self.body, self.comp.allocator, 65, &[_]u32{
                        binfo.ptr_elem_id,
                        ptr_id,
                        binfo.var_id,
                        self.const_u32_0,
                        idx_u32,
                    });
                    const scalar_ty: WgslDataType = switch (binfo.elem_ty) {
                        .array_u32, .u32_t => .u32_t,
                        .array_i32, .i32_t => .i32_t,
                        else => .f32_t,
                    };
                    const load_id = self.comp.allocId();
                    try emitTo(self.body, self.comp.allocator, 61, &[_]u32{ self.typeId(scalar_ty), load_id, ptr_id });
                    return .{ .id = load_id, .ty = scalar_ty };
                },
                .unary => |u| {
                    const val = try self.emitExpr(u.operand);
                    const res_id = self.comp.allocId();
                    switch (u.op) {
                        .neg => {
                            const op: u16 = if (val.ty == .f32_t) 127 else 126; // OpFNegate / OpSNegate
                            const out_ty: WgslDataType = if (val.ty == .f32_t) .f32_t else .i32_t;
                            const conv = try self.convertTo(val, out_ty);
                            try emitTo(self.body, self.comp.allocator, op, &[_]u32{ self.typeId(out_ty), res_id, conv });
                            return .{ .id = res_id, .ty = out_ty };
                        },
                        .logical_not => {
                            const bval = try self.convertToBool(val);
                            try emitTo(self.body, self.comp.allocator, 168, &[_]u32{ self.bool_ty, res_id, bval }); // OpLogicalNot
                            return .{ .id = res_id, .ty = .bool_t };
                        },
                    }
                },
                .binary => |b| {
                    const lhs = try self.emitExpr(b.lhs);
                    const rhs = try self.emitExpr(b.rhs);
                    if (b.op == .logical_and or b.op == .logical_or) {
                        const lb = try self.convertToBool(lhs);
                        const rb = try self.convertToBool(rhs);
                        const res_id = self.comp.allocId();
                        const op: u16 = if (b.op == .logical_and) 167 else 166; // OpLogicalAnd / OpLogicalOr
                        try emitTo(self.body, self.comp.allocator, op, &[_]u32{ self.bool_ty, res_id, lb, rb });
                        return .{ .id = res_id, .ty = .bool_t };
                    }
                    const common_ty: WgslDataType = if (lhs.ty == .f32_t or rhs.ty == .f32_t)
                        .f32_t
                    else if (lhs.ty == .u32_t or rhs.ty == .u32_t)
                        .u32_t
                    else
                        .i32_t;
                    const l_id = try self.convertTo(lhs, common_ty);
                    const r_id = try self.convertTo(rhs, common_ty);
                    const res_id = self.comp.allocId();
                    const is_cmp = switch (b.op) {
                        .less, .less_eq, .greater, .greater_eq, .equal, .not_equal => true,
                        else => false,
                    };
                    if (is_cmp) {
                        const cmp_op: u16 = switch (common_ty) {
                            .f32_t => switch (b.op) {
                                .less => 184,
                                .less_eq => 188,
                                .greater => 186,
                                .greater_eq => 190,
                                .equal => 180,
                                .not_equal => 182,
                                else => unreachable,
                            },
                            .u32_t => switch (b.op) {
                                .less => 176,
                                .less_eq => 178,
                                .greater => 172,
                                .greater_eq => 174,
                                .equal => 170,
                                .not_equal => 171,
                                else => unreachable,
                            },
                            else => switch (b.op) {
                                .less => 177,
                                .less_eq => 179,
                                .greater => 173,
                                .greater_eq => 175,
                                .equal => 170,
                                .not_equal => 171,
                                else => unreachable,
                            },
                        };
                        try emitTo(self.body, self.comp.allocator, cmp_op, &[_]u32{ self.bool_ty, res_id, l_id, r_id });
                        return .{ .id = res_id, .ty = .bool_t };
                    }
                    const arith_op: u16 = switch (common_ty) {
                        .f32_t => switch (b.op) {
                            .add => 129,
                            .sub => 131,
                            .mul => 133,
                            .div => 136,
                            .mod => 140,
                            else => 129,
                        },
                        .u32_t => switch (b.op) {
                            .add => 128,
                            .sub => 130,
                            .mul => 132,
                            .div => 134,
                            .mod => 137,
                            .bit_and => 199,
                            .bit_or => 197,
                            .bit_xor => 198,
                            .shl => 196,
                            .shr => 194,
                            else => unreachable,
                        },
                        else => switch (b.op) {
                            .add => 128,
                            .sub => 130,
                            .mul => 132,
                            .div => 135,
                            .mod => 138,
                            .bit_and => 199,
                            .bit_or => 197,
                            .bit_xor => 198,
                            .shl => 196,
                            .shr => 195,
                            else => unreachable,
                        },
                    };
                    try emitTo(self.body, self.comp.allocator, arith_op, &[_]u32{ self.typeId(common_ty), res_id, l_id, r_id });
                    return .{ .id = res_id, .ty = common_ty };
                },
            }
        }

        fn emitStmt(self: *EmitCtx, stmt: WgslStmt) anyerror!void {
            if (self.returned) return;
            switch (stmt) {
                .let_decl => |l| {
                    const val = try self.emitExpr(&l.init_expr);
                    const var_id = self.comp.allocId();
                    try emitTo(self.fn_vars, self.comp.allocator, 59, &[_]u32{ self.fnPtrTypeId(val.ty), var_id, 7 });
                    try emitTo(self.body, self.comp.allocator, 62, &[_]u32{ var_id, val.id });
                    try self.locals.put(l.name, .{ .var_id = var_id, .ty = val.ty });
                },
                .var_decl => |v| {
                    const val = try self.emitExpr(&v.init_expr);
                    const target_ty = v.data_type;
                    const conv = try self.convertTo(val, target_ty);
                    const var_id = self.comp.allocId();
                    try emitTo(self.fn_vars, self.comp.allocator, 59, &[_]u32{ self.fnPtrTypeId(target_ty), var_id, 7 });
                    try emitTo(self.body, self.comp.allocator, 62, &[_]u32{ var_id, conv });
                    try self.locals.put(v.name, .{ .var_id = var_id, .ty = target_ty });
                },
                .assign => |a| {
                    const val = try self.emitExpr(&a.value_expr);
                    if (a.index_expr) |idx_expr| {
                        const binfo = self.bindings.get(a.target) orelse return error.MissingBindGroupEntry;
                        const idx_val = try self.emitExpr(&idx_expr);
                        const idx_u32 = try self.convertTo(idx_val, .u32_t);
                        const ptr_id = self.comp.allocId();
                        try emitTo(self.body, self.comp.allocator, 65, &[_]u32{
                            binfo.ptr_elem_id,
                            ptr_id,
                            binfo.var_id,
                            self.const_u32_0,
                            idx_u32,
                        });
                        const conv = try self.convertTo(val, binfo.elem_ty);
                        try emitTo(self.body, self.comp.allocator, 62, &[_]u32{ ptr_id, conv });
                    } else if (self.locals.get(a.target)) |lv| {
                        const conv = try self.convertTo(val, lv.ty);
                        try emitTo(self.body, self.comp.allocator, 62, &[_]u32{ lv.var_id, conv });
                    }
                },
                .if_stmt => |is| {
                    const cond_val = try self.emitExpr(&is.condition);
                    const cond_bool = try self.convertToBool(cond_val);
                    const then_lbl = self.comp.allocId();
                    const else_lbl = self.comp.allocId();
                    const merge_lbl = self.comp.allocId();
                    const target_false = if (is.else_body.len > 0) else_lbl else merge_lbl;

                    try emitTo(self.body, self.comp.allocator, 247, &[_]u32{ merge_lbl, 0 }); // OpSelectionMerge
                    try emitTo(self.body, self.comp.allocator, 250, &[_]u32{ cond_bool, then_lbl, target_false });

                    try emitTo(self.body, self.comp.allocator, 248, &[_]u32{then_lbl});
                    self.returned = false;
                    for (is.then_body) |ts| try self.emitStmt(ts);
                    const then_ret = self.returned;
                    if (!then_ret) try emitTo(self.body, self.comp.allocator, 249, &[_]u32{merge_lbl});

                    var else_ret = false;
                    if (is.else_body.len > 0) {
                        try emitTo(self.body, self.comp.allocator, 248, &[_]u32{else_lbl});
                        self.returned = false;
                        for (is.else_body) |es| try self.emitStmt(es);
                        else_ret = self.returned;
                        if (!else_ret) try emitTo(self.body, self.comp.allocator, 249, &[_]u32{merge_lbl});
                    }

                    try emitTo(self.body, self.comp.allocator, 248, &[_]u32{merge_lbl});
                    self.returned = then_ret and (is.else_body.len > 0 and else_ret);
                },
                .for_loop => |fl| {
                    const loop_var_id = self.comp.allocId();
                    try emitTo(self.fn_vars, self.comp.allocator, 59, &[_]u32{ self.ptr_fn_u32, loop_var_id, 7 });
                    const init_id = try self.emitConstU32(@intCast(@max(0, fl.init_val)));
                    const bound_id = try self.emitConstU32(@intCast(@max(0, fl.bound_val)));
                    try emitTo(self.body, self.comp.allocator, 62, &[_]u32{ loop_var_id, init_id });
                    try self.locals.put(fl.init_var, .{ .var_id = loop_var_id, .ty = .u32_t });

                    const header_lbl = self.comp.allocId();
                    const body_lbl = self.comp.allocId();
                    const cont_lbl = self.comp.allocId();
                    const merge_lbl = self.comp.allocId();

                    try emitTo(self.body, self.comp.allocator, 249, &[_]u32{header_lbl});
                    try emitTo(self.body, self.comp.allocator, 248, &[_]u32{header_lbl});
                    const cur_val = self.comp.allocId();
                    try emitTo(self.body, self.comp.allocator, 61, &[_]u32{ self.u32_ty, cur_val, loop_var_id });
                    const cond_id = self.comp.allocId();
                    try emitTo(self.body, self.comp.allocator, 176, &[_]u32{ self.bool_ty, cond_id, cur_val, bound_id });
                    try emitTo(self.body, self.comp.allocator, 246, &[_]u32{ merge_lbl, cont_lbl, 0 });
                    try emitTo(self.body, self.comp.allocator, 250, &[_]u32{ cond_id, body_lbl, merge_lbl });

                    try emitTo(self.body, self.comp.allocator, 248, &[_]u32{body_lbl});
                    for (fl.body) |bs| try self.emitStmt(bs);
                    if (!self.returned) try emitTo(self.body, self.comp.allocator, 249, &[_]u32{cont_lbl});
                    try emitTo(self.body, self.comp.allocator, 248, &[_]u32{cont_lbl});
                    const cur2 = self.comp.allocId();
                    try emitTo(self.body, self.comp.allocator, 61, &[_]u32{ self.u32_ty, cur2, loop_var_id });
                    const inc_val = self.comp.allocId();
                    try emitTo(self.body, self.comp.allocator, 128, &[_]u32{ self.u32_ty, inc_val, cur2, self.const_u32_1 });
                    try emitTo(self.body, self.comp.allocator, 62, &[_]u32{ loop_var_id, inc_val });
                    try emitTo(self.body, self.comp.allocator, 249, &[_]u32{header_lbl});

                    try emitTo(self.body, self.comp.allocator, 248, &[_]u32{merge_lbl});
                    self.returned = false;
                },
                .return_stmt => {
                    try emitTo(self.body, self.comp.allocator, 253, &.{});
                    self.returned = true;
                },
            }
        }
    };

    /// Compiles parsed WGSL AST into valid Khronos SPIR-V 1.5 compute bytecode
    pub fn compileWgsl(self: *SpirvCompiler, wgsl: *const WgslModule) ![]const u8 {
        self.words.clearRetainingCapacity();
        self.next_id = 1;

        const entry_id = self.allocId();
        const void_ty = self.allocId();
        const fn_ty = self.allocId();
        const label_id = self.allocId();
        const bool_ty = self.allocId();
        const f32_ty = self.allocId();
        const u32_ty = self.allocId();
        const i32_ty = self.allocId();
        const v3u32_ty = self.allocId();
        const ptr_input_v3u32 = self.allocId();
        const gl_gid_var = self.allocId();
        const gl_lid_var = self.allocId();
        const gl_wid_var = self.allocId();
        const ptr_fn_f32 = self.allocId();
        const ptr_fn_u32 = self.allocId();
        const ptr_fn_i32 = self.allocId();
        const ptr_fn_bool = self.allocId();
        const const_u32_0 = self.allocId();
        const const_u32_1 = self.allocId();
        const const_bool_true = self.allocId();
        const const_bool_false = self.allocId();

        const rarr_ids = try self.allocator.alloc(u32, wgsl.bindings.len);
        defer self.allocator.free(rarr_ids);
        const struct_ids = try self.allocator.alloc(u32, wgsl.bindings.len);
        defer self.allocator.free(struct_ids);
        const ptr_ids = try self.allocator.alloc(u32, wgsl.bindings.len);
        defer self.allocator.free(ptr_ids);
        const ptr_elem_ids = try self.allocator.alloc(u32, wgsl.bindings.len);
        defer self.allocator.free(ptr_elem_ids);
        const var_ids = try self.allocator.alloc(u32, wgsl.bindings.len);
        defer self.allocator.free(var_ids);

        for (0..wgsl.bindings.len) |idx| {
            rarr_ids[idx] = self.allocId();
            struct_ids[idx] = self.allocId();
            ptr_ids[idx] = self.allocId();
            ptr_elem_ids[idx] = self.allocId();
            var_ids[idx] = self.allocId();
        }

        var extra_consts = std.ArrayList(u32).empty;
        defer extra_consts.deinit(self.allocator);
        var extra_ptrs = std.ArrayList(u32).empty;
        defer extra_ptrs.deinit(self.allocator);
        var fn_vars = std.ArrayList(u32).empty;
        defer fn_vars.deinit(self.allocator);
        var body_words = std.ArrayList(u32).empty;
        defer body_words.deinit(self.allocator);

        var ctx = EmitCtx{
            .comp = self,
            .wgsl = wgsl,
            .consts = &extra_consts,
            .fn_vars = &fn_vars,
            .body = &body_words,
            .locals = std.StringHashMap(LocalVar).init(self.allocator),
            .bindings = std.StringHashMap(BindingInfo).init(self.allocator),
            .bool_ty = bool_ty,
            .f32_ty = f32_ty,
            .u32_ty = u32_ty,
            .i32_ty = i32_ty,
            .v3u32_ty = v3u32_ty,
            .ptr_fn_f32 = ptr_fn_f32,
            .ptr_fn_u32 = ptr_fn_u32,
            .ptr_fn_i32 = ptr_fn_i32,
            .ptr_fn_bool = ptr_fn_bool,
            .gl_gid_var = gl_gid_var,
            .gl_lid_var = gl_lid_var,
            .gl_wid_var = gl_wid_var,
            .const_u32_0 = const_u32_0,
            .const_u32_1 = const_u32_1,
            .const_bool_true = const_bool_true,
            .const_bool_false = const_bool_false,
            .extra_ptrs = &extra_ptrs,
        };
        defer ctx.locals.deinit();
        defer ctx.bindings.deinit();

        for (wgsl.bindings, 0..) |b, idx| {
            const sc: u32 = if (b.address_space == .uniform) 2 else 12;
            try ctx.bindings.put(b.name, .{
                .var_id = var_ids[idx],
                .elem_ty = b.element_type,
                .ptr_elem_id = ptr_elem_ids[idx],
                .storage_class = sc,
                .struct_name = b.struct_name,
                .struct_id = struct_ids[idx],
            });
        }

        for (wgsl.entry_point.statements) |stmt| {
            try ctx.emitStmt(stmt);
        }
        if (!ctx.returned) {
            try emitTo(&body_words, self.allocator, 253, &.{});
        }

        const bound_id = self.next_id;

        try self.words.append(self.allocator, SPIRV_MAGIC);
        try self.words.append(self.allocator, SPIRV_1_5_VERSION);
        try self.words.append(self.allocator, 0x5A59474F);
        try self.words.append(self.allocator, bound_id);
        try self.words.append(self.allocator, 0);

        try emitTo(&self.words, self.allocator, 17, &[_]u32{1}); // OpCapability Shader
        try emitTo(&self.words, self.allocator, 14, &[_]u32{ 0, 1 }); // OpMemoryModel

        {
            const name_words = (wgsl.entry_point.name.len / 4) + 1;
            const total_words: u16 = @intCast(3 + name_words + 3 + var_ids.len);
            try self.words.append(self.allocator, (@as(u32, total_words) << 16) | 15);
            try self.words.append(self.allocator, 5);
            try self.words.append(self.allocator, entry_id);
            try self.appendLiteralString(wgsl.entry_point.name);
            try self.words.append(self.allocator, gl_gid_var);
            try self.words.append(self.allocator, gl_lid_var);
            try self.words.append(self.allocator, gl_wid_var);
            try self.words.appendSlice(self.allocator, var_ids);
        }

        try emitTo(&self.words, self.allocator, 16, &[_]u32{
            entry_id,
            17,
            wgsl.entry_point.workgroup_size[0],
            wgsl.entry_point.workgroup_size[1],
            wgsl.entry_point.workgroup_size[2],
        });

        try emitTo(&self.words, self.allocator, 71, &[_]u32{ gl_gid_var, 11, 28 }); // GlobalInvocationId
        try emitTo(&self.words, self.allocator, 71, &[_]u32{ gl_lid_var, 11, 27 }); // LocalInvocationId
        try emitTo(&self.words, self.allocator, 71, &[_]u32{ gl_wid_var, 11, 26 }); // WorkgroupId

        for (wgsl.bindings, 0..) |b, idx| {
            if (b.element_type == .array_f32 or b.element_type == .array_u32 or b.element_type == .array_i32) {
                try emitTo(&self.words, self.allocator, 71, &[_]u32{ rarr_ids[idx], 6, 4 });
                try emitTo(&self.words, self.allocator, 71, &[_]u32{ struct_ids[idx], 2 });
                try emitTo(&self.words, self.allocator, 72, &[_]u32{ struct_ids[idx], 0, 35, 0 });
            } else if (b.element_type == .struct_t) {
                try emitTo(&self.words, self.allocator, 71, &[_]u32{ struct_ids[idx], 2 });
                for (wgsl.structs) |sdef| {
                    if (std.mem.eql(u8, sdef.name, b.struct_name)) {
                        for (sdef.fields, 0..) |fld, fidx| {
                            try emitTo(&self.words, self.allocator, 72, &[_]u32{ struct_ids[idx], @intCast(fidx), 35, @intCast(fld.offset_bytes) });
                        }
                    }
                }
            } else {
                try emitTo(&self.words, self.allocator, 71, &[_]u32{ struct_ids[idx], 2 });
                try emitTo(&self.words, self.allocator, 72, &[_]u32{ struct_ids[idx], 0, 35, 0 });
            }
            if (b.access == .read_only and b.address_space == .storage) {
                try emitTo(&self.words, self.allocator, 71, &[_]u32{ var_ids[idx], 24 });
            }
            try emitTo(&self.words, self.allocator, 71, &[_]u32{ var_ids[idx], 34, b.group });
            try emitTo(&self.words, self.allocator, 71, &[_]u32{ var_ids[idx], 33, b.binding });
        }

        try emitTo(&self.words, self.allocator, 19, &[_]u32{void_ty});
        try emitTo(&self.words, self.allocator, 33, &[_]u32{ fn_ty, void_ty });
        try emitTo(&self.words, self.allocator, 20, &[_]u32{bool_ty});
        try emitTo(&self.words, self.allocator, 22, &[_]u32{ f32_ty, 32 });
        try emitTo(&self.words, self.allocator, 21, &[_]u32{ u32_ty, 32, 0 });
        try emitTo(&self.words, self.allocator, 21, &[_]u32{ i32_ty, 32, 1 });
        try emitTo(&self.words, self.allocator, 23, &[_]u32{ v3u32_ty, u32_ty, 3 });
        try emitTo(&self.words, self.allocator, 32, &[_]u32{ ptr_input_v3u32, 1, v3u32_ty });
        try emitTo(&self.words, self.allocator, 32, &[_]u32{ ptr_fn_f32, 7, f32_ty });
        try emitTo(&self.words, self.allocator, 32, &[_]u32{ ptr_fn_u32, 7, u32_ty });
        try emitTo(&self.words, self.allocator, 32, &[_]u32{ ptr_fn_i32, 7, i32_ty });
        try emitTo(&self.words, self.allocator, 32, &[_]u32{ ptr_fn_bool, 7, bool_ty });
        try emitTo(&self.words, self.allocator, 43, &[_]u32{ u32_ty, const_u32_0, 0 });
        try emitTo(&self.words, self.allocator, 43, &[_]u32{ u32_ty, const_u32_1, 1 });
        try emitTo(&self.words, self.allocator, 41, &[_]u32{ bool_ty, const_bool_true });
        try emitTo(&self.words, self.allocator, 42, &[_]u32{ bool_ty, const_bool_false });
        try self.words.appendSlice(self.allocator, extra_consts.items);
        try self.words.appendSlice(self.allocator, extra_ptrs.items);

        try emitTo(&self.words, self.allocator, 59, &[_]u32{ ptr_input_v3u32, gl_gid_var, 1 });
        try emitTo(&self.words, self.allocator, 59, &[_]u32{ ptr_input_v3u32, gl_lid_var, 1 });
        try emitTo(&self.words, self.allocator, 59, &[_]u32{ ptr_input_v3u32, gl_wid_var, 1 });

        for (wgsl.bindings, 0..) |b, idx| {
            const sc: u32 = if (b.address_space == .uniform) 2 else 12;
            const elem_ty = ctx.typeId(b.element_type);
            if (b.element_type == .array_f32 or b.element_type == .array_u32 or b.element_type == .array_i32) {
                try emitTo(&self.words, self.allocator, 29, &[_]u32{ rarr_ids[idx], elem_ty });
                try emitTo(&self.words, self.allocator, 30, &[_]u32{ struct_ids[idx], rarr_ids[idx] });
                try emitTo(&self.words, self.allocator, 32, &[_]u32{ ptr_ids[idx], sc, struct_ids[idx] });
                try emitTo(&self.words, self.allocator, 32, &[_]u32{ ptr_elem_ids[idx], sc, elem_ty });
            } else if (b.element_type == .struct_t) {
                var member_tys = std.ArrayList(u32).empty;
                defer member_tys.deinit(self.allocator);
                try member_tys.append(self.allocator, struct_ids[idx]);
                for (wgsl.structs) |sdef| {
                    if (std.mem.eql(u8, sdef.name, b.struct_name)) {
                        for (sdef.fields) |fld| {
                            try member_tys.append(self.allocator, ctx.typeId(fld.data_type));
                        }
                    }
                }
                if (member_tys.items.len == 1) try member_tys.append(self.allocator, f32_ty);
                try emitTo(&self.words, self.allocator, 30, member_tys.items);
                try emitTo(&self.words, self.allocator, 32, &[_]u32{ ptr_ids[idx], sc, struct_ids[idx] });
                try emitTo(&self.words, self.allocator, 32, &[_]u32{ ptr_elem_ids[idx], sc, f32_ty });
            } else {
                try emitTo(&self.words, self.allocator, 30, &[_]u32{ struct_ids[idx], elem_ty });
                try emitTo(&self.words, self.allocator, 32, &[_]u32{ ptr_ids[idx], sc, struct_ids[idx] });
                try emitTo(&self.words, self.allocator, 32, &[_]u32{ ptr_elem_ids[idx], sc, elem_ty });
            }
            try emitTo(&self.words, self.allocator, 59, &[_]u32{ ptr_ids[idx], var_ids[idx], sc });
        }

        try emitTo(&self.words, self.allocator, 54, &[_]u32{ void_ty, entry_id, 0, fn_ty });
        try emitTo(&self.words, self.allocator, 248, &[_]u32{label_id});
        try self.words.appendSlice(self.allocator, fn_vars.items);
        try self.words.appendSlice(self.allocator, body_words.items);
        try emitTo(&self.words, self.allocator, 56, &.{});

        return std.mem.sliceAsBytes(self.words.items);
    }
};
