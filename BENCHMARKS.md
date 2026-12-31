# ZYGOS Performance Benchmarks

## Methodology & Measurement Provenance (Section 7)

All numbers in this document are derived from a single reproducible run and saved verbatim in the repository raw log.

- **Command:** `pwsh -NoProfile -ExecutionPolicy Bypass -File benchmarks/measure_benchmarks.ps1` (post-processes raw outputs via `benchmarks/generate_results_json.py` into [benchmark_results.json](benchmark_results.json))
- **Raw Log:** [benchmarks/logs/2026-12-08-benchmarks.log](benchmarks/logs/2026-12-08-benchmarks.log)
- **Measured At:** `2026-12-08T17:23:33.8169177-03:00`
- **Build Mode:** `zig build -Doptimize=ReleaseFast` (`zig build test-w3c-spec -Doptimize=ReleaseSafe` for W3C spec assertions)
- **Host Environment:**
  - **CPU:** `AMD Ryzen 7 5800X3D 8-Core Processor (8C/16T)`
  - **OS:** `Microsoft Windows 11 Pro 10.0.26300 64 bits`
  - **Power Plan:** `8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c (High performance)`
  - **Toolchain / Reference:** `Zig 0.17.1`, `wasmtime 46.0.1 (823d1b8f2 2026-06-24)`
- **Tight-Loop Isolation (`tests/benchmark.zig` & `benchmarks/native_loop.c`):** Single-core affinity (`SetThreadAffinityMask` core 0), `50 ms` warm-up, `100 ms` thermal cool-down, `15` inner iterations per run (Interquartile Mean, IQM), repeated across `n = 5` independent invocations of `zig-out/bin/benchmark.exe --json`.

---

## 1. Arithmetic Tight-Loop Benchmark (1,000,000 iterations)

Workload: `bench(n)` decrement-and-branch loop (`local.get 0; i32.const 1; i32.sub; local.tee 0; br_if 0`) from [benchmarks/bench_loop_1m.wasm](benchmarks/bench_loop_1m.wasm) / [tests/benchmark.zig](tests/benchmark.zig) executing `1,000,000` iterations.

| Engine / Mode | Runs (`n`) | Median of IQMs | Min–Max IQM (Spread) | Inner Med / Min–Max Across Runs | Raw / Notes |
|---|---:|---:|---:|---:|---|
| **ZYGOS Pure Interpreter** | 5 (x15) | **125.222 ms** | `122.685–139.073 ms` (`16.388 ms`) | Med `122.142 ms` (`111.860–185.491 ms`) | Direct opcode branch dispatch loop (no fuel, no epoch) |
| **ZYGOS Interpreter + Fuel** | 5 (x15) | **126.772 ms** | `124.755–134.607 ms` (`9.852 ms`) | Med `127.590 ms` (`114.032–169.828 ms`) | Dynamic fuel deduction per block |
| **ZYGOS Interpreter + Epoch (10 ms)** | 5 (x15) | **122.836 ms** | `119.930–126.809 ms` (`6.879 ms`) | Med `121.120 ms` (`112.182–150.397 ms`) | Asynchronous epoch safepoint check |
| **ZYGOS JIT (Tier-1 Baseline)** | 5 (x15) | **6.956 ms** | `6.810–7.183 ms` (`0.373 ms`) | Med `6.746 ms` (`6.025–16.734 ms`) | Native x86_64 codegen; measured with inline `lock add` PGO branch counters enabled (opt-in since 2026-12-13, off by default) (`src/jit/dispatcher/call_bridge.zig:629`, `src/jit/x86_64/emit_conv.zig:9-67`) |
| **ZYGOS JIT (Tier-2 Optimizing)** | 5 (x15) | **6.032 ms** | `5.938–6.564 ms` (`0.626 ms`) | Med `5.943 ms` (`5.816–9.127 ms`) | SSA Tier-2 pass; measured with the per-PC inline `lock add` PGO counter (`pgo_pc_only=true`) enabled on every loop branch (opt-in since 2026-12-13, off by default) |
| **Wasmtime 46.0.1 (`wasmtime run --invoke`)** | 15 + 15 | **0.337 ms** marginal / 1M | CLI `1M`: `37.304–49.791 ms` (Med `42.283 ms`, spread `12.487 ms`) | CLI `100M`: `62.620–87.654 ms` (Med `75.602 ms`, spread `25.034 ms`) | `(75.602 - 42.283) / 99` marginal delta per 1M iterations |
| **Native C (`zig cc -O3`, 1M reg loop)** | 1 (x15) | **0.240 ms** IQM | Min `0.225 ms` / Max `0.497 ms` | Med `0.229 ms` | Register countdown with compiler barrier preventing dead-loop deletion ([benchmarks/native_loop.c](benchmarks/native_loop.c)) |
| **Native C (`zig cc -O3`, unconstrained)** | 1 (x15) | **0.000 ms** IQM | `0.000–0.000 ms` | Med `0.000 ms` | Clang `-O3` eliminates pure side-effect-free countdown loop at compile time |

