const std = @import("std");
const zygos = @import("zygos");
const bindgen = zygos.v3_omnipresent.cli_bindgen;
const collisions = bindgen.collisions;

fn appendUleb(list: *std.ArrayList(u8), allocator: std.mem.Allocator, val: u32) !void {
    var v = val;
    while (true) {
        var b: u8 = @intCast(v & 0x7F);
        v >>= 7;
        if (v != 0) b |= 0x80;
        try list.append(allocator, b);
        if (v == 0) break;
    }
}

fn appendSection(out: *std.ArrayList(u8), allocator: std.mem.Allocator, id: u8, payload: []const u8) !void {
    try out.append(allocator, id);
    try appendUleb(out, allocator, @intCast(payload.len));
    try out.appendSlice(allocator, payload);
}

fn appendName(out: *std.ArrayList(u8), allocator: std.mem.Allocator, s: []const u8) !void {
    try appendUleb(out, allocator, @intCast(s.len));
    try out.appendSlice(allocator, s);
}

const FuncSpec = struct {
    module_name: []const u8 = "env",
    name: []const u8,
    result_count: usize = 1,
};

fn buildTestWasm(
    allocator: std.mem.Allocator,
    imports: []const FuncSpec,
    exports: []const FuncSpec,
) ![]u8 {
    var wasm: std.ArrayList(u8) = .empty;
    errdefer wasm.deinit(allocator);
    try wasm.appendSlice(allocator, "\x00asm\x01\x00\x00\x00");

    // Type 0: () -> (), type 1: () -> i32, type 2: () -> (i32, i32)
    try appendSection(&wasm, allocator, 1, &.{
        0x03,
        0x60,
        0x00,
        0x00,
        0x60,
        0x00,
        0x01,
        0x7F,
        0x60,
        0x00,
        0x02,
        0x7F,
        0x7F,
    });

    if (imports.len > 0) {
        var imp_sec: std.ArrayList(u8) = .empty;
        defer imp_sec.deinit(allocator);
        try appendUleb(&imp_sec, allocator, @intCast(imports.len));
        for (imports) |imp| {
            try appendName(&imp_sec, allocator, imp.module_name);
            try appendName(&imp_sec, allocator, imp.name);
            try imp_sec.appendSlice(allocator, &.{ 0x00, 0x00 });
        }
        try appendSection(&wasm, allocator, 2, imp_sec.items);
    }

    if (exports.len > 0) {
        var fn_sec: std.ArrayList(u8) = .empty;
        defer fn_sec.deinit(allocator);
        try appendUleb(&fn_sec, allocator, @intCast(exports.len));
        for (exports) |exp| {
            const type_idx: u8 = switch (exp.result_count) {
                0 => 0,
                1 => 1,
                else => 2,
            };
            try fn_sec.append(allocator, type_idx);
        }
        try appendSection(&wasm, allocator, 3, fn_sec.items);

        var exp_sec: std.ArrayList(u8) = .empty;
        defer exp_sec.deinit(allocator);
        try appendUleb(&exp_sec, allocator, @intCast(exports.len));
        for (exports, 0..) |exp, i| {
            try appendName(&exp_sec, allocator, exp.name);
            try exp_sec.append(allocator, 0x00);
            try appendUleb(&exp_sec, allocator, @intCast(imports.len + i));
        }
        try appendSection(&wasm, allocator, 7, exp_sec.items);

        var code_sec: std.ArrayList(u8) = .empty;
        defer code_sec.deinit(allocator);
        try appendUleb(&code_sec, allocator, @intCast(exports.len));
        for (exports) |exp| {
            switch (exp.result_count) {
                0 => try code_sec.appendSlice(allocator, &.{ 0x02, 0x00, 0x0B }),
                1 => try code_sec.appendSlice(allocator, &.{ 0x04, 0x00, 0x41, 0x00, 0x0B }),
                else => try code_sec.appendSlice(allocator, &.{ 0x06, 0x00, 0x41, 0x00, 0x41, 0x00, 0x0B }),
            }
        }
        try appendSection(&wasm, allocator, 10, code_sec.items);
    }

    return try wasm.toOwnedSlice(allocator);
}

fn expectCollisionWasm(
    allocator: std.mem.Allocator,
    target: bindgen.LanguageTarget,
    mod_name: []const u8,
    imports: []const FuncSpec,
    exports: []const FuncSpec,
    emitter_label: []const u8,
    offending_substr: []const u8,
    other_substr: ?[]const u8,
) !void {
    const wasm = try buildTestWasm(allocator, imports, exports);
    defer allocator.free(wasm);

    var diag: ?collisions.CollisionDiagnostic = null;
    defer if (diag) |*d| d.deinit(allocator);

    const res = bindgen.generateBindingsFromWasmWithDiagnostic(allocator, wasm, target, mod_name, &diag);
    try std.testing.expectError(error.BindgenNameCollision, res);
    try std.testing.expect(diag != null);

    const msg = try diag.?.formatMessage(allocator);
    defer allocator.free(msg);

    const prefix = try std.fmt.allocPrint(allocator, "bindgen({s}):", .{emitter_label});
    defer allocator.free(prefix);
    try std.testing.expect(std.mem.indexOf(u8, msg, prefix) != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, offending_substr) != null);
    if (other_substr) |other| {
        try std.testing.expect(std.mem.indexOf(u8, msg, other) != null);
    }
}

