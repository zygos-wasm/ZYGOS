const std = @import("std");
const wasi_http = @import("wasi_http.zig");
const hpack = @import("hpack.zig");

pub const HeaderEntry = wasi_http.HeaderEntry;

/// RFC 9204 Appendix A: QPACK Static Table (99 entries, 0 to 98)
pub const STATIC_TABLE = [99]struct { name: []const u8, value: []const u8 }{
    .{ .name = ":authority", .value = "" }, // 0
    .{ .name = ":path", .value = "/" }, // 1
    .{ .name = "age", .value = "0" }, // 2
    .{ .name = "content-disposition", .value = "" }, // 3
    .{ .name = "content-length", .value = "0" }, // 4
    .{ .name = "cookie", .value = "" }, // 5
    .{ .name = "date", .value = "" }, // 6
    .{ .name = "etag", .value = "" }, // 7
    .{ .name = "if-modified-since", .value = "" }, // 8
    .{ .name = "if-none-match", .value = "" }, // 9
    .{ .name = "last-modified", .value = "" }, // 10
    .{ .name = "link", .value = "" }, // 11
    .{ .name = "location", .value = "" }, // 12
    .{ .name = "referer", .value = "" }, // 13
    .{ .name = "set-cookie", .value = "" }, // 14
    .{ .name = ":method", .value = "CONNECT" }, // 15
    .{ .name = ":method", .value = "DELETE" }, // 16
    .{ .name = ":method", .value = "GET" }, // 17
    .{ .name = ":method", .value = "HEAD" }, // 18
    .{ .name = ":method", .value = "OPTIONS" }, // 19
    .{ .name = ":method", .value = "POST" }, // 20
    .{ .name = ":method", .value = "PUT" }, // 21
    .{ .name = ":scheme", .value = "http" }, // 22
    .{ .name = ":scheme", .value = "https" }, // 23
    .{ .name = ":status", .value = "103" }, // 24
    .{ .name = ":status", .value = "200" }, // 25
    .{ .name = ":status", .value = "304" }, // 26
    .{ .name = ":status", .value = "404" }, // 27
    .{ .name = ":status", .value = "503" }, // 28
    .{ .name = "accept", .value = "*/*" }, // 29
    .{ .name = "accept", .value = "application/dns-message" }, // 30
    .{ .name = "accept-encoding", .value = "gzip, deflate, br" }, // 31
    .{ .name = "accept-ranges", .value = "bytes" }, // 32
    .{ .name = "access-control-allow-headers", .value = "cache-control, content-type" }, // 33
    .{ .name = "access-control-allow-headers", .value = "content-type" }, // 34
    .{ .name = "access-control-allow-origin", .value = "*" }, // 35
    .{ .name = "cache-control", .value = "max-age=0" }, // 36
    .{ .name = "cache-control", .value = "max-age=2592000" }, // 37
    .{ .name = "cache-control", .value = "max-age=604800" }, // 38
    .{ .name = "cache-control", .value = "no-cache" }, // 39
    .{ .name = "cache-control", .value = "no-store" }, // 40
    .{ .name = "cache-control", .value = "public, max-age=31536000" }, // 41
    .{ .name = "content-encoding", .value = "br" }, // 42
    .{ .name = "content-encoding", .value = "gzip" }, // 43
    .{ .name = "content-type", .value = "application/dns-message" }, // 44
    .{ .name = "content-type", .value = "application/javascript" }, // 45
    .{ .name = "content-type", .value = "application/json" }, // 46
    .{ .name = "content-type", .value = "application/x-www-form-urlencoded" }, // 47
    .{ .name = "content-type", .value = "image/gif" }, // 48
    .{ .name = "content-type", .value = "image/jpeg" }, // 49
    .{ .name = "content-type", .value = "image/png" }, // 50
    .{ .name = "content-type", .value = "text/css" }, // 51
    .{ .name = "content-type", .value = "text/html; charset=utf-8" }, // 52
    .{ .name = "content-type", .value = "text/plain" }, // 53
    .{ .name = "content-type", .value = "text/plain;charset=utf-8" }, // 54
    .{ .name = "range", .value = "bytes=0-" }, // 55
    .{ .name = "strict-transport-security", .value = "max-age=31536000" }, // 56
    .{ .name = "strict-transport-security", .value = "max-age=31536000; includesubdomains" }, // 57
    .{ .name = "strict-transport-security", .value = "max-age=31536000; includesubdomains; preload" }, // 58
    .{ .name = "vary", .value = "accept-encoding" }, // 59
    .{ .name = "vary", .value = "origin" }, // 60
    .{ .name = "x-content-type-options", .value = "nosniff" }, // 61
    .{ .name = "x-xss-protection", .value = "1; mode=block" }, // 62
    .{ .name = ":status", .value = "100" }, // 63
    .{ .name = ":status", .value = "204" }, // 64
    .{ .name = ":status", .value = "206" }, // 65
    .{ .name = ":status", .value = "302" }, // 66
    .{ .name = ":status", .value = "400" }, // 67
    .{ .name = ":status", .value = "403" }, // 68
    .{ .name = ":status", .value = "421" }, // 69
    .{ .name = ":status", .value = "425" }, // 70
    .{ .name = ":status", .value = "500" }, // 71
    .{ .name = "accept-language", .value = "" }, // 72
    .{ .name = "access-control-allow-credentials", .value = "FALSE" }, // 73
    .{ .name = "access-control-allow-credentials", .value = "TRUE" }, // 74
    .{ .name = "access-control-allow-headers", .value = "*" }, // 75
    .{ .name = "access-control-allow-methods", .value = "get" }, // 76
    .{ .name = "access-control-allow-methods", .value = "get, post, options" }, // 77
    .{ .name = "access-control-allow-methods", .value = "options" }, // 78
    .{ .name = "access-control-expose-headers", .value = "content-length" }, // 79
    .{ .name = "access-control-request-headers", .value = "content-type" }, // 80
    .{ .name = "access-control-request-method", .value = "get" }, // 81
    .{ .name = "access-control-request-method", .value = "post" }, // 82
    .{ .name = "alt-svc", .value = "clear" }, // 83
    .{ .name = "authorization", .value = "" }, // 84
    .{ .name = "content-security-policy", .value = "script-src 'none'; object-src 'none'; base-uri 'none'" }, // 85
    .{ .name = "early-data", .value = "1" }, // 86
    .{ .name = "expect-ct", .value = "" }, // 87
    .{ .name = "forwarded", .value = "" }, // 88
    .{ .name = "if-range", .value = "" }, // 89
    .{ .name = "origin", .value = "" }, // 90
    .{ .name = "purpose", .value = "prefetch" }, // 91
    .{ .name = "server", .value = "" }, // 92
    .{ .name = "timing-allow-origin", .value = "*" }, // 93
    .{ .name = "upgrade-insecure-requests", .value = "1" }, // 94
    .{ .name = "user-agent", .value = "" }, // 95
    .{ .name = "x-forwarded-for", .value = "" }, // 96
    .{ .name = "x-frame-options", .value = "deny" }, // 97
    .{ .name = "x-frame-options", .value = "sameorigin" }, // 98
};

