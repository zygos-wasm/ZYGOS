const std = @import("std");
const zygos = @import("zygos");
const preview2 = zygos.preview2;
const async_net = zygos.async_net;
const vm = zygos.vm;

var destructor_called_count: u32 = 0;
fn dummyDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    _ = allocator;
    const val_ptr: *u32 = @ptrCast(@alignCast(ptr));
    std.testing.expectEqual(@as(u32, 1337), val_ptr.*) catch {};
    destructor_called_count += 1;
}

test "WASI Preview 2 - ResourceTable initialization" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var table = preview2.ResourceTable.init(allocator);
    defer table.deinit();
    try std.testing.expectEqual(@as(i32, 1), table.next_handle);
}

test "WASI Preview 2 - ResourceTable basic push and get" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var table = preview2.ResourceTable.init(allocator);
    defer table.deinit();

    var dummy: u32 = 1337;
    const handle = try table.push(&dummy, null);
    try std.testing.expect(handle > 0);

    const retrieved = table.get(handle);
    try std.testing.expectEqual(&dummy, @as(*u32, @ptrCast(@alignCast(retrieved.?))));
}

test "WASI Preview 2 - ResourceTable remove frees handle" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var table = preview2.ResourceTable.init(allocator);
    defer table.deinit();

    var dummy: u32 = 1337;
    const handle = try table.push(&dummy, null);
    table.remove(handle);
    try std.testing.expect(table.get(handle) == null);
}

test "WASI Preview 2 - ResourceTable destructor on remove" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var table = preview2.ResourceTable.init(allocator);
    defer table.deinit();

    destructor_called_count = 0;
    var dummy: u32 = 1337;
    const handle = try table.push(&dummy, dummyDestructor);
    table.remove(handle);
    try std.testing.expectEqual(@as(u32, 1), destructor_called_count);
}

test "WASI Preview 2 - ResourceTable destructor on deinit" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    destructor_called_count = 0;
    {
        var table = preview2.ResourceTable.init(allocator);
        defer table.deinit();

        var dummy: u32 = 1337;
        _ = try table.push(&dummy, dummyDestructor);
    }
    // Destructor should have been called during deinit
    try std.testing.expectEqual(@as(u32, 1), destructor_called_count);
}

test "WASI Preview 2 - ResourceTable concurrent push safety" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var table = preview2.ResourceTable.init(allocator);
    defer table.deinit();

    const thread_count = 4;
    var threads: [thread_count]std.Thread = undefined;
    var dummy: u32 = 1234;

    const runner = struct {
        fn run(t: *preview2.ResourceTable, d: *u32) void {
            var i: usize = 0;
            while (i < 50) : (i += 1) {
                _ = t.push(d, null) catch {};
            }
        }
    }.run;

    for (0..thread_count) |i| {
        threads[i] = try std.Thread.spawn(.{}, runner, .{ &table, &dummy });
    }
    for (0..thread_count) |i| {
        threads[i].join();
    }

    try std.testing.expect(table.next_handle > 200);
}

test "WASI Preview 2 - AsyncChannel initialization and empty pop" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var chan = try preview2.AsyncChannel.init(allocator);
    defer chan.deinit();
    try std.testing.expect(chan.tryPop() == null);
}

test "WASI Preview 2 - AsyncChannel FIFO ordering" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var chan = try preview2.AsyncChannel.init(allocator);
    defer chan.deinit();

    try chan.push("msgA");
    try chan.push("msgB");

    const first = chan.tryPop();
    try std.testing.expect(first != null);
    defer allocator.free(first.?);
    try std.testing.expectEqualStrings("msgA", first.?);

    const second = chan.tryPop();
    try std.testing.expect(second != null);
    defer allocator.free(second.?);
    try std.testing.expectEqualStrings("msgB", second.?);
}

test "WASI Preview 2 - AsyncChannel concurrent push safety" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var chan = try preview2.AsyncChannel.init(allocator);
    defer chan.deinit();

    const thread_count = 4;
    var threads: [thread_count]std.Thread = undefined;

    const runner = struct {
        fn run(c: *preview2.AsyncChannel) void {
            var i: usize = 0;
            while (i < 20) : (i += 1) {
                c.push("concurrent_msg") catch {};
            }
        }
    }.run;

    for (0..thread_count) |i| {
        threads[i] = try std.Thread.spawn(.{}, runner, .{chan});
    }
    for (0..thread_count) |i| {
        threads[i].join();
    }

    var popped_count: usize = 0;
    while (chan.tryPop()) |msg| {
        allocator.free(msg);
        popped_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 80), popped_count);
}

