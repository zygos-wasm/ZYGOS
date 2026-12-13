const std = @import("std");
const builtin = @import("builtin");
const cgroup_v2 = @import("cgroup_v2.zig");
const job_object = @import("job_object.zig");

pub const ProcessLimits = struct {
    memory_max_bytes: ?usize = null,
    cpu_max_quota_us: ?u64 = null,
    cpu_period_us: u64 = 100_000,
    cpu_rate_percent: ?u32 = null,
    pids_max: ?u32 = null,
};

pub const WorkerProcessHandle = struct {
    inner: union(enum) {
        job_worker: job_object.WorkerProcess,
        posix_pid: std.posix.pid_t,
        dummy: void,
    },

    pub fn wait(self: *WorkerProcessHandle, timeout_ms: u32) !u32 {
        switch (self.inner) {
            .job_worker => |*w| return w.wait(timeout_ms),
            .posix_pid => |pid| {
                if (comptime builtin.os.tag == .linux) {
                    const c = struct {
                        pub extern "c" fn nanosleep(req: *const std.posix.timespec, rem: ?*std.posix.timespec) c_int;
                    };
                    var status: i32 = 0;
                    const start_ms = std.Io.Clock.awake.now(std.Options.debug_io).toMilliseconds();
                    while (true) {
                        const res = std.c.waitpid(pid, &status, std.os.linux.W.NOHANG);
                        if (res > 0) {
                            const status_u32 = @as(u32, @bitCast(status));
                            if (std.posix.W.IFEXITED(status_u32)) {
                                return std.posix.W.EXITSTATUS(status_u32);
                            } else if (std.posix.W.IFSIGNALED(status_u32)) {
                                return 128 + @as(u32, @intCast(@backingInt(std.posix.W.TERMSIG(status_u32))));
                            }
                            return error.WaitFailed;
                        } else if (res < 0) {
                            const err: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
                            if (err == .INTR) continue;
                            return error.WaitFailed;
                        }
                        if (timeout_ms != std.math.maxInt(u32)) {
                            const elapsed = std.Io.Clock.awake.now(std.Options.debug_io).toMilliseconds() - start_ms;
                            if (elapsed >= @as(i64, timeout_ms)) return error.Timeout;
                        }
                        const ts = std.posix.timespec{ .sec = 0, .nsec = 5_000_000 };
                        _ = c.nanosleep(&ts, null);
                    }
                }
                return error.PlatformNotSupported;
            },
            .dummy => return 0,
        }
    }

    pub fn terminate(self: *WorkerProcessHandle) !void {
        switch (self.inner) {
            .job_worker => |*w| try w.terminate(1),
            .posix_pid => |pid| {
                if (comptime builtin.os.tag == .linux) {
                    _ = std.posix.kill(pid, std.posix.SIG.KILL) catch {};
                    return;
                }
                return error.PlatformNotSupported;
            },
            .dummy => {},
        }
    }

    pub fn deinit(self: *WorkerProcessHandle) void {
        switch (self.inner) {
            .job_worker => |*w| w.deinit(),
            else => {},
        }
    }
};

