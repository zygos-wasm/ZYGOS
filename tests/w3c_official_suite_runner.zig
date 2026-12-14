const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const errors = zygos.errors;
const Value = types.Value;

pub const std_options_debug_threaded_io: ?*std.Io.Threaded = std.Io.Threaded.global_single_threaded;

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

pub const SpecNanKind = enum {
    canonical,
    arithmetic,
};

pub const SpecValue = union(enum) {
    i32: i32,
    i64: i64,
    f32: union(enum) {
        val: f32,
        nan: SpecNanKind,
    },
    f64: union(enum) {
        val: f64,
        nan: SpecNanKind,
    },
    v128: u128,
    null_ref: types.RefType,
    func_ref: ?u32,
    extern_ref: ?u32,
    /// Spec JSON assertion pattern for `(ref.null)`: a null reference of
    /// any kind. The JSON form carries neither a value nor a heap type.
    any_null_ref: void,
    /// Spec JSON assertion pattern for `(ref.func)`: any non-null function
    /// reference. The concrete function cannot be named across instances,
    /// so the JSON form carries no value.
    any_func_ref: void,
    /// What `{"type": "exnref", "value": "null"}`, a valued
    /// `{"type": "nullexnref", "value": "null"}` and a bare
    /// `{"type": "nullexnref"}` all denote: the null of the exception
    /// hierarchy. Exception references are represented at runtime as a
    /// null `anyref` value, so comparisons go through that form.
    any_exn_ref: void,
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

    fn clearManifestState(self: *W3CSuiteRunner) void {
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
    fn defineSpectest(self: *W3CSuiteRunner) !void {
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

    pub const JsonValueSpec = struct {
        type: []const u8,
        lane_type: ?[]const u8 = null,
        value: ?std.json.Value = null,
    };

    pub const JsonActionSpec = struct {
        type: []const u8,
        field: ?[]const u8 = null,
        module: ?[]const u8 = null,
        args: ?[]const JsonValueSpec = null,
    };

    pub const JsonCommandSpec = struct {
        type: []const u8,
        line: ?u32 = null,
        name: ?[]const u8 = null,
        filename: ?[]const u8 = null,
        module_type: ?[]const u8 = null,
        text: ?[]const u8 = null,
        as: ?[]const u8 = null,
        module: ?[]const u8 = null,
        instance: ?[]const u8 = null,
        action: ?JsonActionSpec = null,
        expected: ?[]const JsonValueSpec = null,
    };

    pub const JsonSpecManifest = struct {
        source_filename: ?[]const u8 = null,
        commands: []const JsonCommandSpec = &.{},
    };

    pub fn parseJsonSpecValue(spec: JsonValueSpec) !SpecValue {
        const vstr: ?[]const u8 = if (spec.value) |v| (if (v == .string) v.string else null) else null;
        if (std.mem.eql(u8, spec.type, "i32")) {
            const str = vstr orelse return error.MissingValue;
            if (std.mem.startsWith(u8, str, "-")) {
                const v = try std.fmt.parseInt(i32, str, 10);
                return SpecValue{ .i32 = v };
            }
            if (std.mem.startsWith(u8, str, "0x")) {
                const v = try std.fmt.parseInt(u32, str[2..], 16);
                return SpecValue{ .i32 = @bitCast(v) };
            }
            const v = try std.fmt.parseInt(u32, str, 10);
            return SpecValue{ .i32 = @bitCast(v) };
        } else if (std.mem.eql(u8, spec.type, "i64")) {
            const str = vstr orelse return error.MissingValue;
            if (std.mem.startsWith(u8, str, "-")) {
                const v = try std.fmt.parseInt(i64, str, 10);
                return SpecValue{ .i64 = v };
            }
            if (std.mem.startsWith(u8, str, "0x")) {
                const v = try std.fmt.parseInt(u64, str[2..], 16);
                return SpecValue{ .i64 = @bitCast(v) };
            }
            const v = try std.fmt.parseInt(u64, str, 10);
            return SpecValue{ .i64 = @bitCast(v) };
        } else if (std.mem.eql(u8, spec.type, "f32")) {
            const str = vstr orelse return error.MissingValue;
            if (std.mem.eql(u8, str, "nan:canonical")) {
                return SpecValue{ .f32 = .{ .nan = .canonical } };
            }
            if (std.mem.eql(u8, str, "nan:arithmetic")) {
                return SpecValue{ .f32 = .{ .nan = .arithmetic } };
            }
            if (std.mem.startsWith(u8, str, "0x")) {
                const bits = try std.fmt.parseInt(u32, str[2..], 16);
                return SpecValue{ .f32 = .{ .val = @bitCast(bits) } };
            }
            if (std.fmt.parseInt(u32, str, 10)) |bits| {
                return SpecValue{ .f32 = .{ .val = @bitCast(bits) } };
            } else |_| {
                const v = try std.fmt.parseFloat(f32, str);
                return SpecValue{ .f32 = .{ .val = v } };
            }
        } else if (std.mem.eql(u8, spec.type, "f64")) {
            const str = vstr orelse return error.MissingValue;
            if (std.mem.eql(u8, str, "nan:canonical")) {
                return SpecValue{ .f64 = .{ .nan = .canonical } };
            }
            if (std.mem.eql(u8, str, "nan:arithmetic")) {
                return SpecValue{ .f64 = .{ .nan = .arithmetic } };
            }
            if (std.mem.startsWith(u8, str, "0x")) {
                const bits = try std.fmt.parseInt(u64, str[2..], 16);
                return SpecValue{ .f64 = .{ .val = @bitCast(bits) } };
            }
            if (std.fmt.parseInt(u64, str, 10)) |bits| {
                return SpecValue{ .f64 = .{ .val = @bitCast(bits) } };
            } else |_| {
                const v = try std.fmt.parseFloat(f64, str);
                return SpecValue{ .f64 = .{ .val = v } };
            }
        } else if (std.mem.eql(u8, spec.type, "v128")) {
            const lanes = if (spec.value) |v| (if (v == .array) v.array.items else return error.MissingValue) else return error.MissingValue;
            const lane_name = spec.lane_type orelse return error.MissingValue;
            const lane_bits: u8 = if (std.mem.eql(u8, lane_name, "i8"))
                8
            else if (std.mem.eql(u8, lane_name, "i16"))
                16
            else if (std.mem.eql(u8, lane_name, "i32") or std.mem.eql(u8, lane_name, "f32"))
                32
            else if (std.mem.eql(u8, lane_name, "i64") or std.mem.eql(u8, lane_name, "f64"))
                64
            else
                return error.UnsupportedType;
            if (lanes.len * lane_bits != 128) return error.UnsupportedType;
            var packed_value: u128 = 0;
            for (lanes, 0..) |item, idx| {
                if (item != .string) return error.UnsupportedType;
                if (std.mem.startsWith(u8, item.string, "nan:")) return error.UnsupportedType;
                const lane_val = try std.fmt.parseInt(u64, item.string, 10);
                if (lane_bits < 64 and (lane_val >> @intCast(lane_bits)) != 0) return error.UnsupportedType;
                packed_value |= @as(u128, lane_val) << @intCast(idx * lane_bits);
            }
            return SpecValue{ .v128 = packed_value };
        } else if (std.mem.eql(u8, spec.type, "refnull")) {
            // The `(ref.null)` assertion pattern: a null reference of any
            // kind. The JSON form names no heap type; a value, when one is
            // present at all, can only be "null".
            if (vstr) |str| {
                if (!std.mem.eql(u8, str, "null")) return error.UnsupportedType;
            }
            return SpecValue{ .any_null_ref = {} };
        } else if (std.mem.eql(u8, spec.type, "exnref")) {
            // `exnref` has no bare pattern in the spec JSON: the value is
            // always present, and "null" is the only representable one --
            // the runner has no host exception references to hand out.
            const str = vstr orelse return error.MissingValue;
            if (!std.mem.eql(u8, str, "null")) return error.UnsupportedType;
            return SpecValue{ .any_exn_ref = {} };
        } else if (std.mem.eql(u8, spec.type, "nullexnref")) {
            // Bare `nullexnref` is the `(ref.null exn)` pattern; with a
            // value present it must be "null", like `refnull` above.
            if (vstr) |str| {
                if (!std.mem.eql(u8, str, "null")) return error.UnsupportedType;
            }
            return SpecValue{ .any_exn_ref = {} };
        } else if (std.mem.eql(u8, spec.type, "externref")) {
            const str = vstr orelse return error.MissingValue;
            if (std.mem.eql(u8, str, "null")) {
                return SpecValue{ .null_ref = .externref };
            }
            if (std.fmt.parseInt(u32, str, 10)) |val| {
                return SpecValue{ .extern_ref = val };
            } else |_| {
                return SpecValue{ .null_ref = .externref };
            }
        } else if (std.mem.eql(u8, spec.type, "funcref")) {
            // No value at all is the `(ref.func)` assertion pattern: any
            // non-null function reference.
            const str = vstr orelse return SpecValue{ .any_func_ref = {} };
            if (std.mem.eql(u8, str, "null")) {
                return SpecValue{ .null_ref = .funcref };
            }
            if (std.fmt.parseInt(u32, str, 10)) |val| {
                return SpecValue{ .func_ref = val };
            } else |_| {
                return SpecValue{ .null_ref = .funcref };
            }
        }
        return error.UnsupportedType;
    }

    fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
        const io = std.Io.Threaded.global_single_threaded.io();
        const cwd = std.Io.Dir.cwd();
        return cwd.readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024)) catch return error.FileNotFound;
    }

    fn collectValues(self: *W3CSuiteRunner, specs: ?[]const JsonValueSpec, out: *std.ArrayList(SpecValue)) bool {
        const items = specs orelse return true;
        for (items) |item| {
            const v = parseJsonSpecValue(item) catch return false;
            out.append(self.allocator, v) catch return false;
        }
        return true;
    }

    fn recordAssertion(self: *W3CSuiteRunner, cmd: Command, tag: []const u8, line: ?u32) void {
        const passed_before = self.passed_assertions;
        const failed_before = self.failed_assertions;
        _ = self.executeCommand(cmd) catch {
            if (self.passed_assertions == passed_before and self.failed_assertions == failed_before) {
                self.failed_assertions += 1;
            }
        };
        if (self.failed_assertions > failed_before) {
            std.debug.print("    [FAIL] {s}:{?d} ({s})\n", .{ tag, line, @tagName(cmd.kind) });
        }
    }

    /// Counts a module load/instantiate failure and records the identity
    /// of the module that failed. Every `module_failures` increment in
    /// this runner goes through here, so a counted failure always carries
    /// its identity into the suite gate; identities are deduplicated.
    fn recordModuleFailure(self: *W3CSuiteRunner, identity: []const u8) void {
        self.module_failures += 1;
        for (self.failed_module_names.items) |existing| {
            if (std.mem.eql(u8, existing, identity)) return;
        }
        const dup = self.allocator.dupe(u8, identity) catch return;
        self.failed_module_names.append(self.allocator, dup) catch {
            self.allocator.free(dup);
        };
    }

    /// The module-failure gate: returns true only when every recorded
    /// module failure is on the named known-failure list. The comparison
    /// is by module identity, never by total, so a new regression cannot
    /// hide behind a familiar count. Each unlisted failure is printed.
    fn moduleFailureGateOk(self: *W3CSuiteRunner, known: []const []const u8) bool {
        var ok = true;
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

    fn loadManifestModule(self: *W3CSuiteRunner, dir_path: []const u8, fname: []const u8, mod_name: ?[]const u8) !void {
        self.module_ready = false;
        const wasm_path = try std.fs.path.join(self.allocator, &.{ dir_path, fname });
        defer self.allocator.free(wasm_path);
        const wasm_bytes = readFileAlloc(self.allocator, wasm_path) catch {
            self.recordModuleFailure(fname);
            return;
        };
        defer self.allocator.free(wasm_bytes);
        if (self.loadAndInstantiateWasmNamed(wasm_bytes, mod_name)) |_| {
            self.module_ready = true;
        } else |err| {
            std.debug.print("  [w3c] module {s}: {s}\n", .{ fname, @errorName(err) });
            self.recordModuleFailure(fname);
        }
    }

    /// Handles a `module_definition` command. The module is parsed and
    /// validated immediately, so an invalid definition is reported and
    /// counted where it is written; a named definition keeps its wasm bytes
    /// so a later `module_instance` command can instantiate it.
    fn loadManifestDefinition(self: *W3CSuiteRunner, dir_path: []const u8, fname: []const u8, def_name: ?[]const u8) !void {
        const wasm_path = try std.fs.path.join(self.allocator, &.{ dir_path, fname });
        defer self.allocator.free(wasm_path);
        const wasm_bytes = readFileAlloc(self.allocator, wasm_path) catch {
            self.recordModuleFailure(fname);
            return;
        };
        var stored = false;
        defer if (!stored) self.allocator.free(wasm_bytes);
        var mod = zygos.parseAndValidate(self.allocator, wasm_bytes) catch |err| {
            std.debug.print("  [w3c] module {s}: {s}\n", .{ fname, @errorName(err) });
            self.recordModuleFailure(fname);
            return;
        };
        mod.deinit();
        const name = def_name orelse return;
        const dup_name = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(dup_name);
        const dup_file = try self.allocator.dupe(u8, fname);
        errdefer self.allocator.free(dup_file);
        if (self.module_definitions.fetchRemove(dup_name)) |old| {
            self.allocator.free(old.key);
            self.allocator.free(old.value.bytes);
            self.allocator.free(old.value.source_file);
        }
        try self.module_definitions.put(dup_name, .{ .bytes = wasm_bytes, .source_file = dup_file });
        stored = true;
    }

    /// Handles a `module_instance` command: instantiates a definition stored
    /// by an earlier `module_definition` and binds the resulting instance to
    /// the given instance name, so `register` commands and named actions can
    /// resolve it. A definition that fails to instantiate is reported and
    /// counted exactly like a plain module load failure; the failure is
    /// never silently swallowed.
    fn instantiateManifestDefinition(self: *W3CSuiteRunner, def_name: []const u8, inst_name: ?[]const u8) !void {
        self.module_ready = false;
        const definition = self.module_definitions.get(def_name) orelse {
            std.debug.print("  [w3c] module instance of unknown definition {s}\n", .{def_name});
            self.recordModuleFailure(def_name);
            return;
        };
        _ = self.loadAndInstantiateWasmNamed(definition.bytes, inst_name) catch |err| {
            std.debug.print("  [w3c] module instance {s} of definition {s}: {s}\n", .{ inst_name orelse "(unnamed)", def_name, @errorName(err) });
            self.recordModuleFailure(definition.source_file);
            return;
        };
        self.module_ready = true;
    }

    pub fn runSpecManifestFile(self: *W3CSuiteRunner, json_path: []const u8) !usize {
        const content = readFileAlloc(self.allocator, json_path) catch {
            self.unparsed_manifests += 1;
            return 0;
        };
        defer self.allocator.free(content);

        const parsed = std.json.parseFromSlice(JsonSpecManifest, self.allocator, content, .{ .ignore_unknown_fields = true }) catch {
            self.unparsed_manifests += 1;
            return 0;
        };
        defer parsed.deinit();

        const dir_path = std.fs.path.dirname(json_path) orelse ".";
        const before = self.passed_assertions + self.failed_assertions;
        defer self.clearManifestState();
        self.module_ready = false;
        if (!self.spectest_ready) {
            try self.defineSpectest();
            self.spectest_ready = true;
        }

        for (parsed.value.commands) |jcmd| {
            const ctype = jcmd.type;
            if (std.mem.eql(u8, ctype, "module")) {
                if (jcmd.filename) |fname| {
                    if (std.mem.endsWith(u8, fname, ".wasm")) {
                        try self.loadManifestModule(dir_path, fname, jcmd.name);
                    } else {
                        self.module_ready = false;
                    }
                }
                continue;
            }

            if (std.mem.eql(u8, ctype, "module_definition")) {
                if (jcmd.filename) |fname| {
                    if (std.mem.endsWith(u8, fname, ".wasm")) {
                        try self.loadManifestDefinition(dir_path, fname, jcmd.name);
                    }
                }
                continue;
            }

            if (std.mem.eql(u8, ctype, "module_instance")) {
                if (jcmd.module) |def_name| {
                    try self.instantiateManifestDefinition(def_name, jcmd.instance);
                }
                continue;
            }

            const is_action = std.mem.eql(u8, ctype, "action");
            const is_return = std.mem.eql(u8, ctype, "assert_return");
            const is_trap = std.mem.eql(u8, ctype, "assert_trap");
            const is_exhaustion = std.mem.eql(u8, ctype, "assert_exhaustion");
            if (is_action or is_return or is_trap or is_exhaustion) {
                const jact = jcmd.action orelse continue;
                const has_target = if (jact.module) |m| (self.registered_modules.get(m) != null) else self.module_ready;
                if (!has_target) {
                    self.skipped_assertions += 1;
                    self.skipped_uninstantiated_target += 1;
                    continue;
                }
                var args = std.ArrayList(SpecValue).empty;
                defer args.deinit(self.allocator);
                var expected = std.ArrayList(SpecValue).empty;
                defer expected.deinit(self.allocator);
                if (!self.collectValues(jact.args, &args) or !self.collectValues(jcmd.expected, &expected)) {
                    self.skipped_assertions += 1;
                    self.skipped_unsupported_values += 1;
                    continue;
                }
                const cmd = Command{
                    .kind = if (is_action) .action else if (is_return) .assert_return else if (is_trap) .assert_trap else .assert_exhaustion,
                    .action = .{
                        .kind = if (std.mem.eql(u8, jact.type, "get")) .get else .invoke,
                        .module_name = jact.module,
                        .field = jact.field orelse "",
                        .args = args.items,
                    },
                    .expected = expected.items,
                };
                if (is_action) {
                    _ = self.executeCommand(cmd) catch {};
                } else {
                    self.recordAssertion(cmd, std.fs.path.basename(json_path), jcmd.line);
                }
            } else if (std.mem.eql(u8, ctype, "assert_malformed") or std.mem.eql(u8, ctype, "assert_invalid")) {
                const fname = jcmd.filename orelse continue;
                if (!std.mem.endsWith(u8, fname, ".wasm")) {
                    self.skipped_assertions += 1;
                    self.skipped_text_or_missing_wasm += 1;
                    continue;
                }
                const wasm_path = try std.fs.path.join(self.allocator, &.{ dir_path, fname });
                defer self.allocator.free(wasm_path);
                const wasm_bytes = readFileAlloc(self.allocator, wasm_path) catch {
                    self.skipped_assertions += 1;
                    self.skipped_text_or_missing_wasm += 1;
                    continue;
                };
                defer self.allocator.free(wasm_bytes);
                self.recordAssertion(.{
                    .kind = if (std.mem.eql(u8, ctype, "assert_malformed")) .assert_malformed else .assert_invalid,
                    .module_bytes = wasm_bytes,
                }, fname, jcmd.line);
            } else if (std.mem.eql(u8, ctype, "assert_unlinkable") or std.mem.eql(u8, ctype, "assert_uninstantiable")) {
                const fname = jcmd.filename orelse continue;
                if (!std.mem.endsWith(u8, fname, ".wasm")) {
                    self.skipped_assertions += 1;
                    self.skipped_text_or_missing_wasm += 1;
                    continue;
                }
                const wasm_path = try std.fs.path.join(self.allocator, &.{ dir_path, fname });
                defer self.allocator.free(wasm_path);
                const wasm_bytes = readFileAlloc(self.allocator, wasm_path) catch {
                    self.skipped_assertions += 1;
                    self.skipped_text_or_missing_wasm += 1;
                    continue;
                };
                defer self.allocator.free(wasm_bytes);
                self.recordAssertion(.{
                    .kind = if (std.mem.eql(u8, ctype, "assert_unlinkable")) .assert_unlinkable else .assert_uninstantiable,
                    .module_bytes = wasm_bytes,
                }, fname, jcmd.line);
            } else if (std.mem.eql(u8, ctype, "register")) {
                if (jcmd.as) |reg_as| {
                    _ = self.executeCommand(.{
                        .kind = .register,
                        .text = jcmd.name,
                        .register_name = reg_as,
                    }) catch {};
                }
            }
        }

        return (self.passed_assertions + self.failed_assertions) - before;
    }

    extern "c" fn puts(?[*:0]const u8) c_int;
    extern "c" fn fflush(?*anyopaque) c_int;

    pub fn runDirectorySpecFiles(self: *W3CSuiteRunner, dir_path: []const u8) !usize {
        const io = std.Io.Threaded.global_single_threaded.io();
        var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
        defer dir.close(io);

        var names = std.ArrayList([]u8).empty;
        defer {
            for (names.items) |n| self.allocator.free(n);
            names.deinit(self.allocator);
        }
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".wast.json")) continue;
            try names.append(self.allocator, try self.allocator.dupe(u8, entry.name));
        }
        std.mem.sort([]u8, names.items, {}, struct {
            fn lessThan(_: void, a: []u8, b: []u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);

        var total_executed: usize = 0;
        for (names.items) |name| {
            const full_path = try std.fs.path.join(self.allocator, &.{ dir_path, name });
            defer self.allocator.free(full_path);

            const failed_before = self.failed_assertions;
            const count = try self.runSpecManifestFile(full_path);
            if (self.failed_assertions != failed_before) {
                std.debug.print("  [w3c] {s}: {d} executed, {d} failed\n", .{ name, count, self.failed_assertions - failed_before });
            }
            total_executed += count;
        }
        return total_executed;
    }
};

