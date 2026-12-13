const std = @import("std");
const types = @import("../types.zig");
const vm = @import("../vm.zig");
const c_types = @import("wasm_c_types.zig");
const ref_types = @import("wasm_c_ref_types.zig");

const wasm_val_t = c_types.wasm_val_t;
const wasm_val_vec_stub = c_types.wasm_val_vec_stub;
const wasm_store_t = c_types.wasm_store_t;
const wasm_extern_t = c_types.wasm_extern_t;
const wasm_func_t = c_types.wasm_func_t;
const wasm_memory_t = c_types.wasm_memory_t;
const wasm_global_t = c_types.wasm_global_t;
const wasm_extern_vec_stub = c_types.wasm_extern_vec_stub;
const wasm_limits_t = c_types.wasm_limits_t;
const FuncDetails = c_types.FuncDetails;
const MemoryDetails = c_types.MemoryDetails;
const TableDetails = c_types.TableDetails;
const GlobalDetails = c_types.GlobalDetails;
const TagDetails = c_types.TagDetails;

pub export fn wasm_func_call(f: ?*wasm_func_t, args: ?*const wasm_val_vec_stub, results: ?*wasm_val_vec_stub) ?*anyopaque {
    if (f == null or args == null or results == null) {
        return @ptrCast(c_types.createTrap(std.heap.c_allocator, "invalid arguments"));
    }

    const ext = @as(*wasm_extern_t, @ptrCast(@alignCast(f)));
    const raw_ptr = @intFromPtr(ext.ptr);
    if (ext.kind != 0 or raw_ptr == 0 or raw_ptr == 0x1000) {
        return @ptrCast(c_types.createTrap(std.heap.c_allocator, "invalid extern function"));
    }
    const details = @as(*FuncDetails, @ptrCast(@alignCast(ext.ptr)));
    const alloc = details.allocator;

    if (details.func_addr >= details.store.funcs.items.len) {
        return @ptrCast(c_types.createTrap(alloc, "invalid function address"));
    }
    const func_inst = details.store.funcs.items[details.func_addr];
    const func_type = switch (func_inst) {
        .wasm => |w| w.type,
        .host => |h| h.type,
    };

    if (args.?.size != func_type.params.len) {
        return @ptrCast(c_types.createTrap(alloc, "argument count mismatch"));
    }
    if (args.?.size > 0 and @intFromPtr(args.?.data) == 0) {
        return @ptrCast(c_types.createTrap(alloc, "null args data"));
    }
    if (results.?.size < func_type.results.len) {
        return @ptrCast(c_types.createTrap(alloc, "result buffer too small"));
    }
    if (results.?.size > 0 and @intFromPtr(results.?.data) == 0) {
        return @ptrCast(c_types.createTrap(alloc, "null results data"));
    }

    const zig_args = alloc.alloc(types.Value, args.?.size) catch {
        return @ptrCast(c_types.createTrap(alloc, "OutOfMemory"));
    };
    defer alloc.free(zig_args);
    for (0..args.?.size) |i| {
        zig_args[i] = args.?.data[i].toValueForType(func_type.params[i]) orelse {
            return @ptrCast(c_types.createTrap(alloc, "argument type mismatch"));
        };
    }

    const run_res = vm.invokeFunction(alloc, details.store, details.func_addr, zig_args) catch |err| {
        return @ptrCast(c_types.createTrap(alloc, @errorName(err)));
    };
    defer alloc.free(run_res);

    for (run_res, 0..) |val, i| {
        results.?.data[i] = wasm_val_t.fromValue(val);
    }

    return null;
}

pub export fn wasm_extern_as_func(e: ?*wasm_extern_t) ?*wasm_func_t {
    if (e == null or e.?.kind != 0) return null;
    return @as(?*wasm_func_t, @ptrCast(@alignCast(e)));
}

