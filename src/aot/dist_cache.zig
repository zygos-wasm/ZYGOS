const std = @import("std");
const builtin = @import("builtin");
const module = @import("../module.zig");
const async_net = @import("../wasi/async.zig");

const MAX_AOT_CACHE_BYTES: usize = 64 * 1024 * 1024;
const MAX_HTTP_RESPONSE_BYTES: usize = MAX_AOT_CACHE_BYTES + 16384;
const socket_t = if (builtin.os.tag == .windows) usize else i32;

const sockaddr_in = if (builtin.os.tag == .macos) extern struct {
    sin_len: u8 = 16,
    sin_family: u8,
    sin_port: u16,
    sin_addr: u32,
    sin_zero: [8]u8 = @splat(0),
} else extern struct {
    sin_family: u16,
    sin_port: u16,
    sin_addr: u32,
    sin_zero: [8]u8 = @splat(0),
};

const sockaddr_in6 = if (builtin.os.tag == .macos) extern struct {
    sin6_len: u8 = 28,
    sin6_family: u8,
    sin6_port: u16,
    sin6_flowinfo: u32 = 0,
    sin6_addr: [16]u8,
    sin6_scope_id: u32 = 0,
} else extern struct {
    sin6_family: u16,
    sin6_port: u16,
    sin6_flowinfo: u32 = 0,
    sin6_addr: [16]u8,
    sin6_scope_id: u32 = 0,
};

const WSADATA = extern struct {
    wVersion: u16,
    wHighVersion: u16,
    szDescription: [257]u8,
    szSystemStatus: [129]u8,
    iMaxSockets: u16,
    iMaxUdpDg: u16,
    lpVendorInfo: ?[*]u8,
};

extern "ws2_32" fn WSAStartup(wVersionRequired: u16, lpWSAData: *WSADATA) callconv(.winapi) i32;
extern "ws2_32" fn socket(af: i32, type_kind: i32, protocol: i32) callconv(.winapi) socket_t;
extern "ws2_32" fn connect(s: socket_t, name: ?*const anyopaque, namelen: i32) callconv(.winapi) i32;
extern "ws2_32" fn send(s: socket_t, buf: [*]const u8, len: i32, flags: i32) callconv(.winapi) i32;
extern "ws2_32" fn recv(s: socket_t, buf: [*]u8, len: i32, flags: i32) callconv(.winapi) i32;
extern "ws2_32" fn closesocket(s: socket_t) callconv(.winapi) i32;

var wsa_initialized: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

fn ensureWinsockInitialized() !void {
    if (comptime builtin.os.tag != .windows) return;
    if (wsa_initialized.load(.acquire)) return;
    var wsa_data: WSADATA = undefined;
    if (WSAStartup(0x0202, &wsa_data) != 0) return error.NetworkInitFailed;
    wsa_initialized.store(true, .release);
}

const c_posix = struct {
    pub extern "c" fn socket(af: i32, type_kind: i32, protocol: i32) i32;
    pub extern "c" fn connect(s: i32, name: ?*const anyopaque, namelen: u32) i32;
    pub extern "c" fn send(s: i32, buf: [*]const u8, len: usize, flags: i32) isize;
    pub extern "c" fn recv(s: i32, buf: [*]u8, len: usize, flags: i32) isize;
    pub extern "c" fn close(s: i32) i32;
};

const ParsedHttpEndpoint = struct {
    host: []const u8,
    host_header: []const u8,
    port: u16,
    base_path: []const u8,
};

fn parseHttpEndpoint(endpoint: []const u8) !ParsedHttpEndpoint {
    if (std.mem.startsWith(u8, endpoint, "https://")) {
        return error.TlsNotSupported;
    }
    var rest = endpoint;
    if (std.mem.startsWith(u8, rest, "http://")) {
        rest = rest[7..];
    }
    const slash_idx = std.mem.indexOfScalar(u8, rest, '/');
    const authority = if (slash_idx) |idx| rest[0..idx] else rest;
    const raw_path = if (slash_idx) |idx| rest[idx..] else "";
    const base_path = std.mem.trimEnd(u8, raw_path, "/");

    var host: []const u8 = authority;
    var port: u16 = 80;
    if (std.mem.startsWith(u8, authority, "[")) {
        const close_idx = std.mem.indexOfScalar(u8, authority, ']') orelse return error.InvalidEndpoint;
        host = authority[1..close_idx];
        if (close_idx + 1 < authority.len) {
            if (authority[close_idx + 1] != ':') return error.InvalidEndpoint;
            port = try std.fmt.parseInt(u16, authority[close_idx + 2 ..], 10);
        }
    } else if (std.mem.lastIndexOfScalar(u8, authority, ':')) |colon_idx| {
        host = authority[0..colon_idx];
        port = try std.fmt.parseInt(u16, authority[colon_idx + 1 ..], 10);
    }

    if (host.len == 0) return error.InvalidEndpoint;
    return .{
        .host = host,
        .host_header = authority,
        .port = port,
        .base_path = base_path,
    };
}

