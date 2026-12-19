const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const live = zygos.vm.live_migration;
const repair = live.socket_repair;
const channel_mod = live.migration_channel;
const session_mod = live.migration_session;

const fd_t = std.posix.fd_t;
const AF_INET: u16 = 2;
const MSG_NOSIGNAL_FLAG: i32 = 0x4000;
const MSG_DONTWAIT_FLAG: i32 = 0x40;

const SockaddrIn = extern struct {
    family: u16,
    port: u16,
    addr: u32,
    zero: [8]u8 = @splat(0),
};

fn closeFd(fd: fd_t) void {
    _ = std.c.close(fd);
}

fn pat(i: usize) u8 {
    return @truncate((i *% 2654435761) >> 13);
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

/// Reads exactly `buf.len` bytes, waiting with poll slices until the
/// deadline. A peer close before the buffer fills is an error, never a
/// short read.
fn readExactPoll(fd: fd_t, buf: []u8, timeout_ms: i32) !void {
    var filled: usize = 0;
    var waited: i32 = 0;
    while (filled < buf.len) {
        var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = try std.posix.poll(&pfd, 250);
        if (ready == 0) {
            waited += 250;
            if (waited >= timeout_ms) return error.TestTimeout;
            continue;
        }
        const n = try readSome(fd, buf[filled..]);
        if (n == 0) return error.PeerClosed;
        filled += n;
    }
}

fn expectNoEof(fd: fd_t) !void {
    var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = try std.posix.poll(&pfd, 0);
    if (ready == 0) return;
    var byte: [1]u8 = undefined;
    const n = std.c.recv(fd, &byte, 1, MSG_DONTWAIT_FLAG);
    if (n < 0) return;
    if (n == 0) return error.UnexpectedEof;
    return error.UnexpectedData;
}

/// Like expectNoEof, but tolerates buffered stream data: peeks without
/// consuming. Only an actual end-of-stream fails.
fn expectNoEofPeek(fd: fd_t) !void {
    var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
    const ready = try std.posix.poll(&pfd, 0);
    if (ready == 0) return;
    var byte: [1]u8 = undefined;
    const n = std.c.recv(fd, &byte, 1, MSG_DONTWAIT_FLAG | 0x2); // MSG_PEEK
    if (n == 0) return error.UnexpectedEof;
}

fn setSockoptInt(fd: fd_t, level: i32, optname: u32, value: i32) !void {
    if (std.c.setsockopt(fd, level, optname, @ptrCast(&value), @sizeOf(i32)) != 0) {
        return error.SockoptFailed;
    }
}

const ConnectedPair = struct {
    listener: fd_t,
    peer: fd_t,
    endpoint: fd_t,

    fn closeAll(self: *ConnectedPair) void {
        closeFd(self.listener);
        closeFd(self.peer);
        closeFd(self.endpoint);
    }
};

fn socketTcp() !fd_t {
    const fd = std.c.socket(AF_INET, 1 | 0o2000000, 6); // SOCK_STREAM | SOCK_CLOEXEC, IPPROTO_TCP
    if (fd < 0) return error.SocketFailed;
    return fd;
}

fn makeConnectedPair(small_buffers: bool) !ConnectedPair {
    const listener = try socketTcp();
    errdefer closeFd(listener);
    if (small_buffers) try setSockoptInt(listener, 1, 8, 4096); // SO_RCVBUF

    var addr = SockaddrIn{ .family = AF_INET, .port = 0, .addr = 0x0100007f };
    if (std.c.bind(listener, @ptrCast(&addr), @sizeOf(SockaddrIn)) != 0) return error.BindFailed;
    if (std.c.listen(listener, 4) != 0) return error.ListenFailed;
    var bound_len: std.posix.socklen_t = @sizeOf(SockaddrIn);
    if (std.c.getsockname(listener, @ptrCast(&addr), &bound_len) != 0) return error.SockoptFailed;

    const peer = try socketTcp();
    errdefer closeFd(peer);
    if (small_buffers) try setSockoptInt(peer, 1, 8, 4096); // SO_RCVBUF
    if (std.c.connect(peer, @ptrCast(&addr), @sizeOf(SockaddrIn)) != 0) return error.ConnectFailed;

    const endpoint = std.c.accept(listener, null, null);
    if (endpoint < 0) return error.AcceptFailed;
    if (small_buffers) try setSockoptInt(endpoint, 1, 7, 4096); // SO_SNDBUF
    return .{ .listener = listener, .peer = peer, .endpoint = endpoint };
}

/// Sends the pattern on `fd` until the kernel refuses more, returning
/// how many bytes were accepted into the send queue.
fn stageSendQueue(fd: fd_t) !usize {
    const flags = std.c.fcntl(fd, 3); // F_GETFL
    if (flags < 0) return error.SockoptFailed;
    if (std.c.fcntl(fd, 4, flags | 0o4000) != 0) return error.SockoptFailed; // F_SETFL, O_NONBLOCK
    defer _ = std.c.fcntl(fd, 4, flags);

    var total: usize = 0;
    var chunk: [8192]u8 = undefined;
    while (true) {
        for (&chunk, 0..) |*b, i| b.* = pat(total + i);
        const n = std.c.send(fd, &chunk, chunk.len, MSG_DONTWAIT_FLAG | MSG_NOSIGNAL_FLAG);
        if (n < 0) break; // WouldBlock: the queue is full
        if (n == 0) break;
        total += @intCast(n);
    }
    return total;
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

fn countOpenFds() !usize {
    const dir = std.c.opendir("/proc/self/fd") orelse return error.ProcFdUnavailable;
    defer _ = std.c.closedir(dir);
    var n: usize = 0;
    while (std.c.readdir(dir)) |_| n += 1;
    return n;
}

test "empty handoff delta applies as a no-op" {
    var heap: [8192]u8 = @splat(0xAB);
    try live.MemoryDeltaCompressor.applyDeltaInPlace(&heap, &live.EMPTY_HANDOFF_DELTA);
    try std.testing.expectEqualSlices(u8, &@as([8192]u8, @splat(0xAB)), &heap);
}

test "channel descriptor stays pending until the session verifies its packet" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var pair = try makeSessionPair(allocator);
    defer pair.sender.deinit();
    defer pair.receiver.deinit();
    var attacker = try makeSessionPair(allocator);
    defer attacker.sender.deinit();
    defer attacker.receiver.deinit();

    var channels = try channel_mod.MigrationChannel.pair();
    defer channels[0].deinit();
    defer channels[1].deinit();

    var pair_fds: [2]fd_t = undefined;
    if (std.c.socketpair(@intCast(std.posix.AF.UNIX), @intCast(std.posix.SOCK.STREAM), 0, &pair_fds) != 0) {
        return error.SocketPairFailed;
    }
    defer closeFd(pair_fds[0]);
    defer closeFd(pair_fds[1]);

    const fd_count_before = try countOpenFds();

    // Forged packet: valid format, sealed under the wrong session key,
    // carrying a real descriptor.
    var pkt_buf: [512]u8 = undefined;
    const forged = try attacker.sender.sealFastHandoffInto(&pkt_buf, &live.EMPTY_HANDOFF_DELTA, .{});
    try channels[0].sendPacket(forged, pair_fds[0]);

    var recv_buf: [512]u8 = undefined;
    const got = try channels[1].receivePacket(&recv_buf);
    try std.testing.expectEqualSlices(u8, forged, got);
    try std.testing.expect(channels[1].pendingFd() != null);
    // The real session refuses it, and the descriptor stays pending.
    try std.testing.expectError(error.CryptographicSignatureMismatch, pair.receiver.openFastHandoff(got));
    try std.testing.expect(channels[1].pendingFd() != null);

    // A valid packet replaces the pending descriptor; the forged one is
    // closed by the channel, not leaked and never adopted.
    const valid = try pair.sender.sealFastHandoffInto(&pkt_buf, &live.EMPTY_HANDOFF_DELTA, .{});
    try channels[0].sendPacket(valid, pair_fds[1]);
    const got2 = try channels[1].receivePacket(&recv_buf);
    _ = try pair.receiver.openFastHandoff(got2);
    const bound = try channels[1].bindPendingFd();
    // The bound descriptor is the mate of pair_fds[0]: bytes written to
    // pair_fds[0] arrive on it. The forged copy (of pair_fds[0] itself)
    // could never show this.
    try writeAll(pair_fds[0], "Z");
    var one: [1]u8 = undefined;
    try readExactPoll(bound, &one, 5000);
    try std.testing.expectEqual(@as(u8, 'Z'), one[0]);
    closeFd(bound);

    try std.testing.expectEqual(fd_count_before, try countOpenFds());
}

test "repair extraction reads a live connection without disturbing it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var pair = try makeConnectedPair(false);
    defer pair.closeAll();

    try writeAll(pair.peer, "UNREAD-PRE");
    var pattern: [100]u8 = undefined;
    for (&pattern, 0..) |*b, i| b.* = pat(i);
    try writeAll(pair.endpoint, &pattern);
    var read_back: [100]u8 = undefined;
    try readExactPoll(pair.peer, &read_back, 5000);
    try std.testing.expectEqualSlices(u8, &pattern, &read_back);

    var state = repair.extractState(allocator, pair.endpoint) catch |err| switch (err) {
        error.TcpRepairPermissionDenied => return error.SkipZigTest,
        else => return err,
    };
    defer state.deinit(allocator);
    // Everything the peer sent and the endpoint has not read is in the
    // receive queue; the send queue is empty because the peer already
    // acknowledged the pattern. Extraction consumed nothing.
    try std.testing.expectEqualSlices(u8, "UNREAD-PRE", state.recv_queue.bytes);
    try std.testing.expectEqual(@as(usize, 0), state.send_queue.bytes.len);
    var self_addr: SockaddrIn = undefined;
    var self_len: std.posix.socklen_t = @sizeOf(SockaddrIn);
    try std.testing.expectEqual(0, std.c.getsockname(pair.endpoint, @ptrCast(&self_addr), &self_len));
    try std.testing.expectEqual(std.mem.bigToNative(u16, self_addr.port), state.descriptor.local_port);
    var peer_addr: SockaddrIn = undefined;
    var peer_len: std.posix.socklen_t = @sizeOf(SockaddrIn);
    try std.testing.expectEqual(0, std.c.getsockname(pair.peer, @ptrCast(&peer_addr), &peer_len));
    try std.testing.expectEqual(std.mem.bigToNative(u16, peer_addr.port), state.descriptor.remote_port);

    try repair.exitRepair(pair.endpoint);
    var ubuf: [10]u8 = undefined;
    try readExactPoll(pair.endpoint, &ubuf, 5000);
    try std.testing.expectEqualSlices(u8, "UNREAD-PRE", &ubuf);
}

