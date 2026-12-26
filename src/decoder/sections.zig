//! sections.zig — WASM section decoders (Type, Import, Code, Data, etc.)

const std = @import("std");
const types = @import("../types.zig");
const errors = @import("../errors.zig");
const module = @import("../module.zig");
const decoder_mod = @import("../decoder.zig");

const WasmError = errors.WasmError;
const Module = module.Module;

pub fn decodeTypeSection(dec: anytype, mod: *Module) WasmError!void {
    const count = try dec.readVarUint(u32);
    if (count > dec.data.len - dec.pos) return error.MalformedSection;
    if (count > 1000000) return error.IntegerOverflow;

    var types_list = std.ArrayList(types.CompositeType).empty;
    errdefer {
        for (types_list.items) |*t| {
            t.deinit(mod.allocator);
        }
        types_list.deinit(mod.allocator);
    }

    var rec_group_counter: u32 = 0;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        dec.module_types = types_list.items;
        const peek = try dec.readByte();
        if (peek == 0x4E) {
            rec_group_counter += 1;
            const rec_count = try dec.readVarUint(u32);
            if (rec_count > 100000) return error.IntegerOverflow;
            if (rec_count > dec.data.len - dec.pos) return error.MalformedSection;
            var r: u32 = 0;
            while (r < rec_count) : (r += 1) {
                dec.module_types = types_list.items;
                try decodeSubOrSingleType(dec, &types_list, mod.allocator, rec_group_counter);
            }
        } else {
            dec.pos -= 1;
            rec_group_counter += 1;
            try decodeSubOrSingleType(dec, &types_list, mod.allocator, rec_group_counter);
        }
    }
    mod.types = types_list.toOwnedSlice(mod.allocator) catch return error.OutOfMemory;
}

fn decodeSubOrSingleType(dec: anytype, types_list: *std.ArrayList(types.CompositeType), allocator: std.mem.Allocator, rec_group_id: u32) WasmError!void {
    const peek = try dec.readByte();
    var is_final = true;
    var super_types: []u32 = &.{};

    if (peek == 0x50 or peek == 0x4F) {
        is_final = (peek == 0x4F);
        const super_count = try dec.readVarUint(u32);
        if (super_count > 10000) return error.IntegerOverflow;
        if (super_count > dec.data.len - dec.pos) return error.MalformedSection;
        super_types = try allocator.alloc(u32, super_count);
        errdefer allocator.free(super_types);

        for (super_types) |*st| {
            st.* = try dec.readVarUint(u32);
        }
    } else {
        dec.pos -= 1;
    }

    try decodeSingleType(dec, types_list, allocator, super_types, is_final, rec_group_id);
}

fn decodeSingleType(
    dec: anytype,
    types_list: *std.ArrayList(types.CompositeType),
    allocator: std.mem.Allocator,
    super_types: []const u32,
    is_final: bool,
    rec_group_id: u32,
) WasmError!void {
    const form = try dec.readByte();
    switch (form) {
        0x60 => {
            const param_count = try dec.readVarUint(u32);
            if (param_count > dec.data.len - dec.pos) return error.MalformedSection;
            if (param_count > 100000) return error.IntegerOverflow;

            const params = try allocator.alloc(types.ValType, param_count);
            errdefer allocator.free(params);
            const param_metas = try allocator.alloc(types.RefMeta, param_count);
            errdefer allocator.free(param_metas);

            for (params, param_metas) |*p, *pm| {
                const vx = try dec.readValTypeEx();
                p.* = vx.vt;
                pm.* = vx.meta;
            }

            const result_count = try dec.readVarUint(u32);
            if (result_count > dec.data.len - dec.pos) return error.MalformedSection;
            if (result_count > 100000) return error.IntegerOverflow;

            const results = try allocator.alloc(types.ValType, result_count);
            errdefer allocator.free(results);
            const result_metas = try allocator.alloc(types.RefMeta, result_count);
            errdefer allocator.free(result_metas);

            for (results, result_metas) |*r, *rm| {
                const vx = try dec.readValTypeEx();
                r.* = vx.vt;
                rm.* = vx.meta;
            }

            try types_list.append(allocator, .{
                .def = .{ .func = .{
                    .params = params,
                    .results = results,
                    .param_metas = param_metas,
                    .result_metas = result_metas,
                } },
                .super_types = super_types,
                .is_final = is_final,
                .rec_group_id = rec_group_id,
            });
        },
        0x5F => {
            const field_count = try dec.readVarUint(u32);
            if (field_count > 100000) return error.IntegerOverflow;
            if (field_count > (dec.data.len - dec.pos) / 2) return error.MalformedSection;

            const fields = try allocator.alloc(types.FieldType, field_count);
            errdefer allocator.free(fields);

            for (fields) |*f| {
                f.* = try dec.readFieldType();
            }

            try types_list.append(allocator, .{
                .def = .{ .struct_type = .{ .fields = fields } },
                .super_types = super_types,
                .is_final = is_final,
                .rec_group_id = rec_group_id,
            });
        },
        0x5E => {
            const element = try dec.readFieldType();

            try types_list.append(allocator, .{
                .def = .{ .array = .{ .element = element } },
                .super_types = super_types,
                .is_final = is_final,
                .rec_group_id = rec_group_id,
            });
        },
        else => return error.MalformedSection,
    }
}

