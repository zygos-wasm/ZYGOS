// OOM teardown sweep: decode -> instantiate -> teardown under a
// FailingAllocator, one failure point per child process. Every point
// must end clean: a graceful error or success, no panic (a double free
// under the safety-checked backing allocator aborts the child) and no
// leak (the test runner fails the child when the backing allocator
// reports one). A failed instantiation must also leave the store as
// it found it: the child compares the store's entity census from
// before the call with the census after a failed call and reports a
// residue failure when they differ. The driver test below spawns the
// child entry for every fixture and every failure point and collects
// the failures.
//
// Fixtures: A is a valid module (types, functions, table, memory,
// globals, exports, active element and data segments). B is A with an
// out-of-bounds active data segment, failing inside instantiation
// after the instance is retired. C is A with a start function that
// traps. D is A plus a tag section, covering the tag clone loop of
// instantiation.
const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;

const MOD_A = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x13, 0x04, 0x60, 0x00, 0x00, 0x60, 0x03, 0x7f, 0x7e, 0x7d, 0x01, 0x7f, 0x60, 0x01, 0x7f, 0x00, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x04, 0x03, 0x01, 0x00, 0x03, 0x04, 0x04, 0x01, 0x70, 0x00, 0x04, 0x05, 0x04, 0x01, 0x01, 0x02, 0x0a, 0x06, 0x0b, 0x02, 0x7f, 0x00, 0x41, 0x2a, 0x0b, 0x70, 0x00, 0xd2, 0x00, 0x0b, 0x07, 0x17, 0x04, 0x02, 0x66, 0x30, 0x00, 0x00, 0x03, 0x6d, 0x65, 0x6d, 0x02, 0x00, 0x03, 0x74, 0x61, 0x62, 0x03, 0x00, 0x02, 0x67, 0x30, 0x01, 0x00, 0x09, 0x08, 0x01, 0x00, 0x41, 0x00, 0x0b, 0x02, 0x00, 0x01, 0x0a, 0x13, 0x03, 0x08, 0x02, 0x01, 0x7f, 0x02, 0x7e, 0x20, 0x00, 0x0b, 0x03, 0x00, 0x01, 0x0b, 0x04, 0x00, 0x41, 0x07, 0x0b, 0x0b, 0x11, 0x01, 0x00, 0x41, 0x00, 0x0b, 0x0b, 0x68, 0x65, 0x6c, 0x6c, 0x6f, 0x2d, 0x7a, 0x79, 0x67, 0x6f, 0x73 };
const MOD_B = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x13, 0x04, 0x60, 0x00, 0x00, 0x60, 0x03, 0x7f, 0x7e, 0x7d, 0x01, 0x7f, 0x60, 0x01, 0x7f, 0x00, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x04, 0x03, 0x01, 0x00, 0x03, 0x04, 0x04, 0x01, 0x70, 0x00, 0x04, 0x05, 0x04, 0x01, 0x01, 0x02, 0x0a, 0x06, 0x0b, 0x02, 0x7f, 0x00, 0x41, 0x2a, 0x0b, 0x70, 0x00, 0xd2, 0x00, 0x0b, 0x07, 0x17, 0x04, 0x02, 0x66, 0x30, 0x00, 0x00, 0x03, 0x6d, 0x65, 0x6d, 0x02, 0x00, 0x03, 0x74, 0x61, 0x62, 0x03, 0x00, 0x02, 0x67, 0x30, 0x01, 0x00, 0x09, 0x08, 0x01, 0x00, 0x41, 0x00, 0x0b, 0x02, 0x00, 0x01, 0x0a, 0x13, 0x03, 0x08, 0x02, 0x01, 0x7f, 0x02, 0x7e, 0x20, 0x00, 0x0b, 0x03, 0x00, 0x01, 0x0b, 0x04, 0x00, 0x41, 0x07, 0x0b, 0x0b, 0x13, 0x01, 0x00, 0x41, 0xbf, 0x84, 0x3d, 0x0b, 0x0b, 0x68, 0x65, 0x6c, 0x6c, 0x6f, 0x2d, 0x7a, 0x79, 0x67, 0x6f, 0x73 };
const MOD_C = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x13, 0x04, 0x60, 0x00, 0x00, 0x60, 0x03, 0x7f, 0x7e, 0x7d, 0x01, 0x7f, 0x60, 0x01, 0x7f, 0x00, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x04, 0x03, 0x01, 0x00, 0x03, 0x04, 0x04, 0x01, 0x70, 0x00, 0x04, 0x05, 0x04, 0x01, 0x01, 0x02, 0x0a, 0x06, 0x0b, 0x02, 0x7f, 0x00, 0x41, 0x2a, 0x0b, 0x70, 0x00, 0xd2, 0x00, 0x0b, 0x07, 0x17, 0x04, 0x02, 0x66, 0x30, 0x00, 0x00, 0x03, 0x6d, 0x65, 0x6d, 0x02, 0x00, 0x03, 0x74, 0x61, 0x62, 0x03, 0x00, 0x02, 0x67, 0x30, 0x01, 0x00, 0x08, 0x01, 0x01, 0x09, 0x08, 0x01, 0x00, 0x41, 0x00, 0x0b, 0x02, 0x00, 0x01, 0x0a, 0x13, 0x03, 0x08, 0x02, 0x01, 0x7f, 0x02, 0x7e, 0x20, 0x00, 0x0b, 0x03, 0x00, 0x00, 0x0b, 0x04, 0x00, 0x41, 0x07, 0x0b, 0x0b, 0x11, 0x01, 0x00, 0x41, 0x00, 0x0b, 0x0b, 0x68, 0x65, 0x6c, 0x6c, 0x6f, 0x2d, 0x7a, 0x79, 0x67, 0x6f, 0x73 };
// Module A plus a tag section (id 13, order rank between memory and
// global in this decoder): one tag, attribute 0, of type 2. Type 2
// has a parameter and no results, the shape a tag type takes, and
// its clone owns a heap slice, which is what makes a double free of
// the clone observable under the sweep.
const MOD_D = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x13, 0x04, 0x60, 0x00, 0x00, 0x60, 0x03, 0x7f, 0x7e, 0x7d, 0x01, 0x7f, 0x60, 0x01, 0x7f, 0x00, 0x60, 0x00, 0x01, 0x7f, 0x03, 0x04, 0x03, 0x01, 0x00, 0x03, 0x04, 0x04, 0x01, 0x70, 0x00, 0x04, 0x05, 0x04, 0x01, 0x01, 0x02, 0x0a, 0x0d, 0x03, 0x01, 0x00, 0x02, 0x06, 0x0b, 0x02, 0x7f, 0x00, 0x41, 0x2a, 0x0b, 0x70, 0x00, 0xd2, 0x00, 0x0b, 0x07, 0x17, 0x04, 0x02, 0x66, 0x30, 0x00, 0x00, 0x03, 0x6d, 0x65, 0x6d, 0x02, 0x00, 0x03, 0x74, 0x61, 0x62, 0x03, 0x00, 0x02, 0x67, 0x30, 0x01, 0x00, 0x09, 0x08, 0x01, 0x00, 0x41, 0x00, 0x0b, 0x02, 0x00, 0x01, 0x0a, 0x13, 0x03, 0x08, 0x02, 0x01, 0x7f, 0x02, 0x7e, 0x20, 0x00, 0x0b, 0x03, 0x00, 0x01, 0x0b, 0x04, 0x00, 0x41, 0x07, 0x0b, 0x0b, 0x11, 0x01, 0x00, 0x41, 0x00, 0x0b, 0x0b, 0x68, 0x65, 0x6c, 0x6c, 0x6f, 0x2d, 0x7a, 0x79, 0x67, 0x6f, 0x73 };

