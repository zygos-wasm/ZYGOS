const std = @import("std");

pub fn registerBenchmarks(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    build_options: *std.Build.Step.Options,
    zygos_module: *std.Build.Module,
    test_step: *std.Build.Step,
    pure_interpreter: bool,
) void {
    _ = test_step;
    const spec_runner_exe = b.addExecutable(.{
        .name = "spec_runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/spec_test_runner.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    spec_runner_exe.root_module.addOptions("build_options", build_options);
    spec_runner_exe.root_module.addImport("zygos", zygos_module);
    spec_runner_exe.root_module.link_libc = true;
    b.installArtifact(spec_runner_exe);

    const test_spec_step = b.step("test-spec", "Run W3C specification tests");
    const run_spec_runner = b.addRunArtifact(spec_runner_exe);
    run_spec_runner.addArg("tests/test_spec.json");
    test_spec_step.dependOn(&run_spec_runner.step);

    const sightglass_runner = b.addExecutable(.{
        .name = "sightglass-runner",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/sightglass_runner.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    sightglass_runner.root_module.addOptions("build_options", build_options);
    sightglass_runner.root_module.addImport("zygos", zygos_module);
    sightglass_runner.root_module.link_libc = true;
    b.installArtifact(sightglass_runner);

    const run_sightglass_runner = b.addRunArtifact(sightglass_runner);
    run_sightglass_runner.addPassthruArgs();
    const sightglass_bench_step = b.step("sightglass-bench", "Run Bytecode Alliance Sightglass benchmark workloads");
    sightglass_bench_step.dependOn(&run_sightglass_runner.step);

    if (!pure_interpreter) {
        const diff_fuzz_exe = b.addExecutable(.{
            .name = "diff_fuzz",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/diff_fuzz.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        diff_fuzz_exe.root_module.addOptions("build_options", build_options);
        diff_fuzz_exe.root_module.link_libc = true;
        diff_fuzz_exe.root_module.addImport("zygos", zygos_module);
        b.installArtifact(diff_fuzz_exe);

        const run_diff_fuzz = b.addRunArtifact(diff_fuzz_exe);
        const diff_fuzz_step = b.step("fuzz", "Run basic differential fuzzing");
        diff_fuzz_step.dependOn(&run_diff_fuzz.step);

        const oom_fuzz_exe = b.addExecutable(.{
            .name = "oom_fuzz",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/oom_fuzz.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        oom_fuzz_exe.root_module.addOptions("build_options", build_options);
        oom_fuzz_exe.root_module.link_libc = true;
        oom_fuzz_exe.root_module.addImport("zygos", zygos_module);
        b.installArtifact(oom_fuzz_exe);

        const run_oom_fuzz = b.addRunArtifact(oom_fuzz_exe);
        const oom_fuzz_step = b.step("oom-fuzz", "Run OOM resilience fuzzing");
        oom_fuzz_step.dependOn(&run_oom_fuzz.step);

        const osr_test_exe = b.addExecutable(.{
            .name = "osr_test",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/osr_test.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        osr_test_exe.root_module.addOptions("build_options", build_options);
        osr_test_exe.root_module.link_libc = true;
        osr_test_exe.root_module.addImport("zygos", zygos_module);
        b.installArtifact(osr_test_exe);

        const run_osr_test = b.addRunArtifact(osr_test_exe);
        const osr_test_step = b.step("osr-test", "Run On-Stack Replacement tests");
        osr_test_step.dependOn(&run_osr_test.step);

        const benchmark_exe = b.addExecutable(.{
            .name = "benchmark",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/benchmark.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        benchmark_exe.root_module.addOptions("build_options", build_options);
        benchmark_exe.root_module.link_libc = true;
        benchmark_exe.root_module.addImport("zygos", zygos_module);
        b.installArtifact(benchmark_exe);

        const run_benchmark = b.addRunArtifact(benchmark_exe);
        const benchmark_step = b.step("benchmark", "Run performance benchmarks");
        benchmark_step.dependOn(&run_benchmark.step);

        const edge_bench_exe = b.addExecutable(.{
            .name = "edge_server_stress_bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/edge_server_stress_bench.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        edge_bench_exe.root_module.addOptions("build_options", build_options);
        edge_bench_exe.root_module.link_libc = true;
        edge_bench_exe.root_module.addImport("zygos", zygos_module);
        b.installArtifact(edge_bench_exe);

        const run_edge_bench = b.addRunArtifact(edge_bench_exe);
        const edge_bench_step = b.step("edge-bench", "Run Edge Server & Multitenancy Stress Benchmark (ZYGOS vs WASMTIME)");
        edge_bench_step.dependOn(&run_edge_bench.step);

        const intensive_fuzz_step = b.step("intensive-fuzz", "Run intensive differential fuzzing");
        const run_intensive_fuzz = b.addRunArtifact(diff_fuzz_exe);
        run_intensive_fuzz.addArgs(&.{"1000000"});
        intensive_fuzz_step.dependOn(&run_intensive_fuzz.step);

        const aot_test_exe = b.addExecutable(.{
            .name = "aot_bench_test",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/aot_bench_test.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        aot_test_exe.root_module.addOptions("build_options", build_options);
        aot_test_exe.root_module.link_libc = true;
        aot_test_exe.root_module.addImport("zygos", zygos_module);
        b.installArtifact(aot_test_exe);

        const run_aot_test = b.addRunArtifact(aot_test_exe);
        const aot_test_step = b.step("aot-test", "Run AOT Native Code Generation tests");
        aot_test_step.dependOn(&run_aot_test.step);

        const sightglass_exe = b.addExecutable(.{
            .name = "sightglass-adapter-bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("benchmarks/sightglass_adapter.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        sightglass_exe.root_module.addImport("zygos", zygos_module);
        sightglass_exe.root_module.link_libc = true;
        b.installArtifact(sightglass_exe);

        const run_sightglass = b.addRunArtifact(sightglass_exe);
        const sightglass_step = b.step("sightglass-adapter-bench", "Run Bytecode Alliance official Sightglass benchmark suite");
        sightglass_step.dependOn(&run_sightglass.step);

        const heavy_bench_exe = b.addExecutable(.{
            .name = "heavy_cloud_disadvantage_bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/heavy_cloud_disadvantage_bench.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        heavy_bench_exe.root_module.addImport("zygos", zygos_module);
        heavy_bench_exe.root_module.link_libc = true;
        b.installArtifact(heavy_bench_exe);

        const run_heavy_bench = b.addRunArtifact(heavy_bench_exe);
        const heavy_bench_step = b.step("heavy-bench", "Run Heavy Cloud & Extreme Disadvantage Benchmark Suite");
        heavy_bench_step.dependOn(&run_heavy_bench.step);

        const unbiased_bench_exe = b.addExecutable(.{
            .name = "unbiased_realworld_disadvantage_bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/unbiased_realworld_disadvantage_bench.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        unbiased_bench_exe.root_module.addImport("zygos", zygos_module);
        unbiased_bench_exe.root_module.link_libc = true;
        b.installArtifact(unbiased_bench_exe);

        const run_unbiased_bench = b.addRunArtifact(unbiased_bench_exe);
        const unbiased_bench_step = b.step("unbiased-bench", "Run Unbiased Real-World Macro Disadvantage Benchmark Suite");
        unbiased_bench_step.dependOn(&run_unbiased_bench.step);

        const llvm_bench_exe = b.addExecutable(.{
            .name = "llvm_tier3_bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/llvm_tier3_bench.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        llvm_bench_exe.root_module.addImport("zygos", zygos_module);
        llvm_bench_exe.root_module.link_libc = true;
        b.installArtifact(llvm_bench_exe);

        const run_llvm_bench = b.addRunArtifact(llvm_bench_exe);
        const llvm_bench_step = b.step("llvm-tier3-bench", "Run LLVM Tier-3 AOT Target Tuning & PGO Benchmark Suite");
        llvm_bench_step.dependOn(&run_llvm_bench.step);

        const cold_bench_exe = b.addExecutable(.{
            .name = "cold_startup_bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/cold_startup_bench.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        cold_bench_exe.root_module.addImport("zygos", zygos_module);
        cold_bench_exe.root_module.link_libc = true;
        b.installArtifact(cold_bench_exe);

        const run_cold_bench = b.addRunArtifact(cold_bench_exe);
        const cold_bench_step = b.step("cold-startup-bench", "Run Cold Startup & Multi-Core Parallel Decoder Benchmark Suite");
        cold_bench_step.dependOn(&run_cold_bench.step);
    }
}
