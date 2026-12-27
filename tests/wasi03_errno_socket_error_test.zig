//! wasi03_errno_socket_error_test.zig - POSIX socket error taxonomy tests
//!
//! The POSIX branches of writeRaw, sendTo and recvFrom used to
//! collapse every failure other than EAGAIN into error.Unsupported
//! and discard the errno, and the connect family collapsed every
//! failure it did not resolve first into error.ConnectionRefused,
//! while the Windows branches report the same conditions under
//! specific names. These tests pin the mappings that keep both
//! branches reporting the same condition under the same name. The
//! mapping functions are pure, so the tests run on every platform;
//! executing the live branches is each platform leg's job in CI.

const std = @import("std");
const zygos = @import("zygos");

const testing = std.testing;
const os = zygos.async_net.os;
const E = std.posix.E;

test "posix send errors named by the standard send path keep that name" {
    try testing.expectEqual(error.AccessDenied, os.sendErrorFromErrno(.ACCES));
    try testing.expectEqual(error.ConnectionResetByPeer, os.sendErrorFromErrno(.CONNRESET));
    try testing.expectEqual(error.MessageOversize, os.sendErrorFromErrno(.MSGSIZE));
    try testing.expectEqual(error.SystemResources, os.sendErrorFromErrno(.NOBUFS));
    try testing.expectEqual(error.SystemResources, os.sendErrorFromErrno(.NOMEM));
    try testing.expectEqual(error.SocketUnconnected, os.sendErrorFromErrno(.PIPE));
    try testing.expectEqual(error.SocketUnconnected, os.sendErrorFromErrno(.NOTCONN));
    try testing.expectEqual(error.AddressFamilyUnsupported, os.sendErrorFromErrno(.AFNOSUPPORT));
    try testing.expectEqual(error.HostUnreachable, os.sendErrorFromErrno(.HOSTUNREACH));
    try testing.expectEqual(error.NetworkUnreachable, os.sendErrorFromErrno(.NETUNREACH));
    try testing.expectEqual(error.NetworkDown, os.sendErrorFromErrno(.NETDOWN));
    try testing.expectEqual(error.ConnectionTimedOut, os.sendErrorFromErrno(.TIMEDOUT));
    try testing.expectEqual(error.FastOpenAlreadyInProgress, os.sendErrorFromErrno(.ALREADY));
}

test "posix send errors without a name in the standard send path fall back to Unexpected" {
    // EBADF, EDESTADDRREQ, EFAULT, EINVAL, EISCONN, ENOTSOCK and
    // EOPNOTSUPP are caller bugs in that path's table and EINTR is
    // retried there; the single-shot call sites here surface all of
    // them under the fallback, which is that behavior, not a
    // collapse.
    try testing.expectEqual(error.Unexpected, os.sendErrorFromErrno(.BADF));
    try testing.expectEqual(error.Unexpected, os.sendErrorFromErrno(.DESTADDRREQ));
    try testing.expectEqual(error.Unexpected, os.sendErrorFromErrno(.FAULT));
    try testing.expectEqual(error.Unexpected, os.sendErrorFromErrno(.INVAL));
    try testing.expectEqual(error.Unexpected, os.sendErrorFromErrno(.ISCONN));
    try testing.expectEqual(error.Unexpected, os.sendErrorFromErrno(.NOTSOCK));
    try testing.expectEqual(error.Unexpected, os.sendErrorFromErrno(.OPNOTSUPP));
    try testing.expectEqual(error.Unexpected, os.sendErrorFromErrno(.INTR));
}

test "posix send errno the caller resolves first carries no name in the mapping" {
    // writeRaw and sendTo resolve EAGAIN (no progress) before
    // consulting sendErrorFromErrno, so the mapping itself must not
    // claim a name for it.
    try testing.expectEqual(error.Unexpected, os.sendErrorFromErrno(.AGAIN));
}

