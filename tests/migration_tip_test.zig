//! migration_tip_test.zig - The assembled tip of item 475: one state
//! record format for migration, a mandatory key on every socket state
//! export, and the CLI migration driver machinery (path channel,
//! session identity derived from the migration key, connection count
//! packet, reconnect-with-state path and adopted-socket matching).
//!
//! The zero-downtime repair engine itself is proven by
//! socket_migration_test.zig; the end-to-end CLI run is proven by the
//! bench E2E recorded in the unit report.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const vm = zygos.vm;
const cli_migration = zygos.cli_migration;
const checkpoint = zygos.snapshot.FullStateCheckpoint;

// ---------------------------------------------------------------------
// One format: MigrationManager packages carry ZYGOSCKP records now.
// ---------------------------------------------------------------------

const HandStore = struct {
    store: vm.Store,
    inst: *vm.Instance,
    g_addrs: [1]u32,

    fn initInto(self: *HandStore, allocator: std.mem.Allocator, value: zygos.types.Value) !void {
        self.store = vm.Store.init(allocator);
        try self.store.globals.append(allocator, .{ .value = value, .mutable = true });
        self.inst = try allocator.create(vm.Instance);
        self.g_addrs = .{0};
        self.inst.* = .{
            .store = &self.store,
            .module = undefined,
            .allocator = allocator,
            .id = 100,
            .global_addrs = &self.g_addrs,
            .telemetry = null,
        };
    }

    fn deinit(self: *HandStore, allocator: std.mem.Allocator) void {
        allocator.destroy(self.inst);
        self.store.deinit();
    }
};

fn unlinkQuiet(path: []const u8) void {
    var buf: [256]u8 = undefined;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    _ = std.c.unlink(@as([*:0]const u8, @ptrCast(&buf)));
}

test "migration package state is a ZYGOSCKP migration-state record" {
    const allocator = std.testing.allocator;

    var src: HandStore = undefined;
    try src.initInto(allocator, .{ .v128 = 0x0102030405060708090a0b0c0d0e0f10 });
    defer src.deinit(allocator);

    const seed: [32]u8 = @splat(0x88);
    const key_pair = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
    var trusted = zygos.migration.TrustedKeyStore.init(allocator);
    defer trusted.deinit();
    try trusted.addTrustedKey(key_pair.public_key.toBytes());

    var mgr = zygos.migration.MigrationManager.init(allocator);
    mgr.setTrustedKeyStore(&trusted);

    var pkg = try mgr.freezeAndSign(&src.store, src.inst, key_pair.secret_key.bytes);
    defer pkg.deinit(allocator);

    // The state payload is the single versioned, integrity-checked
    // record, tagged as a migration-state record.
    try std.testing.expect(std.mem.startsWith(u8, pkg.state_data, "ZYGOSCKP"));
    try std.testing.expectEqual(
        checkpoint.RecordKind.migration_state,
        try checkpoint.recordKind(pkg.state_data),
    );
    _ = try checkpoint.verifyIntegrity(pkg.state_data);

    var dst: HandStore = undefined;
    try dst.initInto(allocator, .{ .v128 = 0 });
    defer dst.deinit(allocator);
    try mgr.verifyAndRestore(pkg, &dst.store, dst.inst);
    try std.testing.expectEqual(
        @as(u128, 0x0102030405060708090a0b0c0d0e0f10),
        dst.store.globals.items[0].value.v128,
    );
}

test "verifyAndRestore refuses a checkpoint-kind record" {
    const allocator = std.testing.allocator;

    var src: HandStore = undefined;
    try src.initInto(allocator, .{ .i32 = 5 });
    defer src.deinit(allocator);

    const seed: [32]u8 = @splat(0x77);
    const key_pair = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
    var trusted = zygos.migration.TrustedKeyStore.init(allocator);
    defer trusted.deinit();
    try trusted.addTrustedKey(key_pair.public_key.toBytes());

    var mgr = zygos.migration.MigrationManager.init(allocator);
    mgr.setTrustedKeyStore(&trusted);

    // A plain checkpoint record (kind = checkpoint) signed by the
    // trusted key is still not a migration package.
    const ckp = try checkpoint.capture(allocator, &src.store, src.inst, null);
    defer allocator.free(ckp);
    const sig = try key_pair.sign(ckp, null);
    const pkg = zygos.migration.MigrationPackage{
        .signature = sig.toBytes(),
        .pub_key = key_pair.public_key.toBytes(),
        .state_data = @constCast(ckp),
    };
    try std.testing.expectError(
        error.CheckpointKindMismatch,
        mgr.verifyAndRestore(pkg, &src.store, src.inst),
    );
}

