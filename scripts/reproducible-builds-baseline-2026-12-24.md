# Reproducible builds baseline - 2026-12-24

This file records the first measurement of the reproducibility check
(`scripts/run_reproducibility_check.sh`) over the tree at commit
`3399917aefe93ea96666b7ce34bfd646f62632ba`, taken on 2026-12-24. It
is a snapshot, not a gate: re-running the recorded command on the
same tree reproduces the run, and on this tree the check exits 1
with exactly the divergences tabulated below. That failure is the
recorded state of this commit; an artifact joining or leaving the
divergent set is a change to explain, not a rounding difference.

## Measurement setup

- Tree: commit `3399917aefe93ea96666b7ce34bfd646f62632ba`
- Date: 2026-12-24
- Bench: Linux x86_64 (WSL2), 16 cores, 15 GB RAM, Zig 0.17.1
- Bench form: `OUTDIR` pointed at a local (ext4) disk so the two
  exported trees and their caches sit on a native filesystem;
  neither this nor the Zig binary path changes what is measured
- Command: `OUTDIR=<ext4 dir> bash scripts/run_reproducibility_check.sh`
  (defaults otherwise: per-invocation cap 1800 s, form c at -j6)
- Four builds of the same commit, fresh caches every time; each
  build runs the default step, `test-compile`, and the fuzz
  coverage driver build (`-Duse-fuzz=true -Doptimize=ReleaseSafe`),
  then hashes every file under `zig-out` (25 files)

## Results

I = byte-identical to build a1, D = diverges from build a1.

| Artifact | a: repeat | b: path | c: -j6 |
|----------|-----------|---------|--------|
| bin/zygos_coverage_driver | I | D | I |
| the other 24 artifacts (16 in bin/, 3 in lib/, 5 in test_bin/) | D | D | D |

