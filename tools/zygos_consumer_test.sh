#!/usr/bin/env bash
# Downstream C consumer proof for the shipped zygos.h.
#
# Installs this repository into a scratch prefix with `zig build`,
# stages the fixture program in tests/c_consumer_zygos/ outside the
# tree, and compiles it against the installed header and library
# only (include/zygos.h and lib/libzygos.so), the exact form a C
# consumer of the library receives. If the header stops being
# installed, or a declaration in it stops matching the library, the
# consumer build or run fails here.
#
# Usage: bash tools/zygos_consumer_test.sh
set -u

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
fail() { echo "[zygos-consumer] error: $*" >&2; exit 1; }
command -v zig >/dev/null 2>&1 || fail "zig not found in PATH"

WORK=$(mktemp -d) || fail "mktemp failed"
trap 'rm -rf "$WORK"' EXIT

PREFIX="$WORK/prefix"
(cd "$REPO_ROOT" && timeout 1200 zig build --prefix "$PREFIX" --cache-dir "$WORK/cache") \
    || fail "zig build did not install the tree"
[ -f "$PREFIX/include/zygos.h" ] || fail "zygos.h was not installed into the prefix"
[ -f "$PREFIX/lib/libzygos.so" ] || fail "libzygos.so was not installed into the prefix"

mkdir -p "$WORK/project"
cp "$REPO_ROOT/tests/c_consumer_zygos/main.c" "$WORK/project/main.c" \
    || fail "could not stage the fixture program"

cd "$WORK/project" || fail "could not enter the staged project"
timeout 600 zig cc -std=gnu17 -Wall -Wextra \
    -I"$PREFIX/include" main.c -L"$PREFIX/lib" -lzygos -o consumer \
    > build.log 2>&1 || {
    cat build.log
    fail "the consumer did not compile against the installed header"
}
out=$(LD_LIBRARY_PATH="$PREFIX/lib" timeout 120 ./consumer) \
    || fail "the consumer exited non-zero"
echo "$out"
case "$out" in
    *"zygos-consumer square(5) = 25"*) ;;
    *) fail "the consumer printed unexpected output: $out" ;;
esac
case "$out" in
    *"zygos-consumer limited square(7) = 49"*) ;;
    *) fail "the consumer printed unexpected output: $out" ;;
esac
echo "[zygos-consumer] OK: a C consumer compiled against the installed zygos.h and ran square(5) = 25 on a plain store and square(7) = 49 on a limited store"
