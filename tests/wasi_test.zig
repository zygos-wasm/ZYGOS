const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const Value = types.Value;

const MockIOState = struct {
    allocator: std.mem.Allocator,
    written_data: std.ArrayList(u8),
    read_data: []const u8 = "",
    read_pos: usize = 0,

    pub fn init(allocator: std.mem.Allocator) MockIOState {
        return .{
            .allocator = allocator,
            .written_data = std.ArrayList(u8).empty,
        };
    }

    pub fn deinit(self: *MockIOState) void {
        self.written_data.deinit(self.allocator);
    }
};

fn mockWriteFn(context: *anyopaque, fd: i32, buf: []const u8) i32 {
    _ = fd;
    const state = @as(*MockIOState, @ptrCast(@alignCast(context)));
    state.written_data.appendSlice(state.allocator, buf) catch return -1;
    return @intCast(buf.len);
}

fn mockReadFn(context: *anyopaque, fd: i32, buf: []u8) i32 {
    _ = fd;
    const state = @as(*MockIOState, @ptrCast(@alignCast(context)));
    const remaining = state.read_data.len - state.read_pos;
    const to_read = @min(buf.len, remaining);
    @memcpy(buf[0..to_read], state.read_data[state.read_pos .. state.read_pos + to_read]);
    state.read_pos += to_read;
    return @intCast(to_read);
}

fn setupMockStoreAndInstance(allocator: std.mem.Allocator, store: *vm.Store, mock_module: *vm.Module) !*vm.Instance {
    // Allocate 1 page of memory for the store
    const mem_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    const mem_addr = @as(u32, @intCast(store.mems.items.len));
    try store.mems.append(allocator, mem_inst);

    const mock_instance = try allocator.create(vm.Instance);
    mock_instance.* = .{
        .store = store,
        .module = mock_module,
        .allocator = allocator,
        .mem_addrs = try allocator.dupe(u32, &.{mem_addr}),
    };
    store.active_instance = mock_instance;
    return mock_instance;
}

fn teardownMockStoreAndInstance(allocator: std.mem.Allocator, mock_instance: *vm.Instance) void {
    allocator.free(mock_instance.mem_addrs);
    allocator.destroy(mock_instance);
}

test "WASI - 1. Environ Sizes & Environ Get" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var mock_module = vm.Module{ .allocator = allocator };
    defer mock_module.deinit();

    const mock_instance = try setupMockStoreAndInstance(allocator, &store, &mock_module);
    defer teardownMockStoreAndInstance(allocator, mock_instance);

    var io_state = MockIOState.init(allocator);
    defer io_state.deinit();

    var ctx = try zygos.wasi.WasiContext.init(allocator);
    defer ctx.deinit();
    ctx.io = .{
        .write_fn = mockWriteFn,
        .read_fn = mockReadFn,
        .opaque_ctx = &io_state,
    };

    try ctx.addEnv("USER", "zygos_user");
    try ctx.addEnv("SHELL", "zsh");
    store.wasi_ctx = &ctx;

    var results = [_]Value{.{ .i32 = 0 }};

    // Call environ_sizes_get
    // args: [environc_ptr=100, environ_buf_size_ptr=104]
    try zygos.wasi.wasi_environ_sizes_get(null, allocator, &store, &.{ .{ .i32 = 100 }, .{ .i32 = 104 } }, &results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32); // success

    const mem_data = store.mems.items[mock_instance.mem_addrs[0]].data;
    const env_count = std.mem.readInt(u32, mem_data[100..104], .little);
    const env_buf_size = std.mem.readInt(u32, mem_data[104..108], .little);

    try std.testing.expectEqual(@as(u32, 2), env_count);
    // "USER=zygos_user" (16 bytes) + "SHELL=zsh" (10 bytes) = 26 bytes
    try std.testing.expectEqual(@as(u32, 26), env_buf_size);

    // Call environ_get
    // args: [environ_ptr=200, environ_buf_ptr=300]
    try zygos.wasi.wasi_environ_get(null, allocator, &store, &.{ .{ .i32 = 200 }, .{ .i32 = 300 } }, &results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32); // success

    const env1_ptr = std.mem.readInt(u32, mem_data[200..204], .little);
    const env2_ptr = std.mem.readInt(u32, mem_data[204..208], .little);

    try std.testing.expectEqual(@as(u32, 300), env1_ptr);
    try std.testing.expectEqual(@as(u32, 300 + 16), env2_ptr);

    const env1_str = std.mem.sliceTo(mem_data[env1_ptr..], 0);
    const env2_str = std.mem.sliceTo(mem_data[env2_ptr..], 0);

    try std.testing.expectEqualStrings("USER=zygos_user", env1_str);
    try std.testing.expectEqualStrings("SHELL=zsh", env2_str);
}

