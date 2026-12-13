const std = @import("std");
const module_pkg = @import("../module.zig");
pub const ComponentInstance = @import("instance.zig").ComponentInstance;

/// WebAssembly Component Model type definitions (Wasm 3.0 / WIT).
pub const COMPONENT_MAGIC = [4]u8{ 0x00, 0x61, 0x73, 0x6d };
pub const COMPONENT_VERSION = [4]u8{ 0x0d, 0x00, 0x01, 0x00 };

pub const ComponentHeader = struct {
    magic: [4]u8,
    version: [4]u8,

    pub fn parse(bytes: []const u8) !ComponentHeader {
        if (bytes.len < 8) return error.TruncatedComponent;
        if (!std.mem.eql(u8, bytes[0..4], &COMPONENT_MAGIC)) return error.InvalidComponentMagic;
        if (!std.mem.eql(u8, bytes[4..8], &COMPONENT_VERSION)) return error.UnsupportedComponentVersion;
        return .{
            .magic = bytes[0..4].*,
            .version = bytes[4..8].*,
        };
    }
};

// WIT Primitive Types

pub const PrimitiveValType = enum(u8) {
    bool_ = 0x7F,
    s8 = 0x7E,
    u8 = 0x7D,
    s16 = 0x7C,
    u16 = 0x7B,
    s32 = 0x7A,
    u32 = 0x79,
    s64 = 0x78,
    u64 = 0x77,
    f32 = 0x76,
    f64 = 0x75,
    char = 0x74,
    string = 0x73,
};

// Composite Type Definitions

pub const RecordField = struct {
    name: []const u8,
    type_idx: u32,
};

pub const VariantCase = struct {
    name: []const u8,
    payload_type: ?u32, // null = unit variant
};

pub const TupleType = struct {
    field_types: []u32,
};

pub const ListType = struct {
    element_type: u32,
};

pub const OptionType = struct {
    inner_type: u32,
};

pub const ResultType = struct {
    ok_type: ?u32,
    err_type: ?u32,
};

pub const FlagsType = struct {
    flag_names: [][]const u8,
};

pub const EnumType = struct {
    cases: [][]const u8,
};

// Composite Type Definition (tagged union)

pub const TypeDef = union(enum) {
    primitive: PrimitiveValType,
    record: []RecordField,
    variant: []VariantCase,
    tuple: TupleType,
    list: ListType,
    option: OptionType,
    result: ResultType,
    flags: FlagsType,
    enum_: EnumType,
    own: u32, // owned resource handle
    borrow: u32, // borrowed resource handle
    func: FuncType,

    pub fn isReference(self: TypeDef) bool {
        return switch (self) {
            .own, .borrow => true,
            else => false,
        };
    }

    pub fn deinit(self: TypeDef, allocator: std.mem.Allocator) void {
        switch (self) {
            .primitive, .list, .option, .result, .own, .borrow => {},
            .record => |fields| {
                for (fields) |f| allocator.free(f.name);
                allocator.free(fields);
            },
            .variant => |cases| {
                for (cases) |c| allocator.free(c.name);
                allocator.free(cases);
            },
            .tuple => |t| allocator.free(t.field_types),
            .flags => |fl| {
                for (fl.flag_names) |n| allocator.free(n);
                allocator.free(fl.flag_names);
            },
            .enum_ => |en| {
                for (en.cases) |c| allocator.free(c);
                allocator.free(en.cases);
            },
            .func => |f| f.deinit(allocator),
        }
    }
};

// Component Model Function Type

pub const ParamDef = struct {
    name: []const u8,
    type_idx: u32,
};

pub const ResultDef = struct {
    name: ?[]const u8,
    type_idx: u32,
};

