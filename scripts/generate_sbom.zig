const std = @import("std");

const ArtifactDigest = struct {
    name: []const u8,
    sha256_hex: [64]u8,
    size: u64,
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var out_format: []const u8 = "all";
    var out_dir: []const u8 = ".";
    var version: []const u8 = "0.1.0-dev";

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--format") and i + 1 < args.len) {
            out_format = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--out-dir") and i + 1 < args.len) {
            out_dir = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--version") and i + 1 < args.len) {
            version = args[i + 1];
            i += 1;
        }
    }

    try std.Io.Dir.cwd().createDirPath(init.io, out_dir);

    const timestamp = formatUtcTimestamp(init.io);
    const artifacts = try collectArtifacts(allocator, init.io, out_dir);
    defer freeArtifacts(allocator, artifacts);

    if (std.mem.eql(u8, out_format, "all") or std.mem.eql(u8, out_format, "spdx")) {
        const spdx_path = try std.Io.Dir.path.join(allocator, &.{ out_dir, "sbom.spdx.json" });
        defer allocator.free(spdx_path);
        const content = try buildSpdxJson(allocator, version, &timestamp, artifacts);
        defer allocator.free(content);
        try std.Io.Dir.cwd().writeFile(init.io, .{
            .sub_path = spdx_path,
            .data = content,
        });
        std.debug.print("Generated SPDX 2.3 SBOM: {s}\n", .{spdx_path});
    }

    if (std.mem.eql(u8, out_format, "all") or std.mem.eql(u8, out_format, "cyclonedx")) {
        const cdx_path = try std.Io.Dir.path.join(allocator, &.{ out_dir, "sbom.cyclonedx.json" });
        defer allocator.free(cdx_path);
        const content = try buildCycloneDxJson(allocator, version, &timestamp, artifacts);
        defer allocator.free(content);
        try std.Io.Dir.cwd().writeFile(init.io, .{
            .sub_path = cdx_path,
            .data = content,
        });
        std.debug.print("Generated CycloneDX 1.5 SBOM: {s}\n", .{cdx_path});
    }
}

fn formatUtcTimestamp(io: std.Io) [20]u8 {
    const raw_secs = std.Io.Clock.real.now(io).toSeconds();
    const epoch_secs = std.time.epoch.EpochSeconds{
        .secs = if (raw_secs > 0) @intCast(raw_secs) else 0,
    };
    const epoch_day = epoch_secs.getEpochDay();
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = epoch_secs.getDaySeconds();

    var buf: [20]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
    }) catch unreachable;
    return buf;
}

fn isArtifactFile(name: []const u8) bool {
    if (std.mem.eql(u8, name, "sbom.spdx.json")) return false;
    if (std.mem.eql(u8, name, "sbom.cyclonedx.json")) return false;
    if (std.mem.endsWith(u8, name, ".sha256")) return false;
    if (std.mem.endsWith(u8, name, ".sig")) return false;
    if (std.mem.endsWith(u8, name, ".pem")) return false;
    if (std.mem.endsWith(u8, name, ".tar.gz")) return true;
    if (std.mem.endsWith(u8, name, ".zip")) return true;
    if (std.mem.endsWith(u8, name, ".exe")) return true;
    if (std.mem.endsWith(u8, name, ".dll")) return true;
    if (std.mem.endsWith(u8, name, ".so")) return true;
    if (std.mem.endsWith(u8, name, ".dylib")) return true;
    return false;
}

fn computeFileSha256(io: std.Io, dir: std.Io.Dir, name: []const u8) !struct { hex: [64]u8, size: u64 } {
    var file = try dir.openFile(io, name, .{});
    defer file.close(io);

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [8192]u8 = undefined;
    var reader = std.Io.File.Reader.init(file, io, &.{});
    var total_size: u64 = 0;

    while (true) {
        const n = try reader.interface.readSliceShort(&buf);
        if (n == 0) break;
        hasher.update(buf[0..n]);
        total_size += n;
    }

    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    return .{
        .hex = std.fmt.bytesToHex(digest, .lower),
        .size = total_size,
    };
}

fn collectArtifacts(allocator: std.mem.Allocator, io: std.Io, out_dir: []const u8) ![]ArtifactDigest {
    var dir = try std.Io.Dir.cwd().openDir(io, out_dir, .{ .iterate = true });
    defer dir.close(io);

    var list = std.ArrayList(ArtifactDigest).empty;
    errdefer {
        for (list.items) |item| allocator.free(item.name);
        list.deinit(allocator);
    }

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!isArtifactFile(entry.name)) continue;

        const digest = try computeFileSha256(io, dir, entry.name);
        try list.append(allocator, .{
            .name = try allocator.dupe(u8, entry.name),
            .sha256_hex = digest.hex,
            .size = digest.size,
        });
    }

    std.mem.sort(ArtifactDigest, list.items, {}, struct {
        fn lessThan(_: void, a: ArtifactDigest, b: ArtifactDigest) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);

    return list.toOwnedSlice(allocator);
}

