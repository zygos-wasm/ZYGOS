const std = @import("std");
const zygos = @import("zygos");
const dwarf = zygos.dwarf;
const DwarfContext = dwarf.DwarfContext;
const DwarfOp = dwarf.DwarfOp;

test "DWARF - Conditional Compilation Flag" {
    try std.testing.expect(dwarf.is_enabled);
}

test "DWARF - Line Info Header Parsing" {
    const allocator = std.testing.allocator;
    var ctx = DwarfContext.init(allocator);
    defer ctx.deinit();

    const debug_line_data = [_]u8{
        0x12, 0x00, 0x00, 0x00, // unit_length (18 bytes)
        0x02, 0x00, // version
        0x0c, 0x00, 0x00, 0x00, // header_length (12 bytes)
        0x01, // min_instr_len
        0x01, // max_ops (v4+)
        0x01, // default_is_stmt
        0xfb, // line_base (-5)
        0x0e, // line_range (14)
        0x0d, // opcode_base (13)
        0x00, 0x01, 0x01, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // std_op_lengths
        0x00, // directories end
        0x00, // files end
    };

    ctx.debug_line = &debug_line_data;
    try ctx.decodeLineInfo();
}

test "DWARF - Full Line Program Decoding With File Table" {
    const allocator = std.testing.allocator;
    var ctx = DwarfContext.init(allocator);
    defer ctx.deinit();

    const debug_line_data = [_]u8{
        0x2a, 0x00, 0x00, 0x00, // unit_length (42 bytes)
        0x02, 0x00, // version 2
        0x17, 0x00, 0x00, 0x00, // header_length (23 bytes)
        0x01, // min_instr_len
        0x01, // max_ops
        0x01, // default_is_stmt
        0xfb, // line_base (-5)
        0x0e, // line_range (14)
        0x04, // opcode_base (4)
        0x00, 0x01, 0x01, // std_op_lengths
        0x00, // dir_end
        'm', 'a', 'i', 'n', '.', 'z', 'i', 'g', 0x00, // file 1: "main.zig"
        0x00, // dir_idx
        0x00, // mtime
        0x00, // size
        0x00, // files_end
        0x00, 0x05, 0x02, 0x00, 0x10, 0x00, 0x00, // DW_LNE_set_address 0x1000
        0x03, 0x0a, // DW_LNS_advance_line +10 -> line=11
        0x23, // special: addr+=2, line-=2 -> addr=0x1002, line=9
        0x00, 0x01, 0x01, // DW_LNE_end_sequence
    };

    ctx.debug_line = &debug_line_data;
    try ctx.decodeLineInfo();

    const info = ctx.resolveSymbol(0x1002);
    try std.testing.expect(info != null);
    try std.testing.expectEqualStrings("main.zig", info.?.file);
    try std.testing.expectEqual(@as(u32, 9), info.?.line);
}

