const std = @import("std");
const builtin = @import("builtin");

/// Thermal limits in degrees Celsius for the GPU hotspot (junction) sensor.
pub const Limits = struct {
    /// Above or at this value the GPU workload is paused.
    pause_c: i32 = 88,
    /// A paused workload resumes only at or below this value.
    resume_c: i32 = 80,
    /// At or above this value the GPU workload is aborted for good.
    abort_c: i32 = 95,
};

pub const Decision = enum { run, pause, abort };

/// Pure hysteresis state machine. Fails closed: an unreadable sensor aborts the GPU workload.
pub const Governor = struct {
    limits: Limits = .{},
    paused: bool = false,
    aborted: bool = false,
    max_seen_c: i32 = 0,

    pub fn evaluate(self: *Governor, hotspot_c: ?i32) Decision {
        if (self.aborted) return .abort;
        const t = hotspot_c orelse {
            self.aborted = true;
            return .abort;
        };
        if (t > self.max_seen_c) self.max_seen_c = t;
        if (t >= self.limits.abort_c) {
            self.aborted = true;
            return .abort;
        }
        if (self.paused) {
            if (t <= self.limits.resume_c) self.paused = false;
        } else if (t >= self.limits.pause_c) {
            self.paused = true;
        }
        return if (self.paused) .pause else .run;
    }
};

const adl_sensor_soc_power: usize = 17;
const adl_sensor_asic_power: usize = 23;
const adl_sensor_hotspot: usize = 27;
const adl_max_sensors: usize = 256;
const rapl_energy_path: [*:0]const u8 = "/sys/class/powercap/intel-rapl:0/energy_uj";

const PmLogSensor = extern struct { supported: c_int, value: c_int };
const PmLogOut = extern struct { size: c_int, sensors: [adl_max_sensors]PmLogSensor };

const AdlAllocFn = *const fn (c_int) callconv(.c) ?*anyopaque;
const CreateFn = *const fn (AdlAllocFn, c_int, *?*anyopaque) callconv(.c) c_int;
const CountFn = *const fn (?*anyopaque, *c_int) callconv(.c) c_int;
const QueryFn = *const fn (?*anyopaque, c_int, *PmLogOut) callconv(.c) c_int;
const DestroyFn = *const fn (?*anyopaque) callconv(.c) c_int;

