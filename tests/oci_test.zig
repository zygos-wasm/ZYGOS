const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const oci = zygos.oci;

test "OCI Integration - Config parsing and validation" {
    const allocator = std.testing.allocator;

    const config_json =
        \\{
        \\  "ociVersion": "1.0.2",
        \\  "process": {
        \\    "args": ["module.wasm", "hello"],
        \\    "env": ["PATH=/bin", "USER=containerd"],
        \\    "cwd": "/app"
        \\  },
        \\  "root": {
        \\    "path": "rootfs"
        \\  },
        \\  "mounts": [
        \\    {
        \\      "destination": "/data",
        \\      "source": "./data_dir",
        \\      "type": "bind"
        \\    }
        \\  ],
        \\  "linux": {
        \\    "resources": {
        \\      "memory": {
        \\        "limit": 104857600
        \\      },
        \\      "cpu": {
        \\        "quota": 50000,
        \\        "period": 100000
        \\      }
        \\    }
        \\  }
        \\}
    ;

    const parsed = try std.json.parseFromSlice(oci.OciConfig, allocator, config_json, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    const config = parsed.value;
    try std.testing.expectEqualStrings("1.0.2", config.ociVersion);
    try std.testing.expectEqual(@as(usize, 2), config.process.args.len);
    try std.testing.expectEqualStrings("module.wasm", config.process.args[0]);
    try std.testing.expectEqualStrings("hello", config.process.args[1]);
    try std.testing.expect(config.process.env != null);
    try std.testing.expectEqualStrings("PATH=/bin", config.process.env.?[0]);
    try std.testing.expectEqualStrings("USER=containerd", config.process.env.?[1]);
    try std.testing.expectEqualStrings("/app", config.process.cwd.?);
    try std.testing.expectEqualStrings("rootfs", config.root.?.path);
    try std.testing.expect(config.mounts != null);
    try std.testing.expectEqualStrings("/data", config.mounts.?[0].destination);
    try std.testing.expectEqualStrings("./data_dir", config.mounts.?[0].source);
    try std.testing.expectEqualStrings("bind", config.mounts.?[0].type.?);
    try std.testing.expect(config.linux.?.resources.?.memory.?.limit == 104857600);
    try std.testing.expect(config.linux.?.resources.?.cpu.?.quota.? == 50000);
    try std.testing.expect(config.linux.?.resources.?.cpu.?.period.? == 100000);
}

test "OCI Integration - Container lifecycle and resource limits" {
    const allocator = std.testing.allocator;
    const test_bundle_dir = "tests/test_bundle";
    const test_state_dir = "tests/test_states";

    try std.Io.Dir.cwd().createDirPath(std.Options.debug_io, test_bundle_dir);
    defer std.Io.Dir.cwd().deleteTree(std.Options.debug_io, test_bundle_dir) catch {};

    try std.Io.Dir.cwd().createDirPath(std.Options.debug_io, test_state_dir);
    defer std.Io.Dir.cwd().deleteTree(std.Options.debug_io, test_state_dir) catch {};

    const config_json =
        \\{
        \\  "ociVersion": "1.0.2",
        \\  "process": {
        \\    "args": ["module.wasm", "hello"],
        \\    "env": ["PATH=/bin", "USER=containerd"],
        \\    "cwd": "/app"
        \\  },
        \\  "linux": {
        \\    "resources": {
        \\      "memory": {
        \\        "limit": 1048576
        \\      },
        \\      "cpu": {
        \\        "quota": 1000,
        \\        "period": 100000
        \\      }
        \\    }
        \\  }
        \\}
    ;

    try std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{
        .sub_path = "tests/test_bundle/config.json",
        .data = config_json,
    });

    const wasm_stub = "\x00asm\x01\x00\x00\x00";
    try std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{
        .sub_path = "tests/test_bundle/module.wasm",
        .data = wasm_stub,
    });

    // Initialize OciManager
    var mgr = try oci.OciManager.init(allocator, test_state_dir, "");
    defer mgr.deinit();
    defer oci.deinitOci(allocator);

    // Create container
    try mgr.createContainer(std.Options.debug_io, "container_test_123", test_bundle_dir, null);

    const state_file_path = "tests/test_states/container_test_123.json";
    try std.Io.Dir.cwd().access(std.Options.debug_io, state_file_path, .{});

    // Load container state and validate resource limits mapping
    {
        const parsed_state = try mgr.loadState("container_test_123");
        defer parsed_state.deinit();

        const state = parsed_state.value;
        try std.testing.expectEqualStrings("created", state.status);
        try std.testing.expectEqual(@as(i64, 1048576), state.memory_limit_bytes.?);
        try std.testing.expectEqual(@as(i64, 10), state.cpu_limit_ms.?);
    }

    // Test synchronous start container (which will fail because stub module has no _start)
    const start_res = mgr.startContainer("container_test_123", "");
    try std.testing.expectError(error.ExportNotFound, start_res);

    // Verify exit code is propagated and status is stopped
    {
        const parsed_state = try mgr.loadState("container_test_123");
        defer parsed_state.deinit();
        try std.testing.expectEqualStrings("stopped", parsed_state.value.status);
        try std.testing.expectEqual(@as(i32, 1), parsed_state.value.exit_code.?);
    }

    // Delete container
    try mgr.deleteState("container_test_123");
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(std.Options.debug_io, state_file_path, .{}));
}

