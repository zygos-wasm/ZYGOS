const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;

// Guest TLS (item 331c, unit U3): blocks of exited threads are recycled.
//
// Unit U1 allocated each thread's TLS block by bumping a cursor in the
// memory's shared state, so the arena only grew while any thread of the
// memory had ever run. Unit U3 recycles: when a thread exits, its block
// returns to a free list in the shared state, and a later allocation
// with the same size and a compatible alignment reuses it (after the
// same static-template and zero initialization a fresh block gets)
// instead of advancing the cursor.
//
// These tests drive allocations through the host-side thread manager
// (`store.thread_manager.spawn`), which runs the same runner production
// uses. Synchronization is deterministic: the runner releases the block
// before it decrements the active-thread count, so observing
// `active_count == 0` implies every spawned thread has exited AND its
// block is back on the free list.
//
// Worker shape (param i32 arg, local i32 base):
//   base = thread.tls_base
//   results[arg] = base            (atomic store, at results_base)
//   [base+16] = 4660 + arg         (the per-thread static write)
//   [base+32] = 7000 + arg
//   done[arg] = 1                  (atomic store, at done_base)
// The gated variant then spins on an atomic load of the gate word until
// the host opens it, which keeps its block live while the test spawns
// more threads. Static template: 4 bytes AA BB CC DD at offset 0 of the
// __tls_base area (guest address 1024); the rest of the static area is
// zero. __tls_align is per-fixture, __tls_size likewise.

const quick_worker_2048 = [_]u8{ 0xFE, 0x51, 0x21, 0x01, 0x41, 0x80, 0x10, 0x20, 0x00, 0x41, 0x04, 0x6C, 0x6A, 0x20, 0x01, 0xFE, 0x17, 0x02, 0x00, 0x20, 0x01, 0x41, 0x10, 0x6A, 0x41, 0xB4, 0x24, 0x20, 0x00, 0x6A, 0x36, 0x02, 0x00, 0x20, 0x01, 0x41, 0x20, 0x6A, 0x41, 0xD8, 0x36, 0x20, 0x00, 0x6A, 0x36, 0x02, 0x00, 0x41, 0x90, 0x10, 0x20, 0x00, 0x41, 0x04, 0x6C, 0x6A, 0x41, 0x01, 0xFE, 0x17, 0x02, 0x00, 0x0B };
const quick_worker_3072 = [_]u8{ 0xFE, 0x51, 0x21, 0x01, 0x41, 0x80, 0x10, 0x20, 0x00, 0x41, 0x04, 0x6C, 0x6A, 0x20, 0x01, 0xFE, 0x17, 0x02, 0x00, 0x20, 0x01, 0x41, 0x10, 0x6A, 0x41, 0xB4, 0x24, 0x20, 0x00, 0x6A, 0x36, 0x02, 0x00, 0x20, 0x01, 0x41, 0x20, 0x6A, 0x41, 0xD8, 0x36, 0x20, 0x00, 0x6A, 0x36, 0x02, 0x00, 0x41, 0x80, 0x18, 0x20, 0x00, 0x41, 0x04, 0x6C, 0x6A, 0x41, 0x01, 0xFE, 0x17, 0x02, 0x00, 0x0B };
const gated_worker_3072 = [_]u8{ 0xFE, 0x51, 0x21, 0x01, 0x41, 0x80, 0x10, 0x20, 0x00, 0x41, 0x04, 0x6C, 0x6A, 0x20, 0x01, 0xFE, 0x17, 0x02, 0x00, 0x20, 0x01, 0x41, 0x10, 0x6A, 0x41, 0xB4, 0x24, 0x20, 0x00, 0x6A, 0x36, 0x02, 0x00, 0x20, 0x01, 0x41, 0x20, 0x6A, 0x41, 0xD8, 0x36, 0x20, 0x00, 0x6A, 0x36, 0x02, 0x00, 0x41, 0x80, 0x18, 0x20, 0x00, 0x41, 0x04, 0x6C, 0x6A, 0x41, 0x01, 0xFE, 0x17, 0x02, 0x00, 0x03, 0x40, 0x41, 0xA0, 0x10, 0xFE, 0x10, 0x02, 0x00, 0x45, 0x0D, 0x00, 0x0B, 0x0B };
const quick_worker_4096 = [_]u8{ 0xFE, 0x51, 0x21, 0x01, 0x41, 0x80, 0x20, 0x20, 0x00, 0x41, 0x04, 0x6C, 0x6A, 0x20, 0x01, 0xFE, 0x17, 0x02, 0x00, 0x20, 0x01, 0x41, 0x10, 0x6A, 0x41, 0xB4, 0x24, 0x20, 0x00, 0x6A, 0x36, 0x02, 0x00, 0x20, 0x01, 0x41, 0x20, 0x6A, 0x41, 0xD8, 0x36, 0x20, 0x00, 0x6A, 0x36, 0x02, 0x00, 0x41, 0x90, 0x20, 0x20, 0x00, 0x41, 0x04, 0x6C, 0x6A, 0x41, 0x01, 0xFE, 0x17, 0x02, 0x00, 0x0B };
const quick_worker_6144 = [_]u8{ 0xFE, 0x51, 0x21, 0x01, 0x41, 0x80, 0x30, 0x20, 0x00, 0x41, 0x04, 0x6C, 0x6A, 0x20, 0x01, 0xFE, 0x17, 0x02, 0x00, 0x20, 0x01, 0x41, 0x10, 0x6A, 0x41, 0xB4, 0x24, 0x20, 0x00, 0x6A, 0x36, 0x02, 0x00, 0x20, 0x01, 0x41, 0x20, 0x6A, 0x41, 0xD8, 0x36, 0x20, 0x00, 0x6A, 0x36, 0x02, 0x00, 0x41, 0x90, 0x30, 0x20, 0x00, 0x41, 0x04, 0x6C, 0x6A, 0x41, 0x01, 0xFE, 0x17, 0x02, 0x00, 0x0B };