pub fn decodeImportSection(dec: anytype, mod: *Module) WasmError!void {
    const count = try dec.readVarUint(u32);
    if (count > 100000) return error.IntegerOverflow;
    if (count > (dec.data.len - dec.pos) / 4) return error.MalformedSection;

    const imports_list = try mod.allocator.alloc(module.Import, count);
    for (imports_list) |*imp| {
        imp.module = &.{};
        imp.name = &.{};
    }
    mod.imports = imports_list;

    for (imports_list) |*imp| {
        imp.module = try dec.readNameAlloc(mod.allocator);
        imp.name = try dec.readNameAlloc(mod.allocator);
        const kind = try dec.readByte();
        switch (kind) {
            0x00 => {
                const type_idx = try dec.readVarUint(u32);
                imp.desc = .{ .func = type_idx };
            },
            0x01 => {
                const table_type = try dec.readTableType();
                imp.desc = .{ .table = table_type };
            },
            0x02 => {
                const memory_type = try dec.readMemoryType();
                imp.desc = .{ .memory = memory_type };
            },
            0x03 => {
                const global_type = try dec.readGlobalType();
                imp.desc = .{ .global = global_type };
            },
            0x04 => {
                const attribute = try dec.readByte();
                const type_idx = try dec.readVarUint(u32);
                imp.desc = .{ .tag = .{ .attribute = attribute, .type_idx = type_idx } };
            },
            else => return error.MalformedSection,
        }
    }
}

pub fn decodeFunctionSection(dec: anytype, mod: *Module) WasmError!void {
    const count = try dec.readVarUint(u32);
    if (count > 100000) return error.IntegerOverflow;
    if (count > dec.data.len - dec.pos) return error.MalformedSection;

    const functions_list = try mod.allocator.alloc(u32, count);
    mod.functions = functions_list;

    for (functions_list) |*func_idx| {
        func_idx.* = try dec.readVarUint(u32);
    }
}

pub fn decodeTableSection(dec: anytype, mod: *Module) WasmError!void {
    const count = try dec.readVarUint(u32);
    if (count > 100000) return error.IntegerOverflow;
    if (count > (dec.data.len - dec.pos) / 3) return error.MalformedSection;

    const tables_list = try mod.allocator.alloc(module.TableType, count);
    for (tables_list) |*table| {
        table.* = .{ .ref_type = .funcref, .limits = .{ .min = 0 } };
    }
    mod.tables = tables_list;

    for (tables_list) |*table| {
        const peek = try dec.readByte();
        if (peek == 0x40) {
            const zero = try dec.readByte();
            if (zero != 0x00) return error.MalformedSection;
            table.* = try dec.readTableType();
            table.has_init_expr = true;
            table.init_expr = try dec.readInitExprAlloc(mod.allocator);
        } else {
            dec.pos -= 1;
            table.* = try dec.readTableType();
        }
    }
}