fn expectCollisionWit(
    allocator: std.mem.Allocator,
    target: bindgen.LanguageTarget,
    wit_src: []const u8,
    emitter_label: []const u8,
    offending_substr: []const u8,
    other_substr: ?[]const u8,
) !void {
    var diag: ?collisions.CollisionDiagnostic = null;
    defer if (diag) |*d| d.deinit(allocator);

    const res = bindgen.generateBindingsFromWitWithDiagnostic(allocator, wit_src, target, "fallback", &diag);
    try std.testing.expectError(error.BindgenNameCollision, res);
    try std.testing.expect(diag != null);

    const msg = try diag.?.formatMessage(allocator);
    defer allocator.free(msg);

    const prefix = try std.fmt.allocPrint(allocator, "bindgen({s}):", .{emitter_label});
    defer allocator.free(prefix);
    try std.testing.expect(std.mem.indexOf(u8, msg, prefix) != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, offending_substr) != null);
    if (other_substr) |other| {
        try std.testing.expect(std.mem.indexOf(u8, msg, other) != null);
    }
}

test "rust rejects reserved template symbols and duplicate emitted methods" {
    const allocator = std.testing.allocator;

    try expectCollisionWasm(allocator, .rust, "calc", &.{}, &.{.{ .name = "new" }}, "rust", "new", "reserved template symbol");
    try expectCollisionWasm(allocator, .rust, "core", &.{}, &.{.{ .name = "ok" }}, "rust", "core", "reserved template symbol");
    try expectCollisionWasm(allocator, .rust, "calc", &.{}, &.{ .{ .name = "a-b" }, .{ .name = "a_b" } }, "rust", "a_b", "a-b");
    try expectCollisionWasm(allocator, .rust, "calc", &.{}, &.{ .{ .name = "fn" }, .{ .name = "fn_" } }, "rust", "fn_", "fn");
    try expectCollisionWasm(allocator, .rust, "calc", &.{}, &.{ .{ .name = "_" }, .{ .name = "__" } }, "rust", "__", "_");
    try expectCollisionWasm(allocator, .rust, "calc", &.{}, &.{ .{ .name = "" }, .{ .name = "module" } }, "rust", "module", "''");
    try expectCollisionWasm(allocator, .rust, "calc", &.{}, &.{ .{ .name = "0a" }, .{ .name = "_0a" } }, "rust", "_0a", "0a");
    try expectCollisionWasm(allocator, .rust, "calc", &.{}, &.{ .{ .name = "caf\xC3\xA9" }, .{ .name = "caf\xC3\xA8" } }, "rust", "caf\\xc3\\xa8", "caf\\xc3\\xa9");

    // Non-colliding Rust exports named after struct fields remain valid.
    const wasm = try buildTestWasm(allocator, &.{}, &.{
        .{ .name = "store" },
        .{ .name = "instance" },
        .{ .name = "id" },
    });
    defer allocator.free(wasm);
    const out = try bindgen.generateBindingsFromWasm(allocator, wasm, .rust, "calc");
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "pub fn store(&self)") != null);
}

test "python rejects reserved template symbols and duplicate emitted methods" {
    const allocator = std.testing.allocator;

    for (collisions.python_module_reserved) |sym| {
        try expectCollisionWasm(allocator, .python, sym, &.{}, &.{.{ .name = "ok" }}, "python", sym, "reserved template symbol");
    }
    for (collisions.python_class_reserved) |sym| {
        try expectCollisionWasm(allocator, .python, "calc", &.{}, &.{.{ .name = sym }}, "python", sym, "reserved template symbol");
    }

    try expectCollisionWasm(allocator, .python, "calc", &.{}, &.{ .{ .name = "a-b" }, .{ .name = "a_b" } }, "python", "a_b", "a-b");
    try expectCollisionWasm(allocator, .python, "calc", &.{}, &.{ .{ .name = "class" }, .{ .name = "class_" } }, "python", "class_", "class");
    try expectCollisionWasm(allocator, .python, "calc", &.{}, &.{ .{ .name = "" }, .{ .name = "module" } }, "python", "module", "''");
    try expectCollisionWasm(allocator, .python, "calc", &.{}, &.{ .{ .name = "0a" }, .{ .name = "_0a" } }, "python", "_0a", "0a");
    try expectCollisionWasm(allocator, .python, "calc", &.{}, &.{ .{ .name = "caf\xC3\xA9" }, .{ .name = "caf\xC3\xA8" } }, "python", "caf\\xc3\\xa8", "caf\\xc3\\xa9");
}