pub const TenantWorkerManager = struct {
    allocator: std.mem.Allocator,
    tenant_id: []const u8,
    limits: ProcessLimits,
    backend: union(enum) {
        cgroup: cgroup_v2.CgroupV2Tenant,
        job: job_object.JobObjectTenant,
        unsupported: void,
    },

    pub fn init(allocator: std.mem.Allocator, tenant_id: []const u8, limits: ProcessLimits) !TenantWorkerManager {
        return initWithDelegationPolicy(allocator, tenant_id, limits, true);
    }

    pub fn initStrict(allocator: std.mem.Allocator, tenant_id: []const u8, limits: ProcessLimits) !TenantWorkerManager {
        return initWithDelegationPolicy(allocator, tenant_id, limits, false);
    }

    fn initWithDelegationPolicy(
        allocator: std.mem.Allocator,
        tenant_id: []const u8,
        limits: ProcessLimits,
        allow_unprivileged_fallback: bool,
    ) !TenantWorkerManager {
        const id_copy = try allocator.dupe(u8, tenant_id);
        errdefer allocator.free(id_copy);

        if (comptime builtin.os.tag == .windows) {
            const job_limits = job_object.JobObjectLimits{
                .memory_max_bytes = limits.memory_max_bytes,
                .cpu_rate_percent = limits.cpu_rate_percent,
                .active_processes_max = limits.pids_max,
                .kill_on_close = true,
                .die_on_unhandled_exception = true,
            };
            const job = try job_object.JobObjectTenant.init(tenant_id, job_limits);
            return TenantWorkerManager{
                .allocator = allocator,
                .tenant_id = id_copy,
                .limits = limits,
                .backend = .{ .job = job },
            };
        } else if (comptime builtin.os.tag == .linux) {
            const base_path = cgroup_v2.CgroupV2Tenant.discoverDelegatedBase(allocator) catch |err| {
                if (allow_unprivileged_fallback and err == error.CgroupDelegationUnavailable) {
                    return TenantWorkerManager{
                        .allocator = allocator,
                        .tenant_id = id_copy,
                        .limits = limits,
                        .backend = .{ .unsupported = {} },
                    };
                }
                return err;
            };
            defer allocator.free(base_path);

            const cg_limits = cgroup_v2.CgroupLimits{
                .memory_max_bytes = limits.memory_max_bytes,
                .cpu_max_quota_us = limits.cpu_max_quota_us,
                .cpu_period_us = limits.cpu_period_us,
                .pids_max = limits.pids_max,
            };
            const cg = try cgroup_v2.CgroupV2Tenant.initTenant(allocator, base_path, tenant_id, cg_limits);
            return TenantWorkerManager{
                .allocator = allocator,
                .tenant_id = id_copy,
                .limits = limits,
                .backend = .{ .cgroup = cg },
            };
        } else {
            return TenantWorkerManager{
                .allocator = allocator,
                .tenant_id = id_copy,
                .limits = limits,
                .backend = .{ .unsupported = {} },
            };
        }
    }

    pub fn spawnWorker(self: *TenantWorkerManager, argv: []const []const u8) !WorkerProcessHandle {
        switch (self.backend) {
            .job => |*j| {
                const w = try j.spawnWorker(self.allocator, argv);
                return WorkerProcessHandle{
                    .inner = .{ .job_worker = w },
                };
            },
            .cgroup => |*cg| {
                if (comptime builtin.os.tag == .linux) {
                    if (argv.len == 0) return error.InvalidArguments;
                    // Pre-allocate all C strings BEFORE fork/clone3 to prevent post-fork heap mutex deadlock
                    const c_argv = try self.allocator.alloc(?[*:0]const u8, argv.len + 1);
                    defer self.allocator.free(c_argv);
                    const duped = try self.allocator.alloc([:0]u8, argv.len);
                    var filled: usize = 0;
                    defer {
                        for (duped[0..filled]) |s| self.allocator.free(s);
                        self.allocator.free(duped);
                    }
                    for (argv, 0..) |arg, i| {
                        if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidArguments;
                        duped[i] = try self.allocator.dupeSentinel(u8, arg, 0);
                        filled = i + 1;
                        c_argv[i] = duped[i].ptr;
                    }
                    c_argv[argv.len] = null;

                    const pid = try cg.spawnWorkerProcess();
                    if (pid == 0) {
                        // Close all non-standard file descriptors >= 3 before execve (CLOSE_RANGE_CLOEXEC = 4)
                        _ = std.os.linux.syscall3(.close_range, 3, std.math.maxInt(u32), 4);
                        _ = std.c.execve(c_argv[0].?, @ptrCast(c_argv.ptr), @ptrCast(std.c.environ));
                        std.os.linux.exit_group(127);
                    }
                    return WorkerProcessHandle{
                        .inner = .{ .posix_pid = pid },
                    };
                }
                return error.PlatformNotSupported;
            },
            .unsupported => return error.PlatformNotSupported,
        }
    }

    pub fn terminateAll(self: *TenantWorkerManager) !void {
        switch (self.backend) {
            .job => |*j| try j.terminate(1),
            .cgroup => |*cg| try cg.killAndCleanup(),
            .unsupported => {},
        }
    }

    pub fn deinit(self: *TenantWorkerManager) void {
        switch (self.backend) {
            .job => |*j| j.deinit(),
            .cgroup => |*cg| cg.deinit(),
            .unsupported => {},
        }
        self.allocator.free(self.tenant_id);
    }
};
