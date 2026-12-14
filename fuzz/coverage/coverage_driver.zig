const std = @import("std");

// Standalone coverage driver for the ZYGOS fuzz target.
//
// The fuzz target (src/fuzz_target.zig) is normally linked with libFuzzer
// by fuzz/oss_fuzz/build.sh. libFuzzer cannot consume the coverage
// instrumentation the Zig toolchain emits for the engine: Zig 0.17.1
// records coverage as one 8-bit counter per instrumented edge in the
// __sancov_cntrs section plus one word per edge with the edge PC in the
// __sancov_pcs1 section (the protocol Zig's own fuzzer runtime reads via
// the __start_/__stop_ section symbols; see lib/fuzzer.zig in the Zig
// installation). libFuzzer instead expects (PC, flags) pairs registered
// through __sanitizer_cov_pcs_init, so it never sees these counters.
//
// This driver closes the measurement gap without libFuzzer: it links the
// instrumented target library, feeds every seed file to
// LLVMFuzzerTestOneInput, and dumps which counters fired. The companion
// script aggregate_coverage.py symbolizes the dumped PCs with
// llvm-symbolizer and reports coverage per source file.
//
// Build and run: see fuzz/coverage/README.md. The target must be built
// with -Duse-fuzz=true so the engine module carries the instrumentation;
// with no instrumentation linked in, this driver reports zero
// instrumented edges and exits with an error.

extern fn LLVMFuzzerTestOneInput(data: [*]const u8, size: usize) c_int;

// The instrumentation references the sanitizer runtime's per-thread
// lowest-stack tracker. libFuzzer's runtime provides it in the OSS-Fuzz
// link; this standalone driver provides it instead, the same way Zig's
// own fuzzer runtime does (lib/fuzzer.zig). The coverage counters are
// updated whether or not anything reads the tracker.
export threadlocal var __sancov_lowest_stack: usize = 0;

const SectionBounds = struct {
    counters: []u8,
    pcs: []const usize,
};

fn sectionBounds() SectionBounds {
    const empty: SectionBounds = .{ .counters = &.{}, .pcs = &.{} };
    const ctr_start = @extern([*]u8, .{ .name = "__start___sancov_cntrs", .linkage = .weak }) orelse
        return empty;
    const ctr_stop = @extern([*]u8, .{ .name = "__stop___sancov_cntrs", .linkage = .weak }) orelse
        return empty;
    const pcs_start = @extern([*]usize, .{ .name = "__start___sancov_pcs1", .linkage = .weak }) orelse
        return empty;
    const pcs_stop = @extern([*]usize, .{ .name = "__stop___sancov_pcs1", .linkage = .weak }) orelse
        return empty;
    const n_ctr = @intFromPtr(ctr_stop) - @intFromPtr(ctr_start);
    const n_pcs = (@intFromPtr(pcs_stop) - @intFromPtr(pcs_start)) / @sizeOf(usize);
    return .{
        .counters = ctr_start[0..n_ctr],
        .pcs = pcs_start[0..n_pcs],
    };
}

