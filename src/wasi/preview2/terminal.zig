//! preview2/terminal.zig - WASI CLI Terminal Emulation with ANSI sequence sanitization
const std = @import("std");
const vm = @import("../../vm.zig");
const types = @import("../../types.zig");
const preview2_types = @import("types.zig");
const DestructorFn = preview2_types.DestructorFn;
const ResourceTable = preview2_types.ResourceTable;
const AsyncChannel = preview2_types.AsyncChannel;
const Value = types.Value;
const WasmError = @import("../../errors.zig").WasmError;
const preview2 = @import("../preview2.zig");
const Preview2Context = preview2.Preview2Context;

pub const WasiCliTerminalInput = struct {
    allocator: std.mem.Allocator,
};
pub const WasiCliTerminalOutput = struct {
    allocator: std.mem.Allocator,
    is_stderr: bool,
};

pub fn terminalInputDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const term = @as(*WasiCliTerminalInput, @ptrCast(@alignCast(ptr)));
    allocator.destroy(term);
}

pub fn terminalOutputDestructor(allocator: std.mem.Allocator, ptr: *anyopaque) void {
    const term = @as(*WasiCliTerminalOutput, @ptrCast(@alignCast(ptr)));
    allocator.destroy(term);
}

pub fn wasiCliGetTerminalStdinHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    _ = store;
    _ = args;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const term = self.allocator.create(WasiCliTerminalInput) catch return error.OutOfMemory;
    term.* = .{ .allocator = self.allocator };
    const handle = self.resources.pushTyped(WasiCliTerminalInput, term, terminalInputDestructor) catch {
        self.allocator.destroy(term);
        return error.OutOfMemory;
    };
    results[0] = .{ .i32 = handle };
}

pub fn wasiCliGetTerminalStdoutHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    _ = store;
    _ = args;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const term = self.allocator.create(WasiCliTerminalOutput) catch return error.OutOfMemory;
    term.* = .{ .allocator = self.allocator, .is_stderr = false };
    const handle = self.resources.pushTyped(WasiCliTerminalOutput, term, terminalOutputDestructor) catch {
        self.allocator.destroy(term);
        return error.OutOfMemory;
    };
    results[0] = .{ .i32 = handle };
}

pub fn wasiCliGetTerminalStderrHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    _ = allocator;
    _ = store;
    _ = args;
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const term = self.allocator.create(WasiCliTerminalOutput) catch return error.OutOfMemory;
    term.* = .{ .allocator = self.allocator, .is_stderr = true };
    const handle = self.resources.pushTyped(WasiCliTerminalOutput, term, terminalOutputDestructor) catch {
        self.allocator.destroy(term);
        return error.OutOfMemory;
    };
    results[0] = .{ .i32 = handle };
}

pub fn wasiCliTerminalInputReadHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const handle = args[0].i32;
    const buf_ptr = args[1].i32;
    const buf_len = args[2].i32;

    _ = self.resources.getTyped(handle, WasiCliTerminalInput) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };

    if (store.mems.items.len == 0 or buf_ptr < 0 or buf_len < 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }

    const len = @as(usize, @intCast(buf_len));
    const uaddr = @as(usize, @intCast(buf_ptr));

    {
        const mem = &store.mems.items[0];
        mem.shared_state.rwlock.lockShared();
        defer mem.shared_state.rwlock.unlockShared();
        if (uaddr > mem.data.len or len > mem.data.len - uaddr) {
            results[0] = .{ .i32 = -1 };
            return;
        }
    }

    const tmp_raw = allocator.alloc(u8, len) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    defer allocator.free(tmp_raw);

    var r_obj = std.Io.File.Reader.init(std.Io.File.stdin(), std.Options.debug_io, &.{});
    const read_bytes = r_obj.interface.readSliceShort(tmp_raw) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };

    const sanitized = sanitizeAnsiEscapeSequences(allocator, tmp_raw[0..read_bytes]) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    defer allocator.free(sanitized);

    const final_len = @min(sanitized.len, len);
    {
        const mem = &store.mems.items[0];
        mem.shared_state.rwlock.lockShared();
        defer mem.shared_state.rwlock.unlockShared();
        if (uaddr > mem.data.len or final_len > mem.data.len - uaddr) {
            results[0] = .{ .i32 = -1 };
            return;
        }
        @memcpy(mem.data[uaddr..][0..final_len], sanitized[0..final_len]);
    }

    const res_len = std.math.cast(i32, final_len) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = res_len };
}

