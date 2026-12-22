const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos.zig");
const telemetry = @import("debug/telemetry.zig");
const thermal = @import("gpu_thermal.zig");
const atomic64 = @import("sync/atomic64.zig");

pub const Config = struct {
    iterations: u64,
    /// 0 uses every logical core.
    threads: u32 = 0,
    seed: u64 = 0x5A59474F53,
    /// An iteration whose index has all these bits clear runs under a leak-checking allocator.
    leak_sample_mask: u64 = 1023,
    /// When true, validated modules whose (iter & exec_sample_mask) == 0 are instantiated and executed
    /// differentially (Interpreter with fuel guard vs JIT) to catch semantic divergences.
    differential_exec: bool = false,
    exec_sample_mask: u64 = 255,
    fuel_limit: usize = 2048,
    report_ms: u32 = 5000,
    progress: bool = true,
    /// Generates mutation seeds on the GPU, guarded by the hotspot limits below.
    use_gpu: bool = false,
    thermal: thermal.Limits = .{},
};

pub const Stats = struct {
    iterations: u64 = 0,
    decoded: u64 = 0,
    validated: u64 = 0,
    rejected: u64 = 0,
    leak_samples: u64 = 0,
    leaks: u64 = 0,
    exec_checked: u64 = 0,
    exec_mismatches: u64 = 0,
    exec_fuel_exhausted: u64 = 0,
    gpu_seeds: u64 = 0,
    cpu_seeds: u64 = 0,

    fn add(self: *Stats, o: Stats) void {
        self.iterations += o.iterations;
        self.decoded += o.decoded;
        self.validated += o.validated;
        self.rejected += o.rejected;
        self.leak_samples += o.leak_samples;
        self.leaks += o.leaks;
        self.exec_checked += o.exec_checked;
        self.exec_mismatches += o.exec_mismatches;
        self.exec_fuel_exhausted += o.exec_fuel_exhausted;
        self.gpu_seeds += o.gpu_seeds;
        self.cpu_seeds += o.cpu_seeds;
    }
};

pub const GpuState = enum(u32) { off, ok, aborted_thermal, unavailable };

pub const GpuReport = struct {
    state: GpuState = .off,
    batches: u64 = 0,
    paused_ms: u64 = 0,
    max_hotspot_c: i32 = 0,
};

pub const Report = struct {
    stats: Stats,
    elapsed_ns: u64,
    threads: usize,
    gpu: GpuReport = .{},

    pub fn perSecond(self: Report) f64 {
        const secs = @as(f64, @floatFromInt(@max(1, self.elapsed_ns))) / 1.0e9;
        return @as(f64, @floatFromInt(self.stats.iterations)) / secs;
    }
};

const max_len = 256;
const chunk: u64 = 4096;
const interesting = [_]u8{ 0x00, 0x7f, 0x80, 0xff };

