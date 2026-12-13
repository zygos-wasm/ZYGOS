# ZYGOS V3.0 Architecture Reference

This manual consolidates the ZYGOS V3.0 execution, memory, formal verification, WASI asynchronous I/O, and security architecture as implemented in the repository, together with empirically verified testbench hardware boundaries.

---

## 1. Multi-Tier Execution, Fast JIT-to-JIT Dispatch & WasmFX Stack Switching

### 1.1 Tiered Execution & W^X Protection with Dynamic Interpreter Fallback
- **Tier 0 (Interpreter)**: Direct-threaded or switch-loop bytecode dispatch (`build.zig` `dispatch_strategy`).
- **Tier 1 / Tier 2 (Baseline & Optimizing SSA JIT)**: Lazy on-demand compilation (`src/jit/lazy_jit.zig`) and background/OSR promotion (`src/jit/osr.zig`, `src/jit/dispatcher/call_bridge.zig`, `src/jit/dispatcher/trampoline.zig`).
  - `compileModuleJitLazy` initializes atomic `jit_code_ptrs[func_idx]` slots pointing to compact native per-function trampoline stubs (`emitLazyTrampolineStub`). Once compiled into `JitSlabAllocator`, `jit_code_ptrs[func_idx]` is updated atomically (`.release`) so subsequent direct/JIT-to-JIT calls tail-jump directly to native machine code without touching the slow path.
  - Direct local calls are patched via `CallPatch` (`call_bridge.zig`), small pure/leaf callees are inlined by `JitInliner` (`src/jit/inliner.zig`), and typed indirect calls (`call_ref`) use `call_ref_opt.zig` trampolines.
- **Tier 3 (LLVM AOT / O3 JIT)**: Native shared-library and object generation (`src/aot/llvm_tier3.zig`, `src/aot/llvm_codegen.zig`) using the `VmContext` C-ABI (`src/aot.zig`) and Ed25519-signed `.zaot` envelopes (`src/aot/compilation_cache.zig`).
- **Dynamic W^X Interpreter Fallback (`src/jit/mem_manager.zig`, `src/aot/memory.zig`)**:
  - `JitMemory.protectAndFlush()` (via `protectAndFlushWith`) and `JitSlabAllocator.publishCode()` catch OS RX transition denials (`error.AccessDenied` / `error.PermissionDenied` from `VirtualProtect` / `mprotect`), mark `interpreter_fallback = true`, and avoid executing non-RX pages or leaking memory.
  - `ExecutableMemory.makeExecutable()` (via `makeExecutableWith`) similarly sets `interpreter_fallback = true` on `AccessDenied`/`PermissionDenied` (including `ERROR_ACCESS_DENIED` / `ERROR_DYNAMIC_CODE_BLOCKED` on Windows and `EACCES`/`EPERM` on POSIX) and returns the error cleanly so callers release memory via `errdefer deinit()` and fall back to the interpreter.

### 1.2 WasmFX Continuation & Stack Switching (`src/jit/stack_switching_fx.zig`, `src/wasmfx/fibers.zig`)
- **`CpuFiberRegisters`**: `extern struct` with compile-time `@offsetOf` verification covering `rsp`, `rip`, callee-saved GP registers (`rbx`, `rbp`, `r12`–`r15`, plus `rdi`, `rsi` for Windows x64), `fp_regs` (`XMM6..XMM15` on Win64 / `d8..d15` on ARM64), `mxcsr`, `fpcr`/`fpsr`, and Windows TEB stack bounds (`teb_stack_base`, `teb_stack_limit`, `teb_dealloc_stack`).
- **`ContinuationArenaAllocator` & `WasmFxStackEngine`**: Pre-allocates 16-byte-aligned continuation stacks (`ContinuationStack`) and performs native callee-saved context switching (`switchFiberContext`) across Windows x64, System V AMD64, and ARM64 AAPCS.
- **`WasmFxFiberScheduler`**: Cooperative fiber scheduler managing `WasmFxFiberTask` states (`ready`, `running`, `suspended_on_io`, `completed`, `cancelled`), `suspendOnResource`, and `notifyResourceReady` for WASI 0.3 / Preview 3 async streams and futures.

---

## 2. WasmGC & Copy-on-Write `LazyPageArena`

### 2.1 Concurrent Tri-Color WasmGC (`src/gc.zig`, `src/gc/concurrent_gc.zig`)
- **`GcHeap` (`src/gc.zig`)**: Segmented object table with `CompressedGcPtr` (`src/gc/compressed_ptr.zig`), `CardTable` (`src/gc/card_table.zig`) for generational remembered-set tracking, per-thread `TlabAllocator` (`src/gc/tlab_allocator.zig`), `WeakRefRegistry`, `CrossBoundaryCycleCollector`, and `StwSynchronizer`.
- **`TriColorCollector` (`src/gc/concurrent_gc.zig`)**: Implements concurrent tri-color (`white`, `grey`, `black`) mark-sweep collection protected by a Steele-Dijkstra write barrier (`writeBarrier`: when a `black` object acquires a reference to a `white` target, the target is shaded `grey` and pushed onto `grey_stack` to preserve the strong tri-color invariant).

