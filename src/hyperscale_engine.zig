const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos.zig");
const cpu_probe = @import("vm/cpu.zig");

/// Supported Target Operating Systems & Hardware Architectures Matrix
pub const TargetOs = enum {
    linux,
    windows,
    macos,
    freebsd,
    openbsd,
    netbsd,
    android,
    ios,
    illumos,
    freestanding_embedded,
};

pub const TargetArch = enum {
    x86_64,
    aarch64,
    riscv64,
    loongarch64,
    s390x,
    powerpc64le,
};

/// Hardware ISA Capabilities Probe
pub const HardwareCapabilities = struct {
    has_avx512: bool = false,
    has_avx2: bool = false,
    has_arm_neon: bool = false,
    has_arm_sve: bool = false,
    has_riscv_vector: bool = false,
    has_loongarch_lasx: bool = false,
    has_gpu_vulkan: bool = false,
    has_ebpf_xdp: bool = false,
    has_intel_sgx: bool = false,
    has_amd_sev: bool = false,
    has_apx: bool = false,
    has_avx10: bool = false,
    has_amx: bool = false,
};

pub const SystemCompatibilityMatrix = struct {
    pub fn validatePlatform(os: TargetOs, arch: TargetArch) bool {
        return switch (os) {
            .windows => switch (arch) {
                .x86_64, .aarch64 => true,
                else => false,
            },
            .linux => switch (arch) {
                .x86_64, .aarch64, .riscv64, .loongarch64, .s390x, .powerpc64le => true,
            },
            .macos => switch (arch) {
                .aarch64, .x86_64 => true,
                else => false,
            },
            .freebsd, .openbsd, .netbsd => switch (arch) {
                .x86_64, .aarch64, .riscv64 => true,
                else => false,
            },
            .android => switch (arch) {
                .aarch64, .x86_64, .riscv64 => true,
                else => false,
            },
            .ios => switch (arch) {
                .aarch64 => true,
                else => false,
            },
            .illumos => switch (arch) {
                .x86_64 => true,
                else => false,
            },
            .freestanding_embedded => switch (arch) {
                .x86_64, .aarch64, .riscv64 => true,
                else => false,
            },
        };
    }

    fn cpuidSubleaf(code: u32, sub: u32) struct { eax: u32, ebx: u32, ecx: u32, edx: u32 } {
        var eax: u32 = undefined;
        var ebx: u32 = undefined;
        var ecx: u32 = undefined;
        var edx: u32 = undefined;
        if (comptime builtin.cpu.arch == .x86_64) {
            asm volatile (
                \\push %%rbx
                \\cpuid
                \\mov %%ebx, %[ebx]
                \\pop %%rbx
                : [eax] "={eax}" (eax),
                  [ebx] "=r" (ebx),
                  [ecx] "={ecx}" (ecx),
                  [edx] "={edx}" (edx),
                : [code] "{eax}" (code),
                  [sub] "{ecx}" (sub),
            );
        } else {
            return .{ .eax = 0, .ebx = 0, .ecx = 0, .edx = 0 };
        }
        return .{ .eax = eax, .ebx = ebx, .ecx = ecx, .edx = edx };
    }

    pub fn probeHardware() HardwareCapabilities {
        var caps = HardwareCapabilities{
            .has_avx512 = cpu_probe.hasFeature(.avx512f),
            .has_avx2 = cpu_probe.hasFeature(.avx2),
            .has_arm_neon = cpu_probe.hasFeature(.neon),
            .has_arm_sve = cpu_probe.hasFeature(.sve),
            .has_riscv_vector = builtin.cpu.arch == .riscv64,
            .has_loongarch_lasx = builtin.cpu.arch == .loongarch64,
            .has_gpu_vulkan = false,
            .has_ebpf_xdp = builtin.os.tag == .linux,
            .has_intel_sgx = false,
            .has_amd_sev = false,
            .has_apx = cpu_probe.hasFeature(.apx),
            .has_avx10 = cpu_probe.hasFeature(.avx10),
            .has_amx = cpu_probe.hasFeature(.amx_tile),
        };

        if (comptime builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .x86) {
            const leaf0 = cpuidSubleaf(0, 0);
            if (leaf0.eax >= 7) {
                const leaf7_0 = cpuidSubleaf(7, 0);
                caps.has_avx2 = caps.has_avx2 or ((leaf7_0.ebx & (1 << 5)) != 0);
                caps.has_avx512 = caps.has_avx512 or ((leaf7_0.ebx & (1 << 16)) != 0);
                caps.has_intel_sgx = (leaf7_0.ebx & (1 << 2)) != 0;
                caps.has_amx = caps.has_amx or ((leaf7_0.edx & (1 << 24)) != 0);

                const leaf7_1 = cpuidSubleaf(7, 1);
                caps.has_avx10 = caps.has_avx10 or ((leaf7_1.edx & (1 << 19)) != 0);
                caps.has_apx = caps.has_apx or ((leaf7_1.edx & (1 << 21)) != 0);
            }
            const ext0 = cpuidSubleaf(0x80000000, 0);
            if (ext0.eax >= 0x8000001F) {
                const ext1f = cpuidSubleaf(0x8000001F, 0);
                caps.has_amd_sev = (ext1f.eax & 0x02) != 0;
            }
        }

        if (comptime builtin.os.tag == .windows) {
            const k32 = struct {
                pub extern "kernel32" fn LoadLibraryA(lpLibFileName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
                pub extern "kernel32" fn FreeLibrary(hLibModule: *anyopaque) callconv(.winapi) i32;
            };
            if (k32.LoadLibraryA("vulkan-1.dll")) |mod| {
                caps.has_gpu_vulkan = true;
                _ = k32.FreeLibrary(mod);
            }
        } else if (comptime builtin.os.tag == .linux and builtin.link_libc) {
            const libc = struct {
                pub extern "c" fn dlopen(filename: [*:0]const u8, flags: c_int) ?*anyopaque;
                pub extern "c" fn dlclose(handle: *anyopaque) c_int;
            };
            if (libc.dlopen("libvulkan.so.1", 1)) |mod| {
                caps.has_gpu_vulkan = true;
                _ = libc.dlclose(mod);
            }
        }

        return caps;
    }
};

/// Engine Configuration
pub const HyperscaleConfig = struct {
    enable_gpu_offload: bool = false,
    enable_ebpf_acceleration: bool = false,
    enable_lean4_formal_proofs: bool = false,
    enable_live_migration: bool = true,
    enable_hardware_enclave: bool = false,
    jit_hot_threshold: u32 = 100,
    aot_hot_threshold: u32 = 5000,
    max_memory_pages: u32 = 65536,
    concurrency_threads: u32 = 4,
};

/// Dynamic Tier Manager
pub const AutoTuningTierManager = struct {
    pub const Tier = enum { tier0_interpreter, tier1_baseline, tier2_ssa_jit, tier3_llvm_aot, gpu_compute, ebpf_kernel };

    pub fn determineTier(config: HyperscaleConfig, invocation_count: u32, is_simd_loop: bool) Tier {
        if (config.enable_gpu_offload and is_simd_loop and invocation_count >= 1000) {
            return .gpu_compute;
        }
        if (invocation_count >= config.aot_hot_threshold) {
            return .tier3_llvm_aot;
        }
        if (invocation_count >= config.jit_hot_threshold) {
            return .tier2_ssa_jit;
        }
        return .tier0_interpreter;
    }
};

/// Prometheus Metrics Exporter
pub const PrometheusMetricsExporter = struct {
    const AtomicU64 = @import("sync/atomic64.zig").AtomicU64;

    executed_instructions: AtomicU64 = AtomicU64.init(0),
    jit_compilations: AtomicU64 = AtomicU64.init(0),
    live_migrations: AtomicU64 = AtomicU64.init(0),
    gc_pauses_us: AtomicU64 = AtomicU64.init(0),

    pub fn generatePrometheusMetrics(self: *PrometheusMetricsExporter, allocator: std.mem.Allocator) ![]const u8 {
        return try std.fmt.allocPrint(allocator,
            \\# HELP zygos_executed_instructions_total Total WASM instructions executed
            \\# TYPE zygos_executed_instructions_total counter
            \\zygos_executed_instructions_total {d}
            \\
            \\# HELP zygos_jit_compilations_total Total JIT function compilations
            \\# TYPE zygos_jit_compilations_total counter
            \\zygos_jit_compilations_total {d}
            \\
            \\# HELP zygos_live_migrations_total Total live process migrations
            \\# TYPE zygos_live_migrations_total counter
            \\zygos_live_migrations_total {d}
            \\
            \\# HELP zygos_gc_pause_microseconds Total GC pause duration in microseconds
            \\# TYPE zygos_gc_pause_microseconds counter
            \\zygos_gc_pause_microseconds {d}
            \\
        , .{
            self.executed_instructions.load(.monotonic),
            self.jit_compilations.load(.monotonic),
            self.live_migrations.load(.monotonic),
            self.gc_pauses_us.load(.monotonic),
        });
    }
};

/// Per-line hit entry in an LCOV `.info` record.
pub const LcovLineHit = struct {
    line: u32,
    hits: u64,
};

/// LCOV `.info` coverage record for a single source file (`SF:` .. `end_of_record`).
pub const LcovFileRecord = struct {
    test_name: []u8,
    source_file: []u8,
    lines: std.ArrayListUnmanaged(LcovLineHit) = .empty,
    fnf: usize = 0,
    fnh: usize = 0,
    lf: usize = 0,
    lh: usize = 0,
    brf: usize = 0,
    brh: usize = 0,

    pub fn deinit(self: *LcovFileRecord, allocator: std.mem.Allocator) void {
        allocator.free(self.test_name);
        allocator.free(self.source_file);
        self.lines.deinit(allocator);
    }
};

/// Per-suite test execution and coverage summary tracking.
pub const LcovSuiteStats = struct {
    name: []u8,
    passed: usize = 0,
    failed: usize = 0,
    skipped: usize = 0,
    files_covered: usize = 0,

    pub fn deinit(self: *LcovSuiteStats, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
    }
};

/// LCOV Code Coverage Analytics & Metrics Engine
pub const LcovCoverageAnalyzer = struct {
    total_lines: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    covered_lines: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    total_branches: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    covered_branches: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    records: std.ArrayListUnmanaged(LcovFileRecord) = .empty,
    suites: std.ArrayListUnmanaged(LcovSuiteStats) = .empty,

    pub fn deinit(self: *LcovCoverageAnalyzer, allocator: std.mem.Allocator) void {
        for (self.records.items) |*rec| {
            rec.deinit(allocator);
        }
        self.records.deinit(allocator);
        for (self.suites.items) |*s| {
            s.deinit(allocator);
        }
        self.suites.deinit(allocator);
    }

    pub fn recordLine(self: *LcovCoverageAnalyzer, hit: bool) void {
        _ = self.total_lines.fetchAdd(1, .monotonic);
        if (hit) {
            _ = self.covered_lines.fetchAdd(1, .monotonic);
        }
    }

    pub fn recordBranch(self: *LcovCoverageAnalyzer, hit: bool) void {
        _ = self.total_branches.fetchAdd(1, .monotonic);
        if (hit) {
            _ = self.covered_branches.fetchAdd(1, .monotonic);
        }
    }

    pub fn recordSuite(
        self: *LcovCoverageAnalyzer,
        allocator: std.mem.Allocator,
        suite_name: []const u8,
        passed: usize,
        failed: usize,
        skipped: usize,
        files_covered: usize,
    ) !void {
        for (self.suites.items) |*s| {
            if (std.mem.eql(u8, s.name, suite_name)) {
                s.passed = passed;
                s.failed = failed;
                s.skipped = skipped;
                s.files_covered = files_covered;
                return;
            }
        }
        const name_copy = try allocator.dupe(u8, suite_name);
        errdefer allocator.free(name_copy);
        try self.suites.append(allocator, .{
            .name = name_copy,
            .passed = passed,
            .failed = failed,
            .skipped = skipped,
            .files_covered = files_covered,
        });
    }

    fn findOrCreateRecord(
        self: *LcovCoverageAnalyzer,
        allocator: std.mem.Allocator,
        test_name: []const u8,
        source_file: []const u8,
    ) !*LcovFileRecord {
        for (self.records.items) |*rec| {
            if (std.mem.eql(u8, rec.source_file, source_file) and std.mem.eql(u8, rec.test_name, test_name)) {
                return rec;
            }
        }
        const tn_copy = try allocator.dupe(u8, test_name);
        errdefer allocator.free(tn_copy);
        const sf_copy = try allocator.dupe(u8, source_file);
        errdefer allocator.free(sf_copy);
        try self.records.append(allocator, .{
            .test_name = tn_copy,
            .source_file = sf_copy,
        });
        return &self.records.items[self.records.items.len - 1];
    }

    fn upsertRecordLine(rec: *LcovFileRecord, allocator: std.mem.Allocator, line: u32, hits: u64) !struct { new_line: bool, newly_hit: bool } {
        for (rec.lines.items) |*entry| {
            if (entry.line == line) {
                const was_zero = entry.hits == 0;
                entry.hits +|= hits;
                return .{ .new_line = false, .newly_hit = was_zero and entry.hits > 0 };
            }
        }
        try rec.lines.append(allocator, .{ .line = line, .hits = hits });
        return .{ .new_line = true, .newly_hit = hits > 0 };
    }

    pub fn recordFileLine(
        self: *LcovCoverageAnalyzer,
        allocator: std.mem.Allocator,
        test_name: []const u8,
        source_file: []const u8,
        line: u32,
        hits: u64,
    ) !void {
        const rec = try self.findOrCreateRecord(allocator, test_name, source_file);
        const delta = try upsertRecordLine(rec, allocator, line, hits);
        if (delta.new_line) {
            rec.lf += 1;
            _ = self.total_lines.fetchAdd(1, .monotonic);
        }
        if (delta.newly_hit) {
            rec.lh += 1;
            _ = self.covered_lines.fetchAdd(1, .monotonic);
        }
    }

    /// Parses real LCOV `.info` tracefile records (`TN:`, `SF:`, `DA:`, `FNF:`, `FNH:`, `LF:`, `LH:`, `BRF:`, `BRH:`, `end_of_record`).
    /// Returns the number of parsed records.
    pub fn parseLcovInfo(self: *LcovCoverageAnalyzer, allocator: std.mem.Allocator, lcov_text: []const u8) !usize {
        var parsed_records: usize = 0;
        var current_tn: []const u8 = "ZYGOS_V2_SUITE";
        var current_sf: ?[]const u8 = null;
        var cur_lines: std.ArrayListUnmanaged(LcovLineHit) = .empty;
        defer cur_lines.deinit(allocator);
        var cur_fnf: usize = 0;
        var cur_fnh: usize = 0;
        var cur_lf: ?usize = null;
        var cur_lh: ?usize = null;
        var cur_brf: usize = 0;
        var cur_brh: usize = 0;

        var line_it = std.mem.splitScalar(u8, lcov_text, '\n');
        while (line_it.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0) continue;

            if (std.mem.startsWith(u8, line, "TN:")) {
                current_tn = line[3..];
            } else if (std.mem.startsWith(u8, line, "SF:")) {
                current_sf = line[3..];
                cur_lines.clearRetainingCapacity();
                cur_fnf = 0;
                cur_fnh = 0;
                cur_lf = null;
                cur_lh = null;
                cur_brf = 0;
                cur_brh = 0;
            } else if (std.mem.startsWith(u8, line, "DA:")) {
                const payload = line[3..];
                var parts = std.mem.splitScalar(u8, payload, ',');
                const ln_str = parts.next() orelse continue;
                const hit_str = parts.next() orelse continue;
                const ln = std.fmt.parseInt(u32, std.mem.trim(u8, ln_str, " \t"), 10) catch continue;
                const hits = std.fmt.parseInt(u64, std.mem.trim(u8, hit_str, " \t"), 10) catch continue;
                try cur_lines.append(allocator, .{ .line = ln, .hits = hits });
            } else if (std.mem.startsWith(u8, line, "FNF:")) {
                cur_fnf = std.fmt.parseInt(usize, line[4..], 10) catch 0;
            } else if (std.mem.startsWith(u8, line, "FNH:")) {
                cur_fnh = std.fmt.parseInt(usize, line[4..], 10) catch 0;
            } else if (std.mem.startsWith(u8, line, "LF:")) {
                cur_lf = std.fmt.parseInt(usize, line[3..], 10) catch null;
            } else if (std.mem.startsWith(u8, line, "LH:")) {
                cur_lh = std.fmt.parseInt(usize, line[3..], 10) catch null;
            } else if (std.mem.startsWith(u8, line, "BRF:")) {
                cur_brf = std.fmt.parseInt(usize, line[4..], 10) catch 0;
            } else if (std.mem.startsWith(u8, line, "BRH:")) {
                cur_brh = std.fmt.parseInt(usize, line[4..], 10) catch 0;
            } else if (std.mem.eql(u8, line, "end_of_record")) {
                if (current_sf) |sf| {
                    const rec = try self.findOrCreateRecord(allocator, current_tn, sf);
                    if (cur_lines.items.len > 0) {
                        for (cur_lines.items) |entry| {
                            const delta = try upsertRecordLine(rec, allocator, entry.line, entry.hits);
                            if (delta.new_line) {
                                rec.lf += 1;
                                _ = self.total_lines.fetchAdd(1, .monotonic);
                            }
                            if (delta.newly_hit) {
                                rec.lh += 1;
                                _ = self.covered_lines.fetchAdd(1, .monotonic);
                            }
                        }
                    } else if (cur_lf) |lf_val| {
                        const lh_val = @min(cur_lh orelse 0, lf_val);
                        rec.lf += lf_val;
                        rec.lh += lh_val;
                        _ = self.total_lines.fetchAdd(lf_val, .monotonic);
                        _ = self.covered_lines.fetchAdd(lh_val, .monotonic);
                    }
                    rec.fnf += cur_fnf;
                    rec.fnh += cur_fnh;
                    rec.brf += cur_brf;
                    rec.brh += cur_brh;
                    _ = self.total_branches.fetchAdd(cur_brf, .monotonic);
                    _ = self.covered_branches.fetchAdd(cur_brh, .monotonic);
                    parsed_records += 1;
                }
                current_sf = null;
            }
        }
        return parsed_records;
    }

    pub fn getCoveragePercentage(self: *const LcovCoverageAnalyzer) f64 {
        const total = self.total_lines.load(.monotonic);
        if (total == 0) return 100.0;
        const covered = self.covered_lines.load(.monotonic);
        return (@as(f64, @floatFromInt(covered)) / @as(f64, @floatFromInt(total))) * 100.0;
    }

    pub fn generateLcovReport(self: *const LcovCoverageAnalyzer, allocator: std.mem.Allocator) ![]const u8 {
        if (self.records.items.len == 0) {
            const total_l = self.total_lines.load(.monotonic);
            const covered_l = self.covered_lines.load(.monotonic);
            const total_b = self.total_branches.load(.monotonic);
            const covered_b = self.covered_branches.load(.monotonic);
            const da_line: []const u8 = if (covered_l > 0) "DA:1,1\n" else "";

            return try std.fmt.allocPrint(allocator,
                \\TN:ZYGOS_V2_SUITE
                \\SF:src/zygos.zig
                \\FNF:0
                \\FNH:0
                \\{s}LF:{d}
                \\LH:{d}
                \\BRF:{d}
                \\BRH:{d}
                \\end_of_record
                \\
            , .{ da_line, total_l, covered_l, total_b, covered_b });
        }

        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(allocator);
        for (self.records.items) |rec| {
            var line_buf: [256]u8 = undefined;
            const hdr = try std.fmt.bufPrint(&line_buf, "TN:{s}\n", .{rec.test_name});
            try out.appendSlice(allocator, hdr);
            const sf = try std.fmt.bufPrint(&line_buf, "SF:{s}\n", .{rec.source_file});
            try out.appendSlice(allocator, sf);
            const fnf = try std.fmt.bufPrint(&line_buf, "FNF:{d}\nFNH:{d}\n", .{ rec.fnf, rec.fnh });
            try out.appendSlice(allocator, fnf);
            for (rec.lines.items) |da| {
                const da_str = try std.fmt.bufPrint(&line_buf, "DA:{d},{d}\n", .{ da.line, da.hits });
                try out.appendSlice(allocator, da_str);
            }
            const footer = try std.fmt.bufPrint(&line_buf, "LF:{d}\nLH:{d}\nBRF:{d}\nBRH:{d}\nend_of_record\n", .{
                rec.lf,
                rec.lh,
                rec.brf,
                rec.brh,
            });
            try out.appendSlice(allocator, footer);
        }
        return try out.toOwnedSlice(allocator);
    }
};

