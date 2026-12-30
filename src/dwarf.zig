const std = @import("std");
const build_options = @import("build_options");
const module = @import("module.zig");
const types = @import("types.zig");
const dwarf_expr = @import("dwarf_expr.zig");

pub const is_enabled: bool = !build_options.wasm_freestanding_minimal;

pub const DwarfError = dwarf_expr.DwarfError;
pub const DwarfOp = dwarf_expr.DwarfOp;
pub const DwarfLocation = dwarf_expr.DwarfLocation;
pub const ExprEvalContext = dwarf_expr.ExprEvalContext;
pub const evalExpression = dwarf_expr.evalExpression;
pub const pushExprVal = dwarf_expr.pushExprVal;
pub const popExprVal = dwarf_expr.popExprVal;

pub const LineInfo = struct { file: []const u8, line: u32 };
pub const FrameLocation = struct { file: ?[]const u8 = null, line: u32 = 0, function_name: ?[]const u8 = null };
pub const LineEntry = struct { pc: usize, info: LineInfo };
pub const LineSequence = struct { start_pc: usize, end_pc: usize };
pub const AbbrevAttr = struct { at: u64, form: u64, implicit_const: i64 = 0 };
pub const AbbrevKey = struct { table_offset: u64, code: u64 };
pub const AbbrevEntry = struct { code: u64, tag: u64, has_children: bool, attrs: std.ArrayList(AbbrevAttr) };
pub const Die = struct { tag: u64, attrs: std.AutoHashMap(u64, AttrValue), children: std.ArrayList(*Die) };
pub const AttrValue = union(enum) { uint: u64, int: i64, string: []const u8, bytes: []const u8, flag: bool };

