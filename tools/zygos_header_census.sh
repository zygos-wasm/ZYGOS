#!/usr/bin/env bash
# Census of the shipped zygos.h against the built library.
#
# Extracts the zygos_* function declarations from src/zygos.h and
# the zygos_* dynamic exports of the built libzygos.so and fails,
# naming both directions, if the two sets differ: a declaration
# without an export, or an export without a declaration. The scope
# is the ABI surface declared by src/zygos.h; the freestanding
# entry points (zygos_freestanding_*) are a separate surface with
# no header and are not part of the installed library.
#
# Usage: bash tools/zygos_header_census.sh [path-to-libzygos.so]
set -u

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
LIB="${1:-$REPO_ROOT/zig-out/lib/libzygos.so}"
fail() { echo "[zygos-census] error: $*" >&2; exit 1; }
[ -f "$LIB" ] || fail "library not found: $LIB (run zig build first)"
[ -f "$REPO_ROOT/src/zygos.h" ] || fail "src/zygos.h not found"

WORK=$(mktemp -d) || fail "mktemp failed"
trap 'rm -rf "$WORK"' EXIT

grep -oE '\bzygos_[a-z0-9_]+\(' "$REPO_ROOT/src/zygos.h" \
    | tr -d '(' | sort -u > "$WORK/declared.txt"
nm -D --defined-only "$LIB" | awk '{print $NF}' \
    | grep '^zygos_' | sort -u > "$WORK/exported.txt"

rc=0
while read -r name; do
    echo "[zygos-census] declared in zygos.h but not exported by the library: $name"
    rc=1
done < <(comm -23 "$WORK/declared.txt" "$WORK/exported.txt")
while read -r name; do
    echo "[zygos-census] exported by the library but not declared in zygos.h: $name"
    rc=1
done < <(comm -13 "$WORK/declared.txt" "$WORK/exported.txt")
[ "$rc" -eq 0 ] || fail "declaration and export sets differ"

count=$(wc -l < "$WORK/exported.txt")
echo "[zygos-census] OK: $count declarations in zygos.h, one per exported zygos_* symbol"
