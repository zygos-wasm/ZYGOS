//! cli_migration.zig - the command line's live-migration driver.
//!
//! The library owns the pieces (the socket census in preview2, the
//! repair engine and the authenticated channel in vm); this module is
//! the wiring the CLI adds on top: the flags, the migration key, the
//! session identity derived from that key, the preview-2 store setup
//! a migrating guest needs, and the two transfer flows.
//!
//! On Linux a migration is a repair handoff: the connection itself
//! crosses to the destination process over a channel rendezvous at a
//! filesystem path, and the peer never sees it close. On every other
//! platform the best supported path is a reconnect: the source
//! exports each connection's state (buffers and TLS session) encrypted
//! under the migration key into a state file, and the destination
//! rebuilds the sockets from it and connects them again. The peer
//! sees a disconnect and a new connection there; the mode name says
//! so, and nothing in this module pretends otherwise.

const std = @import("std");
const builtin = @import("builtin");
const vm = @import("vm.zig");
const preview2 = @import("wasi/preview2.zig");
const async_net = @import("wasi/async.zig");
const socket_migration = @import("wasi/preview2/socket_migration.zig");
const channel_mod = @import("vm/migration_channel.zig");
const session_mod = @import("vm/migration_session.zig");
const live = @import("vm/live_migration.zig");

const Ed25519 = std.crypto.sign.Ed25519;

/// The platform's migration mode, named for what the peer observes.
pub fn migrationModeName() []const u8 {
    return if (builtin.os.tag == .linux) "zero-downtime-repair" else "reconnect-with-state";
}

pub const MigrationRole = enum { source, destination };

/// Parses the migration key: exactly 64 hexadecimal characters.
pub fn parseMigrationKey(hex: []const u8) ![32]u8 {
    if (hex.len != 64) return error.InvalidMigrationKey;
    var key: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&key, hex) catch return error.InvalidMigrationKey;
    return key;
}

/// Derives a process identity for one migration role from the
/// migration key. The key is the shared secret of the migration: both
/// sides hold it, so both sides can derive both identities, and the
/// session handshake (which trusts exactly these two keys) proves
/// the peer holds the same key without ever sending it. Whoever
/// holds the key can impersonate either side of a migration; the key
/// is a credential and is handled like one.
pub fn deriveMigrationIdentity(key: [32]u8, role: MigrationRole) !Ed25519.KeyPair {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("ZYGOS_CLI_MIGRATION_IDENTITY_V1");
    hasher.update(&key);
    hasher.update(@tagName(role));
    var seed: [32]u8 = undefined;
    hasher.final(&seed);
    defer std.crypto.secureZero(u8, &seed);
    return Ed25519.KeyPair.generateDeterministic(seed);
}

/// The trust store both sides use: exactly the two identities the
/// key derives, nothing else.
pub fn buildMigrationTrust(allocator: std.mem.Allocator, key: [32]u8) !live.NodeTrustStore {
    var trust = live.NodeTrustStore.init(allocator);
    errdefer trust.deinit();
    const source_kp = try deriveMigrationIdentity(key, .source);
    const destination_kp = try deriveMigrationIdentity(key, .destination);
    try trust.addTrustedNode(source_kp.public_key.toBytes());
    try trust.addTrustedNode(destination_kp.public_key.toBytes());
    return trust;
}

fn sleepMs(ms: u32) void {
    if (comptime builtin.os.tag == .windows) {
        const kernel32 = struct {
            pub extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
        };
        kernel32.Sleep(ms);
    } else {
        // std.c.timespec has no single portable shape: the field types
        // follow the target (isize on 32-bit Linux; on Windows time_t is
        // void in this std version, so the fields cannot hold a value at
        // all). Convert through the destination field type instead of
        // assuming i64, with the field names the target actually has.
        const ts: std.c.timespec = if (comptime @hasField(std.c.timespec, "sec"))
            .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) }
        else
            .{ .tv_sec = @intCast(ms / 1000), .tv_nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
        _ = std.c.nanosleep(&ts, null);
    }
}

