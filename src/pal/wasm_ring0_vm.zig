const std = @import("std");
const decoder = @import("wasm_ring0_decoder.zig");

pub const WasmValue = decoder.WasmValue;
pub const WasmModule = decoder.WasmModule;
pub const MAX_STACK = decoder.MAX_STACK;
pub const MAX_LOCALS = decoder.MAX_LOCALS;
pub const readVarUint32 = decoder.readVarUint32;
pub const readVarInt32 = decoder.readVarInt32;
pub const readVarUint64 = decoder.readVarUint64;
pub const readVarInt64 = decoder.readVarInt64;

pub const BlockFrame = struct {
    is_loop: bool = false,
    start_pc: usize = 0,
    entry_sp: usize = 0,
    arity: u8 = 0,
};

fn blockTypeArity(mod_opt: ?*const WasmModule, bt: i32, is_loop: bool) u8 {
    if (bt == -0x40) return 0; // 0x40 void blocktype
    if (bt < 0) return if (is_loop) 0 else 1;
    if (mod_opt) |mod| {
        const sig = mod.getTypeSignatureByIndex(@intCast(bt)) catch return 0;
        const cnt = if (is_loop) sig.params else sig.results;
        return @intCast(@min(cnt, 1));
    }
    return 0;
}

fn skipMemArg(body: []const u8, pc: *usize) !void {
    const align_val = try readVarUint32(body, pc);
    _ = try readVarUint32(body, pc);
    if ((align_val & 0x40) != 0) {
        _ = try readVarUint32(body, pc);
    }
}

pub fn skipControlFlow(body: []const u8, pc: *usize, target_closures: u32, stop_at_else_at_top: bool) !bool {
    var depth: u32 = target_closures;
    while (pc.* < body.len) {
        const op = body[pc.*];
        pc.* += 1;
        switch (op) {
            0x02, 0x03, 0x04 => {
                _ = try readVarInt32(body, pc);
                depth += 1;
            },
            0x05 => {
                if (stop_at_else_at_top and depth == 1) {
                    return true;
                }
            },
            0x0B => {
                depth -= 1;
                if (depth == 0) return false;
            },
            0x0C, 0x0D, 0x10, 0x12, 0x14, 0x15, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0xD2 => {
                _ = try readVarUint32(body, pc);
            },
            0x0E => { // br_table
                const count = try readVarUint32(body, pc);
                var i: u64 = 0;
                const total = @as(u64, count) + 1;
                while (i < total) : (i += 1) {
                    _ = try readVarUint32(body, pc);
                }
            },
            0x11, 0x13 => { // call_indirect / return_call_indirect
                _ = try readVarUint32(body, pc);
                _ = try readVarUint32(body, pc);
            },
            0x1C => { // typed select
                const count = try readVarUint32(body, pc);
                if (count > body.len - pc.*) return error.TruncatedSection;
                pc.* += count;
            },
            0x28...0x3E => {
                try skipMemArg(body, pc);
            },
            0x3F, 0x40 => { // memory.size / memory.grow
                _ = try readVarUint32(body, pc);
            },
            0x41 => { // i32.const
                _ = try readVarInt32(body, pc);
            },
            0x42 => { // i64.const
                _ = try readVarInt64(body, pc);
            },
            0x43 => { // f32.const
                if (4 > body.len - pc.*) return error.TruncatedSection;
                pc.* += 4;
            },
            0x44 => { // f64.const
                if (8 > body.len - pc.*) return error.TruncatedSection;
                pc.* += 8;
            },
            0xD0 => { // ref.null
                _ = try readVarInt32(body, pc);
            },
            0xFC => {
                const sub = try readVarUint32(body, pc);
                switch (sub) {
                    0...7 => {},
                    8, 10, 12, 14 => {
                        _ = try readVarUint32(body, pc);
                        _ = try readVarUint32(body, pc);
                    },
                    9, 11, 13, 15, 16, 17 => {
                        _ = try readVarUint32(body, pc);
                    },
                    else => return error.UnsupportedOpcode,
                }
            },
            0xFD => {
                const sub = try readVarUint32(body, pc);
                switch (sub) {
                    0...11, 92, 93 => try skipMemArg(body, pc),
                    12, 13 => {
                        if (16 > body.len - pc.*) return error.TruncatedSection;
                        pc.* += 16;
                    },
                    21...34 => {
                        if (pc.* >= body.len) return error.TruncatedSection;
                        pc.* += 1;
                    },
                    84...91 => {
                        try skipMemArg(body, pc);
                        if (pc.* >= body.len) return error.TruncatedSection;
                        pc.* += 1;
                    },
                    else => {},
                }
            },
            else => {},
        }
    }
    return error.TruncatedSection;
}