// Module E imports one host function, defines one function that
// calls it and then traps, and starts that function. The host
// function instantiates module A into the same store, so when the
// start function traps, entities appended by code outside the outer
// instantiation sit above the outer call's own entities in the
// store's lists.
const MOD_E = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x02, 0x09, 0x01, 0x03, 0x65, 0x6e, 0x76, 0x01, 0x68, 0x00, 0x00, 0x03, 0x02, 0x01, 0x00, 0x08, 0x01, 0x01, 0x0a, 0x07, 0x01, 0x05, 0x00, 0x10, 0x00, 0x00, 0x0b };

// Module W defines and exports one table of one funcref slot and
// nothing else; the escape fixtures below import that table.
const MOD_W = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00, 0x01, 0x07, 0x05, 0x01, 0x01, 0x74, 0x01, 0x00 };

// Module F-seg imports W's table, defines one function and one
// memory, publishes its function into slot 0 of the imported table
// through an active element segment, and then fails in an active
// data segment whose offset is past the end of its memory.
const MOD_F_SEG = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x02, 0x09, 0x01, 0x01, 0x57, 0x01, 0x74, 0x01, 0x70, 0x00, 0x01, 0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01, 0x09, 0x07, 0x01, 0x00, 0x41, 0x00, 0x0b, 0x01, 0x00, 0x0a, 0x04, 0x01, 0x02, 0x00, 0x0b, 0x0b, 0x09, 0x01, 0x00, 0x41, 0xf0, 0xa2, 0x04, 0x0b, 0x01, 0xaa };