test "WASI Preview 2 - AsyncChannel concurrent pop safety" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var chan = try preview2.AsyncChannel.init(allocator);
    defer chan.deinit();

    var i: usize = 0;
    while (i < 100) : (i += 1) {
        try chan.push("element");
    }

    const thread_count = 4;
    var threads: [thread_count]std.Thread = undefined;
    var counter = std.atomic.Value(usize).init(0);

    const runner = struct {
        fn run(c: *preview2.AsyncChannel, cnt: *std.atomic.Value(usize), alloc: std.mem.Allocator) void {
            while (c.tryPop()) |msg| {
                alloc.free(msg);
                _ = cnt.fetchAdd(1, .monotonic);
            }
        }
    }.run;

    for (0..thread_count) |idx| {
        threads[idx] = try std.Thread.spawn(.{}, runner, .{ chan, &counter, allocator });
    }
    for (0..thread_count) |idx| {
        threads[idx].join();
    }

    try std.testing.expectEqual(@as(usize, 100), counter.load(.monotonic));
}

test "WASI Preview 2 - Preview2Context register tcp and http imports" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var el = async_net.EventLoop.init(allocator);
    defer el.deinit();

    var fw = try async_net.Firewall.init(allocator, .{});
    defer fw.deinit();

    var ctx = preview2.Preview2Context.init(allocator, &el, &fw);
    defer ctx.deinit();

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    try ctx.registerImports(&store, &linker);

    const res_connect = linker.resolve("wasi:sockets/tcp", "connect");
    try std.testing.expect(res_connect != null);

    const res_handle = linker.resolve("wasi:http/outgoing-handler", "handle");
    try std.testing.expect(res_handle != null);
}

test "WASI Preview 2 - Preview2Context tcp host function firewall allowed" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var server = try zygos.wasi.Http2LoopbackServer.start(allocator);
    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(srv: *zygos.wasi.Http2LoopbackServer) void {
            srv.serveHttp11Once("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n") catch {};
        }
    }.run, .{&server});
    defer {
        server.deinit();
        srv_thread.join();
    }

    var el = async_net.EventLoop.init(allocator);
    defer el.deinit();

    var fw = try async_net.Firewall.init(allocator, .{});
    defer fw.deinit();

    var ctx = preview2.Preview2Context.init(allocator, &el, &fw);
    defer ctx.deinit();

    var store = vm.Store.init(allocator);
    defer store.deinit();

    const mem_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store.mems.append(allocator, mem_inst);
    try preview2.Preview2Context.writeGuestMemory(&store, 100, 10, "127.0.0.1\x00");

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    try ctx.registerImports(&store, &linker);
    const res_connect = linker.resolve("wasi:sockets/tcp", "connect").?;

    // Invalid pointer (0) must explicitly fail with -1
    var invalid_args = [_]zygos.Value{ .{ .i32 = 0 }, .{ .i32 = @intCast(server.port) } };
    const invalid_res = try vm.invokeFunction(allocator, &store, res_connect.func, &invalid_args);
    defer allocator.free(invalid_res);
    try std.testing.expectEqual(@as(i32, -1), invalid_res[0].i32);

    // Connect parameters: host_ptr (i32) and port (i32)
    var args = [_]zygos.Value{ .{ .i32 = 100 }, .{ .i32 = @intCast(server.port) } };

    const res = try vm.invokeFunction(allocator, &store, res_connect.func, &args);
    defer allocator.free(res);

    try std.testing.expect(res[0].i32 > 0);
    // Let's verify that the resources table contains the socket
    try std.testing.expect(ctx.resources.next_handle > 1);
}

test "WASI Preview 2 - Preview2Context tcp host function firewall denied" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var el = async_net.EventLoop.init(allocator);
    defer el.deinit();

    var fw = try async_net.Firewall.init(allocator, .{});
    defer fw.deinit();
    try fw.addDenyRule("example.com");

    var ctx = preview2.Preview2Context.init(allocator, &el, &fw);
    defer ctx.deinit();

    var store = vm.Store.init(allocator);
    defer store.deinit();

    const mem_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store.mems.append(allocator, mem_inst);
    try preview2.Preview2Context.writeGuestMemory(&store, 100, 12, "example.com\x00");

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    try ctx.registerImports(&store, &linker);
    const res_connect = linker.resolve("wasi:sockets/tcp", "connect").?;

    var args = [_]zygos.Value{ .{ .i32 = 100 }, .{ .i32 = 80 } };

    // Expect access denied error because "example.com" is blocked
    if (vm.invokeFunction(allocator, &store, res_connect.func, &args)) |res| {
        allocator.free(res);
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqual(error.AccessDenied, err);
    }
}

