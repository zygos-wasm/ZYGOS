const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const ir = @import("ir.zig");
const emit = @import("formal_verifier_z3_emit.zig");

pub const ControlFlowGraph = ir.ControlFlowGraph;

const internal = @import("formal_verifier_z3_internal.zig");
pub const InternalVerdict = internal.InternalVerdict;
pub const proveEquivalenceInternalFallback = internal.proveEquivalenceInternalFallback;
pub const verifyBceBoundInternalFallback = internal.verifyBceBoundInternalFallback;

extern "kernel32" fn LoadLibraryA(lpLibFileName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(hModule: ?*anyopaque, lpProcName: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
extern "kernel32" fn FreeLibrary(hLibModule: ?*anyopaque) callconv(.winapi) c_int;

extern "c" fn dlopen(filename: ?[*:0]const u8, flags: c_int) ?*anyopaque;
extern "c" fn dlsym(handle: ?*anyopaque, symbol: [*:0]const u8) ?*const anyopaque;
extern "c" fn dlclose(handle: *anyopaque) c_int;

pub const Z3Config = ?*anyopaque;
pub const Z3Context = ?*anyopaque;
pub const Z3Symbol = ?*anyopaque;
pub const Z3Ast = ?*anyopaque;
pub const Z3Sort = ?*anyopaque;
pub const Z3Solver = ?*anyopaque;

/// Verdict answered by an SMT solver for a `(check-sat)` query.
pub const SolverVerdict = enum { sat, unsat };

/// Parses a solver response as a verdict. The verdict is the response's
/// sole verdict line: a line whose trimmed content is exactly "sat" or
/// "unsat". An error line, a missing verdict, or more than one verdict
/// line makes the response unusable and yields null, so callers fail
/// closed instead of pattern-matching substrings of a response that may
/// echo the query text.
pub fn parseSolverVerdict(response: []const u8) ?SolverVerdict {
    var verdict: ?SolverVerdict = null;
    var lines = std.mem.splitScalar(u8, response, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "(error")) return null;
        if (std.mem.eql(u8, line, "sat") or std.mem.eql(u8, line, "unsat")) {
            if (verdict != null) return null;
            verdict = if (line[0] == 'u') .unsat else .sat;
        }
    }
    return verdict;
}

/// Outcome of a proof attempt, with the deciding party kept explicit so
/// a consumer never receives a bare boolean whose origin is lost.
/// Refutation, indecision, and solver failure are distinct outcomes.
pub const ProofResult = enum {
    /// The SMT solver answered UNSAT to the counterexample query.
    proved_by_solver,
    /// The internal fallback prover proved it; no solver verdict took part.
    proved_by_internal,
    /// The SMT solver answered SAT to the counterexample query.
    refuted_by_solver,
    /// The internal fallback refuted the claim: a concrete counterexample
    /// or a structural mismatch decided it without any solver.
    refuted_by_internal,
    /// A solver route answered without a verdict ("unknown", a timeout
    /// shape, or content carrying no verdict): the claim is undecided.
    inconclusive,
    /// A solver route failed to execute: non-zero exit, an SMT error
    /// line, or a broken response channel.
    solver_error,
    /// No solver answered and the internal prover could not decide.
    solver_unavailable,

    /// True when either party proved the claim. This deliberately erases
    /// provenance; call sites that gate on a solver verdict must compare
    /// against `.proved_by_solver` directly, never through this helper.
    pub fn provedByAnyParty(self: ProofResult) bool {
        return self == .proved_by_solver or self == .proved_by_internal;
    }
};

/// Outcome of one solver query, with the failure shapes kept apart:
/// a verdict, an explicit non-verdict answer, output without any
/// verdict, error output, an execution failure, or no reachable route.
pub const SolverOutcome = union(enum) {
    verdict: SolverVerdict,
    unknown_answer,
    no_verdict,
    error_output,
    exec_failure,
    unavailable,
};

/// Route that produced a solver outcome.
pub const SolverRoute = enum { native_library, cli_process };

/// One solver query's outcome plus the route that produced it; a null
/// route means no route was ever reached.
pub const SolverReport = struct {
    outcome: SolverOutcome = .unavailable,
    route: ?SolverRoute = null,
};

/// Whether an opt-in verified optimization actually ran its proofs:
/// never requested, verified, or requested but skipped because the
/// solver was unreachable or the shape unsupported. Skips are reported,
/// never silent.
pub const VerificationState = enum {
    not_requested,
    verified,
    unverified_unavailable,
    unverified_unsupported,
};

