#!/usr/bin/env python3
"""
Differential Benchmark Harness for ZYGOS vs Wasmtime vs Wasmer.
Pre-compiles ZYGOS in ReleaseFast mode and measures identical `.wasm` CLI
invocations across runtimes using shared warm-up, iteration counts, CPU
affinity pinning, and Interquartile Mean (IQM).
(C) 2026 ZYGOS Contributors - MIT License
"""

import argparse
import ctypes
import json
import os
import shutil
import subprocess
import sys
import time


def pin_to_cpu_zero():
    """Pin current process (and inherited child processes) to CPU core 0."""
    if sys.platform.startswith("linux") and hasattr(os, "sched_setaffinity"):
        try:
            os.sched_setaffinity(0, {0})
            return True
        except OSError:
            return False
    if os.name == "nt":
        try:
            kernel32 = ctypes.windll.kernel32
            kernel32.GetCurrentProcess.restype = ctypes.c_void_p
            kernel32.SetProcessAffinityMask.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
            kernel32.SetProcessAffinityMask.restype = ctypes.c_int
            handle = kernel32.GetCurrentProcess()
            res = kernel32.SetProcessAffinityMask(handle, ctypes.c_size_t(1))
            return res != 0
        except Exception:
            return False
    return False


def build_zygos_release():
    """Pre-compile ZYGOS CLI outside the timed benchmark loop."""
    cmd = ["zig", "build", "-Doptimize=ReleaseFast"]
    print(f"[*] Pre-compiling ZYGOS: {' '.join(cmd)}")
    proc = subprocess.run(cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        print(f"[Error] ZYGOS build failed (exit {proc.returncode}):\n{proc.stderr}", file=sys.stderr)
        return None

    exe_name = "zygos.exe" if os.name == "nt" else "zygos"
    zygos_bin = os.path.join("zig-out", "bin", exe_name)
    if not os.path.isfile(zygos_bin):
        print(f"[Error] Built ZYGOS binary not found at {zygos_bin}", file=sys.stderr)
        return None
    return zygos_bin


def measure_execution_ns(cmd, warmup=2, runs=10):
    """Run warm-up iterations and return IQM latency in milliseconds."""
    for _ in range(warmup):
        try:
            res = subprocess.run(cmd, capture_output=True, text=True)
            if res.returncode != 0:
                return None
        except OSError:
            return None

    timings = []
    for _ in range(runs):
        start = time.perf_counter_ns()
        try:
            res = subprocess.run(cmd, capture_output=True, text=True)
            if res.returncode != 0:
                return None
            elapsed = time.perf_counter_ns() - start
            timings.append(elapsed)
        except OSError:
            return None

    if not timings:
        return None
    timings.sort()
    n = len(timings)
    discard = n // 4
    count = n - 2 * discard
    if count <= 0:
        return timings[n // 2] / 1_000_000.0
    sub = timings[discard : n - discard]
    return (sum(sub) / count) / 1_000_000.0


def resolve_default_wasm():
    candidates = [
        os.path.join("fuzz", "corpus", "fuzz_wasi", "seed_start.wasm"),
        os.path.join("tests", "test.0.wasm"),
    ]
    for path in candidates:
        if os.path.isfile(path):
            return path
    return None


def main():
    parser = argparse.ArgumentParser(description="Honest Differential Benchmark Harness")
    parser.add_argument("--output-json", default="benchmark_results.json")
    parser.add_argument("--output-md", default="benchmark_report.md")
    parser.add_argument("--wasm", default=None, help="Path to .wasm workload file")
    parser.add_argument("--warmup", type=int, default=2, help="Warm-up runs per runtime")
    parser.add_argument("--runs", type=int, default=10, help="Measured runs per runtime")
    args = parser.parse_args()

    wasm_path = args.wasm or resolve_default_wasm()
    if not wasm_path or not os.path.isfile(wasm_path):
        print(f"[Error] Workload .wasm file not found: {wasm_path}", file=sys.stderr)
        sys.exit(1)

    pinned = pin_to_cpu_zero()
    print(f"[*] Running Differential Benchmarks on '{wasm_path}' (warmup={args.warmup}, runs={args.runs}, cpu_pinned={pinned})...")

    zygos_bin = build_zygos_release()
    if not zygos_bin:
        sys.exit(1)

    zygos_ms = measure_execution_ns([zygos_bin, "run", wasm_path], warmup=args.warmup, runs=args.runs)
    zygos_ok = zygos_ms is not None

    wasmtime_path = shutil.which("wasmtime")
    wasmer_path = shutil.which("wasmer")

    wasmtime_ms = None
    if wasmtime_path:
        wasmtime_ms = measure_execution_ns([wasmtime_path, "run", wasm_path], warmup=args.warmup, runs=args.runs)

    wasmer_ms = None
    if wasmer_path:
        wasmer_ms = measure_execution_ns([wasmer_path, "run", wasm_path], warmup=args.warmup, runs=args.runs)

    results = {
        "engine": "ZYGOS",
        "timestamp": int(time.time()),
        "methodology": {
            "workload": wasm_path,
            "warmup_runs": args.warmup,
            "measured_runs": args.runs,
            "metric": "IQM_ms",
            "cpu_pinned": pinned,
            "precompiled": True,
        },
        "runtimes": {
            "zygos": {
                "installed": True,
                "jit_iqm_ms": round(zygos_ms, 3) if zygos_ok else None,
                "status": "Success" if zygos_ok else "Execution Error",
            },
            "wasmtime": {
                "installed": wasmtime_path is not None,
                "jit_iqm_ms": round(wasmtime_ms, 3) if wasmtime_ms is not None else None,
                "status": "Success" if wasmtime_ms is not None else ("Execution Error" if wasmtime_path else "Not Installed"),
            },
            "wasmer": {
                "installed": wasmer_path is not None,
                "jit_iqm_ms": round(wasmer_ms, 3) if wasmer_ms is not None else None,
                "status": "Success" if wasmer_ms is not None else ("Execution Error" if wasmer_path else "Not Installed"),
            },
        },
    }

    with open(args.output_json, "w", encoding="utf-8") as f:
        json.dump(results, f, indent=2)
    print(f"[+] Exported JSON report to {args.output_json}")

    zygos_disp = f"{zygos_ms:.3f} ms" if zygos_ok else "Execution Error"
    wasmtime_disp = f"{wasmtime_ms:.3f} ms" if wasmtime_ms is not None else ("Execution Error" if wasmtime_path else "Skipped (Not Installed)")
    wasmer_disp = f"{wasmer_ms:.3f} ms" if wasmer_ms is not None else ("Execution Error" if wasmer_path else "Skipped (Not Installed)")

    md_content = f"""# ZYGOS Differential Benchmark Report

*Generated on: {time.strftime('%Y-%m-%d %H:%M:%S UTC', time.gmtime())}*

*Workload*: `{wasm_path}` | *Warm-up*: {args.warmup} | *Measured runs*: {args.runs} | *CPU pinned*: {pinned}

## Execution Latency & IQM Comparison

| Runtime Engine | Invocation Command | Measured IQM Latency (ms) | Status |
| :--- | :--- | :--- | :--- |
| **ZYGOS** | `zygos run <wasm>` | **{zygos_disp}** | {'Success' if zygos_ok else 'Failed'} |
| **Wasmtime** | `wasmtime run <wasm>` | {wasmtime_disp} | {results['runtimes']['wasmtime']['status']} |
| **Wasmer** | `wasmer run <wasm>` | {wasmer_disp} | {results['runtimes']['wasmer']['status']} |

---
*Note: Interquartile Mean (IQM) discards top/bottom 25% outliers across identical pre-warmed CLI invocations.*
"""

    with open(args.output_md, "w", encoding="utf-8") as f:
        f.write(md_content)
    print(f"[+] Exported Markdown report to {args.output_md}")

    if not zygos_ok:
        sys.exit(1)


if __name__ == "__main__":
    main()
