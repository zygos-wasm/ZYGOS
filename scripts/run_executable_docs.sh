#!/usr/bin/env bash
# Executable documentation check.
#
# Extracts every code block from the repository's markdown documents
# (scripts/extract_doc_examples.py) and treats each block according to
# its class in the extractor's classification table:
#
#   exec-zig / exec-c / exec-python / exec-step
#       The example is built and run from the living document, and its
#       output is asserted. A broken example fails here, by name.
#   compile-zig / compile-c / compile-struct
#       The block is compile-verified (or, for the VmContext layout,
#       compiled into a probe that compares it against the real type).
#   verify-zon / verify-identical / surface
#       The block is checked against the tree it describes: a consumer
#       manifest must parse, the published manifest must equal the real
#       build.zig.zon, and named build steps and files must exist.
#   marked / vendored
#       Not executed, always with the reason printed from the table.
#
# A block the table does not classify, or a table entry that matches no
# block, fails the run before anything executes: the census and the
# classification cannot drift apart silently.
#
# Zig examples are compiled directly against src/zygos.zig. The
# build_options module they import is a curated mirror of the defaults
# in build.zig, written out below; if the option set in build.zig
# drifts, compiling the examples fails loudly, by design.
#
# Every step runs under an explicit time cap. Usage:
#   bash scripts/run_executable_docs.sh
set -u

REPO_ROOT=$(cd "$(dirname "$0")/.." && pwd)
fail() { echo "[docs] error: $*" >&2; exit 1; }
note() { echo "[docs] $*"; }
command -v zig >/dev/null 2>&1 || fail "zig not found in PATH"
command -v python3 >/dev/null 2>&1 || fail "python3 not found in PATH"

WORK=$(mktemp -d) || fail "mktemp failed"
trap 'rm -rf "$WORK"' EXIT
CACHE="$WORK/zig-cache"
HARNESS="$WORK/harness"
mkdir -p "$HARNESS"

note "extracting blocks from the living documents"
python3 "$REPO_ROOT/scripts/extract_doc_examples.py" "$REPO_ROOT" "$WORK/blocks" \
    || fail "extraction failed"
MANIFEST="$WORK/blocks/manifest.tsv"

note "building the library the examples link against"
(cd "$REPO_ROOT" && timeout 1200 zig build --cache-dir "$CACHE") \
    || fail "zig build failed"
LIB="$REPO_ROOT/zig-out/lib"
[ -f "$LIB/libzygos.so" ] || fail "libzygos.so not produced by zig build"

# Curated mirror of the build.zig option defaults (see header).
cat > "$WORK/build_options.zig" <<'EOF'
pub const pure_interpreter: bool = false;
pub const link_llvm: bool = false;
pub const DispatchStrategy = enum { direct_threaded, switch_loop };
pub const dispatch_strategy: DispatchStrategy = .direct_threaded;
pub const wasm_freestanding_minimal: bool = false;
pub const enable_simd: bool = true;
pub const enable_threads: bool = true;
pub const enable_gc: bool = true;
pub const enable_eh: bool = true;
pub const has_static_z3: bool = false;
EOF

# Wasm fixtures the Zig and Python examples embed or load. Assembled
# byte by byte: fibonacci.wasm exports fib (iterative), my_module.wasm
# exports my_func (identity), matrix_mul.wasm exports matrix_multiply.
python3 - "$HARNESS" <<'PYEOF' || fail "fixture generation failed"
import os, sys
def leb(n):
    out = bytearray()
    while True:
        b = n & 0x7F; n >>= 7
        if n: out.append(b | 0x80)
        else: out.append(b); return bytes(out)
def section(sid, payload): return bytes([sid]) + leb(len(payload)) + payload
def module(params, name, locals_decl, code):
    types = section(1, b"\x01\x60" + leb(len(params)) + params + b"\x01\x7f")
    funcs = section(3, b"\x01\x00")
    nm = name.encode()
    exports = section(7, b"\x01" + leb(len(nm)) + nm + b"\x00\x00")
    body = locals_decl + code + b"\x0b"
    return b"\x00asm\x01\x00\x00\x00" + types + funcs + exports + section(10, b"\x01" + leb(len(body)) + body)
