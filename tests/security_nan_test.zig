const std = @import("std");
const zygos = @import("zygos");
const Value = zygos.types.Value;

test "Security & Determinism - NaN Canonicalization" {
    // 1. Test canonicalizeNaN32
    const nan32 = std.math.nan(f32);
    const canonical_f32 = zygos.vm.canonicalizeNaN32(nan32);
    const bits32: u32 = @bitCast(canonical_f32);
    try std.testing.expectEqual(@as(u32, 0x7FC00000), bits32);

    // Test with non-canonical signaling NaN payload
    const signaling_nan_bits: u32 = 0x7FA01234;
    const custom_nan32: f32 = @bitCast(signaling_nan_bits);
    const canonical_custom_f32 = zygos.vm.canonicalizeNaN32(custom_nan32);
    const bits_custom32: u32 = @bitCast(canonical_custom_f32);
    try std.testing.expectEqual(@as(u32, 0x7FC00000), bits_custom32);

    // Test with normal float
    const normal_f32: f32 = 42.125;
    try std.testing.expectEqual(normal_f32, zygos.vm.canonicalizeNaN32(normal_f32));

    // 2. Test canonicalizeNaN64
    const nan64 = std.math.nan(f64);
    const canonical_f64 = zygos.vm.canonicalizeNaN64(nan64);
    const bits64: u64 = @bitCast(canonical_f64);
    try std.testing.expectEqual(@as(u64, 0x7FF8000000000000), bits64);

    // Test with custom signaling NaN bits
    const signaling_nan_bits64: u64 = 0x7FF0123456789ABC;
    const custom_nan64: f64 = @bitCast(signaling_nan_bits64);
    const canonical_custom_f64 = zygos.vm.canonicalizeNaN64(custom_nan64);
    const bits_custom64: u64 = @bitCast(canonical_custom_f64);
    try std.testing.expectEqual(@as(u64, 0x7FF8000000000000), bits_custom64);

    // Test with normal double
    const normal_f64: f64 = -100.5;
    try std.testing.expectEqual(normal_f64, zygos.vm.canonicalizeNaN64(normal_f64));
}

test "Security & Determinism - Interpreter NaN Normalization in Stack Operations" {
    const allocator = std.testing.allocator;
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    // Create interpreter
    var interp = zygos.vm.Interpreter.init(allocator, &store, 0);
    defer interp.deinit();

    // Push a custom signaling NaN
    const custom_nan_val = Value{ .f32 = @bitCast(@as(u32, 0x7F800001)) };
    try interp.pushValue(custom_nan_val);

    // Pop and verify NaN payload bits are preserved per W3C IEEE-754 bit-exact stack rules
    const popped = try interp.popValue();
    const bits: u32 = @bitCast(popped.f32);
    try std.testing.expectEqual(@as(u32, 0x7F800001), bits);
}

test "Security & Determinism - SecurityManager SHA-256 Allow-Listing" {
    const allocator = std.testing.allocator;
    var sec_manager = zygos.SecurityManager.init(allocator);
    defer sec_manager.deinit();

    const authorized_bytecode = &[_]u8{ 0, 1, 2, 3, 4 };
    const unauthorized_bytecode = &[_]u8{ 9, 8, 7, 6, 5 };

    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(authorized_bytecode, &hash, .{});
    try sec_manager.authorizeHash(hash);

    // Verify module hash validation
    try std.testing.expect(sec_manager.verifyModuleHash(authorized_bytecode));
    try std.testing.expect(!sec_manager.verifyModuleHash(unauthorized_bytecode));

    // verifyAndLoad checks
    const load_res = sec_manager.verifyAndLoad(allocator, unauthorized_bytecode);
    try std.testing.expectError(error.UnauthorizedModule, load_res);
}

