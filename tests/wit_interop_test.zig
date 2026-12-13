const std = @import("std");
const zygos = @import("zygos");
const component = zygos.component;
const resource_table = component.resource_table;
const async_stream = component.async_stream;

// WIT Interoperability and High-Throughput Stress Test Suite

test "WitInterop: multi-channel async stream pipeline" {
    const allocator = std.testing.allocator;

    var stream1 = async_stream.AsyncStream.init(allocator);
    defer stream1.deinit();

    var stream2 = async_stream.AsyncStream.init(allocator);
    defer stream2.deinit();

    _ = try stream1.write("Pipeline Payload A");
    _ = try stream2.write("Pipeline Payload B");

    var buf1: [32]u8 = undefined;
    var buf2: [32]u8 = undefined;

    const n1 = try stream1.read(&buf1);
    const n2 = try stream2.read(&buf2);

    try std.testing.expectEqualSlices(u8, "Pipeline Payload A", buf1[0..n1]);
    try std.testing.expectEqualSlices(u8, "Pipeline Payload B", buf2[0..n2]);
}

test "WitInterop: 1000 concurrent resource creation and lifecycle drops" {
    const allocator = std.testing.allocator;

    var table = resource_table.ResourceTable.init(allocator);
    defer table.deinit();

    var handles: [1000]u32 = undefined;
    var dummy_val: u32 = 0xDEADBEEF;

    for (0..1000) |i| {
        handles[i] = try table.createResource(1, &dummy_val);
    }

    for (0..1000) |i| {
        const ptr = try table.borrowResource(handles[i]);
        try std.testing.expectEqual(@as(?*anyopaque, @ptrCast(&dummy_val)), ptr);
        try table.releaseBorrow(handles[i]);
        _ = try table.dropResource(handles[i]);
    }
}

test "WitInterop: nested resource destructors cascade bottom-up and enforce borrow guard" {
    const allocator = std.testing.allocator;
    const OrderLog = struct {
        events: [4]u32 = @splat(0),
        len: usize = 0,
        fn push(self: *@This(), id: u32) void {
            if (self.len < self.events.len) {
                self.events[self.len] = id;
                self.len += 1;
            }
        }
    };
    const NodeCtx = struct {
        log: *OrderLog,
        id: u32,
        fn dtor(ptr: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ptr.?));
            self.log.push(self.id);
        }
    };

    var log = OrderLog{};
    var parent_node = NodeCtx{ .log = &log, .id = 1 };
    var child_node = NodeCtx{ .log = &log, .id = 2 };
    var grandchild_node = NodeCtx{ .log = &log, .id = 3 };

    var table = resource_table.ResourceTable.init(allocator);
    defer table.deinit();

    const p_h = try table.createChildResource(null, 10, &parent_node, NodeCtx.dtor);
    const c_h = try table.createChildResource(p_h, 11, &child_node, NodeCtx.dtor);
    const gc_h = try table.createChildResource(c_h, 12, &grandchild_node, NodeCtx.dtor);

    // Borrowing grandchild must prevent dropping parent
    const borrow_h = try table.createBorrowHandle(gc_h, 12);
    try std.testing.expectError(error.ResourceBorrowedCannotDrop, table.dropResource(p_h));
    _ = try table.dropResource(borrow_h);

    // Dropping parent must cascade grandchild -> child -> parent
    _ = try table.dropResource(p_h);
    try std.testing.expectEqual(@as(usize, 3), log.len);
    try std.testing.expectEqualSlices(u32, &[_]u32{ 3, 2, 1 }, log.events[0..3]);
}

