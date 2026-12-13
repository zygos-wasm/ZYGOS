const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const jit = zygos.jit.impl;
const RV64Enc = zygos.jit.codegen_riscv64.RiscV64Encoder;

fn compileAndRun(
    allocator: std.mem.Allocator,
    wasm: []const u8,
    func_idx: u32,
    args: []const i64,
) !i64 {
    var module = try zygos.parseAndValidate(allocator, wasm);
    defer module.deinit();

    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const instance = try zygos.instantiate(allocator, &store, &module, &linker);
    defer instance.deinit();
    store.active_instance = instance;

    const disp = try jit.compileModuleJit(allocator, &module, false);
    defer {
        disp.detachFromStore(&store);
        if (disp.decRef()) {
            disp.deinit();
            allocator.destroy(disp);
        }
    }
    disp.attachToStore(&store);

    if (builtin.cpu.arch == .riscv64) {
        try std.testing.expect(!disp.jit_mem.interpreter_fallback);
    }

    return try disp.invoke(&store, func_idx, args);
}

test "RISC-V 64 Native JIT Execution: Loop Sum 1..100" {
    if (comptime builtin.cpu.arch != .riscv64) return;
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x0A, 0x22, 0x01, 0x20,
        0x01, 0x02, 0x7F, // 2 i32 locals (local 1=sum, local 2=i)
        0x41, 0x01, 0x21, 0x02, // i = 1
        0x03, 0x40,
        0x20, 0x01, 0x20, 0x02, 0x6A, 0x21, 0x01, // sum += i
        0x20, 0x02, 0x41, 0x01, 0x6A, 0x22, 0x02, // i += 1
        0x20, 0x00, 0x4C, // i <= n (i32.le_s)
        0x0D, 0x00, 0x0B,
        0x20, 0x01, 0x0B,
    };
    const res = try compileAndRun(std.testing.allocator, &wasm, 0, &.{100});
    try std.testing.expectEqual(@as(i64, 5050), res);
}

test "RISC-V 64 Native JIT Execution: Bitops clz ctz popcnt rotl" {
    if (comptime builtin.cpu.arch != .riscv64) return;
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x0A, 0x18, 0x01, 0x16,
        0x00, 0x20, 0x00, 0x67, 0x20, 0x00, 0x68, 0x6A,
        0x20, 0x00, 0x69, 0x6A, 0x20, 0x00, 0x41, 0x04,
        0x77, 0x41, 0x0F, 0x71, 0x6A, 0x0B,
    };
    const x: i64 = @as(i32, @bitCast(@as(u32, 0x80000000)));
    const res = try compileAndRun(std.testing.allocator, &wasm, 0, &.{x});
    try std.testing.expectEqual(@as(i64, 40), res);

    const res0 = try compileAndRun(std.testing.allocator, &wasm, 0, &.{0});
    try std.testing.expectEqual(@as(i64, 64), res0);
}

test "RISC-V 64 Native JIT Execution: Div/Rem and Trap Semantics" {
    if (comptime builtin.cpu.arch != .riscv64) return;
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x0A, 0x0F, 0x01,
        0x0D, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6D, 0x20,
        0x00, 0x20, 0x01, 0x6F, 0x6A, 0x0B,
    };
    const res = try compileAndRun(std.testing.allocator, &wasm, 0, &.{ -23, 5 });
    try std.testing.expectEqual(@as(i64, -7), @as(i32, @truncate(res)));
    try std.testing.expectError(error.DivisionByZero, compileAndRun(std.testing.allocator, &wasm, 0, &.{ 10, 0 }));
    try std.testing.expectError(error.IntegerOverflow, compileAndRun(std.testing.allocator, &wasm, 0, &.{ -2147483648, -1 }));
}

test "RISC-V 64 Native JIT Execution: Linear Memory, OOB Trap, and FP" {
    if (comptime builtin.cpu.arch != .riscv64) return;
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01,
        0x7F, 0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01,
        0x00, 0x01, 0x0A, 0x14, 0x01, 0x12, 0x00, 0x20,
        0x00, 0x20, 0x01, 0x36, 0x02, 0x00, 0x20, 0x00,
        0x2C, 0x00, 0x00, 0xB7, 0x99, 0x9F, 0xAA, 0x0B,
    };
    const res = try compileAndRun(std.testing.allocator, &wasm, 0, &.{ 64, -81 });
    try std.testing.expectEqual(@as(i64, 9), res);
    try std.testing.expectError(error.MemoryOutOfBounds, compileAndRun(std.testing.allocator, &wasm, 0, &.{ 65536, 1 }));
}

