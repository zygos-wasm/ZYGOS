//! cli_component.zig — CLI hosting for Component Model binaries.
//!
//! `zygos run <component.wasm> --invoke <name> <scalar args...>` loads a
//! component through the normal load gate (see main.zig), instantiates
//! its core module, registers its exported functions through the
//! component bridge, invokes one by name and formats the results.
//! `zygos run <component.wasm> --lto-out <path> [--lto-shared]` instead
//! runs inter-module LLVM LTO over the component's core modules and
//! writes the native artifact to disk.
//!
//! Only the v1 hosting subset is supported (one core module, flat
//! scalar signatures); anything outside it fails with a named error
//! from the decoder or the bridge, never a silent no-op.

const std = @import("std");
const zygos = @import("zygos.zig");
const component = @import("component.zig");
const vm = @import("vm.zig");
const Module = vm.Module;
const ComponentInstance = @import("component/instance.zig").ComponentInstance;
const CanonicalAbi = component.canonical.CanonicalAbi;
const llvm_tier3 = if (zygos.has_native_jit) @import("aot/llvm_tier3.zig") else struct {
    pub const has_llvm = false;
};

/// Instantiates `comp`, registers its exported functions and invokes
/// `invoke_name` with the scalar CLI arguments `raw_args`.
/// Returns the formatted results (caller owns the slice): values are
/// space-separated, booleans print as true/false, chars as code points.
/// When `memory_limit` is set, the component's store is created with
/// that host memory ceiling and instantiation and invocation route
/// through the store allocator, so guest state is charged against
/// the ceiling; the returned slice is allocated with `allocator` in
/// both cases.
pub fn runComponentInvoke(
    allocator: std.mem.Allocator,
    comp: *const component.Component,
    invoke_name: []const u8,
    raw_args: []const []const u8,
    memory_limit: ?usize,
) ![]u8 {
    var store = if (memory_limit) |limit| try vm.Store.initLimited(allocator, limit) else vm.Store.init(allocator);
    defer store.deinit();
    const exec_alloc = store.allocator;
    var linker = vm.Linker.init(allocator);
    defer linker.deinit();

    var comp_inst = try ComponentInstance.initFromComponent(exec_alloc, &store, comp, &linker);
    defer comp_inst.deinit();

    try component.bridge.registerComponentExports(&comp_inst, comp);

    const exp = comp_inst.exports.get(invoke_name) orelse return error.ExportNotFound;
    if (raw_args.len != exp.params.len) return error.ArityMismatch;

    const args = try exec_alloc.alloc(CanonicalAbi.ComponentValue, exp.params.len);
    defer exec_alloc.free(args);
    for (exp.params, raw_args, 0..) |pt, raw, i| {
        args[i] = try parseScalarArg(pt, raw);
    }

    const results = try comp_inst.invokeTyped(invoke_name, args);
    defer {
        for (results) |v| v.deinit(exec_alloc);
        exec_alloc.free(results);
    }

    var out = std.Io.Writer.Allocating.init(exec_alloc);
    defer out.deinit();
    for (results, 0..) |v, i| {
        if (i > 0) try out.writer.writeByte(' ');
        try formatScalarValue(&out.writer, v);
    }
    return try allocator.dupe(u8, out.written());
}

/// Parses one CLI argument as the scalar component value of type `pt`.
/// Registered exports are gated to flat scalars by the bridge, so any
/// other type here is an error, not a silent default.
fn parseScalarArg(pt: component.ComponentType, raw: []const u8) !CanonicalAbi.ComponentValue {
    if (pt != .primitive) return error.UnsupportedComponentType;
    switch (pt.primitive) {
        .bool => {
            if (std.mem.eql(u8, raw, "true") or std.mem.eql(u8, raw, "1")) {
                return .{ .primitive = .{ .bool = true } };
            }
            if (std.mem.eql(u8, raw, "false") or std.mem.eql(u8, raw, "0")) {
                return .{ .primitive = .{ .bool = false } };
            }
            return error.InvalidCliArguments;
        },
        .s8 => return .{ .primitive = .{ .s8 = try std.fmt.parseInt(i8, raw, 0) } },
        .u8 => return .{ .primitive = .{ .u8 = try std.fmt.parseInt(u8, raw, 0) } },
        .s16 => return .{ .primitive = .{ .s16 = try std.fmt.parseInt(i16, raw, 0) } },
        .u16 => return .{ .primitive = .{ .u16 = try std.fmt.parseInt(u16, raw, 0) } },
        .s32 => return .{ .primitive = .{ .s32 = try std.fmt.parseInt(i32, raw, 0) } },
        .u32 => return .{ .primitive = .{ .u32 = try std.fmt.parseInt(u32, raw, 0) } },
        .s64 => return .{ .primitive = .{ .s64 = try std.fmt.parseInt(i64, raw, 0) } },
        .u64 => return .{ .primitive = .{ .u64 = try std.fmt.parseInt(u64, raw, 0) } },
        .float32 => return .{ .primitive = .{ .float32 = try std.fmt.parseFloat(f32, raw) } },
        .float64 => return .{ .primitive = .{ .float64 = try std.fmt.parseFloat(f64, raw) } },
        .char => {
            if (std.fmt.parseInt(u32, raw, 0)) |cp| {
                return .{ .primitive = .{ .char = cp } };
            } else |_| {}
            const view = std.unicode.Utf8View.init(raw) catch return error.InvalidCliArguments;
            var it = view.iterator();
            const cp = it.nextCodepoint() orelse return error.InvalidCliArguments;
            if (it.nextCodepoint() != null) return error.InvalidCliArguments;
            return .{ .primitive = .{ .char = cp } };
        },
        .string => return error.UnsupportedComponentType,
    }
}

