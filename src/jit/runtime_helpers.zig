const std = @import("std");
const jit_disp = @import("dispatcher.zig");
const atomic_sync = @import("../vm/atomic_sync.zig");
const traps = @import("../vm/traps.zig");
const card_table = @import("../gc/card_table.zig");
const JitContext = jit_disp.JitContext;
const gc_mod = @import("../gc.zig");
const cast_check = @import("cast_check.zig");

pub fn jit_v128_const(ctx: *JitContext, low: u64, high: u64) callconv(.c) *const u128 {
    const idx = ctx.simd_index;
    ctx.simd_index = (idx + 1) % 1024;
    ctx.simd_pool[idx] = @as(u128, low) | (@as(u128, high) << 64);
    return &ctx.simd_pool[idx];
}

pub fn jit_v128_load(ctx: *JitContext, base_addr: u64, offset: u32) callconv(.c) *const u128 {
    const total_addr = std.math.add(u64, base_addr, offset) catch {
        traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    };
    const end_addr = std.math.add(u64, total_addr, 16) catch {
        traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    };
    if (ctx.memory_base == null or end_addr > ctx.memory_size) {
        traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    }
    const idx = ctx.simd_index;
    ctx.simd_index = (idx + 1) % 1024;
    const src_ptr = ctx.memory_base.? + total_addr;
    @memcpy(std.mem.asBytes(&ctx.simd_pool[idx]), src_ptr[0..16]);
    return &ctx.simd_pool[idx];
}

pub fn jit_i8x16_add(ctx: *JitContext, a_ptr: *const u128, b_ptr: *const u128) callconv(.c) *const u128 {
    const idx = ctx.simd_index;
    ctx.simd_index = (idx + 1) % 1024;
    const a: @Vector(16, u8) = @bitCast(a_ptr.*);
    const b: @Vector(16, u8) = @bitCast(b_ptr.*);
    const res = a + b;
    ctx.simd_pool[idx] = @bitCast(res);
    return &ctx.simd_pool[idx];
}

pub fn jit_i8x16_shuffle(ctx: *JitContext, a_ptr: *const u128, b_ptr: *const u128, mask_lo: u64, mask_hi: u64) callconv(.c) *const u128 {
    const idx = ctx.simd_index;
    ctx.simd_index = (idx + 1) % 1024;
    const a: [16]u8 = @bitCast(a_ptr.*);
    const b: [16]u8 = @bitCast(b_ptr.*);
    const mask: [16]u8 = @bitCast(@as(u128, mask_lo) | (@as(u128, mask_hi) << 64));
    var res: [16]u8 = undefined;
    for (0..16) |i| {
        const lane = mask[i] & 31;
        res[i] = if (lane < 16) a[lane] else b[lane - 16];
    }
    ctx.simd_pool[idx] = @bitCast(res);
    return &ctx.simd_pool[idx];
}

pub fn jit_v128_and(ctx: *JitContext, a_ptr: *const u128, b_ptr: *const u128) callconv(.c) *const u128 {
    const idx = ctx.simd_index;
    ctx.simd_index = (idx + 1) % 1024;
    ctx.simd_pool[idx] = a_ptr.* & b_ptr.*;
    return &ctx.simd_pool[idx];
}

pub fn jit_v128_or(ctx: *JitContext, a_ptr: *const u128, b_ptr: *const u128) callconv(.c) *const u128 {
    const idx = ctx.simd_index;
    ctx.simd_index = (idx + 1) % 1024;
    ctx.simd_pool[idx] = a_ptr.* | b_ptr.*;
    return &ctx.simd_pool[idx];
}

pub fn jit_v128_xor(ctx: *JitContext, a_ptr: *const u128, b_ptr: *const u128) callconv(.c) *const u128 {
    const idx = ctx.simd_index;
    ctx.simd_index = (idx + 1) % 1024;
    ctx.simd_pool[idx] = a_ptr.* ^ b_ptr.*;
    return &ctx.simd_pool[idx];
}

pub fn jit_v128_not(ctx: *JitContext, a_ptr: *const u128) callconv(.c) *const u128 {
    const idx = ctx.simd_index;
    ctx.simd_index = (idx + 1) % 1024;
    ctx.simd_pool[idx] = ~a_ptr.*;
    return &ctx.simd_pool[idx];
}

fn resolveContextMemory(ctx: *const JitContext) ?*@import("../vm.zig").MemoryInstance {
    const store = ctx.store;
    if (store.mems.items.len == 0) return null;
    for (store.mems.items) |*mem| {
        if (mem.data.ptr == ctx.memory_base) {
            return mem;
        }
    }
    return &store.mems.items[0];
}

