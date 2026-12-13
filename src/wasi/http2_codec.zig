const std = @import("std");
const wasi_http = @import("wasi_http.zig");
pub const hpack = @import("hpack.zig");

pub const HTTP2_CLIENT_PREFACE = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";

/// RFC 9113 HTTP/2 Frame Types
pub const Http2FrameType = enum(u8) {
    data = 0x0,
    headers = 0x1,
    priority = 0x2,
    rst_stream = 0x3,
    settings = 0x4,
    push_promise = 0x5,
    ping = 0x6,
    goaway = 0x7,
    window_update = 0x8,
    continuation = 0x9,
    _,
};

pub const Http2Flags = struct {
    pub const NONE: u8 = 0x0;
    pub const END_STREAM: u8 = 0x1;
    pub const ACK: u8 = 0x1;
    pub const END_HEADERS: u8 = 0x4;
    pub const PADDED: u8 = 0x8;
    pub const PRIORITY: u8 = 0x20;
};

/// 9-Byte HTTP/2 Frame Header (RFC 9113 Section 4.1)
pub const Http2FrameHeader = struct {
    length: u24,
    frame_type: Http2FrameType,
    flags: u8,
    stream_id: u31,

    pub fn encode(self: Http2FrameHeader, out: *[9]u8) void {
        out[0] = @intCast((self.length >> 16) & 0xFF);
        out[1] = @intCast((self.length >> 8) & 0xFF);
        out[2] = @intCast(self.length & 0xFF);
        out[3] = @backingInt(self.frame_type);
        out[4] = self.flags;
        std.mem.writeInt(u32, out[5..9], @as(u32, self.stream_id), .big);
    }

    pub fn decode(in: *const [9]u8) Http2FrameHeader {
        const len: u24 = (@as(u24, in[0]) << 16) | (@as(u24, in[1]) << 8) | @as(u24, in[2]);
        const raw_sid = std.mem.readInt(u32, in[5..9], .big) & 0x7FFFFFFF;
        return .{
            .length = len,
            .frame_type = @fromBackingInt(@intCast(in[3])),
            .flags = in[4],
            .stream_id = @intCast(raw_sid),
        };
    }
};

pub const Http2Frame = struct {
    header: Http2FrameHeader,
    payload: []u8,

    pub fn deinit(self: *Http2Frame, allocator: std.mem.Allocator) void {
        allocator.free(self.payload);
    }
};

pub const Http2StreamState = enum {
    idle,
    open,
    half_closed_local,
    half_closed_remote,
    closed,
    reset,
};

pub const Http2Stream = struct {
    stream_id: u31,
    state: Http2StreamState = .idle,
    status_code: u16 = 200,
    headers: std.ArrayList(wasi_http.HeaderEntry) = .empty,
    body_chunks: std.ArrayList([]u8) = .empty,
    body_data: std.ArrayList(u8) = .empty,
    window_size: i64 = 65535,
    rst_error_code: ?u32 = null,

    pub fn deinit(self: *Http2Stream, allocator: std.mem.Allocator) void {
        for (self.headers.items) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        self.headers.deinit(allocator);
        for (self.body_chunks.items) |c| {
            allocator.free(c);
        }
        self.body_chunks.deinit(allocator);
        self.body_data.deinit(allocator);
    }
};

pub const IncomingHttpRequest = struct {
    stream_id: u31,
    method: []const u8,
    path: []const u8,
    authority: []const u8,
    headers: []const wasi_http.HeaderEntry,
    body: []const u8,
};

pub const OutgoingResponseWriter = struct {
    allocator: std.mem.Allocator,
    status_code: u16 = 200,
    headers: std.ArrayList(wasi_http.HeaderEntry) = .empty,
    chunks: std.ArrayList([]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) OutgoingResponseWriter {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *OutgoingResponseWriter) void {
        for (self.headers.items) |h| {
            self.allocator.free(h.name);
            self.allocator.free(h.value);
        }
        self.headers.deinit(self.allocator);
        for (self.chunks.items) |c| {
            self.allocator.free(c);
        }
        self.chunks.deinit(self.allocator);
    }

    pub fn setStatus(self: *OutgoingResponseWriter, status: u16) void {
        self.status_code = status;
    }

    pub fn addHeader(self: *OutgoingResponseWriter, name: []const u8, value: []const u8) !void {
        const n = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(n);
        const v = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(v);
        try self.headers.append(self.allocator, .{ .name = n, .value = v });
    }

    pub fn writeBodyChunk(self: *OutgoingResponseWriter, chunk: []const u8) !void {
        const c = try self.allocator.dupe(u8, chunk);
        errdefer self.allocator.free(c);
        try self.chunks.append(self.allocator, c);
    }

    pub fn encodeChunkedHttp11Body(self: *const OutgoingResponseWriter, allocator: std.mem.Allocator) ![]u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);
        for (self.chunks.items) |c| {
            const line = try std.fmt.allocPrint(allocator, "{x}\r\n{s}\r\n", .{ c.len, c });
            defer allocator.free(line);
            try out.appendSlice(allocator, line);
        }
        try out.appendSlice(allocator, "0\r\n\r\n");
        return out.toOwnedSlice(allocator);
    }
};

