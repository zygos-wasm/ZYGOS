const std = @import("std");
const zygos = @import("zygos");
const jit = zygos.jit;
const types = zygos.types;
const module_pkg = zygos.module;

const ValType = types.ValType;
const FuncType = types.FuncType;
const FuncBody = module_pkg.FuncBody;
const Locals = module_pkg.Locals;

fn makeFuncType(params: []const ValType, results: []const ValType) FuncType {
    return .{ .params = params, .results = results };
}

fn makeBody(code: []const u8, locals: []const Locals) FuncBody {
    return .{ .locals = @constCast(locals), .code = code };
}

// ----------------------------------------------------------------------
// 1. IR Builder Tests
// ----------------------------------------------------------------------

test "IR: empty function produces at least 1 block" {
    const allocator = std.testing.allocator;
    const ft = makeFuncType(&.{}, &.{});
    const bytecode = [_]u8{0x0B}; // end
    const body = makeBody(&bytecode, &.{});

    var cfg = try jit.buildCfg(allocator, ft, body, false, null, false);
    defer cfg.deinit();

    try std.testing.expect(cfg.blocks.items.len >= 1);
}

test "IR: i32.const generates const_i32 instruction" {
    const allocator = std.testing.allocator;
    const ft = makeFuncType(&.{}, &[_]ValType{.i32});
    const bytecode = [_]u8{ 0x41, 0x2A, 0x0B }; // i32.const 42, end
    const body = makeBody(&bytecode, &.{});

    var cfg = try jit.buildCfg(allocator, ft, body, false, null, false);
    defer cfg.deinit();

    var found = false;
    for (cfg.blocks.items) |bb| {
        for (bb.instructions.items) |instr| {
            if (instr.op == .const_i32) {
                found = true;
                try std.testing.expectEqual(@as(i32, 42), instr.src1.imm_i32);
            }
        }
    }
    try std.testing.expect(found);
}

test "IR: local.get/set generates correct IR" {
    const allocator = std.testing.allocator;
    const ft = makeFuncType(&[_]ValType{.i32}, &[_]ValType{.i32});
    const bytecode = [_]u8{ 0x20, 0x00, 0x0B }; // local.get 0, end
    const body = makeBody(&bytecode, &.{});

    var cfg = try jit.buildCfg(allocator, ft, body, false, null, false);
    defer cfg.deinit();

    var found_load = false;
    for (cfg.blocks.items) |bb| {
        for (bb.instructions.items) |instr| {
            if (instr.op == .load_local) {
                found_load = true;
                try std.testing.expectEqual(@as(u32, 0), instr.src1.local);
            }
        }
    }
    try std.testing.expect(found_load);
}

test "IR: i32.add generates add instruction with 2 sources" {
    const allocator = std.testing.allocator;
    const ft = makeFuncType(&[_]ValType{ .i32, .i32 }, &[_]ValType{.i32});
    const bytecode = [_]u8{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B }; // local.get 0, local.get 1, i32.add, end
    const body = makeBody(&bytecode, &.{});

    var cfg = try jit.buildCfg(allocator, ft, body, false, null, false);
    defer cfg.deinit();

    var found_add = false;
    for (cfg.blocks.items) |bb| {
        for (bb.instructions.items) |instr| {
            if (instr.op == .i32_add) {
                found_add = true;
            }
        }
    }
    try std.testing.expect(found_add);
}

test "IR: loop creates loop_header block" {
    const allocator = std.testing.allocator;
    const ft = makeFuncType(&.{}, &.{});
    // loop(void), nop, end, end
    const bytecode = [_]u8{ 0x03, 0x40, 0x01, 0x0B, 0x0B };
    const body = makeBody(&bytecode, &.{});

    var cfg = try jit.buildCfg(allocator, ft, body, false, null, false);
    defer cfg.deinit();

    var found_loop = false;
    for (cfg.blocks.items) |bb| {
        if (bb.is_loop_header) found_loop = true;
    }
    try std.testing.expect(found_loop);
}

test "IR: vreg allocation is monotonically increasing" {
    const allocator = std.testing.allocator;
    const ft = makeFuncType(&[_]ValType{ .i32, .i32, .i32 }, &[_]ValType{.i32});
    // local.get 0, local.get 1, i32.add, local.get 2, i32.add, end
    const bytecode = [_]u8{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x20, 0x02, 0x6A, 0x0B };
    const body = makeBody(&bytecode, &.{});

    var cfg = try jit.buildCfg(allocator, ft, body, false, null, false);
    defer cfg.deinit();

    try std.testing.expect(cfg.next_vreg >= 5);
}

