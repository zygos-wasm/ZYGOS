// ZYGOS Core Module
const std = @import("std");
pub const types = @import("types.zig");
pub const opcodes = @import("opcodes.zig");
pub const errors = @import("errors.zig");
pub const debug = @import("debug.zig");
pub const decoder = @import("decoder.zig");
pub const module = @import("module.zig");
pub const validator = @import("validator.zig");
pub const WASI = wasi.WASI;
pub const wasi_preview2 = @import("wasi/preview2.zig");
pub const wasi_preview3 = @import("wasi/preview3.zig");
pub const gc = @import("gc.zig");
pub const concurrent_gc = @import("gc/concurrent_gc.zig");
pub const vm = @import("vm.zig");
pub const wasi = @import("wasi.zig");
pub const migration = @import("vm/migration.zig");
pub const live_migration = @import("vm/live_migration.zig");
pub const component = @import("component.zig");
pub const component_model = @import("component/model.zig");
pub const cli_component = @import("cli_component.zig");
pub const dwarf = if (!is_minimal_profile) @import("dwarf.zig") else struct {};
pub const gdb = if (!is_minimal_profile) @import("gdb.zig") else struct {};
pub const cdp = if (!is_minimal_profile) @import("cdp.zig") else struct {};
pub const parser_sandbox = if (!is_minimal_profile) @import("vm/parser_sandbox.zig") else struct {};
pub const security = @import("security/analyzer.zig");
pub const security_enclave = if (!is_minimal_profile) @import("security/enclave.zig") else struct {};
pub const constant_time = @import("security/constant_time.zig");
pub const attestation_verify = @import("security/attestation_verify.zig");
pub const crypto_pq = @import("security/crypto_pq.zig");
pub const hyperscale_engine = if (!is_minimal_profile) @import("hyperscale_engine.zig") else struct {};
pub const formal_lean4 = if (!is_minimal_profile) @import("jit/formal_lean4.zig") else struct {};
pub const v3_omnipresent = if (!is_minimal_profile) @import("zygos_v3_omnipresent.zig") else struct {};
pub const stack_switching_fx = if (has_native_jit) @import("jit/stack_switching_fx.zig") else struct {};
pub const quantum_continuation = @import("vm/quantum_continuation.zig");
pub const wasmfx_fibers = @import("wasmfx/fibers.zig");
pub const unikernel = @import("pal/unikernel.zig");
pub const uefi_bootloader = @import("pal/bootloader/uefi.zig");
pub const virtio_net = @import("pal/drivers/virtio_net.zig");
pub const aarch64_unikernel = @import("pal/aarch64_unikernel.zig");
pub const pit = @import("pal/pit.zig");
pub const net = @import("pal/net/net.zig");
pub const quic_congestion = @import("wasi/quic_congestion.zig");
pub const x509 = @import("security/x509.zig");
pub const zk = if (!is_minimal_profile) @import("zk/zkwasm_prover.zig") else struct {};
pub const zk_bridge = if (!is_minimal_profile) @import("zk/runtime_bridge.zig") else struct {};
pub const neuro_jit = if (has_native_jit) @import("jit/neuro_jit.zig") else struct {};
pub const metrics = if (!is_minimal_profile) struct {
    pub const UserEventsProvider = @import("metrics/ebpf_user_events.zig").UserEventsProvider;
    pub const FlamegraphExporter = @import("metrics/flamegraph.zig").FlamegraphExporter;
} else struct {};
pub const prometheus = if (!is_minimal_profile) @import("metrics/prometheus.zig") else struct {};

