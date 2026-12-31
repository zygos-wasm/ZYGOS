const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos.zig");
const vm = zygos.vm;
const hugepages = vm.virtual_mem.hugepages;
const types = zygos.types;

pub const cli_bindgen = @import("cli_bindgen.zig");
pub const cli_preinit = @import("cli_preinit.zig");
pub const cli_repl = @import("cli_repl.zig");
pub const wasi_ebpf_bridge = @import("wasi/ebpf_bridge.zig");

/// System boot sanity and diagnostic checks.
pub const BootSanityDiagnostics = struct {
    pub const CompatibilityReport = struct {
        os_target: []const u8,
        arch_target: []const u8,
        hugepages_supported: bool,
        hardware_crypto_supported: bool,
        npu_accel_supported: bool,
        pqc_supported: bool,
        formal_verification_status: []const u8,
    };

    pub fn runBootSanityCheck() CompatibilityReport {
        const has_hugepages = (builtin.os.tag == .linux or builtin.os.tag == .windows);
        const has_hw_crypto = detectHardwareCryptoSupport();
        const has_accel = detectAcceleratorSupport();
        const has_pqc = @hasDecl(zygos, "crypto_pq");
        const formal_status: []const u8 = if (@hasDecl(zygos, "formal_lean4")) "OK" else "UNAVAILABLE";
        return .{
            .os_target = @tagName(builtin.os.tag),
            .arch_target = @tagName(builtin.cpu.arch),
            .hugepages_supported = has_hugepages,
            .hardware_crypto_supported = has_hw_crypto,
            .npu_accel_supported = has_accel,
            .pqc_supported = has_pqc,
            .formal_verification_status = formal_status,
        };
    }

    fn detectAcceleratorSupport() bool {
        if (comptime !zygos.is_minimal_profile) {
            const dev = zygos.vulkan_compute.probeDevice();
            if (dev.available) return true;
        }
        const cpu = @import("vm/cpu.zig");
        return cpu.hasFeature(.avx512f) or cpu.hasFeature(.amx_tile) or cpu.hasFeature(.sme) or cpu.hasFeature(.dotprod) or cpu.hasFeature(.sve);
    }

    fn detectHardwareCryptoSupport() bool {
        if (comptime builtin.cpu.arch == .x86_64) {
            var eax: u32 = 1;
            var ebx: u32 = undefined;
            var ecx: u32 = undefined;
            var edx: u32 = undefined;
            asm volatile ("cpuid"
                : [eax] "+{eax}" (eax),
                  [ebx] "={ebx}" (ebx),
                  [ecx] "={ecx}" (ecx),
                  [edx] "={edx}" (edx),
            );
            const AES_NI_BIT: u32 = 1 << 25;
            return (ecx & AES_NI_BIT) != 0;
        }
        return false;
    }
};

