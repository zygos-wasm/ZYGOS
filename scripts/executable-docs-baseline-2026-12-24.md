# Executable Documentation — Baseline 2026-12-24

This baseline records the first census of the code blocks in this
repository's markdown documentation and the instrument that keeps them
honest. Reproduce with `bash scripts/run_executable_docs.sh` from the
repository root. The run extracts every block from the living documents
with `scripts/extract_doc_examples.py`, executes or verifies each one
according to its class, and fails loudly on the first block that breaks.
This file deliberately contains no code fences: its own census entry
would be noise.

## Census

298 blocks were found in the tree's markdown. 253 live in two vendored
files, the upstream Zig release notes under `docs/`, whose examples
exercise the Zig toolchain rather than this project's API; they are
classified vendored with that reason and are not executed. The other 45
blocks are the project's own and are classified one by one below.
Comment blocks inside Zig sources carry no fenced examples (zero found).

| File | Blocks |
| --- | --- |
| README.md | 25 |
| CONTRIBUTING.md | 6 |
| PUBLISHING.md | 5 |
| VERSIONING.md | 2 |
| docs/AOT_LLVM_ARCHITECTURE.md | 1 |
| .github/ISSUE_TEMPLATE/bug_report.md | 1 |
| fuzz/coverage/baseline-2026-12-23.md | 1 |
| fuzz/differential/README.md | 1 |
| scripts/mutation-baseline-2026-12-24.md | 1 |
| scripts/optimized-suite-baseline-2026-12-23.md | 1 |
| scripts/reproducible-builds-baseline-2026-12-24.md | 1 |
| docs/zig_0_16_0_release_notes.md (vendored) | 174 |
| docs/zig_0_17_0_release_notes.md (vendored) | 79 |

Classes across the 45 project blocks: 7 executed, 3 compile-verified,
9 surface-checked or identity-checked, 26 marked with a named reason.

## The 45 project blocks

Executed means built and run from the living document on every
instrument run, with the output asserted.

| Block | Class | Destination |
| --- | --- | --- |
| README.md:47 | executed | Zig quick-start; builds and exits 0 |
| README.md:240 | executed | Zig example 1; prints fib(10) = 55 |
| README.md:275 | executed | C API example; prints Result: 25 |
| README.md:323 | executed | Python example; prints Computed Result: 200 |
| README.md:403 | executed | Telemetry example; prints the exported traces, exits 0 |
| README.md:551 | executed | The documented FFI step runs green |
| VERSIONING.md:28 | executed | Runtime version check; builds, links, exits 0 |
| README.md:452 | compile-verified | GDB fragment; compiles, never run (it opens a listener) |
| VERSIONING.md:15 | compile-verified | Stated macros equal the values in src/zygos.h |
| docs/AOT_LLVM_ARCHITECTURE.md:62 | compile-verified | VmContext layout equals zygos.aot.VmContext field by field |
| README.md:196 | verified | Consumer build.zig.zon parses in a no-op consumer |
| PUBLISHING.md:9 | verified | Byte-identical to the real build.zig.zon |
| CONTRIBUTING.md:16 | surface | zig version equals the minimum in build.zig.zon; step exists |
| CONTRIBUTING.md:34 | surface | The suite step exists |
| CONTRIBUTING.md:72 | surface | zig fmt --check passes on the tree |
| README.md:537 | surface | Named steps exist (test, test-w3c-spec) |
| README.md:557 | surface | Named step exists (intensive-fuzz) |
| README.md:563 | surface | Named steps and the named python file exist |
| fuzz/differential/README.md:21 | surface | The named script exists |
| .github/ISSUE_TEMPLATE/bug_report.md:15 | marked | Issue template placeholder text |
| CONTRIBUTING.md:27 | marked | Runs in the reader's own checkout, placeholder paths |
| CONTRIBUTING.md:39 | marked | Commit message templates |
| CONTRIBUTING.md:101 | marked | Placeholder test name in a grep pipeline |
| PUBLISHING.md:45 | marked | Consumer template with a declared placeholder hash |
| PUBLISHING.md:59 | marked | Runs in the reader's own project |
| PUBLISHING.md:76 | marked | DOCX-ACHADO-1 |
| PUBLISHING.md:108 | marked | DOCX-ACHADO-1 |
| README.md:29 | marked | Clone and build; requires network access |
| README.md:40 | marked | Manifest fragment; depends on DOCX-ACHADO-1 |
| README.md:78 | marked | Mermaid architecture diagram |
| README.md:211 | marked | DOCX-ACHADO-1 |
| README.md:338 | marked | Specification of the snapshot/pool front (item 253a) |
| README.md:381 | marked | DOCX-ACHADO-2 |
| README.md:459 | marked | Interactive debugger session commands |
| README.md:465 | marked | Debugger session transcript |
| README.md:489 | marked | OCI create; placeholders against daemon state |
| README.md:493 | marked | OCI start; daemon state |
| README.md:497 | marked | OCI state; daemon state |
| README.md:501 | marked | OCI delete; daemon state |
| README.md:507 | marked | zygos metrics queries a running daemon over IPC |
| README.md:544 | marked | Benchmark campaign command; pwsh leg is Windows-only |
| fuzz/coverage/baseline-2026-12-23.md:142 | marked | A quoted document inside a dated baseline |
| scripts/mutation-baseline-2026-12-24.md:39 | marked | Dated transcript of its own instrument |
| scripts/optimized-suite-baseline-2026-12-23.md:77 | marked | Dated transcript of its own instrument |
| scripts/reproducible-builds-baseline-2026-12-24.md:46 | marked | Dated transcript of its own instrument |

