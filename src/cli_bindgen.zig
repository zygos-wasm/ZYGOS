const std = @import("std");
const decoder = @import("decoder.zig");
const validator = @import("validator.zig");
const types = @import("types.zig");
const wit_parser = @import("component/wit_parser.zig");
const capability = @import("wasi/preview3/capability.zig");
pub const escape = @import("cli_bindgen_escape.zig");
pub const collisions = @import("cli_bindgen_collisions.zig");

pub const LanguageTarget = capability.LanguageTarget;
pub const BindingValType = capability.BindingValType;
pub const BindingParam = capability.BindingParam;
pub const BindingFunc = capability.BindingFunc;
pub const BindingInterface = capability.BindingInterface;
pub const LanguageBindingAdapter = capability.LanguageBindingAdapter;

const MAX_BINDGEN_INPUT_BYTES: usize = 64 * 1024 * 1024;

pub fn generateBindingsFromWasm(
    allocator: std.mem.Allocator,
    wasm_bytes: []const u8,
    target: LanguageTarget,
    module_name: []const u8,
) ![]u8 {
    return try generateBindingsFromWasmWithDiagnostic(allocator, wasm_bytes, target, module_name, null);
}

pub fn generateBindingsFromWasmWithDiagnostic(
    allocator: std.mem.Allocator,
    wasm_bytes: []const u8,
    target: LanguageTarget,
    module_name: []const u8,
    diag_out: ?*?collisions.CollisionDiagnostic,
) ![]u8 {
    var dec = decoder.Decoder.init(wasm_bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var val = validator.Validator.init(allocator, &mod);
    try val.validate();
    if (mod.is_component) return error.ComponentBinaryRequiresWit;

    var imported_func_types: std.ArrayList(u32) = .empty;
    defer imported_func_types.deinit(allocator);
    var import_funcs: std.ArrayList(BindingFunc) = .empty;
    defer {
        for (import_funcs.items) |f| {
            allocator.free(f.params);
            allocator.free(f.results);
        }
        import_funcs.deinit(allocator);
    }

    for (mod.imports) |imp| {
        if (imp.desc == .func) {
            const type_idx = imp.desc.func;
            try imported_func_types.append(allocator, type_idx);
            if (type_idx >= mod.types.len) return error.InvalidTypeIndex;
            const ft = switch (mod.types[type_idx].def) {
                .func => |f| f,
                else => return error.InvalidTypeIndex,
            };
            const built = try buildBindingFunc(allocator, imp.name, imp.module, ft, true);
            try import_funcs.append(allocator, built);
        }
    }

    var export_funcs: std.ArrayList(BindingFunc) = .empty;
    defer {
        for (export_funcs.items) |f| {
            allocator.free(f.params);
            allocator.free(f.results);
        }
        export_funcs.deinit(allocator);
    }

    for (mod.exports) |exp| {
        if (exp.desc == .func) {
            const f_idx = exp.desc.func;
            const type_idx: u32 = if (f_idx < imported_func_types.items.len)
                imported_func_types.items[f_idx]
            else blk: {
                const local_idx = f_idx - @as(u32, @intCast(imported_func_types.items.len));
                if (local_idx >= mod.functions.len) return error.InvalidFunctionIndex;
                break :blk mod.functions[local_idx];
            };
            if (type_idx >= mod.types.len) return error.InvalidTypeIndex;
            const ft = switch (mod.types[type_idx].def) {
                .func => |f| f,
                else => return error.InvalidTypeIndex,
            };
            const built = try buildBindingFunc(allocator, exp.name, module_name, ft, false);
            try export_funcs.append(allocator, built);
        }
    }

    return try LanguageBindingAdapter.generateFromInterfaceWithDiagnostic(target, .{
        .module_name = module_name,
        .imports = import_funcs.items,
        .exports = export_funcs.items,
    }, allocator, diag_out);
}

pub fn generateBindingsFromWit(
    allocator: std.mem.Allocator,
    wit_source: []const u8,
    target: LanguageTarget,
    fallback_name: []const u8,
) ![]u8 {
    return try generateBindingsFromWitWithDiagnostic(allocator, wit_source, target, fallback_name, null);
}

pub fn generateBindingsFromWitWithDiagnostic(
    allocator: std.mem.Allocator,
    wit_source: []const u8,
    target: LanguageTarget,
    fallback_name: []const u8,
    diag_out: ?*?collisions.CollisionDiagnostic,
) ![]u8 {
    var parsed = try wit_parser.parseWitFile(allocator, wit_source);
    defer parsed.deinit();
    if (parsed.name.len == 0) {
        return try LanguageBindingAdapter.generateStubsWithDiagnostic(target, fallback_name, allocator, diag_out);
    }
    return try LanguageBindingAdapter.generateFromWitWithDiagnostic(target, &parsed, allocator, diag_out);
}

fn buildBindingFunc(
    allocator: std.mem.Allocator,
    name: []const u8,
    module_name: []const u8,
    ft: types.FuncType,
    is_import: bool,
) !BindingFunc {
    const params = try allocator.alloc(BindingParam, ft.params.len);
    errdefer allocator.free(params);
    for (ft.params, 0..) |pt, i| {
        params[i] = .{
            .name = "arg",
            .ty = BindingValType.fromWasmValType(pt),
        };
    }

    const results = try allocator.alloc(BindingValType, ft.results.len);
    for (ft.results, 0..) |rt, i| {
        results[i] = BindingValType.fromWasmValType(rt);
    }

    return .{
        .name = name,
        .module_name = module_name,
        .params = params,
        .results = results,
        .is_import = is_import,
    };
}

fn defaultModuleName(path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    if (std.mem.endsWith(u8, base, ".wasm")) return base[0 .. base.len - 5];
    if (std.mem.endsWith(u8, base, ".wit")) return base[0 .. base.len - 4];
    return base;
}

pub fn runBindgenCli(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    var input_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var lang_str: ?[]const u8 = null;
    var custom_name: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--lang") or std.mem.eql(u8, arg, "-l")) {
            if (lang_str != null or i + 1 >= args.len) return error.InvalidCliArguments;
            lang_str = args[i + 1];
            i += 2;
        } else if (std.mem.eql(u8, arg, "--out") or std.mem.eql(u8, arg, "-o")) {
            if (out_path != null or i + 1 >= args.len) return error.InvalidCliArguments;
            out_path = args[i + 1];
            i += 2;
        } else if (std.mem.eql(u8, arg, "--name") or std.mem.eql(u8, arg, "-n")) {
            if (custom_name != null or i + 1 >= args.len) return error.InvalidCliArguments;
            custom_name = args[i + 1];
            i += 2;
        } else if (input_path == null and arg.len > 0 and arg[0] != '-') {
            input_path = arg;
            i += 1;
        } else {
            return error.InvalidCliArguments;
        }
    }

    const in_p = input_path orelse return error.InvalidCliArguments;
    const target = LanguageTarget.parse(lang_str orelse "c") orelse return error.InvalidCliArguments;
    const mod_name = custom_name orelse defaultModuleName(in_p);

    const in_file = try std.Io.Dir.cwd().openFile(io, in_p, .{});
    defer in_file.close(io);
    var reader = std.Io.File.Reader.init(in_file, io, &.{});
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = try reader.interface.readSliceShort(&chunk);
        if (n == 0) break;
        if (n > MAX_BINDGEN_INPUT_BYTES - data.items.len) return error.FileTooBig;
        try data.appendSlice(allocator, chunk[0..n]);
    }

    var collision_diag: ?collisions.CollisionDiagnostic = null;
    defer if (collision_diag) |*d| d.deinit(allocator);
    const generated = (if (std.mem.endsWith(u8, in_p, ".wit"))
        generateBindingsFromWitWithDiagnostic(allocator, data.items, target, mod_name, &collision_diag)
    else
        generateBindingsFromWasmWithDiagnostic(allocator, data.items, target, mod_name, &collision_diag)) catch |err| {
        if (err == error.BindgenNameCollision) {
            if (collision_diag) |*d| {
                if (d.formatMessage(allocator)) |msg| {
                    defer allocator.free(msg);
                    std.debug.print("[Error] {s}\n", .{msg});
                } else |_| {}
            }
        }
        return err;
    };
    defer allocator.free(generated);

    if (out_path) |op| {
        var out_file = try std.Io.Dir.cwd().createFile(io, op, .{});
        defer out_file.close(io);
        try out_file.writeStreamingAll(io, generated);
    } else {
        try std.Io.File.stdout().writeStreamingAll(io, generated);
    }
}

