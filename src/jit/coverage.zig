const std = @import("std");
const builtin = @import("builtin");
const module_pkg = @import("../module.zig");
const ir = @import("ir.zig");

/// Heap-allocated hit counter for one registered block. A counter
/// lives at a stable address from registration until the generator is
/// deinited, so emitted code can increment it inline (the
/// PgoBranchCounter pattern in the PGO profiler). `hits` must stay at
/// offset 0; the x86_64 emitter asserts the layout at comptime.
pub const BlockHitCounter = struct {
    hits: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn record(self: *BlockHitCounter) void {
        _ = self.hits.fetchAdd(1, .monotonic);
    }

    pub fn load(self: *const BlockHitCounter) u64 {
        return self.hits.load(.monotonic);
    }
};

/// Dynamic JIT Code Coverage Generator
/// Records execution paths and block hit frequencies for compiled JIT instructions.
pub const JitCodeCoverageGenerator = struct {
    pub const BlockCoverage = struct {
        function_index: u32,
        basic_block_id: u32,
        bytecode_offset: u32,
    };

    allocator: std.mem.Allocator,
    blocks: std.AutoHashMap(u64, BlockCoverage),
    counters: std.AutoHashMap(u64, *BlockHitCounter),
    mutex: module_pkg.BlockingMutex = .{},
    /// Hits that arrived for a block that was never registered. Counted
    /// by name instead of vanishing: a nonzero value means hits are
    /// being recorded against blocks the registry does not know.
    orphan_hits: u64 = 0,
    /// Blocks registered with bytecode offset 0. Offset 0 is both the
    /// legitimate start of a function's entry block (the first
    /// instruction of a body sits at pc 0) and the unset value of
    /// BasicBlock.wasm_pc, so registrations there are counted by name
    /// instead of being silently trusted as located offsets.
    zero_offset_blocks: u64 = 0,
    /// Functions that were promoted off the baseline tier. Promotion
    /// replaces the instrumented baseline body, so a promoted
    /// function's counters stop advancing while the function keeps
    /// running; the export carries the state per function instead of
    /// letting frozen counts read as full coverage.
    promoted_functions: std.AutoHashMap(u32, void),

    pub fn init(allocator: std.mem.Allocator) JitCodeCoverageGenerator {
        return .{
            .allocator = allocator,
            .blocks = std.AutoHashMap(u64, BlockCoverage).init(allocator),
            .counters = std.AutoHashMap(u64, *BlockHitCounter).init(allocator),
            .promoted_functions = std.AutoHashMap(u32, void).init(allocator),
        };
    }

    fn makeKey(func_idx: u32, bb_id: u32) u64 {
        return (@as(u64, func_idx) << 32) | @as(u64, bb_id);
    }

    /// Registers basic block compilation in the JIT compiler.
    /// Registration is cumulative: registering the same block again
    /// (a recompile or tier-up of the same function) keeps the entry
    /// and the hits it already accumulated instead of resetting them.
    pub fn registerBlock(self: *JitCodeCoverageGenerator, func_idx: u32, bb_id: u32, bytecode_offset: u32) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const key = makeKey(func_idx, bb_id);
        const gop = try self.blocks.getOrPut(key);
        if (!gop.found_existing) {
            const counter = self.allocator.create(BlockHitCounter) catch |err| {
                _ = self.blocks.remove(key);
                return err;
            };
            counter.* = .{};
            self.counters.put(key, counter) catch |err| {
                self.allocator.destroy(counter);
                _ = self.blocks.remove(key);
                return err;
            };
            gop.value_ptr.* = .{
                .function_index = func_idx,
                .basic_block_id = bb_id,
                .bytecode_offset = bytecode_offset,
            };
            if (bytecode_offset == 0) self.zero_offset_blocks += 1;
        }
    }

    /// Start offset of a CFG block. The builder stamps every
    /// instruction with its decode pc but leaves BasicBlock.wasm_pc at
    /// its default for most blocks, so the first instruction carries
    /// the block's start; a block whose wasm_pc was set (for example a
    /// loop header patched from an OSR snapshot) keeps its own value.
    /// An empty block with no wasm_pc has no derivable offset and
    /// registers as 0, where the zero-offset count names it.
    fn blockStartOffset(bb: *const ir.BasicBlock) u32 {
        if (bb.wasm_pc != 0) return bb.wasm_pc;
        if (bb.instructions.items.len > 0) return bb.instructions.items[0].wasm_pc;
        return 0;
    }

    /// Registers every block of a freshly built CFG under func_idx.
    /// Called from the dispatcher compile path when coverage is on.
    pub fn registerCfgBlocks(self: *JitCodeCoverageGenerator, func_idx: u32, cfg: *const ir.ControlFlowGraph) !void {
        for (cfg.blocks.items) |*bb| {
            try self.registerBlock(func_idx, bb.id, blockStartOffset(bb));
        }
    }

    /// Increments hit counters for an executed JIT block. A hit for a
    /// block that was never registered is counted in orphan_hits
    /// instead of disappearing without a signal.
    pub fn recordHit(self: *JitCodeCoverageGenerator, func_idx: u32, bb_id: u32) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const key = makeKey(func_idx, bb_id);
        if (self.counters.get(key)) |counter| {
            counter.record();
        } else {
            self.orphan_hits +|= 1;
        }
    }

    /// The emission-side counter for a registered block, or null when
    /// the block was never registered. The pointer is stable from
    /// registration until deinit, so the emitter can embed the counter
    /// address in the emitted code (the PGO pattern).
    pub fn counterFor(self: *JitCodeCoverageGenerator, func_idx: u32, bb_id: u32) ?*BlockHitCounter {
        self.mutex.lock();
        defer self.mutex.unlock();

        return self.counters.get(makeKey(func_idx, bb_id));
    }

    /// Current hit count of a registered block, or null when the
    /// block was never registered.
    pub fn getBlockCount(self: *JitCodeCoverageGenerator, func_idx: u32, bb_id: u32) ?u64 {
        self.mutex.lock();
        defer self.mutex.unlock();

        const counter = self.counters.get(makeKey(func_idx, bb_id)) orelse return null;
        return counter.load();
    }

    /// Records that a function left the baseline tier, so its
    /// counters no longer advance. Infallible by design: losing the
    /// marker under allocation failure degrades the export's
    /// promotion lines, never the program being measured.
    pub fn markFunctionPromoted(self: *JitCodeCoverageGenerator, func_idx: u32) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        self.promoted_functions.put(func_idx, {}) catch {};
    }

    /// Whether the function was promoted off the baseline tier (see
    /// markFunctionPromoted).
    pub fn isFunctionPromoted(self: *JitCodeCoverageGenerator, func_idx: u32) bool {
        self.mutex.lock();
        defer self.mutex.unlock();

        return self.promoted_functions.contains(func_idx);
    }

    /// Number of functions marked promoted so far.
    pub fn promotedFunctionCount(self: *JitCodeCoverageGenerator) u32 {
        self.mutex.lock();
        defer self.mutex.unlock();

        return self.promoted_functions.count();
    }

    const ExportEntry = struct {
        block: BlockCoverage,
        count: u64,

        fn lessThan(_: void, a: ExportEntry, b: ExportEntry) bool {
            if (a.block.function_index != b.block.function_index)
                return a.block.function_index < b.block.function_index;
            return a.block.basic_block_id < b.block.basic_block_id;
        }
    };

    /// Exports the versioned coverage report. The header declares the
    /// format version, the module, the target architecture and the
    /// aggregate counts; each function then gets one record keyed by
    /// block id, so blocks that share a wasm offset stay distinct
    /// (the defect the legacy LCOV export cannot express). ZB is the
    /// exact per-block record; DA is the legacy line view, in which
    /// blocks sharing an offset merge into one line. Output order is
    /// fully sorted, so two exports of the same state are
    /// byte-identical.
    pub fn exportReport(self: *JitCodeCoverageGenerator, writer: anytype, module_name: []const u8) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        var entries: std.ArrayList(ExportEntry) = .empty;
        defer entries.deinit(self.allocator);

        var it = self.blocks.iterator();
        while (it.next()) |entry| {
            const count: u64 = if (self.counters.get(entry.key_ptr.*)) |counter| counter.load() else 0;
            try entries.append(self.allocator, .{ .block = entry.value_ptr.*, .count = count });
        }
        std.mem.sort(ExportEntry, entries.items, {}, ExportEntry.lessThan);

        var function_count: u64 = 0;
        var hit_blocks: u64 = 0;
        var prev_func: ?u32 = null;
        for (entries.items) |e| {
            if (prev_func == null or prev_func.? != e.block.function_index) {
                function_count += 1;
                prev_func = e.block.function_index;
            }
            if (e.count > 0) hit_blocks += 1;
        }

        try writer.print("# zygos-jit-coverage format=1\n", .{});
        try writer.print("# module={s}\n", .{module_name});
        try writer.print("# arch={s}\n", .{@tagName(builtin.cpu.arch)});
        try writer.print("# functions={d} blocks={d} hit-blocks={d}\n", .{ function_count, entries.items.len, hit_blocks });
        try writer.print("# orphan-hits={d} zero-offset-blocks={d}\n", .{ self.orphan_hits, self.zero_offset_blocks });
        try writer.print("# promoted-functions={d}\n", .{self.promoted_functions.count()});
        try writer.writeAll("# ZB is the exact per-block record: ZB:<block id>,<wasm offset>,<hits>.\n");
        try writer.writeAll("# DA is the legacy line view: blocks sharing a wasm offset merge into one DA line.\n");
        try writer.writeAll("TN:ZYGOS_JIT_COVERAGE\n");

        var idx: usize = 0;
        while (idx < entries.items.len) {
            const func_idx = entries.items[idx].block.function_index;
            const func_start = idx;
            while (idx < entries.items.len and entries.items[idx].block.function_index == func_idx) idx += 1;
            const func_entries = entries.items[func_start..idx];

            try writer.print("SF:{s}:func {d}\n", .{ module_name, func_idx });
            try writer.print("ZP:{d}\n", .{@intFromBool(self.promoted_functions.contains(func_idx))});
            var total: u64 = 0;
            var func_hit: u64 = 0;
            for (func_entries) |e| {
                try writer.print("ZB:{d},{d},{d}\n", .{ e.block.basic_block_id, e.block.bytecode_offset, e.count });
                total += e.count;
                if (e.count > 0) func_hit += 1;
            }
            // Legacy line view: merge this function's blocks by
            // offset and print the offsets ascending.
            var merged: std.ArrayList(ExportEntry) = .empty;
            defer merged.deinit(self.allocator);
            for (func_entries) |e| {
                var found: ?*ExportEntry = null;
                for (merged.items) |*m| {
                    if (m.block.bytecode_offset == e.block.bytecode_offset) {
                        found = m;
                        break;
                    }
                }
                if (found) |m| {
                    m.count += e.count;
                } else {
                    try merged.append(self.allocator, e);
                }
            }
            std.mem.sort(ExportEntry, merged.items, {}, struct {
                fn byOffset(_: void, a: ExportEntry, b: ExportEntry) bool {
                    return a.block.bytecode_offset < b.block.bytecode_offset;
                }
            }.byOffset);
            for (merged.items) |m| {
                try writer.print("DA:{d},{d}\n", .{ m.block.bytecode_offset, m.count });
            }
            try writer.print("FNDA:{d},func {d}\n", .{ total, func_idx });
            try writer.print("LF:{d}\n", .{func_entries.len});
            try writer.print("LH:{d}\n", .{func_hit});
            try writer.writeAll("end_of_record\n");
        }
    }

    /// Exports coverage report in LCOV (.info) format
    pub fn exportLcov(self: *JitCodeCoverageGenerator, writer: anytype) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        try writer.writeAll("TN:ZYGOS_JIT_COVERAGE\nSF:src/jit_compiled_module.wasm\n");

        var it = self.blocks.iterator();
        var total_hits: u64 = 0;
        var total_blocks: u64 = 0;

        while (it.next()) |entry| {
            const block = entry.value_ptr.*;
            const count: u64 = if (self.counters.get(entry.key_ptr.*)) |counter| counter.load() else 0;
            total_blocks += 1;
            if (count > 0) total_hits += 1;

            try writer.print("DA:{d},{d}\n", .{ block.bytecode_offset, count });
        }

        try writer.print("LH:{d}\nLF:{d}\nend_of_record\n", .{ total_hits, total_blocks });
    }

    pub fn deinit(self: *JitCodeCoverageGenerator) void {
        var it = self.counters.valueIterator();
        while (it.next()) |counter| {
            self.allocator.destroy(counter.*);
        }
        self.counters.deinit();
        self.blocks.deinit();
        self.promoted_functions.deinit();
    }
};

