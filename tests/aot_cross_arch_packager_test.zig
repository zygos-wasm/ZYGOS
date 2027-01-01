const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const aot = zygos.aot;
const packager = aot.standalone_packager;
const v3 = zygos.v3_omnipresent;

const mul42_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03,
    0x02, 0x01, 0x00, 0x07, 0x08, 0x01, 0x04, 'm',
    'a',  'i',  'n',  0x00, 0x00, 0x0A, 0x09, 0x01,
    0x07, 0x00, 0x41, 0x06, 0x41, 0x07, 0x6C, 0x0B,
};

// func 0: helper() -> 6
// func 1: main() -> call 0 * 7
const call42_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03,
    0x03, 0x02, 0x00, 0x00, 0x07, 0x08, 0x01, 0x04,
    'm',  'a',  'i',  'n',  0x00, 0x01, 0x0A, 0x0E,
    0x02, 0x04, 0x00, 0x41, 0x06, 0x0B, 0x07, 0x00,
    0x10, 0x00, 0x41, 0x07, 0x6C, 0x0B,
};

const import_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x02,
    0x09, 0x01, 0x03, 'e',  'n',  'v',  0x01, 'f',
    0x00, 0x00, 0x03, 0x02, 0x01, 0x00, 0x07, 0x08,
    0x01, 0x04, 'm',  'a',  'i',  'n',  0x00, 0x01,
    0x0A, 0x06, 0x01, 0x04, 0x00, 0x10, 0x00, 0x0B,
};

const empty_wasm = [_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 };

fn decodeBlTarget(insn: u32, pc: usize) !usize {
    if ((insn & 0xFC00_0000) != 0x9400_0000) return error.TestUnexpectedResult;
    const raw: u26 = @truncate(insn);
    const imm: i26 = @bitCast(raw);
    const target_i64 = @as(i64, @intCast(pc)) + @as(i64, imm) * 4;
    return @intCast(target_i64);
}

fn tmpFilePath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &path_buf);
    return std.fs.path.join(allocator, &.{ path_buf[0..len], name });
}

test "packageAotInstance rejects foreign target architecture" {
    if (comptime !zygos.has_native_jit) return;
    if (comptime builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;

    var dec = zygos.Decoder.init(&mul42_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var inst = try aot.compileModule(allocator, &mod);
    defer inst.deinit();

    try std.testing.expectError(
        error.TargetArchitectureMismatch,
        packager.packageAotInstance(allocator, &inst, 0, .elf64_aarch64),
    );
}

test "packageCompiledCode rejects architecture mismatch in both directions" {
    if (comptime !zygos.has_native_jit) return;
    const allocator = std.testing.allocator;
    const offsets = [_]usize{0};
    const dummy = [_]u8{ 0xC0, 0x03, 0x5F, 0xD6 };

    try std.testing.expectError(
        error.TargetArchitectureMismatch,
        packager.packageCompiledCode(allocator, &dummy, &offsets, 0, .x86_64, 0, .elf64_aarch64),
    );
    try std.testing.expectError(
        error.TargetArchitectureMismatch,
        packager.packageCompiledCode(allocator, &dummy, &offsets, 0, .aarch64, 0, .elf64_x86_64),
    );
    try std.testing.expectError(
        error.TargetArchitectureMismatch,
        packager.packageCompiledCode(allocator, &dummy, &offsets, 0, .aarch64, 0, .pe32_plus_x86_64),
    );
}

test "packageWasmExecutable refuses silent raw fallback and creates no artifact" {
    if (comptime !zygos.has_native_jit) return;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const empty_path = try tmpFilePath(allocator, &tmp, "empty.elf");
    defer allocator.free(empty_path);
    // The x86_64 target is producible only on x86_64 hosts: there the
    // request reaches packaging and the missing entry decides. On any
    // other host the packager refuses the request itself with
    // TargetArchitectureMismatch before entry resolution. Both are hard
    // refusals and neither may create an artifact.
    const empty_expected: anyerror = if (builtin.cpu.arch == .x86_64)
        error.NoEntryFunction
    else
        error.TargetArchitectureMismatch;
    try std.testing.expectError(
        empty_expected,
        v3.StandaloneAotCompiler.packageWasmExecutable(allocator, &empty_wasm, empty_path, null, .elf64_x86_64),
    );
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().openFile(std.Options.debug_io, empty_path, .{}),
    );

    const missing_fn_path = try tmpFilePath(allocator, &tmp, "missing.elf");
    defer allocator.free(missing_fn_path);
    try std.testing.expectError(
        error.NoEntryFunction,
        v3.StandaloneAotCompiler.packageWasmExecutable(allocator, &mul42_wasm, missing_fn_path, "nope", .elf64_aarch64),
    );
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().openFile(std.Options.debug_io, missing_fn_path, .{}),
    );

    const imp_path = try tmpFilePath(allocator, &tmp, "imp.elf");
    defer allocator.free(imp_path);
    try std.testing.expectError(
        error.ImportsNotSupportedInStandalone,
        v3.StandaloneAotCompiler.packageWasmExecutable(allocator, &import_wasm, imp_path, "main", .elf64_aarch64),
    );
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().openFile(std.Options.debug_io, imp_path, .{}),
    );
}

