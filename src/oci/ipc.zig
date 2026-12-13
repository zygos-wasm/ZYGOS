//! oci/ipc.zig - OCI Daemon IPC Protocols and Host Metrics Exporter
const std = @import("std");
const spec = @import("spec.zig");
const ContainerState = spec.ContainerState;

const active_instances = &spec.active_instances;
const cpu_time_ms = &spec.cpu_time_ms;
const allocated_bytes = &spec.allocated_bytes;
const active_connections = &spec.active_connections;
const traps_total = &spec.traps_total;

pub const MAX_IPC_MESSAGE_BYTES: usize = 64 * 1024;

pub const IpcRequest = struct {
    token: []const u8,
    cmd: []const u8,
    id: []const u8,
    bundle: ?[]const u8 = null,
    signal: ?[]const u8 = null,
};

pub const IpcResponse = struct {
    status: []const u8,
    error_msg: ?[]const u8 = null,
    state: ?ContainerState = null,
    metrics: ?[]const u8 = null,
};

pub const ParsedResponse = struct {
    value: IpcResponse,
    arena: *std.heap.ArenaAllocator,
    backing_allocator: std.mem.Allocator,
    pub fn deinit(self: *const @This()) void {
        self.arena.deinit();
        self.backing_allocator.destroy(self.arena);
    }
};

pub fn constantTimeTokenEql(provided: []const u8, expected: []const u8) bool {
    if (provided.len != expected.len) return false;
    if (expected.len == 32) {
        return std.crypto.timing_safe.eql([32]u8, provided[0..32].*, expected[0..32].*);
    }
    var diff: u8 = 0;
    for (provided, expected) |a, b| {
        diff |= a ^ b;
    }
    var acc = diff;
    asm volatile (""
        : [acc] "+r" (acc),
    );
    return acc == 0;
}

fn isCompleteJsonObject(buf: []const u8) bool {
    var i: usize = 0;
    while (i < buf.len and std.ascii.isWhitespace(buf[i])) : (i += 1) {}
    if (i >= buf.len or buf[i] != '{') return false;
    var depth: usize = 0;
    var in_string = false;
    var escaped = false;
    while (i < buf.len) : (i += 1) {
        const ch = buf[i];
        if (in_string) {
            if (escaped) {
                escaped = false;
            } else if (ch == '\\') {
                escaped = true;
            } else if (ch == '"') {
                in_string = false;
            }
        } else {
            if (ch == '"') {
                in_string = true;
            } else if (ch == '{') {
                depth += 1;
            } else if (ch == '}') {
                if (depth == 0) return false;
                depth -= 1;
                if (depth == 0) return true;
            }
        }
    }
    return false;
}

/// Reads a complete framed IPC JSON request (newline-delimited or complete JSON object),
/// handling fragmented TCP reads up to MAX_IPC_MESSAGE_BYTES.
pub fn readFramedRequest(allocator: std.mem.Allocator, conn: std.Io.net.Stream) ![]u8 {
    var msg = std.ArrayList(u8).empty;
    errdefer msg.deinit(allocator);

    var reader_buf: [4096]u8 = undefined;
    var reader = conn.reader(std.Options.debug_io, &reader_buf);
    var temp_buf: [1024]u8 = undefined;

    while (msg.items.len < MAX_IPC_MESSAGE_BYTES) {
        var slices = [_][]u8{&temp_buf};
        const bytes_read = reader.interface.readVec(&slices) catch |err| {
            if (err == error.EndOfStream) break;
            return err;
        };
        if (bytes_read == 0) break;
        const remaining = MAX_IPC_MESSAGE_BYTES - msg.items.len;
        if (bytes_read > remaining) return error.IpcMessageTooLarge;
        try msg.appendSlice(allocator, temp_buf[0..bytes_read]);

        if (std.mem.indexOfScalar(u8, msg.items, '\n')) |nl_idx| {
            msg.shrinkRetainingCapacity(nl_idx);
            break;
        }
        if (isCompleteJsonObject(msg.items)) {
            break;
        }
    }
    return msg.toOwnedSlice(allocator);
}

pub fn formatMetrics(writer: anytype) !void {
    try writer.print(
        \\# HELP zygos_active_instances Count of active sandboxed WebAssembly instances.
        \\# TYPE zygos_active_instances gauge
        \\zygos_active_instances {d}
        \\# HELP zygos_cpu_execution_time_ms Total execution time spent inside WebAssembly instructions.
        \\# TYPE zygos_cpu_execution_time_ms counter
        \\zygos_cpu_execution_time_ms {d}
        \\# HELP zygos_memory_allocated_bytes Virtual memory allocated for active linear memories.
        \\# TYPE zygos_memory_allocated_bytes gauge
        \\zygos_memory_allocated_bytes {d}
        \\# HELP zygos_network_connections_active Active virtual TCP/UDP network connections.
        \\# TYPE zygos_network_connections_active gauge
        \\zygos_network_connections_active {d}
        \\# HELP zygos_traps_total Accumulative count of guest traps triggered.
        \\# TYPE zygos_traps_total counter
        \\zygos_traps_total {d}
        \\
    , .{
        active_instances.load(.acquire),
        cpu_time_ms.load(.acquire),
        allocated_bytes.load(.acquire),
        active_connections.load(.acquire),
        traps_total.load(.acquire),
    });
}