### 2.2 Copy-on-Write Serverless Snapshots & `LazyPageArena` (`src/vm/snapshot.zig`, `src/vm/virtual_mem_cow.zig`)
- **`CowMemoryManager` (`src/vm/virtual_mem_cow.zig`)**: Backs instant VM snapshots via OS virtual memory copy-on-write (`PAGE_WRITECOPY` on Windows, `MAP_PRIVATE` on POSIX), isolating tenant mutations from the immutable base snapshot and allowing `resetToSnapshot()` without full memory reallocation.
- **`LazyPageArena` & `InstancePool` (`src/vm/snapshot.zig`)**: Reserves sparse virtual chunks (`VirtualAlloc(MEM_RESERVE)` on Windows, `mmap(..., MAP_NORESERVE)` on POSIX) and commits/assigns OS pages on demand per dirty slot (`lazy_slot_pages`). This enables high-density slot scaling (validated up to 100,000 concurrent CoW-backed slots in `tests/hyperscale_engine_v2_test.zig`) with O(dirty-pages) memory footprint and instant slot recycling.

---

## 3. Neuro-Symbolic JIT (`src/jit/neuro_jit.zig`)

- **`NeuroSymbolicJit`**: Orchestrates machine-learning-guided and formally bounded IR/CFG passes inside `optimizeCfg`:
  1. **CFG Feature Extraction (`DataflowCfgGraph`)**: Builds per-block structural and PGO edge-weight embeddings (`NODE_DIM`, `EMBEDDING_DIM = 64`).
  2. **Quantized INT8 GNN Policy (`QuantizedGnnPolicy`)**: Computes node embeddings and edge taken probabilities (`predictEdgeProbabilities`) using quantized INT8 arithmetic for low-latency inference (`inference_latency_ns`).
  3. **MLGO-Guided Inlining & Loop Optimization**: Guides `JitInliner` (`runGuidedInlining`), `LoopUnrollEngine`, and `Tier25LoopOptimizer`.
  4. **Symbolic E-Graph Rewriting (`SymbolicEGraph`)**: Applies algebraic/peephole equality saturation rewrites with optional Z3 verification (`verify_egraph_z3`) and rollback tracking (`egraph_rollbacks`).
  5. **Ext-TSP Code Layout (`ExtTspLayoutEngine`)**: Reorders hot basic blocks to minimize taken branches and instruction-cache line footprints (`hot_cache_lines_after`, `cold_blocks_isolated`).

---

## 4. Formal Verification: Z3 SMT & Lean 4 Pipelines

- **Z3 SMT Lowering Verifier (`src/jit/formal_verifier_z3_lowering.zig`, `formal_verifier_z3.zig`)**: Translates WebAssembly IR and lowered native sequences (x86_64, ARM64, RISC-V 64) into SMT-LIB2 bitvector assertions and dispatches to Z3 (`solveSmt`) to prove semantic equivalence and absence of undefined lowering behavior.
- **Lean 4 Proof Assistant Export (`src/jit/formal_lean4.zig`)**: `Lean4Exporter` lowers SSA graphs (`SSAOp`, `SSABlock`, `Lean4Expr`) into `ZygosFormalVerification` Lean 4 definitions and equivalence proof obligations, optionally invoking the external Lean 4 toolchain when present.

---

## 5. WASI Preview 2 & Preview 3 Lock-Free Async I/O

- **WASI Preview 2 (`src/wasi/preview2.zig`, `src/wasi/preview2/types.zig`)**:
  - `ResourceTable`: Thread-safe handle table with generational validation, borrowing (`borrow` / `releaseBorrow`), reference counting, and deterministic destructor invocation (`DestructorFn`).
  - `AsyncChannel`: Lock-free ring/notification channel bridging guest pollables (`PollableResource`) with host sockets, clocks, WASI-NN, and WASI-WebGPU async tasks.
- **WASI 0.3 / Preview 3 (`src/wasi/preview3.zig`)**:
  - `WasiPreview3Engine`: Integrates `ComponentResourceTable`, `ZeroCopyStreamMultiplexer`, `DeterministicEventLoop`, and `WasmFxFiberScheduler` to execute `stream.write`, `stream.read`, and `future.await` (`future_await_into` / `future_await_dup`) with cooperative fiber suspension on pending resources (`suspendOnResource` / `notifyResourceReady`).

---

## 6. Observability, Differential Fuzzing & Real LCOV Coverage