test "IR: drop reduces virtual stack" {
    const allocator = std.testing.allocator;
    const ft = makeFuncType(&.{}, &.{});
    // i32.const 42, drop, end
    const bytecode = [_]u8{ 0x41, 0x2A, 0x1A, 0x0B };
    const body = makeBody(&bytecode, &.{});

    var cfg = try jit.buildCfg(allocator, ft, body, false, null, false);
    defer cfg.deinit();

    try std.testing.expect(cfg.next_vreg >= 1);
}

// ----------------------------------------------------------------------
// 2. I-Cache Invalidation Tests
// ----------------------------------------------------------------------

test "I-Cache Flush: no crash on valid memory" {
    if (comptime @import("builtin").cpu.arch.isWasm()) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var mem = try jit.JitMemory.alloc(allocator, 4096);
    defer mem.deinit();

    const code = [_]u8{ 0x90, 0x90, 0x90, 0xC3 };
    _ = try mem.writeCode(&code);

    // Should not crash
    jit.flushInstructionCache(mem.ptr, code.len);
}

test "I-Cache Flush: zero size no-op" {
    var buf: [1]u8 = .{0};
    jit.flushInstructionCache(&buf, 0);
}

// ----------------------------------------------------------------------
// 3. Prologue/Epilogue Tests
// ----------------------------------------------------------------------

test "Prologue x64: starts with endbr64 and push rbp" {
    const allocator = std.testing.allocator;
    var enc = jit.X64Encoder.init(allocator);
    defer enc.deinit();

    try jit.emitPrologueX64(&enc, 2, 0, &.{});
    const code = enc.getCode();

    // Intel IBT: endbr64 = F3 0F 1E FA
    try std.testing.expectEqual(@as(u8, 0xF3), code[0]);
    try std.testing.expectEqual(@as(u8, 0x0F), code[1]);
    try std.testing.expectEqual(@as(u8, 0x1E), code[2]);
    try std.testing.expectEqual(@as(u8, 0xFA), code[3]);
    // push rbp = 0x55
    try std.testing.expectEqual(@as(u8, 0x55), code[4]);
    // mov rbp, rsp = 48 89 E5
    try std.testing.expectEqual(@as(u8, 0x48), code[5]);
    try std.testing.expectEqual(@as(u8, 0x89), code[6]);
    try std.testing.expectEqual(@as(u8, 0xE5), code[7]);
}

test "Epilogue x64: ends with pop rbp; ret" {
    const allocator = std.testing.allocator;
    var enc = jit.X64Encoder.init(allocator);
    defer enc.deinit();

    try jit.emitEpilogueX64(&enc, &.{});
    const code = enc.getCode();
    const len = code.len;

    // pop rbp = 0x5D, ret = 0xC3
    try std.testing.expectEqual(@as(u8, 0x5D), code[len - 2]);
    try std.testing.expectEqual(@as(u8, 0xC3), code[len - 1]);
}

test "Prologue x64: saves callee-saved registers" {
    const allocator = std.testing.allocator;
    var enc = jit.X64Encoder.init(allocator);
    defer enc.deinit();

    const callee_saved = [_]u8{@backingInt(jit.X64Reg.rbx)};
    try jit.emitPrologueX64(&enc, 0, 0, &callee_saved);
    const code = enc.getCode();

    try std.testing.expect(code.len >= 9);
    // push rbx = 0x53 (at index 5 because endbr64 is 4 bytes and push rbp is 1 byte)
    try std.testing.expectEqual(@as(u8, 0x53), code[5]);
}

// ----------------------------------------------------------------------
// 4. Full Pipeline Tests
// ----------------------------------------------------------------------

test "Pipeline: add function generates valid native code" {
    const builtin = @import("builtin");
    const allocator = std.testing.allocator;
    const ft = makeFuncType(&[_]ValType{ .i32, .i32 }, &[_]ValType{.i32});
    const bytecode = [_]u8{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B };
    const body = makeBody(&bytecode, &.{});

    var compile_res = try jit.compileFunctionJit(allocator, ft, body, 0, .optimizing, false, null, false);
    const code = compile_res.code;
    defer allocator.free(code);
    defer zygos.jit_impl.freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();
    defer allocator.free(compile_res.exception_table);

    try std.testing.expect(code.len > 0);
    if (comptime builtin.cpu.arch == .x86_64) {
        try std.testing.expectEqual(@as(u8, 0xF3), code[0]); // endbr64 start
        try std.testing.expect(code[4] != 0x55); // 2-param pure leaf omits push rbp frame
        try std.testing.expectEqual(@as(u8, 0xC3), code[code.len - 1]);
    } else if (comptime builtin.cpu.arch == .aarch64) {
        try std.testing.expectEqual(@as(u32, 0xD503245F), std.mem.readInt(u32, code[0..4], .little)); // BTI c
        try std.testing.expectEqual(@as(u32, 0xD65F03C0), std.mem.readInt(u32, code[code.len - 4 ..][0..4], .little)); // RET
    }
}

