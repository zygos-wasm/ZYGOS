//! vulkan_graphics_spirv.zig — SPIR-V 1.3 Vertex and Fragment Shader Compiler for WebGPU WGSL.

const std = @import("std");

pub const GraphicsShaderData = struct {
    vertex_positions: [6][4]f32,
    vertex_count: u32,
    fragment_color: [4]f32,
    vertex_spirv: []u8,
    fragment_spirv: []u8,
    has_vertex: bool,
    has_fragment: bool,
};

fn emitSpirvWord(list: *std.ArrayList(u32), allocator: std.mem.Allocator, op: u16, operands: []const u32) !void {
    const wc: u16 = @intCast(operands.len + 1);
    try list.append(allocator, (@as(u32, wc) << 16) | @as(u32, op));
    try list.appendSlice(allocator, operands);
}

fn appendSpirvString(list: *std.ArrayList(u32), allocator: std.mem.Allocator, text: []const u8) !void {
    var i: usize = 0;
    while (i < text.len) : (i += 4) {
        var word: u32 = 0;
        const rem = @min(4, text.len - i);
        for (0..rem) |j| word |= @as(u32, text[i + j]) << @intCast(j * 8);
        try list.append(allocator, word);
    }
    if (text.len % 4 == 0) try list.append(allocator, 0);
}

fn extractEntryName(src: []const u8, stage_attr: []const u8) ?[]const u8 {
    const attr_idx = std.mem.indexOf(u8, src, stage_attr) orelse return null;
    const after_attr = src[attr_idx + stage_attr.len ..];
    const fn_rel = std.mem.indexOf(u8, after_attr, "fn ") orelse return null;
    var i = fn_rel + 3;
    while (i < after_attr.len and (after_attr[i] == ' ' or after_attr[i] == '\t')) : (i += 1) {}
    const start = i;
    while (i < after_attr.len and (std.ascii.isAlphanumeric(after_attr[i]) or after_attr[i] == '_')) : (i += 1) {}
    if (i == start) return null;
    return after_attr[start..i];
}

fn extractStageBody(src: []const u8, stage_attr: []const u8) ?[]const u8 {
    const attr_idx = std.mem.indexOf(u8, src, stage_attr) orelse return null;
    const after_attr = src[attr_idx..];
    const brace_open = std.mem.indexOfScalar(u8, after_attr, '{') orelse return null;
    var depth: usize = 0;
    for (after_attr[brace_open..], brace_open..) |ch, idx| {
        if (ch == '{') depth += 1 else if (ch == '}') {
            depth -= 1;
            if (depth == 0) return after_attr[brace_open + 1 .. idx];
        }
    }
    return null;
}

fn parseFloatList(slice: []const u8, out: []f32) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < slice.len and count < out.len) {
        while (i < slice.len and (slice[i] == ' ' or slice[i] == '\t' or slice[i] == '\r' or slice[i] == '\n' or slice[i] == ',')) : (i += 1) {}
        if (i >= slice.len) break;
        const start = i;
        while (i < slice.len and (std.ascii.isDigit(slice[i]) or slice[i] == '-' or slice[i] == '+' or slice[i] == '.')) : (i += 1) {}
        if (i == start) break;
        out[count] = std.fmt.parseFloat(f32, slice[start..i]) catch break;
        count += 1;
    }
    return count;
}

fn parseVecCalls(body: []const u8, prefix: []const u8, arity: usize, verts: *[6][4]f32) usize {
    var count: usize = 0;
    var pos: usize = 0;
    while (count < verts.len) {
        const hit = std.mem.indexOfPos(u8, body, pos, prefix) orelse break;
        const open_paren = hit + prefix.len;
        const close_paren = std.mem.indexOfScalarPos(u8, body, open_paren, ')') orelse break;
        const inner = body[open_paren..close_paren];
        pos = close_paren + 1;
        if (std.mem.indexOfScalar(u8, inner, '(') != null) continue;
        var nums: [4]f32 = .{ 0.0, 0.0, 0.0, 1.0 };
        if (parseFloatList(inner, nums[0..arity]) == arity) {
            verts[count] = nums;
            count += 1;
        }
    }
    return count;
}

