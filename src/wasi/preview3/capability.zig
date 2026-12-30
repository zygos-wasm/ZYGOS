const std = @import("std");
const wasi_http = @import("../wasi_http.zig");
const streams = @import("streams.zig");
const types = @import("../../types.zig");
const wit_parser = @import("../../component/wit_parser.zig");

const CanonicalTypeTag = streams.CanonicalTypeTag;
const AsyncState = streams.AsyncState;

/// Canonical ABI 3.0 Lifting & Lowering Engine
pub const CanonicalAbi3Engine = struct {
    pub fn liftString(memory: []const u8, ptr: usize, len: usize) ![]const u8 {
        if (ptr > memory.len or len > memory.len - ptr) return error.OutOfBoundsMemoryAccess;
        return memory[ptr .. ptr + len];
    }

    pub fn lowerString(dest_memory: []u8, dest_ptr: usize, str: []const u8) !usize {
        if (dest_ptr > dest_memory.len or str.len > dest_memory.len - dest_ptr) return error.OutOfBoundsMemoryAccess;
        @memcpy(dest_memory[dest_ptr .. dest_ptr + str.len], str);
        return str.len;
    }

    fn FloatBits(comptime T: type) type {
        return switch (@bitSizeOf(T)) {
            16 => u16,
            32 => u32,
            64 => u64,
            else => @compileError("unsupported float width in CanonicalAbi3Engine"),
        };
    }

    pub fn liftOption(comptime T: type, memory: []const u8, ptr: usize) !?T {
        const align_offset: usize = @max(@as(usize, 4), @as(usize, @alignOf(T)));
        const total_size: usize = align_offset + @sizeOf(T);
        if (ptr > memory.len or total_size > memory.len - ptr) return error.OutOfBoundsMemoryAccess;
        const is_some = memory[ptr] != 0;
        if (!is_some) return null;
        const payload_bytes = memory[ptr + align_offset ..][0..@sizeOf(T)];
        return switch (@typeInfo(T)) {
            .int => std.mem.readInt(T, payload_bytes, .little),
            .float => @bitCast(std.mem.readInt(FloatBits(T), payload_bytes, .little)),
            .bool => payload_bytes[0] != 0,
            .@"enum" => |e| @fromBackingInt(@intCast(std.mem.readInt(e.tag_type, payload_bytes, .little))),
            else => blk: {
                var val = std.mem.bytesToValue(T, payload_bytes);
                if (comptime @import("builtin").cpu.arch.endian() != .little) {
                    std.mem.byteSwapAllFields(T, &val);
                }
                break :blk val;
            },
        };
    }

    pub fn lowerOption(comptime T: type, dest_memory: []u8, dest_ptr: usize, opt_val: ?T) !void {
        const align_offset: usize = @max(@as(usize, 4), @as(usize, @alignOf(T)));
        const total_size: usize = align_offset + @sizeOf(T);
        if (dest_ptr > dest_memory.len or total_size > dest_memory.len - dest_ptr) return error.OutOfBoundsMemoryAccess;
        if (opt_val) |v| {
            dest_memory[dest_ptr] = 1;
            const payload_bytes = dest_memory[dest_ptr + align_offset ..][0..@sizeOf(T)];
            switch (@typeInfo(T)) {
                .int => std.mem.writeInt(T, payload_bytes, v, .little),
                .float => std.mem.writeInt(FloatBits(T), payload_bytes, @bitCast(v), .little),
                .bool => payload_bytes[0] = if (v) 1 else 0,
                .@"enum" => |e| std.mem.writeInt(e.tag_type, payload_bytes, @backingInt(v), .little),
                else => {
                    var copy = v;
                    if (comptime @import("builtin").cpu.arch.endian() != .little) {
                        std.mem.byteSwapAllFields(T, &copy);
                    }
                    @memcpy(payload_bytes, std.mem.asBytes(&copy));
                },
            }
        } else {
            dest_memory[dest_ptr] = 0;
        }
    }

    pub fn lowerAsyncHandle(dest_memory: []u8, dest_ptr: usize, tag: CanonicalTypeTag, handle_id: u32, state: AsyncState) !void {
        if (dest_ptr > dest_memory.len or 8 > dest_memory.len - dest_ptr) return error.OutOfBoundsMemoryAccess;
        dest_memory[dest_ptr] = @backingInt(tag);
        dest_memory[dest_ptr + 1] = @backingInt(state);
        dest_memory[dest_ptr + 2] = 0;
        dest_memory[dest_ptr + 3] = 0;
        std.mem.writeInt(u32, dest_memory[dest_ptr + 4 ..][0..4], handle_id, .little);
    }

    pub fn liftAsyncHandle(memory: []const u8, ptr: usize) !struct { tag: CanonicalTypeTag, state: AsyncState, handle_id: u32 } {
        if (ptr > memory.len or 8 > memory.len - ptr) return error.OutOfBoundsMemoryAccess;
        const tag = std.enums.fromInt(CanonicalTypeTag, memory[ptr]) orelse return error.InvalidCanonicalTypeTag;
        const state = std.enums.fromInt(AsyncState, memory[ptr + 1]) orelse return error.InvalidAsyncState;
        const handle_id = std.mem.readInt(u32, memory[ptr + 4 ..][0..4], .little);
        return .{ .tag = tag, .state = state, .handle_id = handle_id };
    }
};

