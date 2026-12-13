const std = @import("std");
const ebpf = @import("../jit/ebpf_codegen.zig");
const capability = @import("preview3/capability.zig");
const firewall_mod = @import("async/firewall.zig");

pub const EbpfEncoder = ebpf.EbpfEncoder;
pub const EbpfInstruction = ebpf.EbpfInstruction;
pub const EbpfVerifier = ebpf.EbpfVerifier;
pub const EbpfNetAttachKind = ebpf.EbpfNetAttachKind;
pub const SocketPolicyAction = ebpf.SocketPolicyAction;
pub const SocketPolicyProtocol = ebpf.SocketPolicyProtocol;
pub const SocketPolicyDirection = ebpf.SocketPolicyDirection;
pub const SocketPolicyRule = ebpf.SocketPolicyRule;

/// Translates WASI Socket policy rules (IPs, masks, L4 ports, protocols) into verified XDP or TC eBPF bytecode.
pub fn translateWasiSocketRulesToEbpf(
    allocator: std.mem.Allocator,
    rules: []const SocketPolicyRule,
    attach_kind: EbpfNetAttachKind,
    default_action: SocketPolicyAction,
) !EbpfEncoder {
    var enc = EbpfEncoder.init(allocator);
    errdefer enc.deinit();

    const data_off: i16 = if (attach_kind == .xdp) 0 else 76;
    const data_end_off: i16 = if (attach_kind == .xdp) 4 else 80;
    const pass_code: i32 = if (attach_kind == .xdp) ebpf.XDP_PASS else ebpf.TC_ACT_OK;
    const drop_code: i32 = if (attach_kind == .xdp) ebpf.XDP_DROP else ebpf.TC_ACT_SHOT;
    const default_code: i32 = if (default_action == .allow) pass_code else drop_code;

    const eth_ipv4_hdr_end: i32 = @intCast(@sizeOf(ebpf.EthHdr) + @sizeOf(ebpf.IpHdr) + 4);
    const be_eth_ipv4: i32 = @bitCast(@as(u32, std.mem.nativeToBig(u16, 0x0800)));

    var default_jumps: std.ArrayList(usize) = .empty;
    defer default_jumps.deinit(allocator);
    var exit_jumps: std.ArrayList(usize) = .empty;
    defer exit_jumps.deinit(allocator);

    // r2 = ctx->data, r3 = ctx->data_end
    try enc.emitLdx32(.r2, .r1, data_off);
    try enc.emitLdx32(.r3, .r1, data_end_off);

    // Bounds check for Eth + IPv4 + 4 bytes L4 ports
    try enc.emitAlu64Reg(ebpf.BPF_ALU_MOV, .r4, .r2);
    try enc.emitAlu64Imm(ebpf.BPF_ALU_ADD, .r4, eth_ipv4_hdr_end);
    try default_jumps.append(allocator, enc.instructions.items.len);
    try enc.emitJmpReg(ebpf.BPF_JMP_JGT, .r4, .r3, 0);

    // Require IPv4 EtherType
    try enc.emitLdx16(.r4, .r2, @intCast(@offsetOf(ebpf.EthHdr, "h_proto")));
    try default_jumps.append(allocator, enc.instructions.items.len);
    try enc.emitJmpImm(ebpf.BPF_JMP_JNE, .r4, be_eth_ipv4, 0);

    for (rules) |rule| {
        var next_rule_jumps: std.ArrayList(usize) = .empty;
        defer next_rule_jumps.deinit(allocator);

        if (rule.protocol != .any) {
            try enc.emitLdx8(.r4, .r2, @intCast(@sizeOf(ebpf.EthHdr) + @offsetOf(ebpf.IpHdr, "protocol")));
            try next_rule_jumps.append(allocator, enc.instructions.items.len);
            try enc.emitJmpImm(ebpf.BPF_JMP_JNE, .r4, @intCast(@backingInt(rule.protocol)), 0);
        } else if (rule.port != null) {
            try enc.emitLdx8(.r4, .r2, @intCast(@sizeOf(ebpf.EthHdr) + @offsetOf(ebpf.IpHdr, "protocol")));
            try enc.emitJmpImm(ebpf.BPF_JMP_JEQ, .r4, 6, 1);
            try next_rule_jumps.append(allocator, enc.instructions.items.len);
            try enc.emitJmpImm(ebpf.BPF_JMP_JNE, .r4, 17, 0);
        }

        if (rule.ipv4_addr) |ip| {
            const ip_off: i16 = if (rule.direction == .ingress_dst)
                @intCast(@sizeOf(ebpf.EthHdr) + @offsetOf(ebpf.IpHdr, "daddr"))
            else
                @intCast(@sizeOf(ebpf.EthHdr) + @offsetOf(ebpf.IpHdr, "saddr"));
            try enc.emitLdx32(.r4, .r2, ip_off);
            const mask_u32: u32 = @bitCast(rule.ipv4_mask);
            const ip_u32: u32 = @bitCast(ip);
            const masked_ip_u32 = ip_u32 & mask_u32;
            if (mask_u32 != 0xFFFF_FFFF) {
                try enc.emitAlu64Imm(ebpf.BPF_ALU_AND, .r4, @bitCast(mask_u32));
            }
            try next_rule_jumps.append(allocator, enc.instructions.items.len);
            try enc.emitJmpImm(ebpf.BPF_JMP_JNE, .r4, @bitCast(masked_ip_u32), 0);
        }

        if (rule.port) |port| {
            const port_off: i16 = if (rule.direction == .ingress_dst)
                @intCast(@sizeOf(ebpf.EthHdr) + @sizeOf(ebpf.IpHdr) + 2)
            else
                @intCast(@sizeOf(ebpf.EthHdr) + @sizeOf(ebpf.IpHdr));
            const be_port: i32 = @bitCast(@as(u32, std.mem.nativeToBig(u16, port)));
            try enc.emitLdx16(.r4, .r2, port_off);
            try next_rule_jumps.append(allocator, enc.instructions.items.len);
            try enc.emitJmpImm(ebpf.BPF_JMP_JNE, .r4, be_port, 0);
        }

        const rule_code: i32 = if (rule.action == .allow) pass_code else drop_code;
        try enc.emitAlu64Imm(ebpf.BPF_ALU_MOV, .r0, rule_code);
        try exit_jumps.append(allocator, enc.instructions.items.len);
        try enc.emitJmpImm(ebpf.BPF_JMP_JA, .r0, 0, 0);

        const next_rule_idx = enc.instructions.items.len;
        for (next_rule_jumps.items) |jmp_idx| {
            enc.instructions.items[jmp_idx].off = @intCast(@as(isize, @intCast(next_rule_idx)) - @as(isize, @intCast(jmp_idx + 1)));
        }
    }

    const default_idx = enc.instructions.items.len;
    for (default_jumps.items) |jmp_idx| {
        enc.instructions.items[jmp_idx].off = @intCast(@as(isize, @intCast(default_idx)) - @as(isize, @intCast(jmp_idx + 1)));
    }
    try enc.emitAlu64Imm(ebpf.BPF_ALU_MOV, .r0, default_code);

    const exit_idx = enc.instructions.items.len;
    for (exit_jumps.items) |jmp_idx| {
        enc.instructions.items[jmp_idx].off = @intCast(@as(isize, @intCast(exit_idx)) - @as(isize, @intCast(jmp_idx + 1)));
    }
    try enc.emitExit();

    try EbpfVerifier.verifyProgram(enc.instructions.items);
    return enc;
}

