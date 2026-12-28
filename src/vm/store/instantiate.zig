const std = @import("std");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const module = @import("../../module.zig");
const helpers = @import("../helpers.zig");
const store_def = @import("store_def.zig");
const instance_store = @import("instance_store.zig");
const memory_store = @import("memory_store.zig");
const table_store = @import("table_store.zig");
const linker_mod = @import("../linker.zig");
const invoke_mod = @import("invoke.zig");
const validator = @import("../../validator.zig");

const WasmError = errors.WasmError;
const Module = module.Module;
const Store = store_def.Store;
const Instance = instance_store.Instance;
const FunctionInstance = instance_store.FunctionInstance;
const GlobalInstance = instance_store.GlobalInstance;
const TagInstance = instance_store.TagInstance;
const ExternalValue = instance_store.ExternalValue;
const ExportInstance = instance_store.ExportInstance;
const MemoryInstance = memory_store.MemoryInstance;
const TableInstance = table_store.TableInstance;
const Linker = linker_mod.Linker;
const PAGE_SIZE = instance_store.PAGE_SIZE;
const cloneFuncType = instance_store.cloneFuncType;
const cloneCompositeTypes = instance_store.cloneCompositeTypes;
const buildJumpTable = helpers.buildJumpTable;
const evaluateConstExpr = helpers.evaluateConstExpr;

pub fn instantiate(
    allocator: std.mem.Allocator,
    store: *Store,
    module_val: *const Module,
    linker: *const Linker,
) WasmError!*Instance {
    var val = validator.Validator.init(allocator, module_val);
    try val.validate();
    return instantiateUnchecked(allocator, store, module_val, linker);
}

