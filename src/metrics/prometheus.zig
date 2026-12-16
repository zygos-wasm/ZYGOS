const std = @import("std");
const atomic64 = @import("../sync/atomic64.zig");
const AtomicU64 = atomic64.AtomicU64;
const AtomicI64 = atomic64.AtomicI64;

/// Prometheus Metrics Exporter (Prometheus exposition text format)
/// Exposes counters and histograms of VM resource usage in Prometheus collector format.
/// Endpoint: HTTP GET /metrics -> plain text format prometheus 0.0.4 / OpenMetrics.

// ─── Metric Types ────────────────────────────────────────────────────────

pub const MetricType = enum {
    counter,
    gauge,
    histogram,
    summary,
};

pub const Label = struct {
    name: []const u8,
    value: []const u8,
};

pub const MetricSample = struct {
    name: []const u8,
    help: []const u8,
    metric_type: MetricType,
    labels: []const Label,
    value: f64,
    timestamp_ms: ?i64 = null,
};

// ─── Atomic Counters and Gauges ───────────────────────────────────────────────

/// Atomic accumulator counter (lock-free on 64-bit, striped-lock synchronized on 32-bit).
pub const AtomicCounter = struct {
    value: AtomicU64 = AtomicU64.init(0),

    pub inline fn inc(self: *AtomicCounter) void {
        _ = self.value.fetchAdd(1, .monotonic);
    }

    pub inline fn add(self: *AtomicCounter, n: u64) void {
        _ = self.value.fetchAdd(n, .monotonic);
    }

    pub inline fn get(self: *const AtomicCounter) u64 {
        return self.value.load(.monotonic);
    }

    pub inline fn reset(self: *AtomicCounter) void {
        self.value.store(0, .release);
    }
};

/// Atomic gauge (inc/dec).
pub const AtomicGauge = struct {
    value: AtomicI64 = AtomicI64.init(0),

    pub inline fn set(self: *AtomicGauge, n: i64) void {
        self.value.store(n, .release);
    }

    pub inline fn inc(self: *AtomicGauge) void {
        _ = self.value.fetchAdd(1, .monotonic);
    }

    pub inline fn dec(self: *AtomicGauge) void {
        _ = self.value.fetchSub(1, .monotonic);
    }

    pub inline fn get(self: *const AtomicGauge) i64 {
        return self.value.load(.monotonic);
    }
};

// ─── Histogram with Static Buckets ────────────────────────────────────────

/// Latency histogram with 16 static microsecond buckets.
/// Buckets: 1, 5, 10, 50, 100, 250, 500, 1000, 2500, 5000, 10000, 25000, 50000, 100000, 250000, +Inf
pub const LatencyHistogram = struct {
    pub const BUCKET_BOUNDS = [16]f64{
        1,      5,      10,     50,      100,     250,               500, 1_000, 2_500, 5_000,
        10_000, 25_000, 50_000, 100_000, 250_000, std.math.inf(f64),
    };

    buckets: [16]AtomicU64 = @splat(AtomicU64.init(0)),
    sum: AtomicU64 = AtomicU64.init(0),
    count: AtomicU64 = AtomicU64.init(0),

    pub fn observe(self: *LatencyHistogram, value_us: f64) void {
        _ = self.count.fetchAdd(1, .monotonic);
        const clamped: f64 = if (std.math.isNan(value_us) or value_us <= 0.0) 0.0 else value_us;
        const max_u64_f: f64 = 18446744073709549568.0;
        const int_val: u64 = if (std.math.isInf(clamped) or clamped >= max_u64_f)
            std.math.maxInt(u64)
        else
            @intFromFloat(clamped);
        _ = self.sum.fetchAdd(int_val, .monotonic);
        for (BUCKET_BOUNDS, 0..) |bound, i| {
            if (clamped <= bound) {
                _ = self.buckets[i].fetchAdd(1, .monotonic);
                break;
            }
        }
    }

    pub fn render(self: *const LatencyHistogram, name: []const u8, writer: anytype) !void {
        var cumulative: u64 = 0;
        for (BUCKET_BOUNDS, 0..) |bound, i| {
            cumulative += self.buckets[i].load(.monotonic);
            if (std.math.isInf(bound)) {
                try writer.print("{s}_bucket{{le=\"+Inf\"}} {d}\n", .{ name, cumulative });
            } else {
                try writer.print("{s}_bucket{{le=\"{d}\"}} {d}\n", .{ name, @as(i64, @intFromFloat(bound)), cumulative });
            }
        }
        try writer.print("{s}_sum {d}\n", .{ name, self.sum.load(.monotonic) });
        try writer.print("{s}_count {d}\n", .{ name, self.count.load(.monotonic) });
    }
};

