const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const MockHttpServer = struct {
    listener: if (builtin.os.tag == .windows) std.posix.socket_t else std.posix.fd_t,
    port: u16,

    const ws2_32 = if (builtin.os.tag == .windows) struct {
        const AF_INET: c_int = 2;
        const SOCK_STREAM: c_int = 1;
        const IPPROTO_TCP: c_int = 6;
        const sockaddr_in = extern struct {
            sin_family: u16,
            sin_port: u16,
            sin_addr: u32,
            sin_zero: [8]u8 = @splat(0),
        };
        const WSADATA = extern struct {
            wVersion: u16,
            wHighVersion: u16,
            szDescription: [257]u8,
            szSystemStatus: [129]u8,
            iMaxSockets: u16,
            iMaxUdpDg: u16,
            lpVendorInfo: ?*u8,
        };
        extern "ws2_32" fn WSAStartup(wVersionRequired: u16, lpWSAData: *WSADATA) c_int;
        extern "ws2_32" fn socket(af: c_int, type_: c_int, protocol: c_int) std.posix.socket_t;
        extern "ws2_32" fn bind(s: std.posix.socket_t, name: *const sockaddr_in, namelen: c_int) c_int;
        extern "ws2_32" fn listen(s: std.posix.socket_t, backlog: c_int) c_int;
        extern "ws2_32" fn getsockname(s: std.posix.socket_t, name: *sockaddr_in, namelen: *c_int) c_int;
        extern "ws2_32" fn accept(s: std.posix.socket_t, addr: ?*sockaddr_in, addrlen: ?*c_int) std.posix.socket_t;
        extern "ws2_32" fn recv(s: std.posix.socket_t, buf: [*]u8, len: c_int, flags: c_int) c_int;
        extern "ws2_32" fn send(s: std.posix.socket_t, buf: [*]const u8, len: c_int, flags: c_int) c_int;
        extern "ws2_32" fn shutdown(s: std.posix.socket_t, how: c_int) c_int;
        extern "ws2_32" fn closesocket(s: std.posix.socket_t) c_int;
    } else struct {};

    pub fn start() !MockHttpServer {
        if (comptime builtin.os.tag == .windows) {
            var data: ws2_32.WSADATA = undefined;
            _ = ws2_32.WSAStartup(0x0202, &data);

            const INVALID_SOCKET = @as(std.posix.socket_t, @ptrFromInt(std.math.maxInt(usize)));
            const s = ws2_32.socket(ws2_32.AF_INET, ws2_32.SOCK_STREAM, ws2_32.IPPROTO_TCP);
            if (s == INVALID_SOCKET) return error.SocketCreationFailed;
            errdefer _ = ws2_32.closesocket(s);

            var addr = ws2_32.sockaddr_in{
                .sin_family = @intCast(ws2_32.AF_INET),
                .sin_port = 0,
                .sin_addr = 0x0100007F, // 127.0.0.1
            };
            if (ws2_32.bind(s, &addr, @sizeOf(ws2_32.sockaddr_in)) != 0) return error.BindFailed;
            if (ws2_32.listen(s, 5) != 0) return error.ListenFailed;

            var namelen: c_int = @sizeOf(ws2_32.sockaddr_in);
            if (ws2_32.getsockname(s, &addr, &namelen) != 0) return error.GetNameFailed;
            const bound_port = std.mem.bigToNative(u16, addr.sin_port);

            return .{ .listener = s, .port = bound_port };
        } else {
            const s = std.c.socket(2, 1, 6);
            if (s < 0) return error.SocketCreationFailed;
            errdefer _ = std.c.close(s);

            const sockaddr_in = extern struct {
                sin_family: u16,
                sin_port: u16,
                sin_addr: u32,
                sin_zero: [8]u8 = @splat(0),
            };
            var addr = sockaddr_in{
                .sin_family = 2,
                .sin_port = 0,
                .sin_addr = 0x0100007F,
            };
            if (std.c.bind(s, @ptrCast(&addr), @sizeOf(sockaddr_in)) != 0) return error.BindFailed;
            if (std.c.listen(s, 5) != 0) return error.ListenFailed;

            var addr_len: u32 = @sizeOf(sockaddr_in);
            if (std.c.getsockname(s, @ptrCast(&addr), &addr_len) != 0) return error.GetNameFailed;
            const bound_port = std.mem.bigToNative(u16, addr.sin_port);

            return .{ .listener = s, .port = bound_port };
        }
    }

    pub fn acceptAndRespond(self: *MockHttpServer, response: []const u8) !void {
        if (comptime builtin.os.tag == .windows) {
            const client = ws2_32.accept(self.listener, null, null);
            defer _ = ws2_32.closesocket(client);

            var buf: [2048]u8 = undefined;
            _ = ws2_32.recv(client, &buf, @intCast(buf.len), 0);
            _ = ws2_32.send(client, response.ptr, @intCast(response.len), 0);
            _ = ws2_32.shutdown(client, 1); // SD_SEND
            _ = ws2_32.recv(client, &buf, @intCast(buf.len), 0);
        } else {
            const client = std.c.accept(self.listener, null, null);
            if (client < 0) return error.AcceptFailed;
            defer _ = std.c.close(client);

            var buf: [2048]u8 = undefined;
            _ = std.c.read(client, &buf, buf.len);
            _ = std.c.write(client, response.ptr, response.len);
            _ = std.c.shutdown(client, 1);
            _ = std.c.read(client, &buf, buf.len);
        }
    }

    pub fn stop(self: *MockHttpServer) void {
        if (comptime builtin.os.tag == .windows) {
            _ = ws2_32.closesocket(self.listener);
        } else {
            _ = std.c.close(self.listener);
        }
    }
};