test "RISC-V 64 Native JIT Execution: Recursive Direct Call and High Spill Pressure" {
    if (comptime builtin.cpu.arch != .riscv64) return;
    const fib_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x0A, 0x1E, 0x01, 0x1C,
        0x00, 0x20, 0x00, 0x41, 0x02, 0x48, 0x04, 0x7F,
        0x20, 0x00, 0x05, 0x20, 0x00, 0x41, 0x01, 0x6B,
        0x10, 0x00, 0x20, 0x00, 0x41, 0x02, 0x6B, 0x10,
        0x00, 0x6A, 0x0B, 0x0B,
    };
    const fib10 = try compileAndRun(std.testing.allocator, &fib_wasm, 0, &.{10});
    try std.testing.expectEqual(@as(i64, 55), fib10);

    var spill_wasm = std.ArrayList(u8).empty;
    defer spill_wasm.deinit(std.testing.allocator);
    try spill_wasm.appendSlice(std.testing.allocator, &.{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7E, 0x03,
        0x02, 0x01, 0x00,
    });
    var body = std.ArrayList(u8).empty;
    defer body.deinit(std.testing.allocator);
    try body.append(std.testing.allocator, 0);
    var i: i32 = 1;
    while (i <= 16) : (i += 1) {
        try body.append(std.testing.allocator, 0x42);
        try body.append(std.testing.allocator, @intCast(i));
    }
    var a: usize = 0;
    while (a < 15) : (a += 1) {
        try body.append(std.testing.allocator, 0x7C);
    }
    try body.append(std.testing.allocator, 0x0B);
    try spill_wasm.appendSlice(std.testing.allocator, &.{ 0x0A, @intCast(body.items.len + 2), 0x01, @intCast(body.items.len) });
    try spill_wasm.appendSlice(std.testing.allocator, body.items);

    const spill_sum = try compileAndRun(std.testing.allocator, spill_wasm.items, 0, &.{});
    try std.testing.expectEqual(@as(i64, 136), spill_sum);
}

test "RISC-V 64 Native JIT Execution: Deopt OSR on memory.grow and Live v128 RVV/Helper" {
    if (comptime builtin.cpu.arch != .riscv64) return;
    const osr_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7F, 0x03,
        0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01,
        0x0A, 0x0B, 0x01, 0x09, 0x00, 0x41, 0x07, 0x41,
        0x01, 0x40, 0x00, 0x6A, 0x0B,
    };
    const osr_res = try compileAndRun(std.testing.allocator, &osr_wasm, 0, &.{});
    try std.testing.expectEqual(@as(i64, 8), osr_res);

    // Direct native JIT verification of SIMD v128 pipeline (uses inline RVV when +v, C helper otherwise)
    const allocator = std.testing.allocator;
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var jit_ctx = jit.JitContext{ .store = &store };
    jit_ctx.stack_limit = @intFromPtr(&jit_ctx) - 65536;

    var cfg = jit.ControlFlowGraph.init(allocator);
    defer cfg.deinit();
    try cfg.simd_consts.append(10);
    try cfg.simd_consts.append(20);

    var enc = RV64Enc.init(allocator);
    defer enc.deinit();
    enc.cfg = &cfg;

    try jit.emitPrologueRiscV64(&enc, 1);
    try jit.emitRiscV64ParamSave(&enc, 1, 0);
    const ctx_slot: i32 = -16;
    try enc.encode(.{ .kind = .simd_v128_const_helper, .rd = 11, .imm = 0, .mem_offset = ctx_slot });
    try enc.encode(.{ .kind = .simd_v128_const_helper, .rd = 12, .imm = 1, .mem_offset = ctx_slot });
    try enc.encode(.{ .kind = .simd_i8x16_add_helper, .rd = 13, .rn = 11, .rm = 12, .mem_offset = ctx_slot });
    try enc.encode(.{ .kind = .simd_v128_not_helper, .rd = 10, .rn = 13, .mem_offset = ctx_slot });
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFE });
    try enc.encode(.{ .kind = .label, .jump_target = 0xFFFFFFFF });
    try jit.emitEpilogueRiscV64(&enc);
    try enc.resolveJumps();

    var mem = try jit.JitMemory.alloc(allocator, enc.code.items.len);
    defer mem.deinit();
    _ = try mem.writeCode(enc.code.items);
    try mem.protectAndFlush();

    const fn_ptr: *const fn (*jit.JitContext) callconv(.c) *const u128 = @ptrCast(@alignCast(mem.ptr));
    const vec_ptr = fn_ptr(&jit_ctx);
    const lane0: u8 = @truncate(vec_ptr.*);
    try std.testing.expectEqual(@as(u8, 225), lane0);
}

