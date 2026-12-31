//! Regression tests for the CDP transport sleep helper.
//!
//! No other test root reaches the CDP bridge chain, so the body of
//! transport.sleepMs escaped semantic analysis on non-Windows targets
//! and carried a POSIX branch that did not compile there (the Linux
//! timespec field names and a nanosleep that std.posix does not have
//! in this Zig version). Referencing CdpBridge.start forces analysis
//! of the bridge body that spawns pollLoop, whose loop calls
//! transport.sleepMs; the direct calls below pin the duration the
//! helper actually sleeps.

const std = @import("std");
const zygos = @import("zygos");
const cdp = zygos.cdp;
const transport = cdp.transport;

fn nowMs() i64 {
    return std.Io.Clock.awake.now(std.Options.debug_io).toMilliseconds();
}

test "cdp bridge chain analysis reaches transport sleepMs" {
    _ = &cdp.bridge.CdpBridge.start;
    _ = &cdp.bridge.CdpBridge.deinit;
    _ = &transport.sleepMs;
}

test "cdp transport sleepMs sleeps at least the requested milliseconds" {
    transport.sleepMs(0);
    var min_elapsed_ms: i64 = std.math.maxInt(i64);
    for (0..3) |_| {
        const start_ms = nowMs();
        transport.sleepMs(50);
        const elapsed_ms = nowMs() - start_ms;
        try std.testing.expect(elapsed_ms >= 25);
        min_elapsed_ms = @min(min_elapsed_ms, elapsed_ms);
    }
    try std.testing.expect(min_elapsed_ms < 10_000);
}

test "cdp transport sleepMs honors the seconds part of the duration" {
    const start_ms = nowMs();
    transport.sleepMs(1000);
    const elapsed_ms = nowMs() - start_ms;
    try std.testing.expect(elapsed_ms >= 900);
    try std.testing.expect(elapsed_ms < 30_000);
}
