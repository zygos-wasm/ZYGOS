#!/usr/bin/env bash
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
KERNEL_ELF="${PROJECT_ROOT}/zig-out/bin/riscv64_unikernel.elf"

if [ ! -f "${KERNEL_ELF}" ]; then
    echo "[ERROR] ${KERNEL_ELF} not found. Run 'zig build riscv64-unikernel' first."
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
        if curl -s --max-time 2 http://127.0.0.1:8083/ > "${HTTP_RESP_FILE}" 2>&1; then
            if grep -Fq "Hello from ZYGOS Ring 0 WASM! [result: 42]" "${HTTP_RESP_FILE}"; then
                echo "[INFO] HTTP GET / answered successfully by RISC-V 64 VirtIO-Net MMIO!"
                break
            fi
        fi
        sleep 1
    done
) &
CURL_PID=$!

set +e
timeout 12 qemu-system-riscv64 \
    -M virt \
    -bios none \
    -m 256M \
    -netdev user,id=net0,hostfwd=tcp:127.0.0.1:8083-:80 \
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
    echo "[FAIL] qemu-system-riscv64 exited unexpectedly with status ${QEMU_RC}"
    exit "${QEMU_RC}"
fi

REQUIRED_MARKERS=(
    "[ZYGOS-RISCV64] Entered RISC-V 64 Bare-Metal Kernel."
    "[ZYGOS-RISCV64] Sv39 identity page tables configured."
    "[ZYGOS-RISCV64] Ring 0 Wasm instance executed."
    "[ZYGOS-RISCV64] Cold boot to first Wasm execution:"
    "[ZYGOS-RISCV64] VirtIO-Net MMIO device active."
    "[ZYGOS-RISCV64] TCP/IP Stack active on 10.0.2.15:80."
    "[ZYGOS-RISCV64] Boot sequence verified."
)

for marker in "${REQUIRED_MARKERS[@]}"; do
    if ! grep -Fq "${marker}" "${LOG_FILE}"; then
        echo "[FAIL] Missing expected RISC-V 64 boot marker: ${marker}"
        exit 1
    fi
done

if grep -Fq "Hello from ZYGOS Ring 0 WASM! [result: 42]" "${HTTP_RESP_FILE}"; then
    echo "[PASS] RISC-V 64 Unikernel boot, Sv39, VirtIO-Net MMIO & real HTTP/1.1 Wasm response verified in QEMU!"
else
    echo "[FAIL] HTTP response missing expected payload:"
    cat "${HTTP_RESP_FILE}"
    exit 1
fi
