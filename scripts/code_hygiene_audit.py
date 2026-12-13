#!/usr/bin/env python3
"""
Targeted code hygiene scanner driven by a queue file.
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
    r'\bunimplemented\b',
    r'@panic\("not implemented"\)',
    r'@panic\("unimplemented"\)',
]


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


def scan_file(filepath):
    if os.path.basename(filepath) in SELF_SCANNERS:
        return []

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

    return issues


def main():
    default_queue = os.path.join("scratch", "audit_queue.txt")
    default_out = os.path.join("scratch", "audit_report.txt")
    parser = argparse.ArgumentParser(description="Code hygiene queue scanner")
    parser.add_argument("--queue", default=default_queue, help="Path to queue file listing paths to scan")
    parser.add_argument("--out", default=default_out, help="Path to output report file")
    args = parser.parse_args()

    if not os.path.isfile(args.queue):
        print(f"[Error] Queue file not found: {args.queue}", file=sys.stderr)
        return 1

    with open(args.queue, "r", encoding="utf-8") as f:
        file_paths = [l.strip() for l in f if l.strip() and not l.startswith("===")]

    total_issues = 0
    issues_by_file = {}

    for path in file_paths:
        if os.path.exists(path):
            issues = scan_file(path)
            if issues:
                issues_by_file[path] = issues
                total_issues += len(issues)

    print(f"Scanned {len(file_paths)} files.")
    print(f"Total potential issues found: {total_issues} across {len(issues_by_file)} files.\n")

    out_dir = os.path.dirname(args.out)
    if out_dir:
        os.makedirs(out_dir, exist_ok=True)

    with open(args.out, "w", encoding="utf-8") as out:
        out.write(f"--- CODE HYGIENE AUDIT REPORT ({total_issues} issues in {len(issues_by_file)} files) ---\n\n")
        for path, issues in issues_by_file.items():
            out.write(f"FILE: {path} ({len(issues)} issues)\n")
            for line_no, kind, desc, line in issues:
                out.write(f"  [{kind}] L{line_no}: {desc}\n    > {line}\n")
            out.write("\n")

    print(f"Report written to {args.out}")
    return 1 if total_issues > 0 else 0


if __name__ == "__main__":
    sys.exit(main())
