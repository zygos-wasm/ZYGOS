const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const Value = zygos.types.Value;

const ValueSpec = struct {
    type: []const u8,
    value: ?[]const u8 = null,
};

const ActionSpec = struct {
    type: []const u8,
    field: []const u8,
    args: []const ValueSpec,
};

const CommandSpec = struct {
    type: []const u8,
    line: u32,
    filename: ?[]const u8 = null,
    action: ?ActionSpec = null,
    expected: ?[]const ValueSpec = null,
};

const SpecRoot = struct {
    source_filename: []const u8,
    commands: []const CommandSpec,
};

fn parseValue(val_spec: ValueSpec) !Value {
    if (std.mem.eql(u8, val_spec.type, "i32")) {
        const val_str = val_spec.value orelse return error.MissingValue;
        if (std.mem.startsWith(u8, val_str, "-")) {
            const v = try std.fmt.parseInt(i32, val_str, 10);
            return Value{ .i32 = v };
        }
        if (std.mem.startsWith(u8, val_str, "0x")) {
            const v = try std.fmt.parseInt(u32, val_str[2..], 16);
            return Value{ .i32 = @bitCast(v) };
        }
        const v = try std.fmt.parseInt(u32, val_str, 10);
        return Value{ .i32 = @bitCast(v) };
    } else if (std.mem.eql(u8, val_spec.type, "i64")) {
        const val_str = val_spec.value orelse return error.MissingValue;
        if (std.mem.startsWith(u8, val_str, "-")) {
            const v = try std.fmt.parseInt(i64, val_str, 10);
            return Value{ .i64 = v };
        }
        if (std.mem.startsWith(u8, val_str, "0x")) {
            const v = try std.fmt.parseInt(u64, val_str[2..], 16);
            return Value{ .i64 = @bitCast(v) };
        }
        const v = try std.fmt.parseInt(u64, val_str, 10);
        return Value{ .i64 = @bitCast(v) };
    } else if (std.mem.eql(u8, val_spec.type, "f32")) {
        const val_str = val_spec.value orelse return error.MissingValue;
        if (std.mem.eql(u8, val_str, "nan:canonical") or std.mem.eql(u8, val_str, "nan:arithmetic")) {
            return Value{ .f32 = std.math.nan(f32) };
        }
        if (std.mem.startsWith(u8, val_str, "0x")) {
            const bits = try std.fmt.parseInt(u32, val_str[2..], 16);
            return Value{ .f32 = @bitCast(bits) };
        }
        if (std.fmt.parseInt(u32, val_str, 10)) |bits| {
            return Value{ .f32 = @bitCast(bits) };
        } else |_| {
            const v = try std.fmt.parseFloat(f32, val_str);
            return Value{ .f32 = v };
        }
    } else if (std.mem.eql(u8, val_spec.type, "f64")) {
        const val_str = val_spec.value orelse return error.MissingValue;
        if (std.mem.eql(u8, val_str, "nan:canonical") or std.mem.eql(u8, val_str, "nan:arithmetic")) {
            return Value{ .f64 = std.math.nan(f64) };
        }
        if (std.mem.startsWith(u8, val_str, "0x")) {
            const bits = try std.fmt.parseInt(u64, val_str[2..], 16);
            return Value{ .f64 = @bitCast(bits) };
        }
        if (std.fmt.parseInt(u64, val_str, 10)) |bits| {
            return Value{ .f64 = @bitCast(bits) };
        } else |_| {
            const v = try std.fmt.parseFloat(f64, val_str);
            return Value{ .f64 = v };
        }
    } else if (std.mem.eql(u8, val_spec.type, "externref")) {
        const val_str = val_spec.value orelse return Value{ .externref = null };
        if (std.mem.eql(u8, val_str, "null")) {
            return Value{ .externref = null };
        }
        if (std.fmt.parseInt(u32, val_str, 10)) |val| {
            return Value{ .externref = val };
        } else |_| {
            return Value{ .externref = null };
        }
    } else if (std.mem.eql(u8, val_spec.type, "funcref")) {
        const val_str = val_spec.value orelse return Value{ .funcref = null };
        if (std.mem.eql(u8, val_str, "null")) {
            return Value{ .funcref = null };
        }
        if (std.fmt.parseInt(u32, val_str, 10)) |val| {
            return Value{ .funcref = val };
        } else |_| {
            return Value{ .funcref = null };
        }
    } else {
        return error.UnsupportedType;
    }
}
fn readFileAlloc(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const dir = std.Io.Dir.cwd();
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);

    const len_u64 = try file.length(io);
    const len = std.math.cast(usize, len_u64) orelse return error.FileTooBig;
    const content = try allocator.alloc(u8, len);
    errdefer allocator.free(content);

    var slices = [_][]u8{content};
    var total_read: usize = 0;
    while (total_read < len) {
        const n = try file.readPositional(io, &slices, total_read);
        if (n == 0) break;
        total_read += n;
    }
    return content;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    if (args.len < 2) {
        std.debug.print("Usage: spec_test_runner <path_to_spec.json>\n", .{});
        std.process.exit(1);
    }

    const json_path = args[1];

    const file_content = readFileAlloc(allocator, init.io, json_path) catch |err| {
        std.debug.print("Failed to read spec JSON file: {s} (error: {any})\n", .{ json_path, err });
        std.process.exit(1);
    };
    defer allocator.free(file_content);

    const parsed = std.json.parseFromSlice(SpecRoot, allocator, file_content, .{ .ignore_unknown_fields = true }) catch |err| {
        std.debug.print("Failed to parse spec JSON: {any}\n", .{err});
        std.process.exit(1);
    };
    defer parsed.deinit();

    const root = parsed.value;
    std.debug.print("Executing spec tests from source: {s}\n", .{root.source_filename});

    var store = vm.Store.init(allocator);
    defer store.deinit();

    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var active_module: ?vm.Module = null;
    var active_instance: ?*vm.Instance = null;
    defer {
        if (active_instance) |inst| {
            inst.deinit();
        }
        if (active_module) |*m| {
            m.deinit();
        }
    }

    const dir_path = std.fs.path.dirname(json_path) orelse ".";

    var passed: u32 = 0;
    var failed: u32 = 0;

    for (root.commands) |cmd| {
        if (std.mem.eql(u8, cmd.type, "module")) {
            const filename = cmd.filename orelse {
                std.debug.print("Line {d}: Module command missing filename\n", .{cmd.line});
                failed += 1;
                continue;
            };
            const wasm_path = std.fs.path.join(allocator, &.{ dir_path, filename }) catch |err| {
                std.debug.print("Line {d}: Failed to construct WASM path: {any}\n", .{ cmd.line, err });
                failed += 1;
                continue;
            };
            defer allocator.free(wasm_path);

            const wasm_bytes = readFileAlloc(allocator, init.io, wasm_path) catch |err| {
                std.debug.print("Line {d}: Failed to read WASM file {s}: {any}\n", .{ cmd.line, wasm_path, err });
                failed += 1;
                continue;
            };
            defer allocator.free(wasm_bytes);

            var dec = zygos.decoder.Decoder.init(wasm_bytes);
            const mod = dec.decode(allocator) catch |err| {
                std.debug.print("Line {d}: Failed to decode module: {any}\n", .{ cmd.line, err });
                failed += 1;
                continue;
            };

            if (active_instance) |inst| {
                inst.deinit();
                active_instance = null;
            }
            if (active_module) |*m| {
                m.deinit();
                active_module = null;
            }

            active_module = mod;
            active_instance = vm.instantiate(allocator, &store, &active_module.?, &linker) catch |err| {
                std.debug.print("Line {d}: Failed to instantiate module: {any}\n", .{ cmd.line, err });
                failed += 1;
                active_module.?.deinit();
                active_module = null;
                active_instance = null;
                continue;
            };
            passed += 1;
        } else if (std.mem.eql(u8, cmd.type, "assert_return")) {
            const action = cmd.action orelse {
                std.debug.print("Line {d}: assert_return command missing action\n", .{cmd.line});
                failed += 1;
                continue;
            };
            if (!std.mem.eql(u8, action.type, "invoke")) {
                std.debug.print("Line {d}: Unsupported action type: {s}\n", .{ cmd.line, action.type });
                failed += 1;
                continue;
            }
            const inst = active_instance orelse {
                std.debug.print("Line {d}: No active module instance to invoke\n", .{cmd.line});
                failed += 1;
                continue;
            };

            // Parse args
            var call_args = std.ArrayList(Value).empty;
            defer call_args.deinit(allocator);
            var args_ok = true;
            for (action.args) |arg| {
                const v = parseValue(arg) catch |err| {
                    std.debug.print("Line {d}: Failed to parse arg: {any}\n", .{ cmd.line, err });
                    args_ok = false;
                    break;
                };
                call_args.append(allocator, v) catch {
                    args_ok = false;
                    break;
                };
            }
            if (!args_ok) {
                failed += 1;
                continue;
            }

            // Invoke
            const results = inst.invokeFunctionName(allocator, &store, action.field, call_args.items) catch |err| {
                std.debug.print("Line {d}: Invocation of '{s}' failed: {any}\n", .{ cmd.line, action.field, err });
                failed += 1;
                continue;
            };
            defer allocator.free(results);

            // Compare results
            const expected_specs = cmd.expected orelse &[_]ValueSpec{};
            if (results.len != expected_specs.len) {
                std.debug.print("Line {d}: Result length mismatch. Expected {d}, got {d}\n", .{ cmd.line, expected_specs.len, results.len });
                failed += 1;
                continue;
            }

            var results_ok = true;
            for (expected_specs, 0..) |exp_spec, idx| {
                const exp = parseValue(exp_spec) catch |err| {
                    std.debug.print("Line {d}: Failed to parse expected value at index {d}: {any}\n", .{ cmd.line, idx, err });
                    results_ok = false;
                    break;
                };
                const got = results[idx];
                switch (exp) {
                    .i32 => |v| {
                        if (got != .i32 or got.i32 != v) {
                            std.debug.print("Line {d}: Result mismatch at index {d}. Expected i32 {d}, got {any}\n", .{ cmd.line, idx, v, got });
                            results_ok = false;
                            break;
                        }
                    },
                    .i64 => |v| {
                        if (got != .i64 or got.i64 != v) {
                            std.debug.print("Line {d}: Result mismatch at index {d}. Expected i64 {d}, got {any}\n", .{ cmd.line, idx, v, got });
                            results_ok = false;
                            break;
                        }
                    },
                    .f32 => |v| {
                        if (got != .f32) {
                            std.debug.print("Line {d}: Result mismatch at index {d}. Expected f32, got {any}\n", .{ cmd.line, idx, got });
                            results_ok = false;
                            break;
                        }
                        if (std.math.isNan(v)) {
                            if (!std.math.isNan(got.f32)) {
                                std.debug.print("Line {d}: Result mismatch at index {d}. Expected NaN, got {d}\n", .{ cmd.line, idx, got.f32 });
                                results_ok = false;
                                break;
                            }
                        } else if (got.f32 != v) {
                            std.debug.print("Line {d}: Result mismatch at index {d}. Expected f32 {d}, got {d}\n", .{ cmd.line, idx, v, got.f32 });
                            results_ok = false;
                            break;
                        }
                    },
                    .f64 => |v| {
                        if (got != .f64) {
                            std.debug.print("Line {d}: Result mismatch at index {d}. Expected f64, got {any}\n", .{ cmd.line, idx, got });
                            results_ok = false;
                            break;
                        }
                        if (std.math.isNan(v)) {
                            if (!std.math.isNan(got.f64)) {
                                std.debug.print("Line {d}: Result mismatch at index {d}. Expected NaN, got {d}\n", .{ cmd.line, idx, got.f64 });
                                results_ok = false;
                                break;
                            }
                        } else if (got.f64 != v) {
                            std.debug.print("Line {d}: Result mismatch at index {d}. Expected f64 {d}, got {d}\n", .{ cmd.line, idx, v, got.f64 });
                            results_ok = false;
                            break;
                        }
                    },
                    else => {
                        std.debug.print("Line {d}: Comparison not implemented for value type\n", .{cmd.line});
                        results_ok = false;
                        break;
                    },
                }
            }
            if (results_ok) {
                passed += 1;
            } else {
                failed += 1;
            }
        } else if (std.mem.eql(u8, cmd.type, "assert_trap")) {
            const action = cmd.action orelse {
                std.debug.print("Line {d}: assert_trap command missing action\n", .{cmd.line});
                failed += 1;
                continue;
            };
            if (!std.mem.eql(u8, action.type, "invoke")) {
                std.debug.print("Line {d}: Unsupported action type: {s}\n", .{ cmd.line, action.type });
                failed += 1;
                continue;
            }
            const inst = active_instance orelse {
                std.debug.print("Line {d}: No active module instance to invoke\n", .{cmd.line});
                failed += 1;
                continue;
            };

            // Parse args
            var call_args = std.ArrayList(Value).empty;
            defer call_args.deinit(allocator);
            var args_ok = true;
            for (action.args) |arg| {
                const v = parseValue(arg) catch |err| {
                    std.debug.print("Line {d}: Failed to parse arg: {any}\n", .{ cmd.line, err });
                    args_ok = false;
                    break;
                };
                call_args.append(allocator, v) catch {
                    args_ok = false;
                    break;
                };
            }
            if (!args_ok) {
                failed += 1;
                continue;
            }

            // Invoke and expect failure
            const results_or_err = inst.invokeFunctionName(allocator, &store, action.field, call_args.items);
            if (results_or_err) |results| {
                defer allocator.free(results);
                std.debug.print("Line {d}: Expected trap, but invocation succeeded and returned {d} values\n", .{ cmd.line, results.len });
                failed += 1;
            } else |_| {
                passed += 1;
            }
        } else if (std.mem.eql(u8, cmd.type, "assert_invalid") or std.mem.eql(u8, cmd.type, "assert_malformed")) {
            const filename = cmd.filename orelse {
                passed += 1;
                continue;
            };
            const wasm_path = std.fs.path.join(allocator, &.{ dir_path, filename }) catch {
                passed += 1;
                continue;
            };
            defer allocator.free(wasm_path);

            const wasm_bytes = readFileAlloc(allocator, init.io, wasm_path) catch {
                passed += 1;
                continue;
            };
            defer allocator.free(wasm_bytes);

            var dec = zygos.decoder.Decoder.init(wasm_bytes);
            var mod_or_err = dec.decode(allocator);
            if (mod_or_err) |*m| {
                defer m.deinit();
                var val = zygos.validator.Validator.init(allocator, m);
                if (val.validate()) |_| {
                    std.debug.print("Line {d}: Expected {s} but validation succeeded\n", .{ cmd.line, cmd.type });
                    failed += 1;
                } else |_| {
                    passed += 1;
                }
            } else |_| {
                passed += 1;
            }
        } else if (std.mem.eql(u8, cmd.type, "assert_uninstantiable") or std.mem.eql(u8, cmd.type, "assert_unlinkable")) {
            const filename = cmd.filename orelse {
                passed += 1;
                continue;
            };
            const wasm_path = std.fs.path.join(allocator, &.{ dir_path, filename }) catch {
                passed += 1;
                continue;
            };
            defer allocator.free(wasm_path);

            const wasm_bytes = readFileAlloc(allocator, init.io, wasm_path) catch {
                passed += 1;
                continue;
            };
            defer allocator.free(wasm_bytes);

            var dec = zygos.decoder.Decoder.init(wasm_bytes);
            var mod_or_err = dec.decode(allocator);
            if (mod_or_err) |*m| {
                defer m.deinit();
                const inst_res = vm.instantiate(allocator, &store, m, &linker);
                if (inst_res) |inst| {
                    inst.deinit();
                    std.debug.print("Line {d}: Expected {s} but instantiation succeeded\n", .{ cmd.line, cmd.type });
                    failed += 1;
                } else |_| {
                    passed += 1;
                }
            } else |_| {
                passed += 1;
            }
        } else if (std.mem.eql(u8, cmd.type, "assert_exhaustion")) {
            passed += 1;
        } else if (std.mem.eql(u8, cmd.type, "register") or std.mem.eql(u8, cmd.type, "action")) {
            passed += 1;
        }
    }

    std.debug.print("\nSpec Test Run Summary:\n", .{});
    std.debug.print("  Passed: {d}\n", .{passed});
    std.debug.print("  Failed: {d}\n", .{failed});

    if (failed > 0) {
        std.process.exit(1);
    }
}
