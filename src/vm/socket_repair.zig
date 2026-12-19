const std = @import("std");
const builtin = @import("builtin");
const live = @import("live_migration.zig");

/// TCP_REPAIR connection migration engine (Linux only).
///
/// A live TCP connection crosses between processes as a kernel object, not
/// as bytes: the file descriptor is passed to the destination (see
/// `migration_channel.zig`), and the destination extracts the connection
/// state from that descriptor, which refers to the same socket. No byte
/// format in the migration payloads has a home for queued TCP bytes, so
/// they are never serialized; the kernel state is read from, and written
/// back to, sockets directly.
///
/// Sequence-number semantics, derived from the kernel interface and
/// verified by execution on the bench kernel: `TCP_QUEUE_SEQ` reports the
/// TAIL of each queue (`write_seq` for the send queue, `rcv_nxt` for the
/// receive queue), and the value may only be programmed while the socket
/// is unconnected (a connected socket refuses with EPERM). The restore
/// therefore programs the HEAD of each queue (tail minus queue length)
/// before `connect`, writes the queue bytes after `connect`, and programs
/// the repair window last, once both sequence positions have reached
/// their final values (the window validation compares against them).
///
/// Entering repair mode and programming queue state require
/// CAP_NET_ADMIN; without it the calls fail and are reported as
/// `error.TcpRepairPermissionDenied`. Closing a descriptor while its
/// socket is in repair mode tears the connection down silently: the peer
/// observes neither FIN nor RST. That is how a migrated-away endpoint
/// disappears, and how a failed restore disposes of its half-built
/// socket.
///
/// Negotiated TCP options (timestamps, SACK, window scale, MSS) are not
/// restored: `TCP_REPAIR_OPTIONS` refuses with EPERM on the bench kernel,
/// so a restored connection runs with default options and an unmeasured
/// RTT. Bytes the peer had not acknowledged are recovered by ordinary
/// retransmission after the restore.
pub const TcpRepairWindow = extern struct {
    snd_wl1: u32,
    snd_wnd: u32,
    max_window: u32,
    rcv_wnd: u32,
    rcv_wup: u32,
};

pub const QueueState = struct {
    /// Tail sequence as extracted: `write_seq` (send queue) or `rcv_nxt`
    /// (receive queue). The first queued byte sits at `tail - len`.
    seq_tail: u32,
    bytes: []u8,

    pub fn headSeq(self: *const QueueState) u32 {
        return self.seq_tail -% @as(u32, @intCast(self.bytes.len));
    }

    pub fn deinit(self: *QueueState, allocator: std.mem.Allocator) void {
        allocator.free(self.bytes);
        self.bytes = &.{};
    }
};

pub const ConnectionState = struct {
    descriptor: live.SocketStateDescriptor,
    window: TcpRepairWindow,
    send_queue: QueueState,
    recv_queue: QueueState,

    pub fn deinit(self: *ConnectionState, allocator: std.mem.Allocator) void {
        self.send_queue.deinit(allocator);
        self.recv_queue.deinit(allocator);
    }
};

const AF_INET: u16 = 2;
const AF_INET6: u16 = 10;
const SOCK_STREAM: u16 = 1;
const TCP_ESTABLISHED_STATE: u32 = 1;

const IPPROTO_TCP: i32 = 6;
const SOL_SOCKET: i32 = 1;
const SO_REUSEADDR: u32 = 2;
const SO_TYPE_OPT: u32 = 3;
const TCP_NODELAY_OPT: u32 = 1;
const TCP_INFO_OPT: u32 = 11;
const TCP_REPAIR_OPT: i32 = 19;
const TCP_REPAIR_QUEUE_OPT: u32 = 20;
const TCP_QUEUE_SEQ_OPT: u32 = 21;
const TCP_REPAIR_WINDOW_OPT: u32 = 29;

const QUEUE_NO: i32 = 0;
const QUEUE_RECV: i32 = 1;
const QUEUE_SEND: i32 = 2;

const SOCK_STREAM_CLOEXEC: i32 = 1 | 0o2000000; // SOCK_STREAM | SOCK_CLOEXEC

const SIOCINQ: i32 = 0x541B;
const SIOCOUTQ: i32 = 0x5411;
const MSG_PEEK_FLAG: i32 = 0x2;
const MSG_NOSIGNAL_FLAG: i32 = 0x4000;

const SockaddrIn = extern struct {
    family: u16,
    port: u16,
    addr: u32,
    zero: [8]u8 = @splat(0),
};

const SockaddrIn6 = extern struct {
    family: u16,
    port: u16,
    flowinfo: u32,
    addr: [16]u8,
    scope_id: u32,
};

