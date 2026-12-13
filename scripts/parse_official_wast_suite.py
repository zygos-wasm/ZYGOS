#!/usr/bin/env python3
"""
Convert official W3C `.wast` spec files in `tests/w3c_official_spec/` into
`.wast.json` manifests and compiled `.wasm` modules using `wasm-tools json-from-wast`.
"""

import json
import os
import shutil
import subprocess
import sys
import tempfile


def process_all_wast():
    wasm_tools = shutil.which("wasm-tools")
    if not wasm_tools:
        print(
            "[Error] `wasm-tools` executable not found in PATH. "
            "Install `wasm-tools` (https://github.com/bytecodealliance/wasm-tools) before regenerating `.wast.json` manifests. "
            "Existing manifests were left untouched.",
            file=sys.stderr,
        )
        return 1

    dir_path = os.path.join("tests", "w3c_official_spec")
    if not os.path.isdir(dir_path):
        print(f"[Error] Spec directory not found: {dir_path}", file=sys.stderr)
        return 1

    wast_files = sorted(f for f in os.listdir(dir_path) if f.endswith(".wast"))
    if not wast_files:
        print(f"[Error] No `.wast` files found in {dir_path}", file=sys.stderr)
        return 1

    total_commands = 0
    file_count = 0
    failures = []

    for fname in wast_files:
        wast_path = os.path.join(dir_path, fname)

        with tempfile.TemporaryDirectory(prefix="zygos_wast_") as tmp_dir:
            tmp_json = os.path.join(tmp_dir, fname + ".json")
            proc = subprocess.run(
                [wasm_tools, "json-from-wast", wast_path, "--output", tmp_json, "--wasm-dir", tmp_dir],
                capture_output=True,
                text=True,
            )
            if proc.returncode != 0:
                failures.append((fname, proc.stderr.strip() or f"exit {proc.returncode}"))
                continue

            try:
                with open(tmp_json, "r", encoding="utf-8") as f:
                    manifest = json.load(f)
            except Exception as exc:
                failures.append((fname, f"invalid JSON output: {exc}"))
                continue

            for entry in os.listdir(tmp_dir):
                src_entry = os.path.join(tmp_dir, entry)
                dst_entry = os.path.join(dir_path, entry)
                if os.path.isfile(src_entry):
                    shutil.copy2(src_entry, dst_entry)

            total_commands += len(manifest.get("commands", []))
            file_count += 1

    print(f"Processed {file_count}/{len(wast_files)} official `.wast` files via wasm-tools ({total_commands:,} commands).")
    if failures:
        print(f"[Warning] {len(failures)} files failed conversion:", file=sys.stderr)
        for fname, reason in failures:
            print(f"  - {fname}: {reason}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(process_all_wast())
