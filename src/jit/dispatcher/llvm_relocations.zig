const std = @import("std");
const builtin = @import("builtin");
const types = @import("../../types.zig");
const module_pkg = @import("../../module.zig");
const disp = @import("../dispatcher.zig");
const aot = @import("../../aot.zig");
const aot_instance = @import("../../aot/instance.zig");

pub const LlvmImportFrame = extern struct {
    gp: [if (builtin.cpu.arch == .aarch64) 8 else 6]u64,
    fp: [8]if (builtin.cpu.arch == .aarch64) u128 else u64,
    stack_args_ptr: ?[*]const u64,
};

pub const LlvmImportBridgeCtx = struct {
    store: *@import("../../vm.zig").Store,
    func_addr: u32,
    allocator: std.mem.Allocator,
};

pub const LlvmImportRelocations = struct {
    ptrs: []const *const anyopaque = &.{},
    ctxs: []LlvmImportBridgeCtx = &.{},
    trampoline_mem: ?disp.JitMemory = null,

    pub fn deinit(self: *LlvmImportRelocations, allocator: std.mem.Allocator) void {
        if (self.trampoline_mem) |*tm| {
            tm.deinit();
            self.trampoline_mem = null;
        }
        if (self.ctxs.len > 0) allocator.free(self.ctxs);
        if (self.ptrs.len > 0) allocator.free(self.ptrs);
        self.* = .{};
    }
};

