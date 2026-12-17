const std = @import("std");
const module = @import("module.zig");
const types = @import("types.zig");
const errors = @import("errors.zig");

/// Sorts of core definitions an alias or export can reference.
pub const CoreSort = enum {
    func,
    table,
    memory,
    global,
    tag,
    type,
    module,
    instance,
};

/// Sorts of component-level definitions an alias or export can reference.
pub const Sort = enum {
    core,
    func,
    value,
    type,
    component,
    instance,
};

/// Where an alias takes its definition from (Binary.md `alias`).
pub const AliasTarget = union(enum) {
    export_of_instance: struct { instance: u32, name: []const u8 },
    export_of_core_instance: struct { instance: u32, name: []const u8 },
    outer: struct { count: u32, index: u32 },

    pub fn deinit(self: AliasTarget, allocator: std.mem.Allocator) void {
        switch (self) {
            .export_of_instance => |t| allocator.free(t.name),
            .export_of_core_instance => |t| allocator.free(t.name),
            .outer => {},
        }
    }
};

pub const ComponentAlias = struct {
    sort: Sort,
    core_sort: CoreSort = .func,
    target: AliasTarget,
};

pub const ComponentExport = struct {
    name: []const u8,
    sort: Sort,
    core_sort: CoreSort = .func,
    index: u32,
};

/// A value type in a function signature: either a type written inline
/// (a primitive) or a reference into the component type index space.
pub const ComponentTypeRef = union(enum) {
    direct: ComponentType,
    index: u32,

    pub fn deinit(self: *ComponentTypeRef, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .direct => |*t| t.deinitType(allocator),
            .index => {},
        }
    }
};

/// A component function type from the type section. Parameter labels are
/// part of the binary encoding but are not stored; the runtime does not
/// need them. Per the spec, a function type has at most one result.
/// `is_async` records the async function type form (tag 0x43); the plain
/// form (tag 0x40) leaves it false.
pub const ComponentFuncType = struct {
    params: []ComponentTypeRef = &.{},
    results: []ComponentTypeRef = &.{},
    is_async: bool = false,

    pub fn deinit(self: ComponentFuncType, allocator: std.mem.Allocator) void {
        for (self.params) |*p| p.deinit(allocator);
        allocator.free(self.params);
        for (self.results) |*r| r.deinit(allocator);
        allocator.free(self.results);
    }
};

/// One entry of the component type index space.
pub const TypeDef = union(enum) {
    func: ComponentFuncType,
    value: ComponentType,

    pub fn deinit(self: TypeDef, allocator: std.mem.Allocator) void {
        switch (self) {
            .func => |ft| ft.deinit(allocator),
            .value => |t| t.deinitType(allocator),
        }
    }
};

/// A `canon lift` definition: wraps a core function as a component
/// function with the declared type `type_idx`. `is_async` records the
/// `async` canonical option; lifts without options leave it false.
pub const CanonLift = struct {
    core_func_idx: u32,
    type_idx: u32,
    is_async: bool = false,
};

/// One entry of the component function index space.
pub const ComponentFuncDef = union(enum) {
    lift: CanonLift,
    alias: u32,
};

pub const ComponentInstanceArg = struct {
    name: []const u8,
    kind: u8,
    index: u32,
};

pub const ComponentInstance = struct {
    module_idx: u32,
    args: []ComponentInstanceArg,
};

fn alignForward(val: usize, alignment: usize) usize {
    const a = if (alignment == 0) 1 else alignment;
    const rem = val % a;
    return if (rem == 0) val else val +| (a - rem);
}

fn alignForwardChecked(val: usize, alignment: usize) !usize {
    const a = if (alignment == 0) 1 else alignment;
    const rem = val % a;
    if (rem == 0) return val;
    return std.math.add(usize, val, a - rem) catch return error.LayoutOverflow;
}

pub const PrimitiveType = enum {
    bool,
    s8,
    u8,
    s16,
    u16,
    s32,
    u32,
    s64,
    u64,
    float32,
    float64,
    char,
    string,
};

pub const RecordField = struct {
    name: []const u8,
    type: ComponentType,
};

pub const VariantCase = struct {
    name: []const u8,
    type: ?ComponentType,
};