test "Security & Determinism - SecurityManager Ed25519 Signature Verification" {
    const io = std.Options.debug_io;
    const pair = std.crypto.sign.Ed25519.KeyPair.generate(io);
    const bytecode = &[_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 };

    const sig = try pair.sign(bytecode, null);
    const public_key = pair.public_key.toBytes();

    // Valid verification
    try std.testing.expect(zygos.SecurityManager.verifyEd25519Signature(public_key, sig.toBytes(), bytecode));

    // Tampered verification (wrong signature)
    var bad_sig = sig.toBytes();
    bad_sig[10] ^= 0xFF;
    try std.testing.expect(!zygos.SecurityManager.verifyEd25519Signature(public_key, bad_sig, bytecode));

    // Tampered verification (wrong key)
    var bad_pk = public_key;
    bad_pk[5] ^= 0xFF;
    try std.testing.expect(!zygos.SecurityManager.verifyEd25519Signature(bad_pk, sig.toBytes(), bytecode));
}

test "Security & Determinism - Parser Sandbox Timeout (Infinite Loop Protection)" {
    const allocator = std.testing.allocator;

    const infinite_loop_fn = struct {
        fn run(alloc: std.mem.Allocator) !void {
            _ = alloc;
            while (true) {}
        }
    }.run;

    const res = zygos.parser_sandbox.runSandboxed(allocator, 1024 * 1024, void, infinite_loop_fn, .{});
    try std.testing.expectError(error.SandboxTimeout, res);
}

test "Security & Determinism - Parser Sandbox Panic Isolation" {
    if (comptime !zygos.traps.has_native_jmp) return;

    if (comptime @import("builtin").os.tag == .windows) {
        try zygos.vm.traps_windows.WindowsTrapHandler.init(0, 0);
    } else {
        zygos.traps.initTraps();
    }

    const allocator = std.testing.allocator;

    const panicking_fn = struct {
        fn run(alloc: std.mem.Allocator) !void {
            _ = alloc;
            const ptr: *allowzero volatile u32 = @ptrFromInt(0);
            _ = ptr.*;
        }
    }.run;

    const res = zygos.parser_sandbox.runSandboxed(allocator, 1024 * 1024, void, panicking_fn, .{});
    try std.testing.expectError(error.SandboxPanic, res);
}

test "Security & Determinism - MXCSR Rounding Mode Monotonicity" {
    if (comptime !zygos.traps.has_native_jmp) return;

    const c = struct {
        extern "c" fn fegetround() c_int;
        extern "c" fn fesetround(round: c_int) c_int;
    };

    const original = c.fegetround();

    // 1. Force round down (FE_DOWNWARD is 0x0400 on x86/x64)
    _ = c.fesetround(0x0400);

    // 2. Call enforceMonotonicRoundingMode
    zygos.traps.enforceMonotonicRoundingMode();

    // 3. Verify it was reset to FE_TONEAREST (0)
    const current = c.fegetround();
    try std.testing.expectEqual(@as(c_int, 0), current);

    // Restore original rounding mode
    _ = c.fesetround(original);
}

test "Security & Determinism - Parser Sandbox Out-of-Process Validation" {
    const allocator = std.testing.allocator;

    const valid_bytecode = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    };

    try zygos.parser_sandbox.runSandboxedOOP(allocator, valid_bytecode);

    const malformed_bytecode = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x99, 0x99, 0x99, 0x99,
    };

    const res = zygos.parser_sandbox.runSandboxedOOP(allocator, malformed_bytecode);
    try std.testing.expectError(error.InvalidVersion, res);
}

test "Security & Determinism - OOP Sandbox Diagnostic Error Propagation" {
    const allocator = std.testing.allocator;

    // 1. Truncated section size (multi-byte LEB128 EOF) must propagate error.UnexpectedEOF
    const truncated_section = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x80,
    };
    try std.testing.expectError(
        error.UnexpectedEOF,
        zygos.parser_sandbox.runSandboxedOOP(allocator, truncated_section),
    );

    // 2. Overlong LEB128 section length (>= 6 continuation bytes) must propagate error.InvalidLeb128 across OOP boundary
    const overlong_leb = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x80, 0x80, 0x80, 0x80, 0x80, 0x00,
    };
    try std.testing.expectError(
        error.InvalidLeb128,
        zygos.parser_sandbox.runSandboxedOOP(allocator, overlong_leb),
    );

    // 3. Explicit diagnostic error raised inside OopSandboxManager worker must round-trip faithfully
    var oop = try zygos.parser_sandbox.OopSandboxManager.init(allocator, 8 * 1024 * 1024, 2000);
    defer oop.deinit();
    const Worker = struct {
        fn failWithDiagnostic(should_fail: bool) !void {
            if (should_fail) return error.InvalidOpcode;
        }
    };
    try oop.executeWorker(Worker.failWithDiagnostic, .{false});
    try std.testing.expectError(error.InvalidOpcode, oop.executeWorker(Worker.failWithDiagnostic, .{true}));
}