/// WASI Preview 3 Dynamic Security Capability Guard (Multi-Tenant Domain ACL, Port ACL & SSRF Shield)
pub const WasiCapabilityGuard = struct {
    allow_network: bool = true,
    allow_filesystem: bool = true,
    allow_http_proxy: bool = true,
    allowed_domains: []const []const u8 = &[_][]const u8{},
    allowed_ports: []const u16 = &[_]u16{},
    prevent_ssrf: bool = true,
    allow_loopback: bool = false,

    fn isPrivateIpv4Octets(octets: [4]u8, allow_loopback: bool) bool {
        // 10.0.0.0/8 (RFC 1918)
        if (octets[0] == 10) return true;
        // 172.16.0.0/12 (RFC 1918)
        if (octets[0] == 172 and octets[1] >= 16 and octets[1] <= 31) return true;
        // 192.168.0.0/16 (RFC 1918)
        if (octets[0] == 192 and octets[1] == 168) return true;
        // 169.254.0.0/16 (Link-Local / Cloud Metadata)
        if (octets[0] == 169 and octets[1] == 254) return true;
        // 100.64.0.0/10 (CGNAT RFC 6598: 100.64.0.0 - 100.127.255.255)
        if (octets[0] == 100 and octets[1] >= 64 and octets[1] <= 127) return true;
        // 0.0.0.0/8
        if (octets[0] == 0) return true;
        // 224.0.0.0/4 (Multicast) and 240.0.0.0/4 (Reserved / Broadcast 255.255.255.255)
        if (octets[0] >= 224) return true;
        // 127.0.0.0/8 (Loopback)
        if (octets[0] == 127) return !allow_loopback;
        return false;
    }

    pub fn isPrivateOrLoopbackHost(raw_host: []const u8, allow_loopback: bool) bool {
        var host = std.mem.trimEnd(u8, raw_host, ".");
        if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') {
            host = host[1 .. host.len - 1];
        }
        if (host.len == 0) return true;

        if (std.ascii.eqlIgnoreCase(host, "localhost") or
            std.ascii.endsWithIgnoreCase(host, ".localhost"))
        {
            return !allow_loopback;
        }

        // IPv6 handling (contains ':')
        if (std.mem.indexOfScalar(u8, host, ':') != null) {
            if (std.mem.eql(u8, host, "::1") or std.ascii.eqlIgnoreCase(host, "0:0:0:0:0:0:0:1")) {
                return !allow_loopback;
            }
            if (std.mem.eql(u8, host, "::") or std.ascii.eqlIgnoreCase(host, "0:0:0:0:0:0:0:0")) {
                return true;
            }
            // Link-local fe80::/10 (fe80..febf)
            if (host.len >= 4 and std.ascii.eqlIgnoreCase(host[0..2], "fe")) {
                const c2 = std.ascii.toLower(host[2]);
                if (c2 == '8' or c2 == '9' or c2 == 'a' or c2 == 'b') return true;
            }
            // Unique Local Address fc00::/7 (fc00..fdff)
            if (host.len >= 2 and (std.ascii.eqlIgnoreCase(host[0..2], "fc") or std.ascii.eqlIgnoreCase(host[0..2], "fd"))) {
                return true;
            }
            // IPv4-mapped IPv6 ::ffff:a.b.c.d
            if (std.ascii.startsWithIgnoreCase(host, "::ffff:")) {
                const v4_part = host[7..];
                if (std.mem.indexOfScalar(u8, v4_part, '.') != null) {
                    return isPrivateOrLoopbackHost(v4_part, allow_loopback);
                }
            }
            return false;
        }

        // Check for non-standard numeric IPv4 encodings (hex 0x..., octal, or shorthand 127.1)
        var octets: [4]u8 = undefined;
        var idx: usize = 0;
        var all_numeric_parts = true;
        var it = std.mem.splitScalar(u8, host, '.');
        while (it.next()) |part| {
            if (part.len == 0) return true;
            if (std.fmt.parseInt(u8, part, 10)) |val| {
                if (idx < 4) octets[idx] = val;
            } else |_| {
                if (std.fmt.parseInt(u32, part, 0)) |_| {
                    // Hex or 32-bit integer IP notation (e.g., 0x7f.0.0.1 or 2130706433) -> block as suspicious numeric IP
                    return true;
                } else |_| {
                    all_numeric_parts = false;
                }
            }
            idx += 1;
        }

        if (all_numeric_parts) {
            if (idx != 4) {
                // Abbreviated IPv4 notation such as 127.1 or 10.1
                return true;
            }
            return isPrivateIpv4Octets(octets, allow_loopback);
        }

        return false;
    }

    pub fn authorizeEndpoint(self: WasiCapabilityGuard, host: []const u8, port: u16) !void {
        if (!self.allow_network or !self.allow_http_proxy) return error.CapabilityAccessDenied;

        if (self.prevent_ssrf and isPrivateOrLoopbackHost(host, self.allow_loopback)) {
            return error.SsrfPrivateNetworkBlocked;
        }

        if (self.allowed_ports.len > 0 and std.mem.indexOfScalar(u16, self.allowed_ports, port) == null) {
            return error.PortAccessDenied;
        }

        if (self.allowed_domains.len > 0) {
            var matched = false;
            for (self.allowed_domains) |domain| {
                if (std.ascii.eqlIgnoreCase(host, domain)) {
                    matched = true;
                    break;
                }
                if (host.len > domain.len and std.ascii.endsWithIgnoreCase(host, domain)) {
                    if (host[host.len - domain.len - 1] == '.') {
                        matched = true;
                        break;
                    }
                }
            }
            if (!matched) return error.DomainAccessDenied;
        }
    }

    pub fn authorizeHttp(self: WasiCapabilityGuard, url: []const u8) !void {
        if (!self.allow_http_proxy or !self.allow_network) return error.CapabilityAccessDenied;
        const parsed = wasi_http.parseUrl(url) catch return error.InvalidUrl;
        try self.authorizeEndpoint(parsed.host, parsed.port);
    }

    pub fn authorizeFs(self: WasiCapabilityGuard, path: []const u8) !void {
        if (!self.allow_filesystem) return error.CapabilityAccessDenied;
        if (std.mem.indexOf(u8, path, "..") != null or std.mem.indexOf(u8, path, "\\..") != null or std.mem.indexOf(u8, path, "../") != null or std.mem.indexOf(u8, path, "..\\") != null) {
            return error.SecurityViolationPathTraversal;
        }
    }
};