const SockaddrStorage = extern struct {
    family: u16,
    data: [126]u8 = @splat(0),
};

fn closeFd(fd: std.posix.fd_t) void {
    _ = std.c.close(fd);
}

fn requireLinux() !void {
    if (builtin.os.tag != .linux) return error.SocketRepairUnsupportedPlatform;
}

fn setSockoptInt(fd: std.posix.fd_t, level: i32, optname: u32, value: i32) !void {
    if (std.c.setsockopt(fd, level, optname, @ptrCast(&value), @sizeOf(i32)) != 0) {
        return error.TcpRepairFailed;
    }
}

fn getSockoptInt(fd: std.posix.fd_t, level: i32, optname: u32) !i32 {
    var value: i32 = 0;
    var len: std.posix.socklen_t = @sizeOf(i32);
    if (std.c.getsockopt(fd, level, optname, @ptrCast(&value), &len) != 0) {
        return error.TcpRepairFailed;
    }
    return value;
}

fn setSockoptBytes(fd: std.posix.fd_t, level: i32, optname: u32, bytes: []const u8) !void {
    if (std.c.setsockopt(fd, level, optname, bytes.ptr, @intCast(bytes.len)) != 0) {
        return error.TcpRepairFailed;
    }
}

fn getSockoptBytes(fd: std.posix.fd_t, level: i32, optname: u32, out: []u8) !void {
    var len: std.posix.socklen_t = @intCast(out.len);
    if (std.c.getsockopt(fd, level, optname, out.ptr, &len) != 0) {
        return error.TcpRepairFailed;
    }
    if (len != out.len) return error.TcpRepairFailed;
}

/// Puts the socket into TCP repair mode. Requires CAP_NET_ADMIN; a
/// refusal is reported as `error.TcpRepairPermissionDenied`.
pub fn enterRepair(fd: std.posix.fd_t) !void {
    try requireLinux();
    const repair_on: c_int = 1;
    std.posix.setsockopt(fd, std.posix.IPPROTO.TCP, @bitCast(TCP_REPAIR_OPT), std.mem.asBytes(&repair_on)) catch |err| {
        if (err == error.AccessDenied or err == error.PermissionDenied) {
            return error.TcpRepairPermissionDenied;
        }
        return error.TcpRepairFailed;
    };
}

/// Leaves TCP repair mode; the connection resumes normal operation. The
/// kernel emits a window probe when repair mode ends.
pub fn exitRepair(fd: std.posix.fd_t) !void {
    try requireLinux();
    try setSockoptInt(fd, IPPROTO_TCP, TCP_REPAIR_OPT, 0);
}

fn selectQueue(fd: std.posix.fd_t, queue: i32) !void {
    try setSockoptInt(fd, IPPROTO_TCP, TCP_REPAIR_QUEUE_OPT, queue);
}

fn getQueueSeq(fd: std.posix.fd_t) !u32 {
    const value = try getSockoptInt(fd, IPPROTO_TCP, TCP_QUEUE_SEQ_OPT);
    return @bitCast(value);
}

fn setQueueSeq(fd: std.posix.fd_t, seq: u32) !void {
    try setSockoptInt(fd, IPPROTO_TCP, TCP_QUEUE_SEQ_OPT, @bitCast(seq));
}

fn getWindow(fd: std.posix.fd_t) !TcpRepairWindow {
    var window: TcpRepairWindow = undefined;
    try getSockoptBytes(fd, IPPROTO_TCP, TCP_REPAIR_WINDOW_OPT, std.mem.asBytes(&window));
    return window;
}

fn setWindow(fd: std.posix.fd_t, window: TcpRepairWindow) !void {
    try setSockoptBytes(fd, IPPROTO_TCP, TCP_REPAIR_WINDOW_OPT, std.mem.asBytes(&window));
}

fn queueLength(fd: std.posix.fd_t, request: i32) !usize {
    var value: c_int = 0;
    const value_ptr: *c_int = &value;
    if (std.c.ioctl(fd, request, value_ptr) != 0) return error.TcpRepairFailed;
    if (value < 0) return error.TcpRepairFailed;
    return @intCast(value);
}

fn peekQueue(allocator: std.mem.Allocator, fd: std.posix.fd_t, len: usize) ![]u8 {
    const buf = try allocator.alloc(u8, len);
    errdefer allocator.free(buf);
    if (len == 0) return buf;
    // MSG_PEEK on a repair queue copies from the queue head without
    // consuming; the kernel copies the whole queue in one call.
    const n = std.c.recv(fd, buf.ptr, buf.len, MSG_PEEK_FLAG);
    if (n < 0) return error.TcpRepairFailed;
    if (n != len) return error.QueuePeekShort;
    return buf;
}