test "WASI - 2. Args Sizes & Args Get" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var mock_module = vm.Module{ .allocator = allocator };
    defer mock_module.deinit();

    const mock_instance = try setupMockStoreAndInstance(allocator, &store, &mock_module);
    defer teardownMockStoreAndInstance(allocator, mock_instance);

    var io_state = MockIOState.init(allocator);
    defer io_state.deinit();

    var ctx = try zygos.wasi.WasiContext.init(allocator);
    defer ctx.deinit();
    ctx.io = .{
        .write_fn = mockWriteFn,
        .read_fn = mockReadFn,
        .opaque_ctx = &io_state,
    };

    try ctx.addArg("zygos");
    try ctx.addArg("run");
    try ctx.addArg("test.wasm");
    store.wasi_ctx = &ctx;

    var results = [_]Value{.{ .i32 = 0 }};

    // Call args_sizes_get
    // args: [argc_ptr=100, arg_buf_size_ptr=104]
    try zygos.wasi.wasi_args_sizes_get(null, allocator, &store, &.{ .{ .i32 = 100 }, .{ .i32 = 104 } }, &results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32); // success

    const mem_data = store.mems.items[mock_instance.mem_addrs[0]].data;
    const arg_count = std.mem.readInt(u32, mem_data[100..104], .little);
    const arg_buf_size = std.mem.readInt(u32, mem_data[104..108], .little);

    try std.testing.expectEqual(@as(u32, 3), arg_count);
    // "zygos" (6) + "run" (4) + "test.wasm" (10) = 20
    try std.testing.expectEqual(@as(u32, 20), arg_buf_size);

    // Call args_get
    // args: [argv_ptr=200, argv_buf_ptr=300]
    try zygos.wasi.wasi_args_get(null, allocator, &store, &.{ .{ .i32 = 200 }, .{ .i32 = 300 } }, &results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32); // success

    const arg1_ptr = std.mem.readInt(u32, mem_data[200..204], .little);
    const arg2_ptr = std.mem.readInt(u32, mem_data[204..208], .little);
    const arg3_ptr = std.mem.readInt(u32, mem_data[208..212], .little);

    try std.testing.expectEqual(@as(u32, 300), arg1_ptr);
    try std.testing.expectEqual(@as(u32, 300 + 6), arg2_ptr);
    try std.testing.expectEqual(@as(u32, 300 + 6 + 4), arg3_ptr);

    const arg1_str = std.mem.sliceTo(mem_data[arg1_ptr..], 0);
    const arg2_str = std.mem.sliceTo(mem_data[arg2_ptr..], 0);
    const arg3_str = std.mem.sliceTo(mem_data[arg3_ptr..], 0);

    try std.testing.expectEqualStrings("zygos", arg1_str);
    try std.testing.expectEqualStrings("run", arg2_str);
    try std.testing.expectEqualStrings("test.wasm", arg3_str);
}