pub const wasi_nn_accel = if (has_native_jit) @import("jit/wasi_nn_accel.zig") else struct {};
pub const wasi_nn_partition = if (has_native_jit) @import("jit/wasi_nn_partition.zig") else struct {};
pub const webgpu = @import("wasi/webgpu.zig");
pub const vulkan_compute = @import("wasi/vulkan_compute.zig");
pub const dx12_cache = if (!is_minimal_profile) @import("wasi/dx12_cache.zig") else struct {};
pub const metal_compute = if (!is_minimal_profile) @import("wasi/metal_compute.zig") else struct {};
pub const nn_backends = if (!is_minimal_profile) @import("wasi/nn_backends.zig") else struct {};
pub const gpu_ptx = if (has_native_jit) @import("jit/gpu_ptx_spirv.zig") else struct {};
pub const graph_coloring = if (has_native_jit) @import("jit/graph_coloring_regalloc.zig") else struct {};
pub const optimizer_p24 = if (has_native_jit) @import("jit/optimizer_p24.zig") else struct {};
pub const speculation = if (has_native_jit) @import("jit/spectre_mitigation.zig") else struct {};
pub const jit_spectre = speculation;
pub const wit_parser = @import("component/wit_parser.zig");
pub const wasi_ring_pool = if (!is_minimal_profile) @import("wasi_ring_pool.zig") else struct {};
pub const wasi_io_uring = if (!is_minimal_profile) @import("wasi_io_uring.zig") else struct {};
pub const canonical_abi_jit = if (has_native_jit) @import("component/canonical_abi_jit.zig") else struct {};
pub const wit_jit_encoder = if (has_native_jit) @import("component/wit_jit_encoder.zig") else struct {};
pub const codegen_arm64 = if (has_native_jit) @import("jit/codegen_arm64.zig") else struct {};
pub const traps = vm.traps_mod;
pub const TenantQuota = vm.TenantQuota;
pub const TenantLimits = vm.TenantLimits;

pub const pal = @import("pal/pal.zig");
pub const PAL = pal.PAL;

const builtin = @import("builtin");

const build_options = @import("build_options");

pub const allocator_mod = @import("vm/allocator.zig");
pub const FreestandingMinimalAllocator = allocator_mod.FreestandingMinimalAllocator;
pub const is_minimal_profile = allocator_mod.is_minimal_profile;
pub const getMinimalAllocator = allocator_mod.getMinimalAllocator;
pub const getDefaultAllocator = allocator_mod.getDefaultAllocator;

// Expose JIT / AOT and other native dependencies only if not pure interpreter and native host has a real JIT backend.
pub const has_native_jit = jit.has_native_jit_arch and !build_options.pure_interpreter and !is_minimal_profile and !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding;

pub const aot = if (has_native_jit) @import("aot.zig") else struct {};
pub const jit = @import("jit.zig");
pub const jit_impl = if (has_native_jit) @import("jit_impl.zig") else struct {};
pub const ffi = if (!(builtin.cpu.arch.isWasm() and builtin.os.tag == .freestanding)) @import("ffi.zig") else struct {};
pub const wasm_c_api = if (!(builtin.cpu.arch.isWasm() and builtin.os.tag == .freestanding)) @import("ffi/wasm_c_api.zig") else struct {};

pub const sync = struct {
    pub const lockfree = @import("sync/lockfree.zig");
    pub const atomic64 = @import("sync/atomic64.zig");
};

comptime {
    if (!builtin.cpu.arch.isWasm() or @import("root") == @This()) {
        _ = ffi;
        _ = wasm_c_api;
    }
    _ = sync;
    if (builtin.is_test and !(builtin.cpu.arch.isWasm() and builtin.os.tag == .freestanding)) {
        _ = @import("cli_preinit.zig");
    }
}

