const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const vm = zygos.vm;
const live = vm.live_migration;
const repair = live.socket_repair;
const channel_mod = live.migration_channel;
const session_mod = live.migration_session;
const preview2 = zygos.preview2;
const p2_sockets = preview2.p2_sockets;
const producer = preview2.p2_socket_migration;
const async_net = zygos.async_net;

const fd_t = std.posix.fd_t;
const AF_INET: u16 = 2;
const SOCK_STREAM: c_int = 1;
const MSG_NOSIGNAL_FLAG: i32 = 0x4000;
/// Kernel TCP state for an established connection, as reported in the
/// tcp_state field of a descriptor.
const TCP_ESTABLISHED: u32 = 1;

const SockaddrIn = extern struct {
    family: u16,
    port: u16,
    addr: u32,
    zero: [8]u8 = @splat(0),
};

fn closeFd(fd: fd_t) void {
    _ = std.c.close(fd);
}

fn writeAll(fd: fd_t, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const n = std.c.send(fd, bytes[offset..].ptr, bytes.len - offset, MSG_NOSIGNAL_FLAG);
        if (n == 0) return error.PeerClosed;
        if (n < 0) return error.SendFailed;
        offset += @intCast(n);
    }
}

fn readSome(fd: fd_t, buf: []u8) !usize {
    const n = std.c.recv(fd, buf.ptr, buf.len, 0);
    if (n < 0) return error.RecvFailed;
    return @intCast(n);
}

const LoopbackListener = struct {
    fd: fd_t,
    port: u16,

    fn start() !LoopbackListener {
        const fd = std.c.socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) return error.SocketFailed;
        errdefer closeFd(fd);
        var sa = SockaddrIn{ .family = AF_INET, .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
        if (std.c.bind(fd, @ptrCast(&sa), @sizeOf(SockaddrIn)) != 0) return error.BindFailed;
        if (std.c.listen(fd, 16) != 0) return error.ListenFailed;
        var bound: SockaddrIn = undefined;
        var bound_len: std.posix.socklen_t = @sizeOf(SockaddrIn);
        if (std.c.getsockname(fd, @ptrCast(&bound), &bound_len) != 0) return error.SockoptFailed;
        return .{ .fd = fd, .port = std.mem.bigToNative(u16, bound.port) };
    }

    fn accept(self: *const LoopbackListener) !fd_t {
        const fd = std.c.accept(self.fd, null, null);
        if (fd < 0) return error.AcceptFailed;
        return fd;
    }
};

/// A store holding a Preview2 context, with an event loop and firewall
/// that outlive the context. The store owns the context. The fixture is
/// filled in place and never moved afterwards: the context points at the
/// fixture's own event loop and firewall fields.
const Fixture = struct {
    el: async_net.EventLoop,
    fw: async_net.Firewall,
    store: vm.Store,
    p2: *preview2.Preview2Context,

    fn initInto(self: *Fixture, allocator: std.mem.Allocator) !void {
        self.el = async_net.EventLoop.init(allocator);
        self.fw = try async_net.Firewall.init(allocator, .{});
        self.store = vm.Store.init(allocator);
        const heap_p2 = try allocator.create(preview2.Preview2Context);
        heap_p2.* = preview2.Preview2Context.init(allocator, &self.el, &self.fw);
        self.store.wasi_ctx = heap_p2;
        self.store.wasi_ctx_owned = true;
        self.store.wasi_version = 2;
        self.p2 = heap_p2;
    }

    fn deinit(self: *Fixture) void {
        self.store.deinit();
        self.fw.deinit();
        self.el.deinit();
    }

    fn pushSocket(self: *Fixture, allocator: std.mem.Allocator, sock: *async_net.AsyncSocket, outbound: bool) !i32 {
        const res = try allocator.create(p2_sockets.SocketResource);
        res.* = .{
            .socket = sock,
            .event_loop = &self.el,
            .is_outbound = outbound,
            .registered_in_loop = false,
            .tenant_quota = null,
        };
        return self.p2.resources.pushTyped(p2_sockets.SocketResource, res, p2_sockets.socketDestructor);
    }
};

/// Creates an AsyncSocket connected to the loopback listener and returns
/// it together with the accepted peer fd on the listener side.
fn connectClient(allocator: std.mem.Allocator, listener: *const LoopbackListener) !struct { sock: *async_net.AsyncSocket, peer: fd_t } {
    const sock = try async_net.AsyncSocket.init(allocator, .tcp);
    errdefer sock.deinit();
    try sock.connectWithTimeout("127.0.0.1", listener.port, 5000);
    const peer = try listener.accept();
    return .{ .sock = sock, .peer = peer };
}