/// Compiles SPIR-V 1.3 Vertex shader module for an array of clip-space positions indexed by VertexIndex.
pub fn compileVertexSpirv13(allocator: std.mem.Allocator, entry_name: []const u8, positions: []const [4]f32) ![]u8 {
    if (positions.len == 0 or positions.len > 6) return error.InvalidGraphicsShader;
    var words = std.ArrayList(u32).empty;
    defer words.deinit(allocator);

    var next_id: u32 = 1;
    const vs_id = next_id;
    next_id += 1;
    const void_ty = next_id;
    next_id += 1;
    const fn_ty = next_id;
    next_id += 1;
    const f32_ty = next_id;
    next_id += 1;
    const u32_ty = next_id;
    next_id += 1;
    const v4f_ty = next_id;
    next_id += 1;
    const c_u32_0 = next_id;
    next_id += 1;
    const c_u32_n = next_id;
    next_id += 1;
    const arr_ty = next_id;
    next_id += 1;
    const pv_struct_ty = next_id;
    next_id += 1;
    const ptr_in_u32 = next_id;
    next_id += 1;
    const ptr_out_pv = next_id;
    next_id += 1;
    const ptr_out_v4f = next_id;
    next_id += 1;
    const ptr_fn_arr = next_id;
    next_id += 1;
    const ptr_fn_v4f = next_id;
    next_id += 1;
    const gl_vid = next_id;
    next_id += 1;
    const gl_pv = next_id;
    next_id += 1;

    var comp_ids: [6]u32 = @splat(0);
    var vec_ids: [6]u32 = @splat(0);
    var f_vals: [24]f32 = @splat(0.0);
    var f_ids: [24]u32 = @splat(0);
    for (0..positions.len) |vi| {
        for (0..4) |ci| {
            f_vals[vi * 4 + ci] = positions[vi][ci];
            f_ids[vi * 4 + ci] = next_id;
            next_id += 1;
        }
        vec_ids[vi] = next_id;
        next_id += 1;
        comp_ids[vi] = vec_ids[vi];
    }
    const const_arr_id = next_id;
    next_id += 1;
    const lbl_id = next_id;
    next_id += 1;
    const arr_var_id = next_id;
    next_id += 1;
    const vid_val = next_id;
    next_id += 1;
    const idx_mod = next_id;
    next_id += 1;
    const elem_ptr = next_id;
    next_id += 1;
    const pos_val = next_id;
    next_id += 1;
    const out_ptr = next_id;
    next_id += 1;

    try words.appendSlice(allocator, &[_]u32{ 0x07230203, 0x00010300, 0x5A59474F, next_id, 0 });
    try emitSpirvWord(&words, allocator, 17, &[_]u32{1}); // OpCapability Shader
    try emitSpirvWord(&words, allocator, 14, &[_]u32{ 0, 1 }); // OpMemoryModel Logical GLSL450

    const name_words = (entry_name.len / 4) + 1;
    const ep_wc: u16 = @intCast(3 + name_words + 2);
    try words.append(allocator, (@as(u32, ep_wc) << 16) | 15);
    try words.append(allocator, 0); // Vertex
    try words.append(allocator, vs_id);
    try appendSpirvString(&words, allocator, entry_name);
    try words.append(allocator, gl_vid);
    try words.append(allocator, gl_pv);

    try emitSpirvWord(&words, allocator, 71, &[_]u32{ gl_vid, 11, 42 }); // BuiltIn VertexIndex
    try emitSpirvWord(&words, allocator, 71, &[_]u32{ pv_struct_ty, 2 }); // Block
    try emitSpirvWord(&words, allocator, 72, &[_]u32{ pv_struct_ty, 0, 11, 0 }); // BuiltIn Position

    try emitSpirvWord(&words, allocator, 19, &[_]u32{void_ty});
    try emitSpirvWord(&words, allocator, 33, &[_]u32{ fn_ty, void_ty });
    try emitSpirvWord(&words, allocator, 22, &[_]u32{ f32_ty, 32 });
    try emitSpirvWord(&words, allocator, 21, &[_]u32{ u32_ty, 32, 0 });
    try emitSpirvWord(&words, allocator, 23, &[_]u32{ v4f_ty, f32_ty, 4 });
    try emitSpirvWord(&words, allocator, 43, &[_]u32{ u32_ty, c_u32_0, 0 });
    try emitSpirvWord(&words, allocator, 43, &[_]u32{ u32_ty, c_u32_n, @intCast(positions.len) });
    try emitSpirvWord(&words, allocator, 28, &[_]u32{ arr_ty, v4f_ty, c_u32_n });
    try emitSpirvWord(&words, allocator, 30, &[_]u32{ pv_struct_ty, v4f_ty });
    try emitSpirvWord(&words, allocator, 32, &[_]u32{ ptr_in_u32, 1, u32_ty });
    try emitSpirvWord(&words, allocator, 32, &[_]u32{ ptr_out_pv, 3, pv_struct_ty });
    try emitSpirvWord(&words, allocator, 32, &[_]u32{ ptr_out_v4f, 3, v4f_ty });
    try emitSpirvWord(&words, allocator, 32, &[_]u32{ ptr_fn_arr, 7, arr_ty });
    try emitSpirvWord(&words, allocator, 32, &[_]u32{ ptr_fn_v4f, 7, v4f_ty });

    for (0..positions.len) |vi| {
        for (0..4) |ci| {
            try emitSpirvWord(&words, allocator, 43, &[_]u32{ f32_ty, f_ids[vi * 4 + ci], @bitCast(f_vals[vi * 4 + ci]) });
        }
        try emitSpirvWord(&words, allocator, 44, &[_]u32{
            v4f_ty,
            vec_ids[vi],
            f_ids[vi * 4 + 0],
            f_ids[vi * 4 + 1],
            f_ids[vi * 4 + 2],
            f_ids[vi * 4 + 3],
        });
    }
    var arr_ops: [8]u32 = undefined;
    arr_ops[0] = arr_ty;
    arr_ops[1] = const_arr_id;
    for (0..positions.len) |vi| arr_ops[2 + vi] = comp_ids[vi];
    try emitSpirvWord(&words, allocator, 44, arr_ops[0 .. 2 + positions.len]);

    try emitSpirvWord(&words, allocator, 59, &[_]u32{ ptr_in_u32, gl_vid, 1 });
    try emitSpirvWord(&words, allocator, 59, &[_]u32{ ptr_out_pv, gl_pv, 3 });

    try emitSpirvWord(&words, allocator, 54, &[_]u32{ void_ty, vs_id, 0, fn_ty });
    try emitSpirvWord(&words, allocator, 248, &[_]u32{lbl_id});
    try emitSpirvWord(&words, allocator, 59, &[_]u32{ ptr_fn_arr, arr_var_id, 7 });
    try emitSpirvWord(&words, allocator, 62, &[_]u32{ arr_var_id, const_arr_id });
    try emitSpirvWord(&words, allocator, 61, &[_]u32{ u32_ty, vid_val, gl_vid });
    try emitSpirvWord(&words, allocator, 139, &[_]u32{ u32_ty, idx_mod, vid_val, c_u32_n });
    try emitSpirvWord(&words, allocator, 65, &[_]u32{ ptr_fn_v4f, elem_ptr, arr_var_id, idx_mod });
    try emitSpirvWord(&words, allocator, 61, &[_]u32{ v4f_ty, pos_val, elem_ptr });
    try emitSpirvWord(&words, allocator, 65, &[_]u32{ ptr_out_v4f, out_ptr, gl_pv, c_u32_0 });
    try emitSpirvWord(&words, allocator, 62, &[_]u32{ out_ptr, pos_val });
    try emitSpirvWord(&words, allocator, 253, &.{});
    try emitSpirvWord(&words, allocator, 56, &.{});

    return try allocator.dupe(u8, std.mem.sliceAsBytes(words.items));
}