test "WASI - 3. Environ & Args Error Handling" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var mock_module = vm.Module{ .allocator = allocator };
    defer mock_module.deinit();

    const mock_instance = try setupMockStoreAndInstance(allocator, &store, &mock_module);
    defer teardownMockStoreAndInstance(allocator, mock_instance);

    var io_state = MockIOState.init(allocator);
    defer io_state.deinit();

    var ctx = try zygos.wasi.WasiContext.init(allocator);
    defer ctx.deinit();
    ctx.io = .{
        .write_fn = mockWriteFn,
        .read_fn = mockReadFn,
        .opaque_ctx = &io_state,
    };

    try ctx.addEnv("USER", "zygos_user");
    store.wasi_ctx = &ctx;

    var results = [_]Value{.{ .i32 = 0 }};

    const mem_size = store.mems.items[mock_instance.mem_addrs[0]].data.len;

    // Out of bounds pointers
    try zygos.wasi.wasi_environ_sizes_get(null, allocator, &store, &.{ .{ .i32 = @intCast(mem_size - 2) }, .{ .i32 = 104 } }, &results);
    try std.testing.expectEqual(@as(i32, @backingInt(zygos.wasi.WasiError.inval)), results[0].i32);

    try zygos.wasi.wasi_environ_get(null, allocator, &store, &.{ .{ .i32 = @intCast(mem_size - 2) }, .{ .i32 = 300 } }, &results);
    try std.testing.expectEqual(@as(i32, @backingInt(zygos.wasi.WasiError.inval)), results[0].i32);
}

test "WASI - 4. Fd Write & Read Stdout/Stdin" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var mock_module = vm.Module{ .allocator = allocator };
    defer mock_module.deinit();

    const mock_instance = try setupMockStoreAndInstance(allocator, &store, &mock_module);
    defer teardownMockStoreAndInstance(allocator, mock_instance);

    var io_state = MockIOState.init(allocator);
    defer io_state.deinit();

    var ctx = try zygos.wasi.WasiContext.init(allocator);
    defer ctx.deinit();
    ctx.io = .{
        .write_fn = mockWriteFn,
        .read_fn = mockReadFn,
        .opaque_ctx = &io_state,
    };

    store.wasi_ctx = &ctx;

    // Setup memory with an IO vector:
    // Offset 100: buf_ptr = 200, buf_len = 11
    // Offset 200: "Hello WASI\n"
    const mem_data = store.mems.items[mock_instance.mem_addrs[0]].data;
    std.mem.writeInt(u32, mem_data[100..104], 200, .little);
    std.mem.writeInt(u32, mem_data[104..108], 11, .little);
    @memcpy(mem_data[200..211], "Hello WASI\n");

    var results = [_]Value{.{ .i32 = 0 }};

    // Call fd_write on stdout (fd = 1)
    // args: [fd=1, iovs_ptr=100, iovs_len=1, nwritten_ptr=300]
    try zygos.wasi.wasi_fd_write(null, allocator, &store, &.{ .{ .i32 = 1 }, .{ .i32 = 100 }, .{ .i32 = 1 }, .{ .i32 = 300 } }, &results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32); // success

    const written = std.mem.readInt(u32, mem_data[300..304], .little);
    try std.testing.expectEqual(@as(u32, 11), written);
    try std.testing.expectEqualStrings("Hello WASI\n", io_state.written_data.items);

    // Call fd_read on stdin (fd = 0)
    // args: [fd=0, iovs_ptr=100, iovs_len=1, nread_ptr=304]
    try zygos.wasi.wasi_fd_read(null, allocator, &store, &.{ .{ .i32 = 0 }, .{ .i32 = 100 }, .{ .i32 = 1 }, .{ .i32 = 304 } }, &results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32); // success

    const read = std.mem.readInt(u32, mem_data[304..308], .little);
    try std.testing.expectEqual(@as(u32, 0), read); // EOF immediately for stdin mock
}

test "WASI - 5. Random Get" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var mock_module = vm.Module{ .allocator = allocator };
    defer mock_module.deinit();

    const mock_instance = try setupMockStoreAndInstance(allocator, &store, &mock_module);
    defer teardownMockStoreAndInstance(allocator, mock_instance);

    var io_state = MockIOState.init(allocator);
    defer io_state.deinit();

    var ctx = try zygos.wasi.WasiContext.init(allocator);
    defer ctx.deinit();
    ctx.io = .{
        .write_fn = mockWriteFn,
        .read_fn = mockReadFn,
        .opaque_ctx = &io_state,
    };

    // Use deterministic PRNG
    ctx.prng = std.Random.DefaultPrng.init(12345);
    store.wasi_ctx = &ctx;

    var results = [_]Value{.{ .i32 = 0 }};

    // Call random_get
    // args: [buf_ptr=100, buf_len=16]
    try zygos.wasi.wasi_random_get(null, allocator, &store, &.{ .{ .i32 = 100 }, .{ .i32 = 16 } }, &results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32); // success

    const mem_data = store.mems.items[mock_instance.mem_addrs[0]].data;
    // Check that we got non-zero random bytes
    var all_zeros = true;
    for (mem_data[100..116]) |b| {
        if (b != 0) {
            all_zeros = false;
            break;
        }
    }
    try std.testing.expect(!all_zeros);
}

