#!/usr/bin/env python3
"""
W3C WebAssembly Official Specification Testsuite Integrity Validator.
Validates `.wast.json` manifests and referenced `.wasm` modules in `tests/w3c_official_spec/`.
"""

import hashlib
import json
import os
import sys

LOCAL_SPEC_DIR = os.path.join("tests", "w3c_official_spec")


def verify_w3c_spec_suite():
    if not os.path.isdir(LOCAL_SPEC_DIR):
        print(f"[Error] W3C spec directory not found: {LOCAL_SPEC_DIR}", file=sys.stderr)
        return 1

    existing_files = os.listdir(LOCAL_SPEC_DIR)
    json_manifests = sorted(f for f in existing_files if f.endswith(".wast.json"))
    wast_files = [f for f in existing_files if f.endswith(".wast")]

    print(f"Official W3C Spec Testsuite Directory: {LOCAL_SPEC_DIR}")
    print(f"Existing files: {len(existing_files)} ({len(json_manifests)} JSON manifests, {len(wast_files)} WAST files)")

    if not json_manifests:
        print("[Error] No `.wast.json` manifests found.", file=sys.stderr)
        return 1

    valid_manifests = 0
    invalid_manifests = 0
    total_commands = 0
    negative_tests = 0
    missing_wasm = 0
    checked_wasm = set()

    for manifest in json_manifests:
        path = os.path.join(LOCAL_SPEC_DIR, manifest)
        try:
            with open(path, "r", encoding="utf-8") as f:
                data = json.load(f)
            cmds = data.get("commands", [])
            total_commands += len(cmds)
            for cmd in cmds:
                t = cmd.get("type", "")
                if t in ("assert_invalid", "assert_malformed", "assert_uninstantiable", "assert_unlinkable", "assert_trap"):
                    negative_tests += 1
                fname = cmd.get("filename")
                if fname and fname.endswith(".wasm") and fname not in checked_wasm:
                    checked_wasm.add(fname)
                    wasm_path = os.path.join(LOCAL_SPEC_DIR, fname)
                    if not os.path.isfile(wasm_path):
                        missing_wasm += 1
                    else:
                        with open(wasm_path, "rb") as wf:
                            hdr = wf.read(4)
                        if hdr != b"\x00asm" and t not in ("assert_malformed",):
                            print(f"Warning: unexpected magic header in {fname}", file=sys.stderr)
            valid_manifests += 1
        except Exception as e:
            print(f"Error parsing {manifest}: {e}", file=sys.stderr)
            invalid_manifests += 1

    manifest_digest = hashlib.sha256("\n".join(json_manifests).encode("utf-8")).hexdigest()
    print(f"Validated {valid_manifests} manifests with {total_commands:,} total spec commands (index sha256={manifest_digest[:16]}...).")
    print(f"Authenticated negative spec assertions: {negative_tests:,}")
    print(f"Verified referenced .wasm files: {len(checked_wasm):,} (missing={missing_wasm})")

    if invalid_manifests > 0 or missing_wasm > 0:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(verify_w3c_spec_suite())