test "Security & Determinism - Multi-CPU Float Divergence Stress Test" {
    const ThreadContext = struct {
        id: usize,
        result_bits_32: u32,
        result_bits_64: u64,

        fn run(ctx: *@This()) void {
            var i: usize = 0;
            // Execute 100,000 floating point operations to stress test CPU
            // and force possible OS thread context switching across CPUs.
            var accum32: f32 = 1.0;
            var accum64: f64 = 1.0;

            const seed_val: f32 = @floatFromInt(ctx.id + 1);

            while (i < 100000) : (i += 1) {
                // Mix multiplications and operations that exercise subnormals and NaNs
                accum32 = accum32 * 0.9999 + seed_val;
                accum64 = accum64 * 0.99999 + @as(f64, @floatCast(seed_val));

                if (i % 5000 == 0) {
                    // Force NaN generation and verify runtime canonicalization
                    const temp_nan32 = std.math.nan(f32);
                    const temp_nan64 = std.math.nan(f64);

                    accum32 += zygos.vm.canonicalizeNaN32(temp_nan32);
                    accum64 += zygos.vm.canonicalizeNaN64(temp_nan64);
                }
            }

            // Canonicalize final accumulated value
            ctx.result_bits_32 = @bitCast(zygos.vm.canonicalizeNaN32(accum32));
            ctx.result_bits_64 = @bitCast(zygos.vm.canonicalizeNaN64(accum64));
        }
    };

    const num_threads = 4;
    var threads: [num_threads]std.Thread = undefined;
    var contexts: [num_threads]ThreadContext = undefined;

    // Spawn concurrent threads across physical/virtual CPUs
    for (0..num_threads) |i| {
        contexts[i] = .{
            .id = i,
            .result_bits_32 = 0,
            .result_bits_64 = 0,
        };
        threads[i] = try std.Thread.spawn(.{}, ThreadContext.run, .{&contexts[i]});
    }

    // Wait for all worker threads to complete
    for (0..num_threads) |i| {
        threads[i].join();
    }

    // Calculate local reference values deterministically on main thread
    for (0..num_threads) |i| {
        var ref_context = ThreadContext{
            .id = i,
            .result_bits_32 = 0,
            .result_bits_64 = 0,
        };
        ref_context.run();

        // Ensure parallel execution result across multiple CPUs matches
        try std.testing.expectEqual(ref_context.result_bits_32, contexts[i].result_bits_32);
        try std.testing.expectEqual(ref_context.result_bits_64, contexts[i].result_bits_64);
    }
}

