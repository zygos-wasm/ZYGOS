const std = @import("std");

fn readVersionFromZon(io: std.Io, allocator: std.mem.Allocator) ![]const u8 {
    const zon_data = try std.Io.Dir.cwd().readFileAlloc(io, "build.zig.zon", allocator, .limited(64 * 1024));
    defer allocator.free(zon_data);

    const key_pos = std.mem.indexOf(u8, zon_data, ".version") orelse return error.MissingVersionInZon;
    const eq_pos = std.mem.indexOfScalarPos(u8, zon_data, key_pos, '=') orelse return error.MissingVersionInZon;
    const open_quote = std.mem.indexOfScalarPos(u8, zon_data, eq_pos, '"') orelse return error.MissingVersionInZon;
    const close_quote = std.mem.indexOfScalarPos(u8, zon_data, open_quote + 1, '"') orelse return error.MissingVersionInZon;
    return try allocator.dupe(u8, zon_data[open_quote + 1 .. close_quote]);
}

/// Multi-Platform Release Packager & Real SHA-256 Manifest Generator.
/// Scans built artifacts in zig-out and computes real file SHA-256 digests.
pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    const version = try readVersionFromZon(io, allocator);
    defer allocator.free(version);

    const candidates = [_][]const u8{
        "zig-out/bin/zygos.exe",
        "zig-out/bin/zygos",
        "zig-out/bin/containerd-shim-zygos-v1.exe",
        "zig-out/bin/containerd-shim-zygos-v1",
        "zig-out/bin/zygos.dll",
        "zig-out/lib/libzygos.so",
        "zig-out/lib/libzygos.dylib",
        "zig-out/lib/libzygos.a",
        "zig-out/lib/zygos.lib",
        "zig-out/lib/zygos_static.lib",
        "zig-out/lib/libzygos_fuzz_target.a",
        "zig-out/lib/zygos_fuzz_target.lib",
        "zig-out/esp/EFI/BOOT/BOOTX64.EFI",
        "zig-out/esp/EFI/BOOT/BOOTX64.efi",
        "zig-out/bin/aarch64_unikernel.elf",
        "zig-out/bin/riscv64_unikernel.elf",
        "zig-out/sbom.spdx.json",
        "zig-out/sbom.cyclonedx.json",
    };

    var manifest_buf: std.ArrayList(u8) = .empty;
    defer manifest_buf.deinit(allocator);

    const header = try std.fmt.allocPrint(allocator, "{{\n  \"version\": \"{s}\",\n  \"artifacts\": [\n", .{version});
    defer allocator.free(header);
    try manifest_buf.appendSlice(allocator, header);

    var count: usize = 0;
    for (candidates) |path| {
        const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch continue;
        defer file.close(io);

        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        var buf: [32768]u8 = undefined;
        var total_bytes: u64 = 0;
        while (true) {
            const n = file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            if (n == 0) continue;
            hasher.update(buf[0..n]);
            total_bytes += n;
        }
        var digest: [32]u8 = undefined;
        hasher.final(&digest);
        const sha256_hex = std.fmt.bytesToHex(digest, .lower);

        const prefix = if (count > 0) ",\n" else "";
        const entry = try std.fmt.allocPrint(
            allocator,
            "{s}    {{\n      \"path\": \"{s}\",\n      \"size_bytes\": {d},\n      \"sha256\": \"{s}\"\n    }}",
            .{ prefix, path, total_bytes, sha256_hex },
        );
        defer allocator.free(entry);
        try manifest_buf.appendSlice(allocator, entry);
        count += 1;
    }

    try manifest_buf.appendSlice(allocator, "\n  ]\n}\n");

    try std.Io.Dir.cwd().createDirPath(io, "zig-out");
    var out_file = try std.Io.Dir.cwd().createFile(io, "zig-out/release-manifest.json", .{});
    defer out_file.close(io);
    try out_file.writeStreamingAll(io, manifest_buf.items);
    std.debug.print("Generated real SHA-256 release manifest ({d} artifacts, version {s}): zig-out/release-manifest.json\n", .{ count, version });
}
