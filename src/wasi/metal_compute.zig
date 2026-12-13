const std = @import("std");
const builtin = @import("builtin");
const ast = @import("webgpu/ast.zig");
const WgslModule = ast.WgslModule;
const WgslExpr = ast.WgslExpr;
const WgslStmt = ast.WgslStmt;
const WgslDataType = ast.WgslDataType;
const vulkan_compute = @import("vulkan_compute.zig");
const BlockingMutex = @import("../module.zig").BlockingMutex;

pub const ComputeBinding = vulkan_compute.ComputeBinding;
pub const DeviceInfo = vulkan_compute.DeviceInfo;

const MslCtx = struct {
    alloc: std.mem.Allocator,
    wgsl: *const WgslModule,
    out: *std.ArrayList(u8),

    fn findBinding(self: *const MslCtx, name: []const u8) ?ast.WgslBufferBinding {
        for (self.wgsl.bindings) |b| {
            if (std.mem.eql(u8, b.name, name)) return b;
        }
        return null;
    }

    fn emitScalarType(self: *MslCtx, dt: WgslDataType) !void {
        const s = switch (dt) {
            .f32_t, .array_f32 => "float",
            .u32_t, .array_u32 => "uint",
            .i32_t, .array_i32 => "int",
            .bool_t => "bool",
            else => "float",
        };
        try self.out.appendSlice(self.alloc, s);
    }

    fn emitExpr(self: *MslCtx, expr: *const WgslExpr) anyerror!void {
        switch (expr.*) {
            .identifier => |id| {
                if (self.findBinding(id)) |b| {
                    if (b.element_type == .array_f32 or b.element_type == .array_u32 or b.element_type == .array_i32) {
                        try self.out.print(self.alloc, "{s}[0]", .{id});
                    } else {
                        try self.out.print(self.alloc, "(*{s})", .{id});
                    }
                } else {
                    try self.out.appendSlice(self.alloc, id);
                }
            },
            .literal_int => |i| try self.out.print(self.alloc, "{d}", .{i}),
            .literal_float => |f| try self.out.print(self.alloc, "{d:.8}f", .{f}),
            .literal_bool => |b| try self.out.appendSlice(self.alloc, if (b) "true" else "false"),
            .member_access => |m| {
                if (self.findBinding(m.base)) |_| {
                    try self.out.print(self.alloc, "{s}->{s}", .{ m.base, m.member });
                    return;
                }
                const prefix: []const u8 = if (self.wgsl.entry_point.local_param_name.len > 0 and std.mem.eql(u8, m.base, self.wgsl.entry_point.local_param_name))
                    "__zygos_lid"
                else if (self.wgsl.entry_point.workgroup_param_name.len > 0 and std.mem.eql(u8, m.base, self.wgsl.entry_point.workgroup_param_name))
                    "__zygos_wid"
                else
                    "__zygos_gid";
                try self.out.print(self.alloc, "{s}.{s}", .{ prefix, m.member });
            },
            .array_index => |ai| {
                try self.out.print(self.alloc, "{s}[", .{ai.array_name});
                try self.emitExpr(ai.index_expr);
                try self.out.append(self.alloc, ']');
            },
            .unary => |u| {
                try self.out.appendSlice(self.alloc, if (u.op == .neg) "(-(" else "(!(");
                try self.emitExpr(u.operand);
                try self.out.appendSlice(self.alloc, "))");
            },
            .binary => |b| {
                const op_str = switch (b.op) {
                    .add => " + ",
                    .sub => " - ",
                    .mul => " * ",
                    .div => " / ",
                    .mod => " % ",
                    .bit_and => " & ",
                    .bit_or => " | ",
                    .bit_xor => " ^ ",
                    .shl => " << ",
                    .shr => " >> ",
                    .less => " < ",
                    .less_eq => " <= ",
                    .greater => " > ",
                    .greater_eq => " >= ",
                    .equal => " == ",
                    .not_equal => " != ",
                    .logical_and => " && ",
                    .logical_or => " || ",
                };
                try self.out.append(self.alloc, '(');
                try self.emitExpr(b.lhs);
                try self.out.appendSlice(self.alloc, op_str);
                try self.emitExpr(b.rhs);
                try self.out.append(self.alloc, ')');
            },
        }
    }

    fn emitStmt(self: *MslCtx, stmt: WgslStmt) anyerror!void {
        switch (stmt) {
            .let_decl => |l| {
                try self.out.print(self.alloc, "auto {s} = (", .{l.name});
                try self.emitExpr(&l.init_expr);
                try self.out.appendSlice(self.alloc, ");\n");
            },
            .var_decl => |v| {
                try self.emitScalarType(v.data_type);
                try self.out.print(self.alloc, " {s} = (", .{v.name});
                try self.emitExpr(&v.init_expr);
                try self.out.appendSlice(self.alloc, ");\n");
            },
            .assign => |a| {
                if (a.index_expr) |ie| {
                    try self.out.print(self.alloc, "{s}[", .{a.target});
                    try self.emitExpr(&ie);
                    try self.out.appendSlice(self.alloc, "] = (");
                    try self.emitExpr(&a.value_expr);
                    try self.out.appendSlice(self.alloc, ");\n");
                } else {
                    if (self.findBinding(a.target)) |b| {
                        if (b.element_type == .array_f32 or b.element_type == .array_u32 or b.element_type == .array_i32) {
                            try self.out.print(self.alloc, "{s}[0] = (", .{a.target});
                        } else {
                            try self.out.print(self.alloc, "(*{s}) = (", .{a.target});
                        }
                    } else {
                        try self.out.print(self.alloc, "{s} = (", .{a.target});
                    }
                    try self.emitExpr(&a.value_expr);
                    try self.out.appendSlice(self.alloc, ");\n");
                }
            },
            .if_stmt => |is| {
                try self.out.appendSlice(self.alloc, "if (");
                try self.emitExpr(&is.condition);
                try self.out.appendSlice(self.alloc, ") {\n");
                for (is.then_body) |ts| try self.emitStmt(ts);
                try self.out.appendSlice(self.alloc, "}");
                if (is.else_body.len > 0) {
                    try self.out.appendSlice(self.alloc, " else {\n");
                    for (is.else_body) |es| try self.emitStmt(es);
                    try self.out.appendSlice(self.alloc, "}\n");
                } else {
                    try self.out.append(self.alloc, '\n');
                }
            },
            .for_loop => |fl| {
                try self.out.print(self.alloc, "for (uint {s} = {d}u; {s} < {d}u; {s}++) {{\n", .{
                    fl.init_var, fl.init_val, fl.init_var, fl.bound_val, fl.init_var,
                });
                for (fl.body) |bs| try self.emitStmt(bs);
                try self.out.appendSlice(self.alloc, "}\n");
            },
            .return_stmt => try self.out.appendSlice(self.alloc, "return;\n"),
        }
    }
};