const MIGRATION_KEY: [32]u8 = @splat(0xA5);

test "producer refuses to run without a migration key" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var listener = try LoopbackListener.start();
    defer closeFd(listener.fd);

    var fx: Fixture = undefined;
    try fx.initInto(allocator);
    defer fx.deinit();

    const client = try connectClient(allocator, &listener);
    defer closeFd(client.peer);
    _ = try fx.pushSocket(allocator, client.sock, true);

    // The store holds a live established socket, yet without a key the
    // producer must refuse by name instead of starting an export.
    const refused = producer.produceSocketDescriptors(allocator, &fx.store, null);
    try std.testing.expectError(error.MigrationKeyRequired, refused);

    // The refusal precedes the census: even a store with no socket
    // context at all refuses without a key.
    var bare = vm.Store.init(allocator);
    defer bare.deinit();
    const refused_bare = producer.produceSocketDescriptors(allocator, &bare, null);
    try std.testing.expectError(error.MigrationKeyRequired, refused_bare);
}

test "producer returns an empty census when no socket is live and established" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var fx: Fixture = undefined;
    try fx.initInto(allocator);
    defer fx.deinit();

    // A listening socket is not an established connection.
    const listener_sock = try async_net.AsyncSocket.init(allocator, .tcp);
    listener_sock.state = .listening;
    _ = try fx.pushSocket(allocator, listener_sock, false);

    // A connected UDP socket carries no TCP connection state.
    const udp_sock = try async_net.AsyncSocket.init(allocator, .udp);
    udp_sock.state = .connected;
    _ = try fx.pushSocket(allocator, udp_sock, true);

    const descriptors = try producer.produceSocketDescriptors(allocator, &fx.store, MIGRATION_KEY);
    defer allocator.free(descriptors);
    try std.testing.expectEqual(@as(usize, 0), descriptors.len);

    // A store with no Preview2 context holds no live WASI sockets.
    var bare = vm.Store.init(allocator);
    defer bare.deinit();
    const bare_descriptors = try producer.produceSocketDescriptors(allocator, &bare, MIGRATION_KEY);
    defer allocator.free(bare_descriptors);
    try std.testing.expectEqual(@as(usize, 0), bare_descriptors.len);
}