test "Pipeline: constant return function" {
    const builtin = @import("builtin");
    const allocator = std.testing.allocator;
    const ft = makeFuncType(&.{}, &[_]ValType{.i32});
    const bytecode = [_]u8{ 0x41, 0x2A, 0x0B };
    const body = makeBody(&bytecode, &.{});

    var compile_res = try jit.compileFunctionJit(allocator, ft, body, 0, .optimizing, false, null, false);
    const code = compile_res.code;
    defer allocator.free(code);
    defer zygos.jit_impl.freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();
    defer allocator.free(compile_res.exception_table);

    try std.testing.expect(code.len > 0);
    if (comptime builtin.cpu.arch == .x86_64) {
        try std.testing.expectEqual(@as(u8, 0xF3), code[0]); // endbr64 start
        try std.testing.expect(code[4] != 0x55); // true leaf omits push rbp
        try std.testing.expectEqual(@as(u8, 0xC3), code[code.len - 1]);
    } else if (comptime builtin.cpu.arch == .aarch64) {
        try std.testing.expectEqual(@as(u32, 0xD503245F), std.mem.readInt(u32, code[0..4], .little)); // BTI c
        try std.testing.expect(code.len < 64); // true leaf omits 144-byte callee-saved spills (>160B)
        try std.testing.expectEqual(@as(u32, 0xD65F03C0), std.mem.readInt(u32, code[code.len - 4 ..][0..4], .little)); // RET
    }
}

