#!/bin/bash -eu
# Measure the fuzz target's code coverage over the seed corpus.
#
# Route summary (full documentation: fuzz/coverage/README.md):
#   1. Build the fuzz target and the standalone coverage driver with the
#      Zig fuzz instrumentation enabled (-Duse-fuzz=true). That flag puts
#      SanitizerCoverage inline 8-bit counters on the engine module as
#      well as on the harness module.
#   2. Run the driver over the seed corpus; it feeds every seed to
#      LLVMFuzzerTestOneInput and dumps the instrumented edge PCs plus
#      the edges that fired (fuzz/coverage/coverage_driver.zig).
#   3. Symbolize the PCs with llvm-symbolizer and aggregate per source
#      file (fuzz/coverage/aggregate_coverage.py).
#
# Environment overrides:
#   ZIG               zig binary to use            (default: zig)
#   LLVM_SYMBOLIZER   llvm-symbolizer binary       (default: llvm-symbolizer)
#   OUTDIR            where artifacts are written  (default: zig-out/coverage)
#   CORPUS            seed corpus root             (default: fuzz/corpus)

# The flags are set in the body, not only in the shebang: the documented
# invocation is `bash run_coverage.sh`, and a shebang line is a comment
# to an explicitly named interpreter, so shebang flags never apply there.
# Without them a failing step below (e.g. the aggregator, when
# llvm-symbolizer is missing) would not stop the script, and it would
# still print the success line and exit 0.
#
# Each step is also wrapped so that its failure is reported with the
# step named: a tool that fails without printing anything, or whose
# message does not say which stage died, must not leave the run as a
# silent stop. The exit status alone is not a report.
set -eu

if ! cd "$(dirname "$0")/../.."; then
    echo "[coverage] error: cannot change to the repository root" >&2
    exit 1
fi

ZIG="${ZIG:-zig}"
LLVM_SYMBOLIZER="${LLVM_SYMBOLIZER:-llvm-symbolizer}"
OUTDIR="${OUTDIR:-zig-out/coverage}"
CORPUS="${CORPUS:-fuzz/corpus}"

if ! mkdir -p "$OUTDIR"; then
    echo "[coverage] error: cannot create output directory $OUTDIR" >&2
    exit 1
fi

# The driver that runs must be the one this run's build produces:
# remove any binary an earlier build left behind, so a build that
# produces nothing cannot leave this run measuring a stale driver.
if ! rm -f ./zig-out/bin/zygos_coverage_driver; then
    echo "[coverage] error: cannot remove the previous coverage driver binary" >&2
    exit 1
fi

echo "[coverage] building instrumented target and coverage driver"
if ! "$ZIG" build zygos-fuzz-target fuzz-coverage-driver \
    -Duse-fuzz=true -Doptimize=ReleaseSafe; then
    echo "[coverage] error: build failed; no coverage was measured" >&2
    exit 1
fi

echo "[coverage] running the seed corpus through the instrumented target"
if ! ./zig-out/bin/zygos_coverage_driver "$OUTDIR/coverage.dump" "$CORPUS"; then
    echo "[coverage] error: coverage driver failed; no dump was produced" >&2
    exit 1
fi

echo "[coverage] symbolizing and aggregating per file"
if ! python3 fuzz/coverage/aggregate_coverage.py \
    --binary ./zig-out/bin/zygos_coverage_driver \
    --dump "$OUTDIR/coverage.dump" \
    --symbolizer "$LLVM_SYMBOLIZER" \
    --repo-root "$PWD" \
    --out "$OUTDIR/coverage-report.md"; then
    echo "[coverage] error: aggregation failed; no report was written" >&2
    exit 1
fi

# A zero exit from the aggregator is not enough: the report must exist
# and carry the expected header, otherwise this run produced no valid
# output and must not be reported as a success.
if [ ! -s "$OUTDIR/coverage-report.md" ] || \
    ! grep -q '^# Fuzz target coverage report' "$OUTDIR/coverage-report.md"; then
    echo "[coverage] error: aggregation produced no valid report at $OUTDIR/coverage-report.md" >&2
    exit 1
fi

echo "[coverage] report written to $OUTDIR/coverage-report.md"
