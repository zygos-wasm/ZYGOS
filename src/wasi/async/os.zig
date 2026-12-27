//! async/os.zig - Platform OS and Networking Primitives
const std = @import("std");
const builtin = @import("builtin");
pub const windows = std.os.windows;
pub const is_unsupported = builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding;

pub const OVERLAPPED = extern struct {
    Internal: usize,
    InternalHigh: usize,
    Offset: u32,
    OffsetHigh: u32,
    hEvent: ?*anyopaque,
};

// Win32 External Declarations for IOCP
pub extern "kernel32" fn CreateIoCompletionPort(FileHandle: windows.HANDLE, ExistingCompletionPort: ?windows.HANDLE, CompletionKey: windows.ULONG_PTR, NumberOfConcurrentThreads: windows.DWORD) callconv(.winapi) ?windows.HANDLE;
pub extern "kernel32" fn GetQueuedCompletionStatus(CompletionPort: windows.HANDLE, lpNumberOfBytesTransferred: *windows.DWORD, lpCompletionKey: *windows.ULONG_PTR, lpOverlapped: *?*OVERLAPPED, dwMilliseconds: windows.DWORD) callconv(.winapi) windows.BOOL;
pub extern "kernel32" fn PostQueuedCompletionStatus(CompletionPort: windows.HANDLE, dwNumberOfBytesTransferred: windows.DWORD, dwCompletionKey: windows.ULONG_PTR, lpOverlapped: ?*OVERLAPPED) callconv(.winapi) windows.BOOL;
pub extern "kernel32" fn GetLastError() callconv(.winapi) u32;

// Windows ws2_32 recv and send declarations
pub const WSADATA = extern struct {
    wVersion: u16,
    wHighVersion: u16,
    szDescription: [257]u8,
    szSystemStatus: [129]u8,
    iMaxSockets: u16,
    iMaxUdpDg: u16,
    lpVendorInfo: ?*anyopaque,
};
pub extern "ws2_32" fn WSAStartup(wVersionRequired: u16, lpWSAData: *WSADATA) callconv(.winapi) i32;

var wsa_state = std.atomic.Value(u8).init(0);

pub fn ensureWsaInitialized() void {
    if (comptime builtin.os.tag == .windows) {
        if (wsa_state.load(.acquire) == 2) return;
        if (wsa_state.cmpxchgStrong(0, 1, .acq_rel, .acquire) == null) {
            var wsaData: WSADATA = undefined;
            _ = WSAStartup(0x0202, &wsaData);
            wsa_state.store(2, .release);
        } else {
            while (wsa_state.load(.acquire) != 2) {
                std.atomic.spinLoopHint();
            }
        }
    }
}
pub extern "ws2_32" fn recv(s: std.posix.socket_t, buf: [*]u8, len: i32, flags: i32) callconv(.winapi) i32;
pub extern "ws2_32" fn send(s: std.posix.socket_t, buf: [*]const u8, len: i32, flags: i32) callconv(.winapi) i32;
pub extern "ws2_32" fn closesocket(s: std.posix.socket_t) callconv(.winapi) i32;
pub extern "ws2_32" fn ioctlsocket(s: std.posix.socket_t, cmd: i32, argp: *u32) callconv(.winapi) i32;
pub extern "ws2_32" fn WSAGetLastError() callconv(.winapi) i32;

pub const RecvError = error{
    ConnectionResetByPeer,
    SystemResources,
    SocketUnconnected,
    Unexpected,
};

/// Reports a failed Windows recv under the same name std.posix.read
/// gives the equivalent condition on POSIX: WSAECONNRESET is
/// ConnectionResetByPeer, WSAENOBUFS is SystemResources and WSAENOTCONN
/// is SocketUnconnected. Any other code takes the fallback
/// std.posix.read uses for an errno it does not name. Three codes
/// never reach this function because the caller resolves them first:
/// WSAEINTR is retried and WSAEWOULDBLOCK is WouldBlock, both as in
/// std.posix.read, and WSAETIMEDOUT means the receive timeout the
/// caller armed expired without data, which POSIX reports as EAGAIN.
pub fn recvErrorFromWsa(wsa_err: i32) RecvError {
    return switch (wsa_err) {
        10054 => error.ConnectionResetByPeer,
        10055 => error.SystemResources,
        10057 => error.SocketUnconnected,
        else => error.Unexpected,
    };
}

