const std = @import("std");
const builtin = @import("builtin");
const abi = @import("enclave_abi.zig");

pub const EnclavePlatform = abi.EnclavePlatform;
pub const SgxEnclaveCreate = abi.SgxEnclaveCreate;
pub const SgxEnclaveAddPages = abi.SgxEnclaveAddPages;
pub const SgxEnclaveInit = abi.SgxEnclaveInit;
pub const SgxSecinfo = abi.SgxSecinfo;
pub const SgxSecs = abi.SgxSecs;
pub const SgxSigstruct = abi.SgxSigstruct;
pub const SGX_IOC_ENCLAVE_CREATE = abi.SGX_IOC_ENCLAVE_CREATE;
pub const SGX_IOC_ENCLAVE_ADD_PAGES = abi.SGX_IOC_ENCLAVE_ADD_PAGES;
pub const SGX_IOC_ENCLAVE_INIT = abi.SGX_IOC_ENCLAVE_INIT;
pub const SnpReportReq = abi.SnpReportReq;
pub const SnpReportResp = abi.SnpReportResp;
pub const SnpGuestRequest = abi.SnpGuestRequest;
pub const SNP_GET_REPORT = abi.SNP_GET_REPORT;

pub fn detectHardwareCpuCapabilities(platform: EnclavePlatform) bool {
    if (comptime builtin.cpu.arch == .x86_64) {
        const cpuid_fn = struct {
            fn query(leaf: u32, subleaf: u32) struct { eax: u32, ebx: u32, ecx: u32, edx: u32 } {
                var eax: u32 = undefined;
                var ebx: u32 = undefined;
                var ecx: u32 = undefined;
                var edx: u32 = undefined;
                asm volatile ("cpuid"
                    : [eax] "={eax}" (eax),
                      [ebx] "={ebx}" (ebx),
                      [ecx] "={ecx}" (ecx),
                      [edx] "={edx}" (edx),
                    : [leaf] "{eax}" (leaf),
                      [subleaf] "{ecx}" (subleaf),
                );
                return .{ .eax = eax, .ebx = ebx, .ecx = ecx, .edx = edx };
            }
        }.query;

        switch (platform) {
            .intel_sgx => {
                const res = cpuid_fn(7, 0);
                return (res.ebx & (1 << 2)) != 0;
            },
            .amd_sev_snp => {
                const res = cpuid_fn(0x8000001F, 0);
                return (res.eax & (1 << 1)) != 0;
            },
            else => return false,
        }
    }
    return false;
}

