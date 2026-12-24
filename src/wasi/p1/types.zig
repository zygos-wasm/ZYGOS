const std = @import("std");
const builtin = @import("builtin");
const vm = @import("../../vm.zig");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const Value = types.Value;
const Store = vm.Store;
const Instance = vm.Instance;
const WasmError = errors.WasmError;
const BlockingMutex = @import("../../module.zig").BlockingMutex;
const crypto_fs = @import("../crypto_fs.zig");

pub const RIGHTS_FD_DATASYNC = @as(u64, 1) << 0;
pub const RIGHTS_FD_READ = @as(u64, 1) << 1;
pub const RIGHTS_FD_SEEK = @as(u64, 1) << 2;
pub const RIGHTS_FD_FDSTAT_SET_FLAGS = @as(u64, 1) << 3;
pub const RIGHTS_FD_SYNC = @as(u64, 1) << 4;
pub const RIGHTS_FD_TELL = @as(u64, 1) << 5;
pub const RIGHTS_FD_WRITE = @as(u64, 1) << 6;
pub const RIGHTS_FD_ADVISE = @as(u64, 1) << 7;
pub const RIGHTS_FD_ALLOCATE = @as(u64, 1) << 8;
pub const RIGHTS_PATH_CREATE_DIRECTORY = @as(u64, 1) << 9;
pub const RIGHTS_PATH_CREATE_FILE = @as(u64, 1) << 10;
pub const RIGHTS_PATH_LINK_SOURCE = @as(u64, 1) << 11;
pub const RIGHTS_PATH_LINK_TARGET = @as(u64, 1) << 12;
pub const RIGHTS_PATH_OPEN = @as(u64, 1) << 13;
pub const RIGHTS_FD_READDIR = @as(u64, 1) << 14;
pub const RIGHTS_PATH_READLINK = @as(u64, 1) << 15;
pub const RIGHTS_PATH_RENAME_SOURCE = @as(u64, 1) << 16;
pub const RIGHTS_PATH_RENAME_TARGET = @as(u64, 1) << 17;
pub const RIGHTS_PATH_FILESTAT_GET = @as(u64, 1) << 18;
pub const RIGHTS_PATH_FILESTAT_SET_SIZE = @as(u64, 1) << 19;
pub const RIGHTS_PATH_FILESTAT_SET_TIMES = @as(u64, 1) << 20;
pub const RIGHTS_FD_FILESTAT_GET = @as(u64, 1) << 21;
pub const RIGHTS_FD_FILESTAT_SET_SIZE = @as(u64, 1) << 22;
pub const RIGHTS_FD_FILESTAT_SET_TIMES = @as(u64, 1) << 23;
pub const RIGHTS_PATH_SYMLINK = @as(u64, 1) << 24;
pub const RIGHTS_PATH_REMOVE_DIRECTORY = @as(u64, 1) << 25;
pub const RIGHTS_PATH_UNLINK_FILE = @as(u64, 1) << 26;
pub const RIGHTS_POLL_FD_READWRITE = @as(u64, 1) << 27;
pub const RIGHTS_SOCK_SHUTDOWN = @as(u64, 1) << 28;
pub const RIGHTS_SOCK_ACCEPT = @as(u64, 1) << 29;

pub const WasiError = enum(u16) {
    success = 0,
    badf = 8,
    exist = 20,
    fbig = 22,
    inval = 28,
    io = 29,
    isdir = 31,
    loop = 32,
    mfile = 33,
    mlink = 34,
    nametoolong = 37,
    nfile = 41,
    noent = 44,
    nomem = 48,
    nospc = 51,
    nosys = 52,
    notdir = 54,
    notempty = 55,
    notty = 59,
    nxio = 60,
    overflow = 61,
    perm = 63,
    pipe = 64,
    spipe = 70,
    txtbsy = 74,
    notcapable = 76,
};

pub const WasiFileType = enum(u8) {
    unknown = 0,
    block_device = 1,
    character_device = 2,
    directory = 3,
    regular_file = 4,
    socket_dgram = 5,
    socket_stream = 6,
    symbolic_link = 7,
};

