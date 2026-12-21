// x86_64 emission for the float operations beyond add/sub/mul/div:
// min, max, copysign, abs, neg, the rounding ops, sqrt, and the float
// comparisons. Operands arrive as raw bit patterns in 64-bit slots on
// the machine stack (the low 32 bits carry an f32), the convention
// every emitter in emit_ops.zig follows, and results return the same
// way.
//
// The semantics mirror the interpreter: a NaN produced by an
// arithmetic op is replaced by the canonical NaN, while the pure bit
// operations (abs, neg, copysign) preserve NaN payloads untouched.

const std = @import("std");

fn emitCanonicalResult(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), is_f64: bool) !void {
    // xmm0 holds the result; a NaN outcome is replaced by the
    // canonical NaN before the value returns to the operand stack,
    // the same tail the add/sub/mul/div emitter uses.
    if (is_f64) {
        try machine_code.appendSlice(allocator, &[_]u8{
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

pub fn emitMinMax(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), is_f64: bool, is_max: bool) !void {
    // Wasm min/max return a canonical NaN when either operand is a
    // NaN and pick the negative zero for min (the positive zero for
    // max) when the operands are opposite-signed zeros. The SSE
    // min/max instructions return the second operand in both cases,
    // so the unordered case diverts to the canonical NaN and the
    // equal case -- where only the signed zeros can differ in bits --
    // folds the two bit patterns with OR for min (the negative zero
    // wins) or AND for max (the positive zero wins). Distinct ordered
    // values go through MINSD/MAXSD themselves.
    if (is_f64) {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x5A, // pop rdx
            0x58, // pop rax
            0x66, 0x48, 0x0F, 0x6E, 0xC0, // movq xmm0, rax
            0x66, 0x48, 0x0F, 0x6E, 0xCA, // movq xmm1, rdx
            0x66, 0x0F, 0x2E, 0xC1, // ucomisd xmm0, xmm1
            0x7A, 0x12, // jp is_nan
            0x74, 0x0B, // je is_equal
            0xF2, 0x0F, if (is_max) @as(u8, 0x5F) else @as(u8, 0x5D), 0xC1, // minsd/maxsd xmm0, xmm1
            0x66, 0x48, 0x0F, 0x7E, 0xC0, // movq rax, xmm0
            0xEB, 0x0F, // jmp push
            // is_equal: or rax, rdx (min) / and rax, rdx (max)
            0x48, if (is_max) @as(u8, 0x21) else @as(u8, 0x09),
            0xD0,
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
            0x0F, 0x2E, 0xC1, // ucomiss xmm0, xmm1
            0x7A, 0x10, // jp is_nan
            0x74, 0x0A, // je is_equal
            0xF3, 0x0F, if (is_max) @as(u8, 0x5F) else @as(u8, 0x5D), 0xC1, // minss/maxss xmm0, xmm1
            0x66, 0x0F, 0x7E, 0xC0, // movd eax, xmm0
            0xEB,                                         0x09, // jmp push
            // is_equal: or eax, edx (min) / and eax, edx (max)
            if (is_max) @as(u8, 0x21) else @as(u8, 0x09), 0xD0,
            0xEB, 0x05, // jmp push
            // is_nan: mov eax, 0x7FC00000
            0xB8, 0x00,
            0x00, 0xC0,
            0x7F,
            0x50, // push rax
        });
    }
}

pub fn emitCmp(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), is_f64: bool, setcc: u8, or_parity: bool) !void {
    // UCOMISD/UCOMISS set PF on the unordered (NaN) outcome together
    // with CF and ZF, which would alias it onto the ordered less-than
    // and equal outcomes. The predicate's own SETcc is therefore
    // folded with the parity flag: AND with SETNP for every predicate
    // except ne, the one predicate that is true on unordered, which
    // ORs with SETP instead.
    try machine_code.appendSlice(allocator, &[_]u8{ 0x5A, 0x58 }); // pop rdx; pop rax
    if (is_f64) {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x66, 0x48, 0x0F, 0x6E, 0xC0, // movq xmm0, rax
            0x66, 0x48, 0x0F, 0x6E, 0xCA, // movq xmm1, rdx
            0x66, 0x0F, 0x2E, 0xC1, // ucomisd xmm0, xmm1
        });
    } else {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x66, 0x0F, 0x6E, 0xC0, // movd xmm0, eax
            0x66, 0x0F, 0x6E, 0xCA, // movd xmm1, edx
            0x0F, 0x2E, 0xC1, // ucomiss xmm0, xmm1
        });
    }
    try machine_code.appendSlice(allocator, &[_]u8{
        0x0F, setcc, 0xC0, // setcc al
        0x0F, if (or_parity) @as(u8, 0x9A) else @as(u8, 0x9B), 0xC1, // setp/setnp cl
        if (or_parity) @as(u8, 0x08) else @as(u8, 0x20), 0xC8, // or/and al, cl
        0x0F, 0xB6, 0xC0, // movzx eax, al
        0x50, // push rax
    });
}

