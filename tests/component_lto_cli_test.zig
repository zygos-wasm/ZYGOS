//! component_lto_cli_test.zig — CLI Component Model LTO gesture tests.
//!
//! The fixtures are hand-built components in the specification
//! encoding (Binary.md). fixture_two_modules carries two core
//! modules: an importer that imports `env.add10` (i64)->i64 and
//! exports `go(x) = add10(x) * 2`, and a producer that exports
//! `add10(x) = x + 10`. Both core modules are byte-identical to the
//! importer/producer pair the LLVM Tier 3 bench already links, and
//! the component was decoded back against the spec grammar and
//! validated by an independent oracle before being embedded:
//! wasmtime 46 compiles (validates) it. fixture_one_module is the
//! hosting fixture of component_cli_test.zig, also wasmtime
//! validated; fixture_zero_modules is a header-only component.
//!
//! The discriminating assertion is about symbols, not size: with
//! LLVM linked, llvm-nm (the oracle) must show
//! `zygos_wasm_export_add10` defined in the shared artifact and no
//! undefined reference to it, proving the importer's call was
//! linked to the producer's function inside the merged artifact.
//! Without LLVM the same gesture must fail with
//! error.LlvmBackendUnavailable.

const std = @import("std");
const zygos = @import("zygos");
const cli_component = zygos.cli_component;

const fixture_two_modules = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00, 0x01, 0x38, 0x00, 0x61,
    0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60, 0x01, 0x7E,
    0x01, 0x7E, 0x02, 0x0D, 0x01, 0x03, 0x65, 0x6E, 0x76, 0x05, 0x61, 0x64,
    0x64, 0x31, 0x30, 0x00, 0x00, 0x03, 0x02, 0x01, 0x00, 0x07, 0x06, 0x01,
    0x02, 0x67, 0x6F, 0x00, 0x01, 0x0A, 0x0B, 0x01, 0x09, 0x00, 0x20, 0x00,
    0x10, 0x00, 0x42, 0x02, 0x7E, 0x0B, 0x01, 0x2A, 0x00, 0x61, 0x73, 0x6D,
    0x01, 0x00, 0x00, 0x00, 0x01, 0x06, 0x01, 0x60, 0x01, 0x7E, 0x01, 0x7E,
    0x03, 0x02, 0x01, 0x00, 0x07, 0x09, 0x01, 0x05, 0x61, 0x64, 0x64, 0x31,
    0x30, 0x00, 0x00, 0x0A, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x42, 0x0A,
    0x7C, 0x0B,
};

const fixture_one_module = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00, 0x01, 0x29, 0x00, 0x61,
    0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x07, 0x01, 0x60, 0x02, 0x7F,
    0x7F, 0x01, 0x7F, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01, 0x03, 0x61,
    0x64, 0x64, 0x00, 0x00, 0x0A, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20,
    0x01, 0x6A, 0x0B, 0x02, 0x04, 0x01, 0x00, 0x00, 0x00, 0x06, 0x09, 0x01,
    0x00, 0x00, 0x01, 0x00, 0x03, 0x61, 0x64, 0x64, 0x07, 0x0B, 0x01, 0x40,
    0x02, 0x01, 0x61, 0x7A, 0x01, 0x62, 0x7A, 0x00, 0x7A, 0x08, 0x06, 0x01,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x0B, 0x09, 0x01, 0x00, 0x03, 0x61, 0x64,
    0x64, 0x01, 0x00, 0x00,
};

const fixture_zero_modules = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00,
};

// A plain core module (the `add` module inside fixture_one_module),
// used to prove --lto-out on a non-component is a named error.
const fixture_core_module = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x07, 0x01, 0x60,
    0x02, 0x7F, 0x7F, 0x01, 0x7F, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01,
    0x03, 0x61, 0x64, 0x64, 0x00, 0x00, 0x0A, 0x09, 0x01, 0x07, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x6A, 0x0B,
};

fn loadModule(allocator: std.mem.Allocator, bytes: []const u8) !zygos.Module {
    return zygos.parseAndValidate(allocator, bytes);
}

