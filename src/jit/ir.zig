const std = @import("std");
const builtin = @import("builtin");
const types = @import("../types.zig");
const module_pkg = @import("../module.zig");
const decoder_pkg = @import("../decoder.zig");
const errors = @import("../errors.zig");

const ValType = types.ValType;
const Value = types.Value;
const FuncType = types.FuncType;
const Module = module_pkg.Module;
const FuncBody = module_pkg.FuncBody;
const Decoder = decoder_pkg.Decoder;
const WasmError = errors.WasmError;

const vm = @import("../vm.zig");
const Interpreter = vm.Interpreter;
const Store = vm.Store;
pub const ssa = @import("ssa.zig");
const traps = @import("../vm/traps.zig");
const jit = @import("../jit_impl.zig");
const gdb_pkg = @import("../gdb.zig");

pub fn ArrayList(comptime T: type) type {
    return struct {
        unmanaged: std.ArrayList(T),
        allocator: std.mem.Allocator,
        items: []T,

        const Self = @This();

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{
                .unmanaged = std.ArrayList(T).empty,
                .allocator = allocator,
                .items = &.{},
            };
        }

        pub fn deinit(self: *Self) void {
            self.unmanaged.deinit(self.allocator);
            self.* = undefined;
        }

        pub fn append(self: *Self, item: T) !void {
            try self.unmanaged.append(self.allocator, item);
            self.items = self.unmanaged.items;
        }

        pub fn appendSlice(self: *Self, items: []const T) !void {
            try self.unmanaged.appendSlice(self.allocator, items);
            self.items = self.unmanaged.items;
        }

        pub fn toOwnedSlice(self: *Self) ![]T {
            const res = try self.unmanaged.toOwnedSlice(self.allocator);
            self.items = &.{};
            return res;
        }

        pub fn shrinkRetainingCapacity(self: *Self, new_len: usize) void {
            self.unmanaged.shrinkRetainingCapacity(new_len);
            self.items = self.unmanaged.items;
        }

        pub fn clearRetainingCapacity(self: *Self) void {
            self.unmanaged.clearRetainingCapacity();
            self.items = self.unmanaged.items;
        }

        pub fn pop(self: *Self) ?T {
            const res = self.unmanaged.pop();
            self.items = self.unmanaged.items;
            return res;
        }

        pub fn popOrNull(self: *Self) ?T {
            const res = self.unmanaged.pop();
            self.items = self.unmanaged.items;
            return res;
        }

        pub fn resize(self: *Self, new_len: usize) !void {
            try self.unmanaged.resize(self.allocator, new_len);
            self.items = self.unmanaged.items;
        }

        pub fn orderedRemove(self: *Self, index: usize) T {
            const res = self.unmanaged.orderedRemove(index);
            self.items = self.unmanaged.items;
            return res;
        }
    };
}

// Stack-based Intermediate Representation (IR)

/// Operand types in intermediate IR.
pub const IrOperand = union(enum) {
    /// Virtual register (mapped to physical register by allocator)
    vreg: u16,
    /// Immediate i32 constant
    imm_i32: i32,
    /// Immediate i64 constant
    imm_i64: i64,
    /// Immediate f32 constant
    imm_f32: f32,
    /// Immediate f64 constant
    imm_f64: f64,
    /// Immediate v128 constant
    imm_v128: u128,
    /// WASM local variable (index)
    local: u32,
    /// Operand stack slot (spill)
    stack_slot: u16,
    /// No operand
    none,
};

