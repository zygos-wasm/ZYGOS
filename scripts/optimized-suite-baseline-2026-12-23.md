# Optimized suite baseline - 2026-12-23

This file records the first full measurements of the optimized suite
run (`scripts/run_optimized_suite.sh`) over the tree at commit
`99b8997`, taken on 2026-12-23. It is a snapshot, not a gate:
re-running the recorded commands on the same tree reproduces the
runs; the numbers below are the bench's, with the bench form stated
where it differs from the script defaults.

## Measurement setup

- Tree: commit `99b8997`
- Date: 2026-12-23
- Bench: Linux x86_64 (WSL2), 16 cores, 15 GB RAM, Zig 0.17.1
- Bench form: `OUTDIR` pointed at a local (ext4) disk so each run's
  cache sits on a native filesystem; neither this nor the Zig binary
  path changes what is measured
- Every run is a fresh-cache run (the runner gives each run its own
  cache directory), with the CI per-test timeout (`--test-timeout
  600s`) and `--summary all`

## Results

| Mode        | Jobs    | Cap (s) | Elapsed (s) | Steps   | Tests                | Peak RAM used |
|-------------|---------|---------|-------------|---------|----------------------|---------------|
| Debug       | default | 7200    | 304         | 412/414 | 1905/1914 (8 skipped, 1 failed) | not sampled |
| ReleaseFast | 6       | 10800   | 4638        | 412/414 | 1905/1914 (8 skipped, 1 failed) | 9,159 MB |
| ReleaseSafe | 6       | 10800   | 4034        | 411/414 | 1903/1914 (8 skipped, 1 failed, 2 crashed) | 9,518 MB |

Build Summary lines, verbatim:

- Debug: `412/414 steps succeeded (1 failed); 1905/1914 tests passed (8 skipped, 1 failed)`
- ReleaseFast: `412/414 steps succeeded (1 failed); 1905/1914 tests passed (8 skipped, 1 failed)`
- ReleaseSafe: `411/414 steps succeeded (2 failed); 1903/1914 tests passed (8 skipped, 1 failed, 2 crashed)`

The W3C step executed 19,367 spec assertions with the module failure
gate OK in all three modes. The count of expected-failure probe lines
(`failed command`) in the log bodies is 51 in Debug, 51 in
ReleaseFast and 52 in ReleaseSafe; the extra ReleaseSafe line is the
crashed step's own failed command (see below).

## Delta against the Debug reference

Two items differ. Everything else - step totals, test totals, skip
count, the W3C result - is identical across the three modes.

### 1. wiring_wave1 Package 5 fails in all three modes (not a mode delta)

`wiring_wave1_test` "Wiring wave 1 - Package 5: control socket starts
and stops through the production API" is the single failed test in
Debug and ReleaseFast, and one of the failures in ReleaseSafe. It is
the known bench-environment failure: in Debug form the log shows
`unexpected errno: 95` at `tests/wiring_wave1_test.zig:373` (an
AF_UNIX bind on the Windows-mounted tree). Isolated step runs
reproduce 15/16 in both optimized modes, and the ReleaseFast test
binary run directly prints `FAIL (Unexpected)` and exits 1; run with
a local-disk working directory the same ReleaseFast binary passes
16/16. The failure is the tree's mount, in every mode. Only the
report form differs: via the build runner, the optimized binaries
report the test as "failed without output" (no error text or stack),
where the Debug binary prints both.

### 2. Two component bridge tests crash in ReleaseSafe only

In ReleaseSafe, the `lib-unit-tests` step reports `194 pass, 2 crash
(196 total)`; the same step passes in full in Debug and in
ReleaseFast, in the full runs and in isolated step runs. The
crashing tests are the two in `src/component/bridge.zig` that invoke
a registered function to completion:

- `bridge: matching s32 lift registers and invokes to 42` (bridge.zig:335)
- `bridge: u32 lift over the same core function also registers` (bridge.zig:354)

Both terminate with signal ABRT after the same segfault, at the same
address, with the same stack (isolated run reproduces it exactly):

```
Segmentation fault at address 0x15f7248
std/atomic.zig:49 in cmpxchgStrong
src/vm/store/invoke.zig:593 in invokeFunction
    if (store.telemetry) |tel| span_invoke = tel.startSpan("invoke");
src/vm/store/instance_store.zig:216 in invokeFunctionName
src/component/bridge.zig:335 in test.bridge: matching s32 lift ...
```

