const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");
const vm = zygos.vm;

fn parseHexDigit(c: u8) !u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => error.InvalidHexDigit,
    };
}

fn hexDecodeToU64(hex: []const u8) !u64 {
    var bytes: [8]u8 = @splat(0);
    for (0..8) |i| {
        const h = try parseHexDigit(hex[i * 2]);
        const l = try parseHexDigit(hex[i * 2 + 1]);
        bytes[i] = (h << 4) | l;
    }
    return std.mem.readInt(u64, &bytes, .little);
}

fn u64ToHexLE(val: u64, out: *[16]u8) void {
    const bytes = std.mem.asBytes(&val);
    const hex_chars = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = hex_chars[b >> 4];
        out[i * 2 + 1] = hex_chars[b & 0x0F];
    }
}

fn sendClientPacket(client: *std.Io.net.Stream, io: std.Io, data: []const u8) !void {
    var checksum: u8 = 0;
    for (data) |b| checksum +%= b;
    var buf: [2048]u8 = undefined;
    const packet = try std.fmt.bufPrint(&buf, "${s}#{x:0>2}", .{ data, checksum });
    var w_buf: [2048]u8 = undefined;
    var writer = client.writer(io, &w_buf);
    try std.Io.Writer.writeAll(&writer.interface, packet);
    try writer.interface.flush();
}

fn sendClientRawByte(client: *std.Io.net.Stream, io: std.Io, byte: u8) !void {
    var w_buf: [16]u8 = undefined;
    var writer = client.writer(io, &w_buf);
    const raw = [_]u8{byte};
    try std.Io.Writer.writeAll(&writer.interface, &raw);
    try writer.interface.flush();
}

fn receiveClientReply(client: *std.Io.net.Stream, io: std.Io, buf: []u8, expect_ack: bool) ![]const u8 {
    var r_buf: [1]u8 = undefined;
    var reader = client.reader(io, &r_buf);

    if (expect_ack) {
        const ack = try std.Io.Reader.takeByte(&reader.interface);
        if (ack != '+') return error.InvalidAck;
    }

    while (true) {
        const b = try std.Io.Reader.takeByte(&reader.interface);
        if (b == '$') break;
    }

    var idx: usize = 0;
    while (idx < buf.len) {
        const b = try std.Io.Reader.takeByte(&reader.interface);
        if (b == '#') {
            _ = try std.Io.Reader.takeByte(&reader.interface);
            _ = try std.Io.Reader.takeByte(&reader.interface);

            var w_buf: [16]u8 = undefined;
            var writer = client.writer(io, &w_buf);
            try std.Io.Writer.writeAll(&writer.interface, "+");
            try writer.interface.flush();
            return buf[0..idx];
        }
        buf[idx] = b;
        idx += 1;
    }
    return error.BufferTooSmall;
}

const ThreadContext = struct {
    allocator: std.mem.Allocator,
    store: *zygos.Store,
    func_addr: u32,
    result: ?[]zygos.Value = null,
    err: ?anyerror = null,
};

fn runInterpreter(ctx: *ThreadContext) void {
    ctx.result = zygos.invoke(ctx.allocator, ctx.store, ctx.func_addr, &.{}) catch |err| {
        ctx.err = err;
        return;
    };
}

