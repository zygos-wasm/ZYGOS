//! oci/spec.zig - OCI Specification Data Structures, Container States, and Metrics
const std = @import("std");

// Global Metrics for Prometheus Reporting and OCI telemetry
pub var active_instances = std.atomic.Value(usize).init(0);
pub var cpu_time_ms = std.atomic.Value(usize).init(0);
pub var allocated_bytes = std.atomic.Value(usize).init(0);
pub var active_connections = std.atomic.Value(usize).init(0);
pub var traps_total = std.atomic.Value(usize).init(0);

pub const OciHook = struct {
    path: []const u8,
    args: ?[]const []const u8 = null,
    env: ?[]const []const u8 = null,
    timeout: ?u32 = null,
};

pub const OciHooks = struct {
    prestart: ?[]const OciHook = null,
    createRuntime: ?[]const OciHook = null,
    createContainer: ?[]const OciHook = null,
    startContainer: ?[]const OciHook = null,
    poststart: ?[]const OciHook = null,
    poststop: ?[]const OciHook = null,
};

pub const OciConfig = struct {
    ociVersion: []const u8,
    hostname: ?[]const u8 = null,
    process: struct {
        args: []const []const u8,
        env: ?[]const []const u8 = null,
        cwd: ?[]const u8 = null,
    },
    root: ?struct {
        path: []const u8,
        readonly: ?bool = null,
    } = null,
    mounts: ?[]const struct {
        destination: []const u8,
        source: []const u8,
        type: ?[]const u8 = null,
        options: ?[]const []const u8 = null,
    } = null,
    hooks: ?OciHooks = null,
    linux: ?struct {
        resources: ?struct {
            memory: ?struct {
                limit: ?i64 = null,
            } = null,
            cpu: ?struct {
                shares: ?u64 = null,
                quota: ?i64 = null,
                period: ?u64 = null,
            } = null,
        } = null,
    } = null,
};

pub const ContainerState = struct {
    ociVersion: []const u8 = "1.0.2",
    id: []const u8,
    status: []const u8,
    bundle: []const u8,
    wasm_path: []const u8,
    pid: u32,
    created_at: i64,
    memory_limit_bytes: ?i64 = null,
    cpu_limit_ms: ?i64 = null,
    exit_code: ?i32 = null,
};

pub const ParsedState = struct {
    value: ContainerState,
    arena: *std.heap.ArenaAllocator,
    backing_allocator: std.mem.Allocator,
    pub fn deinit(self: *const @This()) void {
        self.arena.deinit();
        self.backing_allocator.destroy(self.arena);
    }
};

pub fn executeOciHooks(
    allocator: std.mem.Allocator,
    hooks_opt: ?[]const OciHook,
    state: *const ContainerState,
) !void {
    const hooks = hooks_opt orelse return;
    if (hooks.len == 0) return;

    const path_guard = @import("path_guard.zig");
    var state_json = std.Io.Writer.Allocating.init(allocator);
    defer state_json.deinit();
    try std.json.Stringify.value(state, .{}, &state_json.writer);

    for (hooks) |hook| {
        if (hook.path.len == 0 or path_guard.hasTraversalComponent(hook.path)) return error.InvalidHookPath;

        var argv_list = std.ArrayList([]const u8).empty;
        defer argv_list.deinit(allocator);
        try argv_list.append(allocator, hook.path);
        if (hook.args) |h_args| {
            if (h_args.len > 0) {
                const start_idx: usize = if (h_args[0].len > 0 and h_args[0][0] != '-') 1 else 0;
                for (h_args[start_idx..]) |a| try argv_list.append(allocator, a);
            }
        }

        const hook_environ: std.process.Environ = if (comptime @import("builtin").os.tag == .windows)
            .{ .block = .global }
        else if (comptime @import("builtin").link_libc) blk: {
            const posix_env = struct {
                extern var environ: [*:null]?[*:0]const u8;
            };
            break :blk .{ .block = .{ .slice = std.mem.span(posix_env.environ) } };
        } else .empty;

        var io_threaded = std.Io.Threaded.init(allocator, .{ .environ = hook_environ });
        defer io_threaded.deinit();
        const hook_io = io_threaded.io();

        var child = std.process.spawn(hook_io, .{
            .argv = argv_list.items,
            .stdin = .pipe,
            .stdout = .ignore,
            .stderr = .ignore,
        }) catch return error.HookFailed;

        if (child.stdin) |stdin_file| {
            stdin_file.writeStreamingAll(hook_io, state_json.written()) catch {};
            stdin_file.writeStreamingAll(hook_io, "\n") catch {};
            stdin_file.close(hook_io);
            child.stdin = null;
        }
        const term = child.wait(hook_io) catch return error.HookFailed;
        switch (term) {
            .exited => |code| if (code != 0) return error.HookFailed,
            else => return error.HookFailed,
        }
    }
}
