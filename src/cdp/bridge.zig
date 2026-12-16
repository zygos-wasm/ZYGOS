//! cdp/bridge.zig - Chrome DevTools Protocol (CDP) Bridge for Interactive Debugging
const std = @import("std");
const vm = @import("../vm.zig");
const builtin = @import("builtin");
const types = @import("../types.zig");
const Value = types.Value;
const Opcode = @import("../opcodes.zig").Opcode;
const transport = @import("transport.zig");
const SocketHandle = transport.SocketHandle;
const INVALID_HANDLE = transport.INVALID_HANDLE;
const netSocket = transport.netSocket;
const netClose = transport.netClose;
const netShutdown = transport.netShutdown;
const netBind = transport.netBind;
const netGetSockPort = transport.netGetSockPort;
const netAccept = transport.netAccept;
const netSendAll = transport.netSendAll;
const netRecv = transport.netRecv;
const netConnect127 = transport.netConnect127;
const computeWebSocketAccept = transport.computeWebSocketAccept;
const sendWebSocketFrame = transport.sendWebSocketFrame;
const sendWebSocketFrameOpcode = transport.sendWebSocketFrameOpcode;
const formatValue = transport.formatValue;
const sleepMs = transport.sleepMs;
const ArrayListWriter = transport.ArrayListWriter;
const disassembleInstruction = transport.disassembleInstruction;
const readUleb128 = transport.readUleb128;
const readIleb128 = transport.readIleb128;
const BlockingMutex = @import("../module.zig").BlockingMutex;

const ClientSlot = struct {
    thread: std.Thread,
    fd: SocketHandle,
    done: *std.atomic.Value(bool),
};

