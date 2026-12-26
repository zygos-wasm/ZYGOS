const std = @import("std");
const builtin = @import("builtin");
const os = @import("os.zig");
const dns = @import("dns.zig");
const sock_mod = @import("socket.zig");

const AsyncSocket = sock_mod.AsyncSocket;
const is_unsupported = os.is_unsupported;
const closeSocket = os.closeSocket;
const OVERLAPPED = os.OVERLAPPED;
const windows = os.windows;
const ioctlsocket = os.ioctlsocket;
const WSAGetLastError = os.WSAGetLastError;
const GUID = os.GUID;
const SIO_GET_EXTENSION_FUNCTION_POINTER = os.SIO_GET_EXTENSION_FUNCTION_POINTER;
const WSAID_CONNECTEX = os.WSAID_CONNECTEX;
const LPFN_CONNECTEX = os.LPFN_CONNECTEX;
const WSAIoctl = os.WSAIoctl;
const win32_sockets = os.win32_sockets;
const setsockopt = os.setsockopt;
const WSASocketW = os.WSASocketW;
const WSA_FLAG_OVERLAPPED = os.WSA_FLAG_OVERLAPPED;
const SOL_SOCKET = os.SOL_SOCKET;
const SO_UPDATE_CONNECT_CONTEXT = os.SO_UPDATE_CONNECT_CONTEXT;
const FIONBIO = os.FIONBIO;
const timeval = os.timeval;
const fd_set = os.fd_set;
const select = os.select;
const sockaddr_in_win = os.sockaddr_in_win;
const sockaddr_in6_win = os.sockaddr_in6_win;

pub const win_getsockopt = struct {
    pub extern "ws2_32" fn getsockopt(s: std.posix.socket_t, level: i32, optname: i32, optval: [*]u8, optlen: *std.posix.socklen_t) callconv(.winapi) i32;
}.getsockopt;

pub fn createRawSocket(sock_type: AsyncSocket.SocketType, is_ipv6: bool) !std.posix.socket_t {
    if (comptime builtin.os.tag == .windows) {
        const af: i32 = if (is_ipv6) 23 else 2;
        const kind = if (sock_type == .tcp) @as(i32, 1) else @as(i32, 2);
        const proto = if (sock_type == .tcp) @as(i32, 6) else @as(i32, 17);
        const fd = WSASocketW(af, kind, proto, null, 0, WSA_FLAG_OVERLAPPED);
        if (@intFromPtr(fd) == ~@as(usize, 0)) return error.Unsupported;
        return fd;
    } else {
        const af: c_uint = if (is_ipv6) @intCast(std.posix.AF.INET6) else @intCast(std.posix.AF.INET);
        const proto: c_uint = if (sock_type == .tcp) @intCast(std.posix.IPPROTO.TCP) else @intCast(std.posix.IPPROTO.UDP);
        const kind: c_uint = if (sock_type == .tcp) @intCast(std.posix.SOCK.STREAM) else @intCast(std.posix.SOCK.DGRAM);
        const fd = std.c.socket(af, kind, proto);
        if (fd < 0) return error.Unsupported;
        if (@hasDecl(std.posix.SO, "NOSIGPIPE")) {
            var opt: i32 = 1;
            _ = std.c.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.NOSIGPIPE, @ptrCast(&opt), @sizeOf(i32));
        }
        return fd;
    }
}

pub fn ensureAddressFamily(self: *AsyncSocket, ip_addr: std.Io.net.IpAddress) !void {
    const want_v6 = (ip_addr == .ip6);
    const want_family: u16 = if (want_v6)
        (if (comptime builtin.os.tag == .windows) 23 else @intCast(std.posix.AF.INET6))
    else
        (if (comptime builtin.os.tag == .windows) 2 else @intCast(std.posix.AF.INET));
    if (self.family == want_family) return;

    const new_fd = try createRawSocket(self.sock_type, want_v6);
    closeSocket(self.fd);
    self.fd = new_fd;
    self.family = want_family;
    try self.setNonBlocking();
}

