const std = @import("std");
const types = @import("../types.zig");
const module_pkg = @import("../module.zig");
const ir = @import("ir.zig");
const builder = @import("cfg/builder.zig");

pub const IrOperand = ir.IrOperand;
pub const IrOpcode = ir.IrOpcode;
pub const IrInstr = ir.IrInstr;
pub const BasicBlock = ir.BasicBlock;
pub const TryBlockMetadata = ir.TryBlockMetadata;
pub const ControlFlowGraph = ir.ControlFlowGraph;
pub const ArrayList = ir.ArrayList;
pub const buildCfg = builder.buildCfg;

pub fn buildCfgWithOsr(
    allocator: std.mem.Allocator,
    func_type: types.FuncType,
    code: module_pkg.FuncBody,
    is_mem64: bool,
    module: ?*const module_pkg.Module,
    constant_time: bool,
    capture_osr_pcs: ?[]const u32,
) !ControlFlowGraph {
    var cfg = try builder.buildCfgWithOsr(allocator, func_type, code, is_mem64, module, constant_time, capture_osr_pcs);
    for (cfg.osr_snapshots.items) |snap| {
        if (snap.instr_idx_in_block == 0 and snap.block_id < cfg.blocks.items.len) {
            const bb = cfg.getBlock(snap.block_id);
            if (bb.is_loop_header and bb.wasm_pc == 0) {
                bb.wasm_pc = snap.wasm_pc;
            }
        }
    }
    return cfg;
}
