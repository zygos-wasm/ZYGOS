//! oci/manager.zig - OCI Container Lifecycle Manager and Daemon Server
const std = @import("std");
const vm = @import("../vm.zig");
const builtin = @import("builtin");
const zygos = @import("../zygos.zig");
const spec = @import("spec.zig");
const isolation = @import("isolation.zig");
const ipc = @import("ipc.zig");
const path_guard = @import("path_guard.zig");
const workload_exec = @import("workload_exec.zig");
const daemon_loop = @import("daemon_loop.zig");

pub const OciConfig = spec.OciConfig;
pub const ContainerState = spec.ContainerState;
pub const ParsedState = spec.ParsedState;
pub const IpcRequest = ipc.IpcRequest;
pub const IpcResponse = ipc.IpcResponse;
pub const ParsedResponse = ipc.ParsedResponse;
pub const formatMetrics = ipc.formatMetrics;
pub const sleepMs = ipc.sleepMs;
pub const applyCgroupsV2Limits = isolation.applyCgroupsV2Limits;
pub const enforceLinuxNamespaceIsolation = isolation.enforceLinuxNamespaceIsolation;
pub const registerSignalHandlers = isolation.registerSignalHandlers;
pub const OciLogMultiplexer = isolation.OciLogMultiplexer;

const module = @import("../module.zig");
const BlockingMutex = module.BlockingMutex;

fn closeChildHandleIfWindows(child: std.process.Child) void {
    if (comptime builtin.os.tag == .windows) {
        if (child.id) |h| {
            const k32 = struct {
                pub extern "kernel32" fn CloseHandle(hObject: std.os.windows.HANDLE) callconv(.winapi) i32;
            };
            _ = k32.CloseHandle(h);
        }
    }
}

pub fn runContainerWorkloadErr(mgr: *const OciManager, id: []const u8) anyerror!void {
    return mgr.runContainerWorkload(id);
}

pub const DEFAULT_IDLE_TIMEOUT_MS: u64 = 10_000;

