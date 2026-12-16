//! wasi_io_uring.zig — WASI High-Throughput Kernel io_uring Reactor
//!
//! Direct Linux kernel io_uring setup, mmap SQ/CQ rings, atomic lock-free
//! pointer synchronization, and io_uring_enter submission with Windows/epoll fallback.

const std = @import("std");
const builtin = @import("builtin");
const BlockingMutex = @import("module.zig").BlockingMutex;

// ─── Linux io_uring Kernel ABI ───────────────────────────────────────────────

pub const IORING_SETUP_SQPOLL: u32 = 1 << 1;
pub const IORING_SETUP_CQSIZE: u32 = 1 << 3;

pub const IORING_OFF_SQ_RING: u64 = 0;
pub const IORING_OFF_CQ_RING: u64 = 0x8000000;
pub const IORING_OFF_SQES: u64 = 0x10000000;

pub const IORING_ENTER_GETEVENTS: u32 = 1 << 0;

pub const IORING_OP_NOP: u8 = 0;
pub const IORING_OP_READV: u8 = 1;
pub const IORING_OP_WRITEV: u8 = 2;
pub const IORING_OP_POLL_ADD: u8 = 6;
pub const IORING_OP_POLL_REMOVE: u8 = 7;
pub const IORING_OP_TIMEOUT: u8 = 11;
pub const IORING_OP_READ: u8 = 22;
pub const IORING_OP_WRITE: u8 = 23;
pub const IORING_OP_SEND: u8 = 26;
pub const IORING_OP_RECV: u8 = 27;

pub const POLLIN: u32 = 0x0001;
pub const POLLOUT: u32 = 0x0004;
pub const POLLERR: u32 = 0x0008;
pub const POLLHUP: u32 = 0x0010;

const KernelTimespec = extern struct {
    tv_sec: i64,
    tv_nsec: i64,
};

pub const io_sqring_offsets = extern struct {
    head: u32,
    tail: u32,
    ring_mask: u32,
    ring_entries: u32,
    flags: u32,
    dropped: u32,
    array: u32,
    resv1: u32 = 0,
    resv2: u64 = 0,
};

pub const io_cqring_offsets = extern struct {
    head: u32,
    tail: u32,
    ring_mask: u32,
    ring_entries: u32,
    overflow: u32,
    cqes: u32,
    flags: u32,
    resv1: u32 = 0,
    resv2: u64 = 0,
};

pub const io_uring_params = extern struct {
    sq_entries: u32 = 64,
    cq_entries: u32 = 128,
    flags: u32 = 0,
    sq_thread_cpu: u32 = 0,
    sq_thread_idle: u32 = 0,
    features: u32 = 0,
    wq_fd: u32 = 0,
    resv: [3]u32 = @splat(0),
    sq_off: io_sqring_offsets = std.mem.zeroes(io_sqring_offsets),
    cq_off: io_cqring_offsets = std.mem.zeroes(io_cqring_offsets),
};

pub const io_uring_sqe = extern struct {
    opcode: u8 = 0,
    flags: u8 = 0,
    ioprio: u16 = 0,
    fd: i32 = -1,
    off_or_addr2: u64 = 0,
    addr_or_splice: u64 = 0,
    len: u32 = 0,
    op_flags: u32 = 0,
    user_data: u64 = 0,
    buf_index_or_group: u16 = 0,
    personality: u16 = 0,
    splice_fd_in: i32 = 0,
    addr3: u64 = 0,
    pad2: u64 = 0,
};

pub const io_uring_cqe = extern struct {
    user_data: u64,
    res: i32,
    flags: u32,
};

// ─── High-Throughput Kernel io_uring Reactor ────────────────────────────────