fn rawToTypedImportArg(bits: u64, ptype: types.ValType) types.Value {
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

fn typedImportResultToRaw(val: types.Value) u64 {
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

fn readLlvmImportArgRaw(frame: *const LlvmImportFrame, params: []const types.ValType, arg_idx: usize) u64 {
    if (comptime builtin.os.tag == .windows and builtin.cpu.arch == .x86_64) {
        const pos = 1 + arg_idx;
        const is_fp = (params[arg_idx] == .f32 or params[arg_idx] == .f64);
        if (pos < 4) {
            return if (is_fp) frame.fp[pos] else frame.gp[pos];
        }
        return if (frame.stack_args_ptr) |sp| sp[pos - 4] else 0;
    } else {
        const gp_limit: usize = if (comptime builtin.cpu.arch == .aarch64) 8 else 6;
        var gp_i: usize = 1;
        var fp_i: usize = 0;
        var st_i: usize = 0;
        for (0..arg_idx + 1) |k| {
            const is_fp = (params[k] == .f32 or params[k] == .f64);
            const raw: u64 = if (is_fp) blk: {
                if (fp_i < 8) {
                    const v: u64 = @truncate(frame.fp[fp_i]);
                    fp_i += 1;
                    break :blk v;
                }
                const v = if (frame.stack_args_ptr) |sp| sp[st_i] else 0;
                st_i += 1;
                break :blk v;
            } else blk: {
                if (gp_i < gp_limit) {
                    const v = frame.gp[gp_i];
                    gp_i += 1;
                    break :blk v;
                }
                const v = if (frame.stack_args_ptr) |sp| sp[st_i] else 0;
                st_i += 1;
                break :blk v;
            };
            if (k == arg_idx) return raw;
        }
        return 0;
    }
}

fn llvmImportBridgeCallback(ctx: *const LlvmImportBridgeCtx, frame: *const LlvmImportFrame) callconv(.c) i64 {
    const vm_mod = @import("../../vm.zig");
    if (ctx.func_addr >= ctx.store.funcs.items.len) {
        aot.trapOobHandler(null);
        return 0;
    }
    const f_inst = ctx.store.funcs.items[ctx.func_addr];
    const func_type = switch (f_inst) {
        .wasm => |w| w.type,
        .host => |h| h.type,
    };

    if (comptime builtin.cpu.arch == .x86_64) {
        if (f_inst == .host) {
            const h = f_inst.host;
            if (h.c_func) |cf| {
                if (!h.c_func_is_w3c and !h.c_func_is_ffi) {
                    var call_args = aot_instance.NativeCallArgs{ .func_ptr = cf };
                    var stack_buf: [64]u64 = @splat(0);
                    var stack_count: usize = 0;
                    if (comptime builtin.os.tag == .windows) {
                        for (func_type.params, 0..) |pt, i| {
                            const raw = readLlvmImportArgRaw(frame, func_type.params, i);
                            const is_fp = (pt == .f32 or pt == .f64);
                            if (i < 4) {
                                if (is_fp) call_args.fp[i] = raw else call_args.gp[i] = raw;
                            } else if (stack_count < stack_buf.len) {
                                stack_buf[stack_count] = raw;
                                stack_count += 1;
                            }
                        }
                    } else {
                        var gp_i: usize = 0;
                        var fp_i: usize = 0;
                        for (func_type.params, 0..) |pt, i| {
                            const raw = readLlvmImportArgRaw(frame, func_type.params, i);
                            const is_fp = (pt == .f32 or pt == .f64);
                            if (is_fp) {
                                if (fp_i < 8) {
                                    call_args.fp[fp_i] = raw;
                                    fp_i += 1;
                                } else if (stack_count < stack_buf.len) {
                                    stack_buf[stack_count] = raw;
                                    stack_count += 1;
                                }
                            } else {
                                if (gp_i < 6) {
                                    call_args.gp[gp_i] = raw;
                                    gp_i += 1;
                                } else if (stack_count < stack_buf.len) {
                                    stack_buf[stack_count] = raw;
                                    stack_count += 1;
                                }
                            }
                        }
                    }
                    if (stack_count > 0) {
                        call_args.stack_ptr = &stack_buf;
                        call_args.stack_count = stack_count;
                    }
                    aot_instance.invokeNativeAbi(&call_args);
                    if (func_type.results.len > 0 and (func_type.results[0] == .f32 or func_type.results[0] == .f64)) {
                        return @bitCast(call_args.out_xmm0);
                    }
                    return @bitCast(call_args.out_rax);
                }
            }
        }
    } else if (comptime builtin.cpu.arch == .aarch64) {
        if (f_inst == .host) {
            const h = f_inst.host;
            if (h.c_func) |cf| {
                if (!h.c_func_is_w3c and !h.c_func_is_ffi and func_type.params.len <= 8) {
                    var all_gp = true;
                    for (func_type.params) |pt| {
                        if (pt == .f32 or pt == .f64 or pt == .v128) all_gp = false;
                    }
                    if (func_type.results.len > 0 and (func_type.results[0] == .f32 or func_type.results[0] == .f64 or func_type.results[0] == .v128)) {
                        all_gp = false;
                    }
                    if (all_gp) {
                        var a: [8]u64 = @splat(0);
                        for (func_type.params, 0..) |_, i| {
                            a[i] = readLlvmImportArgRaw(frame, func_type.params, i);
                        }
                        return switch (func_type.params.len) {
                            0 => (@as(*const fn () callconv(.c) i64, @ptrCast(@alignCast(cf))))(),
                            1 => (@as(*const fn (u64) callconv(.c) i64, @ptrCast(@alignCast(cf))))(a[0]),
                            2 => (@as(*const fn (u64, u64) callconv(.c) i64, @ptrCast(@alignCast(cf))))(a[0], a[1]),
                            3 => (@as(*const fn (u64, u64, u64) callconv(.c) i64, @ptrCast(@alignCast(cf))))(a[0], a[1], a[2]),
                            4 => (@as(*const fn (u64, u64, u64, u64) callconv(.c) i64, @ptrCast(@alignCast(cf))))(a[0], a[1], a[2], a[3]),
                            5 => (@as(*const fn (u64, u64, u64, u64, u64) callconv(.c) i64, @ptrCast(@alignCast(cf))))(a[0], a[1], a[2], a[3], a[4]),
                            6 => (@as(*const fn (u64, u64, u64, u64, u64, u64) callconv(.c) i64, @ptrCast(@alignCast(cf))))(a[0], a[1], a[2], a[3], a[4], a[5]),
                            7 => (@as(*const fn (u64, u64, u64, u64, u64, u64, u64) callconv(.c) i64, @ptrCast(@alignCast(cf))))(a[0], a[1], a[2], a[3], a[4], a[5], a[6]),
                            8 => (@as(*const fn (u64, u64, u64, u64, u64, u64, u64, u64) callconv(.c) i64, @ptrCast(@alignCast(cf))))(a[0], a[1], a[2], a[3], a[4], a[5], a[6], a[7]),
                            else => unreachable,
                        };
                    }
                }
            }
        }
    }

    const arg_buf = ctx.allocator.alloc(types.Value, func_type.params.len) catch |err| {
        vm_mod.traps_mod.pending_trap_error = err;
        aot.trapOobHandler(null);
        return 0;
    };
    defer ctx.allocator.free(arg_buf);

    for (func_type.params, 0..) |pt, i| {
        arg_buf[i] = rawToTypedImportArg(readLlvmImportArgRaw(frame, func_type.params, i), pt);
    }

    const results = vm_mod.invokeFunction(ctx.allocator, ctx.store, ctx.func_addr, arg_buf) catch |err| {
        vm_mod.traps_mod.pending_trap_error = err;
        aot.trapOobHandler(null);
        return 0;
    };
    defer ctx.allocator.free(results);
    return if (results.len > 0) @bitCast(typedImportResultToRaw(results[0])) else 0;
}

fn appendArm64Word(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), word: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, word, .little);
    try buf.appendSlice(allocator, &bytes);
}

