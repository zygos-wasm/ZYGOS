const std = @import("std");
const virtio_net = @import("drivers/virtio_net.zig");
const pit = @import("pit.zig");
const net = @import("net/net.zig");

pub fn sendGratuitousArp(vnet: *virtio_net.VirtioNet) bool {
    var arp_frame: [42]u8 align(4) = @splat(0);
    @memset(arp_frame[0..6], 0xFF);
    @memcpy(arp_frame[6..12], &vnet.mac_address);
    arp_frame[12] = 0x08;
    arp_frame[13] = 0x06;
    const arp_hdr: *net.wire.ArpHeader = @ptrCast(@alignCast(arp_frame[14..42].ptr));
    arp_hdr.hw_type = [_]u8{ 0x00, 0x01 };
    arp_hdr.proto_type = [_]u8{ 0x08, 0x00 };
    arp_hdr.hw_len = 6;
    arp_hdr.proto_len = 4;
    arp_hdr.setOpcode(net.wire.ARP_OP_REQUEST);
    arp_hdr.sender_mac = vnet.mac_address;
    arp_hdr.sender_ip = [_]u8{ 10, 0, 2, 15 };
    arp_hdr.target_mac = [_]u8{ 0, 0, 0, 0, 0, 0 };
    arp_hdr.target_ip = [_]u8{ 10, 0, 2, 15 };
    if (vnet.sendPacket(&arp_frame)) |_| {
        return true;
    } else |_| {
        return false;
    }
}

pub fn runNetworkPollLoop(
    vnet: *virtio_net.VirtioNet,
    tcpip_stack: *net.TcpIpStack,
    has_virtio: bool,
    is_bare_metal: bool,
) noreturn {
    var rx_buf: [1514]u8 align(16) = undefined;
    var tx_buf: [1514]u8 align(16) = undefined;
    while (true) {
        if (has_virtio) {
            const raw_ns = pit.getTimestampNs();
            const now_ns: u64 = if (raw_ns > 0) @intCast(raw_ns) else 0;
            if (vnet.pollPacket(&rx_buf)) |pkt_len| {
                if (tcpip_stack.processPacketWithTime(rx_buf[0..pkt_len], &tx_buf, now_ns)) |resp_len| {
                    vnet.sendPacket(tx_buf[0..resp_len]) catch {};
                }
            }
            if (tcpip_stack.pollTimeouts(now_ns, &tx_buf)) |timeout_len| {
                vnet.sendPacket(tx_buf[0..timeout_len]) catch {};
            }
        }
        if (is_bare_metal) {
            std.atomic.spinLoopHint();
        }
    }
}
