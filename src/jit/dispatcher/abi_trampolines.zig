//! abi_trampolines.zig - Direct ABI trampolines for plain C host calls
//! from JIT code (item 346d).
//!
//! A generated trampoline adapts the uniform bridge interface
//! (target_ptr, args_ptr) -> u64 to the native C ABI of one concrete
//! host signature: it loads each argument from the raw-bits array into
//! the register (or stack slot) the platform ABI assigns to that
//! position and class, calls the target, and returns the result as
//! raw bits in a u64 (integer in rax; float moved out of xmm0; void
//! yields 0). Trampolines are generated per signature, cached per
//! store in a JitMemory arena, and never capture a target: the caller
//! resolves the target pointer in Zig and passes it on every call, so
//! a trampoline stays valid for the whole life of its store.
//!
//! The class served is the scalar class of the 346d study, widened
//! by the funnel-widening front: a plain c_func host target (neither
//! w3c nor FFI) with 0-8 parameters in {i32, i64, f32, f64, funcref,
//! externref} and 0-1 results in the same set, on x86_64. Anything
//! outside the class gets no trampoline and the caller keeps the
//! existing paths (the hand switch, then the generic Value
//! fallback). Generation failure (arena full, platform denies
//! executable memory) degrades the same way: no trampoline, never a
//! new error.
//!
//! Reference parameters and results travel as one raw word, exactly
//! as on every other dispatcher bridge (see value_conv.zig): a
//! funcref is its store address (>= 0) with -1 for null, and an
//! externref is its id with -1 for null; address/id 0 is valid in
//! both classes. The C side of the contract: the host function
//! declares each reference parameter and result as an opaque
//! integer handle of pointer width (e.g. int64_t). It may store
//! the handle, compare it (including against -1 for null) and pass
//! it back to the engine; it must never dereference it — the word
//! is an engine-side address/id, not a pointer into host memory.
//! Heap references (anyref and family) are NOT in the class: their
//! raw word is a GC heap pointer, which in host hands would be an
//! untracked root and a forgery channel, so every route refuses
//! them by name instead.

const std = @import("std");
const builtin = @import("builtin");
const types = @import("../../types.zig");
const module_pkg = @import("../../module.zig");
const vm = @import("../../vm.zig");
const disp = @import("../dispatcher.zig");
const call_ref_opt = @import("../call_ref_opt.zig");

const FuncType = types.FuncType;
const ValType = types.ValType;
const Store = vm.Store;
const JitMemory = disp.JitMemory;
const FastFn = call_ref_opt.DirectAbiTrampoline.FastFn;

/// Bytes of executable arena reserved per store on first generation.
/// One stub is well under 256 bytes, so a single arena serves
/// hundreds of distinct signatures; the number of distinct scalar
/// signatures a store actually calls is far smaller.
const arena_size = 64 * 1024;

pub const TrampolineEntry = struct {
    fn_ptr: FastFn,
    use_count: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
};

pub const TrampolineCache = struct {
    map: std.AutoHashMap(u32, TrampolineEntry),
    lock: module_pkg.BlockingMutex = .{},
    /// Set when the platform denied executable memory for the arena:
    /// generation is dead for this store and every call degrades to
    /// the fallback instead of retrying a doomed allocation.
    arena_poisoned: bool = false,
};

/// Snapshot of a cache entry, for tests and diagnostics.
pub const EntrySnapshot = struct {
    fn_ptr: FastFn,
    use_count: u64,
};

fn typeCode(t: ValType) ?u32 {
    return switch (t) {
        .i32 => 1,
        .i64 => 2,
        .f32 => 3,
        .f64 => 4,
        // Reference handles are general-purpose-class words: the
        // emission for them is byte-identical to the i64 one.
        .funcref => 5,
        .externref => 6,
        else => null,
    };
}

/// Packs a signature of the served class into a cache key (3 bits per
/// parameter at offsets 0..24, 3 bits for the result at offset 24;
/// code 0 means "absent"). Returns null for any signature outside the
/// class: more than 8 parameters, a parameter outside the class, more
/// than one result, or a result outside the class.
pub fn signatureKey(func_type: FuncType) ?u32 {
    if (func_type.params.len > 8) return null;
    if (func_type.results.len > 1) return null;
    var key: u32 = 0;
    for (func_type.params, 0..) |pt, i| {
        const code = typeCode(pt) orelse return null;
        key |= code << @as(u5, @intCast(3 * i));
    }
    if (func_type.results.len == 1) {
        const code = typeCode(func_type.results[0]) orelse return null;
        key |= code << 24;
    }
    return key;
}

pub fn isInClass(func_type: FuncType) bool {
    return signatureKey(func_type) != null;
}

fn existingCache(store: *Store) ?*TrampolineCache {
    const ptr = store.jit_abi_trampolines orelse return null;
    return @ptrCast(@alignCast(ptr));
}

var creation_lock: module_pkg.BlockingMutex = .{};

