// Fault injection driver: runs one engine surface per process under
// a failing allocator and prints a single verdict line. The driver is
// the engine half of the fault injection instrument
// (scripts/run_fault_injection.sh sweeps it); each run executes one
// surface at one allocation failure point in a fresh process, so a
// crash at one point cannot hide the points after it.
//
// Modes:
//   count <surface>        clean pass: print the allocation total
//   point <surface> <n> [debug]
//                          fail allocation n (for execute, the n-th
//                          allocation of the invocation phase) and
//                          print the verdict: graceful (error
//                          propagated, state restored, nothing
//                          leaked), swallowed (a failure occurred and
//                          the surface still reported success),
//                          residue (a state check failed) or leak
//                          (the backing allocator reports a leak).
//                          The debug argument (implied by count) adds
//                          FI DEBUG lines naming the failing stage.
//
// The backing allocator is a DebugAllocator, so a double free aborts
// the process and a leak is reported at exit; the sweep records a
// missing verdict line as a crash. Fixture construction uses the
// page allocator, outside the counted sequence: the failing
// allocator sees only the surface's own allocations. Surfaces:
// parse, instantiate, jit, aot, snapshot, execute, wasi, component.
// MOD_A and CORE_ADD_MODULE are copied verbatim from
// tests/oom_teardown_test.zig and the bridge tests in
// src/component/bridge.zig; the grow and WASI fixtures are assembled
// by the byte builder below.

const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const component = zygos.component;
const ComponentInstance = zygos.component_model.ComponentInstance;

const Surface = enum { parse, instantiate, jit, aot, snapshot, execute, wasi, component };

const Outcome = enum { ok, err };

const SurfResult = struct {
    outcome: Outcome,
    residue: bool = false,
    phase_total: ?usize = null,
};

// Fixtures

// Module A of tests/oom_teardown_test.zig, verbatim: types, functions,
// table, memory, globals, exports, active element and data segments.
const MOD_A = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x13, 0x04, 0x60,
    0x00, 0x00, 0x60, 0x03, 0x7f, 0x7e, 0x7d, 0x01, 0x7f, 0x60, 0x01, 0x7f,
    0x00, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x04, 0x03, 0x01, 0x00, 0x03, 0x04,
    0x04, 0x01, 0x70, 0x00, 0x04, 0x05, 0x04, 0x01, 0x01, 0x02, 0x0a, 0x06,
    0x0b, 0x02, 0x7f, 0x00, 0x41, 0x2a, 0x0b, 0x70, 0x00, 0xd2, 0x00, 0x0b,
    0x07, 0x17, 0x04, 0x02, 0x66, 0x30, 0x00, 0x00, 0x03, 0x6d, 0x65, 0x6d,
    0x02, 0x00, 0x03, 0x74, 0x61, 0x62, 0x03, 0x00, 0x02, 0x67, 0x30, 0x01,
    0x00, 0x09, 0x08, 0x01, 0x00, 0x41, 0x00, 0x0b, 0x02, 0x00, 0x01, 0x0a,
    0x13, 0x03, 0x08, 0x02, 0x01, 0x7f, 0x02, 0x7e, 0x20, 0x00, 0x0b, 0x03,
    0x00, 0x01, 0x0b, 0x04, 0x00, 0x41, 0x07, 0x0b, 0x0b, 0x11, 0x01, 0x00,
    0x41, 0x00, 0x0b, 0x0b, 0x68, 0x65, 0x6c, 0x6c, 0x6f, 0x2d, 0x7a, 0x79,
    0x67, 0x6f, 0x73,
};

// The core add module of src/component/bridge.zig tests, verbatim.
const CORE_ADD_MODULE = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x07, 0x01, 0x60,
    0x02, 0x7f, 0x7f, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01,
    0x03, 0x61, 0x64, 0x64, 0x00, 0x00, 0x0a, 0x09, 0x01, 0x07, 0x00, 0x20,
    0x00, 0x20, 0x01, 0x6a, 0x0b,
};

