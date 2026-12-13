const std = @import("std");
const builtin = @import("builtin");
const cpu = @import("../vm/cpu.zig");

const MAX_AOT_CACHE_BYTES: usize = 64 * 1024 * 1024;
const ENVELOPE_HEADER_BYTES: usize = 32 + 64 + 8;
const CACHE_SCHEMA_TAG = "zygos-aot-cache-v2";

/// Transparent Content-Keyed Compilation Cache for Compiled AOT Artifacts (.zaot)
pub const CompilationCache = struct {
    cache_dir_path: []const u8,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, dir_name: []const u8) !CompilationCache {
        const full_path = try allocator.dupe(u8, dir_name);
        errdefer allocator.free(full_path);

        try std.Io.Dir.cwd().createDirPath(std.Options.debug_io, dir_name);

        return .{
            .cache_dir_path = full_path,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *CompilationCache) void {
        self.allocator.free(self.cache_dir_path);
    }

    /// Calculates SHA-256 hex digest mixing WASM bytecode with architecture, OS ABI, and CPU fingerprint
    pub fn computeCacheKey(wasm_bytes: []const u8) [64]u8 {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        hasher.update(CACHE_SCHEMA_TAG);
        hasher.update(@tagName(builtin.cpu.arch));
        hasher.update(@tagName(builtin.os.tag));
        const fp = cpu.getFingerprint();
        var fp_bytes: [8]u8 = undefined;
        std.mem.writeInt(u64, &fp_bytes, fp, .little);
        hasher.update(&fp_bytes);
        hasher.update(wasm_bytes);

        var hash_bin: [32]u8 = undefined;
        hasher.final(&hash_bin);
        return std.fmt.bytesToHex(hash_bin, .lower);
    }

    /// Stores Ed25519-signed compiled machine code in cache directory atomically via temp file + rename.
    pub fn storeInCache(self: *CompilationCache, key: [64]u8, compiled_code: []const u8, secret_key: [64]u8) !void {
        if (compiled_code.len > MAX_AOT_CACHE_BYTES) return error.CacheArtifactTooLarge;
        const pair = try std.crypto.sign.Ed25519.KeyPair.fromSecretKey(.{ .bytes = secret_key });
        const sig = try pair.sign(compiled_code, null);

        const file_name = try std.fmt.allocPrint(self.allocator, "{s}/{s}.zaot", .{ self.cache_dir_path, key });
        defer self.allocator.free(file_name);

        var rand_bytes: [8]u8 = undefined;
        std.Options.debug_io.random(&rand_bytes);
        const tmp_name = try std.fmt.allocPrint(self.allocator, "{s}/{s}.tmp.{X}", .{
            self.cache_dir_path,
            key,
            std.mem.readInt(u64, &rand_bytes, .little),
        });
        defer self.allocator.free(tmp_name);

        const cwd = std.Io.Dir.cwd();
        {
            var file = try cwd.createFile(std.Options.debug_io, tmp_name, .{ .exclusive = true });
            errdefer {
                file.close(std.Options.debug_io);
                cwd.deleteFile(std.Options.debug_io, tmp_name) catch {};
            }

            var len_buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &len_buf, compiled_code.len, .little);
            try file.writeStreamingAll(std.Options.debug_io, &pair.public_key.bytes);
            try file.writeStreamingAll(std.Options.debug_io, &sig.toBytes());
            try file.writeStreamingAll(std.Options.debug_io, &len_buf);
            try file.writeStreamingAll(std.Options.debug_io, compiled_code);
            file.close(std.Options.debug_io);
        }

        errdefer cwd.deleteFile(std.Options.debug_io, tmp_name) catch {};
        try cwd.rename(tmp_name, cwd, file_name, std.Options.debug_io);
    }

    /// Loads and cryptographically verifies pre-compiled machine code artifact from disk cache.
    pub fn fetchFromCache(self: *CompilationCache, key: [64]u8, trusted_public_key: [32]u8) !?[]u8 {
        const file_name = try std.fmt.allocPrint(self.allocator, "{s}/{s}.zaot", .{ self.cache_dir_path, key });
        defer self.allocator.free(file_name);

        const raw = std.Io.Dir.cwd().readFileAlloc(
            std.Options.debug_io,
            file_name,
            self.allocator,
            std.Io.Limit.limited(MAX_AOT_CACHE_BYTES + ENVELOPE_HEADER_BYTES),
        ) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer self.allocator.free(raw);

        if (raw.len < ENVELOPE_HEADER_BYTES) return error.AotCacheCorrupted;
        const pub_key_bytes = raw[0..32];
        if (!std.mem.eql(u8, pub_key_bytes, &trusted_public_key)) {
            return error.UntrustedPublicKey;
        }
        const sig_bytes = raw[32..96];
        const payload_len_u64 = std.mem.readInt(u64, raw[96..104], .little);
        if (payload_len_u64 > MAX_AOT_CACHE_BYTES) return error.AotCacheCorrupted;
        const payload_len: usize = @intCast(payload_len_u64);
        if (raw.len != ENVELOPE_HEADER_BYTES + payload_len) return error.AotCacheCorrupted;

        const payload = raw[ENVELOPE_HEADER_BYTES..];
        const pub_key = try std.crypto.sign.Ed25519.PublicKey.fromBytes(pub_key_bytes.*);
        const sig = std.crypto.sign.Ed25519.Signature.fromBytes(sig_bytes.*);
        try sig.verify(payload, pub_key);

        return try self.allocator.dupe(u8, payload);
    }

    fn verifyEnvelopeAndExtract(self: *CompilationCache, raw: []const u8, trusted_public_key: [32]u8) ![]u8 {
        if (raw.len < ENVELOPE_HEADER_BYTES) return error.AotCacheCorrupted;
        const pub_key_bytes = raw[0..32];
        if (!std.mem.eql(u8, pub_key_bytes, &trusted_public_key)) {
            return error.UntrustedPublicKey;
        }
        const sig_bytes = raw[32..96];
        const payload_len_u64 = std.mem.readInt(u64, raw[96..104], .little);
        if (payload_len_u64 > MAX_AOT_CACHE_BYTES) return error.AotCacheCorrupted;
        const payload_len: usize = @intCast(payload_len_u64);
        if (raw.len != ENVELOPE_HEADER_BYTES + payload_len) return error.AotCacheCorrupted;

        const payload = raw[ENVELOPE_HEADER_BYTES..];
        const pub_key = try std.crypto.sign.Ed25519.PublicKey.fromBytes(pub_key_bytes.*);
        const sig = std.crypto.sign.Ed25519.Signature.fromBytes(sig_bytes.*);
        try sig.verify(payload, pub_key);

        return try self.allocator.dupe(u8, payload);
    }

    /// Verifies and loads a cached `.zaot` artifact directly via OS memory-mapping.
    pub fn fetchFromCacheMmap(self: *CompilationCache, key: [64]u8, trusted_public_key: [32]u8) !?[]u8 {
        const file_name = try std.fmt.allocPrint(self.allocator, "{s}/{s}.zaot", .{ self.cache_dir_path, key });
        defer self.allocator.free(file_name);

        const cwd = std.Io.Dir.cwd();
        var file = cwd.openFile(std.Options.debug_io, file_name, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer file.close(std.Options.debug_io);

        const file_size = try file.length(std.Options.debug_io);
        if (file_size < ENVELOPE_HEADER_BYTES) return error.AotCacheCorrupted;
        if (file_size > MAX_AOT_CACHE_BYTES + ENVELOPE_HEADER_BYTES) return error.CacheArtifactTooLarge;
        const size_usize: usize = @intCast(file_size);

        if (comptime builtin.os.tag == .windows) {
            const win = struct {
                extern "kernel32" fn CreateFileMappingA(
                    hFile: std.os.windows.HANDLE,
                    lpFileMappingAttributes: ?*anyopaque,
                    flProtect: u32,
                    dwMaximumSizeHigh: u32,
                    dwMaximumSizeLow: u32,
                    lpName: ?[*:0]const u8,
                ) callconv(.winapi) ?std.os.windows.HANDLE;
                extern "kernel32" fn MapViewOfFile(
                    hFileMappingObject: std.os.windows.HANDLE,
                    dwDesiredAccess: u32,
                    dwFileOffsetHigh: u32,
                    dwFileOffsetLow: u32,
                    dwNumberOfBytesToMap: usize,
                ) callconv(.winapi) ?*anyopaque;
                extern "kernel32" fn UnmapViewOfFile(lpBaseAddress: *const anyopaque) callconv(.winapi) i32;
                extern "kernel32" fn CloseHandle(hObject: std.os.windows.HANDLE) callconv(.winapi) i32;
            };
            if (win.CreateFileMappingA(file.handle, null, 0x02, 0, 0, null)) |mapping| {
                defer _ = win.CloseHandle(mapping);
                if (win.MapViewOfFile(mapping, 0x0004, 0, 0, size_usize)) |view| {
                    defer _ = win.UnmapViewOfFile(view);
                    const ptr: [*]const u8 = @ptrCast(view);
                    return try self.verifyEnvelopeAndExtract(ptr[0..size_usize], trusted_public_key);
                }
            }
        } else {
            if (std.posix.mmap(null, size_usize, std.posix.PROT{ .READ = true }, .{ .TYPE = .SHARED }, file.handle, 0)) |mapped| {
                defer std.posix.munmap(mapped);
                return try self.verifyEnvelopeAndExtract(mapped, trusted_public_key);
            } else |_| {}
        }
        return try self.fetchFromCache(key, trusted_public_key);
    }
};

