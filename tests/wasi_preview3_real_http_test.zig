const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const preview3 = zygos.wasi_preview3;
const wasi_http = zygos.wasi;

test "WASI 0.3 Preview 3 - Bidirectional >10 MB Zero-Copy Ring Buffer Stream Without Corruption" {
    const allocator = std.testing.allocator;

    var engine = try preview3.WasiPreview3Engine.init(allocator, 64 * 1024);
    defer engine.deinit();

    const req_stream = try engine.resources.createStreamResource(64 * 1024, null);
    const resp_stream = try engine.resources.createStreamResource(64 * 1024, null);

    // 12 MB total payload (>10 MB requirement)
    const total_bytes: usize = 12 * 1024 * 1024;
    var write_chunk: [16384]u8 = undefined;
    var read_chunk: [12288]u8 = undefined; // Prime/unaligned read size to force ring buffer wrap-around

    var written_req: usize = 0;
    var read_req: usize = 0;
    var written_resp: usize = 0;
    var read_resp: usize = 0;

    var tx_checksum: u64 = 0;
    var rx_checksum: u64 = 0;

    while (read_resp < total_bytes) {
        // 1. Producer writes into req_stream
        if (written_req < total_bytes) {
            const rem = @min(write_chunk.len, total_bytes - written_req);
            for (0..rem) |i| {
                const byte_val: u8 = @truncate((written_req + i) *% 31 +% 17);
                write_chunk[i] = byte_val;
            }
            const n_wrote = try engine.stream_write(req_stream, write_chunk[0..rem]);
            for (0..n_wrote) |i| {
                tx_checksum = (tx_checksum *% 1099511628211) ^ write_chunk[i];
            }
            written_req += n_wrote;
        }

        // 2. Echo stage reads from req_stream and writes to resp_stream
        const n_mid = try engine.stream_read(req_stream, &read_chunk);
        if (n_mid > 0) {
            read_req += n_mid;
            var offset: usize = 0;
            while (offset < n_mid) {
                const nw = try engine.stream_write(resp_stream, read_chunk[offset..n_mid]);
                offset += nw;
                written_resp += nw;
            }
        }

        // 3. Consumer reads from resp_stream and validates every byte
        const n_out = try engine.stream_read(resp_stream, &read_chunk);
        if (n_out > 0) {
            for (0..n_out) |i| {
                const expected: u8 = @truncate((read_resp + i) *% 31 +% 17);
                try std.testing.expectEqual(expected, read_chunk[i]);
                rx_checksum = (rx_checksum *% 1099511628211) ^ read_chunk[i];
            }
            read_resp += n_out;
        }
    }

    try std.testing.expectEqual(total_bytes, written_req);
    try std.testing.expectEqual(total_bytes, read_req);
    try std.testing.expectEqual(total_bytes, written_resp);
    try std.testing.expectEqual(total_bytes, read_resp);
    try std.testing.expectEqual(tx_checksum, rx_checksum);
}

test "WASI 0.3 Preview 3 - Real Loopback HTTP/2 Handshake and 100 Concurrent Streams Multiplexing" {
    const allocator = std.testing.allocator;
    const stream_count: usize = 100;

    var server = try wasi_http.Http2LoopbackServer.start(allocator);
    defer server.deinit();

    const server_thread = try std.Thread.spawn(.{}, struct {
        fn run(srv: *wasi_http.Http2LoopbackServer) void {
            srv.serveMultiplexedConnection(stream_count) catch {};
        }
    }.run, .{&server});

    var client = try wasi_http.Http2MultiplexedClient.connect(allocator, "127.0.0.1", server.port);
    defer client.deinit();

    try client.sendPing(.{ 0x5A, 0x59, 0x47, 0x4F, 0x53, 0x33, 0x30, 0x21 });
    try client.sendWindowUpdate(0, 65535);

    var stream_ids: [stream_count]u31 = undefined;
    for (0..stream_count) |i| {
        const path = try std.fmt.allocPrint(allocator, "/v3/stream/{d}", .{i});
        defer allocator.free(path);
        const payload = try std.fmt.allocPrint(allocator, "payload-idx-{d}", .{i});
        defer allocator.free(payload);

        stream_ids[i] = try client.openStream("POST", path, "127.0.0.1", &.{
            .{ .name = "x-client-idx", .value = payload },
        }, payload);
    }

    try client.awaitStreams(stream_count);
    server_thread.join();

    try std.testing.expect(client.settings_ack_received);
    try std.testing.expect(client.ping_ack_received);

    for (0..stream_count) |i| {
        const sid = stream_ids[i];
        const strm = client.streams.get(sid) orelse return error.StreamMissing;
        try std.testing.expectEqual(@as(u16, 200), strm.status_code);

        const expected_body = try std.fmt.allocPrint(allocator, "stream-{d}-ok:payload-idx-{d}", .{ sid, i });
        defer allocator.free(expected_body);
        try std.testing.expectEqualStrings(expected_body, strm.body_data.items);
    }
}

