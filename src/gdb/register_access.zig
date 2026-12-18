//! gdb/register_access.zig - RSP register and memory access commands
//! (g, G, m, M) for the GDB server. Extracted from server.zig, whose
//! size ceiling the hardware arming unit reached; the handlers are the
//! ones the command loop always dispatched to, unchanged.
const std = @import("std");
const vm = @import("../vm.zig");
const types = @import("../types.zig");
const server = @import("server.zig");
const transport = @import("transport.zig");
const native_breakpoints = @import("native_breakpoints.zig");

const GdbState = server.GdbState;
const SocketHandle = transport.SocketHandle;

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
    var reg_data: [1024]u8 = undefined;
    var h_pos: usize = 0;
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
    for (regs) |r| {
        for (std.mem.asBytes(&r)) |b| {
            const bh = std.fmt.bufPrint(reg_data[h_pos..], "{x:0>2}", .{b}) catch break;
            h_pos += bh.len;
        }
    }
    gdb_state.sendPacketRaw(fd, reg_data[0..h_pos]);
}

pub fn handleWriteRegisters(gdb_state: *GdbState, fd: SocketHandle, hex_data: []const u8) void {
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
