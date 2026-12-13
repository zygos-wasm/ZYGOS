const std = @import("std");
const build_options = @import("build_options");

pub const is_enabled: bool = !build_options.wasm_freestanding_minimal;

pub const DwarfError = error{
    InvalidFormat,
    UnsupportedVersion,
    OutOfMemory,
    NotImplemented,
    EndOfStream,
    InvalidExpression,
    StackOverflow,
    StackUnderflow,
    MissingFrameBase,
    MissingRegister,
    InvalidMemoryAccess,
};

pub const DwarfOp = struct {
    pub const addr: u8 = 0x03;
    pub const deref: u8 = 0x06;
    pub const const1u: u8 = 0x08;
    pub const const1s: u8 = 0x09;
    pub const const2u: u8 = 0x0a;
    pub const const2s: u8 = 0x0b;
    pub const const4u: u8 = 0x0c;
    pub const const4s: u8 = 0x0d;
    pub const const8u: u8 = 0x0e;
    pub const const8s: u8 = 0x0f;
    pub const constu: u8 = 0x10;
    pub const consts: u8 = 0x11;
    pub const dup: u8 = 0x12;
    pub const drop: u8 = 0x13;
    pub const over: u8 = 0x14;
    pub const swap: u8 = 0x16;
    pub const minus: u8 = 0x1c;
    pub const plus: u8 = 0x22;
    pub const plus_uconst: u8 = 0x23;
    pub const lit0: u8 = 0x30;
    pub const lit31: u8 = 0x4f;
    pub const reg0: u8 = 0x50;
    pub const reg31: u8 = 0x6f;
    pub const breg0: u8 = 0x70;
    pub const breg31: u8 = 0x8f;
    pub const regx: u8 = 0x90;
    pub const fbreg: u8 = 0x91;
    pub const bregx: u8 = 0x92;
    pub const deref_size: u8 = 0x94;
    pub const stack_value: u8 = 0x9f;
};

pub const DwarfLocation = union(enum) {
    address: u64,
    register: u64,
    value: u64,
    empty: void,
};

pub const ExprEvalContext = struct {
    address_size: u8 = 8,
    frame_base: ?u64 = null,
    registers: []const u64 = &.{},
    memory: []const u8 = &.{},
    memory_base: u64 = 0,
    read_memory_fn: ?*const fn (userdata: ?*anyopaque, addr: u64, size: u8) ?u64 = null,
    userdata: ?*anyopaque = null,

    pub fn readMemory(self: ExprEvalContext, addr: u64, size: u8) DwarfError!u64 {
        if (size == 0 or size > 8) return error.InvalidExpression;
        if (self.read_memory_fn) |read_fn| return read_fn(self.userdata, addr, size) orelse error.InvalidMemoryAccess;
        if (addr < self.memory_base) return error.InvalidMemoryAccess;
        const rel = std.math.cast(usize, addr - self.memory_base) orelse return error.InvalidMemoryAccess;
        const end = std.math.add(usize, rel, size) catch return error.InvalidMemoryAccess;
        if (end > self.memory.len) return error.InvalidMemoryAccess;
        var val: u64 = 0;
        for (self.memory[rel..end], 0..) |b, idx| val |= @as(u64, b) << @intCast(idx * 8);
        return val;
    }

    pub fn readRegister(self: ExprEvalContext, reg_idx: u64) DwarfError!u64 {
        const idx = std.math.cast(usize, reg_idx) orelse return error.MissingRegister;
        if (idx >= self.registers.len) return error.MissingRegister;
        return self.registers[idx];
    }
};