test "WASI-HTTP - Real Loopback HTTP/1.1 Server with GET Request and Response Headers" {
    const allocator = std.testing.allocator;

    var server = try MockHttpServer.start();
    defer server.stop();

    const server_thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *MockHttpServer) void {
            const resp = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nX-Custom-Header: ZygosVerified\r\nContent-Length: 19\r\n\r\nHello Zygos Network";
            s.acceptAndRespond(resp) catch {};
        }
    }.run, .{&server});

    var http_engine = zygos.wasi.WasiHttpEngine.init(allocator);
    defer http_engine.deinit();

    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/api/test", .{server.port});
    defer allocator.free(url);

    const headers = [_]zygos.wasi.HeaderEntry{
        .{ .name = "Accept", .value = "text/plain" },
    };

    const req_id = try http_engine.handleOutgoingRequestAsync(
        .get,
        url,
        &headers,
        "",
        .{},
    );
    try std.testing.expect(req_id > 0);

    server_thread.join();

    var body_buf: [256]u8 = undefined;
    const n = try http_engine.readResponseBodyStream(req_id, &body_buf);
    try std.testing.expectEqualStrings("Hello Zygos Network", body_buf[0..n]);

    const res = http_engine.responses.get(req_id).?;
    try std.testing.expectEqual(@as(u16, 200), res.status_code);

    var found_custom = false;
    for (res.headers.items) |h| {
        if (std.mem.eql(u8, h.name, "X-Custom-Header")) {
            try std.testing.expectEqualStrings("ZygosVerified", h.value);
            found_custom = true;
        }
    }
    try std.testing.expect(found_custom);

    http_engine.deleteResponse(req_id);
}

test "WASI-HTTP - Real Loopback HTTP/1.1 POST Request with Payload Streaming" {
    const allocator = std.testing.allocator;

    var server = try MockHttpServer.start();
    defer server.stop();

    const server_thread = try std.Thread.spawn(.{}, struct {
        fn run(s: *MockHttpServer) void {
            const resp = "HTTP/1.1 201 Created\r\nContent-Type: application/json\r\nContent-Length: 30\r\n\r\n{\"status\":\"created\",\"code\":42}";
            s.acceptAndRespond(resp) catch {};
        }
    }.run, .{&server});

    var http_engine = zygos.wasi.WasiHttpEngine.init(allocator);
    defer http_engine.deinit();

    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/items", .{server.port});
    defer allocator.free(url);

    const post_body = "{\"item\":\"tensor_accelerator\"}";
    const req_id = try http_engine.handleOutgoingRequestAsync(
        .post,
        url,
        &.{},
        post_body,
        .{},
    );
    try std.testing.expect(req_id > 0);

    server_thread.join();

    var body_buf: [256]u8 = undefined;
    const n = try http_engine.readResponseBodyStream(req_id, &body_buf);
    try std.testing.expectEqualStrings("{\"status\":\"created\",\"code\":42}", body_buf[0..n]);

    const res = http_engine.responses.get(req_id).?;
    try std.testing.expectEqual(@as(u16, 201), res.status_code);
}

