#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
FIRMWARE_ELF="${ZYGOS_RISCV32_ELF:-${PROJECT_ROOT}/zig-out/bin/riscv32_virt.elf}"

if [ ! -f "${FIRMWARE_ELF}" ]; then
    echo "[ERROR] ${FIRMWARE_ELF} not found. Run 'zig build riscv32-baremetal' first."
    exit 1
fi

if ! command -v qemu-system-riscv32 >/dev/null 2>&1; then
    echo "[ERROR] qemu-system-riscv32 not found in PATH."
    exit 1
fi

LOG_FILE=$(mktemp)
cleanup() {
    rm -f "${LOG_FILE}"
}
trap cleanup EXIT

set +e
timeout 15 qemu-system-riscv32 \
    -M virt \
    -bios none \
    -nographic \
    -kernel "${FIRMWARE_ELF}" > "${LOG_FILE}" 2>&1
QEMU_RC=$?
set -e

cat "${LOG_FILE}"

if [ "${QEMU_RC}" -ne 0 ]; then
    echo "[FAIL] qemu-system-riscv32 exited with status ${QEMU_RC}"
    exit "${QEMU_RC}"
fi

REQUIRED_MARKERS=(
    "[ZYGOS-RISCV32] Booted on QEMU virt (16550 UART0)."
    "[ZYGOS-RISCV32] PAL console, rdcycle, and allocator OK."
    "[ZYGOS-RISCV32] Ring-0 Wasm arithmetic OK (42)."
    "[ZYGOS-RISCV32] Ring-0 Wasm control flow OK (55)."
    "[ZYGOS-RISCV32] Ring-0 Wasm linear memory 64KiB OK."
    "[ZYGOS-RISCV32] Ring-0 Wasm traps (div0, oob, unreachable) OK."
    "[ZYGOS-RISCV32] Verification battery passed."
)

for marker in "${REQUIRED_MARKERS[@]}"; do
    if ! grep -Fq "${marker}" "${LOG_FILE}"; then
        echo "[FAIL] Missing expected RISC-V 32 marker: ${marker}"
        exit 1
    fi
done

echo "[PASS] RISC-V 32 (virt) bare-metal Ring-0 Wasm & PAL battery verified in QEMU!"