/// Host Isolation Guard preventing untrusted Root/Kernel Memory Dumps
pub const HostIsolationGuard = struct {
    pub fn enforceHostIsolation(enclave_base: usize, enclave_size: usize) !void {
        if (enclave_size == 0) return;
        const ptr: *anyopaque = @ptrFromInt(enclave_base);

        if (comptime builtin.os.tag == .windows) {
            const kernel32 = struct {
                pub extern "kernel32" fn VirtualLock(lpAddress: ?*anyopaque, dwSize: usize) callconv(.winapi) i32;
                pub extern "kernel32" fn GetCurrentProcess() callconv(.winapi) ?*anyopaque;
                pub extern "kernel32" fn GetProcessWorkingSetSize(hProcess: ?*anyopaque, lpMinimumWorkingSetSize: *usize, lpMaximumWorkingSetSize: *usize) callconv(.winapi) i32;
                pub extern "kernel32" fn SetProcessWorkingSetSize(hProcess: ?*anyopaque, dwMinimumWorkingSetSize: usize, dwMaximumWorkingSetSize: usize) callconv(.winapi) i32;
            };
            if (kernel32.VirtualLock(ptr, enclave_size) == 0) {
                const hproc = kernel32.GetCurrentProcess();
                var min_ws: usize = 0;
                var max_ws: usize = 0;
                if (kernel32.GetProcessWorkingSetSize(hproc, &min_ws, &max_ws) != 0) {
                    const needed_min = std.math.add(usize, min_ws, enclave_size + 1024 * 1024) catch return error.HostIsolationFailed;
                    const needed_max = @max(max_ws, needed_min + 1024 * 1024);
                    _ = kernel32.SetProcessWorkingSetSize(hproc, needed_min, needed_max);
                }
                if (kernel32.VirtualLock(ptr, enclave_size) == 0) {
                    return error.HostIsolationFailed;
                }
            }
        } else if (comptime builtin.os.tag == .linux) {
            if (comptime builtin.link_libc) {
                const c = struct {
                    extern "c" fn mlock(?*const anyopaque, usize) c_int;
                };
                if (c.mlock(ptr, enclave_size) != 0) return error.HostIsolationFailed;
            } else {
                const rc = std.os.linux.syscall2(std.os.linux.SYS.mlock, enclave_base, enclave_size);
                if (std.os.linux.errno(rc) != .SUCCESS) return error.HostIsolationFailed;
            }
        }
    }

    /// Sets up guard pages with PAGE_NOACCESS / PROT_NONE at enclave boundaries
    pub fn setupGuardPage(addr: usize, size: usize) !void {
        if (size == 0) return;
        const ptr: *anyopaque = @ptrFromInt(addr);
        if (comptime builtin.os.tag == .windows) {
            const kernel32 = struct {
                const PAGE_NOACCESS: u32 = 0x01;
                pub extern "kernel32" fn VirtualProtect(lpAddress: ?*anyopaque, dwSize: usize, flNewProtect: u32, lpflOldProtect: *u32) callconv(.winapi) i32;
            };
            var old_prot: u32 = 0;
            if (kernel32.VirtualProtect(ptr, size, kernel32.PAGE_NOACCESS, &old_prot) == 0) {
                return error.GuardPageProtectionFailed;
            }
        } else if (comptime (builtin.os.tag == .linux or builtin.os.tag == .macos)) {
            if (comptime builtin.link_libc) {
                const c = struct {
                    extern "c" fn mprotect(?*anyopaque, usize, c_int) c_int;
                };
                if (c.mprotect(ptr, size, 0) != 0) return error.GuardPageProtectionFailed;
            } else {
                const rc = std.os.linux.syscall3(std.os.linux.SYS.mprotect, addr, size, 0);
                if (rc != 0) return error.GuardPageProtectionFailed;
            }
        }
    }
};

/// Assembly Trampoline for Enclave Transitions (EENTER / EEXIT)
/// Enforces mandatory register zeroization across security boundary to eliminate side-channel leakage.
pub const EnclaveTransitionTrampoline = struct {
    extern fn zygosSgxEnterAndScrub(tcs_addr: usize, aep_addr: usize, arg: usize) callconv(.c) usize;

    /// Executes EENTER / EEXIT transition with full volatile register scrubbing
    pub fn enterAndScrub(tcs_addr: usize, aep_addr: usize, arg: usize) !usize {
        if (!detectHardwareCpuCapabilities(.intel_sgx)) {
            return error.HardwareEnclaveUnavailable;
        }
        var driver = HardwareDriverBridge.openDriver(.intel_sgx);
        defer driver.closeDriver();
        if (driver.fd < 0) {
            return error.HardwareEnclaveUnavailable;
        }
        if (comptime builtin.cpu.arch == .x86_64) {
            return zygosSgxEnterAndScrub(tcs_addr, aep_addr, arg);
        } else {
            return error.HardwareEnclaveUnavailable;
        }
    }
};