pub fn wasiCliTerminalOutputWriteHostFn(userdata: ?*anyopaque, allocator: std.mem.Allocator, store: *vm.Store, args: []const types.Value, results: []types.Value) @import("../../errors.zig").WasmError!void {
    const self = @as(*Preview2Context, @ptrCast(@alignCast(userdata orelse return error.RuntimePanic)));
    const handle = args[0].i32;
    const buf_ptr = args[1].i32;
    const buf_len = args[2].i32;
    const term_out = self.resources.getTyped(handle, WasiCliTerminalOutput) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    if (store.mems.items.len == 0 or buf_ptr < 0 or buf_len < 0) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    const mem = &store.mems.items[0];
    mem.shared_state.rwlock.lockShared();
    defer mem.shared_state.rwlock.unlockShared();
    const uaddr = @as(usize, @intCast(buf_ptr));
    const len = @as(usize, @intCast(buf_len));
    if (uaddr > mem.data.len or len > mem.data.len - uaddr) {
        results[0] = .{ .i32 = -1 };
        return;
    }
    const guest_buf = mem.data[uaddr..][0..len];
    const sanitized = sanitizeAnsiEscapeSequences(allocator, guest_buf) catch {
        results[0] = .{ .i32 = -1 };
        return;
    };
    defer allocator.free(sanitized);

    if (sanitized.len > 0) {
        const out_file = if (term_out.is_stderr) std.Io.File.stderr() else std.Io.File.stdout();
        out_file.writeStreamingAll(std.Options.debug_io, sanitized) catch {
            results[0] = .{ .i32 = -1 };
            return;
        };
    }

    const res_len = std.math.cast(i32, sanitized.len) orelse {
        results[0] = .{ .i32 = -1 };
        return;
    };
    results[0] = .{ .i32 = res_len };
}

pub fn sanitizeAnsiEscapeSequences(allocator: std.mem.Allocator, input: []const u8) ![]const u8 {
    if (!std.unicode.utf8ValidateSlice(input)) {
        return error.InvalidUtf8;
    }
    var output = std.ArrayListUnmanaged(u8).empty;
    errdefer output.deinit(allocator);

    var i: usize = 0;
    while (i < input.len) {
        const char = input[i];
        if (char == 0x1b) { // ESC
            if (i + 1 >= input.len) {
                // Isolated ESC at end, discard
                break;
            }
            const next = input[i + 1];
            if (next == '[') { // CSI
                i += 2;
                const start_seq = i;
                var found_final = false;
                while (i < input.len) : (i += 1) {
                    const c = input[i];
                    if (c >= 0x40 and c <= 0x7e) {
                        found_final = true;
                        i += 1; // consume terminator
                        break;
                    }
                }
                if (found_final) {
                    const seq = input[start_seq..i]; // e.g. "31m" or "1;1H"
                    const final_char = seq[seq.len - 1];
                    // Verify terminator safety
                    const is_safe = switch (final_char) {
                        'm', // SGR (colors)
                        'A',
                        'B',
                        'C',
                        'D', // Basic cursor movement
                        'H',
                        'f', // Cursor position
                        'J',
                        'K', // Clear screen/line
                        => true,
                        else => false,
                    };
                    if (is_safe) {
                        // Copy ESC [ and original sequence
                        try output.append(allocator, 0x1b);
                        try output.append(allocator, '[');
                        try output.appendSlice(allocator, seq);
                    }
                }
            } else if (next == ']') { // OSC (Operating System Command)
                i += 2;
                // Consume until ST (BEL 0x07 or ESC \ 0x1b 0x5c)
                while (i < input.len) {
                    if (input[i] == 0x07) {
                        i += 1;
                        break;
                    } else if (input[i] == 0x1b and i + 1 < input.len and input[i + 1] == '\\') {
                        i += 2;
                        break;
                    }
                    i += 1;
                }
                // Discard OSC sequences for security
            } else {
                // Other 2-byte sequences (e.g. ESC =)
                i += 2;
                // Discard for security
            }
        } else {
            // Allow normal characters and safe basic control characters (\n, \r, \t, etc)
            const is_safe_char = switch (char) {
                0x00...0x08, 0x0b...0x0c, 0x0e...0x1f => false, // discard unsafe control characters
                0x7f => false, // DEL
                else => true,
            };
            if (is_safe_char or char == '\n' or char == '\r' or char == '\t') {
                try output.append(allocator, char);
            }
            i += 1;
        }
    }
    return try output.toOwnedSlice(allocator);
}