pub fn closeSocketHandle(os_handle: i32) void {
    if (os_handle < 0) return;
    if (comptime builtin.os.tag == .windows) {
        const ws2_32 = struct {
            pub extern "ws2_32" fn closesocket(s: std.posix.socket_t) callconv(.winapi) c_int;
        };
        const sock: std.posix.socket_t = @ptrFromInt(@as(usize, @intCast(os_handle)));
        _ = ws2_32.closesocket(sock);
    } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
        _ = std.c.close(@intCast(os_handle));
    }
}

pub const WasiFd = struct {
    kind: enum {
        stdin,
        stdout,
        stderr,
        preopen_dir,
        file,
        socket,
    },
    guest_path: []const u8 = "",
    /// The real host-side path after symlink resolution (may differ from guest_path).
    /// Used as AAD for encryption/decryption. Freed when the fd is closed.
    resolved_host_path: []const u8 = "",
    host_dir: ?std.Io.Dir = null,
    host_file: ?std.Io.File = null,
    os_socket_handle: i32 = -1,
    crypto_buffer: ?std.ArrayList(u8) = null,
    seek_offset: u64 = 0,
    dirty: bool = false,
    rights_base: u64 = 0x3fffffff,
    rights_inheriting: u64 = 0x3fffffff,
    allocator: ?std.mem.Allocator = null,
    tenant_quota: ?*@import("../../vm/tenant_quota.zig").TenantQuota = null,

    pub fn close(self: *WasiFd) void {
        switch (self.kind) {
            .preopen_dir => {
                if (self.allocator) |alloc| {
                    if (self.guest_path.len > 0) alloc.free(self.guest_path);
                }
                self.guest_path = "";
                if (self.host_dir) |*dir| {
                    dir.close(std.Options.debug_io);
                    self.host_dir = null;
                }
            },
            .file => {
                if (self.crypto_buffer) |*c_buf| {
                    if (c_buf.items.len > 0) {
                        std.crypto.secureZero(u8, c_buf.items);
                    }
                    if (c_buf.capacity > 0) {
                        if (self.allocator) |alloc| c_buf.deinit(alloc);
                    }
                    self.crypto_buffer = null;
                }
                if (self.allocator) |alloc| {
                    if (self.guest_path.len > 0) alloc.free(self.guest_path);
                    if (self.resolved_host_path.len > 0) alloc.free(self.resolved_host_path);
                }
                self.guest_path = "";
                self.resolved_host_path = "";
                if (self.host_file) |*f| {
                    f.close(std.Options.debug_io);
                    self.host_file = null;
                }
                if (self.tenant_quota) |tq| {
                    tq.releaseWasiFd();
                    self.tenant_quota = null;
                }
            },
            .socket => {
                if (self.os_socket_handle >= 0) {
                    closeSocketHandle(self.os_socket_handle);
                    self.os_socket_handle = -1;
                }
                if (self.tenant_quota) |tq| {
                    tq.releaseSocket();
                    self.tenant_quota = null;
                }
            },
            else => {},
        }
    }
};

pub const WasiIO = struct {
    write_fn: ?*const fn (context: *anyopaque, fd: i32, buf: []const u8) i32 = null,
    read_fn: ?*const fn (context: *anyopaque, fd: i32, buf: []u8) i32 = null,
    opaque_ctx: ?*anyopaque = null,
};

