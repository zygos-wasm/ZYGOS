const std = @import("std");

pub const TestEntry = struct {
    file: []const u8,
    step_name: ?[]const u8 = null,
    step_desc: ?[]const u8 = null,
    install_bin: bool = false,
    in_test_step: bool = true,
    /// Per-entry optimize mode. Null follows the build-wide mode; an
    /// entry whose measured cost belongs to optimized code pins its
    /// own mode so the default gate build keeps it on that path.
    optimize_override: ?std.builtin.OptimizeMode = null,
};

pub const test_suite_entries = [_]TestEntry{
    .{ .file = "tests/basic_test.zig", .step_name = null, .step_desc = null, .install_bin = true, .in_test_step = true },
    .{ .file = "tests/phase31_test.zig", .step_name = "engine-test", .step_desc = "Run tests", .install_bin = true, .in_test_step = true },
    .{ .file = "tests/wiring_wave1_test.zig", .step_name = "wiring-wave1-test", .step_desc = "Run wiring wave 1 tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/host_exception_e2e_test.zig", .step_name = "host-exception-e2e-test", .step_desc = "Run host exception materialization E2E tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/host_exception_nested_test.zig", .step_name = "host-exception-nested-test", .step_desc = "Run host exception nesting and C flavor E2E tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/host_exception_jit_test.zig", .step_name = "host-exception-jit-test", .step_desc = "Run host exception JIT frame crossing tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/host_exception_ref_test.zig", .step_name = "host-exception-ref-test", .step_desc = "Run host exception ref clause consumption tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/host_exception_store_deinit_test.zig", .step_name = "host-exception-store-deinit-test", .step_desc = "Run host exception message store teardown tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/proj238a_test.zig", .step_name = "proj238a-test", .step_desc = "Run Project 238a escape consumer tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/globals_jit_test.zig", .step_name = "globals-jit-test", .step_desc = "Run JIT globals helper tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/cve_replay_test.zig", .step_name = "cve-replay-test", .step_desc = "Run CVE Exploit Replay tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/bench_tracking.zig", .step_name = "bench-tracking-test", .step_desc = "Run Bench Tracking tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/gc_eh_fuzz.zig", .step_name = "gc-eh-fuzz-test", .step_desc = "Run GC/EH Fuzzing tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/ref_validator_regression_test.zig", .step_name = "ref-validator-test", .step_desc = "Run (ref $t) validator regression corpus tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/gc_stress_test.zig", .step_name = null, .step_desc = null, .install_bin = false, .in_test_step = true },
    .{ .file = "tests/revolutionary_features_test.zig", .step_name = "advanced-features-test", .step_desc = "Run Advanced Features tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/gdb_server_test.zig", .step_name = "gdb-server-test", .step_desc = "Run GDB RSP Hardware Debugger Server tests", .install_bin = false, .in_test_step = false },
    .{ .file = "tests/gdb_server_hw_test.zig", .step_name = "gdb-server-hw-test", .step_desc = "Run GDB hardware debug register and watchpoint tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/gdb_server_rsp_test.zig", .step_name = "gdb-server-rsp-test", .step_desc = "Run GDB RSP protocol and TCP session tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/gdb_server_jit_test.zig", .step_name = "gdb-server-jit-test", .step_desc = "Run GDB native JIT breakpoint and memory route tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/gdb_server_z1_test.zig", .step_name = "gdb-server-z1-test", .step_desc = "Run GDB Z1 hardware point sync and mid-packet stop tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/cdp_transport_test.zig", .step_name = "cdp-transport-test", .step_desc = "Run CDP transport analysis and sleep tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/loop_block_exit_test.zig", .step_name = "loop-block-exit-test", .step_desc = "Run loop block exit regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/exnref_type_identity_test.zig", .step_name = "exnref-identity-test", .step_desc = "Run exnref and contref type identity regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/ref_test_cast_target_test.zig", .step_name = "ref-test-cast-target-test", .step_desc = "Run ref.test and ref.cast target decoding regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/ref_test_cast_relation_test.zig", .step_name = "ref-test-cast-relation-test", .step_desc = "Run ref.test and ref.cast operand relation regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/ref_test_cast_runtime_test.zig", .step_name = "ref-test-cast-runtime-test", .step_desc = "Run ref.test and ref.cast interpreter runtime regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/ref_test_cast_jit_test.zig", .step_name = "ref-test-cast-jit-test", .step_desc = "Run ref.test and ref.cast optimizing JIT robustness regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/ref_test_cast_jit_target_test.zig", .step_name = "ref-test-cast-jit-target-test", .step_desc = "Run ref.test and ref.cast marked target regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/ref_test_cast_helper_test.zig", .step_name = "ref-test-cast-helper-test", .step_desc = "Run ref.test and ref.cast helper completeness regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/ref_test_cast_operand_class_test.zig", .step_name = "ref-test-cast-operand-class-test", .step_desc = "Run ref.test and ref.cast operand class regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/ref_test_cast_matrix_test.zig", .step_name = "ref-test-cast-matrix-test", .step_desc = "Run ref.test and ref.cast cross-engine matrix regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/br_on_cast_validation_test.zig", .step_name = "br-on-cast-validation-test", .step_desc = "Run br_on_cast and br_on_cast_fail validation regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/opcode_numbering_spec_test.zig", .step_name = "opcode-numbering-spec-test", .step_desc = "Run 0xFB spec numbering regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/simd_fd_numbering_test.zig", .step_name = "simd-fd-numbering-test", .step_desc = "Run FD 0x7E/0x6E numbering regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/stack_headroom_test.zig", .step_name = "stack-headroom-test", .step_desc = "Run POSIX native stack headroom regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/bounds_check_fallback_test.zig", .step_name = "bounds-check-fallback-test", .step_desc = "Run software memory fallback bounds-checker regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/endianness_regression_test.zig", .step_name = "endianness-regression-test", .step_desc = "Run linear memory, atomic, and ABI3 little-endian regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/atomic64_emulation_test.zig", .step_name = "atomic64-emulation-test", .step_desc = "Run portable 64-bit atomic wrapper and Wasm i64.atomic/wait64 tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/guest_tls_test.zig", .step_name = "guest-tls-test", .step_desc = "Run guest TLS tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/guest_tls_hardening_test.zig", .step_name = "guest-tls-hardening-test", .step_desc = "Run guest TLS hardening tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/guest_tls_recycling_test.zig", .step_name = "guest-tls-recycling-test", .step_desc = "Run guest TLS recycling tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/wasi_preopen_path_test.zig", .step_name = "wasi-preopen-path-test", .step_desc = "Run WASI preopen path resolution tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/guest_tls_jit_test.zig", .step_name = "guest-tls-jit-test", .step_desc = "Run guest TLS JIT tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/guest_tls_aot_test.zig", .step_name = "guest-tls-aot-test", .step_desc = "Run guest TLS AOT tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/invoke_underflow_test.zig", .step_name = "invoke-underflow-test", .step_desc = "Run concurrent invoke call stack depth regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/pgo_counters_switch_test.zig", .step_name = "pgo-counters-test", .step_desc = "Run PGO branch counter switch tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/coverage_registration_test.zig", .step_name = "coverage-registration-test", .step_desc = "Run JIT coverage registration tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/coverage_entry_test.zig", .step_name = "coverage-entry-test", .step_desc = "Run JIT coverage entry instrumentation tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/coverage_cross_arch_test.zig", .step_name = "coverage-cross-arch-test", .step_desc = "Run JIT coverage entry instrumentation tests for aarch64 and riscv64", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/aot_arm64_cross_arch_test.zig", .step_name = "aot-arm64-cross-arch-test", .step_desc = "Run AOT cross-architecture battery against the interpreter oracle", .install_bin = true, .in_test_step = true },
    .{ .file = "tests/aot_arm64_cross_arch_float_test.zig", .step_name = "aot-arm64-cross-arch-float-test", .step_desc = "Run AOT cross-architecture float and conversion battery against the interpreter oracle", .install_bin = true, .in_test_step = true },
    .{ .file = "tests/aot_cross_arch_packager_test.zig", .step_name = "aot-cross-arch-packager-test", .step_desc = "Run AOT cross-arch packager honesty and AArch64 ELF emission tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/aot_cmp_semantics_test.zig", .step_name = "aot-cmp-semantics-test", .step_desc = "Run AOT integer comparison semantics tests against the interpreter oracle", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/aot_abi_invoke_test.zig", .step_name = "aot-abi-invoke-test", .step_desc = "Run AOT naive-entry ABI marshalling tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/aot_multi_memory_containment_test.zig", .step_name = "aot-multi-memory-containment-test", .step_desc = "Run AOT multi-memory containment tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/aot_float_semantics_test.zig", .step_name = "aot-float-semantics-test", .step_desc = "Run AOT float semantics tests against the interpreter oracle", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/aot_bitcount_semantics_test.zig", .step_name = "aot-bitcount-semantics-test", .step_desc = "Run AOT bit-count semantics tests against the interpreter oracle", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/aot_conv_semantics_test.zig", .step_name = "aot-conv-semantics-test", .step_desc = "Run AOT conversion semantics tests against the interpreter oracle", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/invalid_module_regression_test.zig", .step_name = "invalid-module-regression-test", .step_desc = "Run invalid module regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/table_init_atomicity_test.zig", .step_name = "table-init-atomicity-test", .step_desc = "Run table.init atomicity, GC element typing, and const_expr ceiling tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/memarg_offset_range_test.zig", .step_name = "memarg-offset-range-test", .step_desc = "Run memarg offset range taxonomy tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/jit_copysign_arm64_test.zig", .step_name = "jit-copysign-arm64-test", .step_desc = "Run JIT ARM64 f32/f64 copysign tests", .install_bin = true, .in_test_step = true },
    .{ .file = "tests/host_c_call_aapcs64_test.zig", .step_name = "host-c-call-aapcs64-test", .step_desc = "Run plain C host route AAPCS64 marshalling tests", .install_bin = true, .in_test_step = true },
    .{ .file = "tests/wasi_preview2_test.zig", .step_name = "wasi-p2-unit-test", .step_desc = "Run WASI Preview 2 unit tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/async_wasi_test.zig", .step_name = "async-wasi-test", .step_desc = "Run Async WASI, Poll & Socket Isolation tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/wasi_net_test.zig", .step_name = "wasi-net-test", .step_desc = "Run WASI Networking & Loopback HTTP Server tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/benchmark.zig", .step_name = "benchmark-test", .step_desc = "Run Benchmark Harness IQM, Affinity & Warm-Up unit tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/oci_test.zig", .step_name = "oci-test", .step_desc = "Run OCI container lifecycle and bundle parsing tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/oci_kill_self_pid_test.zig", .step_name = "oci-kill-self-pid-test", .step_desc = "Run OCI kill self-pid guard tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/oci_daemon_loop_test.zig", .step_name = "oci-daemon-loop-test", .step_desc = "Run OCI daemon IPC ping and idle_timeout_ms tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/fuzz_runner_test.zig", .step_name = "fuzz-targets-test", .step_desc = "Run project fuzz targets suite", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/wasi_nn_gpu_test.zig", .step_name = "wasi-nn-gpu-test", .step_desc = "Run WASI-NN AI & WASI-WebGPU GPU acceleration tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/wasi03_component_test.zig", .step_name = "wasi03-component-test", .step_desc = "Run WASI 0.3 Component Model & WASI-Cloud unit tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/wasi03_wsa_recv_error_test.zig", .step_name = "wasi03-wsa-recv-error-test", .step_desc = "Run WASI 0.3 Windows recv error mapping tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/wasi03_wsa_send_error_test.zig", .step_name = "wasi03-wsa-send-error-test", .step_desc = "Run WASI 0.3 Windows send and datagram error mapping tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/wasi03_errno_socket_error_test.zig", .step_name = "wasi03-errno-socket-error-test", .step_desc = "Run WASI 0.3 POSIX socket and connect error mapping tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/polyglot_bindings_test.zig", .step_name = "polyglot-bindings-test", .step_desc = "Run polyglot bindings & cross-language FFI unit tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/observability_dwarf_test.zig", .step_name = "observability-dwarf-test", .step_desc = "Run DWARF 5, Linux perf & eBPF user_events observability unit tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/dwarf_test.zig", .step_name = "dwarf-test", .step_desc = "Run DWARF parser and line-program tests", .install_bin = false, .in_test_step = false },
    .{ .file = "tests/cow_serverless_test.zig", .step_name = "cow-serverless-test", .step_desc = "Run Copy-on-Write instant serverless micro-cloning unit tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/formal_smt_codegen_test.zig", .step_name = "formal-smt-codegen-test", .step_desc = "Run ISLE DSL lowering rules, Z3 SMT proofs & Spectre v2 / BHI tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/w3c_proposals_test.zig", .step_name = "w3c-proposals-test", .step_desc = "Run Memory64, Threads v2 & 2026 CPU extension tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/pgo_gpu_2026_test.zig", .step_name = "pgo-gpu-2026-test", .step_desc = "Run PGO JIT profiling & GPU PTX/SPIR-V lowering tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/tier2_5_loop_opt_test.zig", .step_name = "tier2-5-loop-opt-test", .step_desc = "Run Tier 2.5 Pure-Zig Standalone Loop Optimizer tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/honest_benchmark_harness_test.zig", .step_name = "honest-benchmark-test", .step_desc = "Run honest 5-arena differential benchmark suite", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/phase22_domain_mastery_test.zig", .step_name = "phase22-test", .step_desc = "Run Phase 22 Absolute Domain Mastery tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/phase23_arena_conquest_test.zig", .step_name = "phase23-test", .step_desc = "Run Phase 23 WASI Network Ring Pool & WIT Recursive JIT tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/jit_fma_avx512_test.zig", .step_name = "fma-avx512-test", .step_desc = "Run FMA3 & AVX-512 Vectorization tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/popcnt_vpopcntdq_width_test.zig", .step_name = "popcnt-vpopcntdq-test", .step_desc = "Run VPOPCNTDQ popcnt width regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/llvm_tier3_bench.zig", .step_name = "llvm-tier3-test", .step_desc = "Run LLVM Tier 3 JIT Engine tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/component_binary_test.zig", .step_name = "component-binary-test", .step_desc = "Run Component Binary tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/jit_native_exec_test.zig", .step_name = "jit-exec-test", .step_desc = "Run JIT Native Exec tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/jit_codegen_test.zig", .step_name = "jit-codegen-test", .step_desc = "Run JIT Codegen tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/w3c_spec_testsuite_test.zig", .step_name = null, .step_desc = null, .install_bin = false, .in_test_step = true },
    .{ .file = "tests/w3c_official_suite_runner.zig", .step_name = "test-w3c-spec", .step_desc = "Run official W3C WebAssembly specification test suite runner", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/arm64_production_hardening_test.zig", .step_name = "arm64-hardening-test", .step_desc = "Run ARM64 JIT Production Hardening tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/wasi_preview2_production_test.zig", .step_name = "wasi-p2-test", .step_desc = "Run WASI Preview 2 & Component Model Canonical ABI production tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/security_speculation_hardening_test.zig", .step_name = "security-speculation-test", .step_desc = "Run Security Speculation Hardening and Sandbox Memory tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/oci_containment_production_test.zig", .step_name = "oci-containment-test", .step_desc = "Run OCI Runtime Spec v1.1 & containerd Shim v2 tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/gc_concurrent_stress_test.zig", .step_name = "gc-stress-p24-test", .step_desc = "Run 128-Thread Concurrent GC Stress Test", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/live_migration_stress_test.zig", .step_name = "live-migration-p24-test", .step_desc = "Run Live Migration Integrity & Ed25519 Verification Test", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/aot_llvm_production_test.zig", .step_name = "aot-llvm-test", .step_desc = "Run AOT LLVM Context Lifecycle & W^X Test", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/atomic_contention_stress_test.zig", .step_name = "atomic-contention-test", .step_desc = "Run Atomic Contention & Shared Memory Wait/Notify Test", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/component_conformance.zig", .step_name = "component-conf-test", .step_desc = "Run Component Conformance tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/wit_interop_test.zig", .step_name = "wit-interop-test", .step_desc = "Run WIT Interop tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/component_cli_test.zig", .step_name = "component-cli-test", .step_desc = "Run Component Model CLI hosting tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/component_lto_cli_test.zig", .step_name = "component-lto-cli-test", .step_desc = "Run Component Model LTO CLI gesture tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/wit_parser_deep_nesting_test.zig", .step_name = "wit-parser-test", .step_desc = "Run WIT Recursive Descent Parser tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/canonical_abi_alignment_test.zig", .step_name = "canonical-abi-test", .step_desc = "Run Canonical ABI layout and trampoline tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/async_abi_conformance_test.zig", .step_name = "async-abi-test", .step_desc = "Run Component Model Async ABI tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/wasi_preview3_test.zig", .step_name = "wasi-p3-test", .step_desc = "Run WASI Preview 3 tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/hpack_test.zig", .step_name = "hpack-test", .step_desc = "Run RFC 7541 HPACK unit tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/qpack_test.zig", .step_name = "qpack-test", .step_desc = "Run RFC 9204 QPACK unit tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/codegen_peephole_test.zig", .step_name = "peephole-test", .step_desc = "Run Peephole Codegen tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/i8x16_shuffle_jit_test.zig", .step_name = "i8x16-shuffle-jit-test", .step_desc = "Run i8x16.shuffle JIT presence and value tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/x86_encoder_prefix_order_test.zig", .step_name = "x86-encoder-prefix-order-test", .step_desc = "Run x86-64 encoder legacy-prefix order tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/jit_bce_test.zig", .step_name = "bce-test", .step_desc = "Run Static Bounds Check Elimination tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/jit_multi_memory_bce_test.zig", .step_name = "multi-memory-bce-test", .step_desc = "Run multi-memory SSA and BCE regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/cluster_fuzz_harness.zig", .step_name = "cluster-fuzz-test", .step_desc = "Run Cluster Fuzz Harness tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/fuzz_regression_replay.zig", .step_name = "fuzz-replay-test", .step_desc = "Run Fuzz Regression Replay tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/deterministic_replay_test.zig", .step_name = "replay-test", .step_desc = "Run Deterministic Replay tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/formal_verification_z3_test.zig", .step_name = "formal-verification-test", .step_desc = "Run Formal Verification Z3 tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/avx512_sve_test.zig", .step_name = "avx512-sve-test", .step_desc = "Run AVX-512 & ARM64 SVE tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/relaxed_dot_jit_exec_test.zig", .step_name = "relaxed-dot-jit-exec-test", .step_desc = "Run relaxed dot product JIT execution tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/comprehensive_extra_test.zig", .step_name = "extra-test", .step_desc = "Run comprehensive extra tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/jit_dynamic_test.zig", .step_name = "jit-dynamic-test", .step_desc = "Run JIT Dynamic tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/jit_call_indirect_pic_test.zig", .step_name = "jit-call-indirect-pic-test", .step_desc = "Run JIT call_indirect, PIC, and call_ref tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/jit_tier2_opt_regression_test.zig", .step_name = "jit-tier2-opt-regression-test", .step_desc = "Run JIT Tier 2 optimization, PGO, FMA3, spraying, and card table regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/debug_nan_ir.zig", .step_name = "debug-nan-test", .step_desc = "Run Debug NaN Canonicalization tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/freestanding_minimal_test.zig", .step_name = "freestanding-test", .step_desc = "Run Freestanding Minimal Profile & PAL tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/ring0_types_test.zig", .step_name = "ring0-types-test", .step_desc = "Run strict Ring-0 types, signatures, errors, and 64-bit LEB128 tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/diff_fuzz.zig", .step_name = "test-diff-fuzz", .step_desc = "Run diff_fuzz unit tests against Wasmtime and V8", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/snapshot_test.zig", .step_name = "snapshot-test", .step_desc = "Run Snapshot and CoW tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/snapshot_delta_test.zig", .step_name = "snapshot-delta-test", .step_desc = "Run Snapshot Delta Producer tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/socket_migration_test.zig", .step_name = "socket-migration-test", .step_desc = "Run TCP_REPAIR socket migration tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/readme_example_test.zig", .step_name = "readme-example-test", .step_desc = "Run README section 4 example and snapshot serialization tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/migration_tip_test.zig", .step_name = "migration-tip-test", .step_desc = "Run migration tip tests (single record format, mandatory key, CLI driver machinery)", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/socket_descriptor_test.zig", .step_name = "socket-descriptor-test", .step_desc = "Run WASI live-socket descriptor producer tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/epoch_test.zig", .step_name = "epoch-test", .step_desc = "Run Epoch Interruption tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/bg_jit_test.zig", .step_name = "bg-jit-test", .step_desc = "Run Background JIT Compilation tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/tier3_bridge_uaf_test.zig", .step_name = "tier3-bridge-uaf-test", .step_desc = "Run Tier-3 bridge VmContext memory ownership tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/webgpu_test.zig", .step_name = "webgpu-test", .step_desc = "Run WASI-WebGPU Zero-Copy Bridge tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/dx12_fence_identity_test.zig", .step_name = "dx12-fence-identity-test", .step_desc = "Run DX12 fence wait error propagation and DXGI adapter identity tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/phase30_test.zig", .step_name = "exec-concurrency-test", .step_desc = "Run tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/tlab_lockfree_stress_test.zig", .step_name = "tlab-test", .step_desc = "Run TLAB Lock-Free Stress tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/lockfree_concurrency_test.zig", .step_name = "lockfree-test", .step_desc = "Run Lock-Free Concurrency & Futex tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/riscv64_test.zig", .step_name = "riscv64-test", .step_desc = "Run RISC-V 64-bit Codegen & RVV 1.0 tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/riscv64_jit_exec_test.zig", .step_name = "riscv64-jit-exec-test", .step_desc = "Run RISC-V 64-bit Native JIT End-to-End Execution tests", .install_bin = false, .in_test_step = false },
    .{ .file = "tests/riscv64_simd_jit_exec_test.zig", .step_name = "riscv64-simd-jit-exec-test", .step_desc = "Run RISC-V 64-bit SIMD JIT Execution tests", .install_bin = false, .in_test_step = false },
    .{ .file = "tests/aarch64_simd_jit_exec_test.zig", .step_name = "aarch64-simd-jit-exec-test", .step_desc = "Run AArch64 SIMD JIT Execution tests", .install_bin = false, .in_test_step = false },
    .{ .file = "tests/loongarch64_jit_exec_test.zig", .step_name = "loongarch64-jit-exec-test", .step_desc = "Run LoongArch 64-bit Native JIT End-to-End Execution tests", .install_bin = false, .in_test_step = false },
    .{ .file = "tests/loongarch64_tls_jit_exec_test.zig", .step_name = "loongarch64-tls-jit-exec-test", .step_desc = "Run LoongArch 64-bit TLS JIT Execution tests", .install_bin = false, .in_test_step = false },
    .{ .file = "tests/loongarch64_simd_jit_exec_test.zig", .step_name = "loongarch64-simd-jit-exec-test", .step_desc = "Run LoongArch 64-bit SIMD JIT Execution tests", .install_bin = false, .in_test_step = false },
    .{ .file = "tests/loongarch64_traps_jit_exec_test.zig", .step_name = "loongarch64-traps-jit-exec-test", .step_desc = "Run LoongArch 64-bit Hardware Trap JIT Execution tests", .install_bin = false, .in_test_step = false },
    .{ .file = "tests/gc_fase33_regression_test.zig", .step_name = "gc-arch-test", .step_desc = "Run GC Phase 3.3 cross-architecture statepoint regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/call_ref_pic_arch_test.zig", .step_name = "call-ref-pic-arch-test", .step_desc = "Run call_ref PIC cross-architecture tests (346a/346c port)", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/spill_sysv_test.zig", .step_name = "spill-sysv-test", .step_desc = "Run x86_64 baseline spill tests (bisection, C-PARAM, three occurrences, GC stress)", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/loongarch64_test.zig", .step_name = "loongarch64-test", .step_desc = "Run LoongArch64 LA64 + LSX SIMD tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/gpu_offload_test.zig", .step_name = "gpu-offload-test", .step_desc = "Run GPU Offloading & SPIR-V Shader Generator tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/gpu_stress_test.zig", .step_name = "gpu-stress-test", .step_desc = "Run Heavy Hardware GPU Stress Torture Test on physical GPU", .install_bin = false, .in_test_step = false },
    .{ .file = "tests/gpu_burn_test.zig", .step_name = "gpu-burn-test", .step_desc = "Run 90s sustained GPU burn on physical Vulkan device", .install_bin = false, .in_test_step = false },
    .{ .file = "tests/fuzz_campaign_test.zig", .step_name = "fuzz-campaign", .step_desc = "Run parallel mutation fuzz campaign (ZYGOS_FUZZ_ITERS, ZYGOS_FUZZ_THREADS)", .install_bin = false, .in_test_step = false },
    .{ .file = "tests/ebpf_offload_test.zig", .step_name = "ebpf-offload-test", .step_desc = "Run eBPF Kernel Offloading & AF_XDP Network tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/formal_lean4_test.zig", .step_name = "formal-lean4-test", .step_desc = "Run Lean 4 & Coq Formal Equivalence Proof tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/formal_lean4_adapter_test.zig", .step_name = "formal-lean4-adapter-test", .step_desc = "Run formal Lean 4 CFG adapter tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/formal_lean4_generator_test.zig", .step_name = "formal-lean4-generator-test", .step_desc = "Run formal Lean 4 graph-fed theorem generator tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/formal_export_wiring_test.zig", .step_name = "formal-export-wiring-test", .step_desc = "Run formal Lean 4 production export wiring tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/live_migration_test.zig", .step_name = "live-migration-test", .step_desc = "Run Live Process Migration & Instant State Restoration tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/enclave_security_test.zig", .step_name = "enclave-security-test", .step_desc = "Run Hardware Enclave Isolation & Remote Attestation tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/hyperscale_engine_v2_test.zig", .step_name = "hyperscale-v2-test", .step_desc = "Run Production Release tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/wasi_stream_bench.zig", .step_name = "wasi-stream-bench", .step_desc = "Run WASI Stream Throughput Benchmark tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/wasi_nn_matrix_test.zig", .step_name = "wasi-nn-matrix-test", .step_desc = "Run WASI-NN AI/ML Inference Acceleration tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/post_quantum_crypto_test.zig", .step_name = "post-quantum-crypto-test", .step_desc = "Run Post-Quantum Cryptography & Hardware Crypto tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/crypto_fips_kat_test.zig", .step_name = "crypto-fips-kat-test", .step_desc = "Run FIPS 203/204 KAT and Live Migration Crypto tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/enclave_hardware_test.zig", .step_name = "enclave-hardware-test", .step_desc = "Run Intel SGX / AMD SEV Enclave Hardware tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/parser_oop_crash_resilience_test.zig", .step_name = "parser-oop-crash-test", .step_desc = "Run Parser OOP Sandbox Crash Resilience tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/parser_sandbox_wait_test.zig", .step_name = "parser-sandbox-wait-test", .step_desc = "Run parser sandbox Windows thread wait and context release guard tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/parser_sandbox_waitpid_test.zig", .step_name = "parser-sandbox-waitpid-test", .step_desc = "Run parser sandbox POSIX waitpid EINTR retry and failure propagation tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/spectre_mitigation_test.zig", .step_name = "spectre-mitigation-test", .step_desc = "Run Spectre v1/v2 mitigation and retpoline tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/webgpu_wgsl_compiler_test.zig", .step_name = "webgpu-wgsl-compiler-test", .step_desc = "Run WGSL compiler and SPIR-V 1.5 compute tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/wasi_nn_inference_test.zig", .step_name = "wasi-nn-inference-test", .step_desc = "Run WASI-NN Multidimensional Inference, GEMM, Conv2D, and AMX tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/wasi_nn_amx_guard_test.zig", .step_name = "wasi-nn-amx-guard-test", .step_desc = "Run WASI-NN AMX capability guard tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/wasi_nn_partition_test.zig", .step_name = "wasi-nn-partition-test", .step_desc = "Run WASI-NN row-partitioned kernel tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/wasi_nn_partition_wiring_test.zig", .step_name = "wasi-nn-partition-wiring-test", .step_desc = "Run WASI-NN partitioned kernel engine wiring tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/wasi_http_real_network_test.zig", .step_name = "wasi-http-real-network-test", .step_desc = "Run WASI-HTTP real network, streaming, io_uring, and socket tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/jit_inliner_ssa_test.zig", .step_name = "jit-inliner-ssa-test", .step_desc = "Run JIT SSA Inliner & Loop Expansion tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/wasmfx_stack_switching_test.zig", .step_name = "wasmfx-stack-switching-test", .step_desc = "Run WasmFX Quantum Continuation & Stack Switching tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/lean4_proof_assistant_test.zig", .step_name = "lean4-proof-assistant-test", .step_desc = "Run Lean 4 Formal Verification & Proof Assistant tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/v3_omnipresent_release_test.zig", .step_name = "v3-omnipresent-release-test", .step_desc = "Run Omnipresent Release tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/bindgen_escaping_test.zig", .step_name = "bindgen-escaping-test", .step_desc = "Run bindgen output escaping and benign identity tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/bindgen_name_collision_test.zig", .step_name = "bindgen-collision-test", .step_desc = "Run bindgen template and duplicate name collision tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/real_world_enterprise_workloads_test.zig", .step_name = "real-world-workloads-test", .step_desc = "Run Enterprise Real-World Workload Test Suite", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/sandbox_zero_day_audit_test.zig", .step_name = "sandbox-zero-day-audit-test", .step_desc = "Run Confidential Computing Sandbox Audit & Zero-Day Escape Test Suite", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/enterprise_sdk_bindings_test.zig", .step_name = "enterprise-sdk-test", .step_desc = "Run Enterprise SDK & Multilanguage FFI Contract Validation Test Suite", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/hardware_traps_test.zig", .step_name = "hardware-traps-test", .step_desc = "Run 8GB Virtual Guard Pages and Hardware OOB Trap Catch tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/hugepages_test.zig", .step_name = "hugepages-test", .step_desc = "Run HugePage alignment, fallback ladder, and block bitmask tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/altstack_hard_case_test.zig", .step_name = "altstack-hard-case-test", .step_desc = "Run alternate signal stack hard case tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/safepoint_dos_test.zig", .step_name = "safepoint-dos-test", .step_desc = "Run JIT Tier 2 Safepoint & Anti-DoS Preemption tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/wasi_preview3_real_http_test.zig", .step_name = "wasi-p3-real-http-test", .step_desc = "Run WASI 0.3 Preview 3 Async Streams, HTTP/2 Multiplexing, and QUIC/HTTP/3 tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/tenant_quota_rollback_test.zig", .step_name = "tenant-quota-rollback-test", .step_desc = "Run Tenant Quota Rollback Exactly-Once tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/tenant_quota_isolation_test.zig", .step_name = "tenant-quota-test", .step_desc = "Run Granular Tenant Quota & Process Isolation (cgroups v2 / Job Objects) tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/unikernel_test.zig", .step_name = "unikernel-test", .step_desc = "Run Bare-Metal Unikernel Ring 0, UEFI Bootloader & VirtIO-Net tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/zkwasm_stark_test.zig", .step_name = "zkwasm-test", .step_desc = "Run zkWASM Goldilocks STARK & FRI Zero-Knowledge Proof tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/zkwasm_scaling_test.zig", .step_name = "zkwasm-scaling-test", .step_desc = "Run zkWASM STARK proof-size scaling tests in an optimized build", .install_bin = false, .in_test_step = true, .optimize_override = .ReleaseSafe },
    .{ .file = "tests/zkwasm_soundness_test.zig", .step_name = "zkwasm-soundness-test", .step_desc = "Run zkWASM adversarial soundness regression tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/neuro_jit_test.zig", .step_name = "neuro-jit-test", .step_desc = "Run Neuro-Symbolic JIT (GNN INT8, E-Graph, Ext-TSP, DB Workload) tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/tail_call_test.zig", .step_name = "tail-call-test", .step_desc = "Run Wasm tail-call (return_call / return_call_indirect) tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/stack_switching_fx_test.zig", .step_name = "stack-switching-fx-test", .step_desc = "Run WasmFX stack-switching continuation tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/intensive_fuzz_runner.zig", .step_name = "intensive-fuzz-runner-test", .step_desc = "Run Intensive Speculative Parser & Interpreter Fuzz Runner tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/decoder_test.zig", .step_name = "decoder-test", .step_desc = "Run SIMD LEB128, UTF-8 & Module Decoder tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/decoder_error_ownership_test.zig", .step_name = "decoder-ownership-test", .step_desc = "Run decoder error-path ownership and OOM tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/limits_hardening_test.zig", .step_name = "limits-hardening-test", .step_desc = "Run memory and table limits coherence and hardening tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/cold_startup_bench.zig", .step_name = "cold-startup-test", .step_desc = "Run >10MB Cold Startup Decode & Parallel Validation tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/compactor.zig", .step_name = "compactor-rss-test", .step_desc = "Run Compactor Long-Duration RSS Memory Stability Test Suite", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/oom_teardown_test.zig", .step_name = "oom-teardown-test", .step_desc = "Run OOM instantiation teardown sweep tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/host_ceiling_test.zig", .step_name = "host-ceiling-test", .step_desc = "Run host memory ceiling tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/oom_fuzz.zig", .step_name = "oom-fuzz-test", .step_desc = "Run OOM allocation failure fuzz tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/parse_thread_stack_test.zig", .step_name = "parse-thread-stack-test", .step_desc = "Run parallel decode stack cap tests", .install_bin = false, .in_test_step = true },
    .{ .file = "tests/x86_atomic_fence_codegen_test.zig", .step_name = "x86-atomic-fence-codegen-test", .step_desc = "Run x86_64 atomic.fence MFENCE codegen byte tests", .install_bin = false, .in_test_step = true },
};

pub fn registerTests(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    strip_tests: bool,
    build_options: *std.Build.Step.Options,
    zygos_module: *std.Build.Module,
    test_step: *std.Build.Step,
    compile_only_step: *std.Build.Step,
    test_filters: []const []const u8,
) void {
    const hw_bins_step = b.step("hw-bins", "Install hardware/multi-ISA test binaries to zig-out/hw_bins");

    for (test_suite_entries) |entry| {
        const test_exe = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(entry.file),
                .target = target,
                .optimize = entry.optimize_override orelse optimize,
                .strip = if (strip_tests) true else null,
            }),
            .filters = test_filters,
        });
        test_exe.root_module.addOptions("build_options", build_options);
        test_exe.root_module.addImport("zygos", zygos_module);
        test_exe.root_module.link_libc = true;

        if (entry.install_bin) {
            // Every test artifact is named "test", so without a distinct
            // destination file name all installed test binaries would land
            // on the same path (zig-out/test_bin/test) and whichever install
            // finished last would be the file left there. Name each one
            // after its root source file, as hw_bins does below.
            const base = std.fs.path.basename(entry.file);
            compile_only_step.dependOn(&b.addInstallArtifact(test_exe, .{
                .dest_dir = .{ .override = .{ .custom = "test_bin" } },
                .dest_sub_path = base[0 .. base.len - ".zig".len],
            }).step);
        }

        if (entry.step_name) |sn| {
            const arch = target.result.cpu.arch;
            const is_hw_bin = switch (arch) {
                .riscv64 => std.mem.eql(u8, sn, "riscv64-test") or
                    std.mem.eql(u8, sn, "riscv64-jit-exec-test") or
                    std.mem.eql(u8, sn, "gc-arch-test") or
                    std.mem.eql(u8, sn, "call-ref-pic-arch-test"),
                .aarch64 => std.mem.eql(u8, sn, "aarch64-simd-jit-exec-test") or
                    std.mem.eql(u8, sn, "arm64-hardening-test") or
                    std.mem.eql(u8, sn, "jit-codegen-test") or
                    std.mem.eql(u8, sn, "jit-exec-test") or
                    std.mem.eql(u8, sn, "gdb-server-test") or
                    std.mem.eql(u8, sn, "gc-arch-test") or
                    std.mem.eql(u8, sn, "call-ref-pic-arch-test"),
                .x86_64 => std.mem.eql(u8, sn, "avx512-sve-test") or
                    std.mem.eql(u8, sn, "fma-avx512-test"),
                .loongarch64 => std.mem.eql(u8, sn, "loongarch64-test") or
                    std.mem.eql(u8, sn, "loongarch64-jit-exec-test") or
                    std.mem.eql(u8, sn, "loongarch64-tls-jit-exec-test") or
                    std.mem.eql(u8, sn, "loongarch64-simd-jit-exec-test") or
                    std.mem.eql(u8, sn, "loongarch64-traps-jit-exec-test"),
                else => false,
            };
            if (is_hw_bin) {
                hw_bins_step.dependOn(&b.addInstallArtifact(test_exe, .{
                    .dest_dir = .{ .override = .{ .custom = "hw_bins" } },
                    .dest_sub_path = sn,
                }).step);
            }
        }

        if (std.mem.eql(u8, entry.file, "tests/riscv64_jit_exec_test.zig")) {
            const build_rv_jit_step = b.step("riscv64-jit-exec-bin", "Build RISC-V 64 live JIT execution test binary");
            build_rv_jit_step.dependOn(&b.addInstallArtifact(test_exe, .{}).step);
        }

        if (std.mem.eql(u8, entry.file, "tests/aarch64_simd_jit_exec_test.zig")) {
            const build_a64_simd_step = b.step("aarch64-simd-jit-exec-bin", "Build AArch64 SIMD JIT execution test binary");
            build_a64_simd_step.dependOn(&b.addInstallArtifact(test_exe, .{}).step);
        }

        if (std.mem.eql(u8, entry.file, "tests/riscv64_simd_jit_exec_test.zig")) {
            const build_rv_simd_step = b.step("riscv64-simd-jit-exec-bin", "Build RISC-V 64 SIMD JIT execution test binary");
            build_rv_simd_step.dependOn(&b.addInstallArtifact(test_exe, .{}).step);
        }

        if (std.mem.eql(u8, entry.file, "tests/loongarch64_jit_exec_test.zig")) {
            const build_la_jit_step = b.step("loongarch64-jit-exec-bin", "Build LoongArch 64 live JIT execution test binary");
            build_la_jit_step.dependOn(&b.addInstallArtifact(test_exe, .{}).step);
        }

        if (std.mem.eql(u8, entry.file, "tests/loongarch64_tls_jit_exec_test.zig")) {
            const build_la_tls_step = b.step("loongarch64-tls-jit-exec-bin", "Build LoongArch 64 TLS JIT execution test binary");
            build_la_tls_step.dependOn(&b.addInstallArtifact(test_exe, .{}).step);
        }

        if (std.mem.eql(u8, entry.file, "tests/loongarch64_simd_jit_exec_test.zig")) {
            const build_la_simd_step = b.step("loongarch64-simd-jit-exec-bin", "Build LoongArch 64 SIMD JIT execution test binary");
            build_la_simd_step.dependOn(&b.addInstallArtifact(test_exe, .{}).step);
        }

        if (std.mem.eql(u8, entry.file, "tests/loongarch64_traps_jit_exec_test.zig")) {
            const build_la_traps_step = b.step("loongarch64-traps-jit-exec-bin", "Build LoongArch 64 hardware trap JIT execution test binary");
            build_la_traps_step.dependOn(&b.addInstallArtifact(test_exe, .{}).step);
        }

        const run_test = b.addRunArtifact(test_exe);
        if (entry.in_test_step) {
            test_step.dependOn(&run_test.step);
        }

        if (entry.step_name) |step_name| {
            const step = b.step(step_name, entry.step_desc orelse "Run test suite");
            step.dependOn(&run_test.step);
        }
    }

    const lib_unit_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zygos.zig"),
            .target = target,
            .optimize = optimize,
            .strip = if (strip_tests) true else null,
        }),
        .filters = test_filters,
    });
    lib_unit_tests.root_module.addOptions("build_options", build_options);
    lib_unit_tests.root_module.link_libc = true;
    if (target.result.cpu.arch == .x86_64) {
        lib_unit_tests.root_module.addAssemblyFile(b.path("src/vm/traps_x86_64.S"));
    }
    if (target.result.cpu.arch == .aarch64) {
        lib_unit_tests.root_module.addAssemblyFile(b.path("src/vm/traps_aarch64.S"));
    }
    if (target.result.os.tag == .windows) {
        lib_unit_tests.root_module.linkSystemLibrary("ws2_32", .{});
    }
    const run_lib_unit_tests = b.addRunArtifact(lib_unit_tests);
    test_step.dependOn(&run_lib_unit_tests.step);
    const lib_unit_tests_step = b.step("lib-unit-tests", "Run all inline library unit tests in src/");
    lib_unit_tests_step.dependOn(&run_lib_unit_tests.step);
}

