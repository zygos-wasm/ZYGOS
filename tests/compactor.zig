const std = @import("std");
const builtin = @import("builtin");
const zygos = @import("zygos");

const ProcessMemoryCounters = extern struct {
    cb: u32,
    PageFaultCount: u32,
    PeakWorkingSetSize: usize,
    WorkingSetSize: usize,
    QuotaPeakPagedPoolUsage: usize,
    QuotaPagedPoolUsage: usize,
    QuotaPeakNonPagedPoolUsage: usize,
    QuotaNonPagedPoolUsage: usize,
    PagefileUsage: usize,
    PeakPagefileUsage: usize,
};

extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
extern "kernel32" fn K32GetProcessMemoryInfo(
    Process: *anyopaque,
    ppsmemCounters: *ProcessMemoryCounters,
    cb: u32,
) callconv(.winapi) i32;

fn getCurrentRssBytes() ?usize {
    if (comptime builtin.os.tag == .windows) {
        var pmc: ProcessMemoryCounters = std.mem.zeroes(ProcessMemoryCounters);
        pmc.cb = @sizeOf(ProcessMemoryCounters);
        if (K32GetProcessMemoryInfo(GetCurrentProcess(), &pmc, pmc.cb) != 0) {
            return pmc.WorkingSetSize;
        }
        return null;
    } else if (comptime builtin.os.tag == .linux) {
        const c_io = struct {
            extern "c" fn open(path: [*:0]const u8, oflag: c_int, ...) c_int;
            extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
            extern "c" fn close(fd: c_int) c_int;
        };
        const fd = c_io.open("/proc/self/statm", 0);
        if (fd < 0) return null;
        defer _ = c_io.close(fd);
        var buf: [256]u8 = undefined;
        const n_raw = c_io.read(fd, &buf, buf.len);
        if (n_raw <= 0) return null;
        const n: usize = @intCast(n_raw);
        var it = std.mem.tokenizeScalar(u8, buf[0..n], ' ');
        _ = it.next() orelse return null; // total program size
        const resident_str = it.next() orelse return null;
        const resident_pages = std.fmt.parseInt(usize, resident_str, 10) catch return null;
        return resident_pages * std.heap.page_size_min;
    }
    return null;
}

fn sleepMs(ms: u32) void {
    if (comptime @import("builtin").os.tag == .windows) {
        const kernel32 = struct {
            pub extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
        };
        kernel32.Sleep(ms);
    } else {
        const c = struct {
            const Timespec = extern struct {
                sec: isize,
                nsec: isize,
            };
            pub extern "c" fn nanosleep(req: *const Timespec, rem: ?*Timespec) c_int;
        };
        const req = c.Timespec{
            .sec = @intCast(ms / 1000),
            .nsec = @intCast((ms % 1000) * 1000000),
        };
        _ = c.nanosleep(&req, null);
    }
}

// One dirty + reclaim cycle over the whole memory: stride-write every
// page, mark the range written, then decommit. This is the exact work
// each measured cycle performs; the warm-up passes and the cycle loop
// both call it so they can never drift apart.
fn dirtyAndReclaimCycle(mem_instance: *zygos.vm.MemoryInstance, vmem: *zygos.vm.virtual_mem.VirtualMemory, byte: u8) !void {
    var step: usize = 0;
    while (step < mem_instance.data.len) : (step += 4096) {
        mem_instance.data[step] = byte;
    }
    mem_instance.markMemoryWrite(0, mem_instance.data.len);
    try vmem.reset_pages();
}

// Per-mapping RSS breakdown for the failure branches of the test
// below, ported from the round-2 smaps probe (validated on the
// failing runner by the A' run of that round): totals by mapping
// category plus the largest resident mappings, read from
// /proc/self/smaps. The categories are the probe's: the VM region
// by address range, anonymous, heap, stack, the test binary's own
// file pages, libc file pages, other file pages, and kernel-named
// special mappings. The test records the breakdown at the peak
// point, at the baseline point and, only if the bound fails, again
// at the failure point; each failure branch prints the records its
// check compares, plus the per-category delta -- the same
// record-silently, print-on-failure pattern as the poll trace. No
// snapshot changes the sampling, the checks, or the reclaim
// procedure under test.
const MappingCats = struct {
    vmregion: usize = 0,
    anon: usize = 0,
    heap: usize = 0,
    stack: usize = 0,
    file_self: usize = 0,
    file_libc: usize = 0,
    file_other: usize = 0,
    special: usize = 0,

    fn total(self: MappingCats) usize {
        return self.vmregion + self.anon + self.heap + self.stack +
            self.file_self + self.file_libc + self.file_other + self.special;
    }
};