pub export fn wasm_memory_new(s: ?*wasm_store_t, lim: ?*const wasm_limits_t) ?*wasm_memory_t {
    const store_wrap = s orelse return null;
    const alloc = store_wrap.allocator;
    const min = if (lim) |l| l.min else 1;
    const max = if (lim) |l| (if (l.max == 0xFFFF_FFFF) null else l.max) else null;

    var mem_inst = vm.MemoryInstance.init(alloc, .{ .min = min, .max = max }) catch return null;
    const mem_addr = @as(u32, @intCast(store_wrap.store.mems.items.len));
    store_wrap.store.mems.append(store_wrap.store.allocator, mem_inst) catch {
        mem_inst.deinit(alloc);
        return null;
    };

    const m = alloc.create(wasm_extern_t) catch {
        var popped = store_wrap.store.mems.pop().?;
        popped.deinit(alloc);
        return null;
    };
    const md = alloc.create(MemoryDetails) catch {
        alloc.destroy(m);
        var popped = store_wrap.store.mems.pop().?;
        popped.deinit(alloc);
        return null;
    };
    md.* = .{ .store = &store_wrap.store, .mem_addr = mem_addr, .allocator = alloc };
    m.* = .{ .kind = 3, .ptr = md };
    return @ptrCast(@alignCast(m));
}

pub export fn wasm_memory_delete(p: ?*wasm_memory_t) void {
    if (p) |ptr| {
        const ext = @as(*wasm_extern_t, @ptrCast(@alignCast(ptr)));
        const raw_ptr = @intFromPtr(ext.ptr);
        if (ext.kind == 3 and raw_ptr != 0 and raw_ptr != 0x1000) {
            const md = @as(*MemoryDetails, @ptrCast(@alignCast(ext.ptr)));
            const alloc = md.allocator;
            alloc.destroy(md);
            alloc.destroy(ext);
        } else {
            std.heap.c_allocator.destroy(ext);
        }
    }
}

pub export fn wasm_memory_data(p: ?*anyopaque) ?[*]u8 {
    if (p == null) return null;
    const ext = @as(*wasm_extern_t, @ptrCast(@alignCast(p)));
    const raw_ptr = @intFromPtr(ext.ptr);
    if (ext.kind != 3 or raw_ptr == 0 or raw_ptr == 0x1000) return null;
    const mem = @as(*MemoryDetails, @ptrCast(@alignCast(ext.ptr)));
    if (mem.mem_addr >= mem.store.mems.items.len) return null;
    return mem.store.mems.items[mem.mem_addr].data.ptr;
}

pub export fn wasm_memory_data_size(p: ?*anyopaque) usize {
    if (p == null) return 0;
    const ext = @as(*wasm_extern_t, @ptrCast(@alignCast(p)));
    const raw_ptr = @intFromPtr(ext.ptr);
    if (ext.kind != 3 or raw_ptr == 0 or raw_ptr == 0x1000) return 0;
    const mem = @as(*MemoryDetails, @ptrCast(@alignCast(ext.ptr)));
    if (mem.mem_addr >= mem.store.mems.items.len) return 0;
    return mem.store.mems.items[mem.mem_addr].data.len;
}

pub export fn wasm_global_new(s: ?*wasm_store_t, gt: ?*anyopaque, val: ?*const wasm_val_t) ?*wasm_global_t {
    const store_wrap = s orelse return null;
    const val_ptr = val orelse return null;
    const alloc = store_wrap.allocator;

    var is_mutable = true;
    var init_val = val_ptr.toValue();

    if (gt) |gt_ptr| {
        if (ref_types.isRegisteredGlobalType(gt_ptr)) {
            const gtype = @as(*const ref_types.wasm_globaltype_t, @ptrCast(@alignCast(gt_ptr)));
            is_mutable = gtype.mutability != 0;
            if (c_types.cKindToValType(gtype.content)) |expected_vt| {
                init_val = val_ptr.toValueForType(expected_vt) orelse return null;
            }
        }
    }

    const glob_inst = vm.GlobalInstance.init(init_val, is_mutable);
    const global_addr = @as(u32, @intCast(store_wrap.store.globals.items.len));
    store_wrap.store.globals.append(store_wrap.store.allocator, glob_inst) catch return null;

    const g = alloc.create(wasm_extern_t) catch {
        _ = store_wrap.store.globals.pop();
        return null;
    };
    const gd = alloc.create(GlobalDetails) catch {
        alloc.destroy(g);
        _ = store_wrap.store.globals.pop();
        return null;
    };
    gd.* = .{ .store = &store_wrap.store, .global_addr = global_addr, .allocator = alloc };
    g.* = .{ .kind = 1, .ptr = gd };
    return @ptrCast(@alignCast(g));
}

