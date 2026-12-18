const std = @import("std");
const builtin = @import("builtin");
const types = @import("../../types.zig");
const module_pkg = @import("../../module.zig");
const jit = @import("../../jit_impl.zig");

const ValType = types.ValType;
const FuncType = types.FuncType;
const FuncBody = module_pkg.FuncBody;
const buildCfg = jit.buildCfg;
const LinearScanAllocator = jit.LinearScanAllocator;
const X64Encoder = jit.X64Encoder;
const Arm64Encoder = jit.Arm64Encoder;
const X64Reg = jit.X64Reg;
const JitMemory = jit.JitMemory;
const ControlFlowGraph = jit.ControlFlowGraph;
const eliminateRedundantBoundsChecks = jit.eliminateRedundantBoundsChecks;
const compileFunctionJit = jit.compileFunctionJit;
const freeDeoptMetadata = jit.freeDeoptMetadata;
const flushInstructionCache = jit.flushInstructionCache;

test "JIT IR: build CFG from simple add function" {
    const allocator = std.testing.allocator;

    const bytecode = [_]u8{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B };
    const func_type = FuncType{
        .params = &[_]ValType{ .i32, .i32 },
        .results = &[_]ValType{.i32},
    };
    const body = FuncBody{
        .locals = &[_]module_pkg.Locals{},
        .code = &bytecode,
    };

    var cfg = try buildCfg(allocator, func_type, body, false, null, false);
    defer cfg.deinit();

    try std.testing.expect(cfg.blocks.items.len >= 1);
    try std.testing.expect(cfg.next_vreg >= 3);
}

test "JIT Register Allocator: allocates distinct physical registers" {
    const allocator = std.testing.allocator;

    const bytecode = [_]u8{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B };
    const func_type = FuncType{
        .params = &[_]ValType{ .i32, .i32 },
        .results = &[_]ValType{.i32},
    };
    const body = FuncBody{
        .locals = &[_]module_pkg.Locals{},
        .code = &bytecode,
    };

    var cfg = try buildCfg(allocator, func_type, body, false, null, false);
    defer cfg.deinit();

    var ls_reg_alloc = LinearScanAllocator.init(allocator);
    defer ls_reg_alloc.deinit();

    const reg_map = try ls_reg_alloc.allocate(&cfg);
    try std.testing.expect(reg_map.len >= 3);
}

test "JIT x64 Encoder: emits valid MOV imm32" {
    const allocator = std.testing.allocator;

    var encoder = X64Encoder.init(allocator);
    defer encoder.deinit();

    try encoder.encode(.{
        .kind = .mov_imm,
        .rd = @backingInt(X64Reg.rax),
        .imm = 42,
        .op_size = 32,
    });

    const code = encoder.getCode();
    try std.testing.expect(code.len > 0);
    try std.testing.expectEqual(@as(u8, 0xB8), code[0]);
    try std.testing.expectEqual(@as(u8, 42), code[1]);
}

test "JIT x64 Encoder: emits valid ADD reg,reg" {
    const allocator = std.testing.allocator;

    var encoder = X64Encoder.init(allocator);
    defer encoder.deinit();

    try encoder.encode(.{
        .kind = .add_reg,
        .rd = @backingInt(X64Reg.rax),
        .rm = @backingInt(X64Reg.rcx),
        .op_size = 32,
    });

    const code = encoder.getCode();
    try std.testing.expect(code.len >= 2);
    try std.testing.expectEqual(@as(u8, 0x01), code[0]);
}

test "JIT x64 Encoder: emits valid RET" {
    const allocator = std.testing.allocator;

    var encoder = X64Encoder.init(allocator);
    defer encoder.deinit();

    try encoder.encode(.{ .kind = .ret });

    const code = encoder.getCode();
    try std.testing.expectEqual(@as(usize, 1), code.len);
    try std.testing.expectEqual(@as(u8, 0xC3), code[0]);
}

test "JIT ARM64 Encoder: emits valid ADD instruction" {
    const allocator = std.testing.allocator;

    var encoder = Arm64Encoder.init(allocator);
    defer encoder.deinit();

    try encoder.emitAddReg(0, 1, 2, false);

    const code = encoder.getCode();
    try std.testing.expectEqual(@as(usize, 4), code.len);

    const word = std.mem.readInt(u32, code[0..4], .little);
    try std.testing.expectEqual(@as(u32, 0), word >> 31);
}

test "JIT ARM64 Encoder: emits valid RET" {
    const allocator = std.testing.allocator;

    var encoder = Arm64Encoder.init(allocator);
    defer encoder.deinit();

    try encoder.emitRet();

    const code = encoder.getCode();
    try std.testing.expectEqual(@as(usize, 4), code.len);
    const word = std.mem.readInt(u32, code[0..4], .little);
    try std.testing.expectEqual(@as(u32, 0xD65F03C0), word);
}

