# ZYGOS: WebAssembly High-Performance Native Runtime in Zig

[![Zig Version](https://img.shields.io/badge/Zig-0.17.1-orange.svg)](https://ziglang.org)
[![WASM Compliance](https://img.shields.io/badge/W3C_spec_suite-19367_assertions_passing-brightgreen.svg)](https://github.com/WebAssembly/spec)
[![Tests](https://img.shields.io/badge/Tests-1931%2F1939%20passing-yellowgreen.svg)]()
[![License](https://img.shields.io/badge/License-Apache%202.0-blue.svg)](LICENSE)
[![Platform](https://img.shields.io/badge/Platform-Windows%20%7C%20Linux%20%7C%20macOS-blueviolet.svg)]()
[![Architectures](https://img.shields.io/badge/Architectures-x86__64%20%7C%20aarch64%20%7C%20riscv64%20%7C%20loongarch64-blueviolet.svg)]()

**ZYGOS** is a modular, high-performance, and secure WebAssembly (WASM) runtime written from scratch in Zig. Engineered for embedding into system applications, game engines, and cloud-native sandboxed environments, ZYGOS offers a minimal memory footprint, a secure sandbox, and comprehensive debugging capabilities.

> **Why ZYGOS?** Unlike monolithic runtimes, ZYGOS is written entirely in Zig — **the core interpreter and two-tier JIT engine are 100% LLVM-independent**, enabling deployment on bare-metal, microcontrollers, embedded systems, and WASM-in-WASM environments with zero external C/Rust dependencies (`2.049 MiB` / `2,148,864 B` `zygos.dll`, `6.251 MiB` / `6,555,136 B` standalone `zygos.exe` CLI on Windows x64 built with `zig build -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseFast`; on Linux x86_64 `ReleaseSmall`, `3.398 MiB` / `3,563,040 B` `zygos` CLI and `1.014 MiB` / `1,063,296 B` `libzygos.so`, measured at commit `3b16d82` with Zig `0.17.1`). For server workloads requiring static compilation, an **optional Tier-3 LLVM AOT backend** can be enabled at build time (`-Dllvm=true`).

> **Status: under active development.** ZYGOS is pre-1.0. We audit our own 859-item master plan as the work lands: the current audit (2026-12-23) verifies **567 items as fully implemented and connected**, 19 as built but not yet wired end-to-end, and the remainder as partial or pending; the count moves as items close. The W3C WebAssembly spec suite runs green (19,367 assertions executed, 19,367 passing, 0 failures, 0 module load/instantiate errors, module failure gate OK with an empty known-failure list, measured 2026-12-14) and the test suite passes 422/422 steps and 1931/1939 tests (`zig build test`, measured 2026-12-25) with no failures; the 8 tests not run are skips. Every performance number in this README was reproduced by running it on the stated machine; anything not yet measured is not claimed.

**Platforms:** ZYGOS targets Windows, Linux and macOS, on x86_64, aarch64, riscv64 and loongarch64. Platform support is validated continuously in CI on native x86_64 (Linux and Windows) and arm64 (macOS) runners; riscv64 and loongarch64 have no native CI runner, and their code generators are covered by tests inside the same suite. Any platform that fails validation is treated as a defect and fixed as part of ongoing development.


---

## Quick Start

### Prerequisites

- [Zig 0.17.1](https://ziglang.org/download/) (0.17.0+) — the primary build toolchain.

### 1. Clone and build

```bash
git clone https://github.com/zygos-wasm/ZYGOS.git
cd ZYGOS
zig build --summary all          # Build the runtime
zig build test --summary all     # Run the complete test suite
```

### 2. Embed in your Zig project

ZYGOS is not yet published as a versioned package. To depend on it today, clone the repository and use a path dependency in your `build.zig.zon`:

```zig
.dependencies = .{
    .zygos = .{ .path = "vendor/ZYGOS" },
},
```

Invoke a WASM function seamlessly:
```zig
const std = @import("std");
const zygos = @import("zygos");

pub fn main() !void {
    const allocator = std.heap.page_allocator;
    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const wasm_bytes = @embedFile("my_module.wasm");
    var module = try zygos.parseAndValidate(allocator, wasm_bytes);
    defer module.deinit();

    const instance = try zygos.instantiate(allocator, &store, &module, &linker);
    defer instance.deinit();

    const args = [_]zygos.Value{ .{ .i32 = 42 } };
    const results = try instance.invokeFunctionName(allocator, &store, "my_func", &args);
    defer allocator.free(results);
}
```

---

## Architectural Blueprint

ZYGOS is built on a fully isolated, multi-tiered architecture that separates decoding, validation, linking, and execution:

```mermaid
graph TD
    subgraph FE["Front end"]
        BC["WebAssembly bytecode"]
        DEC["Decoder"]
        VAL["Validator"]
        LNK["Linker"]
        BC --> DEC
        DEC -->|AST module| VAL
        VAL -->|Verified module| LNK
    end

    subgraph ENG["Execution engines"]
        INT["Interpreter"]
        subgraph JIT["JIT compiler (two-tier)"]
            JX["x86_64 backend"]
            JA["ARM64 backend"]
            JR["RISC-V 64 backend"]
            JL["LoongArch64 backend"]
        end
        AOT["AOT compiler (native)"]
        LLVM["LLVM AOT backend (optional, -Dllvm)"]
    end

    subgraph RT["Runtime"]
        MEM["Linear memory"]
        GC["Garbage collection"]
        THR["Threads & atomics"]
        UNW["Unwinder"]
        SNAP["Snapshots & migration"]
    end

    subgraph HOST["Host interfaces"]
        P1["WASI Preview 1"]
        P2["WASI Preview 2"]
        P3["WASI Preview 3 + async machinery"]
        CM["Component Model"]
        WGPU["WASI WebGPU"]
        OCI["OCI container lifecycle"]
        ZK["zk proofs (STARK)"]
    end

    subgraph PLAT["Platform & embedding"]
        PAL["Platform abstraction layer"]
        SEC["Security & sandboxing"]
        FFI["FFI & C API (zygos.h / wasm.h)"]
        DBG["Debugging (GDB RSP / CDP)"]
    end

    LNK --> INT
    LNK --> JIT
    LNK --> AOT
    LNK --> LLVM
    INT --> RT
    JIT --> RT
    AOT --> RT
    LLVM --> RT
    RT --> HOST
    HOST --> PLAT
```

---

## Features Checklist

- [x] **W3C WebAssembly Core 2.0 / 3.0 & Proposals Conformance:** 19,367 / 19,367 executed official spec assertions passing across 97 `.wast.json` manifests with zero failures (`zig build test-w3c-spec -Doptimize=ReleaseSafe --summary all`; 665 skipped broken down into 662 assertions whose module file is not a readable `.wasm` binary, 3 whose target module was not instantiated, and 0 whose argument or expected value is in a JSON form the runner cannot represent; 0 module load/instantiate errors — see [tests/w3c_conformance_real_report.md](tests/w3c_conformance_real_report.md)). Covers NaN canonicalization, stack-polymorphism, multi-value control blocks, bulk memory, sign-extension, Memory64, Tail Calls, Relaxed SIMD, Exception Handling, GC, and Component Model tests.
- [x] **WasmFX / Native Stack Switching:** Support for delimited continuations (`cont.new`, `cont.bind`, `suspend`, `resume`) backed by native assembly fiber context switching preserving callee-saved registers on x86_64 (`RBX`, `RBP`, `R12-R15`) and ARM64 (`X19-X28`, `FP`, `LR`).
- [x] **Wasm Threads & Shared Memory Concurrency:** Concurrent execution with shared linear memory, atomic operators (`0xFE` prefix), 64-bit CAS (`@cmpxchgStrong`), and wait/notify backed by OS primitives (`WaitOnAddress` on Windows, `sys_futex` on Linux).
- [x] **Formal Verification (Lean 4 & Z3 SMT):** Lean 4 theorem generation and kernel verification harness (`tests/formal_lean4_test.zig`) and SMT-LIB2 BitVector equivalence checks (`tests/formal_verification_z3_test.zig`).
- [x] **High-Performance Two-Tier JIT Compiler:** Liftoff-style Baseline JIT and SSA IR Optimizing JIT producing native x86_64, ARM64, RISC-V 64 (`RV64IMAFDC` + optional `Zbb`, `RVC`, and inline `RVV 1.0`), and LoongArch64 machine instructions. Features dedicated RISC-V 64 `f0..f31` FP register allocation, stack spill slots, strict W^X memory protection, multi-core I-Cache invalidation (`FlushInstructionCache`/`__clear_cache`/`SYS_riscv_flush_icache` + `fence.i`), branchless Spectre v1 masking, OSR/deoptimization state recovery, J-type/`bl`/`rel32` call patching, and live execution verification on `qemu-riscv64-static` (`baseline` & `baseline+zbb+v+c`) + bare-metal QEMU boot. The LoongArch64 backend is execution-verified under QEMU user-mode emulation; it has no native CI runner or silicon validation yet.
- [x] **Native AOT Compilation:** In-tree ahead-of-time compiler with per-architecture native emitters, relocatable binary images, a compilation cache, and standalone packaging, exposed through the public `AotCompiler` / `compileModule` API — distinct from the optional Tier-3 LLVM backend.
- [x] **Epoch Interrupts & Safepoint Manager:** Background-thread-driven `EpochManager` preempting execution based on configured deadlines, with lock-free thread coordination.
- [x] **Hardware & OS Sandboxing:** Restricted stack parsing threads (1MB quota), hardware page guard isolation (`PROT_NONE` / `PAGE_NOACCESS`), memory-map quota enforcement, and zero-allocation parser sandboxing.
- [x] **Vector Processing (SIMD v128):** Fully vectorized instruction set utilizing Zig's native compiler optimized `@Vector` targets.
- [x] **Wasm GC & Component Model:** Mark-and-Sweep Garbage Collector (`structref`, `arrayref`, `i31ref`) with Thread-Local Allocation Buffers (TLAB); Component Model runtime with WIT parsing and binding generation, canonical ABI with JIT lowering, component instances and resource tables, and CLI hosting of components (`zygos run <component.wasm> --invoke <name> <args...>`) over the v1 hosting subset (one core module, flat scalar signatures).
- [x] **DWARF Metadata Symbolication:** Custom-built `.debug_line`, `.debug_info`, `.debug_abbrev` and `.debug_str` parser for native, zero-dependency symbol resolution and rich backtraces on VM traps.
- [x] **GDB RSP Server Integration:** Embedded TCP/IP GDB Remote Serial Protocol server supporting software breakpoints, hardware watchpoints, register inspection (`PC`, `SP`, `FP`), and single-stepping.
- [x] **Polyglot FFI & Zero-Copy Bindings:** ABI-stable C interface (`zygos.h`), W3C standard `wasm-c-api`, and multi-language wrapper bindings in `bindings/`.
- [x] **Self-Hosting (WASM-in-WASM) & PAL:** Compiles to `wasm32-wasi` and `wasm32-freestanding`, with a modular Platform Abstraction Layer (PAL).
- [x] **Snapshotting, Warm Starts & Memory CoW:** VM Store state snapshotting with Copy-on-Write (CoW) memory isolation via OS page mappings (`VirtualAlloc`/`PAGE_WRITECOPY` and `mmap(MAP_PRIVATE)`), Standby `InstancePool`, and Ed25519-signed state migration.
- [x] **WASI Preview 1 (Partial):** 18 syscalls registered under `wasi_snapshot_preview1` in `src/wasi.zig` (`fd_write`, `fd_read`, `fd_seek`, `fd_tell`, `proc_exit`, `environ_sizes_get`, `environ_get`, `args_sizes_get`, `args_get`, `fd_prestat_get`, `fd_prestat_dir_name`, `path_open`, `fd_close`, `fd_fdstat_get`, `random_get`, `clock_time_get`, `sock_send`, `sock_recv`) with directory traversal sanitization.
- [x] **WASI Preview 2 (In Development):** Preview 2 host layer with typed resource tables, sockets, polling, terminal handling, and live socket migration, covered by dedicated production tests; HTTP handling is still in development.
- [x] **WASI Preview 3 & Async Host Machinery:** Preview 3 plumbing (streams, resources, capabilities) plus an async host layer — reactor, sockets, polling backends, TLS, and DNS — exposed in the public module and covered by async WASI tests; full Preview 3 host coverage remains a roadmap item.
- [x] **WASI WebGPU:** WebGPU host functions exposed through Preview 2 (adapter, device, queue, buffers, shader modules, compute pipelines, dispatch, and submission), backed by an in-tree engine with a WGSL parser and typed AST, SPIR-V 1.5 emission, and a compute execution path over shared linear memory.
- [x] **Hardware Extensions & Fallbacks:** Hardware enclave support with `/dev/sgx_enclave` and `/dev/sev-guest` detection and clean fallback (`error.HardwareEnclaveUnavailable`); WASI-NN matrix multiplication (GEMM) with weight tensors; and optional Tier-3 LLVM backend managing dynamic DLL lifecycles (`loaded_instances`).
- [x] **Cloud-Native Telemetry & OCI:** OpenTelemetry-compatible JSON traces, memory allocation metrics, Prometheus `/metrics` exporter, and OCI lifecycle commands (`create`, `start`, `state`, `delete`).
- [x] **Zero-Knowledge Proving (STARK):** In-tree STARK prover and verifier over WebAssembly execution traces, exposed through the CLI commands `zk-vk`, `zk-prove`, and `zk-verify`.

---

## Performance Benchmarks

Measured via `pwsh -NoProfile -ExecutionPolicy Bypass -File benchmarks/measure_benchmarks.ps1` on **AMD Ryzen 7 5800X3D** (`8C/16T`), Microsoft Windows 11 Pro `10.0.26300` x86-64, Power Plan `High performance`, `Zig 0.17.1` (`ReleaseFast`), with single-core affinity (`SetThreadAffinityMask` core 0), `50 ms` warm-up, `100 ms` cool-down, and IQM across `15` inner iterations (`n = 5` independent runs for `benchmark.exe --json`). Raw log: [benchmarks/logs/2026-12-08-benchmarks.log](benchmarks/logs/2026-12-08-benchmarks.log); full statistics: [BENCHMARKS.md](BENCHMARKS.md) and [benchmark_results.json](benchmark_results.json).

| Execution Tier / Mode | Workload | Median (Min–Max Across Runs) | Throughput / Notes | Architectural Highlights |
|---|---|---|---|---|
| **Pure Interpreter** | 1,000,000 tight loop iters (`n=5 x 15`) | **125.222 ms** IQM (`122.685–139.073 ms`) | Min-of-mins `111.860 ms` | Direct opcode branch dispatch loop |
| **Interpreter + Fuel Costing** | 1,000,000 tight loop iters (`n=5 x 15`) | **126.772 ms** IQM (`124.755–134.607 ms`) | Min-of-mins `114.032 ms` | Dynamic fuel deduction per block |
| **Interpreter + Epoch Manager** | 1,000,000 tight loop iters (`n=5 x 15`) | **122.836 ms** IQM (`119.930–126.809 ms`) | Min-of-mins `112.182 ms` | Asynchronous thread preemption check |
| **Tier-1 Baseline JIT (x86_64)** | 1,000,000 tight loop iters (`n=5 x 15`) | **6.956 ms** IQM (`6.810–7.183 ms`) | Min-of-mins `6.025 ms` (~18x vs Interpreter) | Measured with inline atomic `lock add` PGO branch counters enabled (opt-in since 2026-12-13, off by default) (`call_bridge.zig:629`, `emit_conv.zig:9-67`) |
| **Tier-2 Optimizing JIT (x86_64)** | 1,000,000 tight loop iters (`n=5 x 15`) | **6.032 ms** IQM (`5.938–6.564 ms`) | Min-of-mins `5.816 ms` (~18x slower than Wasmtime marginal) | SSA pass; measured with the per-PC `lock add` PGO counter (`pgo_pc_only=true`) enabled inside loop branches (opt-in since 2026-12-13, off by default) |
| **Heavy WASM Compute (`heavy-bench`)** | 50,000,000 tight loop iters (`n=3`) | **346.31 ms** (`332.25–352.83 ms`) | **144.38 M iters/sec** (`141.71–150.49`) | Genuine WASM loop via ZYGOS Native JIT |
| **Wasmtime 46.0.1 (Reference)** | 1M vs 100M tight loop (`n=15` each) | **0.337 ms** marginal / 1M | CLI `1M`: `42.283 ms` (`37.304–49.791 ms`); `100M`: `75.602 ms` (`62.620–87.654 ms`) | Cranelift global SSA register allocation |
| **Native C (`zig cc -O3`)** | 1,000,000 loop (`n=1 x 15`) | **0.240 ms** IQM (1M reg loop) / **0.000 ms** (dead-loop elided) | Reg loop Min `0.225 ms`, Med `0.229 ms`, Max `0.497 ms` | Clang `-O3` eliminates pure countdowns unless guarded by barrier ([benchmarks/native_loop.c](benchmarks/native_loop.c)) |
| **Cold Instantiation (41 B WASM)** | Parse + validate + instantiate (`n=3`) | **28.45 µs/inst** IQM (`26.68–29.32 µs`) | `35,145.68 ops/sec` median (`edge-bench`) | Sandboxed single-pass decoder + validator |
| **Multitenancy Density (1,000 VMs)** | 1,000 active linear memories (`n=3`) | **74,004 KB** total (**74.00 KB/inst**) OS RSS | `8.46 KB` struct metadata + 64 KiB backing pages (`GetProcessMemoryInfo`) | Real OS Working Set RSS delta |
| **CLI Subprocess vs Wasmtime** | 29.5 KB Macro Module (`_start`, `n=5`) | `zygos run`: **58.11 ms** (`51.06–151.90 ms`) / `_start`: **55.36 ms** (`47.00–61.78 ms`) | `wasmtime run`: **51.49 ms** (`49.99–55.16 ms`) / `_start`: **55.45 ms** (`47.77–61.87 ms`) | Equal OS CLI launches (`unbiased-bench`): Wasmtime wins 4/5 (`1.04x–2.75x`) on Test 1; virtual tie on `_start` |
| **Sightglass Shootout (`--jit`)** | 1k invocations (`ReleaseFast`, `n=3`) | `3.197 ms` (`ackermann`) / `16.942 ms` (`fib2(15)`) / `1,725.218 ms` (`matrix(12x12)`) | RSS `6,820–7,236 KB` | Sightglass workloads with `--jit` (`sightglass-runner --jit`) |

### Architectural Evaluation: Design Target Trade-offs

A rigorous engineering evaluation recognizes that runtimes are tailored to distinct operating goals:

| Engineering Dimension | **ZYGOS (Pure Zig)** | **Wasmtime (Cranelift/Rust)** | Rationale |
|---|---|---|---|
| **Artifact Footprint** | Windows x64 `ReleaseFast`: **6.251 MiB** CLI (`6,555,136 B` `zygos.exe`) / **2.049 MiB** DLL (`2,148,864 B` `zygos.dll`) / **10.835 MiB** static lib (`11,361,748 B` `zygos_static.lib`); Linux x86_64 `ReleaseSmall`: **3.398 MiB** CLI (`3,563,040 B` `zygos`) / **1.014 MiB** shared lib (`1,063,296 B` `libzygos.so`) / **1.901 MiB** static lib (`1,993,558 B` `libzygos.a`) | External Rust/Cranelift toolchain dependency | Measured at commit `3b16d82` with Zig `0.17.1` (`ReleaseFast` on Linux ELF retains DWARF symbols unless stripped) |
| **Cold Start Latency** | **28.45 µs** (41 B in-proc) / **1,256.00 µs** (29.5 KB in-proc) / **151.095 ms** (10 MiB) / **58.11 ms** CLI (`zygos run`) | **51.49 ms** CLI (`wasmtime run`) | Fast in-process decoder/instantiation; CLI subprocess latency currently slightly behind or tied with Wasmtime |
| **Peak Loop Throughput** | **6.032 ms / 1M iters** (`144.38 M iters/sec` in `heavy-bench`) | **0.337 ms / 1M iters** marginal (Cranelift `-O3`) | Inline `lock add` PGO branch counters (unconditional when these numbers were measured; opt-in and off by default since 2026-12-13) + stack-frame locals/safepoints explain the measured JIT loop overhead (tracked in [BENCHMARKS.md](BENCHMARKS.md)) |
| **Embedded / No-OS Target** | **Supported** (`16,891 B` `zygos_freestanding.wasm` module; `125,748 B` `libzygos_freestanding.a` static lib via `zig build freestanding-wasm`, `ReleaseSmall`) | Not Supported (Requires OS threads/MMU) | ZYGOS compiles to bare-metal and WASM-in-WASM targets |
| **Formal Verification** | **Lean 4 Proofs & Z3 SMT** | VeriWasm (external tool) | Lean 4 theorem definitions/kernel harness and SMT-LIB2 equivalence exporter |
| **Interactive Debugging** | **Embedded TCP GDB RSP Server** | External unwinder / CLI | Native GDB/LLDB remote debugging server |

---

## Runtime Comparison

| Feature | **ZYGOS** | Wasmtime | Wasmer | wasm3 |
|---|:---:|:---:|:---:|:---:|
| Implementation Language | Zig 0.17.1 | Rust | Rust | C |
| Zero External Dependencies | Yes (`6.251 MiB` `zygos.exe` Win x64 `ReleaseFast`; `3.398 MiB` `zygos` Linux x86_64 `ReleaseSmall`) | No | No | Yes |
| W3C WebAssembly Core 2.0/3.0 | Yes (`19,367/19,367` executed assertions across `97` manifests) | Yes | Yes | Partial |
| WasmFX (Native Fibers) | Yes (callee-saved x86_64/ARM64) | Partial | No | No |
| Wasm Threads (Shared Memory) | Yes (`@cmpxchgStrong`, WaitOnAddress/futex) | Yes | Yes | No |
| WASI Preview 1 | Partial (`18` syscalls in `src/wasi.zig`) | Yes | Yes | Yes |
| WASI Preview 2 | In Development (HTTP/Sockets) | Yes | Partial | No |
| Wasm GC | Partial (structref/arrayref/i31ref) | Yes | Partial | No |
| Component Model | Partial (WIT parser & sections) | Yes | Partial | No |
| Formal Verification (Lean 4 & Z3) | Yes (`formal_lean4_test` + `formal_verification_z3_test`) | No | No | No |
| Embedded GDB RSP Server | Yes | No | No | No |
| DWARF Symbolication | Yes | Yes | Partial | No |
| W3C wasm-c-api | Yes | Yes | Yes | Partial |
| Snapshotting (Memory CoW) | Yes (VirtualAlloc/mmap) | Partial | No | No |
| OCI / Containerd | Native OCI lifecycle CLI | Via runwasi | Via runwasi | No |
| Embedded (no-OS / bare-metal) | Yes (PAL abstraction) | No | No | Yes |
| Static library size | `10.835 MiB` (`11,361,748 B` `zygos_static.lib`, Windows x64 `ReleaseFast`) / `1.901 MiB` (`1,993,558 B` `libzygos.a`, Linux x86_64 `ReleaseSmall`) / `1.293 MiB` (`1,356,320 B` `libzygos.a`, Linux x86_64 `ReleaseSmall -Dpure-interpreter=true`) | — | — | — |
| C FFI (zero-copy) | Yes | Yes | Yes | Yes |

---

## Sandbox & Memory Security

ZYGOS is hardened against common exploit vectors:
1. **Memory Isolation:** Strict OOB (Out-of-Bounds) protection on memory access. On-demand page allocation supports guard pages mapped with `PROT_NONE` (`PAGE_NOACCESS` on Windows) for hardware traps.
2. **W^X Execution Pages:** Code compiled dynamic JIT is written to `RW` memory, locked to `RX` before invocation, and registered with OS tables (`RtlAddFunctionTable` on Windows, `__register_frame` on Unix) to support secure stack unwinding.
3. **WASI Sanitization:** The WASI filesystem virtualizes folder structures. All guest path paths are parsed substractively to eliminate directory traversal bypasses (`../` attacks).
4. **Execution Quotas:** Instruction fuel limits and clock Epoch checks prevent CPU starvation (DoS) from malicious loops.
5. **Continuous Fuzzing & Sanitizers:** The project fuzz targets run in public CI on every push and on a daily schedule (workflow `Continuous Fuzzing & Sanitizers`, `.github/workflows/fuzzing.yml`), and the fuzz campaign and C FFI tests are built and exercised under AddressSanitizer and UndefinedBehaviorSanitizer in CI (`-Duse-asan=true -Duse-ubsan=true`). An AddressSanitizer crash on the seed corpus was traced to its root cause \— the Zig standard library installs a per-thread alternate signal stack that collides with the sanitizer's own \— and fixed in the fuzz target root (`src/fuzz_target.zig`); the `address` and `undefined` configurations both run the seed corpus clean (300/300 runs).
6. **Fuzz Coverage Measurement:** Edge coverage of the fuzz target is measured by a reproducible local route (`bash fuzz/coverage/run_coverage.sh`). The 2026-12-23 measurement over the seed corpus instruments 60,632 edges and covers 3,080 of them (5.08%).

---

## Integration Guide

### 1. Zig Project Dependency
Add `zygos` to your `build.zig.zon`:
```zig
.{
    .name = .my_project,
    .version = "0.1.0",
    .dependencies = .{
        .zygos = .{
            .path = "../zygos", // Path or git URL
        },
    },
    .paths = .{ "build.zig", "build.zig.zon", "src" },
    .fingerprint = 0xa54a7cc2dccb6d9a,
}
```

Expose the module inside your `build.zig`:
```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zygos_dep = b.dependency("zygos", .{
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "my_app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });

    exe.root_module.addImport("zygos", zygos_dep.module("zygos"));
    b.installArtifact(exe);
}
```

Other consumption surfaces live alongside the Zig module: language SDKs in `sdk/` (Go, Node.js, Python, and Rust), the `zygos-rs` and `zygos-sys` crates in `crates/` for Rust consumers, and runnable examples in `examples/` (`c_api_demo.c` and `hello_zygos.zig`).

---

## Code Examples

### 1. Native Zig API
```zig
const std = @import("std");
const zygos = @import("zygos");

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    // Initialize Store and Linker
    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    // Parse and Validate module
    const wasm_bytes = @embedFile("fibonacci.wasm");
    var module = try zygos.parseAndValidate(allocator, wasm_bytes);
    defer module.deinit();

    // Instantiate Module
    const instance = try zygos.instantiate(allocator, &store, &module, &linker);
    defer instance.deinit();

    // Invoke function
    const args = [_]zygos.Value{ .{ .i32 = 10 } };
    const results = try instance.invokeFunctionName(allocator, &store, "fib", &args);
    defer allocator.free(results);

    std.debug.print("fib(10) = {d}\n", .{results[0].i32});
}
```

### 2. ABI-Stable C API (`zygos.h`)
```c
#include "zygos.h"
#include <stdio.h>

int main() {
    // 1. Init runtime components
    zygos_store_t* store = zygos_store_init();
    zygos_linker_t* linker = zygos_linker_init();

    // 2. Decode WASM buffer
    // (module (func (export "square") (param i32) (result i32)
    //   local.get 0 local.get 0 i32.mul))
    uint8_t wasm_data[] = {
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7f, 0x01, 0x7f,
        0x03, 0x02, 0x01, 0x00,
        0x07, 0x0a, 0x01, 0x06, 0x73, 0x71, 0x75, 0x61, 0x72, 0x65, 0x00, 0x00,
        0x0a, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x00, 0x6c, 0x0b
    };
    zygos_module_t* module = NULL;
    int32_t err = zygos_module_decode(wasm_data, sizeof(wasm_data), &module);
    if (err != ZYGOS_SUCCESS) {
        printf("Decode failed with code: %d\n", err);
        return 1;
    }

    // 3. Instantiate Module
    zygos_instance_t* instance = NULL;
    zygos_instantiate(store, module, linker, &instance);

    // 4. Invoke function by name
    zygos_value args[1] = { { .kind = ZYGOS_VAL_I32, .val.i32 = 5 } };
    zygos_value results[1];
    size_t results_len = 0;

    zygos_invoke_by_name(store, instance, "square", args, 1, results, 1, &results_len);
    printf("Result: %d\n", results[0].val.i32);

    // 5. Cleanup
    zygos_instance_deinit(instance);
    zygos_module_deinit(module);
    zygos_linker_deinit(linker);
    zygos_store_deinit(store);
    return 0;
}
```

### 3. Python Bindings API
```python
import zygos

# Load and configure runtime
store = zygos.Store()
linker = zygos.Linker()
module = zygos.Module.from_file("matrix_mul.wasm")

# Instantiate and invoke
instance = zygos.Instance(store, module, linker)
result = instance.invoke("matrix_multiply", 10, 20)
print(f"Computed Result: {result}")
```

### 4. Snapshotting, Warm Starts & Instance Pooling
```zig
const std = @import("std");
const zygos = @import("zygos");

pub fn main() !void {
    var gpa = std.heap.DebugAllocator(.{}){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    // 1. Run initialization code on store to reach a warm state
    // ...

    // 2. Take a snapshot of the Store (CoW isolation on linear memories)
    const snap = try store.snapshot(allocator);
    defer snap.deinit();

    // 3. (Optional) Serialize/Deserialize Snapshot for warm start persistence
    var stream = std.Io.Writer.Allocating.init(allocator);
    defer stream.deinit();
    try snap.serialize(&stream.writer);

    // 4. Multi-threaded Standby Pool for zero-latency instantiation
    var module = try zygos.parseAndValidate(allocator, wasm_bytes);
    defer module.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const pool = try zygos.InstancePool.init(allocator, snap, &module, &linker, 4);
    defer pool.deinit();

    // Acquire a warm pre-initialized Store
    const warm_store = try pool.acquire();
    defer pool.release(warm_store) catch {};

    // Execute functions immediately from the snapshotted state
    // ...
}
```

### 5. Standard W3C `wasm-c-api` Integration
```c
#include <wasm.h> // W3C standard header
#include <stdio.h>
#include <assert.h>

int main() {
    wasm_engine_t* engine = wasm_engine_new();
    assert(engine != NULL);

    wasm_store_t* store = wasm_store_new(engine);
    assert(store != NULL);

    // Standard compliance: compiled WASM validation and execution
    // ...

    wasm_store_delete(store);
    wasm_engine_delete(engine);
    return 0;
}
```

### 6. Cloud-Native Telemetry & Observability
```zig
const std = @import("std");
const zygos = @import("zygos");

fn onTrapCallback(instance_id: usize, pc: u64, error_msg: [*]const u8) callconv(.c) void {
    const msg: [*:0]const u8 = @ptrCast(error_msg);
    std.debug.print("[Host Callback] Trap on Instance {d} at PC 0x{X}: {s}\n", .{ instance_id, pc, msg });
}

pub fn main() !void {
    const allocator = std.heap.page_allocator;

    // 1. Initialize telemetry manager
    var telemetry_mgr = try zygos.telemetry.TelemetryManager.init(allocator);
    // No deinit here: the store destroys the manager in store.deinit().

    // 2. Set custom callbacks/hooks
    telemetry_mgr.setHooks(.{
        .on_trap = onTrapCallback,
    });

    // 3. Create Store linked to the telemetry manager
    var store = zygos.Store.init(allocator);
    store.telemetry = telemetry_mgr;
    defer store.deinit();

    // 4. Start execution tracing span
    var span = telemetry_mgr.startSpan("execute_workload");
    
    // Perform decoding, validation, JIT compilation, and invocation
    // ...

    telemetry_mgr.endSpan(&span);

    // 5. Export JSON traces compatible with OpenTelemetry
    var json_out = std.ArrayList(u8).empty;
    defer json_out.deinit(allocator);
    try telemetry_mgr.exportTracesJson(&json_out);
    std.debug.print("OTel Traces:\n{s}\n", .{json_out.items});
}
```

---

## Interactive Debugging (GDB/LLDB)

ZYGOS features an embedded GDB Remote Serial Protocol server. To debug your WASM programs:

1. **Start the GDB Server in your Host Application:**
   ```zig
   // Start server on local port 1234
   const gdb_server = try zygos.gdb.GdbState.start(allocator, &store, 1234);
   defer gdb_server.deinit();
   ```

2. **Connect GDB or LLDB:**
   ```bash
   gdb my_wasm_module.wasm
   (gdb) target remote localhost:1234
   ```

3. **Debug using standard commands:**
   ```gdb
   # Set a software breakpoint at WASM offset 42
   (gdb) break *42
   
   # Set a hardware write watchpoint at guest memory address 0x1000
   (gdb) watch *0x1000
   
   # Continue execution / step instructions
   (gdb) continue
   (gdb) stepi
   
   # Read virtual registers and stack layout
   (gdb) info registers
   ```

Alongside the GDB server, the public module exposes a Chrome DevTools Protocol (CDP) surface (`zygos.cdp`, in `src/cdp/`) with its own socket transport (WebSocket framing) and debugging bridge, available outside the minimal profile.

---

## Cloud-Native & OCI Integration (Phase 27)

ZYGOS complies with the official **Open Container Initiative (OCI) Runtime Specification**. It can be integrated directly as a low-overhead, high-density WebAssembly container engine under **Containerd** (using `runwasi`) and **Kubernetes**.

### 1. OCI Container Lifecycle CLI Commands
The `zygos` CLI executable supports OCI-compliant commands:
- **Create a Container:** Sets up the runtime sandbox environment and reads `config.json`.
  ```bash
  zygos create <container-id> --bundle <bundle-path>
  ```
- **Start a Container:** Executes the WebAssembly entrypoint under JIT/AOT or interpreted mode.
  ```bash
  zygos start <container-id>
  ```
- **Check State:** Returns runtime information in OCI JSON state format.
  ```bash
  zygos state <container-id>
  ```
- **Delete a Container:** Destroys the container state and releases associated assets.
  ```bash
  zygos delete <container-id>
  ```

### 2. Prometheus Observability `/metrics`
The runtime exports telemetry and resource utilization metrics in standard Prometheus formatting:
```bash
zygos metrics
```
Output includes:
- `zygos_active_instances`: Count of active sandboxed WebAssembly instances.
- `zygos_cpu_execution_time_ms`: Total execution time spent inside WebAssembly instructions.
- `zygos_memory_allocated_bytes`: Virtual memory allocated for active linear memories.
- `zygos_network_connections_active`: Active virtual TCP/UDP network connections.
- `zygos_traps_total`: Accumulative count of guest traps triggered.

### 3. Containerization & Kubernetes Deployment
To deploy your workloads:
- **Container Build Recipe:** Build scratch container images containing only your compiled `.wasm` file using the provided `src/oci/templates/Dockerfile` template.
- **Orchestration Manifest:** Deploy to Kubernetes clusters utilizing the `src/oci/templates/podspec.yaml` configuration, which sets up the ZYGOS `RuntimeClass` and pod limits.

### 4. Resource Translation & Limits Mapping
During initialization, the OCI manager automatically maps container limits to ZYGOS sandbox constraints:
- **Memory Limits** (`linux.resources.memory.limit`): Translated into maximum heap constraints inside the `Store`, preventing OOM DoS attacks on the host.
- **CPU Quota/Period Limits** (`linux.resources.cpu.quota` & `period`): Calculated into milliseconds allocation and enforced dynamically by the `EpochManager` during JIT execution.
- **Sandbox Directory Isolation:** All volume mounts (`mounts`) are validated against directory traversal attacks (`../`) before being pre-opened.

### 5. Interactive & Module-Preparation Commands
The executable also provides an interactive REPL (`zygos repl`, optionally loading a module file first) and a module pre-initialization command (`zygos preinit <in.wasm> <out.wasm>`) that writes a new module with the initialized memory and globals snapshotted into it.

---

## Tests & Verification

### Measured Spec Conformance (`tests/w3c_conformance_real_report.md`)

- **`zig build test-w3c-spec -Doptimize=ReleaseSafe --summary all`**: **19,367 / 19,367** executed assertions passing across **97** `.wast.json` manifests (`0` failed assertions; `665` skipped: `662` module file not a readable `.wasm` binary, `3` target module not instantiated, `0` argument or expected value in a JSON form the runner cannot represent; `0` module load/instantiate errors). See [tests/w3c_conformance_real_report.md](tests/w3c_conformance_real_report.md).

### Run Test Suites
```bash
zig build test --summary all
zig build test-w3c-spec -Doptimize=ReleaseSafe --summary all
```

### Run Performance Benchmarks
Compiles `ReleaseFast` artifacts and executes the reproducible benchmark suite:
```bash
zig build -Doptimize=ReleaseFast --summary all
pwsh -NoProfile -ExecutionPolicy Bypass -File benchmarks/measure_benchmarks.ps1
```

### Run FFI / C Integration Tests
Builds the shared library and runs the C test harness:
```bash
zig build ffi-c-test
```

### Run Intensive Differential Fuzzing
Executes differential fuzzing comparing the baseline and optimizing JIT compilers against the interpreter using structurally mutated bytecodes:
```bash
zig build intensive-fuzz
```

### Run JIT Translation Formal Verification
Validates the correctness of JIT mathematical and logical translations for all possible inputs using Z3 SMT solver and Lean 4 formal equivalence harnesses:
```bash
# Run native Zig SMT BitVector verification test suite
zig build formal-verification-test

# Run Lean 4 formal equivalence proof test harness
zig build formal-lean4-test

# Run python SMT-LIB2 exporter verification script (optional)
python tests/formal_verification_z3.py
```

---

## Roadmap

Core WebAssembly 2.0/3.0 features (including Tail Calls, Relaxed SIMD, Exception Handling, Memory64, Multi-Memory, Threads, and GC) are implemented in the runtime. Active optimization and ecosystem completeness targets include:

| Milestone | Focus Area |
|---|---|
| **JIT Optimization** | Closing the Tier-2 SSA / e-graph / register-allocation throughput gap against Cranelift (`-O3`) on compute-heavy tight loops |
| **WASI Preview 2 / 3** | Full host coverage across `wasi:http`, `wasi:sockets`, and Component Model integration tests |
| **AOT Cross-Compilation** | End-to-end WASM-to-native cross-compilation (compile on x86_64, run on ARM64) |

Contributions toward any roadmap item are welcome — see [CONTRIBUTING.md](CONTRIBUTING.md).

---

## Community & Contributing

- **Contribute:** Read [CONTRIBUTING.md](CONTRIBUTING.md) for the development workflow, code style, and testing requirements.
- **Changelog:** See [CHANGELOG.md](CHANGELOG.md) for version history and audit corrections.
- **Security:** Report vulnerabilities via [SECURITY.md](SECURITY.md) — **do not use public issues**.
- **Governance:** Read [GOVERNANCE.md](GOVERNANCE.md) for decision-making rules and Maintainer structure.
- **License:** ZYGOS is licensed under the [Apache License, Version 2.0](LICENSE).
- **Package Registry:** See [PUBLISHING.md](PUBLISHING.md) to integrate ZYGOS as a Zig package dependency.

---

## License

Licensed under the **Apache License, Version 2.0** (see [LICENSE](LICENSE)). Copyright (c) 2026 ZYGOS Contributors.

See [LICENSE](LICENSE) for details.