const hdr = [_]u8{ 0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00 };
const base_empty = hdr ++ [_]u8{ 0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02, 0x01, 0x00, 0x0a, 0x04, 0x01, 0x02, 0x00, 0x0b };
const base_add = hdr ++ [_]u8{
    0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01, 0x7f,
    0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01,
    0x07, 0x0d, 0x02, 0x03, 0x61, 0x64, 0x64, 0x00, 0x00,
    0x03, 0x6d, 0x65, 0x6d, 0x02, 0x00, 0x0a, 0x09, 0x01,
    0x07, 0x00, 0x20, 0x00, 0x20, 0x01, 0x6a, 0x0b,
};
const base_load = hdr ++ [_]u8{
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f,
    0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01,
    0x00, 0x01, 0x0a, 0x09, 0x01, 0x07, 0x00,
    0x41, 0x00, 0x28, 0x02, 0x00, 0x0b,
};
const base_loop = hdr ++ [_]u8{
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f,
    0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01,
    0x01, 0x66, 0x00, 0x00, 0x0a, 0x19, 0x01,
    0x17, 0x01, 0x01, 0x7f, 0x03, 0x40, 0x20,
    0x00, 0x41, 0x01, 0x6a, 0x21, 0x00, 0x20,
    0x00, 0x41, 0x05, 0x48, 0x0d, 0x00, 0x0b,
    0x20, 0x00, 0x0b,
};
const base_simd = hdr ++ [_]u8{
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f,
    0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01,
    0x01, 0x66, 0x00, 0x00, 0x0a, 0x2e, 0x01,
    0x2c, 0x00, 0xfd, 0x0c, 0x01, 0x00, 0x00,
    0x00, 0x02, 0x00, 0x00, 0x00, 0x03, 0x00,
    0x00, 0x00, 0x04, 0x00, 0x00, 0x00, 0xfd,
    0x0c, 0x0a, 0x00, 0x00, 0x00, 0x14, 0x00,
    0x00, 0x00, 0x1e, 0x00, 0x00, 0x00, 0x28,
    0x00, 0x00, 0x00, 0xfd, 0xae, 0x01, 0xfd,
    0x1b, 0x00, 0x0b,
};
const base_gc = hdr ++ [_]u8{
    0x01, 0x09, 0x02, 0x5f, 0x01, 0x7f, 0x00, 0x60, 0x00, 0x01, 0x7f,
    0x03, 0x02, 0x01, 0x01, 0x07, 0x05, 0x01, 0x01, 0x66, 0x00, 0x00,
    0x0a, 0x0d, 0x01, 0x0b, 0x00, 0x41, 0x2a, 0xfb, 0x00, 0x00, 0xfb,
    0x02, 0x00, 0x00, 0x0b,
};
const base_atomic = hdr ++ [_]u8{
    0x01, 0x05, 0x01, 0x60, 0x00, 0x01, 0x7f,
    0x03, 0x02, 0x01, 0x00, 0x05, 0x04, 0x01,
    0x03, 0x01, 0x01, 0x07, 0x05, 0x01, 0x01,
    0x66, 0x00, 0x00, 0x0a, 0x0c, 0x01, 0x0a,
    0x00, 0x41, 0x00, 0x41, 0x07, 0xfe, 0x1e,
    0x02, 0x00, 0x0b,
};
const base_eh = hdr ++ [_]u8{
    0x01, 0x08, 0x02, 0x60, 0x00, 0x00, 0x60, 0x00, 0x01, 0x7f,
    0x03, 0x02, 0x01, 0x01, 0x0d, 0x03, 0x01, 0x00, 0x00, 0x07,
    0x05, 0x01, 0x01, 0x66, 0x00, 0x00, 0x0a, 0x15, 0x01, 0x13,
    0x00, 0x02, 0x40, 0x1f, 0x40, 0x01, 0x00, 0x00, 0x00, 0x08,
    0x00, 0x0b, 0x41, 0x2a, 0x0f, 0x0b, 0x41, 0x00, 0x0b,
};
const corpus = [_][]const u8{
    &base_empty,
    &base_add,
    &base_load,
    &base_loop,
    &base_simd,
    &base_gc,
    &base_atomic,
    &base_eh,
};

fn splitmix(x: u64) u64 {
    var z = x +% 0x9E3779B97F4A7C15;
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    return z ^ (z >> 31);
}

/// Deterministic mutation of a corpus module; the same seed always yields the same bytes.
fn mutate(seed: u64, out: *[max_len]u8) []u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    const base = corpus[r.uintLessThan(usize, corpus.len)];
    @memcpy(out[0..base.len], base);
    var len: usize = base.len;
    const n = r.uintLessThan(u32, 6);
    var k: u32 = 0;
    while (k < n) : (k += 1) {
        const idx = r.uintLessThan(usize, len);
        switch (r.uintLessThan(u32, 7)) {
            0 => out[idx] ^= @as(u8, 1) << r.int(u3),
            1 => out[idx] = r.int(u8),
            2 => if (idx + 1 < len) {
                const t = out[idx];
                out[idx] = out[idx + 1];
                out[idx + 1] = t;
            },
            3 => out[idx] = 0,
            4 => if (len < max_len) {
                var j = len;
                while (j > idx) : (j -= 1) out[j] = out[j - 1];
                out[idx] = r.int(u8);
                len += 1;
            },
            5 => if (len > 1) {
                var j = idx;
                while (j + 1 < len) : (j += 1) out[j] = out[j + 1];
                len -= 1;
            },
            else => out[idx] = interesting[r.uintLessThan(usize, interesting.len)],
        }
    }
    return out[0..len];
}

