const std = @import("std");
const builtin = @import("builtin");
const ir = @import("ir.zig");
const module_pkg = @import("../module.zig");
const emit = @import("formal_verifier_z3_emit.zig");
const native = @import("formal_verifier_z3_native.zig");

pub const SolverVerdict = native.SolverVerdict;
pub const ProofResult = native.ProofResult;
pub const SolverOutcome = native.SolverOutcome;
pub const SolverRoute = native.SolverRoute;
pub const SolverReport = native.SolverReport;
pub const VerificationState = native.VerificationState;

const BufferWriter = emit.BufferWriter;

pub const NativeArch = enum {
    x86_64,
    arm64,
    riscv64,
};

const RegWidth = enum { w32, w64 };

const ParsedLowering = struct {
    bv_op: []const u8,
    is_64bit: bool,
};

fn classifyArchReg(tok: []const u8, arch: NativeArch) ?RegWidth {
    switch (arch) {
        .x86_64 => {
            const regs32 = [_][]const u8{
                "eax", "ecx", "edx",  "ebx",  "esp",  "ebp",  "esi",  "edi",
                "r8d", "r9d", "r10d", "r11d", "r12d", "r13d", "r14d", "r15d",
            };
            for (regs32) |r| {
                if (std.mem.eql(u8, tok, r)) return .w32;
            }
            const regs64 = [_][]const u8{
                "rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi",
                "r8",  "r9",  "r10", "r11", "r12", "r13", "r14", "r15",
            };
            for (regs64) |r| {
                if (std.mem.eql(u8, tok, r)) return .w64;
            }
            return null;
        },
        .arm64 => {
            if (std.mem.eql(u8, tok, "wzr") or std.mem.eql(u8, tok, "wsp")) return .w32;
            if (std.mem.eql(u8, tok, "xzr") or std.mem.eql(u8, tok, "sp")) return .w64;
            if (tok.len >= 2 and (tok[0] == 'w' or tok[0] == 'x')) {
                const num = std.fmt.parseInt(u8, tok[1..], 10) catch return null;
                if (num <= 30) return if (tok[0] == 'w') .w32 else .w64;
            }
            return null;
        },
        .riscv64 => {
            const fixed64 = [_][]const u8{ "zero", "ra", "sp", "gp", "tp" };
            for (fixed64) |r| {
                if (std.mem.eql(u8, tok, r)) return .w64;
            }
            if (tok.len >= 2 and tok[0] == 'x') {
                const n = std.fmt.parseInt(u8, tok[1..], 10) catch return null;
                if (n <= 31) return .w64;
            }
            if (tok.len == 2 and tok[0] == 'a' and tok[1] >= '0' and tok[1] <= '7') return .w64;
            if (tok.len == 2 and tok[0] == 't' and tok[1] >= '0' and tok[1] <= '6') return .w64;
            if (tok.len >= 2 and tok[0] == 's') {
                const n = std.fmt.parseInt(u8, tok[1..], 10) catch return null;
                if (n <= 11) return .w64;
            }
            return null;
        },
    }
}

fn isValidMemoryOperand(operand: []const u8, arch: NativeArch, expected_width: RegWidth) bool {
    const trimmed = std.mem.trim(u8, operand, " \t");
    switch (arch) {
        .x86_64 => {
            var body = trimmed;
            if (std.mem.startsWith(u8, body, "dword ptr ")) {
                if (expected_width != .w32) return false;
                body = std.mem.trim(u8, body["dword ptr ".len..], " \t");
            } else if (std.mem.startsWith(u8, body, "qword ptr ")) {
                if (expected_width != .w64) return false;
                body = std.mem.trim(u8, body["qword ptr ".len..], " \t");
            }
            if (body.len < 5 or body[0] != '[' or body[body.len - 1] != ']') return false;
            const inner = body[1 .. body.len - 1];
            var it = std.mem.tokenizeAny(u8, inner, " +\t*");
            var saw_base = false;
            while (it.next()) |tok| {
                if (classifyArchReg(tok, .x86_64)) |rw| {
                    if (rw != .w64) return false;
                    saw_base = true;
                } else if (std.fmt.parseInt(i64, tok, 0)) |_| {} else |_| {
                    return false;
                }
            }
            return saw_base;
        },
        .arm64 => {
            if (trimmed.len < 4 or trimmed[0] != '[' or trimmed[trimmed.len - 1] != ']') return false;
            var it = std.mem.tokenizeAny(u8, trimmed[1 .. trimmed.len - 1], " ,\t#");
            var saw_base = false;
            while (it.next()) |tok| {
                if (classifyArchReg(tok, .arm64)) |rw| {
                    if (rw != .w64) return false;
                    saw_base = true;
                } else if (std.fmt.parseInt(i64, tok, 0)) |_| {} else |_| {
                    return false;
                }
            }
            return saw_base;
        },
        .riscv64 => {
            if (std.mem.indexOfScalar(u8, trimmed, '(')) |lp| {
                if (trimmed[trimmed.len - 1] != ')') return false;
                const off_s = std.mem.trim(u8, trimmed[0..lp], " \t");
                if (off_s.len > 0) {
                    _ = std.fmt.parseInt(i64, off_s, 0) catch return false;
                }
                const base = std.mem.trim(u8, trimmed[lp + 1 .. trimmed.len - 1], " \t");
                return classifyArchReg(base, .riscv64) == .w64;
            }
            return false;
        },
    }
}