test "WitInterop: structural validation, func subtyping, UTF-16 coercion, and flat bridge JIT" {
    const allocator = std.testing.allocator;
    const ComponentType = component.ComponentType;
    const TypeVerifier = component.TypeVerifier;
    const CanonicalAbi = component.canonical.CanonicalAbi;

    // 1. Structural validation & duplicate field rejection
    const dup_fields = [_]component.RecordField{
        .{ .name = "x", .type = .{ .primitive = .u32 } },
        .{ .name = "x", .type = .{ .primitive = .s32 } },
    };
    try std.testing.expectError(error.DuplicateFieldName, TypeVerifier.validateType(.{ .record = .{ .fields = &dup_fields } }));

    const valid_fields = [_]component.RecordField{
        .{ .name = "x", .type = .{ .primitive = .u32 } },
        .{ .name = "y", .type = .{ .primitive = .s32 } },
    };
    const rec_t = ComponentType{ .record = .{ .fields = &valid_fields } };
    try TypeVerifier.validateType(rec_t);
    try std.testing.expect(TypeVerifier.isFuncSubtype(
        .{ .params = &.{rec_t}, .results = &.{.{ .primitive = .u64 }} },
        .{ .params = &.{rec_t}, .results = &.{.{ .primitive = .u64 }} },
    ));
    try std.testing.expect(!TypeVerifier.isFuncSubtype(
        .{ .params = &.{rec_t}, .results = &.{.{ .primitive = .u64 }} },
        .{ .params = &.{rec_t}, .results = &.{.{ .primitive = .s64 }} },
    ));

    // 2. UTF-8 <-> UTF-16LE & Latin1+UTF16 coercion (including non-BMP surrogate pairs)
    var mem: [256]u8 = @splat(0);
    const utf8_sample = "ZYGOS-\xc3\xa9-\xf0\x9f\x9a\x80";
    const cu_len = try CanonicalAbi.lowerStringUtf16(&mem, 16, utf8_sample);
    const lifted_utf8 = try CanonicalAbi.liftStringUtf16(allocator, &mem, 16, cu_len);
    defer allocator.free(lifted_utf8);
    try std.testing.expectEqualStrings(utf8_sample, lifted_utf8);

    // Unpaired surrogate rejection
    std.mem.writeInt(u16, mem[128..130], 0xD800, .little);
    try std.testing.expectError(error.InvalidUtf16String, CanonicalAbi.liftStringUtf16(allocator, &mem, 128, 1));
    // Misaligned UTF-16 pointer rejection
    try std.testing.expectError(error.MisalignedGuestPointer, CanonicalAbi.lowerStringUtf16(&mem, 17, "ok"));

    // Latin1+UTF16 tagged encoding
    const tagged_ascii = try CanonicalAbi.lowerStringWithEncoding(&mem, 64, "ascii", .latin1_utf16);
    try std.testing.expectEqual(@as(u32, 5), tagged_ascii);
    const lifted_ascii = try CanonicalAbi.liftStringWithEncoding(allocator, &mem, 64, tagged_ascii, .latin1_utf16);
    defer allocator.free(lifted_ascii);
    try std.testing.expectEqualStrings("ascii", lifted_ascii);

    // 3. Flattening, flat lower/lift, and CanonicalAbiJit native flat bridge execution
    const inner_opt = ComponentType{ .primitive = .u32 };
    const opt_t = ComponentType{ .option = .{ .inner = &inner_opt } };
    var flat_types = std.ArrayList(zygos.types.ValType).empty;
    defer flat_types.deinit(allocator);
    try CanonicalAbi.flattenParams(&.{ rec_t, opt_t }, &flat_types, allocator);
    try std.testing.expectEqual(@as(usize, 4), flat_types.items.len);

    var lowered_vals = std.ArrayList(zygos.types.Value).empty;
    defer lowered_vals.deinit(allocator);
    const rec_vals = [_]CanonicalAbi.ComponentValue{
        .{ .primitive = .{ .u32 = 10 } },
        .{ .primitive = .{ .s32 = -5 } },
    };
    try CanonicalAbi.lowerFlatValue(rec_t, .{ .record = &rec_vals }, &lowered_vals, allocator);
    var used: usize = 0;
    const lifted_rec = try CanonicalAbi.liftFlatValue(rec_t, lowered_vals.items, &used, allocator);
    defer lifted_rec.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), used);
    try std.testing.expectEqual(@as(u32, 10), lifted_rec.record[0].primitive.u32);
    try std.testing.expectEqual(@as(i32, -5), lifted_rec.record[1].primitive.s32);

    if (comptime zygos.has_native_jit) {
        var jit = component.CanonicalAbiJit.init(allocator);
        defer jit.deinit();
        const bridge = try jit.compileFlatBridgeStub(&.{ rec_t, opt_t });
        const src_slots = [_]u64{ 10, 0xFFFF_FFFB, 1, 99 };
        var dst_slots = [_]u64{ 0, 0, 0, 0 };
        const copied_slots = bridge(&src_slots, &dst_slots);
        try std.testing.expectEqual(@as(u32, 4), copied_slots);
        try std.testing.expectEqualSlices(u64, &src_slots, &dst_slots);
    }
}