test "cross-arch elf-arm64 packaging emits genuine AArch64 prologue and branches" {
    if (comptime !zygos.has_native_jit) return;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const aarch64_prologue = [_]u32{ 0xD503_245F, 0xD503_233F, 0xA9BF_7BFD, 0x9100_03FD };
    const x64_prologue = [_]u8{ 0x55, 0x48, 0x89, 0xE5 };
    const aarch64_ret = [_]u8{ 0xC0, 0x03, 0x5F, 0xD6 };

    const mul_path = try tmpFilePath(allocator, &tmp, "mul42_arm64.elf");
    defer allocator.free(mul_path);
    const mul_len = try v3.StandaloneAotCompiler.packageWasmExecutable(allocator, &mul42_wasm, mul_path, "main", .elf64_aarch64);
    const mul_bytes = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, mul_path, allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(mul_bytes);
    try std.testing.expectEqual(mul_len, mul_bytes.len);
    try std.testing.expectEqualStrings("\x7fELF", mul_bytes[0..4]);
    try std.testing.expectEqual(@as(u16, 183), std.mem.readInt(u16, mul_bytes[18..20], .little));
    try std.testing.expectEqual(@as(u64, 0x400080), std.mem.readInt(u64, mul_bytes[24..32], .little));

    const mul_stub_bl_off: usize = 0x80 + 10 * 4;
    const mul_target = try decodeBlTarget(std.mem.readInt(u32, mul_bytes[mul_stub_bl_off..][0..4], .little), mul_stub_bl_off);
    try std.testing.expectEqual(@as(usize, 0xB8), mul_target);
    for (aarch64_prologue, 0..) |expected_word, wi| {
        const got = std.mem.readInt(u32, mul_bytes[mul_target + wi * 4 ..][0..4], .little);
        try std.testing.expectEqual(expected_word, got);
    }
    try std.testing.expect(std.mem.indexOf(u8, mul_bytes, &x64_prologue) == null);
    try std.testing.expect(std.mem.indexOf(u8, mul_bytes[mul_target..], &aarch64_ret) != null);

    const call_path = try tmpFilePath(allocator, &tmp, "call42_arm64.elf");
    defer allocator.free(call_path);
    _ = try v3.StandaloneAotCompiler.packageWasmExecutable(allocator, &call42_wasm, call_path, "main", .elf64_aarch64);
    const call_bytes = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, call_path, allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(call_bytes);
    try std.testing.expectEqual(@as(u16, 183), std.mem.readInt(u16, call_bytes[18..20], .little));
    try std.testing.expect(std.mem.indexOf(u8, call_bytes, &x64_prologue) == null);

    const call_target = try decodeBlTarget(std.mem.readInt(u32, call_bytes[mul_stub_bl_off..][0..4], .little), mul_stub_bl_off);
    try std.testing.expect(call_target > 0xB8);
    var found_helper_bl = false;
    var off: usize = call_target;
    while (off + 4 <= call_bytes.len) : (off += 4) {
        const word = std.mem.readInt(u32, call_bytes[off..][0..4], .little);
        if ((word & 0xFC00_0000) == 0x9400_0000) {
            if ((try decodeBlTarget(word, off)) == 0xB8) {
                found_helper_bl = true;
                break;
            }
        }
    }
    try std.testing.expect(found_helper_bl);
}

test "host x86_64 targets emit matching headers and x86_64 prologue" {
    if (comptime !zygos.has_native_jit) return;
    if (comptime builtin.cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;
    const x64_prologue = [_]u8{ 0x55, 0x48, 0x89, 0xE5 };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const elf_path = try tmpFilePath(allocator, &tmp, "mul42_x64.elf");
    defer allocator.free(elf_path);
    _ = try v3.StandaloneAotCompiler.packageWasmExecutable(allocator, &mul42_wasm, elf_path, "main", .elf64_x86_64);
    const elf_bytes = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, elf_path, allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(elf_bytes);
    try std.testing.expectEqualStrings("\x7fELF", elf_bytes[0..4]);
    try std.testing.expectEqual(@as(u16, 62), std.mem.readInt(u16, elf_bytes[18..20], .little));
    try std.testing.expectEqualSlices(u8, &x64_prologue, elf_bytes[0xB0..0xB4]);

    const pe_path = try tmpFilePath(allocator, &tmp, "mul42_x64.exe");
    defer allocator.free(pe_path);
    _ = try v3.StandaloneAotCompiler.packageWasmExecutable(allocator, &mul42_wasm, pe_path, "main", .pe32_plus_x86_64);
    const pe_bytes = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, pe_path, allocator, std.Io.Limit.limited(1024 * 1024));
    defer allocator.free(pe_bytes);
    try std.testing.expectEqualStrings("MZ", pe_bytes[0..2]);
    try std.testing.expectEqualStrings("PE\x00\x00", pe_bytes[0x40..0x44]);
    try std.testing.expectEqual(@as(u16, 0x8664), std.mem.readInt(u16, pe_bytes[0x44..0x46], .little));
    try std.testing.expectEqualSlices(u8, &x64_prologue, pe_bytes[0x230..0x234]);
}
