const std = @import("std");
const builtin = @import("builtin");

/// eBPF Register Definitions (r0 - r10)
pub const EbpfReg = enum(u4) {
    r0 = 0, // Return value
    r1 = 1, // Arg 1 / Context pointer (xdp_md / sk_buff)
    r2 = 2, // Arg 2
    r3 = 3, // Arg 3
    r4 = 4, // Arg 4
    r5 = 5, // Arg 5
    r6 = 6, // Callee-saved
    r7 = 7, // Callee-saved
    r8 = 8, // Callee-saved
    r9 = 9, // Callee-saved
    r10 = 10, // Read-only Frame Pointer (stack top)
};

/// eBPF 64-bit Raw Instruction Encoding (8 bytes)
pub const EbpfInstruction = packed struct {
    opcode: u8,
    dst_reg: u4,
    src_reg: u4,
    off: i16,
    imm: i32,
};

/// eBPF Instruction Classes & Modes
pub const BPF_CLASS_LD: u8 = 0x00;
pub const BPF_CLASS_LDX: u8 = 0x01;
pub const BPF_CLASS_ST: u8 = 0x02;
pub const BPF_CLASS_STX: u8 = 0x03;
pub const BPF_CLASS_ALU: u8 = 0x04;
pub const BPF_CLASS_JMP: u8 = 0x05;
pub const BPF_CLASS_JMP32: u8 = 0x06;
pub const BPF_CLASS_ALU64: u8 = 0x07;

pub const BPF_ALU_ADD: u8 = 0x00;
pub const BPF_ALU_SUB: u8 = 0x10;
pub const BPF_ALU_MUL: u8 = 0x20;
pub const BPF_ALU_DIV: u8 = 0x30;
pub const BPF_ALU_OR: u8 = 0x40;
pub const BPF_ALU_AND: u8 = 0x50;
pub const BPF_ALU_LSH: u8 = 0x60;
pub const BPF_ALU_RSH: u8 = 0x70;
pub const BPF_ALU_XOR: u8 = 0xa0;
pub const BPF_ALU_MOV: u8 = 0xb0;
pub const BPF_ALU_MOD: u8 = 0x90;

pub const BPF_MEM: u8 = 0x60;
pub const BPF_W: u8 = 0x00;
pub const BPF_H: u8 = 0x08;
pub const BPF_B: u8 = 0x10;
pub const BPF_DW: u8 = 0x18;
pub const BPF_JMP_K: u8 = 0x00;
pub const BPF_JMP_X: u8 = 0x08;

pub const BPF_JMP_JA: u8 = 0x00;
pub const BPF_JMP_JEQ: u8 = 0x10;
pub const BPF_JMP_JGT: u8 = 0x20;
pub const BPF_JMP_JGE: u8 = 0x30;
pub const BPF_JMP_JSET: u8 = 0x40;
pub const BPF_JMP_JNE: u8 = 0x50;
pub const BPF_JMP_JSGT: u8 = 0x60;
pub const BPF_JMP_JSGE: u8 = 0x70;
pub const BPF_JMP_JCALL: u8 = 0x80;
pub const BPF_JMP_EXIT: u8 = 0x90;
pub const BPF_JMP_JLE: u8 = 0xb0;

/// Standard eBPF Kernel Helper Function IDs
pub const BPF_FUNC_unspec: i32 = 0;
pub const BPF_FUNC_map_lookup_elem: i32 = 1;
pub const BPF_FUNC_map_update_elem: i32 = 2;
pub const BPF_FUNC_map_delete_elem: i32 = 3;
pub const BPF_FUNC_probe_read: i32 = 4;
pub const BPF_FUNC_ktime_get_ns: i32 = 5;
pub const BPF_FUNC_trace_printk: i32 = 6;
pub const BPF_FUNC_get_prandom_u32: i32 = 7;
pub const BPF_FUNC_xdp_adjust_head: i32 = 44;
pub const BPF_FUNC_ringbuf_output: i32 = 130;

