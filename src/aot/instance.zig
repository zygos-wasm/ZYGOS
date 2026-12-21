const std = @import("std");
const builtin = @import("builtin");
const types = @import("../types.zig");
const module = @import("../module.zig");
const vm = @import("../vm.zig");
const aot = @import("../aot.zig");
const ExecutableMemory = @import("memory.zig").ExecutableMemory;

const MAX_AOT_CACHE_BYTES: usize = 64 * 1024 * 1024;

pub const NativeCallArgs = extern struct {
    func_ptr: *const anyopaque,
    gp: [8]u64 = @splat(0),
    fp: [8]u64 = @splat(0),
    stack_ptr: ?[*]const u64 = null,
    stack_count: usize = 0,
    out_rax: u64 = 0,
    out_xmm0: u64 = 0,

    comptime {
        if (@offsetOf(NativeCallArgs, "func_ptr") != 0) @compileError("func_ptr offset");
        if (@offsetOf(NativeCallArgs, "gp") != 8) @compileError("gp offset");
        if (@offsetOf(NativeCallArgs, "fp") != 72) @compileError("fp offset");
        if (@offsetOf(NativeCallArgs, "stack_ptr") != 136) @compileError("stack_ptr offset");
        if (@offsetOf(NativeCallArgs, "stack_count") != 144) @compileError("stack_count offset");
        if (@offsetOf(NativeCallArgs, "out_rax") != 152) @compileError("out_rax offset");
        if (@offsetOf(NativeCallArgs, "out_xmm0") != 160) @compileError("out_xmm0 offset");
    }
};

extern fn zygosAotInvokeNativeAbi(call_args: *NativeCallArgs) callconv(.c) void;

pub fn invokeNativeAbi(call_args: *NativeCallArgs) void {
    if (comptime builtin.cpu.arch == .x86_64) {
        zygosAotInvokeNativeAbi(call_args);
    } else if (comptime builtin.cpu.arch == .aarch64 and builtin.os.tag != .windows) {
        // The AAPCS64 trampoline in src/vm/traps_aarch64.S. The
        // Windows ARM64 ABI differs from AAPCS64 and stays without
        // a trampoline, exactly as the AOT compiler refuses it.
        zygosAotInvokeNativeAbi(call_args);
    }
}

const ImportFrame = extern struct {
    gp: [6]u64,
    fp: [8]u64,
    stack_args_ptr: ?[*]const u64,
};

const ImportTrampolineCtx = struct {
    store: *vm.Store,
    func_addr: u32,
    allocator: std.mem.Allocator,
};

fn rawToTypedParam(bits: u64, ptype: types.ValType) types.Value {
    return switch (ptype) {
        .i32 => .{ .i32 = @bitCast(@as(u32, @truncate(bits))) },
        .i64 => .{ .i64 = @bitCast(bits) },
        .f32 => .{ .f32 = @bitCast(@as(u32, @truncate(bits))) },
        .f64 => .{ .f64 = @bitCast(bits) },
        .funcref => .{ .funcref = if (bits == 0) null else @intCast(bits) },
        .externref => .{ .externref = if (bits == 0) null else @intCast(bits) },
        .i31ref => .{ .i31ref = @truncate(bits) },
        else => .{ .i64 = @bitCast(bits) },
    };
}

fn typedResultToRaw(val: types.Value) u64 {
    return switch (val) {
        .i32 => |v| @as(u64, @as(u32, @bitCast(v))),
        .i64 => |v| @bitCast(v),
        .f32 => |v| @as(u64, @as(u32, @bitCast(v))),
        .f64 => |v| @bitCast(v),
        .funcref => |v| if (v) |x| @intCast(x) else 0,
        .externref => |v| if (v) |x| @intCast(x) else 0,
        .i31ref => |v| @intCast(v),
        else => 0,
    };
}

fn valueToRawBits(val: types.Value) u64 {
    return typedResultToRaw(val);
}

