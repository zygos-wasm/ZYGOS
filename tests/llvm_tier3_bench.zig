const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;

// Compute module: func 0(n: i64) -> i64 computes sum(0..n) via tight loop.
const SUM_LOOP_WASM = &[_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7E, 0x01, 0x7E, // type 0: (i64) -> i64
    0x03, 0x02, 0x01, 0x00, // func 0 -> type 0
    0x07, 0x07, 0x01, 0x03, 's', 'u', 'm', 0x00, 0x00, // export "sum"
    0x0A, 0x1E, 0x01, // code section: 1 body
    0x1C, // body size: 28 bytes
    0x01, 0x02, 0x7E, // 2 i64 locals: local[1]=acc, local[2]=i
    0x03, 0x40, // loop void
    0x20, 0x01, // local.get 1 (acc)
    0x20, 0x02, // local.get 2 (i)
    0x7C, // i64.add
    0x21, 0x01, // local.set 1
    0x20, 0x02, // local.get 2
    0x42, 0x01, // i64.const 1
    0x7C, // i64.add
    0x22, 0x02, // local.tee 2
    0x20, 0x00, // local.get 0 (n)
    0x53, // i64.lt_s
    0x0D, 0x00, // br_if 0
    0x0B, // end loop
    0x20, 0x01, // local.get 1
    0x0B, // end func
};

// Compute module 2: ARX hash/crypto mixing loop (n: i64) -> i64
const CRYPTO_HASH_WASM = &[_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7E, 0x01, 0x7E,
    0x03, 0x02, 0x01, 0x00, 0x07, 0x08, 0x01, 0x04,
    'h',  'a',  's',  'h',  0x00, 0x00, 0x0A, 0x2F,
    0x01, 0x2D,
    0x01, 0x02, 0x7E, // local[1]=state, local[2]=i
    0x42, 0x9E, 0x9F, 0xAF, 0xBE, 0x01, 0x21, 0x01, // state = const
    0x03, 0x40,
    0x20, 0x01, 0x20, 0x02, 0x85, // state ^= i (i64.xor)
    0x42, 0x2D, 0x7E, // * 45 (i64.mul)
    0x42, 0x0D, 0x89, // rotl 13 (i64.rotl)
    0x42, 0x07, 0x7C, // + 7 (i64.add)
    0x21, 0x01, 0x20,
    0x02, 0x42, 0x01,
    0x7C, 0x22, 0x02,
    0x20, 0x00, 0x53,
    0x0D, 0x00, 0x0B,
    0x20, 0x01, 0x0B,
};

// Compute module 3: 8x8 nested (i, j, k) dense matrix multiply C[i,j] += A[i,k] * B[k,j] (reps: i64) -> i64
fn appendLebU32(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, val: u32) !void {
    var v = val;
    while (true) {
        var byte: u8 = @intCast(v & 0x7F);
        v >>= 7;
        if (v != 0) byte |= 0x80;
        try buf.append(alloc, byte);
        if (v == 0) break;
    }
}

fn appendLebI64(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, val: i64) !void {
    var v = val;
    while (true) {
        const byte: u8 = @intCast(@as(u7, @truncate(@as(u64, @bitCast(v)))));
        v >>= 7;
        const sign_bit = (byte & 0x40) != 0;
        const done = (v == 0 and !sign_bit) or (v == -1 and sign_bit);
        try buf.append(alloc, if (done) byte else (byte | 0x80));
        if (done) break;
    }
}

fn appendSection(wasm: *std.ArrayList(u8), alloc: std.mem.Allocator, id: u8, payload: []const u8) !void {
    try wasm.append(alloc, id);
    try appendLebU32(wasm, alloc, @intCast(payload.len));
    try wasm.appendSlice(alloc, payload);
}