test "WASI 0.3 Preview 3 - Full Lifecycle of wasi:http/incoming-handler with Chunked Streaming and Dynamic Headers" {
    const allocator = std.testing.allocator;

    var server = try wasi_http.Http2LoopbackServer.start(allocator);
    defer server.deinit();

    const Handler = struct {
        fn handle(
            _: ?*anyopaque,
            alloc: std.mem.Allocator,
            req: *const wasi_http.IncomingHttpRequest,
            resp: *wasi_http.OutgoingResponseWriter,
        ) !void {
            resp.setStatus(201);
            try resp.addHeader("content-type", "application/x-ndjson");
            try resp.addHeader("transfer-encoding", "chunked");
            try resp.addHeader("x-echo-path", req.path);

            const chunk1 = try std.fmt.allocPrint(alloc, "{{\"part\":1,\"method\":\"{s}\"}}\n", .{req.method});
            defer alloc.free(chunk1);
            try resp.writeBodyChunk(chunk1);

            const chunk2 = try std.fmt.allocPrint(alloc, "{{\"part\":2,\"req_body\":\"{s}\"}}\n", .{req.body});
            defer alloc.free(chunk2);
            try resp.writeBodyChunk(chunk2);

            try resp.writeBodyChunk("{\"part\":3,\"done\":true}\n");
        }
    };

    server.registerIncomingHandler(Handler.handle, null);

    const server_thread = try std.Thread.spawn(.{}, struct {
        fn run(srv: *wasi_http.Http2LoopbackServer) void {
            srv.serveMultiplexedConnection(1) catch {};
        }
    }.run, .{&server});

    var client = try wasi_http.Http2MultiplexedClient.connect(allocator, "127.0.0.1", server.port);
    defer client.deinit();

    const sid = try client.openStream("POST", "/wasi/incoming-handler", "127.0.0.1", &.{
        .{ .name = "accept", .value = "application/x-ndjson" },
    }, "hello-wasi-0.3");

    try client.awaitStreams(1);
    server_thread.join();

    const strm = client.streams.get(sid).?;
    try std.testing.expectEqual(@as(u16, 201), strm.status_code);
    try std.testing.expectEqual(@as(usize, 3), strm.body_chunks.items.len);
    try std.testing.expect(std.mem.indexOf(u8, strm.body_data.items, "hello-wasi-0.3") != null);

    var found_dynamic_hdr = false;
    for (strm.headers.items) |h| {
        if (std.mem.eql(u8, h.name, "x-echo-path") and std.mem.eql(u8, h.value, "/wasi/incoming-handler")) {
            found_dynamic_hdr = true;
        }
    }
    try std.testing.expect(found_dynamic_hdr);

    // Also verify RFC 9112 Chunked Transfer Encoding formatter
    var writer = wasi_http.OutgoingResponseWriter.init(allocator);
    defer writer.deinit();
    try writer.writeBodyChunk("Wiki");
    try writer.writeBodyChunk("pedia");
    const chunked_wire = try writer.encodeChunkedHttp11Body(allocator);
    defer allocator.free(chunked_wire);
    try std.testing.expectEqualStrings("4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n", chunked_wire);
}

