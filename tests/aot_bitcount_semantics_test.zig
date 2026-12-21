// Bit-count semantics for the native AOT backend.
//
// The six integer bit-count operations -- clz, ctz and popcnt for i32
// and i64 -- are compiled over single-function modules and run twice:
// once by the interpreter, which is the oracle, and once by the native
// AOT backend of the host architecture. The two results must agree on
// inputs chosen to discriminate the semantics the spec pins down: a
// zero operand counts the full bit width of the type (the case BSR and
// BSF leave undefined), the count runs over exactly the type width
// even though an i32 travels in a 64-bit slot whose upper half is not
// part of the value (an i32 parameter arrives with the caller's bits
// above bit 31, and i32.const sign-extends its slot), and every single
// bit position and run boundary is exercised on both widths.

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

fn writeSleb(buf: []u8, value: i64) usize {
    var i: usize = 0;
    var v = value;
    while (true) {
        const byte: u8 = @as(u8, @truncate(@as(u64, @bitCast(v)))) & 0x7f;
        v >>= 7;
        const sign_set = (byte & 0x40) != 0;
        const done = (v == 0 and !sign_set) or (v == -1 and sign_set);
        buf[i] = if (done) byte else byte | 0x80;
        i += 1;
        if (done) return i;
    }
}

// Builds (module (func (export "f") (result t)
//   t.const value, opcode)) into buf. The constant reaches the
// operation over the operand stack, where an i32.const occupies a
// sign-extended 64-bit slot.
fn buildConstModule(buf: []u8, result_ty: u8, const_opcode: u8, value: i64, opcode: u8) []const u8 {
    var leb: [10]u8 = undefined;
    const leb_len = writeSleb(&leb, value);
    const head = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // magic, version
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, result_ty, // type section: () -> t
        0x03, 0x02, 0x01, 0x00, // function section
        0x07, 0x05, 0x01, 0x01, 'f', 0x00, 0x00, // export "f" -> func 0
        0x0a, // code section; size patched below
    };
    var n: usize = 0;
    @memcpy(buf[n..][0..head.len], &head);
    n += head.len;
    buf[n] = @intCast(2 + 1 + 1 + leb_len + 1 + 1); // count + body size + body
    n += 1;
    buf[n] = 0x01; // one function body
    n += 1;
    buf[n] = @intCast(1 + 1 + leb_len + 1 + 1); // body: locals, const, leb, op, end
    n += 1;
    buf[n] = 0x00; // no locals
    n += 1;
    buf[n] = const_opcode;
    n += 1;
    @memcpy(buf[n..][0..leb_len], leb[0..leb_len]);
    n += leb_len;
    buf[n] = opcode;
    n += 1;
    buf[n] = 0x0b;
    n += 1;
    return buf[0..n];
}

const Op = struct { name: []const u8, opcode: u8 };

const ops32 = [_]Op{
    .{ .name = "i32.clz", .opcode = 0x67 },
    .{ .name = "i32.ctz", .opcode = 0x68 },
    .{ .name = "i32.popcnt", .opcode = 0x69 },
};
const ops64 = [_]Op{
    .{ .name = "i64.clz", .opcode = 0x79 },
    .{ .name = "i64.ctz", .opcode = 0x7A },
    .{ .name = "i64.popcnt", .opcode = 0x7B },
};

const fixed32 = [_]u32{
    0x0000_0000, 0x0000_0001, 0x0000_0002, 0x0000_0003, 0x0000_0005, 0x0000_0010,
    0x0000_8000, 0x0001_0000, 0x0000_ffff, 0xffff_0000, 0x00ff_ffff, 0xffff_ff00,
    0x7fff_ffff, 0x8000_0000, 0x8000_0001, 0xffff_ffff, 0xffff_fffe, 0xaaaa_aaaa,
    0x5555_5555, 0x0f0f_0f0f, 0xf0f0_f0f0, 0x0001_0001, 0x1234_5678, 0xdead_beef,
};

