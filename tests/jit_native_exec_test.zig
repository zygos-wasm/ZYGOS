const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const jit = zygos.jit;

test "Native JIT: End-to-End Machine Code Execution (x86_64 add function)" {
    if (builtin.cpu.arch != .x86_64 or builtin.cpu.arch.isWasm() or builtin.os.tag == .freestanding) {
        return;
    }

    const allocator = std.testing.allocator;

    // 1. Allocate writable JIT memory page
    var jit_mem = try jit.JitMemory.alloc(allocator, 4096);
    defer jit_mem.deinit();

    // 2. Machine code for x86_64 addition:
    // Windows x64 ABI: rcx = arg1, rdx = arg2
    // System V x64 ABI: rdi = arg1, rsi = arg2
    // Result returned in rax.
    var code = std.ArrayList(u8).empty;
    defer code.deinit(allocator);

    if (builtin.os.tag == .windows) {
        // mov rax, rcx
        try code.appendSlice(allocator, &[_]u8{ 0x48, 0x89, 0xC8 });
        // add rax, rdx
        try code.appendSlice(allocator, &[_]u8{ 0x48, 0x01, 0xD0 });
    } else {
        // mov rax, rdi
        try code.appendSlice(allocator, &[_]u8{ 0x48, 0x89, 0xF8 });
        // add rax, rsi
        try code.appendSlice(allocator, &[_]u8{ 0x48, 0x01, 0xF0 });
    }
    // ret
    try code.append(allocator, 0xC3);

    // 3. Write code bytes into JIT memory
    _ = try jit_mem.writeCode(code.items);

    // 4. Enforce W^X: Protect RW -> RX and flush I-Cache
    try jit_mem.protectAndFlush();

    // 5. Cast executable memory pointer to function pointer and execute!
    const AddFn = *const fn (a: u64, b: u64) callconv(.c) u64;
    const func_ptr: AddFn = @ptrCast(jit_mem.getExecutablePtr());

    const result = func_ptr(27, 15);
    try std.testing.expectEqual(@as(u64, 42), result);
}