test "WASI - 6. Clock Time Get" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var mock_module = vm.Module{ .allocator = allocator };
    defer mock_module.deinit();

    const mock_instance = try setupMockStoreAndInstance(allocator, &store, &mock_module);
    defer teardownMockStoreAndInstance(allocator, mock_instance);

    var io_state = MockIOState.init(allocator);
    defer io_state.deinit();

    var ctx = try zygos.wasi.WasiContext.init(allocator);
    defer ctx.deinit();
    ctx.io = .{
        .write_fn = mockWriteFn,
        .read_fn = mockReadFn,
        .opaque_ctx = &io_state,
    };

    ctx.virtual_clock_base = 5000;
    ctx.virtual_clock_step = 1000;
    store.wasi_ctx = &ctx;

    var results = [_]Value{.{ .i32 = 0 }};

    // Call clock_time_get
    // args: [clock_id=0, precision=0, time_ptr=100]
    try zygos.wasi.wasi_clock_time_get(null, allocator, &store, &.{ .{ .i32 = 0 }, .{ .i64 = 0 }, .{ .i32 = 100 } }, &results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32); // success

    const mem_data = store.mems.items[mock_instance.mem_addrs[0]].data;
    const time1 = std.mem.readInt(u64, mem_data[100..108], .little);
    try std.testing.expectEqual(@as(u64, 6000), time1);

    // Call again to verify increment
    try zygos.wasi.wasi_clock_time_get(null, allocator, &store, &.{ .{ .i32 = 0 }, .{ .i64 = 0 }, .{ .i32 = 100 } }, &results);
    const time2 = std.mem.readInt(u64, mem_data[100..108], .little);
    try std.testing.expectEqual(@as(u64, 7000), time2);
}

test "WASI - 7. Fd Prestat & Dir Name" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var mock_module = vm.Module{ .allocator = allocator };
    defer mock_module.deinit();

    const mock_instance = try setupMockStoreAndInstance(allocator, &store, &mock_module);
    defer teardownMockStoreAndInstance(allocator, mock_instance);

    var io_state = MockIOState.init(allocator);
    defer io_state.deinit();

    var ctx = try zygos.wasi.WasiContext.init(allocator);
    defer ctx.deinit();
    ctx.io = .{
        .write_fn = mockWriteFn,
        .read_fn = mockReadFn,
        .opaque_ctx = &io_state,
    };

    // Add preopen dir "."
    try ctx.addPreopen(".", ".");
    store.wasi_ctx = &ctx;

    var results = [_]Value{.{ .i32 = 0 }};

    // Call fd_prestat_get on fd = 3 (first preopen)
    // args: [fd=3, prestat_ptr=100]
    try zygos.wasi.wasi_fd_prestat_get(null, allocator, &store, &.{ .{ .i32 = 3 }, .{ .i32 = 100 } }, &results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32); // success

    const mem_data = store.mems.items[mock_instance.mem_addrs[0]].data;
    const pr_type = std.mem.readInt(u32, mem_data[100..104], .little);
    const pr_name_len = std.mem.readInt(u32, mem_data[104..108], .little);

    try std.testing.expectEqual(@as(u32, 0), pr_type); // prestat_dir
    try std.testing.expectEqual(@as(u32, 1), pr_name_len); // "." is 1 char

    // Call fd_prestat_dir_name
    // args: [fd=3, path_ptr=200, path_len=1]
    try zygos.wasi.wasi_fd_prestat_dir_name(null, allocator, &store, &.{ .{ .i32 = 3 }, .{ .i32 = 200 }, .{ .i32 = 1 } }, &results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32); // success

    try std.testing.expectEqualStrings(".", mem_data[200..201]);
}

