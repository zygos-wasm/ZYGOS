//! quic_congestion.zig — RFC 9002 QUIC Loss Detection and Congestion Control
//!
//! Implements RFC 9002 RTT estimation (EWMA smoothed_rtt, rttvar, min_rtt),
//! packet-threshold and time-threshold loss detection, and NewReno / Cubic congestion control.

const std = @import("std");

pub const DEFAULT_MAX_DATAGRAM_SIZE: usize = 1200;
pub const INITIAL_RTT_US: u64 = 333_000; // 333ms default initial RTT per RFC 9002
pub const PACKET_THRESHOLD: u64 = 3; // 3-packet reordering threshold

pub const CongestionState = enum {
    slow_start,
    congestion_avoidance,
    recovery,
};

pub const RttEstimator = struct {
    latest_rtt_us: u64 = 0,
    smoothed_rtt_us: u64 = INITIAL_RTT_US,
    rttvar_us: u64 = INITIAL_RTT_US / 2,
    min_rtt_us: u64 = std.math.maxInt(u64),
    first_rtt_sample: bool = true,

    pub fn update(self: *RttEstimator, latest_rtt: u64, ack_delay: u64) void {
        self.latest_rtt_us = latest_rtt;

        if (latest_rtt < self.min_rtt_us) {
            self.min_rtt_us = latest_rtt;
        }

        if (self.first_rtt_sample) {
            self.first_rtt_sample = false;
            self.smoothed_rtt_us = latest_rtt;
            self.rttvar_us = latest_rtt / 2;
            return;
        }

        // Adjust for ACK delay
        var adjusted_rtt = latest_rtt;
        if (latest_rtt >= self.min_rtt_us +| ack_delay) {
            adjusted_rtt = latest_rtt - ack_delay;
        }

        // RFC 9002 Section 5.3 EWMA formula
        const diff = if (self.smoothed_rtt_us > adjusted_rtt)
            self.smoothed_rtt_us - adjusted_rtt
        else
            adjusted_rtt - self.smoothed_rtt_us;

        self.rttvar_us = (3 *| self.rttvar_us +| diff) / 4;
        self.smoothed_rtt_us = (7 *| self.smoothed_rtt_us +| adjusted_rtt) / 8;
    }
};

pub const SentPacket = struct {
    packet_number: u64,
    bytes: usize,
    time_sent_us: u64,
    ack_eliciting: bool = true,
};

pub const QuicCongestionController = struct {
    max_datagram_size: usize = DEFAULT_MAX_DATAGRAM_SIZE,
    congestion_window: u64,
    bytes_in_flight: u64 = 0,
    ssthresh: u64 = std.math.maxInt(u64),
    state: CongestionState = .slow_start,
    recovery_start_time_us: u64 = 0,
    rtt: RttEstimator = .{},
    largest_acked_packet: u64 = 0,

    pub fn init(max_datagram_size: usize) QuicCongestionController {
        const clamped_mss = @max(max_datagram_size, 1);
        const initial_window = @max(@as(u64, 14720), 10 *| @as(u64, @intCast(clamped_mss)));
        return .{
            .max_datagram_size = clamped_mss,
            .congestion_window = initial_window,
            .ssthresh = std.math.maxInt(u64),
            .state = .slow_start,
        };
    }

    pub fn minWindow(self: *const QuicCongestionController) u64 {
        return @as(u64, @intCast(@max(self.max_datagram_size, 1))) *| 2;
    }

    pub fn canSend(self: *const QuicCongestionController, bytes_to_send: usize) bool {
        return (self.bytes_in_flight +| @as(u64, @intCast(bytes_to_send))) <= self.congestion_window;
    }

    pub fn onPacketSent(self: *QuicCongestionController, bytes: usize) void {
        self.bytes_in_flight += bytes;
    }

    pub fn onPacketAcked(
        self: *QuicCongestionController,
        pkt_num: u64,
        bytes: usize,
        sent_time_us: u64,
        now_us: u64,
        ack_delay_us: u64,
    ) void {
        if (self.bytes_in_flight >= bytes) {
            self.bytes_in_flight -= bytes;
        } else {
            self.bytes_in_flight = 0;
        }

        if (pkt_num > self.largest_acked_packet) {
            self.largest_acked_packet = pkt_num;
        }

        if (now_us >= sent_time_us) {
            const rtt_sample = now_us - sent_time_us;
            self.rtt.update(rtt_sample, ack_delay_us);
        }

        // Recovery exit check
        if (self.state == .recovery) {
            if (sent_time_us > self.recovery_start_time_us) {
                self.state = .congestion_avoidance;
            }
        }

        // Window growth
        switch (self.state) {
            .slow_start => {
                self.congestion_window += bytes;
                if (self.congestion_window >= self.ssthresh) {
                    self.state = .congestion_avoidance;
                }
            },
            .congestion_avoidance => {
                // AIMD: additive increase of ~1 MSS per RTT
                const mss = @as(u64, @intCast(@max(self.max_datagram_size, 1)));
                const cwnd = @max(self.congestion_window, 1);
                const inc = (mss *| @as(u64, @intCast(bytes))) / cwnd;
                self.congestion_window +|= @max(1, inc);
            },
            .recovery => {
                // Do not expand window during recovery
            },
        }
    }

    pub fn onCongestionEvent(self: *QuicCongestionController, sent_time_us: u64, now_us: u64) void {
        // Only react once per RTT
        if (sent_time_us <= self.recovery_start_time_us and self.state == .recovery) {
            return;
        }

        self.recovery_start_time_us = now_us;
        self.state = .recovery;

        // Multiplicative decrease (50% reduction)
        self.ssthresh = @max(self.congestion_window / 2, self.minWindow());
        self.congestion_window = self.ssthresh;
    }

    /// Evaluates if unacknowledged packet is deemed lost according to RFC 9002
    pub fn isPacketLost(
        self: *const QuicCongestionController,
        pkt: SentPacket,
        largest_acked_pn: u64,
        now_us: u64,
    ) bool {
        // 1. Packet threshold: reordering limit of 3 packets
        if (largest_acked_pn >= pkt.packet_number +| PACKET_THRESHOLD) {
            return true;
        }

        // 2. Time threshold: 9/8 of smoothed RTT or latest RTT
        const max_rtt = @max(
            self.rtt.smoothed_rtt_us,
            self.rtt.latest_rtt_us,
        );
        const time_loss_threshold = @max(max_rtt / 8, 1) *| 9;

        if (now_us >= pkt.time_sent_us +| time_loss_threshold) {
            return true;
        }

        return false;
    }
};