pub fn jit_wait32(ctx: *JitContext, addr: u32, offset: u32, expected: i32, timeout: i64) callconv(.c) i32 {
    const total_addr = @as(u64, addr) + @as(u64, offset);
    const mem = resolveContextMemory(ctx) orelse return 2;
    return atomic_sync.waitMemory(i32, mem, total_addr, expected, timeout) catch {
        return 2;
    };
}

pub fn jit_notify(ctx: *JitContext, addr: u32, offset: u32, count: i32) callconv(.c) i32 {
    const total_addr = @as(u64, addr) + @as(u64, offset);
    const mem = resolveContextMemory(ctx) orelse return 0;
    return atomic_sync.notifyMemory(mem, total_addr, count) catch 0;
}

pub fn jit_memory_copy(ctx: *JitContext, dst: u32, src: u32, len: u32) callconv(.c) void {
    if (@as(u64, src) + len > ctx.memory_size or @as(u64, dst) + len > ctx.memory_size) {
        @import("../vm/traps.zig").zygosLongJmp(&@import("../vm/traps.zig").active_jmp_buf, 1);
    }
    if (len > 0) {
        const base = ctx.memory_base orelse return;
        const dst_ptr = base + dst;
        const src_ptr = base + src;
        if (dst <= src) {
            std.mem.copyForwards(u8, dst_ptr[0..len], src_ptr[0..len]);
        } else {
            std.mem.copyBackwards(u8, dst_ptr[0..len], src_ptr[0..len]);
        }
        if (resolveContextMemory(ctx)) |mem| {
            mem.markMemoryWrite(dst, len);
        }
    }
}

pub fn jit_memory_fill(ctx: *JitContext, dst: u32, val: u32, len: u32) callconv(.c) void {
    if (@as(u64, dst) + len > ctx.memory_size) {
        @import("../vm/traps.zig").zygosLongJmp(&@import("../vm/traps.zig").active_jmp_buf, 1);
    }
    if (len > 0) {
        const base = ctx.memory_base orelse return;
        const dst_ptr = base + dst;
        const byte_val = @as(u8, @intCast(val & 0xFF));
        @memset(dst_ptr[0..len], byte_val);
        if (resolveContextMemory(ctx)) |mem| {
            mem.markMemoryWrite(dst, len);
        }
    }
}

pub fn inlineComponentCall(allocator: std.mem.Allocator, caller_code: []const u8, callee_code: []const u8, target_func_idx: u32) ![]const u8 {
    var list = std.ArrayList(u8).empty;
    defer list.deinit(allocator);

    var i: usize = 0;
    while (i < caller_code.len) {
        if (caller_code[i] == 0x10) {
            var shift: u6 = 0;
            var func_idx: u32 = 0;
            var len: usize = 1;
            while (i + len < caller_code.len) {
                const byte = caller_code[i + len];
                func_idx |= @as(u32, byte & 0x7F) << @as(std.math.Log2Int(u32), @intCast(shift));
                len += 1;
                if (byte & 0x80 == 0) break;
                shift += 7;
                if (shift >= 35) return error.LEB128Overflow;
            } else {
                try list.append(allocator, caller_code[i]);
                i += 1;
                continue;
            }

            if (func_idx == target_func_idx) {
                if (callee_code.len > 1 and callee_code[callee_code.len - 1] == 0x0B) {
                    try list.appendSlice(allocator, callee_code[0 .. callee_code.len - 1]);
                } else {
                    try list.appendSlice(allocator, callee_code);
                }
                i += len;
                continue;
            }
        }
        try list.append(allocator, caller_code[i]);
        i += 1;
    }

    return try list.toOwnedSlice(allocator);
}

pub fn jit_throw_exception(ctx: *JitContext, tag_idx: u32) callconv(.c) void {
    if (ctx.try_depth > 0) {
        ctx.active_exception_tag = @intCast(tag_idx);
        ctx.exception_pending = 1;
        return;
    }
    // An exception the bridge moved into this context that no
    // catch in this frame took escapes with its object: move it
    // back to the store slot and name the trap, so the invoke that
    // receives the longjmp returns error.UncaughtException with
    // the object live, exactly as the interpreter's escape does.
    // A throw born in generated code has no object behind it and
    // keeps the trap it always had.
    if (ctx.exception_pending != 0) {
        if (ctx.transferred_exception) |box| {
            const store = ctx.store;
            if (store.active_exception) |*occupant| occupant.deinit(store.allocator);
            store.active_exception = box.*;
            store.allocator.destroy(box);
            ctx.transferred_exception = null;
            ctx.exception_pending = 0;
            @import("../vm/traps.zig").pending_trap_error = error.UncaughtException;
        }
    }
    @import("../vm/traps.zig").zygosLongJmp(&@import("../vm/traps.zig").active_jmp_buf, 1);
}