test "JIT ARM64 Encoder: deopt_trap restores SP (+240) before jumping to epilogue" {
    const allocator = std.testing.allocator;

    var encoder = Arm64Encoder.init(allocator);
    defer encoder.deinit();

    try encoder.encode(.{
        .kind = .deopt_trap,
        .jump_target = 0x10,
        .imm = 3,
    });

    const code = encoder.getCode();
    try std.testing.expect(code.len >= 12);
    try std.testing.expectEqual(@as(usize, 0), code.len % 4);
    const first_word = std.mem.readInt(u32, code[0..4], .little);
    const blr_word = std.mem.readInt(u32, code[code.len - 12 ..][0..4], .little);
    const add_sp_word = std.mem.readInt(u32, code[code.len - 8 ..][0..4], .little);
    const b_epilogue_word = std.mem.readInt(u32, code[code.len - 4 ..][0..4], .little);
    // SUB SP, SP, #240 -> ... -> BLR X17 -> ADD SP, SP, #240 -> B 0xFFFFFFFE
    try std.testing.expectEqual(@as(u32, 0xD103C3FF), first_word);
    try std.testing.expectEqual(@as(u32, 0xD63F0220), blr_word);
    try std.testing.expectEqual(@as(u32, 0x9103C3FF), add_sp_word);
    try std.testing.expectEqual(@as(u32, 0x14000000), b_epilogue_word);
}

test "JIT Memory: alloc and protect W^X" {
    if (comptime builtin.cpu.arch.isWasm()) return error.SkipZigTest;

    const allocator = std.testing.allocator;

    var mem = try JitMemory.alloc(allocator, 4096);
    defer mem.deinit();

    try std.testing.expectEqual(JitMemory.ProtectionState.writable, mem.state);

    const test_code = [_]u8{ 0x90, 0xC3 };
    const offset = try mem.writeCode(&test_code);
    try std.testing.expectEqual(@as(usize, 0), offset);

    try mem.protectAndFlush();
    try std.testing.expectEqual(JitMemory.ProtectionState.executable, mem.state);
}

test "JIT Memory: reject write after protect" {
    if (comptime builtin.cpu.arch.isWasm()) return error.SkipZigTest;

    const allocator = std.testing.allocator;

    var mem = try JitMemory.alloc(allocator, 4096);
    defer mem.deinit();

    try mem.protectAndFlush();

    const data = [_]u8{0x90};
    const result = mem.writeCode(&data);
    try std.testing.expectError(error.JitMemoryNotWritable, result);
}

test "JIT Memory: reject oversized allocation" {
    const allocator = std.testing.allocator;

    const result = JitMemory.alloc(allocator, 512 * 1024 * 1024);
    try std.testing.expectError(error.JitAllocationTooLarge, result);
}

test "JIT Memory: reject zero-size allocation" {
    const allocator = std.testing.allocator;

    const result = JitMemory.alloc(allocator, 0);
    try std.testing.expectError(error.JitAllocationZeroSize, result);
}

test "JIT Optimization: eliminateRedundantBoundsChecks detects and marks redundant load" {
    const allocator = std.testing.allocator;

    var cfg = ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    const block_id = try cfg.newBlock();
    const block = cfg.getBlock(block_id);

    try block.instructions.append(.{
        .op = .load_local,
        .dst = .{ .vreg = 1 },
        .src1 = .{ .local = 0 },
    });

    try block.instructions.append(.{
        .op = .i32_load,
        .dst = .{ .vreg = 2 },
        .src1 = .{ .vreg = 1 },
        .extra = 8,
    });

    try block.instructions.append(.{
        .op = .i32_load,
        .dst = .{ .vreg = 3 },
        .src1 = .{ .vreg = 1 },
        .extra = 8,
    });

    const eliminated = try eliminateRedundantBoundsChecks(allocator, &cfg);
    try std.testing.expectEqual(@as(usize, 1), eliminated);

    try std.testing.expectEqual(false, block.instructions.items[1].skip_bounds_check);
    try std.testing.expectEqual(true, block.instructions.items[2].skip_bounds_check);
}

