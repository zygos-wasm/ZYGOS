const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const has_llvm = zygos.llvm_aot.has_llvm;

test "LLVM AOT - Compiler Fallback or End-to-End Compilation" {
    const allocator = std.testing.allocator;

    const bytecode = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7E, 0x7E, 0x01, 0x7E, // Type: [i64, i64] -> [i64]
        0x03, 0x03, 0x02, 0x00, 0x00, // Func: 2 functions, both type 0
        0x07, 0x0D, 0x02, // Export: 2 exports
        0x03, 0x61, 0x64, 0x64, 0x00, 0x00, // "add" -> func 0
        0x03, 0x73, 0x75, 0x62, 0x00, 0x01, // "sub" -> func 1
        0x0A, 0x11, 0x02, // Code: 2 bodies
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x7C, 0x0B, // func 0: i64.add
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x7D, 0x0B, // func 1: i64.sub
    };

    var dec = zygos.Decoder.init(bytecode);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var codegen = zygos.llvm_aot.LlvmCodegen.init(allocator);

    const pair = std.crypto.sign.Ed25519.KeyPair.generate(std.Options.debug_io);
    const secret_key = pair.secret_key.toBytes();
    const trusted_pub = pair.public_key.bytes;
    const output_path = "aot_signed_test.zygos-aot";

    if (!has_llvm) {
        // Verification of Stub behavior
        const res = codegen.compileModule(&mod, output_path, secret_key);
        try std.testing.expectError(error.LlvmBackendUnavailable, res);

        const load_res = codegen.loadModule(output_path, trusted_pub);
        try std.testing.expectError(error.LlvmBackendUnavailable, load_res);
    } else {
        // End-to-end compilation with signed cryptography validation
        try codegen.compileModule(&mod, output_path, secret_key);
        defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, output_path) catch {};

        var aot_instance = try codegen.loadModule(output_path, trusted_pub);
        defer aot_instance.deinit();

        // Mapped VM context passed as dynamic layout
        var dummy_mem: [100]u8 = @splat(0);
        var vm_ctx = zygos.llvm_aot.VmContext{
            .memory_base = &dummy_mem,
            .memory_size = dummy_mem.len,
            .globals = null,
            .epoch_ptr = null,
            .epoch_deadline = std.math.maxInt(u64),
            .stack_depth = 0,
            .imported_funcs = null,
            .trap_oob_ptr = zygos.llvm_aot.host_trap_oob,
            .trap_epoch_ptr = zygos.llvm_aot.host_trap_epoch,
            .trap_stack_ptr = zygos.llvm_aot.host_trap_stack,
        };

        // Assert function 0: i64.add(100, 42) -> 142
        const res_add = try aot_instance.invoke(0, &vm_ctx, &[_]i64{ 100, 42 });
        try std.testing.expectEqual(@as(i64, 142), res_add);

        // Assert function 1: i64.sub(100, 42) -> 58
        const res_sub = try aot_instance.invoke(1, &vm_ctx, &[_]i64{ 100, 42 });
        try std.testing.expectEqual(@as(i64, 58), res_sub);
    }
}

test "LLVM AOT - Cryptographic Signature Enforcement" {
    const allocator = std.testing.allocator;

    const bytecode = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7E, 0x7E, 0x01, 0x7E, // Type: [i64, i64] -> [i64]
        0x03, 0x03, 0x02, 0x00, 0x00, 0x07, 0x0D, 0x02, 0x03,
        0x61, 0x64, 0x64, 0x00, 0x00, 0x03, 0x73, 0x75, 0x62,
        0x00, 0x01, 0x0A, 0x11, 0x02, 0x07, 0x00, 0x20, 0x00,
        0x20, 0x01, 0x7C, 0x0B, 0x07, 0x00, 0x20, 0x00, 0x20,
        0x01, 0x7D, 0x0B,
    };

    var dec = zygos.Decoder.init(bytecode);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var codegen = zygos.llvm_aot.LlvmCodegen.init(allocator);

    const pair = std.crypto.sign.Ed25519.KeyPair.generate(std.Options.debug_io);
    const secret_key = pair.secret_key.toBytes();
    const trusted_pub = pair.public_key.bytes;
    const output_path = "aot_signature_fail_test.zygos-aot";

    if (has_llvm) {
        try codegen.compileModule(&mod, output_path, secret_key);
        defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, output_path) catch {};

        // Mutate a byte in the signed ELF/DLL payload (header is 104 bytes: 32 pub + 64 sig + 8 len)
        const file_bytes = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, output_path, allocator, .limited(64 * 1024 * 1024));
        defer allocator.free(file_bytes);
        file_bytes[105] ^= 0xFF;
        try std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{ .sub_path = output_path, .data = file_bytes });

        const load_res = codegen.loadModule(output_path, trusted_pub);
        try std.testing.expectError(error.SignatureVerificationFailed, load_res);
    }
}

test "LLVM AOT - Dynamic Loader Invalid Library Checks" {
    const allocator = std.testing.allocator;
    var codegen = zygos.llvm_aot.LlvmCodegen.init(allocator);
    const dummy_key: [32]u8 = @splat(0);

    // Assert file not found handles properly
    const load_res = codegen.loadModule("does_not_exist_xyz.zygos-aot", dummy_key);
    if (has_llvm) {
        try std.testing.expectError(error.FileNotFound, load_res);
    } else {
        try std.testing.expectError(error.LlvmBackendUnavailable, load_res);
    }
}

