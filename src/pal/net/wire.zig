//! wire.zig — Wire Format Parsing & Internet Checksums for ZYGOS Freestanding TCP/IP
//!
//! Provides big-endian wire-order serializers, deserializers, and RFC 1071 / RFC 793
//! checksum algorithms for Ethernet, ARP, IPv4, ICMP, and TCP protocol headers.

const std = @import("std");

pub const ETHERTYPE_IPV4: u16 = 0x0800;
pub const ETHERTYPE_ARP: u16 = 0x0806;

pub const IP_PROTO_ICMP: u8 = 1;
pub const IP_PROTO_TCP: u8 = 6;
pub const IP_PROTO_UDP: u8 = 17;

pub const ARP_OP_REQUEST: u16 = 1;
pub const ARP_OP_REPLY: u16 = 2;

pub const TCP_FLAG_FIN: u16 = 1 << 0;
pub const TCP_FLAG_SYN: u16 = 1 << 1;
pub const TCP_FLAG_RST: u16 = 1 << 2;
pub const TCP_FLAG_PSH: u16 = 1 << 3;
pub const TCP_FLAG_ACK: u16 = 1 << 4;
pub const TCP_FLAG_URG: u16 = 1 << 5;

pub inline fn readBe16(b: *const [2]u8) u16 {
    return (@as(u16, b[0]) << 8) | b[1];
}

pub inline fn writeBe16(b: *[2]u8, val: u16) void {
    b[0] = @truncate(val >> 8);
    b[1] = @truncate(val);
}

pub inline fn readBe32(b: *const [4]u8) u32 {
    return (@as(u32, b[0]) << 24) |
        (@as(u32, b[1]) << 16) |
        (@as(u32, b[2]) << 8) |
        b[3];
}

pub inline fn writeBe32(b: *[4]u8, val: u32) void {
    b[0] = @truncate(val >> 24);
    b[1] = @truncate(val >> 16);
    b[2] = @truncate(val >> 8);
    b[3] = @truncate(val);
}

/// Standard Internet Checksum (RFC 1071) over contiguous byte buffer
pub fn computeInternetChecksum(data: []const u8) u16 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i + 1 < data.len) : (i += 2) {
        const word = (@as(u32, data[i]) << 8) | data[i + 1];
        sum += word;
    }
    if (i < data.len) {
        sum += @as(u32, data[i]) << 8;
    }
    while ((sum >> 16) != 0) {
        sum = (sum & 0xFFFF) + (sum >> 16);
    }
    return ~@as(u16, @truncate(sum));
}

/// Computes TCP Pseudo-Header Checksum (RFC 793) including Source IP, Destination IP,
/// protocol number, TCP segment length and TCP header + payload.
pub fn computeTcpChecksum(src_ip: [4]u8, dst_ip: [4]u8, tcp_segment: []const u8) u16 {
    var sum: u32 = 0;
    // Source IPv4
    sum += (@as(u32, src_ip[0]) << 8) | src_ip[1];
    sum += (@as(u32, src_ip[2]) << 8) | src_ip[3];
    // Destination IPv4
    sum += (@as(u32, dst_ip[0]) << 8) | dst_ip[1];
    sum += (@as(u32, dst_ip[2]) << 8) | dst_ip[3];
    // Protocol (6 for TCP)
    sum += @as(u32, IP_PROTO_TCP);
    // Segment Length
    sum += @as(u32, @truncate(tcp_segment.len));

    var i: usize = 0;
    while (i + 1 < tcp_segment.len) : (i += 2) {
        const word = (@as(u32, tcp_segment[i]) << 8) | tcp_segment[i + 1];
        sum += word;
    }
    if (i < tcp_segment.len) {
        sum += @as(u32, tcp_segment[i]) << 8;
    }
    while ((sum >> 16) != 0) {
        sum = (sum & 0xFFFF) + (sum >> 16);
    }
    return ~@as(u16, @truncate(sum));
}

pub const EthernetHeader = extern struct {
    dst_mac: [6]u8,
    src_mac: [6]u8,
    ethertype: [2]u8,

    pub fn getEtherType(self: *const EthernetHeader) u16 {
        return readBe16(&self.ethertype);
    }

    pub fn setEtherType(self: *EthernetHeader, val: u16) void {
        writeBe16(&self.ethertype, val);
    }
};

comptime {
    std.debug.assert(@sizeOf(EthernetHeader) == 14);
}

