//! component/registry.zig — Component Model Registry
//!
//! Maintains a map of registered components by name and manages component
//! instances, enabling dependency resolution across WebAssembly modules
//! within the Component Model (WASI 0.2/0.3) context.
//!
//! Design:
//!   - `ComponentRegistry` is the central registration/lookup point
//!   - Components are identified by a unique UTF-8 name
//!   - Thread-safe: all mutation operations are protected by a Mutex

const std = @import("std");
const component_mod = @import("../component.zig");
const module_pkg = @import("../module.zig");
const model_mod = @import("model.zig");
const vm = @import("../vm.zig");
const Component = component_mod.Component;
const BlockingMutex = @import("../module.zig").BlockingMutex;

// --- RegistryEntry -----------------------------------------------------------

/// Immutable value snapshot returned safely across lock release.
pub const EntrySnapshot = struct {
    name: []const u8,
    version: ?[]const u8,
    module_count: usize,
    export_count: usize,

    pub fn deinit(self: EntrySnapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        if (self.version) |v| allocator.free(v);
    }
};

/// A registry entry containing the component and metadata.
pub const RegistryEntry = struct {
    allocator: std.mem.Allocator,
    /// Canonical name of the component (owned by registry).
    name: []const u8,
    /// The registered component.
    component: Component,
    /// Semantic version (e.g. "1.0.0"), optionally provided by register.
    version: ?[]const u8,

    pub fn deinit(self: *RegistryEntry) void {
        self.allocator.free(self.name);
        if (self.version) |v| self.allocator.free(v);
        self.component.deinit();
    }
};

// --- ComponentRegistry -------------------------------------------------------

/// Central registry for WASM components (Component Model).
pub const ComponentRegistry = struct {
    allocator: std.mem.Allocator,
    entries: std.StringHashMap(RegistryEntry),
    mutex: BlockingMutex,

    /// Initializes the registry.
    pub fn init(allocator: std.mem.Allocator) ComponentRegistry {
        return .{
            .allocator = allocator,
            .entries = std.StringHashMap(RegistryEntry).init(allocator),
            .mutex = .{},
        };
    }

    /// Frees all registry resources and registered components.
    pub fn deinit(self: *ComponentRegistry) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        var it = self.entries.valueIterator();
        while (it.next()) |entry| {
            entry.deinit();
        }
        self.entries.deinit();
    }

    /// Registers a component with a unique name.
    /// Returns `error.DuplicateComponent` if the name is already registered.
    pub fn register(
        self: *ComponentRegistry,
        name: []const u8,
        comp: Component,
        version: ?[]const u8,
    ) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.entries.contains(name)) return error.DuplicateComponent;

        const owned_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned_name);

        const owned_version: ?[]const u8 = if (version) |v|
            try self.allocator.dupe(u8, v)
        else
            null;
        errdefer if (owned_version) |v| self.allocator.free(v);

        try self.entries.put(owned_name, .{
            .allocator = self.allocator,
            .name = owned_name,
            .component = comp,
            .version = owned_version,
        });
    }

    /// Unregisters and returns a previously registered component.
    /// The caller is responsible for calling `entry.deinit()` after use.
    /// Returns `null` if the name is not found.
    pub fn unregister(self: *ComponentRegistry, name: []const u8) ?RegistryEntry {
        self.mutex.lock();
        defer self.mutex.unlock();

        if (self.entries.fetchRemove(name)) |kv| {
            return kv.value;
        }
        return null;
    }

    /// Looks up a component by name and returns an owned value snapshot.
    /// Safe under concurrent register/unregister/deinit. Caller must call `deinit(allocator)`.
    pub fn lookup(self: *ComponentRegistry, name: []const u8) !?EntrySnapshot {
        self.mutex.lock();
        defer self.mutex.unlock();

        const entry = self.entries.getPtr(name) orelse return null;
        const name_copy = try self.allocator.dupe(u8, entry.name);
        errdefer self.allocator.free(name_copy);
        const ver_copy = if (entry.version) |v| try self.allocator.dupe(u8, v) else null;
        return .{
            .name = name_copy,
            .version = ver_copy,
            .module_count = entry.component.modules.items.len,
            .export_count = entry.component.exports.items.len,
        };
    }

    /// Invokes `callback` under the registry lock if `name` is present.
    pub fn withEntry(
        self: *ComponentRegistry,
        name: []const u8,
        ctx: anytype,
        comptime callback: fn (@TypeOf(ctx), *const RegistryEntry) void,
    ) bool {
        self.mutex.lock();
        defer self.mutex.unlock();
        const entry = self.entries.getPtr(name) orelse return false;
        callback(ctx, entry);
        return true;
    }

    /// Returns true if the name is registered.
    pub fn contains(self: *ComponentRegistry, name: []const u8) bool {
        self.mutex.lock();
        defer self.mutex.unlock();

        return self.entries.contains(name);
    }

    /// Returns the number of registered components.
    pub fn count(self: *const ComponentRegistry) usize {
        const self_mut: *ComponentRegistry = @constCast(self);
        self_mut.mutex.lock();
        defer self_mut.mutex.unlock();
        return self_mut.entries.count();
    }

    /// Iterates over all registered components, calling `callback` for each one.
    /// The callback receives a const pointer to the `RegistryEntry`.
    /// WARNING: The registry remains locked during the entire iteration.
    pub fn forEach(
        self: *ComponentRegistry,
        comptime callback: fn (entry: *const RegistryEntry) void,
    ) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        var it = self.entries.valueIterator();
        while (it.next()) |entry| {
            callback(entry);
        }
    }

    /// Runs inter-module LLVM LTO over all core modules nested in a registered component.
    pub fn optimizeNestedModulesLto(
        self: *ComponentRegistry,
        component_name: []const u8,
        engine: anytype,
    ) !void {
        return self.compileComponentLto(component_name, engine, null, null, false);
    }

    /// Links all core WebAssembly modules inside `component_name` via LLVM LTO and optionally emits a binary.
    pub fn compileComponentLto(
        self: *ComponentRegistry,
        component_name: []const u8,
        engine: anytype,
        output_path: ?[]const u8,
        secret_key: ?[64]u8,
        emit_shared: bool,
    ) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const entry = self.entries.getPtr(component_name) orelse return error.ComponentNotFound;
        var mod_ptrs: std.ArrayListUnmanaged(*const module_pkg.Module) = .empty;
        defer mod_ptrs.deinit(self.allocator);

        for (entry.component.modules.items) |m| {
            try mod_ptrs.append(self.allocator, m);
        }
        try engine.optimizeComponentLtoToFile(mod_ptrs.items, output_path, secret_key, emit_shared);
    }

    /// Links all core WebAssembly modules across every registered component via LLVM LTO.
    pub fn compileAllComponentsLto(
        self: *ComponentRegistry,
        engine: anytype,
        output_path: ?[]const u8,
        secret_key: ?[64]u8,
        emit_shared: bool,
    ) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        var mod_ptrs: std.ArrayListUnmanaged(*const module_pkg.Module) = .empty;
        defer mod_ptrs.deinit(self.allocator);

        var it = self.entries.valueIterator();
        while (it.next()) |entry| {
            for (entry.component.modules.items) |m| {
                try mod_ptrs.append(self.allocator, m);
            }
        }
        try engine.optimizeComponentLtoToFile(mod_ptrs.items, output_path, secret_key, emit_shared);
    }

    /// Instantiates a registered component into a `ComponentInstance` wired to `CanonicalAbiJit`.
    pub fn instantiateComponent(
        self: *ComponentRegistry,
        component_name: []const u8,
        allocator: std.mem.Allocator,
        store: *vm.Store,
        linker: *vm.Linker,
    ) !model_mod.ComponentInstance {
        self.mutex.lock();
        defer self.mutex.unlock();

        const entry = self.entries.getPtr(component_name) orelse return error.ComponentNotFound;
        return try model_mod.ComponentInstance.initFromComponent(allocator, store, &entry.component, linker);
    }
};