test "verifyAndRestore catches a re-signed tampered record by integrity" {
    const allocator = std.testing.allocator;

    var src: HandStore = undefined;
    try src.initInto(allocator, .{ .i32 = 5 });
    defer src.deinit(allocator);

    const seed: [32]u8 = @splat(0x66);
    const key_pair = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
    var trusted = zygos.migration.TrustedKeyStore.init(allocator);
    defer trusted.deinit();
    try trusted.addTrustedKey(key_pair.public_key.toBytes());

    var mgr = zygos.migration.MigrationManager.init(allocator);
    mgr.setTrustedKeyStore(&trusted);

    var pkg = try mgr.freezeAndSign(&src.store, src.inst, key_pair.secret_key.bytes);
    defer pkg.deinit(allocator);

    // Flip a payload byte and re-sign with the trusted key: the
    // Ed25519 layer passes, the record's own BLAKE3 layer must not.
    pkg.state_data[24] ^= 0xFF;
    const sig = try key_pair.sign(pkg.state_data, null);
    pkg.signature = sig.toBytes();

    try std.testing.expectError(
        error.CheckpointIntegrityMismatch,
        mgr.verifyAndRestore(pkg, &src.store, src.inst),
    );
}

test "freezeAndSign refuses a non-null GC reference in a global" {
    const allocator = std.testing.allocator;

    var dummy: u8 = 0;
    var src: HandStore = undefined;
    try src.initInto(allocator, .{ .structref = @ptrCast(&dummy) });
    defer src.deinit(allocator);

    const seed: [32]u8 = @splat(0x55);
    const key_pair = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
    var mgr = zygos.migration.MigrationManager.init(allocator);

    try std.testing.expectError(
        error.UnsupportedGcReferenceMigration,
        mgr.freezeAndSign(&src.store, src.inst, key_pair.secret_key.bytes),
    );
}

// ---------------------------------------------------------------------
// The migration key is mandatory on socket state export (TLS leak fix).
// ---------------------------------------------------------------------

test "socket migration export is encrypted under the mandatory key" {
    const allocator = std.testing.allocator;
    const key: [32]u8 = @splat(0x42);
    const wrong_key: [32]u8 = @splat(0x43);

    var socket = try zygos.async_net.AsyncSocket.init(allocator, .tcp);
    defer socket.deinit();
    socket.state = .connected;
    @memcpy(socket.read_buf[0..13], "Hello Client!");

    const blob = try socket.serializeMigration(allocator, key);
    defer allocator.free(blob);

    // The buffered payload never appears in the clear.
    try std.testing.expect(std.mem.indexOf(u8, blob, "Hello Client!") == null);

    const restored = try zygos.async_net.AsyncSocket.deserializeMigration(allocator, blob, null, key);
    defer restored.deinit();
    try std.testing.expectEqualStrings("Hello Client!", restored.read_buf[0..13]);

    try std.testing.expectError(
        error.DecryptionFailed,
        zygos.async_net.AsyncSocket.deserializeMigration(allocator, blob, null, wrong_key),
    );
}

test "socket migration export never carries TLS secrets in the clear" {
    const allocator = std.testing.allocator;
    const key: [32]u8 = @splat(0x44);

    var socket = try zygos.async_net.AsyncSocket.init(allocator, .tcp);
    defer socket.deinit();
    socket.state = .connected;

    const tls_conn = try allocator.create(zygos.async_net.TlsConnection);
    tls_conn.* = .{
        .allocator = allocator,
        .host = try allocator.dupe(u8, "zygos-target.corp.internal"),
        .active = true,
        .tls_client = null,
        .stream = null,
        .has_active_secrets = true,
        .secrets = .{
            .master_secret = @splat(0xAA),
            .client_write_key = @splat(0x11),
            .server_write_key = @splat(0x22),
            .client_write_iv = @splat(0x33),
            .server_write_iv = @splat(0x44),
        },
    };
    socket.tls_conn = tls_conn;

    const blob = try socket.serializeMigration(allocator, key);
    defer allocator.free(blob);

    // Neither the master secret nor the write keys appear anywhere in
    // the exported blob.
    const master: [48]u8 = @splat(0xAA);
    try std.testing.expect(std.mem.indexOf(u8, blob, &master) == null);
    const client_key: [32]u8 = @splat(0x11);
    try std.testing.expect(std.mem.indexOf(u8, blob, &client_key) == null);

    const restored = try zygos.async_net.AsyncSocket.deserializeMigration(allocator, blob, null, key);
    defer restored.deinit();
    try std.testing.expect(restored.tls_conn != null);
    try std.testing.expectEqualSlices(u8, &master, &restored.tls_conn.?.secrets.master_secret);
}

