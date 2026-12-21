// x86_64 emission for the integer bit-count operations: clz, ctz and
// popcnt for i32 and i64. emit_ops.zig delegates here. The operand
// arrives in a 64-bit slot on the machine stack -- an i32 occupies
// the low 32 bits and the upper half of its slot is not part of the
// value -- and the result returns in a slot of the same shape.
//
// The semantics mirror the interpreter, which is the spec: the count
// of a zero operand is the bit width of the type. BSR and BSF leave
// their destination undefined for a zero source, so the zero case is
// diverted before either executes and answered with the width.
// LZCNT, TZCNT and the hardware POPCNT would each need a CPUID gate
// this emitter does not have -- and the first two decode as BSR/BSF
// on a CPU without them, where they also disagree with the spec for
// nonzero inputs -- so popcnt is the branch-free SWAR reduction,
// exact on every x86_64 host. The 32-bit forms run the 32-bit
// instructions, which count over the low half only and clear the
// upper half of the result register, so a dirty upper half in the
// operand slot never reaches the count. rcx and rdx are scratch,
// the same registers the surrounding emitter uses freely.

const std = @import("std");

pub fn emitClz(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), is64: bool) !void {
    if (is64) {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x58, // pop rax
            0x48, 0x85, 0xC0, // test rax, rax
            0x74, 0x0A, // jz -> mov eax, 64 (bsr 4 + xor 4 + jmp 2)
            0x48, 0x0F, 0xBD, 0xC0, // bsr rax, rax
            0x48, 0x83, 0xF0, 0x3F, // xor rax, 63
            0xEB, 0x05, // jmp -> push rax (mov eax, 64 is 5 bytes)
            0xB8, 0x40, 0x00, 0x00, 0x00, // mov eax, 64
            0x50, // push rax
        });
    } else {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x58, // pop rax
            0x85, 0xC0, // test eax, eax
            0x74, 0x08, // jz -> mov eax, 32 (bsr 3 + xor 3 + jmp 2)
            0x0F, 0xBD, 0xC0, // bsr eax, eax
            0x83, 0xF0, 0x1F, // xor eax, 31
            0xEB, 0x05, // jmp -> push rax (mov eax, 32 is 5 bytes)
            0xB8, 0x20, 0x00, 0x00, 0x00, // mov eax, 32
            0x50, // push rax
        });
    }
}

pub fn emitCtz(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), is64: bool) !void {
    if (is64) {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x58, // pop rax
            0x48, 0x85, 0xC0, // test rax, rax
            0x74, 0x06, // jz -> mov eax, 64 (bsf 4 + jmp 2)
            0x48, 0x0F, 0xBC, 0xC0, // bsf rax, rax
            0xEB, 0x05, // jmp -> push rax (mov eax, 64 is 5 bytes)
            0xB8, 0x40, 0x00, 0x00, 0x00, // mov eax, 64
            0x50, // push rax
        });
    } else {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x58, // pop rax
            0x85, 0xC0, // test eax, eax
            0x74, 0x05, // jz -> mov eax, 32 (bsf 3 + jmp 2)
            0x0F, 0xBC, 0xC0, // bsf eax, eax
            0xEB, 0x05, // jmp -> push rax (mov eax, 32 is 5 bytes)
            0xB8, 0x20, 0x00, 0x00, 0x00, // mov eax, 32
            0x50, // push rax
        });
    }
}

pub fn emitPopcnt(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8), is64: bool) !void {
    if (is64) {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x58, // pop rax
            0x48, 0x89, 0xC1, // mov rcx, rax
            0x48, 0xC1, 0xE9, 0x01, // shr rcx, 1
            0x48, 0xBA, 0x55, 0x55, 0x55, 0x55, 0x55, 0x55, 0x55, 0x55, // mov rdx, 0x5555555555555555
            0x48, 0x21, 0xD1, // and rcx, rdx
            0x48, 0x29, 0xC8, // sub rax, rcx ; per-2-bit counts
            0x48, 0x89, 0xC1, // mov rcx, rax
            0x48, 0xC1, 0xE9, 0x02, // shr rcx, 2
            0x48, 0xBA, 0x33, 0x33, 0x33, 0x33, 0x33, 0x33, 0x33, 0x33, // mov rdx, 0x3333333333333333
            0x48, 0x21, 0xD0, // and rax, rdx
            0x48, 0x21, 0xD1, // and rcx, rdx
            0x48, 0x01, 0xC8, // add rax, rcx ; per-4-bit counts
            0x48, 0x89, 0xC1, // mov rcx, rax
            0x48, 0xC1, 0xE9, 0x04, // shr rcx, 4
            0x48, 0x01, 0xC8, // add rax, rcx
            0x48, 0xBA, 0x0F, 0x0F, 0x0F, 0x0F, 0x0F, 0x0F, 0x0F, 0x0F, // mov rdx, 0x0F0F0F0F0F0F0F0F
            0x48, 0x21, 0xD0, // and rax, rdx ; per-byte counts
            0x48, 0xB9, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, // mov rcx, 0x0101010101010101
            0x48, 0x0F, 0xAF, 0xC1, // imul rax, rcx ; byte counts gather in the top byte
            0x48, 0xC1, 0xE8, 0x38, // shr rax, 56
            0x50, // push rax
        });
    } else {
        try machine_code.appendSlice(allocator, &[_]u8{
            0x58, // pop rax
            0x89, 0xC1, // mov ecx, eax
            0xC1, 0xE9, 0x01, // shr ecx, 1
            0xBA, 0x55, 0x55, 0x55, 0x55, // mov edx, 0x55555555
            0x21, 0xD1, // and ecx, edx
            0x29, 0xC8, // sub eax, ecx ; per-2-bit counts
            0x89, 0xC1, // mov ecx, eax
            0xC1, 0xE9, 0x02, // shr ecx, 2
            0xBA, 0x33, 0x33, 0x33, 0x33, // mov edx, 0x33333333
            0x21, 0xD0, // and eax, edx
            0x21, 0xD1, // and ecx, edx
            0x01, 0xC8, // add eax, ecx ; per-4-bit counts
            0x89, 0xC1, // mov ecx, eax
            0xC1, 0xE9, 0x04, // shr ecx, 4
            0x01, 0xC8, // add eax, ecx
            0x25, 0x0F, 0x0F, 0x0F, 0x0F, // and eax, 0x0F0F0F0F ; per-byte counts
            0x69, 0xC0, 0x01, 0x01, 0x01, 0x01, // imul eax, eax, 0x01010101
            0xC1, 0xE8, 0x18, // shr eax, 24
            0x50, // push rax
        });
    }
}