// The add/sub module of tests/aot_bench_test.zig, verbatim.
const MOD_ADD = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x07, 0x01, 0x60,
    0x02, 0x7E, 0x7E, 0x01, 0x7E, 0x03, 0x03, 0x02, 0x00, 0x00, 0x07, 0x0D,
    0x02, 0x03, 0x61, 0x64, 0x64, 0x00, 0x00, 0x03, 0x73, 0x75, 0x62, 0x00,
    0x01, 0x0A, 0x11, 0x02, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x7C, 0x0B,
    0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x7D, 0x0B,
};

// Byte builder (same shape as tests/oom_fuzz.zig)

const Builder = struct {
    buf: std.ArrayList(u8) = .empty,

    fn deinit(self: *Builder, allocator: std.mem.Allocator) void {
        self.buf.deinit(allocator);
    }
    fn byte(self: *Builder, allocator: std.mem.Allocator, b: u8) !void {
        try self.buf.append(allocator, b);
    }
    fn bytes(self: *Builder, allocator: std.mem.Allocator, bs: []const u8) !void {
        try self.buf.appendSlice(allocator, bs);
    }
    fn uleb(self: *Builder, allocator: std.mem.Allocator, val: u64) !void {
        var v = val;
        while (true) {
            const b: u8 = @intCast(v & 0x7f);
            v >>= 7;
            try self.byte(allocator, if (v != 0) b | 0x80 else b);
            if (v == 0) break;
        }
    }
    fn name(self: *Builder, allocator: std.mem.Allocator, s: []const u8) !void {
        try self.uleb(allocator, s.len);
        try self.bytes(allocator, s);
    }
    fn section(self: *Builder, allocator: std.mem.Allocator, id: u8, payload: *const Builder) !void {
        try self.byte(allocator, id);
        try self.uleb(allocator, payload.buf.items.len);
        try self.bytes(allocator, payload.buf.items);
    }
    fn body(self: *Builder, allocator: std.mem.Allocator, code: []const u8) !void {
        var b = Builder{};
        defer b.deinit(allocator);
        try b.byte(allocator, 0); // no local declarations
        try b.bytes(allocator, code);
        try self.uleb(allocator, b.buf.items.len);
        try self.bytes(allocator, b.buf.items);
    }
};

// One memory (1 page), one funcref table (1 slot), and exports
// "gm" (memory.grow by 1), "gt" (table.grow by 1), "poke" (store the
// argument at address 0 and load it back) and "size" (memory.size).
fn buildGrowModule(allocator: std.mem.Allocator) ![]u8 {
    var mod = Builder{};
    defer mod.deinit(allocator);
    try mod.bytes(allocator, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, 2);
        try s.bytes(allocator, &.{ 0x60, 0x00, 0x01, 0x7f }); // () -> i32
        try s.bytes(allocator, &.{ 0x60, 0x01, 0x7f, 0x01, 0x7f }); // (i32) -> i32
        try mod.section(allocator, 1, &s);
    }
    {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, 4);
        try s.bytes(allocator, &.{ 0, 0, 1, 0 });
        try mod.section(allocator, 3, &s);
    }
    {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, 1);
        try s.bytes(allocator, &.{ 0x70, 0x00, 0x01 }); // funcref, min 1
        try mod.section(allocator, 4, &s);
    }
    {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, 1);
        try s.bytes(allocator, &.{ 0x00, 0x01 }); // limits: min 1
        try mod.section(allocator, 5, &s);
    }
    {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, 5);
        try s.name(allocator, "gm");
        try s.bytes(allocator, &.{ 0x00, 0x00 });
        try s.name(allocator, "gt");
        try s.bytes(allocator, &.{ 0x00, 0x01 });
        try s.name(allocator, "poke");
        try s.bytes(allocator, &.{ 0x00, 0x02 });
        try s.name(allocator, "size");
        try s.bytes(allocator, &.{ 0x00, 0x03 });
        try s.name(allocator, "mem");
        try s.bytes(allocator, &.{ 0x02, 0x00 });
        try mod.section(allocator, 7, &s);
    }
    {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, 4);
        // i32.const 1; memory.grow 0; end
        try s.body(allocator, &.{ 0x41, 0x01, 0x40, 0x00, 0x0b });
        // ref.null func; i32.const 1; table.grow 0; end
        try s.body(allocator, &.{ 0xd0, 0x70, 0x41, 0x01, 0xfc, 0x0f, 0x00, 0x0b });
        // i32.const 0; local.get 0; i32.store; i32.const 0; i32.load; end
        try s.body(allocator, &.{ 0x41, 0x00, 0x20, 0x00, 0x36, 0x02, 0x00, 0x41, 0x00, 0x28, 0x02, 0x00, 0x0b });
        // memory.size 0; end
        try s.body(allocator, &.{ 0x3f, 0x00, 0x0b });
        try mod.section(allocator, 10, &s);
    }
    return mod.buf.toOwnedSlice(allocator);
}

