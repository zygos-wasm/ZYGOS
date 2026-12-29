//! oci_kill_self_pid_test.zig - OCI kill must never signal the daemon's own process
const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const oci = zygos.oci;

// A module whose _start returns immediately.
const finite_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
    0x01, 0x00, 0x07, 0x0A, 0x01, 0x06, '_',  's',
    't',  'a',  'r',  't',  0x00, 0x00, 0x0A, 0x04,
    0x01, 0x02, 0x00, 0x0B,
};

const plain_config_json =
    \\{
    \\  "ociVersion": "1.0.2",
    \\  "process": {
    \\    "args": ["app.wasm"]
    \\  }
    \\}
;

// The prestart hook holds the start window open: the "running" state is
// already published while the workload thread is still inside the hook,
// before any store exists. Three seconds is far longer than the kill
// round trip, so the kill below lands inside the window by construction.
const hooked_config_json =
    \\{
    \\  "ociVersion": "1.0.2",
    \\  "process": {
    \\    "args": ["app.wasm"]
    \\  },
    \\  "hooks": {
    \\    "prestart": [
    \\      { "path": "/bin/sleep", "args": ["sleep", "3"] }
    \\    ]
    \\  }
    \\}
;

fn nowMs() i64 {
    return std.Io.Clock.awake.now(std.Options.debug_io).toMilliseconds();
}

fn ownPidU32() u32 {
    if (comptime builtin.os.tag == .windows) {
        return @as(u32, @intCast(std.os.windows.GetCurrentProcessId()));
    } else {
        const c = struct {
            pub extern "c" fn getpid() c_int;
        };
        return @as(u32, @intCast(c.getpid()));
    }
}

fn daemonMain(m: *const oci.OciManager) void {
    m.runDaemonLoop() catch {};
}

const Boot = struct {
    mgr: oci.OciManager,
    thread: std.Thread = undefined,
    port_str: []u8 = "",
    allocator: std.mem.Allocator,
    state_dir: []const u8,
    joined: bool = false,

    fn init(self: *Boot, allocator: std.mem.Allocator, state_dir: []const u8) !void {
        self.allocator = allocator;
        self.state_dir = state_dir;
        self.mgr = try oci.OciManager.init(allocator, state_dir, "");
        errdefer self.mgr.deinit();
        self.thread = try std.Thread.spawn(.{}, daemonMain, .{&self.mgr});

        var port_path_buf: [512]u8 = undefined;
        const port_path = try std.fmt.bufPrint(&port_path_buf, "{s}/daemon.port", .{state_dir});
        var token_path_buf: [512]u8 = undefined;
        const token_path = try std.fmt.bufPrint(&token_path_buf, "{s}/daemon.token", .{state_dir});
        var retries: usize = 0;
        while (retries < 200) : (retries += 1) {
            oci.sleepMs(25);
            std.Io.Dir.cwd().access(std.Options.debug_io, port_path, .{}) catch continue;
            std.Io.Dir.cwd().access(std.Options.debug_io, token_path, .{}) catch continue;
            break;
        }
        self.port_str = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, port_path, allocator, std.Io.Limit.limited(64));
    }

    fn tokenPath(self: *const Boot, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "{s}/daemon.token", .{self.state_dir});
    }

    fn request(self: *const Boot, cmd: []const u8, id: []const u8) !oci.ParsedResponse {
        return self.mgr.sendIpcRequest(cmd, id, null, null);
    }

    fn createLanded(self: *const Boot, id: []const u8, bundle: []const u8) !void {
        if (self.mgr.sendIpcRequest("create", id, bundle, null)) |resp| {
            resp.deinit();
            return;
        } else |err| switch (err) {
            error.DaemonNotResponding => {
                // The client retries a create whose response was lost on
                // the wire and masks the daemon's real answer; probe the
                // state instead of trusting the masked error.
                const probe = self.request("state", id) catch return err;
                defer probe.deinit();
                if (probe.value.state == null) return err;
            },
            else => return err,
        }
    }

    fn killRaw(self: *const Boot, id: []const u8, signal: []const u8) !oci.ParsedResponse {
        var token_buf: [512]u8 = undefined;
        const token_path = try self.tokenPath(&token_buf);
        return oci.ipc.connectAndSend(self.allocator, self.port_str, token_path, "kill", id, null, signal);
    }

    fn expectKillRefused(self: *const Boot, id: []const u8) !void {
        // The daemon refuses with the not-running error, but the error
        // response itself can be destroyed on the wire when the server
        // closes with the request's trailing byte unread: the client
        // then surfaces ReadFailed from its read path instead of the
        // parsed IpcError. Either error is the refusal surface here;
        // the callers prove the refusal itself with the untouched
        // state and a following request. Anything else propagates.
        if (self.killRaw(id, "SIGTERM")) |resp| {
            resp.deinit();
            return error.KillWasAccepted;
        } else |err| switch (err) {
            error.IpcError, error.ReadFailed => {},
            else => return err,
        }
    }

    fn shutdown(self: *Boot) void {
        if (self.joined) return;
        self.joined = true;
        const resp = self.mgr.sendIpcRequest("shutdown", "", null, null) catch null;
        if (resp) |r| r.deinit();
        self.thread.join();
        self.allocator.free(self.port_str);
        self.mgr.deinit();
    }
};