/// Intermediate IR instructions - linearized representation of basic blocks.
/// Each instruction operates on virtual operands that are resolved by the
/// Register Allocator.
pub const IrOpcode = enum(u8) {
    // -- Constants and register moves --
    const_i32, // dst = imm_i32
    const_i64, // dst = imm_i64
    const_f32, // dst = imm_f32
    const_f64, // dst = imm_f64
    mov, // dst = src
    load_local, // dst = local[idx]
    store_local, // local[idx] = src

    // -- i32 Arithmetic --
    i32_add,
    i32_sub,
    i32_mul,
    i32_div_s,
    i32_div_u,
    i32_rem_s,
    i32_rem_u,
    i32_and,
    i32_or,
    i32_xor,
    i32_shl,
    i32_shr_s,
    i32_shr_u,
    i32_rotl,
    i32_rotr,
    i32_clz,
    i32_ctz,
    i32_popcnt,
    i32_eqz,

    // -- i64 Arithmetic --
    i64_add,
    i64_sub,
    i64_mul,
    i64_div_s,
    i64_div_u,
    i64_rem_s,
    i64_rem_u,
    i64_and,
    i64_or,
    i64_xor,
    i64_shl,
    i64_shr_s,
    i64_shr_u,
    i64_rotl,
    i64_rotr,
    i64_clz,
    i64_ctz,
    i64_popcnt,
    i64_eqz,

    // -- Floating-Point Arithmetic --
    f32_add,
    f32_sub,
    f32_mul,
    f32_div,
    f32_min,
    f32_max,
    f32_copysign,
    f32_abs,
    f32_neg,
    f32_sqrt,
    f32_ceil,
    f32_floor,
    f32_trunc,
    f32_nearest,
    f64_add,
    f64_sub,
    f64_mul,
    f64_div,
    f64_min,
    f64_max,
    f64_copysign,
    f64_abs,
    f64_neg,
    f64_sqrt,
    f64_ceil,
    f64_floor,
    f64_trunc,
    f64_nearest,

    // -- i32 Comparison --
    i32_eq,
    i32_ne,
    i32_lt_s,
    i32_lt_u,
    i32_gt_s,
    i32_gt_u,
    i32_le_s,
    i32_le_u,
    i32_ge_s,
    i32_ge_u,

    // -- i64 Comparison --
    i64_eq,
    i64_ne,
    i64_lt_s,
    i64_lt_u,
    i64_gt_s,
    i64_gt_u,
    i64_le_s,
    i64_le_u,
    i64_ge_s,
    i64_ge_u,

    // -- Floating-Point Comparison --
    f32_eq,
    f32_ne,
    f32_lt,
    f32_gt,
    f32_le,
    f32_ge,
    f64_eq,
    f64_ne,
    f64_lt,
    f64_gt,
    f64_le,
    f64_ge,

    // -- Conversion --
    i32_wrap_i64,
    i64_extend_i32_s,
    i32_extend8_s,
    i32_extend16_s,
    i64_extend8_s,
    i64_extend16_s,
    i64_extend32_s,
    i64_extend_i32_u,
    f32_convert_i32_s,
    f32_convert_i32_u,
    f64_convert_i32_s,
    f64_convert_i32_u,
    f32_convert_i64_s,
    f64_convert_i64_s,
    i32_trunc_f32_s,
    i32_trunc_f64_s,
    f64_promote_f32,
    f32_demote_f64,
    i32_reinterpret_f32,
    f32_reinterpret_i32,
    i64_reinterpret_f64,
    f64_reinterpret_i64,

    // -- Memory --
    i32_load, // dst = mem[base + offset]
    i64_load,
    f32_load,
    f64_load,
    i32_store, // mem[base + offset] = src
    i64_store,
    f32_store,
    f64_store,
    i32_load8_s,
    i32_load8_u,
    i32_load16_s,
    i32_load16_u,
    i64_load8_s,
    i64_load8_u,
    i64_load16_s,
    i64_load16_u,
    i64_load32_s,
    i64_load32_u,
    i32_store8,
    i32_store16,
    i64_store8,
    i64_store16,
    i64_store32,
    memory_size,
    memory_grow,
    memory_copy,
    memory_fill,

    // -- Control Flow --
    jump, // jump -> basic_block
    branch_if, // if cond -> bb_true, else -> bb_false
    br_table, // switch(cond) -> [targets]
    call, // call func_idx(args...)
    call_indirect, // call_indirect(sig, table, idx, args...)
    call_ref, // call_ref(sig, ref, args...)
    return_call, // return_call func_idx(args...)
    return_call_indirect, // return_call_indirect(sig, table, idx, args...)
    return_call_ref, // return_call_ref(sig, ref, args...)
    ret, // return (value?)
    unreachable_trap,

    // -- Selection --
    select, // dst = cond ? a : b

    // -- Drop (no-op after register allocation) --
    drop,

    // -- Globals --
    global_get,
    global_set,
    tls_base,

    // -- Tables --
    table_get,
    table_set,

    // -- Wasm GC --
    struct_new,
    struct_get,
    struct_set,
    array_new,
    array_get,
    array_set,
    array_len,
    ref_test, // extra = cast target word plus operand class (see castTargetOf, castOperandClassOf); alignment = 1 when the target is nullable
    ref_cast, // extra = cast target word plus operand class (see castTargetOf, castOperandClassOf); alignment = 1 when the target is nullable
    ref_func, // dst = funcref of the function in extra
    ref_null, // dst = the class null raw in src1.imm_i64; extra = ValType tag of the class
    ref_as_non_null, // dst = src1; traps NullPointerDereference when src1 equals the sentinel in extra

    // -- Nop --
    nop,

    // -- Phi (for SSA) --
    phi,

    // -- SIMD and Atomics --
    simd_v128_load,
    simd_v128_const,
    simd_i8x16_add,
    simd_v128_and,
    simd_v128_or,
    simd_v128_xor,
    simd_v128_not,

    // -- Fast Math FMA3 & AVX-512 --
    f32_fma,
    f64_fma,
    simd_f32x4_fma,
    avx512_vpopcntdq,
    avx512_vpternlogd,
    avx512_vpmaddwd,
    atomic_wait32,
    atomic_notify,
    atomic_fence,
    throw_exception,
    rethrow_exception,
    load_exception_param,
    store_exception_param,
    try_begin,
    try_end,
    clear_exception,
    check_exception_tag,
    check_exception_unwind,
    gc_struct_new,
    gc_array_new,
    gc_struct_get,
    gc_array_get,
    gc_struct_set,
    gc_array_set,
    atomic_load,
    atomic_load8_u,
    atomic_load16_u,
    atomic_load32_u,
    atomic_store,
    atomic_store8,
    atomic_store16,
    atomic_store32,
    atomic_rmw_add,
    atomic_rmw8_add_u,
    atomic_rmw16_add_u,
    atomic_rmw32_add_u,
    other,
};