pub export fn wasm_global_delete(g: ?*wasm_global_t) void {
    if (g) |ptr| {
        const ext = @as(*wasm_extern_t, @ptrCast(@alignCast(ptr)));
        const raw_ptr = @intFromPtr(ext.ptr);
        if (ext.kind == 1 and raw_ptr != 0 and raw_ptr != 0x1000) {
            const gd = @as(*GlobalDetails, @ptrCast(@alignCast(ext.ptr)));
            const alloc = gd.allocator;
            alloc.destroy(gd);
            alloc.destroy(ext);
        } else {
            std.heap.c_allocator.destroy(ext);
        }
    }
}

pub export fn wasm_global_get(g: ?*wasm_global_t, out: ?*wasm_val_t) void {
    if (g == null or out == null) return;
    const ext = @as(*wasm_extern_t, @ptrCast(@alignCast(g)));
    const raw_ptr = @intFromPtr(ext.ptr);
    if (ext.kind != 1 or raw_ptr == 0 or raw_ptr == 0x1000) return;
    const gd = @as(*GlobalDetails, @ptrCast(@alignCast(ext.ptr)));
    if (gd.global_addr >= gd.store.globals.items.len) return;
    out.?.* = wasm_val_t.fromValue(gd.store.globals.items[gd.global_addr].value);
}

pub export fn wasm_global_set(g: ?*wasm_global_t, val: ?*const wasm_val_t) void {
    if (g == null or val == null) return;
    const ext = @as(*wasm_extern_t, @ptrCast(@alignCast(g)));
    const raw_ptr = @intFromPtr(ext.ptr);
    if (ext.kind != 1 or raw_ptr == 0 or raw_ptr == 0x1000) return;
    const gd = @as(*GlobalDetails, @ptrCast(@alignCast(ext.ptr)));
    if (gd.global_addr >= gd.store.globals.items.len) return;

    const glob = &gd.store.globals.items[gd.global_addr];
    if (!glob.mutable) return;
    const new_val = val.?.toValueForType(glob.val_type) orelse return;
    if (!new_val.getType().isSubtypeOf(glob.val_type)) return;
    glob.value = new_val;
}

pub export fn wasm_extern_kind(p: ?*wasm_extern_t) u8 {
    return if (p) |ptr| ptr.kind else 0;
}

/// Returns a borrowed `wasm_extern_t` view whose lifetime remains tied to `p`.
pub export fn wasm_func_as_extern(p: ?*anyopaque) ?*wasm_extern_t {
    return @as(?*wasm_extern_t, @ptrCast(@alignCast(p)));
}

/// Returns a borrowed `wasm_extern_t` view whose lifetime remains tied to `p`.
pub export fn wasm_global_as_extern(p: ?*anyopaque) ?*wasm_extern_t {
    return @as(?*wasm_extern_t, @ptrCast(@alignCast(p)));
}

/// Returns a borrowed `wasm_extern_t` view whose lifetime remains tied to `p`.
pub export fn wasm_memory_as_extern(p: ?*anyopaque) ?*wasm_extern_t {
    return @as(?*wasm_extern_t, @ptrCast(@alignCast(p)));
}

pub export fn wasm_extern_as_memory(e: ?*wasm_extern_t) ?*wasm_memory_t {
    if (e == null or e.?.kind != 3) return null;
    return @as(?*wasm_memory_t, @ptrCast(@alignCast(e)));
}

pub export fn wasm_extern_as_global(e: ?*wasm_extern_t) ?*wasm_global_t {
    if (e == null or e.?.kind != 1) return null;
    return @as(?*wasm_global_t, @ptrCast(@alignCast(e)));
}

