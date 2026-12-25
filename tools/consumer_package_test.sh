#!/usr/bin/env bash
# Downstream consumer proof for the package module.
#
# Stages the fixture project in tests/consumer_package/ into a scratch
# directory outside the tree, points its path dependency at this
# repository through a vendor/ZYGOS link (the form README.md documents
# for a clone), and builds and runs it. The fixture declares only the
# dependency and imports the "zygos" module; if the package stops
# exposing the module, or the module stops carrying what it needs
# (build options, trap assembly, libc), the consumer build fails here.
#
# Usage: bash tools/consumer_package_test.sh
set -u

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
fail() { echo "[consumer] error: $*" >&2; exit 1; }
command -v zig >/dev/null 2>&1 || fail "zig not found in PATH"

WORK=$(mktemp -d) || fail "mktemp failed"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/project/vendor"
cp -r "$REPO_ROOT/tests/consumer_package/." "$WORK/project/" \
    || fail "could not stage the fixture project"
ln -sfn "$REPO_ROOT" "$WORK/project/vendor/ZYGOS"

cd "$WORK/project" || fail "could not enter the staged project"
timeout 1200 zig build run --cache-dir "$WORK/cache" > "$WORK/run.log" 2>&1 || {
    cat "$WORK/run.log"
    fail "the consumer project did not build and run"
}
grep -q "consumer add(15, 27) = 42" "$WORK/run.log" || {
    cat "$WORK/run.log"
    fail "the consumer printed unexpected output"
}
echo "[consumer] OK: a downstream project declared the dependency, imported \"zygos\" and invoked add(15, 27) = 42"