test "LLVM AOT - Stack-Spilled Arguments Beyond Register Limit" {
    const allocator = std.testing.allocator;
    // Type: [i64 x 8] -> [i64], summing all 8 parameters (exceeds 6 register args on SysV / 4 on Win64)
    const bytecode = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0D, 0x01, 0x60, 0x08, 0x7E, 0x7E, 0x7E,
        0x7E, 0x7E, 0x7E, 0x7E, 0x7E, 0x01, 0x7E, 0x03,
        0x02, 0x01, 0x00, 0x07, 0x07, 0x01, 0x03, 0x73,
        0x75, 0x6D, 0x00, 0x00, 0x0A, 0x1B, 0x01, 0x19,
        0x00, 0x20, 0x00, 0x20, 0x01, 0x7C, 0x20, 0x02,
        0x7C, 0x20, 0x03, 0x7C, 0x20, 0x04, 0x7C, 0x20,
        0x05, 0x7C, 0x20, 0x06, 0x7C, 0x20, 0x07, 0x7C,
        0x0B,
    };

    var dec = zygos.Decoder.init(bytecode);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var codegen = zygos.llvm_aot.LlvmCodegen.init(allocator);
    const pair = std.crypto.sign.Ed25519.KeyPair.generate(std.Options.debug_io);
    const secret_key = pair.secret_key.toBytes();
    const trusted_pub = pair.public_key.bytes;
    const output_path = "aot_args_test.zygos-aot";

    if (has_llvm) {
        try codegen.compileModule(&mod, output_path, secret_key);
        defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, output_path) catch {};

        var aot_instance = try codegen.loadModule(output_path, trusted_pub);
        defer aot_instance.deinit();

        var dummy_mem: [10]u8 = @splat(0);
        var vm_ctx = zygos.llvm_aot.VmContext{
            .memory_base = &dummy_mem,
            .memory_size = dummy_mem.len,
            .globals = null,
            .epoch_ptr = null,
            .epoch_deadline = std.math.maxInt(u64),
            .stack_depth = 0,
            .imported_funcs = null,
            .trap_oob_ptr = zygos.llvm_aot.host_trap_oob,
            .trap_epoch_ptr = zygos.llvm_aot.host_trap_epoch,
            .trap_stack_ptr = zygos.llvm_aot.host_trap_stack,
        };

        const long_args = [_]i64{ 1, 2, 3, 4, 5, 6, 7, 8 };
        if (comptime builtin.cpu.arch == .x86_64) {
            const res = try aot_instance.invoke(0, &vm_ctx, &long_args);
            try std.testing.expectEqual(@as(i64, 36), res);
        } else {
            const res = aot_instance.invoke(0, &vm_ctx, &long_args);
            try std.testing.expectError(error.TooManyArguments, res);
        }
    }
}

test "LLVM AOT - VmContext Layout Verification" {
    const vm_ctx = zygos.llvm_aot.VmContext{
        .memory_base = null,
        .memory_size = 1024,
        .globals = null,
        .epoch_ptr = null,
        .epoch_deadline = 12345,
        .stack_depth = 0,
        .imported_funcs = null,
        .trap_oob_ptr = zygos.llvm_aot.host_trap_oob,
        .trap_epoch_ptr = zygos.llvm_aot.host_trap_epoch,
        .trap_stack_ptr = zygos.llvm_aot.host_trap_stack,
    };

    try std.testing.expectEqual(@as(usize, 1024), vm_ctx.memory_size);
    try std.testing.expectEqual(@as(u64, 12345), vm_ctx.epoch_deadline);
    try std.testing.expect(vm_ctx.memory_base == null);
}

test "LLVM AOT - Floating Point Arithmetic and NaN Canonicalization" {
    const allocator = std.testing.allocator;

    const bytecode = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7D, 0x7D, 0x01, 0x7D, // Type: [f32, f32] -> [f32]
        0x03, 0x02, 0x01, 0x00, // Func: 1 function, type 0
        0x07, 0x07, 0x01, 0x03, 0x61, 0x64, 0x64, 0x00, 0x00, // Export: "add" -> func 0
        0x0A, 0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x92, 0x0B, // Code: f32.add
    };

    var dec = zygos.Decoder.init(bytecode);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var codegen = zygos.llvm_aot.LlvmCodegen.init(allocator);
    const pair = std.crypto.sign.Ed25519.KeyPair.generate(std.Options.debug_io);
    const secret_key = pair.secret_key.toBytes();
    const trusted_pub = pair.public_key.bytes;
    const output_path = "aot_float_test.zygos-aot";

    if (has_llvm) {
        try codegen.compileModule(&mod, output_path, secret_key);
        defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, output_path) catch {};

        var aot_instance = try codegen.loadModule(output_path, trusted_pub);
        defer aot_instance.deinit();

        var dummy_mem: [10]u8 = @splat(0);
        var vm_ctx = zygos.llvm_aot.VmContext{
            .memory_base = &dummy_mem,
            .memory_size = dummy_mem.len,
            .globals = null,
            .epoch_ptr = null,
            .epoch_deadline = std.math.maxInt(u64),
            .stack_depth = 0,
            .imported_funcs = null,
            .trap_oob_ptr = zygos.llvm_aot.host_trap_oob,
            .trap_epoch_ptr = zygos.llvm_aot.host_trap_epoch,
            .trap_stack_ptr = zygos.llvm_aot.host_trap_stack,
        };

        // 1. Regular add: 1.5 + 2.5 = 4.0
        const res_val = try aot_instance.invokeGeneric(0, &vm_ctx, &[_]zygos.types.Value{ .{ .f32 = 1.5 }, .{ .f32 = 2.5 } }, .f32);
        try std.testing.expectEqual(@as(f32, 4.0), res_val.f32);

        // 2. NaN add: NaN + 1.0 = Canonical NaN (0x7FC00000)
        const nan_f = std.math.nan(f32);
        const res_nan_val = try aot_instance.invokeGeneric(0, &vm_ctx, &[_]zygos.types.Value{ .{ .f32 = nan_f }, .{ .f32 = 1.0 } }, .f32);
        const res_bits: u32 = @bitCast(res_nan_val.f32);
        try std.testing.expectEqual(@as(u32, 0x7FC00000), res_bits);
    }
}

