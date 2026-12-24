#!/bin/bash
# Measure whether the artifacts this tree builds are reproducible bit
# for bit, as a named and recorded run.
#
# The same commit is built four times, from fresh caches every time:
#
#   a1  first build in tree-a, default parallelism
#   a2  second build in tree-a, default parallelism  (form a: repeat)
#   b1  first build in tree-b, default parallelism   (form b: path)
#   c1  third build in tree-a, -j$JOBS               (form c: jobs)
#
# a2 isolates plain repetition (same path, same flags, fresh caches);
# b1 varies only the checkout path; c1 varies only the parallelism.
# Each build runs the same three invocations, in order: the default
# step, test-compile, and the fuzz coverage driver in ReleaseSafe
# with -Duse-fuzz=true (the build whose differing hash first raised
# the question, in the fuzz coverage baseline). Every file the three
# produce under zig-out is hashed; the run compares the hash tables
# form by form.
#
# The trees are `git archive` exports of HEAD, so the run measures
# the committed tree; uncommitted changes are not measured. Both
# trees carry the commit's own timestamps from the archive, so the
# path is the only difference between them.
#
# Usage:
#   bash scripts/run_reproducibility_check.sh
#
# Environment overrides:
#   ZIG           zig binary to use          (default: zig)
#   OUTDIR        run directory root         (default: zig-out/reproducibility)
#   TIMEOUT_SECS  per-invocation cap         (default: 1800)
#   JOBS          parallelism of form c      (default: 6)
#
# The run is a check: it exits 1 and names every artifact that
# diverged, in the summary and on stdout. Steps that keep the run
# itself from happening (export, build, hash) fail loudly with the
# step named, in the idiom of fuzz/coverage/run_coverage.sh. Each
# run keeps its build logs, its environment record, its hash table
# and its zig-out under OUTDIR/<stamp>/runs/<id>/, so any divergent
# pair can be re-derived byte by byte afterwards.
set -u

if ! cd "$(dirname "$0")/.."; then
  echo "[reproducibility] error: cannot change to the repository root" >&2
  exit 1
fi

ZIG="${ZIG:-zig}"
TIMEOUT_SECS="${TIMEOUT_SECS:-1800}"
JOBS="${JOBS:-6}"
STAMP="$(date +%Y%m%d-%H%M%S)"
OUTDIR="${OUTDIR:-zig-out/reproducibility}"
ROOT="$OUTDIR/$STAMP"
HEAD="$(git rev-parse HEAD 2>/dev/null || echo unknown)"

if ! mkdir -p "$ROOT/runs"; then
  echo "[reproducibility] error: cannot create the run directory $ROOT" >&2
  exit 1
fi

export_tree () {
  # $1 = destination tree directory
  if ! mkdir -p "$1"; then
    echo "[reproducibility] error: cannot create the tree directory $1" >&2
    exit 1
  fi
  if ! git archive "$HEAD" | tar -x -C "$1"; then
    echo "[reproducibility] error: cannot export HEAD ($HEAD) to $1" >&2
    exit 1
  fi
}

export_tree "$ROOT/tree-a"
export_tree "$ROOT/tree-b"

