#!/usr/bin/env bash
# Mutation sweep: a curated, named set of small engine defects, applied
# one at a time, each judged by the test step that owns its area.
#
# The house has always used mutation as a one-off audit instrument:
# revert a hunk, flip a guard condition, watch the discriminating test
# fall, restore the file byte for byte. What was missing is the same
# discipline as a named, repeatable run over a versioned set, the way
# the fault injection sweep did for allocation failure. This script is
# that run; the set lives in fuzz/mutation/manifest.tsv with one patch
# per mutant in fuzz/mutation/mutants/.
#
# For each mutant the runner saves a pristine copy of the target file,
# applies the stored patch with git apply, runs the judging steps in
# manifest order (the first failing step decides), then restores the
# file from the pristine copy and verifies its sha256. A mutant whose
# steps all pass is a survivor: a named hole in the suite, judged in
# the baseline (a new test, an equivalence derivation, or a named
# follow-up unit). A mutant that does not compile is not a kill; it is
# recorded as nocompile and means the set itself is defective. A step
# that hits its timeout is recorded as timeout: the mutant hung the
# suite, which is a named failure, not an infinite wait.
#
# Verdict lines in results.log:
#   killed     a judging step failed with the defect in the tree
#   survivor   every judging step passed with the defect in the tree
#   nocompile  the mutated tree does not compile (set defect)
#   timeout    a judging step hit its declared timeout
#   error      the instrument itself failed (patch or restore)
#
# Usage:
#   bash scripts/run_mutation.sh
#
# Environment overrides:
#   ZIG           zig binary to use   (default: zig)
#   OUTDIR        run directory root  (default: zig-out/mutation)
#   CACHE_DIR     the run's Zig cache (default: ~/.cache/zygos-mutation/<stamp>)
#   MUTANTS       comma-separated subset of mutant ids (default: all)
#
# Each run gets a fresh timestamped directory under OUTDIR holding the
# per-step logs, the pristine copies, results.log (one canonical line
# per mutant, in manifest order) and summary.txt. The run's Zig cache
# is fresh per run and shared by all mutants in the run; it lives under
# the home cache directory, not in the repository tree, for the same
# reason as the fault injection run: the compiler renames compilation
# results into the local cache, and that rename is denied on some
# filesystems the repository itself can live on.
#
# The run is a measurement, not a gate: survivors are a result and stay
# in the log with their dispositions recorded in the baseline. The
# script exits 0 only when every mutant was killed; any survivor,
# nocompile, timeout or instrument error exits 1 with the mutants
# named in the summary.
set -u

if ! cd "$(dirname "$0")/.." ; then
  echo "[mutation] error: cannot change to the repository root" >&2
  exit 1
fi

ZIG="${ZIG:-zig}"
# The toolchain is not always on PATH (a non-interactive shell may not
# source the profile that adds it). Resolve a bare name against the
# user's local bin directory as well, and fail loud if it is nowhere:
# a step that never ran must never be mistaken for a verdict.
if ! command -v "$ZIG" >/dev/null 2>&1; then
  if [ -x "$HOME/.local/bin/$ZIG" ]; then
    ZIG="$HOME/.local/bin/$ZIG"
  else
    echo "[mutation] error: zig binary '$ZIG' not found on PATH or in ~/.local/bin" >&2
    exit 1
  fi
fi
OUTDIR="${OUTDIR:-zig-out/mutation}"
MANIFEST="fuzz/mutation/manifest.tsv"
PATCH_DIR="fuzz/mutation/mutants"

STAMP="$(date +%Y%m%d-%H%M%S)"
RUN="$OUTDIR/$STAMP"
CACHE_DIR="${CACHE_DIR:-$HOME/.cache/zygos-mutation/$STAMP}"

if ! mkdir -p "$RUN/logs" "$RUN/pristine" "$CACHE_DIR"; then
  echo "[mutation] error: cannot create run directory $RUN or cache $CACHE_DIR" >&2
  exit 1
fi

if [ ! -f "$MANIFEST" ]; then
  echo "[mutation] error: manifest missing at $MANIFEST" >&2
  exit 1
fi

echo "[mutation] run directory: $RUN"

want() {
  # $1 = mutant id; true when the mutant is in the requested subset.
  if [ -z "${MUTANTS:-}" ]; then
    return 0
  fi
  case ",$MUTANTS," in
    *,"$1",*) return 0 ;;
    *) return 1 ;;
  esac
}