fn appendArm64MovImm64(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), rd: u5, val: u64) !void {
    const hw0: u16 = @truncate(val);
    const hw1: u16 = @truncate(val >> 16);
    const hw2: u16 = @truncate(val >> 32);
    const hw3: u16 = @truncate(val >> 48);
    try appendArm64Word(allocator, buf, 0xD2800000 | (@as(u32, hw0) << 5) | @as(u32, rd));
    try appendArm64Word(allocator, buf, 0xF2A00000 | (@as(u32, hw1) << 5) | @as(u32, rd));
    try appendArm64Word(allocator, buf, 0xF2C00000 | (@as(u32, hw2) << 5) | @as(u32, rd));
    try appendArm64Word(allocator, buf, 0xF2E00000 | (@as(u32, hw3) << 5) | @as(u32, rd));
}

/// Appends an AAPCS64 import trampoline saving `x0..x7` and `q0..q7`, calling
/// `llvmImportBridgeCallback`, and returning the result in both `x0` and `d0`.
pub fn appendLlvmImportTrampolineStubArm64(
    allocator: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    ctx_ptr: *const LlvmImportBridgeCtx,
) !usize {
    const start_offset = buf.items.len;
    const cb_addr: u64 = @intFromPtr(&llvmImportBridgeCallback);
    const ctx_addr: u64 = @intFromPtr(ctx_ptr);

    // Frame layout (224 bytes, 16-byte aligned):
    //   [sp +   0.. 16): x29, x30
    //   [sp +  16.. 80): gp[0..8] (x0..x7)
    //   [sp +  80..208): fp[0..8] (q0..q7)
    //   [sp + 208..216): stack_args_ptr (sp + 224)
    try appendArm64Word(allocator, buf, 0xD503245F); // bti c
    try appendArm64Word(allocator, buf, 0xA9B27BFD); // stp x29, x30, [sp, #-224]!
    try appendArm64Word(allocator, buf, 0x910003FD); // mov x29, sp

    inline for (0..4) |pair_idx| {
        const r1: u32 = @intCast(pair_idx * 2);
        const r2: u32 = r1 + 1;
        const gp_imm7: u32 = @intCast(2 + pair_idx * 2);
        try appendArm64Word(allocator, buf, 0xA90003E0 | (gp_imm7 << 15) | (r2 << 10) | r1);
    }
    inline for (0..4) |pair_idx| {
        const q1: u32 = @intCast(pair_idx * 2);
        const q2: u32 = q1 + 1;
        const fp_imm7: u32 = @intCast(5 + pair_idx * 2);
        try appendArm64Word(allocator, buf, 0xAD0003E0 | (fp_imm7 << 15) | (q2 << 10) | q1);
    }

    try appendArm64Word(allocator, buf, 0x910383E9); // add x9, sp, #224
    try appendArm64Word(allocator, buf, 0xF9006BE9); // str x9, [sp, #208]
    try appendArm64Word(allocator, buf, 0x910043E1); // add x1, sp, #16 (&LlvmImportFrame)
    try appendArm64MovImm64(allocator, buf, 0, ctx_addr); // mov x0, ctx_ptr
    try appendArm64MovImm64(allocator, buf, 9, cb_addr); // mov x9, cb_addr
    try appendArm64Word(allocator, buf, 0xD63F0120); // blr x9
    try appendArm64Word(allocator, buf, 0x9E670000); // fmov d0, x0
    try appendArm64Word(allocator, buf, 0xA8CE7BFD); // ldp x29, x30, [sp], #224
    try appendArm64Word(allocator, buf, 0xD65F03C0); // ret
    return start_offset;
}

