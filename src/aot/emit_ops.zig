const std = @import("std");
const builtin = @import("builtin");
const Decoder = @import("../decoder.zig").Decoder;
const types = @import("../types.zig");
const aot = @import("../aot.zig");
const emit_float = @import("emit_float.zig");
const emit_bitcount = @import("emit_bitcount.zig");
const emit_conv = @import("emit_conv.zig");

comptime {
    if (@offsetOf(aot.VmContext, "memory_base") != 0) @compileError("VmContext.memory_base offset mismatch");
    if (@offsetOf(aot.VmContext, "memory_size") != 8) @compileError("VmContext.memory_size offset mismatch");
    if (@offsetOf(aot.VmContext, "trap_oob_ptr") != 56) @compileError("VmContext.trap_oob_ptr offset mismatch");
    if (@offsetOf(aot.VmContext, "memory_grow_ptr") != 80) @compileError("VmContext.memory_grow_ptr offset mismatch");
}

pub const ArgSlot = union(enum) {
    gp: u8,
    fp: u3,
    stack: u32,
};

pub fn emitPopArgs(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), param_count: usize) !void {
    if (param_count == 0) return;
    const is_windows = comptime builtin.os.tag == .windows;
    const windows_regs = &[_]u8{ 1, 2, 8, 9 }; // RCX, RDX, R8, R9
    const sysv_regs = &[_]u8{ 7, 6, 2, 1, 8, 9 }; // RDI, RSI, RDX, RCX, R8, R9
    const param_regs = if (is_windows) windows_regs else sysv_regs;

    var i: usize = param_count;
    while (i > 0) {
        i -= 1;
        if (i < param_regs.len) {
            const reg = param_regs[i];
            if (reg >= 8) {
                try machine_code.appendSlice(allocator, &[_]u8{ 0x41, 0x58 + (reg & 7) });
            } else {
                try machine_code.append(allocator, 0x58 + reg);
            }
        } else {
            return error.Unsupported;
        }
    }
}

/// Emits pre-call argument marshaling from Wasm operand stack into native C ABI locations (Win64 / SysV),
/// saving post-pop RSP at `[rsp + frame_bytes - 8]`. Caller emits `call` then restores RSP from `[rsp + frame_bytes - 8]`.
pub fn emitPrepareCallArgs(
    allocator: std.mem.Allocator,
    machine_code: *std.ArrayList(u8),
    params: []const types.ValType,
    is_internal_call: bool,
) !usize {
    const is_windows = comptime builtin.os.tag == .windows;
    const sysv_gp = [_]u8{ 7, 6, 2, 1, 8, 9 }; // rdi, rsi, rdx, rcx, r8, r9
    const win_gp = [_]u8{ 1, 2, 8, 9 }; // rcx, rdx, r8, r9

    var locs = try allocator.alloc(ArgSlot, params.len);
    defer allocator.free(locs);

    var stack_slots: u32 = 0;
    if (is_windows) {
        const base_pos: usize = if (is_internal_call) 1 else 0;
        for (params, 0..) |pt, i| {
            const pos = base_pos + i;
            const is_fp = (pt == .f32 or pt == .f64);
            if (pos < 4) {
                locs[i] = if (is_fp) .{ .fp = @intCast(pos) } else .{ .gp = win_gp[pos] };
            } else {
                // First stack arg sits at [rsp + 32] (after 32B Win64 shadow space)
                const slot: u32 = @intCast(pos - 4);
                locs[i] = .{ .stack = 4 + slot };
                stack_slots = @max(stack_slots, 5 + slot);
            }
        }
    } else {
        var gp_idx: usize = if (is_internal_call) 1 else 0;
        var fp_idx: usize = 0;
        for (params, 0..) |pt, i| {
            const is_fp = (pt == .f32 or pt == .f64);
            if (is_fp) {
                if (fp_idx < 8) {
                    locs[i] = .{ .fp = @intCast(fp_idx) };
                    fp_idx += 1;
                } else {
                    locs[i] = .{ .stack = stack_slots };
                    stack_slots += 1;
                }
            } else {
                if (gp_idx < sysv_gp.len) {
                    locs[i] = .{ .gp = sysv_gp[gp_idx] };
                    gp_idx += 1;
                } else {
                    locs[i] = .{ .stack = stack_slots };
                    stack_slots += 1;
                }
            }
        }
    }

    const min_slots: u32 = if (is_windows) 4 else 0;
    const needed_bytes: usize = (@as(usize, @max(min_slots, stack_slots)) + 2) * 8;
    const frame_bytes: usize = std.mem.alignForward(usize, needed_bytes, 16);
    const frame_u32 = std.math.cast(u32, frame_bytes) orelse return error.TooManyArguments;
    const save_disp = std.math.cast(u32, frame_bytes - 8) orelse return error.TooManyArguments;
    const pop_bytes = std.math.cast(u32, params.len * 8) orelse return error.TooManyArguments;

    // mov r10, rsp; lea r11, [r10 + pop_bytes]; and rsp, -16; sub rsp, frame_bytes; mov [rsp + save_disp], r11
    try machine_code.appendSlice(allocator, &[_]u8{
        0x49, 0x89, 0xE2, // mov r10, rsp
        0x4D, 0x8D, 0x9A, // lea r11, [r10 + disp32]
    });
    try machine_code.appendSlice(allocator, std.mem.asBytes(&pop_bytes));
    try machine_code.appendSlice(allocator, &[_]u8{
        0x48, 0x83, 0xE4, 0xF0, // and rsp, -16
        0x48, 0x81, 0xEC, // sub rsp, imm32
    });
    try machine_code.appendSlice(allocator, std.mem.asBytes(&frame_u32));
    try machine_code.appendSlice(allocator, &[_]u8{ 0x4C, 0x89, 0x9C, 0x24 }); // mov [rsp + disp32], r11
    try machine_code.appendSlice(allocator, std.mem.asBytes(&save_disp));

    // Populate arguments from [r10 + (params.len - 1 - i)*8]
    for (0..params.len) |i| {
        const src_off = std.math.cast(i32, (params.len - 1 - i) * 8) orelse return error.TooManyArguments;
        // mov rax, [r10 + src_off]
        try machine_code.appendSlice(allocator, &[_]u8{ 0x49, 0x8B, 0x82 });
        try machine_code.appendSlice(allocator, std.mem.asBytes(&src_off));
        switch (locs[i]) {
            .gp => |reg| {
                const rex: u8 = if (reg >= 8) 0x49 else 0x48;
                const modrm: u8 = 0xC0 | (reg & 7); // mov r64, rax (opcode 89: r/m = reg, r = rax=0)
                try machine_code.appendSlice(allocator, &[_]u8{ rex, 0x89, modrm });
            },
            .fp => |xmm| {
                const modrm: u8 = 0xC0 | (@as(u8, xmm) << 3); // movq xmmN, rax
                try machine_code.appendSlice(allocator, &[_]u8{ 0x66, 0x48, 0x0F, 0x6E, modrm });
            },
            .stack => |slot| {
                const dst_off = std.math.cast(u32, @as(usize, slot) * 8) orelse return error.TooManyArguments;
                try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0x89, 0x84, 0x24 }); // mov [rsp + disp32], rax
                try machine_code.appendSlice(allocator, std.mem.asBytes(&dst_off));
            },
        }
    }

    if (is_internal_call) {
        if (is_windows) {
            try machine_code.appendSlice(allocator, &[_]u8{ 0x4C, 0x89, 0xF1 }); // mov rcx, r14
        } else {
            try machine_code.appendSlice(allocator, &[_]u8{ 0x4C, 0x89, 0xF7 }); // mov rdi, r14
        }
    }

    return save_disp;
}