/// Map a solver outcome onto the public proof taxonomy. An unavailable
/// outcome maps to `.solver_unavailable`; callers that own an internal
/// fallback intercept that outcome before mapping.
pub fn proofResultForSolverOutcome(outcome: SolverOutcome) ProofResult {
    return switch (outcome) {
        .verdict => |v| if (v == .unsat) .proved_by_solver else .refuted_by_solver,
        .unknown_answer, .no_verdict => .inconclusive,
        .error_output, .exec_failure => .solver_error,
        .unavailable => .solver_unavailable,
    };
}

pub const Z3NativeApi = struct {
    handle: ?*anyopaque = null,

    Z3_mk_config: *const fn () callconv(.c) Z3Config,
    Z3_del_config: *const fn (Z3Config) callconv(.c) void,
    Z3_mk_context: *const fn (Z3Config) callconv(.c) Z3Context,
    Z3_del_context: *const fn (Z3Context) callconv(.c) void,
    Z3_mk_solver: *const fn (Z3Context) callconv(.c) Z3Solver,
    Z3_solver_inc_ref: *const fn (Z3Context, Z3Solver) callconv(.c) void,
    Z3_solver_dec_ref: *const fn (Z3Context, Z3Solver) callconv(.c) void,
    Z3_mk_bv_sort: *const fn (Z3Context, c_uint) callconv(.c) Z3Sort,
    Z3_mk_string_symbol: *const fn (Z3Context, [*:0]const u8) callconv(.c) Z3Symbol,
    Z3_mk_const: *const fn (Z3Context, Z3Symbol, Z3Sort) callconv(.c) Z3Ast,
    Z3_mk_unsigned_int64: *const fn (Z3Context, u64, Z3Sort) callconv(.c) Z3Ast,
    Z3_mk_bvadd: *const fn (Z3Context, Z3Ast, Z3Ast) callconv(.c) Z3Ast,
    Z3_mk_bvsub: *const fn (Z3Context, Z3Ast, Z3Ast) callconv(.c) Z3Ast,
    Z3_mk_bvmul: *const fn (Z3Context, Z3Ast, Z3Ast) callconv(.c) Z3Ast,
    Z3_mk_bvand: *const fn (Z3Context, Z3Ast, Z3Ast) callconv(.c) Z3Ast,
    Z3_mk_bvor: *const fn (Z3Context, Z3Ast, Z3Ast) callconv(.c) Z3Ast,
    Z3_mk_bvxor: *const fn (Z3Context, Z3Ast, Z3Ast) callconv(.c) Z3Ast,
    Z3_mk_bvshl: *const fn (Z3Context, Z3Ast, Z3Ast) callconv(.c) Z3Ast,
    Z3_mk_bvlshr: *const fn (Z3Context, Z3Ast, Z3Ast) callconv(.c) Z3Ast,
    Z3_mk_bvashr: *const fn (Z3Context, Z3Ast, Z3Ast) callconv(.c) Z3Ast,
    Z3_mk_eq: *const fn (Z3Context, Z3Ast, Z3Ast) callconv(.c) Z3Ast,
    Z3_mk_not: *const fn (Z3Context, Z3Ast) callconv(.c) Z3Ast,
    Z3_mk_and: *const fn (Z3Context, c_uint, [*]const Z3Ast) callconv(.c) Z3Ast,
    Z3_solver_assert: *const fn (Z3Context, Z3Solver, Z3Ast) callconv(.c) void,
    Z3_solver_check: *const fn (Z3Context, Z3Solver) callconv(.c) c_int,
    Z3_eval_smtlib2_string: *const fn (Z3Context, [*:0]const u8) callconv(.c) ?[*:0]const u8,

    fn lookupSym(h: *anyopaque, name: [*:0]const u8) ?*const anyopaque {
        if (comptime builtin.os.tag == .windows) {
            return GetProcAddress(h, name);
        } else {
            return dlsym(h, name);
        }
    }

    fn closeLibHandle(h: *anyopaque) void {
        if (comptime builtin.os.tag == .windows) {
            _ = FreeLibrary(h);
        } else {
            _ = dlclose(h);
        }
    }

    fn lookupTyped(comptime T: type, h: *anyopaque, name: [*:0]const u8) ?T {
        const sym = lookupSym(h, name) orelse return null;
        return @ptrCast(@alignCast(sym));
    }

    fn populateApi(h: *anyopaque) ?Z3NativeApi {
        return .{
            .handle = h,
            .Z3_mk_config = lookupTyped(@FieldType(Z3NativeApi, "Z3_mk_config"), h, "Z3_mk_config") orelse return null,
            .Z3_del_config = lookupTyped(@FieldType(Z3NativeApi, "Z3_del_config"), h, "Z3_del_config") orelse return null,
            .Z3_mk_context = lookupTyped(@FieldType(Z3NativeApi, "Z3_mk_context"), h, "Z3_mk_context") orelse return null,
            .Z3_del_context = lookupTyped(@FieldType(Z3NativeApi, "Z3_del_context"), h, "Z3_del_context") orelse return null,
            .Z3_mk_solver = lookupTyped(@FieldType(Z3NativeApi, "Z3_mk_solver"), h, "Z3_mk_solver") orelse return null,
            .Z3_solver_inc_ref = lookupTyped(@FieldType(Z3NativeApi, "Z3_solver_inc_ref"), h, "Z3_solver_inc_ref") orelse return null,
            .Z3_solver_dec_ref = lookupTyped(@FieldType(Z3NativeApi, "Z3_solver_dec_ref"), h, "Z3_solver_dec_ref") orelse return null,
            .Z3_mk_bv_sort = lookupTyped(@FieldType(Z3NativeApi, "Z3_mk_bv_sort"), h, "Z3_mk_bv_sort") orelse return null,
            .Z3_mk_string_symbol = lookupTyped(@FieldType(Z3NativeApi, "Z3_mk_string_symbol"), h, "Z3_mk_string_symbol") orelse return null,
            .Z3_mk_const = lookupTyped(@FieldType(Z3NativeApi, "Z3_mk_const"), h, "Z3_mk_const") orelse return null,
            .Z3_mk_unsigned_int64 = lookupTyped(@FieldType(Z3NativeApi, "Z3_mk_unsigned_int64"), h, "Z3_mk_unsigned_int64") orelse return null,
            .Z3_mk_bvadd = lookupTyped(@FieldType(Z3NativeApi, "Z3_mk_bvadd"), h, "Z3_mk_bvadd") orelse return null,
            .Z3_mk_bvsub = lookupTyped(@FieldType(Z3NativeApi, "Z3_mk_bvsub"), h, "Z3_mk_bvsub") orelse return null,
            .Z3_mk_bvmul = lookupTyped(@FieldType(Z3NativeApi, "Z3_mk_bvmul"), h, "Z3_mk_bvmul") orelse return null,
            .Z3_mk_bvand = lookupTyped(@FieldType(Z3NativeApi, "Z3_mk_bvand"), h, "Z3_mk_bvand") orelse return null,
            .Z3_mk_bvor = lookupTyped(@FieldType(Z3NativeApi, "Z3_mk_bvor"), h, "Z3_mk_bvor") orelse return null,
            .Z3_mk_bvxor = lookupTyped(@FieldType(Z3NativeApi, "Z3_mk_bvxor"), h, "Z3_mk_bvxor") orelse return null,
            .Z3_mk_bvshl = lookupTyped(@FieldType(Z3NativeApi, "Z3_mk_bvshl"), h, "Z3_mk_bvshl") orelse return null,
            .Z3_mk_bvlshr = lookupTyped(@FieldType(Z3NativeApi, "Z3_mk_bvlshr"), h, "Z3_mk_bvlshr") orelse return null,
            .Z3_mk_bvashr = lookupTyped(@FieldType(Z3NativeApi, "Z3_mk_bvashr"), h, "Z3_mk_bvashr") orelse return null,
            .Z3_mk_eq = lookupTyped(@FieldType(Z3NativeApi, "Z3_mk_eq"), h, "Z3_mk_eq") orelse return null,
            .Z3_mk_not = lookupTyped(@FieldType(Z3NativeApi, "Z3_mk_not"), h, "Z3_mk_not") orelse return null,
            .Z3_mk_and = lookupTyped(@FieldType(Z3NativeApi, "Z3_mk_and"), h, "Z3_mk_and") orelse return null,
            .Z3_solver_assert = lookupTyped(@FieldType(Z3NativeApi, "Z3_solver_assert"), h, "Z3_solver_assert") orelse return null,
            .Z3_solver_check = lookupTyped(@FieldType(Z3NativeApi, "Z3_solver_check"), h, "Z3_solver_check") orelse return null,
            .Z3_eval_smtlib2_string = lookupTyped(@FieldType(Z3NativeApi, "Z3_eval_smtlib2_string"), h, "Z3_eval_smtlib2_string") orelse return null,
        };
    }

    pub fn load() ?Z3NativeApi {
        if (comptime build_options.has_static_z3) {
            const S = struct {
                extern "c" fn Z3_mk_config() Z3Config;
                extern "c" fn Z3_del_config(Z3Config) void;
                extern "c" fn Z3_mk_context(Z3Config) Z3Context;
                extern "c" fn Z3_del_context(Z3Context) void;
                extern "c" fn Z3_mk_solver(Z3Context) Z3Solver;
                extern "c" fn Z3_solver_inc_ref(Z3Context, Z3Solver) void;
                extern "c" fn Z3_solver_dec_ref(Z3Context, Z3Solver) void;
                extern "c" fn Z3_mk_bv_sort(Z3Context, c_uint) Z3Sort;
                extern "c" fn Z3_mk_string_symbol(Z3Context, [*:0]const u8) Z3Symbol;
                extern "c" fn Z3_mk_const(Z3Context, Z3Symbol, Z3Sort) Z3Ast;
                extern "c" fn Z3_mk_unsigned_int64(Z3Context, u64, Z3Sort) Z3Ast;
                extern "c" fn Z3_mk_bvadd(Z3Context, Z3Ast, Z3Ast) Z3Ast;
                extern "c" fn Z3_mk_bvsub(Z3Context, Z3Ast, Z3Ast) Z3Ast;
                extern "c" fn Z3_mk_bvmul(Z3Context, Z3Ast, Z3Ast) Z3Ast;
                extern "c" fn Z3_mk_bvand(Z3Context, Z3Ast, Z3Ast) Z3Ast;
                extern "c" fn Z3_mk_bvor(Z3Context, Z3Ast, Z3Ast) Z3Ast;
                extern "c" fn Z3_mk_bvxor(Z3Context, Z3Ast, Z3Ast) Z3Ast;
                extern "c" fn Z3_mk_bvshl(Z3Context, Z3Ast, Z3Ast) Z3Ast;
                extern "c" fn Z3_mk_bvlshr(Z3Context, Z3Ast, Z3Ast) Z3Ast;
                extern "c" fn Z3_mk_bvashr(Z3Context, Z3Ast, Z3Ast) Z3Ast;
                extern "c" fn Z3_mk_eq(Z3Context, Z3Ast, Z3Ast) Z3Ast;
                extern "c" fn Z3_mk_not(Z3Context, Z3Ast) Z3Ast;
                extern "c" fn Z3_mk_and(Z3Context, c_uint, [*]const Z3Ast) Z3Ast;
                extern "c" fn Z3_solver_assert(Z3Context, Z3Solver, Z3Ast) void;
                extern "c" fn Z3_solver_check(Z3Context, Z3Solver) c_int;
                extern "c" fn Z3_eval_smtlib2_string(Z3Context, [*:0]const u8) ?[*:0]const u8;
            };
            return .{
                .handle = null,
                .Z3_mk_config = &S.Z3_mk_config,
                .Z3_del_config = &S.Z3_del_config,
                .Z3_mk_context = &S.Z3_mk_context,
                .Z3_del_context = &S.Z3_del_context,
                .Z3_mk_solver = &S.Z3_mk_solver,
                .Z3_solver_inc_ref = &S.Z3_solver_inc_ref,
                .Z3_solver_dec_ref = &S.Z3_solver_dec_ref,
                .Z3_mk_bv_sort = &S.Z3_mk_bv_sort,
                .Z3_mk_string_symbol = &S.Z3_mk_string_symbol,
                .Z3_mk_const = &S.Z3_mk_const,
                .Z3_mk_unsigned_int64 = &S.Z3_mk_unsigned_int64,
                .Z3_mk_bvadd = &S.Z3_mk_bvadd,
                .Z3_mk_bvsub = &S.Z3_mk_bvsub,
                .Z3_mk_bvmul = &S.Z3_mk_bvmul,
                .Z3_mk_bvand = &S.Z3_mk_bvand,
                .Z3_mk_bvor = &S.Z3_mk_bvor,
                .Z3_mk_bvxor = &S.Z3_mk_bvxor,
                .Z3_mk_bvshl = &S.Z3_mk_bvshl,
                .Z3_mk_bvlshr = &S.Z3_mk_bvlshr,
                .Z3_mk_bvashr = &S.Z3_mk_bvashr,
                .Z3_mk_eq = &S.Z3_mk_eq,
                .Z3_mk_not = &S.Z3_mk_not,
                .Z3_mk_and = &S.Z3_mk_and,
                .Z3_solver_assert = &S.Z3_solver_assert,
                .Z3_solver_check = &S.Z3_solver_check,
                .Z3_eval_smtlib2_string = &S.Z3_eval_smtlib2_string,
            };
        }
        const h: *anyopaque = blk: {
            if (comptime builtin.os.tag == .windows) {
                // The bundled tree is anchored at the executable's own
                // directory, never at the process working directory: a
                // bare relative load would let any directory the process
                // happens to start in substitute a different library.
                if (loadBundledLibrary()) |ptr| break :blk ptr;
                return null;
            }
            if (loadHomeLibrary()) |ptr| break :blk ptr;
            for (libraryCandidates(builtin.os.tag)) |candidate| {
                if (dlopen(candidate, 1)) |ptr| break :blk ptr;
            }
            return null;
        };

        return populateApi(h) orelse {
            closeLibHandle(h);
            return null;
        };
    }

    /// Bundled Windows tree, relative to the executable's directory.
    /// The version is pinned by the directory name.
    pub const bundled_library_rel = "z3_win\\z3-4.13.0-x64-win\\bin\\libz3.dll";

    /// Loads the bundled Windows library anchored at the executable's
    /// own directory. Returns null when the anchor or the library is
    /// missing; there is deliberately no working-directory fallback.
    fn loadBundledLibrary() ?*anyopaque {
        const io = std.Options.debug_io;
        var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const dir_len = std.process.executableDirPath(io, &dir_buf) catch return null;
        var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "{s}\\{s}", .{ dir_buf[0..dir_len], bundled_library_rel }, 0) catch return null;
        return LoadLibraryA(path.ptr);
    }

    /// Probes per-user fixed install locations (Nix profile, Conda)
    /// under the home directory. POSIX only; every candidate is built
    /// as an absolute path and handed straight to the loader.
    fn loadHomeLibrary() ?*anyopaque {
        if (comptime builtin.os.tag == .windows) return null;
        const home = std.c.getenv("HOME") orelse return null;
        const home_slice = std.mem.span(home);
        if (home_slice.len == 0) return null;
        const lib_name = if (comptime builtin.os.tag == .macos) "libz3.dylib" else "libz3.so";
        const bases = [_][]const u8{ ".nix-profile/lib", "miniconda3/lib", "anaconda3/lib" };
        for (bases) |base| {
            var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/{s}/{s}", .{ home_slice, base, lib_name }, 0) catch continue;
            if (dlopen(path.ptr, 1)) |ptr| return ptr;
        }
        return null;
    }

    /// Returns dynamic library candidates for libz3 on the target OS.
    /// Only fixed locations are probed: bare library names are never
    /// handed to the loader, so the loader search path (PATH,
    /// LD_LIBRARY_PATH, working directory) cannot substitute a different
    /// build for the system one. The one relative entry is the bundled
    /// Windows tree, which `load` anchors at the executable's directory.
    pub fn libraryCandidates(os_tag: std.Target.Os.Tag) []const [*:0]const u8 {
        return switch (os_tag) {
            .windows => &.{
                bundled_library_rel,
            },
            .macos => &.{
                "/opt/homebrew/lib/libz3.dylib",
                "/usr/local/lib/libz3.dylib",
                "/opt/local/lib/libz3.dylib",
                "/opt/anaconda3/lib/libz3.dylib",
                "/opt/miniconda3/lib/libz3.dylib",
            },
            else => &.{
                "/usr/lib/x86_64-linux-gnu/libz3.so.4",
                "/lib/x86_64-linux-gnu/libz3.so.4",
                "/usr/lib/aarch64-linux-gnu/libz3.so.4",
                "/usr/local/lib/libz3.so.4",
                "/usr/local/lib/libz3.so",
                "/usr/lib/libz3.so.4",
                "/usr/lib64/libz3.so.4",
                "/usr/lib64/libz3.so",
                "/usr/lib/libz3.so",
                "/opt/anaconda3/lib/libz3.so",
                "/opt/miniconda3/lib/libz3.so",
            },
        };
    }

    pub fn deinit(self: *Z3NativeApi) void {
        if (self.handle) |h| {
            if (comptime builtin.os.tag == .windows) {
                _ = FreeLibrary(h);
            } else {
                _ = dlclose(h);
            }
            self.handle = null;
        }
    }
};

