const std = @import("std");
const module = @import("../module.zig");
const types = @import("../types.zig");
const decoder_mod = @import("../decoder.zig");
const helpers = @import("../vm/helpers.zig");

/// Static Binary Security Analyzer
/// Performs pre-instantiation checks for forbidden imports, excessive recursion depth, and bytecode anomalies.
pub const BinarySecurityAnalyzer = struct {
    pub const SecurityViolation = error{
        ProhibitedWasiImport,
        ExcessiveRecursionDepth,
        MaliciousBytecodePattern,
        UnboundedLoopDetected,
        UnsafeFunctionSignature,
    } || std.mem.Allocator.Error;

    pub const SecurityReport = struct {
        is_safe: bool,
        violation: ?[]const u8 = null,
        max_call_depth: u32 = 0,
        imports_audited: usize = 0,
        functions_audited: usize = 0,
        has_recursion_cycle: bool = false,
        recursion_cycles_detected: u32 = 0,
    };

    /// Default security policy specifying prohibited imports and maximum allowed call graph recursion depth.
    pub const DefaultPolicy = struct {
        allow_network: bool = true,
        allow_file_write: bool = true,
        max_allowed_recursion_depth: u32 = 500,
        max_nesting_depth: u32 = 128,
        max_br_table_targets: u32 = 4096,
        max_consecutive_nops: u32 = 256,
        max_consecutive_unreachables: u32 = 32,
        max_call_sites_per_func: u32 = 4096,
        max_call_graph_edges: usize = 65536,
        prohibited_imports: []const []const u8 = &.{
            "system",
            "exec",
            "popen",
        },
    };

    allocator: std.mem.Allocator,
    policy: DefaultPolicy,

    pub fn init(allocator: std.mem.Allocator, policy: DefaultPolicy) BinarySecurityAnalyzer {
        return .{
            .allocator = allocator,
            .policy = policy,
        };
    }

    fn isNetworkImport(imp: module.Import) bool {
        const net_names = [_][]const u8{
            "sock_open",   "sock_send", "sock_recv",     "sock_accept", "sock_connect",
            "sock_listen", "sock_bind", "sock_shutdown",
        };
        for (net_names) |n| {
            if (std.mem.eql(u8, imp.name, n)) return true;
        }
        return std.mem.indexOf(u8, imp.module, "sockets") != null or
            std.mem.indexOf(u8, imp.module, "http") != null;
    }

    fn isFileWriteImport(imp: module.Import) bool {
        const write_names = [_][]const u8{
            "fd_write",             "fd_pwrite",             "path_open",   "path_create_directory",
            "path_unlink_file",     "path_remove_directory", "path_rename", "fd_allocate",
            "fd_filestat_set_size", "path_symlink",          "path_link",
        };
        for (write_names) |n| {
            if (std.mem.eql(u8, imp.name, n)) return true;
        }
        return false;
    }

    /// Statically analyzes a decoded WASM module before allowing instantiation.
    pub fn analyze(self: *BinarySecurityAnalyzer, mod: *const module.Module) SecurityViolation!SecurityReport {
        return self.analyzeModule(mod);
    }

    /// Statically analyzes a decoded WASM module before allowing instantiation.
    pub fn analyzeModule(self: *BinarySecurityAnalyzer, mod: *const module.Module) SecurityViolation!SecurityReport {
        var report = SecurityReport{
            .is_safe = true,
            .imports_audited = mod.imports.len,
            .functions_audited = mod.codes.len,
        };

        for (mod.imports) |imp| {
            for (self.policy.prohibited_imports) |prohibited| {
                if (std.mem.eql(u8, imp.name, prohibited) or std.mem.eql(u8, imp.module, prohibited)) {
                    return error.ProhibitedWasiImport;
                }
            }
            if (!self.policy.allow_network and isNetworkImport(imp)) {
                return error.ProhibitedWasiImport;
            }
            if (!self.policy.allow_file_write and isFileWriteImport(imp)) {
                return error.ProhibitedWasiImport;
            }
        }

        for (mod.codes) |code| {
            try self.scanBytecodePatterns(code.code);
        }

        var num_imported_funcs: u32 = 0;
        for (mod.imports) |imp| {
            if (imp.desc == .func) num_imported_funcs += 1;
        }

        const num_funcs = mod.functions.len;
        if (num_funcs > 0) {
            const colors = try self.allocator.alloc(Color, num_funcs);
            defer self.allocator.free(colors);
            @memset(colors, .white);

            const depth_memo = try self.allocator.alloc(u32, num_funcs);
            defer self.allocator.free(depth_memo);
            @memset(depth_memo, 0);

            var edges_visited: usize = 0;
            for (0..num_funcs) |idx| {
                if (colors[idx] == .white) {
                    const depth = try self.traverseCallGraph(
                        mod,
                        @intCast(idx),
                        num_imported_funcs,
                        colors,
                        depth_memo,
                        &report,
                        0,
                        &edges_visited,
                    );
                    if (depth > report.max_call_depth) {
                        report.max_call_depth = depth;
                    }
                }
            }
        }

        if (report.max_call_depth > self.policy.max_allowed_recursion_depth) {
            return error.ExcessiveRecursionDepth;
        }

        return report;
    }

    const Color = enum(u8) { white = 0, gray = 1, black = 2 };
    const MAX_STATIC_DFS_DEPTH: u32 = 1024;

    fn traverseCallGraph(
        self: *BinarySecurityAnalyzer,
        mod: *const module.Module,
        local_idx: u32,
        num_imported_funcs: u32,
        colors: []Color,
        depth_memo: []u32,
        report: *SecurityReport,
        dfs_depth: u32,
        edges_visited: *usize,
    ) SecurityViolation!u32 {
        edges_visited.* += 1;
        if (edges_visited.* > self.policy.max_call_graph_edges) {
            return error.ExcessiveRecursionDepth;
        }
        if (dfs_depth > self.policy.max_allowed_recursion_depth or dfs_depth >= MAX_STATIC_DFS_DEPTH) {
            return error.ExcessiveRecursionDepth;
        }
        if (local_idx >= mod.functions.len) return 1;

        if (colors[local_idx] == .gray) {
            report.has_recursion_cycle = true;
            report.recursion_cycles_detected += 1;
            report.is_safe = false;
            report.violation = "Recursion cycle detected in call graph";
            if (self.policy.max_allowed_recursion_depth == 0) {
                return error.ExcessiveRecursionDepth;
            }
            return 1;
        }

        if (colors[local_idx] == .black) {
            return depth_memo[local_idx];
        }

        colors[local_idx] = .gray;
        var max_child_depth: u32 = 0;

        if (local_idx < mod.codes.len) {
            const body = mod.codes[local_idx].code;
            const dummy_ft = types.FuncType{ .params = &.{}, .results = &.{} };
            var dec = decoder_mod.Decoder.init(body);
            while (dec.pos < dec.data.len) {
                const opcode = dec.readByte() catch break;
                switch (opcode) {
                    0x02, 0x03, 0x04, 0x06 => {
                        helpers.readBlockTypeForJumpTable(&dec) catch break;
                    },
                    0x1F => {
                        helpers.readBlockTypeForJumpTable(&dec) catch break;
                        const catch_count = dec.readVarUint(u32) catch break;
                        var c_idx: u32 = 0;
                        while (c_idx < catch_count) : (c_idx += 1) {
                            const kind = dec.readByte() catch break;
                            if (kind == 0x00 or kind == 0x01) {
                                _ = dec.readVarUint(u32) catch break;
                            }
                            _ = dec.readVarUint(u32) catch break;
                        }
                    },
                    0x05, 0x0B, 0x19 => {},
                    0x07 => {
                        _ = dec.readVarUint(u32) catch break;
                    },
                    0x10, 0x12 => { // call / return_call
                        const target_idx = dec.readVarUint(u32) catch break;
                        if (target_idx >= num_imported_funcs) {
                            const target_local = target_idx - num_imported_funcs;
                            if (target_local < mod.functions.len) {
                                const child_d = try self.traverseCallGraph(
                                    mod,
                                    target_local,
                                    num_imported_funcs,
                                    colors,
                                    depth_memo,
                                    report,
                                    dfs_depth + 1,
                                    edges_visited,
                                );
                                if (child_d > max_child_depth) max_child_depth = child_d;
                            }
                        }
                    },
                    0x11, 0x13 => { // call_indirect / return_call_indirect
                        const type_idx = dec.readVarUint(u32) catch break;
                        _ = dec.readVarUint(u32) catch break;
                        const child_d = try self.traverseIndirectTargets(
                            mod,
                            type_idx,
                            num_imported_funcs,
                            colors,
                            depth_memo,
                            report,
                            dfs_depth + 1,
                            edges_visited,
                        );
                        if (child_d > max_child_depth) max_child_depth = child_d;
                    },
                    0x14, 0x15 => { // call_ref / return_call_ref
                        const type_idx = dec.readVarUint(u32) catch break;
                        const child_d = try self.traverseIndirectTargets(
                            mod,
                            type_idx,
                            num_imported_funcs,
                            colors,
                            depth_memo,
                            report,
                            dfs_depth + 1,
                            edges_visited,
                        );
                        if (child_d > max_child_depth) max_child_depth = child_d;
                    },
                    else => {
                        helpers.skipInstructionArgs(&dec, opcode, dummy_ft) catch break;
                    },
                }
            }
        }

        colors[local_idx] = .black;
        const total_depth = 1 + max_child_depth;
        depth_memo[local_idx] = total_depth;

        if (total_depth > self.policy.max_allowed_recursion_depth) {
            return error.ExcessiveRecursionDepth;
        }

        return total_depth;
    }

    fn traverseIndirectTargets(
        self: *BinarySecurityAnalyzer,
        mod: *const module.Module,
        type_idx: u32,
        num_imported_funcs: u32,
        colors: []Color,
        depth_memo: []u32,
        report: *SecurityReport,
        dfs_depth: u32,
        edges_visited: *usize,
    ) SecurityViolation!u32 {
        var max_d: u32 = 0;
        for (mod.functions, 0..) |fn_type, fn_local| {
            if (fn_type == type_idx) {
                edges_visited.* += 1;
                if (edges_visited.* > self.policy.max_call_graph_edges) {
                    return error.ExcessiveRecursionDepth;
                }
                const d = if (colors[fn_local] == .black)
                    depth_memo[fn_local]
                else
                    try self.traverseCallGraph(
                        mod,
                        @intCast(fn_local),
                        num_imported_funcs,
                        colors,
                        depth_memo,
                        report,
                        dfs_depth,
                        edges_visited,
                    );
                if (d > max_d) max_d = d;
            }
        }
        return max_d;
    }

    fn scanBytecodePatterns(self: *const BinarySecurityAnalyzer, code: []const u8) SecurityViolation!void {
        const dummy_ft = types.FuncType{ .params = &.{}, .results = &.{} };
        var dec = decoder_mod.Decoder.init(code);
        var consecutive_unreachable: u32 = 0;
        var consecutive_nops: u32 = 0;
        var nesting_depth: u32 = 0;
        var call_sites: u32 = 0;

        while (dec.pos < dec.data.len) {
            const opcode = dec.readByte() catch break;
            if (opcode == 0x00) {
                consecutive_nops = 0;
                consecutive_unreachable += 1;
                if (consecutive_unreachable > self.policy.max_consecutive_unreachables) {
                    return error.MaliciousBytecodePattern;
                }
                continue;
            }
            if (opcode == 0x01) {
                consecutive_unreachable = 0;
                consecutive_nops += 1;
                if (consecutive_nops > self.policy.max_consecutive_nops) {
                    return error.MaliciousBytecodePattern;
                }
                continue;
            }
            consecutive_unreachable = 0;
            consecutive_nops = 0;

            switch (opcode) {
                0x02, 0x03, 0x04, 0x06 => {
                    nesting_depth += 1;
                    if (nesting_depth > self.policy.max_nesting_depth) {
                        return error.MaliciousBytecodePattern;
                    }
                    helpers.readBlockTypeForJumpTable(&dec) catch return;
                },
                0x1F => {
                    nesting_depth += 1;
                    if (nesting_depth > self.policy.max_nesting_depth) {
                        return error.MaliciousBytecodePattern;
                    }
                    helpers.readBlockTypeForJumpTable(&dec) catch return;
                    const catch_count = dec.readVarUint(u32) catch return;
                    if (catch_count > self.policy.max_br_table_targets) {
                        return error.MaliciousBytecodePattern;
                    }
                    var c_idx: u32 = 0;
                    while (c_idx < catch_count) : (c_idx += 1) {
                        const kind = dec.readByte() catch return;
                        if (kind == 0x00 or kind == 0x01) {
                            _ = dec.readVarUint(u32) catch return;
                        }
                        _ = dec.readVarUint(u32) catch return;
                    }
                },
                0x05, 0x19 => {},
                0x0B => {
                    if (nesting_depth > 0) nesting_depth -= 1;
                },
                0x07 => {
                    _ = dec.readVarUint(u32) catch return;
                },
                0x18 => {
                    if (nesting_depth > 0) nesting_depth -= 1;
                    _ = dec.readVarUint(u32) catch return;
                },
                0x0E => {
                    const count = dec.readVarUint(u32) catch return;
                    if (count > self.policy.max_br_table_targets) {
                        return error.MaliciousBytecodePattern;
                    }
                    var i: u32 = 0;
                    while (i <= count) : (i += 1) {
                        _ = dec.readVarUint(u32) catch return;
                    }
                },
                0x10, 0x12, 0x14, 0x15 => {
                    call_sites += 1;
                    if (call_sites > self.policy.max_call_sites_per_func) {
                        return error.MaliciousBytecodePattern;
                    }
                    _ = dec.readVarUint(u32) catch return;
                },
                0x11, 0x13 => {
                    call_sites += 1;
                    if (call_sites > self.policy.max_call_sites_per_func) {
                        return error.MaliciousBytecodePattern;
                    }
                    _ = dec.readVarUint(u32) catch return;
                    _ = dec.readVarUint(u32) catch return;
                },
                else => helpers.skipInstructionArgs(&dec, opcode, dummy_ft) catch return,
            }
        }
    }
};

