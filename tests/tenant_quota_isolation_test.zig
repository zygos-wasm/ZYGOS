//! tests/tenant_quota_isolation_test.zig
//!
//! Multi-Tenant Granular Quota & OS-Level Process Isolation Test Suite
//! Validates Camada A (In-Process Atomic CAS accounting for Memory, Table, Instance, FD, Socket)
//! and Camada B (Windows Job Objects & Linux cgroups v2 sandboxing).

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const vm = zygos.vm;
const TenantQuota = vm.TenantQuota;
const TenantLimits = vm.TenantLimits;

test "Camada A: In-process memory quota enforcement and rollback" {
    const allocator = std.testing.allocator;

    const limits = TenantLimits{
        .max_memory_bytes = 128 * 1024, // 2 Wasm pages (128 KB)
    };

    const quota = try TenantQuota.create(allocator, "tenant-alpha", limits);
    defer quota.unref();

    var store = vm.Store.init(allocator);
    defer store.deinit();

    // Create a memory instance with 1 initial page (64 KB)
    var mem = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 10 });
    mem.tenant_quota = quota.ref();
    try std.testing.expect(quota.reserveMemory(mem.data.len));
    try store.mems.append(allocator, mem);

    const mem_ptr = &store.mems.items[0];

    // Initial allocation consumed 64 KB
    try std.testing.expectEqual(@as(u64, 64 * 1024), quota.getAllocatedMemoryBytes());

    // Attempting to grow by 2 pages (128 KB) would require 192 KB total > 128 KB limit
    const grow_fail = try mem_ptr.grow(allocator, 2);
    try std.testing.expectEqual(@as(i64, -1), grow_fail);

    // Verify atomic rollback: memory usage remained strictly at 64 KB
    try std.testing.expectEqual(@as(u64, 64 * 1024), quota.getAllocatedMemoryBytes());
    try std.testing.expectEqual(@as(usize, 64 * 1024), mem_ptr.data.len);

    // Growing by 1 page (64 KB) reaches exactly 128 KB limit -> must succeed
    const grow_ok = try mem_ptr.grow(allocator, 1);
    try std.testing.expectEqual(@as(i64, 1), grow_ok);
    try std.testing.expectEqual(@as(usize, 128 * 1024), mem_ptr.data.len);
    try std.testing.expectEqual(@as(u64, 128 * 1024), quota.getAllocatedMemoryBytes());

    // Subsequent grow of even 1 page must be rejected
    const grow_overflow = try mem_ptr.grow(allocator, 1);
    try std.testing.expectEqual(@as(i64, -1), grow_overflow);
    try std.testing.expectEqual(@as(u64, 128 * 1024), quota.getAllocatedMemoryBytes());
}

test "Camada A: Aggregated memory quota across multiple instances" {
    const allocator = std.testing.allocator;

    const limits = TenantLimits{
        .max_memory_bytes = 192 * 1024, // 3 Wasm pages total (192 KB)
    };

    const quota = try TenantQuota.create(allocator, "tenant-multi-store", limits);
    defer quota.unref();

    var store1 = vm.Store.init(allocator);
    defer store1.deinit();

    var store2 = vm.Store.init(allocator);
    defer store2.deinit();

    var m1 = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 5 });
    m1.tenant_quota = quota.ref();
    try std.testing.expect(quota.reserveMemory(m1.data.len));
    try store1.mems.append(allocator, m1);

    var m2 = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 5 });
    m2.tenant_quota = quota.ref();
    try std.testing.expect(quota.reserveMemory(m2.data.len));
    try store2.mems.append(allocator, m2);

    const m1_ptr = &store1.mems.items[0];
    const m2_ptr = &store2.mems.items[0];

    // Total allocated = 2 pages (128 KB)
    try std.testing.expectEqual(@as(u64, 128 * 1024), quota.getAllocatedMemoryBytes());

    // m1 grows by 1 page -> total = 192 KB (limit reached)
    try std.testing.expectEqual(@as(i64, 1), try m1_ptr.grow(allocator, 1));
    try std.testing.expectEqual(@as(u64, 192 * 1024), quota.getAllocatedMemoryBytes());

    // m2 attempts to grow by 1 page -> rejected because quota is shared across stores
    try std.testing.expectEqual(@as(i64, -1), try m2_ptr.grow(allocator, 1));
    try std.testing.expectEqual(@as(u64, 192 * 1024), quota.getAllocatedMemoryBytes());
}

