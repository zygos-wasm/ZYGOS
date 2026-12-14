const std = @import("std");
const zygos = @import("zygos");

const runner = @import("w3c_suite_runner.zig");
const values = @import("w3c_spec_values.zig");

const W3CSuiteRunner = runner.W3CSuiteRunner;
const Command = runner.Command;
const SpecValue = values.SpecValue;
const JsonValueSpec = values.JsonValueSpec;
const JsonSpecManifest = values.JsonSpecManifest;

fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const cwd = std.Io.Dir.cwd();
    return cwd.readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024)) catch return error.FileNotFound;
}

fn collectValues(self: *W3CSuiteRunner, specs: ?[]const JsonValueSpec, out: *std.ArrayList(SpecValue)) bool {
    const items = specs orelse return true;
    for (items) |item| {
        const v = values.parseJsonSpecValue(item) catch return false;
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
                    try loadManifestModule(self, dir_path, fname, jcmd.name);
                } else {
                    self.module_ready = false;
                }
            }
            continue;
        }

        if (std.mem.eql(u8, ctype, "module_definition")) {
            if (jcmd.filename) |fname| {
                if (std.mem.endsWith(u8, fname, ".wasm")) {
                    try loadManifestDefinition(self, dir_path, fname, jcmd.name);
                }
            }
            continue;
        }

        if (std.mem.eql(u8, ctype, "module_instance")) {
            if (jcmd.module) |def_name| {
                try instantiateManifestDefinition(self, def_name, jcmd.instance);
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
            if (!collectValues(self, jact.args, &args) or !collectValues(self, jcmd.expected, &expected)) {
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
                recordAssertion(self, cmd, std.fs.path.basename(json_path), jcmd.line);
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
            recordAssertion(self, .{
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
            recordAssertion(self, .{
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
        const count = try runSpecManifestFile(self, full_path);
        if (self.failed_assertions != failed_before) {
            std.debug.print("  [w3c] {s}: {d} executed, {d} failed\n", .{ name, count, self.failed_assertions - failed_before });
        }
        total_executed += count;
    }
    return total_executed;
}