/// Evaluates single-block 32-bit pure vreg equivalence directly via the native Z3 C API,
/// comparing every modified virtual register instead of only the last written destination.
pub fn proveViaZ3Native(cfg1: *const ControlFlowGraph, cfg2: *const ControlFlowGraph) ?bool {
    if (cfg1.blocks.items.len != 1 or cfg2.blocks.items.len != 1) return null;

    var api = Z3NativeApi.load() orelse return null;
    defer api.deinit();
    // Loading the library is not enough: the route is trusted only
    // after it passes the nonce identity probes below.
    if (!apiPassesIdentityProbes(&api)) return null;

    const cfg = api.Z3_mk_config();
    defer api.Z3_del_config(cfg);
    const ctx = api.Z3_mk_context(cfg);
    defer api.Z3_del_context(ctx);

    const solver = api.Z3_mk_solver(ctx);
    api.Z3_solver_inc_ref(ctx, solver);
    defer api.Z3_solver_dec_ref(ctx, solver);

    const sort32 = api.Z3_mk_bv_sort(ctx, 32);

    var vregs1: [64]Z3Ast = undefined;
    var vregs2: [64]Z3Ast = undefined;

    for (0..64) |idx| {
        var sym_buf1: [32]u8 = undefined;
        const sym_name1 = std.mem.printSentinel(&sym_buf1, "vreg_b_{d}", .{idx}, 0) catch "vreg_b";
        const sym1 = api.Z3_mk_string_symbol(ctx, sym_name1.ptr);
        vregs1[idx] = api.Z3_mk_const(ctx, sym1, sort32);

        var sym_buf2: [32]u8 = undefined;
        const sym_name2 = std.mem.printSentinel(&sym_buf2, "vreg_a_{d}", .{idx}, 0) catch "vreg_a";
        const sym2 = api.Z3_mk_string_symbol(ctx, sym_name2.ptr);
        vregs2[idx] = api.Z3_mk_const(ctx, sym2, sort32);

        const in_eq = api.Z3_mk_eq(ctx, vregs1[idx], vregs2[idx]);
        api.Z3_solver_assert(ctx, solver, in_eq);
    }

    const mask1 = buildBvAst(&api, ctx, sort32, cfg1, &vregs1) orelse return null;
    const mask2 = buildBvAst(&api, ctx, sort32, cfg2, &vregs2) orelse return null;
    const written_mask = mask1 | mask2;
    if (written_mask == 0) return true;

    var eqs: [64]Z3Ast = undefined;
    var eq_count: c_uint = 0;
    for (0..64) |idx| {
        if ((written_mask & (@as(u64, 1) << @intCast(idx))) != 0) {
            eqs[eq_count] = api.Z3_mk_eq(ctx, vregs1[idx], vregs2[idx]);
            eq_count += 1;
        }
    }

    const all_eq = if (eq_count == 1) eqs[0] else api.Z3_mk_and(ctx, eq_count, &eqs);
    const not_eq = api.Z3_mk_not(ctx, all_eq);
    api.Z3_solver_assert(ctx, solver, not_eq);

    const check_res = api.Z3_solver_check(ctx, solver);
    if (check_res == -1) return true;
    if (check_res == 1) return false;
    return null;
}

