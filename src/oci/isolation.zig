//! oci/isolation.zig - Linux Namespaces, Cgroups v2 Resource Limiting, and Sandboxing
const std = @import("std");
const vm = @import("../vm.zig");
const wasi = @import("../wasi.zig");
const preview2 = @import("../wasi/preview2.zig");
const async_net = @import("../wasi/async.zig");
const builtin = @import("builtin");
const zygos = @import("../zygos.zig");
const spec = @import("spec.zig");

pub var active_instances = &spec.active_instances;
pub var cpu_time_ms = &spec.cpu_time_ms;
pub var allocated_bytes = &spec.allocated_bytes;
pub var active_connections = &spec.active_connections;
pub var traps_total = &spec.traps_total;

pub fn deinitOci(allocator: std.mem.Allocator) void {
    _ = allocator;
}

/// Unshares Linux PID, Network, and Mount namespaces for bare-metal OCI process containment
pub fn unshareContainerNamespaces() !void {
    if (comptime builtin.os.tag == .linux) {
        const CLONE_NEWNS: usize = 0x00020000;
        const CLONE_NEWNET: usize = 0x40000000;
        const CLONE_NEWPID: usize = 0x20000000;
        const flags: usize = CLONE_NEWNS | CLONE_NEWNET | CLONE_NEWPID;
        if (comptime builtin.link_libc) {
            const c_api = struct {
                extern "c" fn unshare(f: c_int) c_int;
            };
            const res = c_api.unshare(@as(c_int, @intCast(flags)));
            if (res != 0) {
                const err: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
                return switch (err) {
                    .PERM, .ACCES => error.PermissionDenied,
                    else => error.ContainerIsolationFailed,
                };
            }
        } else {
            const res = std.os.linux.syscall1(std.os.linux.SYS.unshare, flags);
            const err = std.os.linux.errno(res);
            if (err != .SUCCESS) {
                return switch (err) {
                    .PERM, .ACCES => error.PermissionDenied,
                    else => error.ContainerIsolationFailed,
                };
            }
        }
    }
}

pub const NamespaceIsolationStatus = enum {
    isolated,
    unprivileged_host,
};

const MAX_ACTIVE_STORES: usize = 64;
var active_stores_registry: [MAX_ACTIVE_STORES]std.atomic.Value(?*vm.Store) = @splat(std.atomic.Value(?*vm.Store).init(null));

pub fn registerActiveStore(store: *vm.Store) !void {
    for (&active_stores_registry) |*slot| {
        if (slot.load(.acquire) == null) {
            if (slot.cmpxchgStrong(null, store, .acq_rel, .acquire) == null) return;
        }
    }
    return error.ActiveStoreRegistryFull;
}

pub fn unregisterActiveStore(store: *vm.Store) void {
    for (&active_stores_registry) |*slot| {
        if (slot.load(.acquire) == store) {
            _ = slot.cmpxchgStrong(store, null, .acq_rel, .acquire);
            return;
        }
    }
}

fn interruptAllActiveStores() void {
    for (&active_stores_registry) |*slot| {
        if (slot.load(.acquire)) |store| {
            @atomicStore(u64, &store.epoch_deadline, 0, .release);
        }
    }
}

extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const fn (u32) callconv(.winapi) bool, add: bool) bool;

fn windowsCtrlHandler(ctrl_type: u32) callconv(.winapi) bool {
    _ = ctrl_type;
    interruptAllActiveStores();
    return true;
}

fn posixSigHandler(sig: std.posix.SIG) callconv(.c) void {
    _ = sig;
    interruptAllActiveStores();
}

pub fn registerSignalHandlers() void {
    if (comptime builtin.os.tag == .windows) {
        _ = SetConsoleCtrlHandler(windowsCtrlHandler, true);
    } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
        const act: std.posix.Sigaction = .{
            .handler = .{ .handler = &posixSigHandler },
            .mask = std.mem.zeroes(std.posix.sigset_t),
            .flags = std.posix.SA.RESTART,
        };
        const wrapSigaction = struct {
            fn call(sig: std.posix.SIG, sig_act: *const std.posix.Sigaction) void {
                const RT = @typeInfo(@TypeOf(std.posix.sigaction)).@"fn".return_type.?;
                if (comptime @typeInfo(RT) == .error_union) {
                    std.posix.sigaction(sig, sig_act, null) catch {};
                } else {
                    std.posix.sigaction(sig, sig_act, null);
                }
            }
        }.call;
        wrapSigaction(std.posix.SIG.TERM, &act);
        wrapSigaction(std.posix.SIG.INT, &act);
        wrapSigaction(std.posix.SIG.QUIT, &act);
    }
}