/// Automated Multi-Language Binding Adapter Generator
pub const LanguageTarget = enum {
    rust,
    python,
    go,
    c_cpp,

    pub fn parse(raw: []const u8) ?LanguageTarget {
        if (std.ascii.eqlIgnoreCase(raw, "c") or std.ascii.eqlIgnoreCase(raw, "c_cpp") or std.ascii.eqlIgnoreCase(raw, "cpp")) return .c_cpp;
        if (std.ascii.eqlIgnoreCase(raw, "python") or std.ascii.eqlIgnoreCase(raw, "py")) return .python;
        if (std.ascii.eqlIgnoreCase(raw, "rust") or std.ascii.eqlIgnoreCase(raw, "rs")) return .rust;
        if (std.ascii.eqlIgnoreCase(raw, "go") or std.ascii.eqlIgnoreCase(raw, "golang")) return .go;
        return null;
    }
};

pub const BindingValType = enum {
    i32,
    i64,
    f32,
    f64,
    string_ptr,
    handle,
    void_t,

    pub fn fromWasmValType(vt: types.ValType) BindingValType {
        return switch (vt) {
            .i32 => .i32,
            .i64 => .i64,
            .f32 => .f32,
            .f64 => .f64,
            else => .handle,
        };
    }

    pub fn fromWitPrimitive(wt: wit_parser.WitPrimitiveType) BindingValType {
        return switch (wt) {
            .u8, .u16, .u32, .s8, .s16, .s32, .bool, .char => .i32,
            .u64, .s64 => .i64,
            .f32 => .f32,
            .f64 => .f64,
            .string => .string_ptr,
            else => .handle,
        };
    }

    pub fn cType(self: BindingValType) []const u8 {
        return switch (self) {
            .i32 => "int32_t",
            .i64 => "int64_t",
            .f32 => "float",
            .f64 => "double",
            .string_ptr => "const char*",
            .handle => "void*",
            .void_t => "void",
        };
    }

    pub fn cKindMacro(self: BindingValType) []const u8 {
        return switch (self) {
            .i32, .string_ptr => "ZYGOS_VAL_I32",
            .i64 => "ZYGOS_VAL_I64",
            .f32 => "ZYGOS_VAL_F32",
            .f64 => "ZYGOS_VAL_F64",
            .handle => "ZYGOS_VAL_EXTERNREF",
            .void_t => "ZYGOS_VAL_I32",
        };
    }

    pub fn cFieldName(self: BindingValType) []const u8 {
        return switch (self) {
            .i32, .string_ptr => "i32",
            .i64 => "i64",
            .f32 => "f32",
            .f64 => "f64",
            .handle => "ref",
            .void_t => "i32",
        };
    }

    pub fn rustType(self: BindingValType) []const u8 {
        return switch (self) {
            .i32 => "i32",
            .i64 => "i64",
            .f32 => "f32",
            .f64 => "f64",
            .string_ptr => "*const core::ffi::c_char",
            .handle => "*mut core::ffi::c_void",
            .void_t => "()",
        };
    }

    pub fn pyCtypesType(self: BindingValType) []const u8 {
        return switch (self) {
            .i32 => "ctypes.c_int32",
            .i64 => "ctypes.c_int64",
            .f32 => "ctypes.c_float",
            .f64 => "ctypes.c_double",
            .string_ptr => "ctypes.c_char_p",
            .handle => "ctypes.c_void_p",
            .void_t => "None",
        };
    }

    pub fn goType(self: BindingValType) []const u8 {
        return switch (self) {
            .i32 => "int32",
            .i64 => "int64",
            .f32 => "float32",
            .f64 => "float64",
            .string_ptr => "string",
            .handle => "unsafe.Pointer",
            .void_t => "",
        };
    }

    pub fn goCType(self: BindingValType) []const u8 {
        return switch (self) {
            .i32 => "C.int32_t",
            .i64 => "C.int64_t",
            .f32 => "C.float",
            .f64 => "C.double",
            .string_ptr => "*C.char",
            .handle => "unsafe.Pointer",
            .void_t => "",
        };
    }
};