/// Bit of the ref_test / ref_cast extra word that marks the target as
/// an abstract heap type byte. The selectors pack the instruction's
/// extra and alignment into one immediate (extra in the low half,
/// alignment shifted by 32), so the mark rides at bit 33 of that
/// immediate: bit 32 carries the nullable flag, bit 33 the mark, and
/// a concrete type index sets neither.
pub const cast_target_abstract_mark: u64 = 1 << 33;

/// Bits 34..36 of the same extra word carry the static class of
/// the ref_test / ref_cast operand, packed by the CFG from the
/// instruction that defined the operand (castOperandClass in
/// cfg/refs.zig). The raw form of a reference is read by the
/// class of the value (see cast_check.zig), so the class travels
/// with the instruction: the target alone does not determine it.
/// An operand whose producer the CFG cannot classify makes the
/// opcode unsupported instead of guessing a class.
pub const cast_operand_class_shift: u6 = 34;
pub const cast_operand_class_heap: u64 = 0;
pub const cast_operand_class_i31: u64 = 1;
pub const cast_operand_class_func: u64 = 2;
pub const cast_operand_class_extern: u64 = 3;
pub const cast_operand_class_cont: u64 = 4;

/// Decodes the operand class a ref_test / ref_cast instruction
/// carries in its extra field.
pub fn castOperandClassOf(extra: u64) u64 {
    return (extra >> cast_operand_class_shift) & 0x7;
}

/// A ref.test / ref.cast target with the abstract/concrete distinction
/// kept: the two readings share the numeric range (abstract byte 0x6E
/// is also concrete index 110), so an encoding that drops the
/// distinction reads the wrong target in a module with enough types.
pub const CastTarget = union(enum) {
    abstract: u8,
    concrete: u32,
};

/// Decodes the target word a ref_test / ref_cast instruction carries
/// in its extra field.
pub fn castTargetOf(extra: u64) CastTarget {
    const word: u32 = @truncate(extra);
    if (extra & cast_target_abstract_mark != 0) return .{ .abstract = @truncate(word) };
    return .{ .concrete = word };
}