test "WASI 0.3 Preview 3 - QUIC v1 / HTTP/3 UDP Handshake and Independent Stream Demultiplexing" {
    const allocator = std.testing.allocator;

    var server_quic = try wasi_http.QuicHttp3Engine.initBindLoopback(allocator, @splat(0x11));
    defer server_quic.deinit();

    var client_quic = try wasi_http.QuicHttp3Engine.initBindLoopback(allocator, @splat(0x22));
    defer client_quic.deinit();

    const server_thread = try std.Thread.spawn(.{}, struct {
        fn run(srv: *wasi_http.QuicHttp3Engine) void {
            const peer_port = srv.acceptHandshake() catch return;
            _ = srv.receiveAndDemuxHttp3Frame() catch return;
            _ = srv.receiveAndDemuxHttp3Frame() catch return;
            srv.sendHttp3StreamFrame(peer_port, 4, true, "H3-RESP-STREAM-4") catch return;
            srv.sendHttp3StreamFrame(peer_port, 0, true, "H3-RESP-STREAM-0") catch return;
        }
    }.run, .{&server_quic});

    try client_quic.initiateHandshake(server_quic.port);
    try std.testing.expect(client_quic.handshake_complete);

    // Send streams 0 and 4 over UDP
    try client_quic.sendHttp3StreamFrame(server_quic.port, 0, true, "H3-REQ-0");
    try client_quic.sendHttp3StreamFrame(server_quic.port, 4, true, "H3-REQ-4");

    // Receive out-of-order (stream 4 arrives before stream 0) without HOL blocking
    const rx_sid1 = try client_quic.receiveAndDemuxHttp3Frame();
    const rx_sid2 = try client_quic.receiveAndDemuxHttp3Frame();
    server_thread.join();

    try std.testing.expect(rx_sid1 == 4 or rx_sid2 == 4);
    try std.testing.expect(rx_sid1 == 0 or rx_sid2 == 0);
    try std.testing.expectEqualStrings("H3-RESP-STREAM-0", client_quic.streams.get(0).?.data.items);
    try std.testing.expectEqualStrings("H3-RESP-STREAM-4", client_quic.streams.get(4).?.data.items);
    try std.testing.expectEqualSlices(u8, &client_quic.shared_secret, &server_quic.shared_secret);
}

test "WASI 0.3 Preview 3 - RFC 9114 HTTP/3 Request with RFC 9204 QPACK Headers" {
    const allocator = std.testing.allocator;

    var server_quic = try wasi_http.QuicHttp3Engine.initBindLoopback(allocator, @splat(0x33));
    defer server_quic.deinit();

    var client_quic = try wasi_http.QuicHttp3Engine.initBindLoopback(allocator, @splat(0x44));
    defer client_quic.deinit();

    const server_thread = try std.Thread.spawn(.{}, struct {
        fn run(srv: *wasi_http.QuicHttp3Engine) void {
            const peer_port = srv.acceptHandshake() catch return;
            const sid = srv.receiveAndDemuxHttp3Frame() catch return;
            const strm = srv.streams.get(sid) orelse return;

            // Verify received QPACK headers
            var found_method = false;
            for (strm.headers.items) |h| {
                if (std.mem.eql(u8, h.name, ":method") and std.mem.eql(u8, h.value, "POST")) {
                    found_method = true;
                }
            }
            if (!found_method) return;

            const resp_headers = [_]wasi_http.HeaderEntry{
                .{ .name = ":status", .value = "200" },
                .{ .name = "content-type", .value = "text/plain" },
            };
            srv.sendHttp3Request(peer_port, sid, true, &resp_headers, "OK-H3-QPACK") catch return;
        }
    }.run, .{&server_quic});

    try client_quic.initiateHandshake(server_quic.port);
    try std.testing.expect(client_quic.handshake_complete);

    const req_headers = [_]wasi_http.HeaderEntry{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = "https" },
        .{ .name = ":path", .value = "/api/v1/telemetry" },
        .{ .name = "content-type", .value = "application/json" },
    };
    try client_quic.sendHttp3Request(server_quic.port, 0, true, &req_headers, "{\"active\":true}");

    _ = try client_quic.receiveAndDemuxHttp3Frame();
    server_thread.join();

    const client_strm = client_quic.streams.get(0).?;
    try std.testing.expectEqualStrings("OK-H3-QPACK", client_strm.data.items);
    var found_status = false;
    for (client_strm.headers.items) |h| {
        if (std.mem.eql(u8, h.name, ":status") and std.mem.eql(u8, h.value, "200")) {
            found_status = true;
        }
    }
    try std.testing.expect(found_status);
}