test "RISC-V 64 Native JIT Execution: Deep 50000 Tail Recursion (return_call) & Tier-2 Optimizing Float Loop" {
    if (comptime builtin.cpu.arch != .riscv64) return;
    const allocator = std.testing.allocator;

    // 1. Deep 50,000-depth native return_call: sum(n, acc) = if (n == 0) acc else return_call sum(n - 1, acc + 2)
    const tail_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x07, 0x01, 0x60, 0x02, 0x7F, 0x7F, 0x01, 0x7F, // type 0: (i32, i32) -> i32
        0x03, 0x02, 0x01, 0x00, // func 0 -> type 0
        0x0A, 0x19, 0x01, 0x17, 0x00, // code section: 1 body of 23 bytes, 0 locals
        0x20, 0x00, 0x45, 0x04, 0x40, // if (i32.eqz (local.get 0))
        0x20, 0x01, 0x0F, // return (local.get 1)
        0x0B, // end if
        0x20, 0x00, 0x41, 0x01, 0x6B, // local.get 0 - 1
        0x20, 0x01, 0x41, 0x02, 0x6A, // local.get 1 + 2
        0x12, 0x00, // return_call 0
        0x0B, // end
    };
    const tail_res = try compileAndRun(allocator, &tail_wasm, 0, &.{ 50000, 7 });
    try std.testing.expectEqual(@as(i64, 100007), tail_res);

    // 2. Tier-2 (.optimizing -> GraphColoringAllocator) dual-bank FP loop: sum_{i=1..10} f64(i) == 55.0
    const f64_loop_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7C, // (i32) -> f64
        0x03, 0x02, 0x01, 0x00, 0x0A, 0x48, 0x01, 0x46,
        0x02,
        0x02, 0x7C, // locals 1, 2: f64 sum, x
        0x01, 0x7F, // local 3: i32 i
        0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x21, 0x01, // sum = 0.0
        0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0, 0x3F, 0x21, 0x02, // x = 1.0
        0x41, 0x01, 0x21, 0x03, // i = 1
        0x03, 0x40, // loop
        0x20, 0x01, 0x20, 0x02, 0xA0, 0x21, 0x01, // sum += x
        0x20, 0x02, 0x44, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0, 0x3F, 0xA0, 0x21, 0x02, // x += 1.0
        0x20, 0x03, 0x41, 0x01, 0x6A, 0x22, 0x03, // i += 1
        0x20, 0x00, 0x4C, 0x0D, 0x00, 0x0B, // i <= n; br_if 0; end loop
        0x20, 0x01, 0x0B, // ret sum
    };
    var fmod = try zygos.parseAndValidate(allocator, &f64_loop_wasm);
    defer fmod.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var fctx = jit.JitContext{ .store = &store };
    fctx.stack_limit = @intFromPtr(&fctx) - 65536;

    const ft = fmod.types[0].def.func;
    var opt_res = try jit.compileFunctionJit(allocator, ft, fmod.codes[0], 0, .optimizing, false, &fmod, false);
    defer {
        for (opt_res.deopt_metadata.items) |*m| m.deinit();
        opt_res.deopt_metadata.deinit();
        opt_res.call_patches.deinit();
        allocator.free(opt_res.code);
        if (opt_res.exception_table.len > 0) allocator.free(opt_res.exception_table);
    }
    try std.testing.expectEqual(@as(usize, 0), opt_res.deopt_metadata.items.len);

    var opt_mem = try jit.JitMemory.alloc(allocator, opt_res.code.len);
    defer opt_mem.deinit();
    _ = try opt_mem.writeCode(opt_res.code);
    try opt_mem.protectAndFlush();

    const f_ptr: *const fn (*jit.JitContext, i64) callconv(.c) i64 = @ptrCast(@alignCast(opt_mem.ptr));
    const f_bits = f_ptr(&fctx, 10);
    const f_val: f64 = @bitCast(f_bits);
    try std.testing.expectEqual(@as(f64, 55.0), f_val);
}