pub fn emitRestoreRspAfterCall(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), save_disp: usize) !void {
    const d32 = std.math.cast(u32, save_disp) orelse return error.TooManyArguments;
    try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0x8B, 0xA4, 0x24 }); // mov rsp, [rsp + disp32]
    try machine_code.appendSlice(allocator, std.mem.asBytes(&d32));
}

fn patchRel8(code: []u8, disp_pos: usize, target_pos: usize) !void {
    const rel = @as(i64, @intCast(target_pos)) - @as(i64, @intCast(disp_pos + 1));
    code[disp_pos] = @bitCast(std.math.cast(i8, rel) orelse return error.RelocationOverflow);
}

pub fn emitTrapCall(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8)) !void {
    try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0x83, 0xE4, 0xF0 }); // and rsp, -16
    if (comptime builtin.os.tag == .windows) {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x48, 0x83, 0xEC, 0x20, // sub rsp, 32
            0x4C, 0x89, 0xF1, // mov rcx, r14
        });
    } else {
        try machine_code.appendSlice(allocator, &[_]u8{ 0x4C, 0x89, 0xF7 }); // mov rdi, r14
    }
    try machine_code.appendSlice(allocator, &[_]u8{
        0x41, 0xFF, 0x56, @offsetOf(aot.VmContext, "trap_oob_ptr"), // call [r14 + trap_oob_ptr]
        0x0F, 0x0B, // ud2 backstop
    });
}

fn emitFloatBinOpNanCanonical(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), is_f64: bool, sse_op: u8) !void {
    if (is_f64) {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x5A, // pop rdx
            0x58, // pop rax
            0x66, 0x48, 0x0F, 0x6E, 0xC0, // movq xmm0, rax
            0x66, 0x48, 0x0F, 0x6E, 0xCA, // movq xmm1, rdx
            0xF2, 0x0F, sse_op, 0xC1, // *sd xmm0, xmm1
            0x66, 0x0F, 0x2E, 0xC0, // ucomisd xmm0, xmm0
            0x7A, 0x07, // jp is_nan
            0x66, 0x48, 0x0F, 0x7E, 0xC0, // movq rax, xmm0
            0xEB, 0x0A, // jmp push
            // is_nan: mov rax, 0x7FF8000000000000
            0x48, 0xB8,
            0x00, 0x00,
            0x00, 0x00,
            0x00, 0x00,
            0xF8, 0x7F,
            0x50, // push rax
        });
    } else {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x5A, // pop rdx
            0x58, // pop rax
            0x66, 0x0F, 0x6E, 0xC0, // movd xmm0, eax
            0x66, 0x0F, 0x6E, 0xCA, // movd xmm1, edx
            0xF3, 0x0F, sse_op, 0xC1, // *ss xmm0, xmm1
            0x0F, 0x2E, 0xC0, // ucomiss xmm0, xmm0
            0x7A, 0x06, // jp is_nan
            0x66, 0x0F, 0x7E, 0xC0, // movd eax, xmm0
            0xEB, 0x05, // jmp push
            // is_nan: mov eax, 0x7FC00000
            0xB8, 0x00,
            0x00, 0xC0,
            0x7F,
            0x50, // push rax
        });
    }
}

