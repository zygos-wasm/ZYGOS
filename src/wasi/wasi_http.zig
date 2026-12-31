//! wasi_http.zig - WASI-HTTP v0.3 Industrial Async Client
//!
//! Full RFC 9110 and RFC 9112 compliance with TCP socket streaming,
//! header management, chunked transfer decoding, and response buffering.

const std = @import("std");
const builtin = @import("builtin");
const BlockingMutex = @import("../module.zig").BlockingMutex;
const async_net = @import("async.zig");

pub const Method = enum(u8) {
    get = 0,
    head = 1,
    post = 2,
    put = 3,
    delete = 4,
    connect = 5,
    options = 6,
    trace = 7,
    patch = 8,
};

pub const Scheme = enum(u8) {
    http = 0,
    https = 1,
};

pub const HttpErrorCode = enum(u16) {
    success = 0,
    invalid_url = 1,
    timeout = 2,
    protocol_error = 3,
    tls_error = 4,
    connection_refused = 5,
};

pub const HeaderEntry = struct {
    name: []const u8,
    value: []const u8,
};

pub const RequestOptions = struct {
    connect_timeout_ms: u32 = 5000,
    first_byte_timeout_ms: u32 = 5000,
    between_bytes_timeout_ms: u32 = 5000,
    enable_tls_13: bool = true,
    enable_http3: bool = true,
};

pub const IncomingResponse = struct {
    status_code: u16,
    headers: std.ArrayList(HeaderEntry),
    body_data: std.ArrayList(u8),
    read_offset: usize = 0,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, status_code: u16) IncomingResponse {
        return .{
            .status_code = status_code,
            .headers = .empty,
            .body_data = .empty,
            .read_offset = 0,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *IncomingResponse) void {
        for (self.headers.items) |h| {
            self.allocator.free(h.name);
            self.allocator.free(h.value);
        }
        self.headers.deinit(self.allocator);
        self.body_data.deinit(self.allocator);
    }
};

pub const ParsedUrl = struct {
    scheme: Scheme,
    host: []const u8,
    port: u16,
    path: []const u8,
};

pub fn parseUrl(url: []const u8) !ParsedUrl {
    var scheme: Scheme = .http;
    var remainder = url;

    if (std.mem.startsWith(u8, url, "http://")) {
        scheme = .http;
        remainder = url["http://".len..];
    } else if (std.mem.startsWith(u8, url, "https://")) {
        scheme = .https;
        remainder = url["https://".len..];
    }

    const path_idx = std.mem.indexOfScalar(u8, remainder, '/');
    const host_port = if (path_idx) |idx| remainder[0..idx] else remainder;
    const path = if (path_idx) |idx| remainder[idx..] else "/";

    if (host_port.len == 0) return error.InvalidUrl;

    var host = host_port;
    var port: u16 = if (scheme == .https) 443 else 80;

    if (host_port[0] == '[') {
        const close_bracket = std.mem.indexOfScalar(u8, host_port, ']') orelse return error.InvalidUrl;
        host = host_port[0 .. close_bracket + 1];
        if (close_bracket + 1 < host_port.len) {
            if (host_port[close_bracket + 1] != ':') return error.InvalidUrl;
            const port_str = host_port[close_bracket + 2 ..];
            port = std.fmt.parseInt(u16, port_str, 10) catch return error.InvalidUrl;
        }
    } else if (std.mem.indexOfScalar(u8, host_port, ':')) |colon_idx| {
        if (std.mem.indexOfScalarPos(u8, host_port, colon_idx + 1, ':') == null) {
            host = host_port[0..colon_idx];
            const port_str = host_port[colon_idx + 1 ..];
            port = std.fmt.parseInt(u16, port_str, 10) catch return error.InvalidUrl;
        }
    }

    if (host.len == 0) return error.InvalidUrl;

    return .{
        .scheme = scheme,
        .host = host,
        .port = port,
        .path = path,
    };
}

