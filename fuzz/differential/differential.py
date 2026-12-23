#!/usr/bin/env python3
"""Run the ZYGOS x wasmtime differential over a corpus manifest.

Invoked by fuzz/differential/run_differential.sh (which builds the
ZYGOS driver first); see fuzz/differential/README.md for the route.

Each manifest line names one module and one invocation (or, for
validate lines, one module alone). The same line is executed by the
ZYGOS driver (fuzz/differential/zygos_diff_driver.zig) and by the
wasmtime CLI, both outcomes are normalized into one vocabulary, and
the pair is compared:

  AGREE     both engines produce the same normalized outcome
  DIVERGE   they differ; the divergence is classified when the
            evidence allows it (see below), else it stays
            `unclassified` - a divergence is never averaged away
  KNOWN     a divergence already recorded, with its class, in
            known_divergences.txt

Classification of a fresh divergence uses the spec suite's own
expectation when the manifest carries one: the side that matches the
expectation is right and the other side is at fault (`ours` =
ZYGOS, `theirs` = wasmtime). When both sides miss the expectation,
or the line carries none, the divergence stays `unclassified` until
a human derivation is recorded in known_divergences.txt. A known
entry whose line no longer diverges is STALE and fails the run, so
recorded findings cannot silently vanish.

Exit status: 0 when every divergence is known and the injection
lines behaved (control agrees, mutated pair diverges); 1 otherwise.
"""

import argparse
import os
import re
import struct
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor

# --- outcome vocabulary ------------------------------------------------

ZYGOS_TRAP_KINDS = {
    "DivisionByZero": "integer divide by zero",
    "IntegerOverflow": "integer overflow",
    "UnreachableInstruction": "unreachable",
    "MemoryOutOfBounds": "out of bounds memory access",
    "TableOutOfBounds": "out of bounds table access",
    "UninitializedElement": "uninitialized element",
    "IndirectCallTypeMismatch": "indirect call type mismatch",
    "NullPointerDereference": "null reference",
    "StackOverflow": "stack overflow",
    "CallStackOverflow": "stack overflow",
}

# wasmtime trap messages (stderr, after "wasm trap: ") -> kind.
# Substring rules, first match wins; built from the messages
# wasmtime 46.0.1 actually prints (probed) plus the spec vocabulary.
WASMTIME_TRAP_RULES = [
    ("divide by zero", "integer divide by zero"),
    ("invalid conversion to integer", "invalid conversion to integer"),
    ("integer overflow", "integer overflow"),
    ("unreachable", "unreachable"),
    ("out of bounds memory access", "out of bounds memory access"),
    ("out of bounds table access", "out of bounds table access"),
    ("undefined element", "undefined element"),
    ("uninitialized element", "uninitialized element"),
    ("indirect call type mismatch", "indirect call type mismatch"),
    ("stack overflow", "stack overflow"),
    ("call stack", "stack overflow"),
    ("null", "null reference"),
]

# Both engines report float->int conversion traps with the
# "integer overflow" vocabulary (probed on wasmtime 46.0.1 and on the
# ZYGOS driver), while the spec text for the same trap is
# "invalid conversion to integer". The two strings name the same
# trap; kinds are canonicalized through this alias before comparing.
KIND_ALIASES = {"invalid conversion to integer": "integer overflow"}

CANON_NAN_BITS = {"f32": 0x7FC00000, "f64": 0x7FF8000000000000}
NAN_PAYLOAD_MSB = {"f32": 0x00400000, "f64": 0x0008000000000000}


def canon_kind(kind):
    return KIND_ALIASES.get(kind, kind)


def float_bits(tok):
    """'f32:0x7fc00000' -> (type, bits) or None."""
    m = re.fullmatch(r"(f32|f64):0x([0-9a-f]+)", tok)
    if not m:
        return None
    return m.group(1), int(m.group(2), 16)


def is_nan(ty, bits):
    if ty == "f32":
        return (bits & 0x7F800000) == 0x7F800000 and (bits & 0x007FFFFF) != 0
    return (bits & 0x7FF0000000000000) == 0x7FF0000000000000 and \
        (bits & 0x000FFFFFFFFFFFFF) != 0


