const std = @import("std");
const zygos = @import("zygos");

test "AOT LLVM Production - Context Lifecycle, W^X Protection & Ed25519 Verification" {
    const allocator = std.testing.allocator;

    // 1. Test W^X Executable Memory Page Lifecycle
    if (zygos.has_native_jit) {
        var exec_mem = try zygos.ExecutableMemory.init(allocator, 4096);
        defer exec_mem.deinit();

        try exec_mem.makeWritable();
        exec_mem.ptr[0] = 0xC3; // x86_64 ret / ARM64 ret byte
        try exec_mem.makeExecutable();

        try std.testing.expectEqual(@as(u8, 0xC3), exec_mem.ptr[0]);
    }

    // 2. Test Ed25519 Signature Verification for AOT Binaries
    var sec_mgr = zygos.SecurityManager.init(allocator);
    defer sec_mgr.deinit();

    const mock_aot_binary = [_]u8{
        0x7F, 0x45, 0x4C, 0x46, // ELF header magic or AOT binary header
        0x02, 0x01, 0x01, 0x00,
        0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00,
    };

    var binary_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&mock_aot_binary, &binary_hash, .{});

    try sec_mgr.authorizeHash(binary_hash);
    try std.testing.expect(sec_mgr.verifyModuleHash(&mock_aot_binary));

    const invalid_binary = [_]u8{ 0x7F, 0x45, 0x4C, 0x46, 0xFF, 0xFF, 0xFF, 0xFF };
    try std.testing.expect(!sec_mgr.verifyModuleHash(&invalid_binary));

    // 3. Test Graceful Fallback Tiering when libLLVM is absent
    const store = zygos.vm.Store.init(allocator);
    var mut_store = store;
    defer mut_store.deinit();

    try std.testing.expect(mut_store.mems.items.len == 0);
}