test "LLVM AOT - Advanced Float Operations and Min/Max/Unary" {
    const allocator = std.testing.allocator;

    const bytecode = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7D, 0x7D, 0x01, 0x7D, // Type: [f32, f32] -> [f32]
        0x03, 0x05, 0x04, 0x00, 0x00, 0x00, 0x00, // Func: 4 functions, type 0
        0x07, 0x1A, 0x04, // Export: 4 exports
        0x03, 0x61, 0x62, 0x73, 0x00, 0x00, // "abs" -> func 0
        0x04, 0x63, 0x6F, 0x70, 0x79, 0x00, 0x01, // "copy" -> func 1
        0x03, 0x6D, 0x69, 0x6E, 0x00, 0x02, // "min" -> func 2
        0x03, 0x6D, 0x61, 0x78, 0x00, 0x03, // "max" -> func 3
        0x0A, 0x1F, 0x04, // Code: 4 bodies
        0x05, 0x00, 0x20, 0x00, 0x8B, 0x0B, // func 0: f32.abs
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x98, 0x0B, // func 1: f32.copysign
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x96, 0x0B, // func 2: f32.min
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x97, 0x0B, // func 3: f32.max
    };

    var dec = zygos.Decoder.init(bytecode);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var codegen = zygos.llvm_aot.LlvmCodegen.init(allocator);
    const pair = std.crypto.sign.Ed25519.KeyPair.generate(std.Options.debug_io);
    const secret_key = pair.secret_key.toBytes();
    const trusted_pub = pair.public_key.bytes;
    const output_path = "aot_advanced_float_test.zygos-aot";

    if (has_llvm) {
        try codegen.compileModule(&mod, output_path, secret_key);
        defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, output_path) catch {};

        var aot_instance = try codegen.loadModule(output_path, trusted_pub);
        defer aot_instance.deinit();

        var dummy_mem: [10]u8 = @splat(0);
        var vm_ctx = zygos.llvm_aot.VmContext{
            .memory_base = &dummy_mem,
            .memory_size = dummy_mem.len,
            .globals = null,
            .epoch_ptr = null,
            .epoch_deadline = std.math.maxInt(u64),
            .stack_depth = 0,
            .imported_funcs = null,
            .trap_oob_ptr = zygos.llvm_aot.host_trap_oob,
            .trap_epoch_ptr = zygos.llvm_aot.host_trap_epoch,
            .trap_stack_ptr = zygos.llvm_aot.host_trap_stack,
        };

        // 1. Abs: abs(-5.5) = 5.5
        const res_val = try aot_instance.invokeGeneric(0, &vm_ctx, &[_]zygos.types.Value{ .{ .f32 = -5.5 }, .{ .f32 = 0.0 } }, .f32);
        try std.testing.expectEqual(@as(f32, 5.5), res_val.f32);

        // 2. Copysign: copysign(2.0, -1.0) = -2.0
        const res_copy_val = try aot_instance.invokeGeneric(1, &vm_ctx, &[_]zygos.types.Value{ .{ .f32 = 2.0 }, .{ .f32 = -1.0 } }, .f32);
        try std.testing.expectEqual(@as(f32, -2.0), res_copy_val.f32);

        // 3. Min: min(-0.0, +0.0) = -0.0
        const res_min_val = try aot_instance.invokeGeneric(2, &vm_ctx, &[_]zygos.types.Value{ .{ .f32 = -0.0 }, .{ .f32 = 0.0 } }, .f32);
        try std.testing.expectEqual(@as(u32, 0x80000000), @as(u32, @bitCast(res_min_val.f32)));

        // 4. Max: max(-0.0, +0.0) = +0.0
        const res_max_val = try aot_instance.invokeGeneric(3, &vm_ctx, &[_]zygos.types.Value{ .{ .f32 = -0.0 }, .{ .f32 = 0.0 } }, .f32);
        try std.testing.expectEqual(@as(u32, 0x00000000), @as(u32, @bitCast(res_max_val.f32)));
    }
}

test "LLVM AOT - Untrusted Public Key Prevention" {
    const allocator = std.testing.allocator;

    const bytecode = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7E, 0x7E, 0x01,
        0x7E, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01,
        0x03, 0x61, 0x64, 0x64, 0x00, 0x00, 0x0A, 0x09,
        0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x7C,
        0x0B,
    };

    var dec = zygos.Decoder.init(bytecode);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var codegen = zygos.llvm_aot.LlvmCodegen.init(allocator);
    const pair = std.crypto.sign.Ed25519.KeyPair.generate(std.Options.debug_io);

    if (has_llvm) {
        // Attacker generates their own key pair
        const attacker_pair = std.crypto.sign.Ed25519.KeyPair.generate(std.Options.debug_io);
        const attacker_secret = attacker_pair.secret_key.toBytes();

        // Try to load using the real trusted public key, but signed with a different key -> should fail
        const trusted_pub = pair.public_key.bytes;

        // Try loading with trusted key, but if we write an untrusted signature pack:
        // Let's create a package signed by the attacker
        const attacker_output = "aot_attacker.zygos-aot";
        try codegen.compileModule(&mod, attacker_output, attacker_secret);
        defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, attacker_output) catch {};

        // Loading the attacker package using our trusted key must fail with UntrustedPublicKey
        const load_res = codegen.loadModule(attacker_output, trusted_pub);
        try std.testing.expectError(error.UntrustedPublicKey, load_res);
    }
}

test "AOT Baseline - Serialize and Deserialize Signed Integrity" {
    const allocator = std.testing.allocator;

    const bytecode = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7E, 0x7E, 0x01,
        0x7E, 0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01,
        0x03, 0x61, 0x64, 0x64, 0x00, 0x00, 0x0A, 0x09,
        0x01, 0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x7C,
        0x0B,
    };

    var dec = zygos.Decoder.init(bytecode);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var instance = try zygos.compileModule(allocator, &mod);
    defer instance.deinit();

    const pair = std.crypto.sign.Ed25519.KeyPair.generate(std.Options.debug_io);
    const secret_key = pair.secret_key.toBytes();
    const trusted_pub = pair.public_key.bytes;

    var buffer_writer = std.Io.Writer.Allocating.init(allocator);
    defer buffer_writer.deinit();

    try instance.serialize(&buffer_writer.writer, secret_key);

    const serialized_bytes = buffer_writer.written();

    // 1. Successful deserialize using correct trusted public key
    var read_stream = std.Io.Reader.fixed(serialized_bytes);
    var deserialized_inst = try zygos.aot.AotInstance.deserialize(allocator, &read_stream, trusted_pub);
    defer deserialized_inst.deinit();

    // Verify it functions correctly
    const res = try deserialized_inst.invoke(0, &[_]i64{ 10, 20 });
    try std.testing.expectEqual(@as(i64, 30), res);

    // 2. Untrusted public key deserialization fails
    const attacker_pair = std.crypto.sign.Ed25519.KeyPair.generate(std.Options.debug_io);
    const attacker_pub = attacker_pair.public_key.bytes;

    var read_stream_untrusted = std.Io.Reader.fixed(serialized_bytes);
    const untrusted_res = zygos.aot.AotInstance.deserialize(allocator, &read_stream_untrusted, attacker_pub);
    try std.testing.expectError(error.UntrustedPublicKey, untrusted_res);

    // 3. Modified cache data fails verification
    var corrupted_data = try allocator.dupe(u8, serialized_bytes);
    defer allocator.free(corrupted_data);
    corrupted_data[120] ^= 0xFF; // Corrupt a byte in the serialized payload range

    var corrupted_stream = std.Io.Reader.fixed(corrupted_data);
    const corrupted_res = zygos.aot.AotInstance.deserialize(allocator, &corrupted_stream, trusted_pub);
    try std.testing.expectError(error.SignatureVerificationFailed, corrupted_res);
}

