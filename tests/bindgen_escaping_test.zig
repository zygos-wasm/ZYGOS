const std = @import("std");
const zygos = @import("zygos");
const bindgen = zygos.v3_omnipresent.cli_bindgen;
const escape = bindgen.escape;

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

fn buildHostileWasm(allocator: std.mem.Allocator) ![]u8 {
    var wasm: std.ArrayList(u8) = .empty;
    errdefer wasm.deinit(allocator);
    try wasm.appendSlice(allocator, "\x00asm\x01\x00\x00\x00");

    // Type 0: () -> ()
    try appendSection(&wasm, allocator, 1, &.{ 0x01, 0x60, 0x00, 0x00 });

    // Import 0: hostile module and name containing block-comment terminators.
    var imp: std.ArrayList(u8) = .empty;
    defer imp.deinit(allocator);
    try appendUleb(&imp, allocator, 1);
    try appendName(&imp, allocator, "m*/ INJECTED_TYPEDEF int; /*");
    try appendName(&imp, allocator, "f*/ INJECTED_IMP(); /*");
    try imp.appendSlice(allocator, &.{ 0x00, 0x00 });
    try appendSection(&wasm, allocator, 2, imp.items);

    // Function 1 -> type 0.
    try appendSection(&wasm, allocator, 3, &.{ 0x01, 0x00 });

    // Exports exercising quote, backslash, newline, trigraph, and UTF-8 payloads.
    const export_names = [_][]const u8{
        "e\", NULL, 0, NULL, 0, &out_len); INJECTED_STATEMENT(); (void)(\"",
        "py\" + __import__(\"os\").system(\"echo INJECTED\") + b\"",
        "nl\nINJECTED_LINE",
        "tri??\"end\\x",
        "caf\xC3\xA9",
    };
    var exp: std.ArrayList(u8) = .empty;
    defer exp.deinit(allocator);
    try appendUleb(&exp, allocator, export_names.len);
    for (export_names) |en| {
        try appendName(&exp, allocator, en);
        try exp.appendSlice(allocator, &.{ 0x00, 0x01 });
    }
    try appendSection(&wasm, allocator, 7, exp.items);

    // Code for function 1: 0 locals, end.
    try appendSection(&wasm, allocator, 10, &.{ 0x01, 0x02, 0x00, 0x0B });
    return try wasm.toOwnedSlice(allocator);
}

fn expectEscape(
    allocator: std.mem.Allocator,
    func: *const fn (*std.Io.Writer, []const u8) anyerror!void,
    input: []const u8,
    expected: []const u8,
) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try func(&out.writer, input);
    try std.testing.expectEqualStrings(expected, out.written());
}

test "escape helpers preserve benign ASCII and neutralize delimiters and controls" {
    const allocator = std.testing.allocator;

    // Benign ASCII identity across all contexts.
    try expectEscape(allocator, escape.writeCBlockComment, "calc_env", "calc_env");
    try expectEscape(allocator, escape.writeLineComment, "calc_env", "calc_env");
    try expectEscape(allocator, escape.writeCString, "add_i32", "add_i32");
    try expectEscape(allocator, escape.writePythonBytes, "add_i32", "add_i32");
    try expectEscape(allocator, escape.writeRustString, "add_i32", "add_i32");
    try expectEscape(allocator, escape.writeGoString, "add_i32", "add_i32");

    // C block comments neutralize */ and /*, newlines, controls, and BiDi UTF-8.
    try expectEscape(allocator, escape.writeCBlockComment, "*/", "*\\/");
    try expectEscape(allocator, escape.writeCBlockComment, "/*", "/\\*");
    try expectEscape(allocator, escape.writeCBlockComment, "**/", "**\\/");
    try expectEscape(allocator, escape.writeCBlockComment, "/*/", "/\\*\\/");
    try expectEscape(allocator, escape.writeCBlockComment, "a\nb\rc\td\x00\xE2\x80\xAE", "a\\nb\\rc\\td\\x00\\xe2\\x80\\xae");

    // Single-line comments neutralize newlines, controls, and Unicode line separators.
    try expectEscape(allocator, escape.writeLineComment, "a\nb\rc\td\x00\xE2\x80\xA8\xE2\x80\xA9", "a\\nb\\rc\\td\\x00\\xe2\\x80\\xa8\\xe2\\x80\\xa9");

    // String/bytes literals across C, Python, Rust, and Go.
    try expectEscape(allocator, escape.writeCString, "??\"\\\n\r\t\x01a\x00caf\xC3\xA9", "?\\?\\\"\\\\\\n\\r\\t\\001a\\000caf\\303\\251");
    try expectEscape(allocator, escape.writePythonBytes, "\"\\\n\r\t\x01\x00caf\xC3\xA9", "\\\"\\\\\\n\\r\\t\\x01\\x00caf\\xc3\\xa9");
    try expectEscape(allocator, escape.writeRustString, "\"\\\n\r\t\x00\x01caf\xC3\xA9", "\\\"\\\\\\n\\r\\t\\0\\x01caf\\u{e9}");
    try expectEscape(allocator, escape.writeRustString, "\xFF", "\\u{fffd}");
    try expectEscape(allocator, escape.writeGoString, "\"\\\n\r\t\x01\x00caf\xC3\xA9", "\\\"\\\\\\n\\r\\t\\x01\\x00caf\\xc3\\xa9");

    // Unprefixed identifier keyword guards.
    try expectEscape(allocator, escape.writePythonIdent, "calc", "calc");
    try expectEscape(allocator, escape.writePythonIdent, "class", "class_");
    try expectEscape(allocator, escape.writePythonIdent, "def", "def_");
    try expectEscape(allocator, escape.writeRustIdent, "add", "add");
    try expectEscape(allocator, escape.writeRustIdent, "fn", "fn_");
    try expectEscape(allocator, escape.writeRustIdent, "_", "__");
    try expectEscape(allocator, escape.writeGoIdent, "calc", "calc");
    try expectEscape(allocator, escape.writeGoIdent, "package", "package_");
    try expectEscape(allocator, escape.writeGoIdent, "_", "__");
}

