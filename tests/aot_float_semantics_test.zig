// Float semantics for the native AOT backend.
//
// Every float operation the x86_64 emitter implements beyond
// add/sub/mul/div -- min, max, copysign, the unary rounding and root
// ops, abs/neg, and the twelve float comparisons -- is compiled twice
// over the same single-function module: once by the interpreter, which
// is the oracle, and once by the native AOT backend of the host
// architecture. The two results must agree bit for bit on inputs chosen
// to discriminate the semantics the spec pins down: NaNs with payloads
// (which canonicalise in arithmetic results and survive bit operations
// untouched), signed zeros (min and max disagree on which zero wins),
// infinities, rounding ties, and the negative operand of sqrt.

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

// Builds (module (func (export "f") (param t t) (result r)
//   local.get 0, local.get 1, opcode)) into buf.
fn buildBinModule(buf: []u8, param_ty: u8, result_ty: u8, opcode: u8) []const u8 {
    const fixed = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // magic, version
        0x01, 0x07, 0x01, 0x60, 0x02, 0x00, 0x00, 0x01, 0x00, // type section; patched below
        0x03, 0x02, 0x01, 0x00, // function section
        0x07, 0x05, 0x01, 0x01, 'f', 0x00, 0x00, // export "f" -> func 0
        0x0a, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x00, 0x0b, // code; opcode patched
    };
    @memcpy(buf[0..fixed.len], &fixed);
    buf[13] = param_ty;
    buf[14] = param_ty;
    buf[16] = result_ty;
    buf[fixed.len - 2] = opcode;
    return buf[0..fixed.len];
}

// Builds (module (func (export "f") (param t) (result t)
//   local.get 0, opcode)) into buf.
fn buildUnModule(buf: []u8, param_ty: u8, opcode: u8) []const u8 {
    const fixed = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // magic, version
        0x01, 0x06, 0x01, 0x60, 0x01, 0x00, 0x01, 0x00, // type section; patched below
        0x03, 0x02, 0x01, 0x00, // function section
        0x07, 0x05, 0x01, 0x01, 'f', 0x00, 0x00, // export "f" -> func 0
        0x0a, 0x07, 0x01, 0x05, 0x00, 0x20, 0x00, 0x00, 0x0b, // code; opcode patched
    };
    @memcpy(buf[0..fixed.len], &fixed);
    buf[13] = param_ty;
    buf[15] = param_ty;
    buf[fixed.len - 2] = opcode;
    return buf[0..fixed.len];
}

const Op = struct { name: []const u8, opcode: u8 };

const bin_ops32 = [_]Op{
    .{ .name = "f32.min", .opcode = 0x96 },
    .{ .name = "f32.max", .opcode = 0x97 },
    .{ .name = "f32.copysign", .opcode = 0x98 },
};
const bin_ops64 = [_]Op{
    .{ .name = "f64.min", .opcode = 0xA4 },
    .{ .name = "f64.max", .opcode = 0xA5 },
    .{ .name = "f64.copysign", .opcode = 0xA6 },
};
const un_ops32 = [_]Op{
    .{ .name = "f32.abs", .opcode = 0x8B },
    .{ .name = "f32.neg", .opcode = 0x8C },
    .{ .name = "f32.ceil", .opcode = 0x8D },
    .{ .name = "f32.floor", .opcode = 0x8E },
    .{ .name = "f32.trunc", .opcode = 0x8F },
    .{ .name = "f32.nearest", .opcode = 0x90 },
    .{ .name = "f32.sqrt", .opcode = 0x91 },
};
const un_ops64 = [_]Op{
    .{ .name = "f64.abs", .opcode = 0x99 },
    .{ .name = "f64.neg", .opcode = 0x9A },
    .{ .name = "f64.ceil", .opcode = 0x9B },
    .{ .name = "f64.floor", .opcode = 0x9C },
    .{ .name = "f64.trunc", .opcode = 0x9D },
    .{ .name = "f64.nearest", .opcode = 0x9E },
    .{ .name = "f64.sqrt", .opcode = 0x9F },
};
const cmp_ops32 = [_]Op{
    .{ .name = "f32.eq", .opcode = 0x5B },
    .{ .name = "f32.ne", .opcode = 0x5C },
    .{ .name = "f32.lt", .opcode = 0x5D },
    .{ .name = "f32.gt", .opcode = 0x5E },
    .{ .name = "f32.le", .opcode = 0x5F },
    .{ .name = "f32.ge", .opcode = 0x60 },
};
const cmp_ops64 = [_]Op{
    .{ .name = "f64.eq", .opcode = 0x61 },
    .{ .name = "f64.ne", .opcode = 0x62 },
    .{ .name = "f64.lt", .opcode = 0x63 },
    .{ .name = "f64.gt", .opcode = 0x64 },
    .{ .name = "f64.le", .opcode = 0x65 },
    .{ .name = "f64.ge", .opcode = 0x66 },
};