fn parseNativeLowering(asm_text: []const u8, arch: NativeArch, expect_load: bool, ir_is_64bit: bool) ?ParsedLowering {
    const trimmed = std.mem.trim(u8, asm_text, " \t\r\n");
    const ws = std.mem.indexOfAny(u8, trimmed, " \t") orelse return null;
    const mnem = trimmed[0..ws];
    const rest = std.mem.trim(u8, trimmed[ws + 1 ..], " \t");

    var operands: [4][]const u8 = undefined;
    var op_count: usize = 0;
    var depth: usize = 0;
    var start: usize = 0;
    for (rest, 0..) |ch, idx| {
        if (ch == '[') depth += 1 else if (ch == ']' and depth > 0) depth -= 1 else if (ch == ',' and depth == 0) {
            if (op_count >= operands.len) return null;
            operands[op_count] = std.mem.trim(u8, rest[start..idx], " \t");
            op_count += 1;
            start = idx + 1;
        }
    }
    if (op_count >= operands.len) return null;
    operands[op_count] = std.mem.trim(u8, rest[start..], " \t");
    op_count += 1;
    if (op_count < 2) return null;

    if (expect_load) {
        const valid_mnem = switch (arch) {
            .x86_64 => std.mem.eql(u8, mnem, "mov"),
            .arm64 => std.mem.eql(u8, mnem, "ldr"),
            .riscv64 => std.mem.eql(u8, mnem, "lw") or std.mem.eql(u8, mnem, "ld"),
        };
        if (!valid_mnem or op_count != 2) return null;
        const dst_w = classifyArchReg(operands[0], arch) orelse return null;
        const native_64 = switch (arch) {
            .riscv64 => std.mem.eql(u8, mnem, "ld"),
            else => dst_w == .w64,
        };
        const mem_w: RegWidth = if (native_64) .w64 else .w32;
        if (!isValidMemoryOperand(operands[1], arch, mem_w)) return null;
        if (native_64 != ir_is_64bit) {}
        return .{ .bv_op = "load", .is_64bit = native_64 };
    }

    const native_bv_op: []const u8 = blk: {
        if (std.mem.eql(u8, mnem, "add") or std.mem.eql(u8, mnem, "addw")) break :blk "bvadd";
        if (std.mem.eql(u8, mnem, "sub") or std.mem.eql(u8, mnem, "subw")) break :blk "bvsub";
        if (std.mem.eql(u8, mnem, "mul") or std.mem.eql(u8, mnem, "mulw") or std.mem.eql(u8, mnem, "imul")) break :blk "bvmul";
        if (std.mem.eql(u8, mnem, "and")) break :blk "bvand";
        if (std.mem.eql(u8, mnem, "or") or std.mem.eql(u8, mnem, "orr")) break :blk "bvor";
        if (std.mem.eql(u8, mnem, "xor") or std.mem.eql(u8, mnem, "eor")) break :blk "bvxor";
        if (std.mem.eql(u8, mnem, "shl") or std.mem.eql(u8, mnem, "lsl") or std.mem.eql(u8, mnem, "sll") or std.mem.eql(u8, mnem, "sllw")) break :blk "bvshl";
        if (std.mem.eql(u8, mnem, "shr") or std.mem.eql(u8, mnem, "lsr") or std.mem.eql(u8, mnem, "srl") or std.mem.eql(u8, mnem, "srlw")) break :blk "bvlshr";
        if (std.mem.eql(u8, mnem, "sar") or std.mem.eql(u8, mnem, "asr") or std.mem.eql(u8, mnem, "sra") or std.mem.eql(u8, mnem, "sraw")) break :blk "bvashr";
        return null;
    };

    const expected_arity: usize = if (arch == .x86_64) 2 else 3;
    if (op_count != expected_arity) return null;

    const dst_w = classifyArchReg(operands[0], arch) orelse return null;
    for (operands[1..op_count], 0..) |op_str, op_i| {
        if (classifyArchReg(op_str, arch)) |rw| {
            if (rw != dst_w) return null;
        } else if (op_i + 1 == op_count - 1) {
            const imm_s = if (op_str.len > 0 and op_str[0] == '#') op_str[1..] else op_str;
            _ = std.fmt.parseInt(i64, imm_s, 0) catch return null;
        } else {
            return null;
        }
    }

    const native_is_64bit: bool = switch (arch) {
        .x86_64, .arm64 => dst_w == .w64,
        .riscv64 => !std.mem.endsWith(u8, mnem, "w"),
    };

    return .{ .bv_op = native_bv_op, .is_64bit = native_is_64bit };
}