fn resolveOperandNativeAst(api: *const Z3NativeApi, ctx: Z3Context, sort32: Z3Sort, op: ir.IrOperand, vregs: *const [64]Z3Ast) ?Z3Ast {
    return switch (op) {
        .vreg => |vr| if (vr < 64) vregs[vr] else null,
        .imm_i32 => |val| api.Z3_mk_unsigned_int64(ctx, @as(u32, @bitCast(val)), sort32),
        else => null,
    };
}

fn buildBvAst(api: *const Z3NativeApi, ctx: Z3Context, sort32: Z3Sort, cfg: *const ControlFlowGraph, vregs: *[64]Z3Ast) ?u64 {
    if (cfg.blocks.items.len != 1) return null;
    var written_mask: u64 = 0;

    for (cfg.blocks.items[0].instructions.items) |instr| {
        if (instr.op == .nop or instr.op == .drop) continue;
        if (emit.is64BitIrOp(instr.op)) return null;

        const s1: Z3Ast = resolveOperandNativeAst(api, ctx, sort32, instr.src1, vregs) orelse return null;
        const res: Z3Ast = switch (instr.op) {
            .i32_add => api.Z3_mk_bvadd(ctx, s1, resolveOperandNativeAst(api, ctx, sort32, instr.src2, vregs) orelse return null),
            .i32_sub => api.Z3_mk_bvsub(ctx, s1, resolveOperandNativeAst(api, ctx, sort32, instr.src2, vregs) orelse return null),
            .i32_mul => api.Z3_mk_bvmul(ctx, s1, resolveOperandNativeAst(api, ctx, sort32, instr.src2, vregs) orelse return null),
            .i32_and => api.Z3_mk_bvand(ctx, s1, resolveOperandNativeAst(api, ctx, sort32, instr.src2, vregs) orelse return null),
            .i32_or => api.Z3_mk_bvor(ctx, s1, resolveOperandNativeAst(api, ctx, sort32, instr.src2, vregs) orelse return null),
            .i32_xor => api.Z3_mk_bvxor(ctx, s1, resolveOperandNativeAst(api, ctx, sort32, instr.src2, vregs) orelse return null),
            .i32_shl => api.Z3_mk_bvshl(ctx, s1, resolveOperandNativeAst(api, ctx, sort32, instr.src2, vregs) orelse return null),
            .i32_shr_u => api.Z3_mk_bvlshr(ctx, s1, resolveOperandNativeAst(api, ctx, sort32, instr.src2, vregs) orelse return null),
            .i32_shr_s => api.Z3_mk_bvashr(ctx, s1, resolveOperandNativeAst(api, ctx, sort32, instr.src2, vregs) orelse return null),
            .mov, .const_i32 => s1,
            else => return null,
        };

        switch (instr.dst) {
            .vreg => |vr| {
                if (vr >= 64) return null;
                vregs[vr] = res;
                written_mask |= @as(u64, 1) << @intCast(vr);
            },
            else => return null,
        }
    }
    return written_mask;
}