// ─── Global VM Metrics ───────────────────────────────────────────────────

/// Centralized metrics for ZYGOS runtime.
pub const VmMetrics = struct {
    // Lifecycle
    instances_created: AtomicCounter = .{},
    instances_active: AtomicGauge = .{},
    instances_destroyed: AtomicCounter = .{},

    // Execution
    instructions_executed: AtomicCounter = .{},
    wasm_traps_total: AtomicCounter = .{},
    host_calls_total: AtomicCounter = .{},

    // Memory
    linear_memory_bytes: AtomicGauge = .{},
    gc_heap_bytes: AtomicGauge = .{},
    gc_collections_total: AtomicCounter = .{},
    gc_pause_us_total: AtomicCounter = .{},

    // JIT
    jit_compilations_total: AtomicCounter = .{},
    jit_cache_hits: AtomicCounter = .{},
    jit_code_bytes: AtomicGauge = .{},

    // AOT
    aot_loads_total: AtomicCounter = .{},
    aot_cache_hits: AtomicCounter = .{},

    // WASI
    wasi_fd_open: AtomicGauge = .{},
    wasi_bytes_read: AtomicCounter = .{},
    wasi_bytes_written: AtomicCounter = .{},
    wasi_net_connections: AtomicGauge = .{},

    // Latencies (histograms)
    decode_latency_us: LatencyHistogram = .{},
    validate_latency_us: LatencyHistogram = .{},
    instantiate_latency_us: LatencyHistogram = .{},
    jit_compile_latency_us: LatencyHistogram = .{},

    // Epoch
    epoch_interrupts_total: AtomicCounter = .{},
    fuel_exhausted_total: AtomicCounter = .{},

    /// Exports all metrics in Prometheus exposition text format v0.0.4.
    pub fn render(self: *const VmMetrics, writer: anytype) !void {
        // Helper inline
        const W = @TypeOf(writer);
        _ = W;

        try renderCounter(writer, "zygos_instances_created_total", "Total instances created", self.instances_created.get());
        try renderGauge(writer, "zygos_instances_active", "Active instances", self.instances_active.get());
        try renderCounter(writer, "zygos_instances_destroyed_total", "Total instances destroyed", self.instances_destroyed.get());

        try renderCounter(writer, "zygos_instructions_executed_total", "Total WASM instructions executed", self.instructions_executed.get());
        try renderCounter(writer, "zygos_traps_total", "Total WASM traps", self.wasm_traps_total.get());
        try renderCounter(writer, "zygos_host_calls_total", "Total host function calls", self.host_calls_total.get());

        try renderGauge(writer, "zygos_linear_memory_bytes", "Linear memory bytes allocated", self.linear_memory_bytes.get());
        try renderGauge(writer, "zygos_gc_heap_bytes", "GC heap bytes allocated", self.gc_heap_bytes.get());
        try renderCounter(writer, "zygos_gc_collections_total", "Total GC collection cycles", self.gc_collections_total.get());
        try renderCounter(writer, "zygos_gc_pause_us_total", "Total microseconds in GC pause", self.gc_pause_us_total.get());

        try renderCounter(writer, "zygos_jit_compilations_total", "Total JIT compiled functions", self.jit_compilations_total.get());
        try renderCounter(writer, "zygos_jit_cache_hits_total", "Total JIT cache hits", self.jit_cache_hits.get());
        try renderGauge(writer, "zygos_jit_code_bytes", "JIT code bytes in RX memory", self.jit_code_bytes.get());

        try renderCounter(writer, "zygos_aot_loads_total", "Total AOT modules loaded", self.aot_loads_total.get());
        try renderCounter(writer, "zygos_aot_cache_hits_total", "Total AOT cache hits", self.aot_cache_hits.get());

        try renderGauge(writer, "zygos_wasi_fd_open", "Open WASI file descriptors", self.wasi_fd_open.get());
        try renderCounter(writer, "zygos_wasi_bytes_read_total", "Total bytes read via WASI fd_read", self.wasi_bytes_read.get());
        try renderCounter(writer, "zygos_wasi_bytes_written_total", "Total bytes written via WASI fd_write", self.wasi_bytes_written.get());
        try renderGauge(writer, "zygos_wasi_net_connections", "Active WASI network connections", self.wasi_net_connections.get());

        try renderCounter(writer, "zygos_epoch_interrupts_total", "Total epoch expiration interrupts", self.epoch_interrupts_total.get());
        try renderCounter(writer, "zygos_fuel_exhausted_total", "Total executions stopped due to fuel exhaustion", self.fuel_exhausted_total.get());

        // Histograms
        try writer.print("# HELP zygos_decode_latency_us Module decode latency in microseconds\n# TYPE zygos_decode_latency_us histogram\n", .{});
        try self.decode_latency_us.render("zygos_decode_latency_us", writer);

        try writer.print("# HELP zygos_validate_latency_us Module validation latency in microseconds\n# TYPE zygos_validate_latency_us histogram\n", .{});
        try self.validate_latency_us.render("zygos_validate_latency_us", writer);

        try writer.print("# HELP zygos_instantiate_latency_us Module instantiation latency in microseconds\n# TYPE zygos_instantiate_latency_us histogram\n", .{});
        try self.instantiate_latency_us.render("zygos_instantiate_latency_us", writer);

        try writer.print("# HELP zygos_jit_compile_latency_us JIT compilation latency in microseconds\n# TYPE zygos_jit_compile_latency_us histogram\n", .{});
        try self.jit_compile_latency_us.render("zygos_jit_compile_latency_us", writer);
    }
};