test "RISC-V 64 Native JIT Execution: WasmGC Struct + Array Operations Without Deopt & RVC Loads/Stores" {
    if (comptime builtin.cpu.arch != .riscv64) return;
    const allocator = std.testing.allocator;

    // Type 0: struct { mut i32 } -> 0x5F 0x01 0x7F 0x01
    // Type 1: array (mut i32)  -> 0x5E 0x7F 0x01
    // Type 2: func () -> i32   -> 0x60 0x00 0x01 0x7F
    const gc_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0C, 0x03, 0x5F, 0x01, 0x7F, 0x01, 0x5E,
        0x7F, 0x01, 0x60, 0x00, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x02, // func 0 -> type 2
        0x0A, 0x3E, 0x01, 0x3C, // code sec len 62, 1 body of 60 bytes
        0x02, 0x01, 0x6B, 0x01, 0x6A, // locals: local 0 = structref, local 1 = arrayref
        0x41, 0x2A, 0xFB, 0x00, 0x00, // struct.new 0 (42)
        0x22, 0x00, // local.tee 0
        0x41, 0x07, 0xFB, 0x05, 0x00, 0x00, // struct.set 0 0 = 7
        0x20, 0x00, 0xFB, 0x02, 0x00, 0x00, // struct.get 0 0 -> pushes 7
        0x41, 0x0A, 0x41, 0x04, 0xFB, 0x10, 0x01, // array.new 1 (init=10, len=4)
        0x22, 0x01, // local.tee 1
        0x41, 0x02, 0x41, 0x23, 0xFB, 0x16, 0x01, // array.set 1 (idx=2, val=35)
        0x20, 0x01, 0x41, 0x02, 0xFB, 0x13, 0x01, 0x6A, // 7 + array.get 1 [2] = 42
        0x20, 0x01, 0xFB, 0x17, 0x6A, // + array.len = 46
        0x20, 0x00, 0xFB, 0x20, 0x00, 0x6A, // + ref.test 0 = 47
        0x0B, // end
    };
    var module = try zygos.parseAndValidate(allocator, &gc_wasm);
    defer module.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const instance = try zygos.instantiate(allocator, &store, &module, &linker);
    defer instance.deinit();
    store.active_instance = instance;

    const disp = try jit.compileModuleJit(allocator, &module, false);
    defer {
        disp.detachFromStore(&store);
        if (disp.decRef()) {
            disp.deinit();
            allocator.destroy(disp);
        }
    }
    disp.attachToStore(&store);
    try std.testing.expect(!disp.jit_mem.interpreter_fallback);
    try std.testing.expectEqual(@as(usize, 0), disp.deopt_metadata.count());
    const gc_res = try disp.invoke(&store, 0, &.{});
    try std.testing.expectEqual(@as(i64, 47), gc_res);

    // Execute real RVC 16-bit compressed loads/stores natively when running with +C
    const has_c = std.Target.riscv.featureSetHas(builtin.cpu.features, .c);
    if (has_c) {
        var rvc_enc = RV64Enc.init(allocator);
        defer rvc_enc.deinit();
        rvc_enc.enable_rvc = true;
        try jit.emitPrologueRiscV64(&rvc_enc, 2);
        try jit.emitRiscV64ParamSave(&rvc_enc, 2, 1);
        try rvc_enc.emitLoadSignedOffset(11, 2, 0, 5, 3); // c.ldsp a1, 0(sp) (2B)
        try rvc_enc.emitLoadSignedOffset(10, 8, 0, 5, 3); // c.ld a0, 0(s0) (2B)
        try rvc_enc.emitAddi(10, 0, 42);
        try rvc_enc.emitStoreSignedOffset(10, 2, 8, 5, 3); // c.sdsp a0, 8(sp)
        try rvc_enc.emitLoadSignedOffset(10, 2, 8, 5, 3); // c.ldsp a0, 8(sp)
        try jit.emitEpilogueRiscV64(&rvc_enc);
        var rvc_mem = try jit.JitMemory.alloc(allocator, rvc_enc.code.items.len);
        defer rvc_mem.deinit();
        _ = try rvc_mem.writeCode(rvc_enc.code.items);
        try rvc_mem.protectAndFlush();
        var rvc_ctx = jit.JitContext{ .store = &store };
        rvc_ctx.stack_limit = @intFromPtr(&rvc_ctx) - 65536;
        const rvc_fn: *const fn (*jit.JitContext, i64) callconv(.c) i64 = @ptrCast(@alignCast(rvc_mem.ptr));
        try std.testing.expectEqual(@as(i64, 42), rvc_fn(&rvc_ctx, 9));
    }
}