fn readI32(data: []const u8, addr: usize) i32 {
    return std.mem.readInt(i32, data[addr..][0..4], .little);
}

fn writeI32(data: []u8, addr: usize, value: i32) void {
    std.mem.writeInt(i32, data[addr..][0..4], value, .little);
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

/// Poll until the store's active-thread count equals `want`.
fn waitActiveCount(store: *vm.Store, want: usize) bool {
    var polls: usize = 0;
    while (polls < 30000) : (polls += 1) {
        if (store.thread_manager.active_count.load(.acquire) == want) return true;
        sleepMs(1);
    }
    return false;
}

/// Poll until the guest word at `addr` equals `want`.
fn waitWord(data: []const u8, addr: usize, want: i32) bool {
    var polls: usize = 0;
    while (polls < 30000) : (polls += 1) {
        if (readI32(data, addr) == want) return true;
        sleepMs(1);
    }
    return false;
}

fn spawnAndWait(store: *vm.Store, instance: *vm.Instance, func_idx: u32, arg: i32) !void {
    _ = try store.thread_manager.spawn(std.testing.allocator, store, instance, func_idx, arg);
    try std.testing.expect(waitActiveCount(store, 0));
}

/// Encode `i32.const value; end` into `buf` and return the used slice.
fn constExpr(buf: *[8]u8, value: i32) []u8 {
    buf[0] = 0x41; // i32.const
    var v: u64 = @bitCast(@as(i64, value));
    var n: usize = 1;
    while (true) {
        const byte: u8 = @truncate(v & 0x7F);
        v >>= 7;
        const sign_set = (byte & 0x40) != 0;
        const done = (v == 0 and !sign_set) or (v == 0xFFFF_FFFF_FFFF_FFFF and sign_set);
        if (done) {
            buf[n] = byte;
            n += 1;
            break;
        }
        buf[n] = byte | 0x80;
        n += 1;
    }
    buf[n] = 0x0B; // end
    return buf[0 .. n + 1];
}

/// A module with a guest TLS declaration (__tls_size / __tls_align /
/// __tls_base = 1024) and up to two worker functions of type (i32) -> (),
/// over a defined shared memory or an imported one ("env"."memory").
const Fixture = struct {
    types_list: [1]zygos.types.CompositeType,
    params: [1]zygos.types.ValType,
    results: [0]zygos.types.ValType,
    memories: [1]zygos.module.MemoryType,
    imports: [1]zygos.module.Import,
    globals: [3]zygos.module.Global,
    exports: [3]zygos.module.Export,
    functions: [2]u32,
    codes: [2]zygos.module.FuncBody,
    locals: [1]zygos.module.Locals,
    size_buf: [8]u8,
    align_buf: [8]u8,
    base_buf: [8]u8,
    mod: zygos.Module,

    fn build(self: *Fixture, allocator: std.mem.Allocator, size: i32, alignment: i32, imported: bool, workers: []const []const u8) void {
        std.debug.assert(workers.len >= 1 and workers.len <= 2);
        self.params = .{.i32};
        self.results = .{};
        self.types_list = .{.{
            .def = .{ .func = .{ .params = &self.params, .results = &self.results } },
            .super_types = &.{},
            .is_final = true,
            .rec_group_id = 0,
        }};
        const mt = zygos.module.MemoryType{ .limits = .{ .min = 1, .max = 4, .shared = true } };
        self.memories = .{mt};
        self.imports = .{.{ .module = "env", .name = "memory", .desc = .{ .memory = mt } }};
        self.globals = .{
            .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = constExpr(&self.size_buf, size) },
            .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = constExpr(&self.align_buf, alignment) },
            .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = constExpr(&self.base_buf, 1024) },
        };
        self.exports = .{
            .{ .name = "__tls_size", .desc = .{ .global = 0 } },
            .{ .name = "__tls_align", .desc = .{ .global = 1 } },
            .{ .name = "__tls_base", .desc = .{ .global = 2 } },
        };
        self.locals = .{.{ .count = 1, .type = .i32 }};
        for (workers, 0..) |code, i| {
            self.functions[i] = 0;
            self.codes[i] = .{ .code = code, .locals = &self.locals };
        }
        self.mod = .{
            .allocator = allocator,
            .types = &self.types_list,
            .imports = if (imported) &self.imports else &.{},
            .functions = self.functions[0..workers.len],
            .tables = &.{},
            .memories = if (imported) &.{} else &self.memories,
            .globals = &self.globals,
            .exports = &self.exports,
            .start = null,
            .elements = &.{},
            .codes = self.codes[0..workers.len],
            .datas = &.{},
        };
    }

    fn instantiate(self: *Fixture, allocator: std.mem.Allocator, store: *vm.Store, linker: *vm.Linker) !*vm.Instance {
        return zygos.instantiate(allocator, store, &self.mod, linker);
    }
};

