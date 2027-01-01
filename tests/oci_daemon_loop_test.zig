const std = @import("std");
const zygos = @import("zygos");

const oci = zygos.oci;

const DaemonThreadState = struct {
    mgr: *const oci.OciManager,
    exited: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn run(self: *DaemonThreadState) void {
        self.mgr.runDaemonLoop() catch {};
        self.exited.store(true, .release);
    }
};

fn makeTempDirName(buf: []u8, tag: []const u8) ![]const u8 {
    var rnd: [8]u8 = undefined;
    var io_rand = std.Random.IoSource{ .io = std.Options.debug_io };
    io_rand.interface().bytes(&rnd);
    const hex = std.fmt.bytesToHex(rnd, .lower);
    return std.fmt.bufPrint(buf, ".zig-tmp-oci-{s}-{s}", .{ tag, hex });
}

test "OCI daemon responds ok to ping and disables idle shutdown when idle_timeout_ms is null" {
    const allocator = std.testing.allocator;
    var dir_buf: [128]u8 = undefined;
    const state_dir = try makeTempDirName(&dir_buf, "ping-null");
    defer std.Io.Dir.cwd().deleteTree(std.Options.debug_io, state_dir) catch {};

    var mgr = try oci.OciManager.init(allocator, state_dir, "");
    defer mgr.deinit();
    try std.testing.expectEqual(@as(?u64, oci.manager.DEFAULT_IDLE_TIMEOUT_MS), mgr.idle_timeout_ms);
    mgr.idle_timeout_ms = null;

    var state = DaemonThreadState{ .mgr = &mgr };
    const thread = try std.Thread.spawn(.{}, DaemonThreadState.run, .{&state});
    var joined = false;
    errdefer if (!joined) {
        const er = mgr.sendIpcRequest("shutdown", "", null, null) catch null;
        if (er) |r| r.deinit();
        thread.join();
        joined = true;
    };

    {
        const resp = try mgr.sendIpcRequest("ping", "", null, null);
        defer resp.deinit();
        try std.testing.expectEqualStrings("ok", resp.value.status);
    }

    oci.sleepMs(300);
    try std.testing.expect(!state.exited.load(.acquire));

    {
        const resp = try mgr.sendIpcRequest("ping", "", null, null);
        defer resp.deinit();
        try std.testing.expectEqualStrings("ok", resp.value.status);
    }

    {
        const resp = try mgr.sendIpcRequest("shutdown", "", null, null);
        defer resp.deinit();
        try std.testing.expectEqualStrings("ok", resp.value.status);
    }
    thread.join();
    joined = true;
    try std.testing.expect(state.exited.load(.acquire));
}

test "OCI daemon honors configured idle_timeout_ms and shuts down automatically" {
    const allocator = std.testing.allocator;
    var dir_buf: [128]u8 = undefined;
    const state_dir = try makeTempDirName(&dir_buf, "idle-exp");
    defer std.Io.Dir.cwd().deleteTree(std.Options.debug_io, state_dir) catch {};

    var mgr = try oci.OciManager.init(allocator, state_dir, "");
    defer mgr.deinit();
    mgr.idle_timeout_ms = 120;

    var state = DaemonThreadState{ .mgr = &mgr };
    const thread = try std.Thread.spawn(.{}, DaemonThreadState.run, .{&state});
    var joined = false;
    errdefer if (!joined) {
        const er = mgr.sendIpcRequest("shutdown", "", null, null) catch null;
        if (er) |r| r.deinit();
        thread.join();
        joined = true;
    };

    {
        const resp = try mgr.sendIpcRequest("ping", "", null, null);
        defer resp.deinit();
        try std.testing.expectEqualStrings("ok", resp.value.status);
    }

    var waited_ms: u32 = 0;
    while (!state.exited.load(.acquire) and waited_ms < 2000) : (waited_ms += 25) {
        oci.sleepMs(25);
    }
    const auto_exited = state.exited.load(.acquire);
    if (!auto_exited) {
        const er = mgr.sendIpcRequest("shutdown", "", null, null) catch null;
        if (er) |r| r.deinit();
    }
    thread.join();
    joined = true;
    try std.testing.expect(auto_exited);
}
