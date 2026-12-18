const std = @import("std");
const zygos = @import("zygos");

test "ZYGOS - Stateful Socket Migration Bar" {
    const allocator = std.testing.allocator;
    const migration_key: [32]u8 = @splat(0x55);
    const wrong_key: [32]u8 = @splat(0x66);

    // 1. Create original socket
    var socket = try zygos.async_net.AsyncSocket.init(allocator, .tcp);
    defer socket.deinit();

    socket.state = .connected;
    @memcpy(socket.read_buf[0..13], "Hello Client!");
    @memcpy(socket.write_buf[0..12], "Hello Server");

    // Create associated TLS connection state
    const tls_conn = try allocator.create(zygos.async_net.TlsConnection);
    tls_conn.* = .{
        .allocator = allocator,
        .host = try allocator.dupe(u8, "zygos-target.corp.internal"),
        .active = true,
        .tls_client = null,
        .stream = null,
        .has_active_secrets = true,
        .secrets = .{
            .master_secret = @splat(0x42),
            .client_write_key = @splat(0x11),
            .server_write_key = @splat(0x22),
            .client_write_iv = @splat(0x33),
            .server_write_iv = @splat(0x44),
            .sequence_number = 1,
        },
    };
    socket.tls_conn = tls_conn;

    // 2. Actively serialize socket with AEAD symmetric encryption
    const migration_blob = try socket.serializeMigration(allocator, migration_key);
    defer allocator.free(migration_blob);

    // 3. Deserializing with invalid key must fail cryptographically
    const dec_err = zygos.async_net.AsyncSocket.deserializeMigration(allocator, migration_blob, null, wrong_key);
    try std.testing.expectError(error.DecryptionFailed, dec_err);

    // 4. Deserializing truncated/malformed blob must fail safely
    const trunc_err = zygos.async_net.AsyncSocket.deserializeMigration(allocator, migration_blob[0..10], null, migration_key);
    try std.testing.expectError(error.MalformedMigrationData, trunc_err);

    // 5. Restore socket from valid migration blob on target node
    const restored_socket = try zygos.async_net.AsyncSocket.deserializeMigration(allocator, migration_blob, null, migration_key);
    defer restored_socket.deinit();

    // 6. Validate identical state preservation without loss
    try std.testing.expectEqual(socket.sock_type, restored_socket.sock_type);
    try std.testing.expectEqual(socket.state, restored_socket.state);

    // Validate buffers
    try std.testing.expectEqualSlices(u8, socket.read_buf, restored_socket.read_buf);
    try std.testing.expectEqualSlices(u8, socket.write_buf, restored_socket.write_buf);

    // Validate TLS state
    try std.testing.expect(restored_socket.tls_conn != null);
    const restored_tls = restored_socket.tls_conn.?;
    try std.testing.expectEqualSlices(u8, "zygos-target.corp.internal", restored_tls.host);
    try std.testing.expect(restored_tls.active);
    try std.testing.expect(restored_tls.has_active_secrets);
    try std.testing.expect(restored_tls.stream != null);
    try std.testing.expectEqual(@as(u64, 1), restored_tls.secrets.sequence_number);
}