pub fn setBlocking(self: *AsyncSocket, blocking: bool) !void {
    if (comptime is_unsupported) return error.Unsupported;
    if (comptime builtin.os.tag == .windows) {
        var mode: u32 = if (blocking) 0 else 1;
        const res = ioctlsocket(self.fd, FIONBIO, &mode);
        if (res != 0) return error.Unsupported;
    } else {
        const c = struct {
            pub extern "c" fn fcntl(fd: std.posix.socket_t, cmd: c_int, arg: c_int) c_int;
        };
        const nonblock_flag: c_int = @bitCast(std.posix.O{ .NONBLOCK = true });
        const flags = c.fcntl(self.fd, std.posix.F.GETFL, 0);
        if (flags >= 0) {
            const new_flags = if (blocking) (flags & ~nonblock_flag) else (flags | nonblock_flag);
            _ = c.fcntl(self.fd, std.posix.F.SETFL, new_flags);
        }
    }
}

pub fn setTimeouts(self: *AsyncSocket, ms: u32) !void {
    if (comptime is_unsupported) return error.Unsupported;
    if (comptime builtin.os.tag == .windows) {
        const SO_RCVTIMEO = 0x1006;
        const SO_SNDTIMEO = 0x1005;
        const val: i32 = @intCast(ms);
        const optval = @as([*]const u8, @ptrCast(&val));
        _ = setsockopt(self.fd, SOL_SOCKET, SO_RCVTIMEO, optval, @sizeOf(i32));
        _ = setsockopt(self.fd, SOL_SOCKET, SO_SNDTIMEO, optval, @sizeOf(i32));
    } else {
        const tv = std.posix.timeval{
            .sec = @intCast(ms / 1000),
            .usec = @intCast((ms % 1000) * 1000),
        };
        try std.posix.setsockopt(self.fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, std.mem.asBytes(&tv));
        try std.posix.setsockopt(self.fd, std.posix.SOL.SOCKET, std.posix.SO.SNDTIMEO, std.mem.asBytes(&tv));
    }
}

