//! engine.zig — WebGPU compute shader execution engine and zero-copy bridge

const std = @import("std");
const vm = @import("../../vm.zig");
const ast = @import("ast.zig");
const parser_mod = @import("parser.zig");
const spirv_mod = @import("spirv.zig");
const types_mod = @import("types.zig");
const vulkan_compute = @import("../vulkan_compute.zig");

const WgslParser = parser_mod.WgslParser;
const WgslModule = ast.WgslModule;
const WgslExpr = ast.WgslExpr;
const SpirvCompiler = spirv_mod.SpirvCompiler;
const WebGpuComputePipeline = types_mod.WebGpuComputePipeline;
const WebGpuBindGroup = types_mod.WebGpuBindGroup;

pub const BindingKey = struct {
    group: u32,
    binding: u32,
};

pub const BufferBacking = union(enum) {
    guest_mem: struct {
        mem: []u8,
        base_addr: usize,
        byte_len: usize,
    },
    host_f32: []f32,
};

const WgslVal = union(enum) {
    f: f32,
    u: u32,
    i: i32,

    fn isTruthy(self: @This()) bool {
        return switch (self) {
            .u => |v| v != 0,
            .i => |v| v != 0,
            .f => |v| v != 0.0,
        };
    }

    fn asF32(self: @This()) f32 {
        return switch (self) {
            .f => |v| v,
            .u => |v| @floatFromInt(v),
            .i => |v| @floatFromInt(v),
        };
    }

    fn asU32(self: @This()) !u32 {
        return switch (self) {
            .u => |v| v,
            .i => |v| if (v < 0) return error.MemoryOutOfBounds else @intCast(v),
            .f => |v| blk: {
                if (!std.math.isFinite(v) or v < 0.0) return error.MemoryOutOfBounds;
                const max_u32_f: f32 = @floatFromInt(std.math.maxInt(u32));
                if (v > max_u32_f) return error.MemoryOutOfBounds;
                break :blk @intFromFloat(v);
            },
        };
    }

    fn asI32(self: @This()) !i32 {
        return switch (self) {
            .i => |v| v,
            .u => |v| @bitCast(v),
            .f => |v| blk: {
                if (!std.math.isFinite(v)) return error.ArithmeticError;
                const min_i32_f: f32 = @floatFromInt(std.math.minInt(i32));
                const max_i32_f: f32 = @floatFromInt(std.math.maxInt(i32));
                if (v < min_i32_f or v > max_i32_f) return error.ArithmeticError;
                break :blk @intFromFloat(v);
            },
        };
    }
};

const MAX_WORKGROUPS_PER_DIM: u32 = 65535;
const MAX_COMPUTE_INVOCATIONS: u64 = 1_048_576;
const MAX_LOOP_ITERS: u64 = 1_000_000;

