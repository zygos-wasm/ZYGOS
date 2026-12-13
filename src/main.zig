const std = @import("std");
const zygos = @import("zygos.zig");
const cli_preinit = @import("cli_preinit.zig");
const cli_hooks = @import("cli_runtime_hooks.zig");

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
        var mgr = try zygos.oci.OciManager.init(allocator, root_dir, args[0]);
        defer mgr.deinit();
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
        runPreinitCommand(allocator, init.io, args[arg_idx..]) catch |err| {
            std.debug.print("[Error] preinit failed: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
    } else if (std.mem.eql(u8, command, "package")) {
        runPackageCommand(allocator, init.io, args[arg_idx..]) catch |err| {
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
        runZkVkCommand(allocator, init.io, args[arg_idx..]) catch |err| {
            std.debug.print("[Error] zk-vk failed: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
    } else if (std.mem.eql(u8, command, "zk-prove")) {
        if (comptime zygos.is_minimal_profile) {
            std.debug.print("[Error] zk commands unavailable in minimal profile\n", .{});
            std.process.exit(1);
        }
        runZkProveCommand(allocator, init.io, args[arg_idx..]) catch |err| {
            std.debug.print("[Error] zk-prove failed: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
    } else if (std.mem.eql(u8, command, "zk-verify")) {
        if (comptime zygos.is_minimal_profile) {
            std.debug.print("[Error] zk commands unavailable in minimal profile\n", .{});
            std.process.exit(1);
        }
        runZkVerifyCommand(allocator, init.io, args[arg_idx..]) catch |err| {
            std.debug.print("[Error] zk-verify failed: {s}\n", .{@errorName(err)});
            std.process.exit(1);
        };
    } else {
        std.debug.print("Unknown command: {s}\n", .{command});
        printUsage();
        std.process.exit(1);
    }
}

const MAX_CLI_INPUT_BYTES: usize = 64 * 1024 * 1024;

fn readAllFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    if (file.length(io)) |file_len| {
        if (file_len > MAX_CLI_INPUT_BYTES) return error.FileTooBig;
        if (file_len > 0) {
            const len: usize = @intCast(file_len);
            const buf = try allocator.alloc(u8, len);
            var fallback_to_stream = false;
            errdefer allocator.free(buf);
            var total_read: usize = 0;
            while (total_read < len) {
                var slices = [_][]u8{buf[total_read..]};
                const n = file.readPositional(io, &slices, total_read) catch |err| {
                    if (total_read == 0) {
                        fallback_to_stream = true;
                        break;
                    }
                    return err;
                };
                if (n == 0) break;
                total_read += n;
            }
            if (!fallback_to_stream) return if (total_read == len) buf else try allocator.realloc(buf, total_read);
            allocator.free(buf);
        }
    } else |_| {}

    var reader = std.Io.File.Reader.init(file, io, &.{});
    var list: std.ArrayListUnmanaged(u8) = .empty;
    errdefer list.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = try reader.interface.readSliceShort(&chunk);
        if (n == 0) break;
        if (n > MAX_CLI_INPUT_BYTES - list.items.len) return error.FileTooBig;
        try list.appendSlice(allocator, chunk[0..n]);
    }
    return list.toOwnedSlice(allocator);
}

fn writeAllFile(io: std.Io, path: []const u8, data: []const u8) !void {
    var file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, data);
}

fn parseCliInt64(raw: []const u8) !i64 {
    return std.fmt.parseInt(i64, raw, 0) catch |err| {
        if (err == error.Overflow and (std.mem.startsWith(u8, raw, "0x") or std.mem.startsWith(u8, raw, "0X"))) {
            return @bitCast(try std.fmt.parseInt(u64, raw, 0));
        }
        return err;
    };
}

fn formatDigestHex(digest: [32]u8) [64]u8 {
    var digest_hex: [64]u8 = undefined;
    const hex_chars = "0123456789abcdef";
    for (digest, 0..) |b, idx| {
        digest_hex[idx * 2] = hex_chars[b >> 4];
        digest_hex[idx * 2 + 1] = hex_chars[b & 0x0F];
    }
    return digest_hex;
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

fn isHelpFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h");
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
    const wp = wasm_path orelse {
        std.debug.print("Error: run requires a .wasm or .zygos_mod file path\n", .{});
        return error.InvalidCliArguments;
    };

    var loaded = try zygos.cli_component.loadRunModule(allocator, io, wp, trace_mode, trusted_image, readAllFile);
    defer loaded.deinit();
    const module = loaded.modulePtr();

    if (try zygos.cli_component.hostIfComponent(allocator, io, module, &invoke, &lto, trace_mode)) return;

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
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    store.enforce_security_audit = strict_security;
    cli_hooks.iniciarTelemetria(&store);
    const controle = cli_hooks.iniciarSocketControle(allocator, &store, control_socket);
    defer if (controle) |c| cli_hooks.pararSocketControle(allocator, c);
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    try zygos.wasi.defineWasi(allocator, &store, &linker);

    var jit_disp: ?*zygos.jit.JitDispatcher = null;
    if (comptime zygos.has_native_jit) if (!disable_jit) {
        jit_disp = if (lazy_jit)
            zygos.jit.impl.call_bridge.compileModuleJitLazy(allocator, module, store.constant_time) catch null
        else
            zygos.jit.compileModuleJit(allocator, module, store.constant_time) catch null;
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
    const instance = try zygos.instantiate(allocator, &store, module, &linker);
    defer instance.deinit();
    if (checkpoint_in) |ckpt_path| {
        try cli_hooks.loadCheckpoint(allocator, io, &store, instance, ckpt_path);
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
    if (instance.invokeFunctionName(allocator, &store, "_start", &.{})) |res| {
        defer allocator.free(res);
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
}

fn nextFlagVal(args: []const []const u8, i: *usize, existing: ?[]const u8) ![]const u8 {
    if (existing != null or i.* + 1 >= args.len) return error.InvalidCliArguments;
    const v = args[i.* + 1];
    i.* += 2;
    return v;
}

fn runZkVkCommand(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    var wasm_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (isHelpFlag(arg)) {
            printUsage();
            return;
        }
        if (std.mem.eql(u8, arg, "--out") or std.mem.eql(u8, arg, "-o")) out_path = try nextFlagVal(args, &i, out_path) else if (wasm_path == null and arg.len > 0 and arg[0] != '-') {
            wasm_path = arg;
            i += 1;
        } else return error.InvalidCliArguments;
    }
    const wasm_bytes = try readAllFile(allocator, io, wasm_path orelse return error.InvalidCliArguments);
    defer allocator.free(wasm_bytes);
    var prog = try zygos.zk.PreparedProgram.compile(allocator, wasm_bytes);
    defer prog.deinit();
    const vk_bytes = try prog.vk.toBytes(allocator);
    defer allocator.free(vk_bytes);
    const op = out_path orelse return error.InvalidCliArguments;
    try writeAllFile(io, op, vk_bytes);
    std.debug.print("VK written: {s} digest={s} rom_len={d} init_len={d} bytes={d}\n", .{
        op, formatDigestHex(prog.vk.vk_digest), prog.vk.rom_domain_len, prog.vk.init_mem_domain_len, vk_bytes.len,
    });
}

fn runZkProveCommand(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    var wasm_path: ?[]const u8 = null;
    var export_name: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var vk_out_path: ?[]const u8 = null;
    var high_security = false;
    var seen_max_steps = false;
    var max_steps: usize = zygos.zk.wasm_trace_vm.MAX_TRACE_STEPS;
    var call_args: std.ArrayListUnmanaged(i64) = .empty;
    defer call_args.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (isHelpFlag(arg)) {
            printUsage();
            return;
        }
        if (std.mem.eql(u8, arg, "--export") or std.mem.eql(u8, arg, "-e")) export_name = try nextFlagVal(args, &i, export_name) else if (std.mem.eql(u8, arg, "--arg") or std.mem.eql(u8, arg, "-a")) {
            if (i + 1 >= args.len) return error.InvalidCliArguments;
            try call_args.append(allocator, try parseCliInt64(args[i + 1]));
            i += 2;
        } else if (std.mem.eql(u8, arg, "--out") or std.mem.eql(u8, arg, "-o")) out_path = try nextFlagVal(args, &i, out_path) else if (std.mem.eql(u8, arg, "--vk-out")) vk_out_path = try nextFlagVal(args, &i, vk_out_path) else if (std.mem.eql(u8, arg, "--max-steps")) {
            if (seen_max_steps or i + 1 >= args.len) return error.InvalidCliArguments;
            max_steps = try std.fmt.parseInt(usize, args[i + 1], 0);
            if (max_steps == 0 or max_steps > zygos.zk.wasm_trace_vm.MAX_TRACE_STEPS) return error.InvalidCliArguments;
            seen_max_steps = true;
            i += 2;
        } else if (std.mem.eql(u8, arg, "--high-security")) {
            if (high_security) return error.InvalidCliArguments;
            high_security = true;
            i += 1;
        } else if (wasm_path == null and arg.len > 0 and arg[0] != '-') {
            wasm_path = arg;
            i += 1;
        } else return error.InvalidCliArguments;
    }
    const wp = wasm_path orelse return error.InvalidCliArguments;
    const exp_name = export_name orelse return error.InvalidCliArguments;
    const op = out_path orelse return error.InvalidCliArguments;
    const wasm_bytes = try readAllFile(allocator, io, wp);
    defer allocator.free(wasm_bytes);
    var prog = try zygos.zk.PreparedProgram.compile(allocator, wasm_bytes);
    defer prog.deinit();
    var lkp = try zygos.zk.LookupTableData.build(allocator);
    defer lkp.deinit(allocator);
    const fri_cfg = if (high_security) zygos.zk.stark_types.friConfigHighSecurity() else zygos.zk.stark_types.friConfig();
    var proof = try zygos.zk.ZkWasmProver.provePreparedWithOptions(allocator, &prog, &lkp, exp_name, call_args.items, .{ .fri_config = fri_cfg, .max_trace_steps = max_steps });
    defer proof.deinit(allocator);
    const proof_bytes = try proof.toBytes(allocator);
    defer allocator.free(proof_bytes);
    try writeAllFile(io, op, proof_bytes);
    if (vk_out_path) |vk_path| {
        const vk_bytes = try prog.vk.toBytes(allocator);
        defer allocator.free(vk_bytes);
        try writeAllFile(io, vk_path, vk_bytes);
    }
    std.debug.print("PROOF written: {s} vk={s} output={d} domain={d} bytes={d} queries={d} grind={d}\n", .{
        op, formatDigestHex(prog.vk.vk_digest), proof.public_output, proof.exec_domain_len, proof_bytes.len, fri_cfg.num_queries, fri_cfg.grind_bits,
    });
}

fn runZkVerifyCommand(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    var vk_path: ?[]const u8 = null;
    var wasm_path: ?[]const u8 = null;
    var proof_path: ?[]const u8 = null;
    var export_name: ?[]const u8 = null;
    var expected_out: ?i64 = null;
    var high_security = false;
    var call_args: std.ArrayListUnmanaged(i64) = .empty;
    defer call_args.deinit(allocator);

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (isHelpFlag(arg)) {
            printUsage();
            return;
        }
        if (std.mem.eql(u8, arg, "--vk")) vk_path = try nextFlagVal(args, &i, vk_path) else if (std.mem.eql(u8, arg, "--wasm")) wasm_path = try nextFlagVal(args, &i, wasm_path) else if (std.mem.eql(u8, arg, "--proof") or std.mem.eql(u8, arg, "-p")) proof_path = try nextFlagVal(args, &i, proof_path) else if (std.mem.eql(u8, arg, "--export") or std.mem.eql(u8, arg, "-e")) export_name = try nextFlagVal(args, &i, export_name) else if (std.mem.eql(u8, arg, "--arg") or std.mem.eql(u8, arg, "-a")) {
            if (i + 1 >= args.len) return error.InvalidCliArguments;
            try call_args.append(allocator, try parseCliInt64(args[i + 1]));
            i += 2;
        } else if (std.mem.eql(u8, arg, "--output")) {
            if (expected_out != null or i + 1 >= args.len) return error.InvalidCliArguments;
            expected_out = try parseCliInt64(args[i + 1]);
            i += 2;
        } else if (std.mem.eql(u8, arg, "--high-security")) {
            if (high_security) return error.InvalidCliArguments;
            high_security = true;
            i += 1;
        } else return error.InvalidCliArguments;
    }
    const vp = vk_path orelse return error.InvalidCliArguments;
    const pp = proof_path orelse return error.InvalidCliArguments;
    const exp_name = export_name orelse return error.InvalidCliArguments;
    const out_val = expected_out orelse return error.InvalidCliArguments;
    const vk_bytes = try readAllFile(allocator, io, vp);
    defer allocator.free(vk_bytes);
    var vk = try zygos.zk.ProgramVk.fromBytes(allocator, vk_bytes);
    defer vk.deinit(allocator);
    if (wasm_path) |wp| {
        const wasm_bytes = try readAllFile(allocator, io, wp);
        defer allocator.free(wasm_bytes);
        var actual_sha: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(wasm_bytes, &actual_sha, .{});
        if (!std.mem.eql(u8, &actual_sha, &vk.wasm_sha256)) return error.ProgramVkMismatch;
    }
    const proof_bytes = try readAllFile(allocator, io, pp);
    defer allocator.free(proof_bytes);
    var proof = try zygos.zk.StarkProof.fromBytes(allocator, proof_bytes);
    defer proof.deinit(allocator);
    var lkp = try zygos.zk.LookupTableData.build(allocator);
    defer lkp.deinit(allocator);
    const ok = if (high_security)
        try zygos.zk.ZkWasmVerifier.verifyWithConfig(allocator, &proof, &vk, &lkp, exp_name, call_args.items, out_val, zygos.zk.stark_types.friConfigHighSecurity())
    else
        try zygos.zk.ZkWasmVerifier.verify(allocator, &proof, &vk, &lkp, exp_name, call_args.items, out_val);
    if (!ok) return error.InvalidStarkProof;
    std.debug.print("VALID output={d} domain={d} queries={d} grind={d}\n", .{
        out_val, proof.exec_domain_len, proof.fri_config.num_queries, proof.fri_config.grind_bits,
    });
}

fn runPreinitCommand(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    var input_path: ?[]const u8 = null;
    var output_path: ?[]const u8 = null;
    var func_name: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (isHelpFlag(arg)) {
            printUsage();
            return;
        }
        if (std.mem.eql(u8, arg, "--func") or std.mem.eql(u8, arg, "-f")) func_name = try nextFlagVal(args, &i, func_name) else if (input_path == null and arg.len > 0 and arg[0] != '-') {
            input_path = arg;
            i += 1;
        } else if (output_path == null and arg.len > 0 and arg[0] != '-') {
            output_path = arg;
            i += 1;
        } else return error.InvalidCliArguments;
    }
    const input_bytes = try readAllFile(allocator, io, input_path orelse return error.InvalidCliArguments);
    defer allocator.free(input_bytes);
    const out_bytes = try cli_preinit.preinitWasmBytes(allocator, input_bytes, func_name);
    defer allocator.free(out_bytes);
    const out_p = output_path orelse return error.InvalidCliArguments;
    try writeAllFile(io, out_p, out_bytes);
    std.debug.print("Pre-initialized module written: {s} ({d} -> {d} bytes)\n", .{ out_p, input_bytes.len, out_bytes.len });
}

fn runPackageCommand(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    if (comptime !zygos.has_native_jit) return error.Unsupported;
    var input_path: ?[]const u8 = null;
    var output_path: ?[]const u8 = null;
    var func_name: ?[]const u8 = null;
    var target = zygos.aot.standalone_packager.TargetFormat.hostDefault();
    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (isHelpFlag(arg)) {
            printUsage();
            return;
        }
        if (std.mem.eql(u8, arg, "--func") or std.mem.eql(u8, arg, "-f")) {
            func_name = try nextFlagVal(args, &i, func_name);
        } else if (std.mem.eql(u8, arg, "--target") and i + 1 < args.len) {
            const t = args[i + 1];
            target = if (std.mem.eql(u8, t, "pe64")) .pe32_plus_x86_64 else if (std.mem.eql(u8, t, "elf-x64")) .elf64_x86_64 else if (std.mem.eql(u8, t, "elf-arm64")) .elf64_aarch64 else return error.InvalidCliArguments;
            i += 2;
        } else if (input_path == null and arg.len > 0 and arg[0] != '-') {
            input_path = arg;
            i += 1;
        } else if (output_path == null and arg.len > 0 and arg[0] != '-') {
            output_path = arg;
            i += 1;
        } else return error.InvalidCliArguments;
    }
    const wasm_bytes = try readAllFile(allocator, io, input_path orelse return error.InvalidCliArguments);
    defer allocator.free(wasm_bytes);
    const out_p = output_path orelse return error.InvalidCliArguments;
    const n = try zygos.v3_omnipresent.StandaloneAotCompiler.packageWasmExecutable(allocator, wasm_bytes, out_p, func_name, target);
    std.debug.print("Packaged standalone executable: {s} ({s}, {d} bytes)\n", .{ out_p, @tagName(target), n });
}

