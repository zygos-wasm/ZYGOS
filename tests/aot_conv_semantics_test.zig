// Conversion semantics for the native AOT backend.
//
// Every conversion the x86_64 emitter implements -- the trapping and
// saturating float-to-int truncations, the int-to-float conversions,
// demote/promote, and the reinterpret casts -- is compiled twice over
// the same single-function module: once by the interpreter, which is
// the oracle, and once by the native AOT backend of the host
// architecture. The two outcomes must agree on whether the call
// trapped and on the result bits, over inputs chosen to discriminate
// the semantics the spec pins down: NaNs (which trap the trapping
// forms, become zero in the saturating forms, and canonicalise in
// demote/promote), the exact power-of-two range bounds of every
// target type and the values one step inside and outside them,
// negative values that truncate to zero, rounding ties in the
// int-to-float forms, and NaN payloads, which the reinterpret casts
// must carry untouched.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const aot = zygos.aot;
const Value = zygos.types.Value;

const arch_ok = builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64;

const Outcome = struct { trapped: bool = false, bits: u64 = 0 };

fn valueBits(v: Value) u64 {
    return switch (v) {
        .i32 => |x| @as(u32, @bitCast(x)),
        .i64 => |x| @bitCast(x),
        .f32 => |x| @as(u32, @bitCast(x)),
        .f64 => |x| @bitCast(x),
        else => 0,
    };
}

const Interp = struct {
    mod: zygos.module.Module,
    store: zygos.vm.Store,
    linker: zygos.Linker,
    inst: *zygos.vm.Instance,

    fn init(allocator: std.mem.Allocator, wasm: []const u8) !*Interp {
        const self = try allocator.create(Interp);
        errdefer allocator.destroy(self);
        var dec = zygos.Decoder.init(wasm);
        self.mod = try dec.decode(allocator);
        errdefer self.mod.deinit();
        self.store = zygos.vm.Store.init(allocator);
        errdefer self.store.deinit();
        self.linker = zygos.Linker.init(allocator);
        errdefer self.linker.deinit();
        self.inst = try zygos.instantiate(allocator, &self.store, &self.mod, &self.linker);
        return self;
    }
    fn deinit(self: *Interp, allocator: std.mem.Allocator) void {
        self.inst.deinit();
        self.linker.deinit();
        self.store.deinit();
        self.mod.deinit();
        allocator.destroy(self);
    }
    fn run(self: *Interp, allocator: std.mem.Allocator, name: []const u8, args: []const Value) Outcome {
        const res = self.inst.invokeFunctionName(allocator, &self.store, name, args) catch return .{ .trapped = true };
        defer allocator.free(res);
        if (res.len == 0) return .{};
        return .{ .bits = valueBits(res[0]) };
    }
};

const AotMod = struct {
    mod: zygos.module.Module,
    inst: aot.AotInstance,

    fn init(allocator: std.mem.Allocator, wasm: []const u8) !*AotMod {
        const self = try allocator.create(AotMod);
        errdefer allocator.destroy(self);
        var dec = zygos.Decoder.init(wasm);
        self.mod = try dec.decode(allocator);
        errdefer self.mod.deinit();
        self.inst = try zygos.compileModule(allocator, &self.mod);
        return self;
    }
    fn deinit(self: *AotMod, allocator: std.mem.Allocator) void {
        self.inst.deinit();
        self.mod.deinit();
        allocator.destroy(self);
    }
    fn idx(self: *const AotMod, name: []const u8) u32 {
        for (self.mod.exports) |exp| {
            if (exp.desc == .func and std.mem.eql(u8, exp.name, name)) return exp.desc.func;
        }
        unreachable;
    }
    fn invoke(self: *AotMod, name: []const u8, args: []const i64) Outcome {
        const r = self.inst.invoke(self.idx(name), args) catch return .{ .trapped = true };
        return .{ .bits = @bitCast(r) };
    }
};