pub const SendError = error{
    AccessDenied,
    ConnectionResetByPeer,
    MessageOversize,
    SystemResources,
    SocketUnconnected,
    AddressFamilyUnsupported,
    HostUnreachable,
    NetworkUnreachable,
    NetworkDown,
    ConnectionTimedOut,
    FastOpenAlreadyInProgress,
    Unexpected,
};

/// Reports a failed Windows send or sendto under the same name the
/// standard library's send path gives the equivalent condition on
/// POSIX: WSAEACCES is AccessDenied, WSAECONNRESET is
/// ConnectionResetByPeer, WSAEMSGSIZE is MessageOversize, WSAENOBUFS is
/// SystemResources, WSAENOTCONN and WSAESHUTDOWN are SocketUnconnected,
/// WSAEAFNOSUPPORT is AddressFamilyUnsupported, WSAEHOSTUNREACH is
/// HostUnreachable, WSAENETUNREACH is NetworkUnreachable and
/// WSAENETDOWN is NetworkDown. Any other code takes the fallback the
/// send path uses for an errno it does not name. Three codes never
/// reach this function because the caller resolves them first:
/// WSAEINTR is retried and WSAEWOULDBLOCK is a send that made no
/// progress, both as in the POSIX send path, and WSAETIMEDOUT means
/// the send timeout the caller armed expired, which POSIX reports as
/// EAGAIN. The set also carries ConnectionTimedOut and
/// FastOpenAlreadyInProgress, which only the POSIX table in
/// sendErrorFromErrno produces.
pub fn sendErrorFromWsa(wsa_err: i32) SendError {
    return switch (wsa_err) {
        10013 => error.AccessDenied,
        10054 => error.ConnectionResetByPeer,
        10040 => error.MessageOversize,
        10055 => error.SystemResources,
        10057, 10058 => error.SocketUnconnected,
        10047 => error.AddressFamilyUnsupported,
        10065 => error.HostUnreachable,
        10051 => error.NetworkUnreachable,
        10050 => error.NetworkDown,
        else => error.Unexpected,
    };
}

/// Reports a failed POSIX send or sendto under the name the standard
/// library's send path gives that errno: EACCES is AccessDenied,
/// ECONNRESET is ConnectionResetByPeer, EMSGSIZE is MessageOversize,
/// ENOBUFS and ENOMEM are SystemResources, EPIPE and ENOTCONN are
/// SocketUnconnected, EAFNOSUPPORT is AddressFamilyUnsupported,
/// EHOSTUNREACH is HostUnreachable, ENETUNREACH is
/// NetworkUnreachable, ENETDOWN is NetworkDown, ETIMEDOUT is
/// ConnectionTimedOut and EALREADY is FastOpenAlreadyInProgress. Any
/// other errno takes the fallback the send path uses for an errno it
/// does not name; the errnos that path treats as caller bugs take the
/// fallback too. One errno never reaches this function because the
/// caller resolves it first: EAGAIN is a send that made no progress.
/// EINTR also takes the fallback here: the standard send path
/// retries an interrupted call, but these call sites issue a single
/// send, so an interrupted call surfaces under the fallback name
/// instead of being retried.
pub fn sendErrorFromErrno(err: std.posix.E) SendError {
    return switch (err) {
        .ACCES => error.AccessDenied,
        .CONNRESET => error.ConnectionResetByPeer,
        .MSGSIZE => error.MessageOversize,
        .NOBUFS, .NOMEM => error.SystemResources,
        .PIPE, .NOTCONN => error.SocketUnconnected,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .HOSTUNREACH => error.HostUnreachable,
        .NETUNREACH => error.NetworkUnreachable,
        .NETDOWN => error.NetworkDown,
        .TIMEDOUT => error.ConnectionTimedOut,
        .ALREADY => error.FastOpenAlreadyInProgress,
        else => error.Unexpected,
    };
}

