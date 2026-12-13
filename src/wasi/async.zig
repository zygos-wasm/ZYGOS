//! async.zig - ZYGOS Asynchronous Host System Network & Event System Facade
const std = @import("std");
const builtin = @import("builtin");

// Submodule exports
pub const os = @import("async/os.zig");
pub const firewall = @import("async/firewall.zig");
pub const socket = @import("async/socket.zig");
pub const migration = @import("async/migration.zig");
pub const dns = @import("async/dns.zig");
pub const tls = @import("async/tls.zig");
pub const reactor = @import("async/reactor.zig");

// Re-exports preserving 100% public API compatibility
pub const is_unsupported = os.is_unsupported;
pub const WasiNetError = firewall.WasiNetError;
pub const NetworkConfig = firewall.NetworkConfig;
pub const Firewall = firewall.Firewall;
pub const ConnectionPool = firewall.ConnectionPool;
pub const AsyncSocket = socket.AsyncSocket;
pub const TLSSecretsState = tls.TLSSecretsState;
pub const AsyncDnsResolver = dns.AsyncDnsResolver;
pub const Socks5 = tls.Socks5;
pub const AsyncSocketStream = tls.AsyncSocketStream;
pub const TlsContext = tls.TlsContext;
pub const TlsConnection = tls.TlsConnection;
pub const EventLoop = reactor.EventLoop;

test {
    @import("std").testing.refAllDecls(@This());
}
