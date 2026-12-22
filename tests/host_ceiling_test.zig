//! host_ceiling_test.zig — the host memory ceiling outside the OCI
//! path. The OCI runtime has always been able to cap a workload's
//! store through Store.initLimited; this test pins the same ceiling
//! at the doors a host actually uses without OCI: the public Zig
//! API, the C API store constructor, the REPL session and the
//! preinit entry point. Each limited arm drives a module whose
//! single memory page (64 KiB) exceeds a 10 KiB ceiling and expects
//! error.OutOfMemory at instantiation; each control arm runs the
//! same module with no ceiling and expects success.

const std = @import("std");
const zygos = @import("zygos");
const testing = std.testing;

// A module with one exported memory of exactly one page and no
// functions: instantiation must allocate the page through the
// store allocator.
const one_page_module = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, // magic, version
    0x05, 0x04, 0x01, 0x01, 0x01, 0x01, // memory: count 1, limits has-max, min 1, max 1
    0x07, 0x0a, 0x01, 0x06, 'm', 'e', 'm', 'o', 'r', 'y', 0x02, 0x00, // export "memory"
};

const ceiling: usize = 10 * 1024;

test "host ceiling binds instantiation through the public Zig API" {
    const alloc = testing.allocator;
    var mod = try zygos.parseAndValidate(alloc, &one_page_module);
    defer mod.deinit();

    var linker = zygos.Linker.init(alloc);
    defer linker.deinit();

    var limited = try zygos.Store.initLimited(alloc, ceiling);
    defer limited.deinit();
    try testing.expectError(error.OutOfMemory, zygos.instantiate(limited.allocator, &limited, &mod, &linker));

    var plain = zygos.Store.init(alloc);
    defer plain.deinit();
    const inst = try zygos.instantiate(plain.allocator, &plain, &mod, &linker);
    defer inst.deinit();
    try testing.expectEqual(@as(usize, 1), plain.mems.items.len);
}

test "host ceiling binds instantiation through the C API" {
    const limited = zygos.ffi.zygos_store_init_limited(ceiling) orelse return error.TestUnexpectedResult;
    defer zygos.ffi.zygos_store_deinit(limited);
    const plain = zygos.ffi.zygos_store_init() orelse return error.TestUnexpectedResult;
    defer zygos.ffi.zygos_store_deinit(plain);
    const linker = zygos.ffi.zygos_linker_init() orelse return error.TestUnexpectedResult;
    defer zygos.ffi.zygos_linker_deinit(linker);

    var mod: ?*zygos.Module = null;
    try testing.expectEqual(@as(i32, 0), zygos.ffi.zygos_module_decode(@as([*]const u8, &one_page_module), one_page_module.len, &mod));
    const module = mod orelse return error.TestUnexpectedResult;
    defer zygos.ffi.zygos_module_deinit(module);

    var inst: ?*zygos.Instance = null;
    try testing.expectEqual(@as(i32, 1), zygos.ffi.zygos_instantiate(limited, module, linker, &inst));
    try testing.expect(inst == null);
    try testing.expectEqual(@as(i32, 0), zygos.ffi.zygos_instantiate(plain, module, linker, &inst));
    const plain_inst = inst orelse return error.TestUnexpectedResult;
    zygos.ffi.zygos_instance_deinit(plain_inst);
}

test "host ceiling binds module loads in the REPL session" {
    const alloc = testing.allocator;
    const cli_repl = zygos.v3_omnipresent.cli_repl;

    var limited_session = cli_repl.ReplSession.init(alloc, std.Options.debug_io);
    defer limited_session.deinit();
    limited_session.memory_limit = ceiling;
    try testing.expectError(error.OutOfMemory, limited_session.loadBytes(&one_page_module, "probe"));
    try testing.expect(limited_session.store == null);

    var plain_session = cli_repl.ReplSession.init(alloc, std.Options.debug_io);
    defer plain_session.deinit();
    try plain_session.loadBytes(&one_page_module, "probe");
    try testing.expect(plain_session.store != null);
}

test "host ceiling binds the preinit initializer run" {
    const alloc = testing.allocator;
    const cli_preinit = zygos.v3_omnipresent.cli_preinit;
    // The preinit probe module of cli_preinit's own test: one memory
    // page, a wizer.initialize that writes it, two getter exports.
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x08, 0x02, 0x60, 0x00, 0x00, 0x60, 0x00,
        0x01, 0x7f, 0x03, 0x04, 0x03, 0x00, 0x01, 0x01,
        0x05, 0x03, 0x01, 0x00, 0x01, 0x06, 0x06, 0x01,
        0x7f, 0x01, 0x41, 0x05, 0x0b, 0x07, 0x29, 0x03,
        0x10, 'w',  'i',  'z',  'e',  'r',  '.',  'i',
        'n',  'i',  't',  'i',  'a',  'l',  'i',  'z',
        'e',  0x00, 0x00, 0x08, 'g',  'e',  't',  '_',
        'g',  'l',  'o',  'b',  0x00, 0x01, 0x07, 'g',
        'e',  't',  '_',  'm',  'e',  'm',  0x00, 0x02,
        0x0a, 0x1c, 0x03, 0x0d, 0x00, 0x41, 0x10, 0x41,
        0x2a, 0x36, 0x02, 0x00, 0x41, 0x21, 0x24, 0x00,
        0x0b, 0x04, 0x00, 0x23, 0x00, 0x0b, 0x07, 0x00,
        0x41, 0x10, 0x28, 0x02, 0x00, 0x0b,
    };
    try testing.expectError(error.OutOfMemory, cli_preinit.preinitWasmBytesWithLimit(alloc, &wasm, null, ceiling));
    const out = try cli_preinit.preinitWasmBytes(alloc, &wasm, null);
    defer alloc.free(out);
}
