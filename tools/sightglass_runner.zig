const std = @import("std");
const zygos = @import("zygos");
const builtin = @import("builtin");

pub const BenchmarkResult = struct {
    name: []const u8,
    mode: []const u8,
    compile_time_ns: u64,
    instantiate_time_ns: u64,
    execution_time_ns: u64,
    iterations: u64,
    rss_kb: usize,
};

const ResolvedTarget = struct {
    func_addr: u32,
    func_idx: u32,
    args: []const zygos.types.Value,
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var wasm_path: ?[]const u8 = null;
    var func_override: ?[]const u8 = null;
    var iterations: u64 = 1000;
    var use_jit = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--wasm") and i + 1 < args.len) {
            wasm_path = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--func") and i + 1 < args.len) {
            func_override = args[i + 1];
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--iters") and i + 1 < args.len) {
            iterations = try std.fmt.parseInt(u64, args[i + 1], 10);
            i += 1;
        } else if (std.mem.eql(u8, args[i], "--jit")) {
            use_jit = true;
        }
    }

    if (use_jit and !zygos.has_native_jit) {
        return error.JitNotSupported;
    }

    std.debug.print("\n------------------------------------------------------------\n", .{});
    std.debug.print("  ZYGOS Official Sightglass Bytecode Alliance Benchmark Runner\n", .{});
    std.debug.print("------------------------------------------------------------\n\n", .{});

    if (wasm_path) |path| {
        const result = try runBenchmarkOnWasm(allocator, init.io, path, func_override, iterations, use_jit);
        printBenchmarkResult(result);
    } else {
        const workloads_wasm = @embedFile("sightglass/workloads.wasm");
        const workloads = [_]struct {
            name: []const u8,
            func: []const u8,
            args: []const zygos.types.Value,
        }{
            .{ .name = "shootout-ackermann(3,1)", .func = "ack", .args = &.{ .{ .i32 = 3 }, .{ .i32 = 1 } } },
            .{ .name = "shootout-fib2(15)", .func = "fib", .args = &.{.{ .i32 = 15 }} },
            .{ .name = "shootout-matrix(12x12)", .func = "matmul", .args = &.{.{ .i32 = 12 }} },
        };

        for (workloads) |wl| {
            const res = try runBenchmarkWorkload(allocator, wl.name, workloads_wasm, wl.func, wl.args, iterations, use_jit);
            printBenchmarkResult(res);
        }
    }
}

fn runBenchmarkOnWasm(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    func_override: ?[]const u8,
    iterations: u64,
    use_jit: bool,
) !BenchmarkResult {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, std.Io.Limit.limited(64 * 1024 * 1024));
    defer allocator.free(bytes);
    return runBenchmarkInMemory(allocator, std.Io.Dir.path.basename(path), bytes, func_override, iterations, use_jit);
}

fn getCurrentRssKb() usize {
    if (comptime builtin.os.tag == .windows) {
        const psapi = struct {
            const PROCESS_MEMORY_COUNTERS = extern struct {
                cb: u32,
                PageFaultCount: u32,
                PeakWorkingSetSize: usize,
                WorkingSetSize: usize,
                QuotaPeakPagedPoolUsage: usize,
                QuotaPagedPoolUsage: usize,
                QuotaPeakNonPagedPoolUsage: usize,
                QuotaNonPagedPoolUsage: usize,
                PagefileUsage: usize,
                PeakPagefileUsage: usize,
            };
            extern "psapi" fn GetProcessMemoryInfo(hProcess: ?*anyopaque, ppsmemCounters: *PROCESS_MEMORY_COUNTERS, cb: u32) callconv(.winapi) i32;
        };
        const kernel32 = struct {
            extern "kernel32" fn GetCurrentProcess() callconv(.winapi) ?*anyopaque;
        };
        var pmc: psapi.PROCESS_MEMORY_COUNTERS = undefined;
        pmc.cb = @sizeOf(psapi.PROCESS_MEMORY_COUNTERS);
        if (psapi.GetProcessMemoryInfo(kernel32.GetCurrentProcess(), &pmc, pmc.cb) != 0) {
            return pmc.WorkingSetSize / 1024;
        }
        return 0;
    } else if (comptime builtin.os.tag == .linux) {
        var buf: [128]u8 = undefined;
        const fd = std.posix.openat(std.posix.AT.FDCWD, "/proc/self/statm", .{ .ACCMODE = .RDONLY }, 0) catch return 0;
        defer _ = std.os.linux.close(fd);
        const len = std.posix.read(fd, &buf) catch return 0;
        var it = std.mem.tokenizeScalar(u8, buf[0..len], ' ');
        _ = it.next();
        if (it.next()) |res_pages_str| {
            const pages = std.fmt.parseInt(usize, res_pages_str, 10) catch return 0;
            const page_kb = @max(@as(usize, 1), std.heap.pageSize() / 1024);
            return pages * page_kb;
        }
        return 0;
    } else {
        return 0;
    }
}

