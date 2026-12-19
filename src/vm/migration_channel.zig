const std = @import("std");
const builtin = @import("builtin");
const live = @import("live_migration.zig");
const session_mod = @import("migration_session.zig");
const repair = @import("socket_repair.zig");

/// Inter-process transport for migration session packets.
///
/// The channel is a Unix `SOCK_SEQPACKET` socketpair: one datagram
/// carries exactly one session packet, byte for byte, so the session
/// wire format needs no framing of its own. A packet may carry one file
/// descriptor as `SCM_RIGHTS` ancillary data.
///
/// Descriptor discipline (the fd <-> session binding): a received
/// descriptor is PENDING. It is never adopted, read from or repaired
/// until the packet it arrived with has been verified by the
/// authenticated session; `bindPendingFd` is the only way to take
/// ownership, and it is the caller's duty to call it only after
/// verification. A pending descriptor that is never bound is closed by
/// the next receive or by `deinit`, so a forged or stray packet cannot
/// leak descriptors into the process nor smuggle one past the session.
pub const MigrationChannel = struct {
    fd: std.posix.fd_t,
    pending_fd: ?std.posix.fd_t = null,

    pub fn pair() ![2]MigrationChannel {
        if (builtin.os.tag != .linux) return error.MigrationChannelUnsupportedPlatform;
        var fds: [2]std.posix.fd_t = undefined;
        if (std.c.socketpair(@intCast(std.posix.AF.UNIX), @intCast(std.posix.SOCK.SEQPACKET), 0, &fds) != 0) {
            return error.MigrationChannelFailed;
        }
        return .{
            .{ .fd = fds[0] },
            .{ .fd = fds[1] },
        };
    }

    pub fn deinit(self: *MigrationChannel) void {
        self.closePending();
        closeFd(self.fd);
    }

    pub fn closePending(self: *MigrationChannel) void {
        if (self.pending_fd) |pending| {
            closeFd(pending);
            self.pending_fd = null;
        }
    }

    pub fn pendingFd(self: *const MigrationChannel) ?std.posix.fd_t {
        return self.pending_fd;
    }

    /// Takes ownership of the pending descriptor. Call only after the
    /// packet it arrived with has been verified by the session.
    pub fn bindPendingFd(self: *MigrationChannel) !std.posix.fd_t {
        const pending = self.pending_fd orelse return error.NoPendingDescriptor;
        self.pending_fd = null;
        return pending;
    }

    /// Sends one session packet as a single datagram, optionally with a
    /// descriptor attached. The descriptor is duplicated by the kernel;
    /// the caller keeps ownership of its own copy.
    pub fn sendPacket(self: *MigrationChannel, packet: []const u8, attach_fd: ?std.posix.fd_t) !void {
        if (builtin.os.tag != .linux) return error.MigrationChannelUnsupportedPlatform;
        var iov = std.c.iovec_const{ .base = packet.ptr, .len = packet.len };
        var msg: std.c.msghdr_const = std.mem.zeroes(std.c.msghdr_const);
        msg.iov = @ptrCast(&iov);
        msg.iovlen = 1;

        var control: [cmsgSpace(@sizeOf(std.posix.fd_t))]u8 align(@alignOf(std.c.cmsghdr)) = @splat(0);
        if (attach_fd) |attach| {
            msg.control = &control;
            msg.controllen = control.len;
            const cmsg: *std.c.cmsghdr = @ptrCast(@alignCast(&control));
            cmsg.level = @intCast(std.posix.SOL.SOCKET);
            cmsg.type = 0x01; // SCM_RIGHTS
            cmsg.len = cmsgLen(@sizeOf(std.posix.fd_t));
            const data_ptr: *std.posix.fd_t = @ptrFromInt(@intFromPtr(&control) + cmsgAlign(@sizeOf(std.c.cmsghdr)));
            data_ptr.* = attach;
        }

        const sent = std.c.sendmsg(self.fd, &msg, MSG_NOSIGNAL_FLAG);
        if (sent < 0) return error.MigrationChannelFailed;
        if (sent != packet.len) return error.MigrationChannelFailed;
    }

    /// Receives one session packet into `buf` and returns it. Any
    /// descriptor attached to the datagram becomes the pending
    /// descriptor, replacing (closing) the previous one. The packet is
    /// NOT authenticated by this call; see the type-level discipline.
    pub fn receivePacket(self: *MigrationChannel, buf: []u8) ![]const u8 {
        if (builtin.os.tag != .linux) return error.MigrationChannelUnsupportedPlatform;
        self.closePending();

        var iov = std.c.iovec{ .base = buf.ptr, .len = buf.len };
        var control: [cmsgSpace(@sizeOf(std.posix.fd_t))]u8 align(@alignOf(std.c.cmsghdr)) = @splat(0);
        var msg: std.c.msghdr = std.mem.zeroes(std.c.msghdr);
        msg.iov = @ptrCast(&iov);
        msg.iovlen = 1;
        msg.control = &control;
        msg.controllen = control.len;

        const n = std.c.recvmsg(self.fd, &msg, 0);
        if (n < 0) return error.MigrationChannelFailed;
        if (msg.flags & MSG_TRUNC_FLAG != 0) return error.PacketTooLarge;
        if (msg.flags & MSG_CTRUNC_FLAG != 0) return error.PacketTooLarge;

        if (msg.controllen >= cmsgLen(0)) {
            const cmsg: *const std.c.cmsghdr = @ptrCast(@alignCast(&control));
            if (cmsg.level == std.posix.SOL.SOCKET and cmsg.type == 0x01 and cmsg.len >= cmsgLen(@sizeOf(std.posix.fd_t))) {
                const data_ptr: *const std.posix.fd_t = @ptrFromInt(@intFromPtr(&control) + cmsgAlign(@sizeOf(std.c.cmsghdr)));
                self.pending_fd = data_ptr.*;
            }
        }
        return buf[0..@intCast(n)];
    }
};

