const std = @import("std");
const builtin = @import("builtin");
const module_pkg = @import("../module.zig");

var lean_tmp_counter = std.atomic.Value(u32).init(0);

pub const Lean4CiPipeline = struct {
    pub fn generateLakefile(allocator: std.mem.Allocator) ![]const u8 {
        return try std.fmt.allocPrint(allocator,
            \\import Lake
            \\open Lake DSL
            \\
            \\package «zygos_formal_verification» where
            \\  -- Lean 4 Formal Proof Build Target
            \\
            \\[[lean_lib]]
            \\name = «ZygosProofs»
            \\
        , .{});
    }

    pub fn generateGithubActionsWorkflow(allocator: std.mem.Allocator) ![]const u8 {
        return try std.fmt.allocPrint(allocator,
            \\name: Lean 4 Formal Verification CI
            \\on: [push, pull_request]
            \\jobs:
            \\  verify-proofs:
            \\    runs-on: ubuntu-latest
            \\    steps:
            \\      - uses: actions/checkout@v4
            \\      - uses: leanprover/lean4-action@v1
            \\        with:
            \\          lean-version: 'v4.33.1'
            \\      - name: Build & Verify Lean 4 Mathematical Proofs
            \\        run: lake build
            \\
        , .{});
    }

    pub fn isLeanAvailable(allocator: std.mem.Allocator) bool {
        var threaded_io = module_pkg.initProcessIo(allocator);
        defer threaded_io.deinit();
        const io = threaded_io.io();

        const lean_exe = findLeanExecutable();
        if (std.process.run(allocator, io, .{
            .argv = &.{ lean_exe, "--version" },
        })) |res| {
            defer allocator.free(res.stdout);
            defer allocator.free(res.stderr);
            return res.term == .exited and res.term.exited == 0;
        } else |_| {}

        if (comptime builtin.os.tag == .linux) {
            if (std.process.run(allocator, io, .{
                .argv = &.{ "lean", "--version" },
            })) |res| {
                defer allocator.free(res.stdout);
                defer allocator.free(res.stderr);
                return res.term == .exited and res.term.exited == 0;
            } else |_| {}
        }
        return false;
    }

    /// Streams Lean 4 source directly to `lean --stdin` without temporary files or shell interpolation.
    pub fn runLean4Stdin(allocator: std.mem.Allocator, lean_code: []const u8) !bool {
        if (lean_code.len == 0) return false;

        var threaded_io = module_pkg.initProcessIo(allocator);
        defer threaded_io.deinit();
        const io = threaded_io.io();

        const lean_exe = findLeanExecutable();
        var child = std.process.spawn(io, .{
            .argv = &.{ lean_exe, "--stdin" },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        }) catch |err| switch (err) {
            error.FileNotFound => blk: {
                if (comptime builtin.os.tag == .linux) {
                    break :blk std.process.spawn(io, .{
                        .argv = &.{ "lean", "--stdin" },
                        .stdin = .pipe,
                        .stdout = .pipe,
                        .stderr = .pipe,
                    }) catch return error.Lean4CompilerUnavailable;
                }
                return error.Lean4CompilerUnavailable;
            },
            else => return error.Lean4CompilerUnavailable,
        };
        defer child.kill(io);

        if (child.stdin) |stdin_file| {
            stdin_file.writeStreamingAll(io, lean_code) catch {};
            stdin_file.close(io);
            child.stdin = null;
        }

        var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
        var multi_reader: std.Io.File.MultiReader = undefined;
        multi_reader.init(allocator, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer multi_reader.deinit();

        while (multi_reader.fill(64, .none)) |_| {} else |err| switch (err) {
            error.EndOfStream => {},
            else => |e| return e,
        }
        try multi_reader.checkAnyError();

        const term = try child.wait(io);
        return term == .exited and term.exited == 0;
    }

    pub fn findLeanExecutable() []const u8 {
        if (std.c.getenv("ZYGOS_LEAN_BIN")) |env_ptr| {
            const p = std.mem.span(env_ptr);
            if (p.len > 0) return p;
        }
        if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
            const std_paths = [_][]const u8{
                "/usr/local/bin/lean",
                "/usr/bin/lean",
            };
            for (std_paths) |p| {
                if (std.Io.Dir.accessAbsolute(std.Options.debug_io, p, .{})) |_| {
                    return p;
                } else |_| {}
            }
            if (comptime builtin.os.tag == .linux) {
                return "lean.exe";
            }
        }
        return "lean";
    }

    /// Invokes the external Lean 4 proof checker directly without shell interpolation.
    pub fn runLean4Compiler(allocator: std.mem.Allocator, lean_code: []const u8) !?bool {
        if (lean_code.len == 0) return false;

        const seq = lean_tmp_counter.fetchAdd(1, .monotonic);
        const tid = std.Thread.getCurrentId();
        var tmp_buf: [64]u8 = undefined;
        const tmp_path = std.fmt.bufPrint(&tmp_buf, "zygos_lean4_{d}_{d}.lean", .{ tid, seq }) catch "zygos_lean4_tmp.lean";

        std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{ .sub_path = tmp_path, .data = lean_code }) catch return null;
        defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, tmp_path) catch {};

        var threaded_io = module_pkg.initProcessIo(allocator);
        defer threaded_io.deinit();
        const io = threaded_io.io();

        const lean_exe = findLeanExecutable();
        const run_res = std.process.run(allocator, io, .{
            .argv = &.{ lean_exe, tmp_path },
        }) catch |err| switch (err) {
            error.FileNotFound => {
                if (comptime builtin.os.tag == .linux) {
                    const fallback_res = std.process.run(allocator, io, .{
                        .argv = &.{ "lean", tmp_path },
                    }) catch return error.Lean4CompilerUnavailable;
                    defer allocator.free(fallback_res.stdout);
                    defer allocator.free(fallback_res.stderr);
                    return fallback_res.term == .exited and fallback_res.term.exited == 0;
                }
                return error.Lean4CompilerUnavailable;
            },
            else => return error.Lean4CompilerUnavailable,
        };
        defer allocator.free(run_res.stdout);
        defer allocator.free(run_res.stderr);
        return run_res.term == .exited and run_res.term.exited == 0;
    }
};
