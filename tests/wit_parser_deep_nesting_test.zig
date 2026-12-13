const std = @import("std");
const zygos = @import("zygos");

test "WIT Parser - Recursive Descent DFA Lexer & Parser on Complex Component Interfaces" {
    const allocator = std.testing.allocator;

    const wit_idl =
        \\ // Industrial WIT Interface Definition with Nested Records and Tagged Variants
        \\ interface zygos:enterprise/cloud-telemetry@1.0.0 {
        \\     record metric-payload {
        \\         tenant-id: string,
        \\         metric-code: u64,
        \\         raw-values: list<f64>,
        \\         nested-samples: list<list<u8>>,
        \\     }
        \\
        \\     variant telemetry-status {
        \\         ok,
        \\         degraded(string),
        \\         failed-code(s32),
        \\         network-error(list<string>),
        \\     }
        \\
        \\     push-telemetry: async func(payload: metric-payload) -> result<telemetry-status, string>;
        \\     query-metric: func(metric-code: u64) -> list<f64>;
        \\ }
    ;

    var iface = try zygos.wit_parser.parseWitFile(allocator, wit_idl);
    defer iface.deinit();

    // Verify Interface Metadata
    try std.testing.expectEqualStrings("zygos:enterprise/cloud-telemetry@1.0.0", iface.name);

    // Verify Records
    try std.testing.expectEqual(@as(usize, 1), iface.records.items.len);
    const rec = iface.records.items[0];
    try std.testing.expectEqualStrings("metric-payload", rec.name);
    try std.testing.expectEqual(@as(usize, 4), rec.fields.len);

    try std.testing.expectEqualStrings("tenant-id", rec.fields[0].name);
    try std.testing.expectEqual(zygos.wit_parser.WitPrimitiveType.string, rec.fields[0].type_kind);

    try std.testing.expectEqualStrings("metric-code", rec.fields[1].name);
    try std.testing.expectEqual(zygos.wit_parser.WitPrimitiveType.u64, rec.fields[1].type_kind);

    try std.testing.expectEqualStrings("raw-values", rec.fields[2].name);
    try std.testing.expectEqualStrings("list<f64>", rec.fields[2].type_name);

    try std.testing.expectEqualStrings("nested-samples", rec.fields[3].name);
    try std.testing.expectEqualStrings("list<list<u8>>", rec.fields[3].type_name);

    // Verify Variants
    try std.testing.expectEqual(@as(usize, 1), iface.variants.items.len);
    const v = iface.variants.items[0];
    try std.testing.expectEqualStrings("telemetry-status", v.name);
    try std.testing.expectEqual(@as(usize, 4), v.cases.len);

    try std.testing.expectEqualStrings("ok", v.cases[0].name);
    try std.testing.expect(v.cases[0].payload_type == null);

    try std.testing.expectEqualStrings("degraded", v.cases[1].name);
    try std.testing.expect(v.cases[1].payload_type != null);
    try std.testing.expectEqualStrings("string", v.cases[1].payload_type.?);

    try std.testing.expectEqualStrings("failed-code", v.cases[2].name);
    try std.testing.expect(v.cases[2].payload_type != null);
    try std.testing.expectEqualStrings("s32", v.cases[2].payload_type.?);

    try std.testing.expectEqualStrings("network-error", v.cases[3].name);
    try std.testing.expect(v.cases[3].payload_type != null);
    try std.testing.expectEqualStrings("list<string>", v.cases[3].payload_type.?);

    // Verify Functions
    try std.testing.expectEqual(@as(usize, 2), iface.functions.items.len);

    const f1 = iface.functions.items[0];
    try std.testing.expectEqualStrings("push-telemetry", f1.name);
    try std.testing.expect(f1.is_async);
    try std.testing.expectEqual(@as(usize, 1), f1.params.len);
    try std.testing.expectEqualStrings("payload", f1.params[0].name);
    try std.testing.expectEqualStrings("metric-payload", f1.params[0].type_name);

    const f2 = iface.functions.items[1];
    try std.testing.expectEqualStrings("query-metric", f2.name);
    try std.testing.expect(!f2.is_async);
    try std.testing.expectEqual(@as(usize, 1), f2.params.len);
    try std.testing.expectEqualStrings("metric-code", f2.params[0].name);
}