pub const ArpHeader = extern struct {
    hw_type: [2]u8,
    proto_type: [2]u8,
    hw_len: u8 = 6,
    proto_len: u8 = 4,
    opcode: [2]u8,
    sender_mac: [6]u8,
    sender_ip: [4]u8,
    target_mac: [6]u8,
    target_ip: [4]u8,

    pub fn getOpcode(self: *const ArpHeader) u16 {
        return readBe16(&self.opcode);
    }

    pub fn setOpcode(self: *ArpHeader, val: u16) void {
        writeBe16(&self.opcode, val);
    }
};

comptime {
    std.debug.assert(@sizeOf(ArpHeader) == 28);
}

pub const Ipv4Header = extern struct {
    ver_ihl: u8 = 0x45, // Version 4, IHL 5 (20 bytes)
    tos: u8 = 0,
    total_len: [2]u8,
    id: [2]u8 = [_]u8{ 0, 0 },
    flags_frag: [2]u8 = [_]u8{ 0x40, 0 }, // Don't fragment
    ttl: u8 = 64,
    protocol: u8,
    checksum: [2]u8 = [_]u8{ 0, 0 },
    src_ip: [4]u8,
    dst_ip: [4]u8,

    pub fn getTotalLength(self: *const Ipv4Header) u16 {
        return readBe16(&self.total_len);
    }

    pub fn setTotalLength(self: *Ipv4Header, val: u16) void {
        writeBe16(&self.total_len, val);
    }

    pub fn calculateAndSetChecksum(self: *Ipv4Header) void {
        self.checksum = [_]u8{ 0, 0 };
        const bytes = std.mem.asBytes(self);
        const csum = computeInternetChecksum(bytes);
        writeBe16(&self.checksum, csum);
    }
};

comptime {
    std.debug.assert(@sizeOf(Ipv4Header) == 20);
}

pub const IcmpHeader = extern struct {
    type: u8,
    code: u8 = 0,
    checksum: [2]u8 = [_]u8{ 0, 0 },
    identifier: [2]u8,
    sequence: [2]u8,
};

comptime {
    std.debug.assert(@sizeOf(IcmpHeader) == 8);
}

pub const TcpHeader = extern struct {
    src_port: [2]u8,
    dst_port: [2]u8,
    seq_num: [4]u8,
    ack_num: [4]u8,
    offset_flags: [2]u8,
    window_size: [2]u8,
    checksum: [2]u8 = [_]u8{ 0, 0 },
    urgent_ptr: [2]u8 = [_]u8{ 0, 0 },

    pub fn getSrcPort(self: *const TcpHeader) u16 {
        return readBe16(&self.src_port);
    }

    pub fn setSrcPort(self: *TcpHeader, val: u16) void {
        writeBe16(&self.src_port, val);
    }

    pub fn getDstPort(self: *const TcpHeader) u16 {
        return readBe16(&self.dst_port);
    }

    pub fn setDstPort(self: *TcpHeader, val: u16) void {
        writeBe16(&self.dst_port, val);
    }

    pub fn getSeqNum(self: *const TcpHeader) u32 {
        return readBe32(&self.seq_num);
    }

    pub fn setSeqNum(self: *TcpHeader, val: u32) void {
        writeBe32(&self.seq_num, val);
    }

    pub fn getAckNum(self: *const TcpHeader) u32 {
        return readBe32(&self.ack_num);
    }

    pub fn setAckNum(self: *TcpHeader, val: u32) void {
        writeBe32(&self.ack_num, val);
    }

    pub fn getHeaderLength(self: *const TcpHeader) usize {
        const raw = readBe16(&self.offset_flags);
        const data_offset_words = (raw >> 12) & 0x0F;
        return @as(usize, data_offset_words) * 4;
    }

    pub fn getFlags(self: *const TcpHeader) u16 {
        const raw = readBe16(&self.offset_flags);
        return raw & 0x01FF;
    }

    pub fn setHeaderLengthAndFlags(self: *TcpHeader, header_bytes: usize, flags: u16) void {
        const words: u16 = @intCast(header_bytes / 4);
        const raw = (words << 12) | (flags & 0x01FF);
        writeBe16(&self.offset_flags, raw);
    }

    pub fn setWindowSize(self: *TcpHeader, val: u16) void {
        writeBe16(&self.window_size, val);
    }
};

comptime {
    std.debug.assert(@sizeOf(TcpHeader) == 20);
}