pub const WasiIoUringReactor = struct {
    allocator: std.mem.Allocator,
    ring_fd: i32 = -1,
    is_kernel_uring: bool = false,

    // Mmapped ring pointers for Linux kernel io_uring
    sq_ring: ?[]align(std.heap.page_size_min) u8 = null,
    cq_ring: ?[]align(std.heap.page_size_min) u8 = null,
    sqes_mmap: ?[]align(std.heap.page_size_min) u8 = null,
    sqes: ?[]io_uring_sqe = null,
    sq_head: ?*align(4) volatile u32 = null,
    sq_tail: ?*align(4) volatile u32 = null,
    sq_mask: u32 = 0,
    sq_array: ?[*]u32 = null,
    cq_head: ?*align(4) volatile u32 = null,
    cq_tail: ?*align(4) volatile u32 = null,
    cq_mask: u32 = 0,
    cqes: ?[*]io_uring_cqe = null,

    // Synchronized ring / userspace fallback ring state
    ring_mutex: BlockingMutex = .{},
    fallback_sq: [64]io_uring_sqe = @splat(.{}),
    fallback_cq: [128]io_uring_cqe = @splat(.{ .user_data = 0, .res = 0, .flags = 0 }),
    fallback_sq_head: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    fallback_sq_tail: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    fallback_cq_head: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    fallback_cq_tail: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    pub fn init(allocator: std.mem.Allocator) !WasiIoUringReactor {
        var reactor = WasiIoUringReactor{
            .allocator = allocator,
            .ring_fd = -1,
            .is_kernel_uring = false,
        };

        if (comptime builtin.os.tag == .windows) {
            @import("wasi/async/os.zig").ensureWsaInitialized();
        } else if (comptime builtin.os.tag == .linux) {
            reactor.setupKernelIoUring() catch {};
        }

        return reactor;
    }

    fn setupKernelIoUring(self: *WasiIoUringReactor) !void {
        if (comptime builtin.os.tag != .linux) return;

        var params = io_uring_params{ .sq_entries = 64, .cq_entries = 128 };
        const SYS_io_uring_setup: std.os.linux.SYS = @fromBackingInt(@intCast(425));
        const res = std.os.linux.syscall2(SYS_io_uring_setup, 64, @intFromPtr(&params));
        if (res > std.math.maxInt(usize) - 4096) return error.IoUringSetupFailed;

        const fd: i32 = @intCast(res);
        errdefer _ = std.c.close(fd);

        // Map Submission Queue Ring
        const sring_sz = params.sq_off.array + params.sq_entries * @sizeOf(u32);
        const sq_ptr = try std.posix.mmap(
            null,
            sring_sz,
            std.posix.PROT{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED, .POPULATE = true },
            fd,
            IORING_OFF_SQ_RING,
        );
        errdefer std.posix.munmap(sq_ptr);

        // Map SQEs
        const sqes_sz = params.sq_entries * @sizeOf(io_uring_sqe);
        const sqes_ptr = try std.posix.mmap(
            null,
            sqes_sz,
            std.posix.PROT{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED, .POPULATE = true },
            fd,
            IORING_OFF_SQES,
        );
        errdefer std.posix.munmap(sqes_ptr);

        // Map Completion Queue Ring
        const cring_sz = params.cq_off.cqes + params.cq_entries * @sizeOf(io_uring_cqe);
        const cq_ptr = try std.posix.mmap(
            null,
            cring_sz,
            std.posix.PROT{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED, .POPULATE = true },
            fd,
            IORING_OFF_CQ_RING,
        );
        errdefer std.posix.munmap(cq_ptr);

        self.ring_fd = fd;
        self.sq_ring = sq_ptr;
        self.sqes_mmap = sqes_ptr;
        self.sqes = @alignCast(std.mem.bytesAsSlice(io_uring_sqe, sqes_ptr));
        self.cq_ring = cq_ptr;

        // Set pointers and masks
        self.sq_head = @ptrCast(@alignCast(sq_ptr.ptr + params.sq_off.head));
        self.sq_tail = @ptrCast(@alignCast(sq_ptr.ptr + params.sq_off.tail));
        self.sq_mask = std.mem.readInt(u32, sq_ptr[params.sq_off.ring_mask..][0..4], .little);
        self.sq_array = @ptrCast(@alignCast(sq_ptr.ptr + params.sq_off.array));

        self.cq_head = @ptrCast(@alignCast(cq_ptr.ptr + params.cq_off.head));
        self.cq_tail = @ptrCast(@alignCast(cq_ptr.ptr + params.cq_off.tail));
        self.cq_mask = std.mem.readInt(u32, cq_ptr[params.cq_off.ring_mask..][0..4], .little);
        self.cqes = @ptrCast(@alignCast(cq_ptr.ptr + params.cq_off.cqes));

        self.is_kernel_uring = true;
    }

    pub fn deinit(self: *WasiIoUringReactor) void {
        if (comptime builtin.os.tag == .linux) {
            if (self.sq_ring) |sq| std.posix.munmap(sq);
            if (self.sqes_mmap) |sm| std.posix.munmap(sm);
            if (self.cq_ring) |cq| std.posix.munmap(cq);
            if (self.ring_fd >= 0) _ = std.c.close(self.ring_fd);
            self.sq_ring = null;
            self.sqes_mmap = null;
            self.sqes = null;
            self.cq_ring = null;
            self.ring_fd = -1;
        }
        self.is_kernel_uring = false;
    }

    /// Submits a SQE (Submission Queue Entry) to the io_uring ring
    pub fn submitSqe(self: *WasiIoUringReactor, sqe: io_uring_sqe) !void {
        self.ring_mutex.lock();
        defer self.ring_mutex.unlock();

        if (self.is_kernel_uring and self.sq_tail != null and self.sq_head != null) {
            const head = @atomicLoad(u32, self.sq_head.?, .acquire);
            const tail = @atomicLoad(u32, self.sq_tail.?, .acquire);
            if (tail -% head > self.sq_mask) return error.SubmissionQueueFull;
            const idx = tail & self.sq_mask;
            self.sqes.?[idx] = sqe;
            self.sq_array.?[idx] = idx;
            @atomicStore(u32, self.sq_tail.?, tail +% 1, .release);
        } else {
            const head = self.fallback_sq_head.load(.acquire);
            const tail = self.fallback_sq_tail.load(.acquire);
            const next_tail = (tail + 1) % 64;
            if (next_tail == head) return error.SubmissionQueueFull;
            self.fallback_sq[tail] = sqe;
            self.fallback_sq_tail.store(next_tail, .release);
        }
    }

    /// Submits queued SQEs and waits for completions via io_uring_enter syscall
    pub fn enterRing(self: *WasiIoUringReactor, to_submit: u32, min_complete: u32) !u32 {
        self.ring_mutex.lock();
        defer self.ring_mutex.unlock();

        if (self.is_kernel_uring and comptime builtin.os.tag == .linux) {
            if (self.ring_fd < 0) return error.IoUringEnterFailed;
            const SYS_io_uring_enter: std.os.linux.SYS = @fromBackingInt(@intCast(426));
            const res = std.os.linux.syscall6(
                SYS_io_uring_enter,
                @intCast(self.ring_fd),
                to_submit,
                min_complete,
                IORING_ENTER_GETEVENTS,
                0,
                0,
            );
            if (res > std.math.maxInt(usize) - 4096) return error.IoUringEnterFailed;
            return @intCast(res);
        }

        // Fallback reactor execution: execute queued operations
        var completed: u32 = 0;
        while (completed < to_submit) {
            const head = self.fallback_sq_head.load(.acquire);
            const tail = self.fallback_sq_tail.load(.acquire);
            if (head == tail) break;

            const sqe = self.fallback_sq[head];
            self.fallback_sq_head.store((head + 1) % 64, .release);

            var res: i32 = 0;
            if (sqe.opcode == IORING_OP_SEND or sqe.opcode == IORING_OP_WRITE) {
                if (sqe.len == 0) {
                    res = 0;
                } else if (validateUserBuffer(sqe.addr_or_splice, sqe.len)) |addr| {
                    const ptr: [*]const u8 = @ptrFromInt(addr);
                    const buf = ptr[0..sqe.len];
                    if (self.submitZeroCopyIo(sqe.fd, buf)) |n| {
                        res = std.math.cast(i32, n) orelse -1;
                    } else |_| {
                        res = -1;
                    }
                } else {
                    res = -1;
                }
            } else if (sqe.opcode == IORING_OP_RECV or sqe.opcode == IORING_OP_READ) {
                if (sqe.len == 0) {
                    res = 0;
                } else if (validateUserBuffer(sqe.addr_or_splice, sqe.len)) |addr| {
                    const ptr: [*]u8 = @ptrFromInt(addr);
                    const buf = ptr[0..sqe.len];
                    if (self.receiveZeroCopyIo(sqe.fd, buf)) |n| {
                        res = std.math.cast(i32, n) orelse -1;
                    } else |_| {
                        res = -1;
                    }
                } else {
                    res = -1;
                }
            } else if (sqe.opcode == IORING_OP_POLL_ADD) {
                res = pollSingleFdNonBlocking(sqe.fd, sqe.op_flags);
            } else if (sqe.opcode == IORING_OP_POLL_REMOVE or sqe.opcode == IORING_OP_TIMEOUT) {
                res = 0;
            }

            const cq_head = self.fallback_cq_head.load(.acquire);
            const cq_tail = self.fallback_cq_tail.load(.acquire);
            const next_cq_tail = (cq_tail + 1) % 128;
            if (next_cq_tail == cq_head) {
                return error.CompletionQueueFull;
            }
            self.fallback_cq[cq_tail] = .{
                .user_data = sqe.user_data,
                .res = res,
                .flags = 0,
            };
            self.fallback_cq_tail.store(next_cq_tail, .release);
            completed += 1;
        }

        return completed;
    }

    fn validateUserBuffer(raw_addr: u64, len: u32) ?usize {
        if (raw_addr < 4096) return null;
        if (len > 16 * 1024 * 1024) return null;
        const addr = std.math.cast(usize, raw_addr) orelse return null;
        _ = std.math.add(usize, addr, len) catch return null;
        return addr;
    }

    /// Read next Completion Queue Entry (CQE) from the completion ring
    pub fn pollCompletion(self: *WasiIoUringReactor) ?io_uring_cqe {
        self.ring_mutex.lock();
        defer self.ring_mutex.unlock();

        if (self.is_kernel_uring and self.cq_head != null and self.cq_tail != null) {
            const head = @atomicLoad(u32, self.cq_head.?, .acquire);
            const tail = @atomicLoad(u32, self.cq_tail.?, .acquire);
            if (head == tail) return null;

            const cqe = self.cqes.?[head & self.cq_mask];
            @atomicStore(u32, self.cq_head.?, head +% 1, .release);
            return cqe;
        }

        const head = self.fallback_cq_head.load(.acquire);
        const tail = self.fallback_cq_tail.load(.acquire);
        if (head == tail) return null;

        const cqe = self.fallback_cq[head];
        self.fallback_cq_head.store((head + 1) % 128, .release);
        return cqe;
    }

    pub fn submitZeroCopyIo(self: *WasiIoUringReactor, fd: i32, data: []const u8) !usize {
        _ = self;
        if (fd < 0) return error.InvalidFileDescriptor;

        if (comptime builtin.os.tag == .windows) {
            const ws2_32 = struct {
                pub extern "ws2_32" fn send(s: std.posix.socket_t, buf: [*]const u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
            };
            const s: std.posix.socket_t = @ptrFromInt(@as(usize, @intCast(fd)));
            const chunk_len: c_int = @intCast(@min(data.len, std.math.maxInt(c_int)));
            const res = ws2_32.send(s, data.ptr, chunk_len, 0);
            if (res < 0) return error.SocketWriteFailed;
            return @intCast(res);
        } else {
            const res = std.c.write(@intCast(fd), data.ptr, data.len);
            if (res < 0) return error.SocketWriteFailed;
            return @intCast(res);
        }
    }

    pub fn receiveZeroCopyIo(self: *WasiIoUringReactor, fd: i32, buffer: []u8) !usize {
        _ = self;
        if (fd < 0) return error.InvalidFileDescriptor;

        if (comptime builtin.os.tag == .windows) {
            const ws2_32 = struct {
                pub extern "ws2_32" fn recv(s: std.posix.socket_t, buf: [*]u8, len: c_int, flags: c_int) callconv(.winapi) c_int;
            };
            const s: std.posix.socket_t = @ptrFromInt(@as(usize, @intCast(fd)));
            const chunk_len: c_int = @intCast(@min(buffer.len, std.math.maxInt(c_int)));
            const res = ws2_32.recv(s, buffer.ptr, chunk_len, 0);
            if (res < 0) return error.SocketReadFailed;
            return @intCast(res);
        } else {
            const res = std.c.read(@intCast(fd), buffer.ptr, buffer.len);
            if (res < 0) return error.SocketReadFailed;
            return @intCast(res);
        }
    }

    pub fn createSocketPair(self: *WasiIoUringReactor) ![2]i32 {
        _ = self;
        if (comptime builtin.os.tag != .windows) {
            var fds: [2]c_int = undefined;
            if (std.c.socketpair(1, 1, 0, &fds) != 0) return error.SocketPairFailed;
            return [2]i32{ @intCast(fds[0]), @intCast(fds[1]) };
        } else {
            const ws2_32 = struct {
                const AF_INET: c_int = 2;
                const SOCK_STREAM: c_int = 1;
                const IPPROTO_TCP: c_int = 6;
                const sockaddr_in = extern struct {
                    sin_family: u16,
                    sin_port: u16,
                    sin_addr: u32,
                    sin_zero: [8]u8 = @splat(0),
                };
                pub extern "ws2_32" fn socket(af: c_int, type_: c_int, protocol: c_int) callconv(.winapi) std.posix.socket_t;
                pub extern "ws2_32" fn bind(s: std.posix.socket_t, name: *const sockaddr_in, namelen: c_int) callconv(.winapi) c_int;
                pub extern "ws2_32" fn listen(s: std.posix.socket_t, backlog: c_int) callconv(.winapi) c_int;
                pub extern "ws2_32" fn getsockname(s: std.posix.socket_t, name: *sockaddr_in, namelen: *c_int) callconv(.winapi) c_int;
                pub extern "ws2_32" fn connect(s: std.posix.socket_t, name: *const sockaddr_in, namelen: c_int) callconv(.winapi) c_int;
                pub extern "ws2_32" fn accept(s: std.posix.socket_t, addr: ?*sockaddr_in, addrlen: ?*c_int) callconv(.winapi) std.posix.socket_t;
                pub extern "ws2_32" fn closesocket(s: std.posix.socket_t) callconv(.winapi) c_int;
            };

            const INVALID_SOCKET = @as(std.posix.socket_t, @ptrFromInt(std.math.maxInt(usize)));

            const listener = ws2_32.socket(ws2_32.AF_INET, ws2_32.SOCK_STREAM, ws2_32.IPPROTO_TCP);
            if (listener == INVALID_SOCKET) return error.SocketCreationFailed;
            defer _ = ws2_32.closesocket(listener);

            var addr = ws2_32.sockaddr_in{
                .sin_family = @intCast(ws2_32.AF_INET),
                .sin_port = 0,
                .sin_addr = 0x0100007F, // 127.0.0.1
            };

            if (ws2_32.bind(listener, &addr, @sizeOf(ws2_32.sockaddr_in)) != 0) return error.SocketBindFailed;
            if (ws2_32.listen(listener, 1) != 0) return error.SocketListenFailed;

            var namelen: c_int = @sizeOf(ws2_32.sockaddr_in);
            if (ws2_32.getsockname(listener, &addr, &namelen) != 0) return error.SocketGetNameFailed;

            const client = ws2_32.socket(ws2_32.AF_INET, ws2_32.SOCK_STREAM, ws2_32.IPPROTO_TCP);
            if (client == INVALID_SOCKET) return error.SocketCreationFailed;
            errdefer _ = ws2_32.closesocket(client);

            if (ws2_32.connect(client, &addr, @sizeOf(ws2_32.sockaddr_in)) != 0) return error.SocketConnectFailed;

            const server = ws2_32.accept(listener, null, null);
            if (server == INVALID_SOCKET) return error.SocketAcceptFailed;
            errdefer _ = ws2_32.closesocket(server);

            const client_fd = std.math.cast(i32, @intFromPtr(client)) orelse return error.SocketHandleOverflow;
            const server_fd = std.math.cast(i32, @intFromPtr(server)) orelse return error.SocketHandleOverflow;

            return [2]i32{ client_fd, server_fd };
        }
    }

    fn pollSingleFdNonBlocking(fd: i32, events_mask: u32) i32 {
        if (fd < 0) return @intCast(POLLERR);
        if (comptime builtin.os.tag == .windows) {
            const ws2_32 = struct {
                const WSAPOLLFD = extern struct {
                    fd: std.posix.socket_t,
                    events: i16,
                    revents: i16,
                };
                const POLLRDNORM: i16 = 0x0100;
                const POLLWRNORM: i16 = 0x0010;
                const POLLERR_WIN: i16 = 0x0001;
                const POLLHUP_WIN: i16 = 0x0002;
                pub extern "ws2_32" fn WSAPoll(fdArray: [*]WSAPOLLFD, fds: u32, timeout: i32) callconv(.winapi) i32;
            };
            var win_events: i16 = 0;
            if ((events_mask & POLLIN) != 0) win_events |= ws2_32.POLLRDNORM;
            if ((events_mask & POLLOUT) != 0) win_events |= ws2_32.POLLWRNORM;
            var pfd = [1]ws2_32.WSAPOLLFD{.{
                .fd = @ptrFromInt(@as(usize, @intCast(fd))),
                .events = win_events,
                .revents = 0,
            }};
            const rc = ws2_32.WSAPoll(&pfd, 1, 0);
            if (rc <= 0) return 0;
            var out_mask: u32 = 0;
            if ((pfd[0].revents & ws2_32.POLLRDNORM) != 0) out_mask |= POLLIN;
            if ((pfd[0].revents & ws2_32.POLLWRNORM) != 0) out_mask |= POLLOUT;
            if ((pfd[0].revents & ws2_32.POLLERR_WIN) != 0) out_mask |= POLLERR;
            if ((pfd[0].revents & ws2_32.POLLHUP_WIN) != 0) out_mask |= POLLHUP;
            return @intCast(out_mask);
        } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
            var ev: i16 = 0;
            if ((events_mask & POLLIN) != 0) ev |= std.posix.POLL.IN;
            if ((events_mask & POLLOUT) != 0) ev |= std.posix.POLL.OUT;
            var pfd = [1]std.posix.pollfd{.{
                .fd = @intCast(fd),
                .events = ev,
                .revents = 0,
            }};
            const rc = std.posix.poll(&pfd, 0) catch return 0;
            if (rc <= 0) return 0;
            var out_mask: u32 = 0;
            if ((pfd[0].revents & std.posix.POLL.IN) != 0) out_mask |= POLLIN;
            if ((pfd[0].revents & std.posix.POLL.OUT) != 0) out_mask |= POLLOUT;
            if ((pfd[0].revents & std.posix.POLL.ERR) != 0) out_mask |= POLLERR;
            if ((pfd[0].revents & std.posix.POLL.HUP) != 0) out_mask |= POLLHUP;
            return @intCast(out_mask);
        } else {
            return 0;
        }
    }

    /// Polls multiple descriptors using kernel io_uring (Linux), WSAPoll (Windows), or POSIX poll.
    pub fn pollDescriptors(
        self: *WasiIoUringReactor,
        fds: []const std.posix.socket_t,
        events_masks: []const u32,
        revents_out: []u32,
        timeout_ms: i32,
    ) !usize {
        if (fds.len == 0 or fds.len != events_masks.len or fds.len > revents_out.len) {
            return 0;
        }
        @memset(revents_out[0..fds.len], 0);

        if (comptime builtin.os.tag == .windows) {
            const ws2_32 = struct {
                const WSAPOLLFD = extern struct {
                    fd: std.posix.socket_t,
                    events: i16,
                    revents: i16,
                };
                const POLLRDNORM: i16 = 0x0100;
                const POLLWRNORM: i16 = 0x0010;
                const POLLERR_WIN: i16 = 0x0001;
                const POLLHUP_WIN: i16 = 0x0002;
                const POLLNVAL_WIN: i16 = 0x0004;
                pub extern "ws2_32" fn WSAPoll(fdArray: [*]WSAPOLLFD, fds: u32, timeout: i32) callconv(.winapi) i32;
            };
            var pfds = try self.allocator.alloc(ws2_32.WSAPOLLFD, fds.len);
            defer self.allocator.free(pfds);
            for (fds, events_masks, 0..) |fd, mask, i| {
                var ev: i16 = 0;
                if ((mask & POLLIN) != 0) ev |= ws2_32.POLLRDNORM;
                if ((mask & POLLOUT) != 0) ev |= ws2_32.POLLWRNORM;
                pfds[i] = .{ .fd = fd, .events = ev, .revents = 0 };
            }
            const ready = ws2_32.WSAPoll(pfds.ptr, @intCast(pfds.len), timeout_ms);
            if (ready <= 0) return 0;
            var ready_count: usize = 0;
            for (pfds, 0..) |pfd, i| {
                var out_mask: u32 = 0;
                if ((pfd.revents & ws2_32.POLLRDNORM) != 0) out_mask |= POLLIN;
                if ((pfd.revents & ws2_32.POLLWRNORM) != 0) out_mask |= POLLOUT;
                if ((pfd.revents & ws2_32.POLLERR_WIN) != 0) out_mask |= POLLERR;
                if ((pfd.revents & (ws2_32.POLLHUP_WIN | ws2_32.POLLNVAL_WIN)) != 0) out_mask |= POLLHUP;
                revents_out[i] = out_mask;
                if (out_mask != 0) ready_count += 1;
            }
            return ready_count;
        } else if (comptime builtin.os.tag == .linux) {
            if (self.is_kernel_uring and fds.len <= 32) {
                var submitted: u32 = 0;
                for (fds, events_masks, 0..) |fd, mask, i| {
                    self.submitSqe(.{
                        .opcode = IORING_OP_POLL_ADD,
                        .fd = @intCast(fd),
                        .op_flags = mask,
                        .user_data = @intCast(i + 1),
                    }) catch break;
                    submitted += 1;
                }
                if (submitted == fds.len) {
                    var ts: KernelTimespec = undefined;
                    var total_submit = submitted;
                    var min_wait: u32 = 0;
                    if (timeout_ms > 0) {
                        ts = .{
                            .tv_sec = @divTrunc(timeout_ms, 1000),
                            .tv_nsec = @as(i64, @mod(timeout_ms, 1000)) * 1_000_000,
                        };
                        if (self.submitSqe(.{
                            .opcode = IORING_OP_TIMEOUT,
                            .off_or_addr2 = 1,
                            .addr_or_splice = @intFromPtr(&ts),
                            .len = 1,
                            .user_data = std.math.maxInt(u64),
                        })) {
                            total_submit += 1;
                            min_wait = 1;
                        } else |_| {}
                    } else if (timeout_ms < 0) {
                        min_wait = 1;
                    }
                    _ = self.enterRing(total_submit, min_wait) catch {};
                    var ready_count: usize = 0;
                    var completed = try self.allocator.alloc(bool, fds.len);
                    defer self.allocator.free(completed);
                    @memset(completed, false);
                    var timeout_completed = false;
                    while (self.pollCompletion()) |cqe| {
                        if (cqe.user_data == std.math.maxInt(u64)) {
                            timeout_completed = true;
                            continue;
                        }
                        if (cqe.user_data >= 1 and cqe.user_data <= fds.len) {
                            const idx: usize = @intCast(cqe.user_data - 1);
                            completed[idx] = true;
                            if (cqe.res > 0) {
                                revents_out[idx] = @intCast(cqe.res);
                                ready_count += 1;
                            }
                        }
                    }
                    // Cancel any pending poll/timeout SQEs before returning
                    var cancels: u32 = 0;
                    for (completed, 0..) |done, i| {
                        if (!done) {
                            self.submitSqe(.{
                                .opcode = IORING_OP_POLL_REMOVE,
                                .addr_or_splice = @intCast(i + 1),
                                .user_data = 0,
                            }) catch {};
                            cancels += 1;
                        }
                    }
                    if (cancels > 0) {
                        _ = self.enterRing(cancels, cancels) catch {};
                        while (self.pollCompletion()) |_| {}
                    }
                    return ready_count;
                }
            }
            var pfds = try self.allocator.alloc(std.posix.pollfd, fds.len);
            defer self.allocator.free(pfds);
            for (fds, events_masks, 0..) |fd, mask, i| {
                var ev: i16 = 0;
                if ((mask & POLLIN) != 0) ev |= std.posix.POLL.IN;
                if ((mask & POLLOUT) != 0) ev |= std.posix.POLL.OUT;
                pfds[i] = .{ .fd = @intCast(fd), .events = ev, .revents = 0 };
            }
            const ready = std.posix.poll(pfds, timeout_ms) catch return 0;
            if (ready <= 0) return 0;
            var ready_count: usize = 0;
            for (pfds, 0..) |pfd, i| {
                var out_mask: u32 = 0;
                if ((pfd.revents & std.posix.POLL.IN) != 0) out_mask |= POLLIN;
                if ((pfd.revents & std.posix.POLL.OUT) != 0) out_mask |= POLLOUT;
                if ((pfd.revents & std.posix.POLL.ERR) != 0) out_mask |= POLLERR;
                if ((pfd.revents & (std.posix.POLL.HUP | std.posix.POLL.NVAL)) != 0) out_mask |= POLLHUP;
                revents_out[i] = out_mask;
                if (out_mask != 0) ready_count += 1;
            }
            return ready_count;
        } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
            var pfds = try self.allocator.alloc(std.posix.pollfd, fds.len);
            defer self.allocator.free(pfds);
            for (fds, events_masks, 0..) |fd, mask, i| {
                var ev: i16 = 0;
                if ((mask & POLLIN) != 0) ev |= std.posix.POLL.IN;
                if ((mask & POLLOUT) != 0) ev |= std.posix.POLL.OUT;
                pfds[i] = .{ .fd = @intCast(fd), .events = ev, .revents = 0 };
            }
            const ready = std.posix.poll(pfds, timeout_ms) catch return 0;
            if (ready <= 0) return 0;
            var ready_count: usize = 0;
            for (pfds, 0..) |pfd, i| {
                var out_mask: u32 = 0;
                if ((pfd.revents & std.posix.POLL.IN) != 0) out_mask |= POLLIN;
                if ((pfd.revents & std.posix.POLL.OUT) != 0) out_mask |= POLLOUT;
                if ((pfd.revents & std.posix.POLL.ERR) != 0) out_mask |= POLLERR;
                if ((pfd.revents & (std.posix.POLL.HUP | std.posix.POLL.NVAL)) != 0) out_mask |= POLLHUP;
                revents_out[i] = out_mask;
                if (out_mask != 0) ready_count += 1;
            }
            return ready_count;
        } else {
            return 0;
        }
    }
};