test "DWARF - Stack Expression Evaluator All Opcodes" {
    const mem_buf = [_]u8{ 0x78, 0x56, 0x34, 0x12, 0x00, 0x00, 0x00, 0x00 };
    const regs = [_]u64{ 0x1000, 0x2000, 0x3000, 0x4000, 0x5000, 0x6000, 0x7000 };
    const eval_ctx = dwarf.ExprEvalContext{
        .address_size = 8,
        .frame_base = 0x7fff0000,
        .registers = &regs,
        .memory = &mem_buf,
        .memory_base = 0x2000,
    };

    // DW_OP_addr (0x2000) + DW_OP_deref -> 0x12345678
    const expr_addr_deref = [_]u8{
        DwarfOp.addr,  0x00, 0x20, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        DwarfOp.deref,
    };
    const loc1 = try dwarf.evalExpression(&expr_addr_deref, eval_ctx);
    try std.testing.expectEqual(dwarf.DwarfLocation{ .address = 0x12345678 }, loc1);

    // DW_OP_const1u / const2u / const4u / const8u / constu / consts / plus / minus / plus_uconst / stack_value
    const expr_arith = [_]u8{
        DwarfOp.const1u, 10,
        DwarfOp.const2u, 0x20, 0x00, // 32
        DwarfOp.plus, // 42
        DwarfOp.const4u, 0x08, 0x00, 0x00, 0x00, // 8
        DwarfOp.minus, // 34
        DwarfOp.plus_uconst, 0x06, // 40
        DwarfOp.stack_value,
    };
    const loc2 = try dwarf.evalExpression(&expr_arith, eval_ctx);
    try std.testing.expectEqual(dwarf.DwarfLocation{ .value = 40 }, loc2);

    const expr_const8_lebs = [_]u8{
        DwarfOp.const8u, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // 256
        DwarfOp.constu, 0x80, 0x01, // 128
        DwarfOp.plus, // 384
        DwarfOp.consts, 0x7c, // -4 (SLEB128)
        DwarfOp.plus, // 380
        DwarfOp.lit0 + 5, // 5
        DwarfOp.minus, // 375
        DwarfOp.stack_value,
    };
    const loc3 = try dwarf.evalExpression(&expr_const8_lebs, eval_ctx);
    try std.testing.expectEqual(dwarf.DwarfLocation{ .value = 375 }, loc3);

    // DW_OP_reg3 -> register 3
    const expr_reg = [_]u8{DwarfOp.reg0 + 3};
    try std.testing.expectEqual(dwarf.DwarfLocation{ .register = 3 }, try dwarf.evalExpression(&expr_reg, eval_ctx));

    // DW_OP_breg6 + (-16) -> 0x7000 - 16 = 0x6ff0
    const expr_breg = [_]u8{ DwarfOp.breg0 + 6, 0x70 }; // SLEB128(-16) = 0x70
    try std.testing.expectEqual(dwarf.DwarfLocation{ .address = 0x6ff0 }, try dwarf.evalExpression(&expr_breg, eval_ctx));

    // DW_OP_fbreg + (-8) -> 0x7fff0000 - 8 = 0x7ffefff8
    const expr_fbreg = [_]u8{ DwarfOp.fbreg, 0x78 }; // SLEB128(-8) = 0x78
    try std.testing.expectEqual(dwarf.DwarfLocation{ .address = 0x7ffefff8 }, try dwarf.evalExpression(&expr_fbreg, eval_ctx));
}