fn appendLlvmImportTrampolineStub(
    allocator: std.mem.Allocator,
    buf: *std.ArrayList(u8),
    ctx_ptr: *const LlvmImportBridgeCtx,
) !usize {
    if (comptime builtin.cpu.arch == .aarch64) {
        return appendLlvmImportTrampolineStubArm64(allocator, buf, ctx_ptr);
    }
    const start_offset = buf.items.len;
    const cb_addr: u64 = @intFromPtr(&llvmImportBridgeCallback);
    const ctx_addr: u64 = @intFromPtr(ctx_ptr);
    if (comptime builtin.os.tag == .windows) {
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
            0x48, 0x8D, 0x84, 0x24, 0xD0, 0x00, 0x00, 0x00, // lea rax, [rsp + 168 + 40]
            0x48, 0x89, 0x84, 0x24, 0x90, 0x00, 0x00, 0x00, // mov [rsp+144], rax
            0x48, 0xB9, // mov rcx, ctx_ptr
        });
        try buf.appendSlice(allocator, std.mem.asBytes(&ctx_addr));
        try buf.appendSlice(allocator, &[_]u8{
            0x48, 0x8D, 0x54, 0x24, 0x20, // lea rdx, [rsp+32]
            0x48, 0xB8, // mov rax, cb_addr
        });
        try buf.appendSlice(allocator, std.mem.asBytes(&cb_addr));
        try buf.appendSlice(allocator, &[_]u8{
            0xFF, 0xD0, // call rax
            0x66, 0x48, 0x0F, 0x6E, 0xC0, // movq xmm0, rax
            0x48, 0x81, 0xC4, 0xA8, 0x00, 0x00, 0x00, // add rsp, 168
            0xC3, // ret
        });
    } else {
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
            0x48, 0xBF, // mov rdi, ctx_ptr
        });
        try buf.appendSlice(allocator, std.mem.asBytes(&ctx_addr));
        try buf.appendSlice(allocator, &[_]u8{
            0x48, 0x89, 0xE6, // mov rsi, rsp
            0x48, 0xB8, // mov rax, cb_addr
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

/// Builds C-ABI import bridge trampolines from explicit store function addresses.
pub fn buildLlvmImportRelocationsFromAddrs(
    allocator: std.mem.Allocator,
    store: *@import("../../vm.zig").Store,
    func_addrs: []const u32,
) !LlvmImportRelocations {
    if (func_addrs.len == 0) return .{};
    if (comptime builtin.cpu.arch != .x86_64 and builtin.cpu.arch != .aarch64) return error.UnsupportedArchitecture;

    const ctxs = try allocator.alloc(LlvmImportBridgeCtx, func_addrs.len);
    errdefer allocator.free(ctxs);
    const ptrs = try allocator.alloc(*const anyopaque, func_addrs.len);
    errdefer allocator.free(ptrs);

    var stub_code: std.ArrayList(u8) = .empty;
    defer stub_code.deinit(allocator);
    const stub_offsets = try allocator.alloc(usize, func_addrs.len);
    defer allocator.free(stub_offsets);

    for (func_addrs, 0..) |f_addr, i| {
        ctxs[i] = .{
            .store = store,
            .func_addr = f_addr,
            .allocator = allocator,
        };
        stub_offsets[i] = try appendLlvmImportTrampolineStub(allocator, &stub_code, &ctxs[i]);
    }

    var tm = try disp.JitMemory.alloc(allocator, stub_code.items.len);
    errdefer tm.deinit();
    _ = try tm.writeCode(stub_code.items);
    try tm.protectAndFlush();
    if (tm.interpreter_fallback) return error.PermissionDenied;

    for (0..func_addrs.len) |i| {
        ptrs[i] = @ptrCast(tm.ptr + stub_offsets[i]);
    }

    return .{
        .ptrs = ptrs,
        .ctxs = ctxs,
        .trampoline_mem = tm,
    };
}

/// Resolves `mod`'s imported functions via `linker` for standalone AOT instances.
pub fn buildLlvmImportRelocationsWithLinker(
    allocator: std.mem.Allocator,
    store: *@import("../../vm.zig").Store,
    linker: *const @import("../../vm.zig").Linker,
    mod: *const module_pkg.Module,
) !LlvmImportRelocations {
    var addrs: std.ArrayList(u32) = .empty;
    defer addrs.deinit(allocator);
    for (mod.imports) |imp| {
        if (imp.desc != .func) continue;
        const ext = linker.resolve(imp.module, imp.name) orelse return error.UnresolvedImport;
        switch (ext) {
            .func => |addr| try addrs.append(allocator, addr),
            else => return error.UnresolvedImport,
        }
    }
    return buildLlvmImportRelocationsFromAddrs(allocator, store, addrs.items);
}

/// Resolves `store.active_instance`'s imported functions into C-ABI bridge trampolines
/// matching `VmContext.imported_funcs` (`fn(*VmContext, ...args) callconv(.c)`).
pub fn buildLlvmImportRelocations(
    allocator: std.mem.Allocator,
    store: *@import("../../vm.zig").Store,
    mod: *const module_pkg.Module,
) !LlvmImportRelocations {
    var imported_count: usize = 0;
    for (mod.imports) |imp| {
        if (imp.desc == .func) imported_count += 1;
    }
    if (imported_count == 0) return .{};
    const inst = store.active_instance orelse return .{};
    if (inst.func_addrs.len < imported_count) return error.UnresolvedImport;
    return buildLlvmImportRelocationsFromAddrs(allocator, store, inst.func_addrs[0..imported_count]);
}
