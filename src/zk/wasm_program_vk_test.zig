const std = @import("std");
const pvk = @import("wasm_program_vk.zig");

const PreparedProgram = pvk.PreparedProgram;
const ProgramVk = pvk.ProgramVk;
const InitMemCol = pvk.InitMemCol;
const RomCol = pvk.RomCol;
const SPACE_TABLE = pvk.SPACE_TABLE;

test "program vk compiles fib, resolves control flow, and isolates digest" {
    const alloc = std.testing.allocator;
    const fib_wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x07, 0x07, 0x01, 0x03,
        'f',  'i',  'b',  0x00, 0x00, 0x0A, 0x33, 0x01,
        0x31, 0x01, 0x03, 0x7F, 0x41, 0x00, 0x21, 0x01,
        0x41, 0x01, 0x21, 0x02, 0x02, 0x40, 0x03, 0x40,
        0x20, 0x00, 0x45, 0x0D, 0x01, 0x20, 0x01, 0x20,
        0x02, 0x6A, 0x21, 0x03, 0x20, 0x02, 0x21, 0x01,
        0x20, 0x03, 0x21, 0x02, 0x20, 0x00, 0x41, 0x01,
        0x6B, 0x21, 0x00, 0x0C, 0x00, 0x0B, 0x0B, 0x20,
        0x01, 0x0B,
    };
    var prog = try PreparedProgram.compile(alloc, &fib_wasm);
    defer prog.deinit();

    const exp = prog.vk.findExport("fib").?;
    try std.testing.expectEqual(@as(u32, 1), exp.entry_pc);
    try std.testing.expectEqual(@as(u32, 1), exp.num_params);
    try std.testing.expectEqual(@as(u32, 3), exp.num_declared_locals);
    try std.testing.expectEqual(@as(u8, 1), exp.result_arity);

    const br_if_inst = prog.instrs[8];
    try std.testing.expectEqual(@as(u8, 0x0D), br_if_inst.opcode);
    try std.testing.expectEqual(@as(u32, 25), br_if_inst.target_pc);
    try std.testing.expectEqual(@as(u32, 0), br_if_inst.target_depth);

    const br_loop_inst = prog.instrs[21];
    try std.testing.expectEqual(@as(u8, 0x0C), br_loop_inst.opcode);
    try std.testing.expectEqual(@as(u32, 7), br_loop_inst.target_pc);
    try std.testing.expectEqual(@as(u32, 2), br_loop_inst.target_depth);

    var cloned = try prog.vk.clone(alloc);
    defer cloned.deinit(alloc);
    try std.testing.expectEqualSlices(u8, &prog.vk.vk_digest, &cloned.vk_digest);
}

test "program vk supports br_table, multi-function call, globals, and active data" {
    const alloc = std.testing.allocator;
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x03, 0x02, 0x00, 0x00, 0x05, 0x03, 0x01,
        0x00, 0x01, 0x06, 0x06, 0x01, 0x7F, 0x01, 0x41,
        0x09, 0x0B, 0x07, 0x07, 0x01, 0x03, 'r',  'u',
        'n',  0x00, 0x00, 0x0A, 0x1F, 0x02, 0x15, 0x00,
        0x02, 0x40, 0x02, 0x40, 0x20, 0x00, 0x0E, 0x01,
        0x00, 0x01, 0x0B, 0x41, 0x01, 0x10, 0x01, 0x0F,
        0x0B, 0x41, 0x02, 0x0B, 0x07, 0x00, 0x20, 0x00,
        0x41, 0x05, 0x6A, 0x0B, 0x0B, 0x0A, 0x01, 0x00,
        0x41, 0x10, 0x0B, 0x04, 'T',  'E',  'S',  'T',
    };
    var prog = try PreparedProgram.compile(alloc, &wasm);
    defer prog.deinit();
    try std.testing.expectEqual(@as(usize, 2), prog.funcs.len);
    try std.testing.expectEqual(@as(usize, 4), prog.init_ram_bytes.len);
    const call_inst = prog.instrs[6];
    try std.testing.expectEqual(@as(u8, 0x10), call_inst.opcode);
    try std.testing.expectEqual(prog.funcs[1].entry_pc, call_inst.target_pc);
    try std.testing.expectEqual(@as(u32, 1), call_inst.callee_params);
}

