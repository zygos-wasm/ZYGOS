//! async/reactor.zig - Asynchronous Event Loop Reactor (IOCP / epoll)
const std = @import("std");
const builtin = @import("builtin");
const os = @import("os.zig");
const windows = os.windows;
const is_unsupported = os.is_unsupported;
const CreateIoCompletionPort = os.CreateIoCompletionPort;
const GetQueuedCompletionStatus = os.GetQueuedCompletionStatus;
const PostQueuedCompletionStatus = os.PostQueuedCompletionStatus;
const GetLastError = os.GetLastError;
const OVERLAPPED = os.OVERLAPPED;
const WSAGetOverlappedResult = os.WSAGetOverlappedResult;
const closeSocket = os.closeSocket;
const setsockopt = os.setsockopt;
const SOL_SOCKET = os.SOL_SOCKET;
const SO_UPDATE_CONNECT_CONTEXT = os.SO_UPDATE_CONNECT_CONTEXT;
const socket_mod = @import("socket.zig");
const AsyncSocket = socket_mod.AsyncSocket;
const firewall_mod = @import("firewall.zig");
const Firewall = firewall_mod.Firewall;
const tls_mod = @import("tls.zig");
const TlsContext = tls_mod.TlsContext;
const telemetry = @import("../../debug/telemetry.zig");
const BlockingMutex = @import("../../module.zig").BlockingMutex;
const wasi_io_uring = @import("../../wasi_io_uring.zig");
const WasiIoUringReactor = wasi_io_uring.WasiIoUringReactor;

const max_http_body_bytes: usize = 16 * 1024 * 1024;

pub const AsyncTimer = struct {
    id: u32,
    deadline_ns: i128,
    expired: bool = false,
    socket: ?*AsyncSocket = null,
};

