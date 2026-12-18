const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

test "Phase 22 - WASI Preview 2 Zero-Copy io_uring Reactor Real Kernel Socket Syscalls" {
    const allocator = std.testing.allocator;

    var reactor = try zygos.wasi_io_uring.WasiIoUringReactor.init(allocator);
    defer reactor.deinit();

    // 1. Invalid file descriptor check returns real InvalidFileDescriptor error
    var buf: [64]u8 = undefined;
    @memset(&buf, 0);
    const err_res = reactor.submitZeroCopyIo(-1, &buf);
    try std.testing.expectError(error.InvalidFileDescriptor, err_res);

    // 2. Real kernel socket pair creation (fd[0] <-> fd[1])
    const fds = try reactor.createSocketPair();
    defer {
        if (comptime builtin.os.tag != .windows) {
            _ = std.c.close(fds[0]);
            _ = std.c.close(fds[1]);
        } else {
            const ws2_32 = struct {
                pub extern "ws2_32" fn closesocket(s: std.posix.socket_t) c_int;
            };
            _ = ws2_32.closesocket(@ptrFromInt(@as(usize, @intCast(fds[0]))));
            _ = ws2_32.closesocket(@ptrFromInt(@as(usize, @intCast(fds[1]))));
        }
    }

    // 3. Issue real OS kernel socket write syscall
    const msg = "ZYGOS_REAL_KERNEL_IO_SOCKET_TRANSFER_BYTES";
    var send_buf: [64]u8 = undefined;
    @memset(&send_buf, 0);
    @memcpy(send_buf[0..msg.len], msg);

    const written = try reactor.submitZeroCopyIo(fds[0], send_buf[0..msg.len]);
    try std.testing.expectEqual(msg.len, written);

    // 4. Read back real transferred data from connected socket pair fd[1] on both POSIX and Windows
    var recv_buf: [64]u8 = undefined;
    @memset(&recv_buf, 0);
    const bytes_read = try reactor.receiveZeroCopyIo(fds[1], &recv_buf);
    try std.testing.expectEqual(written, bytes_read);
    try std.testing.expectEqualSlices(u8, msg, recv_buf[0..bytes_read]);
}

test "Phase 22 - Component Model Canonical ABI JIT Stub Generator" {
    const allocator = std.testing.allocator;

    var abi_jit = zygos.canonical_abi_jit.CanonicalAbiJit.init(allocator);
    defer abi_jit.deinit();
    const stub = try abi_jit.compileTransitionStub("logger.log");
    if (comptime builtin.cpu.arch == .aarch64) {
        const bytes: [*]const u8 = @ptrCast(stub);
        var off: usize = 0;
        var saw_ldp = false;
        while (off + 4 <= 64) : (off += 4) {
            const w = std.mem.readInt(u32, bytes[off..][0..4], .little);
            // 64-bit LDP signed offset (bits 31:22 == 0b1010100101 = 0x2A5)
            if ((w >> 22) == 0x2A5) {
                saw_ldp = true;
                const rt = w & 0x1F;
                const rt2 = (w >> 10) & 0x1F;
                try std.testing.expect(rt != rt2);
            }
        }
        try std.testing.expect(saw_ldp);
    }
    stub();
}