const fixed64 = [_]u64{
    0x0000_0000_0000_0000, 0x0000_0000_0000_0001, 0x0000_0000_0000_0002, 0x0000_0000_0000_0003,
    0x0000_0000_0000_0005, 0x0000_0000_0000_0010, 0x0000_0000_0000_8000, 0x0000_0000_0001_0000,
    0x0000_0000_ffff_ffff, 0x0000_0001_0000_0000, 0xffff_ffff_0000_0000, 0x0000_00ff_ffff_ffff,
    0x00ff_ffff_ffff_ffff, 0x7fff_ffff_ffff_ffff, 0x8000_0000_0000_0000, 0x8000_0000_0000_0001,
    0xffff_ffff_ffff_ffff, 0xffff_ffff_ffff_fffe, 0xaaaa_aaaa_aaaa_aaaa, 0x5555_5555_5555_5555,
    0x0123_4567_89ab_cdef, 0xfedc_ba98_7654_3210,
};

const consts32 = [_]i32{
    0,        1,         -1,         2,           -2,        65535,      -65536, 2147483647, -2147483648,
    15728640, -16777216, 1431655765, -1431655766, 252645135, -252645136,
};

const consts64 = [_]i64{
    0,                    1,                    -1,                    2,                      -2,                    4294967295,             -4294967296, 2147483648, -2147483648,
    std.math.maxInt(i64), std.math.minInt(i64), 0x0123_4567_89ab_cdef, -0x0123_4567_89ab_cdef, 0x5555_5555_5555_5555, -0x5555_5555_5555_5555,
};

fn reportDivergence(op: Op, arg: u64, oracle: Outcome, got: Outcome, mask: u64) void {
    std.debug.print("divergence {s} (0x{x}): oracle trapped={} bits=0x{x}; aot trapped={} bits=0x{x}\n", .{
        op.name, arg, oracle.trapped, oracle.bits & mask, got.trapped, got.bits & mask,
    });
}

fn checkValue32(allocator: std.mem.Allocator, interp: *Interp, aotm: *AotMod, op: Op, v: u32) usize {
    const oracle = interp.run(allocator, "f", &.{Value{ .i32 = @bitCast(v) }});
    var divergences: usize = 0;
    // An i32 parameter is delivered as an i64 word; both the
    // zero-extended and the sign-extended word denote the same value
    // and must produce the oracle's result.
    const deliveries = [_]i64{ @as(i64, v), @as(i64, @as(i32, @bitCast(v))) };
    for (deliveries) |word| {
        const got = aotm.invoke("f", &.{word});
        if (oracle.trapped != got.trapped or (oracle.bits & 0xffff_ffff) != (got.bits & 0xffff_ffff)) {
            divergences += 1;
            reportDivergence(op, v, oracle, got, 0xffff_ffff);
        }
    }
    return divergences;
}

fn checkUn32(allocator: std.mem.Allocator, ops: []const Op, vals: []const u32) !usize {
    var divergences: usize = 0;
    var buf: [64]u8 = undefined;
    for (ops) |op| {
        const wasm = buildUnModule(&buf, 0x7f, op.opcode);
        var interp = try Interp.init(allocator, wasm);
        defer interp.deinit(allocator);
        var aotm = try AotMod.init(allocator, wasm);
        defer aotm.deinit(allocator);
        for (vals) |v| {
            divergences += checkValue32(allocator, interp, aotm, op, v);
        }
        // Every single-bit value, every low run of ones and every
        // high run of ones: the boundaries of all three counts.
        for (0..32) |k| {
            const bit: u32 = @as(u32, 1) << @intCast(k);
            divergences += checkValue32(allocator, interp, aotm, op, bit);
            const low: u32 = @truncate((@as(u64, 1) << @intCast(k + 1)) - 1);
            divergences += checkValue32(allocator, interp, aotm, op, low);
            divergences += checkValue32(allocator, interp, aotm, op, ~low);
        }
    }
    return divergences;
}

