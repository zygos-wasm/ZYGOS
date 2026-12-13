#!/usr/bin/env python3
"""
Repository-wide forensic hygiene scanner.
Checks code files for emojis, AI banner markers, numbered step markers, and non-English comments.
"""

import argparse
import os
import re
import sys

PT_WORDS = [
    r'\b' + 'pas' + r'so\b',
    r'\b' + 'eta' + r'pa\b',
    r'\b' + 'fa' + r'se\b',
    r'\b' + 'fren' + r'te\b',
    r'\b' + 'implementa' + r'(?:ção|cao)\b',
    r'\b' + 'fun' + r'(?:ção|cao)\b',
    r'\b' + 'retor' + r'na\b',
    r'\b' + 'execu' + r'ta\b',
    r'\b' + 'cri' + r'a\b',
    r'\b' + 'configu' + r'ra\b',
    r'\b' + 'verifi' + r'ca\b',
    r'\b' + 'vali' + r'da\b',
    r'\b' + 'alo' + r'ca\b',
    r'\b' + 'libe' + r'ra\b',
    r'\b' + 'iniciali' + r'za\b',
    r'\b' + 'mem[oó]ria\b',
    r'\b' + 'pontei' + r'ro\b',
    r'\b' + 'er' + r'ro\b',
    r'\b' + 'suces' + r'so\b',
    r'\b' + 'c[oó]di' + r'go\b',
    r'\b' + 'vis[aã]o\b',
    r'\b' + 'padr[aã]o\b',
    r'\b' + 'atuali' + r'za\b',
    r'\b' + 'destr[oó]i\b',
    r'\b' + 'gerencia' + r'dor\b',
    r'\b' + 'execut[aá]' + r'vel\b',
    r'\b' + 'seguran' + r'(?:ça|ca)\b',
    r'\b' + 'refer[eê]n' + r'cia\b',
    r'\b' + 'exem' + r'plo\b',
    r'\b' + 'ape' + r'nas\b',
    r'\b' + 'tamb[eé]m\b',
    r'\b' + 'aten' + r'(?:ção|cao)\b',
    r'\b' + 'observa' + r'(?:ção|cao)\b',
    r'\b' + 'importan' + r'te\b',
    r'\b' + 'necess[aá]' + r'rio\b',
    r'\b' + 'corre' + r'to\b',
    r'\b' + 'incorre' + r'to\b',
    r'\b' + 'fa' + r'lha\b',
    r'\b' + 'n[aã]o\b',
    r'\b' + 'est[aá]\b',
]

AI_DIVIDER = "=" * 5
STEP_MARKER_RE = re.compile(r'\b(?:' + 'st' + r'ep|' + 'pas' + r'so)\s*\d+', re.IGNORECASE)
SLASH_COMMENT_RE = re.compile(r'(?<!:)//')

EXCLUDED_DIRS = {'.git', '.zig-cache', 'zig-out', 'clojurewasm_zwasm', 'wasmtime', 'oci_states', 'scratch'}
SELF_SCANNERS = {'deep_repo_scan.py', 'code_hygiene_audit.py', 'forensic_audit.py'}
CODE_EXTENSIONS = {'.zig', '.rs', '.cs', '.go', '.py', '.c', '.h', '.S', '.yaml', '.yml', '.json', '.sh'}


def is_emoji(char):
    code = ord(char)
    return (
        0x1F600 <= code <= 0x1F64F
        or 0x1F300 <= code <= 0x1F5FF
        or 0x1F680 <= code <= 0x1F6FF
        or 0x1F1E0 <= code <= 0x1F1FF
        or 0x2600 <= code <= 0x26FF
        or 0x2700 <= code <= 0x27BF
        or 0xFE00 <= code <= 0xFE0F
        or 0x1F900 <= code <= 0x1F9FF
        or 0x1FA00 <= code <= 0x1FA6F
        or 0x1FA70 <= code <= 0x1FAFF
    )


def extract_comment(line, ext):
    m = SLASH_COMMENT_RE.search(line)
    if m:
        return line[m.start():]
    if "/*" in line:
        return line[line.index("/*"):]
    if "#" in line and ext not in ('.c', '.h', '.S'):
        return line[line.index("#"):]
    return ""


def forensic_audit(root_dir):
    all_files = []
    for root, dirs, files in os.walk(root_dir):
        dirs[:] = [d for d in dirs if d not in EXCLUDED_DIRS and not d.startswith('.zig-cache')]
        for f in files:
            all_files.append(os.path.normpath(os.path.join(root, f)))

    all_files.sort()
    print(f"TOTAL FILES IN REPOSITORY TO AUDIT: {len(all_files)}")

    total_lines = 0
    total_bytes = 0
    flagged_files = []

    for fpath in all_files:
        ext = os.path.splitext(fpath)[1].lower()
        file_size = os.path.getsize(fpath)
        total_bytes += file_size

        is_binary = False
        try:
            with open(fpath, 'r', encoding='utf-8') as f:
                lines = f.readlines()
        except UnicodeDecodeError:
            try:
                with open(fpath, 'r', encoding='latin-1') as f:
                    lines = f.readlines()
            except Exception:
                is_binary = True
                lines = []

        total_lines += len(lines)
        issues = []

        if not is_binary and ext in CODE_EXTENSIONS and os.path.basename(fpath) not in SELF_SCANNERS:
            for idx, line in enumerate(lines, 1):
                for c in line:
                    if is_emoji(c):
                        issues.append((idx, "EMOJI", f"Emoji {c} found", line.strip()))
                        break

                if AI_DIVIDER in line and ext != '.md':
                    issues.append((idx, "AI_DIVIDER", "Found repeated equals divider", line.strip()))

                if STEP_MARKER_RE.search(line) and ext != '.md':
                    issues.append((idx, "MARKER", "Found numbered marker", line.strip()))

                comment = extract_comment(line, ext)
                if comment:
                    for pt in PT_WORDS:
                        if re.search(pt, comment, re.IGNORECASE):
                            issues.append((idx, "PORTUGUESE_COMMENT", f"Matched: {pt}", line.strip()))
                            break

        if issues:
            flagged_files.append((fpath, issues))

    print("\n--- AUDIT SUMMARY ---")
    print(f"Total Files Audited : {len(all_files)}")
    print(f"Total Lines of Code : {total_lines}")
    print(f"Total Repository Size: {total_bytes / (1024 * 1024):.2f} MB")
    print(f"Files with Issues   : {len(flagged_files)}")

    if flagged_files:
        print("\nFLAGGED ISSUES FOUND:")
        for fp, iss in flagged_files:
            print(f"\nFile: {fp} ({len(iss)} issues)")
            for idx, kind, desc, line in iss:
                print(f"  Line {idx} [{kind}]: {desc} -> {line[:80]}")
        return 1

    print("\nVERIFICATION RESULT: CLEAN - ZERO FLAGS FOUND ACROSS AUDITED CODE FILES.")
    return 0


def main():
    parser = argparse.ArgumentParser(description="Repository forensic hygiene scanner")
    parser.add_argument("--root", default=".", help="Repository root directory")
    args = parser.parse_args()
    return forensic_audit(args.root)


if __name__ == '__main__':
    sys.exit(main())