test "DWARF - Real Debug Info DIE Variable Resolution & Stack Dump Formatting" {
    const allocator = std.testing.allocator;
    var ctx = DwarfContext.init(allocator);
    defer ctx.deinit();

    // .debug_abbrev:
    // Abbrev 1: DW_TAG_compile_unit (0x11), children=1, DW_AT_name (0x03) DW_FORM_string (0x08)
    // Abbrev 2: DW_TAG_subprogram (0x2e), children=1, DW_AT_name (0x03) DW_FORM_string (0x08),
    //           DW_AT_low_pc (0x11) DW_FORM_addr (0x01), DW_AT_high_pc (0x12) DW_FORM_data4 (0x06),
    //           DW_AT_frame_base (0x40) DW_FORM_exprloc (0x18)
    // Abbrev 3: DW_TAG_variable (0x34), children=0, DW_AT_name (0x03) DW_FORM_string (0x08),
    //           DW_AT_location (0x02) DW_FORM_exprloc (0x18)
    const debug_abbrev = [_]u8{
        0x01, 0x11, 0x01, 0x03, 0x08, 0x00, 0x00,
        0x02, 0x2e, 0x01, 0x03, 0x08, 0x11, 0x01,
        0x12, 0x06, 0x40, 0x18, 0x00, 0x00, 0x03,
        0x34, 0x00, 0x03, 0x08, 0x02, 0x18, 0x00,
        0x00, 0x00,
    };

    // .debug_info (DWARF 4, 32-bit, address_size=4):
    // CU body:
    //   version(2)=4, abbrev_offset(4)=0, addr_size(1)=4 -> 7 bytes
    //   abbrev 1: "app.zig\0" (9 bytes: 1 + 8)
    //   abbrev 2: "compute\0" (8), low_pc=0x1000 (4), high_pc_off=0x40 (4), frame_base=[len=2: DW_OP_breg6 +16 (0x76, 0x10)] (3) -> 1+8+4+4+3 = 20 bytes
    //   abbrev 3: "acc\0" (4), location=[len=2: DW_OP_fbreg -8 (0x91, 0x78)] (3) -> 1+4+3 = 8 bytes
    //   end child subprogram: 0x00 (1)
    //   end child CU: 0x00 (1)
    // Total unit_length = 7 + 9 + 20 + 8 + 1 + 1 = 46 (0x2e)
    const debug_info = [_]u8{
        0x2e, 0x00, 0x00, 0x00, // unit_length = 46
        0x04, 0x00, // version = 4
        0x00, 0x00, 0x00, 0x00, // abbrev_offset = 0
        0x04, // address_size = 4
        // DIE 1: CU
        0x01,
        'a',
        'p',
        'p',
        '.',
        'z',
        'i',
        'g',
        0x00,
        // DIE 2: Subprogram
        0x02,
        'c',
        'o',
        'm',
        'p',
        'u',
        't',
        'e',
        0x00,
        0x00, 0x10, 0x00, 0x00, // low_pc = 0x1000
        0x40, 0x00, 0x00, 0x00, // high_pc offset = 0x40 -> end = 0x1040
        0x02, DwarfOp.breg0 + 6, 0x10, // frame_base = reg6 + 16
        // DIE 3: Variable "acc"
        0x03, 'a',               'c',
        'c',  0x00,
        0x02, DwarfOp.fbreg, 0x78, // location = fbreg - 8
        0x00, // end subprogram children
        0x00, // end CU children
    };

    const debug_line = [_]u8{
        0x29, 0x00, 0x00, 0x00, // unit_length (41)
        0x04, 0x00, // version 4
        0x16, 0x00, 0x00, 0x00, // header_length (22)
        0x01, 0x01, 0x01, 0xfb,
        0x0e, 0x04, 0x00, 0x01,
        0x01,
        0x00, // dirs end
        'a',
        'p',
        'p',
        '.',
        'z',
        'i',
        'g',
        0x00,
        0x00,
        0x00,
        0x00,
        0x00, // files end
        0x00, 0x05, 0x02, 0x10, 0x10, 0x00, 0x00, // DW_LNE_set_address 0x1010
        0x03, 0x18, // DW_LNS_advance_line +24 -> line=25
        0x01, // DW_LNS_copy
        0x00, 0x01, 0x01, // DW_LNE_end_sequence
    };

    ctx.debug_abbrev = &debug_abbrev;
    ctx.debug_info = &debug_info;
    ctx.debug_line = &debug_line;
    try ctx.decodeAll();

    // Subprogram & variable resolution at PC = 0x1010
    try std.testing.expectEqualStrings("compute", ctx.resolveSubprogram(0x1010).?);
    const regs = [_]u64{ 0, 0, 0, 0, 0, 0, 0x5000 };
    const var_loc = (try ctx.resolveVariableLocation(0x1010, "acc", .{ .address_size = 4, .registers = &regs })).?;
    // frame_base = regs[6] + 16 = 0x5010; acc = fbreg - 8 = 0x5008
    try std.testing.expectEqual(dwarf.DwarfLocation{ .address = 0x5008 }, var_loc);

    // Format stack dump & core profile
    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();

    try ctx.formatStackDump(&[_]usize{ 0x1010, 0x9999 }, &aw.writer);
    try ctx.formatCoreProfileEntry(0x1010, 42, &aw.writer);

    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "#0: 0x1010 in compute at app.zig:25") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "#1: 0x9999 (no debug info)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "0x1010 42 app.zig:25 (compute)") != null);
}