fn renderCounter(writer: anytype, name: []const u8, help: []const u8, value: u64) !void {
    const suffix: []const u8 = if (std.mem.endsWith(u8, name, "_total")) "" else "_total";
    try writer.print("# HELP {s} {s}\n# TYPE {s} counter\n{s}{s} {d}\n", .{ name, help, name, name, suffix, value });
}

fn renderGauge(writer: anytype, name: []const u8, help: []const u8, value: i64) !void {
    try writer.print("# HELP {s} {s}\n# TYPE {s} gauge\n{s} {d}\n", .{ name, help, name, name, value });
}

// ─── Thread-Safe Global Instance ─────────────────────────────────────────────

/// Singleton instance of global ZYGOS runtime metrics.
pub var global_metrics: VmMetrics = .{};

/// Serializes global metrics into a caller-allocated buffer.
pub fn renderGlobalMetrics(allocator: std.mem.Allocator) ![]u8 {
    var aw = std.Io.Writer.Allocating.init(allocator);
    errdefer aw.deinit();
    try global_metrics.render(&aw.writer);
    return aw.toOwnedSlice();
}

/// Renders VmMetrics plus live per-Store VM metrics when a Store pointer is provided.
pub fn renderWithStore(metrics: *const VmMetrics, store_opt: anytype, writer: anytype) !void {
    try metrics.render(writer);
    const T = @TypeOf(store_opt);
    if (comptime T == @TypeOf(null)) return;
    const store = if (comptime @typeInfo(T) == .optional)
        (store_opt orelse return)
    else
        store_opt;

    try renderCounter(writer, "zygos_store_instructions_total", "Store instructions executed", store.metrics.instr_count.load(.monotonic));
    try renderCounter(writer, "zygos_store_calls_total", "Store function calls executed", store.metrics.call_count.load(.monotonic));
    try renderCounter(writer, "zygos_store_memory_growth_total", "Store memory.grow operations", store.metrics.memory_growth_count.load(.monotonic));
    try renderCounter(writer, "zygos_store_traps_total", "Store traps observed", store.metrics.trap_count.load(.monotonic));
    try renderCounter(writer, "zygos_store_bg_jit_jobs_completed_total", "Background JIT jobs completed", store.metrics.bg_jit_jobs_completed.load(.monotonic));

    var mem_bytes: usize = 0;
    for (store.mems.items) |m| mem_bytes += m.data.len;
    try renderGauge(writer, "zygos_store_linear_memory_bytes", "Live linear memory bytes in store", @intCast(mem_bytes));
}

