// Integer comparison semantics for the native AOT backend.
//
// Each binary integer comparison (i32 and i64, signed and unsigned) is
// compiled twice over the same single-function module: once by the
// interpreter, which is the oracle, and once by the native AOT backend
// of the host architecture. The two results must agree on operand pairs
// chosen to discriminate the predicates: strictly less, equal, strictly
// greater, sign crossings, and the extremes of the width. A swapped
// condition code in the emitter (le computing ge, for instance) still
// agrees on every equality case and flips every strict case, so the
// strict pairs are the ones that carry the assertion.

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

// Builds (module (func (export "f") (param t t) (result i32)
//   local.get 0, local.get 1, opcode)) for param_ty 0x7f (i32) or
// 0x7e (i64) into buf and returns the module bytes.
fn buildCmpModule(buf: []u8, param_ty: u8, opcode: u8) []const u8 {
    const fixed = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // magic, version
        0x01, 0x07, 0x01, 0x60, 0x02, 0x00, 0x00, 0x01, 0x7f, // type section; param bytes patched below
        0x03, 0x02, 0x01, 0x00, // function section
        0x07, 0x05, 0x01, 0x01, 'f', 0x00, 0x00, // export "f" -> func 0
        0x0a, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x00, 0x0b, // code section; opcode patched below
    };
    @memcpy(buf[0..fixed.len], &fixed);
    buf[13] = param_ty;
    buf[14] = param_ty;
    buf[fixed.len - 2] = opcode;
    return buf[0..fixed.len];
}

const Op = struct { name: []const u8, opcode: u8 };

const ops32 = [_]Op{
    .{ .name = "i32.eq", .opcode = 0x46 },
    .{ .name = "i32.ne", .opcode = 0x47 },
    .{ .name = "i32.lt_s", .opcode = 0x48 },
    .{ .name = "i32.lt_u", .opcode = 0x49 },
    .{ .name = "i32.gt_s", .opcode = 0x4A },
    .{ .name = "i32.gt_u", .opcode = 0x4B },
    .{ .name = "i32.le_s", .opcode = 0x4C },
    .{ .name = "i32.le_u", .opcode = 0x4D },
    .{ .name = "i32.ge_s", .opcode = 0x4E },
    .{ .name = "i32.ge_u", .opcode = 0x4F },
};

const ops64 = [_]Op{
    .{ .name = "i64.eq", .opcode = 0x51 },
    .{ .name = "i64.ne", .opcode = 0x52 },
    .{ .name = "i64.lt_s", .opcode = 0x53 },
    .{ .name = "i64.lt_u", .opcode = 0x54 },
    .{ .name = "i64.gt_s", .opcode = 0x55 },
    .{ .name = "i64.gt_u", .opcode = 0x56 },
    .{ .name = "i64.le_s", .opcode = 0x57 },
    .{ .name = "i64.le_u", .opcode = 0x58 },
    .{ .name = "i64.ge_s", .opcode = 0x59 },
    .{ .name = "i64.ge_u", .opcode = 0x5A },
};

const pairs32 = [_][2]i32{
    .{ 0, 0 },
    .{ 2, 5 },
    .{ 5, 2 },
    .{ 5, 5 },
    .{ -1, 1 },
    .{ 1, -1 },
    .{ -1, -2 },
    .{ -2, -1 },
    .{ 0, -1 },
    .{ -1, 0 },
    .{ std.math.maxInt(i32), std.math.minInt(i32) },
    .{ std.math.minInt(i32), std.math.maxInt(i32) },
    .{ std.math.minInt(i32), -1 },
    .{ 1, std.math.maxInt(i32) },
};

const pairs64 = [_][2]i64{
    .{ 0, 0 },
    .{ 2, 5 },
    .{ 5, 2 },
    .{ 5, 5 },
    .{ -1, 1 },
    .{ 1, -1 },
    .{ -1, -2 },
    .{ -2, -1 },
    .{ 0, -1 },
    .{ -1, 0 },
    .{ std.math.maxInt(i64), std.math.minInt(i64) },
    .{ std.math.minInt(i64), std.math.maxInt(i64) },
    .{ std.math.minInt(i64), -1 },
    .{ 1, std.math.maxInt(i64) },
};

fn runWidth(allocator: std.mem.Allocator, comptime T: type, ops: []const Op, pairs: []const [2]T, param_ty: u8) !usize {
    var divergences: usize = 0;
    var buf: [64]u8 = undefined;
    for (ops) |op| {
        const wasm = buildCmpModule(&buf, param_ty, op.opcode);
        var interp = try Interp.init(allocator, wasm);
        defer interp.deinit(allocator);
        var aotm = try AotMod.init(allocator, wasm);
        defer aotm.deinit(allocator);
        var op_divergences: usize = 0;
        for (pairs) |pair| {
            const oracle = interp.run(allocator, "f", &.{
                if (T == i32) Value{ .i32 = pair[0] } else Value{ .i64 = pair[0] },
                if (T == i32) Value{ .i32 = pair[1] } else Value{ .i64 = pair[1] },
            });
            const got = aotm.invoke("f", &.{ @as(i64, pair[0]), @as(i64, pair[1]) });
            const mask: u64 = if (T == i32) 0xffff_ffff else ~@as(u64, 0);
            if (oracle.trapped != got.trapped or (oracle.bits & mask) != (got.bits & mask)) {
                op_divergences += 1;
                std.debug.print("divergence {s} ({d}, {d}): oracle trapped={} bits={d}; aot trapped={} bits={d}\n", .{
                    op.name, pair[0], pair[1], oracle.trapped, oracle.bits & mask, got.trapped, got.bits & mask,
                });
            }
        }
        if (op_divergences > 0) {
            std.debug.print("{s}: {d} divergences over {d} pairs\n", .{ op.name, op_divergences, pairs.len });
        }
        divergences += op_divergences;
    }
    return divergences;
}

test "aot integer comparison semantics i32" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const divergences = try runWidth(allocator, i32, &ops32, &pairs32, 0x7f);
    try std.testing.expectEqual(@as(usize, 0), divergences);
}

test "aot integer comparison semantics i64" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const divergences = try runWidth(allocator, i64, &ops64, &pairs64, 0x7e);
    try std.testing.expectEqual(@as(usize, 0), divergences);
}
