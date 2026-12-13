//! x86_64 TSan instrumentation for a memory access: emits the
//! shadow-check call sequence around the access address staged
//! in `index_reg`. Extracted from memory.zig (section 8 file
//! split); the sequence itself is unchanged.

const builtin = @import("builtin");
const jit = @import("../../jit_impl.zig");
const ArrayList = jit.ArrayList;
const IrInstr = jit.IrInstr;

const scalar = @import("scalar.zig");
const X64Reg = scalar.X64Reg;
const MachInstr = scalar.MachInstr;

pub fn emitTsanCheckX64(
    output: *ArrayList(MachInstr),
    instr: IrInstr,
    index_reg: u8,
    is_load: bool,
    tsan_op_size: u32,
    func_idx: u32,
    offset: u64,
    offset_rcx: i32,
) !void {
    const is_win = (builtin.os.tag == .windows);
    const arg1 = if (is_win) @backingInt(X64Reg.rcx) else @backingInt(X64Reg.rdi);
    const arg2 = if (is_win) @backingInt(X64Reg.rdx) else @backingInt(X64Reg.rsi);
    const arg3 = if (is_win) @backingInt(X64Reg.r8) else @backingInt(X64Reg.rdx);

    try output.append(.{ .kind = .push_reg, .rd = @backingInt(X64Reg.rax) });
    try output.append(.{ .kind = .push_reg, .rd = @backingInt(X64Reg.rcx) });
    try output.append(.{ .kind = .push_reg, .rd = @backingInt(X64Reg.rdx) });
    try output.append(.{ .kind = .push_reg, .rd = @backingInt(X64Reg.rsi) });
    try output.append(.{ .kind = .push_reg, .rd = @backingInt(X64Reg.rdi) });
    try output.append(.{ .kind = .push_reg, .rd = @backingInt(X64Reg.r8) });
    try output.append(.{ .kind = .push_reg, .rd = @backingInt(X64Reg.r9) });
    try output.append(.{ .kind = .push_reg, .rd = @backingInt(X64Reg.r10) });
    try output.append(.{ .kind = .push_reg, .rd = @backingInt(X64Reg.r11) });

    if (is_win) {
        try output.append(.{
            .kind = .sub_imm,
            .rd = @backingInt(X64Reg.rsp),
            .imm = 40,
            .op_size = 64,
        });
    } else {
        try output.append(.{
            .kind = .sub_imm,
            .rd = @backingInt(X64Reg.rsp),
            .imm = 8,
            .op_size = 64,
        });
    }

    // Move index_reg into arg2 BEFORE overwriting arg1 (avoids clobber when index_reg == arg1)
    try output.append(.{
        .kind = .mov_reg,
        .rd = arg2,
        .rn = index_reg,
        .op_size = 64,
    });
    if (offset > 0) {
        try output.append(.{
            .kind = .add_imm,
            .rd = arg2,
            .imm = @bitCast(@as(i64, @bitCast(offset))),
            .op_size = 64,
        });
    }

    try output.append(.{
        .kind = .load_mem,
        .rd = arg1,
        .rn = @backingInt(X64Reg.rbp),
        .mem_offset = offset_rcx,
        .op_size = 64,
    });

    const is_write_bit = if (is_load) @as(u64, 0) else @as(u64, 1) << 8;
    const pc_field = @as(u64, instr.wasm_pc & 0x7FFFFF) << 9;
    const mem_field = @as(u64, instr.mem_idx & 0xFF) << 56;
    const meta_val: u64 = mem_field | (@as(u64, func_idx & 0xFFFFFF) << 32) | pc_field | is_write_bit | tsan_op_size;
    try output.append(.{
        .kind = .mov_imm64,
        .rd = arg3,
        .imm = @bitCast(meta_val),
        .op_size = 64,
    });

    try output.append(.{
        .kind = .mov_imm64,
        .rd = @backingInt(X64Reg.r11),
        .imm = @bitCast(@as(u64, @intFromPtr(&jit.jit_tsan_check_access))),
        .op_size = 64,
    });
    try output.append(.{
        .kind = .call_indirect_reg,
        .rn = @backingInt(X64Reg.r11),
    });

    if (is_win) {
        try output.append(.{
            .kind = .add_imm,
            .rd = @backingInt(X64Reg.rsp),
            .imm = 40,
            .op_size = 64,
        });
    } else {
        try output.append(.{
            .kind = .add_imm,
            .rd = @backingInt(X64Reg.rsp),
            .imm = 8,
            .op_size = 64,
        });
    }

    try output.append(.{ .kind = .pop_reg, .rd = @backingInt(X64Reg.r11) });
    try output.append(.{ .kind = .pop_reg, .rd = @backingInt(X64Reg.r10) });
    try output.append(.{ .kind = .pop_reg, .rd = @backingInt(X64Reg.r9) });
    try output.append(.{ .kind = .pop_reg, .rd = @backingInt(X64Reg.r8) });
    try output.append(.{ .kind = .pop_reg, .rd = @backingInt(X64Reg.rdi) });
    try output.append(.{ .kind = .pop_reg, .rd = @backingInt(X64Reg.rsi) });
    try output.append(.{ .kind = .pop_reg, .rd = @backingInt(X64Reg.rdx) });
    try output.append(.{ .kind = .pop_reg, .rd = @backingInt(X64Reg.rcx) });
    try output.append(.{ .kind = .pop_reg, .rd = @backingInt(X64Reg.rax) });
}
