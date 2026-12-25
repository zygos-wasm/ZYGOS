#!/usr/bin/env bash
# Census of the shipped wasm.h against the built library.
#
# Extracts the wasm_* function declarations from src/wasm.h and the
# wasm_* dynamic exports of the built libzygos.so and fails, naming
# both directions, if the two sets differ: a declaration without an
# export, or an export without a declaration.
#
# Usage: bash tools/wasm_header_census.sh [path-to-libzygos.so]
set -u

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
LIB="${1:-$REPO_ROOT/zig-out/lib/libzygos.so}"
fail() { echo "[wasm-census] error: $*" >&2; exit 1; }
[ -f "$LIB" ] || fail "library not found: $LIB (run zig build first)"
[ -f "$REPO_ROOT/src/wasm.h" ] || fail "src/wasm.h not found"

WORK=$(mktemp -d) || fail "mktemp failed"
trap 'rm -rf "$WORK"' EXIT

grep -oE '\bwasm_[a-z0-9_]+\(' "$REPO_ROOT/src/wasm.h" \
    | tr -d '(' | sort -u > "$WORK/declared.txt"
nm -D --defined-only "$LIB" | awk '{print $NF}' \
    | grep '^wasm_' | sort -u > "$WORK/exported.txt"

rc=0
while read -r name; do
    echo "[wasm-census] declared in wasm.h but not exported by the library: $name"
    rc=1
done < <(comm -23 "$WORK/declared.txt" "$WORK/exported.txt")
while read -r name; do
    echo "[wasm-census] exported by the library but not declared in wasm.h: $name"
    rc=1
done < <(comm -13 "$WORK/declared.txt" "$WORK/exported.txt")
[ "$rc" -eq 0 ] || fail "declaration and export sets differ"

count=$(wc -l < "$WORK/exported.txt")
echo "[wasm-census] OK: $count declarations in wasm.h, one per exported wasm_* symbol"