fn writeQueue(fd: std.posix.fd_t, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const n = std.c.send(fd, bytes[offset..].ptr, bytes.len - offset, MSG_NOSIGNAL_FLAG);
        if (n <= 0) return error.TcpRepairFailed;
        offset += @intCast(n);
    }
}

fn readSockaddr(fd: std.posix.fd_t, peer: bool) !SockaddrStorage {
    var storage: SockaddrStorage = .{ .family = 0 };
    var len: std.posix.socklen_t = @sizeOf(SockaddrStorage);
    const rc = if (peer)
        std.c.getpeername(fd, @ptrCast(&storage), &len)
    else
        std.c.getsockname(fd, @ptrCast(&storage), &len);
    if (rc != 0) return error.TcpRepairFailed;
    return storage;
}

fn fillAddrPort(storage: *const SockaddrStorage, addr_out: *[16]u8, port_out: *u16) !void {
    if (storage.family == AF_INET) {
        const sin: *const SockaddrIn = @ptrCast(@alignCast(storage));
        @memset(addr_out, 0);
        @memcpy(addr_out[0..4], std.mem.asBytes(&sin.addr));
        port_out.* = std.mem.bigToNative(u16, sin.port);
    } else if (storage.family == AF_INET6) {
        const sin6: *const SockaddrIn6 = @ptrCast(@alignCast(storage));
        addr_out.* = sin6.addr;
        port_out.* = std.mem.bigToNative(u16, sin6.port);
    } else {
        return error.UnsupportedAddressFamily;
    }
}

/// Describes a live socket from the kernel's own records: addresses,
/// ports, TCP state and the two socket options the restore reapplies.
/// Ports are stored in host byte order. No repair mode is involved.
pub fn describe(fd: std.posix.fd_t) !live.SocketStateDescriptor {
    try requireLinux();
    var desc = live.SocketStateDescriptor{
        .fd = fd,
        .family = 0,
        .socket_type = 0,
        .local_port = 0,
        .remote_port = 0,
        .local_addr = @splat(0),
        .remote_addr = @splat(0),
        .tcp_state = 0,
        .rx_seq_num = 0,
        .tx_seq_num = 0,
        .so_reuseaddr = false,
        .tcp_nodelay = false,
    };
    const local = try readSockaddr(fd, false);
    const remote = try readSockaddr(fd, true);
    desc.family = local.family;
    try fillAddrPort(&local, &desc.local_addr, &desc.local_port);
    try fillAddrPort(&remote, &desc.remote_addr, &desc.remote_port);

    var sock_type: std.posix.socklen_t = @sizeOf(i32);
    var type_value: i32 = 0;
    if (std.c.getsockopt(fd, SOL_SOCKET, SO_TYPE_OPT, @ptrCast(&type_value), &sock_type) != 0) {
        return error.TcpRepairFailed;
    }
    desc.socket_type = @intCast(type_value);
    desc.so_reuseaddr = (try getSockoptInt(fd, SOL_SOCKET, SO_REUSEADDR)) != 0;
    desc.tcp_nodelay = (try getSockoptInt(fd, IPPROTO_TCP, TCP_NODELAY_OPT)) != 0;

    var info: [256]u8 = @splat(0);
    var info_len: std.posix.socklen_t = info.len;
    if (std.c.getsockopt(fd, IPPROTO_TCP, TCP_INFO_OPT, &info, &info_len) != 0) {
        return error.TcpRepairFailed;
    }
    desc.tcp_state = info[0];
    return desc;
}

/// Extracts the full migratable state of an established connection: its
/// descriptor, its repair window and the exact bytes of both kernel
/// queues, read non-destructively. The socket is left in repair mode;
/// the caller either closes it (silent teardown) or calls `exitRepair`
/// to resume it. Requires CAP_NET_ADMIN.
pub fn extractState(allocator: std.mem.Allocator, fd: std.posix.fd_t) !ConnectionState {
    try requireLinux();
    var desc = try describe(fd);
    if (desc.socket_type != SOCK_STREAM) return error.UnsupportedSocketType;
    if (desc.tcp_state != TCP_ESTABLISHED_STATE) return error.UnsupportedTcpState;

    try enterRepair(fd);
    errdefer exitRepair(fd) catch {};

    const window = try getWindow(fd);

    try selectQueue(fd, QUEUE_SEND);
    const send_tail = try getQueueSeq(fd);
    const send_len = try queueLength(fd, SIOCOUTQ);
    const send_bytes = try peekQueue(allocator, fd, send_len);
    errdefer allocator.free(send_bytes);
    desc.tx_seq_num = send_tail;

    try selectQueue(fd, QUEUE_RECV);
    const recv_tail = try getQueueSeq(fd);
    const recv_len = try queueLength(fd, SIOCINQ);
    const recv_bytes = try peekQueue(allocator, fd, recv_len);
    errdefer allocator.free(recv_bytes);
    desc.rx_seq_num = recv_tail;

    try selectQueue(fd, QUEUE_NO);

    return .{
        .descriptor = desc,
        .window = window,
        .send_queue = .{ .seq_tail = send_tail, .bytes = send_bytes },
        .recv_queue = .{ .seq_tail = recv_tail, .bytes = recv_bytes },
    };
}

