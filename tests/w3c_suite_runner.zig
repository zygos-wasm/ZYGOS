const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const errors = zygos.errors;
const Value = types.Value;

const values = @import("w3c_spec_values.zig");
const driver = @import("w3c_manifest_driver.zig");

const SpecValue = values.SpecValue;
const compareValues = values.compareValues;
const toRuntimeValue = values.toRuntimeValue;

pub const ActionKind = enum {
    invoke,
    get,
};

pub const Action = struct {
    kind: ActionKind,
    module_name: ?[]const u8 = null,
    field: []const u8,
    args: []const SpecValue,
};

pub const CommandKind = enum {
    module,
    action,
    assert_return,
    assert_trap,
    assert_exhaustion,
    assert_malformed,
    assert_invalid,
    assert_unlinkable,
    assert_uninstantiable,
    register,
};

pub const Command = struct {
    kind: CommandKind,
    filename: ?[]const u8 = null,
    text: ?[]const u8 = null,
    module_bytes: ?[]const u8 = null,
    action: ?Action = null,
    expected: []const SpecValue = &.{},
    expected_trap: ?[]const u8 = null,
    register_name: ?[]const u8 = null,
};

pub const W3CSuiteRunner = struct {
    allocator: std.mem.Allocator,
    store: vm.Store,
    linker: vm.Linker,
    current_instance: ?*vm.Instance = null,
    current_module: ?vm.Module = null,
    registered_modules: std.StringHashMap(*vm.Instance),
    /// Named module definitions from `module_definition` commands, kept as
    /// raw wasm bytes so a later `module_instance` can instantiate them.
    module_definitions: std.StringHashMap(ModuleDefinition),
    manifest_modules: std.ArrayList(*vm.Module) = .empty,
    manifest_instances: std.ArrayList(*vm.Instance) = .empty,
    passed_assertions: usize = 0,
    failed_assertions: usize = 0,
    skipped_assertions: usize = 0,
    skipped_text_or_missing_wasm: usize = 0,
    skipped_uninstantiated_target: usize = 0,
    skipped_unsupported_values: usize = 0,
    unparsed_manifests: usize = 0,
    module_failures: usize = 0,
    /// Identities of the modules counted in `module_failures`, in the
    /// order they first failed. The suite gate compares these against the
    /// named known-failure list; identities accumulate across manifests
    /// for the whole run and are released in `deinit`.
    failed_module_names: std.ArrayList([]const u8) = .empty,
    /// Set when a counted module failure could not record its identity
    /// because the recording allocation failed. The gate reads this flag:
    /// a record known to be incomplete must never pass as a complete one.
    module_failure_identity_lost: bool = false,
    module_ready: bool = false,
    spectest_ready: bool = false,
    spectest_table_addr: ?u32 = null,
    spectest_mem_addr: ?u32 = null,

    /// A stored `module_definition`: the raw wasm bytes plus the file the
    /// definition was read from, so a later instantiation failure can be
    /// recorded under the identity of the module that actually failed.
    const ModuleDefinition = struct {
        bytes: []const u8,
        source_file: []const u8,
    };

    pub fn init(allocator: std.mem.Allocator) W3CSuiteRunner {
        var store = vm.Store.init(allocator);
        store.constant_time = false;
        return .{
            .allocator = allocator,
            .store = store,
            .linker = vm.Linker.init(allocator),
            .registered_modules = std.StringHashMap(*vm.Instance).init(allocator),
            .module_definitions = std.StringHashMap(ModuleDefinition).init(allocator),
        };
    }

    pub fn clearManifestState(self: *W3CSuiteRunner) void {
        var i: usize = self.manifest_instances.items.len;
        while (i > 0) {
            i -= 1;
            self.manifest_instances.items[i].deinit();
        }
        self.manifest_instances.clearRetainingCapacity();

        var m: usize = self.manifest_modules.items.len;
        while (m > 0) {
            m -= 1;
            const mod_ptr = self.manifest_modules.items[m];
            mod_ptr.deinit();
            self.allocator.destroy(mod_ptr);
        }
        self.manifest_modules.clearRetainingCapacity();

        var it = self.registered_modules.iterator();
        while (it.next()) |kv| {
            self.allocator.free(kv.key_ptr.*);
        }
        self.registered_modules.clearRetainingCapacity();

        var dit = self.module_definitions.iterator();
        while (dit.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.bytes);
            self.allocator.free(entry.value_ptr.source_file);
        }
        self.module_definitions.clearRetainingCapacity();
        self.current_instance = null;
        if (self.current_module) |*mod| {
            mod.deinit();
            self.current_module = null;
        }
        self.linker.reset();
        self.spectest_ready = false;
        self.spectest_table_addr = null;
        self.spectest_mem_addr = null;
        self.module_ready = false;
    }

    pub fn deinit(self: *W3CSuiteRunner) void {
        self.clearManifestState();
        self.manifest_instances.deinit(self.allocator);
        self.manifest_modules.deinit(self.allocator);
        if (self.current_instance) |inst| {
            inst.deinit();
            self.current_instance = null;
        }
        self.registered_modules.deinit();
        self.module_definitions.deinit();
        for (self.failed_module_names.items) |name| self.allocator.free(name);
        self.failed_module_names.deinit(self.allocator);
        self.linker.deinit();
        self.store.deinit();
    }

    fn spectestNop(_: ?*anyopaque, _: std.mem.Allocator, _: *vm.Store, _: []const Value, _: []Value) errors.WasmError!void {}

    /// Registers the `spectest` host module required by the official W3C test suite.
    pub fn defineSpectest(self: *W3CSuiteRunner) !void {
        const V = types.ValType;
        const FuncShape = struct { name: []const u8, params: []const V };
        const funcs = [_]FuncShape{
            .{ .name = "print", .params = &.{} },
            .{ .name = "print_i32", .params = &.{.i32} },
            .{ .name = "print_i64", .params = &.{.i64} },
            .{ .name = "print_f32", .params = &.{.f32} },
            .{ .name = "print_f64", .params = &.{.f64} },
            .{ .name = "print_i32_f32", .params = &.{ .i32, .f32 } },
            .{ .name = "print_f64_f64", .params = &.{ .f64, .f64 } },
        };
        for (funcs) |f| {
            const addr = try vm.createHostFunction(self.allocator, &self.store, .{ .params = f.params, .results = &.{} }, spectestNop, null);
            try self.linker.define("spectest", f.name, .{ .func = addr });
        }

        const globals = [_]struct { name: []const u8, value: Value }{
            .{ .name = "global_i32", .value = .{ .i32 = 666 } },
            .{ .name = "global_i64", .value = .{ .i64 = 666 } },
            .{ .name = "global_f32", .value = .{ .f32 = 666.6 } },
            .{ .name = "global_f64", .value = .{ .f64 = 666.6 } },
        };
        for (globals) |g| {
            const addr: u32 = @intCast(self.store.globals.items.len);
            try self.store.globals.append(self.allocator, vm.GlobalInstance.init(g.value, false));
            try self.linker.define("spectest", g.name, .{ .global = addr });
        }

        const table_addr: u32 = @intCast(self.store.tables.items.len);
        try self.store.tables.append(self.allocator, try vm.TableInstance.init(self.allocator, .funcref, .{ .min = 10, .max = 20 }));
        try self.linker.define("spectest", "table", .{ .table = table_addr });
        self.spectest_table_addr = table_addr;

        const mem_addr: u32 = @intCast(self.store.mems.items.len);
        try self.store.mems.append(self.allocator, try vm.MemoryInstance.init(self.allocator, .{ .min = 1, .max = 2 }));
        try self.linker.define("spectest", "memory", .{ .memory = mem_addr });
        self.spectest_mem_addr = mem_addr;
    }

    pub fn loadAndInstantiateWasmNamed(self: *W3CSuiteRunner, wasm_bytes: []const u8, mod_name: ?[]const u8) !void {
        if (!self.spectest_ready) {
            try self.defineSpectest();
            self.spectest_ready = true;
        }

        const mod_ptr = try self.allocator.create(vm.Module);
        var mod_inited = false;
        errdefer {
            if (mod_inited) mod_ptr.deinit();
            self.allocator.destroy(mod_ptr);
        }

        self.store.fuel = 10_000_000;
        mod_ptr.* = try zygos.parseAndValidate(self.allocator, wasm_bytes);
        mod_inited = true;

        const inst_ptr = try vm.instantiate(self.allocator, &self.store, mod_ptr, &self.linker);
        errdefer inst_ptr.deinit();

        try self.manifest_modules.append(self.allocator, mod_ptr);
        try self.manifest_instances.append(self.allocator, inst_ptr);
        self.current_instance = inst_ptr;

        if (mod_name) |name| {
            const dup_name = try self.allocator.dupe(u8, name);
            errdefer self.allocator.free(dup_name);
            if (self.registered_modules.fetchRemove(dup_name)) |old| {
                self.allocator.free(old.key);
            }
            try self.registered_modules.put(dup_name, inst_ptr);
        }
    }

    pub fn loadAndInstantiateWasm(self: *W3CSuiteRunner, wasm_bytes: []const u8) !void {
        return self.loadAndInstantiateWasmNamed(wasm_bytes, null);
    }

    pub fn executeCommand(self: *W3CSuiteRunner, cmd: Command) !bool {
        switch (cmd.kind) {
            .module => {
                if (cmd.module_bytes) |bytes| {
                    try self.loadAndInstantiateWasm(bytes);
                }
                return true;
            },
            .action => {
                if (cmd.action) |act| {
                    _ = try self.invokeAction(act);
                }
                return true;
            },
            .assert_return => {
                const act = cmd.action orelse return error.InvalidSpecCommand;
                const actual_results = try self.invokeAction(act);
                defer self.allocator.free(actual_results);

                if (actual_results.len != cmd.expected.len) {
                    self.failed_assertions += 1;
                    return false;
                }

                for (actual_results, cmd.expected) |act_val, exp_val| {
                    if (!compareValues(act_val, exp_val)) {
                        self.failed_assertions += 1;
                        return false;
                    }
                }
                self.passed_assertions += 1;
                return true;
            },
            .assert_trap => {
                const act = cmd.action orelse return error.InvalidSpecCommand;
                const res = self.invokeAction(act);
                if (res) |val| {
                    self.allocator.free(val);
                    self.failed_assertions += 1;
                    return false;
                } else |_| {
                    self.passed_assertions += 1;
                    return true;
                }
            },
            .assert_exhaustion => {
                const act = cmd.action orelse return error.InvalidSpecCommand;
                const res = self.invokeAction(act);
                if (res) |val| {
                    self.allocator.free(val);
                    self.failed_assertions += 1;
                    return false;
                } else |err| {
                    if (err == error.CallStackOverflow or err == error.DepthLimitExceeded or err == error.OutOfFuel) {
                        self.passed_assertions += 1;
                        return true;
                    }
                    self.failed_assertions += 1;
                    return false;
                }
            },
            .assert_invalid, .assert_malformed => {
                if (cmd.module_bytes) |bytes| {
                    var mod = zygos.parseAndValidate(self.allocator, bytes) catch {
                        self.passed_assertions += 1;
                        return true;
                    };
                    mod.deinit();
                    self.failed_assertions += 1;
                    return false;
                }
                self.passed_assertions += 1;
                return true;
            },
            .assert_unlinkable, .assert_uninstantiable => {
                if (cmd.module_bytes) |bytes| {
                    const mod_ptr = try self.allocator.create(vm.Module);
                    var mod_inited = false;
                    var mod_kept = false;
                    errdefer {
                        if (!mod_kept) {
                            if (mod_inited) mod_ptr.deinit();
                            self.allocator.destroy(mod_ptr);
                        }
                    }
                    mod_ptr.* = zygos.parseAndValidate(self.allocator, bytes) catch {
                        self.allocator.destroy(mod_ptr);
                        self.passed_assertions += 1;
                        return true;
                    };
                    mod_inited = true;

                    self.store.fuel = 10_000_000;
                    const inst = vm.instantiate(self.allocator, &self.store, mod_ptr, &self.linker) catch {
                        try self.manifest_modules.append(self.allocator, mod_ptr);
                        mod_kept = true;
                        self.passed_assertions += 1;
                        return true;
                    };
                    var mutable_inst = inst;
                    mutable_inst.deinit();
                    mod_ptr.deinit();
                    self.allocator.destroy(mod_ptr);
                    self.failed_assertions += 1;
                    return false;
                }
                self.passed_assertions += 1;
                return true;
            },
            .register => {
                if (cmd.register_name) |reg_name| {
                    const inst_opt = if (cmd.text) |src_name| self.registered_modules.get(src_name) else self.current_instance;
                    if (inst_opt) |inst| {
                        for (inst.exports) |exp| {
                            try self.linker.defineOrReplace(reg_name, exp.name, exp.value);
                        }
                    }
                }
                return true;
            },
        }
    }

    fn invokeAction(self: *W3CSuiteRunner, act: Action) ![]Value {
        const inst = if (act.module_name) |m|
            (self.registered_modules.get(m) orelse return error.NoModuleInstance)
        else
            (self.current_instance orelse return error.NoModuleInstance);

        const args = try self.allocator.alloc(Value, act.args.len);
        defer self.allocator.free(args);

        for (act.args, 0..) |spec_arg, idx| {
            args[idx] = toRuntimeValue(spec_arg);
        }

        switch (act.kind) {
            .invoke => {
                self.store.fuel = 10_000_000;
                return try inst.invokeFunctionName(self.allocator, &self.store, act.field, args);
            },
            .get => {
                for (inst.exports) |exp| {
                    if (std.mem.eql(u8, exp.name, act.field)) {
                        switch (exp.value) {
                            .global => |g_addr| {
                                const glob = self.store.globals.items[g_addr];
                                const res = try self.allocator.alloc(Value, 1);
                                res[0] = glob.value;
                                return res;
                            },
                            else => return error.ExportIsNotGlobal,
                        }
                    }
                }
                return error.ExportNotFound;
            },
        }
    }

    pub const JsonValueSpec = values.JsonValueSpec;
    pub const JsonActionSpec = values.JsonActionSpec;
    pub const JsonCommandSpec = values.JsonCommandSpec;
    pub const JsonSpecManifest = values.JsonSpecManifest;
    pub const parseJsonSpecValue = values.parseJsonSpecValue;

    /// Counts a module load/instantiate failure and records the identity
    /// of the module that failed. Every `module_failures` increment in
    /// this runner goes through here, so a counted failure carries its
    /// identity into the suite gate; identities are deduplicated. The
    /// recording itself allocates (the identity copy and the list
    /// append); if either allocation fails, the identity is lost and
    /// `module_failure_identity_lost` is set instead, so the gate fails
    /// on the incomplete record rather than passing it in silence.
    pub fn recordModuleFailure(self: *W3CSuiteRunner, identity: []const u8) void {
        self.module_failures += 1;
        for (self.failed_module_names.items) |existing| {
            if (std.mem.eql(u8, existing, identity)) return;
        }
        const dup = self.allocator.dupe(u8, identity) catch {
            self.module_failure_identity_lost = true;
            return;
        };
        self.failed_module_names.append(self.allocator, dup) catch {
            self.allocator.free(dup);
            self.module_failure_identity_lost = true;
        };
    }

    /// The module-failure gate: returns true only when the failure
    /// record is complete and every recorded module failure is on the
    /// named known-failure list. The comparison is by module identity,
    /// never by total, so a new regression cannot hide behind a familiar
    /// count. Each unlisted failure is printed.
    pub fn moduleFailureGateOk(self: *W3CSuiteRunner, known: []const []const u8) bool {
        var ok = true;
        if (self.module_failure_identity_lost) {
            std.debug.print("  [w3c] module failure identity lost to an allocation failure; the failure record is incomplete\n", .{});
            ok = false;
        }
        for (self.failed_module_names.items) |name| {
            var listed = false;
            for (known) |entry| {
                if (std.mem.eql(u8, name, entry)) {
                    listed = true;
                    break;
                }
            }
            if (!listed) {
                std.debug.print("  [w3c] module failure outside the known list: {s}\n", .{name});
                ok = false;
            }
        }
        return ok;
    }

    pub fn runSpecManifestFile(self: *W3CSuiteRunner, json_path: []const u8) !usize {
        return driver.runSpecManifestFile(self, json_path);
    }

    pub fn runDirectorySpecFiles(self: *W3CSuiteRunner, dir_path: []const u8) !usize {
        return driver.runDirectorySpecFiles(self, dir_path);
    }
};