fn definedStore(allocator: std.mem.Allocator) !vm.Store {
    return vm.Store.init(allocator);
}

fn deinitStore(store: *vm.Store) void {
    store.deinit();
}

/// Host-created shared memory (1 page, max 4) linked as "env"."memory".
fn importedSetup(allocator: std.mem.Allocator, store: *vm.Store, linker: *vm.Linker) !*vm.MemoryInstance {
    const mem_addr: u32 = @intCast(store.mems.items.len);
    const host_mem = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 4, .shared = true });
    try store.mems.append(allocator, host_mem);
    try linker.define("env", "memory", .{ .memory = mem_addr });
    return &store.mems.items[mem_addr];
}

fn writeTemplate(mem: *vm.MemoryInstance) void {
    @memcpy(mem.data[1024..1028], &[_]u8{ 0xAA, 0xBB, 0xCC, 0xDD });
}

test "guest TLS recycling: a freed block is reused and reinitialized, the arena does not grow" {
    const allocator = std.testing.allocator;
    var fx: Fixture = undefined;
    fx.build(allocator, 64, 16, false, &.{&quick_worker_2048});
    var store = try definedStore(allocator);
    defer deinitStore(&store);
    var linker = vm.Linker.init(allocator);
    defer linker.deinit();
    const instance = try fx.instantiate(allocator, &store, &linker);
    defer instance.deinit();
    const mem = &store.mems.items[instance.mem_addrs[0]];
    writeTemplate(mem);

    try spawnAndWait(&store, instance, 0, 0);
    var data = mem.data;
    try std.testing.expectEqual(@as(i32, 65536), readI32(data, 2048));
    try std.testing.expectEqual(@as(usize, 131072), data.len);
    try std.testing.expectEqual(@as(i32, 4660), readI32(data, 65536 + 16));
    try std.testing.expectEqual(@as(i32, 7000), readI32(data, 65536 + 32));

    // Poison bytes the first owner never wrote: a recycled block must
    // come back reinitialized (template + zeros), never resurrected.
    data[65536 + 8] = 0xEE;
    data[65536 + 40] = 0xEE;

    try spawnAndWait(&store, instance, 0, 1);
    data = mem.data;
    try std.testing.expectEqual(@as(i32, 65536), readI32(data, 2048 + 4));
    try std.testing.expectEqual(@as(usize, 131072), data.len);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xAA, 0xBB, 0xCC, 0xDD }, data[65536..][0..4]);
    try std.testing.expectEqual(@as(u8, 0), data[65536 + 8]);
    try std.testing.expectEqual(@as(u8, 0), data[65536 + 40]);
    try std.testing.expectEqual(@as(i32, 4661), readI32(data, 65536 + 16));
    try std.testing.expectEqual(@as(i32, 7001), readI32(data, 65536 + 32));

    // And once more: recycling is the steady state, not a one-off.
    try spawnAndWait(&store, instance, 0, 2);
    try std.testing.expectEqual(@as(i32, 65536), readI32(mem.data, 2048 + 8));
    try std.testing.expectEqual(@as(usize, 131072), mem.data.len);
}

