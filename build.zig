const std = @import("std");
const build_c_api = @import("build/c_api.zig");
const build_tests = @import("build/tests.zig");
const build_benchmarks = @import("build/benchmarks.zig");

const ModuleConfig = struct {
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    build_options: *std.Build.Step.Options,
    z3_static_path: ?[]const u8,
    use_tsan: bool,
    use_ubsan: bool = false,
    use_fuzz: bool = false,
    wasm_freestanding_minimal: bool,
    link_llvm: bool,
    link_libc: ?bool = null,
    public_name: ?[]const u8 = null,
    strip: ?bool = null,
};

fn isHostReleaseTarget(target: std.Build.ResolvedTarget) bool {
    return switch (target.result.os.tag) {
        .linux, .macos, .windows => true,
        else => false,
    };
}

fn createZygosModule(b: *std.Build, cfg: ModuleConfig) *std.Build.Module {
    // The public module carries its libc requirement itself: the engine
    // declares extern "c" functions, and a consumer that only declares
    // the dependency and imports the module must not have to know that.
    // Freestanding and UEFI targets have no libc to link.
    const effective_link_libc = cfg.link_libc orelse blk: {
        if (cfg.public_name == null) break :blk null;
        break :blk switch (cfg.target.result.os.tag) {
            .freestanding, .uefi => null,
            else => true,
        };
    };
    const mod_options: std.Build.Module.CreateOptions = .{
        .root_source_file = b.path("src/zygos.zig"),
        .target = cfg.target,
        .optimize = cfg.optimize,
        .link_libc = effective_link_libc,
    };
    // A public name registers the module in the package module table,
    // which is what a consumer resolves through dependency.module();
    // an unnamed module exists only inside this build graph.
    const mod = if (cfg.public_name) |name|
        b.addModule(name, mod_options)
    else
        b.createModule(mod_options);
    mod.addOptions("build_options", cfg.build_options);
    if (cfg.z3_static_path) |z3_path| {
        mod.addObjectFile(b.path(z3_path));
        mod.link_libcpp = true;
    }
    if (cfg.target.result.cpu.arch == .x86_64) {
        mod.addAssemblyFile(b.path("src/vm/traps_x86_64.S"));
    } else if (cfg.target.result.cpu.arch == .x86 and cfg.target.result.os.tag == .windows) {
        mod.addAssemblyFile(b.path("src/vm/traps_x86_win.S"));
    }
    if (cfg.target.result.cpu.arch == .aarch64) {
        mod.addAssemblyFile(b.path("src/vm/traps_aarch64.S"));
    }
    if (cfg.target.result.os.tag == .windows) {
        mod.linkSystemLibrary("ws2_32", .{});
    }
    mod.sanitize_thread = cfg.use_tsan;
    if (cfg.use_ubsan) {
        mod.sanitize_c = .full;
    }
    if (cfg.use_fuzz) {
        mod.fuzz = true;
    }
    if (cfg.strip) |strip| {
        mod.strip = strip;
    } else if (cfg.optimize == .small or (cfg.wasm_freestanding_minimal and cfg.optimize != .debug)) {
        mod.strip = true;
    }
    if (cfg.link_llvm) {
        mod.linkSystemLibrary("LLVM", .{});
    }
    return mod;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const wasm_freestanding_minimal = b.option(bool, "wasm-freestanding-minimal", "Build minimal freestanding WASM profile without JIT/AOT and optimized for 64KB page") orelse false;
    const pure_interpreter = wasm_freestanding_minimal or (b.option(bool, "pure-interpreter", "Disable JIT and AOT compiler tiers for a smaller interpreter-only binary (Linux x86_64 ReleaseSmall: ~2.61 MiB CLI, ~1.29 MiB static lib, ~715 KiB shared lib)") orelse false);
    const link_llvm = if (pure_interpreter) false else (b.option(bool, "llvm", "Link against system LLVM library for AOT compilation") orelse false);

    const DispatchStrategy = enum { direct_threaded, switch_loop };
    const dispatch_strategy = b.option(DispatchStrategy, "dispatch-strategy", "Interpreter dispatch strategy: direct_threaded or switch_loop") orelse .direct_threaded;

    const build_options = b.addOptions();
    build_options.addOption(bool, "pure_interpreter", pure_interpreter);
    build_options.addOption(bool, "link_llvm", link_llvm);
    build_options.addOption(DispatchStrategy, "dispatch_strategy", dispatch_strategy);
    build_options.addOption(bool, "wasm_freestanding_minimal", wasm_freestanding_minimal);
    const enable_simd = b.option(bool, "enable-simd", "Enable WebAssembly SIMD proposal") orelse true;
    const enable_threads = b.option(bool, "enable-threads", "Enable WebAssembly Threads proposal") orelse true;
    const enable_gc = b.option(bool, "enable-gc", "Enable WebAssembly GC proposal") orelse true;
    const enable_eh = b.option(bool, "enable-eh", "Enable WebAssembly Exception Handling proposal") orelse true;

    build_options.addOption(bool, "enable_simd", enable_simd);
    build_options.addOption(bool, "enable_threads", enable_threads);
    build_options.addOption(bool, "enable_gc", enable_gc);
    build_options.addOption(bool, "enable_eh", enable_eh);

    const strip_tests = b.option(bool, "strip-tests", "Strip debug symbols and PDBs from test binaries (default: false)") orelse false;
    const cache_max_mb = b.option(u64, "cache-max-mb", "Maximum allowed size in MiB for .zig-cache/o when running prune-cache (default: 4096)") orelse 4096;

    const use_tsan = b.option(bool, "use-tsan", "Enable ThreadSanitizer") orelse false;
    const use_asan = b.option(bool, "use-asan", "Enable AddressSanitizer for C/FFI targets and fuzz coverage instrumentation") orelse false;
    const use_ubsan = b.option(bool, "use-ubsan", "Enable UndefinedBehaviorSanitizer (sanitize_c=full and UBSan runtime)") orelse false;
    const use_fuzz = b.option(bool, "use-fuzz", "Enable Zig fuzz testing instrumentation (-ffuzz)") orelse false;
    const z3_static_path = b.option([]const u8, "z3-static", "Path to static libz3.a for targets without dynamic libz3");
    build_options.addOption(bool, "has_static_z3", z3_static_path != null);

    const zygos_module = createZygosModule(b, .{
        .target = target,
        .optimize = optimize,
        .build_options = build_options,
        .z3_static_path = z3_static_path,
        .use_tsan = use_tsan,
        .use_ubsan = use_ubsan,
        .use_fuzz = use_fuzz,
        .wasm_freestanding_minimal = wasm_freestanding_minimal,
        .link_llvm = link_llvm,
        .link_libc = null,
        .public_name = "zygos",
    });

    const host_zygos_module = createZygosModule(b, .{
        .target = b.graph.host,
        .optimize = optimize,
        .build_options = build_options,
        .z3_static_path = null,
        .use_tsan = false,
        .wasm_freestanding_minimal = wasm_freestanding_minimal,
        .link_llvm = false,
        .link_libc = null,
    });

    const abi_checker = b.addExecutable(.{
        .name = "abi_checker",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/abi_checker.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    abi_checker.root_module.addImport("zygos_ffi", host_zygos_module);
    abi_checker.root_module.link_libc = true;

    const run_abi_checker = b.addRunArtifact(abi_checker);
    run_abi_checker.addFileArg(b.path("src/zygos_abi.sig"));

    const test_step = b.step("test", "Run all library tests");
    const compile_only_step = b.step("test-compile", "Compile tests without running them");

    const is_freestanding = (target.result.os.tag == .freestanding or target.result.os.tag == .uefi or target.result.cpu.arch.isWasm());
    const is_baremetal_mcu = (target.result.os.tag == .freestanding and
        (target.result.cpu.arch == .thumb or target.result.cpu.arch == .arm or target.result.cpu.arch == .riscv32));
    const is_wasm_freestanding_minimal = (target.result.os.tag == .freestanding and target.result.cpu.arch.isWasm() and wasm_freestanding_minimal);
    const host_release_strip = isHostReleaseTarget(target) and
        optimize != .debug and
        !use_tsan and !use_asan and !use_ubsan and !use_fuzz;
    const c_zygos_module = if (is_wasm_freestanding_minimal or is_baremetal_mcu) b.createModule(.{
        .root_source_file = b.path("src/pal/freestanding_entry.zig"),
        .target = target,
        .optimize = optimize,
        .strip = (optimize != .debug),
    }) else if (!is_freestanding) createZygosModule(b, .{
        .target = target,
        .optimize = optimize,
        .build_options = build_options,
        .z3_static_path = z3_static_path,
        .use_tsan = use_tsan,
        .use_ubsan = use_ubsan,
        .use_fuzz = use_fuzz,
        .wasm_freestanding_minimal = wasm_freestanding_minimal,
        .link_llvm = link_llvm,
        .link_libc = true,
        .strip = if (host_release_strip) true else null,
    }) else zygos_module;

    // Static library (named zygos_static on Windows to avoid colliding with shared zygos.dll import lib)
    const static_lib_name = if (target.result.os.tag == .windows) "zygos_static" else "zygos";
    const lib = b.addLibrary(.{
        .name = static_lib_name,
        .linkage = .static,
        .root_module = c_zygos_module,
    });
    if (use_ubsan) {
        lib.bundle_ubsan_rt = true;
    }
    if (optimize == .small or pure_interpreter or wasm_freestanding_minimal) {
        lib.link_function_sections = true;
        lib.link_data_sections = true;
        lib.link_gc_sections = true;
    }
    lib.step.dependOn(&run_abi_checker.step);
    b.installArtifact(lib);

    if (target.result.cpu.arch.isWasm() and target.result.os.tag == .wasi) {
        const wasi_consumer_exe = b.addExecutable(.{
            .name = "wasi_consumer_probe",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/wasi_consumer_probe.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        wasi_consumer_exe.root_module.addImport("zygos", zygos_module);
        const wasi_consumer_install = b.addInstallArtifact(wasi_consumer_exe, .{});
        const wasi_consumer_step = b.step("wasm32-wasi-consumer-probe", "Compile Zig consumer probe importing zygos for wasm32-wasi");
        wasi_consumer_step.dependOn(&wasi_consumer_install.step);
    }

    if (!is_freestanding) {
        build_c_api.registerCApi(
            b,
            target,
            optimize,
            c_zygos_module,
            host_release_strip,
            build_options,
            test_step,
            run_abi_checker,
        );

        const fuzz_target_lib = b.addLibrary(.{
            .name = "zygos_fuzz_target",
            .linkage = .static,
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/fuzz_target.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        fuzz_target_lib.root_module.addImport("zygos", zygos_module);
        fuzz_target_lib.root_module.link_libc = true;
        fuzz_target_lib.bundle_compiler_rt = true;
        if (use_ubsan) {
            fuzz_target_lib.root_module.sanitize_c = .full;
            fuzz_target_lib.bundle_ubsan_rt = true;
        }
        if (use_asan) {
            fuzz_target_lib.sanitize_coverage_trace_pc_guard = true;
        }
        if (use_fuzz) {
            // The fuzz counters are the coverage mechanism of the fuzz
            // route (fuzz/coverage/README.md). The trace-pc-guard channel
            // must not ride along: when both are requested the compiler
            // emits guard instrumentation instead of the counters, and
            // current libFuzzer refuses to start against a guard module.
            // The guard stays with the ASan configuration above, as
            // before.
            fuzz_target_lib.root_module.fuzz = true;
        }
        b.installArtifact(fuzz_target_lib);

        const fuzz_target_install = b.addInstallArtifact(fuzz_target_lib, .{});
        const fuzz_target_step = b.step("zygos-fuzz-target", "Build static library target for OSS-Fuzz");
        fuzz_target_step.dependOn(&fuzz_target_install.step);

        if (target.result.os.tag == .linux) {
            // Standalone driver that measures the fuzz target's code
            // coverage over the seed corpus (fuzz/coverage/). It links
            // the target library built above; with -Duse-fuzz=true both
            // the engine module and the harness carry the counters.
            const coverage_driver = b.addExecutable(.{
                .name = "zygos_coverage_driver",
                .root_module = b.createModule(.{
                    .root_source_file = b.path("fuzz/coverage/coverage_driver.zig"),
                    .target = target,
                    .optimize = optimize,
                }),
            });
            coverage_driver.root_module.link_libc = true;
            coverage_driver.root_module.linkLibrary(fuzz_target_lib);
            const coverage_driver_install = b.addInstallArtifact(coverage_driver, .{});
            const coverage_driver_step = b.step("fuzz-coverage-driver", "Build the standalone fuzz coverage driver (Linux; use with -Duse-fuzz=true)");
            coverage_driver_step.dependOn(&coverage_driver_install.step);
        }

        // Sanitizer-instrumented FFI and fuzz campaign verification steps (Linux/POSIX Clang ASan + UBSan)
        const sanitizer_ffi_step = b.step("sanitizer-ffi-test", "Compile and run C FFI tests with Clang ASan/UBSan on POSIX");
        if (target.result.os.tag == .linux or target.result.os.tag == .macos) {
            const san_flag: []const u8 = if (use_asan and !use_ubsan)
                "-fsanitize=address"
            else if (use_ubsan and !use_asan)
                "-fsanitize=undefined"
            else
                "-fsanitize=address,undefined";

            const cc_ffi = b.addSystemCommand(&.{ "clang", san_flag, "-fno-omit-frame-pointer", "-g", "-Isrc" });
            cc_ffi.addFileArg(b.path("tests/ffi_test.c"));
            cc_ffi.addArtifactArg(lib);
            cc_ffi.addArgs(&.{ "-lpthread", "-ldl", "-lm", "-o" });
            const ffi_san_bin = cc_ffi.addOutputFileArg("ffi_test_sanitized");
            const run_ffi_san = std.Build.Step.Run.create(b, "run_ffi_test_sanitized");
            run_ffi_san.addFileArg(ffi_san_bin);
            sanitizer_ffi_step.dependOn(&run_ffi_san.step);

            const cc_wapi = b.addSystemCommand(&.{ "clang", san_flag, "-fno-omit-frame-pointer", "-g", "-Isrc" });
            cc_wapi.addFileArg(b.path("tests/wasm_c_api_test.c"));
            cc_wapi.addArtifactArg(lib);
            cc_wapi.addArgs(&.{ "-lpthread", "-ldl", "-lm", "-o" });
            const wapi_san_bin = cc_wapi.addOutputFileArg("wasm_c_api_test_sanitized");
            const run_wapi_san = std.Build.Step.Run.create(b, "run_wasm_c_api_test_sanitized");
            run_wapi_san.addFileArg(wapi_san_bin);
            sanitizer_ffi_step.dependOn(&run_wapi_san.step);
        }

        const fuzz_sanitized_test = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/fuzz_campaign_test.zig"),
                .target = target,
                .optimize = optimize,
                .sanitize_c = if (use_ubsan or use_asan) .full else null,
                .fuzz = use_fuzz,
            }),
        });
        fuzz_sanitized_test.root_module.addOptions("build_options", build_options);
        fuzz_sanitized_test.root_module.addImport("zygos", zygos_module);
        fuzz_sanitized_test.root_module.link_libc = true;
        if (use_ubsan) {
            fuzz_sanitized_test.bundle_ubsan_rt = true;
        }
        if (use_asan or use_fuzz) {
            fuzz_sanitized_test.sanitize_coverage_trace_pc_guard = true;
        }
        const fuzz_san_compile_step = b.step("fuzz-sanitized-compile", "Compile fuzz_campaign_test.zig with active sanitizer flags");
        fuzz_san_compile_step.dependOn(&fuzz_sanitized_test.step);
        const fuzz_san_run = b.addRunArtifact(fuzz_sanitized_test);
        const fuzz_san_step = b.step("fuzz-sanitized-test", "Run fuzz_campaign_test.zig with active sanitizer flags");
        fuzz_san_step.dependOn(&fuzz_san_run.step);

        const test_filters = b.option([]const []const u8, "test-filter", "Skip tests that do not match filter") orelse &.{};

        // Register unit and integration tests
        build_tests.registerTests(
            b,
            target,
            optimize,
            strip_tests,
            build_options,
            zygos_module,
            test_step,
            compile_only_step,
            test_filters,
        );

        // Cache maintenance steps (`zig build prune-cache`, `zig build clean`)
        const cache_gc = b.addExecutable(.{
            .name = "cache_gc",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/cache_gc.zig"),
                .target = b.graph.host,
                .optimize = .fast,
                .strip = true,
            }),
        });
        const max_mb_arg = b.fmt("{d}", .{cache_max_mb});
        const run_prune = b.addRunArtifact(cache_gc);
        run_prune.addArgs(&.{ "prune", max_mb_arg, "0", ".zig-cache/o" });
        const run_clean_tmp = b.addRunArtifact(cache_gc);
        run_clean_tmp.addArgs(&.{ "clean", ".zig-cache/tmp" });
        const prune_step = b.step("prune-cache", "Prune oldest .zig-cache/o entries exceeding cache-max-mb");
        prune_step.dependOn(&run_prune.step);
        prune_step.dependOn(&run_clean_tmp.step);

        const is_windows = @import("builtin").os.tag == .windows;
        const run_clean = if (is_windows)
            b.addSystemCommand(&.{
                "powershell",
                "-NoProfile",
                "-Command",
                "Remove-Item -Recurse -Force -ErrorAction SilentlyContinue zig-out, .zig-cache/tmp, .zig-cache/o/*",
            })
        else
            b.addSystemCommand(&.{ "rm", "-rf", ".zig-cache", "zig-out" });
        const clean_step = b.step("clean", "Remove cached build artifacts and zig-out outputs");
        clean_step.dependOn(&run_clean.step);

        const target_has_native_jit = switch (target.result.cpu.arch) {
            .x86_64, .aarch64, .riscv64 => true,
            else => false,
        };

        // Register benchmarks and fuzzing runners
        build_benchmarks.registerBenchmarks(
            b,
            target,
            optimize,
            build_options,
            zygos_module,
            test_step,
            pure_interpreter or !target_has_native_jit,
        );

        // CLI Executable
        const cli_exe = b.addExecutable(.{
            .name = "zygos",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/main.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        if (optimize == .small or pure_interpreter or wasm_freestanding_minimal) {
            cli_exe.link_function_sections = true;
            cli_exe.link_data_sections = true;
            cli_exe.link_gc_sections = true;
        }
        if (host_release_strip or optimize == .small or (wasm_freestanding_minimal and optimize != .debug)) {
            cli_exe.root_module.strip = true;
        }
        cli_exe.root_module.addOptions("build_options", build_options);
        cli_exe.root_module.addImport("zygos", c_zygos_module);
        cli_exe.root_module.link_libc = true;
        b.installArtifact(cli_exe);

        // CLI-level EH probe regression (the library corpus cannot see CLI-only paths)
        build_tests.registerCliTryProbes(b, cli_exe, test_step);

        // CLI-level host memory ceiling probes (same reason)
        build_tests.registerCliCeilingProbes(b, cli_exe, test_step);

        // Optional Developer & Release Tools
        const dump_ir_exe = b.addExecutable(.{
            .name = "dump_ir",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/dump_ir.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        dump_ir_exe.root_module.addImport("zygos", zygos_module);
        dump_ir_exe.root_module.link_libc = true;
        const run_dump_ir = b.addRunArtifact(dump_ir_exe);
        run_dump_ir.addPassthruArgs();
        const dump_ir_step = b.step("dump-ir", "Dump ZYGOS JIT CFG IR (and optionally compile LLVM AOT)");
        dump_ir_step.dependOn(&run_dump_ir.step);

        const package_release_exe = b.addExecutable(.{
            .name = "package_release",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/package_release.zig"),
                .target = b.graph.host,
                .optimize = optimize,
            }),
        });
        const run_package_release = b.addRunArtifact(package_release_exe);
        const package_release_step = b.step("package-release", "Generate SHA-256 release manifest for built artifacts in zig-out/");
        package_release_step.dependOn(&run_package_release.step);

        const hello_example_exe = b.addExecutable(.{
            .name = "hello_zygos",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/hello_zygos.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        hello_example_exe.root_module.addImport("zygos", zygos_module);
        hello_example_exe.root_module.link_libc = true;
        const run_hello_example = b.addRunArtifact(hello_example_exe);
        const hello_example_step = b.step("hello-example", "Build and run examples/hello_zygos.zig");
        hello_example_step.dependOn(&run_hello_example.step);
        // Host for the gdb end-to-end CI layer: stands the gdb server
        // (a library surface with no executable mode) up next to a
        // compiled fixture so tools/gdb-e2e/run.sh can drive it with a
        // real gdb client. Install-only; the script runs the binary
        // from zig-out/bin.
        const gdb_e2e_host_exe = b.addExecutable(.{
            .name = "zygos-gdb-e2e-host",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tools/gdb_e2e_host.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        gdb_e2e_host_exe.root_module.addImport("zygos", zygos_module);
        gdb_e2e_host_exe.root_module.link_libc = true;
        const gdb_e2e_host_install = b.addInstallArtifact(gdb_e2e_host_exe, .{});
        const gdb_e2e_host_step = b.step("gdb-e2e-host", "Build the gdb end-to-end test host (zygos-gdb-e2e-host)");
        gdb_e2e_host_step.dependOn(&gdb_e2e_host_install.step);

        // Standalone driver for the ZYGOS x wasmtime differential
        // harness (fuzz/differential/): loads one module, invokes one
        // export and prints a single canonical outcome line.
        // Install-only; fuzz/differential/run_differential.sh runs the
        // binary from zig-out/bin.
        const diff_driver_exe = b.addExecutable(.{
            .name = "zygos_diff_driver",
            .root_module = b.createModule(.{
                .root_source_file = b.path("fuzz/differential/zygos_diff_driver.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        diff_driver_exe.root_module.addImport("zygos", zygos_module);
        diff_driver_exe.root_module.link_libc = true;
        const diff_driver_install = b.addInstallArtifact(diff_driver_exe, .{});
        const diff_driver_step = b.step("diff-driver", "Build the standalone wasmtime differential driver (fuzz/differential/)");
        diff_driver_step.dependOn(&diff_driver_install.step);

        // Standalone driver for the fault injection instrument
        // (fuzz/faultinj/): runs one engine surface per process under
        // a failing allocator; scripts/run_fault_injection.sh sweeps
        // it. Install-only; the sweep runs the binary from zig-out/bin.
        const faultinj_driver_exe = b.addExecutable(.{
            .name = "zygos_fault_injection_driver",
            .root_module = b.createModule(.{
                .root_source_file = b.path("fuzz/faultinj/fault_injection_driver.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        faultinj_driver_exe.root_module.addImport("zygos", zygos_module);
        faultinj_driver_exe.root_module.link_libc = true;
        const faultinj_driver_install = b.addInstallArtifact(faultinj_driver_exe, .{});
        const faultinj_driver_step = b.step("faultinj-driver", "Build the fault injection driver (fuzz/faultinj/)");
        faultinj_driver_step.dependOn(&faultinj_driver_install.step);

        // Downstream consumer proof: a separate project that depends on
        // this package by path and imports the exposed "zygos" module.
        // It runs as its own step, not inside the test suite: it drives
        // a nested package build with its own cache, like the other
        // standalone instruments.
        const consumer_package_step = b.step("consumer-package-test", "Build and run a downstream consumer of the exposed zygos package module");
        const run_consumer_package = if (is_windows)
            b.addSystemCommand(&.{ "wsl", "bash", "tools/consumer_package_test.sh" })
        else
            b.addSystemCommand(&.{ "bash", "tools/consumer_package_test.sh" });
        consumer_package_step.dependOn(&run_consumer_package.step);

        // UEFI Bare-Metal Bootloader Executable (BOOTX64.EFI)
        const uefi_target = b.resolveTargetQuery(.{
            .cpu_arch = .x86_64,
            .os_tag = .uefi,
        });
        const uefi_exe = b.addExecutable(.{
            .name = "BOOTX64",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/pal/uefi_entry.zig"),
                .target = uefi_target,
                .optimize = .small,
            }),
        });
        const uefi_install = b.addInstallArtifact(uefi_exe, .{
            .dest_dir = .{ .override = .{ .custom = "esp/EFI/BOOT" } },
        });
        const uefi_step = b.step("uefi", "Build ZYGOS UEFI Bare-Metal Bootloader (BOOTX64.EFI)");
        uefi_step.dependOn(&uefi_install.step);

        // AArch64 Bare-Metal Unikernel ELF (QEMU virt)
        const aarch64_target = b.resolveTargetQuery(.{
            .cpu_arch = .aarch64,
            .os_tag = .freestanding,
        });
        const aarch64_exe = b.addExecutable(.{
            .name = "aarch64_unikernel.elf",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/pal/aarch64_unikernel.zig"),
                .target = aarch64_target,
                .optimize = .small,
            }),
        });
        aarch64_exe.setLinkerScript(b.path("src/pal/aarch64_virt.ld"));
        const aarch64_install = b.addInstallArtifact(aarch64_exe, .{});
        const aarch64_step = b.step("aarch64-unikernel", "Build AArch64 bare-metal kernel ELF");
        aarch64_step.dependOn(&aarch64_install.step);

        // Automated QEMU Bare-Metal Boot & VirtIO-Net Verification Step
        const qemu_test_step = b.step("unikernel-qemu-test", "Run automated ZYGOS Bare-Metal Unikernel QEMU boot test");
        const run_qemu_test = if (is_windows)
            b.addSystemCommand(&.{ "wsl", "bash", "tools/qemu_unikernel_boot_test.sh" })
        else
            b.addSystemCommand(&.{ "bash", "tools/qemu_unikernel_boot_test.sh" });
        run_qemu_test.step.dependOn(&uefi_install.step);
        qemu_test_step.dependOn(&run_qemu_test.step);

        const aarch64_qemu_step = b.step("aarch64-unikernel-qemu-test", "Run automated AArch64 EL1 Unikernel QEMU boot test");
        const run_aarch64_qemu = if (is_windows)
            b.addSystemCommand(&.{ "wsl", "bash", "tools/qemu_aarch64_boot_test.sh" })
        else
            b.addSystemCommand(&.{ "bash", "tools/qemu_aarch64_boot_test.sh" });
        run_aarch64_qemu.step.dependOn(&aarch64_install.step);
        aarch64_qemu_step.dependOn(&run_aarch64_qemu.step);

        // RISC-V 64 Bare-Metal Unikernel ELF (QEMU virt)
        const riscv64_target = b.resolveTargetQuery(.{
            .cpu_arch = .riscv64,
            .os_tag = .freestanding,
        });
        const riscv64_exe = b.addExecutable(.{
            .name = "riscv64_unikernel.elf",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/pal/riscv64_unikernel.zig"),
                .target = riscv64_target,
                .optimize = .small,
                .code_model = .medium,
            }),
        });
        riscv64_exe.setLinkerScript(b.path("src/pal/riscv64_virt.ld"));
        const riscv64_install = b.addInstallArtifact(riscv64_exe, .{});
        const riscv64_step = b.step("riscv64-unikernel", "Build RISC-V 64 bare-metal kernel ELF");
        riscv64_step.dependOn(&riscv64_install.step);

        const riscv64_qemu_step = b.step("riscv64-unikernel-qemu-test", "Run automated RISC-V 64 Unikernel QEMU boot test");
        const run_riscv64_qemu = if (is_windows)
            b.addSystemCommand(&.{ "wsl", "bash", "tools/qemu_riscv64_boot_test.sh" })
        else
            b.addSystemCommand(&.{ "bash", "tools/qemu_riscv64_boot_test.sh" });
        run_riscv64_qemu.step.dependOn(&riscv64_install.step);
        riscv64_qemu_step.dependOn(&run_riscv64_qemu.step);

        const docker_hw_step = b.step("docker-hw-test", "Run emulated multi-ISA and AVX-512 tests inside Docker QEMU");
        const run_docker_hw = if (is_windows)
            b.addSystemCommand(&.{ "wsl", "bash", "tools/docker_qemu_hw_test.sh" })
        else
            b.addSystemCommand(&.{ "bash", "tools/docker_qemu_hw_test.sh" });
        docker_hw_step.dependOn(&run_docker_hw.step);

        const aarch64_be_qemu_step = b.step("aarch64-be-qemu-test", "Run targeted aarch64_be-linux-musl endianness, spec, and atomic tests under qemu-aarch64_be");
        const run_aarch64_be_qemu = if (is_windows)
            b.addSystemCommand(&.{ "wsl", "bash", "tools/qemu_aarch64_be_test.sh" })
        else
            b.addSystemCommand(&.{ "bash", "tools/qemu_aarch64_be_test.sh" });
        aarch64_be_qemu_step.dependOn(&run_aarch64_be_qemu.step);

        const x86_linux_qemu_step = b.step("x86-linux-qemu-test", "Run targeted x86-linux-musl pure-interpreter spec and unit tests under qemu-i386");
        const run_x86_linux_qemu = if (is_windows)
            b.addSystemCommand(&.{ "wsl", "bash", "tools/qemu_x86_linux_test.sh" })
        else
            b.addSystemCommand(&.{ "bash", "tools/qemu_x86_linux_test.sh" });
        x86_linux_qemu_step.dependOn(&run_x86_linux_qemu.step);

        const x86_win_wow64_step = b.step("x86-windows-wow64-test", "Run targeted x86-windows-gnu pure-interpreter PE32, FFI, spec, and unit tests under WoW64");
        const run_x86_win_wow64 = b.addSystemCommand(&.{ "pwsh", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "tools/wow64_x86_windows_test.ps1" });
        x86_win_wow64_step.dependOn(&run_x86_win_wow64.step);

        const riscv32_linux_qemu_step = b.step("riscv32-linux-qemu-test", "Run targeted riscv32-linux-musl pure-interpreter futex_time64, spec, and unit tests under qemu-riscv32");
        const run_riscv32_linux_qemu = if (is_windows)
            b.addSystemCommand(&.{ "wsl", "bash", "tools/qemu_riscv32_linux_test.sh" })
        else
            b.addSystemCommand(&.{ "bash", "tools/qemu_riscv32_linux_test.sh" });
        riscv32_linux_qemu_step.dependOn(&run_riscv32_linux_qemu.step);

        // ARM Cortex-M3 Bare-Metal Ring-0 Verification Firmware (QEMU mps2-an385)
        const cortex_m3_target = b.resolveTargetQuery(.{
            .cpu_arch = .thumb,
            .os_tag = .freestanding,
            .abi = .eabi,
            .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m3 },
        });
        const cortex_m3_exe = b.addExecutable(.{
            .name = "cortex_m3_mps2.elf",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/pal/cortex_m_entry.zig"),
                .target = cortex_m3_target,
                .optimize = .small,
            }),
        });
        cortex_m3_exe.setLinkerScript(b.path("src/pal/cortex_m3_mps2.ld"));
        const cortex_m3_install = b.addInstallArtifact(cortex_m3_exe, .{});
        const cortex_m3_step = b.step("cortex-m3-firmware", "Build ARM Cortex-M3 Ring-0 verification firmware ELF (mps2-an385)");
        cortex_m3_step.dependOn(&cortex_m3_install.step);

        const cortex_m3_qemu_step = b.step("cortex-m3-qemu-test", "Run automated ARM Cortex-M3 (mps2-an385) Ring-0 Wasm QEMU boot test");
        const run_cortex_m3_qemu = if (is_windows)
            b.addSystemCommand(&.{ "wsl", "bash", "tools/qemu_cortex_m_boot_test.sh" })
        else
            b.addSystemCommand(&.{ "bash", "tools/qemu_cortex_m_boot_test.sh" });
        run_cortex_m3_qemu.step.dependOn(&cortex_m3_install.step);
        cortex_m3_qemu_step.dependOn(&run_cortex_m3_qemu.step);

        // RISC-V 32 Bare-Metal Ring-0 Verification Firmware (QEMU virt)
        const riscv32_bm_target = b.resolveTargetQuery(.{
            .cpu_arch = .riscv32,
            .os_tag = .freestanding,
        });
        const riscv32_bm_exe = b.addExecutable(.{
            .name = "riscv32_virt.elf",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/pal/riscv32_entry.zig"),
                .target = riscv32_bm_target,
                .optimize = .small,
            }),
        });
        riscv32_bm_exe.setLinkerScript(b.path("src/pal/riscv32_virt.ld"));
        const riscv32_bm_install = b.addInstallArtifact(riscv32_bm_exe, .{});
        const riscv32_bm_step = b.step("riscv32-baremetal", "Build RISC-V 32 Ring-0 verification firmware ELF (QEMU virt)");
        riscv32_bm_step.dependOn(&riscv32_bm_install.step);

        const riscv32_bm_qemu_step = b.step("riscv32-baremetal-qemu-test", "Run automated RISC-V 32 (virt) Ring-0 Wasm QEMU boot test");
        const run_riscv32_bm_qemu = if (is_windows)
            b.addSystemCommand(&.{ "wsl", "bash", "tools/qemu_riscv32_boot_test.sh" })
        else
            b.addSystemCommand(&.{ "bash", "tools/qemu_riscv32_boot_test.sh" });
        run_riscv32_bm_qemu.step.dependOn(&riscv32_bm_install.step);
        riscv32_bm_qemu_step.dependOn(&run_riscv32_bm_qemu.step);

        const wasm_fs_target = b.resolveTargetQuery(.{
            .cpu_arch = .wasm32,
            .os_tag = .freestanding,
        });
        const wasm_fs_mod = b.createModule(.{
            .root_source_file = b.path("src/pal/freestanding_entry.zig"),
            .target = wasm_fs_target,
            .optimize = .small,
            .strip = true,
        });
        const wasm_fs_lib = b.addLibrary(.{
            .name = "zygos_freestanding",
            .linkage = .static,
            .root_module = wasm_fs_mod,
        });
        wasm_fs_lib.link_function_sections = true;
        wasm_fs_lib.link_data_sections = true;
        wasm_fs_lib.link_gc_sections = true;
        const wasm_fs_exe = b.addExecutable(.{
            .name = "zygos_freestanding",
            .root_module = wasm_fs_mod,
        });
        wasm_fs_exe.rdynamic = true;
        wasm_fs_exe.link_function_sections = true;
        wasm_fs_exe.link_data_sections = true;
        wasm_fs_exe.link_gc_sections = true;
        const wasm_fs_install_lib = b.addInstallArtifact(wasm_fs_lib, .{});
        const wasm_fs_install_exe = b.addInstallArtifact(wasm_fs_exe, .{});
        const wasm_fs_step = b.step("freestanding-wasm", "Build static freestanding WASM32 minimal library and module");
        wasm_fs_step.dependOn(&wasm_fs_install_lib.step);
        wasm_fs_step.dependOn(&wasm_fs_install_exe.step);
        test_step.dependOn(&wasm_fs_install_exe.step);
    }
}
