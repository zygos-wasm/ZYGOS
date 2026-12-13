//! cgroup_v2.zig — Linux cgroups v2 granular isolation, delegation & controller sandboxing
//!
//! Enforces memory.max, memory.high, memory.swap.max=0, memory.oom.group=1,
//! cpu.max (hard CFS quota), cpu.weight, and pids.max with atomic clone3 into cgroup.

const std = @import("std");
const builtin = @import("builtin");

pub const CgroupLimits = struct {
    memory_max_bytes: ?u64 = null,
    memory_high_bytes: ?u64 = null,
    memory_swap_max: u64 = 0,
    oom_group: bool = true,
    cpu_max_quota_us: ?u64 = null,
    cpu_period_us: u64 = 100_000,
    cpu_weight: u32 = 100,
    pids_max: ?u32 = null,
};

pub const CloneArgs = extern struct {
    flags: u64 = 0,
    pidfd: u64 = 0,
    child_tid: u64 = 0,
    parent_tid: u64 = 0,
    exit_signal: u64 = 0,
    stack: u64 = 0,
    stack_size: u64 = 0,
    tls: u64 = 0,
    set_tid: u64 = 0,
    set_tid_size: u64 = 0,
    cgroup: u64 = 0,
};

comptime {
    std.debug.assert(@sizeOf(CloneArgs) == 88);
}

pub const CLONE_INTO_CGROUP: u64 = 0x200000000;

const PollFd = extern struct {
    fd: c_int,
    events: i16,
    revents: i16,
};
const POLLPRI: i16 = 0x0002;

const linux_io = struct {
    pub extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
    pub extern "c" fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
    pub extern "c" fn close(fd: c_int) c_int;
    pub extern "c" fn rmdir(path: [*:0]const u8) c_int;
    pub extern "c" fn mkdir(path: [*:0]const u8, mode: u32) c_int;
    pub extern "c" fn poll(fds: [*]PollFd, nfds: usize, timeout: c_int) c_int;
    pub extern "c" fn lseek(fd: c_int, offset: i64, whence: c_int) i64;
};

fn makeDir(path: []const u8) !void {
    var buf: [1024]u8 = undefined;
    if (path.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const rc = linux_io.mkdir(@ptrCast(&buf), 0o755);
    if (rc < 0) {
        const err: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
        if (err != .EXIST) return error.CgroupDirFailed;
    }
}

fn writeAllFd(fd: c_int, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        const rc = linux_io.write(fd, data[off..].ptr, data.len - off);
        if (rc < 0) {
            const err: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
            if (err == .INTR) continue;
            return error.CgroupWriteFailed;
        }
        if (rc == 0) return error.CgroupWriteFailed;
        off += @intCast(rc);
    }
}

fn writeCgroupPath(path: []const u8, data: []const u8) !void {
    const fd = try std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .WRONLY }, 0);
    defer _ = linux_io.close(fd);
    try writeAllFd(fd, data);
}

fn validateTenantId(tenant_id: []const u8) !void {
    if (tenant_id.len == 0 or tenant_id.len > 128) return error.InvalidTenantId;
    if (std.mem.eql(u8, tenant_id, ".") or std.mem.eql(u8, tenant_id, "..")) return error.InvalidTenantId;
    if (std.mem.indexOf(u8, tenant_id, "..") != null) return error.InvalidTenantId;
    for (tenant_id) |ch| {
        if (ch == '/' or ch == '\\' or ch == 0) return error.InvalidTenantId;
    }
}

fn removeDir(path: []const u8) void {
    var buf: [1024]u8 = undefined;
    if (path.len >= buf.len) return;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    _ = linux_io.rmdir(@ptrCast(&buf));
}