fn runDifferentialExec(allocator: std.mem.Allocator, mod: *const zygos.Module, fuel_limit: usize, s: *Stats) void {
    if (mod.imports.len > 0 or mod.codes.len == 0 or mod.codes.len > 16) return;
    if (mod.memories.len > 1 or mod.tables.len > 1) return;
    if (mod.memories.len == 1 and mod.memories[0].limits.min > 2) return;
    if (mod.globals.len > 8) return;

    const target_local_idx: u32 = blk: {
        for (mod.exports) |exp| {
            if (exp.desc == .func and exp.desc.func < mod.functions.len) break :blk exp.desc.func;
        }
        break :blk 0;
    };
    const type_idx = mod.functions[target_local_idx];
    if (type_idx >= mod.types.len) return;
    const ft = switch (mod.types[type_idx].def) {
        .func => |f| f,
        else => return,
    };
    if (ft.params.len > 2 or ft.results.len > 1) return;

    var args_buf: [2]zygos.types.Value = undefined;
    var args_i64: [2]i64 = undefined;
    for (ft.params, 0..) |pt, idx| {
        const val: i32 = if (idx == 0) 3 else 5;
        args_buf[idx] = switch (pt) {
            .i32 => .{ .i32 = val },
            .i64 => .{ .i64 = val },
            else => return,
        };
        args_i64[idx] = val;
    }
    const args = args_buf[0..ft.params.len];
    const jit_args = args_i64[0..ft.params.len];
    const is_i32_res = ft.results.len == 1 and ft.results[0] == .i32;
    if (ft.results.len == 1) {
        switch (ft.results[0]) {
            .i32, .i64 => {},
            else => return,
        }
    }

    var store_i = zygos.vm.Store.init(allocator);
    defer store_i.deinit();
    store_i.fuel = fuel_limit;
    var linker_i = zygos.vm.Linker.init(allocator);
    defer linker_i.deinit();
    const inst_i = zygos.vm.instantiateUnchecked(allocator, &store_i, mod, &linker_i) catch |err| {
        if (err == error.OutOfFuel) s.exec_fuel_exhausted += 1;
        return;
    };
    defer inst_i.deinit();
    if (target_local_idx >= inst_i.func_addrs.len) return;

    const interp_res: ?i64 = blk: {
        const vals = zygos.vm.invokeFunction(allocator, &store_i, inst_i.func_addrs[target_local_idx], args) catch |err| {
            if (err == error.OutOfFuel) {
                s.exec_fuel_exhausted += 1;
                return;
            }
            if (zygos.vm.isGuestTrapError(err)) break :blk null;
            return;
        };
        defer allocator.free(vals);
        break :blk if (vals.len == 0) 0 else switch (vals[0]) {
            .i32 => |v| @as(i64, v),
            .i64 => |v| v,
            else => 0,
        };
    };

    if (comptime zygos.has_native_jit) {
        var store_j = zygos.vm.Store.init(allocator);
        defer store_j.deinit();
        store_j.fuel = fuel_limit;
        var linker_j = zygos.vm.Linker.init(allocator);
        defer linker_j.deinit();
        const disp = zygos.jit.compileModuleJitUnchecked(allocator, mod, false, false) catch return;
        defer {
            store_j.active_instance = null;
            if (disp.decRef()) {
                disp.deinit();
                allocator.destroy(disp);
            }
        }
        const inst_j = zygos.vm.instantiateUnchecked(allocator, &store_j, mod, &linker_j) catch |err| {
            if (err == error.OutOfFuel) s.exec_fuel_exhausted += 1;
            return;
        };
        defer inst_j.deinit();
        store_j.active_instance = inst_j;

        const jit_res: ?i64 = blk: {
            const raw = disp.invoke(&store_j, target_local_idx, jit_args) catch |err| {
                if (err == error.OutOfFuel) {
                    s.exec_fuel_exhausted += 1;
                    return;
                }
                switch (err) {
                    error.DivisionByZero,
                    error.MemoryOutOfBounds,
                    error.TableOutOfBounds,
                    error.UnreachableInstruction,
                    error.UninitializedElement,
                    error.IndirectCallTypeMismatch,
                    error.StackOverflow,
                    error.CallStackOverflow,
                    error.NullPointerDereference,
                    error.HardwareProtectionViolation,
                    error.MemoryAccessTagMismatch,
                    error.IntegerOverflow,
                    error.EpochDeadlineExceeded,
                    error.RuntimePanic,
                    error.UncaughtException,
                    => break :blk null,
                    else => return,
                }
            };
            if (ft.results.len == 0) break :blk 0;
            break :blk if (is_i32_res) @as(i64, @as(i32, @truncate(raw))) else raw;
        };

        s.exec_checked += 1;
        if (interp_res != jit_res) s.exec_mismatches += 1;
    }
}

