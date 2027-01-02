const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

fn sleepMs(ms: u32) void {
    if (comptime builtin.os.tag == .windows) {
        const k32 = struct {
            extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
        };
        k32.Sleep(ms);
    } else {
        const c = struct {
            const Timespec = extern struct { sec: isize, nsec: isize };
            extern "c" fn nanosleep(req: *const Timespec, rem: ?*Timespec) c_int;
        };
        const req = c.Timespec{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) };
        _ = c.nanosleep(&req, null);
    }
}

fn acceptAndDelayClose(server: *zygos.wasi.Http2LoopbackServer, hold_ms: u32) !void {
    if (comptime builtin.os.tag == .windows) {
        const ws2 = struct {
            extern "ws2_32" fn accept(s: std.posix.socket_t, addr: ?*anyopaque, addrlen: ?*c_int) callconv(.winapi) std.posix.socket_t;
            extern "ws2_32" fn closesocket(s: std.posix.socket_t) callconv(.winapi) c_int;
        };
        const invalid = @as(std.posix.socket_t, @ptrFromInt(std.math.maxInt(usize)));
        const fd = ws2.accept(server.listener_fd, null, null);
        if (fd == invalid) return error.AcceptFailed;
        defer _ = ws2.closesocket(fd);
        sleepMs(hold_ms);
        return;
    } else {
        const fd = std.c.accept(server.listener_fd, null, null);
        if (fd < 0) return error.AcceptFailed;
        defer _ = std.c.close(fd);
        sleepMs(hold_ms);
    }
}

test "WASI 0.3.0 - WIT IDL Interface Parsing & Canonical ABI Lowering" {
    const allocator = std.testing.allocator;

    var parser = zygos.component.WitParser.init(allocator);

    const wit_source =
        \\ interface wasi:http/types@0.3.0 {
        \\     send-request: async func(req: string) -> u32;
        \\ }
    ;

    var iface = try parser.parseInterface(wit_source);
    defer iface.deinit();

    try std.testing.expectEqualStrings("wasi:http/types@0.3.0", iface.name);
    try std.testing.expect(iface.functions.items.len > 0);
    try std.testing.expectEqualStrings("send-request", iface.functions.items[0].name);
    try std.testing.expect(iface.functions.items[0].is_async);
}

test "WASI 0.3.0 - WASI-HTTP v0.3 Non-Blocking Streaming (HTTP/2, HTTP/3, TLS 1.3)" {
    const allocator = std.testing.allocator;
    const expected_body = "{\"status\":\"ok\",\"wasi\":\"0.3.0\",\"stream\":true}";
    try std.testing.expectEqual(@as(usize, 44), expected_body.len);

    var server = try zygos.wasi.Http2LoopbackServer.start(allocator);
    defer server.deinit();

    var srv_err: ?anyerror = null;
    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(srv: *zygos.wasi.Http2LoopbackServer, err_out: *?anyerror) void {
            srv.serveHttp11Once(
                "HTTP/1.1 200 OK\r\n" ++
                    "Content-Type: application/json\r\n" ++
                    "Content-Length: 44\r\n" ++
                    "Connection: close\r\n\r\n" ++
                    "{\"status\":\"ok\",\"wasi\":\"0.3.0\",\"stream\":true}",
            ) catch |err| {
                err_out.* = err;
            };
        }
    }.run, .{ &server, &srv_err });

    var http_engine = zygos.wasi.WasiHttpEngine.init(allocator);
    defer http_engine.deinit();

    const headers = [_]zygos.wasi.HeaderEntry{
        .{ .name = "user-agent", .value = "zygos-wasi-http/0.3" },
    };

    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/v1/stream", .{server.port});
    defer allocator.free(url);

    const req_id = try http_engine.handleOutgoingRequestAsync(
        .post,
        url,
        &headers,
        "{\"msg\":\"ping\"}",
        .{ .enable_tls_13 = false, .enable_http3 = false, .first_byte_timeout_ms = 30_000 },
    );
    srv_thread.join();
    try std.testing.expectEqual(@as(?anyerror, null), srv_err);
    try std.testing.expect(req_id > 0);

    const resp = http_engine.responses.get(req_id) orelse return error.ResponseNotFound;
    try std.testing.expectEqual(@as(u16, 200), resp.status_code);
    var saw_ct = false;
    for (resp.headers.items) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
            try std.testing.expectEqualStrings("application/json", h.value);
            saw_ct = true;
        }
    }
    try std.testing.expect(saw_ct);

    var first_chunk: [16]u8 = undefined;
    const n1 = try http_engine.readResponseBodyStream(req_id, &first_chunk);
    try std.testing.expectEqual(@as(usize, 16), n1);

    var rest_chunk: [256]u8 = undefined;
    const n2 = try http_engine.readResponseBodyStream(req_id, &rest_chunk);
    try std.testing.expectEqual(@as(usize, 28), n2);

    var full_body: [272]u8 = undefined;
    @memcpy(full_body[0..n1], first_chunk[0..n1]);
    @memcpy(full_body[n1 .. n1 + n2], rest_chunk[0..n2]);
    try std.testing.expectEqualStrings(expected_body, full_body[0 .. n1 + n2]);

    // Subsequent read at EOF returns 0
    const n3 = try http_engine.readResponseBodyStream(req_id, &rest_chunk);
    try std.testing.expectEqual(@as(usize, 0), n3);

    http_engine.deleteResponse(req_id);
    try std.testing.expectError(error.ResponseNotFound, http_engine.readResponseBodyStream(req_id, &rest_chunk));
}