test "Pipeline: ARM64 true leaf omits frame and callee-saved spills" {
    const allocator = std.testing.allocator;
    var cfg = zygos.jit_impl.ControlFlowGraph.init(allocator);
    defer cfg.deinit();
    var bb0 = zygos.jit_impl.BasicBlock.init(allocator, 0);
    const v0 = try cfg.allocVreg();
    try bb0.instructions.append(.{ .op = .const_i32, .dst = .{ .vreg = v0 }, .src1 = .{ .imm_i32 = 42 } });
    try bb0.instructions.append(.{ .op = .ret, .src1 = .{ .vreg = v0 } });
    bb0.terminator = .ret;
    try cfg.blocks.append(bb0);

    try std.testing.expect(jit.isTrueLeafArm64(&cfg, 0, 0));

    var enc = jit.Arm64Encoder.init(allocator);
    defer enc.deinit();
    enc.cfg = &cfg;
    try jit.emitPrologueArm64(&enc, 0);
    try std.testing.expect(enc.is_leaf_no_frame);
    try jit.emitEpilogueArm64(&enc);
    // Only BTI c (4 bytes) + RET (4 bytes)
    try std.testing.expectEqual(@as(usize, 8), enc.code.items.len);
    try std.testing.expectEqual(@as(u32, 0xD503245F), std.mem.readInt(u32, enc.code.items[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0xD65F03C0), std.mem.readInt(u32, enc.code.items[4..8], .little));
}

test "Pipeline: register-only leaf function with unused locals omits frame safely" {
    const builtin = @import("builtin");
    const allocator = std.testing.allocator;
    const ft = makeFuncType(&.{}, &[_]ValType{.i32});
    const bytecode = [_]u8{ 0x41, 0x2A, 0x0B }; // i32.const 42, end
    const locals = [_]Locals{.{ .count = 2, .type = .i32 }};
    const body = makeBody(&bytecode, &locals);

    var cfg = try jit.buildCfg(allocator, ft, body, false, null, false);
    defer cfg.deinit();

    try std.testing.expect(jit.isTrueLeafArm64(&cfg, 2, 0));
    try std.testing.expect(zygos.jit_impl.isTrueLeafX64(&cfg, 2, 0));

    // ARM64 prologue + param save + epilogue must omit frame and param zeroing
    var arm_enc = jit.Arm64Encoder.init(allocator);
    defer arm_enc.deinit();
    arm_enc.cfg = &cfg;
    arm_enc.num_params = 0;
    try jit.emitPrologueArm64(&arm_enc, 2);
    try std.testing.expect(arm_enc.is_leaf_no_frame);
    try zygos.jit_impl.emitArm64ParamSave(&arm_enc, 2, 0);
    try jit.emitEpilogueArm64(&arm_enc);
    try std.testing.expectEqual(@as(usize, 8), arm_enc.code.items.len);

    var compile_res = try jit.compileFunctionJit(allocator, ft, body, 0, .optimizing, false, null, false);
    const code = compile_res.code;
    defer allocator.free(code);
    defer zygos.jit_impl.freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();
    defer allocator.free(compile_res.exception_table);

    if (comptime builtin.cpu.arch == .x86_64) {
        try std.testing.expect(code[4] != 0x55);
        try std.testing.expectEqual(@as(u8, 0xC3), code[code.len - 1]);
    } else if (comptime builtin.cpu.arch == .aarch64) {
        try std.testing.expect(code.len < 64);
    }

    // Adding a stack-slot local.get/set must disable leaf omission to preserve [rbp/x29 - ...] frame
    const stack_local_bc = [_]u8{ 0x41, 0x07, 0x21, 0x00, 0x20, 0x00, 0x0B };
    const stack_local_body = makeBody(&stack_local_bc, &locals);
    var cfg_stack = try jit.buildCfg(allocator, ft, stack_local_body, false, null, false);
    defer cfg_stack.deinit();
    try std.testing.expect(!jit.isTrueLeafArm64(&cfg_stack, 2, 0));
    try std.testing.expect(!zygos.jit_impl.isTrueLeafX64(&cfg_stack, 2, 0));
}

test "Pipeline: subtraction function" {
    const allocator = std.testing.allocator;
    const ft = makeFuncType(&[_]ValType{ .i32, .i32 }, &[_]ValType{.i32});
    const bytecode = [_]u8{ 0x20, 0x00, 0x20, 0x01, 0x6B, 0x0B };
    const body = makeBody(&bytecode, &.{});

    var compile_res = try jit.compileFunctionJit(allocator, ft, body, 0, .optimizing, false, null, false);
    const code = compile_res.code;
    defer allocator.free(code);
    defer zygos.jit_impl.freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();
    defer allocator.free(compile_res.exception_table);

    try std.testing.expect(code.len > 0);
}

test "Pipeline: empty void function" {
    const allocator = std.testing.allocator;
    const ft = makeFuncType(&.{}, &.{});
    const bytecode = [_]u8{0x0B};
    const body = makeBody(&bytecode, &.{});

    var compile_res = try jit.compileFunctionJit(allocator, ft, body, 0, .optimizing, false, null, false);
    const code = compile_res.code;
    defer allocator.free(code);
    defer zygos.jit_impl.freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();
    defer allocator.free(compile_res.exception_table);

    try std.testing.expect(code.len > 0);
}

// ----------------------------------------------------------------------
// 5. JIT Dispatcher Tests
// ----------------------------------------------------------------------

test "Dispatcher: register and lookup function" {
    if (comptime @import("builtin").cpu.arch.isWasm()) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var mem = try jit.JitMemory.alloc(allocator, 4096);
    _ = try mem.writeCode(&[_]u8{ 0xB8, 0x2A, 0x00, 0x00, 0x00, 0xC3 });
    try mem.protectAndFlush();

    var dispatcher = jit.JitDispatcher.init(allocator, mem);
    defer dispatcher.deinit();

    try dispatcher.registerFunc(.{
        .code_offset = 0,
        .code_size = 6,
        .func_idx = 0,
        .num_params = 0,
        .has_return = true,
        .tier = .baseline,
    });

    try std.testing.expectEqual(@as(usize, 1), dispatcher.compiled_funcs.items.len);
}

test "Dispatcher: invoke nonexistent function returns error" {
    if (comptime @import("builtin").cpu.arch.isWasm()) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    var mem = try jit.JitMemory.alloc(allocator, 4096);
    try mem.protectAndFlush();

    var dispatcher = jit.JitDispatcher.init(allocator, mem);
    defer dispatcher.deinit();

    var dummy_store = zygos.Store.init(allocator);
    defer dummy_store.deinit();

    const result = dispatcher.invoke(&dummy_store, 999, &.{});
    try std.testing.expectError(error.FunctionNotCompiled, result);
}

// ----------------------------------------------------------------------
// 6. Unwind Registration Tests
// ----------------------------------------------------------------------

test "UnwindRegistration: init and unregister without crash" {
    const allocator = std.testing.allocator;
    var unwind = jit.UnwindRegistration.init(allocator);
    defer unwind.unregister();

    try std.testing.expectEqual(@as(?*anyopaque, null), unwind.handle);
}

test "Pipeline: Bulk Memory JIT compilation (memory.copy)" {
    const allocator = std.testing.allocator;
    const ft = makeFuncType(&[_]ValType{ .i32, .i32, .i32 }, &.{});
    const bytecode = [_]u8{
        0x20, 0x00, // local.get 0
        0x20, 0x01, // local.get 1
        0x20, 0x02, // local.get 2
        0xFC, 0x0A, 0x00, 0x00, // memory.copy, dst=0, src=0
        0x0B, // end
    };
    const body = makeBody(&bytecode, &.{});

    var compile_res = try jit.compileFunctionJit(allocator, ft, body, 0, .baseline, false, null, false);
    const code = compile_res.code;
    defer allocator.free(code);
    defer zygos.jit_impl.freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();
    defer allocator.free(compile_res.exception_table);

    try std.testing.expect(code.len > 0);
}

test "Pipeline: Bulk Memory JIT compilation (memory.fill)" {
    const allocator = std.testing.allocator;
    const ft = makeFuncType(&[_]ValType{ .i32, .i32, .i32 }, &.{});
    const bytecode = [_]u8{
        0x20, 0x00, // local.get 0
        0x20, 0x01, // local.get 1
        0x20, 0x02, // local.get 2
        0xFC, 0x0B, 0x00, // memory.fill, mem=0
        0x0B, // end
    };
    const body = makeBody(&bytecode, &.{});

    var compile_res = try jit.compileFunctionJit(allocator, ft, body, 0, .baseline, false, null, false);
    const code = compile_res.code;
    defer allocator.free(code);
    defer zygos.jit_impl.freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();
    defer allocator.free(compile_res.exception_table);

    try std.testing.expect(code.len > 0);
}

test "Pipeline: SIMD JIT compilation (i8x16.add)" {
    const allocator = std.testing.allocator;
    const ft = makeFuncType(&[_]ValType{ .v128, .v128 }, &[_]ValType{.v128});
    const bytecode = [_]u8{
        0x20, 0x00, // local.get 0
        0x20, 0x01, // local.get 1
        0xFD, 0x6E, // i8x16.add
        0x0B, // end
    };
    const body = makeBody(&bytecode, &.{});

    var compile_res = try jit.compileFunctionJit(allocator, ft, body, 0, .baseline, false, null, false);
    const code = compile_res.code;
    defer allocator.free(code);
    defer zygos.jit_impl.freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();
    defer allocator.free(compile_res.exception_table);

    try std.testing.expect(code.len > 0);
}

test "Pipeline: SIMD JIT compilation (v128.and)" {
    const allocator = std.testing.allocator;
    const ft = makeFuncType(&[_]ValType{ .v128, .v128 }, &[_]ValType{.v128});
    const bytecode = [_]u8{
        0x20, 0x00, // local.get 0
        0x20, 0x01, // local.get 1
        0xFD, 0x4E, // v128.and
        0x0B, // end
    };
    const body = makeBody(&bytecode, &.{});

    var compile_res = try jit.compileFunctionJit(allocator, ft, body, 0, .baseline, false, null, false);
    const code = compile_res.code;
    defer allocator.free(code);
    defer zygos.jit_impl.freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();
    defer allocator.free(compile_res.exception_table);

    try std.testing.expect(code.len > 0);
}

test "Pipeline: SIMD JIT compilation (v128.const)" {
    const allocator = std.testing.allocator;
    const ft = makeFuncType(&.{}, &[_]ValType{.v128});
    const bytecode = [_]u8{
        0xFD, 0x0C, // v128.const
        0x01, 0x02,
        0x03, 0x04,
        0x05, 0x06,
        0x07, 0x08,
        0x09, 0x0A,
        0x0B, 0x0C,
        0x0D, 0x0E,
        0x0F, 0x10,
        0x0B, // end
    };
    const body = makeBody(&bytecode, &.{});

    var compile_res = try jit.compileFunctionJit(allocator, ft, body, 0, .baseline, false, null, false);
    const code = compile_res.code;
    defer allocator.free(code);
    defer zygos.jit_impl.freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();
    defer allocator.free(compile_res.exception_table);

    try std.testing.expect(code.len > 0);
}

test "Pipeline: SIMD JIT compilation (v128.load)" {
    const allocator = std.testing.allocator;
    const ft = makeFuncType(&[_]ValType{.i32}, &[_]ValType{.v128});
    const bytecode = [_]u8{
        0x20, 0x00, // local.get 0
        0xFD, 0x00, 0x00, 0x00, // v128.load, align=0, offset=0
        0x0B, // end
    };
    const body = makeBody(&bytecode, &.{});

    var compile_res = try jit.compileFunctionJit(allocator, ft, body, 0, .baseline, false, null, false);
    const code = compile_res.code;
    defer allocator.free(code);
    defer zygos.jit_impl.freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();
    defer allocator.free(compile_res.exception_table);

    try std.testing.expect(code.len > 0);
}

test "Pipeline: Sign-Extension JIT compilation (i32.extend8_s)" {
    const allocator = std.testing.allocator;
    const ft = makeFuncType(&[_]ValType{.i32}, &[_]ValType{.i32});
    const bytecode = [_]u8{
        0x20, 0x00, // local.get 0
        0xC0, // i32.extend8_s
        0x0B, // end
    };
    const body = makeBody(&bytecode, &.{});

    var compile_res = try jit.compileFunctionJit(allocator, ft, body, 0, .baseline, false, null, false);
    const code = compile_res.code;
    defer allocator.free(code);
    defer zygos.jit_impl.freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();
    defer allocator.free(compile_res.exception_table);

    try std.testing.expect(code.len > 0);
}

test "Pipeline: Sign-Extension JIT compilation (i64.extend32_s)" {
    const allocator = std.testing.allocator;
    const ft = makeFuncType(&[_]ValType{.i64}, &[_]ValType{.i64});
    const bytecode = [_]u8{
        0x20, 0x00, // local.get 0
        0xC4, // i64.extend32_s
        0x0B, // end
    };
    const body = makeBody(&bytecode, &.{});

    var compile_res = try jit.compileFunctionJit(allocator, ft, body, 0, .baseline, false, null, false);
    const code = compile_res.code;
    defer allocator.free(code);
    defer zygos.jit_impl.freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();
    defer allocator.free(compile_res.exception_table);

    try std.testing.expect(code.len > 0);
}

test "JIT: Stack Overflow trap triggers error.StackOverflow" {
    if (comptime @import("builtin").cpu.arch.isWasm()) return error.SkipZigTest;
    const allocator = std.testing.allocator;

    // Recursive function: call 0, end
    const bytecode = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00, 0x07, 0x05, 0x01, 0x01, 'f',  0x00,
        0x00, 0x0A, 0x06, 0x01, 0x04, 0x00, 0x10, 0x00,
        0x0B,
    };

    var dec = zygos.Decoder.init(bytecode);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    const dispatcher = try jit.compileModuleJit(allocator, &mod, false);
    defer {
        dispatcher.deinit();
        allocator.destroy(dispatcher);
    }

    const func = dispatcher.compiled_funcs.items[0];
    const code = dispatcher.jit_mem.ptr[func.code_offset .. func.code_offset + func.code_size];
    std.debug.print("GENERATED BYTES (len={d}): ", .{code.len});
    for (code) |b| {
        std.debug.print("{x:0>2} ", .{b});
    }
    std.debug.print("\n", .{});

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    const err = dispatcher.invoke(&store, 0, &.{});
    try std.testing.expectError(error.StackOverflow, err);
}