fn ensureCache(store: *Store) ?*TrampolineCache {
    if (existingCache(store)) |cache| return cache;
    creation_lock.lock();
    defer creation_lock.unlock();
    if (existingCache(store)) |cache| return cache;
    const cache = store.allocator.create(TrampolineCache) catch return null;
    cache.* = .{ .map = std.AutoHashMap(u32, TrampolineEntry).init(store.allocator) };
    store.jit_abi_trampolines = cache;
    return cache;
}

/// Returns the trampoline for the signature, generating and caching
/// it on first use, or null when the signature is outside the class,
/// the target is not x86_64, or generation failed. Every successful
/// return counts one use on the cache entry.
pub fn getOrGenerate(store: *Store, func_type: FuncType) ?FastFn {
    if (comptime builtin.cpu.arch != .x86_64) return null;
    const key = signatureKey(func_type) orelse return null;
    const cache = ensureCache(store) orelse return null;
    cache.lock.lock();
    defer cache.lock.unlock();
    if (cache.arena_poisoned) return null;
    if (cache.map.getPtr(key)) |entry| {
        _ = entry.use_count.fetchAdd(1, .monotonic);
        return entry.fn_ptr;
    }
    const fn_ptr = generateLocked(store, cache, func_type) orelse return null;
    if (cache.arena_poisoned) return null;
    cache.map.put(key, .{
        .fn_ptr = fn_ptr,
        .use_count = std.atomic.Value(u64).init(1),
    }) catch return null;
    return fn_ptr;
}

/// Looks up the cache entry for a signature without generating.
/// Returns null when the store has no cache or the signature was
/// never generated.
/// Tears down the per-store trampoline cache and arena (called
/// from Store.deinit and Store.reset). The fields are never set in
/// interpreter-only builds, where this function is not compiled in.
pub fn destroyStoreCache(store: *Store) void {
    if (store.jit_abi_trampolines) |trampolines_ptr| {
        var trampolines = @as(*TrampolineCache, @ptrCast(@alignCast(trampolines_ptr)));
        trampolines.map.deinit();
        store.allocator.destroy(trampolines);
        store.jit_abi_trampolines = null;
    }
    if (store.jit_abi_trampolines_mem) |*mem| {
        mem.deinit();
        store.jit_abi_trampolines_mem = null;
    }
}

pub fn lookupEntry(store: *Store, func_type: FuncType) ?EntrySnapshot {
    const key = signatureKey(func_type) orelse return null;
    const cache = existingCache(store) orelse return null;
    cache.lock.lock();
    defer cache.lock.unlock();
    const entry = cache.map.get(key) orelse return null;
    return .{
        .fn_ptr = entry.fn_ptr,
        .use_count = entry.use_count.load(.monotonic),
    };
}

/// Number of distinct signatures with a generated trampoline in this
/// store's cache.
pub fn entryCount(store: *Store) usize {
    const cache = existingCache(store) orelse return 0;
    cache.lock.lock();
    defer cache.lock.unlock();
    return cache.map.count();
}

// ---------------------------------------------------------------------------
// x86_64 emission
//
// The stub is a complete C-convention function, not a jump: it takes
// (target_ptr, args_ptr), moves the target into r11 and the args
// pointer into r10 (neither is an argument register in Win64 or
// SysV), reserves an ABI-correct frame, loads the arguments, calls
// r11 and returns. The frame size is always congruent to 8 mod 16 so
// the stack is 16-byte aligned at the call, as both ABIs require.
// ---------------------------------------------------------------------------

