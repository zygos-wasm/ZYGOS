const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

test "Tail Call Optimization - Deep Mutual Recursion" {
    const allocator = std.testing.allocator;
    var store = zygos.Store.init(allocator);
    defer store.deinit();

    // Module with tail recursive countdown function:
    // func 0 (n: i32) -> i32:
    //   if n == 0 return 42;
    //   return_call 0 (n - 1);
    const bytecode = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, // Magic & Version
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F, // Type () -> i32
        0x03, 0x02, 0x01, 0x00, // Function 0 has type 0
        0x07, 0x0A, 0x01, 0x06, 'c', 'o', 'u', 'n', 't', 'd', 0x00, 0x00, // Export "countd"
        0x0A, 0x14, 0x01, 0x12, 0x00, // Code section
        0x20, 0x00, // local.get 0
        0x45, // i32.eqz
        0x04, 0x7F, // if (result i32)
        0x41, 0x2A, //   i32.const 42
        0x05, // else
        0x20, 0x00, //   local.get 0
        0x41, 0x01, //   i32.const 1
        0x6B, //   i32.sub
        0x12, 0x00, //   return_call 0
        0x0B, // end if
        0x0B, // end func
    };

    var dec = zygos.Decoder.init(bytecode);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    var instance = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    // Invoke countdown with 50,000 iterations (exceeds standard stack depth of 1024 frames)
    var results: [1]zygos.Value = undefined;
    const args = [_]zygos.Value{.{ .i32 = 50_000 }};
    _ = try instance.invokeFunctionIdx(0, &args, &results);

    try std.testing.expectEqual(@as(i32, 42), results[0].i32);
}

test "Native JIT Host Parity: 6-Arg Call, 8-Field WasmGC & Intra-JIT EH Without Deopt" {
    const allocator = std.testing.allocator;
    const jit = zygos.jit;

    const host_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x24, 0x04, 0x60, 0x06, 0x7F, 0x7F, 0x7F,
        0x7F, 0x7F, 0x7F, 0x01, 0x7F, 0x60, 0x00, 0x01,
        0x7F, 0x5F, 0x08, 0x7F, 0x01, 0x7F, 0x01, 0x7F,
        0x01, 0x7F, 0x01, 0x7F, 0x01, 0x7F, 0x01, 0x7F,
        0x01, 0x7F, 0x01, 0x5E, 0x7F, 0x01, 0x03, 0x03,
        0x02, 0x00, 0x01, 0x0A, 0x62, 0x02, 0x22, 0x00,
        0x20, 0x00, 0x20, 0x01, 0x41, 0x02, 0x6C, 0x6A,
        0x20, 0x02, 0x41, 0x03, 0x6C, 0x6A, 0x20, 0x03,
        0x41, 0x04, 0x6C, 0x6A, 0x20, 0x04, 0x41, 0x05,
        0x6C, 0x6A, 0x20, 0x05, 0x41, 0x06, 0x6C, 0x6A,
        0x0B, 0x3D, 0x01, 0x01, 0x6B, 0x41, 0x01, 0x41,
        0x02, 0x41, 0x03, 0x41, 0x04, 0x41, 0x05, 0x41,
        0x06, 0x10, 0x00, 0x41, 0x0A, 0x41, 0x0B, 0x41,
        0x0C, 0x41, 0x0D, 0x41, 0x0E, 0x41, 0x0F, 0x41,
        0x10, 0x41, 0x11, 0xFB, 0x00, 0x02, 0x22, 0x00,
        0xFB, 0x02, 0x02, 0x00, 0x6A, 0x20, 0x00, 0xFB,
        0x02, 0x02, 0x07, 0x6A, 0x41, 0x05, 0x41, 0x04,
        0xFB, 0x06, 0x03, 0xFB, 0x0F, 0x6A, 0x0B,
    };
    var mod = try zygos.parseAndValidate(allocator, &host_wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try jit.compileModuleJit(allocator, &mod, false);
    defer {
        disp.detachFromStore(&store);
        if (disp.decRef()) {
            disp.deinit();
            allocator.destroy(disp);
        }
    }
    disp.attachToStore(&store);
    try std.testing.expectEqual(@as(usize, 0), disp.deopt_metadata.count());
    try std.testing.expectEqual(@as(i64, 122), try disp.invoke(&store, 1, &.{}));

    const eh_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x09, 0x02, 0x60, 0x01, 0x7F, 0x00, 0x60,
        0x00, 0x01, 0x7F, 0x03, 0x03, 0x02, 0x01, 0x01,
        0x0D, 0x03, 0x01, 0x00, 0x00, 0x0A, 0x21, 0x02,
        0x08, 0x00, 0x41, 0x2D, 0x08, 0x00, 0x41, 0x00,
        0x0B, 0x16, 0x00, 0x06, 0x7F, 0x10, 0x00, 0x07,
        0x00, 0x41, 0x17, 0x6A, 0x0B, 0x06, 0x7F, 0x41,
        0x0A, 0x08, 0x00, 0x07, 0x00, 0x0B, 0x6A, 0x0B,
    };
    var eh_mod = try zygos.parseAndValidate(allocator, &eh_wasm);
    defer eh_mod.deinit();
    var eh_store = zygos.Store.init(allocator);
    defer eh_store.deinit();
    var eh_linker = zygos.Linker.init(allocator);
    defer eh_linker.deinit();
    const eh_inst = try zygos.instantiate(allocator, &eh_store, &eh_mod, &eh_linker);
    defer eh_inst.deinit();
    eh_store.active_instance = eh_inst;

    const eh_disp = try jit.compileModuleJit(allocator, &eh_mod, false);
    defer {
        eh_disp.detachFromStore(&eh_store);
        if (eh_disp.decRef()) {
            eh_disp.deinit();
            allocator.destroy(eh_disp);
        }
    }
    eh_disp.attachToStore(&eh_store);
    try std.testing.expectEqual(@as(usize, 0), eh_disp.deopt_metadata.count());
    try std.testing.expectEqual(@as(i64, 78), try eh_disp.invoke(&eh_store, 1, &.{}));
}

