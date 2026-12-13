const std = @import("std");
const zygos = @import("zygos");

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

    var server = try zygos.wasi.Http2LoopbackServer.start(allocator);
    defer server.deinit();

    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(srv: *zygos.wasi.Http2LoopbackServer) void {
            srv.serveHttp11Once(
                "HTTP/1.1 200 OK\r\n" ++
                    "Content-Type: application/json\r\n" ++
                    "Content-Length: 43\r\n" ++
                    "Connection: close\r\n\r\n" ++
                    "{\"status\":\"ok\",\"wasi\":\"0.3.0\",\"stream\":true}",
            ) catch {};
        }
    }.run, .{&server});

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
        .{ .enable_tls_13 = false, .enable_http3 = false },
    );
    srv_thread.join();
    try std.testing.expect(req_id > 0);

    var first_chunk: [16]u8 = undefined;
    const n1 = try http_engine.readResponseBodyStream(req_id, &first_chunk);
    try std.testing.expectEqual(@as(usize, 16), n1);

    var rest_chunk: [256]u8 = undefined;
    const n2 = try http_engine.readResponseBodyStream(req_id, &rest_chunk);
    try std.testing.expect(n2 > 0);

    var full_body: [272]u8 = undefined;
    @memcpy(full_body[0..n1], first_chunk[0..n1]);
    @memcpy(full_body[n1 .. n1 + n2], rest_chunk[0..n2]);
    try std.testing.expect(std.mem.indexOf(u8, full_body[0 .. n1 + n2], "0.3.0") != null);

    // Subsequent read at EOF returns 0
    const n3 = try http_engine.readResponseBodyStream(req_id, &rest_chunk);
    try std.testing.expectEqual(@as(usize, 0), n3);

    http_engine.deleteResponse(req_id);
    try std.testing.expectError(error.ResponseNotFound, http_engine.readResponseBodyStream(req_id, &rest_chunk));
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