/// Instantiates a module that the caller has already validated.
///
/// This is the internal route for callers that ran the validator on
/// the same module themselves (for example through parseAndValidate)
/// and must not pay for a second validation. The interpreter and the
/// store rely on validation invariants; calling this with an
/// unvalidated module can panic or execute invalid code.
pub fn instantiateUnchecked(
    allocator: std.mem.Allocator,
    store: *Store,
    module_val: *const Module,
    linker: *const Linker,
) WasmError!*Instance {
    var transferred_quota = false;
    if (store.tenant_quota) |tq| {
        if (!tq.reserveInstance()) return error.TenantInstanceQuotaExceeded;
    }
    errdefer if (!transferred_quota) {
        if (store.tenant_quota) |tq| tq.releaseInstance();
    };

    const start_time = @import("../../debug/telemetry.zig").getNsTimestamp();
    // Telemetry span of the instantiation, when the Store has an active manager.
    var span_inst: ?@import("../../debug/telemetry.zig").Span = null;
    if (store.telemetry) |tel| span_inst = tel.startSpan("instantiate");
    defer if (store.telemetry) |tel| {
        if (span_inst) |*s| tel.endSpan(s);
    };
    store.epoch +%= 1;

    if (store.enforce_security_audit) {
        if (comptime !@import("build_options").wasm_freestanding_minimal) {
            const sec = @import("../../security/analyzer.zig");
            var analyzer = sec.BinarySecurityAnalyzer.init(allocator, .{});
            const report = analyzer.analyze(module_val) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.ValidationError,
            };
            if (!report.is_safe) return error.ValidationError;
        }
    }

    // Strict allocation bounds for tables, memories, and globals at instantiation time
    if (module_val.tables.len > 64) return error.ValidationError;
    if (module_val.globals.len > 10_000) return error.ValidationError;
    if (module_val.memories.len > 64) return error.ValidationError;
    if (module_val.elements.len > 10_000) return error.ValidationError;
    if (module_val.datas.len > 10_000) return error.ValidationError;

    var total_table_elements: u64 = 0;
    for (module_val.tables) |t| {
        total_table_elements +|= t.limits.min;
    }
    if (total_table_elements > 10_000_000) return error.ValidationError;

    for (module_val.memories) |m| {
        if (m.limits.min > 2048) return error.ValidationError;
    }

    var func_addrs = std.ArrayList(u32).empty;
    defer func_addrs.deinit(allocator);
    var table_addrs = std.ArrayList(u32).empty;
    defer table_addrs.deinit(allocator);
    var mem_addrs = std.ArrayList(u32).empty;
    defer mem_addrs.deinit(allocator);
    var global_addrs = std.ArrayList(u32).empty;
    defer global_addrs.deinit(allocator);
    var tag_addrs = std.ArrayList(u32).empty;
    defer tag_addrs.deinit(allocator);

    for (module_val.imports) |imp| {
        const ext_val = linker.resolve(imp.module, imp.name) orelse {
            return error.LinkError;
        };

        switch (imp.desc) {
            .func => |type_idx| {
                if (ext_val != .func) return error.LinkError;
                const func_addr = ext_val.func;
                if (func_addr >= store.funcs.items.len) return error.LinkError;
                const func_inst = store.funcs.items[func_addr];

                if (type_idx >= module_val.types.len) return error.LinkError;
                const expected_type = switch (module_val.types[type_idx].def) {
                    .func => |f| f,
                    else => return error.LinkError,
                };
                switch (func_inst) {
                    .wasm => |w| {
                        if (!types.CompositeType.areRecTypesEquivalent(
                            module_val.types,
                            type_idx,
                            w.module_instance.types,
                            w.type_idx,
                        )) return error.LinkError;
                    },
                    .host => |h| {
                        if (!expected_type.equals(h.type)) return error.LinkError;
                    },
                }
                try func_addrs.append(allocator, func_addr);
            },
            .table => |table_type| {
                if (ext_val != .table) return error.LinkError;
                const table_addr = ext_val.table;
                if (table_addr >= store.tables.items.len) return error.LinkError;
                const table_inst = store.tables.items[table_addr];

                if (!types.isValTypeEquivalent(
                    table_inst.owner_types,
                    table_inst.ref_type.toValType(),
                    table_inst.ref_meta,
                    0,
                    0,
                    module_val.types,
                    table_type.ref_type.toValType(),
                    table_type.ref_meta,
                    0,
                    0,
                )) return error.LinkError;
                if (table_inst.elements.len < table_type.limits.min) return error.LinkError;
                if (table_type.limits.max) |max| {
                    if (table_inst.limits.max == null or table_inst.limits.max.? > max) return error.LinkError;
                }
                try table_addrs.append(allocator, table_addr);
            },
            .memory => |mem_type| {
                if (ext_val != .memory) return error.LinkError;
                const mem_addr = ext_val.memory;
                if (mem_addr >= store.mems.items.len) return error.LinkError;
                const mem_inst = store.mems.items[mem_addr];

                const current_pages = @divExact(mem_inst.data.len, PAGE_SIZE);
                if (current_pages < mem_type.limits.min) return error.LinkError;
                if (mem_type.limits.max) |max| {
                    if (mem_inst.limits.max == null or mem_inst.limits.max.? > max) return error.LinkError;
                }
                try mem_addrs.append(allocator, mem_addr);
            },
            .global => |global_type| {
                if (ext_val != .global) return error.LinkError;
                const global_addr = ext_val.global;
                if (global_addr >= store.globals.items.len) return error.LinkError;
                const global_inst = store.globals.items[global_addr];

                if (global_inst.mutable != global_type.mutable) return error.LinkError;
                const g_compatible = if (global_type.mutable)
                    types.isValTypeEquivalent(
                        global_inst.owner_types,
                        global_inst.val_type,
                        global_inst.ref_meta,
                        0,
                        0,
                        module_val.types,
                        global_type.val_type,
                        global_type.ref_meta,
                        0,
                        0,
                    )
                else
                    types.isValTypeSubtype(
                        global_inst.val_type,
                        global_inst.ref_meta,
                        global_type.val_type,
                        global_type.ref_meta,
                        global_inst.owner_types,
                        module_val.types,
                    );
                if (!g_compatible) return error.LinkError;
                try global_addrs.append(allocator, global_addr);
            },
            .tag => |tag_type| {
                if (ext_val != .tag) return error.LinkError;
                const tag_addr = ext_val.tag;
                if (tag_addr >= store.tags.items.len) return error.LinkError;
                const tag_inst = store.tags.items[tag_addr];
                if (tag_inst.type.attribute != tag_type.attribute) return error.LinkError;
                if (tag_type.type_idx >= module_val.types.len) return error.LinkError;
                const expected_ft = switch (module_val.types[tag_type.type_idx].def) {
                    .func => |f| f,
                    else => return error.LinkError,
                };
                if (!expected_ft.equals(tag_inst.func_type)) {
                    return error.LinkError;
                }
                try tag_addrs.append(allocator, tag_addr);
            },
        }
    }

    // Census of the store's entity lists before this call attaches
    // anything, with a count of what this call attaches, so a failed
    // instantiation can remove exactly its own entities again (see
    // the errdefer below). Nothing before this point in the call
    // appends to the store's lists: the import loop only resolves.
    const base = Attached{
        .funcs = store.funcs.items.len,
        .tables = store.tables.items.len,
        .mems = store.mems.items.len,
        .globals = store.globals.items.len,
        .tags = store.tags.items.len,
    };
    var attached = Attached{};

    // Escape channels: ways an address of this instance's entities
    // can reach state owned by another instance before instantiation
    // finishes. An active element segment writes this instance's
    // function addresses into its target table, which may be an
    // imported (shared) table. The start function can additionally
    // write through any imported table or global, or hand a
    // reference to any imported function it calls. Until such a
    // channel has been exercised, no other instance can hold an
    // address of the entities attached here.
    var imports_table = false;
    var imports_func_or_global = false;
    for (module_val.imports) |imp| {
        switch (imp.desc) {
            .table => imports_table = true,
            .func, .global => imports_func_or_global = true,
            .memory, .tag => {},
        }
    }
    var has_active_elem = false;
    for (module_val.elements) |el| {
        if (!el.passive and !el.declarative) {
            has_active_elem = true;
            break;
        }
    }
    var segments_ran = false;
    var start_ran = false;

    var instance = try allocator.create(Instance);
    instance.* = .{
        .store = store,
        .module = module_val,
        .allocator = allocator,
        .types = &.{},
        .func_addrs = &.{},
        .table_addrs = &.{},
        .mem_addrs = &.{},
        .global_addrs = &.{},
        .tag_addrs = &.{},
        .exports = &.{},
        .id = @intFromPtr(instance),
        .telemetry = store.telemetry,
    };
    transferred_quota = true;
    errdefer {
        const escaped = (segments_ran and imports_table and has_active_elem) or
            (start_ran and (imports_table or imports_func_or_global));
        if (!escaped and attachedCensusMatches(store, base, attached)) {
            // Nothing outside this call appended to the store's
            // lists while it ran and no escape channel was
            // exercised, so the tail of every list is exactly what
            // this call attached and nobody else can hold an
            // address of it: destroy those entities and restore the
            // lists to their pre-call lengths.
            rollbackAttached(allocator, store, base);
            instance.deinit();
        } else {
            // Either code running under this call appended entities
            // of its own above this call's (a host function reached
            // from the start function), so the tail is not this
            // call's to remove, or an address of this call's
            // entities may already sit in another instance's table
            // or global. Keep the entities alive and consistent
            // under the retired instance instead; the store destroys
            // them at teardown.
            store.retired_instances.append(allocator, instance) catch instance.deinit();
        }
    }

    instance.types = try cloneCompositeTypes(allocator, module_val.types);
    instance.func_addrs = try func_addrs.toOwnedSlice(allocator);
    instance.table_addrs = try table_addrs.toOwnedSlice(allocator);
    instance.mem_addrs = try mem_addrs.toOwnedSlice(allocator);
    instance.global_addrs = try global_addrs.toOwnedSlice(allocator);
    instance.tag_addrs = try tag_addrs.toOwnedSlice(allocator);
    instance.module_datas = module_val.datas;
    instance.module_elems = module_val.elements;
    instance.dropped_datas = try allocator.alloc(bool, module_val.datas.len);
    @memset(instance.dropped_datas, false);
    instance.dropped_elems = try allocator.alloc(bool, module_val.elements.len);
    @memset(instance.dropped_elems, false);

    var allocated_tables = std.ArrayList(u32).empty;
    defer allocated_tables.deinit(allocator);
    for (module_val.tables) |t| {
        const initial_elems = @as(usize, @intCast(t.limits.min));
        if (store.tenant_quota) |tq| {
            if (!tq.reserveTableElements(initial_elems)) return error.TenantQuotaExceeded;
        }
        var table_transferred = false;
        errdefer if (!table_transferred) if (store.tenant_quota) |tq| tq.releaseTableElements(initial_elems);
        var table_inst = try TableInstance.init(allocator, t.ref_type, t.limits);
        table_inst.ref_meta = types.RefMeta.resolve(t.ref_type.toValType(), t.ref_meta);
        table_inst.owner_types = instance.types;
        errdefer if (!table_transferred) table_inst.deinit(allocator);
        const addr = @as(u32, @intCast(store.tables.items.len));
        try store.tables.append(allocator, table_inst);
        table_transferred = true;
        attached.tables += 1;
        if (store.tenant_quota) |tq| {
            store.tables.items[addr].tenant_quota = tq.ref();
        }
        try allocated_tables.append(allocator, addr);
    }
    if (allocated_tables.items.len > 0) {
        const old_len = instance.table_addrs.len;
        instance.table_addrs = try allocator.realloc(instance.table_addrs, old_len + allocated_tables.items.len);
        @memcpy(instance.table_addrs[old_len..], allocated_tables.items);
    }

    var allocated_mems = std.ArrayList(u32).empty;
    defer allocated_mems.deinit(allocator);
    for (module_val.memories) |m| {
        const initial_bytes = @as(usize, @intCast(m.limits.min)) * PAGE_SIZE;
        if (store.tenant_quota) |tq| {
            if (!tq.reserveMemory(initial_bytes)) return error.TenantQuotaExceeded;
        }
        var mem_transferred = false;
        errdefer if (!mem_transferred) if (store.tenant_quota) |tq| tq.releaseMemory(initial_bytes);
        var mem_inst = try MemoryInstance.init(allocator, m.limits);
        errdefer if (!mem_transferred) mem_inst.deinit(allocator);
        const addr = @as(u32, @intCast(store.mems.items.len));
        try store.mems.append(allocator, mem_inst);
        mem_transferred = true;
        attached.mems += 1;
        if (store.tenant_quota) |tq| {
            store.mems.items[addr].tenant_quota = tq.ref();
        }
        try allocated_mems.append(allocator, addr);
    }
    if (allocated_mems.items.len > 0) {
        const old_len = instance.mem_addrs.len;
        instance.mem_addrs = try allocator.realloc(instance.mem_addrs, old_len + allocated_mems.items.len);
        @memcpy(instance.mem_addrs[old_len..], allocated_mems.items);
    }

    // Defined functions are created before any initializer is
    // evaluated: the spec allocates every function address first,
    // so a global or table initializer may reference a defined
    // function with ref.func. Function creation reads only the
    // module's types and code, never instance state, so the
    // remaining phases (exports, active segments, start function)
    // are unaffected by the move.
    if (module_val.functions.len != module_val.codes.len) return error.ValidationError;
    var allocated_funcs = std.ArrayList(u32).empty;
    defer allocated_funcs.deinit(allocator);
    for (module_val.functions, module_val.codes) |type_idx, code| {
        if (type_idx >= module_val.types.len) return error.ValidationError;
        const expected_type = module_val.types[type_idx];
        const ft = switch (expected_type.def) {
            .func => |f| f,
            else => return error.ValidationError,
        };
        var cloned_type = try cloneFuncType(allocator, ft);
        var func_transferred = false;
        errdefer if (!func_transferred) cloned_type.deinit(allocator);

        var jump_table = try buildJumpTable(allocator, code.code, cloned_type);
        errdefer if (!func_transferred) jump_table.deinit();
        const func_inst = FunctionInstance{
            .wasm = .{
                .type = cloned_type,
                .type_idx = type_idx,
                .module_instance = instance,
                .code = code,
                .jump_table = jump_table,
            },
        };
        const addr = @as(u32, @intCast(store.funcs.items.len));
        try store.funcs.append(allocator, func_inst);
        func_transferred = true;
        attached.funcs += 1;
        try allocated_funcs.append(allocator, addr);
    }
    if (allocated_funcs.items.len > 0) {
        const old_len = instance.func_addrs.len;
        instance.func_addrs = try allocator.realloc(instance.func_addrs, old_len + allocated_funcs.items.len);
        @memcpy(instance.func_addrs[old_len..], allocated_funcs.items);
    }

    if (module_val.globals.len > 0) {
        const old_len = instance.global_addrs.len;
        const full_slice = try allocator.realloc(instance.global_addrs, old_len + module_val.globals.len);
        instance.global_addrs = full_slice;
        errdefer instance.global_addrs = full_slice;

        var init_count: usize = old_len;
        for (module_val.globals) |g| {
            instance.global_addrs = full_slice[0..init_count];
            const init_val = try evaluateConstExpr(allocator, store, instance, g.init_expr);
            var global_inst = GlobalInstance.init(init_val, g.type.mutable);
            global_inst.val_type = g.type.val_type;
            global_inst.ref_meta = types.RefMeta.resolve(g.type.val_type, g.type.ref_meta);
            global_inst.owner_types = instance.types;
            const addr = @as(u32, @intCast(store.globals.items.len));
            try store.globals.append(allocator, global_inst);
            attached.globals += 1;
            full_slice[init_count] = addr;
            init_count += 1;
        }
        instance.global_addrs = full_slice;
    }

    for (module_val.tables, allocated_tables.items) |t, table_addr| {
        if (t.has_init_expr) {
            const init_val = try evaluateConstExpr(allocator, store, instance, t.init_expr);
            const elem_val = try helpers.encodeTableValue(&store.gc_heap, &store.tables.items[table_addr], init_val);
            @memset(store.tables.items[table_addr].elements, elem_val);
        }
    }

    var allocated_tags = std.ArrayList(u32).empty;
    defer allocated_tags.deinit(allocator);
    for (module_val.tags) |tag| {
        if (tag.type.type_idx >= module_val.types.len) return error.ValidationError;
        const ft = switch (module_val.types[tag.type.type_idx].def) {
            .func => |f| f,
            else => return error.ValidationError,
        };
        var cloned_ft = try cloneFuncType(allocator, ft);
        var tag_transferred = false;
        errdefer if (!tag_transferred) cloned_ft.deinit(allocator);
        const tag_inst = TagInstance{ .type = tag.type, .func_type = cloned_ft };
        const addr = @as(u32, @intCast(store.tags.items.len));
        try store.tags.append(allocator, tag_inst);
        tag_transferred = true;
        attached.tags += 1;
        try allocated_tags.append(allocator, addr);
    }
    if (allocated_tags.items.len > 0) {
        const old_len = instance.tag_addrs.len;
        instance.tag_addrs = try allocator.realloc(instance.tag_addrs, old_len + allocated_tags.items.len);
        @memcpy(instance.tag_addrs[old_len..], allocated_tags.items);
    }

    var exports_list = std.ArrayList(ExportInstance).empty;
    var exports_transferred = false;
    errdefer if (!exports_transferred) {
        for (exports_list.items) |*e| e.deinit(allocator);
        exports_list.deinit(allocator);
    };
    for (module_val.exports) |exp| {
        const name_copy = try allocator.dupe(u8, exp.name);
        errdefer allocator.free(name_copy);
        const ext_val = switch (exp.desc) {
            .func => |idx| if (idx >= instance.func_addrs.len) return error.InstantiationError else ExternalValue{ .func = instance.func_addrs[idx] },
            .table => |idx| if (idx >= instance.table_addrs.len) return error.InstantiationError else ExternalValue{ .table = instance.table_addrs[idx] },
            .memory => |idx| if (idx >= instance.mem_addrs.len) return error.InstantiationError else ExternalValue{ .memory = instance.mem_addrs[idx] },
            .global => |idx| if (idx >= instance.global_addrs.len) return error.InstantiationError else ExternalValue{ .global = instance.global_addrs[idx] },
            .tag => |idx| if (idx >= instance.tag_addrs.len) return error.InstantiationError else ExternalValue{ .tag = instance.tag_addrs[idx] },
        };
        try exports_list.append(allocator, .{
            .name = name_copy,
            .value = ext_val,
        });
    }
    instance.exports = try exports_list.toOwnedSlice(allocator);
    exports_transferred = true;

    segments_ran = true;
    try instance_store.initActiveSegments(allocator, store, instance, module_val);

    start_ran = true;
    if (module_val.start) |start_idx| {
        if (start_idx >= instance.func_addrs.len) return error.InstantiationError;
        const start_addr = instance.func_addrs[start_idx];
        const results = try invoke_mod.invokeFunction(allocator, store, start_addr, &.{});
        allocator.free(results);
    }

    if (store.telemetry) |tel| {
        const duration = @as(u64, @intCast(@import("../../debug/telemetry.zig").getNsTimestamp() - start_time));
        tel.recordInstantiationTime(duration);
        tel.logInstanceCreate(instance.id, "anonymous-module");
    }

    // The store's active instance is the one it most recently
    // instantiated. Execution paths save and restore the field around
    // calls, so this is the value a between-executions reader (a
    // snapshot, a checkpoint) observes; before this, nothing set it
    // outside a call and such readers always saw no instance.
    store.active_instance = instance;
    store.updateTelemetryHeap();
    store.updateTelemetryLinearMem();
    if (comptime !@import("build_options").wasm_freestanding_minimal) {
        const prometheus = @import("../../metrics/prometheus.zig");
        prometheus.global_metrics.instances_created.inc();
        prometheus.global_metrics.instances_active.inc();
    }
    return instance;
}