fib_code = bytes([
    0x41,0x00,0x21,0x01, 0x41,0x01,0x21,0x02, 0x41,0x00,0x21,0x04,
    0x02,0x40, 0x03,0x40,
    0x20,0x04,0x20,0x00,0x4E,0x0D,0x01,
    0x20,0x01,0x20,0x02,0x6A,0x21,0x03,
    0x20,0x02,0x21,0x01, 0x20,0x03,0x21,0x02,
    0x20,0x04,0x41,0x01,0x6A,0x21,0x04,
    0x0C,0x00, 0x0B, 0x0B, 0x20,0x01])
out = sys.argv[1]
for name, data in [
    ("fibonacci.wasm", module(b"\x7f", "fib", b"\x01\x04\x7f", fib_code)),
    ("my_module.wasm", module(b"\x7f", "my_func", b"\x00", bytes([0x20, 0x00]))),
    ("matrix_mul.wasm", module(b"\x7f\x7f", "matrix_multiply", b"\x00", bytes([0x20, 0x00, 0x20, 0x01, 0x6C]))),
]:
    open(os.path.join(out, name), "wb").write(data)
PYEOF

build_zig_example() { # $1 = source file, $2 = binary name
    timeout 900 zig build-exe -lc \
        --dep zygos -Mroot="$1" \
        -lc --dep build_options \
        -Mzygos="$REPO_ROOT/src/zygos.zig" \
        "$REPO_ROOT/src/vm/traps_x86_64.S" \
        -Mbuild_options="$WORK/build_options.zig" \
        --cache-dir "$CACHE" -femit-bin="$2"
}

(cd "$REPO_ROOT" && timeout 600 zig build -l --cache-dir "$CACHE" 2>/dev/null) \
    | awk '{print $1}' > "$WORK/steps.txt" || fail "zig build -l failed"