fn runOne(allocator: std.mem.Allocator, input: []const u8, s: *Stats, do_exec: bool, fuel_limit: usize) void {
    var dec = zygos.decoder.Decoder.init(input);
    var mod = dec.decode(allocator) catch {
        s.rejected += 1;
        return;
    };
    defer mod.deinit();
    s.decoded += 1;
    var val = zygos.validator.Validator.init(allocator, &mod);
    _ = val.validate() catch {
        s.rejected += 1;
        return;
    };
    s.validated += 1;
    if (do_exec) runDifferentialExec(allocator, &mod, fuel_limit, s);
}

const batch_len: usize = 1 << 20;
const block_len: usize = 256;
const blocks_per_batch: u32 = @intCast(batch_len / block_len);
const ring_slots = 4;

const gpu_wgsl =
    \\@group(0) @binding(0) var<storage, read> a: array<f32>;
    \\@group(0) @binding(1) var<storage, read_write> out: array<f32>;
    \\@compute @workgroup_size(256, 1, 1)
    \\fn main(@builtin(global_invocation_id) id: vec3<u32>) {
    \\    let idx = id.x;
    \\    var x: f32 = a[idx];
    \\    for (var k: u32 = 0u; k < 2048u; k = k + 1u) {
    \\        x = 3.99 * x * (1.0 - x);
    \\    }
    \\    out[idx] = x;
    \\}
;

const Slot = struct {
    data: []f32,
    cursor: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// 0 empty, 1 being filled by the GPU thread, 2 full.
    state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
};

/// Single-producer (GPU thread), multi-consumer (fuzz workers) seed ring. A stale read of a
/// slot that is being refilled only yields a different seed value, never an invalid one.
const Ring = struct {
    slots: [ring_slots]Slot,

    fn takeBlock(self: *Ring) ?[]const f32 {
        for (&self.slots) |*s| {
            if (s.state.load(.acquire) != 2) continue;
            const idx = s.cursor.fetchAdd(1, .acq_rel);
            if (idx < blocks_per_batch) return s.data[idx * block_len ..][0..block_len];
            if (idx == blocks_per_batch) s.state.store(0, .release);
        }
        return null;
    }

    fn claimEmpty(self: *Ring) ?*Slot {
        for (&self.slots) |*s| {
            if (s.state.load(.acquire) == 0) {
                s.state.store(1, .monotonic);
                return s;
            }
        }
        return null;
    }

    fn publish(_: *Ring, s: *Slot) void {
        s.cursor.store(0, .monotonic);
        s.state.store(2, .release);
    }
};

const Shared = struct {
    cfg: Config,
    next: atomic64.AtomicU64 = atomic64.AtomicU64.init(0),
    done: atomic64.AtomicU64 = atomic64.AtomicU64.init(0),
    ring: ?*Ring = null,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    gpu_state: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    gpu_batches: atomic64.AtomicU64 = atomic64.AtomicU64.init(0),
    gpu_paused_ms: atomic64.AtomicU64 = atomic64.AtomicU64.init(0),
    gpu_max_c: std.atomic.Value(i32) = std.atomic.Value(i32).init(0),
};

fn setGpuState(sh: *Shared, st: GpuState) void {
    sh.gpu_state.store(@backingInt(st), .release);
}