# --- engine runners ----------------------------------------------------

class Runner:
    def __init__(self, driver, wasmtime, timeout):
        self.driver = driver
        self.wasmtime = wasmtime
        self.timeout = timeout

    def _run(self, argv):
        try:
            p = subprocess.run(argv, capture_output=True, text=True,
                               timeout=self.timeout)
            return p.returncode, p.stdout, p.stderr
        except subprocess.TimeoutExpired:
            return None, "", ""
        except OSError as exc:
            return -999, "", f"spawn failed: {exc}"

    # ZYGOS side: returns (outcome, raw) where outcome is a tuple whose
    # first element is the class: ok/trap/link/noexport/load-invalid/
    # load-malformed/valid/error/timeout/crash/harness.
    def zygos(self, line):
        if line["kind"] == "validate":
            argv = [self.driver, "validate", line["mod_z"]]
        else:
            argv = [self.driver, "invoke", line["mod_z"], line["export"]]
            if line["args"] != "-":
                argv += line["args"].split(" ")
        rc, out, err = self._run(argv)
        if rc is None:
            return ("timeout",), "timeout"
        if rc == -999:
            return ("harness", err), err
        if rc < 0:
            return ("crash", f"signal {-rc}"), f"rc={rc} stderr={err.strip()[:200]}"
        text = out.strip()
        first = text.split("\n")[0] if text else ""
        if first.startswith("OK"):
            return ("ok", first[2:].strip()), first
        if first.startswith("TRAP "):
            name = first[5:].strip()
            kind = ZYGOS_TRAP_KINDS.get(name, f"unknown:{name}")
            return ("trap", kind, name), first
        if first.startswith("LINK "):
            return ("link", first[5:].strip()), first
        if first == "NOEXPORT":
            return ("noexport",), first
        if first.startswith("LOAD MALFORMED"):
            return ("load-malformed", first[len("LOAD MALFORMED "):]), first
        if first.startswith("LOAD INVALID"):
            return ("load-invalid", first[len("LOAD INVALID "):]), first
        if first == "VALID":
            return ("valid",), first
        if first.startswith("LOAD ERROR") or first.startswith("ERROR"):
            return ("error", first), first
        return ("harness", f"driver stdout: {text[:200]!r} rc={rc}"), \
            f"rc={rc} out={text[:200]!r} err={err.strip()[:200]!r}"

    # wasmtime side: same outcome vocabulary.
    def wasmtime_run(self, line):
        if line["kind"] == "validate":
            fd, tmp = tempfile.mkstemp(suffix=".cwasm",
                                       prefix="diff-validate-")
            os.close(fd)
            argv = [self.wasmtime, "compile", "-W", "function-references=y",
                    line["mod_w"], "-o", tmp]
            try:
                rc, out, err = self._run(argv)
            finally:
                try:
                    os.unlink(tmp)
                except OSError:
                    pass
            if rc is None:
                return ("timeout",), "timeout"
            if rc == -999:
                return ("harness", err), err
            if rc < 0:
                return ("crash", f"signal {-rc}"), f"rc={rc}"
            if rc == 0:
                return ("valid",), "compile ok"
            low = err.lower()
            if "failed to parse" in low:
                return ("load-malformed", first_err_line(err)), first_err_line(err)
            if "failed to compile" in low or "error" in low:
                return ("load-invalid", first_err_line(err)), first_err_line(err)
            return ("error", first_err_line(err)), first_err_line(err)

        argv = [self.wasmtime, "run", "-W", "function-references=y",
                "--invoke", line["export"], line["mod_w"]]
        if line["args"] != "-":
            argv += [token_to_wasmtime_arg(t) for t in line["args"].split(" ")]
        rc, out, err = self._run(argv)
        if rc is None:
            return ("timeout",), "timeout"
        if rc == -999:
            return ("harness", err), err
        if rc < 0:
            return ("crash", f"signal {-rc}"), f"rc={rc} stderr={err.strip()[:200]}"
        if rc == 0:
            values = [ln.strip() for ln in out.split("\n") if ln.strip() != ""]
            return ("ok-raw", values), " | ".join(values)
        if rc == 3:
            m = re.search(r"wasm trap: ([^\n]+)", err)
            if m:
                msg = m.group(1).strip()
                kind = wasmtime_trap_kind(msg)
                return ("trap", kind, msg), f"trap: {msg}"
            return ("error", first_err_line(err)), first_err_line(err)
        low = err.lower()
        if "unknown import" in low or "failed to instantiate" in low:
            return ("link", first_err_line(err)), first_err_line(err)
        if "no func export named" in low:
            return ("noexport",), first_err_line(err)
        if "failed to compile" in low:
            return ("load-invalid", first_err_line(err)), first_err_line(err)
        if "failed to parse" in low:
            return ("load-malformed", first_err_line(err)), first_err_line(err)
        if "not enough arguments" in low or "invalid float literal" in low \
                or "invalid argument" in low:
            return ("harness", f"arg error: {first_err_line(err)}"), \
                first_err_line(err)
        return ("error", first_err_line(err)), first_err_line(err)