// Module F-start imports W's table, defines a writer function and
// a target function, and starts the writer, which stores the
// target's address into slot 0 of the imported table and then
// traps.
const MOD_F_START = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x02, 0x09, 0x01, 0x01, 0x57, 0x01, 0x74, 0x01, 0x70, 0x00, 0x01, 0x03, 0x03, 0x02, 0x00, 0x00, 0x07, 0x05, 0x01, 0x01, 0x67, 0x00, 0x01, 0x08, 0x01, 0x00, 0x0a, 0x0e, 0x02, 0x09, 0x00, 0x41, 0x00, 0xd2, 0x01, 0x26, 0x00, 0x00, 0x0b, 0x02, 0x00, 0x0b };

const NestedStash = struct {
    instance: ?*vm.Instance = null,
    module: ?zygos.Module = null,
};

fn nestedHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const zygos.Value, results: []zygos.Value) zygos.WasmError!void {
    _ = args;
    _ = results;
    const stash: *NestedStash = @ptrCast(@alignCast(userdata orelse return error.LinkError));
    var linker = vm.Linker.init(allocator);
    defer linker.deinit();
    var dec = zygos.Decoder.init(&MOD_A);
    var mod = try dec.decode(allocator);
    errdefer mod.deinit();
    const inst = try vm.instantiate(allocator, store, &mod, &linker);
    stash.module = mod;
    stash.instance = inst;
}

const Fixture = struct { name: []const u8, bytes: []const u8 };
const fixtures = [_]Fixture{
    .{ .name = "A", .bytes = &MOD_A },
    .{ .name = "B", .bytes = &MOD_B },
    .{ .name = "C", .bytes = &MOD_C },
    .{ .name = "D", .bytes = &MOD_D },
};

// Highest failure index swept per fixture. The full sequence performs
// well under this many allocations on every fixture, so the top of
// the range also covers the no-failure control run.
const max_fail_point = 110;

fn envOr(name: [:0]const u8) ?[]const u8 {
    const v = std.c.getenv(name) orelse return null;
    return std.mem.span(v);
}

const Outcome = enum { decode_error, instantiate_error, residue, ok };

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

fn runSequence(allocator: std.mem.Allocator, bytes: []const u8) Outcome {
    var store = vm.Store.init(allocator);
    var linker = vm.Linker.init(allocator);
    var dec = zygos.Decoder.init(bytes);
    var mod = dec.decode(allocator) catch {
        store.deinit();
        linker.deinit();
        return .decode_error;
    };
    const before = censusOf(&store);
    const inst = vm.instantiate(allocator, &store, &mod, &linker) catch {
        const after = censusOf(&store);
        const restored = sameCensus(before, after);
        if (!restored) {
            std.debug.print("RESIDUE funcs {d}->{d} tables {d}->{d} mems {d}->{d} globals {d}->{d} tags {d}->{d} retired {d}->{d}\n", .{
                before.funcs,   after.funcs,
                before.tables,  after.tables,
                before.mems,    after.mems,
                before.globals, after.globals,
                before.tags,    after.tags,
                before.retired, after.retired,
            });
        }
        mod.deinit();
        store.deinit();
        linker.deinit();
        return if (restored) .instantiate_error else .residue;
    };
    inst.deinit();
    mod.deinit();
    store.deinit();
    linker.deinit();
    return .ok;
}

