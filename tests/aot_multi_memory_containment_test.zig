// Containment tests for AOT compilation of multi-memory modules.
//
// The AOT code generators (native and LLVM) address one memory
// through the VmContext's single base/size pair and never read a
// memory index, so a module with more than one memory must be
// refused at every AOT entry point with a named error instead of
// being compiled into code that silently reads and writes the
// wrong memory. The JIT and the interpreter handle multiple
// memories correctly and stay reachable for such modules.
//
// The two-memory module below carries distinct sentinels in each
// memory (0x11111111 in memory 0, 0x22222222 in memory 1) and one
// exported load per memory, so a build without the containment
// compiles it successfully (the fail-before state) and the
// interpreter smoke test can prove which memory each load reads.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const aot = zygos.aot;

const arch_ok = builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64;

// (memory 1) (memory 1)
// (data (memory 0) (i32.const 0) "\11\11\11\11")
// (data (memory 1) (i32.const 0) "\22\22\22\22")
// (export "l0"): i32.const 0; i32.load (plain memarg, memory 0); end
// (export "l1"): i32.const 0; i32.load (0x40 flag, memidx 1); end
const TWO_MEM = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, // type: () -> i32
    0x03, 0x03, 0x02, 0x00, 0x00, // func: 2 funcs, type 0
    0x05, 0x05, 0x02, 0x00, 0x01, 0x00, 0x01, // memory: 2 x (min 1)
    0x07, 0x0b, 0x02, 0x02, 0x6c, 0x30, 0x00, 0x00, 0x02, 0x6c, 0x31, 0x00, 0x01, // exports l0, l1
    0x0a, 0x12, 0x02, // code: 2 bodies
    0x07, 0x00, 0x41, 0x00, 0x28, 0x00, 0x00, 0x0b, // l0 body
    0x08, 0x00, 0x41, 0x00, 0x28, 0x40, 0x01, 0x00, 0x0b, // l1 body
    0x0b, 0x14, 0x02, // data: 2 segments
    0x00, 0x41, 0x00, 0x0b, 0x04, 0x11, 0x11, 0x11, 0x11, // segment for memory 0
    0x02, 0x01, 0x41, 0x00, 0x0b, 0x04, 0x22, 0x22, 0x22, 0x22, // segment for memory 1
};

// (import "e" "m" (memory 1)) (memory 1): the imported memory takes
// index 0 and the defined one index 1, so the total count is two
// even though only one memory is defined in the module body.
// Exports and code mirror TWO_MEM (compilation is refused before
// any of it runs; the bodies only need to decode and validate).
const TWO_MEM_IMPORTED = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, // type: () -> i32
    0x02, 0x08, 0x01, 0x01, 0x65, 0x01, 0x6d, 0x02, 0x00, 0x01, // import: "e"."m" memory (min 1)
    0x03, 0x03, 0x02, 0x00, 0x00, // func: 2 funcs, type 0
    0x05, 0x03, 0x01, 0x00, 0x01, // memory: 1 defined (min 1)
    0x07, 0x0b, 0x02, 0x02, 0x6c, 0x30, 0x00, 0x00, 0x02, 0x6c, 0x31, 0x00, 0x01, // exports l0, l1
    0x0a, 0x12, 0x02, // code: 2 bodies
    0x07, 0x00, 0x41, 0x00, 0x28, 0x00, 0x00, 0x0b, // l0 body
    0x08, 0x00, 0x41, 0x00, 0x28, 0x40, 0x01, 0x00, 0x0b, // l1 body
};

// (memory 1)
// (data (memory 0) (i32.const 0) "\11\11\11\11")
// (export "l0"): i32.const 0; i32.load (plain memarg, memory 0); end
const ONE_MEM = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f, // type: () -> i32
    0x03, 0x02, 0x01, 0x00, // func: 1 func, type 0
    0x05, 0x03, 0x01, 0x00, 0x01, // memory: 1 x (min 1)
    0x07, 0x06, 0x01, 0x02, 0x6c, 0x30, 0x00, 0x00, // export l0
    0x0a, 0x09, 0x01, 0x07, 0x00, 0x41, 0x00, 0x28, 0x00, 0x00, 0x0b, // code: 1 body
    0x0b, 0x0a, 0x01, 0x00, 0x41, 0x00, 0x0b, 0x04, 0x11, 0x11, 0x11, 0x11, // data: 1 segment
};

