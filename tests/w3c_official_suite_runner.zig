const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const types = zygos.types;
const errors = zygos.errors;
const Value = types.Value;

pub const std_options_debug_threaded_io: ?*std.Io.Threaded = std.Io.Threaded.global_single_threaded;

const spec_values = @import("w3c_spec_values.zig");
const suite_runner = @import("w3c_suite_runner.zig");

pub const W3CSuiteRunner = suite_runner.W3CSuiteRunner;
const SpecValue = spec_values.SpecValue;
const Command = suite_runner.Command;
const compareValues = spec_values.compareValues;
const toRuntimeValue = spec_values.toRuntimeValue;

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
    // The skip labels state the condition each bucket counter checks
    // at its increment sites; they name no cause beyond that condition.
    std.debug.print("  Skipped (unsupported by runner): {d} (module-file-not-readable-wasm={d}, target-module-not-instantiated={d}, value-form-not-representable={d})\n", .{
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
        \\- **Skipped Assertions**: {d} (module file not a readable `.wasm` binary: {d}; target module not instantiated: {d}; argument or expected value in a JSON form the runner cannot represent: {d})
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

test "W3C Spec Runner Harness - module failure record under allocation failure" {
    // Recording a module failure allocates twice: the identity copy and
    // the list append. Each allocation is made to fail in turn through a
    // failing allocator; the counted failure must still reach the gate,
    // as a failed gate, never as a silently incomplete record.
    const backing = std.testing.allocator;

    // The identity copy fails: the failure is counted, no identity is
    // recorded, and the gate must refuse the incomplete record.
    {
        var failing = std.testing.FailingAllocator.init(backing, .{});
        var runner = W3CSuiteRunner.init(failing.allocator());
        defer runner.deinit();
        failing.fail_index = failing.alloc_index;
        runner.recordModuleFailure("oom-copy.wasm");
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(@as(usize, 1), runner.module_failures);
        try std.testing.expectEqual(@as(usize, 0), runner.failed_module_names.items.len);
        try std.testing.expect(!runner.moduleFailureGateOk(&known_module_failures));
    }

    // The list append fails after the copy succeeded: same contract.
    {
        var failing = std.testing.FailingAllocator.init(backing, .{});
        var runner = W3CSuiteRunner.init(failing.allocator());
        defer runner.deinit();
        failing.fail_index = failing.alloc_index + 1;
        failing.resize_fail_index = failing.resize_index;
        runner.recordModuleFailure("oom-append.wasm");
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expectEqual(@as(usize, 1), runner.module_failures);
        try std.testing.expectEqual(@as(usize, 0), runner.failed_module_names.items.len);
        try std.testing.expect(!runner.moduleFailureGateOk(&known_module_failures));
    }

    // Control: with no induced failure the same record reaches the gate
    // under its own identity, as in the gate harness test above.
    {
        var failing = std.testing.FailingAllocator.init(backing, .{});
        var runner = W3CSuiteRunner.init(failing.allocator());
        defer runner.deinit();
        runner.recordModuleFailure("recorded.wasm");
        try std.testing.expect(!failing.has_induced_failure);
        try std.testing.expectEqual(@as(usize, 1), runner.module_failures);
        try std.testing.expectEqual(@as(usize, 1), runner.failed_module_names.items.len);
        try std.testing.expect(runner.moduleFailureGateOk(&.{"recorded.wasm"}));
        try std.testing.expect(!runner.moduleFailureGateOk(&known_module_failures));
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
// ---------------------------------------------------------------------------
// Directed regression for the remaining reference forms of the spec
// JSON. `{"type": "anyref", "value": "null"}` and the bare bottom
// forms `nullref`, `nullfuncref` and `nullexternref` were the last
// members of the unsupported-values skip bucket: the previous parser
// rejected all of them, so the ten ref_null.wast assertions expecting
// one fell into the bucket instead of executing. The heap-type
// decoder boxes the bottom types by hierarchy (none -> anyref,
// nofunc -> funcref, noextern -> externref), which is what the
// comparisons below name.
// ---------------------------------------------------------------------------
test "W3C Spec Runner Harness - anyref and null bottom spec values" {
    var dummy: u8 = 0;

    // `{"type": "anyref", "value": "null"}` is the null of the any
    // hierarchy: it matches an anyref null and nothing else.
    const any_null = try W3CSuiteRunner.parseJsonSpecValue(.{ .type = "anyref", .value = .{ .string = "null" } });
    try std.testing.expect(any_null == .null_ref and any_null.null_ref == .anyref);
    try std.testing.expect(compareValues(.{ .anyref = null }, any_null));
    try std.testing.expect(!compareValues(.{ .anyref = &dummy }, any_null));
    try std.testing.expect(!compareValues(.{ .funcref = null }, any_null));
    try std.testing.expect(!compareValues(.{ .externref = null }, any_null));
    try std.testing.expect(!compareValues(.{ .i32 = 0 }, any_null));

    // Bare `nullref` is the null of the `none` bottom type. The
    // engine boxes hierarchy bottoms by their top, so the value is an
    // anyref null at runtime; a null of another hierarchy does not
    // match.
    const none_null = try W3CSuiteRunner.parseJsonSpecValue(.{ .type = "nullref" });
    try std.testing.expect(compareValues(.{ .anyref = null }, none_null));
    try std.testing.expect(!compareValues(.{ .anyref = &dummy }, none_null));
    try std.testing.expect(!compareValues(.{ .funcref = null }, none_null));
    try std.testing.expect(!compareValues(.{ .externref = null }, none_null));
    try std.testing.expect(!compareValues(.{ .eqref = null }, none_null));
    try std.testing.expect(!compareValues(.{ .i32 = 0 }, none_null));
    const none_rt = toRuntimeValue(none_null);
    try std.testing.expect(none_rt == .anyref and none_rt.anyref == null);

    // The valued spelling of the same bottom denotes the same null.
    const none_null_valued = try W3CSuiteRunner.parseJsonSpecValue(.{ .type = "nullref", .value = .{ .string = "null" } });
    try std.testing.expect(compareValues(.{ .anyref = null }, none_null_valued));
    try std.testing.expect(!compareValues(.{ .funcref = null }, none_null_valued));

    // Bare `nullfuncref` is the null of the `nofunc` bottom type,
    // boxed as a funcref null.
    const nofunc_null = try W3CSuiteRunner.parseJsonSpecValue(.{ .type = "nullfuncref" });
    try std.testing.expect(nofunc_null == .null_ref and nofunc_null.null_ref == .funcref);
    try std.testing.expect(compareValues(.{ .funcref = null }, nofunc_null));
    try std.testing.expect(!compareValues(.{ .funcref = 7 }, nofunc_null));
    try std.testing.expect(!compareValues(.{ .externref = null }, nofunc_null));
    try std.testing.expect(!compareValues(.{ .anyref = null }, nofunc_null));

    // Bare `nullexternref` is the null of the `noextern` bottom type,
    // boxed as an externref null.
    const noextern_null = try W3CSuiteRunner.parseJsonSpecValue(.{ .type = "nullexternref" });
    try std.testing.expect(noextern_null == .null_ref and noextern_null.null_ref == .externref);
    try std.testing.expect(compareValues(.{ .externref = null }, noextern_null));
    try std.testing.expect(!compareValues(.{ .externref = 3 }, noextern_null));
    try std.testing.expect(!compareValues(.{ .funcref = null }, noextern_null));
    try std.testing.expect(!compareValues(.{ .anyref = null }, noextern_null));

    // Strictness: a bare `anyref` has no pattern form in the spec
    // JSON (the value is always present). A non-null value is
    // rejected on all four forms, for two different reasons: on
    // `anyref` it names a host reference the runner cannot hand
    // out; on the bottom forms the bottom type has no non-null
    // value, so no other string denotes a value of the form.
    try std.testing.expectError(error.MissingValue, W3CSuiteRunner.parseJsonSpecValue(.{ .type = "anyref" }));
    try std.testing.expectError(error.UnsupportedType, W3CSuiteRunner.parseJsonSpecValue(.{ .type = "anyref", .value = .{ .string = "5" } }));
    try std.testing.expectError(error.UnsupportedType, W3CSuiteRunner.parseJsonSpecValue(.{ .type = "nullref", .value = .{ .string = "5" } }));
    try std.testing.expectError(error.UnsupportedType, W3CSuiteRunner.parseJsonSpecValue(.{ .type = "nullfuncref", .value = .{ .string = "5" } }));
    try std.testing.expectError(error.UnsupportedType, W3CSuiteRunner.parseJsonSpecValue(.{ .type = "nullexternref", .value = .{ .string = "5" } }));
}

// ---------------------------------------------------------------------------
// Directed regression for the values skip bucket: collecting a command's
// argument or expected values appends each parsed value to a list, and
// the append can fail for lack of memory. That failure used to travel
// back as the same `false` an unrepresentable JSON form produces, so an
// allocation failure was counted as an unsupported value -- an
// environment problem disguised as a format limitation. The two classes
// now travel separately: an unrepresentable form still skips, and an
// allocation failure propagates as an error.
//
// The module under test is loaded and registered before the manifest
// runs, with the failing allocator disarmed; it is armed only for the
// manifest run itself, so every fallible point in the scan belongs to
// the manifest phase (file read, JSON parse, value collection, invoke)
// and the collection appends are among them.
// ---------------------------------------------------------------------------
const oom_add_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01,
    0x7f, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01,
    0x03, 0x61, 0x64, 0x64, 0x00, 0x00, 0x0a, 0x09,
    0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a,
    0x0b,
};

const oom_values_manifest =
    \\{
    \\  "source_filename": "oom-values.wast",
    \\  "commands": [
    \\    { "type": "assert_return", "line": 1, "action": { "type": "invoke", "module": "M", "field": "add", "args": [ { "type": "i32", "value": "1" }, { "type": "i32", "value": "2" } ] }, "expected": [ { "type": "i32", "value": "3" } ] }
    \\  ]
    \\}
;

const unsupported_values_manifest =
    \\{
    \\  "source_filename": "unsupported-values.wast",
    \\  "commands": [
    \\    { "type": "assert_return", "line": 1, "action": { "type": "invoke", "module": "M", "field": "add", "args": [ { "type": "exnref", "value": "5" } ] }, "expected": [] }
    \\  ]
    \\}
;

test "W3C Spec Runner Harness - value collection under allocation failure" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "oom-values.wast.json", .data = oom_values_manifest });
    try tmp.dir.writeFile(io, .{ .sub_path = "unsupported-values.wast.json", .data = unsupported_values_manifest });

    const allocator = std.testing.allocator;
    const sub_path: []const u8 = &tmp.sub_path;
    const dir_path = try std.fs.path.join(allocator, &.{ std.testing.TmpDir.parent_dir_path, sub_path });
    defer allocator.free(dir_path);
    const values_path = try std.fs.path.join(allocator, &.{ dir_path, "oom-values.wast.json" });
    defer allocator.free(values_path);
    const unsupported_path = try std.fs.path.join(allocator, &.{ dir_path, "unsupported-values.wast.json" });
    defer allocator.free(unsupported_path);

    // Control: a genuinely unrepresentable value form still skips into
    // the values bucket, with no error -- the behavior the bucket
    // exists for, unchanged by this fix.
    {
        var runner = W3CSuiteRunner.init(allocator);
        defer runner.deinit();
        try runner.loadAndInstantiateWasmNamed(&oom_add_wasm, "M");
        _ = try runner.runSpecManifestFile(unsupported_path);
        try std.testing.expectEqual(@as(usize, 1), runner.skipped_unsupported_values);
        try std.testing.expectEqual(@as(usize, 0), runner.passed_assertions);
    }

    // Calibrate on a healthy manifest run: count the allocations the
    // run itself performs (the module load happened before, disarmed),
    // so the scan below covers every fallible point of the run,
    // including the appends that collect the argument and expected
    // values.
    var total: usize = 0;
    {
        var counting = std.testing.FailingAllocator.init(allocator, .{});
        var runner = W3CSuiteRunner.init(counting.allocator());
        defer runner.deinit();
        try runner.loadAndInstantiateWasmNamed(&oom_add_wasm, "M");
        const base_idx = counting.alloc_index;
        _ = try runner.runSpecManifestFile(values_path);
        total = counting.alloc_index - base_idx;
        try std.testing.expectEqual(@as(usize, 1), runner.passed_assertions);
        try std.testing.expectEqual(@as(usize, 0), runner.skipped_unsupported_values);
    }

    // Scan: fail the Kth allocation of the manifest run (a failing
    // allocator keeps failing every allocation from the armed index
    // on). Whatever point the failure lands on, the run must never
    // report success with the failure counted as an unsupported value:
    // the failure either propagates as an error or the assertion is
    // handled by another, honest path. On the previous driver the scan
    // reaches the collection appends and the run succeeds with the
    // values bucket incremented -- the disguise this test pins against.
    var error_runs: usize = 0;
    var k: usize = 0;
    while (k <= total) : (k += 1) {
        var failing = std.testing.FailingAllocator.init(std.heap.page_allocator, .{});
        var runner = W3CSuiteRunner.init(failing.allocator());
        try runner.loadAndInstantiateWasmNamed(&oom_add_wasm, "M");
        failing.fail_index = failing.alloc_index + k;
        if (runner.runSpecManifestFile(values_path)) |_| {
            try std.testing.expectEqual(@as(usize, 0), runner.skipped_unsupported_values);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            error_runs += 1;
        }
        runner.deinit();
    }
    // The scan must actually reach fallible points whose failure
    // propagates; a scan that never errors proves nothing.
    try std.testing.expect(error_runs > 0);
}