def first_err_line(err):
    for ln in err.split("\n"):
        if ln.strip():
            return ln.strip()[:200]
    return "(no stderr)"


def wasmtime_trap_kind(msg):
    low = msg.lower()
    for needle, kind in WASMTIME_TRAP_RULES:
        if needle in low:
            return kind
    return f"unknown:{msg}"


def token_to_wasmtime_arg(tok):
    """Manifest arg token -> wasmtime CLI literal (exact round-trip)."""
    ty, _, rest = tok.partition(":")
    if ty in ("i32", "i64"):
        return rest
    if rest.startswith("bits:0x"):
        bits = int(rest[len("bits:0x"):], 16)
        if ty == "f32":
            val = struct.unpack(">f", struct.pack(">I", bits))[0]
        else:
            val = struct.unpack(">d", struct.pack(">Q", bits))[0]
        if val != val:
            # The CLI spells NaN without a payload; the sign survives
            # as -NaN. The generator only admits canonical-payload
            # NaN arguments, so sign is the only information at stake.
            sign = bits >> (31 if ty == "f32" else 63)
            return "-NaN" if sign else "NaN"
        if val == float("inf"):
            return "inf"
        if val == float("-inf"):
            return "-inf"
        return repr(val)
    return rest


def wasmtime_value_token(zygos_tok, raw):
    """Convert one wasmtime stdout line to the ZYGOS token space,
    guided by the type of the corresponding ZYGOS result token."""
    ty = zygos_tok.split(":", 1)[0]
    if ty in ("i32", "i64"):
        try:
            return f"{ty}:{int(raw)}"
        except ValueError:
            return f"{ty}:unparsed:{raw}"
    if ty in ("f32", "f64"):
        if raw in ("NaN", "nan"):
            return f"{ty}:nan"
        if raw in ("inf", "Infinity"):
            bits = 0x7F800000 if ty == "f32" else 0x7FF0000000000000
            return f"{ty}:0x{bits:0{8 if ty == 'f32' else 16}x}"
        if raw in ("-inf", "-Infinity"):
            bits = 0xFF800000 if ty == "f32" else 0xFFF0000000000000
            return f"{ty}:0x{bits:0{8 if ty == 'f32' else 16}x}"
        try:
            val = float(raw)
        except ValueError:
            return f"{ty}:unparsed:{raw}"
        if ty == "f32":
            bits = struct.unpack(">I", struct.pack(">f", val))[0]
            return f"f32:0x{bits:08x}"
        bits = struct.unpack(">Q", struct.pack(">d", val))[0]
        return f"f64:0x{bits:016x}"
    return f"{ty}:raw:{raw}"


# --- comparison ----------------------------------------------------------

def tokens_match(z_toks, w_toks):
    """Compare result token lists. Returns (match, nan_payload_note)."""
    if len(z_toks) != len(w_toks):
        return False, False
    note = False
    for z, w in zip(z_toks, w_toks):
        if z == w:
            continue
        zb = float_bits(z)
        if zb and w.endswith(":nan"):
            ty, bits = zb
            if is_nan(ty, bits):
                note = note or bits != CANON_NAN_BITS[ty]
                continue
        return False, note
    return True, note


