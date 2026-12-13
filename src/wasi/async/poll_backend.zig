//! async/poll_backend.zig - Cross-platform descriptor polling (WSAPoll / io_uring / epoll / poll)
const std = @import("std");
const builtin = @import("builtin");
const os = @import("os.zig");
const wasi_io_uring = @import("../../wasi_io_uring.zig");

const is_unsupported = os.is_unsupported;
const closeSocket = os.closeSocket;
const WasiIoUringReactor = wasi_io_uring.WasiIoUringReactor;

pub fn pollDescriptorsBackend(
    allocator: std.mem.Allocator,
    io_uring_opt: *?WasiIoUringReactor,
    fds: []const std.posix.socket_t,
    want_read: []const bool,
    want_write: []const bool,
    revents_out: []u8,
    timeout_ms: i32,
) !usize {
    if (comptime is_unsupported) return error.Unsupported;
    if (fds.len == 0 or fds.len != want_read.len or fds.len != want_write.len or fds.len > revents_out.len) {
        return 0;
    }
    @memset(revents_out[0..fds.len], 0);

    if (comptime builtin.os.tag == .windows) {
        var pfds = try allocator.alloc(os.WSAPOLLFD, fds.len);
        defer allocator.free(pfds);
        for (fds, want_read, want_write, 0..) |fd, r, w, i| {
            var ev: i16 = 0;
            if (r) ev |= os.WIN_POLLRDNORM;
            if (w) ev |= os.WIN_POLLWRNORM;
            pfds[i] = .{ .fd = fd, .events = ev, .revents = 0 };
        }
        const ready = os.WSAPoll(pfds.ptr, @intCast(pfds.len), timeout_ms);
        if (ready <= 0) return 0;
        var ready_count: usize = 0;
        for (pfds, 0..) |pfd, i| {
            var mask: u8 = 0;
            if ((pfd.revents & os.WIN_POLLRDNORM) != 0) mask |= 1;
            if ((pfd.revents & os.WIN_POLLWRNORM) != 0) mask |= 2;
            if ((pfd.revents & (os.WIN_POLLERR | os.WIN_POLLHUP | os.WIN_POLLNVAL)) != 0) mask |= 4;
            revents_out[i] = mask;
            if (mask != 0) ready_count += 1;
        }
        return ready_count;
    } else if (comptime builtin.os.tag == .linux) {
        if (io_uring_opt.*) |*uring| {
            if (uring.is_kernel_uring) {
                const masks = try allocator.alloc(u32, fds.len);
                defer allocator.free(masks);
                const uring_revents = try allocator.alloc(u32, fds.len);
                defer allocator.free(uring_revents);
                for (want_read, want_write, 0..) |r, w, i| {
                    var m: u32 = 0;
                    if (r) m |= wasi_io_uring.POLLIN;
                    if (w) m |= wasi_io_uring.POLLOUT;
                    masks[i] = m;
                }
                const ready_count = try uring.pollDescriptors(fds, masks, uring_revents, timeout_ms);
                for (uring_revents, 0..) |rm, i| {
                    var mask: u8 = 0;
                    if ((rm & wasi_io_uring.POLLIN) != 0) mask |= 1;
                    if ((rm & wasi_io_uring.POLLOUT) != 0) mask |= 2;
                    if ((rm & (wasi_io_uring.POLLERR | wasi_io_uring.POLLHUP)) != 0) mask |= 4;
                    revents_out[i] = mask;
                }
                return ready_count;
            }
        }
        const c = struct {
            pub extern "c" fn epoll_create1(flags: c_int) c_int;
            pub extern "c" fn epoll_ctl(epfd: c_int, op: c_int, fd: c_int, event: ?*anyopaque) c_int;
            pub extern "c" fn epoll_wait(epfd: c_int, events: ?*anyopaque, maxevents: c_int, timeout: c_int) c_int;
            const EPOLLIN: u32 = 0x001;
            const EPOLLOUT: u32 = 0x004;
            const EPOLLERR: u32 = 0x008;
            const EPOLLHUP: u32 = 0x010;
            const EPOLL_CTL_ADD: c_int = 1;
        };
        const tmp_epfd = c.epoll_create1(0);
        if (tmp_epfd >= 0) {
            defer closeSocket(tmp_epfd);
            var registered: usize = 0;
            for (fds, want_read, want_write, 0..) |fd, r, w, i| {
                var ev_mask: u32 = 0;
                if (r) ev_mask |= c.EPOLLIN;
                if (w) ev_mask |= c.EPOLLOUT;
                var ev = std.os.linux.epoll_event{
                    .events = ev_mask,
                    .data = .{ .u64 = @intCast(i) },
                };
                if (c.epoll_ctl(tmp_epfd, c.EPOLL_CTL_ADD, @intCast(fd), &ev) == 0) {
                    registered += 1;
                }
            }
            if (registered == fds.len) {
                const events = try allocator.alloc(std.os.linux.epoll_event, fds.len);
                defer allocator.free(events);
                const n_ready = c.epoll_wait(tmp_epfd, events.ptr, @intCast(events.len), timeout_ms);
                if (n_ready <= 0) return 0;
                var ready_count: usize = 0;
                for (events[0..@intCast(n_ready)]) |ev| {
                    const idx: usize = @intCast(ev.data.u64);
                    if (idx >= fds.len) continue;
                    var mask: u8 = 0;
                    if ((ev.events & c.EPOLLIN) != 0) mask |= 1;
                    if ((ev.events & c.EPOLLOUT) != 0) mask |= 2;
                    if ((ev.events & (c.EPOLLERR | c.EPOLLHUP)) != 0) mask |= 4;
                    if (revents_out[idx] == 0 and mask != 0) ready_count += 1;
                    revents_out[idx] |= mask;
                }
                return ready_count;
            }
        }
        return pollPosixFallback(allocator, fds, want_read, want_write, revents_out, timeout_ms);
    } else {
        return pollPosixFallback(allocator, fds, want_read, want_write, revents_out, timeout_ms);
    }
}

fn pollPosixFallback(
    allocator: std.mem.Allocator,
    fds: []const std.posix.socket_t,
    want_read: []const bool,
    want_write: []const bool,
    revents_out: []u8,
    timeout_ms: i32,
) !usize {
    var pfds = try allocator.alloc(std.posix.pollfd, fds.len);
    defer allocator.free(pfds);
    for (fds, want_read, want_write, 0..) |fd, r, w, i| {
        var ev: i16 = 0;
        if (r) ev |= std.posix.POLL.IN;
        if (w) ev |= std.posix.POLL.OUT;
        pfds[i] = .{ .fd = @intCast(fd), .events = ev, .revents = 0 };
    }
    const ready = std.posix.poll(pfds, timeout_ms) catch return 0;
    if (ready <= 0) return 0;
    var ready_count: usize = 0;
    for (pfds, 0..) |pfd, i| {
        var mask: u8 = 0;
        if ((pfd.revents & std.posix.POLL.IN) != 0) mask |= 1;
        if ((pfd.revents & std.posix.POLL.OUT) != 0) mask |= 2;
        if ((pfd.revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL)) != 0) mask |= 4;
        revents_out[i] = mask;
        if (mask != 0) ready_count += 1;
    }
    return ready_count;
}