pub const OciManager = struct {
    allocator: std.mem.Allocator,
    state_dir: []const u8,
    self_exe: []const u8,
    mutex: BlockingMutex,
    active_stores: std.StringHashMap(*vm.Store),
    idle_timeout_ms: ?u64 = DEFAULT_IDLE_TIMEOUT_MS,

    pub fn init(allocator: std.mem.Allocator, state_dir: []const u8, self_exe: []const u8) !OciManager {
        std.Io.Dir.cwd().createDirPath(std.Options.debug_io, state_dir) catch |err| {
            if (err != error.PathAlreadyExists) return err;
        };
        path_guard.restrictDirPermissions(state_dir);
        const state_copy = try allocator.dupe(u8, state_dir);
        errdefer allocator.free(state_copy);
        const exe_copy = try allocator.dupe(u8, self_exe);
        return OciManager{
            .allocator = allocator,
            .state_dir = state_copy,
            .self_exe = exe_copy,
            .mutex = .{},
            .active_stores = std.StringHashMap(*vm.Store).init(allocator),
        };
    }

    pub fn deinit(self: *OciManager) void {
        var it = self.active_stores.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.active_stores.deinit();
        self.allocator.free(self.state_dir);
        self.allocator.free(self.self_exe);
    }

    fn getStateFilePath(self: *const OciManager, id: []const u8, buf: []u8) ![]const u8 {
        try path_guard.validateContainerId(id);
        return try std.fmt.bufPrint(buf, "{s}/{s}.json", .{ self.state_dir, id });
    }

    fn writeStateLocked(self: *const OciManager, state: *const ContainerState) !void {
        var path_buf: [512]u8 = undefined;
        const path = try self.getStateFilePath(state.id, &path_buf);

        var stream = std.Io.Writer.Allocating.init(self.allocator);
        defer stream.deinit();
        try std.json.Stringify.value(state, .{}, &stream.writer);
        try path_guard.writeRestrictedFile(path, stream.written());
    }

    fn readStateLocked(self: *const OciManager, id: []const u8) !ParsedState {
        var path_buf: [512]u8 = undefined;
        const path = try self.getStateFilePath(id, &path_buf);

        const arena_ptr = try self.allocator.create(std.heap.ArenaAllocator);
        errdefer self.allocator.destroy(arena_ptr);
        arena_ptr.* = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena_ptr.deinit();
        const arena_allocator = arena_ptr.allocator();

        const content = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, path, arena_allocator, std.Io.Limit.limited(1024 * 1024));
        const parsed_val = try std.json.parseFromSliceLeaky(ContainerState, arena_allocator, content, .{});

        return ParsedState{
            .value = parsed_val,
            .arena = arena_ptr,
            .backing_allocator = self.allocator,
        };
    }

    pub fn saveState(self: *const OciManager, state: *const ContainerState) !void {
        const m = @constCast(&self.mutex);
        m.lock();
        defer m.unlock();
        try self.writeStateLocked(state);
    }

    pub fn loadState(self: *const OciManager, id: []const u8) !ParsedState {
        const m = @constCast(&self.mutex);
        m.lock();
        defer m.unlock();
        return try self.readStateLocked(id);
    }

    pub fn deleteState(self: *const OciManager, id: []const u8) !void {
        const m = @constCast(&self.mutex);
        m.lock();
        defer m.unlock();

        var path_buf: [512]u8 = undefined;
        const path = try self.getStateFilePath(id, &path_buf);
        try std.Io.Dir.cwd().deleteFile(std.Options.debug_io, path);
    }

    pub fn runDaemon(self: *OciManager, container_id: []const u8) !void {
        _ = self;
        std.debug.print("[OCI DAEMON] Running container {s}\n", .{container_id});
    }

    fn loadConfigHooks(self: *const OciManager, arena_alloc: std.mem.Allocator, bundle_path: []const u8) ?spec.OciHooks {
        _ = self;
        var cfg_buf: [1024]u8 = undefined;
        const cfg_path = std.fmt.bufPrint(&cfg_buf, "{s}/config.json", .{bundle_path}) catch return null;
        const cfg_bytes = std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, cfg_path, arena_alloc, std.Io.Limit.limited(1024 * 1024)) catch return null;
        const cfg = std.json.parseFromSliceLeaky(OciConfig, arena_alloc, cfg_bytes, .{ .ignore_unknown_fields = true }) catch return null;
        return cfg.hooks;
    }

    pub fn createContainer(self: *const OciManager, io: anytype, id: []const u8, bundle_path: []const u8, self_exe: ?[]const u8) !void {
        try path_guard.validateContainerId(id);
        if (path_guard.hasTraversalComponent(bundle_path)) return error.SecurityViolationPathTraversal;

        var state_path_buf: [512]u8 = undefined;
        const existing_path = try self.getStateFilePath(id, &state_path_buf);
        if (std.Io.Dir.cwd().access(std.Options.debug_io, existing_path, .{})) |_| {
            return error.ContainerAlreadyExists;
        } else |_| {}

        var path_buf: [1024]u8 = undefined;
        const config_path = try std.fmt.bufPrint(&path_buf, "{s}/config.json", .{bundle_path});
        try path_guard.validatePathWithinBase(self.allocator, bundle_path, config_path);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const arena_allocator = arena.allocator();

        const config_content = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, config_path, arena_allocator, std.Io.Limit.limited(1024 * 1024));
        const config = try std.json.parseFromSliceLeaky(OciConfig, arena_allocator, config_content, .{ .ignore_unknown_fields = true });
        if (!std.mem.startsWith(u8, config.ociVersion, "1.") or config.ociVersion.len < 3) {
            return error.UnsupportedOciVersion;
        }
        if (config.process.args.len == 0) return error.InvalidOciConfig;

        var mem_limit: ?i64 = null;
        var cpu_limit_ms: ?i64 = null;
        if (config.linux) |linux| {
            if (linux.resources) |res| {
                if (res.memory) |mem| {
                    if (mem.limit) |lim| {
                        mem_limit = if (lim > 0) lim else null;
                    }
                }
                if (res.cpu) |cpu| {
                    if (cpu.quota) |q| {
                        if (q > 0) {
                            const p = cpu.period orelse 100000;
                            if (p == 0) return error.InvalidCpuPeriod;
                            const q_us = std.math.mul(i64, q, 1000) catch std.math.maxInt(i64);
                            cpu_limit_ms = @divTrunc(q_us, @as(i64, @intCast(p)));
                        } else {
                            cpu_limit_ms = null;
                        }
                    }
                }
            }
        }

        const wasm_path = config.process.args[0];
        try path_guard.validateRelativeSubpath(wasm_path);

        var wasm_path_buf: [1024]u8 = undefined;
        const full_wasm_path = try std.fmt.bufPrint(&wasm_path_buf, "{s}/{s}", .{ bundle_path, wasm_path });
        try path_guard.validatePathWithinBase(self.allocator, bundle_path, full_wasm_path);

        const state = ContainerState{
            .ociVersion = config.ociVersion,
            .id = id,
            .status = "created",
            .bundle = bundle_path,
            .wasm_path = wasm_path,
            .pid = 0,
            .created_at = @intCast(@divTrunc(std.Io.Clock.real.now(std.Options.debug_io).nanoseconds, std.time.ns_per_s)),
            .memory_limit_bytes = mem_limit,
            .cpu_limit_ms = cpu_limit_ms,
            .exit_code = null,
        };

        try self.saveState(&state);
        if (config.hooks) |hooks| {
            spec.executeOciHooks(self.allocator, hooks.createRuntime, &state) catch |err| {
                self.deleteState(id) catch {};
                return err;
            };
            spec.executeOciHooks(self.allocator, hooks.createContainer, &state) catch |err| {
                self.deleteState(id) catch {};
                return err;
            };
        }

        _ = io;
        _ = self_exe;
    }

    pub fn startContainer(self: *const OciManager, id: []const u8, self_exe: []const u8) !void {
        const m = @constCast(&self.mutex);
        var parsed = blk: {
            m.lock();
            defer m.unlock();
            var p = try self.readStateLocked(id);
            errdefer p.deinit();
            if (!std.mem.eql(u8, p.value.status, "created")) return error.InvalidStatus;
            var transitioning = p.value;
            transitioning.status = "running";
            // The pid is published only once a child process exists (the
            // child branch below). An in-process workload has no separate
            // process, so the state keeps pid 0 instead of naming the
            // daemon itself as a signal target.
            transitioning.pid = 0;
            try self.writeStateLocked(&transitioning);
            break :blk p;
        };
        defer parsed.deinit();

        var state = parsed.value;
        var hooks_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer hooks_arena.deinit();
        const loaded_hooks = self.loadConfigHooks(hooks_arena.allocator(), state.bundle);

        if (loaded_hooks) |hooks| {
            spec.executeOciHooks(self.allocator, hooks.prestart, &state) catch |err| {
                state.status = "created";
                state.pid = 0;
                self.saveState(&state) catch {};
                return err;
            };
            spec.executeOciHooks(self.allocator, hooks.startContainer, &state) catch |err| {
                state.status = "created";
                state.pid = 0;
                self.saveState(&state) catch {};
                return err;
            };
        }

        if (self_exe.len > 0) {
            const argv = [_][]const u8{ self_exe, "--root", self.state_dir, "run-workload", id };
            const child = std.process.spawn(std.Options.debug_io, .{
                .argv = &argv,
                .stdin = .inherit,
                .stdout = .inherit,
                .stderr = .inherit,
            }) catch |err| {
                state.status = "created";
                state.pid = 0;
                self.saveState(&state) catch {};
                return err;
            };

            const child_pid = if (comptime builtin.os.tag == .windows) pid: {
                const kernel32 = struct {
                    pub extern "kernel32" fn GetProcessId(hProcess: std.os.windows.HANDLE) callconv(.winapi) std.os.windows.DWORD;
                };
                const h = child.id orelse return error.ChildProcessSpawnFailed;
                break :pid @as(u32, @intCast(kernel32.GetProcessId(h)));
            } else @as(u32, @intCast(child.id orelse return error.ChildProcessSpawnFailed));
            closeChildHandleIfWindows(child);

            state.status = "running";
            state.pid = child_pid;
            try self.saveState(&state);
            if (loaded_hooks) |hooks| try spec.executeOciHooks(self.allocator, hooks.poststart, &state);
        } else {
            state.status = "running";
            if (loaded_hooks) |hooks| try spec.executeOciHooks(self.allocator, hooks.poststart, &state);

            self.runContainerWorkload(id) catch |err| {
                state.status = "stopped";
                state.pid = 0;
                state.exit_code = 1;
                try self.saveState(&state);
                if (loaded_hooks) |hooks| spec.executeOciHooks(self.allocator, hooks.poststop, &state) catch {};
                return err;
            };

            state.status = "stopped";
            state.pid = 0;
            state.exit_code = 0;
            try self.saveState(&state);
            if (loaded_hooks) |hooks| try spec.executeOciHooks(self.allocator, hooks.poststop, &state);
        }
    }

    pub fn runContainerWorkload(self: *const OciManager, id: []const u8) !void {
        var parsed = try self.loadState(id);
        defer parsed.deinit();

        const state = parsed.value;
        if (path_guard.hasTraversalComponent(state.bundle)) return error.SecurityViolationPathTraversal;

        var path_buf: [1024]u8 = undefined;
        const config_path = try std.fmt.bufPrint(&path_buf, "{s}/config.json", .{state.bundle});
        try path_guard.validatePathWithinBase(self.allocator, state.bundle, config_path);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const arena_allocator = arena.allocator();

        const config_content = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, config_path, arena_allocator, std.Io.Limit.limited(1024 * 1024));
        const config = try std.json.parseFromSliceLeaky(OciConfig, arena_allocator, config_content, .{ .ignore_unknown_fields = true });

        if (config.mounts) |mounts| {
            for (mounts) |mount| {
                try path_guard.validateMountDestination(mount.destination);
                try path_guard.validateMountSource(self.allocator, state.bundle, mount.source);
            }
        }

        try path_guard.validateRelativeSubpath(state.wasm_path);
        var wasm_path_buf: [1024]u8 = undefined;
        const full_wasm_path = try std.fmt.bufPrint(&wasm_path_buf, "{s}/{s}", .{ state.bundle, state.wasm_path });
        try path_guard.validatePathWithinBase(self.allocator, state.bundle, full_wasm_path);

        var loaded_mod = try workload_exec.loadWorkloadModule(self.allocator, full_wasm_path);
        defer loaded_mod.deinit();
        const wasm_module = loaded_mod.modulePtr();

        if (comptime builtin.os.tag == .linux) {
            return try workload_exec.executeLinuxIsolated(state, &config, wasm_module);
        }
        return try workload_exec.executeInProcess(
            self.allocator,
            @constCast(&self.mutex),
            @constCast(&self.active_stores),
            id,
            state,
            &config,
            wasm_module,
        );
    }

    pub fn runDaemonLoop(self: *const OciManager) !void {
        return daemon_loop.runDaemonLoop(self);
    }

    pub fn sendIpcRequest(self: *const OciManager, cmd: []const u8, id: []const u8, bundle: ?[]const u8, signal: ?[]const u8) !ParsedResponse {
        var port_path_buf: [512]u8 = undefined;
        const port_path = try std.fmt.bufPrint(&port_path_buf, "{s}/daemon.port", .{self.state_dir});
        var token_path_buf: [512]u8 = undefined;
        const token_path = try std.fmt.bufPrint(&token_path_buf, "{s}/daemon.token", .{self.state_dir});

        var retries: usize = 0;
        var spawned = false;
        while (retries < 100) : (retries += 1) {
            const port_content = std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, port_path, self.allocator, std.Io.Limit.limited(64)) catch {
                if (!spawned and self.self_exe.len > 0) {
                    self.spawnDaemon() catch {};
                    spawned = true;
                }
                sleepMs(50);
                continue;
            };
            defer self.allocator.free(port_content);

            const trimmed_port = std.mem.trim(u8, port_content, " \r\n\t");
            if (trimmed_port.len == 0 or std.mem.eql(u8, trimmed_port, "0")) {
                sleepMs(50);
                continue;
            }

            return ipc.connectAndSend(self.allocator, trimmed_port, token_path, cmd, id, bundle, signal) catch {
                sleepMs(50);
                continue;
            };
        }
        return error.DaemonNotResponding;
    }

    fn spawnDaemon(self: *const OciManager) !void {
        if (self.self_exe.len == 0) return error.NoSelfExe;
        const argv = [_][]const u8{ self.self_exe, "--root", self.state_dir, "daemon" };
        const child = try std.process.spawn(std.Options.debug_io, .{
            .argv = &argv,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        closeChildHandleIfWindows(child);
    }
};
