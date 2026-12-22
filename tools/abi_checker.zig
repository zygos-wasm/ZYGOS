const std = @import("std");
const zygos = @import("zygos_ffi");

const known_ffi_functions = [_][]const u8{
    "zygos_version",
    "zygos_store_init",
    "zygos_store_init_limited",
    "zygos_store_deinit",
    "zygos_linker_init",
    "zygos_linker_deinit",
    "zygos_module_decode",
    "zygos_module_deinit",
    "zygos_instantiate",
    "zygos_instance_deinit",
    "zygos_invoke",
    "zygos_invoke_by_name",
    "zygos_instance_get_memory",
    "zygos_linker_define_func",
    "zygos_guest_alloc",
    "zygos_guest_free",
    "zygos_guest_copy_string",
    "zygos_guest_copy_buffer",
    "zygos_set_host_exception",
    "zygos_get_host_exception",
    "zygos_clear_host_exception",
};

comptime {
    @setEvalBranchQuota(50000);
    const struct_info = @typeInfo(zygos.ffi).@"struct";
    for (struct_info.decl_names) |decl_name| {
        const decl_val = @field(zygos.ffi, decl_name);
        if (@typeInfo(@TypeOf(decl_val)) == .@"fn") {
            var found = false;
            for (known_ffi_functions) |known_name| {
                if (std.mem.eql(u8, decl_name, known_name)) {
                    found = true;
                    break;
                }
            }
            if (!found) {
                @compileError("Exported FFI function missing from abi_checker known_ffi_functions: " ++ decl_name);
            }
        }
    }

    const c_api = zygos.wasm_c_api;
    const c_api_info = @typeInfo(c_api).@"struct";
    for (c_api_info.decl_names) |decl_name| {
        if (std.mem.startsWith(u8, decl_name, "wasm_")) {
            const decl_val = @field(c_api, decl_name);
            const dt = @typeInfo(@TypeOf(decl_val));
            if (dt == .@"fn") {
                if (!std.meta.eql(dt.@"fn".attrs.@"callconv", std.builtin.CallingConvention.c)) {
                    @compileError("WASM C API function must use callconv(.c): " ++ decl_name);
                }
            }
        }
    }

    if (@sizeOf(c_api.wasm_limits_t) != 8 or @alignOf(c_api.wasm_limits_t) != 4) {
        @compileError("wasm_limits_t C ABI layout mismatch");
    }
    if (@offsetOf(c_api.wasm_limits_t, "min") != 0 or @offsetOf(c_api.wasm_limits_t, "max") != 4) {
        @compileError("wasm_limits_t field offset mismatch");
    }
    if (@sizeOf(c_api.wasm_val_t) != 16 or @alignOf(c_api.wasm_val_t) != 8) {
        @compileError("wasm_val_t C ABI layout mismatch");
    }
    if (@offsetOf(c_api.wasm_val_t, "kind") != 0 or @offsetOf(c_api.wasm_val_t, "of") != 8) {
        @compileError("wasm_val_t field offset mismatch");
    }
    if (@offsetOf(c_api.wasm_val_vec_stub, "size") != 0 or @offsetOf(c_api.wasm_val_vec_stub, "data") != @sizeOf(usize)) {
        @compileError("wasm_val_vec_t field offset mismatch");
    }
    if (@offsetOf(c_api.wasm_byte_vec_t, "size") != 0 or @offsetOf(c_api.wasm_byte_vec_t, "data") != @sizeOf(usize)) {
        @compileError("wasm_byte_vec_t field offset mismatch");
    }
    if (@offsetOf(c_api.wasm_extern_vec_stub, "size") != 0 or @offsetOf(c_api.wasm_extern_vec_stub, "data") != @sizeOf(usize)) {
        @compileError("wasm_extern_vec_t field offset mismatch");
    }
    if (@offsetOf(c_api.wasm_valtype_vec_stub, "size") != 0 or @offsetOf(c_api.wasm_valtype_vec_stub, "data") != @sizeOf(usize)) {
        @compileError("wasm_valtype_vec_t field offset mismatch");
    }
    if (@offsetOf(c_api.wasm_extern_t, "kind") != 0 or @offsetOf(c_api.wasm_extern_t, "ptr") != @sizeOf(usize)) {
        @compileError("wasm_extern_t field offset mismatch");
    }
}

