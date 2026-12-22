const std = @import("std");
const zygos = @import("zygos.zig");

fn appendLeb(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), val: anytype, comptime signed: bool) !void {
    var v = val;
    while (true) {
        const b: u8 = @intCast(@as(u64, @bitCast(if (signed) @as(i64, v) else @as(u64, v))) & 0x7F);
        v >>= 7;
        const done = if (signed) ((v == 0 and (b & 0x40) == 0) or (v == -1 and (b & 0x40) != 0)) else (v == 0);
        try out.append(alloc, if (done) b else b | 0x80);
        if (done) break;
    }
}

fn appendWasmSection(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), id: u8, payload: []const u8) !void {
    try out.append(alloc, id);
    try appendLeb(alloc, out, @as(u64, payload.len), false);
    try out.appendSlice(alloc, payload);
}

fn appendGlobalInitExpr(alloc: std.mem.Allocator, out: *std.ArrayListUnmanaged(u8), val: zygos.Value, fallback: []const u8) !void {
    switch (val) {
        .i32 => |v| {
            try out.append(alloc, 0x41);
            try appendLeb(alloc, out, @as(i64, v), true);
        },
        .i64 => |v| {
            try out.append(alloc, 0x42);
            try appendLeb(alloc, out, v, true);
        },
        .f32 => |v| {
            var buf: [4]u8 = undefined;
            std.mem.writeInt(u32, &buf, @bitCast(v), .little);
            try out.append(alloc, 0x43);
            try out.appendSlice(alloc, &buf);
        },
        .f64 => |v| {
            var buf: [8]u8 = undefined;
            std.mem.writeInt(u64, &buf, @bitCast(v), .little);
            try out.append(alloc, 0x44);
            try out.appendSlice(alloc, &buf);
        },
        .v128 => |v| {
            var buf: [16]u8 = undefined;
            std.mem.writeInt(u128, &buf, v, .little);
            try out.appendSlice(alloc, &.{ 0xFD, 0x0C });
            try out.appendSlice(alloc, &buf);
        },
        .funcref => |idx_opt| if (idx_opt) |idx| {
            try out.append(alloc, 0xD2);
            try appendLeb(alloc, out, @as(u64, idx), false);
        } else try out.appendSlice(alloc, &.{ 0xD0, 0x70 }),
        else => {
            try out.appendSlice(alloc, fallback);
            return;
        },
    }
    try out.append(alloc, 0x0B);
}

pub fn preinitWasmBytes(allocator: std.mem.Allocator, wasm_bytes: []const u8, init_func_name: ?[]const u8) ![]u8 {
    return preinitWasmBytesWithLimit(allocator, wasm_bytes, init_func_name, null);
}

