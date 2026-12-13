const std = @import("std");
const builtin = @import("builtin");
const vm = @import("../../vm.zig");
const p1_types = @import("types.zig");
const Store = vm.Store;
const WasiError = p1_types.WasiError;

pub fn getMemory(store: *Store) ?[]u8 {
    const active = store.active_instance orelse return null;
    if (active.mem_addrs.len == 0) return null;
    const mem_addr = active.mem_addrs[0];
    return store.mems.items[mem_addr].data;
}

const OVERLAPPED = extern struct {
    Internal: usize = 0,
    InternalHigh: usize = 0,
    Offset: u32 = 0,
    OffsetHigh: u32 = 0,
    hEvent: ?*anyopaque = null,
};

extern "kernel32" fn ReadFile(
    hFile: std.os.windows.HANDLE,
    lpBuffer: [*]u8,
    nNumberOfBytesToRead: std.os.windows.DWORD,
    lpNumberOfBytesRead: ?*std.os.windows.DWORD,
    lpOverlapped: ?*OVERLAPPED,
) callconv(.winapi) std.os.windows.BOOL;

extern "kernel32" fn WriteFile(
    hFile: std.os.windows.HANDLE,
    lpBuffer: [*]const u8,
    nNumberOfBytesToWrite: std.os.windows.DWORD,
    lpNumberOfBytesWritten: ?*std.os.windows.DWORD,
    lpOverlapped: ?*OVERLAPPED,
) callconv(.winapi) std.os.windows.BOOL;

extern "kernel32" fn GetLastError() callconv(.winapi) std.os.windows.DWORD;

extern "kernel32" fn GetOverlappedResult(
    hFile: std.os.windows.HANDLE,
    lpOverlapped: *OVERLAPPED,
    lpNumberOfBytesTransferred: *std.os.windows.DWORD,
    bWait: std.os.windows.BOOL,
) callconv(.winapi) std.os.windows.BOOL;

const windows = if (builtin.os.tag == .windows) std.os.windows else struct {};
extern "kernel32" fn SetFilePointerEx(
    hFile: if (builtin.os.tag == .windows) windows.HANDLE else *anyopaque,
    liDistanceToMove: i64,
    lpNewFilePointer: ?*i64,
    dwMoveMethod: u32,
) callconv(if (builtin.os.tag == .windows) .winapi else .c) i32;

extern "c" fn lseek(fd: i32, offset: i64, whence: i32) i64;
extern "c" fn pread(fd: i32, buf: [*]u8, count: usize, offset: i64) isize;
extern "c" fn pwrite(fd: i32, buf: [*]const u8, count: usize, offset: i64) isize;

pub fn wasmSeek(file: std.Io.File, offset: i64, whence: u32) !i64 {
    if (comptime builtin.os.tag == .windows) {
        var new_pos: i64 = 0;
        const res = SetFilePointerEx(file.handle, offset, &new_pos, whence);
        if (res == 0) {
            return error.SystemResources;
        }
        return new_pos;
    } else {
        const fd = @as(i32, @intCast(file.handle));
        const res = lseek(fd, offset, @intCast(whence));
        if (res < 0) {
            return error.SystemResources;
        }
        return res;
    }
}

pub fn syncRead(file: std.Io.File, offset: u64, buf: []u8) !usize {
    if (buf.len == 0) return 0;
    if (comptime builtin.os.tag == .windows) {
        var overlapped = OVERLAPPED{};
        overlapped.Offset = @intCast(offset & 0xFFFFFFFF);
        overlapped.OffsetHigh = @intCast((offset >> 32) & 0xFFFFFFFF);

        const chunk_len: std.os.windows.DWORD = @intCast(@min(buf.len, std.math.maxInt(u32)));
        var bytes_read: std.os.windows.DWORD = 0;
        const res = ReadFile(
            file.handle,
            buf.ptr,
            chunk_len,
            &bytes_read,
            &overlapped,
        );

        if (res == .FALSE) {
            const err = GetLastError();
            if (err == 997) {
                var transferred: std.os.windows.DWORD = 0;
                const wait_res = GetOverlappedResult(file.handle, &overlapped, &transferred, .TRUE);
                if (wait_res == .FALSE) {
                    const wait_err = GetLastError();
                    if (wait_err == 38) return 0;
                    return error.InputOutput;
                }
                bytes_read = transferred;
            } else if (err == 38) {
                return 0;
            } else {
                return error.InputOutput;
            }
        }

        return bytes_read;
    } else {
        const off = std.math.cast(i64, offset) orelse return error.FileTooBig;
        const fd = @as(i32, @intCast(file.handle));
        while (true) {
            const rc = pread(fd, buf.ptr, buf.len, off);
            if (rc < 0) {
                const err: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
                if (err == .INTR) continue;
                return error.InputOutput;
            }
            return @intCast(rc);
        }
    }
}

