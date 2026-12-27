const std = @import("std");
const builtin = @import("builtin");
const os = @import("os.zig");
const dns = @import("dns.zig");
const sock_mod = @import("socket.zig");
const ops = @import("socket_ops.zig");

const AsyncSocket = sock_mod.AsyncSocket;
const is_unsupported = os.is_unsupported;
const OVERLAPPED = os.OVERLAPPED;
const WSABUF = os.WSABUF;
const recv = os.recv;
const send = os.send;
const WSARecv = os.WSARecv;
const WSASend = os.WSASend;
const WSAGetLastError = os.WSAGetLastError;
const timeval = os.timeval;
const fd_set = os.fd_set;
const select = os.select;

pub const ReadStatus = union(enum) {
    eof,
    would_block,
    data: usize,
};

pub fn readRawStatus(self: *AsyncSocket, buf: []u8) !ReadStatus {
    if (buf.len == 0) return .{ .data = 0 };
    if (comptime builtin.os.tag == .windows) {
        const chunk_len: i32 = @intCast(@min(buf.len, std.math.maxInt(i32)));
        while (true) {
            const rc = recv(self.fd, buf.ptr, chunk_len, 0);
            if (rc == 0) return .eof;
            if (rc < 0) {
                const err = WSAGetLastError();
                // WSAEINTR: std.posix.read retries an interrupted call
                // instead of surfacing it, so the recv is issued again.
                if (err == 10004) continue;
                // WSAEWOULDBLOCK, and WSAETIMEDOUT when the receive
                // timeout armed through SO_RCVTIMEO expires, both mean
                // the wait produced no data. POSIX reports that
                // condition as EAGAIN, which std.posix.read maps to
                // WouldBlock.
                if (err == 10035 or err == 10060) return .would_block;
                return os.recvErrorFromWsa(err);
            }
            return .{ .data = @intCast(rc) };
        }
    } else {
        const n = std.posix.read(self.fd, buf) catch |err| {
            if (err == error.WouldBlock) return .would_block;
            return err;
        };
        if (n == 0) return .eof;
        return .{ .data = n };
    }
}

fn posixSendFlags() c_uint {
    return if (@hasDecl(std.posix.MSG, "NOSIGNAL")) @intCast(std.posix.MSG.NOSIGNAL) else 0;
}

pub fn waitIoReady(self: *AsyncSocket, for_read: bool, timeout_ms: u32) !bool {
    if (comptime is_unsupported) return error.Unsupported;
    if (comptime builtin.os.tag == .windows) {
        var fds = fd_set{ .fd_count = 1, .fd_array = undefined };
        fds.fd_array[0] = self.fd;
        var tv = timeval{
            .tv_sec = @intCast(timeout_ms / 1000),
            .tv_usec = @intCast((timeout_ms % 1000) * 1000),
        };
        const rc = if (for_read)
            select(0, &fds, null, null, &tv)
        else
            select(0, null, &fds, null, &tv);
        return rc > 0;
    } else {
        var pfd = [1]std.posix.pollfd{.{
            .fd = self.fd,
            .events = if (for_read) std.posix.POLL.IN else std.posix.POLL.OUT,
            .revents = 0,
        }};
        const ready = std.posix.poll(&pfd, @intCast(timeout_ms)) catch return false;
        return ready > 0;
    }
}

pub fn writeRaw(self: *AsyncSocket, data: []const u8) !usize {
    const pending = self.pending_write_bytes.load(.acquire);
    if (pending >= self.write_watermark_high or data.len > self.write_watermark_high - pending) {
        self.backpressure_active.store(true, .release);
        return error.BackpressureExceeded;
    }

    if (data.len == 0) return 0;

    var written: usize = 0;
    if (comptime builtin.os.tag == .windows) {
        const chunk_len: i32 = @intCast(@min(data.len, std.math.maxInt(i32)));
        while (true) {
            const rc = send(self.fd, data.ptr, chunk_len, 0);
            if (rc < 0) {
                const err = WSAGetLastError();
                // WSAEINTR: the POSIX send path retries an interrupted
                // call instead of surfacing it, so the send is issued
                // again.
                if (err == 10004) continue;
                // WSAEWOULDBLOCK, and WSAETIMEDOUT when the send
                // timeout armed through SO_SNDTIMEO expires, both mean
                // the send made no progress. POSIX reports that
                // condition as EAGAIN.
                if (err == 10035 or err == 10060) return 0;
                return os.sendErrorFromWsa(err);
            }
            written = @intCast(rc);
            break;
        }
    } else {
        const rc = std.c.send(self.fd, data.ptr, data.len, posixSendFlags());
        if (rc < 0) {
            const err: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
            if (err == .AGAIN) return 0;
            return os.sendErrorFromErrno(err);
        }
        written = @intCast(rc);
    }

    return written;
}

