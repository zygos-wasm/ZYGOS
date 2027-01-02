const std = @import("std");
const zygos = @import("zygos");

pub fn panic(msg: []const u8, error_return_trace: ?*std.lang.StackTrace, ret_addr: ?usize) noreturn {
    if (zygos.traps.is_in_sandbox) {
        zygos.traps.sandbox_panic_msg = msg;
        zygos.traps.zygosLongJmp(&zygos.traps.active_jmp_buf, 2);
    }
    std.debug.defaultPanic(msg, error_return_trace, ret_addr);
}

fn setupMockStoreAndInstance(allocator: std.mem.Allocator, store: *zygos.vm.Store, mock_module: *zygos.vm.Module) !*zygos.vm.Instance {
    const mem_inst = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    const mem_addr = @as(u32, @intCast(store.mems.items.len));
    try store.mems.append(allocator, mem_inst);

    const mock_instance = try allocator.create(zygos.vm.Instance);
    mock_instance.* = .{
        .store = store,
        .module = mock_module,
        .allocator = allocator,
        .mem_addrs = try allocator.dupe(u32, &.{mem_addr}),
    };
    store.active_instance = mock_instance;
    return mock_instance;
}

fn teardownMockStoreAndInstance(allocator: std.mem.Allocator, mock_instance: *zygos.vm.Instance) void {
    allocator.free(mock_instance.mem_addrs);
    allocator.destroy(mock_instance);
}

test "ZYGOS - Basic Compilation and Versioning" {
    try std.testing.expectEqualStrings("0.1.0-alpha", zygos.version());
}

test "ZYGOS - Value and Type Validation" {
    const v = zygos.types.Value{ .i32 = 42 };
    try std.testing.expectEqual(@as(i32, 42), v.i32);
}

comptime {
    _ = @import("wasi_test.zig");
    _ = @import("decoder_test.zig");
    _ = @import("validator_test.zig");
    _ = @import("vm_test.zig");
    _ = @import("opcodes_test.zig");
    _ = @import("sandbox_test.zig");
    _ = @import("gc_test.zig");
    _ = @import("gc_fase1_regression_test.zig");
    _ = @import("gc_fase2_regression_test.zig");
    _ = @import("gc_fase3_regression_test.zig");
    _ = @import("gc_fase31_regression_test.zig");
    _ = @import("gc_fase32_regression_test.zig");
    _ = @import("gc_fase34_regression_test.zig");
    _ = @import("pkey_regression_test.zig");
    _ = @import("memarg_regression_test.zig");
    _ = @import("instantiate_order_regression_test.zig");
    _ = @import("segment_const_expr_test.zig");
    _ = @import("elem_placeholder_test.zig");
    _ = @import("ref_func_jit_test.zig");
    _ = @import("plain_cfunc_invoke_test.zig");
    _ = @import("direct_abi_trampoline_test.zig");
    _ = @import("host_stubs_float_switch_test.zig");
    _ = @import("funcref_conv_bridge_test.zig");
    _ = @import("ref_null_family_jit_test.zig");
    _ = @import("ref_eq_jit_test.zig");
    _ = @import("funnel_ref_widening_test.zig");
    _ = @import("dwarf_test.zig");
    _ = @import("gdb_server_hw_test.zig");
    _ = @import("gdb_server_rsp_test.zig");
    _ = @import("gdb_server_jit_test.zig");
    _ = @import("gdb_server_z1_test.zig");
    _ = @import("gdb_test.zig");
    _ = @import("nested_vm_test.zig");
    _ = @import("wasm_eh_test.zig");
    _ = @import("async_wasi_test.zig");
    _ = @import("snapshot_test.zig");
    _ = @import("comprehensive_extra_test.zig");
    _ = @import("revolutionary_features_test.zig");
    _ = @import("hardware_traps_test.zig");
    _ = @import("record_replay_test.zig");
    _ = @import("spec_harness.zig");
    _ = @import("component_test.zig");
    _ = @import("telemetry_test.zig");
    _ = @import("wasi_net_test.zig");
    _ = @import("security_nan_test.zig");
    _ = @import("migration_test.zig");
    _ = @import("stack_switching_test.zig");
    _ = @import("memory64_test.zig");
    _ = @import("freestanding_minimal_test.zig");
    _ = @import("fases_24_25_new_tests.zig");
    _ = @import("phase30_test.zig");

    if (zygos.has_native_jit) {
        _ = @import("simd_threads_test.zig");
        _ = @import("jit_codegen_test.zig");
        _ = @import("jit_dynamic_test.zig");
        _ = @import("jit_call_indirect_pic_test.zig");
        _ = @import("jit_tier2_opt_regression_test.zig");
        _ = @import("jit_ssa_test.zig");
        _ = @import("phase23_test.zig");
        _ = @import("wasi_preview2_test.zig");
        _ = @import("webgpu_test.zig");
        _ = @import("webgpu_wgsl_compiler_test.zig");
        _ = @import("aot_llvm_test.zig");
        _ = @import("oci_test.zig");
    }
}