pub fn evalSmtLib2InMemory(allocator: std.mem.Allocator, smt_script: []const u8) ?SolverVerdict {
    var api = Z3NativeApi.load() orelse return null;
    defer api.deinit();

    const script_z = allocator.allocSentinel(u8, smt_script.len, 0) catch return null;
    defer allocator.free(script_z);
    @memcpy(script_z, smt_script);

    const cfg = api.Z3_mk_config();
    defer api.Z3_del_config(cfg);
    const ctx = api.Z3_mk_context(cfg);
    defer api.Z3_del_context(ctx);

    const res_ptr = api.Z3_eval_smtlib2_string(ctx, script_z.ptr) orelse return null;
    return parseSolverVerdict(std.mem.span(res_ptr));
}


/// Strictly classifies a solver response for the route machinery: the
/// response must consist of exactly one verdict line and nothing else
/// (blank lines aside). An "(error" line anywhere is error output; a
/// lone "unknown" line is an explicit non-verdict answer; anything else
/// (extra content, a missing verdict, two verdicts) is no verdict.
/// This is deliberately stricter than `parseSolverVerdict`, the lenient
/// primitive kept for direct script evaluation, whose responses may
/// legitimately carry model output after the verdict.
pub fn classifySolverResponse(response: []const u8) SolverOutcome {
    var verdict: ?SolverVerdict = null;
    var saw_unknown = false;
    var lines = std.mem.splitScalar(u8, response, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "(error")) return .error_output;
        if (std.mem.eql(u8, line, "sat") or std.mem.eql(u8, line, "unsat")) {
            if (verdict != null) return .no_verdict;
            verdict = if (line[0] == 's') .sat else .unsat;
        } else if (std.mem.eql(u8, line, "unknown")) {
            saw_unknown = true;
        } else {
            return .no_verdict;
        }
    }
    if (verdict) |v| return if (saw_unknown) .no_verdict else .{ .verdict = v };
    return if (saw_unknown) .unknown_answer else .no_verdict;
}

