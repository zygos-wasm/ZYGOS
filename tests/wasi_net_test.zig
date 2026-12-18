const std = @import("std");
const zygos = @import("zygos");
const async_net = zygos.async_net;
const preview2 = zygos.preview2;
const vm = zygos.vm;
const types = zygos.types;
const builtin = @import("builtin");

test "WASI-Sockets: AsyncSocket native lifecycle on Windows and Linux" {
    if (comptime builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) return error.SkipZigTest;

    const allocator = std.testing.allocator;

    // Test TCP socket creation
    var tcp_sock = try async_net.AsyncSocket.init(allocator, .tcp);
    defer tcp_sock.deinit();

    try std.testing.expectEqual(async_net.AsyncSocket.SocketState.connecting, tcp_sock.state);
    try std.testing.expectEqual(async_net.AsyncSocket.SocketType.tcp, tcp_sock.sock_type);
    try std.testing.expect(tcp_sock.canWrite());

    // Test UDP socket creation
    var udp_sock = try async_net.AsyncSocket.init(allocator, .udp);
    defer udp_sock.deinit();

    try std.testing.expectEqual(async_net.AsyncSocket.SocketType.udp, udp_sock.sock_type);
}

test "WASI-Sockets: Preview2 Context socket wrappers" {
    if (comptime builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) return error.SkipZigTest;
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var el = async_net.EventLoop.init(allocator);
    defer el.deinit();
}

test "WASI-Sockets: Socket and FD quotas enforced in Preview2Context and WasiContext" {
    if (comptime builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) return error.SkipZigTest;
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;

    const allocator = std.testing.allocator;

    // 1. WasiContext socket quota (max_connections) + TenantQuota
    var tq = try zygos.TenantQuota.create(allocator, "net-tenant", .{
        .max_sockets = 2,
        .max_wasi_fds = 2,
    });
    defer tq.unref();

    var wasi_ctx = try zygos.wasi.WasiContext.initAdvanced(allocator, false, null, null, 10, 2);
    defer wasi_ctx.deinit();
    wasi_ctx.tenant_quota = tq;

    const s0 = try wasi_ctx.addSocket("127.0.0.1", 8000, -1);
    try std.testing.expectEqual(@as(usize, 0), s0);
    const s1 = try wasi_ctx.addSocket("127.0.0.1", 8001, -1);
    try std.testing.expectEqual(@as(usize, 1), s1);
    try std.testing.expectError(error.TooManyConnections, wasi_ctx.addSocket("127.0.0.1", 8002, -1));

    // 2. Preview2Context quota check against firewall.max_connections & TenantQuota
    var el = async_net.EventLoop.init(allocator);
    defer el.deinit();
    var fw = try async_net.Firewall.init(allocator, .{ .max_connections = 1 });
    defer fw.deinit();

    var p2 = preview2.Preview2Context.init(allocator, &el, &fw);
    defer p2.deinit();
    p2.setTenantQuota(tq);

    try std.testing.expect(!tq.reserveSocket()); // already 2/2 used by wasi_ctx
    wasi_ctx.cleanupPendingResources();
    try std.testing.expectEqual(@as(u64, 0), tq.active_sockets.load(.acquire));

    // Loopback server to test real connect + max_connections=1 enforcement via host functions
    var server = try zygos.wasi.Http2LoopbackServer.start(allocator);
    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(srv: *zygos.wasi.Http2LoopbackServer) void {
            srv.serveHttp11Once("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK") catch {};
        }
    }.run, .{&server});
    defer {
        server.deinit();
        srv_thread.join();
    }

    var store = vm.Store.init(allocator);
    defer store.deinit();
    const mem_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store.mems.append(allocator, mem_inst);
    try preview2.Preview2Context.writeGuestMemory(&store, 64, 10, "127.0.0.1\x00");

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();
    try p2.registerImports(&store, &linker);

    const connect_fn = linker.resolve("wasi:sockets/tcp", "connect").?.func;
    const res1 = try vm.invokeFunction(allocator, &store, connect_fn, &.{ .{ .i32 = 64 }, .{ .i32 = @intCast(server.port) } });
    defer allocator.free(res1);
    try std.testing.expect(res1[0].i32 > 0);
    try std.testing.expectEqual(@as(u64, 1), tq.active_sockets.load(.acquire));

    // Second connection must be rejected by max_connections=1
    const res2 = try vm.invokeFunction(allocator, &store, connect_fn, &.{ .{ .i32 = 64 }, .{ .i32 = @intCast(server.port) } });
    defer allocator.free(res2);
    try std.testing.expectEqual(@as(i32, -1), res2[0].i32);
    try std.testing.expectEqual(@as(u64, 1), tq.active_sockets.load(.acquire));

    // Close first socket -> releases quota
    const close_fn = linker.resolve("wasi:sockets/tcp", "close").?.func;
    const cls = try vm.invokeFunction(allocator, &store, close_fn, &.{.{ .i32 = res1[0].i32 }});
    defer allocator.free(cls);
    try std.testing.expectEqual(@as(u64, 0), tq.active_sockets.load(.acquire));
}

