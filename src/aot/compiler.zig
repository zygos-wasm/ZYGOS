const std = @import("std");
const builtin = @import("builtin");
const module = @import("../module.zig");
const types = @import("../types.zig");
const aot = @import("../aot.zig");
const ExecutableMemory = @import("memory.zig").ExecutableMemory;
const AotInstance = @import("instance.zig").AotInstance;
const emit_ops = @import("emit_ops.zig");
const emit_tls = @import("emit_tls.zig");
const emit_arm64 = @import("emit_arm64.zig");

const readBlockType = emit_ops.readBlockType;

fn appendDisp32(allocator: std.mem.Allocator, code: *std.ArrayList(u8), disp: i32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(i32, &buf, disp, .little);
    try code.appendSlice(allocator, &buf);
}

fn emitLoadLocalRbp(allocator: std.mem.Allocator, code: *std.ArrayList(u8), disp32: i32) !void {
    try code.appendSlice(allocator, &[_]u8{ 0x48, 0x8B, 0x85 }); // mov rax, [rbp + disp32]
    try appendDisp32(allocator, code, disp32);
}

fn emitStoreLocalRbp(allocator: std.mem.Allocator, code: *std.ArrayList(u8), disp32: i32) !void {
    try code.appendSlice(allocator, &[_]u8{ 0x48, 0x89, 0x85 }); // mov [rbp + disp32], rax
    try appendDisp32(allocator, code, disp32);
}

fn emitStoreGpToRbp(allocator: std.mem.Allocator, code: *std.ArrayList(u8), reg: u4, disp32: i32) !void {
    const rex: u8 = if (reg >= 8) 0x4C else 0x48;
    const modrm: u8 = 0x85 | (@as(u8, @intCast(reg & 7)) << 3);
    try code.appendSlice(allocator, &[_]u8{ rex, 0x89, modrm });
    try appendDisp32(allocator, code, disp32);
}

fn emitStoreXmmToRbp(allocator: std.mem.Allocator, code: *std.ArrayList(u8), xmm: u3, val_type: types.ValType, disp32: i32) !void {
    const modrm: u8 = 0x85 | (@as(u8, xmm) << 3);
    if (val_type == .f32) {
        try code.appendSlice(allocator, &[_]u8{ 0x48, 0xC7, 0x85 }); // mov qword [rbp + disp32], 0
        try appendDisp32(allocator, code, disp32);
        try code.appendSlice(allocator, &[_]u8{ 0, 0, 0, 0 });
        try code.appendSlice(allocator, &[_]u8{ 0x66, 0x0F, 0x7E, modrm }); // movd [rbp + disp32], xmmN
    } else {
        try code.appendSlice(allocator, &[_]u8{ 0x66, 0x48, 0x0F, 0x7E, modrm }); // movq [rbp + disp32], xmmN
    }
    try appendDisp32(allocator, code, disp32);
}

fn localSlotDisp32(idx: usize) !i32 {
    const byte_off = std.math.mul(usize, idx, 8) catch return error.TooManyLocals;
    const total_off = std.math.add(usize, 16, byte_off) catch return error.TooManyLocals;
    const off_i32 = std.math.cast(i32, total_off) orelse return error.TooManyLocals;
    return -off_i32;
}

fn emitReturnEpilogue(allocator: std.mem.Allocator, code: *std.ArrayList(u8), has_result: bool) !void {
    if (has_result) {
        try code.appendSlice(allocator, &[_]u8{ 0x58, 0x66, 0x48, 0x0F, 0x6E, 0xC0 }); // pop rax; movq xmm0, rax
    } else {
        try code.appendSlice(allocator, &[_]u8{ 0x31, 0xC0 }); // xor eax, eax
    }
    try code.appendSlice(allocator, &[_]u8{ 0x4C, 0x8B, 0x75, 0xF8, 0x48, 0x89, 0xEC, 0x5D, 0xC3 }); // mov r14, [rbp-8]; mov rsp, rbp; pop rbp; ret
}