pub fn compareValues(act: Value, exp: SpecValue) bool {
    switch (exp) {
        .i32 => |v| return act == .i32 and act.i32 == v,
        .i64 => |v| return act == .i64 and act.i64 == v,
        .f32 => |v| {
            if (act != .f32) return false;
            switch (v) {
                .val => |f| {
                    if (std.math.isNan(f)) return std.math.isNan(act.f32);
                    return @as(u32, @bitCast(act.f32)) == @as(u32, @bitCast(f));
                },
                .nan => |nan_kind| {
                    if (!std.math.isNan(act.f32)) return false;
                    const bits = @as(u32, @bitCast(act.f32));
                    const is_quiet = (bits & 0x00400000) != 0;
                    if (nan_kind == .canonical) {
                        return is_quiet and (bits & 0x003FFFFF) == 0;
                    } else {
                        return is_quiet;
                    }
                },
            }
        },
        .f64 => |v| {
            if (act != .f64) return false;
            switch (v) {
                .val => |f| {
                    if (std.math.isNan(f)) return std.math.isNan(act.f64);
                    return @as(u64, @bitCast(act.f64)) == @as(u64, @bitCast(f));
                },
                .nan => |nan_kind| {
                    if (!std.math.isNan(act.f64)) return false;
                    const bits = @as(u64, @bitCast(act.f64));
                    const is_quiet = (bits & 0x0008000000000000) != 0;
                    if (nan_kind == .canonical) {
                        return is_quiet and (bits & 0x0007FFFFFFFFFFFF) == 0;
                    } else {
                        return is_quiet;
                    }
                },
            }
        },
        .v128 => |v| return act == .v128 and act.v128 == v,
        .null_ref => |r| {
            return switch (r) {
                .funcref => act == .funcref and act.funcref == null,
                .externref => act == .externref and act.externref == null,
                .anyref => act == .anyref and act.anyref == null,
                .eqref => act == .eqref and act.eqref == null,
                .i31ref => act == .i31ref and act.i31ref == 0,
                .structref => act == .structref and act.structref == null,
                .arrayref => act == .arrayref and act.arrayref == null,
                .contref => act == .contref and act.contref == null,
            };
        },
        .any_null_ref => {
            return switch (act) {
                .funcref => act.funcref == null,
                .externref => act.externref == null,
                .anyref => act.anyref == null,
                .eqref => act.eqref == null,
                .i31ref => act.i31ref == 0,
                .structref => act.structref == null,
                .arrayref => act.arrayref == null,
                .contref => act.contref == null,
                else => false,
            };
        },
        .any_func_ref => {
            return act == .funcref and act.funcref != null;
        },
        .any_exn_ref => {
            return act == .anyref and act.anyref == null;
        },
        .func_ref => |maybe_addr| {
            return act == .funcref and act.funcref == maybe_addr;
        },
        .extern_ref => |maybe_addr| {
            return act == .externref and act.externref == maybe_addr;
        },
    }
}