pub fn jit_tsan_check_access(jit_ctx: *JitContext, addr: u64, meta: u64) callconv(.c) void {
    const store = jit_ctx.store;
    if (store.mems.items.len == 0) return;
    const mem_slot: usize = @intCast((meta >> 56) & 0xFF);
    const store_mem_idx: usize = if (store.active_instance) |inst| blk: {
        if (mem_slot >= inst.mem_addrs.len) return;
        break :blk inst.mem_addrs[mem_slot];
    } else mem_slot;
    if (store_mem_idx >= store.mems.items.len) return;
    const mem = &store.mems.items[store_mem_idx];
    if (mem.data_race_detector) |dr| {
        const size = @as(u32, @intCast(meta & 0xFF));
        const is_write = (meta & 0x100) != 0;
        const pc = (meta >> 9) & 0x7FFFFF;
        dr.checkAccess(std.Thread.getCurrentId(), addr, size, is_write, false, @intCast(pc));
    }
}

// Raw words at the GC field helper boundary use the canonical
// reference convention (see dispatcher/value_conv.zig): a funcref
// or externref raw is the store address / id with -1 (all ones)
// for null -- address/id 0 is valid -- while heap references
// travel as the object pointer with 0 for null.
fn jitRawToValue(st: @import("../types.zig").StorageType, raw: u64) @import("../types.zig").Value {
    return switch (st) {
        .i8, .i16 => .{ .i32 = @bitCast(@as(u32, @truncate(raw))) },
        .val => |vt| switch (vt) {
            .i32 => .{ .i32 = @bitCast(@as(u32, @truncate(raw))) },
            .i64 => .{ .i64 = @bitCast(raw) },
            .f32 => .{ .f32 = @bitCast(@as(u32, @truncate(raw))) },
            .f64 => .{ .f64 = @bitCast(raw) },
            .structref => .{ .structref = if (raw == 0) null else @ptrFromInt(@as(usize, @intCast(raw))) },
            .arrayref => .{ .arrayref = if (raw == 0) null else @ptrFromInt(@as(usize, @intCast(raw))) },
            .anyref => .{ .anyref = if (raw == 0) null else @ptrFromInt(@as(usize, @intCast(raw))) },
            .eqref => .{ .eqref = if (raw == 0) null else @ptrFromInt(@as(usize, @intCast(raw))) },
            .i31ref => .{ .i31ref = @truncate(raw) },
            .contref => .{ .contref = if (raw == 0) null else @ptrFromInt(@as(usize, @intCast(raw))) },
            .funcref => .{ .funcref = if (raw == std.math.maxInt(u64)) null else @intCast(raw) },
            .externref => .{ .externref = if (raw == std.math.maxInt(u64)) null else @intCast(raw) },
            else => .{ .i64 = @bitCast(raw) },
        },
    };
}

fn jitValueToRaw(val: @import("../types.zig").Value) i64 {
    return switch (val) {
        .i32 => |v| @as(i64, @as(u32, @bitCast(v))),
        .i64 => |v| v,
        .f32 => |v| @as(i64, @as(u32, @bitCast(v))),
        .f64 => |v| @bitCast(v),
        .structref => |p| if (p) |x| @intCast(@intFromPtr(x)) else 0,
        .arrayref => |p| if (p) |x| @intCast(@intFromPtr(x)) else 0,
        .anyref => |p| if (p) |x| @intCast(@intFromPtr(x)) else 0,
        .eqref => |p| if (p) |x| @intCast(@intFromPtr(x)) else 0,
        .i31ref => |v| @as(i64, v),
        .contref => |p| if (p) |x| @intCast(@intFromPtr(x)) else 0,
        .funcref => |f| if (f) |x| @intCast(x) else -1,
        .externref => |e| if (e) |x| @intCast(x) else -1,
        else => 0,
    };
}

fn jitExtendGcField(st: @import("../types.zig").StorageType, val: @import("../types.zig").Value, sign_mode: u32) i64 {
    if (sign_mode == 0 or val != .i32) return jitValueToRaw(val);
    const signed = (sign_mode == 1);
    return switch (st) {
        .i8 => if (signed) @as(i64, @as(i8, @truncate(val.i32))) else @as(i64, val.i32 & 0xFF),
        .i16 => if (signed) @as(i64, @as(i16, @truncate(val.i32))) else @as(i64, val.i32 & 0xFFFF),
        .val => jitValueToRaw(val),
    };
}