pub const OciLogMultiplexer = struct {
    mutex: @import("../module.zig").BlockingMutex = .{},
    stdout_bytes: usize = 0,
    stderr_bytes: usize = 0,
    max_bytes: usize = 10 * 1024 * 1024, // 10 MB bound for container logs to prevent host DoS
    test_mode: bool = false,

    pub fn writeCallback(context: *anyopaque, fd: i32, buf: []const u8) i32 {
        const self = @as(*OciLogMultiplexer, @ptrCast(@alignCast(context)));

        self.mutex.lock();
        defer self.mutex.unlock();

        if (fd == 1) { // stdout
            if (self.stdout_bytes >= self.max_bytes) {
                return @intCast(buf.len);
            }
            const write_len = @min(buf.len, self.max_bytes - self.stdout_bytes);

            var clean_buf_space: [4096]u8 = undefined;
            const clean_buf = if (write_len <= 4096) clean_buf_space[0..write_len] else blk: {
                break :blk std.heap.page_allocator.alloc(u8, write_len) catch return -1;
            };
            defer if (write_len > 4096) std.heap.page_allocator.free(clean_buf);

            var i: usize = 0;
            for (buf[0..write_len]) |c| {
                if (c == '\n' or c == '\r' or c == '\t' or (c >= 32 and c < 127)) {
                    clean_buf[i] = c;
                    i += 1;
                } else {
                    clean_buf[i] = '?';
                    i += 1;
                }
            }

            if (!self.test_mode and !builtin.is_test) {
                const file = std.Io.File.stdout();
                file.writeStreamingAll(std.Options.debug_io, clean_buf[0..i]) catch return -1;
            }
            self.stdout_bytes += i;
            return @intCast(buf.len);
        } else if (fd == 2) { // stderr
            if (self.stderr_bytes >= self.max_bytes) {
                return @intCast(buf.len);
            }
            const write_len = @min(buf.len, self.max_bytes - self.stderr_bytes);

            var clean_buf_space: [4096]u8 = undefined;
            const clean_buf = if (write_len <= 4096) clean_buf_space[0..write_len] else blk: {
                break :blk std.heap.page_allocator.alloc(u8, write_len) catch return -1;
            };
            defer if (write_len > 4096) std.heap.page_allocator.free(clean_buf);

            var i: usize = 0;
            for (buf[0..write_len]) |c| {
                if (c == '\n' or c == '\r' or c == '\t' or (c >= 32 and c < 127)) {
                    clean_buf[i] = c;
                    i += 1;
                } else {
                    clean_buf[i] = '?';
                    i += 1;
                }
            }

            if (!self.test_mode and !builtin.is_test) {
                const file = std.Io.File.stderr();
                file.writeStreamingAll(std.Options.debug_io, clean_buf[0..i]) catch return -1;
            }
            self.stderr_bytes += i;
            return @intCast(buf.len);
        }
        return -1;
    }
};