pub const CgroupV2Tenant = struct {
    allocator: std.mem.Allocator,
    base_path: []const u8,
    tenant_path: []const u8,
    cgroup_fd: if (builtin.os.tag == .linux) std.posix.fd_t else c_int = -1,

    pub fn discoverDelegatedBase(allocator: std.mem.Allocator) ![]const u8 {
        if (comptime builtin.os.tag != .linux) {
            return error.PlatformNotSupported;
        }

        const proc_cgroup = std.posix.openat(std.posix.AT.FDCWD, "/proc/self/cgroup", .{ .ACCMODE = .RDONLY }, 0) catch {
            return error.CgroupDelegationUnavailable;
        };
        defer _ = linux_io.close(proc_cgroup);

        var buf: [1024]u8 = undefined;
        const rc = linux_io.read(proc_cgroup, &buf, buf.len);
        if (rc <= 0) return error.CgroupDelegationUnavailable;
        const bytes_read: usize = @intCast(rc);

        const content = buf[0..bytes_read];
        var is_v2 = false;
        var subpath: []const u8 = "";

        var lines = std.mem.tokenizeAny(u8, content, "\n");
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \r\t");
            if (std.mem.startsWith(u8, trimmed, "0::")) {
                is_v2 = true;
                subpath = trimmed[3..];
                break;
            } else if (std.mem.indexOf(u8, trimmed, ":") != null) {
                // cgroups v1 controller line detected
                const first_colon = std.mem.indexOf(u8, trimmed, ":").?;
                if (!std.mem.eql(u8, trimmed[0..first_colon], "0")) {
                    return error.CgroupV2Required;
                }
            }
        }

        if (!is_v2) return error.CgroupV2Required;

        const full_path = if (subpath.len > 0 and !std.mem.eql(u8, subpath, "/"))
            try std.fmt.allocPrint(allocator, "/sys/fs/cgroup{s}", .{subpath})
        else
            try allocator.dupe(u8, "/sys/fs/cgroup");

        // Validate write delegation on cgroup.subtree_control
        var ctrl_buf: [1024]u8 = undefined;
        const ctrl_path = try std.fmt.bufPrint(&ctrl_buf, "{s}/cgroup.subtree_control", .{full_path});

        const ctrl_fd = std.posix.openat(std.posix.AT.FDCWD, ctrl_path, .{ .ACCMODE = .WRONLY }, 0) catch {
            allocator.free(full_path);
            return error.CgroupDelegationUnavailable;
        };
        _ = linux_io.close(ctrl_fd);

        return full_path;
    }

    pub fn prepareSupervisorLeaf(base_path: []const u8) !void {
        if (comptime builtin.os.tag != .linux) return error.PlatformNotSupported;

        var buf: [1024]u8 = undefined;

        // Create supervisor leaf directory: <base>/supervisor
        const supervisor_path = try std.fmt.bufPrint(&buf, "{s}/supervisor", .{base_path});
        try makeDir(supervisor_path);

        // Move current PID into <base>/supervisor/cgroup.procs
        const procs_path = try std.fmt.bufPrint(&buf, "{s}/supervisor/cgroup.procs", .{base_path});
        const pid = std.os.linux.getpid();
        var pid_buf: [32]u8 = undefined;
        const pid_str = try std.fmt.bufPrint(&pid_buf, "{d}\n", .{pid});
        try writeCgroupPath(procs_path, pid_str);

        // Enable controllers in parent subtree: +cpu +memory +pids +io
        const subtree_path = try std.fmt.bufPrint(&buf, "{s}/cgroup.subtree_control", .{base_path});
        try writeCgroupPath(subtree_path, "+cpu +memory +pids +io\n");
    }

    pub fn initTenant(allocator: std.mem.Allocator, base_path: []const u8, tenant_id: []const u8, limits: CgroupLimits) !CgroupV2Tenant {
        if (comptime builtin.os.tag != .linux) return error.PlatformNotSupported;
        try validateTenantId(tenant_id);

        try prepareSupervisorLeaf(base_path);

        const base_copy = try allocator.dupe(u8, base_path);
        errdefer allocator.free(base_copy);

        const tenant_path = try std.fmt.allocPrint(allocator, "{s}/zygos-tenant-{s}", .{ base_path, tenant_id });
        errdefer allocator.free(tenant_path);

        try makeDir(tenant_path);
        errdefer removeDir(tenant_path);

        var self = CgroupV2Tenant{
            .allocator = allocator,
            .base_path = base_copy,
            .tenant_path = tenant_path,
            .cgroup_fd = -1,
        };

        try self.applyLimits(limits);

        // Open directory fd for CLONE_INTO_CGROUP using POSIX flags
        const dir_fd = try std.posix.openat(
            std.posix.AT.FDCWD,
            tenant_path,
            .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true },
            0,
        );
        self.cgroup_fd = dir_fd;

        return self;
    }

    pub fn applyLimits(self: *CgroupV2Tenant, limits: CgroupLimits) !void {
        if (comptime builtin.os.tag != .linux) return error.PlatformNotSupported;

        var buf: [1024]u8 = undefined;
        var val_buf: [128]u8 = undefined;

        // 1. memory.max
        if (limits.memory_max_bytes) |max_mem| {
            const p = try std.fmt.bufPrint(&buf, "{s}/memory.max", .{self.tenant_path});
            const val = try std.fmt.bufPrint(&val_buf, "{d}\n", .{max_mem});
            try writeCgroupPath(p, val);

            // memory.high ~85%
            const high_mem = limits.memory_high_bytes orelse (max_mem * 85 / 100);
            const p_high = try std.fmt.bufPrint(&buf, "{s}/memory.high", .{self.tenant_path});
            const high_val = try std.fmt.bufPrint(&val_buf, "{d}\n", .{high_mem});
            writeCgroupPath(p_high, high_val) catch {};
        }

        // 2. memory.swap.max = 0
        {
            const p = try std.fmt.bufPrint(&buf, "{s}/memory.swap.max", .{self.tenant_path});
            const val = try std.fmt.bufPrint(&val_buf, "{d}\n", .{limits.memory_swap_max});
            writeCgroupPath(p, val) catch {};
        }

        // 3. memory.oom.group = 1
        if (limits.oom_group) {
            const p = try std.fmt.bufPrint(&buf, "{s}/memory.oom.group", .{self.tenant_path});
            writeCgroupPath(p, "1\n") catch {};
        }

        // 4. cpu.max = quota period
        if (limits.cpu_max_quota_us) |quota| {
            const p = try std.fmt.bufPrint(&buf, "{s}/cpu.max", .{self.tenant_path});
            const val = try std.fmt.bufPrint(&val_buf, "{d} {d}\n", .{ quota, limits.cpu_period_us });
            try writeCgroupPath(p, val);
        }

        // 5. cpu.weight
        {
            const p = try std.fmt.bufPrint(&buf, "{s}/cpu.weight", .{self.tenant_path});
            const val = try std.fmt.bufPrint(&val_buf, "{d}\n", .{limits.cpu_weight});
            writeCgroupPath(p, val) catch {};
        }

        // 6. pids.max
        if (limits.pids_max) |max_pids| {
            const p = try std.fmt.bufPrint(&buf, "{s}/pids.max", .{self.tenant_path});
            const val = try std.fmt.bufPrint(&val_buf, "{d}\n", .{max_pids});
            try writeCgroupPath(p, val);
        }
    }

    pub fn spawnWorkerProcess(self: *CgroupV2Tenant) !std.posix.pid_t {
        if (comptime builtin.os.tag != .linux) return error.PlatformNotSupported;
        if (self.cgroup_fd < 0) return error.InvalidHandle;

        var args = CloneArgs{
            .flags = CLONE_INTO_CGROUP,
            .exit_signal = @intCast(@backingInt(std.os.linux.SIG.CHLD)),
            .cgroup = @intCast(self.cgroup_fd),
        };

        const res = std.os.linux.syscall2(.clone3, @intFromPtr(&args), @sizeOf(CloneArgs));
        const signed_res: isize = @bitCast(res);
        if (signed_res < 0) {
            const errno_val = std.posix.errno(signed_res);
            if (errno_val == .NOSYS) {
                var sync_pipe: [2]std.posix.fd_t = undefined;
                if (std.os.linux.errno(std.os.linux.pipe2(&sync_pipe, .{ .CLOEXEC = true })) != .SUCCESS) {
                    return error.SystemResources;
                }
                const raw_pid = std.c.fork();
                if (raw_pid < 0) {
                    _ = linux_io.close(sync_pipe[0]);
                    _ = linux_io.close(sync_pipe[1]);
                    return error.SystemResources;
                }
                const pid: std.posix.pid_t = @intCast(raw_pid);
                if (pid == 0) {
                    _ = linux_io.close(sync_pipe[1]);
                    var go_byte: [1]u8 = undefined;
                    const n = linux_io.read(sync_pipe[0], &go_byte, 1);
                    _ = linux_io.close(sync_pipe[0]);
                    if (n != 1 or go_byte[0] != 'G') {
                        std.os.linux.exit_group(127);
                    }
                    return 0;
                }
                _ = linux_io.close(sync_pipe[0]);
                errdefer {
                    _ = std.posix.kill(pid, std.posix.SIG.KILL) catch {};
                    _ = linux_io.close(sync_pipe[1]);
                    var wait_status: i32 = 0;
                    while (true) {
                        const w = std.c.waitpid(pid, &wait_status, 0);
                        if (w >= 0) break;
                        const e: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
                        if (e != .INTR) break;
                    }
                }
                var p_buf: [1024]u8 = undefined;
                const p = try std.fmt.bufPrint(&p_buf, "{s}/cgroup.procs", .{self.tenant_path});
                var pid_str_buf: [32]u8 = undefined;
                const pid_str = try std.fmt.bufPrint(&pid_str_buf, "{d}\n", .{pid});
                try writeCgroupPath(p, pid_str);
                _ = linux_io.write(sync_pipe[1], "G", 1);
                _ = linux_io.close(sync_pipe[1]);
                return pid;
            }
            return switch (errno_val) {
                .NOMEM => error.OutOfMemory,
                .AGAIN => error.ProcessLimitReached,
                .PERM => error.PermissionDenied,
                else => error.SystemResources,
            };
        }

        return @intCast(res);
    }

    pub fn readOomKillCount(self: *const CgroupV2Tenant) u64 {
        if (comptime builtin.os.tag != .linux) return 0;
        var buf: [1024]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "{s}/memory.events", .{self.tenant_path}) catch return 0;
        const fd = std.posix.openat(std.posix.AT.FDCWD, p, .{ .ACCMODE = .RDONLY }, 0) catch return 0;
        defer _ = linux_io.close(fd);

        var content_buf: [1024]u8 = undefined;
        const rc = linux_io.read(fd, &content_buf, content_buf.len);
        if (rc <= 0) return 0;
        const n: usize = @intCast(rc);

        var lines = std.mem.tokenizeAny(u8, content_buf[0..n], "\n");
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "oom_kill ")) {
                return std.fmt.parseInt(u64, line[9..], 10) catch 0;
            }
        }
        return 0;
    }

    pub fn readCpuUsageUsec(self: *const CgroupV2Tenant) u64 {
        if (comptime builtin.os.tag != .linux) return 0;
        var buf: [1024]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "{s}/cpu.stat", .{self.tenant_path}) catch return 0;
        const fd = std.posix.openat(std.posix.AT.FDCWD, p, .{ .ACCMODE = .RDONLY }, 0) catch return 0;
        defer _ = linux_io.close(fd);

        var content_buf: [1024]u8 = undefined;
        const rc = linux_io.read(fd, &content_buf, content_buf.len);
        if (rc <= 0) return 0;
        const n: usize = @intCast(rc);

        var lines = std.mem.tokenizeAny(u8, content_buf[0..n], "\n");
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "usage_usec ")) {
                return std.fmt.parseInt(u64, line[11..], 10) catch 0;
            }
        }
        return 0;
    }

    pub fn killAndCleanup(self: *CgroupV2Tenant) !void {
        if (comptime builtin.os.tag != .linux) return error.PlatformNotSupported;

        var buf: [1024]u8 = undefined;

        // Write 1 to cgroup.kill
        const kill_path = try std.fmt.bufPrint(&buf, "{s}/cgroup.kill", .{self.tenant_path});
        if (std.posix.openat(std.posix.AT.FDCWD, kill_path, .{ .ACCMODE = .WRONLY }, 0)) |kfd| {
            defer _ = linux_io.close(kfd);
            _ = linux_io.write(kfd, "1\n", 2);
        } else |_| {}

        if (self.cgroup_fd >= 0) {
            _ = linux_io.close(self.cgroup_fd);
            self.cgroup_fd = -1;
        }

        // Await populated == 0 without busy-spin (using poll POLLPRI on cgroup.events)
        const events_path = try std.fmt.bufPrint(&buf, "{s}/cgroup.events", .{self.tenant_path});
        if (std.posix.openat(std.posix.AT.FDCWD, events_path, .{ .ACCMODE = .RDONLY }, 0)) |efd| {
            defer _ = linux_io.close(efd);
            var attempts: usize = 0;
            while (attempts < 50) : (attempts += 1) {
                _ = linux_io.lseek(efd, 0, 0); // SEEK_SET = 0
                var e_buf: [256]u8 = undefined;
                const rc = linux_io.read(efd, &e_buf, e_buf.len);
                if (rc > 0) {
                    const n: usize = @intCast(rc);
                    if (std.mem.indexOf(u8, e_buf[0..n], "populated 0") != null) {
                        break;
                    }
                }

                var pfd = [_]PollFd{.{
                    .fd = efd,
                    .events = POLLPRI,
                    .revents = 0,
                }};
                _ = linux_io.poll(&pfd, 1, 10); // 10ms timeout blocking sleep in kernel
            }
        } else |_| {}

        removeDir(self.tenant_path);
    }

    pub fn deinit(self: *CgroupV2Tenant) void {
        self.killAndCleanup() catch {};
        self.allocator.free(self.base_path);
        self.allocator.free(self.tenant_path);
    }
};