pub fn sendTo(self: *AsyncSocket, buf: []const u8, host: []const u8, port: u16) !usize {
    if (comptime is_unsupported) return error.Unsupported;

    self.lock();
    defer self.unlock();

    var ip_addr: std.Io.net.IpAddress = undefined;
    try dns.resolveHostName(host, port, &ip_addr);
    try ops.ensureAddressFamily(self, ip_addr);

    var written: isize = -1;
    switch (ip_addr) {
        .ip4 => |ip4| {
            const saddr = std.posix.sockaddr.in{
                .family = std.posix.AF.INET,
                .port = std.mem.nativeToBig(u16, port),
                .addr = @bitCast(ip4.bytes),
                .zero = @splat(0),
            };
            if (comptime builtin.os.tag == .windows) {
                const WSASendTo = struct {
                    extern "ws2_32" fn sendto(s: std.posix.socket_t, buf: [*]const u8, len: i32, flags: i32, to: ?*const anyopaque, tolen: i32) callconv(.winapi) i32;
                }.sendto;
                const chunk_len: i32 = @intCast(@min(buf.len, std.math.maxInt(i32)));
                while (true) {
                    const rc = WSASendTo(self.fd, buf.ptr, chunk_len, 0, &saddr, @sizeOf(std.posix.sockaddr.in));
                    if (rc < 0) {
                        const err = WSAGetLastError();
                        // WSAEINTR is retried, and WSAEWOULDBLOCK and
                        // WSAETIMEDOUT mean the send made no progress,
                        // as in writeRaw.
                        if (err == 10004) continue;
                        if (err == 10035 or err == 10060) return 0;
                        return os.sendErrorFromWsa(err);
                    }
                    written = rc;
                    break;
                }
            } else {
                const rc = std.c.sendto(self.fd, buf.ptr, buf.len, posixSendFlags(), @ptrCast(&saddr), @sizeOf(std.posix.sockaddr.in));
                if (rc < 0) {
                    const err: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
                    if (err == .AGAIN) return 0;
                    return os.sendErrorFromErrno(err);
                }
                written = @intCast(rc);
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
                const WSASendTo = struct {
                    extern "ws2_32" fn sendto(s: std.posix.socket_t, buf: [*]const u8, len: i32, flags: i32, to: ?*const anyopaque, tolen: i32) callconv(.winapi) i32;
                }.sendto;
                const chunk_len: i32 = @intCast(@min(buf.len, std.math.maxInt(i32)));
                while (true) {
                    const rc = WSASendTo(self.fd, buf.ptr, chunk_len, 0, &saddr, @sizeOf(std.posix.sockaddr.in6));
                    if (rc < 0) {
                        const err = WSAGetLastError();
                        // WSAEINTR is retried, and WSAEWOULDBLOCK and
                        // WSAETIMEDOUT mean the send made no progress,
                        // as in writeRaw.
                        if (err == 10004) continue;
                        if (err == 10035 or err == 10060) return 0;
                        return os.sendErrorFromWsa(err);
                    }
                    written = rc;
                    break;
                }
            } else {
                const rc = std.c.sendto(self.fd, buf.ptr, buf.len, posixSendFlags(), @ptrCast(&saddr), @sizeOf(std.posix.sockaddr.in6));
                if (rc < 0) {
                    const err: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
                    if (err == .AGAIN) return 0;
                    return os.sendErrorFromErrno(err);
                }
                written = @intCast(rc);
            }
        },
    }
    return @intCast(written);
}