fn buildDenseMatmulWasm(allocator: std.mem.Allocator) ![]u8 {
    var wasm: std.ArrayList(u8) = .empty;
    errdefer wasm.deinit(allocator);

    try wasm.appendSlice(allocator, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
    // Type 0: (i64) -> i64
    try appendSection(&wasm, allocator, 1, &.{ 0x01, 0x60, 0x01, 0x7E, 0x01, 0x7E });
    // Function 0 -> Type 0
    try appendSection(&wasm, allocator, 3, &.{ 0x01, 0x00 });
    // Memory 0: min 1 page (64 KiB)
    try appendSection(&wasm, allocator, 5, &.{ 0x01, 0x00, 0x01 });
    // Export "mat" -> func 0
    try appendSection(&wasm, allocator, 7, &.{ 0x01, 0x03, 'm', 'a', 't', 0x00, 0x00 });

    // Locals: 0=reps(i64), 1=r(i64), 2=i(i64), 3=j(i64), 4=k(i64), 5=sum(i64), 6=checksum(i64), 7=c_addr(i32)
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(allocator);
    try body.appendSlice(allocator, &.{ 0x02, 0x06, 0x7E, 0x01, 0x7F });

    // Initialize A[0..64], B[0..64], C[0..64]: k = 0..64
    try body.appendSlice(allocator, &.{ 0x42, 0x00, 0x21, 0x04 }); // k = 0
    try body.appendSlice(allocator, &.{ 0x03, 0x40 }); // loop init
    // c_addr = i32(k) * 8
    try body.appendSlice(allocator, &.{ 0x20, 0x04, 0xA7, 0x41, 0x03, 0x74, 0x22, 0x07 });
    // mem[c_addr + 0] = k + 1 (A)
    try body.appendSlice(allocator, &.{ 0x20, 0x04, 0x42, 0x01, 0x7C, 0x37, 0x03, 0x00 });
    // mem[c_addr + 512] = k * 3 + 2 (B)
    try body.appendSlice(allocator, &.{ 0x20, 0x07, 0x20, 0x04, 0x42, 0x03, 0x7E, 0x42, 0x02, 0x7C, 0x37, 0x03 });
    try appendLebU32(&body, allocator, 512);
    // mem[c_addr + 1024] = 0 (C)
    try body.appendSlice(allocator, &.{ 0x20, 0x07, 0x42, 0x00, 0x37, 0x03 });
    try appendLebU32(&body, allocator, 1024);
    // k += 1; br_if init (k < 64)
    try body.appendSlice(allocator, &.{ 0x20, 0x04, 0x42, 0x01, 0x7C, 0x22, 0x04, 0x42 });
    try appendLebI64(&body, allocator, 64);
    try body.appendSlice(allocator, &.{ 0x53, 0x0D, 0x00, 0x0B });

    // r = 0; checksum = 0
    try body.appendSlice(allocator, &.{ 0x42, 0x00, 0x21, 0x01, 0x42, 0x00, 0x21, 0x06 });
    try body.appendSlice(allocator, &.{ 0x03, 0x40 }); // loop r
    try body.appendSlice(allocator, &.{ 0x42, 0x00, 0x21, 0x02 }); // i = 0
    try body.appendSlice(allocator, &.{ 0x03, 0x40 }); // loop i
    try body.appendSlice(allocator, &.{ 0x42, 0x00, 0x21, 0x03 }); // j = 0
    try body.appendSlice(allocator, &.{ 0x03, 0x40 }); // loop j

    // c_addr = ((i32(i) << 3) + i32(j)) << 3
    try body.appendSlice(allocator, &.{ 0x20, 0x02, 0xA7, 0x41, 0x03, 0x74, 0x20, 0x03, 0xA7, 0x6A, 0x41, 0x03, 0x74, 0x22, 0x07 });
    // sum = i64.load(c_addr + 1024)
    try body.appendSlice(allocator, &.{ 0x29, 0x03 });
    try appendLebU32(&body, allocator, 1024);
    try body.appendSlice(allocator, &.{ 0x21, 0x05 });

    // k = 0; loop k < 8: sum += A[i,k] * B[k,j]
    try body.appendSlice(allocator, &.{ 0x42, 0x00, 0x21, 0x04 });
    try body.appendSlice(allocator, &.{ 0x03, 0x40 }); // loop k
    try body.appendSlice(allocator, &.{ 0x20, 0x05 }); // push sum
    // A[i,k] at ((i << 3) + k) << 3
    try body.appendSlice(allocator, &.{ 0x20, 0x02, 0xA7, 0x41, 0x03, 0x74, 0x20, 0x04, 0xA7, 0x6A, 0x41, 0x03, 0x74, 0x29, 0x03, 0x00 });
    // B[k,j] at 512 + (((k << 3) + j) << 3)
    try body.appendSlice(allocator, &.{ 0x20, 0x04, 0xA7, 0x41, 0x03, 0x74, 0x20, 0x03, 0xA7, 0x6A, 0x41, 0x03, 0x74, 0x29, 0x03 });
    try appendLebU32(&body, allocator, 512);
    // sum += a * b
    try body.appendSlice(allocator, &.{ 0x7E, 0x7C, 0x21, 0x05 });
    // k += 1; br_if k < 8
    try body.appendSlice(allocator, &.{ 0x20, 0x04, 0x42, 0x01, 0x7C, 0x22, 0x04, 0x42, 0x08, 0x53, 0x0D, 0x00, 0x0B });

    // C[i,j] = sum; checksum += sum
    try body.appendSlice(allocator, &.{ 0x20, 0x07, 0x20, 0x05, 0x37, 0x03 });
    try appendLebU32(&body, allocator, 1024);
    try body.appendSlice(allocator, &.{ 0x20, 0x06, 0x20, 0x05, 0x7C, 0x21, 0x06 });

    // j += 1; br_if j < 8
    try body.appendSlice(allocator, &.{ 0x20, 0x03, 0x42, 0x01, 0x7C, 0x22, 0x03, 0x42, 0x08, 0x53, 0x0D, 0x00, 0x0B });
    // i += 1; br_if i < 8
    try body.appendSlice(allocator, &.{ 0x20, 0x02, 0x42, 0x01, 0x7C, 0x22, 0x02, 0x42, 0x08, 0x53, 0x0D, 0x00, 0x0B });
    // r += 1; br_if r < reps
    try body.appendSlice(allocator, &.{ 0x20, 0x01, 0x42, 0x01, 0x7C, 0x22, 0x01, 0x20, 0x00, 0x53, 0x0D, 0x00, 0x0B });

    try body.appendSlice(allocator, &.{ 0x20, 0x06, 0x0B });

    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(allocator);
    try code_sec.append(allocator, 0x01);
    try appendLebU32(&code_sec, allocator, @intCast(body.items.len));
    try code_sec.appendSlice(allocator, body.items);
    try appendSection(&wasm, allocator, 10, code_sec.items);

    return wasm.toOwnedSlice(allocator);
}

fn expectedDenseMatmulChecksum(reps: i64) i64 {
    var a: [64]i64 = undefined;
    var b: [64]i64 = undefined;
    var c_mat: [64]i64 = @splat(0);
    for (0..64) |idx| {
        const k: i64 = @intCast(idx);
        a[idx] = k + 1;
        b[idx] = k * 3 + 2;
    }
    var checksum: i64 = 0;
    var r: i64 = 0;
    while (r < reps) : (r += 1) {
        for (0..8) |i| {
            for (0..8) |j| {
                var sum: i64 = c_mat[i * 8 + j];
                for (0..8) |k| {
                    sum +%= a[i * 8 + k] *% b[k * 8 + j];
                }
                c_mat[i * 8 + j] = sum;
                checksum +%= sum;
            }
        }
    }
    return checksum;
}

fn buildEmptyVmContext() zygos.aot.VmContext {
    return .{
        .memory_base = null,
        .memory_size = 0,
        .globals = null,
        .epoch_ptr = null,
        .epoch_deadline = std.math.maxInt(u64),
        .stack_depth = 0,
        .imported_funcs = null,
        .trap_oob_ptr = @ptrCast(&zygos.llvm_aot.host_trap_oob),
        .trap_epoch_ptr = @ptrCast(&zygos.llvm_aot.host_trap_epoch),
        .trap_stack_ptr = @ptrCast(&zygos.llvm_aot.host_trap_stack),
        .memory_grow_ptr = null,
    };
}

pub fn main() !void {
    const allocator = std.heap.page_allocator;

    std.debug.print("\n----------------------------------------------------------------------------------------------------\n", .{});
    std.debug.print("   ZYGOS LLVM TIER-3 AOT TARGET TUNING, PGO, LTO & EXECUTION BENCHMARK SUITE   \n", .{});
    std.debug.print("----------------------------------------------------------------------------------------------------\n\n", .{});

    var engine = zygos.aot.LlvmTier3Engine.init(allocator, .{
        .opt_level = 3,
        .march_native = true,
        .enable_lto = true,
        .enable_pgo = true,
    });
    defer engine.deinit();

    const target_info = try engine.configureTargetTriple();
    std.debug.print("  [Target Triple]   : {s}\n", .{target_info.triple});
    std.debug.print("  [Target CPU]      : {s}\n", .{target_info.cpu});
    std.debug.print("  [Target Features] : {s}\n", .{target_info.features});
    std.debug.print("  [LLVM Linked]     : {}\n\n", .{zygos.llvm_aot.has_llvm});

    var dec = zygos.Decoder.init(SUM_LOOP_WASM);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    const n_iters: i64 = 100_000;
    const expected_sum: i64 = @divExact(n_iters * (n_iters - 1), 2);
    const runs: usize = 5;

    // 1. Interpreter baseline
    var interp_ns: u64 = 0;
    {
        var store = vm.Store.init(allocator);
        defer store.deinit();
        var linker = vm.Linker.init(allocator);
        defer linker.deinit();
        var inst = try vm.instantiate(allocator, &store, &mod, &linker);
        defer inst.deinit();

        const t0 = zygos.telemetry.getNsTimestamp();
        for (0..runs) |_| {
            var res: [1]zygos.types.Value = undefined;
            _ = try inst.invokeFunctionIdx(0, &.{.{ .i64 = n_iters }}, &res);
            try std.testing.expectEqual(expected_sum, res[0].i64);
        }
        interp_ns = (zygos.telemetry.getNsTimestamp() -| t0) / runs;
    }
    std.debug.print("  [Tier 0 Interpreter] sum({d}) = {d} | Avg: {d:.3} ms\n", .{
        n_iters,
        expected_sum,
        @as(f64, @floatFromInt(interp_ns)) / 1_000_000.0,
    });

    // 2. Tier 1/2 Native JIT
    if (comptime zygos.has_native_jit) {
        var store = vm.Store.init(allocator);
        defer store.deinit();
        var dispatcher = try zygos.jit.compileModuleJit(allocator, &mod, false);
        defer if (dispatcher.decRef()) {
            dispatcher.deinit();
            allocator.destroy(dispatcher);
        };

        // Warmup
        _ = try dispatcher.invoke(&store, 0, &[_]i64{100});

        const t0 = zygos.telemetry.getNsTimestamp();
        for (0..runs) |_| {
            const jit_res = try dispatcher.invoke(&store, 0, &[_]i64{n_iters});
            try std.testing.expectEqual(expected_sum, jit_res);
        }
        const jit_ns = (zygos.telemetry.getNsTimestamp() -| t0) / runs;
        std.debug.print("  [Tier 1/2 JIT]       sum({d}) = {d} | Avg: {d:.3} ms\n", .{
            n_iters,
            expected_sum,
            @as(f64, @floatFromInt(jit_ns)) / 1_000_000.0,
        });
    } else {
        std.debug.print("  [Tier 1/2 JIT]       unavailable on this target\n", .{});
    }

    // 3. Record realistic PGO weights and run Tier 3 LLVM AOT + LTO when linked
    for (0..10000) |_| engine.pgo_stats.recordBranch(0, true);
    engine.pgo_stats.recordBranch(0, false);

    if (zygos.llvm_aot.has_llvm) {
        const lto_mods = [_]*const zygos.Module{&mod};
        try engine.optimizeComponentLto(&lto_mods);

        const seed: [32]u8 = @splat(0x42);
        const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
        var tmp_dir_buf: [512]u8 = undefined;
        const tmp_dir = zygos.llvm_aot.getOsTempDir(&tmp_dir_buf);
        var cache_buf: [1024]u8 = undefined;
        const cache_path = try std.fmt.bufPrint(&cache_buf, "{s}/zygos_bench_tier3.bin", .{tmp_dir});
        defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, cache_path) catch {};

        const triple_z = try allocator.dupeSentinel(u8, target_info.triple, 0);
        defer allocator.free(triple_z);
        const cpu_z = try allocator.dupeSentinel(u8, target_info.cpu, 0);
        defer allocator.free(cpu_z);
        const feat_z = try allocator.dupeSentinel(u8, target_info.features, 0);
        defer allocator.free(feat_z);

        var codegen = zygos.llvm_aot.LlvmCodegen.init(allocator);
        try codegen.compileModuleWithConfig(&mod, cache_path, kp.secret_key.toBytes(), .{
            .opt_level = 3,
            .target_triple = triple_z,
            .target_cpu = cpu_z,
            .target_features = feat_z,
            .enable_loop_vectorize = true,
            .enable_slp_vectorize = true,
            .enable_loop_unroll = true,
            .inliner_threshold = 275,
            .pgo_provider = engine.pgo_stats.asPgoProvider(),
        });

        var aot_inst = try codegen.loadModule(cache_path, kp.public_key.toBytes());
        defer aot_inst.deinit();

        var vmctx = buildEmptyVmContext();
        const t0 = zygos.telemetry.getNsTimestamp();
        for (0..runs) |_| {
            const aot_res = try aot_inst.invoke(0, &vmctx, &[_]i64{n_iters});
            try std.testing.expectEqual(expected_sum, aot_res);
        }
        const llvm_ns = (zygos.telemetry.getNsTimestamp() -| t0) / runs;
        std.debug.print("  [Tier 3 LLVM O3+PGO] sum({d}) = {d} | Avg: {d:.3} ms (LTO PASS)\n", .{
            n_iters,
            expected_sum,
            @as(f64, @floatFromInt(llvm_ns)) / 1_000_000.0,
        });

        const mat_wasm = try buildDenseMatmulWasm(allocator);
        defer allocator.free(mat_wasm);
        var dec_mat = zygos.Decoder.init(mat_wasm);
        var mod_mat = try dec_mat.decode(allocator);
        defer mod_mat.deinit();
        const mat_reps: i64 = 500;
        const expected_mat = expectedDenseMatmulChecksum(mat_reps);

        // Interp dense matmul
        var mat_interp_ns: u64 = 0;
        {
            var store = vm.Store.init(allocator);
            defer store.deinit();
            var linker = vm.Linker.init(allocator);
            defer linker.deinit();
            var inst = try vm.instantiate(allocator, &store, &mod_mat, &linker);
            defer inst.deinit();
            const t_m0 = zygos.telemetry.getNsTimestamp();
            var res: [1]zygos.types.Value = undefined;
            _ = try inst.invokeFunctionIdx(0, &.{.{ .i64 = mat_reps }}, &res);
            mat_interp_ns = zygos.telemetry.getNsTimestamp() -| t_m0;
            try std.testing.expectEqual(expected_mat, res[0].i64);
        }

        // JIT dense matmul
        var mat_jit_ns: u64 = 0;
        if (comptime zygos.has_native_jit) {
            var store_m = vm.Store.init(allocator);
            defer store_m.deinit();
            var linker_m = vm.Linker.init(allocator);
            defer linker_m.deinit();
            var inst_m = try vm.instantiate(allocator, &store_m, &mod_mat, &linker_m);
            defer inst_m.deinit();
            store_m.active_instance = inst_m;
            var disp_m = try zygos.jit.compileModuleJit(allocator, &mod_mat, false);
            defer if (disp_m.decRef()) {
                disp_m.deinit();
                allocator.destroy(disp_m);
            };
            const t_mj0 = zygos.telemetry.getNsTimestamp();
            const jit_mat_res = try disp_m.invoke(&store_m, 0, &.{mat_reps});
            mat_jit_ns = zygos.telemetry.getNsTimestamp() -| t_mj0;
            try std.testing.expectEqual(expected_mat, jit_mat_res);
        }

        var mat_cache_buf: [1024]u8 = undefined;
        const mat_cache_path = try std.fmt.bufPrint(&mat_cache_buf, "{s}/zygos_bench_mat_main.bin", .{tmp_dir});
        defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, mat_cache_path) catch {};
        try codegen.compileModuleWithConfig(&mod_mat, mat_cache_path, kp.secret_key.toBytes(), .{
            .opt_level = 3,
            .target_triple = triple_z,
            .target_cpu = cpu_z,
            .target_features = feat_z,
        });
        var mat_inst = try codegen.loadModule(mat_cache_path, kp.public_key.toBytes());
        defer mat_inst.deinit();
        const mat_mem = try allocator.alloc(u8, 65536);
        defer allocator.free(mat_mem);
        @memset(mat_mem, 0);
        var mat_ctx = buildEmptyVmContext();
        mat_ctx.memory_base = mat_mem.ptr;
        mat_ctx.memory_size = mat_mem.len;
        const t_mat0 = zygos.telemetry.getNsTimestamp();
        const mat_res = try mat_inst.invoke(0, &mat_ctx, &[_]i64{mat_reps});
        const mat_ns = zygos.telemetry.getNsTimestamp() -| t_mat0;
        try std.testing.expectEqual(expected_mat, mat_res);
        std.debug.print("  [Dense 8x8x8 MatMul x{d}] Interp: {d:.3} ms | JIT: {d:.3} ms | LLVM O3: {d:.3} ms (sum={d})\n", .{
            mat_reps,
            @as(f64, @floatFromInt(mat_interp_ns)) / 1_000_000.0,
            @as(f64, @floatFromInt(mat_jit_ns)) / 1_000_000.0,
            @as(f64, @floatFromInt(mat_ns)) / 1_000_000.0,
            mat_res,
        });
    } else {
        const lto_mods = [_]*const zygos.Module{&mod};
        try std.testing.expectError(error.LlvmBackendUnavailable, engine.optimizeComponentLto(&lto_mods));
        std.debug.print("  [Tier 3 LLVM O3+PGO] LlvmBackendUnavailable (built without -Dllvm=true)\n", .{});
    }
}