pub const ComponentType = union(enum) {
    primitive: PrimitiveType,
    record: struct {
        fields: []const RecordField,
    },
    variant: struct {
        cases: []const VariantCase,
    },
    list: struct {
        element: *const ComponentType,
    },
    tuple: struct {
        fields: []const ComponentType,
    },
    flags: struct {
        names: []const []const u8,
    },
    @"enum": struct {
        names: []const []const u8,
    },
    option: struct {
        inner: *const ComponentType,
    },
    result: struct {
        ok: ?*const ComponentType,
        err: ?*const ComponentType,
    },
    own: u32,
    borrow: u32,

    pub const Layout = struct { size: usize, alignment: usize };

    pub fn getLayoutChecked(self: ComponentType) error{LayoutOverflow}!Layout {
        return switch (self) {
            .primitive => |p| switch (p) {
                .bool, .s8, .u8 => .{ .size = 1, .alignment = 1 },
                .s16, .u16 => .{ .size = 2, .alignment = 2 },
                .s32, .u32, .float32, .char => .{ .size = 4, .alignment = 4 },
                .s64, .u64, .float64 => .{ .size = 8, .alignment = 8 },
                .string => .{ .size = 8, .alignment = 4 },
            },
            .list => .{ .size = 8, .alignment = 4 },
            .own, .borrow => .{ .size = 4, .alignment = 4 },
            .record => |r| {
                var offset: usize = 0;
                var max_align: usize = 1;
                for (r.fields) |field| {
                    const fl = try field.type.getLayoutChecked();
                    if (fl.alignment > max_align) max_align = fl.alignment;
                    offset = try alignForwardChecked(offset, fl.alignment);
                    offset = std.math.add(usize, offset, fl.size) catch return error.LayoutOverflow;
                }
                const size = try alignForwardChecked(offset, max_align);
                return .{ .size = size, .alignment = max_align };
            },
            .tuple => |t| {
                var offset: usize = 0;
                var max_align: usize = 1;
                for (t.fields) |field_type| {
                    const fl = try field_type.getLayoutChecked();
                    if (fl.alignment > max_align) max_align = fl.alignment;
                    offset = try alignForwardChecked(offset, fl.alignment);
                    offset = std.math.add(usize, offset, fl.size) catch return error.LayoutOverflow;
                }
                const size = try alignForwardChecked(offset, max_align);
                return .{ .size = size, .alignment = max_align };
            },
            .variant => |v| {
                const disc_size: usize = if (v.cases.len <= 256) 1 else if (v.cases.len <= 65536) 2 else 4;
                const disc_align = disc_size;
                var max_align = disc_align;
                var max_payload_size: usize = 0;

                for (v.cases) |c| {
                    if (c.type) |ct| {
                        const cl = try ct.getLayoutChecked();
                        if (cl.alignment > max_align) max_align = cl.alignment;
                        if (cl.size > max_payload_size) max_payload_size = cl.size;
                    }
                }
                var offset = disc_size;
                offset = try alignForwardChecked(offset, max_align);
                offset = std.math.add(usize, offset, max_payload_size) catch return error.LayoutOverflow;
                const size = try alignForwardChecked(offset, max_align);
                return .{ .size = size, .alignment = max_align };
            },
            .flags => |f| {
                const count = f.names.len;
                const words = (count / 32) + @intFromBool(count % 32 != 0);
                const size: usize = if (count == 0) 0 else if (count <= 8) 1 else if (count <= 16) 2 else std.math.mul(usize, 4, words) catch return error.LayoutOverflow;
                const align_val: usize = if (size == 0) 1 else if (size < 4) size else 4;
                return .{ .size = size, .alignment = align_val };
            },
            .@"enum" => |e| {
                const size: usize = if (e.names.len <= 256) 1 else if (e.names.len <= 65536) 2 else 4;
                return .{ .size = size, .alignment = size };
            },
            .option => |o| {
                const ol = try o.inner.getLayoutChecked();
                const disc_size: usize = 1;
                const max_align = @max(disc_size, ol.alignment);
                var offset = disc_size;
                offset = try alignForwardChecked(offset, max_align);
                offset = std.math.add(usize, offset, ol.size) catch return error.LayoutOverflow;
                const size = try alignForwardChecked(offset, max_align);
                return .{ .size = size, .alignment = max_align };
            },
            .result => |r| {
                const disc_size: usize = 1;
                var max_align = disc_size;
                var max_payload_size: usize = 0;
                if (r.ok) |ok_t| {
                    const l = try ok_t.getLayoutChecked();
                    max_align = @max(max_align, l.alignment);
                    max_payload_size = @max(max_payload_size, l.size);
                }
                if (r.err) |err_t| {
                    const l = try err_t.getLayoutChecked();
                    max_align = @max(max_align, l.alignment);
                    max_payload_size = @max(max_payload_size, l.size);
                }
                var offset = disc_size;
                offset = try alignForwardChecked(offset, max_align);
                offset = std.math.add(usize, offset, max_payload_size) catch return error.LayoutOverflow;
                const size = try alignForwardChecked(offset, max_align);
                return .{ .size = size, .alignment = max_align };
            },
        };
    }

    pub fn getLayout(self: ComponentType) Layout {
        return self.getLayoutChecked() catch .{ .size = std.math.maxInt(usize), .alignment = 1 };
    }

    pub fn deinitType(self: ComponentType, allocator: std.mem.Allocator) void {
        switch (self) {
            .primitive, .own, .borrow => {},
            .list => |l| {
                l.element.deinitType(allocator);
                allocator.destroy(l.element);
            },
            .record => |r| {
                for (r.fields) |field| {
                    allocator.free(field.name);
                    field.type.deinitType(allocator);
                }
                allocator.free(r.fields);
            },
            .tuple => |t| {
                for (t.fields) |field_type| {
                    field_type.deinitType(allocator);
                }
                allocator.free(t.fields);
            },
            .variant => |v| {
                for (v.cases) |c| {
                    allocator.free(c.name);
                    if (c.type) |ct| {
                        ct.deinitType(allocator);
                    }
                }
                allocator.free(v.cases);
            },
            .flags => |f| {
                for (f.names) |name| {
                    allocator.free(name);
                }
                allocator.free(f.names);
            },
            .@"enum" => |e| {
                for (e.names) |name| {
                    allocator.free(name);
                }
                allocator.free(e.names);
            },
            .option => |o| {
                o.inner.deinitType(allocator);
                allocator.destroy(o.inner);
            },
            .result => |r| {
                if (r.ok) |ok_ptr| {
                    ok_ptr.deinitType(allocator);
                    allocator.destroy(ok_ptr);
                }
                if (r.err) |err_ptr| {
                    err_ptr.deinitType(allocator);
                    allocator.destroy(err_ptr);
                }
            },
        }
    }
};