fn aotImportBridgeCallback(ctx: *const ImportTrampolineCtx, frame: *const ImportFrame) callconv(.c) i64 {
    if (ctx.func_addr >= ctx.store.funcs.items.len) {
        aot.trapOobHandler(null);
        return 0;
    }
    const f_inst = ctx.store.funcs.items[ctx.func_addr];
    const params = switch (f_inst) {
        .wasm => |w| w.type.params,
        .host => |h| h.type.params,
    };

    const arg_buf = ctx.allocator.alloc(types.Value, params.len) catch |err| {
        vm.traps_mod.pending_trap_error = err;
        aot.trapOobHandler(null);
        return 0;
    };
    defer ctx.allocator.free(arg_buf);

    if (comptime builtin.os.tag == .windows) {
        for (params, 0..) |pt, i| {
            const is_fp = (pt == .f32 or pt == .f64);
            const raw: u64 = if (i < 4)
                (if (is_fp) frame.fp[i] else frame.gp[i])
            else if (frame.stack_args_ptr) |sp|
                sp[i - 4]
            else
                0;
            arg_buf[i] = rawToTypedParam(raw, pt);
        }
    } else {
        var gp_i: usize = 0;
        var fp_i: usize = 0;
        var st_i: usize = 0;
        for (params, 0..) |pt, i| {
            const is_fp = (pt == .f32 or pt == .f64);
            const raw: u64 = if (is_fp) blk: {
                if (fp_i < 8) {
                    const v = frame.fp[fp_i];
                    fp_i += 1;
                    break :blk v;
                }
                const v = if (frame.stack_args_ptr) |sp| sp[st_i] else 0;
                st_i += 1;
                break :blk v;
            } else blk: {
                if (gp_i < 6) {
                    const v = frame.gp[gp_i];
                    gp_i += 1;
                    break :blk v;
                }
                const v = if (frame.stack_args_ptr) |sp| sp[st_i] else 0;
                st_i += 1;
                break :blk v;
            };
            arg_buf[i] = rawToTypedParam(raw, pt);
        }
    }

    const results = vm.invokeFunction(ctx.allocator, ctx.store, ctx.func_addr, arg_buf) catch |err| {
        vm.traps_mod.pending_trap_error = err;
        aot.trapOobHandler(null);
        return 0;
    };
    defer ctx.allocator.free(results);
    return if (results.len > 0) @bitCast(typedResultToRaw(results[0])) else 0;
}

fn appendStubWord(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), word: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, word, .little);
    try buf.appendSlice(allocator, &bytes);
}

fn appendStubMovImm64(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), reg: u5, value: u64) !void {
    try appendStubWord(allocator, buf, 0xD280_0000 | (@as(u32, @truncate(value & 0xFFFF)) << 5) | @as(u32, reg)); // MOVZ
    inline for (1..4) |i| {
        const chunk: u16 = @truncate((value >> (16 * i)) & 0xFFFF);
        if (chunk != 0) {
            try appendStubWord(allocator, buf, 0xF280_0000 | (@as(u32, i) << 21) | (@as(u32, chunk) << 5) | @as(u32, reg)); // MOVK, LSL 16*i
        }
    }
}

// The AAPCS64 counterpart of the x86_64 import stub below: save the
// argument registers into an ImportFrame on the stack, call the
// bridge callback with (ctx, frame), and present its raw result
// bits in both X0 and D0, so the compiled caller reads whichever
// register its result type uses. The caller's stack arguments begin
// at the entry SP, recorded in the frame before SP moves. All words
// were verified by Capstone disassembly before use.
fn appendImportTrampolineStubAarch64(
    allocator: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    ctx_ptr: *const ImportTrampolineCtx,
) !usize {
    const start_offset = buf.items.len;
    const cb_addr: u64 = @intFromPtr(&aotImportBridgeCallback);
    const ctx_addr: u64 = @intFromPtr(ctx_ptr);
    // STP X29, X30, [SP, #-16]!
    try appendStubWord(allocator, buf, 0xA980_0000 | (0x7E << 15) | (30 << 10) | (31 << 5) | 29);
    // SUB SP, SP, #128 (the 120-byte ImportFrame plus tail padding)
    try appendStubWord(allocator, buf, 0xD100_0000 | (128 << 10) | (31 << 5) | 31);
    // GP argument registers into the frame: pairs at 0, 16, 32
    // (the pair offset field is the byte offset divided by 8).
    for ([_]u5{ 0, 2, 4 }) |r| {
        try appendStubWord(allocator, buf, 0xA900_0000 | (@as(u32, r) << 15) | (@as(u32, r + 1) << 10) | (31 << 5) | @as(u32, r));
    }
    // FP argument registers into the frame: pairs at 48, 64, 80, 96.
    for ([_]u5{ 0, 2, 4, 6 }) |r| {
        const off: u32 = 48 + @as(u32, r) * 8;
        try appendStubWord(allocator, buf, 0x6D00_0000 | ((off / 8) << 15) | (@as(u32, r + 1) << 10) | (31 << 5) | @as(u32, r));
    }
    // ADD X16, SP, #144 (the entry SP); STR X16, [SP, #112]
    try appendStubWord(allocator, buf, 0x9100_0000 | (144 << 10) | (31 << 5) | 16);
    try appendStubWord(allocator, buf, 0xF900_0000 | (14 << 10) | (31 << 5) | 16);
    // MOV X0, ctx; MOV X1, SP (the frame); MOV X16, callback; BLR X16
    try appendStubMovImm64(allocator, buf, 0, ctx_addr);
    try appendStubWord(allocator, buf, 0x9100_0000 | (31 << 5) | 1);
    try appendStubMovImm64(allocator, buf, 16, cb_addr);
    try appendStubWord(allocator, buf, 0xD63F_0000 | (16 << 5));
    // FMOV D0, X0 (the result bits in the float register as well)
    try appendStubWord(allocator, buf, 0x9E67_0000);
    // ADD SP, SP, #128; LDP X29, X30, [SP], #16; RET
    try appendStubWord(allocator, buf, 0x9100_0000 | (128 << 10) | (31 << 5) | 31);
    try appendStubWord(allocator, buf, 0xA8C0_0000 | (2 << 15) | (30 << 10) | (31 << 5) | 29);
    try appendStubWord(allocator, buf, 0xD65F_03C0);
    return start_offset;
}