test "repair restore rebuilds the connection on a fresh socket" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const pair = try makeConnectedPair(true);
    defer closeFd(pair.listener);
    defer closeFd(pair.peer);

    try writeAll(pair.endpoint, "HELLO-BEFORE");
    var hello: [12]u8 = undefined;
    try readExactPoll(pair.peer, &hello, 5000);
    try std.testing.expectEqualSlices(u8, "HELLO-BEFORE", &hello);

    try writeAll(pair.peer, "UNREAD-PRE");
    const sent_total = try stageSendQueue(pair.endpoint);
    try std.testing.expect(sent_total > 0);

    var state = repair.extractState(allocator, pair.endpoint) catch |err| switch (err) {
        error.TcpRepairPermissionDenied => {
            closeFd(pair.endpoint);
            return error.SkipZigTest;
        },
        else => return err,
    };
    defer state.deinit(allocator);
    // The original endpoint disappears in repair mode: no FIN, no RST.
    closeFd(pair.endpoint);

    const restored = try repair.restoreConnection(&state);

    var ubuf: [10]u8 = undefined;
    try readExactPoll(restored, &ubuf, 5000);
    try std.testing.expectEqualSlices(u8, "UNREAD-PRE", &ubuf);

    // The staged pattern reaches the peer whole and in order; the part
    // the peer had not acknowledged arrives by retransmission.
    var received: usize = 0;
    var buf: [8192]u8 = undefined;
    while (received < sent_total) {
        const want = @min(buf.len, sent_total - received);
        try readExactPoll(pair.peer, buf[0..want], 30000);
        for (buf[0..want], 0..) |b, i| {
            try std.testing.expectEqual(pat(received + i), b);
        }
        received += want;
    }

    try expectNoEof(pair.peer);
    try writeAll(restored, "AFTER-FROM-B");
    var after: [12]u8 = undefined;
    try readExactPoll(pair.peer, &after, 5000);
    try std.testing.expectEqualSlices(u8, "AFTER-FROM-B", &after);

    try writeAll(pair.peer, "POST-MIGRATION");
    var post: [14]u8 = undefined;
    try readExactPoll(restored, &post, 5000);
    try std.testing.expectEqualSlices(u8, "POST-MIGRATION", &post);

    // Only the restored socket's own close ends the connection.
    try expectNoEof(pair.peer);
    closeFd(restored);
    var pfd = [_]std.posix.pollfd{.{ .fd = pair.peer, .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&pfd, 5000));
    var eof_buf: [1]u8 = undefined;
    const n = try readSome(pair.peer, &eof_buf);
    try std.testing.expectEqual(@as(usize, 0), n);
}