fn freeArtifacts(allocator: std.mem.Allocator, artifacts: []ArtifactDigest) void {
    for (artifacts) |item| allocator.free(item.name);
    allocator.free(artifacts);
}

fn appendJsonEscaped(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, value: []const u8) !void {
    for (value) |c| {
        switch (c) {
            '"' => try buf.appendSlice(allocator, "\\\""),
            '\\' => try buf.appendSlice(allocator, "\\\\"),
            '\n' => try buf.appendSlice(allocator, "\\n"),
            '\r' => try buf.appendSlice(allocator, "\\r"),
            '\t' => try buf.appendSlice(allocator, "\\t"),
            else => {
                if (c < 0x20) {
                    var esc: [6]u8 = undefined;
                    const s = try std.fmt.bufPrint(&esc, "\\u{x:0>4}", .{c});
                    try buf.appendSlice(allocator, s);
                } else {
                    try buf.append(allocator, c);
                }
            },
        }
    }
}

fn buildSpdxJson(
    allocator: std.mem.Allocator,
    version: []const u8,
    timestamp: []const u8,
    artifacts: []const ArtifactDigest,
) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);

    try buf.appendSlice(allocator, "{\n  \"spdxVersion\": \"SPDX-2.3\",\n  \"dataLicense\": \"CC0-1.0\",\n  \"SPDXID\": \"SPDXRef-DOCUMENT\",\n  \"name\": \"ZYGOS-Runtime-SBOM\",\n  \"documentNamespace\": \"https://github.com/zygos-runtime/zygos/spdxdocs/zygos-");
    try appendJsonEscaped(&buf, allocator, version);
    try buf.appendSlice(allocator, "\",\n  \"creationInfo\": {\n    \"created\": \"");
    try buf.appendSlice(allocator, timestamp);
    try buf.appendSlice(allocator, "\",\n    \"creators\": [\n      \"Tool: ZYGOS SBOM Generator 1.0\",\n      \"Organization: ZYGOS Runtime Project (security@zygos.io)\"\n    ]\n  },\n  \"packages\": [\n");

    const PackageSpec = struct {
        name: []const u8,
        spdx_id: []const u8,
        download: []const u8,
        description: []const u8,
        purl_prefix: []const u8,
        license: []const u8,
    };

    const packages = [_]PackageSpec{
        .{
            .name = "zygos-engine",
            .spdx_id = "SPDXRef-Package-ZygosEngine",
            .download = "https://github.com/zygos-runtime/zygos",
            .description = "Deterministic, Sandboxed WebAssembly 3.0 & WASI 0.3 Engine",
            .purl_prefix = "pkg:generic/zygos@",
            .license = "Apache-2.0 WITH LLVM-exception",
        },
        .{
            .name = "containerd-shim-zygos-v1",
            .spdx_id = "SPDXRef-Package-ContainerdShim",
            .download = "https://github.com/zygos-runtime/zygos",
            .description = "CNCF Containerd Runtime v2 Shim for Kubernetes WebAssembly Workloads",
            .purl_prefix = "pkg:generic/containerd-shim-zygos-v1@",
            .license = "Apache-2.0 WITH LLVM-exception",
        },
        .{
            .name = "zygos-c-api",
            .spdx_id = "SPDXRef-Package-CApi",
            .download = "https://github.com/zygos-runtime/zygos",
            .description = "W3C wasm-c-api & Native C ABI Header bindings for ZYGOS",
            .purl_prefix = "pkg:generic/zygos-c-api@",
            .license = "Apache-2.0 WITH LLVM-exception",
        },
        .{
            .name = "zygos-rs",
            .spdx_id = "SPDXRef-Package-ZygosRs",
            .download = "https://crates.io/crates/zygos-rs",
            .description = "Memory-safe Rust Crate bindings for ZYGOS WebAssembly Engine",
            .purl_prefix = "pkg:cargo/zygos-rs@",
            .license = "Apache-2.0 WITH LLVM-exception",
        },
        .{
            .name = "Zygos.NET",
            .spdx_id = "SPDXRef-Package-ZygosNet",
            .download = "https://www.nuget.org/packages/Zygos.NET",
            .description = "Enterprise .NET 8 / C# bindings for ZYGOS WebAssembly Engine",
            .purl_prefix = "pkg:nuget/Zygos.NET@",
            .license = "Apache-2.0 WITH LLVM-exception",
        },
    };

    for (packages, 0..) |pkg, idx| {
        if (idx > 0) try buf.appendSlice(allocator, ",\n");
        try buf.appendSlice(allocator, "    {\n      \"name\": \"");
        try buf.appendSlice(allocator, pkg.name);
        try buf.appendSlice(allocator, "\",\n      \"SPDXID\": \"");
        try buf.appendSlice(allocator, pkg.spdx_id);
        try buf.appendSlice(allocator, "\",\n      \"versionInfo\": \"");
        try appendJsonEscaped(&buf, allocator, version);
        try buf.appendSlice(allocator, "\",\n      \"downloadLocation\": \"");
        try buf.appendSlice(allocator, pkg.download);
        try buf.appendSlice(allocator, "\",\n      \"filesAnalyzed\": false,\n      \"licenseConcluded\": \"");
        try buf.appendSlice(allocator, pkg.license);
        try buf.appendSlice(allocator, "\",\n      \"licenseDeclared\": \"");
        try buf.appendSlice(allocator, pkg.license);
        try buf.appendSlice(allocator, "\",\n      \"copyrightText\": \"Copyright (c) 2026 ZYGOS Contributors\",\n      \"description\": \"");
        try buf.appendSlice(allocator, pkg.description);
        try buf.appendSlice(allocator, "\",\n      \"externalRefs\": [\n        {\n          \"referenceCategory\": \"PACKAGE-MANAGER\",\n          \"referenceType\": \"purl\",\n          \"referenceLocator\": \"");
        try buf.appendSlice(allocator, pkg.purl_prefix);
        try appendJsonEscaped(&buf, allocator, version);
        try buf.appendSlice(allocator, "\"\n        }\n      ]\n    }");
    }

    try buf.appendSlice(allocator, "\n  ],\n  \"files\": [\n");
    for (artifacts, 0..) |art, idx| {
        if (idx > 0) try buf.appendSlice(allocator, ",\n");
        var id_buf: [32]u8 = undefined;
        const spdx_file_id = try std.fmt.bufPrint(&id_buf, "SPDXRef-File-{d}", .{idx + 1});
        try buf.appendSlice(allocator, "    {\n      \"fileName\": \"");
        try appendJsonEscaped(&buf, allocator, art.name);
        try buf.appendSlice(allocator, "\",\n      \"SPDXID\": \"");
        try buf.appendSlice(allocator, spdx_file_id);
        try buf.appendSlice(allocator, "\",\n      \"checksums\": [\n        {\n          \"algorithm\": \"SHA256\",\n          \"checksumValue\": \"");
        try buf.appendSlice(allocator, &art.sha256_hex);
        try buf.appendSlice(allocator, "\"\n        }\n      ],\n      \"licenseConcluded\": \"Apache-2.0 WITH LLVM-exception\",\n      \"copyrightText\": \"Copyright (c) 2026 ZYGOS Contributors\"\n    }");
    }

    try buf.appendSlice(allocator, "\n  ],\n  \"relationships\": [\n    {\n      \"spdxElementId\": \"SPDXRef-DOCUMENT\",\n      \"relationshipType\": \"DESCRIBES\",\n      \"relatedSpdxElement\": \"SPDXRef-Package-ZygosEngine\"\n    },\n    {\n      \"spdxElementId\": \"SPDXRef-Package-ContainerdShim\",\n      \"relationshipType\": \"DEPENDENCY_OF\",\n      \"relatedSpdxElement\": \"SPDXRef-Package-ZygosEngine\"\n    },\n    {\n      \"spdxElementId\": \"SPDXRef-Package-CApi\",\n      \"relationshipType\": \"DEPENDENCY_OF\",\n      \"relatedSpdxElement\": \"SPDXRef-Package-ZygosEngine\"\n    },\n    {\n      \"spdxElementId\": \"SPDXRef-Package-ZygosRs\",\n      \"relationshipType\": \"DEPENDENCY_OF\",\n      \"relatedSpdxElement\": \"SPDXRef-Package-CApi\"\n    },\n    {\n      \"spdxElementId\": \"SPDXRef-Package-ZygosNet\",\n      \"relationshipType\": \"DEPENDENCY_OF\",\n      \"relatedSpdxElement\": \"SPDXRef-Package-CApi\"\n    }");

    for (artifacts, 0..) |_, idx| {
        var id_buf: [32]u8 = undefined;
        const spdx_file_id = try std.fmt.bufPrint(&id_buf, "SPDXRef-File-{d}", .{idx + 1});
        try buf.appendSlice(allocator, ",\n    {\n      \"spdxElementId\": \"SPDXRef-Package-ZygosEngine\",\n      \"relationshipType\": \"GENERATED_FROM\",\n      \"relatedSpdxElement\": \"");
        try buf.appendSlice(allocator, spdx_file_id);
        try buf.appendSlice(allocator, "\"\n    }");
    }

    try buf.appendSlice(allocator, "\n  ]\n}\n");
    return buf.toOwnedSlice(allocator);
}