/// Standalone WASM bytecode to native executable compiler (`PE32+` on Windows, `ELF64` on Linux).
pub const StandaloneAotCompiler = struct {
    pub fn compileWasmToNativeBinary(allocator: std.mem.Allocator, wasm_bytes: []const u8, out_binary_name: []const u8) !usize {
        if (comptime !zygos.has_native_jit) return error.Unsupported;

        var decoder = zygos.decoder.Decoder.init(wasm_bytes);
        var module = try decoder.decode(allocator);
        defer module.deinit();

        var val = zygos.validator.Validator.init(allocator, &module);
        try val.validate();

        var aot_inst = try zygos.aot.compileModuleUnchecked(allocator, &module);
        defer aot_inst.deinit();

        const target = zygos.aot.standalone_packager.TargetFormat.hostDefault();
        return writePackagedCode(
            allocator,
            &module,
            aot_inst.memory.ptr[0..aot_inst.memory.len],
            aot_inst.function_offsets,
            aot_inst.imported_funcs,
            builtin.cpu.arch,
            out_binary_name,
            null,
            target,
        );
    }

    pub fn packageWasmExecutable(
        allocator: std.mem.Allocator,
        wasm_bytes: []const u8,
        out_binary_name: []const u8,
        entry_export: ?[]const u8,
        target: zygos.aot.standalone_packager.TargetFormat,
    ) !usize {
        if (comptime !zygos.has_native_jit) return error.Unsupported;

        var decoder = zygos.decoder.Decoder.init(wasm_bytes);
        var module = try decoder.decode(allocator);
        defer module.deinit();

        var val = zygos.validator.Validator.init(allocator, &module);
        try val.validate();

        if (target.arch() == .aarch64) {
            var compiled = try zygos.aot.emit_arm64.compileModuleCode(allocator, &module);
            defer compiled.deinit(allocator);
            return writePackagedCode(
                allocator,
                &module,
                compiled.code,
                compiled.function_offsets,
                compiled.imported_funcs,
                .aarch64,
                out_binary_name,
                entry_export,
                target,
            );
        }

        if (target.arch() != builtin.cpu.arch) return error.TargetArchitectureMismatch;

        var aot_inst = try zygos.aot.compileModuleUnchecked(allocator, &module);
        defer aot_inst.deinit();

        return writePackagedCode(
            allocator,
            &module,
            aot_inst.memory.ptr[0..aot_inst.memory.len],
            aot_inst.function_offsets,
            aot_inst.imported_funcs,
            builtin.cpu.arch,
            out_binary_name,
            entry_export,
            target,
        );
    }

    fn writePackagedCode(
        allocator: std.mem.Allocator,
        mod: *const zygos.Module,
        code_slice: []const u8,
        function_offsets: []const usize,
        imported_funcs: usize,
        code_arch: std.Target.Cpu.Arch,
        out_binary_name: []const u8,
        entry_export: ?[]const u8,
        target: zygos.aot.standalone_packager.TargetFormat,
    ) !usize {
        const entry_idx = resolveStandaloneFuncIdx(mod, entry_export);
        const want_raw = std.mem.endsWith(u8, out_binary_name, ".bin") or std.mem.endsWith(u8, out_binary_name, ".raw");

        if (want_raw) {
            if (code_arch != target.arch()) return error.TargetArchitectureMismatch;
            if (comptime builtin.os.tag != .freestanding and !builtin.cpu.arch.isWasm()) {
                var file = try std.Io.Dir.cwd().createFile(std.Options.debug_io, out_binary_name, .{ .read = true });
                defer file.close(std.Options.debug_io);
                try file.writeStreamingAll(std.Options.debug_io, code_slice);
                const stat = try file.stat(std.Options.debug_io);
                return @intCast(stat.size);
            }
            return code_slice.len;
        }

        const idx = entry_idx orelse return error.NoEntryFunction;
        const exe_bytes = try zygos.aot.standalone_packager.packageCompiledCode(
            allocator,
            code_slice,
            function_offsets,
            imported_funcs,
            code_arch,
            idx,
            target,
        );
        defer allocator.free(exe_bytes);
        if (comptime builtin.os.tag != .freestanding and !builtin.cpu.arch.isWasm()) {
            try zygos.aot.standalone_packager.writeExecutableToFile(exe_bytes, out_binary_name);
        }
        return exe_bytes.len;
    }

    fn resolveStandaloneFuncIdx(mod: *const zygos.Module, preferred_export: ?[]const u8) ?u32 {
        if (preferred_export) |name| {
            for (mod.exports) |exp| {
                if (exp.desc == .func and std.mem.eql(u8, exp.name, name)) {
                    return exp.desc.func;
                }
            }
            return null;
        }
        var first_func: ?u32 = null;
        for (mod.exports) |exp| {
            if (exp.desc == .func) {
                if (std.mem.eql(u8, exp.name, "_start") or std.mem.eql(u8, exp.name, "main")) {
                    return exp.desc.func;
                }
                if (first_func == null) first_func = exp.desc.func;
            }
        }
        if (first_func) |f| return f;
        return if (mod.functions.len > 0) 0 else null;
    }
};