/// Handles a raw HTTP/1.1 request for `/metrics` and returns an allocated HTTP response.
pub fn handleHttpMetricsRequest(
    allocator: std.mem.Allocator,
    metrics: *const VmMetrics,
    store_opt: anytype,
    raw_request: []const u8,
) ![]u8 {
    const line_end = std.mem.indexOf(u8, raw_request, "\r\n") orelse std.mem.indexOfScalar(u8, raw_request, '\n') orelse raw_request.len;
    const req_line = raw_request[0..line_end];
    var it = std.mem.tokenizeScalar(u8, req_line, ' ');
    const method = it.next() orelse "";
    const target = it.next() orelse "";

    if (!std.mem.eql(u8, method, "GET") and !std.mem.eql(u8, method, "HEAD")) {
        return try allocator.dupe(u8, "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    }
    const path = if (std.mem.indexOfScalar(u8, target, '?')) |q| target[0..q] else target;
    if (!std.mem.eql(u8, path, "/metrics")) {
        return try allocator.dupe(u8, "HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nNot Found");
    }

    var body_aw = std.Io.Writer.Allocating.init(allocator);
    defer body_aw.deinit();
    try renderWithStore(metrics, store_opt, &body_aw.writer);
    const body = body_aw.written();

    var resp_aw = std.Io.Writer.Allocating.init(allocator);
    errdefer resp_aw.deinit();
    try resp_aw.writer.print(
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain; version=0.0.4; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{body.len},
    );
    if (std.mem.eql(u8, method, "GET")) {
        try resp_aw.writer.writeAll(body);
    }
    return resp_aw.toOwnedSlice();
}

/// Real loopback HTTP `/metrics` endpoint server.
pub const MetricsHttpServer = struct {
    server: std.Io.net.Server,
    port: u16,

    pub fn start(port: u16) !MetricsHttpServer {
        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
        var server = try std.Io.net.IpAddress.listen(&address, std.Options.debug_io, .{ .reuse_address = true });
        errdefer server.deinit(std.Options.debug_io);
        const bound_port = resolveBoundPort(server.socket.handle, server.socket.address.getPort());
        return .{ .server = server, .port = bound_port };
    }

    pub fn deinit(self: *MetricsHttpServer) void {
        self.server.deinit(std.Options.debug_io);
    }

    fn resolveBoundPort(handle: anytype, fallback: u16) u16 {
        const builtin = @import("builtin");
        const sockaddr_in = extern struct { family: u16, port: u16, addr: u32, zero: [8]u8 };
        var sa: sockaddr_in = undefined;
        if (comptime builtin.os.tag == .windows) {
            const ws2 = struct {
                pub extern "ws2_32" fn getsockname(s: ?*anyopaque, name: *anyopaque, namelen: *c_int) callconv(.winapi) c_int;
            };
            var sa_len: c_int = @sizeOf(sockaddr_in);
            if (ws2.getsockname(handle, @ptrCast(&sa), &sa_len) == 0) {
                return std.mem.bigToNative(u16, sa.port);
            }
        } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
            const c_sock = struct {
                pub extern "c" fn getsockname(sockfd: c_int, addr: *anyopaque, addrlen: *c_uint) c_int;
            };
            var sa_len: c_uint = @sizeOf(sockaddr_in);
            if (c_sock.getsockname(@intCast(handle), @ptrCast(&sa), &sa_len) == 0) {
                return std.mem.bigToNative(u16, sa.port);
            }
        }
        return fallback;
    }

    pub fn serveMetricsOnce(self: *MetricsHttpServer, allocator: std.mem.Allocator, metrics: *const VmMetrics, store_opt: anytype) !void {
        const conn = try self.server.accept(std.Options.debug_io);
        defer conn.close(std.Options.debug_io);

        var req_buf: [2048]u8 = undefined;
        var reader_buf: [2048]u8 = undefined;
        var reader = conn.reader(std.Options.debug_io, &reader_buf);
        var total_read: usize = 0;
        while (total_read < req_buf.len) {
            var slices = [_][]u8{req_buf[total_read..]};
            const n = reader.interface.readVec(&slices) catch break;
            if (n == 0) break;
            total_read += n;
            if (std.mem.indexOf(u8, req_buf[0..total_read], "\r\n\r\n") != null or
                std.mem.indexOf(u8, req_buf[0..total_read], "\n\n") != null)
            {
                break;
            }
        }

        const response = try handleHttpMetricsRequest(allocator, metrics, store_opt, req_buf[0..total_read]);
        defer allocator.free(response);

        var writer = conn.writer(std.Options.debug_io, &.{});
        var sent: usize = 0;
        while (sent < response.len) {
            const slices = [_][]const u8{response[sent..]};
            const n = try writer.interface.writeVec(&slices);
            if (n == 0) return error.WriteFailed;
            sent += n;
        }
    }
};

/// Accepts one connection on `server` and serves `/metrics`.
pub fn serveMetricsOnce(server: *MetricsHttpServer, allocator: std.mem.Allocator, metrics: *const VmMetrics, store_opt: anytype) !void {
    return server.serveMetricsOnce(allocator, metrics, store_opt);
}

test "prometheus counter render" {
    const allocator = std.testing.allocator;
    var metrics = VmMetrics{};
    metrics.instructions_executed.add(42);
    metrics.instances_active.set(3);
    metrics.decode_latency_us.observe(75.0);
    metrics.decode_latency_us.observe(std.math.nan(f64));
    metrics.decode_latency_us.observe(std.math.inf(f64));

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    try metrics.render(&aw.writer);

    const output = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, output, "zygos_instructions_executed_total 42") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "_total_total") == null);
    try std.testing.expect(std.mem.indexOf(u8, output, "zygos_instances_active 3") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "zygos_decode_latency_us_count 3") != null);

    const ok_resp = try handleHttpMetricsRequest(allocator, &metrics, null, "GET /metrics HTTP/1.1\r\nHost: localhost\r\n\r\n");
    defer allocator.free(ok_resp);
    try std.testing.expect(std.mem.startsWith(u8, ok_resp, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, ok_resp, "zygos_instructions_executed_total 42") != null);

    const not_found = try handleHttpMetricsRequest(allocator, &metrics, null, "GET /health HTTP/1.1\r\n\r\n");
    defer allocator.free(not_found);
    try std.testing.expect(std.mem.startsWith(u8, not_found, "HTTP/1.1 404 Not Found\r\n"));
}

