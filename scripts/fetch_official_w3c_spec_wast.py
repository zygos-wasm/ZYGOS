#!/usr/bin/env python3
"""
Fetch official W3C WebAssembly `.wast` spec files with timeout, size, and SHA-256 reporting.
"""

import hashlib
import os
import sys
import urllib.request

SPEC_FILES = [
    "i32.wast",
    "i64.wast",
    "f32.wast",
    "f64.wast",
    "block.wast",
    "loop.wast",
    "br.wast",
    "br_if.wast",
    "select.wast",
    "nop.wast",
]

BASE_URL = "https://raw.githubusercontent.com/WebAssembly/spec/main/test/core/"


def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()


def fetch_official_wast():
    out_dir = os.path.join("tests", "w3c_official_spec")
    os.makedirs(out_dir, exist_ok=True)
    failures = 0

    for fname in SPEC_FILES:
        dest = os.path.join(out_dir, fname)
        if os.path.exists(dest) and os.path.getsize(dest) > 100:
            with open(dest, "rb") as f:
                digest = sha256_bytes(f.read())
            print(f"Official .wast file {fname} present ({os.path.getsize(dest):,} bytes, sha256={digest[:16]}...)")
            continue

        tmp_dest = dest + ".tmp"
        try:
            url = BASE_URL + fname
            req = urllib.request.Request(url, headers={"User-Agent": "ZYGOS-Spec-Fetcher/1.0"})
            with urllib.request.urlopen(req, timeout=30) as resp:
                data = resp.read()
            if len(data) < 64 or (b"(module" not in data and b"(assert_" not in data):
                raise ValueError(f"Downloaded payload for {fname} does not look like valid .wast ({len(data)} bytes)")
            digest = sha256_bytes(data)
            with open(tmp_dest, "wb") as f:
                f.write(data)
            os.replace(tmp_dest, dest)
            print(f"Downloaded {fname}: {len(data):,} bytes (sha256={digest[:16]}...)")
        except Exception as e:
            if os.path.exists(tmp_dest):
                os.remove(tmp_dest)
            print(f"Error downloading {fname}: {e}", file=sys.stderr)
            failures += 1

    return 1 if failures > 0 else 0


if __name__ == "__main__":
    sys.exit(fetch_official_wast())
