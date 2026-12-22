const std = @import("std");
const vm = @import("vm.zig");
const types = @import("types.zig");
const decoder = @import("decoder.zig");

// FFI implementation for Host Interoperability (Self-hosting)

/// Value struct compatible with C ABI defined in zygos.h.
pub const zygos_value_ffi = extern struct {
    kind: u32,
    val: extern union {
        i32: i32,
        i64: i64,
        f32: f32,
        f64: f64,
        ref: ?*anyopaque,
    },

    pub fn toNative(self: zygos_value_ffi) types.Value {
        return switch (self.kind) {
            0 => .{ .i32 = self.val.i32 },
            1 => .{ .i64 = self.val.i64 },
            2 => .{ .f32 = self.val.f32 },
            3 => .{ .f64 = self.val.f64 },
            4 => .{ .externref = if (self.val.ref) |p| @truncate(@intFromPtr(p) - 1) else null },
            5 => .{ .funcref = if (self.val.ref) |p| @truncate(@intFromPtr(p) - 1) else null },
            else => .{ .i32 = 0 },
        };
    }

    pub fn fromNative(val: types.Value) zygos_value_ffi {
        return switch (val) {
            .i32 => |v| .{ .kind = 0, .val = .{ .i32 = v } },
            .i64 => |v| .{ .kind = 1, .val = .{ .i64 = v } },
            .f32 => |v| .{ .kind = 2, .val = .{ .f32 = v } },
            .f64 => |v| .{ .kind = 3, .val = .{ .f64 = v } },
            .externref => |maybe_idx| .{
                .kind = 4,
                .val = .{ .ref = if (maybe_idx) |idx| @ptrFromInt(@as(usize, idx) + 1) else null },
            },
            .funcref => |maybe_idx| .{
                .kind = 5,
                .val = .{ .ref = if (maybe_idx) |idx| @ptrFromInt(@as(usize, idx) + 1) else null },
            },
            else => .{ .kind = 0, .val = .{ .i32 = 0 } },
        };
    }
};

pub export fn zygos_version() u32 {
    // Packed: major*1000000 + minor*1000 + patch (mirrors ZYGOS_MAKE_VERSION: 0.1.0)
    return 0 * 1_000_000 + 1 * 1_000 + 0;
}

pub export fn zygos_store_init() ?*vm.Store {
    const allocator = vm.allocator.getDefaultAllocator();
    const store_ptr = allocator.create(vm.Store) catch return null;
    store_ptr.* = vm.Store.init(allocator);
    return store_ptr;
}

/// Creates a store with a host memory ceiling of `max_mem` bytes:
/// every allocation routed through the store allocator, guest
/// memory included, is charged against the ceiling and fails with
/// OutOfMemory past it. Pairs with zygos_store_deinit.
pub export fn zygos_store_init_limited(max_mem: usize) ?*vm.Store {
    const allocator = vm.allocator.getDefaultAllocator();
    const store_ptr = allocator.create(vm.Store) catch return null;
    store_ptr.* = vm.Store.initLimited(allocator, max_mem) catch {
        allocator.destroy(store_ptr);
        return null;
    };
    return store_ptr;
}

pub export fn zygos_store_deinit(store: ?*vm.Store) void {
    const s = store orelse return;
    // The store struct is allocated by the parent allocator in both
    // store constructors. A limited store's own allocator is its
    // quota allocator, which deinit destroys through the parent, so
    // the struct is destroyed through the parent as well; destroying
    // it through the quota allocator would use it after its release.
    const allocator = if (s.quota_allocator) |qa| qa.parent_allocator else s.allocator;
    s.deinit();
    allocator.destroy(s);
}

pub export fn zygos_linker_init() ?*vm.Linker {
    const allocator = vm.allocator.getDefaultAllocator();
    const linker = allocator.create(vm.Linker) catch return null;
    linker.* = vm.Linker.init(allocator);
    return linker;
}

pub export fn zygos_linker_deinit(linker: ?*vm.Linker) void {
    const l = linker orelse return;
    const allocator = l.allocator;
    l.deinit();
    allocator.destroy(l);
}

