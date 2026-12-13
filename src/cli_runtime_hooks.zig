const std = @import("std");
const zygos = @import("zygos.zig");

/// Runs V3 boot sanity diagnostics in production CLI startup (`--trace` prints report).
pub fn runBootDiagnostics(trace: bool) void {
    if (comptime zygos.is_minimal_profile) return;
    const report = zygos.v3_omnipresent.BootSanityDiagnostics.runBootSanityCheck();
    if (trace) {
        std.debug.print(
            "[BootSanity] os={s} arch={s} hugepages={} hw_crypto={} accel={} pqc={} formal={s}\n",
            .{
                report.os_target,
                report.arch_target,
                report.hugepages_supported,
                report.hardware_crypto_supported,
                report.npu_accel_supported,
                report.pqc_supported,
                report.formal_verification_status,
            },
        );
    }
}

/// Outcome of one `inspectAndOffloadSimd` pass: how many function bodies
/// held an eligible SIMD loop and how many of those dispatches completed.
pub const SimdOffloadReport = struct {
    eligible_found: usize = 0,
    executed: usize = 0,
};

/// Scans Wasm module functions for GPU-eligible SIMD loops and dispatches eligible kernels via
/// `HeterogeneousDispatcher.executeAutoParallel` with automatic CPU fallback.
/// Runs only when the user passes `--simd-offload` to `zygos run`; the CLI
/// prints the returned report so the inspection never has an invisible effect.
pub fn inspectAndOffloadSimd(allocator: std.mem.Allocator, module: *const zygos.Module, trace: bool) SimdOffloadReport {
    if (comptime zygos.is_minimal_profile) return .{};
    const offload = zygos.vm.gpu_offload;
    var report: SimdOffloadReport = .{};
    const dispatcher = offload.HeterogeneousDispatcher{ .gpu_offload_threshold = 1024 };

    for (module.codes) |code_body| {
        const plan = offload.StaticSimdAutoParallelizer.analyze(code_body.code);
        if (!plan.is_eligible) continue;
        report.eligible_found += 1;

        var a_buf: [16]u8 = @splat(1);
        var b_buf: [16]u8 = @splat(2);
        var out_buf: [16]u8 = @splat(0);
        if (dispatcher.executeAutoParallel(allocator, code_body.code, &a_buf, &b_buf, &out_buf, 4, null)) |res| {
            report.executed += 1;
            if (trace) {
                std.debug.print("[GPU-Offload] target={s} hw={} op={s}\n", .{
                    @tagName(res.target), res.used_hardware, @tagName(res.plan.op_kind),
                });
            }
        } else |_| {}
    }
    return report;
}

/// Captures a cryptographic FullStateCheckpoint to `path`.
pub fn saveCheckpoint(
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *zygos.Store,
    instance: *zygos.Instance,
    path: []const u8,
) !void {
    const bytes = try zygos.snapshot.FullStateCheckpoint.capture(allocator, store, instance, null);
    defer allocator.free(bytes);
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, bytes);
}

/// Restores a FullStateCheckpoint from `path` into `store` and `instance`.
pub fn loadCheckpoint(
    allocator: std.mem.Allocator,
    io: std.Io,
    store: *zygos.Store,
    instance: *zygos.Instance,
    path: []const u8,
) !void {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const bytes = try allocator.alloc(u8, @intCast(stat.size));
    defer allocator.free(bytes);
    const n = try file.readPositionalAll(io, bytes, 0);
    try zygos.snapshot.FullStateCheckpoint.restore(allocator, bytes[0..n], store, instance, null);
}

pub fn emitCliDwarfStackDump(allocator: std.mem.Allocator, mod: *const zygos.Module) void {
    if (comptime zygos.is_minimal_profile or !zygos.dwarf.is_enabled) return;
    var has_dwarf = false;
    for (mod.custom_sections) |sec| {
        if (std.mem.eql(u8, sec.name, ".debug_line") or std.mem.eql(u8, sec.name, ".debug_info")) {
            has_dwarf = true;
            break;
        }
    }
    if (!has_dwarf) return;
    var dwarf_ctx = zygos.dwarf.DwarfContext.init(allocator);
    defer dwarf_ctx.deinit();
    dwarf_ctx.loadFromSections(mod.custom_sections);
    dwarf_ctx.decodeAll() catch return;
    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    dwarf_ctx.formatStackDump(&[_]usize{0}, &aw.writer) catch return;
    if (aw.written().len > 0) {
        std.debug.print("DWARF Stack Dump:\n{s}", .{aw.written()});
    }
}

/// Hooks up the CLI Store telemetry: creates the manager and hands it to the Store,
/// which then records spans in instantiate/invoke and handles destruction.
pub fn iniciarTelemetria(store: *zygos.Store) void {
    if (comptime zygos.is_minimal_profile) return;
    if (store.telemetry != null) return;
    store.telemetry = zygos.telemetry.TelemetryManager.init(store.allocator) catch null;
}

/// CLI control socket (behind the --control-socket flag, off by
/// default): brings up the RuntimeControlSocket pointing at the live Store.
pub fn iniciarSocketControle(allocator: std.mem.Allocator, store: *zygos.Store, ligado: bool) ?*zygos.debug.control_socket.RuntimeControlSocket {
    if (comptime zygos.is_minimal_profile) return null;
    if (!ligado) return null;
    const socket = allocator.create(zygos.debug.control_socket.RuntimeControlSocket) catch return null;
    socket.* = zygos.debug.control_socket.RuntimeControlSocket.init(allocator, store, "zygos-control.sock");
    socket.start() catch {
        std.debug.print("[Aviso] Nao foi possivel iniciar o socket de controle.\n", .{});
        allocator.destroy(socket);
        return null;
    };
    return socket;
}

/// Encerra o socket de controle e libera a estrutura criada na subida.
pub fn pararSocketControle(allocator: std.mem.Allocator, socket: *zygos.debug.control_socket.RuntimeControlSocket) void {
    socket.stop();
    allocator.destroy(socket);
}
