const std = @import("std");
const capability = @import("wasi/preview3/capability.zig");
const escape = @import("cli_bindgen_escape.zig");

pub const Error = error{BindgenNameCollision};

pub const Emitter = enum {
    c_cpp,
    python,
    rust,
    go,

    pub fn fromTarget(target: capability.LanguageTarget) Emitter {
        return switch (target) {
            .c_cpp => .c_cpp,
            .python => .python,
            .rust => .rust,
            .go => .go,
        };
    }

    pub fn name(self: Emitter) []const u8 {
        return switch (self) {
            .c_cpp => "c",
            .python => "python",
            .rust => "rust",
            .go => "go",
        };
    }
};

pub const SymbolKind = enum {
    module,
    import_callback,
    export_func,
    export_result_struct,

    pub fn label(self: SymbolKind) []const u8 {
        return switch (self) {
            .module => "module",
            .import_callback => "import",
            .export_func => "export",
            .export_result_struct => "export result struct",
        };
    }
};

pub const CollisionKind = enum {
    reserved_template_symbol,
    duplicate_emitted_symbol,
};

pub const CollisionDiagnostic = struct {
    emitter: Emitter,
    collision_kind: CollisionKind,
    offending_kind: SymbolKind,
    offending_raw_name: []u8,
    emitted_ident: []u8,
    existing_kind: ?SymbolKind = null,
    existing_raw_name: ?[]u8 = null,

    pub fn deinit(self: *CollisionDiagnostic, allocator: std.mem.Allocator) void {
        allocator.free(self.offending_raw_name);
        allocator.free(self.emitted_ident);
        if (self.existing_raw_name) |existing| {
            allocator.free(existing);
        }
        self.* = undefined;
    }

    pub fn formatMessage(self: *const CollisionDiagnostic, allocator: std.mem.Allocator) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const w = &out.writer;
        try w.print("bindgen({s}): {s} '", .{ self.emitter.name(), self.offending_kind.label() });
        try escape.writeLineComment(w, self.offending_raw_name);
        try w.writeAll("' emits identifier '");
        try escape.writeLineComment(w, self.emitted_ident);
        switch (self.collision_kind) {
            .reserved_template_symbol => {
                try w.writeAll("' which collides with reserved template symbol '");
                try escape.writeLineComment(w, self.emitted_ident);
                try w.writeByte('\'');
            },
            .duplicate_emitted_symbol => {
                const ex_kind = self.existing_kind orelse .export_func;
                const ex_raw = self.existing_raw_name orelse "";
                try w.print("' which collides with previously emitted {s} '", .{ex_kind.label()});
                try escape.writeLineComment(w, ex_raw);
                try w.writeByte('\'');
            },
        }
        return try out.toOwnedSlice();
    }
};

// Source-derived reserved symbols from the four templates in cli_bindgen.zig.
pub const c_fixed_reserved = [_][]const u8{
    "zygos_store_t",
    "zygos_instance_t",
    "zygos_val_kind_t",
    "zygos_value_t",
    "ZYGOS_VAL_I32",
    "ZYGOS_VAL_I64",
    "ZYGOS_VAL_F32",
    "ZYGOS_VAL_F64",
    "ZYGOS_VAL_EXTERNREF",
    "ZYGOS_VAL_FUNCREF",
    "zygos_func_call",
    "size_t",
    "int32_t",
    "int64_t",
    "uint32_t",
    "NULL",
};

pub const python_module_reserved = [_][]const u8{
    "ctypes",
    "ZygosValueUnion",
    "ZygosValue",
    "hasattr",
    "RuntimeError",
};

pub const python_class_reserved = [_][]const u8{
    "__init__",
    "lib",
    "store",
    "instance",
    "handle_id",
};

pub const rust_module_reserved = [_][]const u8{
    "core",
};

pub const rust_impl_reserved = [_][]const u8{
    "new",
};

// Fields on ComponentHandle share Go's selector namespace with methods.
pub const go_handle_reserved = [_][]const u8{
    "Store",
    "Instance",
    "ID",
};

const SeenEntry = struct {
    kind: SymbolKind,
    raw_name: []u8,
};

const SeenMap = struct {
    allocator: std.mem.Allocator,
    map: std.StringHashMap(SeenEntry),

    fn init(allocator: std.mem.Allocator) SeenMap {
        return .{
            .allocator = allocator,
            .map = std.StringHashMap(SeenEntry).init(allocator),
        };
    }

    fn deinit(self: *SeenMap) void {
        var it = self.map.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.raw_name);
        }
        self.map.deinit();
    }

    fn checkAndInsert(
        self: *SeenMap,
        emitter: Emitter,
        sym_kind: SymbolKind,
        raw_name: []const u8,
        emitted_ident: []const u8,
        diag_out: ?*?CollisionDiagnostic,
    ) !void {
        if (self.map.get(emitted_ident)) |existing| {
            try setDuplicateDiag(self.allocator, diag_out, emitter, sym_kind, raw_name, emitted_ident, existing.kind, existing.raw_name);
            return error.BindgenNameCollision;
        }
        const key_copy = try self.allocator.dupe(u8, emitted_ident);
        errdefer self.allocator.free(key_copy);
        const raw_copy = try self.allocator.dupe(u8, raw_name);
        errdefer self.allocator.free(raw_copy);
        try self.map.put(key_copy, .{ .kind = sym_kind, .raw_name = raw_copy });
    }
};

