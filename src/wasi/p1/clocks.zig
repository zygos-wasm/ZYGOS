const std = @import("std");
const builtin = @import("builtin");
const vm = @import("../../vm.zig");
const types = @import("../../types.zig");
const errors = @import("../../errors.zig");
const p1_types = @import("types.zig");
const fs_io = @import("fs_io.zig");
const Value = types.Value;
const Store = vm.Store;
const WasmError = errors.WasmError;
const WasiError = p1_types.WasiError;
const WasiContext = p1_types.WasiContext;
const getMemory = fs_io.getMemory;

pub fn wasi_random_get(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    _ = allocator;
    const buf_ptr = @as(u32, @bitCast(args[0].i32));
    const buf_len = @as(u32, @bitCast(args[1].i32));

    const mem = getMemory(store) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    };

    if (@as(u64, buf_ptr) + @as(u64, buf_len) > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    const target_buf = mem[buf_ptr .. buf_ptr + buf_len];

    if (store.record_replay) |rr| {
        if (rr.mode == .replay) {
            rr.replayRandom(target_buf) catch {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                return;
            };
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
            return;
        }
    }

    const backend_opt = p1_types.resolveHostBackend(userdata, store);
    if (store.wasi_ctx == null or (backend_opt != null and @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?))).nested_forward_all)) {
        if (backend_opt) |backend| {
            if (backend.random_get_fn) |cb| {
                const rc = cb(backend.opaque_ctx, target_buf);
                if (rc == @backingInt(WasiError.success)) {
                    if (store.record_replay) |rr| {
                        if (rr.mode == .record) {
                            const interp_mod = @import("../../vm/interpreter.zig");
                            if (interp_mod.active_interpreter) |interp| {
                                rr.recordWasiCallStart(interp);
                            }
                            rr.recordRandom(target_buf) catch {
                                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                                return;
                            };
                        }
                    }
                }
                results[0] = .{ .i32 = @intCast(rc) };
                return;
            }
        }
    }

    const ctx_ptr = store.wasi_ctx;
    if (ctx_ptr == null) {
        if (comptime builtin.os.tag == .windows) {
            const bcrypt = struct {
                pub extern "bcrypt" fn BCryptGenRandom(hAlgorithm: ?*anyopaque, pbBuffer: [*]u8, cbBuffer: u32, dwFlags: u32) callconv(.winapi) c_long;
            };
            const status = bcrypt.BCryptGenRandom(null, target_buf.ptr, @intCast(target_buf.len), 2);
            if (status != 0) {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                return;
            }
        } else if (comptime builtin.os.tag == .linux) {
            var filled: usize = 0;
            while (filled < target_buf.len) {
                const rc = std.os.linux.getrandom(target_buf.ptr + filled, target_buf.len - filled, 0);
                const err_code = std.os.linux.errno(rc);
                if (err_code == .INTR) continue;
                if (err_code != .SUCCESS or rc == 0) {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                    return;
                }
                filled += rc;
            }
        } else {
            var io_rand = std.Random.IoSource{ .io = std.Options.debug_io };
            io_rand.interface().bytes(target_buf);
        }
        if (store.record_replay) |rr| {
            if (rr.mode == .record) {
                const interp_mod = @import("../../vm/interpreter.zig");
                if (interp_mod.active_interpreter) |interp| {
                    rr.recordWasiCallStart(interp);
                }
                rr.recordRandom(target_buf) catch {
                    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                    return;
                };
            }
        }
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
        return;
    }
    const ctx = @as(*WasiContext, @ptrCast(@alignCast(ctx_ptr.?)));

    if (ctx.prng) |*prng| {
        const interp_mod = @import("../../vm/interpreter.zig");
        const tid = if (interp_mod.active_interpreter) |interp| interp.thread_id else @as(i32, 0);

        if (tid == 0) {
            prng.random().bytes(target_buf);
        } else {
            ctx.prng_mutex.lock();
            defer ctx.prng_mutex.unlock();

            const seed = if (ctx.prng_seed > 0) ctx.prng_seed else 42;
            const gpre_opt = ctx.thread_prngs.getOrPut(tid) catch null;
            if (gpre_opt) |gpre| {
                if (!gpre.found_existing) {
                    gpre.value_ptr.* = std.Random.DefaultPrng.init(seed ^ @as(u64, @bitCast(@as(i64, tid))));
                }
                gpre.value_ptr.random().bytes(target_buf);
            } else {
                var fallback_prng = std.Random.DefaultPrng.init(seed ^ @as(u64, @bitCast(@as(i64, tid))));
                fallback_prng.random().bytes(target_buf);
            }
        }
    } else {
        const io = std.Options.debug_io;
        var io_rand = std.Random.IoSource{ .io = io };
        const rand = io_rand.interface();
        rand.bytes(target_buf);
    }

    if (store.record_replay) |rr| {
        if (rr.mode == .record) {
            const interp_mod = @import("../../vm/interpreter.zig");
            if (interp_mod.active_interpreter) |interp| {
                rr.recordWasiCallStart(interp);
            }
            rr.recordRandom(target_buf) catch {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                return;
            };
        }
    }

    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
}