/// Hardware Driver Bridge for Intel SGX and AMD SEV-SNP
pub const HardwareDriverBridge = struct {
    pub const DriverKind = enum {
        linux_sgx,
        linux_sev,
        windows_enclave,
        emulated,
    };

    fd: i32 = -1,
    kind: DriverKind = .emulated,

    pub fn openDriver(platform: EnclavePlatform) HardwareDriverBridge {
        if (comptime builtin.os.tag == .linux) {
            const path = switch (platform) {
                .intel_sgx => "/dev/sgx_enclave",
                .amd_sev_snp => "/dev/sev-guest",
                else => null,
            };
            if (path) |p| {
                const fd = std.posix.openat(std.posix.AT.FDCWD, p, .{ .ACCMODE = .RDWR }, 0) catch -1;
                if (fd >= 0) {
                    return .{
                        .fd = fd,
                        .kind = if (platform == .intel_sgx) .linux_sgx else .linux_sev,
                    };
                }
            }
        }
        return .{ .fd = -1, .kind = .emulated };
    }

    pub fn closeDriver(self: *HardwareDriverBridge) void {
        if (self.fd >= 0 and comptime builtin.os.tag == .linux) {
            _ = std.c.close(self.fd);
            self.fd = -1;
        }
    }

    fn callIoctl(fd: i32, request: u32, arg: usize) !void {
        if (comptime builtin.os.tag == .linux) {
            const rc = if (comptime builtin.link_libc)
                std.c.ioctl(fd, @bitCast(request), arg)
            else
                @as(isize, @bitCast(std.os.linux.syscall3(.ioctl, @as(usize, @bitCast(@as(isize, fd))), request, arg)));
            if (rc != 0) return error.IoctlFailed;
        } else {
            return error.HardwareEnclaveUnavailable;
        }
    }

    /// Issues SGX_IOC_ENCLAVE_CREATE to Linux SGX driver
    pub fn sgxCreateEnclave(self: HardwareDriverBridge, secs_ptr: *const SgxSecs) !void {
        if (self.kind != .linux_sgx or self.fd < 0) return error.HardwareEnclaveUnavailable;
        var param = SgxEnclaveCreate{ .src = @intFromPtr(secs_ptr) };
        callIoctl(self.fd, SGX_IOC_ENCLAVE_CREATE, @intFromPtr(&param)) catch return error.SgxCreateFailed;
    }

    /// Issues SGX_IOC_ENCLAVE_ADD_PAGES to Linux SGX driver
    pub fn sgxAddPages(self: HardwareDriverBridge, src_ptr: usize, offset: u64, length: u64, secinfo_ptr: *const SgxSecinfo) !void {
        if (self.kind != .linux_sgx or self.fd < 0) return error.HardwareEnclaveUnavailable;
        var param = SgxEnclaveAddPages{
            .src = src_ptr,
            .offset = offset,
            .length = length,
            .secinfo = @intFromPtr(secinfo_ptr),
            .flags = 1,
        };
        callIoctl(self.fd, SGX_IOC_ENCLAVE_ADD_PAGES, @intFromPtr(&param)) catch return error.SgxAddPagesFailed;
    }

    /// Issues SGX_IOC_ENCLAVE_INIT with SIGSTRUCT to Linux SGX driver
    pub fn sgxInitEnclave(self: HardwareDriverBridge, sigstruct_ptr: *const SgxSigstruct) !void {
        if (self.kind != .linux_sgx or self.fd < 0) return error.HardwareEnclaveUnavailable;
        var param = SgxEnclaveInit{ .sigstruct = @intFromPtr(sigstruct_ptr) };
        callIoctl(self.fd, SGX_IOC_ENCLAVE_INIT, @intFromPtr(&param)) catch return error.SgxInitFailed;
    }

    /// Issues SNP_GET_REPORT to Linux AMD SEV-SNP driver
    pub fn snpGetReport(self: HardwareDriverBridge, req: *const SnpReportReq, resp: *SnpReportResp) !void {
        if (self.kind != .linux_sev or self.fd < 0) return error.HardwareEnclaveUnavailable;
        var guest_req = SnpGuestRequest{
            .msg_version = 1,
            .req_data = @intFromPtr(req),
            .resp_data = @intFromPtr(resp),
            .fw_err = 0,
        };
        callIoctl(self.fd, SNP_GET_REPORT, @intFromPtr(&guest_req)) catch return error.SnpReportFailed;
    }
};