pub fn transpileWgslToMsl(allocator: std.mem.Allocator, wgsl: *const WgslModule) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "#include <metal_stdlib>\nusing namespace metal;\n");
    for (wgsl.structs) |sdef| {
        try out.print(allocator, "struct {s} {{\n", .{sdef.name});
        for (sdef.fields) |fld| {
            const ty = switch (fld.data_type) {
                .f32_t => "float",
                .u32_t => "uint",
                .i32_t => "int",
                .bool_t => "bool",
                else => "float",
            };
            try out.print(allocator, "    {s} {s};\n", .{ ty, fld.name });
        }
        try out.appendSlice(allocator, "};\n");
    }

    try out.print(allocator, "kernel void {s}(\n", .{wgsl.entry_point.name});
    for (wgsl.bindings, 0..) |b, idx| {
        const prefix = if (b.address_space == .uniform) "constant " else "device ";
        const qualifier = if (b.access == .read_only and b.address_space == .storage) "const " else "";
        const ty = switch (b.element_type) {
            .f32_t, .array_f32 => "float",
            .u32_t, .array_u32 => "uint",
            .i32_t, .array_i32 => "int",
            .struct_t => b.struct_name,
            else => "float",
        };
        try out.print(allocator, "    {s}{s}{s}* {s} [[buffer({d})]],\n", .{ prefix, qualifier, ty, b.name, idx });
    }
    try out.appendSlice(
        allocator,
        "    uint3 __zygos_gid [[thread_position_in_grid]],\n    uint3 __zygos_lid [[thread_position_in_threadgroup]],\n    uint3 __zygos_wid [[threadgroup_position_in_grid]]\n) {\n",
    );

    var ctx = MslCtx{ .alloc = allocator, .wgsl = wgsl, .out = &out };
    for (wgsl.entry_point.statements) |stmt| {
        try ctx.emitStmt(stmt);
    }
    try out.appendSlice(allocator, "}\n");
    return out.toOwnedSlice(allocator);
}