test "OCI Integration - Prometheus Metrics formatting" {
    var buf: [4096]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);

    oci.active_instances.store(2, .release);
    oci.cpu_time_ms.store(500, .release);
    oci.allocated_bytes.store(1024 * 1024, .release);
    oci.active_connections.store(3, .release);
    oci.traps_total.store(1, .release);

    try oci.formatMetrics(&fbs);

    const result = fbs.buffered();
    try std.testing.expect(std.mem.indexOf(u8, result, "zygos_active_instances 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "zygos_cpu_execution_time_ms 500") != null);
    try std.testing.expect(std.mem.indexOf(u8, result, "zygos_memory_allocated_bytes 1048576") != null);
}

test "OCI Integration - Path Traversal Sandbox Prevention" {
    const allocator = std.testing.allocator;
    const test_bundle_dir = "tests/test_bundle_sec";
    const test_state_dir = "tests/test_states_sec";

    try std.Io.Dir.cwd().createDirPath(std.Options.debug_io, test_bundle_dir);
    defer std.Io.Dir.cwd().deleteTree(std.Options.debug_io, test_bundle_dir) catch {};

    try std.Io.Dir.cwd().createDirPath(std.Options.debug_io, test_state_dir);
    defer std.Io.Dir.cwd().deleteTree(std.Options.debug_io, test_state_dir) catch {};

    // WASM stub
    const wasm_stub = "\x00asm\x01\x00\x00\x00";
    try std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{
        .sub_path = "tests/test_bundle_sec/stub.wasm",
        .data = wasm_stub,
    });

    const config_json =
        \\{
        \\  "ociVersion": "1.0.2",
        \\  "process": {
        \\    "args": ["stub.wasm"]
        \\  },
        \\  "mounts": [
        \\    {
        \\      "destination": "/data/../escaped",
        \\      "source": "/etc"
        \\    }
        \\  ]
        \\}
    ;

    try std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{
        .sub_path = "tests/test_bundle_sec/config.json",
        .data = config_json,
    });

    var mgr = try oci.OciManager.init(allocator, test_state_dir, "");
    defer mgr.deinit();
    defer oci.deinitOci(allocator);

    try mgr.createContainer(std.Options.debug_io, "sec_container", test_bundle_dir, null);

    const run_err = oci.runContainerWorkloadErr(&mgr, "sec_container");
    try std.testing.expectError(error.SecurityViolationPathTraversal, run_err);

    try mgr.deleteState("sec_container");
}

