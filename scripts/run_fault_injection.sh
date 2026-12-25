#!/usr/bin/env bash
# Fault injection sweep: allocation failure injection as a named and
# recorded run.
#
# The engine already had in-process OOM coverage in the test suite
# (tests/oom_fuzz.zig, tests/oom_teardown_test.zig): a failing
# allocator over the decode -> instantiate -> teardown sequence, with
# fixed fixtures. What was missing is the same discipline as a
# standalone instrument that reaches the surfaces the suite tests do
# not inject into -- parse/validate as an entry point of its own, JIT
# and AOT compilation, snapshot create/serialize/deserialize,
# allocation during execution (memory.grow / table.grow), WASI host
# functions and component instantiation -- and that judges every
# failure point one by one. This script is that run; the engine half
# is fuzz/faultinj/fault_injection_driver.zig.
#
# For each surface the driver first runs a clean pass and reports the
# allocation total (mode `count`); the sweep then runs one fresh
# process per failure point (mode `point`), so a crash at one point
# cannot hide the points after it. Each point prints one verdict
# line:
#
#   graceful   the induced failure propagated as an error and the
#              surface's state checks passed (store census restored
#              on the instantiate failure path, snapshot image round
#              trip, execution integrity), with nothing leaked
#   swallowed  an allocation failed and the surface still reported
#              success
#   residue    a state check failed after the run
#   leak       the backing DebugAllocator reported leaked memory
#   crash      the process died without a verdict line (the point
#              log keeps the exit code and the output tail)
#
# The failing allocator fails allocation calls only; resize failures
# are a separate axis the instrument does not drive (the driver never
# arms the allocator's resize failure index).
#
# Usage:
#   bash scripts/run_fault_injection.sh
#
# Environment overrides:
#   ZIG           zig binary to use       (default: zig)
#   OUTDIR        run directory root      (default: zig-out/fault-injection)
#   CACHE_DIR     the run's Zig cache     (default: ~/.cache/zygos-fault-injection/<stamp>)
#   POINT_TIMEOUT per-point cap, seconds  (default: 60)
#
# Each run gets a fresh timestamped directory under OUTDIR holding
# the built driver, counts.log (the clean pass per surface),
# points.log (one canonical line per point, in fixed surface and
# point order) and one log file per point under points/. The run's
# Zig cache is fresh per run too, but lives under the home cache
# directory: the compiler renames compilation results into the local
# cache, and that rename is denied on some filesystems the
# repository itself can live on, so the cache does not live in the
# repository tree. The run is deterministic: the same tree produces
# the same counts.log and points.log on every run, which is how the
# baseline proves determinism (two runs, byte-identical logs).
#
# The run is a measurement, not a gate: exposures are a result and
# stay in the log. The script exits 0 only when every control pass is
# clean and every point is graceful; any other outcome exits 1 with
# the exposures named in the summary. Steps that keep the run itself
# from happening fail loudly with the step named, in the idiom of
# fuzz/coverage/run_coverage.sh.
set -u

if ! cd "$(dirname "$0")/.."; then
  echo "[fault-injection] error: cannot change to the repository root" >&2
  exit 1
fi

ZIG="${ZIG:-zig}"
OUTDIR="${OUTDIR:-zig-out/fault-injection}"
POINT_TIMEOUT="${POINT_TIMEOUT:-60}"
SURFACES="parse instantiate jit aot snapshot execute wasi component"

STAMP="$(date +%Y%m%d-%H%M%S)"
RUN="$OUTDIR/$STAMP"
CACHE_DIR="${CACHE_DIR:-$HOME/.cache/zygos-fault-injection/$STAMP}"
BIN="$RUN/bin/zygos_fault_injection_driver"

if ! mkdir -p "$RUN/points" "$CACHE_DIR"; then
  echo "[fault-injection] error: cannot create run directory $RUN or cache $CACHE_DIR" >&2
  exit 1
fi

echo "[fault-injection] run directory: $RUN"

