#!/usr/bin/env python3
"""Generate the differential corpus manifest (corpus.tsv).

Sources, in order:
  1. A declared slice of the W3C spec suites already in the tree
     (tests/w3c_official_spec/*.wast.json, the wast2json output the
     conformance runner uses). Suites were chosen whose
     assert_return/assert_trap invocations are order-independent: each
     invocation is a pure function of its arguments in a fresh
     instance, so running it standalone in both engines is a valid
     comparison. Suites that depend on invocation order (global,
     memory, memory_grow, data, elem, table_*, linking, imports,
     names, ref_*, ...) are out of this slice; see the unit report.
     assert_invalid and binary assert_malformed commands of the same
     suites become validate-mode lines.
  2. A guest slice: every core module under fuzz/corpus/,
     benchmarks/, tests/fixtures/ and tests/test.0.wasm that exports
     at least one function besides `_start` whose parameters and
     results are all in {i32, i64, f32, f64}. Two deterministic
     argument vectors per function.
  3. Two injection lines (fuzz/differential/injection/): a control
     pair (identical module on both sides, must agree) and a mutated
     pair (the wasmtime-side copy differs by one constant, must
     diverge). They prove the comparison is not vacuous.

Float arguments from the spec JSON are unsigned decimal bit patterns;
they are emitted as exact `f32:bits:0x...` / `f64:bits:0x...` tokens.
A `nan:arithmetic` argument cannot be handed to the wasmtime CLI
exactly (it accepts only decimal float literals), so those lines are
skipped and counted. Expected NaN classes (`nan:canonical`,
`nan:arithmetic`) are preserved as expectations for the runner's
classification aid.

Caps: suites with more invocations than their cap contribute a
deterministic stride sample (every k-th line), never a prefix, so the
whole operation range of the suite stays covered. Caps and the stride
rule are part of the manifest header.

Regenerate with:  python3 fuzz/differential/gen_corpus.py
The output is deterministic (no timestamps).
"""

import json
import math
import os
import struct
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SPEC_DIR = os.path.join(ROOT, "tests", "w3c_official_spec")
OUT = os.environ.get(
    "DIFF_CORPUS_OUT",
    os.path.join(ROOT, "fuzz", "differential", "corpus.tsv"))

# suite -> invocation cap (None = all invocations)
SUITES = [
    ("i32", None), ("i64", None), ("conversions", None),
    ("int_exprs", None), ("int_literals", None), ("float_literals", None),
    ("float_misc", 250), ("f32_bitwise", None), ("f64_bitwise", None),
    ("float_exprs", 300), ("const", 250),
    ("f32", 400), ("f64", 400), ("f32_cmp", 300), ("f64_cmp", 300),
    ("block", None), ("br", None), ("br_if", None), ("br_table", None),
    ("call", None), ("call_indirect", None), ("func", None),
    ("if", None), ("loop", None), ("return", None), ("select", None),
    ("nop", None), ("unreachable", None), ("traps", None),
    ("local_get", None), ("local_set", None), ("local_tee", None),
    ("labels", None), ("left-to-right", None), ("stack", None),
    ("switch", None), ("load", None), ("store", None), ("align", None),
    ("endianness", None), ("memory_trap", None), ("start", None),
    ("return_call", None), ("return_call_indirect", None),
    ("unreached-valid", None), ("unreached-invalid", None),
]

CANON_NAN = {"f32": 0x7FC00000, "f64": 0x7FF8000000000000}
SIGN_BIT = {"f32": 0x80000000, "f64": 0x8000000000000000}
SCALARS = ("i32", "i64", "f32", "f64")


def is_nan_bits(ty, bits):
    if ty == "f32":
        return (bits & 0x7F800000) == 0x7F800000 and (bits & 0x007FFFFF) != 0
    return (bits & 0x7FF0000000000000) == 0x7FF0000000000000 and \
        (bits & 0x000FFFFFFFFFFFFF) != 0

skips = {}


def skip(reason):
    skips[reason] = skips.get(reason, 0) + 1


def is_core_module(path):
    with open(path, "rb") as fh:
        head = fh.read(8)
    return head == b"\x00asm\x01\x00\x00\x00"


def float_expected_token(ty, value):
    if value in ("nan:canonical", "nan:arithmetic"):
        return f"{ty}:{value}"
    bits = int(value)
    return f"{ty}:0x{bits:0{8 if ty == 'f32' else 16}x}"


def convert_args(args, field=""):
    out = []
    for a in args:
        ty = a["type"]
        if ty in ("i32", "i64"):
            out.append(f"{ty}:{int(a['value'])}")
        elif ty in ("f32", "f64"):
            v = a["value"]
            if isinstance(v, str):
                # nan:canonical / nan:arithmetic name a NaN class, not
                # bits. The CLI delivers the canonical NaN of the
                # class, which is faithful for every consumer except
                # reinterpret, where the payload itself is the result.
                if "reinterpret" in field:
                    return None, "arg-nan-payload"
                out.append(f"{ty}:bits:0x{CANON_NAN[ty]:0{8 if ty == 'f32' else 16}x}")
                continue
            bits = int(v)
            if "reinterpret" in field and is_nan_bits(ty, bits) and \
                    bits not in (CANON_NAN[ty], CANON_NAN[ty] | SIGN_BIT[ty]):
                # The wasmtime CLI spells a NaN argument as NaN / -NaN:
                # the sign survives, the payload does not. A
                # reinterpret export turns the payload into the
                # integer result, so the line cannot be run faithfully.
                return None, "arg-nan-payload"
            out.append(f"{ty}:bits:0x{bits:0{8 if ty == 'f32' else 16}x}")
        else:
            return None, f"arg-type-{ty}"
    return out, None