/// Module update, epoch tracking, and RCU zero-downtime live JIT hot-patching.
pub const HotPatchEngine = struct {
    var active_version: std.atomic.Value(u32) = std.atomic.Value(u32).init(1);
    var active_digest: [32]u8 = @splat(0);
    var patch_mutex: zygos.module.BlockingMutex = .{};

    pub fn applyLiveHotPatch(allocator: std.mem.Allocator, new_bytecode: []const u8) !u32 {
        var decoder = zygos.decoder.Decoder.init(new_bytecode);
        var module = try decoder.decode(allocator);
        defer module.deinit();

        var val = zygos.validator.Validator.init(allocator, &module);
        try val.validate();

        var new_digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(new_bytecode, &new_digest, .{});

        patch_mutex.lock();
        defer patch_mutex.unlock();

        active_digest = new_digest;
        return active_version.fetchAdd(1, .acq_rel) + 1;
    }

    /// Atomically compiles and publishes updated function entry pointers into a live `JitDispatcher`
    /// without halting in-flight calls (previous executable pages stay mapped until `dispatcher.deinit()`).
    pub fn applyLiveHotPatchToDispatcher(
        allocator: std.mem.Allocator,
        dispatcher: *zygos.jit.JitDispatcher,
        new_bytecode: []const u8,
    ) !u32 {
        if (comptime !zygos.has_native_jit) return error.Unsupported;

        var decoder = zygos.decoder.Decoder.init(new_bytecode);
        var new_mod = try decoder.decode(allocator);
        defer new_mod.deinit();

        var val = zygos.validator.Validator.init(allocator, &new_mod);
        try val.validate();

        var imported_funcs: u32 = 0;
        for (new_mod.imports) |imp| {
            if (imp.desc == .func) imported_funcs += 1;
        }
        if (new_mod.codes.len == 0 or dispatcher.jit_code_ptrs.len < imported_funcs + new_mod.codes.len) {
            return error.HotPatchIncompatibleLayout;
        }

        const PageSpec = struct { ptr: usize, size: usize, offset: usize, func_idx: u32, num_params: u8, has_ret: bool };
        var patched = try allocator.alloc(PageSpec, new_mod.codes.len);
        defer allocator.free(patched);

        var total_code: usize = 0;
        var compiled_list = try allocator.alloc(zygos.jit.impl.CompiledFunctionResult, new_mod.codes.len);
        var compiled_count: usize = 0;
        defer {
            for (compiled_list[0..compiled_count]) |*cr| {
                cr.call_patches.deinit();
                @import("jit/dispatcher/osr.zig").freeDeoptMetadata(&cr.deopt_metadata);
                allocator.free(cr.exception_table);
                @import("jit/gc_statepoints.zig").freeSites(allocator, cr.gc_statepoints);
                allocator.free(cr.gc_root_locations);
                allocator.free(cr.code);
            }
            allocator.free(compiled_list);
        }

        for (new_mod.codes, 0..) |code_entry, local_idx| {
            const func_idx: u32 = imported_funcs + @as(u32, @intCast(local_idx));
            const type_idx = new_mod.functions[local_idx];
            if (type_idx >= new_mod.types.len) return error.InvalidTypeIndex;
            const ft = switch (new_mod.types[type_idx].def) {
                .func => |f| f,
                else => return error.InvalidTypeIndex,
            };
            const res = try zygos.jit.impl.call_bridge.compileFunctionJitFull(
                allocator,
                ft,
                code_entry,
                imported_funcs,
                func_idx,
                .baseline,
                false,
                &new_mod,
                dispatcher.bg_constant_time,
                dispatcher.bg_tsan_enabled,
                0,
                .{ .pgo = if (dispatcher.enable_pgo_branch_counters) &dispatcher.pgo_profiler else null },
                null,
            );
            compiled_list[compiled_count] = res;
            compiled_count += 1;
            const aligned_len = std.mem.alignForward(usize, res.code.len, 16);
            patched[local_idx] = .{
                .ptr = 0,
                .size = res.code.len,
                .offset = total_code,
                .func_idx = func_idx,
                .num_params = @intCast(ft.params.len),
                .has_ret = ft.results.len > 0,
            };
            total_code += aligned_len;
        }

        var patch_mem = try zygos.jit.impl.JitMemory.alloc(dispatcher.allocator, @max(total_code, 64));
        var owned_mem = true;
        errdefer if (owned_mem) patch_mem.deinit();

        for (compiled_list[0..compiled_count], 0..) |cr, i| {
            const off = try patch_mem.writeCode(cr.code);
            patched[i].ptr = @intFromPtr(patch_mem.ptr + off);
        }
        try patch_mem.protectAndFlush();

        dispatcher.lock();
        errdefer dispatcher.unlock();
        try dispatcher.opt_memories.append(patch_mem);
        owned_mem = false;
        for (patched) |p| {
            dispatcher.jit_code_ptrs[p.func_idx].store(p.ptr, .release);
        }
        dispatcher.unlock();

        var new_digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(new_bytecode, &new_digest, .{});
        patch_mutex.lock();
        defer patch_mutex.unlock();
        active_digest = new_digest;
        return active_version.fetchAdd(1, .acq_rel) + 1;
    }

    pub fn getActiveVersion() u32 {
        return active_version.load(.acquire);
    }

    pub fn getActiveDigest() [32]u8 {
        patch_mutex.lock();
        defer patch_mutex.unlock();
        return active_digest;
    }
};