test "guest TLS recycling: live blocks are never handed out twice" {
    const allocator = std.testing.allocator;
    var fx: Fixture = undefined;
    fx.build(allocator, 64, 16, false, &.{ &gated_worker_3072, &quick_worker_3072 });
    var store = try definedStore(allocator);
    defer deinitStore(&store);
    var linker = vm.Linker.init(allocator);
    defer linker.deinit();
    const instance = try fx.instantiate(allocator, &store, &linker);
    defer instance.deinit();
    const mem = &store.mems.items[instance.mem_addrs[0]];
    writeTemplate(mem);

    // Two gated workers stay alive, holding the first two blocks. The
    // first allocation grows the memory, so fetch `data` after spawning.
    _ = try store.thread_manager.spawn(allocator, &store, instance, 0, 0);
    _ = try store.thread_manager.spawn(allocator, &store, instance, 0, 1);
    var data = mem.data;
    try std.testing.expect(waitWord(data, 3072, 1));
    try std.testing.expect(waitWord(data, 3076, 1));
    data = mem.data;
    try std.testing.expectEqual(@as(i32, 65536), readI32(data, 2048));
    try std.testing.expectEqual(@as(i32, 65600), readI32(data, 2052));

    // A third thread runs to completion while both are alive: nothing
    // is free, so it must take a fresh block past the cursor.
    _ = try store.thread_manager.spawn(allocator, &store, instance, 1, 2);
    try std.testing.expect(waitActiveCount(&store, 2));
    try std.testing.expectEqual(@as(i32, 65664), readI32(mem.data, 2056));

    // Open the gate: all three blocks come back. Sequential spawns now
    // land inside the recycled set and the arena never grows again.
    writeI32(mem.data, 2080, 1);
    try std.testing.expect(waitActiveCount(&store, 0));
    var arg: i32 = 3;
    while (arg < 6) : (arg += 1) {
        try spawnAndWait(&store, instance, 1, arg);
        const base = readI32(mem.data, 2048 + @as(usize, @intCast(arg)) * 4);
        try std.testing.expect(base == 65536 or base == 65600 or base == 65664);
        try std.testing.expectEqual(@as(usize, 131072), mem.data.len);
    }
}