- **`HyperscaleEngineV2` (`src/hyperscale_engine.zig`)**:
  - `DifferentialFuzzEngineV2.runCampaign(iterations)` executes the exact requested iteration count against `Decoder` and `Validator` without artificial iteration caps.
  - `LcovCoverageAnalyzer` tracks per-suite results (`recordSuite`), parses real LCOV `.info` tracefiles (`parseLcovInfo`: `TN:`, `SF:`, `DA:`, `FNF:`, `FNH:`, `LF:`, `LH:`, `BRF:`, `BRH:`, `end_of_record`), and serializes standard LCOV `.info` reports (`generateLcovReport`).
  - `tools/run_lcov_wsl.sh` builds `libzygos.so` in WSL, compiles instrumented C API and FFI test binaries with `clang -fprofile-instr-generate -fcoverage-mapping`, merges profiles via `llvm-profdata-18`, and exports verified `.info` tracefiles via `llvm-cov-18 export --format=lcov`.

---

## 7. Honest Hardware & Testbench Boundaries

Primary physical hardware / kernel paths execute FIRST on compatible machines (`AMD Radeon RX 6800 XT` validated live for Vulkan Compute `1.4.315`, DirectX 12 `cs_5_0`, OpenCL, and WASI-NN `.gpu` GEMM+SiLU on Windows), falling back cleanly to CPU/userspace execution only when the hardware/driver is absent or fails at runtime:

| Subsystem | Module | Native / Silicon Path (Primary) | Active Fallback When Absent |
|---|---|---|---|
| Confidential Enclaves | `src/security/enclave.zig` | Intel SGX (`/dev/sgx_enclave` `<asm/sgx.h>`), AMD SEV-SNP (`/dev/sev-guest` `<linux/sev-guest.h>`) | `.software_emulation_sandbox` + `HostIsolationGuard` (`VirtualLock`/`mlock`) |
| Hardware Memory Keys / Tagging | `src/vm/hardware_sandbox.zig` | Intel MPK/PKU (`sys_pkey_alloc`, `WRPKRU`), ARM64 MTE / `FEAT_S1POE` | Returns unsupported / no-op; relies on MMU guard pages |
| Neural Network Backends | `src/wasi/wasi_nn.zig`, `src/wasi/nn_backends.zig`, `src/wasi/nn_runtimes.zig` | Persistent `NnBackendCache` (`PersistentNnRuntimes` for ONNX Runtime `OrtSession` / OpenVINO `OvCompiledModel`, `PersistentCudaRunner` PTX, `PersistentVulkanRunner` SPIR-V cached by shape — validated live on RX 6800 XT), Apple Accelerate (`cblas_sgemm`) | SIMD `@Vector(8, f32)` CPU `wasi_nn_accel.MultidimensionalTensorOps` |
| Neural Matrix Accel | `src/jit/wasi_nn_accel.zig`, `src/vm/traps_x86_64.S`, `src/jit/x86_64/encoder.zig`, `src/jit/arm64/emit_sve.zig` | Apple Silicon `Accelerate.framework` AMX (`cblas_sgemm`), Intel AMX (`tileloadd`/`tdpbf16ps`/`tilestored`), AVX-512 EVEX + AVX10.2 (`vpdpbsud`/`vminmaxps`), Intel APX (`REX2` 32 GPRs + `EVEX NDD/NF` Map 4), ARMv9 SME/SME2 (`SMSTART`/`FMOPA`/`BMOPA`/`MOVA` + `HWCAP2_SME2`) | CPU `MultidimensionalTensorOps.gemm` / AVX2+SSE4.1 |
| GPU Compute Backends | `src/wasi/wasi_webgpu.zig`, `src/wasi/vulkan_compute.zig`, `src/wasi/vulkan_cache.zig`, `src/wasi/dx12_compute.zig`, `src/wasi/dx12_cache.zig`, `src/wasi/metal_compute.zig` | Physical Vulkan SPIR-V (`PersistentVulkanRunner`), DirectX 12 HLSL `cs_5_0` (`PersistentDx12Runner` — both validated live on RX 6800 XT), and macOS Metal (`PersistentMetalRunner` + MSL transpiler) with persistent device/PSO caches | Host CPU WGSL compute (`executeComputeOnHostBuffers`) |
| GPU Codegen Offload | `src/jit/gpu_ptx_spirv.zig`, `src/jit/gpu_runtime_cache.zig` | Persistent CUDA PTX (`PersistentCudaRunner`), Vulkan SPIR-V (`PersistentVulkanRunner`) & OpenCL (`PersistentOpenClRunner` — context/queue/kernel/VRAM cache, Vulkan & OpenCL validated live on RX 6800 XT) | Host CPU vector execution |
| Kernel Packet Offload | `src/jit/ebpf_codegen.zig` | Linux kernel `bpf()` (`BPF_PROG_LOAD`) & `AF_XDP` (`socket(AF_XDP=44)` + `setsockopt(SOL_XDP=283, XDP_UMEM_REG=4)`) | Static userspace `EbpfVerifier` & software UMEM buffers |
