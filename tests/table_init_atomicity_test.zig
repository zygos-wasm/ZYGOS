//! Discriminating tests for table.init atomicity, GC/incompatible element
//! handling, sibling segment/table/array initializers, constant-expression
//! allocation ceilings, and bulk-memory/table regression controls.

const std = @import("std");
const zygos = @import("zygos");

const vm = zygos.vm;
const types = zygos.types;
const module_mod = zygos.module;

fn appendUleb(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, value: u32) !void {
    var v = value;
    while (true) {
        var b: u8 = @intCast(v & 0x7F);
        v >>= 7;
        if (v != 0) b |= 0x80;
        try buf.append(alloc, b);
        if (v == 0) break;
    }
}

fn appendSection(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, id: u8, payload: []const u8) !void {
    try buf.append(alloc, id);
    try appendUleb(buf, alloc, @intCast(payload.len));
    try buf.appendSlice(alloc, payload);
}

fn buildDepth65Expr(alloc: std.mem.Allocator) ![]u8 {
    var expr: std.ArrayList(u8) = .empty;
    errdefer expr.deinit(alloc);
    for (0..65) |_| {
        try expr.appendSlice(alloc, &[_]u8{ 0x41, 0x01 }); // i32.const 1
    }
    try expr.append(alloc, 0x0B); // end
    return expr.toOwnedSlice(alloc);
}

fn buildBaseFuncModule(alloc: std.mem.Allocator, func_bodies: []const []const u8, table_rt: types.RefType, table_min: u32) ![]u8 {
    var wasm: std.ArrayList(u8) = .empty;
    errdefer wasm.deinit(alloc);
    try wasm.appendSlice(alloc, &[_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });

    // Type 0: () -> ()
    try appendSection(&wasm, alloc, 1, &[_]u8{ 0x01, 0x60, 0x00, 0x00 });

    var func_sec: std.ArrayList(u8) = .empty;
    defer func_sec.deinit(alloc);
    try appendUleb(&func_sec, alloc, @intCast(func_bodies.len));
    for (0..func_bodies.len) |_| try func_sec.append(alloc, 0x00);
    try appendSection(&wasm, alloc, 3, func_sec.items);

    var tbl_sec: std.ArrayList(u8) = .empty;
    defer tbl_sec.deinit(alloc);
    try tbl_sec.append(alloc, 0x01);
    const rt_byte: u8 = switch (table_rt) {
        .funcref => 0x70,
        .externref => 0x6F,
        .anyref => 0x6E,
        .structref => 0x6B,
        .arrayref => 0x6A,
        else => unreachable,
    };
    try tbl_sec.append(alloc, rt_byte);
    try tbl_sec.append(alloc, 0x00);
    try appendUleb(&tbl_sec, alloc, table_min);
    try appendSection(&wasm, alloc, 4, tbl_sec.items);

    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(alloc);
    try appendUleb(&code_sec, alloc, @intCast(func_bodies.len));
    for (func_bodies) |body| {
        try appendUleb(&code_sec, alloc, @intCast(body.len));
        try code_sec.appendSlice(alloc, body);
    }
    try appendSection(&wasm, alloc, 10, code_sec.items);
    return wasm.toOwnedSlice(alloc);
}

