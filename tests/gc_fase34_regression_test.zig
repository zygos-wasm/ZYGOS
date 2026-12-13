//! gc_fase34_regression_test.zig - Regression tests for GC Phase 3.4
//! (the closing items of the statepoint phase: the `.zaot`
//! installation refusal, the streaming eligibility guard, and the
//! registration-scale conference).
//!
//! The `.zaot` route (CompilationCache installation through
//! `lookupOrWarmCompilationCache`) installs tier3 entry points with
//! no GC statepoints, and the AOT code generator has no GC support.
//! Before this phase the route would install a GC module silently;
//! now it refuses it by name (`error.GcModuleRefusedByAotCache`)
//! before any cached artifact is loaded or compiled, while plain
//! modules keep the previous warm-then-hit behavior.
//!
//! The streaming baseline compiles pure i32 leaf functions with no
//! frame at all, so it can never publish GC roots. Its eligibility
//! is a chain of two gates (the signature predicate and the
//! streaming compiler's opcode subset); the guard tests below pin
//! both gates: if eligibility ever widens to calls, GC allocation
//! or wider signatures, these tests break and GC roots for the
//! streaming path must be designed before they are re-enabled.
//!
//! Registration scale: production registration funnels through
//! `jit_registration.registerBatch` (one RLE recompression per
//! function). The single-site heap entry point now delegates to the
//! same batch path; the equivalence test pins that both entry
//! points leave identical tables and RLE indexes behind.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

// (module (type $s (struct (field i32 (mut))))
//         (type $f (func (result i32)))
//         (func (type $f) (local (ref null $s))
//           i32.const 42 struct.new $s local.set 0
//           local.get 0 struct.get $s 0)
//         (export "run" (func 0)))
const GC_WASM = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x09, 0x02, 0x5F, 0x01, 0x7F, 0x01, 0x60,
    0x00, 0x01, 0x7F, 0x03, 0x02, 0x01, 0x01, 0x07,
    0x07, 0x01, 0x03, 0x72, 0x75, 0x6E, 0x00, 0x00,
    0x0A, 0x14, 0x01, 0x12, 0x01, 0x01, 0x64, 0x00,
    0x41, 0x2A, 0xFB, 0x00, 0x00, 0x21, 0x00, 0x20,
    0x00, 0xFB, 0x02, 0x00, 0x00, 0x0B,
};

// (module (func (export-less) (param i32) (result i32)
//   local.get 0 i32.const 5 i32.add))
const PLAIN_WASM = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
    0x03, 0x02, 0x01, 0x00, 0x0A, 0x09, 0x01, 0x07,
    0x00, 0x20, 0x00, 0x41, 0x05, 0x6A, 0x0B,
};

test "GCF34 - zaot installation route refuses a GC module by name" {
    if (comptime builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding) return;
    const allocator = std.testing.allocator;

    var dec = zygos.decoder.Decoder.init(&GC_WASM);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    const cache_dir = ".zygos_f34_cache_gc";
    defer std.Io.Dir.cwd().deleteTree(std.Options.debug_io, cache_dir) catch {};
    var cache = try zygos.aot.CompilationCache.init(allocator, cache_dir);
    defer cache.deinit();
    const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(0x34));

    const disp = try zygos.jit.compileModuleJitExt(allocator, &mod, false, false);
    defer {
        disp.deinit();
        allocator.destroy(disp);
    }
    disp.attachCompilationCache(&cache, kp.secret_key.toBytes(), kp.public_key.toBytes());

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    // The refusal fires before any artifact is loaded or compiled:
    // no tier3 entry may be installed for the module's function.
    try std.testing.expectError(
        error.GcModuleRefusedByAotCache,
        disp.lookupOrWarmCompilationCache(&store, &GC_WASM),
    );
    for (disp.compiled_funcs.items) |f| {
        try std.testing.expect(f.tier != .tier3);
    }
    try std.testing.expectEqual(@as(usize, 0), disp.cached_aot_instances.items.len);
}