const Emitter = struct {
    buf: [256]u8 = undefined,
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

/// Copies one raw argument slot from args_ptr to a stack slot via
/// rax (stack slots carry raw bits for integer and float alike).
fn emitStackCopy(e: *Emitter, src_disp: u8, dst_disp: u8) void {
    e.bytes(&.{ 0x49, 0x8B, 0x42, src_disp }); // mov rax, [r10 + src]
    e.bytes(&.{ 0x48, 0x89, 0x44, 0x24, dst_disp }); // mov [rsp + dst], rax
}

fn emitSubRsp(e: *Emitter, frame: u8) void {
    e.bytes(&.{ 0x48, 0x83, 0xEC, frame });
}

fn emitAddRsp(e: *Emitter, frame: u8) void {
    e.bytes(&.{ 0x48, 0x83, 0xC4, frame });
}

fn emitResult(e: *Emitter, func_type: FuncType) void {
    if (func_type.results.len == 0) {
        e.bytes(&.{ 0x31, 0xC0 }); // xor eax, eax (void yields 0)
        return;
    }
    switch (func_type.results[0]) {
        .f32, .f64 => e.bytes(&.{ 0x66, 0x48, 0x0F, 0x7E, 0xC0 }), // movq rax, xmm0
        else => {}, // integer results are already in rax
    }
}

/// Win64: one register position per parameter (RCX/RDX/R8/R9 or
/// XMM0-3 chosen by position), 32 bytes of shadow space, remaining
/// parameters on the stack above the shadow space in order.
fn emitWin64(func_type: FuncType, e: *Emitter) void {
    const n = func_type.params.len;
    const stack_count: u8 = @intCast(if (n > 4) n - 4 else 0);
    var frame: u8 = 32 + 8 * stack_count;
    if (frame % 16 == 0) frame += 8;
    e.bytes(&.{ 0x49, 0x89, 0xCB }); // mov r11, rcx (target_ptr)
    e.bytes(&.{ 0x49, 0x89, 0xD2 }); // mov r10, rdx (args_ptr)
    emitSubRsp(e, frame);
    const gp_regs = [4]u8{ 1, 2, 8, 9 }; // rcx, rdx, r8, r9
    for (func_type.params, 0..) |pt, i| {
        const disp8: u8 = @intCast(8 * i);
        if (i < 4) {
            switch (pt) {
                .f32 => emitLoadXmm(e, @intCast(i), false, disp8),
                .f64 => emitLoadXmm(e, @intCast(i), true, disp8),
                .i32 => emitLoadGp(e, gp_regs[i], false, disp8),
                .i64, .funcref, .externref => emitLoadGp(e, gp_regs[i], true, disp8),
                else => unreachable,
            }
        } else {
            emitStackCopy(e, disp8, @intCast(32 + 8 * (i - 4)));
        }
    }
    e.bytes(&.{ 0x41, 0xFF, 0xD3 }); // call r11
    emitResult(e, func_type);
    emitAddRsp(e, frame);
    e.byte(0xC3); // ret
}

/// SysV: integer and float parameters consume independent register
/// counters (6 GP: RDI/RSI/RDX/RCX/R8/R9; 8 FP: XMM0-7); overflow
/// goes to the stack in parameter order. AL receives the number of
/// vector registers used, as a variadic callee would require.
fn emitSysV(func_type: FuncType, e: *Emitter) void {
    var gp_count: usize = 0;
    var fp_count: usize = 0;
    var stack_count: usize = 0;
    for (func_type.params) |pt| {
        if (pt == .f32 or pt == .f64) {
            if (fp_count < 8) fp_count += 1 else stack_count += 1;
        } else {
            if (gp_count < 6) gp_count += 1 else stack_count += 1;
        }
    }
    var frame: u8 = @intCast(8 * stack_count);
    if (frame % 16 == 0) frame += 8;
    e.bytes(&.{ 0x49, 0x89, 0xFB }); // mov r11, rdi (target_ptr)
    e.bytes(&.{ 0x49, 0x89, 0xF2 }); // mov r10, rsi (args_ptr)
    emitSubRsp(e, frame);
    const gp_regs = [6]u8{ 7, 6, 2, 1, 8, 9 }; // rdi, rsi, rdx, rcx, r8, r9
    var g: usize = 0;
    var f: usize = 0;
    var s: usize = 0;
    for (func_type.params, 0..) |pt, i| {
        const disp8: u8 = @intCast(8 * i);
        switch (pt) {
            .f32, .f64 => {
                if (f < 8) {
                    emitLoadXmm(e, @intCast(f), pt == .f64, disp8);
                    f += 1;
                } else {
                    emitStackCopy(e, disp8, @intCast(8 * s));
                    s += 1;
                }
            },
            .i32, .i64, .funcref, .externref => {
                if (g < 6) {
                    emitLoadGp(e, gp_regs[g], pt != .i32, disp8);
                    g += 1;
                } else {
                    emitStackCopy(e, disp8, @intCast(8 * s));
                    s += 1;
                }
            },
            else => unreachable,
        }
    }
    e.byte(0xB8); // mov eax, fp_count
    e.u32le(@intCast(f));
    e.bytes(&.{ 0x41, 0xFF, 0xD3 }); // call r11
    emitResult(e, func_type);
    emitAddRsp(e, frame);
    e.byte(0xC3); // ret
}

/// Emits the stub for the signature into the store's arena and
/// returns its entry point. Called with the cache lock held. On
/// platform denial of executable memory the cache is poisoned so the
/// store degrades to the fallback permanently instead of retrying.
fn generateLocked(store: *Store, cache: *TrampolineCache, func_type: FuncType) ?FastFn {
    if (store.jit_abi_trampolines_mem == null) {
        store.jit_abi_trampolines_mem = JitMemory.alloc(store.allocator, arena_size) catch return null;
    }
    const mem = &store.jit_abi_trampolines_mem.?;
    var e = Emitter{};
    if (comptime builtin.os.tag == .windows) {
        emitWin64(func_type, &e);
    } else {
        emitSysV(func_type, &e);
    }
    if (mem.state == .executable) {
        mem.makeWritable() catch return null;
    }
    const offset = mem.writeCode(e.buf[0..e.len]) catch return null;
    mem.protectAndFlush() catch return null;
    if (mem.interpreter_fallback) {
        cache.arena_poisoned = true;
        return null;
    }
    return @ptrFromInt(@intFromPtr(mem.ptr) + offset);
}