test "Camada A: Table elements quota enforcement and rollback" {
    const allocator = std.testing.allocator;

    const limits = TenantLimits{
        .max_table_elements = 50,
    };

    const quota = try TenantQuota.create(allocator, "tenant-table", limits);
    defer quota.unref();

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var tbl = try vm.TableInstance.init(allocator, .funcref, .{ .min = 20, .max = 100 });
    tbl.tenant_quota = quota.ref();
    try std.testing.expect(quota.reserveTableElements(@intCast(tbl.elements.len)));
    try store.tables.append(allocator, tbl);

    const tbl_ptr = &store.tables.items[0];

    // Initial 20 elements consumed
    try std.testing.expectEqual(@as(u64, 20), quota.getAllocatedTableElements());

    // Grow by 40 elements (total 60 > 50) -> must fail
    const grow_fail = try vm.TableInstance.grow(allocator, tbl_ptr, 40, null);
    try std.testing.expectEqual(@as(i32, -1), grow_fail);
    try std.testing.expectEqual(@as(u64, 20), quota.getAllocatedTableElements());

    // Grow by 30 elements (total 50 == 50) -> succeeds
    const grow_ok = try vm.TableInstance.grow(allocator, tbl_ptr, 30, null);
    try std.testing.expectEqual(@as(i32, 20), grow_ok);
    try std.testing.expectEqual(@as(u64, 50), quota.getAllocatedTableElements());

    // Subsequent grow rejected
    try std.testing.expectEqual(@as(i32, -1), try vm.TableInstance.grow(allocator, tbl_ptr, 1, null));
}

test "Camada A: Instance count quota enforcement" {
    const allocator = std.testing.allocator;

    const limits = TenantLimits{
        .max_instances = 2,
    };

    const quota = try TenantQuota.create(allocator, "tenant-instances", limits);
    defer quota.unref();

    try std.testing.expect(quota.reserveInstance());
    try std.testing.expect(quota.reserveInstance());

    // 3rd instance exceeds quota
    try std.testing.expect(!quota.reserveInstance());
    try std.testing.expectEqual(@as(u64, 2), quota.getActiveInstances());

    // Release one instance and reserve again
    quota.releaseInstance();
    try std.testing.expectEqual(@as(u64, 1), quota.getActiveInstances());

    try std.testing.expect(quota.reserveInstance());
    try std.testing.expectEqual(@as(u64, 2), quota.getActiveInstances());

    quota.releaseInstance();
    quota.releaseInstance();
    try std.testing.expectEqual(@as(u64, 0), quota.getActiveInstances());
}

test "Camada A: WASI FD and socket quota enforcement" {
    const allocator = std.testing.allocator;

    const limits = TenantLimits{
        .max_wasi_fds = 2,
        .max_sockets = 1,
        .max_http_connections = 1,
        .max_http_streams = 2,
    };

    const quota = try TenantQuota.create(allocator, "tenant-wasi-resources", limits);
    defer quota.unref();

    try std.testing.expect(quota.reserveWasiFd());
    try std.testing.expect(quota.reserveWasiFd());
    try std.testing.expect(!quota.reserveWasiFd()); // Exceeded

    quota.releaseWasiFd();
    try std.testing.expect(quota.reserveWasiFd()); // Reclaimed

    try std.testing.expect(quota.reserveSocket());
    try std.testing.expect(!quota.reserveSocket()); // Exceeded
    quota.releaseSocket();

    try std.testing.expect(quota.reserveHttpConnection());
    try std.testing.expect(!quota.reserveHttpConnection());
    quota.releaseHttpConnection();

    try std.testing.expect(quota.reserveHttpStream());
    try std.testing.expect(quota.reserveHttpStream());
    try std.testing.expect(!quota.reserveHttpStream());
    quota.releaseHttpStream();
    quota.releaseHttpStream();

    quota.releaseWasiFd();
    quota.releaseWasiFd();

    try std.testing.expectEqual(@as(u64, 0), quota.getActiveWasiFds());
    try std.testing.expectEqual(@as(u64, 0), quota.getActiveSockets());
    try std.testing.expectEqual(@as(u64, 0), quota.getActiveHttpConnections());
    try std.testing.expectEqual(@as(u64, 0), quota.getActiveHttpStreams());
}

