const std = @import("std");
const zygos = @import("zygos");

// Standalone driver for the ZYGOS x wasmtime differential harness
// (fuzz/differential/). It loads one core module through the public
// library path, optionally invokes one exported function with typed
// scalar arguments, and prints exactly one canonical outcome line to
// stdout. The companion runner (run_differential.sh) drives the same
// module through wasmtime and compares the two outcome lines.
//
// Usage:
//   zygos_diff_driver validate <module.wasm>
//   zygos_diff_driver invoke <module.wasm> <export> [arg ...]
//
// Argument tokens are typed: `i32:-3`, `i64:42`, `f32:1.5`,
// `f64:-0.25`, plus the exact forms `f32:bits:0x7fc00000`,
// `f64:bits:0x7ff8000000000000`, `f32:nan`, `f64:inf`, `f64:-inf`.
//
// Outcome lines (stdout, exactly one line):
//   VALID                     validate mode: module parses and validates
//   LOAD MALFORMED <error>    decode-level rejection
//   LOAD INVALID <error>      validation-level rejection
//   LOAD ERROR <error>        any other load failure
//   OK [result ...]           invoke returned; results are `i32:<dec>`,
//                             `i64:<dec>`, `f32:0x<8 hex bits>`,
//                             `f64:0x<16 hex bits>`, `v128:0x<32 hex>`
//   TRAP <error>              a trap-class error at instantiate/invoke
//   LINK <error>              instantiation or link failure
//   NOEXPORT                  the named export is not a function
//   ERROR <error>             any other engine failure
//
// Exit codes mirror the classes for human use (0 ok, 3 trap, 4 link,
// 5 load, 6 no-export, 1 other, 2 usage); the runner keys on the line,
// not the code. Diagnostics (including which engine path served the
// invocation) go to stderr.

const LoadClass = enum { malformed, invalid, other };

fn loadClass(err: anyerror) LoadClass {
    return switch (err) {
        // Raised by the decoder for byte-level defects: bad magic or
        // version, unknown or truncated sections, overlong LEB128.
        error.InvalidMagicNumber,
        error.InvalidVersion,
        error.UnknownSection,
        error.UnexpectedEOF,
        error.InvalidLebEncoding,
        error.MalformedSection,
        error.IntegerOverflow,
        => .malformed,
        // Raised by the validator for well-formed bytes that break a
        // typing or structural rule of the spec.
        error.ValidationError,
        error.TypeMismatch,
        error.InvalidBlockType,
        error.LabelDepthExceeded,
        error.InvalidGlobalAccess,
        error.InvalidTableAccess,
        error.InvalidMemoryAccess,
        error.CircularGlobalDependency,
        error.DisabledWasmFeature,
        => .invalid,
        else => .other,
    };
}

fn isTrapError(err: anyerror) bool {
    return switch (err) {
        error.DivisionByZero,
        error.IntegerOverflow,
        error.UnreachableInstruction,
        error.MemoryOutOfBounds,
        error.TableOutOfBounds,
        error.UninitializedElement,
        error.IndirectCallTypeMismatch,
        error.NullPointerDereference,
        error.StackOverflow,
        error.CallStackOverflow,
        error.RuntimePanic,
        error.UncaughtException,
        => true,
        else => false,
    };
}

fn isLinkError(err: anyerror) bool {
    return switch (err) {
        error.LinkError,
        error.InstantiationError,
        => true,
        else => false,
    };
}

fn emitLine(io: std.Io, line: []const u8) void {
    std.Io.File.stdout().writeStreamingAll(io, line) catch {};
    std.Io.File.stdout().writeStreamingAll(io, "\n") catch {};
}

fn fail(io: std.Io, code: u8, comptime fmt: []const u8, args: anytype) u8 {
    var buf: [512]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, fmt, args) catch "ERROR OutputTooLong";
    emitLine(io, line);
    return code;
}

fn parseArg(tok: []const u8) !zygos.Value {
    const colon = std.mem.indexOfScalar(u8, tok, ':') orelse return error.BadArgToken;
    const ty = tok[0..colon];
    const rest = tok[colon + 1 ..];
    if (std.mem.eql(u8, ty, "i32")) {
        return .{ .i32 = try std.fmt.parseInt(i32, rest, 10) };
    }
    if (std.mem.eql(u8, ty, "i64")) {
        return .{ .i64 = try std.fmt.parseInt(i64, rest, 10) };
    }
    if (std.mem.eql(u8, ty, "f32")) {
        return .{ .f32 = try parseFloatArg(f32, u32, rest) };
    }
    if (std.mem.eql(u8, ty, "f64")) {
        return .{ .f64 = try parseFloatArg(f64, u64, rest) };
    }
    return error.BadArgToken;
}

fn parseFloatArg(comptime F: type, comptime U: type, rest: []const u8) !F {
    if (std.mem.startsWith(u8, rest, "bits:0x")) {
        const bits = try std.fmt.parseInt(U, rest["bits:0x".len..], 16);
        return @bitCast(bits);
    }
    if (std.mem.eql(u8, rest, "nan")) return std.math.nan(F);
    if (std.mem.eql(u8, rest, "inf")) return std.math.inf(F);
    if (std.mem.eql(u8, rest, "-inf")) return -std.math.inf(F);
    return std.fmt.parseFloat(F, rest);
}