def zygos_matches_expected(z_toks, expected_toks):
    """Spec-expectation check for the ZYGOS side (bit-exact, with the
    spec NaN classes honored)."""
    if len(z_toks) != len(expected_toks):
        return False
    for z, e in zip(z_toks, expected_toks):
        if e.endswith(":nan:canonical") or e.endswith(":nan:arithmetic"):
            ty = e.split(":", 1)[0]
            zb = float_bits(z)
            if not zb or zb[0] != ty or not is_nan(ty, zb[1]):
                return False
            if e.endswith(":nan:canonical") and zb[1] != CANON_NAN_BITS[ty]:
                return False
            if e.endswith(":nan:arithmetic") and \
                    not (zb[1] & NAN_PAYLOAD_MSB[ty]):
                return False
            continue
        if z != e:
            return False
    return True


def wasmtime_matches_expected(w_toks, expected_toks):
    """Spec-expectation check for the wasmtime side. Its CLI prints
    NaN without payload or sign, so NaN expectations match by class;
    everything else is bit-exact after normalization."""
    if len(w_toks) != len(expected_toks):
        return False
    for w, e in zip(w_toks, expected_toks):
        if ":nan:" in e:
            if not w.endswith(":nan"):
                return False
            continue
        if w != e:
            return False
    return True


def classify_by_expected(line, z_out, w_out):
    """Return (class, basis) for a divergence, using the manifest's
    spec expectation as the arbiter when one exists."""
    exp = line["expected"]
    if line["kind"] == "validate":
        want = {"invalid": "load-invalid", "malformed": "load-malformed"}[exp]
        z_ok = z_out[0] == want
        w_ok = w_out[0] == want
        if z_ok and not w_ok:
            return "theirs", f"wasmtime class {w_out[0]} != spec {exp}"
        if w_ok and not z_ok:
            return "ours", f"zygos class {z_out[0]} != spec {exp}"
        if not z_ok and not w_ok:
            return "unclassified", "both classes miss the spec expectation"
        return "unclassified", "validate classes differ"
    if exp.startswith("trap:"):
        want_kind = canon_kind(exp[len("trap:"):])
        z_ok = z_out[0] == "trap" and canon_kind(z_out[1]) == want_kind
        w_ok = w_out[0] == "trap" and canon_kind(w_out[1]) == want_kind
        if z_ok and not w_ok:
            return "theirs", f"wasmtime outcome {w_out[0]} != spec trap {want_kind}"
        if w_ok and not z_ok:
            return "ours", f"zygos outcome {z_out[0]} != spec trap {want_kind}"
        return "unclassified", "trap outcomes differ; expectation does not separate them"
    if exp == "-":
        return "unclassified", "no spec expectation on this line"
    # assert_return expectation
    exp_toks = [] if exp == "void" else exp.split(" ")
    z_toks = z_out[1].split(" ") if z_out[0] == "ok" and z_out[1] else []
    w_toks = w_out[2] if w_out[0] == "ok" else None
    z_ok = z_out[0] == "ok" and zygos_matches_expected(z_toks, exp_toks)
    w_ok = w_toks is not None and wasmtime_matches_expected(w_toks, exp_toks)
    if z_ok and not w_ok:
        return "theirs", "wasmtime result misses the spec expectation"
    if w_ok and not z_ok:
        return "ours", "zygos result misses the spec expectation"
    return "unclassified", "both sides miss the spec expectation"