pub const preview2 = if (has_native_jit) @import("wasi/preview2.zig") else struct {};
pub const telemetry = @import("debug/telemetry.zig");
pub const data_race_detector = @import("debug/data_race_detector.zig");
pub const async_net = if (has_native_jit) @import("wasi/async.zig") else struct {};
pub const cli_migration = if (has_native_jit) @import("cli_migration.zig") else struct {};
pub const canonical_abi = @import("wasi/canonical_abi.zig");
pub const oci = if (has_native_jit) @import("oci/shim.zig") else struct {
    pub const OciManager = struct {
        idle_timeout_ms: ?u64 = null,
        pub fn init(allocator: std.mem.Allocator, state_dir: []const u8, self_exe: []const u8) !OciManager {
            _ = allocator;
            _ = state_dir;
            _ = self_exe;
            return error.OciUnsupportedInPureInterpreter;
        }
        pub fn deinit(self: *OciManager) void {
            _ = self;
        }
        pub fn runDaemonLoop(self: *const OciManager) !void {
            _ = self;
            return error.OciUnsupportedInPureInterpreter;
        }
        pub fn sendIpcRequest(self: *const OciManager, cmd: []const u8, id: []const u8, bundle: ?[]const u8, signal: ?[]const u8) !struct {
            value: struct { state: ?struct {} = null, metrics: ?[]const u8 = null, error_msg: ?[]const u8 = null } = .{},
            pub fn deinit(s: *const @This()) void {
                _ = s;
            }
        } {
            _ = self;
            _ = cmd;
            _ = id;
            _ = bundle;
            _ = signal;
            return error.OciUnsupportedInPureInterpreter;
        }
        pub fn loadState(self: *const OciManager, id: []const u8) !struct {
            value: struct { status: []const u8 = "stopped", exit_code: i32 = 0 } = .{},
            pub fn deinit(s: *const @This()) void {
                _ = s;
            }
        } {
            _ = self;
            _ = id;
            return error.OciUnsupportedInPureInterpreter;
        }
        pub fn saveState(self: *const OciManager, state: anytype) !void {
            _ = self;
            _ = state;
            return error.OciUnsupportedInPureInterpreter;
        }
        pub fn runContainerWorkload(self: *const OciManager, id: []const u8) !void {
            _ = self;
            _ = id;
            return error.OciUnsupportedInPureInterpreter;
        }
    };
};
pub const llvm_aot = if (has_native_jit) @import("aot/llvm_codegen.zig") else struct {};
pub const bounds_check = @import("vm/bounds_check.zig");
pub const compactor = @import("vm/compactor.zig");
pub const parallel = if (has_native_jit) @import("jit/parallel.zig") else struct {};
pub const gpu_thermal = if (!is_minimal_profile) @import("gpu_thermal.zig") else struct {};
pub const fuzz_parallel = if (!is_minimal_profile) @import("fuzz_parallel.zig") else struct {};
pub const jit_baseline = if (has_native_jit) @import("jit/baseline.zig") else struct {};
pub const registry = @import("component/registry.zig");

comptime {
    @setEvalBranchQuota(20000);
    if (builtin.is_test) {
        if (!is_minimal_profile) {
            std.testing.refAllDecls(gpu_thermal);
            std.testing.refAllDecls(fuzz_parallel);
        }
        if (has_native_jit) {
            std.testing.refAllDecls(jit_baseline);
            std.testing.refAllDecls(ffi);
            std.testing.refAllDecls(wasm_c_api);
            std.testing.refAllDecls(preview2);
            std.testing.refAllDecls(async_net);
            std.testing.refAllDecls(oci);
            std.testing.refAllDecls(llvm_aot);
            std.testing.refAllDecls(@import("aot/compilation_cache.zig"));
            std.testing.refAllDecls(@import("aot/llvm_tier3.zig"));
            std.testing.refAllDecls(parallel);
            std.testing.refAllDecls(jit);
            std.testing.refAllDecls(@import("jit_impl.zig"));
            std.testing.refAllDecls(@import("jit/ssa.zig"));
            std.testing.refAllDecls(@import("jit/graph_coloring_regalloc.zig"));
            std.testing.refAllDecls(@import("jit/codegen_loongarch64.zig"));
            std.testing.refAllDecls(@import("jit/codegen_riscv64.zig"));
            std.testing.refAllDecls(@import("jit/coverage.zig"));
            std.testing.refAllDecls(@import("jit/smt_export.zig"));
            std.testing.refAllDecls(zk);
            std.testing.refAllDecls(zk_bridge);
            std.testing.refAllDecls(debug);
            std.testing.refAllDecls(debug.replay);
            std.testing.refAllDecls(debug.control_socket);
        }
        std.testing.refAllDecls(telemetry);
        std.testing.refAllDecls(bounds_check);
        std.testing.refAllDecls(compactor);
        std.testing.refAllDecls(registry);
        std.testing.refAllDecls(canonical_abi);
        std.testing.refAllDecls(@import("adapters/edge.zig"));
        std.testing.refAllDecls(@import("gc/tlab_allocator.zig"));
        std.testing.refAllDecls(@import("gc/wasm3_gc.zig"));
        std.testing.refAllDecls(@import("gc/weak_ref.zig"));
        std.testing.refAllDecls(@import("component/async_stream.zig"));
        std.testing.refAllDecls(@import("component/canonical.zig"));
        std.testing.refAllDecls(@import("component/model.zig"));
        std.testing.refAllDecls(@import("component/resource_table.zig"));
        std.testing.refAllDecls(@import("component/type_verifier.zig"));
        std.testing.refAllDecls(@import("component/decoder.zig"));
        std.testing.refAllDecls(@import("component/bridge.zig"));
        std.testing.refAllDecls(@import("metrics/prometheus.zig"));
        std.testing.refAllDecls(aarch64_unikernel);
        std.testing.refAllDecls(@import("pal/wasm_ring0.zig"));
        std.testing.refAllDecls(@import("pal/net/stack.zig"));
        std.testing.refAllDecls(@import("pal/net/tcp.zig"));
        std.testing.refAllDecls(security);
        std.testing.refAllDecls(crypto_pq);
        std.testing.refAllDecls(x509);
        std.testing.refAllDecls(sync.lockfree);
        std.testing.refAllDecls(@import("vm/cross_boundary_unwind.zig"));
        std.testing.refAllDecls(@import("zk/air_constraints.zig"));
        std.testing.refAllDecls(@import("zk/air_cpu.zig"));
        std.testing.refAllDecls(@import("zk/deep_ali.zig"));
        std.testing.refAllDecls(@import("zk/fri.zig"));
        std.testing.refAllDecls(@import("zk/goldilocks.zig"));
        std.testing.refAllDecls(@import("zk/logup.zig"));
        std.testing.refAllDecls(@import("zk/multi_matrix_tree.zig"));
        std.testing.refAllDecls(@import("zk/trace_schema.zig"));
        std.testing.refAllDecls(@import("zk/trace_table.zig"));
        std.testing.refAllDecls(@import("zk/wasm_decoder.zig"));
        std.testing.refAllDecls(@import("zk/wasm_program_vk.zig"));
        std.testing.refAllDecls(@import("zk/wasm_trace_vm.zig"));
        std.testing.refAllDecls(@import("zk/wasm_validator.zig"));
    }
}