const LargestMapping = struct {
    rss: usize = 0,
    header: [160]u8 = undefined,
    header_len: usize = 0,
};

const MappingBreakdown = struct {
    cats: MappingCats = .{},
    largest: [24]LargestMapping = undefined,
    largest_count: usize = 0,
};

const proc_io = struct {
    extern "c" fn open(path: [*:0]const u8, oflag: c_int, ...) c_int;
    extern "c" fn read(fd: c_int, buf: [*]u8, count: usize) isize;
    extern "c" fn close(fd: c_int) c_int;
};

fn readProcSelfFile(path: [*:0]const u8, buf: []u8) ?[]u8 {
    const fd = proc_io.open(path, 0);
    if (fd < 0) return null;
    defer _ = proc_io.close(fd);
    var total: usize = 0;
    while (total < buf.len) {
        const n_raw = proc_io.read(fd, buf[total..].ptr, buf.len - total);
        if (n_raw < 0) return null;
        if (n_raw == 0) break;
        total += @intCast(n_raw);
    }
    return buf[0..total];
}

fn recoverPathname(line: []const u8) []const u8 {
    // Header fields: addr perms offset dev inode pathname?
    var i: usize = 0;
    var fields: usize = 0;
    while (i < line.len and fields < 5) {
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
        while (i < line.len and line[i] != ' ' and line[i] != '\t') i += 1;
        fields += 1;
    }
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    if (i >= line.len) return "";
    return line[i..];
}

fn isSmapsHeader(line: []const u8) bool {
    // Header line: "<hex>-<hex> <perms4> <hex> <dev> <inode>  <pathname?>"
    if (line.len < 20) return false;
    const dash = std.mem.indexOfScalar(u8, line, '-') orelse return false;
    if (dash == 0 or dash > 16) return false;
    for (line[0..dash]) |ch| {
        const ok = (ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f');
        if (!ok) return false;
    }
    const sp = std.mem.indexOfScalar(u8, line, ' ') orelse return false;
    if (sp + 5 > line.len) return false;
    for (line[sp + 1 .. sp + 5]) |ch| {
        if (std.mem.indexOfScalar(u8, "rwxps-", ch) == null) return false;
    }
    return true;
}

fn noteLargestMapping(out: *MappingBreakdown, rss: usize, header: []const u8) void {
    if (rss == 0) return;
    var pos: usize = 0;
    while (pos < out.largest_count and out.largest[pos].rss >= rss) : (pos += 1) {}
    if (pos >= out.largest.len) return;
    const last: usize = if (out.largest_count < out.largest.len) out.largest_count else out.largest.len - 1;
    var i: usize = last;
    while (i > pos) : (i -= 1) {
        out.largest[i] = out.largest[i - 1];
    }
    const n = @min(header.len, out.largest[pos].header.len);
    @memcpy(out.largest[pos].header[0..n], header[0..n]);
    out.largest[pos].header_len = n;
    out.largest[pos].rss = rss;
    if (out.largest_count < out.largest.len) out.largest_count += 1;
}

// Parse /proc/self/smaps held in `data`; sum the Rss: field of each
// mapping into categories and keep the largest resident mappings.
// vm_lo..vm_hi is the committed VM region range.
fn parseSmapsBreakdown(data: []const u8, vm_lo: usize, vm_hi: usize) MappingBreakdown {
    var out = MappingBreakdown{};
    var cur_cat: *usize = &out.cats.anon; // scratch pointer, reset per mapping
    var cur_header: []const u8 = "";
    var cur_valid = false;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (isSmapsHeader(line)) {
            cur_valid = true;
            cur_header = line;
            const dash = std.mem.indexOfScalar(u8, line, '-').?;
            const start = std.fmt.parseInt(usize, line[0..dash], 16) catch 0;
            const path = recoverPathname(line);
            if (start >= vm_lo and start < vm_hi) {
                cur_cat = &out.cats.vmregion;
            } else if (path.len == 0) {
                cur_cat = &out.cats.anon;
            } else if (std.mem.eql(u8, path, "[heap]")) {
                cur_cat = &out.cats.heap;
            } else if (std.mem.startsWith(u8, path, "[stack")) {
                cur_cat = &out.cats.stack;
            } else if (std.mem.startsWith(u8, path, "[")) {
                cur_cat = &out.cats.special;
            } else {
                const base = std.fs.path.basename(path);
                if (std.mem.indexOf(u8, base, "compactor") != null or std.mem.indexOf(u8, base, "test") != null) {
                    cur_cat = &out.cats.file_self;
                } else if (std.mem.startsWith(u8, base, "libc") or std.mem.startsWith(u8, base, "ld-") or std.mem.startsWith(u8, base, "libm") or std.mem.startsWith(u8, base, "libdl") or std.mem.startsWith(u8, base, "libpthread") or std.mem.startsWith(u8, base, "librt")) {
                    cur_cat = &out.cats.file_libc;
                } else {
                    cur_cat = &out.cats.file_other;
                }
            }
            continue;
        }
        if (cur_valid and std.mem.startsWith(u8, line, "Rss:")) {
            var it = std.mem.tokenizeAny(u8, line["Rss:".len..], " \t");
            const num = it.next() orelse continue;
            const kb = std.fmt.parseInt(usize, num, 10) catch continue;
            const bytes = kb * 1024;
            cur_cat.* += bytes;
            noteLargestMapping(&out, bytes, cur_header);
        }
    }
    return out;
}