pub fn writeAll(w: *std.Io.net.Stream.Writer, data: []const u8) !void {
    var index: usize = 0;
    while (index < data.len) {
        const slices = [_][]const u8{data[index..]};
        const n = try w.interface.writeVec(&slices);
        if (n == 0) return error.WriteFailed;
        index += n;
    }
}

fn sendIpcResponse(stream: std.Io.net.Stream, resp: IpcResponse) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var out = std.Io.Writer.Allocating.init(arena.allocator());
    defer out.deinit();
    try std.json.Stringify.value(resp, .{}, &out.writer);

    var writer = stream.writer(std.Options.debug_io, &.{});
    try writeAll(&writer, out.written());
    try writeAll(&writer, "\n");
}

pub fn sendIpcError(stream: std.Io.net.Stream, msg: []const u8) !void {
    try sendIpcResponse(stream, .{
        .status = "error",
        .error_msg = msg,
        .state = null,
        .metrics = null,
    });
}

pub fn sendIpcOk(stream: std.Io.net.Stream, state: ?ContainerState, metrics: ?[]const u8) !void {
    try sendIpcResponse(stream, .{
        .status = "ok",
        .error_msg = null,
        .state = state,
        .metrics = metrics,
    });
}

pub fn sleepMs(ms: u32) void {
    if (comptime @import("builtin").os.tag == .windows) {
        const win = struct {
            pub extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
        };
        win.Sleep(ms);
    } else {
        const c_nano = struct {
            pub extern "c" fn nanosleep(req: *const anyopaque, rem: ?*anyopaque) c_int;
        };
        const ts = extern struct { tv_sec: isize, tv_nsec: isize }{
            .tv_sec = @intCast(ms / 1000),
            .tv_nsec = @intCast((ms % 1000) * 1000000),
        };
        _ = c_nano.nanosleep(&ts, null);
    }
}

pub fn connectAndSend(
    allocator: std.mem.Allocator,
    port_str: []const u8,
    token_path: []const u8,
    cmd: []const u8,
    id: []const u8,
    bundle: ?[]const u8,
    signal: ?[]const u8,
) !ParsedResponse {
    const trimmed_port = std.mem.trim(u8, port_str, " \r\n");
    const port = try std.fmt.parseInt(u16, trimmed_port, 10);

    const token = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, token_path, allocator, std.Io.Limit.limited(128));
    defer allocator.free(token);

    const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
    const conn = try std.Io.net.IpAddress.connect(&address, std.Options.debug_io, .{ .mode = .stream });
    defer conn.close(std.Options.debug_io);

    const req = IpcRequest{
        .token = token,
        .cmd = cmd,
        .id = id,
        .bundle = bundle,
        .signal = signal,
    };

    var stream = std.Io.Writer.Allocating.init(allocator);
    defer stream.deinit();
    try std.json.Stringify.value(req, .{}, &stream.writer);

    var writer = conn.writer(std.Options.debug_io, &.{});
    try writeAll(&writer, stream.written());
    try writeAll(&writer, "\n");

    var read_buf = std.ArrayList(u8).empty;
    defer read_buf.deinit(allocator);

    var reader_buf: [4096]u8 = undefined;
    var reader = conn.reader(std.Options.debug_io, &reader_buf);
    var temp_buf: [1024]u8 = undefined;
    while (read_buf.items.len < MAX_IPC_MESSAGE_BYTES) {
        var slices = [_][]u8{&temp_buf};
        const bytes_read = reader.interface.readVec(&slices) catch |err| {
            if (err == error.EndOfStream) break;
            return err;
        };
        if (bytes_read == 0) break;
        const remaining = MAX_IPC_MESSAGE_BYTES - read_buf.items.len;
        if (bytes_read > remaining) return error.IpcMessageTooLarge;
        try read_buf.appendSlice(allocator, temp_buf[0..bytes_read]);
        if (std.mem.indexOfScalar(u8, read_buf.items, '\n')) |nl_idx| {
            read_buf.shrinkRetainingCapacity(nl_idx);
            break;
        }
    }

    const arena_ptr = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(arena_ptr);
    arena_ptr.* = std.heap.ArenaAllocator.init(allocator);
    errdefer arena_ptr.deinit();
    const arena_allocator = arena_ptr.allocator();

    const json_input = try arena_allocator.dupe(u8, read_buf.items);
    const resp_val = try std.json.parseFromSliceLeaky(IpcResponse, arena_allocator, json_input, .{ .ignore_unknown_fields = true });

    if (std.mem.eql(u8, resp_val.status, "error")) {
        const err_msg = resp_val.error_msg orelse "UnknownError";
        if (std.mem.eql(u8, err_msg, "SecurityViolationPathTraversal")) return error.SecurityViolationPathTraversal;
        if (std.mem.eql(u8, err_msg, "ExportNotFound")) return error.ExportNotFound;
        if (std.mem.eql(u8, err_msg, "FileNotFound")) return error.FileNotFound;
        if (std.mem.eql(u8, err_msg, "InvalidStatus")) return error.InvalidStatus;
        return error.IpcError;
    }

    return ParsedResponse{
        .value = resp_val,
        .arena = arena_ptr,
        .backing_allocator = allocator,
    };
}