test "RISC-V 64 Native JIT Execution: 6-Arg Call, 8-Field Struct, ArrayLen & RefTest" {
    if (comptime builtin.cpu.arch != .riscv64) return;
    const allocator = std.testing.allocator;

    const ext_gc_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        // Type section (4 types):
        0x01, 0x24, 0x04,
        0x60, 0x06, 0x7F, 0x7F, 0x7F, 0x7F, 0x7F, 0x7F, 0x01, 0x7F, // 0: (i32*6)->i32
        0x60, 0x00, 0x01, 0x7F, // 1: ()->i32
        0x5F, 0x08, 0x7F, 0x01, 0x7F, 0x01, 0x7F, 0x01, 0x7F, 0x01, 0x7F, 0x01, 0x7F, 0x01, 0x7F, 0x01, 0x7F, 0x01, // 2: struct {8 x mut i32}
        0x5E, 0x7F, 0x01, // 3: array (mut i32)
        // Function section: 3 functions (0->type0, 1->type1, 2->type1)
        0x03, 0x04, 0x03,
        0x00, 0x01, 0x01,
        // Code section:
        0x0A, 0x74, 0x03,
        // func 0: p0 + p1*2 + p2*3 + p3*4 + p4*5 + p5*6
        0x22, 0x00, 0x20,
        0x00, 0x20, 0x01,
        0x41, 0x02, 0x6C,
        0x6A, 0x20, 0x02,
        0x41, 0x03, 0x6C,
        0x6A, 0x20, 0x03,
        0x41, 0x04, 0x6C,
        0x6A, 0x20, 0x04,
        0x41, 0x05, 0x6C,
        0x6A, 0x20, 0x05,
        0x41, 0x06, 0x6C,
        0x6A, 0x0B,
        // func 1: call sum6(1..6) + struct8(10..17)[0] + struct8[7] = 91 + 10 + 17 = 118
        0x33,
        0x01, 0x01, 0x6B,
        0x41, 0x01, 0x41,
        0x02, 0x41, 0x03,
        0x41, 0x04, 0x41,
        0x05, 0x41, 0x06,
        0x10, 0x00, 0x41,
        0x0A, 0x41, 0x0B,
        0x41, 0x0C, 0x41,
        0x0D, 0x41, 0x0E,
        0x41, 0x0F, 0x41,
        0x10, 0x41, 0x11,
        0xFB, 0x00, 0x02,
        0x22, 0x00, 0xFB,
        0x02, 0x02, 0x00,
        0x6A, 0x20, 0x00,
        0xFB, 0x02, 0x02,
        0x07, 0x6A, 0x0B,
        // func 2: array.new(5,6) -> array.len + ref.test 3 + ref.test 2 = 6 + 1 + 0 = 7
        0x1B, 0x01, 0x01,
        0x6A, 0x41, 0x05,
        0x41, 0x06, 0xFB,
        0x10, 0x03, 0x22,
        0x00, 0xFB, 0x17,
        0x20, 0x00, 0xFB,
        0x20, 0x03, 0x6A,
        0x20, 0x00, 0xFB,
        0x20, 0x02, 0x6A,
        0x0B,
    };
    var module = try zygos.parseAndValidate(allocator, &ext_gc_wasm);
    defer module.deinit();
    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    const instance = try zygos.instantiate(allocator, &store, &module, &linker);
    defer instance.deinit();
    store.active_instance = instance;

    const disp = try jit.compileModuleJit(allocator, &module, false);
    defer {
        disp.detachFromStore(&store);
        if (disp.decRef()) {
            disp.deinit();
            allocator.destroy(disp);
        }
    }
    disp.attachToStore(&store);
    try std.testing.expectEqual(@as(usize, 0), disp.deopt_metadata.count());
    try std.testing.expectEqual(@as(i64, 118), try disp.invoke(&store, 1, &.{}));
    try std.testing.expectEqual(@as(i64, 7), try disp.invoke(&store, 2, &.{}));
}