pub const DwarfContext = struct {
    allocator: std.mem.Allocator,
    debug_line: []const u8 = &.{},
    debug_info: []const u8 = &.{},
    debug_abbrev: []const u8 = &.{},
    debug_str: []const u8 = &.{},
    debug_line_str: []const u8 = &.{},
    debug_str_offsets: []const u8 = &.{},
    lines: std.AutoHashMap(usize, LineInfo),
    abbrevs: std.AutoHashMap(u64, AbbrevEntry),
    extra_abbrevs: std.AutoHashMap(AbbrevKey, AbbrevEntry),
    dies: std.ArrayList(*Die),
    sorted_lines: std.ArrayList(LineEntry),
    line_sequences: std.ArrayList(LineSequence),
    line_files: std.ArrayList([]const u8),
    interned_strings: std.StringHashMap(void),

    pub fn init(allocator: std.mem.Allocator) DwarfContext {
        return .{
            .allocator = allocator,
            .lines = std.AutoHashMap(usize, LineInfo).init(allocator),
            .abbrevs = std.AutoHashMap(u64, AbbrevEntry).init(allocator),
            .extra_abbrevs = std.AutoHashMap(AbbrevKey, AbbrevEntry).init(allocator),
            .dies = std.ArrayList(*Die).empty,
            .sorted_lines = std.ArrayList(LineEntry).empty,
            .line_sequences = std.ArrayList(LineSequence).empty,
            .line_files = std.ArrayList([]const u8).empty,
            .interned_strings = std.StringHashMap(void).init(allocator),
        };
    }

    fn internString(self: *DwarfContext, s: []const u8) ![]const u8 {
        if (self.interned_strings.getKey(s)) |existing| return existing;
        const dup = try self.allocator.dupe(u8, s);
        errdefer self.allocator.free(dup);
        try self.interned_strings.put(dup, {});
        return dup;
    }

    fn freeDie(self: *DwarfContext, die: *Die) void {
        for (die.children.items) |child| self.freeDie(child);
        die.children.deinit(self.allocator);
        die.attrs.deinit();
        self.allocator.destroy(die);
    }

    pub fn deinit(self: *DwarfContext) void {
        self.lines.deinit();
        self.sorted_lines.deinit(self.allocator);
        self.line_sequences.deinit(self.allocator);
        self.line_files.deinit(self.allocator);
        var str_it = self.interned_strings.keyIterator();
        while (str_it.next()) |key| self.allocator.free(key.*);
        self.interned_strings.deinit();
        var it = self.abbrevs.valueIterator();
        while (it.next()) |a| a.attrs.deinit(self.allocator);
        self.abbrevs.deinit();
        var extra_it = self.extra_abbrevs.valueIterator();
        while (extra_it.next()) |a| a.attrs.deinit(self.allocator);
        self.extra_abbrevs.deinit();
        for (self.dies.items) |die| self.freeDie(die);
        self.dies.deinit(self.allocator);
    }

    pub fn loadFromSections(self: *DwarfContext, sections: []const module.CustomSection) void {
        if (comptime !is_enabled) return;
        for (sections) |sec| {
            if (std.mem.eql(u8, sec.name, ".debug_line")) {
                self.debug_line = sec.data;
            } else if (std.mem.eql(u8, sec.name, ".debug_info")) {
                self.debug_info = sec.data;
            } else if (std.mem.eql(u8, sec.name, ".debug_abbrev")) {
                self.debug_abbrev = sec.data;
            } else if (std.mem.eql(u8, sec.name, ".debug_str")) {
                self.debug_str = sec.data;
            } else if (std.mem.eql(u8, sec.name, ".debug_line_str")) {
                self.debug_line_str = sec.data;
            } else if (std.mem.eql(u8, sec.name, ".debug_str_offsets")) {
                self.debug_str_offsets = sec.data;
            }
        }
    }

    pub fn decodeAll(self: *DwarfContext) !void {
        if (comptime !is_enabled) return;
        try self.decodeAbbrev();
        try self.decodeInfo();
        try self.decodeLineInfo();
    }

    pub fn decodeAbbrev(self: *DwarfContext) !void {
        if (comptime !is_enabled) return;
        if (self.debug_abbrev.len == 0) return;
        const R = std.Io.Reader;
        var reader = R.fixed(self.debug_abbrev);
        while (reader.seek < reader.end) {
            const table_offset: u64 = reader.seek;
            while (reader.seek < reader.end) {
                const code = R.takeLeb128(&reader, u64) catch break;
                if (code == 0) break;
                const tag = try R.takeLeb128(&reader, u64);
                const has_children = (try R.takeByte(&reader)) == 1;
                var attrs = std.ArrayList(AbbrevAttr).empty;
                errdefer attrs.deinit(self.allocator);
                while (reader.seek < reader.end) {
                    const at = try R.takeLeb128(&reader, u64);
                    const form = try R.takeLeb128(&reader, u64);
                    if (at == 0 and form == 0) break;
                    const ic: i64 = if (form == 0x21) try R.takeLeb128(&reader, i64) else 0;
                    try attrs.append(self.allocator, .{ .at = at, .form = form, .implicit_const = ic });
                }
                const entry = AbbrevEntry{ .code = code, .tag = tag, .has_children = has_children, .attrs = attrs };
                if (table_offset == 0) {
                    const gop = try self.abbrevs.getOrPut(code);
                    if (gop.found_existing) gop.value_ptr.attrs.deinit(self.allocator);
                    gop.value_ptr.* = entry;
                } else {
                    const gop = try self.extra_abbrevs.getOrPut(.{ .table_offset = table_offset, .code = code });
                    if (gop.found_existing) gop.value_ptr.attrs.deinit(self.allocator);
                    gop.value_ptr.* = entry;
                }
            }
        }
    }

    pub fn getStringByIndex(self: *const DwarfContext, index: u64, base: u64, offset_size: u8) ?[]const u8 {
        if (self.debug_str_offsets.len == 0) return null;
        const mul_res = @mulWithOverflow(index, @as(u64, offset_size));
        if (mul_res[1] != 0) return null;
        const add_res = @addWithOverflow(base, mul_res[0]);
        if (add_res[1] != 0) return null;
        const final_res = @addWithOverflow(add_res[0], @as(u64, offset_size));
        if (final_res[1] != 0 or final_res[0] > self.debug_str_offsets.len) return null;
        var reader = std.Io.Reader.fixed(self.debug_str_offsets);
        reader.seek = @intCast(add_res[0]);
        const str_offset = if (offset_size == 8)
            std.Io.Reader.takeInt(&reader, u64, .little) catch return null
        else
            std.Io.Reader.takeInt(&reader, u32, .little) catch return null;
        const str_offset_usize = std.math.cast(usize, str_offset) orelse return null;
        return self.getString(str_offset_usize);
    }

    pub fn getStrOffsetsBase(self: *const DwarfContext, cu_index: usize, is_dwarf64: bool) u64 {
        if (self.debug_str_offsets.len == 0) return 0;
        var reader = std.Io.Reader.fixed(self.debug_str_offsets);
        var idx: usize = 0;
        while (reader.seek < reader.end) {
            const start = reader.seek;
            var length: u64 = std.Io.Reader.takeInt(&reader, u32, .little) catch break;
            var is_64 = false;
            if (length == 0xffffffff) {
                is_64 = true;
                length = std.Io.Reader.takeInt(&reader, u64, .little) catch break;
            }
            const header_len: u64 = if (is_64) 16 else 8;
            const array_start_res = @addWithOverflow(start, header_len);
            if (array_start_res[1] != 0 or array_start_res[0] > reader.end) break;
            if (idx == cu_index) return array_start_res[0];
            const start_plus_field = @addWithOverflow(start, if (is_64) @as(usize, 12) else 4);
            if (start_plus_field[1] != 0) break;
            const next_start_res = @addWithOverflow(start_plus_field[0], length);
            if (next_start_res[1] != 0 or next_start_res[0] > reader.end) break;
            reader.seek = @intCast(next_start_res[0]);
            idx += 1;
        }
        return if (is_dwarf64) 16 else 8;
    }

    fn readStrxForm(self: *const DwarfContext, reader: anytype, form: u64, offset_size: u8, str_offsets_base: u64) !?[]const u8 {
        const R = std.Io.Reader;
        const index: u64 = switch (form) {
            0x1a, 0x25 => try R.takeLeb128(reader, u64),
            0x26 => try R.takeByte(reader),
            0x27 => try R.takeInt(reader, u16, .little),
            0x28 => blk: {
                var idx: u32 = 0;
                idx |= @as(u32, try R.takeByte(reader));
                idx |= @as(u32, try R.takeByte(reader)) << 8;
                idx |= @as(u32, try R.takeByte(reader)) << 16;
                break :blk idx;
            },
            0x29 => try R.takeInt(reader, u32, .little),
            else => return error.InvalidFormat,
        };
        return self.getStringByIndex(index, str_offsets_base, offset_size);
    }

    fn readOffsetInt(reader: anytype, size: u8) !u64 {
        return if (size == 8) try std.Io.Reader.takeInt(reader, u64, .little) else try std.Io.Reader.takeInt(reader, u32, .little);
    }

    fn skipSliceBytes(reader: anytype, len: usize) !usize {
        if (len > reader.end - reader.seek) return error.EndOfStream;
        const start = reader.seek;
        reader.seek += len;
        return start;
    }

    fn parseFormValue(
        self: *const DwarfContext,
        section: []const u8,
        reader: *std.Io.Reader,
        form: u64,
        implicit_const: i64,
        address_size: u8,
        offset_size: u8,
        str_offsets_base: u64,
        depth: usize,
    ) !AttrValue {
        if (depth > 10) return error.InvalidFormat;
        const R = std.Io.Reader;
        return switch (form) {
            0x01, 0x10 => .{ .uint = try readOffsetInt(reader, address_size) },
            0x03 => .{ .bytes = section[try skipSliceBytes(reader, try R.takeInt(reader, u16, .little))..reader.seek] },
            0x04 => .{ .bytes = section[try skipSliceBytes(reader, try R.takeInt(reader, u32, .little))..reader.seek] },
            0x05, 0x12 => .{ .uint = try R.takeInt(reader, u16, .little) },
            0x06, 0x13 => .{ .uint = try R.takeInt(reader, u32, .little) },
            0x07, 0x14, 0x20 => .{ .uint = try R.takeInt(reader, u64, .little) },
            0x08 => blk: {
                const start = reader.seek;
                while (reader.seek < reader.end and (try R.takeByte(reader)) != 0) {}
                const end = if (reader.seek > start and section[reader.seek - 1] == 0) reader.seek - 1 else return error.InvalidFormat;
                break :blk .{ .string = section[start..end] };
            },
            0x09, 0x18 => .{ .bytes = section[try skipSliceBytes(reader, try R.takeLeb128(reader, usize))..reader.seek] },
            0x0a => .{ .bytes = section[try skipSliceBytes(reader, try R.takeByte(reader))..reader.seek] },
            0x0b, 0x11 => .{ .uint = try R.takeByte(reader) },
            0x0c => .{ .flag = (try R.takeByte(reader)) != 0 },
            0x0d => .{ .int = try R.takeLeb128(reader, i64) },
            0x0e => .{ .string = self.getString(std.math.cast(usize, try readOffsetInt(reader, offset_size)) orelse return .{ .string = &.{} }) orelse &.{} },
            0x0f, 0x15, 0x1b => .{ .uint = try R.takeLeb128(reader, u64) },
            0x16 => try self.parseFormValue(section, reader, try R.takeLeb128(reader, u64), implicit_const, address_size, offset_size, str_offsets_base, depth + 1),
            0x17 => .{ .uint = try readOffsetInt(reader, offset_size) },
            0x19 => .{ .flag = true },
            0x1e => .{ .bytes = section[try skipSliceBytes(reader, 16)..reader.seek] },
            0x1f => .{ .string = self.getLineString(std.math.cast(usize, try readOffsetInt(reader, offset_size)) orelse return .{ .string = &.{} }) orelse &.{} },
            0x21 => .{ .int = implicit_const },
            0x1a, 0x25...0x29 => .{ .string = (try self.readStrxForm(reader, form, offset_size, str_offsets_base)) orelse &.{} },
            else => error.InvalidFormat,
        };
    }

    const UnitBounds = struct { is_dwarf64: bool, offset_size: u8, end_of_unit: usize };

    fn readUnitBounds(reader: *std.Io.Reader) DwarfError!?UnitBounds {
        const start_of_unit = reader.seek;
        var unit_length: u64 = std.Io.Reader.takeInt(reader, u32, .little) catch return null;
        var is_dwarf64 = false;
        if (unit_length == 0xffffffff) {
            is_dwarf64 = true;
            if (reader.seek + 8 > reader.end) return null;
            unit_length = std.Io.Reader.takeInt(reader, u64, .little) catch return error.EndOfStream;
        }
        const body_start = std.math.add(usize, start_of_unit, if (is_dwarf64) @as(usize, 12) else 4) catch return error.InvalidFormat;
        if (body_start > reader.end) return error.EndOfStream;
        const unit_len_usize = std.math.cast(usize, unit_length) orelse return error.InvalidFormat;
        if (unit_len_usize > reader.end - body_start) return error.EndOfStream;
        return .{
            .is_dwarf64 = is_dwarf64,
            .offset_size = if (is_dwarf64) 8 else 4,
            .end_of_unit = body_start + unit_len_usize,
        };
    }

    pub fn decodeInfo(self: *DwarfContext) !void {
        if (comptime !is_enabled) return;
        if (self.debug_info.len == 0) return;
        const R = std.Io.Reader;
        var reader = R.fixed(self.debug_info);
        var cu_index: usize = 0;

        while (reader.seek + 11 <= reader.end) {
            const bounds = (try readUnitBounds(&reader)) orelse break;
            const version = try R.takeInt(&reader, u16, .little);
            var abbrev_offset: u64 = 0;
            var address_size: u8 = 4;
            if (version >= 5) {
                _ = try R.takeByte(&reader);
                address_size = try R.takeByte(&reader);
                abbrev_offset = try readOffsetInt(&reader, bounds.offset_size);
            } else {
                abbrev_offset = try readOffsetInt(&reader, bounds.offset_size);
                address_size = try R.takeByte(&reader);
            }
            if (reader.seek > bounds.end_of_unit) return error.InvalidFormat;

            var str_offsets_base = self.getStrOffsetsBase(cu_index, bounds.is_dwarf64);
            var stack: [64]*Die = @splat(undefined);
            var stack_depth: usize = 0;

            while (reader.seek < bounds.end_of_unit) {
                const abbrev_code = try R.takeLeb128(&reader, u64);
                if (abbrev_code == 0) {
                    if (stack_depth > 0) stack_depth -= 1;
                    continue;
                }
                const entry = (if (abbrev_offset == 0)
                    self.abbrevs.get(abbrev_code)
                else
                    self.extra_abbrevs.get(.{ .table_offset = abbrev_offset, .code = abbrev_code })) orelse return error.InvalidFormat;

                const die = try self.allocator.create(Die);
                die.* = .{ .tag = entry.tag, .attrs = std.AutoHashMap(u64, AttrValue).init(self.allocator), .children = std.ArrayList(*Die).empty };
                errdefer {
                    die.attrs.deinit();
                    die.children.deinit(self.allocator);
                    self.allocator.destroy(die);
                }

                var high_pc_rel = false;
                for (entry.attrs.items) |attr| {
                    const val = try self.parseFormValue(self.debug_info, &reader, attr.form, attr.implicit_const, address_size, bounds.offset_size, str_offsets_base, 0);
                    try die.attrs.put(attr.at, val);
                    if (attr.at == 0x12 and attr.form != 0x01 and val == .uint) high_pc_rel = true;
                    if (attr.at == 0x72 and val == .uint) str_offsets_base = val.uint;
                }
                if (high_pc_rel) {
                    if (die.attrs.get(0x11)) |low_val| if (low_val == .uint) {
                        if (die.attrs.getPtr(0x12)) |hp| hp.* = .{ .uint = low_val.uint +% hp.uint };
                    };
                }
                if (entry.has_children and stack_depth >= 64) return error.InvalidFormat;
                if (stack_depth > 0) try stack[stack_depth - 1].children.append(self.allocator, die) else try self.dies.append(self.allocator, die);
                if (entry.has_children) {
                    stack[stack_depth] = die;
                    stack_depth += 1;
                }
            }
            reader.seek = bounds.end_of_unit;
            cu_index += 1;
        }
    }

    pub fn getString(self: *const DwarfContext, offset: usize) ?[]const u8 {
        if (offset >= self.debug_str.len) return null;
        var end = offset;
        while (end < self.debug_str.len and self.debug_str[end] != 0) : (end += 1) {}
        return self.debug_str[offset..end];
    }

    pub fn getLineString(self: *const DwarfContext, offset: usize) ?[]const u8 {
        if (offset >= self.debug_line_str.len) return null;
        var end = offset;
        while (end < self.debug_line_str.len and self.debug_line_str[end] != 0) : (end += 1) {}
        return self.debug_line_str[offset..end];
    }

    fn readHeaderNullString(hr: *std.Io.Reader, data: []const u8) !?[]const u8 {
        const start = hr.seek;
        if ((try std.Io.Reader.takeByte(hr)) == 0) return null;
        while (hr.seek < hr.end) {
            if ((try std.Io.Reader.takeByte(hr)) == 0) return data[start .. hr.seek - 1];
        }
        return error.InvalidFormat;
    }

    fn minFormBytes(form: u64, address_size: u8, offset_size: u8) DwarfError!usize {
        return switch (form) {
            0x19, 0x21 => 0, // DW_FORM_flag_present, DW_FORM_implicit_const
            0x01, 0x10 => if (address_size == 8) 8 else 4,
            0x0e, 0x17, 0x1f => if (offset_size == 8) 8 else 4,
            0x03, 0x05, 0x12, 0x27 => 2,
            0x04, 0x06, 0x13, 0x29 => 4,
            0x07, 0x14, 0x20 => 8,
            0x1e => 16,
            0x28 => 3,
            0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d, 0x0f, 0x11, 0x15, 0x16, 0x18, 0x1a, 0x1b, 0x25, 0x26 => 1,
            else => error.InvalidFormat,
        };
    }

    fn minEntryBytes(fmts: []const AbbrevAttr, address_size: u8, offset_size: u8) DwarfError!usize {
        var total: usize = 0;
        for (fmts) |fmt| {
            const cost = try minFormBytes(fmt.form, address_size, offset_size);
            total = std.math.add(usize, total, cost) catch return error.InvalidFormat;
        }
        return total;
    }

    fn checkCountFits(count: u64, fmts: []const AbbrevAttr, remaining: usize, address_size: u8, offset_size: u8) DwarfError!void {
        if (count == 0) return;
        const min_bytes = try minEntryBytes(fmts, address_size, offset_size);
        if (min_bytes == 0) return error.InvalidFormat;
        if (count > @as(u64, remaining / min_bytes)) return error.InvalidFormat;
    }

    pub fn decodeLineInfo(self: *DwarfContext) !void {
        if (comptime !is_enabled) return;
        if (self.debug_line.len == 0) return;
        self.line_sequences.clearRetainingCapacity();
        const R = std.Io.Reader;
        var reader = R.fixed(self.debug_line);
        var cu_index: usize = 0;

        while (reader.seek + 12 <= reader.end) {
            const bounds = (try readUnitBounds(&reader)) orelse break;
            const version = try R.takeInt(&reader, u16, .little);
            var addr_size: u8 = 8;
            if (version >= 5) {
                if (reader.seek + 2 > bounds.end_of_unit) return error.InvalidFormat;
                addr_size = try R.takeByte(&reader);
                _ = try R.takeByte(&reader);
            }
            const header_length = if (bounds.is_dwarf64)
                std.math.cast(usize, try R.takeInt(&reader, u64, .little)) orelse return error.InvalidFormat
            else
                @as(usize, try R.takeInt(&reader, u32, .little));
            if (reader.seek > bounds.end_of_unit or header_length > bounds.end_of_unit - reader.seek) return error.InvalidFormat;
            const header_end = reader.seek + header_length;

            var hr = R.fixed(self.debug_line[0..header_end]);
            hr.seek = reader.seek;
            _ = try R.takeByte(&hr);
            _ = try R.takeByte(&hr);
            _ = try R.takeByte(&hr);
            const line_base = try R.takeByteSigned(&hr);
            const line_range = try R.takeByte(&hr);
            const opcode_base = try R.takeByte(&hr);
            if (opcode_base == 0) return error.InvalidFormat;

            var std_op_lengths: [256]u8 = @splat(0);
            var skipped: usize = 0;
            while (skipped < @as(usize, opcode_base) - 1 and hr.seek < header_end) : (skipped += 1) {
                std_op_lengths[skipped + 1] = try R.takeByte(&hr);
            }

            var file_names = std.ArrayList([]const u8).empty;
            defer file_names.deinit(self.allocator);

            if (version >= 5) {
                const str_offsets_base = self.getStrOffsetsBase(cu_index, bounds.is_dwarf64);
                var dir_fmts: [32]AbbrevAttr = undefined;
                const dir_fmt_count = try R.takeByte(&hr);
                if (dir_fmt_count > dir_fmts.len) return error.InvalidFormat;
                for (0..dir_fmt_count) |i| dir_fmts[i] = .{ .at = try R.takeLeb128(&hr, u64), .form = try R.takeLeb128(&hr, u64) };
                const dirs_count = try R.takeLeb128(&hr, u64);
                try checkCountFits(dirs_count, dir_fmts[0..dir_fmt_count], header_end - hr.seek, addr_size, bounds.offset_size);
                var d_idx: u64 = 0;
                while (d_idx < dirs_count) : (d_idx += 1) {
                    const before_seek = hr.seek;
                    if (before_seek >= header_end) return error.InvalidFormat;
                    for (dir_fmts[0..dir_fmt_count]) |fmt| _ = try self.parseFormValue(self.debug_line, &hr, fmt.form, 0, addr_size, bounds.offset_size, str_offsets_base, 0);
                    if (hr.seek <= before_seek) return error.InvalidFormat;
                }
                var file_fmts: [32]AbbrevAttr = undefined;
                const file_fmt_count = try R.takeByte(&hr);
                if (file_fmt_count > file_fmts.len) return error.InvalidFormat;
                for (0..file_fmt_count) |i| file_fmts[i] = .{ .at = try R.takeLeb128(&hr, u64), .form = try R.takeLeb128(&hr, u64) };
                const files_count = try R.takeLeb128(&hr, u64);
                try checkCountFits(files_count, file_fmts[0..file_fmt_count], header_end - hr.seek, addr_size, bounds.offset_size);
                var f_idx: u64 = 0;
                while (f_idx < files_count) : (f_idx += 1) {
                    const before_seek = hr.seek;
                    if (before_seek >= header_end) return error.InvalidFormat;
                    var path_slice: []const u8 = "source";
                    for (file_fmts[0..file_fmt_count]) |fmt| {
                        const val = try self.parseFormValue(self.debug_line, &hr, fmt.form, 0, addr_size, bounds.offset_size, str_offsets_base, 0);
                        if (fmt.at == 0x01 and val == .string and val.string.len > 0) path_slice = val.string;
                    }
                    if (hr.seek <= before_seek) return error.InvalidFormat;
                    const owned = try self.internString(path_slice);
                    try file_names.append(self.allocator, owned);
                    try self.line_files.append(self.allocator, owned);
                }
            } else {
                while (hr.seek < header_end) {
                    if ((try readHeaderNullString(&hr, self.debug_line)) == null) break;
                }
                while (hr.seek < header_end) {
                    const name = (try readHeaderNullString(&hr, self.debug_line)) orelse break;
                    const owned = try self.internString(name);
                    try file_names.append(self.allocator, owned);
                    try self.line_files.append(self.allocator, owned);
                    for (0..3) |_| {
                        if (hr.seek >= header_end) return error.InvalidFormat;
                        _ = try R.takeLeb128(&hr, u64);
                    }
                }
            }

            reader.seek = header_end;
            var address: usize = 0;
            var file_idx: u64 = 1;
            var line: i32 = 1;
            var seq_start: ?usize = null;
            var seq_max_pc: usize = 0;
            const currentFileName = struct {
                fn resolve(files: []const []const u8, idx: u64, ver: u16) []const u8 {
                    if (ver >= 5) {
                        if (idx < files.len and files[@intCast(idx)].len > 0) return files[@intCast(idx)];
                    } else if (idx >= 1 and idx <= files.len and files[@intCast(idx - 1)].len > 0) return files[@intCast(idx - 1)];
                    return "source";
                }
            }.resolve;

            while (reader.seek < bounds.end_of_unit) {
                const opcode = try R.takeByte(&reader);
                if (opcode == 0) {
                    const op_len = try R.takeLeb128(&reader, usize);
                    if (op_len == 0) return error.InvalidFormat;
                    if (op_len > bounds.end_of_unit - reader.seek) return error.EndOfStream;
                    const payload_len = op_len - 1;
                    const ext_op = try R.takeByte(&reader);
                    const ext_end = reader.seek + payload_len;
                    if (ext_op == 1) {
                        if (seq_start) |s_pc| {
                            try self.line_sequences.append(self.allocator, .{ .start_pc = s_pc, .end_pc = @max(seq_max_pc, address) });
                        }
                        seq_start = null;
                        seq_max_pc = 0;
                        address = 0;
                        file_idx = 1;
                        line = 1;
                    } else if (ext_op == 2) {
                        if (payload_len == 8) {
                            address = std.math.cast(usize, try R.takeInt(&reader, u64, .little)) orelse return error.InvalidFormat;
                        } else if (payload_len == 4) {
                            address = @intCast(try R.takeInt(&reader, u32, .little));
                        }
                        seq_start = seq_start orelse address;
                        seq_max_pc = @max(seq_max_pc, address);
                    }
                    reader.seek = ext_end;
                } else if (opcode < opcode_base) {
                    switch (opcode) {
                        1 => {
                            seq_start = seq_start orelse address;
                            seq_max_pc = @max(seq_max_pc, address);
                            try self.lines.put(address, .{ .file = currentFileName(file_names.items, file_idx, version), .line = @intCast(@max(0, line)) });
                        },
                        2 => address = std.math.add(usize, address, try R.takeLeb128(&reader, usize)) catch return error.InvalidFormat,
                        3 => line = std.math.add(i32, line, try R.takeLeb128(&reader, i32)) catch return error.InvalidFormat,
                        4 => file_idx = try R.takeLeb128(&reader, u64),
                        8 => {
                            if (line_range == 0) return error.InvalidFormat;
                            const adj: u32 = 255 - @as(u32, opcode_base);
                            address = std.math.add(usize, address, adj / @as(u32, line_range)) catch return error.InvalidFormat;
                        },
                        9 => address = std.math.add(usize, address, try R.takeInt(&reader, u16, .little)) catch return error.InvalidFormat,
                        else => for (0..std_op_lengths[opcode]) |_| {
                            _ = try R.takeLeb128(&reader, u64);
                        },
                    }
                } else {
                    if (line_range == 0) return error.InvalidFormat;
                    const adj: u32 = @as(u32, opcode) - @as(u32, opcode_base);
                    address = std.math.add(usize, address, adj / @as(u32, line_range)) catch return error.InvalidFormat;
                    line = std.math.add(i32, line, @as(i32, @intCast(adj % @as(u32, line_range))) + @as(i32, line_base)) catch return error.InvalidFormat;
                    seq_start = seq_start orelse address;
                    seq_max_pc = @max(seq_max_pc, address);
                    try self.lines.put(address, .{ .file = currentFileName(file_names.items, file_idx, version), .line = @intCast(@max(0, line)) });
                }
            }
            if (seq_start) |s_pc| {
                try self.line_sequences.append(self.allocator, .{ .start_pc = s_pc, .end_pc = @max(seq_max_pc, address) });
            }
            reader.seek = bounds.end_of_unit;
            cu_index += 1;
        }

        self.sorted_lines.clearRetainingCapacity();
        var it = self.lines.iterator();
        while (it.next()) |entry| try self.sorted_lines.append(self.allocator, .{ .pc = entry.key_ptr.*, .info = entry.value_ptr.* });
        std.sort.block(LineEntry, self.sorted_lines.items, {}, struct {
            fn cmp(_: void, lhs: LineEntry, rhs: LineEntry) bool {
                return lhs.pc < rhs.pc;
            }
        }.cmp);
    }

    pub fn resolveSymbol(self: *const DwarfContext, pc: usize) ?LineInfo {
        if (comptime !is_enabled) return null;
        if (self.sorted_lines.items.len > 0) {
            const in_seq = if (self.line_sequences.items.len == 0) true else blk: {
                for (self.line_sequences.items) |seq| {
                    if (pc >= seq.start_pc and pc <= seq.end_pc) break :blk true;
                }
                break :blk false;
            };
            if (in_seq) {
                var low: usize = 0;
                var high: usize = self.sorted_lines.items.len;
                while (low < high) {
                    const mid = low + (high - low) / 2;
                    if (self.sorted_lines.items[mid].pc <= pc) low = mid + 1 else high = mid;
                }
                if (low > 0) return self.sorted_lines.items[low - 1].info;
            }
        }
        return self.resolveDeclFromInfo(pc);
    }

    fn dieMatchesPc(die: *const Die, pc: usize) bool {
        const low_val = die.attrs.get(0x11) orelse return false;
        if (low_val != .uint) return false;
        const low_pc = low_val.uint;
        const high_pc = if (die.attrs.get(0x12)) |hv| (if (hv == .uint) hv.uint else low_pc +| 1) else low_pc +| 1;
        return pc >= low_pc and pc < high_pc;
    }

    fn findSubprogramDie(dies: []const *Die, pc: usize) ?*const Die {
        for (dies) |die| {
            if (die.tag == 0x2e and dieMatchesPc(die, pc)) return die;
            if (findSubprogramDie(die.children.items, pc)) |found| return found;
        }
        return null;
    }

    fn resolveDeclFromInfo(self: *const DwarfContext, pc: usize) ?LineInfo {
        const sub = findSubprogramDie(self.dies.items, pc) orelse return null;
        const decl_line: u32 = if (sub.attrs.get(0x3b)) |v| (if (v == .uint) std.math.cast(u32, v.uint) orelse 0 else 0) else 0;
        if (decl_line == 0) return null;
        var file: []const u8 = "source";
        if (sub.attrs.get(0x3a)) |df| {
            if (df == .uint and df.uint > 0 and df.uint <= self.line_files.items.len) file = self.line_files.items[@intCast(df.uint - 1)];
        } else if (self.dies.items.len > 0) {
            if (self.dies.items[0].attrs.get(0x03)) |cu_name| {
                if (cu_name == .string and cu_name.string.len > 0) file = cu_name.string;
            }
        }
        return .{ .file = file, .line = decl_line };
    }

    pub fn resolveSubprogram(self: *const DwarfContext, pc: usize) ?[]const u8 {
        if (comptime !is_enabled) return null;
        const sub = findSubprogramDie(self.dies.items, pc) orelse return null;
        if (sub.attrs.get(0x03)) |v| if (v == .string and v.string.len > 0) return v.string;
        if (sub.attrs.get(0x6e)) |v| if (v == .string and v.string.len > 0) return v.string;
        return null;
    }

    pub fn resolveFrameInfo(self: *const DwarfContext, pc: usize) ?FrameLocation {
        if (comptime !is_enabled) return null;
        const line_info = self.resolveSymbol(pc);
        const func_name = self.resolveSubprogram(pc);
        if (line_info == null and func_name == null) return null;
        return .{
            .file = if (line_info) |li| li.file else null,
            .line = if (line_info) |li| li.line else 0,
            .function_name = func_name,
        };
    }

    pub fn resolveVariableLocation(self: *const DwarfContext, pc: ?usize, var_name: []const u8, eval_ctx: ExprEvalContext) DwarfError!?DwarfLocation {
        if (comptime !is_enabled) return null;
        return resolveVariableInDies(self.dies.items, pc, var_name, eval_ctx);
    }

    fn resolveVariableInDies(dies: []const *Die, pc: ?usize, var_name: []const u8, eval_ctx: ExprEvalContext) DwarfError!?DwarfLocation {
        for (dies) |die| {
            var next_ctx = eval_ctx;
            if (die.tag == 0x2e) {
                if (pc) |target_pc| if (!dieMatchesPc(die, target_pc)) continue;
                if (next_ctx.frame_base == null) {
                    if (die.attrs.get(0x40)) |fb_attr| if (fb_attr == .bytes) {
                        const fb_loc = try evalExpression(fb_attr.bytes, eval_ctx);
                        next_ctx.frame_base = switch (fb_loc) {
                            .address, .value => |v| v,
                            .register => |r| try eval_ctx.readRegister(r),
                            .empty => null,
                        };
                    };
                }
            }
            if (die.tag == 0x34 or die.tag == 0x05) {
                if (die.attrs.get(0x03)) |na| if (na == .string and std.mem.eql(u8, na.string, var_name)) {
                    if (die.attrs.get(0x02)) |la| if (la == .bytes) return try evalExpression(la.bytes, next_ctx);
                };
            }
            if (try resolveVariableInDies(die.children.items, pc, var_name, next_ctx)) |loc| return loc;
        }
        return null;
    }

    pub fn formatStackDump(self: *const DwarfContext, pcs: []const usize, writer: anytype) !void {
        if (comptime !is_enabled) {
            for (pcs, 0..) |pc, i| try writer.print("  #{d}: 0x{x} (dwarf disabled)\n", .{ i, pc });
            return;
        }
        for (pcs, 0..) |pc, i| {
            const frame = self.resolveFrameInfo(pc) orelse {
                try writer.print("  #{d}: 0x{x} (no debug info)\n", .{ i, pc });
                continue;
            };
            if (frame.function_name != null and frame.file != null) {
                try writer.print("  #{d}: 0x{x} in {s} at {s}:{d}\n", .{ i, pc, frame.function_name.?, frame.file.?, frame.line });
            } else if (frame.file != null) {
                try writer.print("  #{d}: 0x{x} at {s}:{d}\n", .{ i, pc, frame.file.?, frame.line });
            } else if (frame.function_name != null) {
                try writer.print("  #{d}: 0x{x} in {s}\n", .{ i, pc, frame.function_name.? });
            } else {
                try writer.print("  #{d}: 0x{x} (no debug info)\n", .{ i, pc });
            }
        }
    }

    pub fn formatCoreProfileEntry(self: *const DwarfContext, pc: usize, samples: u64, writer: anytype) !void {
        if (comptime !is_enabled) return try writer.print("0x{x} {d}\n", .{ pc, samples });
        if (self.resolveFrameInfo(pc)) |frame| {
            try writer.print("0x{x} {d} {s}:{d} ({s})\n", .{ pc, samples, frame.file orelse "unknown", frame.line, frame.function_name orelse "unknown" });
        } else {
            try writer.print("0x{x} {d} (no debug info)\n", .{ pc, samples });
        }
    }
};
