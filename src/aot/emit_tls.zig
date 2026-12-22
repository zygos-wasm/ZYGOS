// x86_64 emission for thread.tls_base (0xFE 0x51), the one opcode
// of the threads prefix this backend executes. The read resolves at
// run time through the context's helper pointer, the indirection
// memory.grow uses: the helper (aotTlsBaseRuntimeHelper) reads the
// calling thread's registered block from the store bound into the
// context, falling back to the static base. A context whose helper
// pointer is null -- a hand-built context that never bound one --
// reads 0, the value an unbound context has: no registry and no
// declaration are reachable from it. The result is a full 64-bit
// slot, like every value on this backend's operand stack; a
// memory32 base always fits in 32 bits (the interpreter pushes its
// i32 read into the same 64-bit value domain), and a memory64 base
// needs all 64.

const std = @import("std");
const builtin = @import("builtin");
const aot = @import("../aot.zig");

fn patchRel8(code: []u8, disp_pos: usize, target_pos: usize) !void {
    const rel = @as(i64, @intCast(target_pos)) - @as(i64, @intCast(disp_pos + 1));
    code[disp_pos] = @bitCast(std.math.cast(i8, rel) orelse return error.RelocationOverflow);
}

pub fn emitTlsBase(allocator: std.mem.Allocator, machine_code: *std.ArrayList(u8)) !void {
    // mov r11, [r14 + tls_base_ptr]; test r11, r11; jz no_helper
    try machine_code.appendSlice(allocator, &[_]u8{
        0x4D, 0x8B, 0x5E, @offsetOf(aot.VmContext, "tls_base_ptr"),
        0x4D, 0x85, 0xDB, 0x74,
        0,
    });
    const jz_zero_pos = machine_code.items.len - 1;

    if (comptime builtin.os.tag == .windows) {
        try machine_code.appendSlice(allocator, &[_]u8{ 0x4C, 0x89, 0xF1 }); // mov rcx, r14
    } else {
        try machine_code.appendSlice(allocator, &[_]u8{ 0x4C, 0x89, 0xF7 }); // mov rdi, r14
    }
    // The call follows memory.grow's discipline: the operand stack
    // pointer is saved in r10, the stack is realigned, the saved
    // pointer travels on the new stack, and rsp is restored from it
    // after the call.
    try machine_code.appendSlice(allocator, &[_]u8{ 0x49, 0x89, 0xE2, 0x48, 0x83, 0xE4, 0xF0 }); // mov r10, rsp; and rsp, -16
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
    try machine_code.appendSlice(allocator, &[_]u8{ 0xEB, 0 }); // jmp done
    const jmp_done_pos = machine_code.items.len - 1;

    try patchRel8(machine_code.items, jz_zero_pos, machine_code.items.len);
    try machine_code.appendSlice(allocator, &[_]u8{ 0x31, 0xC0 }); // xor eax, eax

    const done_pos = machine_code.items.len;
    try patchRel8(machine_code.items, jmp_done_pos, done_pos);
    try machine_code.append(allocator, 0x50); // push rax
}