fn appendImportTrampolineStub(
    allocator: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    ctx_ptr: *const ImportTrampolineCtx,
) !usize {
    if (comptime builtin.cpu.arch == .aarch64) {
        return appendImportTrampolineStubAarch64(allocator, buf, ctx_ptr);
    }
    const start_offset = buf.items.len;
    const cb_addr: u64 = @intFromPtr(&aotImportBridgeCallback);
    const ctx_addr: u64 = @intFromPtr(ctx_ptr);
    if (comptime builtin.os.tag == .windows) {
        // ImportFrame size = 48 (gp) + 64 (fp) + 8 (stack_args_ptr) = 120B.
        // Entry rsp = 16k + 8; caller stack args at [rsp + 40]. Sub 168 -> 16B aligned; ImportFrame at [rsp + 32..152].
        try buf.appendSlice(allocator, &[_]u8{
            0x48, 0x81, 0xEC, 0xA8, 0x00, 0x00, 0x00, // sub rsp, 168
            0x48, 0x89, 0x4C, 0x24, 0x20, // mov [rsp+32], rcx
            0x48, 0x89, 0x54, 0x24, 0x28, // mov [rsp+40], rdx
            0x4C, 0x89, 0x44, 0x24, 0x30, // mov [rsp+48], r8
            0x4C, 0x89, 0x4C, 0x24, 0x38, // mov [rsp+56], r9
            0xF2, 0x0F, 0x11, 0x44, 0x24, 0x50, // movsd [rsp+80], xmm0
            0xF2, 0x0F, 0x11, 0x4C, 0x24, 0x58, // movsd [rsp+88], xmm1
            0xF2, 0x0F, 0x11, 0x54, 0x24, 0x60, // movsd [rsp+96], xmm2
            0xF2, 0x0F, 0x11, 0x5C, 0x24, 0x68, // movsd [rsp+104], xmm3
            0x48, 0x8D, 0x84, 0x24, 0xD0, 0x00, 0x00, 0x00, // lea rax, [rsp + 168 + 40] (caller stack args)
            0x48, 0x89, 0x84, 0x24, 0x90, 0x00, 0x00, 0x00, // mov [rsp+144], rax
            0x48, 0xB9, // mov rcx, imm64 (ctx_ptr)
        });
        try buf.appendSlice(allocator, std.mem.asBytes(&ctx_addr));
        try buf.appendSlice(allocator, &[_]u8{
            0x48, 0x8D, 0x54, 0x24, 0x20, // lea rdx, [rsp+32]
            0x48, 0xB8, // mov rax, imm64 (callback)
        });
        try buf.appendSlice(allocator, std.mem.asBytes(&cb_addr));
        try buf.appendSlice(allocator, &[_]u8{
            0xFF, 0xD0, // call rax
            0x66, 0x48, 0x0F, 0x6E, 0xC0, // movq xmm0, rax
            0x48, 0x81, 0xC4, 0xA8, 0x00, 0x00, 0x00, // add rsp, 168
            0xC3, // ret
        });
    } else {
        // Entry rsp = 16k + 8; caller stack args at [rsp + 8]. Sub 136 -> 16B aligned; ImportFrame at [rsp + 0..120].
        try buf.appendSlice(allocator, &[_]u8{
            0x48, 0x81, 0xEC, 0x88, 0x00, 0x00, 0x00, // sub rsp, 136
            0x48, 0x89, 0x3C, 0x24, // mov [rsp+0], rdi
            0x48, 0x89, 0x74, 0x24, 0x08, // mov [rsp+8], rsi
            0x48, 0x89, 0x54, 0x24, 0x10, // mov [rsp+16], rdx
            0x48, 0x89, 0x4C, 0x24, 0x18, // mov [rsp+24], rcx
            0x4C, 0x89, 0x44, 0x24, 0x20, // mov [rsp+32], r8
            0x4C, 0x89, 0x4C, 0x24, 0x28, // mov [rsp+40], r9
            0xF2, 0x0F, 0x11, 0x44, 0x24, 0x30, // movsd [rsp+48], xmm0
            0xF2, 0x0F, 0x11, 0x4C, 0x24, 0x38, // movsd [rsp+56], xmm1
            0xF2, 0x0F, 0x11, 0x54, 0x24, 0x40, // movsd [rsp+64], xmm2
            0xF2, 0x0F, 0x11, 0x5C, 0x24, 0x48, // movsd [rsp+72], xmm3
            0xF2, 0x0F, 0x11, 0x64, 0x24, 0x50, // movsd [rsp+80], xmm4
            0xF2, 0x0F, 0x11, 0x6C, 0x24, 0x58, // movsd [rsp+88], xmm5
            0xF2, 0x0F, 0x11, 0x74, 0x24, 0x60, // movsd [rsp+96], xmm6
            0xF2, 0x0F, 0x11, 0x7C, 0x24, 0x68, // movsd [rsp+104], xmm7
            0x48, 0x8D, 0x84, 0x24, 0x90, 0x00, 0x00, 0x00, // lea rax, [rsp + 136 + 8]
            0x48, 0x89, 0x44, 0x24, 0x70, // mov [rsp+112], rax
            0x48, 0xBF, // mov rdi, imm64 (ctx_ptr)
        });
        try buf.appendSlice(allocator, std.mem.asBytes(&ctx_addr));
        try buf.appendSlice(allocator, &[_]u8{
            0x48, 0x89, 0xE6, // mov rsi, rsp
            0x48, 0xB8, // mov rax, imm64 (callback)
        });
        try buf.appendSlice(allocator, std.mem.asBytes(&cb_addr));
        try buf.appendSlice(allocator, &[_]u8{
            0xFF, 0xD0, // call rax
            0x66, 0x48, 0x0F, 0x6E, 0xC0, // movq xmm0, rax
            0x48, 0x81, 0xC4, 0x88, 0x00, 0x00, 0x00, // add rsp, 136
            0xC3, // ret
        });
    }
    return start_offset;
}