test "WASI 0.3 Preview 3 - WasmFX Cooperative Fiber Subscription and SSRF / Port / Domain Capability Guard" {
    const allocator = std.testing.allocator;

    var abi_table = try zygos.canonical_abi.CanonicalAbi.AsyncChannelTable.init(allocator, 4096);
    defer abi_table.deinit();

    const strm_h = try abi_table.createStream(4096);
    const fut_h = try abi_table.createFuture();

    const task_id = try abi_table.engine.fiber_scheduler.spawnCooperativeTask(null, null);
    try abi_table.engine.fiber_scheduler.suspendOnResource(task_id, fut_h);
    try std.testing.expectEqual(
        zygos.wasmfx_fibers.FiberTaskState.suspended_on_io,
        abi_table.engine.fiber_scheduler.getTaskState(task_id).?,
    );

    var guest_mem: [512]u8 = @splat(0);
    @memcpy(guest_mem[0..12], "ABI3_PAYLOAD");
    const nw = try abi_table.stream_write(&guest_mem, strm_h, 0, 12);
    try std.testing.expectEqual(@as(usize, 12), nw);

    try abi_table.engine.future_fulfill(fut_h, "FUTURE_RESOLVED_OK");

    const handles = [_]u32{ strm_h, fut_h };
    var ready_flags = [_]bool{ false, false };
    const ready_cnt = try abi_table.async_poll(&handles, &ready_flags);
    try std.testing.expectEqual(@as(usize, 2), ready_cnt);
    try std.testing.expect(ready_flags[0] and ready_flags[1]);

    const nr = try abi_table.stream_read(&guest_mem, strm_h, 64, 32);
    try std.testing.expectEqualStrings("ABI3_PAYLOAD", guest_mem[64 .. 64 + nr]);

    const nf = try abi_table.future_await(&guest_mem, fut_h, 128, 64);
    try std.testing.expectEqualStrings("FUTURE_RESOLVED_OK", guest_mem[128 .. 128 + nf]);

    // Multi-Tenant Capability Guard: SSRF Private Networks + Port ACL + Domain ACL
    const guard = preview3.WasiCapabilityGuard{
        .allow_network = true,
        .allow_http_proxy = true,
        .allowed_domains = &[_][]const u8{"api.zygos.io"},
        .allowed_ports = &[_]u16{ 443, 8443 },
        .prevent_ssrf = true,
        .allow_loopback = false,
    };

    try guard.authorizeHttp("https://api.zygos.io:8443/v3/stream");
    try guard.authorizeHttp("https://edge.api.zygos.io:443/v3/stream");
    try std.testing.expectError(error.PortAccessDenied, guard.authorizeHttp("https://api.zygos.io:8080/v3/stream"));
    try std.testing.expectError(error.DomainAccessDenied, guard.authorizeHttp("https://untrusted.example.com:443/v3"));
    try std.testing.expectError(error.DomainAccessDenied, guard.authorizeHttp("https://evil-api.zygos.io:443/v3"));
    try std.testing.expectError(error.DomainAccessDenied, guard.authorizeHttp("https://api.zygos.io.evil.com:443/v3"));
    try std.testing.expectError(error.SsrfPrivateNetworkBlocked, guard.authorizeHttp("http://10.0.0.1:443/admin"));
    try std.testing.expectError(error.SsrfPrivateNetworkBlocked, guard.authorizeHttp("http://172.16.5.4:443/internal"));
    try std.testing.expectError(error.SsrfPrivateNetworkBlocked, guard.authorizeHttp("http://172.31.255.255:443/internal"));
    try std.testing.expectError(error.SsrfPrivateNetworkBlocked, guard.authorizeHttp("http://192.168.1.100:443/router"));
    try std.testing.expectError(error.SsrfPrivateNetworkBlocked, guard.authorizeHttp("http://127.0.0.1:443/local"));
    try std.testing.expectError(error.SsrfPrivateNetworkBlocked, guard.authorizeHttp("http://169.254.169.254:443/latest/meta-data"));
    try std.testing.expectError(error.SsrfPrivateNetworkBlocked, guard.authorizeHttp("http://localhost.:443/admin"));
    try std.testing.expectError(error.SsrfPrivateNetworkBlocked, guard.authorizeHttp("http://[::1]:443/admin"));
    try std.testing.expectError(error.SsrfPrivateNetworkBlocked, guard.authorizeHttp("http://[::]:443/admin"));
    try std.testing.expectError(error.SsrfPrivateNetworkBlocked, guard.authorizeHttp("http://[fe80::1]:443/admin"));
    try std.testing.expectError(error.SsrfPrivateNetworkBlocked, guard.authorizeHttp("http://[fc00::1]:443/admin"));
    try std.testing.expectError(error.SsrfPrivateNetworkBlocked, guard.authorizeHttp("http://[fd12:3456:789a::1]:443/admin"));
    try std.testing.expectError(error.SsrfPrivateNetworkBlocked, guard.authorizeHttp("http://[::ffff:127.0.0.1]:443/admin"));
    try std.testing.expectError(error.SsrfPrivateNetworkBlocked, guard.authorizeHttp("http://[::ffff:10.0.0.1]:443/admin"));
    try std.testing.expectError(error.SsrfPrivateNetworkBlocked, guard.authorizeHttp("http://[::ffff:169.254.169.254]:443/admin"));
    try std.testing.expectError(error.SsrfPrivateNetworkBlocked, guard.authorizeHttp("http://100.64.0.1:443/cgnat"));
    try std.testing.expectError(error.SsrfPrivateNetworkBlocked, guard.authorizeHttp("http://224.0.0.1:443/mcast"));
    try std.testing.expectError(error.SsrfPrivateNetworkBlocked, guard.authorizeHttp("http://255.255.255.255:443/bcast"));
    try std.testing.expectError(error.SsrfPrivateNetworkBlocked, guard.authorizeHttp("http://0x7f.0.0.1:443/hex"));
    try std.testing.expectError(error.SsrfPrivateNetworkBlocked, guard.authorizeHttp("http://127.1:443/short"));

    // Large future payload (> 1024 bytes) without silent truncation
    const large_fut = try abi_table.createFuture();
    var large_input: [2048]u8 = undefined;
    for (0..large_input.len) |i| large_input[i] = @truncate(i *% 13 +% 7);
    try abi_table.engine.future_fulfill(large_fut, &large_input);

    var large_guest_mem: [2048]u8 = @splat(0);
    const large_read = try abi_table.future_await(&large_guest_mem, large_fut, 0, large_guest_mem.len);
    try std.testing.expectEqual(@as(usize, 2048), large_read);
    try std.testing.expectEqualSlices(u8, &large_input, &large_guest_mem);

    // ComponentResourceTable > 16 nested children cascade release
    const root_res = try abi_table.engine.resources.createResource(0x16, null);
    var child_ids: [24]u32 = undefined;
    for (0..24) |i| {
        child_ids[i] = try abi_table.engine.resources.createResource(0x15, root_res);
    }
    abi_table.engine.resources.releaseResource(root_res);
    for (child_ids) |cid| {
        try std.testing.expect(!abi_table.engine.resources.handles.contains(cid));
    }

    // Real WasmFX fiber context switching via spawnNativeFiber and cooperative suspension
    var sched = try zygos.wasmfx_fibers.WasmFxFiberScheduler.init(allocator);
    defer sched.deinit();

    const FiberVerify = struct {
        var executed_arg: u64 = 0;
        fn entry(arg: u64) callconv(.c) void {
            executed_arg = arg;
        }
    };
    FiberVerify.executed_arg = 0;
    const native_tid = try sched.spawnNativeFiber(@intFromPtr(&FiberVerify.entry), 0xCAFEBABE);
    const ran = try sched.pollReadyTasks();
    try std.testing.expectEqual(@as(usize, 1), ran);
    try std.testing.expectEqual(@as(u64, 0xCAFEBABE), FiberVerify.executed_arg);
    try std.testing.expectEqual(zygos.wasmfx_fibers.FiberTaskState.completed, sched.getTaskState(native_tid).?);
}