/// eBPF Map Types
pub const BPF_MAP_TYPE_UNSPEC: u32 = 0;
pub const BPF_MAP_TYPE_HASH: u32 = 1;
pub const BPF_MAP_TYPE_ARRAY: u32 = 2;
pub const BPF_MAP_TYPE_PROG_ARRAY: u32 = 3;
pub const BPF_MAP_TYPE_PERCPU_HASH: u32 = 4;
pub const BPF_MAP_TYPE_PERCPU_ARRAY: u32 = 5;
pub const BPF_MAP_TYPE_RINGBUF: u32 = 27;

/// XDP and TC Program Action Codes
pub const XDP_ABORTED: i32 = 0;
pub const XDP_DROP: i32 = 1;
pub const XDP_PASS: i32 = 2;
pub const XDP_TX: i32 = 3;
pub const XDP_REDIRECT: i32 = 4;

pub const TC_ACT_OK: i32 = 0;
pub const TC_ACT_SHOT: i32 = 2;

pub const BPF_MAP_CREATE: i32 = 0;
pub const BPF_PROG_LOAD: i32 = 5;
pub const BPF_PROG_TYPE_SCHED_CLS: u32 = 3;
pub const BPF_PROG_TYPE_XDP: u32 = 6;

pub const EbpfNetAttachKind = enum {
    xdp,
    tc_cls_act,
};

pub const SocketPolicyAction = enum {
    allow,
    deny,
};

pub const SocketPolicyProtocol = enum(u8) {
    any = 0,
    tcp = 6,
    udp = 17,
};

pub const SocketPolicyDirection = enum {
    ingress_dst,
    egress_src,
};

pub const SocketPolicyRule = struct {
    action: SocketPolicyAction = .deny,
    protocol: SocketPolicyProtocol = .any,
    direction: SocketPolicyDirection = .ingress_dst,
    ipv4_addr: ?[4]u8 = null,
    ipv4_mask: [4]u8 = .{ 255, 255, 255, 255 },
    port: ?u16 = null,
};

/// eBPF Map Definition Descriptor
pub const EbpfMapDef = struct {
    map_type: u32,
    key_size: u32,
    value_size: u32,
    max_entries: u32,
    map_flags: u32 = 0,
};

/// Ethernet Header Representation for XDP Filtering
pub const EthHdr = extern struct {
    h_dest: [6]u8,
    h_source: [6]u8,
    h_proto: u16, // Ethernet protocol (0x0800 for IPv4)
};

/// IPv4 Header Representation for XDP Filtering
pub const IpHdr = extern struct {
    ihl_version: u8,
    tos: u8,
    tot_len: u16,
    id: u16,
    frag_off: u16,
    ttl: u8,
    protocol: u8, // IP protocol (6 for TCP, 17 for UDP)
    check: u16,
    saddr: u32,
    daddr: u32,
};