// Builds (module (func (export "f") (param P) (result R)
//   local.get 0, op)) into buf, where op is the one- or two-byte
// conversion opcode sequence.
fn buildModule(buf: []u8, param_ty: u8, result_ty: u8, op: []const u8) []const u8 {
    const head = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // magic, version
        0x01, 0x06, 0x01, 0x60, 0x01, param_ty, 0x01, result_ty, // type section
        0x03, 0x02, 0x01, 0x00, // function section
        0x07, 0x05, 0x01, 0x01, 'f', 0x00, 0x00, // export "f" -> func 0
    };
    @memcpy(buf[0..head.len], &head);
    var n: usize = head.len;
    buf[n] = 0x0a; // code section
    buf[n + 1] = @intCast(6 + op.len); // section size
    buf[n + 2] = 0x01; // one function body
    buf[n + 3] = @intCast(4 + op.len); // body size
    buf[n + 4] = 0x00; // no locals
    buf[n + 5] = 0x20; // local.get
    buf[n + 6] = 0x00; //   0
    n += 7;
    @memcpy(buf[n .. n + op.len], op);
    n += op.len;
    buf[n] = 0x0b; // end
    n += 1;
    return buf[0..n];
}

const ConvOp = struct { name: []const u8, op: []const u8, result_ty: u8, mask: u64 };

const M32: u64 = 0xffff_ffff;
const M64: u64 = ~@as(u64, 0);

const trunc_f64_ops = [_]ConvOp{
    .{ .name = "i32.trunc_f64_s", .op = &.{0xaa}, .result_ty = 0x7f, .mask = M32 },
    .{ .name = "i32.trunc_f64_u", .op = &.{0xab}, .result_ty = 0x7f, .mask = M32 },
    .{ .name = "i64.trunc_f64_s", .op = &.{0xb0}, .result_ty = 0x7e, .mask = M64 },
    .{ .name = "i64.trunc_f64_u", .op = &.{0xb1}, .result_ty = 0x7e, .mask = M64 },
};
const trunc_f32_ops = [_]ConvOp{
    .{ .name = "i32.trunc_f32_s", .op = &.{0xa8}, .result_ty = 0x7f, .mask = M32 },
    .{ .name = "i32.trunc_f32_u", .op = &.{0xa9}, .result_ty = 0x7f, .mask = M32 },
    .{ .name = "i64.trunc_f32_s", .op = &.{0xae}, .result_ty = 0x7e, .mask = M64 },
    .{ .name = "i64.trunc_f32_u", .op = &.{0xaf}, .result_ty = 0x7e, .mask = M64 },
};
const sat_f64_ops = [_]ConvOp{
    .{ .name = "i32.trunc_sat_f64_s", .op = &.{ 0xfc, 0x02 }, .result_ty = 0x7f, .mask = M32 },
    .{ .name = "i32.trunc_sat_f64_u", .op = &.{ 0xfc, 0x03 }, .result_ty = 0x7f, .mask = M32 },
    .{ .name = "i64.trunc_sat_f64_s", .op = &.{ 0xfc, 0x06 }, .result_ty = 0x7e, .mask = M64 },
    .{ .name = "i64.trunc_sat_f64_u", .op = &.{ 0xfc, 0x07 }, .result_ty = 0x7e, .mask = M64 },
};
const sat_f32_ops = [_]ConvOp{
    .{ .name = "i32.trunc_sat_f32_s", .op = &.{ 0xfc, 0x00 }, .result_ty = 0x7f, .mask = M32 },
    .{ .name = "i32.trunc_sat_f32_u", .op = &.{ 0xfc, 0x01 }, .result_ty = 0x7f, .mask = M32 },
    .{ .name = "i64.trunc_sat_f32_s", .op = &.{ 0xfc, 0x04 }, .result_ty = 0x7e, .mask = M64 },
    .{ .name = "i64.trunc_sat_f32_u", .op = &.{ 0xfc, 0x05 }, .result_ty = 0x7e, .mask = M64 },
};
const cvt_f32_ops = [_]ConvOp{
    .{ .name = "f32.convert_i32_s", .op = &.{0xb2}, .result_ty = 0x7d, .mask = M32 },
    .{ .name = "f32.convert_i32_u", .op = &.{0xb3}, .result_ty = 0x7d, .mask = M32 },
};
const cvt_f32_from64_ops = [_]ConvOp{
    .{ .name = "f32.convert_i64_s", .op = &.{0xb4}, .result_ty = 0x7d, .mask = M32 },
    .{ .name = "f32.convert_i64_u", .op = &.{0xb5}, .result_ty = 0x7d, .mask = M32 },
};
const cvt_f64_ops = [_]ConvOp{
    .{ .name = "f64.convert_i32_s", .op = &.{0xb7}, .result_ty = 0x7c, .mask = M64 },
    .{ .name = "f64.convert_i32_u", .op = &.{0xb8}, .result_ty = 0x7c, .mask = M64 },
};
const cvt_f64_from64_ops = [_]ConvOp{
    .{ .name = "f64.convert_i64_s", .op = &.{0xb9}, .result_ty = 0x7c, .mask = M64 },
    .{ .name = "f64.convert_i64_u", .op = &.{0xba}, .result_ty = 0x7c, .mask = M64 },
};