pub const StaticMatch = struct {
    index: usize,
    exact: bool,
};

pub fn findStaticEntry(name: []const u8, value: []const u8) ?StaticMatch {
    var best_name_match: ?usize = null;
    for (STATIC_TABLE, 0..) |entry, i| {
        if (std.ascii.eqlIgnoreCase(entry.name, name)) {
            if (std.mem.eql(u8, entry.value, value)) {
                return .{ .index = i, .exact = true };
            }
            if (best_name_match == null) {
                best_name_match = i;
            }
        }
    }
    if (best_name_match) |idx| {
        return .{ .index = idx, .exact = false };
    }
    return null;
}

/// Encodes HTTP headers into RFC 9204 QPACK Field Section format.
pub fn encodeHeadersBlock(allocator: std.mem.Allocator, headers: []const HeaderEntry) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);

    // Section 4.5.1: Encoded Field Section Prefix
    // Required Insert Count = 0 (encoded with 8-bit prefix)
    try buf.append(allocator, 0x00);
    // Sign bit S = 0, Delta Base = 0 (encoded with 7-bit prefix)
    try buf.append(allocator, 0x00);

    for (headers) |h| {
        if (findStaticEntry(h.name, h.value)) |match| {
            if (match.exact) {
                // Section 4.5.2: Indexed Field Line: 1 1 Index (static table: T = 1)
                try hpack.encodeInteger(&buf, allocator, 0xC0, 6, match.index);
            } else {
                // Section 4.5.4: Literal Field Line with Name Reference (T=1 static table, N=0)
                // Pattern: 0 1 0 1 Index (0x50 prefix)
                try hpack.encodeInteger(&buf, allocator, 0x50, 4, match.index);
                try hpack.encodeString(&buf, allocator, h.value);
            }
        } else {
            // Section 4.5.6: Literal Field Line with Literal Name (N=0, H=0)
            // Pattern: 0 0 1 0 NameLen (0x20 prefix, 3-bit prefix for name len)
            try hpack.encodeInteger(&buf, allocator, 0x20, 3, h.name.len);
            try buf.appendSlice(allocator, h.name);
            try hpack.encodeString(&buf, allocator, h.value);
        }
    }

    return buf.toOwnedSlice(allocator);
}