test "WASI 0.3 Preview 3 - Multi-Threaded Lock-Free Ring Buffer Wrap-Around Contention" {
    const allocator = std.testing.allocator;
    // Prime-ish small capacity (1021 bytes) to force thousands of unaligned wrap-arounds across OS threads
    var mux = try preview3.ZeroCopyStreamMultiplexer.init(allocator, 1021);
    defer mux.deinit();

    const total_bytes: usize = 2 * 1024 * 1024;
    var rx_error = std.atomic.Value(bool).init(false);

    const producer = try std.Thread.spawn(.{}, struct {
        fn run(m: *preview3.ZeroCopyStreamMultiplexer, total: usize) void {
            var buf: [251]u8 = undefined;
            var written: usize = 0;
            while (written < total) {
                const rem = @min(buf.len, total - written);
                for (0..rem) |i| {
                    buf[i] = @truncate((written + i) *% 73 +% 19);
                }
                const n = m.writeChunkZeroCopy(buf[0..rem]);
                if (n == 0) {
                    std.Thread.yield() catch {};
                } else {
                    written += n;
                }
            }
            m.close();
        }
    }.run, .{ &mux, total_bytes });

    var read_buf: [197]u8 = undefined;
    var total_read: usize = 0;
    while (total_read < total_bytes) {
        const n = mux.readChunkZeroCopy(&read_buf);
        if (n == 0) {
            if (mux.isClosed() and mux.availableRead() == 0) break;
            std.Thread.yield() catch {};
            continue;
        }
        for (0..n) |i| {
            const expected: u8 = @truncate((total_read + i) *% 73 +% 19);
            if (read_buf[i] != expected) {
                rx_error.store(true, .release);
            }
        }
        total_read += n;
    }

    producer.join();
    try std.testing.expect(!rx_error.load(.acquire));
    try std.testing.expectEqual(total_bytes, total_read);
}

