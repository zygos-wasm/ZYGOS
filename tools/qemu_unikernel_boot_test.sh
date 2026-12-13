#!/usr/bin/env bash
set -eo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

ESP_DIR="${PROJECT_ROOT}/zig-out/esp"
if [ ! -f "${ESP_DIR}/EFI/BOOT/BOOTX64.efi" ] && [ ! -f "${ESP_DIR}/EFI/BOOT/BOOTX64.EFI" ]; then
    echo "[ERROR] BOOTX64.efi not found under ${ESP_DIR}/EFI/BOOT. Run 'zig build uefi' first."
    exit 1
fi

find_ovmf_split() {
    local pairs=(
        "/usr/share/OVMF/OVMF_CODE_4M.fd:/usr/share/OVMF/OVMF_VARS_4M.fd"
        "/usr/share/OVMF/OVMF_CODE.fd:/usr/share/OVMF/OVMF_VARS.fd"
        "/usr/share/edk2/ovmf/OVMF_CODE.fd:/usr/share/edk2/ovmf/OVMF_VARS.fd"
    )
    local pair code vars
    for pair in "${pairs[@]}"; do
        code="${pair%%:*}"
        vars="${pair#*:}"
        if [ -f "${code}" ] && [ -f "${vars}" ]; then
            printf '%s:%s\n' "${code}" "${vars}"
            return 0
        fi
    done
    return 1
}

find_ovmf() {
    if [ -n "${OVMF_FIRMWARE:-}" ] && [ -f "${OVMF_FIRMWARE}" ]; then
        printf '%s\n' "${OVMF_FIRMWARE}"
        return 0
    fi
    local candidates=(
        "/usr/share/ovmf/OVMF.fd"
        "/usr/share/OVMF/OVMF_CODE.fd"
        "/usr/share/OVMF/OVMF_CODE_4M.fd"
        "/usr/share/edk2/ovmf/OVMF_CODE.fd"
        "/usr/share/qemu/OVMF.fd"
    )
    local p
    for p in "${candidates[@]}"; do
        if [ -f "${p}" ]; then
            printf '%s\n' "${p}"
            return 0
        fi
    done
    local discovered
    discovered="$(find /usr/share -maxdepth 4 \( -name "OVMF.fd" -o -name "OVMF_CODE*.fd" \) 2>/dev/null | head -n 1 || true)"
    if [ -n "${discovered}" ] && [ -f "${discovered}" ]; then
        printf '%s\n' "${discovered}"
        return 0
    fi
    return 1
}

OVMF_SPLIT="$(find_ovmf_split || true)"
OVMF_CODE_PATH=""
OVMF_VARS_TEMPLATE=""
OVMF_PATH=""
if [ -n "${OVMF_SPLIT}" ]; then
    OVMF_CODE_PATH="${OVMF_SPLIT%%:*}"
    OVMF_VARS_TEMPLATE="${OVMF_SPLIT#*:}"
else
    OVMF_PATH="$(find_ovmf || true)"
    if [ -z "${OVMF_PATH}" ]; then
        echo "[ERROR] Could not locate OVMF firmware (OVMF.fd / OVMF_CODE*.fd). Set OVMF_FIRMWARE."
        exit 1
    fi
fi

LOG_FILE=$(mktemp)
HTTP_RESP_FILE=$(mktemp)
LOG_MODERN=$(mktemp)
HTTP_MODERN=$(mktemp)
ESP_LEGACY=$(mktemp -d)
ESP_MODERN=$(mktemp -d)
OVMF_VARS_LEGACY=$(mktemp)
OVMF_VARS_MODERN=$(mktemp)
CURL_PID=""
CURL_MODERN_PID=""

cleanup() {
    if [ -n "${CURL_PID}" ]; then
        kill "${CURL_PID}" 2>/dev/null || true
        wait "${CURL_PID}" 2>/dev/null || true
    fi
    if [ -n "${CURL_MODERN_PID}" ]; then
        kill "${CURL_MODERN_PID}" 2>/dev/null || true
        wait "${CURL_MODERN_PID}" 2>/dev/null || true
    fi
    rm -f "${LOG_FILE}" "${HTTP_RESP_FILE}" "${LOG_MODERN}" "${HTTP_MODERN}" "${OVMF_VARS_LEGACY}" "${OVMF_VARS_MODERN}"
    rm -rf "${ESP_LEGACY}" "${ESP_MODERN}"
}
trap cleanup EXIT