test "OCI Integration - Daemon IPC loop communication" {
    const allocator = std.testing.allocator;
    const test_state_dir = "tests/test_states_ipc";
    const test_bundle_dir = "tests/test_bundle_ipc";

    // Clean up previous runs
    std.Io.Dir.cwd().deleteTree(std.Options.debug_io, test_state_dir) catch {};
    std.Io.Dir.cwd().deleteTree(std.Options.debug_io, test_bundle_dir) catch {};

    try std.Io.Dir.cwd().createDirPath(std.Options.debug_io, test_state_dir);
    try std.Io.Dir.cwd().createDirPath(std.Options.debug_io, test_bundle_dir);
    defer {
        std.Io.Dir.cwd().deleteTree(std.Options.debug_io, test_state_dir) catch {};
        std.Io.Dir.cwd().deleteTree(std.Options.debug_io, test_bundle_dir) catch {};
    }

    // Create a mock config.json
    const config_json =
        \\{
        \\  "ociVersion": "1.0.2",
        \\  "process": {
        \\    "args": ["module.wasm"]
        \\  }
        \\}
    ;
    try std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{
        .sub_path = "tests/test_bundle_ipc/config.json",
        .data = config_json,
    });

    const wasm_stub = "\x00asm\x01\x00\x00\x00\x01\x04\x01\x60\x00\x00\x03\x02\x01\x00\x07\x0a\x01\x06\x5f\x73\x74\x61\x72\x74\x00\x00\x0a\x04\x01\x02\x00\x0b";
    try std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{
        .sub_path = "tests/test_bundle_ipc/module.wasm",
        .data = wasm_stub,
    });

    var mgr = try oci.OciManager.init(allocator, test_state_dir, "");
    defer mgr.deinit();
    defer oci.deinitOci(allocator);

    // Run daemon loop in a background thread
    const DaemonRunner = struct {
        fn run(m: *const oci.OciManager) void {
            m.runDaemonLoop() catch {};
        }
    };
    const thread = try std.Thread.spawn(.{}, DaemonRunner.run, .{&mgr});
    var daemon_joined = false;
    errdefer if (!daemon_joined) {
        const err_resp = mgr.sendIpcRequest("shutdown", "", null, null) catch null;
        if (err_resp) |r| r.deinit();
        thread.join();
        daemon_joined = true;
    };

    // Wait for the daemon thread to bind and create the port file.
    // The poll is the synchronization; if the file never appears,
    // the staging failed and the test says so here instead of
    // failing later inside the first IPC request.
    var port_path_buf: [512]u8 = undefined;
    const port_path = try std.fmt.bufPrint(&port_path_buf, "{s}/daemon.port", .{test_state_dir});
    var port_ready = false;
    var retries: usize = 0;
    while (retries < 20) : (retries += 1) {
        oci.sleepMs(50);
        std.Io.Dir.cwd().access(std.Options.debug_io, port_path, .{}) catch continue;
        port_ready = true;
        break;
    }
    if (!port_ready) {
        std.debug.print("[oci-test] daemon port file did not appear within 1000 ms: {s}\n", .{port_path});
    }
    try std.testing.expect(port_ready);

    // Now send IPC requests to the daemon!
    // 1. Create container
    {
        const resp = try mgr.sendIpcRequest("create", "container_ipc_123", test_bundle_dir, null);
        resp.deinit();
    }

    // 2. Query state
    {
        const resp = try mgr.sendIpcRequest("state", "container_ipc_123", null, null);
        defer resp.deinit();
        try std.testing.expectEqualStrings("created", resp.value.state.?.status);
    }

    // 3. Start container
    {
        const resp = try mgr.sendIpcRequest("start", "container_ipc_123", null, null);
        resp.deinit();
    }

    // 4. Query state after start
    {
        var stopped = false;
        var st_retries: usize = 0;
        while (st_retries < 20) : (st_retries += 1) {
            const resp = try mgr.sendIpcRequest("state", "container_ipc_123", null, null);
            defer resp.deinit();
            if (std.mem.eql(u8, resp.value.state.?.status, "stopped")) {
                try std.testing.expectEqual(@as(i32, 0), resp.value.state.?.exit_code.?);
                stopped = true;
                break;
            }
            oci.sleepMs(50);
        }
        if (!stopped) {
            std.debug.print("[oci-test] container_ipc_123 did not reach stopped within 1000 ms of polling\n", .{});
        }
        try std.testing.expect(stopped);
    }

    // 5. Query metrics
    {
        const resp = try mgr.sendIpcRequest("metrics", "", null, null);
        defer resp.deinit();
        try std.testing.expect(resp.value.metrics != null);
    }

    // 6. Delete container
    {
        const resp = try mgr.sendIpcRequest("delete", "container_ipc_123", null, null);
        resp.deinit();
    }

    // 7. Shutdown daemon cleanly
    {
        const resp = try mgr.sendIpcRequest("shutdown", "", null, null);
        resp.deinit();
        thread.join();
        daemon_joined = true;
    }
}

test "OCI Integration - Safe Log Multiplexer" {
    var multiplexer = oci.OciLogMultiplexer{
        .max_bytes = 20,
        .test_mode = true,
    };

    const test_log = "Hello\x1b[31m World!\n";
    const written = oci.OciLogMultiplexer.writeCallback(&multiplexer, 1, test_log);
    try std.testing.expect(written > 0);
    try std.testing.expect(multiplexer.stdout_bytes > 0);

    const overflow_log = "This is a very long log that exceeds our 20 bytes limit";
    const written_overflow = oci.OciLogMultiplexer.writeCallback(&multiplexer, 1, overflow_log);
    try std.testing.expectEqual(@as(i32, @intCast(overflow_log.len)), written_overflow);
    try std.testing.expect(multiplexer.stdout_bytes <= multiplexer.max_bytes);
}

test "OCI Integration - cgroups v2 compilation & fallback" {
    const allocator = std.testing.allocator;
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    oci.applyCgroupsV2Limits(&store);
}

test "OCI Integration - sigaction registration & strict BinarySecurityAnalyzer gate" {
    const allocator = std.testing.allocator;
    oci.registerSignalHandlers();

    // Direct self-recursion triggers BinarySecurityAnalyzer recursion cycle (report.is_safe == false).
    const recursive_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00, 0x0A, 0x06, 0x01, 0x04, 0x00, 0x10,
        0x00, 0x0B,
    };
    var dec = zygos.Decoder.init(&recursive_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    store.enforce_security_audit = true;
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const inst_before = zygos.prometheus.global_metrics.instances_created.get();
    try std.testing.expectError(error.ValidationError, zygos.instantiate(allocator, &store, &mod, &linker));
    try std.testing.expectEqual(inst_before, zygos.prometheus.global_metrics.instances_created.get());
}

