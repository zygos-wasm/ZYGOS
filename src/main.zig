const std = @import("std");
const zygos = @import("zygos.zig");
const cli_zk = @import("cli_zk.zig");
const cli_migration = @import("cli_migration.zig");
const cli_hooks = @import("cli_runtime_hooks.zig");

const readAllFile = cli_zk.readAllFile;
const isHelpFlag = cli_zk.isHelpFlag;
const printUsage = cli_zk.printUsage;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    if (args.len < 2) {
        printUsage();
        std.process.exit(1);
    }

    var root_dir: []const u8 = "oci_states";
    var container_id_flag: ?[]const u8 = null;
    var bundle_path_flag: ?[]const u8 = null;
    var arg_idx: usize = 1;

    // Parse global flags and containerd v2 runtime probe flags
    while (arg_idx < args.len) {
        const arg = args[arg_idx];
        if (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "-version") or std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "version")) {
            std.debug.print("containerd-shim-zygos-v1 version 0.1.0-dev\n", .{});
            std.process.exit(0);
        } else if (std.mem.eql(u8, arg, "-info") or std.mem.eql(u8, arg, "--info")) {
            std.debug.print("{{\"version\":\"0.1.0-dev\",\"runtime\":\"io.containerd.zygos.v1\"}}\n", .{});
            std.process.exit(0);
        } else if (isHelpFlag(arg)) {
            printUsage();
            std.process.exit(0);
        } else if (std.mem.eql(u8, arg, "--root") or std.mem.eql(u8, arg, "-r")) {
            root_dir = requireGlobalFlagValue(args, &arg_idx, arg);
        } else if (std.mem.eql(u8, arg, "-namespace") or std.mem.eql(u8, arg, "--namespace")) {
            _ = requireGlobalFlagValue(args, &arg_idx, arg);
        } else if (std.mem.eql(u8, arg, "-address") or std.mem.eql(u8, arg, "--address") or std.mem.eql(u8, arg, "-publish-binary") or std.mem.eql(u8, arg, "--publish-binary")) {
            _ = requireGlobalFlagValue(args, &arg_idx, arg);
        } else if (std.mem.eql(u8, arg, "-id") or std.mem.eql(u8, arg, "--id")) {
            if (container_id_flag != null) {
                std.debug.print("Error: duplicate {s} flag\n", .{arg});
                std.process.exit(1);
            }
            container_id_flag = requireGlobalFlagValue(args, &arg_idx, arg);
        } else if (std.mem.eql(u8, arg, "-bundle") or std.mem.eql(u8, arg, "--bundle") or std.mem.eql(u8, arg, "-b")) {
            if (bundle_path_flag != null) {
                std.debug.print("Error: duplicate {s} flag\n", .{arg});
                std.process.exit(1);
            }
            bundle_path_flag = requireGlobalFlagValue(args, &arg_idx, arg);
        } else {
            break;
        }
    }

    if (arg_idx >= args.len and container_id_flag == null) {
        printUsage();
        std.process.exit(1);
    }

    const command = if (arg_idx < args.len) args[arg_idx] else "daemon";
    if (arg_idx < args.len) arg_idx += 1;

    if (std.mem.eql(u8, command, "daemon")) {
        var no_idle_shutdown = false;
        while (arg_idx < args.len) {
            const arg = args[arg_idx];
            if (std.mem.eql(u8, arg, "--no-idle-shutdown")) {
                no_idle_shutdown = true;
                arg_idx += 1;
            } else {
                std.debug.print("Error: unknown daemon option '{s}'\n", .{arg});
                std.process.exit(1);
            }
        }
        var mgr = try zygos.oci.OciManager.init(allocator, root_dir, args[0]);
        defer mgr.deinit();
        if (no_idle_shutdown) {
            mgr.idle_timeout_ms = null;
        }
        try mgr.runDaemonLoop();
    } else if (std.mem.eql(u8, command, "create")) {
        const container_id = requireContainerId(container_id_flag, args, &arg_idx, "create");
        var bundle_path: ?[]const u8 = bundle_path_flag;
        while (arg_idx < args.len) {
            const arg = args[arg_idx];
            if (std.mem.eql(u8, arg, "--bundle") or std.mem.eql(u8, arg, "-bundle") or std.mem.eql(u8, arg, "-b")) {
                if (bundle_path != null or arg_idx + 1 >= args.len) {
                    std.debug.print("Error: --bundle requires a single path\n", .{});
                    std.process.exit(1);
                }
                bundle_path = args[arg_idx + 1];
                arg_idx += 2;
            } else {
                std.debug.print("Error: unknown create option '{s}'\n", .{arg});
                std.process.exit(1);
            }
        }
        if (bundle_path == null) {
            std.debug.print("Error: create requires --bundle <path>\n", .{});
            std.process.exit(1);
        }
        var mgr = try zygos.oci.OciManager.init(allocator, root_dir, args[0]);
        defer mgr.deinit();
        const resp = try mgr.sendIpcRequest("create", container_id, bundle_path.?, null);
        resp.deinit();
        std.debug.print("Container {s} created successfully\n", .{container_id});
    } else if (std.mem.eql(u8, command, "start")) {
        const container_id = requireContainerId(container_id_flag, args, &arg_idx, "start");
        var mgr = try zygos.oci.OciManager.init(allocator, root_dir, args[0]);
        defer mgr.deinit();
        const resp = try mgr.sendIpcRequest("start", container_id, null, null);
        resp.deinit();
        std.debug.print("Container {s} started in background\n", .{container_id});
    } else if (std.mem.eql(u8, command, "run-workload")) {
        const container_id = requireContainerId(container_id_flag, args, &arg_idx, "run-workload");
        var mgr = try zygos.oci.OciManager.init(allocator, root_dir, args[0]);
        defer mgr.deinit();
        var parsed = try mgr.loadState(container_id);
        defer parsed.deinit();
        var state = parsed.value;
        mgr.runContainerWorkload(container_id) catch |err| {
            state.status = "stopped";
            state.exit_code = 1;
            try mgr.saveState(&state);
            return err;
        };
        state.status = "stopped";
        state.exit_code = 0;
        try mgr.saveState(&state);
    } else if (std.mem.eql(u8, command, "delete")) {
        const container_id = requireContainerId(container_id_flag, args, &arg_idx, "delete");
        var mgr = try zygos.oci.OciManager.init(allocator, root_dir, args[0]);
        defer mgr.deinit();
        const resp = try mgr.sendIpcRequest("delete", container_id, null, null);
        resp.deinit();
        std.debug.print("Container {s} deleted\n", .{container_id});
    } else if (std.mem.eql(u8, command, "state")) {
        const container_id = requireContainerId(container_id_flag, args, &arg_idx, "state");
        var mgr = try zygos.oci.OciManager.init(allocator, root_dir, args[0]);
        defer mgr.deinit();
        const resp = try mgr.sendIpcRequest("state", container_id, null, null);
        defer resp.deinit();
        const st = resp.value.state orelse {
            std.debug.print("Error: {s}\n", .{resp.value.error_msg orelse "container state not available"});
            std.process.exit(1);
        };
        var stream = std.Io.Writer.Allocating.init(allocator);
        defer stream.deinit();
        try std.json.Stringify.value(st, .{}, &stream.writer);
        try std.Io.File.stdout().writeStreamingAll(init.io, stream.written());
        try std.Io.File.stdout().writeStreamingAll(init.io, "\n");
    } else if (std.mem.eql(u8, command, "kill")) {
        const container_id = requireContainerId(container_id_flag, args, &arg_idx, "kill");
        const signal = if (arg_idx < args.len) args[arg_idx] else "SIGTERM";
        var mgr = try zygos.oci.OciManager.init(allocator, root_dir, args[0]);
        defer mgr.deinit();
        const resp = try mgr.sendIpcRequest("kill", container_id, null, signal);
        resp.deinit();
        std.debug.print("Signal {s} sent to container {s}\n", .{ signal, container_id });
    } else if (std.mem.eql(u8, command, "metrics")) {
        var http_mode = false;
        var once_mode = false;
        var http_port: u16 = 9090;
        while (arg_idx < args.len) {
            const arg = args[arg_idx];
            if (std.mem.eql(u8, arg, "--http")) {
                http_mode = true;
                arg_idx += 1;
            } else if (std.mem.eql(u8, arg, "--once")) {
                once_mode = true;
                arg_idx += 1;
            } else if (std.mem.eql(u8, arg, "--port") and arg_idx + 1 < args.len) {
                http_port = try std.fmt.parseInt(u16, args[arg_idx + 1], 10);
                http_mode = true;
                arg_idx += 2;
            } else return error.InvalidCliArguments;
        }
        if (http_mode) {
            if (comptime zygos.is_minimal_profile) {
                std.debug.print("[Error] Prometheus HTTP metrics unavailable in minimal profile\n", .{});
                std.process.exit(1);
            } else {
                var srv = try zygos.prometheus.MetricsHttpServer.start(http_port);
                defer srv.deinit();
                std.debug.print("Prometheus /metrics listening on http://127.0.0.1:{d}/metrics\n", .{srv.port});
                while (true) {
                    try srv.serveMetricsOnce(allocator, &zygos.prometheus.global_metrics, null);
                    if (once_mode) break;
                }
            }
        } else {
            var mgr = try zygos.oci.OciManager.init(allocator, root_dir, args[0]);
            defer mgr.deinit();
            const resp = try mgr.sendIpcRequest("metrics", "", null, null);
            defer resp.deinit();
            if (resp.value.metrics) |m| {
                try std.Io.File.stdout().writeStreamingAll(init.io, m);
            }
        }
    } else if (std.mem.eql(u8, command, "verify-sandbox")) {
        if (comptime zygos.is_minimal_profile) {
            std.debug.print("[Error] verify-sandbox unavailable in minimal profile\n", .{});
            std.process.exit(1);
        }
        var input_data = std.ArrayList(u8).empty;
        defer input_data.deinit(allocator);
        var buf: [4096]u8 = undefined;
        var r_obj = std.Io.File.Reader.init(std.Io.File.stdin(), std.Options.debug_io, &.{});
        while (true) {
            const bytes_read = r_obj.interface.readSliceShort(&buf) catch |err| {
                std.debug.print("Failed to read stdin: {s}\n", .{@errorName(err)});
                std.process.exit(1);
            };
            if (bytes_read == 0) break;
            input_data.appendSlice(allocator, buf[0..bytes_read]) catch |err| {
                std.debug.print("Failed to append data: {s}\n", .{@errorName(err)});
                std.process.exit(1);
            };
        }

        const verify_fn = struct {
            fn run(alloc: std.mem.Allocator, bytes: []const u8) !void {
                var dec = zygos.Decoder.init(bytes);
                var mod = try dec.decode(alloc);
                defer mod.deinit();
            }
        }.run;

        const res = zygos.parser_sandbox.runSandboxed(allocator, 16 * 1024 * 1024, void, verify_fn, .{input_data.items});
        if (res) |_| {
            std.process.exit(0);
        } else |err| {
            const stdout_file = std.Io.File.stdout();
            stdout_file.writeStreamingAll(init.io, @errorName(err)) catch {};
            std.process.exit(1);
        }
    } else if (std.mem.eql(u8, command, "run")) {
        runWasmCommand(allocator, init.io, args[arg_idx..]) catch |err| {
            std.debug.print("[Error] run failed: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
    } else if (std.mem.eql(u8, command, "preinit")) {
        cli_zk.runPreinitCommand(allocator, init.io, args[arg_idx..]) catch |err| {
            std.debug.print("[Error] preinit failed: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
    } else if (std.mem.eql(u8, command, "package")) {
        cli_zk.runPackageCommand(allocator, init.io, args[arg_idx..]) catch |err| {
            std.debug.print("[Error] package failed: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
    } else if (std.mem.eql(u8, command, "bindgen")) {
        if (comptime zygos.is_minimal_profile) {
            std.debug.print("[Error] bindgen unavailable in minimal profile\n", .{});
            std.process.exit(1);
        }
        zygos.v3_omnipresent.cli_bindgen.runBindgenCli(allocator, init.io, args[arg_idx..]) catch |err| {
            std.debug.print("[Error] bindgen failed: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
    } else if (std.mem.eql(u8, command, "repl")) {
        if (comptime zygos.is_minimal_profile) {
            std.debug.print("[Error] repl unavailable in minimal profile\n", .{});
            std.process.exit(1);
        }
        zygos.v3_omnipresent.cli_repl.runReplCli(allocator, init.io, args[arg_idx..]) catch |err| {
            std.debug.print("[Error] repl failed: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
    } else if (std.mem.eql(u8, command, "zk-vk")) {
        if (comptime zygos.is_minimal_profile) {
            std.debug.print("[Error] zk commands unavailable in minimal profile\n", .{});
            std.process.exit(1);
        }
        cli_zk.runZkVkCommand(allocator, init.io, args[arg_idx..]) catch |err| {
            std.debug.print("[Error] zk-vk failed: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
    } else if (std.mem.eql(u8, command, "zk-prove")) {
        if (comptime zygos.is_minimal_profile) {
            std.debug.print("[Error] zk commands unavailable in minimal profile\n", .{});
            std.process.exit(1);
        }
        cli_zk.runZkProveCommand(allocator, init.io, args[arg_idx..]) catch |err| {
            std.debug.print("[Error] zk-prove failed: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
    } else if (std.mem.eql(u8, command, "zk-verify")) {
        if (comptime zygos.is_minimal_profile) {
            std.debug.print("[Error] zk commands unavailable in minimal profile\n", .{});
            std.process.exit(1);
        }
        cli_zk.runZkVerifyCommand(allocator, init.io, args[arg_idx..]) catch |err| {
            std.debug.print("[Error] zk-verify failed: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
    } else {
        std.debug.print("Unknown command: {s}\n", .{command});
        printUsage();
        std.process.exit(1);
    }
}

fn requireContainerId(flag_val: ?[]const u8, args: []const []const u8, arg_idx: *usize, cmd: []const u8) []const u8 {
    if (flag_val) |id| return id;
    if (arg_idx.* >= args.len) {
        std.debug.print("Error: {s} requires a container ID\n", .{cmd});
        std.process.exit(1);
    }
    const id = args[arg_idx.*];
    arg_idx.* += 1;
    return id;
}

fn requireGlobalFlagValue(args: []const []const u8, arg_idx: *usize, flag: []const u8) []const u8 {
    if (arg_idx.* + 1 >= args.len) {
        std.debug.print("Error: {s} requires a value\n", .{flag});
        std.process.exit(1);
    }
    const val = args[arg_idx.* + 1];
    arg_idx.* += 2;
    return val;
}

fn runWasmCommand(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    var wasm_path: ?[]const u8 = null;
    var trace_mode = false;
    var disable_jit = false;
    var lazy_jit = false;
    var security_audit = false;
    var strict_security = false;
    var trusted_image = false;
    var control_socket = false;
    var simd_offload = false;
    var checkpoint_in: ?[]const u8 = null;
    var checkpoint_out: ?[]const u8 = null;
    var coverage_out: ?[]const u8 = null;
    // Optional host memory ceiling in bytes (--memory-limit); null
    // runs the module without a ceiling.
    var memory_limit: ?usize = null;
    var migration: cli_migration.MigrationFlags = .{};
    var invoke: zygos.cli_component.InvokeRequest = .{};
    defer invoke.deinit(allocator);
    var lto: zygos.cli_component.LtoRequest = .{};
    var idx: usize = 0;
    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        if (isHelpFlag(arg)) {
            printUsage();
            return;
        }
        if (std.mem.eql(u8, arg, "--trace")) {
            if (trace_mode) return error.InvalidCliArguments;
            trace_mode = true;
        } else if (std.mem.eql(u8, arg, "--disable-jit")) {
            if (disable_jit) return error.InvalidCliArguments;
            disable_jit = true;
        } else if (std.mem.eql(u8, arg, "--lazy-jit")) {
            if (lazy_jit) return error.InvalidCliArguments;
            lazy_jit = true;
        } else if (std.mem.eql(u8, arg, "--security-audit")) {
            if (security_audit) return error.InvalidCliArguments;
            security_audit = true;
        } else if (std.mem.eql(u8, arg, "--strict-security")) {
            if (strict_security) return error.InvalidCliArguments;
            strict_security = true;
            security_audit = true;
        } else if (std.mem.eql(u8, arg, "--trusted-image") or std.mem.eql(u8, arg, "--fast-image")) {
            if (trusted_image) return error.InvalidCliArguments;
            trusted_image = true;
        } else if (std.mem.eql(u8, arg, "--control-socket")) {
            if (control_socket) return error.InvalidCliArguments;
            control_socket = true;
        } else if (std.mem.eql(u8, arg, "--simd-offload")) {
            if (simd_offload) return error.InvalidCliArguments;
            simd_offload = true;
        } else if (std.mem.eql(u8, arg, "--checkpoint-in")) {
            idx += 1;
            if (idx >= args.len) return error.InvalidCliArguments;
            checkpoint_in = args[idx];
        } else if (std.mem.eql(u8, arg, "--checkpoint-out")) {
            idx += 1;
            if (idx >= args.len) return error.InvalidCliArguments;
            checkpoint_out = args[idx];
        } else if (std.mem.eql(u8, arg, "--coverage")) {
            if (coverage_out != null) return error.InvalidCliArguments;
            idx += 1;
            if (idx >= args.len) return error.InvalidCliArguments;
            coverage_out = args[idx];
        } else if (std.mem.eql(u8, arg, "--memory-limit")) {
            if (memory_limit != null) return error.InvalidCliArguments;
            idx += 1;
            if (idx >= args.len) return error.InvalidCliArguments;
            memory_limit = std.fmt.parseInt(usize, args[idx], 0) catch return error.InvalidCliArguments;
        } else if (cli_migration.isMigrationFlag(arg)) {
            cli_migration.consumeMigrationFlag(args, &idx, &migration) catch
                return error.InvalidCliArguments;
        } else if (std.mem.eql(u8, arg, "--invoke")) {
            try invoke.parseFlag(args, &idx);
        } else if (std.mem.eql(u8, arg, "--lto-out")) {
            try lto.parseOutFlag(args, &idx);
        } else if (std.mem.eql(u8, arg, "--lto-shared")) {
            try lto.parseSharedFlag();
        } else if (wasm_path == null and arg.len > 0 and arg[0] != '-') {
            wasm_path = arg;
        } else {
            try invoke.collectArg(allocator, arg);
        }
    }
    cli_hooks.runBootDiagnostics(trace_mode);
    if (disable_jit and lazy_jit) return error.InvalidCliArguments;
    // Coverage needs the eager JIT path: the lazy compiler has no
    // coverage entry point, and with the JIT disabled there is no
    // compiled code to instrument.
    if (coverage_out != null and (disable_jit or lazy_jit)) return error.InvalidCliArguments;
    const wp = wasm_path orelse {
        std.debug.print("Error: run requires a .wasm or .zygos_mod file path\n", .{});
        return error.InvalidCliArguments;
    };

    var loaded = try zygos.cli_component.loadRunModule(allocator, io, wp, trace_mode, trusted_image, readAllFile);
    defer loaded.deinit();
    const module = loaded.modulePtr();

    if (try zygos.cli_component.hostIfComponent(allocator, io, module, &invoke, &lto, trace_mode, memory_limit)) return;

    if (security_audit) {
        var analyzer = zygos.security.BinarySecurityAnalyzer.init(allocator, .{});
        const report = try analyzer.analyze(module);
        if (trace_mode) {
            std.debug.print("[SecurityAudit] safe={} imports={d} funcs={d} max_depth={d} cycles={d}\n", .{
                report.is_safe, report.imports_audited, report.functions_audited, report.max_call_depth, report.recursion_cycles_detected,
            });
        }
        if (!report.is_safe) {
            if (report.violation) |v| {
                std.debug.print("[SecurityAudit] Warning: {s}\n", .{v});
            }
            if (strict_security) return error.ValidationError;
        }
    }
    // With --memory-limit the store carries the host memory ceiling;
    // instantiation and invocation below route through the store
    // allocator, which is the ceiling allocator in that case and the
    // plain allocator otherwise.
    var store = if (memory_limit) |limit| try zygos.Store.initLimited(allocator, limit) else zygos.Store.init(allocator);
    defer store.deinit();
    store.enforce_security_audit = strict_security;
    cli_hooks.startTelemetry(&store);
    const control = cli_hooks.startControlSocket(allocator, &store, control_socket);
    defer if (control) |c| cli_hooks.stopControlSocket(allocator, c);
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    // A migration run embeds the guest under preview 2: the migration
    // census reads only preview-2 stores, and no other production path
    // configures a store for preview 2. Preview 1 is not linked in
    // that mode, so a guest importing preview-1 functions alongside
    // migration flags fails to instantiate, by name, at link time.
    var migration_runtime: ?cli_migration.MigrationRuntime = null;
    defer if (migration_runtime) |*rt| rt.deinit(allocator);
    if (migration.any()) {
        migration_runtime = try cli_migration.setupPreview2Store(allocator, &store, &linker);
    } else {
        try zygos.wasi.defineWasi(allocator, &store, &linker);
    }

    var jit_disp: ?*zygos.jit.JitDispatcher = null;
    if (comptime zygos.has_native_jit) if (!disable_jit) {
        jit_disp = if (lazy_jit)
            zygos.jit.impl.call_bridge.compileModuleJitLazy(allocator, module, store.constant_time) catch null
        else if (coverage_out != null)
            zygos.jit.impl.call_bridge.compileModuleJitWithCoverage(allocator, module, store.constant_time, true) catch null
        else
            zygos.jit.compileModuleJitUnchecked(allocator, module, store.constant_time, false) catch null;
    };
    defer if (jit_disp) |d| if (comptime zygos.has_native_jit) {
        d.detachFromStore(&store);
        if (d.decRef()) {
            d.deinit();
            allocator.destroy(d);
        }
    };

    if (trace_mode) {
        std.debug.print("[Trace] Instantiating module...\n", .{});
        if (disable_jit) std.debug.print("[Trace] JIT disabled by --disable-jit.\n", .{});
        if (lazy_jit) std.debug.print("[Trace] Lazy JIT enabled by --lazy-jit.\n", .{});
    }
    const instance = try zygos.vm.instantiateUnchecked(store.allocator, &store, module, &linker);
    defer instance.deinit();
    if (checkpoint_in) |ckpt_path| {
        try cli_hooks.loadCheckpoint(allocator, io, &store, instance, ckpt_path);
    }
    if (migration.migrate_in) |mig_path| {
        const adopted = try cli_migration.migrateIn(allocator, &store, mig_path, try migration.key());
        std.debug.print("[Migration] mode={s} connections={d} direction=in\n", .{ cli_migration.migrationModeName(), adopted });
    }
    // The SIMD offload inspection is off by default: it used to run on
    // every `run` and discard its own result, charging every execution a
    // full bytecode scan (and a speculative dispatch on synthetic buffers
    // for eligible loops) that nobody consumed. Behind --simd-offload it
    // runs and prints its report, so the flag always has a visible effect.
    if (simd_offload) {
        const offload_report = cli_hooks.inspectAndOffloadSimd(allocator, module, trace_mode);
        std.debug.print("[SimdOffload] eligible loops found: {d}, executed: {d}\n", .{ offload_report.eligible_found, offload_report.executed });
    }
    if (comptime zygos.has_native_jit) {
        if (jit_disp) |d| d.attachToStore(&store) else {
            store.jit_dispatcher = null;
            store.osr_callback = null;
            store.pgo_branch_callback = null;
        }
    }
    if (trace_mode) std.debug.print("[Trace] Invoking '_start'...\n", .{});
    if (instance.invokeFunctionName(store.allocator, &store, "_start", &.{})) |res| {
        defer store.allocator.free(res);
        if (trace_mode) std.debug.print("[Trace] Execution completed gracefully.\n", .{});
    } else |err| if (err == error.ExportNotFound) {
        std.debug.print("[Warning] No '_start' export found in module. Nothing to execute.\n", .{});
    } else {
        if (err == error.UnreachableInstruction or err == error.RuntimePanic) {
            const existing_dump = zygos.vm.store_mod.invoke_mod.getLastTrapStackDump();
            if (existing_dump.len == 0) {
                cli_hooks.emitCliDwarfStackDump(allocator, module);
            }
        }
        return err;
    }
    if (checkpoint_out) |ckpt_path| {
        try cli_hooks.saveCheckpoint(allocator, io, &store, instance, ckpt_path);
    }
    if (migration.migrate_out) |mig_path| {
        const sent = try cli_migration.migrateOut(allocator, &store, mig_path, try migration.key());
        std.debug.print("[Migration] mode={s} connections={d} direction=out\n", .{ cli_migration.migrationModeName(), sent });
    }
    if (coverage_out) |cov_path| {
        // The coverage generator is a field of the native dispatcher
        // only: without a native JIT the dispatcher is a stub without
        // that field and no compiled code exists to instrument, so the
        // request fails by name instead of writing an empty report.
        if (comptime zygos.has_native_jit) {
            const disp = jit_disp orelse return error.JitUnavailable;
            var report: std.Io.Writer.Allocating = .init(allocator);
            defer report.deinit();
            try disp.coverage_generator.exportReport(&report.writer, std.fs.path.basename(wp));
            const cov_file = try std.Io.Dir.cwd().createFile(io, cov_path, .{});
            defer cov_file.close(io);
            try cov_file.writeStreamingAll(io, report.written());
            if (trace_mode) std.debug.print("[Coverage] report written to {s}\n", .{cov_path});
        } else return error.JitUnavailable;
    }
}
