#!/usr/bin/env python3
"""
Deep repository code hygiene scanner.
"""

import argparse
import os
import re
import sys

SELF_SCANNERS = {'deep_repo_scan.py', 'code_hygiene_audit.py', 'forensic_audit.py'}
SLASH_COMMENT_RE = re.compile(r'(?<!:)//')

PT_KEYWORDS = [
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
]

AI_FLAGS = [
    '=' * 5,
    r'\b(?:' + 'st' + r'ep|' + 'pas' + r'so)\s*\d+\b',
    r'\bsupreme\b',
    r'\bstate-of-the-art\b',
    r'\brevolutionary\b',
    r'\bflawless\b',
    r'\bunmatched\b',
]

STUB_FLAGS = [
    r'\bTODO\b',
    r'\bFIXME\b',
    r'\bXXX\b',
    r'@panic\("not implemented"\)',
    r'@panic\("unimplemented"\)',
]

IGNORED_DIRS = {'.zig-cache', 'zig-out', '.git', 'oci_states', 'clojurewasm_zwasm', 'wasmtime', 'scratch'}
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


def extract_comment(line, filepath):
    m = SLASH_COMMENT_RE.search(line)
    if m:
        return line[m.start():]
    if "/*" in line:
        return line[line.index("/*"):]
    if "#" in line and not filepath.endswith(('.c', '.h', '.S')):
        return line[line.index("#"):]
    return ""


def scan_all_code_files(root_dir):
    all_files = []
    for root, dirs, files in os.walk(root_dir):
        dirs[:] = [d for d in dirs if d not in IGNORED_DIRS and not d.startswith('.zig-cache')]
        for f in files:
            if f in SELF_SCANNERS:
                continue
            ext = os.path.splitext(f)[1].lower()
            if ext in CODE_EXTENSIONS:
                all_files.append(os.path.join(root, f))

    print(f"Total CODE files to inspect: {len(all_files)}")

    issues_by_file = {}
    total_issues = 0

    for filepath in sorted(all_files):
        issues = []
        with open(filepath, 'r', encoding='utf-8', errors='replace') as f:
            lines = f.readlines()

        for idx, line in enumerate(lines, 1):
            for char in line:
                if is_emoji(char):
                    issues.append((idx, "EMOJI", f"Found emoji '{char}'", line.strip()))
                    break

            comment_part = extract_comment(line, filepath)
            if comment_part:
                for pt in PT_KEYWORDS:
                    if re.search(pt, comment_part, re.IGNORECASE):
                        issues.append((idx, "PORTUGUESE_COMMENT", f"Pattern matched: {pt}", line.strip()))
                        break

            for af in AI_FLAGS:
                if re.search(af, line, re.IGNORECASE):
                    issues.append((idx, "AI_FLAG", f"Pattern matched: {af}", line.strip()))
                    break

            for sf in STUB_FLAGS:
                if re.search(sf, line):
                    issues.append((idx, "STUB_MARKER", f"Pattern matched: {sf}", line.strip()))
                    break

        if issues:
            issues_by_file[filepath] = issues
            total_issues += len(issues)

    print(f"Total issues found across repository CODE: {total_issues} in {len(issues_by_file)} files.")
    for p, iss in issues_by_file.items():
        print(f"\nFILE: {p} ({len(iss)} issues)")
        for l, k, d, text in iss[:10]:
            safe_text = text.encode('ascii', errors='backslashreplace').decode('ascii')
            print(f"  L{l} [{k}]: {safe_text[:100]}")
        if len(iss) > 10:
            print(f"  ... and {len(iss) - 10} more issues")

    return 1 if total_issues > 0 else 0


def main():
    parser = argparse.ArgumentParser(description="Deep repository code hygiene scanner")
    parser.add_argument("--root", default=".", help="Repository root directory")
    args = parser.parse_args()
    return scan_all_code_files(args.root)


if __name__ == '__main__':
    sys.exit(main())