fn emitStackUnwindToDepth(allocator: std.mem.Allocator, code: *std.ArrayList(u8), frame_size: usize, target_depth: usize, arity: usize) !void {
    const target_off = frame_size + target_depth * 8;
    const disp = -(std.math.cast(i32, target_off) orelse return error.TooManyLocals);
    if (arity == 1) {
        try code.append(allocator, 0x58); // pop rax
        try code.appendSlice(allocator, &[_]u8{ 0x48, 0x8D, 0xA5 }); // lea rsp, [rbp + disp32]
        try appendDisp32(allocator, code, disp);
        try code.append(allocator, 0x50); // push rax
    } else {
        try code.appendSlice(allocator, &[_]u8{ 0x48, 0x8D, 0xA5 }); // lea rsp, [rbp + disp32]
        try appendDisp32(allocator, code, disp);
    }
}

fn patchRel32At(code: []u8, patch_pos: usize, target_pos: usize) !void {
    const next_pc = patch_pos + 4;
    const rel_i64 = @as(i64, @intCast(target_pos)) - @as(i64, @intCast(next_pc));
    const rel = std.math.cast(i32, rel_i64) orelse return error.RelocationOverflow;
    var buf: [4]u8 = undefined;
    std.mem.writeInt(i32, &buf, rel, .little);
    @memcpy(code[patch_pos .. patch_pos + 4], &buf);
}

fn readBlockArity(dec: *@import("../decoder.zig").Decoder, mod: *const module.Module, is_loop: bool) !struct { params: usize, results: usize } {
    const pos_before = dec.pos;
    const byte = try dec.readByte();
    if (byte == 0x40) return .{ .params = 0, .results = 0 };
    switch (byte) {
        0x7F, 0x7E, 0x7D, 0x7C, 0x7B, 0x70, 0x6F, 0x6E, 0x6D, 0x6C, 0x6B, 0x6A => return .{ .params = 0, .results = 1 },
        0x63, 0x64 => {
            _ = try dec.readVarInt(i64);
            return .{ .params = 0, .results = 1 };
        },
        else => {
            dec.pos = pos_before;
            const s33 = try dec.readVarInt(i64);
            if (s33 < 0 or @as(usize, @intCast(s33)) >= mod.types.len) return error.InvalidModule;
            const ct = mod.types[@intCast(s33)];
            if (ct.def != .func) return error.InvalidModule;
            const ft = ct.def.func;
            if (ft.results.len > 1 or (is_loop and ft.params.len > 1)) return error.Unsupported;
            return .{ .params = ft.params.len, .results = ft.results.len };
        },
    }
}

fn applyNumericOpStackDelta(op: u8, depth: *usize) void {
    switch (op) {
        0x41, 0x42, 0x43, 0x44, 0x3F => depth.* += 1,
        0x1A => {
            if (depth.* > 0) depth.* -= 1;
        },
        0x1B => {
            if (depth.* >= 2) depth.* -= 2 else depth.* = 0;
        },
        0x28...0x35 => {}, // pops 1 addr, pushes 1 val (net 0)
        0x36...0x3E => {
            if (depth.* >= 2) depth.* -= 2 else depth.* = 0;
        },
        0x40 => {}, // pops 1 delta, pushes 1 old size (net 0)
        0x45, 0x50, 0x67...0x69, 0x79...0x7B, 0xA7, 0xA8...0xAB, 0xAC, 0xAD, 0xAE...0xBF, 0xC0...0xC4, 0xFC => {}, // unary (net 0)
        0x46...0x4F, 0x51...0x66, 0x6A...0x78, 0x7C...0x8A, 0x92...0x98, 0xA0...0xA6 => {
            if (depth.* > 0) depth.* -= 1;
        },
        else => {},
    }
}

const CompilationCache = @import("compilation_cache.zig").CompilationCache;
pub const loader = @import("loader.zig");