const EvalContext = struct {
    vars: std.StringHashMap(WgslVal),
    buf_map: *const std.AutoHashMap(BindingKey, BufferBacking),
    ast_ref: *const WgslModule,

    fn getBinding(self: *@This(), name: []const u8) ?ast.WgslBufferBinding {
        for (self.ast_ref.bindings) |b| {
            if (std.mem.eql(u8, b.name, name)) return b;
        }
        return null;
    }

    fn findStructField(self: *@This(), struct_name: []const u8, member: []const u8) ?ast.WgslStructField {
        for (self.ast_ref.structs) |sdef| {
            if (std.mem.eql(u8, sdef.name, struct_name)) {
                for (sdef.fields) |fld| {
                    if (std.mem.eql(u8, fld.name, member)) return fld;
                }
            }
        }
        return null;
    }

    fn readWord(self: *@This(), binding: ast.WgslBufferBinding, byte_off: usize, dt: ast.WgslDataType) !WgslVal {
        const backing = self.buf_map.get(.{ .group = binding.group, .binding = binding.binding }) orelse return error.MissingBindGroupEntry;
        const end = std.math.add(usize, byte_off, 4) catch return error.MemoryOutOfBounds;
        const raw_u32: u32 = switch (backing) {
            .guest_mem => |gm| blk: {
                if (end > gm.byte_len) return error.MemoryOutOfBounds;
                const abs_off = std.math.add(usize, gm.base_addr, byte_off) catch return error.MemoryOutOfBounds;
                if (abs_off > gm.mem.len or gm.mem.len - abs_off < 4) return error.MemoryOutOfBounds;
                break :blk std.mem.readInt(u32, gm.mem[abs_off..][0..4], .little);
            },
            .host_f32 => |hf| blk: {
                if (byte_off % 4 != 0) return error.MemoryOutOfBounds;
                const elem_idx = byte_off / 4;
                if (elem_idx >= hf.len) return error.MemoryOutOfBounds;
                break :blk @bitCast(hf[elem_idx]);
            },
        };
        return switch (dt) {
            .array_u32, .u32_t, .bool_t => .{ .u = raw_u32 },
            .array_i32, .i32_t => .{ .i = @bitCast(raw_u32) },
            else => .{ .f = @bitCast(raw_u32) },
        };
    }

    fn writeWord(self: *@This(), binding: ast.WgslBufferBinding, byte_off: usize, val: WgslVal) !void {
        if (binding.address_space == .uniform or binding.access != .read_write) {
            return error.ReadOnlyBufferWrite;
        }
        const backing = self.buf_map.get(.{ .group = binding.group, .binding = binding.binding }) orelse return error.MissingBindGroupEntry;
        const raw_u32: u32 = switch (binding.element_type) {
            .array_u32, .u32_t => try val.asU32(),
            .array_i32, .i32_t => @bitCast(try val.asI32()),
            else => @bitCast(val.asF32()),
        };
        const end = std.math.add(usize, byte_off, 4) catch return error.MemoryOutOfBounds;
        switch (backing) {
            .guest_mem => |gm| {
                if (end > gm.byte_len) return error.MemoryOutOfBounds;
                const abs_off = std.math.add(usize, gm.base_addr, byte_off) catch return error.MemoryOutOfBounds;
                if (abs_off > gm.mem.len or gm.mem.len - abs_off < 4) return error.MemoryOutOfBounds;
                std.mem.writeInt(u32, gm.mem[abs_off..][0..4], raw_u32, .little);
            },
            .host_f32 => |hf| {
                if (byte_off % 4 != 0) return error.MemoryOutOfBounds;
                const elem_idx = byte_off / 4;
                if (elem_idx >= hf.len) return error.MemoryOutOfBounds;
                hf[elem_idx] = @bitCast(raw_u32);
            },
        }
    }

    fn evalExpr(self: *@This(), expr: *const WgslExpr) anyerror!WgslVal {
        switch (expr.*) {
            .literal_float => |f| return .{ .f = @floatCast(f) },
            .literal_int => |i| return .{ .i = @truncate(i) },
            .literal_bool => |b| return .{ .u = if (b) 1 else 0 },
            .identifier => |id| {
                if (self.vars.get(id)) |v| return v;
                if (self.getBinding(id)) |b| {
                    return try self.readWord(b, 0, b.element_type);
                }
                return .{ .f = 0.0 };
            },
            .member_access => |m| {
                if (self.getBinding(m.base)) |b| {
                    if (b.element_type == .struct_t) {
                        const fld = self.findStructField(b.struct_name, m.member) orelse return error.MissingBindGroupEntry;
                        return try self.readWord(b, fld.offset_bytes, fld.data_type);
                    }
                }
                const prefix: []const u8 = if (self.ast_ref.entry_point.local_param_name.len > 0 and std.mem.eql(u8, m.base, self.ast_ref.entry_point.local_param_name))
                    "lid."
                else if (self.ast_ref.entry_point.workgroup_param_name.len > 0 and std.mem.eql(u8, m.base, self.ast_ref.entry_point.workgroup_param_name))
                    "wid."
                else
                    "id.";
                if (std.mem.eql(u8, m.member, "x")) return self.vars.get(if (prefix[0] == 'l') "lid.x" else if (prefix[0] == 'w') "wid.x" else "id.x") orelse .{ .u = 0 };
                if (std.mem.eql(u8, m.member, "y")) return self.vars.get(if (prefix[0] == 'l') "lid.y" else if (prefix[0] == 'w') "wid.y" else "id.y") orelse .{ .u = 0 };
                if (std.mem.eql(u8, m.member, "z")) return self.vars.get(if (prefix[0] == 'l') "lid.z" else if (prefix[0] == 'w') "wid.z" else "id.z") orelse .{ .u = 0 };
                return .{ .u = 0 };
            },
            .array_index => |ai| {
                const binding = self.getBinding(ai.array_name) orelse return error.MissingBindGroupEntry;
                const idx_val = try self.evalExpr(ai.index_expr);
                const idx_u32 = try idx_val.asU32();
                const rel_off = std.math.mul(usize, idx_u32, 4) catch return error.MemoryOutOfBounds;
                return try self.readWord(binding, rel_off, binding.element_type);
            },
            .unary => |u| {
                const v = try self.evalExpr(u.operand);
                return switch (u.op) {
                    .neg => switch (v) {
                        .f => |fv| .{ .f = -fv },
                        .i => |iv| .{ .i = -%iv },
                        .u => |uv| .{ .i = -%@as(i32, @bitCast(uv)) },
                    },
                    .logical_not => .{ .u = if (v.isTruthy()) 0 else 1 },
                };
            },
            .binary => |b| {
                if (b.op == .logical_and) {
                    const lhs = try self.evalExpr(b.lhs);
                    if (!lhs.isTruthy()) return .{ .u = 0 };
                    const rhs = try self.evalExpr(b.rhs);
                    return .{ .u = if (rhs.isTruthy()) 1 else 0 };
                }
                if (b.op == .logical_or) {
                    const lhs = try self.evalExpr(b.lhs);
                    if (lhs.isTruthy()) return .{ .u = 1 };
                    const rhs = try self.evalExpr(b.rhs);
                    return .{ .u = if (rhs.isTruthy()) 1 else 0 };
                }

                const lhs = try self.evalExpr(b.lhs);
                const rhs = try self.evalExpr(b.rhs);
                if (lhs == .f or rhs == .f) {
                    const l = lhs.asF32();
                    const r = rhs.asF32();
                    return switch (b.op) {
                        .add => .{ .f = l + r },
                        .sub => .{ .f = l - r },
                        .mul => .{ .f = l * r },
                        .div => .{ .f = if (r != 0) l / r else 0 },
                        .mod => .{ .f = if (r != 0) @rem(l, r) else 0 },
                        .less => .{ .u = if (l < r) 1 else 0 },
                        .less_eq => .{ .u = if (l <= r) 1 else 0 },
                        .greater => .{ .u = if (l > r) 1 else 0 },
                        .greater_eq => .{ .u = if (l >= r) 1 else 0 },
                        .equal => .{ .u = if (l == r) 1 else 0 },
                        .not_equal => .{ .u = if (l != r) 1 else 0 },
                        else => .{ .u = 0 },
                    };
                }
                if (lhs == .u or rhs == .u) {
                    const l: u32 = switch (lhs) {
                        .u => |v| v,
                        .i => |v| @bitCast(v),
                        .f => unreachable,
                    };
                    const r: u32 = switch (rhs) {
                        .u => |v| v,
                        .i => |v| @bitCast(v),
                        .f => unreachable,
                    };
                    const sh: u5 = @truncate(r);
                    return switch (b.op) {
                        .add => .{ .u = l +% r },
                        .sub => .{ .u = l -% r },
                        .mul => .{ .u = l *% r },
                        .div => .{ .u = if (r != 0) l / r else 0 },
                        .mod => .{ .u = if (r != 0) l % r else 0 },
                        .bit_and => .{ .u = l & r },
                        .bit_or => .{ .u = l | r },
                        .bit_xor => .{ .u = l ^ r },
                        .shl => .{ .u = l << sh },
                        .shr => .{ .u = l >> sh },
                        .less => .{ .u = if (l < r) 1 else 0 },
                        .less_eq => .{ .u = if (l <= r) 1 else 0 },
                        .greater => .{ .u = if (l > r) 1 else 0 },
                        .greater_eq => .{ .u = if (l >= r) 1 else 0 },
                        .equal => .{ .u = if (l == r) 1 else 0 },
                        .not_equal => .{ .u = if (l != r) 1 else 0 },
                        else => .{ .u = 0 },
                    };
                }
                const l = lhs.i;
                const r = rhs.i;
                const sh: u5 = @truncate(@as(u32, @bitCast(r)));
                return switch (b.op) {
                    .add => .{ .i = l +% r },
                    .sub => .{ .i = l -% r },
                    .mul => .{ .i = l *% r },
                    .div => .{ .i = if (r != 0) @divTrunc(l, r) else 0 },
                    .mod => .{ .i = if (r != 0) @rem(l, r) else 0 },
                    .bit_and => .{ .i = l & r },
                    .bit_or => .{ .i = l | r },
                    .bit_xor => .{ .i = l ^ r },
                    .shl => .{ .i = l << sh },
                    .shr => .{ .i = l >> sh },
                    .less => .{ .u = if (l < r) 1 else 0 },
                    .less_eq => .{ .u = if (l <= r) 1 else 0 },
                    .greater => .{ .u = if (l > r) 1 else 0 },
                    .greater_eq => .{ .u = if (l >= r) 1 else 0 },
                    .equal => .{ .u = if (l == r) 1 else 0 },
                    .not_equal => .{ .u = if (l != r) 1 else 0 },
                    else => .{ .u = 0 },
                };
            },
        }
    }

    fn execStmt(self: *@This(), stmt: ast.WgslStmt) anyerror!bool {
        switch (stmt) {
            .let_decl => |l| {
                const val = try self.evalExpr(&l.init_expr);
                try self.vars.put(l.name, val);
            },
            .var_decl => |v| {
                const val = try self.evalExpr(&v.init_expr);
                try self.vars.put(v.name, val);
            },
            .assign => |a| {
                const val = try self.evalExpr(&a.value_expr);
                if (a.index_expr) |idx_expr| {
                    const binding = self.getBinding(a.target) orelse return error.MissingBindGroupEntry;
                    const idx_val = try self.evalExpr(&idx_expr);
                    const idx_u32 = try idx_val.asU32();
                    const rel_off = std.math.mul(usize, idx_u32, 4) catch return error.MemoryOutOfBounds;
                    try self.writeWord(binding, rel_off, val);
                } else {
                    try self.vars.put(a.target, val);
                }
            },
            .if_stmt => |is| {
                const cond = try self.evalExpr(&is.condition);
                const branch = if (cond.isTruthy()) is.then_body else is.else_body;
                for (branch) |bs| {
                    if (try self.execStmt(bs)) return true;
                }
            },
            .for_loop => |fl| {
                var k = fl.init_val;
                var iters: u64 = 0;
                while (k < fl.bound_val) {
                    if (iters >= MAX_LOOP_ITERS) return error.LoopIterationLimitExceeded;
                    iters += 1;
                    try self.vars.put(fl.init_var, .{ .i = @truncate(k) });
                    for (fl.body) |body_stmt| {
                        if (try self.execStmt(body_stmt)) return true;
                    }
                    k = std.math.add(i64, k, 1) catch break;
                }
            },
            .return_stmt => return true,
        }
        return false;
    }
};

