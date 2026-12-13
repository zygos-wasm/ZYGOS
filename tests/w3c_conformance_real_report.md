# W3C WebAssembly Specification Conformance Report

- **Engine**: ZYGOS Multi-Tier WebAssembly Engine
- **Official Spec Source**: WebAssembly/spec core testsuite (every `.wast.json` manifest in `tests/w3c_official_spec`)
- **Total Spec Assertions Executed**: 19338
- **Passed Assertions**: 19326
- **Failed Assertions**: 12
- **Skipped Assertions**: 694 (`text/.wat` format: 662; uninstantiated Wasm 3.0/`0x63`/`0x64` prerequisite modules: 30; unsupported ref/`v128` NaN JSON values: 2)
- **Unparsed Manifests**: 0
- **Module Load/Instantiate Errors**: 1 (failed modules: ref_null.wast.1.wasm)
- **Conformance Rate (passed / executed)**: 99.94%
