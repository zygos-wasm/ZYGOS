//! component/bridge.zig — Hosting bridge from a decoded component to
//! typed exports on a ComponentInstance.
//!
//! For every exported component function, the bridge resolves the chain
//! export -> canon lift -> core function alias -> core instance export,
//! checks the declared lift type against the core function's real type,
//! and registers the typed export so `invokeTyped` can call it.
//!
//! The type check is mandatory (auditor decision on item 369): the
//! declared signature and the core signature are both normalized to
//! their canonical flat representatives (every integer scalar that
//! flattens to `i32` becomes `s32`, every one that flattens to `i64`
//! becomes `s64`), and `TypeVerifier.isFuncSubtype` must accept the
//! declared signature against the core signature. Without the check,
//! registration does not happen (error.LiftTypeMismatch).
//!
//! v1 subset: exactly one core module, instantiated once with no
//! arguments; exported functions must be canon lifts with flat scalar
//! signatures (no strings, no compound types, no handles). A lift
//! whose declared function type is async, or that carries the async
//! canon option, registers as an async export and is invoked through
//! the instance's async manager; the type check below applies to it
//! unchanged.

const std = @import("std");
const component = @import("../component.zig");
const module = @import("../module.zig");
const types = @import("../types.zig");
const ComponentInstance = @import("instance.zig").ComponentInstance;
const TypeVerifier = @import("type_verifier.zig").TypeVerifier;

const Component = component.Component;
const ComponentType = component.ComponentType;

/// Registers every exported function of `comp` on `comp_inst`.
/// `comp_inst` must have been created with `initFromComponent` on the
/// same component, so core instance positions match module indices.
pub fn registerComponentExports(comp_inst: *ComponentInstance, comp: *const Component) !void {
    if (comp.modules.items.len != 1) return error.UnsupportedComponentShape;
    if (comp.instances.items.len != 1) return error.UnsupportedComponentShape;
    const core_instance = comp.instances.items[0];
    if (core_instance.module_idx != 0) return error.UnsupportedComponentShape;
    if (core_instance.args.len != 0) return error.ComponentLinkingUnsupported;

    for (comp.exports.items) |exp| {
        if (exp.sort != .func) return error.UnsupportedComponentExport;
        try registerFuncExport(comp_inst, comp, exp);
    }
}

fn registerFuncExport(
    comp_inst: *ComponentInstance,
    comp: *const Component,
    exp: component.ComponentExport,
) !void {
    const allocator = comp_inst.allocator;

    if (exp.index >= comp.funcs.items.len) return error.InvalidComponentExport;
    const lift = switch (comp.funcs.items[exp.index]) {
        .lift => |l| l,
        .alias => return error.UnsupportedComponentExport,
    };

    // Declared type of the lift.
    if (lift.type_idx >= comp.type_defs.items.len) return error.LiftTypeMismatch;
    const declared = switch (comp.type_defs.items[lift.type_idx]) {
        .func => |ft| ft,
        .value => return error.LiftTypeMismatch,
    };
    const params = try resolveTypeRefs(allocator, comp, declared.params);
    defer allocator.free(params);
    const results = try resolveTypeRefs(allocator, comp, declared.results);
    defer allocator.free(results);

    // v1 subset gate: flat scalars only (string and compound types are
    // mediated by linear memory, which the flat path does not provide).
    for (params) |t| {
        if (!isFlatScalar(t)) return error.UnsupportedComponentType;
    }
    for (results) |t| {
        if (!isFlatScalar(t)) return error.UnsupportedComponentType;
    }

    // Resolve the lifted core function through the alias table.
    if (lift.core_func_idx >= comp.core_funcs.items.len) return error.InvalidCoreFunctionReference;
    const alias = comp.aliases.items[comp.core_funcs.items[lift.core_func_idx]];
    if (alias.sort != .core or alias.core_sort != .func) return error.UnsupportedComponentExport;
    const target = switch (alias.target) {
        .export_of_core_instance => |t| t,
        else => return error.UnsupportedComponentExport,
    };
    if (target.instance >= comp.instances.items.len) return error.InvalidCoreFunctionReference;
    const module_idx = comp.instances.items[target.instance].module_idx;
    const core_mod = comp.modules.items[module_idx];
    const core_sig = coreFuncType(core_mod, target.name) orelse return error.CoreExportNotFound;

    // Mandatory type check: declared lift type vs the core function's
    // real type, compared on canonical flat representatives.
    const declared_norm = try normalizeSignature(allocator, params, results);
    defer allocator.free(declared_norm.params);
    defer allocator.free(declared_norm.results);
    const core_norm = try coreSignature(allocator, core_sig);
    defer allocator.free(core_norm.params);
    defer allocator.free(core_norm.results);
    if (!TypeVerifier.isFuncSubtype(declared_norm, core_norm)) {
        return error.LiftTypeMismatch;
    }

    // initFromComponent appends core instances in module order, so the
    // runtime core instance position is the module index. An async
    // lift registers as an async export under the same check;
    // anything else registers as a synchronous export.
    if (declared.is_async or lift.is_async) {
        try comp_inst.registerAsyncTypedExport(exp.name, module_idx, target.name, params, results);
    } else {
        try comp_inst.registerTypedExport(exp.name, module_idx, target.name, params, results);
    }
}

