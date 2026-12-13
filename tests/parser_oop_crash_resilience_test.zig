const std = @import("std");
const zygos = @import("zygos");
const parser_sandbox = zygos.parser_sandbox;

test "Parser OOP Sandbox: Valid WebAssembly Bytecode Validation" {
    const allocator = std.testing.allocator;

    const valid_wasm = &[_]u8{
        0x00, 0x61, 0x73, 0x6D, // magic: \0asm
        0x01, 0x00, 0x00, 0x00, // version: 1
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, // type section
    };

    try parser_sandbox.runSandboxedOOP(allocator, valid_wasm);
}

test "Parser OOP Sandbox: Malformed Header and Truncated Section Rejection" {
    const allocator = std.testing.allocator;

    // Bad magic
    const bad_magic = &[_]u8{ 0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x00, 0x00, 0x00 };
    try std.testing.expectError(error.InvalidMagic, parser_sandbox.runSandboxedOOP(allocator, bad_magic));

    // Bad version
    const bad_version = &[_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x02, 0x00, 0x00, 0x00 };
    try std.testing.expectError(error.InvalidVersion, parser_sandbox.runSandboxedOOP(allocator, bad_version));

    // Truncated payload
    const truncated = &[_]u8{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00, 0x01, 0x80 };
    try std.testing.expectError(error.UnexpectedEOF, parser_sandbox.runSandboxedOOP(allocator, truncated));
}

test "Parser OOP Sandbox: Segmentation Fault & Crash Isolation Without Host Failure" {
    const allocator = std.testing.allocator;

    var oop = try parser_sandbox.OopSandboxManager.init(allocator, 16 * 1024 * 1024, 2000);
    defer oop.deinit();

    // Worker function that intentionally causes an access violation / segmentation fault
    const crashing_worker = struct {
        fn crash() !void {
            const null_ptr: *allowzero volatile u32 = @ptrFromInt(0);
            _ = null_ptr.*;
        }
    }.crash;

    // The OOP sandbox must catch the segmentation fault, recover gracefully,
    // and return error.SandboxSegmentationFault WITHOUT terminating or crashing the host process.
    const result = oop.executeWorker(crashing_worker, .{});
    try std.testing.expectError(error.SandboxSegmentationFault, result);

    // Host process must remain healthy and able to perform subsequent operations
    const buffer = try allocator.alloc(u8, 128);
    defer allocator.free(buffer);
    @memset(buffer, 0x55);
    try std.testing.expectEqual(@as(u8, 0x55), buffer[0]);
}

test "Parser Sandbox: Infinite Loop Timeout Recovery" {
    const allocator = std.testing.allocator;

    const infinite_loop_fn = struct {
        fn run(alloc: std.mem.Allocator) !void {
            _ = alloc;
            while (true) {
                std.atomic.spinLoopHint();
            }
        }
    }.run;

    const res = parser_sandbox.runSandboxed(allocator, 1024 * 1024, void, infinite_loop_fn, .{});
    try std.testing.expectError(error.SandboxTimeout, res);
}