test "GCF34 - zaot installation route keeps plain modules on the warm-then-hit path" {
    if (comptime builtin.cpu.arch != .x86_64 or builtin.os.tag == .freestanding) return;
    const allocator = std.testing.allocator;

    var dec = zygos.decoder.Decoder.init(&PLAIN_WASM);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    const cache_dir = ".zygos_f34_cache_plain";
    defer std.Io.Dir.cwd().deleteTree(std.Options.debug_io, cache_dir) catch {};
    var cache = try zygos.aot.CompilationCache.init(allocator, cache_dir);
    defer cache.deinit();
    const kp = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(@splat(0x35));

    const disp = try zygos.jit.compileModuleJitExt(allocator, &mod, false, false);
    defer {
        disp.deinit();
        allocator.destroy(disp);
    }
    disp.attachCompilationCache(&cache, kp.secret_key.toBytes(), kp.public_key.toBytes());

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    // Current behavior, unchanged by the refusal: the first call
    // compiles and warms the disk cache (miss), the second hits it.
    const first_hit = try disp.lookupOrWarmCompilationCache(&store, &PLAIN_WASM);
    try std.testing.expect(!first_hit);
    const second_hit = try disp.lookupOrWarmCompilationCache(&store, &PLAIN_WASM);
    try std.testing.expect(second_hit);
}

// ---------------------------------------------------------------------
// Streaming eligibility guard (Unit 2). The streaming baseline emits
// frameless code for pure i32 leaves: it cannot publish GC roots, so
// no function it accepts may contain a call or a GC operation. These
// tests pin the two gates that keep it that way (the signature
// predicate in baseline.zig and the streaming compiler's opcode
// subset). If a case below ever flips, eligibility has widened and
// GC roots for the streaming path must be designed first.
// ---------------------------------------------------------------------

const StreamingCase = struct {
    params: []const zygos.types.ValType,
    results: []const zygos.types.ValType,
    locals: []const zygos.module.Locals = &.{},
    code: []const u8,
    accepted: bool,
};

fn streamingCaseAccepted(allocator: std.mem.Allocator, case: StreamingCase) !bool {
    const ft = zygos.types.FuncType{ .params = case.params, .results = case.results };
    const body = zygos.module.FuncBody{ .locals = @constCast(case.locals), .code = case.code };
    const streamed = try zygos.jit_baseline.tryCompileStreamingBaseline(allocator, ft, body);
    if (streamed) |s| {
        allocator.free(s.code);
        return true;
    }
    return false;
}

test "GCF34 - streaming guard: accepted bodies are pure i32 leaves (no call, no GC op)" {
    if (comptime builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) return;
    const allocator = std.testing.allocator;

    const cases = [_]StreamingCase{
        // Positive controls: the shapes the streaming path exists for.
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{ 0x20, 0x00, 0x41, 0x20, 0x6A, 0x0B }, .accepted = true }, // local.get 0; i32.const 32; i32.add; end
        .{ .params = &.{ .i32, .i32 }, .results = &.{.i32}, .code = &.{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B }, .accepted = true }, // local.get 0; local.get 1; i32.add; end
        // Calls can suspend the frame: never eligible.
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{ 0x10, 0x00, 0x0B }, .accepted = false }, // call 0; end
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{ 0x11, 0x00, 0x00, 0x0B }, .accepted = false }, // call_indirect; end
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{ 0x20, 0x00, 0x10, 0x00, 0x6A, 0x0B }, .accepted = false }, // local.get 0; call 0; i32.add; end
        // GC operations allocate or touch heap objects: never eligible.
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{ 0xFB, 0x00, 0x00, 0x0B }, .accepted = false }, // struct.new 0; end
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{ 0xFB, 0x06, 0x00, 0x0B }, .accepted = false }, // array.new 0; end
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{ 0xFB, 0x02, 0x00, 0x00, 0x0B }, .accepted = false }, // struct.get 0 0; end
    };

    for (cases) |case| {
        try std.testing.expectEqual(case.accepted, try streamingCaseAccepted(allocator, case));
    }
}

