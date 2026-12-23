const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;

// Guest TLS hardening (item 331c, unit U2): the paths unit U1 wrote but
// did not exercise — memory64 end to end, an imported memory shared by
// two instances, the alignment edges of the arena, and the strict
// interpretation of unusable declarations. The U1 tests in
// tests/guest_tls_test.zig stay untouched.

const results_base: usize = 2048; // [0]=worker0 base, [1]=worker1 base, [2]=main base
const done_base: usize = 2064; // [0]/[1] worker completion flags

fn readI32(data: []const u8, offset: usize) i32 {
    return std.mem.readInt(i32, data[offset..][0..4], .little);
}

fn readI64(data: []const u8, offset: usize) i64 {
    return std.mem.readInt(i64, data[offset..][0..8], .little);
}

fn writeI32(data: []u8, offset: usize, value: i32) void {
    std.mem.writeInt(i32, data[offset..][0..4], value, .little);
}

fn sleepMs(ms: u32) void {
    if (comptime @import("builtin").os.tag == .windows) {
        const kernel32 = struct {
            pub extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
        };
        kernel32.Sleep(ms);
    } else {
        const ts: std.c.timespec = if (comptime @hasField(std.c.timespec, "sec"))
            .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * 1_000_000) }
        else
            .{ .tv_sec = @intCast(ms / 1000), .tv_nsec = @intCast((ms % 1000) * 1_000_000) };
        _ = std.c.nanosleep(&ts, null);
    }
}

// Waits until every spawned worker has finished its exit path (the
// thread manager's active count reaches zero), polling with a bound.
// A worker publishes its done flag before its host-side exit runs, and
// that exit still reads the instance, so the flags alone do not make
// teardown safe: nothing the exit path reads may be destroyed until
// the count reaches zero.
fn waitForWorkerExit(store: *vm.Store) void {
    var polls: usize = 0;
    while (polls < 10000) : (polls += 1) {
        if (store.thread_manager.active_count.load(.acquire) == 0) break;
        sleepMs(1);
    }
}

// worker(arg): base = thread.tls_base; results[arg] = base;
// [base+16] = 4660; done[arg] = 1.
const worker_code = [_]u8{
    0xFE, 0x51, // thread.tls_base
    0x21, 0x01, // local.set 1
    0x41, 0x80, 0x10, // i32.const 2048
    0x20, 0x00, // local.get 0
    0x41, 0x04, // i32.const 4
    0x6C, // i32.mul
    0x6A, // i32.add
    0x20, 0x01, // local.get 1
    0xFE, 0x17, 0x02, 0x00, // i32.atomic.store
    0x20, 0x01, // local.get 1
    0x41, 0x10, // i32.const 16
    0x6A, // i32.add
    0x41, 0xB4, 0x24, // i32.const 4660
    0x36, 0x02, 0x00, // i32.store
    0x41, 0x90, 0x10, // i32.const 2064
    0x20, 0x00, // local.get 0
    0x41, 0x04, // i32.const 4
    0x6C, // i32.mul
    0x6A, // i32.add
    0x41, 0x01, // i32.const 1
    0xFE, 0x17, 0x02, 0x00, // i32.atomic.store
    0x0B, // end
};

// gated_worker_code is worker_code plus a host-controlled gate: after
// publishing its base and setting its done flag, the worker spins on
// the gate word at 2080 until the host opens it. The imported-memory
// test uses it to keep the first instance's blocks live while the
// second instance spawns.
const gated_worker_code = [_]u8{
    0xFE, 0x51, // thread.tls_base
    0x21, 0x01, // local.set 1
    0x41, 0x80, 0x10, // i32.const 2048
    0x20, 0x00, // local.get 0
    0x41, 0x04, // i32.const 4
    0x6C, // i32.mul
    0x6A, // i32.add
    0x20, 0x01, // local.get 1
    0xFE, 0x17, 0x02, 0x00, // i32.atomic.store
    0x20, 0x01, // local.get 1
    0x41, 0x10, // i32.const 16
    0x6A, // i32.add
    0x41, 0xB4, 0x24, // i32.const 4660
    0x36, 0x02, 0x00, // i32.store
    0x41, 0x90, 0x10, // i32.const 2064
    0x20, 0x00, // local.get 0
    0x41, 0x04, // i32.const 4
    0x6C, // i32.mul
    0x6A, // i32.add
    0x41, 0x01, // i32.const 1
    0xFE, 0x17, 0x02, 0x00, // i32.atomic.store
    0x03, 0x40, // loop
    0x41, 0xA0, 0x10, // i32.const 2080
    0xFE, 0x10, 0x02, 0x00, // i32.atomic.load
    0x45, // i32.eqz
    0x0D, 0x00, // br_if 0
    0x0B, // end loop
    0x0B, // end
};

