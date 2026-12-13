//! host_stubs.zig - Per-import host stubs for compiled call_indirect.
//!
//! Compiled call_indirect code calls the resolved target pointer
//! with the JIT's own calling convention: the JitContext pointer in
//! the platform's first C argument register, then the wasm arguments
//! as raw 64-bit values in the following C argument registers (the
//! fourth argument travels in the caller's stack frame). A wasm
//! callee is compiled for exactly that convention, but a plain
//! c_func host target expects its own C ABI. The first version of
//! this file generated a bare jump to the target's address, so the
//! target was entered with the JIT convention: it received the
//! truncated context pointer as its first argument and register
//! garbage in the float registers (executed in the 346d wave: add3
//! received (-1625433360, 10, 20) for a call meant to pass
//! (10, 20, 30)).
//!
//! The stub is now a generated per-signature marshaling stub: it
//! spills the JIT-convention argument slots into a raw-bits array,
//! loads each argument into the register (GP or XMM) the platform C
//! ABI assigns to that position and class, calls the target, and
//! converts the result back to the JIT's raw-bits-in-rax form
//! (i32 sign-extended, f32 bits zero-extended, f64 bits moved out of
//! xmm0 — the same conversions valueToI64 performs on the slow
//! paths). Only signatures the stub can marshal get one: scalar
//! parameters and at most one scalar result, with at most four
//! parameters — the JIT convention carries exactly four argument
//! slots past the context. Anything else gets no stub, and the
//! call_indirect slow path serves it through the invokeHostOrStoreFunc
//! funnel instead (trampoline, hand switch, generic route): an
//! honest fallback, never a jump into the wrong convention.

const std = @import("std");
const builtin = @import("builtin");
const module_pkg = @import("../../module.zig");
const vm = @import("../../vm.zig");
const types = @import("../../types.zig");
const disp = @import("../dispatcher.zig");

const Module = module_pkg.Module;
const Store = vm.Store;
const JitMemory = disp.JitMemory;
const FuncType = types.FuncType;

/// Bytes of arena reserved per stub. One stub is well under 128
/// bytes; the emitter buffer bound below is the hard ceiling.
const stub_capacity = 256;

/// The marshaling class: scalar parameters, at most one scalar
/// result, and at most four parameters (the JIT calling convention
/// carries exactly four argument slots past the context pointer).
fn isStubClass(func_type: FuncType) bool {
    if (func_type.params.len > 4) return false;
    if (func_type.results.len > 1) return false;
    for (func_type.params) |pt| {
        switch (pt) {
            .i32, .i64, .f32, .f64 => {},
            else => return false,
        }
    }
    if (func_type.results.len == 1) {
        switch (func_type.results[0]) {
            .i32, .i64, .f32, .f64 => {},
            else => return false,
        }
    }
    return true;
}

fn clearStubs(store: *Store) void {
    if (store.jit_host_stubs) |stubs_ptr| {
        const StubsMap = std.AutoHashMap(u32, ?*const anyopaque);
        var stubs = @as(*StubsMap, @ptrCast(@alignCast(stubs_ptr)));
        stubs.deinit();
        store.allocator.destroy(stubs);
        store.jit_host_stubs = null;
    }
    if (store.jit_host_stubs_mem) |*mem| {
        mem.deinit();
        store.jit_host_stubs_mem = null;
    }
}

pub fn generateHostStubs(module_opt: ?*const Module, store: *Store) !void {
    _ = module_opt; // Stubs are keyed by store func_addr; no module data is needed.
    if (comptime builtin.cpu.arch != .x86_64) {
        return error.UnsupportedArchitecture;
    }

    // Replace any previous generation first, so a store whose host
    // set changed never keeps stale stubs behind.
    clearStubs(store);

    var host_count: usize = 0;
    for (store.funcs.items) |func| {
        if (func == .host) {
            if (func.host.c_func != null and !func.host.c_func_is_w3c and !func.host.c_func_is_ffi and isStubClass(func.host.type)) {
                host_count += 1;
            }
        }
    }
    if (host_count == 0) return;

    var host_stubs_mem = try JitMemory.alloc(store.allocator, host_count * stub_capacity);
    errdefer host_stubs_mem.deinit();

    const StubsMap = std.AutoHashMap(u32, ?*const anyopaque);
    var stubs = try store.allocator.create(StubsMap);
    stubs.* = StubsMap.init(store.allocator);
    errdefer {
        stubs.deinit();
        store.allocator.destroy(stubs);
    }

    for (store.funcs.items, 0..) |func, func_addr| {
        if (func != .host) continue;
        const raw_cf = func.host.c_func orelse continue;
        if (func.host.c_func_is_w3c or func.host.c_func_is_ffi) continue;
        if (!isStubClass(func.host.type)) continue;

        var e = Emitter{};
        emitStub(func.host.type, @intFromPtr(raw_cf), &e);
        const offset = try host_stubs_mem.writeCode(e.buf[0..e.len]);
        try stubs.put(@intCast(func_addr), @as(*const anyopaque, @ptrFromInt(@intFromPtr(host_stubs_mem.ptr) + offset)));
    }

    try host_stubs_mem.protectAndFlush();
    if (host_stubs_mem.interpreter_fallback) {
        stubs.deinit();
        store.allocator.destroy(stubs);
        host_stubs_mem.deinit();
        return;
    }
    store.jit_host_stubs = stubs;
    store.jit_host_stubs_mem = host_stubs_mem;
}

