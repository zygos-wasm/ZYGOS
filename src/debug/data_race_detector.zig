const std = @import("std");
const dwarf = @import("../dwarf.zig");
const BlockingMutex = @import("../module.zig").BlockingMutex;

pub const ShadowSlot = struct {
    seq: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    thread_id: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    meta: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    pc: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
};

pub const ShadowCell = struct {
    // Keeps history of the last 4 concurrent accesses with tear-free full 64-bit PC and Thread ID
    slots: [4]ShadowSlot = @splat(.{}),
    // Atomic circular write cursor
    write_ptr: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
};

inline fn encodeMeta(is_write: bool, is_atomic: bool) u64 {
    const write_val: u64 = if (is_write) 1 else 0;
    const atomic_val: u64 = if (is_atomic) 2 else 0;
    const valid_val: u64 = 4;
    return write_val | atomic_val | valid_val;
}

inline fn decodeAccess(meta: u64, tid: u64, pc: u64) struct { pc: usize, thread_id: u64, is_write: bool, is_atomic: bool, is_valid: bool } {
    return .{
        .pc = @as(usize, @truncate(pc)),
        .thread_id = tid,
        .is_write = (meta & 1) != 0,
        .is_atomic = (meta & 2) != 0,
        .is_valid = (meta & 4) != 0,
    };
}