pub fn main(init: std.process.Init) u8 {
    // Arena, as in the coverage driver: the process is one-shot, and
    // the general-purpose allocator's leak reports would bury the
    // outcome line's diagnostics under pages of stack traces.
    const allocator = init.arena.allocator();
    const io = init.io;
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 2;
    if (args.len < 3) {
        std.debug.print("usage: {s} validate <module.wasm> | invoke <module.wasm> <export> [arg ...]\n", .{args[0]});
        return 2;
    }
    const mode = args[1];
    const path = args[2];
    const validate_only = std.mem.eql(u8, mode, "validate");
    if (!validate_only and !std.mem.eql(u8, mode, "invoke")) {
        std.debug.print("unknown mode '{s}'\n", .{mode});
        return 2;
    }
    if (!validate_only and args.len < 4) {
        std.debug.print("invoke mode needs an export name\n", .{});
        return 2;
    }

    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024)) catch |err| {
        return fail(io, 1, "ERROR ReadFile:{s}", .{@errorName(err)});
    };

    var module = zygos.parseAndValidate(allocator, bytes) catch |err| {
        return switch (loadClass(err)) {
            .malformed => fail(io, 5, "LOAD MALFORMED {s}", .{@errorName(err)}),
            .invalid => fail(io, 5, "LOAD INVALID {s}", .{@errorName(err)}),
            .other => fail(io, 5, "LOAD ERROR {s}", .{@errorName(err)}),
        };
    };
    defer module.deinit();

    if (validate_only) {
        emitLine(io, "VALID");
        return 0;
    }

    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    zygos.wasi.defineWasi(allocator, &store, &linker) catch |err| {
        return fail(io, 1, "ERROR DefineWasi:{s}", .{@errorName(err)});
    };

    // Mirror the CLI run path: compile the module with the JIT when a
    // native JIT exists and attach the dispatcher to the store, so an
    // invocation is served by the same engine mix a `zygos run` call
    // would use. A failed compile falls back to the interpreter, as in
    // the CLI; the path taken is reported on stderr.
    var jit_disp: ?*zygos.jit.JitDispatcher = null;
    if (comptime zygos.has_native_jit) {
        jit_disp = zygos.jit.compileModuleJitUnchecked(allocator, &module, store.constant_time, false) catch null;
    }
    defer if (jit_disp) |d| if (comptime zygos.has_native_jit) {
        d.detachFromStore(&store);
        if (d.decRef()) {
            d.deinit();
            allocator.destroy(d);
        }
    };
    std.debug.print("[diff] engine-path: {s}\n", .{if (jit_disp != null) "jit" else "interp"});

    var instance = zygos.instantiate(allocator, &store, &module, &linker) catch |err| {
        if (isTrapError(err)) return fail(io, 3, "TRAP {s}", .{@errorName(err)});
        if (isLinkError(err)) return fail(io, 4, "LINK {s}", .{@errorName(err)});
        return fail(io, 1, "ERROR Instantiate:{s}", .{@errorName(err)});
    };
    defer instance.deinit();

    if (comptime zygos.has_native_jit) {
        if (jit_disp) |d| d.attachToStore(&store) else {
            store.jit_dispatcher = null;
            store.osr_callback = null;
            store.pgo_branch_callback = null;
        }
    }

    var argv: std.ArrayList(zygos.Value) = .empty;
    for (args[4..]) |tok| {
        const v = parseArg(tok) catch {
            std.debug.print("bad argument token '{s}'\n", .{tok});
            return 2;
        };
        argv.append(allocator, v) catch return 1;
    }

    const results = instance.invokeFunctionName(allocator, &store, args[3], argv.items) catch |err| {
        if (err == error.ExportNotFound) return fail(io, 6, "NOEXPORT", .{});
        if (isTrapError(err)) return fail(io, 3, "TRAP {s}", .{@errorName(err)});
        if (isLinkError(err)) return fail(io, 4, "LINK {s}", .{@errorName(err)});
        return fail(io, 1, "ERROR Invoke:{s}", .{@errorName(err)});
    };
    defer allocator.free(results);

    var out: std.Io.Writer.Allocating = .init(allocator);
    const w = &out.writer;
    w.writeAll("OK") catch return 1;
    for (results) |r| {
        switch (r) {
            .i32 => |v| w.print(" i32:{d}", .{v}) catch return 1,
            .i64 => |v| w.print(" i64:{d}", .{v}) catch return 1,
            .f32 => |v| w.print(" f32:0x{x:0>8}", .{@as(u32, @bitCast(v))}) catch return 1,
            .f64 => |v| w.print(" f64:0x{x:0>16}", .{@as(u64, @bitCast(v))}) catch return 1,
            .v128 => |v| w.print(" v128:0x{x:0>32}", .{v}) catch return 1,
            .funcref => |v| {
                if (v) |idx| {
                    w.print(" funcref:{d}", .{idx}) catch return 1;
                } else {
                    w.writeAll(" funcref:null") catch return 1;
                }
            },
            .externref => |v| w.print(" externref:{s}", .{if (v == null) "null" else "nonnull"}) catch return 1,
            else => w.writeAll(" ref:unprintable") catch return 1,
        }
    }
    emitLine(io, out.written());
    return 0;
}