fn findExportFunc(inst: *const zygos.Instance, name: []const u8) ?struct { func_addr: u32, func_idx: u32 } {
    for (inst.exports) |exp| {
        if (std.mem.eql(u8, exp.name, name) and exp.value == .func) {
            const addr = exp.value.func;
            for (inst.func_addrs, 0..) |a, idx| {
                if (a == addr) {
                    return .{ .func_addr = addr, .func_idx = @intCast(idx) };
                }
            }
        }
    }
    return null;
}

fn resolveDefaultTarget(inst: *const zygos.Instance, func_override: ?[]const u8) !ResolvedTarget {
    if (func_override) |name| {
        const found = findExportFunc(inst, name) orelse return error.ExportNotFound;
        return .{ .func_addr = found.func_addr, .func_idx = found.func_idx, .args = &.{} };
    }

    const candidates = [_]struct { name: []const u8, args: []const zygos.types.Value }{
        .{ .name = "_start", .args = &.{} },
        .{ .name = "fib", .args = &.{.{ .i32 = 10 }} },
        .{ .name = "add", .args = &.{ .{ .i32 = 15 }, .{ .i32 = 27 } } },
    };

    for (candidates) |cand| {
        if (findExportFunc(inst, cand.name)) |found| {
            return .{ .func_addr = found.func_addr, .func_idx = found.func_idx, .args = cand.args };
        }
    }
    return error.ExportNotFound;
}

fn valueToI64(val: zygos.types.Value) !i64 {
    return switch (val) {
        .i32 => |v| @as(i64, v),
        .i64 => |v| v,
        .f32 => |v| @as(i64, @as(u32, @bitCast(v))),
        .f64 => |v| @bitCast(v),
        else => error.UnsupportedJitArgType,
    };
}

fn executeResolvedLoop(
    allocator: std.mem.Allocator,
    store: *zygos.Store,
    mod: *const zygos.Module,
    inst: *zygos.Instance,
    target: ResolvedTarget,
    iterations: u64,
    use_jit: bool,
) !u64 {
    if (use_jit) {
        if (comptime !zygos.has_native_jit) return error.JitNotSupported;

        const dispatcher = try zygos.jit.compileModuleJit(allocator, mod, false);
        defer {
            dispatcher.detachFromStore(store);
            if (dispatcher.decRef()) {
                dispatcher.deinit();
                allocator.destroy(dispatcher);
            }
        }
        dispatcher.attachToStore(store);

        const prev_active = store.active_instance;
        store.active_instance = inst;
        defer store.active_instance = prev_active;

        const i64_args = try allocator.alloc(i64, target.args.len);
        defer allocator.free(i64_args);
        for (target.args, 0..) |arg, idx| {
            i64_args[idx] = try valueToI64(arg);
        }

        const t_start = zygos.telemetry.getNsTimestamp();
        var it: u64 = 0;
        while (it < iterations) : (it += 1) {
            _ = try dispatcher.invoke(store, target.func_idx, i64_args);
        }
        return zygos.telemetry.getNsTimestamp() -| t_start;
    }

    const t_start = zygos.telemetry.getNsTimestamp();
    var it: u64 = 0;
    while (it < iterations) : (it += 1) {
        const res = try zygos.invoke(allocator, store, target.func_addr, target.args);
        allocator.free(res);
    }
    return zygos.telemetry.getNsTimestamp() -| t_start;
}