test "BinarySecurityAnalyzer: rejects prohibited imports and policy violations" {
    const allocator = std.testing.allocator;

    var analyzer = BinarySecurityAnalyzer.init(allocator, .{ .allow_network = false, .allow_file_write = false });

    var imp = [_]module.Import{.{
        .module = "env",
        .name = "system",
        .desc = .{ .func = 0 },
    }};
    var mod = module.Module{ .allocator = allocator, .imports = &imp };
    try std.testing.expectError(error.ProhibitedWasiImport, analyzer.analyzeModule(&mod));

    var net_imp = [_]module.Import{.{
        .module = "wasi_snapshot_preview1",
        .name = "sock_send",
        .desc = .{ .func = 0 },
    }};
    var net_mod = module.Module{ .allocator = allocator, .imports = &net_imp };
    try std.testing.expectError(error.ProhibitedWasiImport, analyzer.analyzeModule(&net_mod));

    var write_imp = [_]module.Import{.{
        .module = "wasi_snapshot_preview1",
        .name = "fd_write",
        .desc = .{ .func = 0 },
    }};
    var write_mod = module.Module{ .allocator = allocator, .imports = &write_imp };
    try std.testing.expectError(error.ProhibitedWasiImport, analyzer.analyzeModule(&write_mod));
}