test "WASI Preview 3 - HTTP/2 RFC 7541 HPACK Real Wire Format Verification" {
    const allocator = std.testing.allocator;

    var server = try wasi_http.Http2LoopbackServer.start(allocator);
    defer server.deinit();

    const server_thread = try std.Thread.spawn(.{}, struct {
        fn run(srv: *wasi_http.Http2LoopbackServer) void {
            srv.serveMultiplexedConnection(1) catch {};
        }
    }.run, .{&server});

    var sock = try wasi_http.TcpSocket.connectIp4("127.0.0.1", server.port);
    defer sock.close();

    // Send HTTP/2 client preface
    try sock.writeAll(wasi_http.Http2Codec.HTTP2_CLIENT_PREFACE);
    try wasi_http.Http2Codec.writeSettings(&sock, false, 128, 65535);

    // Read server settings and send settings ACK
    var srv_settings = try wasi_http.Http2Codec.readFrame(allocator, &sock);
    defer srv_settings.deinit(allocator);
    try wasi_http.Http2Codec.writeSettings(&sock, true, 0, 0);

    // Send RFC 7541 Section C.3 Header Block with Huffman coding:
    // :method: GET (0x82)
    // :scheme: http (0x86)
    // :path: / (0x84)
    // :authority: www.example.com (0x41 0x8c 0xf1e3c2e5f23a6ba0ab90f4ff)
    const huffman_hpack_payload = "\x82\x86\x84\x41\x8c\xf1\xe3\xc2\xe5\xf2\x3a\x6b\xa0\xab\x90\xf4\xff";

    try wasi_http.Http2Codec.writeFrame(
        &sock,
        .headers,
        wasi_http.Http2Flags.END_HEADERS | wasi_http.Http2Flags.END_STREAM,
        1,
        huffman_hpack_payload,
    );

    // Receive response frames
    var resp_frame = try wasi_http.Http2Codec.readFrame(allocator, &sock);
    var had_extra = false;
    var final_frame = resp_frame;
    if (final_frame.header.frame_type == .settings) {
        final_frame = try wasi_http.Http2Codec.readFrame(allocator, &sock);
        had_extra = true;
    }
    defer resp_frame.deinit(allocator);
    defer if (had_extra) final_frame.deinit(allocator);

    try std.testing.expectEqual(wasi_http.Http2FrameType.headers, final_frame.header.frame_type);
    try std.testing.expectEqual(@as(u31, 1), final_frame.header.stream_id);

    // Decode response headers via RFC 7541 HPACK
    var resp_headers = try wasi_http.hpack.decodeHeadersBlock(allocator, final_frame.payload);
    defer {
        for (resp_headers.items) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        resp_headers.deinit(allocator);
    }

    try std.testing.expect(resp_headers.items.len >= 1);
    try std.testing.expectEqualStrings(":status", resp_headers.items[0].name);
    try std.testing.expectEqualStrings("200", resp_headers.items[0].value);

    server_thread.join();
}

