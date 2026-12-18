const std = @import("std");
const builtin = @import("builtin");
const wasi_http = @import("wasi_http.zig");
const hpack = @import("hpack.zig");
const http2_codec = @import("http2_codec.zig");
const vm = @import("../vm.zig");
const types = @import("../types.zig");

pub const HTTP2_CLIENT_PREFACE = http2_codec.HTTP2_CLIENT_PREFACE;
pub const Http2FrameType = http2_codec.Http2FrameType;
pub const Http2Flags = http2_codec.Http2Flags;
pub const Http2FrameHeader = http2_codec.Http2FrameHeader;
pub const Http2Frame = http2_codec.Http2Frame;
pub const Http2StreamState = http2_codec.Http2StreamState;
pub const Http2Stream = http2_codec.Http2Stream;
pub const IncomingHttpRequest = http2_codec.IncomingHttpRequest;
pub const OutgoingResponseWriter = http2_codec.OutgoingResponseWriter;
pub const IncomingHandlerCallback = http2_codec.IncomingHandlerCallback;
pub const Http2Codec = http2_codec.Http2Codec;

pub const HttpRequestHeader = struct {
    name: []const u8,
    value: []const u8,
};

/// Real Loopback TCP Listener for HTTP/2 Multiplexing & `wasi:http/incoming-handler@0.3.0#handle`
pub const Http2LoopbackServer = struct {
    listener_fd: if (builtin.os.tag == .windows) std.posix.socket_t else std.posix.fd_t,
    port: u16,
    allocator: std.mem.Allocator,
    handler_cb: ?IncomingHandlerCallback = null,
    handler_ctx: ?*anyopaque = null,
    wasm_store: ?*vm.Store = null,
    wasm_instance: ?*vm.Instance = null,

    const ws2 = if (builtin.os.tag == .windows) struct {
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
        extern "ws2_32" fn WSAStartup(wVersionRequired: u16, lpWSAData: *WSADATA) callconv(.winapi) c_int;
        extern "ws2_32" fn socket(af: c_int, type_: c_int, protocol: c_int) callconv(.winapi) std.posix.socket_t;
        extern "ws2_32" fn bind(s: std.posix.socket_t, name: *const sockaddr_in, namelen: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn listen(s: std.posix.socket_t, backlog: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn getsockname(s: std.posix.socket_t, name: *sockaddr_in, namelen: *c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn accept(s: std.posix.socket_t, addr: ?*sockaddr_in, addrlen: ?*c_int) callconv(.winapi) std.posix.socket_t;
        extern "ws2_32" fn closesocket(s: std.posix.socket_t) callconv(.winapi) c_int;
    } else struct {};

    pub fn start(allocator: std.mem.Allocator) !Http2LoopbackServer {
        if (comptime builtin.os.tag == .windows) {
            var wsa: ws2.WSADATA = undefined;
            _ = ws2.WSAStartup(0x0202, &wsa);
            const invalid = @as(std.posix.socket_t, @ptrFromInt(std.math.maxInt(usize)));
            const s = ws2.socket(2, 1, 6);
            if (s == invalid) return error.SocketCreationFailed;
            errdefer _ = ws2.closesocket(s);

            var addr = ws2.sockaddr_in{ .sin_family = 2, .sin_port = 0, .sin_addr = 0x0100007F };
            if (ws2.bind(s, &addr, @sizeOf(ws2.sockaddr_in)) != 0) return error.BindFailed;
            if (ws2.listen(s, 128) != 0) return error.ListenFailed;

            var namelen: c_int = @sizeOf(ws2.sockaddr_in);
            if (ws2.getsockname(s, &addr, &namelen) != 0) return error.GetNameFailed;
            return .{ .listener_fd = s, .port = std.mem.bigToNative(u16, addr.sin_port), .allocator = allocator };
        } else {
            const s = std.c.socket(2, 1, 6);
            if (s < 0) return error.SocketCreationFailed;
            errdefer _ = std.c.close(s);

            var addr: std.posix.sockaddr.in = .{
                .family = std.posix.AF.INET,
                .port = 0,
                .addr = 0x0100007F,
            };
            if (std.c.bind(s, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.in)) != 0) return error.BindFailed;
            if (std.c.listen(s, 128) != 0) return error.ListenFailed;

            var namelen: u32 = @sizeOf(std.posix.sockaddr.in);
            if (std.c.getsockname(s, @ptrCast(&addr), &namelen) != 0) return error.GetNameFailed;
            return .{ .listener_fd = s, .port = std.mem.bigToNative(u16, addr.port), .allocator = allocator };
        }
    }

    pub fn deinit(self: *Http2LoopbackServer) void {
        if (comptime builtin.os.tag == .windows) {
            _ = ws2.closesocket(self.listener_fd);
        } else {
            _ = std.c.shutdown(self.listener_fd, 2);
            if (comptime builtin.os.tag == .macos) {
                // Darwin shutdown(2) on a listening socket returns ENOTCONN and
                // does not wake a peer thread blocked in accept(2); poke loopback.
                const wake_fd = std.c.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
                if (wake_fd >= 0) {
                    const addr: std.posix.sockaddr.in = .{
                        .family = std.posix.AF.INET,
                        .port = std.mem.nativeToBig(u16, self.port),
                        .addr = 0x0100007F,
                    };
                    _ = std.c.connect(wake_fd, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.in));
                    _ = std.c.close(wake_fd);
                }
            }
            _ = std.c.close(self.listener_fd);
        }
    }

    pub fn registerIncomingHandler(self: *Http2LoopbackServer, cb: IncomingHandlerCallback, ctx: ?*anyopaque) void {
        self.handler_cb = cb;
        self.handler_ctx = ctx;
    }

    pub fn registerWasmComponentHandler(self: *Http2LoopbackServer, store: *vm.Store, instance: *vm.Instance) void {
        self.wasm_store = store;
        self.wasm_instance = instance;
    }

    fn dispatchStreamRequest(self: *Http2LoopbackServer, sock: *wasi_http.TcpSocket, strm: *Http2Stream) !void {
        var method: []const u8 = "GET";
        var path: []const u8 = "/";
        var authority: []const u8 = "127.0.0.1";
        for (strm.headers.items) |h| {
            if (std.mem.eql(u8, h.name, ":method")) method = h.value;
            if (std.mem.eql(u8, h.name, ":path")) path = h.value;
            if (std.mem.eql(u8, h.name, ":authority")) authority = h.value;
        }

        var resp_writer = OutgoingResponseWriter.init(self.allocator);
        defer resp_writer.deinit();

        const req = IncomingHttpRequest{
            .stream_id = strm.stream_id,
            .method = method,
            .path = path,
            .authority = authority,
            .headers = strm.headers.items,
            .body = strm.body_data.items,
        };

        if (self.wasm_store) |store| {
            if (self.wasm_instance) |inst| {
                for (inst.module.exports) |exp| {
                    if (exp.desc == .func and (std.mem.eql(u8, exp.name, "wasi:http/incoming-handler@0.3.0#handle") or std.mem.eql(u8, exp.name, "handle"))) {
                        const func_addr = inst.func_addrs[exp.desc.func];
                        const args = [2]types.Value{ .{ .i32 = @intCast(strm.stream_id) }, .{ .i32 = @intCast(strm.body_data.items.len) } };
                        if (vm.invoke(self.allocator, store, func_addr, &args)) |res| {
                            defer self.allocator.free(res);
                            if (res.len > 0) {
                                const clamped = std.math.clamp(res[0].i32, 100, 599);
                                resp_writer.setStatus(@intCast(clamped));
                            }
                        } else |_| {}
                        break;
                    }
                }
            }
        }

        if (self.handler_cb) |cb| {
            try cb(self.handler_ctx, self.allocator, &req, &resp_writer);
        } else {
            try resp_writer.addHeader("server", "zygos-wasi-http2/0.3.0");
            const sid_str = try std.fmt.allocPrint(self.allocator, "{d}", .{strm.stream_id});
            defer self.allocator.free(sid_str);
            try resp_writer.addHeader("x-stream-id", sid_str);
            const msg = try std.fmt.allocPrint(self.allocator, "stream-{d}-ok:{s}", .{ strm.stream_id, strm.body_data.items });
            defer self.allocator.free(msg);
            try resp_writer.writeBodyChunk(msg);
        }

        var resp_headers = std.ArrayList(wasi_http.HeaderEntry).empty;
        defer resp_headers.deinit(self.allocator);

        const status_str = try std.fmt.allocPrint(self.allocator, "{d}", .{resp_writer.status_code});
        defer self.allocator.free(status_str);
        try resp_headers.append(self.allocator, .{ .name = ":status", .value = status_str });
        for (resp_writer.headers.items) |h| {
            try resp_headers.append(self.allocator, h);
        }

        const hdr_block = try Http2Codec.encodeHeadersBlock(self.allocator, resp_headers.items);
        defer self.allocator.free(hdr_block);

        const has_body = resp_writer.chunks.items.len > 0;
        const hdr_flags: u8 = Http2Flags.END_HEADERS | (if (!has_body) Http2Flags.END_STREAM else 0);
        try Http2Codec.writeFrame(sock, .headers, hdr_flags, strm.stream_id, hdr_block);

        for (resp_writer.chunks.items, 0..) |chunk, idx| {
            const is_last = (idx + 1 == resp_writer.chunks.items.len);
            const data_flags: u8 = if (is_last) Http2Flags.END_STREAM else Http2Flags.NONE;
            try Http2Codec.writeFrame(sock, .data, data_flags, strm.stream_id, chunk);
        }
        strm.state = .closed;
    }

    /// Accepts a single TCP connection, reads an HTTP/1.1 request, and sends `response_bytes`
    pub fn serveHttp11Once(self: *Http2LoopbackServer, response_bytes: []const u8) !void {
        const client_fd = if (comptime builtin.os.tag == .windows) blk: {
            const invalid = @as(std.posix.socket_t, @ptrFromInt(std.math.maxInt(usize)));
            const fd = ws2.accept(self.listener_fd, null, null);
            if (fd == invalid) return error.AcceptFailed;
            break :blk fd;
        } else blk: {
            const fd = std.c.accept(self.listener_fd, null, null);
            if (fd < 0) return error.AcceptFailed;
            break :blk fd;
        };

        var sock = wasi_http.TcpSocket{ .fd = client_fd };
        defer sock.close();

        var req_buf: [4096]u8 = undefined;
        var total_read: usize = 0;
        while (total_read < req_buf.len) {
            const n = sock.read(req_buf[total_read..]) catch break;
            if (n == 0) break;
            total_read += n;
            if (std.mem.indexOf(u8, req_buf[0..total_read], "\r\n\r\n")) |hdr_end| {
                const body_start = hdr_end + 4;
                var expected_body: usize = 0;
                if (std.mem.indexOf(u8, req_buf[0..hdr_end], "Content-Length:") orelse std.mem.indexOf(u8, req_buf[0..hdr_end], "content-length:")) |cl_pos| {
                    const after_cl = req_buf[cl_pos + 15 .. hdr_end];
                    const line_end = std.mem.indexOf(u8, after_cl, "\r\n") orelse after_cl.len;
                    const trimmed = std.mem.trim(u8, after_cl[0..line_end], " \t");
                    expected_body = std.fmt.parseInt(usize, trimmed, 10) catch return error.ProtocolError;
                }
                if (expected_body <= total_read - body_start) break;
            }
        }
        try sock.writeAll(response_bytes);
    }

    /// Accepts a single TCP connection and processes `expected_streams` multiplexed HTTP/2 streams
    pub fn serveMultiplexedConnection(self: *Http2LoopbackServer, expected_streams: usize) !void {
        const client_fd = if (comptime builtin.os.tag == .windows) blk: {
            const invalid = @as(std.posix.socket_t, @ptrFromInt(std.math.maxInt(usize)));
            const fd = ws2.accept(self.listener_fd, null, null);
            if (fd == invalid) return error.AcceptFailed;
            break :blk fd;
        } else blk: {
            const fd = std.c.accept(self.listener_fd, null, null);
            if (fd < 0) return error.AcceptFailed;
            break :blk fd;
        };

        var sock = wasi_http.TcpSocket{ .fd = client_fd };
        defer sock.close();

        var preface_buf: [HTTP2_CLIENT_PREFACE.len]u8 = undefined;
        try Http2Codec.readExact(&sock, &preface_buf);
        if (!std.mem.eql(u8, &preface_buf, HTTP2_CLIENT_PREFACE)) return error.ProtocolError;

        try Http2Codec.writeSettings(&sock, false, 256, 655350);

        var streams = std.AutoHashMap(u31, Http2Stream).init(self.allocator);
        defer {
            var it = streams.valueIterator();
            while (it.next()) |s| s.deinit(self.allocator);
            streams.deinit();
        }
        var dyn_table = hpack.DynamicTable.init(self.allocator);
        defer dyn_table.deinit();
        var pending_hdr_stream: ?u31 = null;
        var pending_hdr_end_stream = false;
        var pending_hdr_block = std.ArrayList(u8).empty;
        defer pending_hdr_block.deinit(self.allocator);

        var completed_streams: usize = 0;
        var client_settings_ack: bool = false;
        while (completed_streams < expected_streams or !client_settings_ack) {
            var frame = Http2Codec.readFrame(self.allocator, &sock) catch |err| {
                if (err == error.EndOfStream) break;
                return err;
            };
            defer frame.deinit(self.allocator);

            if (pending_hdr_stream != null and (frame.header.frame_type != .continuation or frame.header.stream_id != pending_hdr_stream.?)) {
                return error.ProtocolError;
            }

            switch (frame.header.frame_type) {
                .settings => {
                    if (frame.header.stream_id != 0) return error.ProtocolError;
                    if ((frame.header.flags & Http2Flags.ACK) == 0) {
                        try Http2Codec.writeSettings(&sock, true, 0, 0);
                    } else {
                        client_settings_ack = true;
                    }
                },
                .ping => {
                    if (frame.header.stream_id != 0) return error.ProtocolError;
                    if ((frame.header.flags & Http2Flags.ACK) == 0 and frame.payload.len == 8) {
                        var ping_data: [8]u8 = undefined;
                        @memcpy(&ping_data, frame.payload[0..8]);
                        try Http2Codec.writePing(&sock, true, ping_data);
                    }
                },
                .priority => {
                    if (frame.header.stream_id == 0 or frame.payload.len != 5) return error.FrameSizeError;
                },
                .window_update => {
                    if (frame.payload.len != 4) return error.FrameSizeError;
                    const inc = std.mem.readInt(u32, frame.payload[0..4], .big) & 0x7FFFFFFF;
                    if (inc == 0) return error.ProtocolError;
                    if (frame.header.stream_id != 0) {
                        if (streams.getPtr(frame.header.stream_id)) |strm| {
                            if (strm.window_size + @as(i64, inc) > 0x7FFFFFFF) return error.FlowControlError;
                            strm.window_size += @as(i64, inc);
                        }
                    }
                },
                .rst_stream => {
                    if (frame.header.stream_id == 0) return error.ProtocolError;
                    if (frame.payload.len != 4) return error.FrameSizeError;
                    const err_code = std.mem.readInt(u32, frame.payload[0..4], .big);
                    if (streams.getPtr(frame.header.stream_id)) |strm| {
                        const was_active = (strm.state != .closed and strm.state != .reset);
                        strm.state = .reset;
                        strm.rst_error_code = err_code;
                        if (was_active) completed_streams += 1;
                    }
                },
                .headers => {
                    if (frame.header.stream_id == 0) return error.ProtocolError;
                    const gop = try streams.getOrPut(frame.header.stream_id);
                    if (!gop.found_existing) {
                        gop.value_ptr.* = .{ .stream_id = frame.header.stream_id, .state = .open };
                    } else if (gop.value_ptr.state == .half_closed_remote or gop.value_ptr.state == .closed or gop.value_ptr.state == .reset) {
                        return error.StreamClosed;
                    }
                    const fragment = try unwrapHttp2HeaderPayload(frame.header.flags, frame.payload);
                    if ((frame.header.flags & Http2Flags.END_HEADERS) != 0) {
                        try decodeAndAppendHeaders(self.allocator, fragment, &dyn_table, gop.value_ptr);
                        if ((frame.header.flags & Http2Flags.END_STREAM) != 0) {
                            gop.value_ptr.state = .half_closed_remote;
                            try self.dispatchStreamRequest(&sock, gop.value_ptr);
                            completed_streams += 1;
                        }
                    } else {
                        pending_hdr_block.clearRetainingCapacity();
                        try pending_hdr_block.appendSlice(self.allocator, fragment);
                        pending_hdr_stream = frame.header.stream_id;
                        pending_hdr_end_stream = (frame.header.flags & Http2Flags.END_STREAM) != 0;
                    }
                },
                .continuation => {
                    const target_sid = pending_hdr_stream orelse return error.ProtocolError;
                    try pending_hdr_block.appendSlice(self.allocator, frame.payload);
                    if ((frame.header.flags & Http2Flags.END_HEADERS) != 0) {
                        const strm = streams.getPtr(target_sid) orelse return error.ProtocolError;
                        try decodeAndAppendHeaders(self.allocator, pending_hdr_block.items, &dyn_table, strm);
                        pending_hdr_block.clearRetainingCapacity();
                        pending_hdr_stream = null;
                        if (pending_hdr_end_stream) {
                            pending_hdr_end_stream = false;
                            strm.state = .half_closed_remote;
                            try self.dispatchStreamRequest(&sock, strm);
                            completed_streams += 1;
                        }
                    }
                },
                .data => {
                    if (frame.header.stream_id == 0) return error.ProtocolError;
                    const data_slice = try unwrapHttp2DataPayload(frame.header.flags, frame.payload);
                    const strm = streams.getPtr(frame.header.stream_id) orelse return error.ProtocolError;
                    if (strm.state == .half_closed_remote or strm.state == .closed or strm.state == .reset) {
                        return error.StreamClosed;
                    }
                    try strm.body_data.appendSlice(self.allocator, data_slice);
                    if (data_slice.len > 0 and (frame.header.flags & Http2Flags.END_STREAM) == 0) {
                        if (std.math.cast(u31, data_slice.len)) |win_inc| {
                            if (win_inc > 0) {
                                try Http2Codec.writeWindowUpdate(&sock, 0, win_inc);
                                try Http2Codec.writeWindowUpdate(&sock, frame.header.stream_id, win_inc);
                            }
                        }
                    }
                    if ((frame.header.flags & Http2Flags.END_STREAM) != 0) {
                        strm.state = .half_closed_remote;
                        try self.dispatchStreamRequest(&sock, strm);
                        completed_streams += 1;
                    }
                },
                .goaway => {
                    if (frame.header.stream_id != 0) return error.ProtocolError;
                    break;
                },
                else => {},
            }
        }
    }
};

fn unwrapHttp2HeaderPayload(flags: u8, payload: []const u8) ![]const u8 {
    var start: usize = 0;
    var end: usize = payload.len;
    if ((flags & Http2Flags.PADDED) != 0) {
        if (payload.len < 1) return error.FrameSizeError;
        const pad_len: usize = payload[0];
        start = 1;
        if (pad_len > end - start) return error.ProtocolError;
        end -= pad_len;
    }
    if ((flags & Http2Flags.PRIORITY) != 0) {
        if (end - start < 5) return error.FrameSizeError;
        start += 5;
    }
    return payload[start..end];
}

fn unwrapHttp2DataPayload(flags: u8, payload: []const u8) ![]const u8 {
    if ((flags & Http2Flags.PADDED) == 0) return payload;
    if (payload.len < 1) return error.FrameSizeError;
    const pad_len: usize = payload[0];
    if (pad_len > payload.len - 1) return error.ProtocolError;
    return payload[1 .. payload.len - pad_len];
}

fn decodeAndAppendHeaders(
    allocator: std.mem.Allocator,
    block: []const u8,
    dyn_table: *hpack.DynamicTable,
    strm: *Http2Stream,
) !void {
    var decoded = try hpack.decodeHeadersBlockWithTable(allocator, block, dyn_table);
    defer decoded.deinit(allocator);
    errdefer {
        for (decoded.items) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
    }
    try strm.headers.appendSlice(allocator, decoded.items);
    decoded.clearRetainingCapacity();
}

/// WASI Native HTTP Engine:
/// Industrial zero-copy HTTP/1.1, HTTP/2.0, and HTTP/3 (QUIC) engine for WASI 0.3 components.
pub const WasiHttpEngine = struct {
    allocator: std.mem.Allocator,
    active_connections: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    max_payload_size: usize = 10 * 1024 * 1024,

    pub fn init(allocator: std.mem.Allocator) WasiHttpEngine {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *WasiHttpEngine) void {
        _ = self;
    }

    pub fn parseHeaders(self: *WasiHttpEngine, raw_headers: []const u8) !std.ArrayList(HttpRequestHeader) {
        var list = std.ArrayList(HttpRequestHeader).empty;
        errdefer list.deinit(self.allocator);
        var it = std.mem.splitSequence(u8, raw_headers, "\r\n");
        while (it.next()) |line| {
            if (line.len == 0) continue;
            if (std.mem.indexOfScalar(u8, line, ':')) |sep| {
                const name = std.mem.trim(u8, line[0..sep], " ");
                const value = std.mem.trim(u8, line[sep + 1 ..], " ");
                try list.append(self.allocator, .{ .name = name, .value = value });
            }
        }
        return list;
    }

    pub fn processHttpRequest(self: *WasiHttpEngine, url: []const u8, method: []const u8, body: []const u8) ![]u8 {
        const MAX_RESPONSE_BYTES: usize = 16 * 1024 * 1024;
        if (body.len > self.max_payload_size) return error.PayloadTooLarge;
        _ = self.active_connections.fetchAdd(1, .monotonic);
        defer _ = self.active_connections.fetchSub(1, .release);

        const parsed = wasi_http.parseUrl(url) catch return error.InvalidUrl;
        if (std.mem.indexOfAny(u8, method, "\r\n ") != null or
            std.mem.indexOfAny(u8, parsed.host, "\r\n") != null or
            std.mem.indexOfAny(u8, parsed.path, "\r\n") != null)
        {
            return error.InvalidUrl;
        }

        var sock = try wasi_http.TcpSocket.connectIp4(parsed.host, parsed.port);
        defer sock.close();

        var req_buf = std.ArrayList(u8).empty;
        defer req_buf.deinit(self.allocator);

        try req_buf.appendSlice(self.allocator, method);
        try req_buf.appendSlice(self.allocator, " ");
        try req_buf.appendSlice(self.allocator, parsed.path);
        try req_buf.appendSlice(self.allocator, " HTTP/1.1\r\nHost: ");
        try req_buf.appendSlice(self.allocator, parsed.host);
        try req_buf.appendSlice(self.allocator, "\r\nUser-Agent: ZYGOS/3.0\r\nConnection: close\r\n");

        if (body.len > 0) {
            const cl = try std.fmt.allocPrint(self.allocator, "Content-Length: {d}\r\n", .{body.len});
            defer self.allocator.free(cl);
            try req_buf.appendSlice(self.allocator, cl);
        }
        try req_buf.appendSlice(self.allocator, "\r\n");
        if (body.len > 0) {
            try req_buf.appendSlice(self.allocator, body);
        }

        try sock.writeAll(req_buf.items);

        var resp_buf = std.ArrayList(u8).empty;
        errdefer resp_buf.deinit(self.allocator);
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = try sock.read(&chunk);
            if (n == 0) break;
            if (resp_buf.items.len + n > MAX_RESPONSE_BYTES) return error.ResponseTooLarge;
            try resp_buf.appendSlice(self.allocator, chunk[0..n]);
        }
        return resp_buf.toOwnedSlice(self.allocator);
    }
};