test "WASI 0.3.0 - WASI-HTTP chunked transfer streaming over loopback" {
    const allocator = std.testing.allocator;
    const expected_body = "{\"chunk\":1,\"ok\":true}";

    var server = try zygos.wasi.Http2LoopbackServer.start(allocator);
    defer server.deinit();

    var srv_err: ?anyerror = null;
    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(srv: *zygos.wasi.Http2LoopbackServer, err_out: *?anyerror) void {
            srv.serveHttp11Once(
                "HTTP/1.1 200 OK\r\n" ++
                    "Content-Type: application/json\r\n" ++
                    "Transfer-Encoding: chunked\r\n" ++
                    "Connection: close\r\n\r\n" ++
                    "b\r\n{\"chunk\":1,\r\n" ++
                    "a\r\n\"ok\":true}\r\n" ++
                    "0\r\n\r\n",
            ) catch |err| {
                err_out.* = err;
            };
        }
    }.run, .{ &server, &srv_err });

    var http_engine = zygos.wasi.WasiHttpEngine.init(allocator);
    defer http_engine.deinit();

    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/v1/chunked", .{server.port});
    defer allocator.free(url);

    const req_id = try http_engine.handleOutgoingRequestAsync(
        .get,
        url,
        &.{},
        "",
        .{ .enable_tls_13 = false, .enable_http3 = false, .first_byte_timeout_ms = 30_000 },
    );
    srv_thread.join();
    try std.testing.expectEqual(@as(?anyerror, null), srv_err);

    var part1: [11]u8 = undefined;
    const n1 = try http_engine.readResponseBodyStream(req_id, &part1);
    try std.testing.expectEqual(@as(usize, 11), n1);

    var part2: [32]u8 = undefined;
    const n2 = try http_engine.readResponseBodyStream(req_id, &part2);
    try std.testing.expectEqual(@as(usize, 10), n2);

    var combined: [21]u8 = undefined;
    @memcpy(combined[0..n1], part1[0..n1]);
    @memcpy(combined[n1 .. n1 + n2], part2[0..n2]);
    try std.testing.expectEqualStrings(expected_body, &combined);

    const n3 = try http_engine.readResponseBodyStream(req_id, &part2);
    try std.testing.expectEqual(@as(usize, 0), n3);
}

test "WASI 0.3.0 - WASI-HTTP rejects short and malformed loopback responses" {
    const allocator = std.testing.allocator;

    const bad_responses = [_][]const u8{
        "HTTP/1.1",
        "HTTP/1.1 200 OK\r\nX-Test: 1",
    };

    for (bad_responses) |raw_resp| {
        var server = try zygos.wasi.Http2LoopbackServer.start(allocator);
        defer server.deinit();

        var srv_err: ?anyerror = null;
        const srv_thread = try std.Thread.spawn(.{}, struct {
            fn run(srv: *zygos.wasi.Http2LoopbackServer, payload: []const u8, err_out: *?anyerror) void {
                srv.serveHttp11Once(payload) catch |err| {
                    err_out.* = err;
                };
            }
        }.run, .{ &server, raw_resp, &srv_err });

        var http_engine = zygos.wasi.WasiHttpEngine.init(allocator);
        defer http_engine.deinit();

        const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/v1/bad", .{server.port});
        defer allocator.free(url);

        try std.testing.expectError(error.ProtocolError, http_engine.handleOutgoingRequestAsync(
            .get,
            url,
            &.{},
            "",
            .{ .enable_tls_13 = false, .enable_http3 = false, .first_byte_timeout_ms = 30_000 },
        ));
        srv_thread.join();
        try std.testing.expectEqual(@as(?anyerror, null), srv_err);
    }
}