test "restore validates the descriptor before touching the kernel" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var empty_send = try allocator.alloc(u8, 0);
    var empty_recv = try allocator.alloc(u8, 0);
    var state = repair.ConnectionState{
        .descriptor = .{
            .fd = -1,
            .family = 2,
            .socket_type = 2,
            .local_port = 40000,
            .remote_port = 40001,
            .local_addr = @splat(0),
            .remote_addr = @splat(0),
            .tcp_state = 1,
            .rx_seq_num = 0,
            .tx_seq_num = 0,
            .so_reuseaddr = false,
            .tcp_nodelay = false,
        },
        .window = .{ .snd_wl1 = 0, .snd_wnd = 0, .max_window = 0, .rcv_wnd = 0, .rcv_wup = 0 },
        .send_queue = .{ .seq_tail = 0, .bytes = empty_send },
        .recv_queue = .{ .seq_tail = 0, .bytes = empty_recv },
    };
    defer state.deinit(allocator);
    empty_send = &.{};
    empty_recv = &.{};

    try std.testing.expectError(error.UnsupportedSocketType, repair.restoreConnection(&state));
    state.descriptor.socket_type = 1;
    state.descriptor.tcp_state = 2;
    try std.testing.expectError(error.UnsupportedTcpState, repair.restoreConnection(&state));
    state.descriptor.tcp_state = 1;
    state.descriptor.family = 99;
    try std.testing.expectError(error.UnsupportedAddressFamily, repair.restoreConnection(&state));
}