test "posix datagram receive errors named by the standard receive path keep that name" {
    try testing.expectEqual(error.ConnectionResetByPeer, os.recvFromErrorFromErrno(.CONNRESET));
    try testing.expectEqual(error.SystemResources, os.recvFromErrorFromErrno(.NOBUFS));
    try testing.expectEqual(error.SystemResources, os.recvFromErrorFromErrno(.NOMEM));
    try testing.expectEqual(error.SocketUnconnected, os.recvFromErrorFromErrno(.NOTCONN));
    try testing.expectEqual(error.SocketUnconnected, os.recvFromErrorFromErrno(.PIPE));
    try testing.expectEqual(error.MessageOversize, os.recvFromErrorFromErrno(.MSGSIZE));
    try testing.expectEqual(error.NetworkDown, os.recvFromErrorFromErrno(.NETDOWN));
    try testing.expectEqual(error.ConnectionTimedOut, os.recvFromErrorFromErrno(.TIMEDOUT));
    try testing.expectEqual(error.ProcessFdQuotaExceeded, os.recvFromErrorFromErrno(.MFILE));
    try testing.expectEqual(error.SystemFdQuotaExceeded, os.recvFromErrorFromErrno(.NFILE));
}

test "posix datagram receive errors without a name in the standard receive path fall back to Unexpected" {
    try testing.expectEqual(error.Unexpected, os.recvFromErrorFromErrno(.BADF));
    try testing.expectEqual(error.Unexpected, os.recvFromErrorFromErrno(.FAULT));
    try testing.expectEqual(error.Unexpected, os.recvFromErrorFromErrno(.INVAL));
    try testing.expectEqual(error.Unexpected, os.recvFromErrorFromErrno(.NOTSOCK));
    try testing.expectEqual(error.Unexpected, os.recvFromErrorFromErrno(.INTR));
}

test "posix datagram receive errno the caller resolves first carries no name in the mapping" {
    // recvFrom resolves EAGAIN (no data) before consulting
    // recvFromErrorFromErrno, so the mapping itself must not claim
    // a name for it.
    try testing.expectEqual(error.Unexpected, os.recvFromErrorFromErrno(.AGAIN));
}

test "posix connect errors named by the standard connect path keep that name" {
    try testing.expectEqual(error.AccessDenied, os.connectErrorFromErrno(.ACCES));
    try testing.expectEqual(error.AddressUnavailable, os.connectErrorFromErrno(.ADDRNOTAVAIL));
    try testing.expectEqual(error.AddressFamilyUnsupported, os.connectErrorFromErrno(.AFNOSUPPORT));
    try testing.expectEqual(error.ConnectionRefused, os.connectErrorFromErrno(.CONNREFUSED));
    try testing.expectEqual(error.ConnectionResetByPeer, os.connectErrorFromErrno(.CONNRESET));
    try testing.expectEqual(error.HostUnreachable, os.connectErrorFromErrno(.HOSTUNREACH));
    try testing.expectEqual(error.NetworkDown, os.connectErrorFromErrno(.NETDOWN));
    try testing.expectEqual(error.NetworkUnreachable, os.connectErrorFromErrno(.NETUNREACH));
    try testing.expectEqual(error.Timeout, os.connectErrorFromErrno(.TIMEDOUT));
}

test "posix connect errors without a name in the standard connect path fall back to Unexpected" {
    // EBADF, ECONNABORTED, EFAULT, EISCONN, ENOENT, ENOTSOCK,
    // EPERM and EPROTOTYPE are caller bugs in that path's table and
    // EINTR is retried there; the single-shot call site here
    // surfaces all of them under the fallback.
    try testing.expectEqual(error.Unexpected, os.connectErrorFromErrno(.BADF));
    try testing.expectEqual(error.Unexpected, os.connectErrorFromErrno(.CONNABORTED));
    try testing.expectEqual(error.Unexpected, os.connectErrorFromErrno(.FAULT));
    try testing.expectEqual(error.Unexpected, os.connectErrorFromErrno(.ISCONN));
    try testing.expectEqual(error.Unexpected, os.connectErrorFromErrno(.NOENT));
    try testing.expectEqual(error.Unexpected, os.connectErrorFromErrno(.NOTSOCK));
    try testing.expectEqual(error.Unexpected, os.connectErrorFromErrno(.PERM));
    try testing.expectEqual(error.Unexpected, os.connectErrorFromErrno(.PROTOTYPE));
    try testing.expectEqual(error.Unexpected, os.connectErrorFromErrno(.INTR));
}