/// Executes a parsed WGSL module on Apple Metal GPU via dynamic Objective-C runtime on macOS.
/// Returns `error.MetalUnavailable` on non-macOS hosts or when Metal driver setup fails.
pub fn executeWgslCompute(
    allocator: std.mem.Allocator,
    wgsl: *const WgslModule,
    bindings: []ComputeBinding,
    workgroups_x: u32,
    workgroups_y: u32,
    workgroups_z: u32,
) !DeviceInfo {
    if (comptime builtin.os.tag != .macos) return error.MetalUnavailable;
    if (bindings.len == 0 or wgsl.bindings.len != bindings.len) return error.InvalidArgument;

    var objc = std.DynLib.open("/usr/lib/libobjc.A.dylib") catch return error.MetalUnavailable;
    defer objc.close();
    var metal = std.DynLib.open("/System/Library/Frameworks/Metal.framework/Metal") catch return error.MetalUnavailable;
    defer metal.close();

    const MTLSize = extern struct { width: usize, height: usize, depth: usize };
    const MTLCreateSystemDefaultDeviceFn = *const fn () callconv(.c) ?*anyopaque;
    const SelRegFn = *const fn ([*:0]const u8) callconv(.c) ?*anyopaque;
    const ObjcGetClassFn = *const fn ([*:0]const u8) callconv(.c) ?*anyopaque;
    const ObjcMsgSendPtr = *const fn (?*anyopaque, ?*anyopaque) callconv(.c) ?*anyopaque;
    const ObjcMsgSendStr = *const fn (?*anyopaque, ?*anyopaque, [*:0]const u8) callconv(.c) ?*anyopaque;
    const ObjcMsgSendObj = *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) ?*anyopaque;
    const ObjcMsgSendVoidObj = *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) void;
    const ObjcMsgSendLib = *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque, ?*anyopaque, *?*anyopaque) callconv(.c) ?*anyopaque;
    const ObjcMsgSendPso = *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque, *?*anyopaque) callconv(.c) ?*anyopaque;
    const ObjcMsgSendBuf = *const fn (?*anyopaque, ?*anyopaque, ?*const anyopaque, usize, usize) callconv(.c) ?*anyopaque;
    const ObjcMsgSendSetBuf = *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque, usize, usize) callconv(.c) void;
    const ObjcMsgSendDispatch = *const fn (?*anyopaque, ?*anyopaque, MTLSize, MTLSize) callconv(.c) void;

    const createDev = metal.lookup(MTLCreateSystemDefaultDeviceFn, "MTLCreateSystemDefaultDevice") orelse return error.MetalUnavailable;
    const sel_reg = objc.lookup(SelRegFn, "sel_registerName") orelse return error.MetalUnavailable;
    const get_cls = objc.lookup(ObjcGetClassFn, "objc_getClass") orelse return error.MetalUnavailable;
    const raw_send: *align(@alignOf(*const fn () callconv(.c) void)) const anyopaque = @alignCast(
        objc.lookup(*const anyopaque, "objc_msgSend") orelse return error.MetalUnavailable,
    );

    const dev = createDev() orelse return error.MetalUnavailable;
    const release_sel = sel_reg("release");
    defer _ = @as(ObjcMsgSendPtr, @ptrCast(raw_send))(dev, release_sel);

    const msl = try transpileWgslToMsl(allocator, wgsl);
    defer allocator.free(msl);
    const msl_z = try allocator.allocSentinel(u8, msl.len, 0);
    defer allocator.free(msl_z);
    @memcpy(msl_z, msl);

    var entry_buf: [256]u8 = @splat(0);
    if (wgsl.entry_point.name.len == 0 or wgsl.entry_point.name.len >= 256) return error.InvalidArgument;
    @memcpy(entry_buf[0..wgsl.entry_point.name.len], wgsl.entry_point.name);

    const ns_string_cls = get_cls("NSString") orelse return error.MetalUnavailable;
    const send_str: ObjcMsgSendStr = @ptrCast(raw_send);
    const send_ptr: ObjcMsgSendPtr = @ptrCast(raw_send);
    const send_obj: ObjcMsgSendObj = @ptrCast(raw_send);
    const src_ns = send_str(ns_string_cls, sel_reg("stringWithUTF8String:"), msl_z.ptr) orelse return error.MetalUnavailable;
    const entry_ns = send_str(ns_string_cls, sel_reg("stringWithUTF8String:"), @ptrCast(&entry_buf)) orelse return error.MetalUnavailable;

    var err_ptr: ?*anyopaque = null;
    const lib = @as(ObjcMsgSendLib, @ptrCast(raw_send))(dev, sel_reg("newLibraryWithSource:options:error:"), src_ns, null, &err_ptr) orelse return error.MetalShaderRejected;
    defer _ = send_ptr(lib, release_sel);

    const func = send_obj(lib, sel_reg("newFunctionWithName:"), entry_ns) orelse return error.MetalShaderRejected;
    defer _ = send_ptr(func, release_sel);

    const pso = @as(ObjcMsgSendPso, @ptrCast(raw_send))(dev, sel_reg("newComputePipelineStateWithFunction:error:"), func, &err_ptr) orelse return error.MetalPipelineCreationFailed;
    defer _ = send_ptr(pso, release_sel);

    const queue = send_ptr(dev, sel_reg("newCommandQueue")) orelse return error.MetalDispatchFailed;
    defer _ = send_ptr(queue, release_sel);
    const cmd_buf = send_ptr(queue, sel_reg("commandBuffer")) orelse return error.MetalDispatchFailed;
    const enc = send_ptr(cmd_buf, sel_reg("computeCommandEncoder")) orelse return error.MetalDispatchFailed;

    @as(ObjcMsgSendVoidObj, @ptrCast(raw_send))(enc, sel_reg("setComputePipelineState:"), pso);

    const mtl_bufs = try allocator.alloc(?*anyopaque, wgsl.bindings.len);
    defer {
        for (mtl_bufs) |mb| {
            if (mb) |b| _ = send_ptr(b, release_sel);
        }
        allocator.free(mtl_bufs);
    }
    @memset(mtl_bufs, null);

    for (wgsl.bindings, 0..) |wb, idx| {
        var host_slice: ?[]u8 = null;
        for (bindings) |cb| {
            if (cb.group == wb.group and cb.binding == wb.binding) {
                host_slice = cb.data;
                break;
            }
        }
        const hslice = host_slice orelse return error.MissingBindGroupEntry;
        var pad_buf: [16]u8 = @splat(0);
        const src_ptr: *const anyopaque = if (hslice.len < 16) blk: {
            if (hslice.len > 0) @memcpy(pad_buf[0..hslice.len], hslice);
            break :blk @ptrCast(&pad_buf);
        } else @ptrCast(hslice.ptr);
        const buf_len = @max(@as(usize, 16), hslice.len);
        const mtl_b = @as(ObjcMsgSendBuf, @ptrCast(raw_send))(dev, sel_reg("newBufferWithBytes:length:options:"), src_ptr, buf_len, 0) orelse return error.MetalAllocationFailed;
        mtl_bufs[idx] = mtl_b;
        @as(ObjcMsgSendSetBuf, @ptrCast(raw_send))(enc, sel_reg("setBuffer:offset:atIndex:"), mtl_b, 0, idx);
    }

    const ws = wgsl.entry_point.workgroup_size;
    @as(ObjcMsgSendDispatch, @ptrCast(raw_send))(
        enc,
        sel_reg("dispatchThreadgroups:threadsPerThreadgroup:"),
        .{ .width = workgroups_x, .height = workgroups_y, .depth = workgroups_z },
        .{ .width = ws[0], .height = ws[1], .depth = ws[2] },
    );
    _ = send_ptr(enc, sel_reg("endEncoding"));
    _ = send_ptr(cmd_buf, sel_reg("commit"));
    _ = send_ptr(cmd_buf, sel_reg("waitUntilCompleted"));

    for (wgsl.bindings, 0..) |wb, idx| {
        if (wb.address_space == .storage and wb.access == .read_write) {
            if (mtl_bufs[idx]) |mb| {
                const contents = send_ptr(mb, sel_reg("contents")) orelse continue;
                for (bindings) |cb| {
                    if (cb.group == wb.group and cb.binding == wb.binding and cb.data.len > 0) {
                        const src: [*]const u8 = @ptrCast(contents);
                        @memcpy(cb.data, src[0..cb.data.len]);
                        break;
                    }
                }
            }
        }
    }

    var info = DeviceInfo{ .available = true, .vendor_id = 0x106b, .device_type = 2 };
    const name = "Apple Metal GPU";
    info.name_len = name.len;
    @memcpy(info.name_buf[0..name.len], name);
    return info;
}

