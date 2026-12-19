const std = @import("std");
const module_pkg = @import("../module.zig");
const ir = @import("ir.zig");

/// Dynamic JIT Code Coverage Generator
/// Records execution paths and block hit frequencies for compiled JIT instructions.
pub const JitCodeCoverageGenerator = struct {
    pub const BlockCoverage = struct {
        function_index: u32,
        basic_block_id: u32,
        bytecode_offset: u32,
        execution_count: u64 = 0,
    };

    allocator: std.mem.Allocator,
    blocks: std.AutoHashMap(u64, BlockCoverage),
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

    pub fn init(allocator: std.mem.Allocator) JitCodeCoverageGenerator {
        return .{
            .allocator = allocator,
            .blocks = std.AutoHashMap(u64, BlockCoverage).init(allocator),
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
            gop.value_ptr.* = .{
                .function_index = func_idx,
                .basic_block_id = bb_id,
                .bytecode_offset = bytecode_offset,
                .execution_count = 0,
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
        if (self.blocks.getPtr(key)) |ptr| {
            ptr.execution_count +|= 1;
        } else {
            self.orphan_hits +|= 1;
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
            total_blocks += 1;
            if (block.execution_count > 0) total_hits += 1;

            try writer.print("DA:{d},{d}\n", .{ block.bytecode_offset, block.execution_count });
        }

        try writer.print("LH:{d}\nLF:{d}\nend_of_record\n", .{ total_hits, total_blocks });
    }

    pub fn deinit(self: *JitCodeCoverageGenerator) void {
        self.blocks.deinit();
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
    try std.testing.expectEqual(@as(u64, 2), entry.value_ptr.execution_count);
    try std.testing.expectEqual(@as(u32, 0), entry.value_ptr.bytecode_offset);

    // A hit for a block that was never registered is named, not lost.
    cov.recordHit(9, 9);
    try std.testing.expectEqual(@as(u64, 1), cov.orphan_hits);
    try std.testing.expectEqual(@as(u64, 2), entry.value_ptr.execution_count);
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
