//! preview2/sockets.zig - WASI Preview 2 Sockets & Network Host Functions
const std = @import("std");
const builtin = @import("builtin");
const vm = @import("../../vm.zig");
const types = @import("../../types.zig");
const async_net = @import("../async.zig");
const preview2_types = @import("types.zig");
const DestructorFn = preview2_types.DestructorFn;
const ResourceTable = preview2_types.ResourceTable;
const IpAddressList = preview2_types.IpAddressList;
const onDnsResolve = preview2_types.onDnsResolve;
const ipAddressListDestructor = preview2_types.ipAddressListDestructor;
const lockShared = preview2_types.lockShared;
const unlockShared = preview2_types.unlockShared;
const Value = types.Value;
const WasmError = @import("../../errors.zig").WasmError;
const preview2 = @import("../preview2.zig");
const Preview2Context = preview2.Preview2Context;
const readGuestMemory = Preview2Context.readGuestMemory;
const writeGuestMemory = Preview2Context.writeGuestMemory;
const readGuestString = Preview2Context.readGuestString;

pub const HttpIncomingResponse = struct {
    status: usize,
    body: []const u8,
    read_pos: usize = 0,
    allocator: std.mem.Allocator,

    pub fn read(self: *HttpIncomingResponse, dest: []u8) usize {
        if (self.read_pos >= self.body.len) return 0;
        const available = self.body.len - self.read_pos;
        const to_copy = @min(available, dest.len);
        @memcpy(dest[0..to_copy], self.body[self.read_pos .. self.read_pos + to_copy]);
        self.read_pos += to_copy;
        return to_copy;
    }

    pub fn deinit(self: *HttpIncomingResponse) void {
        self.allocator.free(self.body);
        self.allocator.destroy(self);
    }
};

pub fn httpIncomingResponseDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    _ = allocator;
    const resp = @as(*HttpIncomingResponse, @ptrCast(@alignCast(ptr)));
    resp.deinit();
}

pub const SocketResource = struct {
    socket: *async_net.AsyncSocket,
    event_loop: *async_net.EventLoop,
    is_outbound: bool,
    registered_in_loop: bool,
    tenant_quota: ?*@import("../../vm/tenant_quota.zig").TenantQuota = null,
};

pub fn socketDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const res = @as(*SocketResource, @ptrCast(@alignCast(ptr)));
    if (res.registered_in_loop) {
        res.event_loop.unregister(res.socket);
    }
    res.socket.deinit();
    if (res.is_outbound) {
        _ = @import("../../oci/shim.zig").active_connections.fetchSub(1, .release);
    }
    if (res.tenant_quota) |tq| {
        tq.releaseSocket();
    }
    allocator.destroy(res);
}

fn pushSocketResource(
    self: *Preview2Context,
    socket: *async_net.AsyncSocket,
    is_outbound: bool,
    registered_in_loop: bool,
) !i32 {
    if (!self.reserveSocketQuota()) {
        return error.SocketQuotaExceeded;
    }
    errdefer if (self.tenant_quota) |tq| tq.releaseSocket();

    const res = try self.allocator.create(SocketResource);
    errdefer self.allocator.destroy(res);
    res.* = .{
        .socket = socket,
        .event_loop = self.event_loop,
        .is_outbound = is_outbound,
        .registered_in_loop = registered_in_loop,
        .tenant_quota = self.tenant_quota,
    };
    return try self.resources.pushTyped(SocketResource, res, socketDestructor);
}

fn readGuestBounds(store: *vm.Store, ptr_i32: i32, len_i32: i32) ?struct { mem: *vm.MemoryInstance, addr: usize, len: usize } {
    if (store.mems.items.len == 0 or ptr_i32 < 0 or len_i32 < 0) return null;
    const mem = &store.mems.items[0];
    const addr: usize = @intCast(ptr_i32);
    const len: usize = @intCast(len_i32);
    if (addr > mem.data.len or len > mem.data.len - addr) return null;
    return .{ .mem = mem, .addr = addr, .len = len };
}