// ---------------------------------------------------------------------
// Three-process discriminating case: the peer never observes the
// migration. Process A owns one end of a connection with the peer (the
// test process); A's endpoint migrates into process B over the
// authenticated session channel; the peer keeps talking on the same
// connection.
// ---------------------------------------------------------------------

fn makePipe() ![2]fd_t {
    var fds: [2]fd_t = undefined;
    if (std.c.pipe(&fds) != 0) return error.PipeFailed;
    return fds;
}

fn pipeWrite(fd: fd_t, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const n = std.c.write(fd, bytes[offset..].ptr, bytes.len - offset);
        if (n <= 0) return error.PipeFailed;
        offset += @intCast(n);
    }
}

fn waitBytes(fd: fd_t, buf: []u8, timeout_ms: i32) !void {
    var filled: usize = 0;
    var waited: i32 = 0;
    while (filled < buf.len) {
        var pfd = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const ready = try std.posix.poll(&pfd, 250);
        if (ready == 0) {
            waited += 250;
            if (waited >= timeout_ms) return error.TestTimeout;
            continue;
        }
        const n = std.c.read(fd, buf[filled..].ptr, buf.len - filled);
        if (n == 0) return error.PeerClosed;
        if (n < 0) return error.PipeFailed;
        filled += @intCast(n);
    }
}

fn waitByte(fd: fd_t, timeout_ms: i32) !u8 {
    var b: [1]u8 = undefined;
    try waitBytes(fd, &b, timeout_ms);
    return b[0];
}

fn waitChild(pid: std.posix.pid_t, timeout_ms: i32) !u8 {
    var waited: i32 = 0;
    while (true) {
        var status: i32 = 0;
        const w = std.c.waitpid(pid, &status, 1); // WNOHANG
        if (w == pid) {
            if ((status & 0x7f) != 0) return error.ChildSignalled;
            return @intCast((status >> 8) & 0xff);
        }
        if (waited >= timeout_ms) {
            std.posix.kill(pid, .KILL) catch {};
            var st2: i32 = 0;
            _ = std.c.waitpid(pid, &st2, 0);
            return error.TestTimeout;
        }
        var no_fds = [_]std.posix.pollfd{};
        _ = std.posix.poll(&no_fds, 10) catch {};
        waited += 10;
    }
}