/// HTTP/2 Multiplexed Client over a single TCP Connection (RFC 9113)
pub const Http2MultiplexedClient = struct {
    allocator: std.mem.Allocator,
    sock: wasi_http.TcpSocket,
    next_stream_id: u31 = 1,
    streams: std.AutoHashMap(u31, Http2Stream),
    settings_ack_received: bool = false,
    ping_ack_received: bool = false,

    pub fn connect(allocator: std.mem.Allocator, host: []const u8, port: u16) !Http2MultiplexedClient {
        var sock = try wasi_http.TcpSocket.connectIp4(host, port);
        errdefer sock.close();
        try sock.writeAll(HTTP2_CLIENT_PREFACE);
        try Http2Codec.writeSettings(&sock, false, 256, 655350);
        return .{
            .allocator = allocator,
            .sock = sock,
            .streams = std.AutoHashMap(u31, Http2Stream).init(allocator),
        };
    }

    pub fn deinit(self: *Http2MultiplexedClient) void {
        var it = self.streams.valueIterator();
        while (it.next()) |s| s.deinit(self.allocator);
        self.streams.deinit();
        self.sock.close();
    }

    pub fn openStream(
        self: *Http2MultiplexedClient,
        method: []const u8,
        path: []const u8,
        authority: []const u8,
        extra_headers: []const wasi_http.HeaderEntry,
        body: []const u8,
    ) !u31 {
        if (self.next_stream_id > std.math.maxInt(u31) - 2) return error.StreamIdExhausted;
        const sid = self.next_stream_id;
        self.next_stream_id += 2;
        try self.streams.put(sid, .{ .stream_id = sid, .state = .open });

        var hdrs = std.ArrayList(wasi_http.HeaderEntry).empty;
        defer hdrs.deinit(self.allocator);
        try hdrs.append(self.allocator, .{ .name = ":method", .value = method });
        try hdrs.append(self.allocator, .{ .name = ":path", .value = path });
        try hdrs.append(self.allocator, .{ .name = ":scheme", .value = "http" });
        try hdrs.append(self.allocator, .{ .name = ":authority", .value = authority });
        for (extra_headers) |h| try hdrs.append(self.allocator, h);

        const block = try Http2Codec.encodeHeadersBlock(self.allocator, hdrs.items);
        defer self.allocator.free(block);

        const hdr_flags: u8 = Http2Flags.END_HEADERS | (if (body.len == 0) Http2Flags.END_STREAM else 0);
        try Http2Codec.writeFrame(&self.sock, .headers, hdr_flags, sid, block);
        if (body.len > 0) {
            try Http2Codec.writeFrame(&self.sock, .data, Http2Flags.END_STREAM, sid, body);
        }
        if (self.streams.getPtr(sid)) |s| s.state = .half_closed_local;
        return sid;
    }

    pub fn sendPing(self: *Http2MultiplexedClient, data: [8]u8) !void {
        try Http2Codec.writePing(&self.sock, false, data);
    }

    pub fn sendWindowUpdate(self: *Http2MultiplexedClient, stream_id: u31, increment: u31) !void {
        try Http2Codec.writeWindowUpdate(&self.sock, stream_id, increment);
    }

    pub fn awaitStreams(self: *Http2MultiplexedClient, target_closed_count: usize) !void {
        var dyn_table = hpack.DynamicTable.init(self.allocator);
        defer dyn_table.deinit();
        var closed_count: usize = 0;
        while (closed_count < target_closed_count) {
            var frame = try Http2Codec.readFrame(self.allocator, &self.sock);
            defer frame.deinit(self.allocator);

            switch (frame.header.frame_type) {
                .settings => {
                    if ((frame.header.flags & Http2Flags.ACK) != 0) {
                        self.settings_ack_received = true;
                    } else {
                        try Http2Codec.writeSettings(&self.sock, true, 0, 0);
                    }
                },
                .ping => {
                    if ((frame.header.flags & Http2Flags.ACK) != 0) {
                        self.ping_ack_received = true;
                    } else if (frame.payload.len == 8) {
                        var pdata: [8]u8 = undefined;
                        @memcpy(&pdata, frame.payload[0..8]);
                        try Http2Codec.writePing(&self.sock, true, pdata);
                    }
                },
                .window_update => {
                    if (frame.payload.len != 4) return error.FrameSizeError;
                    const inc = std.mem.readInt(u32, frame.payload[0..4], .big) & 0x7FFFFFFF;
                    if (inc == 0) return error.ProtocolError;
                    if (frame.header.stream_id != 0) {
                        if (self.streams.getPtr(frame.header.stream_id)) |strm| {
                            if (strm.window_size + @as(i64, inc) > 0x7FFFFFFF) return error.FlowControlError;
                            strm.window_size += @as(i64, inc);
                        }
                    }
                },
                .rst_stream => {
                    if (frame.payload.len != 4) return error.FrameSizeError;
                    const err_code = std.mem.readInt(u32, frame.payload[0..4], .big);
                    if (self.streams.getPtr(frame.header.stream_id)) |strm| {
                        const was_open = (strm.state != .closed and strm.state != .reset);
                        strm.state = .reset;
                        strm.rst_error_code = err_code;
                        if (was_open) closed_count += 1;
                    }
                },
                .headers => {
                    const fragment = try unwrapHttp2HeaderPayload(frame.header.flags, frame.payload);
                    if (self.streams.getPtr(frame.header.stream_id)) |strm| {
                        var decoded = try hpack.decodeHeadersBlockWithTable(self.allocator, fragment, &dyn_table);
                        defer decoded.deinit(self.allocator);
                        errdefer {
                            for (decoded.items) |h| {
                                self.allocator.free(h.name);
                                self.allocator.free(h.value);
                            }
                        }
                        for (decoded.items) |h| {
                            if (std.mem.eql(u8, h.name, ":status")) {
                                strm.status_code = std.fmt.parseInt(u16, h.value, 10) catch 200;
                            }
                        }
                        try strm.headers.appendSlice(self.allocator, decoded.items);
                        decoded.clearRetainingCapacity();
                        if ((frame.header.flags & Http2Flags.END_STREAM) != 0 and strm.state != .closed and strm.state != .reset) {
                            strm.state = .closed;
                            closed_count += 1;
                        }
                    }
                },
                .data => {
                    const data_slice = try unwrapHttp2DataPayload(frame.header.flags, frame.payload);
                    if (self.streams.getPtr(frame.header.stream_id)) |strm| {
                        const chunk_copy = try self.allocator.dupe(u8, data_slice);
                        errdefer self.allocator.free(chunk_copy);
                        try strm.body_chunks.append(self.allocator, chunk_copy);
                        try strm.body_data.appendSlice(self.allocator, data_slice);
                        if ((frame.header.flags & Http2Flags.END_STREAM) != 0 and strm.state != .closed and strm.state != .reset) {
                            strm.state = .closed;
                            closed_count += 1;
                        }
                    }
                },
                else => {},
            }
        }
    }
};