fn executeAst(
    allocator: std.mem.Allocator,
    ast_module: *const WgslModule,
    buf_map: *const std.AutoHashMap(BindingKey, BufferBacking),
    x: u32,
    y: u32,
    z: u32,
) !u64 {
    if (x == 0 or y == 0 or z == 0 or x > MAX_WORKGROUPS_PER_DIM or y > MAX_WORKGROUPS_PER_DIM or z > MAX_WORKGROUPS_PER_DIM) {
        return error.WorkgroupsExceedHardwareLimit;
    }

    const wg_x = ast_module.entry_point.workgroup_size[0];
    const wg_y = ast_module.entry_point.workgroup_size[1];
    const wg_z = ast_module.entry_point.workgroup_size[2];
    if (wg_x == 0 or wg_y == 0 or wg_z == 0) return error.InvalidWorkgroupSize;

    const total_x = try std.math.mul(u32, x, wg_x);
    const total_y = try std.math.mul(u32, y, wg_y);
    const total_z = try std.math.mul(u32, z, wg_z);
    const total_xy = try std.math.mul(u64, total_x, total_y);
    const total_invocations = try std.math.mul(u64, total_xy, total_z);
    if (total_invocations > MAX_COMPUTE_INVOCATIONS) {
        return error.WorkgroupsExceedHardwareLimit;
    }

    var eval_ctx = EvalContext{
        .vars = std.StringHashMap(WgslVal).init(allocator),
        .buf_map = buf_map,
        .ast_ref = ast_module,
    };
    defer eval_ctx.vars.deinit();

    var gz: u32 = 0;
    while (gz < total_z) : (gz += 1) {
        var gy: u32 = 0;
        while (gy < total_y) : (gy += 1) {
            var gx: u32 = 0;
            while (gx < total_x) : (gx += 1) {
                eval_ctx.vars.clearRetainingCapacity();
                try eval_ctx.vars.put("id.x", .{ .u = gx });
                try eval_ctx.vars.put("id.y", .{ .u = gy });
                try eval_ctx.vars.put("id.z", .{ .u = gz });
                try eval_ctx.vars.put("lid.x", .{ .u = gx % wg_x });
                try eval_ctx.vars.put("lid.y", .{ .u = gy % wg_y });
                try eval_ctx.vars.put("lid.z", .{ .u = gz % wg_z });
                try eval_ctx.vars.put("wid.x", .{ .u = gx / wg_x });
                try eval_ctx.vars.put("wid.y", .{ .u = gy / wg_y });
                try eval_ctx.vars.put("wid.z", .{ .u = gz / wg_z });
                try eval_ctx.vars.put(ast_module.entry_point.param_name, .{ .u = gx });

                for (ast_module.entry_point.statements) |stmt| {
                    if (try eval_ctx.execStmt(stmt)) break;
                }
            }
        }
    }
    return total_invocations;
}