fn containsName(list: []const []const u8, ident: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, ident)) return true;
    }
    return false;
}

fn setReservedDiag(
    allocator: std.mem.Allocator,
    diag_out: ?*?CollisionDiagnostic,
    emitter: Emitter,
    offending_kind: SymbolKind,
    offending_raw_name: []const u8,
    emitted_ident: []const u8,
) !void {
    const slot = diag_out orelse return;
    const raw_copy = try allocator.dupe(u8, offending_raw_name);
    errdefer allocator.free(raw_copy);
    const ident_copy = try allocator.dupe(u8, emitted_ident);
    if (slot.*) |*prev| prev.deinit(allocator);
    slot.* = .{
        .emitter = emitter,
        .collision_kind = .reserved_template_symbol,
        .offending_kind = offending_kind,
        .offending_raw_name = raw_copy,
        .emitted_ident = ident_copy,
    };
}

fn setDuplicateDiag(
    allocator: std.mem.Allocator,
    diag_out: ?*?CollisionDiagnostic,
    emitter: Emitter,
    offending_kind: SymbolKind,
    offending_raw_name: []const u8,
    emitted_ident: []const u8,
    existing_kind: SymbolKind,
    existing_raw_name: []const u8,
) !void {
    const slot = diag_out orelse return;
    const raw_copy = try allocator.dupe(u8, offending_raw_name);
    errdefer allocator.free(raw_copy);
    const ident_copy = try allocator.dupe(u8, emitted_ident);
    errdefer allocator.free(ident_copy);
    const existing_copy = try allocator.dupe(u8, existing_raw_name);
    if (slot.*) |*prev| prev.deinit(allocator);
    slot.* = .{
        .emitter = emitter,
        .collision_kind = .duplicate_emitted_symbol,
        .offending_kind = offending_kind,
        .offending_raw_name = raw_copy,
        .emitted_ident = ident_copy,
        .existing_kind = existing_kind,
        .existing_raw_name = existing_copy,
    };
}

fn formatIdentWithEscape(
    allocator: std.mem.Allocator,
    raw_ident: []const u8,
    comptime write_fn: anytype,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try write_fn(&out.writer, raw_ident);
    return try out.toOwnedSlice();
}

fn isCReserved(ident: []const u8, guard_macro: []const u8, ctx_sym: ?[]const u8) bool {
    if (containsName(&c_fixed_reserved, ident)) return true;
    if (std.mem.eql(u8, ident, guard_macro)) return true;
    if (ctx_sym) |ctx| {
        if (std.mem.eql(u8, ident, ctx)) return true;
    }
    return false;
}

pub fn validateInterface(
    allocator: std.mem.Allocator,
    target: capability.LanguageTarget,
    mod_ident: []const u8,
    mod_upper: []const u8,
    iface: capability.BindingInterface,
    diag_out: ?*?CollisionDiagnostic,
) !void {
    switch (target) {
        .c_cpp => try validateC(allocator, mod_ident, mod_upper, iface, diag_out),
        .python => try validatePython(allocator, mod_ident, iface, diag_out),
        .rust => try validateRust(allocator, mod_ident, iface, diag_out),
        .go => try validateGo(allocator, mod_ident, iface, diag_out),
    }
}

pub fn validateC(
    allocator: std.mem.Allocator,
    mod_ident: []const u8,
    mod_upper: []const u8,
    iface: capability.BindingInterface,
    diag_out: ?*?CollisionDiagnostic,
) !void {
    const guard_macro = try std.fmt.allocPrint(allocator, "ZYGOS_{s}_BINDINGS_H", .{mod_upper});
    defer allocator.free(guard_macro);
    const ctx_sym = try std.fmt.allocPrint(allocator, "{s}_ctx_t", .{mod_ident});
    defer allocator.free(ctx_sym);

    if (isCReserved(ctx_sym, guard_macro, null)) {
        try setReservedDiag(allocator, diag_out, .c_cpp, .module, iface.module_name, ctx_sym);
        return error.BindgenNameCollision;
    }

    var seen = SeenMap.init(allocator);
    defer seen.deinit();

    for (iface.imports) |imp| {
        const fn_ident = try capability.LanguageBindingAdapter.sanitizeIdent(allocator, imp.name);
        defer allocator.free(fn_ident);
        const sym = try std.fmt.allocPrint(allocator, "{s}_import_{s}_fn_t", .{ mod_ident, fn_ident });
        defer allocator.free(sym);
        const raw_label = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ imp.module_name, imp.name });
        defer allocator.free(raw_label);

        if (isCReserved(sym, guard_macro, ctx_sym)) {
            try setReservedDiag(allocator, diag_out, .c_cpp, .import_callback, raw_label, sym);
            return error.BindgenNameCollision;
        }
        try seen.checkAndInsert(.c_cpp, .import_callback, raw_label, sym, diag_out);
    }

    for (iface.exports) |exp| {
        const fn_ident = try capability.LanguageBindingAdapter.sanitizeIdent(allocator, exp.name);
        defer allocator.free(fn_ident);

        if (exp.results.len > 1) {
            const res_sym = try std.fmt.allocPrint(allocator, "{s}_{s}_result_t", .{ mod_ident, fn_ident });
            defer allocator.free(res_sym);
            if (isCReserved(res_sym, guard_macro, ctx_sym)) {
                try setReservedDiag(allocator, diag_out, .c_cpp, .export_result_struct, exp.name, res_sym);
                return error.BindgenNameCollision;
            }
            try seen.checkAndInsert(.c_cpp, .export_result_struct, exp.name, res_sym, diag_out);
        }

        const fn_sym = try std.fmt.allocPrint(allocator, "{s}_{s}", .{ mod_ident, fn_ident });
        defer allocator.free(fn_sym);
        if (isCReserved(fn_sym, guard_macro, ctx_sym)) {
            try setReservedDiag(allocator, diag_out, .c_cpp, .export_func, exp.name, fn_sym);
            return error.BindgenNameCollision;
        }
        try seen.checkAndInsert(.c_cpp, .export_func, exp.name, fn_sym, diag_out);
    }
}

