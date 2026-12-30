//! gdb/transport.zig - GDB Remote Serial Protocol (RSP) Low-Level Network Transport and Socket Abstraction
const std = @import("std");
const builtin = @import("builtin");

pub const SocketHandle = usize;
pub const INVALID_HANDLE: SocketHandle = std.math.maxInt(usize);

const FdSet = extern struct {
    fd_count: u32,
    fd_array: [64]usize,
};

const TimeVal = extern struct {
    tv_sec: i32,
    tv_usec: i32,
};

const PollFd = extern struct {
    fd: std.posix.socket_t,
    events: i16,
    revents: i16,
};

const winsock = struct {
    extern "ws2_32" fn WSAStartup(wVersionRequired: u16, lpWSAData: *anyopaque) callconv(.winapi) i32;
    extern "ws2_32" fn socket(af: i32, tp: i32, proto: i32) callconv(.winapi) usize;
    extern "ws2_32" fn bind(s: usize, addr: *const anyopaque, addrlen: i32) callconv(.winapi) i32;
    extern "ws2_32" fn listen(s: usize, backlog: i32) callconv(.winapi) i32;
    extern "ws2_32" fn accept(s: usize, addr: ?*anyopaque, addrlen: ?*i32) callconv(.winapi) usize;
    extern "ws2_32" fn connect(s: usize, addr: *const anyopaque, addrlen: i32) callconv(.winapi) i32;
    extern "ws2_32" fn send(s: usize, buf: [*]const u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn recv(s: usize, buf: [*]u8, len: i32, flags: i32) callconv(.winapi) i32;
    extern "ws2_32" fn shutdown(s: usize, how: i32) callconv(.winapi) i32;
    extern "ws2_32" fn closesocket(s: usize) callconv(.winapi) i32;
    extern "ws2_32" fn setsockopt(s: usize, level: i32, optname: i32, optval: [*]const u8, optlen: i32) callconv(.winapi) i32;
    extern "ws2_32" fn getsockname(s: usize, addr: *anyopaque, addrlen: *i32) callconv(.winapi) i32;
    extern "ws2_32" fn select(nfds: i32, readfds: ?*FdSet, writefds: ?*anyopaque, exceptfds: ?*anyopaque, timeout: ?*const TimeVal) callconv(.winapi) i32;
};

var wsa_initialized = std.atomic.Value(bool).init(false);
var wsa_mutex = std.atomic.Mutex.unlocked;

pub fn ensureWsaStarted() !void {
    if (comptime builtin.os.tag != .windows) return;
    if (wsa_initialized.load(.acquire)) return;
    while (!wsa_mutex.tryLock()) {
        std.Thread.yield() catch {};
    }
    defer wsa_mutex.unlock();
    if (wsa_initialized.load(.acquire)) return;
    var wsa_data: [512]u8 = undefined;
    if (winsock.WSAStartup(0x0202, &wsa_data) != 0) return error.SocketError;
    wsa_initialized.store(true, .release);
}

pub fn netSocket() !SocketHandle {
    if (comptime builtin.os.tag == .freestanding or builtin.os.tag == .wasi) {
        return error.SocketError;
    } else if (comptime builtin.os.tag == .windows) {
        try ensureWsaStarted();
        const s = winsock.socket(2, 1, 6);
        if (s == INVALID_HANDLE) return error.SocketError;
        return s;
    } else {
        const s = std.posix.system.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, std.posix.IPPROTO.TCP);
        if (comptime @typeInfo(@TypeOf(s)).int.signedness == .unsigned) {
            if (std.os.linux.errno(s) != .SUCCESS) return error.SocketError;
            return @intCast(s);
        } else {
            if (s < 0) return error.SocketError;
            return @intCast(s);
        }
    }
}

pub fn netClose(fd: SocketHandle) void {
    if (fd == INVALID_HANDLE) return;
    if (comptime builtin.os.tag == .freestanding or builtin.os.tag == .wasi) {
        return;
    } else if (comptime builtin.os.tag == .windows) {
        _ = winsock.closesocket(fd);
    } else {
        const c = struct {
            pub extern "c" fn close(fd: std.posix.socket_t) c_int;
        };
        _ = c.close(@intCast(fd));
    }
}