test "OCI Integration - POSIX SIGTERM active store interruption and OciManager.kill" {
    const allocator = std.testing.allocator;

    const loop_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00, 0x07, 0x0A, 0x01, 0x06, 0x5F, 0x73,
        0x74, 0x61, 0x72, 0x74, 0x00, 0x00, 0x0A, 0x09,
        0x01, 0x07, 0x00, 0x03, 0x40, 0x0C, 0x00, 0x0B,
        0x0B,
    };

    // 1. Verify active store registration/unregistration lifecycle across all platforms.
    {
        var store = zygos.vm.Store.init(allocator);
        defer store.deinit();
        try oci.isolation.registerActiveStore(&store);
        oci.isolation.unregisterActiveStore(&store);
    }

    // 2. On Linux, fork a child process, bind its Store to POSIX signal handlers,
    //    and send SIGTERM via std.c.kill to interrupt the infinite-loop guest cleanly.
    if (comptime builtin.os.tag == .linux) {
        var ready_pipe: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(
            std.os.linux.E.SUCCESS,
            std.os.linux.errno(std.os.linux.pipe2(&ready_pipe, .{ .CLOEXEC = true })),
        );

        const raw_pid = std.c.fork();
        try std.testing.expect(raw_pid >= 0);

        if (raw_pid == 0) {
            _ = std.c.close(ready_pipe[0]);
            var child_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            const ca = child_arena.allocator();

            var mod = zygos.parseAndValidate(ca, &loop_wasm) catch std.os.linux.exit_group(10);
            defer mod.deinit();

            var store = zygos.vm.Store.init(ca);
            defer store.deinit();

            var epoch_mgr = zygos.vm.epoch.EpochManager.init(5);
            epoch_mgr.start() catch std.os.linux.exit_group(11);
            defer epoch_mgr.stop();

            store.attachEpochManager(&epoch_mgr);
            @atomicStore(u64, &store.epoch_deadline, std.math.maxInt(u64), .release);

            oci.isolation.registerSignalHandlers();
            oci.isolation.registerActiveStore(&store) catch std.os.linux.exit_group(12);
            defer oci.isolation.unregisterActiveStore(&store);

            var linker = zygos.vm.Linker.init(ca);
            defer linker.deinit();

            const inst = zygos.vm.instantiate(ca, &store, &mod, &linker) catch std.os.linux.exit_group(13);
            defer inst.deinit();

            const ready_byte = [_]u8{'R'};
            _ = std.c.write(ready_pipe[1], &ready_byte, 1);
            _ = std.c.close(ready_pipe[1]);

            if (inst.invokeFunctionName(ca, &store, "_start", &.{})) |res| {
                ca.free(res);
                std.os.linux.exit_group(3);
            } else |err| {
                if (err == error.EpochDeadlineExceeded) {
                    std.os.linux.exit_group(42);
                }
                std.os.linux.exit_group(2);
            }
        }

        _ = std.c.close(ready_pipe[1]);
        const child_pid: std.posix.pid_t = @intCast(raw_pid);

        var ready_byte: [1]u8 = .{0};
        const n_read = std.c.read(ready_pipe[0], &ready_byte, 1);
        _ = std.c.close(ready_pipe[0]);
        try std.testing.expectEqual(@as(isize, 1), n_read);
        try std.testing.expectEqual(@as(u8, 'R'), ready_byte[0]);

        // No settling delay before the signal: everything the
        // signal needs is already armed when 'R' arrives. The child
        // registered the POSIX handlers and its store and set the
        // epoch deadline before writing the byte, and the handler
        // only zeroes the store's epoch deadline atomically, so a
        // SIGTERM delivered from here on is latched in that atomic
        // whether or not the guest has entered its loop yet; the
        // first epoch check trips on it either way.
        try std.testing.expectEqual(@as(c_int, 0), std.c.kill(child_pid, std.c.SIG.TERM));

        var status: i32 = 0;
        while (true) {
            const w = std.c.waitpid(child_pid, &status, 0);
            if (w >= 0) break;
            const e: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
            if (e != .INTR) break;
        }
        const status_u32: u32 = @bitCast(status);
        try std.testing.expect(std.posix.W.IFEXITED(status_u32));
        try std.testing.expectEqual(@as(u8, 42), std.posix.W.EXITSTATUS(status_u32));
    }

    // 3. Verify OciManager daemon kill command (in-process store interrupt on non-fork targets,
    //    and signal validation / non-running state check across all targets).
    const test_state_dir = "tests/test_states_kill";
    const test_bundle_dir = "tests/test_bundle_kill";
    std.Io.Dir.cwd().deleteTree(std.Options.debug_io, test_state_dir) catch {};
    std.Io.Dir.cwd().deleteTree(std.Options.debug_io, test_bundle_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(std.Options.debug_io, test_state_dir);
    try std.Io.Dir.cwd().createDirPath(std.Options.debug_io, test_bundle_dir);
    defer {
        std.Io.Dir.cwd().deleteTree(std.Options.debug_io, test_state_dir) catch {};
        std.Io.Dir.cwd().deleteTree(std.Options.debug_io, test_bundle_dir) catch {};
    }

    const config_json =
        \\{
        \\  "ociVersion": "1.0.2",
        \\  "process": {
        \\    "args": ["loop.wasm"]
        \\  }
        \\}
    ;
    try std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{
        .sub_path = "tests/test_bundle_kill/config.json",
        .data = config_json,
    });
    try std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{
        .sub_path = "tests/test_bundle_kill/loop.wasm",
        .data = &loop_wasm,
    });

    var mgr = try oci.OciManager.init(allocator, test_state_dir, "");
    defer mgr.deinit();
    defer oci.deinitOci(allocator);

    const DaemonRunner = struct {
        fn run(m: *const oci.OciManager) void {
            m.runDaemonLoop() catch {};
        }
    };
    const thread = try std.Thread.spawn(.{}, DaemonRunner.run, .{&mgr});
    var daemon_joined = false;
    errdefer if (!daemon_joined) {
        const err_resp = mgr.sendIpcRequest("shutdown", "", null, null) catch null;
        if (err_resp) |r| r.deinit();
        thread.join();
        daemon_joined = true;
    };

    var port_path_buf: [512]u8 = undefined;
    const port_path = try std.fmt.bufPrint(&port_path_buf, "{s}/daemon.port", .{test_state_dir});
    var token_path_buf: [512]u8 = undefined;
    const token_path = try std.fmt.bufPrint(&token_path_buf, "{s}/daemon.token", .{test_state_dir});
    var files_ready = false;
    var retries: usize = 0;
    while (retries < 200) : (retries += 1) {
        oci.sleepMs(25);
        std.Io.Dir.cwd().access(std.Options.debug_io, port_path, .{}) catch continue;
        std.Io.Dir.cwd().access(std.Options.debug_io, token_path, .{}) catch continue;
        files_ready = true;
        break;
    }
    if (!files_ready) {
        std.debug.print("[oci-test] daemon port/token files did not appear within 5000 ms: {s}\n", .{port_path});
    }
    try std.testing.expect(files_ready);

    const port_str = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, port_path, allocator, std.Io.Limit.limited(64));
    defer allocator.free(port_str);

    {
        const resp = try mgr.sendIpcRequest("create", "container_kill_1", test_bundle_dir, null);
        resp.deinit();
    }

    // Invalid signal name must be rejected cleanly.
    try std.testing.expectError(
        error.IpcError,
        oci.ipc.connectAndSend(allocator, port_str, token_path, "kill", "container_kill_1", null, "NOT_A_SIGNAL"),
    );

    if (comptime builtin.os.tag != .linux) {
        {
            const resp = try mgr.sendIpcRequest("start", "container_kill_1", null, null);
            resp.deinit();
        }
        // Wait until the daemon reports the container running
        // before killing it, instead of assuming a fixed delay
        // covers the start.
        var running = false;
        var run_tries: usize = 0;
        while (run_tries < 40) : (run_tries += 1) {
            const resp = try mgr.sendIpcRequest("state", "container_kill_1", null, null);
            defer resp.deinit();
            if (std.mem.eql(u8, resp.value.state.?.status, "running")) {
                running = true;
                break;
            }
            oci.sleepMs(25);
        }
        if (!running) {
            std.debug.print("[oci-test] container_kill_1 did not reach running within 1000 ms of polling\n", .{});
        }
        try std.testing.expect(running);
        {
            const resp = try mgr.sendIpcRequest("kill", "container_kill_1", null, "SIGTERM");
            defer resp.deinit();
            try std.testing.expect(resp.value.error_msg == null);
        }
        var stopped = false;
        var wait_tries: usize = 0;
        while (wait_tries < 40) : (wait_tries += 1) {
            const resp = try mgr.sendIpcRequest("state", "container_kill_1", null, null);
            defer resp.deinit();
            if (std.mem.eql(u8, resp.value.state.?.status, "stopped")) {
                try std.testing.expectEqual(@as(i32, 1), resp.value.state.?.exit_code.?);
                stopped = true;
                break;
            }
            oci.sleepMs(25);
        }
        try std.testing.expect(stopped);
    } else {
        // Container in "created" state (pid == 0) must report an IPC error on kill.
        try std.testing.expectError(
            error.IpcError,
            oci.ipc.connectAndSend(allocator, port_str, token_path, "kill", "container_kill_1", null, "SIGTERM"),
        );
    }

    {
        const resp = try mgr.sendIpcRequest("delete", "container_kill_1", null, null);
        resp.deinit();
    }
    {
        const resp = try mgr.sendIpcRequest("shutdown", "", null, null);
        resp.deinit();
        thread.join();
        daemon_joined = true;
    }
}