fn printUsage() void {
    std.debug.print(
        \\ZYGOS OCI Runtime CLI
        \\Usage: zygos [--root <root-path>] <command> [options]
        \\Commands:
        \\  run <file.wasm|file.zygos_mod> [--trace] [--disable-jit] [--lazy-jit] [--security-audit] [--trusted-image] [--simd-offload] [--invoke <name> <scalar args...>] [--lto-out <path> [--lto-shared]]  Execute a WebAssembly or .zygos_mod file natively; --invoke runs a named export of a Component Model binary; --lto-out writes a native artifact produced by inter-module LLVM LTO over a component's core modules; --simd-offload (off by default) scans the module for GPU-eligible SIMD loops, dispatches them, and prints how many eligible loops were found and executed
        \\  preinit <in.wasm> <out.wasm> [--func <fn>] Snapshot initialized memory and globals
        \\  package <in.wasm> <out> [--func <fn>] [--target pe64|elf-x64|elf-arm64]  Emit standalone native PE/ELF binary
        \\  bindgen <in.wasm|in.wit> --lang c|python|rust|go --out <file>  Generate typed FFI bindings
        \\  repl [file.wasm]                           Start interactive WebAssembly inspection REPL
        \\  zk-vk <file.wasm> --out <program.vk>       Compile and export deterministic zkWASM VK
        \\  zk-prove <file.wasm> --export <fn> --out <proof> [--arg N]... [--vk-out <vk>] [--high-security] [--max-steps N]
        \\  zk-verify --vk <vk> [--wasm <file.wasm>] --proof <proof> --export <fn> --output N [--arg N]... [--high-security]
        \\  create <id> --bundle <bundle-path>         Create a container from bundle config
        \\  start <id> | delete <id> | state <id> | kill <id> [<sig>] | metrics
        \\
    , .{});
}