/// CLI-level regression for the exception-handling scan panic: runs the
/// EH probe corpus through the real CLI binary and pins the exit codes.
/// The library corpus cannot see CLI-only code paths (the run hook in
/// main.zig scans every function body after instantiation), which is
/// how a valid module with try/try_table panicked the CLI while the
/// library executed it fine. Valid probes must exit 0 in both modes;
/// the negative probe must keep being rejected with exit 1, no panic.
pub fn registerCliTryProbes(
    b: *std.Build,
    cli_exe: *std.Build.Step.Compile,
    test_step: *std.Build.Step,
) void {
    const valid_probes = [_][]const u8{
        "tests/ref_validator_probes/p27_try_catch_result.wasm",
        "tests/cli_try_probes/t1_try_i32.wasm",
        "tests/cli_try_probes/t2_try_absref.wasm",
        "tests/cli_try_probes/t4_try_void.wasm",
        "tests/cli_try_probes/t5_try_dead.wasm",
        "tests/cli_try_probes/t6_try_other_func.wasm",
        "tests/cli_try_probes/t7_try_nested_block.wasm",
        "tests/cli_try_probes/t8_try_table.wasm",
        "tests/cli_try_probes/t9_try_catch_tag_throw.wasm",
        "tests/cli_try_probes/c1_control_flow.wasm",
    };
    const cli_try_step = b.step("cli-try-test", "Run exception-handling probes through the CLI binary");
    for (valid_probes) |probe| {
        for ([_]?[]const u8{ null, "--disable-jit" }) |mode_flag| {
            const run = b.addRunArtifact(cli_exe);
            run.addArg("run");
            if (mode_flag) |flag| run.addArg(flag);
            run.addFileArg(b.path(probe));
            run.expectExitCode(0);
            cli_try_step.dependOn(&run.step);
            test_step.dependOn(&run.step);
        }
    }
    for ([_]?[]const u8{ null, "--disable-jit" }) |mode_flag| {
        const run = b.addRunArtifact(cli_exe);
        run.addArg("run");
        if (mode_flag) |flag| run.addArg(flag);
        run.addFileArg(b.path("tests/ref_validator_probes/n1_null_into_nonnull.wasm"));
        run.expectExitCode(1);
        cli_try_step.dependOn(&run.step);
        test_step.dependOn(&run.step);
    }
    // The same matrix with --simd-offload: the inspection flag (off by
    // default) must not change exit behavior -- valid probes still exit 0
    // with the inspection enabled, and the invalid probe is still
    // rejected with exit 1.
    for (valid_probes) |probe| {
        for ([_]?[]const u8{ null, "--disable-jit" }) |mode_flag| {
            const run = b.addRunArtifact(cli_exe);
            run.addArg("run");
            run.addArg("--simd-offload");
            if (mode_flag) |flag| run.addArg(flag);
            run.addFileArg(b.path(probe));
            run.expectExitCode(0);
            cli_try_step.dependOn(&run.step);
            test_step.dependOn(&run.step);
        }
    }
    for ([_]?[]const u8{ null, "--disable-jit" }) |mode_flag| {
        const run = b.addRunArtifact(cli_exe);
        run.addArg("run");
        run.addArg("--simd-offload");
        if (mode_flag) |flag| run.addArg(flag);
        run.addFileArg(b.path("tests/ref_validator_probes/n1_null_into_nonnull.wasm"));
        run.expectExitCode(1);
        cli_try_step.dependOn(&run.step);
        test_step.dependOn(&run.step);
    }
}