test "JitCodeCoverageGenerator: registers blocks and exports LCOV" {
    const allocator = std.testing.allocator;

    var cov = JitCodeCoverageGenerator.init(allocator);
    defer cov.deinit();

    try cov.registerBlock(0, 1, 0x10);
    try cov.registerBlock(0, 2, 0x25);

    cov.recordHit(0, 1);
    cov.recordHit(0, 1);

    var lcov_aw: std.Io.Writer.Allocating = .init(allocator);
    defer lcov_aw.deinit();

    try cov.exportLcov(&lcov_aw.writer);

    const out = lcov_aw.written();
    try std.testing.expect(out.len > 0);
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "TN:ZYGOS_JIT_COVERAGE"));
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "DA:16,2\n"));
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "DA:37,0\n"));
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "LH:1\n"));
    try std.testing.expect(std.mem.containsAtLeast(u8, out, 1, "LF:2\n"));
}

test "JitCodeCoverageGenerator: re-registration is cumulative and orphan hits are counted" {
    const allocator = std.testing.allocator;

    var cov = JitCodeCoverageGenerator.init(allocator);
    defer cov.deinit();

    try cov.registerBlock(3, 0, 0);
    try std.testing.expectEqual(@as(u64, 1), cov.zero_offset_blocks);

    cov.recordHit(3, 0);
    cov.recordHit(3, 0);

    // Re-registering the same block (recompile / tier-up) must not
    // reset the accumulated hits nor count the block twice.
    try cov.registerBlock(3, 0, 0);
    try std.testing.expectEqual(@as(usize, 1), cov.blocks.count());
    try std.testing.expectEqual(@as(u64, 1), cov.zero_offset_blocks);

    var it = cov.blocks.iterator();
    const entry = it.next().?;
    try std.testing.expectEqual(@as(?u64, 2), cov.getBlockCount(3, 0));
    try std.testing.expectEqual(@as(u32, 0), entry.value_ptr.bytecode_offset);

    // A hit for a block that was never registered is named, not lost.
    cov.recordHit(9, 9);
    try std.testing.expectEqual(@as(u64, 1), cov.orphan_hits);
    try std.testing.expectEqual(@as(?u64, 2), cov.getBlockCount(3, 0));
    try std.testing.expectEqual(@as(?u64, null), cov.getBlockCount(9, 9));
}