pub export fn zygos_module_decode(bytes: ?[*]const u8, size: usize, out_module: ?*?*vm.Module) i32 {
    const out = out_module orelse return 1;
    out.* = null;
    if (size > 0 and bytes == null) return 1;

    const allocator = vm.allocator.getDefaultAllocator();
    const slice: []const u8 = if (size == 0) &.{} else bytes.?[0..size];
    var dec = decoder.Decoder.init(slice);
    var module = dec.decode(allocator) catch return 1;
    const heap_mod = allocator.create(vm.Module) catch {
        module.deinit();
        return 1;
    };
    heap_mod.* = module;
    out.* = heap_mod;
    return 0;
}

pub export fn zygos_module_deinit(module: ?*vm.Module) void {
    const m = module orelse return;
    const allocator = m.allocator;
    m.deinit();
    allocator.destroy(m);
}

pub export fn zygos_instantiate(
    store: ?*vm.Store,
    module: ?*vm.Module,
    linker: ?*vm.Linker,
    out_instance: ?*?*vm.Instance,
) i32 {
    const out = out_instance orelse return 1;
    out.* = null;
    const s = store orelse return 1;
    const m = module orelse return 1;

    const allocator = s.allocator;
    var empty_linker: ?vm.Linker = if (linker == null) vm.Linker.init(allocator) else null;
    defer if (empty_linker) |*el| el.deinit();
    const l: *const vm.Linker = if (linker) |lnk| lnk else &(empty_linker.?);
    const instance = vm.instantiate(allocator, s, m, l) catch return 1;
    out.* = instance;
    return 0;
}

pub export fn zygos_instance_deinit(instance: ?*vm.Instance) void {
    const inst = instance orelse return;
    inst.deinit();
}

pub export fn zygos_invoke(
    store: ?*vm.Store,
    instance: ?*vm.Instance,
    func_idx: u32,
    args: ?[*]const zygos_value_ffi,
    args_len: u32,
    results: ?[*]zygos_value_ffi,
    results_len: u32,
    out_len: ?*usize,
) i32 {
    if (out_len) |ol| ol.* = 0;
    const s = store orelse return 1;
    const inst = instance orelse return 1;
    if (args_len > 0 and args == null) return 1;
    if (results_len > 0 and results == null) return 1;

    const allocator = vm.allocator.getDefaultAllocator();
    if (func_idx >= inst.func_addrs.len) return 1;
    const func_addr = inst.func_addrs[func_idx];

    var native_args = allocator.alloc(types.Value, args_len) catch return 1;
    defer allocator.free(native_args);
    if (args) |a| {
        for (a[0..args_len], 0..) |arg, i| {
            native_args[i] = arg.toNative();
        }
    }

    const res = vm.invokeFunction(allocator, s, func_addr, native_args) catch return 1;
    defer allocator.free(res);

    const count = @min(results_len, res.len);
    if (results) |r| {
        for (res[0..count], 0..) |val, i| {
            r[i] = zygos_value_ffi.fromNative(val);
        }
    }
    if (out_len) |ol| ol.* = count;
    return 0;
}

pub export fn zygos_invoke_by_name(
    store: ?*vm.Store,
    instance: ?*vm.Instance,
    name: ?[*:0]const u8,
    args: ?[*]const zygos_value_ffi,
    args_len: u32,
    results: ?[*]zygos_value_ffi,
    results_len: u32,
    out_len: ?*usize,
) i32 {
    if (out_len) |ol| ol.* = 0;
    const s = store orelse return 1;
    const inst = instance orelse return 1;
    const name_ptr = name orelse return 1;
    if (args_len > 0 and args == null) return 1;
    if (results_len > 0 and results == null) return 1;

    const allocator = vm.allocator.getDefaultAllocator();
    const name_slice = std.mem.span(name_ptr);
    for (inst.exports) |exp| {
        if (std.mem.eql(u8, exp.name, name_slice)) {
            if (exp.value != .func) return 2;

            var native_args = allocator.alloc(types.Value, args_len) catch return 1;
            defer allocator.free(native_args);
            if (args) |a| {
                for (a[0..args_len], 0..) |arg, i| {
                    native_args[i] = arg.toNative();
                }
            }

            const res = vm.invokeFunction(allocator, s, exp.value.func, native_args) catch return 1;
            defer allocator.free(res);

            const count = @min(results_len, res.len);
            if (results) |r| {
                for (res[0..count], 0..) |val, i| {
                    r[i] = zygos_value_ffi.fromNative(val);
                }
            }
            if (out_len) |ol| ol.* = count;
            return 0;
        }
    }
    return 3;
}