const SourceArgs = struct {
    endpoint: fd_t,
    channel: channel_mod.MigrationChannel,
    session: session_mod.MigrationChannelSession,
    cmd: fd_t,
    sts: fd_t,
};

fn childSource(args: SourceArgs) noreturn {
    var session = args.session;
    var channel = args.channel;
    const fail = struct {
        fn call(sts: fd_t) noreturn {
            pipeWrite(sts, "E") catch {};
            std.c.exit(3);
        }
    }.call;
    writeAll(args.endpoint, "HELLO-BEFORE") catch fail(args.sts);
    pipeWrite(args.sts, "h") catch fail(args.sts);
    if ((waitByte(args.cmd, 30000) catch fail(args.sts)) != 's') fail(args.sts);
    const sent_total = stageSendQueue(args.endpoint) catch fail(args.sts);
    var count_buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &count_buf, sent_total, .little);
    pipeWrite(args.sts, &count_buf) catch fail(args.sts);
    pipeWrite(args.sts, "S") catch fail(args.sts);
    if ((waitByte(args.cmd, 30000) catch fail(args.sts)) != 'm') fail(args.sts);
    channel_mod.migrateConnectionOut(&session, &channel, args.endpoint) catch fail(args.sts);
    pipeWrite(args.sts, "M") catch fail(args.sts);
    // The driver froze the endpoint in repair mode; exiting closes it
    // silently, exactly like a migrated-away process disappearing.
    std.c.exit(0);
}

const DestArgs = struct {
    channel: channel_mod.MigrationChannel,
    session: session_mod.MigrationChannelSession,
    cmd: fd_t,
    sts: fd_t,
    /// The destination inherited a copy of the source endpoint from the
    /// fork; it must close it before the restore, or the original
    /// socket still owns the connection's local address.
    stray_endpoint: fd_t,
};

fn childDest(args: DestArgs) noreturn {
    var session = args.session;
    var channel = args.channel;
    closeFd(args.stray_endpoint);
    const fail = struct {
        fn call(sts: fd_t) noreturn {
            pipeWrite(sts, "E") catch {};
            std.c.exit(3);
        }
    }.call;
    if ((waitByte(args.cmd, 60000) catch fail(args.sts)) != 'g') fail(args.sts);
    const live_fd = channel_mod.migrateConnectionIn(&session, &channel, std.heap.page_allocator) catch fail(args.sts);
    pipeWrite(args.sts, "G") catch fail(args.sts);
    var ubuf: [10]u8 = undefined;
    readExactPoll(live_fd, &ubuf, 30000) catch fail(args.sts);
    if (!std.mem.eql(u8, &ubuf, "UNREAD-PRE")) fail(args.sts);
    pipeWrite(args.sts, "u") catch fail(args.sts);
    writeAll(live_fd, "AFTER-FROM-B") catch fail(args.sts);
    pipeWrite(args.sts, "a") catch fail(args.sts);
    var post: [14]u8 = undefined;
    readExactPoll(live_fd, &post, 30000) catch fail(args.sts);
    if (!std.mem.eql(u8, &post, "POST-MIGRATION")) fail(args.sts);
    pipeWrite(args.sts, "p") catch fail(args.sts);
    if ((waitByte(args.cmd, 30000) catch fail(args.sts)) != 'x') fail(args.sts);
    closeFd(live_fd);
    pipeWrite(args.sts, "x") catch fail(args.sts);
    std.c.exit(0);
}