/// Fresh per-invocation nonce for the identity probes.
pub fn freshNonce() u64 {
    const io = std.Options.debug_io;
    var bytes: [8]u8 = undefined;
    io.randomSecure(&bytes) catch io.random(&bytes);
    return std.mem.readInt(u64, &bytes, .little);
}

/// A pair of identity probes derived from one nonce. The satisfiable
/// probe's only model is the nonce-derived witness, so a route passes
/// only by actually solving it and reporting that exact witness back;
/// the unsatisfiable probe is a nonce-derived contradiction. A program
/// that merely recognizes fixed probe text cannot pass either probe.
pub const IdentityProbeSet = struct {
    sat_script: [512:0]u8 = undefined,
    unsat_script: [512:0]u8 = undefined,
    expected_witness: u32 = 0,

    pub fn satScriptZ(self: *const IdentityProbeSet) [*:0]const u8 {
        return &self.sat_script;
    }
    pub fn unsatScriptZ(self: *const IdentityProbeSet) [*:0]const u8 {
        return &self.unsat_script;
    }
    pub fn satScript(self: *const IdentityProbeSet) []const u8 {
        return std.mem.sliceTo(&self.sat_script, 0);
    }
    pub fn unsatScript(self: *const IdentityProbeSet) []const u8 {
        return std.mem.sliceTo(&self.unsat_script, 0);
    }
};