/// A published JIT frame chain (GC Phase 3.1): the materialized view
/// of the live publication stacks that the collector walks. The chain
/// is owned by the execution, not by any single JitContext: each
/// context owns its stack segment, and a context born while another
/// is suspended links to it (JitContext.gc_chain_outer), so the
/// materialization walks the segments from the innermost context
/// outwards. Publications nest strictly (allocation helpers and the
/// interpreter bridge), so each one owns one scratch level of the
/// heap and restores the previous view on the way out.
pub const JitChainPublication = struct {
    heap: *gc_mod.GcHeap,
    prev: []const gc_mod.gc_statepoints.GcFrameSlot = &.{},
    level: usize = 0,
    active: bool = false,

    pub fn restore(self: *JitChainPublication) void {
        if (!self.active) return;
        self.heap.jit_frame_chain = self.prev;
        self.heap.jit_chain_level = self.level;
        self.active = false;
    }
};

/// Materializes the frame chain of `ctx` (plus an optional extra
/// slot, used when the innermost frame did not fit its context stack)
/// into the heap's next scratch level and publishes it as
/// heap.jit_frame_chain. When the scratch levels are exhausted the
/// previous publication is kept: the chain degrades to the frames
/// already published, never to a corrupted view.
pub fn publishJitChain(
    heap: *gc_mod.GcHeap,
    ctx: *const JitContext,
    extra: ?gc_mod.gc_statepoints.GcFrameSlot,
) JitChainPublication {
    var result: JitChainPublication = .{
        .heap = heap,
        .prev = heap.jit_frame_chain,
        .level = heap.jit_chain_level,
    };
    if (result.level >= heap.jit_chain_levels.len) return result;
    const buf = &heap.jit_chain_levels[result.level];
    var n: usize = 0;
    var cur: ?*const JitContext = ctx;
    while (cur) |c| : (cur = c.gc_chain_outer) {
        for (c.gc_frame_stack[0..c.gc_frame_depth]) |slot| {
            if (n >= buf.len) break;
            buf[n] = slot;
            n += 1;
        }
        if (n >= buf.len) break;
    }
    if (extra) |slot| {
        if (n < buf.len) {
            buf[n] = slot;
            n += 1;
        }
    }
    heap.jit_frame_chain = buf[0..n];
    heap.jit_chain_level = result.level + 1;
    result.active = true;
    return result;
}

/// Publishes the live JIT frame of the calling allocation helper to
/// the heap for the duration of the helper call (GC Phase 2). The
/// generated code stored the current statepoint id and frame pointer
/// in the JitContext mailbox right before calling the helper; begin()
/// turns them into a JitFrameState built from a CPU context and
/// installs it as the heap's active JIT frame, and end() restores the
/// previous one. A trap longjmps past end(): the stale frame may stay
/// published, but it can only over-retain (its slots are read as roots
/// once, and ids that no longer resolve are ignored), never corrupt.
/// begin() also pushes the consumed pair onto the JitContext
/// publication stack and end() pops it, symmetrically, and (since
/// GC Phase 3.1) publishes the whole frame chain of the context --
/// suspended caller frames included -- for the same duration, even
/// when this helper's own function wrote no mailbox pair.
const JitFramePublication = struct {
    heap: *gc_mod.GcHeap,
    ctx: *JitContext,
    prev: ?gc_mod.JitFrameState = null,
    active: bool = false,
    pushed: bool = false,
    chain_pub: ?JitChainPublication = null,

    fn begin(ctx: *JitContext) JitFramePublication {
        var result: JitFramePublication = .{ .heap = &ctx.store.gc_heap, .ctx = ctx };
        // Consume the mailbox pair: it belongs to this call alone, so
        // read it and zero both fields before anything else. A pair
        // left behind would be republished by a later allocation in a
        // frame whose code never writes the mailbox, against a frame
        // that may already be dead (GC Phase 3.0).
        const statepoint_id = ctx.gc_statepoint_id;
        const frame_ptr = ctx.gc_frame_ptr;
        ctx.gc_statepoint_id = 0;
        ctx.gc_frame_ptr = 0;
        var extra: ?gc_mod.gc_statepoints.GcFrameSlot = null;
        if (statepoint_id != 0 and frame_ptr != 0) {
            var cpu = jit_disp.CpuContext{};
            cpu.rbp = frame_ptr;
            // GC Phase 3.2: optimized-tier code captured the
            // register file right before the helper call; rebuild
            // the register view from the capture so this site's
            // register root locations resolve to the values live at
            // the site. The capture is consumed with the pair.
            if (ctx.gc_capture_active != 0) {
                cpu.rax = ctx.gc_reg_capture[0];
                cpu.rcx = ctx.gc_reg_capture[1];
                cpu.rdx = ctx.gc_reg_capture[2];
                cpu.rbx = ctx.gc_reg_capture[3];
                cpu.rsi = ctx.gc_reg_capture[6];
                cpu.rdi = ctx.gc_reg_capture[7];
                cpu.r8 = ctx.gc_reg_capture[8];
                cpu.r9 = ctx.gc_reg_capture[9];
                cpu.r10 = ctx.gc_reg_capture[10];
                cpu.r11 = ctx.gc_reg_capture[11];
                cpu.r12 = ctx.gc_reg_capture[12];
                cpu.r13 = ctx.gc_reg_capture[13];
                cpu.r14 = ctx.gc_reg_capture[14];
                cpu.r15 = ctx.gc_reg_capture[15];
                ctx.gc_capture_active = 0;
            }
            var frame = gc_mod.JitFrameState.fromCpuContext(0, &cpu, 0, 0);
            frame.statepoint_id = statepoint_id;
            result.prev = result.heap.jit_active_frame;
            result.heap.jit_active_frame = frame;
            result.active = true;
            result.pushed = ctx.pushGcFrame(statepoint_id, frame_ptr);
            // The publication stack was full: carry the frame as an
            // extra chain slot so the chain still includes it.
            if (!result.pushed) {
                extra = .{ .statepoint_id = statepoint_id, .frame_ptr = frame_ptr };
            }
        } else if (ctx.gc_capture_active != 0) {
            // A capture with no mailbox pair cannot be paired with
            // a frame; drop it rather than letting a later
            // publication read stale registers against a dead frame.
            ctx.gc_capture_active = 0;
        }
        if (ctx.gc_frame_depth > 0 or extra != null) {
            result.chain_pub = publishJitChain(result.heap, ctx, extra);
        }
        return result;
    }

    fn end(self: *JitFramePublication) void {
        if (self.chain_pub) |*chain_pub| {
            chain_pub.restore();
            self.chain_pub = null;
        }
        if (self.active) {
            self.heap.jit_active_frame = self.prev;
            self.active = false;
        }
        if (self.pushed) {
            _ = self.ctx.popGcFrame();
            self.pushed = false;
        }
    }
};