// Re-exports of primary structured types for external convenience
pub const Value = types.Value;
pub const ValType = types.ValType;
pub const RefType = types.RefType;
pub const BlockType = types.BlockType;
pub const FuncType = types.FuncType;
pub const Opcode = opcodes.Opcode;
pub const WasmError = errors.WasmError;
pub const Decoder = decoder.Decoder;
pub const Module = module.Module;
pub const Validator = validator.Validator;
pub const ExecutableMemory = if (has_native_jit) aot.ExecutableMemory else struct {};
pub const AotCompiler = if (has_native_jit) aot.AotCompiler else struct {};
pub const AotInstance = if (has_native_jit) aot.AotInstance else struct {};
pub const compileModule = if (has_native_jit) aot.compileModule else struct {};

pub const Store = vm.Store;
pub const Instance = vm.Instance;
pub const Linker = vm.Linker;
pub const Interpreter = vm.Interpreter;
pub const invoke = vm.invoke;
pub const instantiate = vm.instantiate;
pub const Scheduler = vm.Scheduler;

pub const snapshot = @import("vm/snapshot.zig");
pub const Snapshot = snapshot.Snapshot;
pub const InstancePool = snapshot.InstancePool;

pub fn version() []const u8 {
    return "0.1.0-alpha";
}

pub fn parse(allocator: std.mem.Allocator, data: []const u8) WasmError!Module {
    var dec = Decoder.init(data);
    return dec.decode(allocator);
}

pub fn parseAndValidate(allocator: std.mem.Allocator, data: []const u8) WasmError!Module {
    var dec = Decoder.init(data);
    var mod = try dec.decode(allocator);
    errdefer mod.deinit();

    var val = Validator.init(allocator, &mod);
    try val.validate();

    return mod;
}

pub fn parseAndValidateSandboxed(allocator: std.mem.Allocator, data: []const u8) WasmError!Module {
    if (comptime is_minimal_profile) {
        return try parseAndValidate(allocator, data);
    }
    return parser_sandbox.runSandboxed(
        allocator,
        128 * 1024 * 1024, // 128MB hard memory quota
        Module,
        parseAndValidate,
        .{data},
    ) catch |err| {
        if (err == error.OutOfMemory or err == error.SandboxFailed) {
            return error.MalformedSection;
        }
        return @errorCast(err);
    };
}