fn checkValue64(allocator: std.mem.Allocator, interp: *Interp, aotm: *AotMod, op: Op, v: u64) usize {
    const oracle = interp.run(allocator, "f", &.{Value{ .i64 = @bitCast(v) }});
    const got = aotm.invoke("f", &.{@as(i64, @bitCast(v))});
    if (oracle.trapped != got.trapped or oracle.bits != got.bits) {
        reportDivergence(op, v, oracle, got, ~@as(u64, 0));
        return 1;
    }
    return 0;
}

fn checkUn64(allocator: std.mem.Allocator, ops: []const Op, vals: []const u64) !usize {
    var divergences: usize = 0;
    var buf: [64]u8 = undefined;
    for (ops) |op| {
        const wasm = buildUnModule(&buf, 0x7e, op.opcode);
        var interp = try Interp.init(allocator, wasm);
        defer interp.deinit(allocator);
        var aotm = try AotMod.init(allocator, wasm);
        defer aotm.deinit(allocator);
        for (vals) |v| {
            divergences += checkValue64(allocator, interp, aotm, op, v);
        }
        for (0..64) |k| {
            const bit: u64 = @as(u64, 1) << @intCast(k);
            divergences += checkValue64(allocator, interp, aotm, op, bit);
            const low: u64 = if (k == 63) ~@as(u64, 0) else (@as(u64, 1) << @intCast(k + 1)) - 1;
            divergences += checkValue64(allocator, interp, aotm, op, low);
            divergences += checkValue64(allocator, interp, aotm, op, ~low);
        }
    }
    return divergences;
}

fn checkConst32(allocator: std.mem.Allocator, ops: []const Op, consts: []const i32) !usize {
    var divergences: usize = 0;
    var buf: [64]u8 = undefined;
    for (ops) |op| {
        for (consts) |c| {
            const wasm = buildConstModule(&buf, 0x7f, 0x41, @as(i64, c), op.opcode);
            var interp = try Interp.init(allocator, wasm);
            defer interp.deinit(allocator);
            var aotm = try AotMod.init(allocator, wasm);
            defer aotm.deinit(allocator);
            const oracle = interp.run(allocator, "f", &.{});
            const got = aotm.invoke("f", &.{});
            if (oracle.trapped != got.trapped or (oracle.bits & 0xffff_ffff) != (got.bits & 0xffff_ffff)) {
                divergences += 1;
                reportDivergence(op, @as(u32, @bitCast(c)), oracle, got, 0xffff_ffff);
            }
        }
    }
    return divergences;
}

fn checkConst64(allocator: std.mem.Allocator, ops: []const Op, consts: []const i64) !usize {
    var divergences: usize = 0;
    var buf: [64]u8 = undefined;
    for (ops) |op| {
        for (consts) |c| {
            const wasm = buildConstModule(&buf, 0x7e, 0x42, c, op.opcode);
            var interp = try Interp.init(allocator, wasm);
            defer interp.deinit(allocator);
            var aotm = try AotMod.init(allocator, wasm);
            defer aotm.deinit(allocator);
            const oracle = interp.run(allocator, "f", &.{});
            const got = aotm.invoke("f", &.{});
            if (oracle.trapped != got.trapped or oracle.bits != got.bits) {
                divergences += 1;
                reportDivergence(op, @bitCast(c), oracle, got, ~@as(u64, 0));
            }
        }
    }
    return divergences;
}