fn replaceComptime(comptime input: []const u8, comptime needle: []const u8, comptime replacement: []const u8) []const u8 {
    comptime {
        var result: []const u8 = &.{};
        var rest = input;
        while (std.mem.indexOf(u8, rest, needle)) |idx| {
            result = result ++ rest[0..idx] ++ replacement;
            rest = rest[idx + needle.len ..];
        }
        result = result ++ rest;
        return result;
    }
}

inline fn typeToName(comptime T: type) []const u8 {
    @setEvalBranchQuota(50000);
    const raw = @typeName(T);
    const str0a = replaceComptime(raw, "store_def.", "");
    const str0b = replaceComptime(str0a, "instance_store.", "");
    const str1 = replaceComptime(str0b, "zygos_ffi.vm.store.", "");
    const str2 = replaceComptime(str1, "zygos_ffi.vm.linker.", "");
    const str3 = replaceComptime(str2, "zygos_ffi.vm.interpreter.", "");
    const str4 = replaceComptime(str3, "zygos_ffi.vm.", "");
    const str5 = replaceComptime(str4, "zygos_ffi.ffi.", "");
    const str6 = replaceComptime(str5, "zygos_ffi.module.", "");
    const str7 = replaceComptime(str6, "zygos_ffi.", "");
    const str8 = replaceComptime(str7, "zygos.vm.store.", "");
    const str9 = replaceComptime(str8, "zygos.vm.linker.", "");
    const str10 = replaceComptime(str9, "zygos.vm.interpreter.", "");
    const str11 = replaceComptime(str10, "zygos.vm.", "");
    const str12 = replaceComptime(str11, "zygos.ffi.", "");
    const str13 = replaceComptime(str12, "zygos.module.", "");
    const str14 = replaceComptime(str13, "zygos.", "");
    const str15 = replaceComptime(str14, "vm.store.", "");
    const str16 = replaceComptime(str15, "vm.linker.", "");
    const str17 = replaceComptime(str16, "vm.interpreter.", "");
    const str18 = replaceComptime(str17, "module.", "");
    const str19 = replaceComptime(str18, "ffi.", "");
    const str20 = replaceComptime(str19, " ", "");
    return str20;
}

const HeaderFuncProto = struct {
    name: []const u8,
    return_type: []const u8,
    params: []const []const u8,
};

fn failAbi(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("ABI mismatch: " ++ fmt ++ "\n", args);
    std.process.exit(2);
}

