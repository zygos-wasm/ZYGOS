const std = @import("std");
const zygos = @import("zygos");
const aot = zygos.aot;

pub fn main() !void {
    const allocator = std.heap.page_allocator;
    std.debug.print("\n[ZYGOS AOT] Executing AOT Compiler Suite...\n", .{});

    // Create simple WASM module with two functions: i64.add and i64.sub
    // Function 0: i64.add (local.get 0, local.get 1, i64.add)
    // Function 1: i64.sub (local.get 0, local.get 1, i64.sub)
    const bytecode = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7E, 0x7E, 0x01, 0x7E, // Type: [i64, i64] -> [i64]
        0x03, 0x03, 0x02, 0x00, 0x00, // Func: 2 functions, type 0
        0x07, 0x0D, 0x02, // Export: 2 exports
        0x03, 0x61, 0x64, 0x64, 0x00, 0x00, // "add" -> func 0
        0x03, 0x73, 0x75, 0x62, 0x00, 0x01, // "sub" -> func 1
        0x0A, 0x11, 0x02, // Code section: 2 bodies
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x7C, 0x0B, // func 0: i64.add
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x7D, 0x0B, // func 1: i64.sub
    };

    var dec = zygos.decoder.Decoder.init(bytecode);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    // Initialize AOT Compiler
    var aot_compiler = aot.AotCompiler.init(allocator);
    var aot_inst = try aot_compiler.compile(&mod);
    defer aot_inst.deinit();

    std.debug.print("--> Success: AOT Module compiled into RX W^X memory.\n", .{});

    // Test function 0 (add)
    const res_add = try aot_inst.invoke(0, &[_]i64{ 100, 42 });
    try std.testing.expectEqual(@as(i64, 142), res_add);
    std.debug.print("--> Success: AOT invoke(add, 100, 42) = {d}\n", .{res_add});

    // Test invokeGeneric
    const v100 = zygos.types.Value{ .i64 = 100 };
    const v42 = zygos.types.Value{ .i64 = 42 };
    const res_generic = try aot_inst.invokeGeneric(0, &[_]zygos.types.Value{ v100, v42 });
    try std.testing.expectEqual(@as(i64, 142), res_generic.i64);
    std.debug.print("--> Success: AOT invokeGeneric(add, 100, 42) = {d}\n", .{res_generic.i64});

    // Test function 1 (sub)
    const res_sub = try aot_inst.invoke(1, &[_]i64{ 100, 42 });
    try std.testing.expectEqual(@as(i64, 58), res_sub);
    std.debug.print("--> Success: AOT invoke(sub, 100, 42) = {d}\n", .{res_sub});

    std.debug.print("\nAOT Baseline Native Tests PASSED.\n", .{});

    std.debug.print("\n[ZYGOS AOT] Executing Control Flow Suite...\n", .{});
    // Module with control flow: block, br, br_if
    const bytecode_cf = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7E, 0x01, 0x7E, // Type: [i64] -> [i64]
        0x03, 0x02, 0x01, 0x00, // Func: 1 function, type 0
        0x07, 0x0B, 0x01, 0x07, 0x74, 0x65, 0x73, 0x74, 0x5F, 0x63, 0x66, 0x00, 0x00, // Export: "test_cf" -> func 0
        0x0A, 0x11, 0x01, // Code section: 1 body, length 17
        0x0F, // Body size: 15
        0x00,
        0x02,
        0x40,
        0x20,
        0x00,
        0x0D,
        0x00,
        0x42,
        0x2A,
        0x0C,
        0x01,
        0x0B,
        0x42,
        0x63,
        0x0B,
    };

    var dec_cf = zygos.decoder.Decoder.init(bytecode_cf);
    var mod_cf = try dec_cf.decode(allocator);
    defer mod_cf.deinit();

    var aot_compiler_cf = aot.AotCompiler.init(allocator);
    var aot_inst_cf = try aot_compiler_cf.compile(&mod_cf);
    defer aot_inst_cf.deinit();

    // Case 1: cond = 1 (true) -> br_if branches to block end and returns -29 (0x63 signed LEB128)
    const res_cf_true = try aot_inst_cf.invoke(0, &[_]i64{1});
    try std.testing.expectEqual(@as(i64, -29), res_cf_true);
    std.debug.print("--> Success: AOT invoke(test_cf, 1) = {d}\n", .{res_cf_true});

    // Case 2: cond = 0 (false) -> br_if does not branch, executes const 42 and br 1 -> returns 42
    const res_cf_false = try aot_inst_cf.invoke(0, &[_]i64{0});
    try std.testing.expectEqual(@as(i64, 42), res_cf_false);
    std.debug.print("--> Success: AOT invoke(test_cf, 0) = {d}\n", .{res_cf_false});

    std.debug.print("\nAOT Control Flow Native Tests PASSED.\n", .{});

    std.debug.print("\n[ZYGOS AOT] Executing Floating Point SSE Suite...\n", .{});
    const bytecode_fp = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7C, 0x7C, 0x01, 0x7C, // Type: [f64, f64] -> [f64]
        0x03, 0x03, 0x02, 0x00, 0x00, // Func: 2 functions, type 0
        0x07, 0x13, 0x02, // Export: 2 exports
        0x06, 0x66, 0x36, 0x34, 0x5F, 0x61, 0x64, 0x00, 0x00, // "f64_ad" -> func 0
        0x06, 0x66, 0x36, 0x34, 0x5F, 0x6D, 0x75, 0x00, 0x01, // "f64_mu" -> func 1
        0x0A, 0x11, 0x02, // Code section: 2 bodies
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0xA0, 0x0B, // func 0: f64.add
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0xA2, 0x0B, // func 1: f64.mul
    };

    var dec_fp = zygos.decoder.Decoder.init(bytecode_fp);
    var mod_fp = try dec_fp.decode(allocator);
    defer mod_fp.deinit();

    var aot_compiler_fp = aot.AotCompiler.init(allocator);
    var aot_inst_fp = try aot_compiler_fp.compile(&mod_fp);
    defer aot_inst_fp.deinit();

    const f10_5 = zygos.types.Value{ .f64 = 10.5 };
    const f2_5 = zygos.types.Value{ .f64 = 2.5 };

    const res_fp_add = try aot_inst_fp.invokeGeneric(0, &[_]zygos.types.Value{ f10_5, f2_5 });
    try std.testing.expectEqual(@as(f64, 13.0), res_fp_add.f64);
    std.debug.print("--> Success: AOT invokeGeneric(f64_add, 10.5, 2.5) = {d}\n", .{res_fp_add.f64});

    const res_fp_mul = try aot_inst_fp.invokeGeneric(1, &[_]zygos.types.Value{ f10_5, f2_5 });
    try std.testing.expectEqual(@as(f64, 26.25), res_fp_mul.f64);
    std.debug.print("--> Success: AOT invokeGeneric(f64_mul, 10.5, 2.5) = {d}\n", .{res_fp_mul.f64});

    std.debug.print("\nAOT Floating Point Native Tests PASSED.\n", .{});

    std.debug.print("\n[ZYGOS AOT] Executing Integer Division & Memory Guard Suite...\n", .{});
    const bytecode_div = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0D, 0x02, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x60, 0x02, 0x7E, 0x7E, 0x01, 0x7E, 0x03,
        0x05, 0x04, 0x00, 0x01, 0x00, 0x00, 0x07, 0x22,
        0x04, 0x05, 0x64, 0x69, 0x76, 0x33, 0x32, 0x00,
        0x00, 0x05, 0x64, 0x69, 0x76, 0x36, 0x34, 0x00,
        0x01, 0x06, 0x75, 0x64, 0x69, 0x76, 0x33, 0x32,
        0x00, 0x02, 0x05, 0x72, 0x65, 0x6D, 0x33, 0x32,
        0x00, 0x03, 0x0A, 0x21, 0x04, 0x07, 0x00, 0x20,
        0x00, 0x20, 0x01, 0x6D, 0x0B, 0x07, 0x00, 0x20,
        0x00, 0x20, 0x01, 0x7F, 0x0B, 0x07, 0x00, 0x20,
        0x00, 0x20, 0x01, 0x6E, 0x0B, 0x07, 0x00, 0x20,
        0x00, 0x20, 0x01, 0x6F, 0x0B,
    };

    var dec_div = zygos.decoder.Decoder.init(bytecode_div);
    var mod_div = try dec_div.decode(allocator);
    defer mod_div.deinit();

    var aot_compiler_div = aot.AotCompiler.init(allocator);
    var aot_inst_div = try aot_compiler_div.compile(&mod_div);
    defer aot_inst_div.deinit();

    // Verify module reference retention (Problema #37)
    try std.testing.expect(aot_inst_div.module != null);

    // Test i32.div_s: 100 / -4 = -25
    const res_div32 = try aot_inst_div.invokeGeneric(0, &[_]zygos.types.Value{ .{ .i32 = 100 }, .{ .i32 = -4 } });
    try std.testing.expectEqual(@as(i32, -25), res_div32.i32);
    std.debug.print("--> Success: AOT i32.div_s(100, -4) = {d}\n", .{res_div32.i32});

    // Test i64.div_s: 1000 / 8 = 125
    const res_div64 = try aot_inst_div.invoke(1, &[_]i64{ 1000, 8 });
    try std.testing.expectEqual(@as(i64, 125), res_div64);
    std.debug.print("--> Success: AOT i64.div_s(1000, 8) = {d}\n", .{res_div64});

    // Test i32.div_u: 100 / 3 = 33
    const res_udiv32 = try aot_inst_div.invokeGeneric(2, &[_]zygos.types.Value{ .{ .i32 = 100 }, .{ .i32 = 3 } });
    try std.testing.expectEqual(@as(i32, 33), res_udiv32.i32);
    std.debug.print("--> Success: AOT i32.div_u(100, 3) = {d}\n", .{res_udiv32.i32});

    // Test i32.rem_s: 100 % 7 = 2
    const res_rem32 = try aot_inst_div.invokeGeneric(3, &[_]zygos.types.Value{ .{ .i32 = 100 }, .{ .i32 = 7 } });
    try std.testing.expectEqual(@as(i32, 2), res_rem32.i32);
    std.debug.print("--> Success: AOT i32.rem_s(100, 7) = {d}\n", .{res_rem32.i32});

    std.debug.print("\nAOT Integer Division & Memory Guard Tests PASSED.\n", .{});

    // Suite 5: .zygos_mod Zero-Copy Mmap & CRC32 Integrity Verification
    const loop_wasm = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01, 0x03,
        's',  'u',  'm',  0x00, 0x00, 0x0A, 0x29, 0x01,
        0x27, 0x01, 0x02, 0x7F, 0x41, 0x01, 0x21, 0x01,
        0x41, 0x00, 0x21, 0x02, 0x03, 0x40, 0x20, 0x02,
        0x20, 0x01, 0x6A, 0x21, 0x02, 0x20, 0x01, 0x41,
        0x01, 0x6A, 0x22, 0x01, 0x20, 0x00, 0x41, 0x01,
        0x6A, 0x49, 0x0D, 0x00, 0x0B, 0x20, 0x02, 0x0B,
    };

    var dec_loop = zygos.decoder.Decoder.init(loop_wasm);
    var mod_loop = try dec_loop.decode(allocator);
    defer mod_loop.deinit();

    const img_path = ".zygos_bench_tmp.zygos_mod";
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, img_path) catch {};
    try aot.binary_image.BinaryImageLoader.saveBinaryImage(allocator, &mod_loop, img_path);

    var mapped_img = try aot.binary_image.BinaryImageLoader.mapBinaryImageZeroCopy(allocator, img_path);
    defer mapped_img.deinit();
    try std.testing.expectEqual(@as(usize, 1), mapped_img.mod.codes.len);
    try std.testing.expect(mapped_img.containsPtr(mapped_img.mod.codes[0].code.ptr));
    try std.testing.expectEqualSlices(u8, mod_loop.codes[0].code, mapped_img.mod.codes[0].code);
    std.debug.print("--> Success: Zero-copy mmap .zygos_mod mapped_len={d}B (code slice inside mapping).\n", .{mapped_img.mapped_len});

    // Suite 6: CompilationCache + AotCompiler + AotModuleLoader Hit/Miss Verification
    const cache_dir = ".zygos_aot_bench_cache";
    defer std.Io.Dir.cwd().deleteTree(std.Options.debug_io, cache_dir) catch {};
    var comp_cache = try aot.CompilationCache.init(allocator, cache_dir);
    defer comp_cache.deinit();
    const keypair = std.crypto.sign.Ed25519.KeyPair.generate(std.Options.debug_io);

    var mod_loader1 = aot.compiler.loader.AotModuleLoader.initWithCache(
        allocator,
        &comp_cache,
        keypair.secret_key.toBytes(),
        keypair.public_key.toBytes(),
    );
    var inst_miss = try mod_loader1.loadOrCompileModule(&mapped_img.mod, loop_wasm);
    defer inst_miss.deinit();
    try std.testing.expect(!mod_loader1.last_cache_hit);

    var mod_loader2 = aot.compiler.loader.AotModuleLoader.initWithCache(
        allocator,
        &comp_cache,
        keypair.secret_key.toBytes(),
        keypair.public_key.toBytes(),
    );
    var inst_hit = try mod_loader2.loadOrCompileModule(&mapped_img.mod, loop_wasm);
    defer inst_hit.deinit();
    try std.testing.expect(mod_loader2.last_cache_hit);
    const cached_res = try inst_hit.invokeGeneric(0, &[_]zygos.types.Value{.{ .i32 = 100 }});
    try std.testing.expectEqual(@as(i32, 5050), cached_res.i32);
    std.debug.print("--> Success: CompilationCache miss->hit verified (sum(100)={d}).\n", .{cached_res.i32});

    // Suite 7: Real Timing Benchmark — Interpreter vs AOT vs JIT on sum(1..10000)
    const bench_n: i32 = 10_000;
    const bench_rounds: usize = 200;
    const expected_sum: i32 = 50_005_000;

    var vm_store = zygos.vm.Store.init(allocator);
    defer vm_store.deinit();
    var vm_linker = zygos.Linker.init(allocator);
    defer vm_linker.deinit();
    var vm_inst = try zygos.instantiate(allocator, &vm_store, &mod_loop, &vm_linker);
    defer vm_inst.deinit();
    vm_store.active_instance = vm_inst;

    // 7a. Interpreter timing
    const t_interp_start = zygos.telemetry.getNsTimestamp();
    var interp_out: [1]zygos.types.Value = undefined;
    for (0..bench_rounds) |_| {
        try vm_inst.invokeFunctionIdx(0, &.{.{ .i32 = bench_n }}, &interp_out);
        try std.testing.expectEqual(expected_sum, interp_out[0].i32);
    }
    const interp_ns = zygos.telemetry.getNsTimestamp() - t_interp_start;

    // 7b. JIT timing
    const jit_disp = try zygos.jit.compileModuleJit(allocator, &mod_loop, false);
    defer {
        jit_disp.deinit();
        allocator.destroy(jit_disp);
    }
    const t_jit_start = zygos.telemetry.getNsTimestamp();
    const jit_args = [_]i64{bench_n};
    for (0..bench_rounds) |_| {
        const jr = try jit_disp.invoke(&vm_store, 0, &jit_args);
        try std.testing.expectEqual(@as(i32, expected_sum), @as(i32, @truncate(jr)));
    }
    const jit_ns = zygos.telemetry.getNsTimestamp() - t_jit_start;

    // 7c. AOT timing
    const t_aot_start = zygos.telemetry.getNsTimestamp();
    for (0..bench_rounds) |_| {
        const ar = try inst_hit.invokeGeneric(0, &[_]zygos.types.Value{.{ .i32 = bench_n }});
        try std.testing.expectEqual(expected_sum, ar.i32);
    }
    const aot_ns = zygos.telemetry.getNsTimestamp() - t_aot_start;

    std.debug.print(
        "[BENCH sum({d}) x {d}] Interpreter: {d} us | JIT: {d} us | AOT: {d} us\n",
        .{ bench_n, bench_rounds, interp_ns / 1000, jit_ns / 1000, aot_ns / 1000 },
    );

    // Suite 8: .zygos_mod v3 Flat POD Table Zero-Alloc / O(1) Verification + v2 Compat
    const img_v3_path = ".zygos_bench_v3_tmp.zygos_mod";
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, img_v3_path) catch {};
    try aot.binary_image.BinaryImageLoader.saveBinaryImageV3(allocator, &mod_loop, img_v3_path);

    // 8a. Zero-parsing O(1) v3 fast path into MappedBinaryImage + real execution
    var mapped_v3 = try aot.binary_image.BinaryImageLoader.mapBinaryImageZeroCopy(allocator, img_v3_path);
    defer mapped_v3.deinit();
    try std.testing.expect(mapped_v3.used_flat_v3_fast_path);
    try std.testing.expect(mapped_v3.usedFlatV3FastPath());
    try std.testing.expect(mapped_v3.containsPtr(@ptrCast(mapped_v3.mod.functions.ptr)));
    try std.testing.expect(mapped_v3.containsPtr(mapped_v3.mod.exports[0].name.ptr));
    try std.testing.expect(mapped_v3.containsPtr(mapped_v3.mod.codes[0].code.ptr));
    try std.testing.expect(mapped_v3.containsPtr(@ptrCast(mapped_v3.mod.types[0].def.func.params.ptr)));
    try std.testing.expectEqualSlices(u32, mod_loop.functions, mapped_v3.mod.functions);
    try std.testing.expectEqualStrings("sum", mapped_v3.mod.exports[0].name);
    try std.testing.expectEqualSlices(u8, mod_loop.codes[0].code, mapped_v3.mod.codes[0].code);

    // Execute v3 zero-parsed Module on both VM and AOT
    {
        var v3_store = zygos.vm.Store.init(allocator);
        defer v3_store.deinit();
        var v3_linker = zygos.Linker.init(allocator);
        defer v3_linker.deinit();
        var v3_inst = try zygos.instantiate(allocator, &v3_store, &mapped_v3.mod, &v3_linker);
        defer v3_inst.deinit();
        const vm_res = try v3_inst.invokeFunctionName(allocator, &v3_store, "sum", &.{.{ .i32 = 100 }});
        defer allocator.free(vm_res);
        try std.testing.expectEqual(@as(i32, 5050), vm_res[0].i32);

        var v3_aot_comp = aot.AotCompiler.init(allocator);
        var v3_aot_inst = try v3_aot_comp.compile(&mapped_v3.mod);
        defer v3_aot_inst.deinit();
        const aot_res = try v3_aot_inst.invokeGeneric(0, &[_]zygos.types.Value{.{ .i32 = 100 }});
        try std.testing.expectEqual(@as(i32, 5050), aot_res.i32);
    }

    // 8b. True Zero-Alloc / O(1) Flat POD view directly over mmap
    var flat_img = try aot.binary_image.BinaryImageLoader.mapBinaryImageFlatZeroCopy(img_v3_path, true);
    defer flat_img.deinit();
    try std.testing.expectEqual(@as(u32, 3), flat_img.view.header.version);
    try std.testing.expectEqual(@as(usize, 1), flat_img.view.functions.len);
    try std.testing.expectEqual(@as(usize, 1), flat_img.view.types.len);
    try std.testing.expectEqual(@as(usize, 1), flat_img.view.exports.len);
    try std.testing.expectEqual(@as(usize, 1), flat_img.view.codes.len);
    try std.testing.expect(flat_img.containsPtr(@ptrCast(flat_img.view.functions.ptr)));
    try std.testing.expect(flat_img.containsPtr(@ptrCast(flat_img.view.types.ptr)));
    try std.testing.expect(flat_img.containsPtr(@ptrCast(flat_img.view.exports.ptr)));
    try std.testing.expect(flat_img.containsPtr(@ptrCast(flat_img.view.codes.ptr)));
    try std.testing.expectEqualSlices(u32, mod_loop.functions, flat_img.view.functions);
    try std.testing.expectEqualStrings("sum", try flat_img.view.exportName(flat_img.view.exports[0]));
    const flat_code = try flat_img.view.codeBytes(flat_img.view.codes[0]);
    try std.testing.expect(flat_img.containsPtr(flat_code.ptr));
    try std.testing.expectEqualSlices(u8, mod_loop.codes[0].code, flat_code);

    // 8c. Benchmark O(1) v3 zero-parsing MappedBinaryImage vs v2 load on a 256-function module
    const fn_n: usize = 256;
    const bulk_funcs = try allocator.alloc(u32, fn_n);
    defer allocator.free(bulk_funcs);
    @memset(bulk_funcs, 0);
    const bulk_codes = try allocator.alloc(zygos.module.FuncBody, fn_n);
    defer allocator.free(bulk_codes);
    for (bulk_codes) |*bc| bc.* = mod_loop.codes[0];
    var mod_bulk = mod_loop;
    mod_bulk.functions = bulk_funcs;
    mod_bulk.codes = bulk_codes;

    const bulk_v2_path = ".zygos_bulk_v2.zygos_mod";
    const bulk_v3_path = ".zygos_bulk_v3.zygos_mod";
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, bulk_v2_path) catch {};
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, bulk_v3_path) catch {};
    try aot.binary_image.BinaryImageLoader.saveBinaryImage(allocator, &mod_bulk, bulk_v2_path);
    try aot.binary_image.BinaryImageLoader.saveBinaryImageV3(allocator, &mod_bulk, bulk_v3_path);

    const t_v2_start = zygos.telemetry.getNsTimestamp();
    var bulk_v2_img = try aot.binary_image.BinaryImageLoader.mapBinaryImageZeroCopyExt(allocator, bulk_v2_path, false);
    const v2_load_ns = zygos.telemetry.getNsTimestamp() - t_v2_start;
    defer bulk_v2_img.deinit();
    try std.testing.expect(!bulk_v2_img.used_flat_v3_fast_path);

    const t_v3_mapped_start = zygos.telemetry.getNsTimestamp();
    var bulk_v3_mapped = try aot.binary_image.BinaryImageLoader.mapBinaryImageZeroCopyExt(allocator, bulk_v3_path, false);
    const v3_mapped_ns = zygos.telemetry.getNsTimestamp() - t_v3_mapped_start;
    defer bulk_v3_mapped.deinit();
    try std.testing.expect(bulk_v3_mapped.used_flat_v3_fast_path);
    try std.testing.expect(bulk_v3_mapped.containsPtr(@ptrCast(bulk_v3_mapped.mod.functions.ptr)));
    try std.testing.expect(bulk_v3_mapped.containsPtr(bulk_v3_mapped.mod.codes[fn_n - 1].code.ptr));

    const t_v3_start = zygos.telemetry.getNsTimestamp();
    var bulk_v3_flat = try aot.binary_image.BinaryImageLoader.mapBinaryImageFlatZeroCopy(bulk_v3_path, false);
    const v3_load_ns = zygos.telemetry.getNsTimestamp() - t_v3_start;
    defer bulk_v3_flat.deinit();

    try std.testing.expectEqual(fn_n, bulk_v3_flat.view.functions.len);
    try std.testing.expect(bulk_v3_flat.containsPtr(@ptrCast(bulk_v3_flat.view.functions.ptr)));
    std.debug.print(
        "--> Success: .zygos_mod v3 zero-parsing load ({d} funcs): v2={d} us | v3_mapped={d} us | v3_flat={d} us\n",
        .{ fn_n, v2_load_ns / 1000, v3_mapped_ns / 1000, v3_load_ns / 1000 },
    );

    // Suite 9: Standalone Native Executable Packager (PE32+ / ELF64) — Real OS Child Execution
    // Real WASM module: () -> i32 computing (6 * 7) = 42
    const wasm_42 = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, // Type 0: () -> i32
        0x03, 0x02, 0x01, 0x00, // Func 0: type 0
        0x07, 0x08, 0x01, 0x04,
        'm',  'a',  'i',  'n',
        0x00, 0x00,
        0x0A, 0x09, 0x01, 0x07, 0x00, 0x41, 0x06, 0x41, 0x07, 0x6C, 0x0B, // i32.const 6; i32.const 7; i32.mul; end
    };

    var dec_42 = zygos.decoder.Decoder.init(wasm_42);
    var mod_42 = try dec_42.decode(allocator);
    defer mod_42.deinit();

    var aot_comp_42 = aot.AotCompiler.init(allocator);
    var aot_inst_42 = try aot_comp_42.compile(&mod_42);
    defer aot_inst_42.deinit();

    // Cross-target header verification (PE32+ x86_64, ELF64 x86_64, ELF64 aarch64)
    const pe_bytes = try aot.standalone_packager.packageAotInstance(allocator, &aot_inst_42, 0, .pe32_plus_x86_64);
    defer allocator.free(pe_bytes);
    try std.testing.expectEqualStrings("MZ", pe_bytes[0..2]);
    try std.testing.expectEqualStrings("PE\x00\x00", pe_bytes[0x40..0x44]);

    const elf_x64_bytes = try aot.standalone_packager.packageAotInstance(allocator, &aot_inst_42, 0, .elf64_x86_64);
    defer allocator.free(elf_x64_bytes);
    try std.testing.expectEqualStrings("\x7fELF", elf_x64_bytes[0..4]);
    try std.testing.expectEqual(@as(u16, 62), std.mem.readInt(u16, elf_x64_bytes[18..20], .little));

    const elf_arm64_bytes = try aot.standalone_packager.packageExecutable(allocator, &[_]u8{ 0x40, 0x05, 0x80, 0x52, 0xC0, 0x03, 0x5F, 0xD6 }, 0, .elf64_aarch64);
    defer allocator.free(elf_arm64_bytes);
    try std.testing.expectEqualStrings("\x7fELF", elf_arm64_bytes[0..4]);
    try std.testing.expectEqual(@as(u16, 183), std.mem.readInt(u16, elf_arm64_bytes[18..20], .little));

    const host_exe_path = if (@import("builtin").os.tag == .windows)
        ".zygos_standalone_42.exe"
    else
        "./.zygos_standalone_42";
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, host_exe_path) catch {};

    const host_exe_bytes = try aot.standalone_packager.packageAotInstance(
        allocator,
        &aot_inst_42,
        0,
        aot.standalone_packager.TargetFormat.hostDefault(),
    );
    defer allocator.free(host_exe_bytes);
    try aot.standalone_packager.writeExecutableToFile(host_exe_bytes, host_exe_path);

    var io_threaded = zygos.module.initProcessIo(allocator);
    defer io_threaded.deinit();
    const child_res = try std.process.run(allocator, io_threaded.io(), .{
        .argv = &.{host_exe_path},
    });
    defer allocator.free(child_res.stdout);
    defer allocator.free(child_res.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 42 }, child_res.term);
    std.debug.print("--> Success: Standalone native executable ({s}, {d} bytes) exited with status 42.\n", .{
        @tagName(aot.standalone_packager.TargetFormat.hostDefault()),
        host_exe_bytes.len,
    });
}