fn gcStructNewImpl(ctx: *JitContext, type_meta: u64, f0: u64, f1: u64, use_extra: bool) i64 {
    const types = @import("../types.zig");
    const store = ctx.store;
    var frame_pub = JitFramePublication.begin(ctx);
    defer frame_pub.end();
    store.gc_heap.safepointPoll();
    const instance = store.active_instance orelse traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const type_idx: u32 = @truncate(type_meta);
    const flags: u32 = @truncate(type_meta >> 32);
    if (type_idx >= instance.types.len) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const s_type = switch (instance.types[type_idx].def) {
        .struct_type => |s| s,
        else => traps.zygosLongJmp(&traps.active_jmp_buf, 1),
    };
    const is_default = (flags & 0x80000000) != 0;
    const vm = @import("../vm.zig");
    var stack_buf: [16]types.Value = undefined;
    const fields = if (s_type.fields.len <= stack_buf.len)
        stack_buf[0..s_type.fields.len]
    else
        store.allocator.alloc(types.Value, s_type.fields.len) catch traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    defer if (s_type.fields.len > stack_buf.len) store.allocator.free(fields);

    if (is_default) {
        for (fields, 0..) |*fld, idx| {
            fld.* = switch (s_type.fields[idx].storage) {
                .val => |vt| vm.defaultValue(vt),
                .i8, .i16 => .{ .i32 = 0 },
            };
        }
    } else {
        if (s_type.fields.len >= 1) fields[0] = jitRawToValue(s_type.fields[0].storage, f0);
        if (s_type.fields.len >= 2) fields[1] = jitRawToValue(s_type.fields[1].storage, f1);
        if (s_type.fields.len > 2) {
            const extra_bound = if (use_extra) @min(s_type.fields.len, ctx.extra_call_args.len) else 2;
            for (2..extra_bound) |idx| {
                const raw: u64 = @bitCast(ctx.extra_call_args[idx]);
                fields[idx] = jitRawToValue(s_type.fields[idx].storage, raw);
            }
            for (extra_bound..s_type.fields.len) |idx| {
                fields[idx] = switch (s_type.fields[idx].storage) {
                    .val => |vt| vm.defaultValue(vt),
                    .i8, .i16 => .{ .i32 = 0 },
                };
            }
        }
    }
    const obj_id = store.gc_heap.allocStruct(type_idx, fields) catch traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    return @intCast(obj_id);
}

pub fn jit_gc_struct_new(ctx: *JitContext, type_meta: u64, f0: u64, f1: u64) callconv(.c) i64 {
    return gcStructNewImpl(ctx, type_meta, f0, f1, false);
}

pub fn jit_gc_struct_new_many(ctx: *JitContext, type_meta: u64, f0: u64, f1: u64) callconv(.c) i64 {
    return gcStructNewImpl(ctx, type_meta, f0, f1, true);
}