test "table.init atomicity: depth-65 failure leaves all table slots untouched" {
    const a = std.testing.allocator;
    const body_noop = [_]u8{ 0x00, 0x0B };
    const body_init = [_]u8{
        0x00, // 0 locals
        0x41, 0x00, // d = 0
        0x41, 0x00, // s = 0
        0x41, 0x03, // n = 3
        0xFC, 0x0C, 0x00, 0x00, // table.init elem=0 table=0
        0x0B,
    };
    const wasm = try buildBaseFuncModule(a, &.{ &body_noop, &body_noop, &body_noop, &body_init }, .funcref, 4);
    defer a.free(wasm);

    var dec = zygos.Decoder.init(wasm);
    var mod = try dec.decode(a);
    defer mod.deinit();

    const overflow_expr = try buildDepth65Expr(a);
    defer a.free(overflow_expr);

    const e0 = [_]u8{ 0xD2, 0x01, 0x0B }; // ref.func 1
    const e1 = [_]u8{ 0xD2, 0x02, 0x0B }; // ref.func 2
    var exprs = [_][]const u8{ &e0, &e1, overflow_expr };
    var func_idxs = [_]u32{ 1, 2, 0 };
    var elems = [_]module_mod.Element{.{
        .table_index = 0,
        .offset_expr = &.{},
        .func_indices = &func_idxs,
        .init_exprs = &exprs,
        .ref_type = .funcref,
        .passive = true,
    }};
    const saved_elems = mod.elements;
    mod.elements = &elems;
    defer mod.elements = saved_elems;

    var store = vm.Store.init(a);
    defer store.deinit();
    var linker = vm.Linker.init(a);
    defer linker.deinit();

    const inst = try vm.instantiateUnchecked(a, &store, &mod, &linker);
    defer inst.deinit();

    const table = &store.tables.items[inst.table_addrs[0]];
    const sentinel = inst.func_addrs[0];
    @memset(table.elements, sentinel);

    const err = vm.invokeFunction(a, &store, inst.func_addrs[3], &.{});
    try std.testing.expectError(error.IntegerOverflow, err);

    for (table.elements, 0..) |slot, i| {
        if (slot != sentinel) {
            std.debug.print("table slot {d} mutated to {?d} (expected sentinel {d})\n", .{ i, slot, sentinel });
            return error.TestUnexpectedResult;
        }
    }
}

