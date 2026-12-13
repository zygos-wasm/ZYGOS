const std = @import("std");
const zygos = @import("zygos");
const builtin = @import("builtin");

pub fn fuzz(data: [*c]const u8, size: usize) c_int {
    if (data == null or size == 0) return 0;
    const bytes = data[0..size];

    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    var mod = zygos.parseAndValidate(allocator, bytes) catch return 0;
    defer mod.deinit();

    var store_interp = zygos.Store.init(allocator);
    defer store_interp.deinit();
    var linker_interp = zygos.Linker.init(allocator);
    defer linker_interp.deinit();

    var inst_interp = zygos.instantiate(allocator, &store_interp, &mod, &linker_interp) catch return 0;
    defer inst_interp.deinit();

    var store_jit = zygos.Store.init(allocator);
    defer store_jit.deinit();
    var linker_jit = zygos.Linker.init(allocator);
    defer linker_jit.deinit();

    var inst_jit = zygos.instantiate(allocator, &store_jit, &mod, &linker_jit) catch return 0;
    defer inst_jit.deinit();

    const max_exports = 8;
    var count: usize = 0;

    for (inst_interp.exports) |exp| {
        if (count >= max_exports) break;
        if (exp.value == .func) {
            const func_addr = exp.value.func;
            const func_inst = store_interp.funcs.items[func_addr];
            const ft = switch (func_inst) {
                .wasm => |w| w.type,
                .host => |h| h.type,
            };

            var args = allocator.alloc(zygos.Value, ft.params.len) catch return 0;
            defer allocator.free(args);
            for (ft.params, 0..) |param_type, i| {
                args[i] = switch (param_type) {
                    .i32 => .{ .i32 = @as(i32, @bitCast(@as(u32, @truncate(size +% i)))) },
                    .i64 => .{ .i64 = @as(i64, @bitCast(@as(u64, size +% i))) },
                    .f32 => .{ .f32 = @as(f32, @floatFromInt(size % 100)) },
                    .f64 => .{ .f64 = @as(f64, @floatFromInt(size % 100)) },
                    .externref => .{ .externref = null },
                    .funcref => .{ .funcref = null },
                    else => .{ .i32 = 0 },
                };
            }

            const res_interp = zygos.vm.invokeFunction(allocator, &store_interp, func_addr, args);
            const res_jit = zygos.vm.invokeFunction(allocator, &store_jit, func_addr, args);

            if (res_interp) |vals_interp| {
                defer allocator.free(vals_interp);
                if (res_jit) |vals_jit| {
                    defer allocator.free(vals_jit);
                    if (vals_interp.len != vals_jit.len) {
                        @panic("Differential Fuzzing Failure: Return count mismatch");
                    }
                    for (vals_interp, 0..) |vi, idx| {
                        const vj = vals_jit[idx];
                        switch (vi) {
                            .i32 => |v1| if (vj.i32 != v1) @panic("i32 mismatch"),
                            .i64 => |v1| if (vj.i64 != v1) @panic("i64 mismatch"),
                            .f32 => |v1| {
                                if (!std.math.isNan(v1) or !std.math.isNan(vj.f32)) {
                                    if (@as(u32, @bitCast(v1)) != @as(u32, @bitCast(vj.f32))) @panic("f32 mismatch");
                                }
                            },
                            .f64 => |v1| {
                                if (!std.math.isNan(v1) or !std.math.isNan(vj.f64)) {
                                    if (@as(u64, @bitCast(v1)) != @as(u64, @bitCast(vj.f64))) @panic("f64 mismatch");
                                }
                            },
                            else => {},
                        }
                    }
                } else |_| {
                    @panic("Differential Fuzzing Failure: Interpreter succeeded but JIT trapped");
                }
            } else |_| {
                if (res_jit) |vals_jit| {
                    allocator.free(vals_jit);
                    @panic("Differential Fuzzing Failure: Interpreter trapped but JIT succeeded");
                } else |_| {}
            }
            count += 1;
        }
    }

    return 0;
}

comptime {
    if (!builtin.is_test) {
        @export(&LLVMFuzzerTestOneInput, .{ .name = "LLVMFuzzerTestOneInput", .linkage = .strong });
    }
}

fn LLVMFuzzerTestOneInput(data: [*c]const u8, size: usize) callconv(.c) c_int {
    return fuzz(data, size);
}
