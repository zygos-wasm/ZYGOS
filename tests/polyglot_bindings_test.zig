const std = @import("std");
const zygos = @import("zygos");

fn mockHostFunction(store: *zygos.vm.Store, args: [*]const zygos.ffi.zygos_value_ffi, results: [*]zygos.ffi.zygos_value_ffi) callconv(.c) void {
    _ = store;
    _ = args;
    results[0] = .{ .kind = 0, .val = .{ .i32 = 42 } };
}

test "Polyglot Bindings - Zygos Store & Module Lifecycle FFI" {
    const store = zygos.ffi.zygos_store_init() orelse return error.NullStore;
    defer zygos.ffi.zygos_store_deinit(store);

    const wasm_minimal = &[_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // Magic & Version
    };

    var mod_ptr: ?*zygos.vm.Module = null;
    const res_dec = zygos.ffi.zygos_module_decode(wasm_minimal.ptr, wasm_minimal.len, &mod_ptr);
    try std.testing.expectEqual(@as(i32, 0), res_dec);
    try std.testing.expect(mod_ptr != null);
    defer zygos.ffi.zygos_module_deinit(mod_ptr.?);
}

test "Polyglot Bindings - Linker Host Function Definition" {
    const store = zygos.ffi.zygos_store_init() orelse return error.NullStore;
    defer zygos.ffi.zygos_store_deinit(store);

    const linker = zygos.ffi.zygos_linker_init() orelse return error.NullLinker;
    defer zygos.ffi.zygos_linker_deinit(linker);

    const params = [_]u8{0}; // i32
    const results = [_]u8{0}; // i32

    const def_res = zygos.ffi.zygos_linker_define_func(
        store,
        linker,
        "env",
        "host_add",
        &params,
        1,
        &results,
        1,
        mockHostFunction,
    );
    try std.testing.expectEqual(@as(i32, 0), def_res);
}

test "Polyglot Bindings - Function Invocation by Name FFI" {
    const store = zygos.ffi.zygos_store_init() orelse return error.NullStore;
    defer zygos.ffi.zygos_store_deinit(store);

    const linker = zygos.ffi.zygos_linker_init() orelse return error.NullLinker;
    defer zygos.ffi.zygos_linker_deinit(linker);

    const wasm_minimal = &[_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 };
    var mod_ptr: ?*zygos.vm.Module = null;
    _ = zygos.ffi.zygos_module_decode(wasm_minimal.ptr, wasm_minimal.len, &mod_ptr);
    defer zygos.ffi.zygos_module_deinit(mod_ptr.?);

    var inst_ptr: ?*zygos.vm.Instance = null;
    _ = zygos.ffi.zygos_instantiate(store, mod_ptr.?, linker, &inst_ptr);
    defer zygos.ffi.zygos_instance_deinit(inst_ptr.?);

    var out_len: usize = 0;
    const inv_res = zygos.ffi.zygos_invoke_by_name(
        store,
        inst_ptr.?,
        "non_existent_func",
        null,
        0,
        null,
        0,
        &out_len,
    );
    // Returns 3 for export not found
    try std.testing.expectEqual(@as(i32, 3), inv_res);
}

test "Polyglot Bindings - Python / Node / Go / Rust FFI Guest Allocator Zero-Copy" {
    const store = zygos.ffi.zygos_store_init() orelse return error.NullStore;
    defer zygos.ffi.zygos_store_deinit(store);

    const linker = zygos.ffi.zygos_linker_init() orelse return error.NullLinker;
    defer zygos.ffi.zygos_linker_deinit(linker);

    // WASM module containing Memory Section (1 page = 64KB)
    const wasm_with_mem = &[_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // Header
        0x05, 0x03, 0x01, 0x00, 0x01, // Memory Section (1 memory, min=1)
    };
    var mod_ptr: ?*zygos.vm.Module = null;
    _ = zygos.ffi.zygos_module_decode(wasm_with_mem.ptr, wasm_with_mem.len, &mod_ptr);
    defer zygos.ffi.zygos_module_deinit(mod_ptr.?);

    var inst_ptr: ?*zygos.vm.Instance = null;
    const res_inst = zygos.ffi.zygos_instantiate(store, mod_ptr.?, linker, &inst_ptr);
    try std.testing.expectEqual(@as(i32, 0), res_inst);
    try std.testing.expect(inst_ptr != null);
    defer zygos.ffi.zygos_instance_deinit(inst_ptr.?);

    var mem_size: usize = 0;
    const mem_ptr = zygos.ffi.zygos_instance_get_memory(store, inst_ptr.?, &mem_size);
    try std.testing.expect(mem_ptr != null);
    try std.testing.expectEqual(@as(usize, 65536), mem_size);
}

test "Polyglot Bindings - Host Exception Translation Stability" {
    const store = zygos.ffi.zygos_store_init() orelse return error.NullStore;
    defer zygos.ffi.zygos_store_deinit(store);

    zygos.ffi.zygos_set_host_exception(store, "DLPack zero-copy error in python guest");

    var exc_len: usize = 0;
    const exc_msg = zygos.ffi.zygos_get_host_exception(store, &exc_len);
    try std.testing.expect(exc_msg != null);
    try std.testing.expect(exc_len > 0);
    try std.testing.expectEqualStrings("DLPack zero-copy error in python guest", exc_msg.?[0..exc_len]);

    zygos.ffi.zygos_clear_host_exception(store);
    const cleared_msg = zygos.ffi.zygos_get_host_exception(store, &exc_len);
    try std.testing.expect(cleared_msg == null);
}