// ---------------------------------------------------------------------
// CLI driver machinery: identity, path channel, count packet.
// ---------------------------------------------------------------------

test "CLI migration identity is deterministic in the key" {
    const key: [32]u8 = @splat(0x21);
    const other: [32]u8 = @splat(0x22);

    const a1 = try cli_migration.deriveMigrationIdentity(key, .source);
    const a2 = try cli_migration.deriveMigrationIdentity(key, .source);
    try std.testing.expectEqualSlices(u8, &a1.public_key.toBytes(), &a2.public_key.toBytes());

    const b = try cli_migration.deriveMigrationIdentity(key, .destination);
    try std.testing.expect(!std.mem.eql(u8, &a1.public_key.toBytes(), &b.public_key.toBytes()));

    const c = try cli_migration.deriveMigrationIdentity(other, .source);
    try std.testing.expect(!std.mem.eql(u8, &a1.public_key.toBytes(), &c.public_key.toBytes()));
}

test "CLI migration key parsing requires exactly 64 hex chars" {
    const key = try cli_migration.parseMigrationKey(
        "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f",
    );
    try std.testing.expectEqual(@as(u8, 0x00), key[0]);
    try std.testing.expectEqual(@as(u8, 0x1f), key[31]);
    try std.testing.expectError(error.InvalidMigrationKey, cli_migration.parseMigrationKey("abcd"));
    try std.testing.expectError(error.InvalidMigrationKey, cli_migration.parseMigrationKey(
        "zz0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f",
    ));
}

const TempSocketDir = struct {
    tmp: ?std.testing.TmpDir = null,
    mkdtemp_buf: [108]u8 = @splat(0),
    has_mkdtemp: bool = false,
    sock_buf: [107]u8 = @splat(0),
    sock_len: usize = 0,

    extern "c" fn mkdtemp(template: [*:0]u8) ?[*:0]u8;

    fn create() !TempSocketDir {
        var self = TempSocketDir{};
        if (comptime builtin.os.tag == .linux) {
            const env_names = [_][*:0]const u8{ "XDG_RUNTIME_DIR", "TMPDIR" };
            for (env_names) |name| {
                const raw = std.c.getenv(name) orelse continue;
                var base: []const u8 = std.mem.span(raw);
                while (base.len > 0 and base[base.len - 1] == '/') {
                    base = base[0 .. base.len - 1];
                }
                if (base.len == 0) continue;
                const tmpl = std.fmt.bufPrint(self.mkdtemp_buf[0 .. self.mkdtemp_buf.len - 1], "{s}/zygos-XXXXXX", .{base}) catch continue;
                self.mkdtemp_buf[tmpl.len] = 0;
                if (tmpl.len + "/c.sock".len >= 108) continue;
                if (mkdtemp(@ptrCast(&self.mkdtemp_buf)) == null) continue;
                self.has_mkdtemp = true;
                errdefer _ = std.c.rmdir(@ptrCast(&self.mkdtemp_buf));
                const sock = try std.fmt.bufPrint(&self.sock_buf, "{s}/c.sock", .{tmpl});
                self.sock_len = sock.len;
                return self;
            }
        }
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        const dir_len = try tmp.dir.realPath(std.testing.io, &dir_buf);
        const sock = try std.fmt.bufPrint(&self.sock_buf, "{s}/c.sock", .{dir_buf[0..dir_len]});
        self.sock_len = sock.len;
        self.tmp = tmp;
        return self;
    }

    fn path(self: *const TempSocketDir) []const u8 {
        return self.sock_buf[0..self.sock_len];
    }

    fn deinit(self: *TempSocketDir) void {
        unlinkQuiet(self.path());
        if (comptime builtin.os.tag == .linux) {
            if (self.has_mkdtemp) {
                _ = std.c.rmdir(@ptrCast(&self.mkdtemp_buf));
                self.has_mkdtemp = false;
            }
        }
        if (self.tmp) |*t| {
            t.cleanup();
            self.tmp = null;
        }
    }
};