test "LLVM Tier-3 Engine Target, PGO Provider & Honest LTO Contract" {
    const allocator = std.testing.allocator;
    var engine = zygos.aot.LlvmTier3Engine.init(allocator, .{
        .opt_level = 3,
        .enable_lto = true,
        .enable_pgo = true,
    });
    defer engine.deinit();
    _ = try engine.configureTargetTriple();

    engine.pgo_stats.recordBranch(7, true);
    engine.pgo_stats.recordBranch(7, true);
    engine.pgo_stats.recordBranch(7, false);
    const provider = engine.pgo_stats.asPgoProvider();
    try std.testing.expect(provider.hasDataFn(provider.ctx, 7));
    const w = provider.getWeightsFn(provider.ctx, 7);
    try std.testing.expectEqual(@as(u32, 2), w.taken);
    try std.testing.expectEqual(@as(u32, 1), w.not_taken);

    const empty_mods = [_]*const zygos.Module{};
    try engine.optimizeComponentLto(&empty_mods);

    var dec = zygos.Decoder.init(SUM_LOOP_WASM);
    var mod = try dec.decode(allocator);
    defer mod.deinit();
    const mods = [_]*const zygos.Module{&mod};

    if (zygos.llvm_aot.has_llvm) {
        try engine.optimizeComponentLto(&mods);
    } else {
        try std.testing.expectError(error.LlvmBackendUnavailable, engine.optimizeComponentLto(&mods));
    }
}

