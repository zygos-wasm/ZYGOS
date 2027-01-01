const std = @import("std");
const zygos = @import("zygos");

const Decoder = zygos.decoder.Decoder;
const Validator = zygos.validator.Validator;
const Module = zygos.module.Module;
const Limits = zygos.module.Limits;
const MemoryType = zygos.module.MemoryType;
const TableType = zygos.module.TableType;
const Import = zygos.module.Import;
const Store = zygos.vm.Store;
const Linker = zygos.vm.Linker;
const MemoryInstance = zygos.vm.MemoryInstance;
const TableInstance = zygos.vm.TableInstance;

const wasm_magic = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 };

fn decodeModule(allocator: std.mem.Allocator, bytes: []const u8) !Module {
    var dec = Decoder.init(bytes);
    return dec.decode(allocator);
}

test "limits coherence: memory64 max 65537 across decoder, validator, init, grow, and instantiate" {
    const allocator = std.testing.allocator;
    const wasm = wasm_magic ++ [_]u8{
        // Memory section: 1 memory, flags = 0x05 (is_64 | has_max), min = 1, max = 65537
        0x05, 0x06, 0x01, 0x05, 0x01, 0x81, 0x80, 0x04,
    };

    var mod = try decodeModule(allocator, &wasm);
    defer mod.deinit();

    try std.testing.expectEqual(@as(usize, 1), mod.memories.len);
    try std.testing.expectEqual(@as(u32, 1), mod.memories[0].limits.min);
    try std.testing.expectEqual(@as(?u32, 65537), mod.memories[0].limits.max);
    try std.testing.expect(mod.memories[0].limits.is_64);
    try std.testing.expect(!mod.memories[0].limits.shared);

    var val = Validator.init(allocator, &mod);
    try val.validate();

    var mem = try MemoryInstance.init(allocator, mod.memories[0].limits);
    defer mem.deinit(allocator);
    try std.testing.expectEqual(@as(i64, 1), try mem.grow(allocator, 1));
    try std.testing.expectEqual(@as(i64, -1), try mem.grow(allocator, std.math.maxInt(u64)));

    var store = Store.init(allocator);
    defer store.deinit();
    var linker = Linker.init(allocator);
    defer linker.deinit();

    const inst = try zygos.vm.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    try std.testing.expectEqual(@as(usize, 1), inst.mem_addrs.len);
    const inst_mem = store.mems.items[inst.mem_addrs[0]];
    try std.testing.expect(inst_mem.limits.is_64);
    try std.testing.expectEqual(@as(?u32, 65537), inst_mem.limits.max);
}

