const std = @import("std");
const jit_disp = @import("dispatcher.zig");
const traps = @import("../vm/traps.zig");
const JitContext = jit_disp.JitContext;

pub fn jit_v128_const(ctx: *JitContext, low: u64, high: u64) callconv(.c) *const u128 {
    const idx = ctx.simd_index;
    ctx.simd_index = (idx + 1) % 1024;
    ctx.simd_pool[idx] = @as(u128, low) | (@as(u128, high) << 64);
    return &ctx.simd_pool[idx];
}

pub fn jit_v128_load(ctx: *JitContext, base_addr: u64, offset: u32, mem_idx: u32) callconv(.c) *const u128 {
    const total_addr = std.math.add(u64, base_addr, offset) catch {
        traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    };
    const end_addr = std.math.add(u64, total_addr, 16) catch {
        traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    };
    const mem_base: ?[*]u8 = if (mem_idx == 0)
        ctx.memory_base
    else if (mem_idx < 16)
        ctx.memories_bases[mem_idx]
    else
        null;
    const mem_size: usize = if (mem_idx == 0)
        ctx.memory_size
    else if (mem_idx < 16)
        ctx.memories_sizes[mem_idx]
    else
        0;
    if (mem_base == null or end_addr > mem_size) {
        traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    }
    const idx = ctx.simd_index;
    ctx.simd_index = (idx + 1) % 1024;
    const src_ptr = mem_base.? + total_addr;
    @memcpy(std.mem.asBytes(&ctx.simd_pool[idx]), src_ptr[0..16]);
    return &ctx.simd_pool[idx];
}

pub fn jit_i8x16_add(ctx: *JitContext, a_ptr: *const u128, b_ptr: *const u128) callconv(.c) *const u128 {
    const idx = ctx.simd_index;
    ctx.simd_index = (idx + 1) % 1024;
    const a: @Vector(16, u8) = @bitCast(a_ptr.*);
    const b: @Vector(16, u8) = @bitCast(b_ptr.*);
    const res = a +% b;
    ctx.simd_pool[idx] = @bitCast(res);
    return &ctx.simd_pool[idx];
}

pub fn jit_i32x4_add(ctx: *JitContext, a_ptr: *const u128, b_ptr: *const u128) callconv(.c) *const u128 {
    const idx = ctx.simd_index;
    ctx.simd_index = (idx + 1) % 1024;
    const a: @Vector(4, u32) = @bitCast(a_ptr.*);
    const b: @Vector(4, u32) = @bitCast(b_ptr.*);
    const res = a +% b;
    ctx.simd_pool[idx] = @bitCast(res);
    return &ctx.simd_pool[idx];
}

pub fn jit_i8x16_shuffle(ctx: *JitContext, a_ptr: *const u128, b_ptr: *const u128, mask_lo: u64, mask_hi: u64) callconv(.c) *const u128 {
    const idx = ctx.simd_index;
    ctx.simd_index = (idx + 1) % 1024;
    const a: [16]u8 = @bitCast(a_ptr.*);
    const b: [16]u8 = @bitCast(b_ptr.*);
    const mask: [16]u8 = @bitCast(@as(u128, mask_lo) | (@as(u128, mask_hi) << 64));
    var res: [16]u8 = undefined;
    for (0..16) |i| {
        const lane = mask[i] & 31;
        res[i] = if (lane < 16) a[lane] else b[lane - 16];
    }
    ctx.simd_pool[idx] = @bitCast(res);
    return &ctx.simd_pool[idx];
}

pub fn jit_v128_and(ctx: *JitContext, a_ptr: *const u128, b_ptr: *const u128) callconv(.c) *const u128 {
    const idx = ctx.simd_index;
    ctx.simd_index = (idx + 1) % 1024;
    ctx.simd_pool[idx] = a_ptr.* & b_ptr.*;
    return &ctx.simd_pool[idx];
}

