$ErrorActionPreference = "Stop"
New-Item -ItemType Directory -Force -Path "benchmarks\logs" | Out-Null
$log = "benchmarks\logs\2026-12-08-onda2.log"

$wasmBytes = [byte[]]@(
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x01, 0x7F, 0x00,
    0x03, 0x02, 0x01, 0x00,
    0x07, 0x09, 0x01, 0x05, 0x62, 0x65, 0x6E, 0x63, 0x68, 0x00, 0x00,
    0x0A, 0x10, 0x01, 0x0E, 0x00,
    0x03, 0x40,
    0x20, 0x00,
    0x41, 0x01,
    0x6B,
    0x22, 0x00,
    0x0D, 0x00,
    0x0B, 0x0B
)
[System.IO.File]::WriteAllBytes((Join-Path $PWD "benchmarks\bench_loop_1m.wasm"), $wasmBytes)

"=== ZYGOS ONDA 2 RAW BENCHMARK LOG ===" | Set-Content -Encoding UTF8 $log
"Date: $(Get-Date -Format 'o')" | Add-Content -Encoding UTF8 $log
"Zig: $(zig version)" | Add-Content -Encoding UTF8 $log
"Wasmtime: $(wasmtime --version)" | Add-Content -Encoding UTF8 $log
"PowerPlan: $(powercfg /getactivescheme)" | Add-Content -Encoding UTF8 $log
$cpu = Get-CimInstance Win32_Processor
$os = Get-CimInstance Win32_OperatingSystem
"CPU: $($cpu.Name.Trim()) ($($cpu.NumberOfCores)C/$($cpu.NumberOfLogicalProcessors)T)" | Add-Content -Encoding UTF8 $log
"OS: $($os.Caption) $($os.Version) $($os.OSArchitecture)" | Add-Content -Encoding UTF8 $log

"`n=== BUILD (ReleaseFast) & BINARY SIZES (zig build -Doptimize=ReleaseFast) ===" | Add-Content -Encoding UTF8 $log
zig build -Doptimize=ReleaseFast --summary all *>> $log
Get-Item zig-out\bin\zygos.dll, zig-out\bin\zygos.exe, zig-out\lib\zygos_static.lib, zig-out\lib\zygos.lib, zig-out\bin\zygos_freestanding.wasm | ForEach-Object {
    "$($_.FullName): $($_.Length) bytes | $([math]::Round($_.Length / 1048576, 3)) MiB | $([math]::Round($_.Length / 1000000, 3)) MB"
} | Add-Content -Encoding UTF8 $log

"`n=== WASI P1, DLPACK & W3C MANIFEST VERIFICATION ===" | Add-Content -Encoding UTF8 $log
$wasiCount = (Select-String -Path src\wasi.zig -Pattern 'wasi_snapshot_preview1').Count
$dlpackSrc = (Get-ChildItem src -Recurse -Filter *.zig | Select-String -Pattern 'dlpack' -CaseSensitive:$false).Count
$w3cManifests = (Get-ChildItem tests\w3c_official_spec -Recurse -Filter *.wast.json).Count
"wasi_snapshot_preview1_syscalls=$wasiCount" | Add-Content -Encoding UTF8 $log
"dlpack_occurrences_in_src=$dlpackSrc" | Add-Content -Encoding UTF8 $log
"w3c_spec_manifests=$w3cManifests" | Add-Content -Encoding UTF8 $log

"`n=== 1M TIGHT LOOP BENCHMARK (5 runs x 15 iters each, zig-out/bin/benchmark.exe --json) ===" | Add-Content -Encoding UTF8 $log
foreach ($r in 1..5) {
    "--- BENCH_JSON_RUN $r/5 ---" | Add-Content -Encoding UTF8 $log
    .\zig-out\bin\benchmark.exe --json | Add-Content -Encoding UTF8 $log
}

"`n=== NATIVE C BASELINE (zig cc -O3 benchmarks/native_loop.c) ===" | Add-Content -Encoding UTF8 $log
zig cc -O3 benchmarks\native_loop.c -o "$env:TEMP\zygos_native_loop.exe"
& "$env:TEMP\zygos_native_loop.exe" | Add-Content -Encoding UTF8 $log
Remove-Item "$env:TEMP\zygos_native_loop.*" -ErrorAction SilentlyContinue