So: no artifact the default build produces is reproducible bit for
bit today, under any of the three forms. The coverage driver is
reproducible at a fixed path (identical in forms a and c, and in
every same-path repeat measured: 6 of 6 across this unit's runs)
and diverges only across paths. Per-build elapsed on this bench:
default step 103 s, test-compile 5-19 s, coverage driver 66 s.

Build a1 hashes, verbatim (the other runs' tables are in the run
record next to this baseline's evidence):

```
05b15a0897dd177c786c1bddcfb26824fda8020df7b602e7caa569121492ce6a  ./bin/aot_bench_test
332d9880f278ed21f1d650f6ecb2bc073dc5c1dfdeb982df96c5120990a674f2  ./bin/benchmark
0f4a4bad805fb064cc0418828ea5a1a255bbc1c1fd9d185eed226dc8cc4a02f2  ./bin/cold_startup_bench
1b88c07dd40d03c07c4328b58308802c5daca1c01200cf65d523ff06e3837515  ./bin/containerd-shim-zygos-v1
abe2df46d807b29b01d33080f23a91d619404c96f3d060fa74794b49674b6521  ./bin/diff_fuzz
c096f3caa87018929f054c96a3bb1a6b9836c288bc85a4cad6386c6069d77a96  ./bin/edge_server_stress_bench
7bd1f12adaa4f1135ba8c4eab99241ebde9e57b0d7fa584e8c777ffbde390161  ./bin/ffi_test
4c486d0caf10652ee80540157460675632bf738e3c2c097e44846a8e6933f24e  ./bin/heavy_cloud_disadvantage_bench
de63d2bd2a969f05d689b3f567a46b818ac0cdf2fc0d2a96e2bf840b1da8a6b1  ./bin/llvm_tier3_bench
8b9bd5be29fa39111a6901a6112b5ab7ecdd40f4eb1d791f29f45c04e02771d6  ./bin/osr_test
ba495a08e0ea71947f02c710bc8c8332513ad78213ce48a2820ae48ecc07bfbb  ./bin/sightglass-adapter-bench
1dbea51f002d7b7882da22371fb4311e6ee4d827944d16afc08bf4f780690869  ./bin/sightglass-runner
6627c48f9279f4671522e387f4c089d64d105ff3f8f993eb6c92f44f7df19645  ./bin/spec_runner
abe18a0809903d8b58a7051c8457bed1251b5b3230f0c7d9657bdbcbef684c91  ./bin/unbiased_realworld_disadvantage_bench
aacdc5a53d08e893355883fc38bd736993b96bc5239fb57705196f3195e20279  ./bin/wasm_c_api_test
dc945fe39abffac395f72f8122bd14cbdbdf34aad39c0c2d225b9b70c0163758  ./bin/zygos
9aaf2fe332c642a7a422f6a444947fa3bd4fb69e14d271f4bb1aedb21cdadc1b  ./bin/zygos_coverage_driver
66ce197138877e8a0e7d0d2a943f5b4c5fe507085498f476586571491c90b7ba  ./lib/libzygos.a
aa06027933a567d77fc4b9980f044bcab601b39a5f097d3af93401dcbf0aa8c3  ./lib/libzygos.so
882304a55e0f69da5cffc4cb0de1ebc3c0fb680563d68e83e8f23a3ec6dd31e3  ./lib/libzygos_fuzz_target.a
e4c4d93389df43603e2e1b74848fd70d1434a5d50b47ea20ded4c07e85aafe4e  ./test_bin/aot_arm64_cross_arch_test
54fa288e53d220c296c62e87a163cd008bc7c14ca7b46c4533e96e21932807e2  ./test_bin/basic_test
c40e167d5ab2f92f26c685514a4d4b4b0e242efd6c6d204b457d5450c79f9e41  ./test_bin/host_c_call_aapcs64_test
6c07d5bf394fe51e9cc2a477f5708565faaa325adccda37b4f8dcc126c05a104  ./test_bin/jit_copysign_arm64_test
cc5531041b2b8c24a0122c6931cc1f8d4516f749779721b1cba802497b816b8c  ./test_bin/phase31_test
```

## Where the differences live (derived on the parent commit)

The byte-level derivation was done on the parent commit `129759b`
(the check's table there is the same in every class) and re-confirmed
in class on this commit. Two sources, both in the Zig 0.17.1
toolchain; none in this tree's build definition remains (see the
third item).

1. **Anonymous naming and layout order (toolchain).** The compiler
   numbers anonymous declarations per compilation process, and the
   numbering varies between processes: 7,030 `__anon_<N>` symbol
   names differ between two same-path builds of `zygos`, and the
   DWARF names of inferred error sets differ in membership (the
   name records the set as inferred when the type was emitted).
   The same variation permutes the link layout: on `libzygos.so`
   the named-symbol map (name -> type, size; 9,477 entries) and the
   anonymous-symbol size multiset (3,733 entries) are identical
   across builds while `.text` bytes differ at equal size - the
   same code, placed in a different order. It reaches the loadable
   layout of every Debug artifact, the main executable included,
   though not in every pair: on `129759b` one same-path pair of
   `zygos` had every loadable section identical (stripped copies
   byte-identical), while on this commit the same-path pair differs
   in `.text` size by 9 bytes and in 389,345 stripped bytes. The
   variation persists at `-j1` (a serial pair diverged in all 20
   files it built), so the build graph's parallelism is not the
   lever; the build runner's own maker process also carries a
   per-invocation `--seed` (observed in its argv). No option in
   this tree's build definition feeds or controls this numbering.
2. **DWARF build-path embedding (toolchain).** Debug info records
   the checkout path. Across the two trees the coverage driver's
   only differing strings are the two tree paths in `.debug_str`
   (`<tree>/src`, `<tree>/fuzz/coverage`); every non-debug section,
   `.symtab` included, is byte-identical, and the section sizes do
   not change. This is the whole of the driver's cross-path
   divergence, and the reason the coverage baseline could record
   the driver hash differing between two runs whose only differing
   input was a directory: at a fixed path the driver is stable.
   The shipped build API of Zig 0.17.1 exposes no prefix-map option
   for the native compiler's DWARF (no `prefix_map` anywhere in
   `std/Build/Module.zig`, `std/Build.zig` or
   `std/Build/Step/Compile.zig`), so there is no build-side switch
   to normalize it with.
3. **The one source that was ours - fixed in this commit.** Every
   test artifact is named `test`, and `test-compile` installed the
   five `install_bin` binaries to the same path
   `zig-out/test_bin/test`: the file left there was whichever
   install finished last (three different winners observed across
   six builds: basic_test four times, jit_copysign_arm64_test and
   aot_arm64_cross_arch_test once each). `3399917` installs each
   under its root source file's name, as `hw_bins` already did;
   the table above is the after-state - five named files, present
   in every run. Their bytes still diverge by source 1.

Ruled out by measurement, not assumption: timestamps (archive
member headers in `libzygos.a` carry mtime 0; the coverage driver
stays identical across runs minutes apart; no build-id note exists
in the measured ELFs) and generated build options (the
`build_options` object carries only booleans and enums - no path,
no version string, no timestamp reaches it).

## Not measured

- Other targets and platforms: Windows and macOS artifacts and the
  cross-compiled binaries (unikernels, wasm) are not built by this
  run; only the host (Linux x86_64) default target is measured.
- Optimized forms of the main artifacts: the default step and
  test-compile are measured in Debug; the only optimized artifact
  measured is the coverage driver (ReleaseSafe). ReleaseFast and
  ReleaseSafe forms of `zygos` and the libraries are not measured.
- A second machine: all builds ran on one host. Whether two hosts
  with the same toolchain agree at a fixed path is not measured.
- Warm caches: every build here starts from fresh caches. The
  coverage route's observed driver-hash difference between two
  warm-cache runs (fuzz coverage baseline) is consistent with
  source 2 through the cache directory, but that route is not
  re-measured by this check.