pub const EventLoop = struct {
    allocator: std.mem.Allocator,
    sockets: std.ArrayListUnmanaged(*AsyncSocket) = .empty,
    tokens: std.AutoHashMapUnmanaged(usize, *AsyncSocket) = .empty,
    next_token: usize = 1,
    timers: std.ArrayListUnmanaged(AsyncTimer) = .empty,
    next_timer_id: u32 = 1,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    mutex: BlockingMutex = .{},
    tls_ctx: ?TlsContext = null,

    max_pending_events: std.atomic.Value(usize) = std.atomic.Value(usize).init(1000),
    max_timers: std.atomic.Value(usize) = std.atomic.Value(usize).init(500),
    active_timers: usize = 0,

    rate_limit_events_per_sec: std.atomic.Value(usize) = std.atomic.Value(usize).init(10000),
    events_this_second: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    last_second_timestamp: (if (builtin.cpu.arch.isWasm() and builtin.os.tag == .freestanding) struct {
        raw: i64 = 0,
        pub fn init(v: i64) @This() {
            return .{ .raw = v };
        }
        pub inline fn load(self: *const @This(), _: std.builtin.AtomicOrder) i64 {
            return self.raw;
        }
        pub inline fn store(self: *@This(), v: i64, _: std.builtin.AtomicOrder) void {
            self.raw = v;
        }
        pub inline fn cmpxchgStrong(self: *@This(), expected: i64, new_val: i64, _: std.builtin.AtomicOrder, _: std.builtin.AtomicOrder) ?i64 {
            if (self.raw == expected) {
                self.raw = new_val;
                return null;
            }
            return self.raw;
        }
    } else std.atomic.Value(i64)) = if (builtin.cpu.arch.isWasm() and builtin.os.tag == .freestanding) .{ .raw = 0 } else std.atomic.Value(i64).init(0),

    iocp_port: if (builtin.os.tag == .windows) ?std.os.windows.HANDLE else void = if (builtin.os.tag == .windows) null else {},
    epoll_fd: if (builtin.os.tag == .linux) std.posix.fd_t else void = if (builtin.os.tag == .linux) -1 else {},
    io_uring_reactor: ?WasiIoUringReactor = null,

    fn lock(self: *EventLoop) void {
        self.mutex.lock();
    }

    fn unlock(self: *EventLoop) void {
        self.mutex.unlock();
    }

    fn isSocketRegisteredLocked(self: *const EventLoop, target: *const AsyncSocket) bool {
        for (self.sockets.items) |s| {
            if (s == target) return true;
        }
        return false;
    }

    fn getSocketTokenLocked(self: *const EventLoop, target: *const AsyncSocket) ?usize {
        var it = self.tokens.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.* == target) return entry.key_ptr.*;
        }
        return null;
    }

    pub fn init(allocator: std.mem.Allocator) EventLoop {
        var self = EventLoop{
            .allocator = allocator,
            .sockets = .empty,
            .running = std.atomic.Value(bool).init(false),
            .tls_ctx = TlsContext.init(allocator),
            .max_pending_events = std.atomic.Value(usize).init(1000),
            .max_timers = std.atomic.Value(usize).init(500),
            .active_timers = 0,
            .rate_limit_events_per_sec = std.atomic.Value(usize).init(10000),
        };

        if (comptime builtin.os.tag == .windows) {
            const port = CreateIoCompletionPort(std.os.windows.INVALID_HANDLE_VALUE, null, 0, 0);
            self.iocp_port = port;
        } else if (comptime builtin.os.tag == .linux) {
            const c = struct {
                pub extern "c" fn epoll_create1(flags: c_int) c_int;
            };
            const fd = c.epoll_create1(0);
            self.epoll_fd = fd;
        }
        if (comptime !is_unsupported) {
            self.io_uring_reactor = WasiIoUringReactor.init(allocator) catch null;
        }

        return self;
    }

    pub const HttpResponse = struct {
        status: usize,
        body: []const u8,
    };

    fn resolveSecureTempDirPath() []const u8 {
        if (comptime builtin.os.tag == .windows) {
            if (std.c.getenv("TEMP")) |p| return std.mem.span(p);
            if (std.c.getenv("TMP")) |p| return std.mem.span(p);
            return ".";
        } else {
            if (std.c.getenv("TMPDIR")) |p| return std.mem.span(p);
            return "/tmp";
        }
    }

    fn writeTempCredentialFile(dir: std.Io.Dir, filename: []const u8, data: []const u8) !void {
        var file = try dir.createFile(std.Options.debug_io, filename, .{ .exclusive = true });
        var closed = false;
        errdefer {
            if (!closed) file.close(std.Options.debug_io);
            dir.deleteFile(std.Options.debug_io, filename) catch {};
        }
        if (comptime builtin.os.tag != .windows) {
            _ = std.c.fchmod(file.handle, 0o600);
        }
        try file.writeStreamingAll(std.Options.debug_io, data);
        file.close(std.Options.debug_io);
        closed = true;
    }

    fn fetchHttpViaCurl(
        self: *EventLoop,
        url: []const u8,
        cert_data: ?[]const u8,
        key_data: ?[]const u8,
        proxy_snap: firewall_mod.Firewall.ProxySnapshot,
    ) !HttpResponse {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.allocator);

        try argv.appendSlice(self.allocator, &.{ "curl", "-s", "-S", "-i", "-X", "GET" });

        var cert_name_buf: [64]u8 = undefined;
        var key_name_buf: [64]u8 = undefined;
        var cert_full_buf: [512]u8 = undefined;
        var key_full_buf: [512]u8 = undefined;
        var cert_name_opt: ?[]const u8 = null;
        var key_name_opt: ?[]const u8 = null;
        var tmp_dir_opt: ?std.Io.Dir = null;
        defer {
            if (tmp_dir_opt) |*td| {
                if (cert_name_opt) |p| td.deleteFile(std.Options.debug_io, p) catch {};
                if (key_name_opt) |p| td.deleteFile(std.Options.debug_io, p) catch {};
                td.close(std.Options.debug_io);
            }
        }

        if (cert_data) |cdata| {
            const kdata = key_data orelse return error.MissingClientKey;
            const tmp_base = resolveSecureTempDirPath();
            const tmp_dir = if (std.mem.eql(u8, tmp_base, "."))
                try std.Io.Dir.cwd().openDir(std.Options.debug_io, ".", .{})
            else
                std.Io.Dir.openDirAbsolute(std.Options.debug_io, tmp_base, .{}) catch try std.Io.Dir.cwd().openDir(std.Options.debug_io, ".", .{});
            tmp_dir_opt = tmp_dir;

            var rand_bytes: [16]u8 = undefined;
            os.getRandomBytes(&rand_bytes);
            const hex_id = std.fmt.bytesToHex(rand_bytes, .lower);
            const cname = try std.fmt.bufPrint(&cert_name_buf, "zygos_mtls_cert_{s}.pem", .{hex_id});
            const kname = try std.fmt.bufPrint(&key_name_buf, "zygos_mtls_key_{s}.pem", .{hex_id});
            try writeTempCredentialFile(tmp_dir, cname, cdata);
            cert_name_opt = cname;
            try writeTempCredentialFile(tmp_dir, kname, kdata);
            key_name_opt = kname;

            const sep: u8 = if (comptime builtin.os.tag == .windows) '\\' else '/';
            const cpath = try std.fmt.bufPrint(&cert_full_buf, "{s}{c}{s}", .{ tmp_base, sep, cname });
            const kpath = try std.fmt.bufPrint(&key_full_buf, "{s}{c}{s}", .{ tmp_base, sep, kname });
            try argv.appendSlice(self.allocator, &.{ "--cert", cpath, "--key", kpath });
        }

        var proxy_buf: [320]u8 = undefined;
        if (proxy_snap.host) |ph| {
            if (proxy_snap.proxy_type == .http) {
                const p_str = try std.fmt.bufPrint(&proxy_buf, "http://{s}:{d}", .{ ph, proxy_snap.port });
                try argv.appendSlice(self.allocator, &.{ "--proxy", p_str });
            } else if (proxy_snap.proxy_type == .socks5) {
                const p_str = try std.fmt.bufPrint(&proxy_buf, "{s}:{d}", .{ ph, proxy_snap.port });
                try argv.appendSlice(self.allocator, &.{ "--socks5-hostname", p_str });
            }
        }

        try argv.appendSlice(self.allocator, &.{ "--", url });

        var t = std.Io.Threaded.init(self.allocator, .{
            .async_limit = .nothing,
            .concurrent_limit = .nothing,
        });
        defer t.deinit();

        const run_res = try std.process.run(self.allocator, t.io(), .{
            .argv = argv.items,
            .stdout_limit = .limited(max_http_body_bytes + 65536),
        });
        defer self.allocator.free(run_res.stdout);
        defer self.allocator.free(run_res.stderr);

        switch (run_res.term) {
            .exited => |code| if (code != 0) return error.Unsupported,
            else => return error.Unsupported,
        }

        const stdout = run_res.stdout;
        var offset: usize = 0;
        var status: usize = 200;
        while (offset < stdout.len) {
            const sep_len: usize, const sep_idx: usize = if (std.mem.indexOfPos(u8, stdout, offset, "\r\n\r\n")) |idx|
                .{ 4, idx }
            else if (std.mem.indexOfPos(u8, stdout, offset, "\n\n")) |idx|
                .{ 2, idx }
            else
                break;

            const block = stdout[offset..sep_idx];
            const first_line_end = std.mem.indexOfAny(u8, block, "\r\n") orelse block.len;
            const first_line = block[0..first_line_end];
            var it = std.mem.tokenizeAny(u8, first_line, " ");
            _ = it.next();
            if (it.next()) |status_str| {
                status = std.fmt.parseInt(usize, status_str, 10) catch 200;
            }
            offset = sep_idx + sep_len;
            const is_connect_tunnel = (status == 200 and std.mem.indexOf(u8, first_line, "Connection established") != null);
            if ((status >= 100 and status < 200) or is_connect_tunnel) continue;
            break;
        }

        const body_slice = stdout[offset..];
        if (body_slice.len > max_http_body_bytes) return error.StreamTooLong;
        return HttpResponse{
            .status = status,
            .body = try self.allocator.dupe(u8, body_slice),
        };
    }

    pub fn fetchHttp(self: *EventLoop, url: []const u8, firewall: ?*Firewall) !HttpResponse {
        if (comptime is_unsupported) return error.Unsupported;

        const uri = std.Uri.parse(url) catch return error.Unsupported;
        var host_buf: [512]u8 = undefined;
        const raw_host = if (uri.host) |h| h.toRaw(&host_buf) catch return error.Unsupported else return error.Unsupported;
        const fw_host = if (raw_host.len >= 2 and raw_host[0] == '[' and raw_host[raw_host.len - 1] == ']')
            raw_host[1 .. raw_host.len - 1]
        else
            raw_host;
        const default_port: u16 = if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) 443 else 80;
        const port: u16 = uri.port orelse default_port;

        var proxy_snap: firewall_mod.Firewall.ProxySnapshot = .{ .proxy_type = .none, .host = null, .port = 0 };
        defer if (proxy_snap.host) |ph| self.allocator.free(ph);
        if (firewall) |fw| {
            try fw.checkConnection(fw_host, port);
            proxy_snap = try fw.snapshotProxy(self.allocator);
        }

        if (self.tls_ctx) |*tls| {
            if (tls.active) {
                const cert_data = tls.client_cert_data orelse return error.MissingClientCertificate;
                const key_data = tls.client_key_data orelse return error.MissingClientKey;
                return self.fetchHttpViaCurl(url, cert_data, key_data, proxy_snap);
            }
        }

        if (proxy_snap.proxy_type == .socks5 and proxy_snap.host != null) {
            return self.fetchHttpViaCurl(url, null, null, proxy_snap);
        }

        var client = std.http.Client{ .allocator = self.allocator, .io = std.Options.debug_io };
        defer client.deinit();

        var proxy_obj: std.http.Client.Proxy = undefined;
        if (proxy_snap.proxy_type == .http) {
            if (proxy_snap.host) |ph| {
                proxy_obj = .{
                    .protocol = .plain,
                    .host = .{ .bytes = ph },
                    .port = proxy_snap.port,
                    .authorization = null,
                    .supports_connect = true,
                };
                client.http_proxy = &proxy_obj;
                client.https_proxy = &proxy_obj;
            }
        }

        var req = try client.request(.GET, uri, .{});
        defer req.deinit();

        try req.sendBodiless();

        var redirect_buf: [4096]u8 = undefined;
        var response = try req.receiveHead(&redirect_buf);

        var transfer_buf: [4096]u8 = undefined;
        const body_reader = response.reader(&transfer_buf);
        const body = try body_reader.allocRemaining(self.allocator, .limited(max_http_body_bytes));

        return HttpResponse{
            .status = @intCast(@backingInt(response.head.status)),
            .body = body,
        };
    }

    pub fn deinit(self: *EventLoop) void {
        self.lock();
        if (self.io_uring_reactor) |*uring| {
            uring.deinit();
            self.io_uring_reactor = null;
        }
        if (comptime builtin.os.tag == .windows) {
            if (self.iocp_port) |port| {
                _ = std.os.windows.CloseHandle(port);
            }
        } else if (comptime builtin.os.tag == .linux) {
            if (self.epoll_fd != -1) {
                closeSocket(self.epoll_fd);
            }
        }
        self.sockets.deinit(self.allocator);
        self.tokens.deinit(self.allocator);
        self.timers.deinit(self.allocator);
        if (self.tls_ctx) |*tls| tls.deinit();
        self.unlock();
    }

    pub fn reset(self: *EventLoop) void {
        self.lock();
        defer self.unlock();
        if (comptime builtin.os.tag == .linux) {
            if (self.epoll_fd != -1) {
                const c = struct {
                    pub extern "c" fn epoll_ctl(epfd: c_int, op: c_int, fd: c_int, event: ?*anyopaque) c_int;
                    const EPOLL_CTL_DEL = 2;
                };
                var dummy_event: std.os.linux.epoll_event = undefined;
                for (self.sockets.items) |sock| {
                    if (sock.fd >= 0) {
                        _ = c.epoll_ctl(self.epoll_fd, c.EPOLL_CTL_DEL, sock.fd, &dummy_event);
                    }
                }
            }
        }
        self.sockets.clearRetainingCapacity();
        self.tokens.clearRetainingCapacity();
        self.timers.clearRetainingCapacity();
        self.active_timers = 0;
        self.events_this_second.store(0, .release);
        self.last_second_timestamp.store(0, .release);
    }

    pub fn setMaxPendingEvents(self: *EventLoop, limit: usize) void {
        self.max_pending_events.store(limit, .release);
    }

    pub fn setMaxTimers(self: *EventLoop, limit: usize) void {
        self.max_timers.store(limit, .release);
    }

    pub fn setRateLimitEventsPerSec(self: *EventLoop, limit: usize) void {
        self.rate_limit_events_per_sec.store(limit, .release);
    }

    pub fn register(self: *EventLoop, socket: *AsyncSocket) !void {
        if (comptime is_unsupported) return error.Unsupported;
        self.lock();
        defer self.unlock();

        if (self.sockets.items.len >= self.max_pending_events.load(.acquire)) {
            return error.TooManyPendingEvents;
        }

        while (self.next_token == 0 or self.tokens.contains(self.next_token)) {
            self.next_token +%= 1;
        }
        const token = self.next_token;
        self.next_token +%= 1;

        try self.tokens.put(self.allocator, token, socket);
        errdefer _ = self.tokens.remove(token);

        try self.sockets.append(self.allocator, socket);
        errdefer _ = self.sockets.pop();

        if (comptime builtin.os.tag == .windows) {
            if (self.iocp_port) |port| {
                const sock_handle = @as(std.os.windows.HANDLE, @ptrCast(socket.fd));
                const invalid_handle = @as(std.os.windows.HANDLE, @ptrFromInt(@as(usize, @bitCast(@as(isize, -1)))));
                if (sock_handle != invalid_handle) {
                    const res = CreateIoCompletionPort(sock_handle, port, @intCast(token), 0);
                    if (res == null) return error.Unsupported;
                }
            }
        } else if (comptime builtin.os.tag == .linux) {
            const c = struct {
                pub extern "c" fn epoll_ctl(epfd: c_int, op: c_int, fd: c_int, event: ?*anyopaque) c_int;
                const EPOLLIN = 0x001;
                const EPOLLOUT = 0x004;
                const EPOLLET = 0x80000000;
                const EPOLL_CTL_ADD = 1;
            };
            if (socket.fd >= 0) {
                var event = std.os.linux.epoll_event{
                    .events = c.EPOLLIN | c.EPOLLOUT | c.EPOLLET,
                    .data = .{ .u64 = @intCast(token) },
                };
                const rc = c.epoll_ctl(self.epoll_fd, c.EPOLL_CTL_ADD, socket.fd, &event);
                if (rc < 0) return error.Unsupported;
            }
        }
    }

    pub fn unregister(self: *EventLoop, socket: *AsyncSocket) void {
        if (comptime is_unsupported) return;
        self.lock();
        defer self.unlock();

        for (self.sockets.items, 0..) |s, i| {
            if (s == socket) {
                _ = self.sockets.swapRemove(i);
                break;
            }
        }
        if (self.getSocketTokenLocked(socket)) |tok| {
            _ = self.tokens.remove(tok);
        }

        if (comptime builtin.os.tag == .linux) {
            const c = struct {
                pub extern "c" fn epoll_ctl(epfd: c_int, op: c_int, fd: c_int, event: ?*anyopaque) c_int;
                const EPOLL_CTL_DEL = 2;
            };
            var dummy_event: std.os.linux.epoll_event = undefined;
            _ = c.epoll_ctl(self.epoll_fd, c.EPOLL_CTL_DEL, socket.fd, &dummy_event);
        }
    }

    pub fn registerTimer(self: *EventLoop) !void {
        self.lock();
        defer self.unlock();
        if (self.active_timers >= self.max_timers.load(.acquire)) {
            return error.TooManyTimers;
        }
        self.active_timers += 1;
    }

    pub fn unregisterTimer(self: *EventLoop) void {
        self.lock();
        defer self.unlock();
        if (self.active_timers > 0) {
            self.active_timers -= 1;
        }
    }

    pub fn scheduleTimer(self: *EventLoop, duration_ms: u64, socket: ?*AsyncSocket) !u32 {
        self.lock();
        defer self.unlock();
        if (self.active_timers >= self.max_timers.load(.acquire)) {
            return error.TooManyTimers;
        }
        if (self.next_timer_id == std.math.maxInt(u32)) {
            return error.TooManyTimers;
        }
        const id = self.next_timer_id;
        self.next_timer_id += 1;
        self.active_timers += 1;
        const now_ns = telemetry.getNsTimestamp();
        try self.timers.append(self.allocator, .{
            .id = id,
            .deadline_ns = now_ns + @as(i128, @intCast(duration_ms)) * 1_000_000,
            .socket = socket,
        });
        return id;
    }

    pub fn checkExpiredTimers(self: *EventLoop) usize {
        self.lock();
        defer self.unlock();
        const now_ns = telemetry.getNsTimestamp();
        var expired_count: usize = 0;
        var i: usize = 0;
        while (i < self.timers.items.len) {
            var t = &self.timers.items[i];
            if (!t.expired and now_ns >= t.deadline_ns) {
                t.expired = true;
                expired_count += 1;
                if (t.socket) |sock| {
                    sock.lock();
                    if (sock.state == .connecting) sock.state = .closed;
                    sock.unlock();
                }
                if (self.active_timers > 0) self.active_timers -= 1;
                _ = self.timers.swapRemove(i);
            } else {
                i += 1;
            }
        }
        return expired_count;
    }

    pub fn postWakeup(self: *EventLoop, socket: *AsyncSocket, bytes: u32) !void {
        if (comptime builtin.os.tag == .windows) {
            if (self.iocp_port) |port| {
                self.lock();
                const tok = self.getSocketTokenLocked(socket) orelse {
                    self.unlock();
                    return error.SocketNotRegistered;
                };
                self.unlock();
                const rc = PostQueuedCompletionStatus(port, bytes, @intCast(tok), &socket.read_overlapped);
                if (rc == .FALSE) return error.Unsupported;
            }
        } else {
            socket.last_io_bytes.store(bytes, .release);
            socket.io_ready.store(true, .release);
        }
    }

    fn checkRateLimit(self: *EventLoop, now_ns: i128) !void {
        const now: i64 = @intCast(@divTrunc(now_ns, 1_000_000_000));
        const last_sec = self.last_second_timestamp.load(.acquire);
        if (now - last_sec >= 1) {
            if (self.last_second_timestamp.cmpxchgStrong(last_sec, now, .seq_cst, .acquire) == null) {
                self.events_this_second.store(0, .release);
            }
        } else if (self.events_this_second.load(.acquire) >= self.rate_limit_events_per_sec.load(.acquire)) {
            std.Thread.yield() catch {};
            return error.RateLimitExceeded;
        }
    }

    pub fn poll(self: *EventLoop, timeout_ms: i32) !usize {
        if (comptime is_unsupported) return error.Unsupported;

        const now_ns = telemetry.getNsTimestamp();
        try self.checkRateLimit(now_ns);

        var resolved_connecting: usize = self.checkExpiredTimers();
        defer {
            _ = self.events_this_second.fetchAdd(resolved_connecting, .seq_cst);
        }

        // Compute non-blocking dynamic timeout capped by nearest active timer deadline
        var effective_timeout_ms: i32 = timeout_ms;
        self.lock();
        for (self.timers.items) |t| {
            if (!t.expired) {
                const rem_ns = t.deadline_ns - now_ns;
                const rem_ms: i32 = if (rem_ns <= 0) 0 else @intCast(@min(@as(i128, std.math.maxInt(i32)), @divTrunc(rem_ns, 1_000_000)));
                if (effective_timeout_ms < 0 or rem_ms < effective_timeout_ms) {
                    effective_timeout_ms = rem_ms;
                }
            }
        }
        self.unlock();

        if (comptime builtin.os.tag == .windows) {
            if (self.iocp_port) |port| {
                var bytes_transferred: std.os.windows.DWORD = 0;
                var completion_key: windows.ULONG_PTR = 0;
                var overlapped: ?*OVERLAPPED = null;

                const wait_timeout: u32 = if (effective_timeout_ms < 0) std.math.maxInt(u32) else @intCast(effective_timeout_ms);
                const res = GetQueuedCompletionStatus(port, &bytes_transferred, &completion_key, &overlapped, wait_timeout);

                if (res == .FALSE) {
                    const err = GetLastError();
                    if (err != 258 and completion_key != 0) {
                        self.lock();
                        defer self.unlock();
                        if (self.tokens.get(@intCast(completion_key))) |candidate| {
                            if (self.isSocketRegisteredLocked(candidate)) {
                                candidate.lock();
                                defer candidate.unlock();
                                if (candidate.state == .connecting) {
                                    candidate.state = .closed;
                                    resolved_connecting += 1;
                                } else if (overlapped != null and overlapped.? == &candidate.write_overlapped and candidate.overlapped_write_len > 0) {
                                    const rollback = candidate.overlapped_write_len;
                                    candidate.overlapped_write_len = 0;
                                    const prev = candidate.pending_write_bytes.fetchSub(rollback, .release);
                                    const rem = prev -| rollback;
                                    if (rem <= candidate.write_watermark_low) {
                                        candidate.backpressure_active.store(false, .release);
                                    }
                                }
                            }
                        }
                    }
                } else if (completion_key != 0) {
                    self.lock();
                    defer self.unlock();
                    if (self.tokens.get(@intCast(completion_key))) |candidate| {
                        if (self.isSocketRegisteredLocked(candidate)) {
                            candidate.lock();
                            defer candidate.unlock();
                            if (candidate.state == .connecting) {
                                var num_bytes: u32 = 0;
                                var flags: u32 = 0;
                                const o_res = WSAGetOverlappedResult(candidate.fd, &candidate.overlapped, &num_bytes, .FALSE, &flags);
                                if (o_res.toBool()) {
                                    candidate.state = .connected;
                                    _ = setsockopt(candidate.fd, SOL_SOCKET, SO_UPDATE_CONNECT_CONTEXT, null, 0);
                                } else {
                                    candidate.state = .closed;
                                }
                                resolved_connecting += 1;
                            } else if (overlapped != null and overlapped.? == &candidate.write_overlapped) {
                                const transferred: usize = @intCast(bytes_transferred);
                                const rollback = candidate.overlapped_write_len;
                                candidate.overlapped_write_len = 0;
                                const prev = candidate.pending_write_bytes.fetchSub(rollback, .release);
                                const rem = prev -| rollback;
                                if (rem <= candidate.write_watermark_low) {
                                    candidate.backpressure_active.store(false, .release);
                                }
                                candidate.last_io_bytes.store(transferred, .release);
                                candidate.io_ready.store(true, .release);
                                resolved_connecting += 1;
                            } else {
                                candidate.last_io_bytes.store(bytes_transferred, .release);
                                candidate.io_ready.store(true, .release);
                                resolved_connecting += 1;
                            }
                        }
                    }
                }
            }
        } else if (comptime builtin.os.tag == .linux) {
            if (self.epoll_fd != -1) {
                const c = struct {
                    pub extern "c" fn epoll_wait(epfd: c_int, events: ?*anyopaque, maxevents: c_int, timeout: c_int) c_int;
                };
                var events: [64]std.os.linux.epoll_event = undefined;
                const ready_int = c.epoll_wait(self.epoll_fd, &events, 64, @intCast(effective_timeout_ms));
                if (ready_int > 0) {
                    self.lock();
                    defer self.unlock();
                    const ready = @as(usize, @intCast(ready_int));
                    for (events[0..ready]) |ev| {
                        const tok = std.math.cast(usize, ev.data.u64) orelse continue;
                        if (tok == 0) continue;
                        const candidate = self.tokens.get(tok) orelse continue;
                        if (!self.isSocketRegisteredLocked(candidate)) continue;
                        candidate.lock();
                        if (candidate.state == .connecting) {
                            var so_error: i32 = 0;
                            var opt_len: std.posix.socklen_t = @sizeOf(i32);
                            _ = std.c.getsockopt(candidate.fd, std.posix.SOL.SOCKET, std.posix.SO.ERROR, @ptrCast(&so_error), &opt_len);
                            if (so_error == 0) {
                                candidate.state = .connected;
                                candidate.io_ready.store(true, .release);
                                resolved_connecting += 1;
                            } else {
                                candidate.state = .closed;
                            }
                        } else {
                            candidate.io_ready.store(true, .release);
                            resolved_connecting += 1;
                        }
                        candidate.unlock();
                    }
                }
            }
        } else {
            var connecting_fds: std.ArrayListUnmanaged(std.posix.pollfd) = .empty;
            defer connecting_fds.deinit(self.allocator);

            self.lock();
            for (self.sockets.items) |s| {
                if (s.state == .connecting) {
                    connecting_fds.append(self.allocator, .{
                        .fd = s.fd,
                        .events = std.posix.POLL.OUT,
                        .revents = 0,
                    }) catch {};
                }
            }
            self.unlock();

            if (connecting_fds.items.len > 0) {
                const ready = std.posix.poll(connecting_fds.items, @intCast(effective_timeout_ms)) catch 0;
                if (ready > 0) {
                    self.lock();
                    defer self.unlock();
                    for (connecting_fds.items) |pfd| {
                        if ((pfd.revents & std.posix.POLL.OUT) != 0) {
                            for (self.sockets.items) |s| {
                                if (s.fd == pfd.fd) {
                                    s.lock();
                                    s.state = .connected;
                                    s.unlock();
                                    resolved_connecting += 1;
                                }
                            }
                        }
                    }
                }
            } else if (effective_timeout_ms > 0) {
                if (comptime !is_unsupported) {
                    if (comptime builtin.os.tag == .windows) {
                        const kernel32 = struct {
                            pub extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
                        };
                        kernel32.Sleep(@intCast(effective_timeout_ms));
                    } else {
                        const sec = @divTrunc(effective_timeout_ms, 1000);
                        const nsec = @mod(effective_timeout_ms, 1000) * 1_000_000;
                        const ts = std.posix.timespec{ .sec = @intCast(sec), .nsec = @intCast(nsec) };
                        _ = std.c.nanosleep(&ts, null);
                    }
                }
            }
        }

        return resolved_connecting;
    }

    pub fn pollDescriptors(
        self: *EventLoop,
        fds: []const std.posix.socket_t,
        want_read: []const bool,
        want_write: []const bool,
        revents_out: []u8,
        timeout_ms: i32,
    ) !usize {
        if (comptime is_unsupported) return error.Unsupported;
        try self.checkRateLimit(telemetry.getNsTimestamp());
        const ready_count = try @import("poll_backend.zig").pollDescriptorsBackend(
            self.allocator,
            &self.io_uring_reactor,
            fds,
            want_read,
            want_write,
            revents_out,
            timeout_ms,
        );
        _ = self.events_this_second.fetchAdd(ready_count, .seq_cst);
        return ready_count;
    }

    pub fn start(self: *EventLoop) !void {
        if (comptime is_unsupported) return error.Unsupported;
        self.running.store(true, .release);
    }

    pub fn stop(self: *EventLoop) void {
        if (comptime is_unsupported) return;
        self.running.store(false, .release);
    }
};