pub const FuncType = struct {
    params: []ParamDef,
    results: []ResultDef,

    pub fn isAsync(self: *const FuncType) bool {
        for (self.results) |res| {
            if (res.name) |n| {
                if (std.mem.startsWith(u8, n, "async") or std.mem.startsWith(u8, n, "future") or std.mem.startsWith(u8, n, "stream")) {
                    return true;
                }
            }
        }
        return false;
    }

    pub fn deinit(self: FuncType, allocator: std.mem.Allocator) void {
        for (self.params) |p| allocator.free(p.name);
        allocator.free(self.params);
        for (self.results) |r| {
            if (r.name) |n| allocator.free(n);
        }
        allocator.free(self.results);
    }
};

// WIT Interface Definition

pub const InterfaceFunc = struct {
    name: []const u8,
    func_type: FuncType,

    pub fn deinit(self: InterfaceFunc, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        self.func_type.deinit(allocator);
    }
};

pub const InterfaceResource = struct {
    name: []const u8,
    constructor: ?FuncType,
    methods: []InterfaceFunc,
    static_methods: []InterfaceFunc,
    destructor: ?*const fn () void,

    pub fn deinit(self: InterfaceResource, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        if (self.constructor) |ctor| ctor.deinit(allocator);
        for (self.methods) |m| m.deinit(allocator);
        allocator.free(self.methods);
        for (self.static_methods) |sm| sm.deinit(allocator);
        allocator.free(self.static_methods);
    }
};

pub const Interface = struct {
    id: ?[]const u8, // e.g. "wasi:filesystem/types@0.2.0"
    types: []TypeDef,
    functions: []InterfaceFunc,
    resources: []InterfaceResource,

    pub fn deinit(self: Interface, allocator: std.mem.Allocator) void {
        if (self.id) |id_str| allocator.free(id_str);
        for (self.types) |t| t.deinit(allocator);
        allocator.free(self.types);
        for (self.functions) |f| f.deinit(allocator);
        allocator.free(self.functions);
        for (self.resources) |r| r.deinit(allocator);
        allocator.free(self.resources);
    }
};

// WIT World Definition

pub const WorldImport = struct {
    name: []const u8,
    iface: *const Interface,
};

pub const WorldExport = struct {
    name: []const u8,
    iface: *const Interface,
};

pub const World = struct {
    name: []const u8,
    imports: []WorldImport,
    exports: []WorldExport,
    docs: ?[]const u8 = null,

    pub fn deinit(self: World, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        for (self.imports) |imp| allocator.free(imp.name);
        allocator.free(self.imports);
        for (self.exports) |exp| allocator.free(exp.name);
        allocator.free(self.exports);
        if (self.docs) |d| allocator.free(d);
    }
};

// Component Model (Container)

pub const ComponentSection = enum(u8) {
    custom = 0,
    type_section = 1,
    import = 2,
    func = 3,
    table = 4,
    mem = 5,
    global = 6,
    export_ = 7,
    start = 8,
    element = 9,
    data_count = 10,
    code = 11,
    data = 12,
    component = 13, // Component section (WIT)
    instance = 14,
    alias = 15,
};

pub const ResourceTable = @import("resource_table.zig").ResourceTable;

