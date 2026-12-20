//! socket_migration.zig - Live-socket descriptor producer for migration.
//!
//! Enumerates the established TCP connections a guest holds through the
//! Preview2 socket resources of a store and produces the
//! SocketStateDescriptor values that the migration serializers and the
//! TCP_REPAIR handoff consume. Until this module existed, descriptors
//! were only ever built by hand in tests or passed in as empty slices:
//! no production code read them off the live sockets.

const std = @import("std");
const builtin = @import("builtin");
const vm = @import("../../vm.zig");
const live = @import("../../live_migration.zig");
const repair = @import("../../vm/socket_repair.zig");
const sockets_mod = @import("sockets.zig");
const async_net = @import("../async.zig");
const Preview2Context = @import("../preview2.zig").Preview2Context;

/// Kernel TCP state for an established connection, as reported in the
/// tcp_state field of a descriptor. socket_repair validates extracted
/// connection state against the same value.
const tcp_established: u32 = 1;

/// Produces migration descriptors for every live, established TCP
/// socket held by the store's Preview2 context.
///
/// The migration key is mandatory on this path: a socket migration
/// export carries TLS session secrets, and the async socket serializer
/// falls back to a plaintext export when no key is given. A production
/// export therefore refuses to start without a key instead of letting
/// socket state leave the process unprotected.
///
/// A store without a Preview2 context, or whose resources hold no
/// established TCP socket, produces an empty slice.
pub fn produceSocketDescriptors(
    allocator: std.mem.Allocator,
    store: *vm.Store,
    migration_key: ?[32]u8,
) ![]live.SocketStateDescriptor {
    const sockets = try produceMigratableSockets(allocator, store, migration_key);
    defer allocator.free(sockets);
    const out = try allocator.alloc(live.SocketStateDescriptor, sockets.len);
    for (sockets, 0..) |entry, i| out[i] = entry.descriptor;
    return out;
}

/// One migratable socket: its kernel descriptor plus the socket
/// object that owns the descriptor. The descriptor alone serves the
/// repair handoff (the fd is what crosses); the reconnect path also
/// needs the object, whose buffers and TLS state are what its
/// serializer exports.
pub const MigratableSocket = struct {
    descriptor: live.SocketStateDescriptor,
    socket: *async_net.AsyncSocket,
};

/// The census behind `produceSocketDescriptors`, with the owning
/// socket attached to each entry. Same key gate, same platform gate,
/// same lock discipline.
pub fn produceMigratableSockets(
    allocator: std.mem.Allocator,
    store: *vm.Store,
    migration_key: ?[32]u8,
) ![]MigratableSocket {
    if (migration_key == null) return error.MigrationKeyRequired;
    // The descriptor reader is the TCP_REPAIR engine, which is
    // Linux-only: on any other platform this path refuses by name
    // rather than reporting a census it cannot actually take.
    if (comptime builtin.os.tag != .linux) return error.SocketRepairUnsupportedPlatform;
    const ctx = preview2ContextOf(store) orelse
        return allocator.alloc(MigratableSocket, 0);
    return produceContextMigratableSockets(allocator, ctx);
}

pub fn preview2ContextOf(store: *vm.Store) ?*Preview2Context {
    if (store.wasi_version != 2) return null;
    const raw = store.wasi_ctx orelse return null;
    return @ptrCast(@alignCast(raw));
}

fn produceContextMigratableSockets(
    allocator: std.mem.Allocator,
    ctx: *Preview2Context,
) ![]MigratableSocket {
    var out: std.ArrayList(MigratableSocket) = .empty;
    errdefer out.deinit(allocator);

    // Enumeration and kernel reads happen under the same lock hold:
    // while the table is locked an entry cannot be dropped, so a
    // described fd is still the resource's own socket, never a reused
    // number. The reads are plain kernel queries (names, options,
    // TCP_INFO) that never block on the network.
    ctx.resources.mutex.lock();
    defer ctx.resources.mutex.unlock();
    var it = ctx.resources.entries.valueIterator();
    while (it.next()) |entry| {
        if (entry.dropped or entry.is_borrowed) continue;
        if (!std.mem.eql(u8, entry.type_tag, @typeName(sockets_mod.SocketResource))) continue;
        const res: *sockets_mod.SocketResource = @ptrCast(@alignCast(entry.ptr));
        if (res.socket.sock_type != .tcp) continue;
        if (res.socket.state != .connected) continue;
        // The stack state above is a pre-filter only. The kernel is
        // the authority: a socket whose connection already left
        // ESTABLISHED (peer closed, reset, still handshaking) is not
        // migratable and stays out of the census, as does a socket the
        // kernel no longer knows.
        const desc = repair.describe(res.socket.fd) catch continue;
        if (desc.tcp_state != tcp_established) continue;
        try out.append(allocator, .{ .descriptor = desc, .socket = res.socket });
    }
    return out.toOwnedSlice(allocator);
}