test "CompilationCache store and fetch" {
    const allocator = std.testing.allocator;
    const dir_name = ".zygos_cache_test";
    defer std.Io.Dir.cwd().deleteTree(std.Options.debug_io, dir_name) catch {};

    var cache = try CompilationCache.init(allocator, dir_name);
    defer cache.deinit();

    const pair = std.crypto.sign.Ed25519.KeyPair.generate(std.Options.debug_io);
    const dummy_wasm = "WASM_BYTECODE_DUMMY_DATA_12345";
    const dummy_machine_code = "\x7F\x45\x4C\x46\x02\x01\x01\x00_COMPILED_NATIVE";

    const key = CompilationCache.computeCacheKey(dummy_wasm);
    try cache.storeInCache(key, dummy_machine_code, pair.secret_key.toBytes());

    const cached_bytes = try cache.fetchFromCache(key, pair.public_key.toBytes());
    try std.testing.expect(cached_bytes != null);
    defer allocator.free(cached_bytes.?);

    try std.testing.expectEqualSlices(u8, dummy_machine_code, cached_bytes.?);

    const rogue_pair = std.crypto.sign.Ed25519.KeyPair.generate(std.Options.debug_io);
    try std.testing.expectError(error.UntrustedPublicKey, cache.fetchFromCache(key, rogue_pair.public_key.toBytes()));
}