fn writeBundle(bundle_dir: []const u8, config_json: []const u8) !void {
    var cfg_buf: [512]u8 = undefined;
    const cfg_path = try std.fmt.bufPrint(&cfg_buf, "{s}/config.json", .{bundle_dir});
    try std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{ .sub_path = cfg_path, .data = config_json });
    var wasm_buf: [512]u8 = undefined;
    const wasm_path = try std.fmt.bufPrint(&wasm_buf, "{s}/app.wasm", .{bundle_dir});
    try std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{ .sub_path = wasm_path, .data = &finite_wasm });
}

fn makeDirs(state_dir: []const u8, bundle_dir: []const u8) !void {
    std.Io.Dir.cwd().deleteTree(std.Options.debug_io, state_dir) catch {};
    std.Io.Dir.cwd().deleteTree(std.Options.debug_io, bundle_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(std.Options.debug_io, state_dir);
    try std.Io.Dir.cwd().createDirPath(std.Options.debug_io, bundle_dir);
}

fn removeDirs(state_dir: []const u8, bundle_dir: []const u8) void {
    std.Io.Dir.cwd().deleteTree(std.Options.debug_io, state_dir) catch {};
    std.Io.Dir.cwd().deleteTree(std.Options.debug_io, bundle_dir) catch {};
}

test "OCI kill refuses a running state that names the daemon process itself" {
    const allocator = std.testing.allocator;
    const state_dir = "tests/test_states_selfpid_guard";
    const bundle_dir = "tests/test_bundle_selfpid_guard";
    const id = "selfpid_guard_1";

    try makeDirs(state_dir, bundle_dir);
    defer removeDirs(state_dir, bundle_dir);
    try writeBundle(bundle_dir, plain_config_json);

    var boot: Boot = undefined;
    try boot.init(allocator, state_dir);
    defer oci.deinitOci(allocator);
    defer boot.shutdown();

    // No IPC create: the scenario plants the state directly, and every
    // handler resolves containers from the on-disk state alone.
    // Publish exactly the state an in-process start used to write during
    // its load window: status "running" with this process's own pid.
    const crafted = oci.ContainerState{
        .id = id,
        .status = "running",
        .bundle = bundle_dir,
        .wasm_path = "app.wasm",
        .pid = ownPidU32(),
        .created_at = 0,
        .exit_code = null,
    };
    try boot.mgr.saveState(&crafted);

    // The kill must be refused with the not-running error, and this
    // process (the daemon) must still be alive to answer afterwards.
    try boot.expectKillRefused(id);

    // The refused kill leaves the state untouched.
    {
        const resp = try boot.request("state", id);
        defer resp.deinit();
        const st = resp.value.state.?;
        try std.testing.expectEqualStrings("running", st.status);
        try std.testing.expectEqual(ownPidU32(), st.pid);
    }

    // A following request still passes: the daemon is alive and serving.
    {
        const resp = try boot.request("metrics", "");
        defer resp.deinit();
        try std.testing.expect(resp.value.error_msg == null);
    }

    const stopped = oci.ContainerState{
        .id = id,
        .status = "stopped",
        .bundle = bundle_dir,
        .wasm_path = "app.wasm",
        .pid = 0,
        .created_at = 0,
        .exit_code = 0,
    };
    try boot.mgr.saveState(&stopped);
    if (boot.request("delete", id)) |resp| resp.deinit() else |_| {}
}

test "OCI kill during the start window cannot signal the daemon" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const state_dir = "tests/test_states_selfpid_window";
    const bundle_dir = "tests/test_bundle_selfpid_window";
    const id = "selfpid_window_1";

    try makeDirs(state_dir, bundle_dir);
    defer removeDirs(state_dir, bundle_dir);
    try writeBundle(bundle_dir, hooked_config_json);

    var boot: Boot = undefined;
    try boot.init(allocator, state_dir);
    defer oci.deinitOci(allocator);
    defer boot.shutdown();

    try boot.createLanded(id, bundle_dir);
    {
        // A start whose response is lost on the wire surfaces as
        // DaemonNotResponding even when the start landed; the poll
        // below is the arbiter of whether it did.
        if (boot.request("start", id)) |resp| {
            resp.deinit();
        } else |err| switch (err) {
            error.DaemonNotResponding => {},
            else => return err,
        }
    }

    // Wait until the start publishes "running"; the prestart hook then
    // holds the window open, so the kill lands inside it by construction.
    var saw_running = false;
    const running_deadline = nowMs() + 30_000;
    while (nowMs() < running_deadline) {
        var parsed = try boot.mgr.loadState(id);
        defer parsed.deinit();
        if (std.mem.eql(u8, parsed.value.status, "running")) {
            saw_running = true;
            break;
        }
        oci.sleepMs(10);
    }
    try std.testing.expect(saw_running);

    // Inside the window there is no store and no separate process: the
    // kill must be refused, never delivered to the daemon's own pid.
    try boot.expectKillRefused(id);

    // The daemon is alive, still serving, and the start is untouched.
    {
        const resp = try boot.request("state", id);
        defer resp.deinit();
        try std.testing.expectEqualStrings("running", resp.value.state.?.status);
    }
    {
        const resp = try boot.request("metrics", "");
        defer resp.deinit();
        try std.testing.expect(resp.value.error_msg == null);
    }

    // The workload finishes on its own and the state settles to
    // stopped. Read the state from disk: the daemon writes it there,
    // and a poll through IPC would outlive the daemon itself (it
    // exits after 10s without an active workload, and IPC traffic
    // does not reset that clock).
    var saw_stopped = false;
    const stopped_deadline = nowMs() + 60_000;
    while (nowMs() < stopped_deadline) {
        var parsed = try boot.mgr.loadState(id);
        const is_stopped = std.mem.eql(u8, parsed.value.status, "stopped");
        parsed.deinit();
        if (is_stopped) {
            saw_stopped = true;
            break;
        }
        oci.sleepMs(25);
    }
    try std.testing.expect(saw_stopped);

    if (boot.request("delete", id)) |resp| resp.deinit() else |_| {}
}