test "ZYGOS - WasiIoUringReactor IORING_OP_POLL_ADD and wasi:io/poll Integration" {
    const builtin = @import("builtin");
    if (comptime builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) return error.SkipZigTest;
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;

    const allocator = std.testing.allocator;

    // 1. Direct WasiIoUringReactor IORING_OP_POLL_ADD + pollDescriptors on real socketpair
    var reactor = try zygos.wasi_io_uring.WasiIoUringReactor.init(allocator);
    defer reactor.deinit();

    const pair = try reactor.createSocketPair();
    defer {
        zygos.wasi.p1_types.closeSocketHandle(pair[0]);
        zygos.wasi.p1_types.closeSocketHandle(pair[1]);
    }

    const msg = "POLL_PING";
    _ = try reactor.submitZeroCopyIo(pair[1], msg);

    try reactor.submitSqe(.{
        .opcode = zygos.wasi_io_uring.IORING_OP_POLL_ADD,
        .fd = pair[0],
        .op_flags = zygos.wasi_io_uring.POLLIN,
        .user_data = 0x1234,
    });
    const completed = try reactor.enterRing(1, 1);
    try std.testing.expectEqual(@as(u32, 1), completed);
    const cqe = reactor.pollCompletion().?;
    try std.testing.expectEqual(@as(u64, 0x1234), cqe.user_data);
    try std.testing.expect((@as(u32, @intCast(@max(0, cqe.res))) & zygos.wasi_io_uring.POLLIN) != 0);

    var drain_buf: [32]u8 = undefined;
    const nr = try reactor.receiveZeroCopyIo(pair[0], &drain_buf);
    try std.testing.expectEqualStrings(msg, drain_buf[0..nr]);

    // 2. Full Preview2 wasi:io/poll + wasi:sockets/tcp subscribe + subscribe-duration via Linker
    var server = try zygos.wasi.Http2LoopbackServer.start(allocator);
    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(srv: *zygos.wasi.Http2LoopbackServer) void {
            srv.serveHttp11Once("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nPONG") catch {};
        }
    }.run, .{&server});
    defer {
        server.deinit();
        srv_thread.join();
    }

    var el = zygos.async_net.EventLoop.init(allocator);
    defer el.deinit();
    var fw = try zygos.async_net.Firewall.init(allocator, .{});
    defer fw.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    const mem_inst = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store.mems.append(allocator, mem_inst);
    try zygos.preview2.Preview2Context.writeGuestMemory(&store, 32, 10, "127.0.0.1\x00");

    var p2 = zygos.preview2.Preview2Context.init(allocator, &el, &fw);
    defer p2.deinit();

    var linker = zygos.vm.Linker.init(allocator);
    defer linker.deinit();
    try p2.registerImports(&store, &linker);

    const connect_fn = linker.resolve("wasi:sockets/tcp", "connect").?.func;
    const c_res = try zygos.vm.invokeFunction(allocator, &store, connect_fn, &.{ .{ .i32 = 32 }, .{ .i32 = @intCast(server.port) } });
    defer allocator.free(c_res);
    const sock_h = c_res[0].i32;
    try std.testing.expect(sock_h > 0);

    const subscribe_fn = linker.resolve("wasi:sockets/tcp", "subscribe").?.func;
    const s_res = try zygos.vm.invokeFunction(allocator, &store, subscribe_fn, &.{ .{ .i32 = sock_h }, .{ .i32 = 2 } }); // POLLOUT
    defer allocator.free(s_res);
    const sock_pollable = s_res[0].i32;
    try std.testing.expect(sock_pollable > 0);

    const sub_dur_fn = linker.resolve("wasi:clocks/monotonic-clock", "subscribe-duration").?.func;
    const t_res = try zygos.vm.invokeFunction(allocator, &store, sub_dur_fn, &.{.{ .i64 = 10_000_000_000 }}); // 10s future timer
    defer allocator.free(t_res);
    const timer_pollable = t_res[0].i32;
    try std.testing.expect(timer_pollable > 0);

    // Put [sock_pollable, timer_pollable] at guest addr 256, output indices at addr 512
    const mem = store.mems.items[0].data;
    std.mem.writeInt(i32, mem[256..260], sock_pollable, .little);
    std.mem.writeInt(i32, mem[260..264], timer_pollable, .little);

    const poll_fn = linker.resolve("wasi:io/poll", "poll").?.func;
    const p_res = try zygos.vm.invokeFunction(allocator, &store, poll_fn, &.{ .{ .i32 = 256 }, .{ .i32 = 2 }, .{ .i32 = 512 } });
    defer allocator.free(p_res);
    try std.testing.expect(p_res[0].i32 >= 1);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, mem[512..516], .little));

    // Also verify monotonic timer readiness for 0ns duration
    const t0_res = try zygos.vm.invokeFunction(allocator, &store, sub_dur_fn, &.{.{ .i64 = 0 }});
    defer allocator.free(t0_res);
    const ready_fn = linker.resolve("wasi:io/poll", "[method]pollable.ready").?.func;
    const r0_res = try zygos.vm.invokeFunction(allocator, &store, ready_fn, &.{.{ .i32 = t0_res[0].i32 }});
    defer allocator.free(r0_res);
    try std.testing.expectEqual(@as(i32, 1), r0_res[0].i32);

    const drop_fn = linker.resolve("wasi:io/poll", "[resource-drop]pollable").?.func;
    const d1 = try zygos.vm.invokeFunction(allocator, &store, drop_fn, &.{.{ .i32 = sock_pollable }});
    defer allocator.free(d1);
    const d2 = try zygos.vm.invokeFunction(allocator, &store, drop_fn, &.{.{ .i32 = timer_pollable }});
    defer allocator.free(d2);
    const d3 = try zygos.vm.invokeFunction(allocator, &store, drop_fn, &.{.{ .i32 = t0_res[0].i32 }});
    defer allocator.free(d3);
}

