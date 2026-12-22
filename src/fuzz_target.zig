const std = @import("std");
const zygos = @import("zygos");

// This target runs the threaded engine under sanitizers. By default the
// Zig standard library installs a thread-local alternate signal stack on
// every spawned thread (std.options.signal_stack_size, 256 KiB in
// Zig 0.17.1), replacing the alternate stack AddressSanitizer installed
// for that thread. When the thread exits, ASan tries to unmap the
// current alternate stack assuming it is its own mapping; the
// thread-local array is not a mapping, the munmap fails, and ASan
// aborts the whole process. Opt this target out of the std signal
// stack: the engine installs its own alternate stacks where it needs
// them (src/vm/threads.zig), and nothing in this harness relies on the
// std stack-trace signal stack.
pub const std_options: std.Options = .{
    .signal_stack_size = null,
};

export fn LLVMFuzzerTestOneInput(data: [*c]const u8, size: usize) c_int {
    if (data == null or size == 0) return 0;
    const bytes = data[0..size];

    // Use a backing allocator that won't panic on OOM directly if we can,
    // though for fuzzing page_allocator is standard. We use an arena to clear fast.
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    // 1. Decode & Validate (Catching structural/semantic errors)
    var mod = zygos.parseAndValidate(allocator, bytes) catch return 0;
    defer mod.deinit();

    // 2. Setup separate Interpreter and JIT stores for true differential execution
    var store_interp = zygos.Store.init(allocator);
    defer store_interp.deinit();
    var linker_interp = zygos.Linker.init(allocator);
    defer linker_interp.deinit();

    var instance_interp = zygos.vm.instantiateUnchecked(allocator, &store_interp, &mod, &linker_interp) catch return 0;
    defer instance_interp.deinit();

    var store_jit = zygos.Store.init(allocator);
    defer store_jit.deinit();
    var linker_jit = zygos.Linker.init(allocator);
    defer linker_jit.deinit();

    var instance_jit = zygos.vm.instantiateUnchecked(allocator, &store_jit, &mod, &linker_jit) catch return 0;
    defer instance_jit.deinit();

    const jit_disp = if (zygos.has_native_jit) (zygos.jit.compileModuleJitUnchecked(allocator, &mod, false, false) catch null) else null;
    defer if (jit_disp) |d| {
        if (comptime zygos.has_native_jit) {
            d.detachFromStore(&store_jit);
            if (d.decRef()) {
                d.deinit();
                allocator.destroy(d);
            }
        }
    };
    if (comptime zygos.has_native_jit) {
        if (jit_disp) |d| d.attachToStore(&store_jit);
    }

    const max_exports_to_test = 5;
    var tested: usize = 0;

    for (mod.exports) |exp| {
        if (tested >= max_exports_to_test) break;
        if (exp.desc == .func) {
            var imported_funcs: u32 = 0;
            for (mod.imports) |imp| {
                if (imp.desc == .func) imported_funcs += 1;
            }

            var type_idx: u32 = 0;
            if (exp.desc.func < imported_funcs) {
                var cur_import: u32 = 0;
                for (mod.imports) |imp| {
                    if (imp.desc == .func) {
                        if (cur_import == exp.desc.func) {
                            type_idx = imp.desc.func;
                            break;
                        }
                        cur_import += 1;
                    }
                }
            } else {
                const local_idx = exp.desc.func - imported_funcs;
                if (local_idx >= mod.functions.len) continue;
                type_idx = mod.functions[local_idx];
            }
            if (type_idx >= mod.types.len) continue;
            const func_type = mod.types[type_idx].def.func;
            if (func_type.params.len == 0) {
                const results_interp = allocator.alloc(zygos.Value, func_type.results.len) catch return 0;
                defer allocator.free(results_interp);
                const results_jit = allocator.alloc(zygos.Value, func_type.results.len) catch return 0;
                defer allocator.free(results_jit);

                const interp_res = instance_interp.invokeFunctionIdx(exp.desc.func, &.{}, results_interp);
                const jit_res = instance_jit.invokeFunctionIdx(exp.desc.func, &.{}, results_jit);

                // Differential Check: Both must trap or both must succeed.
                if (interp_res) |_| {
                    if (jit_res) |_| {
                        // Compare returned values
                        var i: usize = 0;
                        while (i < func_type.results.len) : (i += 1) {
                            if (!std.meta.eql(results_interp[i], results_jit[i])) {
                                @panic("Differential Fuzzing Failure: Return value mismatch between execution passes!");
                            }
                        }
                    } else |_| {
                        @panic("Differential Fuzzing Failure: Interpreter succeeded, but JIT/second pass trapped!");
                    }
                } else |interp_err| {
                    if (jit_res) |_| {
                        @panic("Differential Fuzzing Failure: Interpreter trapped, but JIT/second pass succeeded!");
                    } else |jit_err| {
                        // Both trapped, must be same trap
                        if (interp_err != jit_err) {
                            @panic("Differential Fuzzing Failure: Trap mismatch between execution passes!");
                        }
                    }
                }
            }
        }
        tested += 1;
    }

    return 0;
}