test "WASI - 8. Path Open & Fd Close" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var mock_module = vm.Module{ .allocator = allocator };
    defer mock_module.deinit();

    const mock_instance = try setupMockStoreAndInstance(allocator, &store, &mock_module);
    defer teardownMockStoreAndInstance(allocator, mock_instance);

    var io_state = MockIOState.init(allocator);
    defer io_state.deinit();

    var ctx = try zygos.wasi.WasiContext.init(allocator);
    defer ctx.deinit();
    ctx.io = .{
        .write_fn = mockWriteFn,
        .read_fn = mockReadFn,
        .opaque_ctx = &io_state,
    };

    // Use current dir as preopen
    try ctx.addPreopen(".", ".");
    store.wasi_ctx = &ctx;

    const mem_data = store.mems.items[mock_instance.mem_addrs[0]].data;
    @memcpy(mem_data[100..114], "temp_test_wasi"); // path

    var results = [_]Value{.{ .i32 = 0 }};

    // oflags: 1 = create
    // rights_base: (1 << 1) | (1 << 2) = read/write
    // Call path_open
    // args: [dirfd=3, dirflags=0, path_ptr=100, path_len=14, oflags=1, rights_base=6, rights_inheriting=0, fdflags=0, result_fd_ptr=200]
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
    try std.testing.expectEqual(@as(i32, 0), results[0].i32); // success

    const opened_fd = std.mem.readInt(u32, mem_data[200..204], .little);
    try std.testing.expect(opened_fd > 3);

    // Call fd_close
    // args: [fd]
    try zygos.wasi.wasi_fd_close(null, allocator, &store, &.{.{ .i32 = @intCast(opened_fd) }}, &results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32); // success

    // Delete temp file using Zig 0.16.0 std.Io.Dir
    std.Io.Dir.cwd().deleteFile(std.Options.debug_io, "temp_test_wasi") catch {};
}

test "WASI - 9. Path Open Sandbox Safety" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var mock_module = vm.Module{ .allocator = allocator };
    defer mock_module.deinit();

    const mock_instance = try setupMockStoreAndInstance(allocator, &store, &mock_module);
    defer teardownMockStoreAndInstance(allocator, mock_instance);

    var io_state = MockIOState.init(allocator);
    defer io_state.deinit();

    var ctx = try zygos.wasi.WasiContext.init(allocator);
    defer ctx.deinit();
    ctx.io = .{
        .write_fn = mockWriteFn,
        .read_fn = mockReadFn,
        .opaque_ctx = &io_state,
    };

    try ctx.addPreopen(".", ".");
    store.wasi_ctx = &ctx;

    const mem_data = store.mems.items[mock_instance.mem_addrs[0]].data;
    @memcpy(mem_data[100..114], "../unsafe_file"); // unsafe path

    var results = [_]Value{.{ .i32 = 0 }};

    // Call path_open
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

    // Should return .perm (Permission Denied) because of directory traversal attempt
    try std.testing.expectEqual(@as(i32, @backingInt(zygos.wasi.WasiError.perm)), results[0].i32);
}

test "WASI - 10. IO Disk Quota limits" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var mock_module = vm.Module{ .allocator = allocator };
    defer mock_module.deinit();

    const mock_instance = try setupMockStoreAndInstance(allocator, &store, &mock_module);
    defer teardownMockStoreAndInstance(allocator, mock_instance);

    var io_state = MockIOState.init(allocator);
    defer io_state.deinit();

    var ctx = try zygos.wasi.WasiContext.init(allocator);
    defer ctx.deinit();
    ctx.io = .{
        .write_fn = mockWriteFn,
        .read_fn = mockReadFn,
        .opaque_ctx = &io_state,
    };

    ctx.max_disk_write = 10; // set quota to 10 bytes
    store.wasi_ctx = &ctx;

    const mem_data = store.mems.items[mock_instance.mem_addrs[0]].data;
    std.mem.writeInt(u32, mem_data[100..104], 200, .little);
    std.mem.writeInt(u32, mem_data[104..108], 15, .little); // 15 bytes (exceeds 10)
    @memcpy(mem_data[200..215], "0123456789ABCDE");

    var results = [_]Value{.{ .i32 = 0 }};

    // Call fd_write on stdout (fd = 1)
    try zygos.wasi.wasi_fd_write(null, allocator, &store, &.{ .{ .i32 = 1 }, .{ .i32 = 100 }, .{ .i32 = 1 }, .{ .i32 = 300 } }, &results);

    // Should return .nospc (No space left on device)
    try std.testing.expectEqual(@as(i32, @backingInt(zygos.wasi.WasiError.nospc)), results[0].i32);
}