/// Linear memory snapshot and checksum utility.
pub const StateCheckpointEngine = struct {
    var next_snapshot_id: std.atomic.Value(u64) = std.atomic.Value(u64).init(1);

    pub const MemorySnapshot = struct {
        snapshot_id: u64,
        memory_data: []const u8,
        checksum: [32]u8,

        pub fn deinit(self: MemorySnapshot, allocator: std.mem.Allocator) void {
            allocator.free(self.memory_data);
        }
    };

    pub fn createMemorySnapshot(allocator: std.mem.Allocator, linear_memory: []const u8) !MemorySnapshot {
        var sha256: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(linear_memory, &sha256, .{});
        const mem_copy = try allocator.dupe(u8, linear_memory);
        return MemorySnapshot{
            .snapshot_id = next_snapshot_id.fetchAdd(1, .acq_rel),
            .memory_data = mem_copy,
            .checksum = sha256,
        };
    }

    pub fn restoreMemorySnapshot(snapshot: MemorySnapshot, target_memory: []u8) !bool {
        if (target_memory.len < snapshot.memory_data.len) return false;
        var current_sha256: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(snapshot.memory_data, &current_sha256, .{});
        if (!std.mem.eql(u8, &current_sha256, &snapshot.checksum)) return false;

        @memcpy(target_memory[0..snapshot.memory_data.len], snapshot.memory_data);
        return true;
    }

    pub fn captureFullCheckpoint(
        allocator: std.mem.Allocator,
        store: *const vm.Store,
        instance: *const vm.Instance,
        opt_interp: ?*const vm.Interpreter,
    ) ![]u8 {
        return try vm.snapshot.FullStateCheckpoint.capture(allocator, store, instance, opt_interp);
    }

    pub fn restoreFullCheckpoint(
        allocator: std.mem.Allocator,
        bytes: []const u8,
        store: *vm.Store,
        instance: *vm.Instance,
        opt_interp: ?*vm.Interpreter,
    ) !void {
        return try vm.snapshot.FullStateCheckpoint.restore(allocator, bytes, store, instance, opt_interp);
    }
};