> **Historical note (`0.929 / 0.934 ms` -> `6.956 / 6.032 ms`):** Prior `2026-11-22` numbers (`0.929 ms` Tier-1 / `0.934 ms` Tier-2) were recorded before inline PGO atomic `lock add` branch instrumentation was unconditionally enabled during JIT emission in `call_bridge.zig`. That regression is documented in this file. As of 2026-12-13 the counters sit behind a switch (`JitDispatcher.enable_pgo_branch_counters`, default off): an isolated on/off measurement on a branch-heavy 1M-iteration loop (AMD Ryzen 7 5800X3D, Windows, median of 7 repetitions) gave 12.81 ms with counters vs 2.07 ms without on Tier-1 and 11.82 ms vs 1.74 ms on Tier-2.

---

## 2. Cold Startup & Multitenancy Scalability (`edge-bench`, `cold-startup-bench`)

Measured with `zig-out/bin/edge_server_stress_bench.exe` (`n = 3`) and `zig-out/bin/cold_startup_bench.exe` (`n = 5`) in [benchmarks/logs/2026-12-08-benchmarks.log](benchmarks/logs/2026-12-08-benchmarks.log):

| Metric | Runs (`n`) | Median | Min–Max (Spread) | Notes |
|---|---:|---:|---:|---|
| Large module cold startup (`cold_startup_bench`, `10.00 MiB`, `3,874` funcs) | 5 | **151.095 ms** | `146.092–153.709 ms` (`7.617 ms`) | Replaces previously misattributed `0.0202 ms` figure |
| 41 B cold-start instantiation latency (IQM per run) | 3 | **28.45 us/inst** | `26.68–29.32 us/inst` (`2.64 us`) | `35,145.68 ops/sec` median (`34,104.09–37,485.47 ops/sec`); inner med `27.30 us/inst` |
| Dynamic JIT compilation latency (41 B module, IQM per run) | 3 | **46.93 us/func** | `25.17–48.01 us/func` (`22.84 us`) | `21,308.79 functions/sec` median (`20,828.13–39,731.42 functions/sec`) |
| Runtime struct metadata per instance (`1,000` memories) | 3 | **8.46 KB/instance** | `8.46–8.46 KB` (`0.00 KB`) | `@sizeOf(Instance) + @sizeOf(MemoryInstance)` |
| OS WorkingSet RSS delta (`1,000` touched memories) | 3 | **74,004 KB** total (**74.00 KB/inst**) | `73,992–74,008 KB` (`16 KB`) | Includes committed 64 KiB linear-memory backing pages |
| Lock-free epoch preemption latency (`1.0 ms` target, IQM) | 3 | **42.92 us** | `42.59–43.55 us` (`0.96 us`) | Infinite loop interruption via `EpochManager` |