test "posix connect errnos the caller resolves first carry no name in the mapping" {
    // connect resolves EAGAIN, EINPROGRESS and EALREADY (attempt
    // still in progress) before consulting connectErrorFromErrno,
    // so the mapping itself must not claim a name for them.
    try testing.expectEqual(error.Unexpected, os.connectErrorFromErrno(.AGAIN));
    try testing.expectEqual(error.Unexpected, os.connectErrorFromErrno(.INPROGRESS));
    try testing.expectEqual(error.Unexpected, os.connectErrorFromErrno(.ALREADY));
}

test "wsa connect errors with a named POSIX counterpart keep that name" {
    try testing.expectEqual(error.AccessDenied, os.connectErrorFromWsa(10013));
    try testing.expectEqual(error.AddressUnavailable, os.connectErrorFromWsa(10049));
    try testing.expectEqual(error.AddressFamilyUnsupported, os.connectErrorFromWsa(10047));
    try testing.expectEqual(error.ConnectionPending, os.connectErrorFromWsa(10037));
    try testing.expectEqual(error.ConnectionRefused, os.connectErrorFromWsa(10061));
    try testing.expectEqual(error.ConnectionResetByPeer, os.connectErrorFromWsa(10054));
    try testing.expectEqual(error.HostUnreachable, os.connectErrorFromWsa(10065));
    try testing.expectEqual(error.NetworkDown, os.connectErrorFromWsa(10050));
    try testing.expectEqual(error.NetworkUnreachable, os.connectErrorFromWsa(10051));
    try testing.expectEqual(error.Timeout, os.connectErrorFromWsa(10060));
}

test "wsa connect errors without a named POSIX counterpart fall back to Unexpected" {
    try testing.expectEqual(error.Unexpected, os.connectErrorFromWsa(10053));
    try testing.expectEqual(error.Unexpected, os.connectErrorFromWsa(10052));
    try testing.expectEqual(error.Unexpected, os.connectErrorFromWsa(10022));
    try testing.expectEqual(error.Unexpected, os.connectErrorFromWsa(9999));
}

test "wsa code the connect caller resolves first carries no name in the mapping" {
    // The ConnectEx caller resolves WSA_IO_PENDING (attempt in
    // flight, reported as success) before consulting
    // connectErrorFromWsa, so the mapping itself must not claim a
    // name for it.
    try testing.expectEqual(error.Unexpected, os.connectErrorFromWsa(997));
}

test "no probed errno or wsa code maps to a collapse name" {
    // error.Unsupported was the socket_io collapse and
    // error.ConnectionRefused was the connect collapse: no mapping
    // may produce the collapse of another family, and the send and
    // datagram mappings may not produce either.
    const errnos = [_]E{ .ACCES, .ADDRNOTAVAIL, .AFNOSUPPORT, .AGAIN, .ALREADY, .BADF, .CONNABORTED, .CONNREFUSED, .CONNRESET, .DESTADDRREQ, .FAULT, .HOSTUNREACH, .INPROGRESS, .INTR, .INVAL, .ISCONN, .MFILE, .MSGSIZE, .NETDOWN, .NETUNREACH, .NFILE, .NOBUFS, .NOENT, .NOMEM, .NOTCONN, .NOTSOCK, .PERM, .PIPE, .PROTOTYPE, .TIMEDOUT };
    for (errnos) |err| {
        try testing.expect(os.sendErrorFromErrno(err) != error.Unsupported);
        try testing.expect(os.sendErrorFromErrno(err) != error.ConnectionRefused);
        try testing.expect(os.recvFromErrorFromErrno(err) != error.Unsupported);
        try testing.expect(os.recvFromErrorFromErrno(err) != error.ConnectionRefused);
        try testing.expect(os.connectErrorFromErrno(err) != error.Unsupported);
    }
    const codes = [_]i32{ 997, 10013, 10022, 10037, 10047, 10049, 10050, 10051, 10052, 10053, 10054, 10060, 10061, 10065, 9999 };
    for (codes) |code| {
        try testing.expect(os.connectErrorFromWsa(code) != error.Unsupported);
    }
}