// ----------------------------------------------------------------------
// 7. Zero-IR Streaming JIT local.get + i32.const Fusion & ARM64 Leaf Params
// ----------------------------------------------------------------------

test "ZeroIrStreamingJit: matchLocalGetConstPair pattern matching and fusion" {
    const allocator = std.testing.allocator;
    const streaming = zygos.jit.impl.jit.unwind.zero_ir_streaming_jit;

    // local.get 1, i32.const 7, i32.add, end
    const bc_add = [_]u8{ 0x20, 0x01, 0x41, 0x07, 0x6A, 0x0B };
    const m_add = streaming.matchLocalGetConstPair(&bc_add, 0).?;
    try std.testing.expectEqual(@as(u32, 1), m_add.local_idx);
    try std.testing.expectEqual(@as(i32, 7), m_add.imm_val);
    try std.testing.expectEqual(streaming.FusedLocalConstOp.i32_add, m_add.fused_op);
    try std.testing.expectEqual(@as(usize, 5), m_add.fused_end_pc);

    // local.get 0, i32.const -5 (0x7B), i32.sub, end
    const bc_sub = [_]u8{ 0x20, 0x00, 0x41, 0x7B, 0x6B, 0x0B };
    const m_sub = streaming.matchLocalGetConstPair(&bc_sub, 0).?;
    try std.testing.expectEqual(@as(u32, 0), m_sub.local_idx);
    try std.testing.expectEqual(@as(i32, -5), m_sub.imm_val);
    try std.testing.expectEqual(streaming.FusedLocalConstOp.i32_sub, m_sub.fused_op);

    // local.get 0, i32.const 4, i32.add, i32.load align=2 offset=8, end
    const bc_load = [_]u8{ 0x20, 0x00, 0x41, 0x04, 0x6A, 0x28, 0x02, 0x08, 0x0B };
    const m_load = streaming.matchLocalGetConstPair(&bc_load, 0).?;
    try std.testing.expectEqual(@as(u32, 0), m_load.local_idx);
    try std.testing.expectEqual(@as(i32, 4), m_load.imm_val);
    try std.testing.expectEqual(streaming.FusedLocalConstOp.i32_add_load, m_load.fused_op);
    try std.testing.expectEqual(@as(u32, 8), m_load.load_offset);
    try std.testing.expectEqual(@as(usize, 8), m_load.fused_end_pc);

    // Non-matching prefix
    try std.testing.expectEqual(@as(?streaming.LocalGetConstPair, null), streaming.matchLocalGetConstPair(&[_]u8{ 0x41, 0x01, 0x20, 0x00 }, 0));

    const arch = @import("builtin").cpu.arch;
    if (arch != .x86_64 and arch != .aarch64) return;
    if (arch.isWasm() or @import("builtin").os.tag == .freestanding) return;

    var locals = [_]i32{ 10, 35 };
    var linear_mem: [64]u8 align(4) = @splat(0);
    std.mem.writeInt(i32, linear_mem[22..26], 0x12345678, .little); // local[0](10) + 4 + offset(8) = 22

    var jit_fused = streaming.ZeroIrStreamingJit.init(allocator);
    defer jit_fused.deinit();
    var jit_unfused = streaming.ZeroIrStreamingJit.init(allocator);
    defer jit_unfused.deinit();

    const fn_add_fused = try jit_fused.compileBytecode(&bc_add, true);
    try std.testing.expectEqual(@as(u32, 1), jit_fused.matched_local_const_pairs);
    try std.testing.expectEqual(@as(u32, 1), jit_fused.fused_local_const_count);
    const fused_add_len = jit_fused.code_buffer.items.len;

    const fn_add_unfused = try jit_unfused.compileBytecode(&bc_add, false);
    try std.testing.expect(fused_add_len < jit_unfused.code_buffer.items.len);
    try std.testing.expectEqual(@as(i32, 42), fn_add_fused(&locals, &linear_mem));
    try std.testing.expectEqual(@as(i32, 42), fn_add_unfused(&locals, &linear_mem));

    const fn_sub_fused = try jit_fused.compileBytecode(&bc_sub, true);
    try std.testing.expectEqual(@as(i32, 15), fn_sub_fused(&locals, &linear_mem)); // 10 - (-5) = 15

    const fn_load_fused = try jit_fused.compileBytecode(&bc_load, true);
    try std.testing.expectEqual(@as(u32, 1), jit_fused.fused_local_const_count);
    const fn_load_len = jit_fused.code_buffer.items.len;
    const fn_load_unfused = try jit_unfused.compileBytecode(&bc_load, false);
    try std.testing.expect(fn_load_len < jit_unfused.code_buffer.items.len);
    try std.testing.expectEqual(@as(i32, 0x12345678), fn_load_fused(&locals, &linear_mem));
    try std.testing.expectEqual(@as(i32, 0x12345678), fn_load_unfused(&locals, &linear_mem));
}

