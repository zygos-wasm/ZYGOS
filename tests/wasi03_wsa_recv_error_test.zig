//! wasi03_wsa_recv_error_test.zig - Windows recv error taxonomy tests
//!
//! The Windows branch of readRawStatus used to collapse every recv
//! failure other than WSAEWOULDBLOCK into error.Unsupported and discard
//! the code, while the POSIX branch propagates the specific error
//! std.posix.read returns. These tests pin the mapping that keeps both
//! branches reporting the same condition under the same name. The
//! mapping tests run on every platform; the loopback tests exercise
//! the live Windows branch and skip elsewhere.

const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const testing = std.testing;
const os = zygos.async_net.os;
const AsyncSocket = zygos.async_net.AsyncSocket;
const ReadStatus = AsyncSocket.ReadStatus;

test "wsa recv errors with a named POSIX counterpart keep that name" {
    try testing.expectEqual(error.ConnectionResetByPeer, os.recvErrorFromWsa(10054));
    try testing.expectEqual(error.SystemResources, os.recvErrorFromWsa(10055));
    try testing.expectEqual(error.SocketUnconnected, os.recvErrorFromWsa(10057));
}

test "wsa recv errors without a named POSIX counterpart fall back to Unexpected" {
    // WSAECONNABORTED, WSAENETRESET and WSAESHUTDOWN: the POSIX errnos
    // for the same conditions (ECONNABORTED, ENETRESET, ESHUTDOWN) are
    // not named by std.posix.read either and take its catch-all, so
    // the fallback here is the POSIX behavior, not a collapse.
    try testing.expectEqual(error.Unexpected, os.recvErrorFromWsa(10053));
    try testing.expectEqual(error.Unexpected, os.recvErrorFromWsa(10052));
    try testing.expectEqual(error.Unexpected, os.recvErrorFromWsa(10058));
    try testing.expectEqual(error.Unexpected, os.recvErrorFromWsa(10022));
    try testing.expectEqual(error.Unexpected, os.recvErrorFromWsa(9999));
}

test "wsa codes the caller resolves first carry no name in the mapping" {
    // readRawStatus resolves WSAEINTR (retry), WSAEWOULDBLOCK and
    // WSAETIMEDOUT (would_block) before consulting recvErrorFromWsa,
    // so the mapping itself must not claim a name for them.
    try testing.expectEqual(error.Unexpected, os.recvErrorFromWsa(10004));
    try testing.expectEqual(error.Unexpected, os.recvErrorFromWsa(10035));
    try testing.expectEqual(error.Unexpected, os.recvErrorFromWsa(10060));
}

const ServerMode = enum { silent, reset, close };

test "windows recv with an armed timeout and no data reads as would_block" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const status = try loopbackRead(.silent, 200);
    try testing.expectEqual(@as(ReadStatus, .would_block), status);
}

test "windows recv from a reset peer fails with ConnectionResetByPeer" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try testing.expectError(error.ConnectionResetByPeer, loopbackRead(.reset, 5000));
}

test "windows recv after a graceful peer close reads as eof" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const status = try loopbackRead(.close, 5000);
    try testing.expectEqual(@as(ReadStatus, .eof), status);
}

fn loopbackRead(mode: ServerMode, timeout_ms: u32) !ReadStatus {
    if (comptime builtin.os.tag == .windows) {
        return loopbackReadWindows(mode, timeout_ms);
    } else {
        return error.SkipZigTest;
    }
}

fn loopbackReadWindows(mode: ServerMode, timeout_ms: u32) !ReadStatus {
    const win = struct {
        extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;

        fn serve(listener: *AsyncSocket, how: ServerMode, arm_failed: *std.atomic.Value(bool)) void {
            var conn: ?*AsyncSocket = null;
            var waited_ms: u32 = 0;
            while (waited_ms < 5000) : (waited_ms += 5) {
                conn = listener.accept() catch null;
                if (conn != null) break;
                Sleep(5);
            }
            const accepted = conn orelse return;
            defer accepted.deinit();
            switch (how) {
                .silent => Sleep(2000),
                .reset => {
                    // SO_LINGER with a zero interval makes the close
                    // abortive, so the stack answers with RST, not
                    // FIN. With the abortive close armed, the only
                    // outcome the blocking client read can produce
                    // is the reset error: EOF would need a FIN the
                    // abortive close never sends, and would_block
                    // would need the reset to never arrive. If the
                    // option cannot be set, the close is graceful
                    // instead and the scenario is a different one,
                    // so the failure is recorded for the caller
                    // instead of being swallowed.
                    const linger = [4]u8{ 1, 0, 0, 0 };
                    accepted.setSocketOption(os.SOL_SOCKET, 0x0080, &linger) catch {
                        arm_failed.store(true, .release);
                    };
                },
                .close => {},
            }
        }
    };

    const allocator = testing.allocator;

    const listener = try AsyncSocket.init(allocator, .tcp);
    defer listener.deinit();
    try listener.bind("127.0.0.1", 0);
    try listener.listen(8);

    var addr: os.sockaddr_in_win = undefined;
    var addr_len: i32 = @sizeOf(os.sockaddr_in_win);
    if (os.win32_sockets.getsockname(listener.fd, @ptrCast(&addr), &addr_len) != 0) {
        return error.GetSockNameFailed;
    }
    const port = std.mem.bigToNative(u16, addr.sin_port);

    var arm_failed = std.atomic.Value(bool).init(false);
    const thread = try std.Thread.spawn(.{}, win.serve, .{ listener, mode, &arm_failed });
    defer thread.join();

    const client = try AsyncSocket.init(allocator, .tcp);
    defer client.deinit();
    try client.connect("127.0.0.1", port);
    try client.setBlocking(true);
    try client.setTimeouts(timeout_ms);
    var buf: [64]u8 = undefined;
    const status = client.readRawStatus(&buf);
    // The server records an arming failure before it closes the
    // socket, and the read above completes only after that close
    // (or after the timeout), so the flag is settled by now. A
    // staging failure is reported as itself, not as whatever the
    // unarmed scenario happened to read as.
    if (arm_failed.load(.acquire)) return error.LoopbackSetupFailed;
    return status;
}
