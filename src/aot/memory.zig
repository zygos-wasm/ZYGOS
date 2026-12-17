const std = @import("std");
const builtin = @import("builtin");
const traps = @import("../vm/traps.zig");

pub const ExecutableMemory = struct {
    pub const DarwinInitProtSpec = struct {
        read: bool,
        write: bool,
        exec: bool,
    };

    pub fn darwinInitProtSpec(arch: std.Target.Cpu.Arch) DarwinInitProtSpec {
        // Apple Silicon MAP_JIT regions toggle W^X via pthread_jit_write_protect_np
        // without calling mprotect, so the initial mmap must grant PROT_EXEC.
        return .{
            .read = true,
            .write = true,
            .exec = arch == .aarch64,
        };
    }

    ptr: [*]u8,
    len: usize,
    allocator: std.mem.Allocator,
    interpreter_fallback: bool = false,

    pub fn init(allocator: std.mem.Allocator, code_size: usize) !ExecutableMemory {
        if (code_size == 0) return error.InvalidCodeSize;
        if (comptime builtin.os.tag == .windows) {
            const PAGE_READWRITE = 0x04;
            const MEM_RESERVE = 0x00002000;
            const MEM_COMMIT = 0x00001000;
            const res = windows_VirtualAlloc(null, code_size, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE);
            if (res == null) return error.OutOfMemory;
            return .{
                .ptr = @as([*]u8, @ptrCast(res)),
                .len = code_size,
                .allocator = allocator,
            };
        } else if (comptime builtin.os.tag == .macos) {
            const init_prot = darwinInitProtSpec(builtin.cpu.arch);
            var map_flags: std.posix.MAP = .{ .TYPE = .PRIVATE, .ANONYMOUS = true };
            if (@hasField(std.posix.MAP, "JIT")) {
                map_flags.JIT = true;
            }
            var fallback = false;
            const slice = std.posix.mmap(
                null,
                code_size,
                std.posix.PROT{
                    .READ = init_prot.read,
                    .WRITE = init_prot.write,
                    .EXEC = init_prot.exec,
                },
                map_flags,
                -1,
                0,
            ) catch |err| blk: {
                if (err == error.AccessDenied or err == error.PermissionDenied) {
                    fallback = true;
                    break :blk try std.posix.mmap(
                        null,
                        code_size,
                        std.posix.PROT{ .READ = true, .WRITE = true },
                        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                        -1,
                        0,
                    );
                }
                return err;
            };
            if (comptime builtin.cpu.arch == .aarch64) {
                if (!fallback) {
                    macos_pthread_jit_write_protect_np(0);
                }
            }
            return .{
                .ptr = slice.ptr,
                .len = code_size,
                .allocator = allocator,
                .interpreter_fallback = fallback,
            };
        } else if (comptime builtin.os.tag == .linux) {
            const slice = try std.posix.mmap(
                null,
                code_size,
                std.posix.PROT{ .READ = true, .WRITE = true },
                .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                -1,
                0,
            );
            return .{
                .ptr = slice.ptr,
                .len = code_size,
                .allocator = allocator,
            };
        } else {
            return error.Unsupported;
        }
    }

    pub fn makeWritable(self: *ExecutableMemory) !void {
        if (comptime builtin.os.tag == .windows) {
            const PAGE_READWRITE = 0x04;
            var old_protect: u32 = 0;
            const res = windows_VirtualProtect(
                @as(*anyopaque, @ptrCast(self.ptr)),
                self.len,
                PAGE_READWRITE,
                &old_protect,
            );
            if (res == 0) return error.SystemResources;
        } else if (comptime builtin.os.tag == .macos) {
            if (comptime builtin.cpu.arch == .aarch64) {
                macos_pthread_jit_write_protect_np(0);
            } else {
                const c = struct {
                    pub extern "c" fn mprotect(addr: ?*anyopaque, len: usize, prot: c_int) c_int;
                };
                const prot_val = std.posix.PROT{ .READ = true, .WRITE = true };
                const rc = c.mprotect(@as(?*anyopaque, @ptrCast(self.ptr)), self.len, @bitCast(prot_val));
                if (rc < 0) return error.SystemResources;
            }
        } else if (comptime builtin.os.tag == .linux) {
            const c = struct {
                pub extern "c" fn mprotect(addr: ?*anyopaque, len: usize, prot: c_int) c_int;
            };
            const prot_val = std.posix.PROT{ .READ = true, .WRITE = true };
            const rc = c.mprotect(@as(?*anyopaque, @ptrCast(self.ptr)), self.len, @bitCast(prot_val));
            if (rc < 0) return error.SystemResources;
        } else {
            return error.Unsupported;
        }
    }

    fn protectExecRangeNative(ptr: [*]u8, len: usize) !void {
        if (comptime builtin.os.tag == .windows) {
            const PAGE_EXECUTE_READ = 0x20;
            const ERROR_ACCESS_DENIED: u32 = 5;
            const ERROR_NOT_SUPPORTED: u32 = 50;
            const ERROR_DYNAMIC_CODE_BLOCKED: u32 = 1655;
            var old_protect: u32 = 0;
            const res = windows_VirtualProtect(
                @as(*anyopaque, @ptrCast(ptr)),
                len,
                PAGE_EXECUTE_READ,
                &old_protect,
            );
            if (res == 0) {
                const last_err = windows_GetLastError();
                if (last_err == ERROR_ACCESS_DENIED or last_err == ERROR_DYNAMIC_CODE_BLOCKED or last_err == ERROR_NOT_SUPPORTED) {
                    return error.AccessDenied;
                }
                return error.PermissionDenied;
            }
        } else if (comptime builtin.os.tag == .macos) {
            if (comptime builtin.cpu.arch == .aarch64) {
                macos_pthread_jit_write_protect_np(1);
            } else {
                const c = struct {
                    pub extern "c" fn mprotect(addr: ?*anyopaque, len: usize, prot: c_int) c_int;
                };
                const prot_val = std.posix.PROT{ .READ = true, .EXEC = true };
                const rc = c.mprotect(@as(?*anyopaque, @ptrCast(ptr)), len, @bitCast(prot_val));
                if (rc < 0) {
                    const err: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
                    if (err == .ACCES or err == .PERM) return error.AccessDenied;
                    return error.SystemResources;
                }
            }
        } else if (comptime builtin.os.tag == .linux) {
            const c = struct {
                pub extern "c" fn mprotect(addr: ?*anyopaque, len: usize, prot: c_int) c_int;
            };
            const prot_val = std.posix.PROT{ .READ = true, .EXEC = true };
            const rc = c.mprotect(@as(?*anyopaque, @ptrCast(ptr)), len, @bitCast(prot_val));
            if (rc < 0) {
                const err: std.posix.E = @fromBackingInt(@intCast(std.c._errno().*));
                if (err == .ACCES or err == .PERM) return error.AccessDenied;
                return error.SystemResources;
            }
        } else {
            return error.Unsupported;
        }
    }

    pub fn makeExecutableWith(
        self: *ExecutableMemory,
        protect_exec_fn: *const fn ([*]u8, usize) anyerror!void,
    ) !void {
        if (self.interpreter_fallback) return error.AccessDenied;

        protect_exec_fn(self.ptr, self.len) catch |err| {
            if (err == error.AccessDenied or err == error.PermissionDenied) {
                self.interpreter_fallback = true;
            }
            return err;
        };

        if (comptime builtin.cpu.arch == .aarch64) {
            flushAarch64ICache(@intFromPtr(self.ptr), self.len);
        } else if (comptime builtin.cpu.arch == .riscv64) {
            asm volatile ("fence.i" ::: .{ .memory = true });
        }
        traps.registerJitCodeRegion(@intFromPtr(self.ptr), self.len);
    }

    pub fn makeExecutable(self: *ExecutableMemory) !void {
        return self.makeExecutableWith(protectExecRangeNative);
    }

    fn flushAarch64ICache(start: usize, len: usize) void {
        if (comptime builtin.cpu.arch != .aarch64) return;
        const end = start +% len;
        if (comptime builtin.os.tag == .windows) {
            const k32 = struct {
                extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
                extern "kernel32" fn FlushInstructionCache(hProcess: *anyopaque, lpBaseAddress: ?*const anyopaque, dwSize: usize) callconv(.winapi) i32;
            };
            _ = k32.FlushInstructionCache(k32.GetCurrentProcess(), @ptrFromInt(start), len);
        } else if (comptime builtin.os.tag == .macos) {
            macos_sys_icache_invalidate(@ptrFromInt(start), len);
        } else {
            var addr = start & ~@as(usize, 63);
            while (addr < end) : (addr += 16) {
                asm volatile ("dc cvau, %[a]"
                    :
                    : [a] "r" (addr),
                );
            }
            asm volatile ("dsb ish" ::: .{ .memory = true });
            addr = start & ~@as(usize, 63);
            while (addr < end) : (addr += 16) {
                asm volatile ("ic ivau, %[a]"
                    :
                    : [a] "r" (addr),
                );
            }
            asm volatile ("dsb ish\n\tisb" ::: .{ .memory = true });
        }
    }

    pub fn deinit(self: *ExecutableMemory) void {
        traps.unregisterJitCodeRegion(@intFromPtr(self.ptr));
        if (comptime builtin.os.tag == .windows) {
            const MEM_RELEASE = 0x00008000;
            _ = windows_VirtualFree(@as(*anyopaque, @ptrCast(self.ptr)), 0, MEM_RELEASE);
        } else if (comptime builtin.os.tag == .linux or builtin.os.tag == .macos) {
            std.posix.munmap(@as([*]align(std.heap.page_size_min) u8, @alignCast(self.ptr))[0..self.len]);
        }
        _ = self.allocator;
    }
};