// ---------------------------------------------------------------------------
// x86_64 emission
//
// The stub is entered with the JIT calling convention and is a
// complete function, not a jump: it reserves a frame, spills the
// argument slots to a raw-bits array in that frame, loads the C
// argument registers from the array, calls the target (whose address
// is embedded as an immediate), converts the result, and returns.
// The frame size is chosen so rsp is 16-byte aligned at the inner
// call on both ABIs. Register loads mirror the emitter in
// abi_trampolines.zig (the same [r10 + disp8] encodings), with r10
// aimed at the stub's own spill array.
// ---------------------------------------------------------------------------

const Emitter = struct {
    buf: [stub_capacity]u8 = undefined,
    len: usize = 0,

    fn byte(self: *Emitter, b: u8) void {
        self.buf[self.len] = b;
        self.len += 1;
    }
    fn bytes(self: *Emitter, bs: []const u8) void {
        for (bs) |b| self.byte(b);
    }
    fn u32le(self: *Emitter, v: u32) void {
        self.byte(@truncate(v));
        self.byte(@truncate(v >> 8));
        self.byte(@truncate(v >> 16));
        self.byte(@truncate(v >> 24));
    }
    fn u64le(self: *Emitter, v: u64) void {
        self.u32le(@truncate(v));
        self.u32le(@truncate(v >> 32));
    }
};

/// mov reg, [r10 + disp8] for a GP argument register (encoding number
/// 0-15); is64 selects the 64-bit form, otherwise the load is 32-bit
/// and zero-extends, which is the correct width for an i32 parameter.
fn emitLoadGp(e: *Emitter, reg: u8, is64: bool, d8: u8) void {
    var rex: u8 = 0x41 | ((reg >> 3) << 2); // REX.B for the r10 base
    if (is64) rex |= 0x08; // REX.W
    e.byte(rex);
    e.byte(0x8B);
    e.byte(0x40 | ((reg & 7) << 3) | 0x02); // mod=01, rm=010 (r10)
    e.byte(d8);
}

/// movsd/movss xmm, [r10 + disp8].
fn emitLoadXmm(e: *Emitter, xmm: u8, is_f64: bool, d8: u8) void {
    e.byte(if (is_f64) @as(u8, 0xF2) else @as(u8, 0xF3));
    e.byte(0x41); // REX.B for the r10 base
    e.byte(0x0F);
    e.byte(0x10);
    e.byte(0x40 | ((xmm & 7) << 3) | 0x02);
    e.byte(d8);
}

/// Converts the C result to the JIT's raw-bits-in-rax form, matching
/// valueToI64 on the slow paths: i32 sign-extends, f32 bits
/// zero-extend, f64 bits move out of xmm0, void yields 0.
fn emitResultConversion(e: *Emitter, func_type: FuncType) void {
    if (func_type.results.len == 0) {
        e.bytes(&.{ 0x31, 0xC0 }); // xor eax, eax
        return;
    }
    switch (func_type.results[0]) {
        .i32 => e.bytes(&.{ 0x48, 0x63, 0xC0 }), // movsxd rax, eax
        .i64 => {}, // already in rax
        .f32 => {
            e.bytes(&.{ 0x66, 0x48, 0x0F, 0x7E, 0xC0 }); // movq rax, xmm0
            e.bytes(&.{ 0x89, 0xC0 }); // mov eax, eax (zero-extends the f32 bits)
        },
        .f64 => e.bytes(&.{ 0x66, 0x48, 0x0F, 0x7E, 0xC0 }), // movq rax, xmm0
        else => unreachable,
    }
}

fn emitStub(func_type: FuncType, target_addr: u64, e: *Emitter) void {
    if (comptime builtin.os.tag == .windows) {
        emitStubWin64(func_type, target_addr, e);
    } else {
        emitStubSysV(func_type, target_addr, e);
    }
}

