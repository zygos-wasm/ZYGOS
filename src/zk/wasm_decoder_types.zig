const std = @import("std");
const gl = @import("goldilocks.zig");

pub const Fp = gl.Fp;

pub const WASM_PAGE_SIZE: u32 = 65536;
pub const MAX_PAGE_COUNT: u32 = 256;
pub const MAX_TABLE_SIZE: u32 = 65536;
pub const MAX_PARAMS_PER_FUNC: u32 = 256;
pub const MAX_LOCALS_PER_FUNC: u32 = 1024;
pub const MAX_BLOCK_DEPTH: u32 = 256;
pub const MAX_CALL_DEPTH: u32 = 1024;
pub const MAX_GLOBALS: u32 = 65536;
pub const MAX_TYPES: u32 = 65536;
pub const MAX_WASM_BYTES: usize = 64 * 1024 * 1024;
pub const MIN_PREPROCESSED_LEN: usize = 8;

pub const SPACE_STACK: u8 = 1;
pub const SPACE_LOCAL: u8 = 2;
pub const SPACE_GLOBAL: u8 = 3;
pub const SPACE_RAM: u8 = 4;
pub const SPACE_CALL_STACK: u8 = 5;
pub const SPACE_BLOCK_STACK: u8 = 6;
pub const SPACE_TABLE: u8 = 7;

pub const OpClass = enum(u8) {
    nop = 0,
    const_op = 1,
    local_op = 2,
    global_op = 3,
    stack_op = 4,
    mem_op = 5,
    ctrl_branch = 6,
    ctrl_call = 7,
    alu_addsub = 8,
    alu_mul = 9,
    alu_divrem = 10,
    alu_bit = 11,
    alu_shift = 12,
    alu_cmp = 13,
    alu_conv = 14,
};

pub const NUM_ROM_COLS: usize = 20;
pub const RomCol = struct {
    pub const SEL: usize = 0;
    pub const PC: usize = 1;
    pub const CASE_IDX: usize = 2;
    pub const OPCODE: usize = 3;
    pub const OP_CLASS: usize = 4;
    pub const SUB_OP: usize = 5;
    pub const IS_64: usize = 6;
    pub const IS_SIGNED: usize = 7;
    pub const IMM0: usize = 8;
    pub const IMM1: usize = 9;
    pub const IMM2: usize = 10;
    pub const IMM3: usize = 11;
    pub const FALLTHROUGH_PC: usize = 12;
    pub const TARGET_PC: usize = 13;
    pub const STATIC_DEPTH: usize = 14;
    pub const TARGET_DEPTH: usize = 15;
    pub const ARITY: usize = 16;
    pub const CALLEE_PARAMS: usize = 17;
    pub const CALLEE_LOCALS: usize = 18;
    pub const IS_FUNC_EXIT: usize = 19;
};

pub const NUM_INIT_MEM_COLS: usize = 7;
pub const InitMemCol = struct {
    pub const SEL: usize = 0;
    pub const SPACE: usize = 1;
    pub const ADDR: usize = 2;
    pub const L0: usize = 3;
    pub const L1: usize = 4;
    pub const L2: usize = 5;
    pub const L3: usize = 6;
};

pub const RomRow = [NUM_ROM_COLS]Fp;
pub const InitMemRow = [NUM_INIT_MEM_COLS]Fp;

pub const ValType = enum(u8) {
    i32 = 0x7F,
    i64 = 0x7E,
};

pub const FuncType = struct {
    params: []ValType,
    results: []ValType,
};

pub const GlobalInit = struct {
    val_type: ValType,
    mutable: bool,
    init_val: u64,
};

pub const ExportInfo = struct {
    name: []u8,
    func_idx: u32,
    entry_pc: u32,
    num_params: u32,
    num_declared_locals: u32,
    result_arity: u8,
    param_is_64: []bool,
    result_is_64: bool,
};

pub const DecodedInstr = struct {
    pc: u32,
    opcode: u8,
    op_class: OpClass,
    sub_op: u8,
    is_64: bool,
    is_signed: bool,
    imm_u64: u64 = 0,
    fallthrough_pc: u32,
    target_pc: u32 = 0,
    static_depth: u32 = 0,
    target_depth: u32 = 0,
    arity: u8 = 0,
    callee_params: u32 = 0,
    callee_locals: u32 = 0,
    is_func_exit: bool = false,
    block_read_depth: u32 = 0,
    raw_targets: []u32 = &.{},
    br_cases: []RomRow = &.{},
};

pub const FuncInfo = struct {
    type_idx: u32,
    num_params: u32,
    num_declared_locals: u32,
    total_locals: u32,
    result_arity: u8,
    entry_pc: u32,
    instr_start: usize,
    instr_count: usize,
    local_types: []ValType,
};

pub fn u64ToLimbs(v: u64) [4]Fp {
    return .{
        Fp.init(v & 0xFFFF),
        Fp.init((v >> 16) & 0xFFFF),
        Fp.init((v >> 32) & 0xFFFF),
        Fp.init((v >> 48) & 0xFFFF),
    };
}

pub fn limbsToU64(limbs: [4]Fp) u64 {
    return limbs[0].val | (limbs[1].val << 16) | (limbs[2].val << 32) | (limbs[3].val << 48);
}

pub fn encodeI32U64(val: i32) u64 {
    return @as(u64, @as(u32, @bitCast(val)));
}

pub fn decodeI32U64(val: u64) i32 {
    return @as(i32, @bitCast(@as(u32, @truncate(val))));
}

pub const OpClassification = struct {
    op_class: OpClass,
    sub_op: u8,
    is_64: bool,
    is_signed: bool,
};