test "LLVM Tier-3 Native v128 Vector Type, Conditional NaN/FMA & LTO Output" {
    const allocator = std.testing.allocator;

    // Test canonicalizeNanFma runtime helper (FMA val * 1.0 + 0.0 + exact IEEE-754 qNaN bits)
    const neg_nan: f64 = @bitCast(@as(u64, 0xFFF8_0000_0000_0123));
    const sig_nan: f64 = @bitCast(@as(u64, 0x7FF0_0000_0000_0001));
    const nan_res = zygos.aot.canonicalizeNanFma(neg_nan);
    const sig_res = zygos.aot.canonicalizeNanFma(sig_nan);
    try std.testing.expect(std.math.isNan(nan_res));
    try std.testing.expectEqual(@as(u64, 0x7FF8_0000_0000_0000), @as(u64, @bitCast(nan_res)));
    try std.testing.expectEqual(@as(u64, 0x7FF8_0000_0000_0000), @as(u64, @bitCast(sig_res)));
    try std.testing.expectEqual(@as(f64, 42.5), zygos.aot.canonicalizeNanFma(42.5));

    // WASM module with v128 parameter/result and SIMD ops (v128.const, i8x16.add, v128.xor)
    const simd_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7B, 0x01, 0x7B,
        0x03, 0x02, 0x01, 0x00, 0x0A, 0x1A, 0x01, 0x18,
        0x00, 0x20, 0x00, 0xFD, 0x0C, 0x01, 0x02, 0x03,
        0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B,
        0x0C, 0x0D, 0x0E, 0x0F, 0x10, 0xFD, 0x7E, 0x0B,
    };
    var dec_simd = zygos.Decoder.init(&simd_wasm);
    var mod_simd = try dec_simd.decode(allocator);
    defer mod_simd.deinit();

    var codegen = zygos.llvm_aot.LlvmCodegen.init(allocator);
    if (zygos.llvm_aot.has_llvm) {
        const ir_str = try codegen.emitModuleLlvmIr(&mod_simd, .{ .canonicalize_nan = true });
        defer allocator.free(ir_str);
        try std.testing.expect(std.mem.indexOf(u8, ir_str, "target datalayout = ") != null);
        try std.testing.expect(std.mem.indexOf(u8, ir_str, "<16 x i8>") != null);

        var engine = zygos.aot.LlvmTier3Engine.init(allocator, .{ .opt_level = 3, .enable_lto = true });
        defer engine.deinit();
        var tmp_dir_buf: [512]u8 = undefined;
        const tmp_dir = zygos.llvm_aot.getOsTempDir(&tmp_dir_buf);
        var lto_path_buf: [1024]u8 = undefined;
        const lto_path = try std.fmt.bufPrint(&lto_path_buf, "{s}/zygos_lto_test.obj", .{tmp_dir});
        defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, lto_path) catch {};
        const mods = [_]*const zygos.Module{&mod_simd};
        try engine.optimizeComponentLtoToFile(&mods, lto_path, null, false);
        const stat = try std.Io.Dir.cwd().statFile(std.Options.debug_io, lto_path, .{});
        try std.testing.expect(stat.size > 0);
    } else {
        try std.testing.expectError(error.LlvmBackendUnavailable, codegen.emitModuleLlvmIr(&mod_simd, .{}));
    }
}