pub const RecvFromError = error{
    ConnectionResetByPeer,
    SystemResources,
    SocketUnconnected,
    MessageOversize,
    NetworkDown,
    ConnectionTimedOut,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
    Unexpected,
};

/// Reports a failed Windows recvfrom under the same name the standard
/// library's datagram receive path gives the equivalent condition on
/// POSIX: WSAECONNRESET is ConnectionResetByPeer, WSAENOBUFS is
/// SystemResources, WSAENOTCONN and WSAESHUTDOWN are SocketUnconnected,
/// WSAEMSGSIZE is MessageOversize and WSAENETDOWN is NetworkDown. The
/// datagram receive needs its own mapping rather than the stream
/// receive's recvErrorFromWsa: a datagram that does not fit the buffer
/// fails with WSAEMSGSIZE where a stream read would truncate, so that
/// code has a name here that it does not have there. Any other code
/// takes the fallback the receive path uses for an errno it does not
/// name. Three codes never reach this function because the caller
/// resolves them first: WSAEINTR is retried and WSAEWOULDBLOCK is a
/// receive that produced no data, both as in the POSIX receive path,
/// and WSAETIMEDOUT means the receive timeout the caller armed expired
/// without data, which POSIX reports as EAGAIN. The set also carries
/// ConnectionTimedOut, ProcessFdQuotaExceeded and
/// SystemFdQuotaExceeded, which only the POSIX table in
/// recvFromErrorFromErrno produces.
pub fn recvFromErrorFromWsa(wsa_err: i32) RecvFromError {
    return switch (wsa_err) {
        10054 => error.ConnectionResetByPeer,
        10055 => error.SystemResources,
        10057, 10058 => error.SocketUnconnected,
        10040 => error.MessageOversize,
        10050 => error.NetworkDown,
        else => error.Unexpected,
    };
}

/// Reports a failed POSIX recvfrom under the name the standard
/// library's datagram receive path gives that errno: ECONNRESET is
/// ConnectionResetByPeer, ENOBUFS and ENOMEM are SystemResources,
/// ENOTCONN and EPIPE are SocketUnconnected, EMSGSIZE is
/// MessageOversize, ENETDOWN is NetworkDown, ETIMEDOUT is
/// ConnectionTimedOut, EMFILE is ProcessFdQuotaExceeded and ENFILE
/// is SystemFdQuotaExceeded. Any other errno takes the fallback that
/// path uses for an errno it does not name; the errnos that path
/// treats as caller bugs take the fallback too. One errno never
/// reaches this function because the caller resolves it first:
/// EAGAIN is a receive that produced no data. EINTR also takes the
/// fallback here, for the same reason as in sendErrorFromErrno.
pub fn recvFromErrorFromErrno(err: std.posix.E) RecvFromError {
    return switch (err) {
        .CONNRESET => error.ConnectionResetByPeer,
        .NOBUFS, .NOMEM => error.SystemResources,
        .NOTCONN, .PIPE => error.SocketUnconnected,
        .MSGSIZE => error.MessageOversize,
        .NETDOWN => error.NetworkDown,
        .TIMEDOUT => error.ConnectionTimedOut,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        else => error.Unexpected,
    };
}

pub const ConnectError = error{
    AccessDenied,
    AddressUnavailable,
    AddressFamilyUnsupported,
    ConnectionPending,
    ConnectionRefused,
    ConnectionResetByPeer,
    HostUnreachable,
    NetworkDown,
    NetworkUnreachable,
    Timeout,
    Unexpected,
};