prepare_esp_dir() {
    local dst="$1"
    mkdir -p "${dst}/EFI/BOOT"
    if [ -f "${ESP_DIR}/EFI/BOOT/BOOTX64.EFI" ]; then
        cp "${ESP_DIR}/EFI/BOOT/BOOTX64.EFI" "${dst}/EFI/BOOT/BOOTX64.EFI"
    else
        cp "${ESP_DIR}/EFI/BOOT/BOOTX64.efi" "${dst}/EFI/BOOT/BOOTX64.efi"
    fi
}

prepare_esp_dir "${ESP_LEGACY}"
prepare_esp_dir "${ESP_MODERN}"

OVMF_ARGS_LEGACY=()
OVMF_ARGS_MODERN=()
if [ -n "${OVMF_CODE_PATH}" ]; then
    cp "${OVMF_VARS_TEMPLATE}" "${OVMF_VARS_LEGACY}"
    cp "${OVMF_VARS_TEMPLATE}" "${OVMF_VARS_MODERN}"
    OVMF_ARGS_LEGACY=(-drive "if=pflash,format=raw,readonly=on,file=${OVMF_CODE_PATH}" -drive "if=pflash,format=raw,file=${OVMF_VARS_LEGACY}")
    OVMF_ARGS_MODERN=(-drive "if=pflash,format=raw,readonly=on,file=${OVMF_CODE_PATH}" -drive "if=pflash,format=raw,file=${OVMF_VARS_MODERN}")
    echo "[INFO] Running VirtIO Legacy/Transitional Mode (OVMF: ${OVMF_CODE_PATH})..."
else
    OVMF_ARGS_LEGACY=(-bios "${OVMF_PATH}")
    OVMF_ARGS_MODERN=(-bios "${OVMF_PATH}")
    echo "[INFO] Running VirtIO Legacy/Transitional Mode (OVMF: ${OVMF_PATH})..."
fi

(
    sleep 5
    for _ in {1..10}; do
        if curl -s --max-time 2 http://127.0.0.1:8080/ > "${HTTP_RESP_FILE}" 2>&1; then
            if grep -Fq "Hello from ZYGOS Ring 0 WASM! [result: 42]" "${HTTP_RESP_FILE}"; then
                echo "[INFO] HTTP GET / request answered successfully by ZYGOS Unikernel Ring 0 WASM!"
                break
            fi
        fi
        sleep 1
    done
) &
CURL_PID=$!

set +e
timeout 15 qemu-system-x86_64 \
    "${OVMF_ARGS_LEGACY[@]}" \
    -drive "file=fat:rw:${ESP_LEGACY},format=raw" \
    -netdev user,id=net0,hostfwd=tcp:127.0.0.1:8080-:80 \
    -device virtio-net-pci,netdev=net0,romfile= \
    -display none \
    -serial stdio \
    -monitor none \
    -no-reboot \
    -no-shutdown > "${LOG_FILE}" 2>&1
QEMU_RC=$?
set -e

kill "${CURL_PID}" 2>/dev/null || true
wait "${CURL_PID}" 2>/dev/null || true
CURL_PID=""

cat "${LOG_FILE}"

if [ "${QEMU_RC}" -ne 0 ] && [ "${QEMU_RC}" -ne 124 ]; then
    echo "[FAIL] qemu-system-x86_64 (Legacy) exited unexpectedly with status ${QEMU_RC}"
    exit "${QEMU_RC}"
fi