test "GCF34 - streaming guard: wider signatures and declared locals stay ineligible" {
    if (comptime builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) return;
    const allocator = std.testing.allocator;

    const leaf_body = [_]u8{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B }; // local.get 0; local.get 1; i32.add; end
    const cases = [_]StreamingCase{
        // A declared local (even i32) leaves the leaf subset.
        .{ .params = &.{ .i32, .i32 }, .results = &.{.i32}, .locals = &.{.{ .count = 1, .type = .i32 }}, .code = &leaf_body, .accepted = false },
        // A heap-typed local is a GC root the streaming frame cannot hold.
        .{ .params = &.{ .i32, .i32 }, .results = &.{.i32}, .locals = &.{.{ .count = 1, .type = .structref }}, .code = &leaf_body, .accepted = false },
        // More than two params.
        .{ .params = &.{ .i32, .i32, .i32 }, .results = &.{.i32}, .code = &leaf_body, .accepted = false },
        // A non-i32 param.
        .{ .params = &.{.f32}, .results = &.{.i32}, .code = &leaf_body, .accepted = false },
        // A GC reference param.
        .{ .params = &.{.structref}, .results = &.{.i32}, .code = &leaf_body, .accepted = false },
        // Result must be exactly one i32.
        .{ .params = &.{.i32}, .results = &.{.i64}, .code = &leaf_body, .accepted = false },
        .{ .params = &.{.i32}, .results = &.{ .i32, .i32 }, .code = &leaf_body, .accepted = false },
        .{ .params = &.{.i32}, .results = &.{}, .code = &leaf_body, .accepted = false },
        // Empty body.
        .{ .params = &.{.i32}, .results = &.{.i32}, .code = &.{}, .accepted = false },
    };

    for (cases) |case| {
        try std.testing.expectEqual(case.accepted, try streamingCaseAccepted(allocator, case));
    }
}

// ---------------------------------------------------------------------
// Registration scale (Unit 3). The conference over the tree found
// exactly one per-site registration path left outside the batch:
// GcHeap.registerJitStatepoint recorded one site and recompressed
// the RLE table per call. It now delegates to registerBatch, so a
// single registration implementation remains. This test pins the
// equivalence: both entry points leave the same table contents
// (ids, absolute offsets, per-site roots including the shared-list
// fallback) and a working RLE index.
// ---------------------------------------------------------------------

test "GCF34 - single-site registration funnels through the batch path with identical results" {
    const allocator = std.testing.allocator;
    var store_a = zygos.vm.Store.init(allocator);
    defer store_a.deinit();
    var store_b = zygos.vm.Store.init(allocator);
    defer store_b.deinit();

    const gc_sp = zygos.gc.gc_statepoints;
    const own_roots = [_]gc_sp.GcRootLocation{
        .{ .kind = .stack_slot, .index = 8 },
    };
    const reg_roots = [_]gc_sp.GcRootLocation{
        .{ .kind = .register, .index = 3 },
        .{ .kind = .stack_slot, .index = 24 },
    };
    const shared_roots = [_]gc_sp.GcRootLocation{
        .{ .kind = .stack_slot, .index = 16 },
    };
    const sites = [_]gc_sp.GcStatepointSite{
        .{ .id = 9301, .code_offset = 16, .roots = &own_roots },
        .{ .id = 9302, .code_offset = 32 },
        .{ .id = 9303, .code_offset = 48, .roots = &reg_roots },
    };

    try zygos.gc.jit_registration.registerBatch(&store_a.gc_heap, &sites, 64, &shared_roots);
    try store_b.gc_heap.registerJitStatepoint(9301, 64 + 16, &own_roots);
    try store_b.gc_heap.registerJitStatepoint(9302, 64 + 32, &shared_roots);
    try store_b.gc_heap.registerJitStatepoint(9303, 64 + 48, &reg_roots);

    const table_a = store_a.gc_heap.jit_statepoints.?;
    const table_b = store_b.gc_heap.jit_statepoints.?;
    try std.testing.expectEqual(table_a.statepoints.items.len, table_b.statepoints.items.len);
    try std.testing.expectEqual(@as(usize, 3), table_a.statepoints.items.len);
    for (sites) |site| {
        const a = table_a.findStatepointById(site.id).?;
        const b = table_b.findStatepointById(site.id).?;
        try std.testing.expectEqual(@as(usize, 64) + site.code_offset, a.code_offset);
        try std.testing.expectEqual(a.code_offset, b.code_offset);
        try std.testing.expectEqual(a.gc_roots.items.len, b.gc_roots.items.len);
        for (a.gc_roots.items, b.gc_roots.items) |ra, rb| {
            try std.testing.expectEqual(ra.kind, rb.kind);
            try std.testing.expectEqual(ra.index, rb.index);
        }
    }
    // The site without its own list took the shared list on the
    // batch side and the explicit list on the single-site side.
    try std.testing.expectEqual(@as(usize, 1), table_a.findStatepointById(9302).?.countRoots());
    try std.testing.expectEqual(@as(usize, 2), table_a.findStatepointById(9303).?.countRoots());

    const rle_a = store_a.gc_heap.jit_rle_table.?;
    const rle_b = store_b.gc_heap.jit_rle_table.?;
    for (sites) |site| {
        try std.testing.expect(rle_a.findById(site.id) != null);
        try std.testing.expect(rle_b.findById(site.id) != null);
    }
}