test "RISC-V 64 Native JIT Execution: 4-Arg CallIndirect 4-Slot PIC & Intra-JIT EH" {
    if (comptime builtin.cpu.arch != .riscv64) return;
    const allocator = std.testing.allocator;

    const pic4_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0D, 0x02, 0x60, 0x04, 0x7F, 0x7F, 0x7F,
        0x7F, 0x01, 0x7F, 0x60, 0x00, 0x01, 0x7F, 0x03,
        0x06, 0x05, 0x00, 0x00, 0x00, 0x00, 0x01, 0x04,
        0x04, 0x01, 0x70, 0x00, 0x04, 0x09, 0x0A, 0x01,
        0x00, 0x41, 0x00, 0x0B, 0x04, 0x00, 0x01, 0x02,
        0x03, 0x0A, 0x70, 0x05, 0x10, 0x00, 0x20, 0x00,
        0x20, 0x01, 0x6A, 0x20, 0x02, 0x6A, 0x20, 0x03,
        0x6A, 0x41, 0x0A, 0x6A, 0x0B, 0x10, 0x00, 0x20,
        0x00, 0x20, 0x01, 0x6A, 0x20, 0x02, 0x6A, 0x20,
        0x03, 0x6A, 0x41, 0x14, 0x6A, 0x0B, 0x10, 0x00,
        0x20, 0x00, 0x20, 0x01, 0x6A, 0x20, 0x02, 0x6A,
        0x20, 0x03, 0x6A, 0x41, 0x1E, 0x6A, 0x0B, 0x10,
        0x00, 0x20, 0x00, 0x20, 0x01, 0x6A, 0x20, 0x02,
        0x6A, 0x20, 0x03, 0x6A, 0x41, 0x28, 0x6A, 0x0B,
        // func 4: loop 8x call_indirect(1,2,3,4, i&3)
        0x2A, 0x01, 0x02, 0x7F, 0x03, 0x40, 0x41, 0x01,
        0x41, 0x02, 0x41, 0x03, 0x41, 0x04, 0x20, 0x00,
        0x41, 0x03, 0x71, 0x11, 0x00, 0x00, 0x20, 0x01,
        0x6A, 0x21, 0x01, 0x20, 0x00, 0x41, 0x01, 0x6A,
        0x22, 0x00, 0x41, 0x08, 0x49, 0x0D, 0x00, 0x0B,
        0x20, 0x01, 0x0B,
    };
    var mod = try zygos.parseAndValidate(allocator, &pic4_wasm);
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
    try std.testing.expectEqual(@as(i64, 280), try disp.invoke(&store, 4, &.{}));
    // After 8 iterations warming 4 slots, re-running must produce 0 additional IC misses!
    const misses_after_warmup = store.metrics.jit_ic_misses.load(.acquire);
    try std.testing.expectEqual(@as(i64, 280), try disp.invoke(&store, 4, &.{}));
    try std.testing.expectEqual(misses_after_warmup, store.metrics.jit_ic_misses.load(.acquire));

    // Native Intra-JIT EH (try / catch / throw intra-function + inter-function without longjmp)
    const eh_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x09, 0x02, 0x60, 0x01, 0x7F, 0x00, 0x60,
        0x00, 0x01, 0x7F, 0x03, 0x03, 0x02, 0x01, 0x01,
        0x0D, 0x03, 0x01, 0x00, 0x00, // tag 0: (i32)->()
        0x0A, 0x21, 0x02,
        0x08, 0x00, 0x41, 0x2D, 0x08, 0x00, 0x41, 0x00, 0x0B, // func 0: throw 0 (45)
        0x16, 0x00, 0x06, 0x7F, 0x10, 0x00, 0x07, 0x00, 0x41, 0x17, 0x6A, 0x0B, // call 0 caught -> +23 = 68
        0x06, 0x7F, 0x41, 0x0A, 0x08, 0x00, 0x07, 0x00, 0x0B, 0x6A, 0x0B, // + intra throw 0 (10) = 78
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