/// Evaluates verified eBPF XDP/TC instructions in userspace against a raw Ethernet frame.
pub fn evaluateProgramOnPacket(
    instructions: []const EbpfInstruction,
    packet: []const u8,
    attach_kind: EbpfNetAttachKind,
) !i32 {
    try EbpfVerifier.verifyProgram(instructions);

    var ctx_buf: [128]u8 = @splat(0);
    var regs: [11]u64 = @splat(0);
    const pkt_base = @intFromPtr(packet.ptr);
    const pkt_end = pkt_base + packet.len;
    const data_off: usize = if (attach_kind == .xdp) 0 else 76;
    const data_end_off: usize = if (attach_kind == .xdp) 4 else 80;
    std.mem.writeInt(u32, ctx_buf[data_off..][0..4], @truncate(pkt_base), .little);
    std.mem.writeInt(u32, ctx_buf[data_end_off..][0..4], @truncate(pkt_end), .little);
    const addr_hi: u64 = pkt_base & ~@as(u64, 0xFFFF_FFFF);

    var stack: [512]u8 = @splat(0);
    regs[1] = @intFromPtr(&ctx_buf);
    regs[10] = @intFromPtr(&stack) + stack.len;

    var pc: usize = 0;
    var steps: usize = 0;
    while (pc < instructions.len) : (steps += 1) {
        if (steps > 4096) return error.ProgramLoopLimitExceeded;
        const inst = instructions[pc];
        const class = inst.opcode & 0x07;
        switch (class) {
            ebpf.BPF_CLASS_ALU64 => {
                const op = inst.opcode & 0xF0;
                const src_val: u64 = if ((inst.opcode & 0x08) != 0)
                    regs[inst.src_reg]
                else
                    @bitCast(@as(i64, inst.imm));
                regs[inst.dst_reg] = switch (op) {
                    ebpf.BPF_ALU_ADD => regs[inst.dst_reg] +% src_val,
                    ebpf.BPF_ALU_SUB => regs[inst.dst_reg] -% src_val,
                    ebpf.BPF_ALU_MUL => regs[inst.dst_reg] *% src_val,
                    ebpf.BPF_ALU_DIV => if (src_val == 0) 0 else regs[inst.dst_reg] / src_val,
                    ebpf.BPF_ALU_MOD => if (src_val == 0) regs[inst.dst_reg] else regs[inst.dst_reg] % src_val,
                    ebpf.BPF_ALU_OR => regs[inst.dst_reg] | src_val,
                    ebpf.BPF_ALU_AND => regs[inst.dst_reg] & src_val,
                    ebpf.BPF_ALU_LSH => regs[inst.dst_reg] << @truncate(src_val),
                    ebpf.BPF_ALU_RSH => regs[inst.dst_reg] >> @truncate(src_val),
                    ebpf.BPF_ALU_XOR => regs[inst.dst_reg] ^ src_val,
                    ebpf.BPF_ALU_MOV => src_val,
                    else => return error.UnsupportedInstruction,
                };
                pc += 1;
            },
            ebpf.BPF_CLASS_LDX => {
                const addr_raw: u64 = @bitCast(@as(i64, @bitCast(regs[inst.src_reg])) + inst.off);
                const eff_addr: usize = if (regs[inst.src_reg] == regs[1])
                    @intCast(addr_raw)
                else if (addr_raw >= pkt_base and addr_raw <= pkt_end)
                    @intCast(addr_raw)
                else
                    @intCast(addr_hi | (addr_raw & 0xFFFF_FFFF));
                const size_mode = inst.opcode & 0x18;
                regs[inst.dst_reg] = switch (size_mode) {
                    ebpf.BPF_B => @as(*const u8, @ptrFromInt(eff_addr)).*,
                    ebpf.BPF_H => std.mem.readInt(u16, @as(*const [2]u8, @ptrFromInt(eff_addr)), .little),
                    ebpf.BPF_W => blk: {
                        const v = std.mem.readInt(u32, @as(*const [4]u8, @ptrFromInt(eff_addr)), .little);
                        if (regs[inst.src_reg] == regs[1] and (inst.off == @as(i16, @intCast(data_off)) or inst.off == @as(i16, @intCast(data_end_off)))) {
                            break :blk addr_hi | v;
                        }
                        break :blk v;
                    },
                    ebpf.BPF_DW => std.mem.readInt(u64, @as(*const [8]u8, @ptrFromInt(eff_addr)), .little),
                    else => return error.UnsupportedInstruction,
                };
                pc += 1;
            },
            ebpf.BPF_CLASS_JMP => {
                const op = inst.opcode & 0xF0;
                if (op == ebpf.BPF_JMP_EXIT) return @truncate(@as(i64, @bitCast(regs[0])));
                if (op == ebpf.BPF_JMP_JA) {
                    pc = @intCast(@as(isize, @intCast(pc + 1)) + inst.off);
                    continue;
                }
                const lhs = regs[inst.dst_reg];
                const rhs: u64 = if ((inst.opcode & 0x08) != 0)
                    regs[inst.src_reg]
                else
                    @bitCast(@as(i64, inst.imm));
                const take = switch (op) {
                    ebpf.BPF_JMP_JEQ => lhs == rhs,
                    ebpf.BPF_JMP_JNE => lhs != rhs,
                    ebpf.BPF_JMP_JGT => lhs > rhs,
                    ebpf.BPF_JMP_JGE => lhs >= rhs,
                    ebpf.BPF_JMP_JLE => lhs <= rhs,
                    ebpf.BPF_JMP_JSET => (lhs & rhs) != 0,
                    ebpf.BPF_JMP_JSGT => @as(i64, @bitCast(lhs)) > @as(i64, @bitCast(rhs)),
                    ebpf.BPF_JMP_JSGE => @as(i64, @bitCast(lhs)) >= @as(i64, @bitCast(rhs)),
                    else => return error.UnsupportedInstruction,
                };
                pc = if (take) @intCast(@as(isize, @intCast(pc + 1)) + inst.off) else pc + 1;
            },
            else => return error.UnsupportedInstruction,
        }
    }
    return error.MissingExitInstruction;
}

