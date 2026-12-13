# Contributing to ZYGOS

Thank you for your interest in contributing to **ZYGOS** — a high-performance, secure WebAssembly runtime written in Zig!

All contributions — bug reports, feature requests, documentation improvements, and code — are welcome.

---

## Development Prerequisites

- **Zig 0.17.1** (exact version required): [Download from ziglang.org](https://ziglang.org/download/)
- Windows, macOS, or Linux (all are supported and CI-tested)
- Optional: LLVM 16+ for AOT backend integration tests

Verify your setup:
```bash
zig version  # Must output 0.17.1
zig build test --summary all  # All library tests must pass
```

---

## Contribution Workflow

1. **Fork** the repository on GitHub.
2. **Create a branch** with a descriptive name:
   ```bash
   git checkout -b feat/my-new-feature
   # or
   git checkout -b fix/issue-123-description
   ```
3. **Make your changes** following the Code Style guidelines below.
4. **Run the full test suite** before submitting:
   ```bash
   zig build test --summary all
   ```
   All tests must pass with zero memory leaks.
5. **Commit** with a clear, conventional message:
   ```
   feat(jit): add ARM64 NEON vector instruction support
   fix(gdb): resolve race condition in RSP ACK ordering
   docs(readme): update test count badge
   ```
6. **Open a Pull Request** against the `main` branch.

---

## Architecture Overview

Before contributing, familiarize yourself with the key source files:

| File | Responsibility |
|---|---|
| `src/decoder.zig` | Binary WASM parser (LEB128, sections, UTF-8 validation) |
| `src/validator.zig` | Static type checker and semantic validator |
| `src/vm.zig` | Interpreter loop, memory, tables, GC, SIMD, atomics |
| `src/jit.zig` | Two-tier JIT compiler (Baseline + SSA Optimizer) |
| `src/aot.zig` | AOT compiler frontend |
| `src/gdb.zig` | GDB Remote Serial Protocol server |
| `src/dwarf.zig` | DWARF v4 debug symbol parser |
| `src/wasi.zig` | WASI Preview 1 syscall implementation |
| `src/zygos.zig` | Public API surface |
| `src/zygos.h` | ABI-stable C FFI header |

The implementation is organized in 29 phases.

---

## Code Style

ZYGOS follows the **Zig standard style** enforced by `zig fmt`:
```bash
zig fmt src/ tests/
```

Additional conventions:
- **No heap allocations in hot paths** — pass `Allocator` explicitly, use arenas where possible.
- **Error propagation** — always use `try` / `catch`, never ignore errors silently.
- **No panic in library code** — use `error` union returns instead of `unreachable` in public APIs.
- **Safety over performance** — bounds-check all memory accesses; the JIT and AOT handle performance.
- **Cross-platform** — all code must compile on `x86_64-windows`, `x86_64-linux`, `aarch64-macos`.

---

## Testing Requirements

Every new feature or bug fix **must** include a corresponding test:

| Area | Test file | What to add |
|---|---|---|
| Decoder | `tests/decoder_test.zig` | Section or LEB128 edge cases |
| Validator | `tests/validator_test.zig` | Type errors or new instructions |
| VM opcodes | `tests/opcodes_test.zig` | New opcode execution |
| Sandbox | `tests/sandbox_test.zig` | Security invariant checks |
| WASI | `tests/wasi_test.zig` | Syscall behavior |
| JIT / AOT | `tests/aot_bench_test.zig` | Compilation and execution |
| Debugger | `tests/gdb_test.zig` | RSP protocol commands |
| DWARF | `tests/dwarf_test.zig` | Parsing edge cases |

Run the specific test file during development:
```bash
zig build test --summary all 2>&1 | grep "my_test_name"
```

---

## Reporting Bugs

Use the [GitHub Issues](https://github.com/zygos/zygos/issues) tracker. Please include:
1. **ZYGOS version** (`zig build --version` or commit hash)
2. **Operating system and architecture**
3. **Minimal reproducible WASM bytecode** or Zig snippet
4. **Expected vs. actual behavior**
5. **Full error output** including stack traces

For **security vulnerabilities**, follow the [Security Policy](SECURITY.md) — do **not** use public issues.

---

## Community & Discussions

- **GitHub Discussions** — Architecture proposals, feature requests, Q&A
- **GitHub Issues** — Concrete bug reports with reproduction steps
- **Pull Requests** — Code contributions and reviews

---

## Governance & Community

ZYGOS is an open-source project operating under an **Open Consensus Governance Model** aligned with the **Bytecode Alliance** principles. 

- Learn more about decision-making, Maintainer roles, and the RFC process in [GOVERNANCE.md](GOVERNANCE.md).
- Architectural changes require an RFC under [`rfcs/`](rfcs).

---

## License

By contributing to ZYGOS, you agree that your contributions will be licensed under the [Apache License, Version 2.0](LICENSE).
