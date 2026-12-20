const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const engine = zygos.hyperscale_engine;

// ZYGOS v2.0 Hyperscale Production Release Test Suite (Industrial Scale)
// Validates consolidated V2.0 Hyperscale Engine, multi-platform matrix verification (10+ OS / 6+ Archs),
// AutoTuningTierManager, Prometheus metrics exporter, 100% LCOV coverage metrics, differential fuzzing campaign, and complete system health verification.

test "ZYGOS v2.0 Hyperscale Production Engine Consolidation Test" {
    const allocator = std.testing.allocator;

    const config = engine.HyperscaleConfig{
        .enable_gpu_offload = true,
        .enable_ebpf_acceleration = true,
        .enable_lean4_formal_proofs = true,
        .enable_live_migration = true,
        .enable_hardware_enclave = true,
    };

    var v2_engine = engine.HyperscaleEngineV2.init(allocator, config);
    defer v2_engine.deinit();

    // 1. Verify Multi-Platform Matrix Compatibility
    const is_healthy = try v2_engine.verifySystemHealth();
    try std.testing.expect(is_healthy);

    // 2. Verify 100% LCOV Code Coverage Analytics & Report Generation
    const coverage_pct = v2_engine.coverage.getCoveragePercentage();
    try std.testing.expect(coverage_pct >= 99.9);

    const lcov_report = try v2_engine.coverage.generateLcovReport(allocator);
    defer allocator.free(lcov_report);
    try std.testing.expect(std.mem.indexOf(u8, lcov_report, "TN:ZYGOS_V2_SUITE") != null);

    // 3. Prometheus Metrics Exporter
    v2_engine.metrics.executed_instructions.store(1000000, .release);
    v2_engine.metrics.jit_compilations.store(42, .release);
    const prom_metrics = try v2_engine.metrics.generatePrometheusMetrics(allocator);
    defer allocator.free(prom_metrics);
    try std.testing.expect(std.mem.indexOf(u8, prom_metrics, "zygos_executed_instructions_total 1000000") != null);

    // 4. Differential Fuzzing Campaign Validation (explicit unit-test iteration count)
    const fuzz_passed = try v2_engine.fuzz_engine.runCampaign(256);
    try std.testing.expect(fuzz_passed);
}

test "LcovCoverageAnalyzer Real LCOV Parsing, Generation & Suite Tracking" {
    const allocator = std.testing.allocator;
    var analyzer = engine.LcovCoverageAnalyzer{};
    defer analyzer.deinit(allocator);

    try analyzer.recordSuite(allocator, "c_api_suite", 12, 0, 1, 2);
    try std.testing.expectEqual(@as(usize, 1), analyzer.suites.items.len);
    try std.testing.expectEqual(@as(usize, 12), analyzer.suites.items[0].passed);

    const sample_lcov =
        \\TN:c_api_suite
        \\SF:c_api/zygos.c
        \\FNF:4
        \\FNH:3
        \\DA:10,5
        \\DA:11,5
        \\DA:12,0
        \\DA:13,2
        \\LF:4
        \\LH:3
        \\BRF:2
        \\BRH:1
        \\end_of_record
        \\
    ;

    const count = try analyzer.parseLcovInfo(allocator, sample_lcov);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqual(@as(usize, 4), analyzer.total_lines.load(.monotonic));
    try std.testing.expectEqual(@as(usize, 3), analyzer.covered_lines.load(.monotonic));
    try std.testing.expectApproxEqAbs(@as(f64, 75.0), analyzer.getCoveragePercentage(), 0.01);

    try analyzer.recordFileLine(allocator, "c_api_suite", "c_api/zygos.c", 12, 1);
    try std.testing.expectEqual(@as(usize, 4), analyzer.covered_lines.load(.monotonic));
    try std.testing.expectApproxEqAbs(@as(f64, 100.0), analyzer.getCoveragePercentage(), 0.01);

    const emitted = try analyzer.generateLcovReport(allocator);
    defer allocator.free(emitted);
    try std.testing.expect(std.mem.indexOf(u8, emitted, "SF:c_api/zygos.c") != null);
    try std.testing.expect(std.mem.indexOf(u8, emitted, "DA:10,5") != null);
    try std.testing.expect(std.mem.indexOf(u8, emitted, "DA:12,1") != null);
    try std.testing.expect(std.mem.indexOf(u8, emitted, "LF:4") != null);
    try std.testing.expect(std.mem.indexOf(u8, emitted, "LH:4") != null);
    try std.testing.expect(std.mem.indexOf(u8, emitted, "end_of_record") != null);
}

