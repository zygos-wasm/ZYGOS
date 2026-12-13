#!/usr/bin/env bash
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
KERNEL_ELF="${PROJECT_ROOT}/zig-out/bin/aarch64_unikernel.elf"

if [ ! -f "${KERNEL_ELF}" ]; then
    echo "[ERROR] ${KERNEL_ELF} not found. Run 'zig build aarch64-unikernel' first."
    exit 1
fi

LOG_FILE=$(mktemp)
HTTP_RESP_FILE=$(mktemp)
CURL_PID=""

cleanup() {
    if [ -n "${CURL_PID}" ]; then
        kill "${CURL_PID}" 2>/dev/null || true
        wait "${CURL_PID}" 2>/dev/null || true
    fi
    rm -f "${LOG_FILE}" "${HTTP_RESP_FILE}"
}
trap cleanup EXIT

(
    sleep 2
    for _ in {1..10}; do
        if curl -s --max-time 2 http://127.0.0.1:8082/ > "${HTTP_RESP_FILE}" 2>&1; then
            if grep -Fq "Hello from ZYGOS Ring 0 WASM! [result: 42]" "${HTTP_RESP_FILE}"; then
                echo "[INFO] HTTP GET / answered successfully by AArch64 EL1 VirtIO-Net MMIO!"
                break
            fi
        fi
        sleep 1
    done
) &
CURL_PID=$!

set +e
timeout 12 qemu-system-aarch64 \
    -M virt \
    -cpu cortex-a72 \
    -m 256M \
    -netdev user,id=net0,hostfwd=tcp:127.0.0.1:8082-:80 \
    -device virtio-net-device,netdev=net0 \
    -nographic \
    -kernel "${KERNEL_ELF}" > "${LOG_FILE}" 2>&1
QEMU_RC=$?
set -e

kill "${CURL_PID}" 2>/dev/null || true
wait "${CURL_PID}" 2>/dev/null || true
CURL_PID=""

cat "${LOG_FILE}"

if [ "${QEMU_RC}" -ne 0 ] && [ "${QEMU_RC}" -ne 124 ]; then
    echo "[FAIL] qemu-system-aarch64 exited unexpectedly with status ${QEMU_RC}"
    exit "${QEMU_RC}"
fi

REQUIRED_MARKERS=(
    "[ZYGOS-AARCH64] Entered AArch64 EL1 Kernel."
    "[ZYGOS-AARCH64] MMU translation & VBAR_EL1 active."
    "[ZYGOS-AARCH64] Ring 0/EL1 Wasm instance executed."
    "[ZYGOS-AARCH64] Cold boot to first Wasm EL1 execution:"
    "[ZYGOS-AARCH64] VirtIO-Net MMIO device active."
    "[ZYGOS-AARCH64] TCP/IP Stack active on 10.0.2.15:80."
    "[ZYGOS-AARCH64] Boot sequence verified."
)

for marker in "${REQUIRED_MARKERS[@]}"; do
    if ! grep -Fq "${marker}" "${LOG_FILE}"; then
        echo "[FAIL] Missing expected AArch64 boot marker: ${marker}"
        exit 1
    fi
done

if grep -Fq "Hello from ZYGOS Ring 0 WASM! [result: 42]" "${HTTP_RESP_FILE}"; then
    echo "[PASS] AArch64 EL1 Unikernel boot, MMU, VirtIO-Net MMIO & real HTTP/1.1 Wasm response verified in QEMU!"
else
    echo "[FAIL] HTTP response missing expected payload:"
    cat "${HTTP_RESP_FILE}"
    exit 1
fi
