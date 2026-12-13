//! oci/path_guard.zig - Path Traversal, Symlink Escape, and File Permission Guards
const std = @import("std");
const builtin = @import("builtin");

pub fn validateContainerId(id: []const u8) !void {
    if (id.len == 0 or id.len > 128) return error.InvalidContainerId;
    if (std.mem.eql(u8, id, ".") or std.mem.eql(u8, id, "..")) return error.InvalidContainerId;
    for (id) |ch| {
        if (ch == '/' or ch == '\\' or ch == 0) return error.InvalidContainerId;
    }
}

pub fn hasTraversalComponent(path: []const u8) bool {
    if (path.len == 0) return true;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return true;
    var it = std.mem.tokenizeAny(u8, path, "/\\");
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, "..")) return true;
    }
    return false;
}

pub fn validateRelativeSubpath(rel: []const u8) !void {
    if (rel.len == 0) return error.SecurityViolationPathTraversal;
    if (std.mem.indexOfScalar(u8, rel, 0) != null) return error.SecurityViolationPathTraversal;
    if (rel[0] == '/' or rel[0] == '\\') return error.SecurityViolationPathTraversal;
    if (rel.len >= 2 and rel[1] == ':') return error.SecurityViolationPathTraversal;
    if (std.fs.path.isAbsolute(rel)) return error.SecurityViolationPathTraversal;
    var it = std.mem.tokenizeAny(u8, rel, "/\\");
    while (it.next()) |comp| {
        if (std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) {
            return error.SecurityViolationPathTraversal;
        }
    }
}

pub fn validateMountDestination(dest: []const u8) !void {
    if (hasTraversalComponent(dest)) return error.SecurityViolationPathTraversal;
}

fn isPathPrefix(base: []const u8, target: []const u8) bool {
    if (target.len < base.len) return false;
    const prefix_matches = if (comptime builtin.os.tag == .windows)
        std.ascii.eqlIgnoreCase(target[0..base.len], base)
    else
        std.mem.eql(u8, target[0..base.len], base);
    if (!prefix_matches) return false;
    if (target.len == base.len) return true;
    const next_ch = target[base.len];
    return next_ch == '/' or next_ch == '\\';
}

/// Canonicalizes `base_path` and `target_path` via realpath and verifies `target_path`
/// remains strictly contained inside `base_path` (blocking symlink escapes).
pub fn validatePathWithinBase(allocator: std.mem.Allocator, base_path: []const u8, target_path: []const u8) !void {
    if (hasTraversalComponent(target_path)) return error.SecurityViolationPathTraversal;
    const cwd = std.Io.Dir.cwd();
    const real_base = cwd.realPathFileAlloc(std.Options.debug_io, base_path, allocator) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        else => return error.SecurityViolationPathTraversal,
    };
    defer allocator.free(real_base);

    const real_target = cwd.realPathFileAlloc(std.Options.debug_io, target_path, allocator) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        else => return error.SecurityViolationPathTraversal,
    };
    defer allocator.free(real_target);

    if (!isPathPrefix(real_base, real_target)) {
        return error.SecurityViolationPathTraversal;
    }
}

pub fn validateMountSource(allocator: std.mem.Allocator, bundle_path: []const u8, source: []const u8) !void {
    if (hasTraversalComponent(source)) return error.SecurityViolationPathTraversal;
    if (!std.fs.path.isAbsolute(source)) {
        // Check if relative mount source inside bundle resolves outside bundle via symlink
        var joined_buf: [1024]u8 = undefined;
        const joined = std.fmt.bufPrint(&joined_buf, "{s}/{s}", .{ bundle_path, source }) catch {
            return error.SecurityViolationPathTraversal;
        };
        const cwd = std.Io.Dir.cwd();
        if (cwd.realPathFileAlloc(std.Options.debug_io, bundle_path, allocator)) |real_bundle| {
            defer allocator.free(real_bundle);
            if (cwd.realPathFileAlloc(std.Options.debug_io, joined, allocator)) |real_joined| {
                defer allocator.free(real_joined);
                if (!isPathPrefix(real_bundle, real_joined)) {
                    return error.SecurityViolationPathTraversal;
                }
            } else |_| {}
        } else |_| {}
    }
}

fn applyFchmod(fd: std.posix.fd_t, comptime mode: u32) void {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .freestanding or builtin.cpu.arch.isWasm()) return;
    if (comptime builtin.link_libc) {
        _ = std.c.fchmod(fd, mode);
    } else if (comptime builtin.os.tag == .linux) {
        _ = std.os.linux.syscall2(.fchmod, @as(usize, @bitCast(@as(isize, fd))), mode);
    }
}

pub fn writeRestrictedFile(path: []const u8, data: []const u8) !void {
    const file = try std.Io.Dir.cwd().createFile(std.Options.debug_io, path, .{});
    defer file.close(std.Options.debug_io);
    if (comptime builtin.os.tag != .windows) {
        applyFchmod(file.handle, 0o600);
    }
    try file.writeStreamingAll(std.Options.debug_io, data);
}

pub fn restrictDirPermissions(path: []const u8) void {
    if (comptime builtin.os.tag != .windows) {
        var dir = std.Io.Dir.cwd().openDir(std.Options.debug_io, path, .{}) catch return;
        defer dir.close(std.Options.debug_io);
        applyFchmod(dir.handle, 0o700);
    }
}