pub fn jit_v128_or(ctx: *JitContext, a_ptr: *const u128, b_ptr: *const u128) callconv(.c) *const u128 {
    const idx = ctx.simd_index;
    ctx.simd_index = (idx + 1) % 1024;
    ctx.simd_pool[idx] = a_ptr.* | b_ptr.*;
    return &ctx.simd_pool[idx];
}

pub fn jit_v128_xor(ctx: *JitContext, a_ptr: *const u128, b_ptr: *const u128) callconv(.c) *const u128 {
    const idx = ctx.simd_index;
    ctx.simd_index = (idx + 1) % 1024;
    ctx.simd_pool[idx] = a_ptr.* ^ b_ptr.*;
    return &ctx.simd_pool[idx];
}

pub fn jit_v128_not(ctx: *JitContext, a_ptr: *const u128) callconv(.c) *const u128 {
    const idx = ctx.simd_index;
    ctx.simd_index = (idx + 1) % 1024;
    ctx.simd_pool[idx] = ~a_ptr.*;
    return &ctx.simd_pool[idx];
}

/// i16x8.relaxed_dot_i8x16_i7x16_s: pairwise products of two
/// signed byte vectors, summed into wrapping i16 lanes. This is
/// the interpreter's reading of the operation, computed in the
/// open so the compiled paths can be held to it lane by lane.
pub fn jit_relaxed_dot_i8x16_i7x16_s(ctx: *JitContext, a_ptr: *const u128, b_ptr: *const u128) callconv(.c) *const u128 {
    const idx = ctx.simd_index;
    ctx.simd_index = (idx + 1) % 1024;
    const a: [16]i8 = @bitCast(a_ptr.*);
    const b: [16]i8 = @bitCast(b_ptr.*);
    var res: [8]i16 = undefined;
    for (0..8) |i| {
        res[i] = @as(i16, a[2 * i]) *% @as(i16, b[2 * i]) +% @as(i16, a[2 * i + 1]) *% @as(i16, b[2 * i + 1]);
    }
    ctx.simd_pool[idx] = @bitCast(res);
    return &ctx.simd_pool[idx];
}

pub fn jit_dot_i16x8_s(ctx: *JitContext, a_ptr: *const u128, b_ptr: *const u128) callconv(.c) *const u128 {
    const idx = ctx.simd_index;
    ctx.simd_index = (idx + 1) % 1024;
    const a: [8]i16 = @bitCast(a_ptr.*);
    const b: [8]i16 = @bitCast(b_ptr.*);
    var res: [4]i32 = undefined;
    for (0..4) |i| {
        res[i] = @as(i32, a[2 * i]) *% @as(i32, b[2 * i]) +% @as(i32, a[2 * i + 1]) *% @as(i32, b[2 * i + 1]);
    }
    ctx.simd_pool[idx] = @bitCast(res);
    return &ctx.simd_pool[idx];
}

/// i32x4.relaxed_dot_i8x16_i7x16_add_s: groups of four signed
/// products summed in i32, plus the accumulator operand.
pub fn jit_relaxed_dot_i8x16_i7x16_add_s(ctx: *JitContext, a_ptr: *const u128, b_ptr: *const u128, c_ptr: *const u128) callconv(.c) *const u128 {
    const idx = ctx.simd_index;
    ctx.simd_index = (idx + 1) % 1024;
    const a: [16]i8 = @bitCast(a_ptr.*);
    const b: [16]i8 = @bitCast(b_ptr.*);
    const c: [4]i32 = @bitCast(c_ptr.*);
    var res: [4]i32 = undefined;
    for (0..4) |i| {
        var acc: i32 = c[i];
        for (0..4) |j| {
            acc +%= @as(i32, a[4 * i + j]) * @as(i32, b[4 * i + j]);
        }
        res[i] = acc;
    }
    ctx.simd_pool[idx] = @bitCast(res);
    return &ctx.simd_pool[idx];
}