pub fn verifyLoweringEquivalence(
    allocator: std.mem.Allocator,
    ir_op: ir.IrOpcode,
    native_opcode: []const u8,
    arch: NativeArch,
) !ProofResult {
    const is_64bit = switch (ir_op) {
        .i64_add, .i64_sub, .i64_mul, .i64_and, .i64_or, .i64_xor, .i64_shl, .i64_shr_u, .i64_shr_s, .i64_load => true,
        else => false,
    };

    const bv_op: ?[]const u8 = switch (ir_op) {
        .i32_add, .i64_add => "bvadd",
        .i32_sub, .i64_sub => "bvsub",
        .i32_mul, .i64_mul => "bvmul",
        .i32_and, .i64_and => "bvand",
        .i32_or, .i64_or => "bvor",
        .i32_xor, .i64_xor => "bvxor",
        .i32_shl, .i64_shl => "bvshl",
        .i32_shr_u, .i64_shr_u => "bvlshr",
        .i32_shr_s, .i64_shr_s => "bvashr",
        .i32_load, .i64_load => "load",
        else => null,
    };

    if (bv_op == null) return .inconclusive;

    const parsed = parseNativeLowering(
        native_opcode,
        arch,
        std.mem.eql(u8, bv_op.?, "load"),
        is_64bit,
    ) orelse return .refuted_by_internal;
    const native_bv_op = parsed.bv_op;
    const native_is_64bit = parsed.is_64bit;

    var smt_query = std.ArrayList(u8).empty;
    defer smt_query.deinit(allocator);
    var writer = BufferWriter{ .buf = &smt_query, .allocator = allocator };

    try writer.writeAll("; ZYGOS Lowering Rule Formal Equivalence Verification Query\n");
    try writer.writeAll("(set-logic QF_BV)\n\n");
    try writer.writeAll("(declare-const src1_64 (_ BitVec 64))\n");
    try writer.writeAll("(declare-const src2_64 (_ BitVec 64))\n");

    if (!is_64bit) {
        if (std.mem.eql(u8, bv_op.?, "load")) {
            try writer.writeAll("(define-fun ir_res_64 () (_ BitVec 64) (concat (_ bv0 32) ((_ extract 31 0) src1_64)))\n");
        } else {
            try writer.print("(define-fun ir_res_64 () (_ BitVec 64) (concat (_ bv0 32) ({s} ((_ extract 31 0) src1_64) ((_ extract 31 0) src2_64))))\n", .{bv_op.?});
        }
    } else {
        if (std.mem.eql(u8, bv_op.?, "load")) {
            try writer.writeAll("(define-fun ir_res_64 () (_ BitVec 64) src1_64)\n");
        } else {
            try writer.print("(define-fun ir_res_64 () (_ BitVec 64) ({s} src1_64 src2_64))\n", .{bv_op.?});
        }
    }

    if (!native_is_64bit) {
        if (std.mem.eql(u8, native_bv_op, "load")) {
            try writer.writeAll("(define-fun native_res_64 () (_ BitVec 64) (concat (_ bv0 32) ((_ extract 31 0) src1_64)))\n");
        } else {
            try writer.print("(define-fun native_res_64 () (_ BitVec 64) (concat (_ bv0 32) ({s} ((_ extract 31 0) src1_64) ((_ extract 31 0) src2_64))))\n", .{native_bv_op});
        }
    } else {
        if (std.mem.eql(u8, native_bv_op, "load")) {
            try writer.writeAll("(define-fun native_res_64 () (_ BitVec 64) src1_64)\n");
        } else {
            try writer.print("(define-fun native_res_64 () (_ BitVec 64) ({s} src1_64 src2_64))\n", .{native_bv_op});
        }
    }

    try writer.writeAll("(assert (not (= ir_res_64 native_res_64)))\n");
    try writer.writeAll("(check-sat)\n");

    const report = solveSmtDetailed(allocator, smt_query.items);
    return native.proofResultForSolverOutcome(report.outcome);
}