test "WASI io_uring - SQ/CQ Ring Operations and Async Completion" {
    const allocator = std.testing.allocator;

    var reactor = try zygos.wasi_io_uring.WasiIoUringReactor.init(allocator);
    defer reactor.deinit();

    const fds = try reactor.createSocketPair();
    defer {
        if (comptime builtin.os.tag != .windows) {
            _ = std.c.close(fds[0]);
            _ = std.c.close(fds[1]);
        } else {
            const ws2_32 = struct {
                pub extern "ws2_32" fn closesocket(s: std.posix.socket_t) c_int;
            };
            _ = ws2_32.closesocket(@ptrFromInt(@as(usize, @intCast(fds[0]))));
            _ = ws2_32.closesocket(@ptrFromInt(@as(usize, @intCast(fds[1]))));
        }
    }

    const test_payload = "ZYGOS_IO_URING_ASYNC_BUFFER_PAYLOAD";

    // Submit send SQE
    try reactor.submitSqe(.{
        .opcode = zygos.wasi_io_uring.IORING_OP_SEND,
        .fd = fds[0],
        .addr_or_splice = @intCast(@intFromPtr(test_payload.ptr)),
        .len = @intCast(test_payload.len),
        .user_data = 101,
    });

    const submitted = try reactor.enterRing(1, 1);
    try std.testing.expectEqual(@as(u32, 1), submitted);

    const cqe1 = reactor.pollCompletion();
    try std.testing.expect(cqe1 != null);
    try std.testing.expectEqual(@as(u64, 101), cqe1.?.user_data);
    try std.testing.expectEqual(@as(i32, @intCast(test_payload.len)), cqe1.?.res);

    // Submit receive SQE
    var recv_buf: [64]u8 = undefined;
    try reactor.submitSqe(.{
        .opcode = zygos.wasi_io_uring.IORING_OP_RECV,
        .fd = fds[1],
        .addr_or_splice = @intCast(@intFromPtr(&recv_buf)),
        .len = @intCast(recv_buf.len),
        .user_data = 102,
    });

    const submitted2 = try reactor.enterRing(1, 1);
    try std.testing.expectEqual(@as(u32, 1), submitted2);

    const cqe2 = reactor.pollCompletion();
    try std.testing.expect(cqe2 != null);
    try std.testing.expectEqual(@as(u64, 102), cqe2.?.user_data);
    try std.testing.expectEqual(@as(i32, @intCast(test_payload.len)), cqe2.?.res);
    try std.testing.expectEqualStrings(test_payload, recv_buf[0..test_payload.len]);
}