test "DWARF E2E: Wasm module trap resolves real filename, line, and core-profile entry" {
    const allocator = std.testing.allocator;

    // Build custom DWARF sections matching PC = 2 (nop; nop; unreachable; end -> unreachable at guest PC 2)
    const debug_abbrev = [_]u8{
        0x01, 0x11, 0x01, 0x03, 0x08, 0x00, 0x00,
        0x02, 0x2e, 0x00, 0x03, 0x08, 0x11, 0x01,
        0x12, 0x06, 0x00, 0x00, 0x00,
    };
    const debug_info = [_]u8{
        0x2a, 0x00, 0x00, 0x00, // unit_length = 42
        0x04, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x04, 0x01,
        't',  'r',  'a',  'p',
        '_',  's',  'r',  'c',
        '.',  'z',  'i',  'g',
        0x00, 0x02, 't',  'r',
        'i',  'g',  'g',  'e',
        'r',  '_',  'b',  'o',
        'o',  'm',  0x00,
        0x00, 0x00, 0x00, 0x00, // low_pc = 0x00
        0x10, 0x00, 0x00, 0x00, // high_pc offset = 0x10
        0x00,
    };
    const debug_line = [_]u8{
        0x2e, 0x00, 0x00, 0x00, // unit_length = 46
        0x04, 0x00,
        0x1b, 0x00, 0x00, 0x00, // header_length = 27
        0x01, 0x01, 0x01, 0xfb,
        0x0e, 0x04, 0x00, 0x01,
        0x01,
        0x00, // dirs end
        't',
        'r',
        'a',
        'p',
        '_',
        's',
        'r',
        'c',
        '.',
        'z',
        'i',
        'g',
        0x00,
        0x00,
        0x00,
        0x00,
        0x00, // files end
        0x00, 0x05, 0x02, 0x02, 0x00, 0x00, 0x00, // DW_LNE_set_address 0x00000002
        0x03, 0x29, // DW_LNS_advance_line +41 -> line = 42
        0x01, // DW_LNS_copy
        0x00, 0x01, 0x01, // DW_LNE_end_sequence
    };

    var wasm_bytes = std.ArrayList(u8).empty;
    defer wasm_bytes.deinit(allocator);
    const appendCustom = struct {
        fn write(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, name: []const u8, payload: []const u8) !void {
            const sec_len = 1 + name.len + payload.len;
            try buf.append(alloc, 0x00);
            try buf.append(alloc, @intCast(sec_len));
            try buf.append(alloc, @intCast(name.len));
            try buf.appendSlice(alloc, name);
            try buf.appendSlice(alloc, payload);
        }
    }.write;

    // Minimal valid module: func 0 () -> () { nop; nop; unreachable; } exported as "boom"
    try wasm_bytes.appendSlice(allocator, &[_]u8{
        0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x04, 0x01, 0x60, 0x00, 0x00, 0x03, 0x02,
        0x01, 0x00, 0x07, 0x08, 0x01, 0x04, 'b',  'o',
        'o',  'm',  0x00, 0x00, 0x0A, 0x07, 0x01, 0x05,
        0x00, 0x01, 0x01, 0x00, 0x0B,
    });
    try appendCustom(&wasm_bytes, allocator, ".debug_abbrev", &debug_abbrev);
    try appendCustom(&wasm_bytes, allocator, ".debug_info", &debug_info);
    try appendCustom(&wasm_bytes, allocator, ".debug_line", &debug_line);

    var dec = zygos.decoder.Decoder.init(wasm_bytes.items);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var store = zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    var inst = try zygos.instantiate(allocator, &store, &mod, &linker);
    defer inst.deinit();

    const res = zygos.invoke(allocator, &store, inst.func_addrs[0], &.{});
    try std.testing.expectError(error.UnreachableInstruction, res);

    const dump = zygos.vm.store_mod.invoke_mod.getLastTrapStackDump();
    try std.testing.expect(std.mem.indexOf(u8, dump, "0x2") != null);
    try std.testing.expect(std.mem.indexOf(u8, dump, "trap_src.zig:42") != null);
    try std.testing.expect(std.mem.indexOf(u8, dump, "0x2 1 trap_src.zig:42 (trigger_boom)") != null);
}

test "DWARF Real Wasm Fixture: decodeAll and symbol/line resolution on Zig-emitted dwarf_sample.wasm" {
    const allocator = std.testing.allocator;
    const wasm_bytes = @embedFile("fixtures/dwarf_sample.wasm");

    var dec = zygos.decoder.Decoder.init(wasm_bytes);
    var mod = try dec.decode(allocator);
    defer mod.deinit();

    var has_info = false;
    var has_abbrev = false;
    var has_line = false;
    for (mod.custom_sections) |sec| {
        if (std.mem.eql(u8, sec.name, ".debug_info")) has_info = true;
        if (std.mem.eql(u8, sec.name, ".debug_abbrev")) has_abbrev = true;
        if (std.mem.eql(u8, sec.name, ".debug_line")) has_line = true;
    }
    try std.testing.expect(has_info);
    try std.testing.expect(has_abbrev);
    try std.testing.expect(has_line);

    var ctx = DwarfContext.init(allocator);
    defer ctx.deinit();
    ctx.loadFromSections(mod.custom_sections);
    try ctx.decodeAll();

    const sub_name = ctx.resolveSubprogram(0x73) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("add", sub_name);

    const frame = ctx.resolveFrameInfo(0xb7) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("add", frame.function_name.?);
    try std.testing.expect(frame.file != null);
    try std.testing.expect(std.mem.endsWith(u8, frame.file.?, "dwarf_sample.zig"));
    try std.testing.expectEqual(@as(u32, 2), frame.line);

    var aw = std.Io.Writer.Allocating.init(allocator);
    defer aw.deinit();
    try ctx.formatStackDump(&[_]usize{0xb7}, &aw.writer);
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "in add at ") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "dwarf_sample.zig:2") != null);
}