test "AOT - Sign-Extension Operators End-to-End Correctness" {
    const allocator = std.testing.allocator;

    const bytecode = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0B, 0x02,
        0x60, 0x01, 0x7E, 0x01, 0x7E, // type 0 (i64 -> i64)
        0x60, 0x01, 0x7F, 0x01, 0x7F, // type 1 (i32 -> i32)
        0x03, 0x05, 0x04, 0x00, 0x00,
        0x01, 0x01,
        0x07, 0x2B, 0x04, // export section size: 43 bytes (0x2B)
        0x07, 'e',  'x',
        't',  '8',  '_',
        '6',  '4',  0x00,
        0x00, 0x08, 'e',
        'x',  't',  '3',
        '2',  '_',  '6',
        '4',  0x00, 0x01,
        0x07, 'e',  'x',
        't',  '8',  '_',
        '3',  '2',  0x00,
        0x02, 0x08, 'e',
        'x',  't',  '1',
        '6',  '_',  '3',
        '2',  0x00, 0x03,
        0x0A, 0x19, 0x04,
        0x05, 0x00, 0x20, 0x00, 0xC2, 0x0B, // func 0: i64.extend8_s
        0x05, 0x00, 0x20, 0x00, 0xC4, 0x0B, // func 1: i64.extend32_s
        0x05, 0x00, 0x20, 0x00, 0xC0, 0x0B, // func 2: i32.extend8_s
        0x05, 0x00, 0x20, 0x00, 0xC1, 0x0B, // func 3: i32.extend16_s
    };

    var dec = zygos.Decoder.init(bytecode);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var instance = try zygos.compileModule(allocator, &mod);
    defer instance.deinit();

    // 1. i64.extend8_s (Func 0):
    // 0x80 (128) sign-extended to 64 bits = -128
    const res0 = try instance.invokeGeneric(0, &.{.{ .i64 = 0x80 }});
    try std.testing.expectEqual(@as(i64, -128), res0.i64);
    // 127 (0x7F) sign-extended to 64 bits = 127
    const res0b = try instance.invokeGeneric(0, &.{.{ .i64 = 0x7F }});
    try std.testing.expectEqual(@as(i64, 127), res0b.i64);

    // 2. i64.extend32_s (Func 1):
    // 0x80000000 sign-extended to 64 bits = -2147483648
    const res1 = try instance.invokeGeneric(1, &.{.{ .i64 = 0x80000000 }});
    try std.testing.expectEqual(@as(i64, -2147483648), res1.i64);

    // 3. i32.extend8_s (Func 2):
    // 0x80 (128) sign-extended to 32-bit = -128
    const res2 = try instance.invokeGeneric(2, &.{.{ .i32 = 0x80 }});
    try std.testing.expectEqual(@as(i32, -128), res2.i32);

    // 4. i32.extend16_s (Func 3):
    // 0x8000 sign-extended to 32-bit = -32768
    const res3 = try instance.invokeGeneric(3, &.{.{ .i32 = 0x8000 }});
    try std.testing.expectEqual(@as(i32, -32768), res3.i32);
}

fn dummyHostFn(_: ?*anyopaque, _: std.mem.Allocator, _: *zygos.Store, _: []const zygos.Value, _: []zygos.Value) zygos.WasmError!void {
    return;
}

fn testHostAdd(a: i64, b: i64) callconv(.c) i64 {
    return a + b;
}

test "AOT - GOT/PLT Dynamic Relocation for Host Functions" {
    const allocator = std.testing.allocator;

    const bytecode = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7E, 0x7E, 0x01, 0x7E, // type 0: [i64, i64] -> [i64]
        0x02, 0x10, 0x01, 0x03, 'e', 'n', 'v', 0x08, 'h', 'o', 's', 't', '_', 'a', 'd', 'd', 0x00, 0x00, // import func 0: env.host_add
        0x03, 0x02, 0x01, 0x00, // func 1 uses type 0
        0x07, 0x0D, 0x01, 0x09, 't', 'e', 's', 't', '_', 'c', 'a', 'l', 'l', 0x00, 0x01, // export func 1
        0x0A, 0x0A, 0x01, 0x08, 0x00, 0x20, 0x00, 0x20, 0x01, 0x10, 0x00, 0x0B, // func 1 body
    };

    var dec = zygos.Decoder.init(bytecode);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var instance = try zygos.compileModule(allocator, &mod);
    defer instance.deinit();

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const params = try allocator.dupe(zygos.types.ValType, &[_]zygos.types.ValType{ .i64, .i64 });
    const results = try allocator.dupe(zygos.types.ValType, &[_]zygos.types.ValType{.i64});
    const func_type = zygos.types.FuncType{
        .params = params,
        .results = results,
    };
    const func_inst = zygos.vm.FunctionInstance{
        .host = .{
            .type = func_type,
            .func = dummyHostFn,
            .c_func = @ptrCast(&testHostAdd),
        },
    };
    const func_addr = @as(u32, @intCast(store.funcs.items.len));
    try store.funcs.append(allocator, func_inst);

    try linker.define("env", "host_add", .{ .func = func_addr });

    // Resolves GOT relocations dynamic linking pass
    try instance.resolveGOT(&store, &linker, &mod);

    // Invoke test_call (Func index 1)
    const res = try instance.invoke(1, &[_]i64{ 15, 27 });
    try std.testing.expectEqual(@as(i64, 42), res);
}

var last_seen_memory_size: usize = 0;
var last_seen_epoch_deadline: u64 = 0;
var last_seen_vmctx_ptr: usize = 0;

fn testHostReadVmCtx(a: i64) callconv(.c) i64 {
    _ = a;
    var r14_val: usize = 0;
    if (comptime builtin.cpu.arch == .x86_64) {
        asm volatile ("mov %%r14, %[out]"
            : [out] "=r" (r14_val),
        );
    }
    if (comptime builtin.cpu.arch == .aarch64) {
        // The AAPCS64 backend pins the VmContext in X19, the
        // counterpart of R14 in the x86_64 backend.
        asm volatile ("mov %[out], x19"
            : [out] "=r" (r14_val),
        );
    }
    if (r14_val != 0) {
        const ctx = @as(*const zygos.aot.VmContext, @ptrFromInt(r14_val));
        last_seen_memory_size = ctx.memory_size;
        last_seen_epoch_deadline = ctx.epoch_deadline;
        last_seen_vmctx_ptr = r14_val;
    }
    return 0;
}