test "OCI Integration - ZYGOSMOD zero-copy BinaryImageLoader & .wasm fallback" {
    const allocator = std.testing.allocator;
    const test_dir = "tests/test_oci_zygosmod";
    std.Io.Dir.cwd().deleteTree(std.Options.debug_io, test_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(std.Options.debug_io, test_dir);
    defer std.Io.Dir.cwd().deleteTree(std.Options.debug_io, test_dir) catch {};

    // Minimal valid WASM module exporting _start() -> ()
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00, 0x07, 0x0A, 0x01, 0x06, '_',  's',
        't',  'a',  'r',  't',  0x00, 0x00, 0x0A, 0x04,
        0x01, 0x02, 0x00, 0x0B,
    };

    const wasm_path = test_dir ++ "/workload.wasm";
    const mod_path = test_dir ++ "/workload.zygos_mod";
    try std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{ .sub_path = wasm_path, .data = &wasm_bytes });

    var mod_parsed = try zygos.parseAndValidate(allocator, &wasm_bytes);
    defer mod_parsed.deinit();
    try zygos.aot.binary_image.BinaryImageLoader.saveBinaryImage(allocator, &mod_parsed, mod_path);

    // 1. Verify ZYGOSMOD header and zero-copy mapping via BinaryImageLoader.mapBinaryImageZeroCopy
    var header_buf: [8]u8 = undefined;
    {
        var f = try std.Io.Dir.cwd().openFile(std.Options.debug_io, mod_path, .{});
        defer f.close(std.Options.debug_io);
        const n = try f.readPositionalAll(std.Options.debug_io, &header_buf, 0);
        try std.testing.expectEqual(@as(usize, 8), n);
        try std.testing.expectEqualStrings("ZYGOSMOD", &header_buf);
    }

    var mapped = try zygos.aot.binary_image.BinaryImageLoader.mapBinaryImageZeroCopy(allocator, mod_path);
    defer mapped.deinit();
    try std.testing.expect(mapped.containsPtr(mapped.mod.codes[0].code.ptr));

    // Execute zero-copy mapped .zygos_mod in an OCI workload Store + WasiContext + Preview2Context
    {
        var store = zygos.vm.Store.init(allocator);
        defer store.deinit();
        oci.applyCgroupsV2Limits(&store);

        var wasi_ctx = try zygos.wasi.WasiContext.init(allocator);
        defer wasi_ctx.deinit();
        var log_mux = oci.OciLogMultiplexer{ .test_mode = true };
        wasi_ctx.io = .{ .write_fn = oci.OciLogMultiplexer.writeCallback, .opaque_ctx = &log_mux };
        store.wasi_ctx = &wasi_ctx;

        var linker = zygos.Linker.init(allocator);
        defer linker.deinit();
        try zygos.wasi.linkWasi(allocator, &store, &linker);

        const inst = try zygos.instantiate(allocator, &store, &mapped.mod, &linker);
        defer inst.deinit();
        const res = try inst.invokeFunctionName(allocator, &store, "_start", &.{});
        allocator.free(res);
    }

    // 2. Fallback path: regular .wasm header does not match ZYGOSMOD
    {
        var f = try std.Io.Dir.cwd().openFile(std.Options.debug_io, wasm_path, .{});
        defer f.close(std.Options.debug_io);
        const n = try f.readPositionalAll(std.Options.debug_io, &header_buf, 0);
        try std.testing.expectEqual(@as(usize, 8), n);
        try std.testing.expect(!std.mem.eql(u8, &header_buf, "ZYGOSMOD"));
        const raw = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, wasm_path, allocator, std.Io.Limit.limited(1024 * 1024));
        defer allocator.free(raw);
        var fallback_mod = try zygos.parseAndValidate(allocator, raw);
        defer fallback_mod.deinit();

        var store = zygos.vm.Store.init(allocator);
        defer store.deinit();
        var linker = zygos.Linker.init(allocator);
        defer linker.deinit();
        const inst = try zygos.instantiate(allocator, &store, &fallback_mod, &linker);
        defer inst.deinit();
        const res = try inst.invokeFunctionName(allocator, &store, "_start", &.{});
        allocator.free(res);
    }
}