var smaps_scratch: [2 * 1024 * 1024]u8 = undefined;

// Linux-only: on other platforms there is no /proc to read and the
// breakdown stays absent (the caller treats null as "no breakdown").
fn snapshotMappingBreakdown(vmem: *zygos.vm.virtual_mem.VirtualMemory) ?MappingBreakdown {
    if (comptime builtin.os.tag == .linux) {
        const data = readProcSelfFile("/proc/self/smaps", &smaps_scratch) orelse return null;
        const vm_lo = @intFromPtr(vmem.base_ptr);
        const vm_hi = vm_lo + vmem.committed_size;
        return parseSmapsBreakdown(data, vm_lo, vm_hi);
    } else {
        return null;
    }
}

var maps_scratch: [64 * 1024]u8 = undefined;
var exe_path_scratch: [1024]u8 = undefined;
var fault_in_sink: u8 = 0;

const readlink_io = struct {
    extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, bufsiz: usize) isize;
};

// Fault in every page of this process's own file-backed mappings
// -- all of the test binary's load segments, writable, read-only
// and executable -- so the baseline below is sampled with the
// binary's own pages fully resident. The per-mapping breakdown
// recorded on the failing runners put the whole measured excess in
// these mappings, one segment at a time: on cycle 91 the writable
// segment stood at 737,280 of 5,697,536 bytes resident at the
// baseline and reached full residency inside the measured window,
// and on cycle 96 the text segment did the same (2,039,808 of
// 20,627,456 bytes at the baseline, +6,422,528 inside the window)
// because the fault-in then covered only the writable segment. The
// cycle warm-up cannot absorb that growth: the cycles never touch
// the segments, so whether their pages arrive before or after the
// baseline depends on the environment, not on the number of passes
// (the post-reinforcement census: 21 failures in 57 preserved runs
// at the full ten passes). Touching every own page directly
// removes the dependence: after this call no page of the binary
// itself is left to fault in during the measured window. The peak
// check's window (peak sample to post-reclaim sample) is a
// measured window of its own, so the test also calls this before
// its first sample; the call after the warm-up passes re-settles
// the baseline the bound is judged against. Mappings
// without read permission are skipped: a page that cannot be read
// cannot be faulted in by reading. Linux-only, like the breakdown
// above; on other platforms the call is a no-op. The bound, the
// sampling and the reclaim procedure under test are unchanged.
fn faultInOwnFileBackedPages() void {
    if (comptime builtin.os.tag != .linux) return;
    const n_raw = readlink_io.readlink("/proc/self/exe", &exe_path_scratch, exe_path_scratch.len);
    if (n_raw <= 0) return;
    const exe_path = exe_path_scratch[0..@intCast(n_raw)];
    const data = readProcSelfFile("/proc/self/maps", &maps_scratch) orelse return;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (!isSmapsHeader(line)) continue;
        const sp = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        if (sp + 1 >= line.len or line[sp + 1] != 'r') continue;
        if (!std.mem.eql(u8, recoverPathname(line), exe_path)) continue;
        const dash = std.mem.indexOfScalar(u8, line, '-').?;
        const start = std.fmt.parseInt(usize, line[0..dash], 16) catch continue;
        const end = std.fmt.parseInt(usize, line[dash + 1 .. sp], 16) catch continue;
        var addr = start;
        while (addr < end) : (addr += std.heap.page_size_min) {
            fault_in_sink +%= @as(*const volatile u8, @ptrFromInt(addr)).*;
        }
    }
}