const qnan64: f64 = @bitCast(@as(u64, 0x7FF8_0000_0000_0000));
const snan64: f64 = @bitCast(@as(u64, 0x7FF0_0000_0000_0001));
const nqnan64: f64 = @bitCast(@as(u64, 0xFFF8_0000_0000_0001));
const inf64: f64 = std.math.inf(f64);

const pairs64 = [_][2]f64{
    .{ 0.0, -0.0 },       .{ -0.0, 0.0 },      .{ -0.0, -0.0 },   .{ 1.5, 2.5 },
    .{ 2.5, 1.5 },        .{ -5.0, 7.0 },      .{ 2.0, 2.0 },     .{ qnan64, 3.0 },
    .{ 3.0, qnan64 },     .{ snan64, -2.0 },   .{ -2.0, snan64 }, .{ qnan64, qnan64 },
    .{ inf64, 1e308 },    .{ -inf64, -1e308 }, .{ inf64, inf64 }, .{ nqnan64, -inf64 },
    .{ 5e-324, -5e-324 }, .{ -7.25, -7.5 },
};

const vals64 = [_]f64{
    -0.0,   0.0,   -1.5,               1.5,                 0.5,  -0.5,   2.5,    -2.5,  3.5,    -3.5,
    4.0,    -1.0,  -4.0,               0.1,                 -0.1, qnan64, snan64, inf64, -inf64, 1e308,
    5e-324, -7.25, 4503599627370496.0, -4503599627370496.0,
};

const qnan32: f32 = @bitCast(@as(u32, 0x7FC0_0000));
const snan32: f32 = @bitCast(@as(u32, 0x7F80_0001));
const nqnan32: f32 = @bitCast(@as(u32, 0xFFC0_0001));
const inf32: f32 = std.math.inf(f32);

const pairs32 = [_][2]f32{
    .{ 0.0, -0.0 },     .{ -0.0, 0.0 },       .{ 1.5, 2.5 },        .{ 2.5, 1.5 },
    .{ -5.0, 7.0 },     .{ qnan32, 3.0 },     .{ 3.0, snan32 },     .{ qnan32, qnan32 },
    .{ inf32, 3.4e38 }, .{ -inf32, -3.4e38 }, .{ nqnan32, -inf32 }, .{ 2.0, 2.0 },
};

const vals32 = [_]f32{
    -0.0,   0.0,    -1.5,  1.5,    0.5,  -0.5,  2.5,   -2.5, 4.0,  -1.0,
    qnan32, snan32, inf32, -inf32, 1e38, 1e-45, -7.25, 0.1,  -0.1,
};

fn argWord(comptime T: type, v: T) i64 {
    return switch (T) {
        f32 => @as(i64, @as(u32, @bitCast(v))),
        f64 => @as(i64, @bitCast(@as(u64, @bitCast(v)))),
        else => unreachable,
    };
}