const SockaddrIn = extern struct {
    family: u16,
    port: u16,
    addr: u32,
    zero: [8]u8 = @splat(0),
};

/// Installs a rebuilt connection descriptor into the context's
/// adopted queue: the descriptor is wrapped in a socket object and
/// recorded with its peer endpoint, so the guest's next connect to
/// that endpoint claims it (see Preview2Context.takeAdoptedSocket).
/// Ownership of the descriptor passes to the context. Only IPv4
/// peers can be recorded today — the connect side of this ABI matches
/// IPv4 literals — so a rebuilt IPv6 connection is refused by name
/// here rather than queued where it could never be claimed.
pub fn installAdoptedConnection(
    allocator: std.mem.Allocator,
    ctx: *Preview2Context,
    fd: std.posix.fd_t,
) !void {
    // This function takes ownership of the descriptor on every path:
    // a refusal closes it rather than leaking a live connection.
    var peer: SockaddrIn = undefined;
    var peer_len: std.posix.socklen_t = @sizeOf(SockaddrIn);
    if (std.c.getpeername(fd, @ptrCast(&peer), &peer_len) != 0) {
        _ = std.c.close(fd);
        return error.AdoptedPeerUnknown;
    }
    if (peer.family != 2) {
        _ = std.c.close(fd);
        return error.AdoptedPeerNotIpv4;
    }
    const socket = async_net.AsyncSocket.wrapConnectedFd(allocator, fd, .tcp) catch |err| {
        _ = std.c.close(fd);
        return err;
    };
    errdefer socket.deinit();
    try installAdoptedSocket(ctx, socket, @bitCast(peer.addr), std.mem.bigToNative(u16, peer.port));
}

/// Claims the adopted socket whose recorded peer matches the
/// endpoint the guest is connecting to (an IPv4 literal and a port;
/// host names never match). Returns null when nothing matches; the
/// queue is unchanged in that case.
pub fn takeAdoptedSocket(ctx: *Preview2Context, host: []const u8, port: u16) ?*async_net.AsyncSocket {
    const want_ip = parseIpv4Literal(host) orelse return null;
    for (ctx.adopted_sockets.items, 0..) |adopted, i| {
        if (adopted.peer_port == port and std.mem.eql(u8, &adopted.peer_ipv4, &want_ip)) {
            _ = ctx.adopted_sockets.orderedRemove(i);
            return adopted.socket;
        }
    }
    return null;
}

/// Parses a dotted-quad IPv4 literal ("127.0.0.1") into its four bytes
/// in network order. Anything else is null.
fn parseIpv4Literal(host: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var it = std.mem.splitScalar(u8, host, '.');
    for (0..4) |i| {
        const part = it.next() orelse return null;
        if (part.len == 0 or part.len > 3) return null;
        for (part) |c| if (c < '0' or c > '9') return null;
        out[i] = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    if (it.next() != null) return null;
    return out;
}

/// Queues an already-built socket object for adoption under the given
/// peer endpoint. Used by the reconnect import, whose sockets carry
/// restored buffers and session state that a bare descriptor wrap
/// would throw away.
pub fn installAdoptedSocket(
    ctx: *Preview2Context,
    socket: *async_net.AsyncSocket,
    peer_ipv4: [4]u8,
    peer_port: u16,
) !void {
    try ctx.adopted_sockets.append(ctx.allocator, .{
        .socket = socket,
        .peer_ipv4 = peer_ipv4,
        .peer_port = peer_port,
    });
}
