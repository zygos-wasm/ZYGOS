//! instance_store.zig — WebAssembly module instances, function instances, globals, and exports

const std = @import("std");
const builtin = @import("builtin");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const module = @import("../../module.zig");
const store_def = @import("store_def.zig");
const hardware_sandbox = @import("../hardware_sandbox.zig");
const invoke_mod = @import("invoke.zig");

const ValType = types.ValType;
const RefType = types.RefType;
const FuncType = types.FuncType;
const CompositeType = types.CompositeType;
const Value = types.Value;
const WasmError = errors.WasmError;
const Module = module.Module;
const Store = store_def.Store;

pub const PAGE_SIZE: usize = 65536;
pub const MAX_CALL_STACK_DEPTH: usize = if (builtin.os.tag == .windows) 512 else 1024;
pub const MAX_VM_NESTING_DEPTH: usize = 256;

pub fn canonicalizeNaN32(x: f32) f32 {
    if (std.math.isNan(x)) {
        return @bitCast(@as(u32, 0x7FC00000));
    }
    return x;
}

pub fn canonicalizeNaN64(x: f64) f64 {
    if (std.math.isNan(x)) {
        return @bitCast(@as(u64, 0x7FF8000000000000));
    }
    return x;
}

pub fn defaultValue(val_type: ValType) Value {
    return switch (val_type) {
        .i32 => .{ .i32 = 0 },
        .i64 => .{ .i64 = 0 },
        .f32 => .{ .f32 = 0.0 },
        .f64 => .{ .f64 = 0.0 },
        .v128 => .{ .v128 = 0 },
        .funcref => .{ .funcref = null },
        .externref => .{ .externref = null },
        .anyref => .{ .anyref = null },
        .eqref => .{ .eqref = null },
        .i31ref => .{ .i31ref = 0 },
        .structref => .{ .structref = null },
        .arrayref => .{ .arrayref = null },
        .contref => .{ .contref = null },
    };
}

pub fn cloneFuncType(allocator: std.mem.Allocator, ft: FuncType) !FuncType {
    const params = try allocator.dupe(ValType, ft.params);
    errdefer allocator.free(params);
    const results = try allocator.dupe(ValType, ft.results);
    errdefer allocator.free(results);
    const param_metas = if (ft.param_metas.len > 0) try allocator.dupe(types.RefMeta, ft.param_metas) else &[_]types.RefMeta{};
    errdefer if (param_metas.len > 0) allocator.free(param_metas);
    const result_metas = if (ft.result_metas.len > 0) try allocator.dupe(types.RefMeta, ft.result_metas) else &[_]types.RefMeta{};
    return FuncType{
        .params = params,
        .results = results,
        .param_metas = param_metas,
        .result_metas = result_metas,
    };
}

pub fn cloneCompositeType(allocator: std.mem.Allocator, src: CompositeType) !CompositeType {
    const def_cloned = switch (src.def) {
        .func => |f| @TypeOf(src.def){ .func = try cloneFuncType(allocator, f) },
        .struct_type => |s| blk: {
            const fields = try allocator.dupe(types.FieldType, s.fields);
            break :blk @TypeOf(src.def){ .struct_type = .{ .fields = fields } };
        },
        .array => |a| @TypeOf(src.def){ .array = a },
    };
    const super_types_cloned = try allocator.dupe(u32, src.super_types);
    return .{
        .def = def_cloned,
        .super_types = super_types_cloned,
        .is_final = src.is_final,
        .rec_group_id = src.rec_group_id,
    };
}

pub fn cloneCompositeTypes(allocator: std.mem.Allocator, src: []const CompositeType) ![]CompositeType {
    const dest = try allocator.alloc(CompositeType, src.len);
    var i: usize = 0;
    errdefer {
        var j: usize = 0;
        while (j < i) : (j += 1) {
            dest[j].deinit(allocator);
        }
        allocator.free(dest);
    }
    while (i < src.len) : (i += 1) {
        dest[i] = try cloneCompositeType(allocator, src[i]);
    }
    return dest;
}