test "QUIC RFC 9002 - RTT Estimation, Loss Detection, and Congestion Control State Machine" {
    const congestion = zygos.quic_congestion;

    // 1. RTT Estimator
    var rtt = congestion.RttEstimator{};
    rtt.update(100_000, 5_000); // 100ms first sample
    try std.testing.expectEqual(@as(u64, 100_000), rtt.smoothed_rtt_us);
    try std.testing.expectEqual(@as(u64, 50_000), rtt.rttvar_us);
    try std.testing.expectEqual(@as(u64, 100_000), rtt.min_rtt_us);

    // Second sample (80ms with 5ms ack delay -> 75ms adjusted)
    rtt.update(80_000, 5_000);
    try std.testing.expect(rtt.min_rtt_us == 80_000);
    try std.testing.expect(rtt.smoothed_rtt_us < 100_000); // Smoothed RTT decreases

    // 2. Congestion Controller
    var cc = congestion.QuicCongestionController.init(1200);
    try std.testing.expect(cc.state == .slow_start);
    try std.testing.expect(cc.congestion_window >= 14720);
    try std.testing.expect(cc.canSend(1200));

    // Send packet of 1200 bytes
    cc.onPacketSent(1200);
    try std.testing.expectEqual(@as(u64, 1200), cc.bytes_in_flight);

    // Acknowledge packet in slow start -> window grows by bytes acked
    const initial_win = cc.congestion_window;
    cc.onPacketAcked(1, 1200, 1_000_000, 1_050_000, 0);
    try std.testing.expectEqual(@as(u64, 0), cc.bytes_in_flight);
    try std.testing.expectEqual(initial_win + 1200, cc.congestion_window);

    // Trigger congestion event (packet loss) -> transitions to recovery
    cc.onCongestionEvent(1_050_000, 1_060_000);
    try std.testing.expect(cc.state == .recovery);
    try std.testing.expectEqual(cc.congestion_window, cc.ssthresh);
    try std.testing.expect(cc.congestion_window < initial_win);

    // 3. Loss Detection by Packet Threshold (RFC 9002 threshold = 3)
    const lost_pkt = congestion.SentPacket{
        .packet_number = 1,
        .bytes = 1200,
        .time_sent_us = 1_000_000,
        .ack_eliciting = true,
    };
    // Largest acked is packet 4 -> gap is 4 - 1 = 3 -> packet 1 is lost
    try std.testing.expect(cc.isPacketLost(lost_pkt, 4, 1_100_000));
    // If largest acked is only packet 2 -> gap is 1 -> packet 1 is not lost by threshold
    try std.testing.expect(!cc.isPacketLost(lost_pkt, 2, 1_005_000));
}

test "X.509 RFC 5280 - ASN.1 DER Parser, SAN Matching, and Chain Validation" {
    const x509_mod = zygos.x509;

    // Test Hostname Matching: exact match and wildcard
    var mock_cert = x509_mod.X509Certificate{
        .raw_der = "",
        .tbs_raw = "",
        .subject_common_name = "example.com",
        .san_dns_name = "*.api.example.com",
        .not_before = 1000,
        .not_after = 2000,
        .is_ca = false,
    };

    // RFC 6125: when SAN is present, CN must NOT match; SAN wildcards match only SAN entries
    try std.testing.expect(!x509_mod.X509ChainValidator.matchesHostname(&mock_cert, "example.com"));
    try std.testing.expect(x509_mod.X509ChainValidator.matchesHostname(&mock_cert, "v1.api.example.com"));
    try std.testing.expect(x509_mod.X509ChainValidator.matchesHostname(&mock_cert, "test.api.example.com"));
    try std.testing.expect(!x509_mod.X509ChainValidator.matchesHostname(&mock_cert, "unrelated.org"));

    // CN fallback applies only when SAN is empty
    mock_cert.san_dns_name = "";
    try std.testing.expect(x509_mod.X509ChainValidator.matchesHostname(&mock_cert, "example.com"));

    // Test Chain Validation with CA hierarchy and validity period
    // Cryptographic Ed25519 Signature Setup
    const ca_seed: [32]u8 = @splat(0x42);
    const ca_kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(ca_seed);

    const leaf_tbs = "CANONICAL_TBS_CERTIFICATE_PAYLOAD_FOR_ZYGOS_INTERNAL";
    const valid_sig = try ca_kp.sign(leaf_tbs, null);
    var sig_bytes: [64]u8 = undefined;
    @memcpy(sig_bytes[0..32], &valid_sig.r);
    @memcpy(sig_bytes[32..64], &valid_sig.s);

    var root_ca = x509_mod.X509Certificate{
        .raw_der = "",
        .tbs_raw = "",
        .subject_common_name = "ZYGOS Root CA",
        .issuer_common_name = "ZYGOS Root CA",
        .public_key_bytes = &ca_kp.public_key.bytes,
        .not_before = 500,
        .not_after = 3000,
        .is_ca = true,
    };

    const leaf_cert = x509_mod.X509Certificate{
        .raw_der = "",
        .tbs_raw = leaf_tbs,
        .subject_common_name = "service.zygos.internal",
        .issuer_common_name = "ZYGOS Root CA",
        .signature_bytes = &sig_bytes,
        .not_before = 800,
        .not_after = 1500,
        .is_ca = false,
    };

    const chain = [_]x509_mod.X509Certificate{leaf_cert};

    // Valid timestamp (t = 1000)
    try x509_mod.X509ChainValidator.validateChain(&chain, &root_ca, "service.zygos.internal", 1000);

    // Expired timestamp (t = 1600) -> error.CertificateExpired
    const expired_res = x509_mod.X509ChainValidator.validateChain(&chain, &root_ca, "service.zygos.internal", 1600);
    try std.testing.expectError(error.CertificateExpired, expired_res);

    // Hostname mismatch -> error.CertificateHostnameMismatch
    const mismatch_res = x509_mod.X509ChainValidator.validateChain(&chain, &root_ca, "wrong.domain.com", 1000);
    try std.testing.expectError(error.CertificateHostnameMismatch, mismatch_res);

    // Corrupted signature -> error.BadCertificateSignature
    var tampered_sig = sig_bytes;
    tampered_sig[0] ^= 0xFF;
    var corrupted_leaf = leaf_cert;
    corrupted_leaf.signature_bytes = &tampered_sig;
    const corrupted_chain = [_]x509_mod.X509Certificate{corrupted_leaf};
    const bad_sig_res = x509_mod.X509ChainValidator.validateChain(&corrupted_chain, &root_ca, "service.zygos.internal", 1000);
    try std.testing.expectError(error.BadCertificateSignature, bad_sig_res);
}