pub fn verifyTableBoundsInvariant(
    allocator: std.mem.Allocator,
    has_explicit_trap_on_oob: bool,
) !ProofResult {
    var smt_query = std.ArrayList(u8).empty;
    defer smt_query.deinit(allocator);
    var writer = BufferWriter{ .buf = &smt_query, .allocator = allocator };

    try writer.writeAll("; ZYGOS Table Bounds & Call Indirect Trapping Invariant Verification\n");
    try writer.writeAll("(set-logic QF_BV)\n\n");
    try writer.writeAll("(declare-const idx (_ BitVec 32))\n");
    try writer.writeAll("(declare-const bound (_ BitVec 32))\n");
    try writer.writeAll("; Non-empty table bound\n");
    try writer.writeAll("(assert (bvugt bound (_ bv0 32)))\n\n");

    try writer.writeAll("; Valid index condition\n");
    try writer.writeAll("(define-fun in_bounds () Bool (bvult idx bound))\n\n");

    if (has_explicit_trap_on_oob) {
        try writer.writeAll("; Trapping mechanism is ACTIVE on out-of-bounds access\n");
        try writer.writeAll("(define-fun trap_triggered () Bool (not in_bounds))\n\n");
    } else {
        try writer.writeAll("; Trapping mechanism is DISABLED / BYPASSED (vulnerable!)\n");
        try writer.writeAll("(define-fun trap_triggered () Bool false)\n\n");
    }

    try writer.writeAll("; Security Invariant: Out-of-bounds access (idx >= bound) MUST trigger trap\n");
    try writer.writeAll("; Search for counterexample: out-of-bounds without trap\n");
    try writer.writeAll("(assert (and (bvuge idx bound) (not trap_triggered)))\n");
    try writer.writeAll("(check-sat)\n");

    const report = solveSmtDetailed(allocator, smt_query.items);
    return native.proofResultForSolverOutcome(report.outcome);
}

fn pathIsExecutable(io: std.Io, path: []const u8) bool {
    const opts: std.Io.Dir.AccessOptions = if (comptime builtin.os.tag == .windows) .{} else .{ .execute = true };
    const res = if (std.fs.path.isAbsolute(path))
        std.Io.Dir.accessAbsolute(io, path, opts)
    else
        std.Io.Dir.cwd().access(io, path, opts);
    return if (res) |_| true else |_| false;
}

/// Resolves the Z3 CLI binary through validated locations only. The
/// ZYGOS_Z3_BIN override is honored when it names an existing executable
/// file; set to anything else, resolution fails instead of falling back
/// to a looser route. Without the override, only fixed absolute install
/// locations (and the bundled Windows tree) are probed. A bare program
/// name is never returned, so PATH cannot substitute a solver.
/// Bundled Windows CLI tree, relative to the executable's directory.
const bundled_exe_rel = "z3_win\\z3-4.13.0-x64-win\\bin\\z3.exe";

var anchored_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;

