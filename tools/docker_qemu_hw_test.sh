#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CACHE_DIR="${ZYGOS_QEMU_CACHE_DIR:-/tmp/zygos-qemu-hw-cache}"
IMAGE_NAME="zygos-qemu-hw:latest"
REBUILD_IMAGE=0
WITH_UNIKERNELS=0

for arg in "$@"; do
    case "${arg}" in
        --rebuild) REBUILD_IMAGE=1 ;;
        --unikernels) WITH_UNIKERNELS=1 ;;
        *)
            echo "Usage: $0 [--rebuild] [--unikernels]"
            exit 2
            ;;
    esac
done

if [ -x "/mnt/c/Program Files/Docker/Docker/resources/bin/docker.exe" ] && "/mnt/c/Program Files/Docker/Docker/resources/bin/docker.exe" info >/dev/null 2>&1; then
    DOCKER_BIN="/mnt/c/Program Files/Docker/Docker/resources/bin/docker.exe"
elif command -v docker.exe >/dev/null 2>&1 && docker.exe info >/dev/null 2>&1; then
    DOCKER_BIN="docker.exe"
elif command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    DOCKER_BIN="docker"
else
    echo "[ERROR] Working Docker CLI not found in PATH."
    exit 1
fi

DOCKER_REAL="$(readlink -f "$(command -v "${DOCKER_BIN}")" 2>/dev/null || echo "${DOCKER_BIN}")"
if command -v wslpath >/dev/null 2>&1 && [[ "${DOCKER_REAL}" == /mnt/* || "${DOCKER_BIN}" == *.exe ]]; then
    HOST_MOUNT="$(wslpath -w "${PROJECT_ROOT}")"
    HOST_MOUNT="${HOST_MOUNT//\\//}"
else
    HOST_MOUNT="${PROJECT_ROOT}"
fi

if [ "${REBUILD_IMAGE}" -eq 1 ] || ! "${DOCKER_BIN}" image inspect "${IMAGE_NAME}" >/dev/null 2>&1; then
    echo "[QEMU-HW] Building ${IMAGE_NAME}..."
    "${DOCKER_BIN}" build -f "${HOST_MOUNT}/tools/Dockerfile.qemu-hw" -t "${IMAGE_NAME}" "${HOST_MOUNT}/tools"
fi

run_in_container() {
    "${DOCKER_BIN}" run --rm -v "${HOST_MOUNT}:/workspace" -w /workspace "${IMAGE_NAME}" bash -lc "$1"
}

cd "${PROJECT_ROOT}"

echo "[QEMU-HW] 1/4 Cross-compiling RISC-V 64 (RV64GC + RVV 1.0) binaries..."
zig build --cache-dir "${CACHE_DIR}" -Dtarget=riscv64-linux-musl -Doptimize=ReleaseSafe hw-bins
run_in_container "qemu-riscv64 -cpu rv64,v=true,vlen=128 zig-out/hw_bins/riscv64-test && qemu-riscv64 -cpu rv64,v=true,vlen=128 zig-out/hw_bins/riscv64-jit-exec-test"

echo "[QEMU-HW] 2/4 Cross-compiling ARM64 (AArch64 + SVE + PAC + BTI) binaries..."
zig build --cache-dir "${CACHE_DIR}" -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe hw-bins
run_in_container "qemu-aarch64 -cpu max zig-out/hw_bins/arm64-hardening-test && qemu-aarch64 -cpu max zig-out/hw_bins/jit-codegen-test && qemu-aarch64 -cpu max zig-out/hw_bins/jit-exec-test && qemu-aarch64 -cpu max zig-out/hw_bins/gdb-server-test"

echo "[QEMU-HW] 3/4 Cross-compiling x86_64 (SapphireRapids AVX-512 + FMA) binaries..."
zig build --cache-dir "${CACHE_DIR}" -Dtarget=x86_64-linux-musl -Doptimize=ReleaseSafe hw-bins
run_in_container "qemu-x86_64 -cpu SapphireRapids zig-out/hw_bins/avx512-sve-test && qemu-x86_64 -cpu SapphireRapids zig-out/hw_bins/fma-avx512-test"

echo "[QEMU-HW] 4/4 Cross-compiling LoongArch64 (LA64 + LSX + LASX) binaries..."
zig build --cache-dir "${CACHE_DIR}" -Dtarget=loongarch64-linux-musl -Doptimize=ReleaseSafe hw-bins
run_in_container "qemu-loongarch64 -cpu la464 zig-out/hw_bins/loongarch64-test"

if [ "${WITH_UNIKERNELS}" -eq 1 ]; then
    echo "[QEMU-HW] Building and booting x64 UEFI, AArch64 EL1, and RISC-V 64 Unikernels in QEMU..."
    zig build --cache-dir "${CACHE_DIR}" uefi aarch64-unikernel riscv64-unikernel
    run_in_container "bash tools/qemu_unikernel_boot_test.sh && bash tools/qemu_aarch64_boot_test.sh && bash tools/qemu_riscv64_boot_test.sh"
fi

echo "[QEMU-HW] All emulated multi-ISA hardware suites PASSED."