/// `preinitWasmBytes` with an optional host memory ceiling: when
/// `memory_limit` is set, the store that runs the initializer is
/// created with that ceiling and instantiation and the initializer
/// invocation route through the store allocator, so the
/// initializer's guest state is charged against the ceiling.
pub fn preinitWasmBytesWithLimit(allocator: std.mem.Allocator, wasm_bytes: []const u8, init_func_name: ?[]const u8, memory_limit: ?usize) ![]u8 {
    var module = try zygos.parseAndValidate(allocator, wasm_bytes);
    defer module.deinit();
    if (module.is_component) return error.Unsupported;

    var store = if (memory_limit) |limit| try zygos.Store.initLimited(allocator, limit) else zygos.Store.init(allocator);
    defer store.deinit();
    var linker = zygos.Linker.init(allocator);
    defer linker.deinit();
    try zygos.wasi.defineWasi(allocator, &store, &linker);

    var instance = try zygos.vm.instantiateUnchecked(store.allocator, &store, &module, &linker);
    defer instance.deinit();

    const chosen: ?[]const u8 = init_func_name orelse blk: {
        for ([_][]const u8{ "wizer.initialize", "_start" }) |cand| {
            for (instance.exports) |exp| if (exp.value == .func and std.mem.eql(u8, exp.name, cand)) break :blk cand;
        }
        break :blk null;
    };
    if (chosen) |fname| store.allocator.free(try instance.invokeFunctionName(store.allocator, &store, fname, &.{})) else if (module.start == null) return error.ExportNotFound;

    var imp_mems: usize = 0;
    var imp_globs: usize = 0;
    for (module.imports) |imp| switch (imp.desc) {
        .memory => imp_mems += 1,
        .global => imp_globs += 1,
        else => {},
    };

    var mem_sec: std.ArrayListUnmanaged(u8) = .empty;
    defer mem_sec.deinit(allocator);
    try appendLeb(allocator, &mem_sec, @as(u64, module.memories.len), false);
    for (module.memories, 0..) |mem, i| {
        const live_pages: u32 = @intCast(store.mems.items[instance.mem_addrs[imp_mems + i]].data.len / zygos.vm.PAGE_SIZE);
        const flags: u8 = @as(u8, @intFromBool(mem.limits.max != null)) | (@as(u8, @intFromBool(mem.limits.shared)) << 1) | (@as(u8, @intFromBool(mem.limits.is_64)) << 2);
        try mem_sec.append(allocator, flags);
        try appendLeb(allocator, &mem_sec, @as(u64, @max(mem.limits.min, live_pages)), false);
        if (mem.limits.max) |mx| try appendLeb(allocator, &mem_sec, @as(u64, mx), false);
    }

    var glob_sec: std.ArrayListUnmanaged(u8) = .empty;
    defer glob_sec.deinit(allocator);
    try appendLeb(allocator, &glob_sec, @as(u64, module.globals.len), false);
    for (module.globals, 0..) |g, i| {
        if (g.type.val_type.isRef() and g.type.ref_meta.kind == .concrete) {
            try glob_sec.append(allocator, if (g.type.ref_meta.nullable) 0x63 else 0x64);
            try appendLeb(allocator, &glob_sec, @as(i64, @intCast(g.type.ref_meta.type_idx)), true);
        } else if (g.type.val_type.isRef() and !g.type.ref_meta.nullable) {
            try glob_sec.appendSlice(allocator, &.{ 0x64, @backingInt(g.type.val_type) });
        } else try glob_sec.append(allocator, @backingInt(g.type.val_type));
        try glob_sec.append(allocator, @intFromBool(g.type.mutable));
        try appendGlobalInitExpr(allocator, &glob_sec, store.globals.items[instance.global_addrs[imp_globs + i]].value, g.init_expr);
    }

    var has_passive = module.data_count != null;
    for (module.datas) |d| if (d.passive) {
        has_passive = true;
        break;
    };
    var seg_count: u32 = 0;
    var data_segs: std.ArrayListUnmanaged(u8) = .empty;
    defer data_segs.deinit(allocator);
    if (has_passive) for (module.datas, 0..) |d, idx| {
        try data_segs.append(allocator, 0x01);
        if (d.passive and !instance.dropped_datas[idx]) {
            try appendLeb(allocator, &data_segs, @as(u64, d.init_data.len), false);
            try data_segs.appendSlice(allocator, d.init_data);
        } else try appendLeb(allocator, &data_segs, @as(u64, 0), false);
        seg_count += 1;
    };
    for (module.memories, 0..) |mem, m_idx| {
        const mem_data = store.mems.items[instance.mem_addrs[imp_mems + m_idx]].data;
        var pos: usize = 0;
        while (pos < mem_data.len) {
            while (pos < mem_data.len and mem_data[pos] == 0) : (pos += 1) {}
            if (pos >= mem_data.len) break;
            const start = pos;
            var last_nz = pos;
            var zero_run: usize = 0;
            while (pos < mem_data.len) : (pos += 1) {
                if (mem_data[pos] != 0) {
                    last_nz = pos;
                    zero_run = 0;
                } else {
                    zero_run += 1;
                    if (zero_run >= 64) break;
                }
            }
            const end = last_nz + 1;
            if (m_idx == 0) try data_segs.append(allocator, 0x00) else {
                try data_segs.append(allocator, 0x02);
                try appendLeb(allocator, &data_segs, @as(u64, m_idx), false);
            }
            try data_segs.append(allocator, if (mem.limits.is_64) 0x42 else 0x41);
            try appendLeb(allocator, &data_segs, @as(i64, @intCast(start)), true);
            try data_segs.append(allocator, 0x0B);
            try appendLeb(allocator, &data_segs, @as(u64, end - start), false);
            try data_segs.appendSlice(allocator, mem_data[start..end]);
            seg_count += 1;
        }
    }

    var data_sec: std.ArrayListUnmanaged(u8) = .empty;
    defer data_sec.deinit(allocator);
    if (seg_count > 0) {
        try appendLeb(allocator, &data_sec, @as(u64, seg_count), false);
        try data_sec.appendSlice(allocator, data_segs.items);
    }
    var dc_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer dc_buf.deinit(allocator);
    if (has_passive) try appendLeb(allocator, &dc_buf, @as(u64, seg_count), false);

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "\x00asm\x01\x00\x00\x00");

    var dec = zygos.Decoder.init(wasm_bytes);
    dec.pos = 8;
    var emitted_dc = false;
    var emitted_data = false;
    while (dec.pos < wasm_bytes.len) {
        const sec_id = try dec.readByte();
        const sec_len = try dec.readVarUint(u32);
        const payload = wasm_bytes[dec.pos .. dec.pos + sec_len];
        dec.pos += sec_len;
        switch (sec_id) {
            8 => continue,
            5 => try appendWasmSection(allocator, &out, 5, mem_sec.items),
            6 => try appendWasmSection(allocator, &out, 6, glob_sec.items),
            12 => if (has_passive and !emitted_dc) {
                try appendWasmSection(allocator, &out, 12, dc_buf.items);
                emitted_dc = true;
            },
            10 => {
                if (has_passive and !emitted_dc) {
                    try appendWasmSection(allocator, &out, 12, dc_buf.items);
                    emitted_dc = true;
                }
                try appendWasmSection(allocator, &out, 10, payload);
            },
            11 => {
                if (seg_count > 0) try appendWasmSection(allocator, &out, 11, data_sec.items);
                emitted_data = true;
            },
            else => try appendWasmSection(allocator, &out, sec_id, payload),
        }
    }
    if (!emitted_data and seg_count > 0) try appendWasmSection(allocator, &out, 11, data_sec.items);

    const result = try out.toOwnedSlice(allocator);
    errdefer allocator.free(result);
    var recheck = try zygos.parseAndValidate(allocator, result);
    recheck.deinit();
    return result;
}