/// Metadata for a decoded Wasm 3.0 component.
/// Takes ownership of all `TypeDef`, `Interface`, and `World` slices added to it.
pub const ComponentModel = struct {
    allocator: std.mem.Allocator,
    types: std.ArrayList(TypeDef),
    interfaces: std.ArrayList(Interface),
    worlds: std.ArrayList(World),
    canonical_functions: std.ArrayList(CanonicalFunction),
    resource_table: ResourceTable,
    core_modules: std.ArrayListUnmanaged(*const module_pkg.Module) = .empty,

    pub fn init(allocator: std.mem.Allocator) ComponentModel {
        return .{
            .allocator = allocator,
            .types = .empty,
            .interfaces = .empty,
            .worlds = .empty,
            .canonical_functions = .empty,
            .resource_table = ResourceTable.init(allocator),
            .core_modules = .empty,
        };
    }

    pub fn deinit(self: *ComponentModel) void {
        self.resource_table.deinit();
        for (self.types.items) |t| t.deinit(self.allocator);
        self.types.deinit(self.allocator);
        for (self.interfaces.items) |iface| iface.deinit(self.allocator);
        self.interfaces.deinit(self.allocator);
        for (self.worlds.items) |w| w.deinit(self.allocator);
        self.worlds.deinit(self.allocator);
        self.canonical_functions.deinit(self.allocator);
        self.core_modules.deinit(self.allocator);
    }

    pub fn attachCoreModule(self: *ComponentModel, mod: *const module_pkg.Module) !void {
        try self.core_modules.append(self.allocator, mod);
    }

    /// Runs inter-module LLVM LTO across all core WebAssembly modules attached to this component.
    pub fn optimizeNestedModulesLto(self: *const ComponentModel, engine: anytype) !void {
        try engine.optimizeComponentLto(self.core_modules.items);
    }

    /// Compiles and links all attached core modules via LLVM LTO, emitting an object or shared library.
    pub fn compileComponentLto(
        self: *const ComponentModel,
        engine: anytype,
        output_path: ?[]const u8,
        secret_key: ?[64]u8,
        emit_shared: bool,
    ) !void {
        try engine.optimizeComponentLtoToFile(self.core_modules.items, output_path, secret_key, emit_shared);
    }

    pub fn addType(self: *ComponentModel, def: TypeDef) !u32 {
        const idx: u32 = @intCast(self.types.items.len);
        try self.types.append(self.allocator, def);
        return idx;
    }

    pub fn getType(self: *const ComponentModel, idx: u32) ?TypeDef {
        if (idx >= self.types.items.len) return null;
        return self.types.items[idx];
    }
};

// Canonical Functions (canon lift / lower)

pub const CanonOp = enum {
    lift, // guest linear → canonical ABI
    lower, // canonical ABI → guest linear
    resource_new,
    resource_drop,
    resource_rep,
};

pub const CanonicalFunction = struct {
    op: CanonOp,
    core_func_idx: u32,
    opts: CanonOptions,
};

pub const CanonOptions = struct {
    memory_idx: ?u32 = null,
    realloc_func: ?u32 = null,
    post_return_func: ?u32 = null,
    string_encoding: StringEncoding = .utf8,
};

pub const StringEncoding = enum {
    utf8,
    utf16,
    latin1_utf16,
};

// Display Vectors for O(1) Subtyping

/// Display vector for O(1) subtype verification.
/// each type stores the list of all its supertypes ordered by depth.
pub const DisplayVector = struct {
    ancestors: []u32, // supertype indices ordered by depth
    depth: u32,

    pub fn isSubtypeOf(self: *const DisplayVector, other: *const DisplayVector) bool {
        if (self.depth < other.depth) return false;
        if (other.depth >= self.ancestors.len or other.depth >= other.ancestors.len) return false;
        return self.ancestors[other.depth] == other.ancestors[other.depth];
    }
};

pub const GcTypeHierarchy = struct {
    allocator: std.mem.Allocator,
    display_vectors: std.ArrayListUnmanaged(DisplayVector) = .empty,

    pub fn init(allocator: std.mem.Allocator) GcTypeHierarchy {
        return .{
            .allocator = allocator,
            .display_vectors = .empty,
        };
    }

    pub fn deinit(self: *GcTypeHierarchy) void {
        for (self.display_vectors.items) |*dv| {
            self.allocator.free(dv.ancestors);
        }
        self.display_vectors.deinit(self.allocator);
    }

    /// Registers a type with its ancestors in the hierarchy.
    pub fn registerType(self: *GcTypeHierarchy, parent_idx: ?u32) !u32 {
        const idx: u32 = @intCast(self.display_vectors.items.len);

        var ancestors: []u32 = undefined;
        var depth: u32 = 0;

        if (parent_idx) |parent| {
            if (parent >= self.display_vectors.items.len) return error.InvalidParentType;
            const parent_dv = self.display_vectors.items[parent];
            depth = parent_dv.depth + 1;
            ancestors = try self.allocator.alloc(u32, depth + 1);
            @memcpy(ancestors[0..parent_dv.ancestors.len], parent_dv.ancestors);
            ancestors[depth] = idx;
        } else {
            ancestors = try self.allocator.alloc(u32, 1);
            ancestors[0] = idx;
            depth = 0;
        }
        errdefer self.allocator.free(ancestors);

        try self.display_vectors.append(self.allocator, .{
            .ancestors = ancestors,
            .depth = depth,
        });

        return idx;
    }

    /// Checks if type `sub` is a subtype of `super` in O(1).
    pub fn isSubtype(self: *const GcTypeHierarchy, sub: u32, super: u32) bool {
        if (sub >= self.display_vectors.items.len) return false;
        if (super >= self.display_vectors.items.len) return false;

        const sub_dv = &self.display_vectors.items[sub];
        const super_dv = &self.display_vectors.items[super];

        if (sub == super) return true;
        return sub_dv.isSubtypeOf(super_dv);
    }
};