pub fn applyCgroupsV2Limits(store: *vm.Store) void {
    if (comptime builtin.os.tag == .windows) {
        if (store.tenant_quota) |tq| {
            if (tq.limits.max_memory_bytes < std.math.maxInt(u64)) {
                store.setDynamicMemoryLimit(@intCast(tq.limits.max_memory_bytes));
                return;
            }
        }
        store.setDynamicMemoryLimit(512 * 1024 * 1024);
        return;
    }

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var base_path: []const u8 = "/sys/fs/cgroup";
    var is_v2 = true;

    // Detect if cgroups v2 is available
    if (std.Io.Dir.cwd().openFile(std.Options.debug_io, "/sys/fs/cgroup/cgroup.controllers", .{})) |file| {
        file.close(std.Options.debug_io);
    } else |_| {
        is_v2 = false;
    }

    if (is_v2) {
        // Try to read the cgroup sub-path for the current process from /proc/self/cgroup
        if (std.Io.Dir.cwd().openFile(std.Options.debug_io, "/proc/self/cgroup", .{})) |file| {
            defer file.close(std.Options.debug_io);
            var buf: [512]u8 = undefined;
            const c_read = struct {
                pub extern "c" fn read(fd: std.posix.socket_t, buf_ptr: [*]u8, count: usize) isize;
            };
            const rc = c_read.read(@intCast(file.handle), &buf, buf.len);
            const bytes_read: usize = if (rc > 0) @intCast(rc) else 0;
            if (bytes_read > 0) {
                const content = buf[0..bytes_read];
                var lines_it = std.mem.tokenizeAny(u8, content, "\n");
                while (lines_it.next()) |line| {
                    const trimmed = std.mem.trim(u8, line, " \r\t");
                    if (std.mem.startsWith(u8, trimmed, "0::")) {
                        const cgroup_path = trimmed[3..];
                        if (cgroup_path.len > 0 and !std.mem.eql(u8, cgroup_path, "/")) {
                            const full_path = std.fmt.allocPrint(allocator, "/sys/fs/cgroup{s}", .{cgroup_path}) catch break;
                            if (std.Io.Dir.cwd().openDir(std.Options.debug_io, full_path, .{})) |dir| {
                                dir.close(std.Options.debug_io);
                                base_path = full_path;
                            } else |_| {}
                        }
                        break;
                    }
                }
            }
        } else |_| {}

        // 1. Read memory limit from memory.max
        const mem_max_path = std.fmt.allocPrint(allocator, "{s}/memory.max", .{base_path}) catch return;
        if (std.Io.Dir.cwd().openFile(std.Options.debug_io, mem_max_path, .{})) |file| {
            defer file.close(std.Options.debug_io);
            var buf: [64]u8 = undefined;
            const c_read = struct {
                pub extern "c" fn read(fd: std.posix.socket_t, buf_ptr: [*]u8, count: usize) isize;
            };
            const rc = c_read.read(@intCast(file.handle), &buf, buf.len);
            const bytes_read: usize = if (rc > 0) @intCast(rc) else 0;
            if (bytes_read > 0) {
                const content = std.mem.trim(u8, buf[0..bytes_read], " \n\r\t");
                if (!std.mem.eql(u8, content, "max")) {
                    if (std.fmt.parseInt(i64, content, 10)) |val| {
                        if (val > 0) {
                            const current_quota = if (store.quota_allocator) |qa| qa.max_memory.load(.acquire) else std.math.maxInt(usize);
                            if (@as(usize, @intCast(val)) < current_quota) {
                                store.setDynamicMemoryLimit(@intCast(val));
                            }
                        }
                    } else |_| {}
                }
            }
        } else |_| {}

        // 2. Read CPU limit from cpu.max
        const cpu_max_path = std.fmt.allocPrint(allocator, "{s}/cpu.max", .{base_path}) catch return;
        if (std.Io.Dir.cwd().openFile(std.Options.debug_io, cpu_max_path, .{})) |file| {
            defer file.close(std.Options.debug_io);
            var buf: [128]u8 = undefined;
            const c_read = struct {
                pub extern "c" fn read(fd: std.posix.socket_t, buf_ptr: [*]u8, count: usize) isize;
            };
            const rc = c_read.read(@intCast(file.handle), &buf, buf.len);
            const bytes_read: usize = if (rc > 0) @intCast(rc) else 0;
            if (bytes_read > 0) {
                const content = std.mem.trim(u8, buf[0..bytes_read], " \n\r\t");
                var it = std.mem.tokenizeAny(u8, content, " ");
                const quota_str = it.next();
                const period_str = it.next();
                if (quota_str != null and period_str != null) {
                    if (!std.mem.eql(u8, quota_str.?, "max")) {
                        const quota = std.fmt.parseInt(i64, quota_str.?, 10) catch 0;
                        const period = std.fmt.parseInt(i64, period_str.?, 10) catch 100000;
                        if (quota > 0 and period > 0) {
                            const quota_us = std.math.mul(i64, quota, 1000) catch std.math.maxInt(i64);
                            const limit_ms = @divTrunc(quota_us, period);
                            const ticks = @max(1, @divTrunc(limit_ms, 10));
                            if (store.epoch_ptr) |epoch_ptr| {
                                const cur_epoch = @atomicLoad(u64, epoch_ptr, .acquire);
                                const new_deadline = cur_epoch + @as(u64, @intCast(ticks));
                                const cur_deadline = @atomicLoad(u64, &store.epoch_deadline, .acquire);
                                if (new_deadline < cur_deadline) {
                                    @atomicStore(u64, &store.epoch_deadline, new_deadline, .release);
                                }
                            }
                        }
                    }
                }
            }
        } else |_| {}
    } else {
        // Fallback for cgroups v1
        // 1. Read cgroups v1 memory limit
        if (std.Io.Dir.cwd().openFile(std.Options.debug_io, "/sys/fs/cgroup/memory/memory.limit_in_bytes", .{})) |file| {
            defer file.close(std.Options.debug_io);
            var buf: [64]u8 = undefined;
            const c_read = struct {
                pub extern "c" fn read(fd: std.posix.socket_t, buf_ptr: [*]u8, count: usize) isize;
            };
            const rc = c_read.read(@intCast(file.handle), &buf, buf.len);
            const bytes_read: usize = if (rc > 0) @intCast(rc) else 0;
            if (bytes_read > 0) {
                const content = std.mem.trim(u8, buf[0..bytes_read], " \n\r\t");
                if (std.fmt.parseInt(i64, content, 10)) |val| {
                    if (val > 0 and val < 9000000000000000000) {
                        const current_quota = if (store.quota_allocator) |qa| qa.max_memory.load(.acquire) else std.math.maxInt(usize);
                        if (@as(usize, @intCast(val)) < current_quota) {
                            store.setDynamicMemoryLimit(@intCast(val));
                        }
                    }
                } else |_| {}
            }
        } else |_| {}

        // 2. Read cgroups v1 CPU limit
        var quota: i64 = -1;
        var period: i64 = 100000;

        if (std.Io.Dir.cwd().openFile(std.Options.debug_io, "/sys/fs/cgroup/cpu/cpu.cfs_quota_us", .{})) |file| {
            defer file.close(std.Options.debug_io);
            var buf: [64]u8 = undefined;
            const c_read = struct {
                pub extern "c" fn read(fd: std.posix.socket_t, buf_ptr: [*]u8, count: usize) isize;
            };
            const rc = c_read.read(@intCast(file.handle), &buf, buf.len);
            const bytes_read: usize = if (rc > 0) @intCast(rc) else 0;
            if (bytes_read > 0) {
                const content = std.mem.trim(u8, buf[0..bytes_read], " \n\r\t");
                quota = std.fmt.parseInt(i64, content, 10) catch -1;
            }
        } else |_| {}

        if (std.Io.Dir.cwd().openFile(std.Options.debug_io, "/sys/fs/cgroup/cpu/cpu.cfs_period_us", .{})) |file| {
            defer file.close(std.Options.debug_io);
            var buf: [64]u8 = undefined;
            const c_read = struct {
                pub extern "c" fn read(fd: std.posix.socket_t, buf_ptr: [*]u8, count: usize) isize;
            };
            const rc = c_read.read(@intCast(file.handle), &buf, buf.len);
            const bytes_read: usize = if (rc > 0) @intCast(rc) else 0;
            if (bytes_read > 0) {
                const content = std.mem.trim(u8, buf[0..bytes_read], " \n\r\t");
                period = std.fmt.parseInt(i64, content, 10) catch 100000;
            }
        } else |_| {}

        if (quota > 0 and period > 0) {
            const quota_us = std.math.mul(i64, quota, 1000) catch std.math.maxInt(i64);
            const limit_ms = @divTrunc(quota_us, period);
            const ticks = @max(1, @divTrunc(limit_ms, 10));
            if (store.epoch_ptr) |epoch_ptr| {
                const cur_epoch = @atomicLoad(u64, epoch_ptr, .acquire);
                const new_deadline = cur_epoch + @as(u64, @intCast(ticks));
                const cur_deadline = @atomicLoad(u64, &store.epoch_deadline, .acquire);
                if (new_deadline < cur_deadline) {
                    @atomicStore(u64, &store.epoch_deadline, new_deadline, .release);
                }
            }
        }
    }
}