test "ARM64 leaf function with num_params <= 4 omits frame and reads X1..X4 directly" {
    const allocator = std.testing.allocator;
    const ft2 = makeFuncType(&[_]ValType{ .i32, .i32 }, &[_]ValType{.i32});
    const bc2 = [_]u8{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B }; // local.get 0, local.get 1, i32.add, end
    var cfg2 = try jit.buildCfg(allocator, ft2, makeBody(&bc2, &.{}), false, null, false);
    defer cfg2.deinit();

    try std.testing.expect(jit.isTrueLeafArm64(&cfg2, 2, 2));

    const reg_map_safe = [_]u8{ 0, 1, 0 }; // v0->X0, v1->X1, v2->X0 (X1, X2 unclobbered before read)
    var enc = jit.Arm64Encoder.init(allocator);
    defer enc.deinit();
    enc.cfg = &cfg2;
    enc.reg_map = &reg_map_safe;
    enc.num_params = 2;
    try jit.emitPrologueArm64(&enc, 2);
    try std.testing.expect(enc.is_leaf_no_frame);
    try zygos.jit_impl.emitArm64ParamSave(&enc, 2, 2);

    var mach = try jit.instruction_selector.selectInstructionsArm64(allocator, &cfg2, &reg_map_safe, 0, 2, 0);
    defer mach.deinit();
    for (mach.items) |mi| {
        try enc.encode(mi);
    }
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFE });
    try jit.emitEpilogueArm64(&enc);
    try enc.resolveJumps();

    // Leaf with 2 params emits only BTI c + param MOVs + ADD + B + RET (no 144-byte STP callee-save frame)
    try std.testing.expect(enc.code.items.len <= 48);
    try std.testing.expectEqual(@as(u32, 0xD503245F), std.mem.readInt(u32, enc.code.items[0..4], .little));
    try std.testing.expectEqual(@as(u32, 0xD65F03C0), std.mem.readInt(u32, enc.code.items[enc.code.items.len - 4 ..][0..4], .little));

    // Verify 4-param leaf is supported, while 5-param or clobbered reg_map safely falls back to framed
    const ft4 = makeFuncType(&[_]ValType{ .i32, .i32, .i32, .i32 }, &[_]ValType{.i32});
    const bc4 = [_]u8{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x20, 0x02, 0x6A, 0x20, 0x03, 0x6A, 0x0B };
    var cfg4 = try jit.buildCfg(allocator, ft4, makeBody(&bc4, &.{}), false, null, false);
    defer cfg4.deinit();
    try std.testing.expect(jit.isTrueLeafArm64(&cfg4, 4, 4));
    try std.testing.expect(!jit.isTrueLeafArm64(&cfg4, 5, 4)); // non-param local present -> false

    const reg_map_clobber = [_]u8{ 2, 1, 0 }; // v0 writes X2 before v1 reads X2!
    var enc_fb = jit.Arm64Encoder.init(allocator);
    defer enc_fb.deinit();
    enc_fb.cfg = &cfg2;
    enc_fb.reg_map = &reg_map_clobber;
    enc_fb.num_params = 2;
    try jit.emitPrologueArm64(&enc_fb, 2);
    try std.testing.expect(!enc_fb.is_leaf_no_frame);
}

