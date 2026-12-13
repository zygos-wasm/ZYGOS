//! stack.zig — Freestanding Zero-Copy TCP/IP Network Stack for ZYGOS Ring 0
//!
//! Provides deterministic ARP resolution, IPv4 routing, ICMP Ping echo,
//! and TCP HTTP/1.1 response dispatching over VirtIO-Net Ethernet frames.

const std = @import("std");
const wire = @import("wire.zig");
const tcp = @import("tcp.zig");

pub const HTTP_RESPONSE_DEFAULT: []const u8 =
    "HTTP/1.1 200 OK\r\n" ++
    "Content-Type: text/plain\r\n" ++
    "Server: ZYGOS-Unikernel/1.0\r\n" ++
    "Content-Length: 40\r\n" ++
    "Connection: close\r\n\r\n" ++
    "Hello from ZYGOS Bare-Metal Unikernel!\r\n";

pub const TcpIpStack = struct {
    mac_address: [6]u8 = [_]u8{ 0x52, 0x54, 0x00, 0x12, 0x34, 0x56 },
    ip_address: [4]u8 = [_]u8{ 10, 0, 2, 15 }, // Standard QEMU Usermode default IPv4
    gateway_ip: [4]u8 = [_]u8{ 10, 0, 2, 2 },
    subnet_mask: [4]u8 = [_]u8{ 255, 255, 255, 0 },
    http_port: u16 = 80,
    connections: [tcp.MAX_CONCURRENT_CONNECTIONS]tcp.TcpConnection = @splat(.{}),
    next_poll_idx: usize = 0,
    wasm_handler: ?*const fn (method: []const u8, path: []const u8, out_buf: []u8) usize = null,

    pub fn init(mac: [6]u8, ip: [4]u8, gateway: [4]u8, http_port: u16) TcpIpStack {
        var s = TcpIpStack{
            .mac_address = mac,
            .ip_address = ip,
            .gateway_ip = gateway,
            .http_port = http_port,
        };
        for (&s.connections) |*conn| {
            conn.reset();
        }
        return s;
    }

    pub fn findOrCreateConnection(self: *TcpIpStack, src_ip: [4]u8, src_port: u16, is_syn: bool) ?*tcp.TcpConnection {
        for (&self.connections) |*conn| {
            if (conn.matches(src_ip, src_port)) {
                return conn;
            }
        }
        if (!is_syn) return null;

        for (&self.connections) |*conn| {
            if (conn.state == .closed or conn.state == .time_wait) {
                conn.listen(self.http_port);
                return conn;
            }
        }
        return null;
    }

    /// Processes an incoming Ethernet frame and writes a response frame to out_buf if needed
    pub fn processPacket(self: *TcpIpStack, frame: []const u8, out_buf: []u8) ?usize {
        return self.processPacketWithTime(frame, out_buf, 0);
    }

    /// Processes an incoming Ethernet frame with explicit timestamp for TCP retransmission tracking
    pub fn processPacketWithTime(self: *TcpIpStack, frame: []const u8, out_buf: []u8, now_ns: u64) ?usize {
        const eth_len = @sizeOf(wire.EthernetHeader);
        if (frame.len < eth_len) return null;

        const eth: *const wire.EthernetHeader = @ptrCast(@alignCast(frame[0..eth_len].ptr));

        // Filter destination MAC (accept broadcast FF:FF:FF:FF:FF:FF or our own MAC)
        const is_broadcast = std.mem.eql(u8, &eth.dst_mac, &[_]u8{ 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF });
        const is_ours = std.mem.eql(u8, &eth.dst_mac, &self.mac_address);
        if (!is_broadcast and !is_ours) return null;

        const ethertype = eth.getEtherType();

        // 1. ARP Protocol (0x0806)
        if (ethertype == wire.ETHERTYPE_ARP) {
            return self.processArp(frame[eth_len..], eth.src_mac, out_buf);
        }

        // 2. IPv4 Protocol (0x0800)
        if (ethertype == wire.ETHERTYPE_IPV4) {
            return self.processIpv4(frame[eth_len..], eth.src_mac, out_buf, now_ns);
        }

        return null;
    }

    fn processArp(self: *TcpIpStack, arp_data: []const u8, src_mac: [6]u8, out_buf: []u8) ?usize {
        const arp_len = @sizeOf(wire.ArpHeader);
        if (arp_data.len < arp_len) return null;

        const arp: *const wire.ArpHeader = @ptrCast(@alignCast(arp_data[0..arp_len].ptr));

        if (wire.readBe16(&arp.hw_type) != 1 or wire.readBe16(&arp.proto_type) != wire.ETHERTYPE_IPV4 or
            arp.hw_len != 6 or arp.proto_len != 4)
        {
            return null;
        }
        // Check if ARP Request for our IP address
        if (arp.getOpcode() != wire.ARP_OP_REQUEST) return null;
        if (!std.mem.eql(u8, &arp.target_ip, &self.ip_address)) return null;

        const eth_len = @sizeOf(wire.EthernetHeader);
        const total_reply_len = eth_len + arp_len;
        if (out_buf.len < total_reply_len) return null;

        // Ethernet Header
        const out_eth: *wire.EthernetHeader = @ptrCast(@alignCast(out_buf[0..eth_len].ptr));
        out_eth.dst_mac = src_mac;
        out_eth.src_mac = self.mac_address;
        out_eth.setEtherType(wire.ETHERTYPE_ARP);

        // ARP Reply Header
        const out_arp: *wire.ArpHeader = @ptrCast(@alignCast(out_buf[eth_len..total_reply_len].ptr));
        out_arp.hw_type = arp.hw_type;
        out_arp.proto_type = arp.proto_type;
        out_arp.hw_len = 6;
        out_arp.proto_len = 4;
        out_arp.setOpcode(wire.ARP_OP_REPLY);
        out_arp.sender_mac = self.mac_address;
        out_arp.sender_ip = self.ip_address;
        out_arp.target_mac = arp.sender_mac;
        out_arp.target_ip = arp.sender_ip;

        return total_reply_len;
    }

    fn processIpv4(self: *TcpIpStack, ip_data: []const u8, src_mac: [6]u8, out_buf: []u8, now_ns: u64) ?usize {
        const ip_len = @sizeOf(wire.Ipv4Header);
        if (ip_data.len < ip_len) return null;

        const ip_hdr: *const wire.Ipv4Header = @ptrCast(@alignCast(ip_data[0..ip_len].ptr));
        if ((ip_hdr.ver_ihl >> 4) != 4) return null;
        const ihl_bytes = @as(usize, ip_hdr.ver_ihl & 0x0F) * 4;
        if (ihl_bytes < ip_len) return null;

        // Accept packets addressed to our IP or local subnet broadcast
        const is_our_ip = std.mem.eql(u8, &ip_hdr.dst_ip, &self.ip_address);
        const is_broadcast = std.mem.eql(u8, &ip_hdr.dst_ip, &[_]u8{ 255, 255, 255, 255 });
        if (!is_our_ip and !is_broadcast) return null;

        const total_ip_len = ip_hdr.getTotalLength();
        if (total_ip_len < ihl_bytes or ip_data.len < total_ip_len) return null;

        // Reject fragmented IPv4 packets (MF flag 0x2000 or non-zero fragment offset 0x1FFF)
        const flags_frag = wire.readBe16(&ip_hdr.flags_frag);
        if ((flags_frag & 0x3FFF) != 0) return null;

        // Verify IPv4 Header Checksum across full IHL header
        if (wire.computeInternetChecksum(ip_data[0..ihl_bytes]) != 0) return null;

        const ip_payload = ip_data[ihl_bytes..total_ip_len];

        // 1. ICMP Protocol (Ping Echo Request)
        if (ip_hdr.protocol == wire.IP_PROTO_ICMP) {
            return self.processIcmp(ip_payload, ip_hdr.src_ip, src_mac, out_buf);
        }

        // 2. TCP Protocol (HTTP Server)
        if (ip_hdr.protocol == wire.IP_PROTO_TCP) {
            return self.processTcp(ip_payload, ip_hdr.src_ip, src_mac, out_buf, now_ns);
        }

        return null;
    }

    fn processIcmp(self: *TcpIpStack, icmp_data: []const u8, src_ip: [4]u8, src_mac: [6]u8, out_buf: []u8) ?usize {
        const icmp_hdr_len = @sizeOf(wire.IcmpHeader);
        if (icmp_data.len < icmp_hdr_len) return null;
        if (wire.computeInternetChecksum(icmp_data) != 0) return null;

        const icmp_in: *const wire.IcmpHeader = @ptrCast(@alignCast(icmp_data[0..icmp_hdr_len].ptr));
        if (icmp_in.type != 8) return null;

        const eth_len = @sizeOf(wire.EthernetHeader);
        const ip_len = @sizeOf(wire.Ipv4Header);
        const total_len = eth_len + ip_len + icmp_data.len;
        if (out_buf.len < total_len) return null;

        // Ethernet
        const out_eth: *wire.EthernetHeader = @ptrCast(@alignCast(out_buf[0..eth_len].ptr));
        out_eth.dst_mac = src_mac;
        out_eth.src_mac = self.mac_address;
        out_eth.setEtherType(wire.ETHERTYPE_IPV4);

        // IPv4
        const out_ip: *wire.Ipv4Header = @ptrCast(@alignCast(out_buf[eth_len .. eth_len + ip_len].ptr));
        out_ip.* = .{
            .ver_ihl = 0x45,
            .tos = 0,
            .total_len = [_]u8{ 0, 0 },
            .id = [_]u8{ 0, 0 },
            .flags_frag = [_]u8{ 0x40, 0 },
            .ttl = 64,
            .protocol = wire.IP_PROTO_ICMP,
            .checksum = [_]u8{ 0, 0 },
            .src_ip = self.ip_address,
            .dst_ip = src_ip,
        };
        out_ip.setTotalLength(@intCast(ip_len + icmp_data.len));
        out_ip.calculateAndSetChecksum();

        // ICMP Echo Reply (type 0)
        const icmp_out_buf = out_buf[eth_len + ip_len .. total_len];
        @memcpy(icmp_out_buf, icmp_data);
        const out_icmp: *wire.IcmpHeader = @ptrCast(@alignCast(icmp_out_buf.ptr));
        out_icmp.type = 0;
        out_icmp.code = 0;
        out_icmp.checksum = [_]u8{ 0, 0 };
        const icmp_csum = wire.computeInternetChecksum(icmp_out_buf);
        wire.writeBe16(&out_icmp.checksum, icmp_csum);

        return total_len;
    }

    pub fn parseHttpRequest(raw: []const u8) struct { method: []const u8, path: []const u8 } {
        var method: []const u8 = "GET";
        var path: []const u8 = "/";
        if (std.mem.indexOfScalar(u8, raw, ' ')) |sp1| {
            method = raw[0..sp1];
            const rest = raw[sp1 + 1 ..];
            if (std.mem.indexOfScalar(u8, rest, ' ')) |sp2| {
                path = rest[0..sp2];
            } else if (std.mem.indexOf(u8, rest, "\r\n")) |crlf| {
                path = rest[0..crlf];
            } else {
                path = rest;
            }
        }
        return .{ .method = method, .path = path };
    }

    fn processTcp(self: *TcpIpStack, tcp_data: []const u8, src_ip: [4]u8, src_mac: [6]u8, out_buf: []u8, now_ns: u64) ?usize {
        const tcp_hdr_len = @sizeOf(wire.TcpHeader);
        if (tcp_data.len < tcp_hdr_len) return null;

        const tcp_hdr: *const wire.TcpHeader = @ptrCast(@alignCast(tcp_data[0..tcp_hdr_len].ptr));
        const dst_port = tcp_hdr.getDstPort();
        if (dst_port != self.http_port) return null;

        const header_bytes = tcp_hdr.getHeaderLength();
        if (header_bytes < tcp_hdr_len or tcp_data.len < header_bytes) return null;

        // Verify TCP Segment Checksum over IPv4 pseudo-header
        if (wire.computeTcpChecksum(src_ip, self.ip_address, tcp_data) != 0) return null;

        const payload = tcp_data[header_bytes..];
        const flags = tcp_hdr.getFlags();
        const is_syn = (flags & wire.TCP_FLAG_SYN) != 0 and (flags & wire.TCP_FLAG_ACK) == 0;

        const conn = self.findOrCreateConnection(src_ip, tcp_hdr.getSrcPort(), is_syn) orelse return null;
        const action = conn.handleSegment(src_ip, src_mac, tcp_hdr, payload);

        return switch (action) {
            .send_syn_ack => self.sendTcpPacket(conn, src_ip, src_mac, wire.TCP_FLAG_SYN | wire.TCP_FLAG_ACK, "", out_buf, now_ns),
            .send_ack => self.sendTcpPacket(conn, src_ip, src_mac, wire.TCP_FLAG_ACK, "", out_buf, now_ns),
            .send_data_and_fin => blk: {
                if (self.wasm_handler) |handler| {
                    var response_buf: [1460]u8 = undefined;
                    const req = parseHttpRequest(conn.rx_buffer[0..conn.rx_len]);
                    const len = handler(req.method, req.path, &response_buf);
                    break :blk self.sendTcpPacket(conn, src_ip, src_mac, wire.TCP_FLAG_PSH | wire.TCP_FLAG_ACK | wire.TCP_FLAG_FIN, response_buf[0..len], out_buf, now_ns);
                }
                break :blk self.sendTcpPacket(conn, src_ip, src_mac, wire.TCP_FLAG_PSH | wire.TCP_FLAG_ACK | wire.TCP_FLAG_FIN, HTTP_RESPONSE_DEFAULT, out_buf, now_ns);
            },
            .send_fin_ack => self.sendTcpPacket(conn, src_ip, src_mac, wire.TCP_FLAG_FIN | wire.TCP_FLAG_ACK, "", out_buf, now_ns),
            else => null,
        };
    }

    pub fn pollTimeouts(self: *TcpIpStack, now_ns: u64, out_buf: []u8) ?usize {
        const count = self.connections.len;
        for (0..count) |offset| {
            const idx = (self.next_poll_idx + offset) % count;
            const conn = &self.connections[idx];
            const action = conn.checkRetransmit(now_ns) orelse continue;
            if (action == .retransmit) {
                self.next_poll_idx = (idx + 1) % count;
                return self.retransmitTcpPacket(conn, out_buf, now_ns);
            }
        }
        return null;
    }

    fn retransmitTcpPacket(
        self: *TcpIpStack,
        conn: *tcp.TcpConnection,
        out_buf: []u8,
        now_ns: u64,
    ) ?usize {
        const eth_len = @sizeOf(wire.EthernetHeader);
        const ip_len = @sizeOf(wire.Ipv4Header);
        const tcp_hdr_len = @sizeOf(wire.TcpHeader);
        const tcp_segment_len = tcp_hdr_len + conn.last_payload_len;
        const total_frame_len = eth_len + ip_len + tcp_segment_len;

        if (out_buf.len < total_frame_len) return null;

        // Ethernet
        const out_eth: *wire.EthernetHeader = @ptrCast(@alignCast(out_buf[0..eth_len].ptr));
        out_eth.dst_mac = conn.remote_mac;
        out_eth.src_mac = self.mac_address;
        out_eth.setEtherType(wire.ETHERTYPE_IPV4);

        // IPv4
        const out_ip: *wire.Ipv4Header = @ptrCast(@alignCast(out_buf[eth_len .. eth_len + ip_len].ptr));
        out_ip.* = .{
            .ver_ihl = 0x45,
            .tos = 0,
            .total_len = [_]u8{ 0, 0 },
            .id = [_]u8{ 0, 0 },
            .flags_frag = [_]u8{ 0x40, 0 },
            .ttl = 64,
            .protocol = wire.IP_PROTO_TCP,
            .checksum = [_]u8{ 0, 0 },
            .src_ip = self.ip_address,
            .dst_ip = conn.remote_ip,
        };
        out_ip.setTotalLength(@intCast(ip_len + tcp_segment_len));
        out_ip.calculateAndSetChecksum();

        // TCP Segment Retransmission
        const tcp_out_buf = out_buf[eth_len + ip_len .. total_frame_len];
        _ = conn.retransmitSegment(tcp_out_buf, now_ns);

        // Calculate TCP Checksum
        const tcp_csum = wire.computeTcpChecksum(self.ip_address, conn.remote_ip, tcp_out_buf);
        const out_tcp: *wire.TcpHeader = @ptrCast(@alignCast(tcp_out_buf[0..tcp_hdr_len].ptr));
        wire.writeBe16(&out_tcp.checksum, tcp_csum);

        return total_frame_len;
    }

    fn sendTcpPacket(
        self: *TcpIpStack,
        conn: *tcp.TcpConnection,
        dst_ip: [4]u8,
        dst_mac: [6]u8,
        flags: u16,
        payload: []const u8,
        out_buf: []u8,
        now_ns: u64,
    ) ?usize {
        const eth_len = @sizeOf(wire.EthernetHeader);
        const ip_len = @sizeOf(wire.Ipv4Header);
        const tcp_hdr_len = @sizeOf(wire.TcpHeader);
        const tcp_segment_len = tcp_hdr_len + payload.len;
        const total_frame_len = eth_len + ip_len + tcp_segment_len;

        if (out_buf.len < total_frame_len) return null;

        // Ethernet
        const out_eth: *wire.EthernetHeader = @ptrCast(@alignCast(out_buf[0..eth_len].ptr));
        out_eth.dst_mac = dst_mac;
        out_eth.src_mac = self.mac_address;
        out_eth.setEtherType(wire.ETHERTYPE_IPV4);

        // IPv4
        const out_ip: *wire.Ipv4Header = @ptrCast(@alignCast(out_buf[eth_len .. eth_len + ip_len].ptr));
        out_ip.* = .{
            .ver_ihl = 0x45,
            .tos = 0,
            .total_len = [_]u8{ 0, 0 },
            .id = [_]u8{ 0, 0 },
            .flags_frag = [_]u8{ 0x40, 0 },
            .ttl = 64,
            .protocol = wire.IP_PROTO_TCP,
            .checksum = [_]u8{ 0, 0 },
            .src_ip = self.ip_address,
            .dst_ip = dst_ip,
        };
        out_ip.setTotalLength(@intCast(ip_len + tcp_segment_len));
        out_ip.calculateAndSetChecksum();

        // TCP Segment
        const tcp_out_buf = out_buf[eth_len + ip_len .. total_frame_len];
        _ = conn.buildSegment(flags, payload, tcp_out_buf, now_ns);

        // Calculate TCP Checksum (over pseudo-header + segment)
        const tcp_csum = wire.computeTcpChecksum(self.ip_address, dst_ip, tcp_out_buf);
        const out_tcp: *wire.TcpHeader = @ptrCast(@alignCast(tcp_out_buf[0..tcp_hdr_len].ptr));
        wire.writeBe16(&out_tcp.checksum, tcp_csum);

        return total_frame_len;
    }
};

test "TcpIpStack parseHttpRequest and dispatch" {
    const req = TcpIpStack.parseHttpRequest("GET /calc?val=5 HTTP/1.1\r\nHost: 10.0.2.15\r\n\r\n");
    try std.testing.expectEqualStrings("GET", req.method);
    try std.testing.expectEqualStrings("/calc?val=5", req.path);
}