test "WASI Runtime - Authentic Hardware Clocks and Real Socket Recv" {
    const allocator = std.testing.allocator;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    var wasi_ctx = try zygos.wasi.WasiContext.init(allocator);
    defer wasi_ctx.deinit();
    store.wasi_ctx = &wasi_ctx;

    // Allocate 1 page of memory for the store
    const mem_inst = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    const mem_addr = @as(u32, @intCast(store.mems.items.len));
    try store.mems.append(allocator, mem_inst);

    const mock_instance = try allocator.create(zygos.vm.Instance);
    defer {
        allocator.free(mock_instance.mem_addrs);
        allocator.destroy(mock_instance);
    }
    mock_instance.* = .{
        .store = &store,
        .module = undefined,
        .allocator = allocator,
        .mem_addrs = try allocator.dupe(u32, &.{mem_addr}),
    };
    store.active_instance = mock_instance;

    const mem = store.mems.items[mem_addr].data;

    // 1. Test CLOCK_REALTIME (clock_id = 0)
    var results: [1]zygos.types.Value = .{.{ .i32 = 0 }};
    const args_realtime = [_]zygos.types.Value{
        .{ .i32 = 0 }, // CLOCK_REALTIME
        .{ .i64 = 0 }, // precision
        .{ .i32 = 128 }, // time_ptr
    };

    try zygos.wasi.wasi_clock_time_get(null, allocator, &store, &args_realtime, &results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32); // success

    const realtime_ns = std.mem.readInt(u64, mem[128..136], .little);
    // Realtime UTC nanoseconds must be greater than 1.7 * 10^18 (approx Year 2023+)
    try std.testing.expect(realtime_ns > 1_700_000_000_000_000_000);

    // 2. Test CLOCK_MONOTONIC (clock_id = 1)
    const args_monotonic = [_]zygos.types.Value{
        .{ .i32 = 1 }, // CLOCK_MONOTONIC
        .{ .i64 = 0 }, // precision
        .{ .i32 = 136 }, // time_ptr
    };
    try zygos.wasi.wasi_clock_time_get(null, allocator, &store, &args_monotonic, &results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32);

    const monotonic_ns = std.mem.readInt(u64, mem[136..144], .little);
    try std.testing.expect(monotonic_ns > 0);

    // 3. Test wasi_sock_send and wasi_sock_recv with real socket
    var reactor = try zygos.wasi_io_uring.WasiIoUringReactor.init(allocator);
    defer reactor.deinit();

    const fds = try reactor.createSocketPair();
    defer {
        if (comptime builtin.os.tag != .windows) {
            _ = std.c.close(fds[0]);
            _ = std.c.close(fds[1]);
        } else {
            const ws2_32 = struct {
                pub extern "ws2_32" fn closesocket(s: std.posix.socket_t) c_int;
            };
            _ = ws2_32.closesocket(@ptrFromInt(@as(usize, @intCast(fds[0]))));
            _ = ws2_32.closesocket(@ptrFromInt(@as(usize, @intCast(fds[1]))));
        }
    }

    const sock_idx = try wasi_ctx.addSocket("127.0.0.1", 8080, fds[0]);

    // Send data into fds[1] via host
    const socket_msg = "REAL_WASI_NETWORK_SOCKET_PAYLOAD";
    _ = try reactor.submitZeroCopyIo(fds[1], socket_msg);

    // Prepare iov buffer in guest memory: iov at 256, target buffer at 512, nread at 1024
    std.mem.writeInt(u32, mem[256..260], 512, .little); // buf_ptr
    std.mem.writeInt(u32, mem[260..264], @intCast(socket_msg.len), .little); // buf_len

    const args_recv = [_]zygos.types.Value{
        .{ .i32 = @intCast(sock_idx) },
        .{ .i32 = 256 }, // iovs_ptr
        .{ .i32 = 1 }, // iovs_len
        .{ .i32 = 1024 }, // nread_ptr
    };

    try zygos.wasi.wasi_sock_recv(null, allocator, &store, &args_recv, &results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32);

    const nread = std.mem.readInt(u32, mem[1024..1028], .little);
    try std.testing.expectEqual(@as(u32, @intCast(socket_msg.len)), nread);
    try std.testing.expectEqualStrings(socket_msg, mem[512 .. 512 + nread]);

    // 4. Test wasi_sock_send allowlist enforcement
    const args_send = [_]zygos.types.Value{
        .{ .i32 = @intCast(sock_idx) },
        .{ .i32 = 256 }, // iovs_ptr
        .{ .i32 = 1 }, // iovs_len
        .{ .i32 = 1032 }, // nsent_ptr
    };

    // Case A: Disallowed IP returns perm (63)
    const allowed_ips_blocked = [_][]const u8{"192.168.1.1"};
    wasi_ctx.allowed_ips = &allowed_ips_blocked;
    try zygos.wasi.wasi_sock_send(null, allocator, &store, &args_send, &results);
    try std.testing.expectEqual(@as(i32, 63), results[0].i32);

    // Case B: Allowed IP succeeds (0)
    const allowed_ips_valid = [_][]const u8{"127.0.0.1"};
    wasi_ctx.allowed_ips = &allowed_ips_valid;
    try zygos.wasi.wasi_sock_send(null, allocator, &store, &args_send, &results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32);

    // Case C: Disallowed Port returns perm (63)
    const allowed_ports_blocked = [_]u16{9999};
    wasi_ctx.allowed_ports = &allowed_ports_blocked;
    try zygos.wasi.wasi_sock_send(null, allocator, &store, &args_send, &results);
    try std.testing.expectEqual(@as(i32, 63), results[0].i32);

    // Case D: Allowed Port succeeds (0)
    const allowed_ports_valid = [_]u16{8080};
    wasi_ctx.allowed_ports = &allowed_ports_valid;
    try zygos.wasi.wasi_sock_send(null, allocator, &store, &args_send, &results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32);

    // Reset allowlists
    wasi_ctx.allowed_ips = null;
    wasi_ctx.allowed_ports = null;
}