pub fn netShutdown(fd: SocketHandle) void {
    if (fd == INVALID_HANDLE) return;
    if (comptime builtin.os.tag == .freestanding or builtin.os.tag == .wasi) {
        return;
    } else if (comptime builtin.os.tag == .windows) {
        _ = winsock.shutdown(fd, 2);
    } else {
        const c = struct {
            pub extern "c" fn shutdown(sockfd: std.posix.socket_t, how: c_int) c_int;
        };
        _ = c.shutdown(@intCast(fd), 2);
    }
}

pub fn netBind(fd: SocketHandle, port: u16) !void {
    if (comptime builtin.os.tag == .freestanding or builtin.os.tag == .wasi) {
        return error.BindError;
    } else if (comptime builtin.os.tag == .windows) {
        const opt: i32 = 1;
        _ = winsock.setsockopt(fd, 0xffff, 4, @ptrCast(&opt), 4);
        var addr: WinSockAddr = .{
            .family = 2,
            .port = std.mem.nativeToBig(u16, port),
            .addr = 0x0100007f,
            .zero = @splat(0),
        };
        if (winsock.bind(fd, &addr, @sizeOf(WinSockAddr)) != 0) return error.BindError;
        if (winsock.listen(fd, 8) != 0) return error.ListenError;
    } else {
        const opt: i32 = 1;
        const fd_i32: i32 = @intCast(fd);
        try std.posix.setsockopt(fd_i32, std.posix.SOL.SOCKET, std.posix.SO.REUSEADDR, std.mem.asBytes(&opt));
        var addr = std.posix.sockaddr.in{
            .family = std.posix.AF.INET,
            .port = std.mem.nativeToBig(u16, port),
            .addr = 0x0100007f,
            .zero = @splat(0),
        };
        const c = struct {
            pub extern "c" fn bind(sockfd: std.posix.socket_t, addr: ?*const anyopaque, addrlen: std.posix.socklen_t) c_int;
            pub extern "c" fn listen(sockfd: std.posix.socket_t, backlog: c_int) c_int;
        };
        if (c.bind(fd_i32, @ptrCast(&addr), @sizeOf(@TypeOf(addr))) < 0) return error.BindError;
        if (c.listen(fd_i32, 8) < 0) return error.ListenError;
    }
}

pub fn netGetSockPort(fd: SocketHandle) u16 {
    if (comptime builtin.os.tag == .freestanding or builtin.os.tag == .wasi) {
        return 0;
    } else if (comptime builtin.os.tag == .windows) {
        var addr: WinSockAddr = undefined;
        var len: i32 = @sizeOf(WinSockAddr);
        if (winsock.getsockname(fd, @ptrCast(&addr), &len) == 0) {
            return std.mem.bigToNative(u16, addr.port);
        }
    } else {
        var addr: std.posix.sockaddr.in = undefined;
        var len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr.in);
        const c = struct {
            pub extern "c" fn getsockname(sockfd: std.posix.socket_t, addr: ?*anyopaque, addrlen: *std.posix.socklen_t) c_int;
        };
        if (c.getsockname(@intCast(fd), @ptrCast(&addr), &len) == 0) {
            return std.mem.bigToNative(u16, addr.port);
        }
    }
    return 0;
}

pub fn netPollReadable(fd: SocketHandle, timeout_ms: i32) !bool {
    if (fd == INVALID_HANDLE) return error.SocketError;
    if (comptime builtin.os.tag == .freestanding or builtin.os.tag == .wasi) {
        return false;
    } else if (comptime builtin.os.tag == .windows) {
        var read_fds: FdSet = .{
            .fd_count = 1,
            .fd_array = @splat(0),
        };
        read_fds.fd_array[0] = fd;
        const tv: TimeVal = .{
            .tv_sec = @divTrunc(timeout_ms, 1000),
            .tv_usec = @rem(timeout_ms, 1000) * 1000,
        };
        const res = winsock.select(0, &read_fds, null, null, &tv);
        if (res < 0) return error.SocketError;
        return res > 0;
    } else {
        const c = struct {
            pub extern "c" fn poll(fds: [*]PollFd, nfds: c_ulong, timeout: c_int) c_int;
        };
        var pfd = [_]PollFd{.{
            .fd = @intCast(fd),
            .events = 0x0001, // POLLIN
            .revents = 0,
        }};
        const res = c.poll(&pfd, 1, timeout_ms);
        if (res < 0) return error.SocketError;
        return res > 0;
    }
}