/// Resolves signature type references into concrete component types.
/// References must point at defined value types.
fn resolveTypeRefs(
    allocator: std.mem.Allocator,
    comp: *const Component,
    refs: []const component.ComponentTypeRef,
) ![]ComponentType {
    const out = try allocator.alloc(ComponentType, refs.len);
    errdefer allocator.free(out);
    for (refs, 0..) |ref, i| {
        out[i] = switch (ref) {
            .direct => |t| t,
            .index => |idx| blk: {
                if (idx >= comp.type_defs.items.len) return error.LiftTypeMismatch;
                break :blk switch (comp.type_defs.items[idx]) {
                    .value => |t| t,
                    .func => return error.LiftTypeMismatch,
                };
            },
        };
    }
    return out;
}

fn isFlatScalar(t: ComponentType) bool {
    return switch (t) {
        .primitive => |p| p != .string,
        else => false,
    };
}

/// The canonical flat representative of a scalar primitive: the signed
/// type of its flattened core width.
fn flatRepresentative(p: component.PrimitiveType) component.PrimitiveType {
    return switch (p) {
        .bool, .s8, .u8, .s16, .u16, .s32, .u32, .char => .s32,
        .s64, .u64 => .s64,
        .float32 => .float32,
        .float64 => .float64,
        .string => .string, // unreachable: gated by isFlatScalar
    };
}

fn normalizeSignature(
    allocator: std.mem.Allocator,
    params: []const ComponentType,
    results: []const ComponentType,
) !TypeVerifier.FuncSignature {
    const np = try allocator.alloc(ComponentType, params.len);
    errdefer allocator.free(np);
    for (params, 0..) |t, i| {
        np[i] = .{ .primitive = flatRepresentative(t.primitive) };
    }
    const nr = try allocator.alloc(ComponentType, results.len);
    errdefer allocator.free(nr);
    for (results, 0..) |t, i| {
        nr[i] = .{ .primitive = flatRepresentative(t.primitive) };
    }
    return .{ .params = np, .results = nr };
}

/// Expresses a core function type as a component signature over the
/// canonical flat representatives.
fn coreSignature(allocator: std.mem.Allocator, sig: types.FuncType) !TypeVerifier.FuncSignature {
    const np = try allocator.alloc(ComponentType, sig.params.len);
    errdefer allocator.free(np);
    for (sig.params, 0..) |vt, i| {
        np[i] = .{ .primitive = try coreValRepresentative(vt) };
    }
    const nr = try allocator.alloc(ComponentType, sig.results.len);
    errdefer allocator.free(nr);
    for (sig.results, 0..) |vt, i| {
        nr[i] = .{ .primitive = try coreValRepresentative(vt) };
    }
    return .{ .params = np, .results = nr };
}

fn coreValRepresentative(vt: types.ValType) !component.PrimitiveType {
    return switch (vt) {
        .i32 => .s32,
        .i64 => .s64,
        .f32 => .float32,
        .f64 => .float64,
        else => error.UnsupportedComponentType,
    };
}

/// Finds the core function type of the function exported as `name` in a
/// core module, accounting for imported functions in the index space.
fn coreFuncType(mod: *const module.Module, name: []const u8) ?types.FuncType {
    var func_idx: u32 = 0;
    for (mod.exports) |exp| {
        if (std.mem.eql(u8, exp.name, name)) {
            func_idx = switch (exp.desc) {
                .func => |idx| idx,
                else => return null,
            };
            break;
        }
    } else {
        return null;
    }

    var imported_funcs: u32 = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .func) imported_funcs += 1;
    }

    const type_idx = if (func_idx < imported_funcs) blk: {
        var seen: u32 = 0;
        for (mod.imports) |imp| {
            if (imp.desc == .func) {
                if (seen == func_idx) break :blk imp.desc.func;
                seen += 1;
            }
        }
        return null;
    } else blk: {
        const local = func_idx - imported_funcs;
        if (local >= mod.functions.len) return null;
        break :blk mod.functions[local];
    };

    if (type_idx >= mod.types.len) return null;
    return switch (mod.types[type_idx].def) {
        .func => |ft| ft,
        else => null,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const vm = @import("../vm.zig");
const core_decoder = @import("../decoder.zig");

// Core module exporting "add" (i32, i32) -> i32; same bytes as the CLI
// hosting fixture's core module.
const core_add_module = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
    0x7F, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01,
    0x03, 0x61, 0x64, 0x64, 0x00, 0x00, 0x0A, 0x09,
    0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6A,
    0x0B,
};

const TestHost = struct {
    comp: Component,
    store: vm.Store,
    linker: vm.Linker,
    inst: ComponentInstance,

    fn deinit(self: *TestHost) void {
        self.inst.deinit();
        self.linker.deinit();
        self.store.deinit();
        self.comp.deinit();
    }
};

