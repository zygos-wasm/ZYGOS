//! Deterministic byte-level verification that x86_64 codegen emits MFENCE
//! (0F AE F0) for WebAssembly atomic.fence (0xFE 0x03 0x00).
//!
//! WebAssembly atomic.fence is sequentially consistent and orders StoreLoad
//! pairs. x86-TSO permits StoreLoad reordering via store buffers, so eliding
//! atomic.fence weakens guest ordering relative to the interpreter.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const jit = zygos.jit;
const jit_impl = zygos.jit_impl;
const types = zygos.types;
const module_pkg = zygos.module;

const ValType = types.ValType;
const FuncType = types.FuncType;
const FuncBody = module_pkg.FuncBody;

const MFENCE_BYTES = [_]u8{ 0x0F, 0xAE, 0xF0 };

fn countPattern(haystack: []const u8, needle: []const u8) usize {
    if (needle.len == 0 or haystack.len < needle.len) return 0;
    var count: usize = 0;
    var idx: usize = 0;
    while (idx + needle.len <= haystack.len) {
        if (std.mem.eql(u8, haystack[idx .. idx + needle.len], needle)) {
            count += 1;
            idx += needle.len;
        } else {
            idx += 1;
        }
    }
    return count;
}

fn buildMemoryFuncWasm(allocator: std.mem.Allocator, body_ops: []const u8) ![]u8 {
    var wasm: std.ArrayList(u8) = .empty;
    errdefer wasm.deinit(allocator);

    // Magic + version
    try wasm.appendSlice(allocator, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
    // Type section (id=1): 1 type () -> i32
    try wasm.appendSlice(allocator, &.{ 0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F });
    // Function section (id=3): 1 func of type 0
    try wasm.appendSlice(allocator, &.{ 0x03, 0x02, 0x01, 0x00 });
    // Memory section (id=5): 1 memory, min=1 page
    try wasm.appendSlice(allocator, &.{ 0x05, 0x03, 0x01, 0x00, 0x01 });

    // Code section (id=10): 1 body with 0 local decls + body_ops
    const body_size: u8 = @intCast(1 + body_ops.len);
    const sec_size: u8 = @intCast(1 + 1 + body_size);
    try wasm.appendSlice(allocator, &.{ 0x0A, sec_size, 0x01, body_size, 0x00 });
    try wasm.appendSlice(allocator, body_ops);

    return wasm.toOwnedSlice(allocator);
}

fn encodeBodyX64(allocator: std.mem.Allocator, ft: FuncType, body: FuncBody) ![]u8 {
    var cfg = try jit.buildCfg(allocator, ft, body, false, null, false);
    defer cfg.deinit();

    var reg_alloc = jit_impl.LinearScanAllocator.init(allocator);
    defer reg_alloc.deinit();
    const reg_map = try reg_alloc.allocate(&cfg);

    var mach_list = try jit_impl.selectInstructionsX64(allocator, &cfg, reg_map, 0, @intCast(ft.params.len), 0, 0);
    defer mach_list.deinit();

    var enc = jit_impl.X64Encoder.init(allocator);
    defer enc.deinit();
    enc.cfg = &cfg;
    enc.reg_map = reg_map;
    for (mach_list.items) |mi| {
        try enc.encode(mi);
    }
    try enc.resolveJumps();

    return allocator.dupe(u8, enc.getCode());
}

test "x86_64 selector+encoder: decoded wasm module with atomic.fence emits MFENCE (0F AE F0)" {
    const allocator = std.testing.allocator;

    const fenced_ops = [_]u8{
        0x41, 0x00, // i32.const 0
        0x41, 0x2A, // i32.const 42
        0x36, 0x02, 0x00, // i32.store align=2 offset=0
        0xFE, 0x03, 0x00, // atomic.fence (reserved 0x00)
        0x41, 0x00, // i32.const 0
        0x28, 0x02, 0x00, // i32.load align=2 offset=0
        0x0B, // end
    };
    const ctrl_ops = [_]u8{
        0x41, 0x00, // i32.const 0
        0x41, 0x2A, // i32.const 42
        0x36, 0x02, 0x00, // i32.store align=2 offset=0
        0x41, 0x00, // i32.const 0
        0x28, 0x02, 0x00, // i32.load align=2 offset=0
        0x0B, // end
    };

    const fenced_wasm = try buildMemoryFuncWasm(allocator, &fenced_ops);
    defer allocator.free(fenced_wasm);
    var fenced_mod = try zygos.parseAndValidate(allocator, fenced_wasm);
    defer fenced_mod.deinit();

    const fenced_code = try encodeBodyX64(allocator, fenced_mod.types[0].def.func, fenced_mod.codes[0]);
    defer allocator.free(fenced_code);
    try std.testing.expectEqual(@as(usize, 1), countPattern(fenced_code, &MFENCE_BYTES));

    const ctrl_wasm = try buildMemoryFuncWasm(allocator, &ctrl_ops);
    defer allocator.free(ctrl_wasm);
    var ctrl_mod = try zygos.parseAndValidate(allocator, ctrl_wasm);
    defer ctrl_mod.deinit();

    const ctrl_code = try encodeBodyX64(allocator, ctrl_mod.types[0].def.func, ctrl_mod.codes[0]);
    defer allocator.free(ctrl_code);
    try std.testing.expectEqual(@as(usize, 0), countPattern(ctrl_code, &MFENCE_BYTES));
}

test "x86_64 JIT baseline tier: compileFunctionJit emits MFENCE for atomic.fence" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    const ft = FuncType{ .params = &.{}, .results = &[_]ValType{.i32} };
    const fenced_ops = [_]u8{
        0x41, 0x00, 0x41, 0x2A, 0x36, 0x02, 0x00,
        0xFE, 0x03, 0x00, 0x41, 0x00, 0x28, 0x02,
        0x00, 0x0B,
    };
    const ctrl_ops = [_]u8{
        0x41, 0x00, 0x41, 0x2A, 0x36, 0x02, 0x00,
        0x41, 0x00, 0x28, 0x02, 0x00, 0x0B,
    };

    const fenced_res = try jit.compileFunctionJit(
        allocator,
        ft,
        .{ .locals = &.{}, .code = &fenced_ops },
        0,
        .baseline,
        false,
        null,
        false,
    );
    defer allocator.free(fenced_res.code);
    try std.testing.expectEqual(@as(usize, 1), countPattern(fenced_res.code, &MFENCE_BYTES));

    const ctrl_res = try jit.compileFunctionJit(
        allocator,
        ft,
        .{ .locals = &.{}, .code = &ctrl_ops },
        0,
        .baseline,
        false,
        null,
        false,
    );
    defer allocator.free(ctrl_res.code);
    try std.testing.expectEqual(@as(usize, 0), countPattern(ctrl_res.code, &MFENCE_BYTES));
}