pub const HostFn = *const fn (
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void;

pub const FunctionInstance = union(enum) {
    wasm: struct {
        type: FuncType,
        type_idx: u32 = 0,
        module_instance: *Instance,
        code: module.FuncBody,
        jump_table: std.AutoHashMap(usize, usize),
    },
    host: struct {
        type: FuncType,
        func: HostFn,
        userdata: ?*anyopaque = null,
        c_func: ?*const anyopaque = null,
        c_func_env: ?*anyopaque = null,
        c_func_finalizer: ?*const fn (?*anyopaque) callconv(.c) void = null,
        c_func_is_w3c: bool = false,
        c_func_is_ffi: bool = false,
    },

    pub fn deinit(self: *FunctionInstance, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .wasm => |*w| {
                w.type.deinit(allocator);
                w.jump_table.deinit();
            },
            .host => |*h| {
                h.type.deinit(allocator);
                if (h.c_func_finalizer) |finalizer| {
                    finalizer(h.c_func_env);
                }
            },
        }
    }
};

pub const GlobalInstance = struct {
    value: Value,
    mutable: bool,
    val_type: ValType = .i32,
    ref_meta: types.RefMeta = .{},
    owner_types: []const types.CompositeType = &.{},

    pub fn init(value: Value, mutable: bool) GlobalInstance {
        return .{
            .value = value,
            .mutable = mutable,
            .val_type = value.getType(),
            .ref_meta = types.RefMeta.fromValType(value.getType()),
        };
    }

    pub fn deinit(self: *GlobalInstance, allocator: std.mem.Allocator) void {
        _ = self;
        _ = allocator;
    }
};

pub const TagInstance = struct {
    type: module.TagType,
    func_type: FuncType = .{ .params = &.{}, .results = &.{} },

    pub fn deinit(self: *TagInstance, allocator: std.mem.Allocator) void {
        var ft = self.func_type;
        ft.deinit(allocator);
        self.func_type = .{ .params = &.{}, .results = &.{} };
    }
};

pub const ExternalValue = union(enum) {
    func: u32,
    table: u32,
    memory: u32,
    global: u32,
    tag: u32,
};

pub const ExportInstance = struct {
    name: []const u8,
    value: ExternalValue,

    pub fn deinit(self: *ExportInstance, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
    }
};

pub const Instance = struct {
    pub fn invokeFunctionIdx(self: *Instance, func_idx: u32, args: []const Value, results: []Value) !void {
        const func_addr = self.func_addrs[func_idx];
        const res = try invoke_mod.invokeFunction(self.allocator, self.store, func_addr, args);
        defer self.allocator.free(res);
        @memcpy(results[0..@min(results.len, res.len)], res[0..@min(results.len, res.len)]);
    }

    pub fn invoke(self: *Instance, func_idx: u32, args: []const Value, results: []Value) !void {
        return self.invokeFunctionIdx(func_idx, args, results);
    }

    pub fn invokeFunctionName(self: *Instance, allocator: std.mem.Allocator, store: *Store, name: []const u8, args: []const Value) ![]Value {
        for (self.exports) |exp| {
            if (std.mem.eql(u8, exp.name, name)) {
                switch (exp.value) {
                    .func => |addr| return try invoke_mod.invokeFunction(allocator, store, addr, args),
                    else => return error.ExportNotFound,
                }
            }
        }
        return error.ExportNotFound;
    }

    store: *Store,
    module: *const Module,
    allocator: std.mem.Allocator,
    types: []CompositeType = &.{},
    func_addrs: []u32 = &.{},
    table_addrs: []u32 = &.{},
    mem_addrs: []u32 = &.{},
    global_addrs: []u32 = &.{},
    tag_addrs: []u32 = &.{},
    exports: []ExportInstance = &.{},
    module_datas: []const module.Data = &.{},
    module_elems: []const module.Element = &.{},
    dropped_datas: []bool = &.{},
    dropped_elems: []bool = &.{},
    id: usize = 0,
    telemetry: ?*@import("../../debug/telemetry.zig").TelemetryManager = null,

    pub fn deinit(self: *Instance) void {
        if (self.store.tenant_quota) |tq| {
            tq.releaseInstance();
        }
        if (self.telemetry) |tel| {
            tel.logInstanceDestroy(self.id);
        }
        for (self.types) |*t| {
            t.deinit(self.allocator);
        }
        self.allocator.free(self.types);
        self.allocator.free(self.func_addrs);
        self.allocator.free(self.table_addrs);
        self.allocator.free(self.mem_addrs);
        self.allocator.free(self.global_addrs);
        self.allocator.free(self.tag_addrs);
        for (self.exports) |*exp| {
            exp.deinit(self.allocator);
        }
        self.allocator.free(self.exports);
        self.allocator.free(self.dropped_datas);
        self.allocator.free(self.dropped_elems);
        self.allocator.destroy(self);
    }
};

