// OOM fuzz: allocation failure points and quota boundaries, swept
// inside the test step.
//
// The first test generates modules from fixed seeds and sweeps every
// allocation failure point of the decode -> instantiate -> teardown
// sequence, in both memory backing modes. Each point runs in this
// process under a FailingAllocator stacked under a QuotaAllocator
// over the test allocator, and must end gracefully: a double free
// panics under the safety-checked backing allocator, a leak is
// reported by the backing allocator and also leaves the quota
// counter above its starting value after teardown, a failed
// instantiation must restore the store's entity census, and the
// quota counter must settle back to exactly its starting value.
// The second test sweeps quota boundaries over the same generated
// modules, with the census and accounting checks in place of the
// swallowed errors an earlier version of this file used.
//
// The generator varies the entity counts (types, functions, table,
// memories, globals, a tag) and the failure shapes instantiation
// can take (an active data segment past the end of memory, a start
// function that traps), so the sweep reaches allocation points the
// fixed fixtures of oom_teardown_test.zig do not. Generation is a
// pure function of the seed: the same seeds always produce the same
// modules, the same allocation counts and the same sweep. Generated
// modules define all their entities; imports and the escape shapes
// they enable stay with the deterministic tests in
// oom_teardown_test.zig.

const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;

const val_i32: u8 = 0x7f;
const val_i64: u8 = 0x7e;
const funcref: u8 = 0x70;

// ---------------------------------------------------------------------
// Byte builder
// ---------------------------------------------------------------------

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

    fn sleb(self: *Builder, allocator: std.mem.Allocator, val: i64) !void {
        var v = val;
        while (true) {
            const b: u8 = @intCast(@as(u64, @bitCast(v)) & 0x7f);
            v >>= 7;
            const done = (v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0);
            try self.byte(allocator, if (done) b else b | 0x80);
            if (done) break;
        }
    }

    fn section(self: *Builder, allocator: std.mem.Allocator, id: u8, payload: *const Builder) !void {
        try self.byte(allocator, id);
        try self.uleb(allocator, payload.buf.items.len);
        try self.bytes(allocator, payload.buf.items);
    }

    fn limits(self: *Builder, allocator: std.mem.Allocator, min: u64, max: ?u64) !void {
        if (max) |m| {
            try self.byte(allocator, 0x01);
            try self.uleb(allocator, min);
            try self.uleb(allocator, m);
        } else {
            try self.byte(allocator, 0x00);
            try self.uleb(allocator, min);
        }
    }

    fn constExpr(self: *Builder, allocator: std.mem.Allocator, v: i64) !void {
        try self.byte(allocator, 0x41); // i32.const
        try self.sleb(allocator, v);
        try self.byte(allocator, 0x0b); // end
    }
};

// ---------------------------------------------------------------------
// Seeded module generator
// ---------------------------------------------------------------------

const FuncType = struct { params: []const u8, results: []const u8 };

const type_pool = [_]FuncType{
    .{ .params = &.{val_i32}, .results = &.{} },
    .{ .params = &.{ val_i32, val_i64 }, .results = &.{val_i32} },
    .{ .params = &.{}, .results = &.{} },
    .{ .params = &.{val_i64}, .results = &.{val_i32} },
};

const Expected = enum { ok, instantiate_error };

const Generated = struct {
    bytes: []u8,
    expected: Expected,
};

fn findType(types: []const FuncType, want: FuncType) ?usize {
    for (types, 0..) |t, i| {
        if (std.mem.eql(u8, t.params, want.params) and std.mem.eql(u8, t.results, want.results)) return i;
    }
    return null;
}

