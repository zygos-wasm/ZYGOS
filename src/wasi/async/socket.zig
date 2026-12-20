//! async/socket.zig - Asynchronous Non-blocking Socket Implementation
const std = @import("std");
const builtin = @import("builtin");
const os = @import("os.zig");
const dns = @import("dns.zig");
const tls_mod = @import("tls.zig");
const migration = @import("migration.zig");
const blocking_mutex = @import("../../module.zig").BlockingMutex;
const sock_ops = @import("socket_ops.zig");
const sock_io = @import("socket_io.zig");

const is_unsupported = os.is_unsupported;
const closeSocket = os.closeSocket;
const OVERLAPPED = os.OVERLAPPED;
const WSADATA = os.WSADATA;
const WSAStartup = os.WSAStartup;
const TlsConnection = tls_mod.TlsConnection;

pub const AsyncSocket = struct {
    pub const SocketState = enum { connecting, connected, listening, closing, closed };
    pub const SocketType = enum { tcp, udp };
    pub const ReadStatus = sock_io.ReadStatus;

    allocator: std.mem.Allocator,
    fd: std.posix.socket_t,
    family: u16 = 2,
    state: SocketState,
    sock_type: SocketType,
    read_buf: []u8,
    write_buf: []u8,
    overlapped: OVERLAPPED = undefined,
    read_overlapped: OVERLAPPED = std.mem.zeroes(OVERLAPPED),
    write_overlapped: OVERLAPPED = std.mem.zeroes(OVERLAPPED),
    overlapped_write_len: usize = 0,
    last_io_bytes: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    io_ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    mutex: blocking_mutex = .{},
    pending_write_bytes: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    write_watermark_high: usize = 64 * 1024,
    write_watermark_low: usize = 16 * 1024,
    backpressure_active: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    tls_conn: ?*TlsConnection = null,

    pub fn lock(self: *AsyncSocket) void {
        self.mutex.lock();
    }

    pub fn unlock(self: *AsyncSocket) void {
        self.mutex.unlock();
    }

    pub fn canWrite(self: *AsyncSocket) bool {
        return !self.backpressure_active.load(.acquire);
    }

    pub fn init(allocator: std.mem.Allocator, sock_type: SocketType) !*AsyncSocket {
        if (comptime is_unsupported) return error.Unsupported;

        if (comptime builtin.os.tag == .windows) {
            os.ensureWsaInitialized();
        }

        const self = try allocator.create(AsyncSocket);
        errdefer allocator.destroy(self);

        const fd = try sock_ops.createRawSocket(sock_type, false);
        errdefer closeSocket(fd);

        const read_buf = try allocator.alloc(u8, 4096);
        errdefer allocator.free(read_buf);
        const write_buf = try allocator.alloc(u8, 4096);
        errdefer allocator.free(write_buf);

        self.* = .{
            .allocator = allocator,
            .fd = fd,
            .family = 2,
            .state = .connecting,
            .sock_type = sock_type,
            .read_buf = read_buf,
            .write_buf = write_buf,
            .overlapped = undefined,
            .tls_conn = null,
        };
        try self.setNonBlocking();
        return self;
    }

    pub fn deinit(self: *AsyncSocket) void {
        if (comptime is_unsupported) return;
        self.close();
        if (self.tls_conn) |conn| {
            conn.deinit();
            self.allocator.destroy(conn);
        }
        self.allocator.free(self.read_buf);
        self.allocator.free(self.write_buf);
        self.allocator.destroy(self);
    }

    pub fn setNonBlocking(self: *AsyncSocket) !void {
        try sock_ops.setBlocking(self, false);
    }

    pub fn setBlocking(self: *AsyncSocket, blocking: bool) !void {
        return sock_ops.setBlocking(self, blocking);
    }

    pub fn setTimeouts(self: *AsyncSocket, ms: u32) !void {
        return sock_ops.setTimeouts(self, ms);
    }

    pub fn resolveHostName(raw_host: []const u8, port: u16, addr_out: *std.Io.net.IpAddress) !void {
        return dns.resolveHostName(raw_host, port, addr_out);
    }

    pub fn connect(self: *AsyncSocket, host: []const u8, port: u16) !void {
        return sock_ops.connect(self, host, port);
    }

    pub fn readRawStatus(self: *AsyncSocket, buf: []u8) !ReadStatus {
        return sock_io.readRawStatus(self, buf);
    }

    pub fn waitIoReady(self: *AsyncSocket, for_read: bool, timeout_ms: u32) !bool {
        return sock_io.waitIoReady(self, for_read, timeout_ms);
    }

    pub fn readRaw(self: *AsyncSocket, buf: []u8) !usize {
        return switch (try sock_io.readRawStatus(self, buf)) {
            .eof, .would_block => 0,
            .data => |n| n,
        };
    }

    pub fn writeRaw(self: *AsyncSocket, data: []const u8) !usize {
        return sock_io.writeRaw(self, data);
    }

    pub fn read(self: *AsyncSocket, buf: []u8) !usize {
        if (comptime is_unsupported) return error.Unsupported;
        self.lock();
        defer self.unlock();
        if (self.state != .connected and self.state != .connecting) return 0;

        if (self.tls_conn) |tls| {
            if (tls.active) {
                return tls.readTls(self, buf) catch |err| {
                    if (err == error.WouldBlock) return 0;
                    return err;
                };
            }
        }

        return self.readRaw(buf);
    }

    pub fn write(self: *AsyncSocket, data: []const u8) !usize {
        if (comptime is_unsupported) return error.Unsupported;
        self.lock();
        defer self.unlock();
        if (self.state != .connected) return 0;

        if (self.tls_conn) |tls| {
            if (tls.active) {
                return tls.writeTls(self, data) catch |err| {
                    if (err == error.WouldBlock) return 0;
                    return err;
                };
            }
        }

        return self.writeRaw(data);
    }

    pub fn sendTo(self: *AsyncSocket, buf: []const u8, host: []const u8, port: u16) !usize {
        return sock_io.sendTo(self, buf, host, port);
    }

    pub fn recvFrom(self: *AsyncSocket, buf: []u8) !struct { nread: usize, port: u16 } {
        return sock_io.recvFrom(self, buf);
    }

    pub fn close(self: *AsyncSocket) void {
        if (comptime is_unsupported) return;
        self.lock();
        defer self.unlock();
        if (self.state != .closed) {
            closeSocket(self.fd);
            self.state = .closed;
        }
    }

    pub fn submitOverlappedRecv(self: *AsyncSocket) !bool {
        return sock_io.submitOverlappedRecv(self);
    }

    pub fn submitOverlappedSend(self: *AsyncSocket, data: []const u8) !usize {
        return sock_io.submitOverlappedSend(self, data);
    }

    pub fn bind(self: *AsyncSocket, host: []const u8, port: u16) !void {
        return sock_ops.bind(self, host, port);
    }

    pub fn listen(self: *AsyncSocket, backlog: u31) !void {
        return sock_ops.listen(self, backlog);
    }

    pub fn accept(self: *AsyncSocket) !?*AsyncSocket {
        return sock_ops.accept(self);
    }

    pub fn connectWithTimeout(self: *AsyncSocket, host: []const u8, port: u16, timeout_ms: u64) !void {
        return sock_ops.connectWithTimeout(self, host, port, timeout_ms);
    }

    pub fn setSocketOption(self: *AsyncSocket, level: i32, optname: i32, optval: []const u8) !void {
        return sock_ops.setSocketOption(self, level, optname, optval);
    }

    pub fn getSocketOption(self: *AsyncSocket, level: i32, optname: i32, optval: []u8) !usize {
        return sock_ops.getSocketOption(self, level, optname, optval);
    }

    pub fn serializeMigration(self: *AsyncSocket, allocator: std.mem.Allocator, migration_key: [32]u8) ![]const u8 {
        return migration.serializeMigration(self, allocator, migration_key);
    }

    pub fn deserializeMigration(
        allocator: std.mem.Allocator,
        data: []const u8,
        override_fd: ?std.posix.socket_t,
        migration_key: [32]u8,
    ) !*AsyncSocket {
        return migration.deserializeMigration(allocator, data, override_fd, migration_key);
    }

    /// Wraps an already-connected OS descriptor in a new AsyncSocket
    /// that owns it. Used to give a connection rebuilt by a live
    /// migration (or adopted from another process) back to the socket
    /// layer without opening a new connection.
    pub fn wrapConnectedFd(allocator: std.mem.Allocator, fd: std.posix.socket_t, sock_type: SocketType) !*AsyncSocket {
        if (comptime is_unsupported) return error.Unsupported;
        const self = try allocator.create(AsyncSocket);
        errdefer allocator.destroy(self);
        const read_buf = try allocator.alloc(u8, 4096);
        errdefer allocator.free(read_buf);
        const write_buf = try allocator.alloc(u8, 4096);
        errdefer allocator.free(write_buf);
        self.* = .{
            .allocator = allocator,
            .fd = fd,
            .state = .connected,
            .sock_type = sock_type,
            .read_buf = read_buf,
            .write_buf = write_buf,
            .overlapped = undefined,
            .tls_conn = null,
        };
        try self.setNonBlocking();
        return self;
    }
};