pub fn decodeMemorySection(dec: anytype, mod: *Module) WasmError!void {
    const count = try dec.readVarUint(u32);
    if (count > 100000) return error.IntegerOverflow;
    if (count > (dec.data.len - dec.pos) / 2) return error.MalformedSection;

    const memories_list = try mod.allocator.alloc(module.MemoryType, count);
    mod.memories = memories_list;

    for (memories_list) |*mem| {
        mem.* = try dec.readMemoryType();
    }
}

pub fn decodeGlobalSection(dec: anytype, mod: *Module) WasmError!void {
    const count = try dec.readVarUint(u32);
    if (count > 100000) return error.IntegerOverflow;
    if (count > (dec.data.len - dec.pos) / 4) return error.MalformedSection;

    const globals_list = try mod.allocator.alloc(module.Global, count);
    for (globals_list) |*g| {
        g.init_expr = &.{};
    }
    mod.globals = globals_list;

    for (globals_list) |*g| {
        g.type = try dec.readGlobalType();
        g.init_expr = try dec.readInitExprAlloc(mod.allocator);
    }
}

pub fn decodeExportSection(dec: anytype, mod: *Module) WasmError!void {
    const count = try dec.readVarUint(u32);
    if (count > 100000) return error.IntegerOverflow;
    if (count > (dec.data.len - dec.pos) / 3) return error.MalformedSection;

    const exports_list = try mod.allocator.alloc(module.Export, count);
    for (exports_list) |*exp| {
        exp.name = &.{};
    }
    mod.exports = exports_list;

    for (exports_list) |*exp| {
        exp.name = try dec.readNameAlloc(mod.allocator);
        const kind = try dec.readByte();
        const index = try dec.readVarUint(u32);
        switch (kind) {
            0x00 => exp.desc = .{ .func = index },
            0x01 => exp.desc = .{ .table = index },
            0x02 => exp.desc = .{ .memory = index },
            0x03 => exp.desc = .{ .global = index },
            0x04 => exp.desc = .{ .tag = index },
            else => return error.MalformedSection,
        }
    }
}

pub fn decodeStartSection(dec: anytype, mod: *Module) WasmError!void {
    const index = try dec.readVarUint(u32);
    mod.start = index;
}