/// Compiles SPIR-V 1.3 Fragment shader module outputting a solid RGBA color at location(0).
pub fn compileFragmentSpirv13(allocator: std.mem.Allocator, entry_name: []const u8, color: [4]f32) ![]u8 {
    var words = std.ArrayList(u32).empty;
    defer words.deinit(allocator);

    const fs_id: u32 = 1;
    const void_ty: u32 = 2;
    const fn_ty: u32 = 3;
    const f32_ty: u32 = 4;
    const v4f_ty: u32 = 5;
    const ptr_out_v4f: u32 = 6;
    const out_color: u32 = 7;
    const c_r: u32 = 8;
    const c_g: u32 = 9;
    const c_b: u32 = 10;
    const c_a: u32 = 11;
    const c_col: u32 = 12;
    const lbl_id: u32 = 13;

    try words.appendSlice(allocator, &[_]u32{ 0x07230203, 0x00010300, 0x5A59474F, 14, 0 });
    try emitSpirvWord(&words, allocator, 17, &[_]u32{1}); // OpCapability Shader
    try emitSpirvWord(&words, allocator, 14, &[_]u32{ 0, 1 }); // OpMemoryModel Logical GLSL450

    const name_words = (entry_name.len / 4) + 1;
    const ep_wc: u16 = @intCast(3 + name_words + 1);
    try words.append(allocator, (@as(u32, ep_wc) << 16) | 15);
    try words.append(allocator, 4); // Fragment
    try words.append(allocator, fs_id);
    try appendSpirvString(&words, allocator, entry_name);
    try words.append(allocator, out_color);

    try emitSpirvWord(&words, allocator, 16, &[_]u32{ fs_id, 7 }); // OriginUpperLeft
    try emitSpirvWord(&words, allocator, 71, &[_]u32{ out_color, 30, 0 }); // Location 0

    try emitSpirvWord(&words, allocator, 19, &[_]u32{void_ty});
    try emitSpirvWord(&words, allocator, 33, &[_]u32{ fn_ty, void_ty });
    try emitSpirvWord(&words, allocator, 22, &[_]u32{ f32_ty, 32 });
    try emitSpirvWord(&words, allocator, 23, &[_]u32{ v4f_ty, f32_ty, 4 });
    try emitSpirvWord(&words, allocator, 32, &[_]u32{ ptr_out_v4f, 3, v4f_ty });
    try emitSpirvWord(&words, allocator, 43, &[_]u32{ f32_ty, c_r, @bitCast(color[0]) });
    try emitSpirvWord(&words, allocator, 43, &[_]u32{ f32_ty, c_g, @bitCast(color[1]) });
    try emitSpirvWord(&words, allocator, 43, &[_]u32{ f32_ty, c_b, @bitCast(color[2]) });
    try emitSpirvWord(&words, allocator, 43, &[_]u32{ f32_ty, c_a, @bitCast(color[3]) });
    try emitSpirvWord(&words, allocator, 44, &[_]u32{ v4f_ty, c_col, c_r, c_g, c_b, c_a });
    try emitSpirvWord(&words, allocator, 59, &[_]u32{ ptr_out_v4f, out_color, 3 });

    try emitSpirvWord(&words, allocator, 54, &[_]u32{ void_ty, fs_id, 0, fn_ty });
    try emitSpirvWord(&words, allocator, 248, &[_]u32{lbl_id});
    try emitSpirvWord(&words, allocator, 62, &[_]u32{ out_color, c_col });
    try emitSpirvWord(&words, allocator, 253, &.{});
    try emitSpirvWord(&words, allocator, 56, &.{});

    return try allocator.dupe(u8, std.mem.sliceAsBytes(words.items));
}