---

## 3. Macro Module & GC Workload (`unbiased-bench`, 30,198 B / 21 Funcs / 10k+ Ops)

Measured across `n = 5` runs of `zig-out/bin/unbiased_realworld_disadvantage_bench.exe`:

| Benchmark | Runs (`n`) | ZYGOS Median (Min–Max) | Wasmtime 46.0.1 Median (Min–Max) | Notes |
|---|---:|---:|---:|---|
| Macro cold start (in-process vs CLI subprocess) | 5 | `1,256.00 us` in-proc (`1,239.70–1,300.10 us`) / `58.11 ms` (`zygos run`, `51.06–151.90 ms`) | `51.49 ms` (`wasmtime run`, `49.99–55.16 ms`) | Wasmtime CLI faster in 4/5 runs (`1.04x–2.75x`); ZYGOS faster in 1/5 (`1.05x`) |
| Macro JIT compile (in-process vs `wasmtime compile` CLI) | 5 | `12,833.70 us` (`12.83 ms` in-proc, `12,594.90–13,157.50 us`) | `59.56 ms` (`wasmtime compile` CLI, `54.97–62.61 ms`) | In-process ZYGOS JIT compile vs external CLI process invocation |
| Macro single CLI run (`_start`) | 5 | `55.36 ms` (`47.00–61.78 ms`) | `55.45 ms` (`47.77–61.87 ms`) | Near-tie across equal OS CLI subprocess launches |
| Macro execution (`10,000` in-process JIT calls) | 5 | `12.52 ms` (`10.55–13.08 ms`, spread `2.53 ms`) | — | ~`1.25 us/op` median |
| WasmGC TLAB cyclic graph (`50,000` objects) | 5 | `2.72 ms` (`2.64–4.26 ms`) / `18.36M obj/sec` (`11.75M–18.91M obj/sec`) | — | Sweep across cross-pointer struct graph |

---

## 4. Heavy Cloud & Sightglass JIT Workloads (`ReleaseFast`)

Measured across `n = 3` runs each (`heavy_cloud_disadvantage_bench.exe`, `sightglass-runner.exe --jit`, `sightglass-adapter-bench.exe`):

| Workload | Runs (`n`) | Median Metric (Min–Max) | Footprint / Rate |
|---|---:|---|---|
| `heavy-bench` 50M WASM JIT loop | 3 | **346.31 ms** (`332.25–352.83 ms`, spread `20.58 ms`) | `144.38 M iters/sec` (`141.71–150.49 M iters/sec`) |
| `heavy-bench` TLAB GC (`100,000` structrefs) | 3 | **5.31 ms** (`5.22–5.67 ms`) | `18.84M obj/sec` (`17.63M–19.17M obj/sec`) |
| `shootout-ackermann(3,1)` (`--jit`, 1,000 iters) | 3 | Compile `0.075 ms` (`0.072–0.076`), Inst `76.30 us`, Exec **3.197 ms** (`2.028–3.231 ms`) | `3,196 ns/op` median, RSS `6,820 KB` (`6,820–6,852 KB`) |
| `shootout-fib2(15)` (`--jit`, 1,000 iters) | 3 | Compile `0.018 ms` (`0.017–0.019`), Inst `41.90 us`, Exec **16.942 ms** (`15.818–17.693 ms`) | `16,942 ns/op` median, RSS `6,952 KB` (`6,908–7,012 KB`) |
| `shootout-matrix(12x12)` (`--jit`, 1,000 iters) | 3 | Compile `0.020 ms` (`0.019–0.028`), Inst `34.70 us`, Exec **1,725.218 ms** (`1,701.001–1,771.371 ms`) | `1,725,217 ns/op` median, RSS `7,236 KB` (`7,232–7,284 KB`) |
| `sightglass-adapter-bench` (JIT) | 3 | Startup **228.80 us** (`172.50–245.50 us`), Throughput **1,140,805 ops/sec** (`837,037–1,163,072`) | Measured footprint `30,440 bytes` |