// Writes one function body for the given type. Non-i32 parameters
// are dropped, i32 parameters are summed, and the result is the sum
// (or a constant when there is nothing to sum). A trap body is a
// bare unreachable, used for the start function shape.
fn writeBody(code: *Builder, allocator: std.mem.Allocator, ty: FuncType, trap: bool) !void {
    var body = Builder{};
    defer body.deinit(allocator);
    try body.uleb(allocator, 0); // no local declarations
    if (trap) {
        try body.byte(allocator, 0x00); // unreachable
    } else {
        var i32_params: usize = 0;
        for (ty.params, 0..) |p, i| {
            if (p == val_i64) {
                try body.byte(allocator, 0x20); // local.get
                try body.uleb(allocator, i);
                try body.byte(allocator, 0x1a); // drop
            } else {
                i32_params += 1;
            }
        }
        if (i32_params > 0) {
            for (ty.params, 0..) |p, i| {
                if (p == val_i32) {
                    try body.byte(allocator, 0x20); // local.get
                    try body.uleb(allocator, i);
                }
            }
            var k: usize = 1;
            while (k < i32_params) : (k += 1) try body.byte(allocator, 0x6a); // i32.add
        }
        if (ty.results.len == 1) {
            if (i32_params == 0) {
                try body.byte(allocator, 0x41); // i32.const
                try body.sleb(allocator, 7);
            }
        } else if (i32_params > 0) {
            try body.byte(allocator, 0x1a); // drop the sum
        }
    }
    try body.byte(allocator, 0x0b); // end
    try code.uleb(allocator, body.buf.items.len);
    try code.bytes(allocator, body.buf.items);
}