test "c rejects reserved template symbols, duplicate imports, and cross-kind collisions" {
    const allocator = std.testing.allocator;

    try expectCollisionWasm(allocator, .c_cpp, "calc", &.{}, &.{.{ .name = "ctx_t" }}, "c", "ctx_t", "reserved template symbol");
    try expectCollisionWasm(allocator, .c_cpp, "calc", &.{}, &.{.{ .name = "ctx-t" }}, "c", "ctx-t", "reserved template symbol");

    const zygos_exports = [_][]const u8{ "func_call", "store_t", "instance_t", "val_kind_t", "value_t" };
    for (zygos_exports) |sym| {
        try expectCollisionWasm(allocator, .c_cpp, "zygos", &.{}, &.{.{ .name = sym }}, "c", sym, "reserved template symbol");
    }

    const macro_exports = [_][]const u8{ "VAL_I32", "VAL_I64", "VAL_F32", "VAL_F64", "VAL_EXTERNREF", "VAL_FUNCREF", "ZYGOS_BINDINGS_H" };
    for (macro_exports) |sym| {
        try expectCollisionWasm(allocator, .c_cpp, "ZYGOS", &.{}, &.{.{ .name = sym }}, "c", sym, "reserved template symbol");
    }

    try expectCollisionWasm(allocator, .c_cpp, "int32", &.{}, &.{.{ .name = "t" }}, "c", "int32_t", "reserved template symbol");
    try expectCollisionWasm(allocator, .c_cpp, "int64", &.{}, &.{.{ .name = "t" }}, "c", "int64_t", "reserved template symbol");
    try expectCollisionWasm(allocator, .c_cpp, "uint32", &.{}, &.{.{ .name = "t" }}, "c", "uint32_t", "reserved template symbol");
    try expectCollisionWasm(allocator, .c_cpp, "size", &.{}, &.{.{ .name = "t" }}, "c", "size_t", "reserved template symbol");

    // Pairwise duplicate exports and multi-result struct collisions in both orders.
    try expectCollisionWasm(allocator, .c_cpp, "calc", &.{}, &.{ .{ .name = "a-b" }, .{ .name = "a_b" } }, "c", "a_b", "a-b");
    try expectCollisionWasm(allocator, .c_cpp, "calc", &.{}, &.{ .{ .name = "foo", .result_count = 2 }, .{ .name = "foo_result_t" } }, "c", "foo_result_t", "foo");
    try expectCollisionWasm(allocator, .c_cpp, "calc", &.{}, &.{ .{ .name = "foo_result_t" }, .{ .name = "foo", .result_count = 2 } }, "c", "foo_result_t", "foo");

    // Duplicate imports across different import modules and sanitized names.
    try expectCollisionWasm(allocator, .c_cpp, "calc", &.{
        .{ .module_name = "m1", .name = "log" },
        .{ .module_name = "m2", .name = "log" },
    }, &.{}, "c", "m2.log", "m1.log");
    try expectCollisionWasm(allocator, .c_cpp, "calc", &.{
        .{ .module_name = "env", .name = "a-b" },
        .{ .module_name = "env", .name = "a_b" },
    }, &.{}, "c", "env.a_b", "env.a-b");

    // Cross-kind collision between import callback typedef and export function.
    try expectCollisionWasm(allocator, .c_cpp, "calc", &.{
        .{ .module_name = "env", .name = "foo" },
    }, &.{
        .{ .name = "import_foo_fn_t" },
    }, "c", "import_foo_fn_t", "env.foo");
}

test "go rejects duplicate emitted methods and accepts non-colliding export names" {
    const allocator = std.testing.allocator;

    try expectCollisionWasm(allocator, .go, "calc", &.{}, &.{ .{ .name = "a-b" }, .{ .name = "a_b" } }, "go", "Call_a_b", "a-b");
    try expectCollisionWasm(allocator, .go, "calc", &.{}, &.{ .{ .name = "0a" }, .{ .name = "_0a" } }, "go", "Call__0a", "0a");
    try expectCollisionWasm(allocator, .go, "calc", &.{}, &.{ .{ .name = "" }, .{ .name = "module" } }, "go", "Call_module", "''");
    try expectCollisionWasm(allocator, .go, "calc", &.{}, &.{ .{ .name = "caf\xC3\xA9" }, .{ .name = "caf\xC3\xA8" } }, "go", "Call_caf__", "caf\\xc3\\xa9");

    const ok_wasm = try buildTestWasm(allocator, &.{}, &.{
        .{ .name = "new" },
        .{ .name = "__init__" },
        .{ .name = "ctx_t" },
        .{ .name = "store" },
    });
    defer allocator.free(ok_wasm);
    const out = try bindgen.generateBindingsFromWasm(allocator, ok_wasm, .go, "calc");
    defer allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "Call_new") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Call___init__") != null);
}