test "path channel carries the handshake and the connection count" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const channel_mod = zygos.vm.live_migration.migration_channel;
    const session_mod = zygos.vm.live_migration.migration_session;

    var sock_dir = try TempSocketDir.create();
    defer sock_dir.deinit();
    const path = sock_dir.path();
    try std.testing.expect(path.len < 108);
    unlinkQuiet(path);
    defer unlinkQuiet(path);

    var listener = try channel_mod.MigrationListener.listenAt(path);
    defer listener.deinit();

    // The listener is already bound, so connect completes from the
    // backlog and both sides can run sequentially in this thread: the
    // SEQPACKET channel queues each datagram.
    var out_channel = try channel_mod.MigrationChannel.connectTo(path);
    defer out_channel.deinit();
    var in_channel = try listener.accept();
    defer in_channel.deinit();

    const key: [32]u8 = @splat(0x31);
    var trust = try cli_migration.buildMigrationTrust(allocator, key);
    defer trust.deinit();

    const src_kp = try cli_migration.deriveMigrationIdentity(key, .source);
    const dst_kp = try cli_migration.deriveMigrationIdentity(key, .destination);

    const started = try session_mod.MigrationChannelSession.initSenderHello(src_kp);
    var sender = started.session;
    defer sender.deinit();
    try out_channel.sendPacket(std.mem.asBytes(&started.hello), null);

    var hello_buf: [512]u8 = undefined;
    const hello_bytes = try in_channel.receivePacket(&hello_buf);
    var hello: session_mod.HandshakeHello = undefined;
    @memcpy(std.mem.asBytes(&hello), hello_bytes[0..@sizeOf(session_mod.HandshakeHello)]);
    const accepted = try session_mod.MigrationChannelSession.acceptHandshake(dst_kp, &trust, hello);
    var receiver = accepted.session;
    defer receiver.deinit();
    try in_channel.sendPacket(std.mem.asBytes(&accepted.ack), null);

    var ack_buf: [512]u8 = undefined;
    const ack_bytes = try out_channel.receivePacket(&ack_buf);
    var ack: session_mod.HandshakeAck = undefined;
    @memcpy(std.mem.asBytes(&ack), ack_bytes[0..@sizeOf(session_mod.HandshakeAck)]);
    try sender.completeHandshake(ack, &trust);
    try std.testing.expect(sender.authenticated and receiver.authenticated);

    try channel_mod.sendConnectionCount(&sender, &out_channel, 3);
    try std.testing.expectEqual(@as(u32, 3), try channel_mod.receiveConnectionCount(&receiver, &in_channel));
}

// ---------------------------------------------------------------------
// Reconnect-with-state: the non-Linux CLI path, exercised on Linux
// through the same public driver functions the CLI dispatches to.
// ---------------------------------------------------------------------

const fd_t = std.posix.fd_t;