pub fn emitAddressWithOffset(
    allocator: std.mem.Allocator,
    machine_code: *std.ArrayList(u8),
    offset: u32,
    access_size: u8,
) !void {
    var trap_patches: [4]usize = undefined;
    var trap_patch_count: usize = 0;

    try machine_code.appendSlice(allocator, &[_]u8{ 0x58, 0x89, 0xC0 }); // pop rax; mov eax, eax

    if (offset > 0) {
        try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0xB9 }); // mov rcx, imm64
        try machine_code.appendSlice(allocator, std.mem.asBytes(&@as(u64, offset)));
        try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0x01, 0xC8 }); // add rax, rcx
        try machine_code.appendSlice(allocator, &[_]u8{ 0x72, 0 }); // jc trap
        trap_patches[trap_patch_count] = machine_code.items.len - 1;
        trap_patch_count += 1;
    }

    try machine_code.appendSlice(allocator, &[_]u8{
        0x48, 0x89, 0xC1, // mov rcx, rax
        0x48, 0x83, 0xC1, access_size, // add rcx, access_size
        0x72, 0, // jc trap
    });
    trap_patches[trap_patch_count] = machine_code.items.len - 1;
    trap_patch_count += 1;

    try machine_code.appendSlice(allocator, &[_]u8{
        0x4D, 0x8B, 0x5E, @offsetOf(aot.VmContext, "memory_base"), // mov r11, [r14 + memory_base]
        0x4D, 0x85, 0xDB, // test r11, r11
        0x74, 0, // jz trap
    });
    trap_patches[trap_patch_count] = machine_code.items.len - 1;
    trap_patch_count += 1;

    try machine_code.appendSlice(allocator, &[_]u8{
        0x49, 0x3B, 0x4E, @offsetOf(aot.VmContext, "memory_size"), // cmp rcx, [r14 + memory_size]
        0x77, 0, // ja trap
    });
    trap_patches[trap_patch_count] = machine_code.items.len - 1;
    trap_patch_count += 1;

    try machine_code.appendSlice(allocator, &[_]u8{
        0x4C, 0x01, 0xD8, // add rax, r11
        0xEB, 0, // jmp ok
    });
    const ok_jump_pos = machine_code.items.len - 1;

    const trap_pos = machine_code.items.len;
    for (trap_patches[0..trap_patch_count]) |p| {
        try patchRel8(machine_code.items, p, trap_pos);
    }

    try emitTrapCall(allocator, machine_code);

    const ok_pos = machine_code.items.len;
    try patchRel8(machine_code.items, ok_jump_pos, ok_pos);
}

pub fn emitStoreAddressWithOffset(
    allocator: std.mem.Allocator,
    machine_code: *std.ArrayList(u8),
    offset: u32,
    access_size: u8,
) !void {
    try emitAddressWithOffset(allocator, machine_code, offset, access_size);
}

pub fn readBlockType(dec: *Decoder) !void {
    const byte = try dec.readByte();
    if (byte == 0x40) return;
    switch (byte) {
        0x7F, 0x7E, 0x7D, 0x7C, 0x7B, 0x70, 0x6F, 0x6E, 0x6D, 0x6C, 0x6B, 0x6A => return,
        0x63, 0x64 => {
            _ = try dec.readVarInt(i64);
            return;
        },
        else => {
            dec.pos -= 1;
            _ = try dec.readVarInt(i32);
        },
    }
}