pub fn jit_gc_struct_get(ctx: *JitContext, meta: u64, obj_id_raw: i64) callconv(.c) i64 {
    if (obj_id_raw <= 0) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const store = ctx.store;
    const instance = store.active_instance orelse traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const field_idx: u32 = @truncate(meta);
    const high: u32 = @truncate(meta >> 32);
    const type_idx: u32 = high & 0x3FFFFFFF;
    const sign_mode: u32 = high >> 30;
    if (type_idx >= instance.types.len) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const s_type = switch (instance.types[type_idx].def) {
        .struct_type => |s| s,
        else => traps.zygosLongJmp(&traps.active_jmp_buf, 1),
    };
    if (field_idx >= s_type.fields.len) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const obj_id: usize = @intCast(obj_id_raw);
    const item = store.gc_heap.getStruct(obj_id) catch traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    if (!cast_check.isGcTypeMatch(instance, item.type_idx, type_idx)) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    if (field_idx >= item.fields.len) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    return jitExtendGcField(s_type.fields[field_idx].storage, item.fields[field_idx], sign_mode);
}

pub fn jit_gc_struct_set(ctx: *JitContext, meta: u64, obj_id_raw: i64, val_raw: u64) callconv(.c) usize {
    if (obj_id_raw <= 0) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const store = ctx.store;
    const instance = store.active_instance orelse traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const field_idx: u32 = @truncate(meta);
    const type_idx: u32 = @truncate(meta >> 32);
    if (type_idx >= instance.types.len) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const s_type = switch (instance.types[type_idx].def) {
        .struct_type => |s| s,
        else => traps.zygosLongJmp(&traps.active_jmp_buf, 1),
    };
    if (field_idx >= s_type.fields.len) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const obj_id: usize = @intCast(obj_id_raw);
    const item = store.gc_heap.getStruct(obj_id) catch traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    if (!cast_check.isGcTypeMatch(instance, item.type_idx, type_idx)) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    if (field_idx >= item.fields.len) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const val = jitRawToValue(s_type.fields[field_idx].storage, val_raw);
    item.fields[field_idx] = val;
    const seg = obj_id / 65536;
    const ent = obj_id % 65536;
    const gc_item_ptr: usize = if (seg < 1024)
        if (store.gc_heap.segments[seg]) |slice|
            if (slice[ent]) |gc_item| @intFromPtr(gc_item) else 0
        else
            0
    else
        0;
    if (store.gc_heap.getRefId(val)) |target_id| {
        store.gc_heap.writeBarrier(obj_id, target_id);
    }
    if (gc_item_ptr != 0) {
        if (card_table.getGlobalCardTable()) |ct| {
            ct.markDirty(gc_item_ptr);
        }
    }
    return gc_item_ptr;
}

pub fn jit_gc_array_new(ctx: *JitContext, meta: u64, init_raw: u64, len_raw: u32) callconv(.c) i64 {
    const store = ctx.store;
    var frame_pub = JitFramePublication.begin(ctx);
    defer frame_pub.end();
    store.gc_heap.safepointPoll();
    const instance = store.active_instance orelse traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const type_idx: u32 = @truncate(meta);
    const is_default = (meta >> 32) != 0;
    if (type_idx >= instance.types.len) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const a_type = switch (instance.types[type_idx].def) {
        .array => |a| a,
        else => traps.zygosLongJmp(&traps.active_jmp_buf, 1),
    };
    if (len_raw > 10_000_000) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const types = @import("../types.zig");
    const vm = @import("../vm.zig");
    const init_val: types.Value = if (is_default) switch (a_type.element.storage) {
        .val => |vt| vm.defaultValue(vt),
        .i8, .i16 => .{ .i32 = 0 },
    } else jitRawToValue(a_type.element.storage, init_raw);
    const obj_id = store.gc_heap.allocArray(type_idx, len_raw, init_val) catch traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    return @intCast(obj_id);
}

pub fn jit_gc_array_get(ctx: *JitContext, meta: u64, obj_id_raw: i64, idx_raw: u32) callconv(.c) i64 {
    if (obj_id_raw <= 0) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const store = ctx.store;
    const instance = store.active_instance orelse traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const type_idx: u32 = @truncate(meta);
    const sign_mode: u32 = @truncate(meta >> 32);
    if (type_idx >= instance.types.len) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const a_type = switch (instance.types[type_idx].def) {
        .array => |a| a,
        else => traps.zygosLongJmp(&traps.active_jmp_buf, 1),
    };
    const obj_id: usize = @intCast(obj_id_raw);
    const elems = store.gc_heap.getArray(obj_id) catch traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const seg = obj_id / 65536;
    const ent = obj_id % 65536;
    if (seg >= 1024) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const slice = store.gc_heap.segments[seg] orelse traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const gc_item = slice[ent] orelse traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    if (!cast_check.isGcTypeMatch(instance, gc_item.object.array.type_idx, type_idx)) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    if (idx_raw >= elems.len) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    return jitExtendGcField(a_type.element.storage, elems[idx_raw], sign_mode);
}