fn generateModule(allocator: std.mem.Allocator, seed: u64) !Generated {
    var prng = std.Random.DefaultPrng.init(seed);
    const rnd = prng.random();

    // Type 0 is always () -> i32: function 0 uses it, and the quota
    // test invokes function 0. Extra types come from the pool.
    var types: std.ArrayList(FuncType) = .empty;
    defer types.deinit(allocator);
    try types.append(allocator, .{ .params = &.{}, .results = &.{val_i32} });
    const n_extra_types = rnd.intRangeAtMost(usize, 0, 3);
    for (0..n_extra_types) |_| {
        try types.append(allocator, type_pool[rnd.intRangeAtMost(usize, 0, type_pool.len - 1)]);
    }

    // A tag needs a type with a parameter and no results, the shape
    // whose clone owns a heap slice.
    const want_tag = rnd.boolean();
    var tag_type: ?usize = null;
    if (want_tag) {
        tag_type = findType(types.items, type_pool[0]) orelse blk: {
            try types.append(allocator, type_pool[0]);
            break :blk types.items.len - 1;
        };
    }

    // Defined functions: function 0 plus a drawn count of others.
    var func_types: std.ArrayList(usize) = .empty;
    defer func_types.deinit(allocator);
    try func_types.append(allocator, 0);
    const n_extra_funcs = rnd.intRangeAtMost(usize, 0, 3);
    for (0..n_extra_funcs) |_| {
        try func_types.append(allocator, rnd.intRangeAtMost(usize, 0, types.items.len - 1));
    }

    // A trapping start function needs a () -> () function of its own.
    const start_trap = rnd.boolean();
    var start_func: ?usize = null;
    if (start_trap) {
        const empty_type = findType(types.items, type_pool[2]) orelse blk: {
            try types.append(allocator, type_pool[2]);
            break :blk types.items.len - 1;
        };
        try func_types.append(allocator, empty_type);
        start_func = func_types.items.len - 1;
    }

    const has_table = rnd.boolean();
    const table_min: u64 = if (has_table) rnd.intRangeAtMost(u64, 0, 4) else 0;
    const n_mems = rnd.intRangeAtMost(usize, 0, 2);
    var mem_mins: [2]u64 = .{ 0, 0 };
    var mem_maxs: [2]?u64 = .{ null, null };
    for (0..n_mems) |i| {
        mem_mins[i] = rnd.intRangeAtMost(u64, 0, 2);
        if (rnd.boolean()) mem_maxs[i] = mem_mins[i] + 2;
    }
    const n_globals = rnd.intRangeAtMost(usize, 0, 2);
    // Data segment shape: none, valid, or past the end of memory.
    // A valid segment writes into memory 0, so that memory needs at
    // least one page for the segment to fit.
    const data_kind: u8 = if (n_mems > 0) rnd.intRangeAtMost(u8, 0, 2) else 0;
    if (data_kind == 1 and mem_mins[0] == 0) mem_mins[0] = 1;

    const expected: Expected = if (start_trap or data_kind == 2) .instantiate_error else .ok;

    var mod = Builder{};
    defer mod.deinit(allocator);
    try mod.bytes(allocator, &.{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 });

    // Type section (1).
    {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, types.items.len);
        for (types.items) |t| {
            try s.byte(allocator, 0x60);
            try s.uleb(allocator, t.params.len);
            try s.bytes(allocator, t.params);
            try s.uleb(allocator, t.results.len);
            try s.bytes(allocator, t.results);
        }
        try mod.section(allocator, 1, &s);
    }
    // Function section (3).
    {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, func_types.items.len);
        for (func_types.items) |t| try s.uleb(allocator, t);
        try mod.section(allocator, 3, &s);
    }
    // Table section (4).
    if (has_table) {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, 1);
        try s.byte(allocator, funcref);
        try s.limits(allocator, table_min, null);
        try mod.section(allocator, 4, &s);
    }
    // Memory section (5).
    if (n_mems > 0) {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, n_mems);
        for (0..n_mems) |i| try s.limits(allocator, mem_mins[i], mem_maxs[i]);
        try mod.section(allocator, 5, &s);
    }
    // Tag section (13): the decoder orders it between memory and
    // global, and the section order below follows that ranking.
    if (tag_type) |tt| {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, 1);
        try s.byte(allocator, 0x00); // attribute: exception tag
        try s.uleb(allocator, tt);
        try mod.section(allocator, 13, &s);
    }
    // Global section (6).
    if (n_globals > 0) {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, n_globals);
        for (0..n_globals) |_| {
            try s.byte(allocator, val_i32);
            try s.byte(allocator, if (rnd.boolean()) 0x01 else 0x00);
            try s.constExpr(allocator, rnd.intRangeAtMost(i64, -3, 42));
        }
        try mod.section(allocator, 6, &s);
    }
    // Export section (7).
    {
        var s = Builder{};
        defer s.deinit(allocator);
        const n_exports: u64 = 1 + @as(u64, @intFromBool(n_mems > 0)) + @as(u64, @intFromBool(has_table));
        try s.uleb(allocator, n_exports);
        try s.uleb(allocator, 2);
        try s.bytes(allocator, "f0");
        try s.byte(allocator, 0x00);
        try s.uleb(allocator, 0);
        if (n_mems > 0) {
            try s.uleb(allocator, 3);
            try s.bytes(allocator, "mem");
            try s.byte(allocator, 0x02);
            try s.uleb(allocator, 0);
        }
        if (has_table) {
            try s.uleb(allocator, 3);
            try s.bytes(allocator, "tab");
            try s.byte(allocator, 0x01);
            try s.uleb(allocator, 0);
        }
        try mod.section(allocator, 7, &s);
    }
    // Start section (8).
    if (start_func) |sf| {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, sf);
        try mod.section(allocator, 8, &s);
    }
    // Element section (9): one active segment filling the table
    // from slot 0 with the first defined functions, when they fit.
    if (has_table and table_min > 0) {
        var s = Builder{};
        defer s.deinit(allocator);
        const n_elems = @min(func_types.items.len, @as(usize, @intCast(table_min)));
        try s.uleb(allocator, 1);
        try s.byte(allocator, 0x00); // active, table 0, funcref indices
        try s.constExpr(allocator, 0);
        try s.uleb(allocator, n_elems);
        for (0..n_elems) |i| try s.uleb(allocator, i);
        try mod.section(allocator, 9, &s);
    }
    // Code section (10).
    {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, func_types.items.len);
        for (func_types.items, 0..) |t, i| {
            const is_start = if (start_func) |sf| i == sf else false;
            try writeBody(&s, allocator, types.items[t], is_start);
        }
        try mod.section(allocator, 10, &s);
    }
    // Data section (11).
    if (data_kind != 0) {
        var s = Builder{};
        defer s.deinit(allocator);
        try s.uleb(allocator, 1);
        try s.byte(allocator, 0x00); // active, memory 0
        try s.constExpr(allocator, if (data_kind == 2) 999_999 else 0);
        const payload = "oom-fuzz-data";
        try s.uleb(allocator, payload.len);
        try s.bytes(allocator, payload);
        try mod.section(allocator, 11, &s);
    }

    return .{ .bytes = try mod.buf.toOwnedSlice(allocator), .expected = expected };
}

// ---------------------------------------------------------------------
// Sequence under test (same shape as the teardown sweep)
// ---------------------------------------------------------------------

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
        const restored = sameCensus(before, censusOf(&store));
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