pub fn decodeElementSection(dec: anytype, mod: *Module) WasmError!void {
    const count = try dec.readVarUint(u32);
    if (count > 100000) return error.IntegerOverflow;
    if (count > (dec.data.len - dec.pos) / 2) return error.MalformedSection;

    const elements_list = try mod.allocator.alloc(module.Element, count);
    for (elements_list) |*el| {
        el.offset_expr = &.{};
        el.func_indices = &.{};
        el.is_null = &.{};
        el.init_exprs = &.{};
        el.ref_type = .funcref;
        el.ref_meta = .{};
        el.passive = false;
        el.declarative = false;
    }
    mod.elements = elements_list;

    for (elements_list) |*el| {
        const kind = try dec.readVarUint(u32);
        switch (kind) {
            0 => {
                el.table_index = 0;
                el.passive = false;
                el.offset_expr = try dec.readInitExprAlloc(mod.allocator);
            },
            1 => {
                el.table_index = 0;
                el.passive = true;
                const elemkind = try dec.readByte();
                if (elemkind != 0x00) return error.MalformedSection;
            },
            2 => {
                el.table_index = try dec.readVarUint(u32);
                el.passive = false;
                el.offset_expr = try dec.readInitExprAlloc(mod.allocator);
                const elemkind = try dec.readByte();
                if (elemkind != 0x00) return error.MalformedSection;
            },
            3 => {
                el.table_index = 0;
                el.passive = true;
                el.declarative = true;
                const elemkind = try dec.readByte();
                if (elemkind != 0x00) return error.MalformedSection;
            },
            4 => {
                el.table_index = 0;
                el.passive = false;
                el.offset_expr = try dec.readInitExprAlloc(mod.allocator);
            },
            5 => {
                el.table_index = 0;
                el.passive = true;
                const rtx = try dec.readRefTypeEx();
                el.ref_type = rtx.rt;
                el.ref_meta = rtx.meta;
            },
            6 => {
                el.table_index = try dec.readVarUint(u32);
                el.passive = false;
                el.offset_expr = try dec.readInitExprAlloc(mod.allocator);
                const rtx = try dec.readRefTypeEx();
                el.ref_type = rtx.rt;
                el.ref_meta = rtx.meta;
            },
            7 => {
                el.table_index = 0;
                el.passive = true;
                el.declarative = true;
                const rtx = try dec.readRefTypeEx();
                el.ref_type = rtx.rt;
                el.ref_meta = rtx.meta;
            },
            else => return error.MalformedSection,
        }

        const num_elems = try dec.readVarUint(u32);
        if (num_elems > dec.data.len - dec.pos) return error.MalformedSection;
        if (num_elems > 100000) return error.IntegerOverflow;

        const func_indices = try mod.allocator.alloc(u32, num_elems);
        el.func_indices = func_indices;

        if (kind < 4) {
            for (func_indices) |*idx| {
                idx.* = try dec.readVarUint(u32);
            }
        } else {
            const is_null = try mod.allocator.alloc(bool, num_elems);
            el.is_null = is_null;
            const init_exprs = try mod.allocator.alloc([]const u8, num_elems);
            @memset(init_exprs, &.{});
            el.init_exprs = init_exprs;
            for (func_indices, 0..) |*idx, elem_i| {
                const expr = try dec.readInitExprAlloc(mod.allocator);
                init_exprs[elem_i] = expr;
                if (expr.len >= 2 and expr[0] == 0xD2) {
                    var sub_dec = decoder_mod.Decoder.init(expr[1..]);
                    idx.* = sub_dec.readVarUint(u32) catch 0;
                    is_null[elem_i] = false;
                } else {
                    idx.* = 0;
                    is_null[elem_i] = expr.len >= 2 and expr[0] == 0xD0;
                }
            }
        }
    }
}