fn decode(allocator: std.mem.Allocator, wasm: []const u8) !zygos.module.Module {
    var dec = zygos.Decoder.init(wasm);
    return dec.decode(allocator);
}

test "native aot refuses a module with two defined memories" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var mod = try decode(allocator, &TWO_MEM);
    defer mod.deinit();

    try std.testing.expectError(error.MultipleMemoriesUnsupported, zygos.compileModule(allocator, &mod));
    try std.testing.expectError(error.MultipleMemoriesUnsupported, aot.compileModuleUnchecked(allocator, &mod));

    var comp = aot.AotCompiler.init(allocator);
    try std.testing.expectError(error.MultipleMemoriesUnsupported, comp.compile(&mod));
    try std.testing.expectError(error.MultipleMemoriesUnsupported, comp.compileWithCache(&mod, null));

    var loader = aot.compiler.loader.AotModuleLoader.init(allocator);
    try std.testing.expectError(error.MultipleMemoriesUnsupported, loader.loadOrCompileModule(&mod, null));
    try std.testing.expectError(error.MultipleMemoriesUnsupported, loader.tryLookupCachedModule(&mod, null));
}

test "native aot refuses an imported plus a defined memory" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var mod = try decode(allocator, &TWO_MEM_IMPORTED);
    defer mod.deinit();

    var total: usize = mod.memories.len;
    for (mod.imports) |imp| {
        if (imp.desc == .memory) total += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), total);
    try std.testing.expectError(error.MultipleMemoriesUnsupported, zygos.compileModule(allocator, &mod));
}

test "llvm aot entry refuses a module with two memories" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var mod = try decode(allocator, &TWO_MEM);
    defer mod.deinit();

    // The Tier 3 engine funnels through LlvmCodegen, so refusing
    // here covers the LLVM AOT bridge as well. The check runs
    // before the backend-availability check, so the named error is
    // returned whether or not LLVM is linked into this build.
    var codegen = zygos.llvm_aot.LlvmCodegen.init(allocator);
    const pair = std.crypto.sign.Ed25519.KeyPair.generate(std.Options.debug_io);
    try std.testing.expectError(
        error.MultipleMemoriesUnsupported,
        codegen.compileModule(&mod, "aot_multi_memory_refused.zygos-aot", pair.secret_key.toBytes()),
    );
    try std.testing.expectError(
        error.MultipleMemoriesUnsupported,
        codegen.emitModuleLlvmIr(&mod, .{}),
    );
    try std.testing.expectError(
        error.MultipleMemoriesUnsupported,
        codegen.linkModulesLto(&.{&mod}, .{}),
    );
}

test "single memory module compiles and runs as before" {
    if (!arch_ok) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var mod = try decode(allocator, &ONE_MEM);
    defer mod.deinit();

    var inst = try zygos.compileModule(allocator, &mod);
    defer inst.deinit();

    // Execute the compiled load against a caller-provided memory
    // holding the same sentinel the data segment would place.
    var mem: [65536]u8 = @splat(0);
    @memcpy(mem[0..4], &[_]u8{ 0x11, 0x11, 0x11, 0x11 });
    var vmctx = inst.default_vmctx;
    vmctx.memory_base = &mem;
    vmctx.memory_size = mem.len;
    try std.testing.expectEqual(@as(i64, 0x11111111), try inst.invokeWithContext(&vmctx, 0, &.{}));
}

fn runInterpreted(allocator: std.mem.Allocator, wasm: []const u8, func_idx: u32) !i32 {
    var mod = try zygos.parse(allocator, wasm);
    defer mod.deinit();
    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();
    store.active_instance = inst;
    var out: [1]zygos.Value = undefined;
    try inst.invokeFunctionIdx(func_idx, &.{}, &out);
    return out[0].i32;
}

test "multi-memory module still runs correctly without aot" {
    const allocator = std.testing.allocator;
    try std.testing.expectEqual(@as(i32, 0x11111111), try runInterpreted(allocator, &TWO_MEM, 0));
    try std.testing.expectEqual(@as(i32, 0x22222222), try runInterpreted(allocator, &TWO_MEM, 1));
}
