const std = @import("std");
const builtin = @import("builtin");
const ExecutableMemory = @import("../aot/memory.zig").ExecutableMemory;
const mem_manager = @import("mem_manager.zig");

pub const FusedLocalConstOp = enum {
    none,
    i32_add,
    i32_sub,
    i32_add_load,
    i32_sub_load,
};

pub const LocalGetConstPair = struct {
    local_idx: u32,
    imm_val: i32,
    pair_end_pc: usize,
    fused_op: FusedLocalConstOp,
    fused_end_pc: usize,
    load_offset: u32 = 0,
};

fn readUleb128(data: []const u8, pos: *usize) ?u32 {
    var result: u32 = 0;
    var shift: u5 = 0;
    while (pos.* < data.len) {
        const b = data[pos.*];
        pos.* += 1;
        if (shift >= 28 and (b & 0x7F) > (@as(u32, std.math.maxInt(u32)) >> shift)) return null;
        result |= @as(u32, b & 0x7F) << shift;
        if ((b & 0x80) == 0) return result;
        if (shift >= 28) return null;
        shift += 7;
    }
    return null;
}

fn readSleb128(data: []const u8, pos: *usize) ?i32 {
    var result: i32 = 0;
    var shift: u6 = 0;
    while (pos.* < data.len) {
        const b = data[pos.*];
        pos.* += 1;
        const low: u32 = b & 0x7F;
        if (shift < 32) {
            const shifted: u32 = low << @intCast(shift);
            result |= @bitCast(shifted);
        }
        shift += 7;
        if ((b & 0x80) == 0) {
            if (shift < 32 and (b & 0x40) != 0) {
                const mask: u32 = ~@as(u32, 0) << @intCast(shift);
                result |= @bitCast(mask);
            }
            return result;
        }
        if (shift >= 35) return null;
    }
    return null;
}

/// Sequential pattern analyzer for `local.get X` followed by `i32.const C`
/// and optional immediate consumer (`i32.add`, `i32.sub`, or `i32.load`)
/// directly in the Zero-IR streaming bytecode emitter.
pub fn matchLocalGetConstPair(bytecode: []const u8, pc: usize) ?LocalGetConstPair {
    if (pc >= bytecode.len or bytecode[pc] != 0x20) return null;
    var cursor = pc + 1;
    const local_idx = readUleb128(bytecode, &cursor) orelse return null;
    if (cursor >= bytecode.len or bytecode[cursor] != 0x41) return null;
    cursor += 1;
    const imm_val = readSleb128(bytecode, &cursor) orelse return null;
    const pair_end = cursor;

    if (pair_end < bytecode.len) {
        switch (bytecode[pair_end]) {
            0x6A, 0x6B => |alu_op| {
                const is_sub = (alu_op == 0x6B);
                const after_alu = pair_end + 1;
                if (after_alu < bytecode.len and bytecode[after_alu] == 0x28) {
                    var load_cursor = after_alu + 1;
                    if (readUleb128(bytecode, &load_cursor) != null) {
                        if (readUleb128(bytecode, &load_cursor)) |offset| {
                            return .{
                                .local_idx = local_idx,
                                .imm_val = imm_val,
                                .pair_end_pc = pair_end,
                                .fused_op = if (is_sub) .i32_sub_load else .i32_add_load,
                                .fused_end_pc = load_cursor,
                                .load_offset = offset,
                            };
                        }
                    }
                }
                return .{
                    .local_idx = local_idx,
                    .imm_val = imm_val,
                    .pair_end_pc = pair_end,
                    .fused_op = if (is_sub) .i32_sub else .i32_add,
                    .fused_end_pc = after_alu,
                };
            },
            else => {},
        }
    }

    return .{
        .local_idx = local_idx,
        .imm_val = imm_val,
        .pair_end_pc = pair_end,
        .fused_op = .none,
        .fused_end_pc = pair_end,
    };
}