fn printMappingCats(label: []const u8, cats: MappingCats) void {
    std.debug.print("compactor RSS mapping breakdown {s} (bytes): vmregion={d} anon={d} heap={d} stack={d} file_self={d} file_libc={d} file_other={d} special={d} total={d}\n", .{ label, cats.vmregion, cats.anon, cats.heap, cats.stack, cats.file_self, cats.file_libc, cats.file_other, cats.special, cats.total() });
}

fn catDelta(fin: usize, base: usize) i64 {
    return @as(i64, @intCast(fin)) - @as(i64, @intCast(base));
}

fn printMappingDelta(label: []const u8, base: MappingCats, fin: MappingCats) void {
    std.debug.print("compactor RSS mapping delta {s} (bytes): vmregion={d} anon={d} heap={d} stack={d} file_self={d} file_libc={d} file_other={d} special={d} total={d}\n", .{ label, catDelta(fin.vmregion, base.vmregion), catDelta(fin.anon, base.anon), catDelta(fin.heap, base.heap), catDelta(fin.stack, base.stack), catDelta(fin.file_self, base.file_self), catDelta(fin.file_libc, base.file_libc), catDelta(fin.file_other, base.file_other), catDelta(fin.special, base.special), catDelta(fin.total(), base.total()) });
}

fn printLargestMappings(label: []const u8, bd: MappingBreakdown) void {
    std.debug.print("compactor RSS largest mappings {s}:\n", .{label});
    for (bd.largest[0..bd.largest_count]) |entry| {
        std.debug.print("compactor RSS mapping rss={d} {s}\n", .{ entry.rss, entry.header[0..entry.header_len] });
    }
}

test "RSS peak check with the binary's own pages faulted in inside the window" {
    // The peak check of the long-duration test below judges a
    // whole-process drop, so pages of the binary itself that arrive
    // inside its window are charged against the reclaim. This test
    // runs the same check with the arrival forced: the binary's own
    // pages are faulted in between the peak sample and the reclaim,
    // and the check must still see the region's drop, because the
    // settlement at the top leaves no own page to arrive. It must
    // stay above the long-duration test: it needs a process whose
    // own pages are not settled yet, and once any test in this
    // binary settles them no later test can unsettle them.
    const allocator = std.testing.allocator;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    faultInOwnFileBackedPages();
    const rss_initial = getCurrentRssBytes() orelse return error.SkipZigTest;

    const mem_instance = try store.mems.addOne(allocator);
    mem_instance.* = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 256, .max = 256 });
    try std.testing.expectEqual(@as(usize, 256 * 65536), mem_instance.data.len);

    const vmem = &(mem_instance.virtual_mem orelse return error.SkipZigTest);

    var off: usize = 0;
    while (off < mem_instance.data.len) : (off += 4096) {
        mem_instance.data[off] = 0xAA;
    }
    mem_instance.markMemoryWrite(0, mem_instance.data.len);
    const rss_peak = getCurrentRssBytes() orelse return error.SkipZigTest;
    try std.testing.expect(rss_peak >= rss_initial + 8 * 1024 * 1024);

    // The forced arrival: every own page not yet resident faults in
    // here, inside the window. Under the settlement above, this call
    // finds nothing left to fault in.
    faultInOwnFileBackedPages();

    try vmem.reset_pages();
    vmem.discardUnmodifiedPagesOs();
    var warm_up: usize = 0;
    while (warm_up < 10) : (warm_up += 1) {
        try dirtyAndReclaimCycle(mem_instance, vmem, 0);
    }
    const rss_after_reclaim = getCurrentRssBytes() orelse return error.SkipZigTest;
    try std.testing.expect(rss_after_reclaim < rss_peak - 8 * 1024 * 1024);
}