/// A complete IR instruction with operands.
pub const IrInstr = struct {
    op: IrOpcode,
    dst: IrOperand = .none,
    src1: IrOperand = .none,
    src2: IrOperand = .none,
    /// Extra metadata (memory offset, label index, etc.)
    extra: u64 = 0,
    /// Memory alignment for loads/stores
    alignment: u32 = 0,
    /// Original WASM instruction PC
    wasm_pc: u32 = 0,
    /// Dedicated inlined safepoint tag `(callee_func_idx << 32) | caller_wasm_pc`
    inlined_safepoint: u64 = 0,
    /// Whether redundant bounds check can be omitted
    skip_bounds_check: bool = false,
    /// Invert conditional sense on branch_if (used by PGO block reordering)
    invert_cond: bool = false,
    /// SIB scale multiplier (0=1x, 1=2x, 2=4x, 3=8x)
    sib_scale: u2 = 0,
    /// Start index in ControlFlowGraph.extra_args for extended arity operands
    arg_start: u32 = 0,
    /// Number of extended arity operands in ControlFlowGraph.extra_args
    arg_len: u16 = 0,
    /// Linear memory index for memory/atomic instructions (multi-memory)
    mem_idx: u16 = 0,
};

/// Basic block containing a linear sequence of IR instructions
/// and control flow info on output edges.
pub const BasicBlock = struct {
    id: u32,
    instructions: ArrayList(IrInstr),
    /// Successor block IDs (CFG output edges)
    successors: [2]?u32 = .{ null, null },
    /// Additional successor block IDs beyond 2 (used by br_table)
    extra_successors: ArrayList(u32),
    /// Predecessor block IDs
    predecessors: ArrayList(u32),
    /// Block terminator type
    terminator: TerminatorKind = .fallthrough,
    /// Whether this block is the entry of a WASM loop
    is_loop_header: bool = false,
    /// WASM PC corresponding to start of this block
    wasm_pc: u32 = 0,

    pub const TerminatorKind = enum {
        fallthrough,
        jump,
        branch,
        ret,
        unreachable_trap,
        br_table,
    };

    pub fn init(allocator: std.mem.Allocator, id: u32) BasicBlock {
        return .{
            .id = id,
            .instructions = ArrayList(IrInstr).init(allocator),
            .extra_successors = ArrayList(u32).init(allocator),
            .predecessors = ArrayList(u32).init(allocator),
        };
    }

    pub fn deinit(self: *BasicBlock) void {
        self.instructions.deinit();
        self.extra_successors.deinit();
        self.predecessors.deinit();
    }

    pub fn addInstr(self: *BasicBlock, instr: IrInstr) !void {
        var copy = instr;
        copy.wasm_pc = jit.current_dec_pc;
        try self.instructions.append(copy);
    }
};

pub const TryBlockMetadata = struct {
    try_start_block: u32,
    try_end_block: u32,
    catch_block_id: u32,
    tag_idx: ?u32,
};

pub const OsrStackSlot = struct {
    vreg: u16,
    val_type: ValType,
};

pub const OsrControlFrame = struct {
    pc: usize,
    opcode: u8,
    stack_size: usize,
    arity: u32,
    try_pc: usize = 0,
};

pub const OsrSnapshot = struct {
    wasm_pc: u32,
    block_id: u32,
    instr_idx_in_block: u32,
    vstack: []OsrStackSlot,
    control_frames: []OsrControlFrame,
};

