const std = @import("std");
const vm = @import("../vm.zig");
const decoder = @import("../decoder.zig");
const validator = @import("../validator.zig");
const c_types = @import("wasm_c_types.zig");

const wasm_byte_vec_t = c_types.wasm_byte_vec_t;
const wasm_engine_t = c_types.wasm_engine_t;
const wasm_store_t = c_types.wasm_store_t;
const wasm_module_t = c_types.wasm_module_t;
const wasm_instance_t = c_types.wasm_instance_t;
const wasm_extern_t = c_types.wasm_extern_t;
const wasm_extern_vec_stub = c_types.wasm_extern_vec_stub;
const wasm_trap_t = c_types.wasm_trap_t;
const FuncDetails = c_types.FuncDetails;
const MemoryDetails = c_types.MemoryDetails;
const TableDetails = c_types.TableDetails;
const GlobalDetails = c_types.GlobalDetails;
const TagDetails = c_types.TagDetails;

pub export fn wasm_engine_new() ?*wasm_engine_t {
    const allocator = std.heap.c_allocator;
    const eng = allocator.create(wasm_engine_t) catch return null;
    eng.* = .{ .allocator = allocator };
    return eng;
}

pub export fn wasm_engine_delete(p: ?*wasm_engine_t) void {
    if (p) |ptr| {
        if (ptr.magic != wasm_engine_t.ENGINE_MAGIC) return;
        ptr.magic = 0;
        ptr.allocator.destroy(ptr);
    }
}

pub export fn wasm_store_new(engine: ?*wasm_engine_t) ?*wasm_store_t {
    const eng = engine orelse return null;
    if (eng.magic != wasm_engine_t.ENGINE_MAGIC) return null;
    const allocator = eng.allocator;
    const s = allocator.create(wasm_store_t) catch return null;
    s.* = .{
        .store = vm.Store.init(allocator),
        .allocator = allocator,
    };
    return s;
}

pub export fn wasm_store_delete(s: ?*wasm_store_t) void {
    if (s) |ptr| {
        const alloc = ptr.allocator;
        ptr.store.deinit();
        alloc.destroy(ptr);
    }
}

pub export fn wasm_module_new(s: ?*wasm_store_t, binary: ?*const wasm_byte_vec_t) ?*wasm_module_t {
    const store_wrap = s orelse return null;
    const bin = binary orelse return null;
    if (bin.size > 0 and @intFromPtr(bin.data) == 0) return null;

    const data: []const u8 = if (bin.size == 0) &.{} else bin.data[0..bin.size];
    var dec = decoder.Decoder.init(data);
    var mod = dec.decode(store_wrap.allocator) catch return null;
    errdefer mod.deinit();

    var val = validator.Validator.init(store_wrap.allocator, &mod);
    val.validate() catch return null;

    const m = store_wrap.allocator.create(wasm_module_t) catch return null;
    m.* = .{ .module = mod, .allocator = store_wrap.allocator };
    return m;
}

pub export fn wasm_module_validate(s: ?*wasm_store_t, binary: ?*const wasm_byte_vec_t) bool {
    const store_wrap = s orelse return false;
    const bin = binary orelse return false;
    if (bin.size > 0 and @intFromPtr(bin.data) == 0) return false;

    const data: []const u8 = if (bin.size == 0) &.{} else bin.data[0..bin.size];
    var dec = decoder.Decoder.init(data);
    var mod = dec.decode(store_wrap.allocator) catch return false;
    defer mod.deinit();
    var val = validator.Validator.init(store_wrap.allocator, &mod);
    val.validate() catch return false;
    return true;
}

pub export fn wasm_module_delete(m: ?*wasm_module_t) void {
    if (m) |ptr| {
        ptr.module.deinit();
        ptr.allocator.destroy(ptr);
    }
}

fn setTrap(traps: ?*?*wasm_trap_t, alloc: std.mem.Allocator, msg: []const u8) void {
    if (traps) |tp| {
        tp.* = c_types.createTrap(alloc, msg);
    }
}