pub fn toRuntimeValue(spec_val: SpecValue) Value {
    return switch (spec_val) {
        .i32 => |v| .{ .i32 = v },
        .i64 => |v| .{ .i64 = v },
        .f32 => |v| .{ .f32 = switch (v) {
            .val => |f| f,
            .nan => @bitCast(@as(u32, 0x7FC00000)),
        } },
        .f64 => |v| .{ .f64 = switch (v) {
            .val => |f| f,
            .nan => @bitCast(@as(u64, 0x7FF8000000000000)),
        } },
        .v128 => |v| .{ .v128 = v },
        .null_ref => |r| switch (r) {
            .externref => .{ .externref = null },
            else => .{ .funcref = null },
        },
        .func_ref => |addr| .{ .funcref = addr },
        .extern_ref => |addr| .{ .externref = addr },
        // Assertion patterns are not concrete values and never appear in
        // argument position in the spec JSON (arguments always carry a
        // value); the conversion stays total by mapping them to the null
        // function reference, like the `.null_ref` arm above.
        .any_null_ref => .{ .funcref = null },
        .any_func_ref => .{ .funcref = null },
        .any_exn_ref => .{ .anyref = null },
    };
}

/// Named module load/instantiate failures that are known defects owned by
/// their own fronts. The suite test below fails when a module failure is
/// counted for any module NOT on this list: the gate compares the identity
/// of the modules that failed, never the bare total, so a new regression
/// cannot hide behind a familiar count. When the front that owns an entry
/// lands its fix, the entry leaves this list in the same delivery.
const known_module_failures = [_][]const u8{
    // Empty. The one entry this list carried, `ref_null.wast.1.wasm`,
    // left with the 0x69 type-identity fix: byte 0x69 now decodes as
    // the exception reference, so the module loads. Any module failure
    // the suite records now trips the gate.
};

