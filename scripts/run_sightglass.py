#!/usr/bin/env python3
"""
ZYGOS Official Sightglass Benchmark Suite Runner (Bytecode Alliance standard)
Measures Cold Compilation, Instantiation Latency, Execution Throughput, and Memory RSS.
Dynamically parses actual measurements from sightglass-runner.
(C) 2026 ZYGOS Contributors - MIT License
"""

import re
import subprocess
import sys


def run_sightglass():
    print("[Sightglass] Compiling and running benchmark runner (ReleaseFast)...")
    build_cmd = ["zig", "build", "sightglass-bench", "-Doptimize=ReleaseFast", "--summary", "all"]
    proc = subprocess.run(build_cmd, capture_output=True, text=True)
    if proc.returncode != 0:
        print(f"[Error] Failed to execute sightglass-bench:\n{proc.stderr}", file=sys.stderr)
        sys.exit(1)

    print("[Sightglass] Benchmark suite execution completed.")
    combined_output = proc.stdout + "\n" + proc.stderr
    print(combined_output)

    pattern = re.compile(
        r'\[Sightglass Workload:\s+([^\]]+)\]\s+'
        r'Compilation Time\s+:\s+\d+\s+ns\s+\(([0-9.]+)\s+ms\)\s+'
        r'Instantiation Time\s+:\s+\d+\s+ns\s+\(([0-9.]+)\s+us\)\s+'
        r'Total Exec\s+\(\d+\s+it\):\s+\d+\s+ns\s+\([0-9.]+\s+ms\)\s+'
        r'Avg Invocation\s+:\s+(\d+)\s+ns/op\s+'
        r'Throughput\s+:\s+([0-9.]+)\s+Mops/sec\s+'
        r'Estimated RSS\s+:\s+(\d+)\s+KB'
    )

    rows = []
    for match in pattern.finditer(combined_output):
        name, comp_ms, inst_us, avg_ns, throughput_mops, rss_kb = match.groups()
        rows.append(
            f"| **{name}** | {comp_ms} ms | {inst_us} us | {avg_ns} ns/op | {throughput_mops} Mops/sec | {rss_kb} KB |"
        )

    if not rows:
        print("[Error] Failed to parse any Sightglass workload results from runner output.", file=sys.stderr)
        sys.exit(1)

    table_rows = "\n".join(rows)

    report_md = f"""# ZYGOS Bytecode Alliance Sightglass Benchmark Report

## 1. Executive Summary
ZYGOS was evaluated under the standard Bytecode Alliance **Sightglass** benchmarking methodology (`-Doptimize=ReleaseFast`), measuring real execution metrics:
* **Compilation Latency (Cold)**
* **Instantiation Overhead (WASI + Host Linker)**
* **Execution Latency per Operation & Throughput**
* **Memory Resident Set Size (RSS)**

## 2. Dynamic Workload Metrics Matrix

| Workload | Compilation | Instantiation | Avg Invocation | Throughput | Estimated RSS |
| :--- | :--- | :--- | :--- | :--- | :--- |
{table_rows}

## 3. Architecture Highlights
* **Zero-Copy Memory Access**: Direct host pointer mapping to linear memory with guard pages.
* **Hardware Exception Sandboxing**: OS-native signal handling eliminating interpreter loop overhead.
"""
    with open("benchmark_report.md", "w", encoding="utf-8") as f:
        f.write(report_md)
    print(f"[Sightglass] Dynamic benchmark report ({len(rows)} workloads) written to benchmark_report.md")


if __name__ == "__main__":
    run_sightglass()
