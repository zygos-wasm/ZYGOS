const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("../zygos.zig");
const vm = zygos.vm;

/// Runtime Control Socket API
/// Enables attaching diagnostic probes to live production instances without service interruption.
pub const RuntimeControlSocket = struct {
    allocator: std.mem.Allocator,
    socket_path: []const u8,
    store: *vm.Store,
    is_running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    is_paused: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    server: ?std.Io.net.Server = null,
    listener_thread: ?std.Thread = null,

    pub fn init(allocator: std.mem.Allocator, store: *vm.Store, socket_path: []const u8) RuntimeControlSocket {
        return .{
            .allocator = allocator,
            .store = store,
            .socket_path = socket_path,
        };
    }

    pub fn start(self: *RuntimeControlSocket) !void {
        if (comptime builtin.os.tag == .freestanding or builtin.cpu.arch.isWasm()) return error.Unsupported;
        if (self.is_running.load(.acquire)) return;
        std.Io.Dir.cwd().deleteFile(std.Options.debug_io, self.socket_path) catch {};
        const addr = try std.Io.net.UnixAddress.init(self.socket_path);
        self.server = try addr.listen(std.Options.debug_io, .{});
        errdefer {
            if (self.server) |*s| s.deinit(std.Options.debug_io);
            self.server = null;
        }
        self.is_running.store(true, .release);
        errdefer self.is_running.store(false, .release);
        self.listener_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
    }

    pub fn stop(self: *RuntimeControlSocket) void {
        if (!self.is_running.swap(false, .acq_rel)) return;
        if (self.server) |*s| {
            std.Options.debug_io.vtable.netShutdown(std.Options.debug_io.userdata, s.socket.handle, .both) catch {};
        }
        if (self.listener_thread != null) {
            if (std.Io.net.UnixAddress.init(self.socket_path)) |addr| {
                if (addr.connect(std.Options.debug_io)) |conn| {
                    conn.close(std.Options.debug_io);
                } else |_| {}
            } else |_| {}
        }
        if (self.listener_thread) |t| {
            t.join();
            self.listener_thread = null;
        }
        if (self.server) |*s| {
            s.deinit(std.Options.debug_io);
            self.server = null;
        }
        std.Io.Dir.cwd().deleteFile(std.Options.debug_io, self.socket_path) catch {};
    }

    fn acceptLoop(self: *RuntimeControlSocket) void {
        while (self.is_running.load(.acquire)) {
            const srv = &(self.server orelse break);
            const conn = srv.accept(std.Options.debug_io) catch break;
            defer conn.close(std.Options.debug_io);
            if (!self.is_running.load(.acquire)) break;

            var r_buf: [512]u8 = undefined;
            var reader = conn.reader(std.Options.debug_io, &r_buf);
            const line = (reader.interface.takeDelimiter('\n') catch continue) orelse continue;
            const trimmed = std.mem.trim(u8, line, " \t\r\n");
            if (trimmed.len == 0) continue;

            var out_buf: [1024]u8 = undefined;
            const out_len = self.handleDiagnosticCommand(trimmed, &out_buf) catch continue;
            var w_buf: [1024]u8 = undefined;
            var writer = conn.writer(std.Options.debug_io, &w_buf);
            writer.interface.writeAll(out_buf[0..out_len]) catch continue;
            writer.interface.flush() catch {};
        }
    }

    /// Processes diagnostic probes and control commands (e.g. STATUS, GC_STATS, JIT_INFO, PAUSE, RESUME)
    pub fn handleDiagnosticCommand(self: *RuntimeControlSocket, cmd: []const u8, out_buf: []u8) !usize {
        if (std.mem.eql(u8, cmd, "STATUS")) {
            const paused = self.store.safepoint_mgr.safepoint_requested.load(.acquire);
            const status_str = std.fmt.bufPrint(out_buf, "STATUS OK | funcs: {d} | mems: {d} | globals: {d} | paused: {}\n", .{
                self.store.funcs.items.len,
                self.store.mems.items.len,
                self.store.globals.items.len,
                paused,
            }) catch return error.BufferTooSmall;
            return status_str.len;
        } else if (std.mem.eql(u8, cmd, "GC_STATS")) {
            const heap = &self.store.gc_heap;
            const stats_str = std.fmt.bufPrint(
                out_buf,
                "GC STATS | collections: {d} | gen0: {d}/{d} | next_id: {d}\n",
                .{ heap.gc_count, heap.gen0_allocs, heap.nursery_capacity, heap.global_index },
            ) catch return error.BufferTooSmall;
            return stats_str.len;
        } else if (std.mem.eql(u8, cmd, "JIT_INFO")) {
            const jit_str = std.fmt.bufPrint(out_buf, "JIT ACTIVE | IC entries: {d}\n", .{self.store.jit_inline_caches_len}) catch return error.BufferTooSmall;
            return jit_str.len;
        } else if (std.mem.eql(u8, cmd, "PAUSE")) {
            self.is_paused.store(true, .release);
            self.store.safepoint_mgr.safepoint_requested.store(true, .release);
            const pause_str = std.fmt.bufPrint(out_buf, "EXECUTION PAUSED\n", .{}) catch return error.BufferTooSmall;
            return pause_str.len;
        } else if (std.mem.eql(u8, cmd, "RESUME")) {
            self.is_paused.store(false, .release);
            self.store.safepoint_mgr.endSafepoint();
            const resume_str = std.fmt.bufPrint(out_buf, "EXECUTION RESUMED\n", .{}) catch return error.BufferTooSmall;
            return resume_str.len;
        } else {
            const err_str = std.fmt.bufPrint(out_buf, "ERROR: Unknown control command '{s}'\n", .{cmd}) catch return error.BufferTooSmall;
            return err_str.len;
        }
    }
};

test "RuntimeControlSocket: STATUS command" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var control = RuntimeControlSocket.init(allocator, &store, "/tmp/zygos.sock");

    var buf: [256]u8 = undefined;
    const len = try control.handleDiagnosticCommand("STATUS", &buf);
    try std.testing.expect(len > 0);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..len], "STATUS OK"));
}

test "RuntimeControlSocket: PAUSE and RESUME commands" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var control = RuntimeControlSocket.init(allocator, &store, "/tmp/zygos_test_ctrl.sock");
    var buf: [256]u8 = undefined;

    _ = try control.handleDiagnosticCommand("PAUSE", &buf);
    try std.testing.expect(control.is_paused.load(.acquire) == true);
    try std.testing.expect(store.safepoint_mgr.safepoint_requested.load(.acquire));

    const gc_len = try control.handleDiagnosticCommand("GC_STATS", &buf);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..gc_len], "GC STATS | collections:"));

    _ = try control.handleDiagnosticCommand("RESUME", &buf);
    try std.testing.expect(control.is_paused.load(.acquire) == false);
    try std.testing.expect(!store.safepoint_mgr.safepoint_requested.load(.acquire));
}