fn tmpArtifactPath(buf: []u8, file_name: []const u8) ![]const u8 {
    var tmp_dir_buf: [512]u8 = undefined;
    const tmp_dir = zygos.llvm_aot.getOsTempDir(&tmp_dir_buf);
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ tmp_dir, file_name });
}

/// Runs llvm-nm on the artifact and returns its stdout. Several
/// spellings are tried (PATH names, then the LLVM 18 prefix used by
/// the WSL proof route); if none can even start, the oracle is
/// missing and the proof fails by name instead of passing silently.
fn runLlvmNm(allocator: std.mem.Allocator, artifact_path: []const u8) ![]u8 {
    var io_threaded = zygos.module.initProcessIo(allocator);
    defer io_threaded.deinit();
    const io = io_threaded.io();
    const candidates = [_][]const u8{ "llvm-nm", "llvm-nm-18", "/usr/lib/llvm-18/bin/llvm-nm" };
    for (candidates) |nm| {
        if (std.process.run(allocator, io, .{ .argv = &.{ nm, artifact_path } })) |res| {
            defer allocator.free(res.stderr);
            if (res.term != .exited or res.term.exited != 0) {
                allocator.free(res.stdout);
                return error.LlvmNmFailed;
            }
            return res.stdout;
        } else |_| continue;
    }
    return error.LlvmNmUnavailable;
}

/// Asserts from llvm-nm output that `symbol` is defined in the
/// artifact (a definition type letter) and never undefined (`U`).
/// This is the assertion that proves cross-module linking happened:
/// the symbol only exists because the producer exported it, and it
/// only stays defined because the importer's call was resolved to
/// it inside the merged artifact.
fn expectSymbolDefined(nm_output: []const u8, symbol: []const u8) !void {
    var defined = false;
    var lines = std.mem.splitScalar(u8, nm_output, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, symbol) == null) continue;
        var parts = std.mem.tokenizeAny(u8, line, " \t\r");
        var type_tok: ?[]const u8 = null;
        var found = false;
        while (parts.next()) |tok| {
            if (std.mem.eql(u8, tok, symbol)) {
                found = true;
                break;
            }
            type_tok = tok;
        }
        if (!found) continue;
        const ty = type_tok orelse continue;
        if (std.mem.eql(u8, ty, "U")) return error.UndefinedCrossModuleSymbol;
        if (ty.len == 1 and std.mem.indexOfScalar(u8, "TtDdBbRr", ty[0]) != null) defined = true;
    }
    if (!defined) return error.CrossModuleSymbolNotDefined;
}

test "component LTO: two-module fixture links add10 across modules (symbol defined, no undefined reference)" {
    const allocator = std.testing.allocator;
    var mod = try loadModule(allocator, &fixture_two_modules);
    defer mod.deinit();

    try std.testing.expect(mod.is_component);
    const comp = mod.component orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), comp.modules.items.len);

    var out_buf: [1024]u8 = undefined;
    const out_path = try tmpArtifactPath(&out_buf, "zygos_cm_lto_two.shared");
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, out_path) catch {};

    if (!zygos.llvm_aot.has_llvm) {
        try std.testing.expectError(error.LlvmBackendUnavailable, cli_component.runComponentLto(allocator, std.Options.debug_io, comp, out_path, true));
        return;
    }

    const outcome = try cli_component.runComponentLto(allocator, std.Options.debug_io, comp, out_path, true);
    try std.testing.expectEqual(@as(usize, 2), outcome.module_count);
    try std.testing.expect(outcome.artifact_size > 0);

    const nm_out = try runLlvmNm(allocator, out_path);
    defer allocator.free(nm_out);
    try expectSymbolDefined(nm_out, "zygos_wasm_export_add10");
}