pub fn executeComputeOnHostBuffers(
    allocator: std.mem.Allocator,
    wgsl_code: []const u8,
    host_buffers: *const std.AutoHashMap(BindingKey, []f32),
    x: u32,
    y: u32,
    z: u32,
) !u64 {
    var parser = try WgslParser.init(allocator, wgsl_code);
    var ast_module = try parser.parseModule();
    defer ast_module.deinit();

    var buf_map = std.AutoHashMap(BindingKey, BufferBacking).init(allocator);
    defer buf_map.deinit();
    var it = host_buffers.iterator();
    while (it.next()) |kv| {
        try buf_map.put(kv.key_ptr.*, .{ .host_f32 = kv.value_ptr.* });
    }

    return try executeAst(allocator, &ast_module, &buf_map, x, y, z);
}

fn findAstBinding(ast_module: *const WgslModule, name: []const u8) ?ast.WgslBufferBinding {
    for (ast_module.bindings) |b| {
        if (std.mem.eql(u8, b.name, name)) return b;
    }
    return null;
}

fn validateStmtsBufferAccess(ast_module: *const WgslModule, stmts: []const ast.WgslStmt) !void {
    for (stmts) |stmt| {
        switch (stmt) {
            .assign => |a| {
                if (a.index_expr != null) {
                    const binding = findAstBinding(ast_module, a.target) orelse return error.MissingBindGroupEntry;
                    if (binding.address_space == .uniform or binding.access != .read_write) {
                        return error.ReadOnlyBufferWrite;
                    }
                }
            },
            .if_stmt => |is| {
                try validateStmtsBufferAccess(ast_module, is.then_body);
                try validateStmtsBufferAccess(ast_module, is.else_body);
            },
            .for_loop => |fl| {
                try validateStmtsBufferAccess(ast_module, fl.body);
            },
            else => {},
        }
    }
}

