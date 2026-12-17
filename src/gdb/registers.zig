//! gdb/registers.zig - Hardware Debug Registers, Native Breakpoint Patching, and Trap Mapping
const std = @import("std");
const builtin = @import("builtin");
const atomic64 = @import("../sync/atomic64.zig");

pub const SIGINT: u8 = 2;
pub const SIGTRAP: u8 = 5;

pub const WIN_EXCEPTION_BREAKPOINT: u32 = 0x80000003;
pub const WIN_EXCEPTION_SINGLE_STEP: u32 = 0x80000004;

pub const POSIX_TRAP_BRKPT: i32 = 1;
pub const POSIX_TRAP_TRACE: i32 = 2;
pub const POSIX_TRAP_HWBKPT: i32 = 4;

pub const X86_64_INT3: u8 = 0xCC;
pub const ARM64_BRK0: u32 = 0xD4200000;
pub const ARM64_BRK0_BYTES: [4]u8 = .{ 0x00, 0x00, 0x20, 0xD4 };

pub const TrapKind = enum {
    software_breakpoint,
    hardware_breakpoint,
    single_step,
    write_watchpoint,
    access_watchpoint,
    interrupt,
};

pub const TrapStopInfo = struct {
    signal: u8,
    kind: TrapKind,
    slot: ?usize = null,
    fault_addr: u64 = 0,
};

pub const SoftwareBreakpointPatch = struct {
    address: u64,
    orig_bytes: [4]u8 = @splat(0),
    patch_len: u8 = 0,
    active: bool = false,

    pub fn patchCodeSlice(code: []u8, offset: usize) !SoftwareBreakpointPatch {
        const patch_len: u8 = if (comptime builtin.cpu.arch == .aarch64) 4 else 1;
        const end = std.math.add(usize, offset, patch_len) catch return error.OutOfBounds;
        if (end > code.len) return error.OutOfBounds;

        var patch = SoftwareBreakpointPatch{
            .address = @intFromPtr(code.ptr) + offset,
            .patch_len = patch_len,
            .active = true,
        };
        @memcpy(patch.orig_bytes[0..patch_len], code[offset..end]);
        if (comptime builtin.cpu.arch == .aarch64) {
            @memcpy(code[offset..end], &ARM64_BRK0_BYTES);
        } else {
            code[offset] = X86_64_INT3;
        }
        return patch;
    }

    pub fn restoreCodeSlice(code: []u8, offset: usize, patch: *SoftwareBreakpointPatch) !void {
        if (!patch.active) return;
        const end = std.math.add(usize, offset, patch.patch_len) catch return error.OutOfBounds;
        if (end > code.len) return error.OutOfBounds;
        @memcpy(code[offset..end], patch.orig_bytes[0..patch.patch_len]);
        patch.active = false;
    }

    pub fn patchNativeAddress(addr: usize) !SoftwareBreakpointPatch {
        if (addr == 0) return error.InvalidAddress;
        const patch_len: usize = if (comptime builtin.cpu.arch == .aarch64) 4 else 1;
        const slice: [*]u8 = @ptrFromInt(addr);

        var patch = SoftwareBreakpointPatch{
            .address = addr,
            .patch_len = @intCast(patch_len),
            .active = true,
        };
        @memcpy(patch.orig_bytes[0..patch_len], slice[0..patch_len]);

        if (comptime builtin.cpu.arch == .aarch64) {
            try writeProtectedCode(addr, &ARM64_BRK0_BYTES);
        } else {
            const int3_buf = [_]u8{X86_64_INT3};
            try writeProtectedCode(addr, &int3_buf);
        }
        return patch;
    }

    pub fn restoreNativeAddress(patch: *SoftwareBreakpointPatch) !void {
        if (!patch.active) return;
        const addr = std.math.cast(usize, patch.address) orelse return error.InvalidAddress;
        try writeProtectedCode(addr, patch.orig_bytes[0..patch.patch_len]);
        patch.active = false;
    }

    pub fn replantNativeAddress(patch: *SoftwareBreakpointPatch) !void {
        if (patch.active) return;
        const addr = std.math.cast(usize, patch.address) orelse return error.InvalidAddress;
        if (comptime builtin.cpu.arch == .aarch64) {
            try writeProtectedCode(addr, &ARM64_BRK0_BYTES);
        } else {
            const int3_buf = [_]u8{X86_64_INT3};
            try writeProtectedCode(addr, &int3_buf);
        }
        patch.active = true;
    }
};

