const std = @import("std");
const types = @import("../types.zig");
const vm = @import("../vm.zig");

// --- C-Safe Types ---

pub const wasm_val_t = extern struct {
    kind: u8,
    of: extern union {
        i32: i32,
        i64: i64,
        f32: f32,
        f64: f64,
        ref: ?*anyopaque,
    },

    pub fn fromValue(v: types.Value) wasm_val_t {
        return switch (v) {
            .i32 => |val| .{ .kind = 0, .of = .{ .i32 = val } },
            .i64 => |val| .{ .kind = 1, .of = .{ .i64 = val } },
            .f32 => |val| .{ .kind = 2, .of = .{ .f32 = val } },
            .f64 => |val| .{ .kind = 3, .of = .{ .f64 = val } },
            .externref => |idx| .{
                .kind = 128,
                .of = .{ .ref = if (idx) |i| @ptrFromInt(@as(usize, i) + 1) else null },
            },
            .anyref => |ptr| .{ .kind = 128, .of = .{ .ref = ptr } },
            .eqref => |ptr| .{ .kind = 128, .of = .{ .ref = ptr } },
            .structref => |ptr| .{ .kind = 128, .of = .{ .ref = ptr } },
            .arrayref => |ptr| .{ .kind = 128, .of = .{ .ref = ptr } },
            .funcref => |idx| .{
                .kind = 129,
                .of = .{ .ref = if (idx) |i| @ptrFromInt(@as(usize, i) + 1) else null },
            },
            .contref => |ptr| .{ .kind = 129, .of = .{ .ref = ptr } },
            else => .{ .kind = 0, .of = .{ .i32 = 0 } },
        };
    }

    pub fn toValue(self: wasm_val_t) types.Value {
        return switch (self.kind) {
            0 => .{ .i32 = self.of.i32 },
            1 => .{ .i64 = self.of.i64 },
            2 => .{ .f32 = self.of.f32 },
            3 => .{ .f64 = self.of.f64 },
            128, 0x6E => .{ .anyref = self.of.ref },
            0x6F => .{ .externref = if (self.of.ref) |p| @truncate(@intFromPtr(p) - 1) else null },
            129, 0x70 => .{ .funcref = if (self.of.ref) |p| @truncate(@intFromPtr(p) - 1) else null },
            else => .{ .i32 = 0 },
        };
    }

    pub fn toValueForType(self: wasm_val_t, expected: types.ValType) ?types.Value {
        return switch (self.kind) {
            0 => if (expected == .i32) .{ .i32 = self.of.i32 } else null,
            1 => if (expected == .i64) .{ .i64 = self.of.i64 } else null,
            2 => if (expected == .f32) .{ .f32 = self.of.f32 } else null,
            3 => if (expected == .f64) .{ .f64 = self.of.f64 } else null,
            128, 0x6E, 0x6F => switch (expected) {
                .externref => .{ .externref = if (self.of.ref) |p| @truncate(@intFromPtr(p) - 1) else null },
                .anyref => .{ .anyref = self.of.ref },
                .eqref => .{ .eqref = self.of.ref },
                .structref => .{ .structref = self.of.ref },
                .arrayref => .{ .arrayref = self.of.ref },
                else => null,
            },
            129, 0x70 => switch (expected) {
                .funcref => .{ .funcref = if (self.of.ref) |p| @truncate(@intFromPtr(p) - 1) else null },
                .contref => .{ .contref = self.of.ref },
                else => null,
            },
            else => null,
        };
    }
};

pub const wasm_val_vec_stub = extern struct { size: usize, data: [*]wasm_val_t };
pub const wasm_byte_vec_t = extern struct { size: usize, data: [*]u8 };

// --- Opaque and Structural Wrappers ---

pub const wasm_engine_t = struct {
    allocator: std.mem.Allocator,
    magic: u32 = ENGINE_MAGIC,

    pub const ENGINE_MAGIC: u32 = 0x5A594745;
};
pub const wasm_store_t = struct {
    store: vm.Store,
    allocator: std.mem.Allocator,
};
pub const wasm_valtype_t = types.ValType;
pub const wasm_module_t = struct {
    module: vm.Module,
    allocator: std.mem.Allocator,
};
pub const wasm_instance_t = struct {
    instance: *vm.Instance,
    store: *vm.Store,
    allocator: std.mem.Allocator,
};

pub const wasm_extern_t = extern struct {
    kind: u8,
    ptr: *anyopaque,
};

pub const wasm_func_t = opaque {};
pub const wasm_memory_t = opaque {};
pub const wasm_global_t = opaque {};
pub const wasm_table_t = opaque {};