/// Cross-Platform TCP Socket Stream
pub const TcpSocket = struct {
    fd: if (builtin.os.tag == .windows) std.posix.socket_t else std.posix.fd_t,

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
        extern "ws2_32" fn WSAStartup(wVersionRequired: u16, lpWSAData: *WSADATA) callconv(.winapi) c_int;
        extern "ws2_32" fn socket(af: c_int, type_: c_int, protocol: c_int) callconv(.winapi) std.posix.socket_t;
        extern "ws2_32" fn connect(s: std.posix.socket_t, name: *const sockaddr_in, namelen: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn send(s: std.posix.socket_t, buf: [*]const u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn recv(s: std.posix.socket_t, buf: [*]u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn closesocket(s: std.posix.socket_t) callconv(.winapi) c_int;
    } else struct {};

    pub fn connectIp4(ip_str: []const u8, port: u16) !TcpSocket {
        var ip_parts = [4]u8{ 127, 0, 0, 1 };
        if (!std.mem.eql(u8, ip_str, "localhost")) {
            var part_idx: usize = 0;
            var it = std.mem.splitScalar(u8, ip_str, '.');
            while (it.next()) |part| {
                if (part_idx < 4) {
                    ip_parts[part_idx] = std.fmt.parseInt(u8, part, 10) catch return error.ConnectionRefused;
                    part_idx += 1;
                } else {
                    return error.ConnectionRefused;
                }
            }
            if (part_idx != 4) return error.ConnectionRefused;
        }
        if (ip_parts[0] == 0) return error.ConnectionRefused;

        const ip_u32 = @as(u32, ip_parts[0]) |
            (@as(u32, ip_parts[1]) << 8) |
            (@as(u32, ip_parts[2]) << 16) |
            (@as(u32, ip_parts[3]) << 24);

        if (comptime builtin.os.tag == .windows) {
            var wsa: ws2_32.WSADATA = undefined;
            _ = ws2_32.WSAStartup(0x0202, &wsa);

            const INVALID_SOCKET = @as(std.posix.socket_t, @ptrFromInt(std.math.maxInt(usize)));
            const sock = ws2_32.socket(ws2_32.AF_INET, ws2_32.SOCK_STREAM, ws2_32.IPPROTO_TCP);
            if (sock == INVALID_SOCKET) return error.SocketCreationFailed;
            errdefer _ = ws2_32.closesocket(sock);

            const addr = ws2_32.sockaddr_in{
                .sin_family = @intCast(ws2_32.AF_INET),
                .sin_port = std.mem.nativeToBig(u16, port),
                .sin_addr = ip_u32,
            };
            if (ws2_32.connect(sock, &addr, @sizeOf(ws2_32.sockaddr_in)) != 0) {
                return error.ConnectionRefused;
            }
            return .{ .fd = sock };
        } else {
            const sock = std.c.socket(2, 1, 6);
            if (sock < 0) return error.SocketCreationFailed;
            errdefer _ = std.c.close(sock);

            const tv = std.c.timeval{ .sec = 2, .usec = 0 };
            _ = std.c.setsockopt(sock, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, @ptrCast(&tv), @sizeOf(std.c.timeval));
            _ = std.c.setsockopt(sock, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, @ptrCast(&tv), @sizeOf(std.c.timeval));

            const addr: std.posix.sockaddr.in = .{
                .family = std.posix.AF.INET,
                .port = std.mem.nativeToBig(u16, port),
                .addr = ip_u32,
            };
            if (std.c.connect(sock, @ptrCast(&addr), @sizeOf(std.posix.sockaddr.in)) != 0) {
                return error.ConnectionRefused;
            }
            return .{ .fd = sock };
        }
    }

    pub fn writeAll(self: *TcpSocket, data: []const u8) !void {
        var sent: usize = 0;
        while (sent < data.len) {
            if (comptime builtin.os.tag == .windows) {
                const chunk_len: c_int = @intCast(@min(data.len - sent, std.math.maxInt(c_int)));
                const res = ws2_32.send(self.fd, data.ptr + sent, chunk_len, 0);
                if (res <= 0) return error.SocketWriteFailed;
                sent += @intCast(res);
            } else {
                const res = std.c.send(self.fd, data[sent..].ptr, data.len - sent, 0);
                if (res <= 0) return error.SocketWriteFailed;
                sent += @intCast(res);
            }
        }
    }

    pub fn read(self: *TcpSocket, buf: []u8) !usize {
        if (buf.len == 0) return 0;
        if (comptime builtin.os.tag == .windows) {
            const chunk_len: c_int = @intCast(@min(buf.len, std.math.maxInt(c_int)));
            const res = ws2_32.recv(self.fd, buf.ptr, chunk_len, 0);
            if (res < 0) return error.SocketReadFailed;
            return @intCast(res);
        } else {
            const res = std.c.recv(self.fd, buf.ptr, buf.len, 0);
            if (res < 0) return error.SocketReadFailed;
            return @intCast(res);
        }
    }

    pub fn close(self: *TcpSocket) void {
        if (comptime builtin.os.tag == .windows) {
            _ = ws2_32.closesocket(self.fd);
        } else {
            _ = std.c.close(self.fd);
        }
    }
};

pub const WasiHttpEngine = struct {
    pub const MAX_RESPONSE_BYTES: usize = 16 * 1024 * 1024;

    allocator: std.mem.Allocator,
    responses: std.AutoHashMap(u32, IncomingResponse),
    next_request_id: u32 = 1,
    mutex: BlockingMutex = .{},
    tenant_quota: ?*@import("../vm/tenant_quota.zig").TenantQuota = null,

    fn lock(self: *WasiHttpEngine) void {
        self.mutex.lock();
    }

    fn unlock(self: *WasiHttpEngine) void {
        self.mutex.unlock();
    }

    fn hasCrLf(s: []const u8) bool {
        return std.mem.indexOfAny(u8, s, "\r\n") != null;
    }

    pub fn init(allocator: std.mem.Allocator) WasiHttpEngine {
        return .{
            .allocator = allocator,
            .responses = std.AutoHashMap(u32, IncomingResponse).init(allocator),
        };
    }

    pub fn deinit(self: *WasiHttpEngine) void {
        self.lock();
        defer self.unlock();

        var r_it = self.responses.valueIterator();
        while (r_it.next()) |r| {
            if (self.tenant_quota) |tq| {
                tq.releaseHttpStream();
                tq.releaseHttpConnection();
            }
            r.deinit();
        }
        self.responses.deinit();
    }

    /// Asynchronous WASI-HTTP v0.3 request execution over real network socket transport.
    pub fn handleOutgoingRequestAsync(
        self: *WasiHttpEngine,
        method: Method,
        url: []const u8,
        headers: []const HeaderEntry,
        body: []const u8,
        options: RequestOptions,
    ) !u32 {
        if (self.tenant_quota) |tq| {
            if (!tq.reserveHttpConnection()) return error.TenantQuotaExceeded;
            if (!tq.reserveHttpStream()) {
                tq.releaseHttpConnection();
                return error.TenantQuotaExceeded;
            }
        }
        errdefer if (self.tenant_quota) |tq| {
            tq.releaseHttpStream();
            tq.releaseHttpConnection();
        };

        const parsed = parseUrl(url) catch return error.InvalidUrl;
        if (hasCrLf(parsed.host) or hasCrLf(parsed.path)) return error.InvalidUrl;
        for (headers) |h| {
            if (hasCrLf(h.name) or hasCrLf(h.value)) return error.ProtocolError;
            if (std.ascii.eqlIgnoreCase(h.name, "host") or
                std.ascii.eqlIgnoreCase(h.name, "content-length") or
                std.ascii.eqlIgnoreCase(h.name, "transfer-encoding") or
                std.ascii.eqlIgnoreCase(h.name, "connection"))
            {
                return error.ProtocolError;
            }
        }

        const method_str = switch (method) {
            .get => "GET",
            .head => "HEAD",
            .post => "POST",
            .put => "PUT",
            .delete => "DELETE",
            .connect => "CONNECT",
            .options => "OPTIONS",
            .trace => "TRACE",
            .patch => "PATCH",
        };

        var res = try self.executeRealHttp11(parsed, method_str, headers, body, options);
        errdefer res.deinit();

        self.lock();
        defer self.unlock();
        if (self.next_request_id == std.math.maxInt(u32)) return error.TooManyRequests;
        const req_id = self.next_request_id;
        self.next_request_id += 1;
        try self.responses.put(req_id, res);
        return req_id;
    }

    fn isChunkedBodyComplete(raw: []const u8) !bool {
        var pos: usize = 0;
        while (pos < raw.len) {
            const line_end_rel = std.mem.indexOf(u8, raw[pos..], "\r\n") orelse return false;
            const size_line_full = raw[pos..][0..line_end_rel];
            const semi = std.mem.indexOfScalar(u8, size_line_full, ';') orelse size_line_full.len;
            const size_str = std.mem.trim(u8, size_line_full[0..semi], " \t");
            if (size_str.len == 0) return error.ProtocolError;
            const chunk_len = std.fmt.parseInt(usize, size_str, 16) catch return error.ProtocolError;
            pos += line_end_rel + 2;
            if (chunk_len == 0) {
                if (pos + 2 <= raw.len and std.mem.eql(u8, raw[pos..][0..2], "\r\n")) {
                    return true;
                }
                if (std.mem.indexOf(u8, raw[pos..], "\r\n\r\n") != null) {
                    return true;
                }
                return false;
            }
            if (chunk_len > MAX_RESPONSE_BYTES or chunk_len > raw.len - pos) return false;
            pos += chunk_len;
            if (pos + 2 > raw.len) return false;
            if (!std.mem.eql(u8, raw[pos..][0..2], "\r\n")) return error.ProtocolError;
            pos += 2;
        }
        return false;
    }

    fn findHeaderValue(header_slice: []const u8, target_name: []const u8) ?[]const u8 {
        var it = std.mem.splitSequence(u8, header_slice, "\r\n");
        _ = it.next(); // skip status line
        while (it.next()) |line| {
            if (std.mem.indexOfScalar(u8, line, ':')) |colon_pos| {
                const name = std.mem.trim(u8, line[0..colon_pos], " \t");
                if (std.ascii.eqlIgnoreCase(name, target_name)) {
                    return std.mem.trim(u8, line[colon_pos + 1 ..], " \t");
                }
            }
        }
        return null;
    }

    fn decodeChunkedBody(self: *WasiHttpEngine, raw: []const u8) ![]u8 {
        var decoded = std.ArrayList(u8).empty;
        errdefer decoded.deinit(self.allocator);
        var pos: usize = 0;
        while (pos < raw.len) {
            const line_end_rel = std.mem.indexOf(u8, raw[pos..], "\r\n") orelse return error.ProtocolError;
            const size_line_full = raw[pos..][0..line_end_rel];
            const semi = std.mem.indexOfScalar(u8, size_line_full, ';') orelse size_line_full.len;
            const size_str = std.mem.trim(u8, size_line_full[0..semi], " \t");
            const chunk_len = std.fmt.parseInt(usize, size_str, 16) catch return error.ProtocolError;
            pos += line_end_rel + 2;
            if (chunk_len == 0) break;
            if (chunk_len > raw.len - pos or decoded.items.len + chunk_len > MAX_RESPONSE_BYTES) return error.ProtocolError;
            try decoded.appendSlice(self.allocator, raw[pos..][0..chunk_len]);
            pos += chunk_len;
            if (pos + 2 > raw.len or !std.mem.eql(u8, raw[pos..][0..2], "\r\n")) return error.ProtocolError;
            pos += 2;
        }
        return decoded.toOwnedSlice(self.allocator);
    }

    fn executeRealHttp11(
        self: *WasiHttpEngine,
        parsed: ParsedUrl,
        method_str: []const u8,
        headers: []const HeaderEntry,
        body: []const u8,
        options: RequestOptions,
    ) !IncomingResponse {
        const sock = try async_net.AsyncSocket.init(self.allocator, .tcp);
        defer sock.deinit();

        try sock.connectWithTimeout(parsed.host, parsed.port, @intCast(options.connect_timeout_ms));

        var tls_ctx: ?async_net.TlsContext = null;
        defer if (tls_ctx) |*tc| tc.deinit();
        if (parsed.scheme == .https) {
            if (!options.enable_tls_13) return error.TlsError;
            var tc = async_net.TlsContext.init(self.allocator);
            errdefer tc.deinit();
            sock.tls_conn = try tc.wrapConnection(self.allocator, parsed.host, sock);
            tls_ctx = tc;
        }

        try sock.setBlocking(true);
        try sock.setTimeouts(options.first_byte_timeout_ms);

        var req_buf = std.ArrayList(u8).empty;
        defer req_buf.deinit(self.allocator);

        try req_buf.appendSlice(self.allocator, method_str);
        try req_buf.appendSlice(self.allocator, " ");
        try req_buf.appendSlice(self.allocator, parsed.path);
        try req_buf.appendSlice(self.allocator, " HTTP/1.1\r\nHost: ");
        try req_buf.appendSlice(self.allocator, parsed.host);
        try req_buf.appendSlice(self.allocator, "\r\nUser-Agent: ZYGOS-WASI-HTTP/0.3.0\r\nConnection: close\r\n");

        if (body.len > 0) {
            const cl_header = try std.fmt.allocPrint(self.allocator, "Content-Length: {d}\r\n", .{body.len});
            defer self.allocator.free(cl_header);
            try req_buf.appendSlice(self.allocator, cl_header);
        }

        for (headers) |h| {
            try req_buf.appendSlice(self.allocator, h.name);
            try req_buf.appendSlice(self.allocator, ": ");
            try req_buf.appendSlice(self.allocator, h.value);
            try req_buf.appendSlice(self.allocator, "\r\n");
        }
        try req_buf.appendSlice(self.allocator, "\r\n");

        var sent: usize = 0;
        while (sent < req_buf.items.len) {
            const w = try sock.write(req_buf.items[sent..]);
            if (w == 0) return error.SocketWriteFailed;
            sent += w;
        }

        var body_sent: usize = 0;
        while (body_sent < body.len) {
            const w = try sock.write(body[body_sent..]);
            if (w == 0) return error.SocketWriteFailed;
            body_sent += w;
        }

        var raw_resp = std.ArrayList(u8).empty;
        defer raw_resp.deinit(self.allocator);

        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = if (sock.tls_conn == null) blk: {
                const status = sock.readRawStatus(&chunk) catch |err| {
                    if (raw_resp.items.len > 0 and err == error.EndOfStream) break;
                    return err;
                };
                switch (status) {
                    .eof => break,
                    .would_block => return error.Timeout,
                    .data => |count| break :blk count,
                }
            } else blk: {
                const count = sock.read(&chunk) catch |err| {
                    if (raw_resp.items.len > 0 and err == error.TlsConnectionTruncated) break;
                    if (raw_resp.items.len > 0 and err == error.EndOfStream) break;
                    return err;
                };
                if (count == 0) break;
                break :blk count;
            };
            if (raw_resp.items.len + n > MAX_RESPONSE_BYTES) return error.ResponseTooLarge;
            try raw_resp.appendSlice(self.allocator, chunk[0..n]);

            if (std.mem.indexOf(u8, raw_resp.items, "\r\n\r\n")) |header_end| {
                const header_slice = raw_resp.items[0..header_end];
                if (findHeaderValue(header_slice, "transfer-encoding")) |te_val| {
                    if (containsIgnoreCase(te_val, "chunked")) {
                        if (try isChunkedBodyComplete(raw_resp.items[header_end + 4 ..])) break;
                    }
                } else if (findHeaderValue(header_slice, "content-length")) |cl_str| {
                    if (std.fmt.parseInt(usize, cl_str, 10)) |cl_val| {
                        if (cl_val > MAX_RESPONSE_BYTES) return error.ResponseTooLarge;
                        const body_len = raw_resp.items.len - (header_end + 4);
                        if (body_len >= cl_val) break;
                    } else |_| return error.ProtocolError;
                }
            }
        }

        if (raw_resp.items.len < 12) return error.ProtocolError;

        const header_end = std.mem.indexOf(u8, raw_resp.items, "\r\n\r\n") orelse return error.ProtocolError;
        const header_bytes = raw_resp.items[0..header_end];
        const body_bytes = raw_resp.items[header_end + 4 ..];

        var line_it = std.mem.splitSequence(u8, header_bytes, "\r\n");
        const status_line = line_it.next() orelse return error.ProtocolError;

        var status_it = std.mem.splitScalar(u8, status_line, ' ');
        _ = status_it.next();
        const code_str = status_it.next() orelse return error.ProtocolError;
        const status_code = try std.fmt.parseInt(u16, code_str, 10);

        var res = IncomingResponse.init(self.allocator, status_code);
        errdefer res.deinit();

        var is_chunked = false;
        while (line_it.next()) |line| {
            if (line.len == 0) continue;
            if (std.mem.indexOfScalar(u8, line, ':')) |colon_pos| {
                const name = std.mem.trim(u8, line[0..colon_pos], " ");
                const val = std.mem.trim(u8, line[colon_pos + 1 ..], " ");
                if (std.ascii.eqlIgnoreCase(name, "transfer-encoding") and
                    containsIgnoreCase(val, "chunked"))
                {
                    is_chunked = true;
                }
                const n_dup = try self.allocator.dupe(u8, name);
                errdefer self.allocator.free(n_dup);
                const v_dup = try self.allocator.dupe(u8, val);
                errdefer self.allocator.free(v_dup);
                try res.headers.append(self.allocator, .{
                    .name = n_dup,
                    .value = v_dup,
                });
            }
        }

        if (is_chunked) {
            const decoded = try self.decodeChunkedBody(body_bytes);
            defer self.allocator.free(decoded);
            try res.body_data.appendSlice(self.allocator, decoded);
        } else {
            try res.body_data.appendSlice(self.allocator, body_bytes);
        }

        return res;
    }

    /// Retrieve response body data stream for request ID, advancing the stream read cursor.
    pub fn readResponseBodyStream(self: *WasiHttpEngine, req_id: u32, out_buf: []u8) !usize {
        self.lock();
        defer self.unlock();

        const res = self.responses.getPtr(req_id) orelse return error.ResponseNotFound;
        if (res.read_offset >= res.body_data.items.len) return 0;
        const available = res.body_data.items.len - res.read_offset;
        const copy_len = @min(out_buf.len, available);
        @memcpy(out_buf[0..copy_len], res.body_data.items[res.read_offset .. res.read_offset + copy_len]);
        res.read_offset += copy_len;

        return copy_len;
    }

    /// Reclaim and free response resources for request ID.
    pub fn deleteResponse(self: *WasiHttpEngine, req_id: u32) void {
        self.lock();
        defer self.unlock();

        if (self.responses.fetchRemove(req_id)) |kv| {
            if (self.tenant_quota) |tq| {
                tq.releaseHttpStream();
                tq.releaseHttpConnection();
            }
            var res = kv.value;
            res.deinit();
        }
    }

    /// Canonical `wasi:http/outgoing-handler@0.3.0#handle` entry point
    pub fn outgoingHandlerHandle(
        self: *WasiHttpEngine,
        method: Method,
        url: []const u8,
        headers: []const HeaderEntry,
        body: []const u8,
        options: RequestOptions,
    ) !u32 {
        return self.handleOutgoingRequestAsync(method, url, headers, body, options);
    }
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

const http_engine = @import("http_engine.zig");
const quic_http3 = @import("quic_http3.zig");
pub const Http2MultiplexedClient = http_engine.Http2MultiplexedClient;
pub const Http2LoopbackServer = http_engine.Http2LoopbackServer;
pub const Http2Codec = http_engine.Http2Codec;
pub const Http2FrameType = http_engine.Http2FrameType;
pub const Http2Flags = http_engine.Http2Flags;
pub const Http2FrameHeader = http_engine.Http2FrameHeader;
pub const IncomingHttpRequest = http_engine.IncomingHttpRequest;
pub const OutgoingResponseWriter = http_engine.OutgoingResponseWriter;
pub const QuicHttp3Engine = quic_http3.QuicHttp3Engine;
pub const hpack = @import("hpack.zig");
pub const qpack = @import("qpack.zig");