test "table.init typing: incompatible value traps atomically and valid GC values are preserved" {
    const a = std.testing.allocator;

    // Part A: incompatible value (i32.const 42) in a funcref element segment must error with TypeMismatch.
    {
        const body_noop = [_]u8{ 0x00, 0x0B };
        const body_init = [_]u8{ 0x00, 0x41, 0x00, 0x41, 0x00, 0x41, 0x02, 0xFC, 0x0C, 0x00, 0x00, 0x0B };
        const wasm = try buildBaseFuncModule(a, &.{ &body_noop, &body_noop, &body_init }, .funcref, 3);
        defer a.free(wasm);

        var dec = zygos.Decoder.init(wasm);
        var mod = try dec.decode(a);
        defer mod.deinit();

        const e0 = [_]u8{ 0xD2, 0x01, 0x0B }; // ref.func 1
        const e1 = [_]u8{ 0x41, 0x2A, 0x0B }; // i32.const 42 (incompatible with funcref)
        var exprs = [_][]const u8{ &e0, &e1 };
        var func_idxs = [_]u32{ 1, 0 };
        var elems = [_]module_mod.Element{.{
            .table_index = 0,
            .offset_expr = &.{},
            .func_indices = &func_idxs,
            .init_exprs = &exprs,
            .ref_type = .funcref,
            .passive = true,
        }};
        const saved_elems = mod.elements;
        mod.elements = &elems;
        defer mod.elements = saved_elems;

        var store = vm.Store.init(a);
        defer store.deinit();
        var linker = vm.Linker.init(a);
        defer linker.deinit();

        const inst = try vm.instantiateUnchecked(a, &store, &mod, &linker);
        defer inst.deinit();

        const table = &store.tables.items[inst.table_addrs[0]];
        const sentinel = inst.func_addrs[0];
        @memset(table.elements, sentinel);

        try std.testing.expectError(error.TypeMismatch, vm.invokeFunction(a, &store, inst.func_addrs[2], &.{}));
        for (table.elements) |slot| {
            try std.testing.expectEqual(@as(?u32, sentinel), slot);
        }
    }

    // Part B: valid GC values (struct.new and ref.i31) into an anyref table must be preserved non-null.
    {
        var wasm: std.ArrayList(u8) = .empty;
        defer wasm.deinit(a);
        try wasm.appendSlice(a, &[_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
        // Type 0: () -> (); Type 1: struct { i32 }
        try appendSection(&wasm, a, 1, &[_]u8{ 0x02, 0x60, 0x00, 0x00, 0x5F, 0x01, 0x7F, 0x00 });
        try appendSection(&wasm, a, 3, &[_]u8{ 0x01, 0x00 });
        // Table 0: anyref min=2
        try appendSection(&wasm, a, 4, &[_]u8{ 0x01, 0x6E, 0x00, 0x02 });
        const body_init = [_]u8{ 0x00, 0x41, 0x00, 0x41, 0x00, 0x41, 0x02, 0xFC, 0x0C, 0x00, 0x00, 0x0B };
        try appendSection(&wasm, a, 10, &[_]u8{ 0x01, @intCast(body_init.len) } ++ body_init);

        var dec = zygos.Decoder.init(wasm.items);
        var mod = try dec.decode(a);
        defer mod.deinit();

        const e0 = [_]u8{ 0x41, 0x2A, 0xFB, 0x00, 0x01, 0x0B }; // i32.const 42; struct.new 1
        const e1 = [_]u8{ 0x41, 0x09, 0xFB, 0x1C, 0x0B }; // i32.const 9; ref.i31
        var exprs = [_][]const u8{ &e0, &e1 };
        var func_idxs = [_]u32{ 0, 0 };
        var elems = [_]module_mod.Element{.{
            .table_index = 0,
            .offset_expr = &.{},
            .func_indices = &func_idxs,
            .init_exprs = &exprs,
            .ref_type = .anyref,
            .passive = true,
        }};
        const saved_elems = mod.elements;
        mod.elements = &elems;
        defer mod.elements = saved_elems;

        var store = vm.Store.init(a);
        defer store.deinit();
        var linker = vm.Linker.init(a);
        defer linker.deinit();

        const inst = try vm.instantiateUnchecked(a, &store, &mod, &linker);
        defer inst.deinit();

        const res = try vm.invokeFunction(a, &store, inst.func_addrs[0], &.{});
        a.free(res);

        const table = &store.tables.items[inst.table_addrs[0]];
        try std.testing.expect(table.elements[0] != null);
        try std.testing.expectEqual(@as(?u32, 9), table.elements[1]);
    }
}

test "sibling initActiveSegments: active element failure leaves imported table untouched" {
    const a = std.testing.allocator;
    const body_noop = [_]u8{ 0x00, 0x0B };

    var store = vm.Store.init(a);
    defer store.deinit();

    // Host-owned imported funcref table with 3 slots initialized to sentinel 77.
    const t_inst = try vm.TableInstance.init(a, .funcref, .{ .min = 3, .max = 3 });
    const t_addr: u32 = @intCast(store.tables.items.len);
    try store.tables.append(a, t_inst);
    const sentinel: u32 = 77;
    @memset(store.tables.items[t_addr].elements, sentinel);

    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(a);
    try wasm.appendSlice(a, &[_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
    try appendSection(&wasm, a, 1, &[_]u8{ 0x01, 0x60, 0x00, 0x00 });
    // Import table "env"."tbl" funcref min=3
    try appendSection(&wasm, a, 2, &[_]u8{
        0x01, 0x03, 'e',  'n',  'v', 0x03, 't', 'b', 'l',
        0x01, 0x70, 0x00, 0x03,
    });
    try appendSection(&wasm, a, 3, &[_]u8{ 0x01, 0x00 });
    try appendSection(&wasm, a, 10, &[_]u8{ 0x01, @intCast(body_noop.len) } ++ body_noop);

    var dec = zygos.Decoder.init(wasm.items);
    var mod = try dec.decode(a);
    defer mod.deinit();

    const overflow_expr = try buildDepth65Expr(a);
    defer a.free(overflow_expr);

    const off_expr = [_]u8{ 0x41, 0x00, 0x0B };
    const e0 = [_]u8{ 0xD2, 0x00, 0x0B }; // ref.func 0
    var exprs = [_][]const u8{ &e0, overflow_expr };
    var func_idxs = [_]u32{ 0, 0 };
    var elems = [_]module_mod.Element{.{
        .table_index = 0,
        .offset_expr = &off_expr,
        .func_indices = &func_idxs,
        .init_exprs = &exprs,
        .ref_type = .funcref,
        .passive = false,
    }};
    const saved_elems = mod.elements;
    mod.elements = &elems;
    defer mod.elements = saved_elems;

    var linker = vm.Linker.init(a);
    defer linker.deinit();
    try linker.define("env", "tbl", .{ .table = t_addr });

    try std.testing.expectError(error.IntegerOverflow, vm.instantiateUnchecked(a, &store, &mod, &linker));
    for (store.tables.items[t_addr].elements) |slot| {
        try std.testing.expectEqual(@as(?u32, sentinel), slot);
    }
}

test "sibling instantiate table init_expr: GC value preserved and incompatible value rejected" {
    const a = std.testing.allocator;

    // Valid GC struct.new initializer on structref table.
    {
        var wasm: std.ArrayList(u8) = .empty;
        defer wasm.deinit(a);
        try wasm.appendSlice(a, &[_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
        try appendSection(&wasm, a, 1, &[_]u8{ 0x01, 0x5F, 0x01, 0x7F, 0x00 }); // type 0: struct { i32 }
        // Table 0 with init expr (0x40 0x00): structref min=2, init = struct.new 0 (i32.const 5)
        try appendSection(&wasm, a, 4, &[_]u8{
            0x01, 0x40, 0x00, 0x6B, 0x00, 0x02,
            0x41, 0x05, 0xFB, 0x00, 0x00, 0x0B,
        });

        var dec = zygos.Decoder.init(wasm.items);
        var mod = try dec.decode(a);
        defer mod.deinit();

        var store = vm.Store.init(a);
        defer store.deinit();
        var linker = vm.Linker.init(a);
        defer linker.deinit();

        const inst = try vm.instantiateUnchecked(a, &store, &mod, &linker);
        defer inst.deinit();

        const tbl = &store.tables.items[inst.table_addrs[0]];
        try std.testing.expect(tbl.elements[0] != null);
        try std.testing.expectEqual(tbl.elements[0], tbl.elements[1]);
    }

    // Incompatible i32.const initializer on funcref table.
    {
        var wasm: std.ArrayList(u8) = .empty;
        defer wasm.deinit(a);
        try wasm.appendSlice(a, &[_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
        try appendSection(&wasm, a, 4, &[_]u8{
            0x01, 0x40, 0x00, 0x70, 0x00, 0x02,
            0x41, 0x07, 0x0B,
        });

        var dec = zygos.Decoder.init(wasm.items);
        var mod = try dec.decode(a);
        defer mod.deinit();

        var store = vm.Store.init(a);
        defer store.deinit();
        var linker = vm.Linker.init(a);
        defer linker.deinit();

        try std.testing.expectError(error.TypeMismatch, vm.instantiateUnchecked(a, &store, &mod, &linker));
    }
}

test "sibling array.init_elem atomicity: depth-65 failure leaves array untouched" {
    const a = std.testing.allocator;
    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(a);
    try wasm.appendSlice(a, &[_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
    // Type 0: () -> (); Type 1: array (mut funcref)
    try appendSection(&wasm, a, 1, &[_]u8{ 0x02, 0x60, 0x00, 0x00, 0x5E, 0x70, 0x01 });
    try appendSection(&wasm, a, 3, &[_]u8{ 0x01, 0x00 });
    // Global 0: (mut (ref null 1)) initialized to ref.null 1
    try appendSection(&wasm, a, 6, &[_]u8{ 0x01, 0x63, 0x01, 0x01, 0xD0, 0x01, 0x0B });
    // Func 0: init array.init_elem(dst=global.get 0, d=0, s=0, n=3)
    const body = [_]u8{
        0x00,
        0x23, 0x00, // global.get 0
        0x41, 0x00, // d = 0
        0x41, 0x00, // s = 0
        0x41, 0x03, // n = 3
        0xFB, 0x13, 0x01, 0x00, // array.init_elem type=1 elem=0
        0x0B,
    };
    try appendSection(&wasm, a, 10, &[_]u8{ 0x01, @intCast(body.len) } ++ body);

    var dec = zygos.Decoder.init(wasm.items);
    var mod = try dec.decode(a);
    defer mod.deinit();

    const overflow_expr = try buildDepth65Expr(a);
    defer a.free(overflow_expr);

    const e0 = [_]u8{ 0xD2, 0x00, 0x0B };
    const e1 = [_]u8{ 0xD2, 0x00, 0x0B };
    var exprs = [_][]const u8{ &e0, &e1, overflow_expr };
    var func_idxs = [_]u32{ 0, 0, 0 };
    var elems = [_]module_mod.Element{.{
        .table_index = 0,
        .offset_expr = &.{},
        .func_indices = &func_idxs,
        .init_exprs = &exprs,
        .ref_type = .funcref,
        .passive = true,
    }};
    const saved_elems = mod.elements;
    mod.elements = &elems;
    defer mod.elements = saved_elems;

    var store = vm.Store.init(a);
    defer store.deinit();
    var linker = vm.Linker.init(a);
    defer linker.deinit();

    const inst = try vm.instantiateUnchecked(a, &store, &mod, &linker);
    defer inst.deinit();

    const sentinel = types.Value{ .funcref = 999 };
    const arr_id = try store.gc_heap.allocArray(1, 3, sentinel);
    store.globals.items[inst.global_addrs[0]].value = .{ .arrayref = @ptrFromInt(arr_id) };

    try std.testing.expectError(error.IntegerOverflow, vm.invokeFunction(a, &store, inst.func_addrs[0], &.{}));
    const arr_elems = try store.gc_heap.getArray(arr_id);
    for (arr_elems) |el| {
        try std.testing.expectEqual(@as(?u32, 999), el.funcref);
    }
}

test "const_expr allocation ceiling: single, cumulative, and legitimate allocations" {
    const a = std.testing.allocator;
    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(a);
    try wasm.appendSlice(a, &[_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
    // Type 0: array (mut i32); Type 1: struct { (ref null 0), (ref null 0) }
    try appendSection(&wasm, a, 1, &[_]u8{
        0x02,
        0x5E,
        0x7F,
        0x01,
        0x5F,
        0x02,
        0x63,
        0x00,
        0x00,
        0x63,
        0x00,
        0x00,
    });

    var dec = zygos.Decoder.init(wasm.items);
    var mod = try dec.decode(a);
    defer mod.deinit();

    var store = vm.Store.init(a);
    defer store.deinit();
    var linker = vm.Linker.init(a);
    defer linker.deinit();

    const inst = try vm.instantiateUnchecked(a, &store, &mod, &linker);
    defer inst.deinit();

    const before_idx = store.gc_heap.global_index;

    // 1. Single array.new_default of 65,537 elements (> 65,536 ceiling) fails without allocation.
    const single_over = [_]u8{ 0x41, 0x81, 0x80, 0x04, 0xFB, 0x07, 0x00, 0x0B }; // i32.const 65537; array.new_default 0; end
    try std.testing.expectError(error.GcHeapExhausted, vm.evaluateConstExpr(a, &store, inst, &single_over));
    try std.testing.expectEqual(before_idx, store.gc_heap.global_index);

    // 2. Huge single-allocation bomb (0x7FFFFFFF elements) rejects immediately without allocating.
    const huge_bomb = [_]u8{ 0x41, 0xFF, 0xFF, 0xFF, 0xFF, 0x07, 0xFB, 0x07, 0x00, 0x0B }; // i32.const 0x7FFFFFFF; array.new_default 0; end
    try std.testing.expectError(error.GcHeapExhausted, vm.evaluateConstExpr(a, &store, inst, &huge_bomb));
    try std.testing.expectEqual(before_idx, store.gc_heap.global_index);

    // 3. Cumulative two arrays of 40,000 elements each (80,000 > 65,536) fails on second allocation.
    const cum_over = [_]u8{
        0x41, 0xC0, 0xB8, 0x02, 0xFB, 0x07, 0x00, // i32.const 40000; array.new_default 0
        0x41, 0xC0, 0xB8, 0x02, 0xFB, 0x07, 0x00, // i32.const 40000; array.new_default 0
        0xFB, 0x00, 0x01, // struct.new 1
        0x0B,
    };
    try std.testing.expectError(error.GcHeapExhausted, vm.evaluateConstExpr(a, &store, inst, &cum_over));

    // 4. Legitimate array.new_default of 64 elements succeeds cleanly.
    const ok_expr = [_]u8{ 0x41, 0xC0, 0x00, 0xFB, 0x07, 0x00, 0x0B }; // i32.const 64 (signed LEB128); array.new_default 0; end
    const ok_val = try vm.evaluateConstExpr(a, &store, inst, &ok_expr);
    try std.testing.expect(ok_val == .arrayref and ok_val.arrayref != null);
    const elems = try store.gc_heap.getArray(@intFromPtr(ok_val.arrayref.?));
    try std.testing.expectEqual(@as(usize, 64), elems.len);
}

test "bulk regression controls: table.copy, memory.init, and memory.copy remain atomic" {
    const a = std.testing.allocator;
    var wasm: std.ArrayList(u8) = .empty;
    defer wasm.deinit(a);
    try wasm.appendSlice(a, &[_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
    try appendSection(&wasm, a, 1, &[_]u8{ 0x01, 0x60, 0x00, 0x00 });
    try appendSection(&wasm, a, 3, &[_]u8{ 0x03, 0x00, 0x00, 0x00 });
    try appendSection(&wasm, a, 4, &[_]u8{ 0x01, 0x70, 0x00, 0x04 });
    try appendSection(&wasm, a, 5, &[_]u8{ 0x01, 0x00, 0x01 });
    // Data count = 1
    try appendSection(&wasm, a, 12, &[_]u8{0x01});
    // Func 0: table.copy valid (d=2, s=0, n=2) then OOB (d=3, s=0, n=2)
    const f0 = [_]u8{
        0x00,
        0x41,
        0x02,
        0x41,
        0x00,
        0x41,
        0x02,
        0xFC,
        0x0E,
        0x00,
        0x00,
        0x41,
        0x03,
        0x41,
        0x00,
        0x41,
        0x02,
        0xFC,
        0x0E,
        0x00,
        0x00,
        0x0B,
    };
    // Func 1: memory.init valid (d=0, s=0, n=4) then OOB (d=65534, s=0, n=4)
    const f1 = [_]u8{
        0x00,
        0x41,
        0x00,
        0x41,
        0x00,
        0x41,
        0x04,
        0xFC,
        0x08,
        0x00,
        0x00,
        0x41,
        0xFE,
        0xFF,
        0x03,
        0x41,
        0x00,
        0x41,
        0x04,
        0xFC,
        0x08,
        0x00,
        0x00,
        0x0B,
    };
    // Func 2: memory.copy valid (d=16, s=0, n=4) then OOB (d=65534, s=0, n=4)
    const f2 = [_]u8{
        0x00,
        0x41,
        0x10,
        0x41,
        0x00,
        0x41,
        0x04,
        0xFC,
        0x0A,
        0x00,
        0x00,
        0x41,
        0xFE,
        0xFF,
        0x03,
        0x41,
        0x00,
        0x41,
        0x04,
        0xFC,
        0x0A,
        0x00,
        0x00,
        0x0B,
    };
    var code_sec: std.ArrayList(u8) = .empty;
    defer code_sec.deinit(a);
    try code_sec.append(a, 3);
    for ([_][]const u8{ &f0, &f1, &f2 }) |fb| {
        try appendUleb(&code_sec, a, @intCast(fb.len));
        try code_sec.appendSlice(a, fb);
    }
    try appendSection(&wasm, a, 10, code_sec.items);
    // Passive data segment "ABCD"
    try appendSection(&wasm, a, 11, &[_]u8{ 0x01, 0x01, 0x04, 'A', 'B', 'C', 'D' });

    var dec = zygos.Decoder.init(wasm.items);
    var mod = try dec.decode(a);
    defer mod.deinit();

    var store = vm.Store.init(a);
    defer store.deinit();
    var linker = vm.Linker.init(a);
    defer linker.deinit();

    const inst = try vm.instantiate(a, &store, &mod, &linker);
    defer inst.deinit();

    const tbl = &store.tables.items[inst.table_addrs[0]];
    tbl.elements[0] = 10;
    tbl.elements[1] = 20;
    tbl.elements[2] = 30;
    tbl.elements[3] = 40;
    try std.testing.expectError(error.TableOutOfBounds, vm.invokeFunction(a, &store, inst.func_addrs[0], &.{}));
    try std.testing.expectEqual(@as(?u32, 10), tbl.elements[2]);
    try std.testing.expectEqual(@as(?u32, 20), tbl.elements[3]);

    const mem = &store.mems.items[inst.mem_addrs[0]];
    mem.data[65534] = 0xEE;
    mem.data[65535] = 0xFF;
    try std.testing.expectError(error.MemoryOutOfBounds, vm.invokeFunction(a, &store, inst.func_addrs[1], &.{}));
    try std.testing.expectEqualStrings("ABCD", mem.data[0..4]);
    try std.testing.expectEqual(@as(u8, 0xEE), mem.data[65534]);
    try std.testing.expectEqual(@as(u8, 0xFF), mem.data[65535]);

    try std.testing.expectError(error.MemoryOutOfBounds, vm.invokeFunction(a, &store, inst.func_addrs[2], &.{}));
    try std.testing.expectEqualStrings("ABCD", mem.data[16..20]);
    try std.testing.expectEqual(@as(u8, 0xEE), mem.data[65534]);
    try std.testing.expectEqual(@as(u8, 0xFF), mem.data[65535]);
}