test "W3C Spec Runner Harness - Canonical NaN and Spec Value Verification" {
    const allocator = std.testing.allocator;

    var runner = W3CSuiteRunner.init(allocator);
    defer runner.deinit();

    // Verification of IEEE-754 Canonical NaN comparison logic
    const canonical_f32_val: Value = .{ .f32 = @bitCast(@as(u32, 0x7FC00000)) };
    const spec_canonical_f32: SpecValue = .{ .f32 = .{ .nan = .canonical } };
    try std.testing.expect(compareValues(canonical_f32_val, spec_canonical_f32));

    const arithmetic_f32_val: Value = .{ .f32 = @bitCast(@as(u32, 0x7FC00001)) };
    const spec_arithmetic_f32: SpecValue = .{ .f32 = .{ .nan = .arithmetic } };
    try std.testing.expect(compareValues(arithmetic_f32_val, spec_arithmetic_f32));

    // Verification of integer module instantiation and invocation
    const add_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01,
        0x7f, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01,
        0x03, 0x61, 0x64, 0x64, 0x00, 0x00, 0x0a, 0x09,
        0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a,
        0x0b,
    };

    try runner.loadAndInstantiateWasm(&add_wasm);

    const args = [_]SpecValue{ .{ .i32 = 100 }, .{ .i32 = 200 } };
    const expected = [_]SpecValue{.{ .i32 = 300 }};

    const cmd = Command{
        .kind = .assert_return,
        .action = .{
            .kind = .invoke,
            .field = "add",
            .args = &args,
        },
        .expected = &expected,
    };

    const success = try runner.executeCommand(cmd);
    try std.testing.expect(success);

    // Verification of assert_trap command execution
    const div_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01,
        0x7f, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01,
        0x03, 0x64, 0x69, 0x76, 0x00, 0x00,
        0x0a, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6d, 0x0b, // i32.div_s
    };

    try runner.loadAndInstantiateWasm(&div_wasm);

    const div_args = [_]SpecValue{ .{ .i32 = 10 }, .{ .i32 = 0 } };
    const trap_cmd = Command{
        .kind = .assert_trap,
        .action = .{
            .kind = .invoke,
            .field = "div",
            .args = &div_args,
        },
        .expected = &[_]SpecValue{},
    };

    const trap_success = try runner.executeCommand(trap_cmd);
    try std.testing.expect(trap_success);

    // Verification of real JSON spec manifest file parsing and execution
    const json_executed = try runner.runSpecManifestFile("tests/test_spec.json");
    try std.testing.expectEqual(@as(usize, 1), json_executed);

    // Execution of every .wast.json manifest found in tests/w3c_official_spec
    const total_directory_assertions = try runner.runDirectorySpecFiles("tests/w3c_official_spec");
    const total_executed_all = runner.passed_assertions + runner.failed_assertions;
    const pass_rate = if (total_executed_all > 0) @as(f64, @floatFromInt(runner.passed_assertions)) / @as(f64, @floatFromInt(total_executed_all)) * 100.0 else 0.0;
    // The gate is evaluated before the assertions at the end of this test,
    // so its verdict is on record even when the assertion total is the
    // check that ends up failing the test.
    const gate_ok = runner.moduleFailureGateOk(&known_module_failures);
    std.debug.print("\n-------------------------------------------------------\n", .{});
    std.debug.print("  W3C OFFICIAL SPECIFICATION SUITE EXECUTION SUMMARY\n", .{});
    std.debug.print("-------------------------------------------------------\n", .{});
    std.debug.print("  Total Spec Assertions Executed : {d}\n", .{total_executed_all});
    std.debug.print("  Passed Assertions              : {d}\n", .{runner.passed_assertions});
    std.debug.print("  Failed Assertions              : {d}\n", .{runner.failed_assertions});
    std.debug.print("  Skipped (unsupported by runner): {d} (text/.wat={d}, uninstantiated-module={d}, Wasm3-values={d})\n", .{
        runner.skipped_assertions,
        runner.skipped_text_or_missing_wasm,
        runner.skipped_uninstantiated_target,
        runner.skipped_unsupported_values,
    });
    std.debug.print("  Unparsed Manifests             : {d}\n", .{runner.unparsed_manifests});
    std.debug.print("  Module Load/Instantiate Errors : {d}\n", .{runner.module_failures});
    std.debug.print("  Module Failure Gate            : {s}\n", .{if (gate_ok) "OK" else "FAILED"});
    std.debug.print("-------------------------------------------------------\n\n", .{});

    // The report names the modules that actually failed; it does not
    // attribute the failures to a pre-printed cause.
    const failed_modules_label = if (runner.failed_module_names.items.len == 0)
        try allocator.dupe(u8, "none")
    else
        try std.mem.join(allocator, ", ", runner.failed_module_names.items);
    defer allocator.free(failed_modules_label);

    const report_path = "tests/w3c_conformance_real_report.md";
    const report_content = std.fmt.allocPrint(allocator,
        \\# W3C WebAssembly Specification Conformance Report
        \\
        \\- **Engine**: ZYGOS Multi-Tier WebAssembly Engine
        \\- **Official Spec Source**: WebAssembly/spec core testsuite (every `.wast.json` manifest in `tests/w3c_official_spec`)
        \\- **Total Spec Assertions Executed**: {d}
        \\- **Passed Assertions**: {d}
        \\- **Failed Assertions**: {d}
        \\- **Skipped Assertions**: {d} (`text/.wat` format: {d}; uninstantiated Wasm 3.0/`0x63`/`0x64` prerequisite modules: {d}; unsupported ref/`v128` NaN JSON values: {d})
        \\- **Unparsed Manifests**: {d}
        \\- **Module Load/Instantiate Errors**: {d} (failed modules: {s})
        \\- **Conformance Rate (passed / executed)**: {d:.2}%
        \\
    , .{
        total_executed_all,
        runner.passed_assertions,
        runner.failed_assertions,
        runner.skipped_assertions,
        runner.skipped_text_or_missing_wasm,
        runner.skipped_uninstantiated_target,
        runner.skipped_unsupported_values,
        runner.unparsed_manifests,
        runner.module_failures,
        failed_modules_label,
        pass_rate,
    }) catch "";
    if (report_content.len > 0) {
        std.Io.Dir.cwd().writeFile(std.Io.Threaded.global_single_threaded.io(), .{
            .sub_path = report_path,
            .data = report_content,
        }) catch {};
        allocator.free(report_content);
    }

    try std.testing.expect(total_directory_assertions > 0);
    try std.testing.expect(runner.passed_assertions > 0);
    std.debug.print("  W3C Spec Conformance Rate: {d:.2}%\n", .{pass_rate});
    // The gate: a module failure outside the named known-failure list
    // fails this test even when the bare failure total is unchanged.
    try std.testing.expect(gate_ok);
    try std.testing.expectEqual(@as(usize, 0), runner.failed_assertions);
}