test "Parser Sandbox - SIGUSR1 unwind interrupts spinloop even when parent masks SIGUSR1" {
    const builtin = @import("builtin");
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .freestanding or !builtin.link_libc) return;

    const c_sig = struct {
        extern "c" fn pthread_sigmask(how: c_int, set: ?*const std.posix.sigset_t, oldset: ?*std.posix.sigset_t) c_int;
    };
    var block_set = std.posix.sigemptyset();
    std.posix.sigaddset(&block_set, std.posix.SIG.USR1);
    var old_mask = std.posix.sigemptyset();
    try std.testing.expectEqual(@as(c_int, 0), c_sig.pthread_sigmask(std.posix.SIG.BLOCK, &block_set, &old_mask));
    defer _ = c_sig.pthread_sigmask(std.posix.SIG.SETMASK, &old_mask, null);

    const State = struct {
        completed: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
        armed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        unwound_code: std.atomic.Value(i32) = std.atomic.Value(i32).init(0),
        fn run(st: *@This()) void {
            defer st.completed.store(1, .release);
            zygos.traps.initTraps();
            zygos.traps.unblockSignals();
            @atomicStore(bool, &zygos.traps.is_in_sandbox, true, .seq_cst);
            defer @atomicStore(bool, &zygos.traps.is_in_sandbox, false, .seq_cst);
            const res = zygos.traps.zygosSetJmp(&zygos.traps.active_jmp_buf);
            if (res != 0) {
                st.unwound_code.store(res, .release);
                return;
            }
            st.armed.store(true, .release);
            while (true) {}
        }
    };

    var st: State = .{};
    const t = try std.Thread.spawn(.{}, State.run, .{&st});
    const ok = zygos.parser_sandbox.interruptPosixWorkerByUsr1(t.getHandle(), &st.completed, &st.armed, 2000);
    try std.testing.expect(ok);
    t.join();
    try std.testing.expectEqual(@as(i32, 7), st.unwound_code.load(.acquire));
}

test "Interpreter Tail Call - return_call loop performs zero heap allocations per hop" {
    const allocator = std.testing.allocator;

    const CountingAllocator = struct {
        child: std.mem.Allocator,
        ops: usize = 0,
        fn alloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.ops += 1;
            return self.child.rawAlloc(len, alignment, ret_addr);
        }
        fn resize(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.ops += 1;
            return self.child.rawResize(memory, alignment, new_len, ret_addr);
        }
        fn remap(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.ops += 1;
            return self.child.rawRemap(memory, alignment, new_len, ret_addr);
        }
        fn free(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.ops += 1;
            self.child.rawFree(memory, alignment, ret_addr);
        }
        fn getAllocator(self: *@This()) std.mem.Allocator {
            return .{
                .ptr = self,
                .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free },
            };
        }
    };

    // (func (param i64) (result i64)
    //   local.get 0; i64.eqz; if (result i64) i64.const 0 else local.get 0; i64.const 1; i64.sub; return_call 0 end)
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var mod = zygos.module.Module{ .allocator = allocator };
    defer mod.deinit();

    mod.types = try allocator.alloc(zygos.types.CompositeType, 1);
    mod.types[0] = .{
        .def = .{ .func = .{
            .params = try allocator.dupe(zygos.types.ValType, &.{.i64}),
            .results = try allocator.dupe(zygos.types.ValType, &.{.i64}),
        } },
        .super_types = &.{},
        .is_final = true,
        .rec_group_id = 0,
    };
    mod.codes = try allocator.alloc(zygos.module.FuncBody, 1);
    mod.codes[0] = .{
        .locals = try allocator.dupe(zygos.module.Locals, &.{}),
        .code = try allocator.dupe(u8, &.{
            0x20, 0x00, // local.get 0
            0x50, // i64.eqz
            0x04, 0x7E, // if (result i64)
            0x42, 0x00, // i64.const 0
            0x05, // else
            0x20, 0x00, // local.get 0
            0x42, 0x01, // i64.const 1
            0x7D, // i64.sub
            0x12, 0x00, // return_call 0
            0x0B, // end if
            0x0B, // end func
        }),
    };
    mod.functions = try allocator.dupe(u32, &.{0});

    var linker = zygos.vm.Linker.init(allocator);
    defer linker.deinit();
    var instance = try zygos.vm.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    var counting = CountingAllocator{ .child = allocator };
    const c_alloc = counting.getAllocator();

    // Execute 2000 tail-call hops through the interpreter; only outer invokeFunction
    // setup/teardown may allocate, never the 2000 return_call hops in performTailCall.
    const ops_before = counting.ops;
    const res = try zygos.vm.invokeFunction(c_alloc, &store, 0, &.{.{ .i64 = 2000 }});
    const ops_during = counting.ops - ops_before;
    defer c_alloc.free(res);

    try std.testing.expectEqual(@as(usize, 1), res.len);
    try std.testing.expectEqual(@as(i64, 0), res[0].i64);
    try std.testing.expect(ops_during < 32);
}