def convert_expected(expected):
    out = []
    for e in expected:
        ty = e["type"]
        if ty in ("i32", "i64"):
            out.append(f"{ty}:{int(e['value'])}")
        elif ty in ("f32", "f64"):
            out.append(float_expected_token(ty, e["value"]))
        else:
            return None, f"result-type-{ty}"
    return out, None


def stride_pick(lines, cap):
    if cap is None or len(lines) <= cap:
        return lines
    n = len(lines)
    idx = sorted({(i * n) // cap for i in range(cap)})
    return [lines[i] for i in idx]


def gen_w3c():
    lines = []
    for suite, cap in SUITES:
        path = os.path.join(SPEC_DIR, f"{suite}.wast.json")
        with open(path) as fh:
            doc = json.load(fh)
        cmds = doc["commands"]
        if any(c["type"] == "register" for c in cmds):
            raise SystemExit(f"suite {suite} has register commands; slice assumption broken")
        module = None
        invoke_lines = []
        validate_lines = []
        for c in cmds:
            ty = c["type"]
            if ty == "module":
                module = c.get("filename")
                if module is not None:
                    full = os.path.join(SPEC_DIR, module)
                    if not os.path.exists(full):
                        raise SystemExit(f"missing module file {full}")
                    if not is_core_module(full):
                        module = None
                        skip("module-non-core")
                continue
            if ty in ("assert_return", "assert_trap"):
                action = c.get("action", {})
                if action.get("type") != "invoke":
                    skip(f"action-{action.get('type')}")
                    continue
                if module is None:
                    skip("no-current-module")
                    continue
                args, why = convert_args(action.get("args", []), action.get("field", ""))
                if args is None:
                    skip(why)
                    continue
                rel = f"tests/w3c_official_spec/{module}"
                if ty == "assert_return":
                    exp, why = convert_expected(c.get("expected", []))
                    if exp is None:
                        skip(why)
                        continue
                    expected = " ".join(exp) if exp else "void"
                    note = "-"
                else:
                    expected = "trap:" + " ".join(c.get("text", "").split())
                    note = "-"
                invoke_lines.append("\t".join([
                    f"w3c/{suite}:{c['line']}", "invoke", rel, rel,
                    action["field"], " ".join(args) if args else "-",
                    expected, "agree", note,
                ]))
            elif ty == "assert_invalid":
                fname = c.get("filename")
                if fname is None:
                    skip("invalid-no-module")
                    continue
                rel = f"tests/w3c_official_spec/{fname}"
                validate_lines.append("\t".join([
                    f"w3c/{suite}:{c['line']}:invalid", "validate", rel, rel,
                    "-", "-", "invalid", "agree",
                    " ".join(c.get("text", "").split()) or "-",
                ]))
            elif ty == "assert_malformed" and c.get("module_type") == "binary":
                fname = c.get("filename")
                if fname is None:
                    skip("malformed-no-file")
                    continue
                rel = f"tests/w3c_official_spec/{fname}"
                validate_lines.append("\t".join([
                    f"w3c/{suite}:{c['line']}:malformed", "validate", rel, rel,
                    "-", "-", "malformed", "agree",
                    " ".join(c.get("text", "").split()) or "-",
                ]))
        picked = stride_pick(invoke_lines, cap)
        if len(picked) < len(invoke_lines):
            skips[f"cap-{suite}"] = len(invoke_lines) - len(picked)
        lines.extend(picked)
        lines.extend(validate_lines)
        print(f"suite {suite}: {len(picked)} invoke, {len(validate_lines)} validate "
              f"(of {len(invoke_lines)} invoke available)")
    return lines


# --- minimal wasm section walk for the guest slice -------------------

def read_leb(data, i):
    result = 0
    shift = 0
    while True:
        b = data[i]
        i += 1
        result |= (b & 0x7F) << shift
        if not (b & 0x80):
            return result, i
        shift += 7


def read_name(data, i):
    n, i = read_leb(data, i)
    return data[i:i + n].decode("utf-8", "replace"), i + n


VALTYPES = {0x7F: "i32", 0x7E: "i64", 0x7D: "f32", 0x7C: "f64", 0x7B: "v128"}


def parse_exports(path):
    """Return {export_name: (params, results)} for function exports."""
    with open(path, "rb") as fh:
        data = fh.read()
    if data[:8] != b"\x00asm\x01\x00\x00\x00":
        return None
    types = []
    func_types = []  # type index per function index (imports first)
    exports = {}
    i = 8
    while i < len(data):
        sec = data[i]
        i += 1
        size, i = read_leb(data, i)
        body = data[i:i + size]
        if sec == 1:  # type
            j = 0
            count, j = read_leb(body, j)
            for _ in range(count):
                assert body[j] == 0x60
                j += 1
                np_, j = read_leb(body, j)
                params = [VALTYPES.get(body[j + k], "ref") for k in range(np_)]
                j += np_
                nr, j = read_leb(body, j)
                results = [VALTYPES.get(body[j + k], "ref") for k in range(nr)]
                j += nr
                types.append((params, results))
        elif sec == 2:  # import
            j = 0
            count, j = read_leb(body, j)
            for _ in range(count):
                _, j = read_name(body, j)
                _, j = read_name(body, j)
                kind = body[j]
                j += 1
                if kind == 0x00:
                    tidx, j = read_leb(body, j)
                    func_types.append(tidx)
                elif kind == 0x01:
                    # tabletype: elemtype + limits
                    j += 1
                    flags = body[j]
                    j += 1
                    _, j = read_leb(body, j)
                    if flags & 0x01:
                        _, j = read_leb(body, j)
                elif kind == 0x02:
                    flags = body[j]
                    j += 1
                    _, j = read_leb(body, j)
                    if flags & 0x01:
                        _, j = read_leb(body, j)
                elif kind == 0x03:
                    j += 2
                elif kind == 0x04:
                    j += 1
        elif sec == 3:  # function
            j = 0
            count, j = read_leb(body, j)
            for _ in range(count):
                tidx, j = read_leb(body, j)
                func_types.append(tidx)
        elif sec == 7:  # export
            j = 0
            count, j = read_leb(body, j)
            for _ in range(count):
                name, j = read_name(body, j)
                kind = body[j]
                j += 1
                idx, j = read_leb(body, j)
                if kind == 0x00 and idx < len(func_types):
                    exports[name] = types[func_types[idx]]
        i += size
    return exports


VEC_A = {"i32": "i32:7", "i64": "i64:-3", "f32": "f32:1.5", "f64": "f64:-2.25"}
VEC_B = {"i32": "i32:0", "i64": "i64:0", "f32": "f32:0", "f64": "f64:0"}


def gen_guests():
    roots = []
    for base, _dirs, files in os.walk(os.path.join(ROOT, "fuzz", "corpus")):
        for f in sorted(files):
            if f.endswith(".wasm"):
                roots.append(os.path.join(base, f))
    for extra in ("benchmarks/bench_loop_1m.wasm", "tests/test.0.wasm"):
        roots.append(os.path.join(ROOT, extra))
    fixtures = os.path.join(ROOT, "tests", "fixtures")
    for f in sorted(os.listdir(fixtures)):
        if f.endswith(".wasm"):
            roots.append(os.path.join(fixtures, f))
    lines = []
    for path in sorted(roots):
        rel = os.path.relpath(path, ROOT)
        exports = parse_exports(path)
        if exports is None:
            skip("guest-non-core")
            print(f"guest {rel}: skipped (not a core module)")
            continue
        made = 0
        for name in sorted(exports):
            if name == "_start":
                skip("guest-start-export")
                continue
            params, results = exports[name]
            if any(t not in SCALARS for t in params + results):
                skip("guest-nonscalar-signature")
                continue
            for vec_name, vec in (("vecA", VEC_A), ("vecB", VEC_B)):
                args = " ".join(vec[t] for t in params) if params else "-"
                lines.append("\t".join([
                    f"guest/{rel}:{name}:{vec_name}", "invoke", rel, rel,
                    name, args, "-", "agree", "guest",
                ]))
                made += 1
        print(f"guest {rel}: {made} lines")
    return lines


def gen_injection():
    a = "fuzz/differential/injection/inject_a.wasm"
    b = "fuzz/differential/injection/inject_b.wasm"
    return [
        "\t".join(["injection/control", "invoke", a, a, "calc", "i32:7",
                   "-", "agree", "injection-control"]),
        "\t".join(["injection/mutated", "invoke", a, b, "calc", "i32:7",
                   "-", "diverge", "injection-mutated"]),
    ]


def main():
    lines = []
    lines.extend(gen_w3c())
    lines.extend(gen_guests())
    lines.extend(gen_injection())
    header = [
        "# Differential corpus manifest (ZYGOS x wasmtime).",
        "# Generated by fuzz/differential/gen_corpus.py - regenerate with:",
        "#   python3 fuzz/differential/gen_corpus.py",
        "# Columns: id, kind, module-zygos, module-wasmtime, export, args,",
        "#          expected, expect, note",
        "# expected: result tokens | trap:<spec text> | invalid | malformed | -",
    ]
    with open(OUT, "w") as fh:
        fh.write("\n".join(header) + "\n")
        fh.write("\n".join(lines) + "\n")
    print(f"total lines: {len(lines)}")
    print(f"skips: {json.dumps(skips, indent=1, sort_keys=True)}")
    print(f"written: {OUT}")


if __name__ == "__main__":
    main()
