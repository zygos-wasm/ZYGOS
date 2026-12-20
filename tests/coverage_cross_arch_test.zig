//! Entry-instrumentation tests for JIT block coverage on the
//! aarch64 and riscv64 baseline emitters. The fixture, its block
//! decomposition and the hand-derived oracle are the same as in
//! coverage_entry_test.zig (the x86_64 leg); this file proves the
//! same counts come out of the two other backends, that the
//! exported report matches the oracle block by block, and what the
//! entry sequence costs in code size on each backend. It runs only
//! when the test binary itself targets aarch64 or riscv64 (the CI
//! cross legs run it under qemu); on x86_64 every test skips.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const fixture_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
    0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01, 0x03,
    0x72, 0x75, 0x6E, 0x00, 0x00, 0x0A, 0x3F, 0x01,
    0x3D, 0x01, 0x02, 0x7F, 0x02, 0x40, 0x03, 0x40,
    0x20, 0x02, 0x41, 0xE7, 0x07, 0x46, 0x04, 0x40,
    0x0C, 0x02, 0x0B, 0x20, 0x02, 0x41, 0x03, 0x6F,
    0x45, 0x04, 0x40, 0x20, 0x01, 0x20, 0x02, 0x6A,
    0x21, 0x01, 0x05, 0x20, 0x01, 0x41, 0x01, 0x6B,
    0x21, 0x01, 0x0B, 0x20, 0x02, 0x41, 0x01, 0x6A,
    0x21, 0x02, 0x20, 0x02, 0x20, 0x00, 0x48, 0x0D,
    0x00, 0x0B, 0x0B, 0x20, 0x01, 0x0B,
};

// Registered start offset per block id and hand-derived entry
// counts, identical to the x86_64 leg's tables.
const block_offsets = [12]u32{ 0, 55, 4, 0, 12, 0, 15, 0, 23, 31, 39, 0 };
const oracle_run7 = [12]u64{ 1, 1, 7, 1, 0, 7, 7, 0, 3, 4, 7, 1 };
const oracle_run1 = [12]u64{ 1, 1, 1, 1, 0, 1, 1, 0, 1, 0, 1, 1 };

const Harness = struct {
    mod: zygos.Module,
    store: zygos.Store,
    linker: zygos.Linker,
    inst: *zygos.Instance,
    disp: *zygos.jit.impl.JitDispatcher,

    fn init(self: *Harness, allocator: std.mem.Allocator, coverage: bool) !void {
        self.mod = try zygos.parseAndValidate(allocator, &fixture_wasm);
        errdefer self.mod.deinit();
        self.store = zygos.Store.init(allocator);
        errdefer self.store.deinit();
        self.linker = zygos.Linker.init(allocator);
        errdefer self.linker.deinit();
        self.inst = try zygos.instantiate(allocator, &self.store, &self.mod, &self.linker);
        errdefer self.inst.deinit();
        self.store.active_instance = self.inst;
        self.disp = try zygos.jit.impl.compileModuleJitWithCoverage(allocator, &self.mod, false, coverage);
        self.disp.attachToStore(&self.store);
    }

    fn deinit(self: *Harness, allocator: std.mem.Allocator) void {
        self.disp.detachFromStore(&self.store);
        self.inst.deinit();
        self.linker.deinit();
        self.store.deinit();
        self.mod.deinit();
        self.disp.deinit();
        allocator.destroy(self.disp);
    }
};

fn skipUnavailable() bool {
    if (!zygos.jit.has_native_jit) return true;
    return builtin.cpu.arch != .aarch64 and builtin.cpu.arch != .riscv64;
}