fn gpuProducer(sh: *Shared, ring: *Ring) void {
    const alloc = std.heap.page_allocator;
    var reader = thermal.AdlReader.init() catch return setGpuState(sh, .unavailable);
    defer reader.deinit();
    var runner = zygos.vulkan_compute.PersistentVulkanRunner.init(alloc) catch return setGpuState(sh, .unavailable);
    defer runner.deinit();
    var parser = zygos.webgpu.WgslParser.init(alloc, gpu_wgsl) catch return setGpuState(sh, .unavailable);
    var ast = parser.parseModule() catch return setGpuState(sh, .unavailable);
    defer ast.deinit();
    var comp = zygos.webgpu.SpirvCompiler.init(alloc);
    defer comp.deinit();
    const spirv = comp.compileWgsl(&ast) catch return setGpuState(sh, .unavailable);
    const input = alloc.alloc(f32, batch_len) catch return setGpuState(sh, .unavailable);
    defer alloc.free(input);

    var gov = thermal.Governor{ .limits = sh.cfg.thermal };
    var counter: u64 = sh.cfg.seed;
    setGpuState(sh, .ok);
    while (!sh.stop.load(.acquire)) {
        const t = reader.hotspotC();
        if (t) |v| _ = sh.gpu_max_c.fetchMax(v, .monotonic);
        switch (gov.evaluate(t)) {
            .abort => return setGpuState(sh, .aborted_thermal),
            .pause => {
                sleepMs(250);
                _ = sh.gpu_paused_ms.fetchAdd(250, .monotonic);
                continue;
            },
            .run => {},
        }
        const slot = ring.claimEmpty() orelse {
            sleepMs(1);
            continue;
        };
        for (input) |*x| {
            counter +%= 1;
            const mant: u32 = @truncate(splitmix(counter) >> 40);
            x.* = (@as(f32, @floatFromInt(mant)) + 0.5) / 16777216.0;
        }
        var bindings = [_]zygos.vulkan_compute.ComputeBinding{
            .{ .group = 0, .binding = 0, .data = std.mem.sliceAsBytes(input) },
            .{ .group = 0, .binding = 1, .data = std.mem.sliceAsBytes(slot.data) },
        };
        _ = runner.executeComputeBurst(spirv, "main", &bindings, @intCast(batch_len / 256), 1, 1, 1) catch return setGpuState(sh, .unavailable);
        ring.publish(slot);
        _ = sh.gpu_batches.fetchAdd(1, .monotonic);
    }
}

fn worker(sh: *Shared, out: *Stats) void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var st = Stats{};
    var buf: [max_len]u8 = undefined;
    var blk: []const f32 = &.{};
    var blk_pos: usize = 0;
    while (true) {
        const start = sh.next.fetchAdd(chunk, .monotonic);
        if (start >= sh.cfg.iterations) break;
        const end = @min(start + chunk, sh.cfg.iterations);
        var i = start;
        while (i < end) : (i += 1) {
            if (blk_pos >= blk.len) {
                if (sh.ring) |rg| {
                    if (rg.takeBlock()) |b| {
                        blk = b;
                        blk_pos = 0;
                    }
                }
            }
            var seed: u64 = undefined;
            if (blk_pos < blk.len) {
                const bits: u32 = @bitCast(blk[blk_pos]);
                blk_pos += 1;
                seed = splitmix((@as(u64, bits) << 32) ^ sh.cfg.seed ^ i);
                st.gpu_seeds += 1;
            } else {
                seed = splitmix(sh.cfg.seed ^ splitmix(i));
                st.cpu_seeds += 1;
            }
            const input = mutate(seed, &buf);
            const do_exec = sh.cfg.differential_exec and (i & sh.cfg.exec_sample_mask) == 0;
            if ((i & sh.cfg.leak_sample_mask) == 0) {
                var da: std.heap.DebugAllocator(.{}) = .init;
                runOne(da.allocator(), input, &st, do_exec, sh.cfg.fuel_limit);
                st.leak_samples += 1;
                if (da.deinit() == .leak) st.leaks += 1;
            } else {
                runOne(arena.allocator(), input, &st, do_exec, sh.cfg.fuel_limit);
                _ = arena.reset(.retain_capacity);
            }
        }
        st.iterations += end - start;
        _ = sh.done.fetchAdd(end - start, .monotonic);
    }
    out.* = st;
}

fn sleepMs(ms: u32) void {
    @import("jit/bg_compiler.zig").threadSleep(@as(u64, ms) * 1_000_000);
}