// ---------------------------------------------------------------------------
// Directed regression for `module_definition` / `module_instance` handling.
// The three modules below are hand-assembled; each one was decoded back
// against an independent decoder before being embedded here.
//   directed_def_wasm:      exports func "answer" () -> i32 (= 42) and
//                           global "g" (i32 = 7).
//   directed_consumer_wasm: imports "I1"."answer" and re-exports it as
//                           "get_answer"; it instantiates only when the
//                           definition was instantiated and registered.
//   directed_bad_wasm:      imports "ghost"."x"; it validates, but its
//                           instantiation must fail with a link error.
// ---------------------------------------------------------------------------
const directed_def_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60,
    0x00, 0x01, 0x7f, 0x03, 0x02, 0x01, 0x00, 0x06, 0x06, 0x01, 0x7f, 0x00,
    0x41, 0x07, 0x0b, 0x07, 0x0e, 0x02, 0x06, 0x61, 0x6e, 0x73, 0x77, 0x65,
    0x72, 0x00, 0x00, 0x01, 0x67, 0x03, 0x00, 0x0a, 0x06, 0x01, 0x04, 0x00,
    0x41, 0x2a, 0x0b,
};

const directed_consumer_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x05, 0x01, 0x60,
    0x00, 0x01, 0x7f, 0x02, 0x0d, 0x01, 0x02, 0x49, 0x31, 0x06, 0x61, 0x6e,
    0x73, 0x77, 0x65, 0x72, 0x00, 0x00, 0x03, 0x02, 0x01, 0x00, 0x07, 0x0e,
    0x01, 0x0a, 0x67, 0x65, 0x74, 0x5f, 0x61, 0x6e, 0x73, 0x77, 0x65, 0x72,
    0x00, 0x01, 0x0a, 0x06, 0x01, 0x04, 0x00, 0x10, 0x00, 0x0b,
};

