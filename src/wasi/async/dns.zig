//! async/dns.zig - Asynchronous DNS Resolver with Thread Pool and Memory Cache
const std = @import("std");
const builtin = @import("builtin");
const os = @import("os.zig");
const is_unsupported = os.is_unsupported;
const addrinfo_win = os.addrinfo_win;
const sockaddr_in_win = os.sockaddr_in_win;
const sockaddr_in6_win = os.sockaddr_in6_win;
const getaddrinfo = os.getaddrinfo;
const freeaddrinfo = os.freeaddrinfo;
const addrinfo_posix = os.addrinfo_posix;
const c_net = os.c_net;
const telemetry = @import("../../debug/telemetry.zig");
const BlockingMutex = @import("../../module.zig").BlockingMutex;

const MAX_DNS_CACHE_ENTRIES: usize = 1024;
const DNS_CACHE_TTL_MS: u64 = 60_000;

pub fn resolveHostName(raw_host: []const u8, port: u16, addr_out: *std.Io.net.IpAddress) !void {
    const host = if (raw_host.len >= 2 and raw_host[0] == '[' and raw_host[raw_host.len - 1] == ']')
        raw_host[1 .. raw_host.len - 1]
    else
        raw_host;

    if (std.Io.net.IpAddress.parseLiteral(host)) |addr| {
        addr_out.* = addr;
        addr_out.setPort(port);
        return;
    } else |_| {}

    var host_buf: [256]u8 = undefined;
    if (host.len >= host_buf.len) return error.HostNotFound;
    @memcpy(host_buf[0..host.len], host);
    host_buf[host.len] = 0;

    var port_buf: [16]u8 = undefined;
    const port_str = try std.fmt.bufPrint(&port_buf, "{d}\x00", .{port});

    if (comptime builtin.os.tag == .windows) {
        var hints: addrinfo_win = undefined;
        @memset(std.mem.asBytes(&hints), 0);
        hints.ai_family = 0; // AF_UNSPEC (IPv4 and IPv6)
        hints.ai_socktype = 1; // SOCK_STREAM
        hints.ai_protocol = 6; // IPPROTO_TCP

        var res: ?*addrinfo_win = null;
        const rc = getaddrinfo(host_buf[0..host.len].ptr, port_str.ptr, &hints, &res);
        if (rc != 0) return error.HostNotFound;
        defer freeaddrinfo(res);

        var curr = res;
        while (curr) |r| : (curr = r.ai_next) {
            if (r.ai_family == 2) { // AF_INET
                const sin = @as(*sockaddr_in_win, @ptrCast(@alignCast(r.ai_addr)));
                addr_out.* = .{
                    .ip4 = .{
                        .bytes = @bitCast(sin.sin_addr.S_un.S_addr),
                        .port = port,
                    },
                };
                return;
            } else if (r.ai_family == 23) { // AF_INET6
                const sin6 = @as(*sockaddr_in6_win, @ptrCast(@alignCast(r.ai_addr)));
                addr_out.* = .{
                    .ip6 = .{
                        .bytes = sin6.sin6_addr.u.Byte,
                        .port = port,
                        .flow = sin6.sin6_flowinfo,
                    },
                };
                return;
            }
        }
    } else {
        var hints: addrinfo_posix = undefined;
        @memset(std.mem.asBytes(&hints), 0);
        hints.family = 0; // AF_UNSPEC (IPv4 and IPv6)
        hints.socktype = @intCast(std.posix.SOCK.STREAM);
        hints.protocol = @intCast(std.posix.IPPROTO.TCP);

        var res: ?*addrinfo_posix = null;
        const rc = c_net.getaddrinfo(host_buf[0..host.len].ptr, port_str.ptr, &hints, &res);
        if (rc != 0) return error.HostNotFound;
        defer c_net.freeaddrinfo(res);

        var curr = res;
        while (curr) |r| : (curr = r.next) {
            if (r.family == @as(i32, @intCast(std.posix.AF.INET))) {
                if (r.addr) |raw_addr| {
                    const sin = @as(*const std.posix.sockaddr.in, @ptrCast(@alignCast(raw_addr)));
                    addr_out.* = .{
                        .ip4 = .{
                            .bytes = @bitCast(sin.addr),
                            .port = port,
                        },
                    };
                    return;
                }
            } else if (r.family == @as(i32, @intCast(std.posix.AF.INET6))) {
                if (r.addr) |raw_addr| {
                    const sin6 = @as(*const std.posix.sockaddr.in6, @ptrCast(@alignCast(raw_addr)));
                    addr_out.* = .{
                        .ip6 = .{
                            .bytes = sin6.addr,
                            .port = port,
                            .flow = sin6.flowinfo,
                        },
                    };
                    return;
                }
            }
        }
    }
    return error.HostNotFound;
}