const macos_pthread_jit_write_protect_np = if (builtin.os.tag == .macos and builtin.cpu.arch == .aarch64) struct {
    pub extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
}.pthread_jit_write_protect_np else struct {
    pub fn dummy(_: c_int) void {}
}.dummy;

const macos_sys_icache_invalidate = if (builtin.os.tag == .macos and builtin.cpu.arch == .aarch64) struct {
    pub extern "c" fn sys_icache_invalidate(start: *anyopaque, len: usize) void;
}.sys_icache_invalidate else struct {
    pub fn dummy(_: *anyopaque, _: usize) void {}
}.dummy;

const windows_VirtualAlloc = if (builtin.os.tag == .windows) struct {
    pub extern "kernel32" fn VirtualAlloc(
        lpAddress: ?*anyopaque,
        dwSize: usize,
        flAllocationType: u32,
        flProtect: u32,
    ) callconv(.winapi) ?*anyopaque;
}.VirtualAlloc else struct {
    pub fn dummy(_: ?*anyopaque, _: usize, _: u32, _: u32) ?*anyopaque {
        return null;
    }
}.dummy;

const windows_VirtualProtect = if (builtin.os.tag == .windows) struct {
    pub extern "kernel32" fn VirtualProtect(
        lpAddress: *anyopaque,
        dwSize: usize,
        flNewProtect: u32,
        lpflOldProtect: *u32,
    ) callconv(.winapi) i32;
}.VirtualProtect else struct {
    pub fn dummy(_: *anyopaque, _: usize, _: u32, _: *u32) i32 {
        return 0;
    }
}.dummy;

const windows_VirtualFree = if (builtin.os.tag == .windows) struct {
    pub extern "kernel32" fn VirtualFree(
        lpAddress: *anyopaque,
        dwSize: usize,
        dwFreeType: u32,
    ) callconv(.winapi) i32;
}.VirtualFree else struct {
    pub fn dummy(_: *anyopaque, _: usize, _: u32) i32 {
        return 0;
    }
}.dummy;

const windows_GetLastError = if (builtin.os.tag == .windows) struct {
    pub extern "kernel32" fn GetLastError() callconv(.winapi) u32;
}.GetLastError else struct {
    pub fn dummy() u32 {
        return 0;
    }
}.dummy;