/// Emits numeric, comparison, bitwise, and linear memory operations.
/// Returns `false` if the decoder reached EOF prematurely.
pub fn emitNumericOrMemoryOp(
    allocator: std.mem.Allocator,
    machine_code: *std.ArrayList(u8),
    dec: *Decoder,
    opcode: u8,
) !bool {
    switch (opcode) {
        0x41 => { // i32.const
            const val = dec.readVarInt(i32) catch return false;
            try machine_code.append(allocator, 0x68);
            var buf: [4]u8 = undefined;
            std.mem.writeInt(i32, &buf, val, .little);
            try machine_code.appendSlice(allocator, &buf);
        },
        0x42 => { // i64.const
            const val = dec.readVarInt(i64) catch return false;
            try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0xB8 });
            var buf: [8]u8 = undefined;
            std.mem.writeInt(i64, &buf, val, .little);
            try machine_code.appendSlice(allocator, &buf);
            try machine_code.append(allocator, 0x50);
        },
        0x43 => { // f32.const
            const raw_bytes = dec.readBytes(4) catch return false;
            const bits = std.mem.readInt(u32, raw_bytes[0..4], .little);
            try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0xB8 });
            var buf: [8]u8 = @splat(0);
            std.mem.writeInt(u32, buf[0..4], bits, .little);
            try machine_code.appendSlice(allocator, &buf);
            try machine_code.append(allocator, 0x50);
        },
        0x44 => { // f64.const
            const raw_bytes = dec.readBytes(8) catch return false;
            const bits = std.mem.readInt(u64, raw_bytes[0..8], .little);
            try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0xB8 });
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, bits, .little);
            try machine_code.appendSlice(allocator, &buf);
            try machine_code.append(allocator, 0x50);
        },
        0x6A => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x59, 0x01, 0xD1, 0x51 }),
        0x7C => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x59, 0x48, 0x01, 0xD1, 0x51 }),
        0x6B => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x59, 0x29, 0xD1, 0x51 }),
        0x7D => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x59, 0x48, 0x29, 0xD1, 0x51 }),
        0x6C => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x0F, 0xAF, 0xC2, 0x50 }),
        0x7E => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x48, 0x0F, 0xAF, 0xC2, 0x50 }),
        0x71 => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x59, 0x21, 0xD1, 0x51 }),
        0x83 => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x59, 0x48, 0x21, 0xD1, 0x51 }),
        0x72 => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x59, 0x09, 0xD1, 0x51 }),
        0x84 => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x59, 0x48, 0x09, 0xD1, 0x51 }),
        0x73 => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x59, 0x31, 0xD1, 0x51 }),
        0x85 => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x59, 0x48, 0x31, 0xD1, 0x51 }),
        0x74 => try machine_code.appendSlice(allocator, &[_]u8{ 0x59, 0x58, 0xD3, 0xE0, 0x50 }),
        0x86 => try machine_code.appendSlice(allocator, &[_]u8{ 0x59, 0x58, 0x48, 0xD3, 0xE0, 0x50 }),
        0x75 => try machine_code.appendSlice(allocator, &[_]u8{ 0x59, 0x58, 0xD3, 0xF8, 0x50 }),
        0x87 => try machine_code.appendSlice(allocator, &[_]u8{ 0x59, 0x58, 0x48, 0xD3, 0xF8, 0x50 }),
        0x76 => try machine_code.appendSlice(allocator, &[_]u8{ 0x59, 0x58, 0xD3, 0xE8, 0x50 }),
        0x88 => try machine_code.appendSlice(allocator, &[_]u8{ 0x59, 0x58, 0x48, 0xD3, 0xE8, 0x50 }),
        0x77 => try machine_code.appendSlice(allocator, &[_]u8{ 0x59, 0x58, 0xD3, 0xC0, 0x50 }),
        0x89 => try machine_code.appendSlice(allocator, &[_]u8{ 0x59, 0x58, 0x48, 0xD3, 0xC0, 0x50 }),
        0x78 => try machine_code.appendSlice(allocator, &[_]u8{ 0x59, 0x58, 0xD3, 0xC8, 0x50 }),
        0x8A => try machine_code.appendSlice(allocator, &[_]u8{ 0x59, 0x58, 0x48, 0xD3, 0xC8, 0x50 }),
        0x45 => try machine_code.appendSlice(allocator, &[_]u8{ 0x58, 0x85, 0xC0, 0x0F, 0x94, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x50 => try machine_code.appendSlice(allocator, &[_]u8{ 0x58, 0x48, 0x85, 0xC0, 0x0F, 0x94, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x46 => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x39, 0xD0, 0x0F, 0x94, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x51 => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x48, 0x39, 0xD0, 0x0F, 0x94, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x47 => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x39, 0xD0, 0x0F, 0x95, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x52 => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x48, 0x39, 0xD0, 0x0F, 0x95, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x48 => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x39, 0xD0, 0x0F, 0x9C, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x53 => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x48, 0x39, 0xD0, 0x0F, 0x9C, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x49 => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x39, 0xD0, 0x0F, 0x92, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x54 => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x48, 0x39, 0xD0, 0x0F, 0x92, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x4A => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x39, 0xD0, 0x0F, 0x9F, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x55 => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x48, 0x39, 0xD0, 0x0F, 0x9F, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x4B => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x39, 0xD0, 0x0F, 0x97, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x56 => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x48, 0x39, 0xD0, 0x0F, 0x97, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x4C => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x39, 0xD0, 0x0F, 0x9E, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x57 => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x48, 0x39, 0xD0, 0x0F, 0x9E, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x4D => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x39, 0xD0, 0x0F, 0x96, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x58 => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x48, 0x39, 0xD0, 0x0F, 0x96, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x4E => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x39, 0xD0, 0x0F, 0x9D, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x59 => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x48, 0x39, 0xD0, 0x0F, 0x9D, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x4F => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x39, 0xD0, 0x0F, 0x93, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x5A => try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58, 0x48, 0x39, 0xD0, 0x0F, 0x93, 0xC0, 0x0F, 0xB6, 0xC0, 0x50 }),
        0x5B => try emit_float.emitCmp(allocator, machine_code, false, 0x94, false), // f32.eq
        0x5C => try emit_float.emitCmp(allocator, machine_code, false, 0x95, true), // f32.ne
        0x5D => try emit_float.emitCmp(allocator, machine_code, false, 0x92, false), // f32.lt
        0x5E => try emit_float.emitCmp(allocator, machine_code, false, 0x97, false), // f32.gt
        0x5F => try emit_float.emitCmp(allocator, machine_code, false, 0x96, false), // f32.le
        0x60 => try emit_float.emitCmp(allocator, machine_code, false, 0x93, false), // f32.ge
        0x61 => try emit_float.emitCmp(allocator, machine_code, true, 0x94, false), // f64.eq
        0x62 => try emit_float.emitCmp(allocator, machine_code, true, 0x95, true), // f64.ne
        0x63 => try emit_float.emitCmp(allocator, machine_code, true, 0x92, false), // f64.lt
        0x64 => try emit_float.emitCmp(allocator, machine_code, true, 0x97, false), // f64.gt
        0x65 => try emit_float.emitCmp(allocator, machine_code, true, 0x96, false), // f64.le
        0x66 => try emit_float.emitCmp(allocator, machine_code, true, 0x93, false), // f64.ge
        0x67 => try emit_bitcount.emitClz(allocator, machine_code, false), // i32.clz
        0x68 => try emit_bitcount.emitCtz(allocator, machine_code, false), // i32.ctz
        0x69 => try emit_bitcount.emitPopcnt(allocator, machine_code, false), // i32.popcnt
        0x79 => try emit_bitcount.emitClz(allocator, machine_code, true), // i64.clz
        0x7A => try emit_bitcount.emitCtz(allocator, machine_code, true), // i64.ctz
        0x7B => try emit_bitcount.emitPopcnt(allocator, machine_code, true), // i64.popcnt
        0x1A => try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0x83, 0xC4, 0x08 }),
        0x1B => try machine_code.appendSlice(allocator, &[_]u8{
            0x59, 0x5A, 0x58, 0x48, 0x85, 0xC9, 0x48, 0x0F, 0x44, 0xC2, 0x50,
        }),
        0xA7 => try machine_code.appendSlice(allocator, &[_]u8{ 0x58, 0x89, 0xC0, 0x50 }),
        0xA8 => try emit_conv.emitTrunc(allocator, machine_code, false, false, true), // i32.trunc_f32_s
        0xA9 => try emit_conv.emitTrunc(allocator, machine_code, false, false, false), // i32.trunc_f32_u
        0xAA => try emit_conv.emitTrunc(allocator, machine_code, false, true, true), // i32.trunc_f64_s
        0xAB => try emit_conv.emitTrunc(allocator, machine_code, false, true, false), // i32.trunc_f64_u
        0xAE => try emit_conv.emitTrunc(allocator, machine_code, true, false, true), // i64.trunc_f32_s
        0xAF => try emit_conv.emitTrunc(allocator, machine_code, true, false, false), // i64.trunc_f32_u
        0xB0 => try emit_conv.emitTrunc(allocator, machine_code, true, true, true), // i64.trunc_f64_s
        0xB1 => try emit_conv.emitTrunc(allocator, machine_code, true, true, false), // i64.trunc_f64_u
        0xB2 => try emit_conv.emitConvert(allocator, machine_code, false, false, true), // f32.convert_i32_s
        0xB3 => try emit_conv.emitConvert(allocator, machine_code, false, false, false), // f32.convert_i32_u
        0xB4 => try emit_conv.emitConvert(allocator, machine_code, false, true, true), // f32.convert_i64_s
        0xB5 => try emit_conv.emitConvert(allocator, machine_code, false, true, false), // f32.convert_i64_u
        0xB6 => try emit_conv.emitDemote(allocator, machine_code), // f32.demote_f64
        0xB7 => try emit_conv.emitConvert(allocator, machine_code, true, false, true), // f64.convert_i32_s
        0xB8 => try emit_conv.emitConvert(allocator, machine_code, true, false, false), // f64.convert_i32_u
        0xB9 => try emit_conv.emitConvert(allocator, machine_code, true, true, true), // f64.convert_i64_s
        0xBA => try emit_conv.emitConvert(allocator, machine_code, true, true, false), // f64.convert_i64_u
        0xBB => try emit_conv.emitPromote(allocator, machine_code), // f64.promote_f32
        0xBC...0xBF => {}, // reinterpret casts: the slot already holds the result bits
        0xAC => try machine_code.appendSlice(allocator, &[_]u8{ 0x58, 0x48, 0x63, 0xC0, 0x50 }),
        0xAD => try machine_code.appendSlice(allocator, &[_]u8{ 0x58, 0x89, 0xC0, 0x50 }),
        0x92 => try emitFloatBinOpNanCanonical(allocator, machine_code, false, 0x58), // f32.add
        0xA0 => try emitFloatBinOpNanCanonical(allocator, machine_code, true, 0x58), // f64.add
        0x93 => try emitFloatBinOpNanCanonical(allocator, machine_code, false, 0x5C), // f32.sub
        0xA1 => try emitFloatBinOpNanCanonical(allocator, machine_code, true, 0x5C), // f64.sub
        0x94 => try emitFloatBinOpNanCanonical(allocator, machine_code, false, 0x59), // f32.mul
        0xA2 => try emitFloatBinOpNanCanonical(allocator, machine_code, true, 0x59), // f64.mul
        0x95 => try emitFloatBinOpNanCanonical(allocator, machine_code, false, 0x5E), // f32.div
        0xA3 => try emitFloatBinOpNanCanonical(allocator, machine_code, true, 0x5E), // f64.div
        0x96 => try emit_float.emitMinMax(allocator, machine_code, false, false), // f32.min
        0xA4 => try emit_float.emitMinMax(allocator, machine_code, true, false), // f64.min
        0x97 => try emit_float.emitMinMax(allocator, machine_code, false, true), // f32.max
        0xA5 => try emit_float.emitMinMax(allocator, machine_code, true, true), // f64.max
        0x98 => try emit_float.emitCopysign(allocator, machine_code, false), // f32.copysign
        0xA6 => try emit_float.emitCopysign(allocator, machine_code, true), // f64.copysign
        0x8B => try emit_float.emitAbs(allocator, machine_code, false), // f32.abs
        0x99 => try emit_float.emitAbs(allocator, machine_code, true), // f64.abs
        0x8C => try emit_float.emitNeg(allocator, machine_code, false), // f32.neg
        0x9A => try emit_float.emitNeg(allocator, machine_code, true), // f64.neg
        0x8D => try emit_float.emitRound(allocator, machine_code, false, 2), // f32.ceil
        0x9B => try emit_float.emitRound(allocator, machine_code, true, 2), // f64.ceil
        0x8E => try emit_float.emitRound(allocator, machine_code, false, 1), // f32.floor
        0x9C => try emit_float.emitRound(allocator, machine_code, true, 1), // f64.floor
        0x8F => try emit_float.emitRound(allocator, machine_code, false, 3), // f32.trunc
        0x9D => try emit_float.emitRound(allocator, machine_code, true, 3), // f64.trunc
        0x90 => try emit_float.emitRound(allocator, machine_code, false, 0), // f32.nearest
        0x9E => try emit_float.emitRound(allocator, machine_code, true, 0), // f64.nearest
        0x91 => try emit_float.emitSqrt(allocator, machine_code, false), // f32.sqrt
        0x9F => try emit_float.emitSqrt(allocator, machine_code, true), // f64.sqrt
        0x28, 0x2A, 0x35 => {
            _ = dec.readVarUint(u32) catch return false;
            const offset = dec.readVarUint(u32) catch return false;
            try emitAddressWithOffset(allocator, machine_code, offset, 4);
            try machine_code.appendSlice(allocator, &[_]u8{ 0x8B, 0x00, 0x50 });
        },
        0x29, 0x2B => {
            _ = dec.readVarUint(u32) catch return false;
            const offset = dec.readVarUint(u32) catch return false;
            try emitAddressWithOffset(allocator, machine_code, offset, 8);
            try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0x8B, 0x00, 0x50 });
        },
        0x2C => {
            _ = dec.readVarUint(u32) catch return false;
            const offset = dec.readVarUint(u32) catch return false;
            try emitAddressWithOffset(allocator, machine_code, offset, 1);
            try machine_code.appendSlice(allocator, &[_]u8{ 0x0F, 0xBE, 0x00, 0x50 });
        },
        0x2D => {
            _ = dec.readVarUint(u32) catch return false;
            const offset = dec.readVarUint(u32) catch return false;
            try emitAddressWithOffset(allocator, machine_code, offset, 1);
            try machine_code.appendSlice(allocator, &[_]u8{ 0x0F, 0xB6, 0x00, 0x50 });
        },
        0x2E => {
            _ = dec.readVarUint(u32) catch return false;
            const offset = dec.readVarUint(u32) catch return false;
            try emitAddressWithOffset(allocator, machine_code, offset, 2);
            try machine_code.appendSlice(allocator, &[_]u8{ 0x0F, 0xBF, 0x00, 0x50 });
        },
        0x2F => {
            _ = dec.readVarUint(u32) catch return false;
            const offset = dec.readVarUint(u32) catch return false;
            try emitAddressWithOffset(allocator, machine_code, offset, 2);
            try machine_code.appendSlice(allocator, &[_]u8{ 0x0F, 0xB7, 0x00, 0x50 });
        },
        0x30 => {
            _ = dec.readVarUint(u32) catch return false;
            const offset = dec.readVarUint(u32) catch return false;
            try emitAddressWithOffset(allocator, machine_code, offset, 1);
            try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0x0F, 0xBE, 0x00, 0x50 });
        },
        0x31 => {
            _ = dec.readVarUint(u32) catch return false;
            const offset = dec.readVarUint(u32) catch return false;
            try emitAddressWithOffset(allocator, machine_code, offset, 1);
            try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0x0F, 0xB6, 0x00, 0x50 });
        },
        0x32 => {
            _ = dec.readVarUint(u32) catch return false;
            const offset = dec.readVarUint(u32) catch return false;
            try emitAddressWithOffset(allocator, machine_code, offset, 2);
            try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0x0F, 0xBF, 0x00, 0x50 });
        },
        0x33 => {
            _ = dec.readVarUint(u32) catch return false;
            const offset = dec.readVarUint(u32) catch return false;
            try emitAddressWithOffset(allocator, machine_code, offset, 2);
            try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0x0F, 0xB7, 0x00, 0x50 });
        },
        0x34 => {
            _ = dec.readVarUint(u32) catch return false;
            const offset = dec.readVarUint(u32) catch return false;
            try emitAddressWithOffset(allocator, machine_code, offset, 4);
            try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0x63, 0x00, 0x50 });
        },
        0x36, 0x38, 0x3E => {
            _ = dec.readVarUint(u32) catch return false;
            const offset = dec.readVarUint(u32) catch return false;
            try machine_code.appendSlice(allocator, &[_]u8{0x5A});
            try emitStoreAddressWithOffset(allocator, machine_code, offset, 4);
            try machine_code.appendSlice(allocator, &[_]u8{ 0x89, 0x10 });
        },
        0x37, 0x39 => {
            _ = dec.readVarUint(u32) catch return false;
            const offset = dec.readVarUint(u32) catch return false;
            try machine_code.appendSlice(allocator, &[_]u8{0x5A});
            try emitStoreAddressWithOffset(allocator, machine_code, offset, 8);
            try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0x89, 0x10 });
        },
        0x3A, 0x3C => {
            _ = dec.readVarUint(u32) catch return false;
            const offset = dec.readVarUint(u32) catch return false;
            try machine_code.appendSlice(allocator, &[_]u8{0x5A});
            try emitStoreAddressWithOffset(allocator, machine_code, offset, 1);
            try machine_code.appendSlice(allocator, &[_]u8{ 0x88, 0x10 });
        },
        0x3B, 0x3D => {
            _ = dec.readVarUint(u32) catch return false;
            const offset = dec.readVarUint(u32) catch return false;
            try machine_code.appendSlice(allocator, &[_]u8{0x5A});
            try emitStoreAddressWithOffset(allocator, machine_code, offset, 2);
            try machine_code.appendSlice(allocator, &[_]u8{ 0x66, 0x89, 0x10 });
        },
        0x3F => {
            _ = dec.readVarUint(u32) catch return false;
            try machine_code.appendSlice(allocator, &[_]u8{
                0x4D, 0x8B, 0x46, 0x08, 0x49, 0xC1, 0xE8, 0x10, 0x4C, 0x89, 0xC0, 0x50,
            });
        },
        0x40 => try emitMemoryGrow(allocator, machine_code, dec),
        0x6D => try emitIntDivRem(allocator, machine_code, false, true, true), // i32.div_s
        0x6E => try emitIntDivRem(allocator, machine_code, false, false, true), // i32.div_u
        0x6F => try emitIntDivRem(allocator, machine_code, false, true, false), // i32.rem_s
        0x70 => try emitIntDivRem(allocator, machine_code, false, false, false), // i32.rem_u
        0x7F => try emitIntDivRem(allocator, machine_code, true, true, true), // i64.div_s
        0x80 => try emitIntDivRem(allocator, machine_code, true, false, true), // i64.div_u
        0x81 => try emitIntDivRem(allocator, machine_code, true, true, false), // i64.rem_s
        0x82 => try emitIntDivRem(allocator, machine_code, true, false, false), // i64.rem_u
        0xC0 => try machine_code.appendSlice(allocator, &[_]u8{ 0x58, 0x0F, 0xBE, 0xC0, 0x50 }),
        0xC1 => try machine_code.appendSlice(allocator, &[_]u8{ 0x58, 0x0F, 0xBF, 0xC0, 0x50 }),
        0xC2 => try machine_code.appendSlice(allocator, &[_]u8{ 0x58, 0x48, 0x0F, 0xBE, 0xC0, 0x50 }),
        0xC3 => try machine_code.appendSlice(allocator, &[_]u8{ 0x58, 0x48, 0x0F, 0xBF, 0xC0, 0x50 }),
        0xC4 => try machine_code.appendSlice(allocator, &[_]u8{ 0x58, 0x48, 0x63, 0xC0, 0x50 }),
        0xFC => {
            const sub = dec.readVarUint(u32) catch return false;
            switch (sub) {
                0 => try emit_conv.emitTruncSat(allocator, machine_code, false, false, true), // i32.trunc_sat_f32_s
                1 => try emit_conv.emitTruncSat(allocator, machine_code, false, false, false), // i32.trunc_sat_f32_u
                2 => try emit_conv.emitTruncSat(allocator, machine_code, false, true, true), // i32.trunc_sat_f64_s
                3 => try emit_conv.emitTruncSat(allocator, machine_code, false, true, false), // i32.trunc_sat_f64_u
                4 => try emit_conv.emitTruncSat(allocator, machine_code, true, false, true), // i64.trunc_sat_f32_s
                5 => try emit_conv.emitTruncSat(allocator, machine_code, true, false, false), // i64.trunc_sat_f32_u
                6 => try emit_conv.emitTruncSat(allocator, machine_code, true, true, true), // i64.trunc_sat_f64_s
                7 => try emit_conv.emitTruncSat(allocator, machine_code, true, true, false), // i64.trunc_sat_f64_u
                else => return error.UnsupportedOpcode,
            }
        },
        else => return error.UnsupportedOpcode,
    }
    return true;
}