/// Decodes an RFC 9204 QPACK Field Section into header entries.
pub fn decodeHeadersBlock(allocator: std.mem.Allocator, input: []const u8) !std.ArrayList(HeaderEntry) {
    var headers = std.ArrayList(HeaderEntry).empty;
    errdefer {
        for (headers.items) |h| {
            allocator.free(h.name);
            allocator.free(h.value);
        }
        headers.deinit(allocator);
    }

    if (input.len < 2) return error.UnexpectedEof;
    var pos: usize = 0;

    // Decode Required Insert Count (8-bit prefix)
    _ = try hpack.decodeInteger(input, &pos, 8);
    // Decode Sign bit and Delta Base (7-bit prefix)
    if (pos >= input.len) return error.UnexpectedEof;
    _ = try hpack.decodeInteger(input, &pos, 7);

    while (pos < input.len) {
        const byte = input[pos];
        if ((byte & 0xC0) == 0xC0) {
            // Section 4.5.2: Indexed Field Line (Static Table: T = 1)
            const idx = try hpack.decodeInteger(input, &pos, 6);
            if (idx >= STATIC_TABLE.len) return error.InvalidHeaderIndex;
            const entry = STATIC_TABLE[idx];
            const name = try allocator.dupe(u8, entry.name);
            errdefer allocator.free(name);
            const val = try allocator.dupe(u8, entry.value);
            errdefer allocator.free(val);
            try headers.append(allocator, .{ .name = name, .value = val });
        } else if ((byte & 0xF0) == 0x50) {
            // Section 4.5.4: Literal Field Line with Name Reference (T = 1, Static Table)
            const idx = try hpack.decodeInteger(input, &pos, 4);
            if (idx >= STATIC_TABLE.len) return error.InvalidHeaderIndex;
            const entry = STATIC_TABLE[idx];
            const val = try hpack.decodeString(allocator, input, &pos);
            errdefer allocator.free(val);
            const name = try allocator.dupe(u8, entry.name);
            errdefer allocator.free(name);
            try headers.append(allocator, .{ .name = name, .value = val });
        } else if ((byte & 0xE0) == 0x20) {
            // Section 4.5.6: Literal Field Line with Literal Name (N=bit 4, H=bit 3)
            const huff_name = (byte & 0x08) != 0;
            const name_len = try hpack.decodeInteger(input, &pos, 3);
            if (name_len > input.len - pos) return error.UnexpectedEof;
            const name_slice = input[pos..][0..name_len];
            pos += name_len;
            const val = try hpack.decodeString(allocator, input, &pos);
            errdefer allocator.free(val);
            const name = if (huff_name)
                try hpack.decodeHuffman(allocator, name_slice)
            else
                try allocator.dupe(u8, name_slice);
            errdefer allocator.free(name);
            try headers.append(allocator, .{ .name = name, .value = val });
        } else {
            return error.UnsupportedQpackPattern;
        }
    }

    return headers;
}
