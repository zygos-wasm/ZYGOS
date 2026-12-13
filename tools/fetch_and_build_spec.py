#!/usr/bin/env python3
"""
Automation script for fetching and building official W3C WebAssembly
specification test suites into tests/w3c_official_spec using wasm-tools or wast2json.
"""

import argparse
import json
import os
import shutil
import subprocess
import sys
import urllib.request

SPEC_CORE_BASE_URL = "https://raw.githubusercontent.com/WebAssembly/spec/main/test/core/"
TARGET_DIR = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tests", "w3c_official_spec"))

CORE_TEST_FILES = [
    "i32.wast", "i64.wast", "f32.wast", "f64.wast",
    "f32_bitwise.wast", "f64_bitwise.wast", "f32_cmp.wast", "f64_cmp.wast",
    "int_exprs.wast", "int_literals.wast", "float_exprs.wast", "float_literals.wast",
    "float_misc.wast", "conversions.wast", "block.wast", "loop.wast",
    "br.wast", "br_if.wast", "br_table.wast", "call.wast", "call_indirect.wast",
    "func.wast", "local_get.wast", "local_set.wast", "local_tee.wast",
    "global.wast", "memory.wast", "memory_size.wast", "memory_grow.wast",
    "memory_trap.wast", "table.wast", "table_get.wast", "table_set.wast",
    "table_size.wast", "table_grow.wast", "elem.wast", "data.wast",
    "select.wast", "unreachable.wast", "nop.wast", "return.wast",
]


def fetch_missing_wast(target_dir):
    downloaded = 0
    for fname in CORE_TEST_FILES:
        dest = os.path.join(target_dir, fname)
        if os.path.exists(dest) and os.path.getsize(dest) > 0:
            continue
        url = SPEC_CORE_BASE_URL + fname
        req = urllib.request.Request(url, headers={"User-Agent": "ZYGOS-W3C-Spec-Sync/1.0"})
        with urllib.request.urlopen(req, timeout=30) as resp:
            data = resp.read()
        with open(dest, "wb") as f:
            f.write(data)
        downloaded += 1
        print(f"Downloaded {fname} ({len(data)} bytes)")
    return downloaded


def convert_wast_files(target_dir):
    wasm_tools = shutil.which("wasm-tools")
    wast2json = shutil.which("wast2json")
    if not wasm_tools and not wast2json:
        return None

    wast_files = sorted(f for f in os.listdir(target_dir) if f.endswith(".wast"))
    converted = 0
    for fname in wast_files:
        json_name = fname + ".json"
        if wasm_tools:
            cmd = [wasm_tools, "json-from-wast", fname, "--wasm-dir", target_dir, "-o", json_name]
        else:
            cmd = [wast2json, fname, "-o", json_name]
        result = subprocess.run(cmd, cwd=target_dir, capture_output=True, text=True, shell=False)
        if result.returncode != 0:
            print(f"Warning: failed converting {fname}: {result.stderr.strip()}")
            continue
        converted += 1
    return converted


def validate_existing_manifests(target_dir):
    manifests = sorted(f for f in os.listdir(target_dir) if f.endswith(".wast.json"))
    total_commands = 0
    for manifest in manifests:
        manifest_path = os.path.join(target_dir, manifest)
        with open(manifest_path, "r", encoding="utf-8") as f:
            data = json.load(f)
        cmds = data.get("commands", [])
        total_commands += len(cmds)
    return len(manifests), total_commands


def main():
    parser = argparse.ArgumentParser(description="Fetch and compile official W3C WebAssembly spec tests.")
    parser.add_argument("--fetch", action="store_true", help="Download missing core .wast files from WebAssembly/spec.")
    args = parser.parse_args()

    os.makedirs(TARGET_DIR, exist_ok=True)
    if args.fetch:
        fetch_missing_wast(TARGET_DIR)

    converted = convert_wast_files(TARGET_DIR)
    manifests, total_commands = validate_existing_manifests(TARGET_DIR)

    if manifests == 0:
        print("Error: no official .wast.json manifests found in tests/w3c_official_spec.")
        print("Install 'wasm-tools' or 'wast2json' (wabt) and re-run with --fetch.")
        sys.exit(1)

    if converted is None:
        print(f"Converter (wasm-tools/wast2json) not found on PATH; validated {manifests} existing manifests ({total_commands} commands).")
    else:
        print(f"Converted {converted} .wast suites; validated {manifests} manifests ({total_commands} commands) in {TARGET_DIR}.")


if __name__ == "__main__":
    main()