## Corrections proven by execution

Each correction below failed before, in the way quoted, and passes
after. The document was wrong in every case; the API in the tree is the
truth and was not changed.

1. README quick-start and Zig example 1 called
`instance.getExportedFunc` and `zygos.invoke`. Neither exists
(`error: no field or member function named 'getExportedFunc'`). Both
now call `instance.invokeFunctionName`, the pattern the tree itself
uses in examples/hello_zygos.zig.
2. The telemetry example printed the trap callback's message with a
plain `{s}` (`error: invalid type given to std.mem.span`). The engine
passes a NUL-terminated message, and the example now casts to the
sentinel pointer before printing. The same example also deinited the
telemetry manager itself while the store destroys the attached manager
in `Store.deinit`; the double destruction segfaulted on every run
(bisected to attach-plus-deinit alone). The example now documents the
ownership instead of fighting it.
3. The Python example called `linker.instantiate` and
`instance.call` (`AttributeError: 'Linker' object has no attribute
'instantiate'`). It now uses the binding's real surface:
`zygos.Instance(store, module, linker)` and `instance.invoke`.
4. The C API example used `void*` handles against the header's opaque
types (`-Wincompatible-pointer-types` on every call) and an empty byte
array as the module. It now uses the opaque types and the real bytes
of the square module, and prints Result: 25.
5. The README's FFI section named a step that does not exist
(`error: no such step: test-c-ffi`). It now names `ffi-c-test`.
6. The README's consumer build.zig.zon used a string literal for the
package name (`error: expected enum literal`) and had no fingerprint
and no paths field; the toolchain rejected it three times in a row.
It now carries the enum name, the paths and the fingerprint the
toolchain itself suggests for that name.
7. PUBLISHING.md presented a manifest as "the official configuration"
that diverged from the repository's real build.zig.zon in the version
(1.0.0 against 0.1.0-dev), in the paths (5 against 17) and in the
missing fingerprint and minimum Zig version. The block is now the
real file, and the instrument diffs it against the file on every run.
8. The VmContext diagram in docs/AOT_LLVM_ARCHITECTURE.md stopped at
15 fields (112 bytes); the real struct has 18 fields (136 bytes). The
three guest-TLS fields were appended, and a probe now compares the
documented layout against zygos.aot.VmContext field by field.

## Findings

DOCX-ACHADO-1 — the package examples cannot work for a real consumer.
The repository's build.zig never exposes a module named `zygos` to
package consumers, so a consumer following README.md:211,
PUBLISHING.md:76 or PUBLISHING.md:108 stops at
`panic: unable to find module "zygos"`. Both documented build.zig
files also use `.root_source_file`, which the current toolchain
removed from ExecutableOptions. The blocks are marked, not rewritten:
making the promise true is a build-graph change and belongs to its
own front.

DOCX-ACHADO-2 — the wasm-c-api example (README.md:381) includes
`wasm.h`, which the repository does not ship. The symbols exist (56
`wasm_*` exports in the shared library), and the in-tree C test
redeclares the types by hand instead of including a header. The block
is marked; shipping the header is an API-surface decision for its own
front.

## What the instrument does not do

The snapshot/pool block (README.md:338) is the specification of a
future front; it is marked and is never executed or edited by this
instrument. The GDB fragment is compile-verified only, because running
it would open a network listener. OCI, metrics and debugger blocks
need a live daemon or an interactive session and are marked. Vendored
release notes are not executed: they test the Zig toolchain, not this
API. Blocks blocked by the two findings stay marked until their own
fronts land. The instrument ran on Linux x86_64 with Zig 0.17.1; no
other platform is claimed.