// Child entry: runs exactly one failure point. In a normal run (no
// marker in the environment) this test returns at once; the driver
// below respawns this same binary with the marker set, and then this
// is the only test that does work. A double free panics under the
// safety-checked backing allocator and a leak fails this test in the
// child, so a clean point is exactly a child that exits zero.
test "oom sweep point" {
    if (envOr("ZYGOS_OOM_SWEEP_CHILD") == null) return;
    const backing = std.testing.allocator;
    const mod_env = envOr("PMOD") orelse "A";
    var bytes: []const u8 = &MOD_A;
    for (fixtures) |fx| {
        if (std.mem.eql(u8, mod_env, fx.name)) bytes = fx.bytes;
    }
    var failing = std.testing.FailingAllocator.init(backing, .{});
    if (envOr("FAIL_AT")) |fa| {
        failing.fail_index = std.fmt.parseInt(usize, fa, 10) catch 0;
    } else {
        failing.fail_index = std.math.maxInt(usize);
    }
    const outcome = runSequence(failing.allocator(), bytes);
    std.debug.print("SWEEP outcome={s} alloc_index={d} fail_index={d}\n", .{
        @tagName(outcome), failing.alloc_index, failing.fail_index,
    });
    try std.testing.expect(outcome != .residue);
}

test "oom sweep driver" {
    if (envOr("ZYGOS_OOM_SWEEP_CHILD") != null) return;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var io_threaded = zygos.module.initProcessIo(allocator);
    defer io_threaded.deinit();
    const io = io_threaded.io();

    const exe_path = try std.process.executablePathAlloc(io, allocator);
    var env_map = std.process.Environ.Map.init(allocator);
    try env_map.put("ZYGOS_OOM_SWEEP_CHILD", "1");

    var failures: usize = 0;
    for (fixtures) |fx| {
        try env_map.put("PMOD", fx.name);
        var point: usize = 0;
        while (point <= max_fail_point) : (point += 1) {
            var fa_buf: [16]u8 = undefined;
            const fa = try std.fmt.bufPrint(&fa_buf, "{d}", .{point});
            try env_map.put("FAIL_AT", fa);
            var child = try std.process.spawn(io, .{
                .argv = &.{exe_path},
                .environ_map = &env_map,
                .stdout = .ignore,
                .stderr = .inherit,
            });
            const term = try child.wait(io);
            if (!term.success()) {
                failures += 1;
                std.debug.print("OOM SWEEP FAILURE fixture={s} FAIL_AT={d} term={f}\n", .{ fx.name, point, term });
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), failures);
}

// The same census duty without failure injection: B fails inside the
// active segments and C traps in its start function, both after the
// instance attached its entities. After either failure the store
// census must equal the census from before the call; A and D are the
// success controls.
test "oom residue census" {
    if (envOr("ZYGOS_OOM_SWEEP_CHILD") != null) return;
    const allocator = std.testing.allocator;
    for (fixtures) |fx| {
        var store = vm.Store.init(allocator);
        defer store.deinit();
        var linker = vm.Linker.init(allocator);
        defer linker.deinit();
        var dec = zygos.Decoder.init(fx.bytes);
        var mod = try dec.decode(allocator);
        defer mod.deinit();
        const before = censusOf(&store);
        if (vm.instantiate(allocator, &store, &mod, &linker)) |inst| {
            inst.deinit();
        } else |_| {
            try std.testing.expect(sameCensus(before, censusOf(&store)));
        }
    }
}

// The fallback of the rollback: when the start function runs code
// that appends entities of its own (here a nested instantiation of
// A, driven by the imported host function), the failed outer
// instantiation must not remove the tail of the store's lists. Its
// own entities stay alive under the retired instance and the nested
// instance is untouched.
test "oom rollback fallback" {
    if (envOr("ZYGOS_OOM_SWEEP_CHILD") != null) return;
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();
    var linker = vm.Linker.init(allocator);
    defer linker.deinit();
    var stash = NestedStash{};
    const host_addr = try vm.createHostFunction(allocator, &store, .{ .params = &.{}, .results = &.{} }, nestedHostFn, &stash);
    try linker.define("env", "h", .{ .func = host_addr });
    var dec = zygos.Decoder.init(&MOD_E);
    var mod = try dec.decode(allocator);
    defer mod.deinit();
    const before = censusOf(&store);
    var failed = false;
    if (vm.instantiate(allocator, &store, &mod, &linker)) |inst| {
        inst.deinit();
    } else |_| {
        failed = true;
    }
    try std.testing.expect(failed);
    const after = censusOf(&store);
    try std.testing.expectEqual(before.funcs + 1 + 3, after.funcs);
    try std.testing.expectEqual(before.tables + 1, after.tables);
    try std.testing.expectEqual(before.mems + 1, after.mems);
    try std.testing.expectEqual(before.globals + 2, after.globals);
    try std.testing.expectEqual(before.tags, after.tags);
    try std.testing.expectEqual(before.retired + 1, after.retired);
    const nested = stash.instance orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 3), nested.func_addrs.len);
    nested.deinit();
    var nested_mod = stash.module orelse return error.TestUnexpectedResult;
    nested_mod.deinit();
}