fn currentTimestampMs() u64 {
    return @intCast(@max(@as(i128, 0), @divTrunc(telemetry.getNsTimestamp(), 1_000_000)));
}

pub const AsyncDnsResolver = struct {
    pub const ResolveCallback = *const fn (std.mem.Allocator, ?std.Io.net.IpAddress, ?anyerror, ?*anyopaque) void;

    pub const CacheEntry = struct {
        ip_addr: std.Io.net.IpAddress,
        timestamp_ms: u64,
        last_used_ms: u64,
    };

    const Request = struct {
        callback_allocator: std.mem.Allocator,
        host: []u8,
        port: u16,
        cb: ResolveCallback,
        ctx: ?*anyopaque = null,
    };

    const RequestNode = struct {
        req: Request,
        next: ?*RequestNode = null,
    };

    var active_threads = std.atomic.Value(usize).init(0);
    pub var pending_requests_count = std.atomic.Value(usize).init(0);
    var queue_mutex: BlockingMutex = .{};
    var pending_requests_head: ?*RequestNode = null;
    var pending_requests_tail: ?*RequestNode = null;

    var cache_mutex: BlockingMutex = .{};
    var dns_cache: ?std.StringHashMap(CacheEntry) = null;

    fn lockQueue() void {
        queue_mutex.lock();
    }

    fn unlockQueue() void {
        queue_mutex.unlock();
    }

    fn lockCache() void {
        cache_mutex.lock();
    }

    fn unlockCache() void {
        cache_mutex.unlock();
    }

    fn pushRequest(node: *RequestNode) void {
        if (pending_requests_tail) |tail| {
            tail.next = node;
            pending_requests_tail = node;
        } else {
            pending_requests_head = node;
            pending_requests_tail = node;
        }
    }

    fn popRequest() ?*RequestNode {
        const node = pending_requests_head orelse return null;
        pending_requests_head = node.next;
        if (pending_requests_head == null) {
            pending_requests_tail = null;
        }
        node.next = null;
        return node;
    }

    fn removeRequest(node: *RequestNode) bool {
        var prev: ?*RequestNode = null;
        var curr = pending_requests_head;
        while (curr) |c| {
            if (c == node) {
                if (prev) |p| {
                    p.next = c.next;
                } else {
                    pending_requests_head = c.next;
                }
                if (pending_requests_tail == c) {
                    pending_requests_tail = prev;
                }
                c.next = null;
                return true;
            }
            prev = c;
            curr = c.next;
        }
        return false;
    }

    fn evictCacheIfFullLocked(cache: *std.StringHashMap(CacheEntry), now_ms: u64) void {
        if (cache.count() < MAX_DNS_CACHE_ENTRIES) return;
        // First purge expired entries
        while (cache.count() >= MAX_DNS_CACHE_ENTRIES) {
            var expired_key: ?[]const u8 = null;
            var oldest_key: ?[]const u8 = null;
            var oldest_used: u64 = std.math.maxInt(u64);
            var it = cache.iterator();
            while (it.next()) |entry| {
                if (now_ms >= entry.value_ptr.timestamp_ms and now_ms - entry.value_ptr.timestamp_ms >= DNS_CACHE_TTL_MS) {
                    expired_key = entry.key_ptr.*;
                    break;
                }
                if (entry.value_ptr.last_used_ms <= oldest_used) {
                    oldest_used = entry.value_ptr.last_used_ms;
                    oldest_key = entry.key_ptr.*;
                }
            }
            const evict_key = expired_key orelse oldest_key orelse break;
            if (cache.fetchRemove(evict_key)) |removed| {
                std.heap.page_allocator.free(removed.key);
            } else {
                break;
            }
        }
    }

    fn worker() void {
        while (true) {
            lockQueue();
            const node_opt = popRequest();
            if (node_opt) |node| {
                unlockQueue();

                var ip_addr: std.Io.net.IpAddress = undefined;
                if (resolveHostName(node.req.host, node.req.port, &ip_addr)) |_| {
                    const now_ms = currentTimestampMs();
                    lockCache();
                    if (dns_cache) |*cache| {
                        if (cache.getPtr(node.req.host)) |entry| {
                            entry.ip_addr = ip_addr;
                            entry.timestamp_ms = now_ms;
                            entry.last_used_ms = now_ms;
                        } else {
                            evictCacheIfFullLocked(cache, now_ms);
                            if (std.heap.page_allocator.dupe(u8, node.req.host)) |host_copy| {
                                cache.put(host_copy, .{
                                    .ip_addr = ip_addr,
                                    .timestamp_ms = now_ms,
                                    .last_used_ms = now_ms,
                                }) catch {
                                    std.heap.page_allocator.free(host_copy);
                                };
                            } else |_| {}
                        }
                    }
                    unlockCache();
                    node.req.cb(node.req.callback_allocator, ip_addr, null, node.req.ctx);
                } else |err| {
                    node.req.cb(node.req.callback_allocator, null, err, node.req.ctx);
                }

                std.heap.page_allocator.free(node.req.host);
                std.heap.page_allocator.destroy(node);
                _ = pending_requests_count.fetchSub(1, .release);
            } else {
                _ = active_threads.fetchSub(1, .release);
                unlockQueue();
                break;
            }
        }
    }

    pub fn resolveAsync(allocator: std.mem.Allocator, host: []const u8, port: u16, cb: ResolveCallback, ctx: ?*anyopaque) !void {
        const current_time_ms: u64 = currentTimestampMs();
        lockCache();
        if (dns_cache == null) {
            dns_cache = std.StringHashMap(CacheEntry).init(std.heap.page_allocator);
        }
        if (dns_cache.?.getPtr(host)) |entry| {
            if (current_time_ms >= entry.timestamp_ms and current_time_ms - entry.timestamp_ms < DNS_CACHE_TTL_MS) {
                entry.last_used_ms = current_time_ms;
                var final_ip = entry.ip_addr;
                final_ip.setPort(port);
                unlockCache();
                cb(allocator, final_ip, null, ctx);
                return;
            }
        }
        unlockCache();

        if (pending_requests_count.load(.acquire) >= 256) {
            return error.TooManyPendingDnsRequests;
        }
        _ = pending_requests_count.fetchAdd(1, .release);
        errdefer _ = pending_requests_count.fetchSub(1, .release);

        const host_dup = try std.heap.page_allocator.dupe(u8, host);
        errdefer std.heap.page_allocator.free(host_dup);

        const node = try std.heap.page_allocator.create(RequestNode);
        errdefer std.heap.page_allocator.destroy(node);
        node.* = .{
            .req = .{
                .callback_allocator = allocator,
                .host = host_dup,
                .port = port,
                .cb = cb,
                .ctx = ctx,
            },
            .next = null,
        };

        lockQueue();
        var spawned_err: ?anyerror = null;
        pushRequest(node);

        while (true) {
            const cur_threads = active_threads.load(.acquire);
            if (cur_threads >= 16) break;
            if (active_threads.cmpxchgWeak(cur_threads, cur_threads + 1, .acq_rel, .acquire) == null) {
                const thread = std.Thread.spawn(.{}, worker, .{}) catch |err| {
                    _ = active_threads.fetchSub(1, .release);
                    _ = removeRequest(node);
                    spawned_err = err;
                    break;
                };
                thread.detach();
                break;
            }
        }
        unlockQueue();
        if (spawned_err) |err| {
            return err;
        }
    }

    pub fn shutdownResolver() void {
        lockQueue();
        defer unlockQueue();

        while (popRequest()) |node| {
            node.req.cb(node.req.callback_allocator, null, error.OperationAborted, node.req.ctx);
            std.heap.page_allocator.free(node.req.host);
            std.heap.page_allocator.destroy(node);
            _ = pending_requests_count.fetchSub(1, .release);
        }

        lockCache();
        if (dns_cache) |*cache| {
            var it = cache.keyIterator();
            while (it.next()) |k| {
                std.heap.page_allocator.free(k.*);
            }
            cache.deinit();
            dns_cache = null;
        }
        unlockCache();
    }
};
