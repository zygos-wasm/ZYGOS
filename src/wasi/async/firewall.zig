//! async/firewall.zig - Network Firewall and Connection Pool
const std = @import("std");
const builtin = @import("builtin");
const os = @import("os.zig");
const is_unsupported = os.is_unsupported;
const closeSocket = os.closeSocket;
const BlockingMutex = @import("../../module.zig").BlockingMutex;

pub const WasiNetError = error{
    ConnectionRefused,
    HostNotFound,
    Timeout,
    AccessDenied,
    TooManyConnections,
    Unsupported,
    OutOfMemory,
    BackpressureExceeded,
    Socks5AuthFailed,
    Socks5ConnectFailed,
    TlsHandshakeFailed,
    AddressInUse,
};

pub const NetworkConfig = struct {
    allowed_hosts: []const []const u8 = &.{},
    allowed_ports: []const u16 = &.{},
    max_connections: u32 = 100,
    connect_timeout_ms: u64 = 5000,

    pub fn isAllowed(self: NetworkConfig, host: []const u8, port: u16) bool {
        if (self.allowed_hosts.len == 0 and self.allowed_ports.len == 0) return true;

        var host_allowed = (self.allowed_hosts.len == 0);
        if (!host_allowed) {
            for (self.allowed_hosts) |h| {
                if (std.mem.eql(u8, h, host)) {
                    host_allowed = true;
                    break;
                }
            }
        }

        var port_allowed = (self.allowed_ports.len == 0);
        if (!port_allowed) {
            for (self.allowed_ports) |p| {
                if (p == port) {
                    port_allowed = true;
                    break;
                }
            }
        }

        return host_allowed and port_allowed;
    }
};

pub const Firewall = struct {
    allocator: std.mem.Allocator,
    deny_list: std.StringHashMap(void),
    allow_list: std.StringHashMap(void),
    config: NetworkConfig,
    proxy_host: ?[]const u8 = null,
    proxy_port: u16 = 0,
    proxy_type: ProxyType = .none,
    mutex: BlockingMutex = .{},

    pub const ProxyType = enum { none, http, socks5 };

    pub fn init(allocator: std.mem.Allocator, config: NetworkConfig) !Firewall {
        return Firewall{
            .allocator = allocator,
            .deny_list = std.StringHashMap(void).init(allocator),
            .allow_list = std.StringHashMap(void).init(allocator),
            .config = config,
            .proxy_host = null,
            .proxy_port = 0,
            .proxy_type = .none,
            .mutex = .{},
        };
    }

    pub fn deinit(self: *Firewall) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        var deny_it = self.deny_list.keyIterator();
        while (deny_it.next()) |k| self.allocator.free(k.*);
        self.deny_list.deinit();

        var allow_it = self.allow_list.keyIterator();
        while (allow_it.next()) |k| self.allocator.free(k.*);
        self.allow_list.deinit();

        if (self.proxy_host) |host| {
            self.allocator.free(host);
        }
    }

    pub fn configureProxy(self: *Firewall, host: []const u8, port: u16) !void {
        return self.configureProxyWithType(host, port, .http);
    }

    pub fn configureProxyWithType(self: *Firewall, host: []const u8, port: u16, proxy_type: ProxyType) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const new_host: ?[]const u8 = if (host.len > 0) try self.allocator.dupe(u8, host) else null;
        if (self.proxy_host) |h| {
            self.allocator.free(h);
        }
        if (new_host) |nh| {
            self.proxy_host = nh;
            self.proxy_type = proxy_type;
        } else {
            self.proxy_host = null;
            self.proxy_type = .none;
        }
        self.proxy_port = port;
    }

    pub fn addDenyRule(self: *Firewall, host: []const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.deny_list.contains(host)) return;
        const h = try self.allocator.dupe(u8, host);
        errdefer self.allocator.free(h);
        try self.deny_list.put(h, {});
    }

    pub fn addAllowRule(self: *Firewall, host: []const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.allow_list.contains(host)) return;
        const h = try self.allocator.dupe(u8, host);
        errdefer self.allocator.free(h);
        try self.allow_list.put(h, {});
    }

    pub fn checkConnection(self: *Firewall, host: []const u8, port: u16) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.deny_list.contains(host)) return error.AccessDenied;
        if (self.allow_list.count() > 0 and !self.allow_list.contains(host)) return error.AccessDenied;
        if (!self.config.isAllowed(host, port)) return error.AccessDenied;
    }

    pub const ProxySnapshot = struct {
        proxy_type: ProxyType,
        host: ?[]u8,
        port: u16,
    };

    pub fn snapshotProxy(self: *Firewall, allocator: std.mem.Allocator) !ProxySnapshot {
        self.mutex.lock();
        defer self.mutex.unlock();

        const host_copy: ?[]u8 = if (self.proxy_host) |h| try allocator.dupe(u8, h) else null;
        return .{
            .proxy_type = self.proxy_type,
            .host = host_copy,
            .port = self.proxy_port,
        };
    }
};

pub const ConnectionPool = struct {
    pub const Connection = struct {
        fd: std.posix.socket_t,
        host: []u8,
        port: u16,
        state: enum { idle, active, closed },
    };

    allocator: std.mem.Allocator,
    connections: []Connection,
    max_size: u32,
    mutex: BlockingMutex = .{},

    fn lock(self: *ConnectionPool) void {
        self.mutex.lock();
    }

    fn unlock(self: *ConnectionPool) void {
        self.mutex.unlock();
    }

    pub fn init(allocator: std.mem.Allocator, max: u32) !ConnectionPool {
        if (comptime is_unsupported) return error.Unsupported;
        const connections = try allocator.alloc(Connection, max);
        for (connections) |*c| {
            c.* = .{
                .fd = undefined,
                .host = &.{},
                .port = 0,
                .state = .closed,
            };
        }
        return ConnectionPool{
            .allocator = allocator,
            .connections = connections,
            .max_size = max,
        };
    }

    pub fn deinit(self: *ConnectionPool) void {
        if (comptime is_unsupported) return;
        self.lock();
        defer self.unlock();
        self.closeAllInternal();
        self.allocator.free(self.connections);
    }

    pub fn acquire(self: *ConnectionPool) !*Connection {
        if (comptime is_unsupported) return error.Unsupported;
        self.lock();
        defer self.unlock();

        for (self.connections) |*c| {
            if (c.state == .idle) {
                c.state = .active;
                return c;
            }
        }
        for (self.connections) |*c| {
            if (c.state == .closed) {
                c.state = .active;
                return c;
            }
        }
        return error.TooManyConnections;
    }

    pub fn release(self: *ConnectionPool, conn: *Connection) void {
        if (comptime is_unsupported) return;
        self.lock();
        defer self.unlock();
        if (conn.state == .active) {
            conn.state = .idle;
        }
    }

    fn closeAllInternal(self: *ConnectionPool) void {
        for (self.connections) |*c| {
            if (c.state != .closed) {
                closeSocket(c.fd);
                self.allocator.free(c.host);
                c.* = .{
                    .fd = undefined,
                    .host = &.{},
                    .port = 0,
                    .state = .closed,
                };
            }
        }
    }

    pub fn closeAll(self: *ConnectionPool) void {
        if (comptime is_unsupported) return;
        self.lock();
        defer self.unlock();
        self.closeAllInternal();
    }
};