pub fn sockConnectHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));

    const host_ptr = args[0].i32;
    const port_i32 = args[1].i32;
    if (port_i32 < 0 or port_i32 > std.math.maxInt(u16)) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    const port: u16 = @intCast(port_i32);

    if (host_ptr <= 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    var host_buf: [256]u8 = undefined;
    const host = readGuestString(store, host_ptr, &host_buf) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    if (host.len == 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }

    if (!self.socket_caps.allow_tcp) return error.AccessDenied;
    if (self.capability_guard) |guard| {
        guard.authorizeEndpoint(host, port) catch return error.AccessDenied;
    }
    self.firewall.checkConnection(host, port) catch |err| {
        if (err == error.AccessDenied) return error.AccessDenied;
        results[0] = .{ .i32 = -1 };
        return;
    };

    const use_socks5 = self.firewall.proxy_type == .socks5 and self.firewall.proxy_host != null;
    const connect_host = if (use_socks5) self.firewall.proxy_host.? else host;
    const connect_port: u16 = if (use_socks5) self.firewall.proxy_port else port;

    const handle = connectSocketInternal(self, host, connect_host, connect_port, use_socks5) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = handle };
}

fn connectSocketInternal(self: *Preview2Context, host: []const u8, connect_host: []const u8, connect_port: u16, use_socks5: bool) !i32 {
    // A connection adopted by live migration is claimed here: a
    // connect to its recorded peer returns it instead of a new one.
    // Policy checks already ran in the caller, so adoption never
    // bypasses them.
    if (!use_socks5) {
        if (@import("socket_migration.zig").takeAdoptedSocket(self, host, connect_port)) |adopted| {
            errdefer adopted.deinit();
            try self.event_loop.register(adopted);
            errdefer self.event_loop.unregister(adopted);
            const adopted_handle = try pushSocketResource(self, adopted, true, true);
            _ = @import("../../oci/shim.zig").active_connections.fetchAdd(1, .release);
            return adopted_handle;
        }
    }
    const socket = try async_net.AsyncSocket.init(self.allocator, .tcp);
    errdefer socket.deinit();

    try self.event_loop.register(socket);
    errdefer self.event_loop.unregister(socket);

    const timeout = self.firewall.config.connect_timeout_ms;
    try socket.connectWithTimeout(connect_host, connect_port, timeout);

    if (use_socks5 and socket.state == .connected) {
        try async_net.Socks5.handshake(socket.fd, host, connect_port);
    }

    if (socket.state == .connected) {
        if (self.event_loop.tls_ctx) |*tls| {
            if (connect_port == 443 or tls.active) {
                const conn = try tls.wrapConnection(self.allocator, host, socket);
                socket.tls_conn = conn;
            }
        }
    }

    const handle = try pushSocketResource(self, socket, true, true);
    _ = @import("../../oci/shim.zig").active_connections.fetchAdd(1, .release);
    return handle;
}

pub fn sockReadHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const handle = args[0].i32;
    const buf_ptr = args[1].i32;
    const buf_len = args[2].i32;

    const entry = self.resources.getWithDtor(handle) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };

    const bounds = readGuestBounds(store, buf_ptr, buf_len) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    bounds.mem.shared_state.rwlock.lockShared();
    defer bounds.mem.shared_state.rwlock.unlockShared();

    const guest_buf = bounds.mem.data[bounds.addr..][0..bounds.len];

    if (ResourceTable.isType(entry.type_tag, HttpIncomingResponse)) {
        const http_resp = @as(*HttpIncomingResponse, @ptrCast(@alignCast(entry.ptr)));
        const read_bytes = http_resp.read(guest_buf);
        const res_len = std.math.cast(i32, read_bytes) orelse {
            results[0] = .{ .i32 = -1 };
            return;
        };
        results[0] = .{ .i32 = res_len };
        return;
    }

    if (!ResourceTable.isType(entry.type_tag, SocketResource)) {
        results[0] = .{ .i32 = -1 };
        return;
    }

    const res = @as(*SocketResource, @ptrCast(@alignCast(entry.ptr)));
    const read_bytes = res.socket.read(guest_buf) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };

    const res_len = std.math.cast(i32, read_bytes) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = res_len };
}

pub fn sockWriteHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const handle = args[0].i32;
    const data_ptr = args[1].i32;
    const data_len = args[2].i32;

    const res = self.resources.getTyped(handle, SocketResource) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };

    const bounds = readGuestBounds(store, data_ptr, data_len) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    bounds.mem.shared_state.rwlock.lockShared();
    defer bounds.mem.shared_state.rwlock.unlockShared();

    const guest_data = bounds.mem.data[bounds.addr..][0..bounds.len];
    const written_bytes = res.socket.write(guest_data) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const res_len = std.math.cast(i32, written_bytes) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = res_len };
}

pub fn sockCloseHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const handle = args[0].i32;

    self.resources.remove(handle);
    results[0] = .{ .i32 = 0 };
}