pub fn buildIdentityProbes(nonce: u64) ?IdentityProbeSet {
    var set = IdentityProbeSet{};
    const a: u32 = @truncate(nonce);
    const b: u32 = @truncate(nonce >> 32);
    const sum = a +% b;
    set.expected_witness = a;
    _ = std.fmt.bufPrintSentinel(&set.sat_script, "(set-logic QF_BV)\n(declare-const probe_x (_ BitVec 32))\n(assert (= (bvadd probe_x (_ bv{d} 32)) (_ bv{d} 32)))\n(check-sat)\n(get-value (probe_x))\n", .{ b, sum }, 0) catch return null;
    _ = std.fmt.bufPrintSentinel(&set.unsat_script, "(set-logic QF_BV)\n(declare-const probe_y (_ BitVec 32))\n(assert (= probe_y (_ bv{d} 32)))\n(assert (= (bvadd probe_y (_ bv{d} 32)) (_ bv{d} 32)))\n(check-sat)\n", .{ a, b, sum +% 1 }, 0) catch return null;
    return set;
}

/// Checks a satisfiable-probe response: exactly one "sat" line and a
/// `(get-value ...)` line whose reported value for probe_x equals the
/// nonce-derived witness, in hex (#x...) or decimal ((_ bvN 32)) form.
/// Any other content fails the check.
pub fn verifySatProbeResponse(response: []const u8, expected_witness: u32) bool {
    var saw_sat = false;
    var witness: ?u32 = null;
    var lines = std.mem.splitScalar(u8, response, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (std.mem.eql(u8, line, "sat")) {
            if (saw_sat) return false;
            saw_sat = true;
            continue;
        }
        if (std.mem.startsWith(u8, line, "(error")) return false;
        if (!std.mem.startsWith(u8, line, "((")) return false;
        if (witness != null) return false;
        witness = parseProbeWitness(line) orelse return false;
    }
    return saw_sat and witness != null and witness.? == expected_witness;
}