pub fn recvFrom(self: *AsyncSocket, buf: []u8) !struct { nread: usize, port: u16 } {
    if (comptime is_unsupported) return error.Unsupported;

    self.lock();
    defer self.unlock();

    const SockAddrStorage = extern struct {
        family: u16,
        port_be: u16,
        rest: [124]u8,
    };
    var saddr: SockAddrStorage = undefined;
    var saddr_len: std.posix.socklen_t = @sizeOf(SockAddrStorage);
    var read_bytes: isize = -1;

    if (comptime builtin.os.tag == .windows) {
        const WSARecvFrom = struct {
            extern "ws2_32" fn recvfrom(s: std.posix.socket_t, buf: [*]u8, len: i32, flags: i32, from: ?*anyopaque, fromlen: ?*std.posix.socklen_t) callconv(.winapi) i32;
        }.recvfrom;
        const chunk_len: i32 = @intCast(@min(buf.len, std.math.maxInt(i32)));
        while (true) {
            const rc = WSARecvFrom(self.fd, buf.ptr, chunk_len, 0, &saddr, &saddr_len);
            if (rc < 0) {
                const err = WSAGetLastError();
                // WSAEINTR: the POSIX receive path retries an
                // interrupted call instead of surfacing it, so the
                // receive is issued again.
                if (err == 10004) continue;
                // WSAEWOULDBLOCK, and WSAETIMEDOUT when the receive
                // timeout armed through SO_RCVTIMEO expires, both mean
                // no datagram arrived. POSIX reports that condition as
                // EAGAIN.
                if (err == 10035 or err == 10060) return .{ .nread = 0, .port = 0 };
                return os.recvFromErrorFromWsa(err);
            }
            read_bytes = rc;
            break;
        }
    } else {
        const rc = std.c.recvfrom(self.fd, buf.ptr, buf.len, 0, @ptrCast(&saddr), &saddr_len);
        if (rc < 0) {
            const err: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
            if (err == .AGAIN) return .{ .nread = 0, .port = 0 };
            return os.recvFromErrorFromErrno(err);
        }
        read_bytes = @intCast(rc);
    }

    const peer_port: u16 = if (saddr_len >= 4) std.mem.bigToNative(u16, saddr.port_be) else 0;
    return .{
        .nread = @intCast(read_bytes),
        .port = peer_port,
    };
}

pub fn submitOverlappedRecv(self: *AsyncSocket) !bool {
    if (comptime is_unsupported) return error.Unsupported;
    self.lock();
    defer self.unlock();
    if (self.state != .connected) return false;
    if (comptime builtin.os.tag == .windows) {
        self.read_overlapped = std.mem.zeroes(OVERLAPPED);
        const recv_len: u32 = @intCast(@min(self.read_buf.len, std.math.maxInt(u32)));
        var wsa_buf = [1]WSABUF{.{ .len = recv_len, .buf = self.read_buf.ptr }};
        var bytes_recvd: u32 = 0;
        var flags: u32 = 0;
        const rc = WSARecv(self.fd, &wsa_buf, 1, &bytes_recvd, &flags, &self.read_overlapped, null);
        if (rc == 0) {
            self.last_io_bytes.store(bytes_recvd, .release);
            self.io_ready.store(true, .release);
            return true;
        }
        const err = WSAGetLastError();
        // WSA_IO_PENDING: the receive is in flight, which this submit
        // reports as success. Any other failure is a receive failure
        // and takes the stream receive's mapping.
        if (err == 997) return true;
        return os.recvErrorFromWsa(err);
    } else {
        self.io_ready.store(true, .release);
        return true;
    }
}

pub fn submitOverlappedSend(self: *AsyncSocket, data: []const u8) !usize {
    if (comptime is_unsupported) return error.Unsupported;
    self.lock();
    defer self.unlock();
    if (self.state != .connected) return 0;
    const copy_len = @min(data.len, self.write_buf.len);
    @memcpy(self.write_buf[0..copy_len], data[0..copy_len]);
    if (comptime builtin.os.tag == .windows) {
        self.write_overlapped = std.mem.zeroes(OVERLAPPED);
        const wsa_buf = [1]WSABUF{.{ .len = @intCast(copy_len), .buf = self.write_buf.ptr }};
        var bytes_sent: u32 = 0;
        const rc = WSASend(self.fd, &wsa_buf, 1, &bytes_sent, 0, &self.write_overlapped, null);
        if (rc == 0) return copy_len;
        const err = WSAGetLastError();
        // WSA_IO_PENDING: the send is in flight and its length is
        // booked below. Any other failure is a send failure and takes
        // the send mapping.
        if (err == 997) {
            self.overlapped_write_len = copy_len;
            const prev = self.pending_write_bytes.fetchAdd(copy_len, .release);
            if (prev + copy_len >= self.write_watermark_high) {
                self.backpressure_active.store(true, .release);
            }
            return copy_len;
        }
        return os.sendErrorFromWsa(err);
    } else {
        return writeRaw(self, self.write_buf[0..copy_len]);
    }
}