test "BinarySecurityAnalyzer: detects safe module and avoids false positives on 0x00 operands" {
    const allocator = std.testing.allocator;

    var analyzer = BinarySecurityAnalyzer.init(allocator, .{});

    // 20 repetitions of (local.get 0, i32.const 0, drop, drop) -> >64 bytes containing many 0x00 immediates
    var body_bytes: [81]u8 = undefined;
    for (0..20) |i| {
        body_bytes[i * 4 + 0] = 0x20;
        body_bytes[i * 4 + 1] = 0x00;
        body_bytes[i * 4 + 2] = 0x41;
        body_bytes[i * 4 + 3] = 0x00;
    }
    body_bytes[80] = 0x0B;

    var funcs = [_]u32{0};
    var bodies = [_]module.FuncBody{.{ .locals = &.{}, .code = &body_bytes }};
    var mod = module.Module{
        .allocator = allocator,
        .imports = &.{},
        .functions = &funcs,
        .codes = &bodies,
    };

    const report = try analyzer.analyzeModule(&mod);
    try std.testing.expect(report.is_safe);
}

test "BinarySecurityAnalyzer: detects recursion cycles and marks unsafe" {
    const allocator = std.testing.allocator;

    var analyzer = BinarySecurityAnalyzer.init(allocator, .{
        .max_allowed_recursion_depth = 50,
    });

    const code0 = [_]u8{ 0x10, 0x01, 0x0B };
    const code1 = [_]u8{ 0x10, 0x00, 0x0B };

    var funcs = [_]u32{ 0, 0 };
    var bodies = [_]module.FuncBody{
        .{ .locals = &.{}, .code = &code0 },
        .{ .locals = &.{}, .code = &code1 },
    };

    var mod = module.Module{
        .allocator = allocator,
        .imports = &.{},
        .functions = &funcs,
        .codes = &bodies,
    };

    const report = try analyzer.analyzeModule(&mod);
    try std.testing.expect(!report.is_safe);
    try std.testing.expect(report.has_recursion_cycle);
    try std.testing.expect(report.recursion_cycles_detected >= 1);
}

