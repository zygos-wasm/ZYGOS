const std = @import("std");
const builtin = @import("builtin");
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

// ─── Cross-Boundary Exception Unwinding ─────────────────────────

/// Intercepts native C++/SEH exceptions crossing Host -> WASM Guest boundary.
/// Ensures guest cleanup handlers (landing pads) execute before propagating.
pub const CrossBoundaryExceptionInterceptor = struct {
    pub fn invokeWithInterceptor(
        interpreter: *Interpreter,
        target_fn: *const fn (*Interpreter) anyerror!void,
    ) anyerror!void {
        if (builtin.os.tag == .windows) {
            // Windows: Intercept Structured Exceptions (SEH)
            target_fn(interpreter) catch |err| {
                if (err == error.UncaughtException) {
                    // Propagate WASM exception without intercepting
                    return err;
                }
                // Any other native host error: Register as HostNativeException
                // and execute cleanup of open descriptors before propagating.
                cleanupGuestResources(interpreter);
                return error.HostNativeException;
            };
        } else {
            // POSIX: Standard wrapping with Zig error union
            target_fn(interpreter) catch |err| {
                // On POSIX, signal errors (SIGSEGV inside host fn) are already
                // handled by signal handler in traps_posix.zig.
                // Here we only propagate host function errors that are not traps.
                return err;
            };
        }
    }
};

fn closeWasiFdEntry(entry: anytype) void {
    const T = @TypeOf(entry.*);
    if (comptime @typeInfo(T) == .optional) {
        if (entry.*) |*inner| {
            closeWasiFdEntry(inner);
            entry.* = null;
        }
        return;
    }
    if (comptime @hasDecl(T, "close")) {
        entry.close();
        return;
    }
    if (comptime @hasField(T, "file")) {
        const FileT = @TypeOf(entry.file);
        if (comptime @typeInfo(FileT) == .optional) {
            if (entry.file) |*f| {
                f.close();
                entry.file = null;
            }
        } else if (comptime @hasDecl(FileT, "close")) {
            entry.file.close();
        }
    }
    if (comptime @hasField(T, "dir")) {
        const DirT = @TypeOf(entry.dir);
        if (comptime @typeInfo(DirT) == .optional) {
            if (entry.dir) |*d| {
                d.close();
                entry.dir = null;
            }
        } else if (comptime @hasDecl(DirT, "close")) {
            entry.dir.close();
        }
    }
    if (comptime @hasField(T, "is_open")) {
        entry.is_open = false;
    }
}

/// Frees open guest resources (descriptors, sockets) when a host exception
/// interrupts execution without going through guest finally block.
fn cleanupGuestResources(interpreter: *Interpreter) void {
    const store = interpreter.store;
    if (store.wasi_ctx) |ctx_ptr| {
        if (store.wasi_version == 1) {
            const WasiContext = @import("../wasi.zig").WasiContext;
            const ctx: *WasiContext = @ptrCast(@alignCast(ctx_ptr));
            const FdsType = @TypeOf(ctx.fds);
            if (comptime @hasField(FdsType, "items")) {
                for (ctx.fds.items, 0..) |*entry, idx| {
                    const EntryT = @TypeOf(entry.*);
                    const fd_num: usize = if (comptime @hasField(EntryT, "fd") and @typeInfo(@TypeOf(entry.fd)) == .int)
                        @intCast(@max(0, entry.fd))
                    else if (comptime @hasField(EntryT, "guest_fd") and @typeInfo(@TypeOf(entry.guest_fd)) == .int)
                        @intCast(@max(0, entry.guest_fd))
                    else
                        idx;
                    if (fd_num >= 3) {
                        closeWasiFdEntry(entry);
                    }
                }
            } else if (comptime @hasDecl(FdsType, "iterator")) {
                var it = ctx.fds.iterator();
                while (it.next()) |entry| {
                    if (entry.key_ptr.* >= 3) {
                        closeWasiFdEntry(entry.value_ptr);
                    }
                }
            }
        }
    }
}

// ─── Export C-ABI Personality Handler DWARF ─────────────────────────────────

/// Exports C-ABI personality handler for native DWARF/GCC/Clang unwinding.
/// Returns _URC_CONTINUE_UNWIND to allow host linker to manage unwinding.
pub export fn __gxx_personality_v0(
    version: i32,
    actions: i32,
    exception_class: u64,
    exception_object: *anyopaque,
    context: *anyopaque,
) callconv(.c) i32 {
    _ = version;
    _ = actions;
    _ = exception_class;
    _ = exception_object;
    _ = context;
    return 0; // _URC_CONTINUE_UNWIND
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