test "program vk resolves if/else and root br function exit" {
    const alloc = std.testing.allocator;
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01,
        'f',  0x00, 0x00, 0x0A, 0x10, 0x01, 0x0E, 0x00,
        0x20, 0x00, 0x04, 0x7F, 0x41, 0x0A, 0x0C, 0x01,
        0x05, 0x41, 0x14, 0x0B, 0x0B,
    };
    var prog = try PreparedProgram.compile(alloc, &wasm);
    defer prog.deinit();
    const if_inst = prog.instrs[1];
    try std.testing.expectEqual(@as(u8, 0x04), if_inst.opcode);
    try std.testing.expectEqual(@as(u64, 1), if_inst.imm_u64);
    try std.testing.expectEqual(@as(u32, 6), if_inst.target_pc);
    const br_root = prog.instrs[3];
    try std.testing.expectEqual(@as(u8, 0x0C), br_root.opcode);
    try std.testing.expect(br_root.is_func_exit);
}

test "program vk resolves call_indirect cases by signature and disables unreachable in ROM" {
    const alloc = std.testing.allocator;
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x0A, 0x02, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x60, 0x00, 0x01, 0x7F, 0x03, 0x05, 0x04, 0x00,
        0x00, 0x01, 0x00, 0x04, 0x04, 0x01, 0x70, 0x00,
        0x04, 0x07, 0x08, 0x01, 0x04, 't',  'e',  's',
        't',  0x00, 0x00, 0x09, 0x09, 0x01, 0x00, 0x41,
        0x00, 0x0B, 0x03, 0x01, 0x02, 0x03, 0x0A, 0x21,
        0x04, 0x09, 0x00, 0x20, 0x00, 0x20, 0x00, 0x11,
        0x00, 0x00, 0x0B, 0x07, 0x00, 0x20, 0x00, 0x41,
        0x0A, 0x6A, 0x0B, 0x05, 0x00, 0x00, 0x41, 0x2A,
        0x0B, 0x07, 0x00, 0x20, 0x00, 0x41, 0x02, 0x6C,
        0x0B,
    };
    var prog = try PreparedProgram.compile(alloc, &wasm);
    defer prog.deinit();

    const call_ind = prog.instrs[2];
    try std.testing.expectEqual(@as(u8, 0x11), call_ind.opcode);
    try std.testing.expectEqual(@as(usize, 0), call_ind.br_cases.len);
    var tbl_entries: usize = 0;
    var found_slot0 = false;
    var found_slot2 = false;
    for (prog.init_mem_rows) |row| {
        if (row[InitMemCol.SEL].val == 1 and row[InitMemCol.SPACE].val == SPACE_TABLE) {
            tbl_entries += 1;
            const slot_pc = row[InitMemCol.L0].val | (row[InitMemCol.L1].val << 16);
            if (row[InitMemCol.ADDR].val == 0) {
                try std.testing.expectEqual(@as(u64, prog.funcs[1].entry_pc), slot_pc);
                found_slot0 = true;
            }
            if (row[InitMemCol.ADDR].val == 2) {
                try std.testing.expectEqual(@as(u64, prog.funcs[3].entry_pc), slot_pc);
                found_slot2 = true;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 3), tbl_entries);
    try std.testing.expect(found_slot0 and found_slot2);

    var found_unreach_zero = false;
    for (prog.rom_rows) |row| {
        if (row[RomCol.OPCODE].val == 0x00 and row[RomCol.PC].val != 0) {
            try std.testing.expectEqual(@as(u64, 0), row[RomCol.SEL].val);
            found_unreach_zero = true;
        }
    }
    try std.testing.expect(found_unreach_zero);
}

test "program vk rejects deserialization DoS with valid recomputed digest" {
    const alloc = std.testing.allocator;
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x06, 0x01, 0x60, 0x01, 0x7F, 0x01, 0x7F,
        0x03, 0x02, 0x01, 0x00, 0x07, 0x05, 0x01, 0x01,
        'f',  0x00, 0x00, 0x0A, 0x06, 0x01, 0x04, 0x00,
        0x20, 0x00, 0x0B,
    };
    var prog = try PreparedProgram.compile(alloc, &wasm);
    defer prog.deinit();

    var evil_vk = try prog.vk.clone(alloc);
    defer evil_vk.deinit(alloc);
    evil_vk.exports[0].num_declared_locals = 0xFFFF_FFFF;
    evil_vk.vk_digest = pvk.computeVkDigest(&evil_vk);
    const wire = try evil_vk.toBytes(alloc);
    defer alloc.free(wire);
    try std.testing.expectError(error.InvalidProgramVk, ProgramVk.fromBytes(alloc, wire));
}