pub export fn zygos_instance_get_memory(store: ?*vm.Store, instance: ?*vm.Instance, out_size: ?*usize) ?[*]u8 {
    if (out_size) |os| os.* = 0;
    const s = store orelse return null;
    const inst = instance orelse return null;
    if (inst.mem_addrs.len == 0) return null;
    const mem_addr = inst.mem_addrs[0];
    if (mem_addr >= s.mems.items.len) return null;
    const mem = s.mems.items[mem_addr];
    if (out_size) |os| os.* = mem.data.len;
    return mem.data.ptr;
}

fn dummyHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("errors.zig").WasmError!void {
    _ = userdata;
    _ = allocator;
    _ = store;
    _ = args;
    _ = results;
    return error.UnreachableInstruction;
}

fn mapValType(kind: u8) types.ValType {
    return switch (kind) {
        0 => .i32,
        1 => .i64,
        2 => .f32,
        3 => .f64,
        4 => .externref,
        5 => .funcref,
        else => .i32,
    };
}

pub const zygos_host_fn = *const fn (store: *vm.Store, args: [*]const zygos_value_ffi, results: [*]zygos_value_ffi) callconv(.c) void;

pub export fn zygos_linker_define_func(
    store: ?*vm.Store,
    linker: ?*vm.Linker,
    module_name: ?[*:0]const u8,
    name: ?[*:0]const u8,
    params: ?[*]const u8,
    params_len: u32,
    results: ?[*]const u8,
    results_len: u32,
    func: ?zygos_host_fn,
) i32 {
    const s = store orelse return 1;
    const l = linker orelse return 1;
    const mod_ptr = module_name orelse return 1;
    const name_ptr = name orelse return 1;
    const f = func orelse return 1;
    if (params_len > 0 and params == null) return 1;
    if (results_len > 0 and results == null) return 1;

    const allocator = s.allocator;

    const params_slice = allocator.alloc(types.ValType, params_len) catch return 1;
    if (params) |p_ptr| {
        for (p_ptr[0..params_len], 0..) |p, i| {
            params_slice[i] = mapValType(p);
        }
    }

    const results_slice = allocator.alloc(types.ValType, results_len) catch {
        allocator.free(params_slice);
        return 1;
    };
    if (results) |r_ptr| {
        for (r_ptr[0..results_len], 0..) |r, i| {
            results_slice[i] = mapValType(r);
        }
    }

    const ft = types.FuncType{
        .params = params_slice,
        .results = results_slice,
    };

    const func_idx = @as(u32, @intCast(s.funcs.items.len));
    s.funcs.append(allocator, .{
        .host = .{
            .type = ft,
            .func = dummyHostFn,
            .c_func = @ptrCast(f),
            .c_func_is_ffi = true,
        },
    }) catch {
        allocator.free(results_slice);
        allocator.free(params_slice);
        return 1;
    };

    l.define(std.mem.span(mod_ptr), std.mem.span(name_ptr), .{ .func = func_idx }) catch {
        _ = s.funcs.pop();
        allocator.free(results_slice);
        allocator.free(params_slice);
        return 1;
    };
    return 0;
}

fn findExportedFunc(instance: *vm.Instance, name: []const u8) ?u32 {
    for (instance.exports) |exp| {
        if (exp.value == .func and std.mem.eql(u8, exp.name, name)) {
            return exp.value.func;
        }
    }
    return null;
}