pub fn sockSetSockOptHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const handle = args[0].i32;
    const level = args[1].i32;
    const optname = args[2].i32;
    const optval_ptr = args[3].i32;
    const optval_len = args[4].i32;

    const res = self.resources.getTyped(handle, SocketResource) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };

    const bounds = readGuestBounds(store, optval_ptr, optval_len) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    bounds.mem.shared_state.rwlock.lockShared();
    defer bounds.mem.shared_state.rwlock.unlockShared();

    const optval = bounds.mem.data[bounds.addr..][0..bounds.len];
    res.socket.setSocketOption(level, optname, optval) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = 0 };
}

pub fn sockGetSockOptHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const handle = args[0].i32;
    const level = args[1].i32;
    const optname = args[2].i32;
    const optval_ptr = args[3].i32;
    const optval_len = args[4].i32;

    const res = self.resources.getTyped(handle, SocketResource) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    if (optval_len < 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    var optval_out: [4]u8 = @splat(0);
    const out_len = res.socket.getSocketOption(level, optname, &optval_out) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    if (store.mems.items.len > 0 and optval_ptr >= 0) {
        const write_len = @min(@as(usize, @intCast(optval_len)), @min(out_len, optval_out.len));
        const mem = &store.mems.items[0];
        mem.shared_state.rwlock.lockShared();
        defer mem.shared_state.rwlock.unlockShared();
        const uaddr: usize = @intCast(optval_ptr);
        if (uaddr <= mem.data.len and mem.data.len - uaddr >= write_len) {
            @memcpy(mem.data[uaddr..][0..write_len], optval_out[0..write_len]);
        } else {
            results[0] = .{ .i32 = -1 };
            return;
        }
    }
    results[0] = .{ .i32 = 0 };
}

pub fn httpHandleHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const req_ptr = args[0].i32;

    if (req_ptr <= 0 or store.mems.items.len == 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }

    // Strict ABI request descriptor:
    // struct { url_ptr: u32, body_out_ptr: u32, body_out_cap: u32, bytes_written_ptr: u32 }
    var req_hdr: [16]u8 = undefined;
    readGuestMemory(store, req_ptr, 16, &req_hdr) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const url_ptr = std.mem.readInt(u32, req_hdr[0..4], .little);
    const body_out_ptr = std.mem.readInt(u32, req_hdr[4..8], .little);
    const body_out_cap = std.mem.readInt(u32, req_hdr[8..12], .little);
    const bytes_written_ptr = std.mem.readInt(u32, req_hdr[12..16], .little);

    const url_ptr_i32 = std.math.cast(i32, url_ptr) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    if (url_ptr_i32 <= 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }

    var url_buf: [512]u8 = undefined;
    const url = readGuestString(store, url_ptr_i32, &url_buf) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    if (url.len == 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }

    {
        const mem = &store.mems.items[0];
        mem.shared_state.rwlock.lockShared();
        defer mem.shared_state.rwlock.unlockShared();
        if (body_out_cap > 0) {
            if (body_out_ptr == 0 or body_out_ptr > mem.data.len or body_out_cap > mem.data.len - body_out_ptr) {
                results[0] = .{ .i32 = -1 };
                return;
            }
        }
        if (bytes_written_ptr > 0) {
            if (bytes_written_ptr > mem.data.len or mem.data.len - bytes_written_ptr < 4) {
                results[0] = .{ .i32 = -1 };
                return;
            }
        }
    }

    // Real async HTTP call using the event loop with dynamic URL
    const response = self.event_loop.fetchHttp(url, self.firewall) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };

    // Construct persistent HttpIncomingResponse resource keeping response.body alive
    const resp_obj = self.allocator.create(HttpIncomingResponse) catch {
        self.allocator.free(response.body);
        results[0] = .{ .i32 = -1 };
        return;
    };
    resp_obj.* = .{
        .status = response.status,
        .body = response.body,
        .read_pos = 0,
        .allocator = self.allocator,
    };

    const handle = self.resources.pushTyped(HttpIncomingResponse, resp_obj, httpIncomingResponseDestructor) catch {
        resp_obj.deinit();
        results[0] = .{ .i32 = -1 };
        return;
    };

    if (body_out_ptr > 0 and body_out_cap > 0) {
        const mem = &store.mems.items[0];
        mem.shared_state.rwlock.lockShared();
        defer mem.shared_state.rwlock.unlockShared();
        const out_addr: usize = @intCast(body_out_ptr);
        const out_cap: usize = @intCast(body_out_cap);
        if (out_addr <= mem.data.len and out_cap <= mem.data.len - out_addr) {
            const to_copy = @min(out_cap, resp_obj.body.len);
            @memcpy(mem.data[out_addr..][0..to_copy], resp_obj.body[0..to_copy]);
            if (bytes_written_ptr > 0) {
                const bw_addr: usize = @intCast(bytes_written_ptr);
                if (bw_addr <= mem.data.len and mem.data.len - bw_addr >= 4) {
                    std.mem.writeInt(u32, mem.data[bw_addr..][0..4], @intCast(to_copy), .little);
                }
            }
        }
    }

    // Return the response handle. Guest streams body chunks via sockReadHostFn(handle, buf, len).
    results[0] = .{ .i32 = handle };
}

