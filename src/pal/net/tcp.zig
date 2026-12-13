//! tcp.zig — Minimal Deterministic TCP State Machine for Freestanding HTTP/1.1 Server
//!
//! Implements RFC 793 connection states (LISTEN, SYN_RECEIVED, ESTABLISHED, CLOSE_WAIT, LAST_ACK),
//! 3-way handshake negotiation, sequence/acknowledgment tracking, and HTTP payload delivery.

const std = @import("std");
const builtin = @import("builtin");
const wire = @import("wire.zig");

pub const MAX_CONCURRENT_CONNECTIONS: usize = 8;
pub const TCP_RETRANSMIT_TIMEOUT_NS: u64 = 200_000_000; // 200ms RFC 6298

var isn_entropy_counter = std.atomic.Value(u32).init(0x243F_6A88);

fn readHardwareEntropy() u64 {
    if (comptime builtin.cpu.arch == .x86_64) {
        var lo: u32 = 0;
        var hi: u32 = 0;
        asm volatile ("rdtsc"
            : [lo] "={eax}" (lo),
              [hi] "={edx}" (hi),
        );
        return (@as(u64, hi) << 32) | lo;
    } else if (comptime builtin.cpu.arch == .aarch64 and builtin.os.tag == .freestanding) {
        var cnt: u64 = 0;
        asm volatile ("mrs %[cnt], cntpct_el0"
            : [cnt] "=r" (cnt),
        );
        return cnt;
    } else if (comptime builtin.cpu.arch == .riscv64 and builtin.os.tag == .freestanding) {
        var t: u64 = 0;
        asm volatile ("rdtime %[t]"
            : [t] "=r" (t),
        );
        return t;
    }
    return 0;
}

fn generateIsn(local_port: u16, remote_ip: [4]u8, remote_port: u16) u32 {
    const seq_cnt = isn_entropy_counter.fetchAdd(0x9E37_79B9, .acq_rel);
    const hw = readHardwareEntropy();
    var h: u32 = seq_cnt ^ @as(u32, @truncate(hw)) ^ @as(u32, @truncate(hw >> 32));
    h ^= (@as(u32, local_port) << 16) | remote_port;
    h ^= (@as(u32, remote_ip[0]) << 24) | (@as(u32, remote_ip[1]) << 16) | (@as(u32, remote_ip[2]) << 8) | remote_ip[3];
    h ^= h >> 16;
    h *%= 0x85EB_CA6B;
    h ^= h >> 13;
    h *%= 0xC2B2_AE35;
    h ^= h >> 16;
    return h;
}

fn parseContentLength(headers: []const u8) usize {
    var lines = std.mem.tokenizeSequence(u8, headers, "\r\n");
    while (lines.next()) |line| {
        const prefix = "content-length:";
        if (line.len >= prefix.len and std.ascii.eqlIgnoreCase(line[0..prefix.len], prefix)) {
            const val_str = std.mem.trim(u8, line[prefix.len..], " \t");
            return std.fmt.parseInt(usize, val_str, 10) catch 0;
        }
    }
    return 0;
}

pub const TcpState = enum {
    closed,
    listen,
    syn_received,
    established,
    close_wait,
    last_ack,
    time_wait,
};

pub const TcpAction = enum {
    none,
    send_syn_ack,
    send_ack,
    send_data_and_fin,
    send_fin_ack,
    retransmit,
    reset,
};