pub fn validateAstBufferAccess(ast_module: *const WgslModule) !void {
    try validateStmtsBufferAccess(ast_module, ast_module.entry_point.statements);
}

fn tryExecuteVulkanLinearMem(
    allocator: std.mem.Allocator,
    ast_module: *const WgslModule,
    spirv_bytes: []const u8,
    buf_map: *const std.AutoHashMap(BindingKey, BufferBacking),
    x: u32,
    y: u32,
    z: u32,
) !vulkan_compute.DeviceInfo {
    try validateAstBufferAccess(ast_module);
    if (ast_module.bindings.len == 0) return error.InvalidArgument;

    const vk_bindings = try allocator.alloc(vulkan_compute.ComputeBinding, ast_module.bindings.len);
    defer allocator.free(vk_bindings);

    for (ast_module.bindings, 0..) |wb, idx| {
        const backing = buf_map.get(.{ .group = wb.group, .binding = wb.binding }) orelse return error.MissingBindGroupEntry;
        switch (backing) {
            .guest_mem => |gm| {
                const end = std.math.add(usize, gm.base_addr, gm.byte_len) catch return error.MemoryOutOfBounds;
                if (end > gm.mem.len) return error.MemoryOutOfBounds;
                vk_bindings[idx] = .{
                    .group = wb.group,
                    .binding = wb.binding,
                    .is_uniform = (wb.address_space == .uniform),
                    .data = gm.mem[gm.base_addr..end],
                };
            },
            .host_f32 => |hf| {
                vk_bindings[idx] = .{
                    .group = wb.group,
                    .binding = wb.binding,
                    .is_uniform = (wb.address_space == .uniform),
                    .data = std.mem.sliceAsBytes(hf),
                };
            },
        }
    }

    return try vulkan_compute.executeSpirvCompute(allocator, spirv_bytes, ast_module.entry_point.name, vk_bindings, x, y, z);
}