test "prometheus MetricsHttpServer serveMetricsOnce loopback" {
    const builtin = @import("builtin");
    if (comptime builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    var srv = try MetricsHttpServer.start(0);
    defer srv.deinit();

    var metrics = VmMetrics{};
    metrics.instances_created.add(7);

    const FakeStore = struct {
        metrics: struct {
            instr_count: std.atomic.Value(u64) = std.atomic.Value(u64).init(1234),
            call_count: std.atomic.Value(u64) = std.atomic.Value(u64).init(56),
            memory_growth_count: std.atomic.Value(u64) = std.atomic.Value(u64).init(1),
            trap_count: std.atomic.Value(u64) = std.atomic.Value(u64).init(2),
            bg_jit_jobs_completed: std.atomic.Value(u64) = std.atomic.Value(u64).init(3),
        } = .{},
        mems: struct { items: []const struct { data: []const u8 } = &.{} } = .{},
    };
    const fake_store = FakeStore{};

    const t = try std.Thread.spawn(.{}, struct {
        fn run(s: *MetricsHttpServer, alloc: std.mem.Allocator, m: *const VmMetrics, st: *const FakeStore) void {
            serveMetricsOnce(s, alloc, m, st) catch {};
        }
    }.run, .{ &srv, allocator, &metrics, &fake_store });
    defer t.join();

    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", srv.port);
    const stream = try std.Io.net.IpAddress.connect(&addr, std.Options.debug_io, .{ .mode = .stream });
    defer stream.close(std.Options.debug_io);

    var w = stream.writer(std.Options.debug_io, &.{});
    const req = "GET /metrics HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
    var w_slices = [_][]const u8{req};
    _ = try w.interface.writeVec(&w_slices);

    var resp_list: std.ArrayList(u8) = .empty;
    defer resp_list.deinit(allocator);
    var r_buf: [2048]u8 = undefined;
    var r = stream.reader(std.Options.debug_io, &r_buf);
    var tmp: [1024]u8 = undefined;
    while (true) {
        var r_slices = [_][]u8{&tmp};
        const n = r.interface.readVec(&r_slices) catch break;
        if (n == 0) break;
        try resp_list.appendSlice(allocator, tmp[0..n]);
    }
    try std.testing.expect(std.mem.indexOf(u8, resp_list.items, "HTTP/1.1 200 OK") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp_list.items, "zygos_instances_created_total 7") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp_list.items, "zygos_store_instructions_total 1234") != null);
}
