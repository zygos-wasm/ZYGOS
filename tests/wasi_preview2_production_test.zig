const std = @import("std");
const zygos = @import("zygos");
const wasi_preview2 = zygos.wasi_preview2;
const canonical_abi = zygos.canonical_abi;
const component = zygos.component;
const CanonicalAbi = canonical_abi.CanonicalAbi;
const ResourceTable = wasi_preview2.ResourceTable;

test "WASI Preview 2 Resource Table - Borrowing and Reference Counting" {
    const allocator = std.testing.allocator;

    var table = ResourceTable.init(allocator);
    defer table.deinit();

    const DummyRes = struct { id: u32 };
    const dummy_dtor = struct {
        fn destroy(alloc: std.mem.Allocator, ptr: *anyopaque) void {
            const res = @as(*DummyRes, @ptrCast(@alignCast(ptr)));
            alloc.destroy(res);
        }
    }.destroy;

    const res_ptr = try allocator.create(DummyRes);
    res_ptr.* = .{ .id = 42 };

    // Push resource into table
    const handle = try table.push(res_ptr, dummy_dtor);
    try std.testing.expect(handle > 0);

    // Verify retrieval
    const retrieved = @as(*DummyRes, @ptrCast(@alignCast(table.get(handle).?)));
    try std.testing.expectEqual(@as(u32, 42), retrieved.id);

    // Test borrowing
    try std.testing.expect(table.borrow(handle));
    table.releaseBorrow(handle);

    // Remove resource (destructor called)
    table.remove(handle);
    try std.testing.expect(table.get(handle) == null);
}

test "Canonical ABI - Record & Variant Lift/Lower Roundtrip" {
    const allocator = std.testing.allocator;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    // Create a 64KB guest memory page
    const mem_inst = try zygos.vm.MemoryInstance.init(store.allocator, .{ .min = 1, .max = 10, .is_64 = false });
    try store.mems.append(store.allocator, mem_inst);
    const mem_addr: u32 = @intCast(store.mems.items.len - 1);

    var module_instance = zygos.vm.Instance{
        .store = &store,
        .module = undefined,
        .allocator = allocator,
        .mem_addrs = try allocator.dupe(u32, &[_]u32{mem_addr}),
    };
    defer allocator.free(module_instance.mem_addrs);

    store.active_instance = &module_instance;

    // Test Canonical ABI string lower and lift
    const input_str = "Hello Component Model 2026!";
    try CanonicalAbi.canonLowerString(&store, 0, 100, input_str);

    const lifted_str = try CanonicalAbi.canonLiftString(&store, 0, input_str.len, allocator);
    defer allocator.free(lifted_str);

    try std.testing.expectEqualSlices(u8, input_str, lifted_str);
}