test "Camada A: Multithreaded concurrent CAS stress test with zero leaks" {
    const allocator = std.testing.allocator;

    const limits = TenantLimits{
        .max_memory_bytes = 100 * 1024 * 1024,
        .max_table_elements = 1_000_000,
        .max_instances = 1000,
        .max_wasi_fds = 1000,
        .max_sockets = 1000,
        .max_wasmfx_fibers = 1000,
    };

    const quota = try TenantQuota.create(allocator, "tenant-stress", limits);
    defer quota.unref();

    const Worker = struct {
        tq: *TenantQuota,

        fn run(self: *@This()) void {
            var i: usize = 0;
            while (i < 200) : (i += 1) {
                if (self.tq.reserveMemory(64 * 1024)) {
                    self.tq.releaseMemory(64 * 1024);
                }
                if (self.tq.reserveTableElements(10)) {
                    self.tq.releaseTableElements(10);
                }
                if (self.tq.reserveInstance()) {
                    self.tq.releaseInstance();
                }
                if (self.tq.reserveWasiFd()) {
                    self.tq.releaseWasiFd();
                }
                if (self.tq.reserveSocket()) {
                    self.tq.releaseSocket();
                }
                if (self.tq.reserveWasmFxFiber()) {
                    self.tq.releaseWasmFxFiber();
                }
            }
        }
    };

    const thread_count = 16;
    var workers: [thread_count]Worker = undefined;
    var threads: [thread_count]std.Thread = undefined;

    for (0..thread_count) |i| {
        workers[i] = Worker{ .tq = quota };
        threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&workers[i]});
    }

    for (0..thread_count) |i| {
        threads[i].join();
    }

    // Assert absolute accounting integrity: every counter returned cleanly to 0
    try std.testing.expectEqual(@as(u64, 0), quota.getAllocatedMemoryBytes());
    try std.testing.expectEqual(@as(u64, 0), quota.getAllocatedTableElements());
    try std.testing.expectEqual(@as(u64, 0), quota.getActiveInstances());
    try std.testing.expectEqual(@as(u64, 0), quota.getActiveWasiFds());
    try std.testing.expectEqual(@as(u64, 0), quota.getActiveSockets());
    try std.testing.expectEqual(@as(u64, 0), quota.getActiveWasmFxFibers());
}

const win_proc_times = if (builtin.os.tag == .windows) struct {
    const FILETIME = extern struct { dwLowDateTime: u32, dwHighDateTime: u32 };
    extern "kernel32" fn GetProcessTimes(
        hProcess: ?*anyopaque,
        lpCreationTime: *FILETIME,
        lpExitTime: *FILETIME,
        lpKernelTime: *FILETIME,
        lpUserTime: *FILETIME,
    ) callconv(.winapi) i32;

    fn totalCpuTicks(h: ?*anyopaque) u64 {
        var c: FILETIME = undefined;
        var e: FILETIME = undefined;
        var k: FILETIME = undefined;
        var u: FILETIME = undefined;
        if (GetProcessTimes(h, &c, &e, &k, &u) == 0) return 0;
        const k64 = (@as(u64, k.dwHighDateTime) << 32) | k.dwLowDateTime;
        const u64v = (@as(u64, u.dwHighDateTime) << 32) | u.dwLowDateTime;
        return k64 + u64v;
    }
} else struct {};