pub const WasmVm = struct {
    stack: [MAX_STACK]WasmValue = undefined,
    sp: usize = 0,
    locals: [MAX_LOCALS]WasmValue = undefined,
    locals_count: usize = 0,
    blocks: [32]BlockFrame = undefined,
    block_depth: usize = 0,
    memory: [65536]u8 align(4096) = @splat(0),
    module: ?*const WasmModule = null,
    call_depth: usize = 0,

    pub fn init() WasmVm {
        return .{};
    }

    pub fn push(self: *WasmVm, val: WasmValue) !void {
        if (self.sp >= MAX_STACK) return error.StackOverflow;
        self.stack[self.sp] = val;
        self.sp += 1;
    }

    pub fn pop(self: *WasmVm) !WasmValue {
        if (self.sp == 0) return error.StackUnderflow;
        self.sp -= 1;
        return self.stack[self.sp];
    }

    pub fn popI32(self: *WasmVm) !i32 {
        const val = try self.pop();
        return try val.asI32();
    }

    pub fn executeFunction(self: *WasmVm, body: []const u8, params: []const WasmValue) !WasmValue {
        return self.executeFunctionWithArity(body, params, null);
    }

    fn executeFunctionWithArity(self: *WasmVm, body: []const u8, params: []const WasmValue, expected_results: ?u32) !WasmValue {
        if (params.len > MAX_LOCALS) return error.StackOverflow;
        const base_sp = self.sp;
        var pc: usize = 0;
        self.block_depth = 0;

        const num_local_decls = try readVarUint32(body, &pc);
        self.locals_count = params.len;
        @memcpy(self.locals[0..params.len], params);

        var decl_idx: u32 = 0;
        while (decl_idx < num_local_decls and pc < body.len) : (decl_idx += 1) {
            const count = try readVarUint32(body, &pc);
            if (pc >= body.len) return error.TruncatedSection;
            const val_type = body[pc];
            pc += 1;
            const count_usize = std.math.cast(usize, count) orelse return error.StackOverflow;
            if (count_usize > MAX_LOCALS - self.locals_count) return error.StackOverflow;
            const default_val: WasmValue = switch (val_type) {
                0x7E => .{ .i64 = 0 },
                else => .{ .i32 = 0 },
            };
            for (0..count_usize) |_| {
                self.locals[self.locals_count] = default_val;
                self.locals_count += 1;
            }
        }

        while (pc < body.len) {
            const op = body[pc];
            pc += 1;

            switch (op) {
                0x00 => return error.Trap, // unreachable
                0x01 => {}, // nop
                0x02 => { // block
                    const bt = try readVarInt32(body, &pc);
                    if (self.block_depth >= self.blocks.len) return error.StackOverflow;
                    self.blocks[self.block_depth] = .{
                        .is_loop = false,
                        .start_pc = pc,
                        .entry_sp = self.sp,
                        .arity = blockTypeArity(self.module, bt, false),
                    };
                    self.block_depth += 1;
                },
                0x03 => { // loop
                    const bt = try readVarInt32(body, &pc);
                    if (self.block_depth >= self.blocks.len) return error.StackOverflow;
                    self.blocks[self.block_depth] = .{
                        .is_loop = true,
                        .start_pc = pc,
                        .entry_sp = self.sp,
                        .arity = blockTypeArity(self.module, bt, true),
                    };
                    self.block_depth += 1;
                },
                0x04 => { // if
                    const bt = try readVarInt32(body, &pc);
                    const cond = try self.popI32();
                    const arity = blockTypeArity(self.module, bt, false);
                    if (cond != 0) {
                        if (self.block_depth >= self.blocks.len) return error.StackOverflow;
                        self.blocks[self.block_depth] = .{
                            .is_loop = false,
                            .start_pc = pc,
                            .entry_sp = self.sp,
                            .arity = arity,
                        };
                        self.block_depth += 1;
                    } else {
                        const hit_else = try skipControlFlow(body, &pc, 1, true);
                        if (hit_else) {
                            if (self.block_depth >= self.blocks.len) return error.StackOverflow;
                            self.blocks[self.block_depth] = .{
                                .is_loop = false,
                                .start_pc = pc,
                                .entry_sp = self.sp,
                                .arity = arity,
                            };
                            self.block_depth += 1;
                        }
                    }
                },
                0x05 => { // else
                    if (self.block_depth == 0) return error.Trap;
                    self.block_depth -= 1;
                    _ = try skipControlFlow(body, &pc, 1, false);
                },
                0x0B => { // end
                    if (self.block_depth > 0) {
                        self.block_depth -= 1;
                    } else {
                        break;
                    }
                },
                0x0C, 0x0D => { // br / br_if
                    const label_idx = try readVarUint32(body, &pc);
                    if (op == 0x0D) {
                        const cond = try self.popI32();
                        if (cond == 0) continue;
                    }
                    if (label_idx > self.block_depth) return error.InvalidBranchLabel;
                    if (label_idx == self.block_depth) break;
                    const target_idx = self.block_depth - 1 - label_idx;
                    const target_frame = self.blocks[target_idx];
                    if (target_frame.is_loop) {
                        self.sp = target_frame.entry_sp;
                        self.block_depth = target_idx + 1;
                        pc = target_frame.start_pc;
                    } else {
                        if (target_frame.arity > 0) {
                            if (self.sp <= target_frame.entry_sp) return error.StackUnderflow;
                            const top_val = self.stack[self.sp - 1];
                            self.sp = target_frame.entry_sp;
                            try self.push(top_val);
                        } else {
                            self.sp = target_frame.entry_sp;
                        }
                        self.block_depth = target_idx;
                        _ = try skipControlFlow(body, &pc, label_idx + 1, false);
                    }
                },
                0x0F => break,
                0x10 => { // call
                    const target_func = try readVarUint32(body, &pc);
                    const mod = self.module orelse return error.Trap;
                    if (self.call_depth >= 16) return error.StackOverflow;
                    const target_code = try mod.getFunctionCode(target_func);

                    const sig = try mod.getFunctionSignature(target_func);
                    if (sig.params > 8) return error.UnsupportedSignature;
                    var arg_params: [8]WasmValue = undefined;
                    var a_idx: usize = @intCast(sig.params);
                    while (a_idx > 0) {
                        a_idx -= 1;
                        arg_params[a_idx] = try self.pop();
                    }

                    const saved_locals = self.locals;
                    const saved_locals_count = self.locals_count;
                    const saved_block_depth = self.block_depth;
                    const saved_blocks = self.blocks;
                    self.call_depth += 1;

                    const res = self.executeFunctionWithArity(target_code, arg_params[0..sig.params], sig.results);

                    self.call_depth -= 1;
                    self.locals = saved_locals;
                    self.locals_count = saved_locals_count;
                    self.block_depth = saved_block_depth;
                    self.blocks = saved_blocks;

                    const val = try res;
                    if (sig.results > 0) {
                        try self.push(val);
                    }
                },
                0x1A => {
                    _ = try self.pop();
                },
                0x1B => {
                    const cond = try self.popI32();
                    const val2 = try self.pop();
                    const val1 = try self.pop();
                    try self.push(if (cond != 0) val1 else val2);
                },
                0x20 => {
                    const idx = try readVarUint32(body, &pc);
                    if (idx >= self.locals_count) return error.Trap;
                    try self.push(self.locals[idx]);
                },
                0x21 => {
                    const idx = try readVarUint32(body, &pc);
                    if (idx >= self.locals_count) return error.Trap;
                    self.locals[idx] = try self.pop();
                },
                0x22 => {
                    const idx = try readVarUint32(body, &pc);
                    if (idx >= self.locals_count) return error.Trap;
                    if (self.sp == 0) return error.StackUnderflow;
                    self.locals[idx] = self.stack[self.sp - 1];
                },
                0x28 => { // i32.load
                    _ = try readVarUint32(body, &pc);
                    const offset = try readVarUint32(body, &pc);
                    const base = @as(u32, @bitCast(try self.popI32()));
                    const eff_addr_u64 = @as(u64, base) + @as(u64, offset);
                    if (eff_addr_u64 + 4 > self.memory.len) return error.MemoryOutOfBounds;
                    const eff_addr: usize = @intCast(eff_addr_u64);
                    const val = std.mem.readInt(i32, self.memory[eff_addr..][0..4], .little);
                    try self.push(.{ .i32 = val });
                },
                0x2D => { // i32.load8_u
                    _ = try readVarUint32(body, &pc);
                    const offset = try readVarUint32(body, &pc);
                    const base = @as(u32, @bitCast(try self.popI32()));
                    const eff_addr_u64 = @as(u64, base) + @as(u64, offset);
                    if (eff_addr_u64 + 1 > self.memory.len) return error.MemoryOutOfBounds;
                    const eff_addr: usize = @intCast(eff_addr_u64);
                    try self.push(.{ .i32 = @as(i32, self.memory[eff_addr]) });
                },
                0x36 => { // i32.store
                    _ = try readVarUint32(body, &pc);
                    const offset = try readVarUint32(body, &pc);
                    const val = try self.popI32();
                    const base = @as(u32, @bitCast(try self.popI32()));
                    const eff_addr_u64 = @as(u64, base) + @as(u64, offset);
                    if (eff_addr_u64 + 4 > self.memory.len) return error.MemoryOutOfBounds;
                    const eff_addr: usize = @intCast(eff_addr_u64);
                    std.mem.writeInt(i32, self.memory[eff_addr..][0..4], val, .little);
                },
                0x3A => { // i32.store8
                    _ = try readVarUint32(body, &pc);
                    const offset = try readVarUint32(body, &pc);
                    const val = try self.popI32();
                    const base = @as(u32, @bitCast(try self.popI32()));
                    const eff_addr_u64 = @as(u64, base) + @as(u64, offset);
                    if (eff_addr_u64 + 1 > self.memory.len) return error.MemoryOutOfBounds;
                    const eff_addr: usize = @intCast(eff_addr_u64);
                    self.memory[eff_addr] = @truncate(@as(u32, @bitCast(val)));
                },
                0x41 => {
                    const val = try readVarInt32(body, &pc);
                    try self.push(.{ .i32 = val });
                },
                0x6A => {
                    const b = try self.popI32();
                    const a = try self.popI32();
                    try self.push(.{ .i32 = a +% b });
                },
                0x6B => {
                    const b = try self.popI32();
                    const a = try self.popI32();
                    try self.push(.{ .i32 = a -% b });
                },
                0x6C => {
                    const b = try self.popI32();
                    const a = try self.popI32();
                    try self.push(.{ .i32 = a *% b });
                },
                0x6D => {
                    const b = try self.popI32();
                    const a = try self.popI32();
                    if (b == 0) return error.DivisionByZero;
                    if (a == std.math.minInt(i32) and b == -1) return error.IntegerOverflow;
                    try self.push(.{ .i32 = @divTrunc(a, b) });
                },
                0x6E => {
                    const b = @as(u32, @bitCast(try self.popI32()));
                    const a = @as(u32, @bitCast(try self.popI32()));
                    if (b == 0) return error.DivisionByZero;
                    try self.push(.{ .i32 = @bitCast(a / b) });
                },
                0x6F => {
                    const b = try self.popI32();
                    const a = try self.popI32();
                    if (b == 0) return error.DivisionByZero;
                    if (a == std.math.minInt(i32) and b == -1) {
                        try self.push(.{ .i32 = 0 });
                    } else {
                        try self.push(.{ .i32 = @rem(a, b) });
                    }
                },
                0x71 => {
                    const b = try self.popI32();
                    const a = try self.popI32();
                    try self.push(.{ .i32 = a & b });
                },
                0x72 => {
                    const b = try self.popI32();
                    const a = try self.popI32();
                    try self.push(.{ .i32 = a | b });
                },
                0x73 => {
                    const b = try self.popI32();
                    const a = try self.popI32();
                    try self.push(.{ .i32 = a ^ b });
                },
                0x74 => {
                    const b = @as(u5, @truncate(@as(u32, @bitCast(try self.popI32()))));
                    const a = try self.popI32();
                    try self.push(.{ .i32 = a << b });
                },
                0x75 => {
                    const b = @as(u5, @truncate(@as(u32, @bitCast(try self.popI32()))));
                    const a = try self.popI32();
                    try self.push(.{ .i32 = a >> b });
                },
                0x45 => {
                    const a = try self.popI32();
                    try self.push(.{ .i32 = if (a == 0) 1 else 0 });
                },
                0x46 => {
                    const b = try self.popI32();
                    const a = try self.popI32();
                    try self.push(.{ .i32 = if (a == b) 1 else 0 });
                },
                0x47 => {
                    const b = try self.popI32();
                    const a = try self.popI32();
                    try self.push(.{ .i32 = if (a != b) 1 else 0 });
                },
                0x48 => {
                    const b = try self.popI32();
                    const a = try self.popI32();
                    try self.push(.{ .i32 = if (a < b) 1 else 0 });
                },
                0x4A => {
                    const b = try self.popI32();
                    const a = try self.popI32();
                    try self.push(.{ .i32 = if (a > b) 1 else 0 });
                },
                else => return error.UnsupportedOpcode,
            }
        }

        if (expected_results) |res_cnt| {
            if (res_cnt == 0) {
                self.sp = base_sp;
                return .{ .i32 = 0 };
            }
            if (self.sp <= base_sp) return error.StackUnderflow;
            const ret_val = try self.pop();
            self.sp = base_sp;
            return ret_val;
        }
        if (self.sp > base_sp) {
            const ret_val = try self.pop();
            self.sp = base_sp;
            return ret_val;
        }
        return .{ .i32 = 0 };
    }
};