test "ZYGOS - Concurrent std.Thread non-blocking wasi:io/poll and WasiSocketCapabilities isolation" {
    const builtin = @import("builtin");
    if (comptime builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) return error.SkipZigTest;
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;

    const allocator = std.testing.allocator;

    // 1. Non-blocking poll readiness transitions driven by concurrent std.Thread peer
    var reactor = try zygos.wasi_io_uring.WasiIoUringReactor.init(allocator);
    defer reactor.deinit();

    const pair = try reactor.createSocketPair();
    defer {
        zygos.wasi.p1_types.closeSocketHandle(pair[0]);
        zygos.wasi.p1_types.closeSocketHandle(pair[1]);
    }

    var el = zygos.async_net.EventLoop.init(allocator);
    defer el.deinit();
    var fw = try zygos.async_net.Firewall.init(allocator, .{});
    defer fw.deinit();

    var p2 = zygos.preview2.Preview2Context.init(allocator, &el, &fw);
    defer p2.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    const mem_inst = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store.mems.append(allocator, mem_inst);

    var linker = zygos.vm.Linker.init(allocator);
    defer linker.deinit();
    try p2.registerImports(&store, &linker);

    // Enforce WasiSocketCapabilities: allow TCP up to max_sockets=2, block UDP and listen
    p2.setSocketCapabilities(.{
        .allow_tcp = true,
        .allow_udp = false,
        .allow_listen = false,
        .max_sockets = 2,
    });
    try zygos.preview2.Preview2Context.writeGuestMemory(&store, 16, 10, "127.0.0.1\x00");

    const udp_connect_fn = linker.resolve("wasi:sockets/udp", "connect").?.func;
    try std.testing.expectError(
        error.AccessDenied,
        zygos.vm.invokeFunction(allocator, &store, udp_connect_fn, &.{ .{ .i32 = 16 }, .{ .i32 = 8080 } }),
    );

    const tcp_listen_fn = linker.resolve("wasi:sockets/tcp", "listen").?.func;
    try std.testing.expectError(
        error.AccessDenied,
        zygos.vm.invokeFunction(allocator, &store, tcp_listen_fn, &.{ .{ .i32 = 16 }, .{ .i32 = 0 }, .{ .i32 = 4 } }),
    );

    // Concurrent server serving 3 connections while max_sockets=2 is enforced
    var srv = try zygos.wasi.Http2LoopbackServer.start(allocator);
    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *zygos.wasi.Http2LoopbackServer) void {
            var k: usize = 0;
            while (k < 2) : (k += 1) {
                s.serveHttp11Once("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK") catch {};
            }
        }
    }.run, .{&srv});
    defer {
        srv.deinit();
        srv_thread.join();
    }

    const tcp_connect_fn = linker.resolve("wasi:sockets/tcp", "connect").?.func;
    const tcp_close_fn = linker.resolve("wasi:sockets/tcp", "close").?.func;

    const c1 = try zygos.vm.invokeFunction(allocator, &store, tcp_connect_fn, &.{ .{ .i32 = 16 }, .{ .i32 = @intCast(srv.port) } });
    defer allocator.free(c1);
    try std.testing.expect(c1[0].i32 > 0);

    const c2 = try zygos.vm.invokeFunction(allocator, &store, tcp_connect_fn, &.{ .{ .i32 = 16 }, .{ .i32 = @intCast(srv.port) } });
    defer allocator.free(c2);
    try std.testing.expect(c2[0].i32 > 0);

    // 3rd simultaneous socket exceeds max_sockets = 2
    const c3 = try zygos.vm.invokeFunction(allocator, &store, tcp_connect_fn, &.{ .{ .i32 = 16 }, .{ .i32 = @intCast(srv.port) } });
    defer allocator.free(c3);
    try std.testing.expectEqual(@as(i32, -1), c3[0].i32);

    // Verify concurrent non-blocking poll readiness across threads with socketpair
    const sock_ptr = try allocator.create(zygos.async_net.AsyncSocket);
    sock_ptr.* = .{
        .allocator = allocator,
        .fd = if (comptime @import("builtin").os.tag == .windows) @ptrFromInt(@as(usize, @intCast(pair[0]))) else pair[0],
        .state = .connected,
        .sock_type = .tcp,
        .read_buf = try allocator.alloc(u8, 64),
        .write_buf = try allocator.alloc(u8, 64),
    };
    const sock_res = try allocator.create(zygos.preview2.p2_sockets.SocketResource);
    sock_res.* = .{
        .socket = sock_ptr,
        .event_loop = &el,
        .is_outbound = false,
        .registered_in_loop = false,
    };
    const sock_h = try p2.resources.pushTyped(zygos.preview2.p2_sockets.SocketResource, sock_res, struct {
        fn dtor(alloc: std.mem.Allocator, ptr: *anyopaque) void {
            const sr = @as(*zygos.preview2.p2_sockets.SocketResource, @ptrCast(@alignCast(ptr)));
            alloc.free(sr.socket.read_buf);
            alloc.free(sr.socket.write_buf);
            alloc.destroy(sr.socket);
            alloc.destroy(sr);
        }
    }.dtor);

    const sub_fn = linker.resolve("wasi:sockets/tcp", "subscribe").?.func;
    const pollable_res = try zygos.vm.invokeFunction(allocator, &store, sub_fn, &.{ .{ .i32 = sock_h }, .{ .i32 = 1 } }); // POLLIN
    defer allocator.free(pollable_res);
    const pollable_h = pollable_res[0].i32;

    const ready_fn = linker.resolve("wasi:io/poll", "[method]pollable.ready").?.func;
    const before_ready = try zygos.vm.invokeFunction(allocator, &store, ready_fn, &.{.{ .i32 = pollable_h }});
    defer allocator.free(before_ready);
    try std.testing.expectEqual(@as(i32, 0), before_ready[0].i32);

    const writer_thread = try std.Thread.spawn(.{}, struct {
        fn run(r: *zygos.wasi_io_uring.WasiIoUringReactor, fd: i32) void {
            _ = r.submitZeroCopyIo(fd, "ASYNC_WAKE") catch {};
        }
    }.run, .{ &reactor, pair[1] });
    defer writer_thread.join();

    const mem = store.mems.items[0].data;
    std.mem.writeInt(i32, mem[128..132], pollable_h, .little);
    const poll_fn = linker.resolve("wasi:io/poll", "poll").?.func;
    var ready_count: i32 = 0;
    var tries: usize = 0;
    while (tries < 40) : (tries += 1) {
        const p_res = try zygos.vm.invokeFunction(allocator, &store, poll_fn, &.{ .{ .i32 = 128 }, .{ .i32 = 1 }, .{ .i32 = 256 } });
        ready_count = p_res[0].i32;
        allocator.free(p_res);
        if (ready_count > 0) break;
    }
    try std.testing.expectEqual(@as(i32, 1), ready_count);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, mem[256..260], .little));

    var rx_buf: [32]u8 = undefined;
    const rx_n = try reactor.receiveZeroCopyIo(pair[0], &rx_buf);
    try std.testing.expectEqualStrings("ASYNC_WAKE", rx_buf[0..rx_n]);

    const drop_fn = linker.resolve("wasi:io/poll", "[resource-drop]pollable").?.func;
    allocator.free(try zygos.vm.invokeFunction(allocator, &store, drop_fn, &.{.{ .i32 = pollable_h }}));
    allocator.free(try zygos.vm.invokeFunction(allocator, &store, tcp_close_fn, &.{.{ .i32 = c1[0].i32 }}));
    allocator.free(try zygos.vm.invokeFunction(allocator, &store, tcp_close_fn, &.{.{ .i32 = c2[0].i32 }}));
}

