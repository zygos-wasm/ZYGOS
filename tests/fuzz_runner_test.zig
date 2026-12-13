const std = @import("std");
const zygos = @import("zygos");

const fuzz_decoder = @import("fuzz/fuzz_decoder.zig");
const fuzz_jit_diff = @import("fuzz/fuzz_jit_diff.zig");
const fuzz_component = @import("fuzz/fuzz_component.zig");
const fuzz_wasi = @import("fuzz/fuzz_wasi.zig");

test "Google OSS-Fuzz Target 1: Fuzz Decoder & Validator" {
    // 1. Valid Minimal WASM
    const valid_wasm = "\x00asm\x01\x00\x00\x00";
    const res1 = fuzz_decoder.fuzz(valid_wasm.ptr, valid_wasm.len);
    try std.testing.expectEqual(@as(c_int, 0), res1);

    // 2. Malformed Truncated Header
    const bad_header = "\x00asm\x01";
    const res2 = fuzz_decoder.fuzz(bad_header.ptr, bad_header.len);
    try std.testing.expectEqual(@as(c_int, 0), res2);

    // 3. Corrupted LEB128 & Invalid Section ID
    const corrupted = "\x00asm\x01\x00\x00\x00\xff\xff\xff\xff\xff\x7f\x00";
    const res3 = fuzz_decoder.fuzz(corrupted.ptr, corrupted.len);
    try std.testing.expectEqual(@as(c_int, 0), res3);
}

test "Google OSS-Fuzz Target 2: Differential JIT Execution" {
    // Add module
    const add_wasm = "\x00asm\x01\x00\x00\x00\x01\x07\x01\x60\x02\x7f\x7f\x01\x7f\x03\x02\x01\x00\x07\x07\x01\x03\x61\x64\x64\x00\x00\x0a\x09\x01\x07\x00\x20\x00\x20\x01\x6a\x0b";
    const res = fuzz_jit_diff.fuzz(add_wasm.ptr, add_wasm.len);
    try std.testing.expectEqual(@as(c_int, 0), res);
}

test "Google OSS-Fuzz Target 3: Component Model Parser" {
    // Component Header
    const comp_header = "\x00asm\x0d\x00\x01\x00";
    const res1 = fuzz_component.fuzz(comp_header.ptr, comp_header.len);
    try std.testing.expectEqual(@as(c_int, 0), res1);

    // Malformed Component Header
    const bad_comp = "\x00asm\x0d\x00\x00\x00";
    const res2 = fuzz_component.fuzz(bad_comp.ptr, bad_comp.len);
    try std.testing.expectEqual(@as(c_int, 0), res2);
}

test "Google OSS-Fuzz Target 4: WASI Preview 2 & EventLoop Fuzzing" {
    // WASI _start module
    const wasi_wasm = "\x00asm\x01\x00\x00\x00\x01\x04\x01\x60\x00\x00\x03\x02\x01\x00\x07\x0a\x01\x06\x5f\x73\x74\x61\x72\x74\x00\x00\x0a\x04\x01\x02\x00\x0b";
    const res = fuzz_wasi.fuzz(wasi_wasm.ptr, wasi_wasm.len);
    try std.testing.expectEqual(@as(c_int, 0), res);
}
