const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const module = zygos.module;
const bounds_check = vm.bounds_check;

// Historical CVE Vulnerability Immunity Suite (CVE Exploit Replays)
// Replicates historical exploit vectors to ensure complete sandbox isolation.

test "CVE-Replay: Out-of-bounds memory load trap isolation" {
    const allocator = std.testing.allocator;

    bounds_check.forceModeForTest(.software_explicit);

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var memories = [_]module.MemoryType{
        .{ .limits = .{ .min = 1, .max = 1 } },
    };

    // Instruction: i32.load at offset 70000 (past 1 page of 65536 bytes)
    const bytecode = [_]u8{
        0x41, 0x00, // i32.const 0
        0x28, 0x02, 0xE0, 0xA2, 0x04, // i32.load offset=70000
        0x0B, // end
    };

    var codes = [_]module.FuncBody{moduleBody(&bytecode)};
    var functions = [_]u32{0};
    const func_type = types.FuncType{ .params = &.{}, .results = &[_]types.ValType{.i32} };
    var types_arr = [_]types.CompositeType{
        .{ .def = .{ .func = func_type }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };

    var mod = module.Module{
        .allocator = allocator,
        .types = &types_arr,
        .memories = &memories,
        .functions = &functions,
        .codes = &codes,
    };

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    const inst = try vm.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    var interp = vm.Interpreter.init(allocator, &store, inst.func_addrs[0]);
    defer interp.deinit();

    var empty_locals = [_]types.Value{};
    try interp.frame_stack.frames.append(allocator, .{
        .module_instance = inst,
        .locals = &empty_locals,
        .pc = 0,
    });

    var jump_table = std.AutoHashMap(usize, usize).init(allocator);
    defer jump_table.deinit();

    const res = interp.run(&bytecode, jump_table, 0);
    try std.testing.expectError(error.MemoryOutOfBounds, res);
}

test "CVE-Replay: Unreachable opcode trapped clean" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var mod = module.Module{
        .allocator = allocator,
    };

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    const inst = try vm.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const bytecode = [_]u8{ 0x00, 0x0B }; // unreachable, end

    var interp = vm.Interpreter.init(allocator, &store, 0);
    defer interp.deinit();

    var empty_locals = [_]types.Value{};
    try interp.frame_stack.frames.append(allocator, .{
        .module_instance = inst,
        .locals = &empty_locals,
        .pc = 0,
    });

    var jump_table = std.AutoHashMap(usize, usize).init(allocator);
    defer jump_table.deinit();

    const res = interp.run(&bytecode, jump_table, 0);
    try std.testing.expectError(error.UnreachableInstruction, res);
}

fn moduleBody(code_bytes: []const u8) module.FuncBody {
    return .{
        .locals = &.{},
        .code = code_bytes,
    };
}

test "CVE-Replay: Zero-Cost Hardware Sandbox memory isolation (Intel MPK/PKU)" {
    const allocator = std.testing.allocator;

    var sandbox = vm.hardware_sandbox.HardwareSandbox.init(allocator);
    sandbox.pkey = 1;

    if (vm.hardware_sandbox.HardwareSandbox.detectMpkSupport()) {
        sandbox.setAccess(false);
        const pkru_val = vm.hardware_sandbox.HardwareSandbox.readPkru();
        try std.testing.expect((pkru_val & 0b1100) == 0b1100);

        sandbox.setAccess(true);
        const pkru_val_allowed = vm.hardware_sandbox.HardwareSandbox.readPkru();
        try std.testing.expect((pkru_val_allowed & 0b1100) == 0b0000);

        vm.hardware_sandbox.HardwareSandbox.restoreDefaultAccess();
        const pkru_default = vm.hardware_sandbox.HardwareSandbox.readPkru();
        try std.testing.expectEqual(@as(u32, 0), pkru_default);
    } else {
        // Without hardware PKU/OSPKE, MPK register operations stay safely gated off
        try std.testing.expectEqual(@as(u32, 0), vm.hardware_sandbox.HardwareSandbox.readPkru());
        sandbox.setAccess(false);
        try std.testing.expectEqual(@as(u32, 0), vm.hardware_sandbox.HardwareSandbox.readPkru());
    }

    // Out-of-bounds pkey >= 16 must be rejected without shift overflow
    sandbox.pkey = 16;
    sandbox.setAccess(false);
    vm.hardware_sandbox.HardwareSandbox.restoreDefaultAccess();
}

test "CVE-Replay: Zero-Cost Cached CPUID MPK Support Verification" {
    const mpk1 = vm.hardware_sandbox.HardwareSandbox.detectMpkSupport();
    const mpk2 = vm.hardware_sandbox.HardwareSandbox.detectMpkSupport();
    try std.testing.expectEqual(mpk1, mpk2);
}

