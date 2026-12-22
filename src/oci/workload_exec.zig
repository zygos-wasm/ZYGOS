//! oci/workload_exec.zig - Container Workload Execution & Linux Namespace Fork Isolation
const std = @import("std");
const builtin = @import("builtin");
const vm = @import("../vm.zig");
const wasi = @import("../wasi.zig");
const preview2 = @import("../wasi/preview2.zig");
const async_net = @import("../wasi/async.zig");
const module = @import("../module.zig");
const zygos = @import("../zygos.zig");
const binary_image = @import("../aot/binary_image.zig");
const spec = @import("spec.zig");
const isolation = @import("isolation.zig");

pub const ZYGOSMOD_MAGIC = "ZYGOSMOD";

pub const LoadedWorkloadModule = union(enum) {
    zero_copy: binary_image.MappedBinaryImage,
    parsed: vm.Module,

    pub fn modulePtr(self: *const LoadedWorkloadModule) *const vm.Module {
        return switch (self.*) {
            .zero_copy => |*mapped| &mapped.mod,
            .parsed => |*mod| mod,
        };
    }

    pub fn isZeroCopy(self: *const LoadedWorkloadModule) bool {
        return self.* == .zero_copy;
    }

    pub fn usedFlatV3FastPath(self: *const LoadedWorkloadModule) bool {
        return switch (self.*) {
            .zero_copy => |*mapped| mapped.usedFlatV3FastPath(),
            .parsed => false,
        };
    }

    pub fn deinit(self: *LoadedWorkloadModule) void {
        switch (self.*) {
            .zero_copy => |*mapped| mapped.deinit(),
            .parsed => |*mod| mod.deinit(),
        }
    }
};

pub fn hasZygosModHeader(bytes: []const u8) bool {
    return bytes.len >= ZYGOSMOD_MAGIC.len and std.mem.eql(u8, bytes[0..ZYGOSMOD_MAGIC.len], ZYGOSMOD_MAGIC);
}

pub fn isZygosModFile(file_path: []const u8) bool {
    var cwd = std.Io.Dir.cwd();
    var file = cwd.openFile(std.Options.debug_io, file_path, .{}) catch return false;
    defer file.close(std.Options.debug_io);
    var magic: [ZYGOSMOD_MAGIC.len]u8 = undefined;
    const n = file.readPositionalAll(std.Options.debug_io, &magic, 0) catch return false;
    return n == ZYGOSMOD_MAGIC.len and hasZygosModHeader(&magic);
}

/// Detects `"ZYGOSMOD"` / `.zygos_mod` images and maps them zero-copy via
/// `BinaryImageLoader.mapBinaryImageZeroCopy`, falling back to standard `.wasm` parsing otherwise.
pub fn loadWorkloadModule(allocator: std.mem.Allocator, file_path: []const u8) !LoadedWorkloadModule {
    if (isZygosModFile(file_path)) {
        const mapped = try binary_image.BinaryImageLoader.mapBinaryImageZeroCopy(allocator, file_path);
        return .{ .zero_copy = mapped };
    }
    const bytecode = try std.Io.Dir.cwd().readFileAlloc(
        std.Options.debug_io,
        file_path,
        allocator,
        std.Io.Limit.limited(1024 * 1024 * 128),
    );
    defer allocator.free(bytecode);

    const parsed_mod = try zygos.parseAndValidate(allocator, bytecode);
    return .{ .parsed = parsed_mod };
}

pub fn executeWorkloadFileInProcess(
    allocator: std.mem.Allocator,
    mutex: *module.BlockingMutex,
    active_stores: *std.StringHashMap(*vm.Store),
    id: []const u8,
    state: ContainerState,
    config: *const OciConfig,
    file_path: []const u8,
) !void {
    var loaded = try loadWorkloadModule(allocator, file_path);
    defer loaded.deinit();
    try executeInProcess(allocator, mutex, active_stores, id, state, config, loaded.modulePtr());
}

pub fn executeWorkloadFileLinuxIsolated(
    allocator: std.mem.Allocator,
    state: ContainerState,
    config: *const OciConfig,
    file_path: []const u8,
) !void {
    var loaded = try loadWorkloadModule(allocator, file_path);
    defer loaded.deinit();
    try executeLinuxIsolated(state, config, loaded.modulePtr());
}

const OciConfig = spec.OciConfig;
const ContainerState = spec.ContainerState;
const active_instances = &spec.active_instances;
const cpu_time_ms = &spec.cpu_time_ms;
const allocated_bytes = &spec.allocated_bytes;
const traps_total = &spec.traps_total;