: >"$RUN/results.log"
applied=0
killed=0
survivors=0
nocompile=0
timeouts=0
errors=0

while IFS=$'\t' read -r id area file steps timeout_s title; do
  case "$id" in
    ''|'#'*) continue ;;
  esac
  if ! want "$id"; then
    continue
  fi
  patch="$PATCH_DIR/$id.patch"
  if [ ! -f "$patch" ]; then
    echo "[mutation] error: patch missing for $id at $patch" >&2
    exit 1
  fi
  if [ ! -f "$file" ]; then
    echo "[mutation] error: target file missing for $id at $file" >&2
    exit 1
  fi
  applied=$((applied + 1))
  pristine="$RUN/pristine/$id"
  if ! cp "$file" "$pristine"; then
    echo "[mutation] error: cannot snapshot $file for $id" >&2
    exit 1
  fi
  sha_before="$(sha256sum "$file" | cut -d' ' -f1)"

  verdict=""
  detail=""
  if ! git apply "$patch" >"$RUN/logs/$id-apply.log" 2>&1; then
    verdict="error"
    detail="patch does not apply"
  else
    verdict="survivor"
    detail="-"
    old_ifs="$IFS"
    IFS=','
    set -- $steps
    IFS="$old_ifs"
    for step in "$@"; do
      log="$RUN/logs/$id-$step.log"
      timeout "$timeout_s" "$ZIG" build "$step" --cache-dir "$CACHE_DIR" >"$log" 2>&1
      rc=$?
      if [ "$rc" -eq 124 ]; then
        verdict="timeout"
        detail="step=$step"
        break
      fi
      if [ "$rc" -eq 126 ] || [ "$rc" -eq 127 ]; then
        # timeout(1) reports 126/127 when the command cannot be run at
        # all. That is an instrument failure, never a kill.
        verdict="error"
        detail="step=$step rc=$rc (step did not run)"
        break
      fi
      if [ "$rc" -ne 0 ]; then
        if grep -Eq '\.zig:[0-9]+:[0-9]+: error:' "$log" && ! grep -q 'tests passed' "$log"; then
          verdict="nocompile"
        else
          verdict="killed"
        fi
        detail="step=$step rc=$rc"
        break
      fi
    done
  fi

  # Restore from the pristine copy and verify, whatever the verdict was.
  if ! cp "$pristine" "$file"; then
    echo "[mutation] error: cannot restore $file for $id" >&2
    exit 1
  fi
  sha_after="$(sha256sum "$file" | cut -d' ' -f1)"
  if [ "$sha_after" != "$sha_before" ]; then
    echo "[mutation] error: restore mismatch for $id on $file (before=$sha_before after=$sha_after)" >&2
    exit 1
  fi

  echo "MUTANT $id area=$area verdict=$verdict $detail" >>"$RUN/results.log"
  echo "[mutation] $id ($area): $verdict $detail"
  case "$verdict" in
    killed) killed=$((killed + 1)) ;;
    survivor) survivors=$((survivors + 1)) ;;
    nocompile) nocompile=$((nocompile + 1)) ;;
    timeout) timeouts=$((timeouts + 1)) ;;
    *) errors=$((errors + 1)) ;;
  esac
done <"$MANIFEST"

{
  echo "mutation sweep $STAMP"
  echo "applied: $applied"
  echo "killed: $killed"
  echo "survivors: $survivors"
  echo "nocompile: $nocompile"
  echo "timeouts: $timeouts"
  echo "errors: $errors"
  if [ "$survivors" -gt 0 ]; then
    echo "survivor lines:"
    grep 'verdict=survivor' "$RUN/results.log" || true
  fi
  if [ "$nocompile" -gt 0 ]; then
    echo "nocompile lines:"
    grep 'verdict=nocompile' "$RUN/results.log" || true
  fi
  if [ "$timeouts" -gt 0 ]; then
    echo "timeout lines:"
    grep 'verdict=timeout' "$RUN/results.log" || true
  fi
} >"$RUN/summary.txt"
cat "$RUN/summary.txt"

if [ "$survivors" -gt 0 ] || [ "$nocompile" -gt 0 ] || [ "$timeouts" -gt 0 ] || [ "$errors" -gt 0 ]; then
  echo "[mutation] result: $survivors survivor(s), $nocompile nocompile, $timeouts timeout(s), $errors error(s); logs in $RUN" >&2
  exit 1
fi
echo "[mutation] result: all $applied mutants killed; logs in $RUN"
exit 0