test "JitCodeCoverageGenerator: registerCfgBlocks derives block start offsets" {
    const allocator = std.testing.allocator;

    var cov = JitCodeCoverageGenerator.init(allocator);
    defer cov.deinit();

    var cfg = ir.ControlFlowGraph.init(allocator);
    defer cfg.deinit();

    // Block 0: no wasm_pc of its own; first instruction sits at pc 0.
    const b0 = try cfg.newBlock();
    try cfg.getBlock(b0).instructions.append(.{ .op = .nop, .wasm_pc = 0 });
    try cfg.getBlock(b0).instructions.append(.{ .op = .nop, .wasm_pc = 3 });
    // Block 1: wasm_pc set on the block itself wins over instructions.
    const b1 = try cfg.newBlock();
    cfg.getBlock(b1).wasm_pc = 42;
    try cfg.getBlock(b1).instructions.append(.{ .op = .nop, .wasm_pc = 40 });
    // Block 2: offset comes from its first instruction.
    const b2 = try cfg.newBlock();
    try cfg.getBlock(b2).instructions.append(.{ .op = .nop, .wasm_pc = 11 });
    // Block 3: empty and unlocated; registers as 0 and is counted.
    _ = try cfg.newBlock();

    try cov.registerCfgBlocks(5, &cfg);

    try std.testing.expectEqual(@as(usize, 4), cov.blocks.count());
    try std.testing.expectEqual(@as(u64, 2), cov.zero_offset_blocks);

    var seen: [4]?u32 = @splat(null);
    var it = cov.blocks.iterator();
    while (it.next()) |entry| {
        const b = entry.value_ptr.*;
        try std.testing.expectEqual(@as(u32, 5), b.function_index);
        seen[b.basic_block_id] = b.bytecode_offset;
    }
    try std.testing.expectEqual(@as(?u32, 0), seen[0]);
    try std.testing.expectEqual(@as(?u32, 42), seen[1]);
    try std.testing.expectEqual(@as(?u32, 11), seen[2]);
    try std.testing.expectEqual(@as(?u32, 0), seen[3]);
}

test "JitCodeCoverageGenerator: counterFor exposes a stable emission counter" {
    const allocator = std.testing.allocator;

    var cov = JitCodeCoverageGenerator.init(allocator);
    defer cov.deinit();

    // Unregistered blocks have no counter and no count.
    try std.testing.expect(cov.counterFor(1, 2) == null);
    try std.testing.expectEqual(@as(?u64, null), cov.getBlockCount(1, 2));

    try cov.registerBlock(1, 2, 0x30);
    const counter = cov.counterFor(1, 2).?;
    // The emitter embeds this address, so it must not move between
    // lookups, and re-registration must keep the same counter.
    try std.testing.expect(cov.counterFor(1, 2).? == counter);
    try cov.registerBlock(1, 2, 0x30);
    try std.testing.expect(cov.counterFor(1, 2).? == counter);

    counter.record();
    counter.record();
    try std.testing.expectEqual(@as(?u64, 2), cov.getBlockCount(1, 2));
    cov.recordHit(1, 2);
    try std.testing.expectEqual(@as(?u64, 3), cov.getBlockCount(1, 2));
    try std.testing.expectEqual(@as(u64, 3), counter.load());
}