fn parseHttpStatusCode(header_block: []const u8) !u16 {
    const line_end = std.mem.indexOf(u8, header_block, "\r\n") orelse header_block.len;
    const status_line = header_block[0..line_end];
    const sp1 = std.mem.indexOfScalar(u8, status_line, ' ') orelse return error.InvalidHttpResponse;
    const after_sp1 = status_line[sp1 + 1 ..];
    if (after_sp1.len < 3) return error.InvalidHttpResponse;
    return std.fmt.parseInt(u16, after_sp1[0..3], 10) catch return error.InvalidHttpResponse;
}

fn findHeaderValueCaseInsensitive(header_block: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitSequence(u8, header_block, "\r\n");
    _ = it.next();
    while (it.next()) |line| {
        if (line.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " \t");
        if (std.ascii.eqlIgnoreCase(key, name)) {
            return std.mem.trim(u8, line[colon + 1 ..], " \t");
        }
    }
    return null;
}

fn decodeChunkedBody(allocator: std.mem.Allocator, raw_body: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var pos: usize = 0;
    while (pos < raw_body.len) {
        const line_rel = std.mem.indexOf(u8, raw_body[pos..], "\r\n") orelse return error.InvalidHttpResponse;
        const size_line = raw_body[pos .. pos + line_rel];
        const semi = std.mem.indexOfScalar(u8, size_line, ';') orelse size_line.len;
        const size_str = std.mem.trim(u8, size_line[0..semi], " \t");
        const chunk_len = std.fmt.parseInt(usize, size_str, 16) catch return error.InvalidHttpResponse;
        pos += line_rel + 2;

        if (chunk_len == 0) {
            return out.toOwnedSlice(allocator);
        }
        if (chunk_len > MAX_AOT_CACHE_BYTES or chunk_len > raw_body.len - pos) {
            return error.InvalidHttpResponse;
        }
        try out.appendSlice(allocator, raw_body[pos .. pos + chunk_len]);
        pos += chunk_len;
        if (pos + 2 > raw_body.len or !std.mem.eql(u8, raw_body[pos .. pos + 2], "\r\n")) {
            return error.InvalidHttpResponse;
        }
        pos += 2;
    }
    return error.InvalidHttpResponse;
}