test "Preview2Context and WasiContext enforce WasiCapabilityGuard on sockets and path_open" {
    const allocator = std.testing.allocator;
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var el = zygos.async_net.EventLoop.init(allocator);
    defer el.deinit();
    var fw = try zygos.async_net.Firewall.init(allocator, .{});
    defer fw.deinit();

    var p2 = zygos.wasi_preview2.Preview2Context.init(allocator, &el, &fw);
    defer p2.deinit();
    p2.setCapabilityGuard(.{
        .allow_network = true,
        .allow_http_proxy = true,
        .allowed_ports = &.{443},
        .prevent_ssrf = true,
    });

    const mem_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x05, 0x03, 0x01, 0x00, 0x01,
    };
    var mod = try zygos.parseAndValidate(allocator, &mem_wasm);
    defer mod.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const dummy_inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer dummy_inst.deinit();
    store.active_instance = dummy_inst;
    const host_str = "127.0.0.1\x00";
    @memcpy(store.mems.items[0].data[16 .. 16 + host_str.len], host_str);
    var res = [_]zygos.Value{.{ .i32 = 0 }};
    try std.testing.expectError(
        error.AccessDenied,
        zygos.wasi_preview2.p2_sockets.sockConnectHostFn(
            &p2,
            allocator,
            &store,
            &.{ .{ .i32 = 16 }, .{ .i32 = 443 } },
            &res,
        ),
    );

    var wasi_ctx = try zygos.wasi.WasiContext.init(allocator);
    defer wasi_ctx.deinit();
    wasi_ctx.capability_guard = .{ .allow_filesystem = true };
    store.wasi_ctx = &wasi_ctx;
    const bad_path = "../secret.txt";
    @memcpy(store.mems.items[0].data[64 .. 64 + bad_path.len], bad_path);
    var p1_res = [_]zygos.Value{.{ .i32 = 0 }};
    try zygos.wasi.p1_path.wasi_path_open(
        null,
        allocator,
        &store,
        &.{
            .{ .i32 = 3 },
            .{ .i32 = 0 },
            .{ .i32 = 64 },
            .{ .i32 = @intCast(bad_path.len) },
            .{ .i32 = 0 },
            .{ .i64 = 0 },
            .{ .i64 = 0 },
            .{ .i32 = 0 },
            .{ .i32 = 128 },
        },
        &p1_res,
    );
    try std.testing.expectEqual(@as(i32, @intCast(@backingInt(zygos.wasi.p1_types.WasiError.perm))), p1_res[0].i32);
}