pub const wasm_extern_vec_stub = extern struct { size: usize, data: [*]?*wasm_extern_t };
pub const wasm_valtype_vec_stub = extern struct { size: usize, data: [*]?*wasm_valtype_t };

pub const wasm_limits_t = extern struct {
    min: u32,
    max: u32,
};

pub const FuncDetails = struct {
    store: *vm.Store,
    func_addr: u32,
    allocator: std.mem.Allocator,
};

pub const MemoryDetails = struct {
    store: *vm.Store,
    mem_addr: u32,
    allocator: std.mem.Allocator,
};

pub const TableDetails = struct {
    store: *vm.Store,
    table_addr: u32,
    allocator: std.mem.Allocator,
};

pub const GlobalDetails = struct {
    store: *vm.Store,
    global_addr: u32,
    allocator: std.mem.Allocator,
};

pub const TagDetails = struct {
    store: *vm.Store,
    tag_addr: u32,
    allocator: std.mem.Allocator,
};

pub const wasm_trap_t = struct {
    message: []u8,
    allocator: std.mem.Allocator,
};

pub fn createTrap(alloc: std.mem.Allocator, msg: []const u8) ?*wasm_trap_t {
    const trap = alloc.create(wasm_trap_t) catch return null;
    const msg_copy = alloc.dupe(u8, msg) catch {
        alloc.destroy(trap);
        return null;
    };
    trap.* = .{ .message = msg_copy, .allocator = alloc };
    return trap;
}

pub export fn wasm_trap_delete(t: ?*wasm_trap_t) void {
    if (t) |ptr| {
        const alloc = ptr.allocator;
        alloc.free(ptr.message);
        alloc.destroy(ptr);
    }
}

pub fn freeExternItem(fallback_alloc: std.mem.Allocator, ext: *wasm_extern_t) void {
    var item_alloc = fallback_alloc;
    if (@intFromPtr(ext.ptr) != 0x1000 and @intFromPtr(ext.ptr) != 0) {
        switch (ext.kind) {
            0 => {
                const fd = @as(*FuncDetails, @ptrCast(@alignCast(ext.ptr)));
                item_alloc = fd.allocator;
                item_alloc.destroy(fd);
            },
            1 => {
                const gd = @as(*GlobalDetails, @ptrCast(@alignCast(ext.ptr)));
                item_alloc = gd.allocator;
                item_alloc.destroy(gd);
            },
            2 => {
                const td = @as(*TableDetails, @ptrCast(@alignCast(ext.ptr)));
                item_alloc = td.allocator;
                item_alloc.destroy(td);
            },
            3 => {
                const md = @as(*MemoryDetails, @ptrCast(@alignCast(ext.ptr)));
                item_alloc = md.allocator;
                item_alloc.destroy(md);
            },
            4 => {
                const tag_d = @as(*TagDetails, @ptrCast(@alignCast(ext.ptr)));
                item_alloc = tag_d.allocator;
                item_alloc.destroy(tag_d);
            },
            else => {},
        }
    }
    item_alloc.destroy(ext);
}

pub fn cKindToValType(kind: u8) ?types.ValType {
    return switch (kind) {
        0 => .i32,
        1 => .i64,
        2 => .f32,
        3 => .f64,
        128 => .anyref,
        129 => .funcref,
        0x7F => .i32,
        0x7E => .i64,
        0x7D => .f32,
        0x7C => .f64,
        0x6F => .externref,
        0x6E => .anyref,
        0x70 => .funcref,
        else => null,
    };
}

pub fn valTypeToCKind(vt: types.ValType) u8 {
    return switch (vt) {
        .i32 => 0,
        .i64 => 1,
        .f32 => 2,
        .f64 => 3,
        .anyref, .externref, .eqref, .i31ref, .structref, .arrayref => 128,
        .funcref, .contref => 129,
        else => 0,
    };
}

pub export fn wasm_valtype_new(kind: u8) ?*wasm_valtype_t {
    const vt = cKindToValType(kind) orelse return null;
    const p = std.heap.c_allocator.create(wasm_valtype_t) catch return null;
    p.* = vt;
    return p;
}

pub export fn wasm_valtype_delete(vt: ?*wasm_valtype_t) void {
    if (vt) |p| std.heap.c_allocator.destroy(p);
}

pub export fn wasm_valtype_kind(vt: ?*wasm_valtype_t) u8 {
    return if (vt) |p| valTypeToCKind(p.*) else 0;
}

pub export fn wasm_valtype_vec_new_empty(v: ?*wasm_valtype_vec_stub) void {
    if (v) |p| {
        p.size = 0;
        p.data = undefined;
    }
}