pub const AotInstance = struct {
    memory: ExecutableMemory,
    trampoline_mem: ?ExecutableMemory = null,
    import_trampoline_ctxs: []ImportTrampolineCtx = &.{},
    function_offsets: []usize,
    allocator: std.mem.Allocator,
    got_offset: usize = 0,
    imported_funcs: usize = 0,
    default_vmctx: aot.VmContext,
    module: ?*const module.Module = null,

    pub fn getGot(self: *AotInstance) []usize {
        if (self.imported_funcs == 0) return &[_]usize{};
        const got_ptr = @as([*]usize, @ptrCast(@alignCast(self.memory.ptr + self.got_offset)));
        return got_ptr[0..self.imported_funcs];
    }

    pub fn resolveGOT(self: *AotInstance, store: *vm.Store, linker: *const vm.Linker, mod: *const module.Module) !void {
        if (comptime builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) return error.Unsupported;
        if (comptime builtin.cpu.arch == .aarch64 and builtin.os.tag == .windows) return error.Unsupported;

        try self.memory.makeWritable();
        defer self.memory.makeExecutable() catch {};

        var new_ctxs: std.ArrayList(ImportTrampolineCtx) = .empty;
        errdefer new_ctxs.deinit(self.allocator);
        var resolved_addrs: std.ArrayList(?usize) = .empty;
        defer resolved_addrs.deinit(self.allocator);
        var need_bridge_idx: std.ArrayList(usize) = .empty;
        defer need_bridge_idx.deinit(self.allocator);

        const got = self.getGot();
        for (mod.imports) |imp| {
            if (imp.desc != .func) continue;
            if (resolved_addrs.items.len >= got.len) return error.InvalidModule;

            const ext_val = linker.resolve(imp.module, imp.name) orelse return error.LinkError;
            if (ext_val != .func or ext_val.func >= store.funcs.items.len) return error.LinkError;
            const func_addr = ext_val.func;
            const func_inst = store.funcs.items[func_addr];

            switch (func_inst) {
                .host => |h| {
                    if (h.c_func) |cf| {
                        try resolved_addrs.append(self.allocator, @intFromPtr(cf));
                    } else {
                        try need_bridge_idx.append(self.allocator, resolved_addrs.items.len);
                        try new_ctxs.append(self.allocator, .{
                            .store = store,
                            .func_addr = func_addr,
                            .allocator = self.allocator,
                        });
                        try resolved_addrs.append(self.allocator, null);
                    }
                },
                .wasm => {
                    try need_bridge_idx.append(self.allocator, resolved_addrs.items.len);
                    try new_ctxs.append(self.allocator, .{
                        .store = store,
                        .func_addr = func_addr,
                        .allocator = self.allocator,
                    });
                    try resolved_addrs.append(self.allocator, null);
                },
            }
        }

        const owned_ctxs = try new_ctxs.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(owned_ctxs);

        var new_trampoline_mem: ?ExecutableMemory = null;
        errdefer if (new_trampoline_mem) |*tm| tm.deinit();

        if (owned_ctxs.len > 0) {
            var stub_code: std.ArrayList(u8) = .empty;
            defer stub_code.deinit(self.allocator);
            var stub_offsets = try self.allocator.alloc(usize, owned_ctxs.len);
            defer self.allocator.free(stub_offsets);

            for (0..owned_ctxs.len) |ci| {
                stub_offsets[ci] = try appendImportTrampolineStub(self.allocator, &stub_code, &owned_ctxs[ci]);
            }

            var tm = try ExecutableMemory.init(self.allocator, stub_code.items.len);
            errdefer tm.deinit();
            @memcpy(tm.ptr[0..stub_code.items.len], stub_code.items);
            try tm.makeExecutable();
            new_trampoline_mem = tm;

            for (need_bridge_idx.items, 0..) |slot_idx, ci| {
                resolved_addrs.items[slot_idx] = @intFromPtr(tm.ptr + stub_offsets[ci]);
            }
        }

        if (self.trampoline_mem) |*old_tm| {
            old_tm.deinit();
            self.trampoline_mem = null;
        }
        if (self.import_trampoline_ctxs.len > 0) {
            self.allocator.free(self.import_trampoline_ctxs);
        }
        self.import_trampoline_ctxs = owned_ctxs;
        self.trampoline_mem = new_trampoline_mem;

        for (resolved_addrs.items, 0..) |maybe_addr, i| {
            got[i] = maybe_addr orelse return error.LinkError;
        }
    }

    pub fn invoke(self: *AotInstance, func_idx: u32, args: []const i64) !i64 {
        return try self.invokeWithContext(null, func_idx, args);
    }

    pub fn invokeWithContext(self: *AotInstance, opt_vmctx: ?*const aot.VmContext, func_idx: u32, args: []const i64) !i64 {
        vm.traps_mod.enforceMonotonicRoundingMode();
        const vmctx_ptr = opt_vmctx orelse &self.default_vmctx;

        const func_ptr: *const anyopaque = blk: {
            if (func_idx < self.imported_funcs) {
                const got = self.getGot();
                const addr = got[func_idx];
                if (addr == 0) return error.UnresolvedImport;
                break :blk @ptrFromInt(addr);
            }
            const local_idx = func_idx - self.imported_funcs;
            if (local_idx >= self.function_offsets.len) return error.InvalidFunctionIndex;
            break :blk @ptrCast(self.memory.ptr + self.function_offsets[local_idx]);
        };

        const prev_jmp_buf = vm.traps_mod.active_jmp_buf;
        const prev_armed = aot.is_trap_jmp_armed;
        const prev_pending_err = vm.traps_mod.pending_trap_error;
        vm.traps_mod.pending_trap_error = null;
        defer {
            vm.traps_mod.active_jmp_buf = prev_jmp_buf;
            aot.is_trap_jmp_armed = prev_armed;
            vm.traps_mod.pending_trap_error = prev_pending_err;
        }
        aot.is_trap_jmp_armed = true;
        const trap_code = vm.traps_mod.zygosSetJmp(&vm.traps_mod.active_jmp_buf);
        if (trap_code != 0) {
            if (vm.traps_mod.pending_trap_error) |pe| return pe;
            return switch (trap_code) {
                3 => error.EpochDeadlineExceeded,
                4 => error.CallStackExhausted,
                else => error.MemoryOutOfBounds,
            };
        }

        // Targets with a native-ABI trampoline enter through it; the rest keep the delivery below.
        if (comptime builtin.cpu.arch == .x86_64 or
            (builtin.cpu.arch == .aarch64 and builtin.os.tag != .windows))
        {
            return self.invokeViaNativeAbi(vmctx_ptr, func_ptr, func_idx, args);
        }

        const FuncType = *const fn (*const aot.VmContext, i64, i64, i64, i64, i64) callconv(.c) i64;
        const func = @as(FuncType, @ptrCast(@alignCast(func_ptr)));

        const arg0 = if (args.len > 0) args[0] else 0;
        const arg1 = if (args.len > 1) args[1] else 0;
        const arg2 = if (args.len > 2) args[2] else 0;
        const arg3 = if (args.len > 3) args[3] else 0;
        const arg4 = if (args.len > 4) args[4] else 0;

        return func(vmctx_ptr, arg0, arg1, arg2, arg3, arg4);
    }

    /// Resolves the wasm signature of a function index from the module
    /// this instance was compiled from; a deserialized instance has none.
    fn resolveFuncType(self: *const AotInstance, func_idx: u32) ?types.FuncType {
        const mod = self.module orelse return null;
        if (func_idx < self.imported_funcs) {
            var idx: u32 = 0;
            for (mod.imports) |imp| {
                if (imp.desc != .func) continue;
                if (idx == func_idx) return funcTypeAt(mod, imp.desc.func);
                idx += 1;
            }
            return null;
        }
        const local_idx = func_idx - self.imported_funcs;
        if (local_idx >= mod.functions.len) return null;
        return funcTypeAt(mod, mod.functions[local_idx]);
    }

    fn funcTypeAt(mod: *const module.Module, tidx: u32) ?types.FuncType {
        if (tidx >= mod.types.len or mod.types[tidx].def != .func) return null;
        return mod.types[tidx].def.func;
    }

    /// Enters a compiled function through the native-ABI trampoline, placing
    /// each raw word where the compiled prologue reads it: float words in the
    /// floating-point sequence, integer words in the general-purpose one
    /// (context pointer first), overflow on the stack in parameter order --
    /// the placement invokeGeneric builds. Classification follows the resolved
    /// signature by the prologues' rule (float exactly when f32 or f64);
    /// without one, every word travels as an integer word, the historical
    /// delivery. Results read back from the class's own result register.
    fn invokeViaNativeAbi(self: *AotInstance, vmctx_ptr: *const aot.VmContext, func_ptr: *const anyopaque, func_idx: u32, args: []const i64) !i64 {
        const sig = self.resolveFuncType(func_idx);
        if (sig) |s| {
            if (args.len != s.params.len) return error.InvalidArgumentCount;
            if (s.results.len > 1) return error.Unsupported;
        }
        var stack_buf: std.ArrayList(u64) = .empty;
        defer stack_buf.deinit(self.allocator);
        var call_args = NativeCallArgs{ .func_ptr = func_ptr };
        call_args.gp[0] = @intFromPtr(vmctx_ptr);
        if (comptime builtin.os.tag == .windows) {
            for (args, 0..) |arg, i| {
                const pos = 1 + i;
                const is_fp = if (sig) |s| (s.params[i] == .f32 or s.params[i] == .f64) else false;
                if (pos >= 4) try stack_buf.append(self.allocator, @bitCast(arg)) else if (is_fp) call_args.fp[pos] = @bitCast(arg) else call_args.gp[pos] = @bitCast(arg);
            }
        } else {
            const gp_cap: usize = if (comptime builtin.cpu.arch == .aarch64) 8 else 6;
            var gp_idx: usize = 1;
            var fp_idx: usize = 0;
            for (args, 0..) |arg, i| {
                const raw: u64 = @bitCast(arg);
                const is_fp = if (sig) |s| (s.params[i] == .f32 or s.params[i] == .f64) else false;
                if (is_fp) {
                    if (fp_idx < 8) {
                        call_args.fp[fp_idx] = raw;
                        fp_idx += 1;
                    } else try stack_buf.append(self.allocator, raw);
                } else if (gp_idx < gp_cap) {
                    call_args.gp[gp_idx] = raw;
                    gp_idx += 1;
                } else try stack_buf.append(self.allocator, raw);
            }
        }
        call_args.stack_ptr = if (stack_buf.items.len > 0) stack_buf.items.ptr else null;
        call_args.stack_count = stack_buf.items.len;
        invokeNativeAbi(&call_args);
        if (sig) |s| {
            if (s.results.len == 1) return @bitCast(switch (s.results[0]) {
                .f32 => @as(u64, @as(u32, @truncate(call_args.out_xmm0))),
                .f64 => call_args.out_xmm0,
                else => call_args.out_rax,
            });
        }
        return @bitCast(call_args.out_rax);
    }

    pub fn invokeGeneric(self: *AotInstance, func_idx: u32, args: []const types.Value) !types.Value {
        if (comptime builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) return error.Unsupported;
        if (comptime builtin.cpu.arch == .aarch64 and builtin.os.tag == .windows) return error.Unsupported;
        vm.traps_mod.enforceMonotonicRoundingMode();
        const func_ptr: *const anyopaque = blk: {
            if (func_idx < self.imported_funcs) {
                const got = self.getGot();
                const addr = got[func_idx];
                if (addr == 0) return error.UnresolvedImport;
                break :blk @ptrFromInt(addr);
            }
            const local_idx = func_idx - self.imported_funcs;
            if (local_idx >= self.function_offsets.len) return error.InvalidFunctionIndex;
            break :blk @ptrCast(self.memory.ptr + self.function_offsets[local_idx]);
        };

        var opt_sig: ?types.FuncType = null;
        if (self.module) |mod| {
            if (func_idx >= self.imported_funcs) {
                const local_idx = func_idx - self.imported_funcs;
                if (local_idx < mod.functions.len) {
                    const tidx = mod.functions[local_idx];
                    if (tidx < mod.types.len and mod.types[tidx].def == .func) {
                        opt_sig = mod.types[tidx].def.func;
                    }
                }
            }
        }
        if (opt_sig) |sig| {
            if (args.len != sig.params.len) return error.InvalidArgumentCount;
            if (sig.results.len > 1) return error.Unsupported;
        }

        const prev_jmp_buf = vm.traps_mod.active_jmp_buf;
        const prev_armed = aot.is_trap_jmp_armed;
        const prev_pending_err = vm.traps_mod.pending_trap_error;
        vm.traps_mod.pending_trap_error = null;
        defer {
            vm.traps_mod.active_jmp_buf = prev_jmp_buf;
            aot.is_trap_jmp_armed = prev_armed;
            vm.traps_mod.pending_trap_error = prev_pending_err;
        }
        aot.is_trap_jmp_armed = true;
        const trap_code = vm.traps_mod.zygosSetJmp(&vm.traps_mod.active_jmp_buf);
        if (trap_code != 0) {
            if (vm.traps_mod.pending_trap_error) |pe| return pe;
            return switch (trap_code) {
                3 => error.EpochDeadlineExceeded,
                4 => error.CallStackExhausted,
                else => error.MemoryOutOfBounds,
            };
        }

        var stack_buf: std.ArrayList(u64) = .empty;
        defer stack_buf.deinit(self.allocator);

        var call_args = NativeCallArgs{
            .func_ptr = func_ptr,
        };
        call_args.gp[0] = @intFromPtr(&self.default_vmctx);

        if (comptime builtin.os.tag == .windows) {
            for (args, 0..) |arg, i| {
                const raw = valueToRawBits(arg);
                const pos = 1 + i;
                const is_fp = if (opt_sig) |s| (s.params[i] == .f32 or s.params[i] == .f64) else (arg == .f32 or arg == .f64);
                if (pos < 4) {
                    if (is_fp) {
                        call_args.fp[pos] = raw;
                    } else {
                        call_args.gp[pos] = raw;
                    }
                } else {
                    try stack_buf.append(self.allocator, raw);
                }
            }
        } else {
            // POSIX register sequences: SysV fills RDI..R9 (six
            // slots, the VmContext first); AAPCS64 fills X0..X7
            // (eight slots, the VmContext first). The float
            // sequence fills eight slots on both.
            const gp_cap: usize = if (comptime builtin.cpu.arch == .aarch64) 8 else 6;
            var gp_idx: usize = 1;
            var fp_idx: usize = 0;
            for (args, 0..) |arg, i| {
                const raw = valueToRawBits(arg);
                const is_fp = if (opt_sig) |s| (s.params[i] == .f32 or s.params[i] == .f64) else (arg == .f32 or arg == .f64);
                if (is_fp) {
                    if (fp_idx < 8) {
                        call_args.fp[fp_idx] = raw;
                        fp_idx += 1;
                    } else {
                        try stack_buf.append(self.allocator, raw);
                    }
                } else if (gp_idx < gp_cap) {
                    call_args.gp[gp_idx] = raw;
                    gp_idx += 1;
                } else {
                    try stack_buf.append(self.allocator, raw);
                }
            }
        }

        if (stack_buf.items.len > 0) {
            call_args.stack_ptr = stack_buf.items.ptr;
            call_args.stack_count = stack_buf.items.len;
        }

        invokeNativeAbi(&call_args);

        if (opt_sig) |sig| {
            if (sig.results.len == 0) return .{ .i32 = 0 };
            const rt = sig.results[0];
            return switch (rt) {
                .i32 => .{ .i32 = @bitCast(@as(u32, @truncate(call_args.out_rax))) },
                .i64 => .{ .i64 = @bitCast(call_args.out_rax) },
                .f32 => .{ .f32 = @bitCast(@as(u32, @truncate(call_args.out_xmm0))) },
                .f64 => .{ .f64 = @bitCast(call_args.out_xmm0) },
                else => rawToTypedParam(call_args.out_rax, rt),
            };
        }

        // Deserialized module without FuncType metadata: infer float return when all args are float
        if (args.len > 0 and args[0] == .f64) return .{ .f64 = @bitCast(call_args.out_xmm0) };
        if (args.len > 0 and args[0] == .f32) return .{ .f32 = @bitCast(@as(u32, @truncate(call_args.out_xmm0))) };
        return .{ .i64 = @bitCast(call_args.out_rax) };
    }

    /// Serializes AOT code with Ed25519 signature, fixed u64 widths, and CPU fingerprint metadata.
    pub fn serialize(self: *const AotInstance, writer: anytype, secret_key: [64]u8) !void {
        var buffer_writer = std.Io.Writer.Allocating.init(self.allocator);
        defer buffer_writer.deinit();
        const buf_writer = &buffer_writer.writer;

        const cpu_mod = @import("../vm/cpu.zig");
        const cpu_fp = cpu_mod.getFingerprint();
        try std.Io.Writer.writeInt(buf_writer, u64, cpu_fp, .little);

        try std.Io.Writer.writeInt(buf_writer, u64, @intCast(self.memory.len), .little);
        try std.Io.Writer.writeAll(buf_writer, self.memory.ptr[0..self.memory.len]);
        try std.Io.Writer.writeInt(buf_writer, u64, @intCast(self.got_offset), .little);
        try std.Io.Writer.writeInt(buf_writer, u64, @intCast(self.imported_funcs), .little);
        try std.Io.Writer.writeInt(buf_writer, u64, @intCast(self.function_offsets.len), .little);
        for (self.function_offsets) |offset| {
            try std.Io.Writer.writeInt(buf_writer, u64, @intCast(offset), .little);
        }

        const data = buffer_writer.written();
        const pair = try std.crypto.sign.Ed25519.KeyPair.fromSecretKey(.{ .bytes = secret_key });
        const sig = try pair.sign(data, null);

        try writer.writeAll(&pair.public_key.bytes);
        try writer.writeAll(&sig.toBytes());
        try writer.writeAll(data);
    }

    /// Deserializes and verifies the Ed25519 signature and CPU fingerprint.
    pub fn deserialize(allocator: std.mem.Allocator, reader: anytype, trusted_public_key: [32]u8) !AotInstance {
        var pub_key_bytes: [32]u8 = undefined;
        try reader.readSliceAll(&pub_key_bytes);
        var sig_bytes: [64]u8 = undefined;
        try reader.readSliceAll(&sig_bytes);

        if (!std.mem.eql(u8, &pub_key_bytes, &trusted_public_key)) {
            return error.UntrustedPublicKey;
        }

        const data = try reader.allocRemaining(allocator, .limited(MAX_AOT_CACHE_BYTES));
        defer allocator.free(data);

        const pub_key = try std.crypto.sign.Ed25519.PublicKey.fromBytes(pub_key_bytes);
        const sig = std.crypto.sign.Ed25519.Signature.fromBytes(sig_bytes);
        try sig.verify(data, pub_key);

        var d_reader = std.Io.Reader.fixed(data);

        const cached_cpu_fp = try d_reader.takeVarInt(u64, .little, @sizeOf(u64));
        const cpu_mod = @import("../vm/cpu.zig");
        const current_cpu_fp = cpu_mod.getFingerprint();
        const current_arch_mask = current_cpu_fp & 0xFFFF_0000_0000_0000;
        const cached_arch_mask = cached_cpu_fp & 0xFFFF_0000_0000_0000;
        if (current_arch_mask != cached_arch_mask) {
            return error.IncompatibleCpuArchitecture;
        }
        const cached_features = cached_cpu_fp & 0x0000_FFFF_FFFF_FFFF;
        const current_features = current_cpu_fp & 0x0000_FFFF_FFFF_FFFF;
        if ((cached_features & ~current_features) != 0) {
            return error.IncompatibleCpuFeatures;
        }

        const mem_len_u64 = try d_reader.takeVarInt(u64, .little, @sizeOf(u64));
        if (mem_len_u64 > 32 * 1024 * 1024) return error.InvalidAotCache;
        const mem_len: usize = @intCast(mem_len_u64);
        var exec_mem = try ExecutableMemory.init(allocator, mem_len);
        errdefer exec_mem.deinit();

        try d_reader.readSliceAll(exec_mem.ptr[0..mem_len]);
        try exec_mem.makeExecutable();

        const got_offset_u64 = try d_reader.takeVarInt(u64, .little, @sizeOf(u64));
        const imported_funcs_u64 = try d_reader.takeVarInt(u64, .little, @sizeOf(u64));
        const got_offset = std.math.cast(usize, got_offset_u64) orelse return error.InvalidAotCache;
        const imported_funcs = std.math.cast(usize, imported_funcs_u64) orelse return error.InvalidAotCache;
        if (got_offset % @sizeOf(usize) != 0) return error.InvalidAotCache;
        const got_bytes = std.math.mul(usize, imported_funcs, @sizeOf(usize)) catch return error.InvalidAotCache;
        const got_end = std.math.add(usize, got_offset, got_bytes) catch return error.InvalidAotCache;
        if (got_end > mem_len) return error.InvalidAotCache;

        const num_funcs_u64 = try d_reader.takeVarInt(u64, .little, @sizeOf(u64));
        const num_funcs = std.math.cast(usize, num_funcs_u64) orelse return error.InvalidAotCache;
        const offsets_bytes = std.math.mul(usize, num_funcs, @sizeOf(u64)) catch return error.InvalidAotCache;
        if (offsets_bytes > (d_reader.end - d_reader.seek)) {
            return error.InvalidAotCache;
        }

        var offsets = try allocator.alloc(usize, num_funcs);
        errdefer allocator.free(offsets);

        for (0..num_funcs) |i| {
            const off_u64 = try d_reader.takeVarInt(u64, .little, @sizeOf(u64));
            const off = std.math.cast(usize, off_u64) orelse return error.InvalidAotCache;
            if (off >= mem_len) return error.InvalidAotCache;
            offsets[i] = off;
        }

        return AotInstance{
            .memory = exec_mem,
            .function_offsets = offsets,
            .allocator = allocator,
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
                .memory_max_pages = 65536,
            },
        };
    }

    pub fn deinit(self: *AotInstance) void {
        aot.freeVmContextMemory(&self.default_vmctx);
        if (self.trampoline_mem) |*tm| {
            tm.deinit();
            self.trampoline_mem = null;
        }
        if (self.import_trampoline_ctxs.len > 0) {
            self.allocator.free(self.import_trampoline_ctxs);
        }
        self.memory.deinit();
        self.allocator.free(self.function_offsets);
    }
};