pub fn executeComputeMultiGroup(
    store: *vm.Store,
    pipeline: *WebGpuComputePipeline,
    bind_groups: []const ?*WebGpuBindGroup,
    x: u32,
    y: u32,
    z: u32,
) !void {
    const allocator = pipeline.allocator;
    const shader = pipeline.shader;

    var parser = try WgslParser.init(allocator, shader.wgsl_code);
    var ast_module = try parser.parseModule();
    defer ast_module.deinit();

    var spirv_gen = SpirvCompiler.init(allocator);
    defer spirv_gen.deinit();
    const spirv_bytes = try spirv_gen.compileWgsl(&ast_module);

    if (spirv_bytes.len < 20) return error.InvalidSpirvBytecode;
    const magic = std.mem.readInt(u32, spirv_bytes[0..4], .little);
    if (magic != SpirvCompiler.SPIRV_MAGIC) return error.InvalidSpirvBytecode;

    {
        shader.mutex.lock();
        defer shader.mutex.unlock();
        if (shader.spirv_bytecode.len == 0) {
            shader.spirv_bytecode = try shader.allocator.dupe(u8, spirv_bytes);
        }
    }

    if (store.mems.items.len == 0) return error.MemoryOutOfBounds;
    const mem_inst = &store.mems.items[0];
    mem_inst.shared_state.rwlock.lockShared();
    defer mem_inst.shared_state.rwlock.unlockShared();
    const mem_data = mem_inst.data;

    var buf_map = std.AutoHashMap(BindingKey, BufferBacking).init(allocator);
    defer buf_map.deinit();
    for (bind_groups, 0..) |maybe_group, g_idx| {
        if (maybe_group) |group| {
            for (group.entries.items) |entry| {
                if (entry.buffer.guest_addr < 0) return error.MemoryOutOfBounds;
                try buf_map.put(.{ .group = @intCast(g_idx), .binding = entry.binding }, .{
                    .guest_mem = .{
                        .mem = mem_data,
                        .base_addr = @intCast(entry.buffer.guest_addr),
                        .byte_len = entry.buffer.size,
                    },
                });
            }
        }
    }

    if (tryExecuteVulkanLinearMem(allocator, &ast_module, spirv_bytes, &buf_map, x, y, z)) |_| {
        return;
    } else |err| switch (err) {
        error.ReadOnlyBufferWrite, error.MissingBindGroupEntry, error.MemoryOutOfBounds => return err,
        else => if (pipeline.backend == .hardware_spirv_passthrough) {
            return error.HardwareGpuPassthroughUnavailable;
        },
    }

    _ = try executeAst(allocator, &ast_module, &buf_map, x, y, z);
}

pub fn executeCompute(
    store: *vm.Store,
    pipeline: *WebGpuComputePipeline,
    group: *WebGpuBindGroup,
    x: u32,
    y: u32,
    z: u32,
) !void {
    try executeComputeMultiGroup(store, pipeline, &.{group}, x, y, z);
}
