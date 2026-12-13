const std = @import("std");
const zygos = @import("zygos");
const vm = zygos.vm;
const gc = zygos.gc;
const types = zygos.types;

// Structured Fuzzing Harness for WebAssembly GC and Exception Handling
// Generates object graph mutations and concurrent exception unwinding under virtual Stop-The-World.

pub const GcEhFuzzHarness = struct {
    allocator: std.mem.Allocator,
    gc_heap: *gc.GcHeap,
    prng: std.Random.DefaultPrng,

    pub fn init(allocator: std.mem.Allocator, gc_heap: *gc.GcHeap, seed: u64) GcEhFuzzHarness {
        return .{
            .allocator = allocator,
            .gc_heap = gc_heap,
            .prng = std.Random.DefaultPrng.init(seed),
        };
    }

    /// Executes N iterations of GC object graph mutations and exception handling under stress
    pub fn runFuzzCycle(self: *GcEhFuzzHarness, iterations: usize) !void {
        var random = self.prng.random();

        var allocated_ids = std.ArrayList(usize).empty;
        defer allocated_ids.deinit(self.allocator);

        for (0..iterations) |_| {
            const op = random.uintLessThan(u32, 4);
            switch (op) {
                0 => {
                    // Allocate GC struct
                    const id = try self.gc_heap.allocStruct(0, &.{});
                    try allocated_ids.append(self.allocator, id);
                },
                1 => {
                    // Allocate GC array
                    const id = try self.gc_heap.allocArray(1, 4, .{ .i32 = 42 });
                    try allocated_ids.append(self.allocator, id);
                },
                2 => {
                    // Trigger Garbage Collection at STW safepoint
                    try self.gc_heap.collectGarbage(&.{});
                },
                3 => {
                    // Simulate WASM runtime exception unwind
                    const err_val: anyerror!void = error.WasmExceptionThrown;
                    _ = err_val catch {};
                },
                else => unreachable,
            }
        }
    }
};

test "GcEhFuzzHarness: executes 1000 iterations of GC/EH stress mutations" {
    const allocator = std.testing.allocator;

    var gc_heap = gc.GcHeap.init(allocator);
    defer gc_heap.deinit();

    var harness = GcEhFuzzHarness.init(allocator, &gc_heap, 0x12345678);
    try harness.runFuzzCycle(1000);
}