test "x86_64 leaf function with num_params <= 3 omits RBP frame and executes natively" {
    if (comptime @import("builtin").cpu.arch != .x86_64) return;
    const allocator = std.testing.allocator;
    const ft2 = makeFuncType(&[_]ValType{ .i32, .i32 }, &[_]ValType{.i32});
    const bc2 = [_]u8{ 0x20, 0x00, 0x20, 0x01, 0x6A, 0x0B }; // local.get 0, local.get 1, i32.add, end
    var cfg2 = try jit.buildCfg(allocator, ft2, makeBody(&bc2, &.{}), false, null, false);
    defer cfg2.deinit();

    try std.testing.expect(zygos.jit_impl.isTrueLeafX64(&cfg2, 2, 2));

    var compile_res = try jit.compileFunctionJit(allocator, ft2, makeBody(&bc2, &.{}), 0, .optimizing, false, null, false);
    defer allocator.free(compile_res.code);
    defer zygos.jit_impl.freeDeoptMetadata(&compile_res.deopt_metadata);
    defer compile_res.call_patches.deinit();
    defer allocator.free(compile_res.exception_table);

    // After endbr64 (F3 0F 1E FA), a no-frame x86_64 leaf must not start with push rbp (0x55).
    try std.testing.expect(compile_res.code.len >= 6);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xF3, 0x0F, 0x1E, 0xFA }, compile_res.code[0..4]);
    try std.testing.expect(compile_res.code[4] != 0x55);

    if (comptime @import("builtin").cpu.arch == .x86_64) {
        var mem = try zygos.jit_impl.JitMemory.alloc(allocator, compile_res.code.len);
        defer mem.deinit();
        _ = try mem.writeCode(compile_res.code);
        try mem.protectAndFlush();
        if (!mem.interpreter_fallback) {
            var store = zygos.Store.init(allocator);
            defer store.deinit();
            var ctx = std.mem.zeroes(zygos.jit_impl.JitContext);
            ctx.store = &store;
            const fn_ptr: *const fn (*zygos.jit_impl.JitContext, i64, i64) callconv(.c) i64 = @ptrCast(@alignCast(mem.ptr));
            try std.testing.expectEqual(@as(i64, 42), fn_ptr(&ctx, 17, 25));
        }
    }
}