pub const WasiHostBackend = struct {
    opaque_ctx: ?*anyopaque = null,
    fd_write_fn: ?*const fn (ctx: ?*anyopaque, fd: i32, iovs: []const []const u8, nwritten: *u32) u16 = null,
    fd_read_fn: ?*const fn (ctx: ?*anyopaque, fd: i32, iovs: []const []u8, nread: *u32) u16 = null,
    fd_seek_fn: ?*const fn (ctx: ?*anyopaque, fd: i32, offset: i64, whence: u8, newoffset: *u64) u16 = null,
    fd_tell_fn: ?*const fn (ctx: ?*anyopaque, fd: i32, newoffset: *u64) u16 = null,
    fd_close_fn: ?*const fn (ctx: ?*anyopaque, fd: i32) u16 = null,
    fd_fdstat_get_fn: ?*const fn (ctx: ?*anyopaque, fd: i32, filetype: *u8, fs_flags: *u16, rights_base: *u64, rights_inheriting: *u64) u16 = null,
    fd_prestat_get_fn: ?*const fn (ctx: ?*anyopaque, fd: i32, name_len: *u32) u16 = null,
    fd_prestat_dir_name_fn: ?*const fn (ctx: ?*anyopaque, fd: i32, buf: []u8) u16 = null,
    path_open_fn: ?*const fn (ctx: ?*anyopaque, dirfd: i32, dirflags: u32, path: []const u8, oflags: u16, rights_base: u64, rights_inheriting: u64, fdflags: u16, opened_fd: *i32) u16 = null,
    proc_exit_fn: ?*const fn (ctx: ?*anyopaque, code: u32) void = null,
    environ_sizes_get_fn: ?*const fn (ctx: ?*anyopaque, count: *u32, buf_size: *u32) u16 = null,
    environ_get_fn: ?*const fn (ctx: ?*anyopaque, ptrs_out: []u32, buf_out: []u8, guest_buf_base: u32) u16 = null,
    args_sizes_get_fn: ?*const fn (ctx: ?*anyopaque, count: *u32, buf_size: *u32) u16 = null,
    args_get_fn: ?*const fn (ctx: ?*anyopaque, ptrs_out: []u32, buf_out: []u8, guest_buf_base: u32) u16 = null,
    random_get_fn: ?*const fn (ctx: ?*anyopaque, buf: []u8) u16 = null,
    clock_time_get_fn: ?*const fn (ctx: ?*anyopaque, clock_id: u32, precision: u64, time_out: *u64) u16 = null,
    sock_send_fn: ?*const fn (ctx: ?*anyopaque, fd: i32, iovs: []const []const u8, flags: u16, nsent: *u32) u16 = null,
    sock_recv_fn: ?*const fn (ctx: ?*anyopaque, fd: i32, iovs: []const []u8, flags: u16, nread: *u32) u16 = null,

    pub const native_wasi: WasiHostBackend = if (builtin.os.tag == .wasi) .{
        .fd_write_fn = nativeFdWrite,
        .fd_read_fn = nativeFdRead,
        .fd_seek_fn = nativeFdSeek,
        .fd_tell_fn = nativeFdTell,
        .fd_close_fn = nativeFdClose,
        .fd_fdstat_get_fn = nativeFdFdstatGet,
        .fd_prestat_get_fn = nativeFdPrestatGet,
        .fd_prestat_dir_name_fn = nativeFdPrestatDirName,
        .path_open_fn = nativePathOpen,
        .proc_exit_fn = nativeProcExit,
        .environ_sizes_get_fn = nativeEnvironSizesGet,
        .environ_get_fn = nativeEnvironGet,
        .args_sizes_get_fn = nativeArgsSizesGet,
        .args_get_fn = nativeArgsGet,
        .random_get_fn = nativeRandomGet,
        .clock_time_get_fn = nativeClockTimeGet,
        .sock_send_fn = nativeSockSend,
        .sock_recv_fn = nativeSockRecv,
    } else .{};

    fn nativeFdWrite(_: ?*anyopaque, fd: i32, iovs: []const []const u8, nwritten: *u32) u16 {
        if (comptime builtin.os.tag != .wasi) return @backingInt(WasiError.nosys);
        var stack_iovs: [16]std.os.wasi.ciovec_t = undefined;
        const n = @min(iovs.len, stack_iovs.len);
        for (iovs[0..n], 0..) |s, i| {
            stack_iovs[i] = .{ .base = s.ptr, .len = s.len };
        }
        var written: usize = 0;
        const rc = std.os.wasi.fd_write(fd, &stack_iovs, n, &written);
        nwritten.* = @intCast(@min(written, std.math.maxInt(u32)));
        return @backingInt(rc);
    }

    fn nativeFdRead(_: ?*anyopaque, fd: i32, iovs: []const []u8, nread: *u32) u16 {
        if (comptime builtin.os.tag != .wasi) return @backingInt(WasiError.nosys);
        var stack_iovs: [16]std.os.wasi.iovec_t = undefined;
        const n = @min(iovs.len, stack_iovs.len);
        for (iovs[0..n], 0..) |s, i| {
            stack_iovs[i] = .{ .base = s.ptr, .len = s.len };
        }
        var read_n: usize = 0;
        const rc = std.os.wasi.fd_read(fd, &stack_iovs, n, &read_n);
        nread.* = @intCast(@min(read_n, std.math.maxInt(u32)));
        return @backingInt(rc);
    }

    fn nativeFdSeek(_: ?*anyopaque, fd: i32, offset: i64, whence: u8, newoffset: *u64) u16 {
        if (comptime builtin.os.tag != .wasi) return @backingInt(WasiError.nosys);
        var pos: std.os.wasi.filesize_t = 0;
        const rc = std.os.wasi.fd_seek(fd, offset, @fromBackingInt(@intCast(whence)), &pos);
        newoffset.* = pos;
        return @backingInt(rc);
    }

    fn nativeFdTell(_: ?*anyopaque, fd: i32, newoffset: *u64) u16 {
        if (comptime builtin.os.tag != .wasi) return @backingInt(WasiError.nosys);
        var pos: std.os.wasi.filesize_t = 0;
        const rc = std.os.wasi.fd_tell(fd, &pos);
        newoffset.* = pos;
        return @backingInt(rc);
    }

    fn nativeFdClose(_: ?*anyopaque, fd: i32) u16 {
        if (comptime builtin.os.tag != .wasi) return @backingInt(WasiError.nosys);
        return @backingInt(std.os.wasi.fd_close(fd));
    }

    fn nativeFdFdstatGet(_: ?*anyopaque, fd: i32, filetype: *u8, fs_flags: *u16, rights_base: *u64, rights_inheriting: *u64) u16 {
        if (comptime builtin.os.tag != .wasi) return @backingInt(WasiError.nosys);
        var stat: std.os.wasi.fdstat_t = undefined;
        const rc = std.os.wasi.fd_fdstat_get(fd, &stat);
        if (rc == .SUCCESS) {
            filetype.* = @backingInt(stat.fs_filetype);
            fs_flags.* = @bitCast(stat.fs_flags);
            rights_base.* = @bitCast(stat.fs_rights_base);
            rights_inheriting.* = @bitCast(stat.fs_rights_inheriting);
        }
        return @backingInt(rc);
    }

    fn nativeFdPrestatGet(_: ?*anyopaque, fd: i32, name_len: *u32) u16 {
        if (comptime builtin.os.tag != .wasi) return @backingInt(WasiError.nosys);
        var prestat: std.os.wasi.prestat_t = undefined;
        const rc = std.os.wasi.fd_prestat_get(fd, &prestat);
        if (rc == .SUCCESS) {
            name_len.* = @intCast(prestat.u.dir.pr_name_len);
        }
        return @backingInt(rc);
    }

    fn nativeFdPrestatDirName(_: ?*anyopaque, fd: i32, buf: []u8) u16 {
        if (comptime builtin.os.tag != .wasi) return @backingInt(WasiError.nosys);
        return @backingInt(std.os.wasi.fd_prestat_dir_name(fd, buf.ptr, buf.len));
    }

    fn nativePathOpen(_: ?*anyopaque, dirfd: i32, dirflags: u32, path: []const u8, oflags: u16, rights_base: u64, rights_inheriting: u64, fdflags: u16, opened_fd: *i32) u16 {
        if (comptime builtin.os.tag != .wasi) return @backingInt(WasiError.nosys);
        var out_fd: std.os.wasi.fd_t = -1;
        const rc = std.os.wasi.path_open(dirfd, @bitCast(dirflags), path.ptr, path.len, @bitCast(oflags), @bitCast(rights_base), @bitCast(rights_inheriting), @bitCast(fdflags), &out_fd);
        opened_fd.* = out_fd;
        return @backingInt(rc);
    }

    fn nativeProcExit(_: ?*anyopaque, code: u32) void {
        if (comptime builtin.os.tag == .wasi) {
            std.os.wasi.proc_exit(code);
        }
    }

    fn nativeEnvironSizesGet(_: ?*anyopaque, count: *u32, buf_size: *u32) u16 {
        if (comptime builtin.os.tag != .wasi) return @backingInt(WasiError.nosys);
        var c: usize = 0;
        var s: usize = 0;
        const rc = std.os.wasi.environ_sizes_get(&c, &s);
        count.* = @intCast(@min(c, std.math.maxInt(u32)));
        buf_size.* = @intCast(@min(s, std.math.maxInt(u32)));
        return @backingInt(rc);
    }

    fn nativeEnvironGet(_: ?*anyopaque, ptrs_out: []u32, buf_out: []u8, guest_buf_base: u32) u16 {
        if (comptime builtin.os.tag != .wasi) return @backingInt(WasiError.nosys);
        if (ptrs_out.len == 0) return @backingInt(WasiError.success);
        var stack_ptrs: [256][*:0]u8 = undefined;
        const n = @min(ptrs_out.len, stack_ptrs.len);
        const rc = std.os.wasi.environ_get(&stack_ptrs, buf_out.ptr);
        if (rc == .SUCCESS) {
            const base_addr = @intFromPtr(buf_out.ptr);
            for (0..n) |i| {
                const off = @intFromPtr(stack_ptrs[i]) - base_addr;
                ptrs_out[i] = guest_buf_base + @as(u32, @intCast(off));
            }
        }
        return @backingInt(rc);
    }

    fn nativeArgsSizesGet(_: ?*anyopaque, count: *u32, buf_size: *u32) u16 {
        if (comptime builtin.os.tag != .wasi) return @backingInt(WasiError.nosys);
        var c: usize = 0;
        var s: usize = 0;
        const rc = std.os.wasi.args_sizes_get(&c, &s);
        count.* = @intCast(@min(c, std.math.maxInt(u32)));
        buf_size.* = @intCast(@min(s, std.math.maxInt(u32)));
        return @backingInt(rc);
    }

    fn nativeArgsGet(_: ?*anyopaque, ptrs_out: []u32, buf_out: []u8, guest_buf_base: u32) u16 {
        if (comptime builtin.os.tag != .wasi) return @backingInt(WasiError.nosys);
        if (ptrs_out.len == 0) return @backingInt(WasiError.success);
        var stack_ptrs: [256][*:0]u8 = undefined;
        const n = @min(ptrs_out.len, stack_ptrs.len);
        const rc = std.os.wasi.args_get(&stack_ptrs, buf_out.ptr);
        if (rc == .SUCCESS) {
            const base_addr = @intFromPtr(buf_out.ptr);
            for (0..n) |i| {
                const off = @intFromPtr(stack_ptrs[i]) - base_addr;
                ptrs_out[i] = guest_buf_base + @as(u32, @intCast(off));
            }
        }
        return @backingInt(rc);
    }

    fn nativeRandomGet(_: ?*anyopaque, buf: []u8) u16 {
        if (comptime builtin.os.tag != .wasi) return @backingInt(WasiError.nosys);
        return @backingInt(std.os.wasi.random_get(buf.ptr, buf.len));
    }

    fn nativeClockTimeGet(_: ?*anyopaque, clock_id: u32, precision: u64, time_out: *u64) u16 {
        if (comptime builtin.os.tag != .wasi) return @backingInt(WasiError.nosys);
        var ts: std.os.wasi.timestamp_t = 0;
        const rc = std.os.wasi.clock_time_get(@fromBackingInt(@intCast(clock_id)), precision, &ts);
        time_out.* = ts;
        return @backingInt(rc);
    }

    fn nativeSockSend(_: ?*anyopaque, fd: i32, iovs: []const []const u8, flags: u16, nsent: *u32) u16 {
        if (comptime builtin.os.tag != .wasi) return @backingInt(WasiError.nosys);
        var stack_iovs: [16]std.os.wasi.ciovec_t = undefined;
        const n = @min(iovs.len, stack_iovs.len);
        for (iovs[0..n], 0..) |s, i| {
            stack_iovs[i] = .{ .base = s.ptr, .len = s.len };
        }
        var sent: usize = 0;
        const rc = std.os.wasi.sock_send(fd, &stack_iovs, n, @bitCast(flags), &sent);
        nsent.* = @intCast(@min(sent, std.math.maxInt(u32)));
        return @backingInt(rc);
    }

    fn nativeSockRecv(_: ?*anyopaque, fd: i32, iovs: []const []u8, flags: u16, nread: *u32) u16 {
        if (comptime builtin.os.tag != .wasi) return @backingInt(WasiError.nosys);
        var stack_iovs: [16]std.os.wasi.iovec_t = undefined;
        const n = @min(iovs.len, stack_iovs.len);
        for (iovs[0..n], 0..) |s, i| {
            stack_iovs[i] = .{ .base = s.ptr, .len = s.len };
        }
        var read_n: usize = 0;
        var ro_flags: std.os.wasi.roflags_t = .{};
        const rc = std.os.wasi.sock_recv(fd, &stack_iovs, n, @bitCast(flags), &read_n, &ro_flags);
        nread.* = @intCast(@min(read_n, std.math.maxInt(u32)));
        return @backingInt(rc);
    }
};