pub export fn wasm_instance_new(
    s: ?*wasm_store_t,
    m: ?*wasm_module_t,
    imports: ?[*]const ?*const wasm_extern_t,
    traps: ?*?*wasm_trap_t,
) ?*wasm_instance_t {
    if (traps) |tp| tp.* = null;
    const store_wrap = s orelse {
        setTrap(traps, std.heap.c_allocator, "invalid store");
        return null;
    };
    const mod_wrap = m orelse {
        setTrap(traps, store_wrap.allocator, "invalid module");
        return null;
    };

    var linker = vm.Linker.init(store_wrap.allocator);
    defer linker.deinit();

    if (mod_wrap.module.imports.len > 0) {
        const imp_array = imports orelse {
            setTrap(traps, store_wrap.allocator, "missing imports");
            return null;
        };
        for (mod_wrap.module.imports, 0..) |imp_decl, idx| {
            const ext = imp_array[idx] orelse {
                setTrap(traps, store_wrap.allocator, "null import");
                return null;
            };
            const raw_ptr = @intFromPtr(ext.ptr);
            if (raw_ptr == 0 or raw_ptr == 0x1000) {
                setTrap(traps, store_wrap.allocator, "invalid extern pointer");
                return null;
            }
            const ext_val: vm.ExternalValue = switch (ext.kind) {
                0 => blk: {
                    const d = @as(*const FuncDetails, @ptrCast(@alignCast(ext.ptr)));
                    if (d.store != &store_wrap.store) {
                        setTrap(traps, store_wrap.allocator, "foreign store import");
                        return null;
                    }
                    break :blk .{ .func = d.func_addr };
                },
                1 => blk: {
                    const d = @as(*const GlobalDetails, @ptrCast(@alignCast(ext.ptr)));
                    if (d.store != &store_wrap.store) {
                        setTrap(traps, store_wrap.allocator, "foreign store import");
                        return null;
                    }
                    break :blk .{ .global = d.global_addr };
                },
                2 => blk: {
                    const d = @as(*const TableDetails, @ptrCast(@alignCast(ext.ptr)));
                    if (d.store != &store_wrap.store) {
                        setTrap(traps, store_wrap.allocator, "foreign store import");
                        return null;
                    }
                    break :blk .{ .table = d.table_addr };
                },
                3 => blk: {
                    const d = @as(*const MemoryDetails, @ptrCast(@alignCast(ext.ptr)));
                    if (d.store != &store_wrap.store) {
                        setTrap(traps, store_wrap.allocator, "foreign store import");
                        return null;
                    }
                    break :blk .{ .memory = d.mem_addr };
                },
                4 => blk: {
                    const d = @as(*const TagDetails, @ptrCast(@alignCast(ext.ptr)));
                    if (d.store != &store_wrap.store) {
                        setTrap(traps, store_wrap.allocator, "foreign store import");
                        return null;
                    }
                    break :blk .{ .tag = d.tag_addr };
                },
                else => {
                    setTrap(traps, store_wrap.allocator, "invalid extern kind");
                    return null;
                },
            };
            linker.define(imp_decl.module, imp_decl.name, ext_val) catch |err| {
                setTrap(traps, store_wrap.allocator, @errorName(err));
                return null;
            };
        }
    }

    const inst = vm.instantiateUnchecked(store_wrap.allocator, &store_wrap.store, &mod_wrap.module, &linker) catch |err| {
        setTrap(traps, store_wrap.allocator, @errorName(err));
        return null;
    };
    const i = store_wrap.allocator.create(wasm_instance_t) catch {
        inst.deinit();
        setTrap(traps, store_wrap.allocator, "OutOfMemory");
        return null;
    };
    i.* = .{ .instance = inst, .store = &store_wrap.store, .allocator = store_wrap.allocator };
    return i;
}

pub export fn wasm_instance_delete(i: ?*wasm_instance_t) void {
    if (i) |ptr| {
        ptr.instance.deinit();
        ptr.allocator.destroy(ptr);
    }
}

pub export fn wasm_instance_exports(i: ?*wasm_instance_t, out: ?*wasm_extern_vec_stub) void {
    if (out) |o| {
        o.size = 0;
        o.data = undefined;
    }
    if (i == null or out == null) return;
    const inst = i.?.instance;
    const item_alloc = i.?.allocator;
    const vec_alloc = std.heap.c_allocator;
    if (inst.exports.len == 0) return;

    const exts = vec_alloc.alloc(?*wasm_extern_t, inst.exports.len) catch return;
    var filled: usize = 0;

    const allocateExports = struct {
        fn build(
            allocator: std.mem.Allocator,
            instance: *vm.Instance,
            dest: []?*wasm_extern_t,
            count: *usize,
        ) !void {
            for (instance.exports, 0..) |exp, idx| {
                const e = try allocator.create(wasm_extern_t);
                errdefer allocator.destroy(e);
                switch (exp.value) {
                    .func => |addr| {
                        const fd = try allocator.create(FuncDetails);
                        fd.* = .{ .store = instance.store, .func_addr = addr, .allocator = allocator };
                        e.* = .{ .kind = 0, .ptr = fd };
                    },
                    .global => |addr| {
                        const gd = try allocator.create(GlobalDetails);
                        gd.* = .{ .store = instance.store, .global_addr = addr, .allocator = allocator };
                        e.* = .{ .kind = 1, .ptr = gd };
                    },
                    .table => |addr| {
                        const td = try allocator.create(TableDetails);
                        td.* = .{ .store = instance.store, .table_addr = addr, .allocator = allocator };
                        e.* = .{ .kind = 2, .ptr = td };
                    },
                    .memory => |addr| {
                        const md = try allocator.create(MemoryDetails);
                        md.* = .{ .store = instance.store, .mem_addr = addr, .allocator = allocator };
                        e.* = .{ .kind = 3, .ptr = md };
                    },
                    .tag => |addr| {
                        const tag_d = try allocator.create(TagDetails);
                        tag_d.* = .{ .store = instance.store, .tag_addr = addr, .allocator = allocator };
                        e.* = .{ .kind = 4, .ptr = tag_d };
                    },
                }
                dest[idx] = e;
                count.* = idx + 1;
            }
        }
    }.build;

    allocateExports(item_alloc, inst, exts, &filled) catch {
        for (exts[0..filled]) |maybe_ext| {
            if (maybe_ext) |ext| c_types.freeExternItem(item_alloc, ext);
        }
        vec_alloc.free(exts);
        return;
    };
    out.?.size = exts.len;
    out.?.data = exts.ptr;
}