/// Reports a failed POSIX connect under the name the standard
/// library's connect path gives that errno: EACCES is AccessDenied,
/// EADDRNOTAVAIL is AddressUnavailable, EAFNOSUPPORT is
/// AddressFamilyUnsupported, ECONNREFUSED is ConnectionRefused,
/// ECONNRESET is ConnectionResetByPeer, EHOSTUNREACH is
/// HostUnreachable, ENETDOWN is NetworkDown, ENETUNREACH is
/// NetworkUnreachable and ETIMEDOUT is Timeout. Any other errno
/// takes the fallback that path uses for an errno it does not name;
/// the errnos that path treats as caller bugs take the fallback too.
/// Three errnos never reach this function because the caller resolves
/// them first: EAGAIN, EINPROGRESS and EALREADY all report a
/// connection attempt still in progress. EINTR also takes the
/// fallback here, for the same reason as in sendErrorFromErrno.
pub fn connectErrorFromErrno(err: std.posix.E) ConnectError {
    return switch (err) {
        .ACCES => error.AccessDenied,
        .ADDRNOTAVAIL => error.AddressUnavailable,
        .AFNOSUPPORT => error.AddressFamilyUnsupported,
        .CONNREFUSED => error.ConnectionRefused,
        .CONNRESET => error.ConnectionResetByPeer,
        .HOSTUNREACH => error.HostUnreachable,
        .NETDOWN => error.NetworkDown,
        .NETUNREACH => error.NetworkUnreachable,
        .TIMEDOUT => error.Timeout,
        else => error.Unexpected,
    };
}

/// Reports a failed Windows ConnectEx under the same name
/// connectErrorFromErrno gives the equivalent POSIX condition:
/// WSAEACCES is AccessDenied, WSAEADDRNOTAVAIL is
/// AddressUnavailable, WSAEAFNOSUPPORT is AddressFamilyUnsupported,
/// WSAEALREADY is ConnectionPending, WSAECONNREFUSED is
/// ConnectionRefused, WSAECONNRESET is ConnectionResetByPeer,
/// WSAEHOSTUNREACH is HostUnreachable, WSAENETDOWN is NetworkDown,
/// WSAENETUNREACH is NetworkUnreachable and WSAETIMEDOUT is Timeout.
/// Any other code takes the same fallback as the POSIX table. One
/// code never reaches this function because the caller resolves it
/// first: WSA_IO_PENDING is a connection attempt in flight, which
/// the caller reports as success. WSAEALREADY is named here rather
/// than resolved by the caller because the ConnectEx caller does not
/// poll for completion the way the POSIX caller does.
pub fn connectErrorFromWsa(wsa_err: i32) ConnectError {
    return switch (wsa_err) {
        10013 => error.AccessDenied,
        10049 => error.AddressUnavailable,
        10047 => error.AddressFamilyUnsupported,
        10037 => error.ConnectionPending,
        10061 => error.ConnectionRefused,
        10054 => error.ConnectionResetByPeer,
        10065 => error.HostUnreachable,
        10050 => error.NetworkDown,
        10051 => error.NetworkUnreachable,
        10060 => error.Timeout,
        else => error.Unexpected,
    };
}

// ConnectEx / WSAIoctl definitions
pub const GUID = extern struct {
    Data1: u32,
    Data2: u16,
    Data3: u16,
    Data4: [8]u8,
};
pub const SIO_GET_EXTENSION_FUNCTION_POINTER: u32 = 0xC8000006;
pub const WSAID_CONNECTEX = GUID{
    .Data1 = 0x25a207b9,
    .Data2 = 0xddf3,
    .Data3 = 0x4660,
    .Data4 = [_]u8{ 0x8e, 0xe9, 0x76, 0xe5, 0x8c, 0x74, 0x06, 0x3e },
};
pub const LPFN_CONNECTEX = *const fn (
    s: std.posix.socket_t,
    name: *const anyopaque,
    namelen: i32,
    lpSendBuffer: ?*const anyopaque,
    dwSendDataLength: u32,
    lpdwBytesSent: *u32,
    lpOverlapped: *OVERLAPPED,
) callconv(.winapi) windows.BOOL;