/// eBPF Native Instruction Assembler & Codegen (`src/jit/ebpf_codegen.zig`)
pub const EbpfEncoder = struct {
    instructions: std.ArrayList(EbpfInstruction) = .empty,
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator) EbpfEncoder {
        return .{
            .instructions = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *EbpfEncoder) void {
        self.instructions.deinit(self.allocator);
    }

    pub fn emit(self: *EbpfEncoder, opcode: u8, dst: EbpfReg, src: EbpfReg, off: i16, imm: i32) !void {
        const inst = EbpfInstruction{
            .opcode = opcode,
            .dst_reg = @backingInt(dst),
            .src_reg = @backingInt(src),
            .off = off,
            .imm = imm,
        };
        try self.instructions.append(self.allocator, inst);
    }

    pub fn emitAlu64Imm(self: *EbpfEncoder, alu_op: u8, dst: EbpfReg, imm: i32) !void {
        try self.emit(BPF_CLASS_ALU64 | alu_op | 0x00, dst, .r0, 0, imm);
    }

    pub fn emitAlu64Reg(self: *EbpfEncoder, alu_op: u8, dst: EbpfReg, src: EbpfReg) !void {
        try self.emit(BPF_CLASS_ALU64 | alu_op | 0x08, dst, src, 0, 0);
    }

    pub fn emitJmpImm(self: *EbpfEncoder, jmp_op: u8, dst: EbpfReg, imm: i32, off: i16) !void {
        try self.emit(BPF_CLASS_JMP | jmp_op | BPF_JMP_K, dst, .r0, off, imm);
    }

    pub fn emitJmpReg(self: *EbpfEncoder, jmp_op: u8, dst: EbpfReg, src: EbpfReg, off: i16) !void {
        try self.emit(BPF_CLASS_JMP | jmp_op | BPF_JMP_X, dst, src, off, 0);
    }

    pub fn emitLdx(self: *EbpfEncoder, dst: EbpfReg, src: EbpfReg, off: i16) !void {
        try self.emit(BPF_CLASS_LDX | BPF_MEM | BPF_DW, dst, src, off, 0);
    }

    pub fn emitLdx32(self: *EbpfEncoder, dst: EbpfReg, src: EbpfReg, off: i16) !void {
        try self.emit(BPF_CLASS_LDX | BPF_MEM | BPF_W, dst, src, off, 0);
    }

    pub fn emitLdx16(self: *EbpfEncoder, dst: EbpfReg, src: EbpfReg, off: i16) !void {
        try self.emit(BPF_CLASS_LDX | BPF_MEM | BPF_H, dst, src, off, 0);
    }

    pub fn emitLdx8(self: *EbpfEncoder, dst: EbpfReg, src: EbpfReg, off: i16) !void {
        try self.emit(BPF_CLASS_LDX | BPF_MEM | BPF_B, dst, src, off, 0);
    }

    pub fn emitStx(self: *EbpfEncoder, dst: EbpfReg, src: EbpfReg, off: i16) !void {
        try self.emit(BPF_CLASS_STX | BPF_MEM | BPF_DW, dst, src, off, 0);
    }

    pub fn emitCall(self: *EbpfEncoder, helper_id: i32) !void {
        try self.emit(BPF_CLASS_JMP | BPF_JMP_JCALL, .r0, .r0, 0, helper_id);
    }

    pub fn emitExit(self: *EbpfEncoder) !void {
        try self.emit(BPF_CLASS_JMP | BPF_JMP_EXIT, .r0, .r0, 0, 0);
    }

    pub fn getBytecode(self: *EbpfEncoder) []const u8 {
        return std.mem.sliceAsBytes(self.instructions.items);
    }
};

