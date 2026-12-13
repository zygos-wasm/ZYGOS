const std = @import("std");
const zygos = @import("../zygos.zig");
const vm = zygos.vm;
const snapshot = vm.snapshot;

/// Fast Startup and Serverless Edge Adapters (AWS Lambda, Cloudflare Workers)
/// Minimizes static initialization latency and enables sub-millisecond CoW warm starts.
pub const EdgeAdapter = struct {
    allocator: std.mem.Allocator,
    store: *vm.Store,
    warm_snapshot: ?*snapshot.Snapshot = null,
    fallback_memory: ?[]u8 = null,
    is_warm: bool = false,

    pub fn init(allocator: std.mem.Allocator, store: *vm.Store) EdgeAdapter {
        return .{
            .allocator = allocator,
            .store = store,
        };
    }

    /// Prepares initial state for warm start (captures CoW memory backing and globals snapshot).
    pub fn freezeWarmState(self: *EdgeAdapter, inst: *vm.Instance) !void {
        const snap = try snapshot.Snapshot.create(self.allocator, self.store, inst);
        errdefer snap.deinit();

        var fallback_copy: ?[]u8 = null;
        errdefer if (fallback_copy) |buf| self.allocator.free(buf);

        if (snap.memory_backing == null and inst.mem_addrs.len > 0) {
            const mem_addr = inst.mem_addrs[0];
            if (mem_addr < self.store.mems.items.len) {
                const mem = &self.store.mems.items[mem_addr];
                if (mem.data.len > 0) {
                    fallback_copy = try self.allocator.dupe(u8, mem.data);
                }
            }
        }

        if (self.warm_snapshot) |old_snap| {
            old_snap.deinit();
        }
        if (self.fallback_memory) |old_mem| {
            self.allocator.free(old_mem);
        }

        self.warm_snapshot = snap;
        self.fallback_memory = fallback_copy;
        self.is_warm = true;
    }

    /// Handles an incoming Serverless / Edge invocation with sub-millisecond state restoration.
    pub fn handleEdgeInvocation(
        self: *EdgeAdapter,
        inst: *vm.Instance,
        func_name: []const u8,
        args: []const zygos.types.Value,
    ) ![]zygos.types.Value {
        const start_ns = @import("../debug/telemetry.zig").getNsTimestamp();

        if (self.warm_snapshot) |snap| {
            try self.store.restore(snap, inst);
            if (snap.memory_backing == null) {
                if (self.fallback_memory) |clean_mem| {
                    if (inst.mem_addrs.len > 0) {
                        const mem_addr = inst.mem_addrs[0];
                        if (mem_addr < self.store.mems.items.len) {
                            const mem = &self.store.mems.items[mem_addr];
                            const copy_len = @min(mem.data.len, clean_mem.len);
                            @memcpy(mem.data[0..copy_len], clean_mem[0..copy_len]);
                            if (mem.data.len > copy_len) {
                                @memset(mem.data[copy_len..], 0);
                            }
                        }
                    }
                }
            }
        }

        var func_addr: ?u32 = null;
        for (inst.exports) |exp| {
            if (std.mem.eql(u8, exp.name, func_name)) {
                if (exp.value == .func) func_addr = exp.value.func;
                break;
            }
        }
        const addr = func_addr orelse return error.FunctionNotFound;

        const results = try vm.invokeFunction(self.allocator, self.store, addr, args);

        const elapsed_us = @divTrunc(@import("../debug/telemetry.zig").getNsTimestamp() - start_ns, 1000);
        _ = elapsed_us;

        return results;
    }

    pub fn deinit(self: *EdgeAdapter) void {
        if (self.warm_snapshot) |snap| {
            snap.deinit();
            self.warm_snapshot = null;
        }
        if (self.fallback_memory) |buf| {
            self.allocator.free(buf);
            self.fallback_memory = null;
        }
        self.is_warm = false;
    }
};

test "EdgeAdapter: warm start invocation and snapshot restore" {
    const allocator = std.testing.allocator;

    // Minimal Wasm module: 1 mutable i32 global (init 10), 1 memory page, export "inc" () -> i32
    // "inc" increments global 0 by 1, stores it at addr 0, and returns the new value.
    const wasm_bytes = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // magic + version
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, // Type 0: () -> i32
        0x03, 0x02, 0x01, 0x00, // Func 0: type 0
        0x05, 0x03, 0x01, 0x00, 0x01, // Memory 0: min 1 page
        0x06, 0x06, 0x01, 0x7f, 0x01, 0x41, 0x0a, 0x0b, // Global 0: mut i32 = 10
        0x07, 0x07, 0x01, 0x03, 'i', 'n', 'c', 0x00, 0x00, // Export "inc" -> func 0
        0x0a, 0x14, 0x01, 0x12, 0x00, // Code section: 1 body of 18 bytes, 0 locals
        0x23, 0x00, // global.get 0
        0x41, 0x01, // i32.const 1
        0x6a, // i32.add
        0x24, 0x00, // global.set 0
        0x41, 0x00, // i32.const 0
        0x23, 0x00, // global.get 0
        0x36, 0x02, 0x00, // i32.store align=2 offset=0
        0x23, 0x00, // global.get 0
        0x0b, // end
    };

    var dec = zygos.Decoder.init(&wasm_bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    const inst = try vm.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    var adapter = EdgeAdapter.init(allocator, &store);
    defer adapter.deinit();

    try std.testing.expect(!adapter.is_warm);
    try adapter.freezeWarmState(inst);
    try std.testing.expect(adapter.is_warm);

    const res1 = try adapter.handleEdgeInvocation(inst, "inc", &.{});
    defer allocator.free(res1);
    try std.testing.expectEqual(@as(i32, 11), res1[0].i32);

    // Second invocation must restore frozen warm state (global == 10), returning 11 again
    const res2 = try adapter.handleEdgeInvocation(inst, "inc", &.{});
    defer allocator.free(res2);
    try std.testing.expectEqual(@as(i32, 11), res2[0].i32);
}