test "WASI-Sockets: Automatic trap cleanup closes pending sockets and releases FDs" {
    if (comptime builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) return error.SkipZigTest;
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var tq = try zygos.TenantQuota.create(allocator, "trap-cleanup-tenant", .{
        .max_sockets = 4,
        .max_wasi_fds = 4,
    });
    defer tq.unref();

    // Part A: Preview2Context owned by Store cleaned via emergencyCleanupWasi on guest trap
    var server = try zygos.wasi.Http2LoopbackServer.start(allocator);
    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(srv: *zygos.wasi.Http2LoopbackServer) void {
            srv.serveHttp11Once("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK") catch {};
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
    const mem_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store.mems.append(allocator, mem_inst);
    try preview2.Preview2Context.writeGuestMemory(&store, 32, 10, "127.0.0.1\x00");

    const heap_p2 = try allocator.create(preview2.Preview2Context);
    heap_p2.* = preview2.Preview2Context.init(allocator, &el, &fw);
    heap_p2.setTenantQuota(tq);
    store.wasi_ctx = heap_p2;
    store.wasi_ctx_owned = true;
    store.wasi_version = 2;

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();
    try heap_p2.registerImports(&store, &linker);

    const connect_fn = linker.resolve("wasi:sockets/tcp", "connect").?.func;
    const c_res = try vm.invokeFunction(allocator, &store, connect_fn, &.{ .{ .i32 = 32 }, .{ .i32 = @intCast(server.port) } });
    defer allocator.free(c_res);
    try std.testing.expect(c_res[0].i32 > 0);
    try std.testing.expectEqual(@as(u64, 1), tq.active_sockets.load(.acquire));

    vm.setActiveStore(&store);
    defer vm.setActiveStore(null);
    zygos.traps.emergencyCleanupWasi();
    try std.testing.expect(store.wasi_ctx == null);
    try std.testing.expectEqual(@as(u64, 0), tq.active_sockets.load(.acquire));

    // Part B: WasiContext P1 owned socket and FD cleanup on trap via WasiFd.close / cleanupPendingResources
    var reactor = try zygos.wasi_io_uring.WasiIoUringReactor.init(allocator);
    defer reactor.deinit();
    const pair = try reactor.createSocketPair();
    zygos.wasi.p1_types.closeSocketHandle(pair[1]);

    var p1_ctx = try zygos.wasi.WasiContext.init(allocator);
    defer p1_ctx.deinit();
    p1_ctx.tenant_quota = tq;
    _ = try p1_ctx.addOwnedSocket("127.0.0.1", 9000, pair[0]);
    try std.testing.expectEqual(@as(u64, 1), tq.active_sockets.load(.acquire));

    try std.testing.expect(tq.reserveWasiFd());
    try p1_ctx.fds.append(allocator, .{
        .kind = .file,
        .allocator = allocator,
        .tenant_quota = tq,
    });
    try std.testing.expectEqual(@as(u64, 1), tq.active_wasi_fds.load(.acquire));

    p1_ctx.cleanupPendingResources();
    try std.testing.expectEqual(@as(u64, 0), tq.active_sockets.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), tq.active_wasi_fds.load(.acquire));

    // Part C: Real invokeFunction trap (UnreachableInstruction) triggers automatic WASI cleanup
    const real_trap_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00, 0x07, 0x08, 0x01, 0x04, 't',  'r',
        'a',  'p',  0x00, 0x00,
        0x0A, 0x05, 0x01, 0x03, 0x00, 0x00, 0x0B, // unreachable; end
    };
    var trap_mod = try zygos.parseAndValidate(allocator, &real_trap_wasm);
    defer trap_mod.deinit();

    var trap_store = vm.Store.init(allocator);
    defer trap_store.deinit();
    var trap_ctx = try zygos.wasi.WasiContext.init(allocator);
    defer trap_ctx.deinit();
    trap_ctx.tenant_quota = tq;
    trap_store.wasi_ctx = &trap_ctx;

    const pair2 = try reactor.createSocketPair();
    zygos.wasi.p1_types.closeSocketHandle(pair2[1]);
    _ = try trap_ctx.addOwnedSocket("127.0.0.1", 9001, pair2[0]);
    try std.testing.expectEqual(@as(u64, 1), tq.active_sockets.load(.acquire));

    var trap_linker = vm.Linker.init(allocator);
    defer trap_linker.deinit();
    const trap_inst = try vm.instantiate(allocator, &trap_store, &trap_mod, &trap_linker);
    defer trap_inst.deinit();

    try std.testing.expectError(error.UnreachableInstruction, trap_inst.invokeFunctionName(allocator, &trap_store, "trap", &.{}));
    try std.testing.expectEqual(@as(u64, 0), tq.active_sockets.load(.acquire));
}

