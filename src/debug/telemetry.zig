const std = @import("std");
const builtin = @import("builtin");
const module_pkg = @import("../module.zig");
const prometheus = @import("../metrics/prometheus.zig");
const atomic64 = @import("../sync/atomic64.zig");
const AtomicU64 = atomic64.AtomicU64;
const AtomicI64 = atomic64.AtomicI64;
const BlockingMutex = module_pkg.BlockingMutex;

// Use usize for counters to ensure compatibility with 32-bit wasm targets
pub var global_decoding_time_ns = std.atomic.Value(usize).init(0);
pub var global_validation_time_ns = std.atomic.Value(usize).init(0);
pub var global_jit_compilation_time_ns = std.atomic.Value(usize).init(0);
pub var global_instantiation_time_ns = std.atomic.Value(usize).init(0);
var global_id_seq = AtomicU64.init(1);

pub fn getNsTimestamp() u64 {
    if (comptime builtin.os.tag == .windows) {
        var counter: std.os.windows.LARGE_INTEGER = undefined;
        var freq: std.os.windows.LARGE_INTEGER = undefined;
        _ = std.os.windows.ntdll.RtlQueryPerformanceCounter(&counter);
        _ = std.os.windows.ntdll.RtlQueryPerformanceFrequency(&freq);
        if (freq <= 0 or counter <= 0) return 0;
        const c = @as(u128, @intCast(counter));
        const f = @as(u128, @intCast(freq));
        return @intCast((c * 1_000_000_000) / f);
    } else if (comptime builtin.os.tag == .wasi) {
        var ns: std.os.wasi.timestamp_t = undefined;
        _ = std.os.wasi.clock_time_get(.MONOTONIC, 1_000_000, &ns);
        return @intCast(ns);
    } else if (comptime builtin.os.tag == .freestanding) {
        return 0;
    } else {
        const c = struct {
            const Timespec = extern struct {
                sec: isize,
                nsec: isize,
            };
            pub extern "c" fn clock_gettime(clk_id: c_int, tp: *Timespec) c_int;
        };
        var ts: c.Timespec = undefined;
        if (c.clock_gettime(1, &ts) != 0) return 0; // CLOCK_MONOTONIC = 1
        const total = @as(i128, @intCast(ts.sec)) * 1_000_000_000 + @as(i128, @intCast(ts.nsec));
        if (total <= 0) return 0;
        return @intCast(total);
    }
}

pub const TraceContext = struct {
    trace_id: [16]u8 = @splat(0),
    span_id: [8]u8 = @splat(0),
    trace_flags: u8 = 0x01,

    pub fn isValid(self: TraceContext) bool {
        var trace_nonzero = false;
        for (self.trace_id) |b| {
            if (b != 0) {
                trace_nonzero = true;
                break;
            }
        }
        var span_nonzero = false;
        for (self.span_id) |b| {
            if (b != 0) {
                span_nonzero = true;
                break;
            }
        }
        return trace_nonzero and span_nonzero;
    }

    pub fn newRoot() TraceContext {
        return .{
            .trace_id = generateTraceId(),
            .span_id = generateSpanId(),
            .trace_flags = 0x01,
        };
    }

    pub fn newChild(self: TraceContext) TraceContext {
        return .{
            .trace_id = self.trace_id,
            .span_id = generateSpanId(),
            .trace_flags = self.trace_flags,
        };
    }

    /// Parses W3C traceparent header: "00-<32hex trace-id>-<16hex parent-id>-<2hex flags>"
    pub fn parseTraceparent(header: []const u8) !TraceContext {
        const trimmed = std.mem.trim(u8, header, " \t\r\n");
        if (trimmed.len != 55) return error.InvalidTraceparent;
        if (trimmed[2] != '-' or trimmed[35] != '-' or trimmed[52] != '-') return error.InvalidTraceparent;
        if (!std.mem.eql(u8, trimmed[0..2], "00")) return error.UnsupportedTraceVersion;

        var ctx = TraceContext{};
        try decodeLowerHex(trimmed[3..35], &ctx.trace_id);
        try decodeLowerHex(trimmed[36..52], &ctx.span_id);
        var flags_buf: [1]u8 = undefined;
        try decodeLowerHex(trimmed[53..55], &flags_buf);
        ctx.trace_flags = flags_buf[0];

        if (!ctx.isValid()) return error.InvalidTraceparent;
        return ctx;
    }

    pub fn formatTraceparent(self: TraceContext, out: *[55]u8) []const u8 {
        out[0] = '0';
        out[1] = '0';
        out[2] = '-';
        encodeLowerHex(&self.trace_id, out[3..35]);
        out[35] = '-';
        encodeLowerHex(&self.span_id, out[36..52]);
        out[52] = '-';
        const flags = [1]u8{self.trace_flags};
        encodeLowerHex(&flags, out[53..55]);
        return out[0..55];
    }
};

