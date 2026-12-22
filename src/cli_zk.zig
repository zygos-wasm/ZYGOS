//! cli_zk.zig - the file-transform commands of the CLI: the zk
//! proving trio (zk-vk, zk-prove, zk-verify), preinit and package,
//! with the small argument and file helpers they share with the rest
//! of the command line. They live apart from main.zig so the entry
//! point stays a dispatcher.

const std = @import("std");
const zygos = @import("zygos.zig");
const cli_preinit = @import("cli_preinit.zig");

const MAX_CLI_INPUT_BYTES: usize = 64 * 1024 * 1024;

pub fn readAllFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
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

pub fn writeAllFile(io: std.Io, path: []const u8, data: []const u8) !void {
    var file = try std.Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    try file.writeStreamingAll(io, data);
}

pub fn parseCliInt64(raw: []const u8) !i64 {
    return std.fmt.parseInt(i64, raw, 0) catch |err| {
        if (err == error.Overflow and (std.mem.startsWith(u8, raw, "0x") or std.mem.startsWith(u8, raw, "0X"))) {
            return @bitCast(try std.fmt.parseInt(u64, raw, 0));
        }
        return err;
    };
}

pub fn formatDigestHex(digest: [32]u8) [64]u8 {
    var digest_hex: [64]u8 = undefined;
    const hex_chars = "0123456789abcdef";
    for (digest, 0..) |b, idx| {
        digest_hex[idx * 2] = hex_chars[b >> 4];
        digest_hex[idx * 2 + 1] = hex_chars[b & 0x0F];
    }
    return digest_hex;
}

pub fn isHelpFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h");
}

pub fn nextFlagVal(args: []const []const u8, i: *usize, existing: ?[]const u8) ![]const u8 {
    if (existing != null or i.* + 1 >= args.len) return error.InvalidCliArguments;
    const v = args[i.* + 1];
    i.* += 2;
    return v;
}

pub fn runZkVkCommand(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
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

pub fn runZkProveCommand(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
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

pub fn runZkVerifyCommand(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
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

pub fn runPreinitCommand(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    var input_path: ?[]const u8 = null;
    var output_path: ?[]const u8 = null;
    var func_name: ?[]const u8 = null;
    var memory_limit: ?usize = null;
    var memory_limit_raw: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (isHelpFlag(arg)) {
            printUsage();
            return;
        }
        if (std.mem.eql(u8, arg, "--memory-limit")) {
            const raw = try nextFlagVal(args, &i, memory_limit_raw);
            memory_limit_raw = raw;
            memory_limit = std.fmt.parseInt(usize, raw, 0) catch return error.InvalidCliArguments;
        } else if (std.mem.eql(u8, arg, "--func") or std.mem.eql(u8, arg, "-f")) func_name = try nextFlagVal(args, &i, func_name) else if (input_path == null and arg.len > 0 and arg[0] != '-') {
            input_path = arg;
            i += 1;
        } else if (output_path == null and arg.len > 0 and arg[0] != '-') {
            output_path = arg;
            i += 1;
        } else return error.InvalidCliArguments;
    }
    const input_bytes = try readAllFile(allocator, io, input_path orelse return error.InvalidCliArguments);
    defer allocator.free(input_bytes);
    const out_bytes = try cli_preinit.preinitWasmBytesWithLimit(allocator, input_bytes, func_name, memory_limit);
    defer allocator.free(out_bytes);
    const out_p = output_path orelse return error.InvalidCliArguments;
    try writeAllFile(io, out_p, out_bytes);
    std.debug.print("Pre-initialized module written: {s} ({d} -> {d} bytes)\n", .{ out_p, input_bytes.len, out_bytes.len });
}

pub fn runPackageCommand(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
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

pub fn printUsage() void {
    std.debug.print(
        \\ZYGOS OCI Runtime CLI
        \\Usage: zygos [--root <root-path>] <command> [options]
        \\Commands:
        \\  run <file.wasm|file.zygos_mod> [--trace] [--disable-jit] [--lazy-jit] [--security-audit] [--trusted-image] [--simd-offload] [--invoke <name> <scalar args...>] [--lto-out <path> [--lto-shared]] [--migrate-in <path> | --migrate-out <path>] [--migration-key <64 hex chars>] [--coverage <path>] [--memory-limit <bytes>]  Execute a WebAssembly or .zygos_mod file natively; --invoke runs a named export of a Component Model binary; --lto-out writes a native artifact produced by inter-module LLVM LTO over a component's core modules; --simd-offload (off by default) scans the module for GPU-eligible SIMD loops, dispatches them, and prints how many eligible loops were found and executed; --migrate-out hands the guest's live connections to a waiting destination at <path> after the run, --migrate-in adopts connections handed over at <path> before the run; both require --migration-key and embed the guest under WASI preview 2; --coverage writes the JIT block coverage report (format=1) to <path> after the run and requires the eager JIT path; --memory-limit caps the host memory the guest's store may allocate
        \\  preinit <in.wasm> <out.wasm> [--func <fn>] [--memory-limit <bytes>] Snapshot initialized memory and globals
        \\  package <in.wasm> <out> [--func <fn>] [--target pe64|elf-x64|elf-arm64]  Emit standalone native PE/ELF binary
        \\  bindgen <in.wasm|in.wit> --lang c|python|rust|go --out <file>  Generate typed FFI bindings
        \\  repl [--memory-limit <bytes>] [file.wasm]  Start interactive WebAssembly inspection REPL
        \\  zk-vk <file.wasm> --out <program.vk>       Compile and export deterministic zkWASM VK
        \\  zk-prove <file.wasm> --export <fn> --out <proof> [--arg N]... [--vk-out <vk>] [--high-security] [--max-steps N]
        \\  zk-verify --vk <vk> [--wasm <file.wasm>] --proof <proof> --export <fn> --output N [--arg N]... [--high-security]
        \\  create <id> --bundle <bundle-path>         Create a container from bundle config
        \\  start <id> | delete <id> | state <id> | kill <id> [<sig>] | metrics
        \\
    , .{});
}