test "DWARF - Line Program DW_LNS_const_add_pc (0x08)" {
    const allocator = std.testing.allocator;
    var ctx = DwarfContext.init(allocator);
    defer ctx.deinit();

    const debug_line_data = [_]u8{
        0x35, 0x00, 0x00, 0x00, // unit_length (53 bytes)
        0x02, 0x00, // version 2
        0x20, 0x00, 0x00, 0x00, // header_length (32 bytes)
        0x01, // min_instr_len
        0x01, // max_ops
        0x01, // default_is_stmt
        0xfb, // line_base (-5)
        0x0e, // line_range (14)
        0x0d, // opcode_base (13)
        0x00, 0x01, 0x01, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // std_op_lengths (1..12)
        0x00, // dir_end
        'm', 'a', 'i', 'n', '.', 'z', 'i', 'g', 0x00, // file 1: "main.zig"
        0x00, // dir_idx
        0x00, // mtime
        0x00, // size
        0x00, // files_end
        0x00, 0x05, 0x02, 0x00, 0x10, 0x00, 0x00, // DW_LNE_set_address 0x1000
        0x01, // DW_LNS_copy -> (0x1000, line 1)
        0x08, // DW_LNS_const_add_pc -> addr += (255 - 13) / 14 = 17 (0x11) => 0x1011
        0x03, 0x05, // DW_LNS_advance_line +5 -> line 6
        0x01, // DW_LNS_copy -> (0x1011, line 6)
        0x00, 0x01, 0x01, // DW_LNE_end_sequence
    };

    ctx.debug_line = &debug_line_data;
    try ctx.decodeLineInfo();

    const before = ctx.resolveSymbol(0x1000);
    try std.testing.expect(before != null);
    try std.testing.expectEqualStrings("main.zig", before.?.file);
    try std.testing.expectEqual(@as(u32, 1), before.?.line);

    const after = ctx.resolveSymbol(0x1011);
    try std.testing.expect(after != null);
    try std.testing.expectEqualStrings("main.zig", after.?.file);
    try std.testing.expectEqual(@as(u32, 6), after.?.line);
}

const CountingAllocator = struct {
    backing: std.mem.Allocator,
    total_allocated_bytes: usize = 0,
    alloc_calls: usize = 0,

    const vtable = std.mem.Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.alloc_calls += 1;
        self.total_allocated_bytes += len;
        return self.backing.vtable.alloc(self.backing.ptr, len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) self.total_allocated_bytes += new_len - memory.len;
        return self.backing.vtable.resize(self.backing.ptr, memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (new_len > memory.len) self.total_allocated_bytes += new_len - memory.len;
        return self.backing.vtable.remap(self.backing.ptr, memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.backing.vtable.free(self.backing.ptr, memory, alignment, ret_addr);
    }
};

fn appendUleb(buf: *std.ArrayList(u8), alloc: std.mem.Allocator, value: u64) !void {
    var v = value;
    while (true) {
        var b: u8 = @intCast(v & 0x7F);
        v >>= 7;
        if (v != 0) b |= 0x80;
        try buf.append(alloc, b);
        if (v == 0) break;
    }
}

fn buildDwarf5LineHeader(
    alloc: std.mem.Allocator,
    dir_fmts: []const [2]u8,
    dirs_count: u64,
    file_fmts: []const [2]u8,
    files_count: u64,
    trailing_pad: usize,
) ![]u8 {
    var hdr: std.ArrayList(u8) = .empty;
    defer hdr.deinit(alloc);
    try hdr.appendSlice(alloc, &[_]u8{
        1, // min_instr_len
        1, // max_ops_per_instr
        1, // default_is_stmt
        0xFB, // line_base (-5)
        14, // line_range (14)
        13, // opcode_base (13)
    });
    try hdr.appendSlice(alloc, &[_]u8{ 0, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0 }); // std_op_lengths[1..12]
    try hdr.append(alloc, @intCast(dir_fmts.len));
    for (dir_fmts) |f| try hdr.appendSlice(alloc, &f);
    try appendUleb(&hdr, alloc, dirs_count);
    try hdr.append(alloc, @intCast(file_fmts.len));
    for (file_fmts) |f| try hdr.appendSlice(alloc, &f);
    try appendUleb(&hdr, alloc, files_count);
    try hdr.appendNTimes(alloc, 0, trailing_pad);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    const unit_length: u32 = @intCast(8 + hdr.items.len);
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, unit_length, .little);
    try out.appendSlice(alloc, &len_buf);
    try out.appendSlice(alloc, &[_]u8{ 0x05, 0x00, 0x04, 0x00 }); // version=5, addr_size=4, seg_sel_size=0
    std.mem.writeInt(u32, &len_buf, @intCast(hdr.items.len), .little);
    try out.appendSlice(alloc, &len_buf);
    try out.appendSlice(alloc, hdr.items);
    return out.toOwnedSlice(alloc);
}