pub fn validatePython(
    allocator: std.mem.Allocator,
    mod_ident: []const u8,
    iface: capability.BindingInterface,
    diag_out: ?*?CollisionDiagnostic,
) !void {
    const py_mod = try formatIdentWithEscape(allocator, mod_ident, escape.writePythonIdent);
    defer allocator.free(py_mod);
    if (containsName(&python_module_reserved, py_mod)) {
        try setReservedDiag(allocator, diag_out, .python, .module, iface.module_name, py_mod);
        return error.BindgenNameCollision;
    }

    var seen = SeenMap.init(allocator);
    defer seen.deinit();

    for (iface.exports) |exp| {
        const fn_ident = try capability.LanguageBindingAdapter.sanitizeIdent(allocator, exp.name);
        defer allocator.free(fn_ident);
        const py_fn = try formatIdentWithEscape(allocator, fn_ident, escape.writePythonIdent);
        defer allocator.free(py_fn);

        if (containsName(&python_class_reserved, py_fn)) {
            try setReservedDiag(allocator, diag_out, .python, .export_func, exp.name, py_fn);
            return error.BindgenNameCollision;
        }
        try seen.checkAndInsert(.python, .export_func, exp.name, py_fn, diag_out);
    }
}

pub fn validateRust(
    allocator: std.mem.Allocator,
    mod_ident: []const u8,
    iface: capability.BindingInterface,
    diag_out: ?*?CollisionDiagnostic,
) !void {
    const rs_mod = try formatIdentWithEscape(allocator, mod_ident, escape.writeRustIdent);
    defer allocator.free(rs_mod);
    if (containsName(&rust_module_reserved, rs_mod)) {
        try setReservedDiag(allocator, diag_out, .rust, .module, iface.module_name, rs_mod);
        return error.BindgenNameCollision;
    }

    var seen = SeenMap.init(allocator);
    defer seen.deinit();

    for (iface.exports) |exp| {
        const fn_ident = try capability.LanguageBindingAdapter.sanitizeIdent(allocator, exp.name);
        defer allocator.free(fn_ident);
        const rs_fn = try formatIdentWithEscape(allocator, fn_ident, escape.writeRustIdent);
        defer allocator.free(rs_fn);

        if (containsName(&rust_impl_reserved, rs_fn)) {
            try setReservedDiag(allocator, diag_out, .rust, .export_func, exp.name, rs_fn);
            return error.BindgenNameCollision;
        }
        try seen.checkAndInsert(.rust, .export_func, exp.name, rs_fn, diag_out);
    }
}

pub fn validateGo(
    allocator: std.mem.Allocator,
    mod_ident: []const u8,
    iface: capability.BindingInterface,
    diag_out: ?*?CollisionDiagnostic,
) !void {
    // Go package names occupy their own clause scope; underscore is already
    // escaped by escape.writeGoIdent, so only ComponentHandle selectors apply.
    _ = mod_ident;

    var seen = SeenMap.init(allocator);
    defer seen.deinit();

    for (iface.exports) |exp| {
        const fn_ident = try capability.LanguageBindingAdapter.sanitizeIdent(allocator, exp.name);
        defer allocator.free(fn_ident);
        const go_method = try std.fmt.allocPrint(allocator, "Call_{s}", .{fn_ident});
        defer allocator.free(go_method);

        if (containsName(&go_handle_reserved, go_method)) {
            try setReservedDiag(allocator, diag_out, .go, .export_func, exp.name, go_method);
            return error.BindgenNameCollision;
        }
        try seen.checkAndInsert(.go, .export_func, exp.name, go_method, diag_out);
    }
}