test "ComponentModel lifecycle and cleanup" {
    const allocator = std.testing.allocator;
    var model = ComponentModel.init(allocator);
    defer model.deinit();

    const idx0 = try model.addType(.{ .primitive = .s32 });
    const fields = try allocator.alloc(RecordField, 1);
    fields[0] = .{ .name = try allocator.dupe(u8, "x"), .type_idx = idx0 };
    const idx1 = try model.addType(.{ .record = fields });

    try std.testing.expectEqual(@as(u32, 0), idx0);
    try std.testing.expectEqual(@as(u32, 1), idx1);
    try std.testing.expect(model.getType(0).?.primitive == .s32);
    try std.testing.expect(model.getType(99) == null);
}

test "GcTypeHierarchy display vectors" {
    const alloc = std.testing.allocator;
    var hier = GcTypeHierarchy.init(alloc);
    defer hier.deinit();

    // Root type (no parent)
    const root = try hier.registerType(null);
    // Child of root
    const child = try hier.registerType(root);
    // Grandchild of child
    const grandchild = try hier.registerType(child);

    // Self is subtype of self
    try std.testing.expect(hier.isSubtype(root, root));
    try std.testing.expect(hier.isSubtype(child, child));

    // child is subtype of root
    try std.testing.expect(hier.isSubtype(child, root));
    // grandchild is subtype of root and child
    try std.testing.expect(hier.isSubtype(grandchild, root));
    try std.testing.expect(hier.isSubtype(grandchild, child));

    // root is NOT subtype of child
    try std.testing.expect(!hier.isSubtype(root, child));
}

/// Dynamic Component Model Linker for resolving component dependency graphs in pure Zig.
pub const ComponentLinker = struct {
    allocator: std.mem.Allocator,
    instances: std.StringHashMap(*ComponentModel),

    pub fn init(allocator: std.mem.Allocator) ComponentLinker {
        return .{
            .allocator = allocator,
            .instances = std.StringHashMap(*ComponentModel).init(allocator),
        };
    }

    pub fn deinit(self: *ComponentLinker) void {
        self.instances.deinit();
    }

    pub fn registerInstance(self: *ComponentLinker, name: []const u8, model: *ComponentModel) !void {
        try self.instances.put(name, model);
    }

    pub fn resolveGraphDependencies(self: *const ComponentLinker, target: *const ComponentModel) bool {
        for (target.worlds.items) |world| {
            for (world.imports) |imp| {
                if (!self.instances.contains(imp.name)) {
                    return false;
                }
            }
        }
        return true;
    }

    /// Collects core WebAssembly modules across all linked component instances and runs inter-module LTO.
    pub fn compileLinkedGraphLto(
        self: *const ComponentLinker,
        engine: anytype,
        output_path: ?[]const u8,
        secret_key: ?[64]u8,
        emit_shared: bool,
    ) !void {
        var collected: std.ArrayListUnmanaged(*const module_pkg.Module) = .empty;
        defer collected.deinit(self.allocator);

        var it = self.instances.valueIterator();
        while (it.next()) |model_ptr| {
            for (model_ptr.*.core_modules.items) |mod| {
                try collected.append(self.allocator, mod);
            }
        }
        try engine.optimizeComponentLtoToFile(collected.items, output_path, secret_key, emit_shared);
    }
};