fn resolveLoopbackBoundPort(fd: std.posix.socket_t) !u16 {
    const sockaddr_in = extern struct {
        sin_family: u16,
        sin_port: u16,
        sin_addr: u32,
        sin_zero: [8]u8 = @splat(0),
    };
    var sa: sockaddr_in = undefined;
    if (comptime builtin.os.tag == .windows) {
        const ws2 = struct {
            pub extern "ws2_32" fn getsockname(s: std.posix.socket_t, name: *sockaddr_in, namelen: *c_int) callconv(.winapi) c_int;
        };
        var len: c_int = @sizeOf(sockaddr_in);
        if (ws2.getsockname(fd, &sa, &len) != 0) return error.GetSockNameFailed;
    } else {
        var len: std.posix.socklen_t = @sizeOf(sockaddr_in);
        if (std.c.getsockname(fd, @ptrCast(&sa), &len) != 0) return error.GetSockNameFailed;
    }
    return std.mem.bigToNative(u16, sa.sin_port);
}

test "WASI-Sockets: Real concurrent loopback HTTP server via ZYGOS AsyncSocket" {
    if (comptime builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) return error.SkipZigTest;
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const total_requests: usize = 6;

    const listener = try async_net.AsyncSocket.init(allocator, .tcp);
    defer listener.deinit();
    try listener.bind("127.0.0.1", 0);
    try listener.listen(16);
    try listener.setBlocking(true);
    const port = try resolveLoopbackBoundPort(listener.fd);
    try std.testing.expect(port != 0);

    const ServerState = struct {
        listener: *async_net.AsyncSocket,
        alloc: std.mem.Allocator,
        served: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
        err_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

        fn handleConn(alloc: std.mem.Allocator, client: *async_net.AsyncSocket, srv: *@This()) void {
            defer client.deinit();
            client.setBlocking(true) catch {};

            var req_buf: [2048]u8 = undefined;
            var total_read: usize = 0;
            while (total_read < req_buf.len) {
                const n = client.read(req_buf[total_read..]) catch {
                    _ = srv.err_count.fetchAdd(1, .monotonic);
                    return;
                };
                if (n == 0) break;
                total_read += n;
                if (std.mem.indexOf(u8, req_buf[0..total_read], "\r\n\r\n") != null) break;
            }

            const req_id = srv.served.fetchAdd(1, .acq_rel) + 1;
            var body_buf: [64]u8 = undefined;
            const body = std.fmt.bufPrint(&body_buf, "zygos-http-ok-{d}", .{req_id}) catch "zygos-http-ok";
            var resp_buf: [256]u8 = undefined;
            const resp = std.fmt.bufPrint(
                &resp_buf,
                "HTTP/1.1 200 OK\r\nServer: zygos-async-socket\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ body.len, body },
            ) catch return;

            var sent: usize = 0;
            while (sent < resp.len) {
                const w = client.write(resp[sent..]) catch {
                    _ = srv.err_count.fetchAdd(1, .monotonic);
                    return;
                };
                if (w == 0) break;
                sent += w;
            }
            _ = alloc;
        }

        fn acceptLoop(srv: *@This(), count: usize) void {
            var workers: [total_requests]?std.Thread = @splat(null);
            for (0..count) |i| {
                _ = srv.listener.waitIoReady(true, 3000) catch false;
                const client = (srv.listener.accept() catch null) orelse {
                    _ = srv.err_count.fetchAdd(1, .monotonic);
                    continue;
                };
                workers[i] = std.Thread.spawn(.{}, handleConn, .{ srv.alloc, client, srv }) catch {
                    handleConn(srv.alloc, client, srv);
                    continue;
                };
            }
            for (workers) |w_opt| {
                if (w_opt) |w| w.join();
            }
        }
    };

    var srv_state = ServerState{ .listener = listener, .alloc = allocator };
    const accept_thread = try std.Thread.spawn(.{}, ServerState.acceptLoop, .{ &srv_state, total_requests });

    const ClientWorker = struct {
        alloc: std.mem.Allocator,
        port: u16,
        idx: usize,
        ok: bool = false,

        fn run(self: *@This()) void {
            var http = zygos.wasi.WasiHttpEngine.init(self.alloc);
            defer http.deinit();

            var url_buf: [64]u8 = undefined;
            const url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/req/{d}", .{ self.port, self.idx }) catch return;
            const req_id = http.handleOutgoingRequestAsync(.get, url, &.{}, "", .{
                .enable_tls_13 = false,
                .enable_http3 = false,
            }) catch return;
            defer http.deleteResponse(req_id);

            const resp = http.responses.get(req_id) orelse return;
            if (resp.status_code != 200) return;

            var body_buf: [128]u8 = undefined;
            const n = http.readResponseBodyStream(req_id, &body_buf) catch return;
            if (std.mem.startsWith(u8, body_buf[0..n], "zygos-http-ok-")) {
                self.ok = true;
            }
        }
    };

    var clients: [total_requests]ClientWorker = undefined;
    var client_threads: [total_requests]std.Thread = undefined;
    for (0..total_requests) |i| {
        clients[i] = .{ .alloc = allocator, .port = port, .idx = i };
        client_threads[i] = try std.Thread.spawn(.{}, ClientWorker.run, .{&clients[i]});
    }
    for (client_threads) |t| t.join();
    accept_thread.join();

    try std.testing.expectEqual(@as(usize, 0), srv_state.err_count.load(.acquire));
    try std.testing.expectEqual(total_requests, srv_state.served.load(.acquire));
    for (clients) |c| {
        try std.testing.expect(c.ok);
    }
}