test "limits controls: memory32 boundaries, inverted bounds, and shared memory" {
    const allocator = std.testing.allocator;

    // Valid memory32 (memory 1 65536)
    {
        const wasm = wasm_magic ++ [_]u8{
            0x05, 0x06, 0x01, 0x01, 0x01, 0x80, 0x80, 0x04,
        };
        var mod = try decodeModule(allocator, &wasm);
        defer mod.deinit();

        var val = Validator.init(allocator, &mod);
        try val.validate();

        var mem = try MemoryInstance.init(allocator, mod.memories[0].limits);
        defer mem.deinit(allocator);

        var store = Store.init(allocator);
        defer store.deinit();
        var linker = Linker.init(allocator);
        defer linker.deinit();

        const inst = try zygos.vm.instantiate(allocator, &store, &mod, &linker);
        defer inst.deinit();
        try std.testing.expectEqual(@as(?u32, 65536), store.mems.items[inst.mem_addrs[0]].limits.max);
    }

    // Invalid memory32 (memory 1 65537)
    {
        const wasm = wasm_magic ++ [_]u8{
            0x05, 0x06, 0x01, 0x01, 0x01, 0x81, 0x80, 0x04,
        };
        var mod = try decodeModule(allocator, &wasm);
        defer mod.deinit();

        var val = Validator.init(allocator, &mod);
        try std.testing.expectError(error.InvalidMemoryAccess, val.validate());
        try std.testing.expectError(error.MemoryOutOfBounds, MemoryInstance.init(allocator, mod.memories[0].limits));

        var store = Store.init(allocator);
        defer store.deinit();
        var linker = Linker.init(allocator);
        defer linker.deinit();
        try std.testing.expectError(error.InvalidMemoryAccess, zygos.vm.instantiate(allocator, &store, &mod, &linker));
    }

    // Invalid memory32 (memory 65537)
    {
        const bad_limits: Limits = .{ .min = 65537, .max = null, .is_64 = false };
        var memories = [_]MemoryType{.{ .limits = bad_limits }};
        var mod = Module{ .allocator = allocator };
        mod.memories = &memories;

        var val = Validator.init(allocator, &mod);
        try std.testing.expectError(error.InvalidMemoryAccess, val.validate());
        try std.testing.expectError(error.MemoryOutOfBounds, MemoryInstance.init(allocator, bad_limits));
    }

    // Inverted bounds (memory 4 2) for i32 and i64
    {
        const wasm_i32 = wasm_magic ++ [_]u8{ 0x05, 0x04, 0x01, 0x01, 0x04, 0x02 };
        try std.testing.expectError(error.MalformedSection, decodeModule(allocator, &wasm_i32));

        const wasm_i64 = wasm_magic ++ [_]u8{ 0x05, 0x04, 0x01, 0x05, 0x04, 0x02 };
        try std.testing.expectError(error.MalformedSection, decodeModule(allocator, &wasm_i64));

        const inv_i32: Limits = .{ .min = 4, .max = 2, .is_64 = false };
        var mems_i32 = [_]MemoryType{.{ .limits = inv_i32 }};
        var mod_i32 = Module{ .allocator = allocator };
        mod_i32.memories = &mems_i32;
        var val_i32 = Validator.init(allocator, &mod_i32);
        try std.testing.expectError(error.InvalidMemoryAccess, val_i32.validate());
        try std.testing.expectError(error.MemoryOutOfBounds, MemoryInstance.init(allocator, inv_i32));

        const inv_i64: Limits = .{ .min = 4, .max = 2, .is_64 = true };
        var mems_i64 = [_]MemoryType{.{ .limits = inv_i64 }};
        var mod_i64 = Module{ .allocator = allocator };
        mod_i64.memories = &mems_i64;
        var val_i64 = Validator.init(allocator, &mod_i64);
        try std.testing.expectError(error.InvalidMemoryAccess, val_i64.validate());
        try std.testing.expectError(error.MemoryOutOfBounds, MemoryInstance.init(allocator, inv_i64));
    }

    // Shared memory with max is accepted; shared memory without max is rejected
    {
        const wasm_ok = wasm_magic ++ [_]u8{ 0x05, 0x04, 0x01, 0x03, 0x01, 0x04 };
        var mod = try decodeModule(allocator, &wasm_ok);
        defer mod.deinit();

        var val = Validator.init(allocator, &mod);
        try val.validate();

        var mem = try MemoryInstance.init(allocator, mod.memories[0].limits);
        defer mem.deinit(allocator);

        var store = Store.init(allocator);
        defer store.deinit();
        var linker = Linker.init(allocator);
        defer linker.deinit();
        const inst = try zygos.vm.instantiate(allocator, &store, &mod, &linker);
        defer inst.deinit();
        try std.testing.expect(store.mems.items[inst.mem_addrs[0]].limits.shared);

        const wasm_no_max = wasm_magic ++ [_]u8{ 0x05, 0x03, 0x01, 0x02, 0x01 };
        try std.testing.expectError(error.MalformedSection, decodeModule(allocator, &wasm_no_max));

        var bad_mems = [_]MemoryType{.{ .limits = .{ .min = 1, .max = null, .shared = true } }};
        var bad_mod = Module{ .allocator = allocator };
        bad_mod.memories = &bad_mems;
        var bad_val = Validator.init(allocator, &bad_mod);
        try std.testing.expectError(error.ValidationError, bad_val.validate());
    }
}

test "limits hardening: shared table without max rejected by decoder, validator, and init" {
    const allocator = std.testing.allocator;

    const wasm_no_max = wasm_magic ++ [_]u8{
        // Table section: 1 table, funcref, flags = 0x02 (shared, no max), min = 1
        0x04, 0x04, 0x01, 0x70, 0x02, 0x01,
    };
    try std.testing.expectError(error.MalformedSection, decodeModule(allocator, &wasm_no_max));

    const bad_limits: Limits = .{ .min = 1, .max = null, .shared = true };
    var tables = [_]TableType{.{ .ref_type = .funcref, .limits = bad_limits }};
    var mod = Module{ .allocator = allocator };
    mod.tables = &tables;

    var val = Validator.init(allocator, &mod);
    try std.testing.expectError(error.ValidationError, val.validate());
    try std.testing.expectError(error.TableOutOfBounds, TableInstance.init(allocator, .funcref, bad_limits));

    var imports = [_]Import{.{
        .module = "m",
        .name = "t",
        .desc = .{ .table = .{ .ref_type = .funcref, .limits = bad_limits } },
    }};
    var imp_mod = Module{ .allocator = allocator };
    imp_mod.imports = &imports;
    var imp_val = Validator.init(allocator, &imp_mod);
    try std.testing.expectError(error.ValidationError, imp_val.validate());
}