pub export fn wasm_valtype_vec_new_uninitialized(v: ?*wasm_valtype_vec_stub, s: usize) void {
    if (v) |p| {
        p.size = 0;
        p.data = undefined;
        if (s == 0) return;
        const allocated = std.heap.c_allocator.alloc(?*wasm_valtype_t, s) catch return;
        @memset(allocated, null);
        p.data = allocated.ptr;
        p.size = s;
    }
}

pub export fn wasm_valtype_vec_delete(v: ?*wasm_valtype_vec_stub) void {
    if (v) |p| {
        if (p.size > 0 and @intFromPtr(p.data) != 0) {
            std.heap.c_allocator.free(p.data[0..p.size]);
        }
        p.size = 0;
        p.data = undefined;
    }
}

pub export fn wasm_val_vec_new_empty(v: ?*wasm_val_vec_stub) void {
    if (v) |p| {
        p.size = 0;
        p.data = undefined;
    }
}

pub export fn wasm_val_vec_new_uninitialized(v: ?*wasm_val_vec_stub, s: usize) void {
    if (v) |p| {
        p.size = 0;
        p.data = undefined;
        if (s == 0) return;
        const allocated = std.heap.c_allocator.alloc(wasm_val_t, s) catch return;
        p.data = allocated.ptr;
        p.size = s;
    }
}

pub export fn wasm_val_vec_delete(v: ?*wasm_val_vec_stub) void {
    if (v) |p| {
        if (p.size > 0 and @intFromPtr(p.data) != 0) {
            std.heap.c_allocator.free(p.data[0..p.size]);
        }
        p.size = 0;
        p.data = undefined;
    }
}

pub export fn wasm_valtype_new_i32() ?*wasm_valtype_t {
    return wasm_valtype_new(0x7F);
}
pub export fn wasm_valtype_new_i64() ?*wasm_valtype_t {
    return wasm_valtype_new(0x7E);
}
pub export fn wasm_valtype_new_f32() ?*wasm_valtype_t {
    return wasm_valtype_new(0x7D);
}
pub export fn wasm_valtype_new_f64() ?*wasm_valtype_t {
    return wasm_valtype_new(0x7C);
}
pub export fn wasm_valtype_new_anyref() ?*wasm_valtype_t {
    return wasm_valtype_new(128);
}
pub export fn wasm_valtype_new_funcref() ?*wasm_valtype_t {
    return wasm_valtype_new(129);
}

pub const wasm_functype_t = struct {
    params: []?*wasm_valtype_t,
    results: []?*wasm_valtype_t,
    allocator: std.mem.Allocator,
};

fn cloneValTypeSlice(alloc: std.mem.Allocator, src: *const wasm_valtype_vec_stub) ![]?*wasm_valtype_t {
    if (src.size > 0 and @intFromPtr(src.data) == 0) return error.InvalidValTypeVec;
    const dst = try alloc.alloc(?*wasm_valtype_t, src.size);
    var filled: usize = 0;
    errdefer {
        for (dst[0..filled]) |item| {
            if (item) |p| alloc.destroy(p);
        }
        alloc.free(dst);
    }
    while (filled < src.size) : (filled += 1) {
        if (src.data[filled]) |src_vt| {
            const cloned = try alloc.create(wasm_valtype_t);
            cloned.* = src_vt.*;
            dst[filled] = cloned;
        } else {
            dst[filled] = null;
        }
    }
    return dst;
}

pub export fn wasm_functype_new(params: ?*const wasm_valtype_vec_stub, results: ?*const wasm_valtype_vec_stub) ?*wasm_functype_t {
    if (params == null or results == null) return null;
    const alloc = std.heap.c_allocator;
    const ft = alloc.create(wasm_functype_t) catch return null;

    const params_copy = cloneValTypeSlice(alloc, params.?) catch {
        alloc.destroy(ft);
        return null;
    };
    const results_copy = cloneValTypeSlice(alloc, results.?) catch {
        for (params_copy) |item| {
            if (item) |p| alloc.destroy(p);
        }
        alloc.free(params_copy);
        alloc.destroy(ft);
        return null;
    };

    ft.* = .{
        .params = params_copy,
        .results = results_copy,
        .allocator = alloc,
    };
    return ft;
}

pub export fn wasm_functype_delete(ft: ?*wasm_functype_t) void {
    if (ft) |ptr| {
        const alloc = ptr.allocator;
        for (ptr.params) |item| {
            if (item) |p| alloc.destroy(p);
        }
        for (ptr.results) |item| {
            if (item) |p| alloc.destroy(p);
        }
        alloc.free(ptr.params);
        alloc.free(ptr.results);
        alloc.destroy(ptr);
    }
}