test "GDB RSP Server - Complete Debugging Flow" {
    const allocator = std.testing.allocator;
    var store = zygos.Store.init(allocator);
    defer store.deinit();

    var memories = [_]zygos.module.MemoryType{.{ .limits = .{ .min = 1, .max = 2 } }};
    var params = [_]zygos.ValType{};
    var results_type = [_]zygos.ValType{.i32};
    var types_list = [_]zygos.types.CompositeType{
        .{ .def = .{ .func = .{ .params = &params, .results = &results_type } }, .super_types = &.{}, .is_final = true, .rec_group_id = 0 },
    };

    var code_bytes = [_]u8{
        0x03, 0x40, // loop empty -> PC 0
        0x20, 0x00, // local.get 0 -> PC 2
        0x41, 0x01, // i32.const 1 -> PC 4
        0x6A, // i32.add -> PC 6
        0x21, 0x00, // local.set 0 -> PC 7
        0x41, 0x00, // i32.const 0 -> PC 9
        0x20, 0x00, // local.get 0 -> PC 11
        0x36, 0x02, 0x08, // i32.store align=4 offset=8 -> PC 13
        0x41, 0x00, // i32.const 0 -> PC 16
        0x28, 0x02, 0x08, // i32.load align=4 offset=8 -> PC 18
        0x1A, // drop -> PC 21
        0x20, 0x00, // local.get 0 -> PC 22
        0x41, 0x0A, // i32.const 10 -> PC 24
        0x49, // i32.lt_u -> PC 26
        0x0D, 0x00, // br_if 0 -> PC 27
        0x0B, // end -> PC 29
        0x20, 0x00, // local.get 0 -> PC 30
        0x0B, // end -> PC 32
    };

    var locals = [_]zygos.module.Locals{.{ .count = 1, .type = .i32 }};
    var codes = [_]zygos.module.FuncBody{.{ .locals = &locals, .code = &code_bytes }};
    var functions = [_]u32{0};

    var mod = zygos.Module{
        .allocator = allocator,
        .types = &types_list,
        .imports = &.{},
        .functions = &functions,
        .tables = &.{},
        .memories = &memories,
        .globals = &.{},
        .exports = &.{},
        .start = null,
        .elements = &.{},
        .codes = &codes,
        .datas = &.{},
    };

    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();

    const instance = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer instance.deinit();

    const gdb_state = try zygos.gdb.GdbState.start(allocator, &store, 0);
    const port = gdb_state.port;

    const ip_addr = std.Io.net.IpAddress{ .ip4 = .{ .bytes = [_]u8{ 127, 0, 0, 1 }, .port = port } };
    var io = std.Io.Threaded.init(allocator, .{});
    defer io.deinit();

    var client = try ip_addr.connect(io.io(), .{ .mode = .stream });
    defer client.socket.close(io.io());

    var reply_buf: [2048]u8 = undefined;

    // 0. Initial stop packet
    var reply = try receiveClientReply(&client, io.io(), &reply_buf, false);
    try std.testing.expectEqualStrings("S05", reply);

    // 1. Handshake
    try sendClientPacket(&client, io.io(), "qSupported");
    reply = try receiveClientReply(&client, io.io(), &reply_buf, true);
    try std.testing.expect(std.mem.startsWith(u8, reply, "PacketSize="));

    try sendClientPacket(&client, io.io(), "qAttached");
    reply = try receiveClientReply(&client, io.io(), &reply_buf, true);
    try std.testing.expectEqualStrings("1", reply);

    try sendClientPacket(&client, io.io(), "qfThreadInfo");
    reply = try receiveClientReply(&client, io.io(), &reply_buf, true);
    try std.testing.expectEqualStrings("m1", reply);

    // 2. Set Breakpoint at PC=2 (local.get 0)
    try sendClientPacket(&client, io.io(), "Z0,2,0");
    reply = try receiveClientReply(&client, io.io(), &reply_buf, true);
    try std.testing.expectEqualStrings("OK", reply);

    // 3. Start interpreter thread
    var ctx = ThreadContext{
        .allocator = allocator,
        .store = &store,
        .func_addr = instance.func_addrs[0],
    };
    const interp_thread = try std.Thread.spawn(.{}, runInterpreter, .{&ctx});
    defer {
        interp_thread.join();
        if (ctx.result) |r| ctx.allocator.free(r);
    }

    // 4. Wait for breakpoint PC=2 hit
    reply = try receiveClientReply(&client, io.io(), &reply_buf, false);
    try std.testing.expectEqualStrings("T05", reply);

    // Register field offsets in the 'g' reply, in hex chars. On
    // x86_64 the server answers in the canonical layout of the
    // target description it serves: the interpreter's pc, stack
    // depth, frame depth and local 0 ride in the rip, rsp, rbp and
    // rax fields. Elsewhere the reply keeps the internal slot order
    // (pc, stack, frame, locals from slot 3).
    const canon = builtin.cpu.arch == .x86_64;
    const rip_off: usize = if (canon) 256 else 0;
    const rsp_off: usize = if (canon) 112 else 16;
    const rbp_off: usize = if (canon) 96 else 32;
    const rax_off: usize = if (canon) 0 else 48;
    const g_len: usize = if (canon) 1120 else 20 * 16;

    // 5. Read registers at PC=2
    try sendClientPacket(&client, io.io(), "g");
    reply = try receiveClientReply(&client, io.io(), &reply_buf, true);
    var pc = try hexDecodeToU64(reply[rip_off .. rip_off + 16]);
    var sp = try hexDecodeToU64(reply[rsp_off .. rsp_off + 16]);
    const fp = try hexDecodeToU64(reply[rbp_off .. rbp_off + 16]);
    try std.testing.expectEqual(@as(u64, 2), pc);
    try std.testing.expectEqual(@as(u64, 0), sp);
    try std.testing.expectEqual(@as(u64, 1), fp);

    // 6. Write local[0] via 'G' (the rax field, internal slot 3)
    // and verify via 'g'
    var write_pkt: [1 + 1120]u8 = undefined;
    write_pkt[0] = 'G';
    @memcpy(write_pkt[1 .. 1 + g_len], reply[0..g_len]);
    var hex5: [16]u8 = undefined;
    u64ToHexLE(5, &hex5);
    @memcpy(write_pkt[1 + rax_off .. 1 + rax_off + 16], &hex5);
    try sendClientPacket(&client, io.io(), write_pkt[0 .. 1 + g_len]);
    reply = try receiveClientReply(&client, io.io(), &reply_buf, true);
    try std.testing.expectEqualStrings("OK", reply);

    // 7. Single step (s) -> should advance to PC 4
    try sendClientPacket(&client, io.io(), "s");
    reply = try receiveClientReply(&client, io.io(), &reply_buf, true);
    try std.testing.expectEqualStrings("T05", reply);

    // 8. Read registers at PC=4
    try sendClientPacket(&client, io.io(), "g");
    reply = try receiveClientReply(&client, io.io(), &reply_buf, true);
    pc = try hexDecodeToU64(reply[rip_off .. rip_off + 16]);
    sp = try hexDecodeToU64(reply[rsp_off .. rsp_off + 16]);
    const local0 = try hexDecodeToU64(reply[rax_off .. rax_off + 16]);
    try std.testing.expectEqual(@as(u64, 4), pc);
    try std.testing.expectEqual(@as(u64, 1), sp);
    try std.testing.expectEqual(@as(u64, 5), local0);

    // 9. Remove breakpoint z0 at PC=2, add breakpoint at PC=22 (0x16), continue 'c'
    try sendClientPacket(&client, io.io(), "z0,2,0");
    reply = try receiveClientReply(&client, io.io(), &reply_buf, true);
    try std.testing.expectEqualStrings("OK", reply);

    try sendClientPacket(&client, io.io(), "Z0,16,0");
    reply = try receiveClientReply(&client, io.io(), &reply_buf, true);
    try std.testing.expectEqualStrings("OK", reply);

    try sendClientPacket(&client, io.io(), "c");
    reply = try receiveClientReply(&client, io.io(), &reply_buf, true);
    try std.testing.expectEqualStrings("T05", reply);

    try sendClientPacket(&client, io.io(), "g");
    reply = try receiveClientReply(&client, io.io(), &reply_buf, true);
    pc = try hexDecodeToU64(reply[rip_off .. rip_off + 16]);
    try std.testing.expectEqual(@as(u64, 22), pc);

    try sendClientPacket(&client, io.io(), "z0,16,0");
    reply = try receiveClientReply(&client, io.io(), &reply_buf, true);
    try std.testing.expectEqualStrings("OK", reply);

    // 10. Send Ctrl+C (0x03) while paused -> T02
    try sendClientRawByte(&client, io.io(), 0x03);
    reply = try receiveClientReply(&client, io.io(), &reply_buf, false);
    try std.testing.expectEqualStrings("T02", reply);

    // 11. Detach
    try sendClientPacket(&client, io.io(), "D");
    reply = try receiveClientReply(&client, io.io(), &reply_buf, true);
    try std.testing.expectEqualStrings("OK", reply);
}