test "WASI Preview 2 - Preview2Context http host function loopback response" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var server = try zygos.wasi.Http2LoopbackServer.start(allocator);
    defer server.deinit();

    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(srv: *zygos.wasi.Http2LoopbackServer) void {
            srv.serveHttp11Once("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 4\r\nConnection: close\r\n\r\nPONG") catch {};
        }
    }.run, .{&server});

    var el = async_net.EventLoop.init(allocator);
    defer el.deinit();

    var fw = try async_net.Firewall.init(allocator, .{});
    defer fw.deinit();

    var ctx = preview2.Preview2Context.init(allocator, &el, &fw);
    defer ctx.deinit();

    var store = vm.Store.init(allocator);
    defer store.deinit();

    const mem_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store.mems.append(allocator, mem_inst);

    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/hello\x00", .{server.port});
    defer allocator.free(url);
    try preview2.Preview2Context.writeGuestMemory(&store, 200, url.len, url);

    // Build strict 16-byte HttpRequestDescriptor at offset 100
    var req_desc: [16]u8 = undefined;
    std.mem.writeInt(u32, req_desc[0..4], 200, .little); // url_ptr
    std.mem.writeInt(u32, req_desc[4..8], 300, .little); // body_out_ptr
    std.mem.writeInt(u32, req_desc[8..12], 128, .little); // body_out_cap
    std.mem.writeInt(u32, req_desc[12..16], 500, .little); // bytes_written_ptr
    @memcpy(store.mems.items[0].data[100..116], &req_desc);

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    try ctx.registerImports(&store, &linker);
    const res_handle = linker.resolve("wasi:http/outgoing-handler", "handle").?;

    // Invalid pointer (0) must return -1
    var bad_args = [_]zygos.Value{.{ .i32 = 0 }};
    const bad_res = try vm.invokeFunction(allocator, &store, res_handle.func, &bad_args);
    defer allocator.free(bad_res);
    try std.testing.expectEqual(@as(i32, -1), bad_res[0].i32);

    var args = [_]zygos.Value{.{ .i32 = 100 }};
    const res = try vm.invokeFunction(allocator, &store, res_handle.func, &args);
    defer allocator.free(res);
    srv_thread.join();

    try std.testing.expect(res[0].i32 > 0);
    const written = std.mem.readInt(u32, store.mems.items[0].data[500..504], .little);
    try std.testing.expectEqual(@as(u32, 4), written);
    try std.testing.expectEqualStrings("PONG", store.mems.items[0].data[300..304]);
}

test "WASI Canonical ABI - string lifters and lowers" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    // Create a mock memory instance in store
    const mem_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store.mems.append(allocator, mem_inst);

    const input_str = "Elite Technical Agent";
    // Lower string to address 100
    try zygos.preview2.Preview2Context.writeGuestMemory(&store, 100, input_str.len, input_str);

    // Lift string back using CanonicalAbi
    const canon_abi = zygos.canonical_abi.CanonicalAbi;
    const lifted = try canon_abi.canonLiftString(&store, 100, input_str.len, allocator);
    defer allocator.free(lifted);

    try std.testing.expectEqualStrings(input_str, lifted);
}

test "WASI Canonical ABI - ResourceTracker lifecycle" {
    const allocator = std.testing.allocator;
    const canon_abi = zygos.canonical_abi.CanonicalAbi;
    var tracker = canon_abi.ResourceTracker.init(allocator);
    defer tracker.deinit();

    destructor_called_count = 0;
    var dummy: u32 = 1337;
    const handle = try tracker.track(&dummy, dummyDestructor);
    try std.testing.expect(handle > 0);

    const destroyed = tracker.untrackAndDestroy(handle);
    try std.testing.expect(destroyed);
    try std.testing.expectEqual(@as(u32, 1), destructor_called_count);

    // Untracking a non-existent or already destroyed resource returns false
    try std.testing.expect(!tracker.untrackAndDestroy(handle));
}

test "WASI Canonical ABI - complex type lifters and lowers" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    // Create a mock memory instance in store
    const mem_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store.mems.append(allocator, mem_inst);

    const canon_abi = zygos.canonical_abi.CanonicalAbi;
    const ComponentType = zygos.component.ComponentType;

    // 1. Record Test
    var fields = [_]zygos.component.RecordField{
        .{ .name = try allocator.dupe(u8, "field_u8"), .type = .{ .primitive = .u8 } },
        .{ .name = try allocator.dupe(u8, "field_u32"), .type = .{ .primitive = .u32 } },
    };
    defer {
        for (fields) |f| allocator.free(f.name);
    }
    const record_type = ComponentType{ .record = .{ .fields = &fields } };

    const rec_val = canon_abi.ComponentValue{
        .record = &[_]canon_abi.ComponentValue{
            .{ .primitive = .{ .u8 = 42 } },
            .{ .primitive = .{ .u32 = 1337 } },
        },
    };

    // Lower record at address 100
    try canon_abi.canonLower(&store, 100, record_type, rec_val);

    // Lift record back
    const lifted_rec = try canon_abi.canonLift(&store, 100, record_type, allocator);
    defer lifted_rec.deinit(allocator);

    try std.testing.expectEqual(@as(u8, 42), lifted_rec.record[0].primitive.u8);
    try std.testing.expectEqual(@as(u32, 1337), lifted_rec.record[1].primitive.u32);

    // 2. Option Test
    const opt_type = ComponentType{ .option = .{ .inner = &.{ .primitive = .u32 } } };
    const opt_val = canon_abi.ComponentValue{
        .option = &.{ .primitive = .{ .u32 = 999 } },
    };

    // Lower option at address 200
    try canon_abi.canonLower(&store, 200, opt_type, opt_val);

    // Lift option back
    const lifted_opt = try canon_abi.canonLift(&store, 200, opt_type, allocator);
    defer lifted_opt.deinit(allocator);

    try std.testing.expectEqual(@as(u32, 999), lifted_opt.option.?.primitive.u32);
}