test "x86_64 JIT optimizing tier: compileFunctionJit preserves MFENCE across SSA and peephole" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    const ft = FuncType{ .params = &.{}, .results = &[_]ValType{.i32} };

    const single_ops = [_]u8{
        0x41, 0x00, 0x41, 0x2A, 0x36, 0x02, 0x00,
        0xFE, 0x03, 0x00, 0x41, 0x00, 0x28, 0x02,
        0x00, 0x0B,
    };
    const two_sep_ops = [_]u8{
        0x41, 0x00, 0x41, 0x01, 0x36, 0x02, 0x00,
        0xFE, 0x03, 0x00,
        0x41, 0x00, 0x28, 0x02, 0x00, 0x1A, // load; drop
        0x41, 0x00, 0x41, 0x02, 0x36, 0x02,
        0x00, 0xFE, 0x03, 0x00, 0x41, 0x00,
        0x28, 0x02, 0x00, 0x0B,
    };
    const consec_ops = [_]u8{
        0x41, 0x00, 0x41, 0x2A, 0x36, 0x02, 0x00,
        0xFE, 0x03, 0x00, 0xFE, 0x03, 0x00, 0x41,
        0x00, 0x28, 0x02, 0x00, 0x0B,
    };
    const ctrl_ops = [_]u8{
        0x41, 0x00, 0x41, 0x2A, 0x36, 0x02, 0x00,
        0x41, 0x00, 0x28, 0x02, 0x00, 0x0B,
    };

    const single_res = try jit.compileFunctionJit(allocator, ft, .{ .locals = &.{}, .code = &single_ops }, 0, .optimizing, false, null, false);
    defer allocator.free(single_res.code);
    try std.testing.expectEqual(@as(usize, 1), countPattern(single_res.code, &MFENCE_BYTES));

    const sep_res = try jit.compileFunctionJit(allocator, ft, .{ .locals = &.{}, .code = &two_sep_ops }, 0, .optimizing, false, null, false);
    defer allocator.free(sep_res.code);
    try std.testing.expectEqual(@as(usize, 2), countPattern(sep_res.code, &MFENCE_BYTES));

    const consec_res = try jit.compileFunctionJit(allocator, ft, .{ .locals = &.{}, .code = &consec_ops }, 0, .optimizing, false, null, false);
    defer allocator.free(consec_res.code);
    try std.testing.expectEqual(@as(usize, 1), countPattern(consec_res.code, &MFENCE_BYTES));

    const ctrl_res = try jit.compileFunctionJit(allocator, ft, .{ .locals = &.{}, .code = &ctrl_ops }, 0, .optimizing, false, null, false);
    defer allocator.free(ctrl_res.code);
    try std.testing.expectEqual(@as(usize, 0), countPattern(ctrl_res.code, &MFENCE_BYTES));
}
