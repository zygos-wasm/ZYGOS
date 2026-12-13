const std = @import("std");
const module_pkg = @import("../module.zig");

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

    pub fn init(allocator: std.mem.Allocator) JitCodeCoverageGenerator {
        return .{
            .allocator = allocator,
            .blocks = std.AutoHashMap(u64, BlockCoverage).init(allocator),
        };
    }

    fn makeKey(func_idx: u32, bb_id: u32) u64 {
        return (@as(u64, func_idx) << 32) | @as(u64, bb_id);
    }

    /// Registers basic block compilation in the JIT compiler
    pub fn registerBlock(self: *JitCodeCoverageGenerator, func_idx: u32, bb_id: u32, bytecode_offset: u32) !void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const key = makeKey(func_idx, bb_id);
        try self.blocks.put(key, .{
            .function_index = func_idx,
            .basic_block_id = bb_id,
            .bytecode_offset = bytecode_offset,
            .execution_count = 0,
        });
    }

    /// Increments hit counters for an executed JIT block
    pub fn recordHit(self: *JitCodeCoverageGenerator, func_idx: u32, bb_id: u32) void {
        self.mutex.lock();
        defer self.mutex.unlock();

        const key = makeKey(func_idx, bb_id);
        if (self.blocks.getPtr(key)) |ptr| {
            ptr.execution_count +|= 1;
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
}
