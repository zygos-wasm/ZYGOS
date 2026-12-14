#!/usr/bin/env python3
"""Aggregate a coverage dump from zygos_coverage_driver into a per-file report.

The driver dumps the instrumented edge PCs (from the __sancov_pcs1 section
of the instrumented fuzz target) and the indices that fired while running
the seed corpus. This script symbolizes the PCs with llvm-symbolizer and
reports, per source file: instrumented edges, covered edges, and the
covered share. See fuzz/coverage/README.md for the full route.
"""

import argparse
import re
import subprocess
import sys
from collections import defaultdict


def parse_dump(path):
    total = None
    unmapped = 0
    pcs = {}
    seeds = []
    aggregate_hits = set()
    with open(path, "r", encoding="utf-8") as fh:
        first = fh.readline().strip()
        if first != "ZYGOS_COVERAGE_V1":
            raise SystemExit(f"{path}: not a ZYGOS_COVERAGE_V1 dump")
        for line in fh:
            parts = line.split()
            if not parts:
                continue
            kind = parts[0]
            if kind == "total":
                total = int(parts[1])
            elif kind == "unmapped":
                unmapped = int(parts[1])
            elif kind == "pc":
                pcs[int(parts[1])] = int(parts[2], 16)
            elif kind == "seed":
                seeds.append((parts[1], int(parts[2])))
            elif kind == "ahit":
                aggregate_hits.add(int(parts[1]))
            elif kind == "end":
                break
    if total is None:
        raise SystemExit(f"{path}: missing total line")
    return total, unmapped, pcs, seeds, aggregate_hits


def symbolize(symbolizer, binary, addrs):
    """Return {addr: (file, line)} using llvm-symbolizer in batch mode."""
    proc = subprocess.run(
        [
            symbolizer,
            "--obj",
            binary,
            "--output-style=GNU",
            "--functions=none",
            "--inlining=false",
        ],
        input="".join(f"0x{a:x}\n" for a in addrs),
        capture_output=True,
        text=True,
    )
    if proc.returncode != 0:
        raise SystemExit(
            f"llvm-symbolizer failed (exit {proc.returncode}): {proc.stderr.strip()}"
        )
    lines = [ln.strip() for ln in proc.stdout.splitlines() if ln.strip() != ""]
    if len(lines) != len(addrs):
        raise SystemExit(
            f"llvm-symbolizer returned {len(lines)} locations for {len(addrs)} addresses"
        )
    result = {}
    for addr, loc in zip(addrs, lines):
        if loc.startswith("??"):
            result[addr] = (None, 0)
        else:
            # GNU style: path:line[:col], sometimes with a trailing
            # " (discriminator N)" suffix; strip it, then split line/col
            # from the right so paths containing ':' survive.
            rest = re.sub(r"\s*\(discriminator \d+\)$", "", loc)
            line_no = 0
            for _ in range(2):
                head, sep, tail = rest.rpartition(":")
                if sep and tail.isdigit():
                    if line_no == 0:
                        line_no = int(tail)
                    rest = head
                else:
                    break
            result[addr] = (rest, line_no)
    return result


def classify(path, repo_root):
    """Map a symbolized path to (report name, group)."""
    if path is None:
        return ("(no debug info)", "nodebug")
    p = path.replace("\\", "/")
    root = repo_root.replace("\\", "/").rstrip("/")
    if root and p.startswith(root + "/"):
        return (p[len(root) + 1 :], "repo")
    marker = "/lib/std/"
    idx = p.find(marker)
    if idx != -1:
        return ("zig-0.17.1/lib/std/" + p[idx + len(marker) :], "ziglib")
    idx = p.rfind("/lib/")
    if idx != -1 and "zig" in p[:idx]:
        return ("zig-0.17.1/lib/" + p[idx + len("/lib/") :], "ziglib")
    return (p, "other")


def pct(part, whole):
    return (100.0 * part / whole) if whole else 0.0


