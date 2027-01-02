//! Tenant quota accounting must be exactly-once on every rollback path.
//!
//! A live baseline tenant (U0 > 0) is required throughout: the quota
//! release functions saturate at zero, so a double release against a
//! zero baseline is invisible. Every test below keeps a non-zero
//! baseline and asserts the counters return to it exactly after each
//! induced failure, and to zero after teardown.

const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const Value = types.Value;
const TenantQuota = vm.TenantQuota;

const success = @backingInt(zygos.wasi.WasiError.success);
const RIGHTS_RW: i64 = (1 << 1) | (1 << 6); // FD_READ | FD_WRITE

fn expectCounters(quota: *TenantQuota, tables: u64, memory: u64, third: u64) !void {
    try std.testing.expectEqual(tables, quota.getAllocatedTableElements());
    try std.testing.expectEqual(memory, quota.getAllocatedMemoryBytes());
    try std.testing.expectEqual(third, quota.getActiveInstances());
}

fn expectFdCount(quota: *TenantQuota, fds: u64) !void {
    try std.testing.expectEqual(fds, quota.getActiveWasiFds());
}

// ---------------------------------------------------------------------
// Instantiation rollback sweep
// ---------------------------------------------------------------------

fn makeModule(
    allocator: std.mem.Allocator,
    table_min: u32,
    memory_min: u32,
) !vm.Module {
    const module_ns = zygos.module;
    var mod = vm.Module{ .allocator = allocator };
    errdefer mod.deinit();
    mod.types = try allocator.dupe(types.CompositeType, &.{.{
        .def = .{ .func = .{ .params = &.{}, .results = &.{} } },
        .super_types = &.{},
        .is_final = true,
        .rec_group_id = 0,
    }});
    mod.tables = try allocator.dupe(module_ns.TableType, &.{.{
        .ref_type = .funcref,
        .limits = .{ .min = table_min, .max = table_min },
    }});
    mod.memories = try allocator.dupe(module_ns.MemoryType, &.{.{
        .limits = .{ .min = memory_min, .max = memory_min },
    }});
    mod.exports = try allocator.dupe(module_ns.Export, &.{
        .{ .name = try allocator.dupe(u8, "t"), .desc = .{ .table = 0 } },
        .{ .name = try allocator.dupe(u8, "m"), .desc = .{ .memory = 0 } },
    });
    return mod;
}

test "tenant quota counters are exact after instantiation rollback at every allocation point" {
    const allocator = std.testing.allocator;

    const quota = try TenantQuota.create(allocator, "tenant-inst", .{});
    defer quota.unref();

    var store = vm.Store.init(allocator);
    store.tenant_quota = quota.ref();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    // Live baseline: one table of 60 entries, one memory of 1 page.
    var baseline_mod = try makeModule(allocator, 60, 1);
    defer baseline_mod.deinit();
    var baseline = try vm.instantiate(allocator, &store, &baseline_mod, &linker);
    try expectCounters(quota, 60, 65536, 1);

    // The failing module would add a table of 40 and a memory of 2 pages.
    // Sweep the injected failure point across every allocation of the
    // instantiation; after each failure the counters must be exactly
    // the baseline, and after the first success exactly baseline + B.
    var saw_success = false;
    var k: usize = 0;
    while (k <= 8192 and !saw_success) : (k += 1) {
        var fa = std.testing.FailingAllocator.init(allocator, .{ .fail_index = k });
        var mod_b = try makeModule(allocator, 40, 2);
        defer mod_b.deinit();

        if (vm.instantiate(fa.allocator(), &store, &mod_b, &linker)) |instance| {
            var inst = instance;
            saw_success = true;
            try expectCounters(quota, 100, 196608, 2);
            inst.deinit();
            // The instance counter is released by deinit; the table
            // and memory entities stay owned by the store until store
            // teardown, so their counters stay at the success totals.
            try expectCounters(quota, 100, 196608, 1);
        } else |_| {
            try expectCounters(quota, 60, 65536, 1);
        }
    }
    try std.testing.expect(saw_success);

    baseline.deinit();
    try expectCounters(quota, 100, 196608, 0);
    store.deinit();
    try expectCounters(quota, 0, 0, 0);
}

// ---------------------------------------------------------------------
// WASI path_open rollback
// ---------------------------------------------------------------------