/// Security manager for cryptographic capability verification
/// during WebAssembly module loading and execution.
pub const SecurityManager = struct {
    authorized_hashes: std.AutoHashMap([32]u8, void),

    pub fn init(allocator: std.mem.Allocator) SecurityManager {
        return .{
            .authorized_hashes = std.AutoHashMap([32]u8, void).init(allocator),
        };
    }

    pub fn deinit(self: *SecurityManager) void {
        self.authorized_hashes.deinit();
    }

    /// Authorizes a specific module SHA-256 hash.
    pub fn authorizeHash(self: *SecurityManager, hash: [32]u8) !void {
        try self.authorized_hashes.put(hash, {});
    }

    /// Verifies if bytecode matches an authorized hash.
    pub fn verifyModuleHash(self: *const SecurityManager, bytecode: []const u8) bool {
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytecode, &hash, .{});
        return self.authorized_hashes.contains(hash);
    }

    /// Verifies Ed25519 digital signature of module bytecode.
    pub fn verifyEd25519Signature(public_key: [32]u8, signature: [64]u8, bytecode: []const u8) bool {
        const pk = std.crypto.sign.Ed25519.PublicKey.fromBytes(public_key) catch return false;
        const sig = std.crypto.sign.Ed25519.Signature.fromBytes(signature);
        sig.verify(bytecode, pk) catch return false;
        return true;
    }

    /// Verifies hash, runs static binary security analysis, and safely loads module.
    pub fn verifyAndLoad(self: *const SecurityManager, allocator: std.mem.Allocator, bytecode: []const u8) !Module {
        return self.verifyAndLoadWithPolicy(allocator, bytecode, .{});
    }

    /// Verifies hash, runs static binary security analysis under explicit policy, and loads module.
    pub fn verifyAndLoadWithPolicy(
        self: *const SecurityManager,
        allocator: std.mem.Allocator,
        bytecode: []const u8,
        policy: security.BinarySecurityAnalyzer.DefaultPolicy,
    ) !Module {
        if (!self.verifyModuleHash(bytecode)) return error.UnauthorizedModule;
        var mod = try parseAndValidate(allocator, bytecode);
        errdefer mod.deinit();
        var analyzer = security.BinarySecurityAnalyzer.init(allocator, policy);
        _ = try analyzer.analyze(&mod);
        return mod;
    }

    /// Post-quantum signature attached to a module at the load gate.
    pub const SignedPayload = struct {
        signature: crypto_pq.HybridSignatureEngine.HybridSignature,
        public_key: []const u8,
    };

    /// Module load gate policy.
    /// The default is open: a plain module, with no signature and on no
    /// list, loads exactly as it always has. The checks only
    /// tighten when the caller asks explicitly.
    pub const LoadGate = struct {
        signed: ?SignedPayload = null,
        require_allowlist: bool = false,
    };

    /// Single load gate used by the production path (CLI `run`).
    /// With a signature attached, the module goes through
    /// `SignedModuleLoader.verifyAndLoadModule` before any parsing:
    /// an invalid signature blocks the load. With `require_allowlist`, the load
    /// goes through `verifyAndLoad` (authorized hash + static analysis).
    /// With neither, the behavior is that of `parseAndValidate`.
    pub fn loadWithGate(
        self: *const SecurityManager,
        allocator: std.mem.Allocator,
        bytecode: []const u8,
        gate: LoadGate,
    ) !Module {
        if (gate.signed) |payload| {
            _ = try crypto_pq.SignedModuleLoader.verifyAndLoadModule(
                bytecode,
                payload.signature,
                payload.public_key,
            );
        }
        if (gate.require_allowlist) {
            return self.verifyAndLoad(allocator, bytecode);
        }
        return parseAndValidate(allocator, bytecode);
    }
};

pub fn panic(msg: []const u8, error_return_trace: ?*std.lang.StackTrace, ret_addr: ?usize) noreturn {
    _ = error_return_trace;
    _ = ret_addr;
    // Perform emergency WASI cleanup on crash/panic
    @import("vm/traps.zig").emergencyCleanupWasi();
    std.debug.print("PANIC: {s}\n", .{msg});
    std.process.abort();
}