test "Tail Call Execution - return_call with 6 args on the JIT path" {
    const allocator = std.testing.allocator;
    // func 0: (i32, i32, i32, i32, i32, i32) -> i32 = a0 + 2*a1 + 3*a2 + 4*a3 + 5*a4 + 6*a5
    // func 1: () -> i32 = return_call 0 (1, 2, 3, 4, 5, 6) = 91
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0F, 0x02, 0x60, 0x06, 0x7F, 0x7F, 0x7F,
        0x7F, 0x7F, 0x7F, 0x01, 0x7F, 0x60, 0x00, 0x01,
        0x7F, 0x03, 0x03, 0x02, 0x00, 0x01, 0x0A, 0x35,
        0x02, 0x22, 0x00, 0x20, 0x00, 0x20, 0x01, 0x41,
        0x02, 0x6C, 0x6A, 0x20, 0x02, 0x41, 0x03, 0x6C,
        0x6A, 0x20, 0x03, 0x41, 0x04, 0x6C, 0x6A, 0x20,
        0x04, 0x41, 0x05, 0x6C, 0x6A, 0x20, 0x05, 0x41,
        0x06, 0x6C, 0x6A, 0x0B, 0x10, 0x00, 0x41, 0x01,
        0x41, 0x02, 0x41, 0x03, 0x41, 0x04, 0x41, 0x05,
        0x41, 0x06, 0x12, 0x00, 0x0B,
    };
    var mod = try zygos.parseAndValidate(allocator, &wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    defer {
        disp.detachFromStore(&store);
        if (disp.decRef()) {
            disp.deinit();
            allocator.destroy(disp);
        }
    }
    disp.attachToStore(&store);
    // On ARM64 the selector lowers return_call with up to 6 params to the
    // native tail_call_direct: no deopt site may exist for this module.
    // (The x86_64 Windows selector caps register tail calls at 3 params
    // and deopts the rest, so the count is only pinned on aarch64.)
    if (builtin.cpu.arch == .aarch64) {
        try std.testing.expectEqual(@as(usize, 0), disp.deopt_metadata.count());
    }
    try std.testing.expectEqual(@as(i64, 91), try disp.invoke(&store, 1, &.{}));
}