// Builds (module (func (export "f") (param t) (result t)
//   local.get 0, clz, block (result t) t.const 1000, br 0, end,
//   add)) into buf. The bit count runs before a block whose branch
// unwinds the machine stack to the depth recorded when the block
// opened, so the shape only computes clz(x) + 1000 if the compiler's
// operand-depth bookkeeping also counts the operation as unary.
fn buildComposedModule(buf: []u8, ty: u8, clz_opcode: u8, const_opcode: u8, add_opcode: u8) []const u8 {
    const fixed = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // magic, version
        0x01, 0x06, 0x01, 0x60, 0x01, 0x00, 0x01, 0x00, // type section; patched below
        0x03, 0x02, 0x01, 0x00, // function section
        0x07, 0x05, 0x01, 0x01, 'f', 0x00, 0x00, // export "f" -> func 0
        0x0a, 0x10, 0x01, 0x0e, 0x00, // code section, one body of 14 bytes
        0x20, 0x00, // local.get 0
        0x00, // clz; patched
        0x02, 0x00, // block; result type patched
        0x00, 0xe8, 0x07, // t.const 1000; opcode patched
        0x0c, 0x00, // br 0
        0x0b, // end block
        0x00, // add; patched
        0x0b, // end func
    };
    @memcpy(buf[0..fixed.len], &fixed);
    buf[13] = ty;
    buf[15] = ty;
    buf[34] = clz_opcode;
    buf[36] = ty;
    buf[37] = const_opcode;
    buf[43] = add_opcode;
    return buf[0..fixed.len];
}

test "aot bitcount composed blocks" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var buf: [64]u8 = undefined;
    var divergences: usize = 0;
    {
        const wasm = buildComposedModule(&buf, 0x7e, 0x79, 0x42, 0x7c);
        var interp = try Interp.init(allocator, wasm);
        defer interp.deinit(allocator);
        var aotm = try AotMod.init(allocator, wasm);
        defer aotm.deinit(allocator);
        const xs = [_]u64{ 0, 1, 2, 12, 0x8000_0000_0000_0000, 0xffff_ffff_ffff_ffff, 0x0000_00f0_0000_0000 };
        for (xs) |x| {
            const oracle = interp.run(allocator, "f", &.{Value{ .i64 = @bitCast(x) }});
            const got = aotm.invoke("f", &.{@as(i64, @bitCast(x))});
            if (oracle.trapped != got.trapped or oracle.bits != got.bits) {
                divergences += 1;
                reportDivergence(.{ .name = "i64.clz composed", .opcode = 0x79 }, x, oracle, got, ~@as(u64, 0));
            }
        }
    }
    {
        const wasm = buildComposedModule(&buf, 0x7f, 0x67, 0x41, 0x6a);
        var interp = try Interp.init(allocator, wasm);
        defer interp.deinit(allocator);
        var aotm = try AotMod.init(allocator, wasm);
        defer aotm.deinit(allocator);
        const xs = [_]u32{ 0, 1, 2, 12, 0x8000_0000, 0xffff_ffff, 0x0000_ffff };
        for (xs) |x| {
            const oracle = interp.run(allocator, "f", &.{Value{ .i32 = @bitCast(x) }});
            const got = aotm.invoke("f", &.{@as(i64, @as(i32, @bitCast(x)))});
            if (oracle.trapped != got.trapped or (oracle.bits & 0xffff_ffff) != (got.bits & 0xffff_ffff)) {
                divergences += 1;
                reportDivergence(.{ .name = "i32.clz composed", .opcode = 0x67 }, x, oracle, got, 0xffff_ffff);
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), divergences);
}

test "aot bitcount semantics i32" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const d = try checkUn32(allocator, &ops32, &fixed32);
    try std.testing.expectEqual(@as(usize, 0), d);
}

test "aot bitcount semantics i64" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const d = try checkUn64(allocator, &ops64, &fixed64);
    try std.testing.expectEqual(@as(usize, 0), d);
}

test "aot bitcount const stack i32" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const d = try checkConst32(allocator, &ops32, &consts32);
    try std.testing.expectEqual(@as(usize, 0), d);
}

test "aot bitcount const stack i64" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const d = try checkConst64(allocator, &ops64, &consts64);
    try std.testing.expectEqual(@as(usize, 0), d);
}