/// Writes bytes into code memory whose pages are not writable (JIT
/// code), flipping the page protection for the duration of the write.
/// The GDB server's native memory write route goes through this same
/// path as the patch machinery.
pub fn writeCodeBytes(addr: usize, bytes: []const u8) !void {
    return writeProtectedCode(addr, bytes);
}

fn writeProtectedCode(addr: usize, bytes: []const u8) !void {
    const dst: [*]u8 = @ptrFromInt(addr);
    if (comptime builtin.os.tag == .windows) {
        const kernel32 = struct {
            pub extern "kernel32" fn VirtualProtect(lpAddress: *anyopaque, dwSize: usize, flNewProtect: u32, lpflOldProtect: *u32) callconv(.winapi) i32;
            pub extern "kernel32" fn GetCurrentProcess() callconv(.winapi) usize;
            pub extern "kernel32" fn FlushInstructionCache(hProcess: usize, lpBaseAddress: *const anyopaque, dwSize: usize) callconv(.winapi) i32;
        };
        const PAGE_EXECUTE_READWRITE: u32 = 0x40;
        var old_prot: u32 = 0;
        if (kernel32.VirtualProtect(@ptrFromInt(addr), bytes.len, PAGE_EXECUTE_READWRITE, &old_prot) == 0) {
            return error.ProtectFailed;
        }
        @memcpy(dst[0..bytes.len], bytes);
        var unused_prot: u32 = 0;
        _ = kernel32.VirtualProtect(@ptrFromInt(addr), bytes.len, old_prot, &unused_prot);
        _ = kernel32.FlushInstructionCache(kernel32.GetCurrentProcess(), @ptrFromInt(addr), bytes.len);
    } else if (comptime !builtin.cpu.arch.isWasm() and builtin.os.tag != .freestanding) {
        const c = struct {
            pub extern "c" fn mprotect(addr: *anyopaque, len: usize, prot: c_int) c_int;
        };
        const page_size: usize = 4096;
        const page_start = addr & ~(page_size - 1);
        const span = (addr - page_start) + bytes.len;
        const PROT_READ_WRITE_EXEC: c_int = 0x1 | 0x2 | 0x4;
        if (c.mprotect(@ptrFromInt(page_start), span, PROT_READ_WRITE_EXEC) != 0) {
            return error.ProtectFailed;
        }
        @memcpy(dst[0..bytes.len], bytes);
        const PROT_READ_EXEC: c_int = 0x1 | 0x4;
        _ = c.mprotect(@ptrFromInt(page_start), span, PROT_READ_EXEC);
        if (comptime builtin.cpu.arch == .aarch64) {
            const cache = struct {
                pub extern "c" fn __clear_cache(begin: *anyopaque, end: *anyopaque) void;
            };
            cache.__clear_cache(@ptrFromInt(addr), @ptrFromInt(addr + bytes.len));
        }
    } else {
        return error.Unsupported;
    }
}