/// AF_XDP Zero-Copy Socket Processing Adapter.
///
/// Bench & Hardware Validation Status:
/// Live kernel `AF_XDP` zero-copy NIC socket attachment has not been validated against privileged
/// physical kernel/NIC hardware on the current testbench (x86_64 host with `avx2` + `fma`).
/// On Linux, `init` first attempts `socket(AF_XDP, SOCK_RAW, 0)` + `setsockopt(SOL_XDP, XDP_UMEM_REG)`
/// per `<linux/if_xdp.h>`, falling back to a userspace UMEM buffer on `EPERM`/unsupported kernels.
pub const AfXdpAdapter = struct {
    pub const AF_XDP: u32 = 44;
    pub const SOCK_RAW: u32 = 3;
    pub const SOL_XDP: u32 = 283;
    pub const XDP_MMAP_OFFSETS: u32 = 1;
    pub const XDP_RX_RING: u32 = 2;
    pub const XDP_TX_RING: u32 = 3;
    pub const XDP_UMEM_REG: u32 = 4;
    pub const XDP_UMEM_FILL_RING: u32 = 5;
    pub const XDP_UMEM_COMPLETION_RING: u32 = 6;

    pub const XDP_SHARED_UMEM: u16 = 1 << 0;
    pub const XDP_COPY: u16 = 1 << 1;
    pub const XDP_ZEROCOPY: u16 = 1 << 2;
    pub const XDP_USE_NEED_WAKEUP: u16 = 1 << 3;

    pub const XdpUmemReg = extern struct {
        addr: u64,
        len: u64,
        chunk_size: u32,
        headroom: u32,
        flags: u32,
        tx_metadata_len: u32,
    };

    pub const SockaddrXdp = extern struct {
        sxdp_family: u16,
        sxdp_flags: u16,
        sxdp_ifindex: u32,
        sxdp_queue_id: u32,
        sxdp_shared_umem_fd: u32,
    };

    umem_area: []align(4096) u8,
    frame_size: usize = 4096,
    frame_count: usize,
    xdp_fd: i32 = -1,
    kernel_umem_registered: bool = false,
    mmap_backed: bool = false,
    bound_ifindex: ?u32 = null,
    bound_queue_id: u32 = 0,
    last_kernel_error: ?anyerror = null,

    pub fn init(allocator: std.mem.Allocator, frame_count: usize) !AfXdpAdapter {
        const total_size = try std.math.mul(usize, frame_count, 4096);
        if (total_size == 0) return error.InvalidUmemSize;
        var kernel_err: ?anyerror = if (comptime builtin.os.tag == .linux) null else error.KernelOffloadUnsupportedPlatform;

        if (comptime builtin.os.tag == .linux) {
            const fd_rc = std.os.linux.syscall3(.socket, AF_XDP, SOCK_RAW, 0);
            const fd_errno = std.os.linux.errno(fd_rc);
            if (fd_errno == .SUCCESS) {
                const xdp_fd: i32 = @intCast(fd_rc);
                const page_mem = std.posix.mmap(
                    null,
                    total_size,
                    std.posix.PROT{ .READ = true, .WRITE = true },
                    std.posix.MAP{ .TYPE = .PRIVATE, .ANONYMOUS = true },
                    -1,
                    0,
                ) catch null;
                if (page_mem) |pm| {
                    var reg = XdpUmemReg{
                        .addr = @intFromPtr(pm.ptr),
                        .len = total_size,
                        .chunk_size = 4096,
                        .headroom = 0,
                        .flags = 0,
                        .tx_metadata_len = 0,
                    };
                    const sock_rc = std.os.linux.syscall5(
                        .setsockopt,
                        @as(usize, @bitCast(@as(isize, xdp_fd))),
                        SOL_XDP,
                        XDP_UMEM_REG,
                        @intFromPtr(&reg),
                        @sizeOf(XdpUmemReg),
                    );
                    const sock_errno = std.os.linux.errno(sock_rc);
                    if (sock_errno == .SUCCESS) {
                        return .{
                            .umem_area = @alignCast(pm),
                            .frame_size = 4096,
                            .frame_count = frame_count,
                            .xdp_fd = xdp_fd,
                            .kernel_umem_registered = true,
                            .mmap_backed = true,
                            .last_kernel_error = null,
                        };
                    }
                    kernel_err = if (sock_errno == .PERM or sock_errno == .ACCES) error.BpfPermissionDenied else error.AfXdpUmemRegisterFailed;
                    std.posix.munmap(@alignCast(pm));
                } else {
                    kernel_err = error.OutOfMemory;
                }
                _ = std.os.linux.syscall1(.close, @as(usize, @bitCast(@as(isize, xdp_fd))));
            } else {
                kernel_err = if (fd_errno == .PERM or fd_errno == .ACCES) error.BpfPermissionDenied else error.AfXdpSocketUnsupported;
            }
        }
        const mem = try allocator.alignedAlloc(u8, comptime std.mem.Alignment.fromByteUnits(4096), total_size);
        @memset(mem, 0);
        return .{
            .umem_area = mem,
            .frame_size = 4096,
            .frame_count = frame_count,
            .last_kernel_error = kernel_err,
        };
    }

    pub fn bindSocket(self: *AfXdpAdapter, ifindex: u32, queue_id: u32, flags: u16) !void {
        if (comptime builtin.os.tag != .linux) return error.KernelOffloadUnsupportedPlatform;
        if (self.xdp_fd < 0 or !self.kernel_umem_registered) return error.AfXdpNotKernelBacked;

        var sxdp = SockaddrXdp{
            .sxdp_family = @intCast(AF_XDP),
            .sxdp_flags = flags,
            .sxdp_ifindex = ifindex,
            .sxdp_queue_id = queue_id,
            .sxdp_shared_umem_fd = 0,
        };
        const rc = std.os.linux.syscall3(
            .bind,
            @as(usize, @bitCast(@as(isize, self.xdp_fd))),
            @intFromPtr(&sxdp),
            @sizeOf(SockaddrXdp),
        );
        const err = std.os.linux.errno(rc);
        if (err != .SUCCESS) {
            return if (err == .PERM or err == .ACCES) error.BpfPermissionDenied else error.AfXdpBindFailed;
        }
        self.bound_ifindex = ifindex;
        self.bound_queue_id = queue_id;
    }

    pub fn deinit(self: *AfXdpAdapter, allocator: std.mem.Allocator) void {
        if (comptime builtin.os.tag == .linux) {
            if (self.xdp_fd >= 0) {
                _ = std.os.linux.syscall1(.close, @as(usize, @bitCast(@as(isize, self.xdp_fd))));
                self.xdp_fd = -1;
            }
            if (self.mmap_backed) {
                std.posix.munmap(self.umem_area);
                return;
            }
        }
        allocator.free(self.umem_area);
    }

    pub fn getFramePointer(self: AfXdpAdapter, index: usize) ?[*]u8 {
        if (index >= self.frame_count) return null;
        return self.umem_area.ptr + (index * self.frame_size);
    }
};