pub fn executeInProcess(
    allocator: std.mem.Allocator,
    mutex: *module.BlockingMutex,
    active_stores: *std.StringHashMap(*vm.Store),
    id: []const u8,
    state: ContainerState,
    config: *const OciConfig,
    wasm_module: *const vm.Module,
) !void {
    var store: vm.Store = undefined;
    if (state.memory_limit_bytes) |limit| {
        if (limit > 0) {
            store = try vm.Store.initLimited(allocator, @intCast(limit));
        } else {
            store = vm.Store.init(allocator);
        }
    } else {
        store = vm.Store.init(allocator);
    }
    defer store.deinit();

    const active_key = try allocator.dupe(u8, id);
    var key_in_map = false;
    errdefer if (!key_in_map) allocator.free(active_key);
    {
        mutex.lock();
        defer mutex.unlock();
        if (active_stores.fetchRemove(id)) |old_kv| {
            allocator.free(old_kv.key);
        }
        try active_stores.put(active_key, &store);
        key_in_map = true;
    }

    defer {
        mutex.lock();
        defer mutex.unlock();
        if (active_stores.fetchRemove(id)) |kv| {
            allocator.free(kv.key);
        }
    }

    var epoch_mgr = vm.epoch.EpochManager.init(10);
    try epoch_mgr.start();
    defer epoch_mgr.stop();

    store.attachEpochManager(&epoch_mgr);
    store.enforce_security_audit = true;
    isolation.registerSignalHandlers();
    if (state.cpu_limit_ms) |limit_ms| {
        const atomic64 = @import("../sync/atomic64.zig");
        if (limit_ms > 0) {
            const ticks = @max(1, @divTrunc(limit_ms, 10));
            const cur_epoch = atomic64.loadPtr(u64, store.epoch_ptr.?, .acquire);
            atomic64.storePtr(u64, &store.epoch_deadline, cur_epoch + @as(u64, @intCast(ticks)), .release);
        } else {
            atomic64.storePtr(u64, &store.epoch_deadline, std.math.maxInt(u64), .release);
        }
    } else {
        @import("../sync/atomic64.zig").storePtr(u64, &store.epoch_deadline, std.math.maxInt(u64), .release);
    }

    isolation.applyCgroupsV2Limits(&store);

    try isolation.registerActiveStore(&store);
    defer isolation.unregisterActiveStore(&store);
    isolation.registerSignalHandlers();

    var wasi_ctx = try wasi.WasiContext.init(allocator);
    defer wasi_ctx.deinit();

    for (config.process.args) |arg| {
        try wasi_ctx.addArg(arg);
    }
    if (config.process.env) |envs| {
        for (envs) |kv| {
            try wasi_ctx.env.append(wasi_ctx.allocator, try wasi_ctx.allocator.dupe(u8, kv));
        }
    }
    if (config.mounts) |mounts| {
        for (mounts) |mount| {
            try wasi_ctx.addPreopen(mount.destination, mount.source);
        }
    }

    var log_multiplexer = isolation.OciLogMultiplexer{};
    wasi_ctx.io = .{
        .write_fn = isolation.OciLogMultiplexer.writeCallback,
        .opaque_ctx = &log_multiplexer,
    };
    store.wasi_ctx = &wasi_ctx;

    _ = active_instances.fetchAdd(1, .release);
    defer _ = active_instances.fetchSub(1, .release);

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();
    try wasi.linkWasi(allocator, &store, &linker);

    var el = async_net.EventLoop.init(allocator);
    defer el.deinit();
    var fw = try async_net.Firewall.init(allocator, .{});
    defer fw.deinit();

    var prev2 = preview2.Preview2Context.init(allocator, &el, &fw);
    defer prev2.deinit();
    try prev2.registerImports(&store, &linker);

    const inst = try vm.instantiateUnchecked(allocator, &store, wasm_module, &linker);
    defer inst.deinit();

    if (store.quota_allocator) |qa| {
        _ = allocated_bytes.store(qa.allocated_memory.load(.acquire), .release);
    } else if (store.mems.items.len > 0) {
        _ = allocated_bytes.store(store.mems.items[0].data.len, .release);
    }

    const start_time = std.Io.Clock.awake.now(std.Options.debug_io).toMilliseconds();
    const results = inst.invokeFunctionName(allocator, &store, "_start", &.{}) catch |err| {
        _ = traps_total.fetchAdd(1, .release);
        return err;
    };
    const end_time = std.Io.Clock.awake.now(std.Options.debug_io).toMilliseconds();
    const duration = end_time - start_time;
    if (duration > 0) {
        _ = cpu_time_ms.fetchAdd(@intCast(duration), .release);
    }
    allocator.free(results);
}