// A guest importing clock_time_get, random_get and args_sizes_get
// from wasi_snapshot_preview1, with an exported "run" that calls all
// three and returns the sum of their errno codes (0 on success).
fn buildWasiModule(allocator: std.mem.Allocator) ![]u8 {
    var mod = Builder{};
    defer mod.deinit(allocator);
    try mod.bytes(allocator, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });
    {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, 3);
        try s.bytes(allocator, &.{ 0x60, 0x03, 0x7f, 0x7e, 0x7f, 0x01, 0x7f }); // (i32,i64,i32) -> i32
        try s.bytes(allocator, &.{ 0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f }); // (i32,i32) -> i32
        try s.bytes(allocator, &.{ 0x60, 0x00, 0x01, 0x7f }); // () -> i32
        try mod.section(allocator, 1, &s);
    }
    {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, 3);
        try s.name(allocator, "wasi_snapshot_preview1");
        try s.name(allocator, "clock_time_get");
        try s.bytes(allocator, &.{ 0x00, 0x00 });
        try s.name(allocator, "wasi_snapshot_preview1");
        try s.name(allocator, "random_get");
        try s.bytes(allocator, &.{ 0x00, 0x01 });
        try s.name(allocator, "wasi_snapshot_preview1");
        try s.name(allocator, "args_sizes_get");
        try s.bytes(allocator, &.{ 0x00, 0x01 });
        try mod.section(allocator, 2, &s);
    }
    {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, 1);
        try s.uleb(allocator, 2);
        try mod.section(allocator, 3, &s);
    }
    {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, 1);
        try s.bytes(allocator, &.{ 0x00, 0x01 });
        try mod.section(allocator, 5, &s);
    }
    {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, 2);
        try s.name(allocator, "memory");
        try s.bytes(allocator, &.{ 0x02, 0x00 });
        try s.name(allocator, "run");
        try s.bytes(allocator, &.{ 0x00, 0x03 });
        try mod.section(allocator, 7, &s);
    }
    {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, 1);
        // clock_time_get(0, 1, 0); random_get(16, 8);
        // args_sizes_get(24, 28); i32.add; i32.add; end
        try s.body(allocator, &.{
            0x41, 0x00, 0x42, 0x01, 0x41, 0x00, 0x10, 0x00,
            0x41, 0x10, 0x41, 0x08, 0x10, 0x01, 0x41, 0x18,
            0x41, 0x1c, 0x10, 0x02, 0x6a, 0x6a, 0x0b,
        });
        try mod.section(allocator, 10, &s);
    }
    return mod.buf.toOwnedSlice(allocator);
}

// Harness and store census (same census as tests/oom_fuzz.zig)

const Harness = struct {
    dba: std.heap.DebugAllocator(.{}) = .init,
    failing: std.testing.FailingAllocator = undefined,

    fn init(self: *Harness) void {
        self.failing = std.testing.FailingAllocator.init(self.dba.allocator(), .{});
    }
    fn alloc(self: *Harness) std.mem.Allocator {
        return self.failing.allocator();
    }
    fn leaked(self: *Harness) bool {
        return self.dba.deinit() == .leak;
    }
};

const Census = struct {
    funcs: usize,
    tables: usize,
    mems: usize,
    globals: usize,
    tags: usize,
    retired: usize,
};

