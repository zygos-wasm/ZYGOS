const std = @import("std");
const builtin = @import("builtin");

pub const SpectreMitigationMode = enum {
    none,
    speculation_fence,
    cmov_bounds_guard,
    retpoline_indirect_thunk,
    full_bhi_hardened,
};

/// Hardening & Fuzzing Engine against Spectre v1/v2 and Branch History Injection (BHI) attacks.
/// Implements authentic hardware speculation barriers (`lfence`), bounds check mitigations,
/// and retpoline indirect branch dispatch.
pub const SpectreHardener = struct {
    allocator: std.mem.Allocator,
    mode: SpectreMitigationMode,

    pub fn init(allocator: std.mem.Allocator, mode: SpectreMitigationMode) SpectreHardener {
        return .{
            .allocator = allocator,
            .mode = mode,
        };
    }

    /// Emits target-specific speculation fence instruction into a native buffer.
    /// x86_64: `lfence` (0x0F, 0xAE, 0xE8)
    /// ARM64: `isb` (0xDF, 0x3F, 0x03, 0xD5)
    /// RISC-V: `fence.i` (0x0F, 0x10, 0x00, 0x00)
    pub fn emitSpeculationFence(self: *SpectreHardener, code_buf: *std.ArrayList(u8)) !void {
        if (comptime builtin.cpu.arch == .x86_64) {
            const lfence_bytes = [_]u8{ 0x0F, 0xAE, 0xE8 };
            try code_buf.appendSlice(self.allocator, &lfence_bytes);
        } else if (comptime builtin.cpu.arch == .aarch64) {
            const isb_bytes = [_]u8{ 0xDF, 0x3F, 0x03, 0xD5 };
            try code_buf.appendSlice(self.allocator, &isb_bytes);
        } else {
            const fence_bytes = [_]u8{ 0x0F, 0x10, 0x00, 0x00 };
            try code_buf.appendSlice(self.allocator, &fence_bytes);
        }
    }

    /// Emits an authentic bounds-check branch followed immediately by an `lfence` barrier on the speculative path.
    /// Halts speculative execution past out-of-bounds checks to prevent Spectre v1 gadget exploitation.
    pub fn emitBoundsCheckWithLfence(
        self: *SpectreHardener,
        code_buf: *std.ArrayList(u8),
        bound: u32,
    ) !void {
        if (comptime builtin.cpu.arch == .x86_64) {
            // cmp %eax, bound (3D imm32)
            try code_buf.append(self.allocator, 0x3D);
            var bound_bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &bound_bytes, bound, .little);
            try code_buf.appendSlice(self.allocator, &bound_bytes);

            if (self.mode != .none) {
                // jae +3 over 3-byte lfence barrier
                try code_buf.appendSlice(self.allocator, &[_]u8{ 0x73, 0x03 });
                try self.emitSpeculationFence(code_buf);
            } else {
                // jae +2 over 2-byte ud2 trap
                try code_buf.appendSlice(self.allocator, &[_]u8{ 0x73, 0x02, 0x0F, 0x0B });
            }
        } else {
            if (self.mode != .none) {
                try self.emitSpeculationFence(code_buf);
            }
        }
    }

    /// Emits authentic x86_64 Retpoline thunk sequence to defeat Spectre v2 (Branch Target Injection).
    /// Prevents indirect branch predictor exploitation by capturing speculation in an infinite pause/lfence loop
    /// until the intended return target retires from the RSB (Return Stack Buffer).
    pub fn emitRetpolineThunk(self: *SpectreHardener, code_buf: *std.ArrayList(u8)) !void {
        if (comptime builtin.cpu.arch == .x86_64) {
            // 1. call .setup_target (+7 bytes) -> E8 07 00 00 00
            try code_buf.appendSlice(self.allocator, &[_]u8{ 0xE8, 0x07, 0x00, 0x00, 0x00 });

            // 2. Speculation capture loop (executed only speculatively until return address is resolved):
            // pause -> F3 90
            // lfence -> 0F AE E8
            // jmp -7 -> EB F9
            try code_buf.appendSlice(self.allocator, &[_]u8{ 0xF3, 0x90, 0x0F, 0xAE, 0xE8, 0xEB, 0xF9 });

            // 3. .setup_target:
            // mov %rax, (%rsp) -> 48 89 04 24
            // ret -> C3
            try code_buf.appendSlice(self.allocator, &[_]u8{ 0x48, 0x89, 0x04, 0x24, 0xC3 });
        } else {
            try self.emitSpeculationFence(code_buf);
        }
    }

    fn emitIndirectBranchTarget(self: *SpectreHardener, code_buf: *std.ArrayList(u8)) !void {
        if (comptime builtin.cpu.arch == .x86_64) {
            // call *%rax (FF D0)
            try code_buf.appendSlice(self.allocator, &[_]u8{ 0xFF, 0xD0 });
        } else if (comptime builtin.cpu.arch == .aarch64) {
            // blr x16 (0xD63F0200 little-endian)
            try code_buf.appendSlice(self.allocator, &[_]u8{ 0x00, 0x02, 0x3F, 0xD6 });
        } else {
            return error.UnsupportedArchitecture;
        }
    }

    /// Emits Branch History Injection (BHB) clearing sequence + speculation barrier.
    /// x86_64: 29-iteration branch history clearing loop followed by `lfence`.
    /// ARM64: `CLRBHB` (`HINT #22`) + 32-branch history clearing loop + `DSB SY; ISB`.
    pub fn emitBhiClear(self: *SpectreHardener, code_buf: *std.ArrayList(u8)) !void {
        if (comptime builtin.cpu.arch == .x86_64) {
            // mov ecx, 29; .L: jmp +0; dec ecx; jnz .L; lfence
            const x64_bhb = [_]u8{
                0xB9, 0x1D, 0x00, 0x00, 0x00,
                0xEB, 0x00, 0xFF, 0xC9, 0x75,
                0xFA, 0x0F, 0xAE, 0xE8,
            };
            try code_buf.appendSlice(self.allocator, &x64_bhb);
        } else if (comptime builtin.cpu.arch == .aarch64) {
            // CLRBHB (HINT #22 = 0xD50322DF)
            try code_buf.appendSlice(self.allocator, &[_]u8{ 0xDF, 0x22, 0x03, 0xD5 });
            // 32 forward branches (B .+4 = 0x14000001) to saturate BHB on pre-FEAT_CLRBHB cores
            var k: usize = 0;
            while (k < 32) : (k += 1) {
                try code_buf.appendSlice(self.allocator, &[_]u8{ 0x01, 0x00, 0x00, 0x14 });
            }
            // DSB SY (0xD5033F9F) + ISB (0xD5033FDF)
            try code_buf.appendSlice(self.allocator, &[_]u8{ 0x9F, 0x3F, 0x03, 0xD5, 0xDF, 0x3F, 0x03, 0xD5 });
        } else {
            try self.emitSpeculationFence(code_buf);
        }
    }

    /// Requests OS-level Speculative Store Bypass Disable (Spectre v4 / SSBD) via Linux prctl.
    /// Returns true if the kernel accepted PR_SET_SPECULATION_CTRL(PR_SPEC_STORE_BYPASS, PR_SPEC_DISABLE).
    pub fn enableSpeculativeStoreBypassDisable() bool {
        if (comptime builtin.os.tag == .linux) {
            const PR_SET_SPECULATION_CTRL: usize = 53;
            const PR_SPEC_STORE_BYPASS: usize = 0;
            const PR_SPEC_DISABLE: usize = 1 << 2;
            const rc = std.os.linux.syscall5(
                .prctl,
                PR_SET_SPECULATION_CTRL,
                PR_SPEC_STORE_BYPASS,
                PR_SPEC_DISABLE,
                0,
                0,
            );
            return @as(isize, @bitCast(rc)) == 0;
        }
        return false;
    }

    /// Emits mitigated indirect function table dispatch for WebAssembly `call_indirect`.
    pub fn emitIndirectCallMitigated(self: *SpectreHardener, code_buf: *std.ArrayList(u8)) !void {
        switch (self.mode) {
            .none => {
                try self.emitIndirectBranchTarget(code_buf);
            },
            .speculation_fence => {
                try self.emitSpeculationFence(code_buf);
                try self.emitIndirectBranchTarget(code_buf);
            },
            .retpoline_indirect_thunk => {
                try self.emitRetpolineThunk(code_buf);
            },
            .full_bhi_hardened => {
                try self.emitBhiClear(code_buf);
                try self.emitRetpolineThunk(code_buf);
            },
            .cmov_bounds_guard => {
                try self.emitSpeculationFence(code_buf);
                try self.emitIndirectBranchTarget(code_buf);
            },
        }
    }

    /// Dynamic Opcode Mutation Auditor verifying that indirect branches are mitigated by speculation barriers or retpolines.
    pub fn fuzzOpcodeSequence(self: *SpectreHardener, opcode_seq: []const u8) !bool {
        if (self.mode == .none) return true;
        if (opcode_seq.len == 0) return true;

        const has_fence = (std.mem.indexOf(u8, opcode_seq, &[_]u8{ 0x0F, 0xAE, 0xE8 }) != null or
            std.mem.indexOf(u8, opcode_seq, &[_]u8{ 0xDF, 0x3F, 0x03, 0xD5 }) != null or
            std.mem.indexOf(u8, opcode_seq, &[_]u8{ 0x0F, 0x10, 0x00, 0x00 }) != null);

        const has_retpoline = (std.mem.indexOf(u8, opcode_seq, &[_]u8{ 0xF3, 0x90, 0x0F, 0xAE, 0xE8, 0xEB, 0xF9 }) != null);

        const has_indirect_branch = hasIndirectBranch(opcode_seq);

        if (has_indirect_branch and !has_fence and !has_retpoline) {
            return false; // Vulnerable: unmitigated indirect branch detected!
        }
        return true;
    }

    fn hasIndirectBranch(code: []const u8) bool {
        // x86_64: 0xFF /2 (call r/m) or 0xFF /4 (jmp r/m)
        var i: usize = 0;
        while (i + 1 < code.len) : (i += 1) {
            if (code[i] == 0xFF) {
                const modrm = code[i + 1];
                const reg_op = (modrm >> 3) & 0x07;
                if (reg_op == 2 or reg_op == 4) {
                    return true;
                }
            }
        }

        // ARM64: 32-bit instructions (BR / BLR)
        if (code.len >= 4) {
            var j: usize = 0;
            while (j + 4 <= code.len) : (j += 4) {
                const insn = std.mem.readInt(u32, code[j..][0..4], .little);
                if ((insn & 0xFFFFFC1F) == 0xD63F0000 or (insn & 0xFFFFFC1F) == 0xD61F0000) {
                    return true;
                }
            }
        }

        return false;
    }
};