fn callGuestAlloc(store: *vm.Store, instance: *vm.Instance, size: usize) !i32 {
    const allocator = vm.allocator.getDefaultAllocator();
    const func_addr = findExportedFunc(instance, "malloc") orelse
        findExportedFunc(instance, "alloc") orelse
        findExportedFunc(instance, "__wbindgen_malloc") orelse
        return error.GuestAllocFunctionNotFound;

    const func_instance = store.funcs.items[func_addr];
    const first_param = switch (func_instance) {
        .wasm => |w| if (w.type.params.len > 0) w.type.params[0] else .i32,
        .host => |h| if (h.type.params.len > 0) h.type.params[0] else .i32,
    };

    const args = [_]types.Value{if (first_param == .i64) .{ .i64 = @intCast(size) } else .{ .i32 = @intCast(size) }};
    const results = try vm.invokeFunction(allocator, store, func_addr, &args);
    defer allocator.free(results);

    if (results.len == 0) return error.GuestAllocInvalidReturn;
    return switch (results[0]) {
        .i32 => |offset| offset,
        .i64 => |offset| @intCast(offset),
        else => error.GuestAllocInvalidType,
    };
}

fn callGuestFree(store: *vm.Store, instance: *vm.Instance, offset: i32, size: usize) !void {
    const allocator = vm.allocator.getDefaultAllocator();
    const func_addr = findExportedFunc(instance, "free") orelse
        findExportedFunc(instance, "dealloc") orelse
        findExportedFunc(instance, "__wbindgen_free") orelse
        return error.GuestFreeFunctionNotFound;

    const func_instance = store.funcs.items[func_addr];
    const params = switch (func_instance) {
        .wasm => |w| w.type.params,
        .host => |h| h.type.params,
    };

    var args_list = std.ArrayList(types.Value).empty;
    defer args_list.deinit(allocator);

    if (params.len >= 1) {
        const offset_val = if (params[0] == .i64) types.Value{ .i64 = @intCast(offset) } else types.Value{ .i32 = offset };
        try args_list.append(allocator, offset_val);
    }
    if (params.len >= 2) {
        const size_val = if (params[1] == .i64) types.Value{ .i64 = @intCast(size) } else types.Value{ .i32 = @intCast(size) };
        try args_list.append(allocator, size_val);
    }

    const results = try vm.invokeFunction(allocator, store, func_addr, args_list.items);
    defer allocator.free(results);
}

pub export fn zygos_guest_alloc(store: ?*vm.Store, instance: ?*vm.Instance, size: usize, out_offset: ?*i32) i32 {
    const s = store orelse return 1;
    const inst = instance orelse return 1;
    const out = out_offset orelse return 1;
    const offset = callGuestAlloc(s, inst, size) catch return 1;
    out.* = offset;
    return 0;
}

pub export fn zygos_guest_free(store: ?*vm.Store, instance: ?*vm.Instance, offset: i32, size: usize) i32 {
    const s = store orelse return 1;
    const inst = instance orelse return 1;
    callGuestFree(s, inst, offset, size) catch return 1;
    return 0;
}

fn writeGuestBytesChecked(
    store: *vm.Store,
    instance: *vm.Instance,
    bytes: []const u8,
    add_nul: bool,
    out_offset: *i32,
) i32 {
    const size = std.math.add(usize, bytes.len, @intFromBool(add_nul)) catch return 1;
    const offset = callGuestAlloc(store, instance, size) catch return 1;
    if (offset < 0) {
        _ = callGuestFree(store, instance, offset, size) catch {};
        return 1;
    }

    if (instance.mem_addrs.len == 0) {
        _ = callGuestFree(store, instance, offset, size) catch {};
        return 2;
    }
    const mem_addr = instance.mem_addrs[0];
    if (mem_addr >= store.mems.items.len) {
        _ = callGuestFree(store, instance, offset, size) catch {};
        return 2;
    }
    const mem = &store.mems.items[mem_addr];

    const u_offset = @as(usize, @intCast(offset));
    var out_of_bounds = false;
    {
        mem.shared_state.rwlock.lock();
        defer mem.shared_state.rwlock.unlock();

        if (std.math.add(usize, u_offset, size) catch null) |end_offset| {
            if (end_offset > mem.data.len) {
                out_of_bounds = true;
            } else {
                @memcpy(mem.data[u_offset .. u_offset + bytes.len], bytes);
                if (add_nul) {
                    mem.data[u_offset + bytes.len] = 0;
                }
            }
        } else {
            out_of_bounds = true;
        }
    }

    if (out_of_bounds) {
        _ = callGuestFree(store, instance, offset, size) catch {};
        return 3;
    }

    out_offset.* = offset;
    return 0;
}