/// Rebuilds a connection from extracted state on a fresh socket and
/// returns it live, out of repair mode. The descriptor's addresses are
/// authoritative: the new socket binds the original local address and
/// repair-connects to the original peer, which observes no disconnect.
/// On any failure the half-built socket is closed while still in repair
/// mode, so the failure itself emits neither FIN nor RST.
pub fn restoreConnection(state: *const ConnectionState) !std.posix.fd_t {
    try requireLinux();
    const desc = state.descriptor;
    if (desc.family != AF_INET and desc.family != AF_INET6) return error.UnsupportedAddressFamily;
    if (desc.socket_type != SOCK_STREAM) return error.UnsupportedSocketType;
    if (desc.tcp_state != TCP_ESTABLISHED_STATE) return error.UnsupportedTcpState;

    const fd = std.c.socket(desc.family, SOCK_STREAM_CLOEXEC, IPPROTO_TCP);
    if (fd < 0) return error.TcpRepairFailed;
    errdefer closeFd(fd);

    if (desc.so_reuseaddr) {
        try setSockoptInt(fd, SOL_SOCKET, SO_REUSEADDR, 1);
    }
    try enterRepair(fd);

    // Bind the original local address.
    if (desc.family == AF_INET) {
        const addr = SockaddrIn{
            .family = AF_INET,
            .port = std.mem.nativeToBig(u16, desc.local_port),
            .addr = std.mem.bytesToValue(u32, desc.local_addr[0..4]),
        };
        if (std.c.bind(fd, @ptrCast(&addr), @sizeOf(SockaddrIn)) != 0) return error.TcpRepairFailed;
    } else {
        const addr = SockaddrIn6{
            .family = AF_INET6,
            .port = std.mem.nativeToBig(u16, desc.local_port),
            .flowinfo = 0,
            .addr = desc.local_addr,
            .scope_id = 0,
        };
        if (std.c.bind(fd, @ptrCast(&addr), @sizeOf(SockaddrIn6)) != 0) return error.TcpRepairFailed;
    }

    // Program the HEAD of each queue while the socket is still
    // unconnected; the kernel refuses sequence programming afterwards.
    try selectQueue(fd, QUEUE_SEND);
    try setQueueSeq(fd, state.send_queue.headSeq());
    try selectQueue(fd, QUEUE_RECV);
    try setQueueSeq(fd, state.recv_queue.headSeq());
    try selectQueue(fd, QUEUE_NO);

    // Repair-mode connect: reaches ESTABLISHED with no handshake.
    if (desc.family == AF_INET) {
        const addr = SockaddrIn{
            .family = AF_INET,
            .port = std.mem.nativeToBig(u16, desc.remote_port),
            .addr = std.mem.bytesToValue(u32, desc.remote_addr[0..4]),
        };
        if (std.c.connect(fd, @ptrCast(&addr), @sizeOf(SockaddrIn)) != 0) return error.TcpRepairFailed;
    } else {
        const addr = SockaddrIn6{
            .family = AF_INET6,
            .port = std.mem.nativeToBig(u16, desc.remote_port),
            .flowinfo = 0,
            .addr = desc.remote_addr,
            .scope_id = 0,
        };
        if (std.c.connect(fd, @ptrCast(&addr), @sizeOf(SockaddrIn6)) != 0) return error.TcpRepairFailed;
    }

    // Queue bytes are written after connect: the send queue content is
    // placed in the retransmit queue (the peer may not have acknowledged
    // it), the receive queue content becomes readable by the application.
    try selectQueue(fd, QUEUE_SEND);
    try writeQueue(fd, state.send_queue.bytes);
    try selectQueue(fd, QUEUE_RECV);
    try writeQueue(fd, state.recv_queue.bytes);
    try selectQueue(fd, QUEUE_NO);

    // The window is programmed last: its validation compares against the
    // final sequence positions, which exist only once the queues are in.
    try setWindow(fd, state.window);

    if (desc.tcp_nodelay) {
        try setSockoptInt(fd, IPPROTO_TCP, TCP_NODELAY_OPT, 1);
    }
    try exitRepair(fd);
    return fd;
}
