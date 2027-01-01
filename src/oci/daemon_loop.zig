//! oci/daemon_loop.zig - OCI Daemon TCP IPC Server Loop and Command Dispatcher
const std = @import("std");
const builtin = @import("builtin");
const manager = @import("manager.zig");
const spec = @import("spec.zig");
const ipc = @import("ipc.zig");
const path_guard = @import("path_guard.zig");
const module = @import("../module.zig");

const OciManager = manager.OciManager;
const IpcRequest = ipc.IpcRequest;
const formatMetrics = ipc.formatMetrics;
const sendIpcError = ipc.sendIpcError;
const sendIpcOk = ipc.sendIpcOk;
const active_instances = &spec.active_instances;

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

pub fn runDaemonLoop(mgr: *const OciManager) !void {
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
    const port_path = try std.fmt.bufPrint(&port_path_buf, "{s}/daemon.port", .{mgr.state_dir});
    var token_path_buf: [512]u8 = undefined;
    const token_path = try std.fmt.bufPrint(&token_path_buf, "{s}/daemon.token", .{mgr.state_dir});
    try path_guard.writeRestrictedFile(token_path, &token_hex_buf);

    var pid_path_buf: [512]u8 = undefined;
    const pid_path = try std.fmt.bufPrint(&pid_path_buf, "{s}/daemon.pid", .{mgr.state_dir});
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
        } else if (mgr.idle_timeout_ms) |timeout_ms| {
            const now = std.Io.Clock.awake.now(std.Options.debug_io).toMilliseconds();
            if (now - last_active_time > timeout_ms) {
                if (!builtin.is_test) std.debug.print("[ZYGOS Daemon] Idle for {d} ms, shutting down.\n", .{timeout_ms});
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

        const should_shutdown = handleIpcConnection(mgr, conn, &token_hex_buf, &active_workers) catch |err| err_block: {
            if (!builtin.is_test) std.debug.print("[ZYGOS Daemon] Connection handle error: {}\n", .{err});
            break :err_block false;
        };
        if (should_shutdown) break;
    }
}

pub fn waitReadableSocket(handle: anytype, timeout_ms: i32) bool {
    if (comptime builtin.os.tag == .windows) {
        const win = std.os.windows;
        const kernel32 = struct {
            extern "kernel32" fn CreateEventA(lpEventAttributes: ?*anyopaque, bManualReset: i32, bInitialState: i32, lpName: ?[*:0]const u8) callconv(.winapi) ?win.HANDLE;
            extern "kernel32" fn CloseHandle(hObject: win.HANDLE) callconv(.winapi) i32;
            extern "kernel32" fn WaitForSingleObject(hHandle: win.HANDLE, dwMilliseconds: u32) callconv(.winapi) u32;
        };
        const AFD_POLL_HANDLE_INFO = extern struct {
            Handle: win.HANDLE,
            Events: u32,
            Status: win.NTSTATUS,
        };
        const AFD_POLL_INFO = extern struct {
            Timeout: win.LARGE_INTEGER,
            NumberOfHandles: u32,
            Exclusive: u32,
            Handles: [1]AFD_POLL_HANDLE_INFO,
        };
        const ev = kernel32.CreateEventA(null, 1, 0, null) orelse {
            ipc.sleepMs(@intCast(@max(1, timeout_ms)));
            return false;
        };
        defer _ = kernel32.CloseHandle(ev);

        var iosb: win.IO_STATUS_BLOCK = undefined;
        var info = AFD_POLL_INFO{
            .Timeout = -@as(win.LARGE_INTEGER, @max(0, timeout_ms)) * 10_000,
            .NumberOfHandles = 1,
            .Exclusive = 0,
            .Handles = .{.{
                .Handle = handle,
                .Events = 0x0080 | 0x0010 | 0x0020, // AFD_POLL_ACCEPT | ABORT | LOCAL_CLOSE
                .Status = .SUCCESS,
            }},
        };
        var status = win.ntdll.NtDeviceIoControlFile(
            handle,
            ev,
            null,
            null,
            &iosb,
            @bitCast(win.IOCTL.AFD.POLL),
            &info,
            @sizeOf(AFD_POLL_INFO),
            &info,
            @sizeOf(AFD_POLL_INFO),
        );
        if (status == .PENDING) {
            // Wait until AFD completes the IRP (bounded by info.Timeout) so stack `iosb`/`info` stay valid.
            if (kernel32.WaitForSingleObject(ev, 0xFFFFFFFF) != 0) return false;
            status = iosb.u.Status;
        }
        return status == .SUCCESS and info.NumberOfHandles > 0 and info.Handles[0].Events != 0;
    } else {
        var pfd = [1]std.posix.pollfd{.{
            .fd = @intCast(handle),
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        return (std.posix.poll(&pfd, timeout_ms) catch 0) > 0;
    }
}

pub fn handleIpcConnection(
    mgr: *const OciManager,
    conn: std.Io.net.Stream,
    expected_token: []const u8,
    active_workers: *std.atomic.Value(u32),
) !bool {
    defer conn.close(std.Options.debug_io);
    const req_payload = ipc.readFramedRequest(mgr.allocator, conn) catch |err| {
        sendIpcError(conn, @errorName(err)) catch {};
        return false;
    };
    defer mgr.allocator.free(req_payload);
    if (req_payload.len == 0) return false;

    var arena = std.heap.ArenaAllocator.init(mgr.allocator);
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
        mgr.createContainer(std.Options.debug_io, req.id, bundle, null) catch |err| {
            try sendIpcError(conn, @errorName(err));
            return false;
        };
        try sendIpcOk(conn, null, null);
    } else if (std.mem.eql(u8, req.cmd, "start")) {
        const args_ptr = try mgr.allocator.create(DaemonThreadArgs);
        errdefer mgr.allocator.destroy(args_ptr);
        const id_copy = try mgr.allocator.dupe(u8, req.id);
        errdefer mgr.allocator.free(id_copy);
        args_ptr.* = .{
            .mgr = mgr,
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
        const parsed = mgr.loadState(req.id) catch |err| {
            try sendIpcError(conn, @errorName(err));
            return false;
        };
        defer parsed.deinit();
        try sendIpcOk(conn, parsed.value, null);
    } else if (std.mem.eql(u8, req.cmd, "delete")) {
        const parsed = mgr.loadState(req.id) catch |err| {
            try sendIpcError(conn, @errorName(err));
            return false;
        };
        defer parsed.deinit();
        if (std.mem.eql(u8, parsed.value.status, "running")) {
            try sendIpcError(conn, "ContainerRunning");
            return false;
        }
        mgr.deleteState(req.id) catch |err| {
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
            const m = @constCast(&mgr.mutex);
            m.lock();
            defer m.unlock();
            if (mgr.active_stores.get(req.id)) |store| {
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
            const parsed = mgr.loadState(req.id) catch |err| {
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
                mgr.saveState(&state) catch {};
                try sendIpcOk(conn, null, null);
            } else {
                try sendIpcError(conn, "ContainerNotRunning");
            }
        }
    } else if (std.mem.eql(u8, req.cmd, "ping")) {
        try sendIpcOk(conn, null, null);
    } else if (std.mem.eql(u8, req.cmd, "metrics")) {
        var metrics_buf = std.Io.Writer.Allocating.init(mgr.allocator);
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