def compare(line, z, w):
    """z/w are (outcome, raw). Returns (verdict, detail, nan_note).
    verdict: agree | diverge; detail carries the divergence class and
    basis when diverge."""
    z_out, z_raw = z
    w_out, w_raw = w
    zc, wc = z_out[0], w_out[0]

    if line["kind"] == "validate":
        if zc == wc and zc in ("valid", "load-invalid", "load-malformed"):
            return "agree", "", False
        cls, basis = classify_by_expected(line, z_out, w_out)
        return "diverge", f"{cls}: {basis} [zygos={z_raw} | wasmtime={w_raw}]", False

    # Normalize the wasmtime ok-raw values into token space. The type
    # of each value comes from the ZYGOS result tokens when ZYGOS ran
    # fine, else from the spec expectation tokens.
    nan_note = False
    if wc == "ok-raw":
        src = None
        if zc == "ok":
            src = z_out[1].split(" ") if z_out[1] else []
        elif line["expected"] not in ("-", "void") and \
                not line["expected"].startswith("trap:"):
            src = line["expected"].split(" ")
        if src is not None and len(src) == len(w_out[1]):
            w_toks = [wasmtime_value_token(t, rv)
                      for t, rv in zip(src, w_out[1])]
            w_out = ("ok", None, w_toks)
            wc = "ok"
    if zc == "ok" and wc == "ok":
        z_toks = z_out[1].split(" ") if z_out[1] else []
        w_toks = w_out[2]
        match, nan_note = tokens_match(z_toks, w_toks)
        if match:
            return "agree", "", nan_note
        cls, basis = classify_by_expected(line, z_out, w_out)
        detail = f"{cls}: values differ [zygos: {' '.join(z_toks)} | " \
                 f"wasmtime: {' '.join(w_toks)}] ({basis})"
        return "diverge", detail, nan_note
    if zc == "ok" and wc == "ok-raw":
        z_toks = z_out[1].split(" ") if z_out[1] else []
        cls, basis = classify_by_expected(line, z_out, w_out)
        return "diverge", (f"{cls}: result count zygos={len(z_toks)} "
                           f"wasmtime={len(w_out[1])} ({basis})"), False

    if zc == "trap" and wc == "trap":
        if canon_kind(z_out[1]) == canon_kind(w_out[1]):
            return "agree", "", False
        cls, basis = classify_by_expected(line, z_out, w_out)
        return "diverge", (f"{cls}: trap kinds differ "
                           f"[zygos={z_out[1]} ({z_out[2]}) | "
                           f"wasmtime={w_out[1]} ({w_out[2]})] ({basis})"), False

    if zc == wc and zc in ("link", "noexport", "timeout", "crash"):
        return "agree", f"both-{zc}", False

    if zc == "harness" or wc == "harness":
        return "diverge", f"unclassified: harness fault [zygos={z_raw} | wasmtime={w_raw}]", False

    cls, basis = classify_by_expected(line, z_out, w_out)
    return "diverge", (f"{cls}: outcome classes differ "
                       f"[zygos={z_raw} | wasmtime={w_raw}] ({basis})"), False


# --- main ---------------------------------------------------------------

def load_manifest(path):
    lines = []
    with open(path) as fh:
        for raw in fh:
            raw = raw.rstrip("\n")
            if not raw or raw.startswith("#"):
                continue
            parts = raw.split("\t")
            if len(parts) != 9:
                raise SystemExit(f"bad manifest line ({len(parts)} fields): {raw[:120]}")
            keys = ("id", "kind", "mod_z", "mod_w", "export", "args",
                    "expected", "expect", "note")
            lines.append(dict(zip(keys, parts)))
    return lines