fn emitMemoryGrow(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), dec: *Decoder) !void {
    _ = dec.readVarUint(u32) catch return error.UnexpectedEof;
    try machine_code.appendSlice(allocator, &[_]u8{ 0x58, 0x85, 0xC0, 0x75, 0 });
    const jnz_call_pos = machine_code.items.len - 1;

    try machine_code.appendSlice(allocator, &[_]u8{
        0x4D, 0x8B, 0x46, @offsetOf(aot.VmContext, "memory_size"),
        0x49, 0xC1, 0xE8, 0x10,
        0x4C, 0x89, 0xC0, 0xEB,
        0,
    });
    const jmp_done_fast_pos = machine_code.items.len - 1;

    try patchRel8(machine_code.items, jnz_call_pos, machine_code.items.len);
    if (comptime builtin.os.tag == .windows) {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x4C, 0x89, 0xF1, 0x89,                                        0xC2,
            0x4D, 0x8B, 0x5E, @offsetOf(aot.VmContext, "memory_grow_ptr"), 0x4D,
            0x85, 0xDB, 0x74, 0,
        });
    } else {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x4C, 0x89, 0xF7, 0x89,                                        0xC6,
            0x4D, 0x8B, 0x5E, @offsetOf(aot.VmContext, "memory_grow_ptr"), 0x4D,
            0x85, 0xDB, 0x74, 0,
        });
    }
    const jz_fail_pos = machine_code.items.len - 1;

    try machine_code.appendSlice(allocator, &[_]u8{ 0x49, 0x89, 0xE2, 0x48, 0x83, 0xE4, 0xF0 });
    if (comptime builtin.os.tag == .windows) {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x48, 0x83, 0xEC, 0x30, 0x4C, 0x89, 0x54, 0x24, 0x20,
            0x41, 0xFF, 0xD3, 0x48, 0x8B, 0x64, 0x24, 0x20,
        });
    } else {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x48, 0x83, 0xEC, 0x10, 0x4C, 0x89, 0x14, 0x24,
            0x41, 0xFF, 0xD3, 0x48, 0x8B, 0x24, 0x24,
        });
    }
    try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0x63, 0xC0, 0xEB, 0 });
    const jmp_done_ok_pos = machine_code.items.len - 1;

    try patchRel8(machine_code.items, jz_fail_pos, machine_code.items.len);
    try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0xC7, 0xC0, 0xFF, 0xFF, 0xFF, 0xFF });

    const done_pos = machine_code.items.len;
    try patchRel8(machine_code.items, jmp_done_fast_pos, done_pos);
    try patchRel8(machine_code.items, jmp_done_ok_pos, done_pos);
    try machine_code.append(allocator, 0x50);
}