test "LLVM Tier-3 vs JIT vs Interpreter Heavy Crypto Hash & Matrix Benchmark" {
    const allocator = std.testing.allocator;

    var dec_hash = zygos.Decoder.init(CRYPTO_HASH_WASM);
    var mod_hash = try dec_hash.decode(allocator);
    defer mod_hash.deinit();

    const mat_wasm = try buildDenseMatmulWasm(allocator);
    defer allocator.free(mat_wasm);
    var dec_mat = zygos.Decoder.init(mat_wasm);
    var mod_mat = try dec_mat.decode(allocator);
    defer mod_mat.deinit();

    const hash_iters: i64 = 50_000;
    const mat_iters: i64 = 200;

    // 1. Interpreter
    var expected_hash: i64 = 0;
    var expected_mat: i64 = 0;
    const t_interp0 = zygos.telemetry.getNsTimestamp();
    {
        var store = vm.Store.init(allocator);
        defer store.deinit();
        var linker = vm.Linker.init(allocator);
        defer linker.deinit();
        var inst = try vm.instantiate(allocator, &store, &mod_hash, &linker);
        defer inst.deinit();
        var res: [1]zygos.types.Value = undefined;
        _ = try inst.invokeFunctionIdx(0, &.{.{ .i64 = hash_iters }}, &res);
        expected_hash = res[0].i64;
    }
    {
        var store = vm.Store.init(allocator);
        defer store.deinit();
        var linker = vm.Linker.init(allocator);
        defer linker.deinit();
        var inst = try vm.instantiate(allocator, &store, &mod_mat, &linker);
        defer inst.deinit();
        var res: [1]zygos.types.Value = undefined;
        _ = try inst.invokeFunctionIdx(0, &.{.{ .i64 = mat_iters }}, &res);
        expected_mat = res[0].i64;
        try std.testing.expectEqual(expectedDenseMatmulChecksum(mat_iters), expected_mat);
    }
    const interp_ns = zygos.telemetry.getNsTimestamp() -| t_interp0;

    // 2. Native JIT
    var jit_ns: u64 = 0;
    if (comptime zygos.has_native_jit) {
        var store_h = vm.Store.init(allocator);
        defer store_h.deinit();
        var disp_h = try zygos.jit.compileModuleJit(allocator, &mod_hash, false);
        defer if (disp_h.decRef()) {
            disp_h.deinit();
            allocator.destroy(disp_h);
        };

        var store_m = vm.Store.init(allocator);
        defer store_m.deinit();
        var linker_m = vm.Linker.init(allocator);
        defer linker_m.deinit();
        var inst_m = try vm.instantiate(allocator, &store_m, &mod_mat, &linker_m);
        defer inst_m.deinit();
        store_m.active_instance = inst_m;
        var disp_m = try zygos.jit.compileModuleJit(allocator, &mod_mat, false);
        defer if (disp_m.decRef()) {
            disp_m.deinit();
            allocator.destroy(disp_m);
        };

        const t_jit0 = zygos.telemetry.getNsTimestamp();
        const got_h = try disp_h.invoke(&store_h, 0, &.{hash_iters});
        const got_m = try disp_m.invoke(&store_m, 0, &.{mat_iters});
        jit_ns = zygos.telemetry.getNsTimestamp() -| t_jit0;
        try std.testing.expectEqual(expected_hash, got_h);
        try std.testing.expectEqual(expected_mat, got_m);
    }

    // 3. Tier 3 LLVM AOT (under -Dllvm=true)
    if (zygos.llvm_aot.has_llvm) {
        const seed: [32]u8 = @splat(0x55);
        const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
        var tmp_dir_buf: [512]u8 = undefined;
        const tmp_dir = zygos.llvm_aot.getOsTempDir(&tmp_dir_buf);
        var hash_bin_buf: [1024]u8 = undefined;
        const hash_bin = try std.fmt.bufPrint(&hash_bin_buf, "{s}/zygos_bench_hash.bin", .{tmp_dir});
        defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, hash_bin) catch {};
        var mat_bin_buf: [1024]u8 = undefined;
        const mat_bin = try std.fmt.bufPrint(&mat_bin_buf, "{s}/zygos_bench_mat.bin", .{tmp_dir});
        defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, mat_bin) catch {};

        var codegen = zygos.llvm_aot.LlvmCodegen.init(allocator);
        try codegen.compileModuleWithConfig(&mod_hash, hash_bin, kp.secret_key.toBytes(), .{ .opt_level = 3 });
        try codegen.compileModuleWithConfig(&mod_mat, mat_bin, kp.secret_key.toBytes(), .{ .opt_level = 3, .canonicalize_nan = false });

        var inst_h = try codegen.loadModule(hash_bin, kp.public_key.toBytes());
        defer inst_h.deinit();
        var inst_m = try codegen.loadModule(mat_bin, kp.public_key.toBytes());
        defer inst_m.deinit();

        const mem_buf = try allocator.alloc(u8, 65536);
        defer allocator.free(mem_buf);
        @memset(mem_buf, 0);

        var vmctx_h = buildEmptyVmContext();
        var vmctx_m = buildEmptyVmContext();
        vmctx_m.memory_base = mem_buf.ptr;
        vmctx_m.memory_size = mem_buf.len;

        const t_llvm0 = zygos.telemetry.getNsTimestamp();
        const got_h = try inst_h.invoke(0, &vmctx_h, &.{hash_iters});
        const got_m = try inst_m.invoke(0, &vmctx_m, &.{mat_iters});
        const llvm_ns = zygos.telemetry.getNsTimestamp() -| t_llvm0;
        try std.testing.expectEqual(expected_hash, got_h);
        try std.testing.expectEqual(expected_mat, got_m);
        std.debug.print("  [Heavy Crypto+Matrix Bench] Interp: {d} ns | JIT: {d} ns | LLVM-AOT O3: {d} ns\n", .{
            interp_ns,
            jit_ns,
            llvm_ns,
        });
    }
}