fn decodeLowerHex(hex: []const u8, out: []u8) !void {
    if (hex.len != out.len * 2) return error.InvalidTraceparent;
    for (out, 0..) |*byte_out, i| {
        const hi = hexNibble(hex[i * 2]) orelse return error.InvalidTraceparent;
        const lo = hexNibble(hex[i * 2 + 1]) orelse return error.InvalidTraceparent;
        byte_out.* = (hi << 4) | lo;
    }
}

fn hexNibble(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        else => null,
    };
}

fn encodeLowerHex(bytes: []const u8, out: []u8) void {
    const hex_chars = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = hex_chars[b >> 4];
        out[i * 2 + 1] = hex_chars[b & 0x0F];
    }
}

fn generateTraceId() [16]u8 {
    const seq = global_id_seq.fetchAdd(1, .monotonic);
    const ts = getNsTimestamp();
    var out: [16]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(ts ^ (seq *% 0x9E3779B97F4A7C15) ^ 0xA5A55A5A3C3CC3C3);
    prng.random().bytes(&out);
    if (std.mem.allEqual(u8, &out, 0)) out[15] = 1;
    return out;
}

fn generateSpanId() [8]u8 {
    const seq = global_id_seq.fetchAdd(1, .monotonic);
    const ts = getNsTimestamp();
    var out: [8]u8 = undefined;
    var prng = std.Random.DefaultPrng.init((ts +% 0x517CC1B727220A95) ^ (seq *% 0xBF58476D1CE4E5B9));
    prng.random().bytes(&out);
    if (std.mem.allEqual(u8, &out, 0)) out[7] = 1;
    return out;
}

pub const LATENCY_BUCKETS = [_]u64{
    10_000, // 10 us
    50_000, // 50 us
    100_000, // 100 us
    500_000, // 500 us
    1_000_000, // 1 ms
    5_000_000, // 5 ms
    10_000_000, // 10 ms
    50_000_000, // 50 ms
    100_000_000, // 100 ms
};

pub const Histogram = struct {
    count: u64 = 0,
    sum: u64 = 0,
    buckets: [LATENCY_BUCKETS.len + 1]u64 = @splat(0),

    pub fn record(self: *Histogram, val: u64) void {
        self.count += 1;
        self.sum += val;
        var placed = false;
        for (LATENCY_BUCKETS, 0..) |limit, idx| {
            if (val <= limit) {
                self.buckets[idx] += 1;
                placed = true;
                break;
            }
        }
        if (!placed) {
            self.buckets[LATENCY_BUCKETS.len] += 1;
        }
    }

    pub fn renderPrometheus(self: *const Histogram, writer: anytype, name: []const u8, help: []const u8) !void {
        try writer.print("# HELP {s} {s}\n# TYPE {s} histogram\n", .{ name, help, name });
        var cumulative: u64 = 0;
        for (LATENCY_BUCKETS, 0..) |limit, idx| {
            cumulative += self.buckets[idx];
            try writer.print("{s}_bucket{{le=\"{d}\"}} {d}\n", .{ name, limit, cumulative });
        }
        cumulative += self.buckets[LATENCY_BUCKETS.len];
        try writer.print("{s}_bucket{{le=\"+Inf\"}} {d}\n", .{ name, cumulative });
        try writer.print("{s}_sum {d}\n{s}_count {d}\n", .{ name, self.sum, name, self.count });
    }
};