REQUIRED_MARKERS=(
    "[ZYGOS-UEFI] Bootloader initialized."
    "[ZYGOS-UEFI] ExitBootServices succeeded."
    "[ZYGOS-ENTRY] Entered kernel_entry."
    "[ZYGOS-INIT] Starting identity map..."
    "[ZYGOS-INIT] Reloading Segments..."
    "[ZYGOS-INIT] Loading TR..."
    "[ZYGOS-INIT] Enabling Paging/NX..."
    "[ZYGOS-TSC] Calibrated CPU Frequency:"
    "[ZYGOS-UNIKERNEL] GDT/IDT/Paging Active."
    "[ZYGOS-UNIKERNEL] VirtIO-Net PCI device discovered"
    "[ZYGOS-UNIKERNEL] VirtIO-Net Announce Frame Transmitted."
    "[ZYGOS-WASM] Embedded WebAssembly Module instantiated in Ring 0."
    "[ZYGOS-NET] TCP/IP Stack active. Listening on 10.0.2.15:80 (HTTP/1.1)"
    "[ZYGOS-UNIKERNEL] Boot sequence verified successfully."
)

for marker in "${REQUIRED_MARKERS[@]}"; do
    if ! grep -Fq "${marker}" "${LOG_FILE}"; then
        echo "[FAIL] Missing expected boot marker: ${marker}"
        exit 1
    fi
done

if grep -Fq "Hello from ZYGOS Ring 0 WASM! [result: 42]" "${HTTP_RESP_FILE}"; then
    echo "[PASS] Real HTTP/1.1 response verified from Ring 0 WASM execution over VirtIO-Net Legacy!"
else
    echo "[FAIL] HTTP response missing expected payload. Response file contents:"
    cat "${HTTP_RESP_FILE}"
    exit 1
fi

echo "[INFO] Running VirtIO 1.2 Pure Modern MMIO Mode (disable-legacy=on)..."

(
    sleep 5
    for _ in {1..10}; do
        if curl -s --max-time 2 http://127.0.0.1:8081/run > "${HTTP_MODERN}" 2>&1; then
            if grep -Fq "Hello from ZYGOS Ring 0 WASM! [result: 46]" "${HTTP_MODERN}"; then
                echo "[INFO] HTTP GET /run answered successfully by ZYGOS Unikernel Modern VirtIO MMIO!"
                break
            fi
        fi
        sleep 1
    done
) &
CURL_MODERN_PID=$!

set +e
timeout 15 qemu-system-x86_64 \
    "${OVMF_ARGS_MODERN[@]}" \
    -drive "file=fat:rw:${ESP_MODERN},format=raw" \
    -netdev user,id=net0,hostfwd=tcp:127.0.0.1:8081-:80 \
    -device virtio-net-pci,disable-legacy=on,netdev=net0,romfile= \
    -display none \
    -serial stdio \
    -monitor none \
    -no-reboot \
    -no-shutdown > "${LOG_MODERN}" 2>&1
QEMU_MODERN_RC=$?
set -e

kill "${CURL_MODERN_PID}" 2>/dev/null || true
wait "${CURL_MODERN_PID}" 2>/dev/null || true
CURL_MODERN_PID=""

cat "${LOG_MODERN}"

if [ "${QEMU_MODERN_RC}" -ne 0 ] && [ "${QEMU_MODERN_RC}" -ne 124 ]; then
    echo "[FAIL] qemu-system-x86_64 (Modern MMIO) exited unexpectedly with status ${QEMU_MODERN_RC}"
    exit "${QEMU_MODERN_RC}"
fi

if ! grep -Fq "[ZYGOS-UNIKERNEL] VirtIO-Net Modern MMIO PCI device discovered." "${LOG_MODERN}"; then
    echo "[FAIL] Missing Modern MMIO discovery marker in Modern MMIO run"
    exit 1
fi

if grep -Fq "Hello from ZYGOS Ring 0 WASM! [result: 46]" "${HTTP_MODERN}"; then
    echo "[PASS] Real HTTP/1.1 response verified from Ring 0 WASM execution over VirtIO 1.2 Modern MMIO!"
else
    echo "[FAIL] Modern MMIO HTTP response missing expected payload. Response file contents:"
    cat "${HTTP_MODERN}"
    exit 1
fi

echo "[PASS] All ZYGOS Unikernel Ring 0 boot markers & networking (Legacy + Modern 1.2) verified in QEMU!"
exit 0