fn collectInputs(
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    out: *std.ArrayList([]u8),
) !void {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| {
        std.debug.print("coverage_driver: cannot stat '{s}': {s}\n", .{ path, @errorName(err) });
        return err;
    };
    switch (stat.kind) {
        .file => {
            try out.append(allocator, try allocator.dupe(u8, path));
        },
        .directory => {
            var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
            defer dir.close(io);
            var walker = try dir.walk(allocator);
            defer walker.deinit();
            while (try walker.next(io)) |entry| {
                if (entry.kind != .file) continue;
                // Directory arguments contribute their .wasm files: the
                // seed corpus root also holds the seed generator script,
                // which is not a seed. Files named explicitly on the
                // command line are always taken as given.
                if (!std.mem.endsWith(u8, entry.path, ".wasm")) continue;
                const full = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ path, entry.path });
                try out.append(allocator, full);
            }
        },
        else => {
            std.debug.print("coverage_driver: '{s}' is not a file or directory\n", .{path});
            return error.UnexpectedPathKind;
        },
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const io = init.io;

    const args = try init.minimal.args.toSlice(allocator);
    if (args.len < 3) {
        std.debug.print("usage: {s} <dump-output> <seed-file-or-dir>...\n", .{args[0]});
        return error.Usage;
    }
    const dump_path = args[1];

    const bounds = sectionBounds();
    if (bounds.counters.len == 0 or bounds.pcs.len == 0) {
        std.debug.print("coverage_driver: no coverage instrumentation found " ++
            "(empty __sancov_cntrs/__sancov_pcs1). Build the target with " ++
            "-Duse-fuzz=true; see fuzz/coverage/README.md.\n", .{});
        return error.NoInstrumentation;
    }
    if (bounds.counters.len != bounds.pcs.len) {
        std.debug.print("coverage_driver: counter/PC count mismatch ({d} counters, {d} PCs)\n", .{
            bounds.counters.len, bounds.pcs.len,
        });
        return error.CounterPcMismatch;
    }
    const total = bounds.counters.len;

    var unmapped: usize = 0;
    for (bounds.pcs) |pc| {
        if (pc == 1) unmapped += 1;
    }

    var inputs: std.ArrayList([]u8) = .empty;
    for (args[2..]) |path| {
        try collectInputs(io, allocator, path, &inputs);
    }
    std.mem.sort([]u8, inputs.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    if (inputs.items.len == 0) {
        std.debug.print("coverage_driver: no input files found\n", .{});
        return error.NoInputs;
    }

    const aggregate = try allocator.alloc(bool, total);
    @memset(aggregate, false);

    var dump_alloc: std.Io.Writer.Allocating = .init(allocator);
    const dw = &dump_alloc.writer;

    try dw.print("ZYGOS_COVERAGE_V1\n", .{});
    try dw.print("total {d}\n", .{total});
    try dw.print("unmapped {d}\n", .{unmapped});
    for (bounds.pcs, 0..) |pc, i| {
        try dw.print("pc {d} 0x{x}\n", .{ i, pc });
    }

    var covered_total: usize = 0;
    for (inputs.items) |path| {
        const bytes = std.Io.Dir.cwd().readFileAlloc(
            io,
            path,
            allocator,
            .limited(64 * 1024 * 1024),
        ) catch |err| {
            std.debug.print("coverage_driver: cannot read '{s}': {s}\n", .{ path, @errorName(err) });
            return err;
        };
        @memset(bounds.counters, 0);
        _ = LLVMFuzzerTestOneInput(bytes.ptr, bytes.len);
        var hits: usize = 0;
        for (bounds.counters, 0..) |c, i| {
            if (c != 0) {
                hits += 1;
                if (!aggregate[i]) {
                    aggregate[i] = true;
                    covered_total += 1;
                }
            }
        }
        try dw.print("seed {s} {d}\n", .{ path, hits });
        for (bounds.counters, 0..) |c, i| {
            if (c != 0) try dw.print("hit {d}\n", .{i});
        }
        std.debug.print("coverage_driver: {s}: {d} edges hit\n", .{ path, hits });
    }
    for (aggregate, 0..) |hit, i| {
        if (hit) try dw.print("ahit {d}\n", .{i});
    }
    try dw.print("end\n", .{});

    var dump_file = std.Io.Dir.cwd().createFile(io, dump_path, .{}) catch |err| {
        std.debug.print("coverage_driver: cannot create dump '{s}': {s}\n", .{ dump_path, @errorName(err) });
        return err;
    };
    defer dump_file.close(io);
    try dump_file.writeStreamingAll(io, dump_alloc.written());

    std.debug.print("coverage_driver: {d} seeds, {d} instrumented edges, {d} covered ({d} unmapped placeholder PCs)\n", .{
        inputs.items.len, total, covered_total, unmapped,
    });
}