test "LLVM Tier-3 Imported Calls, PGO !prof Metadata, FenceElision & Cross-Module Shared LTO" {
    const allocator = std.testing.allocator;

    // Module importing env.add10: (i64) -> i64 and returning add10(x) * 2
    const importer_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7E, 0x01, 0x7E,
        0x02, 0x0D, 0x01, 0x03, 'e',  'n',  'v',  0x05,
        'a',  'd',  'd',  '1',  '0',  0x00, 0x00, 0x03,
        0x02, 0x01, 0x00, 0x07, 0x06, 0x01, 0x02, 'g',
        'o',  0x00, 0x01, 0x0A, 0x0B, 0x01, 0x09, 0x00,
        0x20, 0x00, 0x10, 0x00, 0x42, 0x02, 0x7E, 0x0B,
    };
    // Producer exporting add10: (i64) -> i64 = x + 10
    const producer_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7E, 0x01, 0x7E,
        0x03, 0x02, 0x01, 0x00, 0x07, 0x09, 0x01, 0x05,
        'a',  'd',  'd',  '1',  '0',  0x00, 0x00, 0x0A,
        0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x42, 0x0A,
        0x7C, 0x0B,
    };
    // Consecutive atomic.fence test module (FE 03 00 FE 03 00 -> 1 fence after elision)
    const fence_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7E, 0x01, 0x7E,
        0x03, 0x02, 0x01, 0x00, 0x0A, 0x0C, 0x01, 0x0A,
        0x00, 0xFE, 0x03, 0x00, 0xFE, 0x03, 0x00, 0x20,
        0x00, 0x0B,
    };

    var dec_imp = zygos.Decoder.init(&importer_wasm);
    var mod_imp = try dec_imp.decode(allocator);
    defer mod_imp.deinit();

    var dec_prod = zygos.Decoder.init(&producer_wasm);
    var mod_prod = try dec_prod.decode(allocator);
    defer mod_prod.deinit();

    var dec_fence = zygos.Decoder.init(&fence_wasm);
    var mod_fence = try dec_fence.decode(allocator);
    defer mod_fence.deinit();

    var dec_loop = zygos.Decoder.init(SUM_LOOP_WASM);
    var mod_loop = try dec_loop.decode(allocator);
    defer mod_loop.deinit();

    var engine = zygos.aot.LlvmTier3Engine.init(allocator, .{ .opt_level = 3, .enable_lto = true, .enable_pgo = true });
    defer engine.deinit();
    engine.pgo_stats.recordBranch(0, true);
    engine.pgo_stats.recordBranch(0, true);
    engine.pgo_stats.recordBranch(1, false);

    var codegen = zygos.llvm_aot.LlvmCodegen.init(allocator);
    if (!zygos.llvm_aot.has_llvm) {
        try std.testing.expectError(error.LlvmBackendUnavailable, codegen.emitModuleLlvmIr(&mod_imp, .{}));
        return;
    }

    // 1. PGO !prof branch_weights metadata in LLVM IR
    const pgo_ir = try codegen.emitModuleLlvmIr(&mod_loop, .{ .pgo_provider = engine.pgo_stats.asPgoProvider() });
    defer allocator.free(pgo_ir);
    try std.testing.expect(std.mem.indexOf(u8, pgo_ir, "!prof") != null);
    try std.testing.expect(std.mem.indexOf(u8, pgo_ir, "branch_weights") != null);

    // 2. FenceElision reduces consecutive fences in LLVM IR to at most 1 fence instruction
    const fence_ir = try codegen.emitModuleLlvmIr(&mod_fence, .{});
    defer allocator.free(fence_ir);
    var fence_cnt: usize = 0;
    var search_off: usize = 0;
    while (std.mem.indexOfPos(u8, fence_ir, search_off, "fence seq_cst")) |pos| {
        fence_cnt += 1;
        search_off = pos + 1;
    }
    try std.testing.expectEqual(@as(usize, 1), fence_cnt);

    // 3. Imported function call via VmContext.imported_funcs native execution
    const seed: [32]u8 = @splat(0x77);
    const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
    var tmp_dir_buf: [512]u8 = undefined;
    const tmp_dir = zygos.llvm_aot.getOsTempDir(&tmp_dir_buf);
    var imp_bin_buf: [1024]u8 = undefined;
    const imp_bin = try std.fmt.bufPrint(&imp_bin_buf, "{s}/zygos_imp_test.bin", .{tmp_dir});
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, imp_bin) catch {};
    try codegen.compileModuleWithConfig(&mod_imp, imp_bin, kp.secret_key.toBytes(), .{ .opt_level = 3 });
    var imp_inst = try codegen.loadModule(imp_bin, kp.public_key.toBytes());
    defer imp_inst.deinit();

    const HostImport = struct {
        fn add10(vmctx: *zygos.aot.VmContext, x: i64) callconv(.c) i64 {
            _ = vmctx;
            return x + 10;
        }
    };
    var import_ptrs = [_]*const anyopaque{@ptrCast(&HostImport.add10)};
    var vmctx = buildEmptyVmContext();
    vmctx.imported_funcs = &import_ptrs;
    const imp_res = try imp_inst.invoke(0, &vmctx, &.{11});
    try std.testing.expectEqual(@as(i64, 42), imp_res);

    // 4. Cross-module LTO + shared library (.so/.dll) linking
    var lto_shared_buf: [1024]u8 = undefined;
    const lto_shared_path = try std.fmt.bufPrint(&lto_shared_buf, "{s}/zygos_cross_lto.shared", .{tmp_dir});
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, lto_shared_path) catch {};
    const lto_mods = [_]*const zygos.Module{ &mod_imp, &mod_prod };
    try engine.optimizeComponentLtoToFile(&lto_mods, lto_shared_path, null, true);
    const lto_stat = try std.Io.Dir.cwd().statFile(std.Options.debug_io, lto_shared_path, .{});
    try std.testing.expect(lto_stat.size > 0);
}
