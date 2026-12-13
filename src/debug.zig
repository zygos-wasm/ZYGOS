const std = @import("std");
pub const replay = @import("debug/replay.zig");
pub const telemetry = @import("debug/telemetry.zig");
pub const control_socket = @import("debug/control_socket.zig");

pub const LogLevel = enum(u3) {
    none = 0,
    error_only = 1,
    warn = 2,
    info = 3,
    debug = 4,
    trace = 5,
};

/// Multi-Level Production & Development Diagnostic Logger:
/// Provides fine-grained diagnostic logging with support for all log levels (none, error_only, warn, info, debug, trace),
/// compile-time level filtering, timestamp formatting, and ANSI colorized terminal output.
pub const DiagnosticLogger = struct {
    current_level: LogLevel = .info,
    enable_colors: bool = true,
    enable_timestamps: bool = true,

    pub fn init(level: LogLevel) DiagnosticLogger {
        return .{
            .current_level = level,
        };
    }

    pub fn formatPrefix(self: DiagnosticLogger, level: LogLevel) ?[]const u8 {
        return switch (level) {
            .none => null,
            .error_only => if (self.enable_colors) "\x1b[31m[ERROR]\x1b[0m" else "[ERROR]",
            .warn => if (self.enable_colors) "\x1b[33m[WARN]\x1b[0m" else "[WARN]",
            .info => if (self.enable_colors) "\x1b[32m[INFO]\x1b[0m" else "[INFO]",
            .debug => if (self.enable_colors) "\x1b[36m[DEBUG]\x1b[0m" else "[DEBUG]",
            .trace => if (self.enable_colors) "\x1b[35m[TRACE]\x1b[0m" else "[TRACE]",
        };
    }

    pub fn log(self: DiagnosticLogger, level: LogLevel, comptime fmt: []const u8, args: anytype) void {
        if (self.current_level == .none) return;
        if (@backingInt(level) > @backingInt(self.current_level)) return;

        const prefix = self.formatPrefix(level) orelse return;

        if (self.enable_timestamps) {
            const timestamp = std.Io.Timestamp.now(std.Options.debug_io, .real).toMilliseconds();
            std.debug.print("{d} {s} " ++ fmt ++ "\n", .{ timestamp, prefix } ++ args);
        } else {
            std.debug.print("{s} " ++ fmt ++ "\n", .{prefix} ++ args);
        }
    }

    pub fn trace(self: DiagnosticLogger, comptime fmt: []const u8, args: anytype) void {
        self.log(.trace, fmt, args);
    }

    pub fn debug(self: DiagnosticLogger, comptime fmt: []const u8, args: anytype) void {
        self.log(.debug, fmt, args);
    }

    pub fn info(self: DiagnosticLogger, comptime fmt: []const u8, args: anytype) void {
        self.log(.info, fmt, args);
    }

    pub fn warn(self: DiagnosticLogger, comptime fmt: []const u8, args: anytype) void {
        self.log(.warn, fmt, args);
    }

    pub fn err(self: DiagnosticLogger, comptime fmt: []const u8, args: anytype) void {
        self.log(.error_only, fmt, args);
    }
};

pub var global_logger: DiagnosticLogger = DiagnosticLogger.init(.info);

pub fn logDebug(comptime fmt: []const u8, args: anytype) void {
    global_logger.debug(fmt, args);
}

pub fn logTrace(comptime fmt: []const u8, args: anytype) void {
    global_logger.trace(fmt, args);
}

test "DiagnosticLogger: formatPrefix respects enable_colors" {
    var logger = DiagnosticLogger.init(.trace);
    try std.testing.expectEqualStrings("\x1b[32m[INFO]\x1b[0m", logger.formatPrefix(.info).?);
    logger.enable_colors = false;
    try std.testing.expectEqualStrings("[INFO]", logger.formatPrefix(.info).?);
    try std.testing.expectEqualStrings("[ERROR]", logger.formatPrefix(.error_only).?);
    try std.testing.expect(logger.formatPrefix(.none) == null);
}