test "bindgen contains hostile wasm names in all four emitters" {
    const allocator = std.testing.allocator;
    const hostile_wasm = try buildHostileWasm(allocator);
    defer allocator.free(hostile_wasm);
    const hostile_mod = "mod*/ INJECTED_MOD; /*\nINJECTED_LINE_COMMENT";

    // C emitter: block comments keep */ neutralized, strings escape quotes/newlines/trigraphs/UTF-8.
    const c_out = try bindgen.generateBindingsFromWasm(allocator, hostile_wasm, .c_cpp, hostile_mod);
    defer allocator.free(c_out);
    try std.testing.expect(std.mem.indexOf(u8, c_out, "for mod*\\/ INJECTED_MOD; /\\*\\nINJECTED_LINE_COMMENT */") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_out, "m*\\/ INJECTED_TYPEDEF int; /\\*.f*\\/ INJECTED_IMP(); /\\* */") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_out, "\"e\\\", NULL, 0, NULL, 0, &out_len); INJECTED_STATEMENT(); (void)(\\\"\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_out, "\"tri?\\?\\\"end\\\\x\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, c_out, "\"caf\\303\\251\"") != null);

    // Python emitter: line comment stays single-line, bytes literal is pure ASCII.
    const py_out = try bindgen.generateBindingsFromWasm(allocator, hostile_wasm, .python, hostile_mod);
    defer allocator.free(py_out);
    try std.testing.expect(std.mem.indexOf(u8, py_out, "# ZYGOS Auto-Generated Python ctypes Bindings for mod*/ INJECTED_MOD; /*\\nINJECTED_LINE_COMMENT\nimport ctypes") != null);
    try std.testing.expect(std.mem.indexOf(u8, py_out, "b\"nl\\nINJECTED_LINE\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, py_out, "b\"caf\\xc3\\xa9\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, py_out, "\nINJECTED_LINE_COMMENT") == null);

    // Rust emitter: line comment stays single-line, string literal escapes quotes and non-ASCII.
    const rs_out = try bindgen.generateBindingsFromWasm(allocator, hostile_wasm, .rust, hostile_mod);
    defer allocator.free(rs_out);
    try std.testing.expect(std.mem.indexOf(u8, rs_out, "// ZYGOS Auto-Generated Rust FFI Bindings for mod*/ INJECTED_MOD; /*\\nINJECTED_LINE_COMMENT\npub mod ") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs_out, "let name = \"nl\\nINJECTED_LINE\\0\";") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs_out, "let name = \"caf\\u{e9}\\0\";") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs_out, "\nINJECTED_LINE_COMMENT") == null);

    // Go emitter: line comment stays single-line, interpreted string escapes quotes and UTF-8.
    const go_out = try bindgen.generateBindingsFromWasm(allocator, hostile_wasm, .go, hostile_mod);
    defer allocator.free(go_out);
    try std.testing.expect(std.mem.indexOf(u8, go_out, "// ZYGOS Auto-Generated Go cgo Bindings for mod*/ INJECTED_MOD; /*\\nINJECTED_LINE_COMMENT\npackage ") != null);
    try std.testing.expect(std.mem.indexOf(u8, go_out, "C.CString(\"nl\\nINJECTED_LINE\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, go_out, "C.CString(\"caf\\xc3\\xa9\")") != null);
    try std.testing.expect(std.mem.indexOf(u8, go_out, "\nINJECTED_LINE_COMMENT") == null);
}

test "bindgen rejects component binaries and hostile WIT syntax" {
    const allocator = std.testing.allocator;
    const minimal_component = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x0D, 0x00, 0x01, 0x00 };
    try std.testing.expectError(
        error.ComponentBinaryRequiresWit,
        bindgen.generateBindingsFromWasm(allocator, &minimal_component, .c_cpp, "comp"),
    );

    const hostile_wit_comment = "interface bad*/ INJECTED; /* { f: func(); }";
    try std.testing.expectError(
        error.InvalidToken,
        bindgen.generateBindingsFromWit(allocator, hostile_wit_comment, .c_cpp, "fallback"),
    );

    const hostile_wit_quote = "interface bad { f\"x\": func(); }";
    try std.testing.expectError(
        error.UnexpectedToken,
        bindgen.generateBindingsFromWit(allocator, hostile_wit_quote, .c_cpp, "fallback"),
    );
}