/// Runs the mutation campaign on every requested core. Without the GPU, iteration `i` always
/// uses seed `splitmix(cfg.seed ^ splitmix(i))`, so any failing index is reproducible. Seeds that
/// come from the GPU are not reproducible by index.
pub fn run(allocator: std.mem.Allocator, cfg: Config) !Report {
    const n: usize = if (cfg.threads == 0) try std.Thread.getCpuCount() else cfg.threads;
    var sh = Shared{ .cfg = cfg };
    const threads = try allocator.alloc(std.Thread, n);
    defer allocator.free(threads);
    const stats = try allocator.alloc(Stats, n);
    defer allocator.free(stats);
    @memset(stats, Stats{});

    var ring: Ring = undefined;
    var ring_ready: usize = 0;
    defer for (ring.slots[0..ring_ready]) |s| allocator.free(s.data);
    var gpu_thread: ?std.Thread = null;
    if (cfg.use_gpu) {
        while (ring_ready < ring_slots) : (ring_ready += 1) {
            ring.slots[ring_ready] = .{ .data = try allocator.alloc(f32, batch_len) };
        }
        sh.ring = &ring;
    }

    const t0 = telemetry.getNsTimestamp();
    var spawned: usize = 0;
    errdefer {
        sh.next.store(cfg.iterations, .release);
        sh.stop.store(true, .release);
        for (threads[0..spawned]) |t| t.join();
        if (gpu_thread) |g| g.join();
    }
    if (cfg.use_gpu) gpu_thread = try std.Thread.spawn(.{}, gpuProducer, .{ &sh, &ring });
    while (spawned < n) : (spawned += 1) {
        threads[spawned] = try std.Thread.spawn(.{}, worker, .{ &sh, &stats[spawned] });
    }

    var last_print = t0;
    while (sh.done.load(.monotonic) < cfg.iterations) {
        sleepMs(100);
        const now = telemetry.getNsTimestamp();
        if (cfg.progress and (now -| last_print) >= @as(u64, cfg.report_ms) * 1_000_000) {
            const d = sh.done.load(.monotonic);
            const secs = @as(f64, @floatFromInt(@max(1, now -| t0))) / 1.0e9;
            std.debug.print("[FUZZ] {d}/{d} iter ({d:.1}%) {d:.0} iter/s gpu_state={d} hotspot_max={d}C batches={d}\n", .{ d, cfg.iterations, @as(f64, @floatFromInt(d)) * 100.0 / @as(f64, @floatFromInt(cfg.iterations)), @as(f64, @floatFromInt(d)) / secs, sh.gpu_state.load(.monotonic), sh.gpu_max_c.load(.monotonic), sh.gpu_batches.load(.monotonic) });
            last_print = now;
        }
    }
    for (threads) |t| t.join();
    sh.stop.store(true, .release);
    if (gpu_thread) |g| g.join();
    const elapsed = telemetry.getNsTimestamp() -| t0;

    var total = Stats{};
    for (stats) |s| total.add(s);
    return .{
        .stats = total,
        .elapsed_ns = elapsed,
        .threads = n,
        .gpu = .{
            .state = @fromBackingInt(@intCast(sh.gpu_state.load(.acquire))),
            .batches = sh.gpu_batches.load(.acquire),
            .paused_ms = sh.gpu_paused_ms.load(.acquire),
            .max_hotspot_c = sh.gpu_max_c.load(.acquire),
        },
    };
}

test "pristine corpus modules decode, validate and match differential execution" {
    const allocator = std.testing.allocator;
    for (corpus, 0..) |m, idx| {
        var dec = zygos.decoder.Decoder.init(m);
        var mod = dec.decode(allocator) catch |err| {
            std.debug.print("\ncorpus[{d}] decode err={s}\n", .{ idx, @errorName(err) });
            return err;
        };
        defer mod.deinit();
        var val = zygos.validator.Validator.init(allocator, &mod);
        _ = val.validate() catch |err| {
            std.debug.print("\ncorpus[{d}] validate err={s}\n", .{ idx, @errorName(err) });
            return err;
        };
        var s = Stats{};
        runOne(allocator, m, &s, true, 2048);
        try std.testing.expectEqual(@as(u64, 1), s.validated);
        try std.testing.expectEqual(@as(u64, 0), s.exec_mismatches);
    }
}

test "mutation is deterministic per seed" {
    var a: [max_len]u8 = undefined;
    var b: [max_len]u8 = undefined;
    const x = mutate(12345, &a);
    const y = mutate(12345, &b);
    try std.testing.expectEqualSlices(u8, x, y);
}

test "parallel campaign counts every iteration with differential exec and zero leaks" {
    const rep = try run(std.testing.allocator, .{
        .iterations = 4_096,
        .threads = 2,
        .progress = false,
        .differential_exec = true,
        .exec_sample_mask = 15,
    });
    try std.testing.expectEqual(@as(u64, 4_096), rep.stats.iterations);
    try std.testing.expectEqual(@as(u64, 0), rep.stats.leaks);
    try std.testing.expectEqual(@as(u64, 0), rep.stats.exec_mismatches);
    try std.testing.expect(rep.stats.exec_checked > 0);
    try std.testing.expect(rep.stats.leak_samples > 0);
    try std.testing.expectEqual(GpuState.off, rep.gpu.state);
}
