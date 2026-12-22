const std = @import("std");
const zygos = @import("zygos.zig");

const MAX_REPL_FILE_BYTES: usize = 64 * 1024 * 1024;

pub const ReplSession = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// Optional host memory ceiling in bytes for every module this
    /// session loads; null loads without a ceiling.
    memory_limit: ?usize = null,
    store: ?zygos.Store = null,
    linker: ?zygos.Linker = null,
    module: ?zygos.Module = null,
    instance: ?*zygos.Instance = null,
    loaded_path: ?[]u8 = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) ReplSession {
        return .{
            .allocator = allocator,
            .io = io,
        };
    }

    pub fn deinit(self: *ReplSession) void {
        self.unload();
    }

    pub fn unload(self: *ReplSession) void {
        if (self.instance) |inst| {
            inst.deinit();
            self.instance = null;
        }
        if (self.linker) |*lnk| {
            lnk.deinit();
            self.linker = null;
        }
        if (self.store) |*st| {
            st.deinit();
            self.store = null;
        }
        if (self.module) |*m| {
            m.deinit();
            self.module = null;
        }
        if (self.loaded_path) |p| {
            self.allocator.free(p);
            self.loaded_path = null;
        }
    }

    pub fn loadBytes(self: *ReplSession, wasm_bytes: []const u8, label: []const u8) !void {
        var mod = try zygos.parseAndValidate(self.allocator, wasm_bytes);
        errdefer mod.deinit();
        if (mod.is_component) return error.Unsupported;

        var store = if (self.memory_limit) |limit| try zygos.Store.initLimited(self.allocator, limit) else zygos.Store.init(self.allocator);
        errdefer store.deinit();
        var linker = zygos.Linker.init(self.allocator);
        errdefer linker.deinit();
        try zygos.wasi.defineWasi(self.allocator, &store, &linker);

        var inst = try zygos.vm.instantiateUnchecked(store.allocator, &store, &mod, &linker);
        errdefer inst.deinit();

        const path_copy = try self.allocator.dupe(u8, label);
        errdefer self.allocator.free(path_copy);

        self.unload();
        self.module = mod;
        self.store = store;
        self.linker = linker;
        self.instance = inst;
        self.loaded_path = path_copy;
    }

    pub fn loadFile(self: *ReplSession, path: []const u8) !void {
        var file = try std.Io.Dir.cwd().openFile(self.io, path, .{});
        defer file.close(self.io);
        var reader = std.Io.File.Reader.init(file, self.io, &.{});
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(self.allocator);
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = try reader.interface.readSliceShort(&chunk);
            if (n == 0) break;
            if (n > MAX_REPL_FILE_BYTES - bytes.items.len) return error.FileTooBig;
            try bytes.appendSlice(self.allocator, chunk[0..n]);
        }
        try self.loadBytes(bytes.items, path);
    }

    /// Executes a single REPL command line. Returns `false` when `quit`/`exit` is requested.
    pub fn executeLine(self: *ReplSession, raw_line: []const u8, writer: *std.Io.Writer) !bool {
        const line = std.mem.trim(u8, raw_line, " \t\r\n");
        if (line.len == 0) return true;

        var tok_it = std.mem.tokenizeAny(u8, line, " \t");
        const cmd = tok_it.next() orelse return true;

        if (std.mem.eql(u8, cmd, "quit") or std.mem.eql(u8, cmd, "exit")) {
            try writer.writeAll("Bye.\n");
            return false;
        } else if (std.mem.eql(u8, cmd, "help")) {
            try writeHelp(writer);
            return true;
        } else if (std.mem.eql(u8, cmd, "version")) {
            try writer.writeAll("ZYGOS v3.0 Runtime Release\n");
            return true;
        } else if (std.mem.eql(u8, cmd, "status")) {
            if (self.instance) |_| {
                try writer.print("STATUS: LOADED ({s})\n", .{self.loaded_path orelse "<memory>"});
            } else {
                try writer.writeAll("STATUS: OK (no module loaded)\n");
            }
            return true;
        } else if (std.mem.eql(u8, cmd, "load")) {
            const path = tok_it.next() orelse {
                try writer.writeAll("Error: usage: load <path>\n");
                return true;
            };
            self.loadFile(path) catch |err| {
                try writer.print("Error loading '{s}': {s}\n", .{ path, @errorName(err) });
                return true;
            };
            const mod = &(self.module.?);
            try writer.print("Loaded '{s}': {d} exports, {d} memories, {d} globals\n", .{
                path, mod.exports.len, mod.memories.len, mod.globals.len,
            });
            return true;
        } else if (std.mem.eql(u8, cmd, "funcs")) {
            try self.cmdFuncs(writer);
            return true;
        } else if (std.mem.eql(u8, cmd, "globals")) {
            try self.cmdGlobals(writer);
            return true;
        } else if (std.mem.eql(u8, cmd, "mem")) {
            const off_str = tok_it.next() orelse {
                try writer.writeAll("Error: usage: mem <off> <len>\n");
                return true;
            };
            const len_str = tok_it.next() orelse {
                try writer.writeAll("Error: usage: mem <off> <len>\n");
                return true;
            };
            try self.cmdMem(off_str, len_str, writer);
            return true;
        } else if (std.mem.eql(u8, cmd, "call")) {
            const fn_name = tok_it.next() orelse {
                try writer.writeAll("Error: usage: call <name> [args...]\n");
                return true;
            };
            var arg_strs: std.ArrayList([]const u8) = .empty;
            defer arg_strs.deinit(self.allocator);
            while (tok_it.next()) |a| {
                try arg_strs.append(self.allocator, a);
            }
            try self.cmdCall(fn_name, arg_strs.items, writer);
            return true;
        } else {
            try writer.print("Unknown command '{s}'. Type 'help' for commands.\n", .{cmd});
            return true;
        }
    }

    pub fn runLoop(
        self: *ReplSession,
        reader: *std.Io.Reader,
        writer: *std.Io.Writer,
        emit_prompts: bool,
    ) !void {
        if (emit_prompts) {
            try writer.writeAll("ZYGOS Interactive WebAssembly REPL (type 'help' or 'quit')\n");
        }
        while (true) {
            if (emit_prompts) {
                try writer.writeAll("zygos> ");
                try writer.flush();
            }
            const maybe_line = reader.takeDelimiter('\n') catch |err| switch (err) {
                error.StreamTooLong => {
                    try writer.writeAll("Error: input line too long\n");
                    return;
                },
                else => return err,
            };
            const line = maybe_line orelse break;
            const keep_going = try self.executeLine(line, writer);
            try writer.flush();
            if (!keep_going) break;
        }
    }

    fn writeHelp(writer: *std.Io.Writer) !void {
        try writer.writeAll(
            \\Commands:
            \\  load <path>           Load and instantiate a .wasm module
            \\  funcs                 List exported functions and signatures
            \\  globals               Inspect live global variables
            \\  mem <off> <len>       Hex dump linear memory slice
            \\  call <name> [args...] Invoke exported function with typed args
            \\  status | version      Show runtime status/version
            \\  help | quit           Show help or exit REPL
            \\
        );
    }

    fn cmdFuncs(self: *ReplSession, writer: *std.Io.Writer) !void {
        const inst = self.instance orelse {
            try writer.writeAll("Error: no module loaded\n");
            return;
        };
        const st = &(self.store.?);
        var count: usize = 0;
        for (inst.exports) |exp| {
            if (exp.value == .func) {
                const func_addr = exp.value.func;
                const ft: zygos.FuncType = switch (st.funcs.items[func_addr]) {
                    .wasm => |w| w.type,
                    .host => |h| h.type,
                };
                try writer.print("func {s}(", .{exp.name});
                for (ft.params, 0..) |p, pi| {
                    if (pi > 0) try writer.writeAll(", ");
                    try writer.writeAll(@tagName(p));
                }
                try writer.writeAll(") -> (");
                for (ft.results, 0..) |r, ri| {
                    if (ri > 0) try writer.writeAll(", ");
                    try writer.writeAll(@tagName(r));
                }
                try writer.writeAll(")\n");
                count += 1;
            }
        }
        if (count == 0) {
            try writer.writeAll("(no exported functions)\n");
        }
    }

    fn cmdGlobals(self: *ReplSession, writer: *std.Io.Writer) !void {
        const inst = self.instance orelse {
            try writer.writeAll("Error: no module loaded\n");
            return;
        };
        const st = &(self.store.?);
        if (inst.global_addrs.len == 0) {
            try writer.writeAll("(no globals)\n");
            return;
        }
        for (inst.global_addrs, 0..) |addr, idx| {
            const g = st.globals.items[addr];
            const mut_str: []const u8 = if (g.mutable) "mut" else "const";
            try writer.print("global[{d}] ({s} {s}) = ", .{ idx, mut_str, @tagName(g.val_type) });
            try writeValue(writer, g.value);
            try writer.writeByte('\n');
        }
    }

    fn cmdMem(self: *ReplSession, off_str: []const u8, len_str: []const u8, writer: *std.Io.Writer) !void {
        const inst = self.instance orelse {
            try writer.writeAll("Error: no module loaded\n");
            return;
        };
        const st = &(self.store.?);
        if (inst.mem_addrs.len == 0) {
            try writer.writeAll("Error: module has no linear memory\n");
            return;
        }
        const off = std.fmt.parseInt(usize, off_str, 0) catch {
            try writer.writeAll("Error: invalid memory offset\n");
            return;
        };
        const len = std.fmt.parseInt(usize, len_str, 0) catch {
            try writer.writeAll("Error: invalid memory length\n");
            return;
        };
        const mem = &st.mems.items[inst.mem_addrs[0]];
        if (off > mem.data.len or len > mem.data.len - off) {
            try writer.print("Error: out of bounds (memory size {d} bytes)\n", .{mem.data.len});
            return;
        }
        const slice = mem.data[off .. off + len];
        try writer.print("mem[0x{x}..0x{x}]:", .{ off, off + len });
        for (slice) |b| {
            try writer.print(" {x:0>2}", .{b});
        }
        try writer.writeAll(" |");
        for (slice) |b| {
            const ch: u8 = if (b >= 0x20 and b < 0x7F) b else '.';
            try writer.writeByte(ch);
        }
        try writer.writeAll("|\n");
    }

    fn cmdCall(self: *ReplSession, name: []const u8, raw_args: []const []const u8, writer: *std.Io.Writer) !void {
        const inst = self.instance orelse {
            try writer.writeAll("Error: no module loaded\n");
            return;
        };
        const st = &(self.store.?);

        var target_func_addr: ?u32 = null;
        for (inst.exports) |exp| {
            if (exp.value == .func and std.mem.eql(u8, exp.name, name)) {
                target_func_addr = exp.value.func;
                break;
            }
        }
        const func_addr = target_func_addr orelse {
            try writer.print("Error: exported function '{s}' not found\n", .{name});
            return;
        };
        const ft: zygos.FuncType = switch (st.funcs.items[func_addr]) {
            .wasm => |w| w.type,
            .host => |h| h.type,
        };
        if (raw_args.len != ft.params.len) {
            try writer.print("Error: '{s}' expects {d} args, got {d}\n", .{ name, ft.params.len, raw_args.len });
            return;
        }

        const parsed_args = try self.allocator.alloc(zygos.Value, raw_args.len);
        defer self.allocator.free(parsed_args);
        for (ft.params, 0..) |pt, idx| {
            parsed_args[idx] = parseValueForType(pt, raw_args[idx]) catch {
                try writer.print("Error: invalid {s} argument '{s}' at index {d}\n", .{ @tagName(pt), raw_args[idx], idx });
                return;
            };
        }

        const res = zygos.vm.invokeFunction(st.allocator, st, func_addr, parsed_args) catch |err| {
            try writer.print("Trap/Error calling '{s}': {s}\n", .{ name, @errorName(err) });
            return;
        };
        defer st.allocator.free(res);

        if (res.len == 0) {
            try writer.writeAll("ok (void)\n");
            return;
        }
        for (res, 0..) |v, idx| {
            if (idx > 0) try writer.writeAll(", ");
            try writeValue(writer, v);
        }
        try writer.writeByte('\n');
    }
};