// main(): writes the template bytes into the static area, records its
// own tls_base at results[2], spawns worker(0) and worker(1), returns 0.
const main_code = [_]u8{
    0x41, 0x80, 0x08, 0x41, 0xAA, 0x01, 0x3A, 0x00, 0x00, // [1024] = 0xAA
    0x41, 0x81, 0x08, 0x41, 0xBB, 0x01, 0x3A, 0x00, 0x00, // [1025] = 0xBB
    0x41, 0x82, 0x08, 0x41, 0xCC, 0x01, 0x3A, 0x00, 0x00, // [1026] = 0xCC
    0x41, 0x83, 0x08, 0x41, 0xDD, 0x01, 0x3A, 0x00, 0x00, // [1027] = 0xDD
    0xFE, 0x51, // thread.tls_base
    0x21, 0x00, // local.set 0
    0x41, 0x88, 0x10, // i32.const 2056
    0x20, 0x00, // local.get 0
    0xFE, 0x17, 0x02, 0x00, // i32.atomic.store -> results[2]
    0x41, 0x00, // i32.const 0
    0xFE, 0x50, 0x00, // thread.spawn func 0
    0x1A, // drop tid
    0x41, 0x01, // i32.const 1
    0xFE, 0x50, 0x00, // thread.spawn func 0
    0x1A, // drop tid
    0x41, 0x00, // i32.const 0
    0x0B, // end
};

const ScenarioMemory = union(enum) {
    defined: zygos.module.MemoryType,
    imported: zygos.module.MemoryType,
};