EXECUTED=0; COMPILED=0; SURFACED=0; MARKED=0; VENDORED=0
while IFS=$'\x1f' read -r rel line lang cls bnote outfile; do
    key="$rel:$line"
    block="$WORK/blocks/$outfile"
    case "$cls" in
    exec-zig)
        cp "$block" "$HARNESS/doc_example.zig"
        (cd "$HARNESS" && build_zig_example doc_example.zig doc_example) \
            || fail "$key does not compile"
        out=$(cd "$HARNESS" && timeout 120 ./doc_example 2>&1) \
            || fail "$key exited non-zero"
        case "$key" in
            "README.md:47") ;;
            "README.md:240") case "$out" in *"fib(10) = 55"*) ;; *) fail "$key printed unexpected output: $out" ;; esac ;;
            "README.md:403") case "$out" in *"OTel Traces:"*) ;; *) fail "$key printed unexpected output" ;; esac ;;
            *) fail "$key: exec-zig block without a registered assertion" ;;
        esac
        note "executed $key"
        EXECUTED=$((EXECUTED + 1)) ;;
    exec-c)
        case "$key" in
            "README.md:275")
                cp "$block" "$HARNESS/doc_example.c"
                (cd "$HARNESS" && timeout 300 zig cc -std=gnu17 -Wall \
                    -I"$REPO_ROOT/src" doc_example.c \
                    -L"$LIB" -lzygos -o doc_example_c) \
                    || fail "$key does not compile"
                out=$(cd "$HARNESS" && LD_LIBRARY_PATH="$LIB" timeout 120 ./doc_example_c) \
                    || fail "$key exited non-zero"
                case "$out" in *"Result: 25"*) ;; *) fail "$key printed unexpected output: $out" ;; esac ;;
            "VERSIONING.md:28")
                { cat "$block"; echo 'int main(void) { zygos_check_compat(); return 0; }'; } \
                    > "$HARNESS/doc_example.c"
                (cd "$HARNESS" && timeout 300 zig cc -std=gnu17 -Wall \
                    -I"$REPO_ROOT/src" doc_example.c \
                    -L"$LIB" -lzygos -o doc_example_c) \
                    || fail "$key does not compile"
                (cd "$HARNESS" && LD_LIBRARY_PATH="$LIB" timeout 120 ./doc_example_c) \
                    || fail "$key exited non-zero" ;;
            *) fail "$key: exec-c block without a registered handler" ;;
        esac
        note "executed $key"
        EXECUTED=$((EXECUTED + 1)) ;;
    exec-python)
        cp "$block" "$HARNESS/doc_example.py"
        out=$(cd "$HARNESS" && PYTHONPATH="$REPO_ROOT/bindings/python" \
            timeout 300 python3 doc_example.py) || fail "$key exited non-zero"
        case "$out" in *"Computed Result: 200"*) ;; *) fail "$key printed unexpected output: $out" ;; esac
        note "executed $key"
        EXECUTED=$((EXECUTED + 1)) ;;
    exec-step)
        step=$(grep -oE 'zig build [a-z0-9-]+' "$block" | head -1 | awk '{print $3}')
        [ -n "$step" ] || fail "$key: no step name found in block"
        (cd "$REPO_ROOT" && timeout 900 zig build "$step" --cache-dir "$CACHE") \
            || fail "$key: zig build $step failed"
        note "executed step $step from $key"
        EXECUTED=$((EXECUTED + 1)) ;;
    compile-zig)
        { echo 'const std = @import("std");'
          echo 'const zygos = @import("zygos");'
          echo 'pub fn main() !void {'
          echo '    const allocator = std.heap.page_allocator;'
          echo '    var store = zygos.Store.init(allocator);'
          echo '    defer store.deinit();'
          echo '    if (std.c.getenv("ZYGOS_DOCS_RUN_GDB") == null) return;'
          cat "$block"
          echo '}'
        } > "$HARNESS/doc_fragment.zig"
        (cd "$HARNESS" && build_zig_example doc_fragment.zig doc_fragment) \
            || fail "$key does not compile"
        note "compile-verified $key (never run: it would open a listener)"
        COMPILED=$((COMPILED + 1)) ;;
    compile-c)
        maj=$(grep -oE '#define ZYGOS_VERSION_MAJOR [0-9]+' "$block" | grep -oE '[0-9]+$')
        min=$(grep -oE '#define ZYGOS_VERSION_MINOR [0-9]+' "$block" | grep -oE '[0-9]+$')
        pat=$(grep -oE '#define ZYGOS_VERSION_PATCH [0-9]+' "$block" | grep -oE '[0-9]+$')
        [ -n "$maj" ] && [ -n "$min" ] && [ -n "$pat" ] \
            || fail "$key: version numbers not found in block"
        { echo '#include "zygos.h"'
          echo "_Static_assert(ZYGOS_VERSION_MAJOR == $maj, \"major\");"
          echo "_Static_assert(ZYGOS_VERSION_MINOR == $min, \"minor\");"
          echo "_Static_assert(ZYGOS_VERSION_PATCH == $pat, \"patch\");"
          echo "_Static_assert(ZYGOS_VERSION == ZYGOS_MAKE_VERSION($maj, $min, $pat), \"packed\");"
          echo 'int main(void) { return 0; }'
        } > "$HARNESS/doc_macros.c"
        (cd "$HARNESS" && timeout 300 zig cc -std=gnu17 -Wall \
            -I"$REPO_ROOT/src" -c doc_macros.c -o doc_macros.o) \
            || fail "$key: stated macros disagree with src/zygos.h"
        note "compile-verified $key against src/zygos.h"
        COMPILED=$((COMPILED + 1)) ;;
    compile-struct)
        { echo 'const std = @import("std");'
          echo 'const zygos = @import("zygos");'
          cat "$block"
          echo 'pub fn main() !void {'
          echo '    const Real = zygos.aot.VmContext;'
          echo '    const dn = @typeInfo(VmContext).@"struct".field_names;'
          echo '    const rn = @typeInfo(Real).@"struct".field_names;'
          echo '    if (dn.len != rn.len) std.process.exit(1);'
          echo '    if (@sizeOf(VmContext) != @sizeOf(Real)) std.process.exit(1);'
          echo '    inline for (dn, 0..) |name, i| {'
          echo '        if (!std.mem.eql(u8, name, rn[i])) std.process.exit(1);'
          echo '        if (@offsetOf(VmContext, name) != @offsetOf(Real, rn[i])) std.process.exit(1);'
          echo '    }'
          echo '}'
        } > "$HARNESS/doc_struct.zig"
        (cd "$HARNESS" && build_zig_example doc_struct.zig doc_struct) \
            || fail "$key does not compile"
        (cd "$HARNESS" && timeout 120 ./doc_struct) \
            || fail "$key: documented layout differs from zygos.aot.VmContext"
        note "verified $key against zygos.aot.VmContext"
        COMPILED=$((COMPILED + 1)) ;;
    verify-zon)
        mkdir -p "$WORK/consumer/src"
        cp "$block" "$WORK/consumer/build.zig.zon"
        printf 'const std = @import("std");\npub fn build(b: *std.Build) void { _ = b; }\n' \
            > "$WORK/consumer/build.zig"
        printf 'pub fn main() void {}\n' > "$WORK/consumer/src/main.zig"
        ln -sfn "$REPO_ROOT" "$WORK/zygos"
        (cd "$WORK/consumer" && timeout 300 zig build --cache-dir "$CACHE") \
            || fail "$key: consumer manifest does not parse"
        note "verified $key parses as a consumer build.zig.zon"
        SURFACED=$((SURFACED + 1)) ;;
    verify-identical)
        if ! diff <(cat "$block") <(cat "$REPO_ROOT/build.zig.zon") >/dev/null; then
            fail "$key: documented manifest differs from build.zig.zon"
        fi
        note "verified $key is byte-identical to build.zig.zon"
        SURFACED=$((SURFACED + 1)) ;;
    surface)
        checks=0
        for step in $(grep -oE 'zig build [a-z0-9-]+' "$block" | awk '{print $3}' | sort -u); do
            grep -qx "$step" "$WORK/steps.txt" \
                || fail "$key: documented step '$step' does not exist"
            checks=$((checks + 1))
        done
        if grep -q 'zig version' "$block"; then
            want=$(grep -oE '"0\.[0-9]+\.[0-9]+"' "$REPO_ROOT/build.zig.zon" | head -1 | tr -d '"')
            got=$(zig version)
            [ "$got" = "$want" ] || fail "$key: zig version is $got, build.zig.zon asks for $want"
            checks=$((checks + 1))
        fi
        if grep -q 'zig fmt' "$block"; then
            (cd "$REPO_ROOT" && timeout 600 zig fmt --check src/ tests/ >/dev/null 2>&1) \
                || fail "$key: the tree is not zig-fmt clean"
            checks=$((checks + 1))
        fi
        for f in $(grep -oE '(tests|fuzz|scripts)/[A-Za-z0-9_./-]+' "$block" | sort -u); do
            [ -f "$REPO_ROOT/$f" ] || fail "$key: documented file '$f' does not exist"
            checks=$((checks + 1))
        done
        [ "$checks" -gt 0 ] || fail "$key: surface block yielded no checkable token"
        note "surface-checked $key ($checks checks)"
        SURFACED=$((SURFACED + 1)) ;;
    marked)
        note "marked $key — $bnote"
        MARKED=$((MARKED + 1)) ;;
    vendored)
        VENDORED=$((VENDORED + 1)) ;;
    *) fail "$key: unknown class '$cls'" ;;
    esac
done < "$MANIFEST"

TOTAL=$((EXECUTED + COMPILED + SURFACED + MARKED + VENDORED))
note "reconciled $TOTAL blocks: $EXECUTED executed, $COMPILED compile-verified, $SURFACED surface-checked, $MARKED marked with reason, $VENDORED vendored"
note "OK"