/// Hardware Debug Register Handler (x86_64 DR0-DR7 & ARM64 DBGBVR/DBGWVR)
pub const HardwareDebugRegisters = struct {
    dr0: u64 = 0,
    dr1: u64 = 0,
    dr2: u64 = 0,
    dr3: u64 = 0,
    dr6: u64 = 0,
    dr7: u64 = 0,

    dbgbvr: [16]u64 = @splat(0),
    dbgbcr: [16]u32 = @splat(0),
    dbgwvr: [16]u64 = @splat(0),
    dbgwcr: [16]u32 = @splat(0),

    pub fn setHardwareBreakpoint(self: *HardwareDebugRegisters, addr: u64) !usize {
        if (comptime builtin.cpu.arch == .aarch64) {
            for (0..16) |slot| {
                if ((self.dbgbcr[slot] & 1) == 0) {
                    self.dbgbvr[slot] = addr;
                    self.dbgbcr[slot] = 1 | (0b1111 << 5);
                    return slot;
                }
            }
            return error.HardwareDebugRegistersFull;
        } else {
            const dr_ptrs = [_]*u64{ &self.dr0, &self.dr1, &self.dr2, &self.dr3 };
            for (dr_ptrs, 0..) |dr, slot| {
                const enable_bit: u64 = @as(u64, 1) << @as(u6, @intCast(slot * 2));
                if ((self.dr7 & enable_bit) == 0) {
                    dr.* = addr;
                    const rw_shift = @as(u6, @intCast(16 + slot * 4));
                    const next_dr7 = (self.dr7 | enable_bit) & ~(@as(u64, 0b1111) << rw_shift);
                    atomic64.storePtr(u64, &self.dr7, next_dr7, .release);
                    return slot;
                }
            }
            return error.HardwareDebugRegistersFull;
        }
    }

    pub fn setHardwareWatchpoint(self: *HardwareDebugRegisters, addr: u64, size: usize, is_write: bool) !usize {
        switch (size) {
            1, 2, 4, 8 => {},
            else => return error.InvalidWatchpointSize,
        }
        if (comptime builtin.cpu.arch == .aarch64) {
            for (0..16) |slot| {
                if ((self.dbgwcr[slot] & 1) == 0) {
                    self.dbgwvr[slot] = addr;
                    const type_bits: u32 = if (is_write) 0b10 else 0b11;
                    const bas_bits: u32 = switch (size) {
                        1 => 0b00000001,
                        2 => 0b00000011,
                        4 => 0b00001111,
                        8 => 0b11111111,
                        else => return error.InvalidWatchpointSize,
                    };
                    self.dbgwcr[slot] = 1 | (type_bits << 3) | (bas_bits << 5);
                    return slot;
                }
            }
            return error.HardwareDebugRegistersFull;
        } else {
            const dr_ptrs = [_]*u64{ &self.dr0, &self.dr1, &self.dr2, &self.dr3 };
            for (dr_ptrs, 0..) |dr, slot| {
                const enable_bit: u64 = @as(u64, 1) << @as(u6, @intCast(slot * 2));
                if ((self.dr7 & enable_bit) == 0) {
                    dr.* = addr;
                    const rw_bits: u64 = if (is_write) 0b01 else 0b11;
                    const len_bits: u64 = switch (size) {
                        1 => 0b00,
                        2 => 0b01,
                        4 => 0b11,
                        8 => 0b10,
                        else => return error.InvalidWatchpointSize,
                    };
                    const rw_shift = @as(u6, @intCast(16 + slot * 4));
                    var next_dr7 = self.dr7 | enable_bit;
                    next_dr7 &= ~(@as(u64, 0b1111) << rw_shift);
                    next_dr7 |= ((rw_bits | (len_bits << 2)) << rw_shift);
                    atomic64.storePtr(u64, &self.dr7, next_dr7, .release);
                    return slot;
                }
            }
            return error.HardwareDebugRegistersFull;
        }
    }

    pub fn clearHardwarePoint(self: *HardwareDebugRegisters, addr: u64) void {
        if (comptime builtin.cpu.arch == .aarch64) {
            for (0..16) |slot| {
                if (self.dbgbvr[slot] == addr) {
                    self.dbgbvr[slot] = 0;
                    self.dbgbcr[slot] = 0;
                }
                if (self.dbgwvr[slot] == addr) {
                    self.dbgwvr[slot] = 0;
                    self.dbgwcr[slot] = 0;
                }
            }
        } else {
            const dr_ptrs = [_]*u64{ &self.dr0, &self.dr1, &self.dr2, &self.dr3 };
            for (dr_ptrs, 0..) |dr, slot| {
                if (dr.* == addr) {
                    dr.* = 0;
                    const enable_bit: u64 = @as(u64, 1) << @as(u6, @intCast(slot * 2));
                    const rw_shift = @as(u6, @intCast(16 + slot * 4));
                    const next_dr7 = self.dr7 & ~enable_bit & ~(@as(u64, 0b1111) << rw_shift);
                    atomic64.storePtr(u64, &self.dr7, next_dr7, .release);
                }
            }
        }
    }

    pub fn rangesOverlap(a1: u64, s1: usize, a2: u64, s2: usize) bool {
        if (s1 == 0 or s2 == 0) return false;
        const end1 = std.math.add(u64, a1, @as(u64, s1)) catch std.math.maxInt(u64);
        const end2 = std.math.add(u64, a2, @as(u64, s2)) catch std.math.maxInt(u64);
        return a1 < end2 and a2 < end1;
    }

    pub fn isWatchpointRangeHit(self: HardwareDebugRegisters, addr: u64, size: usize, is_write: bool) bool {
        if (size == 0) return false;
        if (comptime builtin.cpu.arch == .aarch64) {
            for (0..16) |slot| {
                const ctrl = self.dbgwcr[slot];
                if ((ctrl & 1) == 0) continue;
                const lsc = (ctrl >> 3) & 0b11;
                const matches_access = switch (lsc) {
                    0b10 => is_write,
                    0b01 => !is_write,
                    0b11 => true,
                    else => false,
                };
                if (!matches_access) continue;
                const bas = (ctrl >> 5) & 0xFF;
                const wp_size: usize = switch (bas) {
                    0b00000001 => 1,
                    0b00000011 => 2,
                    0b00001111 => 4,
                    0b11111111 => 8,
                    else => 1,
                };
                if (rangesOverlap(addr, size, self.dbgwvr[slot], wp_size)) return true;
            }
        } else {
            const drs = [_]u64{ self.dr0, self.dr1, self.dr2, self.dr3 };
            for (drs, 0..) |dr_addr, slot| {
                const enable_bit: u64 = @as(u64, 1) << @as(u6, @intCast(slot * 2));
                if ((self.dr7 & enable_bit) == 0) continue;

                const rw_shift = @as(u6, @intCast(16 + slot * 4));
                const rw_bits = (self.dr7 >> rw_shift) & 0b11;
                const len_bits = (self.dr7 >> (rw_shift + 2)) & 0b11;

                const matches_access = switch (rw_bits) {
                    0b01 => is_write,
                    0b11 => true,
                    else => false,
                };
                if (!matches_access) continue;

                const wp_size: usize = switch (len_bits) {
                    0b00 => 1,
                    0b01 => 2,
                    0b11 => 4,
                    0b10 => 8,
                    else => 1,
                };
                if (rangesOverlap(addr, size, dr_addr, wp_size)) return true;
            }
        }
        return false;
    }

    pub fn isWatchpointHit(self: HardwareDebugRegisters, addr: u64, is_write: bool) bool {
        return self.isWatchpointRangeHit(addr, 1, is_write);
    }

    pub fn hasActivePoints(self: HardwareDebugRegisters) bool {
        if (comptime builtin.cpu.arch == .aarch64) {
            for (0..16) |slot| {
                if ((self.dbgbcr[slot] & 1) != 0 or (self.dbgwcr[slot] & 1) != 0) return true;
            }
            return false;
        } else {
            return (self.dr7 & 0xFF) != 0;
        }
    }

    pub fn hasActivePointsAtomic(self: *const HardwareDebugRegisters) bool {
        if (comptime builtin.cpu.arch == .aarch64) {
            for (0..16) |slot| {
                if ((@atomicLoad(u32, &self.dbgbcr[slot], .monotonic) & 1) != 0 or
                    (@atomicLoad(u32, &self.dbgwcr[slot], .monotonic) & 1) != 0)
                {
                    return true;
                }
            }
            return false;
        } else {
            return (atomic64.loadPtr(u64, &self.dr7, .acquire) & 0xFF) != 0;
        }
    }

    pub fn decodeTrapFromDr6(self: HardwareDebugRegisters, dr6: u64, fallback_addr: u64) TrapStopInfo {
        if (comptime builtin.cpu.arch == .aarch64) {
            for (0..16) |slot| {
                const b_mask = @as(u64, 1) << @as(u6, @intCast(slot));
                if ((dr6 & b_mask) == 0) continue;
                const wctrl = self.dbgwcr[slot];
                if ((wctrl & 1) != 0) {
                    const lsc = (wctrl >> 3) & 0b11;
                    const kind: TrapKind = if (lsc == 0b10) .write_watchpoint else .access_watchpoint;
                    const addr = self.dbgwvr[slot];
                    return .{
                        .signal = SIGTRAP,
                        .kind = kind,
                        .slot = slot,
                        .fault_addr = if (addr != 0) addr else fallback_addr,
                    };
                }
                if ((self.dbgbcr[slot] & 1) != 0) {
                    const addr = self.dbgbvr[slot];
                    return .{
                        .signal = SIGTRAP,
                        .kind = .hardware_breakpoint,
                        .slot = slot,
                        .fault_addr = if (addr != 0) addr else fallback_addr,
                    };
                }
            }
        }
        const drs = [_]u64{ self.dr0, self.dr1, self.dr2, self.dr3 };
        for (drs, 0..) |dr_addr, slot| {
            const b_mask = @as(u64, 1) << @as(u6, @intCast(slot));
            if ((dr6 & b_mask) == 0) continue;
            const rw_shift = @as(u6, @intCast(16 + slot * 4));
            const rw_bits = (self.dr7 >> rw_shift) & 0b11;
            const kind: TrapKind = switch (rw_bits) {
                0b00 => .hardware_breakpoint,
                0b01 => .write_watchpoint,
                0b11 => .access_watchpoint,
                else => .hardware_breakpoint,
            };
            return .{
                .signal = SIGTRAP,
                .kind = kind,
                .slot = slot,
                .fault_addr = if (dr_addr != 0) dr_addr else fallback_addr,
            };
        }
        if ((dr6 & 0x4000) != 0) {
            return .{ .signal = SIGTRAP, .kind = .single_step, .fault_addr = fallback_addr };
        }
        return .{ .signal = SIGTRAP, .kind = .software_breakpoint, .fault_addr = fallback_addr };
    }

    pub fn mapHostTrap(self: HardwareDebugRegisters, trap_code: u32, si_code: i32, dr6: u64, fault_addr: u64) TrapStopInfo {
        if ((dr6 & 0x0F) != 0) {
            return self.decodeTrapFromDr6(dr6, fault_addr);
        }
        if (trap_code == WIN_EXCEPTION_SINGLE_STEP or si_code == POSIX_TRAP_TRACE or (dr6 & 0x4000) != 0) {
            return .{ .signal = SIGTRAP, .kind = .single_step, .fault_addr = fault_addr };
        }
        if (si_code == POSIX_TRAP_HWBKPT) {
            if (comptime builtin.cpu.arch == .aarch64) {
                for (0..16) |slot| {
                    const wctrl = self.dbgwcr[slot];
                    if ((wctrl & 1) != 0 and self.dbgwvr[slot] == fault_addr) {
                        const lsc = (wctrl >> 3) & 0b11;
                        return .{
                            .signal = SIGTRAP,
                            .kind = if (lsc == 0b10) .write_watchpoint else .access_watchpoint,
                            .slot = slot,
                            .fault_addr = fault_addr,
                        };
                    }
                }
            }
            return .{ .signal = SIGTRAP, .kind = .hardware_breakpoint, .fault_addr = fault_addr };
        }
        if (trap_code == WIN_EXCEPTION_BREAKPOINT or si_code == POSIX_TRAP_BRKPT or trap_code == SIGTRAP) {
            return .{ .signal = SIGTRAP, .kind = .software_breakpoint, .fault_addr = fault_addr };
        }
        if (trap_code == SIGINT) {
            return .{ .signal = SIGINT, .kind = .interrupt, .fault_addr = fault_addr };
        }
        return .{ .signal = SIGTRAP, .kind = .software_breakpoint, .fault_addr = fault_addr };
    }

    pub const WinContextX64 = extern struct {
        P1Home: u64 = 0,
        P2Home: u64 = 0,
        P3Home: u64 = 0,
        P4Home: u64 = 0,
        P5Home: u64 = 0,
        P6Home: u64 = 0,
        ContextFlags: u32,
        MxCsr: u32 = 0,
        SegCs: u16 = 0,
        SegDs: u16 = 0,
        SegEs: u16 = 0,
        SegFs: u16 = 0,
        SegGs: u16 = 0,
        SegSs: u16 = 0,
        EFlags: u32 = 0,
        Dr0: u64 = 0,
        Dr1: u64 = 0,
        Dr2: u64 = 0,
        Dr3: u64 = 0,
        Dr6: u64 = 0,
        Dr7: u64 = 0,
        ReservedTail: [1112]u8 = @splat(0),
    };

    const CONTEXT_DEBUG_REGISTERS_AMD64: u32 = 0x00100010;

    comptime {
        if (@sizeOf(WinContextX64) != 1232) {
            @compileError("Windows x64 CONTEXT struct must be exactly 1232 bytes");
        }
    }

    pub const NT_ARM_HW_BREAK: usize = 0x402;
    pub const NT_ARM_HW_WATCH: usize = 0x403;

    pub const UserHwdebugReg = extern struct {
        addr: u64 = 0,
        ctrl: u32 = 0,
        pad: u32 = 0,
    };

    pub const UserHwdebugState = extern struct {
        dbg_info: u32 = 0,
        pad: u32 = 0,
        regs: [16]UserHwdebugReg = @splat(.{}),
    };

    comptime {
        if (@sizeOf(UserHwdebugState) != 264) {
            @compileError("Linux AArch64 user_hwdebug_state must be exactly 264 bytes");
        }
        if (@offsetOf(UserHwdebugState, "regs") != 8 or @sizeOf(UserHwdebugReg) != 16) {
            @compileError("Linux AArch64 user_hwdebug_state field layout mismatch");
        }
    }

    pub fn encodeArm64HwDebugState(
        addrs: *const [16]u64,
        ctrls: *const [16]u32,
        max_hw_slots: usize,
    ) !UserHwdebugState {
        const clamped_slots = @min(max_hw_slots, 16);
        var state = UserHwdebugState{};
        for (0..16) |slot| {
            const ctrl = ctrls[slot];
            if (slot >= clamped_slots) {
                if ((ctrl & 1) != 0) return error.HardwareDebugRegistersFull;
                continue;
            }
            var encoded_ctrl = ctrl;
            // Linux arm64 ptrace requires EL0 privilege bits (PMC = 0b10) on enabled slots.
            if ((encoded_ctrl & 1) != 0 and (encoded_ctrl & (0b11 << 1)) == 0) {
                encoded_ctrl |= (0b10 << 1);
            }
            state.regs[slot] = .{
                .addr = addrs[slot],
                .ctrl = encoded_ctrl,
                .pad = 0,
            };
        }
        return state;
    }

    pub fn decodeArm64HwDebugState(
        state: *const UserHwdebugState,
        valid_len: usize,
        addrs: *[16]u64,
        ctrls: *[16]u32,
    ) void {
        @memset(addrs, 0);
        @memset(ctrls, 0);
        const header_size = @offsetOf(UserHwdebugState, "regs");
        if (valid_len <= header_size) return;
        const hw_count: usize = @min(@as(usize, state.dbg_info & 0xFF), 16);
        const payload_count: usize = @min((valid_len - header_size) / @sizeOf(UserHwdebugReg), 16);
        const count = @min(hw_count, payload_count);
        for (0..count) |slot| {
            addrs[slot] = state.regs[slot].addr;
            ctrls[slot] = state.regs[slot].ctrl;
        }
    }

    /// Synchronizes hardware debug register state to host CPU thread context.
    pub fn syncHardwareRegistersToHostThread(self: HardwareDebugRegisters, thread_handle: usize) !void {
        if (thread_handle == 0) return;
        if (comptime builtin.os.tag == .windows and builtin.cpu.arch == .x86_64) {
            const win32 = struct {
                pub extern "kernel32" fn SetThreadContext(hThread: usize, lpContext: *const WinContextX64) callconv(.winapi) i32;
            };
            var ctx: WinContextX64 align(16) = .{
                .ContextFlags = CONTEXT_DEBUG_REGISTERS_AMD64,
                .Dr0 = self.dr0,
                .Dr1 = self.dr1,
                .Dr2 = self.dr2,
                .Dr3 = self.dr3,
                .Dr6 = self.dr6,
                .Dr7 = self.dr7,
            };
            if (win32.SetThreadContext(thread_handle, &ctx) == 0) {
                return error.SetThreadContextFailed;
            }
        } else if (comptime builtin.os.tag == .linux and builtin.cpu.arch == .x86_64) {
            const c = struct {
                pub extern "c" fn ptrace(request: c_int, pid: c_int, addr: usize, data: usize) c_long;
            };
            const PTRACE_POKEUSER: c_int = 6;
            const user_debugreg_base: usize = 848;
            const tid: c_int = @intCast(thread_handle);
            const regs = [_]struct { idx: usize, val: u64 }{
                .{ .idx = 0, .val = self.dr0 },
                .{ .idx = 1, .val = self.dr1 },
                .{ .idx = 2, .val = self.dr2 },
                .{ .idx = 3, .val = self.dr3 },
                .{ .idx = 6, .val = self.dr6 },
                .{ .idx = 7, .val = self.dr7 },
            };
            for (regs) |r| {
                if (c.ptrace(PTRACE_POKEUSER, tid, user_debugreg_base + r.idx * 8, @intCast(r.val)) != 0) {
                    return error.PtraceFailed;
                }
            }
        } else if (comptime builtin.os.tag == .linux and builtin.cpu.arch == .aarch64) {
            const tid: std.os.linux.pid_t = @intCast(thread_handle);
            try syncArm64Regset(tid, NT_ARM_HW_BREAK, &self.dbgbvr, &self.dbgbcr);
            try syncArm64Regset(tid, NT_ARM_HW_WATCH, &self.dbgwvr, &self.dbgwcr);
        } else {
            return error.Unsupported;
        }
    }

    fn syncArm64Regset(
        tid: std.os.linux.pid_t,
        note_type: usize,
        addrs: *const [16]u64,
        ctrls: *const [16]u32,
    ) !void {
        var query_state = UserHwdebugState{};
        var query_iov = std.posix.iovec{
            .base = @ptrCast(&query_state),
            .len = @sizeOf(UserHwdebugState),
        };
        const get_rc = std.os.linux.ptrace(
            std.os.linux.PTRACE.GETREGSET,
            tid,
            note_type,
            @intFromPtr(&query_iov),
            0,
        );
        if (std.os.linux.errno(get_rc) != .SUCCESS) {
            return error.PtraceFailed;
        }

        const hw_slots = @min(@as(usize, query_state.dbg_info & 0xFF), 16);
        var set_state = try encodeArm64HwDebugState(addrs, ctrls, hw_slots);
        if (hw_slots == 0) return;

        var set_iov = std.posix.iovec{
            .base = @ptrCast(&set_state),
            .len = @offsetOf(UserHwdebugState, "regs") + hw_slots * @sizeOf(UserHwdebugReg),
        };
        const set_rc = std.os.linux.ptrace(
            std.os.linux.PTRACE.SETREGSET,
            tid,
            note_type,
            @intFromPtr(&set_iov),
            0,
        );
        if (std.os.linux.errno(set_rc) != .SUCCESS) {
            return error.PtraceFailed;
        }
    }

    pub fn readHardwareRegistersFromHostThread(thread_handle: usize) !HardwareDebugRegisters {
        var out = HardwareDebugRegisters{};
        if (thread_handle == 0) return out;
        if (comptime builtin.os.tag == .windows and builtin.cpu.arch == .x86_64) {
            const win32 = struct {
                pub extern "kernel32" fn GetThreadContext(hThread: usize, lpContext: *WinContextX64) callconv(.winapi) i32;
            };
            var ctx: WinContextX64 align(16) = .{
                .ContextFlags = CONTEXT_DEBUG_REGISTERS_AMD64,
            };
            if (win32.GetThreadContext(thread_handle, &ctx) == 0) {
                return error.GetThreadContextFailed;
            }
            out.dr0 = ctx.Dr0;
            out.dr1 = ctx.Dr1;
            out.dr2 = ctx.Dr2;
            out.dr3 = ctx.Dr3;
            out.dr6 = ctx.Dr6;
            out.dr7 = ctx.Dr7;
            return out;
        } else if (comptime builtin.os.tag == .linux and builtin.cpu.arch == .x86_64) {
            const c = struct {
                pub extern "c" fn ptrace(request: c_int, pid: c_int, addr: usize, data: usize) c_long;
            };
            const PTRACE_PEEKUSER: c_int = 3;
            const user_debugreg_base: usize = 848;
            const tid: c_int = @intCast(thread_handle);
            out.dr0 = @bitCast(c.ptrace(PTRACE_PEEKUSER, tid, user_debugreg_base + 0 * 8, 0));
            out.dr1 = @bitCast(c.ptrace(PTRACE_PEEKUSER, tid, user_debugreg_base + 1 * 8, 0));
            out.dr2 = @bitCast(c.ptrace(PTRACE_PEEKUSER, tid, user_debugreg_base + 2 * 8, 0));
            out.dr3 = @bitCast(c.ptrace(PTRACE_PEEKUSER, tid, user_debugreg_base + 3 * 8, 0));
            out.dr6 = @bitCast(c.ptrace(PTRACE_PEEKUSER, tid, user_debugreg_base + 6 * 8, 0));
            out.dr7 = @bitCast(c.ptrace(PTRACE_PEEKUSER, tid, user_debugreg_base + 7 * 8, 0));
            return out;
        } else if (comptime builtin.os.tag == .linux and builtin.cpu.arch == .aarch64) {
            const tid: std.os.linux.pid_t = @intCast(thread_handle);
            try readArm64Regset(tid, NT_ARM_HW_BREAK, &out.dbgbvr, &out.dbgbcr);
            try readArm64Regset(tid, NT_ARM_HW_WATCH, &out.dbgwvr, &out.dbgwcr);
            return out;
        } else {
            return error.Unsupported;
        }
    }

    fn readArm64Regset(
        tid: std.os.linux.pid_t,
        note_type: usize,
        addrs: *[16]u64,
        ctrls: *[16]u32,
    ) !void {
        var state = UserHwdebugState{};
        var iov = std.posix.iovec{
            .base = @ptrCast(&state),
            .len = @sizeOf(UserHwdebugState),
        };
        const rc = std.os.linux.ptrace(
            std.os.linux.PTRACE.GETREGSET,
            tid,
            note_type,
            @intFromPtr(&iov),
            0,
        );
        if (std.os.linux.errno(rc) != .SUCCESS) {
            return error.PtraceFailed;
        }
        decodeArm64HwDebugState(&state, iov.len, addrs, ctrls);
    }
};