// Storage and driver for the two-worker module above, with the memory
// either defined by the module or imported from "env"."memory".
const Scenario = struct {
    types_list: [2]zygos.types.CompositeType,
    worker_params: [1]zygos.types.ValType,
    worker_results: [0]zygos.types.ValType,
    main_params: [0]zygos.types.ValType,
    main_results: [1]zygos.types.ValType,
    memories: [1]zygos.module.MemoryType,
    imports: [1]zygos.module.Import,
    worker_locals: [1]zygos.module.Locals,
    main_locals: [1]zygos.module.Locals,
    codes: [2]zygos.module.FuncBody,
    functions: [2]u32,
    mod: zygos.Module,
    store: vm.Store,
    linker: zygos.Linker,
    instance: *vm.Instance,

    fn build(
        self: *Scenario,
        allocator: std.mem.Allocator,
        mem: ScenarioMemory,
        globals: []zygos.module.Global,
        exports: []zygos.module.Export,
    ) void {
        self.worker_params = .{.i32};
        self.worker_results = .{};
        self.main_params = .{};
        self.main_results = .{.i32};
        self.types_list = .{
            .{ .def = .{ .func = .{ .params = &self.worker_params, .results = &self.worker_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
            .{ .def = .{ .func = .{ .params = &self.main_params, .results = &self.main_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        };
        self.worker_locals = .{.{ .count = 1, .type = .i32 }};
        self.main_locals = .{.{ .count = 1, .type = .i32 }};
        self.codes = .{
            .{ .locals = &self.worker_locals, .code = &worker_code },
            .{ .locals = &self.main_locals, .code = &main_code },
        };
        self.functions = .{ 0, 1 };
        self.mod = .{
            .allocator = allocator,
            .types = &self.types_list,
            .functions = &self.functions,
            .globals = globals,
            .exports = exports,
            .codes = &self.codes,
        };
        switch (mem) {
            .defined => |mt| {
                self.memories = .{mt};
                self.mod.memories = &self.memories;
            },
            .imported => |mt| {
                self.imports = .{.{ .module = "env", .name = "memory", .desc = .{ .memory = mt } }};
                self.mod.imports = &self.imports;
            },
        }
    }

    fn openStore(self: *Scenario, allocator: std.mem.Allocator) void {
        self.store = vm.Store.init(allocator);
        self.linker = zygos.Linker.init(allocator);
    }

    fn start(self: *Scenario, allocator: std.mem.Allocator) !void {
        self.instance = try zygos.instantiate(allocator, &self.store, &self.mod, &self.linker);
        const results = try zygos.invoke(allocator, &self.store, self.instance.func_addrs[1], &.{});
        defer allocator.free(results);
        try std.testing.expectEqual(@as(usize, 1), results.len);
        try std.testing.expectEqual(@as(i32, 0), results[0].i32);
        var polls: usize = 0;
        while (polls < 10000) : (polls += 1) {
            const snap = self.data();
            if (readI32(snap, done_base) == 1 and readI32(snap, done_base + 4) == 1) break;
            sleepMs(1);
        }
        try std.testing.expectEqual(@as(i32, 1), readI32(self.data(), done_base));
        try std.testing.expectEqual(@as(i32, 1), readI32(self.data(), done_base + 4));
    }

    fn data(self: *Scenario) []u8 {
        return self.store.mems.items[self.instance.mem_addrs[0]].data;
    }

    fn deinit(self: *Scenario) void {
        // Open the worker gate and wait for every worker to finish
        // its exit path before destroying anything: a worker that
        // published its done flag may still be inside its exit, which
        // reads this instance. Scenarios whose workers never gate
        // ignore the gate word.
        writeI32(self.data(), 2080, 1);
        waitForWorkerExit(&self.store);
        self.instance.deinit();
        self.linker.deinit();
        self.store.deinit();
    }
};

fn tlsGlobals(
    size_init: []u8,
    align_init: []u8,
    base_init: []u8,
    globals: *[3]zygos.module.Global,
    exports: *[3]zygos.module.Export,
) void {
    globals.* = .{
        .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = size_init },
        .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = align_init },
        .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = base_init },
    };
    exports.* = .{
        .{ .name = "__tls_size", .desc = .{ .global = 0 } },
        .{ .name = "__tls_align", .desc = .{ .global = 1 } },
        .{ .name = "__tls_base", .desc = .{ .global = 2 } },
    };
}

test "guest TLS hardening: alignment 64 leaves an aligned gap between blocks" {
    const allocator = std.testing.allocator;
    var size_init = [_]u8{ 0x41, 0x30, 0x0B }; // i32.const 48
    var align_init = [_]u8{ 0x41, 0xC0, 0x00, 0x0B }; // i32.const 64 (signed LEB128)
    var base_init = [_]u8{ 0x41, 0x80, 0x08, 0x0B }; // i32.const 1024
    var globals: [3]zygos.module.Global = undefined;
    var exports: [3]zygos.module.Export = undefined;
    tlsGlobals(&size_init, &align_init, &base_init, &globals, &exports);

    var sc: Scenario = undefined;
    sc.build(allocator, .{ .defined = .{ .limits = .{ .min = 1, .max = 4, .shared = true } } }, &globals, &exports);
    // The gated worker keeps both blocks live until teardown opens
    // the gate, so neither spawn can recycle the other's block and
    // the bases asserted below are deterministic.
    sc.codes[0] = .{ .locals = &sc.worker_locals, .code = &gated_worker_code };
    sc.openStore(allocator);
    try sc.start(allocator);
    defer sc.deinit();

    const data = sc.data();
    const base0: usize = @intCast(readI32(data, results_base));
    const base1: usize = @intCast(readI32(data, results_base + 4));
    try std.testing.expectEqual(@as(i32, 1024), readI32(data, results_base + 8));
    try std.testing.expectEqual(@as(usize, 65536), base0);
    // The cursor after block 0 is 65536 + 48 = 65584; alignment 64 rounds
    // the next block up to 65600, leaving a 16-byte gap.
    try std.testing.expectEqual(@as(usize, 65600), base1);
    try std.testing.expectEqual(@as(usize, 0), base0 % 64);
    try std.testing.expectEqual(@as(usize, 0), base1 % 64);
    try std.testing.expectEqual(@as(usize, 131072), data.len);
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB, 0xCC, 0xDD }, data[base0..][0..4]);
    try std.testing.expectEqual(@as(u8, 0), data[base0 + 47]);
    try std.testing.expectEqual(@as(i32, 4660), readI32(data, base0 + 16));
    try std.testing.expectEqual(@as(i32, 4660), readI32(data, base1 + 16));
}

test "guest TLS hardening: non-power-of-two alignment rounds up" {
    const allocator = std.testing.allocator;
    var size_init = [_]u8{ 0x41, 0x28, 0x0B }; // i32.const 40
    var align_init = [_]u8{ 0x41, 0x18, 0x0B }; // i32.const 24
    var base_init = [_]u8{ 0x41, 0x80, 0x08, 0x0B }; // i32.const 1024
    var globals: [3]zygos.module.Global = undefined;
    var exports: [3]zygos.module.Export = undefined;
    tlsGlobals(&size_init, &align_init, &base_init, &globals, &exports);

    var sc: Scenario = undefined;
    sc.build(allocator, .{ .defined = .{ .limits = .{ .min = 1, .max = 4, .shared = true } } }, &globals, &exports);
    // The gated worker keeps both blocks live until teardown opens
    // the gate, so neither spawn can recycle the other's block and
    // the bases asserted below are deterministic.
    sc.codes[0] = .{ .locals = &sc.worker_locals, .code = &gated_worker_code };
    sc.openStore(allocator);
    try sc.start(allocator);
    defer sc.deinit();

    const data = sc.data();
    const base0: usize = @intCast(readI32(data, results_base));
    const base1: usize = @intCast(readI32(data, results_base + 4));
    // 24 rounds up to 32: the second block starts from cursor 65576,
    // which the rounded alignment lifts to 65600; feeding the raw 24
    // into the placement mask would leave it at 65576.
    try std.testing.expectEqual(@as(usize, 65536), base0);
    try std.testing.expectEqual(@as(usize, 65600), base1);
    try std.testing.expectEqual(@as(usize, 0), base0 % 32);
    try std.testing.expectEqual(@as(usize, 0), base1 % 32);
    try std.testing.expectEqual(@as(usize, 131072), data.len);
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB, 0xCC, 0xDD }, data[base0..][0..4]);
    try std.testing.expectEqual(@as(i32, 4660), readI32(data, base0 + 16));
    try std.testing.expectEqual(@as(i32, 4660), readI32(data, base1 + 16));
}