pub const CdpBridge = struct {
    allocator: std.mem.Allocator,
    store: *vm.Store,
    port: u16,
    server_fd: SocketHandle,
    client_fd: @import("../sync/atomic64.zig").AtomicI64,
    running: std.atomic.Value(bool),
    listener_thread: ?std.Thread,
    poll_thread: ?std.Thread,
    clients: std.ArrayListUnmanaged(ClientSlot),
    was_paused: bool,

    // Breakpoint translation mapping
    line_to_pc: std.AutoHashMap(usize, u64),
    pc_to_line: std.AutoHashMap(u64, usize),
    disassembly_text: []const u8,

    mutex: BlockingMutex,
    write_mutex: BlockingMutex,

    pub fn start(allocator: std.mem.Allocator, store: *vm.Store, port: u16) !*CdpBridge {
        const self = try allocator.create(CdpBridge);
        self.* = .{
            .allocator = allocator,
            .store = store,
            .port = port,
            .server_fd = INVALID_HANDLE,
            .client_fd = @import("../sync/atomic64.zig").AtomicI64.init(-1),
            .running = std.atomic.Value(bool).init(false),
            .listener_thread = null,
            .poll_thread = null,
            .clients = .empty,
            .was_paused = false,
            .line_to_pc = std.AutoHashMap(usize, u64).init(allocator),
            .pc_to_line = std.AutoHashMap(u64, usize).init(allocator),
            .disassembly_text = &.{},
            .mutex = .{},
            .write_mutex = .{},
        };

        self.server_fd = try netSocket();
        errdefer {
            self.line_to_pc.deinit();
            self.pc_to_line.deinit();
            self.clients.deinit(allocator);
            if (self.server_fd != INVALID_HANDLE) netClose(self.server_fd);
            allocator.destroy(self);
        }

        try netBind(self.server_fd, port);
        if (port == 0) {
            self.port = netGetSockPort(self.server_fd);
        }
        self.running.store(true, .release);

        self.listener_thread = try std.Thread.spawn(.{}, listenerLoop, .{self});
        errdefer {
            self.running.store(false, .release);
            if (self.server_fd != INVALID_HANDLE) {
                netShutdown(self.server_fd);
            }
            if (netSocket()) |dummy| {
                netConnect127(dummy, self.port);
                netClose(dummy);
            } else |_| {}
            if (self.listener_thread) |t| {
                t.join();
                self.listener_thread = null;
            }
            if (self.server_fd != INVALID_HANDLE) {
                netClose(self.server_fd);
                self.server_fd = INVALID_HANDLE;
            }
        }
        self.poll_thread = try std.Thread.spawn(.{}, pollLoop, .{self});

        return self;
    }

    pub fn deinit(self: *CdpBridge) void {
        self.running.store(false, .release);

        // Shutdown listener and send dummy connect to unblock accept() before joining
        if (self.server_fd != INVALID_HANDLE) {
            netShutdown(self.server_fd);
        }
        if (self.listener_thread != null and self.port != 0) {
            if (netSocket()) |dummy| {
                netConnect127(dummy, self.port);
                netClose(dummy);
            } else |_| {}
        }

        const cfd = self.client_fd.load(.acquire);
        if (cfd >= 0) {
            netShutdown(@intCast(cfd));
        }

        if (self.listener_thread) |t| {
            t.join();
            self.listener_thread = null;
        }
        if (self.poll_thread) |t| {
            t.join();
            self.poll_thread = null;
        }

        if (self.server_fd != INVALID_HANDLE) {
            netClose(self.server_fd);
            self.server_fd = INVALID_HANDLE;
        }

        self.mutex.lock();
        for (self.clients.items) |slot| {
            netShutdown(slot.fd);
        }
        var pending_clients = self.clients;
        self.clients = .empty;
        self.mutex.unlock();

        for (pending_clients.items) |slot| {
            slot.thread.join();
            self.allocator.destroy(slot.done);
        }
        pending_clients.deinit(self.allocator);

        self.line_to_pc.deinit();
        self.pc_to_line.deinit();
        self.allocator.free(self.disassembly_text);
        self.allocator.destroy(self);
    }

    fn sendFrameLocked(self: *CdpBridge, fd: SocketHandle, payload: []const u8) !void {
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        try sendWebSocketFrame(fd, payload);
    }

    fn sendControlFrameLocked(self: *CdpBridge, fd: SocketHandle, opcode: u8, payload: []const u8) !void {
        self.write_mutex.lock();
        defer self.write_mutex.unlock();
        try sendWebSocketFrameOpcode(fd, opcode, payload);
    }

    pub fn updateDisassembly(self: *CdpBridge) !void {
        var new_line_to_pc = std.AutoHashMap(usize, u64).init(self.allocator);
        errdefer new_line_to_pc.deinit();
        var new_pc_to_line = std.AutoHashMap(u64, usize).init(self.allocator);
        errdefer new_pc_to_line.deinit();
        var list = std.ArrayListUnmanaged(u8).empty;
        defer list.deinit(self.allocator);

        const writer = ArrayListWriter{ .list = &list, .allocator = self.allocator };
        var current_line: usize = 0;

        for (self.store.funcs.items, 0..) |func, func_idx| {
            switch (func) {
                .wasm => |w| {
                    try writer.print("(func $func_{d} (type {d})\n", .{ func_idx, w.type_idx });
                    current_line += 1;

                    var pc: usize = 0;
                    while (pc < w.code.code.len) {
                        const inst_pc = pc;
                        const abs_pc = (@as(u64, @intCast(func_idx)) << 32) | inst_pc;
                        try new_line_to_pc.put(current_line, abs_pc);
                        try new_pc_to_line.put(abs_pc, current_line);

                        try writer.print("  0x{x}: ", .{abs_pc});
                        try disassembleInstruction(w.code.code, &pc, writer);
                        try writer.writeAll("\n");
                        current_line += 1;
                    }
                    try writer.writeAll(")\n\n");
                    current_line += 2;
                },
                .host => {
                    try writer.print(";; host func $func_{d}\n\n", .{func_idx});
                    current_line += 2;
                },
            }
        }

        const new_text = try list.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(new_text);

        self.mutex.lock();
        var old_l2p = self.line_to_pc;
        var old_p2l = self.pc_to_line;
        const old_text = self.disassembly_text;
        self.line_to_pc = new_line_to_pc;
        self.pc_to_line = new_pc_to_line;
        self.disassembly_text = new_text;
        self.mutex.unlock();

        old_l2p.deinit();
        old_p2l.deinit();
        self.allocator.free(old_text);
    }

    fn reapFinishedClients(self: *CdpBridge) void {
        var i: usize = 0;
        while (true) {
            self.mutex.lock();
            var reaped: ?ClientSlot = null;
            while (i < self.clients.items.len) : (i += 1) {
                if (self.clients.items[i].done.load(.acquire)) {
                    reaped = self.clients.swapRemove(i);
                    break;
                }
            }
            const more = i < self.clients.items.len;
            self.mutex.unlock();
            if (reaped) |slot| {
                slot.thread.join();
                self.allocator.destroy(slot.done);
            }
            if (!more) break;
        }
    }

    fn listenerLoop(self: *CdpBridge) void {
        while (self.running.load(.acquire)) {
            const client = netAccept(self.server_fd) catch break;
            if (!self.running.load(.acquire)) {
                netClose(client);
                break;
            }
            self.reapFinishedClients();

            const done = self.allocator.create(std.atomic.Value(bool)) catch {
                netClose(client);
                continue;
            };
            done.* = std.atomic.Value(bool).init(false);

            const C = struct {
                fn run(bridge: *CdpBridge, fd: SocketHandle, done_flag: *std.atomic.Value(bool)) void {
                    defer done_flag.store(true, .release);
                    bridge.handleClient(fd);
                }
            };
            const t = std.Thread.spawn(.{}, C.run, .{ self, client, done }) catch {
                self.allocator.destroy(done);
                netClose(client);
                continue;
            };

            self.mutex.lock();
            const append_res = self.clients.append(self.allocator, .{
                .thread = t,
                .fd = client,
                .done = done,
            });
            self.mutex.unlock();
            if (append_res) |_| {} else |_| {
                netShutdown(client);
                netClose(client);
                t.join();
                self.allocator.destroy(done);
            }
        }
    }

    fn pollLoop(self: *CdpBridge) void {
        while (self.running.load(.acquire)) {
            if (self.store.gdb_state) |gdb_opaque| {
                const GdbState = @import("../gdb.zig").GdbState;
                const gdb = @as(*GdbState, @ptrCast(@alignCast(gdb_opaque)));
                if (gdb.interp_paused.load(.acquire)) {
                    if (!self.was_paused) {
                        var maybe_func_addr: ?u32 = null;
                        var line: usize = 0;
                        if (gdb.acquireActiveInterp()) |interp| {
                            defer gdb.releaseActiveInterp();
                            maybe_func_addr = interp.func_addr;
                            const pc = gdb.current_pc.load(.acquire);
                            const abs_pc = (@as(u64, @intCast(interp.func_addr)) << 32) | pc;
                            self.mutex.lock();
                            line = self.pc_to_line.get(abs_pc) orelse 0;
                            self.mutex.unlock();
                        }
                        if (maybe_func_addr) |func_addr| {
                            self.was_paused = true;
                            self.sendPausedEvent(line, func_addr) catch {};
                        }
                    }
                } else {
                    self.was_paused = false;
                }
            }
            sleepMs(10);
        }
    }

    fn sendPausedEvent(self: *CdpBridge, line: usize, func_addr: u32) !void {
        const cfd = self.client_fd.load(.acquire);
        if (cfd < 0) return;

        var event_buf = std.ArrayListUnmanaged(u8).empty;
        defer event_buf.deinit(self.allocator);
        const writer = ArrayListWriter{ .list = &event_buf, .allocator = self.allocator };

        try writer.print(
            \\{{"method": "Debugger.paused", "params": {{
            \\  "callFrames": [
            \\    {{
            \\      "callFrameId": "frame_0",
            \\      "functionName": "func_{d}",
            \\      "location": {{
            \\        "scriptId": "1",
            \\        "lineNumber": {d},
            \\        "columnNumber": 0
            \\      }},
            \\      "scopeChain": [
            \\        {{
            \\          "type": "local",
            \\          "object": {{
            \\            "type": "object",
            \\            "objectId": "scope_local",
            \\            "className": "Object",
            \\            "description": "Local Scope"
            \\          }}
            \\        }}
            \\      ],
            \\      "this": {{"type": "undefined"}}
            \\    }}
            \\  ],
            \\  "reason": "other"
            \\}}}}
        , .{ func_addr, line });

        try self.sendFrameLocked(@intCast(cfd), event_buf.items);
    }

    fn handleClient(self: *CdpBridge, client_fd: SocketHandle) void {
        defer netClose(client_fd);
        var registered_ws = false;
        defer if (registered_ws) {
            _ = self.client_fd.cmpxchgStrong(@intCast(client_fd), -1, .acq_rel, .monotonic);
        };

        var buf: [4096]u8 = undefined;
        var len: usize = 0;

        while (true) {
            const n = netRecv(client_fd, buf[len..]) catch return;
            if (n == 0) return;
            len += n;
            if (std.mem.indexOf(u8, buf[0..len], "\r\n\r\n")) |_| break;
            if (len >= buf.len) return;
        }

        const req = buf[0..len];
        if (std.mem.indexOf(u8, req, "GET /json") != null) {
            var json_resp_buf: [512]u8 = undefined;
            const json_resp = std.fmt.bufPrint(&json_resp_buf,
                \\[
                \\  {{
                \\    "description": "ZYGOS Virtual Machine",
                \\    "id": "zygos-target",
                \\    "title": "zygos",
                \\    "type": "page",
                \\    "url": "wasm://zygos/module.wasm",
                \\    "webSocketDebuggerUrl": "ws://127.0.0.1:{d}/zygos"
                \\  }}
                \\]
            , .{self.port}) catch "";

            var resp_buf: [1024]u8 = undefined;
            const resp = std.fmt.bufPrint(&resp_buf, "HTTP/1.1 200 OK\r\n" ++
                "Content-Type: application/json; charset=UTF-8\r\n" ++
                "Content-Length: {d}\r\n" ++
                "Connection: close\r\n\r\n{s}", .{ json_resp.len, json_resp }) catch return;
            netSendAll(client_fd, resp) catch {};
            return;
        }

        if (std.mem.indexOf(u8, req, "GET /zygos") == null) {
            const resp = "HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n";
            netSendAll(client_fd, resp) catch {};
            return;
        }

        const key_header = "Sec-WebSocket-Key: ";
        const key_idx = std.mem.indexOf(u8, req, key_header) orelse return;
        const key_line = req[key_idx + key_header.len ..];
        const key_end = std.mem.indexOf(u8, key_line, "\r\n") orelse return;
        const client_key = key_line[0..key_end];
        if (client_key.len > 60) return;

        var accept_key: [28]u8 = undefined;
        computeWebSocketAccept(client_key, &accept_key) catch return;

        var handshake_buf: [512]u8 = undefined;
        const handshake = std.fmt.bufPrint(&handshake_buf, "HTTP/1.1 101 Switching Protocols\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Accept: {s}\r\n\r\n", .{accept_key}) catch return;

        netSendAll(client_fd, handshake) catch return;

        self.client_fd.store(@intCast(client_fd), .release);
        registered_ws = true;

        self.updateDisassembly() catch {};

        const max_ws_payload: usize = 16 * 1024 * 1024;
        var rx_buf = std.ArrayListUnmanaged(u8).empty;
        defer rx_buf.deinit(self.allocator);
        var frag_buf = std.ArrayListUnmanaged(u8).empty;
        defer frag_buf.deinit(self.allocator);

        var recv_chunk: [8192]u8 = undefined;
        while (self.running.load(.acquire)) {
            const n = netRecv(client_fd, &recv_chunk) catch break;
            if (n == 0) break;
            if (rx_buf.items.len + n > max_ws_payload + 16) return;
            rx_buf.appendSlice(self.allocator, recv_chunk[0..n]) catch return;

            while (rx_buf.items.len >= 2) {
                const buf_items = rx_buf.items;
                const first = buf_items[0];
                const fin = (first & 0x80) != 0;
                const opcode = first & 0x0F;
                if (opcode == 0x08) return;

                const second = buf_items[1];
                const has_mask = (second & 0x80) != 0;
                var payload_len: u64 = second & 0x7F;
                var header_size: usize = 2;

                if (payload_len == 126) {
                    if (buf_items.len < 4) break;
                    payload_len = std.mem.readInt(u16, buf_items[2..4], .big);
                    header_size = 4;
                } else if (payload_len == 127) {
                    if (buf_items.len < 10) break;
                    payload_len = std.mem.readInt(u64, buf_items[2..10], .big);
                    header_size = 10;
                }

                if (payload_len > max_ws_payload) return;
                const payload_usize: usize = @intCast(payload_len);

                var mask_key: [4]u8 = undefined;
                if (has_mask) {
                    if (buf_items.len < header_size + 4) break;
                    @memcpy(&mask_key, buf_items[header_size .. header_size + 4]);
                    header_size += 4;
                }

                if (buf_items.len < header_size + payload_usize) break;

                const payload = buf_items[header_size .. header_size + payload_usize];
                if (has_mask) {
                    for (payload, 0..) |*b, idx| {
                        b.* ^= mask_key[idx % 4];
                    }
                }

                if (opcode == 0x09) {
                    self.sendControlFrameLocked(client_fd, 0x0A, payload) catch return;
                } else if (opcode == 0x0A) {
                    // Pong frame: acknowledge silently
                } else if (opcode == 0x01 or opcode == 0x02 or opcode == 0x00) {
                    if (fin and frag_buf.items.len == 0) {
                        self.handleCdpMessage(client_fd, payload) catch {};
                    } else {
                        if (frag_buf.items.len + payload.len > max_ws_payload) return;
                        frag_buf.appendSlice(self.allocator, payload) catch return;
                        if (fin) {
                            self.handleCdpMessage(client_fd, frag_buf.items) catch {};
                            frag_buf.clearRetainingCapacity();
                        }
                    }
                }

                const total_consumed = header_size + payload_usize;
                const rem = rx_buf.items.len - total_consumed;
                if (rem > 0) {
                    std.mem.copyForwards(u8, rx_buf.items[0..rem], rx_buf.items[total_consumed..]);
                }
                rx_buf.items.len = rem;
            }
        }
    }

    fn handleCdpMessage(self: *CdpBridge, client_fd: SocketHandle, msg: []const u8) !void {
        var parsed = try std.json.parseFromSlice(std.json.Value, self.allocator, msg, .{});
        defer parsed.deinit();

        const root = parsed.value;
        if (root != .object) return;
        const id_val = root.object.get("id") orelse return;
        if (id_val != .integer) return;
        const id = id_val.integer;

        const method = root.object.get("method") orelse return;
        if (method != .string) return;
        const method_name = method.string;

        var resp_buf = std.ArrayListUnmanaged(u8).empty;
        defer resp_buf.deinit(self.allocator);
        const writer = ArrayListWriter{ .list = &resp_buf, .allocator = self.allocator };

        if (std.mem.eql(u8, method_name, "Debugger.enable")) {
            try writer.print(
                \\{{"id": {d}, "result": {{"debuggerId": "zygos-debugger"}}}}
            , .{id});
            try self.sendFrameLocked(client_fd, resp_buf.items);

            var event_buf = std.ArrayListUnmanaged(u8).empty;
            defer event_buf.deinit(self.allocator);
            const event_writer = ArrayListWriter{ .list = &event_buf, .allocator = self.allocator };
            try event_writer.writeAll(
                \\{"method": "Debugger.scriptParsed", "params": {
                \\  "scriptId": "1",
                \\  "url": "wasm://zygos/module.wasm",
                \\  "startLine": 0,
                \\  "startColumn": 0,
                \\  "endLine": 10000,
                \\  "endColumn": 0,
                \\  "executionContextId": 1,
                \\  "hash": "zygos"
                \\}}
            );
            try self.sendFrameLocked(client_fd, event_buf.items);
        } else if (std.mem.eql(u8, method_name, "Runtime.enable")) {
            try writer.print(
                \\{{"id": {d}, "result": {{}}}}
            , .{id});
            try self.sendFrameLocked(client_fd, resp_buf.items);
        } else if (std.mem.eql(u8, method_name, "Debugger.getScriptSource")) {
            var escaped = std.ArrayListUnmanaged(u8).empty;
            defer escaped.deinit(self.allocator);
            const esc_writer = ArrayListWriter{ .list = &escaped, .allocator = self.allocator };
            self.mutex.lock();
            {
                errdefer self.mutex.unlock();
                try esc_writer.writeAll("\"");
                for (self.disassembly_text) |char| {
                    switch (char) {
                        '\\' => try esc_writer.writeAll("\\\\"),
                        '\n' => try esc_writer.writeAll("\\n"),
                        '\r' => try esc_writer.writeAll("\\r"),
                        '"' => try esc_writer.writeAll("\\\""),
                        else => try esc_writer.writeByte(char),
                    }
                }
                try esc_writer.writeAll("\"");
            }
            self.mutex.unlock();
            try writer.print(
                \\{{"id": {d}, "result": {{"scriptSource": {s}}}}}
            , .{ id, escaped.items });
            try self.sendFrameLocked(client_fd, resp_buf.items);
        } else if (std.mem.eql(u8, method_name, "Debugger.setBreakpointByUrl")) {
            const params = root.object.get("params") orelse return;
            if (params != .object) return;
            const line = params.object.get("lineNumber") orelse return;
            if (line != .integer or line.integer < 0) return;
            const line_num: usize = @intCast(line.integer);

            self.mutex.lock();
            const maybe_pc = self.line_to_pc.get(line_num);
            self.mutex.unlock();

            if (maybe_pc) |abs_pc| {
                if (self.store.gdb_state) |gdb_opaque| {
                    const GdbState = @import("../gdb.zig").GdbState;
                    const gdb = @as(*GdbState, @ptrCast(@alignCast(gdb_opaque)));
                    try gdb.addBreakpoint(abs_pc);
                }

                try writer.print(
                    \\{{"id": {d}, "result": {{
                    \\  "breakpointId": "bp_{d}",
                    \\  "locations": [
                    \\    {{
                    \\      "scriptId": "1",
                    \\      "lineNumber": {d},
                    \\      "columnNumber": 0
                    \\    }}
                    \\  ]
                    \\}}}}
                , .{ id, line_num, line_num });
            } else {
                try writer.print(
                    \\{{"id": {d}, "result": {{"breakpointId": "bp_none", "locations": []}}}}
                , .{id});
            }
            try self.sendFrameLocked(client_fd, resp_buf.items);
        } else if (std.mem.eql(u8, method_name, "Debugger.removeBreakpoint")) {
            const params = root.object.get("params") orelse return;
            if (params != .object) return;
            const bp_id = params.object.get("breakpointId") orelse return;
            if (bp_id != .string) return;
            const bp_str = bp_id.string;
            if (std.mem.startsWith(u8, bp_str, "bp_")) {
                if (std.fmt.parseInt(usize, bp_str[3..], 10)) |line_num| {
                    self.mutex.lock();
                    const maybe_pc = self.line_to_pc.get(line_num);
                    self.mutex.unlock();

                    if (maybe_pc) |abs_pc| {
                        if (self.store.gdb_state) |gdb_opaque| {
                            const GdbState = @import("../gdb.zig").GdbState;
                            const gdb = @as(*GdbState, @ptrCast(@alignCast(gdb_opaque)));
                            gdb.removeBreakpoint(abs_pc);
                        }
                    }
                } else |_| {}
            }
            try writer.print(
                \\{{"id": {d}, "result": {{}}}}
            , .{id});
            try self.sendFrameLocked(client_fd, resp_buf.items);
        } else if (std.mem.eql(u8, method_name, "Debugger.resume")) {
            if (self.store.gdb_state) |gdb_opaque| {
                const GdbState = @import("../gdb.zig").GdbState;
                const gdb = @as(*GdbState, @ptrCast(@alignCast(gdb_opaque)));
                gdb.resumeExecution(false);
            }
            try writer.print(
                \\{{"id": {d}, "result": {{}}}}
            , .{id});
            try self.sendFrameLocked(client_fd, resp_buf.items);
        } else if (std.mem.eql(u8, method_name, "Debugger.stepInto") or std.mem.eql(u8, method_name, "Debugger.stepOver")) {
            if (self.store.gdb_state) |gdb_opaque| {
                const GdbState = @import("../gdb.zig").GdbState;
                const gdb = @as(*GdbState, @ptrCast(@alignCast(gdb_opaque)));
                gdb.resumeExecution(true);
            }
            try writer.print(
                \\{{"id": {d}, "result": {{}}}}
            , .{id});
            try self.sendFrameLocked(client_fd, resp_buf.items);
        } else if (std.mem.eql(u8, method_name, "Runtime.getProperties")) {
            const params = root.object.get("params") orelse return;
            if (params != .object) return;
            const obj_id = params.object.get("objectId") orelse return;
            if (obj_id != .string) return;
            const obj_str = obj_id.string;

            if (std.mem.eql(u8, obj_str, "scope_local")) {
                var prop_list = std.ArrayListUnmanaged(u8).empty;
                defer prop_list.deinit(self.allocator);
                const prop_writer = ArrayListWriter{ .list = &prop_list, .allocator = self.allocator };
                try prop_writer.writeAll("[");

                if (self.store.gdb_state) |gdb_opaque| {
                    const GdbState = @import("../gdb.zig").GdbState;
                    const gdb = @as(*GdbState, @ptrCast(@alignCast(gdb_opaque)));
                    if (gdb.acquireActiveInterp()) |interp| {
                        defer gdb.releaseActiveInterp();
                        if (interp.frame_stack.frames.items.len > 0) {
                            const frame = interp.frame_stack.frames.items[interp.frame_stack.frames.items.len - 1];
                            var formatted: [64]u8 = undefined;
                            for (frame.locals, 0..) |local, idx| {
                                if (idx > 0) try prop_writer.writeAll(", ");
                                const val_str = formatValue(local, &formatted);
                                try prop_writer.print(
                                    \\{{
                                    \\  "name": "local_{d}",
                                    \\  "value": {{
                                    \\    "type": "string",
                                    \\    "value": "{s}"
                                    \\  }}
                                    \\}}
                                , .{ idx, val_str });
                            }
                        }
                    }
                }
                try prop_writer.writeAll("]");

                try writer.print(
                    \\{{"id": {d}, "result": {{"result": {s}}}}}
                , .{ id, prop_list.items });
            } else {
                try writer.print(
                    \\{{"id": {d}, "result": {{"result": []}}}}
                , .{id});
            }
            try self.sendFrameLocked(client_fd, resp_buf.items);
        } else {
            try writer.print(
                \\{{"id": {d}, "result": {{}}}}
            , .{id});
            try self.sendFrameLocked(client_fd, resp_buf.items);
        }
    }
};