const directed_bad_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x04, 0x01, 0x60,
    0x00, 0x00, 0x02, 0x0b, 0x01, 0x05, 0x67, 0x68, 0x6f, 0x73, 0x74, 0x01,
    0x78, 0x00, 0x00,
};

const directed_manifest =
    \\{
    \\  "source_filename": "directed.wast",
    \\  "commands": [
    \\    { "type": "module_definition", "line": 1, "name": "M", "filename": "def.wasm", "module_type": "binary" },
    \\    { "type": "module_instance", "line": 2, "instance": "I1", "module": "M" },
    \\    { "type": "register", "line": 3, "name": "I1", "as": "I1" },
    \\    { "type": "module", "line": 4, "filename": "consumer.wasm", "module_type": "binary" },
    \\    { "type": "assert_return", "line": 5, "action": { "type": "invoke", "field": "get_answer", "args": [] }, "expected": [ { "type": "i32", "value": "42" } ] }
    \\  ]
    \\}
;

const directed_negative_manifest =
    \\{
    \\  "source_filename": "directed-negative.wast",
    \\  "commands": [
    \\    { "type": "module_definition", "line": 1, "name": "Bad", "filename": "bad.wasm", "module_type": "binary" },
    \\    { "type": "module_instance", "line": 2, "instance": "IBad", "module": "Bad" }
    \\  ]
    \\}