fn censusOf(store: *const vm.Store) Census {
    return .{
        .funcs = store.funcs.items.len,
        .tables = store.tables.items.len,
        .mems = store.mems.items.len,
        .globals = store.globals.items.len,
        .tags = store.tags.items.len,
        .retired = store.retired_instances.items.len,
    };
}

fn sameCensus(a: Census, b: Census) bool {
    return a.funcs == b.funcs and a.tables == b.tables and a.mems == b.mems and
        a.globals == b.globals and a.tags == b.tags and a.retired == b.retired;
}

// Set by count mode (or the debug argument): surfaces print the
// differing census fields and failing stages as FI DEBUG lines.
var debug_mode: bool = false;

fn en(r: anytype) []const u8 {
    return if (r) |_| "ok" else |e| @errorName(e);
}

fn debugCensus(tag: []const u8, before: Census, after: Census) void {
    if (!debug_mode or sameCensus(before, after)) return;
    std.debug.print("FI DEBUG {s} census before=({d},{d},{d},{d},{d},{d}) after=({d},{d},{d},{d},{d},{d})\n", .{
        tag,
        before.funcs,
        before.tables,
        before.mems,
        before.globals,
        before.tags,
        before.retired,
        after.funcs,
        after.tables,
        after.mems,
        after.globals,
        after.tags,
        after.retired,
    });
}

// Surfaces

fn surfParse(alloc: std.mem.Allocator) SurfResult {
    var mod = zygos.parseAndValidate(alloc, &MOD_A) catch return .{ .outcome = .err };
    mod.deinit();
    return .{ .outcome = .ok };
}

fn surfInstantiate(alloc: std.mem.Allocator) SurfResult {
    var store = vm.Store.init(alloc);
    var linker = vm.Linker.init(alloc);
    var dec = zygos.Decoder.init(&MOD_A);
    var mod = dec.decode(alloc) catch {
        store.deinit();
        linker.deinit();
        return .{ .outcome = .err };
    };
    const before = censusOf(&store);
    const inst = vm.instantiate(alloc, &store, &mod, &linker) catch {
        const restored = sameCensus(before, censusOf(&store));
        mod.deinit();
        store.deinit();
        linker.deinit();
        return .{ .outcome = .err, .residue = !restored };
    };
    inst.deinit();
    mod.deinit();
    store.deinit();
    linker.deinit();
    return .{ .outcome = .ok };
}

fn surfJit(alloc: std.mem.Allocator) SurfResult {
    var mod = zygos.parseAndValidate(alloc, &MOD_A) catch return .{ .outcome = .err };
    var store = vm.Store.init(alloc);
    var linker = vm.Linker.init(alloc);
    const before = censusOf(&store);
    const inst = vm.instantiate(alloc, &store, &mod, &linker) catch {
        const restored = sameCensus(before, censusOf(&store));
        mod.deinit();
        store.deinit();
        linker.deinit();
        return .{ .outcome = .err, .residue = !restored };
    };
    store.active_instance = inst;
    const disp = zygos.jit.impl.compileModuleJit(alloc, &mod, false) catch {
        inst.deinit();
        mod.deinit();
        store.deinit();
        linker.deinit();
        return .{ .outcome = .err };
    };
    disp.attachToStore(&store);
    var results = [_]zygos.Value{.{ .i32 = 0 }};
    const args = [_]zygos.Value{ .{ .i32 = 10 }, .{ .i64 = 20 }, .{ .f32 = 0.5 } };
    const invoked = inst.invokeFunctionIdx(0, &args, &results);
    disp.detachFromStore(&store);
    if (disp.decRef()) {
        disp.deinit();
        alloc.destroy(disp);
    }
    inst.deinit();
    // No census check on the success path: Instance.deinit leaves the
    // store's entity entries in place (they are reclaimed by
    // Store.deinit, which the leak check covers); the census rollback
    // contract applies to the instantiate failure path, checked above.
    mod.deinit();
    store.deinit();
    linker.deinit();
    if (invoked) |_| {
        return .{ .outcome = .ok };
    } else |_| {
        return .{ .outcome = .err };
    }
}

