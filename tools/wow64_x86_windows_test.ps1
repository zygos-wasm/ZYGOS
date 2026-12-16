Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$ProjectRoot = Split-Path -Parent $ScriptDir
Set-Location $ProjectRoot

$CacheDir = if ($env:ZYGOS_X86_WIN_CACHE) { $env:ZYGOS_X86_WIN_CACHE } else { '.zig-cache-x86-win' }
$PrefixDir = if ($env:ZYGOS_X86_WIN_PREFIX) { $env:ZYGOS_X86_WIN_PREFIX } else { 'zig-out-x86-win' }

$swTotal = [System.Diagnostics.Stopwatch]::StartNew()

Write-Output "[INFO] Building x86-windows-gnu artifacts (pure-interpreter, ReleaseSafe)..."
$swBuild = [System.Diagnostics.Stopwatch]::StartNew()
& zig build -Dtarget=x86-windows-gnu -Dpure-interpreter=true -Doptimize=ReleaseSafe `
    --cache-dir $CacheDir --prefix $PrefixDir --summary all
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
$swBuild.Stop()

Write-Output "[INFO] Verifying PE32 (IA-32) headers..."
$bins = @(
    (Join-Path $PrefixDir 'bin\spec_runner.exe'),
    (Join-Path $PrefixDir 'bin\zygos.exe'),
    (Join-Path $PrefixDir 'bin\ffi_test.exe'),
    (Join-Path $PrefixDir 'bin\wasm_c_api_test.exe')
)
foreach ($bin in $bins) {
    if (-not (Test-Path $bin)) {
        Write-Error "[ERROR] Missing expected PE32 artifact: $bin"
        exit 1
    }
    $bytes = [System.IO.File]::ReadAllBytes($bin)
    $peOff = [BitConverter]::ToInt32($bytes, 0x3C)
    $machine = [BitConverter]::ToUInt16($bytes, $peOff + 4)
    $optMagic = [BitConverter]::ToUInt16($bytes, $peOff + 24)
    Write-Output ("  {0}: Machine=0x{1:X4} OptMagic=0x{2:X4}" -f $bin, $machine, $optMagic)
    if ($machine -ne 0x014C -or $optMagic -ne 0x010B) {
        Write-Error "[ERROR] $bin is not a PE32 (i386) binary"
        exit 1
    }
}

Write-Output "[INFO] Running native WoW64 CLI, FFI, and wasm-c-api checks..."
$swBin = [System.Diagnostics.Stopwatch]::StartNew()
& (Join-Path $PrefixDir 'bin\zygos.exe') --version
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
& (Join-Path $PrefixDir 'bin\ffi_test.exe')
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
& (Join-Path $PrefixDir 'bin\wasm_c_api_test.exe')
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
$swBin.Stop()

Write-Output "[INFO] Running targeted W3C spec manifests under WoW64..."
$swSpec = [System.Diagnostics.Stopwatch]::StartNew()
$specBin = Join-Path $PrefixDir 'bin\spec_runner.exe'
$manifests = @(
    'endianness.wast.json',
    'load.wast.json',
    'store.wast.json',
    'memory.wast.json',
    'memory_trap.wast.json',
    'memory_size.wast.json',
    'traps.wast.json'
)
foreach ($m in $manifests) {
    $path = Join-Path 'tests\w3c_official_spec' $m
    Write-Output "[RUN] spec_runner $path"
    & $specBin $path
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}
$swSpec.Stop()

Write-Output "[INFO] Running endianness, bounds fallback, and atomic64 emulation tests under WoW64..."
$swUnit = [System.Diagnostics.Stopwatch]::StartNew()
& zig build -Dtarget=x86-windows-gnu -Dpure-interpreter=true -Doptimize=ReleaseSafe `
    --cache-dir $CacheDir endianness-regression-test bounds-check-fallback-test atomic64-emulation-test --summary all
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
$swUnit.Stop()
$swTotal.Stop()

Write-Output ("[TIMING] build={0:F1}s binaries={1:F1}s spec={2:F1}s unit={3:F1}s total={4:F1}s" -f `
    $swBuild.Elapsed.TotalSeconds, $swBin.Elapsed.TotalSeconds, $swSpec.Elapsed.TotalSeconds, `
    $swUnit.Elapsed.TotalSeconds, $swTotal.Elapsed.TotalSeconds)
Write-Output "[PASS] x86-windows-gnu targeted verification passed under WoW64."