Derivation so far: `Store.telemetry` defaults to `null`
(`src/vm/store/store_def.zig:233`), the only production assignment
is the CLI hook (`src/cli_runtime_hooks.zig:120`), and the bridge
tests build their store with `Store.init`, which never sets it - so
by the source the branch at invoke.zig:593 is not taken for these
tests, yet the ReleaseSafe binary takes it and dereferences a
manager whose lock atomic lands on the fixed unmapped address
0x15f7248. The other two bridge tests, which are rejected before
invoking, pass. This is recorded as a defect exposed by the
ReleaseSafe mode; the root cause (where the non-null value comes
from in this codegen) is not derived yet and is the follow-up front
SUITE-OTIMIZADA-ACHADO-1.

## Attempts that did not complete (ReleaseFast)

The ReleaseFast numbers above are the fourth attempt; the first
three are part of the record because they measure the mode's cost on
this bench:

1. Default parallelism (16 jobs): the build was OOM-killed. The
   kernel log shows `Out of memory: Killed process (zig)` with
   ~1.4 GB RSS on the largest compile, ~46 minutes in; the build
   never reached the test phase.
2. `-j4`: the bench session ended 84 s into the run with the wrapper
   mid-flight. No OOM evidence survived (that boot's kernel log was
   lost), and the cause is not proven; the `-j2` memory ramp below
   makes an 84-second memory exhaustion unlikely, so this reads as a
   bench session failure, not a mode result.
3. `-j2`: memory was never the constraint (peak sampled zig RSS
   ~1.9 GB), but the compile phase alone took ~117 minutes and the
   run hit the declared 7200 s cap during the test phase (exit 124).
   The partial log shows no failure in the slice that executed; it
   is not a completed measurement.

The pattern the three attempts plus the completed runs establish:
on this bench the optimized modes are bounded by compile cost and
compile memory, in opposite directions - parallelism high enough to
be fast exhausts 15 GB (default 16 jobs), parallelism low enough to
be safe exceeds two hours (2 jobs); 6 jobs is the recorded working
point (peaks 9.2-9.5 GB, elapsed 4034-4638 s). CI does not hit this
trap: its runners have 4 cores, so the default job count is 4.

## Boundary with CI

Derived from `.github/workflows/ci.yml` at the same commit:

- CI runs the full suite only in Debug: `test-matrix`
  (ubuntu-24.04, macos-15) and `test-windows` invoke `zig build test`
  with no `-Doptimize` (ci.yml lines 154, 224, 270).
- CI's ReleaseFast legs are build-only: lines 230, 288, 384, 495 run
  `zig build -Doptimize=ReleaseFast` (the default step); no test
  executes in ReleaseFast anywhere in CI.
- ReleaseSafe appears in CI only on the single `test-w3c-spec` step
  of the four emulated jobs (lines 535, 599, 620, 644), on cross
  targets, three of them pure-interpreter under qemu - a slice, not
  the suite, and not the host target.
- The `lib-unit-tests` step runs in CI in the security job
  (line 471), in Debug.

So no CI job executes the test suite in an optimized mode on any
platform, and the ReleaseSafe bridge crash above is invisible to CI
by construction. The local named run is the only place the optimized
suite speaks. Conversely, CI proves legs this run does not: macOS
and Windows suites, emulated targets, and the ASan/UBSan compile
legs (lines 475-477).

## Limits of this baseline

- Only the host platform (Linux x86_64) is measured; the optimized
  suite on macOS and Windows is unmeasured.
- ReleaseSmall is not run: it is a size profile for shipped
  binaries, not a suite mode, and the runner does not accept it.
- Times are bench-form times. Parallelism differs per mode because
  the bench's memory ceiling pins it (Debug at the 16-job default,
  the optimized modes at 6 jobs); the elapsed column records what
  each mode costs on this bench, not a parallelism-normalized
  constant.
- The Debug reference ran under the pre-JOBS revision of the runner
  script; with JOBS unset the current script emits the identical
  command, which is the form recorded in that run's log header.
- The ReleaseSafe crash's root cause is narrowed (see above) but
  not closed; it is carried as SUITE-OTIMIZADA-ACHADO-1.
