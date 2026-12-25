#!/usr/bin/env python3
"""Extract every code block from the repository's markdown documents.

Companion of scripts/run_executable_docs.sh. The extraction walks every
.md file in the tree and collects fenced blocks (``` or ~~~, including
fences indented inside lists) and top-level indented blocks, keyed by
repository-relative path and the line of the opening fence.

Every block outside the vendored files must appear in the classification
table below, with the language the table expects. A block with no entry,
an entry with no block, or a language mismatch is a loud failure: the
census and the classification can never drift apart silently.

Vendored files (the upstream Zig release notes shipped under docs/) are
classified whole-file as "vendored" and are not written out.

Usage: extract_doc_examples.py <repo_root> <out_dir>
Writes one file per non-vendored block plus manifest.tsv in <out_dir>:
relpath, fence line, language, class, note, extracted file name
(unit-separator delimited).
"""
import os
import re
import sys

VENDORED_FILES = {
    "docs/zig_0_16_0_release_notes.md",
    "docs/zig_0_17_0_release_notes.md",
}
VENDORED_NOTE = ("Upstream Zig release notes shipped as reference; the "
                 "examples exercise the Zig toolchain, not this API.")

# (relpath, fence line) -> (expected language, class, note)
# Classes: exec-zig, exec-c, exec-python, exec-step, compile-zig,
# compile-c, compile-struct, verify-zon, verify-identical, surface,
# marked. "marked" means: not executed, with the reason in the note.
TABLE = {
    (".github/ISSUE_TEMPLATE/bug_report.md", 15): ("", "marked",
        "Issue template placeholder text, not a reader-facing example."),
    ("CONTRIBUTING.md", 16): ("bash", "surface",
        "zig version must equal the minimum in build.zig.zon; the test step must exist."),
    ("CONTRIBUTING.md", 27): ("bash", "marked",
        "Runs in the reader's own checkout with placeholder paths."),
    ("CONTRIBUTING.md", 34): ("bash", "surface",
        "The suite step must exist; the suite itself is its own gate."),
    ("CONTRIBUTING.md", 39): ("", "marked",
        "Commit message templates, not commands."),
    ("CONTRIBUTING.md", 72): ("bash", "surface",
        "zig fmt is checked with --check: the tree must be formatted."),
    ("CONTRIBUTING.md", 101): ("bash", "marked",
        "Pipeline carries a placeholder test name (my_test_name)."),
    ("PUBLISHING.md", 9): ("zig", "verify-identical",
        "Presents itself as the official build.zig.zon; must equal the file byte for byte."),
    ("PUBLISHING.md", 45): ("zig", "marked",
        "Consumer manifest template with a declared placeholder hash."),
    ("PUBLISHING.md", 59): ("bash", "marked",
        "Runs in the reader's own project (zig build --fetch)."),
    ("PUBLISHING.md", 76): ("zig", "exec-consumer",
        "Consumer build.zig; executed verbatim in a staged consumer project."),
    ("PUBLISHING.md", 110): ("zig", "exec-consumer",
        "The import line; executed as the first import of a staged consumer's main.zig."),
    ("README.md", 29): ("bash", "marked",
        "Clone and build instructions; require network access."),
    ("README.md", 40): ("zig", "exec-consumer",
        "Consumer manifest fragment; executed inside a staged consumer project linked to this repository."),
    ("README.md", 47): ("zig", "exec-zig",
        "Quick-start example; must build and exit 0."),
    ("README.md", 78): ("mermaid", "marked",
        "Architecture diagram, not code."),
    ("README.md", 196): ("zig", "verify-zon",
        "Consumer build.zig.zon; must parse in a no-op consumer project."),
    ("README.md", 211): ("zig", "exec-consumer",
        "Consumer build.zig; executed verbatim in a staged consumer project."),
    ("README.md", 242): ("zig", "exec-zig",
        "Zig example 1; must print fib(10) = 55."),
    ("README.md", 277): ("c", "exec-c",
        "C API example; must build against the shipped zygos.h and print Result: 25."),
    ("README.md", 325): ("python", "exec-python",
        "Python example; must print Computed Result: 200."),
    ("README.md", 340): ("zig", "marked",
        "Specification of the snapshot/pool front (item 253a); marked, never executed or edited here."),
    ("README.md", 383): ("c", "exec-c",
        "W3C wasm-c-api example; must build against the shipped wasm.h, link and exit 0."),
    ("README.md", 405): ("zig", "exec-zig",
        "Telemetry example; must print the exported traces and exit 0."),
    ("README.md", 454): ("zig", "compile-zig",
        "GDB server fragment; compile-verified only, it would open a network listener."),
    ("README.md", 461): ("bash", "marked",
        "Interactive debugger session commands."),
    ("README.md", 467): ("gdb", "marked",
        "Debugger session transcript."),
    ("README.md", 491): ("bash", "marked",
        "OCI create with placeholder arguments against daemon state."),
    ("README.md", 495): ("bash", "marked",
        "OCI start against daemon state."),
    ("README.md", 499): ("bash", "marked",
        "OCI state against daemon state."),
    ("README.md", 503): ("bash", "marked",
        "OCI delete against daemon state."),
    ("README.md", 509): ("bash", "marked",
        "zygos metrics queries a running daemon over IPC."),
    ("README.md", 539): ("bash", "surface",
        "Named build steps must exist."),
    ("README.md", 546): ("bash", "marked",
        "Benchmark campaign command; the pwsh leg is the Windows provenance of BENCHMARKS.md."),
    ("README.md", 553): ("bash", "exec-step",
        "The documented FFI test step must run green."),
    ("README.md", 559): ("bash", "surface",
        "Named build step must exist."),
    ("README.md", 565): ("bash", "surface",
        "Named build steps and the named python file must exist."),
    ("VERSIONING.md", 15): ("c", "compile-c",
        "Version macros stated here must equal the values in src/zygos.h."),
    ("VERSIONING.md", 28): ("c", "exec-c",
        "Runtime version check; must build, link and exit 0."),
    ("docs/AOT_LLVM_ARCHITECTURE.md", 62): ("zig", "compile-struct",
        "VmContext layout must equal zygos.aot.VmContext field by field."),
    ("fuzz/coverage/baseline-2026-12-23.md", 142): ("markdown", "marked",
        "A quoted document inside a dated baseline, not an example."),
    ("fuzz/differential/README.md", 21): ("", "surface",
        "The named script must exist; the campaign belongs to its own instrument."),
    ("scripts/mutation-baseline-2026-12-24.md", 39): ("", "marked",
        "Dated run transcript of the mutation instrument."),
    ("scripts/optimized-suite-baseline-2026-12-23.md", 77): ("", "marked",
        "Dated run transcript of the optimized-suite instrument."),
    ("scripts/reproducible-builds-baseline-2026-12-24.md", 46): ("", "marked",
        "Dated run transcript of the reproducibility instrument."),
}