test "preinitWasmBytes snapshots initialized memory and globals" {
    const alloc = std.testing.allocator;
    const wasm = [_]u8{
        0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00,
        0x01, 0x08, 0x02, 0x60, 0x00, 0x00, 0x60, 0x00,
        0x01, 0x7f, 0x03, 0x04, 0x03, 0x00, 0x01, 0x01,
        0x05, 0x03, 0x01, 0x00, 0x01, 0x06, 0x06, 0x01,
        0x7f, 0x01, 0x41, 0x05, 0x0b, 0x07, 0x29, 0x03,
        0x10, 'w',  'i',  'z',  'e',  'r',  '.',  'i',
        'n',  'i',  't',  'i',  'a',  'l',  'i',  'z',
        'e',  0x00, 0x00, 0x08, 'g',  'e',  't',  '_',
        'g',  'l',  'o',  'b',  0x00, 0x01, 0x07, 'g',
        'e',  't',  '_',  'm',  'e',  'm',  0x00, 0x02,
        0x0a, 0x1c, 0x03, 0x0d, 0x00, 0x41, 0x10, 0x41,
        0x2a, 0x36, 0x02, 0x00, 0x41, 0x21, 0x24, 0x00,
        0x0b, 0x04, 0x00, 0x23, 0x00, 0x0b, 0x07, 0x00,
        0x41, 0x10, 0x28, 0x02, 0x00, 0x0b,
    };
    const out_wasm = try preinitWasmBytes(alloc, &wasm, null);
    defer alloc.free(out_wasm);
    var mod = try zygos.parseAndValidate(alloc, out_wasm);
    defer mod.deinit();
    var store = zygos.Store.init(alloc);
    defer store.deinit();
    var linker = zygos.Linker.init(alloc);
    defer linker.deinit();
    var inst = try zygos.vm.instantiateUnchecked(alloc, &store, &mod, &linker);
    defer inst.deinit();
    const g_res = try inst.invokeFunctionName(alloc, &store, "get_glob", &.{});
    defer alloc.free(g_res);
    try std.testing.expectEqual(@as(i32, 33), g_res[0].i32);
    const m_res = try inst.invokeFunctionName(alloc, &store, "get_mem", &.{});
    defer alloc.free(m_res);
    try std.testing.expectEqual(@as(i32, 42), m_res[0].i32);
}