test "wit bindings reject reserved and duplicate names across all four emitters" {
    const allocator = std.testing.allocator;

    try expectCollisionWit(allocator, .c_cpp, "interface calc { ctx-t: func() -> u32 }", "c", "ctx-t", "reserved template symbol");
    try expectCollisionWit(allocator, .rust, "interface calc { new: func() -> u32 }", "rust", "new", "reserved template symbol");
    try expectCollisionWit(allocator, .python, "interface calc { handle-id: func() -> u32 }", "python", "handle-id", "reserved template symbol");

    const dup_wit =
        \\interface calc {
        \\  a-b: func() -> u32
        \\  a_b: func() -> u32
        \\}
    ;
    try expectCollisionWit(allocator, .c_cpp, dup_wit, "c", "a_b", "a-b");
    try expectCollisionWit(allocator, .python, dup_wit, "python", "a_b", "a-b");
    try expectCollisionWit(allocator, .rust, dup_wit, "rust", "a_b", "a-b");
    try expectCollisionWit(allocator, .go, dup_wit, "go", "a_b", "a-b");
}

test "direct emitter calls write zero bytes on collision" {
    const allocator = std.testing.allocator;
    const dup_exports = [_]bindgen.BindingFunc{
        .{ .name = "a-b", .params = &.{}, .results = &.{} },
        .{ .name = "a_b", .params = &.{}, .results = &.{} },
    };
    const iface: bindgen.BindingInterface = .{ .module_name = "calc", .exports = &dup_exports };

    inline for ([_]bindgen.LanguageTarget{ .c_cpp, .python, .rust, .go }) |target| {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const res = switch (target) {
            .c_cpp => bindgen.emitCBindings(&out.writer, allocator, "calc", "CALC", iface),
            .python => bindgen.emitPythonBindings(&out.writer, allocator, "calc", iface),
            .rust => bindgen.emitRustBindings(&out.writer, allocator, "calc", iface),
            .go => bindgen.emitGoBindings(&out.writer, allocator, "calc", iface),
        };
        try std.testing.expectError(error.BindgenNameCollision, res);
        try std.testing.expectEqual(@as(usize, 0), out.written().len);
    }

    // Adapter wrapper preserves zero-leak error behavior.
    try std.testing.expectError(
        error.BindgenNameCollision,
        bindgen.LanguageBindingAdapter.generateFromInterface(.rust, iface, allocator),
    );
}

test "cli bindgen aborts before creating output file on collision" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(std.testing.io, &dir_buf);
    const dir_path = dir_buf[0..dir_len];

    const wasm_path = try std.fs.path.join(allocator, &.{ dir_path, "collide.wasm" });
    defer allocator.free(wasm_path);
    const out_path = try std.fs.path.join(allocator, &.{ dir_path, "should_not_exist.rs" });
    defer allocator.free(out_path);

    const wasm = try buildTestWasm(allocator, &.{}, &.{.{ .name = "new" }});
    defer allocator.free(wasm);
    var wf = try std.Io.Dir.cwd().createFile(std.testing.io, wasm_path, .{});
    defer wf.close(std.testing.io);
    try wf.writeStreamingAll(std.testing.io, wasm);

    const args = [_][]const u8{ wasm_path, "--lang", "rust", "--name", "calc", "--out", out_path };
    try std.testing.expectError(
        error.BindgenNameCollision,
        bindgen.runBindgenCli(allocator, std.testing.io, &args),
    );

    const open_res = std.Io.Dir.cwd().openFile(std.testing.io, out_path, .{});
    try std.testing.expectError(error.FileNotFound, open_res);
}

test "benign diagnostic escaping keeps collision messages single-line" {
    const allocator = std.testing.allocator;
    const wasm = try buildTestWasm(allocator, &.{}, &.{
        .{ .name = "a\nINJECTED" },
        .{ .name = "a_INJECTED" },
    });
    defer allocator.free(wasm);

    var diag: ?collisions.CollisionDiagnostic = null;
    defer if (diag) |*d| d.deinit(allocator);
    try std.testing.expectError(
        error.BindgenNameCollision,
        bindgen.generateBindingsFromWasmWithDiagnostic(allocator, wasm, .python, "calc", &diag),
    );
    const msg = try diag.?.formatMessage(allocator);
    defer allocator.free(msg);
    try std.testing.expect(std.mem.indexOfScalar(u8, msg, '\n') == null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "a\\nINJECTED") != null);
}
