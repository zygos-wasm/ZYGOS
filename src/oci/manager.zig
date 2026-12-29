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

pub const OciConfig = spec.OciConfig;
pub const ContainerState = spec.ContainerState;
pub const ParsedState = spec.ParsedState;
pub const IpcRequest = ipc.IpcRequest;
pub const IpcResponse = ipc.IpcResponse;
pub const ParsedResponse = ipc.ParsedResponse;
pub const formatMetrics = ipc.formatMetrics;
const sendIpcError = ipc.sendIpcError;
const sendIpcOk = ipc.sendIpcOk;
pub const sleepMs = ipc.sleepMs;
pub const applyCgroupsV2Limits = isolation.applyCgroupsV2Limits;
pub const enforceLinuxNamespaceIsolation = isolation.enforceLinuxNamespaceIsolation;
pub const registerSignalHandlers = isolation.registerSignalHandlers;
pub const OciLogMultiplexer = isolation.OciLogMultiplexer;

const active_instances = &spec.active_instances;
const module = @import("../module.zig");
const BlockingMutex = module.BlockingMutex;

fn parseKillSignal(sig_opt: ?[]const u8) !c_int {
    const raw = sig_opt orelse return 15;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return 15;
    if (std.ascii.eqlIgnoreCase(trimmed, "SIGKILL") or std.ascii.eqlIgnoreCase(trimmed, "KILL")) return 9;
    if (std.ascii.eqlIgnoreCase(trimmed, "SIGTERM") or std.ascii.eqlIgnoreCase(trimmed, "TERM")) return 15;
    if (std.ascii.eqlIgnoreCase(trimmed, "SIGINT") or std.ascii.eqlIgnoreCase(trimmed, "INT")) return 2;
    if (std.ascii.eqlIgnoreCase(trimmed, "SIGHUP") or std.ascii.eqlIgnoreCase(trimmed, "HUP")) return 1;
    if (std.ascii.eqlIgnoreCase(trimmed, "SIGQUIT") or std.ascii.eqlIgnoreCase(trimmed, "QUIT")) return 3;
    if (std.ascii.eqlIgnoreCase(trimmed, "SIGCONT") or std.ascii.eqlIgnoreCase(trimmed, "CONT")) return 18;
    if (std.ascii.eqlIgnoreCase(trimmed, "SIGSTOP") or std.ascii.eqlIgnoreCase(trimmed, "STOP")) return 19;
    const num = std.fmt.parseInt(c_int, trimmed, 10) catch return error.InvalidSignal;
    if (num <= 0 or num > 64) return error.InvalidSignal;
    return num;
}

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

fn reapExitedChildren() void {
    if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
        var status: i32 = 0;
        while (true) {
            const pid = std.c.waitpid(-1, &status, 1); // WNOHANG = 1
            if (pid <= 0) break;
        }
    }
}

fn currentPidU32() u32 {
    if (comptime builtin.os.tag == .windows) {
        return @as(u32, @intCast(std.os.windows.GetCurrentProcessId()));
    } else {
        const c = struct {
            pub extern "c" fn getpid() c_int;
        };
        return @as(u32, @intCast(c.getpid()));
    }
}

pub fn runContainerWorkloadErr(mgr: *const OciManager, id: []const u8) anyerror!void {
    return mgr.runContainerWorkload(id);
}