test "OCI Runtime Spec v1.0 - State JSON Schema, Validation Guards, Lifecycle Transitions & Hooks" {
    const allocator = std.testing.allocator;
    const test_bundle_dir = "tests/test_bundle_oci_v1";
    const test_state_dir = "tests/test_states_oci_v1";
    std.Io.Dir.cwd().deleteTree(std.Options.debug_io, test_bundle_dir) catch {};
    std.Io.Dir.cwd().deleteTree(std.Options.debug_io, test_state_dir) catch {};
    try std.Io.Dir.cwd().createDirPath(std.Options.debug_io, test_bundle_dir);
    try std.Io.Dir.cwd().createDirPath(std.Options.debug_io, test_state_dir);
    defer {
        std.Io.Dir.cwd().deleteTree(std.Options.debug_io, test_bundle_dir) catch {};
        std.Io.Dir.cwd().deleteTree(std.Options.debug_io, test_state_dir) catch {};
    }

    const wasm_ok = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00, 0x07, 0x0A, 0x01, 0x06, '_',  's',
        't',  'a',  'r',  't',  0x00, 0x00, 0x0A, 0x04,
        0x01, 0x02, 0x00, 0x0B,
    };
    try std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{
        .sub_path = test_bundle_dir ++ "/app.wasm",
        .data = &wasm_ok,
    });

    var mgr = try oci.OciManager.init(allocator, test_state_dir, "");
    defer mgr.deinit();
    defer oci.deinitOci(allocator);

    // 1. Reject unsupported ociVersion and empty process.args
    try std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{
        .sub_path = test_bundle_dir ++ "/config.json",
        .data = "{\"ociVersion\":\"2.0.0\",\"process\":{\"args\":[\"app.wasm\"]}}",
    });
    try std.testing.expectError(error.UnsupportedOciVersion, mgr.createContainer(std.Options.debug_io, "bad_ver", test_bundle_dir, null));

    try std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{
        .sub_path = test_bundle_dir ++ "/config.json",
        .data = "{\"ociVersion\":\"1.0.2\",\"process\":{\"args\":[]}}",
    });
    try std.testing.expectError(error.InvalidOciConfig, mgr.createContainer(std.Options.debug_io, "empty_args", test_bundle_dir, null));

    // 2. Valid OCI v1.0.2 config with lifecycle hooks (verified via stdin/marker on host shell)
    const hook_marker = test_state_dir ++ "/hook_ran.txt";
    const hook_state_capture = test_state_dir ++ "/create_state.json";
    const config_with_hooks = if (comptime builtin.os.tag == .windows)
        \\{
        \\  "ociVersion": "1.0.2",
        \\  "process": {
        \\    "args": ["app.wasm", "--mode=prod"],
        \\    "env": ["OCI_ENV=1"]
        \\  },
        \\  "hooks": {
        \\    "createRuntime": [{ "path": "powershell.exe", "args": ["powershell.exe", "-NoProfile", "-Command", "$input | Out-File -Encoding ascii tests/test_states_oci_v1/create_state.json"] }],
        \\    "prestart": [{ "path": "powershell.exe", "args": ["powershell.exe", "-NoProfile", "-Command", "Add-Content -Path tests/test_states_oci_v1/hook_ran.txt -Value prestart"] }],
        \\    "poststart": [{ "path": "powershell.exe", "args": ["powershell.exe", "-NoProfile", "-Command", "Add-Content -Path tests/test_states_oci_v1/hook_ran.txt -Value poststart"] }],
        \\    "poststop": [{ "path": "powershell.exe", "args": ["powershell.exe", "-NoProfile", "-Command", "Add-Content -Path tests/test_states_oci_v1/hook_ran.txt -Value poststop"] }]
        \\  }
        \\}
    else
        \\{
        \\  "ociVersion": "1.0.2",
        \\  "process": {
        \\    "args": ["app.wasm", "--mode=prod"],
        \\    "env": ["OCI_ENV=1"]
        \\  },
        \\  "hooks": {
        \\    "createRuntime": [{ "path": "/bin/sh", "args": ["sh", "-c", "cat > tests/test_states_oci_v1/create_state.json"] }],
        \\    "prestart": [{ "path": "/bin/sh", "args": ["sh", "-c", "echo prestart >> tests/test_states_oci_v1/hook_ran.txt"] }],
        \\    "poststart": [{ "path": "/bin/sh", "args": ["sh", "-c", "echo poststart >> tests/test_states_oci_v1/hook_ran.txt"] }],
        \\    "poststop": [{ "path": "/bin/sh", "args": ["sh", "-c", "echo poststop >> tests/test_states_oci_v1/hook_ran.txt"] }]
        \\  }
        \\}
    ;
    try std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{
        .sub_path = test_bundle_dir ++ "/config.json",
        .data = config_with_hooks,
    });

    try mgr.createContainer(std.Options.debug_io, "oci_v1_ctr", test_bundle_dir, null);
    // Duplicate container ID must be rejected
    try std.testing.expectError(error.ContainerAlreadyExists, mgr.createContainer(std.Options.debug_io, "oci_v1_ctr", test_bundle_dir, null));

    const hook_stdin_json = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, hook_state_capture, allocator, std.Io.Limit.limited(4096));
    defer allocator.free(hook_stdin_json);
    try std.testing.expect(std.mem.indexOf(u8, hook_stdin_json, "\"ociVersion\":\"1.0.2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, hook_stdin_json, "\"status\":\"created\"") != null);

    // Verify required OCI v1.0 state JSON fields on disk
    const state_raw = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, test_state_dir ++ "/oci_v1_ctr.json", allocator, std.Io.Limit.limited(64 * 1024));
    defer allocator.free(state_raw);
    try std.testing.expect(std.mem.indexOf(u8, state_raw, "\"ociVersion\":\"1.0.2\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, state_raw, "\"id\":\"oci_v1_ctr\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, state_raw, "\"status\":\"created\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, state_raw, "\"pid\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, state_raw, "\"bundle\":\"") != null);

    // Start executes prestart -> poststart -> workload -> stopped -> poststop
    try mgr.startContainer("oci_v1_ctr", "");
    // Re-starting an already stopped container must fail with InvalidStatus
    try std.testing.expectError(error.InvalidStatus, mgr.startContainer("oci_v1_ctr", ""));

    const st_after = try mgr.loadState("oci_v1_ctr");
    defer st_after.deinit();
    try std.testing.expectEqualStrings("1.0.2", st_after.value.ociVersion);
    try std.testing.expectEqualStrings("stopped", st_after.value.status);
    try std.testing.expectEqual(@as(u32, 0), st_after.value.pid);
    try std.testing.expectEqual(@as(i32, 0), st_after.value.exit_code.?);

    const hook_log = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, hook_marker, allocator, std.Io.Limit.limited(4096));
    defer allocator.free(hook_log);
    try std.testing.expect(std.mem.indexOf(u8, hook_log, "prestart") != null);
    try std.testing.expect(std.mem.indexOf(u8, hook_log, "poststart") != null);
    try std.testing.expect(std.mem.indexOf(u8, hook_log, "poststop") != null);

    // 3. Reject deleting a running container via IPC and killing a stopped container
    const DaemonRunner = struct {
        fn run(m: *const oci.OciManager) void {
            m.runDaemonLoop() catch {};
        }
    };
    const th = try std.Thread.spawn(.{}, DaemonRunner.run, .{&mgr});
    var joined = false;
    errdefer if (!joined) {
        const er = mgr.sendIpcRequest("shutdown", "", null, null) catch null;
        if (er) |r| r.deinit();
        th.join();
        joined = true;
    };

    const port_path = test_state_dir ++ "/daemon.port";
    const token_path = test_state_dir ++ "/daemon.token";
    var files_ready = false;
    var tries: usize = 0;
    while (tries < 200) : (tries += 1) {
        oci.sleepMs(25);
        std.Io.Dir.cwd().access(std.Options.debug_io, port_path, .{}) catch continue;
        std.Io.Dir.cwd().access(std.Options.debug_io, token_path, .{}) catch continue;
        files_ready = true;
        break;
    }
    if (!files_ready) {
        std.debug.print("[oci-test] daemon port/token files did not appear within 5000 ms: {s}\n", .{port_path});
    }
    try std.testing.expect(files_ready);
    const port_str = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, port_path, allocator, std.Io.Limit.limited(64));
    defer allocator.free(port_str);

    // Kill on stopped container must fail with IpcError
    try std.testing.expectError(error.IpcError, oci.ipc.connectAndSend(allocator, port_str, token_path, "kill", "oci_v1_ctr", null, "SIGTERM"));

    // Delete on stopped container succeeds
    {
        const resp = try mgr.sendIpcRequest("delete", "oci_v1_ctr", null, null);
        resp.deinit();
    }

    // Save a "running" state and verify delete is rejected with IpcError
    try mgr.saveState(&.{
        .ociVersion = "1.0.2",
        .id = "running_ctr",
        .status = "running",
        .bundle = test_bundle_dir,
        .wasm_path = "app.wasm",
        .pid = 99999,
        .created_at = 1,
    });
    try std.testing.expectError(error.IpcError, oci.ipc.connectAndSend(allocator, port_str, token_path, "delete", "running_ctr", null, null));
    try mgr.deleteState("running_ctr");

    {
        const resp = try mgr.sendIpcRequest("shutdown", "", null, null);
        resp.deinit();
        th.join();
        joined = true;
    }
}