/// Control Flow Graph (CFG) - collection of basic blocks.
pub const ControlFlowGraph = struct {
    allocator: std.mem.Allocator,
    blocks: ArrayList(BasicBlock),
    entry_block: u32 = 0,
    next_vreg: u16 = 0,
    simd_consts: ArrayList(u128),
    is_mem64: bool = false,
    tsan_enabled: bool = false,
    spectre_mitigation: bool = true,
    capture_osr: bool = false,
    try_blocks: ArrayList(TryBlockMetadata),
    block_layout_order: ArrayList(u32),
    vreg_types: ArrayList(ValType),
    osr_snapshots: ArrayList(OsrSnapshot),
    call_indirect_count: u32 = 0,
    module: ?*const Module = null,
    extra_args: ArrayList(u16),

    pub fn init(allocator: std.mem.Allocator) ControlFlowGraph {
        return .{
            .allocator = allocator,
            .blocks = ArrayList(BasicBlock).init(allocator),
            .simd_consts = ArrayList(u128).init(allocator),
            .is_mem64 = false,
            .tsan_enabled = false,
            .spectre_mitigation = true,
            .capture_osr = false,
            .try_blocks = ArrayList(TryBlockMetadata).init(allocator),
            .block_layout_order = ArrayList(u32).init(allocator),
            .vreg_types = ArrayList(ValType).init(allocator),
            .osr_snapshots = ArrayList(OsrSnapshot).init(allocator),
            .call_indirect_count = 0,
            .module = null,
            .extra_args = ArrayList(u16).init(allocator),
        };
    }

    pub fn deinit(self: *ControlFlowGraph) void {
        for (self.blocks.items) |*bb| {
            bb.deinit();
        }
        self.blocks.deinit();
        self.simd_consts.deinit();
        self.try_blocks.deinit();
        self.block_layout_order.deinit();
        for (self.osr_snapshots.items) |snap| {
            if (snap.vstack.len > 0) self.allocator.free(snap.vstack);
            if (snap.control_frames.len > 0) self.allocator.free(snap.control_frames);
        }
        self.osr_snapshots.deinit();
        self.vreg_types.deinit();
        self.extra_args.deinit();
    }

    pub fn appendExtraArgs(self: *ControlFlowGraph, args: []const u16) !u32 {
        const start: u32 = @intCast(self.extra_args.items.len);
        try self.extra_args.appendSlice(args);
        return start;
    }

    pub fn setVregType(self: *ControlFlowGraph, vreg: u16, val_type: ValType) !void {
        if (!self.capture_osr) return;
        const idx: usize = vreg;
        while (self.vreg_types.items.len <= idx) {
            try self.vreg_types.append(.i32);
        }
        self.vreg_types.items[idx] = val_type;
    }

    pub fn getVregType(self: *const ControlFlowGraph, vreg: u16) ValType {
        const idx: usize = vreg;
        if (idx < self.vreg_types.items.len) return self.vreg_types.items[idx];
        return .i32;
    }

    pub fn findOsrSnapshot(self: *const ControlFlowGraph, wasm_pc: u32) ?*const OsrSnapshot {
        for (self.osr_snapshots.items) |*snap| {
            if (snap.wasm_pc == wasm_pc) return snap;
        }
        return null;
    }

    /// Determines if this Control Flow Graph represents a leaf function
    /// (contains no call instructions, exception blocks, or runtime helpers).
    pub fn isLeafFunction(self: *const ControlFlowGraph) bool {
        if (self.try_blocks.items.len > 0) return false;
        for (self.blocks.items) |bb| {
            for (bb.instructions.items) |instr| {
                switch (instr.op) {
                    .call, .call_indirect, .call_ref, .return_call, .return_call_indirect, .return_call_ref, .tls_base, .atomic_notify, .atomic_wait32, .memory_copy, .memory_fill, .throw_exception, .rethrow_exception => return false,
                    else => {},
                }
            }
        }
        return true;
    }

    pub fn newBlock(self: *ControlFlowGraph) !u32 {
        const id: u32 = @intCast(self.blocks.items.len);
        try self.blocks.append(BasicBlock.init(self.allocator, id));
        return id;
    }

    pub fn allocVreg(self: *ControlFlowGraph) !u16 {
        if (self.next_vreg == std.math.maxInt(u16)) {
            return error.TooManyVirtualRegisters;
        }
        const reg = self.next_vreg;
        self.next_vreg += 1;
        return reg;
    }

    pub fn getBlock(self: *ControlFlowGraph, id: u32) *BasicBlock {
        return &self.blocks.items[id];
    }

    pub fn addEdge(self: *ControlFlowGraph, from: u32, to: u32) !void {
        if (from >= self.blocks.items.len or to >= self.blocks.items.len) {
            return error.InvalidControlFlowTarget;
        }
        var src = self.getBlock(from);
        if (src.successors[0] == null) {
            src.successors[0] = to;
        } else if (src.successors[1] == null and (src.terminator == .branch or src.terminator == .br_table or src.successors[0] != to)) {
            src.successors[1] = to;
        } else if (src.terminator == .br_table) {
            var already = (src.successors[0] == to or src.successors[1] == to);
            if (!already) {
                for (src.extra_successors.items) |es| {
                    if (es == to) {
                        already = true;
                        break;
                    }
                }
            }
            if (!already) {
                try src.extra_successors.append(to);
            }
        }
        var dst = self.getBlock(to);
        for (dst.predecessors.items) |p| {
            if (p == from) return;
        }
        try dst.predecessors.append(from);
    }

    fn isPureNonMemOpcode(op: IrOpcode) bool {
        return switch (op) {
            .const_i32, .const_i64, .const_f32, .const_f64, .mov, .nop, .drop, .i32_add, .i32_sub, .i32_mul, .i32_and, .i32_or, .i32_xor, .i32_shl, .i32_shr_s, .i32_shr_u, .i32_rotl, .i32_rotr, .i32_clz, .i32_ctz, .i32_popcnt, .i32_eqz, .i64_add, .i64_sub, .i64_mul, .i64_and, .i64_or, .i64_xor, .i64_shl, .i64_shr_s, .i64_shr_u, .i64_rotl, .i64_rotr, .i64_clz, .i64_ctz, .i64_popcnt, .i64_eqz, .f32_add, .f32_sub, .f32_mul, .f32_div, .f32_min, .f32_max, .f32_copysign, .f32_abs, .f32_neg, .f32_sqrt, .f32_ceil, .f32_floor, .f32_trunc, .f32_nearest, .f64_add, .f64_sub, .f64_mul, .f64_div, .f64_min, .f64_max, .f64_copysign, .f64_abs, .f64_neg, .f64_sqrt, .f64_ceil, .f64_floor, .f64_trunc, .f64_nearest, .i32_eq, .i32_ne, .i32_lt_s, .i32_lt_u, .i32_gt_s, .i32_gt_u, .i32_le_s, .i32_le_u, .i32_ge_s, .i32_ge_u, .i64_eq, .i64_ne, .i64_lt_s, .i64_lt_u, .i64_gt_s, .i64_gt_u, .i64_le_s, .i64_le_u, .i64_ge_s, .i64_ge_u, .f32_eq, .f32_ne, .f32_lt, .f32_gt, .f32_le, .f32_ge, .f64_eq, .f64_ne, .f64_lt, .f64_gt, .f64_le, .f64_ge, .i32_wrap_i64, .i64_extend_i32_s, .i32_extend8_s, .i32_extend16_s, .i64_extend8_s, .i64_extend16_s, .i64_extend32_s, .i64_extend_i32_u, .f32_convert_i32_s, .f32_convert_i32_u, .f64_convert_i32_s, .f64_convert_i32_u, .f32_convert_i64_s, .f64_convert_i64_s, .f64_promote_f32, .f32_demote_f64, .i32_reinterpret_f32, .f32_reinterpret_i32, .i64_reinterpret_f64, .f64_reinterpret_i64, .select, .simd_v128_const, .simd_i8x16_add, .simd_v128_and, .simd_v128_or, .simd_v128_xor, .simd_v128_not, .f32_fma, .f64_fma, .simd_f32x4_fma, .avx512_vpopcntdq, .avx512_vpternlogd, .avx512_vpmaddwd => true,
            else => false,
        };
    }

    /// Atomic Fence Elision
    /// Eliminates back-to-back redundant atomic memory fences (atomic_fence) within basic blocks.
    pub fn eliminateRedundantAtomicFences(self: *ControlFlowGraph) usize {
        var eliminated_count: usize = 0;
        for (self.blocks.items) |*block| {
            var active_fence: bool = false;
            var i: usize = 0;
            while (i < block.instructions.items.len) : (i += 1) {
                const instr = &block.instructions.items[i];
                if (instr.op == .atomic_fence) {
                    if (active_fence) {
                        instr.op = .nop;
                        eliminated_count += 1;
                    } else {
                        active_fence = true;
                    }
                } else if (!isPureNonMemOpcode(instr.op)) {
                    // Any memory access, atomic operation, control transfer, or call invalidates the fence
                    active_fence = false;
                }
            }
        }
        return eliminated_count;
    }
};