test "CVE-Replay: Signed division by zero and INT32_MIN / -1 overflow trap cleanly" {
    const allocator = std.testing.allocator;

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var mod = module.Module{ .allocator = allocator };
    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    const inst = try vm.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    var empty_locals = [_]types.Value{};
    var jump_table = std.AutoHashMap(usize, usize).init(allocator);
    defer jump_table.deinit();

    // i32.const 42; i32.const 0; i32.div_s; end
    const div_zero_code = [_]u8{ 0x41, 0x2A, 0x41, 0x00, 0x6D, 0x0B };
    {
        var interp = vm.Interpreter.init(allocator, &store, 0);
        defer interp.deinit();
        try interp.frame_stack.frames.append(allocator, .{
            .module_instance = inst,
            .locals = &empty_locals,
            .pc = 0,
        });
        try std.testing.expectError(error.DivisionByZero, interp.run(&div_zero_code, jump_table, 0));
    }

    // i32.const -2147483648 (SLEB128: 0x80 0x80 0x80 0x80 0x78); i32.const -1 (0x7F); i32.div_s; end
    const div_overflow_code = [_]u8{ 0x41, 0x80, 0x80, 0x80, 0x80, 0x78, 0x41, 0x7F, 0x6D, 0x0B };
    {
        var interp = vm.Interpreter.init(allocator, &store, 0);
        defer interp.deinit();
        try interp.frame_stack.frames.append(allocator, .{
            .module_instance = inst,
            .locals = &empty_locals,
            .pc = 0,
        });
        try std.testing.expectError(error.IntegerOverflow, interp.run(&div_overflow_code, jump_table, 0));
    }
}

test "CVE-Replay: Static BinarySecurityAnalyzer rejects prohibited imports and recursion cycles" {
    const allocator = std.testing.allocator;
    var analyzer = zygos.security.BinarySecurityAnalyzer.init(allocator, .{
        .allow_network = false,
        .allow_file_write = false,
        .max_allowed_recursion_depth = 64,
    });

    var bad_imp = [_]module.Import{.{
        .module = "env",
        .name = "popen",
        .desc = .{ .func = 0 },
    }};
    var bad_mod = module.Module{ .allocator = allocator, .imports = &bad_imp };
    try std.testing.expectError(error.ProhibitedWasiImport, analyzer.analyzeModule(&bad_mod));

    const code0 = [_]u8{ 0x10, 0x00, 0x0B }; // self-recursive call 0
    var funcs = [_]u32{0};
    var bodies = [_]module.FuncBody{.{ .locals = &.{}, .code = &code0 }};
    var cyc_mod = module.Module{
        .allocator = allocator,
        .imports = &.{},
        .functions = &funcs,
        .codes = &bodies,
    };
    const report = try analyzer.analyzeModule(&cyc_mod);
    try std.testing.expect(!report.is_safe);
    try std.testing.expect(report.has_recursion_cycle);
}

test "CVE-Replay: X509 RFC 6125 SAN-over-CN isolation and wildcard abuse rejection" {
    var cert = zygos.x509.X509Certificate{
        .raw_der = "",
        .tbs_raw = "",
        .subject_common_name = "victim.internal",
        .has_san_extension = true,
        .san_dns_name = "safe.example.com",
    };
    try std.testing.expect(zygos.x509.X509ChainValidator.matchesHostname(&cert, "safe.example.com"));
    // When SAN is present, CN fallback must be strictly forbidden
    try std.testing.expect(!zygos.x509.X509ChainValidator.matchesHostname(&cert, "victim.internal"));

    // Multi-label / partial wildcard abuse must be rejected
    cert.san_dns_name = "*.*.example.com";
    try std.testing.expect(!zygos.x509.X509ChainValidator.matchesHostname(&cert, "a.b.example.com"));
    cert.san_dns_name = "*.com";
    try std.testing.expect(!zygos.x509.X509ChainValidator.matchesHostname(&cert, "evil.com"));
}

test "CVE-Replay: Constant-time division-by-zero and zero-leak equality barriers" {
    const div_zero = zygos.constant_time.ctDivModU64(0xDEAD_BEEF, 0);
    try std.testing.expectEqual(@as(u64, 0), div_zero.q);
    try std.testing.expectEqual(@as(u64, 0), div_zero.r);

    const a = "secret-key-material-001";
    const b = "secret-key-material-002";
    try std.testing.expect(zygos.constant_time.ctMemEql(a, a));
    try std.testing.expect(!zygos.constant_time.ctMemEql(a, b));
}