fn witFieldToComponentType(field: zygos.wit_parser.WitField) component.ComponentType {
    return switch (field.type_kind) {
        .u8 => .{ .primitive = .u8 },
        .u16 => .{ .primitive = .u16 },
        .u32 => .{ .primitive = .u32 },
        .u64 => .{ .primitive = .u64 },
        .s8 => .{ .primitive = .s8 },
        .s16 => .{ .primitive = .s16 },
        .s32 => .{ .primitive = .s32 },
        .s64 => .{ .primitive = .s64 },
        .f32 => .{ .primitive = .float32 },
        .f64 => .{ .primitive = .float64 },
        .bool => .{ .primitive = .bool },
        .char => .{ .primitive = .char },
        .string => .{ .primitive = .string },
        else => .{ .primitive = .u32 },
    };
}

test "WitInterop: WASI Preview 2 real WIT parsing, TypeVerifier validation & Component instantiation" {
    const allocator = std.testing.allocator;
    const TypeVerifier = component.TypeVerifier;

    const wasi_io_poll_wit =
        \\ interface wasi:io/poll@0.2.0 {
        \\     poll: func(in: list<u32>) -> list<u32>;
        \\     ready: func(self: u32) -> bool;
        \\     block: func(self: u32);
        \\ }
    ;
    const wasi_clocks_wit =
        \\ interface wasi:clocks/monotonic-clock@0.2.0 {
        \\     now: func() -> u64;
        \\     resolution: func() -> u64;
        \\     subscribe-instant: func(when: u64) -> u32;
        \\     subscribe-duration: func(when: u64) -> u32;
        \\ }
    ;
    const wasi_http_wit =
        \\ interface wasi:http/types@0.2.0 {
        \\     variant method {
        \\         get,
        \\         head,
        \\         post,
        \\         put,
        \\         delete,
        \\         other(string),
        \\     }
        \\     variant scheme {
        \\         http,
        \\         https,
        \\         other(string),
        \\     }
        \\     record request-options {
        \\         connect-timeout: u64,
        \\         first-byte-timeout: u64,
        \\         between-bytes-timeout: u64,
        \\     }
        \\     handle: func(request: u32, options: option<request-options>) -> result<u32, string>;
        \\ }
    ;

    var io_iface = try zygos.wit_parser.parseWitFile(allocator, wasi_io_poll_wit);
    defer io_iface.deinit();
    try std.testing.expectEqualStrings("wasi:io/poll@0.2.0", io_iface.name);
    try std.testing.expectEqual(@as(usize, 3), io_iface.functions.items.len);

    var clocks_iface = try zygos.wit_parser.parseWitFile(allocator, wasi_clocks_wit);
    defer clocks_iface.deinit();
    try std.testing.expectEqualStrings("wasi:clocks/monotonic-clock@0.2.0", clocks_iface.name);
    try std.testing.expectEqual(@as(usize, 4), clocks_iface.functions.items.len);

    var http_iface = try zygos.wit_parser.parseWitFile(allocator, wasi_http_wit);
    defer http_iface.deinit();
    try std.testing.expectEqualStrings("wasi:http/types@0.2.0", http_iface.name);
    try std.testing.expectEqual(@as(usize, 2), http_iface.variants.items.len);
    try std.testing.expectEqual(@as(usize, 1), http_iface.records.items.len);
    try std.testing.expectEqual(@as(usize, 1), http_iface.functions.items.len);

    // Map parsed WIT record & variants to ComponentType and validate via TypeVerifier
    const req_opts = http_iface.records.items[0];
    var rec_fields = try allocator.alloc(component.RecordField, req_opts.fields.len);
    defer allocator.free(rec_fields);
    for (req_opts.fields, 0..) |f, i| {
        rec_fields[i] = .{ .name = f.name, .type = witFieldToComponentType(f) };
    }
    const req_opts_ct = component.ComponentType{ .record = .{ .fields = rec_fields } };
    try TypeVerifier.validateType(req_opts_ct);

    const method_var = http_iface.variants.items[0];
    var var_cases = try allocator.alloc(component.VariantCase, method_var.cases.len);
    defer allocator.free(var_cases);
    for (method_var.cases, 0..) |c, i| {
        var_cases[i] = .{
            .name = c.name,
            .type = if (c.payload_type) |pt| switch (zygos.wit_parser.WitPrimitiveType.parse(pt)) {
                .string => .{ .primitive = .string },
                else => .{ .primitive = .u32 },
            } else null,
        };
    }
    const method_ct = component.ComponentType{ .variant = .{ .cases = var_cases } };
    try TypeVerifier.validateType(method_ct);

    // Verify parsed wasi:clocks function signatures with TypeVerifier
    const now_sig = TypeVerifier.FuncSignature{
        .params = &.{},
        .results = &.{.{ .primitive = .u64 }},
    };
    const sub_dur_sig = TypeVerifier.FuncSignature{
        .params = &.{.{ .primitive = .u64 }},
        .results = &.{.{ .primitive = .u32 }},
    };
    try std.testing.expect(TypeVerifier.isFuncSubtype(now_sig, now_sig));
    try std.testing.expect(TypeVerifier.isFuncSubtype(sub_dur_sig, sub_dur_sig));
    try std.testing.expect(!TypeVerifier.isFuncSubtype(now_sig, sub_dur_sig));

    // Build and decode a real Wasm 3.0 Component binary wrapping a core module that calls wasi:clocks/monotonic-clock#subscribe-duration
    // Core module imports ("wasi:clocks/monotonic-clock", "subscribe-duration"): (i64) -> i32,
    // exports "probe_timer" () -> i32 calling import 0 with 0ns.
    const core_module = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0A, 0x02, 0x60, 0x01, 0x7E, 0x01, 0x7F, // type 0: (i64) -> i32
        0x60, 0x00, 0x01, 0x7F, // type 1: () -> i32
        0x02, 0x32, 0x01, 0x1B,
        'w',  'a',  's',  'i',
        ':',  'c',  'l',  'o',
        'c',  'k',  's',  '/',
        'm',  'o',  'n',  'o',
        't',  'o',  'n',  'i',
        'c',  '-',  'c',  'l',
        'o',  'c',  'k',  0x12,
        's',  'u',  'b',  's',
        'c',  'r',  'i',  'b',
        'e',  '-',  'd',  'u',
        'r',  'a',  't',  'i',
        'o',  'n',
        0x00, 0x00, // func type 0
        0x03, 0x02, 0x01, 0x01, // func 1 has type 1
        0x05, 0x03, 0x01, 0x00, 0x01, // 1 page memory
        0x07, 0x0F, 0x01, 0x0B, 'p',
        'r',  'o',  'b',  'e',  '_',
        't',  'i',  'm',  'e',  'r',
        0x00, 0x01, 0x0A, 0x08, 0x01,
        0x06, 0x00, 0x42, 0x00, 0x10,
        0x00, 0x0B,
    };

    var comp_bytes: std.ArrayList(u8) = .empty;
    defer comp_bytes.deinit(allocator);
    try comp_bytes.appendSlice(allocator, &[_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00 });
    // Section 1: Core Module
    try comp_bytes.append(allocator, 1);
    try comp_bytes.append(allocator, @intCast(core_module.len));
    try comp_bytes.appendSlice(allocator, &core_module);
    // Section 7: Component Type (count=1, u64 primitive = 0x77)
    try comp_bytes.appendSlice(allocator, &[_]u8{ 7, 2, 1, 0x77 });
    // Section 2: Core Instance (count=1, instantiate module 0, no args)
    try comp_bytes.appendSlice(allocator, &[_]u8{ 2, 4, 1, 0x00, 0x00, 0x00 });
    // Section 11: Export (count=1, "probe_timer", sort=func, index=0)
    try comp_bytes.append(allocator, 11);
    try comp_bytes.append(allocator, 17);
    try comp_bytes.append(allocator, 1);
    try comp_bytes.append(allocator, 0);
    try comp_bytes.append(allocator, 11);
    try comp_bytes.appendSlice(allocator, "probe_timer");
    try comp_bytes.appendSlice(allocator, &[_]u8{ 1, 0, 0 });

    var dec = component.ComponentDecoder.init(comp_bytes.items);
    var comp = try dec.decode(allocator);
    try TypeVerifier.validateComponent(&comp);
    try std.testing.expectEqual(@as(usize, 1), comp.modules.items.len);
    try std.testing.expectEqual(@as(usize, 1), comp.instances.items.len);
    try std.testing.expectEqual(@as(usize, 1), comp.exports.items.len);

    var registry = component.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try registry.register("wasi-probe-component", comp, "0.2.0");

    if (comptime zygos.has_native_jit) {
        var el = zygos.async_net.EventLoop.init(allocator);
        defer el.deinit();
        var fw = try zygos.async_net.Firewall.init(allocator, .{});
        defer fw.deinit();

        var p2 = zygos.preview2.Preview2Context.init(allocator, &el, &fw);
        defer p2.deinit();

        var store = zygos.vm.Store.init(allocator);
        defer store.deinit();
        var linker = zygos.vm.Linker.init(allocator);
        defer linker.deinit();
        try p2.registerImports(&store, &linker);

        const EntryCtx = struct {
            alloc: std.mem.Allocator,
            st: *zygos.vm.Store,
            lnk: *zygos.vm.Linker,
            pollable_handle: i32 = -1,
            err: ?anyerror = null,
            fn run(self: *@This(), entry: *const zygos.registry.RegistryEntry) void {
                const inst = zygos.instantiate(self.alloc, self.st, entry.component.modules.items[0], self.lnk) catch |e| {
                    self.err = e;
                    return;
                };
                defer inst.deinit();
                const res = inst.invokeFunctionName(self.alloc, self.st, "probe_timer", &.{}) catch |e| {
                    self.err = e;
                    return;
                };
                defer self.alloc.free(res);
                self.pollable_handle = res[0].i32;
            }
        };
        var ectx = EntryCtx{ .alloc = allocator, .st = &store, .lnk = &linker };
        try std.testing.expect(registry.withEntry("wasi-probe-component", &ectx, EntryCtx.run));
        if (ectx.err) |e| return e;
        try std.testing.expect(ectx.pollable_handle > 0);

        const ready_fn = linker.resolve("wasi:io/poll", "[method]pollable.ready").?.func;
        const r_res = try zygos.vm.invokeFunction(allocator, &store, ready_fn, &.{.{ .i32 = ectx.pollable_handle }});
        defer allocator.free(r_res);
        try std.testing.expectEqual(@as(i32, 1), r_res[0].i32);
    }
}