pub fn emitCBindings(w: *std.Io.Writer, allocator: std.mem.Allocator, mod_ident: []const u8, mod_upper: []const u8, iface: BindingInterface) !void {
    try collisions.validateC(allocator, mod_ident, mod_upper, iface, null);
    try w.writeAll("/* ZYGOS Auto-Generated C/C++ Bindings for ");
    try escape.writeCBlockComment(w, iface.module_name);
    try w.print(
        \\ */
        \\#ifndef ZYGOS_{s}_BINDINGS_H
        \\#define ZYGOS_{s}_BINDINGS_H
        \\
        \\#include <stddef.h>
        \\#include <stdint.h>
        \\
        \\#ifdef __cplusplus
        \\extern "C" {{
        \\#endif
        \\
        \\typedef struct zygos_store_t zygos_store_t;
        \\typedef struct zygos_instance_t zygos_instance_t;
        \\
        \\typedef enum {{
        \\    ZYGOS_VAL_I32 = 0,
        \\    ZYGOS_VAL_I64 = 1,
        \\    ZYGOS_VAL_F32 = 2,
        \\    ZYGOS_VAL_F64 = 3,
        \\    ZYGOS_VAL_EXTERNREF = 4,
        \\    ZYGOS_VAL_FUNCREF = 5
        \\}} zygos_val_kind_t;
        \\
        \\typedef struct {{
        \\    zygos_val_kind_t kind;
        \\    union {{
        \\        int32_t i32;
        \\        int64_t i64;
        \\        float f32;
        \\        double f64;
        \\        void* ref;
        \\    }} val;
        \\}} zygos_value_t;
        \\
        \\typedef struct {{
        \\    zygos_store_t* store;
        \\    zygos_instance_t* instance;
        \\    uint32_t handle_id;
        \\}} {s}_ctx_t;
        \\
        \\int32_t zygos_func_call(
        \\    zygos_store_t* store,
        \\    zygos_instance_t* instance,
        \\    const char* name,
        \\    const zygos_value_t* args,
        \\    uint32_t args_len,
        \\    zygos_value_t* results,
        \\    uint32_t results_len,
        \\    size_t* out_len
        \\);
        \\
    , .{ mod_upper, mod_upper, mod_ident });

    for (iface.imports) |imp| {
        const fn_ident = try LanguageBindingAdapter.sanitizeIdent(allocator, imp.name);
        defer allocator.free(fn_ident);
        const ret_ty = if (imp.results.len == 1) imp.results[0].cType() else "int32_t";
        try w.writeAll("/* Imported host callback: ");
        try escape.writeCBlockComment(w, imp.module_name);
        try w.writeByte('.');
        try escape.writeCBlockComment(w, imp.name);
        try w.print(" */\ntypedef {s} (*{s}_import_{s}_fn_t)(void* userdata", .{ ret_ty, mod_ident, fn_ident });
        for (imp.params, 0..) |p, pi| {
            const p_ident = try LanguageBindingAdapter.sanitizeIdent(allocator, p.name);
            defer allocator.free(p_ident);
            try w.print(", {s} {s}_{d}", .{ p.ty.cType(), p_ident, pi });
        }
        try w.writeAll(");\n");
    }

    for (iface.exports) |exp| {
        const fn_ident = try LanguageBindingAdapter.sanitizeIdent(allocator, exp.name);
        defer allocator.free(fn_ident);

        if (exp.results.len > 1) {
            try w.print("\ntypedef struct {{\n", .{});
            for (exp.results, 0..) |r, ri| {
                try w.print("    {s} r{d};\n", .{ r.cType(), ri });
            }
            try w.print("}} {s}_{s}_result_t;\n", .{ mod_ident, fn_ident });
        }

        const ret_ty: []const u8 = if (exp.results.len == 1) exp.results[0].cType() else "int32_t";
        try w.print("\nstatic inline {s} {s}_{s}(const {s}_ctx_t* ctx", .{ ret_ty, mod_ident, fn_ident, mod_ident });
        for (exp.params, 0..) |p, pi| {
            const p_ident = try LanguageBindingAdapter.sanitizeIdent(allocator, p.name);
            defer allocator.free(p_ident);
            try w.print(", {s} {s}_{d}", .{ p.ty.cType(), p_ident, pi });
        }
        if (exp.results.len > 1) {
            try w.print(", {s}_{s}_result_t* out_res", .{ mod_ident, fn_ident });
        }
        try w.writeAll(") {\n");
        if (exp.params.len > 0) {
            try w.print("    zygos_value_t args[{d}];\n", .{exp.params.len});
            for (exp.params, 0..) |p, pi| {
                const p_ident = try LanguageBindingAdapter.sanitizeIdent(allocator, p.name);
                defer allocator.free(p_ident);
                try w.print("    args[{d}].kind = {s};\n", .{ pi, p.ty.cKindMacro() });
                if (p.ty == .string_ptr) {
                    try w.print("    args[{d}].val.ref = (void*){s}_{d};\n", .{ pi, p_ident, pi });
                } else {
                    try w.print("    args[{d}].val.{s} = {s}_{d};\n", .{ pi, p.ty.cFieldName(), p_ident, pi });
                }
            }
        }
        const res_cap = if (exp.results.len > 0) exp.results.len else 1;
        try w.print("    zygos_value_t results[{d}];\n    size_t out_len = 0;\n", .{res_cap});
        const args_expr = if (exp.params.len > 0) "args" else "NULL";
        const res_expr = if (exp.results.len > 0) "results" else "NULL";
        try w.writeAll("    int32_t rc = zygos_func_call(ctx->store, ctx->instance, \"");
        try escape.writeCString(w, exp.name);
        try w.print("\", {s}, {d}, {s}, {d}, &out_len);\n", .{
            args_expr, exp.params.len, res_expr, exp.results.len,
        });
        if (exp.results.len == 0) {
            try w.writeAll("    (void)results;\n    (void)out_len;\n    return rc;\n");
        } else if (exp.results.len == 1) {
            try w.print("    if (rc != 0 || out_len < 1) return ({s})0;\n    return results[0].val.{s};\n", .{ ret_ty, exp.results[0].cFieldName() });
        } else {
            try w.writeAll("    if (rc != 0) return rc;\n");
            for (exp.results, 0..) |r, ri| {
                try w.print("    if (out_res != NULL && out_len > {d}) out_res->r{d} = results[{d}].val.{s};\n", .{ ri, ri, ri, r.cFieldName() });
            }
            try w.writeAll("    return 0;\n");
        }
        try w.writeAll("}\n");
    }

    try w.writeAll("\n#ifdef __cplusplus\n}\n#endif\n\n#endif\n");
}

pub fn emitPythonBindings(w: *std.Io.Writer, allocator: std.mem.Allocator, mod_ident: []const u8, iface: BindingInterface) !void {
    try collisions.validatePython(allocator, mod_ident, iface, null);
    try w.writeAll("# ZYGOS Auto-Generated Python ctypes Bindings for ");
    try escape.writeLineComment(w, iface.module_name);
    try w.writeAll(
        \\
        \\import ctypes
        \\
        \\class ZygosValueUnion(ctypes.Union):
        \\    _fields_ = [
        \\        ("i32", ctypes.c_int32),
        \\        ("i64", ctypes.c_int64),
        \\        ("f32", ctypes.c_float),
        \\        ("f64", ctypes.c_double),
        \\        ("ref", ctypes.c_void_p),
        \\    ]
        \\
        \\class ZygosValue(ctypes.Structure):
        \\    _fields_ = [("kind", ctypes.c_uint32), ("val", ZygosValueUnion)]
        \\
        \\class 
    );
    try escape.writePythonIdent(w, mod_ident);
    try w.writeAll(
        \\:
        \\    def __init__(self, lib, store=None, instance=None, handle_id=1):
        \\        self.lib = lib
        \\        self.store = store
        \\        self.instance = instance
        \\        self.handle_id = handle_id
        \\        if self.lib is not None and hasattr(self.lib, "zygos_invoke_by_name"):
        \\            self.lib.zygos_invoke_by_name.argtypes = [
        \\                ctypes.c_void_p, ctypes.c_void_p, ctypes.c_char_p,
        \\                ctypes.POINTER(ZygosValue), ctypes.c_uint32,
        \\                ctypes.POINTER(ZygosValue), ctypes.c_uint32,
        \\                ctypes.POINTER(ctypes.c_size_t),
        \\            ]
        \\            self.lib.zygos_invoke_by_name.restype = ctypes.c_int32
        \\
    );

    for (iface.exports) |exp| {
        const fn_ident = try LanguageBindingAdapter.sanitizeIdent(allocator, exp.name);
        defer allocator.free(fn_ident);
        try w.writeAll("    def ");
        try escape.writePythonIdent(w, fn_ident);
        try w.writeAll("(self");
        for (exp.params, 0..) |p, pi| {
            const p_ident = try LanguageBindingAdapter.sanitizeIdent(allocator, p.name);
            defer allocator.free(p_ident);
            try w.print(", {s}_{d}", .{ p_ident, pi });
        }
        try w.writeAll("):\n");
        if (exp.params.len > 0) {
            try w.print("        args_arr = (ZygosValue * {d})()\n", .{exp.params.len});
            for (exp.params, 0..) |p, pi| {
                const p_ident = try LanguageBindingAdapter.sanitizeIdent(allocator, p.name);
                defer allocator.free(p_ident);
                const kind_num: u32 = switch (p.ty) {
                    .i32, .string_ptr, .void_t => 0,
                    .i64 => 1,
                    .f32 => 2,
                    .f64 => 3,
                    .handle => 4,
                };
                try w.print("        args_arr[{d}].kind = {d}\n        args_arr[{d}].val.{s} = {s}_{d}\n", .{ pi, kind_num, pi, p.ty.cFieldName(), p_ident, pi });
            }
        } else {
            try w.writeAll("        args_arr = None\n");
        }
        if (exp.results.len > 0) {
            try w.print("        res_arr = (ZygosValue * {d})()\n", .{exp.results.len});
        } else {
            try w.writeAll("        res_arr = None\n");
        }
        try w.writeAll("        out_len = ctypes.c_size_t(0)\n        rc = self.lib.zygos_invoke_by_name(self.store, self.instance, b\"");
        try escape.writePythonBytes(w, exp.name);
        try w.print(
            \\", args_arr, {d}, res_arr, {d}, ctypes.byref(out_len))
            \\        if rc != 0:
            \\            raise RuntimeError(f"zygos call failed: {{rc}}")
            \\
        , .{ exp.params.len, exp.results.len });
        if (exp.results.len == 0) {
            try w.writeAll("        return None\n");
        } else if (exp.results.len == 1) {
            try w.print("        return res_arr[0].val.{s}\n", .{exp.results[0].cFieldName()});
        } else {
            try w.writeAll("        return (");
            for (exp.results, 0..) |r, ri| {
                if (ri > 0) try w.writeAll(", ");
                try w.print("res_arr[{d}].val.{s}", .{ ri, r.cFieldName() });
            }
            try w.writeAll(")\n");
        }
    }
}

pub fn emitRustBindings(w: *std.Io.Writer, allocator: std.mem.Allocator, mod_ident: []const u8, iface: BindingInterface) !void {
    try collisions.validateRust(allocator, mod_ident, iface, null);
    try w.writeAll("// ZYGOS Auto-Generated Rust FFI Bindings for ");
    try escape.writeLineComment(w, iface.module_name);
    try w.writeAll("\npub mod ");
    try escape.writeRustIdent(w, mod_ident);
    try w.writeAll(
        \\ {
        \\    use core::ffi::{c_char, c_void};
        \\
        \\    #[repr(u32)]
        \\    #[derive(Copy, Clone, Debug, PartialEq, Eq)]
        \\    pub enum ZygosValKind { I32 = 0, I64 = 1, F32 = 2, F64 = 3, ExternRef = 4, FuncRef = 5 }
        \\
        \\    #[repr(C)]
        \\    #[derive(Copy, Clone)]
        \\    pub union ZygosValueData { pub i32_val: i32, pub i64_val: i64, pub f32_val: f32, pub f64_val: f64, pub ptr_val: *mut c_void }
        \\
        \\    #[repr(C)]
        \\    #[derive(Copy, Clone)]
        \\    pub struct ZygosValue { pub kind: ZygosValKind, pub val: ZygosValueData }
        \\
        \\    extern "C" {
        \\        pub fn zygos_invoke_by_name(
        \\            store: *mut c_void, instance: *mut c_void, name: *const c_char,
        \\            args: *const ZygosValue, args_len: u32,
        \\            results: *mut ZygosValue, results_len: u32, out_len: *mut usize,
        \\        ) -> i32;
        \\    }
        \\
        \\    pub struct ComponentHandle { pub store: *mut c_void, pub instance: *mut c_void, pub id: u32 }
        \\
        \\    impl ComponentHandle {
        \\        pub fn new(store: *mut c_void, instance: *mut c_void) -> Self { Self { store, instance, id: 1 } }
        \\
    );

    for (iface.exports) |exp| {
        const fn_ident = try LanguageBindingAdapter.sanitizeIdent(allocator, exp.name);
        defer allocator.free(fn_ident);
        try w.writeAll("        pub fn ");
        try escape.writeRustIdent(w, fn_ident);
        try w.writeAll("(&self");
        for (exp.params, 0..) |p, pi| {
            const p_ident = try LanguageBindingAdapter.sanitizeIdent(allocator, p.name);
            defer allocator.free(p_ident);
            try w.print(", {s}_{d}: {s}", .{ p_ident, pi, p.ty.rustType() });
        }
        if (exp.results.len == 0) {
            try w.writeAll(") -> Result<(), i32> {\n");
        } else if (exp.results.len == 1) {
            try w.print(") -> Result<{s}, i32> {{\n", .{exp.results[0].rustType()});
        } else {
            try w.writeAll(") -> Result<(");
            for (exp.results, 0..) |r, ri| {
                if (ri > 0) try w.writeAll(", ");
                try w.writeAll(r.rustType());
            }
            try w.writeAll("), i32> {\n");
        }
        if (exp.params.len > 0) {
            try w.print("            let args: [ZygosValue; {d}] = [\n", .{exp.params.len});
            for (exp.params, 0..) |p, pi| {
                const p_ident = try LanguageBindingAdapter.sanitizeIdent(allocator, p.name);
                defer allocator.free(p_ident);
                const variant = switch (p.ty) {
                    .i32, .string_ptr, .void_t => "ZygosValKind::I32",
                    .i64 => "ZygosValKind::I64",
                    .f32 => "ZygosValKind::F32",
                    .f64 => "ZygosValKind::F64",
                    .handle => "ZygosValKind::ExternRef",
                };
                const field_nm = switch (p.ty) {
                    .i32, .void_t => "i32_val",
                    .i64 => "i64_val",
                    .f32 => "f32_val",
                    .f64 => "f64_val",
                    .string_ptr, .handle => "ptr_val",
                };
                const cast_expr = if (p.ty == .string_ptr) " as *mut c_void" else "";
                try w.print("                ZygosValue {{ kind: {s}, val: ZygosValueData {{ {s}: {s}_{d}{s} }} }},\n", .{ variant, field_nm, p_ident, pi, cast_expr });
            }
            try w.writeAll("            ];\n");
        }
        if (exp.results.len > 0) {
            try w.print("            let mut results = [ZygosValue {{ kind: ZygosValKind::I32, val: ZygosValueData {{ i64_val: 0 }} }}; {d}];\n", .{exp.results.len});
        }
        const args_ptr = if (exp.params.len > 0) "args.as_ptr()" else "core::ptr::null()";
        const res_ptr = if (exp.results.len > 0) "results.as_mut_ptr()" else "core::ptr::null_mut()";
        try w.writeAll("            let mut out_len: usize = 0;\n            let name = \"");
        try escape.writeRustString(w, exp.name);
        try w.print(
            \\\0";
            \\            let rc = unsafe {{ zygos_invoke_by_name(self.store, self.instance, name.as_ptr() as *const c_char, {s}, {d}, {s}, {d}, &mut out_len) }};
            \\            if rc != 0 {{ return Err(rc); }}
            \\
        , .{ args_ptr, exp.params.len, res_ptr, exp.results.len });
        if (exp.results.len == 0) {
            try w.writeAll("            Ok(())\n");
        } else if (exp.results.len == 1) {
            const rf = switch (exp.results[0]) {
                .i32, .void_t => "i32_val",
                .i64 => "i64_val",
                .f32 => "f32_val",
                .f64 => "f64_val",
                else => "ptr_val",
            };
            try w.print("            Ok(unsafe {{ results[0].val.{s} }})\n", .{rf});
        } else {
            try w.writeAll("            Ok((");
            for (exp.results, 0..) |r, ri| {
                if (ri > 0) try w.writeAll(", ");
                const rf = switch (r) {
                    .i32, .void_t => "i32_val",
                    .i64 => "i64_val",
                    .f32 => "f32_val",
                    .f64 => "f64_val",
                    else => "ptr_val",
                };
                try w.print("unsafe {{ results[{d}].val.{s} }}", .{ ri, rf });
            }
            try w.writeAll("))\n");
        }
        try w.writeAll("        }\n");
    }
    try w.writeAll("    }\n}\n");
}

pub fn emitGoBindings(w: *std.Io.Writer, allocator: std.mem.Allocator, mod_ident: []const u8, iface: BindingInterface) !void {
    try collisions.validateGo(allocator, mod_ident, iface, null);
    try w.writeAll("// ZYGOS Auto-Generated Go cgo Bindings for ");
    try escape.writeLineComment(w, iface.module_name);
    try w.writeAll("\npackage ");
    try escape.writeGoIdent(w, mod_ident);
    try w.writeAll(
        \\
        \\
        \\/*
        \\#include <stdint.h>
        \\#include <stddef.h>
        \\#include <stdlib.h>
        \\typedef struct zygos_store_t zygos_store_t;
        \\typedef struct zygos_instance_t zygos_instance_t;
        \\typedef struct {
        \\    uint32_t kind;
        \\    union { int32_t i32; int64_t i64; float f32; double f64; void* ref; } val;
        \\} zygos_value;
        \\extern int32_t zygos_invoke_by_name(zygos_store_t* store, zygos_instance_t* instance, const char* name, const zygos_value* args, uint32_t args_len, zygos_value* results, uint32_t results_len, size_t* out_len);
        \\*/
        \\import "C"
        \\import (
        \\    "fmt"
        \\    "unsafe"
        \\)
        \\
        \\type ComponentHandle struct {
        \\    Store    *C.zygos_store_t
        \\    Instance *C.zygos_instance_t
        \\    ID       uint32
        \\}
        \\
    );

    for (iface.exports) |exp| {
        const fn_ident = try LanguageBindingAdapter.sanitizeIdent(allocator, exp.name);
        defer allocator.free(fn_ident);
        try w.print("func (c *ComponentHandle) Call_{s}(", .{fn_ident});
        for (exp.params, 0..) |p, pi| {
            const p_ident = try LanguageBindingAdapter.sanitizeIdent(allocator, p.name);
            defer allocator.free(p_ident);
            if (pi > 0) try w.writeAll(", ");
            try w.print("{s}_{d} {s}", .{ p_ident, pi, p.ty.goType() });
        }
        try w.writeAll(") (");
        for (exp.results, 0..) |r, ri| {
            if (ri > 0) try w.writeAll(", ");
            try w.writeAll(r.goType());
        }
        if (exp.results.len > 0) try w.writeAll(", ");
        try w.writeAll("error) {\n");
        try w.writeAll("    cname := C.CString(\"");
        try escape.writeGoString(w, exp.name);
        try w.writeAll("\")\n    defer C.free(unsafe.Pointer(cname))\n");
        if (exp.params.len > 0) {
            try w.print("    var args [{d}]C.zygos_value\n", .{exp.params.len});
            for (exp.params, 0..) |p, pi| {
                const p_ident = try LanguageBindingAdapter.sanitizeIdent(allocator, p.name);
                defer allocator.free(p_ident);
                const kind_num: u32 = switch (p.ty) {
                    .i32, .string_ptr, .void_t => 0,
                    .i64 => 1,
                    .f32 => 2,
                    .f64 => 3,
                    .handle => 4,
                };
                try w.print("    args[{d}].kind = {d}\n", .{ pi, kind_num });
                const gct = p.ty.goCType();
                if (p.ty == .i32 or p.ty == .i64 or p.ty == .f32 or p.ty == .f64) {
                    try w.print("    *(*{s})(unsafe.Pointer(&args[{d}].val)) = {s}({s}_{d})\n", .{ gct, pi, gct, p_ident, pi });
                }
            }
        }
        if (exp.results.len > 0) {
            try w.print("    var results [{d}]C.zygos_value\n", .{exp.results.len});
        }
        const args_arg = if (exp.params.len > 0) "&args[0]" else "nil";
        const res_arg = if (exp.results.len > 0) "&results[0]" else "nil";
        try w.print(
            \\    var outLen C.size_t
            \\    rc := C.zygos_invoke_by_name(c.Store, c.Instance, cname, {s}, {d}, {s}, {d}, &outLen)
            \\    if rc != 0 {{
            \\        return 
        , .{ args_arg, exp.params.len, res_arg, exp.results.len });
        for (exp.results) |r| {
            const zero_val = switch (r) {
                .i32, .i64, .f32, .f64 => "0",
                .string_ptr => "\"\"",
                else => "nil",
            };
            try w.print("{s}, ", .{zero_val});
        }
        try w.writeAll("fmt.Errorf(\"zygos call failed: %d\", int(rc))\n    }\n    return ");
        for (exp.results, 0..) |r, ri| {
            try w.print("{s}(*(*{s})(unsafe.Pointer(&results[{d}].val))), ", .{ r.goType(), r.goCType(), ri });
        }
        try w.writeAll("nil\n}\n");
    }
}