test "OCI kill still signals a real container process by pid" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const state_dir = "tests/test_states_selfpid_child";
    const bundle_dir = "tests/test_bundle_selfpid_child";
    const id = "selfpid_child_1";

    try makeDirs(state_dir, bundle_dir);
    defer removeDirs(state_dir, bundle_dir);
    try writeBundle(bundle_dir, plain_config_json);

    // A real, separate process that only sleeps: the legitimate target
    // of a pid kill, standing in for a child-mode container process.
    // Forked before the daemon boots so the kill below is the daemon's
    // first request (it exits after 10s without an active workload).
    const raw_pid = std.c.fork();
    try std.testing.expect(raw_pid >= 0);
    if (raw_pid == 0) {
        // Start from default signal state, as a freshly spawned
        // container process would: undo any disposition or mask the
        // test process happens to carry for SIGTERM.
        const sig = struct {
            pub extern "c" fn signal(signum: c_int, handler: ?*const anyopaque) ?*const anyopaque;
            pub extern "c" fn sigemptyset(set: *anyopaque) c_int;
            pub extern "c" fn sigprocmask(how: c_int, set: *const anyopaque, oldset: ?*anyopaque) c_int;
        };
        _ = sig.signal(15, null); // SIGTERM -> SIG_DFL
        var empty_set: [128]u8 align(8) = undefined;
        _ = sig.sigemptyset(&empty_set);
        _ = sig.sigprocmask(2, &empty_set, null); // SIG_SETMASK
        const c = struct {
            pub extern "c" fn nanosleep(req: *const std.posix.timespec, rem: ?*std.posix.timespec) c_int;
        };
        while (true) {
            var ts = std.posix.timespec{ .sec = 60, .nsec = 0 };
            _ = c.nanosleep(&ts, null);
        }
    }
    const child_pid: std.posix.pid_t = @intCast(raw_pid);
    var child_gone = false;
    defer if (!child_gone) {
        _ = std.c.kill(child_pid, std.c.SIG.KILL);
        var st: i32 = 0;
        _ = std.c.waitpid(child_pid, &st, 0);
    };

    var boot: Boot = undefined;
    try boot.init(allocator, state_dir);
    defer oci.deinitOci(allocator);
    defer boot.shutdown();

    const running = oci.ContainerState{
        .id = id,
        .status = "running",
        .bundle = bundle_dir,
        .wasm_path = "app.wasm",
        .pid = @intCast(child_pid),
        .created_at = 0,
        .exit_code = null,
    };
    try boot.mgr.saveState(&running);

    // The kill is accepted and delivered to the child. A success
    // response destroyed on the wire surfaces as ReadFailed; the
    // assertions below (state recorded, pid gone) are the proof then.
    if (boot.killRaw(id, "SIGTERM")) |resp| {
        resp.deinit();
    } else |err| switch (err) {
        error.ReadFailed => {},
        else => return err,
    }

    // The handler recorded the kill in the state file (read from disk;
    // no daemon round trip involved).
    {
        var parsed = try boot.mgr.loadState(id);
        defer parsed.deinit();
        try std.testing.expectEqualStrings("stopped", parsed.value.status);
        try std.testing.expectEqual(@as(u32, 0), parsed.value.pid);
        try std.testing.expectEqual(@as(i32, 143), parsed.value.exit_code.?);
    }

    // The child process disappears. The daemon loop reaps exited
    // children itself (waitpid(-1) in its reap pass), so the reap may
    // be ours (ECHILD for us) or already done; accept ESRCH, our own
    // reap (which must show signal 15), or ECHILD. The poll is bounded
    // by wall clock and makes no IPC calls: the daemon exits after
    // 10s without an active workload, and each request to a dead
    // daemon costs seconds in the client's retry loop.
    const c_kill = struct {
        pub extern "c" fn kill(pid: c_int, sig: c_int) c_int;
    };
    const gone_deadline = nowMs() + 30_000;
    while (!child_gone and nowMs() < gone_deadline) {
        if (c_kill.kill(@intCast(child_pid), 0) != 0) {
            const e: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
            if (e == .SRCH) child_gone = true;
        }
        if (!child_gone) {
            var st: i32 = 0;
            const w = std.c.waitpid(child_pid, &st, 1); // WNOHANG
            if (w == child_pid) {
                try std.testing.expectEqual(@as(i32, 15), st & 0x7f);
                child_gone = true;
            } else if (w < 0) {
                child_gone = true; // ECHILD: the daemon reaped it
            }
        }
        if (!child_gone) oci.sleepMs(25);
    }
    try std.testing.expect(child_gone);

    if (boot.request("delete", id)) |resp| resp.deinit() else |_| {}
}