fn readHostClock(clock_id: i32) !u64 {
    switch (clock_id) {
        0 => {
            if (comptime builtin.os.tag == .windows) {
                const kernel32 = struct {
                    const FILETIME = extern struct {
                        dwLowDateTime: u32,
                        dwHighDateTime: u32,
                    };
                    extern "kernel32" fn GetSystemTimePreciseAsFileTime(lpSystemTimeAsFileTime: *FILETIME) callconv(.winapi) void;
                };
                var ft: kernel32.FILETIME = undefined;
                kernel32.GetSystemTimePreciseAsFileTime(&ft);
                const ft64 = (@as(u64, ft.dwHighDateTime) << 32) | @as(u64, ft.dwLowDateTime);
                const epoch_diff: u64 = 116444736000000000;
                return if (ft64 > epoch_diff) (ft64 - epoch_diff) * 100 else 0;
            } else if (comptime (builtin.os.tag == .linux or builtin.os.tag == .macos)) {
                var ts: std.c.timespec = undefined;
                if (std.c.clock_gettime(std.posix.CLOCK.REALTIME, &ts) == 0) {
                    return @as(u64, @intCast(@max(0, ts.sec))) * 1_000_000_000 + @as(u64, @intCast(@max(0, ts.nsec)));
                } else {
                    return 0;
                }
            } else {
                return @intCast(@max(0, @import("../../pal/pal.zig").nanoTimestamp()));
            }
        },
        1, 2, 3 => {
            if (comptime (builtin.os.tag == .linux or builtin.os.tag == .macos)) {
                const clk = switch (clock_id) {
                    1 => std.posix.CLOCK.MONOTONIC,
                    2 => std.posix.CLOCK.PROCESS_CPUTIME_ID,
                    3 => std.posix.CLOCK.THREAD_CPUTIME_ID,
                    else => unreachable,
                };
                var ts: std.c.timespec = undefined;
                if (std.c.clock_gettime(clk, &ts) == 0) {
                    return @as(u64, @intCast(@max(0, ts.sec))) * 1_000_000_000 + @as(u64, @intCast(@max(0, ts.nsec)));
                }
            }
            return @import("../../debug/telemetry.zig").getNsTimestamp();
        },
        else => return error.InvalidClock,
    }
}

pub fn wasi_clock_time_get(
    userdata: ?*anyopaque,
    allocator: std.mem.Allocator,
    store: *Store,
    args: []const Value,
    results: []Value,
) WasmError!void {
    _ = allocator;
    const clock_id = args[0].i32;
    const precision = @as(u64, @bitCast(args[1].i64));
    const time_ptr = @as(u32, @bitCast(args[2].i32));

    const mem = getMemory(store) orelse {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    };

    if (@as(u64, time_ptr) + 8 > mem.len) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    if (store.record_replay) |rr| {
        if (rr.mode == .replay) {
            const time = rr.replayClock() catch {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                return;
            };
            std.mem.writeInt(u64, mem[time_ptr..][0..8], time, .little);
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
            return;
        }
    }

    if (clock_id < 0 or clock_id > 3) {
        results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
        return;
    }

    const backend_opt = p1_types.resolveHostBackend(userdata, store);
    if (store.wasi_ctx == null or (backend_opt != null and @as(*WasiContext, @ptrCast(@alignCast(store.wasi_ctx.?))).nested_forward_all)) {
        if (backend_opt) |backend| {
            if (backend.clock_time_get_fn) |cb| {
                var host_ts: u64 = 0;
                const rc = cb(backend.opaque_ctx, @intCast(clock_id), precision, &host_ts);
                if (rc == @backingInt(WasiError.success)) {
                    std.mem.writeInt(u64, mem[time_ptr..][0..8], host_ts, .little);
                    if (store.record_replay) |rr| {
                        if (rr.mode == .record) {
                            const interp_mod = @import("../../vm/interpreter.zig");
                            if (interp_mod.active_interpreter) |interp| {
                                rr.recordWasiCallStart(interp);
                            }
                            rr.recordClock(host_ts) catch {
                                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                                return;
                            };
                        }
                    }
                }
                results[0] = .{ .i32 = @intCast(rc) };
                return;
            }
        }
    }

    var t: u64 = 0;
    if (store.wasi_ctx) |ctx_ptr| {
        const ctx = @as(*WasiContext, @ptrCast(@alignCast(ctx_ptr)));
        const atomic64 = @import("../../sync/atomic64.zig");
        if (ctx.is_deterministic_time or atomic64.loadPtr(u64, &ctx.virtual_clock_base, .acquire) > 0) {
            t = atomic64.rmwPtr(u64, &ctx.virtual_clock_base, .Add, ctx.virtual_clock_step, .seq_cst) + ctx.virtual_clock_step;
        } else {
            t = readHostClock(clock_id) catch {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
                return;
            };
        }
    } else {
        t = readHostClock(clock_id) catch {
            results[0] = .{ .i32 = @intCast(@backingInt(WasiError.inval)) };
            return;
        };
    }

    std.mem.writeInt(u64, mem[time_ptr..][0..8], t, .little);

    if (store.record_replay) |rr| {
        if (rr.mode == .record) {
            const interp_mod = @import("../../vm/interpreter.zig");
            if (interp_mod.active_interpreter) |interp| {
                rr.recordWasiCallStart(interp);
            }
            rr.recordClock(t) catch {
                results[0] = .{ .i32 = @intCast(@backingInt(WasiError.io)) };
                return;
            };
        }
    }

    results[0] = .{ .i32 = @intCast(@backingInt(WasiError.success)) };
}