fn parseProbeWitness(line: []const u8) ?u32 {
    const name_idx = std.mem.indexOf(u8, line, "probe_x") orelse return null;
    const rest = line[name_idx + "probe_x".len ..];
    if (std.mem.indexOf(u8, rest, "#x")) |hex_idx| {
        const digits = leadingDigits(rest[hex_idx + 2 ..], true);
        if (digits.len == 0) return null;
        return std.fmt.parseInt(u32, digits, 16) catch null;
    }
    if (std.mem.indexOf(u8, rest, "(_ bv")) |bv_idx| {
        const digits = leadingDigits(rest[bv_idx + "(_ bv".len ..], false);
        if (digits.len == 0) return null;
        return std.fmt.parseInt(u32, digits, 10) catch null;
    }
    return null;
}

fn leadingDigits(text: []const u8, hex: bool) []const u8 {
    var end: usize = 0;
    while (end < text.len) : (end += 1) {
        const c = text[end];
        const ok = if (hex)
            (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F')
        else
            c >= '0' and c <= '9';
        if (!ok) break;
    }
    return text[0..end];
}

fn evalProbeScript(api: *Z3NativeApi, script: [*:0]const u8, out: []u8) ?[]const u8 {
    const cfg = api.Z3_mk_config();
    defer api.Z3_del_config(cfg);
    const ctx = api.Z3_mk_context(cfg);
    defer api.Z3_del_context(ctx);
    const res_ptr = api.Z3_eval_smtlib2_string(ctx, script) orelse return null;
    const response = std.mem.span(res_ptr);
    if (response.len > out.len) return null;
    @memcpy(out[0..response.len], response);
    return out[0..response.len];
}

/// Runs both identity probes against an already-loaded library handle.
pub fn apiPassesIdentityProbes(api: *Z3NativeApi) bool {
    const probes = buildIdentityProbes(freshNonce()) orelse return false;
    var sat_buf: [1024]u8 = undefined;
    const sat_response = evalProbeScript(api, probes.satScriptZ(), &sat_buf) orelse return false;
    if (!verifySatProbeResponse(sat_response, probes.expected_witness)) return false;
    var unsat_buf: [256]u8 = undefined;
    const unsat_response = evalProbeScript(api, probes.unsatScriptZ(), &unsat_buf) orelse return false;
    return switch (classifySolverResponse(unsat_response)) {
        .verdict => |v| v == .unsat,
        else => false,
    };
}

/// Loads the library route and requires it to pass the identity
/// probes; a library that merely loads is not yet a trusted solver.
pub fn libraryPassesIdentityProbes() bool {
    var api = Z3NativeApi.load() orelse return false;
    defer api.deinit();
    return apiPassesIdentityProbes(&api);
}

/// Evaluates a script through the library route and classifies the
/// response strictly, keeping the failure shape instead of collapsing
/// it to a bare absence of verdict.
pub fn evalSmtLib2Outcome(allocator: std.mem.Allocator, smt_script: []const u8) SolverOutcome {
    var api = Z3NativeApi.load() orelse return .unavailable;
    defer api.deinit();

    const script_z = allocator.allocSentinel(u8, smt_script.len, 0) catch return .exec_failure;
    defer allocator.free(script_z);
    @memcpy(script_z, smt_script);

    const cfg = api.Z3_mk_config();
    defer api.Z3_del_config(cfg);
    const ctx = api.Z3_mk_context(cfg);
    defer api.Z3_del_context(ctx);

    const res_ptr = api.Z3_eval_smtlib2_string(ctx, script_z.ptr) orelse return .exec_failure;
    return classifySolverResponse(std.mem.span(res_ptr));
}
