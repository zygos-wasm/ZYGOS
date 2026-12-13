#!/usr/bin/env python3
"""
Fetch and verify pinned real-world WebAssembly binaries against expected SHA-256 digests.
"""

import hashlib
import os
import sys
import urllib.request

TARGETS = {
    "sqlite3.wasm": {
        "url": "https://cdn.jsdelivr.net/npm/sql.js@1.8.0/dist/sql-wasm.wasm",
        "sha256": "18fc45ef410e6015296dad9fa775684c96e71e7007b99f2d87799a18a354e750",
        "min_bytes": 100_000,
    },
    "ffmpeg_core.wasm": {
        "url": "https://cdn.jsdelivr.net/npm/@ffmpeg/core@0.11.0/dist/ffmpeg-core.wasm",
        "sha256": "8d85fba826779d840911826f4b6d3d2e21d417b601897c3f668629a5ea8062d1",
        "min_bytes": 1_000_000,
    },
    "lua54.wasm": {
        "url": "https://cdn.jsdelivr.net/npm/wasmoon@1.16.0/dist/glue.wasm",
        "sha256": "95f3f19ddb740125883bc41d5ec670cd0828e7b58c8bdad385323cbff497b55c",
        "min_bytes": 100_000,
    },
    "tfjs_backend.wasm": {
        "url": "https://cdn.jsdelivr.net/npm/@tensorflow/tfjs-backend-wasm@4.17.0/dist/tfjs-backend-wasm.wasm",
        "sha256": "70a5d516060464e5269f01c74bac1772d6b8ab6cb612acf16b5cdaf61f78d892",
        "min_bytes": 100_000,
    },
}


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(65536)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def fetch_binaries():
    out_dir = os.path.join("tests", "real_world_wasm")
    os.makedirs(out_dir, exist_ok=True)
    failures = 0

    for name, spec in TARGETS.items():
        dest = os.path.join(out_dir, name)
        expected_sha = spec["sha256"]

        if os.path.exists(dest):
            actual_sha = sha256_file(dest)
            if actual_sha == expected_sha:
                print(f"Binary {name} verified ({os.path.getsize(dest):,} bytes, sha256={actual_sha[:16]}...)")
                continue
            print(f"[Warning] Checksum mismatch for existing {name}; re-downloading...", file=sys.stderr)

        tmp_dest = dest + ".tmp"
        try:
            print(f"Downloading {name} from {spec['url']}...")
            req = urllib.request.Request(spec["url"], headers={"User-Agent": "ZYGOS-Fetcher/1.0"})
            with urllib.request.urlopen(req, timeout=30) as resp:
                data = resp.read()
            if len(data) < spec["min_bytes"] or not data.startswith(b"\x00asm"):
                raise ValueError(f"Invalid WASM payload size/magic ({len(data)} bytes)")
            actual_sha = hashlib.sha256(data).hexdigest()
            if actual_sha != expected_sha:
                raise ValueError(f"SHA-256 mismatch: expected {expected_sha}, got {actual_sha}")
            with open(tmp_dest, "wb") as f:
                f.write(data)
            os.replace(tmp_dest, dest)
            print(f"Downloaded and verified {name}: {len(data):,} bytes (sha256={actual_sha[:16]}...)")
        except Exception as e:
            if os.path.exists(tmp_dest):
                os.remove(tmp_dest)
            print(f"Error downloading {name}: {e}", file=sys.stderr)
            failures += 1

    return 1 if failures > 0 else 0


if __name__ == "__main__":
    sys.exit(fetch_binaries())