/// Kernel eBPF Static Safety Verifier Simulation
pub const EbpfVerifier = struct {
    pub fn verifyProgram(instructions: []const EbpfInstruction) !void {
        if (instructions.len == 0) return error.EmptyProgram;
        if (instructions.len > 4096) return error.ProgramTooLarge;

        var has_exit = false;
        var initialized_regs: u11 = (1 << 1) | (1 << 10);

        for (instructions, 0..) |inst, idx| {
            if (inst.dst_reg >= 11 or inst.src_reg >= 11) {
                return error.InvalidRegister;
            }

            const class = inst.opcode & 0x07;
            if (inst.dst_reg == 10 and (class == BPF_CLASS_ALU or class == BPF_CLASS_ALU64 or class == BPF_CLASS_LDX or class == BPF_CLASS_LD)) {
                return error.ReadOnlyFramePointer;
            }

            if (inst.dst_reg == 10 or inst.src_reg == 10) {
                if (inst.off < -512 or inst.off > 0) {
                    return error.StackOutOfBounds;
                }
            }

            if (class == BPF_CLASS_ALU or class == BPF_CLASS_ALU64) {
                const alu_op = inst.opcode & 0xF0;
                const src_kind = inst.opcode & 0x08;
                if ((alu_op == BPF_ALU_DIV or alu_op == BPF_ALU_MOD) and src_kind == 0 and inst.imm == 0) {
                    return error.DivisionByZero;
                }
                if (src_kind == 0x08 and (initialized_regs & (@as(u11, 1) << @intCast(inst.src_reg))) == 0) {
                    return error.UninitializedRegister;
                }
            }

            if (class == BPF_CLASS_LDX or class == BPF_CLASS_STX) {
                if ((initialized_regs & (@as(u11, 1) << @intCast(inst.src_reg))) == 0) {
                    return error.UninitializedRegister;
                }
            }

            if (class == BPF_CLASS_JMP or class == BPF_CLASS_JMP32) {
                const op = inst.opcode & 0xF0;
                if (op == BPF_JMP_EXIT) {
                    has_exit = true;
                } else if (op != BPF_JMP_JCALL) {
                    const src_kind = inst.opcode & 0x08;
                    if (op != BPF_JMP_JA and (initialized_regs & (@as(u11, 1) << @intCast(inst.dst_reg))) == 0) {
                        return error.UninitializedRegister;
                    }
                    if (src_kind == BPF_JMP_X and (initialized_regs & (@as(u11, 1) << @intCast(inst.src_reg))) == 0) {
                        return error.UninitializedRegister;
                    }
                    const target = @as(isize, @intCast(idx + 1)) + inst.off;
                    if (target < 0 or target >= @as(isize, @intCast(instructions.len))) {
                        return error.InvalidJumpTarget;
                    }
                }
            }

            if (inst.dst_reg != 10) {
                initialized_regs |= (@as(u11, 1) << @intCast(inst.dst_reg));
            }
        }

        if (!has_exit) return error.MissingExitInstruction;
    }
};