test "producer describes the one live established socket and the descriptor feeds the U4 migration" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var listener = try LoopbackListener.start();
    defer closeFd(listener.fd);

    var fx: Fixture = undefined;
    try fx.initInto(allocator);
    defer fx.deinit();

    // The discriminating socket: a real established loopback connection.
    const client = try connectClient(allocator, &listener);
    defer closeFd(client.peer);
    const client_handle = try fx.pushSocket(allocator, client.sock, true);

    // Decoy: listening socket.
    const listener_sock = try async_net.AsyncSocket.init(allocator, .tcp);
    listener_sock.state = .listening;
    _ = try fx.pushSocket(allocator, listener_sock, false);

    // Decoy: connected UDP socket.
    const udp_sock = try async_net.AsyncSocket.init(allocator, .udp);
    udp_sock.state = .connected;
    _ = try fx.pushSocket(allocator, udp_sock, true);

    // Decoy: a TCP socket whose stack state still says connected while
    // the kernel already left ESTABLISHED (the peer closed its end).
    const stale = try connectClient(allocator, &listener);
    _ = try fx.pushSocket(allocator, stale.sock, true);
    closeFd(stale.peer);
    var polls: usize = 0;
    while (polls < 400) : (polls += 1) {
        const d = try repair.describe(stale.sock.fd);
        if (d.tcp_state != TCP_ESTABLISHED) break;
        const req: std.c.timespec = .{ .sec = 0, .nsec = 5 * std.time.ns_per_ms };
        _ = std.c.nanosleep(&req, null);
    }
    const stale_desc = try repair.describe(stale.sock.fd);
    try std.testing.expect(stale_desc.tcp_state != TCP_ESTABLISHED);

    const descriptors = try producer.produceSocketDescriptors(allocator, &fx.store, MIGRATION_KEY);
    defer allocator.free(descriptors);
    try std.testing.expectEqual(@as(usize, 1), descriptors.len);
    const desc = descriptors[0];

    // The descriptor names the real socket and matches the kernel's own
    // view of it, read back through getsockname/getpeername.
    try std.testing.expectEqual(client.sock.fd, desc.fd);
    var local_sa: SockaddrIn = undefined;
    var local_len: std.posix.socklen_t = @sizeOf(SockaddrIn);
    try std.testing.expectEqual(@as(c_int, 0), std.c.getsockname(client.sock.fd, @ptrCast(&local_sa), &local_len));
    var remote_sa: SockaddrIn = undefined;
    var remote_len: std.posix.socklen_t = @sizeOf(SockaddrIn);
    try std.testing.expectEqual(@as(c_int, 0), std.c.getpeername(client.sock.fd, @ptrCast(&remote_sa), &remote_len));
    try std.testing.expectEqual(@as(u16, 2), desc.family);
    try std.testing.expectEqual(@as(u16, 1), desc.socket_type);
    try std.testing.expectEqual(std.mem.bigToNative(u16, local_sa.port), desc.local_port);
    try std.testing.expectEqual(std.mem.bigToNative(u16, remote_sa.port), desc.remote_port);
    try std.testing.expectEqual(listener.port, desc.remote_port);
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, desc.local_addr[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 127, 0, 0, 1 }, desc.remote_addr[0..4]);
    try std.testing.expectEqual(TCP_ESTABLISHED, desc.tcp_state);

    // The descriptor feeds the U4 migration: the connection moves over
    // the authenticated session channel and keeps talking to the same
    // peer. This tier needs TCP_REPAIR privilege; without it the census
    // assertions above are the verdict of this test.
    const restored_fd = migrateAndReleaseSource(allocator, &fx, client_handle, desc.fd) catch |err| switch (err) {
        error.TcpRepairPermissionDenied => return,
        else => return err,
    };
    defer closeFd(restored_fd);

    const restored_desc = try repair.describe(restored_fd);
    try std.testing.expectEqual(desc.family, restored_desc.family);
    try std.testing.expectEqual(desc.socket_type, restored_desc.socket_type);
    try std.testing.expectEqual(desc.local_port, restored_desc.local_port);
    try std.testing.expectEqual(desc.remote_port, restored_desc.remote_port);
    try std.testing.expectEqualSlices(u8, &desc.local_addr, &restored_desc.local_addr);
    try std.testing.expectEqualSlices(u8, &desc.remote_addr, &restored_desc.remote_addr);
    try std.testing.expectEqual(TCP_ESTABLISHED, restored_desc.tcp_state);

    try writeAll(restored_fd, "ping");
    var buf: [4]u8 = undefined;
    var got: usize = 0;
    while (got < buf.len) {
        got += try readSome(client.peer, buf[got..]);
    }
    try std.testing.expectEqualSlices(u8, "ping", &buf);
    try writeAll(client.peer, "pong");
    got = 0;
    while (got < buf.len) {
        got += try readSome(restored_fd, buf[got..]);
    }
    try std.testing.expectEqualSlices(u8, "pong", &buf);
}

const SessionPair = struct {
    sender: session_mod.MigrationChannelSession,
    receiver: session_mod.MigrationChannelSession,
};

fn makeSessionPair(allocator: std.mem.Allocator) !SessionPair {
    const sender_kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(0x51));
    const receiver_kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(0x52));
    var trust = live.NodeTrustStore.init(allocator);
    defer trust.deinit();
    try trust.addTrustedNode(sender_kp.public_key.toBytes());
    try trust.addTrustedNode(receiver_kp.public_key.toBytes());
    const started = try session_mod.MigrationChannelSession.initSenderHello(sender_kp);
    const accepted = try session_mod.MigrationChannelSession.acceptHandshake(receiver_kp, &trust, started.hello);
    var sender = started.session;
    try sender.completeHandshake(accepted.ack, &trust);
    return .{ .sender = sender, .receiver = accepted.session };
}

/// Runs the U4 channel migration for one produced descriptor's fd and
/// returns the restored fd on the receiving side. Between the two
/// halves the source resource is dropped from the table: the real
/// source process exits at this point, and migrateConnectionOut left
/// its socket in repair mode, so closing it tears nothing down at the
/// peer and frees the tuple for the restore.
fn migrateAndReleaseSource(allocator: std.mem.Allocator, fx: *Fixture, handle: i32, source_fd: fd_t) !fd_t {
    var pair = try makeSessionPair(allocator);
    defer pair.sender.deinit();
    defer pair.receiver.deinit();
    var channels = try channel_mod.MigrationChannel.pair();
    defer channels[0].deinit();
    defer channels[1].deinit();
    try channel_mod.migrateConnectionOut(&pair.sender, &channels[0], source_fd);
    fx.p2.resources.remove(handle);
    return channel_mod.migrateConnectionIn(&pair.receiver, &channels[1], allocator);
}
