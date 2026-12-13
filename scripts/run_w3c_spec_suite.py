#!/usr/bin/env python3
"""
ZYGOS W3C Official Spec Testsuite Runner.
Validates official W3C `.wast.json` manifests in `tests/w3c_official_spec/`
and executes the ZYGOS spec runner via `zig build test-w3c-spec`.
"""

import os
import subprocess
import sys

REPO_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
SPEC_DIR = os.path.join(REPO_ROOT, "tests", "w3c_official_spec")


def validate_spec_manifests():
    if not os.path.isdir(SPEC_DIR):
        print(f"[Error] Official W3C spec directory not found: {SPEC_DIR}", file=sys.stderr)
        return False

    manifests = [f for f in os.listdir(SPEC_DIR) if f.endswith(".wast.json")]
    wast_files = [f for f in os.listdir(SPEC_DIR) if f.endswith(".wast")]
    print(f"[+] Found {len(manifests)} `.wast.json` manifests and {len(wast_files)} `.wast` files in {SPEC_DIR}.")

    if not manifests:
        print(
            "[Error] No `.wast.json` manifests found. Convert `.wast` files with `wasm-tools json-from-wast` first.",
            file=sys.stderr,
        )
        return False
    return True


def run_spec_compliance():
    print("[+] Executing ZYGOS W3C Spec Runner (`zig build test-w3c-spec --summary all`)...")
    proc = subprocess.run(
        ["zig", "build", "test-w3c-spec", "--summary", "all"],
        cwd=REPO_ROOT,
    )
    return proc.returncode


if __name__ == "__main__":
    if not validate_spec_manifests():
        sys.exit(1)
    sys.exit(run_spec_compliance())