pub const OciManager = struct {
    allocator: std.mem.Allocator,
    state_dir: []const u8,
    self_exe: []const u8,
    mutex: BlockingMutex,
    active_stores: std.StringHashMap(*vm.Store),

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
        var token_bytes: [16]u8 = undefined;
        var io_rand = std.Random.IoSource{ .io = std.Options.debug_io };
        const rand = io_rand.interface();
        rand.bytes(&token_bytes);
        var token_hex_buf: [32]u8 = undefined;
        const token = std.fmt.bytesToHex(token_bytes, .lower);
        @memcpy(token_hex_buf[0..32], token[0..32]);

        const address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var server = try std.Io.net.IpAddress.listen(&address, std.Options.debug_io, .{ .reuse_address = true });
        defer server.deinit(std.Options.debug_io);

        var bound_port: u16 = 0;
        if (comptime builtin.os.tag == .windows) {
            const ws2_32 = struct {
                pub extern "ws2_32" fn getsockname(s: ?*anyopaque, name: *anyopaque, namelen: *c_int) callconv(.winapi) c_int;
            };
            const sockaddr_in = extern struct { family: u16, port: u16, addr: u32, zero: [8]u8 };
            var sa: sockaddr_in = undefined;
            var sa_len: c_int = @sizeOf(sockaddr_in);
            if (ws2_32.getsockname(server.socket.handle, @ptrCast(&sa), &sa_len) == 0) {
                bound_port = std.mem.bigToNative(u16, sa.port);
            } else {
                bound_port = server.socket.address.getPort();
            }
        } else {
            const c_sock = struct {
                pub extern "c" fn getsockname(sockfd: c_int, addr: *anyopaque, addrlen: *c_uint) c_int;
            };
            const sockaddr_in = extern struct { family: u16, port: u16, addr: u32, zero: [8]u8 };
            var sa: sockaddr_in = undefined;
            var sa_len: c_uint = @sizeOf(sockaddr_in);
            if (c_sock.getsockname(@intCast(server.socket.handle), @ptrCast(&sa), &sa_len) == 0) {
                bound_port = std.mem.bigToNative(u16, sa.port);
            } else {
                bound_port = server.socket.address.getPort();
            }
        }

        var port_path_buf: [512]u8 = undefined;
        const port_path = try std.fmt.bufPrint(&port_path_buf, "{s}/daemon.port", .{self.state_dir});
        var token_path_buf: [512]u8 = undefined;
        const token_path = try std.fmt.bufPrint(&token_path_buf, "{s}/daemon.token", .{self.state_dir});
        try path_guard.writeRestrictedFile(token_path, &token_hex_buf);

        var pid_path_buf: [512]u8 = undefined;
        const pid_path = try std.fmt.bufPrint(&pid_path_buf, "{s}/daemon.pid", .{self.state_dir});
        var pid_str_buf: [16]u8 = undefined;
        const pid_str = try std.fmt.bufPrint(&pid_str_buf, "{d}", .{currentPidU32()});
        try path_guard.writeRestrictedFile(pid_path, pid_str);

        var port_buf: [16]u8 = undefined;
        const port_str = try std.fmt.bufPrint(&port_buf, "{d}", .{bound_port});
        try path_guard.writeRestrictedFile(port_path, port_str);

        var active_workers = std.atomic.Value(u32).init(0);
        defer {
            while (true) {
                const cur = active_workers.load(.acquire);
                if (cur == 0) break;
                module.futexWait(&active_workers, cur);
            }
            std.crypto.secureZero(u8, &token_hex_buf);
            std.Io.Dir.cwd().deleteFile(std.Options.debug_io, port_path) catch {};
            std.Io.Dir.cwd().deleteFile(std.Options.debug_io, token_path) catch {};
            std.Io.Dir.cwd().deleteFile(std.Options.debug_io, pid_path) catch {};
        }

        if (!builtin.is_test) std.debug.print("[ZYGOS Daemon] Listening on 127.0.0.1:{d}\n", .{bound_port});

        var last_active_time = std.Io.Clock.awake.now(std.Options.debug_io).toMilliseconds();

        while (true) {
            reapExitedChildren();
            const active = active_instances.load(.acquire);
            if (active > 0) {
                last_active_time = std.Io.Clock.awake.now(std.Options.debug_io).toMilliseconds();
            } else {
                const now = std.Io.Clock.awake.now(std.Options.debug_io).toMilliseconds();
                if (now - last_active_time > 10000) {
                    if (!builtin.is_test) std.debug.print("[ZYGOS Daemon] Idle for 10 seconds, shutting down.\n", .{});
                    break;
                }
            }

            if (!waitReadableSocket(server.socket.handle, 250)) {
                continue;
            }

            const conn = server.accept(std.Options.debug_io) catch |err| {
                if (!builtin.is_test) std.debug.print("[ZYGOS Daemon] Accept error: {}\n", .{err});
                continue;
            };

            const should_shutdown = self.handleIpcConnection(conn, &token_hex_buf, &active_workers) catch |err| err_block: {
                if (!builtin.is_test) std.debug.print("[ZYGOS Daemon] Connection handle error: {}\n", .{err});
                break :err_block false;
            };
            if (should_shutdown) break;
        }
    }

    fn waitReadableSocket(handle: anytype, timeout_ms: i32) bool {
        if (comptime builtin.os.tag == .windows) {
            const ws2 = struct {
                const fd_set = extern struct { fd_count: u32, fd_array: [64]std.posix.socket_t };
                const timeval = extern struct { tv_sec: i32, tv_usec: i32 };
                extern "ws2_32" fn select(nfds: i32, readfds: ?*fd_set, writefds: ?*anyopaque, exceptfds: ?*anyopaque, timeout: ?*const timeval) callconv(.winapi) i32;
            };
            var fds = ws2.fd_set{ .fd_count = 1, .fd_array = undefined };
            fds.fd_array[0] = handle;
            var tv = ws2.timeval{
                .tv_sec = @divTrunc(timeout_ms, 1000),
                .tv_usec = @mod(timeout_ms, 1000) * 1000,
            };
            const rc = ws2.select(0, &fds, null, null, &tv);
            if (rc < 0) return true;
            return rc > 0;
        } else {
            var pfd = [1]std.posix.pollfd{.{
                .fd = @intCast(handle),
                .events = std.posix.POLL.IN,
                .revents = 0,
            }};
            return (std.posix.poll(&pfd, timeout_ms) catch 0) > 0;
        }
    }

    fn handleIpcConnection(
        self: *const OciManager,
        conn: std.Io.net.Stream,
        expected_token: []const u8,
        active_workers: *std.atomic.Value(u32),
    ) !bool {
        defer conn.close(std.Options.debug_io);
        const req_payload = ipc.readFramedRequest(self.allocator, conn) catch |err| {
            sendIpcError(conn, @errorName(err)) catch {};
            return false;
        };
        defer self.allocator.free(req_payload);
        if (req_payload.len == 0) return false;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const arena_allocator = arena.allocator();

        const req = std.json.parseFromSliceLeaky(IpcRequest, arena_allocator, req_payload, .{ .ignore_unknown_fields = true }) catch |err| {
            try sendIpcError(conn, "Failed to parse JSON request");
            return err;
        };

        if (!ipc.constantTimeTokenEql(req.token, expected_token)) {
            try sendIpcError(conn, "Unauthorized: Invalid token");
            return false;
        }

        if (std.mem.eql(u8, req.cmd, "create")) {
            const bundle = req.bundle orelse {
                try sendIpcError(conn, "MissingBundle");
                return false;
            };
            self.createContainer(std.Options.debug_io, req.id, bundle, null) catch |err| {
                try sendIpcError(conn, @errorName(err));
                return false;
            };
            try sendIpcOk(conn, null, null);
        } else if (std.mem.eql(u8, req.cmd, "start")) {
            const args_ptr = try self.allocator.create(DaemonThreadArgs);
            errdefer self.allocator.destroy(args_ptr);
            const id_copy = try self.allocator.dupe(u8, req.id);
            errdefer self.allocator.free(id_copy);
            args_ptr.* = .{
                .mgr = self,
                .id = id_copy,
                .active_workers = active_workers,
            };

            _ = active_workers.fetchAdd(1, .acq_rel);
            errdefer if (active_workers.fetchSub(1, .acq_rel) == 1) {
                module.futexWake(active_workers, true);
            };
            const thread = try std.Thread.spawn(.{}, runDaemonWorkloadThread, .{args_ptr});
            thread.detach();

            try sendIpcOk(conn, null, null);
        } else if (std.mem.eql(u8, req.cmd, "state")) {
            const parsed = self.loadState(req.id) catch |err| {
                try sendIpcError(conn, @errorName(err));
                return false;
            };
            defer parsed.deinit();
            try sendIpcOk(conn, parsed.value, null);
        } else if (std.mem.eql(u8, req.cmd, "delete")) {
            const parsed = self.loadState(req.id) catch |err| {
                try sendIpcError(conn, @errorName(err));
                return false;
            };
            defer parsed.deinit();
            if (std.mem.eql(u8, parsed.value.status, "running")) {
                try sendIpcError(conn, "ContainerRunning");
                return false;
            }
            self.deleteState(req.id) catch |err| {
                try sendIpcError(conn, @errorName(err));
                return false;
            };
            try sendIpcOk(conn, null, null);
        } else if (std.mem.eql(u8, req.cmd, "kill")) {
            const sig_num = parseKillSignal(req.signal) catch {
                try sendIpcError(conn, "InvalidSignal");
                return false;
            };
            var killed_inproc = false;
            {
                const m = @constCast(&self.mutex);
                m.lock();
                defer m.unlock();
                if (self.active_stores.get(req.id)) |store| {
                    if (sig_num == 9 and store.fuel != null) {
                        store.fuel = 0;
                    }
                    @atomicStore(u64, &store.epoch_deadline, 0, .release);
                    killed_inproc = true;
                }
            }

            if (killed_inproc) {
                try sendIpcOk(conn, null, null);
            } else {
                const parsed = self.loadState(req.id) catch |err| {
                    try sendIpcError(conn, @errorName(err));
                    return false;
                };
                defer parsed.deinit();

                var state = parsed.value;
                // A state file naming this process's own pid belongs to an
                // in-process container whose store is not registered (yet):
                // there is no separate process to signal, and signaling our
                // own pid would kill the daemon itself. Report not running.
                if (std.mem.eql(u8, state.status, "running") and state.pid > 0 and state.pid != currentPidU32()) {
                    if (comptime builtin.os.tag == .windows) {
                        const win = std.os.windows;
                        const PROCESS_TERMINATE: u32 = 0x0001;
                        const kernel32 = struct {
                            pub extern "kernel32" fn OpenProcess(dwDesiredAccess: win.DWORD, bInheritHandle: win.BOOL, dwProcessId: win.DWORD) callconv(.winapi) ?win.HANDLE;
                            pub extern "kernel32" fn TerminateProcess(hProcess: win.HANDLE, uExitCode: win.UINT) callconv(.winapi) win.BOOL;
                            pub extern "kernel32" fn CloseHandle(hObject: win.HANDLE) callconv(.winapi) win.BOOL;
                        };
                        if (kernel32.OpenProcess(PROCESS_TERMINATE, .FALSE, state.pid)) |handle| {
                            defer _ = kernel32.CloseHandle(handle);
                            const exit_code: win.UINT = @intCast(128 + @max(0, sig_num));
                            if (kernel32.TerminateProcess(handle, exit_code) == .FALSE) {
                                try sendIpcError(conn, "TerminateProcessFailed");
                                return false;
                            }
                        }
                    } else {
                        const c = struct {
                            pub extern "c" fn kill(pid: c_int, sig: c_int) c_int;
                        };
                        if (c.kill(@intCast(state.pid), sig_num) != 0) {
                            try sendIpcError(conn, "KillFailed");
                            return false;
                        }
                    }
                    state.status = "stopped";
                    state.pid = 0;
                    state.exit_code = @intCast(128 + @max(0, sig_num));
                    self.saveState(&state) catch {};
                    try sendIpcOk(conn, null, null);
                } else {
                    try sendIpcError(conn, "ContainerNotRunning");
                }
            }
        } else if (std.mem.eql(u8, req.cmd, "metrics")) {
            var metrics_buf = std.Io.Writer.Allocating.init(self.allocator);
            defer metrics_buf.deinit();
            try formatMetrics(&metrics_buf.writer);
            try sendIpcOk(conn, null, metrics_buf.written());
        } else if (std.mem.eql(u8, req.cmd, "shutdown")) {
            try sendIpcOk(conn, null, null);
            return true;
        } else {
            try sendIpcError(conn, "UnknownCommand");
        }
        return false;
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

const DaemonThreadArgs = struct {
    mgr: *const OciManager,
    id: []const u8,
    active_workers: *std.atomic.Value(u32),
};

fn runDaemonWorkloadThread(args: *DaemonThreadArgs) void {
    const mgr = args.mgr;
    const id = args.id;
    const active_workers = args.active_workers;
    defer {
        mgr.allocator.free(id);
        mgr.allocator.destroy(args);
        if (active_workers.fetchSub(1, .acq_rel) == 1) {
            module.futexWake(active_workers, true);
        }
    }
    mgr.startContainer(id, "") catch |err| {
        if (!builtin.is_test) std.debug.print("[ZYGOS Daemon Thread] Container {s} run error: {}\n", .{ id, err });
    };
}