pub fn evalExpression(expr: []const u8, ctx: ExprEvalContext) DwarfError!DwarfLocation {
    if (comptime !is_enabled) return .empty;
    if (expr.len == 0) return .empty;
    if (ctx.address_size != 4 and ctx.address_size != 8) return error.InvalidExpression;

    const R = std.Io.Reader;
    var reader = R.fixed(expr);
    var stack: [64]u64 = @splat(0);
    var sp: usize = 0;
    var reg_location: ?u64 = null;
    var is_stack_value = false;

    while (reader.seek < reader.end) {
        const op = R.takeByte(&reader) catch return error.EndOfStream;
        switch (op) {
            DwarfOp.addr => {
                const v = if (ctx.address_size == 8)
                    R.takeInt(&reader, u64, .little) catch return error.EndOfStream
                else
                    @as(u64, R.takeInt(&reader, u32, .little) catch return error.EndOfStream);
                try pushExprVal(&stack, &sp, v);
            },
            DwarfOp.deref => try pushExprVal(&stack, &sp, try ctx.readMemory(try popExprVal(&stack, &sp), ctx.address_size)),
            DwarfOp.deref_size => {
                const sz = R.takeByte(&reader) catch return error.EndOfStream;
                try pushExprVal(&stack, &sp, try ctx.readMemory(try popExprVal(&stack, &sp), sz));
            },
            DwarfOp.const1u => try pushExprVal(&stack, &sp, R.takeByte(&reader) catch return error.EndOfStream),
            DwarfOp.const1s => try pushExprVal(&stack, &sp, @bitCast(@as(i64, R.takeByteSigned(&reader) catch return error.EndOfStream))),
            DwarfOp.const2u => try pushExprVal(&stack, &sp, R.takeInt(&reader, u16, .little) catch return error.EndOfStream),
            DwarfOp.const2s => try pushExprVal(&stack, &sp, @bitCast(@as(i64, R.takeInt(&reader, i16, .little) catch return error.EndOfStream))),
            DwarfOp.const4u => try pushExprVal(&stack, &sp, R.takeInt(&reader, u32, .little) catch return error.EndOfStream),
            DwarfOp.const4s => try pushExprVal(&stack, &sp, @bitCast(@as(i64, R.takeInt(&reader, i32, .little) catch return error.EndOfStream))),
            DwarfOp.const8u => try pushExprVal(&stack, &sp, R.takeInt(&reader, u64, .little) catch return error.EndOfStream),
            DwarfOp.const8s => try pushExprVal(&stack, &sp, @bitCast(R.takeInt(&reader, i64, .little) catch return error.EndOfStream)),
            DwarfOp.constu => try pushExprVal(&stack, &sp, R.takeLeb128(&reader, u64) catch return error.EndOfStream),
            DwarfOp.consts => try pushExprVal(&stack, &sp, @bitCast(R.takeLeb128(&reader, i64) catch return error.EndOfStream)),
            DwarfOp.dup => {
                if (sp == 0) return error.StackUnderflow;
                try pushExprVal(&stack, &sp, stack[sp - 1]);
            },
            DwarfOp.drop => _ = try popExprVal(&stack, &sp),
            DwarfOp.over => {
                if (sp < 2) return error.StackUnderflow;
                try pushExprVal(&stack, &sp, stack[sp - 2]);
            },
            DwarfOp.swap => {
                if (sp < 2) return error.StackUnderflow;
                std.mem.swap(u64, &stack[sp - 1], &stack[sp - 2]);
            },
            DwarfOp.minus => {
                const rhs = try popExprVal(&stack, &sp);
                try pushExprVal(&stack, &sp, (try popExprVal(&stack, &sp)) -% rhs);
            },
            DwarfOp.plus => {
                const rhs = try popExprVal(&stack, &sp);
                try pushExprVal(&stack, &sp, (try popExprVal(&stack, &sp)) +% rhs);
            },
            DwarfOp.plus_uconst => {
                const lhs = try popExprVal(&stack, &sp);
                try pushExprVal(&stack, &sp, lhs +% (R.takeLeb128(&reader, u64) catch return error.EndOfStream));
            },
            DwarfOp.lit0...DwarfOp.lit31 => try pushExprVal(&stack, &sp, op - DwarfOp.lit0),
            DwarfOp.reg0...DwarfOp.reg31 => reg_location = op - DwarfOp.reg0,
            DwarfOp.breg0...DwarfOp.breg31 => {
                const rv = try ctx.readRegister(op - DwarfOp.breg0);
                const off = R.takeLeb128(&reader, i64) catch return error.EndOfStream;
                try pushExprVal(&stack, &sp, @bitCast(@as(i64, @bitCast(rv)) +% off));
            },
            DwarfOp.regx => reg_location = R.takeLeb128(&reader, u64) catch return error.EndOfStream,
            DwarfOp.fbreg => {
                const fb = ctx.frame_base orelse return error.MissingFrameBase;
                const off = R.takeLeb128(&reader, i64) catch return error.EndOfStream;
                try pushExprVal(&stack, &sp, @bitCast(@as(i64, @bitCast(fb)) +% off));
            },
            DwarfOp.bregx => {
                const rv = try ctx.readRegister(R.takeLeb128(&reader, u64) catch return error.EndOfStream);
                const off = R.takeLeb128(&reader, i64) catch return error.EndOfStream;
                try pushExprVal(&stack, &sp, @bitCast(@as(i64, @bitCast(rv)) +% off));
            },
            DwarfOp.stack_value => {
                if (sp == 0) return error.StackUnderflow;
                is_stack_value = true;
            },
            else => return error.InvalidExpression,
        }
    }

    if (reg_location) |reg| return .{ .register = reg };
    if (sp == 0) return .empty;
    if (is_stack_value) return .{ .value = stack[sp - 1] };
    return .{ .address = stack[sp - 1] };
}

pub fn pushExprVal(stack: *[64]u64, sp: *usize, val: u64) DwarfError!void {
    if (sp.* >= stack.len) return error.StackOverflow;
    stack[sp.*] = val;
    sp.* += 1;
}

pub fn popExprVal(stack: *const [64]u64, sp: *usize) DwarfError!u64 {
    if (sp.* == 0) return error.StackUnderflow;
    sp.* -= 1;
    return stack[sp.*];
}