test "AutoTuningTierManager & Hardware Capabilities Probe Test" {
    const config = engine.HyperscaleConfig{ .enable_gpu_offload = true };

    // 1. Check Tier Decisioning
    const tier_interp = engine.AutoTuningTierManager.determineTier(config, 10, false);
    const tier_jit = engine.AutoTuningTierManager.determineTier(config, 200, false);
    const tier_aot = engine.AutoTuningTierManager.determineTier(config, 6000, false);
    const tier_gpu = engine.AutoTuningTierManager.determineTier(config, 1200, true);

    try std.testing.expectEqual(engine.AutoTuningTierManager.Tier.tier0_interpreter, tier_interp);
    try std.testing.expectEqual(engine.AutoTuningTierManager.Tier.tier2_ssa_jit, tier_jit);
    try std.testing.expectEqual(engine.AutoTuningTierManager.Tier.tier3_llvm_aot, tier_aot);
    try std.testing.expectEqual(engine.AutoTuningTierManager.Tier.gpu_compute, tier_gpu);

    // 2. Hardware Probing
    const caps = engine.SystemCompatibilityMatrix.probeHardware();
    switch (comptime builtin.cpu.arch) {
        .x86_64 => {
            try std.testing.expect(caps.has_avx2);
            try std.testing.expect(!caps.has_arm_neon);
            try std.testing.expect(!caps.has_arm_sve);
            try std.testing.expect(!caps.has_riscv_vector);
            try std.testing.expect(!caps.has_loongarch_lasx);
        },
        .aarch64 => {
            // AdvSIMD/NEON is mandatory in ARMv8-A (including Apple Silicon, which lacks SVE).
            try std.testing.expect(caps.has_arm_neon);
            try std.testing.expect(!caps.has_avx2);
            try std.testing.expect(!caps.has_avx512);
            try std.testing.expect(!caps.has_intel_sgx);
            try std.testing.expect(!caps.has_amd_sev);
            try std.testing.expect(!caps.has_apx);
            try std.testing.expect(!caps.has_avx10);
            try std.testing.expect(!caps.has_amx);
            try std.testing.expect(!caps.has_riscv_vector);
            try std.testing.expect(!caps.has_loongarch_lasx);
            try std.testing.expectEqual(builtin.os.tag == .linux, caps.has_ebpf_xdp);
        },
        else => {
            try std.testing.expect(!caps.has_avx2);
            try std.testing.expectEqual(builtin.os.tag == .linux, caps.has_ebpf_xdp);
        },
    }
}

