#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

OUT_INFO="${1:-zig-out/coverage/lcov.info}"
OUT_DIR="$(dirname "$OUT_INFO")"
WORK_DIR="$(mktemp -d /tmp/zygos_lcov.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

mkdir -p "$OUT_DIR"

if ! command -v zig >/dev/null 2>&1; then
    echo "error: zig not found in PATH" >&2
    exit 1
fi
if ! command -v clang >/dev/null 2>&1; then
    echo "error: clang not found in PATH" >&2
    exit 1
fi
if ! command -v llvm-profdata-18 >/dev/null 2>&1 || ! command -v llvm-cov-18 >/dev/null 2>&1; then
    echo "error: llvm-profdata-18 / llvm-cov-18 not found in PATH" >&2
    exit 1
fi

echo "[lcov] Building libzygos.so in WSL via ffi-c-test..."
WSL_CACHE_DIR="${ZYGOS_WSL_CACHE:-/tmp/zygos-zig-cache-wsl}"
zig build ffi-c-test --cache-dir "$WSL_CACHE_DIR" -Doptimize=Debug

BUILT_SO="$(ls -t "$WSL_CACHE_DIR"/o/*/libzygos.so 2>/dev/null | head -n 1 || true)"
if [ -z "$BUILT_SO" ] || [ ! -f "$BUILT_SO" ]; then
    echo "error: expected libzygos.so in $WSL_CACHE_DIR/o/" >&2
    exit 1
fi
LIB_DIR="$WORK_DIR/lib"
mkdir -p "$LIB_DIR"
cp "$BUILT_SO" "$LIB_DIR/libzygos.so"

cat > "$WORK_DIR/c_api_cov_driver.c" << 'EOF'
#include "c_api/zygos.h"
#include <assert.h>
#include <stdint.h>
#include <stdio.h>

static const uint8_t wasm_add_mem[] = {
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f,
    0x03, 0x02, 0x01, 0x00,
    0x05, 0x03, 0x01, 0x00, 0x01,
    0x07, 0x0d, 0x02, 0x03, 0x61, 0x64, 0x64, 0x00, 0x00, 0x03, 0x6d, 0x65, 0x6d, 0x02, 0x00,
    0x0a, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a, 0x0b
};

int main(void) {
    zygos_config_t bad_cfg = { .expected_major_version = 9999 };
    assert(zygos_engine_new(&bad_cfg) == NULL);

    zygos_engine_t* engine = zygos_engine_new(NULL);
    assert(engine != NULL);
    assert(zygos_engine_last_error(engine) == NULL);

    assert(zygos_module_compile(engine, NULL, 10) == NULL);
    assert(zygos_engine_last_error(engine) != NULL);

    zygos_module_t* mod = zygos_module_compile(engine, wasm_add_mem, sizeof(wasm_add_mem));
    assert(mod != NULL);

    zygos_instance_t* inst = zygos_instance_new(engine, mod);
    assert(inst != NULL);

    size_t mem_sz = 0;
    uint8_t* mem = zygos_instance_memory(inst, &mem_sz);
    assert(mem != NULL && mem_sz >= 65536);

    int64_t args[2] = { 19, 23 };
    int64_t res = 0;
    assert(zygos_instance_invoke(inst, "add", args, 2, &res) == 0);
    assert(res == 42);

    zygos_val_t targs[2] = {
        { .kind = ZYGOS_WRAPPER_VAL_I32, .val = { .i32 = 100 } },
        { .kind = ZYGOS_WRAPPER_VAL_I32, .val = { .i32 = 23 } }
    };
    zygos_val_t tresults[1] = {0};
    size_t out_len = 0;
    assert(zygos_instance_invoke_typed(inst, "add", targs, 2, tresults, 1, &out_len) == 0);
    assert(out_len == 1 && tresults[0].val.i32 == 123);

    zygos_instance_delete(inst);
    zygos_module_delete(mod);
    zygos_engine_delete(engine);
    printf("c_api_cov_driver: OK\n");
    return 0;
}
EOF

COV_FLAGS=(-O1 -g -fprofile-instr-generate -fcoverage-mapping -Wl,-rpath,"$LIB_DIR")

echo "[lcov] Compiling instrumented C API & FFI test binaries..."
clang "${COV_FLAGS[@]}" -I"$ROOT_DIR" -I"$ROOT_DIR/c_api" -I"$ROOT_DIR/src" \
    c_api/zygos.c "$WORK_DIR/c_api_cov_driver.c" \
    -L"$LIB_DIR" -lzygos -o "$WORK_DIR/c_api_cov_driver"

clang "${COV_FLAGS[@]}" -Isrc \
    tests/ffi_test.c \
    -L"$LIB_DIR" -lzygos -o "$WORK_DIR/ffi_test_cov"

clang "${COV_FLAGS[@]}" -Isrc \
    tests/wasm_c_api_test.c \
    -L"$LIB_DIR" -lzygos -o "$WORK_DIR/wasm_c_api_test_cov"

echo "[lcov] Executing instrumented binaries..."
LLVM_PROFILE_FILE="$WORK_DIR/c_api_%p.profraw" "$WORK_DIR/c_api_cov_driver"
LLVM_PROFILE_FILE="$WORK_DIR/ffi_%p.profraw" "$WORK_DIR/ffi_test_cov"
LLVM_PROFILE_FILE="$WORK_DIR/w3c_%p.profraw" "$WORK_DIR/wasm_c_api_test_cov"

echo "[lcov] Merging profraw via llvm-profdata-18..."
llvm-profdata-18 merge -sparse "$WORK_DIR"/*.profraw -o "$WORK_DIR/zygos.profdata"

echo "[lcov] Exporting real LCOV tracefile via llvm-cov-18..."
llvm-cov-18 export \
    --format=lcov \
    "$WORK_DIR/c_api_cov_driver" \
    --object="$WORK_DIR/ffi_test_cov" \
    --object="$WORK_DIR/wasm_c_api_test_cov" \
    --instr-profile="$WORK_DIR/zygos.profdata" \
    c_api/zygos.c tests/ffi_test.c tests/wasm_c_api_test.c \
    > "$OUT_INFO"

llvm-cov-18 report \
    "$WORK_DIR/c_api_cov_driver" \
    --object="$WORK_DIR/ffi_test_cov" \
    --object="$WORK_DIR/wasm_c_api_test_cov" \
    --instr-profile="$WORK_DIR/zygos.profdata" \
    c_api/zygos.c tests/ffi_test.c tests/wasm_c_api_test.c

grep -q "^SF:" "$OUT_INFO"
grep -q "^DA:" "$OUT_INFO"
grep -q "^LF:" "$OUT_INFO"
grep -q "^LH:" "$OUT_INFO"
grep -q "^end_of_record$" "$OUT_INFO"

echo "[lcov] Real LCOV tracefile generated at: $OUT_INFO"