test "AOT - VmContext Dynamic Updates (memory.grow and epoch ticks)" {
    const allocator = std.testing.allocator;

    const bytecode = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7E, 0x01, 0x7E, // type 0: [i64] -> [i64]
        0x02, 0x12, 0x01, 0x03, 'e', 'n', 'v', 0x0A, 'r', 'e', 'a', 'd', '_', 'v', 'm', 'c', 't', 'x', 0x00, 0x00, // import func 0: env.read_vmctx
        0x03, 0x02, 0x01, 0x00, // func 1 uses type 0
        0x07, 0x0E, 0x01, 0x0A, 't', 'e', 's', 't', '_', 'v', 'm', 'c', 't', 'x', 0x00, 0x01, // export func 1
        0x0A, 0x08, 0x01, 0x06, 0x00, 0x20, 0x00, 0x10, 0x00, 0x0B, // func 1 body
    };

    var dec = zygos.Decoder.init(bytecode);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var instance = try zygos.compileModule(allocator, &mod);
    defer instance.deinit();

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const params = try allocator.dupe(zygos.types.ValType, &[_]zygos.types.ValType{.i64});
    const results = try allocator.dupe(zygos.types.ValType, &[_]zygos.types.ValType{.i64});
    const func_type = zygos.types.FuncType{
        .params = params,
        .results = results,
    };
    const func_inst = zygos.vm.FunctionInstance{
        .host = .{
            .type = func_type,
            .func = dummyHostFn,
            .c_func = @ptrCast(&testHostReadVmCtx),
        },
    };
    const func_addr = @as(u32, @intCast(store.funcs.items.len));
    try store.funcs.append(allocator, func_inst);

    try linker.define("env", "read_vmctx", .{ .func = func_addr });
    try instance.resolveGOT(&store, &linker, &mod);

    // Create test VmContext
    var vmctx = zygos.aot.VmContext{
        .memory_base = null,
        .memory_size = 100,
        .globals = null,
        .epoch_ptr = null,
        .epoch_deadline = 500,
        .stack_depth = 0,
        .imported_funcs = null,
        .trap_oob_ptr = dummyTrapHandler,
        .trap_epoch_ptr = dummyTrapHandler,
        .trap_stack_ptr = dummyTrapHandler,
    };

    // First call: verify initial values
    _ = try instance.invokeWithContext(&vmctx, 1, &[_]i64{42});
    try std.testing.expectEqual(@intFromPtr(&vmctx), last_seen_vmctx_ptr);
    try std.testing.expectEqual(@as(usize, 100), last_seen_memory_size);
    try std.testing.expectEqual(@as(u64, 500), last_seen_epoch_deadline);

    // Dynamic modification: simulate grow and epoch tick
    vmctx.memory_size = 300;
    vmctx.epoch_deadline = 1200;

    // Second call: validate updates were reflected immediately
    _ = try instance.invokeWithContext(&vmctx, 1, &[_]i64{99});
    try std.testing.expectEqual(@intFromPtr(&vmctx), last_seen_vmctx_ptr);
    try std.testing.expectEqual(@as(usize, 300), last_seen_memory_size);
    try std.testing.expectEqual(@as(u64, 1200), last_seen_epoch_deadline);
}

fn dummyTrapHandler(_: ?*anyopaque) callconv(.c) void {}

test "LLVM AOT - Fatal Error Handling and Safe Stack Unwinding" {
    if (!has_llvm) return;

    const setjmp_res = zygos.traps.zygosSetJmp(&zygos.llvm_aot.llvm_compile_jmp_buf);
    if (setjmp_res != 0) {
        // Recovered from fatal error successfully
        try std.testing.expectEqual(@as(i32, 1), setjmp_res);
        return;
    }

    // Simulate LLVM fatal error dispatch
    zygos.llvm_aot.llvmFatalErrorHandler("Simulated LLVM internal error");

    // If reached, unwinding failed
    try std.testing.expect(false);
}

test "LLVM AOT - Distributed Compile Cache Protocol" {
    const allocator = std.testing.allocator;

    const cache_dir = ".zig-cache/test_dist_cache_store";
    const endpoint = "file://" ++ cache_dir;
    std.Io.Dir.cwd().deleteTree(std.Options.debug_io, cache_dir) catch {};
    defer std.Io.Dir.cwd().deleteTree(std.Options.debug_io, cache_dir) catch {};

    // 1. Generate valid Ed25519 keypair for testing
    const pair = std.crypto.sign.Ed25519.KeyPair.generate(std.Options.debug_io);
    const dll_data = "dummy_dll_binary_code_abc_123";
    const sig = try pair.sign(dll_data, null);

    // 2. Build legitimate signed package
    var package = std.ArrayList(u8).empty;
    defer package.deinit(allocator);
    try package.appendSlice(allocator, &pair.public_key.bytes);
    try package.appendSlice(allocator, &sig.toBytes());

    var len_bytes: [8]u8 = undefined;
    std.mem.writeInt(usize, &len_bytes, dll_data.len, .little);
    try package.appendSlice(allocator, &len_bytes);
    try package.appendSlice(allocator, dll_data);

    // 3. Initialize distributed cache with trusted public key
    var cache = zygos.aot.dist_cache.DistributedCompileCache.init(allocator, endpoint, pair.public_key.bytes);

    const dummy_hash: [32]u8 = @splat(0xAA);

    // 4. Initial query should be a miss (null)
    const initial_res = try cache.queryCache(dummy_hash);
    try std.testing.expect(initial_res == null);

    // 5. Upload signed package to remote cache (mock)
    try cache.uploadCache(dummy_hash, package.items);

    // 6. Query again must be a cache hit and return validated package
    const hit_res = try cache.queryCache(dummy_hash);
    try std.testing.expect(hit_res != null);
    defer allocator.free(hit_res.?);
    try std.testing.expectEqualStrings(package.items, hit_res.?);

    // 7. Zero Trust test: initialize cache with different public key
    const alternative_pair = std.crypto.sign.Ed25519.KeyPair.generate(std.Options.debug_io);
    var rogue_cache = zygos.aot.dist_cache.DistributedCompileCache.init(allocator, endpoint, alternative_pair.public_key.bytes);

    // Must fail validation with UntrustedPublicKey error
    try std.testing.expectError(error.UntrustedPublicKey, rogue_cache.queryCache(dummy_hash));

    // 8. Tamper test: modify one byte of binary in storage
    const tampered_package = try allocator.dupe(u8, package.items);
    defer allocator.free(tampered_package);
    tampered_package[104] ^= 0xFF; // Invert bits of first character
    try cache.uploadCache(dummy_hash, tampered_package);

    // Original trusted cache must fail with SignatureVerificationFailed
    try std.testing.expectError(error.SignatureVerificationFailed, cache.queryCache(dummy_hash));
}

test "BinaryImageLoader - Real OS Memory Mapping (mmap) Image Validation" {
    const allocator = std.testing.allocator;
    const test_mod_file = "test_mmap_image.zygos_mod";

    var mod = zygos.module.Module{ .allocator = allocator };
    defer mod.deinit();

    const code_bytes = &[_]u8{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B }; // i32.add
    var codes = try allocator.alloc(zygos.module.FuncBody, 1);
    codes[0] = .{ .code = try allocator.dupe(u8, code_bytes), .locals = &.{}, .non_escaping_pcs = null };
    mod.codes = codes;

    try zygos.aot.binary_image.BinaryImageLoader.saveBinaryImage(allocator, &mod, test_mod_file);
    defer {
        var cwd = std.Io.Dir.cwd();
        cwd.deleteFile(std.Options.debug_io, test_mod_file) catch {};
    }

    var loaded_mod = try zygos.aot.binary_image.BinaryImageLoader.loadBinaryImageMmap(allocator, test_mod_file);
    defer loaded_mod.deinit();

    try std.testing.expectEqual(@as(usize, 1), loaded_mod.codes.len);
    try std.testing.expectEqualSlices(u8, code_bytes, loaded_mod.codes[0].code);
}