run_build () {
  # $1 = tree, $2 = run id, $3 = jobs label, $4 = jobs value or empty
  local tree="$1" runid="$2" jobslabel="$3" jobsarg="$4"
  local rundir="$ROOT/runs/$runid"
  if ! mkdir -p "$rundir"; then
    echo "[reproducibility] error: cannot create the run directory $rundir" >&2
    exit 1
  fi
  rm -rf "$tree/zig-out" "$tree/.zig-cache" "$tree/.zig-global-cache-repro"
  export ZIG_GLOBAL_CACHE_DIR="$tree/.zig-global-cache-repro"
  {
    echo "run: $runid"
    echo "head: $HEAD"
    echo "tree: $tree"
    echo "jobs: $jobslabel"
    echo "zig: $($ZIG version 2>/dev/null || echo unknown)"
    echo "host: $(uname -srm)"
    echo "started: $(date -Is)"
  } > "$rundir/env.txt"
  local jargs=()
  if [ -n "$jobsarg" ]; then jargs=("-j$jobsarg"); fi
  local step t0 t1 rc
  for step in default testcompile covdriver; do
    case "$step" in
      default)     set -- build ;;
      testcompile) set -- build test-compile ;;
      covdriver)   set -- build zygos-fuzz-target fuzz-coverage-driver -Duse-fuzz=true -Doptimize=ReleaseSafe ;;
    esac
    t0=$(date +%s)
    ( cd "$tree" && timeout "$TIMEOUT_SECS" "$ZIG" "$@" "${jargs[@]}" ) > "$rundir/build-$step.log" 2>&1
    rc=$?
    t1=$(date +%s)
    echo "$step exit=$rc elapsed=$((t1-t0))s" >> "$rundir/env.txt"
    if [ "$rc" -ne 0 ]; then
      echo "[reproducibility] error: run $runid step $step failed (exit $rc); see $rundir/build-$step.log" >&2
      exit 1
    fi
  done
  if ! cp -r "$tree/zig-out" "$rundir/out"; then
    echo "[reproducibility] error: cannot preserve the outputs of run $runid" >&2
    exit 1
  fi
  if ! ( cd "$rundir/out" && find . -type f | LC_ALL=C sort | xargs sha256sum ) > "$rundir/hashes.txt"; then
    echo "[reproducibility] error: cannot hash the outputs of run $runid" >&2
    exit 1
  fi
  echo "finished: $(date -Is)" >> "$rundir/env.txt"
  echo "[reproducibility] run $runid done ($(wc -l < "$rundir/hashes.txt") files)"
}

run_build "$ROOT/tree-a" a1 default ""
run_build "$ROOT/tree-a" a2 default ""
run_build "$ROOT/tree-b" b1 default ""
run_build "$ROOT/tree-a" c1 "$JOBS" "$JOBS"

SUMMARY="$ROOT/summary.txt"
{
  echo "head: $HEAD"
  echo "zig: $($ZIG version 2>/dev/null || echo unknown)"
  echo "host: $(uname -srm)"
  echo "date: $(date -Is)"
  echo "forms: a = a1 vs a2 (repeat, same path) | b = a1 vs b1 (path) | c = a1 vs c1 (jobs -j$JOBS)"
} > "$SUMMARY"

DIVERGED=0
compare () {
  # $1 = form label, $2 = run x, $3 = run y
  local label="$1" x="$ROOT/runs/$2/hashes.txt" y="$ROOT/runs/$3/hashes.txt"
  local found=0 h p yh
  {
    echo "--- form $label ($2 vs $3)"
    while read -r h p; do
      yh="$(awk -v p="$p" '$2 == p {print $1}' "$y")"
      if [ -z "$yh" ]; then
        echo "MISSING-IN-$3 $p"
        found=1
      elif [ "$yh" != "$h" ]; then
        echo "DIFF $p"
        found=1
      fi
    done < "$x"
    while read -r h p; do
      if ! awk -v p="$p" '$2 == p {f=1} END{exit !f}' "$x"; then
        echo "MISSING-IN-$2 $p"
        found=1
      fi
    done < "$y"
    if [ "$found" -eq 0 ]; then
      echo "identical: all artifacts byte-identical"
    fi
  } >> "$SUMMARY"
  if [ "$found" -ne 0 ]; then
    DIVERGED=1
  fi
}

compare a a1 a2
compare b a1 b1
compare c a1 c1

cat "$SUMMARY"
if [ "$DIVERGED" -ne 0 ]; then
  echo "[reproducibility] divergent artifacts found; see $SUMMARY"
  exit 1
fi
echo "[reproducibility] all artifacts reproducible in all forms; see $SUMMARY"
exit 0