"`n=== WASMTIME 46.0.1 1M vs 100M LOOP REFERENCE (15 runs each, CLI wall-clock) ===" | Add-Content -Encoding UTF8 $log
& wasmtime run --invoke bench benchmarks\bench_loop_1m.wasm 1000000 | Out-Null
$wt1m = @()
foreach ($i in 1..15) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    & wasmtime run --invoke bench benchmarks\bench_loop_1m.wasm 1000000 | Out-Null
    $sw.Stop()
    $wt1m += $sw.Elapsed.TotalMilliseconds
}
$wt100m = @()
foreach ($i in 1..15) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    & wasmtime run --invoke bench benchmarks\bench_loop_1m.wasm 100000000 | Out-Null
    $sw.Stop()
    $wt100m += $sw.Elapsed.TotalMilliseconds
}
$wt1m_s = $wt1m | Sort-Object
$wt100m_s = $wt100m | Sort-Object
$wt1m_med = $wt1m_s[7]
$wt100m_med = $wt100m_s[7]
$wt_marginal = ($wt100m_med - $wt1m_med) / 99.0
"wasmtime_1m_runs_ms=$($wt1m | ForEach-Object { [math]::Round($_,3) } | Join-String -Separator ',')" | Add-Content -Encoding UTF8 $log
"wasmtime_100m_runs_ms=$($wt100m | ForEach-Object { [math]::Round($_,3) } | Join-String -Separator ',')" | Add-Content -Encoding UTF8 $log
"wasmtime_1m_median_ms=$([math]::Round($wt1m_med,3)) min_ms=$([math]::Round($wt1m_s[0],3)) max_ms=$([math]::Round($wt1m_s[14],3))" | Add-Content -Encoding UTF8 $log
"wasmtime_100m_median_ms=$([math]::Round($wt100m_med,3)) min_ms=$([math]::Round($wt100m_s[0],3)) max_ms=$([math]::Round($wt100m_s[14],3))" | Add-Content -Encoding UTF8 $log
"wasmtime_marginal_per_1m_ms=$([math]::Round($wt_marginal,3))" | Add-Content -Encoding UTF8 $log

"`n=== EDGE BENCH (3 runs, zig-out/bin/edge_server_stress_bench.exe) ===" | Add-Content -Encoding UTF8 $log
foreach ($r in 1..3) {
    "--- EDGE_RUN $r/3 ---" | Add-Content -Encoding UTF8 $log
    .\zig-out\bin\edge_server_stress_bench.exe *>> $log
}

"`n=== COLD STARTUP BENCH (>10 MiB, 5 runs, zig-out/bin/cold_startup_bench.exe) ===" | Add-Content -Encoding UTF8 $log
foreach ($r in 1..5) {
    "--- COLD_STARTUP_RUN $r/5 ---" | Add-Content -Encoding UTF8 $log
    .\zig-out\bin\cold_startup_bench.exe *>> $log
}

"`n=== HEAVY BENCH (3 runs, zig-out/bin/heavy_cloud_disadvantage_bench.exe) ===" | Add-Content -Encoding UTF8 $log
foreach ($r in 1..3) {
    "--- HEAVY_RUN $r/3 ---" | Add-Content -Encoding UTF8 $log
    .\zig-out\bin\heavy_cloud_disadvantage_bench.exe *>> $log
}

"`n=== UNBIASED BENCH (5 runs, zig-out/bin/unbiased_realworld_disadvantage_bench.exe) ===" | Add-Content -Encoding UTF8 $log
foreach ($r in 1..5) {
    "--- UNBIASED_RUN $r/5 ---" | Add-Content -Encoding UTF8 $log
    .\zig-out\bin\unbiased_realworld_disadvantage_bench.exe *>> $log
}

"`n=== SIGHTGLASS BENCH (3 runs JIT, zig-out/bin/sightglass-runner.exe --jit) ===" | Add-Content -Encoding UTF8 $log
foreach ($r in 1..3) {
    "--- SIGHTGLASS_JIT_RUN $r/3 ---" | Add-Content -Encoding UTF8 $log
    .\zig-out\bin\sightglass-runner.exe --jit *>> $log
}

"`n=== SIGHTGLASS ADAPTER BENCH (3 runs, zig-out/bin/sightglass-adapter-bench.exe) ===" | Add-Content -Encoding UTF8 $log
foreach ($r in 1..3) {
    "--- SIGHTGLASS_ADAPTER_RUN $r/3 ---" | Add-Content -Encoding UTF8 $log
    .\zig-out\bin\sightglass-adapter-bench.exe *>> $log
}

"`n=== W3C SPEC SUITE (zig build test-w3c-spec -Doptimize=ReleaseSafe --summary all) ===" | Add-Content -Encoding UTF8 $log
$w3cOut = zig build test-w3c-spec -Doptimize=ReleaseSafe --summary all 2>&1 | Out-String
$w3cExit = $LASTEXITCODE
$w3cOut.TrimEnd() | Add-Content -Encoding UTF8 $log
if ($w3cOut -match 'run test cached') {
    "`n--- W3C SPEC DIRECT UN-CACHED RUN (ReleaseSafe binary) ---" | Add-Content -Encoding UTF8 $log
    C:\Python314\python.exe -c '
import glob, os, subprocess, sys
cands = sorted(glob.glob(".zig-cache/o/*/test.exe"), key=lambda p: os.path.getmtime(p), reverse=True)
for p in cands:
    with open(p, "rb") as f:
        if b"W3C OFFICIAL SPECIFICATION SUITE" in f.read():
            print(f"Binary: {p}", flush=True)
            r = subprocess.run([p], capture_output=True, text=True)
            if r.stdout: print(r.stdout.rstrip())
            if r.stderr: print(r.stderr.rstrip())
            sys.exit(r.returncode)
print("ERROR: W3C test binary not found in .zig-cache/o")
sys.exit(1)
' *>> $log
    $w3cExit = $LASTEXITCODE
}
"ONDA2_MEASURE_DONE exit=$w3cExit" | Add-Content -Encoding UTF8 $log