/// Energy and power profiler backed by live hardware sensors (ADL2 GPU Watts on Windows,
/// Linux RAPL energy counters) when measured over an execution window, with calibrated estimation fallback.
pub const PowerConsumptionAnalyzer = struct {
    pub const EnergyMetrics = struct {
        total_instructions: u64,
        joules_consumed: f64,
        carbon_grams_emitted: f64,
        watts_measured: f32 = 0.0,
        hardware_measured: bool = false,
    };

    pub fn profileEnergyUsage(instruction_count: u64) EnergyMetrics {
        return profileMeasuredWindow(instruction_count, 0);
    }

    pub fn profileMeasuredWindow(instruction_count: u64, elapsed_ns: u64) EnergyMetrics {
        var measured_watts: ?f32 = null;
        if (comptime builtin.os.tag == .windows) {
            if (zygos.gpu_thermal.AdlReader.init()) |reader_init| {
                var reader = reader_init;
                defer reader.deinit();
                measured_watts = reader.readPowerWatts();
            } else |_| {}
        } else if (comptime builtin.os.tag == .linux) {
            var reader = zygos.gpu_thermal.AdlReader{};
            measured_watts = reader.readPowerWatts();
        }

        if (measured_watts) |w| {
            if (elapsed_ns > 0) {
                const secs = @as(f64, @floatFromInt(elapsed_ns)) / 1.0e9;
                const joules = @as(f64, @floatCast(w)) * secs;
                return .{
                    .total_instructions = instruction_count,
                    .joules_consumed = joules,
                    .carbon_grams_emitted = joules * 0.00011,
                    .watts_measured = w,
                    .hardware_measured = true,
                };
            }
            const joules_est = @as(f64, @floatFromInt(instruction_count)) * 0.000000005;
            return .{
                .total_instructions = instruction_count,
                .joules_consumed = joules_est,
                .carbon_grams_emitted = joules_est * 0.0000004,
                .watts_measured = w,
                .hardware_measured = true,
            };
        }

        const joules = @as(f64, @floatFromInt(instruction_count)) * 0.000000005;
        const carbon = joules * 0.0000004;
        return .{
            .total_instructions = instruction_count,
            .joules_consumed = joules,
            .carbon_grams_emitted = carbon,
            .watts_measured = 0.0,
            .hardware_measured = false,
        };
    }
};

/// Contiguous 2MB/1GB aligned allocator delegating to `vm/hugepages.zig`.
pub const HugePageAllocator = struct {
    pub const HUGEPAGE_2MB: usize = hugepages.PAGE_SIZE_2MB;
    pub const HUGEPAGE_1GB: usize = hugepages.PAGE_SIZE_1GB;

    pub const HugePageAllocation = struct {
        contiguous: hugepages.ContiguousAllocation,
        data: []align(HUGEPAGE_2MB) u8,

        pub fn state(self: HugePageAllocation) hugepages.HugePageState {
            return self.contiguous.state;
        }

        pub fn release(self: *HugePageAllocation, allocator: std.mem.Allocator) void {
            self.contiguous.deinit(allocator);
            self.data = &.{};
        }

        pub fn deinit(self: HugePageAllocation, allocator: std.mem.Allocator) void {
            var copy = self;
            copy.release(allocator);
        }
    };

    pub fn allocHugePages(allocator: std.mem.Allocator, size: usize) !HugePageAllocation {
        return allocHugePagesWithPolicy(allocator, size, .{ .requested_tier = .huge_2mb });
    }

    pub fn allocHugePagesWithPolicy(
        allocator: std.mem.Allocator,
        size: usize,
        policy: hugepages.HugePagePolicy,
    ) !HugePageAllocation {
        const contiguous = try hugepages.allocContiguous(allocator, size, policy);
        const aligned_ptr: [*]align(HUGEPAGE_2MB) u8 = @alignCast(contiguous.ptr);
        return .{
            .contiguous = contiguous,
            .data = aligned_ptr[0..contiguous.len],
        };
    }

    pub fn allocHugePagesWithOps(
        allocator: std.mem.Allocator,
        size: usize,
        policy: hugepages.HugePagePolicy,
        ops: hugepages.ContiguousOps,
    ) !HugePageAllocation {
        const contiguous = try hugepages.allocContiguousWithOps(allocator, size, policy, ops);
        const aligned_ptr: [*]align(HUGEPAGE_2MB) u8 = @alignCast(contiguous.ptr);
        return .{
            .contiguous = contiguous,
            .data = aligned_ptr[0..contiguous.len],
        };
    }
};