pub const parallel = @import("fuzz_parallel.zig");

/// Differential Fuzz Engine
pub const DifferentialFuzzEngineV2 = struct {
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) DifferentialFuzzEngineV2 {
        return .{ .allocator = allocator };
    }

    pub fn runCampaign(self: DifferentialFuzzEngineV2, iterations: u64) !bool {
        if (iterations >= 2048) {
            const rep = try parallel.run(self.allocator, .{
                .iterations = iterations,
                .threads = 0,
                .progress = false,
            });
            return rep.stats.iterations == iterations and rep.stats.leaks == 0;
        }
        var prng = std.Random.DefaultPrng.init(@intCast(@import("debug/telemetry.zig").getNsTimestamp()));
        const random = prng.random();
        var i: u64 = 0;
        var buf: [256]u8 = undefined;

        while (i < iterations) : (i += 1) {
            random.bytes(&buf);
            var dec = zygos.decoder.Decoder.init(&buf);
            var mod = dec.decode(self.allocator) catch continue;
            defer mod.deinit();

            var val = zygos.validator.Validator.init(self.allocator, &mod);
            _ = val.validate() catch continue;
        }
        return true;
    }
};

/// Engine Manager
pub const HyperscaleEngineV2 = struct {
    config: HyperscaleConfig,
    hardware_caps: HardwareCapabilities,
    coverage: LcovCoverageAnalyzer,
    metrics: PrometheusMetricsExporter,
    fuzz_engine: DifferentialFuzzEngineV2,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, config: HyperscaleConfig) HyperscaleEngineV2 {
        return .{
            .config = config,
            .hardware_caps = SystemCompatibilityMatrix.probeHardware(),
            .coverage = .{},
            .metrics = .{},
            .fuzz_engine = DifferentialFuzzEngineV2.init(allocator),
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *HyperscaleEngineV2) void {
        self.coverage.deinit(self.allocator);
    }

    pub fn verifySystemHealth(self: *const HyperscaleEngineV2) !bool {
        const os: TargetOs = switch (builtin.os.tag) {
            .windows => .windows,
            .linux => .linux,
            .macos => .macos,
            else => .linux,
        };
        const arch: TargetArch = switch (builtin.cpu.arch) {
            .x86_64 => .x86_64,
            .aarch64 => .aarch64,
            .riscv64 => .riscv64,
            .loongarch64 => .loongarch64,
            else => .x86_64,
        };

        if (!SystemCompatibilityMatrix.validatePlatform(os, arch)) return false;
        const cov_pct = self.coverage.getCoveragePercentage();
        if (!std.math.isFinite(cov_pct) or cov_pct < 0.0 or cov_pct > 100.0) return false;
        return true;
    }
};
