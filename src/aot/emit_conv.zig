// x86_64 emission for the conversion operations: the trapping and
// saturating float-to-int truncations, the int-to-float conversions,
// demote and promote, and the reinterpret casts. emit_ops.zig
// delegates here. Operands arrive as raw bit patterns in 64-bit
// slots on the machine stack (the low 32 bits carry an f32 or an
// i32), the convention every emitter in emit_ops.zig follows, and
// results return the same way.
//
// The semantics mirror the interpreter, which is the spec. The
// trapping truncations test the truncated value in the float
// domain: a NaN traps, and the value must satisfy min <= t < max
// for the target type, against the exact power-of-two bounds. Only
// then does CVTT convert, so its indefinite result for an
// out-of-range input is unreachable. The saturating forms clamp to
// the target range in the same domain, with a NaN becoming zero.
// CVTT has no unsigned form: an in-range unsigned value below the
// half range converts directly, and a value above it converts as
// (t - 2^(N-1)) with the half range added back in the integer
// domain. The int-to-float conversions use CVTSI2SS/CVTSI2SD,
// whose round-to-nearest-even is the spec's rounding; an unsigned
// 64-bit source takes the halving sequence -- convert
// (x >> 1) | (x & 1) and double it -- which is exact because the
// doubling of a float is exact and the low bit rides along as the
// sticky bit of the halved value. Demote and promote canonicalise a
// NaN result, like every other arithmetic float op in this backend.
// The reinterpret casts emit nothing: the bits in the slot already
// are the result, payload and all.

const std = @import("std");
const emit_ops = @import("emit_ops.zig");

fn patchRel32(code: []u8, disp_pos: usize, target_pos: usize) !void {
    const rel = @as(i64, @intCast(target_pos)) - @as(i64, @intCast(disp_pos + 4));
    var buf: [4]u8 = undefined;
    std.mem.writeInt(i32, &buf, std.math.cast(i32, rel) orelse return error.RelocationOverflow, .little);
    @memcpy(code[disp_pos .. disp_pos + 4], &buf);
}

// Pops the operand slot and leaves the value in xmm0 as an f64; an
// f32 source widens exactly, so every check below runs in one
// domain, the same shape the AArch64 emitter uses.
fn emitLoadAsF64(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), src64: bool) !void {
    try machine_code.append(allocator, 0x58); // pop rax
    if (src64) {
        try machine_code.appendSlice(allocator, &[_]u8{ 0x66, 0x48, 0x0F, 0x6E, 0xC0 }); // movq xmm0, rax
    } else {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x66, 0x0F, 0x6E, 0xC0, // movd xmm0, eax
            0xF3, 0x0F, 0x5A, 0xC0, // cvtss2sd xmm0, xmm0
        });
    }
}

// Loads an f64 bit pattern into xmm1 through rax (scratch here: the
// operand already lives in xmm0).
fn emitLoadBound(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), bits: u64) !void {
    try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0xB8 }); // mov rax, imm64
    try machine_code.appendSlice(allocator, std.mem.asBytes(&bits));
    try machine_code.appendSlice(allocator, &[_]u8{ 0x66, 0x48, 0x0F, 0x6E, 0xC8 }); // movq xmm1, rax
}

fn hiBoundBits(dst64: bool, signed: bool) u64 {
    if (dst64) return if (signed) 0x43E0_0000_0000_0000 else 0x43F0_0000_0000_0000; // 2^63 / 2^64
    return if (signed) 0x41E0_0000_0000_0000 else 0x41F0_0000_0000_0000; // 2^31 / 2^32
}

fn loBoundBits(dst64: bool) u64 {
    return if (dst64) 0xC3E0_0000_0000_0000 else 0xC1E0_0000_0000_0000; // -2^63 / -2^31
}