fn runSourceHandshake(
    allocator: std.mem.Allocator,
    key: [32]u8,
    channel: *channel_mod.MigrationChannel,
) !session_mod.MigrationChannelSession {
    var trust = try buildMigrationTrust(allocator, key);
    defer trust.deinit();
    const kp = try deriveMigrationIdentity(key, .source);
    const started = try session_mod.MigrationChannelSession.initSenderHello(kp);
    var session = started.session;
    errdefer session.deinit();
    try channel.sendPacket(std.mem.asBytes(&started.hello), null);
    var ack_buf: [512]u8 = undefined;
    const ack_bytes = try channel.receivePacket(&ack_buf);
    if (ack_bytes.len != @sizeOf(session_mod.HandshakeAck)) {
        return error.MigrationHandshakeMalformed;
    }
    var ack: session_mod.HandshakeAck = undefined;
    @memcpy(std.mem.asBytes(&ack), ack_bytes);
    try session.completeHandshake(ack, &trust);
    return session;
}

fn runDestinationHandshake(
    allocator: std.mem.Allocator,
    key: [32]u8,
    channel: *channel_mod.MigrationChannel,
) !session_mod.MigrationChannelSession {
    var trust = try buildMigrationTrust(allocator, key);
    defer trust.deinit();
    const kp = try deriveMigrationIdentity(key, .destination);
    var hello_buf: [512]u8 = undefined;
    const hello_bytes = try channel.receivePacket(&hello_buf);
    if (hello_bytes.len != @sizeOf(session_mod.HandshakeHello)) {
        return error.MigrationHandshakeMalformed;
    }
    var hello: session_mod.HandshakeHello = undefined;
    @memcpy(std.mem.asBytes(&hello), hello_bytes);
    const accepted = try session_mod.MigrationChannelSession.acceptHandshake(kp, &trust, hello);
    var session = accepted.session;
    errdefer session.deinit();
    try channel.sendPacket(std.mem.asBytes(&accepted.ack), null);
    return session;
}

/// The preview-2 embedding a migrating guest runs under. No production
/// path configures a store for preview 2 today (the CLI links preview
/// 1, the OCI runner registers preview-2 imports without switching the
/// store version), and the migration census reads only preview-2
/// stores, so a migration run sets the store up the way the migration
/// harness does: context on the heap, event loop and firewall beside
/// it, imports registered against the module's linker.
pub const MigrationRuntime = struct {
    store: *vm.Store,
    el: *async_net.EventLoop,
    fw: *async_net.Firewall,
    ctx: *preview2.Preview2Context,

    pub fn deinit(self: *MigrationRuntime, allocator: std.mem.Allocator) void {
        // The context is not owned by the store in this embedding.
        // Detach it first so store teardown never touches it, then
        // free it while the event loop it points at is still alive.
        if (self.store.wasi_ctx == @as(?*anyopaque, @ptrCast(self.ctx))) {
            self.store.wasi_ctx = null;
        }
        self.ctx.deinit();
        allocator.destroy(self.ctx);
        self.fw.deinit();
        allocator.destroy(self.fw);
        self.el.deinit();
        allocator.destroy(self.el);
    }
};

pub fn setupPreview2Store(
    allocator: std.mem.Allocator,
    store: *vm.Store,
    linker: *vm.Linker,
) !MigrationRuntime {
    const el = try allocator.create(async_net.EventLoop);
    errdefer allocator.destroy(el);
    el.* = async_net.EventLoop.init(allocator);
    errdefer el.deinit();
    const fw = try allocator.create(async_net.Firewall);
    errdefer allocator.destroy(fw);
    fw.* = try async_net.Firewall.init(allocator, .{});
    errdefer fw.deinit();
    const ctx = try allocator.create(preview2.Preview2Context);
    errdefer allocator.destroy(ctx);
    ctx.* = preview2.Preview2Context.init(allocator, el, fw);
    errdefer ctx.deinit();
    store.wasi_ctx = ctx;
    store.wasi_ctx_owned = false;
    store.wasi_version = 2;
    errdefer {
        store.wasi_ctx = null;
        store.wasi_version = 1;
    }
    try ctx.registerImports(store, linker);
    return .{ .store = store, .el = el, .fw = fw, .ctx = ctx };
}