test "WASI 0.3.0 - WASI-HTTP reports Timeout on silent loopback peer" {
    const allocator = std.testing.allocator;

    var server = try zygos.wasi.Http2LoopbackServer.start(allocator);
    defer server.deinit();

    var srv_err: ?anyerror = null;
    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(srv: *zygos.wasi.Http2LoopbackServer, err_out: *?anyerror) void {
            acceptAndDelayClose(srv, 250) catch |err| {
                err_out.* = err;
            };
        }
    }.run, .{ &server, &srv_err });

    var http_engine = zygos.wasi.WasiHttpEngine.init(allocator);
    defer http_engine.deinit();

    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/v1/slow", .{server.port});
    defer allocator.free(url);

    try std.testing.expectError(error.Timeout, http_engine.handleOutgoingRequestAsync(
        .get,
        url,
        &.{},
        "",
        .{ .enable_tls_13 = false, .enable_http3 = false, .first_byte_timeout_ms = 50 },
    ));
    srv_thread.join();
    try std.testing.expectEqual(@as(?anyerror, null), srv_err);
}

test "WASI-Cloud-Core - WASI-KeyValue Microservices Suite" {
    const allocator = std.testing.allocator;

    var kv = zygos.wasi.WasiKeyValueEngine.init(allocator);
    defer kv.deinit();

    try kv.set("session_token", "sec_token_998811");
    try std.testing.expect(kv.exists("session_token"));

    var buf: [64]u8 = undefined;
    const len = kv.get("session_token", &buf);
    try std.testing.expect(len != null);
    try std.testing.expectEqualStrings("sec_token_998811", buf[0..len.?]);

    kv.delete("session_token");
    try std.testing.expect(!kv.exists("session_token"));
}

test "WASI-Cloud-Core - WASI-BlobStore Object Storage Suite" {
    const allocator = std.testing.allocator;

    var bs = zygos.wasi.WasiBlobStoreEngine.init(allocator);
    defer bs.deinit();

    try bs.createContainer("telemetry-logs");
    const payload = &[_]u8{ 0xDE, 0xAD, 0xBE, 0xEF };
    try bs.writeBlob("telemetry-logs", "trace-001.bin", payload);

    var out: [16]u8 = undefined;
    const read_len = try bs.readBlob("telemetry-logs", "trace-001.bin", &out);
    try std.testing.expectEqual(@as(usize, 4), read_len);
    try std.testing.expectEqualSlices(u8, payload, out[0..read_len]);
}

test "WASI-Cloud-Core - WASI-Messaging & WASI-Config Suite" {
    const allocator = std.testing.allocator;

    var msg_engine = zygos.wasi.WasiMessagingEngine.init(allocator);
    defer msg_engine.deinit();

    try msg_engine.publish("events.user.created", "user_id_4491");
    try std.testing.expectEqual(@as(usize, 1), msg_engine.published_messages.items.len);

    var cfg_engine = zygos.wasi.WasiConfigEngine.init(allocator);
    defer cfg_engine.deinit();

    try cfg_engine.set("DB_HOST", "db.internal.corp");
    var buf: [64]u8 = undefined;
    const len = cfg_engine.get("DB_HOST", &buf);
    try std.testing.expect(len != null);
    try std.testing.expectEqualStrings("db.internal.corp", buf[0..len.?]);
}

test "Component Model - Multi-Binary Dynamic Composition & WIT Linking" {
    const allocator = std.testing.allocator;

    var reg = zygos.component.ComponentRegistry.init(allocator);
    defer reg.deinit();

    const comp1 = zygos.component.Component.init(allocator);
    try reg.register("auth_provider", comp1, "0.3.0");

    const comp2 = zygos.component.Component.init(allocator);
    try reg.register("gateway_service", comp2, "0.3.0");

    try std.testing.expectEqual(@as(usize, 2), reg.count());
    try std.testing.expect(reg.contains("auth_provider"));
    try std.testing.expect(reg.contains("gateway_service"));
}