test "wasi_random_get and wasi_clock_time_get record and replay roundtrip" {
    const allocator = std.testing.allocator;
    const record_replay = @import("../../vm/record_replay.zig");

    var store = Store.init(allocator);
    defer store.deinit();
    const mem_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store.mems.append(allocator, mem_inst);
    const mod = @import("../../module.zig").Module{ .allocator = allocator };
    var mem_addrs = [_]u32{0};
    var inst = vm.Instance{
        .store = &store,
        .module = &mod,
        .allocator = allocator,
        .mem_addrs = &mem_addrs,
    };
    store.active_instance = &inst;

    const rr = try record_replay.RecordReplayManager.init(allocator, .record);
    defer rr.deinit();
    store.record_replay = rr;

    var res_rand: [1]Value = .{.{ .i32 = -1 }};
    try wasi_random_get(null, allocator, &store, &.{ .{ .i32 = 0 }, .{ .i32 = 16 } }, &res_rand);
    try std.testing.expectEqual(@as(i32, 0), res_rand[0].i32);
    var recorded_rand: [16]u8 = undefined;
    @memcpy(&recorded_rand, store.mems.items[0].data[0..16]);

    var res_clk: [1]Value = .{.{ .i32 = -1 }};
    try wasi_clock_time_get(null, allocator, &store, &.{ .{ .i32 = 0 }, .{ .i64 = 1000 }, .{ .i32 = 32 } }, &res_clk);
    try std.testing.expectEqual(@as(i32, 0), res_clk[0].i32);
    const recorded_clk = std.mem.readInt(u64, store.mems.items[0].data[32..40], .little);

    @memset(store.mems.items[0].data[0..64], 0);
    rr.mode = .replay;
    rr.current_replay_idx = 0;

    try wasi_random_get(null, allocator, &store, &.{ .{ .i32 = 0 }, .{ .i32 = 16 } }, &res_rand);
    try std.testing.expectEqual(@as(i32, 0), res_rand[0].i32);
    try std.testing.expectEqualSlices(u8, &recorded_rand, store.mems.items[0].data[0..16]);

    try wasi_clock_time_get(null, allocator, &store, &.{ .{ .i32 = 0 }, .{ .i64 = 1000 }, .{ .i32 = 32 } }, &res_clk);
    try std.testing.expectEqual(@as(i32, 0), res_clk[0].i32);
    try std.testing.expectEqual(recorded_clk, std.mem.readInt(u64, store.mems.items[0].data[32..40], .little));
}

test "wasi_clock_time_get accepts a timestamp ending exactly at the memory end" {
    const allocator = std.testing.allocator;

    var store = Store.init(allocator);
    defer store.deinit();
    const mem_inst = try vm.MemoryInstance.init(allocator, .{ .min = 1, .max = 1 });
    try store.mems.append(allocator, mem_inst);
    const mod = @import("../../module.zig").Module{ .allocator = allocator };
    var mem_addrs = [_]u32{0};
    var inst = vm.Instance{
        .store = &store,
        .module = &mod,
        .allocator = allocator,
        .mem_addrs = &mem_addrs,
    };
    store.active_instance = &inst;

    // The 8-byte timestamp occupies the last 8 bytes of the page: a
    // write ending exactly at the memory end is in bounds.
    const time_ptr: i32 = @intCast(mem_inst.data.len - 8);
    var res: [1]Value = .{.{ .i32 = -1 }};
    try wasi_clock_time_get(null, allocator, &store, &.{ .{ .i32 = 0 }, .{ .i64 = 0 }, .{ .i32 = time_ptr } }, &res);
    try std.testing.expectEqual(@as(i32, 0), res[0].i32);
    const written = std.mem.readInt(u64, mem_inst.data[mem_inst.data.len - 8 ..][0..8], .little);
    try std.testing.expect(written != 0);
}