/// Runs the outgoing side of a migration for the store's connections
/// and returns how many connections crossed.
pub fn migrateOut(
    allocator: std.mem.Allocator,
    store: *vm.Store,
    path: []const u8,
    key: [32]u8,
) !u32 {
    if (comptime builtin.os.tag == .linux) {
        return migrateOutRepair(allocator, store, path, key);
    }
    return migrateOutReconnect(allocator, store, path, key);
}

/// Runs the incoming side of a migration into the store and returns
/// how many connections were adopted.
pub fn migrateIn(
    allocator: std.mem.Allocator,
    store: *vm.Store,
    path: []const u8,
    key: [32]u8,
) !u32 {
    if (comptime builtin.os.tag == .linux) {
        return migrateInRepair(allocator, store, path, key);
    }
    return migrateInReconnect(allocator, store, path, key);
}

fn connectWithRetry(path: []const u8) ?channel_mod.MigrationChannel {
    // The destination may still be starting when the source finishes
    // its run; the source waits for the rendezvous for up to ten
    // seconds before giving up.
    var attempt: u32 = 0;
    while (attempt < 100) : (attempt += 1) {
        if (channel_mod.MigrationChannel.connectTo(path)) |channel| {
            return channel;
        } else |_| {
            sleepMs(100);
        }
    }
    return null;
}

fn setReceiveTimeout(fd: std.posix.fd_t, seconds: i64) void {
    const tv = std.c.timeval{ .sec = @intCast(seconds), .usec = 0 };
    _ = std.c.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.RCVTIMEO, @ptrCast(&tv), @sizeOf(std.c.timeval));
}

fn migrateOutRepair(
    allocator: std.mem.Allocator,
    store: *vm.Store,
    path: []const u8,
    key: [32]u8,
) !u32 {
    const descriptors = try socket_migration.produceSocketDescriptors(allocator, store, key);
    defer allocator.free(descriptors);
    var channel = connectWithRetry(path) orelse
        return error.MigrationDestinationUnavailable;
    defer channel.deinit();
    var session = try runSourceHandshake(allocator, key, &channel);
    defer session.deinit();
    try channel_mod.sendConnectionCount(&session, &channel, @intCast(descriptors.len));
    for (descriptors) |desc| {
        try channel_mod.migrateConnectionOut(&session, &channel, desc.fd);
    }
    return @intCast(descriptors.len);
}

fn migrateInRepair(
    allocator: std.mem.Allocator,
    store: *vm.Store,
    path: []const u8,
    key: [32]u8,
) !u32 {
    const ctx = socket_migration.preview2ContextOf(store) orelse
        return error.Preview2ContextMissing;
    var listener = try channel_mod.MigrationListener.listenAt(path);
    defer listener.deinit();
    var channel = try listener.accept();
    defer channel.deinit();
    // A source that announces connections and then stalls must not
    // park the destination forever: packets time out after 30 s.
    setReceiveTimeout(channel.fd, 30);
    var session = try runDestinationHandshake(allocator, key, &channel);
    defer session.deinit();
    const count = try channel_mod.receiveConnectionCount(&session, &channel);
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const fd = try channel_mod.migrateConnectionIn(&session, &channel, allocator);
        try socket_migration.installAdoptedConnection(allocator, ctx, fd);
    }
    return count;
}

const SockaddrIn = extern struct {
    family: u16 = 2, // AF_INET
    port: u16 = 0,
    addr: u32 = 0,
    zero: [8]u8 = @splat(0),
};

