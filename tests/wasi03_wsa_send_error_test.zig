//! wasi03_wsa_send_error_test.zig - Windows send and datagram error taxonomy tests
//!
//! The Windows branches of writeRaw, sendTo and recvFrom used to
//! collapse every failure other than WSAEWOULDBLOCK into
//! error.Unsupported and discard the code, and the overlapped submit
//! paths did the same for any failure other than WSA_IO_PENDING,
//! while the POSIX branches propagate specific errors. These tests
//! pin the mappings that keep both branches reporting the same
//! condition under the same name. The mapping functions are pure, so
//! the tests run on every platform; executing the live Windows
//! branches is the CI Windows leg's job.

const std = @import("std");
const zygos = @import("zygos");

const testing = std.testing;
const os = zygos.async_net.os;

test "wsa send errors with a named POSIX counterpart keep that name" {
    try testing.expectEqual(error.AccessDenied, os.sendErrorFromWsa(10013));
    try testing.expectEqual(error.ConnectionResetByPeer, os.sendErrorFromWsa(10054));
    try testing.expectEqual(error.MessageOversize, os.sendErrorFromWsa(10040));
    try testing.expectEqual(error.SystemResources, os.sendErrorFromWsa(10055));
    try testing.expectEqual(error.SocketUnconnected, os.sendErrorFromWsa(10057));
    try testing.expectEqual(error.SocketUnconnected, os.sendErrorFromWsa(10058));
    try testing.expectEqual(error.AddressFamilyUnsupported, os.sendErrorFromWsa(10047));
    try testing.expectEqual(error.HostUnreachable, os.sendErrorFromWsa(10065));
    try testing.expectEqual(error.NetworkUnreachable, os.sendErrorFromWsa(10051));
    try testing.expectEqual(error.NetworkDown, os.sendErrorFromWsa(10050));
}

test "wsa send errors without a named POSIX counterpart fall back to Unexpected" {
    // WSAECONNABORTED and WSAENETRESET: the standard library's send
    // path does not name the equivalent POSIX errnos either and takes
    // its catch-all, so the fallback here is that behavior, not a
    // collapse.
    try testing.expectEqual(error.Unexpected, os.sendErrorFromWsa(10053));
    try testing.expectEqual(error.Unexpected, os.sendErrorFromWsa(10052));
    try testing.expectEqual(error.Unexpected, os.sendErrorFromWsa(10022));
    try testing.expectEqual(error.Unexpected, os.sendErrorFromWsa(9999));
}

test "wsa codes the send callers resolve first carry no name in the mapping" {
    // writeRaw and sendTo resolve WSAEINTR (retry), WSAEWOULDBLOCK
    // and WSAETIMEDOUT (no progress) before consulting
    // sendErrorFromWsa, and the overlapped send submit resolves
    // WSA_IO_PENDING, so the mapping itself must not claim a name
    // for them.
    try testing.expectEqual(error.Unexpected, os.sendErrorFromWsa(10004));
    try testing.expectEqual(error.Unexpected, os.sendErrorFromWsa(10035));
    try testing.expectEqual(error.Unexpected, os.sendErrorFromWsa(10060));
}

test "wsa datagram receive errors with a named POSIX counterpart keep that name" {
    try testing.expectEqual(error.ConnectionResetByPeer, os.recvFromErrorFromWsa(10054));
    try testing.expectEqual(error.SystemResources, os.recvFromErrorFromWsa(10055));
    try testing.expectEqual(error.SocketUnconnected, os.recvFromErrorFromWsa(10057));
    try testing.expectEqual(error.SocketUnconnected, os.recvFromErrorFromWsa(10058));
    try testing.expectEqual(error.MessageOversize, os.recvFromErrorFromWsa(10040));
    try testing.expectEqual(error.NetworkDown, os.recvFromErrorFromWsa(10050));
}

test "wsa datagram receive errors without a named POSIX counterpart fall back to Unexpected" {
    try testing.expectEqual(error.Unexpected, os.recvFromErrorFromWsa(10053));
    try testing.expectEqual(error.Unexpected, os.recvFromErrorFromWsa(10052));
    try testing.expectEqual(error.Unexpected, os.recvFromErrorFromWsa(10022));
    try testing.expectEqual(error.Unexpected, os.recvFromErrorFromWsa(9999));
}

test "wsa codes the datagram receive caller resolves first carry no name in the mapping" {
    // recvFrom resolves WSAEINTR (retry), WSAEWOULDBLOCK and
    // WSAETIMEDOUT (no data) before consulting recvFromErrorFromWsa,
    // so the mapping itself must not claim a name for them.
    try testing.expectEqual(error.Unexpected, os.recvFromErrorFromWsa(10004));
    try testing.expectEqual(error.Unexpected, os.recvFromErrorFromWsa(10035));
    try testing.expectEqual(error.Unexpected, os.recvFromErrorFromWsa(10060));
}

test "no probed wsa code maps to the old collapse name" {
    // error.Unsupported was the collapse these mappings replace:
    // neither mapping may produce it for any code, named or not.
    const codes = [_]i32{ 10004, 10013, 10022, 10035, 10040, 10047, 10050, 10051, 10052, 10053, 10054, 10055, 10057, 10058, 10060, 10065, 9999 };
    for (codes) |code| {
        try testing.expect(os.sendErrorFromWsa(code) != error.Unsupported);
        try testing.expect(os.recvFromErrorFromWsa(code) != error.Unsupported);
    }
}