test "coverage cross-arch: exported counts match the hand-derived oracle" {
    if (skipUnavailable()) return;
    const allocator = std.testing.allocator;

    var h: Harness = undefined;
    try h.init(allocator, true);
    defer h.deinit(allocator);
    if (h.disp.jit_mem.interpreter_fallback) return;

    try std.testing.expectEqual(@as(usize, 12), h.disp.coverage_generator.blocks.count());
    try std.testing.expectEqual(@as(u64, 5), h.disp.coverage_generator.zero_offset_blocks);

    try std.testing.expectEqual(@as(i64, 5), try h.disp.invoke(&h.store, 0, &.{7}));
    try std.testing.expectEqual(@as(i64, 0), try h.disp.invoke(&h.store, 0, &.{1}));

    var cumulative: [12]u64 = @splat(0);
    for (oracle_run7, oracle_run1, 0..) |a, b, i| cumulative[i] = a + b;
    for (cumulative, 0..) |exp, bb| {
        try std.testing.expectEqual(@as(?u64, exp), h.disp.coverage_generator.getBlockCount(0, @intCast(bb)));
    }
    try std.testing.expectEqual(@as(u64, 0), h.disp.coverage_generator.orphan_hits);

    // The exported report carries the same counts, block by block.
    var report_aw: std.Io.Writer.Allocating = .init(allocator);
    defer report_aw.deinit();
    try h.disp.coverage_generator.exportReport(&report_aw.writer, "fixture.wasm");
    const out = report_aw.written();
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "# zygos-jit-coverage format=1\n"));
    const arch_line = if (builtin.cpu.arch == .aarch64) "# arch=aarch64\n" else "# arch=riscv64\n";
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, arch_line));
    var zb_count: usize = 0;
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "ZB:")) continue;
        const rest = line[3..];
        const c1 = std.mem.indexOfScalar(u8, rest, ',').?;
        const rest2 = rest[c1 + 1 ..];
        const c2 = std.mem.indexOfScalar(u8, rest2, ',').?;
        const bb = try std.fmt.parseInt(u32, rest[0..c1], 10);
        const off = try std.fmt.parseInt(u32, rest2[0..c2], 10);
        const cnt = try std.fmt.parseInt(u64, rest2[c2 + 1 ..], 10);
        try std.testing.expectEqual(block_offsets[bb], off);
        try std.testing.expectEqual(cumulative[bb], cnt);
        zb_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 12), zb_count);
}

test "coverage cross-arch: entry sequence code size per backend" {
    if (skipUnavailable()) return;
    const allocator = std.testing.allocator;

    var mod_off = try zygos.parseAndValidate(allocator, &fixture_wasm);
    defer mod_off.deinit();
    const d_off = try zygos.jit.impl.compileModuleJitWithCoverage(allocator, &mod_off, true, false);
    defer {
        d_off.deinit();
        allocator.destroy(d_off);
    }

    var mod_on = try zygos.parseAndValidate(allocator, &fixture_wasm);
    defer mod_on.deinit();
    const d_on = try zygos.jit.impl.compileModuleJitWithCoverage(allocator, &mod_on, true, true);
    defer {
        d_on.deinit();
        allocator.destroy(d_on);
    }

    if (d_off.jit_mem.interpreter_fallback or d_on.jit_mem.interpreter_fallback) return;

    try std.testing.expectEqual(@as(usize, 0), d_off.coverage_generator.blocks.count());
    try std.testing.expectEqual(@as(usize, 12), d_on.coverage_generator.blocks.count());

    for (d_off.compiled_funcs.items) |f_off| {
        if (f_off.tier != .baseline) continue;
        var f_on: ?zygos.jit.impl.JitCompiledFunc = null;
        for (d_on.compiled_funcs.items) |f| {
            if (f.func_idx == f_off.func_idx) f_on = f;
        }
        try std.testing.expect(f_on != null);
        const delta = f_on.?.code_size - f_off.code_size;
        std.debug.print("[coverage-cross-arch] arch={s} func {d}: off={d} bytes, on={d} bytes (+{d} for 12 blocks)\n", .{
            @tagName(builtin.cpu.arch), f_off.func_idx, f_off.code_size, f_on.?.code_size, delta,
        });
        if (builtin.cpu.arch == .aarch64) {
            // Fixed eight-word sequence per block entry.
            try std.testing.expectEqual(@as(usize, 32 * 12), delta);
        } else {
            // The riscv sequence loads the counter address with the
            // general immediate loader, so its length depends on the
            // address; it must still be present for every block.
            try std.testing.expect(delta >= 12 * 12);
        }
    }
}