pub fn connect(self: *AsyncSocket, host: []const u8, port: u16) !void {
    if (comptime is_unsupported) return error.Unsupported;
    self.lock();
    defer self.unlock();

    var ip_addr: std.Io.net.IpAddress = undefined;
    try dns.resolveHostName(host, port, &ip_addr);
    try ensureAddressFamily(self, ip_addr);
    self.state = .connecting;

    if (comptime builtin.os.tag == .windows) {
        if (ip_addr == .ip4) {
            const saddr_any = sockaddr_in_win{ .sin_family = 2, .sin_port = 0, .sin_addr = .{ .S_un = .{ .S_addr = 0 } }, .sin_zero = @splat(0) };
            if (win32_sockets.bind(self.fd, @ptrCast(&saddr_any), @sizeOf(sockaddr_in_win)) != 0) {
                self.state = .closed;
                return error.Unsupported;
            }
        } else {
            const saddr_any = sockaddr_in6_win{ .sin6_family = 23, .sin6_port = 0, .sin6_flowinfo = 0, .sin6_addr = .{ .u = .{ .Byte = @splat(0) } }, .sin6_scope_id = 0 };
            if (win32_sockets.bind(self.fd, @ptrCast(&saddr_any), @sizeOf(sockaddr_in6_win)) != 0) {
                self.state = .closed;
                return error.Unsupported;
            }
        }

        var guid = WSAID_CONNECTEX;
        var connect_ex_ptr: ?*anyopaque = null;
        var bytes_returned: u32 = 0;
        const ioctl_rc = WSAIoctl(self.fd, SIO_GET_EXTENSION_FUNCTION_POINTER, &guid, @sizeOf(GUID), @ptrCast(&connect_ex_ptr), @sizeOf(?*anyopaque), &bytes_returned, null, null);
        if (ioctl_rc != 0) {
            self.state = .closed;
            return error.Unsupported;
        }
        const connect_ex = @as(LPFN_CONNECTEX, @ptrCast(connect_ex_ptr.?));
        @memset(std.mem.asBytes(&self.overlapped), 0);
        var bytes_sent: u32 = 0;
        var connect_rc: windows.BOOL = .FALSE;

        if (ip_addr == .ip4) {
            const win_saddr = sockaddr_in_win{ .sin_family = 2, .sin_port = std.mem.nativeToBig(u16, port), .sin_addr = .{ .S_un = .{ .S_addr = @bitCast(ip_addr.ip4.bytes) } }, .sin_zero = @splat(0) };
            connect_rc = connect_ex(self.fd, @ptrCast(&win_saddr), @sizeOf(sockaddr_in_win), null, 0, &bytes_sent, &self.overlapped);
        } else {
            const win_saddr = sockaddr_in6_win{ .sin6_family = 23, .sin6_port = std.mem.nativeToBig(u16, port), .sin6_flowinfo = ip_addr.ip6.flow, .sin6_addr = .{ .u = .{ .Byte = ip_addr.ip6.bytes } }, .sin6_scope_id = 0 };
            connect_rc = connect_ex(self.fd, @ptrCast(&win_saddr), @sizeOf(sockaddr_in6_win), null, 0, &bytes_sent, &self.overlapped);
        }

        if (connect_rc == .FALSE) {
            const err = WSAGetLastError();
            // WSA_IO_PENDING: the connection attempt is in flight,
            // which this call reports as success. Any other failure
            // is a connect failure and takes the connect mapping.
            if (err == 997) return;
            self.state = .closed;
            return os.connectErrorFromWsa(err);
        }
        self.state = .connected;
        _ = setsockopt(self.fd, SOL_SOCKET, SO_UPDATE_CONNECT_CONTEXT, null, 0);
    } else {
        switch (ip_addr) {
            .ip4 => |ip4| {
                const saddr = std.posix.sockaddr.in{ .family = std.posix.AF.INET, .port = std.mem.nativeToBig(u16, port), .addr = @bitCast(ip4.bytes), .zero = @splat(0) };
                if (std.c.connect(self.fd, @ptrCast(&saddr), @sizeOf(std.posix.sockaddr.in)) < 0) {
                    const err: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
                    if (err == .AGAIN or err == .INPROGRESS or err == .ALREADY) return;
                    self.state = .closed;
                    return os.connectErrorFromErrno(err);
                }
            },
            .ip6 => |ip6| {
                const saddr = std.posix.sockaddr.in6{ .family = std.posix.AF.INET6, .port = std.mem.nativeToBig(u16, port), .flowinfo = ip6.flow, .addr = ip6.bytes, .scope_id = 0 };
                if (std.c.connect(self.fd, @ptrCast(&saddr), @sizeOf(std.posix.sockaddr.in6)) < 0) {
                    const err: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
                    if (err == .AGAIN or err == .INPROGRESS or err == .ALREADY) return;
                    self.state = .closed;
                    return os.connectErrorFromErrno(err);
                }
            },
        }
        self.state = .connected;
    }
}