> **Sightglass mode clarification:** Previously published values (`70.708 ms` / `1,058.243 ms` / `1,069.560 ms`) came from running `sightglass-runner` in default interpreter mode (without `--jit`). Both interpreter and `--jit` modes are slower than ideal while PGO `lock add` instrumentation is active inside JIT loops (opt-in since 2026-12-13; off by default).

---

## 5. Build Artifacts (`ReleaseFast`) & Spec Conformance (`ReleaseSafe`)

### Artifact Sizes

Measured at commit `3b16d82` with Zig `0.17.1`.

#### Windows x64 (`zig build -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseFast --summary all`)

| Artifact | Exact Bytes | Binary Size (`MiB`) | Decimal Size (`MB`) |
|---|---:|---:|---:|
| `zig-out/bin/zygos.dll` | `2,148,864` | `2.049 MiB` | `2.149 MB` |
| `zig-out/bin/zygos.exe` | `6,555,136` | `6.251 MiB` | `6.555 MB` |
| `zig-out/lib/zygos_static.lib` | `11,361,748` | `10.835 MiB` | `11.362 MB` |
| `zig-out/lib/zygos.lib` (import lib) | `20,528` | `0.020 MiB` | `0.021 MB` |

#### Linux x86_64 (`zig build -Doptimize=ReleaseSmall --summary all`)

| Artifact | Exact Bytes | Binary Size (`MiB`) | Decimal Size (`MB`) |
|---|---:|---:|---:|
| `zig-out/bin/zygos` | `3,563,040` | `3.398 MiB` | `3.563 MB` |
| `zig-out/lib/libzygos.so` | `1,063,296` | `1.014 MiB` | `1.063 MB` |
| `zig-out/lib/libzygos.a` | `1,993,558` | `1.901 MiB` | `1.994 MB` |

With `-Dpure-interpreter=true`:

| Artifact | Exact Bytes | Binary Size (`MiB`) | Decimal Size (`MB`) |
|---|---:|---:|---:|
| `zig-out/bin/zygos` | `2,738,904` | `2.612 MiB` | `2.739 MB` |
| `zig-out/lib/libzygos.so` | `731,776` | `0.698 MiB` | `0.732 MB` |
| `zig-out/lib/libzygos.a` | `1,356,320` | `1.293 MiB` | `1.356 MB` |

#### Freestanding (`zig build freestanding-wasm`, `wasm32-freestanding`, `ReleaseSmall`)

| Artifact | Exact Bytes | Binary Size (`MiB`) | Decimal Size (`MB`) |
|---|---:|---:|---:|
| `zig-out/bin/zygos_freestanding.wasm` | `16,891` | `0.016 MiB` | `0.017 MB` |
| `zig-out/lib/libzygos_freestanding.a` | `125,748` | `0.120 MiB` | `0.126 MB` |

### Conformance (W3C Official Spec Testsuite — Uncached `ReleaseSafe` Run)

| Testsuite File Set | Executed Assertions | Passed | Failed | Rate |
|---|---:|---:|---:|---:|
| W3C Official Core + Extensions (`97` `.wast.json` manifests) | 19,236 | 19,236 | 0 | **100.00%** |

Skips breakdown (`798` total): `662` text/`.wat` assertions, `119` dependent on uninstantiated prerequisite modules, and `17` unsupported `Wasm3-values` JSON specs (`39` module load/instantiate errors). Command: `zig build test-w3c-spec -Doptimize=ReleaseSafe --summary all` (detailed manifest summary in [tests/w3c_conformance_real_report.md](tests/w3c_conformance_real_report.md), raw run log in [benchmarks/logs/2026-12-08-benchmarks.log](benchmarks/logs/2026-12-08-benchmarks.log)).