test "Tail Call Execution - return_call_indirect with 4 args on the JIT path" {
    const allocator = std.testing.allocator;
    // table[0] = func 0: (i32, i32, i32, i32) -> i32 = a0 + 2*a1 + 3*a2 + 4*a3
    // func 1: () -> i32 = return_call_indirect (10, 20, 30, 40, index 0) = 300
    // arg_len = 3 is the widest indirect tail call the ARM64 selector
    // lowers natively (arg0 + 3 extra args); it exercises the
    // indirect_arg0 store of tail_call_indirect_ic by execution.
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0D, 0x02, 0x60, 0x04, 0x7F, 0x7F, 0x7F,
        0x7F, 0x01, 0x7F, 0x60, 0x00, 0x01, 0x7F, 0x03,
        0x03, 0x02, 0x00, 0x01, 0x04, 0x04, 0x01, 0x70,
        0x00, 0x01, 0x09, 0x07, 0x01, 0x00, 0x41, 0x00,
        0x0B, 0x01, 0x00, 0x0A, 0x28, 0x02, 0x16, 0x00,
        0x20, 0x00, 0x20, 0x01, 0x41, 0x02, 0x6C, 0x6A,
        0x20, 0x02, 0x41, 0x03, 0x6C, 0x6A, 0x20, 0x03,
        0x41, 0x04, 0x6C, 0x6A, 0x0B, 0x0F, 0x00, 0x41,
        0x0A, 0x41, 0x14, 0x41, 0x1E, 0x41, 0x28, 0x41,
        0x00, 0x13, 0x00, 0x00, 0x0B,
    };
    var mod = try zygos.parseAndValidate(allocator, &wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    defer {
        disp.detachFromStore(&store);
        if (disp.decRef()) {
            disp.deinit();
            allocator.destroy(disp);
        }
    }
    disp.attachToStore(&store);
    if (builtin.cpu.arch == .aarch64) {
        try std.testing.expectEqual(@as(usize, 0), disp.deopt_metadata.count());
    }
    try std.testing.expectEqual(@as(i64, 300), try disp.invoke(&store, 1, &.{}));
}

test "Tail Call Execution - return_call_ref with 1 arg on the JIT path" {
    const allocator = std.testing.allocator;
    // func 0: (i32) -> i32 = a0 * 6 (declared in a declarative element
    // segment so ref.func 0 is valid)
    // func 1: () -> i32 = return_call_ref (7, ref.func 0) = 42
    // Exercises the indirect_arg0 store of tail_call_ref_helper by
    // execution (arg0 present, so the store is emitted).
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0A, 0x02, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x60, 0x00, 0x01, 0x7F, 0x03, 0x03, 0x02, 0x00,
        0x01, 0x09, 0x05, 0x01, 0x03, 0x00, 0x01, 0x00,
        0x0A, 0x12, 0x02, 0x07, 0x00, 0x20, 0x00, 0x41,
        0x06, 0x6C, 0x0B, 0x08, 0x00, 0x41, 0x07, 0xD2,
        0x00, 0x15, 0x00, 0x0B,
    };
    var mod = try zygos.parseAndValidate(allocator, &wasm);
    defer mod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;

    const disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
    defer {
        disp.detachFromStore(&store);
        if (disp.decRef()) {
            disp.deinit();
            allocator.destroy(disp);
        }
    }
    disp.attachToStore(&store);
    if (builtin.cpu.arch == .aarch64) {
        try std.testing.expectEqual(@as(usize, 0), disp.deopt_metadata.count());
    }
    try std.testing.expectEqual(@as(i64, 42), try disp.invoke(&store, 1, &.{}));
}