/// A parsed `--invoke <name> <scalar args...>` request of `zygos run`.
pub const InvokeRequest = struct {
    name: ?[]const u8 = null,
    args: std.ArrayListUnmanaged([]const u8) = .empty,

    pub fn deinit(self: *InvokeRequest, allocator: std.mem.Allocator) void {
        self.args.deinit(allocator);
    }

    /// Consumes the `--invoke <name>` pair whose flag sits at
    /// `args[*idx]`; on return `*idx` indexes the name, so the
    /// caller's loop increment steps past it.
    pub fn parseFlag(self: *InvokeRequest, args: []const []const u8, idx: *usize) !void {
        if (self.name != null) return error.InvalidCliArguments;
        idx.* += 1;
        if (idx.* >= args.len) return error.InvalidCliArguments;
        self.name = args[idx.*];
    }

    /// Appends a trailing positional argument to the invoke argument
    /// list. A positional argument is only accepted in that role, so
    /// without a preceding `--invoke` this is an argument error.
    pub fn collectArg(self: *InvokeRequest, allocator: std.mem.Allocator, arg: []const u8) !void {
        if (self.name == null) return error.InvalidCliArguments;
        try self.args.append(allocator, arg);
    }
};

/// A parsed `--lto-out <path> [--lto-shared]` request of `zygos run`.
pub const LtoRequest = struct {
    out_path: ?[]const u8 = null,
    shared: bool = false,

    /// Consumes the `--lto-out <path>` pair whose flag sits at
    /// `args[*idx]`; on return `*idx` indexes the path, so the
    /// caller's loop increment steps past it.
    pub fn parseOutFlag(self: *LtoRequest, args: []const []const u8, idx: *usize) !void {
        if (self.out_path != null) return error.InvalidCliArguments;
        idx.* += 1;
        if (idx.* >= args.len) return error.InvalidCliArguments;
        self.out_path = args[idx.*];
    }

    /// Records a `--lto-shared` flag; a duplicate is an argument error.
    pub fn parseSharedFlag(self: *LtoRequest) !void {
        if (self.shared) return error.InvalidCliArguments;
        self.shared = true;
    }
};

/// The observable outcome of a component LTO run: how many core
/// modules were linked and the size of the artifact written.
pub const LtoOutcome = struct {
    module_count: usize,
    artifact_size: u64,
};

/// Runs inter-module LLVM LTO over the core modules of a decoded
/// component and writes the native artifact (an object file, or a
/// shared library with `emit_shared`) to `out_path`, then prints a
/// one-line summary. A component without core modules is a named
/// error here, never the silent success the engine itself returns
/// for an empty module list; a build without LLVM surfaces
/// `error.LlvmBackendUnavailable`.
pub fn runComponentLto(
    allocator: std.mem.Allocator,
    io: std.Io,
    comp: *const component.Component,
    out_path: []const u8,
    emit_shared: bool,
) !LtoOutcome {
    if (comp.modules.items.len == 0) return error.ComponentHasNoCoreModules;
    if (comptime !zygos.has_native_jit) return error.LlvmBackendUnavailable;
    if (!llvm_tier3.has_llvm) return error.LlvmBackendUnavailable;
    var engine = llvm_tier3.LlvmTier3Engine.init(allocator, .{});
    defer engine.deinit();
    try engine.compileComponentLto(comp, out_path, null, emit_shared);
    const stat = try std.Io.Dir.cwd().statFile(io, out_path, .{});
    const outcome = LtoOutcome{ .module_count = comp.modules.items.len, .artifact_size = stat.size };
    std.debug.print("LTO: linked {d} core module(s) -> {s} ({d} bytes)\n", .{ outcome.module_count, out_path, outcome.artifact_size });
    return outcome;
}

/// A module loaded for `zygos run`, together with the storage that
/// backs it (a zero-copy mapped image or a gate-parsed module).
/// The module pointer is derived by `modulePtr`, never stored, so
/// the value stays valid when this struct is returned by value;
/// `deinit` releases the storage.
pub const LoadedRunModule = struct {
    mapped_img: ?MappedImage = null,
    parsed_mod: ?Module = null,

    const MappedImage = if (zygos.has_native_jit) zygos.aot.binary_image.MappedBinaryImage else struct {
        mod: Module,
        pub fn deinit(_: *@This()) void {}
    };

    /// The loaded module, backed by one of the two storages above.
    pub fn modulePtr(self: *LoadedRunModule) *Module {
        if (self.parsed_mod) |*pm| return pm;
        return &self.mapped_img.?.mod;
    }

    pub fn deinit(self: *LoadedRunModule) void {
        if (self.parsed_mod) |*pm| pm.deinit();
        if (self.mapped_img) |*mi| mi.deinit();
    }
};

