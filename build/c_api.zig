const std = @import("std");
const build_java = @import("java.zig");

pub fn registerCApi(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    shared_zygos_module: *std.Build.Module,
    host_release_strip: bool,
    build_options: *std.Build.Step.Options,
    test_step: *std.Build.Step,
    run_abi_checker: *std.Build.Step.Run,
) void {
    if (target.result.os.tag == .freestanding or target.result.cpu.arch.isWasm()) return;

    const shared_lib = b.addLibrary(.{
        .name = "zygos",
        .linkage = .dynamic,
        .root_module = shared_zygos_module,
    });
    shared_lib.step.dependOn(&run_abi_checker.step);
    const shared_install = b.addInstallArtifact(shared_lib, .{});
    b.getInstallStep().dependOn(&shared_install.step);

    // The wasm-c-api header ships with the library: a C consumer of an
    // installed prefix finds include/wasm.h next to lib/libzygos.
    const wasm_header_install = b.addInstallFile(b.path("src/wasm.h"), "include/wasm.h");
    b.getInstallStep().dependOn(&wasm_header_install.step);

    // The own-API header ships under the same rule: a C consumer of
    // an installed prefix finds include/zygos.h next to the library.
    const zygos_header_install = b.addInstallFile(b.path("src/zygos.h"), "include/zygos.h");
    b.getInstallStep().dependOn(&zygos_header_install.step);

    // C FFI test executable (non-WASM only)
    const ffi_test_exe = b.addExecutable(.{
        .name = "ffi_test",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
        }),
    });
    ffi_test_exe.root_module.addCSourceFile(.{ .file = b.path("tests/ffi_test.c"), .flags = &.{} });
    ffi_test_exe.root_module.addIncludePath(b.path("src"));
    ffi_test_exe.root_module.linkLibrary(shared_lib);
    ffi_test_exe.root_module.link_libc = true;
    b.installArtifact(ffi_test_exe);

    const run_ffi_test = b.addRunArtifact(ffi_test_exe);
    test_step.dependOn(&run_ffi_test.step);
    const ffi_c_step = b.step("ffi-c-test", "Run native C FFI contract & ABI tests");
    ffi_c_step.dependOn(&run_ffi_test.step);

    // Sightglass C API adapter compile check
    const sightglass_c_adapter = b.addLibrary(.{
        .name = "sightglass_adapter",
        .linkage = .static,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
        }),
    });
    sightglass_c_adapter.root_module.addCSourceFile(.{
        .file = b.path("tools/sightglass_adapter.c"),
        .flags = &.{ "-Wall", "-Wextra" },
    });
    sightglass_c_adapter.root_module.addIncludePath(b.path("src"));
    sightglass_c_adapter.root_module.linkLibrary(shared_lib);
    sightglass_c_adapter.root_module.link_libc = true;

    const sightglass_c_step = b.step("sightglass-c-adapter", "Compile-check Sightglass C API adapter against zygos.h");
    sightglass_c_step.dependOn(&sightglass_c_adapter.step);
    ffi_c_step.dependOn(&sightglass_c_adapter.step);

    // W3C WASM C API test executable (non-WASM only)
    const wasm_c_api_test_exe = b.addExecutable(.{
        .name = "wasm_c_api_test",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
        }),
    });
    wasm_c_api_test_exe.root_module.addCSourceFile(.{ .file = b.path("tests/wasm_c_api_test.c"), .flags = &.{} });
    wasm_c_api_test_exe.root_module.addIncludePath(b.path("src"));
    wasm_c_api_test_exe.root_module.linkLibrary(shared_lib);
    wasm_c_api_test_exe.root_module.link_libc = true;
    b.installArtifact(wasm_c_api_test_exe);

    const run_wasm_c_api_test = b.addRunArtifact(wasm_c_api_test_exe);
    test_step.dependOn(&run_wasm_c_api_test.step);
    const wasm_c_api_step = b.step("wasm-c-api-test", "Run official W3C wasm-c-api specification compliance tests");
    wasm_c_api_step.dependOn(&run_wasm_c_api_test.step);

    // CNCF containerd v2 runtime shim executable
    const containerd_shim = b.addExecutable(.{
        .name = "containerd-shim-zygos-v1",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    if (host_release_strip) {
        containerd_shim.root_module.strip = true;
    }
    containerd_shim.root_module.addOptions("build_options", build_options);
    containerd_shim.root_module.addImport("zygos", shared_zygos_module);
    containerd_shim.root_module.link_libc = true;
    b.installArtifact(containerd_shim);

    // Shipped-header C consumer proof (non-WASM only)
    const c_consumer_step = b.step("c-consumer-test", "Build and run a C consumer against the installed wasm.h");
    const run_c_consumer = if (target.result.os.tag == .windows)
        b.addSystemCommand(&.{ "wsl", "bash", "tools/c_consumer_test.sh" })
    else
        b.addSystemCommand(&.{ "bash", "tools/c_consumer_test.sh" });
    c_consumer_step.dependOn(&run_c_consumer.step);

    // Shipped-header C consumer proof (own C API)
    const zygos_consumer_step = b.step("zygos-consumer-test", "Build and run a C consumer against the installed zygos.h");
    const run_zygos_consumer = if (target.result.os.tag == .windows)
        b.addSystemCommand(&.{ "wsl", "bash", "tools/zygos_consumer_test.sh" })
    else
        b.addSystemCommand(&.{ "bash", "tools/zygos_consumer_test.sh" });
    zygos_consumer_step.dependOn(&run_zygos_consumer.step);

    build_java.registerJavaBridge(b, target, optimize, shared_lib, shared_install, host_release_strip, test_step);
}