fn surfAot(alloc: std.mem.Allocator) SurfResult {
    var dec = zygos.Decoder.init(&MOD_ADD);
    var mod = dec.decode(alloc) catch return .{ .outcome = .err };
    defer mod.deinit();
    var compiler = zygos.aot.AotCompiler.init(alloc);
    var aot_inst = compiler.compile(&mod) catch return .{ .outcome = .err };
    defer aot_inst.deinit();
    const sum = aot_inst.invoke(0, &[_]i64{ 100, 42 }) catch return .{ .outcome = .err };
    if (sum != 142) return .{ .outcome = .err, .residue = true };
    return .{ .outcome = .ok };
}

fn surfSnapshot(alloc: std.mem.Allocator) SurfResult {
    var store = vm.Store.init(alloc);
    var linker = vm.Linker.init(alloc);
    var dec = zygos.Decoder.init(&MOD_A);
    var mod = dec.decode(alloc) catch {
        store.deinit();
        linker.deinit();
        return .{ .outcome = .err };
    };
    const before = censusOf(&store);
    const inst = vm.instantiate(alloc, &store, &mod, &linker) catch {
        const restored = sameCensus(before, censusOf(&store));
        mod.deinit();
        store.deinit();
        linker.deinit();
        return .{ .outcome = .err, .residue = !restored };
    };
    const Snapshot = vm.snapshot.Snapshot;
    const snap = Snapshot.create(alloc, &store, inst) catch {
        inst.deinit();
        mod.deinit();
        store.deinit();
        linker.deinit();
        return .{ .outcome = .err };
    };
    var aw: std.Io.Writer.Allocating = .init(alloc);
    const ser = snap.serialize(&aw.writer);
    if (ser) |_| {} else |_| {
        aw.deinit();
        snap.deinit();
        inst.deinit();
        mod.deinit();
        store.deinit();
        linker.deinit();
        return .{ .outcome = .err };
    }
    const snap2 = Snapshot.deserialize(alloc, aw.written()) catch {
        aw.deinit();
        snap.deinit();
        inst.deinit();
        mod.deinit();
        store.deinit();
        linker.deinit();
        return .{ .outcome = .err };
    };
    const img1 = snap.memoryImage();
    const img2 = snap2.memoryImage();
    const img_eq = if (img1 == null and img2 == null)
        true
    else if (img1 != null and img2 != null)
        std.mem.eql(u8, img1.?, img2.?)
    else
        false;
    if (debug_mode) {
        std.debug.print("FI DEBUG snapshot img1={?d} img2={?d} eq={}\n", .{
            if (img1) |i| i.len else null,
            if (img2) |i| i.len else null,
            img_eq,
        });
    }
    snap2.deinit();
    aw.deinit();
    snap.deinit();
    inst.deinit();
    // Success-path residue is the image round trip only; see surfJit
    // for why the census is not compared after a successful
    // instantiate + deinit.
    mod.deinit();
    store.deinit();
    linker.deinit();
    return .{ .outcome = .ok, .residue = !img_eq };
}

