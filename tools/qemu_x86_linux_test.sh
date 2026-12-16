#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"

QEMU_BIN="${QEMU_I386:-}"
if [ -z "${QEMU_BIN}" ]; then
    if command -v qemu-i386 >/dev/null 2>&1; then
        QEMU_BIN="$(command -v qemu-i386)"
    elif command -v qemu-i386-static >/dev/null 2>&1; then
        QEMU_BIN="$(command -v qemu-i386-static)"
    else
        echo "[ERROR] qemu-i386 not found in PATH (set QEMU_I386 or install qemu-user)."
        exit 1
    fi
fi

QEMU_DIR="$(dirname "${QEMU_BIN}")"
export PATH="${QEMU_DIR}:${HOME}/.local/bin:${PATH}"

CACHE_DIR="${ZYGOS_X86_LINUX_CACHE:-.zig-cache-x86-linux}"
PREFIX_DIR="${ZYGOS_X86_LINUX_PREFIX:-zig-out-x86-linux}"

T_START=$(date +%s)
echo "[INFO] Using QEMU: $("${QEMU_BIN}" --version | head -n1)"
echo "[INFO] Building x86-linux-musl artifacts (pure-interpreter, ReleaseSafe)..."
T_BUILD_START=$(date +%s)
zig build -Dtarget=x86-linux-musl -Dpure-interpreter=true -Doptimize=ReleaseSafe \
    --cache-dir "${CACHE_DIR}" --prefix "${PREFIX_DIR}" --summary all
T_BUILD_END=$(date +%s)

SPEC_BIN="${PREFIX_DIR}/bin/spec_runner"
if [ ! -x "${SPEC_BIN}" ]; then
    echo "[ERROR] Expected spec_runner at ${SPEC_BIN}"
    exit 1
fi

echo "[INFO] Running targeted W3C spec manifests under qemu-i386..."
T_SPEC_START=$(date +%s)
MANIFESTS=(
    "endianness.wast.json"
    "load.wast.json"
    "store.wast.json"
    "memory.wast.json"
    "memory_trap.wast.json"
    "memory_size.wast.json"
    "traps.wast.json"
)
for manifest in "${MANIFESTS[@]}"; do
    echo "[RUN] spec_runner tests/w3c_official_spec/${manifest}"
    "${QEMU_BIN}" "${SPEC_BIN}" "tests/w3c_official_spec/${manifest}"
done
T_SPEC_END=$(date +%s)

echo "[INFO] Running endianness, bounds fallback, and atomic64 emulation tests under qemu-i386..."
T_UNIT_START=$(date +%s)
zig build -Dtarget=x86-linux-musl -Dpure-interpreter=true -Doptimize=ReleaseSafe -fqemu \
    --cache-dir "${CACHE_DIR}" endianness-regression-test --summary all
zig build -Dtarget=x86-linux-musl -Dpure-interpreter=true -Doptimize=ReleaseSafe -fqemu \
    --cache-dir "${CACHE_DIR}" bounds-check-fallback-test --summary all
zig build -Dtarget=x86-linux-musl -Dpure-interpreter=true -Doptimize=ReleaseSafe -fqemu \
    --cache-dir "${CACHE_DIR}" atomic64-emulation-test --summary all
T_UNIT_END=$(date +%s)

echo "[TIMING] build=$((T_BUILD_END - T_BUILD_START))s spec=$((T_SPEC_END - T_SPEC_START))s unit=$((T_UNIT_END - T_UNIT_START))s total=$((T_UNIT_END - T_START))s"
echo "[PASS] x86-linux-musl targeted verification passed under qemu-i386."