const CachedMetalPipeline = struct {
    lib: *anyopaque,
    pso: *anyopaque,
};

/// Thread-safe persistent Apple Metal runner caching the MTLDevice, MTLCommandQueue,
/// and compiled MTLLibrary/MTLComputePipelineState objects per WasiWebGpuEngine.
pub const PersistentMetalRunner = struct {
    allocator: std.mem.Allocator,
    objc: std.DynLib,
    metal: std.DynLib,
    dev: *anyopaque,
    queue: *anyopaque,
    raw_send: *align(@alignOf(*const fn () callconv(.c) void)) const anyopaque,
    ns_string_cls: *anyopaque,
    release_sel: ?*anyopaque,
    str_sel: ?*anyopaque,
    new_lib_sel: ?*anyopaque,
    new_fn_sel: ?*anyopaque,
    new_pso_sel: ?*anyopaque,
    cmd_buf_sel: ?*anyopaque,
    enc_sel: ?*anyopaque,
    set_pso_sel: ?*anyopaque,
    new_buf_sel: ?*anyopaque,
    set_buf_sel: ?*anyopaque,
    dispatch_sel: ?*anyopaque,
    end_enc_sel: ?*anyopaque,
    commit_sel: ?*anyopaque,
    wait_sel: ?*anyopaque,
    contents_sel: ?*anyopaque,
    mutex: BlockingMutex = .{},
    pipelines: std.AutoHashMapUnmanaged(u64, CachedMetalPipeline) = .empty,
    cache_hits: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    cache_misses: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    const MTLSize = extern struct { width: usize, height: usize, depth: usize };
    const ObjcMsgSendPtr = *const fn (?*anyopaque, ?*anyopaque) callconv(.c) ?*anyopaque;
    const ObjcMsgSendStr = *const fn (?*anyopaque, ?*anyopaque, [*:0]const u8) callconv(.c) ?*anyopaque;
    const ObjcMsgSendObj = *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) ?*anyopaque;
    const ObjcMsgSendVoidObj = *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) void;
    const ObjcMsgSendLib = *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque, ?*anyopaque, *?*anyopaque) callconv(.c) ?*anyopaque;
    const ObjcMsgSendPso = *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque, *?*anyopaque) callconv(.c) ?*anyopaque;
    const ObjcMsgSendBuf = *const fn (?*anyopaque, ?*anyopaque, ?*const anyopaque, usize, usize) callconv(.c) ?*anyopaque;
    const ObjcMsgSendSetBuf = *const fn (?*anyopaque, ?*anyopaque, ?*anyopaque, usize, usize) callconv(.c) void;
    const ObjcMsgSendDispatch = *const fn (?*anyopaque, ?*anyopaque, MTLSize, MTLSize) callconv(.c) void;

    pub fn init(allocator: std.mem.Allocator) !PersistentMetalRunner {
        if (comptime builtin.os.tag != .macos) return error.MetalUnavailable;

        var objc = std.DynLib.open("/usr/lib/libobjc.A.dylib") catch return error.MetalUnavailable;
        errdefer objc.close();
        var metal = std.DynLib.open("/System/Library/Frameworks/Metal.framework/Metal") catch return error.MetalUnavailable;
        errdefer metal.close();

        const MTLCreateSystemDefaultDeviceFn = *const fn () callconv(.c) ?*anyopaque;
        const SelRegFn = *const fn ([*:0]const u8) callconv(.c) ?*anyopaque;
        const ObjcGetClassFn = *const fn ([*:0]const u8) callconv(.c) ?*anyopaque;

        const createDev = metal.lookup(MTLCreateSystemDefaultDeviceFn, "MTLCreateSystemDefaultDevice") orelse return error.MetalUnavailable;
        const sel_reg = objc.lookup(SelRegFn, "sel_registerName") orelse return error.MetalUnavailable;
        const get_cls = objc.lookup(ObjcGetClassFn, "objc_getClass") orelse return error.MetalUnavailable;
        const raw_send: *align(@alignOf(*const fn () callconv(.c) void)) const anyopaque = @alignCast(
            objc.lookup(*const anyopaque, "objc_msgSend") orelse return error.MetalUnavailable,
        );

        const dev = createDev() orelse return error.MetalUnavailable;
        const release_sel = sel_reg("release");
        const send_ptr: ObjcMsgSendPtr = @ptrCast(raw_send);
        errdefer _ = send_ptr(dev, release_sel);

        const queue = send_ptr(dev, sel_reg("newCommandQueue")) orelse return error.MetalDispatchFailed;
        errdefer _ = send_ptr(queue, release_sel);

        const ns_string_cls = get_cls("NSString") orelse return error.MetalUnavailable;

        return .{
            .allocator = allocator,
            .objc = objc,
            .metal = metal,
            .dev = dev,
            .queue = queue,
            .raw_send = raw_send,
            .ns_string_cls = ns_string_cls,
            .release_sel = release_sel,
            .str_sel = sel_reg("stringWithUTF8String:"),
            .new_lib_sel = sel_reg("newLibraryWithSource:options:error:"),
            .new_fn_sel = sel_reg("newFunctionWithName:"),
            .new_pso_sel = sel_reg("newComputePipelineStateWithFunction:error:"),
            .cmd_buf_sel = sel_reg("commandBuffer"),
            .enc_sel = sel_reg("computeCommandEncoder"),
            .set_pso_sel = sel_reg("setComputePipelineState:"),
            .new_buf_sel = sel_reg("newBufferWithBytes:length:options:"),
            .set_buf_sel = sel_reg("setBuffer:offset:atIndex:"),
            .dispatch_sel = sel_reg("dispatchThreadgroups:threadsPerThreadgroup:"),
            .end_enc_sel = sel_reg("endEncoding"),
            .commit_sel = sel_reg("commit"),
            .wait_sel = sel_reg("waitUntilCompleted"),
            .contents_sel = sel_reg("contents"),
        };
    }

    pub fn deinit(self: *PersistentMetalRunner) void {
        if (comptime builtin.os.tag != .macos) return;
        self.mutex.lock();
        const send_ptr: ObjcMsgSendPtr = @ptrCast(self.raw_send);
        var it = self.pipelines.valueIterator();
        while (it.next()) |cp| {
            _ = send_ptr(cp.pso, self.release_sel);
            _ = send_ptr(cp.lib, self.release_sel);
        }
        self.pipelines.deinit(self.allocator);
        _ = send_ptr(self.queue, self.release_sel);
        _ = send_ptr(self.dev, self.release_sel);
        self.metal.close();
        self.objc.close();
        self.mutex.unlock();
    }

    fn computePipelineKey(wgsl: *const WgslModule, shader_key: []const u8) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(shader_key);
        hasher.update(&.{0xff});
        hasher.update(wgsl.entry_point.name);
        for (wgsl.bindings) |wb| {
            hasher.update(std.mem.asBytes(&wb.group));
            hasher.update(std.mem.asBytes(&wb.binding));
            hasher.update(&.{ @backingInt(wb.address_space), @backingInt(wb.access) });
        }
        return hasher.final();
    }

    fn getOrCreatePipeline(
        self: *PersistentMetalRunner,
        wgsl: *const WgslModule,
        shader_key: []const u8,
    ) !CachedMetalPipeline {
        const key = computePipelineKey(wgsl, shader_key);
        if (self.pipelines.get(key)) |cached| {
            _ = self.cache_hits.fetchAdd(1, .release);
            return cached;
        }
        _ = self.cache_misses.fetchAdd(1, .release);

        const msl = try transpileWgslToMsl(self.allocator, wgsl);
        defer self.allocator.free(msl);
        const msl_z = try self.allocator.allocSentinel(u8, msl.len, 0);
        defer self.allocator.free(msl_z);
        @memcpy(msl_z, msl);

        var entry_buf: [256]u8 = @splat(0);
        if (wgsl.entry_point.name.len == 0 or wgsl.entry_point.name.len >= 256) return error.InvalidArgument;
        @memcpy(entry_buf[0..wgsl.entry_point.name.len], wgsl.entry_point.name);

        const send_str: ObjcMsgSendStr = @ptrCast(self.raw_send);
        const send_ptr: ObjcMsgSendPtr = @ptrCast(self.raw_send);
        const send_obj: ObjcMsgSendObj = @ptrCast(self.raw_send);

        const src_ns = send_str(self.ns_string_cls, self.str_sel, msl_z.ptr) orelse return error.MetalUnavailable;
        const entry_ns = send_str(self.ns_string_cls, self.str_sel, @ptrCast(&entry_buf)) orelse return error.MetalUnavailable;

        var err_ptr: ?*anyopaque = null;
        const lib = @as(ObjcMsgSendLib, @ptrCast(self.raw_send))(self.dev, self.new_lib_sel, src_ns, null, &err_ptr) orelse return error.MetalShaderRejected;
        errdefer _ = send_ptr(lib, self.release_sel);

        const func = send_obj(lib, self.new_fn_sel, entry_ns) orelse return error.MetalShaderRejected;
        defer _ = send_ptr(func, self.release_sel);

        const pso = @as(ObjcMsgSendPso, @ptrCast(self.raw_send))(self.dev, self.new_pso_sel, func, &err_ptr) orelse return error.MetalPipelineCreationFailed;
        errdefer _ = send_ptr(pso, self.release_sel);

        const cp = CachedMetalPipeline{ .lib = lib, .pso = pso };
        try self.pipelines.put(self.allocator, key, cp);
        return cp;
    }

    pub fn executeComputeBurst(
        self: *PersistentMetalRunner,
        wgsl: *const WgslModule,
        shader_key: []const u8,
        bindings: []ComputeBinding,
        workgroups_x: u32,
        workgroups_y: u32,
        workgroups_z: u32,
        dispatch_repeats: u32,
    ) !DeviceInfo {
        if (comptime builtin.os.tag != .macos) return error.MetalUnavailable;
        if (bindings.len == 0 or wgsl.bindings.len != bindings.len or dispatch_repeats == 0) return error.InvalidArgument;

        self.mutex.lock();
        defer self.mutex.unlock();

        const cached = try self.getOrCreatePipeline(wgsl, shader_key);
        const send_ptr: ObjcMsgSendPtr = @ptrCast(self.raw_send);

        const cmd_buf = send_ptr(self.queue, self.cmd_buf_sel) orelse return error.MetalDispatchFailed;
        const enc = send_ptr(cmd_buf, self.enc_sel) orelse return error.MetalDispatchFailed;

        @as(ObjcMsgSendVoidObj, @ptrCast(self.raw_send))(enc, self.set_pso_sel, cached.pso);

        const mtl_bufs = try self.allocator.alloc(?*anyopaque, wgsl.bindings.len);
        defer {
            for (mtl_bufs) |mb| {
                if (mb) |b| _ = send_ptr(b, self.release_sel);
            }
            self.allocator.free(mtl_bufs);
        }
        @memset(mtl_bufs, null);

        for (wgsl.bindings, 0..) |wb, idx| {
            var host_slice: ?[]u8 = null;
            for (bindings) |cb| {
                if (cb.group == wb.group and cb.binding == wb.binding) {
                    host_slice = cb.data;
                    break;
                }
            }
            const hslice = host_slice orelse return error.MissingBindGroupEntry;
            var pad_buf: [16]u8 = @splat(0);
            const src_ptr: *const anyopaque = if (hslice.len < 16) blk: {
                if (hslice.len > 0) @memcpy(pad_buf[0..hslice.len], hslice);
                break :blk @ptrCast(&pad_buf);
            } else @ptrCast(hslice.ptr);
            const buf_len = @max(@as(usize, 16), hslice.len);
            const mtl_b = @as(ObjcMsgSendBuf, @ptrCast(self.raw_send))(self.dev, self.new_buf_sel, src_ptr, buf_len, 0) orelse return error.MetalAllocationFailed;
            mtl_bufs[idx] = mtl_b;
            @as(ObjcMsgSendSetBuf, @ptrCast(self.raw_send))(enc, self.set_buf_sel, mtl_b, 0, idx);
        }

        const ws = wgsl.entry_point.workgroup_size;
        const dispatch_fn: ObjcMsgSendDispatch = @ptrCast(self.raw_send);
        var rep: u32 = 0;
        while (rep < dispatch_repeats) : (rep += 1) {
            dispatch_fn(
                enc,
                self.dispatch_sel,
                .{ .width = workgroups_x, .height = workgroups_y, .depth = workgroups_z },
                .{ .width = ws[0], .height = ws[1], .depth = ws[2] },
            );
        }
        _ = send_ptr(enc, self.end_enc_sel);
        _ = send_ptr(cmd_buf, self.commit_sel);
        _ = send_ptr(cmd_buf, self.wait_sel);

        for (wgsl.bindings, 0..) |wb, idx| {
            if (wb.address_space == .storage and wb.access == .read_write) {
                if (mtl_bufs[idx]) |mb| {
                    const contents = send_ptr(mb, self.contents_sel) orelse continue;
                    for (bindings) |cb| {
                        if (cb.group == wb.group and cb.binding == wb.binding and cb.data.len > 0) {
                            const src: [*]const u8 = @ptrCast(contents);
                            @memcpy(cb.data, src[0..cb.data.len]);
                            break;
                        }
                    }
                }
            }
        }

        var info = DeviceInfo{ .available = true, .vendor_id = 0x106b, .device_type = 2 };
        const name = "Apple Metal Persistent GPU";
        info.name_len = name.len;
        @memcpy(info.name_buf[0..name.len], name);
        return info;
    }
};