# Step 1: build the driver into the run directory.
echo "[fault-injection] step: build driver"
if ! "$ZIG" build faultinj-driver --cache-dir "$CACHE_DIR" -p "$RUN" >"$RUN/build.log" 2>&1; then
  echo "[fault-injection] error: build step failed; see $RUN/build.log" >&2
  exit 1
fi
if [ ! -x "$BIN" ]; then
  echo "[fault-injection] error: driver binary missing at $BIN after build" >&2
  exit 1
fi

# Step 2: clean pass per surface; the allocation total bounds the sweep.
echo "[fault-injection] step: counts"
: >"$RUN/counts.log"
for surface in $SURFACES; do
  if ! timeout "$POINT_TIMEOUT" "$BIN" count "$surface" >"$RUN/count-$surface.log" 2>&1; then
    echo "[fault-injection] error: control pass failed for surface '$surface'; see $RUN/count-$surface.log" >&2
    exit 1
  fi
  line="$(grep '^FI COUNT ' "$RUN/count-$surface.log" | head -1)"
  if [ -z "$line" ]; then
    echo "[fault-injection] error: no FI COUNT line for surface '$surface'; see $RUN/count-$surface.log" >&2
    exit 1
  fi
  echo "$line" >>"$RUN/counts.log"
  echo "[fault-injection]   $line"
done

# Step 3: one process per failure point.
echo "[fault-injection] step: sweep"
: >"$RUN/points.log"
total_points=0
exposures=0
for surface in $SURFACES; do
  total="$(grep "^FI COUNT surface=$surface " "$RUN/counts.log" | sed -E 's/.*total=([0-9]+).*/\1/' | head -1)"
  if [ -z "$total" ]; then
    echo "[fault-injection] error: cannot read allocation total for surface '$surface'" >&2
    exit 1
  fi
  n=0
  while [ "$n" -lt "$total" ]; do
    plog="$RUN/points/$surface-$n.log"
    timeout "$POINT_TIMEOUT" "$BIN" point "$surface" "$n" >"$plog" 2>&1
    rc=$?
    vline="$(grep '^FI POINT ' "$plog" | head -1)"
    if [ -n "$vline" ]; then
      induced="$(echo "$vline" | sed -E 's/.*induced=([a-z]+).*/\1/')"
      outcome="$(echo "$vline" | sed -E 's/.*outcome=([a-z]+).*/\1/')"
      verdict="$(echo "$vline" | sed -E 's/.*verdict=([a-z]+).*/\1/')"
      echo "$surface $n induced=$induced outcome=$outcome verdict=$verdict" >>"$RUN/points.log"
      if [ "$verdict" != "graceful" ]; then
        exposures=$((exposures + 1))
        echo "[fault-injection] exposure: $surface point $n verdict=$verdict (see $plog)"
      fi
    else
      echo "$surface $n CRASH rc=$rc" >>"$RUN/points.log"
      exposures=$((exposures + 1))
      echo "[fault-injection] exposure: $surface point $n crash rc=$rc (see $plog)"
    fi
    total_points=$((total_points + 1))
    n=$((n + 1))
  done
  echo "[fault-injection]   surface $surface: $total points"
done

# Step 4: summary.
graceful="$(grep -c 'verdict=graceful' "$RUN/points.log" || true)"
{
  echo "fault injection sweep $STAMP"
  echo "points: $total_points"
  echo "graceful: $graceful"
  echo "exposures: $exposures"
  if [ "$exposures" -gt 0 ]; then
    echo "exposure lines:"
    grep -v 'verdict=graceful' "$RUN/points.log" || true
  fi
} >"$RUN/summary.txt"
cat "$RUN/summary.txt"

if [ "$exposures" -gt 0 ]; then
  echo "[fault-injection] result: $exposures exposure(s); logs in $RUN" >&2
  exit 1
fi
echo "[fault-injection] result: all $total_points points graceful; logs in $RUN"
exit 0