pub export fn zygos_guest_copy_string(
    store: ?*vm.Store,
    instance: ?*vm.Instance,
    str: ?[*:0]const u8,
    out_offset: ?*i32,
) i32 {
    const s = store orelse return 1;
    const inst = instance orelse return 1;
    const str_ptr = str orelse return 1;
    const out = out_offset orelse return 1;
    const str_slice = std.mem.span(str_ptr);
    return writeGuestBytesChecked(s, inst, str_slice, true, out);
}

pub export fn zygos_guest_copy_buffer(
    store: ?*vm.Store,
    instance: ?*vm.Instance,
    data: ?[*]const u8,
    size: usize,
    out_offset: ?*i32,
) i32 {
    const s = store orelse return 1;
    const inst = instance orelse return 1;
    const out = out_offset orelse return 1;
    if (size == 0) {
        out.* = 0;
        return 0;
    }
    const data_ptr = data orelse return 1;
    return writeGuestBytesChecked(s, inst, data_ptr[0..size], false, out);
}

const ffi_fallback_exception_msg: [:0]const u8 = "OutOfMemory: Failed to allocate exception message on Host FFI boundary";

pub export fn zygos_set_host_exception(store: ?*vm.Store, message: ?[*:0]const u8) void {
    const store_def = @import("vm/store/store_def.zig");
    zygos_clear_host_exception(store);
    store_def.ffi_exception_generation +%= 1;

    const msg_ptr = message orelse {
        store_def.ffi_exception_msg = ffi_fallback_exception_msg;
        store_def.ffi_exception_allocator = null;
        return;
    };

    const alloc = if (store) |s| s.allocator else vm.allocator.getDefaultAllocator();
    const msg_slice = std.mem.span(msg_ptr);
    if (alloc.allocSentinel(u8, msg_slice.len, 0)) |buf| {
        @memcpy(buf[0..msg_slice.len], msg_slice);
        store_def.ffi_exception_msg = buf;
        store_def.ffi_exception_allocator = alloc;
    } else |_| {
        store_def.ffi_exception_msg = ffi_fallback_exception_msg;
        store_def.ffi_exception_allocator = null;
    }
}

pub export fn zygos_get_host_exception(store: ?*vm.Store, out_len: ?*usize) ?[*]const u8 {
    _ = store;
    const store_def = @import("vm/store/store_def.zig");
    if (store_def.ffi_exception_msg) |msg| {
        if (out_len) |ol| ol.* = msg.len;
        return msg.ptr;
    }
    if (out_len) |ol| ol.* = 0;
    return null;
}

pub export fn zygos_clear_host_exception(store: ?*vm.Store) void {
    const store_def = @import("vm/store/store_def.zig");
    if (store_def.ffi_exception_msg) |msg| {
        if (msg.ptr != ffi_fallback_exception_msg.ptr) {
            const alloc = store_def.ffi_exception_allocator orelse (if (store) |s| s.allocator else vm.allocator.getDefaultAllocator());
            const sentinel_slice: [:0]const u8 = msg.ptr[0..msg.len :0];
            alloc.free(sentinel_slice);
        }
        store_def.ffi_exception_msg = null;
    }
    store_def.ffi_exception_allocator = null;
}