/// Kernel Firewall & Packet Filter Offloader
pub const KernelFirewallOffloader = struct {
    pub fn compileXdpFilter(allocator: std.mem.Allocator, blocked_port: u16) !EbpfEncoder {
        var enc = EbpfEncoder.init(allocator);
        errdefer enc.deinit();

        const eth_ipv4_hdr_end: i32 = @intCast(@sizeOf(EthHdr) + @sizeOf(IpHdr) + 4);
        const be_eth_ipv4: i32 = @intCast(std.mem.nativeToBig(u16, 0x0800));
        const be_blocked_port: i32 = @intCast(std.mem.nativeToBig(u16, blocked_port));

        // 0..1: r2 = ctx->data, r3 = ctx->data_end
        try enc.emitLdx32(.r2, .r1, 0);
        try enc.emitLdx32(.r3, .r1, 4);

        // 2..4: if (r2 + 38 > r3) goto pass (idx 14)
        try enc.emitAlu64Reg(BPF_ALU_MOV, .r4, .r2);
        try enc.emitAlu64Imm(BPF_ALU_ADD, .r4, eth_ipv4_hdr_end);
        try enc.emitJmpReg(BPF_JMP_JGT, .r4, .r3, 9);

        // 5..6: check EtherType == IPv4, else goto pass (idx 14)
        try enc.emitLdx16(.r4, .r2, @intCast(@offsetOf(EthHdr, "h_proto")));
        try enc.emitJmpImm(BPF_JMP_JNE, .r4, be_eth_ipv4, 7);

        // 7..9: check IP protocol == TCP (6) or UDP (17), else goto pass (idx 14)
        try enc.emitLdx8(.r4, .r2, @intCast(@sizeOf(EthHdr) + @offsetOf(IpHdr, "protocol")));
        try enc.emitJmpImm(BPF_JMP_JEQ, .r4, 6, 1);
        try enc.emitJmpImm(BPF_JMP_JNE, .r4, 17, 4);

        // 10..15: load TCP/UDP dest port (+2 into L4 header), drop on match
        try enc.emitLdx16(.r4, .r2, @intCast(@sizeOf(EthHdr) + @sizeOf(IpHdr) + 2));
        try enc.emitJmpImm(BPF_JMP_JNE, .r4, be_blocked_port, 2);
        try enc.emitAlu64Imm(BPF_ALU_MOV, .r0, XDP_DROP);
        try enc.emitJmpImm(BPF_JMP_JA, .r0, 0, 1);
        try enc.emitAlu64Imm(BPF_ALU_MOV, .r0, XDP_PASS); // idx 14
        try enc.emitExit(); // idx 15
        return enc;
    }

    pub const translateWasiSocketRulesToEbpf = @import("../wasi/ebpf_bridge.zig").translateWasiSocketRulesToEbpf;
    pub const evaluateProgramOnPacket = @import("../wasi/ebpf_bridge.zig").evaluateProgramOnPacket;

    /// Invokes the native Linux kernel `sys_bpf` syscall (BPF_PROG_LOAD / 5)
    /// to load the compiled XDP or TC eBPF filter directly into kernel space.
    ///
    /// Mandatory static verification runs via `EbpfVerifier.verifyProgram` BEFORE any syscall
    /// or platform check, rejecting unsafe bytecode before touching the kernel.
    pub fn loadProgramToLinuxKernel(encoder: *const EbpfEncoder) !i32 {
        return loadProgramWithType(encoder, BPF_PROG_TYPE_XDP);
    }

    pub fn loadProgramWithType(encoder: *const EbpfEncoder, prog_type: u32) !i32 {
        try EbpfVerifier.verifyProgram(encoder.instructions.items);

        if (comptime builtin.os.tag != .linux) {
            return error.KernelOffloadUnsupportedPlatform;
        }

        const BpfProgAttr = extern struct {
            prog_type: u32,
            insn_cnt: u32,
            insns: u64,
            license: u64,
            log_level: u32,
            log_size: u32,
            log_buf: u64,
            kern_version: u32,
            prog_flags: u32 = 0,
        };

        const license_str = "GPL\x00";
        var attr = BpfProgAttr{
            .prog_type = prog_type,
            .insn_cnt = @intCast(encoder.instructions.items.len),
            .insns = @intFromPtr(encoder.instructions.items.ptr),
            .license = @intFromPtr(license_str.ptr),
            .log_level = 0,
            .log_size = 0,
            .log_buf = 0,
            .kern_version = 0,
        };

        const sys_bpf_nr: usize = if (comptime builtin.cpu.arch == .x86_64) 321 else 280;
        const ret = std.os.linux.syscall3(
            @fromBackingInt(@intCast(sys_bpf_nr)),
            @intCast(BPF_PROG_LOAD),
            @intFromPtr(&attr),
            @sizeOf(BpfProgAttr),
        );

        const err_code = std.os.linux.errno(ret);
        if (err_code != .SUCCESS) {
            if (err_code == .PERM or err_code == .ACCES) return error.BpfPermissionDenied;
            return error.KernelBpfLoadFailed;
        }

        return @intCast(ret);
    }
};