fn surfExecute(h: *Harness, point: ?usize) SurfResult {
    const alloc = h.alloc();
    const pa = std.heap.page_allocator;
    // The invocation phase is the surface: instantiation runs with
    // failures off, then the failure index is rebased onto the first
    // allocation of the invocation phase.
    h.failing.fail_index = std.math.maxInt(usize);
    const bytes = buildGrowModule(pa) catch return .{ .outcome = .err };
    defer pa.free(bytes);
    var store = vm.Store.init(alloc);
    var linker = vm.Linker.init(alloc);
    var dec = zygos.Decoder.init(bytes);
    var mod = dec.decode(alloc) catch {
        store.deinit();
        linker.deinit();
        return .{ .outcome = .err };
    };
    const inst = vm.instantiate(alloc, &store, &mod, &linker) catch {
        mod.deinit();
        store.deinit();
        linker.deinit();
        return .{ .outcome = .err };
    };
    const base = h.failing.alloc_index;
    if (point) |n| h.failing.fail_index = base + n;
    var res = [_]zygos.Value{.{ .i32 = 0 }};
    const gm = inst.invokeFunctionIdx(0, &.{}, &res);
    const gm_v = res[0].i32;
    const gt = inst.invokeFunctionIdx(1, &.{}, &res);
    const gt_v = res[0].i32;
    const pk = inst.invokeFunctionIdx(2, &.{.{ .i32 = 42 }}, &res);
    const pk_v = res[0].i32;
    const phase_total = h.failing.alloc_index - base;
    if (debug_mode) {
        std.debug.print("FI DEBUG execute gm=({s},{d}) gt=({s},{d}) pk=({s},{d}) phase={d}\n", .{ en(gm), gm_v, en(gt), gt_v, en(pk), pk_v, phase_total });
    }
    // Integrity check with failures off: memory must still answer, the
    // size must match the grows that reported success, and a fresh
    // store/load round trip must return what was written. A grow that
    // reported success pins the size exactly; a grow whose invoke
    // errored may still carry the completed instruction (its effect
    // stands when the failing allocation is a later host one, such
    // as result marshalling), so it accepts either size.
    h.failing.fail_index = std.math.maxInt(usize);
    var bad = false;
    var want_size: i32 = 1;
    var grow_may_have_committed = false;
    if (gm) |_| {
        if (gm_v != 1) bad = true;
        want_size = 2;
    } else |_| grow_may_have_committed = true;
    if (gt) |_| {} else |_| {}
    if (pk) |_| {
        if (pk_v != 42) bad = true;
    } else |_| {}
    const sz = inst.invokeFunctionIdx(3, &.{}, &res);
    const sz_v = res[0].i32;
    if (sz) |_| {
        if (grow_may_have_committed) {
            if (sz_v != 1 and sz_v != 2) bad = true;
        } else if (sz_v != want_size) bad = true;
    } else |_| bad = true;
    const pk2 = inst.invokeFunctionIdx(2, &.{.{ .i32 = 123 }}, &res);
    const pk2_v = res[0].i32;
    if (pk2) |_| {
        if (pk2_v != 123) bad = true;
    } else |_| bad = true;
    if (debug_mode) {
        std.debug.print("FI DEBUG execute check sz=({s},{d}) want={d} pk2=({s},{d}) bad={}\n", .{ en(sz), sz_v, want_size, en(pk2), pk2_v, bad });
    }
    inst.deinit();
    mod.deinit();
    store.deinit();
    linker.deinit();
    const failed = blk: {
        if (gm) |_| {} else |_| break :blk true;
        if (gt) |_| {} else |_| break :blk true;
        if (pk) |_| {} else |_| break :blk true;
        break :blk false;
    };
    return .{
        .outcome = if (failed) .err else .ok,
        .residue = bad,
        .phase_total = phase_total,
    };
}