// Converts the value in xmm0, already known to satisfy
// min <= t < max for the target type, into rax.
fn emitCvttChecked(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), dst64: bool, signed: bool) !void {
    if (signed) {
        if (dst64) {
            try machine_code.appendSlice(allocator, &[_]u8{ 0xF2, 0x48, 0x0F, 0x2C, 0xC0 }); // cvttsd2si rax, xmm0
        } else {
            try machine_code.appendSlice(allocator, &[_]u8{ 0xF2, 0x0F, 0x2C, 0xC0 }); // cvttsd2si eax, xmm0
        }
        return;
    }
    const half_bits: u64 = if (dst64) 0x43E0_0000_0000_0000 else 0x41E0_0000_0000_0000; // 2^63 / 2^31
    try emitLoadBound(allocator, machine_code, half_bits);
    try machine_code.appendSlice(allocator, &[_]u8{
        0x66, 0x0F, 0x2E, 0xC1, // ucomisd xmm0, xmm1
        0x0F, 0x82, 0, 0, 0, 0, // jb simple
    });
    const jb_pos = machine_code.items.len - 4;
    try machine_code.appendSlice(allocator, &[_]u8{ 0xF2, 0x0F, 0x5C, 0xC1 }); // subsd xmm0, xmm1
    if (dst64) {
        try machine_code.appendSlice(allocator, &[_]u8{
            0xF2, 0x48, 0x0F, 0x2C, 0xC0, // cvttsd2si rax, xmm0
            0x48, 0xB9, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x80, // mov rcx, 0x8000000000000000
            0x48, 0x31, 0xC8, // xor rax, rcx (adding 2^63 flips the top bit)
        });
    } else {
        try machine_code.appendSlice(allocator, &[_]u8{
            0xF2, 0x0F, 0x2C, 0xC0, // cvttsd2si eax, xmm0
            0x81, 0xC0, 0x00, 0x00, 0x00, 0x80, // add eax, 0x80000000 (2^31 mod 2^32)
        });
    }
    try machine_code.appendSlice(allocator, &[_]u8{ 0xE9, 0, 0, 0, 0 }); // jmp done
    const jmp_pos = machine_code.items.len - 4;
    try patchRel32(machine_code.items, jb_pos, machine_code.items.len);
    if (dst64) {
        try machine_code.appendSlice(allocator, &[_]u8{ 0xF2, 0x48, 0x0F, 0x2C, 0xC0 }); // cvttsd2si rax, xmm0
    } else {
        try machine_code.appendSlice(allocator, &[_]u8{ 0xF2, 0x0F, 0x2C, 0xC0 }); // cvttsd2si eax, xmm0
    }
    try patchRel32(machine_code.items, jmp_pos, machine_code.items.len);
}

pub fn emitTrunc(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), dst64: bool, src64: bool, signed: bool) !void {
    try emitLoadAsF64(allocator, machine_code, src64);
    try machine_code.appendSlice(allocator, &[_]u8{ 0x66, 0x0F, 0x3A, 0x0B, 0xC0, 0x03 }); // roundsd xmm0, xmm0, 3 (t = trunc(x))
    var trap_patches: [3]usize = undefined;
    var n: usize = 0;
    try machine_code.appendSlice(allocator, &[_]u8{
        0x66, 0x0F, 0x2E, 0xC0, // ucomisd xmm0, xmm0
        0x0F, 0x8A, 0, 0, 0, 0, // jp trap (NaN)
    });
    trap_patches[n] = machine_code.items.len - 4;
    n += 1;
    try emitLoadBound(allocator, machine_code, hiBoundBits(dst64, signed));
    try machine_code.appendSlice(allocator, &[_]u8{
        0x66, 0x0F, 0x2E, 0xC1, // ucomisd xmm0, xmm1
        0x0F, 0x83, 0, 0, 0, 0, // jae trap (t >= max)
    });
    trap_patches[n] = machine_code.items.len - 4;
    n += 1;
    if (signed) {
        try emitLoadBound(allocator, machine_code, loBoundBits(dst64));
    } else {
        try emitLoadBound(allocator, machine_code, 0); // 0.0
    }
    try machine_code.appendSlice(allocator, &[_]u8{
        0x66, 0x0F, 0x2E, 0xC1, // ucomisd xmm0, xmm1
        0x0F, 0x82, 0, 0, 0, 0, // jb trap (t < min; -0.0 compares equal to 0.0)
    });
    trap_patches[n] = machine_code.items.len - 4;
    n += 1;
    try emitCvttChecked(allocator, machine_code, dst64, signed);
    try machine_code.append(allocator, 0x50); // push rax
    try machine_code.appendSlice(allocator, &[_]u8{ 0xE9, 0, 0, 0, 0 }); // jmp done
    const jmp_pos = machine_code.items.len - 4;
    const trap_pos = machine_code.items.len;
    for (trap_patches[0..n]) |p| try patchRel32(machine_code.items, p, trap_pos);
    try emit_ops.emitTrapCall(allocator, machine_code);
    try patchRel32(machine_code.items, jmp_pos, machine_code.items.len);
}

fn emitLoadResultConst(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), dst64: bool, bits: u64) !void {
    if (dst64) {
        try machine_code.appendSlice(allocator, &[_]u8{ 0x48, 0xB8 }); // mov rax, imm64
        try machine_code.appendSlice(allocator, std.mem.asBytes(&bits));
    } else {
        try machine_code.append(allocator, 0xB8); // mov eax, imm32 (zero-extends)
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, @truncate(bits), .little);
        try machine_code.appendSlice(allocator, &buf);
    }
}