pub fn emitCopysign(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), is_f64: bool) !void {
    // Pure bit composition, matching the interpreter: the magnitude
    // bits of the first operand with the sign bit of the second. A
    // NaN payload in the first operand is preserved.
    if (is_f64) {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x5A, 0x58, // pop rdx; pop rax
            0x48, 0xB9, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x7F, // mov rcx, 0x7FFFFFFFFFFFFFFF
            0x48, 0x21, 0xC8, // and rax, rcx
            0x48, 0xB9, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x80, // mov rcx, 0x8000000000000000
            0x48, 0x21, 0xCA, // and rdx, rcx
            0x48, 0x09, 0xD0, // or rax, rdx
            0x50, // push rax
        });
    } else {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x5A, 0x58, // pop rdx; pop rax
            0x25, 0xFF, 0xFF, 0xFF, 0x7F, // and eax, 0x7FFFFFFF
            0x81, 0xE2, 0x00, 0x00, 0x00, 0x80, // and edx, 0x80000000
            0x09, 0xD0, // or eax, edx
            0x50, // push rax
        });
    }
}

pub fn emitAbs(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), is_f64: bool) !void {
    // Sign bit cleared on the raw slot; NaN payloads are preserved.
    if (is_f64) {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x58, // pop rax
            0x48, 0xC1, 0xE0, 0x01, // shl rax, 1
            0x48, 0xC1, 0xE8, 0x01, // shr rax, 1
            0x50, // push rax
        });
    } else {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x58, // pop rax
            0x25, 0xFF, 0xFF, 0xFF, 0x7F, // and eax, 0x7FFFFFFF
            0x50, // push rax
        });
    }
}

pub fn emitNeg(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), is_f64: bool) !void {
    // Sign bit flipped on the raw slot; NaN payloads are preserved.
    if (is_f64) {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x58, // pop rax
            0x48, 0x0F, 0xBA, 0xF8, 0x3F, // btc rax, 63
            0x50, // push rax
        });
    } else {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x58, // pop rax
            0x35, 0x00, 0x00, 0x00, 0x80, // xor eax, 0x80000000
            0x50, // push rax
        });
    }
}

pub fn emitRound(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), is_f64: bool, mode: u8) !void {
    // ROUNDSD/ROUNDSS with the immediate selecting the direction
    // (0 nearest-even, 1 floor, 2 ceil, 3 toward zero). NaN and
    // infinite inputs pass through the instruction unchanged; a NaN
    // is canonicalised by the shared tail.
    try machine_code.appendSlice(allocator, &[_]u8{0x58}); // pop rax
    if (is_f64) {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x66, 0x48, 0x0F, 0x6E, 0xC0, // movq xmm0, rax
            0x66, 0x0F, 0x3A, 0x0B, 0xC0, mode, // roundsd xmm0, xmm0, mode
        });
    } else {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x66, 0x0F, 0x6E, 0xC0, // movd xmm0, eax
            0x66, 0x0F, 0x3A, 0x0A, 0xC0, mode, // roundss xmm0, xmm0, mode
        });
    }
    try emitCanonicalResult(allocator, machine_code, is_f64);
}

pub fn emitSqrt(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), is_f64: bool) !void {
    // SQRTSD/SQRTSS produce a sign-set NaN for negative inputs; the
    // shared tail replaces any NaN with the canonical one, matching
    // the interpreter. Negative zero keeps its sign.
    try machine_code.appendSlice(allocator, &[_]u8{0x58}); // pop rax
    if (is_f64) {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x66, 0x48, 0x0F, 0x6E, 0xC0, // movq xmm0, rax
            0xF2, 0x0F, 0x51, 0xC0, // sqrtsd xmm0, xmm0
        });
    } else {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x66, 0x0F, 0x6E, 0xC0, // movd xmm0, eax
            0xF3, 0x0F, 0x51, 0xC0, // sqrtss xmm0, xmm0
        });
    }
    try emitCanonicalResult(allocator, machine_code, is_f64);
}