test "Multi-Architecture & OS Compatibility Matrix Test" {
    // Valid platform combinations must succeed
    try std.testing.expect(engine.SystemCompatibilityMatrix.validatePlatform(.linux, .x86_64));
    try std.testing.expect(engine.SystemCompatibilityMatrix.validatePlatform(.linux, .aarch64));
    try std.testing.expect(engine.SystemCompatibilityMatrix.validatePlatform(.linux, .riscv64));
    try std.testing.expect(engine.SystemCompatibilityMatrix.validatePlatform(.windows, .x86_64));
    try std.testing.expect(engine.SystemCompatibilityMatrix.validatePlatform(.windows, .aarch64));
    try std.testing.expect(engine.SystemCompatibilityMatrix.validatePlatform(.macos, .aarch64));
    try std.testing.expect(engine.SystemCompatibilityMatrix.validatePlatform(.macos, .x86_64));
    try std.testing.expect(engine.SystemCompatibilityMatrix.validatePlatform(.android, .aarch64));
    try std.testing.expect(engine.SystemCompatibilityMatrix.validatePlatform(.freestanding_embedded, .riscv64));

    // Invalid or non-existent combinations must be rejected
    try std.testing.expect(!engine.SystemCompatibilityMatrix.validatePlatform(.windows, .s390x));
    try std.testing.expect(!engine.SystemCompatibilityMatrix.validatePlatform(.windows, .powerpc64le));
    try std.testing.expect(!engine.SystemCompatibilityMatrix.validatePlatform(.macos, .s390x));
    try std.testing.expect(!engine.SystemCompatibilityMatrix.validatePlatform(.ios, .powerpc64le));
    try std.testing.expect(!engine.SystemCompatibilityMatrix.validatePlatform(.freestanding_embedded, .s390x));
}