;

test "W3C Spec Runner Harness - module_definition and module_instance" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "def.wasm", .data = &directed_def_wasm });
    try tmp.dir.writeFile(io, .{ .sub_path = "consumer.wasm", .data = &directed_consumer_wasm });
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.wasm", .data = &directed_bad_wasm });
    try tmp.dir.writeFile(io, .{ .sub_path = "directed.wast.json", .data = directed_manifest });
    try tmp.dir.writeFile(io, .{ .sub_path = "directed-negative.wast.json", .data = directed_negative_manifest });

    const allocator = std.testing.allocator;
    const sub_path: []const u8 = &tmp.sub_path;
    const dir_path = try std.fs.path.join(allocator, &.{ std.testing.TmpDir.parent_dir_path, sub_path });
    defer allocator.free(dir_path);
    const json_path = try std.fs.path.join(allocator, &.{ dir_path, "directed.wast.json" });
    defer allocator.free(json_path);
    const neg_json_path = try std.fs.path.join(allocator, &.{ dir_path, "directed-negative.wast.json" });
    defer allocator.free(neg_json_path);

    var runner = W3CSuiteRunner.init(allocator);
    defer runner.deinit();

    // Definition + instance + register + consumer: the consumer instantiates
    // and its assertion executes and passes. On the previous runner the two
    // commands were ignored, the consumer died with a link error that was
    // counted as a module failure, and the assertion never ran.
    _ = try runner.runSpecManifestFile(json_path);
    try std.testing.expectEqual(@as(usize, 0), runner.module_failures);
    try std.testing.expectEqual(@as(usize, 1), runner.passed_assertions);
    try std.testing.expectEqual(@as(usize, 0), runner.failed_assertions);

    // Negative control: a definition whose instantiation really fails (it
    // imports a module that was never registered) must still be counted as
    // a module failure, never silently swallowed.
    _ = try runner.runSpecManifestFile(neg_json_path);
    try std.testing.expectEqual(@as(usize, 1), runner.module_failures);
}

test "W3C Spec Runner Harness - module failure gate" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.wasm", .data = &directed_bad_wasm });
    try tmp.dir.writeFile(io, .{ .sub_path = "directed-negative.wast.json", .data = directed_negative_manifest });

    const allocator = std.testing.allocator;
    const sub_path: []const u8 = &tmp.sub_path;
    const dir_path = try std.fs.path.join(allocator, &.{ std.testing.TmpDir.parent_dir_path, sub_path });
    defer allocator.free(dir_path);
    const neg_json_path = try std.fs.path.join(allocator, &.{ dir_path, "directed-negative.wast.json" });
    defer allocator.free(neg_json_path);

    // An unlisted module failure is recorded under the identity of the
    // module that failed and trips the gate. The same failure passes the
    // gate only when its own identity is listed, which proves the gate
    // compares identities and not the failure total.
    {
        var runner = W3CSuiteRunner.init(allocator);
        defer runner.deinit();
        _ = try runner.runSpecManifestFile(neg_json_path);
        try std.testing.expectEqual(@as(usize, 1), runner.module_failures);
        try std.testing.expectEqual(@as(usize, 1), runner.failed_module_names.items.len);
        try std.testing.expectEqualStrings("bad.wasm", runner.failed_module_names.items[0]);
        try std.testing.expect(!runner.moduleFailureGateOk(&known_module_failures));
        try std.testing.expect(runner.moduleFailureGateOk(&.{"bad.wasm"}));
    }

    // ref_null.wast.1 used to be the one listed failure: byte 0x69 in
    // the module decoded as a continuation reference instead of the
    // exception reference, so the module never loaded. With the byte
    // carrying its spec identity the manifest records no module failure
    // at all, and the gate -- whose shipped list is now empty -- is
    // satisfied by the empty record.
    {
        var runner = W3CSuiteRunner.init(allocator);
        defer runner.deinit();
        _ = try runner.runSpecManifestFile("tests/w3c_official_spec/ref_null.wast.json");
        try std.testing.expectEqual(@as(usize, 0), runner.module_failures);
        try std.testing.expectEqual(@as(usize, 0), runner.failed_module_names.items.len);
        try std.testing.expect(runner.moduleFailureGateOk(&known_module_failures));
    }
}

