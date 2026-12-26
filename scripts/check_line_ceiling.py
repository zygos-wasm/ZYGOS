#!/usr/bin/env python3
"""
Line ceiling guard: no source file in the guarded roots may exceed
800 total lines, counted with splitlines (the house counting rule:
total lines, never non-empty lines).

Pre-existing files above the ceiling are named in EXCEPTIONS below.
An exception is an explicit list entry, never a silent discovery:
an exception whose file drops to or below the ceiling (or vanishes)
is stale and fails the guard, so the list cannot rot. Vendored
corpora are excluded by directory in VENDORED_DIRS: they are not
house-authored code and the ceiling does not govern them.

Exit code 0 when every counted file is at or below the ceiling
(modulo the named exceptions); 1 otherwise, naming each offender.
"""

import os
import sys

CEILING = 800

ROOTS = ["src", "tests", "tools", "build"]
EXTRA_FILES = ["build.zig"]

# Vendored corpora (not house-authored; excluded from the ceiling).
VENDORED_DIRS = [
    "tests/w3c_official_spec",
]

# Pre-existing files above the ceiling, measured on the base head
# with this same counting rule (splitlines, total lines). Splitting
# one of these is its own change; until then it is named here.
EXCEPTIONS = {
    "tests/aot_arm64_cross_arch_test.zig": 1233,
    "tests/aot_llvm_test.zig": 1098,
    "tests/bg_jit_test.zig": 850,
    "tests/diff_fuzz.zig": 916,
    "tests/gdb_server_test.zig": 2412,
    "tests/jit_codegen_test.zig": 834,
    "tests/jit_dynamic_test.zig": 1872,
    "tests/live_migration_test.zig": 954,
    "tests/neuro_jit_test.zig": 1323,
    "tests/oci_test.zig": 856,
    "tests/opcodes_test.zig": 839,
    "tests/phase23_test.zig": 1079,
    "tests/zkwasm_soundness_test.zig": 820,
}


def count_lines(path):
    """Total lines by splitlines, or None for non-UTF-8 (binary) files."""
    try:
        with open(path, "rb") as handle:
            data = handle.read()
    except OSError:
        return None
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        return None
    return len(text.splitlines())


def main():
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    vendored = tuple(
        os.path.join(repo_root, entry) + os.sep for entry in VENDORED_DIRS
    )

    counted = 0
    violations = []
    seen_exceptions = set()

    def visit(path):
        nonlocal counted
        if path.startswith(vendored):
            return
        lines = count_lines(path)
        if lines is None:
            return
        counted += 1
        rel = os.path.relpath(path, repo_root).replace(os.sep, "/")
        if rel in EXCEPTIONS:
            seen_exceptions.add(rel)
            if lines <= CEILING:
                violations.append(
                    f"{rel}: stale exception "
                    f"(now {lines} lines, at or below the {CEILING} ceiling); "
                    f"remove it from EXCEPTIONS in scripts/check_line_ceiling.py"
                )
            return
        if lines > CEILING:
            violations.append(
                f"{rel}: {lines} lines (ceiling {CEILING})"
            )

    for root in ROOTS:
        base = os.path.join(repo_root, root)
        for dirpath, _dirnames, filenames in os.walk(base):
            for name in filenames:
                visit(os.path.join(dirpath, name))
    for extra in EXTRA_FILES:
        visit(os.path.join(repo_root, extra))

    for rel in sorted(set(EXCEPTIONS) - seen_exceptions):
        violations.append(
            f"{rel}: stale exception (file not found); "
            f"remove it from EXCEPTIONS in scripts/check_line_ceiling.py"
        )

    if violations:
        print("line ceiling check FAILED:")
        for violation in violations:
            print(f"  {violation}")
        return 1
    print(
        f"line ceiling check OK: {counted} files counted, "
        f"ceiling {CEILING}, {len(EXCEPTIONS)} named exceptions"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