/// Resolves the Z3 CLI binary through validated locations only. The
/// ZYGOS_Z3_BIN override is honored when it names an existing executable
/// file; set to anything else, resolution fails instead of falling back
/// to a looser route. Without the override, only fixed absolute install
/// locations are probed (system, Homebrew, MacPorts, Nix, Conda), plus
/// per-user Nix/Conda locations under the home directory, and the
/// bundled Windows tree anchored at the executable's own directory. A
/// bare program name is never returned, so PATH cannot substitute a
/// solver. Pointers into the scratch buffer are valid until the next
/// call.
pub fn findZ3Executable() ?[]const u8 {
    const io = std.Options.debug_io;
    if (std.c.getenv("ZYGOS_Z3_BIN")) |env_ptr| {
        const p = std.mem.span(env_ptr);
        if (p.len == 0) return null;
        return if (pathIsExecutable(io, p)) p else null;
    }
    if (comptime builtin.os.tag == .windows) {
        var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir_len = std.process.executableDirPath(io, &dir_buf) catch return null;
        const path = std.fmt.bufPrint(&anchored_path_buf, "{s}\\{s}", .{ dir_buf[0..dir_len], bundled_exe_rel }) catch return null;
        return if (pathIsExecutable(io, path)) path else null;
    }
    const abs_paths = [_][]const u8{
        "/opt/homebrew/bin/z3",
        "/usr/local/bin/z3",
        "/usr/bin/z3",
        "/opt/local/bin/z3",
        "/nix/var/nix/profiles/default/bin/z3",
        "/opt/anaconda3/bin/z3",
        "/opt/miniconda3/bin/z3",
    };
    for (abs_paths) |path| {
        if (pathIsExecutable(io, path)) return path;
    }
    if (std.c.getenv("HOME")) |home_ptr| {
        const home = std.mem.span(home_ptr);
        if (home.len > 0) {
            const home_paths = [_][]const u8{ ".nix-profile/bin/z3", "miniconda3/bin/z3", "anaconda3/bin/z3" };
            for (home_paths) |rel| {
                const path = std.fmt.bufPrint(&anchored_path_buf, "{s}/{s}", .{ home, rel }) catch continue;
                if (pathIsExecutable(io, path)) return path;
            }
        }
    }
    return null;
}

/// Writes `script` to a fresh query file with an unpredictable name,
/// created exclusively with owner-only permissions where the platform
/// has them, and returns its path (caller frees and deletes). Replaces
/// the former predictable counter-based name in the working directory.
fn writeSolverQueryFile(allocator: std.mem.Allocator, script: []const u8) ?[]u8 {
    const io = std.Options.debug_io;
    const perms: std.Io.File.Permissions = if (comptime builtin.os.tag == .windows)
        .default_file
    else
        std.Io.File.Permissions.fromMode(0o600);
    var attempt: usize = 0;
    while (attempt < 8) : (attempt += 1) {
        var rand_bytes: [8]u8 = undefined;
        io.randomSecure(&rand_bytes) catch io.random(&rand_bytes);
        const rand_val = std.mem.readInt(u64, &rand_bytes, .little);
        const path = std.fmt.allocPrint(allocator, "zygos_smt_{x}.smt2", .{rand_val}) catch return null;
        const file = std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true, .permissions = perms }) catch |err| {
            allocator.free(path);
            if (err == error.PathAlreadyExists) continue;
            return null;
        };
        var write_buf: [1024]u8 = undefined;
        var fw = file.writer(io, &write_buf);
        fw.interface.writeAll(script) catch {
            file.close(io);
            std.Io.Dir.cwd().deleteFile(io, path) catch {};
            allocator.free(path);
            return null;
        };
        fw.interface.flush() catch {
            file.close(io);
            std.Io.Dir.cwd().deleteFile(io, path) catch {};
            allocator.free(path);
            return null;
        };
        file.close(io);
        return path;
    }
    return null;
}

/// Runs an already-resolved solver binary on `script` and returns its
/// raw stdout (caller owns it), or null when the process cannot run or
/// exits abnormally or non-zero.
fn runSolverRaw(allocator: std.mem.Allocator, exe: []const u8, script: []const u8) ?[]u8 {
    const tmp_path = writeSolverQueryFile(allocator, script) orelse return null;
    defer allocator.free(tmp_path);
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, tmp_path) catch {};

    var threaded_io = module_pkg.initProcessIo(allocator);
    defer threaded_io.deinit();

    const run_res = std.process.run(allocator, threaded_io.io(), .{
        .argv = &.{ exe, tmp_path },
    }) catch return null;
    defer allocator.free(run_res.stderr);

    if (!run_res.term.success()) {
        allocator.free(run_res.stdout);
        return null;
    }
    return run_res.stdout;
}

/// Runs the binary and classifies its response strictly; a process
/// failure is an execution failure, never a verdict.
fn runSolverOutcome(allocator: std.mem.Allocator, exe: []const u8, script: []const u8) SolverOutcome {
    const out = runSolverRaw(allocator, exe, script) orelse return .exec_failure;
    defer allocator.free(out);
    return native.classifySolverResponse(out);
}