def table(out, rows):
    out.append("| file | instrumented | covered | covered % |")
    out.append("|---|---:|---:|---:|")
    for name, inst, cov in rows:
        out.append(f"| {name} | {inst} | {cov} | {pct(cov, inst):.1f} |")


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--binary", required=True, help="coverage driver binary (symbolization target)")
    ap.add_argument("--dump", required=True, help="dump written by zygos_coverage_driver")
    ap.add_argument("--symbolizer", default="llvm-symbolizer")
    ap.add_argument("--repo-root", default="", help="absolute path of the repo the binary was built from")
    ap.add_argument("--out", default="", help="write the markdown report here (default: stdout only)")
    args = ap.parse_args()

    total, unmapped, pcs, seeds, aggregate_hits = parse_dump(args.dump)
    if len(pcs) != total:
        raise SystemExit(f"dump lists {len(pcs)} PCs but total is {total}")

    mappable = sorted({addr for addr in pcs.values() if addr > 1})
    locations = symbolize(args.symbolizer, args.binary, mappable)

    per_file = {}  # name -> [instrumented, covered, group]
    groups = defaultdict(lambda: [0, 0])
    nodebug = 0
    for idx, addr in pcs.items():
        if addr <= 1:
            continue
        name, group = classify(locations[addr][0], args.repo_root)
        entry = per_file.setdefault(name, [0, 0, group])
        entry[0] += 1
        groups[group][0] += 1
        if locations[addr][0] is None:
            nodebug += 1
        if idx in aggregate_hits:
            entry[1] += 1
            groups[group][1] += 1

    covered = len(aggregate_hits)
    out = []
    out.append("# Fuzz target coverage report")
    out.append("")
    out.append(f"- Binary: `{args.binary}`")
    out.append(f"- Dump: `{args.dump}`")
    out.append(f"- Seeds run: {len(seeds)}")
    out.append(f"- Instrumented edges (counters in __sancov_cntrs): {total}")
    out.append(f"- Covered edges: {covered} ({pct(covered, total):.2f}%)")
    out.append(f"- Placeholder PCs (value 1, no source location): {unmapped}")
    out.append(f"- Edges symbolized to no debug info: {nodebug}")
    out.append("")
    out.append("## Group totals")
    out.append("")
    out.append("| group | instrumented | covered | covered % |")
    out.append("|---|---:|---:|---:|")
    for group, title in (
        ("repo", "repository sources"),
        ("ziglib", "Zig 0.17.1 library/runtime"),
        ("other", "other"),
        ("nodebug", "no debug info"),
    ):
        inst, cov = groups[group]
        if inst:
            out.append(f"| {title} | {inst} | {cov} | {pct(cov, inst):.1f} |")
    out.append("")
    for group, title in (
        ("repo", "Repository sources"),
        ("ziglib", "Zig 0.17.1 library / runtime"),
        ("other", "Other"),
    ):
        rows = sorted(
            (
                (name, v[0], v[1])
                for name, v in per_file.items()
                if v[2] == group
            ),
            key=lambda r: (-r[1], r[0]),
        )
        if not rows:
            continue
        out.append(f"## Per file: {title}")
        out.append("")
        table(out, rows)
        out.append("")
    zero = sorted(
        name
        for name, v in per_file.items()
        if v[2] == "repo" and v[0] > 0 and v[1] == 0
    )
    out.append("## Repository files with zero covered edges")
    out.append("")
    if zero:
        for name in zero:
            out.append(f"- {name} ({per_file[name][0]} instrumented)")
    else:
        out.append("(none)")
    out.append("")
    out.append("## Per seed")
    out.append("")
    out.append("| seed | edges hit |")
    out.append("|---|---:|")
    for name, hits in seeds:
        out.append(f"| {name} | {hits} |")
    out.append("")

    text = "\n".join(out)
    if args.out:
        with open(args.out, "w", encoding="utf-8") as fh:
            fh.write(text)
    sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