const qnan64: f64 = @bitCast(@as(u64, 0x7FF8_0000_0000_0000));
const snan64: f64 = @bitCast(@as(u64, 0x7FF0_0000_0000_0001));
const paynan64: f64 = @bitCast(@as(u64, 0x7FF8_0000_0000_0001));
const inf64: f64 = std.math.inf(f64);

const f64_ins = [_]f64{
    0.0,                    -0.0,                   0.5,                    -0.5,
    1.5,                    -1.5,                   0.999,                  -0.999,
    2.5,                    -2.5,                   2147483647.0,           2147483647.5,
    2147483648.0,           -2147483648.0,          -2147483648.5,          -2147483649.0,
    4294967295.0,           4294967295.5,           4294967296.0,           -1.0,
    9223372036854774784.0,  9223372036854775808.0,  -9223372036854775808.0, -9223372036854777856.0,
    18446744073709549568.0, 18446744073709551616.0, 1e30,                   -1e30,
    5e-324,                 -5e-324,                4503599627370495.5,     qnan64,
    snan64,                 paynan64,               inf64,                  -inf64,
};

const qnan32: f32 = @bitCast(@as(u32, 0x7FC0_0000));
const snan32: f32 = @bitCast(@as(u32, 0x7F80_0001));
const paynan32: f32 = @bitCast(@as(u32, 0x7FC0_0001));
const inf32: f32 = std.math.inf(f32);

const f32_ins = [_]f32{
    0.0,          -0.0,         0.5,          -0.5,                  1.5,                    -1.5,
    0.999,        -0.999,       2147483520.0, 2147483648.0,          -2147483648.0,          -2147483904.0,
    4294967040.0, 4294967296.0, -1.0,         9223372036854775808.0, -9223372036854775808.0, 18446744073709551616.0,
    3.4e38,       -3.4e38,      1e-45,        qnan32,                snan32,                 paynan32,
    inf32,        -inf32,
};

const i32_ins = [_]i32{
    0,        1,        -1,        2,          -2,         2147483647, -2147483648, 16777215, 16777217, -16777217,
    33554433, 33554435, -33554433, 1073741823, 1073741824, 123456789,  -123456789,
};

const i64_ins = [_]i64{
    0,                    1,                                         -1,                                        2,                                         -2,                                        std.math.maxInt(i64), std.math.minInt(i64),
    9007199254740993,     -9007199254740993,                         9007199254740995,                          -9007199254740995,                         16777217,                                  4503599627370497,     1234567890123456789,
    -1234567890123456789, @bitCast(@as(u64, 0xFFFF_FFFF_FFFF_FFFF)), @bitCast(@as(u64, 0x8000_0000_0000_0000)), @bitCast(@as(u64, 0xF000_0000_0000_0001)), @bitCast(@as(u64, 0xAAAA_AAAA_AAAA_AAAA)),
};

