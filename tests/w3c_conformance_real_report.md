# W3C WebAssembly Specification Conformance Report

- **Engine**: ZYGOS Multi-Tier WebAssembly Engine
- **Official Spec Source**: WebAssembly/spec core testsuite (every `.wast.json` manifest in `tests/w3c_official_spec`)
- **Total Spec Assertions Executed**: 19301
- **Passed Assertions**: 19301
- **Failed Assertions**: 0
- **Skipped Assertions**: 731 (`text/.wat` format: 662; uninstantiated Wasm 3.0/`0x63`/`0x64` prerequisite modules: 47; unsupported ref/`v128` NaN JSON values: 22)
- **Unparsed Manifests**: 0
- **Module Load/Instantiate Errors**: 9 (Wasm 3.0 typed-ref `0x63`/`0x64` / `module_definition` manifests)
- **Conformance Rate (passed / executed)**: 100.00%
