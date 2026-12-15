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
set -eu

cd "$(dirname "$0")/../.."

ZIG="${ZIG:-zig}"
LLVM_SYMBOLIZER="${LLVM_SYMBOLIZER:-llvm-symbolizer}"
OUTDIR="${OUTDIR:-zig-out/coverage}"
CORPUS="${CORPUS:-fuzz/corpus}"

mkdir -p "$OUTDIR"

echo "[coverage] building instrumented target and coverage driver"
"$ZIG" build zygos-fuzz-target fuzz-coverage-driver \
    -Duse-fuzz=true -Doptimize=ReleaseSafe

echo "[coverage] running the seed corpus through the instrumented target"
./zig-out/bin/zygos_coverage_driver "$OUTDIR/coverage.dump" "$CORPUS"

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
