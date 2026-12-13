const std = @import("std");
const zygos = @import("zygos");
const preview3 = zygos.wasi_preview3;

// WASI Preview 3 & Component Model Compliance Test Suite
// Validates `wasi:http/proxy` 3.0 handler, Zero-Copy Stream Channel Multiplexing,
// Dynamic Asynchronous `future<T>` / `stream<T>` with WASM FX continuations,
// Composite Resource Table & nested recursive destructors, Canonical ABI 3.0 lifting/lowering options/strings,
// domain-restricted fine-grained capability security, and multi-language binding generators.

test "WASI Preview 3.0 HTTP Proxy & Capability Authorization Test" {
    const allocator = std.testing.allocator;

    var server = try zygos.wasi.Http2LoopbackServer.start(allocator);
    defer server.deinit();

    const srv_thread = try std.Thread.spawn(.{}, struct {
        fn run(srv: *zygos.wasi.Http2LoopbackServer) void {
            srv.serveHttp11Once("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 4\r\nConnection: close\r\n\r\nPONG") catch {};
        }
    }.run, .{&server});

    var engine = try preview3.WasiPreview3Engine.init(allocator, 65536);
    defer engine.deinit();
    engine.capability.allow_loopback = true;

    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/v3/data", .{server.port});
    defer allocator.free(url);

    const response = try engine.handleHttpRequest(url, "PING");
    defer allocator.free(response);
    srv_thread.join();

    try std.testing.expect(std.mem.indexOf(u8, response, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, response, "PONG") != null);
    try std.testing.expectEqual(@as(usize, 0), engine.multiplexer.availableRead());

    // Revoke HTTP capability & test refusal
    engine.capability.allow_http_proxy = false;
    try std.testing.expectError(error.CapabilityAccessDenied, engine.handleHttpRequest(url, "PING"));
}

test "Domain Whitelist Security Capability Enforcement Test" {
    var cap = preview3.WasiCapabilityGuard{
        .allow_http_proxy = true,
        .allowed_domains = &[_][]const u8{"api.zygos.io"},
    };

    try cap.authorizeHttp("https://api.zygos.io/v3/status");
    try std.testing.expectError(error.DomainAccessDenied, cap.authorizeHttp("https://malicious.evil.com/leak"));
}

test "Zero-Copy Stream Channel Multiplexing Test" {
    const allocator = std.testing.allocator;

    var mux = try preview3.ZeroCopyStreamMultiplexer.init(allocator, 1024);
    defer mux.deinit();

    const test_payload = "WASI_PREVIEW_3_ZERO_COPY_STREAM_PAYLOAD";
    const written = mux.writeChunkZeroCopy(test_payload);
    try std.testing.expectEqual(test_payload.len, written);

    var read_buf: [128]u8 = undefined;
    const read = mux.readChunkZeroCopy(&read_buf);
    try std.testing.expectEqual(test_payload.len, read);
    try std.testing.expectEqualSlices(u8, test_payload, read_buf[0..read]);
}

test "Composite Resource Table & Nested Recursive Destructors Test" {
    const allocator = std.testing.allocator;

    var table = preview3.ComponentResourceTable.init(allocator);
    defer table.deinit();

    const parent_id = try table.createResource(0x16, null);
    const child_id = try table.createResource(0x15, parent_id);

    try std.testing.expect(table.handles.contains(parent_id));
    try std.testing.expect(table.handles.contains(child_id));

    // Release parent -> Cascades down and releases child
    table.releaseResource(parent_id);
    try std.testing.expect(!table.handles.contains(parent_id));
    try std.testing.expect(!table.handles.contains(child_id));
}

test "Canonical ABI 3.0 Strings & Options Lifting & Lowering Test" {
    var memory: [1024]u8 = undefined;
    const sample_str = "Canonical_ABI_3.0_String";

    const written_len = try preview3.CanonicalAbi3Engine.lowerString(&memory, 64, sample_str);
    try std.testing.expectEqual(sample_str.len, written_len);

    const lifted_str = try preview3.CanonicalAbi3Engine.liftString(&memory, 64, sample_str.len);
    try std.testing.expectEqualSlices(u8, sample_str, lifted_str);

    // Option<u32> lowering & lifting
    try preview3.CanonicalAbi3Engine.lowerOption(u32, &memory, 128, 42);
    const opt_val = try preview3.CanonicalAbi3Engine.liftOption(u32, &memory, 128);
    try std.testing.expectEqual(@as(?u32, 42), opt_val);

    // Option<u64> generic lowering & lifting
    try preview3.CanonicalAbi3Engine.lowerOption(u64, &memory, 256, 0x0123456789ABCDEF);
    const opt_u64 = try preview3.CanonicalAbi3Engine.liftOption(u64, &memory, 256);
    try std.testing.expectEqual(@as(?u64, 0x0123456789ABCDEF), opt_u64);

    // AsyncHandle lowering & lifting + invalid tag rejection
    try preview3.CanonicalAbi3Engine.lowerAsyncHandle(&memory, 320, .future, 77, .ready);
    const lifted_h = try preview3.CanonicalAbi3Engine.liftAsyncHandle(&memory, 320);
    try std.testing.expectEqual(preview3.CanonicalTypeTag.future, lifted_h.tag);
    try std.testing.expectEqual(preview3.AsyncState.ready, lifted_h.state);
    try std.testing.expectEqual(@as(u32, 77), lifted_h.handle_id);

    memory[320] = 0xFF;
    try std.testing.expectError(error.InvalidCanonicalTypeTag, preview3.CanonicalAbi3Engine.liftAsyncHandle(&memory, 320));
}

test "Deterministic I/O Event Loop Sorting Test" {
    var events = [_]preview3.AsyncIoEvent{
        .{ .sequence_id = 105, .resource_id = 1, .payload_len = 32 },
        .{ .sequence_id = 101, .resource_id = 2, .payload_len = 64 },
        .{ .sequence_id = 103, .resource_id = 3, .payload_len = 16 },
    };

    preview3.DeterministicEventLoop.sortEvents(&events);

    try std.testing.expectEqual(@as(u64, 101), events[0].sequence_id);
    try std.testing.expectEqual(@as(u64, 103), events[1].sequence_id);
    try std.testing.expectEqual(@as(u64, 105), events[2].sequence_id);
}

test "Multi-Language Binding Adapter Generator Test" {
    const allocator = std.testing.allocator;

    const rust_code = try preview3.LanguageBindingAdapter.generateStubs(.rust, "http_proxy", allocator);
    defer allocator.free(rust_code);
    try std.testing.expect(std.mem.indexOf(u8, rust_code, "pub mod http_proxy") != null);

    const python_code = try preview3.LanguageBindingAdapter.generateStubs(.python, "http_proxy", allocator);
    defer allocator.free(python_code);
    try std.testing.expect(std.mem.indexOf(u8, python_code, "class http_proxy:") != null);
}