test "DWARF5 .debug_line: rejects forged 57-byte files_count amplification without allocating" {
    const alloc = std.testing.allocator;
    const forged = try buildDwarf5LineHeader(alloc, &.{}, 0, &.{}, 5_004_096, 20);
    defer alloc.free(forged);
    try std.testing.expectEqual(@as(usize, 57), forged.len);

    var counting = CountingAllocator{ .backing = alloc };
    var ctx = DwarfContext.init(counting.allocator());
    defer ctx.deinit();
    ctx.debug_line = forged;

    const res = ctx.decodeLineInfo();
    if (res) |_| {
        std.debug.print(
            "FAIL-BEFORE files: accepted 57B forged header, line_files={d}, alloc_bytes={d}, alloc_calls={d}\n",
            .{ ctx.line_files.items.len, counting.total_allocated_bytes, counting.alloc_calls },
        );
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqual(error.InvalidFormat, err);
    }
    try std.testing.expectEqual(@as(usize, 0), ctx.line_files.items.len);
    try std.testing.expectEqual(@as(usize, 0), counting.total_allocated_bytes);
}

test "DWARF5 .debug_line: rejects zero-width forms and under-budget non-zero forms" {
    const alloc = std.testing.allocator;

    // DW_FORM_flag_present (0x19): zero bytes per entry
    const flag_forged = try buildDwarf5LineHeader(alloc, &.{}, 0, &.{.{ 0x01, 0x19 }}, 5_004_096, 16);
    defer alloc.free(flag_forged);
    {
        var counting = CountingAllocator{ .backing = alloc };
        var ctx = DwarfContext.init(counting.allocator());
        defer ctx.deinit();
        ctx.debug_line = flag_forged;
        try std.testing.expectError(error.InvalidFormat, ctx.decodeLineInfo());
        try std.testing.expectEqual(@as(usize, 0), counting.total_allocated_bytes);
    }

    // DW_FORM_implicit_const (0x21): zero bytes per entry
    const ic_forged = try buildDwarf5LineHeader(alloc, &.{}, 0, &.{.{ 0x01, 0x21 }}, 5_004_096, 16);
    defer alloc.free(ic_forged);
    {
        var counting = CountingAllocator{ .backing = alloc };
        var ctx = DwarfContext.init(counting.allocator());
        defer ctx.deinit();
        ctx.debug_line = ic_forged;
        try std.testing.expectError(error.InvalidFormat, ctx.decodeLineInfo());
        try std.testing.expectEqual(@as(usize, 0), counting.total_allocated_bytes);
    }

    // DW_FORM_line_strp (0x1f): min 4 bytes/entry, 100 entries need 400 bytes, only 8 remain
    const short_buf = try buildDwarf5LineHeader(alloc, &.{}, 0, &.{.{ 0x01, 0x1f }}, 100, 8);
    defer alloc.free(short_buf);
    {
        var counting = CountingAllocator{ .backing = alloc };
        var ctx = DwarfContext.init(counting.allocator());
        defer ctx.deinit();
        ctx.debug_line = short_buf;
        try std.testing.expectError(error.InvalidFormat, ctx.decodeLineInfo());
        try std.testing.expectEqual(@as(usize, 0), counting.total_allocated_bytes);
    }
}