fn emitIntDivRem(
    allocator: std.mem.Allocator,
    machine_code: *std.ArrayList(u8),
    is_64: bool,
    is_signed: bool,
    is_div: bool,
) !void {
    try machine_code.appendSlice(allocator, &[_]u8{ 0x59, 0x58 }); // pop rcx (divisor); pop rax (dividend)
    if (is_64) {
        try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0x85, 0xC9, 0x74, 0 }); // test rcx, rcx; jz trap
    } else {
        try machine_code.appendSlice(allocator, &[_]u8{ 0x85, 0xC9, 0x74, 0 }); // test ecx, ecx; jz trap
    }
    const jz_zero_pos = machine_code.items.len - 1;

    var je_ovf_pos: ?usize = null;
    if (is_signed) {
        if (is_64) {
            try machine_code.appendSlice(allocator, &[_]u8{
                0x49, 0xB8, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x80,
                0x4C, 0x39, 0xC0, 0x75, 0, // jne do_op
            });
            const jne_pos = machine_code.items.len - 1;
            try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0x83, 0xF9, 0xFF }); // cmp rcx, -1
            if (is_div) {
                try machine_code.appendSlice(allocator, &[_]u8{ 0x74, 0 }); // je trap
                je_ovf_pos = machine_code.items.len - 1;
                try patchRel8(machine_code.items, jne_pos, machine_code.items.len);
            } else {
                try machine_code.appendSlice(allocator, &[_]u8{ 0x75, 0x04, 0x31, 0xD2, 0xEB, 0 }); // jne do_op; xor edx, edx; jmp done_rem0
                const rem0_done_pos = machine_code.items.len - 1;
                try patchRel8(machine_code.items, jne_pos, machine_code.items.len);
                try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0x99, 0x48, 0xF7, 0xF9 }); // cqo; idiv rcx
                try patchRel8(machine_code.items, rem0_done_pos, machine_code.items.len);
                try machine_code.append(allocator, 0x52); // push rdx
                try machine_code.appendSlice(allocator, &[_]u8{ 0xEB, 0 });
                const jmp_done_pos = machine_code.items.len - 1;
                const trap_pos = machine_code.items.len;
                try patchRel8(machine_code.items, jz_zero_pos, trap_pos);
                try emitTrapCall(allocator, machine_code);
                try patchRel8(machine_code.items, jmp_done_pos, machine_code.items.len);
                return;
            }
            try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0x99, 0x48, 0xF7, 0xF9 }); // cqo; idiv rcx
            try machine_code.append(allocator, 0x50); // push rax
        } else {
            try machine_code.appendSlice(allocator, &[_]u8{
                0x3D, 0x00, 0x00, 0x00, 0x80,
                0x75, 0, // jne do_op
            });
            const jne_pos = machine_code.items.len - 1;
            try machine_code.appendSlice(allocator, &[_]u8{ 0x83, 0xF9, 0xFF }); // cmp ecx, -1
            if (is_div) {
                try machine_code.appendSlice(allocator, &[_]u8{ 0x74, 0 }); // je trap
                je_ovf_pos = machine_code.items.len - 1;
                try patchRel8(machine_code.items, jne_pos, machine_code.items.len);
                try machine_code.appendSlice(allocator, &[_]u8{ 0x99, 0xF7, 0xF9, 0x48, 0x63, 0xC0, 0x50 });
            } else {
                try machine_code.appendSlice(allocator, &[_]u8{ 0x75, 0x04, 0x31, 0xD2, 0xEB, 0 }); // jne do_op; xor edx, edx; jmp push_rem
                const rem0_done_pos = machine_code.items.len - 1;
                try patchRel8(machine_code.items, jne_pos, machine_code.items.len);
                try machine_code.appendSlice(allocator, &[_]u8{ 0x99, 0xF7, 0xF9 }); // cdq; idiv ecx
                try patchRel8(machine_code.items, rem0_done_pos, machine_code.items.len);
                try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0x63, 0xD2, 0x52 }); // movsxd rdx, edx; push rdx
                try machine_code.appendSlice(allocator, &[_]u8{ 0xEB, 0 });
                const jmp_done_pos = machine_code.items.len - 1;
                const trap_pos = machine_code.items.len;
                try patchRel8(machine_code.items, jz_zero_pos, trap_pos);
                try emitTrapCall(allocator, machine_code);
                try patchRel8(machine_code.items, jmp_done_pos, machine_code.items.len);
                return;
            }
        }
    } else {
        if (is_64) {
            try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0x31, 0xD2, 0x48, 0xF7, 0xF1 }); // xor rdx, rdx; div rcx
        } else {
            try machine_code.appendSlice(allocator, &[_]u8{ 0x31, 0xD2, 0xF7, 0xF1 }); // xor edx, edx; div ecx
        }
        try machine_code.append(allocator, if (is_div) 0x50 else 0x52); // push rax / push rdx
    }

    try machine_code.appendSlice(allocator, &[_]u8{ 0xEB, 0 }); // jmp done
    const jmp_done_pos = machine_code.items.len - 1;

    const trap_pos = machine_code.items.len;
    try patchRel8(machine_code.items, jz_zero_pos, trap_pos);
    if (je_ovf_pos) |p| try patchRel8(machine_code.items, p, trap_pos);
    try emitTrapCall(allocator, machine_code);

    try patchRel8(machine_code.items, jmp_done_pos, machine_code.items.len);
}
