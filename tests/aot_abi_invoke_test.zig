// Entry-contract tests for the naive AOT host entry (invoke and
// invokeWithContext).
//
// Compiled wasm functions receive their parameters under the native
// ABI: integer parameters in general-purpose registers, float
// parameters in floating-point registers, the two sequences advancing
// independently, with overflow arguments on the stack in parameter
// order; a float result leaves in the first floating-point register.
// The naive entry takes raw 64-bit words, so it must classify each
// word by the function signature and place it where the compiled
// prologue reads it. These tests pin that placement with identity
// functions (each returns one chosen parameter, so a misplaced word
// shows up as the wrong parameter's bits) and with the float
// arithmetic that used to return garbage through this entry.
//
// Expected values are literals of the test itself (IEEE bit patterns
// produced by Zig from float literals), never values produced by the
// engine under test.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const aot = zygos.aot;

const arch_ok = builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64;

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
};

// Minimal wasm module builder: types, functions, exports and code
// sections assembled with LEB128 lengths, no locals anywhere.
const Builder = struct {
    buf: [8192]u8 = undefined,
    len: usize = 0,

    fn byte(self: *Builder, x: u8) void {
        self.buf[self.len] = x;
        self.len += 1;
    }
    fn bytes(self: *Builder, xs: []const u8) void {
        @memcpy(self.buf[self.len..][0..xs.len], xs);
        self.len += xs.len;
    }
    fn leb(self: *Builder, v: usize) void {
        var x = v;
        while (true) {
            var b: u8 = @truncate(x);
            x >>= 7;
            if (x != 0) b |= 0x80;
            self.byte(b);
            if (x == 0) break;
        }
    }
    fn section(self: *Builder, id: u8, payload: []const u8) void {
        self.byte(id);
        self.leb(payload.len);
        self.bytes(payload);
    }
    fn written(self: *const Builder) []const u8 {
        return self.buf[0..self.len];
    }
};

const I32: u8 = 0x7F;
const I64: u8 = 0x7E;
const F32: u8 = 0x7D;
const F64: u8 = 0x7C;

const FuncDef = struct {
    name: []const u8,
    params: []const u8,
    results: []const u8,
    body: []const u8, // instructions, without the trailing end opcode
};

const funcs = [_]FuncDef{
    .{ .name = "f64_add", .params = &.{ F64, F64 }, .results = &.{F64}, .body = &.{ 0x20, 0x00, 0x20, 0x01, 0xA0 } },
    .{ .name = "f32_add", .params = &.{ F32, F32 }, .results = &.{F32}, .body = &.{ 0x20, 0x00, 0x20, 0x01, 0x92 } },
    .{ .name = "id_f64", .params = &.{F64}, .results = &.{F64}, .body = &.{ 0x20, 0x0 } },
    .{ .name = "id_f32", .params = &.{F32}, .results = &.{F32}, .body = &.{ 0x20, 0x0 } },
    .{ .name = "pick_f64_2nd", .params = &.{ I64, F64 }, .results = &.{F64}, .body = &.{ 0x20, 0x1 } },
    .{ .name = "pick_i64_2nd", .params = &.{ F64, I64 }, .results = &.{I64}, .body = &.{ 0x20, 0x1 } },
    .{ .name = "pick_i64_3rd", .params = &.{ F64, F64, I64 }, .results = &.{I64}, .body = &.{ 0x20, 0x2 } },
    .{ .name = "pick_f32_2nd", .params = &.{ I32, F32 }, .results = &.{F32}, .body = &.{ 0x20, 0x1 } },
    .{ .name = "pick_4th", .params = &.{ I64, F64, I64, F64 }, .results = &.{F64}, .body = &.{ 0x20, 0x3 } },
    .{ .name = "mix_add", .params = &.{ F64, I64, F64 }, .results = &.{F64}, .body = &.{ 0x20, 0x00, 0x20, 0x02, 0xA0 } },
    .{ .name = "pick_6th", .params = &.{ I64, I64, I64, I64, I64, I64 }, .results = &.{I64}, .body = &.{ 0x20, 0x5 } },
    .{ .name = "pick_9th", .params = &.{ F64, F64, F64, F64, F64, F64, F64, F64, F64 }, .results = &.{F64}, .body = &.{ 0x20, 0x8 } },
};