pub const Component = struct {
    allocator: std.mem.Allocator,
    modules: std.ArrayList(*module.Module),
    aliases: std.ArrayList(ComponentAlias),
    exports: std.ArrayList(ComponentExport),
    instances: std.ArrayList(ComponentInstance),
    type_defs: std.ArrayList(TypeDef),
    funcs: std.ArrayList(ComponentFuncDef),
    core_funcs: std.ArrayList(u32),

    pub fn init(allocator: std.mem.Allocator) Component {
        return .{
            .allocator = allocator,
            .modules = std.ArrayList(*module.Module).empty,
            .aliases = std.ArrayList(ComponentAlias).empty,
            .exports = std.ArrayList(ComponentExport).empty,
            .instances = std.ArrayList(ComponentInstance).empty,
            .type_defs = std.ArrayList(TypeDef).empty,
            .funcs = std.ArrayList(ComponentFuncDef).empty,
            .core_funcs = std.ArrayList(u32).empty,
        };
    }

    pub fn deinit(self: *Component) void {
        for (self.modules.items) |mod| {
            mod.deinit();
            self.allocator.destroy(mod);
        }
        self.modules.deinit(self.allocator);

        for (self.aliases.items) |alias| {
            alias.target.deinit(self.allocator);
        }
        self.aliases.deinit(self.allocator);

        for (self.exports.items) |exp| {
            self.allocator.free(exp.name);
        }
        self.exports.deinit(self.allocator);

        for (self.instances.items) |inst| {
            for (inst.args) |arg| {
                self.allocator.free(arg.name);
            }
            self.allocator.free(inst.args);
        }
        self.instances.deinit(self.allocator);

        for (self.type_defs.items) |td| {
            td.deinit(self.allocator);
        }
        self.type_defs.deinit(self.allocator);

        self.funcs.deinit(self.allocator);
        self.core_funcs.deinit(self.allocator);
    }
};

pub const decoder = @import("component/decoder.zig");
pub const ComponentDecoder = decoder.ComponentDecoder;
pub const bridge = @import("component/bridge.zig");
pub const AsyncCanonicalAbiManager = @import("component/async_abi.zig").AsyncCanonicalAbiManager;
pub const resource_table = @import("component/resource_table.zig");
pub const async_stream = @import("component/async_stream.zig");
pub const type_verifier = @import("component/type_verifier.zig");
pub const TypeVerifier = @import("component/type_verifier.zig").TypeVerifier;
pub const canonical = @import("component/canonical.zig");
pub const canonical_jit = @import("component/canonical_abi_jit.zig");
pub const CanonicalAbiJit = @import("component/canonical_abi_jit.zig").CanonicalAbiJit;
pub const WitParser = @import("component/wit_parser.zig").WitParser;
pub const ComponentRegistry = @import("component/registry.zig").ComponentRegistry;