/// Distributed AOT Compilation Cache Protocol.
/// Supports HTTP remote cache endpoints (`http://host:port`) and shared filesystem volume endpoints (`file://path`).
pub const DistributedCompileCache = struct {
    allocator: std.mem.Allocator,
    endpoint: []const u8,
    trusted_public_key: ?[32]u8 = null,
    mutex: module.BlockingMutex = .{},

    pub fn init(allocator: std.mem.Allocator, endpoint: []const u8, trusted_public_key: ?[32]u8) DistributedCompileCache {
        return .{
            .allocator = allocator,
            .endpoint = endpoint,
            .trusted_public_key = trusted_public_key,
        };
    }

    fn formatHexHash(bytecode_hash: [32]u8) [64]u8 {
        return std.fmt.bytesToHex(bytecode_hash, .lower);
    }

    fn createSocketForFamily(af: i32) !socket_t {
        if (comptime builtin.os.tag == .windows) {
            try ensureWinsockInitialized();
            const fd = socket(af, 1, 6);
            if (fd == ~@as(usize, 0)) return error.SocketCreationFailed;
            return fd;
        } else {
            const fd = c_posix.socket(af, 1, 6);
            if (fd < 0) return error.SocketCreationFailed;
            return fd;
        }
    }

    fn connectIp4(fd: socket_t, ip_bytes: [4]u8, port: u16) !void {
        var addr = sockaddr_in{
            .sin_family = 2,
            .sin_port = std.mem.nativeToBig(u16, port),
            .sin_addr = @as(u32, @bitCast(ip_bytes)),
        };

        if (comptime builtin.os.tag == .windows) {
            if (connect(fd, &addr, @sizeOf(sockaddr_in)) != 0) return error.ConnectionFailed;
        } else {
            if (c_posix.connect(fd, &addr, @sizeOf(sockaddr_in)) != 0) return error.ConnectionFailed;
        }
    }

    fn connectIp6(fd: socket_t, ip_bytes: [16]u8, port: u16, flow: u32) !void {
        const af6 = if (comptime builtin.os.tag == .windows)
            @as(u16, 23)
        else if (comptime builtin.os.tag == .macos)
            @as(u8, 30)
        else
            @as(u16, 10);
        var addr = sockaddr_in6{
            .sin6_family = af6,
            .sin6_port = std.mem.nativeToBig(u16, port),
            .sin6_flowinfo = flow,
            .sin6_addr = ip_bytes,
            .sin6_scope_id = 0,
        };

        if (comptime builtin.os.tag == .windows) {
            if (connect(fd, &addr, @sizeOf(sockaddr_in6)) != 0) return error.ConnectionFailed;
        } else {
            if (c_posix.connect(fd, &addr, @sizeOf(sockaddr_in6)) != 0) return error.ConnectionFailed;
        }
    }

    fn sendBytes(fd: socket_t, buf: []const u8) !void {
        var sent: usize = 0;
        while (sent < buf.len) {
            if (comptime builtin.os.tag == .windows) {
                const chunk: i32 = @intCast(@min(buf.len - sent, std.math.maxInt(i32)));
                const rc = send(fd, buf[sent..].ptr, chunk, 0);
                if (rc <= 0) return error.SendFailed;
                sent += @intCast(rc);
            } else {
                const rc = c_posix.send(fd, buf[sent..].ptr, buf.len - sent, 0);
                if (rc <= 0) return error.SendFailed;
                sent += @intCast(rc);
            }
        }
    }

    fn recvBytes(fd: socket_t, buf: []u8) !usize {
        if (comptime builtin.os.tag == .windows) {
            const chunk: i32 = @intCast(@min(buf.len, std.math.maxInt(i32)));
            const rc = recv(fd, buf.ptr, chunk, 0);
            if (rc < 0) return error.RecvFailed;
            return @intCast(rc);
        } else {
            const rc = c_posix.recv(fd, buf.ptr, buf.len, 0);
            if (rc < 0) return error.RecvFailed;
            return @intCast(rc);
        }
    }

    fn closeSocket(fd: socket_t) void {
        if (comptime builtin.os.tag == .windows) {
            _ = closesocket(fd);
        } else {
            _ = c_posix.close(fd);
        }
    }

    fn connectEndpoint(self: *DistributedCompileCache, parsed: ParsedHttpEndpoint) !socket_t {
        _ = self;
        var ip_addr: std.Io.net.IpAddress = undefined;
        try async_net.AsyncSocket.resolveHostName(parsed.host, parsed.port, &ip_addr);

        switch (ip_addr) {
            .ip4 => |v4| {
                const fd = try createSocketForFamily(2);
                errdefer closeSocket(fd);
                try connectIp4(fd, v4.bytes, parsed.port);
                return fd;
            },
            .ip6 => |v6| {
                const af6: i32 = if (comptime builtin.os.tag == .windows) 23 else 10;
                const fd = try createSocketForFamily(af6);
                errdefer closeSocket(fd);
                try connectIp6(fd, v6.bytes, parsed.port, v6.flow);
                return fd;
            },
        }
    }

    pub fn queryCache(self: *DistributedCompileCache, bytecode_hash: [32]u8) !?[]const u8 {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.endpoint.len == 0) return null;
        const trusted_key = self.trusted_public_key orelse return error.UntrustedPublicKey;

        const hash_hex = formatHexHash(bytecode_hash);
        var final_body: ?[]const u8 = null;

        if (std.mem.startsWith(u8, self.endpoint, "file://")) {
            const dir_path = self.endpoint[7..];
            var path_buf: [512]u8 = undefined;
            const file_path = std.fmt.bufPrint(&path_buf, "{s}/{s}.aot", .{ dir_path, hash_hex }) catch return null;
            final_body = std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, file_path, self.allocator, .limited(MAX_AOT_CACHE_BYTES)) catch null;
        } else {
            const parsed = try parseHttpEndpoint(self.endpoint);
            const fd = try self.connectEndpoint(parsed);
            defer closeSocket(fd);

            var req_buf: [1024]u8 = undefined;
            const req_str = try std.fmt.bufPrint(
                &req_buf,
                "GET {s}/cache/{s} HTTP/1.1\r\n" ++
                    "Host: {s}\r\n" ++
                    "Connection: close\r\n" ++
                    "\r\n",
                .{ parsed.base_path, hash_hex, parsed.host_header },
            );

            try sendBytes(fd, req_str);

            var response_list = std.ArrayList(u8).empty;
            defer response_list.deinit(self.allocator);

            var read_buf: [4096]u8 = undefined;
            while (true) {
                const bytes_read = recvBytes(fd, &read_buf) catch break;
                if (bytes_read == 0) break;
                const next_len = std.math.add(usize, response_list.items.len, bytes_read) catch return error.ResponseTooLarge;
                if (next_len > MAX_HTTP_RESPONSE_BYTES) return error.ResponseTooLarge;
                try response_list.appendSlice(self.allocator, read_buf[0..bytes_read]);
            }

            const resp_data = response_list.items;
            if (resp_data.len > 0) {
                if (std.mem.indexOf(u8, resp_data, "\r\n\r\n")) |body_idx| {
                    const header_block = resp_data[0..body_idx];
                    const status = try parseHttpStatusCode(header_block);
                    if (status == 200) {
                        const raw_body = resp_data[body_idx + 4 ..];
                        if (findHeaderValueCaseInsensitive(header_block, "Transfer-Encoding")) |te| {
                            var has_chunked = false;
                            if (te.len >= "chunked".len) {
                                var ci: usize = 0;
                                while (ci + "chunked".len <= te.len) : (ci += 1) {
                                    if (std.ascii.eqlIgnoreCase(te[ci .. ci + "chunked".len], "chunked")) {
                                        has_chunked = true;
                                        break;
                                    }
                                }
                            }
                            if (has_chunked) {
                                final_body = try decodeChunkedBody(self.allocator, raw_body);
                            }
                        }
                        if (final_body == null) {
                            if (findHeaderValueCaseInsensitive(header_block, "Content-Length")) |cl_str| {
                                const cl = std.fmt.parseInt(usize, cl_str, 10) catch return error.InvalidHttpResponse;
                                if (raw_body.len < cl) return error.AotCacheCorrupted;
                                final_body = try self.allocator.dupe(u8, raw_body[0..cl]);
                            } else {
                                final_body = try self.allocator.dupe(u8, raw_body);
                            }
                        }
                    } else if (status != 404) {
                        return error.HttpCacheError;
                    }
                }
            }
        }

        if (final_body) |body| {
            errdefer self.allocator.free(body);
            if (body.len < 32 + 64 + 8) return error.AotCacheCorrupted;
            const pub_key = body[0..32];
            const sig = body[32..96];
            const dll_len_u64 = std.mem.readInt(u64, body[96..104], .little);
            if (dll_len_u64 > MAX_AOT_CACHE_BYTES) return error.AotCacheCorrupted;
            const dll_len: usize = @intCast(dll_len_u64);
            const expected_len = std.math.add(usize, 32 + 64 + 8, dll_len) catch return error.AotCacheCorrupted;
            if (body.len != expected_len) return error.AotCacheCorrupted;

            if (!std.mem.eql(u8, pub_key, &trusted_key)) {
                return error.UntrustedPublicKey;
            }

            const pub_key_struct = try std.crypto.sign.Ed25519.PublicKey.fromBytes(pub_key.*);
            const sig_struct = std.crypto.sign.Ed25519.Signature.fromBytes(sig.*);
            const dll_data = body[104..];
            try sig_struct.verify(dll_data, pub_key_struct);
            return body;
        }

        return null;
    }

    pub fn uploadCache(self: *DistributedCompileCache, bytecode_hash: [32]u8, signed_aot_bytes: []const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.endpoint.len == 0) return;

        const hash_hex = formatHexHash(bytecode_hash);

        if (std.mem.startsWith(u8, self.endpoint, "file://")) {
            const dir_path = self.endpoint[7..];
            std.Io.Dir.cwd().createDirPath(std.Options.debug_io, dir_path) catch {};
            var path_buf: [512]u8 = undefined;
            const file_path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.aot", .{ dir_path, hash_hex });
            const file = try std.Io.Dir.cwd().createFile(std.Options.debug_io, file_path, .{});
            defer file.close(std.Options.debug_io);
            try file.writeStreamingAll(std.Options.debug_io, signed_aot_bytes);
            return;
        }

        const parsed = try parseHttpEndpoint(self.endpoint);
        const fd = try self.connectEndpoint(parsed);
        defer closeSocket(fd);

        var req_buf: [1024]u8 = undefined;
        const req_str = try std.fmt.bufPrint(
            &req_buf,
            "POST {s}/cache/{s} HTTP/1.1\r\n" ++
                "Host: {s}\r\n" ++
                "Content-Length: {d}\r\n" ++
                "Connection: close\r\n" ++
                "\r\n",
            .{ parsed.base_path, hash_hex, parsed.host_header, signed_aot_bytes.len },
        );

        try sendBytes(fd, req_str);
        try sendBytes(fd, signed_aot_bytes);

        var read_buf: [512]u8 = undefined;
        const n = recvBytes(fd, &read_buf) catch return error.UploadFailed;
        if (n == 0) return error.UploadFailed;
        const status = try parseHttpStatusCode(read_buf[0..n]);
        if (status < 200 or status >= 300) return error.UploadFailed;
    }
};