pub const BindingParam = struct {
    name: []const u8,
    ty: BindingValType,
};

pub const BindingFunc = struct {
    name: []const u8,
    module_name: []const u8 = "env",
    params: []const BindingParam,
    results: []const BindingValType,
    is_import: bool = false,
};

pub const BindingInterface = struct {
    module_name: []const u8,
    imports: []const BindingFunc = &.{},
    exports: []const BindingFunc = &.{},
};

pub const LanguageBindingAdapter = struct {
    pub fn sanitizeIdent(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        if (raw.len == 0) {
            try out.appendSlice(allocator, "module");
            return try out.toOwnedSlice(allocator);
        }
        if (raw[0] >= '0' and raw[0] <= '9') {
            try out.append(allocator, '_');
        }
        for (raw) |ch| {
            const ok = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_';
            try out.append(allocator, if (ok) ch else '_');
        }
        return try out.toOwnedSlice(allocator);
    }

    fn allocUpperIdent(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
        const s = try sanitizeIdent(allocator, raw);
        for (s) |*ch| {
            ch.* = std.ascii.toUpper(ch.*);
        }
        return s;
    }

    pub fn generateFromInterface(target: LanguageTarget, iface: BindingInterface, allocator: std.mem.Allocator) ![]u8 {
        return try generateFromInterfaceWithDiagnostic(target, iface, allocator, null);
    }

    pub fn generateFromInterfaceWithDiagnostic(
        target: LanguageTarget,
        iface: BindingInterface,
        allocator: std.mem.Allocator,
        diag_out: ?*?@import("../../cli_bindgen_collisions.zig").CollisionDiagnostic,
    ) ![]u8 {
        const mod_ident = try sanitizeIdent(allocator, iface.module_name);
        defer allocator.free(mod_ident);
        const mod_upper = try allocUpperIdent(allocator, iface.module_name);
        defer allocator.free(mod_upper);

        const collision_check = @import("../../cli_bindgen_collisions.zig");
        try collision_check.validateInterface(allocator, target, mod_ident, mod_upper, iface, diag_out);

        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const w = &out.writer;

        const emitters = @import("../../cli_bindgen.zig");
        switch (target) {
            .c_cpp => try emitters.emitCBindings(w, allocator, mod_ident, mod_upper, iface),
            .python => try emitters.emitPythonBindings(w, allocator, mod_ident, iface),
            .rust => try emitters.emitRustBindings(w, allocator, mod_ident, iface),
            .go => try emitters.emitGoBindings(w, allocator, mod_ident, iface),
        }
        return try out.toOwnedSlice();
    }

    pub fn generateFromWit(target: LanguageTarget, wit_iface: *const wit_parser.WitInterface, allocator: std.mem.Allocator) ![]u8 {
        return try generateFromWitWithDiagnostic(target, wit_iface, allocator, null);
    }

    pub fn generateFromWitWithDiagnostic(
        target: LanguageTarget,
        wit_iface: *const wit_parser.WitInterface,
        allocator: std.mem.Allocator,
        diag_out: ?*?@import("../../cli_bindgen_collisions.zig").CollisionDiagnostic,
    ) ![]u8 {
        var funcs = try allocator.alloc(BindingFunc, wit_iface.functions.items.len);
        var built: usize = 0;
        defer {
            for (funcs[0..built]) |f| {
                allocator.free(f.params);
                allocator.free(f.results);
            }
            allocator.free(funcs);
        }
        for (wit_iface.functions.items, 0..) |wf, i| {
            const params = try allocator.alloc(BindingParam, wf.params.len);
            errdefer allocator.free(params);
            for (wf.params, 0..) |p, pi| {
                params[pi] = .{ .name = p.name, .ty = BindingValType.fromWitPrimitive(p.type_kind) };
            }
            const results = try allocator.alloc(BindingValType, wf.results.len);
            for (wf.results, 0..) |r, ri| {
                results[ri] = BindingValType.fromWitPrimitive(r);
            }
            funcs[i] = .{
                .name = wf.name,
                .module_name = wit_iface.name,
                .params = params,
                .results = results,
                .is_import = false,
            };
            built += 1;
        }
        return try generateFromInterfaceWithDiagnostic(target, .{
            .module_name = wit_iface.name,
            .exports = funcs,
        }, allocator, diag_out);
    }

    pub fn generateStubs(target: LanguageTarget, component_name: []const u8, allocator: std.mem.Allocator) ![]u8 {
        return try generateStubsWithDiagnostic(target, component_name, allocator, null);
    }

    pub fn generateStubsWithDiagnostic(
        target: LanguageTarget,
        component_name: []const u8,
        allocator: std.mem.Allocator,
        diag_out: ?*?@import("../../cli_bindgen_collisions.zig").CollisionDiagnostic,
    ) ![]u8 {
        const init_params = [_]BindingParam{.{ .name = "flags", .ty = .i32 }};
        const init_res = [_]BindingValType{.i32};
        const invoke_params = [_]BindingParam{
            .{ .name = "handle_id", .ty = .i32 },
            .{ .name = "opcode", .ty = .i64 },
        };
        const invoke_res = [_]BindingValType{.i64};
        const default_exports = [_]BindingFunc{
            .{ .name = "init_component", .module_name = component_name, .params = &init_params, .results = &init_res },
            .{ .name = "invoke_op", .module_name = component_name, .params = &invoke_params, .results = &invoke_res },
        };
        return try generateFromInterfaceWithDiagnostic(target, .{
            .module_name = component_name,
            .exports = &default_exports,
        }, allocator, diag_out);
    }
};

/// HTTP Header Key-Value Pair
pub const HttpHeader = struct {
    key: []const u8,
    value: []const u8,
};