test "BinarySecurityAnalyzer: rejects unreachable, nesting, br_table, nop sled, and call fanout bombs" {
    const allocator = std.testing.allocator;
    var analyzer = BinarySecurityAnalyzer.init(allocator, .{});

    // 1. Consecutive unreachable sled (> 32) rejected, <= 32 passes.
    {
        var unreach_bad: [34]u8 = @splat(0x00);
        unreach_bad[33] = 0x0B;
        var funcs = [_]u32{0};
        var bodies = [_]module.FuncBody{.{ .locals = &.{}, .code = &unreach_bad }};
        var mod = module.Module{ .allocator = allocator, .imports = &.{}, .functions = &funcs, .codes = &bodies };
        try std.testing.expectError(error.MaliciousBytecodePattern, analyzer.analyzeModule(&mod));

        var unreach_ok: [33]u8 = @splat(0x00);
        unreach_ok[32] = 0x0B;
        bodies[0].code = &unreach_ok;
        const rep = try analyzer.analyzeModule(&mod);
        try std.testing.expect(rep.is_safe);
    }

    // 2. Control-flow nesting bomb (> 128 nested blocks) rejected, depth 128 passes.
    {
        const depth_ok = 128;
        var ok_buf: [depth_ok * 3 + 1]u8 = undefined;
        for (0..depth_ok) |i| {
            ok_buf[i * 2] = 0x02; // block
            ok_buf[i * 2 + 1] = 0x40; // void
        }
        @memset(ok_buf[depth_ok * 2 .. depth_ok * 3 + 1], 0x0B);
        var funcs = [_]u32{0};
        var bodies = [_]module.FuncBody{.{ .locals = &.{}, .code = &ok_buf }};
        var mod = module.Module{ .allocator = allocator, .imports = &.{}, .functions = &funcs, .codes = &bodies };
        const rep = try analyzer.analyzeModule(&mod);
        try std.testing.expect(rep.is_safe);

        const depth_bad = 129;
        var bad_buf: [depth_bad * 3 + 1]u8 = undefined;
        for (0..depth_bad) |i| {
            bad_buf[i * 2] = 0x03; // loop
            bad_buf[i * 2 + 1] = 0x40; // void
        }
        @memset(bad_buf[depth_bad * 2 .. depth_bad * 3 + 1], 0x0B);
        bodies[0].code = &bad_buf;
        try std.testing.expectError(error.MaliciousBytecodePattern, analyzer.analyzeModule(&mod));
    }

    // 3. Pathological br_table jump-table bomb (> 4096 targets) rejected, <= 4096 passes.
    {
        // LEB128(4096) = 0x80, 0x20 -> 4097 label bytes (0x00) + end (0x0B)
        const ok_count: usize = 4096;
        const ok_code = try allocator.alloc(u8, 1 + 2 + (ok_count + 1) + 1);
        defer allocator.free(ok_code);
        ok_code[0] = 0x0E; // br_table
        ok_code[1] = 0x80;
        ok_code[2] = 0x20;
        @memset(ok_code[3 .. 3 + ok_count + 1], 0x00);
        ok_code[ok_code.len - 1] = 0x0B;

        var funcs = [_]u32{0};
        var bodies = [_]module.FuncBody{.{ .locals = &.{}, .code = ok_code }};
        var mod = module.Module{ .allocator = allocator, .imports = &.{}, .functions = &funcs, .codes = &bodies };
        const rep = try analyzer.analyzeModule(&mod);
        try std.testing.expect(rep.is_safe);

        // LEB128(4097) = 0x81, 0x20
        const bad_code = [_]u8{ 0x0E, 0x81, 0x20, 0x00, 0x0B };
        bodies[0].code = &bad_code;
        try std.testing.expectError(error.MaliciousBytecodePattern, analyzer.analyzeModule(&mod));
    }

    // 4. Consecutive nop obfuscation sled (> 256) rejected; 0x01 operands inside i32.const 1 pass.
    {
        var nop_bad: [258]u8 = undefined;
        @memset(nop_bad[0..257], 0x01);
        nop_bad[257] = 0x0B;
        var funcs = [_]u32{0};
        var bodies = [_]module.FuncBody{.{ .locals = &.{}, .code = &nop_bad }};
        var mod = module.Module{ .allocator = allocator, .imports = &.{}, .functions = &funcs, .codes = &bodies };
        try std.testing.expectError(error.MaliciousBytecodePattern, analyzer.analyzeModule(&mod));

        // 300 repetitions of (i32.const 1, drop) -> 901 bytes with 300 0x01 immediates must pass.
        var const1_ok: [300 * 3 + 1]u8 = undefined;
        for (0..300) |i| {
            const1_ok[i * 3 + 0] = 0x41; // i32.const
            const1_ok[i * 3 + 1] = 0x01; // immediate 1 (not nop)
            const1_ok[i * 3 + 2] = 0x1A; // drop
        }
        const1_ok[const1_ok.len - 1] = 0x0B;
        bodies[0].code = &const1_ok;
        const rep = try analyzer.analyzeModule(&mod);
        try std.testing.expect(rep.is_safe);
    }

    // 5. Call-graph fanout bombs: per-function call-site flood & indirect graph edge flood.
    {
        // 4097 call instructions to local func 1 inside func 0.
        const call_flood = try allocator.alloc(u8, 4097 * 2 + 1);
        defer allocator.free(call_flood);
        for (0..4097) |i| {
            call_flood[i * 2] = 0x10;
            call_flood[i * 2 + 1] = 0x01;
        }
        call_flood[call_flood.len - 1] = 0x0B;
        const leaf = [_]u8{0x0B};
        var funcs = [_]u32{ 0, 0 };
        var bodies = [_]module.FuncBody{
            .{ .locals = &.{}, .code = call_flood },
            .{ .locals = &.{}, .code = &leaf },
        };
        var mod = module.Module{ .allocator = allocator, .imports = &.{}, .functions = &funcs, .codes = &bodies };
        try std.testing.expectError(error.MaliciousBytecodePattern, analyzer.analyzeModule(&mod));

        // Call-graph edge fanout bomb via tight edge budget in policy.
        var fanout_analyzer = BinarySecurityAnalyzer.init(allocator, .{ .max_call_graph_edges = 16 });
        var callers_buf: [20 * 2 + 1]u8 = undefined;
        for (0..20) |i| {
            callers_buf[i * 2] = 0x10;
            callers_buf[i * 2 + 1] = 0x01;
        }
        callers_buf[callers_buf.len - 1] = 0x0B;
        bodies[0].code = &callers_buf;
        try std.testing.expectError(error.ExcessiveRecursionDepth, fanout_analyzer.analyzeModule(&mod));
    }
}

pub const CycleDetector = struct {
    pub const Color = enum(u8) { white = 0, gray = 1, black = 2 };

    pub fn hasRecursionCycle(allocator: std.mem.Allocator, num_nodes: usize, adj: []const []const u32) !bool {
        if (num_nodes == 0) return false;
        const colors = try allocator.alloc(Color, num_nodes);
        defer allocator.free(colors);
        @memset(colors, .white);

        for (0..num_nodes) |i| {
            if (colors[i] == .white) {
                if (try dfs(i, colors, adj)) return true;
            }
        }
        return false;
    }

    fn dfs(u: usize, colors: []Color, adj: []const []const u32) !bool {
        colors[u] = .gray;
        if (u < adj.len) {
            for (adj[u]) |v| {
                const next = @as(usize, v);
                if (next < colors.len) {
                    if (colors[next] == .gray) return true;
                    if (colors[next] == .white) {
                        if (try dfs(next, colors, adj)) return true;
                    }
                }
            }
        }
        colors[u] = .black;
        return false;
    }
};
