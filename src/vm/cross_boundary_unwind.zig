const std = @import("std");
const vm = @import("../vm.zig");

const Interpreter = vm.Interpreter;

// ─── Exception Stack Stitching ───────────────────────────────────

/// Guest execution stack frame captured at the moment of a throw.
pub const GuestStackFrame = struct {
    func_index: u32,
    pc: usize,
    /// Function name if available via DWARF/custom name section.
    func_name: ?[]const u8 = null,
};

/// Complete guest stack trace associated with a WASM exception.
pub const GuestExceptionStackTrace = struct {
    frames: []GuestStackFrame,
    throw_tag_index: u32,
    message: ?[]const u8 = null,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *GuestExceptionStackTrace) void {
        self.allocator.free(self.frames);
    }

    /// Formats the stack trace for logging/diagnostics.
    pub fn format(self: *const GuestExceptionStackTrace, writer: anytype) !void {
        try writer.print("WASM Exception (tag={d})", .{self.throw_tag_index});
        if (self.message) |msg| {
            try writer.print(": {s}", .{msg});
        }
        try writer.print("\nStack trace ({d} frames):\n", .{self.frames.len});
        for (self.frames, 0..) |frame, i| {
            if (frame.func_name) |name| {
                try writer.print("  #{d}: func[{d}] ({s}) @ pc=0x{x:0>8}\n", .{ i, frame.func_index, name, frame.pc });
            } else {
                try writer.print("  #{d}: func[{d}] @ pc=0x{x:0>8}\n", .{ i, frame.func_index, frame.pc });
            }
        }
    }
};

/// Captures current interpreter stack trace at throw instruction.
/// Returns an allocated GuestExceptionStackTrace that must be freed by caller.
pub fn captureStackTrace(
    allocator: std.mem.Allocator,
    interpreter: *const Interpreter,
    tag_index: u32,
) !GuestExceptionStackTrace {
    var frame_list: std.ArrayList(GuestStackFrame) = .empty;
    errdefer frame_list.deinit(allocator);

    var cur_opt: ?*const Interpreter = interpreter;
    while (cur_opt) |cur_interp| {
        const call_frames = cur_interp.frame_stack.frames.items;
        const frame_count = call_frames.len;

        var i: usize = 0;
        while (i < frame_count) : (i += 1) {
            const frame = call_frames[frame_count - 1 - i];
            const FrameType = @TypeOf(frame);
            const f_addr: u32 = if (comptime @hasField(FrameType, "func_addr"))
                if (i == 0) cur_interp.func_addr else frame.func_addr
            else
                cur_interp.func_addr;
            const func_idx = resolveFuncIndex(frame.module_instance, f_addr);
            const pc = if (i == 0) cur_interp.current_pc else frame.pc;
            try frame_list.append(allocator, .{
                .func_index = func_idx,
                .pc = pc,
                .func_name = resolveFuncName(cur_interp, frame.module_instance, f_addr),
            });
        }

        if (comptime @hasField(Interpreter, "parent_interpreter")) {
            cur_opt = cur_interp.parent_interpreter;
        } else {
            cur_opt = null;
        }
    }

    const frames = try frame_list.toOwnedSlice(allocator);
    return GuestExceptionStackTrace{
        .frames = frames,
        .throw_tag_index = tag_index,
        .message = null,
        .allocator = allocator,
    };
}

fn resolveFuncIndex(module_inst: anytype, func_addr: u32) u32 {
    if (comptime @hasField(@TypeOf(module_inst.*), "func_addrs")) {
        for (module_inst.func_addrs, 0..) |addr, idx| {
            if (addr == func_addr) return @intCast(idx);
        }
    }
    return func_addr;
}

/// Tries to resolve a function name via module name section.
fn resolveFuncName(interpreter: *const Interpreter, module_inst: anytype, func_addr: u32) ?[]const u8 {
    _ = interpreter;
    const func_idx = resolveFuncIndex(module_inst, func_addr);
    const mod = module_inst.module;
    if (mod.func_names) |names| {
        return names.get(func_idx) orelse names.get(func_addr);
    }
    return null;
}

test "guest stack trace capture format" {
    // Smoke test of formatting without a real interpreter
    const alloc = std.testing.allocator;
    const frames = try alloc.alloc(GuestStackFrame, 3);
    defer alloc.free(frames);
    frames[0] = .{ .func_index = 2, .pc = 0x100, .func_name = "main" };
    frames[1] = .{ .func_index = 5, .pc = 0x200, .func_name = "compute" };
    frames[2] = .{ .func_index = 9, .pc = 0x300, .func_name = null };

    var trace = GuestExceptionStackTrace{
        .frames = frames,
        .throw_tag_index = 0,
        .message = "out of bounds",
        .allocator = alloc,
    };

    var buf: [1024]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    try trace.format(&fbs);
    const out = fbs.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "func[2]") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "main") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "out of bounds") != null);
}