pub fn netAccept(fd: SocketHandle) !SocketHandle {
    if (comptime builtin.os.tag == .freestanding or builtin.os.tag == .wasi) {
        return error.AcceptError;
    } else if (comptime builtin.os.tag == .windows) {
        try ensureWsaStarted();
        const client = winsock.accept(fd, null, null);
        if (client == INVALID_HANDLE) return error.AcceptError;
        return client;
    } else {
        var cli_addr: std.posix.sockaddr = undefined;
        var cli_len: std.posix.socklen_t = @sizeOf(std.posix.sockaddr);
        const c = struct {
            pub extern "c" fn accept(sockfd: std.posix.socket_t, addr: ?*anyopaque, addrlen: ?*std.posix.socklen_t) std.posix.socket_t;
        };
        const s = c.accept(@intCast(fd), &cli_addr, &cli_len);
        if (s == -1) return error.AcceptError;
        return @intCast(s);
    }
}

pub fn netConnect127(fd: SocketHandle, port: u16) void {
    if (comptime builtin.os.tag == .freestanding or builtin.os.tag == .wasi) {
        return;
    } else if (comptime builtin.os.tag == .windows) {
        var addr: WinSockAddr = .{
            .family = 2,
            .port = std.mem.nativeToBig(u16, port),
            .addr = 0x0100007f,
            .zero = @splat(0),
        };
        _ = winsock.connect(fd, &addr, @sizeOf(WinSockAddr));
    } else {
        var addr = std.posix.sockaddr.in{
            .family = std.posix.AF.INET,
            .port = std.mem.nativeToBig(u16, port),
            .addr = 0x0100007f,
            .zero = @splat(0),
        };
        const c = struct {
            pub extern "c" fn connect(sockfd: std.posix.socket_t, addr: ?*const anyopaque, addrlen: std.posix.socklen_t) c_int;
        };
        _ = c.connect(@intCast(fd), @ptrCast(&addr), @sizeOf(@TypeOf(addr)));
    }
}

pub fn netSendAll(fd: SocketHandle, data: []const u8) !void {
    if (comptime builtin.os.tag == .freestanding or builtin.os.tag == .wasi) {
        return error.SendError;
    } else if (comptime builtin.os.tag == .windows) {
        var sent: usize = 0;
        while (sent < data.len) {
            const chunk_len: i32 = @intCast(@min(data.len - sent, @as(usize, std.math.maxInt(i32))));
            const n = winsock.send(fd, data.ptr + sent, chunk_len, 0);
            if (n <= 0) return error.SendError;
            sent += @intCast(n);
        }
    } else {
        var sent: usize = 0;
        const c = struct {
            pub extern "c" fn send(sockfd: std.posix.socket_t, buf: [*]const u8, len: usize, flags: c_int) isize;
        };
        while (sent < data.len) {
            const n = c.send(@intCast(fd), data.ptr + sent, data.len - sent, 0);
            if (n <= 0) return error.SendError;
            sent += @intCast(n);
        }
    }
}

pub fn netRecvByte(fd: SocketHandle) !u8 {
    var b: [1]u8 = undefined;
    if (comptime builtin.os.tag == .freestanding or builtin.os.tag == .wasi) {
        return error.ConnectionClosed;
    } else if (comptime builtin.os.tag == .windows) {
        const n = winsock.recv(fd, &b, 1, 0);
        if (n <= 0) return error.ConnectionClosed;
    } else {
        const c = struct {
            pub extern "c" fn recv(sockfd: std.posix.socket_t, buf: [*]u8, len: usize, flags: c_int) isize;
        };
        const n = c.recv(@intCast(fd), &b, 1, 0);
        if (n <= 0) return error.ConnectionClosed;
    }
    return b[0];
}

const WinSockAddr = extern struct {
    family: u16,
    port: u16,
    addr: u32,
    zero: [8]u8,
};