pub const DataRaceDetector = struct {
    pub const FuncMapEntry = struct {
        name: []const u8,
        func_idx: u32,
        start_offset: usize,
        end_offset: usize,
    };

    shadow_mem: []ShadowCell,
    allocator: std.mem.Allocator,
    dwarf_ctx: ?*const dwarf.DwarfContext = null,
    mutex: BlockingMutex = .{},
    func_map: std.ArrayList(FuncMapEntry) = .empty,

    pub fn init(allocator: std.mem.Allocator, mem_size: usize) !*DataRaceDetector {
        const self = try allocator.create(DataRaceDetector);
        errdefer allocator.destroy(self);
        // Maps 1 ShadowCell for each 4 bytes of linear memory
        const cells_count = (std.math.add(usize, mem_size, 3) catch std.math.maxInt(usize)) / 4;
        const shadow = try allocator.alloc(ShadowCell, cells_count);
        for (shadow) |*cell| {
            cell.* = .{};
        }
        self.* = .{
            .shadow_mem = shadow,
            .allocator = allocator,
            .dwarf_ctx = null,
            .mutex = .{},
            .func_map = .empty,
        };
        return self;
    }

    pub fn deinit(self: *DataRaceDetector) void {
        self.allocator.free(self.shadow_mem);
        for (self.func_map.items) |entry| {
            self.allocator.free(entry.name);
        }
        self.func_map.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    pub fn registerFunc(self: *DataRaceDetector, name: []const u8, func_idx: u32, start: usize, end: usize) !void {
        self.mutex.lock();
        defer self.mutex.unlock();
        const dup = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(dup);
        try self.func_map.append(self.allocator, .{
            .name = dup,
            .func_idx = func_idx,
            .start_offset = start,
            .end_offset = end,
        });
    }

    pub fn checkAccess(self: *DataRaceDetector, thread_id: std.Thread.Id, offset: usize, size: usize, is_write: bool, is_atomic: bool, pc: usize) void {
        if (size == 0 or self.shadow_mem.len == 0) return;
        const cell_start = offset / 4;
        const max_byte = self.shadow_mem.len * 4 - 1;
        const raw_end = (std.math.add(usize, offset, size) catch max_byte) -| 1;
        const cell_end = @min(raw_end / 4, self.shadow_mem.len - 1);
        if (cell_start > cell_end) return;

        var c: usize = cell_start;
        while (c <= cell_end) : (c += 1) {
            const cell = &self.shadow_mem[c];

            // Check all 4 history slots to cover complex data races
            const curr_tid: u64 = @intCast(thread_id);
            for (&cell.slots) |*slot| {
                const s1 = slot.seq.load(.seq_cst);
                if ((s1 & 1) != 0) continue;
                const prev_meta = slot.meta.load(.acquire);
                const prev_tid = slot.thread_id.load(.acquire);
                const prev_pc = slot.pc.load(.acquire);
                const s2 = slot.seq.load(.seq_cst);
                if (s1 != s2) continue;
                const prev = decodeAccess(prev_meta, prev_tid, prev_pc);

                if (prev.is_valid) {
                    if (prev.thread_id != curr_tid) {
                        const has_write = prev.is_write or is_write;
                        const any_non_atomic = !prev.is_atomic or !is_atomic;
                        if (has_write and any_non_atomic) {
                            self.mutex.lock();
                            defer self.mutex.unlock();

                            // Data race detected!
                            const op_curr = if (is_write) "WRITE" else "READ";
                            const op_prev = if (prev.is_write) "WRITE" else "READ";

                            // Resolve DWARF symbols to enrich the report
                            var file_curr: []const u8 = "unknown";
                            var line_curr: u32 = 0;
                            var file_prev: []const u8 = "unknown";
                            var line_prev: u32 = 0;

                            var func_name_curr: ?[]const u8 = null;
                            var func_offset_curr: usize = 0;
                            var func_name_prev: ?[]const u8 = null;
                            var func_offset_prev: usize = 0;

                            // If the high part of the TSan PC contains func_idx (JIT case)
                            const pc_u64: u64 = @intCast(pc);
                            const prev_pc_u64: u64 = @intCast(prev.pc);
                            const is_jit_pc = (pc_u64 >> 32) != 0;
                            const is_prev_jit_pc = (prev_pc_u64 >> 32) != 0;

                            if (self.dwarf_ctx) |d| {
                                if (!is_jit_pc) {
                                    if (d.resolveSymbol(pc)) |info| {
                                        file_curr = info.file;
                                        line_curr = info.line;
                                    }
                                }
                                if (!is_prev_jit_pc) {
                                    if (d.resolveSymbol(prev.pc)) |info| {
                                        file_prev = info.file;
                                        line_prev = info.line;
                                    }
                                }
                            }

                            // Logical symbol resolution fallback for stripped/DWARF-less binaries
                            if (is_jit_pc) {
                                const f_idx = @as(u32, @intCast(pc_u64 >> 32));
                                const rel_pc = pc & 0xFFFFFFFF;
                                for (self.func_map.items) |entry| {
                                    if (entry.func_idx == f_idx) {
                                        func_name_curr = entry.name;
                                        func_offset_curr = rel_pc;
                                        break;
                                    }
                                }
                            } else if (line_curr == 0) {
                                for (self.func_map.items) |entry| {
                                    if (pc >= entry.start_offset and pc < entry.end_offset) {
                                        func_name_curr = entry.name;
                                        func_offset_curr = pc - entry.start_offset;
                                        break;
                                    }
                                }
                            }

                            if (is_prev_jit_pc) {
                                const f_idx = @as(u32, @intCast(prev_pc_u64 >> 32));
                                const rel_pc = prev.pc & 0xFFFFFFFF;
                                for (self.func_map.items) |entry| {
                                    if (entry.func_idx == f_idx) {
                                        func_name_prev = entry.name;
                                        func_offset_prev = rel_pc;
                                        break;
                                    }
                                }
                            } else if (line_prev == 0) {
                                for (self.func_map.items) |entry| {
                                    if (prev.pc >= entry.start_offset and prev.pc < entry.end_offset) {
                                        func_name_prev = entry.name;
                                        func_offset_prev = prev.pc - entry.start_offset;
                                        break;
                                    }
                                }
                            }

                            const log_curr_dwarf = if (func_name_curr) |f| f else file_curr;
                            const log_curr_offset = if (func_name_curr != null) func_offset_curr else @as(usize, line_curr);
                            const log_prev_dwarf = if (func_name_prev) |f| f else file_prev;
                            const log_prev_offset = if (func_name_prev != null) func_offset_prev else @as(usize, line_prev);

                            std.debug.print(
                                \\WARNING: ThreadSanitizer: data-race detected on guest memory!
                                \\  Concurring {s} at guest PC 0x{x} ({s}:{d}) by Thread {d}
                                \\  Previous {s} at guest PC 0x{x} ({s}:{d}) by Thread {d}
                                \\  Guest memory offset: 0x{x} (size {d} bytes)
                                \\
                            , .{ op_curr, pc, log_curr_dwarf, log_curr_offset, thread_id, op_prev, prev.pc, log_prev_dwarf, log_prev_offset, prev.thread_id, offset, size });
                        }
                    }
                }
            }

            // Atomic circular recording of the new access using MPMC CAS seqlock slot publish
            const slot_idx = cell.write_ptr.fetchAdd(1, .monotonic) % 4;
            const target = &cell.slots[slot_idx];
            while (true) {
                const seq = target.seq.load(.acquire);
                if ((seq & 1) != 0) {
                    std.atomic.spinLoopHint();
                    continue;
                }
                if (target.seq.cmpxchgWeak(seq, seq +% 1, .seq_cst, .acquire) == null) {
                    target.pc.store(@intCast(pc), .release);
                    target.thread_id.store(curr_tid, .release);
                    target.meta.store(encodeMeta(is_write, is_atomic), .release);
                    target.seq.store(seq +% 2, .seq_cst);
                    break;
                }
            }
        }
    }
};