const demote_ins = [_]f64{
    1.5,   -0.0,   0.0,          1e300,         -1e300,         1e-300, -1e-300, qnan64, snan64, paynan64,
    inf64, -inf64, 3.4028235e38, -3.4028235e38, 1.17549435e-38, 7e-46,  0.1,     -0.1,
};

const promote_ins = [_]f32{
    1.5, -0.0, 0.0, qnan32, snan32, paynan32, inf32, -inf32, 3.4e38, -3.4e38, 1e-45, -1e-45, 65504.0, 0.1,
};

fn valueOf(comptime P: type, v: P) Value {
    return switch (P) {
        f32 => Value{ .f32 = v },
        f64 => Value{ .f64 = v },
        i32 => Value{ .i32 = v },
        i64 => Value{ .i64 = v },
        else => unreachable,
    };
}

fn wordOf(comptime P: type, v: P) i64 {
    return switch (P) {
        f32 => @as(i64, @as(u32, @bitCast(v))),
        f64 => @as(i64, @bitCast(@as(u64, @bitCast(v)))),
        i32 => @as(i64, @as(u32, @bitCast(v))),
        i64 => v,
        else => unreachable,
    };
}

fn checkOps(allocator: std.mem.Allocator, comptime P: type, param_ty: u8, ops: []const ConvOp, inputs: []const P) !usize {
    var divergences: usize = 0;
    var buf: [96]u8 = undefined;
    for (ops) |op| {
        const wasm = buildModule(&buf, param_ty, op.result_ty, op.op);
        var interp = try Interp.init(allocator, wasm);
        defer interp.deinit(allocator);
        var aotm = try AotMod.init(allocator, wasm);
        defer aotm.deinit(allocator);
        for (inputs) |v| {
            const oracle = interp.run(allocator, "f", &.{valueOf(P, v)});
            const got = aotm.invoke("f", &.{wordOf(P, v)});
            if (oracle.trapped != got.trapped or (oracle.bits & op.mask) != (got.bits & op.mask)) {
                divergences += 1;
                std.debug.print("divergence {s} ({d}): oracle trapped={} bits=0x{x}; aot trapped={} bits=0x{x}\n", .{
                    op.name, v, oracle.trapped, oracle.bits & op.mask, got.trapped, got.bits & op.mask,
                });
            }
        }
    }
    return divergences;
}

test "aot conversion trunc semantics f64" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const d = try checkOps(allocator, f64, 0x7c, &trunc_f64_ops, &f64_ins);
    try std.testing.expectEqual(@as(usize, 0), d);
}

test "aot conversion trunc semantics f32" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const d = try checkOps(allocator, f32, 0x7d, &trunc_f32_ops, &f32_ins);
    try std.testing.expectEqual(@as(usize, 0), d);
}

test "aot conversion trunc_sat semantics f64" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const d = try checkOps(allocator, f64, 0x7c, &sat_f64_ops, &f64_ins);
    try std.testing.expectEqual(@as(usize, 0), d);
}

test "aot conversion trunc_sat semantics f32" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const d = try checkOps(allocator, f32, 0x7d, &sat_f32_ops, &f32_ins);
    try std.testing.expectEqual(@as(usize, 0), d);
}

test "aot conversion int-to-float semantics" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var d: usize = 0;
    d += try checkOps(allocator, i32, 0x7f, &cvt_f32_ops, &i32_ins);
    d += try checkOps(allocator, i64, 0x7e, &cvt_f32_from64_ops, &i64_ins);
    d += try checkOps(allocator, i32, 0x7f, &cvt_f64_ops, &i32_ins);
    d += try checkOps(allocator, i64, 0x7e, &cvt_f64_from64_ops, &i64_ins);
    try std.testing.expectEqual(@as(usize, 0), d);
}

