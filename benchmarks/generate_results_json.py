import json
import re
import statistics
from pathlib import Path


def agg(vals):
    if not vals:
        return None
    s = sorted(vals)
    return {
        "n": len(s),
        "median": round(statistics.median(s), 4),
        "min": round(s[0], 4),
        "max": round(s[-1], 4),
        "spread": round(s[-1] - s[0], 4),
        "samples": [round(x, 4) for x in vals],
    }


def parse_log(log_path: Path):
    text = log_path.read_text(encoding="utf-8-sig")
    lines = text.splitlines()

    meta = {}
    for key in ("Date", "Zig", "Wasmtime", "PowerPlan", "CPU", "OS"):
        m = re.search(rf"^{key}:\s*(.+)$", text, re.MULTILINE)
        if m:
            meta[key.lower()] = m.group(1).strip()

    binary_sizes = {}
    for m in re.finditer(
        r"^.*\\([^\\\s]+):\s+(\d+)\s+bytes\s+\|\s+([\d.]+)\s+MiB\s+\|\s+([\d.]+)\s+MB$",
        text,
        re.MULTILINE,
    ):
        name, b, mib, mb = m.groups()
        binary_sizes[name] = {
            "bytes": int(b),
            "mib": float(mib),
            "mb_decimal": float(mb),
        }

    wasi_syscalls = int(re.search(r"wasi_snapshot_preview1_syscalls=(\d+)", text).group(1))
    dlpack_src = int(re.search(r"dlpack_occurrences_in_src=(\d+)", text).group(1))
    w3c_manifests_m = re.search(r"w3c_spec_manifests=(\d+)", text)
    w3c_manifests = int(w3c_manifests_m.group(1)) if w3c_manifests_m else None

    # Parse 5x benchmark.exe --json blocks
    bench_blocks = re.findall(
        r"--- BENCH_JSON_RUN \d+/\d+ ---\s*(\{.*?\n\})", text, re.DOTALL
    )
    bench_by_name = {}
    bench_meta = {}
    for blk in bench_blocks:
        obj = json.loads(blk)
        bench_meta = {
            "warmup_ms": obj["warmup_ms"],
            "cooldown_ms": obj["cooldown_ms"],
            "runs_per_invoke": obj["runs_per_bench"],
        }
        for entry in obj["benchmarks"]:
            bench_by_name.setdefault(entry["name"], []).append(entry)

    loop_1m = {}
    for name, entries in bench_by_name.items():
        iqm_ms = [e["iqm_ms"] for e in entries]
        min_ms = [e["min_ms"] for e in entries]
        med_ms = [e["median_ms"] for e in entries]
        max_ms = [e["max_ms"] for e in entries]
        loop_1m[name] = {
            "runs_n": len(entries),
            "iters_per_run": bench_meta.get("runs_per_invoke", 15),
            "iqm_across_runs": agg(iqm_ms),
            "min_of_mins_ms": min(min_ms),
            "median_of_medians_ms": round(statistics.median(med_ms), 3),
            "max_of_maxs_ms": max(max_ms),
        }

    # Native C baselines
    native_c = {}
    for label_key, pattern in (
        ("dead_loop_elided", r"Native C \(zig cc -O3, dead-loop elided\)"),
        ("reg_loop_1m", r"Native C \(zig cc -O3, 1M reg loop\)"),
    ):
        m = re.search(
            pattern
            + r"\s*\|\s*IQM:\s*([\d.]+)ms\s*\|\s*Min:\s*([\d.]+)ms\s*\|\s*Med:\s*([\d.]+)ms\s*\|\s*Max:\s*([\d.]+)ms",
            text,
        )
        if m:
            native_c[label_key] = {
                "runs_n": 15,
                "iqm_ms": float(m.group(1)),
                "min_ms": float(m.group(2)),
                "med_ms": float(m.group(3)),
                "max_ms": float(m.group(4)),
            }

    # Wasmtime 46.0.1
    wt_1m_runs = [
        float(x)
        for x in re.search(r"wasmtime_1m_runs_ms=([0-9.,]+)", text).group(1).split(",")
    ]
    wt_100m_runs = [
        float(x)
        for x in re.search(r"wasmtime_100m_runs_ms=([0-9.,]+)", text).group(1).split(",")
    ]
    wt_marg = float(re.search(r"wasmtime_marginal_per_1m_ms=([\d.]+)", text).group(1))
    wasmtime_ref = {
        "cli_1m_ms": agg(wt_1m_runs),
        "cli_100m_ms": agg(wt_100m_runs),
        "marginal_per_1m_ms": wt_marg,
    }

    # Edge bench (3 runs)
    edge_cold_iqm = [float(x) for x in re.findall(r"IQM Instantiation Latency\s*:\s*([\d.]+)\s*us/inst", text)]
    edge_cold_med = [float(x) for x in re.findall(r"Median Instantiation Latency\s*:\s*([\d.]+)\s*us/inst", text)]
    edge_cold_ops = [float(x) for x in re.findall(r"Cold Start Instantiations/sec\s*:\s*([\d.]+)\s*ops/sec", text)]
    edge_meta_kb = [float(x) for x in re.findall(r"Struct Metadata Footprint\s*:\s*([\d.]+)\s*KB/instance", text)]
    edge_rss_tot = [int(x) for x in re.findall(r"OS WorkingSet RSS Delta\s*:\s*(\d+)\s*KB total", text)]
    edge_rss_inst = [float(x) for x in re.findall(r"OS WorkingSet RSS Delta\s*:\s*\d+\s*KB total\s*\(\s*([\d.]+)\s*KB/instance", text)]
    edge_jit_us = [float(x) for x in re.findall(r"Dynamic JIT Compile Latency\s*:\s*([\d.]+)\s*us/func", text)]
    edge_jit_ops = [float(x) for x in re.findall(r"Dynamic JIT Throughput\s*:\s*([\d.]+)\s*functions/sec", text)]
    edge_epoch_us = [float(x) for x in re.findall(r"Actual Preemption Time \(IQM\)\s*:\s*([\d.]+)\s*us", text)]

    edge_bench = {
        "cold_start_41b_iqm_us": agg(edge_cold_iqm),
        "cold_start_41b_med_us": agg(edge_cold_med),
        "cold_start_41b_ops_sec": agg(edge_cold_ops),
        "struct_metadata_kb_per_instance": agg(edge_meta_kb),
        "os_rss_total_kb_1000": agg(edge_rss_tot),
        "os_rss_per_instance_kb_1000": agg(edge_rss_inst),
        "dynamic_jit_41b_iqm_us": agg(edge_jit_us),
        "dynamic_jit_41b_funcs_sec": agg(edge_jit_ops),
        "epoch_preemption_iqm_us": agg(edge_epoch_us),
    }

    # Cold startup (>10 MiB, 5 runs)
    cold_10m_ms = [float(x) for x in re.findall(r"\[Cold Startup Latency\]\s*:\s*([\d.]+)\s*ms", text)]
    cold_10m_hdr = re.search(r"\[Module Size\]\s*:\s*([\d.]+)\s*MiB\s*\((\d+)\s*functions\)", text)
    cold_startup_bench = {
        "module_mib": float(cold_10m_hdr.group(1)) if cold_10m_hdr else 10.0,
        "functions": int(cold_10m_hdr.group(2)) if cold_10m_hdr else 3874,
        "latency_ms": agg(cold_10m_ms),
    }

    # Heavy bench (3 runs)
    heavy_50m_ms = [float(x) for x in re.findall(r"\[ZYGOS WASM Loop\] 50M Iterations Warm Time\s*:\s*([\d.]+)\s*ms", text)]
    heavy_50m_rate = [float(x) for x in re.findall(r"\[ZYGOS WASM Loop\] Measured Iteration Rate\s*:\s*([\d.]+)\s*M iters/sec", text)]
    heavy_gc_ms = [float(x) for x in re.findall(r"\[ZYGOS TLAB GC\] Total Allocation Time\s*:\s*([\d.]+)\s*ms", text)]
    heavy_gc_rate = [float(x) for x in re.findall(r"\[ZYGOS TLAB GC\] Allocation Throughput\s*:\s*([\d.]+)\s*obj/sec", text)]
    heavy_bench = {
        "loop_50m_ms": agg(heavy_50m_ms),
        "loop_50m_m_iters_sec": agg(heavy_50m_rate),
        "tlab_gc_100k_ms": agg(heavy_gc_ms),
        "tlab_gc_100k_obj_sec": agg(heavy_gc_rate),
    }

    # Unbiased bench (5 runs)
    unb_cold_inproc_us = [float(x) for x in re.findall(r"\[ZYGOS In-Process\] Macro Module Cold Start Median\s*:\s*([\d.]+)\s*us/inst", text)]
    unb_cli_zygos_ms = [float(x) for x in re.findall(r"\[ZYGOS CLI Subprocess\] `zygos run` End-to-End\s*:\s*([\d.]+)\s*ms", text)]
    unb_cli_wt_ms = [float(x) for x in re.findall(r"\[WASMTIME CLI Subprocess\] `wasmtime run` End-to-End\s*:\s*([\d.]+)\s*ms", text)]
    unb_jit_inproc_us = [float(x) for x in re.findall(r"\[ZYGOS In-Process JIT\] Single-Pass Compile Median\s*:\s*([\d.]+)\s*us/module", text)]
    unb_wt_compile_ms = [float(x) for x in re.findall(r"\[WASMTIME CLI Compile\] `wasmtime compile` \(incl CLI\)\s*:\s*([\d.]+)\s*ms", text)]
    unb_gc_ms = [float(x) for x in re.findall(r"\[ZYGOS TLAB GC\] Allocation and Sweep Time\s*:\s*([\d.]+)\s*ms", text)]
    unb_gc_rate = [float(x) for x in re.findall(r"\[ZYGOS TLAB GC\] Throughput in Cyclic Graph\s*:\s*([\d.]+)\s*obj/sec", text)]
    unb_exec_inproc_ms = [float(x) for x in re.findall(r"\[ZYGOS In-Process JIT\] Macro Workload \(10k invokes\)\s*:\s*([\d.]+)\s*ms", text)]
    unb_cli_single_zygos_ms = [float(x) for x in re.findall(r"\[ZYGOS CLI Subprocess\] Single `_start` Run\s*:\s*([\d.]+)\s*ms", text)]
    unb_cli_single_wt_ms = [float(x) for x in re.findall(r"\[WASMTIME CLI Subprocess\] Single `_start` Run\s*:\s*([\d.]+)\s*ms", text)]

    unbiased_bench = {
        "macro_module_bytes": 30198,
        "zygos_inproc_cold_us": agg(unb_cold_inproc_us),
        "zygos_cli_run_ms": agg(unb_cli_zygos_ms),
        "wasmtime_cli_run_ms": agg(unb_cli_wt_ms),
        "zygos_inproc_jit_compile_us": agg(unb_jit_inproc_us),
        "wasmtime_cli_compile_ms": agg(unb_wt_compile_ms),
        "gc_cyclic_50k_ms": agg(unb_gc_ms),
        "gc_cyclic_50k_obj_sec": agg(unb_gc_rate),
        "zygos_inproc_10k_exec_ms": agg(unb_exec_inproc_ms),
        "zygos_cli_single_start_ms": agg(unb_cli_single_zygos_ms),
        "wasmtime_cli_single_start_ms": agg(unb_cli_single_wt_ms),
    }

    # Sightglass runner (3 runs JIT)
    sg_workloads = {}
    for wname in ("shootout-ackermann(3,1)", "shootout-fib2(15)", "shootout-matrix(12x12)"):
        pat = (
            re.escape(f"[Sightglass Workload: {wname} (JIT)]")
            + r"\s+Compilation Time\s*:\s*\d+\s*ns\s*\(([\d.]+)\s*ms\)"
            + r"\s+Instantiation Time\s*:\s*\d+\s*ns\s*\(([\d.]+)\s*us\)"
            + r"\s+Total Exec \(1000 it\):\s*\d+\s*ns\s*\(([\d.]+)\s*ms\)"
            + r"\s+Avg Invocation\s*:\s*(\d+)\s*ns/op"
            + r".*?Estimated RSS\s*:\s*(\d+)\s*KB"
        )
        matches = re.findall(pat, text, re.DOTALL)
        sg_workloads[wname] = {
            "compile_ms": agg([float(m[0]) for m in matches]),
            "instantiate_us": agg([float(m[1]) for m in matches]),
            "total_exec_1000_ms": agg([float(m[2]) for m in matches]),
            "avg_ns_per_op": agg([float(m[3]) for m in matches]),
            "estimated_rss_kb": agg([float(m[4]) for m in matches]),
        }

    # Sightglass adapter (3 runs)
    sga_startup = [float(x) for x in re.findall(r"Startup Latency:\s*([\d.]+)\s*micros", text)]
    sga_tput = [int(x) for x in re.findall(r"Throughput \(JIT\):\s*(\d+)\s*ops/sec", text)]
    sga_foot = [int(x) for x in re.findall(r"Measured Footprint:\s*(\d+)\s*bytes", text)]
    sightglass_adapter = {
        "startup_latency_us": agg(sga_startup),
        "throughput_ops_sec": agg(sga_tput),
        "measured_footprint_bytes": agg(sga_foot),
    }

    # W3C Conformance
    w3c_exec = int(re.search(r"Total Spec Assertions Executed\s*:\s*(\d+)", text).group(1))
    w3c_pass = int(re.search(r"Passed Assertions\s*:\s*(\d+)", text).group(1))
    w3c_fail = int(re.search(r"Failed Assertions\s*:\s*(\d+)", text).group(1))
    w3c_skip_m = re.search(
        r"Skipped \(unsupported by runner\):\s*(\d+)\s*\(text/\.wat=(\d+),\s*uninstantiated-module=(\d+),\s*Wasm3-values=(\d+)\)",
        text,
    )
    w3c_load_err = int(re.search(r"Module Load/Instantiate Errors\s*:\s*(\d+)", text).group(1))
    w3c_rate = float(re.search(r"W3C Spec Conformance Rate:\s*([\d.]+)%", text).group(1))

    return {
        "engine": "ZYGOS",
        "wave": "Benchmark run 2026-12-08",
        "provenance": {
            "command": "pwsh -NoProfile -ExecutionPolicy Bypass -File benchmarks/measure_benchmarks.ps1",
            "raw_log": "benchmarks/logs/2026-12-08-benchmarks.log",
            "measured_at": meta.get("date"),
            "build_mode": "ReleaseFast (W3C spec runner: ReleaseSafe)",
            "environment": {
                "cpu": meta.get("cpu"),
                "os": meta.get("os"),
                "power_plan": meta.get("powerplan"),
                "zig": meta.get("zig"),
                "wasmtime": meta.get("wasmtime"),
            },
        },
        "artifacts_releasefast": binary_sizes,
        "capability_counts": {
            "wasi_snapshot_preview1_syscalls": wasi_syscalls,
            "dlpack_occurrences_in_src": dlpack_src,
            "w3c_spec_manifests": w3c_manifests,
        },
        "benchmarks": {
            "loop_1m_zig_bench": loop_1m,
            "loop_1m_native_c": native_c,
            "loop_wasmtime_46_0_1": wasmtime_ref,
            "edge_server": edge_bench,
            "cold_startup_10mib": cold_startup_bench,
            "heavy_cloud": heavy_bench,
            "unbiased_macro": unbiased_bench,
            "sightglass_jit": sg_workloads,
            "sightglass_adapter": sightglass_adapter,
        },
        "w3c_conformance": {
            "manifests": w3c_manifests,
            "executed": w3c_exec,
            "passed": w3c_pass,
            "failed": w3c_fail,
            "skipped_total": int(w3c_skip_m.group(1)),
            "skipped_text_wat": int(w3c_skip_m.group(2)),
            "skipped_uninstantiated_module": int(w3c_skip_m.group(3)),
            "skipped_unsupported_values": int(w3c_skip_m.group(4)),
            "module_load_instantiate_errors": w3c_load_err,
            "rate_pct": w3c_rate,
        },
    }


def main():
    log_path = Path("benchmarks/logs/2026-12-08-benchmarks.log")
    out_path = Path("benchmark_results.json")
    data = parse_log(log_path)
    out_path.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    print(f"Generated {out_path} from {log_path}")


if __name__ == "__main__":
    main()