fn connectBlocking(socket: *async_net.AsyncSocket, ipv4: [4]u8, port: u16) !void {
    // The rebuilt socket is non-blocking (the socket layer's default);
    // a reconnect is a plain blocking connect, then the socket goes
    // back to non-blocking for the event loop.
    try socket.setBlocking(true);
    defer socket.setBlocking(false) catch {};
    var addr = SockaddrIn{ .port = std.mem.nativeToBig(u16, port) };
    addr.addr = @bitCast(ipv4);
    if (comptime builtin.os.tag == .windows) {
        // Winsock's connect cannot be used under its own name here:
        // std.c.connect materializes the undecorated C symbol in this
        // unit, which absorbs every other declaration named `connect`,
        // and on 32-bit Windows ws2_32 only exports the decorated
        // stdcall form, so the link fails. WSAConnect has no C
        // namesake; with no provider data or QoS it is a plain connect.
        const winsock = struct {
            extern "ws2_32" fn WSAConnect(s: usize, name: *const anyopaque, namelen: i32, caller_data: ?*anyopaque, callee_data: ?*anyopaque, sqos: ?*anyopaque, gqos: ?*anyopaque) callconv(.winapi) i32;
        };
        if (winsock.WSAConnect(@intFromPtr(socket.fd), @ptrCast(&addr), @sizeOf(SockaddrIn), null, null, null, null) != 0) {
            return error.MigrationReconnectFailed;
        }
    } else if (std.c.connect(socket.fd, @ptrCast(&addr), @sizeOf(SockaddrIn)) != 0) {
        return error.MigrationReconnectFailed;
    }
    socket.state = .connected;
}

/// The reconnect export: a state file the destination consumes.
/// Layout: u32 connection count, then per connection the peer IPv4
/// address (4 bytes), the peer port (u16, host order), a u32 blob
/// length and the connection's encrypted state blob. The file is
/// published atomically (temporary file, then rename) so a polling
/// destination never reads a half-written export. The blob is
/// encrypted, but the endpoints are visible to whoever can read the
/// file; treat the file as sensitive and short-lived.
pub fn migrateOutReconnect(
    allocator: std.mem.Allocator,
    store: *vm.Store,
    path: []const u8,
    key: [32]u8,
) !u32 {
    const sockets = try socket_migration.produceMigratableSockets(allocator, store, key);
    defer allocator.free(sockets);
    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeInt(u32, @intCast(sockets.len), .little);
    for (sockets) |entry| {
        const blob = try entry.socket.serializeMigration(allocator, key);
        defer allocator.free(blob);
        try w.writeAll(entry.descriptor.remote_addr[0..4]);
        try w.writeInt(u16, entry.descriptor.remote_port, .little);
        try w.writeInt(u32, @intCast(blob.len), .little);
        try w.writeAll(blob);
    }
    const bytes = aw.written();
    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
    defer allocator.free(tmp_path);
    try writeFileAtomic(allocator, tmp_path, path, bytes);
    return @intCast(sockets.len);
}

/// The reconnect import: waits for the source's state file (up to
/// thirty seconds), rebuilds each connection from its blob, connects
/// it to its recorded peer again and queues it for adoption.
pub fn migrateInReconnect(
    allocator: std.mem.Allocator,
    store: *vm.Store,
    path: []const u8,
    key: [32]u8,
) !u32 {
    const ctx = socket_migration.preview2ContextOf(store) orelse
        return error.Preview2ContextMissing;
    const bytes = try waitForStateFile(allocator, path, 300);
    defer allocator.free(bytes);
    var reader = std.Io.Reader.fixed(bytes);
    const count = reader.takeInt(u32, .little) catch
        return error.MigrationStateMalformed;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const ip_bytes = reader.takeArray(4) catch
            return error.MigrationStateMalformed;
        const port = reader.takeInt(u16, .little) catch
            return error.MigrationStateMalformed;
        const blob_len = reader.takeInt(u32, .little) catch
            return error.MigrationStateMalformed;
        const blob = reader.take(blob_len) catch
            return error.MigrationStateMalformed;
        const socket = try async_net.AsyncSocket.deserializeMigration(allocator, blob, null, key);
        errdefer socket.deinit();
        try connectBlocking(socket, ip_bytes.*, port);
        try socket_migration.installAdoptedSocket(ctx, socket, ip_bytes.*, port);
    }
    return count;
}