fn surfWasi(alloc: std.mem.Allocator) SurfResult {
    const pa = std.heap.page_allocator;
    const bytes = buildWasiModule(pa) catch return .{ .outcome = .err };
    defer pa.free(bytes);
    var ctx = zygos.wasi.WasiContext.init(alloc) catch |err| {
        if (debug_mode) std.debug.print("FI DEBUG wasi ctx init: {s}\n", .{@errorName(err)});
        return .{ .outcome = .err };
    };
    defer ctx.deinit();
    var store = vm.Store.init(alloc);
    var linker = vm.Linker.init(alloc);
    store.wasi_ctx = &ctx;
    zygos.wasi.linkWasi(alloc, &store, &linker) catch |err| {
        if (debug_mode) std.debug.print("FI DEBUG wasi linkWasi: {s}\n", .{@errorName(err)});
        store.deinit();
        linker.deinit();
        return .{ .outcome = .err };
    };
    var dec = zygos.Decoder.init(bytes);
    var mod = dec.decode(alloc) catch |err| {
        if (debug_mode) std.debug.print("FI DEBUG wasi decode: {s}\n", .{@errorName(err)});
        store.deinit();
        linker.deinit();
        return .{ .outcome = .err };
    };
    const before = censusOf(&store);
    const inst = vm.instantiate(alloc, &store, &mod, &linker) catch |err| {
        if (debug_mode) std.debug.print("FI DEBUG wasi instantiate: {s}\n", .{@errorName(err)});
        const restored = sameCensus(before, censusOf(&store));
        mod.deinit();
        store.deinit();
        linker.deinit();
        return .{ .outcome = .err, .residue = !restored };
    };
    var res = [_]zygos.Value{.{ .i32 = -1 }};
    const ran = inst.invokeFunctionIdx(3, &.{}, &res);
    if (debug_mode) {
        if (ran) |_| {
            std.debug.print("FI DEBUG wasi run returned errno_sum={d}\n", .{res[0].i32});
        } else |err| {
            std.debug.print("FI DEBUG wasi run errored: {s}\n", .{@errorName(err)});
        }
    }
    inst.deinit();
    // Success-path residue: none beyond the leak check (see surfJit).
    mod.deinit();
    store.deinit();
    linker.deinit();
    if (ran) |_| {
        return .{ .outcome = if (res[0].i32 == 0) .ok else .err };
    } else |_| {
        return .{ .outcome = .err };
    }
}

// The component host, built in place in the caller's struct (the
// shape of the bridge tests in src/component/bridge.zig, with one
// deliberate difference: every ownership transfer into the component
// is tracked with a flag, because Component.deinit releases what the
// lists hold -- an errdefer left armed across a successful append
// would release the same allocation twice on a later failure).
const CompHost = struct {
    comp: component.Component,
    store: vm.Store,
    linker: vm.Linker,
    inst: ComponentInstance,

    fn deinit(self: *CompHost) void {
        self.inst.deinit();
        self.linker.deinit();
        self.store.deinit();
        self.comp.deinit();
    }
};

fn buildCompHostInto(host: *CompHost, alloc: std.mem.Allocator) !void {
    host.comp = component.Component.init(alloc);
    errdefer host.comp.deinit();

    var dec = zygos.Decoder.init(&CORE_ADD_MODULE);
    const mod = try alloc.create(zygos.Module);
    var mod_owned_by_comp = false;
    errdefer if (!mod_owned_by_comp) alloc.destroy(mod);
    mod.* = try dec.decode(alloc);
    errdefer if (!mod_owned_by_comp) mod.deinit();
    try host.comp.modules.append(alloc, mod);
    mod_owned_by_comp = true;

    const no_args = try alloc.alloc(component.ComponentInstanceArg, 0);
    var no_args_owned = false;
    errdefer if (!no_args_owned) alloc.free(no_args);
    try host.comp.instances.append(alloc, .{ .module_idx = 0, .args = no_args });
    no_args_owned = true;

    const core_name = try alloc.dupe(u8, "add");
    var core_name_owned = false;
    errdefer if (!core_name_owned) alloc.free(core_name);
    try host.comp.aliases.append(alloc, .{
        .sort = .core,
        .core_sort = .func,
        .target = .{ .export_of_core_instance = .{ .instance = 0, .name = core_name } },
    });
    core_name_owned = true;
    try host.comp.core_funcs.append(alloc, 0);
    try host.comp.funcs.append(alloc, .{ .lift = .{ .core_func_idx = 0, .type_idx = 0 } });

    const s32_t = component.ComponentType{ .primitive = .s32 };
    const param_refs = try alloc.alloc(component.ComponentTypeRef, 2);
    var param_refs_owned = false;
    errdefer if (!param_refs_owned) alloc.free(param_refs);
    param_refs[0] = .{ .direct = s32_t };
    param_refs[1] = .{ .direct = s32_t };
    const result_refs = try alloc.alloc(component.ComponentTypeRef, 1);
    var result_refs_owned = false;
    errdefer if (!result_refs_owned) alloc.free(result_refs);
    result_refs[0] = .{ .direct = s32_t };
    try host.comp.type_defs.append(alloc, .{ .func = .{ .params = param_refs, .results = result_refs } });
    param_refs_owned = true;
    result_refs_owned = true;

    const exp_name = try alloc.dupe(u8, "add");
    var exp_name_owned = false;
    errdefer if (!exp_name_owned) alloc.free(exp_name);
    try host.comp.exports.append(alloc, .{ .name = exp_name, .sort = .func, .index = 0 });
    exp_name_owned = true;

    host.store = vm.Store.init(alloc);
    errdefer host.store.deinit();
    host.linker = vm.Linker.init(alloc);
    errdefer host.linker.deinit();
    host.inst = try ComponentInstance.initFromComponent(alloc, &host.store, &host.comp, &host.linker);
}