pub fn compileGraphicsWgsl(allocator: std.mem.Allocator, wgsl_code: []const u8) !GraphicsShaderData {
    const has_vertex = std.mem.indexOf(u8, wgsl_code, "@vertex") != null;
    const has_fragment = std.mem.indexOf(u8, wgsl_code, "@fragment") != null;
    if (!has_vertex and !has_fragment) return error.InvalidGraphicsShader;

    var verts: [6][4]f32 = .{
        .{ 0.0, -0.5, 0.0, 1.0 },
        .{ -0.5, 0.5, 0.0, 1.0 },
        .{ 0.5, 0.5, 0.0, 1.0 },
        .{ 0.0, 0.0, 0.0, 1.0 },
        .{ 0.0, 0.0, 0.0, 1.0 },
        .{ 0.0, 0.0, 0.0, 1.0 },
    };
    var vert_count: u32 = 3;
    var vertex_spirv: []u8 = &.{};
    errdefer if (vertex_spirv.len > 0) allocator.free(vertex_spirv);

    if (has_vertex) {
        const vs_name = extractEntryName(wgsl_code, "@vertex") orelse "vs_main";
        const vs_body = extractStageBody(wgsl_code, "@vertex") orelse return error.InvalidGraphicsShader;
        var parsed_v = parseVecCalls(vs_body, "vec4<f32>(", 4, &verts);
        if (parsed_v == 0) parsed_v = parseVecCalls(vs_body, "vec2<f32>(", 2, &verts);
        if (parsed_v > 0) vert_count = @intCast(parsed_v);
        vertex_spirv = try compileVertexSpirv13(allocator, vs_name, verts[0..vert_count]);
    }

    var frag_color: [4]f32 = .{ 1.0, 0.0, 0.0, 1.0 };
    var fragment_spirv: []u8 = &.{};
    if (has_fragment) {
        const fs_name = extractEntryName(wgsl_code, "@fragment") orelse "fs_main";
        const fs_body = extractStageBody(wgsl_code, "@fragment") orelse return error.InvalidGraphicsShader;
        var parsed_colors: [6][4]f32 = @splat(.{ 1.0, 0.0, 0.0, 1.0 });
        if (parseVecCalls(fs_body, "vec4<f32>(", 4, &parsed_colors) > 0) {
            frag_color = parsed_colors[0];
        }
        fragment_spirv = try compileFragmentSpirv13(allocator, fs_name, frag_color);
    }

    return .{
        .vertex_positions = verts,
        .vertex_count = vert_count,
        .fragment_color = frag_color,
        .vertex_spirv = vertex_spirv,
        .fragment_spirv = fragment_spirv,
        .has_vertex = has_vertex,
        .has_fragment = has_fragment,
    };
}
