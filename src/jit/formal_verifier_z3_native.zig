const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const ir = @import("ir.zig");
const emit = @import("formal_verifier_z3_emit.zig");

pub const ControlFlowGraph = ir.ControlFlowGraph;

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
pub const ProofResult = enum {
    /// The SMT solver answered UNSAT to the counterexample query.
    proved_by_solver,
    /// The internal fallback prover proved it; no solver verdict took part.
    proved_by_internal,
    /// A decider answered without proving: solver SAT, an unusable solver
    /// answer held fail-closed, or a refutation of the claim.
    not_proved,
    /// No solver answered and the internal prover could not decide.
    solver_unavailable,

    pub fn isProved(self: ProofResult) bool {
        return self == .proved_by_solver or self == .proved_by_internal;
    }
};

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
            for (libraryCandidates(builtin.os.tag)) |candidate| {
                const loaded = if (comptime builtin.os.tag == .windows)
                    LoadLibraryA(candidate)
                else
                    dlopen(candidate, 1);
                if (loaded) |ptr| break :blk ptr;
            }
            return null;
        };

        return populateApi(h) orelse {
            closeLibHandle(h);
            return null;
        };
    }

    /// Returns dynamic library candidates for libz3 on the target OS.
    /// Only fixed locations are probed: bare library names are never
    /// handed to the loader, so the loader search path (PATH,
    /// LD_LIBRARY_PATH, working directory) cannot substitute a different
    /// build for the system one. The one relative entry is the bundled
    /// Windows tree, resolved against the working directory.
    pub fn libraryCandidates(os_tag: std.Target.Os.Tag) []const [*:0]const u8 {
        return switch (os_tag) {
            .windows => &.{
                "z3_win\\z3-4.13.0-x64-win\\bin\\libz3.dll",
            },
            .macos => &.{
                "/opt/homebrew/lib/libz3.dylib",
                "/usr/local/lib/libz3.dylib",
            },
            else => &.{
                "/usr/lib/x86_64-linux-gnu/libz3.so.4",
                "/lib/x86_64-linux-gnu/libz3.so.4",
                "/usr/lib/aarch64-linux-gnu/libz3.so.4",
                "/usr/local/lib/libz3.so.4",
                "/usr/local/lib/libz3.so",
                "/usr/lib/libz3.so.4",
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

pub fn verifyBceBoundInternalFallback(min_val: i64, max_val: i64, mem_offset: u64, access_size: u8, heap_limit: u64) bool {
    if (min_val < 0 or max_val < min_val or max_val > std.math.maxInt(u32)) return false;
    const max_u64: u64 = @intCast(max_val);
    const with_off = std.math.add(u64, max_u64, mem_offset) catch return false;
    const end_addr = std.math.add(u64, with_off, access_size) catch return false;
    return end_addr <= heap_limit;
}

const SymNode = union(enum) {
    vreg_in: u16,
    local_in: u32,
    imm: u64,
    bin: struct { op: ir.IrOpcode, lhs: u32, rhs: u32 },
    un: struct { op: ir.IrOpcode, arg: u32 },
    opaque_val: u32,
};

fn evalConcreteCfg(
    allocator: std.mem.Allocator,
    cfg: *const ControlFlowGraph,
    seed: u64,
    vregs_out: *std.AutoHashMap(u16, u64),
    locals_out: *std.AutoHashMap(u32, u64),
    mem_out: *std.AutoHashMap(u64, u64),
    ret_out: *?u64,
) !bool {
    var vregs = std.AutoHashMap(u16, u64).init(allocator);
    defer vregs.deinit();
    var locals = std.AutoHashMap(u32, u64).init(allocator);
    defer locals.deinit();

    const getOp = struct {
        fn val(op: ir.IrOperand, vr_map: *std.AutoHashMap(u16, u64), loc_map: *std.AutoHashMap(u32, u64), s: u64) !u64 {
            return switch (op) {
                .vreg => |r| blk: {
                    if (vr_map.get(r)) |v| break :blk v;
                    const init_v = (s ^ (@as(u64, r) *% 0x9E3779B97F4A7C15));
                    try vr_map.put(r, init_v);
                    break :blk init_v;
                },
                .local => |l| blk: {
                    const lid = l & 0x7FFF_FFFF;
                    if (loc_map.get(lid)) |v| break :blk v;
                    const init_v = (s ^ ((@as(u64, lid) +% 17) *% 0xBF58476D1CE4E5B9));
                    try loc_map.put(lid, init_v);
                    break :blk init_v;
                },
                .imm_i32 => |v| @as(u64, @as(u32, @bitCast(v))),
                .imm_i64 => |v| @bitCast(v),
                else => return error.UnsupportedOperand,
            };
        }
    };

    if (cfg.blocks.items.len == 0 or cfg.entry_block >= cfg.blocks.items.len) return false;
    var cur_blk: ?u32 = cfg.entry_block;
    var steps: usize = 0;
    while (cur_blk) |bid| : (steps += 1) {
        if (steps > cfg.blocks.items.len or bid >= cfg.blocks.items.len) return false;
        const bb = &cfg.blocks.items[bid];
        if (bb.is_loop_header) return false;
        var next_blk: ?u32 = bb.successors[0];
        for (bb.instructions.items) |ins| {
            switch (ins.op) {
                .nop, .drop => continue,
                .jump => {
                    next_blk = @intCast(ins.extra);
                    break;
                },
                .branch_if => {
                    const cond = try getOp.val(ins.src1, &vregs, &locals, seed);
                    const cond_nz = (@as(u32, @truncate(cond)) != 0);
                    const take = if (ins.invert_cond) !cond_nz else cond_nz;
                    next_blk = if (take) @intCast(ins.extra) else bb.successors[1];
                    break;
                },
                .ret => {
                    if (ins.src1 != .none) ret_out.* = try getOp.val(ins.src1, &vregs, &locals, seed);
                    next_blk = null;
                    break;
                },
                .store_local => {
                    const lid = ins.dst.local & 0x7FFF_FFFF;
                    const v = try getOp.val(ins.src1, &vregs, &locals, seed);
                    try locals.put(lid, v);
                    try locals_out.put(lid, v);
                },
                .i32_store, .i64_store => {
                    const base = try getOp.val(ins.src1, &vregs, &locals, seed);
                    const addr = (@as(u32, @truncate(base)) +% @as(u32, @truncate(ins.extra)));
                    const v = try getOp.val(ins.src2, &vregs, &locals, seed);
                    try mem_out.put(addr, v);
                },
                else => {
                    if (ins.dst != .vreg) return false;
                    const s1 = try getOp.val(ins.src1, &vregs, &locals, seed);
                    const s2 = if (ins.src2 != .none) try getOp.val(ins.src2, &vregs, &locals, seed) else 0;
                    const res: u64 = switch (ins.op) {
                        .mov, .const_i32, .const_i64, .load_local => s1,
                        .i32_add => @as(u32, @truncate(s1)) +% @as(u32, @truncate(s2)),
                        .i32_sub => @as(u32, @truncate(s1)) -% @as(u32, @truncate(s2)),
                        .i32_mul => @as(u32, @truncate(s1)) *% @as(u32, @truncate(s2)),
                        .i32_div_u => blk: {
                            const d = @as(u32, @truncate(s2));
                            if (d == 0) return false;
                            break :blk @as(u32, @truncate(s1)) / d;
                        },
                        .i32_rem_u => blk: {
                            const d = @as(u32, @truncate(s2));
                            if (d == 0) return false;
                            break :blk @as(u32, @truncate(s1)) % d;
                        },
                        .i32_and => @as(u32, @truncate(s1)) & @as(u32, @truncate(s2)),
                        .i32_or => @as(u32, @truncate(s1)) | @as(u32, @truncate(s2)),
                        .i32_xor => @as(u32, @truncate(s1)) ^ @as(u32, @truncate(s2)),
                        .i32_shl => @as(u32, @truncate(s1)) << @intCast(@as(u32, @truncate(s2)) & 31),
                        .i32_shr_u => @as(u32, @truncate(s1)) >> @intCast(@as(u32, @truncate(s2)) & 31),
                        .i32_shr_s => @as(u32, @bitCast(@as(i32, @bitCast(@as(u32, @truncate(s1)))) >> @intCast(@as(u32, @truncate(s2)) & 31))),
                        .i64_add => s1 +% s2,
                        .i64_sub => s1 -% s2,
                        .i64_mul => s1 *% s2,
                        .i64_div_u => blk: {
                            if (s2 == 0) return false;
                            break :blk s1 / s2;
                        },
                        .i64_rem_u => blk: {
                            if (s2 == 0) return false;
                            break :blk s1 % s2;
                        },
                        .i64_and => s1 & s2,
                        .i64_or => s1 | s2,
                        .i64_xor => s1 ^ s2,
                        .i64_shl => s1 << @intCast(s2 & 63),
                        .i64_shr_u => s1 >> @intCast(s2 & 63),
                        .i32_load, .i64_load => blk: {
                            const addr = (@as(u32, @truncate(s1)) +% @as(u32, @truncate(ins.extra)));
                            break :blk mem_out.get(addr) orelse (seed ^ addr);
                        },
                        else => return false,
                    };
                    try vregs.put(ins.dst.vreg, res);
                    try vregs_out.put(ins.dst.vreg, res);
                },
            }
        }
        cur_blk = next_blk;
    }
    return true;
}

fn buildSingleBlockCanonical(
    allocator: std.mem.Allocator,
    cfg: *const ControlFlowGraph,
    nodes: *std.ArrayList(SymNode),
    vreg_map: *std.AutoHashMap(u16, u32),
) !bool {
    if (cfg.blocks.items.len != 1 or cfg.blocks.items[0].is_loop_header) return false;
    var mem_map = std.AutoHashMap(u64, u32).init(allocator);
    defer mem_map.deinit();

    const internSym = struct {
        fn getOrAdd(alloc: std.mem.Allocator, ns: *std.ArrayList(SymNode), n: SymNode) !u32 {
            for (ns.items, 0..) |ex, idx| {
                if (std.meta.eql(ex, n)) return @intCast(idx);
            }
            try ns.append(alloc, n);
            return @intCast(ns.items.len - 1);
        }
        fn operand(alloc: std.mem.Allocator, ns: *std.ArrayList(SymNode), vm: *std.AutoHashMap(u16, u32), op: ir.IrOperand) !?u32 {
            return switch (op) {
                .vreg => |r| vm.get(r) orelse try getOrAdd(alloc, ns, .{ .vreg_in = r }),
                .imm_i32 => |v| try getOrAdd(alloc, ns, .{ .imm = @as(u32, @bitCast(v)) }),
                .imm_i64 => |v| try getOrAdd(alloc, ns, .{ .imm = @bitCast(v) }),
                else => null,
            };
        }
    };

    for (cfg.blocks.items[0].instructions.items) |ins| {
        if (ins.op == .nop or ins.op == .drop) continue;
        if (ins.op == .i32_store or ins.op == .i64_store) {
            const addr_id = (try internSym.operand(allocator, nodes, vreg_map, ins.src1)) orelse return false;
            const val_id = (try internSym.operand(allocator, nodes, vreg_map, ins.src2)) orelse return false;
            const key = (@as(u64, addr_id) << 32) | @as(u32, @truncate(ins.extra));
            try mem_map.put(key, val_id);
            continue;
        }
        if (ins.dst != .vreg) return false;
        const s1 = (try internSym.operand(allocator, nodes, vreg_map, ins.src1)) orelse return false;
        const id: u32 = switch (ins.op) {
            .mov, .const_i32, .const_i64 => s1,
            .i32_load, .i64_load => blk: {
                const key = (@as(u64, s1) << 32) | @as(u32, @truncate(ins.extra));
                break :blk mem_map.get(key) orelse return false;
            },
            .i32_add, .i32_sub, .i32_mul, .i32_div_u, .i32_rem_u, .i32_and, .i32_or, .i32_xor, .i32_shl, .i32_shr_u, .i32_shr_s => blk: {
                var s2 = (try internSym.operand(allocator, nodes, vreg_map, ins.src2)) orelse return false;
                var a = s1;
                const n1 = nodes.items[a];
                const n2 = nodes.items[s2];
                // Algebraic identities & canonicalization
                if (ins.op == .i32_add) {
                    if (n2 == .imm and n2.imm == 0) break :blk a;
                    if (n1 == .imm and n1.imm == 0) break :blk s2;
                    if (a == s2) {
                        const one = try internSym.getOrAdd(allocator, nodes, .{ .imm = 1 });
                        break :blk try internSym.getOrAdd(allocator, nodes, .{ .bin = .{ .op = .i32_shl, .lhs = a, .rhs = one } });
                    }
                } else if (ins.op == .i32_mul) {
                    if (n2 == .imm and n2.imm == 1) break :blk a;
                    if (n1 == .imm and n1.imm == 1) break :blk s2;
                    if ((n2 == .imm and n2.imm == 0) or (n1 == .imm and n1.imm == 0)) {
                        break :blk try internSym.getOrAdd(allocator, nodes, .{ .imm = 0 });
                    }
                    if (n2 == .imm and n2.imm > 0 and (n2.imm & (n2.imm - 1)) == 0) {
                        const sh = try internSym.getOrAdd(allocator, nodes, .{ .imm = @ctz(@as(u32, @truncate(n2.imm))) });
                        break :blk try internSym.getOrAdd(allocator, nodes, .{ .bin = .{ .op = .i32_shl, .lhs = a, .rhs = sh } });
                    }
                    if (n1 == .imm and n1.imm > 0 and (n1.imm & (n1.imm - 1)) == 0) {
                        const sh = try internSym.getOrAdd(allocator, nodes, .{ .imm = @ctz(@as(u32, @truncate(n1.imm))) });
                        break :blk try internSym.getOrAdd(allocator, nodes, .{ .bin = .{ .op = .i32_shl, .lhs = s2, .rhs = sh } });
                    }
                } else if (ins.op == .i32_div_u) {
                    if (n2 == .imm and n2.imm == 1) break :blk a;
                    if (n2 == .imm and n2.imm > 0 and (n2.imm & (n2.imm - 1)) == 0) {
                        const sh = try internSym.getOrAdd(allocator, nodes, .{ .imm = @ctz(@as(u32, @truncate(n2.imm))) });
                        break :blk try internSym.getOrAdd(allocator, nodes, .{ .bin = .{ .op = .i32_shr_u, .lhs = a, .rhs = sh } });
                    }
                } else if (ins.op == .i32_rem_u) {
                    if (n2 == .imm and n2.imm > 0 and (n2.imm & (n2.imm - 1)) == 0) {
                        const mask = try internSym.getOrAdd(allocator, nodes, .{ .imm = n2.imm - 1 });
                        break :blk try internSym.getOrAdd(allocator, nodes, .{ .bin = .{ .op = .i32_and, .lhs = a, .rhs = mask } });
                    }
                } else if (ins.op == .i32_xor and a == s2) {
                    break :blk try internSym.getOrAdd(allocator, nodes, .{ .imm = 0 });
                }
                if (ins.op == .i32_add or ins.op == .i32_mul or ins.op == .i32_and or ins.op == .i32_or or ins.op == .i32_xor) {
                    if (s2 < a) {
                        const tmp = a;
                        a = s2;
                        s2 = tmp;
                    }
                }
                break :blk try internSym.getOrAdd(allocator, nodes, .{ .bin = .{ .op = ins.op, .lhs = a, .rhs = s2 } });
            },
            else => return false,
        };
        try vreg_map.put(ins.dst.vreg, id);
    }
    return true;
}

/// Verdict of the internal fallback prover: a proof, a refutation
/// (concrete counterexample or differing canonical forms), or undecided
/// when the query's shape cannot be evaluated internally at all.
pub const InternalVerdict = enum { proved, not_proved, undecided };

/// Honest internal fallback prover used only when neither libz3 nor the z3 CLI is available.
/// Rejects any counterexample found via concrete bitvector evaluation and otherwise requires canonical symbolic proof.
/// A query it cannot evaluate reports undecided instead of borrowing the answer of a different outcome.
pub fn proveEquivalenceInternalFallback(
    allocator: std.mem.Allocator,
    cfg_before: *const ControlFlowGraph,
    cfg_after: *const ControlFlowGraph,
) InternalVerdict {
    const seeds = [_]u64{ 0, 1, 2, 0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFF, 0x1234_5678, 0xDEAD_BEEF };
    for (seeds) |seed| {
        var vb = std.AutoHashMap(u16, u64).init(allocator);
        defer vb.deinit();
        var va = std.AutoHashMap(u16, u64).init(allocator);
        defer va.deinit();
        var lb = std.AutoHashMap(u32, u64).init(allocator);
        defer lb.deinit();
        var la = std.AutoHashMap(u32, u64).init(allocator);
        defer la.deinit();
        var mb = std.AutoHashMap(u64, u64).init(allocator);
        defer mb.deinit();
        var ma = std.AutoHashMap(u64, u64).init(allocator);
        defer ma.deinit();
        var rb: ?u64 = null;
        var ra: ?u64 = null;

        const ok_b = evalConcreteCfg(allocator, cfg_before, seed, &vb, &lb, &mb, &rb) catch return .undecided;
        const ok_a = evalConcreteCfg(allocator, cfg_after, seed, &va, &la, &ma, &ra) catch return .undecided;
        if (!ok_b or !ok_a) return .undecided;
        if (rb != ra) return .not_proved;

        var vit = vb.iterator();
        while (vit.next()) |e| {
            const av = va.get(e.key_ptr.*) orelse (seed ^ (@as(u64, e.key_ptr.*) *% 0x9E3779B97F4A7C15));
            if (av != e.value_ptr.*) return .not_proved;
        }
        var lit = lb.iterator();
        while (lit.next()) |e| {
            const av = la.get(e.key_ptr.*) orelse (seed ^ ((@as(u64, e.key_ptr.*) +% 17) *% 0xBF58476D1CE4E5B9));
            if (av != e.value_ptr.*) return .not_proved;
        }
        var mit = mb.iterator();
        while (mit.next()) |e| {
            const av = ma.get(e.key_ptr.*) orelse (seed ^ e.key_ptr.*);
            if (av != e.value_ptr.*) return .not_proved;
        }
    }

    var nodes = std.ArrayList(SymNode).empty;
    defer nodes.deinit(allocator);
    var map_b = std.AutoHashMap(u16, u32).init(allocator);
    defer map_b.deinit();
    var map_a = std.AutoHashMap(u16, u32).init(allocator);
    defer map_a.deinit();

    const sym_b = buildSingleBlockCanonical(allocator, cfg_before, &nodes, &map_b) catch return .undecided;
    const sym_a = buildSingleBlockCanonical(allocator, cfg_after, &nodes, &map_a) catch return .undecided;
    if (!sym_b or !sym_a) return .undecided;

    var it = map_b.iterator();
    while (it.next()) |e| {
        const a_id = map_a.get(e.key_ptr.*) orelse return .not_proved;
        if (a_id != e.value_ptr.*) return .not_proved;
    }
    var it2 = map_a.iterator();
    while (it2.next()) |e| {
        const b_id = map_b.get(e.key_ptr.*) orelse return .not_proved;
        if (b_id != e.value_ptr.*) return .not_proved;
    }
    return .proved;
}

test "FormalVerifierZ3 internal fallback proves power-of-two mul/div_u/rem_u strength reductions" {
    const alloc = std.testing.allocator;
    var cfg_b = ControlFlowGraph.init(alloc);
    defer cfg_b.deinit();
    const b0 = try cfg_b.newBlock();
    try cfg_b.blocks.items[b0].addInstr(.{ .op = .i32_mul, .dst = .{ .vreg = 1 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .imm_i32 = 16 } });
    try cfg_b.blocks.items[b0].addInstr(.{ .op = .i32_div_u, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .imm_i32 = 8 } });
    try cfg_b.blocks.items[b0].addInstr(.{ .op = .i32_rem_u, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .imm_i32 = 32 } });

    var cfg_a = ControlFlowGraph.init(alloc);
    defer cfg_a.deinit();
    const a0 = try cfg_a.newBlock();
    try cfg_a.blocks.items[a0].addInstr(.{ .op = .i32_shl, .dst = .{ .vreg = 1 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .imm_i32 = 4 } });
    try cfg_a.blocks.items[a0].addInstr(.{ .op = .i32_shr_u, .dst = .{ .vreg = 2 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .imm_i32 = 3 } });
    try cfg_a.blocks.items[a0].addInstr(.{ .op = .i32_and, .dst = .{ .vreg = 3 }, .src1 = .{ .vreg = 0 }, .src2 = .{ .imm_i32 = 31 } });

    try std.testing.expect(proveEquivalenceInternalFallback(alloc, &cfg_b, &cfg_a) == .proved);

    // Non-equivalent mutation must be rejected.
    cfg_a.blocks.items[a0].instructions.items[2].src2 = .{ .imm_i32 = 15 };
    try std.testing.expect(proveEquivalenceInternalFallback(alloc, &cfg_b, &cfg_a) == .not_proved);
}