pub export fn wasm_extern_vec_new_empty(v: ?*wasm_extern_vec_stub) void {
    if (v) |p| {
        p.size = 0;
        p.data = undefined;
    }
}

pub export fn wasm_extern_vec_copy(out: ?*wasm_extern_vec_stub, src: ?*const wasm_extern_vec_stub) void {
    if (out) |o| {
        o.size = 0;
        o.data = undefined;
    }
    if (out == null or src == null) return;
    if (src.?.size == 0) return;
    if (@intFromPtr(src.?.data) == 0) return;

    const alloc = std.heap.c_allocator;
    const data = alloc.alloc(?*wasm_extern_t, src.?.size) catch return;
    var filled: usize = 0;

    const copyItems = struct {
        fn run(allocator: std.mem.Allocator, src_items: []const ?*wasm_extern_t, dest: []?*wasm_extern_t, count: *usize) !void {
            for (src_items, 0..) |maybe_ext, idx| {
                if (maybe_ext) |ext| {
                    const e = try allocator.create(wasm_extern_t);
                    errdefer allocator.destroy(e);
                    e.kind = ext.kind;
                    const raw_ptr = @intFromPtr(ext.ptr);
                    if (raw_ptr != 0x1000 and raw_ptr != 0) {
                        e.ptr = switch (ext.kind) {
                            0 => blk: {
                                const src_fd = @as(*FuncDetails, @ptrCast(@alignCast(ext.ptr)));
                                const fd = try allocator.create(FuncDetails);
                                fd.* = .{ .store = src_fd.store, .func_addr = src_fd.func_addr, .allocator = allocator };
                                break :blk fd;
                            },
                            1 => blk: {
                                const src_gd = @as(*GlobalDetails, @ptrCast(@alignCast(ext.ptr)));
                                const gd = try allocator.create(GlobalDetails);
                                gd.* = .{ .store = src_gd.store, .global_addr = src_gd.global_addr, .allocator = allocator };
                                break :blk gd;
                            },
                            2 => blk: {
                                const src_td = @as(*TableDetails, @ptrCast(@alignCast(ext.ptr)));
                                const td = try allocator.create(TableDetails);
                                td.* = .{ .store = src_td.store, .table_addr = src_td.table_addr, .allocator = allocator };
                                break :blk td;
                            },
                            3 => blk: {
                                const src_md = @as(*MemoryDetails, @ptrCast(@alignCast(ext.ptr)));
                                const md = try allocator.create(MemoryDetails);
                                md.* = .{ .store = src_md.store, .mem_addr = src_md.mem_addr, .allocator = allocator };
                                break :blk md;
                            },
                            4 => blk: {
                                const src_tag = @as(*TagDetails, @ptrCast(@alignCast(ext.ptr)));
                                const td = try allocator.create(TagDetails);
                                td.* = .{ .store = src_tag.store, .tag_addr = src_tag.tag_addr, .allocator = allocator };
                                break :blk td;
                            },
                            else => ext.ptr,
                        };
                    } else {
                        e.ptr = ext.ptr;
                    }
                    dest[idx] = e;
                } else {
                    dest[idx] = null;
                }
                count.* = idx + 1;
            }
        }
    }.run;

    copyItems(alloc, src.?.data[0..src.?.size], data, &filled) catch {
        for (data[0..filled]) |maybe_ext| {
            if (maybe_ext) |ext| c_types.freeExternItem(alloc, ext);
        }
        alloc.free(data);
        return;
    };
    out.?.size = src.?.size;
    out.?.data = data.ptr;
}

pub export fn wasm_extern_vec_delete(v: ?*wasm_extern_vec_stub) void {
    if (v) |p| {
        if (p.size > 0 and @intFromPtr(p.data) != 0) {
            const alloc = std.heap.c_allocator;
            const slice = p.data[0..p.size];
            for (slice) |maybe_ext| {
                if (maybe_ext) |ext| {
                    c_types.freeExternItem(alloc, ext);
                }
            }
            alloc.free(slice);
        }
        p.size = 0;
        p.data = undefined;
    }
}
