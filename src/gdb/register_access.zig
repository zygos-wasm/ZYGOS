//! gdb/register_access.zig - RSP register and memory access commands
//! (g, G, m, M) for the GDB server. Extracted from server.zig, whose
//! size ceiling the hardware arming unit reached; the handlers are the
//! ones the command loop always dispatched to, unchanged.
//!
//! The register file has two layouts. Internally it is 20 u64 slots
//! (native_snapshot.zig): [0] instruction pointer, [1] stack pointer,
//! [2] frame pointer, [3..16] general registers in architectural
//! order, [16] the instruction pointer again, [17] r15 on x86_64
//! (x30 on aarch64), [18] flags, [19] zero; over a paused interpreter
//! the slots carry the interpreter's pc, operand-stack depth, frame
//! depth and locals instead. On x86_64 the wire layout is the
//! canonical one of the target description the server serves (see
//! target_description.zig and tools/gdb-e2e/target.xml), because a
//! client reading the internal order under the canonical names --
//! the only names a description-less client can assume -- gets every
//! register past the program counter rotated onto another register's
//! value, with no error anywhere. Register groups the internal file
//! does not carry (segments, x87, SSE) are reported unavailable
//! ('xx') rather than fabricated. Other architectures keep answering
//! in the internal layout.
const std = @import("std");
const builtin = @import("builtin");
const vm = @import("../vm.zig");
const types = @import("../types.zig");
const server = @import("server.zig");
const transport = @import("transport.zig");
const native_breakpoints = @import("native_breakpoints.zig");

const GdbState = server.GdbState;
const SocketHandle = transport.SocketHandle;

pub const canonical_layout = builtin.cpu.arch == .x86_64;

/// Longest 'G' payload, in hex chars, the command loop admits: the
/// canonical image on x86_64, the internal 20 slots elsewhere.
pub const max_g_hex_len: usize = if (canonical_layout) 1120 else 20 * 16;

/// One canonical field: which internal slot feeds it, at which byte
/// offset in the 560-byte image, over how many bytes. The order is
/// the canonical x86-64 description's; the internal order differs
/// (it runs rax, rcx, rdx, rbx, rsi, rdi in slots 3..8 where the
/// canonical order is rax, rbx, rcx, rdx, rsi, rdi, keeps the frame
/// pointer in slot 2 where the canonical rsp sits in slot 1's place,
/// and parks r15 in slot 17 past the rip mirror in slot 16), which
/// is exactly the rotation a canonical reader used to see.
const CanonField = struct { slot: usize, offset: usize, size: usize };
const canon_fields = [_]CanonField{
    .{ .slot = 3, .offset = 0, .size = 8 }, // rax
    .{ .slot = 6, .offset = 8, .size = 8 }, // rbx
    .{ .slot = 4, .offset = 16, .size = 8 }, // rcx
    .{ .slot = 5, .offset = 24, .size = 8 }, // rdx
    .{ .slot = 7, .offset = 32, .size = 8 }, // rsi
    .{ .slot = 8, .offset = 40, .size = 8 }, // rdi
    .{ .slot = 2, .offset = 48, .size = 8 }, // rbp
    .{ .slot = 1, .offset = 56, .size = 8 }, // rsp
    .{ .slot = 9, .offset = 64, .size = 8 }, // r8
    .{ .slot = 10, .offset = 72, .size = 8 }, // r9
    .{ .slot = 11, .offset = 80, .size = 8 }, // r10
    .{ .slot = 12, .offset = 88, .size = 8 }, // r11
    .{ .slot = 13, .offset = 96, .size = 8 }, // r12
    .{ .slot = 14, .offset = 104, .size = 8 }, // r13
    .{ .slot = 15, .offset = 112, .size = 8 }, // r14
    .{ .slot = 17, .offset = 120, .size = 8 }, // r15
    .{ .slot = 16, .offset = 128, .size = 8 }, // rip
    .{ .slot = 18, .offset = 136, .size = 4 }, // eflags, low half
};
pub const canon_image_len = 560;