/// CLI-level host memory ceiling probes: the probe module owns a
/// 1 MiB memory, so it runs with no ceiling and under a generous
/// one, and a 64 KiB ceiling must reject it at instantiation with
/// exit 1, on the JIT and interpreter paths alike. The library
/// tests cannot see the CLI flag wiring, so the ceiling is pinned
/// here at the binary surface.
pub fn registerCliCeilingProbes(
    b: *std.Build,
    cli_exe: *std.Build.Step.Compile,
    test_step: *std.Build.Step,
) void {
    const probe = "tests/cli_ceiling_probes/mem16.wasm";
    const ceiling_step = b.step("cli-ceiling-test", "Run host memory ceiling probes through the CLI binary");
    const ok_cases = [_][]const []const u8{
        &.{},
        &.{"--disable-jit"},
        &.{ "--memory-limit", "4194304" },
    };
    for (ok_cases) |flags| {
        const run = b.addRunArtifact(cli_exe);
        run.addArg("run");
        for (flags) |flag| run.addArg(flag);
        run.addFileArg(b.path(probe));
        run.expectExitCode(0);
        ceiling_step.dependOn(&run.step);
        test_step.dependOn(&run.step);
    }
    const capped_cases = [_][]const []const u8{
        &.{ "--memory-limit", "65536" },
        &.{ "--memory-limit", "65536", "--disable-jit" },
    };
    for (capped_cases) |flags| {
        const run = b.addRunArtifact(cli_exe);
        run.addArg("run");
        for (flags) |flag| run.addArg(flag);
        run.addFileArg(b.path(probe));
        run.expectExitCode(1);
        ceiling_step.dependOn(&run.step);
        test_step.dependOn(&run.step);
    }
}