// Global Singleton (Optional)

var global_registry_instance: ?ComponentRegistry = null;
var global_registry_mutex: BlockingMutex = .{};

/// Returns or initializes the global registry.
pub fn globalRegistry(allocator: std.mem.Allocator) *ComponentRegistry {
    global_registry_mutex.lock();
    defer global_registry_mutex.unlock();

    if (global_registry_instance == null) {
        global_registry_instance = ComponentRegistry.init(allocator);
    }
    return &global_registry_instance.?;
}

/// Deinitializes and clears the global registry. Call only at shutdown.
pub fn deinitGlobal() void {
    global_registry_mutex.lock();
    defer global_registry_mutex.unlock();

    if (global_registry_instance) |*reg| {
        reg.deinit();
        global_registry_instance = null;
    }
}

// --- Tests ------------------------------------------------------------------

test "ComponentRegistry: register and lookup" {
    const allocator = std.testing.allocator;
    var reg = ComponentRegistry.init(allocator);
    defer reg.deinit();

    try std.testing.expect(!reg.contains("test"));
    try std.testing.expectEqual(@as(usize, 0), reg.count());

    const comp = Component.init(allocator);
    try reg.register("test", comp, "1.0.0");

    try std.testing.expect(reg.contains("test"));
    try std.testing.expectEqual(@as(usize, 1), reg.count());

    const entry = try reg.lookup("test");
    try std.testing.expect(entry != null);
    defer entry.?.deinit(allocator);
    try std.testing.expectEqualStrings("test", entry.?.name);
    try std.testing.expectEqualStrings("1.0.0", entry.?.version.?);
}

test "ComponentRegistry: duplicate register returns error" {
    const allocator = std.testing.allocator;
    var reg = ComponentRegistry.init(allocator);
    defer reg.deinit();

    const comp1 = Component.init(allocator);
    try reg.register("dup", comp1, null);

    const comp2 = Component.init(allocator);
    var comp2_mut = comp2;
    defer comp2_mut.deinit();

    try std.testing.expectError(error.DuplicateComponent, reg.register("dup", comp2, null));
}

test "ComponentRegistry: unregister returns entry" {
    const allocator = std.testing.allocator;
    var reg = ComponentRegistry.init(allocator);
    defer reg.deinit();

    const comp = Component.init(allocator);
    try reg.register("removeme", comp, null);

    var removed = reg.unregister("removeme");
    try std.testing.expect(removed != null);
    removed.?.deinit();

    try std.testing.expect(!reg.contains("removeme"));
    try std.testing.expect(reg.unregister("ghost") == null);
}

test "ComponentRegistry: lookup returns null for nonexistent name" {
    const allocator = std.testing.allocator;
    var reg = ComponentRegistry.init(allocator);
    defer reg.deinit();

    try std.testing.expect((try reg.lookup("nonexistent")) == null);
}