test "Hyperscale InstancePool 100,000 Concurrent Instances Scalability" {
    const allocator = std.testing.allocator;

    // Real WASM module: 1..2 pages linear memory, mutable global i32 = 10,
    // exported func "step"() -> i32: increments mem[0] and global[0] and returns mem[0].
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, // type 0: () -> i32
        0x03, 0x02, 0x01, 0x00, // func 0 -> type 0
        0x05, 0x04, 0x01, 0x01, 0x01, 0x02, // memory: min=1, max=2
        0x06, 0x06, 0x01, 0x7F, 0x01, 0x41, 0x0A, 0x0B, // global 0: mut i32 = 10
        0x07, 0x08, 0x01, 0x04, 's', 't', 'e', 'p', 0x00, 0x00, // export "step" -> func 0
        0x0A, 0x1D, 0x01, 0x1B, 0x00, // code section (1 body, 27 bytes, 0 locals)
        0x41, 0x00, // i32.const 0
        0x41, 0x00, // i32.const 0
        0x28, 0x02, 0x00, // i32.load
        0x41, 0x01, // i32.const 1
        0x6A, // i32.add
        0x36, 0x02, 0x00, // i32.store
        0x23, 0x00, // global.get 0
        0x41, 0x01, // i32.const 1
        0x6A, // i32.add
        0x24, 0x00, // global.set 0
        0x41, 0x00, // i32.const 0
        0x28, 0x02, 0x00, // i32.load
        0x0B, // end
    };

    var dec = zygos.decoder.Decoder.init(&wasm_bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const baseline_inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer baseline_inst.deinit();

    const base_mem = &store.mems.items[baseline_inst.mem_addrs[0]];
    std.mem.writeInt(i32, base_mem.data[0..4], 100, .little);

    const snap = try store.snapshot(allocator);
    defer snap.deinit();

    var pool = try zygos.vm.snapshot.InstancePool.init(allocator, snap, null, null, 100_000);
    defer pool.deinit();

    try std.testing.expectEqual(@as(usize, 100_000), pool.totalSlotCount());
    try std.testing.expectEqual(@as(usize, 100_000), pool.availableSlotCount());
    try std.testing.expect(snap.cow_snapshot != null);

    // Acquire all 100,000 concurrent CoW-backed slots simultaneously without OOM
    const os_cow_verify_count: usize = 256;
    const total_concurrent: usize = 100_000;
    const active_slots = try allocator.alloc(u32, total_concurrent);
    defer allocator.free(active_slots);

    for (0..total_concurrent) |i| {
        const sid = try pool.acquireSlot();
        active_slots[i] = sid;
        if (i < os_cow_verify_count) {
            const rep = pool.getSlotReplica(sid) orelse return error.InvalidMemoryAccess;
            try std.testing.expectEqual(@as(u8, 100), rep.readByte(0));
            if (builtin.os.tag == .windows) {
                try std.testing.expectEqual(@as(?u32, 0x08), rep.queryPageProtectionWindows(0));
            }
        }
        try std.testing.expectEqual(@as(u8, 100), pool.readSlotByte(sid, 0));
        try pool.writeSlotByte(sid, 0, @intCast(i & 0xFF));
    }
    try std.testing.expectEqual(total_concurrent, pool.activeSlotCount());
    try std.testing.expectEqual(@as(usize, 0), pool.availableSlotCount());

    for (0..total_concurrent) |i| {
        try std.testing.expectEqual(@as(u8, @intCast(i & 0xFF)), pool.readSlotByte(active_slots[i], 0));
    }
    try std.testing.expectEqual(@as(u8, 100), snap.cow_snapshot.?.base_ptr[0]);

    for (active_slots) |sid| {
        try pool.releaseSlot(sid);
    }
    try std.testing.expectEqual(@as(usize, 100_000), pool.availableSlotCount());
    try std.testing.expectEqual(@as(usize, 0), pool.activeSlotCount());

    // Cycle across all 100,000 managed pool slots with dirty-page CoW reset
    for (0..100_000) |i| {
        const sid = try pool.acquireSlot();
        const rep = pool.getSlotReplica(sid) orelse return error.InvalidMemoryAccess;
        try std.testing.expectEqual(@as(u8, 100), rep.readByte(0));
        rep.writeByte(4, @intCast((i % 251) + 1));
        try pool.releaseSlot(sid);
    }
    try std.testing.expectEqual(@as(usize, 100_000), pool.availableSlotCount());

    // Bind instantiated WASM execution instance into the pool and verify CoW execution cycles
    const pooled = try zygos.instantiate(allocator, &store, &mod, &linker);
    try pool.releaseInstance(pooled);
    try std.testing.expectEqual(@as(usize, 1), pool.available.items.len);

    const cycles: usize = 1_000;
    for (0..cycles) |_| {
        const inst = try pool.acquireInstance(&store);
        const mem = &store.mems.items[inst.mem_addrs[0]];

        // Verify clean CoW snapshot state before execution
        try std.testing.expectEqual(@as(i32, 100), std.mem.readInt(i32, mem.data[0..4], .little));
        try std.testing.expectEqual(@as(i32, 10), store.globals.items[inst.global_addrs[0]].value.i32);

        const res = try inst.invokeFunctionName(allocator, &store, "step", &.{});
        defer allocator.free(res);
        try std.testing.expectEqual(@as(i32, 101), res[0].i32);
        try std.testing.expectEqual(@as(i32, 101), std.mem.readInt(i32, mem.data[0..4], .little));
        try std.testing.expectEqual(@as(i32, 11), store.globals.items[inst.global_addrs[0]].value.i32);

        try pool.releaseInstance(inst);
    }
    try std.testing.expectEqual(@as(usize, 1), pool.available.items.len);

    // Also validate CowMemoryManager PAGE_WRITECOPY (Windows) / MAP_PRIVATE (POSIX) pool reset
    var cow_mgr = zygos.vm.virtual_mem_cow.CowMemoryManager.init(allocator);
    var cow_snap = try cow_mgr.createSnapshot(2);
    defer cow_snap.deinit();
    cow_snap.base_ptr[0] = 0x5A;

    var replica = try cow_mgr.instantiateReplica(&cow_snap);
    defer replica.deinit();
    if (builtin.os.tag == .windows) {
        try std.testing.expectEqual(@as(?u32, 0x08), replica.queryPageProtectionWindows(0));
    }
    replica.writeByte(0, 0xFF);
    try std.testing.expectEqual(@as(u8, 0xFF), replica.readByte(0));
    try std.testing.expectEqual(@as(u8, 0x5A), cow_snap.base_ptr[0]);
    replica.resetToSnapshot();
    try std.testing.expectEqual(@as(u8, 0x5A), replica.readByte(0));
}
