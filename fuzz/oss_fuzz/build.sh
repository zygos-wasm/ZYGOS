#!/bin/bash -eu
# Google OSS-Fuzz continuous compilation script for ZYGOS

echo "[OSS-Fuzz] Building ZYGOS fuzzing target..."
cd "$SRC/zygos"

zig build zygos-fuzz-target -Doptimize=ReleaseSafe

$CXX $CXXFLAGS \
    "$SRC/zygos/zig-out/lib/libzygos_fuzz_target.a" \
    $LIB_FUZZING_ENGINE \
    -lpthread -ldl -lm \
    -o "$OUT/zygos_fuzzer"

cp fuzz/wasm.dict "$OUT/zygos_fuzzer.dict"

CORPUS_STAGE=$(mktemp -d)
trap 'rm -rf "$CORPUS_STAGE"' EXIT
for CORPUS_DIR in fuzz/corpus/*; do
    if [ -d "$CORPUS_DIR" ]; then
        find "$CORPUS_DIR" -maxdepth 1 -type f -name '*.wasm' -exec cp -f {} "$CORPUS_STAGE/" \;
    fi
done
if [ -n "$(ls -A "$CORPUS_STAGE")" ]; then
    (cd "$CORPUS_STAGE" && zip -q -r "$OUT/zygos_fuzzer_seed_corpus.zip" ./*)
fi

echo "[OSS-Fuzz] Fuzz target built and packaged successfully."