pub extern "ws2_32" fn WSAIoctl(
    s: std.posix.socket_t,
    dwIoControlCode: u32,
    lpInBuffer: ?*const anyopaque,
    cbInBuffer: u32,
    lpOutBuffer: ?*anyopaque,
    cbOutBuffer: u32,
    lpcbBytesReturned: *u32,
    lpOverlapped: ?*anyopaque,
    lpCompletionRoutine: ?*anyopaque,
) callconv(.winapi) i32;

pub const WSABUF = extern struct {
    len: u32,
    buf: [*]u8,
};

pub extern "ws2_32" fn WSARecv(
    s: std.posix.socket_t,
    lpBuffers: [*]WSABUF,
    dwBufferCount: u32,
    lpNumberOfBytesRecvd: ?*u32,
    lpFlags: *u32,
    lpOverlapped: ?*OVERLAPPED,
    lpCompletionRoutine: ?*anyopaque,
) callconv(.winapi) i32;

pub extern "ws2_32" fn WSASend(
    s: std.posix.socket_t,
    lpBuffers: [*]const WSABUF,
    dwBufferCount: u32,
    lpNumberOfBytesSent: ?*u32,
    dwFlags: u32,
    lpOverlapped: ?*OVERLAPPED,
    lpCompletionRoutine: ?*anyopaque,
) callconv(.winapi) i32;

pub const win32_sockets = struct {
    pub extern "ws2_32" fn bind(
        s: std.posix.socket_t,
        name: *const anyopaque,
        namelen: i32,
    ) callconv(.winapi) i32;
    pub extern "ws2_32" fn listen(
        s: std.posix.socket_t,
        backlog: i32,
    ) callconv(.winapi) i32;
    pub extern "ws2_32" fn accept(
        s: std.posix.socket_t,
        addr: ?*anyopaque,
        addrlen: ?*i32,
    ) callconv(.winapi) std.posix.socket_t;
    pub extern "ws2_32" fn getsockname(
        s: std.posix.socket_t,
        name: *anyopaque,
        namelen: *i32,
    ) callconv(.winapi) i32;
};

pub extern "ws2_32" fn setsockopt(
    s: std.posix.socket_t,
    level: i32,
    optname: i32,
    optval: ?[*]const u8,
    optlen: i32,
) callconv(.winapi) i32;

pub extern "ws2_32" fn WSAGetOverlappedResult(
    s: std.posix.socket_t,
    lpOverlapped: *OVERLAPPED,
    lpcbTransfer: *u32,
    fWait: windows.BOOL,
    lpdwFlags: *u32,
) callconv(.winapi) windows.BOOL;

pub extern "ws2_32" fn WSASocketW(
    af: i32,
    @"type": i32,
    protocol: i32,
    lpProtocolInfo: ?*anyopaque,
    g: u32,
    dwFlags: u32,
) callconv(.winapi) std.posix.socket_t;
pub const WSA_FLAG_OVERLAPPED = 0x01;

pub const SOL_SOCKET: i32 = 0xFFFF;
pub const SO_UPDATE_CONNECT_CONTEXT: i32 = 0x7010;

pub const FIONBIO: i32 = -2147195266;

pub const timeval = extern struct {
    tv_sec: i32,
    tv_usec: i32,
};
pub const fd_set = extern struct {
    fd_count: u32,
    fd_array: [64]std.posix.socket_t,
};
pub const WSAPOLLFD = extern struct {
    fd: std.posix.socket_t,
    events: i16,
    revents: i16,
};
pub const WIN_POLLERR: i16 = 0x0001;
pub const WIN_POLLHUP: i16 = 0x0002;
pub const WIN_POLLNVAL: i16 = 0x0004;
pub const WIN_POLLWRNORM: i16 = 0x0010;
pub const WIN_POLLRDNORM: i16 = 0x0100;
pub extern "ws2_32" fn WSAPoll(
    fdArray: [*]WSAPOLLFD,
    fds: u32,
    timeout: i32,
) callconv(.winapi) i32;
pub extern "ws2_32" fn select(
    nfds: i32,
    readfds: ?*fd_set,
    writefds: ?*fd_set,
    exceptfds: ?*fd_set,
    timeout: ?*const timeval,
) callconv(.winapi) i32;