// Shared setup for the escape tests: instantiate W into a fresh
// store and link its exported table under the name the fixtures
// import. Returns the store, the linker and W's instance; the
// caller deinits them in reverse order of dependence (instance,
// linker, store).
const EscapeSetup = struct {
    store: vm.Store,
    linker: vm.Linker,
    w_instance: *vm.Instance,
    w_module: zygos.Module,
};

fn escapeSetup(allocator: std.mem.Allocator) !EscapeSetup {
    var store = vm.Store.init(allocator);
    errdefer store.deinit();
    var linker = vm.Linker.init(allocator);
    errdefer linker.deinit();
    var dec = zygos.Decoder.init(&MOD_W);
    var mod = try dec.decode(allocator);
    errdefer mod.deinit();
    const w_inst = try vm.instantiate(allocator, &store, &mod, &linker);
    for (w_inst.exports) |exp| {
        if (std.mem.eql(u8, exp.name, "t")) {
            try linker.define("W", "t", exp.value);
        }
    }
    return .{ .store = store, .linker = linker, .w_instance = w_inst, .w_module = mod };
}

fn escapeTeardown(setup: *EscapeSetup) void {
    setup.w_instance.deinit();
    setup.w_module.deinit();
    setup.linker.deinit();
    setup.store.deinit();
}

// The escape guard for the segment phase: a failed instantiation
// whose active element segment already published its function into
// an imported table must not roll back. The published address has
// to keep resolving, so the entities stay alive under the retired
// instance even though nothing appended to the store meanwhile.
test "oom rollback escape via element segment" {
    if (envOr("ZYGOS_OOM_SWEEP_CHILD") != null) return;
    const allocator = std.testing.allocator;
    var setup = try escapeSetup(allocator);
    defer escapeTeardown(&setup);
    var dec = zygos.Decoder.init(&MOD_F_SEG);
    var mod = try dec.decode(allocator);
    defer mod.deinit();
    var failed = false;
    if (vm.instantiate(allocator, &setup.store, &mod, &setup.linker)) |inst| {
        inst.deinit();
    } else |_| {
        failed = true;
    }
    try std.testing.expect(failed);
    const after = censusOf(&setup.store);
    try std.testing.expectEqual(@as(usize, 1), after.funcs);
    try std.testing.expectEqual(@as(usize, 1), after.tables);
    try std.testing.expectEqual(@as(usize, 1), after.mems);
    try std.testing.expectEqual(@as(usize, 0), after.globals);
    try std.testing.expectEqual(@as(usize, 0), after.tags);
    try std.testing.expectEqual(@as(usize, 1), after.retired);
    try std.testing.expectEqual(@as(?u32, 0), setup.store.tables.items[0].elements[0]);
}