test "LLVM Tier-3 Dynamic Import Auto-Relocation via VmContext" {
    if (comptime !zygos.has_native_jit) return;
    const allocator = std.testing.allocator;
    const bg_artifacts = zygos.jit.impl.call_bridge.bg_artifacts;

    // Module importing env.host_add(i64, i64) -> i64 and exporting calc(x) = host_add(x, 32)
    const imp_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0C, 0x02,
        0x60, 0x02, 0x7E, 0x7E, 0x01, 0x7E, // type 0: (i64, i64) -> i64
        0x60, 0x01, 0x7E, 0x01, 0x7E, // type 1: (i64) -> i64
        0x02, 0x10, 0x01, 0x03, 'e',
        'n',  'v',  0x08, 'h',  'o',
        's',  't',  '_',  'a',  'd',
        'd',  0x00, 0x00,
        0x03, 0x02, 0x01, 0x01, // func 1 -> type 1
        0x07, 0x08, 0x01, 0x04,
        'c',  'a',  'l',  'c',
        0x00, 0x01, 0x0A, 0x0A,
        0x01, 0x08, 0x00, 0x20,
        0x00, 0x42, 0x20, 0x10,
        0x00, 0x0B,
    };

    var dec = zygos.Decoder.init(&imp_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const params = try allocator.dupe(zygos.types.ValType, &[_]zygos.types.ValType{ .i64, .i64 });
    const results = try allocator.dupe(zygos.types.ValType, &[_]zygos.types.ValType{.i64});
    const func_addr: u32 = @intCast(store.funcs.items.len);
    try store.funcs.append(allocator, .{
        .host = .{
            .type = .{ .params = params, .results = results },
            .func = dummyHostFn,
            .c_func = @ptrCast(&testHostAdd),
        },
    });
    try linker.define("env", "host_add", .{ .func = func_addr });

    var vm_inst = try zygos.vm.instantiate(allocator, &store, &mod, &linker);
    defer vm_inst.deinit();
    store.active_instance = vm_inst;

    if (comptime builtin.cpu.arch != .x86_64) return;

    var relocs = try bg_artifacts.buildLlvmImportRelocations(allocator, &store, &mod);
    defer relocs.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), relocs.ptrs.len);

    var jit_ctx = zygos.jit.impl.JitContext{ .store = &store };
    var vmctx: zygos.aot.VmContext = undefined;
    bg_artifacts.jitContextToVmContextWithImports(&jit_ctx, &vmctx, &store, &mod, &.{}, relocs.ptrs);
    try std.testing.expect(vmctx.imported_funcs != null);

    // Direct C-ABI call matching llvm_emit_calls.zig:105 (arg0 = vmctx, args = wasm params)
    const imp_fn = @as(*const fn (*zygos.aot.VmContext, i64, i64) callconv(.c) i64, @ptrCast(@alignCast(vmctx.imported_funcs.?[0])));
    try std.testing.expectEqual(@as(i64, 42), imp_fn(&vmctx, 10, 32));

    if (has_llvm) {
        var disp = try zygos.jit.compileModuleJit(allocator, &mod, false);
        defer if (disp.decRef()) {
            disp.deinit();
            allocator.destroy(disp);
        };
        try disp.optimizeFunctionLlvm(&store, 1);
        const tier3_res = try disp.invoke(&store, 1, &.{10});
        try std.testing.expectEqual(@as(i64, 42), tier3_res);
    }
}

test "ComponentModel & ComponentRegistry Inter-Module LTO Integration" {
    const allocator = std.testing.allocator;

    const producer_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7E, 0x01, 0x7E,
        0x03, 0x02, 0x01, 0x00, 0x07, 0x09, 0x01, 0x05,
        'a',  'd',  'd',  '1',  '0',  0x00, 0x00, 0x0A,
        0x09, 0x01, 0x07, 0x00, 0x20, 0x00, 0x42, 0x0A,
        0x7C, 0x0B,
    };
    const importer_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7E, 0x01, 0x7E,
        0x02, 0x0D, 0x01, 0x03, 'e',  'n',  'v',  0x05,
        'a',  'd',  'd',  '1',  '0',  0x00, 0x00, 0x03,
        0x02, 0x01, 0x00, 0x07, 0x06, 0x01, 0x02, 'g',
        'o',  0x00, 0x01, 0x0A, 0x0B, 0x01, 0x09, 0x00,
        0x20, 0x00, 0x10, 0x00, 0x42, 0x02, 0x7E, 0x0B,
    };

    var dec_imp = zygos.Decoder.init(&importer_wasm);
    const mod_imp_ptr = try allocator.create(zygos.Module);
    mod_imp_ptr.* = try dec_imp.decode(allocator);
    var dec_prod = zygos.Decoder.init(&producer_wasm);
    const mod_prod_ptr = try allocator.create(zygos.Module);
    mod_prod_ptr.* = try dec_prod.decode(allocator);

    var comp = zygos.component.Component.init(allocator);
    try comp.modules.append(allocator, mod_imp_ptr);
    try comp.modules.append(allocator, mod_prod_ptr);

    var reg = zygos.registry.ComponentRegistry.init(allocator);
    defer reg.deinit();
    try reg.register("linked_comp", comp, "1.0.0");

    var model = zygos.component_model.ComponentModel.init(allocator);
    defer model.deinit();
    try model.attachCoreModule(mod_imp_ptr);
    try model.attachCoreModule(mod_prod_ptr);

    var engine = zygos.aot.LlvmTier3Engine.init(allocator, .{ .opt_level = 3, .enable_lto = true });
    defer engine.deinit();

    var tmp_dir_buf: [512]u8 = undefined;
    const tmp_dir = zygos.llvm_aot.getOsTempDir(&tmp_dir_buf);
    var lto_out_buf: [1024]u8 = undefined;
    const lto_out_path = try std.fmt.bufPrint(&lto_out_buf, "{s}/zygos_comp_lto_test.shared", .{tmp_dir});
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, lto_out_path) catch {};

    if (has_llvm) {
        try reg.optimizeNestedModulesLto("linked_comp", &engine);
        try model.compileComponentLto(&engine, lto_out_path, null, true);
        const stat = try std.Io.Dir.cwd().statFile(std.Options.debug_io, lto_out_path, .{});
        try std.testing.expect(stat.size > 0);
    } else {
        try std.testing.expectError(error.LlvmBackendUnavailable, reg.optimizeNestedModulesLto("linked_comp", &engine));
        try std.testing.expectError(error.LlvmBackendUnavailable, model.compileComponentLto(&engine, lto_out_path, null, true));
    }
}