test "guest TLS recycling: size classes stay separate across instances on one imported memory" {
    const allocator = std.testing.allocator;
    var store = try definedStore(allocator);
    defer deinitStore(&store);
    var linker = vm.Linker.init(allocator);
    defer linker.deinit();
    const mem = try importedSetup(allocator, &store, &linker);
    writeTemplate(mem);

    var fx_a: Fixture = undefined;
    fx_a.build(allocator, 64, 16, true, &.{&quick_worker_2048});
    const inst_a = try fx_a.instantiate(allocator, &store, &linker);
    defer inst_a.deinit();
    var fx_b: Fixture = undefined;
    fx_b.build(allocator, 128, 16, true, &.{&quick_worker_4096});
    const inst_b = try fx_b.instantiate(allocator, &store, &linker);
    defer inst_b.deinit();

    // Instance A (size 64) takes the first block and exits.
    try spawnAndWait(&store, inst_a, 0, 0);
    try std.testing.expectEqual(@as(i32, 65536), readI32(mem.data, 2048));

    // Instance B (size 128) must not be served A's freed 64-byte block:
    // it continues past the cursor instead.
    try spawnAndWait(&store, inst_b, 0, 0);
    try std.testing.expectEqual(@as(i32, 65600), readI32(mem.data, 4096));

    // Each size class then recycles its own block.
    try spawnAndWait(&store, inst_a, 0, 1);
    try std.testing.expectEqual(@as(i32, 65536), readI32(mem.data, 2048 + 4));
    try spawnAndWait(&store, inst_b, 0, 1);
    try std.testing.expectEqual(@as(i32, 65600), readI32(mem.data, 4096 + 4));
    try std.testing.expectEqual(@as(i32, 4661), readI32(mem.data, 65536 + 16));
    try std.testing.expectEqual(@as(i32, 4661), readI32(mem.data, 65600 + 16));
    try std.testing.expectEqual(@as(usize, 131072), mem.data.len);
}

test "guest TLS recycling: a freed block that fails the alignment is skipped, not served" {
    const allocator = std.testing.allocator;
    var store = try definedStore(allocator);
    defer deinitStore(&store);
    var linker = vm.Linker.init(allocator);
    defer linker.deinit();
    const mem = try importedSetup(allocator, &store, &linker);
    writeTemplate(mem);

    // X: size 40, align 16 — block at 65536, cursor ends at 65576.
    var fx_x: Fixture = undefined;
    fx_x.build(allocator, 40, 16, true, &.{&quick_worker_2048});
    const inst_x = try fx_x.instantiate(allocator, &store, &linker);
    defer inst_x.deinit();
    // Y: size 64, align 16 — bump lands on 65584, which is 64-aligned
    // only to 16 (65584 % 64 == 48).
    var fx_y: Fixture = undefined;
    fx_y.build(allocator, 64, 16, true, &.{&quick_worker_4096});
    const inst_y = try fx_y.instantiate(allocator, &store, &linker);
    defer inst_y.deinit();
    // Z: size 64, align 64.
    var fx_z: Fixture = undefined;
    fx_z.build(allocator, 64, 64, true, &.{&quick_worker_6144});
    const inst_z = try fx_z.instantiate(allocator, &store, &linker);
    defer inst_z.deinit();

    try spawnAndWait(&store, inst_x, 0, 0);
    try std.testing.expectEqual(@as(i32, 65536), readI32(mem.data, 2048));
    try spawnAndWait(&store, inst_y, 0, 0);
    try std.testing.expectEqual(@as(i32, 65584), readI32(mem.data, 4096));

    // The free list now holds {65536:40} (wrong size) and {65584:64}
    // (right size, wrong alignment for 64). Z must bump to the next
    // 64-aligned cursor position instead of taking either.
    try spawnAndWait(&store, inst_z, 0, 0);
    try std.testing.expectEqual(@as(i32, 65664), readI32(mem.data, 6144));

    // Once Z's own aligned block is free, Z recycles exactly it.
    try spawnAndWait(&store, inst_z, 0, 1);
    try std.testing.expectEqual(@as(i32, 65664), readI32(mem.data, 6144 + 4));
    try std.testing.expectEqual(@as(usize, 131072), mem.data.len);
}

