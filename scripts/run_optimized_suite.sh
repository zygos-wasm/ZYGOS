#!/bin/bash
# Run the full ZYGOS test suite in a chosen build mode, as a named and
# recorded run.
#
# The canonical suite command (`zig build test`) builds every test
# artifact in Debug mode. The build system already routes the global
# optimize mode into every test artifact (build/tests.zig,
# registerTests), so the same step can run in an optimized mode; what
# was missing is the named local run and its record. This script is
# that run.
#
# Modes:
#   Debug       the canonical reference run (the mode CI runs)
#   ReleaseFast the production mode: optimizations on, runtime safety
#               checks off; behavior that Debug safety checks mask can
#               change results here
#   ReleaseSafe optimizations on, runtime safety checks kept
# ReleaseSmall is a size profile for shipped binaries, not a suite
# mode, and is not accepted here.
#
# Usage:
#   bash scripts/run_optimized_suite.sh [Debug|ReleaseFast|ReleaseSafe]
#
# Environment overrides:
#   ZIG           zig binary to use          (default: zig)
#   OUTDIR        run directory root         (default: zig-out/optimized-suite)
#   TIMEOUT_SECS  wall-clock cap in seconds  (default: 7200)
#   JOBS          concurrent compile jobs    (default: build system default)
#
# Optimized compilations use considerably more memory per job than
# Debug ones. The build system's default job count follows the core
# count, so on a host whose core count is high relative to its RAM an
# optimized run can exhaust memory where the Debug run fits; pin JOBS
# there (the recorded baseline for this run used JOBS=6 on a 16-core,
# 15 GB host, after a default-parallelism attempt was OOM-killed and
# a JOBS=4 attempt died without completing).
#
# Each run gets a fresh timestamped directory under OUTDIR holding the
# full log, a summary file and the run's own Zig cache, so the totals
# in the log are always a fresh-cache measurement and two runs never
# share state. The per-test timeout matches the CI suite steps
# (--test-timeout 600s): a stuck test fails by name instead of hanging
# the run to its outer cap.
#
# The run is a measurement, not a gate: failing tests are a result and
# stay in the log; the script exits with the suite's own exit code.
# Steps that keep the run itself from happening fail loudly with the
# step named, in the idiom of fuzz/coverage/run_coverage.sh.
set -u

if ! cd "$(dirname "$0")/.."; then
  echo "[optimized-suite] error: cannot change to the repository root" >&2
  exit 1
fi

MODE="${1:-ReleaseFast}"
case "$MODE" in
  Debug|ReleaseFast|ReleaseSafe) ;;
  *)
    echo "[optimized-suite] error: unknown mode '$MODE' (want Debug, ReleaseFast or ReleaseSafe)" >&2
    exit 1
    ;;
esac

ZIG="${ZIG:-zig}"
TIMEOUT_SECS="${TIMEOUT_SECS:-7200}"
JOBS="${JOBS:-}"
STAMP="$(date +%Y%m%d-%H%M%S)"
OUTDIR="${OUTDIR:-zig-out/optimized-suite}"
RUNDIR="$OUTDIR/$MODE-$STAMP"
LOG="$RUNDIR/suite.log"
CACHE_DIR="$RUNDIR/cache"

if ! mkdir -p "$RUNDIR"; then
  echo "[optimized-suite] error: cannot create the run directory $RUNDIR" >&2
  exit 1
fi

JOBS_ARGS=()
JOBS_LABEL="default"
if [ -n "$JOBS" ]; then
  JOBS_ARGS=("-j$JOBS")
  JOBS_LABEL="$JOBS"
fi

START="$(date +%s)"
{
  echo "mode: $MODE"
  echo "head: $(git rev-parse HEAD 2>/dev/null || echo unknown)"
  echo "command: $ZIG build test -Doptimize=$MODE --test-timeout 600s --summary all --cache-dir $CACHE_DIR ${JOBS_ARGS[*]}"
  echo "jobs: $JOBS_LABEL"
  echo "zig: $($ZIG version 2>/dev/null || echo unknown)"
  echo "host: $(uname -srm)"
  echo "started: $(date -Is)"
} > "$LOG"

timeout "$TIMEOUT_SECS" "$ZIG" build test "-Doptimize=$MODE" --test-timeout 600s --summary all --cache-dir "$CACHE_DIR" "${JOBS_ARGS[@]}" >> "$LOG" 2>&1
SUITE_EXIT=$?
END="$(date +%s)"
ELAPSED=$((END - START))

{
  echo "suite_exit: $SUITE_EXIT"
  if [ "$SUITE_EXIT" -eq 124 ]; then
    echo "timeout: the run hit the declared cap of ${TIMEOUT_SECS}s"
  fi
  echo "elapsed_seconds: $ELAPSED"
  echo "finished: $(date -Is)"
} >> "$LOG"

# The summary file is the run's headline: the header lines above plus
# the Build Summary block of the suite itself, verbatim.
{
  head -n 7 "$LOG"
  echo "---"
  awk '/^Build Summary:/{found=1} found' "$LOG"
  echo "---"
  tail -n 4 "$LOG"
} > "$RUNDIR/summary.txt"

cat "$RUNDIR/summary.txt"
echo "[optimized-suite] log: $LOG"
exit "$SUITE_EXIT"