pub fn initActiveSegments(
    allocator: std.mem.Allocator,
    store: *Store,
    instance: *Instance,
    module_val: *const Module,
) !void {
    const helpers = @import("../helpers.zig");
    const evaluateConstExpr = helpers.evaluateConstExpr;

    for (module_val.elements, 0..) |el, el_idx| {
        if (el.declarative) {
            if (el_idx < instance.dropped_elems.len) instance.dropped_elems[el_idx] = true;
            continue;
        }
        if (el.passive) continue;
        if (el.table_index >= instance.table_addrs.len) return error.InstantiationError;
        const table_addr = instance.table_addrs[el.table_index];
        var table = &store.tables.items[table_addr];

        const offset_val = try evaluateConstExpr(allocator, store, instance, el.offset_expr);
        if (offset_val != .i32) return error.InstantiationError;
        const offset = @as(usize, @as(u32, @bitCast(offset_val.i32)));

        const elem_len = @max(el.func_indices.len, el.init_exprs.len);
        if (offset > table.elements.len or elem_len > table.elements.len - offset) {
            return error.TableOutOfBounds;
        }
        if (elem_len > 0) {
            const staged = try allocator.alloc(?u32, elem_len);
            defer allocator.free(staged);
            for (0..elem_len) |i| {
                const raw_val: Value = if (i < el.init_exprs.len and el.init_exprs[i].len > 0)
                    try evaluateConstExpr(allocator, store, instance, el.init_exprs[i])
                else if (i < el.is_null.len and el.is_null[i])
                    helpers.nullValueForRefType(el.ref_type)
                else blk: {
                    const f_idx = el.func_indices[i];
                    if (f_idx >= instance.func_addrs.len) return error.InstantiationError;
                    break :blk .{ .funcref = instance.func_addrs[f_idx] };
                };
                staged[i] = try helpers.encodeTableValue(&store.gc_heap, table, raw_val);
            }
            @memcpy(table.elements[offset .. offset + elem_len], staged);
            store.invalidateInlineCaches();
        }
        if (el_idx < instance.dropped_elems.len) instance.dropped_elems[el_idx] = true;
    }

    for (module_val.datas) |d| {
        if (d.passive) continue;
        if (d.memory_index >= instance.mem_addrs.len) return error.InstantiationError;
        const mem_addr = instance.mem_addrs[d.memory_index];
        var mem = &store.mems.items[mem_addr];

        const offset_val = try evaluateConstExpr(allocator, store, instance, d.offset_expr);
        const offset = if (mem.limits.is_64) blk: {
            if (offset_val != .i64) return error.InstantiationError;
            break :blk std.math.cast(usize, @as(u64, @bitCast(offset_val.i64))) orelse return error.MemoryOutOfBounds;
        } else blk: {
            if (offset_val != .i32) return error.InstantiationError;
            break :blk @as(usize, @as(u32, @bitCast(offset_val.i32)));
        };

        if (offset > mem.data.len or d.init_data.len > mem.data.len - offset) {
            return error.MemoryOutOfBounds;
        }
        // Host window: applying a data segment is host work on guest
        // memory — grant this thread access to the target memory's key
        // for the copy and restore the previous state afterwards.
        var seg_window = hardware_sandbox.AccessWindow{};
        if (mem.virtual_mem) |*vmem| {
            if (vmem.sandbox) |*sb| seg_window.grant(sb);
        }
        @memcpy(mem.data[offset .. offset + d.init_data.len], d.init_data);
        seg_window.close();
    }
}