pub const IncomingHandlerCallback = *const fn (
    ctx: ?*anyopaque,
    allocator: std.mem.Allocator,
    req: *const IncomingHttpRequest,
    resp: *OutgoingResponseWriter,
) anyerror!void;

/// HTTP/2 Frame Encoding & Decoding Codec
pub const Http2Codec = struct {
    pub const HTTP2_CLIENT_PREFACE: []const u8 = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";
    pub const MAX_FRAME_SIZE: u24 = 1024 * 1024;

    pub fn writeFrame(sock: *wasi_http.TcpSocket, frame_type: Http2FrameType, flags: u8, stream_id: u31, payload: []const u8) !void {
        if (payload.len > 0xFFFFFF) return error.FrameSizeError;
        var hdr_bytes: [9]u8 = undefined;
        const hdr = Http2FrameHeader{
            .length = @intCast(payload.len),
            .frame_type = frame_type,
            .flags = flags,
            .stream_id = stream_id,
        };
        hdr.encode(&hdr_bytes);
        try sock.writeAll(&hdr_bytes);
        if (payload.len > 0) {
            try sock.writeAll(payload);
        }
    }

    pub fn readExact(sock: *wasi_http.TcpSocket, out: []u8) !void {
        var offset: usize = 0;
        while (offset < out.len) {
            const n = try sock.read(out[offset..]);
            if (n == 0) return error.EndOfStream;
            offset += n;
        }
    }

    pub fn readFrame(allocator: std.mem.Allocator, sock: *wasi_http.TcpSocket) !Http2Frame {
        var hdr_bytes: [9]u8 = undefined;
        try readExact(sock, &hdr_bytes);
        const hdr = Http2FrameHeader.decode(&hdr_bytes);
        if (hdr.length > MAX_FRAME_SIZE) return error.FrameSizeError;
        const payload = try allocator.alloc(u8, hdr.length);
        errdefer allocator.free(payload);
        if (hdr.length > 0) {
            try readExact(sock, payload);
        }
        return .{ .header = hdr, .payload = payload };
    }

    pub fn encodeHeadersBlock(allocator: std.mem.Allocator, headers: []const wasi_http.HeaderEntry) ![]u8 {
        return hpack.encodeHeadersBlock(allocator, headers);
    }

    pub fn decodeHeadersBlock(allocator: std.mem.Allocator, block: []const u8) !std.ArrayList(wasi_http.HeaderEntry) {
        return hpack.decodeHeadersBlock(allocator, block);
    }

    pub fn writeSettings(sock: *wasi_http.TcpSocket, ack: bool, max_streams: u32, initial_window: u32) !void {
        if (ack) {
            try writeFrame(sock, .settings, Http2Flags.ACK, 0, &.{});
            return;
        }
        var payload: [12]u8 = undefined;
        std.mem.writeInt(u16, payload[0..2], 0x3, .big);
        std.mem.writeInt(u32, payload[2..6], max_streams, .big);
        std.mem.writeInt(u16, payload[6..8], 0x4, .big);
        std.mem.writeInt(u32, payload[8..12], initial_window, .big);
        try writeFrame(sock, .settings, Http2Flags.NONE, 0, &payload);
    }

    pub fn writePing(sock: *wasi_http.TcpSocket, ack: bool, data: [8]u8) !void {
        try writeFrame(sock, .ping, if (ack) Http2Flags.ACK else Http2Flags.NONE, 0, &data);
    }

    pub fn writeWindowUpdate(sock: *wasi_http.TcpSocket, stream_id: u31, increment: u31) !void {
        var payload: [4]u8 = undefined;
        std.mem.writeInt(u32, &payload, @as(u32, increment), .big);
        try writeFrame(sock, .window_update, Http2Flags.NONE, stream_id, &payload);
    }

    pub fn writeRstStream(sock: *wasi_http.TcpSocket, stream_id: u31, error_code: u32) !void {
        var payload: [4]u8 = undefined;
        std.mem.writeInt(u32, &payload, error_code, .big);
        try writeFrame(sock, .rst_stream, Http2Flags.NONE, stream_id, &payload);
    }
};