/// A resolved CLI candidate is trusted only after it passes the nonce
/// identity probes: it must solve the satisfiable probe and report the
/// nonce-derived witness back, and refute the unsatisfiable probe. A
/// program that prints a fixed string, recognizes fixed probe text,
/// echoes its input, or answers garbage fails and is treated as no
/// solver at all.
fn solverCliTrusted(allocator: std.mem.Allocator, exe: []const u8) bool {
    const probes = native.buildIdentityProbes(native.freshNonce()) orelse return false;
    const sat_out = runSolverRaw(allocator, exe, probes.satScript()) orelse return false;
    defer allocator.free(sat_out);
    if (!native.verifySatProbeResponse(sat_out, probes.expected_witness)) return false;
    const unsat_out = runSolverRaw(allocator, exe, probes.unsatScript()) orelse return false;
    defer allocator.free(unsat_out);
    return switch (native.classifySolverResponse(unsat_out)) {
        .verdict => |v| v == .unsat,
        else => false,
    };
}

/// True when a solver can actually decide queries: the native library
/// passes the identity probes, or a validated CLI binary does.
pub fn isSolverAvailable(allocator: std.mem.Allocator) bool {
    if (native.libraryPassesIdentityProbes()) return true;
    const exe = findZ3Executable() orelse return false;
    return solverCliTrusted(allocator, exe);
}

/// CLI route on its own, with the outcome kept whole: resolves the
/// binary, requires the identity probes, then classifies the answer.
/// A candidate that fails the probes is reported unavailable.
pub fn solveSmtCliDetailed(allocator: std.mem.Allocator, smt_script: []const u8) SolverReport {
    const exe = findZ3Executable() orelse return .{};
    if (!solverCliTrusted(allocator, exe)) return .{ .outcome = .unavailable, .route = .cli_process };
    return .{ .outcome = runSolverOutcome(allocator, exe, smt_script), .route = .cli_process };
}

/// CLI route on its own: resolves the binary, requires the identity
/// handshake, then returns the verdict of `smt_script`.
pub fn solveSmtViaZ3CliProcess(allocator: std.mem.Allocator, smt_script: []const u8) !?SolverVerdict {
    const report = solveSmtCliDetailed(allocator, smt_script);
    return switch (report.outcome) {
        .verdict => |v| v,
        else => null,
    };
}

fn outcomeSeverity(outcome: SolverOutcome) u8 {
    return switch (outcome) {
        .verdict => 5,
        .error_output => 4,
        .exec_failure => 3,
        .unknown_answer => 2,
        .no_verdict => 1,
        .unavailable => 0,
    };
}

/// Asks the SMT solver about `smt_script` and reports the outcome with
/// its route: the in-memory library route (identity-probed) answers
/// first, then the validated CLI route. When neither route produces a
/// verdict, the more informative failure is reported, so a broken route
/// is never mistaken for a missing one.
pub fn solveSmtDetailed(allocator: std.mem.Allocator, smt_script: []const u8) SolverReport {
    if (smt_script.len == 0) return .{};
    var best: ?SolverReport = null;
    if (native.libraryPassesIdentityProbes()) {
        const outcome = native.evalSmtLib2Outcome(allocator, smt_script);
        if (std.meta.activeTag(outcome) == .verdict) return .{ .outcome = outcome, .route = .native_library };
        best = .{ .outcome = outcome, .route = .native_library };
    }
    const cli = solveSmtCliDetailed(allocator, smt_script);
    if (std.meta.activeTag(cli.outcome) == .verdict) return cli;
    if (best) |b| {
        return if (outcomeSeverity(cli.outcome) > outcomeSeverity(b.outcome)) cli else b;
    }
    return cli;
}

/// Asks the SMT solver for the verdict of `smt_script`: the in-memory
/// library route answers first, then the validated CLI route. Returns
/// null when no trustworthy verdict exists; a verdict is never derived
/// from substrings of solver output.
pub fn solveSmtViaZ3SolverProcess(allocator: std.mem.Allocator, smt_script: []const u8) !?SolverVerdict {
    const report = solveSmtDetailed(allocator, smt_script);
    return switch (report.outcome) {
        .verdict => |v| v,
        else => null,
    };
}
