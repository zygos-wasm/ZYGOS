const std = @import("std");
const zygos = @import("zygos");
const types = zygos.types;
const module = zygos.module;

fn printOperand(op: zygos.jit_impl.IrOperand) void {
    switch (op) {
        .none => std.debug.print("none", .{}),
        .vreg => |v| std.debug.print("v{d}", .{v}),
        .imm_i32 => |v| std.debug.print("i32:{d}", .{v}),
        .imm_i64 => |v| std.debug.print("i64:{d}", .{v}),
        .imm_f32 => |v| std.debug.print("f32:{d}", .{v}),
        .imm_f64 => |v| std.debug.print("f64:{d}", .{v}),
        .imm_v128 => |v| std.debug.print("v128:0x{x}", .{v}),
        .local => |v| std.debug.print("local:{d}", .{v}),
        .stack_slot => |v| std.debug.print("slot:{d}", .{v}),
    }
}

fn dumpModuleIr(allocator: std.mem.Allocator, mod: *const module.Module) !void {
    if (comptime !zygos.has_native_jit) {
        std.debug.print("Native JIT IR unavailable in pure-interpreter or freestanding build.\n", .{});
        return;
    }

    const is_mem64 = if (mod.memories.len > 0) mod.memories[0].limits.is_64 else false;
    for (mod.codes, 0..) |func_body, func_idx| {
        if (func_idx >= mod.functions.len) return error.InvalidFunctionIndex;
        const type_idx = mod.functions[func_idx];
        if (type_idx >= mod.types.len or mod.types[type_idx].def != .func) return error.InvalidTypeIndex;
        const func_type = mod.types[type_idx].def.func;

        var cfg = try zygos.jit_impl.buildCfg(allocator, func_type, func_body, is_mem64, mod, false);
        defer cfg.deinit();

        std.debug.print("func_{d} (params={d}, results={d}, vregs={d}):\n", .{
            func_idx,
            func_type.params.len,
            func_type.results.len,
            cfg.next_vreg,
        });
        for (cfg.blocks.items) |bb| {
            std.debug.print("  bb_{d} (term={s}, succ=[{?d}, {?d}]):\n", .{
                bb.id,
                @tagName(bb.terminator),
                bb.successors[0],
                bb.successors[1],
            });
            for (bb.instructions.items) |instr| {
                std.debug.print("    {s} dst=", .{@tagName(instr.op)});
                printOperand(instr.dst);
                std.debug.print(" src1=", .{});
                printOperand(instr.src1);
                std.debug.print(" src2=", .{});
                printOperand(instr.src2);
                std.debug.print(" extra={d}\n", .{instr.extra});
            }
        }
    }
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var wasm_path: ?[]const u8 = null;
    var aot_out_path: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--emit-aot") and i + 1 < args.len) {
            aot_out_path = args[i + 1];
            i += 1;
        } else if (wasm_path == null) {
            wasm_path = args[i];
        }
    }

    if (wasm_path) |path| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, path, allocator, std.Io.Limit.limited(64 * 1024 * 1024));
        defer allocator.free(bytes);

        var mod = try zygos.parseAndValidate(allocator, bytes);
        defer mod.deinit();

        try dumpModuleIr(allocator, &mod);

        if (aot_out_path) |out_path| {
            if (comptime zygos.has_native_jit and zygos.llvm_aot.has_llvm) {
                var codegen = zygos.llvm_aot.LlvmCodegen.init(allocator);
                var seed: [32]u8 = undefined;
                init.io.random(&seed);
                const key_pair = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
                try codegen.compileModule(&mod, out_path, key_pair.secret_key.toBytes());
                std.debug.print("Compiled signed LLVM AOT artifact: {s}\n", .{out_path});
            } else {
                std.debug.print("LLVM AOT backend is disabled (build with -Dllvm=true to emit {s}).\n", .{out_path});
            }
        }
        return;
    }

    var params = [_]types.ValType{ .f32, .f32 };
    var results = [_]types.ValType{.f32};
    var types_list = [_]types.CompositeType{
        .{
            .def = .{ .func = .{ .params = &params, .results = &results } },
            .super_types = &.{},
            .is_final = true,
            .rec_group_id = 0,
        },
    };

    var code_bytes = [_]u8{
        0x20, 0x00, // local.get 0
        0x20, 0x01, // local.get 1
        0x92, // f32.add
        0x0B, // end
    };

    var codes = [_]module.FuncBody{
        .{ .locals = &.{}, .code = &code_bytes },
    };
    var functions = [_]u32{0};

    const mod = module.Module{
        .allocator = allocator,
        .types = &types_list,
        .imports = &.{},
        .functions = &functions,
        .tables = &.{},
        .memories = &.{},
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .elements = &.{},
        .codes = &codes,
        .datas = &.{},
    };

    try dumpModuleIr(allocator, &mod);

    if (aot_out_path) |out_path| {
        if (comptime zygos.has_native_jit and zygos.llvm_aot.has_llvm) {
            var codegen = zygos.llvm_aot.LlvmCodegen.init(allocator);
            var seed: [32]u8 = undefined;
            init.io.random(&seed);
            const key_pair = try std.crypto.sign.Ed25519.KeyPair.generateDeterministic(seed);
            try codegen.compileModule(&mod, out_path, key_pair.secret_key.toBytes());
            std.debug.print("Compiled signed LLVM AOT artifact: {s}\n", .{out_path});
        } else {
            std.debug.print("LLVM AOT backend is disabled (build with -Dllvm=true to emit {s}).\n", .{out_path});
        }
    }
}
