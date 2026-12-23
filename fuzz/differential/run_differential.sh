#!/bin/sh
# ZYGOS x wasmtime differential runner.
#
# Route (from the repository root):
#   sh fuzz/differential/run_differential.sh
#
# Builds the ZYGOS differential driver, checks the wasmtime oracle,
# regenerates the corpus manifest (deterministic; the definition
# lives in gen_corpus.py) and runs fuzz/differential/differential.py
# over it. Per-line records land in
# zig-out/differential/results.tsv and the summary in
# zig-out/differential/summary.txt; the exit status is the
# comparator's (0 = every divergence is recorded in
# fuzz/differential/known_divergences.txt and the injection lines
# behaved; 1 = a new or stale divergence, or a harness fault).
#
# Environment overrides:
#   WASMTIME        wasmtime executable (default: wasmtime on PATH,
#                   else the WinGet link under /mnt/c when present)
#   ZYGOS_DIFF_CACHE  zig cache dir (default: $HOME/.cache/zygos-differential;
#                   kept on ext4 - the worktree lives on /mnt/c, where
#                   cache renames can fail)
#   DIFF_JOBS       parallel engine invocations (default 4)
#   DIFF_TIMEOUT    per-invocation timeout in seconds (default 15)
#   DIFF_ONLY       regex over manifest ids, for bench checks
#   DIFF_BUDGET     whole-run budget in seconds (default 1800)
#
# The corpus is generated data: regenerate it with
#   python3 fuzz/differential/gen_corpus.py
# (deterministic; see fuzz/differential/README.md).

set -eu

fail() {
    echo "[differential] error: $1" >&2
    exit 1
}

cd "$(dirname "$0")/../.." || fail "cannot enter the repository root"

CACHE_DIR=${ZYGOS_DIFF_CACHE:-"$HOME/.cache/zygos-differential"}
mkdir -p "$CACHE_DIR" || fail "cannot create the cache dir $CACHE_DIR"
mkdir -p zig-out/differential || fail "cannot create zig-out/differential"

if [ -z "${WASMTIME:-}" ]; then
    if command -v wasmtime >/dev/null 2>&1; then
        WASMTIME=$(command -v wasmtime)
    elif [ -x /mnt/c/Users/pabbl/AppData/Local/Microsoft/WinGet/Links/wasmtime.exe ]; then
        WASMTIME=/mnt/c/Users/pabbl/AppData/Local/Microsoft/WinGet/Links/wasmtime.exe
    else
        fail "wasmtime not found (set WASMTIME)"
    fi
fi
[ -x "$WASMTIME" ] || fail "wasmtime is not executable: $WASMTIME"
WT_VERSION=$("$WASMTIME" --version) || fail "wasmtime --version failed"
case "$WT_VERSION" in
    wasmtime\ 46.0.1*) ;;
    *) echo "[differential] warning: oracle is '$WT_VERSION', the house oracle is wasmtime 46.0.1" >&2 ;;
esac
echo "[differential] oracle: $WT_VERSION ($WASMTIME)"

# Remove the previous driver first: a failed build must never leave
# a stale binary for the comparator to measure.
rm -f zig-out/bin/zygos_diff_driver || fail "cannot remove the previous driver"
zig build diff-driver --cache-dir "$CACHE_DIR" \
    || fail "zig build diff-driver failed"
[ -x zig-out/bin/zygos_diff_driver ] \
    || fail "driver missing after build: zig-out/bin/zygos_diff_driver"

# Regenerate the corpus manifest for this run (deterministic).
DIFF_CORPUS_OUT=zig-out/differential/corpus.tsv \
    python3 fuzz/differential/gen_corpus.py \
    > zig-out/differential/gen.log \
    || fail "corpus generation failed (see zig-out/differential/gen.log)"

ONLY_ARGS=""
if [ -n "${DIFF_ONLY:-}" ]; then
    ONLY_ARGS="--only $DIFF_ONLY"
fi

# Word splitting of $ONLY_ARGS is intended (at most two words).
# The comparator's exit status is the runner's verdict: capture it
# instead of letting `set -e` abort on it.
# shellcheck disable=SC2086
STATUS=0
timeout "${DIFF_BUDGET:-1800}" python3 fuzz/differential/differential.py \
    --manifest zig-out/differential/corpus.tsv \
    --known fuzz/differential/known_divergences.txt \
    --driver zig-out/bin/zygos_diff_driver \
    --wasmtime "$WASMTIME" \
    --outdir zig-out/differential \
    --jobs "${DIFF_JOBS:-4}" \
    --timeout "${DIFF_TIMEOUT:-15}" \
    $ONLY_ARGS || STATUS=$?
exit $STATUS