fn runLinuxIsolatedChild(
    ca: std.mem.Allocator,
    state: ContainerState,
    config: *const OciConfig,
    wasm_module: *const vm.Module,
) !void {
    _ = try isolation.enforceLinuxNamespaceIsolation();

    var store = if (state.memory_limit_bytes) |limit|
        (if (limit > 0) try vm.Store.initLimited(ca, @intCast(limit)) else vm.Store.init(ca))
    else
        vm.Store.init(ca);
    defer store.deinit();

    var epoch_mgr = vm.epoch.EpochManager.init(10);
    try epoch_mgr.start();
    defer epoch_mgr.stop();

    store.attachEpochManager(&epoch_mgr);
    store.enforce_security_audit = true;
    if (state.cpu_limit_ms) |limit_ms| {
        const atomic64 = @import("../sync/atomic64.zig");
        if (limit_ms > 0) {
            const ticks = @max(1, @divTrunc(limit_ms, 10));
            const cur_epoch = atomic64.loadPtr(u64, store.epoch_ptr.?, .acquire);
            atomic64.storePtr(u64, &store.epoch_deadline, cur_epoch + @as(u64, @intCast(ticks)), .release);
        } else {
            atomic64.storePtr(u64, &store.epoch_deadline, std.math.maxInt(u64), .release);
        }
    } else {
        @import("../sync/atomic64.zig").storePtr(u64, &store.epoch_deadline, std.math.maxInt(u64), .release);
    }
    isolation.registerSignalHandlers();
    try isolation.registerActiveStore(&store);
    defer isolation.unregisterActiveStore(&store);
    isolation.applyCgroupsV2Limits(&store);

    var wasi_ctx = try wasi.WasiContext.init(ca);
    defer wasi_ctx.deinit();
    for (config.process.args) |arg| {
        try wasi_ctx.addArg(arg);
    }
    if (config.process.env) |envs| {
        for (envs) |kv| {
            try wasi_ctx.env.append(wasi_ctx.allocator, try wasi_ctx.allocator.dupe(u8, kv));
        }
    }
    if (config.mounts) |mounts| {
        for (mounts) |mount| {
            try wasi_ctx.addPreopen(mount.destination, mount.source);
        }
    }
    var log_mux = isolation.OciLogMultiplexer{};
    wasi_ctx.io = .{ .write_fn = isolation.OciLogMultiplexer.writeCallback, .opaque_ctx = &log_mux };
    store.wasi_ctx = &wasi_ctx;

    var linker = vm.Linker.init(ca);
    defer linker.deinit();
    try wasi.linkWasi(ca, &store, &linker);
    var el = async_net.EventLoop.init(ca);
    defer el.deinit();
    var fw = try async_net.Firewall.init(ca, .{});
    defer fw.deinit();
    var prev2 = preview2.Preview2Context.init(ca, &el, &fw);
    defer prev2.deinit();
    try prev2.registerImports(&store, &linker);

    const inst = try vm.instantiateUnchecked(ca, &store, wasm_module, &linker);
    defer inst.deinit();
    _ = try inst.invokeFunctionName(ca, &store, "_start", &.{});
}

