# CHANGELOG

All notable changes to ZYGOS are documented here.
This file follows Keep a Changelog (https://keepachangelog.com/en/1.1.0/) and Semantic Versioning 2.0.0 (https://semver.org/).

---

## [0.1.0-dev] - 2026-12-08 (Public truth correction)

Public correction of the documents (`README.md`, `BENCHMARKS.md`, `benchmark_results.json`) under the project's evidence protocol (Section 7) after an external audit (base `1ce8fc9`). Raw measurements in [`benchmarks/logs/2026-12-08-benchmarks.log`](benchmarks/logs/2026-12-08-benchmarks.log), executed on `2026-12-08T17:23:33.8169177-03:00` (`AMD Ryzen 7 5800X3D 8C/16T`, Windows 11 Pro `10.0.26300`, High performance plan, `Zig 0.17.1`, `wasmtime 46.0.1`, `-Doptimize=ReleaseFast`, W3C `-Doptimize=ReleaseSafe`) via `pwsh -NoProfile -ExecutionPolicy Bypass -File benchmarks/measure_benchmarks.ps1` and deterministically consolidated by `benchmarks/generate_results_json.py`.

### Symmetric record (Published before -> Measured now -> Published now)

| Item | What was published | What was measured on 2026-12-08 | What is published now |
|---|---|---|---|
| Loop 1M — Pure Interpreter | `90.637 ms` IQM (`Min 89.219`, `Med 90.102`) | `n=5 x 15`: median of the IQMs `125.222 ms` (`122.685–139.073 ms`, spread `16.388 ms`) | `125.222 ms` IQM med (`122.685–139.073 ms`) |
| Loop 1M — Interpreter + Fuel | `91.432 ms` IQM (`Min 90.464`, `Med 91.344`) | `n=5 x 15`: median `126.772 ms` (`124.755–134.607 ms`, spread `9.852 ms`) | `126.772 ms` IQM med (`124.755–134.607 ms`) |
| Loop 1M — Interpreter + Epoch | `94.078 ms` IQM (`Min 90.595`, `Med 93.642`) | `n=5 x 15`: median `122.836 ms` (`119.930–126.809 ms`, spread `6.879 ms`) | `122.836 ms` IQM med (`119.930–126.809 ms`) |
| Loop 1M — JIT Tier-1 Baseline | `0.929 ms` IQM (`Min 0.907`, `Med 0.920`) | `n=5 x 15`: median `6.956 ms` (`6.810–7.183 ms`, min-of-mins `6.025 ms`, spread `0.373 ms`); regression explained by the inline PGO `lock add` (`call_bridge.zig:629`, `emit_conv.zig:9-67`) | `6.956 ms` IQM med (`6.810–7.183 ms`), with a note on the PGO root cause |
| Loop 1M — JIT Tier-2 Optimizing | `0.934 ms` IQM (`Min 0.904`, `Med 0.925`) | `n=5 x 15`: median `6.032 ms` (`5.938–6.564 ms`, min-of-mins `5.816 ms`, spread `0.626 ms`) | `6.032 ms` IQM med (`5.938–6.564 ms`), with a note on the PGO root cause |
| Loop 1M — Wasmtime 46.0.1 | `~0.283 ms` marginal (`~33.0 ms` 1M / `~61.1 ms` 100M) | `n=15` each: `1M` med `42.283 ms` (`37.304–49.791 ms`), `100M` med `75.602 ms` (`62.620–87.654 ms`), marginal `0.337 ms/1M` | `0.337 ms/1M` marginal (`42.283 ms` 1M / `75.602 ms` 100M) |
| Loop 1M — Native C (`zig cc -O3`) | `0.226 ms` avg (`Min 0.225 ms`) | Dead loop without a barrier: `0.000 ms` (elided); with a register barrier: `0.240 ms` IQM (`0.225–0.497 ms`, med `0.229 ms`) | Both reported explicitly (`0.240 ms` register loop / `0.000 ms` elided) |
| Heavy 50M WASM loop (`heavy-bench`) | `45.81 ms` (`1,091.50 M iters/s`) | `n=3`: median `346.31 ms` (`332.25–352.83 ms`), `144.38 M iters/sec` (`141.71–150.49`) | `346.31 ms` med (`144.38 M iters/s`) |
| Heavy TLAB GC 100k (`heavy-bench`) | Not published in `BENCHMARKS.md` | `n=3`: median `5.31 ms` (`5.22–5.67 ms`), `18.84M obj/sec` | `5.31 ms` med (`18.84M obj/sec`) |
| `cold-startup-bench` (>10 MiB / 3,874 funcs) | `0.0202 ms` (`20.2 us`, wrong attribution) | `n=5`: median `151.095 ms` (`146.092–153.709 ms`, spread `7.617 ms`) | `151.095 ms` med (`146.092–153.709 ms`) |
| `edge-bench` 41 B Cold Start | `22.39 us/inst` (`44,656.81 ops/s`) | `n=3`: median `28.45 us/inst` (`26.68–29.32 us`), `35,145.68 ops/sec` | `28.45 us/inst` med (`26.68–29.32 us`) |
| `edge-bench` 41 B JIT Compile | `14.40 us/func` (`69,449.27 func/s`) | `n=3`: median `46.93 us/func` (`25.17–48.01 us`), `21,308.79 func/s` | `46.93 us/func` med (`25.17–48.01 us`) |
| `edge-bench` RSS 1,000 instances | `8.46 KB` struct / `73,928 KB` (`73.93 KB/inst`) | `n=3`: `8.46 KB` struct / median `74,004 KB` (`73,992–74,008 KB`, `74.00 KB/inst`) | `8.46 KB` struct / `74,004 KB` (`74.00 KB/inst`) |
| `edge-bench` Epoch preemption | `40.85 us` | `n=3`: median `42.92 us` (`42.59–43.55 us`) | `42.92 us` med (`42.59–43.55 us`) |
| `unbiased-bench` Cold Start / CLI | `1,108.50 us` in-proc / `26.70–30.80 ms` vs `41.04–43.00 ms` (`~1.4–1.5x` CLI) | `n=5`: `1,256.00 us` in-proc; `zygos run` `58.11 ms` vs `wasmtime run` `51.49 ms` (Wasmtime won 4/5); `_start` `55.36 ms` vs `55.45 ms` | `1,256.00 us` in-proc; CLI `58.11 vs 51.49 ms` (Test 1) / `55.36 vs 55.45 ms` (`_start`) |
| `unbiased-bench` JIT / GC / 10k | `3,309.30 us` JIT / `3.17 ms` GC / `10.75 ms` 10k | `n=5`: `12,833.70 us` JIT / `2.72 ms` GC (`18.36M obj/s`) / `12.52 ms` 10k | Measured values + dispersion published |
| Sightglass Shootout (`ackermann`, `fib2`, `matrix`) | `70.708 / 1,058.243 / 1,069.560 ms` (interpreter mode without `--jit`) | `n=3` with `--jit`: `3.197 / 16.942 / 1,725.218 ms` (RSS `6,820–7,236 KB`) | Real values in `--jit` mode, with the earlier mode clarified |
| Binary sizes (`ReleaseFast`) | `~1.2 MB` DLL, `~3.6 MB` (`3,769,856` B) CLI, `~2 MB` static lib | `zygos.dll`: `2,039,808 B` (`1.945 MiB`); `zygos.exe`: `5,744,128 B` (`5.478 MiB`); `zygos_static.lib`: `10,322,348 B` (`9.844 MiB`); `zygos_freestanding.wasm`: `16,852 B` (Windows x64 ReleaseFast snapshot from 2026-12-08-benchmarks.log; zygos_freestanding.wasm built via freestanding-wasm in ReleaseSmall) | Exact measured sizes recorded in `README.md` and `BENCHMARKS.md` |
| WASI Preview 1 | `"Complete Preview 1 implementation"` / `"Yes (VFS, Clocks, Std.Io)"` | `18` syscalls registered under `wasi_snapshot_preview1` in `src/wasi.zig:175-226` | `"WASI Preview 1 (Partial)"` — 18 syscalls listed |
| DLPack v0.8 | `"PyTorch/NumPy compatible DLPack v0.8"` | `0` occurrences in `src/**/*.zig` (only in binding tests) | Claim removed from `README.md`; recorded as an open item |
| Unmeasured count tables in `README.md` | `64-thread` / `640k CAS`, per-file count table (`basic_test: 3`, `dwarf_test: 30`, `50,000+` fuzz) | Not measured in this wave (old, stale numbers per Section 7.2.4) | Removed from `README.md`; kept the W3C counts (`19,236/19,236` across `97` manifests, measured) and the commands |
| W3C Official Spec (`test-w3c-spec`) | `19,236 / 19,236` (`798` skips, `97` manifests) | Confirmed without cache (`ReleaseSafe`): `19,236 / 19,236`, `0` failures, `798` skips, `39` module load/inst errors, `97` manifests | Kept with the wave's command, environment, date and raw log |

---

## [0.1.0-dev] - Unreleased (Pre-Release Initial Milestone)

### Added

ZYGOS is under active development; this entry summarizes what the independent audit has verified as implemented and connected so far. The project's 859-item master plan is the full ambition; the verified count is in the README status note.

- WebAssembly core engine: interpreter plus a two-tier JIT (baseline and optimizing), with SIMD v128, threads, memory64, multi-memory, GC and WasmFX stack switching.
- Component Model support (canonical ABI lift/lower and the subset exercised by the test suite).
- WASI Preview 1 (partial: 18 syscalls) and WASI-NN.
- Optional Tier-3 LLVM AOT backend, enabled at build time.
- Developer tooling: GDB RSP debug server, a DWARF parser, snapshots with copy-on-write, and an OCI command surface.
- Official W3C spec testsuite runner (19,236 / 19,236 executed assertions passing across 97 manifests at the time of the 2026-12-08 audit; 19,301 assertions measured on 2026-12-12).
- C ABI public header (zygos.h) with a semver compatibility query (zygos_version()).