test "Long-Duration RSS Memory Stability & Zero Degradation Test" {
    const allocator = std.testing.allocator;

    var store = zygos.vm.Store.init(allocator);
    defer store.deinit();

    // Settle the binary's own file-backed pages before the first
    // sample. The peak check below compares whole-process samples
    // taken around the reclaim, and until now its window ran
    // unsettled: the directed fault-in further down sits after this
    // check, placed there for the bound's baseline. On the merge
    // queue run of 2026-12-24 the binary's own segments faulted in
    // +9,084,928 bytes inside this window (text +4,063,232, the
    // writable segment +5,021,696) while the VM region went from
    // fully resident to zero, and the late arrival consumed the
    // drop: actual 7,671,808 of the required 8,388,608. With every
    // own page resident from the start, no own page is left to
    // arrive inside the window. The later fault-in stays: it
    // re-settles the baseline the bound is judged against.
    faultInOwnFileBackedPages();
    const rss_initial = getCurrentRssBytes() orelse return error.SkipZigTest;

    // 256 WASM pages = 16 MiB linear memory backed by VirtualMemory
    const mem_instance = try store.mems.addOne(allocator);
    mem_instance.* = try zygos.vm.MemoryInstance.init(allocator, .{ .min = 256, .max = 256 });
    try std.testing.expectEqual(@as(usize, 256 * 65536), mem_instance.data.len);

    const vmem = &(mem_instance.virtual_mem orelse return error.SkipZigTest);

    // MemoryInstance.init zero-commits all pages; touch 4KB stride to verify resident peak
    var off: usize = 0;
    while (off < mem_instance.data.len) : (off += 4096) {
        mem_instance.data[off] = 0xAA;
    }
    mem_instance.markMemoryWrite(0, mem_instance.data.len);
    const rss_peak = getCurrentRssBytes() orelse return error.SkipZigTest;
    try std.testing.expect(rss_peak >= rss_initial + 8 * 1024 * 1024);
    // Record the per-mapping breakdown at the peak point, right
    // after the peak sample: the snapshot runs after the sample, so
    // the pages it touches cannot move the peak figure, and the
    // baseline snapshot below re-touches the same pages before the
    // post-reclaim sample, so that sample is unchanged either. The
    // record is silent here; only the peak check's failure branch
    // prints it, next to the baseline record.
    const mapping_peak = snapshotMappingBreakdown(vmem);

    // Real decommit / MADV_DONTNEED reclamation must drop physical RSS significantly
    try vmem.reset_pages();
    vmem.discardUnmodifiedPagesOs();
    // Warm-up passes: run the dirty + reclaim cycle ten times before
    // sampling the baseline -- the full length of the measured loop
    // below. The RSS figures here are whole-process, so they also
    // count the test binary's own file pages; on a cold binary some of
    // those pages become resident while the cycles below execute, and
    // a baseline sampled beforehand would charge that growth to the
    // cycles. The measured series behind this warm-up (per-mapping
    // resident counts taken on the failing runner) showed the growth
    // finishing late: the binary's writable file segment (5,572 KiB)
    // stood at 692 KiB resident right after the reclaim and reached
    // full residency only at the end of the ten cycles -- a late step
    // of 4,880 KiB that one warm-up pass did not absorb on every run.
    // The passes absorb the growth the cycle work itself drives,
    // but the census taken after this warm-up reached full length
    // falsified the passes as the whole cure: the segment's
    // residency is not driven by the cycles (they never touch it),
    // so on some runs it still arrived inside the measured window
    // (21 failures in 57 preserved runs; the cycle-91 breakdown put
    // the whole excess in the writable segment, the cycle-96
    // breakdown in the text segment). The directed fault-in after
    // the passes settles the binary's own file-backed segments
    // before the baseline the bound is judged against, instead of
    // relying on the passes to settle them. The bound and the
    // reclaim procedure under test are unchanged.
    var warm_up: usize = 0;
    while (warm_up < 10) : (warm_up += 1) {
        try dirtyAndReclaimCycle(mem_instance, vmem, 0);
    }
    // Record the per-mapping breakdown at the baseline point, before
    // the baseline sample below: the pages this diagnostic itself
    // touches (its buffer and code) then belong to the baseline
    // instead of being charged to the measured window. The success
    // path stays silent -- the breakdown is printed only by the
    // failure branch below, next to the poll trace. Both records
    // are re-taken after the fault-in below, so the baseline the
    // bound is judged against is the settled one; this first pair
    // serves the peak check that follows it, whose samples are
    // settled by the fault-in at the top of the test.
    var mapping_baseline = snapshotMappingBreakdown(vmem);
    var rss_after_reclaim = getCurrentRssBytes() orelse return error.SkipZigTest;
    // If the peak check below fails, print the three samples and
    // the two recorded breakdowns first, so the log decomposes the
    // shortfall instead of showing a bare assertion line; the check
    // itself is unchanged.
    if (rss_after_reclaim >= rss_peak - 8 * 1024 * 1024) {
        std.debug.print("compactor RSS peak check failure: rss_initial={d} rss_peak={d} rss_after_reclaim={d} required_drop={d} actual_drop={d}\n", .{ rss_initial, rss_peak, rss_after_reclaim, @as(usize, 8 * 1024 * 1024), @as(i64, @intCast(rss_peak)) - @as(i64, @intCast(rss_after_reclaim)) });
        if (mapping_peak) |peak| {
            if (mapping_baseline) |reclaim| {
                printMappingCats("at peak", peak.cats);
                printMappingCats("at reclaim", reclaim.cats);
                printMappingDelta("reclaim-minus-peak", peak.cats, reclaim.cats);
                printLargestMappings("at peak", peak);
                printLargestMappings("at reclaim", reclaim);
            } else {
                std.debug.print("compactor RSS mapping breakdown unavailable at the reclaim point (smaps read failed)\n", .{});
            }
        } else {
            std.debug.print("compactor RSS mapping breakdown unavailable at the peak point (smaps read failed)\n", .{});
        }
    }
    try std.testing.expect(rss_after_reclaim < rss_peak - 8 * 1024 * 1024);
    faultInOwnFileBackedPages();
    mapping_baseline = snapshotMappingBreakdown(vmem);
    rss_after_reclaim = getCurrentRssBytes() orelse return error.SkipZigTest;

    // Repeat dirty + reclaim cycles and ensure RSS does not drift upwards
    var cycle: usize = 0;
    while (cycle < 10) : (cycle += 1) {
        try dirtyAndReclaimCycle(mem_instance, vmem, @truncate(cycle));
    }
    // Poll the final RSS instead of trusting one instantaneous sample:
    // whole-process RSS also counts pages the compactor does not own (the
    // test binary's own file pages, thread stacks, allocator arenas), and
    // on a shared runner a transient excess at a single instant is not
    // retention. The reclaim procedure under test is unchanged (the loop's
    // reset_pages); only the sampling changes. Pages the compactor truly
    // failed to reclaim stay resident for the whole window, so the bound
    // below keeps its bite: it is the same bound, on the settled value.
    var rss_final = getCurrentRssBytes() orelse return error.SkipZigTest;
    // Keep every sample of the settle window: if the bound below fails,
    // the failure branch prints the trace, so the log shows the size and
    // shape of the excess instead of a bare assertion line. Recording the
    // samples does not change the sampling, the bound, or the reclaim
    // procedure under test, and the success path prints nothing.
    var poll_trace: [101]usize = undefined;
    poll_trace[0] = rss_final;
    var poll_count: usize = 1;
    var waited_ms: u32 = 0;
    while (rss_final > rss_after_reclaim + 2 * 1024 * 1024 and waited_ms < 5000) : (waited_ms += 50) {
        sleepMs(50);
        rss_final = getCurrentRssBytes() orelse return error.SkipZigTest;
        if (poll_count < poll_trace.len) {
            poll_trace[poll_count] = rss_final;
            poll_count += 1;
        }
    }
    if (rss_final > rss_after_reclaim + 2 * 1024 * 1024) {
        std.debug.print("compactor RSS stability failure: rss_after_reclaim={d} rss_final={d} bound={d} excess={d} polls={d} waited_ms={d}\n", .{ rss_after_reclaim, rss_final, rss_after_reclaim + 2 * 1024 * 1024, rss_final - rss_after_reclaim, poll_count, waited_ms });
        std.debug.print("compactor RSS poll trace (bytes):", .{});
        for (poll_trace[0..poll_count]) |sample| {
            std.debug.print(" {d}", .{sample});
        }
        std.debug.print("\n", .{});
        if (mapping_baseline) |baseline| {
            if (snapshotMappingBreakdown(vmem)) |failure_breakdown| {
                printMappingCats("at baseline", baseline.cats);
                printMappingCats("at failure", failure_breakdown.cats);
                printMappingDelta("failure-minus-baseline", baseline.cats, failure_breakdown.cats);
                printLargestMappings("at baseline", baseline);
                printLargestMappings("at failure", failure_breakdown);
            } else {
                std.debug.print("compactor RSS mapping breakdown unavailable at the failure point (smaps read failed)\n", .{});
            }
        }
    }
    try std.testing.expect(rss_final <= rss_after_reclaim + 2 * 1024 * 1024);
}