pub fn decodeCodeSection(dec: anytype, mod: *Module) WasmError!void {
    const count = try dec.readVarUint(u32);
    if (count > 100000) return error.IntegerOverflow;
    if (count > (dec.data.len - dec.pos) / 3) return error.MalformedSection;

    const codes_list = try mod.allocator.alloc(module.FuncBody, count);
    for (codes_list) |*code| {
        code.locals = &.{};
        code.code = &.{};
        code.non_escaping_pcs = null;
    }
    mod.codes = codes_list;

    const Helper = struct {
        const FuncJob = struct {
            body_bytes: []const u8,
            code_ptr: *module.FuncBody,
        };

        fn decodeFuncBody(allocator: std.mem.Allocator, mod_types: []const types.CompositeType, body_bytes: []const u8, code: *module.FuncBody) WasmError!void {
            var body_dec = decoder_mod.Decoder.init(body_bytes);
            body_dec.module_types = mod_types;
            const locals_block_count = try body_dec.readVarUint(u32);
            if (locals_block_count > 10000) return error.IntegerOverflow;
            if (locals_block_count > (body_bytes.len - body_dec.pos) / 2) return error.MalformedSection;

            const locals_list = try allocator.alloc(module.Locals, locals_block_count);
            errdefer allocator.free(locals_list);

            for (locals_list) |*loc| {
                loc.count = try body_dec.readVarUint(u32);
                const vx = try body_dec.readValTypeEx();
                loc.type = vx.vt;
                loc.ref_meta = vx.meta;
            }

            const bytecode_len = body_bytes.len - body_dec.pos;
            const bytecode = body_bytes[body_dec.pos..body_bytes.len];
            const bytecode_copy = try allocator.alloc(u8, bytecode_len);
            @memcpy(bytecode_copy, bytecode);
            code.locals = locals_list;
            code.code = bytecode_copy;
        }
    };

    const jobs = try mod.allocator.alloc(Helper.FuncJob, count);
    defer mod.allocator.free(jobs);

    for (jobs, 0..) |*job, i| {
        const body_size = try dec.readVarUint(u32);
        if (body_size > dec.data.len - dec.pos) {
            return error.MalformedSection;
        }
        job.body_bytes = dec.data[dec.pos .. dec.pos + body_size];
        dec.pos += body_size;
        job.code_ptr = &codes_list[i];
    }

    const num_cpus = std.Thread.getCpuCount() catch 1;
    const thread_count = @min(num_cpus, @min(@as(usize, 8), count / 16 + 1));

    const ThreadState = struct {
        jobs: []const Helper.FuncJob,
        mod_types: []const types.CompositeType,
        allocator: std.mem.Allocator,
        start_idx: usize,
        end_idx: usize,
        err: ?WasmError = null,
    };

    if (!@import("builtin").single_threaded and thread_count > 1) {
        var ts_alloc = module.ThreadSafeAllocator{ .child = mod.allocator };
        const safe_alloc = ts_alloc.allocator();

        const threads = try mod.allocator.alloc(std.Thread, thread_count);
        defer mod.allocator.free(threads);

        const states = try mod.allocator.alloc(ThreadState, thread_count);
        defer mod.allocator.free(states);

        const chunk_size = (count + thread_count - 1) / thread_count;
        var spawned_count: usize = 0;

        for (0..thread_count) |i| {
            const start = i * chunk_size;
            const end = @min(start + chunk_size, count);
            states[i] = .{
                .jobs = jobs,
                .mod_types = mod.types,
                .allocator = safe_alloc,
                .start_idx = start,
                .end_idx = end,
            };

            if (start < end) {
                // Worker stacks are capped at 1 MiB. A decode worker's measured
                // worst-case stack usage is ~365 KiB in Debug builds, almost all
                // of it the thread TLS image the binary carries; smaller explicit
                // sizes are rejected by pthread creation outright.
                if (std.Thread.spawn(.{ .stack_size = 1024 * 1024 }, struct {
                    fn run(state: *ThreadState) void {
                        for (state.start_idx..state.end_idx) |idx| {
                            const job = state.jobs[idx];
                            Helper.decodeFuncBody(state.allocator, state.mod_types, job.body_bytes, job.code_ptr) catch |err| {
                                state.err = err;
                                return;
                            };
                        }
                    }
                }.run, .{&states[i]})) |t| {
                    threads[spawned_count] = t;
                    spawned_count += 1;
                } else |_| {
                    for (start..end) |idx| {
                        const job = jobs[idx];
                        Helper.decodeFuncBody(safe_alloc, mod.types, job.body_bytes, job.code_ptr) catch |err| {
                            states[i].err = err;
                            break;
                        };
                    }
                }
            }
        }

        var final_err: ?WasmError = null;
        for (0..spawned_count) |i| {
            threads[i].join();
        }
        for (states[0..thread_count]) |st| {
            if (st.err) |err| final_err = err;
        }
        if (final_err) |err| return err;
    } else {
        for (jobs) |job| {
            try Helper.decodeFuncBody(mod.allocator, mod.types, job.body_bytes, job.code_ptr);
        }
    }
}

pub fn decodeDataSection(dec: anytype, mod: *Module) WasmError!void {
    const count = try dec.readVarUint(u32);
    if (count > 100000) return error.IntegerOverflow;
    if (count > (dec.data.len - dec.pos) / 2) return error.MalformedSection;

    const datas_list = try mod.allocator.alloc(module.Data, count);
    mod.datas = datas_list;

    for (datas_list) |*d| {
        d.offset_expr = &.{};
        d.init_data = &.{};
        d.passive = false;
    }

    for (datas_list) |*d| {
        const kind = try dec.readVarUint(u32);
        switch (kind) {
            0 => {
                d.memory_index = 0;
                d.passive = false;
                d.offset_expr = try dec.readInitExprAlloc(mod.allocator);
            },
            1 => {
                d.memory_index = 0;
                d.passive = true;
            },
            2 => {
                d.memory_index = try dec.readVarUint(u32);
                d.passive = false;
                d.offset_expr = try dec.readInitExprAlloc(mod.allocator);
            },
            else => return error.MalformedSection,
        }

        const data_len = try dec.readVarUint(u32);
        if (data_len > dec.data.len - dec.pos) {
            return error.MalformedSection;
        }

        const data_bytes = dec.data[dec.pos .. dec.pos + data_len];
        dec.pos += data_len;

        const data_copy = try mod.allocator.alloc(u8, data_len);
        @memcpy(data_copy, data_bytes);
        d.init_data = data_copy;
    }
}