// ---------------------------------------------------------------------------
// Directed regression for the argument conversion of the null
// reference forms. `toRuntimeValue` turns a parsed spec value into
// the runtime value an invoke passes as an argument, and its
// `.null_ref` arm used to answer every payload except `externref`
// with a funcref null: an `anyref` "null" argument would have been
// handed to the callee as a null of the wrong hierarchy. The vendored
// suite never places these forms in argument position, so the arm
// was unreachable there; the conversion is total, though, and each
// form now converts to the null of its own hierarchy -- the same
// table `compareValues` matches against. The five payloads the
// parser never produces (eqref, i31ref, structref, arrayref,
// contref) are pinned by direct construction below: the switch over
// `RefType` is exhaustive, so each one names its null in the arm.
// ---------------------------------------------------------------------------
test "W3C Spec Runner Harness - null reference argument conversion" {
    // The corner: `{"type": "anyref", "value": "null"}` in argument
    // position converts to an anyref null, not a funcref null, and
    // the converted value satisfies its own assertion form.
    const any_null = try W3CSuiteRunner.parseJsonSpecValue(.{ .type = "anyref", .value = .{ .string = "null" } });
    const any_rt = toRuntimeValue(any_null);
    try std.testing.expect(any_rt == .anyref and any_rt.anyref == null);
    try std.testing.expect(compareValues(any_rt, any_null));

    // The parser forms that already converted exactly keep doing so.
    const nofunc_null = try W3CSuiteRunner.parseJsonSpecValue(.{ .type = "nullfuncref" });
    const nofunc_rt = toRuntimeValue(nofunc_null);
    try std.testing.expect(nofunc_rt == .funcref and nofunc_rt.funcref == null);
    try std.testing.expect(compareValues(nofunc_rt, nofunc_null));

    const func_null = try W3CSuiteRunner.parseJsonSpecValue(.{ .type = "funcref", .value = .{ .string = "null" } });
    const func_rt = toRuntimeValue(func_null);
    try std.testing.expect(func_rt == .funcref and func_rt.funcref == null);
    try std.testing.expect(compareValues(func_rt, func_null));

    const noextern_null = try W3CSuiteRunner.parseJsonSpecValue(.{ .type = "nullexternref" });
    const noextern_rt = toRuntimeValue(noextern_null);
    try std.testing.expect(noextern_rt == .externref and noextern_rt.externref == null);
    try std.testing.expect(compareValues(noextern_rt, noextern_null));

    const extern_null = try W3CSuiteRunner.parseJsonSpecValue(.{ .type = "externref", .value = .{ .string = "null" } });
    const extern_rt = toRuntimeValue(extern_null);
    try std.testing.expect(extern_rt == .externref and extern_rt.externref == null);
    try std.testing.expect(compareValues(extern_rt, extern_null));

    // The payloads no JSON form produces still convert to the null
    // of their own hierarchy when constructed directly.
    const eq_rt = toRuntimeValue(.{ .null_ref = .eqref });
    try std.testing.expect(eq_rt == .eqref and eq_rt.eqref == null);
    try std.testing.expect(compareValues(eq_rt, .{ .null_ref = .eqref }));

    const i31_rt = toRuntimeValue(.{ .null_ref = .i31ref });
    try std.testing.expect(i31_rt == .i31ref and i31_rt.i31ref == 0);
    try std.testing.expect(compareValues(i31_rt, .{ .null_ref = .i31ref }));

    const struct_rt = toRuntimeValue(.{ .null_ref = .structref });
    try std.testing.expect(struct_rt == .structref and struct_rt.structref == null);
    try std.testing.expect(compareValues(struct_rt, .{ .null_ref = .structref }));

    const array_rt = toRuntimeValue(.{ .null_ref = .arrayref });
    try std.testing.expect(array_rt == .arrayref and array_rt.arrayref == null);
    try std.testing.expect(compareValues(array_rt, .{ .null_ref = .arrayref }));

    const cont_rt = toRuntimeValue(.{ .null_ref = .contref });
    try std.testing.expect(cont_rt == .contref and cont_rt.contref == null);
    try std.testing.expect(compareValues(cont_rt, .{ .null_ref = .contref }));
}