const LoopbackListener = struct {
    fd: fd_t,
    port: u16,

    const SockaddrIn = extern struct {
        family: u16 = 2,
        port: u16 = 0,
        addr: u32 = 0,
        zero: [8]u8 = @splat(0),
    };

    fn start() !LoopbackListener {
        const fd = std.c.socket(std.posix.AF.INET, std.posix.SOCK.STREAM, 0);
        if (fd < 0) return error.SocketFailed;
        errdefer _ = std.c.close(fd);
        var one: c_int = 1;
        _ = std.c.setsockopt(fd, std.posix.SOL.SOCKET, std.posix.SO.REUSEADDR, &one, @sizeOf(c_int));
        var sa = SockaddrIn{ .addr = 0x0100007f };
        if (std.c.bind(fd, @ptrCast(&sa), @sizeOf(SockaddrIn)) != 0) return error.BindFailed;
        if (std.c.listen(fd, 8) != 0) return error.ListenFailed;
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

    fn deinit(self: *LoopbackListener) void {
        _ = std.c.close(self.fd);
    }
};

/// A store holding a Preview2 context, mirroring the embedding the CLI
/// sets up for migration runs. Filled in place, never moved.
const P2Fixture = struct {
    el: zygos.async_net.EventLoop,
    fw: zygos.async_net.Firewall,
    store: vm.Store,
    p2: *zygos.preview2.Preview2Context,

    fn initInto(self: *P2Fixture, allocator: std.mem.Allocator) !void {
        self.el = zygos.async_net.EventLoop.init(allocator);
        self.fw = try zygos.async_net.Firewall.init(allocator, .{});
        self.store = vm.Store.init(allocator);
        const heap_p2 = try allocator.create(zygos.preview2.Preview2Context);
        heap_p2.* = zygos.preview2.Preview2Context.init(allocator, &self.el, &self.fw);
        self.store.wasi_ctx = heap_p2;
        self.store.wasi_ctx_owned = true;
        self.store.wasi_version = 2;
        self.p2 = heap_p2;
    }

    fn deinit(self: *P2Fixture) void {
        self.store.deinit();
        self.fw.deinit();
        self.el.deinit();
    }

    fn pushSocket(self: *P2Fixture, allocator: std.mem.Allocator, sock: *zygos.async_net.AsyncSocket, outbound: bool) !i32 {
        const res = try allocator.create(zygos.preview2.p2_sockets.SocketResource);
        res.* = .{
            .socket = sock,
            .event_loop = &self.el,
            .is_outbound = outbound,
            .registered_in_loop = false,
            .tenant_quota = null,
        };
        return self.p2.resources.pushTyped(
            zygos.preview2.p2_sockets.SocketResource,
            res,
            zygos.preview2.p2_sockets.socketDestructor,
        );
    }
};

test "reconnect path moves socket state to a new connection" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const key: [32]u8 = @splat(0x61);

    var listener = try LoopbackListener.start();
    defer listener.deinit();

    // Source: a connected socket with buffered state, held as a
    // Preview2 resource of the source store.
    var src_fx: P2Fixture = undefined;
    try src_fx.initInto(allocator);
    defer src_fx.deinit();

    const client = try zygos.async_net.AsyncSocket.init(allocator, .tcp);
    try client.connectWithTimeout("127.0.0.1", listener.port, 5000);
    const peer = try listener.accept();
    defer _ = std.c.close(peer);
    @memcpy(client.read_buf[0..7], "STATE42");
    _ = try src_fx.pushSocket(allocator, client, true);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(std.testing.io, &dir_buf);
    const path = try std.fs.path.join(allocator, &.{ dir_buf[0..dir_len], "reconnect.bin" });
    defer allocator.free(path);
    unlinkQuiet(path);
    defer unlinkQuiet(path);

    const moved = try cli_migration.migrateOutReconnect(allocator, &src_fx.store, path, key);
    try std.testing.expectEqual(@as(u32, 1), moved);

    // Destination: the state file is consumed, the socket is rebuilt
    // and reconnected to the recorded endpoint, and the adopted queue
    // holds it for the guest's matching connect call.
    var dst_fx: P2Fixture = undefined;
    try dst_fx.initInto(allocator);
    defer dst_fx.deinit();

    const adopted = try cli_migration.migrateInReconnect(allocator, &dst_fx.store, path, key);
    try std.testing.expectEqual(@as(u32, 1), adopted);
    try std.testing.expectEqual(@as(usize, 1), dst_fx.p2.adopted_sockets.items.len);

    // A connect to a different endpoint does not take the socket.
    try std.testing.expect(zygos.preview2.p2_socket_migration.takeAdoptedSocket(dst_fx.p2, "127.0.0.1", listener.port + 1) == null);
    try std.testing.expectEqual(@as(usize, 1), dst_fx.p2.adopted_sockets.items.len);

    const sock = zygos.preview2.p2_socket_migration.takeAdoptedSocket(dst_fx.p2, "127.0.0.1", listener.port) orelse
        return error.AdoptedSocketMissing;
    defer sock.deinit();
    try std.testing.expectEqualStrings("STATE42", sock.read_buf[0..7]);

    // The reconnect really happened: the listener sees a second,
    // distinct connection, and bytes written on the adopted socket
    // arrive on it.
    const peer2 = try listener.accept();
    defer _ = std.c.close(peer2);
    _ = try sock.write("BACK");
    var buf: [4]u8 = undefined;
    const n = std.c.read(peer2, &buf, buf.len);
    try std.testing.expectEqual(@as(isize, 4), n);
    try std.testing.expectEqualStrings("BACK", &buf);
}

test "reconnect path without the key is refused before any export" {
    const allocator = std.testing.allocator;
    var fx: P2Fixture = undefined;
    try fx.initInto(allocator);
    defer fx.deinit();

    // The producer gate is inherited: a null key never reaches the
    // serializer. (Exercised through the producer because the driver
    // itself takes the key as a value.)
    try std.testing.expectError(
        error.MigrationKeyRequired,
        zygos.preview2.p2_socket_migration.produceSocketDescriptors(allocator, &fx.store, null),
    );
}