fn buildModule() Builder {
    var out = Builder{};
    out.bytes(&.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });

    var types_b = Builder{};
    types_b.leb(funcs.len);
    for (funcs) |f| {
        types_b.byte(0x60);
        types_b.leb(f.params.len);
        types_b.bytes(f.params);
        types_b.leb(f.results.len);
        types_b.bytes(f.results);
    }
    out.section(1, types_b.written());

    var funcs_b = Builder{};
    funcs_b.leb(funcs.len);
    for (funcs, 0..) |_, i| funcs_b.leb(i); // one type per function, same order
    out.section(3, funcs_b.written());

    var exports_b = Builder{};
    exports_b.leb(funcs.len);
    for (funcs, 0..) |f, i| {
        exports_b.leb(f.name.len);
        exports_b.bytes(f.name);
        exports_b.byte(0x00);
        exports_b.leb(i);
    }
    out.section(7, exports_b.written());

    var code_b = Builder{};
    code_b.leb(funcs.len);
    for (funcs) |f| {
        var body = Builder{};
        body.leb(0); // no local groups
        body.bytes(f.body);
        body.byte(0x0B); // end
        code_b.leb(body.len);
        code_b.bytes(body.written());
    }
    out.section(10, code_b.written());
    return out;
}

fn f64bits(v: f64) i64 {
    return @bitCast(v);
}
fn f32bits(v: f32) i64 {
    return @as(u32, @bitCast(v));
}

fn expectInvoke(aotm: *AotMod, name: []const u8, args: []const i64, expected: i64) !void {
    const got = try aotm.inst.invoke(aotm.idx(name), args);
    if (got != expected) {
        std.debug.print("invoke {s}: expected bits {x}, got bits {x}\n", .{ name, @as(u64, @bitCast(expected)), @as(u64, @bitCast(got)) });
    }
    try std.testing.expectEqual(expected, got);
}

test "aot invoke delivers float arguments and results" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const module = buildModule();
    var aotm = try AotMod.init(allocator, module.written());
    defer aotm.deinit(allocator);

    // The case the derivation measured returning the second operand's
    // bits: f64.add(2.5, 1.5) must be 4.0.
    try expectInvoke(aotm, "f64_add", &.{ f64bits(2.5), f64bits(1.5) }, f64bits(4.0));
    try expectInvoke(aotm, "f64_add", &.{ f64bits(-1.25), f64bits(0.25) }, f64bits(-1.0));
    try expectInvoke(aotm, "f32_add", &.{ f32bits(1.5), f32bits(2.5) }, f32bits(4.0));
    try expectInvoke(aotm, "id_f64", &.{f64bits(-0.5)}, f64bits(-0.5));
    try expectInvoke(aotm, "id_f32", &.{f32bits(-2.5)}, f32bits(-2.5));

    // The same delivery through invokeWithContext with an explicit
    // context pointer.
    const r = try aotm.inst.invokeWithContext(&aotm.inst.default_vmctx, aotm.idx("f64_add"), &.{ f64bits(10.5), f64bits(0.5) });
    try std.testing.expectEqual(f64bits(11.0), r);
}

test "aot invoke marshals mixed signatures by independent sequences" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const module = buildModule();
    var aotm = try AotMod.init(allocator, module.written());
    defer aotm.deinit(allocator);

    // An integer before a float does not consume a float slot, and a
    // float before an integer does not consume an integer slot.
    try expectInvoke(aotm, "pick_f64_2nd", &.{ 0x0DEADBEEF, f64bits(3.25) }, f64bits(3.25));
    try expectInvoke(aotm, "pick_i64_2nd", &.{ f64bits(9.5), 0x1122334455667788 }, 0x1122334455667788);
    try expectInvoke(aotm, "pick_i64_3rd", &.{ f64bits(1.5), f64bits(2.5), -777 }, -777);
    try expectInvoke(aotm, "pick_f32_2nd", &.{ 12345, f32bits(6.5) }, f32bits(6.5));
    try expectInvoke(aotm, "pick_4th", &.{ 111, f64bits(2.0), 222, f64bits(7.25) }, f64bits(7.25));
    // Two float parameters separated by an integer still land in the
    // first two float slots, in order.
    try expectInvoke(aotm, "mix_add", &.{ f64bits(1.25), 999, f64bits(2.75) }, f64bits(4.0));
}

test "aot invoke delivers register-overflow arguments on the stack" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const module = buildModule();
    var aotm = try AotMod.init(allocator, module.written());
    defer aotm.deinit(allocator);

    // The sixth integer parameter is the first stack parameter on
    // both native ABIs this entry serves (five integer registers
    // follow the context pointer under SysV; AAPCS64 has seven, so
    // this case is a register case there and a stack case here --
    // either way the word must arrive).
    try expectInvoke(aotm, "pick_6th", &.{ 10, 20, 30, 40, 50, 60 }, 60);
    // The ninth float parameter overflows the eight float registers
    // onto the stack on both ABIs.
    try expectInvoke(aotm, "pick_9th", &.{
        f64bits(1.0), f64bits(2.0), f64bits(3.0), f64bits(4.0), f64bits(5.0),
        f64bits(6.0), f64bits(7.0), f64bits(8.0), f64bits(9.0),
    }, f64bits(9.0));
}
