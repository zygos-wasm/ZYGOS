const std = @import("std");
const component_pkg = @import("../component.zig");
const types = @import("../types.zig");
const vm = @import("../vm.zig");
const CanonicalAbi = @import("canonical.zig").CanonicalAbi;
const CanonicalAbiJit = @import("canonical_abi_jit.zig").CanonicalAbiJit;
const AsyncCanonicalAbiManager = @import("async_abi.zig").AsyncCanonicalAbiManager;
const ResourceTable = @import("resource_table.zig").ResourceTable;
const TypeVerifier = @import("type_verifier.zig").TypeVerifier;

fn heapCloneType(allocator: std.mem.Allocator, ct: component_pkg.ComponentType) !*component_pkg.ComponentType {
    const p = try allocator.create(component_pkg.ComponentType);
    errdefer allocator.destroy(p);
    p.* = try cloneComponentType(allocator, ct);
    return p;
}

fn cloneStrings(allocator: std.mem.Allocator, src: []const []const u8) ![]const []const u8 {
    const out = try allocator.alloc([]const u8, src.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |s| allocator.free(s);
        allocator.free(out);
    }
    for (src) |s| {
        out[n] = try allocator.dupe(u8, s);
        n += 1;
    }
    return out;
}

fn cloneComponentType(allocator: std.mem.Allocator, ct: component_pkg.ComponentType) error{OutOfMemory}!component_pkg.ComponentType {
    return switch (ct) {
        .primitive, .own, .borrow => ct,
        .list => |l| .{ .list = .{ .element = try heapCloneType(allocator, l.element.*) } },
        .option => |o| .{ .option = .{ .inner = try heapCloneType(allocator, o.inner.*) } },
        .result => |r| blk: {
            const ok_p = if (r.ok) |ok_t| try heapCloneType(allocator, ok_t.*) else null;
            errdefer if (ok_p) |p| {
                p.deinitType(allocator);
                allocator.destroy(p);
            };
            const err_p = if (r.err) |err_t| try heapCloneType(allocator, err_t.*) else null;
            break :blk .{ .result = .{ .ok = ok_p, .err = err_p } };
        },
        .record => |rec| blk: {
            const fields = try allocator.alloc(component_pkg.RecordField, rec.fields.len);
            var n: usize = 0;
            errdefer {
                for (fields[0..n]) |f| {
                    allocator.free(f.name);
                    f.type.deinitType(allocator);
                }
                allocator.free(fields);
            }
            for (rec.fields) |f| {
                const name = try allocator.dupe(u8, f.name);
                errdefer allocator.free(name);
                fields[n] = .{ .name = name, .type = try cloneComponentType(allocator, f.type) };
                n += 1;
            }
            break :blk .{ .record = .{ .fields = fields } };
        },
        .tuple => |tup| .{ .tuple = .{ .fields = try cloneTypeSlice(allocator, tup.fields) } },
        .variant => |v| blk: {
            const cases = try allocator.alloc(component_pkg.VariantCase, v.cases.len);
            var n: usize = 0;
            errdefer {
                for (cases[0..n]) |c| {
                    allocator.free(c.name);
                    if (c.type) |pt| pt.deinitType(allocator);
                }
                allocator.free(cases);
            }
            for (v.cases) |c| {
                const name = try allocator.dupe(u8, c.name);
                errdefer allocator.free(name);
                const pt = if (c.type) |inner| try cloneComponentType(allocator, inner) else null;
                cases[n] = .{ .name = name, .type = pt };
                n += 1;
            }
            break :blk .{ .variant = .{ .cases = cases } };
        },
        .flags => |fl| .{ .flags = .{ .names = try cloneStrings(allocator, fl.names) } },
        .@"enum" => |en| .{ .@"enum" = .{ .names = try cloneStrings(allocator, en.names) } },
    };
}