fn waitWorkerWithProgress(worker: anytype, job_tenant_opt: ?*const zygos.oci.job_object.JobObjectTenant) !u32 {
    const slice_ms: u32 = 1000;
    const max_stalled_slices: usize = 30;
    const max_total_slices: usize = 60;
    var last_cpu: u64 = 0;
    var last_peak_mem: usize = 0;
    var stalled_slices: usize = 0;
    var total_slices: usize = 0;

    while (true) {
        return worker.wait(slice_ms) catch |err| switch (err) {
            error.Timeout => {
                total_slices += 1;
                var made_progress = false;
                if (comptime builtin.os.tag == .windows) {
                    const h: ?*anyopaque = if (@hasField(@TypeOf(worker.*), "h_process"))
                        worker.h_process
                    else if (@hasField(@TypeOf(worker.*), "inner"))
                        switch (worker.inner) {
                            .job_worker => |jw| jw.h_process,
                            else => null,
                        }
                    else
                        null;
                    const cpu = win_proc_times.totalCpuTicks(h);
                    if (cpu > last_cpu) {
                        last_cpu = cpu;
                        made_progress = true;
                    }
                    if (job_tenant_opt) |jt| {
                        const peak = jt.getPeakMemoryBytes() catch 0;
                        if (peak > last_peak_mem) {
                            last_peak_mem = peak;
                            made_progress = true;
                        }
                    }
                }
                if (made_progress) {
                    stalled_slices = 0;
                } else {
                    stalled_slices += 1;
                }
                if (stalled_slices >= max_stalled_slices or total_slices >= max_total_slices) {
                    if (@hasField(@TypeOf(worker.*), "h_process")) {
                        worker.terminate(1) catch {};
                    } else {
                        worker.terminate() catch {};
                    }
                    return error.Timeout;
                }
                continue;
            },
            else => return err,
        };
    }
}

test "Camada B: Windows Job Object isolation and process lifecycle" {
    if (builtin.os.tag != .windows) return;

    const oci = zygos.oci;
    const job_limits = oci.job_object.JobObjectLimits{
        .memory_max_bytes = 128 * 1024 * 1024, // 128 MB
        .active_processes_max = 5,
        .kill_on_close = true,
    };

    var tenant = try oci.job_object.JobObjectTenant.init("tenant-win-test", job_limits);
    defer tenant.deinit();

    const allocator = std.testing.allocator;
    const argv = [_][]const u8{ "cmd.exe", "/c", "exit", "0" };

    var worker = try tenant.spawnWorker(allocator, &argv);
    defer worker.deinit();

    const exit_code = try waitWorkerWithProgress(&worker, &tenant);
    try std.testing.expectEqual(@as(u32, 0), exit_code);

    // Verify peak memory accounting query
    const peak_mem = try tenant.getPeakMemoryBytes();
    try std.testing.expect(peak_mem > 0);
}

test "Camada B: Linux cgroups v2 detection, delegation, and limits" {
    if (builtin.os.tag != .linux) return;

    const oci = zygos.oci;
    const allocator = std.testing.allocator;

    const base_path = oci.cgroup_v2.CgroupV2Tenant.discoverDelegatedBase(allocator) catch |err| {
        // In environments without systemd delegation (or unprivileged containers),
        // delegation is unavailable. Gracefully verify error handling.
        try std.testing.expectEqual(error.CgroupDelegationUnavailable, err);
        return;
    };
    defer allocator.free(base_path);

    const cg_limits = oci.cgroup_v2.CgroupLimits{
        .memory_max_bytes = 64 * 1024 * 1024,
        .memory_high_bytes = 48 * 1024 * 1024,
        .pids_max = 10,
    };

    var tenant = try oci.cgroup_v2.CgroupV2Tenant.initTenant(allocator, base_path, "cg-test", cg_limits);
    defer tenant.deinit();

    // Verify that supervisor leaf exists and controllers are functional
    const oom_kills = tenant.readOomKillCount();
    try std.testing.expectEqual(@as(u64, 0), oom_kills);

    const cpu_usec = tenant.readCpuUsageUsec();
    _ = cpu_usec;

    // Cleanup cgroup subtree cleanly
    try tenant.killAndCleanup();
}