test "connection migrates between processes without the peer noticing" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    const pair = try makeConnectedPair(true);
    defer closeFd(pair.listener);
    defer closeFd(pair.peer);

    var sessions = try makeSessionPair(allocator);
    defer sessions.sender.deinit();
    defer sessions.receiver.deinit();

    const channels = try channel_mod.MigrationChannel.pair();
    const a_cmd = try makePipe();
    const a_sts = try makePipe();
    const b_cmd = try makePipe();
    const b_sts = try makePipe();

    // Fork the destination first; it waits for its start byte.
    const pid_b = std.c.fork();
    if (pid_b < 0) return error.ForkFailed;
    if (pid_b == 0) {
        childDest(.{
            .channel = channels[1],
            .session = sessions.receiver,
            .cmd = b_cmd[0],
            .sts = b_sts[1],
            .stray_endpoint = pair.endpoint,
        });
    }
    // Fork the source.
    const pid_a = std.c.fork();
    if (pid_a < 0) return error.ForkFailed;
    if (pid_a == 0) {
        childSource(.{
            .endpoint = pair.endpoint,
            .channel = channels[0],
            .session = sessions.sender,
            .cmd = a_cmd[0],
            .sts = a_sts[1],
        });
    }
    // The parent keeps only its own ends.
    closeFd(pair.endpoint);
    closeFd(channels[0].fd);
    closeFd(channels[1].fd);
    closeFd(a_cmd[0]);
    closeFd(a_sts[1]);
    closeFd(b_cmd[0]);
    closeFd(b_sts[1]);
    defer closeFd(a_cmd[1]);
    defer closeFd(a_sts[0]);
    defer closeFd(b_cmd[1]);
    defer closeFd(b_sts[0]);

    // A greets; the peer answers into A's receive queue, unread.
    try std.testing.expectEqual(@as(u8, 'h'), try waitByte(a_sts[0], 15000));
    var hello: [12]u8 = undefined;
    try readExactPoll(pair.peer, &hello, 5000);
    try std.testing.expectEqualSlices(u8, "HELLO-BEFORE", &hello);
    try writeAll(pair.peer, "UNREAD-PRE");

    // A stages its send queue and reports the byte count.
    try pipeWrite(a_cmd[1], "s");
    var count_buf: [8]u8 = undefined;
    try waitBytes(a_sts[0], &count_buf, 15000);
    const sent_total = std.mem.readInt(u64, &count_buf, .little);
    try std.testing.expect(sent_total > 0);
    try std.testing.expectEqual(@as(u8, 'S'), try waitByte(a_sts[0], 15000));

    // A migrates out and disappears.
    try pipeWrite(a_cmd[1], "m");
    const m_status = try waitByte(a_sts[0], 15000);
    if (m_status == 'E') {
        // Without CAP_NET_ADMIN the source cannot enter repair mode;
        // that is an environment limit, not a product failure.
        try pipeWrite(b_cmd[1], "x");
        _ = try waitChild(pid_a, 15000);
        _ = waitChild(pid_b, 15000) catch {};
        if (std.os.linux.getuid() != 0) return error.SkipZigTest;
        return error.SourceMigrationFailed;
    }
    try std.testing.expectEqual(@as(u8, 'M'), m_status);
    try std.testing.expectEqual(@as(u8, 0), try waitChild(pid_a, 15000));
    // A is gone; the peer's kernel holds the transmitted pattern prefix
    // (buffered data is fine) but must not have seen the connection end.
    try expectNoEofPeek(pair.peer);

    // B adopts the connection and rebuilds it.
    try pipeWrite(b_cmd[1], "g");
    try std.testing.expectEqual(@as(u8, 'G'), try waitByte(b_sts[0], 30000));

    // The whole staged pattern arrives at the peer, in order.
    var received: usize = 0;
    var buf: [8192]u8 = undefined;
    while (received < sent_total) {
        const want = @min(buf.len, sent_total - received);
        try readExactPoll(pair.peer, buf[0..want], 60000);
        for (buf[0..want], 0..) |b, i| {
            try std.testing.expectEqual(pat(received + i), b);
        }
        received += want;
    }
    var after: [12]u8 = undefined;
    try readExactPoll(pair.peer, &after, 15000);
    try std.testing.expectEqualSlices(u8, "AFTER-FROM-B", &after);
    try expectNoEof(pair.peer);

    // The peer's next bytes land in B.
    try writeAll(pair.peer, "POST-MIGRATION");
    var sts_buf: [3]u8 = undefined;
    try waitBytes(b_sts[0], &sts_buf, 30000);
    try std.testing.expectEqualSlices(u8, "uap", &sts_buf);

    // Only B's own close ends the connection for the peer.
    try pipeWrite(b_cmd[1], "x");
    try std.testing.expectEqual(@as(u8, 'x'), try waitByte(b_sts[0], 15000));
    try std.testing.expectEqual(@as(u8, 0), try waitChild(pid_b, 15000));
    var pfd = [_]std.posix.pollfd{.{ .fd = pair.peer, .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&pfd, 5000));
    var eof_buf: [1]u8 = undefined;
    const n = try readSome(pair.peer, &eof_buf);
    try std.testing.expectEqual(@as(usize, 0), n);
}
