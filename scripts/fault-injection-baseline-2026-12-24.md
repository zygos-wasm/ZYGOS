# Fault injection baseline - 2026-12-24

This file records the first full runs of the fault injection sweep
(`scripts/run_fault_injection.sh`, driver in `fuzz/faultinj/`) over
the tree committed alongside it (base `7080f7b` plus this unit's
instrument and fixes), taken on 2026-12-24. It is a snapshot, not a
gate: re-running the recorded command on the same tree reproduces
the runs byte for byte (see Determinism).

## Measurement setup

- Tree: base `7080f7b` plus the fault injection instrument and the
  four error-path fixes described under Findings
- Date: 2026-12-24
- Bench: Linux x86_64 (WSL2), 16 cores, 15 GB RAM, Zig 0.17.1
- Bench form: `ZIG_GLOBAL_CACHE_DIR` pointed at the bench's shared
  global cache; each run's local cache is the script's own fresh
  directory under the home cache. Neither changes what is measured.
- The driver binary is a Debug build. Each surface runs a clean
  pass that counts its allocations through
  `std.testing.FailingAllocator` over a `std.heap.DebugAllocator`,
  then the sweep runs one fresh process per failure point
  (per-point cap 60 s). A point is graceful when the induced failure
  propagates as an error, the surface's state checks pass and the
  backing allocator reports no leak; a process that dies without a
  verdict line is recorded as a crash.

## Results (final tree)

Two consecutive runs on the final tree (`20261224-052446` and
`20261224-052554`), each exiting 0:

| Surface     | Points | Graceful |
|-------------|--------|----------|
| parse       | 49     | 49       |
| instantiate | 91     | 91       |
| jit         | 195    | 195      |
| aot         | 19     | 19       |
| snapshot    | 99     | 99       |
| execute     | 17     | 17       |
| wasi        | 209    | 209      |
| component   | 92     | 92       |
| **Total**   | **771**| **771**  |

The execute surface's points index the invocation phase only
(instantiation runs with failures off; the failure index is rebased
onto the first allocation of the memory.grow / table.grow / poke
invocations).

## Determinism

The two runs produced byte-identical `counts.log` and `points.log`:

- counts.log sha256: `48cb99526787059e6f6ec594617717c33ccf2c5735be6d67eae2ad2370b26b21`
- points.log sha256: `d1afd8a8c21228a364f0b2d5db8b36b73af1a2a3cfce30e5957db2b0aa0aead1`

## Findings (first run, before the fixes)

The first sweep over the base tree (`20261224-045553`) measured the
same 771 points with 747 graceful and 24 exposures. Judged one by
one, they were:

### Engine defects (fixed in this unit)

1. **Invoke locals leak** - `src/vm/store/invoke.zig`: the initial
   locals slice of `invokeInner` had no owner between its allocation
   and its transfer into the interpreter's first frame; a failure of
   the interpreter allocation in between leaked it. Exposed at jit
   point 190, execute point 12 and component point 86 (all leak).
   Fix: an errdefer guarding the slice until the frame append takes
   ownership.
2. **WasiContext.init fd list leak** - `src/wasi/p1/types.zig`: the
   fd list built by `WasiContext.init` leaked when the second or
   third append failed. Exposed at wasi point 1 (leak). Fix: an
   errdefer on the list until it moves into the returned context.
3. **Component instantiation double deinit** -
   `src/component/instance.zig`: in `initFromComponent`, the
   per-module `errdefer inst.deinit()` stayed armed after the
   instance entered `owned_core_instances`, so a failure of the
   second list append ran the instance's deinit twice (once from
   the errdefer, once from `self.deinit()`), panicking on the
   corrupted state. Exposed at component point 50 (crash, SIGABRT).
   Fix: the owning append handles its own failure; from then on
   `self.deinit()` is the single owner.
4. **Typed export registration leak** - `src/component/instance.zig`:
   in `registerTypedExportImpl`, the flat parameter/result type
   slices were produced inside the `TypedExport` literal; a failure
   of the second slice (or of the exports put) leaked the first.
   Exposed at component points 79 and 80 (leak). Fix: both slices
   are produced into named values with errdefers before the entry
   is built.

Each fix was verified fail-before x pass-after at its points and by
mutation: reverting the single fix restores the exposure, restoring
it returns the points to graceful.

### Instrument defects (in the driver, fixed in this unit)

- The component host builder deinited a module whose decode had
  failed (undefined contents): crashes at component points 1-12.
  The builder now arms the module's deinit only after a successful
  decode, mirroring the bridge test helper's shape.
- The builder leaked allocations whose transfer append was the
  failing step (duped names, type reference slices): leaks at
  component points 16, 20, 21 and 23. Each transfer is now guarded
  by an ownership flag.
- The execute surface's size check assumed a failed grow invoke
  leaves the memory ungrown. At execute point 4 the grow instruction
  had completed and a later host allocation (result marshalling)
  was the failing one; a completed instruction's effect standing
  after a host-side delivery failure is correct, and
  `MemoryInstance.grow` itself is atomic (its buffer allocation
  failing returns -1 with the memory untouched, confirmed at point
  3). The check now pins the size only for grows that reported
  success.

## Boundaries of this measurement

- Only the allocation axis is driven. The failing allocator's
  resize-failure axis exists and is never armed by the driver.
- Debug mode only, on one Linux x86_64 host. Optimized modes and
  other platforms are not measured.
- One fixture per surface: MOD_A (types/functions/table/memory/
  globals/exports/segments) for parse, instantiate, JIT and
  snapshot; the AOT bench add/sub module for AOT; a grow/poke
  module for execute; a three-import guest (clock_time_get,
  random_get, args_sizes_get, no IO side effects) for WASI; the
  single-module add component for the component model. Wider
  fixtures widen the counts; the surfaces are the coverage claim,
  not the fixtures.
- Snapshot restore into a live store, JIT tier-up and deopt paths,
  AOT loading from disk, WASI filesystem and socket calls, and
  multi-module components are outside the fixtures and were not
  injected into.
- The census rollback check applies to the instantiate failure
  path (the OOM front's contract). After a successful instantiate,
  `Instance.deinit` leaves the store's entity entries in place for
  `Store.deinit` to reclaim, so success paths judge by their
  functional invariants and the leak check instead.