fn parseHexNibble(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

fn parseHexByte(s: []const u8) ?u8 {
    if (s.len < 2) return null;
    return ((parseHexNibble(s[0]) orelse return null) << 4) | (parseHexNibble(s[1]) orelse return null);
}

fn valueToU64(loc: types.Value) u64 {
    return switch (loc) {
        .i32 => |v| @intCast(@as(u32, @bitCast(v))),
        .i64 => |v| @bitCast(v),
        .f32 => |v| @intCast(@as(u32, @bitCast(v))),
        .f64 => |v| @bitCast(v),
        .v128 => |v| @intCast(v & 0xFFFFFFFFFFFFFFFF),
        .funcref, .externref => |v| v orelse 0,
        .anyref, .eqref, .structref, .arrayref => |v| if (v) |p| @intFromPtr(p) else 0,
        .contref => |v| if (v) |p| @intFromPtr(p) else 0,
        .i31ref => |v| v,
    };
}

fn writeU64ToValue(loc: *types.Value, raw: u64) void {
    switch (loc.*) {
        .i32 => loc.* = .{ .i32 = @bitCast(@as(u32, @truncate(raw))) },
        .i64 => loc.* = .{ .i64 = @bitCast(raw) },
        .f32 => loc.* = .{ .f32 = @bitCast(@as(u32, @truncate(raw))) },
        .f64 => loc.* = .{ .f64 = @bitCast(raw) },
        .i31ref => loc.* = .{ .i31ref = @truncate(raw) },
        else => {},
    }
}

fn decodeHexBytes(hex: []const u8, out: []u8) bool {
    if (hex.len != out.len * 2) return false;
    for (out, 0..) |*dst, i| dst.* = parseHexByte(hex[i * 2 .. i * 2 + 2]) orelse return false;
    return true;
}

pub fn handleReadRegisters(gdb_state: *GdbState, fd: SocketHandle) void {
    gdb_state.mutex.lock();
    var regs: [20]u64 = gdb_state.regs_cache;
    const has_jit_snap = gdb_state.jit_reg_snapshot != null;
    if (gdb_state.jit_reg_snapshot) |snap| @memcpy(regs[0..@min(snap.len, regs.len)], snap[0..@min(snap.len, regs.len)]);
    gdb_state.mutex.unlock();

    const pc = gdb_state.current_pc.load(.acquire);
    if (!has_jit_snap) {
        regs[0] = pc;
        regs[16] = pc;
    } else if (pc != 0) regs[16] = pc;
    if (gdb_state.acquireActiveInterp()) |interp| {
        defer gdb_state.releaseActiveInterp();
        regs[0] = pc;
        regs[16] = pc;
        regs[1] = interp.stack.values.items.len;
        regs[2] = interp.frame_stack.frames.items.len;
        if (interp.frame_stack.frames.items.len > 0) {
            const fr = interp.frame_stack.frames.items[interp.frame_stack.frames.items.len - 1];
            for (fr.locals, 0..) |loc, idx| {
                if (idx + 3 >= 16) break;
                regs[idx + 3] = valueToU64(loc);
            }
        }
    }
    if (comptime canonical_layout) {
        sendCanonicalRegisters(gdb_state, fd, &regs);
    } else {
        var reg_data: [1024]u8 = undefined;
        var h_pos: usize = 0;
        for (regs) |r| {
            for (std.mem.asBytes(&r)) |b| {
                const bh = std.fmt.bufPrint(reg_data[h_pos..], "{x:0>2}", .{b}) catch break;
                h_pos += bh.len;
            }
        }
        gdb_state.sendPacketRaw(fd, reg_data[0..h_pos]);
    }
}

/// Serializes the internal slots into the canonical image: each
/// field takes its slot's bytes, and every byte no slot feeds stays
/// unavailable, which the reply spells 'xx'.
fn sendCanonicalRegisters(gdb_state: *GdbState, fd: SocketHandle, regs: *const [20]u64) void {
    var image: [canon_image_len]?u8 = @splat(null);
    for (canon_fields) |f| {
        const v = regs[f.slot];
        for (0..f.size) |i| {
            image[f.offset + i] = @truncate(v >> @intCast(i * 8));
        }
    }
    var hex: [canon_image_len * 2]u8 = undefined;
    for (image, 0..) |b, i| {
        if (b) |v| {
            _ = std.fmt.bufPrint(hex[i * 2 ..], "{x:0>2}", .{v}) catch unreachable;
        } else {
            hex[i * 2] = 'x';
            hex[i * 2 + 1] = 'x';
        }
    }
    gdb_state.sendPacketRaw(fd, &hex);
}

pub fn handleWriteRegisters(gdb_state: *GdbState, fd: SocketHandle, hex_data: []const u8) void {
    if (comptime canonical_layout) return handleWriteRegistersCanonical(gdb_state, fd, hex_data);
    if (hex_data.len == 0 or hex_data.len % 16 != 0 or hex_data.len > 20 * 16) return gdb_state.sendErr(fd);
    const reg_count = hex_data.len / 16;
    var decoded: [20]u64 = @splat(0);
    for (0..reg_count) |r_idx| {
        var bytes: [8]u8 = undefined;
        if (!decodeHexBytes(hex_data[r_idx * 16 .. (r_idx + 1) * 16], &bytes)) return gdb_state.sendErr(fd);
        decoded[r_idx] = std.mem.readInt(u64, &bytes, .little);
    }
    const old_pc = gdb_state.current_pc.load(.acquire);
    const new_pc = if (reg_count > 16 and decoded[16] != old_pc) decoded[16] else decoded[0];
    gdb_state.mutex.lock();
    for (0..reg_count) |i| gdb_state.regs_cache[i] = decoded[i];
    gdb_state.regs_cache[0] = new_pc;
    gdb_state.regs_cache[16] = new_pc;
    if (gdb_state.jit_reg_snapshot) |snap| {
        const n = @min(reg_count, snap.len);
        @memcpy(snap[0..n], decoded[0..n]);
        if (snap.len > 16) snap[16] = new_pc;
    }
    gdb_state.mutex.unlock();
    gdb_state.current_pc.store(new_pc, .release);
    if (gdb_state.acquireActiveInterp()) |interp| {
        defer gdb_state.releaseActiveInterp();
        if (std.math.cast(usize, new_pc)) |pc_usize| interp.current_pc = pc_usize;
        if (interp.frame_stack.frames.items.len > 0) {
            const fr = interp.frame_stack.frames.items[interp.frame_stack.frames.items.len - 1];
            for (fr.locals, 0..) |*loc, idx| {
                if (idx + 3 >= reg_count or idx + 3 >= 16) break;
                writeU64ToValue(loc, decoded[idx + 3]);
            }
        }
    }
    gdb_state.sendPacketRaw(fd, "OK");
}

/// The canonical 'G': the payload is the full 560-byte image. A
/// field written as 'xx' bytes is one the client does not provide
/// (a real client echoes back the 'xx' it read for the groups the
/// server does not carry); such a field keeps its current value
/// instead of being zeroed. The program counter follows the rip
/// field when provided, and the interpreter overlay is written back
/// only for the slots the client actually provided.
fn handleWriteRegistersCanonical(gdb_state: *GdbState, fd: SocketHandle, hex_data: []const u8) void {
    if (hex_data.len != canon_image_len * 2) return gdb_state.sendErr(fd);
    var image: [canon_image_len]?u8 = @splat(null);
    for (0..canon_image_len) |i| {
        const pair = hex_data[i * 2 .. i * 2 + 2];
        if (pair[0] == 'x' and pair[1] == 'x') continue;
        image[i] = parseHexByte(pair) orelse return gdb_state.sendErr(fd);
    }
    // Fields the client did not provide keep their current values,
    // which live in the same two places the read path merges.
    gdb_state.mutex.lock();
    var decoded: [20]u64 = gdb_state.regs_cache;
    if (gdb_state.jit_reg_snapshot) |snap| @memcpy(decoded[0..@min(snap.len, decoded.len)], snap[0..@min(snap.len, decoded.len)]);
    gdb_state.mutex.unlock();
    var provided: [20]bool = @splat(false);
    for (canon_fields) |f| {
        var v: u64 = 0;
        var complete = true;
        for (0..f.size) |i| {
            if (image[f.offset + i]) |b| {
                v |= @as(u64, b) << @intCast(i * 8);
            } else complete = false;
        }
        if (!complete) continue;
        decoded[f.slot] = if (f.size == 8) v else (decoded[f.slot] & ~@as(u64, 0xFFFF_FFFF)) | v;
        provided[f.slot] = true;
    }
    const old_pc = gdb_state.current_pc.load(.acquire);
    const new_pc = if (provided[16]) decoded[16] else old_pc;
    decoded[0] = new_pc;
    decoded[16] = new_pc;
    provided[0] = true;
    provided[16] = true;
    gdb_state.mutex.lock();
    for (0..20) |i| gdb_state.regs_cache[i] = decoded[i];
    if (gdb_state.jit_reg_snapshot) |snap| {
        const n = @min(@as(usize, 20), snap.len);
        @memcpy(snap[0..n], decoded[0..n]);
        if (snap.len > 16) snap[16] = new_pc;
    }
    gdb_state.mutex.unlock();
    gdb_state.current_pc.store(new_pc, .release);
    if (gdb_state.acquireActiveInterp()) |interp| {
        defer gdb_state.releaseActiveInterp();
        if (std.math.cast(usize, new_pc)) |pc_usize| interp.current_pc = pc_usize;
        if (interp.frame_stack.frames.items.len > 0) {
            const fr = interp.frame_stack.frames.items[interp.frame_stack.frames.items.len - 1];
            for (fr.locals, 0..) |*loc, idx| {
                if (idx + 3 >= 16) break;
                if (provided[idx + 3]) writeU64ToValue(loc, decoded[idx + 3]);
            }
        }
    }
    gdb_state.sendPacketRaw(fd, "OK");
}

fn getGuestMemSlice(interp: *vm.Interpreter, addr: u64, len: usize) ?[]u8 {
    const mem = interp.getMemory(0) catch return null;
    const a = std.math.cast(usize, addr) orelse return null;
    const end_a = std.math.add(usize, a, len) catch return null;
    return if (end_a <= mem.data.len) mem.data[a..end_a] else null;
}

pub fn handleReadMemory(gdb_state: *GdbState, fd: SocketHandle, args: []const u8) void {
    const parsed = GdbState.parsePointArgs(args) orelse return gdb_state.sendErr(fd);
    var hex_buf: [4096]u8 = undefined;
    if (parsed.len > hex_buf.len / 2) return gdb_state.sendErr(fd);
    var tmp: [2048]u8 = undefined;
    const bytes: []const u8 = blk: {
        if (native_breakpoints.readCodeBytes(gdb_state, parsed.addr, tmp[0..parsed.len])) break :blk tmp[0..parsed.len];
        const interp = gdb_state.acquireActiveInterp() orelse return gdb_state.sendErr(fd);
        defer gdb_state.releaseActiveInterp();
        const slice = getGuestMemSlice(interp, parsed.addr, parsed.len) orelse return gdb_state.sendErr(fd);
        @memcpy(tmp[0..parsed.len], slice);
        break :blk tmp[0..parsed.len];
    };
    var hp: usize = 0;
    for (bytes) |b| {
        const bh = std.fmt.bufPrint(hex_buf[hp..], "{x:0>2}", .{b}) catch return gdb_state.sendErr(fd);
        hp += bh.len;
    }
    gdb_state.sendPacketRaw(fd, hex_buf[0..hp]);
}

pub fn handleWriteMemory(gdb_state: *GdbState, fd: SocketHandle, args: []const u8) void {
    var it = std.mem.splitScalar(u8, args, ':');
    const header = it.next() orelse return gdb_state.sendErr(fd);
    const hex_bytes = it.next() orelse return gdb_state.sendErr(fd);
    if (it.next() != null) return gdb_state.sendErr(fd);
    const parsed = GdbState.parsePointArgs(header) orelse return gdb_state.sendErr(fd);
    if (parsed.len > 2048 or hex_bytes.len != parsed.len * 2) return gdb_state.sendErr(fd);
    var tmp: [2048]u8 = undefined;
    if (!decodeHexBytes(hex_bytes, tmp[0..parsed.len])) return gdb_state.sendErr(fd);
    if (native_breakpoints.writeCodeBytes(gdb_state, parsed.addr, tmp[0..parsed.len])) return gdb_state.sendPacketRaw(fd, "OK");
    {
        const interp = gdb_state.acquireActiveInterp() orelse return gdb_state.sendErr(fd);
        defer gdb_state.releaseActiveInterp();
        const slice = getGuestMemSlice(interp, parsed.addr, parsed.len) orelse return gdb_state.sendErr(fd);
        @memcpy(slice, tmp[0..parsed.len]);
    }
    gdb_state.sendPacketRaw(fd, "OK");
}