test "ZYGOS - WASI Path Open & Fd Close" {
    const allocator = std.testing.allocator;
    const vm = zygos.vm;
    const Value = zygos.types.Value;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    var mock_module = vm.Module{ .allocator = allocator };
    defer mock_module.deinit();

    const mock_instance = try setupMockStoreAndInstance(allocator, &store, &mock_module);
    defer teardownMockStoreAndInstance(allocator, mock_instance);

    var ctx = try zygos.wasi.WasiContext.init(allocator);
    defer ctx.deinit();

    try ctx.addPreopen(".", ".");
    store.wasi_ctx = &ctx;

    const mem_data = store.mems.items[mock_instance.mem_addrs[0]].data;
    @memcpy(mem_data[100..114], "temp_test_wasi"); // path

    var results = [_]Value{.{ .i32 = 0 }};

    try zygos.wasi.wasi_path_open(null, allocator, &store, &.{
        .{ .i32 = 3 },
        .{ .i32 = 0 },
        .{ .i32 = 100 },
        .{ .i32 = 14 },
        .{ .i32 = 1 },
        .{ .i64 = 6 },
        .{ .i64 = 0 },
        .{ .i32 = 0 },
        .{ .i32 = 200 },
    }, &results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32);

    const opened_fd = std.mem.readInt(u32, mem_data[200..204], .little);
    try std.testing.expect(opened_fd > 3);

    try zygos.wasi.wasi_fd_close(null, allocator, &store, &.{.{ .i32 = @intCast(opened_fd) }}, &results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32);

    std.Io.Dir.cwd().deleteFile(std.Options.debug_io, "temp_test_wasi") catch {};
}

test "ZYGOS - WASI Path Open O_DIRECTORY" {
    const allocator = std.testing.allocator;
    const vm = zygos.vm;
    const Value = zygos.types.Value;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    var mock_module = vm.Module{ .allocator = allocator };
    defer mock_module.deinit();

    const mock_instance = try setupMockStoreAndInstance(allocator, &store, &mock_module);
    defer teardownMockStoreAndInstance(allocator, mock_instance);

    var ctx = try zygos.wasi.WasiContext.init(allocator);
    defer ctx.deinit();

    try ctx.addPreopen(".", ".");
    store.wasi_ctx = &ctx;

    const mem_data = store.mems.items[mock_instance.mem_addrs[0]].data;

    // 1. Test opening "." with O_DIRECTORY (oflags = 0x02) - should succeed
    @memcpy(mem_data[100..101], ".");
    var results = [_]Value{.{ .i32 = 0 }};

    try zygos.wasi.wasi_path_open(null, allocator, &store, &.{
        .{ .i32 = 3 },
        .{ .i32 = 0 },
        .{ .i32 = 100 },
        .{ .i32 = 1 },
        .{ .i32 = 2 }, // oflags: O_DIRECTORY = 0x02
        .{ .i64 = 0x3fffffff },
        .{ .i64 = 0x3fffffff },
        .{ .i32 = 0 },
        .{ .i32 = 200 },
    }, &results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32);

    const opened_dir_fd = std.mem.readInt(u32, mem_data[200..204], .little);
    try std.testing.expect(opened_dir_fd > 3);

    try zygos.wasi.wasi_fd_close(null, allocator, &store, &.{.{ .i32 = @intCast(opened_dir_fd) }}, &results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32);

    // 2. Create a temporary file and try to open it with O_DIRECTORY (oflags = 0x02) - should fail with WasiError.notdir (54)
    var tmp_file = try std.Io.Dir.cwd().createFile(std.Options.debug_io, "temp_test_wasi_dir_fail", .{});
    tmp_file.close(std.Options.debug_io);
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, "temp_test_wasi_dir_fail") catch {};

    @memcpy(mem_data[100..123], "temp_test_wasi_dir_fail");
    try zygos.wasi.wasi_path_open(null, allocator, &store, &.{
        .{ .i32 = 3 },
        .{ .i32 = 0 },
        .{ .i32 = 100 },
        .{ .i32 = 23 },
        .{ .i32 = 2 }, // oflags: O_DIRECTORY = 0x02
        .{ .i64 = 6 },
        .{ .i64 = 0 },
        .{ .i32 = 0 },
        .{ .i32 = 200 },
    }, &results);
    try std.testing.expectEqual(@as(i32, 54), results[0].i32); // WasiError.notdir = 54
}
