#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${PROJECT_ROOT}"

QEMU_BIN="${QEMU_AARCH64_BE:-}"
if [ -z "${QEMU_BIN}" ]; then
    if command -v qemu-aarch64_be >/dev/null 2>&1; then
        QEMU_BIN="$(command -v qemu-aarch64_be)"
    elif command -v qemu-aarch64_be-static >/dev/null 2>&1; then
        QEMU_BIN="$(command -v qemu-aarch64_be-static)"
    else
        echo "[ERROR] qemu-aarch64_be not found in PATH (set QEMU_AARCH64_BE or install qemu-user)."
        exit 1
    fi
fi

QEMU_DIR="$(dirname "${QEMU_BIN}")"
export PATH="${QEMU_DIR}:${PATH}"

CACHE_DIR="${ZYGOS_AARCH64_BE_CACHE:-.zig-cache-aarch64-be}"
PREFIX_DIR="${ZYGOS_AARCH64_BE_PREFIX:-zig-out-aarch64-be}"

echo "[INFO] Using QEMU: $("${QEMU_BIN}" --version | head -n1)"
echo "[INFO] Building aarch64_be-linux-musl artifacts (ReleaseSafe)..."
zig build -Dtarget=aarch64_be-linux-musl -Doptimize=ReleaseSafe \
    --cache-dir "${CACHE_DIR}" --prefix "${PREFIX_DIR}" --summary all

SPEC_BIN="${PREFIX_DIR}/bin/spec_runner"
if [ ! -x "${SPEC_BIN}" ]; then
    echo "[ERROR] Expected spec_runner at ${SPEC_BIN}"
    exit 1
fi

echo "[INFO] Running targeted W3C spec manifests under qemu-aarch64_be..."
MANIFESTS=(
    "endianness.wast.json"
    "load.wast.json"
    "store.wast.json"
    "memory.wast.json"
    "memory_trap.wast.json"
    "memory_size.wast.json"
)
for manifest in "${MANIFESTS[@]}"; do
    echo "[RUN] spec_runner tests/w3c_official_spec/${manifest}"
    "${QEMU_BIN}" "${SPEC_BIN}" "tests/w3c_official_spec/${manifest}"
done

echo "[INFO] Running endianness, bounds fallback, and atomic stress tests under qemu-aarch64_be..."
zig build -Dtarget=aarch64_be-linux-musl -Doptimize=ReleaseSafe -fqemu \
    --cache-dir "${CACHE_DIR}" endianness-regression-test --summary all
zig build -Dtarget=aarch64_be-linux-musl -Doptimize=ReleaseSafe -fqemu \
    --cache-dir "${CACHE_DIR}" bounds-check-fallback-test --summary all
zig build -Dtarget=aarch64_be-linux-musl -Doptimize=ReleaseSafe -fqemu \
    --cache-dir "${CACHE_DIR}" atomic-contention-test --summary all

echo "[PASS] aarch64_be-linux-musl targeted verification passed under qemu-aarch64_be."