test "aot conversion demote promote semantics" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var d: usize = 0;
    d += try checkOps(allocator, f64, 0x7c, &.{
        .{ .name = "f32.demote_f64", .op = &.{0xb6}, .result_ty = 0x7d, .mask = M32 },
    }, &demote_ins);
    d += try checkOps(allocator, f32, 0x7d, &.{
        .{ .name = "f64.promote_f32", .op = &.{0xbb}, .result_ty = 0x7c, .mask = M64 },
    }, &promote_ins);
    try std.testing.expectEqual(@as(usize, 0), d);
}

test "aot conversion reinterpret semantics" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var d: usize = 0;
    d += try checkOps(allocator, f32, 0x7d, &.{
        .{ .name = "i32.reinterpret_f32", .op = &.{0xbc}, .result_ty = 0x7f, .mask = M32 },
    }, &f32_ins);
    d += try checkOps(allocator, f64, 0x7c, &.{
        .{ .name = "i64.reinterpret_f64", .op = &.{0xbd}, .result_ty = 0x7e, .mask = M64 },
    }, &f64_ins);
    d += try checkOps(allocator, i32, 0x7f, &.{
        .{ .name = "f32.reinterpret_i32", .op = &.{0xbe}, .result_ty = 0x7d, .mask = M32 },
    }, &i32_ins);
    d += try checkOps(allocator, i64, 0x7e, &.{
        .{ .name = "f64.reinterpret_i64", .op = &.{0xbf}, .result_ty = 0x7c, .mask = M64 },
    }, &i64_ins);
    try std.testing.expectEqual(@as(usize, 0), d);
}

// The conversion runs before a block whose br unwinds the operand
// stack: the block's recorded entry depth must count the conversion
// as one-in one-out, or the unwind discards the converted value
// sitting below the block.
const sat_composed = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7c, 0x01, 0x7e, // (f64) -> (i64)
    0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01,
    'f',  0x00, 0x00, 0x0a, 0x10, 0x01, 0x0e, 0x00,
    0x20, 0x00, // local.get 0
    0xfc, 0x06, // i64.trunc_sat_f64_s
    0x02, 0x7e, // block (result i64)
    0x42, 0x05, // i64.const 5
    0x0c, 0x00, // br 0
    0x0b, // end block
    0x7c, // i64.add
    0x0b, // end func
};

const trunc_composed = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7c, 0x01, 0x7f, // (f64) -> (i32)
    0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01,
    'f',  0x00, 0x00, 0x0a, 0x0f, 0x01, 0x0d, 0x00,
    0x20, 0x00, // local.get 0
    0xaa, // i32.trunc_f64_s
    0x02, 0x7f, // block (result i32)
    0x41, 0x07, // i32.const 7
    0x0c, 0x00, // br 0
    0x0b, // end block
    0x6a, // i32.add
    0x0b, // end func
};

fn checkComposed(allocator: std.mem.Allocator, wasm: []const u8, inputs: []const f64, mask: u64) !usize {
    var divergences: usize = 0;
    var interp = try Interp.init(allocator, wasm);
    defer interp.deinit(allocator);
    var aotm = try AotMod.init(allocator, wasm);
    defer aotm.deinit(allocator);
    for (inputs) |v| {
        const oracle = interp.run(allocator, "f", &.{Value{ .f64 = v }});
        const got = aotm.invoke("f", &.{@as(i64, @bitCast(@as(u64, @bitCast(v))))});
        if (oracle.trapped != got.trapped or (oracle.bits & mask) != (got.bits & mask)) {
            divergences += 1;
            std.debug.print("divergence composed ({d}): oracle trapped={} bits=0x{x}; aot trapped={} bits=0x{x}\n", .{
                v, oracle.trapped, oracle.bits & mask, got.trapped, got.bits & mask,
            });
        }
    }
    return divergences;
}

test "aot conversion composed block unwind" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var d: usize = 0;
    d += try checkComposed(allocator, &sat_composed, &.{ 1.5, -3.7, 0.0, 1e30, qnan64 }, M64);
    d += try checkComposed(allocator, &trunc_composed, &.{ 1.5, -2.5, 0.0, 2147483648.0, qnan64 }, M32);
    try std.testing.expectEqual(@as(usize, 0), d);
}