test "ZYGOS - Async error.Suspended + resumeExecution & Trap WASI Cleanup" {
    const allocator = std.testing.allocator;

    // 1. Guest Wasm module calling imported wait_once(i32) -> i32, returning wait_once(x) + 100
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x02, 0x0E, 0x01, 0x03, 'e',  'n',  'v',  0x06,
        'y',  'i',  'e',  'l',  'd',  '1',  0x00, 0x00,
        0x03, 0x02, 0x01, 0x00, 0x07, 0x06, 0x01, 0x02,
        'g',  'o',  0x00, 0x01, 0x0A, 0x0C, 0x01, 0x0A,
        0x00, 0x20, 0x00, 0x10, 0x00, 0x41, 0xE4, 0x00,
        0x6A, 0x0B,
    };

    var dec = zygos.Decoder.init(&wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.vm.Linker.init(allocator);
    defer linker.deinit();

    var SuspendCtx = struct {
        did_suspend: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        fn hostYield(
            userdata: ?*anyopaque,
            alloc: std.mem.Allocator,
            st: *zygos.vm.Store,
            args: []const zygos.types.Value,
            results: []zygos.types.Value,
        ) zygos.errors.WasmError!void {
            _ = alloc;
            _ = st;
            const self: *@This() = @ptrCast(@alignCast(userdata.?));
            if (!self.did_suspend.swap(true, .acq_rel)) {
                return error.Suspended;
            }
            results[0] = .{ .i32 = args[0].i32 * 2 };
        }
    }{};

    const ft = zygos.types.FuncType{
        .params = &[_]zygos.types.ValType{.i32},
        .results = &[_]zygos.types.ValType{.i32},
    };
    const host_addr = try zygos.vm.createHostFunction(allocator, &store, ft, @TypeOf(SuspendCtx).hostYield, &SuspendCtx);
    try linker.define("env", "yield1", .{ .func = host_addr });

    var inst = try zygos.vm.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const first_err = inst.invokeFunctionName(allocator, &store, "go", &.{.{ .i32 = 21 }});
    try std.testing.expectError(error.Suspended, first_err);
    try std.testing.expect(store.suspended_interpreter != null);

    const resumed = try zygos.vm.resumeExecution(&store);
    defer allocator.free(resumed);
    try std.testing.expectEqual(@as(i32, 142), resumed[0].i32);

    // 2. Verify cleanupWasiOnTrap closes owned WASI sockets and increments trap metrics on EpochDeadlineExceeded
    var wasi_ctx = try zygos.wasi.WasiContext.init(allocator);
    defer wasi_ctx.deinit();
    const pair = try zygos.wasi_io_uring.WasiIoUringReactor.init(allocator);
    var reactor = pair;
    defer reactor.deinit();
    const fds = try reactor.createSocketPair();
    defer zygos.wasi.p1_types.closeSocketHandle(fds[1]);
    _ = try wasi_ctx.addOwnedSocket("127.0.0.1", 9001, fds[0]);
    try std.testing.expectEqual(@as(usize, 1), wasi_ctx.sockets.items.len);

    store.wasi_ctx = &wasi_ctx;
    store.wasi_version = 1;
    try std.testing.expect(zygos.vm.isGuestTrapError(error.EpochDeadlineExceeded));
    zygos.vm.cleanupWasiOnTrap(&store);
    try std.testing.expectEqual(@as(usize, 0), wasi_ctx.sockets.items.len);
}