/// eBPF RingBuffer Performance Monitoring & Metrics
///
/// On Linux with `CAP_BPF`/`CAP_SYS_ADMIN`, allocates a real kernel `BPF_MAP_TYPE_RINGBUF`
/// via `SYS_bpf(BPF_MAP_CREATE)` + `mmap`. When privileges are missing, `initKernel` returns
/// `error.BpfPermissionDenied` explicitly without faking success, while `init` records the
/// kernel diagnostic and falls back cleanly to a userspace atomic ring buffer.
pub const EbpfRingBuffer = struct {
    const BpfMapCreateAttr = extern struct {
        map_type: u32,
        key_size: u32,
        value_size: u32,
        max_entries: u32,
        map_flags: u32 = 0,
    };

    buffer: []u8,
    head: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    tail: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    map_fd: i32 = -1,
    kernel_backed: bool = false,
    consumer_mmap: ?[]align(4096) u8 = null,
    data_mmap: ?[]align(4096) const u8 = null,
    last_kernel_error: ?anyerror = null,
    diagnostic: []const u8 = "userspace",

    pub fn initKernel(capacity: usize) !EbpfRingBuffer {
        if (comptime builtin.os.tag != .linux) {
            return error.KernelOffloadUnsupportedPlatform;
        }
        if (capacity < 4096 or !std.math.isPowerOfTwo(capacity) or capacity > std.math.maxInt(u32)) {
            return error.InvalidRingBufferCapacity;
        }

        var attr = BpfMapCreateAttr{
            .map_type = BPF_MAP_TYPE_RINGBUF,
            .key_size = 0,
            .value_size = 0,
            .max_entries = @intCast(capacity),
            .map_flags = 0,
        };
        const sys_bpf_nr: usize = if (comptime builtin.cpu.arch == .x86_64) 321 else 280;
        const ret = std.os.linux.syscall3(
            @fromBackingInt(@intCast(sys_bpf_nr)),
            @intCast(BPF_MAP_CREATE),
            @intFromPtr(&attr),
            @sizeOf(BpfMapCreateAttr),
        );
        const err_code = std.os.linux.errno(ret);
        if (err_code != .SUCCESS) {
            if (err_code == .PERM or err_code == .ACCES) return error.BpfPermissionDenied;
            return error.KernelBpfMapCreateFailed;
        }
        const fd: i32 = @intCast(ret);
        errdefer _ = std.os.linux.syscall1(.close, @as(usize, @bitCast(@as(isize, fd))));

        const page_sz: usize = 4096;
        const consumer = std.posix.mmap(
            null,
            page_sz,
            .{ .READ = true, .WRITE = true },
            .{ .TYPE = .SHARED },
            fd,
            0,
        ) catch return error.KernelBpfMapMmapFailed;
        errdefer std.posix.munmap(@alignCast(consumer));

        const data_len = page_sz + 2 * capacity;
        const data_map = std.posix.mmap(
            null,
            data_len,
            .{ .READ = true },
            .{ .TYPE = .SHARED },
            fd,
            @intCast(page_sz),
        ) catch return error.KernelBpfMapMmapFailed;

        return .{
            .buffer = consumer,
            .map_fd = fd,
            .kernel_backed = true,
            .consumer_mmap = @alignCast(consumer),
            .data_mmap = @alignCast(data_map),
            .last_kernel_error = null,
            .diagnostic = "kernel_bpf_ringbuf_mmap",
        };
    }

    pub fn init(allocator: std.mem.Allocator, capacity: usize) !EbpfRingBuffer {
        var kernel_err: ?anyerror = null;
        if (capacity >= 4096 and std.math.isPowerOfTwo(capacity)) {
            if (initKernel(capacity)) |kb| {
                return kb;
            } else |err| {
                kernel_err = err;
            }
        } else if (comptime builtin.os.tag != .linux) {
            kernel_err = error.KernelOffloadUnsupportedPlatform;
        } else {
            kernel_err = error.InvalidRingBufferCapacity;
        }

        const mem = try allocator.alloc(u8, capacity);
        const diag: []const u8 = if (kernel_err) |ke| (if (ke == error.BpfPermissionDenied)
            "fallback_userspace: CAP_BPF/CAP_SYS_ADMIN denied"
        else if (ke == error.KernelOffloadUnsupportedPlatform)
            "fallback_userspace: non-Linux host"
        else
            "fallback_userspace: kernel ringbuf unavailable") else "fallback_userspace: kernel ringbuf unavailable";

        return .{
            .buffer = mem,
            .map_fd = -1,
            .kernel_backed = false,
            .last_kernel_error = kernel_err,
            .diagnostic = diag,
        };
    }

    pub fn deinit(self: *EbpfRingBuffer, allocator: std.mem.Allocator) void {
        if (comptime builtin.os.tag == .linux) {
            if (self.kernel_backed) {
                if (self.data_mmap) |dm| {
                    std.posix.munmap(dm);
                }
                if (self.consumer_mmap) |cm| {
                    std.posix.munmap(cm);
                }
                if (self.map_fd >= 0) {
                    _ = std.os.linux.syscall1(.close, @as(usize, @bitCast(@as(isize, self.map_fd))));
                    self.map_fd = -1;
                }
                return;
            }
        }
        allocator.free(self.buffer);
    }

    pub fn pushMetric(self: *EbpfRingBuffer, data: []const u8) bool {
        if (self.kernel_backed) return false;
        while (true) {
            const h = self.head.load(.acquire);
            const next = std.math.add(usize, h, data.len) catch return false;
            if (next > self.buffer.len) return false;
            if (self.head.cmpxchgWeak(h, next, .acq_rel, .acquire) == null) {
                @memcpy(self.buffer[h..next], data);
                return true;
            }
        }
    }
};

test "EbpfVerifier rejects unsafe program inside loadProgramToLinuxKernel" {
    const allocator = std.testing.allocator;
    var bad_enc = EbpfEncoder.init(allocator);
    defer bad_enc.deinit();
    try bad_enc.emitAlu64Imm(BPF_ALU_DIV, .r0, 0);
    try bad_enc.emitExit();

    try std.testing.expectError(error.DivisionByZero, KernelFirewallOffloader.loadProgramToLinuxKernel(&bad_enc));

    var no_exit_enc = EbpfEncoder.init(allocator);
    defer no_exit_enc.deinit();
    try no_exit_enc.emitAlu64Imm(BPF_ALU_MOV, .r0, XDP_PASS);
    try std.testing.expectError(error.MissingExitInstruction, KernelFirewallOffloader.loadProgramToLinuxKernel(&no_exit_enc));
}