test "CVE-Replay: Multi-instance concurrent memory isolation stress test" {
    const allocator = std.testing.allocator;
    bounds_check.forceModeForTest(.software_explicit);

    const num_threads = 4;
    const StressWorker = struct {
        tid: u32,
        allocator: std.mem.Allocator,
        failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        oob_trapped: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

        fn run(self: *@This()) void {
            self.runInner() catch {
                self.failed.store(true, .release);
            };
        }

        fn runInner(self: *@This()) !void {
            var store = vm.Store.init(self.allocator);
            defer store.deinit();

            var memories = [_]module.MemoryType{
                .{ .limits = .{ .min = 1, .max = 1 } },
            };

            // func 0: (i32, i32) -> () : local.get 0; local.get 1; i32.store 0; end
            const store_code = [_]u8{ 0x20, 0x00, 0x20, 0x01, 0x36, 0x02, 0x00, 0x0B };
            // func 1: (i32) -> (i32) : local.get 0; i32.load 0; end
            const load_code = [_]u8{ 0x20, 0x00, 0x28, 0x02, 0x00, 0x0B };
            // func 2: () -> (i32) : i32.const 0; i32.load offset=70000; end
            const oob_code = [_]u8{ 0x41, 0x00, 0x28, 0x02, 0xE0, 0xA2, 0x04, 0x0B };

            var codes = [_]module.FuncBody{
                moduleBody(&store_code),
                moduleBody(&load_code),
                moduleBody(&oob_code),
            };
            var functions = [_]u32{ 0, 1, 2 };
            const ft_store = types.FuncType{
                .params = &[_]types.ValType{ .i32, .i32 },
                .results = &.{},
            };
            const ft_load = types.FuncType{
                .params = &[_]types.ValType{.i32},
                .results = &[_]types.ValType{.i32},
            };
            const ft_oob = types.FuncType{
                .params = &.{},
                .results = &[_]types.ValType{.i32},
            };
            var types_arr = [_]types.CompositeType{
                .{ .def = .{ .func = ft_store }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
                .{ .def = .{ .func = ft_load }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
                .{ .def = .{ .func = ft_oob }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
            };

            var mod = module.Module{
                .allocator = self.allocator,
                .types = &types_arr,
                .memories = &memories,
                .functions = &functions,
                .codes = &codes,
            };

            var linker = vm.Linker.init(self.allocator);
            defer linker.deinit();

            const inst = try vm.instantiate(self.allocator, &store, &mod, &linker);
            defer inst.deinit();

            const secret_base: u32 = 0xA500_0000 | (self.tid << 16);
            const slots: usize = 64;

            // Populate isolated linear memory with thread-distinct secret words.
            for (0..slots) |slot| {
                const addr: i32 = @intCast(slot * 16);
                const val: i32 = @bitCast(secret_base | @as(u32, @intCast(slot)));
                var args = [_]types.Value{ .{ .i32 = addr }, .{ .i32 = val } };
                try inst.invokeFunctionIdx(0, &args, &.{});
            }

            // Concurrently read/write valid offsets and probe OOB traps on one instance (and boundary probes).
            var round: usize = 0;
            while (round < 32) : (round += 1) {
                for (0..slots) |slot| {
                    const addr: i32 = @intCast(slot * 16);
                    var load_args = [_]types.Value{.{ .i32 = addr }};
                    var res = [_]types.Value{.{ .i32 = 0 }};
                    try inst.invokeFunctionIdx(1, &load_args, &res);

                    const observed: u32 = @bitCast(res[0].i32);
                    const expected: u32 = secret_base | @as(u32, @intCast(slot));
                    if (observed != expected) return error.CrossInstanceMemoryLeakage;
                }

                if (self.tid == 0 or (round % 8 == 0)) {
                    var oob_res = [_]types.Value{.{ .i32 = 0 }};
                    try std.testing.expectError(error.MemoryOutOfBounds, inst.invokeFunctionIdx(2, &.{}, &oob_res));

                    var oob_store_args = [_]types.Value{ .{ .i32 = 65536 }, .{ .i32 = 0x11223344 } };
                    try std.testing.expectError(error.MemoryOutOfBounds, inst.invokeFunctionIdx(0, &oob_store_args, &.{}));
                    _ = self.oob_trapped.fetchAdd(1, .monotonic);
                }

                // Refresh one word per round to exercise concurrent dirty writes.
                const idx = round % slots;
                const addr: i32 = @intCast(idx * 16);
                const expected: u32 = secret_base | @as(u32, @intCast(idx));
                var write_args = [_]types.Value{ .{ .i32 = addr }, .{ .i32 = @bitCast(expected) } };
                try inst.invokeFunctionIdx(0, &write_args, &.{});
            }
        }
    };

    var workers: [num_threads]StressWorker = undefined;
    var threads: [num_threads]std.Thread = undefined;
    for (0..num_threads) |i| {
        workers[i] = .{
            .tid = @intCast(i),
            .allocator = allocator,
        };
    }
    for (0..num_threads) |i| {
        threads[i] = try std.Thread.spawn(.{}, StressWorker.run, .{&workers[i]});
    }
    for (0..num_threads) |i| {
        threads[i].join();
    }
    for (0..num_threads) |i| {
        try std.testing.expect(!workers[i].failed.load(.acquire));
        try std.testing.expect(workers[i].oob_trapped.load(.acquire) >= 4);
    }
}