pub fn bind(self: *AsyncSocket, host: []const u8, port: u16) !void {
    if (comptime is_unsupported) return error.Unsupported;
    self.lock();
    defer self.unlock();

    var ip_addr: std.Io.net.IpAddress = undefined;
    try dns.resolveHostName(host, port, &ip_addr);
    try ensureAddressFamily(self, ip_addr);

    switch (ip_addr) {
        .ip4 => |ip4| {
            const saddr = std.posix.sockaddr.in{
                .family = std.posix.AF.INET,
                .port = std.mem.nativeToBig(u16, port),
                .addr = @bitCast(ip4.bytes),
                .zero = @splat(0),
            };
            if (comptime builtin.os.tag == .windows) {
                if (win32_sockets.bind(self.fd, @ptrCast(&saddr), @sizeOf(std.posix.sockaddr.in)) != 0) return error.AddressInUse;
            } else {
                var opt: i32 = 1;
                _ = std.c.setsockopt(self.fd, std.posix.SOL.SOCKET, std.posix.SO.REUSEADDR, @ptrCast(&opt), @sizeOf(i32));
                if (std.c.bind(self.fd, @ptrCast(&saddr), @sizeOf(std.posix.sockaddr.in)) < 0) return error.AddressInUse;
            }
        },
        .ip6 => |ip6| {
            const saddr = std.posix.sockaddr.in6{
                .family = std.posix.AF.INET6,
                .port = std.mem.nativeToBig(u16, port),
                .flowinfo = ip6.flow,
                .addr = ip6.bytes,
                .scope_id = 0,
            };
            if (comptime builtin.os.tag == .windows) {
                if (win32_sockets.bind(self.fd, @ptrCast(&saddr), @sizeOf(std.posix.sockaddr.in6)) != 0) return error.AddressInUse;
            } else {
                var opt: i32 = 1;
                _ = std.c.setsockopt(self.fd, std.posix.SOL.SOCKET, std.posix.SO.REUSEADDR, @ptrCast(&opt), @sizeOf(i32));
                if (std.c.bind(self.fd, @ptrCast(&saddr), @sizeOf(std.posix.sockaddr.in6)) < 0) return error.AddressInUse;
            }
        },
    }
}

pub fn listen(self: *AsyncSocket, backlog: u31) !void {
    if (comptime is_unsupported) return error.Unsupported;
    self.lock();
    defer self.unlock();
    if (comptime builtin.os.tag == .windows) {
        if (win32_sockets.listen(self.fd, @intCast(backlog)) != 0) return error.Unsupported;
    } else {
        if (std.c.listen(self.fd, @intCast(backlog)) < 0) return error.Unsupported;
    }
    self.state = .listening;
}

pub fn accept(self: *AsyncSocket) !?*AsyncSocket {
    if (comptime is_unsupported) return error.Unsupported;
    self.lock();
    defer self.unlock();
    if (self.state != .listening) return error.Unsupported;

    const client_fd: std.posix.socket_t = if (comptime builtin.os.tag == .windows) blk: {
        const invalid = @as(std.posix.socket_t, @ptrFromInt(std.math.maxInt(usize)));
        const fd = win32_sockets.accept(self.fd, null, null);
        if (fd == invalid) return null;
        break :blk fd;
    } else blk: {
        var client_addr: std.posix.sockaddr = undefined;
        var client_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr);
        const raw_fd = std.c.accept(self.fd, &client_addr, &client_len);
        if (raw_fd < 0) return null;
        break :blk raw_fd;
    };

    errdefer closeSocket(client_fd);

    const client = try self.allocator.create(AsyncSocket);
    errdefer self.allocator.destroy(client);
    const r_buf = try self.allocator.alloc(u8, 4096);
    errdefer self.allocator.free(r_buf);
    const w_buf = try self.allocator.alloc(u8, 4096);
    errdefer self.allocator.free(w_buf);

    client.* = .{
        .allocator = self.allocator,
        .fd = client_fd,
        .family = self.family,
        .state = .connected,
        .sock_type = .tcp,
        .read_buf = r_buf,
        .write_buf = w_buf,
    };
    try client.setNonBlocking();
    return client;
}

pub fn finishNonBlockingConnect(self: *AsyncSocket, ok: bool) !void {
    if (!ok) {
        closeFailedConnect(self);
        return error.ConnectionRefused;
    }
    self.lock();
    self.state = .connected;
    if (comptime builtin.os.tag == .windows) {
        _ = setsockopt(self.fd, SOL_SOCKET, SO_UPDATE_CONNECT_CONTEXT, null, 0);
    }
    self.unlock();
}