test "limits hardening: shared table with max rejected by decoder, validator, and init" {
    const allocator = std.testing.allocator;

    // Defined table32: flags = 0x03 (shared | has_max), min = 1, max = 10
    const wasm_def = wasm_magic ++ [_]u8{
        0x04, 0x05, 0x01, 0x70, 0x03, 0x01, 0x0a,
    };
    try std.testing.expectError(error.MalformedSection, decodeModule(allocator, &wasm_def));

    // Defined table64: flags = 0x07 (is_64 | shared | has_max), min = 1, max = 10
    const wasm_def64 = wasm_magic ++ [_]u8{
        0x04, 0x05, 0x01, 0x70, 0x07, 0x01, 0x0a,
    };
    try std.testing.expectError(error.MalformedSection, decodeModule(allocator, &wasm_def64));

    // Imported table: "m"."t", kind = table (0x01), funcref, flags = 0x03, min = 1, max = 10
    const wasm_imp = wasm_magic ++ [_]u8{
        0x02, 0x0a, 0x01, 0x01, 0x6d, 0x01, 0x74, 0x01, 0x70, 0x03, 0x01, 0x0a,
    };
    try std.testing.expectError(error.MalformedSection, decodeModule(allocator, &wasm_imp));

    const bad_limits: Limits = .{ .min = 1, .max = 10, .shared = true };
    var tables = [_]TableType{.{ .ref_type = .funcref, .limits = bad_limits }};
    var mod = Module{ .allocator = allocator };
    mod.tables = &tables;

    var val = Validator.init(allocator, &mod);
    try std.testing.expectError(error.ValidationError, val.validate());
    try std.testing.expectError(error.TableOutOfBounds, TableInstance.init(allocator, .funcref, bad_limits));

    var imports = [_]Import{.{
        .module = "m",
        .name = "t",
        .desc = .{ .table = .{ .ref_type = .funcref, .limits = bad_limits } },
    }};
    var imp_mod = Module{ .allocator = allocator };
    imp_mod.imports = &imports;
    var imp_val = Validator.init(allocator, &imp_mod);
    try std.testing.expectError(error.ValidationError, imp_val.validate());
}

test "limits controls: table ceilings, W3C cases, and aggregate instantiation cap" {
    const allocator = std.testing.allocator;

    // Valid (table 0 0xffff_ffff funcref)
    {
        const wasm = wasm_magic ++ [_]u8{
            0x04, 0x09, 0x01, 0x70, 0x01, 0x00, 0xff, 0xff, 0xff, 0xff, 0x0f,
        };
        var mod = try decodeModule(allocator, &wasm);
        defer mod.deinit();

        var val = Validator.init(allocator, &mod);
        try val.validate();

        var tbl = try TableInstance.init(allocator, .funcref, mod.tables[0].limits);
        defer tbl.deinit(allocator);

        var store = Store.init(allocator);
        defer store.deinit();
        var linker = Linker.init(allocator);
        defer linker.deinit();

        const inst = try zygos.vm.instantiate(allocator, &store, &mod, &linker);
        defer inst.deinit();
        try std.testing.expectEqual(@as(?u32, std.math.maxInt(u32)), store.tables.items[inst.table_addrs[0]].limits.max);
    }

    // Valid module definition (table 0xffff_ffff funcref), rejected at instantiation cap
    {
        const wasm = wasm_magic ++ [_]u8{
            0x04, 0x08, 0x01, 0x70, 0x00, 0xff, 0xff, 0xff, 0xff, 0x0f,
        };
        var mod = try decodeModule(allocator, &wasm);
        defer mod.deinit();

        var val = Validator.init(allocator, &mod);
        try val.validate();

        var store = Store.init(allocator);
        defer store.deinit();
        var linker = Linker.init(allocator);
        defer linker.deinit();
        try std.testing.expectError(error.ValidationError, zygos.vm.instantiate(allocator, &store, &mod, &linker));
    }

    // Inverted table bounds (table 5 2 funcref)
    {
        const wasm = wasm_magic ++ [_]u8{
            0x04, 0x05, 0x01, 0x70, 0x01, 0x05, 0x02,
        };
        try std.testing.expectError(error.MalformedSection, decodeModule(allocator, &wasm));

        const inv_limits: Limits = .{ .min = 5, .max = 2 };
        var tables = [_]TableType{.{ .ref_type = .funcref, .limits = inv_limits }};
        var mod = Module{ .allocator = allocator };
        mod.tables = &tables;

        var val = Validator.init(allocator, &mod);
        try std.testing.expectError(error.InvalidTableAccess, val.validate());
        try std.testing.expectError(error.TableOutOfBounds, TableInstance.init(allocator, .funcref, inv_limits));
    }

    // Two tables totaling 10_000_002 initial elements exceed aggregate instantiation cap
    {
        var tables = [_]TableType{
            .{ .ref_type = .funcref, .limits = .{ .min = 5_000_001, .max = null } },
            .{ .ref_type = .funcref, .limits = .{ .min = 5_000_001, .max = null } },
        };
        var mod = Module{ .allocator = allocator };
        mod.tables = &tables;

        var val = Validator.init(allocator, &mod);
        try val.validate();

        var store = Store.init(allocator);
        defer store.deinit();
        var linker = Linker.init(allocator);
        defer linker.deinit();
        try std.testing.expectError(error.ValidationError, zygos.vm.instantiate(allocator, &store, &mod, &linker));
    }

    // TableInstance.grow respects declared max and u32 ceiling without overflowing
    {
        var tbl = try TableInstance.init(allocator, .funcref, .{ .min = 1, .max = 4 });
        defer tbl.deinit(allocator);
        try std.testing.expectEqual(@as(i32, 1), try TableInstance.grow(allocator, &tbl, 2, null));
        try std.testing.expectEqual(@as(i32, -1), try TableInstance.grow(allocator, &tbl, 2, null));
        try std.testing.expectEqual(@as(i32, -1), try TableInstance.grow(allocator, &tbl, std.math.maxInt(u32), null));
    }
}