fn parseValueForType(vt: zygos.ValType, raw: []const u8) !zygos.Value {
    return switch (vt) {
        .i32 => .{ .i32 = std.fmt.parseInt(i32, raw, 0) catch @bitCast(try std.fmt.parseInt(u32, raw, 0)) },
        .i64 => .{ .i64 = std.fmt.parseInt(i64, raw, 0) catch @bitCast(try std.fmt.parseInt(u64, raw, 0)) },
        .f32 => .{ .f32 = try std.fmt.parseFloat(f32, raw) },
        .f64 => .{ .f64 = try std.fmt.parseFloat(f64, raw) },
        else => error.UnsupportedType,
    };
}

fn writeValue(writer: *std.Io.Writer, val: zygos.Value) !void {
    switch (val) {
        .i32 => |v| try writer.print("{d}", .{v}),
        .i64 => |v| try writer.print("{d}", .{v}),
        .f32 => |v| try writer.print("{d}", .{v}),
        .f64 => |v| try writer.print("{d}", .{v}),
        .v128 => |v| try writer.print("0x{x:0>32}", .{v}),
        .funcref => |idx| if (idx) |i| try writer.print("funcref({d})", .{i}) else try writer.writeAll("funcref(null)"),
        .externref => |idx| if (idx) |i| try writer.print("externref({d})", .{i}) else try writer.writeAll("externref(null)"),
        else => try writer.writeAll("<ref>"),
    }
}