test "component LTO: one-module hosting fixture produces an object artifact" {
    const allocator = std.testing.allocator;
    var mod = try loadModule(allocator, &fixture_one_module);
    defer mod.deinit();

    const comp = mod.component orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), comp.modules.items.len);

    var out_buf: [1024]u8 = undefined;
    const out_path = try tmpArtifactPath(&out_buf, "zygos_cm_lto_one.o");
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, out_path) catch {};

    if (!zygos.llvm_aot.has_llvm) {
        try std.testing.expectError(error.LlvmBackendUnavailable, cli_component.runComponentLto(allocator, std.Options.debug_io, comp, out_path, false));
        return;
    }

    const outcome = try cli_component.runComponentLto(allocator, std.Options.debug_io, comp, out_path, false);
    try std.testing.expectEqual(@as(usize, 1), outcome.module_count);
    try std.testing.expect(outcome.artifact_size > 0);
}

test "component LTO: hostIfComponent routes a component with --lto-out to the LTO gesture" {
    const allocator = std.testing.allocator;
    var mod = try loadModule(allocator, &fixture_two_modules);
    defer mod.deinit();

    var out_buf: [1024]u8 = undefined;
    const out_path = try tmpArtifactPath(&out_buf, "zygos_cm_lto_host.shared");
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, out_path) catch {};

    const invoke: cli_component.InvokeRequest = .{};
    const lto = cli_component.LtoRequest{ .out_path = out_path, .shared = true };
    if (!zygos.llvm_aot.has_llvm) {
        try std.testing.expectError(error.LlvmBackendUnavailable, cli_component.hostIfComponent(allocator, std.Options.debug_io, &mod, &invoke, &lto, false, null));
        return;
    }
    try std.testing.expect(try cli_component.hostIfComponent(allocator, std.Options.debug_io, &mod, &invoke, &lto, false, null));
}

test "component LTO: component without core modules is a named error, never a silent success" {
    const allocator = std.testing.allocator;
    var mod = try loadModule(allocator, &fixture_zero_modules);
    defer mod.deinit();

    try std.testing.expect(mod.is_component);
    const comp = mod.component orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), comp.modules.items.len);
    try std.testing.expectError(error.ComponentHasNoCoreModules, cli_component.runComponentLto(allocator, std.Options.debug_io, comp, "unused-lto-out", false));
}

test "component LTO: --lto-out on a core module is a named error" {
    const allocator = std.testing.allocator;
    var mod = try loadModule(allocator, &fixture_core_module);
    defer mod.deinit();

    try std.testing.expect(!mod.is_component);
    const invoke: cli_component.InvokeRequest = .{};
    const lto = cli_component.LtoRequest{ .out_path = "unused-lto-out" };
    try std.testing.expectError(error.LtoRequiresComponent, cli_component.hostIfComponent(allocator, std.Options.debug_io, &mod, &invoke, &lto, false, null));
}

test "component LTO: --lto-out combined with --invoke is a named error" {
    const allocator = std.testing.allocator;
    var mod = try loadModule(allocator, &fixture_two_modules);
    defer mod.deinit();

    var invoke: cli_component.InvokeRequest = .{};
    invoke.name = "go";
    const lto = cli_component.LtoRequest{ .out_path = "unused-lto-out" };
    try std.testing.expectError(error.LtoOutWithInvoke, cli_component.hostIfComponent(allocator, std.Options.debug_io, &mod, &invoke, &lto, false, null));
}

test "component LTO: flag parsing consumes pairs and rejects duplicates" {
    const args = [_][]const u8{ "--lto-out", "out.so", "--lto-shared" };
    var req: cli_component.LtoRequest = .{};
    var idx: usize = 0;
    try req.parseOutFlag(&args, &idx);
    try std.testing.expectEqual(@as(usize, 1), idx);
    try std.testing.expectEqualStrings("out.so", req.out_path.?);
    idx = 2;
    try req.parseSharedFlag();
    try std.testing.expect(req.shared);
    try std.testing.expectError(error.InvalidCliArguments, req.parseSharedFlag());
    idx = 0;
    try std.testing.expectError(error.InvalidCliArguments, req.parseOutFlag(&args, &idx));

    const dangling = [_][]const u8{"--lto-out"};
    var req2: cli_component.LtoRequest = .{};
    var idx2: usize = 0;
    try std.testing.expectError(error.InvalidCliArguments, req2.parseOutFlag(&dangling, &idx2));
}