fn closeFailedConnect(self: *AsyncSocket) void {
    self.lock();
    self.state = .closed;
    closeSocket(self.fd);
    self.unlock();
}

pub fn connectWithTimeout(self: *AsyncSocket, host: []const u8, port: u16, timeout_ms: u64) !void {
    if (comptime is_unsupported) return error.Unsupported;
    try connect(self, host, port);
    if (self.state == .connecting) {
        const max_polls: u64 = @max(@as(u64, 1), (timeout_ms + 4) / 5);
        var polls: u64 = 0;
        while (polls < max_polls) : (polls += 1) {
            if (comptime builtin.os.tag == .windows) {
                var wset = fd_set{ .fd_count = 1, .fd_array = undefined };
                wset.fd_array[0] = self.fd;
                var eset = fd_set{ .fd_count = 1, .fd_array = undefined };
                eset.fd_array[0] = self.fd;
                var tv = timeval{ .tv_sec = 0, .tv_usec = 5000 };
                if (select(0, null, &wset, &eset, &tv) > 0) {
                    var so_error: i32 = 0;
                    var opt_len: std.posix.socklen_t = @sizeOf(i32);
                    _ = win_getsockopt(self.fd, SOL_SOCKET, 0x1007, @ptrCast(&so_error), &opt_len);
                    if (so_error != 0) {
                        closeFailedConnect(self);
                        return os.connectErrorFromWsa(so_error);
                    }
                    return finishNonBlockingConnect(self, eset.fd_count == 0);
                }
            } else {
                var pfd = [1]std.posix.pollfd{.{ .fd = self.fd, .events = std.posix.POLL.OUT, .revents = 0 }};
                const ready = std.posix.poll(&pfd, 5) catch 0;
                if (ready > 0 and (pfd[0].revents & (std.posix.POLL.OUT | std.posix.POLL.ERR | std.posix.POLL.HUP)) != 0) {
                    var so_error: i32 = 0;
                    var opt_len: std.posix.socklen_t = @sizeOf(i32);
                    _ = std.c.getsockopt(self.fd, std.posix.SOL.SOCKET, std.posix.SO.ERROR, @ptrCast(&so_error), &opt_len);
                    if (so_error == 0) return finishNonBlockingConnect(self, true);
                    closeFailedConnect(self);
                    return os.connectErrorFromErrno(@fromBackingInt(@intCast(so_error)));
                }
            }
        }
        self.lock();
        if (self.state != .connected) {
            self.state = .closed;
            closeSocket(self.fd);
            self.unlock();
            return error.Timeout;
        }
        self.unlock();
    }
}

pub fn setSocketOption(self: *AsyncSocket, level: i32, optname: i32, optval: []const u8) !void {
    if (comptime is_unsupported) return error.Unsupported;
    self.lock();
    defer self.unlock();

    if (comptime builtin.os.tag == .windows) {
        const rc = setsockopt(self.fd, level, optname, optval.ptr, @intCast(optval.len));
        if (rc != 0) return error.Unsupported;
    } else {
        const rc = std.c.setsockopt(self.fd, level, @bitCast(optname), optval.ptr, @intCast(optval.len));
        if (rc < 0) return error.Unsupported;
    }
}

pub fn getSocketOption(self: *AsyncSocket, level: i32, optname: i32, optval: []u8) !usize {
    if (comptime is_unsupported) return error.Unsupported;
    self.lock();
    defer self.unlock();

    var optlen: std.posix.socklen_t = @intCast(optval.len);
    if (comptime builtin.os.tag == .windows) {
        const rc = win_getsockopt(self.fd, level, optname, optval.ptr, &optlen);
        if (rc != 0) return error.Unsupported;
    } else {
        const rc = std.c.getsockopt(self.fd, level, @bitCast(optname), optval.ptr, &optlen);
        if (rc < 0) return error.Unsupported;
    }
    return @intCast(optlen);
}