fn dupeZPath(allocator: std.mem.Allocator, path: []const u8) ![:0]u8 {
    const z = try allocator.allocSentinel(u8, path.len, 0);
    @memcpy(z, path);
    return z;
}

fn writeFileAtomic(
    allocator: std.mem.Allocator,
    tmp_path: []const u8,
    final_path: []const u8,
    bytes: []const u8,
) !void {
    const tmp_z = try dupeZPath(allocator, tmp_path);
    defer allocator.free(tmp_z);
    const final_z = try dupeZPath(allocator, final_path);
    defer allocator.free(final_z);
    const file = std.c.fopen(tmp_z.ptr, "wb") orelse return error.MigrationStateWriteFailed;
    var closed = false;
    defer {
        if (!closed) _ = std.c.fclose(file);
    }
    errdefer _ = std.c.unlink(tmp_z.ptr);
    if (std.c.fwrite(bytes.ptr, 1, bytes.len, file) != bytes.len) {
        return error.MigrationStateWriteFailed;
    }
    if (std.c.fclose(file) != 0) return error.MigrationStateWriteFailed;
    closed = true;
    if (std.c.rename(tmp_z.ptr, final_z.ptr) != 0) {
        return error.MigrationStateWriteFailed;
    }
}

fn waitForStateFile(
    allocator: std.mem.Allocator,
    path: []const u8,
    attempts: u32,
) ![]u8 {
    const path_z = try dupeZPath(allocator, path);
    defer allocator.free(path_z);
    var attempt: u32 = 0;
    while (attempt < attempts) : (attempt += 1) {
        if (std.c.fopen(path_z.ptr, "rb")) |file| {
            defer _ = std.c.fclose(file);
            var list: std.ArrayList(u8) = .empty;
            errdefer list.deinit(allocator);
            var chunk: [8192]u8 = undefined;
            while (true) {
                const n = std.c.fread(@ptrCast(&chunk), 1, chunk.len, file);
                if (n > 0) try list.appendSlice(allocator, chunk[0..n]);
                if (n < chunk.len) break;
            }
            if (list.items.len < 4) return error.MigrationStateMalformed;
            // Consume the export: a state file is single-use.
            _ = std.c.unlink(path_z.ptr);
            return list.toOwnedSlice(allocator);
        }
        sleepMs(100);
    }
    return error.MigrationSourceUnavailable;
}

/// The migration flags, parsed at the same place the checkpoint
/// flags are so the two surfaces read as one.
pub const MigrationFlags = struct {
    migrate_in: ?[]const u8 = null,
    migrate_out: ?[]const u8 = null,
    key_hex: ?[]const u8 = null,

    pub fn any(self: *const MigrationFlags) bool {
        return self.migrate_in != null or self.migrate_out != null;
    }

    /// The migration key is not optional: a migration flag without
    /// `--migration-key` is an error, never a plaintext migration.
    pub fn key(self: *const MigrationFlags) ![32]u8 {
        const hex = self.key_hex orelse return error.MigrationKeyRequired;
        return parseMigrationKey(hex);
    }
};

pub fn isMigrationFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--migrate-in") or
        std.mem.eql(u8, arg, "--migrate-out") or
        std.mem.eql(u8, arg, "--migration-key");
}

/// Consumes the migration flag at `args[*idx]` and its value,
/// advancing `idx` onto the value (the caller's loop increment then
/// steps past it, the same convention as the checkpoint flags).
pub fn consumeMigrationFlag(
    args: []const []const u8,
    idx: *usize,
    flags: *MigrationFlags,
) !void {
    const arg = args[idx.*];
    if (idx.* + 1 >= args.len) return error.MissingFlagValue;
    const value = args[idx.* + 1];
    if (std.mem.eql(u8, arg, "--migrate-in")) {
        flags.migrate_in = value;
    } else if (std.mem.eql(u8, arg, "--migrate-out")) {
        flags.migrate_out = value;
    } else if (std.mem.eql(u8, arg, "--migration-key")) {
        flags.key_hex = value;
    } else {
        return error.UnknownMigrationFlag;
    }
    idx.* += 1;
}