test "guest TLS exit: the block is recycled from the layout recorded at spawn, not re-derived at exit" {
    const allocator = std.testing.allocator;
    var fx: Fixture = undefined;
    fx.build(allocator, 64, 16, false, &.{ &gated_worker_3072, &quick_worker_2048 });
    var store = try definedStore(allocator);
    defer deinitStore(&store);
    var linker = vm.Linker.init(allocator);
    defer linker.deinit();
    const instance = try fx.instantiate(allocator, &store, &linker);
    defer instance.deinit();
    const mem = &store.mems.items[instance.mem_addrs[0]];
    writeTemplate(mem);

    // The gated worker publishes its base and spins on the gate word, so
    // its block is live and its exit teardown has not run yet.
    _ = try store.thread_manager.spawn(allocator, &store, instance, 0, 0);
    try std.testing.expect(waitWord(mem.data, 3072, 1));
    try std.testing.expectEqual(@as(i32, 65536), readI32(mem.data, 2048));

    // Rewrite the declared __tls_size while the worker is still inside
    // the gate. A release that re-derives the layout from the instance
    // at exit now computes end = 65536 + 128, past the arena cursor,
    // and drops the block instead of recycling it; a release working
    // from the values recorded at spawn is unaffected.
    const size_addr = blk: {
        for (instance.exports) |exp| {
            if (!std.mem.eql(u8, exp.name, "__tls_size")) continue;
            switch (exp.value) {
                .global => |addr| break :blk addr,
                else => {},
            }
        }
        unreachable;
    };
    store.globals.items[size_addr].value = .{ .i32 = 128 };

    // Open the gate and wait for the exit teardown to finish: the
    // runner releases the block before it decrements the active count,
    // so a zero count means the release already happened.
    writeI32(mem.data, 2080, 1);
    try std.testing.expect(waitActiveCount(&store, 0));

    // Restore the declaration. The next allocation must be served the
    // exited worker's block, recycled from the values recorded at
    // spawn, and the arena must not grow.
    store.globals.items[size_addr].value = .{ .i32 = 64 };
    try spawnAndWait(&store, instance, 1, 1);
    try std.testing.expectEqual(@as(i32, 65536), readI32(mem.data, 2048 + 4));
    try std.testing.expectEqual(@as(usize, 131072), mem.data.len);
}

