# Fuzz target coverage route

This directory holds the supported route for measuring which parts of
the ZYGOS engine the fuzz target actually reaches. It exists because the
obvious route does not work:

- The only coverage switch the build used to offer for the target,
  `sanitize_coverage_trace_pc_guard`, is refused by current libFuzzer
  ("-fsanitize-coverage=trace-pc-guard is no longer supported by
  libFuzzer"), and it only ever instrumented the harness module.
- Zig 0.17.1's own fuzz instrumentation (`Module.fuzz`, enabled here via
  `-Duse-fuzz=true`) records coverage as one 8-bit counter per
  instrumented edge in the `__sancov_cntrs` section plus one word per
  edge holding the edge PC in the `__sancov_pcs1` section. That is the
  protocol Zig's built-in fuzzer reads through the `__start_`/`__stop_`
  section symbols. libFuzzer cannot consume it: it expects (PC, flags)
  pairs registered through `__sanitizer_cov_pcs_init`, so linking the
  instrumented target with libFuzzer runs the corpus but reports no
  engine coverage.

## The route

`run_coverage.sh` performs the whole measurement:

1. `zig build zygos-fuzz-target fuzz-coverage-driver -Duse-fuzz=true
   -Doptimize=ReleaseSafe` builds the target library with the counters
   instrumentation on the engine module and on the harness module, and
   builds the standalone coverage driver (`coverage_driver.zig`), which
   links that library.
2. The driver feeds every seed under `fuzz/corpus` to
   `LLVMFuzzerTestOneInput`, resetting the counters before each seed,
   and writes a dump with every instrumented edge PC and the edges that
   fired, per seed and in aggregate.
3. `aggregate_coverage.py` symbolizes the PCs with `llvm-symbolizer`
   and writes `zig-out/coverage/coverage-report.md` with instrumented
   vs. covered edges per source file.

Prerequisites: Zig 0.17.1, Python 3, and `llvm-symbolizer` (any recent
LLVM). Set `ZIG`, `LLVM_SYMBOLIZER`, `OUTDIR`, or `CORPUS` in the
environment to override the defaults.

## Reading the numbers

- An "edge" is one SanitizerCoverage counter: roughly one per basic
  block entry in instrumented code. Percentages are covered edges over
  instrumented edges for each file.
- The denominator includes the Zig standard library code linked into
  the target; the report groups it separately from the repository
  sources so the engine numbers are not diluted.
- A small number of PC entries hold the placeholder value 1 (the LLVM
  backend emits them for PCs it cannot resolve; Zig's own fuzzer
  runtime documents the same behavior). They are counted in the report
  header as unmapped placeholders and excluded from the per-file table.
- This route measures the seed corpus. It is not a coverage-guided
  fuzzing campaign: libFuzzer still runs the target for that (see
  `fuzz/oss_fuzz/build.sh`), it just cannot see the Zig counters.
  Growing the seed corpus is what grows this report's numerator.

## Baseline

`baseline-2026-12-23.md` records this route measured over the tree
at commit `807f15c` (2026-12-23): 60,632 instrumented edges, 3,080
covered (5.08%); repository sources 38,805 instrumented, 1,662
covered (4.3%). It names the surfaces this route does not reach and
the scope limits of the measurement. Re-running the command
recorded there on the same tree reproduces the report byte for
byte.