pub fn jit_gc_array_set(ctx: *JitContext, type_idx: u32, obj_id_raw: i64, idx_raw: u32, val_raw: u64) callconv(.c) usize {
    if (obj_id_raw <= 0) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const store = ctx.store;
    const instance = store.active_instance orelse traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    if (type_idx >= instance.types.len) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const a_type = switch (instance.types[type_idx].def) {
        .array => |a| a,
        else => traps.zygosLongJmp(&traps.active_jmp_buf, 1),
    };
    const obj_id: usize = @intCast(obj_id_raw);
    const elems = store.gc_heap.getArray(obj_id) catch traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const seg = obj_id / 65536;
    const ent = obj_id % 65536;
    if (seg >= 1024) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const slice = store.gc_heap.segments[seg] orelse traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const gc_item = slice[ent] orelse traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    if (!cast_check.isGcTypeMatch(instance, gc_item.object.array.type_idx, type_idx)) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    if (idx_raw >= elems.len) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const val = jitRawToValue(a_type.element.storage, val_raw);
    elems[idx_raw] = val;
    if (store.gc_heap.getRefId(val)) |target_id| {
        store.gc_heap.writeBarrier(obj_id, target_id);
    }
    const gc_item_ptr = @intFromPtr(gc_item);
    if (card_table.getGlobalCardTable()) |ct| {
        ct.markDirty(gc_item_ptr);
    }
    return gc_item_ptr;
}

pub fn jit_gc_array_len(ctx: *JitContext, obj_id_raw: i64) callconv(.c) i32 {
    if (obj_id_raw <= 0) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const store = ctx.store;
    const obj_id: usize = @intCast(obj_id_raw);
    const elems = store.gc_heap.getArray(obj_id) catch traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    return @bitCast(@as(u32, @intCast(elems.len)));
}

// ---------------------------------------------------------------------------
// Wasm globals (global.get / global.set) for the native JIT tiers.
// Resolution mirrors the interpreter (src/vm/instructions/variable.zig):
// the module-local index goes through the active instance's global_addrs
// into store.globals. Values cross the helper boundary as raw 64-bit words
// using the same conventions as the GC field helpers above; v128 globals
// never reach these helpers (selection leaves them on the deopt path,
// since a v128 does not fit in one raw word). The shared convention
// is the canonical one (dispatcher/value_conv.zig): a funcref or
// externref raw is the address/id with -1 for null (0 is a valid
// address/id); heap references are pointers with 0 for null.
// ---------------------------------------------------------------------------

fn globalValueToRaw(val: @import("../types.zig").Value) i64 {
    return switch (val) {
        .i32 => |v| @as(i64, @as(u32, @bitCast(v))),
        .i64 => |v| v,
        .f32 => |v| @as(i64, @as(u32, @bitCast(v))),
        .f64 => |v| @bitCast(v),
        .v128 => |v| @bitCast(@as(u64, @truncate(v))),
        .funcref => |f| if (f) |x| @intCast(x) else -1,
        .externref => |e| if (e) |x| @intCast(x) else -1,
        .anyref => |p| if (p) |x| @intCast(@intFromPtr(x)) else 0,
        .eqref => |p| if (p) |x| @intCast(@intFromPtr(x)) else 0,
        .i31ref => |v| @as(i64, v),
        .structref => |p| if (p) |x| @intCast(@intFromPtr(x)) else 0,
        .arrayref => |p| if (p) |x| @intCast(@intFromPtr(x)) else 0,
        .contref => |p| if (p) |x| @intCast(@intFromPtr(x)) else 0,
    };
}

