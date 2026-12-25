//! x86-64 encoder legacy-prefix order battery.
//!
//! The architectural order of an x86-64 instruction is: legacy
//! prefixes first, then REX (or REX2), then the opcode. A legacy
//! prefix byte (0x66, 0xF2, 0xF3, ...) encoded after REX is decoded
//! as the opcode itself, so any memory form whose opcode slice
//! starts with a legacy prefix is corrupted whenever the encoder
//! emits a REX for it (wide operand, or a register numbered 8+).
//! The shared memory emitter used to emit REX before the caller's
//! opcode slice; the SIMD spill/fill forms that pass
//! `{ 0xF3, 0x0F, 0x6F }` (movdqu) with an r8+ base register hit
//! exactly that order.
//!
//! Each case below drives the encoder directly and asserts the
//! emitted byte stream. The execution case asserts its bytes
//! before running them, so a wrong order fails as a byte mismatch
//! and never as wild execution.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const X64Encoder = zygos.jit_impl.X64Encoder;
const jit = zygos.jit;

fn emitMem(op: []const u8, reg: u8, base: u8, disp: i32, w: bool, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    var enc = X64Encoder.init(allocator);
    defer enc.deinit();
    try enc.emitMemOp(op, reg, base, disp, w);
    try std.testing.expectEqualSlices(u8, expected, enc.getCode());
}

test "prefix order: REP prefix precedes REX.B (movdqu load, r10 base)" {
    // The live defective form: movdqu xmm0, [r10].
    try emitMem(&[_]u8{ 0xF3, 0x0F, 0x6F }, 0, 10, 0, false, &[_]u8{ 0xF3, 0x41, 0x0F, 0x6F, 0x02 });
}

test "prefix order: REP prefix precedes REX.R (movdqu store, r8 register)" {
    try emitMem(&[_]u8{ 0xF3, 0x0F, 0x7F }, 8, 0, 0, false, &[_]u8{ 0xF3, 0x44, 0x0F, 0x7F, 0x00 });
}

test "prefix order: operand-size prefix precedes REX.W (movdqa load, disp8)" {
    try emitMem(&[_]u8{ 0x66, 0x0F, 0x6F }, 1, 3, 8, true, &[_]u8{ 0x66, 0x48, 0x0F, 0x6F, 0x4B, 0x08 });
}

test "prefix order: no REX emitted leaves the prefixed form unchanged" {
    try emitMem(&[_]u8{ 0xF3, 0x0F, 0x6F }, 0, 0, 0, false, &[_]u8{ 0xF3, 0x0F, 0x6F, 0x00 });
}

test "prefix order: unprefixed form with REX is unchanged" {
    try emitMem(&[_]u8{0x8B}, 0, 10, 0, true, &[_]u8{ 0x49, 0x8B, 0x02 });
}

test "prefix order: SIB form places the REP prefix before REX" {
    const allocator = std.testing.allocator;
    var enc = X64Encoder.init(allocator);
    defer enc.deinit();
    try enc.emitMemOpSib(&[_]u8{ 0xF3, 0x0F, 0x6F }, 0, 10, 1, 0, 0, false);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xF3, 0x41, 0x0F, 0x6F, 0x04, 0x0A }, enc.getCode());
}

test "prefix order: REP prefix precedes REX2 (r16 register)" {
    try emitMem(&[_]u8{ 0xF3, 0x0F, 0x6F }, 16, 0, 0, false, &[_]u8{ 0xF3, 0xD5, 0x40, 0x0F, 0x6F, 0x00 });
}

test "prefix order: the r10-based movdqu pair executes as encoded" {
    if (builtin.cpu.arch != .x86_64 or builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) {
        return;
    }
    const allocator = std.testing.allocator;
    var enc = X64Encoder.init(allocator);
    defer enc.deinit();
    // The trampoline copies its two C arguments through r10. The
    // argument registers follow the target platform ABI: RCX/RDX on
    // Windows, RDI/RSI under System V.
    // mov r10, <arg1> ; movdqu xmm0, [r10] ; mov r10, <arg2> ; movdqu [r10], xmm0 ; ret
    const is_windows = builtin.os.tag == .windows;
    const src_reg: u8 = if (is_windows) 1 else 7;
    const dst_reg: u8 = if (is_windows) 2 else 6;
    try enc.emitMovRegReg(10, src_reg, 64);
    try enc.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x6F }, 0, 10, 0, false);
    try enc.emitMovRegReg(10, dst_reg, 64);
    try enc.emitMemOp(&[_]u8{ 0xF3, 0x0F, 0x7F }, 0, 10, 0, false);
    try enc.emit(0xC3);
    const expected = if (is_windows)
        [_]u8{ 0x49, 0x89, 0xCA, 0xF3, 0x41, 0x0F, 0x6F, 0x02, 0x49, 0x89, 0xD2, 0xF3, 0x41, 0x0F, 0x7F, 0x02, 0xC3 }
    else
        [_]u8{ 0x49, 0x89, 0xFA, 0xF3, 0x41, 0x0F, 0x6F, 0x02, 0x49, 0x89, 0xF2, 0xF3, 0x41, 0x0F, 0x7F, 0x02, 0xC3 };
    try std.testing.expectEqualSlices(u8, &expected, enc.getCode());

    var jit_mem = try jit.JitMemory.alloc(allocator, 4096);
    defer jit_mem.deinit();
    _ = try jit_mem.writeCode(enc.getCode());
    try jit_mem.protectAndFlush();
    const CopyFn = *const fn ([*]const u8, [*]u8) callconv(.c) void;
    const func_ptr: CopyFn = @ptrCast(jit_mem.getExecutablePtr());
    const src = [_]u8{ 0x10, 0x32, 0x54, 0x76, 0x98, 0xBA, 0xDC, 0xFE, 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF };
    var dst: [16]u8 = @splat(0);
    func_ptr(&src, &dst);
    try std.testing.expectEqualSlices(u8, &src, &dst);
}