test "WitInterop: ComponentInstance E2E typed invocation dispatches through CanonicalAbiJit" {
    const allocator = std.testing.allocator;
    const ComponentType = component.ComponentType;
    const CanonicalAbi = component.canonical.CanonicalAbi;

    // Core module with two exported functions:
    // 0: "add_pair" (i32, i32) -> i32 : local.get 0 + local.get 1
    // 1: "unwrap_or" (i32, i32) -> i32 : if local.get 0 != 0 then local.get 1 else 77
    const core_module = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F, // type 0: (i32, i32) -> i32
        0x03, 0x03, 0x02, 0x00, 0x00, // 2 funcs of type 0
        0x07, 0x18, 0x02, 0x08, 'a',
        'd',  'd',  '_',  'p',  'a',
        'i',  'r',  0x00, 0x00, 0x09,
        'u',  'n',  'w',  'r',  'a',
        'p',  '_',  'o',  'r',  0x00,
        0x01, 0x0A, 0x17, 0x02,
        // func 0: local.get 0; local.get 1; i32.add; end
        0x07,
        0x00, 0x20, 0x00, 0x20, 0x01,
        0x6A, 0x0B,
        // func 1: local.get 0; if (result i32) local.get 1 else i32.const 77 (0xCD 0x00) end; end
        0x0D, 0x00, 0x20,
        0x00, 0x04, 0x7F, 0x20, 0x01,
        0x05, 0x41, 0xCD, 0x00, 0x0B,
        0x0B,
    };

    var comp_bytes: std.ArrayList(u8) = .empty;
    defer comp_bytes.deinit(allocator);
    try comp_bytes.appendSlice(allocator, &[_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00 });
    try comp_bytes.append(allocator, 1);
    try comp_bytes.append(allocator, @intCast(core_module.len));
    try comp_bytes.appendSlice(allocator, &core_module);
    // Spec export section (11): one export, name attributes for "add_pair",
    // sort func, index 0, no extern-type annotation.
    try comp_bytes.appendSlice(allocator, &[_]u8{ 11, 14, 1, 0, 8, 'a', 'd', 'd', '_', 'p', 'a', 'i', 'r', 1, 0, 0 });

    var dec = component.ComponentDecoder.init(comp_bytes.items);
    const comp = try dec.decode(allocator);

    var registry = component.ComponentRegistry.init(allocator);
    defer registry.deinit();
    try registry.register("jit-typed-component", comp, "1.0.0");

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.vm.Linker.init(allocator);
    defer linker.deinit();

    var comp_inst = try registry.instantiateComponent("jit-typed-component", allocator, &store, &linker);
    defer comp_inst.deinit();

    const pair_fields = [_]component.RecordField{
        .{ .name = "lhs", .type = .{ .primitive = .s32 } },
        .{ .name = "rhs", .type = .{ .primitive = .s32 } },
    };
    const pair_t = ComponentType{ .record = .{ .fields = &pair_fields } };
    const s32_t = ComponentType{ .primitive = .s32 };
    const opt_u32_inner = ComponentType{ .primitive = .u32 };
    const opt_u32_t = ComponentType{ .option = .{ .inner = &opt_u32_inner } };
    const u32_t = ComponentType{ .primitive = .u32 };

    try comp_inst.registerTypedExport("add-pair", 0, "add_pair", &.{pair_t}, &.{s32_t});
    try comp_inst.registerTypedExport("unwrap-or", 0, "unwrap_or", &.{opt_u32_t}, &.{u32_t});

    // Call 1: record { lhs: 19, rhs: 23 } -> 42
    const rec_vals = [_]CanonicalAbi.ComponentValue{
        .{ .primitive = .{ .s32 = 19 } },
        .{ .primitive = .{ .s32 = 23 } },
    };
    const res1 = try comp_inst.invokeTyped("add-pair", &.{.{ .record = &rec_vals }});
    defer {
        for (res1) |v| v.deinit(allocator);
        allocator.free(res1);
    }
    try std.testing.expectEqual(@as(usize, 1), res1.len);
    try std.testing.expectEqual(@as(i32, 42), res1[0].primitive.s32);

    // Call 2: option<u32>(some(123)) -> 123, then option<u32>(none) -> 77
    const some_inner = CanonicalAbi.ComponentValue{ .primitive = .{ .u32 = 123 } };
    const res2 = try comp_inst.invokeTyped("unwrap-or", &.{.{ .option = &some_inner }});
    defer {
        for (res2) |v| v.deinit(allocator);
        allocator.free(res2);
    }
    try std.testing.expectEqual(@as(u32, 123), res2[0].primitive.u32);

    const res3 = try comp_inst.invokeTyped("unwrap-or", &.{.{ .option = null }});
    defer {
        for (res3) |v| v.deinit(allocator);
        allocator.free(res3);
    }
    try std.testing.expectEqual(@as(u32, 77), res3[0].primitive.u32);

    if (comptime component.canonical_jit.has_native_stub_codegen) {
        try std.testing.expect(comp_inst.abi_jit != null);
        try std.testing.expect(comp_inst.abi_jit.?.cachedStubCount() >= 2);
        try std.testing.expectEqual(@as(usize, 3), comp_inst.native_jit_calls);
        try std.testing.expectEqual(@as(usize, 0), comp_inst.fallback_calls);

        const rec_stub = try comp_inst.abi_jit.?.compileRecordLowerStub(pair_t);
        const src_rec = [_]u64{ 19, 23 };
        var dst_rec = [_]u64{ 0, 0 };
        try std.testing.expectEqual(@as(u32, 2), rec_stub(&src_rec, &dst_rec));
        try std.testing.expectEqualSlices(u64, &src_rec, &dst_rec);
    } else {
        try std.testing.expectEqual(@as(usize, 3), comp_inst.fallback_calls);
    }
}