test "WASI-Net: .wasm Guest Module HTTP Request Against Real Loopback Server" {
    if (comptime builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) return error.SkipZigTest;
    if (comptime !zygos.has_native_jit) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var srv = try zygos.wasi.Http2LoopbackServer.start(allocator);
    var srv_closed = false;
    defer if (!srv_closed) srv.deinit();

    // Wasm guest imports env.http_get(port: i32, dst_ptr: i32) -> i32 status code and returns status
    const wasm_guest = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0C, 0x02, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x60, 0x01, 0x7F, 0x01, 0x7F, 0x02, 0x10,
        0x01, 0x03, 'e',  'n',  'v',  0x08, 'h',  't',
        't',  'p',  '_',  'g',  'e',  't',  0x00, 0x00,
        0x03, 0x02, 0x01, 0x01, 0x05, 0x03, 0x01, 0x00,
        0x01, 0x07, 0x08, 0x01, 0x04, 't',  'e',  's',
        't',  0x00, 0x01, 0x0A, 0x0A, 0x01, 0x08, 0x00,
        0x20, 0x00, 0x41, 0x20, 0x10, 0x00, 0x0B,
    };

    var dec = zygos.Decoder.init(&wasm_guest);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.vm.Linker.init(allocator);
    defer linker.deinit();

    const HostHttp = struct {
        fn httpGet(
            userdata: ?*anyopaque,
            alloc: std.mem.Allocator,
            st: *zygos.vm.Store,
            args: []const zygos.types.Value,
            results: []zygos.types.Value,
        ) zygos.errors.WasmError!void {
            _ = userdata;
            const port: u16 = @intCast(args[0].i32);
            const dst: usize = @intCast(args[1].i32);
            var http = zygos.wasi.WasiHttpEngine.init(alloc);
            defer http.deinit();
            var url_buf: [64]u8 = undefined;
            const url = std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/guest", .{port}) catch return error.RuntimePanic;
            const req_id = http.handleOutgoingRequestAsync(.get, url, &.{}, "", .{ .enable_tls_13 = false, .enable_http3 = false }) catch return error.RuntimePanic;
            defer http.deleteResponse(req_id);
            const resp = http.responses.get(req_id) orelse return error.RuntimePanic;
            var body_buf: [64]u8 = undefined;
            const n = http.readResponseBodyStream(req_id, &body_buf) catch return error.RuntimePanic;
            if (st.mems.items.len > 0 and dst + n <= st.mems.items[0].data.len) {
                @memcpy(st.mems.items[0].data[dst..][0..n], body_buf[0..n]);
            }
            results[0] = .{ .i32 = @intCast(resp.status_code) };
        }
    };

    const ft = zygos.types.FuncType{
        .params = &[_]zygos.types.ValType{ .i32, .i32 },
        .results = &[_]zygos.types.ValType{.i32},
    };
    const fn_addr = try zygos.vm.createHostFunction(allocator, &store, ft, HostHttp.httpGet, null);
    try linker.define("env", "http_get", .{ .func = fn_addr });

    var inst = try zygos.vm.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *zygos.wasi.Http2LoopbackServer) void {
            s.serveHttp11Once("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nPONG") catch {};
        }
    }.run, .{&srv});
    defer {
        if (!srv_closed) {
            srv.deinit();
            srv_closed = true;
        }
        srv_thread.join();
    }

    const res = try inst.invokeFunctionName(allocator, &store, "test", &.{.{ .i32 = @intCast(srv.port) }});
    defer allocator.free(res);
    try std.testing.expectEqual(@as(i32, 200), res[0].i32);
    try std.testing.expectEqualStrings("PONG", store.mems.items[0].data[32..36]);
}

test "WASI-Sockets: Http2LoopbackServer teardown unblocks accept when no client connects" {
    if (comptime builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var server = try zygos.wasi.Http2LoopbackServer.start(allocator);
    var entered = std.atomic.Value(bool).init(false);

    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(srv: *zygos.wasi.Http2LoopbackServer, flag: *std.atomic.Value(bool)) void {
            flag.store(true, .release);
            srv.serveHttp11Once("HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK") catch {};
        }
    }.run, .{ &server, &entered });
    defer {
        server.deinit();
        srv_thread.join();
    }

    while (!entered.load(.acquire)) std.atomic.spinLoopHint();
    if (comptime builtin.os.tag == .windows) {
        const k32 = struct {
            extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
        };
        k32.Sleep(25);
    } else if (comptime builtin.link_libc) {
        const req: std.c.timespec = .{ .sec = 0, .nsec = 25 * std.time.ns_per_ms };
        _ = std.c.nanosleep(&req, null);
    }
}