pub fn emitTruncSat(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), dst64: bool, src64: bool, signed: bool) !void {
    try emitLoadAsF64(allocator, machine_code, src64);
    try machine_code.appendSlice(allocator, &[_]u8{ 0x66, 0x0F, 0x3A, 0x0B, 0xC0, 0x03 }); // roundsd xmm0, xmm0, 3 (t = trunc(x))
    // A NaN becomes zero.
    try machine_code.appendSlice(allocator, &[_]u8{
        0x66, 0x0F, 0x2E, 0xC0, // ucomisd xmm0, xmm0
        0x0F, 0x8B, 0, 0, 0, 0, // jnp checked
    });
    const jnp_pos = machine_code.items.len - 4;
    try machine_code.appendSlice(allocator, &[_]u8{
        0x31, 0xC0, // xor eax, eax
        0x50, // push rax
        0xE9, 0, 0, 0, 0, // jmp done
    });
    const jmp_nan_pos = machine_code.items.len - 4;
    try patchRel32(machine_code.items, jnp_pos, machine_code.items.len);
    // Clamp branches divert to constant loads below; the in-range
    // value converts where it stands.
    try emitLoadBound(allocator, machine_code, hiBoundBits(dst64, signed));
    try machine_code.appendSlice(allocator, &[_]u8{
        0x66, 0x0F, 0x2E, 0xC1, // ucomisd xmm0, xmm1
        0x0F, 0x83, 0, 0, 0, 0, // jae clamp_hi
    });
    const jae_pos = machine_code.items.len - 4;
    if (signed) {
        try emitLoadBound(allocator, machine_code, loBoundBits(dst64));
    } else {
        try emitLoadBound(allocator, machine_code, 0); // 0.0
    }
    try machine_code.appendSlice(allocator, &[_]u8{
        0x66, 0x0F, 0x2E, 0xC1, // ucomisd xmm0, xmm1
        0x0F, 0x82, 0, 0, 0, 0, // jb clamp_lo
    });
    const jb_pos = machine_code.items.len - 4;
    try emitCvttChecked(allocator, machine_code, dst64, signed);
    try machine_code.append(allocator, 0x50); // push rax
    try machine_code.appendSlice(allocator, &[_]u8{ 0xE9, 0, 0, 0, 0 }); // jmp done
    const jmp_ok_pos = machine_code.items.len - 4;
    try patchRel32(machine_code.items, jae_pos, machine_code.items.len);
    const max_bits: u64 = if (signed) (if (dst64) 0x7FFF_FFFF_FFFF_FFFF else 0x7FFF_FFFF) else (if (dst64) 0xFFFF_FFFF_FFFF_FFFF else 0xFFFF_FFFF);
    try emitLoadResultConst(allocator, machine_code, dst64, max_bits);
    try machine_code.append(allocator, 0x50); // push rax
    try machine_code.appendSlice(allocator, &[_]u8{ 0xE9, 0, 0, 0, 0 }); // jmp done
    const jmp_hi_pos = machine_code.items.len - 4;
    try patchRel32(machine_code.items, jb_pos, machine_code.items.len);
    if (signed) {
        const min_bits: u64 = if (dst64) 0x8000_0000_0000_0000 else 0x8000_0000;
        try emitLoadResultConst(allocator, machine_code, dst64, min_bits);
    } else {
        try machine_code.appendSlice(allocator, &[_]u8{ 0x31, 0xC0 }); // xor eax, eax
    }
    try machine_code.append(allocator, 0x50); // push rax
    const done_pos = machine_code.items.len;
    try patchRel32(machine_code.items, jmp_nan_pos, done_pos);
    try patchRel32(machine_code.items, jmp_ok_pos, done_pos);
    try patchRel32(machine_code.items, jmp_hi_pos, done_pos);
}