test "Camada B: Unified TenantProcess supervisor interface" {
    const allocator = std.testing.allocator;
    const oci = zygos.oci;

    const limits = oci.tenant_process.ProcessLimits{
        .memory_max_bytes = 64 * 1024 * 1024,
        .pids_max = 4,
    };

    var mgr = try oci.tenant_process.TenantWorkerManager.init(allocator, "tenant-supervisor-test", limits);
    defer mgr.deinit();

    if (builtin.os.tag == .windows) {
        const argv = [_][]const u8{ "cmd.exe", "/c", "exit", "7" };
        var worker = try mgr.spawnWorker(&argv);
        defer worker.deinit();

        const jt_opt: ?*const oci.job_object.JobObjectTenant = switch (mgr.backend) {
            .job => |*j| j,
            else => null,
        };
        const exit_code = try waitWorkerWithProgress(&worker, jt_opt);
        try std.testing.expectEqual(@as(u32, 7), exit_code);
    } else if (builtin.os.tag == .linux) {
        if (mgr.backend == .cgroup) {
            const argv = [_][]const u8{ "/bin/sh", "-c", "exit 7" };
            var worker = try mgr.spawnWorker(&argv);
            defer worker.deinit();

            const exit_code = try waitWorkerWithProgress(&worker, null);
            try std.testing.expectEqual(@as(u32, 7), exit_code);
        }
    }
}

test "Camada A: Saturated atomic CAS release prevents underflow" {
    const allocator = std.testing.allocator;
    const limits = TenantLimits{
        .max_memory_bytes = 1024 * 1024,
        .max_table_elements = 100,
        .max_instances = 10,
        .max_wasi_fds = 10,
        .max_sockets = 10,
        .max_wasmfx_fibers = 10,
    };

    const quota = try TenantQuota.create(allocator, "tenant-underflow-test", limits);
    defer quota.unref();

    // Releasing resources when zero must saturate to zero, never underflow
    quota.releaseMemory(999999);
    try std.testing.expectEqual(@as(u64, 0), quota.getAllocatedMemoryBytes());

    quota.releaseTableElements(500);
    try std.testing.expectEqual(@as(u64, 0), quota.getAllocatedTableElements());

    quota.releaseInstance();
    try std.testing.expectEqual(@as(u64, 0), quota.getActiveInstances());

    quota.releaseWasiFd();
    try std.testing.expectEqual(@as(u64, 0), quota.getActiveWasiFds());

    quota.releaseSocket();
    try std.testing.expectEqual(@as(u64, 0), quota.getActiveSockets());

    quota.releaseFiber();
    try std.testing.expectEqual(@as(u64, 0), quota.getActiveWasmFxFibers());
}

test "Camada A: WasmFX fiber quota enforcement and lifecycle release" {
    const allocator = std.testing.allocator;
    const limits = TenantLimits{
        .max_wasmfx_fibers = 2,
    };

    const quota = try TenantQuota.create(allocator, "tenant-fibers-test", limits);
    defer quota.unref();

    var sched = try zygos.wasmfx_fibers.WasmFxFiberScheduler.init(allocator);
    sched.tenant_quota = quota;
    defer sched.deinit();

    const dummy_cb = struct {
        fn cb(_: ?*anyopaque) !bool {
            return true;
        }
    }.cb;

    const t1 = try sched.spawnCooperativeTask(dummy_cb, null);
    _ = t1;
    try std.testing.expectEqual(@as(u64, 1), quota.getActiveWasmFxFibers());

    const t2 = try sched.spawnCooperativeTask(dummy_cb, null);
    _ = t2;
    try std.testing.expectEqual(@as(u64, 2), quota.getActiveWasmFxFibers());

    // 3rd task exceeds quota
    const t3_err = sched.spawnCooperativeTask(dummy_cb, null);
    try std.testing.expectError(error.TenantQuotaExceeded, t3_err);
    try std.testing.expectEqual(@as(u64, 2), quota.getActiveWasmFxFibers());

    // Execute tasks to completion
    _ = try sched.pollReadyTasks();

    // After tasks complete, fibers quota is reclaimed
    try std.testing.expectEqual(@as(u64, 0), quota.getActiveWasmFxFibers());

    // Now spawning again succeeds
    const t4 = try sched.spawnCooperativeTask(dummy_cb, null);
    _ = t4;
    try std.testing.expectEqual(@as(u64, 1), quota.getActiveWasmFxFibers());
}