pub fn resolveHostBackend(userdata: ?*anyopaque, store: *Store) ?*const WasiHostBackend {
    if (userdata) |u| {
        return @as(*const WasiHostBackend, @ptrCast(@alignCast(u)));
    }
    if (store.wasi_ctx) |ctx_ptr| {
        const ctx = @as(*WasiContext, @ptrCast(@alignCast(ctx_ptr)));
        if (ctx.host_backend) |hb| return hb;
    }
    if (comptime builtin.os.tag == .wasi) {
        return &WasiHostBackend.native_wasi;
    }
    return null;
}

pub const VirtualSocket = struct {
    addr: []const u8,
    port: u16,
    os_handle: i32 = -1,
    owned_handle: bool = false,
};

pub const WasiContext = struct {
    allocator: std.mem.Allocator,
    fds: std.ArrayList(?WasiFd),
    event_loop: ?*anyopaque = null,
    env: std.ArrayList([]const u8),
    args: std.ArrayList([]const u8),
    exit_code: ?u32 = null,
    io: WasiIO = .{},
    host_backend: ?*const WasiHostBackend = null,
    nested_forward_all: bool = false,
    // Virtual Clock
    virtual_clock_base: u64 = 0,
    virtual_clock_step: u64 = 1000, // 1us increment
    is_deterministic_time: bool = false,
    // Deterministic Entropy
    prng: ?std.Random.DefaultPrng = null,
    prng_seed: u64 = 0,
    thread_prngs: std.AutoHashMap(i32, std.Random.DefaultPrng),
    prng_mutex: BlockingMutex = .{},
    // I/O Quotas
    max_disk_write: usize = 0, // 0 = unlimited
    total_disk_written: usize = 0,
    max_open_fds: usize = 128,
    // Socket Sandboxing
    sockets: std.ArrayList(VirtualSocket) = .empty,
    socket_mutex: BlockingMutex = .{},
    allowed_ips: ?[]const []const u8 = null,
    allowed_ports: ?[]const u16 = null,
    max_connections: usize = 0,
    total_written_bytes: u64 = 0,
    crypto_key: [32]u8 = undefined,
    crypto_ctx: ?@import("../crypto.zig").WasiCryptoCtx = null,
    kv_engine: ?@import("../wasi_cloud.zig").WasiKeyValueEngine = null,
    blob_engine: ?@import("../wasi_cloud.zig").WasiBlobStoreEngine = null,
    fd_mutex: BlockingMutex = .{},
    tenant_quota: ?*@import("../../vm/tenant_quota.zig").TenantQuota = null,
    capability_guard: ?@import("../preview3/capability.zig").WasiCapabilityGuard = null,

    pub fn init(allocator: std.mem.Allocator) !WasiContext {
        var fds = std.ArrayList(?WasiFd).empty;
        errdefer fds.deinit(allocator);
        try fds.append(allocator, WasiFd{ .kind = .stdin, .rights_base = RIGHTS_FD_READ, .rights_inheriting = 0 });
        try fds.append(allocator, WasiFd{ .kind = .stdout, .rights_base = RIGHTS_FD_WRITE, .rights_inheriting = 0 });
        try fds.append(allocator, WasiFd{ .kind = .stderr, .rights_base = RIGHTS_FD_WRITE, .rights_inheriting = 0 });

        var key: [32]u8 = undefined;
        var io_rand = std.Random.IoSource{ .io = std.Options.debug_io };
        const rand = io_rand.interface();
        rand.bytes(&key);

        return .{
            .allocator = allocator,
            .fds = fds,
            .env = .empty,
            .args = .empty,
            .crypto_key = key,
            .thread_prngs = std.AutoHashMap(i32, std.Random.DefaultPrng).init(allocator),
        };
    }

    /// Sets a custom persistent crypto key for the context.
    pub fn setCryptoKey(self: *WasiContext, key: [32]u8) void {
        self.crypto_key = key;
    }

    pub fn getOrInitCryptoCtx(self: *WasiContext) *@import("../crypto.zig").WasiCryptoCtx {
        if (self.crypto_ctx == null) {
            self.crypto_ctx = @import("../crypto.zig").WasiCryptoCtx.init(self.allocator);
        }
        return &self.crypto_ctx.?;
    }

    pub fn getOrInitKvEngine(self: *WasiContext) *@import("../wasi_cloud.zig").WasiKeyValueEngine {
        if (self.kv_engine == null) {
            self.kv_engine = @import("../wasi_cloud.zig").WasiKeyValueEngine.init(self.allocator);
        }
        return &self.kv_engine.?;
    }

    pub fn getOrInitBlobEngine(self: *WasiContext) *@import("../wasi_cloud.zig").WasiBlobStoreEngine {
        if (self.blob_engine == null) {
            self.blob_engine = @import("../wasi_cloud.zig").WasiBlobStoreEngine.init(self.allocator);
        }
        return &self.blob_engine.?;
    }

    /// Register a host network socket in the WASI context, enforcing connection and tenant quotas.
    pub fn addSocket(self: *WasiContext, addr: []const u8, port: u16, os_handle: i32) !usize {
        return self.addSocketInternal(addr, port, os_handle, false);
    }

    /// Register an owned OS socket handle that will be closed automatically on closeSocket, trap cleanup, or deinit.
    pub fn addOwnedSocket(self: *WasiContext, addr: []const u8, port: u16, os_handle: i32) !usize {
        return self.addSocketInternal(addr, port, os_handle, true);
    }

    fn addSocketInternal(self: *WasiContext, addr: []const u8, port: u16, os_handle: i32, owned: bool) !usize {
        self.socket_mutex.lock();
        defer self.socket_mutex.unlock();

        var active_count: usize = 0;
        for (self.sockets.items) |s| {
            if (s.os_handle >= 0 or !s.owned_handle) {
                active_count += 1;
            }
        }
        if (self.max_connections > 0 and active_count >= self.max_connections) {
            return error.TooManyConnections;
        }
        if (self.tenant_quota) |tq| {
            if (!tq.reserveSocket()) return error.TenantQuotaExceeded;
        }
        errdefer if (self.tenant_quota) |tq| tq.releaseSocket();

        const idx = self.sockets.items.len;
        try self.sockets.append(self.allocator, .{
            .addr = addr,
            .port = port,
            .os_handle = os_handle,
            .owned_handle = owned,
        });
        return idx;
    }

    pub fn closeSocket(self: *WasiContext, idx: usize) void {
        self.socket_mutex.lock();
        defer self.socket_mutex.unlock();
        if (idx >= self.sockets.items.len) return;
        const sock = &self.sockets.items[idx];
        if (sock.owned_handle and sock.os_handle >= 0) {
            closeSocketHandle(sock.os_handle);
            sock.os_handle = -1;
            if (self.tenant_quota) |tq| tq.releaseSocket();
        }
    }

    pub fn cleanupOnTrap(self: *WasiContext) void {
        self.cleanupPendingResources();
    }

    pub fn cleanupPendingResources(self: *WasiContext) void {
        self.fd_mutex.lock();
        for (self.fds.items, 0..) |*maybe_fd, idx| {
            if (idx < 3) continue;
            if (maybe_fd.*) |*fd| {
                if (fd.kind == .file and fd.crypto_buffer != null and fd.dirty and fd.host_file != null) {
                    const aad = if (fd.resolved_host_path.len > 0) fd.resolved_host_path else fd.guest_path;
                    crypto_fs.encryptHostFile(self.allocator, fd.host_file.?, fd.crypto_buffer.?.items, self.crypto_key, aad) catch {};
                    fd.dirty = false;
                }
                if (fd.allocator == null) fd.allocator = self.allocator;
                if (fd.tenant_quota == null and fd.kind == .file) fd.tenant_quota = self.tenant_quota;
                fd.close();
                maybe_fd.* = null;
            }
        }
        self.fd_mutex.unlock();

        self.socket_mutex.lock();
        for (self.sockets.items) |*sock| {
            if (sock.owned_handle and sock.os_handle >= 0) {
                closeSocketHandle(sock.os_handle);
                sock.os_handle = -1;
            }
            if (self.tenant_quota) |tq| {
                tq.releaseSocket();
            }
        }
        self.sockets.clearRetainingCapacity();
        self.socket_mutex.unlock();
    }

    pub fn initAdvanced(
        allocator: std.mem.Allocator,
        deterministic_time: bool,
        seed: ?u64,
        max_disk_write: ?usize,
        max_open_fds: ?usize,
        max_connections: ?usize,
    ) !WasiContext {
        var ctx = try init(allocator);
        if (deterministic_time) {
            ctx.virtual_clock_base = 0;
            ctx.virtual_clock_step = 1000;
            ctx.is_deterministic_time = true;
        }
        if (seed) |s| {
            ctx.prng = std.Random.DefaultPrng.init(s);
            ctx.prng_seed = s;
        }
        if (max_disk_write) |m| {
            ctx.max_disk_write = m;
        }
        if (max_open_fds) |m| {
            ctx.max_open_fds = m;
        }
        if (max_connections) |m| {
            ctx.max_connections = m;
        }
        return ctx;
    }

    pub fn deinit(self: *WasiContext) void {
        self.cleanupPendingResources();
        for (self.fds.items) |*maybe_fd| {
            if (maybe_fd.*) |*fd| {
                if (fd.allocator == null) fd.allocator = self.allocator;
                fd.close();
            }
        }
        std.crypto.secureZero(u8, &self.crypto_key);
        self.fds.deinit(self.allocator);
        self.sockets.deinit(self.allocator);
        for (self.env.items) |e| {
            self.allocator.free(e);
        }
        self.env.deinit(self.allocator);
        for (self.args.items) |a| {
            self.allocator.free(a);
        }
        self.args.deinit(self.allocator);
        if (self.crypto_ctx) |*cctx| {
            cctx.deinit();
        }
        if (self.kv_engine) |*kv| {
            kv.deinit();
        }
        if (self.blob_engine) |*bs| {
            bs.deinit();
        }
        self.thread_prngs.deinit();
    }

    pub fn lockFds(self: *WasiContext) void {
        self.fd_mutex.lock();
    }

    pub fn lockSockets(self: *WasiContext) void {
        self.socket_mutex.lock();
    }

    pub fn addPreopen(self: *WasiContext, guest_path: []const u8, host_path: []const u8) !void {
        const guest_copy = try self.allocator.dupe(u8, guest_path);
        errdefer self.allocator.free(guest_copy);
        var host_dir = try std.Io.Dir.cwd().openDir(std.Options.debug_io, host_path, .{ .iterate = true });
        errdefer host_dir.close(std.Options.debug_io);
        try self.fds.append(self.allocator, WasiFd{
            .kind = .preopen_dir,
            .guest_path = guest_copy,
            .host_dir = host_dir,
            .rights_base = 0x3fffffff,
            .rights_inheriting = 0x3fffffff,
        });
    }

    pub fn addEnv(self: *WasiContext, key: []const u8, value: []const u8) !void {
        const item = try std.fmt.allocPrint(self.allocator, "{s}={s}", .{ key, value });
        try self.env.append(self.allocator, item);
    }

    pub fn addArg(self: *WasiContext, arg: []const u8) !void {
        const item = try self.allocator.dupe(u8, arg);
        try self.args.append(self.allocator, item);
    }
};
