const std = @import("std");
const api = @import("wasm_c_api.zig");
const BlockingMutex = @import("../module.zig").BlockingMutex;

var globaltype_registry_mutex: BlockingMutex = .{};
var globaltype_registry: ?std.AutoHashMap(usize, void) = null;

fn registerGlobalType(gt: *const wasm_globaltype_t) void {
    globaltype_registry_mutex.lock();
    defer globaltype_registry_mutex.unlock();

    if (globaltype_registry == null) {
        globaltype_registry = std.AutoHashMap(usize, void).init(std.heap.c_allocator);
    }
    globaltype_registry.?.put(@intFromPtr(gt), {}) catch {};
}

fn unregisterGlobalType(gt: *const wasm_globaltype_t) void {
    globaltype_registry_mutex.lock();
    defer globaltype_registry_mutex.unlock();

    if (globaltype_registry) |*reg| {
        _ = reg.remove(@intFromPtr(gt));
        if (reg.count() == 0) {
            reg.deinit();
            globaltype_registry = null;
        }
    }
}

pub fn isRegisteredGlobalType(ptr: ?*const anyopaque) bool {
    const p = ptr orelse return false;
    globaltype_registry_mutex.lock();
    defer globaltype_registry_mutex.unlock();

    if (globaltype_registry) |*reg| {
        return reg.contains(@intFromPtr(p));
    }
    return false;
}

pub const wasm_globaltype_t = struct {
    content: u8,
    mutability: u8,
    allocator: std.mem.Allocator,
};

pub const wasm_memorytype_t = struct {
    limits: api.wasm_limits_t,
    allocator: std.mem.Allocator,
};

pub const wasm_tabletype_t = struct {
    limits: api.wasm_limits_t,
    elem_kind: u8,
    allocator: std.mem.Allocator,
};

pub export fn wasm_globaltype_new(vt: ?*api.wasm_valtype_t, mutability: u8) ?*wasm_globaltype_t {
    const alloc = std.heap.c_allocator;
    const gt = alloc.create(wasm_globaltype_t) catch return null;
    gt.* = .{
        .content = if (vt) |v| api.valTypeToCKind(v.*) else 0,
        .mutability = mutability,
        .allocator = alloc,
    };
    registerGlobalType(gt);
    return gt;
}

pub export fn wasm_globaltype_delete(gt: ?*wasm_globaltype_t) void {
    if (gt) |p| {
        unregisterGlobalType(p);
        p.allocator.destroy(p);
    }
}

pub export fn wasm_memorytype_new(lim: ?*const api.wasm_limits_t) ?*wasm_memorytype_t {
    if (lim == null) return null;
    const alloc = std.heap.c_allocator;
    const mt = alloc.create(wasm_memorytype_t) catch return null;
    mt.* = .{ .limits = lim.?.*, .allocator = alloc };
    return mt;
}

pub export fn wasm_memorytype_delete(mt: ?*wasm_memorytype_t) void {
    if (mt) |p| p.allocator.destroy(p);
}

pub export fn wasm_tabletype_new(vt: ?*api.wasm_valtype_t, lim: ?*const api.wasm_limits_t) ?*wasm_tabletype_t {
    if (lim == null) return null;
    const alloc = std.heap.c_allocator;
    const tt = alloc.create(wasm_tabletype_t) catch return null;
    tt.* = .{
        .limits = lim.?.*,
        .elem_kind = if (vt) |v| api.valTypeToCKind(v.*) else 129,
        .allocator = alloc,
    };
    return tt;
}

pub export fn wasm_tabletype_delete(tt: ?*wasm_tabletype_t) void {
    if (tt) |p| p.allocator.destroy(p);
}

pub export fn wasm_globaltype_content(gt: ?*const wasm_globaltype_t) u8 {
    return if (gt) |g| g.content else 0;
}

pub export fn wasm_memorytype_limits(mt: ?*const wasm_memorytype_t) ?*const api.wasm_limits_t {
    return if (mt) |m| &m.limits else null;
}

pub export fn wasm_tabletype_limits(tt: ?*const wasm_tabletype_t) ?*const api.wasm_limits_t {
    return if (tt) |t| &t.limits else null;
}