def load_known(path):
    known = {}
    if not os.path.exists(path):
        return known
    with open(path) as fh:
        for raw in fh:
            raw = raw.rstrip("\n")
            if not raw or raw.startswith("#"):
                continue
            parts = raw.split("\t")
            if len(parts) != 3:
                raise SystemExit(f"bad known-divergences line: {raw[:120]}")
            known[parts[0]] = (parts[1], parts[2])
    return known


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--manifest", default="zig-out/differential/corpus.tsv")
    ap.add_argument("--known", default="fuzz/differential/known_divergences.txt")
    ap.add_argument("--driver", default="zig-out/bin/zygos_diff_driver")
    ap.add_argument("--wasmtime", required=True)
    ap.add_argument("--outdir", default="zig-out/differential")
    ap.add_argument("--timeout", type=float, default=15.0)
    ap.add_argument("--jobs", type=int, default=4)
    ap.add_argument("--only", default=None,
                    help="regex filter on line ids (for bench checks)")
    args = ap.parse_args()

    lines = load_manifest(args.manifest)
    if args.only:
        rx = re.compile(args.only)
        lines = [ln for ln in lines if rx.search(ln["id"])]
    known = load_known(args.known)
    runner = Runner(args.driver, args.wasmtime, args.timeout)

    os.makedirs(args.outdir, exist_ok=True)
    results_path = os.path.join(args.outdir, "results.tsv")
    summary_path = os.path.join(args.outdir, "summary.txt")

    def work(line):
        z = runner.zygos(line)
        w = runner.wasmtime_run(line)
        verdict, detail, nan_note = compare(line, z, w)
        return line, z, w, verdict, detail, nan_note

    t0 = time.time()
    with ThreadPoolExecutor(max_workers=args.jobs) as pool:
        records = list(pool.map(work, lines))
    elapsed = time.time() - t0

    counts = {"agree": 0, "diverge": 0}
    by_class = {}
    known_hits = set()
    new_divergences = []
    injection_failures = []
    nan_notes = 0
    agree_subclasses = {}
    rows = []
    for line, z, w, verdict, detail, nan_note in records:
        if nan_note:
            nan_notes += 1
        lid = line["id"]
        if verdict == "agree":
            counts["agree"] += 1
            if detail:
                agree_subclasses[detail] = agree_subclasses.get(detail, 0) + 1
            rows.append((lid, "AGREE", z[1], w[1], detail))
            continue
        # divergence
        m = re.match(r"(ours|theirs|spec|unclassified):", detail)
        cls = m.group(1) if m else "unclassified"
        if line["expect"] == "diverge":
            rows.append((lid, "INJECTION-DIVERGED", z[1], w[1], detail))
            continue
        if lid in known and known[lid][0] == cls:
            known_hits.add(lid)
            by_class[f"known-{cls}"] = by_class.get(f"known-{cls}", 0) + 1
            rows.append((lid, f"KNOWN-{cls}", z[1], w[1],
                         f"{detail} | known basis: {known[lid][1]}"))
            continue
        counts["diverge"] += 1
        by_class[cls] = by_class.get(cls, 0) + 1
        new_divergences.append((lid, cls, detail))
        rows.append((lid, f"DIVERGE-{cls}", z[1], w[1], detail))

    # injection control must agree; checked through normal verdicts:
    for line, z, w, verdict, detail, nan_note in records:
        if line["id"] == "injection/mutated" and verdict == "agree":
            injection_failures.append(
                "injection/mutated AGREED - the comparison is vacuous")

    # A known entry is stale when its line ran and no longer diverges
    # with the recorded class, or when the id is not in the manifest
    # at all (checked against the full manifest, filter aside).
    run_ids = {ln["id"] for ln in lines}
    manifest_ids = {ln["id"] for ln in load_manifest(args.manifest)}
    stale = [kid for kid in known
             if (kid in run_ids and kid not in known_hits)
             or (kid not in manifest_ids and not args.only)]

    with open(results_path, "w") as fh:
        fh.write("id\tverdict\tzygos\twasmtime\tdetail\n")
        for row in rows:
            fh.write("\t".join(row) + "\n")

    out = []
    out.append("ZYGOS x wasmtime differential - summary")
    out.append(f"manifest lines run: {len(lines)}")
    out.append(f"elapsed: {elapsed:.1f}s (jobs={args.jobs}, timeout={args.timeout}s)")
    out.append(f"agree: {counts['agree']}")
    for k in sorted(agree_subclasses):
        out.append(f"  {k}: {agree_subclasses[k]}")
    out.append(f"nan payload notes (results agree as NaN, payloads differ): {nan_notes}")
    out.append(f"divergences by class: {by_class}")
    out.append(f"new divergences: {len(new_divergences)}")
    for lid, cls, detail in new_divergences:
        out.append(f"  NEW {lid} [{cls}] {detail}")
    out.append(f"stale known entries: {len(stale)}")
    for kid in stale:
        out.append(f"  STALE {kid}")
    out.append(f"injection failures: {len(injection_failures)}")
    for f in injection_failures:
        out.append(f"  {f}")
    summary = "\n".join(out) + "\n"
    with open(summary_path, "w") as fh:
        fh.write(summary)
    sys.stdout.write(summary)

    if new_divergences or stale or injection_failures:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