pub const TcpConnection = struct {
    state: TcpState = .closed,
    local_port: u16 = 0,
    remote_port: u16 = 0,
    remote_ip: [4]u8 = [_]u8{ 0, 0, 0, 0 },
    remote_mac: [6]u8 = [_]u8{ 0, 0, 0, 0, 0, 0 },
    local_seq: u32 = 0,
    remote_seq: u32 = 0,
    http_served: bool = false,
    last_tx_timestamp_ns: u64 = 0,
    retransmit_attempts: u8 = 0,
    last_flags_sent: u16 = 0,
    tx_seq_start: u32 = 0,
    last_payload: [1460]u8 = @splat(0),
    last_payload_len: usize = 0,
    rx_buffer: [2048]u8 = @splat(0),
    rx_len: usize = 0,

    pub fn matches(self: *const TcpConnection, src_ip: [4]u8, src_port: u16) bool {
        if (self.state == .closed or self.state == .listen) return false;
        return std.mem.eql(u8, &self.remote_ip, &src_ip) and self.remote_port == src_port;
    }

    pub fn reset(self: *TcpConnection) void {
        self.state = .closed;
        self.local_port = 0;
        self.remote_port = 0;
        @memset(&self.remote_ip, 0);
        @memset(&self.remote_mac, 0);
        self.local_seq = 0;
        self.remote_seq = 0;
        self.http_served = false;
        self.last_tx_timestamp_ns = 0;
        self.retransmit_attempts = 0;
        self.last_flags_sent = 0;
        self.tx_seq_start = 0;
        self.last_payload_len = 0;
        self.rx_len = 0;
    }

    pub fn checkRetransmit(self: *TcpConnection, now_ns: u64) ?TcpAction {
        if (self.state != .syn_received and self.state != .last_ack and self.state != .established) return null;
        if (self.last_tx_timestamp_ns == 0) return null;
        if (now_ns >= self.last_tx_timestamp_ns + TCP_RETRANSMIT_TIMEOUT_NS) {
            if (self.retransmit_attempts < 3) {
                self.retransmit_attempts += 1;
                self.last_tx_timestamp_ns = now_ns;
                return .retransmit;
            } else {
                self.reset();
                return .reset;
            }
        }
        return null;
    }

    pub fn listen(self: *TcpConnection, port: u16) void {
        self.reset();
        self.local_port = port;
        self.state = .listen;
    }

    /// Handles an incoming TCP segment, updates state machine, and determines reply action
    pub fn handleSegment(
        self: *TcpConnection,
        src_ip: [4]u8,
        src_mac: [6]u8,
        header: *const wire.TcpHeader,
        payload: []const u8,
    ) TcpAction {
        const flags = header.getFlags();
        const incoming_seq = header.getSeqNum();
        const incoming_ack = header.getAckNum();

        if ((flags & wire.TCP_FLAG_RST) != 0) {
            self.reset();
            return .none;
        }

        switch (self.state) {
            .listen => {
                if ((flags & wire.TCP_FLAG_SYN) != 0 and (flags & wire.TCP_FLAG_ACK) == 0) {
                    self.remote_ip = src_ip;
                    self.remote_mac = src_mac;
                    self.remote_port = header.getSrcPort();
                    self.remote_seq = incoming_seq +% 1;
                    self.local_seq = generateIsn(self.local_port, src_ip, self.remote_port);
                    self.state = .syn_received;
                    return .send_syn_ack;
                }
            },

            .syn_received => {
                if ((flags & wire.TCP_FLAG_ACK) != 0 and (flags & wire.TCP_FLAG_SYN) == 0) {
                    if (incoming_ack == self.local_seq +% 1 and incoming_seq == self.remote_seq) {
                        self.local_seq +%= 1;
                        self.state = .established;
                        self.retransmit_attempts = 0;
                        self.last_tx_timestamp_ns = 0;
                        return .none;
                    }
                }
            },

            .established => {
                if ((flags & wire.TCP_FLAG_ACK) != 0) {
                    if ((incoming_ack -% self.local_seq) < 0x8000_0000) {
                        self.retransmit_attempts = 0;
                        self.last_tx_timestamp_ns = 0;
                    }
                }

                if (payload.len > 0) {
                    if (incoming_seq != self.remote_seq) {
                        return .send_ack;
                    }
                    const copy_len = @min(payload.len, self.rx_buffer.len - self.rx_len);
                    @memcpy(self.rx_buffer[self.rx_len .. self.rx_len + copy_len], payload[0..copy_len]);
                    self.rx_len += copy_len;
                    self.remote_seq +%= @intCast(copy_len);

                    const rx_slice = self.rx_buffer[0..self.rx_len];
                    if (!self.http_served) {
                        if (std.mem.indexOf(u8, rx_slice, "\r\n\r\n")) |hdr_end| {
                            const content_len = parseContentLength(rx_slice[0..hdr_end]);
                            const body_start = hdr_end + 4;
                            if (rx_slice.len - body_start >= content_len) {
                                self.http_served = true;
                                self.state = .last_ack;
                                return .send_data_and_fin;
                            }
                        }
                    }

                    return .send_ack;
                }

                if ((flags & wire.TCP_FLAG_FIN) != 0) {
                    self.remote_seq +%= 1;
                    self.state = .last_ack;
                    return .send_fin_ack;
                }
            },

            .last_ack => {
                if ((flags & wire.TCP_FLAG_ACK) != 0 and incoming_ack == self.local_seq) {
                    self.state = .closed;
                    self.retransmit_attempts = 0;
                    self.last_tx_timestamp_ns = 0;
                    return .none;
                }
            },

            else => {},
        }

        return .none;
    }

    /// Builds a TCP segment with current connection sequence and acknowledgment numbers
    pub fn buildSegment(
        self: *TcpConnection,
        flags: u16,
        payload: []const u8,
        out_buf: []u8,
        now_ns: u64,
    ) usize {
        const tcp_hdr_len = @sizeOf(wire.TcpHeader);
        if (out_buf.len < tcp_hdr_len + payload.len) return 0;

        self.tx_seq_start = self.local_seq;
        self.last_flags_sent = flags;
        self.last_tx_timestamp_ns = now_ns;
        self.last_payload_len = @min(payload.len, self.last_payload.len);
        if (self.last_payload_len > 0) {
            @memcpy(self.last_payload[0..self.last_payload_len], payload[0..self.last_payload_len]);
        }

        const hdr: *wire.TcpHeader = @ptrCast(@alignCast(out_buf[0..tcp_hdr_len].ptr));
        hdr.setSrcPort(self.local_port);
        hdr.setDstPort(self.remote_port);
        hdr.setSeqNum(self.local_seq);
        hdr.setAckNum(self.remote_seq);
        hdr.setHeaderLengthAndFlags(tcp_hdr_len, flags);
        hdr.setWindowSize(64240);
        hdr.checksum = [_]u8{ 0, 0 };
        hdr.urgent_ptr = [_]u8{ 0, 0 };

        if (payload.len > 0) {
            @memcpy(out_buf[tcp_hdr_len .. tcp_hdr_len + payload.len], payload);
        }

        const total_len = tcp_hdr_len + payload.len;

        // Advance local sequence number for SYN, FIN, and payload bytes
        if ((flags & wire.TCP_FLAG_SYN) != 0) {
            // local_seq updated on transition
        }
        if (payload.len > 0) {
            self.local_seq +%= @intCast(payload.len);
        }
        if ((flags & wire.TCP_FLAG_FIN) != 0) {
            self.local_seq +%= 1;
        }

        return total_len;
    }

    /// Retransmits the last transmitted TCP segment per RFC 6298
    pub fn retransmitSegment(
        self: *TcpConnection,
        out_buf: []u8,
        now_ns: u64,
    ) usize {
        const tcp_hdr_len = @sizeOf(wire.TcpHeader);
        const payload = self.last_payload[0..self.last_payload_len];
        if (out_buf.len < tcp_hdr_len + payload.len) return 0;

        const hdr: *wire.TcpHeader = @ptrCast(@alignCast(out_buf[0..tcp_hdr_len].ptr));
        hdr.setSrcPort(self.local_port);
        hdr.setDstPort(self.remote_port);
        hdr.setSeqNum(self.tx_seq_start);
        hdr.setAckNum(self.remote_seq);
        hdr.setHeaderLengthAndFlags(tcp_hdr_len, self.last_flags_sent);
        hdr.setWindowSize(64240);
        hdr.checksum = [_]u8{ 0, 0 };
        hdr.urgent_ptr = [_]u8{ 0, 0 };

        if (payload.len > 0) {
            @memcpy(out_buf[tcp_hdr_len .. tcp_hdr_len + payload.len], payload);
        }

        self.last_tx_timestamp_ns = now_ns;
        return tcp_hdr_len + payload.len;
    }
};