pub fn classifyOpcode(op: u8) !OpClassification {
    return switch (op) {
        0x00, 0x01, 0x02, 0x03, 0x0B => .{ .op_class = .nop, .sub_op = op, .is_64 = false, .is_signed = false },
        0x04, 0x05, 0x0C, 0x0D, 0x0E => .{ .op_class = .ctrl_branch, .sub_op = op, .is_64 = false, .is_signed = false },
        0x0F, 0x10, 0x11 => .{ .op_class = .ctrl_call, .sub_op = op, .is_64 = false, .is_signed = false },
        0x1A, 0x1B => .{ .op_class = .stack_op, .sub_op = op - 0x1A, .is_64 = false, .is_signed = false },
        0x1C => .{ .op_class = .stack_op, .sub_op = 1, .is_64 = false, .is_signed = false },
        0x20, 0x21, 0x22 => .{ .op_class = .local_op, .sub_op = op - 0x20, .is_64 = false, .is_signed = false },
        0x23, 0x24 => .{ .op_class = .global_op, .sub_op = op - 0x23, .is_64 = false, .is_signed = false },
        0x28, 0x29 => .{ .op_class = .mem_op, .sub_op = op - 0x28, .is_64 = op == 0x29, .is_signed = false },
        0x2C, 0x2D, 0x30, 0x31 => .{ .op_class = .mem_op, .sub_op = 6, .is_64 = op >= 0x30, .is_signed = (op & 1) == 0 },
        0x2E, 0x2F, 0x32, 0x33 => .{ .op_class = .mem_op, .sub_op = 7, .is_64 = op >= 0x32, .is_signed = (op & 1) == 0 },
        0x34, 0x35 => .{ .op_class = .mem_op, .sub_op = 0, .is_64 = true, .is_signed = op == 0x34 },
        0x36, 0x37 => .{ .op_class = .mem_op, .sub_op = (op - 0x36) + 2, .is_64 = op == 0x37, .is_signed = false },
        0x3A, 0x3C => .{ .op_class = .mem_op, .sub_op = 8, .is_64 = op == 0x3C, .is_signed = false },
        0x3B, 0x3D => .{ .op_class = .mem_op, .sub_op = 9, .is_64 = op == 0x3D, .is_signed = false },
        0x3E => .{ .op_class = .mem_op, .sub_op = 2, .is_64 = true, .is_signed = false },
        0x3F, 0x40 => .{ .op_class = .mem_op, .sub_op = (op - 0x3F) + 4, .is_64 = false, .is_signed = false },
        0x41, 0x42 => .{ .op_class = .const_op, .sub_op = op - 0x41, .is_64 = op == 0x42, .is_signed = false },
        0x45...0x4F => .{ .op_class = .alu_cmp, .sub_op = op - 0x45, .is_64 = false, .is_signed = matchesSignedCmp(op - 0x45) },
        0x50...0x5A => .{ .op_class = .alu_cmp, .sub_op = op - 0x50, .is_64 = true, .is_signed = matchesSignedCmp(op - 0x50) },
        0x67...0x69 => .{ .op_class = .alu_conv, .sub_op = op - 0x62, .is_64 = false, .is_signed = false },
        0x6A, 0x6B => .{ .op_class = .alu_addsub, .sub_op = op - 0x6A, .is_64 = false, .is_signed = false },
        0x6C => .{ .op_class = .alu_mul, .sub_op = 0, .is_64 = false, .is_signed = false },
        0x6D...0x70 => .{ .op_class = .alu_divrem, .sub_op = op - 0x6D, .is_64 = false, .is_signed = (op == 0x6D or op == 0x6F) },
        0x71...0x73 => .{ .op_class = .alu_bit, .sub_op = op - 0x71, .is_64 = false, .is_signed = false },
        0x74...0x78 => .{ .op_class = .alu_shift, .sub_op = op - 0x74, .is_64 = false, .is_signed = op == 0x75 },
        0x79...0x7B => .{ .op_class = .alu_conv, .sub_op = op - 0x74, .is_64 = true, .is_signed = false },
        0x7C, 0x7D => .{ .op_class = .alu_addsub, .sub_op = op - 0x7C, .is_64 = true, .is_signed = false },
        0x7E => .{ .op_class = .alu_mul, .sub_op = 0, .is_64 = true, .is_signed = false },
        0x7F...0x82 => .{ .op_class = .alu_divrem, .sub_op = op - 0x7F, .is_64 = true, .is_signed = (op == 0x7F or op == 0x81) },
        0x83...0x85 => .{ .op_class = .alu_bit, .sub_op = op - 0x83, .is_64 = true, .is_signed = false },
        0x86...0x8A => .{ .op_class = .alu_shift, .sub_op = op - 0x86, .is_64 = true, .is_signed = op == 0x87 },
        0xA7 => .{ .op_class = .alu_conv, .sub_op = 0, .is_64 = false, .is_signed = false },
        0xAC, 0xC4 => .{ .op_class = .alu_conv, .sub_op = 1, .is_64 = true, .is_signed = true },
        0xAD => .{ .op_class = .alu_conv, .sub_op = 2, .is_64 = true, .is_signed = false },
        0xC0, 0xC2 => .{ .op_class = .alu_conv, .sub_op = 3, .is_64 = op == 0xC2, .is_signed = true },
        0xC1, 0xC3 => .{ .op_class = .alu_conv, .sub_op = 4, .is_64 = op == 0xC3, .is_signed = true },
        0xFC => .{ .op_class = .mem_op, .sub_op = 10, .is_64 = false, .is_signed = false },
        else => error.UnsupportedOpcode,
    };
}

fn matchesSignedCmp(sub: u8) bool {
    return sub == 3 or sub == 5 or sub == 7 or sub == 9;
}