// The escape guard for the start phase: a failed instantiation
// whose start function already stored one of its function
// addresses into an imported table must not roll back either.
test "oom rollback escape via start function" {
    if (envOr("ZYGOS_OOM_SWEEP_CHILD") != null) return;
    const allocator = std.testing.allocator;
    var setup = try escapeSetup(allocator);
    defer escapeTeardown(&setup);
    var dec = zygos.Decoder.init(&MOD_F_START);
    var mod = try dec.decode(allocator);
    defer mod.deinit();
    var failed = false;
    if (vm.instantiate(allocator, &setup.store, &mod, &setup.linker)) |inst| {
        inst.deinit();
    } else |_| {
        failed = true;
    }
    try std.testing.expect(failed);
    const after = censusOf(&setup.store);
    try std.testing.expectEqual(@as(usize, 2), after.funcs);
    try std.testing.expectEqual(@as(usize, 1), after.tables);
    try std.testing.expectEqual(@as(usize, 0), after.mems);
    try std.testing.expectEqual(@as(usize, 0), after.globals);
    try std.testing.expectEqual(@as(usize, 0), after.tags);
    try std.testing.expectEqual(@as(usize, 1), after.retired);
    try std.testing.expectEqual(@as(?u32, 1), setup.store.tables.items[0].elements[0]);
}

// Quota accounting symmetry: a memory created through a
// QuotaAllocator is recorded exactly once while it lives, and
// destroying it returns the counter to the value it had before
// creation, in both backing modes. A virtual-backed memory never
// passes its bytes through the allocator, so init and grow record
// them through the manual registration and deinit subtracts them.
// A software-backed memory is a plain allocation through the same
// allocator, whose own accounting is the record. The test forces
// each mode in turn and asserts the branch it meant to exercise is
// the branch taken.
test "oom quota accounting symmetry" {
    if (envOr("ZYGOS_OOM_SWEEP_CHILD") != null) return;
    const backing = std.testing.allocator;
    const quota_max = 64 * 1024 * 1024;

    // Software-backed arm.
    vm.bounds_check.forceModeForTest(.software_explicit);
    var qa_sw = vm.QuotaAllocator.init(backing, quota_max);
    const sw_alloc = qa_sw.allocator();
    const sw_before = qa_sw.allocated_memory.load(.monotonic);
    var sw_mem = try vm.MemoryInstance.init(sw_alloc, .{ .min = 2, .max = 10 });
    try std.testing.expect(sw_mem.virtual_mem == null);
    const sw_after_init = qa_sw.allocated_memory.load(.monotonic);
    try std.testing.expectEqual(@as(i64, 2), try sw_mem.grow(sw_alloc, 1));
    const sw_after_grow = qa_sw.allocated_memory.load(.monotonic);
    sw_mem.deinit(sw_alloc);
    try std.testing.expectEqual(sw_before, qa_sw.allocated_memory.load(.monotonic));

    // Virtual-backed arm (the control).
    vm.bounds_check.forceModeForTest(.hardware_mmu);
    var qa_hw = vm.QuotaAllocator.init(backing, quota_max);
    const hw_alloc = qa_hw.allocator();
    const hw_before = qa_hw.allocated_memory.load(.monotonic);
    var hw_mem = try vm.MemoryInstance.init(hw_alloc, .{ .min = 2, .max = 10 });
    try std.testing.expect(hw_mem.virtual_mem != null);
    const hw_after_init = qa_hw.allocated_memory.load(.monotonic);
    try std.testing.expectEqual(@as(i64, 2), try hw_mem.grow(hw_alloc, 1));
    const hw_after_grow = qa_hw.allocated_memory.load(.monotonic);
    hw_mem.deinit(hw_alloc);
    try std.testing.expectEqual(hw_before, qa_hw.allocated_memory.load(.monotonic));

    // Failure arm: when the allocation after the software buffer
    // fails, the error path must also settle the counter exactly.
    // The buffer's record is released by the free, and the withdrawn
    // registration must not be subtracted a second time by the
    // error defer that guards the rest of init.
    vm.bounds_check.forceModeForTest(.software_explicit);
    var failing = std.testing.FailingAllocator.init(backing, .{});
    failing.fail_index = 1;
    var qa_err = vm.QuotaAllocator.init(failing.allocator(), quota_max);
    const err_alloc = qa_err.allocator();
    try std.testing.expectError(error.OutOfMemory, vm.MemoryInstance.init(err_alloc, .{ .min = 2, .max = 10 }));
    try std.testing.expectEqual(@as(usize, 0), qa_err.allocated_memory.load(.monotonic));

    // Both modes record the same bytes for the same memory.
    try std.testing.expectEqual(hw_after_init - hw_before, sw_after_init - sw_before);
    try std.testing.expectEqual(hw_after_grow - hw_before, sw_after_grow - sw_before);
}
