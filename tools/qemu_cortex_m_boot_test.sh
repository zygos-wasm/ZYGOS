#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
FIRMWARE_ELF="${ZYGOS_CORTEX_M_ELF:-${PROJECT_ROOT}/zig-out/bin/cortex_m3_mps2.elf}"

if [ ! -f "${FIRMWARE_ELF}" ]; then
    echo "[ERROR] ${FIRMWARE_ELF} not found. Run 'zig build cortex-m3-firmware' first."
    exit 1
fi

if ! command -v qemu-system-arm >/dev/null 2>&1; then
    echo "[ERROR] qemu-system-arm not found in PATH."
    exit 1
fi

LOG_FILE=$(mktemp)
cleanup() {
    rm -f "${LOG_FILE}"
}
trap cleanup EXIT

set +e
timeout 15 qemu-system-arm \
    -M mps2-an385 \
    -nographic \
    -semihosting-config enable=on,target=native \
    -kernel "${FIRMWARE_ELF}" > "${LOG_FILE}" 2>&1
QEMU_RC=$?
set -e

cat "${LOG_FILE}"

if [ "${QEMU_RC}" -ne 0 ]; then
    echo "[FAIL] qemu-system-arm exited with status ${QEMU_RC}"
    exit "${QEMU_RC}"
fi

REQUIRED_MARKERS=(
    "[ZYGOS-CORTEX-M] Booted on mps2-an385 (CMSDK UART0)."
    "[ZYGOS-CORTEX-M] PAL console, cycles, and allocator OK."
    "[ZYGOS-CORTEX-M] Ring-0 Wasm arithmetic OK (42)."
    "[ZYGOS-CORTEX-M] Ring-0 Wasm control flow OK (55)."
    "[ZYGOS-CORTEX-M] Ring-0 Wasm linear memory 64KiB OK."
    "[ZYGOS-CORTEX-M] Ring-0 Wasm traps (div0, oob, unreachable) OK."
    "[ZYGOS-CORTEX-M] Verification battery passed."
)

for marker in "${REQUIRED_MARKERS[@]}"; do
    if ! grep -Fq "${marker}" "${LOG_FILE}"; then
        echo "[FAIL] Missing expected Cortex-M3 marker: ${marker}"
        exit 1
    fi
done

echo "[PASS] Cortex-M3 (mps2-an385) bare-metal Ring-0 Wasm & PAL battery verified in QEMU!"