// Windows ws2_32 DNS Resolve declarations
pub const addrinfo_win = extern struct {
    ai_flags: i32,
    ai_family: i32,
    ai_socktype: i32,
    ai_protocol: i32,
    ai_addrlen: usize,
    ai_canonname: ?[*]const u8,
    ai_addr: ?*sockaddr_win,
    ai_next: ?*addrinfo_win,
};

pub const sockaddr_win = extern struct {
    sa_family: u16,
    sa_data: [14]u8,
};

pub const sockaddr_in_win = extern struct {
    sin_family: u16,
    sin_port: u16,
    sin_addr: extern struct { S_un: extern struct { S_addr: u32 } },
    sin_zero: [8]u8,
};

pub const sockaddr_in6_win = extern struct {
    sin6_family: u16,
    sin6_port: u16,
    sin6_flowinfo: u32,
    sin6_addr: extern struct { u: extern struct { Byte: [16]u8 } },
    sin6_scope_id: u32,
};

pub extern "ws2_32" fn getaddrinfo(
    nodename: ?[*]const u8,
    servname: ?[*]const u8,
    hints: ?*const addrinfo_win,
    res: *?*addrinfo_win,
) callconv(.winapi) i32;

pub extern "ws2_32" fn freeaddrinfo(res: ?*addrinfo_win) callconv(.winapi) void;

// Portable POSIX DNS Resolve declarations
pub const sockaddr_posix = extern struct {
    family: if (builtin.os.tag.isDarwin() or builtin.os.tag == .freebsd or builtin.os.tag == .openbsd or builtin.os.tag == .netbsd) u8 else u16,
    data: if (builtin.os.tag.isDarwin() or builtin.os.tag == .freebsd or builtin.os.tag == .openbsd or builtin.os.tag == .netbsd) [15]u8 else [14]u8,
};

pub const addrinfo_posix = if (builtin.os.tag.isDarwin() or builtin.os.tag == .freebsd or builtin.os.tag == .openbsd or builtin.os.tag == .netbsd) extern struct {
    flags: i32,
    family: i32,
    socktype: i32,
    protocol: i32,
    addrlen: std.posix.socklen_t,
    canonname: ?[*]const u8,
    addr: ?*std.posix.sockaddr,
    next: ?*addrinfo_posix,
} else extern struct {
    flags: i32,
    family: i32,
    socktype: i32,
    protocol: i32,
    addrlen: std.posix.socklen_t,
    addr: ?*std.posix.sockaddr,
    canonname: ?[*]const u8,
    next: ?*addrinfo_posix,
};

pub const c_net = struct {
    pub extern "c" fn getaddrinfo(
        node: ?[*]const u8,
        service: ?[*]const u8,
        hints: ?*const addrinfo_posix,
        res: *?*addrinfo_posix,
    ) callconv(.c) i32;

    pub extern "c" fn freeaddrinfo(res: ?*addrinfo_posix) callconv(.c) void;
};

pub fn closeSocket(fd: std.posix.socket_t) void {
    if (comptime builtin.os.tag == .windows) {
        _ = closesocket(fd);
    } else {
        const c = struct {
            pub extern "c" fn close(fd: std.posix.socket_t) c_int;
        };
        _ = c.close(fd);
    }
}

pub fn getRandomBytes(buffer: []u8) void {
    if (comptime builtin.os.tag == .windows) {
        const advapi = struct {
            extern "advapi32" fn SystemFunction036(buf: [*]u8, len: u32) callconv(.winapi) u8;
        };
        var off: usize = 0;
        var all_ok = true;
        while (off < buffer.len) {
            const chunk: u32 = @intCast(@min(buffer.len - off, std.math.maxInt(u32)));
            if (advapi.SystemFunction036(buffer[off..].ptr, chunk) == 0) {
                all_ok = false;
                break;
            }
            off += chunk;
        }
        if (all_ok) return;
        std.Io.Threaded.global_single_threaded.io().random(buffer);
    } else {
        std.Io.Threaded.global_single_threaded.io().random(buffer);
    }
}