test "TcpConnection 3-way handshake and HTTP request" {
    var conn = TcpConnection{};
    conn.listen(80);
    try std.testing.expectEqual(TcpState.listen, conn.state);

    var syn_hdr: wire.TcpHeader = std.mem.zeroes(wire.TcpHeader);
    syn_hdr.setSrcPort(54321);
    syn_hdr.setDstPort(80);
    syn_hdr.setSeqNum(1000);
    syn_hdr.setHeaderLengthAndFlags(20, wire.TCP_FLAG_SYN);

    const act1 = conn.handleSegment([_]u8{ 10, 0, 2, 2 }, [_]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0xAA }, &syn_hdr, "");
    try std.testing.expectEqual(TcpAction.send_syn_ack, act1);
    try std.testing.expectEqual(TcpState.syn_received, conn.state);

    var seg_buf: [128]u8 = undefined;
    const len1 = conn.buildSegment(wire.TCP_FLAG_SYN | wire.TCP_FLAG_ACK, "", &seg_buf, 1_000_000);
    try std.testing.expect(len1 >= 20);

    // Timeout check before 200ms
    try std.testing.expectEqual(@as(?TcpAction, null), conn.checkRetransmit(1_000_000 + 100_000_000));
    // Timeout check after 200ms triggers retransmission
    const act_rexmit = conn.checkRetransmit(1_000_000 + 201_000_000);
    try std.testing.expectEqual(@as(?TcpAction, .retransmit), act_rexmit);

    var ack_hdr: wire.TcpHeader = std.mem.zeroes(wire.TcpHeader);
    ack_hdr.setSrcPort(54321);
    ack_hdr.setDstPort(80);
    ack_hdr.setSeqNum(1001);
    ack_hdr.setAckNum(conn.local_seq +% 1);
    ack_hdr.setHeaderLengthAndFlags(20, wire.TCP_FLAG_ACK);

    const act2 = conn.handleSegment([_]u8{ 10, 0, 2, 2 }, [_]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0xAA }, &ack_hdr, "");
    try std.testing.expectEqual(TcpAction.none, act2);
    try std.testing.expectEqual(TcpState.established, conn.state);
    try std.testing.expectEqual(@as(u8, 0), conn.retransmit_attempts);
}