test "HardwareDebugRegisters: Linux ARM64 UserHwdebugState ABI layout and encoding" {
    try std.testing.expectEqual(@as(usize, 264), @sizeOf(HardwareDebugRegisters.UserHwdebugState));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(HardwareDebugRegisters.UserHwdebugReg));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(HardwareDebugRegisters.UserHwdebugState, "regs"));
    try std.testing.expectEqual(@as(usize, 0x402), HardwareDebugRegisters.NT_ARM_HW_BREAK);
    try std.testing.expectEqual(@as(usize, 0x403), HardwareDebugRegisters.NT_ARM_HW_WATCH);

    var addrs: [16]u64 = @splat(0);
    var ctrls: [16]u32 = @splat(0);
    addrs[0] = 0xFFFF_0000_1234_0000;
    ctrls[0] = 1 | (0b1111 << 5);
    addrs[1] = 0xFFFF_0000_5678_0004;
    ctrls[1] = 1 | (0b10 << 3) | (0b00001111 << 5);

    var encoded = try HardwareDebugRegisters.encodeArm64HwDebugState(&addrs, &ctrls, 4);
    encoded.dbg_info = 4;
    try std.testing.expectEqual(@as(u64, 0xFFFF_0000_1234_0000), encoded.regs[0].addr);
    try std.testing.expectEqual(@as(u32, 1 | (0b10 << 1) | (0b1111 << 5)), encoded.regs[0].ctrl);
    try std.testing.expectEqual(@as(u64, 0xFFFF_0000_5678_0004), encoded.regs[1].addr);
    try std.testing.expectEqual(@as(u32, 1 | (0b10 << 1) | (0b10 << 3) | (0b1111 << 5)), encoded.regs[1].ctrl);

    var decoded_addrs: [16]u64 = @splat(0);
    var decoded_ctrls: [16]u32 = @splat(0);
    HardwareDebugRegisters.decodeArm64HwDebugState(
        &encoded,
        8 + 4 * @sizeOf(HardwareDebugRegisters.UserHwdebugReg),
        &decoded_addrs,
        &decoded_ctrls,
    );
    try std.testing.expectEqual(encoded.regs[0].addr, decoded_addrs[0]);
    try std.testing.expectEqual(encoded.regs[0].ctrl, decoded_ctrls[0]);
    try std.testing.expectEqual(encoded.regs[1].addr, decoded_addrs[1]);
    try std.testing.expectEqual(encoded.regs[1].ctrl, decoded_ctrls[1]);

    // Slot out of hardware range must be rejected if enabled.
    addrs[5] = 0x1000;
    ctrls[5] = 1;
    try std.testing.expectError(
        error.HardwareDebugRegistersFull,
        HardwareDebugRegisters.encodeArm64HwDebugState(&addrs, &ctrls, 4),
    );
}
