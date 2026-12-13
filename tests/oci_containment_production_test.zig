const std = @import("std");
const zygos = @import("zygos");

test "OCI Runtime Spec v1.1 - Container Lifecycle & cgroups v2 / Job Object Resource Limits" {
    const allocator = std.testing.allocator;

    if (!zygos.has_native_jit) return;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    // 1. Enforce cgroups v2 / Windows Container Job Object physical resource limits
    zygos.oci.applyCgroupsV2Limits(&store);

    // Verify dynamic container memory limit was enforced by OCI container manager
    if (store.quota_allocator) |qa| {
        try std.testing.expect(qa.max_memory.load(.acquire) <= 512 * 1024 * 1024);
    }

    // 2. Test Container Manager state persistence & lifecycle
    var oci_mgr = try zygos.oci.OciManager.init(allocator, "./test_oci_state", "zygos.exe");
    defer oci_mgr.deinit();

    const mock_state = zygos.oci.ContainerState{
        .id = "test-container-2026",
        .status = "created",
        .bundle = "./test_bundle",
        .wasm_path = "main.wasm",
        .pid = 12345,
        .created_at = 0,
    };

    try oci_mgr.saveState(&mock_state);

    const loaded = try oci_mgr.loadState("test-container-2026");
    defer loaded.deinit();

    try std.testing.expectEqualSlices(u8, "created", loaded.value.status);

    // Clean up temporary state directory
    var cwd = std.Io.Dir.cwd();
    cwd.deleteTree(std.Options.debug_io, "./test_oci_state") catch {};
}