pub fn runReplCli(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !void {
    var session = ReplSession.init(allocator, io);
    defer session.deinit();

    var initial_path: ?[]const u8 = null;
    var memory_limit: ?usize = null;
    var idx: usize = 0;
    while (idx < args.len) : (idx += 1) {
        const arg = args[idx];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            var out_buf: [1024]u8 = undefined;
            var fw = std.Io.File.Writer.init(std.Io.File.stdout(), io, &out_buf);
            try ReplSession.writeHelp(&fw.interface);
            try fw.interface.flush();
            return;
        } else if (std.mem.eql(u8, arg, "--memory-limit")) {
            if (memory_limit != null) return error.InvalidCliArguments;
            idx += 1;
            if (idx >= args.len) return error.InvalidCliArguments;
            memory_limit = std.fmt.parseInt(usize, args[idx], 0) catch return error.InvalidCliArguments;
        } else if (initial_path == null and arg.len > 0 and arg[0] != '-') {
            initial_path = arg;
        } else {
            return error.InvalidCliArguments;
        }
    }
    session.memory_limit = memory_limit;

    var in_buf: [4096]u8 = undefined;
    var out_buf: [4096]u8 = undefined;
    var stdin_reader = std.Io.File.Reader.init(std.Io.File.stdin(), io, &in_buf);
    var stdout_writer = std.Io.File.Writer.init(std.Io.File.stdout(), io, &out_buf);

    if (initial_path) |p| {
        session.loadFile(p) catch |err| {
            try stdout_writer.interface.print("Error loading '{s}': {s}\n", .{ p, @errorName(err) });
            try stdout_writer.interface.flush();
            return err;
        };
        try stdout_writer.interface.print("Loaded '{s}'\n", .{p});
    }

    try session.runLoop(&stdin_reader.interface, &stdout_writer.interface, true);
    try stdout_writer.interface.flush();
}