fn surfComponent(alloc: std.mem.Allocator) SurfResult {
    var host: CompHost = undefined;
    buildCompHostInto(&host, alloc) catch return .{ .outcome = .err };
    defer host.deinit();
    component.bridge.registerComponentExports(&host.inst, &host.comp) catch return .{ .outcome = .err };
    const res = host.inst.invokeTyped("add", &.{
        .{ .primitive = .{ .s32 = 40 } },
        .{ .primitive = .{ .s32 = 2 } },
    }) catch return .{ .outcome = .err };
    defer {
        for (res) |v| v.deinit(alloc);
        alloc.free(res);
    }
    if (res.len != 1 or res[0].primitive.s32 != 42) return .{ .outcome = .err, .residue = true };
    return .{ .outcome = .ok };
}

// Entry point

fn runSurface(h: *Harness, surface: Surface, point: ?usize) SurfResult {
    const alloc = h.alloc();
    return switch (surface) {
        .parse => surfParse(alloc),
        .instantiate => surfInstantiate(alloc),
        .jit => surfJit(alloc),
        .aot => surfAot(alloc),
        .snapshot => surfSnapshot(alloc),
        .execute => surfExecute(h, point),
        .wasi => surfWasi(alloc),
        .component => surfComponent(alloc),
    };
}

pub fn main(init: std.process.Init) u8 {
    const args = init.minimal.args.toSlice(init.arena.allocator()) catch return 2;
    if (args.len < 3) {
        std.debug.print("usage: zygos_fault_injection_driver count|point <surface> [n]\n", .{});
        return 2;
    }
    const surface = std.meta.stringToEnum(Surface, args[2]) orelse {
        std.debug.print("unknown surface: {s}\n", .{args[2]});
        return 2;
    };
    if (std.mem.eql(u8, args[1], "count")) {
        debug_mode = true;
        var h: Harness = .{};
        h.init();
        h.failing.fail_index = std.math.maxInt(usize);
        const r = runSurface(&h, surface, null);
        const total = r.phase_total orelse h.failing.alloc_index;
        const leak = h.leaked();
        std.debug.print("FI COUNT surface={s} total={d} control={s} residue={} leak={}\n", .{
            @tagName(surface), total, @tagName(r.outcome), r.residue, leak,
        });
        return if (r.outcome == .ok and !r.residue and !leak) 0 else 2;
    }
    if (std.mem.eql(u8, args[1], "point")) {
        if (args.len < 4) return 2;
        if (args.len >= 5 and std.mem.eql(u8, args[4], "debug")) debug_mode = true;
        const n = std.fmt.parseInt(usize, args[3], 10) catch return 2;
        var h: Harness = .{};
        h.init();
        h.failing.fail_index = n;
        const r = runSurface(&h, surface, n);
        const induced = h.failing.has_induced_failure;
        const leak = h.leaked();
        const verdict: []const u8 = if (r.residue)
            "residue"
        else if (leak)
            "leak"
        else if (induced and r.outcome == .ok)
            "swallowed"
        else
            "graceful";
        std.debug.print("FI POINT surface={s} n={d} induced={} outcome={s} verdict={s}\n", .{
            @tagName(surface), n, induced, @tagName(r.outcome), verdict,
        });
        return if (std.mem.eql(u8, verdict, "graceful")) 0 else 3;
    }
    std.debug.print("unknown mode: {s}\n", .{args[1]});
    return 2;
}