pub const AotCompiler = struct {
    allocator: std.mem.Allocator,
    cache: ?*CompilationCache = null,
    cache_secret_key: ?[64]u8 = null,
    cache_public_key: ?[32]u8 = null,
    last_cache_hit: bool = false,

    pub fn init(allocator: std.mem.Allocator) AotCompiler {
        return .{ .allocator = allocator };
    }

    pub fn initWithCache(
        allocator: std.mem.Allocator,
        cache: *CompilationCache,
        secret_key: [64]u8,
        public_key: [32]u8,
    ) AotCompiler {
        return .{
            .allocator = allocator,
            .cache = cache,
            .cache_secret_key = secret_key,
            .cache_public_key = public_key,
        };
    }

    pub fn computeModuleKey(mod: *const module.Module) [64]u8 {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, @intCast(mod.codes.len), .little);
        hasher.update(&buf);
        std.mem.writeInt(u32, &buf, @intCast(mod.types.len), .little);
        hasher.update(&buf);
        for (mod.functions) |ft| {
            std.mem.writeInt(u32, &buf, ft, .little);
            hasher.update(&buf);
        }
        for (mod.codes) |c| {
            std.mem.writeInt(u32, &buf, @intCast(c.code.len), .little);
            hasher.update(&buf);
            hasher.update(c.code);
        }
        var digest: [32]u8 = undefined;
        hasher.final(&digest);
        return CompilationCache.computeCacheKey(&digest);
    }

    /// The AOT code generators address a single memory through the
    /// VmContext's one base/size pair and never read a memory index,
    /// so a module with more than one memory must not enter AOT
    /// compilation at all. Callers that asked for AOT receive this
    /// named error and decide themselves whether to fall back to the
    /// JIT or the interpreter, which handle multiple memories.
    pub fn ensureSingleMemory(mod: *const module.Module) !void {
        if (mod.memoryCount() > 1) return error.MultipleMemoriesUnsupported;
    }

    pub fn compileWithCache(self: *AotCompiler, mod: *const module.Module, source_bytes: ?[]const u8) !AotInstance {
        try ensureSingleMemory(mod);
        self.last_cache_hit = false;
        const cache = self.cache orelse return try self.compile(mod);
        const pub_key = self.cache_public_key orelse return try self.compile(mod);

        const key = if (source_bytes) |bytes|
            CompilationCache.computeCacheKey(bytes)
        else
            computeModuleKey(mod);

        if (try cache.fetchFromCacheMmap(key, pub_key)) |cached| {
            defer self.allocator.free(cached);
            var reader = std.Io.Reader.fixed(cached);
            var inst = try AotInstance.deserialize(self.allocator, &reader, pub_key);
            inst.module = mod;
            self.last_cache_hit = true;
            return inst;
        }

        var inst = try self.compile(mod);
        errdefer inst.deinit();

        if (self.cache_secret_key) |sec_key| {
            var writer = std.Io.Writer.Allocating.init(self.allocator);
            defer writer.deinit();
            try inst.serialize(&writer.writer, sec_key);
            try cache.storeInCache(key, writer.written(), sec_key);
        }
        return inst;
    }

    pub fn compile(self: *AotCompiler, mod: *const module.Module) !AotInstance {
        try ensureSingleMemory(mod);
        if (comptime builtin.cpu.arch == .aarch64) {
            // The AAPCS64 backend covers the POSIX AArch64 targets.
            // The Windows ARM64 ABI differs from AAPCS64 and stays
            // refused here, exactly as before this backend existed.
            if (comptime builtin.os.tag == .windows) return error.Unsupported;
            return emit_arm64.compileModule(self.allocator, mod);
        }
        if (comptime builtin.cpu.arch != .x86_64) return error.Unsupported;

        var imported_funcs: u32 = 0;
        for (mod.imports) |imp| {
            if (imp.desc == .func) imported_funcs += 1;
        }

        const CallPatch = struct {
            patch_pos: usize,
            target_func_idx: u32,
        };
        var call_patches = std.ArrayList(CallPatch).empty;
        defer call_patches.deinit(self.allocator);

        const GotPatch = struct {
            patch_pos: usize,
            import_idx: u32,
        };
        var got_patches = std.ArrayList(GotPatch).empty;
        defer got_patches.deinit(self.allocator);

        var machine_code = std.ArrayList(u8).empty;
        defer machine_code.deinit(self.allocator);

        var func_offsets = std.ArrayList(usize).empty;
        defer func_offsets.deinit(self.allocator);

        for (mod.codes, 0..) |func, code_idx| {
            if (code_idx >= mod.functions.len) return error.InvalidModule;
            const fn_type_idx = mod.functions[code_idx];
            if (fn_type_idx >= mod.types.len or mod.types[fn_type_idx].def != .func) return error.InvalidModule;
            const fn_type = mod.types[fn_type_idx].def.func;
            if (fn_type.results.len > 1) return error.Unsupported;
            const has_result = fn_type.results.len > 0;

            var declared_locals: usize = 0;
            for (func.locals) |loc_group| {
                declared_locals = std.math.add(usize, declared_locals, loc_group.count) catch return error.TooManyLocals;
            }
            const total_locals = std.math.add(usize, fn_type.params.len, declared_locals) catch return error.TooManyLocals;
            const local_bytes = std.math.mul(usize, total_locals, 8) catch return error.TooManyLocals;
            const raw_frame = std.math.add(usize, 8, local_bytes) catch return error.TooManyLocals;
            const frame_size = std.mem.alignForward(usize, raw_frame, 16);
            const frame_size_u32 = std.math.cast(u32, frame_size) orelse return error.TooManyLocals;

            try func_offsets.append(self.allocator, machine_code.items.len);

            var dec = @import("../decoder.zig").Decoder.init(func.code);

            // Prologue: push rbp; mov rbp, rsp; sub rsp, frame_size_u32
            try machine_code.appendSlice(self.allocator, &[_]u8{ 0x55, 0x48, 0x89, 0xE5, 0x48, 0x81, 0xEC });
            var frame_buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &frame_buf, frame_size_u32, .little);
            try machine_code.appendSlice(self.allocator, &frame_buf);
            try machine_code.appendSlice(self.allocator, &[_]u8{ 0x4C, 0x89, 0x75, 0xF8 }); // mov [rbp-8], r14

            if (comptime builtin.os.tag == .windows) {
                try machine_code.appendSlice(self.allocator, &[_]u8{ 0x49, 0x89, 0xCE }); // mov r14, rcx (vmctx)
                for (fn_type.params, 0..) |ptype, p_idx| {
                    const dst_disp = try localSlotDisp32(p_idx);
                    const arg_pos = p_idx + 1;
                    if (arg_pos <= 3) {
                        if (ptype == .f32 or ptype == .f64) {
                            try emitStoreXmmToRbp(self.allocator, &machine_code, @intCast(arg_pos), ptype, dst_disp);
                        } else {
                            const gp_reg: u4 = switch (arg_pos) {
                                1 => 2, // rdx
                                2 => 8, // r8
                                3 => 9, // r9
                                else => unreachable,
                            };
                            try emitStoreGpToRbp(self.allocator, &machine_code, gp_reg, dst_disp);
                        }
                    } else {
                        const stack_disp = std.math.cast(i32, 16 + arg_pos * 8) orelse return error.TooManyLocals;
                        try emitLoadLocalRbp(self.allocator, &machine_code, stack_disp);
                        try emitStoreLocalRbp(self.allocator, &machine_code, dst_disp);
                    }
                }
            } else {
                try machine_code.appendSlice(self.allocator, &[_]u8{ 0x49, 0x89, 0xFE }); // mov r14, rdi (vmctx)
                const sysv_gp = [_]u4{ 6, 2, 1, 8, 9 }; // rsi, rdx, rcx, r8, r9
                var gp_idx: usize = 0;
                var fp_idx: usize = 0;
                var stack_arg_idx: usize = 0;
                for (fn_type.params, 0..) |ptype, p_idx| {
                    const dst_disp = try localSlotDisp32(p_idx);
                    if (ptype == .f32 or ptype == .f64) {
                        if (fp_idx < 8) {
                            try emitStoreXmmToRbp(self.allocator, &machine_code, @intCast(fp_idx), ptype, dst_disp);
                            fp_idx += 1;
                        } else {
                            const stack_disp = std.math.cast(i32, 16 + stack_arg_idx * 8) orelse return error.TooManyLocals;
                            stack_arg_idx += 1;
                            try emitLoadLocalRbp(self.allocator, &machine_code, stack_disp);
                            try emitStoreLocalRbp(self.allocator, &machine_code, dst_disp);
                        }
                    } else if (gp_idx < sysv_gp.len) {
                        try emitStoreGpToRbp(self.allocator, &machine_code, sysv_gp[gp_idx], dst_disp);
                        gp_idx += 1;
                    } else {
                        const stack_disp = std.math.cast(i32, 16 + stack_arg_idx * 8) orelse return error.TooManyLocals;
                        stack_arg_idx += 1;
                        try emitLoadLocalRbp(self.allocator, &machine_code, stack_disp);
                        try emitStoreLocalRbp(self.allocator, &machine_code, dst_disp);
                    }
                }
            }

            if (total_locals > fn_type.params.len) {
                try machine_code.appendSlice(self.allocator, &[_]u8{ 0x31, 0xC0 }); // xor eax, eax
                for (fn_type.params.len..total_locals) |l_idx| {
                    try emitStoreLocalRbp(self.allocator, &machine_code, try localSlotDisp32(l_idx));
                }
            }

            var control_stack = std.ArrayList(struct {
                opcode: u8,
                start_mc_pos: usize,
                entry_depth: usize,
                arity: usize,
                end_patches: std.ArrayList(usize),
            }).empty;
            defer {
                for (control_stack.items) |*frame| {
                    frame.end_patches.deinit(self.allocator);
                }
                control_stack.deinit(self.allocator);
            }

            var op_depth: usize = 0;
            try control_stack.append(self.allocator, .{
                .opcode = 0x02,
                .start_mc_pos = machine_code.items.len,
                .entry_depth = 0,
                .arity = fn_type.results.len,
                .end_patches = std.ArrayList(usize).empty,
            });

            while (dec.pos < dec.data.len) {
                const opcode = try dec.readByte();
                switch (opcode) {
                    0x00 => try emit_ops.emitTrapCall(self.allocator, &machine_code),
                    0x01 => {},
                    0x02 => { // block
                        const ar = try readBlockArity(&dec, mod, false);
                        const base_depth = if (op_depth >= ar.params) op_depth - ar.params else 0;
                        try control_stack.append(self.allocator, .{
                            .opcode = 0x02,
                            .start_mc_pos = machine_code.items.len,
                            .entry_depth = base_depth,
                            .arity = ar.results,
                            .end_patches = std.ArrayList(usize).empty,
                        });
                    },
                    0x03 => { // loop
                        const ar = try readBlockArity(&dec, mod, true);
                        const base_depth = if (op_depth >= ar.params) op_depth - ar.params else 0;
                        try control_stack.append(self.allocator, .{
                            .opcode = 0x03,
                            .start_mc_pos = machine_code.items.len,
                            .entry_depth = base_depth,
                            .arity = ar.params,
                            .end_patches = std.ArrayList(usize).empty,
                        });
                    },
                    0x04 => { // if
                        const ar = try readBlockArity(&dec, mod, false);
                        if (op_depth > 0) op_depth -= 1;
                        const base_depth = if (op_depth >= ar.params) op_depth - ar.params else 0;
                        try machine_code.appendSlice(self.allocator, &[_]u8{
                            0x58, 0x48, 0x85, 0xC0, // pop rax; test rax, rax
                            0x0F, 0x84, 0, 0, 0, 0, // jz rel32
                        });
                        const jz_patch = machine_code.items.len - 4;
                        const frame = try control_stack.addOne(self.allocator);
                        frame.* = .{
                            .opcode = 0x04,
                            .start_mc_pos = jz_patch,
                            .entry_depth = base_depth,
                            .arity = ar.results,
                            .end_patches = std.ArrayList(usize).empty,
                        };
                    },
                    0x05 => { // else
                        if (control_stack.items.len == 0) return error.InvalidModule;
                        var top = &control_stack.items[control_stack.items.len - 1];
                        if (top.opcode != 0x04) return error.InvalidModule;
                        try machine_code.appendSlice(self.allocator, &[_]u8{ 0xE9, 0, 0, 0, 0 });
                        const jmp_patch = machine_code.items.len - 4;
                        try patchRel32At(machine_code.items, top.start_mc_pos, machine_code.items.len);
                        top.start_mc_pos = jmp_patch;
                        top.opcode = 0x05;
                        op_depth = top.entry_depth;
                    },
                    0x0B => { // end
                        if (control_stack.items.len == 0) return error.InvalidModule;
                        var popped = control_stack.pop().?;
                        if (popped.opcode == 0x04 or popped.opcode == 0x05) {
                            try patchRel32At(machine_code.items, popped.start_mc_pos, machine_code.items.len);
                        }
                        for (popped.end_patches.items) |patch_pos| {
                            try patchRel32At(machine_code.items, patch_pos, machine_code.items.len);
                        }
                        popped.end_patches.deinit(self.allocator);
                        if (popped.opcode != 0x03) {
                            op_depth = popped.entry_depth + popped.arity;
                        }
                        if (control_stack.items.len == 0) {
                            try emitReturnEpilogue(self.allocator, &machine_code, has_result);
                        }
                    },
                    0x0C => { // br
                        const depth = try dec.readVarUint(u32);
                        if (depth >= control_stack.items.len) return error.InvalidBranchDepth;
                        const target_frame = &control_stack.items[control_stack.items.len - 1 - depth];
                        try emitStackUnwindToDepth(self.allocator, &machine_code, frame_size, target_frame.entry_depth, target_frame.arity);
                        try machine_code.append(self.allocator, 0xE9); // jmp rel32
                        const patch_pos = machine_code.items.len;
                        try machine_code.appendSlice(self.allocator, &[_]u8{ 0, 0, 0, 0 });
                        if (target_frame.opcode == 0x03) {
                            try patchRel32At(machine_code.items, patch_pos, target_frame.start_mc_pos);
                        } else {
                            try target_frame.end_patches.append(self.allocator, patch_pos);
                        }
                    },
                    0x0D => { // br_if
                        const depth = try dec.readVarUint(u32);
                        if (depth >= control_stack.items.len) return error.InvalidBranchDepth;
                        const target_frame = &control_stack.items[control_stack.items.len - 1 - depth];
                        if (op_depth > 0) op_depth -= 1;
                        try machine_code.appendSlice(self.allocator, &[_]u8{
                            0x58, 0x48, 0x85, 0xC0, // pop rax; test rax, rax
                            0x0F, 0x84, 0, 0, 0, 0, // jz skip_taken
                        });
                        const skip_patch = machine_code.items.len - 4;
                        try emitStackUnwindToDepth(self.allocator, &machine_code, frame_size, target_frame.entry_depth, target_frame.arity);
                        try machine_code.append(self.allocator, 0xE9); // jmp target
                        const patch_pos = machine_code.items.len;
                        try machine_code.appendSlice(self.allocator, &[_]u8{ 0, 0, 0, 0 });
                        if (target_frame.opcode == 0x03) {
                            try patchRel32At(machine_code.items, patch_pos, target_frame.start_mc_pos);
                        } else {
                            try target_frame.end_patches.append(self.allocator, patch_pos);
                        }
                        try patchRel32At(machine_code.items, skip_patch, machine_code.items.len);
                    },
                    0x0F => { // return
                        try emitReturnEpilogue(self.allocator, &machine_code, has_result);
                    },
                    0x10 => { // call
                        const func_idx = try dec.readVarUint(u32);
                        if (func_idx < imported_funcs) {
                            var idx: u32 = 0;
                            var type_idx: u32 = 0;
                            var found = false;
                            for (mod.imports) |imp| {
                                if (imp.desc == .func) {
                                    if (idx == func_idx) {
                                        type_idx = imp.desc.func;
                                        found = true;
                                        break;
                                    }
                                    idx += 1;
                                }
                            }
                            if (!found or type_idx >= mod.types.len or mod.types[type_idx].def != .func) {
                                return error.InvalidModule;
                            }
                            const callee_type = mod.types[type_idx].def.func;
                            if (callee_type.results.len > 1) return error.Unsupported;
                            const save_disp = try emit_ops.emitPrepareCallArgs(self.allocator, &machine_code, callee_type.params, false);
                            op_depth = if (op_depth >= callee_type.params.len) op_depth - callee_type.params.len else 0;

                            try machine_code.appendSlice(self.allocator, &[_]u8{ 0xFF, 0x15 });
                            try got_patches.append(self.allocator, .{
                                .patch_pos = machine_code.items.len,
                                .import_idx = func_idx,
                            });
                            try machine_code.appendSlice(self.allocator, &[_]u8{ 0, 0, 0, 0 });

                            try emit_ops.emitRestoreRspAfterCall(self.allocator, &machine_code, save_disp);
                            if (callee_type.results.len > 0) {
                                const rt = callee_type.results[0];
                                if (rt == .f32 or rt == .f64) {
                                    try machine_code.appendSlice(self.allocator, &[_]u8{ 0x66, 0x48, 0x0F, 0x7E, 0xC0 });
                                }
                                try machine_code.append(self.allocator, 0x50);
                                op_depth += 1;
                            }
                        } else {
                            const local_idx = func_idx - imported_funcs;
                            if (local_idx >= mod.functions.len) return error.InvalidFunctionIndex;
                            const type_idx = mod.functions[local_idx];
                            if (type_idx >= mod.types.len or mod.types[type_idx].def != .func) return error.InvalidModule;
                            const callee_type = mod.types[type_idx].def.func;
                            if (callee_type.results.len > 1) return error.Unsupported;

                            const save_disp = try emit_ops.emitPrepareCallArgs(self.allocator, &machine_code, callee_type.params, true);
                            op_depth = if (op_depth >= callee_type.params.len) op_depth - callee_type.params.len else 0;

                            try machine_code.append(self.allocator, 0xE8);
                            try call_patches.append(self.allocator, .{
                                .patch_pos = machine_code.items.len,
                                .target_func_idx = func_idx,
                            });
                            try machine_code.appendSlice(self.allocator, &[_]u8{ 0, 0, 0, 0 });

                            try emit_ops.emitRestoreRspAfterCall(self.allocator, &machine_code, save_disp);
                            if (callee_type.results.len > 0) {
                                const rt = callee_type.results[0];
                                if (rt == .f32 or rt == .f64) {
                                    try machine_code.appendSlice(self.allocator, &[_]u8{ 0x66, 0x48, 0x0F, 0x7E, 0xC0 });
                                }
                                try machine_code.append(self.allocator, 0x50);
                                op_depth += 1;
                            }
                        }
                    },
                    0x20 => {
                        const idx = try dec.readVarUint(u32);
                        if (idx >= total_locals) return error.InvalidLocalIndex;
                        try emitLoadLocalRbp(self.allocator, &machine_code, try localSlotDisp32(idx));
                        try machine_code.append(self.allocator, 0x50);
                        op_depth += 1;
                    },
                    0x21 => {
                        const idx = try dec.readVarUint(u32);
                        if (idx >= total_locals) return error.InvalidLocalIndex;
                        try machine_code.append(self.allocator, 0x58);
                        try emitStoreLocalRbp(self.allocator, &machine_code, try localSlotDisp32(idx));
                        if (op_depth > 0) op_depth -= 1;
                    },
                    0x22 => {
                        const idx = try dec.readVarUint(u32);
                        if (idx >= total_locals) return error.InvalidLocalIndex;
                        try machine_code.appendSlice(self.allocator, &[_]u8{ 0x48, 0x8B, 0x04, 0x24 });
                        try emitStoreLocalRbp(self.allocator, &machine_code, try localSlotDisp32(idx));
                    },
                    0xFE => { // threads prefix: only thread.tls_base
                        const sub = try dec.readVarUint(u32);
                        if (sub != 0x51 or mod.memories.len == 0) return error.UnsupportedOpcode;
                        try emit_tls.emitTlsBase(self.allocator, &machine_code);
                        op_depth += 1;
                    },
                    else => {
                        const ok = try emit_ops.emitNumericOrMemoryOp(self.allocator, &machine_code, &dec, opcode);
                        if (!ok) return error.UnexpectedEof;
                        applyNumericOpStackDelta(opcode, &op_depth);
                    },
                }
            }

            if (control_stack.items.len != 0) {
                return error.InvalidModule;
            }
        }

        const code_len = machine_code.items.len;
        const got_size = imported_funcs * @sizeOf(usize);
        const got_offset = std.mem.alignForward(usize, code_len, 16);
        const padding = got_offset - code_len;

        for (got_patches.items) |patch| {
            const got_slot = got_offset + patch.import_idx * @sizeOf(usize);
            try patchRel32At(machine_code.items, patch.patch_pos, got_slot);
        }

        for (call_patches.items) |patch| {
            if (patch.target_func_idx < imported_funcs) return error.InvalidFunctionIndex;
            const local_target = patch.target_func_idx - imported_funcs;
            if (local_target >= func_offsets.items.len) return error.InvalidFunctionIndex;
            try patchRel32At(machine_code.items, patch.patch_pos, func_offsets.items[local_target]);
        }

        const total_size = @max(@as(usize, 1), got_offset + got_size);
        var exec_mem = try ExecutableMemory.init(self.allocator, total_size);
        errdefer exec_mem.deinit();
        if (code_len > 0) {
            @memcpy(exec_mem.ptr[0..code_len], machine_code.items);
        } else {
            exec_mem.ptr[0] = 0xC3;
        }
        if (padding > 0) {
            @memset(exec_mem.ptr[code_len..got_offset], 0x90);
        }
        if (got_size > 0) {
            @memset(exec_mem.ptr[got_offset..total_size], 0);
        }
        try exec_mem.makeExecutable();

        return AotInstance{
            .memory = exec_mem,
            .function_offsets = try func_offsets.toOwnedSlice(self.allocator),
            .allocator = self.allocator,
            .got_offset = got_offset,
            .imported_funcs = imported_funcs,
            .default_vmctx = .{
                .memory_base = null,
                .memory_size = 0,
                .globals = null,
                .epoch_ptr = null,
                .epoch_deadline = 0,
                .stack_depth = 0,
                .imported_funcs = null,
                .trap_oob_ptr = aot.trapOobHandler,
                .trap_epoch_ptr = aot.trapEpochHandler,
                .trap_stack_ptr = aot.trapStackHandler,
                .memory_grow_ptr = aot.aotMemoryGrowRuntimeHelper,
                .tls_base_ptr = aot.aotTlsBaseRuntimeHelper,
                .memory_max_pages = 65536,
            },
            .module = mod,
        };
    }
};