fn setupMockStoreAndInstance(allocator: std.mem.Allocator, store: *vm.Store, mock_module: *vm.Module) !*vm.Instance {
    const mem_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    const mem_addr = @as(u32, @intCast(store.mems.items.len));
    try store.mems.append(allocator, mem_inst);
    const mock_instance = try allocator.create(vm.Instance);
    mock_instance.* = .{
        .store = store,
        .module = mock_module,
        .allocator = allocator,
        .mem_addrs = try allocator.dupe(u32, &.{mem_addr}),
    };
    store.active_instance = mock_instance;
    return mock_instance;
}

fn pathOpenRaw(store: *vm.Store, allocator: std.mem.Allocator, mem: []u8, path: []const u8, result_fd_ptr: u32) !i32 {
    @memcpy(mem[100 .. 100 + path.len], path);
    var results = [_]Value{.{ .i32 = 0 }};
    try zygos.wasi.wasi_path_open(null, allocator, store, &.{
        .{ .i32 = 3 },
        .{ .i32 = 0 },
        .{ .i32 = 100 },
        .{ .i32 = @intCast(path.len) },
        .{ .i32 = 0 },
        .{ .i64 = RIGHTS_RW },
        .{ .i64 = 0 },
        .{ .i32 = 0 },
        .{ .i32 = @intCast(result_fd_ptr) },
    }, &results);
    return results[0].i32;
}

fn fdCloseRaw(store: *vm.Store, allocator: std.mem.Allocator, fd: u32) !i32 {
    var results = [_]Value{.{ .i32 = 0 }};
    try zygos.wasi.wasi_fd_close(null, allocator, store, &.{.{ .i32 = @intCast(fd) }}, &results);
    return results[0].i32;
}

const WasiFixture = struct {
    tmp: std.testing.TmpDir,
    store: vm.Store,
    mock_module: vm.Module,
    mock_instance: *vm.Instance,
    ctx: zygos.wasi.WasiContext,
    mem: []u8,

    fn init(allocator: std.mem.Allocator, ctx_allocator: std.mem.Allocator, quota: ?*TenantQuota) !WasiFixture {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        var preopen_dir = try tmp.dir.createDirPathOpen(io, "preopen", .{ .open_options = .{ .iterate = true } });
        defer preopen_dir.close(io);
        // Fixture files stay empty on purpose: the host opens a
        // non-empty file through an encrypted-format header check,
        // which is unrelated to quota accounting.
        try preopen_dir.writeFile(io, .{ .sub_path = "file_a", .data = "" });
        try preopen_dir.writeFile(io, .{ .sub_path = "file_b", .data = "" });
        var preopen_abs_buf: [std.fs.max_path_bytes]u8 = undefined;
        const preopen_abs_len = try preopen_dir.realPath(io, &preopen_abs_buf);
        const preopen_abs = preopen_abs_buf[0..preopen_abs_len];

        var store = vm.Store.init(allocator);
        errdefer store.deinit();
        var mock_module = vm.Module{ .allocator = allocator };
        errdefer mock_module.deinit();
        const mock_instance = try setupMockStoreAndInstance(allocator, &store, &mock_module);

        var ctx = try zygos.wasi.WasiContext.init(ctx_allocator);
        errdefer ctx.deinit();
        ctx.tenant_quota = quota;
        try ctx.addPreopen(".", preopen_abs);
        store.wasi_ctx = &ctx;

        return .{
            .tmp = tmp,
            .store = store,
            .mock_module = mock_module,
            .mock_instance = mock_instance,
            .ctx = ctx,
            .mem = store.mems.items[mock_instance.mem_addrs[0]].data,
        };
    }

    /// The store holds a pointer to the context; rebind it once the
    /// fixture has reached its final address.
    fn bind(self: *WasiFixture) void {
        self.store.wasi_ctx = &self.ctx;
    }

    fn deinit(self: *WasiFixture, allocator: std.mem.Allocator) void {
        self.ctx.deinit();
        allocator.free(self.mock_instance.mem_addrs);
        allocator.destroy(self.mock_instance);
        self.mock_module.deinit();
        self.store.deinit();
        self.tmp.cleanup();
    }
};