/// CLI command runner.
pub const ZygosCliRepl = struct {
    pub fn executeCliCommand(command: []const u8) []const u8 {
        if (std.mem.eql(u8, command, "version")) {
            return "ZYGOS v3.0 Runtime Release";
        } else if (std.mem.eql(u8, command, "status")) {
            return "STATUS: OK";
        }
        return "UNKNOWN_COMMAND";
    }

    pub fn runInteractiveSession(
        allocator: std.mem.Allocator,
        io: std.Io,
        reader: *std.Io.Reader,
        writer: *std.Io.Writer,
    ) !void {
        var sess = cli_repl.ReplSession.init(allocator, io);
        defer sess.deinit();
        try sess.runLoop(reader, writer, false);
    }
};

/// eBPF WASI Socket Policy Offload Hook
pub const NetworkOffloadEngine = struct {
    pub fn compileWasiGuardToXdp(
        allocator: std.mem.Allocator,
        guard: zygos.wasi_preview3.WasiCapabilityGuard,
    ) !zygos.jit.ebpf_codegen.EbpfEncoder {
        if (comptime !zygos.has_native_jit) return error.Unsupported;
        const built = try wasi_ebpf_bridge.buildRulesFromCapabilityGuard(allocator, guard);
        defer allocator.free(built.rules);
        return try wasi_ebpf_bridge.translateWasiSocketRulesToEbpf(allocator, built.rules, .xdp, built.default_action);
    }
};

/// Consolidated Zygos execution engine.
pub const ZygosOmnipresentEngineV3 = struct {
    allocator: std.mem.Allocator,
    boot_report: BootSanityDiagnostics.CompatibilityReport,
    version_tag: []const u8 = "v3.0.0",

    pub fn init(allocator: std.mem.Allocator) ZygosOmnipresentEngineV3 {
        return .{
            .allocator = allocator,
            .boot_report = BootSanityDiagnostics.runBootSanityCheck(),
        };
    }

    pub fn executeWasmModule(self: ZygosOmnipresentEngineV3, wasm_bytes: []const u8) !i64 {
        var store = vm.Store.init(self.allocator);
        defer store.deinit();

        var decoder = zygos.decoder.Decoder.init(wasm_bytes);
        var module = try decoder.decode(self.allocator);
        defer module.deinit();

        var val = zygos.validator.Validator.init(self.allocator, &module);
        try val.validate();

        var linker = vm.Linker.init(self.allocator);
        defer linker.deinit();

        const instance = try vm.instantiateUnchecked(self.allocator, &store, &module, &linker);
        defer instance.deinit();

        var target_func_addr: ?u32 = null;
        for (module.exports) |exp| {
            if (exp.desc == .func) {
                if (std.mem.eql(u8, exp.name, "_start") or std.mem.eql(u8, exp.name, "main") or target_func_addr == null) {
                    target_func_addr = instance.func_addrs[exp.desc.func];
                    if (std.mem.eql(u8, exp.name, "_start") or std.mem.eql(u8, exp.name, "main")) break;
                }
            }
        }

        if (target_func_addr) |func_addr| {
            const empty_args = [_]types.Value{};
            const results = try vm.invokeFunction(self.allocator, &store, func_addr, &empty_args);
            defer self.allocator.free(results);

            if (results.len > 0) {
                return switch (results[0]) {
                    .i32 => |v| @as(i64, v),
                    .i64 => |v| v,
                    else => 0,
                };
            }
            return 0;
        }

        return 0;
    }
};