test "LLVM Tier-3 FMA NaN Canonicalization (canonicalizeNanFma & qNaN payload normalization)" {
    try std.testing.expectEqual(@as(f64, 42.5), zygos.aot.canonicalizeNanFma(42.5));
    try std.testing.expectEqual(@as(f64, -13.25), zygos.aot.canonicalizeNanFma(-13.25));
    try std.testing.expectEqual(@as(f64, 0.0), zygos.aot.canonicalizeNanFma(0.0));

    const snan64: f64 = @bitCast(@as(u64, 0x7FF0_0000_0000_0001));
    const neg_qnan64: f64 = @bitCast(@as(u64, 0xFFF8_0000_0000_0123));
    const payload_qnan64: f64 = @bitCast(@as(u64, 0x7FF8_0000_0000_DEAD));
    const res_s64 = zygos.aot.canonicalizeNanFma(snan64);
    const res_q64 = zygos.aot.canonicalizeNanFma(neg_qnan64);
    const res_p64 = zygos.aot.canonicalizeNanFma(payload_qnan64);
    try std.testing.expectEqual(@as(u64, 0x7FF8_0000_0000_0000), @as(u64, @bitCast(res_s64)));
    try std.testing.expectEqual(@as(u64, 0x7FF8_0000_0000_0000), @as(u64, @bitCast(res_q64)));
    try std.testing.expectEqual(@as(u64, 0x7FF8_0000_0000_0000), @as(u64, @bitCast(res_p64)));

    var snan32_rt: f32 = @bitCast(@as(u32, 0x7F80_0001));
    std.mem.doNotOptimizeAway(&snan32_rt);
    const f32_canon: f32 = @floatCast(zygos.aot.canonicalizeNanFma(@as(f64, snan32_rt)));
    try std.testing.expectEqual(@as(u32, 0x7FC0_0000), @as(u32, @bitCast(f32_canon)));
}

test "LLVM AOT - Scalar Float FMA NaN Canonicalization & Signed Zero Preservation" {
    const allocator = std.testing.allocator;
    // Type 0: (f32, f32) -> f32; Type 1: (f64) -> f64; Type 2: (f32) -> f64; Type 3: (f64) -> f32
    // Func 0: f32.add; Func 1: f64.sqrt; Func 2: f64.promote_f32; Func 3: f32.demote_f64
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x16, 0x04, 0x60, 0x02, 0x7D, 0x7D, 0x01,
        0x7D, 0x60, 0x01, 0x7C, 0x01, 0x7C, 0x60, 0x01,
        0x7D, 0x01, 0x7C, 0x60, 0x01, 0x7C, 0x01, 0x7D,
        0x03, 0x05, 0x04, 0x00, 0x01, 0x02, 0x03, 0x0A,
        0x1B, 0x04,
        0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x92, 0x0B, // f32.add
        0x05, 0x00, 0x20, 0x00, 0x9F, 0x0B, // f64.sqrt
        0x05, 0x00, 0x20, 0x00, 0xBB, 0x0B, // f64.promote_f32
        0x05, 0x00, 0x20, 0x00, 0xB6, 0x0B, // f32.demote_f64
    };

    var dec = zygos.Decoder.init(&wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var codegen = zygos.llvm_aot.LlvmCodegen.init(allocator);
    if (!has_llvm) return;

    const ir_str = try codegen.emitModuleLlvmIr(&mod, .{ .canonicalize_nan = true });
    defer allocator.free(ir_str);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "llvm.fma.f32") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "llvm.fma.f64") != null);

    const pair = std.crypto.sign.Ed25519.KeyPair.generate(std.Options.debug_io);
    const out_path = "aot_fma_canon_test.zygos-aot";
    try codegen.compileModuleWithConfig(&mod, out_path, pair.secret_key.toBytes(), .{ .opt_level = 3, .canonicalize_nan = true });
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, out_path) catch {};

    var aot_inst = try codegen.loadModule(out_path, pair.public_key.bytes);
    defer aot_inst.deinit();

    var vmctx = zygos.llvm_aot.VmContext{
        .memory_base = null,
        .memory_size = 0,
        .globals = null,
        .epoch_ptr = null,
        .epoch_deadline = std.math.maxInt(u64),
        .stack_depth = 0,
        .imported_funcs = null,
        .trap_oob_ptr = zygos.llvm_aot.host_trap_oob,
        .trap_epoch_ptr = zygos.llvm_aot.host_trap_epoch,
        .trap_stack_ptr = zygos.llvm_aot.host_trap_stack,
    };

    const neg_zero32: f32 = @bitCast(@as(u32, 0x8000_0000));
    const r_neg0_32 = try aot_inst.invokeGeneric(0, &vmctx, &.{ .{ .f32 = neg_zero32 }, .{ .f32 = neg_zero32 } }, .f32);
    try std.testing.expectEqual(@as(u32, 0x8000_0000), @as(u32, @bitCast(r_neg0_32.f32)));

    const snan32: f32 = @bitCast(@as(u32, 0x7F80_0001));
    const r_nan32 = try aot_inst.invokeGeneric(0, &vmctx, &.{ .{ .f32 = snan32 }, .{ .f32 = 1.0 } }, .f32);
    try std.testing.expectEqual(@as(u32, 0x7FC0_0000), @as(u32, @bitCast(r_nan32.f32)));

    const neg_zero64: f64 = @bitCast(@as(u64, 0x8000_0000_0000_0000));
    const r_neg0_64 = try aot_inst.invokeGeneric(1, &vmctx, &.{.{ .f64 = neg_zero64 }}, .f64);
    try std.testing.expectEqual(@as(u64, 0x8000_0000_0000_0000), @as(u64, @bitCast(r_neg0_64.f64)));

    const r_sqrt_nan = try aot_inst.invokeGeneric(1, &vmctx, &.{.{ .f64 = -1.0 }}, .f64);
    try std.testing.expectEqual(@as(u64, 0x7FF8_0000_0000_0000), @as(u64, @bitCast(r_sqrt_nan.f64)));

    const r_prom = try aot_inst.invokeGeneric(2, &vmctx, &.{.{ .f32 = snan32 }}, .f64);
    try std.testing.expectEqual(@as(u64, 0x7FF8_0000_0000_0000), @as(u64, @bitCast(r_prom.f64)));

    const snan64: f64 = @bitCast(@as(u64, 0x7FF0_0000_0000_0001));
    const r_dem = try aot_inst.invokeGeneric(3, &vmctx, &.{.{ .f64 = snan64 }}, .f32);
    try std.testing.expectEqual(@as(u32, 0x7FC0_0000), @as(u32, @bitCast(r_dem.f32)));
}