test "tenant fd quota is exact after a path_open result write that does not fit" {
    const allocator = std.testing.allocator;

    const quota = try TenantQuota.create(allocator, "tenant-fd-result", .{});
    defer quota.unref();

    var fx = try WasiFixture.init(allocator, allocator, quota);
    defer fx.deinit(allocator);
    fx.bind();

    // Baseline: one live fd against the quota.
    const rc_a = try pathOpenRaw(&fx.store, allocator, fx.mem, "file_a", 200);
    try std.testing.expectEqual(success, rc_a);
    const fd_a = std.mem.readInt(u32, fx.mem[200..][0..4], .little);
    try expectFdCount(quota, 1);

    // The second open is rejected before any reservation because the
    // result pointer two bytes from the end of memory cannot hold the
    // written fd; the counters must stay exactly at the baseline.
    const bad_result_ptr: u32 = @intCast(fx.mem.len - 2);
    const rc_b = try pathOpenRaw(&fx.store, allocator, fx.mem, "file_b", bad_result_ptr);
    try std.testing.expectEqual(@backingInt(zygos.wasi.WasiError.inval), rc_b);
    try expectFdCount(quota, 1);

    try std.testing.expectEqual(success, try fdCloseRaw(&fx.store, allocator, fd_a));
    try expectFdCount(quota, 0);
}

/// An allocator that fails exactly one allocation, chosen by index,
/// and never satisfies a resize or remap: every container growth is a
/// fresh, counted allocation. Wraps a parent allocator; used to sweep
/// the failure point across a single host call deterministically.
const FailAtAllocator = struct {
    parent: std.mem.Allocator,
    fail_at: usize,
    count: usize = 0,
    induced: bool = false,

    fn allocator(self: *FailAtAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *FailAtAllocator = @ptrCast(@alignCast(ctx));
        const idx = self.count;
        self.count += 1;
        if (idx == self.fail_at) {
            self.induced = true;
            return null;
        }
        return self.parent.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, buf: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *FailAtAllocator = @ptrCast(@alignCast(ctx));
        self.parent.rawFree(buf, alignment, ret_addr);
    }
};

test "tenant fd quota is exact when the fd table append fails during path_open" {
    const allocator = std.testing.allocator;
    const backing = std.heap.page_allocator;

    const quota = try TenantQuota.create(allocator, "tenant-fd-append", .{});
    defer quota.unref();

    // Each attempt gets a fresh fixture: a successful open followed by
    // a close leaves a reusable empty slot in the fd table, and later
    // opens would take that slot instead of appending. With a fresh
    // table per attempt, the append is on the allocation sequence of
    // every attempt, and the sweep reaches it.
    var saw_append_failure = false;
    var j: usize = 0;
    while (j <= 64) : (j += 1) {
        // The context runs on an untracked backing allocator so the
        // sweep can swap a failing allocator into it per attempt;
        // quota counters are the assertion, not this context's
        // allocation hygiene.
        var fx = try WasiFixture.init(allocator, backing, quota);
        fx.bind();

        const rc_a = try pathOpenRaw(&fx.store, backing, fx.mem, "file_a", 200);
        try std.testing.expectEqual(success, rc_a);
        const fd_a = std.mem.readInt(u32, fx.mem[200..][0..4], .little);
        try expectFdCount(quota, 1);

        // Shrink the fd table capacity to its current length so the
        // next append must allocate.
        fx.ctx.fds.shrinkAndFree(backing, fx.ctx.fds.items.len);

        var fa = FailAtAllocator{ .parent = backing, .fail_at = j };
        fx.ctx.allocator = fa.allocator();
        const rc_b = pathOpenRaw(&fx.store, backing, fx.mem, "file_b", 208) catch success + 1;
        fx.ctx.allocator = backing;
        if (rc_b == success) {
            const fd_b = std.mem.readInt(u32, fx.mem[208..][0..4], .little);
            try std.testing.expectEqual(success, try fdCloseRaw(&fx.store, backing, fd_b));
            try expectFdCount(quota, 1);
            try std.testing.expectEqual(success, try fdCloseRaw(&fx.store, backing, fd_a));
            try expectFdCount(quota, 0);
            fx.deinit(allocator);
            if (!fa.induced) break;
        } else {
            if (fa.induced) saw_append_failure = true;
            try expectFdCount(quota, 1);
            try std.testing.expectEqual(success, try fdCloseRaw(&fx.store, backing, fd_a));
            try expectFdCount(quota, 0);
            fx.deinit(allocator);
        }
    }
    try std.testing.expect(saw_append_failure);
}