// ---------------------------------------------------------------------------
// Directed regression for the value-less reference forms of the spec JSON.
// `{"type": "refnull"}` is the `(ref.null)` assertion pattern (a null
// reference of any kind) and a bare `{"type": "funcref"}` is the
// `(ref.func)` pattern (any non-null function reference). The previous
// parser rejected both, so every assertion expecting one fell into the
// unsupported-values skip bucket instead of executing -- instance.wast
// commands 7, 12 and 20 are the concrete cases in the official suite.
// ---------------------------------------------------------------------------
test "W3C Spec Runner Harness - bare refnull and funcref spec values" {
    // Bare `refnull` parses to the any-null pattern, which matches a null
    // reference of any kind and nothing else. (On the previous parser the
    // parse itself errors, so this test fails there at the first line.)
    const null_pat = try W3CSuiteRunner.parseJsonSpecValue(.{ .type = "refnull" });
    try std.testing.expect(compareValues(.{ .funcref = null }, null_pat));
    try std.testing.expect(compareValues(.{ .externref = null }, null_pat));
    try std.testing.expect(compareValues(.{ .structref = null }, null_pat));
    try std.testing.expect(compareValues(.{ .i31ref = 0 }, null_pat));
    try std.testing.expect(!compareValues(.{ .funcref = 7 }, null_pat));
    try std.testing.expect(!compareValues(.{ .i31ref = 5 }, null_pat));
    try std.testing.expect(!compareValues(.{ .i32 = 0 }, null_pat));

    // Bare `funcref` parses to the any-func pattern, which matches any
    // non-null function reference and nothing else.
    const func_pat = try W3CSuiteRunner.parseJsonSpecValue(.{ .type = "funcref" });
    try std.testing.expect(compareValues(.{ .funcref = 7 }, func_pat));
    try std.testing.expect(!compareValues(.{ .funcref = null }, func_pat));
    try std.testing.expect(!compareValues(.{ .externref = 7 }, func_pat));
    try std.testing.expect(!compareValues(.{ .externref = null }, func_pat));

    // Controls: the valued forms keep their previous meaning.
    const null_func = try W3CSuiteRunner.parseJsonSpecValue(.{ .type = "funcref", .value = .{ .string = "null" } });
    try std.testing.expect(null_func == .null_ref and null_func.null_ref == .funcref);
    try std.testing.expect(compareValues(.{ .funcref = null }, null_func));
    try std.testing.expect(!compareValues(.{ .funcref = 7 }, null_func));

    const host_func = try W3CSuiteRunner.parseJsonSpecValue(.{ .type = "funcref", .value = .{ .string = "7" } });
    try std.testing.expect(host_func == .func_ref and host_func.func_ref.? == 7);
    try std.testing.expect(compareValues(.{ .funcref = 7 }, host_func));
    try std.testing.expect(!compareValues(.{ .funcref = 8 }, host_func));

    const null_extern = try W3CSuiteRunner.parseJsonSpecValue(.{ .type = "externref", .value = .{ .string = "null" } });
    try std.testing.expect(null_extern == .null_ref and null_extern.null_ref == .externref);

    const host_extern = try W3CSuiteRunner.parseJsonSpecValue(.{ .type = "externref", .value = .{ .string = "3" } });
    try std.testing.expect(host_extern == .extern_ref and host_extern.extern_ref.? == 3);

    // Strictness: `refnull` carrying a non-null value is rejected, the
    // valued spelling of the same pattern is accepted, and a bare
    // `externref` (no such pattern in the spec JSON) is still rejected --
    // this front widens exactly the two named forms and nothing else.
    const null_pat_valued = try W3CSuiteRunner.parseJsonSpecValue(.{ .type = "refnull", .value = .{ .string = "null" } });
    try std.testing.expect(compareValues(.{ .funcref = null }, null_pat_valued));
    try std.testing.expect(!compareValues(.{ .funcref = 7 }, null_pat_valued));
    try std.testing.expectError(error.UnsupportedType, W3CSuiteRunner.parseJsonSpecValue(.{ .type = "refnull", .value = .{ .string = "5" } }));
    try std.testing.expectError(error.MissingValue, W3CSuiteRunner.parseJsonSpecValue(.{ .type = "externref" }));
}

// ---------------------------------------------------------------------------
// Directed regression for the exception-reference forms of the spec JSON.
// `{"type": "exnref", "value": "null"}` and the bare and valued
// `nullexnref` forms denote the null of the exception hierarchy. The
// previous parser rejected all three as unsupported types, so every
// assertion expecting one fell into the unsupported-values skip bucket
// instead of executing -- ref_null.wast module 1 is the concrete case
// in the official suite. Exception references are represented at
// runtime as a null `anyref`, which is what the pattern matches.
// ---------------------------------------------------------------------------
test "W3C Spec Runner Harness - exnref and nullexnref spec values" {
    var dummy: u8 = 0;
    const valued_exn = try W3CSuiteRunner.parseJsonSpecValue(.{ .type = "exnref", .value = .{ .string = "null" } });
    try std.testing.expect(valued_exn == .any_exn_ref);
    try std.testing.expect(compareValues(.{ .anyref = null }, valued_exn));
    try std.testing.expect(!compareValues(.{ .anyref = &dummy }, valued_exn));
    try std.testing.expect(!compareValues(.{ .funcref = null }, valued_exn));
    try std.testing.expect(!compareValues(.{ .externref = null }, valued_exn));
    try std.testing.expect(!compareValues(.{ .i32 = 0 }, valued_exn));

    const bare_nullexn = try W3CSuiteRunner.parseJsonSpecValue(.{ .type = "nullexnref" });
    try std.testing.expect(bare_nullexn == .any_exn_ref);
    try std.testing.expect(compareValues(.{ .anyref = null }, bare_nullexn));
    try std.testing.expect(!compareValues(.{ .anyref = &dummy }, bare_nullexn));

    const valued_nullexn = try W3CSuiteRunner.parseJsonSpecValue(.{ .type = "nullexnref", .value = .{ .string = "null" } });
    try std.testing.expect(valued_nullexn == .any_exn_ref);
    try std.testing.expect(compareValues(.{ .anyref = null }, valued_nullexn));

    // As an invocation argument the pattern converts to the runtime
    // null anyref, the engine's representation of an exception null.
    const rt = toRuntimeValue(valued_exn);
    try std.testing.expect(rt == .anyref);
    try std.testing.expect(rt.anyref == null);

    // Strictness: a bare `exnref` has no pattern form in the spec JSON
    // (the value is always present), and a non-null value names a host
    // exception reference the runner cannot hand out -- both rejected.
    try std.testing.expectError(error.MissingValue, W3CSuiteRunner.parseJsonSpecValue(.{ .type = "exnref" }));
    try std.testing.expectError(error.UnsupportedType, W3CSuiteRunner.parseJsonSpecValue(.{ .type = "exnref", .value = .{ .string = "5" } }));
    try std.testing.expectError(error.UnsupportedType, W3CSuiteRunner.parseJsonSpecValue(.{ .type = "nullexnref", .value = .{ .string = "5" } }));
}