fn runBenchmarkWorkload(
    allocator: std.mem.Allocator,
    name: []const u8,
    bytes: []const u8,
    func_name: []const u8,
    args: []const zygos.types.Value,
    iterations: u64,
    use_jit: bool,
) !BenchmarkResult {
    const t0 = zygos.telemetry.getNsTimestamp();
    var mod = try zygos.parseAndValidate(allocator, bytes);
    defer mod.deinit();
    const compile_ns = zygos.telemetry.getNsTimestamp() -| t0;

    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    try zygos.wasi.linkWasi(allocator, &store, &linker);

    const t1 = zygos.telemetry.getNsTimestamp();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    const instantiate_ns = zygos.telemetry.getNsTimestamp() -| t1;

    const found = findExportFunc(inst, func_name) orelse return error.ExportNotFound;
    const target = ResolvedTarget{
        .func_addr = found.func_addr,
        .func_idx = found.func_idx,
        .args = args,
    };

    const exec_ns = try executeResolvedLoop(allocator, &store, &mod, inst, target, iterations, use_jit);

    return BenchmarkResult{
        .name = name,
        .mode = if (use_jit) "JIT" else "Interpreter",
        .compile_time_ns = compile_ns,
        .instantiate_time_ns = instantiate_ns,
        .execution_time_ns = exec_ns,
        .iterations = iterations,
        .rss_kb = getCurrentRssKb(),
    };
}

fn runBenchmarkInMemory(
    allocator: std.mem.Allocator,
    name: []const u8,
    bytes: []const u8,
    func_override: ?[]const u8,
    iterations: u64,
    use_jit: bool,
) !BenchmarkResult {
    const t0 = zygos.telemetry.getNsTimestamp();
    var mod = try zygos.parseAndValidate(allocator, bytes);
    defer mod.deinit();
    const compile_ns = zygos.telemetry.getNsTimestamp() -| t0;

    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    try zygos.wasi.linkWasi(allocator, &store, &linker);

    const t1 = zygos.telemetry.getNsTimestamp();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    const instantiate_ns = zygos.telemetry.getNsTimestamp() -| t1;

    const target = try resolveDefaultTarget(inst, func_override);
    const exec_ns = try executeResolvedLoop(allocator, &store, &mod, inst, target, iterations, use_jit);

    return BenchmarkResult{
        .name = name,
        .mode = if (use_jit) "JIT" else "Interpreter",
        .compile_time_ns = compile_ns,
        .instantiate_time_ns = instantiate_ns,
        .execution_time_ns = exec_ns,
        .iterations = iterations,
        .rss_kb = getCurrentRssKb(),
    };
}

fn printBenchmarkResult(res: BenchmarkResult) void {
    const avg_exec_ns = if (res.iterations > 0) res.execution_time_ns / res.iterations else 0;
    const mops = if (avg_exec_ns > 0) @as(f64, 1000.0) / @as(f64, @floatFromInt(avg_exec_ns)) else 0.0;

    std.debug.print("  [Sightglass Workload: {s} ({s})]\n", .{ res.name, res.mode });
    std.debug.print("    Compilation Time   : {d:>8} ns ({d:.3} ms)\n", .{ res.compile_time_ns, @as(f64, @floatFromInt(res.compile_time_ns)) / 1_000_000.0 });
    std.debug.print("    Instantiation Time : {d:>8} ns ({d:.3} us)\n", .{ res.instantiate_time_ns, @as(f64, @floatFromInt(res.instantiate_time_ns)) / 1_000.0 });
    std.debug.print("    Total Exec ({d} it): {d:>8} ns ({d:.3} ms)\n", .{ res.iterations, res.execution_time_ns, @as(f64, @floatFromInt(res.execution_time_ns)) / 1_000_000.0 });
    std.debug.print("    Avg Invocation     : {d:>8} ns/op\n", .{avg_exec_ns});
    std.debug.print("    Throughput         : {d:>8.2} Mops/sec\n", .{mops});
    std.debug.print("    Estimated RSS      : {d:>8} KB\n", .{res.rss_kb});
    std.debug.print("------------------------------------------------------------\n", .{});
}