test "WASI Preview 2 - Socket options (get/set) and emergency cleanup on traps" {
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var server = try zygos.wasi.Http2LoopbackServer.start(allocator);
    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(srv: *zygos.wasi.Http2LoopbackServer) void {
            srv.serveHttp11Once("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n") catch {};
        }
    }.run, .{&server});
    defer {
        server.deinit();
        srv_thread.join();
    }

    var el = async_net.EventLoop.init(allocator);
    defer el.deinit();

    var fw = try async_net.Firewall.init(allocator, .{});
    defer fw.deinit();

    var store = vm.Store.init(allocator);
    defer store.deinit();

    // Create memory in store for host strings and socket option buffers
    const mem_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store.mems.append(allocator, mem_inst);
    try preview2.Preview2Context.writeGuestMemory(&store, 50, 10, "127.0.0.1\x00");

    const heap_ctx = try allocator.create(preview2.Preview2Context);
    heap_ctx.* = preview2.Preview2Context.init(allocator, &el, &fw);
    store.wasi_ctx = heap_ctx;
    store.wasi_ctx_owned = true;
    store.wasi_version = 2;

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    try heap_ctx.registerImports(&store, &linker);

    // Retrieve socket connect from linker
    const res_connect = linker.resolve("wasi:sockets/tcp", "connect").?;
    var connect_args = [_]zygos.Value{ .{ .i32 = 50 }, .{ .i32 = @intCast(server.port) } };
    const connect_res = try vm.invokeFunction(allocator, &store, res_connect.func, &connect_args);
    defer allocator.free(connect_res);

    const socket_handle = connect_res[0].i32;
    try std.testing.expect(socket_handle > 0);

    // Test set_sock_opt via linker
    // Configure SO_KEEPALIVE to true (1)
    const opt_val_bytes = [_]u8{ 1, 0, 0, 0 }; // i32(1)
    @memcpy(store.mems.items[0].data[100..104], &opt_val_bytes);

    const SOL_SOCKET_VAL: i32 = if (comptime @import("builtin").os.tag == .windows or @import("builtin").os.tag == .macos) 0xFFFF else 1;
    const SO_KEEPALIVE_VAL: i32 = if (comptime @import("builtin").os.tag == .windows or @import("builtin").os.tag == .macos) 0x0008 else 9;

    const res_set_opt = linker.resolve("wasi:sockets/tcp", "set_sock_opt").?;
    var set_args = [_]zygos.Value{
        .{ .i32 = socket_handle },
        .{ .i32 = SOL_SOCKET_VAL },
        .{ .i32 = SO_KEEPALIVE_VAL },
        .{ .i32 = 100 }, // optval_ptr
        .{ .i32 = 4 }, // optval_len
    };
    const set_res = try vm.invokeFunction(allocator, &store, res_set_opt.func, &set_args);
    defer allocator.free(set_res);
    try std.testing.expectEqual(@as(i32, 0), set_res[0].i32);

    // Test get_sock_opt via linker
    const res_get_opt = linker.resolve("wasi:sockets/tcp", "get_sock_opt").?;
    var get_args = [_]zygos.Value{
        .{ .i32 = socket_handle },
        .{ .i32 = SOL_SOCKET_VAL },
        .{ .i32 = SO_KEEPALIVE_VAL },
        .{ .i32 = 200 }, // optval_ptr
        .{ .i32 = 4 }, // optval_len
    };
    const get_res = try vm.invokeFunction(allocator, &store, res_get_opt.func, &get_args);
    defer allocator.free(get_res);
    try std.testing.expect(get_res[0].i32 >= 0);

    // Test emergencyCleanupWasi
    // Cleanup must close sockets and set store.wasi_ctx = null without memory leaks
    vm.setActiveStore(&store);
    zygos.traps.emergencyCleanupWasi();
    try std.testing.expect(store.wasi_ctx == null);
}