pub fn enforceLinuxNamespaceIsolation() !NamespaceIsolationStatus {
    if (comptime builtin.os.tag == .linux) {
        const CLONE_NEWNS: usize = 0x00020000;
        const CLONE_NEWCGROUP: usize = 0x02000000;
        const CLONE_NEWUTS: usize = 0x04000000;
        const CLONE_NEWIPC: usize = 0x08000000;
        const CLONE_NEWPID: usize = 0x20000000;
        const CLONE_NEWNET: usize = 0x40000000;

        const flags = CLONE_NEWNS | CLONE_NEWCGROUP | CLONE_NEWUTS | CLONE_NEWIPC | CLONE_NEWPID | CLONE_NEWNET;
        if (comptime builtin.link_libc) {
            const c_api = struct {
                extern "c" fn unshare(f: c_int) c_int;
            };
            const res = c_api.unshare(@as(c_int, @intCast(flags)));
            if (res != 0) {
                const err: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
                if (err == .PERM or err == .ACCES or err == .NOSYS) {
                    return .unprivileged_host;
                }
                return error.ContainerIsolationFailed;
            }
        } else {
            const res = std.os.linux.syscall1(std.os.linux.SYS.unshare, flags);
            const err = std.os.linux.errno(res);
            if (err != .SUCCESS) {
                if (err == .PERM or err == .ACCES or err == .NOSYS) {
                    return .unprivileged_host;
                }
                return error.ContainerIsolationFailed;
            }
        }
        return .isolated;
    }
    return .unprivileged_host;
}