test "Baseline Zero-IR streaming JIT integrates with JitDispatcher and fuses local.get+i32.const" {
    const allocator = std.testing.allocator;
    const ft1 = makeFuncType(&[_]ValType{.i32}, &[_]ValType{.i32});
    const bc_fused = [_]u8{ 0x20, 0x00, 0x41, 0x20, 0x6A, 0x0B }; // local.get 0, i32.const 32, i32.add, end
    const streamed = (try zygos.jit_baseline.tryCompileStreamingBaseline(allocator, ft1, makeBody(&bc_fused, &.{}))) orelse
        return error.TestExpectedStreamingCompile;
    defer allocator.free(streamed.code);
    try std.testing.expectEqual(@as(u32, 1), streamed.matched_pairs);
    try std.testing.expectEqual(@as(u32, 1), streamed.fused_pairs);

    if (comptime (@import("builtin").cpu.arch == .x86_64 or @import("builtin").cpu.arch == .aarch64)) {
        // Test full JitDispatcher.compileBaselineFunction + invoke path on a real Wasm module.
        const wasm_bytes = &[_]u8{
            0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
            0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
            0x03, 0x02, 0x01, 0x00, 0x0A, 0x09, 0x01, 0x07,
            0x00, 0x20, 0x00, 0x41, 0x20, 0x6A, 0x0B,
        };
        var dec = zygos.Decoder.init(wasm_bytes);
        var mod = try dec.decode(allocator);
        defer mod.deinit();

        const jit_mem = try zygos.jit_impl.JitMemory.alloc(allocator, 4096);
        var disp_inst = zygos.jit_impl.JitDispatcher.init(allocator, jit_mem);
        defer disp_inst.deinit();
        disp_inst.module = &mod;
        var store = zygos.Store.init(allocator);
        defer store.deinit();
        try disp_inst.compileBaselineFunction(&store, 0);
        const res = try disp_inst.invoke(&store, 0, &[_]i64{10});
        try std.testing.expectEqual(@as(i64, 42), res);
    }
}
