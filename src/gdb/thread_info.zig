//! gdb/thread_info.zig - RSP thread queries (qfThreadInfo, H, T) for the
//! GDB server.
const std = @import("std");
const server = @import("server.zig");
const transport = @import("transport.zig");

const GdbState = server.GdbState;
const SocketHandle = transport.SocketHandle;

pub fn handleThreadInfoQuery(gdb_state: *GdbState, fd: SocketHandle) void {
    var buf: [512]u8 = undefined;
    buf[0] = 'm';
    var pos: usize = 1;
    var wrote_any = false;
    if (gdb_state.store) |st| {
        st.thread_manager.lock();
        defer st.thread_manager.unlock();
        if (st.thread_manager.active_threads) |*map| {
            var it = map.keyIterator();
            while (it.next()) |tid_ptr| {
                if (tid_ptr.* <= 0) continue;
                const prefix: []const u8 = if (wrote_any) "," else "";
                const slice = std.fmt.bufPrint(buf[pos..], "{s}{x}", .{ prefix, @as(u32, @intCast(tid_ptr.*)) }) catch break;
                pos += slice.len;
                wrote_any = true;
            }
        }
    }
    gdb_state.sendPacketRaw(fd, if (wrote_any) buf[0..pos] else "m1");
}

pub fn isThreadValid(gdb_state: *GdbState, tid_hex: []const u8) bool {
    if (tid_hex.len == 0) return false;
    if (std.mem.eql(u8, tid_hex, "-1") or std.mem.eql(u8, tid_hex, "0")) return true;
    const tid = std.fmt.parseInt(i32, tid_hex, 16) catch return false;
    if (tid == 1) return true;
    if (gdb_state.store) |st| {
        st.thread_manager.lock();
        defer st.thread_manager.unlock();
        if (st.thread_manager.active_threads) |map| return map.contains(tid);
    }
    return false;
}