fn buildCycloneDxJson(
    allocator: std.mem.Allocator,
    version: []const u8,
    timestamp: []const u8,
    artifacts: []const ArtifactDigest,
) ![]u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);

    try buf.appendSlice(allocator, "{\n  \"$schema\": \"http://cyclonedx.org/schema/bom-1.5.schema.json\",\n  \"bomFormat\": \"CycloneDX\",\n  \"specVersion\": \"1.5\",\n  \"serialNumber\": \"urn:uuid:7f3b8110-8b35-4e31-9f2b-8a89ef239101\",\n  \"version\": 1,\n  \"metadata\": {\n    \"timestamp\": \"");
    try buf.appendSlice(allocator, timestamp);
    try buf.appendSlice(allocator, "\",\n    \"tools\": [\n      {\n        \"vendor\": \"ZYGOS Security\",\n        \"name\": \"ZYGOS CycloneDX Generator\",\n        \"version\": \"1.0\"\n      }\n    ],\n    \"component\": {\n      \"type\": \"application\",\n      \"name\": \"zygos\",\n      \"version\": \"");
    try appendJsonEscaped(&buf, allocator, version);
    try buf.appendSlice(allocator, "\",\n      \"description\": \"Deterministic, Sandboxed WebAssembly 3.0 & WASI 0.3 Engine\",\n      \"licenses\": [\n        {\n          \"expression\": \"Apache-2.0 WITH LLVM-exception\"\n        }\n      ],\n      \"purl\": \"pkg:generic/zygos@");
    try appendJsonEscaped(&buf, allocator, version);
    try buf.appendSlice(allocator, "\"\n    }\n  },\n  \"components\": [\n");

    const CdxComponent = struct {
        comp_type: []const u8,
        name: []const u8,
        description: []const u8,
        purl_prefix: []const u8,
    };

    const components = [_]CdxComponent{
        .{
            .comp_type = "application",
            .name = "containerd-shim-zygos-v1",
            .description = "CNCF Containerd Runtime v2 Shim for Kubernetes",
            .purl_prefix = "pkg:generic/containerd-shim-zygos-v1@",
        },
        .{
            .comp_type = "library",
            .name = "zygos-c-api",
            .description = "W3C wasm-c-api & Native C ABI Header bindings for ZYGOS",
            .purl_prefix = "pkg:generic/zygos-c-api@",
        },
        .{
            .comp_type = "library",
            .name = "zygos-rs",
            .description = "Memory-safe Rust Crate bindings for ZYGOS",
            .purl_prefix = "pkg:cargo/zygos-rs@",
        },
        .{
            .comp_type = "library",
            .name = "Zygos.NET",
            .description = "Enterprise .NET 8 / C# bindings for ZYGOS",
            .purl_prefix = "pkg:nuget/Zygos.NET@",
        },
    };

    for (components, 0..) |comp, idx| {
        if (idx > 0) try buf.appendSlice(allocator, ",\n");
        try buf.appendSlice(allocator, "    {\n      \"type\": \"");
        try buf.appendSlice(allocator, comp.comp_type);
        try buf.appendSlice(allocator, "\",\n      \"name\": \"");
        try buf.appendSlice(allocator, comp.name);
        try buf.appendSlice(allocator, "\",\n      \"version\": \"");
        try appendJsonEscaped(&buf, allocator, version);
        try buf.appendSlice(allocator, "\",\n      \"description\": \"");
        try buf.appendSlice(allocator, comp.description);
        try buf.appendSlice(allocator, "\",\n      \"licenses\": [\n        {\n          \"expression\": \"Apache-2.0 WITH LLVM-exception\"\n        }\n      ],\n      \"purl\": \"");
        try buf.appendSlice(allocator, comp.purl_prefix);
        try appendJsonEscaped(&buf, allocator, version);
        try buf.appendSlice(allocator, "\"\n    }");
    }

    for (artifacts) |art| {
        try buf.appendSlice(allocator, ",\n    {\n      \"type\": \"file\",\n      \"name\": \"");
        try appendJsonEscaped(&buf, allocator, art.name);
        try buf.appendSlice(allocator, "\",\n      \"version\": \"");
        try appendJsonEscaped(&buf, allocator, version);
        try buf.appendSlice(allocator, "\",\n      \"hashes\": [\n        {\n          \"alg\": \"SHA-256\",\n          \"content\": \"");
        try buf.appendSlice(allocator, &art.sha256_hex);
        try buf.appendSlice(allocator, "\"\n        }\n      ]\n    }");
    }

    try buf.appendSlice(allocator, "\n  ]\n}\n");
    return buf.toOwnedSlice(allocator);
}