/// Counts of entities in the store's lists, used to snapshot the
/// store before an instantiation attaches its own entities and to
/// recognize those entities again on the error path.
const Attached = struct {
    funcs: usize = 0,
    tables: usize = 0,
    mems: usize = 0,
    globals: usize = 0,
    tags: usize = 0,
};

fn attachedCensusMatches(store: *const Store, base: Attached, attached: Attached) bool {
    return store.funcs.items.len == base.funcs + attached.funcs and
        store.tables.items.len == base.tables + attached.tables and
        store.mems.items.len == base.mems + attached.mems and
        store.globals.items.len == base.globals + attached.globals and
        store.tags.items.len == base.tags + attached.tags;
}

fn destroyTail(comptime T: type, list: *std.ArrayList(T), base_len: usize, allocator: std.mem.Allocator) void {
    var i = list.items.len;
    while (i > base_len) {
        i -= 1;
        list.items[i].deinit(allocator);
    }
    list.shrinkRetainingCapacity(base_len);
}

/// Destroys the entities an instantiation attached to the store and
/// restores every entity list to its pre-instantiation length, in
/// reverse order of attachment. Entity teardown does not read the
/// owning instance, so the entities can be destroyed before the
/// instance itself. Nothing here allocates, so the rollback cannot
/// fail under the allocation failure that triggered it.
fn rollbackAttached(allocator: std.mem.Allocator, store: *Store, base: Attached) void {
    destroyTail(TagInstance, &store.tags, base.tags, allocator);
    destroyTail(GlobalInstance, &store.globals, base.globals, allocator);
    destroyTail(FunctionInstance, &store.funcs, base.funcs, allocator);
    destroyTail(MemoryInstance, &store.mems, base.mems, allocator);
    destroyTail(TableInstance, &store.tables, base.tables, allocator);
}