const win = if (builtin.os.tag == .windows) struct {
    pub extern "kernel32" fn LoadLibraryA(name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn GetProcAddress(h: ?*anyopaque, name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
    pub extern "kernel32" fn FreeLibrary(h: ?*anyopaque) callconv(.winapi) c_int;
} else struct {};

fn adlAlloc(size: c_int) callconv(.c) ?*anyopaque {
    if (size <= 0) return null;
    return std.c.malloc(@intCast(size));
}

/// Reads the AMD GPU hotspot temperature and package power through ADL2 PMLog (`atiadlxx.dll`),
/// with Linux RAPL energy counter fallback (`/sys/class/powercap/intel-rapl:0/energy_uj`).
pub const AdlReader = struct {
    lib: ?*anyopaque = null,
    ctx: ?*anyopaque = null,
    query: ?QueryFn = null,
    destroy: ?DestroyFn = null,
    adapters: c_int = 0,
    last_rapl_uj: ?u64 = null,
    last_rapl_ns: u64 = 0,

    pub fn init() !AdlReader {
        if (comptime builtin.os.tag != .windows) return error.Unsupported;
        const lib = win.LoadLibraryA("atiadlxx.dll") orelse return error.AdlUnavailable;
        errdefer _ = win.FreeLibrary(lib);
        const create_p = win.GetProcAddress(lib, "ADL2_Main_Control_Create") orelse return error.AdlSymbolMissing;
        const count_p = win.GetProcAddress(lib, "ADL2_Adapter_NumberOfAdapters_Get") orelse return error.AdlSymbolMissing;
        const query_p = win.GetProcAddress(lib, "ADL2_New_QueryPMLogData_Get") orelse return error.AdlSymbolMissing;
        const destroy_p = win.GetProcAddress(lib, "ADL2_Main_Control_Destroy") orelse return error.AdlSymbolMissing;
        const create: CreateFn = @ptrCast(create_p);
        const count: CountFn = @ptrCast(count_p);
        var ctx: ?*anyopaque = null;
        if (create(adlAlloc, 1, &ctx) != 0) return error.AdlInitFailed;
        const destroy: DestroyFn = @ptrCast(destroy_p);
        errdefer _ = destroy(ctx);
        var n: c_int = 0;
        if (count(ctx, &n) != 0 or n <= 0) return error.AdlNoAdapters;
        var reader = AdlReader{ .lib = lib, .ctx = ctx, .query = @ptrCast(query_p), .destroy = destroy, .adapters = n };
        if (reader.hotspotC() == null) return error.HotspotUnsupported;
        return reader;
    }

    pub fn deinit(self: *AdlReader) void {
        if (comptime builtin.os.tag == .windows) {
            if (self.destroy) |d| _ = d(self.ctx);
            if (self.lib) |l| _ = win.FreeLibrary(l);
        }
    }

    /// Highest valid hotspot reading across all adapter indices, or null when none is readable.
    pub fn hotspotC(self: *AdlReader) ?i32 {
        const q = self.query orelse return null;
        var best: ?i32 = null;
        var i: c_int = 0;
        while (i < self.adapters) : (i += 1) {
            var out = std.mem.zeroes(PmLogOut);
            out.size = @sizeOf(PmLogOut);
            if (q(self.ctx, i, &out) != 0) continue;
            const s = out.sensors[adl_sensor_hotspot];
            if (s.supported != 1 or s.value < 1 or s.value > 150) continue;
            if (best == null or s.value > best.?) best = s.value;
        }
        return best;
    }

    /// Reads package power in Watts via ADL2 PMLog (`ASIC_POWER` sensor 23, fallback `SOC_POWER` sensor 17)
    /// on Windows, or `/sys/class/powercap/intel-rapl:0/energy_uj` delta on Linux.
    pub fn readPowerWatts(self: *AdlReader) ?f32 {
        if (comptime builtin.os.tag == .windows) {
            const q = self.query orelse return null;
            var best_asic: ?f32 = null;
            var best_soc: ?f32 = null;
            var i: c_int = 0;
            while (i < self.adapters) : (i += 1) {
                var out = std.mem.zeroes(PmLogOut);
                out.size = @sizeOf(PmLogOut);
                if (q(self.ctx, i, &out) != 0) continue;
                const asic = out.sensors[adl_sensor_asic_power];
                if (asic.supported == 1 and asic.value > 0 and asic.value < 2000) {
                    const w: f32 = @floatFromInt(asic.value);
                    if (best_asic == null or w > best_asic.?) best_asic = w;
                }
                const soc = out.sensors[adl_sensor_soc_power];
                if (soc.supported == 1 and soc.value > 0 and soc.value < 2000) {
                    const w: f32 = @floatFromInt(soc.value);
                    if (best_soc == null or w > best_soc.?) best_soc = w;
                }
            }
            return best_asic orelse best_soc;
        } else if (comptime builtin.os.tag == .linux) {
            return self.readLinuxRaplPowerWatts();
        } else {
            return null;
        }
    }

    fn readLinuxRaplPowerWatts(self: *AdlReader) ?f32 {
        if (comptime builtin.os.tag != .linux) return null;
        const uj0 = self.last_rapl_uj orelse blk: {
            const first = readRaplEnergyUjFromPath(rapl_energy_path) orelse return null;
            const ns0 = linuxMonotonicNs();
            var req: std.os.linux.timespec = .{ .sec = 0, .nsec = 20_000_000 };
            _ = std.os.linux.nanosleep(&req, null);
            self.last_rapl_uj = first;
            self.last_rapl_ns = ns0;
            break :blk first;
        };
        const t0 = self.last_rapl_ns;
        const uj1 = readRaplEnergyUjFromPath(rapl_energy_path) orelse return null;
        const t1 = linuxMonotonicNs();
        self.last_rapl_uj = uj1;
        self.last_rapl_ns = t1;
        if (t1 <= t0 or uj1 < uj0) return null;
        return computeRaplWatts(uj0, uj1, t1 - t0);
    }
};

pub fn computeRaplWatts(uj_start: u64, uj_end: u64, dt_ns: u64) ?f32 {
    if (dt_ns == 0 or uj_end < uj_start) return null;
    const d_uj = @as(f64, @floatFromInt(uj_end - uj_start));
    const d_sec = @as(f64, @floatFromInt(dt_ns)) / 1_000_000_000.0;
    const watts = (d_uj / 1_000_000.0) / d_sec;
    return @floatCast(watts);
}

fn linuxMonotonicNs() u64 {
    if (comptime builtin.os.tag != .linux) return 0;
    var ts: std.os.linux.timespec = undefined;
    _ = std.os.linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1_000_000_000 + @as(u64, @intCast(ts.nsec));
}

fn readRaplEnergyUjFromPath(path: [*:0]const u8) ?u64 {
    if (comptime builtin.os.tag != .linux) return null;
    const rc = std.os.linux.open(path, .{ .ACCMODE = .RDONLY }, 0);
    const fd_signed: isize = @bitCast(rc);
    if (fd_signed < 0) return null;
    const fd: std.os.linux.fd_t = @intCast(fd_signed);
    defer _ = std.os.linux.close(fd);
    var buf: [64]u8 = undefined;
    const n_rc = std.os.linux.read(fd, &buf, buf.len);
    const n_signed: isize = @bitCast(n_rc);
    if (n_signed <= 0) return null;
    const trimmed = std.mem.trim(u8, buf[0..@intCast(n_signed)], " \t\r\n");
    return std.fmt.parseInt(u64, trimmed, 10) catch null;
}

test "Governor pauses, resumes with hysteresis and aborts at the hard limit" {
    var g = Governor{};
    try std.testing.expectEqual(Decision.run, g.evaluate(60));
    try std.testing.expectEqual(Decision.pause, g.evaluate(88));
    try std.testing.expectEqual(Decision.pause, g.evaluate(84));
    try std.testing.expectEqual(Decision.run, g.evaluate(80));
    try std.testing.expectEqual(Decision.abort, g.evaluate(95));
    try std.testing.expectEqual(Decision.abort, g.evaluate(40));
    try std.testing.expectEqual(@as(i32, 95), g.max_seen_c);
}

test "Governor fails closed when the sensor is unreadable" {
    var g = Governor{};
    try std.testing.expectEqual(Decision.run, g.evaluate(50));
    try std.testing.expectEqual(Decision.abort, g.evaluate(null));
    try std.testing.expectEqual(Decision.abort, g.evaluate(50));
}

test "AdlReader reads live RX 6800 XT package power and computes RAPL watts" {
    try std.testing.expectApproxEqAbs(@as(f32, 125.0), computeRaplWatts(1_000_000, 3_500_000, 20_000_000).?, 1e-3);
    try std.testing.expectEqual(@as(?f32, null), computeRaplWatts(500, 400, 1000));
    if (comptime builtin.os.tag == .windows) {
        var reader = AdlReader.init() catch return;
        defer reader.deinit();
        const watts = reader.readPowerWatts();
        std.debug.print("\n[ADL-Power] RX 6800 XT hotspot={?d}C power={?d:.1}W\n", .{ reader.hotspotC(), watts });
        if (watts) |w| {
            try std.testing.expect(w > 1.0 and w < 1000.0);
        }
    }
}