EXT = {"zig": "zig", "c": "c", "python": "py", "bash": "sh",
       "gdb": "gdb", "mermaid": "mmd", "markdown": "md", "": "txt"}
SKIP_DIRS = {".git", "zig-out", "node_modules"}

fence_re = re.compile(r"^( {0,3})(`{3,}|~{3,})\s*(.*?)\s*$")
list_re = re.compile(r"^\s{0,3}([-*+]|\d+[.)])\s")


def dedent(line, n):
    k = 0
    while k < n and k < len(line) and line[k] == " ":
        k += 1
    return line[k:]


def extract(root):
    """Yield (relpath, kind, lang, start_line, [content lines])."""
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in sorted(dirnames)
                       if d not in SKIP_DIRS and not d.startswith(".zig-cache")]
        for fn in sorted(filenames):
            if not fn.endswith(".md"):
                continue
            path = os.path.join(dirpath, fn)
            rel = os.path.relpath(path, root).replace(os.sep, "/")
            with open(path, encoding="utf-8", errors="replace") as f:
                lines = f.read().splitlines()
            in_fence = None  # (char, len, lang, start, indent)
            indented = None  # (start, [lines])
            prev_blank = True
            in_list = False
            for i, line in enumerate(lines, 1):
                if in_fence:
                    m = fence_re.match(line)
                    if m and m.group(2)[0] == in_fence[0] and len(m.group(2)) >= in_fence[1]:
                        yield (rel, "fenced", in_fence[2], in_fence[3], in_fence[5])
                        in_fence = None
                    else:
                        in_fence[5].append(dedent(line, in_fence[4]))
                    continue
                m = fence_re.match(line)
                if m:
                    if indented is not None:
                        yield (rel, "indented", "", indented[0], indented[1])
                        indented = None
                    in_fence = (m.group(2)[0], len(m.group(2)), m.group(3), i,
                                len(m.group(1)), [])
                    prev_blank = False
                    continue
                if list_re.match(line):
                    in_list = True
                if line.strip() == "":
                    if indented is not None:
                        yield (rel, "indented", "", indented[0], indented[1])
                        indented = None
                    prev_blank = True
                    continue
                if line.startswith("    ") and prev_blank and not in_list:
                    if indented is None:
                        indented = (i, [line[4:]])
                    else:
                        indented[1].append(line[4:])
                else:
                    if indented is not None:
                        yield (rel, "indented", "", indented[0], indented[1])
                        indented = None
                    if not line.startswith(" "):
                        in_list = False
                prev_blank = False
            if indented is not None:
                yield (rel, "indented", "", indented[0], indented[1])
            if in_fence:
                raise SystemExit(f"[docs] error: unclosed fence in {rel} at line {in_fence[3]}")


def main():
    root, outdir = sys.argv[1], sys.argv[2]
    os.makedirs(outdir, exist_ok=True)
    seen = {}
    rows = []
    counts = {}
    for rel, kind, lang, start, content in extract(root):
        key = (rel, start)
        if rel in VENDORED_FILES:
            cls, note, outname = "vendored", VENDORED_NOTE, "-"
        else:
            if key not in TABLE:
                raise SystemExit(
                    f"[docs] error: unclassified block at {rel}:{start} "
                    f"(lang {lang!r}); add it to the classification table")
            exp_lang, cls, note = TABLE[key]
            if exp_lang != lang:
                raise SystemExit(
                    f"[docs] error: language drift at {rel}:{start}: "
                    f"table expects {exp_lang!r}, document has {lang!r}")
            outname = (rel.replace("/", "_") + f"__L{start}." +
                       EXT.get(lang, "txt"))
            with open(os.path.join(outdir, outname), "w", encoding="utf-8") as f:
                f.write("\n".join(content) + "\n")
        seen[key] = cls
        counts[cls] = counts.get(cls, 0) + 1
        rows.append((rel, start, lang, cls, note, outname))
    for key in TABLE:
        if key not in seen:
            raise SystemExit(
                f"[docs] error: classification entry {key[0]}:{key[1]} "
                "matches no block; the document moved")
    with open(os.path.join(outdir, "manifest.tsv"), "w", encoding="utf-8") as f:
        for r in rows:
            f.write("\x1f".join(str(x) for x in r) + "\n")
    total = sum(counts.values())
    print(f"[docs] census: {total} blocks in the tree's markdown")
    for cls in sorted(counts):
        print(f"[docs]   {cls}: {counts[cls]}")
    print(f"[docs] manifest written to {outdir}/manifest.tsv")


if __name__ == "__main__":
    main()