/// Zero-IR Streaming JIT Emitter:
/// Full production-grade streaming native machine code generator for x86_64 and ARM64.
/// Emits machine code directly into executable memory during byte ingestion without building an IR.
pub const ZeroIrStreamingJit = struct {
    allocator: std.mem.Allocator,
    code_buffer: std.ArrayList(u8),
    exec_mem: ?ExecutableMemory = null,
    matched_local_const_pairs: u32 = 0,
    fused_local_const_count: u32 = 0,

    pub const StreamingArgsFn = *const fn (locals_ptr: [*]const i32, mem_base: [*]const u8) callconv(.c) i32;

    pub fn init(allocator: std.mem.Allocator) ZeroIrStreamingJit {
        return .{
            .allocator = allocator,
            .code_buffer = .empty,
            .exec_mem = null,
        };
    }

    pub fn deinit(self: *ZeroIrStreamingJit) void {
        self.code_buffer.deinit(self.allocator);
        if (self.exec_mem) |*mem| {
            mem.deinit();
        }
    }

    fn emitArm64Words(self: *ZeroIrStreamingJit, words: []const u32) !void {
        for (words) |insn| {
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, insn, .little);
            try self.code_buffer.appendSlice(self.allocator, &b);
        }
    }

    fn emitArm64MovImm32(self: *ZeroIrStreamingJit, rd: u5, val: i32) !void {
        const val_u32: u32 = @bitCast(val);
        const low16: u16 = @truncate(val_u32);
        const high16: u16 = @truncate(val_u32 >> 16);
        try self.emitArm64Words(&[_]u32{0x52800000 | (@as(u32, low16) << 5) | rd});
        if (high16 != 0) {
            try self.emitArm64Words(&[_]u32{0x72a00000 | (@as(u32, high16) << 5) | rd});
        }
    }

    fn emitX64LoadLocalEax(self: *ZeroIrStreamingJit, local_idx: u32) !void {
        const byte_off = try std.math.mul(u32, local_idx, 4);
        if (byte_off == 0) {
            try self.code_buffer.appendSlice(self.allocator, &[_]u8{ 0x41, 0x8B, 0x02 });
        } else if (byte_off <= 127) {
            try self.code_buffer.appendSlice(self.allocator, &[_]u8{ 0x41, 0x8B, 0x42, @intCast(byte_off) });
        } else {
            try self.code_buffer.appendSlice(self.allocator, &[_]u8{ 0x41, 0x8B, 0x82 });
            try self.code_buffer.appendSlice(self.allocator, std.mem.asBytes(&byte_off));
        }
    }

    fn emitX64AluImmEax(self: *ZeroIrStreamingJit, is_sub: bool, val: i32) !void {
        if (val == 0) return;
        if (val >= -128 and val <= 127) {
            const modrm: u8 = if (is_sub) 0xE8 else 0xC0;
            const imm8: u8 = @bitCast(@as(i8, @intCast(val)));
            try self.code_buffer.appendSlice(self.allocator, &[_]u8{ 0x83, modrm, imm8 });
        } else {
            const op: u8 = if (is_sub) 0x2D else 0x05;
            try self.code_buffer.append(self.allocator, op);
            const val_u32: u32 = @bitCast(val);
            try self.code_buffer.appendSlice(self.allocator, std.mem.asBytes(&val_u32));
        }
    }

    fn emitArm64LoadLocalW0(self: *ZeroIrStreamingJit, local_idx: u32) !void {
        if (local_idx <= 4095) {
            // LDR W0, [X9, #local_idx*4] (imm12 encodes byte_off / 4 = local_idx)
            try self.emitArm64Words(&[_]u32{0xB9400120 | (local_idx << 10)});
        } else {
            const byte_off = try std.math.mul(u32, local_idx, 4);
            try self.emitArm64MovImm32(16, @bitCast(byte_off));
            try self.emitArm64Words(&[_]u32{0xB8606920}); // LDR W0, [X9, W16, UXTW]
        }
    }

    fn emitArm64AluImmW0(self: *ZeroIrStreamingJit, is_sub: bool, val: i32) !void {
        if (val == 0) return;
        if (val >= 0 and val <= 4095) {
            const op: u32 = if (is_sub) 0x51000000 else 0x11000000;
            try self.emitArm64Words(&[_]u32{op | (@as(u32, @intCast(val)) << 10)});
        } else {
            try self.emitArm64MovImm32(1, val);
            const op: u32 = if (is_sub) 0x4B010000 else 0x0B010000;
            try self.emitArm64Words(&[_]u32{op});
        }
    }

    fn emitX64LoadMemEax(self: *ZeroIrStreamingJit, offset: u32) !void {
        if (offset == 0) {
            try self.code_buffer.appendSlice(self.allocator, &[_]u8{ 0x41, 0x8B, 0x04, 0x03 });
        } else if (offset <= std.math.maxInt(i32)) {
            try self.code_buffer.appendSlice(self.allocator, &[_]u8{ 0x41, 0x8B, 0x84, 0x03 });
            try self.code_buffer.appendSlice(self.allocator, std.mem.asBytes(&offset));
        } else {
            try self.code_buffer.append(self.allocator, 0xB9);
            try self.code_buffer.appendSlice(self.allocator, std.mem.asBytes(&offset));
            try self.code_buffer.appendSlice(self.allocator, &[_]u8{ 0x48, 0x01, 0xC8 });
            try self.code_buffer.appendSlice(self.allocator, &[_]u8{ 0x41, 0x8B, 0x04, 0x03 });
        }
    }

    /// Emits native function prologue
    pub fn emitFunctionPrologue(self: *ZeroIrStreamingJit) !void {
        if (comptime builtin.cpu.arch == .x86_64) {
            const prologue = [_]u8{ 0x55, 0x48, 0x89, 0xE5 };
            try self.code_buffer.appendSlice(self.allocator, &prologue);
        } else if (comptime builtin.cpu.arch == .aarch64) {
            try self.emitArm64Words(&[_]u32{0xA9BF7BFD}); // stp x29, x30, [sp, #-16]!
        } else {
            return error.UnsupportedArchitecture;
        }
    }

    /// Emits prologue capturing `(locals_ptr, mem_base)` in `r10/r11` (x86_64) or `x9/x10` (aarch64).
    pub fn emitArgsPrologue(self: *ZeroIrStreamingJit) !void {
        try self.emitFunctionPrologue();
        if (comptime builtin.cpu.arch == .x86_64) {
            if (comptime builtin.os.tag == .windows) {
                try self.code_buffer.appendSlice(self.allocator, &[_]u8{ 0x49, 0x89, 0xCA, 0x49, 0x89, 0xD3 });
            } else {
                try self.code_buffer.appendSlice(self.allocator, &[_]u8{ 0x49, 0x89, 0xFA, 0x49, 0x89, 0xF3 });
            }
        } else if (comptime builtin.cpu.arch == .aarch64) {
            try self.emitArm64Words(&[_]u32{ 0xAA0003E9, 0xAA0103EA });
        } else {
            return error.UnsupportedArchitecture;
        }
    }

    const arm64_push_w0: u32 = 0xb81f0fe0; // str w0, [sp, #-16]! (pre-index)
    const arm64_pop_w0: u32 = 0xb84107e0; // ldr w0, [sp], #16 (post-index)
    const arm64_pop_w1: u32 = 0xb84107e1; // ldr w1, [sp], #16 (post-index)

    /// Emits direct native `local.get`
    pub fn emitLocalGet(self: *ZeroIrStreamingJit, local_idx: u32) !void {
        if (comptime builtin.cpu.arch == .x86_64) {
            try self.emitX64LoadLocalEax(local_idx);
            try self.code_buffer.append(self.allocator, 0x50);
        } else if (comptime builtin.cpu.arch == .aarch64) {
            try self.emitArm64LoadLocalW0(local_idx);
            try self.emitArm64Words(&[_]u32{arm64_push_w0});
        } else {
            return error.UnsupportedArchitecture;
        }
    }

    /// Emits fused `local.get X + i32.const C + i32.add` without intermediate stack push/pop.
    pub fn emitFusedLocalGetConstAdd(self: *ZeroIrStreamingJit, local_idx: u32, imm_val: i32) !void {
        if (comptime builtin.cpu.arch == .x86_64) {
            try self.emitX64LoadLocalEax(local_idx);
            try self.emitX64AluImmEax(false, imm_val);
            try self.code_buffer.append(self.allocator, 0x50);
        } else if (comptime builtin.cpu.arch == .aarch64) {
            try self.emitArm64LoadLocalW0(local_idx);
            try self.emitArm64AluImmW0(false, imm_val);
            try self.emitArm64Words(&[_]u32{arm64_push_w0});
        } else {
            return error.UnsupportedArchitecture;
        }
    }

    /// Emits fused `local.get X + i32.const C + i32.sub` without intermediate stack push/pop.
    pub fn emitFusedLocalGetConstSub(self: *ZeroIrStreamingJit, local_idx: u32, imm_val: i32) !void {
        if (comptime builtin.cpu.arch == .x86_64) {
            try self.emitX64LoadLocalEax(local_idx);
            try self.emitX64AluImmEax(true, imm_val);
            try self.code_buffer.append(self.allocator, 0x50);
        } else if (comptime builtin.cpu.arch == .aarch64) {
            try self.emitArm64LoadLocalW0(local_idx);
            try self.emitArm64AluImmW0(true, imm_val);
            try self.emitArm64Words(&[_]u32{arm64_push_w0});
        } else {
            return error.UnsupportedArchitecture;
        }
    }

    /// Emits fused `local.get X + i32.const C + i32.add/sub + i32.load(offset)` without intermediate stack pushes/pops.
    pub fn emitFusedLocalGetConstLoad(self: *ZeroIrStreamingJit, local_idx: u32, is_sub: bool, imm_val: i32, load_offset: u32) !void {
        if (comptime builtin.cpu.arch == .x86_64) {
            try self.emitX64LoadLocalEax(local_idx);
            try self.emitX64AluImmEax(is_sub, imm_val);
            try self.emitX64LoadMemEax(load_offset);
            try self.code_buffer.append(self.allocator, 0x50);
        } else if (comptime builtin.cpu.arch == .aarch64) {
            try self.emitArm64LoadLocalW0(local_idx);
            try self.emitArm64AluImmW0(is_sub, imm_val);
            if (load_offset != 0) {
                try self.emitArm64MovImm32(1, @bitCast(load_offset));
                try self.emitArm64Words(&[_]u32{0x8B010000}); // ADD X0, X0, X1
            }
            try self.emitArm64Words(&[_]u32{ 0xB8606940, arm64_push_w0 }); // LDR W0, [X10, X0]; STR W0, [SP, #-16]!
        } else {
            return error.UnsupportedArchitecture;
        }
    }

    /// Emits direct native `i32.load` popping base address from virtual stack.
    pub fn emitI32Load(self: *ZeroIrStreamingJit, load_offset: u32) !void {
        if (comptime builtin.cpu.arch == .x86_64) {
            try self.code_buffer.append(self.allocator, 0x58); // pop rax
            try self.code_buffer.appendSlice(self.allocator, &[_]u8{ 0x89, 0xC0 }); // mov eax, eax (zero-extend)
            try self.emitX64LoadMemEax(load_offset);
            try self.code_buffer.append(self.allocator, 0x50); // push rax
        } else if (comptime builtin.cpu.arch == .aarch64) {
            try self.emitArm64Words(&[_]u32{arm64_pop_w0});
            if (load_offset != 0) {
                try self.emitArm64MovImm32(1, @bitCast(load_offset));
                try self.emitArm64Words(&[_]u32{0x8B010000});
            }
            try self.emitArm64Words(&[_]u32{ 0xB8606940, arm64_push_w0 });
        } else {
            return error.UnsupportedArchitecture;
        }
    }

    /// Emits direct native `i32.add`
    pub fn emitI32Add(self: *ZeroIrStreamingJit) !void {
        if (comptime builtin.cpu.arch == .x86_64) {
            const bytes = [_]u8{ 0x59, 0x58, 0x01, 0xC8, 0x50 };
            try self.code_buffer.appendSlice(self.allocator, &bytes);
        } else if (comptime builtin.cpu.arch == .aarch64) {
            try self.emitArm64Words(&[_]u32{
                arm64_pop_w1,
                arm64_pop_w0,
                0x0b010000, // add w0, w0, w1
                arm64_push_w0,
            });
        } else {
            return error.UnsupportedArchitecture;
        }
    }

    /// Emits direct native `i32.sub`
    pub fn emitI32Sub(self: *ZeroIrStreamingJit) !void {
        if (comptime builtin.cpu.arch == .x86_64) {
            const bytes = [_]u8{ 0x59, 0x58, 0x29, 0xC8, 0x50 };
            try self.code_buffer.appendSlice(self.allocator, &bytes);
        } else if (comptime builtin.cpu.arch == .aarch64) {
            try self.emitArm64Words(&[_]u32{
                arm64_pop_w1,
                arm64_pop_w0,
                0x4b010000, // sub w0, w0, w1
                arm64_push_w0,
            });
        } else {
            return error.UnsupportedArchitecture;
        }
    }

    /// Emits direct native `i32.mul`
    pub fn emitI32Mul(self: *ZeroIrStreamingJit) !void {
        if (comptime builtin.cpu.arch == .x86_64) {
            const bytes = [_]u8{ 0x59, 0x58, 0x0F, 0xAF, 0xC1, 0x50 };
            try self.code_buffer.appendSlice(self.allocator, &bytes);
        } else if (comptime builtin.cpu.arch == .aarch64) {
            try self.emitArm64Words(&[_]u32{
                arm64_pop_w1,
                arm64_pop_w0,
                0x1b017c00, // mul w0, w0, w1
                arm64_push_w0,
            });
        } else {
            return error.UnsupportedArchitecture;
        }
    }

    /// Emits direct constant push
    pub fn emitI32Const(self: *ZeroIrStreamingJit, val: i32) !void {
        if (comptime builtin.cpu.arch == .x86_64) {
            try self.code_buffer.append(self.allocator, 0x68);
            const val_u32: u32 = @bitCast(val);
            const bytes = std.mem.asBytes(&val_u32);
            try self.code_buffer.appendSlice(self.allocator, bytes);
        } else if (comptime builtin.cpu.arch == .aarch64) {
            try self.emitArm64MovImm32(0, val);
            try self.emitArm64Words(&[_]u32{arm64_push_w0});
        } else {
            return error.UnsupportedArchitecture;
        }
    }

    fn emitEpilogueBytes(self: *ZeroIrStreamingJit) !void {
        if (comptime builtin.cpu.arch == .x86_64) {
            try self.code_buffer.appendSlice(self.allocator, &[_]u8{ 0x58, 0x5D, 0xC3 });
        } else if (comptime builtin.cpu.arch == .aarch64) {
            try self.emitArm64Words(&[_]u32{
                arm64_pop_w0,
                0xa8c17bfd, // ldp x29, x30, [sp], #16
                0xd65f03c0, // ret
            });
        } else {
            return error.UnsupportedArchitecture;
        }
    }

    fn installExecutable(self: *ZeroIrStreamingJit) ![*]u8 {
        if (self.exec_mem) |*old_mem| {
            old_mem.deinit();
            self.exec_mem = null;
        }

        var mem = try ExecutableMemory.init(self.allocator, self.code_buffer.items.len);
        errdefer mem.deinit();

        try mem.makeWritable();
        @memcpy(mem.ptr[0..self.code_buffer.items.len], self.code_buffer.items);
        mem_manager.flushInstructionCache(mem.ptr, self.code_buffer.items.len);
        try mem.makeExecutable();

        self.exec_mem = mem;
        return mem.ptr;
    }

    fn emitContextPrologue(self: *ZeroIrStreamingJit, num_params: u32) !void {
        if (comptime builtin.cpu.arch == .x86_64) {
            try self.code_buffer.appendSlice(self.allocator, &[_]u8{ 0x55, 0x48, 0x89, 0xE5, 0x48, 0x83, 0xEC, 0x10 });
            if (comptime builtin.os.tag == .windows) {
                if (num_params >= 1) try self.code_buffer.appendSlice(self.allocator, &[_]u8{ 0x89, 0x55, 0xF0 }); // mov [rbp-16], edx
                if (num_params >= 2) try self.code_buffer.appendSlice(self.allocator, &[_]u8{ 0x44, 0x89, 0x45, 0xF4 }); // mov [rbp-12], r8d
            } else {
                if (num_params >= 1) try self.code_buffer.appendSlice(self.allocator, &[_]u8{ 0x89, 0x75, 0xF0 }); // mov [rbp-16], esi
                if (num_params >= 2) try self.code_buffer.appendSlice(self.allocator, &[_]u8{ 0x89, 0x55, 0xF4 }); // mov [rbp-12], edx
            }
            try self.code_buffer.appendSlice(self.allocator, &[_]u8{ 0x4C, 0x8D, 0x55, 0xF0 }); // lea r10, [rbp-16]
        } else if (comptime builtin.cpu.arch == .aarch64) {
            try self.emitArm64Words(&[_]u32{ 0xA9BE7BFD, 0x910003FD }); // stp x29,x30,[sp,#-32]!; mov x29,sp
            if (num_params >= 1) try self.emitArm64Words(&[_]u32{0xB90013E1}); // str w1, [sp, #16]
            if (num_params >= 2) try self.emitArm64Words(&[_]u32{0xB90017E2}); // str w2, [sp, #20]
            try self.emitArm64Words(&[_]u32{0x910043E9}); // add x9, sp, #16
        } else {
            return error.UnsupportedArchitecture;
        }
    }

    fn emitContextEpilogue(self: *ZeroIrStreamingJit) !void {
        if (comptime builtin.cpu.arch == .x86_64) {
            try self.code_buffer.appendSlice(self.allocator, &[_]u8{ 0x58, 0x48, 0x63, 0xC0, 0x48, 0x89, 0xEC, 0x5D, 0xC3 });
        } else if (comptime builtin.cpu.arch == .aarch64) {
            try self.emitArm64Words(&[_]u32{ arm64_pop_w0, 0x93407C00, 0x910003BF, 0xA8C27BFD, 0xD65F03C0 });
        } else {
            return error.UnsupportedArchitecture;
        }
    }

    fn emitBytecodeStream(self: *ZeroIrStreamingJit, bytecode: []const u8, enable_fusion: bool, allow_mem: bool) !void {
        var pc: usize = 0;
        var depth: u32 = 0;
        while (pc < bytecode.len) {
            if (enable_fusion) {
                if (matchLocalGetConstPair(bytecode, pc)) |m| {
                    if (!allow_mem and (m.fused_op == .i32_add_load or m.fused_op == .i32_sub_load)) return error.UnsupportedOpcode;
                    if (!allow_mem and m.local_idx >= 2) return error.UnsupportedOpcode;
                    self.matched_local_const_pairs += 1;
                    switch (m.fused_op) {
                        .i32_add => {
                            try self.emitFusedLocalGetConstAdd(m.local_idx, m.imm_val);
                            self.fused_local_const_count += 1;
                            pc = m.fused_end_pc;
                            depth += 1;
                            continue;
                        },
                        .i32_sub => {
                            try self.emitFusedLocalGetConstSub(m.local_idx, m.imm_val);
                            self.fused_local_const_count += 1;
                            pc = m.fused_end_pc;
                            depth += 1;
                            continue;
                        },
                        .i32_add_load, .i32_sub_load => {
                            try self.emitFusedLocalGetConstLoad(m.local_idx, m.fused_op == .i32_sub_load, m.imm_val, m.load_offset);
                            self.fused_local_const_count += 1;
                            pc = m.fused_end_pc;
                            depth += 1;
                            continue;
                        },
                        .none => {
                            try self.emitLocalGet(m.local_idx);
                            try self.emitI32Const(m.imm_val);
                            pc = m.pair_end_pc;
                            depth += 2;
                            continue;
                        },
                    }
                }
            }

            const op = bytecode[pc];
            pc += 1;
            switch (op) {
                0x0B => {
                    if (pc != bytecode.len) return error.UnsupportedOpcode;
                    break;
                },
                0x20 => {
                    const local_idx = readUleb128(bytecode, &pc) orelse return error.UnexpectedEOF;
                    if (!allow_mem and local_idx >= 2) return error.UnsupportedOpcode;
                    try self.emitLocalGet(local_idx);
                    depth += 1;
                },
                0x28 => {
                    if (!allow_mem) return error.UnsupportedOpcode;
                    _ = readUleb128(bytecode, &pc) orelse return error.UnexpectedEOF;
                    const load_offset = readUleb128(bytecode, &pc) orelse return error.UnexpectedEOF;
                    try self.emitI32Load(load_offset);
                },
                0x41 => {
                    const val = readSleb128(bytecode, &pc) orelse return error.UnexpectedEOF;
                    try self.emitI32Const(val);
                    depth += 1;
                },
                0x6A => {
                    if (depth < 2) return error.UnsupportedOpcode;
                    try self.emitI32Add();
                    depth -= 1;
                },
                0x6B => {
                    if (depth < 2) return error.UnsupportedOpcode;
                    try self.emitI32Sub();
                    depth -= 1;
                },
                0x6C => {
                    if (depth < 2) return error.UnsupportedOpcode;
                    try self.emitI32Mul();
                    depth -= 1;
                },
                else => return error.UnsupportedOpcode,
            }
        }
        if (!allow_mem and depth != 1) return error.UnsupportedOpcode;
    }

    /// Streams Wasm bytecode directly into native machine code using sequential `matchLocalGetConstPair` fusion.
    pub fn compileBytecode(self: *ZeroIrStreamingJit, bytecode: []const u8, enable_fusion: bool) !StreamingArgsFn {
        self.code_buffer.clearRetainingCapacity();
        self.matched_local_const_pairs = 0;
        self.fused_local_const_count = 0;

        try self.emitArgsPrologue();
        try self.emitBytecodeStream(bytecode, enable_fusion, true);
        try self.emitEpilogueBytes();
        const ptr = try self.installExecutable();
        return @ptrCast(@alignCast(ptr));
    }

    /// Streams pure leaf i32 bytecode into `self.code_buffer` matching the `JitDispatcher` C-ABI `(jit_ctx, param0, param1) -> i64`.
    pub fn compileForJitContext(self: *ZeroIrStreamingJit, num_params: u32, bytecode: []const u8) !void {
        if (num_params > 2) return error.UnsupportedOpcode;
        self.code_buffer.clearRetainingCapacity();
        self.matched_local_const_pairs = 0;
        self.fused_local_const_count = 0;

        try self.emitContextPrologue(num_params);
        try self.emitBytecodeStream(bytecode, true, false);
        try self.emitContextEpilogue();
    }

    /// Finalizes code buffer and returns executable function pointer
    pub fn finalizeExecutable(self: *ZeroIrStreamingJit) !*const fn () i32 {
        try self.emitEpilogueBytes();
        const ptr = try self.installExecutable();
        const fn_ptr: *const fn () i32 = @ptrCast(@alignCast(ptr));
        return fn_ptr;
    }
};
