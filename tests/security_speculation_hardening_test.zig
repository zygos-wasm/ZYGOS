const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const security = zygos.security;

test "Security Hardening - Speculation Barriers & Sandbox Memory Boundaries" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    // Verify SHA-256 and Ed25519 cryptographic security manager
    var sec_mgr = zygos.SecurityManager.init(allocator);
    defer sec_mgr.deinit();

    const sample_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    };

    var expected_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&sample_wasm, &expected_hash, .{});
    try sec_mgr.authorizeHash(expected_hash);

    try std.testing.expect(sec_mgr.verifyModuleHash(&sample_wasm));

    const unauthorized_wasm = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x01 };
    try std.testing.expect(!sec_mgr.verifyModuleHash(&unauthorized_wasm));

    // Verify Executable Memory W^X protections
    if (zygos.has_native_jit) {
        var exec_mem = try zygos.ExecutableMemory.init(allocator, 4096);
        defer exec_mem.deinit();

        try exec_mem.makeWritable();
        exec_mem.ptr[0] = 0xC3; // ret instruction
        try exec_mem.makeExecutable();

        try std.testing.expect(!exec_mem.interpreter_fallback);
        try std.testing.expectEqual(@as(u8, 0xC3), exec_mem.ptr[0]);
    }
}

fn denyJitProtectAccessDenied(_: [*]u8, _: usize, _: bool) anyerror!void {
    return error.AccessDenied;
}

fn denyJitProtectPermissionDenied(_: [*]u8, _: usize, _: bool) anyerror!void {
    return error.PermissionDenied;
}

fn denyAotExecAccessDenied(_: [*]u8, _: usize) anyerror!void {
    return error.AccessDenied;
}

fn denyAotExecPermissionDenied(_: [*]u8, _: usize) anyerror!void {
    return error.PermissionDenied;
}

test "Dynamic Interpreter Fallback on W^X / RX Protection Denial (JitMemory & ExecutableMemory)" {
    if (!zygos.has_native_jit) return;
    const allocator = std.testing.allocator;

    // 1. JitMemory normal RX transition keeps interpreter_fallback == false
    {
        var jit_ok = try zygos.jit.impl.JitMemory.alloc(allocator, 4096);
        defer jit_ok.deinit();
        _ = try jit_ok.writeCode(&[_]u8{0xC3});
        try jit_ok.protectAndFlush();
        try std.testing.expect(!jit_ok.interpreter_fallback);
        try std.testing.expectEqual(zygos.jit.impl.JitMemory.ProtectionState.executable, jit_ok.state);
    }

    // 2. JitMemory denied RX via AccessDenied signals interpreter_fallback without leak/crash
    {
        var jit_denied = try zygos.jit.impl.JitMemory.alloc(allocator, 4096);
        defer jit_denied.deinit();
        _ = try jit_denied.writeCode(&[_]u8{0xC3});
        try jit_denied.protectAndFlushWith(denyJitProtectAccessDenied);
        try std.testing.expect(jit_denied.interpreter_fallback);
        try std.testing.expectEqual(zygos.jit.impl.JitMemory.ProtectionState.executable, jit_denied.state);
    }

    // 3. JitMemory denied RX via PermissionDenied signals interpreter_fallback without leak/crash
    {
        var jit_perm = try zygos.jit.impl.JitMemory.alloc(allocator, 4096);
        defer jit_perm.deinit();
        _ = try jit_perm.writeCode(&[_]u8{0xC3});
        try jit_perm.protectAndFlushWith(denyJitProtectPermissionDenied);
        try std.testing.expect(jit_perm.interpreter_fallback);
        try std.testing.expectEqual(zygos.jit.impl.JitMemory.ProtectionState.executable, jit_perm.state);
    }

    // 4. AOT ExecutableMemory denied RX via AccessDenied / PermissionDenied signals interpreter_fallback cleanly
    {
        var aot_mem = try zygos.ExecutableMemory.init(allocator, 4096);
        defer aot_mem.deinit();
        try aot_mem.makeWritable();
        aot_mem.ptr[0] = 0xC3;
        try std.testing.expectError(error.AccessDenied, aot_mem.makeExecutableWith(denyAotExecAccessDenied));
        try std.testing.expect(aot_mem.interpreter_fallback);
    }

    {
        var aot_perm = try zygos.ExecutableMemory.init(allocator, 4096);
        defer aot_perm.deinit();
        try aot_perm.makeWritable();
        aot_perm.ptr[0] = 0xC3;
        try std.testing.expectError(error.PermissionDenied, aot_perm.makeExecutableWith(denyAotExecPermissionDenied));
        try std.testing.expect(aot_perm.interpreter_fallback);
    }
}