pub const HostHooks = struct {
    on_instance_create: ?*const fn (usize, [*]const u8) callconv(.c) void = null,
    on_instance_destroy: ?*const fn (usize) callconv(.c) void = null,
    on_trap: ?*const fn (usize, u64, [*]const u8) callconv(.c) void = null,
    on_memory_peak: ?*const fn (usize, usize) callconv(.c) void = null,
};

pub const Span = struct {
    name: []const u8,
    start_time: u64,
    end_time: u64 = 0,
    allocated: bool = false,
    trace_id: [16]u8 = @splat(0),
    span_id: [8]u8 = @splat(0),
    parent_span_id: [8]u8 = @splat(0),
    trace_flags: u8 = 0x01,

    pub fn toTraceparent(self: *const Span, out: *[55]u8) []const u8 {
        const ctx = TraceContext{
            .trace_id = self.trace_id,
            .span_id = self.span_id,
            .trace_flags = self.trace_flags,
        };
        return ctx.formatTraceparent(out);
    }
};

pub const RingSpan = struct {
    name: [64]u8 = undefined,
    name_len: usize = 0,
    start_time: u64 = 0,
    end_time: u64 = 0,
    trace_id: [16]u8 = @splat(0),
    span_id: [8]u8 = @splat(0),
    parent_span_id: [8]u8 = @splat(0),
    trace_flags: u8 = 0x01,
    state: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
};

pub const SpanRingBuffer = struct {
    buffer: [4096]RingSpan = @splat(.{}),
    write_idx: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    read_idx: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    pub fn pushSpan(self: *SpanRingBuffer, span: *const Span) bool {
        var w = self.write_idx.load(.acquire);
        while (true) {
            const r = self.read_idx.load(.acquire);
            if (w -% r >= 4096) return false;
            if (self.write_idx.cmpxchgWeak(w, w +% 1, .seq_cst, .acquire)) |actual_w| {
                w = actual_w;
            } else {
                break;
            }
        }

        const slot = &self.buffer[w % 4096];
        slot.state.store(1, .release);

        const len = @min(span.name.len, 63);
        @memcpy(slot.name[0..len], span.name[0..len]);
        slot.name_len = len;
        slot.start_time = span.start_time;
        slot.end_time = span.end_time;
        slot.trace_id = span.trace_id;
        slot.span_id = span.span_id;
        slot.parent_span_id = span.parent_span_id;
        slot.trace_flags = span.trace_flags;

        slot.state.store(2, .release);
        return true;
    }

    pub fn push(self: *SpanRingBuffer, name: []const u8, start_time: u64, end_time: u64) bool {
        const span = Span{
            .name = name,
            .start_time = start_time,
            .end_time = end_time,
            .trace_id = generateTraceId(),
            .span_id = generateSpanId(),
        };
        return self.pushSpan(&span);
    }
};

