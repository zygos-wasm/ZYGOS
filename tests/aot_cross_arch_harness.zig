// Shared harness for the cross-architecture AOT battery.
// Runs each hand-assembled module through the interpreter oracle and the
// host native AOT backend, comparing trap status and masked result bits.
// Typed C-ABI calls arm the same setjmp trap guard as AotInstance.invoke.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const aot = zygos.aot;
const Value = zygos.types.Value;

pub const is_a64 = builtin.cpu.arch == .aarch64;
pub const arch_ok = is_a64 or builtin.cpu.arch == .x86_64;

pub const Outcome = struct { trapped: bool = false, bits: u64 = 0 };

pub fn valueBits(v: Value) u64 {
    return switch (v) {
        .i32 => |x| @as(u32, @bitCast(x)),
        .i64 => |x| @bitCast(x),
        .f32 => |x| @as(u32, @bitCast(x)),
        .f64 => |x| @bitCast(x),
        else => 0,
    };
}

pub const Interp = struct {
    mod: zygos.module.Module,
    store: zygos.vm.Store,
    linker: zygos.Linker,
    inst: *zygos.vm.Instance,

    pub fn init(allocator: std.mem.Allocator, wasm: []const u8) !*Interp {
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
    pub fn deinit(self: *Interp, allocator: std.mem.Allocator) void {
        self.inst.deinit();
        self.linker.deinit();
        self.store.deinit();
        self.mod.deinit();
        allocator.destroy(self);
    }
    pub fn run(self: *Interp, allocator: std.mem.Allocator, name: []const u8, args: []const Value) Outcome {
        const res = self.inst.invokeFunctionName(allocator, &self.store, name, args) catch return .{ .trapped = true };
        defer allocator.free(res);
        if (res.len == 0) return .{};
        return .{ .bits = valueBits(res[0]) };
    }
};

pub const AotMod = struct {
    mod: zygos.module.Module,
    inst: aot.AotInstance,

    pub fn init(allocator: std.mem.Allocator, wasm: []const u8) !*AotMod {
        const self = try allocator.create(AotMod);
        errdefer allocator.destroy(self);
        var dec = zygos.Decoder.init(wasm);
        self.mod = try dec.decode(allocator);
        errdefer self.mod.deinit();
        self.inst = try zygos.compileModule(allocator, &self.mod);
        return self;
    }
    pub fn deinit(self: *AotMod, allocator: std.mem.Allocator) void {
        self.inst.deinit();
        self.mod.deinit();
        allocator.destroy(self);
    }
    pub fn idx(self: *const AotMod, name: []const u8) u32 {
        for (self.mod.exports) |exp| {
            if (exp.desc == .func and std.mem.eql(u8, exp.name, name)) return exp.desc.func;
        }
        unreachable;
    }
    pub fn invoke(self: *AotMod, name: []const u8, args: []const i64) Outcome {
        const r = self.inst.invoke(self.idx(name), args) catch return .{ .trapped = true };
        return .{ .bits = @bitCast(r) };
    }
    pub fn invokeCtx(self: *AotMod, vmctx: *aot.VmContext, name: []const u8, args: []const i64) Outcome {
        const r = self.inst.invokeWithContext(vmctx, self.idx(name), args) catch return .{ .trapped = true };
        return .{ .bits = @bitCast(r) };
    }
    pub fn typed(self: *AotMod, vmctx: *aot.VmContext, name: []const u8, comptime F: type, args: anytype) Outcome {
        const traps = zygos.vm.traps_mod;
        const local = self.idx(name) - self.inst.imported_funcs;
        const fptr: F = @ptrCast(@alignCast(self.inst.memory.ptr + self.inst.function_offsets[local]));
        traps.enforceMonotonicRoundingMode();
        const prev_buf = traps.active_jmp_buf;
        const prev_armed = aot.is_trap_jmp_armed;
        const prev_err = traps.pending_trap_error;
        traps.pending_trap_error = null;
        defer {
            traps.active_jmp_buf = prev_buf;
            aot.is_trap_jmp_armed = prev_armed;
            traps.pending_trap_error = prev_err;
        }
        aot.is_trap_jmp_armed = true;
        const code = traps.zygosSetJmp(&traps.active_jmp_buf);
        if (code != 0) return .{ .trapped = true };
        const r = @call(.auto, fptr, .{vmctx} ++ args);
        return .{ .bits = retBits(r) };
    }
};

pub fn retBits(r: anytype) u64 {
    const T = @TypeOf(r);
    if (T == void) return 0;
    if (T == f64) return @bitCast(r);
    if (T == f32) return @as(u32, @bitCast(r));
    if (T == i64) return @bitCast(r);
    if (T == i32) return @as(u32, @bitCast(r));
    unreachable;
}

pub fn expectOutcome(case_name: []const u8, exp: Outcome, got: Outcome, mask: u64) !void {
    if (exp.trapped != got.trapped or (!exp.trapped and (exp.bits & mask) != (got.bits & mask))) {
        std.debug.print("case {s}: oracle trapped={} bits=0x{x}; aot trapped={} bits=0x{x}\n", .{ case_name, exp.trapped, exp.bits, got.trapped, got.bits });
        return error.OutcomeMismatch;
    }
}

pub const M64: u64 = 0xFFFF_FFFF_FFFF_FFFF;
pub const M32: u64 = 0xFFFF_FFFF;

pub fn vi32(x: i32) Value {
    return .{ .i32 = x };
}
pub fn vi64(x: i64) Value {
    return .{ .i64 = x };
}
pub fn vf32(x: f32) Value {
    return .{ .f32 = x };
}
pub fn vf64(x: f64) Value {
    return .{ .f64 = x };
}