pub fn syncWrite(file: std.Io.File, offset: u64, buf: []const u8) !void {
    if (buf.len == 0) return;
    if (comptime builtin.os.tag == .windows) {
        var total_written: usize = 0;
        while (total_written < buf.len) {
            const cur_offset = std.math.add(u64, offset, total_written) catch return error.FileTooBig;
            const chunk_len: std.os.windows.DWORD = @intCast(@min(buf.len - total_written, std.math.maxInt(u32)));
            var overlapped = OVERLAPPED{};
            overlapped.Offset = @intCast(cur_offset & 0xFFFFFFFF);
            overlapped.OffsetHigh = @intCast((cur_offset >> 32) & 0xFFFFFFFF);

            var bytes_written: std.os.windows.DWORD = 0;
            const res = WriteFile(
                file.handle,
                buf[total_written..].ptr,
                chunk_len,
                &bytes_written,
                &overlapped,
            );

            if (res == .FALSE) {
                const err = GetLastError();
                if (err == 997) {
                    var transferred: std.os.windows.DWORD = 0;
                    const wait_res = GetOverlappedResult(file.handle, &overlapped, &transferred, .TRUE);
                    if (wait_res == .FALSE) {
                        return error.InputOutput;
                    }
                    bytes_written = transferred;
                } else {
                    return error.InputOutput;
                }
            }
            if (bytes_written == 0) return error.InputOutput;
            total_written += bytes_written;
        }
    } else {
        const base_off = std.math.cast(i64, offset) orelse return error.FileTooBig;
        const fd = @as(i32, @intCast(file.handle));
        var total_written: usize = 0;
        while (total_written < buf.len) {
            const cur_off = std.math.add(i64, base_off, std.math.cast(i64, total_written) orelse return error.FileTooBig) catch return error.FileTooBig;
            const rc = pwrite(fd, buf[total_written..].ptr, buf.len - total_written, cur_off);
            if (rc < 0) {
                const err: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
                if (err == .INTR) continue;
                return error.InputOutput;
            }
            if (rc == 0) return error.InputOutput;
            total_written += @intCast(rc);
        }
    }
}

pub fn decryptHostFile(
    allocator: std.mem.Allocator,
    file: std.Io.File,
    key: [32]u8,
    guest_path: []const u8,
) !std.ArrayList(u8) {
    return @import("../crypto_fs.zig").decryptHostFile(allocator, file, key, guest_path);
}

pub fn encryptHostFile(
    allocator: std.mem.Allocator,
    file: std.Io.File,
    plaintext: []const u8,
    key: [32]u8,
    guest_path: []const u8,
) !void {
    return @import("../crypto_fs.zig").encryptHostFile(allocator, file, plaintext, key, guest_path);
}

pub fn mapFileError(err: anyerror) WasiError {
    return switch (err) {
        error.FileNotFound => .noent,
        error.AccessDenied, error.PermissionDenied => .perm,
        error.PathAlreadyExists => .exist,
        error.IsDir => .isdir,
        error.NotDir => .notdir,
        error.SystemResources => .nomem,
        error.SymLinkLoop => .loop,
        error.FileTooBig => .fbig,
        else => .io,
    };
}

pub fn isPathSafe(path_str: []const u8) bool {
    if (path_str.len == 0) return false;
    if (path_str[0] == '/' or path_str[0] == '\\') return false;
    if (path_str.len >= 2 and path_str[1] == ':') return false;

    if (std.mem.eql(u8, path_str, "..")) return false;
    if (std.mem.startsWith(u8, path_str, "../") or std.mem.startsWith(u8, path_str, "..\\")) return false;
    if (std.mem.endsWith(u8, path_str, "/..") or std.mem.endsWith(u8, path_str, "\\..")) return false;
    if (std.mem.indexOf(u8, path_str, "/../") != null or
        std.mem.indexOf(u8, path_str, "\\..\\") != null or
        std.mem.indexOf(u8, path_str, "/..\\") != null or
        std.mem.indexOf(u8, path_str, "\\../") != null)
    {
        return false;
    }
    return true;
}

pub fn getSafeRelativePath(path_str: []const u8) ?[]const u8 {
    if (path_str.len == 0) return null;
    if (path_str[0] == '/' or path_str[0] == '\\') return null;
    if (!isPathSafe(path_str)) {
        return null;
    }
    return path_str;
}
