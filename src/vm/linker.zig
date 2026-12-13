const std = @import("std");
const vm = @import("../vm.zig");
const Module = @import("../module.zig").Module;

const Store = vm.Store;
const Instance = vm.Instance;
const ExternalValue = vm.ExternalValue;
const instantiate = vm.instantiate;

pub const Linker = struct {
    allocator: std.mem.Allocator,
    imports: std.StringHashMap(ExternalValue),
    lazy_resolvers: std.StringHashMap(*const fn (*Store, []const u8, []const u8) ?ExternalValue),

    pub const NamedModule = struct {
        name: []const u8,
        module: *const Module,
    };

    pub fn init(allocator: std.mem.Allocator) Linker {
        return .{
            .allocator = allocator,
            .imports = std.StringHashMap(ExternalValue).init(allocator),
            .lazy_resolvers = std.StringHashMap(*const fn (*Store, []const u8, []const u8) ?ExternalValue).init(allocator),
        };
    }

    pub fn deinit(self: *Linker) void {
        var it = self.imports.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.imports.deinit();

        var l_it = self.lazy_resolvers.iterator();
        while (l_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.lazy_resolvers.deinit();
    }

    pub fn reset(self: *Linker) void {
        var it = self.imports.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.imports.clearRetainingCapacity();

        var l_it = self.lazy_resolvers.iterator();
        while (l_it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.lazy_resolvers.clearRetainingCapacity();
    }

    pub fn define(self: *Linker, module_name: []const u8, name: []const u8, val: ExternalValue) !void {
        const key = try std.fmt.allocPrint(self.allocator, "{s}\x00{s}", .{ module_name, name });
        errdefer self.allocator.free(key);
        if (self.imports.get(key) != null) {
            return error.DuplicateDefinition;
        }
        try self.imports.put(key, val);
    }

    pub fn defineOrReplace(self: *Linker, module_name: []const u8, name: []const u8, val: ExternalValue) !void {
        const key = try std.fmt.allocPrint(self.allocator, "{s}\x00{s}", .{ module_name, name });
        errdefer self.allocator.free(key);
        if (self.imports.fetchRemove(key)) |old| {
            self.allocator.free(old.key);
        }
        try self.imports.put(key, val);
    }

    /// Registers a lazy resolver to load/compile a function only when requested
    pub fn defineLazy(
        self: *Linker,
        module_name: []const u8,
        name: []const u8,
        resolver: *const fn (*Store, []const u8, []const u8) ?ExternalValue,
    ) !void {
        const key = try std.fmt.allocPrint(self.allocator, "{s}\x00{s}", .{ module_name, name });
        errdefer self.allocator.free(key);
        try self.lazy_resolvers.put(key, resolver);
    }

    pub fn resolve(self: *const Linker, module_name: []const u8, name: []const u8) ?ExternalValue {
        var buf: [256]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "{s}\x00{s}", .{ module_name, name }) catch {
            const alloc_key = std.fmt.allocPrint(self.allocator, "{s}\x00{s}", .{ module_name, name }) catch return null;
            defer self.allocator.free(alloc_key);
            return self.imports.get(alloc_key);
        };
        return self.imports.get(key);
    }

    /// Dynamic resolution of Exception Tags between modules
    pub fn resolveTag(self: *const Linker, module_name: []const u8, name: []const u8) ?u32 {
        if (self.resolve(module_name, name)) |ext| {
            return switch (ext) {
                .tag => |t| t,
                else => null,
            };
        }
        return null;
    }

    /// Demand resolution (Lazy Function Resolution)
    pub fn resolveLazy(self: *Linker, store: *Store, module_name: []const u8, name: []const u8) ?ExternalValue {
        if (self.resolve(module_name, name)) |val| return val;

        var buf: [256]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "{s}\x00{s}", .{ module_name, name }) catch {
            const alloc_key = std.fmt.allocPrint(self.allocator, "{s}\x00{s}", .{ module_name, name }) catch return null;
            defer self.allocator.free(alloc_key);
            if (self.lazy_resolvers.get(alloc_key)) |resolver_fn| {
                if (resolver_fn(store, module_name, name)) |resolved_val| {
                    self.define(module_name, name, resolved_val) catch {};
                    return resolved_val;
                }
            }
            return null;
        };

        if (self.lazy_resolvers.get(key)) |resolver_fn| {
            if (resolver_fn(store, module_name, name)) |resolved_val| {
                self.define(module_name, name, resolved_val) catch {};
                return resolved_val;
            }
        }
        return null;
    }

    pub fn instantiateGraph(
        self: *Linker,
        allocator: std.mem.Allocator,
        store: *Store,
        modules: []const NamedModule,
    ) ![]*Instance {
        var mod_map = std.StringHashMap(NamedModule).init(allocator);
        defer mod_map.deinit();
        for (modules) |m| {
            if (mod_map.get(m.name) != null) {
                return error.DuplicateDefinition;
            }
            try mod_map.put(m.name, m);
        }

        var visited = std.StringHashMap(u8).init(allocator);
        defer visited.deinit();
        for (modules) |m| {
            try visited.put(m.name, 0);
        }

        for (modules) |m| {
            if (visited.get(m.name).? == 0) {
                try self.detectCycleDfs(m.name, &mod_map, &visited, 0);
            }
        }

        for (modules) |m| {
            try visited.put(m.name, 0);
        }

        var order = std.ArrayList(NamedModule).empty;
        defer order.deinit(allocator);

        for (modules) |m| {
            if (visited.get(m.name).? == 0) {
                try self.topologicalSortDfs(m.name, &mod_map, &visited, &order);
            }
        }

        var added_keys = std.ArrayList([]const u8).empty;
        defer added_keys.deinit(allocator);

        var instances = try allocator.alloc(*Instance, order.items.len);
        errdefer {
            allocator.free(instances);
            for (added_keys.items) |k| {
                if (self.imports.fetchRemove(k)) |kv| {
                    self.allocator.free(kv.key);
                }
                allocator.free(k);
            }
        }

        var inst_count: usize = 0;
        errdefer {
            var idx: usize = 0;
            while (idx < inst_count) : (idx += 1) {
                instances[idx].deinit();
            }
        }

        for (order.items) |m| {
            const inst = try instantiate(allocator, store, m.module, self);
            instances[inst_count] = inst;
            inst_count += 1;

            for (inst.exports) |exp| {
                try self.define(m.name, exp.name, exp.value);
                const key = try std.fmt.allocPrint(allocator, "{s}\x00{s}", .{ m.name, exp.name });
                try added_keys.append(allocator, key);
            }
        }

        for (added_keys.items) |k| {
            allocator.free(k);
        }

        return instances;
    }

    fn detectCycleDfs(
        self: *Linker,
        current: []const u8,
        mod_map: *const std.StringHashMap(NamedModule),
        visited: *std.StringHashMap(u8),
        depth: u32,
    ) !void {
        if (depth > 256) return error.CircularDependency;
        try visited.put(current, 1);

        const m = mod_map.get(current) orelse return;
        for (m.module.imports) |imp| {
            if (mod_map.get(imp.module)) |_| {
                const state = visited.get(imp.module).?;
                if (state == 1) {
                    return error.CircularDependency;
                } else if (state == 0) {
                    try self.detectCycleDfs(imp.module, mod_map, visited, depth + 1);
                }
            }
        }

        try visited.put(current, 2);
    }

    fn topologicalSortDfs(
        self: *Linker,
        current: []const u8,
        mod_map: *const std.StringHashMap(NamedModule),
        visited: *std.StringHashMap(u8),
        order: *std.ArrayList(NamedModule),
    ) !void {
        try visited.put(current, 1);

        const m = mod_map.get(current) orelse return;
        for (m.module.imports) |imp| {
            if (mod_map.get(imp.module)) |_| {
                if (visited.get(imp.module).? == 0) {
                    try self.topologicalSortDfs(imp.module, mod_map, visited, order);
                }
            }
        }

        try visited.put(current, 2);
        try order.append(self.allocator, m);
    }

    /// Hot-swapping of modules without downtime with heap state transfer.
    pub fn hotSwapModule(
        self: *Linker,
        allocator: std.mem.Allocator,
        store: *Store,
        module_name: []const u8,
        new_module: *const Module,
    ) !*Instance {
        store.safepoint_mgr.beginSafepoint(false);
        defer store.safepoint_mgr.endSafepoint();

        const old_instance = store.active_instance;

        const new_inst = try instantiate(allocator, store, new_module, self);

        // Heap state transfer (linear memory and globals) if previous instance exists
        if (old_instance) |old_inst| {
            if (old_inst.mem_addrs.len > 0 and new_inst.mem_addrs.len > 0) {
                const old_mem = &store.mems.items[old_inst.mem_addrs[0]];
                const new_mem = &store.mems.items[new_inst.mem_addrs[0]];
                const copy_size = @min(old_mem.data.len, new_mem.data.len);
                if (copy_size > 0) {
                    @memcpy(new_mem.data[0..copy_size], old_mem.data[0..copy_size]);
                }
            }
            const copy_globals = @min(old_inst.global_addrs.len, new_inst.global_addrs.len);
            for (0..copy_globals) |g_idx| {
                store.globals.items[new_inst.global_addrs[g_idx]].value = store.globals.items[old_inst.global_addrs[g_idx]].value;
            }
        }

        // Copies new exports and updates them atomically in the linker
        for (new_inst.exports) |exp| {
            const key = try std.fmt.allocPrint(self.allocator, "{s}\x00{s}", .{ module_name, exp.name });
            defer self.allocator.free(key);
            if (self.imports.fetchRemove(key)) |kv| {
                self.allocator.free(kv.key);
            }
            try self.define(module_name, exp.name, exp.value);
        }

        store.invalidateInlineCaches();
        return new_inst;
    }
};
