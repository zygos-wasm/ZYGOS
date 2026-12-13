const std = @import("std");
const wasi = @import("../wasi.zig");

pub fn decryptHostFile(
    allocator: std.mem.Allocator,
    file: std.Io.File,
    key: [32]u8,
    guest_path: []const u8,
) !std.ArrayList(u8) {
    var buffer = std.ArrayList(u8).empty;
    errdefer {
        if (buffer.items.len > 0) std.crypto.secureZero(u8, buffer.items);
        buffer.deinit(allocator);
    }

    const stat_info = try file.stat(std.Options.debug_io);
    const size_u64 = stat_info.size;

    if (size_u64 == 0) {
        return buffer;
    }

    if (size_u64 < 32) {
        return error.AccessDenied;
    }

    const size = std.math.cast(usize, size_u64) orelse return error.FileTooBig;
    const raw_bytes = try allocator.alloc(u8, size);
    defer {
        std.crypto.secureZero(u8, raw_bytes);
        allocator.free(raw_bytes);
    }

    _ = try wasi.wasmSeek(file, 0, 0);

    var total_read: usize = 0;
    while (total_read < size) {
        const n = try wasi.syncRead(file, @intCast(total_read), raw_bytes[total_read..]);
        if (n == 0) {
            return error.AccessDenied;
        }
        total_read += n;
    }

    const magic = raw_bytes[0..4];
    if (!std.mem.eql(u8, magic, "CRYP")) {
        return error.AccessDenied;
    }

    const nonce = raw_bytes[4..16];
    const tag = raw_bytes[16..32];
    const ciphertext = raw_bytes[32..];

    const plaintext = try allocator.alloc(u8, ciphertext.len);
    defer {
        std.crypto.secureZero(u8, plaintext);
        allocator.free(plaintext);
    }

    const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;
    var tag_arr: [Aes256Gcm.tag_length]u8 = undefined;
    @memcpy(&tag_arr, tag);

    var nonce_arr: [Aes256Gcm.nonce_length]u8 = undefined;
    @memcpy(&nonce_arr, nonce);

    Aes256Gcm.decrypt(plaintext, ciphertext, tag_arr, guest_path, nonce_arr, key) catch {
        return error.AccessDenied;
    };

    try buffer.appendSlice(allocator, plaintext);
    return buffer;
}

pub fn encryptHostFile(
    allocator: std.mem.Allocator,
    file: std.Io.File,
    plaintext: []const u8,
    key: [32]u8,
    guest_path: []const u8,
) !void {
    const Aes256Gcm = std.crypto.aead.aes_gcm.Aes256Gcm;

    var nonce: [Aes256Gcm.nonce_length]u8 = undefined;
    var io_rand = std.Random.IoSource{ .io = std.Options.debug_io };
    const rand = io_rand.interface();
    rand.bytes(&nonce);

    var tag: [Aes256Gcm.tag_length]u8 = undefined;
    const framed_len = std.math.add(usize, 32, plaintext.len) catch return error.FileTooBig;
    const out_frame = try allocator.alloc(u8, framed_len);
    defer {
        std.crypto.secureZero(u8, out_frame);
        allocator.free(out_frame);
    }

    const ciphertext = out_frame[32..];
    Aes256Gcm.encrypt(ciphertext, &tag, plaintext, guest_path, nonce, key);

    @memcpy(out_frame[0..4], "CRYP");
    @memcpy(out_frame[4..16], &nonce);
    @memcpy(out_frame[16..32], &tag);

    _ = try wasi.wasmSeek(file, 0, 0);
    try wasi.syncWrite(file, 0, out_frame);
    try file.setLength(std.Options.debug_io, out_frame.len);
}