/// An allocator that fails the first allocation shaped exactly like
/// the runner's alternate signal stack (32 KiB with byte alignment)
/// and forwards everything else to the backing allocator. The count
/// of failed allocations lets the test prove the failure was hit
/// exactly once, at the intended call.
const AltStackFailAllocator = struct {
    backing: std.mem.Allocator,
    failed: usize = 0,

    fn allocator(self: *AltStackFailAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn isAltStackAlloc(len: usize, alignment: std.mem.Alignment) bool {
        return len == 32 * 1024 and @backingInt(alignment) == 0;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *AltStackFailAllocator = @ptrCast(@alignCast(ctx));
        if (self.failed == 0 and isAltStackAlloc(len, alignment)) {
            self.failed += 1;
            return null;
        }
        return self.backing.vtable.alloc(self.backing.ptr, len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *AltStackFailAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.vtable.resize(self.backing.ptr, memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *AltStackFailAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.vtable.remap(self.backing.ptr, memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *AltStackFailAllocator = @ptrCast(@alignCast(ctx));
        self.backing.vtable.free(self.backing.ptr, memory, alignment, ret_addr);
    }
};

// the alternate signal stack the runner installs must
// still be installed while the guest runs. The probe is a host function
// the guest calls from inside a spawned thread; it queries the calling
// thread's alternate stack with sigaltstack and records what it finds.
// On the base the uninstall defer was scoped to the install block, so
// it executed before the interpreter started and the probe observed a
// disabled stack; with the defer armed on the function, the probe
// observes the live 32 KiB block.

var alt_probe_calls: usize = 0;
var alt_probe_sp: usize = 0;
var alt_probe_size: usize = 0;
var alt_probe_flags: i64 = 0;

fn probeAltStackHostFn(userdata: ?*anyopaque, host_alloc: std.mem.Allocator, store: *zygos.Store, args: []const zygos.types.Value, results: []zygos.types.Value) zygos.errors.WasmError!void {
    _ = userdata;
    _ = host_alloc;
    _ = store;
    _ = args;
    _ = results;
    alt_probe_calls += 1;
    if (comptime @import("builtin").os.tag == .windows) return;
    const posix = std.posix;
    var old: posix.stack_t = undefined;
    _ = posix.sigaltstack(null, &old) catch return;
    if (comptime @hasField(posix.stack_t, "ss_sp")) {
        alt_probe_sp = if (old.ss_sp) |p| @intFromPtr(p) else 0;
        alt_probe_size = old.ss_size;
        alt_probe_flags = @intCast(old.ss_flags);
    } else {
        const sp_ptr: ?*anyopaque = old.sp;
        alt_probe_sp = if (sp_ptr) |p| @intFromPtr(p) else 0;
        alt_probe_size = @intCast(old.size);
        alt_probe_flags = @intCast(old.flags);
    }
}

/// Worker body: call the imported probe (function 0), then return.
/// The worker itself is defined function 1, of type (i32) -> (), with
/// the same guest TLS declaration shape as the recycling fixture.
const alt_probe_worker = [_]u8{ 0x10, 0x00, 0x0B };

const AltProbeFixture = struct {
    types_list: [2]zygos.types.CompositeType,
    params: [1]zygos.types.ValType,
    no_params: [0]zygos.types.ValType,
    results: [0]zygos.types.ValType,
    memories: [1]zygos.module.MemoryType,
    imports: [1]zygos.module.Import,
    globals: [3]zygos.module.Global,
    exports: [3]zygos.module.Export,
    functions: [1]u32,
    codes: [1]zygos.module.FuncBody,
    locals: [1]zygos.module.Locals,
    size_buf: [8]u8,
    align_buf: [8]u8,
    base_buf: [8]u8,
    mod: zygos.Module,

    fn build(self: *AltProbeFixture, allocator: std.mem.Allocator) void {
        self.params = .{.i32};
        self.no_params = .{};
        self.results = .{};
        self.types_list = .{
            .{ .def = .{ .func = .{ .params = &self.params, .results = &self.results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
            .{ .def = .{ .func = .{ .params = &self.no_params, .results = &self.results } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
        };
        const mt = zygos.module.MemoryType{ .limits = .{ .min = 1, .max = 4, .shared = true } };
        self.memories = .{mt};
        self.imports = .{.{ .module = "env", .name = "probe_altstack", .desc = .{ .func = 1 } }};
        self.globals = .{
            .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = constExpr(&self.size_buf, 64) },
            .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = constExpr(&self.align_buf, 16) },
            .{ .type = .{ .val_type = .i32, .mutable = false }, .init_expr = constExpr(&self.base_buf, 1024) },
        };
        self.exports = .{
            .{ .name = "__tls_size", .desc = .{ .global = 0 } },
            .{ .name = "__tls_align", .desc = .{ .global = 1 } },
            .{ .name = "__tls_base", .desc = .{ .global = 2 } },
        };
        self.locals = .{.{ .count = 1, .type = .i32 }};
        self.functions = .{0};
        self.codes = .{.{ .code = &alt_probe_worker, .locals = &self.locals }};
        self.mod = .{
            .allocator = allocator,
            .types = &self.types_list,
            .imports = &self.imports,
            .functions = &self.functions,
            .tables = &.{},
            .memories = &self.memories,
            .globals = &self.globals,
            .exports = &self.exports,
            .start = null,
            .elements = &.{},
            .codes = &self.codes,
            .datas = &.{},
        };
    }
};

test "guest TLS runner: the alternate signal stack is installed while the guest runs" {
    // The alternate signal stack exists only on the POSIX runner.
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    alt_probe_calls = 0;
    alt_probe_sp = 0;
    alt_probe_size = 0;
    alt_probe_flags = 0;

    var fx: AltProbeFixture = undefined;
    fx.build(allocator);
    var store = try definedStore(allocator);
    defer deinitStore(&store);
    var linker = vm.Linker.init(allocator);
    defer linker.deinit();
    const probe_addr = try vm.createHostFunction(allocator, &store, .{ .params = &.{}, .results = &.{} }, probeAltStackHostFn, null);
    try linker.define("env", "probe_altstack", .{ .func = probe_addr });
    const instance = try zygos.instantiate(allocator, &store, &fx.mod, &linker);
    defer instance.deinit();
    const mem = &store.mems.items[instance.mem_addrs[0]];
    writeTemplate(mem);

    // Function 1 is the defined worker; function 0 is the imported
    // probe it calls. spawnAndWait returns only after the runner's
    // exit cleanup has decremented the active count, which is after
    // interp.run returned, so the probe's records are complete here.
    try spawnAndWait(&store, instance, 1, 0);

    std.debug.print("alt stack probe: calls={} sp=0x{x} size={} flags={}\n", .{ alt_probe_calls, alt_probe_sp, alt_probe_size, alt_probe_flags });
    try std.testing.expectEqual(@as(usize, 1), alt_probe_calls);
    // Installed, not disabled: a base pointer is present, the size is
    // the runner's 32 KiB block, and SS_DISABLE (2) is clear. On the
    // base the block-scoped defer had already disabled the stack
    // before the guest started, so all three observations differ.
    try std.testing.expect(alt_probe_sp != 0);
    try std.testing.expectEqual(@as(usize, 32 * 1024), alt_probe_size);
    try std.testing.expectEqual(@as(i64, 0), alt_probe_flags & 2);
}

test "guest TLS runner: alternate stack allocation failure still runs the exit cleanup" {
    // The alternate signal stack exists only on the POSIX runner; on
    // Windows the allocation this test fails is never made.
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var fx: Fixture = undefined;
    fx.build(allocator, 64, 16, false, &.{&quick_worker_2048});
    var store = try definedStore(allocator);
    var linker = vm.Linker.init(allocator);
    defer linker.deinit();
    const instance = try fx.instantiate(allocator, &store, &linker);
    const mem = &store.mems.items[instance.mem_addrs[0]];
    writeTemplate(mem);

    var failing = AltStackFailAllocator{ .backing = allocator };
    _ = try store.thread_manager.spawn(failing.allocator(), &store, instance, 0, 0);

    // The exit cleanup is the only path that returns the thread's
    // quota slot, and the drain on active_count observes it (the
    // cleanup releases the state entry and the TLS block before the
    // decrement). The gate comes before the teardown defers on
    // purpose: when the cleanup does not run, the store's teardown
    // waits for the count that never comes back, so failing here is
    // what keeps the broken code from hanging the suite.
    if (!waitActiveCount(&store, 0)) return error.ExitCleanupDidNotRun;
    defer deinitStore(&store);
    defer instance.deinit();

    // The failure was hit exactly once, in the runner.
    try std.testing.expectEqual(@as(usize, 1), failing.failed);
    // The worker never ran: its result word was never written.
    try std.testing.expectEqual(@as(i32, 0), readI32(mem.data, 2048));
    // And the TLS block went back to the free list: the next thread
    // recycles the first block instead of growing the arena.
    try spawnAndWait(&store, instance, 0, 1);
    try std.testing.expectEqual(@as(i32, 65536), readI32(mem.data, 2048 + 4));
    try std.testing.expectEqual(@as(usize, 131072), mem.data.len);
}