// ---------------------------------------------------------------------
// Allocation failure point sweep
// ---------------------------------------------------------------------

const PointResult = struct {
    outcome: Outcome,
    alloc_total: usize,
    quota_after: usize,
};

fn runPoint(bytes: []const u8, fail_index: usize) PointResult {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
    failing.fail_index = fail_index;
    var qa = vm.QuotaAllocator.init(failing.allocator(), 1 << 30);
    const outcome = runSequence(qa.allocator(), bytes);
    return .{
        .outcome = outcome,
        .alloc_total = failing.alloc_index,
        .quota_after = qa.allocated_memory.load(.monotonic),
    };
}

fn sweepModule(gen: Generated, seed: u64, mode_name: []const u8) !void {
    // The control run counts the allocations of a clean pass and
    // pins the outcome the generator designed for this module.
    const control = runPoint(gen.bytes, std.math.maxInt(usize));
    if (control.outcome == .decode_error or control.quota_after != 0) {
        std.debug.print("OOM FUZZ CONTROL FAILURE seed={d} mode={s} outcome={s} quota_after={d}\n", .{ seed, mode_name, @tagName(control.outcome), control.quota_after });
    }
    try std.testing.expect(control.outcome != .decode_error);
    try std.testing.expectEqual(@as(usize, 0), control.quota_after);
    const want: Outcome = switch (gen.expected) {
        .ok => .ok,
        .instantiate_error => .instantiate_error,
    };
    try std.testing.expectEqual(want, control.outcome);

    // Every allocation index of the clean pass, failed one at a
    // time. A failing run can only shrink the allocation path, so
    // the clean total bounds the sweep.
    var point: usize = 0;
    while (point < control.alloc_total) : (point += 1) {
        const res = runPoint(gen.bytes, point);
        if (res.outcome == .residue or res.quota_after != 0) {
            std.debug.print("OOM FUZZ FAILURE seed={d} mode={s} point={d} outcome={s} quota_after={d}\n", .{ seed, mode_name, point, @tagName(res.outcome), res.quota_after });
        }
        try std.testing.expect(res.outcome != .residue);
        try std.testing.expectEqual(@as(usize, 0), res.quota_after);
    }
}

const seeds = [_]u64{ 11, 23, 37, 41, 53, 67, 71, 83, 97, 103, 119, 131 };

test "oom fuzz allocation failure sweep" {
    const allocator = std.testing.allocator;
    for (seeds) |seed| {
        const gen = try generateModule(allocator, seed);
        defer allocator.free(gen.bytes);
        vm.bounds_check.forceModeForTest(.hardware_mmu);
        try sweepModule(gen, seed, "hardware");
        vm.bounds_check.forceModeForTest(.software_explicit);
        try sweepModule(gen, seed, "software");
    }
}

// ---------------------------------------------------------------------
// Quota boundary sweep
// ---------------------------------------------------------------------

fn runQuotaSequence(allocator: std.mem.Allocator, bytes: []const u8) !void {
    var store = vm.Store.init(allocator);
    defer store.deinit();
    var linker = vm.Linker.init(allocator);
    defer linker.deinit();
    var dec = zygos.Decoder.init(bytes);
    var mod = dec.decode(allocator) catch return;
    defer mod.deinit();
    const before = censusOf(&store);
    const inst = vm.instantiate(allocator, &store, &mod, &linker) catch {
        try std.testing.expect(sameCensus(before, censusOf(&store)));
        return;
    };
    defer inst.deinit();
    const results = allocator.alloc(zygos.Value, 1) catch return;
    defer allocator.free(results);
    _ = inst.invokeFunctionIdx(0, &.{}, results) catch {};
}

test "oom fuzz quota boundaries" {
    const allocator = std.testing.allocator;
    for (seeds[0..6]) |seed| {
        const gen = try generateModule(allocator, seed);
        defer allocator.free(gen.bytes);
        var quota: usize = 1024 * 1024;
        while (quota > 1024) : (quota /= 2) {
            var qa = vm.QuotaAllocator.init(allocator, quota);
            try runQuotaSequence(qa.allocator(), gen.bytes);
            try std.testing.expectEqual(@as(usize, 0), qa.allocated_memory.load(.monotonic));
        }
    }
}