fn globalRawToValue(val_type: @import("../types.zig").ValType, raw: u64) @import("../types.zig").Value {
    return switch (val_type) {
        .i32 => .{ .i32 = @bitCast(@as(u32, @truncate(raw))) },
        .i64 => .{ .i64 = @bitCast(raw) },
        .f32 => .{ .f32 = @bitCast(@as(u32, @truncate(raw))) },
        .f64 => .{ .f64 = @bitCast(raw) },
        .v128 => .{ .v128 = @as(u128, raw) },
        .funcref => .{ .funcref = if (raw == std.math.maxInt(u64)) null else @as(u32, @truncate(raw)) },
        .externref => .{ .externref = if (raw == std.math.maxInt(u64)) null else @as(u32, @truncate(raw)) },
        .anyref => .{ .anyref = if (raw == 0) null else @ptrFromInt(@as(usize, @truncate(raw))) },
        .eqref => .{ .eqref = if (raw == 0) null else @ptrFromInt(@as(usize, @truncate(raw))) },
        .i31ref => .{ .i31ref = @truncate(raw) },
        .structref => .{ .structref = if (raw == 0) null else @ptrFromInt(@as(usize, @truncate(raw))) },
        .arrayref => .{ .arrayref = if (raw == 0) null else @ptrFromInt(@as(usize, @truncate(raw))) },
        .contref => .{ .contref = if (raw == 0) null else @ptrFromInt(@as(usize, @truncate(raw))) },
    };
}

fn resolveGlobalInstance(ctx: *JitContext, global_idx: u32) *@import("../vm.zig").GlobalInstance {
    const store = ctx.store;
    const instance = store.active_instance orelse traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    if (global_idx >= instance.global_addrs.len) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const global_addr = instance.global_addrs[global_idx];
    if (global_addr >= store.globals.items.len) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    return &store.globals.items[global_addr];
}

pub fn jit_global_get(ctx: *JitContext, global_idx: u32) callconv(.c) i64 {
    const global_inst = resolveGlobalInstance(ctx, global_idx);
    return globalValueToRaw(global_inst.value);
}

pub fn jit_global_set(ctx: *JitContext, global_idx: u32, raw: u64) callconv(.c) void {
    const global_inst = resolveGlobalInstance(ctx, global_idx);
    if (!global_inst.mutable) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    global_inst.value = globalRawToValue(global_inst.value.getType(), raw);
}

/// Guest TLS base for the calling thread (thread.tls_base, 0xFE 0x51):
/// the block the thread manager registered for this thread on the
/// active instance, or the static base when the calling thread owns no
/// block (the main context). The calling thread is identified through
/// the interpreter running on this OS thread, the same channel the
/// interpreter's own tls_base arm reads its thread id from; with no
/// interpreter on the thread the read is the main context's. Mirrors
/// the interpreter arm in vm/instructions/atomic.zig.
pub fn jit_tls_base(ctx: *JitContext) callconv(.c) u64 {
    const store = ctx.store;
    const instance = store.active_instance orelse traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    const interp_mod = @import("../vm/interpreter.zig");
    const tid: i32 = if (interp_mod.active_interpreter) |interp| interp.thread_id else 0;
    return store.thread_manager.tlsBaseFor(tid, instance) orelse
        @import("../vm/guest_tls.zig").staticBase(store, instance);
}

/// Materializes the funcref for `ref.func`: the store address of the
/// function at `func_idx` in the active instance, in the same raw i64
/// representation the call_ref path consumes (store address, with -1
/// reserved for the null funcref; a defined function's address is
/// always >= 0). Mirrors the interpreter's ref.func arm.
pub fn jit_ref_func(ctx: *JitContext, func_idx: u32) callconv(.c) i64 {
    const store = ctx.store;
    const instance = store.active_instance orelse traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    if (func_idx >= instance.func_addrs.len) traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    return @intCast(instance.func_addrs[func_idx]);
}

/// Null check behind ref.as_non_null: returns `raw` unchanged, or
/// traps with NullPointerDereference when `raw` equals the class
/// sentinel (-1 for funcref/externref, 0 for heap references), the
/// canonical raw convention of value_conv.zig. The sentinel
/// travels with the instruction because the helper serves every
/// reference class.
pub fn jit_ref_as_non_null(ctx: *JitContext, raw: i64, sentinel: i64) callconv(.c) i64 {
    _ = ctx;
    if (raw == sentinel) {
        traps.pending_trap_error = error.NullPointerDereference;
        traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    }
    return raw;
}

/// The cast classification behind ref.test / ref.cast lives in
/// cast_check.zig (jitCheckHeapCast); these are its entry points.
pub fn jit_gc_ref_test(ctx: *JitContext, meta: u64, ref_raw: i64) callconv(.c) i32 {
    return if (cast_check.jitCheckHeapCast(ctx, meta, ref_raw)) 1 else 0;
}

pub fn jit_gc_ref_cast(ctx: *JitContext, meta: u64, ref_raw: i64) callconv(.c) i64 {
    if (!cast_check.jitCheckHeapCast(ctx, meta, ref_raw)) {
        traps.zygosLongJmp(&traps.active_jmp_buf, 1);
    }
    return ref_raw;
}

pub fn jit_gc_safepoint_poll(ctx: *JitContext) callconv(.c) void {
    ctx.store.gc_heap.safepointPoll();
}