test "DWARF5 .debug_line: rejects forged dirs_count with empty dir_fmt list immediately" {
    const alloc = std.testing.allocator;
    const forged = try buildDwarf5LineHeader(alloc, &.{}, 20_000_000, &.{}, 0, 16);
    defer alloc.free(forged);

    var counting = CountingAllocator{ .backing = alloc };
    var ctx = DwarfContext.init(counting.allocator());
    defer ctx.deinit();
    ctx.debug_line = forged;

    const t0 = std.Io.Clock.awake.now(std.Options.debug_io);
    const res = ctx.decodeLineInfo();
    const t1 = std.Io.Clock.awake.now(std.Options.debug_io);
    const elapsed_ns: i96 = t0.durationTo(t1).nanoseconds;
    if (res) |_| {
        std.debug.print("FAIL-BEFORE dirs: spun 20M empty iterations in {d} ns without error\n", .{elapsed_ns});
        return error.TestExpectedError;
    } else |err| {
        try std.testing.expectEqual(error.InvalidFormat, err);
    }
    try std.testing.expectEqual(@as(usize, 0), counting.total_allocated_bytes);
}

test "DWARF5 .debug_line: valid DWARF5 header and empty tables decode accurately" {
    const alloc = std.testing.allocator;

    // 1. Empty DWARF5 directory and file lists (counts == 0) remain valid.
    const empty_v5 = try buildDwarf5LineHeader(alloc, &.{}, 0, &.{}, 0, 0);
    defer alloc.free(empty_v5);
    {
        var ctx = DwarfContext.init(alloc);
        defer ctx.deinit();
        ctx.debug_line = empty_v5;
        try ctx.decodeLineInfo();
        try std.testing.expectEqual(@as(usize, 0), ctx.line_files.items.len);
    }

    // 2. Full DWARF5 header with 2 directories, 2 files (string + udata dir_idx), and line program.
    var hdr: std.ArrayList(u8) = .empty;
    defer hdr.deinit(alloc);
    try hdr.appendSlice(alloc, &[_]u8{ 1, 1, 1, 0xFB, 14, 13 });
    try hdr.appendSlice(alloc, &[_]u8{ 0, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0 });
    try hdr.appendSlice(alloc, &[_]u8{ 1, 0x01, 0x08 }); // dir_fmt: path = DW_FORM_string
    try hdr.append(alloc, 2); // dirs_count = 2
    try hdr.appendSlice(alloc, "src\x00lib\x00");
    try hdr.appendSlice(alloc, &[_]u8{ 2, 0x01, 0x08, 0x02, 0x0F }); // file_fmt: path=string, dir_idx=udata
    try hdr.append(alloc, 2); // files_count = 2
    try hdr.appendSlice(alloc, "main.zig\x00\x00util.zig\x00\x01");

    const prog = [_]u8{
        0x00, 0x05, 0x02, 0x00, 0x20, 0x00, 0x00, // DW_LNE_set_address 0x2000
        0x04, 0x00, // DW_LNS_set_file 0 ("main.zig")
        0x03, 0x09, // DW_LNS_advance_line +9 -> line 10
        0x01, // DW_LNS_copy
        0x02, 0x10, // DW_LNS_advance_pc +0x10 -> 0x2010
        0x04, 0x01, // DW_LNS_set_file 1 ("util.zig")
        0x03, 0x0F, // DW_LNS_advance_line +15 -> line 25
        0x01, // DW_LNS_copy
        0x00, 0x01, 0x01, // DW_LNE_end_sequence
    };

    var sec: std.ArrayList(u8) = .empty;
    defer sec.deinit(alloc);
    var len_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_buf, @intCast(8 + hdr.items.len + prog.len), .little);
    try sec.appendSlice(alloc, &len_buf);
    try sec.appendSlice(alloc, &[_]u8{ 0x05, 0x00, 0x04, 0x00 }); // version=5, addr_size=4, seg_sel_size=0
    std.mem.writeInt(u32, &len_buf, @intCast(hdr.items.len), .little);
    try sec.appendSlice(alloc, &len_buf);
    try sec.appendSlice(alloc, hdr.items);
    try sec.appendSlice(alloc, &prog);

    var ctx = DwarfContext.init(alloc);
    defer ctx.deinit();
    ctx.debug_line = sec.items;
    try ctx.decodeLineInfo();

    try std.testing.expectEqual(@as(usize, 2), ctx.line_files.items.len);
    const s0 = ctx.resolveSymbol(0x2000) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("main.zig", s0.file);
    try std.testing.expectEqual(@as(u32, 10), s0.line);
    const s1 = ctx.resolveSymbol(0x2010) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("util.zig", s1.file);
    try std.testing.expectEqual(@as(u32, 25), s1.line);
}