/// Win64 entry state: rcx = context (discarded), rdx/r8/r9 = args
/// 0-2, arg 3 at [rsp + 40] (the caller reserved 32 or 48 bytes
/// below its call). The frame is 88 bytes: [rsp, rsp+32) becomes the
/// target's shadow space at the inner call, [rsp+32, rsp+64) is the
/// spill array, and the size keeps rsp 16-byte aligned at the call.
fn emitStubWin64(func_type: FuncType, target_addr: u64, e: *Emitter) void {
    const n = func_type.params.len;
    if (n == 4) e.bytes(&.{ 0x48, 0x8B, 0x44, 0x24, 0x28 }); // mov rax, [rsp+40] (arg 3, before rsp moves)
    e.bytes(&.{ 0x48, 0x83, 0xEC, 0x58 }); // sub rsp, 88
    if (n >= 1) e.bytes(&.{ 0x48, 0x89, 0x54, 0x24, 0x20 }); // mov [rsp+32], rdx (arg 0)
    if (n >= 2) e.bytes(&.{ 0x4C, 0x89, 0x44, 0x24, 0x28 }); // mov [rsp+40], r8 (arg 1)
    if (n >= 3) e.bytes(&.{ 0x4C, 0x89, 0x4C, 0x24, 0x30 }); // mov [rsp+48], r9 (arg 2)
    if (n == 4) e.bytes(&.{ 0x48, 0x89, 0x44, 0x24, 0x38 }); // mov [rsp+56], rax (arg 3)
    e.bytes(&.{ 0x4C, 0x8D, 0x54, 0x24, 0x20 }); // lea r10, [rsp+32]
    e.bytes(&.{ 0x49, 0xBB }); // movabs r11, target
    e.u64le(target_addr);
    const gp_regs = [4]u8{ 1, 2, 8, 9 }; // rcx, rdx, r8, r9 — one position per parameter
    for (func_type.params, 0..) |pt, i| {
        const disp8: u8 = @intCast(8 * i);
        switch (pt) {
            .f32 => emitLoadXmm(e, @intCast(i), false, disp8),
            .f64 => emitLoadXmm(e, @intCast(i), true, disp8),
            .i32 => emitLoadGp(e, gp_regs[i], false, disp8),
            .i64 => emitLoadGp(e, gp_regs[i], true, disp8),
            else => unreachable,
        }
    }
    e.bytes(&.{ 0x41, 0xFF, 0xD3 }); // call r11
    emitResultConversion(e, func_type);
    e.bytes(&.{ 0x48, 0x83, 0xC4, 0x58 }); // add rsp, 88
    e.byte(0xC3); // ret
}

/// SysV entry state: rdi = context (discarded), rsi/rdx/rcx/r8 =
/// args 0-3. The frame is 40 bytes: the spill array lives at
/// [rsp+8, rsp+40) and the size keeps rsp 16-byte aligned at the
/// call. Integer and float parameters consume independent register
/// counters, as in the C ABI; with at most four parameters nothing
/// reaches the stack.
fn emitStubSysV(func_type: FuncType, target_addr: u64, e: *Emitter) void {
    const n = func_type.params.len;
    e.bytes(&.{ 0x48, 0x83, 0xEC, 0x28 }); // sub rsp, 40
    if (n >= 1) e.bytes(&.{ 0x48, 0x89, 0x74, 0x24, 0x08 }); // mov [rsp+8], rsi (arg 0)
    if (n >= 2) e.bytes(&.{ 0x48, 0x89, 0x54, 0x24, 0x10 }); // mov [rsp+16], rdx (arg 1)
    if (n >= 3) e.bytes(&.{ 0x48, 0x89, 0x4C, 0x24, 0x18 }); // mov [rsp+24], rcx (arg 2)
    if (n == 4) e.bytes(&.{ 0x4C, 0x89, 0x44, 0x24, 0x20 }); // mov [rsp+32], r8 (arg 3)
    e.bytes(&.{ 0x4C, 0x8D, 0x54, 0x24, 0x08 }); // lea r10, [rsp+8]
    e.bytes(&.{ 0x49, 0xBB }); // movabs r11, target
    e.u64le(target_addr);
    const gp_regs = [6]u8{ 7, 6, 2, 1, 8, 9 }; // rdi, rsi, rdx, rcx, r8, r9
    var g: usize = 0;
    var f: usize = 0;
    for (func_type.params, 0..) |pt, i| {
        const disp8: u8 = @intCast(8 * i);
        switch (pt) {
            .f32, .f64 => {
                emitLoadXmm(e, @intCast(f), pt == .f64, disp8);
                f += 1;
            },
            .i32, .i64 => {
                emitLoadGp(e, gp_regs[g], pt == .i64, disp8);
                g += 1;
            },
            else => unreachable,
        }
    }
    e.byte(0xB8); // mov eax, fp_count (AL for variadic callees)
    e.u32le(@intCast(f));
    e.bytes(&.{ 0x41, 0xFF, 0xD3 }); // call r11
    emitResultConversion(e, func_type);
    e.bytes(&.{ 0x48, 0x83, 0xC4, 0x28 }); // add rsp, 40
    e.byte(0xC3); // ret
}