fn cloneTypeSlice(allocator: std.mem.Allocator, src: []const component_pkg.ComponentType) error{OutOfMemory}![]component_pkg.ComponentType {
    const out = try allocator.alloc(component_pkg.ComponentType, src.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |t| t.deinitType(allocator);
        allocator.free(out);
    }
    for (src) |t| {
        out[n] = try cloneComponentType(allocator, t);
        n += 1;
    }
    return out;
}

/// Resolves the store address of a core instance's function export,
/// with the same scan and the same error as
/// `Instance.invokeFunctionName`; the async manager addresses core
/// functions by store address, not by name.
fn coreFuncAddr(inst: *vm.Instance, name: []const u8) !u32 {
    for (inst.exports) |exp| {
        if (std.mem.eql(u8, exp.name, name)) {
            return switch (exp.value) {
                .func => |addr| addr,
                else => return error.ExportNotFound,
            };
        }
    }
    return error.ExportNotFound;
}

/// Live Component Model runtime instance backed by core VM instances and CanonicalAbiJit stubs.
pub const ComponentInstance = struct {
    pub const TypedExport = struct {
        core_instance_idx: usize,
        core_export_name: []const u8,
        params: []component_pkg.ComponentType,
        results: []component_pkg.ComponentType,
        flat_param_types: []types.ValType,
        flat_result_types: []types.ValType,
        use_native_jit: bool,
        is_async: bool = false,

        fn deinit(self: TypedExport, allocator: std.mem.Allocator) void {
            allocator.free(self.core_export_name);
            for (self.params) |p| p.deinitType(allocator);
            allocator.free(self.params);
            for (self.results) |r| r.deinitType(allocator);
            allocator.free(self.results);
            allocator.free(self.flat_param_types);
            allocator.free(self.flat_result_types);
        }
    };

    allocator: std.mem.Allocator,
    store: *vm.Store,
    core_instances: std.ArrayListUnmanaged(*vm.Instance) = .empty,
    owned_core_instances: std.ArrayListUnmanaged(*vm.Instance) = .empty,
    resource_table: ResourceTable,
    async_manager: AsyncCanonicalAbiManager,
    abi_jit: ?CanonicalAbiJit = null,
    exports: std.StringHashMap(TypedExport),
    native_jit_calls: usize = 0,
    fallback_calls: usize = 0,

    pub fn init(allocator: std.mem.Allocator, store: *vm.Store) ComponentInstance {
        return .{
            .allocator = allocator,
            .store = store,
            .resource_table = ResourceTable.init(allocator),
            .async_manager = AsyncCanonicalAbiManager.init(allocator),
            .abi_jit = if (comptime CanonicalAbiJit.supportsNativeCodegen())
                CanonicalAbiJit.init(allocator)
            else
                null,
            .exports = std.StringHashMap(TypedExport).init(allocator),
        };
    }

    /// Instantiates all core modules inside `comp` and pre-compiles Canonical ABI transition stubs.
    pub fn initFromComponent(
        allocator: std.mem.Allocator,
        store: *vm.Store,
        comp: *const component_pkg.Component,
        linker: *vm.Linker,
    ) !ComponentInstance {
        var self = ComponentInstance.init(allocator, store);
        errdefer self.deinit();

        for (comp.modules.items) |mod| {
            const inst = try vm.instantiate(allocator, store, mod, linker);
            // owned_core_instances owns the instance once the append
            // lands: the errdefer on self.deinit() above then releases
            // it exactly once, so only a failure of that append itself
            // deinits here.
            self.owned_core_instances.append(allocator, inst) catch |err| {
                inst.deinit();
                return err;
            };
            try self.core_instances.append(allocator, inst);
        }

        if (self.abi_jit) |*jit_engine| {
            for (comp.exports.items) |exp| {
                if (exp.sort == .func) {
                    _ = jit_engine.compileTransitionStub(exp.name) catch {};
                }
            }
        }
        return self;
    }

    pub fn deinit(self: *ComponentInstance) void {
        var it = self.exports.iterator();
        while (it.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
            kv.value_ptr.deinit(self.allocator);
        }
        self.exports.deinit();
        self.async_manager.deinit();
        self.resource_table.deinit();
        if (self.abi_jit) |*jit_engine| {
            jit_engine.deinit();
        }
        for (self.owned_core_instances.items) |inst| {
            inst.deinit();
        }
        self.owned_core_instances.deinit(self.allocator);
        self.core_instances.deinit(self.allocator);
    }

    pub fn attachCoreInstance(self: *ComponentInstance, inst: *vm.Instance) !usize {
        const idx = self.core_instances.items.len;
        try self.core_instances.append(self.allocator, inst);
        return idx;
    }

    /// Registers a typed component export and compiles its native CanonicalAbiJit stub when supported.
    pub fn registerTypedExport(
        self: *ComponentInstance,
        export_name: []const u8,
        core_instance_idx: usize,
        core_export_name: []const u8,
        params: []const component_pkg.ComponentType,
        results: []const component_pkg.ComponentType,
    ) !void {
        return self.registerTypedExportImpl(export_name, core_instance_idx, core_export_name, params, results, false);
    }

    /// Registers a typed export whose canon lift is async. Registration
    /// is identical to `registerTypedExport`; the flag only changes
    /// invocation, which routes through this instance's async manager
    /// instead of calling the core function directly.
    pub fn registerAsyncTypedExport(
        self: *ComponentInstance,
        export_name: []const u8,
        core_instance_idx: usize,
        core_export_name: []const u8,
        params: []const component_pkg.ComponentType,
        results: []const component_pkg.ComponentType,
    ) !void {
        return self.registerTypedExportImpl(export_name, core_instance_idx, core_export_name, params, results, true);
    }

    fn registerTypedExportImpl(
        self: *ComponentInstance,
        export_name: []const u8,
        core_instance_idx: usize,
        core_export_name: []const u8,
        params: []const component_pkg.ComponentType,
        results: []const component_pkg.ComponentType,
        is_async: bool,
    ) !void {
        if (core_instance_idx >= self.core_instances.items.len) return error.InvalidCoreInstanceIndex;
        for (params) |pt| {
            _ = pt.getLayoutChecked() catch return error.LayoutOverflow;
            try TypeVerifier.validateType(pt);
        }
        for (results) |rt| {
            _ = rt.getLayoutChecked() catch return error.LayoutOverflow;
            try TypeVerifier.validateType(rt);
        }

        var flat_params = std.ArrayList(types.ValType).empty;
        errdefer flat_params.deinit(self.allocator);
        try CanonicalAbi.flattenParams(params, &flat_params, self.allocator);

        var flat_results = std.ArrayList(types.ValType).empty;
        errdefer flat_results.deinit(self.allocator);
        try CanonicalAbi.flattenResults(results, &flat_results, self.allocator);

        const owned_key = try self.allocator.dupe(u8, export_name);
        errdefer self.allocator.free(owned_key);
        const owned_core_name = try self.allocator.dupe(u8, core_export_name);
        errdefer self.allocator.free(owned_core_name);
        const owned_params = try cloneTypeSlice(self.allocator, params);
        errdefer {
            for (owned_params) |p| p.deinitType(self.allocator);
            self.allocator.free(owned_params);
        }
        const owned_results = try cloneTypeSlice(self.allocator, results);
        errdefer {
            for (owned_results) |r| r.deinitType(self.allocator);
            self.allocator.free(owned_results);
        }

        var use_native = false;
        if (self.abi_jit) |*jit_engine| {
            if (jit_engine.getOrCompileTypedStub(export_name, params, results)) |_| {
                use_native = true;
            } else |_| {
                use_native = false;
            }
        }

        const flat_param_types = try flat_params.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(flat_param_types);
        const flat_result_types = try flat_results.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(flat_result_types);
        const entry = TypedExport{
            .core_instance_idx = core_instance_idx,
            .core_export_name = owned_core_name,
            .params = owned_params,
            .results = owned_results,
            .flat_param_types = flat_param_types,
            .flat_result_types = flat_result_types,
            .use_native_jit = use_native,
            .is_async = is_async,
        };
        if (self.exports.fetchRemove(export_name)) |old| {
            self.allocator.free(old.key);
            old.value.deinit(self.allocator);
        }
        try self.exports.put(owned_key, entry);
    }

    /// Lowers flat WIT arguments using CanonicalAbiJit native stubs (with safe software fallback),
    /// invokes the core Wasm function, and lifts the results back into ComponentValues.
    pub fn invokeTyped(
        self: *ComponentInstance,
        export_name: []const u8,
        args: []const CanonicalAbi.ComponentValue,
    ) ![]CanonicalAbi.ComponentValue {
        const exp = self.exports.get(export_name) orelse return error.ExportNotFound;
        if (args.len != exp.params.len) return error.ArityMismatch;

        var lowered_vals = std.ArrayList(types.Value).empty;
        defer lowered_vals.deinit(self.allocator);
        for (exp.params, args) |pt, arg| {
            try CanonicalAbi.lowerFlatValue(pt, arg, &lowered_vals, self.allocator);
        }
        if (lowered_vals.items.len != exp.flat_param_types.len) return error.CanonicalTypeMismatch;

        if (exp.is_async) {
            return self.invokeTypedAsync(exp, lowered_vals.items);
        }

        const slot_count = lowered_vals.items.len;
        const src_slots = try self.allocator.alloc(u64, slot_count);
        defer self.allocator.free(src_slots);
        const dst_slots = try self.allocator.alloc(u64, slot_count);
        defer self.allocator.free(dst_slots);

        for (lowered_vals.items, 0..) |val, i| {
            src_slots[i] = switch (val) {
                .i32 => |v| @as(u64, @as(u32, @bitCast(v))),
                .i64 => |v| @bitCast(v),
                .f32 => |v| @as(u64, @as(u32, @bitCast(v))),
                .f64 => |v| @bitCast(v),
                else => return error.UnsupportedCoreValueType,
            };
        }

        if (exp.use_native_jit and self.abi_jit != null) {
            const stub = try self.abi_jit.?.getOrCompileTypedStub(export_name, exp.params, exp.results);
            stub.transition_stub();
            var dummy_slot = [_]u64{0};
            const src_ptr: [*]const u64 = if (slot_count > 0) src_slots.ptr else &dummy_slot;
            const dst_ptr: [*]u64 = if (slot_count > 0) dst_slots.ptr else &dummy_slot;
            const copied = stub.flat_bridge(src_ptr, dst_ptr);
            if (copied != slot_count) return error.AbiBridgeSlotMismatch;
            self.native_jit_calls += 1;
        } else {
            @memcpy(dst_slots, src_slots);
            self.fallback_calls += 1;
        }

        const core_args = try self.allocator.alloc(types.Value, slot_count);
        defer self.allocator.free(core_args);
        for (exp.flat_param_types, 0..) |vt, i| {
            const s = dst_slots[i];
            core_args[i] = switch (vt) {
                .i32 => .{ .i32 = @bitCast(@as(u32, @truncate(s))) },
                .i64 => .{ .i64 = @bitCast(s) },
                .f32 => .{ .f32 = @bitCast(@as(u32, @truncate(s))) },
                .f64 => .{ .f64 = @bitCast(s) },
                else => return error.UnsupportedCoreValueType,
            };
        }

        const core_inst = self.core_instances.items[exp.core_instance_idx];
        const raw_res = try core_inst.invokeFunctionName(self.allocator, self.store, exp.core_export_name, core_args);
        defer self.allocator.free(raw_res);

        return self.liftTypedResults(exp, raw_res);
    }

    /// Invokes an async typed export through this instance's async
    /// manager: the manager calls the core function, fulfills a future
    /// with its results, and the future is lowered back to flat values
    /// and lifted to typed results. A core trap rejects the future
    /// inside the manager and surfaces here as
    /// error.AsyncExecutionFailed. The future handle is dropped on
    /// every path once its results have been lowered out.
    fn invokeTypedAsync(
        self: *ComponentInstance,
        exp: TypedExport,
        lowered_args: []const types.Value,
    ) ![]CanonicalAbi.ComponentValue {
        const core_inst = self.core_instances.items[exp.core_instance_idx];
        const func_addr = try coreFuncAddr(core_inst, exp.core_export_name);
        const fut_id = try self.async_manager.asyncLift(self.store, func_addr, lowered_args);
        const raw_res = self.async_manager.asyncLowerAll(fut_id, self.allocator) catch |err| {
            _ = self.async_manager.futureDrop(fut_id) catch {};
            return err;
        };
        _ = self.async_manager.futureDrop(fut_id) catch {};
        defer self.allocator.free(raw_res);
        return self.liftTypedResults(exp, raw_res);
    }

    /// Lifts flat core results into typed component values, consuming
    /// the flat values of one declared result at a time.
    fn liftTypedResults(
        self: *ComponentInstance,
        exp: TypedExport,
        raw_res: []const types.Value,
    ) ![]CanonicalAbi.ComponentValue {
        var out = try self.allocator.alloc(CanonicalAbi.ComponentValue, exp.results.len);
        var init_n: usize = 0;
        errdefer {
            for (out[0..init_n]) |v| v.deinit(self.allocator);
            self.allocator.free(out);
        }
        var cursor: usize = 0;
        for (exp.results) |rt| {
            var consumed: usize = 0;
            out[init_n] = try CanonicalAbi.liftFlatValue(rt, raw_res[cursor..], &consumed, self.allocator);
            init_n += 1;
            cursor += consumed;
        }
        return out;
    }

    /// Executes Component Model Canonical ABI resource operations (`resource.new`, `resource.drop`, `resource.rep`).
    pub fn executeCanonResourceOp(
        self: *ComponentInstance,
        op: @import("model.zig").CanonOp,
        type_idx: u32,
        arg: usize,
    ) !usize {
        return switch (op) {
            .resource_new => try self.resource_table.createResource(type_idx, if (arg == 0) null else @ptrFromInt(arg)),
            .resource_drop => blk: {
                const ptr = try self.resource_table.dropResourceTyped(@intCast(arg), type_idx);
                break :blk if (ptr) |p| @intFromPtr(p) else 0;
            },
            .resource_rep => blk: {
                const ptr = try self.resource_table.borrowResourceTyped(@intCast(arg), type_idx);
                try self.resource_table.releaseBorrowTyped(@intCast(arg), type_idx);
                break :blk if (ptr) |p| @intFromPtr(p) else 0;
            },
            else => error.UnsupportedCanonOp,
        };
    }
};

test "ComponentInstance.executeCanonResourceOp dispatches resource_new, resource_rep, resource_drop" {
    const allocator = std.testing.allocator;
    var store = vm.Store.init(allocator);
    defer store.deinit();
    var comp_inst = ComponentInstance.init(allocator, &store);
    defer comp_inst.deinit();

    var dummy: u64 = 0xDEADBEEF;
    const h = try comp_inst.executeCanonResourceOp(.resource_new, 1, @intFromPtr(&dummy));
    try std.testing.expect(h > 0);
    const rep = try comp_inst.executeCanonResourceOp(.resource_rep, 1, h);
    try std.testing.expectEqual(@intFromPtr(&dummy), rep);
    const dropped = try comp_inst.executeCanonResourceOp(.resource_drop, 1, h);
    try std.testing.expectEqual(@intFromPtr(&dummy), dropped);
    try std.testing.expectError(error.InvalidResourceHandle, comp_inst.executeCanonResourceOp(.resource_rep, 1, h));
}