pub fn decodeDataCountSection(dec: anytype, mod: *Module) WasmError!void {
    const count = try dec.readVarUint(u32);
    mod.data_count = count;
}

pub fn decodeCustomSection(dec: anytype, mod: *Module) WasmError!void {
    const name_bytes = try dec.readName();
    const name_copy = try mod.allocator.dupe(u8, name_bytes);
    errdefer mod.allocator.free(name_copy);

    const data_len = dec.data.len - dec.pos;
    const data_bytes = dec.data[dec.pos .. dec.pos + data_len];
    dec.pos += data_len;

    const data_copy = try mod.allocator.dupe(u8, data_bytes);
    errdefer mod.allocator.free(data_copy);

    if (std.mem.eql(u8, name_bytes, "name")) {
        var name_dec = decoder_mod.Decoder.init(data_bytes);
        if (mod.func_names == null) {
            mod.func_names = std.AutoHashMap(u32, []const u8).init(mod.allocator);
        }

        while (name_dec.pos < data_bytes.len) {
            const sub_id = name_dec.readByte() catch break;
            const sub_size = name_dec.readVarUint(u32) catch break;
            if (sub_size > data_bytes.len - name_dec.pos) break;
            const sub_bytes = data_bytes[name_dec.pos .. name_dec.pos + sub_size];
            name_dec.pos += sub_size;

            if (sub_id == 1) {
                var sub_dec = decoder_mod.Decoder.init(sub_bytes);
                const count = sub_dec.readVarUint(u32) catch break;
                if (count > 1000000) break;
                if (count > (sub_bytes.len - sub_dec.pos) / 2) break;

                var j: usize = 0;
                while (j < count) : (j += 1) {
                    const func_idx = sub_dec.readVarUint(u32) catch break;
                    const fn_name_len = sub_dec.readVarUint(u32) catch break;
                    if (fn_name_len > sub_bytes.len - sub_dec.pos) break;
                    const fn_name = sub_bytes[sub_dec.pos .. sub_dec.pos + fn_name_len];
                    sub_dec.pos += fn_name_len;

                    if (!std.unicode.utf8ValidateSlice(fn_name)) break;

                    const fn_name_copy = try mod.allocator.dupe(u8, fn_name);
                    errdefer mod.allocator.free(fn_name_copy);

                    if (try mod.func_names.?.fetchPut(func_idx, fn_name_copy)) |prev| {
                        mod.allocator.free(prev.value);
                    }
                }
            }
        }
    }

    const new_custom_sections = try mod.allocator.realloc(mod.custom_sections, mod.custom_sections.len + 1);
    mod.custom_sections = new_custom_sections;
    mod.custom_sections[mod.custom_sections.len - 1] = .{
        .name = name_copy,
        .data = data_copy,
    };
}

pub fn decodeTagSection(dec: anytype, mod: *Module) WasmError!void {
    const count = try dec.readVarUint(u32);
    if (count > 100000) return error.IntegerOverflow;
    if (count > (dec.data.len - dec.pos) / 2) return error.MalformedSection;

    const tags_list = try mod.allocator.alloc(module.Tag, count);
    mod.tags = tags_list;

    for (tags_list) |*tag| {
        const attribute = try dec.readByte();
        const type_idx = try dec.readVarUint(u32);
        tag.type = .{ .attribute = attribute, .type_idx = type_idx };
    }
}