pub const TelemetryManager = struct {
    allocator: std.mem.Allocator,
    instance_id: usize = 0,
    hooks: HostHooks = .{},
    active_trace: ?TraceContext = null,
    spans: std.ArrayListUnmanaged(Span) = .empty,
    decoding_hist: Histogram = .{},
    validation_hist: Histogram = .{},
    jit_hist: Histogram = .{},
    instantiation_hist: Histogram = .{},
    traps_total: AtomicU64 = AtomicU64.init(0),
    spans_recorded_total: AtomicU64 = AtomicU64.init(0),
    active_spans: AtomicI64 = AtomicI64.init(0),
    heap_peak_bytes: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    linear_mem_bytes: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    mutex: BlockingMutex = .{},
    drain_mutex: BlockingMutex = .{},

    ring: SpanRingBuffer = .{},
    wake_epoch: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    background_running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    background_thread: ?std.Thread = null,

    pub fn lock(self: *TelemetryManager) void {
        self.mutex.lock();
    }

    pub fn unlock(self: *TelemetryManager) void {
        self.mutex.unlock();
    }

    pub fn init(allocator: std.mem.Allocator) !*TelemetryManager {
        const self = try allocator.create(TelemetryManager);
        self.* = .{
            .allocator = allocator,
            .instance_id = 0,
        };
        self.background_running.store(true, .release);
        self.background_thread = std.Thread.spawn(.{}, backgroundTelemetryWorker, .{self}) catch null;
        return self;
    }

    pub fn deinit(self: *TelemetryManager) void {
        if (self.background_running.load(.acquire)) {
            self.background_running.store(false, .release);
            _ = self.wake_epoch.fetchAdd(1, .acq_rel);
            module_pkg.futexWake(&self.wake_epoch, true);
            if (self.background_thread) |t| {
                t.join();
                self.background_thread = null;
            }
        }
        self.drainRingBuffer();

        const allocator = self.allocator;
        self.lock();
        for (self.spans.items) |span| {
            if (span.allocated) allocator.free(span.name);
        }
        self.spans.deinit(allocator);
        self.unlock();
        allocator.destroy(self);
    }

    fn drainOneReadySlot(self: *TelemetryManager, read_val: usize) enum { consumed, writing, empty } {
        const slot = &self.ring.buffer[read_val % 4096];
        const state = slot.state.load(.acquire);
        if (state == 2) {
            if (slot.state.cmpxchgStrong(2, 3, .seq_cst, .monotonic) == null) {
                if (self.allocator.dupe(u8, slot.name[0..slot.name_len])) |name_dup| {
                    self.lock();
                    self.spans.append(self.allocator, .{
                        .name = name_dup,
                        .start_time = slot.start_time,
                        .end_time = slot.end_time,
                        .allocated = true,
                        .trace_id = slot.trace_id,
                        .span_id = slot.span_id,
                        .parent_span_id = slot.parent_span_id,
                        .trace_flags = slot.trace_flags,
                    }) catch {
                        self.allocator.free(name_dup);
                    };
                    self.unlock();
                } else |_| {}
                slot.state.store(0, .release);
                self.ring.read_idx.store(read_val +% 1, .release);
                return .consumed;
            }
            return .writing;
        }
        return if (state == 1 or state == 0) .writing else .empty;
    }

    pub fn drainRingBuffer(self: *TelemetryManager) void {
        self.drain_mutex.lock();
        defer self.drain_mutex.unlock();

        var read_val = self.ring.read_idx.load(.acquire);
        const write_val = self.ring.write_idx.load(.acquire);
        var spins: usize = 0;
        while ((write_val -% read_val) > 0) {
            switch (self.drainOneReadySlot(read_val)) {
                .consumed => {
                    read_val +%= 1;
                    spins = 0;
                },
                .writing => {
                    spins += 1;
                    if (spins > 10_000) break;
                    std.Thread.yield() catch {};
                },
                .empty => break,
            }
        }
    }

    pub fn setHooks(self: *TelemetryManager, hooks: HostHooks) void {
        self.lock();
        defer self.unlock();
        self.hooks = hooks;
    }

    pub fn setActiveTraceContext(self: *TelemetryManager, ctx: TraceContext) void {
        self.lock();
        defer self.unlock();
        self.active_trace = ctx;
    }

    pub fn clearActiveTraceContext(self: *TelemetryManager) void {
        self.lock();
        defer self.unlock();
        self.active_trace = null;
    }

    pub fn startSpanWithContext(self: *TelemetryManager, name: []const u8, parent_ctx: ?TraceContext) Span {
        self.lock();
        const effective_parent = parent_ctx orelse self.active_trace;
        self.unlock();

        _ = self.active_spans.fetchAdd(1, .monotonic);
        if (effective_parent) |p| {
            return .{
                .name = name,
                .start_time = getNsTimestamp(),
                .trace_id = p.trace_id,
                .span_id = generateSpanId(),
                .parent_span_id = p.span_id,
                .trace_flags = p.trace_flags,
            };
        }
        return .{
            .name = name,
            .start_time = getNsTimestamp(),
            .trace_id = generateTraceId(),
            .span_id = generateSpanId(),
            .trace_flags = 0x01,
        };
    }

    pub fn startSpanFromTraceparent(self: *TelemetryManager, name: []const u8, traceparent: ?[]const u8) !Span {
        const parent_ctx: ?TraceContext = if (traceparent) |hdr|
            try TraceContext.parseTraceparent(hdr)
        else
            null;
        return self.startSpanWithContext(name, parent_ctx);
    }

    pub fn startSpan(self: *TelemetryManager, name: []const u8) Span {
        return self.startSpanWithContext(name, null);
    }

    pub fn endSpan(self: *TelemetryManager, span: *Span) void {
        span.end_time = getNsTimestamp();
        _ = self.active_spans.fetchSub(1, .monotonic);
        _ = self.spans_recorded_total.fetchAdd(1, .monotonic);
        if (self.ring.pushSpan(span)) {
            _ = self.wake_epoch.fetchAdd(1, .acq_rel);
            module_pkg.futexWake(&self.wake_epoch, false);
        }
    }

    fn writeEscapedJson(writer: anytype, str: []const u8) !void {
        for (str) |char| {
            switch (char) {
                '\\' => try writer.writeAll("\\\\"),
                '"' => try writer.writeAll("\\\""),
                '\n' => try writer.writeAll("\\n"),
                '\r' => try writer.writeAll("\\r"),
                '\t' => try writer.writeAll("\\t"),
                else => {
                    if (char < 32) {
                        try writer.print("\\u{x:0>4}", .{char});
                    } else {
                        try writer.writeByte(char);
                    }
                },
            }
        }
    }

    pub fn exportTracesJson(self: *TelemetryManager, list: *std.ArrayListUnmanaged(u8)) !void {
        self.drainRingBuffer();
        self.lock();
        defer self.unlock();

        var buffer_writer = std.Io.Writer.Allocating.init(self.allocator);
        defer buffer_writer.deinit();
        const json_writer = &buffer_writer.writer;

        try json_writer.writeAll(
            \\{
            \\  "resourceSpans": [{
            \\    "resource": {
            \\      "attributes": [{"key": "service.name", "value": {"stringValue": "zygos"}}]
            \\    },
            \\    "scopeSpans": [{
            \\      "spans": [
        );

        for (self.spans.items, 0..) |span, idx| {
            if (idx > 0) try json_writer.writeAll(",");
            const duration = span.end_time -% span.start_time;
            var trace_hex: [32]u8 = undefined;
            var span_hex: [16]u8 = undefined;
            encodeLowerHex(&span.trace_id, &trace_hex);
            encodeLowerHex(&span.span_id, &span_hex);

            try json_writer.writeAll("\n        {\n          \"traceId\": \"");
            try json_writer.writeAll(&trace_hex);
            try json_writer.writeAll("\",\n          \"spanId\": \"");
            try json_writer.writeAll(&span_hex);
            if (!std.mem.allEqual(u8, &span.parent_span_id, 0)) {
                var parent_hex: [16]u8 = undefined;
                encodeLowerHex(&span.parent_span_id, &parent_hex);
                try json_writer.writeAll("\",\n          \"parentSpanId\": \"");
                try json_writer.writeAll(&parent_hex);
            }
            try json_writer.writeAll("\",\n          \"name\": \"");
            try writeEscapedJson(json_writer, span.name);
            try json_writer.writeAll("\",\n          \"startTimeUnixNano\": \"");
            try json_writer.print("{d}", .{span.start_time});
            try json_writer.writeAll("\",\n          \"endTimeUnixNano\": \"");
            try json_writer.print("{d}", .{span.end_time});
            try json_writer.writeAll("\",\n          \"attributes\": [{\"key\": \"zygos.span.duration_ns\", \"value\": {\"intValue\": \"");
            try json_writer.print("{d}", .{duration});
            try json_writer.writeAll("\"}}]\n        }");
        }

        try json_writer.writeAll(
            \\
            \\      ]
            \\    }]
            \\  }]
            \\}
        );

        try list.appendSlice(self.allocator, buffer_writer.written());
    }

    pub fn exportToOtlp(self: *TelemetryManager, writer: anytype) !void {
        _ = self;
        try writer.print(
            \\{{"resourceMetrics":[{{"resource":{{"attributes":[{{"key":"service.name","value":{{"stringValue":"zygos"}}}}]}},"scopeMetrics":[{{"metrics":[{{"name":"zygos.decoding_time_ns","sum":{{"dataPoints":[{{"asInt":"{d}"}}]}}}},{{"name":"zygos.validation_time_ns","sum":{{"dataPoints":[{{"asInt":"{d}"}}]}}}},{{"name":"zygos.jit_compilation_time_ns","sum":{{"dataPoints":[{{"asInt":"{d}"}}]}}}},{{"name":"zygos.instantiation_time_ns","sum":{{"dataPoints":[{{"asInt":"{d}"}}]}}}}]}}]}}]}}
        , .{
            global_decoding_time_ns.load(.acquire),
            global_validation_time_ns.load(.acquire),
            global_jit_compilation_time_ns.load(.acquire),
            global_instantiation_time_ns.load(.acquire),
        });
    }

    pub fn exportPrometheusMetrics(self: *TelemetryManager, writer: anytype) !void {
        self.lock();
        const decoding_hist = self.decoding_hist;
        const validation_hist = self.validation_hist;
        const jit_hist = self.jit_hist;
        const instantiation_hist = self.instantiation_hist;
        self.unlock();

        try prometheus.global_metrics.render(writer);
        const PromLine = struct { name: []const u8, kind: []const u8, help: []const u8, val: u64 };
        const entries = [_]PromLine{
            .{ .name = "zygos_telemetry_decoding_time_ns_total", .kind = "counter", .help = "Cumulative WASM decoding time in ns", .val = global_decoding_time_ns.load(.acquire) },
            .{ .name = "zygos_telemetry_validation_time_ns_total", .kind = "counter", .help = "Cumulative WASM validation time in ns", .val = global_validation_time_ns.load(.acquire) },
            .{ .name = "zygos_telemetry_jit_compilation_time_ns_total", .kind = "counter", .help = "Cumulative JIT compilation time in ns", .val = global_jit_compilation_time_ns.load(.acquire) },
            .{ .name = "zygos_telemetry_instantiation_time_ns_total", .kind = "counter", .help = "Cumulative instantiation time in ns", .val = global_instantiation_time_ns.load(.acquire) },
            .{ .name = "zygos_telemetry_traps_total", .kind = "counter", .help = "Total structured traps observed", .val = self.traps_total.load(.acquire) },
            .{ .name = "zygos_telemetry_spans_recorded_total", .kind = "counter", .help = "Total OpenTelemetry spans finished", .val = self.spans_recorded_total.load(.acquire) },
            .{ .name = "zygos_telemetry_heap_peak_bytes", .kind = "gauge", .help = "Peak guest heap bytes recorded", .val = self.heap_peak_bytes.load(.acquire) },
            .{ .name = "zygos_telemetry_linear_memory_bytes", .kind = "gauge", .help = "Linear memory bytes recorded", .val = self.linear_mem_bytes.load(.acquire) },
        };
        for (entries) |e| {
            try writer.print("# HELP {s} {s}\n# TYPE {s} {s}\n{s} {d}\n", .{ e.name, e.help, e.name, e.kind, e.name, e.val });
        }
        try writer.print("# HELP zygos_telemetry_active_spans Currently open spans\n# TYPE zygos_telemetry_active_spans gauge\nzygos_telemetry_active_spans {d}\n", .{self.active_spans.load(.acquire)});

        try decoding_hist.renderPrometheus(writer, "zygos_telemetry_decoding_duration_ns", "Module decoding duration in nanoseconds");
        try validation_hist.renderPrometheus(writer, "zygos_telemetry_validation_duration_ns", "Module validation duration in nanoseconds");
        try jit_hist.renderPrometheus(writer, "zygos_telemetry_jit_duration_ns", "JIT compilation duration in nanoseconds");
        try instantiation_hist.renderPrometheus(writer, "zygos_telemetry_instantiation_duration_ns", "Module instantiation duration in nanoseconds");
    }

    pub fn formatHttpMetricsResponse(self: *TelemetryManager, allocator: std.mem.Allocator) ![]u8 {
        var body_writer = std.Io.Writer.Allocating.init(allocator);
        defer body_writer.deinit();
        try self.exportPrometheusMetrics(&body_writer.writer);
        const body = body_writer.written();

        var http_writer = std.Io.Writer.Allocating.init(allocator);
        errdefer http_writer.deinit();
        try http_writer.writer.print(
            "HTTP/1.1 200 OK\r\nContent-Type: text/plain; version=0.0.4; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
            .{body.len},
        );
        try http_writer.writer.writeAll(body);
        return http_writer.toOwnedSlice();
    }

    fn copyCStrZ(buf: *[256]u8, s: []const u8) [*:0]const u8 {
        const n = @min(s.len, buf.len - 1);
        @memcpy(buf[0..n], s[0..n]);
        buf[n] = 0;
        return @ptrCast(buf[0..n :0].ptr);
    }

    pub fn logInstanceCreate(self: *TelemetryManager, id: usize, name: []const u8) void {
        self.lock();
        self.instance_id = id;
        const hook_fn = self.hooks.on_instance_create;
        self.unlock();

        if (hook_fn) |cb| {
            var stack_buf: [256]u8 = undefined;
            if (name.len < stack_buf.len) {
                cb(id, copyCStrZ(&stack_buf, name));
            } else if (self.allocator.dupeSentinel(u8, name, 0)) |owned| {
                defer self.allocator.free(owned);
                cb(id, owned.ptr);
            } else |_| {
                cb(id, copyCStrZ(&stack_buf, name));
            }
        }
    }

    pub fn logInstanceDestroy(self: *TelemetryManager, id: usize) void {
        self.lock();
        const hook_fn = self.hooks.on_instance_destroy;
        self.unlock();

        if (hook_fn) |cb| cb(id);
    }

    pub fn formatTrapJson(self: *TelemetryManager, writer: anytype, pc: usize, code: u32, name: []const u8) !void {
        self.lock();
        const inst_id = self.instance_id;
        const trace_opt = self.active_trace;
        self.unlock();

        try writer.print(
            "{{\"evt\":\"trap\",\"timestamp_ns\":{d},\"instance_id\":{d},\"pc\":{d},\"code\":{d},\"name\":\"",
            .{ getNsTimestamp(), inst_id, pc, code },
        );
        try writeEscapedJson(writer, name);
        try writer.writeByte('"');
        if (trace_opt) |t| {
            var tp: [55]u8 = undefined;
            try writer.print(",\"traceparent\":\"{s}\"", .{t.formatTraceparent(&tp)});
        }
        try writer.writeByte('}');
    }

    pub fn logTrapStructured(self: *TelemetryManager, pc: usize, code: u32, name: []const u8) void {
        _ = self.traps_total.fetchAdd(1, .monotonic);
        prometheus.global_metrics.wasm_traps_total.inc();

        self.lock();
        const hook_fn = self.hooks.on_trap;
        const inst_id = self.instance_id;
        self.unlock();

        if (hook_fn) |cb| {
            var stack_buf: [256]u8 = undefined;
            if (name.len < stack_buf.len) {
                cb(inst_id, pc, copyCStrZ(&stack_buf, name));
            } else if (self.allocator.dupeSentinel(u8, name, 0)) |owned| {
                defer self.allocator.free(owned);
                cb(inst_id, pc, owned.ptr);
            } else |_| {
                cb(inst_id, pc, copyCStrZ(&stack_buf, name));
            }
        }

        if (comptime !builtin.is_test) {
            var json_writer = std.Io.Writer.Allocating.init(self.allocator);
            defer json_writer.deinit();
            if (self.formatTrapJson(&json_writer.writer, pc, code, name)) {
                std.debug.print("{s}\n", .{json_writer.written()});
            } else |_| {}
        }
    }

    pub fn recordHeapAlloc(self: *TelemetryManager, bytes: usize) void {
        var cur = self.heap_peak_bytes.load(.monotonic);
        while (bytes > cur) {
            if (self.heap_peak_bytes.cmpxchgWeak(cur, bytes, .acq_rel, .monotonic)) |actual| {
                cur = actual;
            } else break;
        }
        self.lock();
        const hook_fn = self.hooks.on_memory_peak;
        const inst_id = self.instance_id;
        self.unlock();

        if (hook_fn) |cb| cb(inst_id, bytes);
    }

    pub fn recordLinearMem(self: *TelemetryManager, bytes: usize) void {
        self.linear_mem_bytes.store(bytes, .release);
        self.lock();
        const hook_fn = self.hooks.on_memory_peak;
        const inst_id = self.instance_id;
        self.unlock();

        if (hook_fn) |cb| cb(inst_id, bytes);
    }

    pub fn recordDecodingTime(self: *TelemetryManager, ns: u64) void {
        self.lock();
        self.decoding_hist.record(ns);
        self.unlock();
        _ = global_decoding_time_ns.fetchAdd(@intCast(@min(ns, std.math.maxInt(usize))), .monotonic);
    }

    pub fn recordValidationTime(self: *TelemetryManager, ns: u64) void {
        self.lock();
        self.validation_hist.record(ns);
        self.unlock();
        _ = global_validation_time_ns.fetchAdd(@intCast(@min(ns, std.math.maxInt(usize))), .monotonic);
    }

    pub fn recordJitTime(self: *TelemetryManager, ns: u64) void {
        self.lock();
        self.jit_hist.record(ns);
        self.unlock();
        _ = global_jit_compilation_time_ns.fetchAdd(@intCast(@min(ns, std.math.maxInt(usize))), .monotonic);
    }

    pub fn recordInstantiationTime(self: *TelemetryManager, duration: u64) void {
        self.lock();
        self.instantiation_hist.record(duration);
        self.unlock();
        _ = global_instantiation_time_ns.fetchAdd(@intCast(@min(duration, std.math.maxInt(usize))), .monotonic);
    }
};

fn backgroundTelemetryWorker(manager_ptr: ?*anyopaque) void {
    const manager = @as(*TelemetryManager, @ptrCast(@alignCast(manager_ptr orelse return)));

    while (manager.background_running.load(.acquire)) {
        const epoch = manager.wake_epoch.load(.acquire);
        var processed_any = false;
        manager.drain_mutex.lock();
        {
            defer manager.drain_mutex.unlock();
            var read_val = manager.ring.read_idx.load(.acquire);
            const write_val = manager.ring.write_idx.load(.acquire);
            while ((write_val -% read_val) > 0) {
                switch (manager.drainOneReadySlot(read_val)) {
                    .consumed => {
                        read_val +%= 1;
                        processed_any = true;
                    },
                    .writing, .empty => break,
                }
            }
        }
        if (!processed_any and manager.background_running.load(.acquire)) {
            const read_now = manager.ring.read_idx.load(.acquire);
            const write_now = manager.ring.write_idx.load(.acquire);
            if ((write_now -% read_now) == 0 and manager.wake_epoch.load(.acquire) == epoch) {
                module_pkg.futexWait(&manager.wake_epoch, epoch);
            }
        }
    }
}