fn closeFd(fd: std.posix.fd_t) void {
    _ = std.c.close(fd);
}

const MSG_NOSIGNAL_FLAG: i32 = 0x4000;
const MSG_TRUNC_FLAG: u32 = 0x20;
const MSG_CTRUNC_FLAG: u32 = 0x8;

fn cmsgAlign(len: usize) usize {
    const alignment: usize = @sizeOf(usize);
    return (len + alignment - 1) & ~(alignment - 1);
}

fn cmsgLen(data_len: usize) usize {
    return cmsgAlign(@sizeOf(std.c.cmsghdr)) + data_len;
}

fn cmsgSpace(data_len: usize) usize {
    return cmsgAlign(@sizeOf(std.c.cmsghdr)) + cmsgAlign(data_len);
}

/// Source side of a connection migration: seals the canonical empty
/// handoff packet under the authenticated session, sends it over the
/// channel with the connection's descriptor attached, and freezes the
/// source socket in repair mode so that closing it (or exiting the
/// process) tears nothing down at the peer. The connection state itself
/// is not in the packet: it never leaves the kernel, and the
/// destination extracts it from the adopted descriptor.
///
/// On error after the freeze the socket stays in repair mode; call
/// `socket_repair.exitRepair` to resume it locally.
pub fn migrateConnectionOut(
    session: *session_mod.MigrationChannelSession,
    channel: *MigrationChannel,
    fd: std.posix.fd_t,
) !void {
    if (builtin.os.tag != .linux) return error.MigrationChannelUnsupportedPlatform;
    try repair.enterRepair(fd);
    var packet_buf: [512]u8 = undefined;
    const packet = try session.sealFastHandoffInto(&packet_buf, &live.EMPTY_HANDOFF_DELTA, .{});
    try channel.sendPacket(packet, fd);
}

/// Destination side of a connection migration: receives one packet,
/// verifies it against the authenticated session, and only then adopts
/// the attached descriptor, extracts the connection state from it,
/// closes it in repair mode (silent) and rebuilds the connection on a
/// fresh local socket. Returns the live descriptor, owned by the
/// caller. The session packet is consumed (its sequence advances) only
/// after the connection stands rebuilt; a packet that fails
/// verification never releases its descriptor.
pub fn migrateConnectionIn(
    session: *session_mod.MigrationChannelSession,
    channel: *MigrationChannel,
    allocator: std.mem.Allocator,
) !std.posix.fd_t {
    if (builtin.os.tag != .linux) return error.MigrationChannelUnsupportedPlatform;
    var packet_buf: [512]u8 = undefined;
    const packet = try channel.receivePacket(&packet_buf);
    if (channel.pendingFd() == null) return error.NoPendingDescriptor;

    const opened = try session.openFastHandoff(packet);

    const adopted = try channel.bindPendingFd();
    var state = repair.extractState(allocator, adopted) catch |err| {
        closeFd(adopted);
        return err;
    };
    defer state.deinit(allocator);
    // The adopted descriptor still has the socket in repair mode:
    // closing it is the silent teardown of the source endpoint. From
    // here the extracted state is the only copy of the connection.
    closeFd(adopted);

    const live_fd = try repair.restoreConnection(&state);
    session.expected_rx_seq = opened.header.seq + 1;
    return live_fd;
}