test "guest TLS hardening: imported memory anchors the arena shared by two instances" {
    const allocator = std.testing.allocator;
    var size_init = [_]u8{ 0x41, 0xC0, 0x00, 0x0B }; // i32.const 64
    var align_init = [_]u8{ 0x41, 0x10, 0x0B }; // i32.const 16
    var base_init = [_]u8{ 0x41, 0x80, 0x08, 0x0B }; // i32.const 1024
    var globals: [3]zygos.module.Global = undefined;
    var exports: [3]zygos.module.Export = undefined;
    tlsGlobals(&size_init, &align_init, &base_init, &globals, &exports);

    var sc: Scenario = undefined;
    sc.build(allocator, .{ .imported = .{ .limits = .{ .min = 1, .max = 4, .shared = true } } }, &globals, &exports);
    // The first instance runs the gated worker: its two blocks stay
    // live until the host opens the gate further below.
    sc.codes[0] = .{ .locals = &sc.worker_locals, .code = &gated_worker_code };
    sc.openStore(allocator);
    // The host provides the memory both instances import.
    const mem_addr: u32 = @intCast(sc.store.mems.items.len);
    const host_mem = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 4, .shared = true });
    try sc.store.mems.append(allocator, host_mem);
    try sc.linker.define("env", "memory", .{ .memory = mem_addr });
    try sc.start(allocator);
    defer sc.deinit();

    // The arena anchored on the imported memory itself.
    try std.testing.expectEqual(mem_addr, sc.instance.mem_addrs[0]);
    const data = sc.data();
    const base0: usize = @intCast(readI32(data, results_base));
    const base1: usize = @intCast(readI32(data, results_base + 4));
    try std.testing.expectEqual(@as(usize, 65536), base0);
    try std.testing.expectEqual(@as(usize, 65600), base1);
    try std.testing.expectEqual(@as(usize, 131072), data.len);
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB, 0xCC, 0xDD }, data[base0..][0..4]);
    try std.testing.expectEqual(@as(i32, 4660), readI32(data, base0 + 16));

    // A second instance importing the same memory: its worker's block
    // continues the shared arena cursor instead of colliding with the
    // first instance's blocks.
    // The second instance's worker is gated too (gate word at 2084),
    // so its first block stays live while a later spawn recycles.
    var b_gated_worker_code = [_]u8{
        0xFE, 0x51, // thread.tls_base
        0x21, 0x01, // local.set 1
        0x41, 0x80, 0x20, // i32.const 4096
        0x20, 0x01, // local.get 1
        0xFE, 0x17, 0x02, 0x00, // i32.atomic.store -> publish base at 4096
        0x20, 0x01, // local.get 1
        0x41, 0x10, // i32.const 16
        0x6A, // i32.add
        0x41, 0xB4, 0x24, // i32.const 4660
        0x36, 0x02, 0x00, // i32.store -> marker in own block
        0x41, 0x88, 0x20, // i32.const 4104
        0x41, 0x01, // i32.const 1
        0xFE, 0x17, 0x02, 0x00, // i32.atomic.store -> done flag
        0x03, 0x40, // loop
        0x41, 0xA4, 0x10, // i32.const 2084
        0xFE, 0x10, 0x02, 0x00, // i32.atomic.load
        0x45, // i32.eqz
        0x0D, 0x00, // br_if 0
        0x0B, // end loop
        0x0B, // end
    };
    var b_worker_locals = [_]zygos.module.Locals{.{ .count = 1, .type = .i32 }};
    var b_main_code = [_]u8{
        0x41, 0x00, // i32.const 0
        0xFE, 0x50, 0x00, // thread.spawn func 0
        0x1A, // drop tid
        0x41, 0x00, // i32.const 0
        0x0B, // end
    };
    var b_codes = [_]zygos.module.FuncBody{
        .{ .locals = &b_worker_locals, .code = &b_gated_worker_code },
        .{ .locals = &.{}, .code = &b_main_code },
    };
    var b_functions = [_]u32{ 0, 1 };
    var b_imports = [_]zygos.module.Import{
        .{ .module = "env", .name = "memory", .desc = .{ .memory = .{ .limits = .{ .min = 1, .max = 4, .shared = true } } } },
    };
    var mod_b = zygos.Module{
        .allocator = allocator,
        .types = &sc.types_list,
        .imports = &b_imports,
        .functions = &b_functions,
        .globals = &globals,
        .exports = &exports,
        .codes = &b_codes,
    };
    const inst_b = try zygos.instantiate(allocator, &sc.store, &mod_b, &sc.linker);
    defer inst_b.deinit();
    try std.testing.expectEqual(mem_addr, inst_b.mem_addrs[0]);
    const res_b = try zygos.invoke(allocator, &sc.store, inst_b.func_addrs[1], &.{});
    defer allocator.free(res_b);
    try std.testing.expectEqual(@as(i32, 0), res_b[0].i32);

    var polls: usize = 0;
    while (polls < 10000) : (polls += 1) {
        if (readI32(sc.store.mems.items[mem_addr].data, 4104) == 1) break;
        sleepMs(1);
    }
    const data2 = sc.store.mems.items[mem_addr].data;
    try std.testing.expectEqual(@as(i32, 1), readI32(data2, 4104));
    // The third block overall: the shared cursor continued past the
    // first instance's two blocks.
    try std.testing.expectEqual(@as(i32, 65664), readI32(data2, 4096));
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB, 0xCC, 0xDD }, data2[65664..][0..4]);
    try std.testing.expectEqual(@as(i32, 4660), readI32(data2, 65664 + 16));
    // The first instance's blocks are untouched.
    try std.testing.expectEqual(@as(i32, 4660), readI32(data2, base0 + 16));
    try std.testing.expectEqual(@as(i32, 4660), readI32(data2, base1 + 16));

    // Open the first instance's gate: its workers exit and their
    // blocks return to the shared free list. The runner releases a
    // block before it decrements the active-thread count, so once
    // only the second instance's gated worker remains active, both
    // blocks are back.
    writeI32(sc.store.mems.items[mem_addr].data, 2080, 1);
    polls = 0;
    while (polls < 10000) : (polls += 1) {
        if (sc.store.thread_manager.active_count.load(.acquire) == 1) break;
        sleepMs(1);
    }
    try std.testing.expectEqual(@as(i32, 1), sc.store.thread_manager.active_count.load(.acquire));

    // The second instance's next worker recycles one of the freed
    // blocks instead of advancing the cursor (its own first block is
    // still live behind its gate), and the arena does not grow.
    writeI32(sc.store.mems.items[mem_addr].data, 4104, 0);
    const res_b2 = try zygos.invoke(allocator, &sc.store, inst_b.func_addrs[1], &.{});
    defer allocator.free(res_b2);
    try std.testing.expectEqual(@as(i32, 0), res_b2[0].i32);
    polls = 0;
    while (polls < 10000) : (polls += 1) {
        if (readI32(sc.store.mems.items[mem_addr].data, 4104) == 1) break;
        sleepMs(1);
    }
    const data3 = sc.store.mems.items[mem_addr].data;
    try std.testing.expectEqual(@as(i32, 1), readI32(data3, 4104));
    const base_b2: usize = @intCast(readI32(data3, 4096));
    try std.testing.expect(base_b2 == 65536 or base_b2 == 65600);
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB, 0xCC, 0xDD }, data3[base_b2..][0..4]);
    try std.testing.expectEqual(@as(i32, 4660), readI32(data3, base_b2 + 16));
    try std.testing.expectEqual(@as(usize, 131072), data3.len);

    // Open the second instance's gate and let every worker drain, so
    // no spinning thread outlives the test.
    writeI32(sc.store.mems.items[mem_addr].data, 2084, 1);
    polls = 0;
    while (polls < 10000) : (polls += 1) {
        if (sc.store.thread_manager.active_count.load(.acquire) == 0) break;
        sleepMs(1);
    }
    try std.testing.expectEqual(@as(i32, 0), sc.store.thread_manager.active_count.load(.acquire));
}