fn stripCommentsAndJoinLines(alloc: std.mem.Allocator, src: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);

    var i: usize = 0;
    while (i < src.len) {
        if (i + 1 < src.len and src[i] == '/' and src[i + 1] == '*') {
            i += 2;
            while (i + 1 < src.len and !(src[i] == '*' and src[i + 1] == '/')) : (i += 1) {}
            i = @min(i + 2, src.len);
            try out.append(alloc, ' ');
        } else if (i + 1 < src.len and src[i] == '/' and src[i + 1] == '/') {
            i += 2;
            while (i < src.len and src[i] != '\n') : (i += 1) {}
        } else if (src[i] == '\\' and i + 1 < src.len and (src[i + 1] == '\n' or (src[i + 1] == '\r' and i + 2 < src.len and src[i + 2] == '\n'))) {
            i += if (src[i + 1] == '\r') 3 else 2;
            try out.append(alloc, ' ');
        } else {
            try out.append(alloc, src[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(alloc);
}

fn normalizeWhitespace(alloc: std.mem.Allocator, raw: []const u8) ![]const u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(alloc);
    var in_space = true;
    for (raw) |ch| {
        if (ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n') {
            if (!in_space) {
                try out.append(alloc, ' ');
                in_space = true;
            }
        } else if (ch == '*') {
            if (out.items.len > 0 and out.items[out.items.len - 1] == ' ') {
                _ = out.pop();
            }
            try out.append(alloc, '*');
            in_space = false;
        } else {
            try out.append(alloc, ch);
            in_space = false;
        }
    }
    while (out.items.len > 0 and out.items[out.items.len - 1] == ' ') {
        _ = out.pop();
    }
    return out.toOwnedSlice(alloc);
}

fn stripParamName(alloc: std.mem.Allocator, raw_param: []const u8) ![]const u8 {
    const norm = try normalizeWhitespace(alloc, raw_param);
    if (std.mem.eql(u8, norm, "void")) return "void";
    const last_star = std.mem.lastIndexOfScalar(u8, norm, '*');
    if (last_star) |star_idx| {
        const after = std.mem.trim(u8, norm[star_idx + 1 ..], " ");
        if (after.len == 0) return norm;
        return std.mem.trim(u8, norm[0 .. star_idx + 1], " ");
    }
    if (std.mem.lastIndexOfScalar(u8, norm, ' ')) |sp_idx| {
        const prefix = std.mem.trim(u8, norm[0..sp_idx], " ");
        if (!std.mem.eql(u8, prefix, "const") and !std.mem.eql(u8, prefix, "struct") and !std.mem.eql(u8, prefix, "enum")) {
            return prefix;
        }
    }
    return norm;
}

fn mapCTypeToSigName(c_type: []const u8) ![]const u8 {
    const TypeMap = struct { c: []const u8, sig: []const u8 };
    const table = [_]TypeMap{
        .{ .c = "void", .sig = "void" },
        .{ .c = "uint32_t", .sig = "u32" },
        .{ .c = "int32_t", .sig = "i32" },
        .{ .c = "size_t", .sig = "usize" },
        .{ .c = "zygos_store_t*", .sig = "?*Store" },
        .{ .c = "zygos_linker_t*", .sig = "?*Linker" },
        .{ .c = "zygos_module_t*", .sig = "?*Module" },
        .{ .c = "zygos_instance_t*", .sig = "?*Instance" },
        .{ .c = "zygos_module_t**", .sig = "?*?*Module" },
        .{ .c = "zygos_instance_t**", .sig = "?*?*Instance" },
        .{ .c = "const uint8_t*", .sig = "?[*]constu8" },
        .{ .c = "uint8_t*", .sig = "?[*]u8" },
        .{ .c = "const char*", .sig = "?[*:0]constu8" },
        .{ .c = "const zygos_value*", .sig = "?[*]constzygos_value_ffi" },
        .{ .c = "zygos_value*", .sig = "?[*]zygos_value_ffi" },
        .{ .c = "size_t*", .sig = "?*usize" },
        .{ .c = "int32_t*", .sig = "?*i32" },
        .{ .c = "zygos_host_fn", .sig = "?*constfn(*Store,[*]constzygos_value_ffi,[*]zygos_value_ffi)callconv(.c)void" },
    };
    for (table) |entry| {
        if (std.mem.eql(u8, c_type, entry.c)) return entry.sig;
    }
    return error.UnsupportedCType;
}

fn verifyHeaderVersion(header_src: []const u8) !void {
    var maj: ?u32 = null;
    var min: ?u32 = null;
    var pat: ?u32 = null;
    var lines = std.mem.splitScalar(u8, header_src, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (!std.mem.startsWith(u8, t, "#define")) continue;
        var it = std.mem.tokenizeAny(u8, t, " \t");
        _ = it.next();
        const macro = it.next() orelse continue;
        const val_str = it.next() orelse continue;
        if (std.mem.eql(u8, macro, "ZYGOS_VERSION_MAJOR")) {
            maj = std.fmt.parseInt(u32, val_str, 10) catch failAbi("invalid ZYGOS_VERSION_MAJOR '{s}'", .{val_str});
        } else if (std.mem.eql(u8, macro, "ZYGOS_VERSION_MINOR")) {
            min = std.fmt.parseInt(u32, val_str, 10) catch failAbi("invalid ZYGOS_VERSION_MINOR '{s}'", .{val_str});
        } else if (std.mem.eql(u8, macro, "ZYGOS_VERSION_PATCH")) {
            pat = std.fmt.parseInt(u32, val_str, 10) catch failAbi("invalid ZYGOS_VERSION_PATCH '{s}'", .{val_str});
        }
    }
    const header_ver = (maj orelse failAbi("missing ZYGOS_VERSION_MAJOR in zygos.h", .{})) * 1_000_000 +
        (min orelse failAbi("missing ZYGOS_VERSION_MINOR in zygos.h", .{})) * 1_000 +
        (pat orelse failAbi("missing ZYGOS_VERSION_PATCH in zygos.h", .{}));
    const ffi_ver = zygos.ffi.zygos_version();
    if (header_ver != ffi_ver) {
        failAbi("zygos.h version {d} != zygos_version() {d}", .{ header_ver, ffi_ver });
    }
}

fn verifyHeaderTypesAndProtos(alloc: std.mem.Allocator, header_src: []const u8) ![]HeaderFuncProto {
    const clean = try stripCommentsAndJoinLines(alloc, header_src);

    var body_buf = std.ArrayList(u8).empty;
    var lines = std.mem.splitScalar(u8, clean, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len == 0 or t[0] == '#') continue;
        if (std.mem.eql(u8, t, "extern \"C\" {") or std.mem.eql(u8, t, "}")) continue;
        try body_buf.appendSlice(alloc, t);
        try body_buf.append(alloc, ' ');
    }

    var found_val_kind = false;
    var found_value_struct = false;
    var found_host_fn = false;
    var protos = std.ArrayList(HeaderFuncProto).empty;

    var cursor: usize = 0;
    const text = body_buf.items;
    while (cursor < text.len) {
        while (cursor < text.len and (text[cursor] == ' ' or text[cursor] == ';')) : (cursor += 1) {}
        if (cursor >= text.len) break;

        if (std.mem.startsWith(u8, text[cursor..], "typedef enum")) {
            const end_enum = std.mem.indexOfPos(u8, text, cursor, "} zygos_val_kind;") orelse
                failAbi("malformed zygos_val_kind enum in zygos.h", .{});
            const block = text[cursor..end_enum];
            const expected_vals = [_][]const u8{
                "ZYGOS_VAL_I32 = 0",
                "ZYGOS_VAL_I64 = 1",
                "ZYGOS_VAL_F32 = 2",
                "ZYGOS_VAL_F64 = 3",
                "ZYGOS_VAL_EXTERNREF = 4",
                "ZYGOS_VAL_FUNCREF = 5",
            };
            for (expected_vals) |ev| {
                if (std.mem.indexOf(u8, block, ev) == null) {
                    failAbi("zygos_val_kind enum missing or renumbered '{s}' in zygos.h", .{ev});
                }
            }
            found_val_kind = true;
            cursor = end_enum + "} zygos_val_kind;".len;
            continue;
        }

        if (std.mem.startsWith(u8, text[cursor..], "typedef struct {")) {
            const end_struct = std.mem.indexOfPos(u8, text, cursor, "} zygos_value;") orelse
                failAbi("malformed zygos_value struct in zygos.h", .{});
            const block = text[cursor..end_struct];
            const req_fields = [_][]const u8{
                "zygos_val_kind kind;",
                "int32_t i32;",
                "int64_t i64;",
                "float f32;",
                "double f64;",
                "void* ref;",
            };
            for (req_fields) |rf| {
                if (std.mem.indexOf(u8, block, rf) == null) {
                    failAbi("zygos_value struct missing expected field '{s}' in zygos.h", .{rf});
                }
            }
            found_value_struct = true;
            cursor = end_struct + "} zygos_value;".len;
            continue;
        }

        const semi_idx = std.mem.indexOfScalarPos(u8, text, cursor, ';') orelse
            failAbi("unterminated declaration in zygos.h near '{s}'", .{text[cursor..@min(cursor + 64, text.len)]});
        const stmt = std.mem.trim(u8, text[cursor..semi_idx], " ");
        cursor = semi_idx + 1;

        if (std.mem.startsWith(u8, stmt, "typedef ")) {
            if (std.mem.indexOf(u8, stmt, "(*zygos_host_fn)") != null) {
                const expected_cb = "typedef void (*zygos_host_fn)(zygos_store_t* store, const zygos_value* args, zygos_value* results)";
                const norm_stmt = try normalizeWhitespace(alloc, stmt);
                if (!std.mem.eql(u8, norm_stmt, expected_cb)) {
                    failAbi("zygos_host_fn signature mismatch in zygos.h: got '{s}'", .{norm_stmt});
                }
                found_host_fn = true;
            }
            continue;
        }

        const open_paren = std.mem.indexOfScalar(u8, stmt, '(') orelse
            failAbi("expected function declaration in zygos.h, got '{s}'", .{stmt});
        const close_paren = std.mem.lastIndexOfScalar(u8, stmt, ')') orelse
            failAbi("missing ')' in zygos.h declaration '{s}'", .{stmt});

        const prefix = try normalizeWhitespace(alloc, stmt[0..open_paren]);
        const name_split = blk: {
            if (std.mem.lastIndexOfScalar(u8, prefix, '*')) |star| {
                const after_star = std.mem.trim(u8, prefix[star + 1 ..], " ");
                if (after_star.len > 0) break :blk star + 1;
            }
            if (std.mem.lastIndexOfScalar(u8, prefix, ' ')) |sp| {
                break :blk sp + 1;
            }
            failAbi("cannot split return type and function name in '{s}'", .{prefix});
        };
        const ret_c = std.mem.trim(u8, prefix[0..name_split], " ");
        const fn_name = std.mem.trim(u8, prefix[name_split..], " ");
        const ret_sig = mapCTypeToSigName(ret_c) catch failAbi("unsupported return type '{s}' for {s} in zygos.h", .{ ret_c, fn_name });

        const params_raw = std.mem.trim(u8, stmt[open_paren + 1 .. close_paren], " ");
        var params_list = std.ArrayList([]const u8).empty;
        if (!std.mem.eql(u8, params_raw, "void") and params_raw.len > 0) {
            var p_it = std.mem.splitScalar(u8, params_raw, ',');
            while (p_it.next()) |p_raw| {
                const p_c = try stripParamName(alloc, p_raw);
                const p_sig = mapCTypeToSigName(p_c) catch failAbi("unsupported param type '{s}' for {s} in zygos.h", .{ p_c, fn_name });
                try params_list.append(alloc, p_sig);
            }
        }

        try protos.append(alloc, .{
            .name = fn_name,
            .return_type = ret_sig,
            .params = try params_list.toOwnedSlice(alloc),
        });
    }

    if (!found_val_kind) failAbi("missing zygos_val_kind enum in zygos.h", .{});
    if (!found_value_struct) failAbi("missing zygos_value struct in zygos.h", .{});
    if (!found_host_fn) failAbi("missing zygos_host_fn typedef in zygos.h", .{});

    return protos.toOwnedSlice(alloc);
}

fn verifyFuncType(
    comptime name: []const u8,
    func_val: anytype,
    expected_param_count: usize,
    expected_return_type: []const u8,
    expected_params: []const []const u8,
) void {
    const info = @typeInfo(@TypeOf(func_val));
    if (info != .@"fn") failAbi("{s} is not a function", .{name});
    const fn_info = info.@"fn";

    if (!std.meta.eql(fn_info.attrs.@"callconv", std.builtin.CallingConvention.c)) {
        failAbi("function {s} must use callconv(.c), got {}", .{ name, fn_info.attrs.@"callconv" });
    }
    if (fn_info.param_types.len != expected_param_count or expected_params.len != expected_param_count) {
        failAbi("function {s} expected {d} params, got {d}", .{ name, expected_param_count, fn_info.param_types.len });
    }

    const actual_return_name = comptime typeToName(fn_info.return_type.?);
    if (!std.mem.eql(u8, actual_return_name, expected_return_type)) {
        failAbi("function {s} expected return type '{s}', got '{s}'", .{ name, expected_return_type, actual_return_name });
    }

    inline for (fn_info.param_types, 0..) |param_type, idx| {
        const expected_param_type = expected_params[idx];
        const actual_param_name = comptime typeToName(param_type.?);
        if (!std.mem.eql(u8, actual_param_name, expected_param_type)) {
            failAbi("function {s} param {d} expected type '{s}', got '{s}'", .{ name, idx, expected_param_type, actual_param_name });
        }
    }
}

fn verifyHeaderAgainstSig(
    protos: []const HeaderFuncProto,
    func_name: []const u8,
    expected_return_type: []const u8,
    expected_params: []const []const u8,
    header_matched: []bool,
) void {
    for (protos, 0..) |proto, idx| {
        if (std.mem.eql(u8, proto.name, func_name)) {
            if (header_matched[idx]) {
                failAbi("duplicate prototype '{s}' in zygos.h", .{func_name});
            }
            header_matched[idx] = true;
            if (!std.mem.eql(u8, proto.return_type, expected_return_type)) {
                failAbi("zygos.h return type '{s}' != sig '{s}' for {s}", .{ proto.return_type, expected_return_type, func_name });
            }
            if (proto.params.len != expected_params.len) {
                failAbi("zygos.h param count {d} != sig {d} for {s}", .{ proto.params.len, expected_params.len, func_name });
            }
            for (proto.params, expected_params, 0..) |hp, sp, p_idx| {
                if (!std.mem.eql(u8, hp, sp)) {
                    failAbi("zygos.h param {d} type '{s}' != sig '{s}' for {s}", .{ p_idx, hp, sp, func_name });
                }
            }
            return;
        }
    }
    failAbi("function '{s}' present in zygos_abi.sig but missing from zygos.h", .{func_name});
}

fn checkFunctionSignature(
    alloc: std.mem.Allocator,
    protos: []const HeaderFuncProto,
    header_matched: []bool,
    func_name: []const u8,
    expected_param_count: usize,
    expected_return_type: []const u8,
    it: *std.mem.TokenIterator(u8, .any),
    seen_funcs: *[known_ffi_functions.len]bool,
) !void {
    var expected_params = try alloc.alloc([]const u8, expected_param_count);
    for (0..expected_param_count) |idx| {
        expected_params[idx] = it.next() orelse return error.InvalidSigFormat;
    }
    if (it.next()) |extra| {
        failAbi("function {s} has unexpected trailing token '{s}'", .{ func_name, extra });
    }

    verifyHeaderAgainstSig(protos, func_name, expected_return_type, expected_params, header_matched);

    inline for (known_ffi_functions, 0..) |known_name, idx| {
        if (std.mem.eql(u8, func_name, known_name)) {
            if (seen_funcs[idx]) {
                failAbi("duplicate FFI function entry in signature: {s}", .{func_name});
            }
            seen_funcs[idx] = true;
            const func_val = @field(zygos.ffi, known_name);
            verifyFuncType(known_name, func_val, expected_param_count, expected_return_type, expected_params);
            return;
        }
    }
    failAbi("unknown FFI function declared in signature: {s}", .{func_name});
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.arena.allocator();
    const args = try init.minimal.args.toSlice(alloc);

    if (args.len < 2) {
        std.debug.print("Usage: abi_checker <path_to_sig_file> [path_to_zygos_h]\n", .{});
        std.process.exit(1);
    }
    const sig_file_path = args[1];
    const header_path = if (args.len >= 3)
        args[2]
    else if (std.fs.path.dirname(sig_file_path)) |dir|
        try std.fs.path.join(alloc, &.{ dir, "zygos.h" })
    else
        "src/zygos.h";

    const cwd = std.Io.Dir.cwd();
    const file_data = try cwd.readFileAlloc(init.io, sig_file_path, alloc, .unlimited);
    const header_data = cwd.readFileAlloc(init.io, header_path, alloc, .unlimited) catch |err| {
        failAbi("unable to read C header '{s}': {s}", .{ header_path, @errorName(err) });
    };

    try verifyHeaderVersion(header_data);
    const header_protos = try verifyHeaderTypesAndProtos(alloc, header_data);
    const header_matched = try alloc.alloc(bool, header_protos.len);
    @memset(header_matched, false);

    var seen_value_struct = false;
    var seen_funcs: [known_ffi_functions.len]bool = @splat(false);

    var line_it = std.mem.splitScalar(u8, file_data, '\n');
    while (line_it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r\n");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;

        var it = std.mem.tokenizeAny(u8, trimmed, " \t");
        const entry_type = it.next() orelse continue;

        if (std.mem.eql(u8, entry_type, "zygos_value_ffi")) {
            if (seen_value_struct) failAbi("duplicate struct entry for zygos_value_ffi", .{});
            seen_value_struct = true;

            const expected_size = try std.fmt.parseInt(usize, it.next() orelse return error.InvalidSigFormat, 10);
            const expected_align = try std.fmt.parseInt(usize, it.next() orelse return error.InvalidSigFormat, 10);
            const actual_size = @sizeOf(zygos.ffi.zygos_value_ffi);
            const actual_align = @alignOf(zygos.ffi.zygos_value_ffi);

            if (actual_size != expected_size) failAbi("struct {s} expected size {}, got {}", .{ entry_type, expected_size, actual_size });
            if (actual_align != expected_align) failAbi("struct {s} expected align {}, got {}", .{ entry_type, expected_align, actual_align });

            const kind_offset = @offsetOf(zygos.ffi.zygos_value_ffi, "kind");
            const val_offset = @offsetOf(zygos.ffi.zygos_value_ffi, "val");
            const expected_kind_offset = try std.fmt.parseInt(usize, it.next() orelse return error.InvalidSigFormat, 10);
            const expected_val_offset = try std.fmt.parseInt(usize, it.next() orelse return error.InvalidSigFormat, 10);

            if (kind_offset != expected_kind_offset) failAbi("struct {s}.kind expected offset {}, got {}", .{ entry_type, expected_kind_offset, kind_offset });
            if (val_offset != expected_val_offset) failAbi("struct {s}.val expected offset {}, got {}", .{ entry_type, expected_val_offset, val_offset });
            if (it.next()) |extra| failAbi("struct {s} has unexpected trailing token '{s}'", .{ entry_type, extra });
        } else if (std.mem.eql(u8, entry_type, "fn")) {
            const func_name = it.next() orelse return error.InvalidSigFormat;
            const expected_param_count = try std.fmt.parseInt(usize, it.next() orelse return error.InvalidSigFormat, 10);
            const expected_return_type = it.next() orelse return error.InvalidSigFormat;

            try checkFunctionSignature(alloc, header_protos, header_matched, func_name, expected_param_count, expected_return_type, &it, &seen_funcs);
        } else {
            failAbi("unknown signature entry_type '{s}'", .{entry_type});
        }
    }

    if (!seen_value_struct) failAbi("missing zygos_value_ffi struct definition in signature file", .{});

    var missing_count: usize = 0;
    for (known_ffi_functions, 0..) |known_name, idx| {
        if (!seen_funcs[idx]) {
            std.debug.print("ABI mismatch: exported FFI symbol '{s}' missing from {s}\n", .{ known_name, sig_file_path });
            missing_count += 1;
        }
    }
    for (header_protos, header_matched) |proto, matched| {
        if (!matched) {
            std.debug.print("ABI mismatch: header declaration '{s}' in {s} missing from {s}\n", .{ proto.name, header_path, sig_file_path });
            missing_count += 1;
        }
    }
    if (missing_count > 0) std.process.exit(2);

    std.debug.print("ABI compatibility verification: SUCCESS ({d} functions verified across zygos.h, zygos_abi.sig, and FFI)\n", .{known_ffi_functions.len});
}