test "LLVM AOT - ARM64 AAPCS64 Import Trampoline Stub & Standalone LlvmAotInstance Import Binding" {
    const allocator = std.testing.allocator;
    const llvm_relocs = zygos.llvm_aot.LlvmAotInstance.Relocations;

    // 1. Verify ARM64 AAPCS64 stub encoding regardless of host architecture.
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var stub_buf: std.ArrayList(u8) = .empty;
    defer stub_buf.deinit(allocator);
    const dummy_ctx = llvm_relocs.LlvmImportBridgeCtx{
        .store = &store,
        .func_addr = 0,
        .allocator = allocator,
    };
    const off = try llvm_relocs.appendLlvmImportTrampolineStubArm64(allocator, &stub_buf, &dummy_ctx);
    try std.testing.expectEqual(@as(usize, 0), off);
    try std.testing.expectEqual(@as(usize, 26 * 4), stub_buf.items.len);
    // Starts with `bti c` (0xD503245F) and ends with `fmov d0, x0` (0x9E670000), `ldp x29, x30, [sp], #224`, `ret` (0xD65F03C0).
    try std.testing.expectEqual(@as(u32, 0xD503245F), std.mem.readInt(u32, stub_buf.items[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0x9E670000), std.mem.readInt(u32, stub_buf.items[stub_buf.items.len - 12 ..][0..4], .little));
    try std.testing.expectEqual(@as(u32, 0xD65F03C0), std.mem.readInt(u32, stub_buf.items[stub_buf.items.len - 4 ..][0..4], .little));

    if (!has_llvm or (comptime builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64)) return;

    // 2. Standalone LlvmAotInstance auto-binding via Linker without JitDispatcher.
    const imp_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0C, 0x02, 0x60, 0x02, 0x7E, 0x7E, 0x01,
        0x7E, 0x60, 0x01, 0x7E, 0x01, 0x7E, 0x02, 0x10,
        0x01, 0x03, 'e',  'n',  'v',  0x08, 'h',  'o',
        's',  't',  '_',  'a',  'd',  'd',  0x00, 0x00,
        0x03, 0x02, 0x01, 0x01, 0x07, 0x08, 0x01, 0x04,
        'c',  'a',  'l',  'c',  0x00, 0x01, 0x0A, 0x0A,
        0x01, 0x08, 0x00, 0x20, 0x00, 0x42, 0x20, 0x10,
        0x00, 0x0B,
    };

    var dec = zygos.Decoder.init(&imp_wasm);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const params = try allocator.dupe(zygos.types.ValType, &[_]zygos.types.ValType{ .i64, .i64 });
    const results = try allocator.dupe(zygos.types.ValType, &[_]zygos.types.ValType{.i64});
    const func_addr: u32 = @intCast(store.funcs.items.len);
    try store.funcs.append(allocator, .{
        .host = .{
            .type = .{ .params = params, .results = results },
            .func = dummyHostFn,
            .c_func = @ptrCast(&testHostAdd),
        },
    });
    try linker.define("env", "host_add", .{ .func = func_addr });

    var codegen = zygos.llvm_aot.LlvmCodegen.init(allocator);
    const pair = std.crypto.sign.Ed25519.KeyPair.generate(std.Options.debug_io);
    const out_path = "aot_standalone_imports.zygos-aot";
    try codegen.compileModule(&mod, out_path, pair.secret_key.toBytes());
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, out_path) catch {};

    var aot_inst = try codegen.loadModule(out_path, pair.public_key.bytes);
    defer aot_inst.deinit();

    var vmctx = zygos.llvm_aot.VmContext{
        .memory_base = null,
        .memory_size = 0,
        .globals = null,
        .epoch_ptr = null,
        .epoch_deadline = std.math.maxInt(u64),
        .stack_depth = 0,
        .imported_funcs = null,
        .trap_oob_ptr = zygos.llvm_aot.host_trap_oob,
        .trap_epoch_ptr = zygos.llvm_aot.host_trap_epoch,
        .trap_stack_ptr = zygos.llvm_aot.host_trap_stack,
    };

    var mod_loader = zygos.llvm_aot.LlvmAotInstance.Loader.init(allocator);
    try mod_loader.bindLlvmAotImportsWithLinker(&aot_inst, &store, &linker, &mod, &vmctx);
    try std.testing.expect(vmctx.imported_funcs != null);

    const res = try aot_inst.invoke(0, &vmctx, &[_]i64{10});
    try std.testing.expectEqual(@as(i64, 42), res);
}

test "BinaryImageLoader - Trusted O(1) Pre-Verified Startup & Structural Bounds Enforcement" {
    const allocator = std.testing.allocator;
    const img_path = "test_trusted_o1.zygos_mod";
    const bad_hdr_path = "test_trusted_o1_bad_hdr.zygos_mod";

    var mod = zygos.module.Module{ .allocator = allocator };
    defer mod.deinit();

    const code_bytes = &[_]u8{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B };
    var codes = try allocator.alloc(zygos.module.FuncBody, 1);
    codes[0] = .{ .code = try allocator.dupe(u8, code_bytes), .locals = &.{}, .non_escaping_pcs = null };
    mod.codes = codes;

    try zygos.aot.binary_image.BinaryImageLoader.saveBinaryImage(allocator, &mod, img_path);
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, img_path) catch {};

    // Trusted mode skips CRC32 linear pass while preserving O(1) zero-copy mmap.
    {
        var mapped = try zygos.aot.binary_image.BinaryImageLoader.mapBinaryImageZeroCopyExt(allocator, img_path, false);
        defer mapped.deinit();
        try std.testing.expectEqual(@as(usize, 1), mapped.mod.codes.len);
        try std.testing.expect(mapped.containsPtr(mapped.mod.codes[0].code.ptr));
    }

    // Corrupting func_count in header must be caught in O(1) even when verify_checksum=false.
    const raw = try std.Io.Dir.cwd().readFileAlloc(std.Options.debug_io, img_path, allocator, .limited(1024 * 1024));
    defer allocator.free(raw);
    std.mem.writeInt(u32, raw[20..24], 0x7FFF_FFFF, .little);
    try std.Io.Dir.cwd().writeFile(std.Options.debug_io, .{ .sub_path = bad_hdr_path, .data = raw });
    defer std.Io.Dir.cwd().deleteFile(std.Options.debug_io, bad_hdr_path) catch {};

    try std.testing.expectError(
        error.TruncatedBinaryImage,
        zygos.aot.binary_image.BinaryImageLoader.mapBinaryImageZeroCopyExt(allocator, bad_hdr_path, false),
    );
}