// Builds a one-function module whose main returns thread.tls_base and
// reads its value back, for declaration-interpretation checks.
fn readMainBase(
    allocator: std.mem.Allocator,
    globals: []zygos.module.Global,
    exports: []zygos.module.Export,
) !i32 {
    var store = vm.Store.init(allocator);
    defer store.deinit();
    var params = [_]zygos.types.ValType{};
    var results_type = [_]zygos.types.ValType{.i32};
    var types_list = [_]zygos.types.CompositeType{
        .{ .def = .{ .func = .{ .params = &params, .results = &results_type } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    var memories = [_]zygos.module.MemoryType{.{ .limits = .{ .min = 1, .max = 2, .shared = true } }};
    var code = [_]u8{ 0xFE, 0x51, 0x0B };
    var codes = [_]zygos.module.FuncBody{.{ .locals = &.{}, .code = &code }};
    var functions = [_]u32{0};
    var mod = zygos.Module{
        .allocator = allocator,
        .types = &types_list,
        .functions = &functions,
        .memories = &memories,
        .globals = globals,
        .exports = exports,
        .codes = &codes,
    };
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const instance = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();
    const results = try zygos.invoke(allocator, &store, instance.func_addrs[0], &.{});
    defer allocator.free(results);
    return results[0].i32;
}

test "guest TLS hardening: unusable declarations read base 0" {
    const allocator = std.testing.allocator;

    // Control: a well-formed declaration reads the static base.
    {
        var size_init = [_]u8{ 0x41, 0xC0, 0x00, 0x0B }; // i32.const 64
        var base_init = [_]u8{ 0x41, 0x80, 0x08, 0x0B }; // i32.const 1024
        var globals = [_]zygos.module.Global{
            .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = &size_init },
            .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = &base_init },
        };
        var exports = [_]zygos.module.Export{
            .{ .name = "__tls_size", .desc = .{ .global = 0 } },
            .{ .name = "__tls_base", .desc = .{ .global = 1 } },
        };
        try std.testing.expectEqual(@as(i32, 1024), try readMainBase(allocator, &globals, &exports));
    }
    // A mutable __tls_size declares no usable image, even with a valid
    // __tls_base next to it.
    {
        var size_init = [_]u8{ 0x41, 0xC0, 0x00, 0x0B };
        var base_init = [_]u8{ 0x41, 0x80, 0x08, 0x0B };
        var globals = [_]zygos.module.Global{
            .{ .type = .{ .val_type = .i32, .mutable = true }, .init_expr = &size_init },
            .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = &base_init },
        };
        var exports = [_]zygos.module.Export{
            .{ .name = "__tls_size", .desc = .{ .global = 0 } },
            .{ .name = "__tls_base", .desc = .{ .global = 1 } },
        };
        try std.testing.expectEqual(@as(i32, 0), try readMainBase(allocator, &globals, &exports));
    }
    // A non-numeric (f64) __tls_size declares no usable image.
    {
        var size_init = [_]u8{ 0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x50, 0x40, 0x0B }; // f64.const 64.0
        var base_init = [_]u8{ 0x41, 0x80, 0x08, 0x0B };
        var globals = [_]zygos.module.Global{
            .{ .type = .{ .val_type = .f64, .mutable = false }, .init_expr = &size_init },
            .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = &base_init },
        };
        var exports = [_]zygos.module.Export{
            .{ .name = "__tls_size", .desc = .{ .global = 0 } },
            .{ .name = "__tls_base", .desc = .{ .global = 1 } },
        };
        try std.testing.expectEqual(@as(i32, 0), try readMainBase(allocator, &globals, &exports));
    }
    // A negative __tls_size declares no usable image.
    {
        var size_init = [_]u8{ 0x41, 0x7F, 0x0B }; // i32.const -1
        var base_init = [_]u8{ 0x41, 0x80, 0x08, 0x0B };
        var globals = [_]zygos.module.Global{
            .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = &size_init },
            .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = &base_init },
        };
        var exports = [_]zygos.module.Export{
            .{ .name = "__tls_size", .desc = .{ .global = 0 } },
            .{ .name = "__tls_base", .desc = .{ .global = 1 } },
        };
        try std.testing.expectEqual(@as(i32, 0), try readMainBase(allocator, &globals, &exports));
    }
    // An alignment above the 2^20 cap declares no usable image.
    {
        var size_init = [_]u8{ 0x41, 0xC0, 0x00, 0x0B }; // i32.const 64
        var align_init = [_]u8{ 0x41, 0x80, 0x80, 0x80, 0x01, 0x0B }; // i32.const 2097152
        var base_init = [_]u8{ 0x41, 0x80, 0x08, 0x0B }; // i32.const 1024
        var globals = [_]zygos.module.Global{
            .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = &size_init },
            .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = &align_init },
            .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = &base_init },
        };
        var exports = [_]zygos.module.Export{
            .{ .name = "__tls_size", .desc = .{ .global = 0 } },
            .{ .name = "__tls_align", .desc = .{ .global = 1 } },
            .{ .name = "__tls_base", .desc = .{ .global = 2 } },
        };
        try std.testing.expectEqual(@as(i32, 0), try readMainBase(allocator, &globals, &exports));
    }
}