fn parseIpv4Literal(raw: []const u8) ?[4]u8 {
    var octets: [4]u8 = undefined;
    var idx: usize = 0;
    var it = std.mem.splitScalar(u8, raw, '.');
    while (it.next()) |part| {
        if (idx >= 4 or part.len == 0) return null;
        octets[idx] = std.fmt.parseInt(u8, part, 10) catch return null;
        idx += 1;
    }
    if (idx != 4) return null;
    return octets;
}

/// Translates a WASI `WasiCapabilityGuard` (SSRF blocks + port allowlist) into eBPF socket policy rules.
pub fn buildRulesFromCapabilityGuard(
    allocator: std.mem.Allocator,
    guard: capability.WasiCapabilityGuard,
) !struct { rules: []SocketPolicyRule, default_action: SocketPolicyAction } {
    var list: std.ArrayList(SocketPolicyRule) = .empty;
    errdefer list.deinit(allocator);

    if (!guard.allow_network) {
        return .{
            .rules = try list.toOwnedSlice(allocator),
            .default_action = .deny,
        };
    }

    if (guard.prevent_ssrf) {
        if (!guard.allow_loopback) {
            try list.append(allocator, .{ .action = .deny, .ipv4_addr = .{ 127, 0, 0, 0 }, .ipv4_mask = .{ 255, 0, 0, 0 } });
        }
        try list.append(allocator, .{ .action = .deny, .ipv4_addr = .{ 10, 0, 0, 0 }, .ipv4_mask = .{ 255, 0, 0, 0 } });
        try list.append(allocator, .{ .action = .deny, .ipv4_addr = .{ 172, 16, 0, 0 }, .ipv4_mask = .{ 255, 240, 0, 0 } });
        try list.append(allocator, .{ .action = .deny, .ipv4_addr = .{ 192, 168, 0, 0 }, .ipv4_mask = .{ 255, 255, 0, 0 } });
        try list.append(allocator, .{ .action = .deny, .ipv4_addr = .{ 169, 254, 0, 0 }, .ipv4_mask = .{ 255, 255, 0, 0 } });
    }

    if (guard.allowed_ports.len > 0) {
        for (guard.allowed_ports) |port| {
            try list.append(allocator, .{ .action = .allow, .protocol = .tcp, .port = port });
        }
        return .{
            .rules = try list.toOwnedSlice(allocator),
            .default_action = .deny,
        };
    }

    return .{
        .rules = try list.toOwnedSlice(allocator),
        .default_action = .allow,
    };
}

/// Translates an active `async_net.Firewall` into eBPF XDP/TC rules and compiles them.
pub fn compileFirewallToEbpf(
    allocator: std.mem.Allocator,
    fw: *firewall_mod.Firewall,
    attach_kind: EbpfNetAttachKind,
) !EbpfEncoder {
    var rules: std.ArrayList(SocketPolicyRule) = .empty;
    defer rules.deinit(allocator);

    fw.mutex.lock();
    defer fw.mutex.unlock();

    var deny_it = fw.deny_list.keyIterator();
    while (deny_it.next()) |key| {
        if (parseIpv4Literal(key.*)) |ip| {
            try rules.append(allocator, .{
                .action = .deny,
                .protocol = .any,
                .direction = .ingress_dst,
                .ipv4_addr = ip,
            });
        }
    }

    const default_action: SocketPolicyAction = if (fw.config.allowed_ports.len > 0) blk: {
        for (fw.config.allowed_ports) |p| {
            try rules.append(allocator, .{
                .action = .allow,
                .protocol = .tcp,
                .direction = .ingress_dst,
                .port = p,
            });
        }
        break :blk .deny;
    } else .allow;

    return try translateWasiSocketRulesToEbpf(allocator, rules.items, attach_kind, default_action);
}