test "WASI - 11. Nested WASI-in-WASI HostBackend Forwarding" {
    const allocator = std.testing.allocator;

    const NestedHostState = struct {
        write_buf: std.ArrayList(u8) = .empty,
        stdin_data: []const u8 = "nested-stdin-bytes",
        stdin_pos: usize = 0,
        seek_pos: u64 = 0,
        closed_fd: i32 = -1,
        exit_code: ?u32 = null,
    };

    const Callbacks = struct {
        fn fdWrite(ctx_ptr: ?*anyopaque, fd: i32, iovs: []const []const u8, nwritten: *u32) u16 {
            _ = fd;
            const st: *NestedHostState = @ptrCast(@alignCast(ctx_ptr.?));
            var total: u32 = 0;
            for (iovs) |slice| {
                st.write_buf.appendSlice(std.testing.allocator, slice) catch return @backingInt(zygos.wasi.WasiError.nomem);
                total += @intCast(slice.len);
            }
            nwritten.* = total;
            return @backingInt(zygos.wasi.WasiError.success);
        }
        fn fdRead(ctx_ptr: ?*anyopaque, fd: i32, iovs: []const []u8, nread: *u32) u16 {
            _ = fd;
            const st: *NestedHostState = @ptrCast(@alignCast(ctx_ptr.?));
            var total: u32 = 0;
            for (iovs) |slice| {
                const rem = st.stdin_data.len - st.stdin_pos;
                const take = @min(slice.len, rem);
                if (take > 0) {
                    @memcpy(slice[0..take], st.stdin_data[st.stdin_pos .. st.stdin_pos + take]);
                    st.stdin_pos += take;
                    total += @intCast(take);
                }
            }
            nread.* = total;
            return @backingInt(zygos.wasi.WasiError.success);
        }
        fn fdSeek(ctx_ptr: ?*anyopaque, fd: i32, offset: i64, whence: u8, newoffset: *u64) u16 {
            _ = fd;
            _ = whence;
            const st: *NestedHostState = @ptrCast(@alignCast(ctx_ptr.?));
            st.seek_pos = @intCast(offset);
            newoffset.* = st.seek_pos;
            return @backingInt(zygos.wasi.WasiError.success);
        }
        fn fdTell(ctx_ptr: ?*anyopaque, fd: i32, newoffset: *u64) u16 {
            _ = fd;
            const st: *NestedHostState = @ptrCast(@alignCast(ctx_ptr.?));
            newoffset.* = st.seek_pos;
            return @backingInt(zygos.wasi.WasiError.success);
        }
        fn fdClose(ctx_ptr: ?*anyopaque, fd: i32) u16 {
            const st: *NestedHostState = @ptrCast(@alignCast(ctx_ptr.?));
            st.closed_fd = fd;
            return @backingInt(zygos.wasi.WasiError.success);
        }
        fn prestatGet(_: ?*anyopaque, fd: i32, name_len: *u32) u16 {
            if (fd != 3) return @backingInt(zygos.wasi.WasiError.badf);
            name_len.* = 4;
            return @backingInt(zygos.wasi.WasiError.success);
        }
        fn prestatDirName(_: ?*anyopaque, fd: i32, buf: []u8) u16 {
            if (fd != 3 or buf.len != 4) return @backingInt(zygos.wasi.WasiError.inval);
            @memcpy(buf, "/app");
            return @backingInt(zygos.wasi.WasiError.success);
        }
        fn pathOpen(_: ?*anyopaque, dirfd: i32, _: u32, path: []const u8, _: u16, _: u64, _: u64, _: u16, out_fd: *i32) u16 {
            if (dirfd != 3 or !std.mem.eql(u8, path, "cfg.json")) return @backingInt(zygos.wasi.WasiError.noent);
            out_fd.* = 9;
            return @backingInt(zygos.wasi.WasiError.success);
        }
        fn envSizesGet(_: ?*anyopaque, count: *u32, buf_size: *u32) u16 {
            count.* = 1;
            buf_size.* = 8; // "A=B_ENV\0"
            return @backingInt(zygos.wasi.WasiError.success);
        }
        fn envGet(_: ?*anyopaque, ptrs_out: []u32, buf_out: []u8, guest_buf_base: u32) u16 {
            const s = "A=B_ENV\x00";
            @memcpy(buf_out[0..s.len], s);
            ptrs_out[0] = guest_buf_base;
            return @backingInt(zygos.wasi.WasiError.success);
        }
        fn clockGet(_: ?*anyopaque, clock_id: u32, _: u64, time_out: *u64) u16 {
            if (clock_id != 1) return @backingInt(zygos.wasi.WasiError.inval);
            time_out.* = 987654321;
            return @backingInt(zygos.wasi.WasiError.success);
        }
        fn randomGet(_: ?*anyopaque, buf: []u8) u16 {
            @memset(buf, 0x5A);
            return @backingInt(zygos.wasi.WasiError.success);
        }
        fn procExit(ctx_ptr: ?*anyopaque, code: u32) void {
            const st: *NestedHostState = @ptrCast(@alignCast(ctx_ptr.?));
            st.exit_code = code;
        }
    };

    var host_state = NestedHostState{};
    defer host_state.write_buf.deinit(allocator);

    const backend = zygos.wasi.WasiHostBackend{
        .opaque_ctx = &host_state,
        .fd_write_fn = Callbacks.fdWrite,
        .fd_read_fn = Callbacks.fdRead,
        .fd_seek_fn = Callbacks.fdSeek,
        .fd_tell_fn = Callbacks.fdTell,
        .fd_close_fn = Callbacks.fdClose,
        .fd_prestat_get_fn = Callbacks.prestatGet,
        .fd_prestat_dir_name_fn = Callbacks.prestatDirName,
        .path_open_fn = Callbacks.pathOpen,
        .environ_sizes_get_fn = Callbacks.envSizesGet,
        .environ_get_fn = Callbacks.envGet,
        .clock_time_get_fn = Callbacks.clockGet,
        .random_get_fn = Callbacks.randomGet,
        .proc_exit_fn = Callbacks.procExit,
    };

    var store = vm.Store.init(allocator);
    defer store.deinit();
    var mock_module = vm.Module{ .allocator = allocator };
    defer mock_module.deinit();
    const mock_instance = try setupMockStoreAndInstance(allocator, &store, &mock_module);
    defer teardownMockStoreAndInstance(allocator, mock_instance);

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();
    try zygos.wasi.linkWasiWithBackend(allocator, &store, &linker, &backend);

    const mem = store.mems.items[mock_instance.mem_addrs[0]].data;

    // 1. Nested fd_write on stdout (no local wasi_ctx)
    std.mem.writeInt(u32, mem[100..104], 200, .little);
    std.mem.writeInt(u32, mem[104..108], 11, .little);
    @memcpy(mem[200..211], "NestedWASI!");
    const fn_write = linker.resolve("wasi_snapshot_preview1", "fd_write").?.func;
    const w_res = try vm.invokeFunction(allocator, &store, fn_write, &.{ .{ .i32 = 1 }, .{ .i32 = 100 }, .{ .i32 = 1 }, .{ .i32 = 300 } });
    defer allocator.free(w_res);
    try std.testing.expectEqual(@as(i32, 0), w_res[0].i32);
    try std.testing.expectEqualStrings("NestedWASI!", host_state.write_buf.items);

    // 2. Nested fd_read on stdin
    std.mem.writeInt(u32, mem[100..104], 400, .little);
    std.mem.writeInt(u32, mem[104..108], 18, .little);
    const fn_read = linker.resolve("wasi_snapshot_preview1", "fd_read").?.func;
    const r_res = try vm.invokeFunction(allocator, &store, fn_read, &.{ .{ .i32 = 0 }, .{ .i32 = 100 }, .{ .i32 = 1 }, .{ .i32 = 304 } });
    defer allocator.free(r_res);
    try std.testing.expectEqual(@as(i32, 0), r_res[0].i32);
    try std.testing.expectEqual(@as(u32, 18), std.mem.readInt(u32, mem[304..308], .little));
    try std.testing.expectEqualStrings("nested-stdin-bytes", mem[400..418]);

    // 3. Nested path_open + prestat + seek/tell + close
    const fn_prestat = linker.resolve("wasi_snapshot_preview1", "fd_prestat_get").?.func;
    const p_res = try vm.invokeFunction(allocator, &store, fn_prestat, &.{ .{ .i32 = 3 }, .{ .i32 = 500 } });
    defer allocator.free(p_res);
    try std.testing.expectEqual(@as(i32, 0), p_res[0].i32);
    try std.testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, mem[504..508], .little));

    @memcpy(mem[600..608], "cfg.json");
    const fn_open = linker.resolve("wasi_snapshot_preview1", "path_open").?.func;
    const o_res = try vm.invokeFunction(allocator, &store, fn_open, &.{
        .{ .i32 = 3 },   .{ .i32 = 0 }, .{ .i32 = 600 }, .{ .i32 = 8 },
        .{ .i32 = 0 },   .{ .i64 = 1 }, .{ .i64 = 0 },   .{ .i32 = 0 },
        .{ .i32 = 620 },
    });
    defer allocator.free(o_res);
    try std.testing.expectEqual(@as(i32, 0), o_res[0].i32);
    try std.testing.expectEqual(@as(i32, 9), std.mem.readInt(i32, mem[620..624], .little));

    const fn_seek = linker.resolve("wasi_snapshot_preview1", "fd_seek").?.func;
    const s_res = try vm.invokeFunction(allocator, &store, fn_seek, &.{ .{ .i32 = 9 }, .{ .i64 = 42 }, .{ .i32 = 0 }, .{ .i32 = 640 } });
    defer allocator.free(s_res);
    try std.testing.expectEqual(@as(i32, 0), s_res[0].i32);
    try std.testing.expectEqual(@as(u64, 42), std.mem.readInt(u64, mem[640..648], .little));

    const fn_close = linker.resolve("wasi_snapshot_preview1", "fd_close").?.func;
    const c_res = try vm.invokeFunction(allocator, &store, fn_close, &.{.{ .i32 = 9 }});
    defer allocator.free(c_res);
    try std.testing.expectEqual(@as(i32, 0), c_res[0].i32);
    try std.testing.expectEqual(@as(i32, 9), host_state.closed_fd);

    // 4. Nested clock_time_get & random_get
    const fn_clk = linker.resolve("wasi_snapshot_preview1", "clock_time_get").?.func;
    const clk_res = try vm.invokeFunction(allocator, &store, fn_clk, &.{ .{ .i32 = 1 }, .{ .i64 = 0 }, .{ .i32 = 700 } });
    defer allocator.free(clk_res);
    try std.testing.expectEqual(@as(i32, 0), clk_res[0].i32);
    try std.testing.expectEqual(@as(u64, 987654321), std.mem.readInt(u64, mem[700..708], .little));

    const fn_rand = linker.resolve("wasi_snapshot_preview1", "random_get").?.func;
    const rnd_res = try vm.invokeFunction(allocator, &store, fn_rand, &.{ .{ .i32 = 720 }, .{ .i32 = 4 } });
    defer allocator.free(rnd_res);
    try std.testing.expectEqual(@as(i32, 0), rnd_res[0].i32);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x5A, 0x5A, 0x5A, 0x5A }, mem[720..724]);

    // 5. Nested proc_exit forwarding
    const fn_exit = linker.resolve("wasi_snapshot_preview1", "proc_exit").?.func;
    try std.testing.expectError(error.UnreachableInstruction, vm.invokeFunction(allocator, &store, fn_exit, &.{.{ .i32 = 77 }}));
    try std.testing.expectEqual(@as(?u32, 77), host_state.exit_code);
}