fn checkBin(allocator: std.mem.Allocator, comptime T: type, ops: []const Op, pairs: []const [2]T, param_ty: u8, result_ty: u8, mask: u64) !usize {
    var divergences: usize = 0;
    var buf: [64]u8 = undefined;
    for (ops) |op| {
        const wasm = buildBinModule(&buf, param_ty, result_ty, op.opcode);
        var interp = try Interp.init(allocator, wasm);
        defer interp.deinit(allocator);
        var aotm = try AotMod.init(allocator, wasm);
        defer aotm.deinit(allocator);
        for (pairs) |pair| {
            const oracle = interp.run(allocator, "f", &.{
                if (T == f32) Value{ .f32 = pair[0] } else Value{ .f64 = pair[0] },
                if (T == f32) Value{ .f32 = pair[1] } else Value{ .f64 = pair[1] },
            });
            const got = aotm.invoke("f", &.{ argWord(T, pair[0]), argWord(T, pair[1]) });
            if (oracle.trapped != got.trapped or (oracle.bits & mask) != (got.bits & mask)) {
                divergences += 1;
                std.debug.print("divergence {s} ({d}, {d}): oracle trapped={} bits={x}; aot trapped={} bits={x}\n", .{
                    op.name, pair[0], pair[1], oracle.trapped, oracle.bits & mask, got.trapped, got.bits & mask,
                });
            }
        }
    }
    return divergences;
}

fn checkUn(allocator: std.mem.Allocator, comptime T: type, ops: []const Op, vals: []const T, param_ty: u8, mask: u64) !usize {
    var divergences: usize = 0;
    var buf: [64]u8 = undefined;
    for (ops) |op| {
        const wasm = buildUnModule(&buf, param_ty, op.opcode);
        var interp = try Interp.init(allocator, wasm);
        defer interp.deinit(allocator);
        var aotm = try AotMod.init(allocator, wasm);
        defer aotm.deinit(allocator);
        for (vals) |v| {
            const oracle = interp.run(allocator, "f", &.{
                if (T == f32) Value{ .f32 = v } else Value{ .f64 = v },
            });
            const got = aotm.invoke("f", &.{argWord(T, v)});
            if (oracle.trapped != got.trapped or (oracle.bits & mask) != (got.bits & mask)) {
                divergences += 1;
                std.debug.print("divergence {s} ({d}): oracle trapped={} bits={x}; aot trapped={} bits={x}\n", .{
                    op.name, v, oracle.trapped, oracle.bits & mask, got.trapped, got.bits & mask,
                });
            }
        }
    }
    return divergences;
}

test "aot float binary semantics f64" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const d = try checkBin(allocator, f64, &bin_ops64, &pairs64, 0x7c, 0x7c, ~@as(u64, 0));
    try std.testing.expectEqual(@as(usize, 0), d);
}

test "aot float binary semantics f32" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const d = try checkBin(allocator, f32, &bin_ops32, &pairs32, 0x7d, 0x7d, 0xffff_ffff);
    try std.testing.expectEqual(@as(usize, 0), d);
}

test "aot float unary semantics f64" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const d = try checkUn(allocator, f64, &un_ops64, &vals64, 0x7c, ~@as(u64, 0));
    try std.testing.expectEqual(@as(usize, 0), d);
}

test "aot float unary semantics f32" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const d = try checkUn(allocator, f32, &un_ops32, &vals32, 0x7d, 0xffff_ffff);
    try std.testing.expectEqual(@as(usize, 0), d);
}

test "aot float comparison semantics f64" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const d = try checkBin(allocator, f64, &cmp_ops64, &pairs64, 0x7c, 0x7f, 0xffff_ffff);
    try std.testing.expectEqual(@as(usize, 0), d);
}

test "aot float comparison semantics f32" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const d = try checkBin(allocator, f32, &cmp_ops32, &pairs32, 0x7d, 0x7f, 0xffff_ffff);
    try std.testing.expectEqual(@as(usize, 0), d);
}