pub fn emitConvert(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), dst64: bool, src64: bool, signed: bool) !void {
    try machine_code.append(allocator, 0x58); // pop rax
    if (!src64) {
        if (signed) {
            // cvtsi2s{d,s} xmm0, eax reads the low 32 bits as signed.
            if (dst64) {
                try machine_code.appendSlice(allocator, &[_]u8{ 0xF2, 0x0F, 0x2A, 0xC0 }); // cvtsi2sd xmm0, eax
            } else {
                try machine_code.appendSlice(allocator, &[_]u8{ 0xF3, 0x0F, 0x2A, 0xC0 }); // cvtsi2ss xmm0, eax
            }
        } else {
            try machine_code.appendSlice(allocator, &[_]u8{ 0x89, 0xC0 }); // mov eax, eax (zero-extend)
            if (dst64) {
                try machine_code.appendSlice(allocator, &[_]u8{ 0xF2, 0x48, 0x0F, 0x2A, 0xC0 }); // cvtsi2sd xmm0, rax
            } else {
                try machine_code.appendSlice(allocator, &[_]u8{ 0xF3, 0x48, 0x0F, 0x2A, 0xC0 }); // cvtsi2ss xmm0, rax
            }
        }
    } else if (signed) {
        if (dst64) {
            try machine_code.appendSlice(allocator, &[_]u8{ 0xF2, 0x48, 0x0F, 0x2A, 0xC0 }); // cvtsi2sd xmm0, rax
        } else {
            try machine_code.appendSlice(allocator, &[_]u8{ 0xF3, 0x48, 0x0F, 0x2A, 0xC0 }); // cvtsi2ss xmm0, rax
        }
    } else {
        // Unsigned i64: the signed instruction covers the lower
        // half of the range; the top half takes the halving
        // sequence from the header comment.
        try machine_code.appendSlice(allocator, &[_]u8{
            0x48, 0x85, 0xC0, // test rax, rax
            0x0F, 0x89, 0, 0, 0, 0, // jns simple
        });
        const jns_pos = machine_code.items.len - 4;
        try machine_code.appendSlice(allocator, &[_]u8{
            0x48, 0x89, 0xC1, // mov rcx, rax
            0x48, 0xC1, 0xE9, 0x01, // shr rcx, 1
            0x83, 0xE0, 0x01, // and eax, 1
            0x48, 0x09, 0xC1, // or rcx, rax
        });
        if (dst64) {
            try machine_code.appendSlice(allocator, &[_]u8{
                0xF2, 0x48, 0x0F, 0x2A, 0xC1, // cvtsi2sd xmm0, rcx
                0xF2, 0x0F, 0x58, 0xC0, // addsd xmm0, xmm0
            });
        } else {
            try machine_code.appendSlice(allocator, &[_]u8{
                0xF3, 0x48, 0x0F, 0x2A, 0xC1, // cvtsi2ss xmm0, rcx
                0xF3, 0x0F, 0x58, 0xC0, // addss xmm0, xmm0
            });
        }
        try machine_code.appendSlice(allocator, &[_]u8{ 0xE9, 0, 0, 0, 0 }); // jmp done
        const jmp_pos = machine_code.items.len - 4;
        try patchRel32(machine_code.items, jns_pos, machine_code.items.len);
        if (dst64) {
            try machine_code.appendSlice(allocator, &[_]u8{ 0xF2, 0x48, 0x0F, 0x2A, 0xC0 }); // cvtsi2sd xmm0, rax
        } else {
            try machine_code.appendSlice(allocator, &[_]u8{ 0xF3, 0x48, 0x0F, 0x2A, 0xC0 }); // cvtsi2ss xmm0, rax
        }
        try patchRel32(machine_code.items, jmp_pos, machine_code.items.len);
    }
    if (dst64) {
        try machine_code.appendSlice(allocator, &[_]u8{ 0x66, 0x48, 0x0F, 0x7E, 0xC0 }); // movq rax, xmm0
    } else {
        try machine_code.appendSlice(allocator, &[_]u8{ 0x66, 0x0F, 0x7E, 0xC0 }); // movd eax, xmm0
    }
    try machine_code.append(allocator, 0x50); // push rax
}

pub fn emitDemote(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8)) !void {
    try machine_code.appendSlice(allocator, &[_]u8{
        0x58, // pop rax
        0x66, 0x48, 0x0F, 0x6E, 0xC0, // movq xmm0, rax
        0xF2, 0x0F, 0x5A, 0xC0, // cvtsd2ss xmm0, xmm0
        0x0F, 0x2E, 0xC0, // ucomiss xmm0, xmm0
        0x7A, 0x06, // jp is_nan
        0x66, 0x0F, 0x7E, 0xC0, // movd eax, xmm0
        0xEB, 0x05, // jmp push
        // is_nan: mov eax, 0x7FC00000 (the canonical NaN)
        0xB8, 0x00,
        0x00, 0xC0,
        0x7F,
        0x50, // push rax
    });
}

pub fn emitPromote(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8)) !void {
    try machine_code.appendSlice(allocator, &[_]u8{
        0x58, // pop rax
        0x66, 0x0F, 0x6E, 0xC0, // movd xmm0, eax
        0xF3, 0x0F, 0x5A, 0xC0, // cvtss2sd xmm0, xmm0
        0x66, 0x0F, 0x2E, 0xC0, // ucomisd xmm0, xmm0
        0x7A, 0x07, // jp is_nan
        0x66, 0x48, 0x0F, 0x7E, 0xC0, // movq rax, xmm0
        0xEB, 0x0A, // jmp push
        // is_nan: mov rax, 0x7FF8000000000000 (the canonical NaN)
        0x48, 0xB8,
        0x00, 0x00,
        0x00, 0x00,
        0x00, 0x00,
        0xF8, 0x7F,
        0x50, // push rax
    });
}