/// Loads the binary at `path` for `zygos run`: `.zygos_mod` images
/// are memory-mapped zero-copy, anything else is read through
/// `read_file` and decoded through the default load gate.
pub fn loadRunModule(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    trace_mode: bool,
    trusted_image: bool,
    comptime read_file: fn (std.mem.Allocator, std.Io, []const u8) anyerror![]u8,
) !LoadedRunModule {
    var is_zygos_mod = std.mem.endsWith(u8, path, ".zygos_mod");
    if (!is_zygos_mod) {
        if (std.Io.Dir.cwd().openFile(io, path, .{})) |hdr_file| {
            defer hdr_file.close(io);
            var magic_buf: [8]u8 = undefined;
            var magic_slices = [_][]u8{&magic_buf};
            const n = hdr_file.readPositional(io, &magic_slices, 0) catch 0;
            if (n == 8 and std.mem.eql(u8, &magic_buf, "ZYGOSMOD")) {
                is_zygos_mod = true;
            }
        } else |_| {}
    }

    var loaded: LoadedRunModule = .{};
    errdefer loaded.deinit();
    if (is_zygos_mod) {
        if (comptime !zygos.has_native_jit) return error.Unsupported;
        if (trace_mode) std.debug.print("[Trace] Zero-copy mmap loading .zygos_mod from {s} (verify_checksum={})...\n", .{ path, !trusted_image });
        loaded.mapped_img = try zygos.aot.binary_image.BinaryImageLoader.mapBinaryImageZeroCopyExt(allocator, path, !trusted_image);
    } else {
        if (trace_mode) std.debug.print("[Trace] Loading module from {s}...\n", .{path});
        const wasm_bytes = try read_file(allocator, io, path);
        defer allocator.free(wasm_bytes);
        if (trace_mode) std.debug.print("[Trace] Decoding and validating module...\n", .{});
        // Load gate: open default policy, a plain module loads as always.
        var sec_mgr = zygos.SecurityManager.init(allocator);
        defer sec_mgr.deinit();
        loaded.parsed_mod = try sec_mgr.loadWithGate(allocator, wasm_bytes, .{});
    }
    return loaded;
}

/// Hosts `module` when it is a Component Model binary: an invoke
/// request runs the component through `runComponentInvoke` and
/// prints its formatted output; an LTO request runs it through
/// `runComponentLto` instead. The two gestures are mutually
/// exclusive, and either one combined with a core module is an
/// error. Returns true when the module was a component and has
/// been fully handled.
pub fn hostIfComponent(
    allocator: std.mem.Allocator,
    io: std.Io,
    module: *const Module,
    invoke: *const InvokeRequest,
    lto: *const LtoRequest,
    trace_mode: bool,
    memory_limit: ?usize,
) !bool {
    if (!module.is_component) {
        if (invoke.name != null) return error.InvalidCliArguments;
        if (lto.out_path != null or lto.shared) return error.LtoRequiresComponent;
        return false;
    }
    const comp = module.component orelse return error.InvalidComponentBinary;
    if (lto.out_path) |out_path| {
        if (invoke.name != null) return error.LtoOutWithInvoke;
        if (trace_mode) std.debug.print("[Trace] Component binary detected; running inter-module LTO.\n", .{});
        _ = try runComponentLto(allocator, io, comp, out_path, lto.shared);
        return true;
    }
    if (lto.shared) return error.InvalidCliArguments;
    const name = invoke.name orelse {
        std.debug.print("Error: component binaries require --invoke <name> [scalar args...]\n", .{});
        return error.ComponentInvokeRequired;
    };
    if (trace_mode) std.debug.print("[Trace] Component binary detected; hosting through the Component Model path.\n", .{});
    const out = try runComponentInvoke(allocator, comp, name, invoke.args.items, memory_limit);
    defer allocator.free(out);
    std.debug.print("{s}\n", .{out});
    return true;
}

fn formatScalarValue(writer: *std.Io.Writer, v: CanonicalAbi.ComponentValue) !void {
    if (v != .primitive) return error.UnsupportedComponentType;
    switch (v.primitive) {
        .bool => |b| try writer.print("{s}", .{if (b) "true" else "false"}),
        .s8 => |x| try writer.print("{d}", .{x}),
        .u8 => |x| try writer.print("{d}", .{x}),
        .s16 => |x| try writer.print("{d}", .{x}),
        .u16 => |x| try writer.print("{d}", .{x}),
        .s32 => |x| try writer.print("{d}", .{x}),
        .u32 => |x| try writer.print("{d}", .{x}),
        .s64 => |x| try writer.print("{d}", .{x}),
        .u64 => |x| try writer.print("{d}", .{x}),
        .float32 => |x| try writer.print("{d}", .{x}),
        .float64 => |x| try writer.print("{d}", .{x}),
        .char => |x| try writer.print("{d}", .{x}),
        .string => return error.UnsupportedComponentType,
    }
}