pub fn executeLinuxIsolated(
    state: ContainerState,
    config: *const OciConfig,
    wasm_module: *const vm.Module,
) !void {
    if (comptime builtin.os.tag != .linux) return;

    var err_pipe: [2]std.posix.fd_t = undefined;
    if (std.os.linux.errno(std.os.linux.pipe2(&err_pipe, .{ .CLOEXEC = true })) != .SUCCESS) {
        return error.SystemResources;
    }

    const raw_pid = std.c.fork();
    if (raw_pid < 0) {
        _ = std.c.close(err_pipe[0]);
        _ = std.c.close(err_pipe[1]);
        return error.SystemResources;
    }

    if (raw_pid == 0) {
        _ = std.c.close(err_pipe[0]);
        var child_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        const ca = child_arena.allocator();

        if (runLinuxIsolatedChild(ca, state, config, wasm_module)) |_| {
            _ = std.c.close(err_pipe[1]);
            std.os.linux.exit_group(0);
        } else |err| {
            const name = @errorName(err);
            _ = std.c.write(err_pipe[1], name.ptr, name.len);
            _ = std.c.close(err_pipe[1]);
            std.os.linux.exit_group(1);
        }
    }

    _ = std.c.close(err_pipe[1]);
    const child_pid: std.posix.pid_t = @intCast(raw_pid);

    var err_buf: [128]u8 = undefined;
    var err_len: usize = 0;
    while (err_len < err_buf.len) {
        const n = std.c.read(err_pipe[0], err_buf[err_len..].ptr, err_buf.len - err_len);
        if (n <= 0) break;
        err_len += @intCast(n);
    }
    _ = std.c.close(err_pipe[0]);

    var status: i32 = 0;
    while (true) {
        const w = std.c.waitpid(child_pid, &status, 0);
        if (w >= 0) break;
        const e: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
        if (e != .INTR) break;
    }

    if (err_len > 0) {
        const ename = err_buf[0..err_len];
        if (std.mem.eql(u8, ename, "ExportNotFound")) return error.ExportNotFound;
        if (std.mem.eql(u8, ename, "SecurityViolationPathTraversal")) return error.SecurityViolationPathTraversal;
        if (std.mem.eql(u8, ename, "PermissionDenied")) return error.PermissionDenied;
        if (std.mem.eql(u8, ename, "ContainerIsolationFailed")) return error.ContainerIsolationFailed;
        _ = traps_total.fetchAdd(1, .release);
        return error.ContainerWorkloadFailed;
    }

    const status_u32: u32 = @bitCast(status);
    if (!std.posix.W.IFEXITED(status_u32) or std.posix.W.EXITSTATUS(status_u32) != 0) {
        _ = traps_total.fetchAdd(1, .release);
        return error.ContainerWorkloadFailed;
    }
}

test "OCI workload_exec zero-copy .zygos_mod detection and .wasm fallback" {
    const allocator = std.testing.allocator;
    const test_dir = "tests/test_workload_exec_zygosmod";
    std.Io.Dir.cwd().deleteTree(std.Options.debug_io, test_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(std.Options.debug_io, test_dir);
    defer std.Io.Dir.cwd().deleteTree(std.Options.debug_io, test_dir) catch {};

    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00, 0x07, 0x0A, 0x01, 0x06, '_',  's',
        't',  'a',  'r',  't',  0x00, 0x00, 0x0A, 0x04,
        0x01, 0x02, 0x00, 0x0B,
    };

    const wasm_path = test_dir ++ "/app.wasm";
    const mod_path = test_dir ++ "/app.zygos_mod";

    try std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{ .sub_path = wasm_path, .data = &wasm_bytes });
    var parsed = try zygos.parseAndValidate(allocator, &wasm_bytes);
    defer parsed.deinit();
    try binary_image.BinaryImageLoader.saveBinaryImage(allocator, &parsed, mod_path);

    try std.testing.expect(hasZygosModHeader(ZYGOSMOD_MAGIC));
    try std.testing.expect(!hasZygosModHeader(&wasm_bytes));
    try std.testing.expect(isZygosModFile(mod_path));
    try std.testing.expect(!isZygosModFile(wasm_path));

    var loaded_zc = try loadWorkloadModule(allocator, mod_path);
    defer loaded_zc.deinit();
    try std.testing.expect(loaded_zc.isZeroCopy());
    try std.testing.expect(loaded_zc.zero_copy.containsPtr(loaded_zc.modulePtr().codes[0].code.ptr));

    var loaded_wasm = try loadWorkloadModule(allocator, wasm_path);
    defer loaded_wasm.deinit();
    try std.testing.expect(!loaded_wasm.isZeroCopy());
    try std.testing.expect(!loaded_wasm.usedFlatV3FastPath());
    try std.testing.expectEqual(@as(usize, 1), loaded_wasm.modulePtr().codes.len);

    const mod_v3_path = test_dir ++ "/app_v3.zygos_mod";
    try binary_image.BinaryImageLoader.saveBinaryImageV3(allocator, &parsed, mod_v3_path);
    var loaded_v3 = try loadWorkloadModule(allocator, mod_v3_path);
    defer loaded_v3.deinit();
    try std.testing.expect(loaded_v3.isZeroCopy());
    try std.testing.expect(loaded_v3.usedFlatV3FastPath());
    try std.testing.expect(loaded_v3.zero_copy.containsPtr(loaded_v3.modulePtr().codes[0].code.ptr));
}