pub fn httpIncomingHandleHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const req_handle = args[0].i32;
    const outparam_handle = if (args.len > 1) args[1].i32 else 0;

    if (self.incoming_handler) |handler| {
        const rc = handler.handle(req_handle, outparam_handle) catch 500;
        results[0] = .{ .i32 = rc };
    } else {
        // No incoming-handler export is registered for this context: answer 501 Not Implemented.
        results[0] = .{ .i32 = 501 };
    }
}

pub fn udpConnectHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const host_ptr = args[0].i32;
    const port_i32 = args[1].i32;
    if (port_i32 < 0 or port_i32 > std.math.maxInt(u16)) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    const port: u16 = @intCast(port_i32);

    if (host_ptr <= 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    var host_buf: [256]u8 = undefined;
    const host = readGuestString(store, host_ptr, &host_buf) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    if (host.len == 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }

    if (!self.socket_caps.allow_udp) return error.AccessDenied;
    self.firewall.checkConnection(host, port) catch return error.AccessDenied;
    const socket = async_net.AsyncSocket.init(self.allocator, .udp) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    errdefer socket.deinit();
    socket.connect(host, port) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const handle = pushSocketResource(self, socket, false, false) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = handle };
}

pub fn udpSendToHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const handle = args[0].i32;
    const buf_ptr = args[1].i32;
    const buf_len = args[2].i32;
    const res = self.resources.getTyped(handle, SocketResource) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const bounds = readGuestBounds(store, buf_ptr, buf_len) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    bounds.mem.shared_state.rwlock.lockShared();
    defer bounds.mem.shared_state.rwlock.unlockShared();
    const sent = res.socket.write(bounds.mem.data[bounds.addr..][0..bounds.len]) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const res_len = std.math.cast(i32, sent) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = res_len };
}

pub fn udpRecvFromHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const handle = args[0].i32;
    const buf_ptr = args[1].i32;
    const buf_len = args[2].i32;

    const res = self.resources.getTyped(handle, SocketResource) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const bounds = readGuestBounds(store, buf_ptr, buf_len) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    bounds.mem.shared_state.rwlock.lockShared();
    defer bounds.mem.shared_state.rwlock.unlockShared();
    const received = res.socket.read(bounds.mem.data[bounds.addr..][0..bounds.len]) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const res_len = std.math.cast(i32, received) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = res_len };
}