/// Builds a one-module component whose single export "add" lifts the
/// core "add" function with the given declared parameter/result types.
///
/// The host is built in place, in the caller's TestHost: initFromComponent
/// captures the Store's address (and so does every core instance created
/// inside it), so the Store must already sit at its final address before
/// instantiation. Returning the host by value would leave the instance
/// pointing at this frame's own Store local, dead on return.
fn buildHostInto(
    host: *TestHost,
    allocator: std.mem.Allocator,
    declared_params: []const ComponentType,
    declared_results: []const ComponentType,
) !void {
    host.comp = Component.init(allocator);
    errdefer host.comp.deinit();

    var dec = core_decoder.Decoder.init(&core_add_module);
    const mod = try allocator.create(module.Module);
    errdefer allocator.destroy(mod);
    mod.* = try dec.decode(allocator);
    errdefer mod.deinit();
    try host.comp.modules.append(allocator, mod);

    const no_args = try allocator.alloc(component.ComponentInstanceArg, 0);
    try host.comp.instances.append(allocator, .{ .module_idx = 0, .args = no_args });

    const core_name = try allocator.dupe(u8, "add");
    try host.comp.aliases.append(allocator, .{
        .sort = .core,
        .core_sort = .func,
        .target = .{ .export_of_core_instance = .{ .instance = 0, .name = core_name } },
    });
    try host.comp.core_funcs.append(allocator, 0);
    try host.comp.funcs.append(allocator, .{ .lift = .{ .core_func_idx = 0, .type_idx = 0 } });

    const param_refs = try allocator.alloc(component.ComponentTypeRef, declared_params.len);
    for (declared_params, 0..) |t, i| param_refs[i] = .{ .direct = t };
    const result_refs = try allocator.alloc(component.ComponentTypeRef, declared_results.len);
    for (declared_results, 0..) |t, i| result_refs[i] = .{ .direct = t };
    try host.comp.type_defs.append(allocator, .{ .func = .{ .params = param_refs, .results = result_refs } });

    const exp_name = try allocator.dupe(u8, "add");
    try host.comp.exports.append(allocator, .{ .name = exp_name, .sort = .func, .index = 0 });

    host.store = vm.Store.init(allocator);
    errdefer host.store.deinit();
    host.linker = vm.Linker.init(allocator);
    errdefer host.linker.deinit();
    host.inst = try ComponentInstance.initFromComponent(allocator, &host.store, &host.comp, &host.linker);
}

test "bridge: matching s32 lift registers and invokes to 42" {
    const allocator = std.testing.allocator;
    const s32_t = ComponentType{ .primitive = .s32 };
    var host: TestHost = undefined;
    try buildHostInto(&host, allocator, &.{ s32_t, s32_t }, &.{s32_t});
    defer host.deinit();

    try registerComponentExports(&host.inst, &host.comp);
    const res = try host.inst.invokeTyped("add", &.{
        .{ .primitive = .{ .s32 = 40 } },
        .{ .primitive = .{ .s32 = 2 } },
    });
    defer {
        for (res) |v| v.deinit(allocator);
        allocator.free(res);
    }
    try std.testing.expectEqual(@as(usize, 1), res.len);
    try std.testing.expectEqual(@as(i32, 42), res[0].primitive.s32);
}

test "bridge: u32 lift over the same core function also registers" {
    const allocator = std.testing.allocator;
    const u32_t = ComponentType{ .primitive = .u32 };
    var host: TestHost = undefined;
    try buildHostInto(&host, allocator, &.{ u32_t, u32_t }, &.{u32_t});
    defer host.deinit();

    try registerComponentExports(&host.inst, &host.comp);
    const res = try host.inst.invokeTyped("add", &.{
        .{ .primitive = .{ .u32 = 40 } },
        .{ .primitive = .{ .u32 = 2 } },
    });
    defer {
        for (res) |v| v.deinit(allocator);
        allocator.free(res);
    }
    try std.testing.expectEqual(@as(u32, 42), res[0].primitive.u32);
}

test "bridge: arity mismatch between lift type and core type is rejected" {
    const allocator = std.testing.allocator;
    const s32_t = ComponentType{ .primitive = .s32 };
    var host: TestHost = undefined;
    try buildHostInto(&host, allocator, &.{s32_t}, &.{s32_t});
    defer host.deinit();

    try std.testing.expectError(error.LiftTypeMismatch, registerComponentExports(&host.inst, &host.comp));
}

test "bridge: string in a lift signature is rejected as outside the subset" {
    const allocator = std.testing.allocator;
    const str_t = ComponentType{ .primitive = .string };
    const s32_t = ComponentType{ .primitive = .s32 };
    var host: TestHost = undefined;
    try buildHostInto(&host, allocator, &.{str_t}, &.{s32_t});
    defer host.deinit();

    try std.testing.expectError(error.UnsupportedComponentType, registerComponentExports(&host.inst, &host.comp));
}