test "guest TLS hardening: memory64 blocks are carved and read back as i64" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();

    var worker_params = [_]zygos.types.ValType{.i32};
    var worker_results = [_]zygos.types.ValType{};
    var main_params = [_]zygos.types.ValType{};
    var main_results = [_]zygos.types.ValType{.i32};
    var types_list = [_]zygos.types.CompositeType{
        .{ .def = .{ .func = .{ .params = &worker_params, .results = &worker_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        .{ .def = .{ .func = .{ .params = &main_params, .results = &main_results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };
    var memories = [_]zygos.module.MemoryType{.{ .limits = .{ .min = 1, .max = 4, .shared = true, .is_64 = true } }};
    var size_init = [_]u8{ 0x42, 0xC0, 0x00, 0x0B }; // i64.const 64
    var align_init = [_]u8{ 0x42, 0x10, 0x0B }; // i64.const 16
    var base_init = [_]u8{ 0x42, 0x80, 0x08, 0x0B }; // i64.const 1024
    var globals = [_]zygos.module.Global{
        .{ .type = .{ .val_type = .i64, .mutable = false }, .init_expr = &size_init },
        .{ .type = .{ .val_type = .i64, .mutable = false }, .init_expr = &align_init },
        .{ .type = .{ .val_type = .i64, .mutable = false }, .init_expr = &base_init },
    };
    var exports = [_]zygos.module.Export{
        .{ .name = "__tls_size", .desc = .{ .global = 0 } },
        .{ .name = "__tls_align", .desc = .{ .global = 1 } },
        .{ .name = "__tls_base", .desc = .{ .global = 2 } },
    };

    // worker(arg): base = thread.tls_base (i64); results64[arg] = base;
    // [base+16] = 4660; done64[arg] = 1. Result slots are 8 bytes wide
    // at 2048/2056/2064; the done flags are i32 at 2080/2084. After
    // publishing, the worker spins on the gate word at 2088 until the
    // host opens it, so neither block can be recycled before both are
    // carved.
    var worker64_code = [_]u8{
        0xFE, 0x51, // thread.tls_base -> i64
        0x21, 0x01, // local.set 1
        0x42, 0x80, 0x10, // i64.const 2048
        0x20, 0x00, // local.get 0
        0xAD, // i64.extend_i32_u
        0x42, 0x08, // i64.const 8
        0x7E, // i64.mul
        0x7C, // i64.add
        0x20, 0x01, // local.get 1
        0xFE, 0x18, 0x03, 0x00, // i64.atomic.store
        0x20, 0x01, // local.get 1
        0x42, 0x10, // i64.const 16
        0x7C, // i64.add
        0x41, 0xB4, 0x24, // i32.const 4660
        0x36, 0x02, 0x00, // i32.store
        0x42, 0xA0, 0x10, // i64.const 2080
        0x20, 0x00, // local.get 0
        0xAD, // i64.extend_i32_u
        0x42, 0x04, // i64.const 4
        0x7E, // i64.mul
        0x7C, // i64.add
        0x41, 0x01, // i32.const 1
        0xFE, 0x17, 0x02, 0x00, // i32.atomic.store
        0x03, 0x40, // loop
        0x42, 0xA8, 0x10, // i64.const 2088
        0xFE, 0x10, 0x02, 0x00, // i32.atomic.load
        0x45, // i32.eqz
        0x0D, 0x00, // br_if 0
        0x0B, // end loop
        0x0B, // end
    };
    var worker_locals = [_]zygos.module.Locals{.{ .count = 1, .type = .i64 }};

    // main(): template bytes via i64 addresses, own base at
    // results64[2], spawns worker(0) and worker(1), returns 0.
    var main64_code = [_]u8{
        0x42, 0x80, 0x08, 0x41, 0xAA, 0x01, 0x3A, 0x00, 0x00, // [1024] = 0xAA
        0x42, 0x81, 0x08, 0x41, 0xBB, 0x01, 0x3A, 0x00, 0x00, // [1025] = 0xBB
        0x42, 0x82, 0x08, 0x41, 0xCC, 0x01, 0x3A, 0x00, 0x00, // [1026] = 0xCC
        0x42, 0x83, 0x08, 0x41, 0xDD, 0x01, 0x3A, 0x00, 0x00, // [1027] = 0xDD
        0xFE, 0x51, // thread.tls_base -> i64
        0x21, 0x00, // local.set 0
        0x42, 0x90, 0x10, // i64.const 2064
        0x20, 0x00, // local.get 0
        0xFE, 0x18, 0x03, 0x00, // i64.atomic.store -> results64[2]
        0x41, 0x00, // i32.const 0
        0xFE, 0x50, 0x00, // thread.spawn func 0
        0x1A, // drop tid
        0x41, 0x01, // i32.const 1
        0xFE, 0x50, 0x00, // thread.spawn func 0
        0x1A, // drop tid
        0x41, 0x00, // i32.const 0
        0x0B, // end
    };
    var main_locals = [_]zygos.module.Locals{.{ .count = 1, .type = .i64 }};

    var codes = [_]zygos.module.FuncBody{
        .{ .locals = &worker_locals, .code = &worker64_code },
        .{ .locals = &main_locals, .code = &main64_code },
    };
    var functions = [_]u32{ 0, 1 };
    var mod = zygos.Module{
        .allocator = allocator,
        .types = &types_list,
        .functions = &functions,
        .memories = &memories,
        .globals = &globals,
        .exports = &exports,
        .codes = &codes,
    };
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const instance = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();
    // Registered after the instance's own defer, so it runs first:
    // open the workers' gate and wait for their exit paths to finish
    // before the instance is destroyed. A worker publishes its done
    // flag before its host-side exit runs, and that exit still reads
    // the instance.
    defer {
        writeI32(store.mems.items[instance.mem_addrs[0]].data, 2088, 1);
        waitForWorkerExit(&store);
    }

    const results = try zygos.invoke(allocator, &store, instance.func_addrs[1], &.{});
    defer allocator.free(results);
    try std.testing.expectEqual(@as(i32, 0), results[0].i32);

    var polls: usize = 0;
    while (polls < 10000) : (polls += 1) {
        const data = store.mems.items[instance.mem_addrs[0]].data;
        if (readI32(data, 2080) == 1 and readI32(data, 2084) == 1) break;
        sleepMs(1);
    }
    const data = store.mems.items[instance.mem_addrs[0]].data;
    try std.testing.expectEqual(@as(i32, 1), readI32(data, 2080));
    try std.testing.expectEqual(@as(i32, 1), readI32(data, 2084));

    // The bases come back as full i64 values, carved from the end of
    // the initial memory exactly as in the 32-bit path.
    try std.testing.expectEqual(@as(i64, 65536), readI64(data, 2048));
    try std.testing.expectEqual(@as(i64, 65600), readI64(data, 2056));
    try std.testing.expectEqual(@as(i64, 1024), readI64(data, 2064));
    try std.testing.expectEqual(@as(usize, 131072), data.len);
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB, 0xCC, 0xDD }, data[65536..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 0xAA, 0xBB, 0xCC, 0xDD }, data[65600..][0..4]);
    try std.testing.expectEqual(@as(i32, 4660), readI32(data, 65536 + 16));
    try std.testing.expectEqual(@as(i32, 4660), readI32(data, 65600 + 16));
    try std.testing.expectEqual(@as(u8, 0xAA), data[1024]);
}
