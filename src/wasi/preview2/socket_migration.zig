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
    if (migration_key == null) return error.MigrationKeyRequired;
    // The descriptor reader is the TCP_REPAIR engine, which is
    // Linux-only: on any other platform this path refuses by name
    // rather than reporting a census it cannot actually take.
    if (comptime builtin.os.tag != .linux) return error.SocketRepairUnsupportedPlatform;
    const ctx = preview2ContextOf(store) orelse
        return allocator.alloc(live.SocketStateDescriptor, 0);
    return produceContextSocketDescriptors(allocator, ctx);
}

fn preview2ContextOf(store: *vm.Store) ?*Preview2Context {
    if (store.wasi_version != 2) return null;
    const raw = store.wasi_ctx orelse return null;
    return @ptrCast(@alignCast(raw));
}

fn produceContextSocketDescriptors(
    allocator: std.mem.Allocator,
    ctx: *Preview2Context,
) ![]live.SocketStateDescriptor {
    var out: std.ArrayList(live.SocketStateDescriptor) = .empty;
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
        try out.append(allocator, desc);
    }
    return out.toOwnedSlice(allocator);
}