fn expectJitCode(native_code: []const u8, comptime expect_arm64_leaf_no_frame: bool) !void {
    switch (comptime builtin.cpu.arch) {
        .x86_64 => {
            try std.testing.expect(native_code.len > 4);
            // ENDBR64 (0xF3 0x0F 0x1E 0xFA) from emitPrologueX64, leaf omits push rbp (0x55), ends in RET (0xC3).
            try std.testing.expectEqual(@as(u8, 0xF3), native_code[0]);
            try std.testing.expect(native_code[4] != 0x55);
            try std.testing.expectEqual(@as(u8, 0xC3), native_code[native_code.len - 1]);
        },
        .aarch64 => {
            try std.testing.expect(native_code.len >= 8);
            try std.testing.expectEqual(@as(usize, 0), native_code.len % 4);
            // emitPrologueArm64 emits BTI c (0xD503245F) without PACIASP; STP X29, X30, [SP, #-16]! (0xA9BF7BFD) is omitted only when is_leaf_no_frame holds; emitEpilogueArm64 ends in RET (0xD65F03C0).
            const first_word = std.mem.readInt(u32, native_code[0..4], .little);
            const second_word = std.mem.readInt(u32, native_code[4..8], .little);
            const last_word = std.mem.readInt(u32, native_code[native_code.len - 4 ..][0..4], .little);
            try std.testing.expectEqual(@as(u32, 0xD503245F), first_word);
            if (expect_arm64_leaf_no_frame) {
                try std.testing.expect(second_word != 0xA9BF7BFD);
            } else {
                try std.testing.expectEqual(@as(u32, 0xA9BF7BFD), second_word);
            }
            try std.testing.expectEqual(@as(u32, 0xD65F03C0), last_word);
        },
        else => {
            try std.testing.expect(native_code.len > 4);
        },
    }
}

test "JIT Pipeline: compile simple add function" {
    const allocator = std.testing.allocator;

    const bytecode = [_]u8{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B };
    const func_type = FuncType{
        .params = &[_]ValType{ .i32, .i32 },
        .results = &[_]ValType{.i32},
    };
    const body = FuncBody{
        .locals = &[_]module_pkg.Locals{},
        .code = &bytecode,
    };

    var compile_res = try compileFunctionJit(allocator, func_type, body, 0, .optimizing, false);
    const native_code = compile_res.code;
    defer allocator.free(native_code);
    defer freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();

    try expectJitCode(native_code, false);
}

test "JIT Pipeline: compile i32.const function" {
    const allocator = std.testing.allocator;

    const bytecode = [_]u8{ 0x41, 0x2A, 0x0B };
    const func_type = FuncType{
        .params = &[_]ValType{},
        .results = &[_]ValType{.i32},
    };
    const body = FuncBody{
        .locals = &[_]module_pkg.Locals{},
        .code = &bytecode,
    };

    var compile_res = try compileFunctionJit(allocator, func_type, body, 0, .optimizing, false);
    const native_code = compile_res.code;
    defer allocator.free(native_code);
    defer freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();

    try expectJitCode(native_code, true);
}

test "JIT Pipeline: compile function with locals" {
    const allocator = std.testing.allocator;

    const bytecode = [_]u8{ 0x20, 0x00, 0x21, 0x01, 0x20, 0x01, 0x0B };
    const func_type = FuncType{
        .params = &[_]ValType{.i32},
        .results = &[_]ValType{.i32},
    };
    var locals = [_]module_pkg.Locals{
        .{ .count = 1, .type = .i32 },
    };
    const body = FuncBody{
        .locals = &locals,
        .code = &bytecode,
    };

    var compile_res = try compileFunctionJit(allocator, func_type, body, 0, .optimizing, false);
    const native_code = compile_res.code;
    defer allocator.free(native_code);
    defer freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();

    try std.testing.expect(native_code.len > 0);
}

test "JIT Jump Resolver: patches forward jumps correctly" {
    const allocator = std.testing.allocator;

    var encoder = X64Encoder.init(allocator);
    defer encoder.deinit();

    try encoder.encode(.{ .kind = .label, .jump_target = 0 });
    try encoder.encode(.{ .kind = .jmp, .jump_target = 1 });
    try encoder.encode(.{ .kind = .nop });
    try encoder.encode(.{ .kind = .nop });
    try encoder.encode(.{ .kind = .label, .jump_target = 1 });
    try encoder.encode(.{ .kind = .ret });

    try encoder.resolveJumps();

    const code = encoder.getCode();
    try std.testing.expect(code.len > 0);

    const jmp_offset = std.mem.readInt(i32, code[1..5], .little);
    try std.testing.expectEqual(@as(i32, 2), jmp_offset);
}

test "JIT I-Cache Flush: does not crash" {
    if (comptime builtin.cpu.arch.isWasm()) return error.SkipZigTest;

    const allocator = std.testing.allocator;

    var mem = try JitMemory.alloc(allocator, 4096);
    defer mem.deinit();

    const test_code = [_]u8{ 0x90, 0x90, 0x90, 0xC3 };
    _ = try mem.writeCode(&test_code);

    flushInstructionCache(mem.ptr, test_code.len);
}