pub fn dnsResolveHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const host_ptr = args[0].i32;
    const host_len = args[1].i32;
    if (host_ptr <= 0 or host_len < 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    var host_buf: [256]u8 = undefined;
    const host: []const u8 = if (host_len > 0) blk: {
        const len_usize: usize = @intCast(host_len);
        if (len_usize > host_buf.len) {
            results[0] = .{ .i32 = -1 };
            return;
        }
        readGuestMemory(store, host_ptr, len_usize, host_buf[0..len_usize]) catch {
            results[0] = .{ .i32 = -1 };
            return;
        };
        break :blk host_buf[0..len_usize];
    } else blk: {
        break :blk readGuestString(store, host_ptr, &host_buf) catch {
            results[0] = .{ .i32 = -1 };
            return;
        };
    };
    if (host.len == 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    const shared = self.allocator.create(IpAddressList.Shared) catch return error.OutOfMemory;
    shared.* = .{ .allocator = self.allocator };
    const list = self.allocator.create(IpAddressList) catch {
        self.allocator.destroy(shared);
        return error.OutOfMemory;
    };
    list.* = .{ .allocator = self.allocator, .shared = shared };
    var ip_addr: std.Io.net.IpAddress = undefined;
    if (async_net.AsyncSocket.resolveHostName(host, 80, &ip_addr)) {
        onDnsResolve(self.allocator, ip_addr, null, shared);
    } else |err| {
        onDnsResolve(self.allocator, null, err, shared);
    }
    const handle = self.resources.pushTyped(IpAddressList, list, ipAddressListDestructor) catch {
        ipAddressListDestructor(self.allocator, list);
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = handle };
}

pub fn dnsResolveNextHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const handle = args[0].i32;
    const addr_buf_ptr = args[1].i32;
    const list = self.resources.getTyped(handle, IpAddressList) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    lockShared(list.shared);
    defer unlockShared(list.shared);
    if (!list.shared.completed or list.index >= list.shared.addresses.items.len) {
        results[0] = .{ .i32 = 0 };
        return;
    }
    const ip_addr = list.shared.addresses.items[list.index];
    const ip_bytes: []const u8 = switch (ip_addr) {
        .ip4 => |v4| &v4.bytes,
        .ip6 => |v6| &v6.bytes,
    };
    if (addr_buf_ptr < 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    if (store.mems.items.len > 0 and addr_buf_ptr > 0) {
        const mem = &store.mems.items[0];
        mem.shared_state.rwlock.lockShared();
        defer mem.shared_state.rwlock.unlockShared();
        const uaddr: usize = @intCast(addr_buf_ptr);
        if (uaddr > mem.data.len or mem.data.len - uaddr < ip_bytes.len) {
            results[0] = .{ .i32 = -1 };
            return;
        }
        @memcpy(mem.data[uaddr..][0..ip_bytes.len], ip_bytes);
    } else if (addr_buf_ptr > 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    list.index += 1;
    results[0] = .{ .i32 = 1 };
}

pub fn configureClientCertHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const cert_ptr = args[0].i32;
    const key_ptr = args[1].i32;
    var cert_buf: [512]u8 = undefined;
    var key_buf: [512]u8 = undefined;
    const cert = readGuestString(store, cert_ptr, &cert_buf) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const key = readGuestString(store, key_ptr, &key_buf) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const new_cert = self.allocator.dupe(u8, cert) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const new_key = self.allocator.dupe(u8, key) catch {
        self.allocator.free(new_cert);
        results[0] = .{ .i32 = -1 };
        return;
    };
    if (self.client_cert_path) |old| self.allocator.free(old);
    if (self.client_key_path) |old| self.allocator.free(old);
    self.client_cert_path = new_cert;
    self.client_key_path = new_key;
    results[0] = .{ .i32 = 0 };
}

pub fn sockListenHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const host_ptr = args[0].i32;
    const port_i32 = args[1].i32;
    const backlog = args[2].i32;
    if (port_i32 < 0 or port_i32 > std.math.maxInt(u16)) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    const port: u16 = @intCast(port_i32);
    if (host_ptr <= 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    var host_buf: [256]u8 = undefined;
    const host = readGuestString(store, host_ptr, &host_buf) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    if (host.len == 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    if (!self.socket_caps.allow_listen) return error.AccessDenied;
    self.firewall.checkConnection(host, port) catch return error.AccessDenied;
    const socket = async_net.AsyncSocket.init(self.allocator, .tcp) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    errdefer socket.deinit();
    socket.bind(host, port) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const bl: u31 = if (backlog > 0 and backlog < 128) @intCast(backlog) else 10;
    socket.listen(bl) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    self.event_loop.register(socket) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    errdefer self.event_loop.unregister(socket);
    const handle = pushSocketResource(self, socket, false, true) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = handle };
}

pub fn sockAcceptHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    _ = store;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const handle = args[0].i32;
    const res = self.resources.getTyped(handle, SocketResource) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    const client = (res.socket.accept() catch null) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    errdefer client.deinit();
    const client_handle = pushSocketResource(self, client, false, false) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = client_handle };
}

pub fn configureProxyHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const proxy_host_ptr = args[0].i32;
    const proxy_port_i32 = args[1].i32;
    if (proxy_port_i32 < 0 or proxy_port_i32 > std.math.maxInt(u16)) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    const proxy_port: u16 = @intCast(proxy_port_i32);

    var host: []const u8 = "";
    var host_buf: [256]u8 = undefined;
    if (proxy_host_ptr > 0) {
        host = readGuestString(store, proxy_host_ptr, &host_buf) catch {
            results[0] = .{ .i32 = -1 };
            return;
        };
    } else if (proxy_host_ptr < 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }

    self.firewall.configureProxy(host, proxy_port) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };

    results[0] = .{ .i32 = 0 };
}
