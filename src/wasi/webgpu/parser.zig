//! parser.zig — Formal recursive descent WGSL parser

const std = @import("std");
const ast = @import("ast.zig");

pub const WgslTokenType = ast.WgslTokenType;
pub const WgslToken = ast.WgslToken;
pub const WgslLexer = ast.WgslLexer;
pub const WgslDataType = ast.WgslDataType;
pub const StorageAccess = ast.StorageAccess;
pub const AddressSpace = ast.AddressSpace;
pub const WgslStructField = ast.WgslStructField;
pub const WgslStructDef = ast.WgslStructDef;
pub const WgslBufferBinding = ast.WgslBufferBinding;
pub const UnaryOp = ast.UnaryOp;
pub const BinaryOp = ast.BinaryOp;
pub const WgslExpr = ast.WgslExpr;
pub const WgslStmt = ast.WgslStmt;
pub const WgslComputeFunction = ast.WgslComputeFunction;
pub const WgslModule = ast.WgslModule;

pub const WgslParser = struct {
    arena: *std.heap.ArenaAllocator,
    lexer: WgslLexer,
    current: WgslToken,
    allocator: std.mem.Allocator,

    pub fn init(child_allocator: std.mem.Allocator, source: []const u8) !WgslParser {
        const arena = try child_allocator.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(child_allocator);
        var p = WgslParser{
            .arena = arena,
            .lexer = WgslLexer.init(source),
            .current = undefined,
            .allocator = arena.allocator(),
        };
        p.advance();
        return p;
    }

    pub fn deinit(self: *WgslParser) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
    }

    fn advance(self: *WgslParser) void {
        self.current = self.lexer.nextToken();
    }

    fn match(self: *WgslParser, expected: WgslTokenType) bool {
        if (self.current.token_type == expected) {
            self.advance();
            return true;
        }
        return false;
    }

    fn expect(self: *WgslParser, expected: WgslTokenType) !WgslToken {
        if (self.current.token_type == expected) {
            const tok = self.current;
            self.advance();
            return tok;
        }
        return error.UnexpectedToken;
    }

    fn expectU32(self: *WgslParser) !u32 {
        const tok = try self.expect(.number_int);
        return std.math.cast(u32, tok.int_val) orelse return error.IntegerOverflow;
    }

    fn parseScalarType(self: *WgslParser) !WgslDataType {
        if (self.match(.kw_f32)) return .f32_t;
        if (self.match(.kw_u32)) return .u32_t;
        if (self.match(.kw_i32)) return .i32_t;
        if (self.match(.kw_bool)) return .bool_t;
        return error.UnsupportedType;
    }

    fn parseStructDef(self: *WgslParser) !WgslStructDef {
        _ = try self.expect(.kw_struct);
        const name_tok = try self.expect(.identifier);
        _ = try self.expect(.lbrace);
        var fields = std.ArrayList(WgslStructField).empty;
        defer fields.deinit(self.allocator);
        var offset: usize = 0;
        while (self.current.token_type != .rbrace and self.current.token_type != .eof) {
            const fname = try self.expect(.identifier);
            _ = try self.expect(.colon);
            const ftype = try self.parseScalarType();
            _ = self.match(.comma) or self.match(.semicolon);
            try fields.append(self.allocator, .{
                .name = fname.text,
                .data_type = ftype,
                .offset_bytes = offset,
            });
            offset += 4;
        }
        _ = try self.expect(.rbrace);
        _ = self.match(.semicolon);
        return .{
            .name = name_tok.text,
            .fields = try self.allocator.dupe(WgslStructField, fields.items),
        };
    }

    fn parseBindingDecl(self: *WgslParser) !WgslBufferBinding {
        var group_val: ?u32 = null;
        var binding_val: ?u32 = null;
        while (self.current.token_type == .attr_group or self.current.token_type == .attr_binding) {
            if (self.match(.attr_group)) {
                _ = try self.expect(.lparen);
                group_val = try self.expectU32();
                _ = try self.expect(.rparen);
            } else if (self.match(.attr_binding)) {
                _ = try self.expect(.lparen);
                binding_val = try self.expectU32();
                _ = try self.expect(.rparen);
            }
        }
        const g = group_val orelse return error.UnexpectedToken;
        const b = binding_val orelse return error.UnexpectedToken;

        _ = try self.expect(.kw_var);
        _ = try self.expect(.op_less);
        var addr_space: AddressSpace = .storage;
        var access: StorageAccess = .read_only;
        if (self.match(.kw_uniform)) {
            addr_space = .uniform;
            access = .read_only;
        } else {
            _ = try self.expect(.kw_storage);
            if (self.match(.comma)) {
                if (self.match(.kw_read_write)) {
                    access = .read_write;
                } else {
                    _ = try self.expect(.kw_read);
                    access = .read_only;
                }
            }
        }
        _ = try self.expect(.op_greater);

        const name_tok = try self.expect(.identifier);
        _ = try self.expect(.colon);

        var elem_type: WgslDataType = .array_f32;
        var struct_name: []const u8 = "";
        if (self.match(.kw_array)) {
            _ = try self.expect(.op_less);
            if (self.match(.kw_f32)) {
                elem_type = .array_f32;
            } else if (self.match(.kw_u32)) {
                elem_type = .array_u32;
            } else if (self.match(.kw_i32)) {
                elem_type = .array_i32;
            } else {
                return error.UnsupportedArrayElementType;
            }
            _ = try self.expect(.op_greater);
        } else if (self.match(.kw_f32)) {
            elem_type = .f32_t;
        } else if (self.match(.kw_u32)) {
            elem_type = .u32_t;
        } else if (self.match(.kw_i32)) {
            elem_type = .i32_t;
        } else if (self.current.token_type == .identifier) {
            elem_type = .struct_t;
            struct_name = self.current.text;
            self.advance();
        } else {
            return error.UnsupportedArrayElementType;
        }
        _ = try self.expect(.semicolon);

        return .{
            .group = g,
            .binding = b,
            .name = name_tok.text,
            .access = access,
            .address_space = addr_space,
            .element_type = elem_type,
            .struct_name = struct_name,
        };
    }

    fn parseWorkgroupSize(self: *WgslParser) ![3]u32 {
        var wg_size = [3]u32{ 1, 1, 1 };
        _ = try self.expect(.lparen);
        wg_size[0] = try self.expectU32();
        if (self.match(.comma)) {
            wg_size[1] = try self.expectU32();
            if (self.match(.comma)) {
                wg_size[2] = try self.expectU32();
            }
        }
        _ = try self.expect(.rparen);
        if (wg_size[0] == 0 or wg_size[1] == 0 or wg_size[2] == 0) {
            return error.InvalidWorkgroupSize;
        }
        return wg_size;
    }

    fn parseComputeFn(self: *WgslParser) !WgslComputeFunction {
        var saw_compute = false;
        var wg_size = [3]u32{ 1, 1, 1 };
        while (self.current.token_type == .attr_compute or self.current.token_type == .attr_workgroup_size) {
            if (self.match(.attr_compute)) {
                saw_compute = true;
            } else if (self.match(.attr_workgroup_size)) {
                wg_size = try self.parseWorkgroupSize();
            }
        }
        if (!saw_compute) return error.NoComputeEntryPointFound;

        _ = try self.expect(.kw_fn);
        const fn_name = try self.expect(.identifier);
        _ = try self.expect(.lparen);

        var param_name: []const u8 = "id";
        var local_param_name: []const u8 = "";
        var workgroup_param_name: []const u8 = "";

        while (self.current.token_type != .rparen and self.current.token_type != .eof) {
            var builtin_kind: []const u8 = "global_invocation_id";
            if (self.match(.attr_builtin)) {
                _ = try self.expect(.lparen);
                const b_tok = try self.expect(.identifier);
                builtin_kind = b_tok.text;
                _ = try self.expect(.rparen);
            }
            const p_tok = try self.expect(.identifier);
            if (std.mem.eql(u8, builtin_kind, "local_invocation_id")) {
                local_param_name = p_tok.text;
            } else if (std.mem.eql(u8, builtin_kind, "workgroup_id")) {
                workgroup_param_name = p_tok.text;
            } else {
                param_name = p_tok.text;
            }
            _ = try self.expect(.colon);
            if (self.match(.kw_vec3)) {
                _ = try self.expect(.op_less);
                _ = try self.expect(.kw_u32);
                _ = try self.expect(.op_greater);
            } else {
                _ = try self.parseScalarType();
            }
            _ = self.match(.comma);
        }
        _ = try self.expect(.rparen);
        _ = try self.expect(.lbrace);

        const final_stmts = try self.parseBlockStatements();
        return .{
            .name = fn_name.text,
            .workgroup_size = wg_size,
            .param_name = param_name,
            .local_param_name = local_param_name,
            .workgroup_param_name = workgroup_param_name,
            .statements = final_stmts,
        };
    }

    pub fn parseModule(self: *WgslParser) !WgslModule {
        errdefer self.deinit();

        var structs_list = std.ArrayList(WgslStructDef).empty;
        defer structs_list.deinit(self.allocator);
        var bindings_list = std.ArrayList(WgslBufferBinding).empty;
        defer bindings_list.deinit(self.allocator);

        var compute_fn: ?WgslComputeFunction = null;

        while (self.current.token_type != .eof) {
            if (self.current.token_type == .kw_struct) {
                try structs_list.append(self.allocator, try self.parseStructDef());
            } else if (self.current.token_type == .attr_group or self.current.token_type == .attr_binding) {
                try bindings_list.append(self.allocator, try self.parseBindingDecl());
            } else if (self.current.token_type == .attr_compute or self.current.token_type == .attr_workgroup_size) {
                compute_fn = try self.parseComputeFn();
            } else if (self.current.token_type == .token_error) {
                return error.InvalidNumberLiteral;
            } else {
                self.advance();
            }
        }

        const ep = compute_fn orelse return error.NoComputeEntryPointFound;
        return .{
            .arena = self.arena,
            .structs = try self.allocator.dupe(WgslStructDef, structs_list.items),
            .bindings = try self.allocator.dupe(WgslBufferBinding, bindings_list.items),
            .entry_point = ep,
        };
    }

    fn parseBlockStatements(self: *WgslParser) anyerror![]WgslStmt {
        var stmts_list = std.ArrayList(WgslStmt).empty;
        defer stmts_list.deinit(self.allocator);
        while (self.current.token_type != .rbrace and self.current.token_type != .eof) {
            try stmts_list.append(self.allocator, try self.parseStatement());
        }
        _ = try self.expect(.rbrace);
        return try self.allocator.dupe(WgslStmt, stmts_list.items);
    }

    fn parseIfStatement(self: *WgslParser) anyerror!WgslStmt {
        const cond = try self.parseExpression();
        _ = try self.expect(.lbrace);
        const then_stmts = try self.parseBlockStatements();
        var else_stmts: []WgslStmt = &.{};
        if (self.match(.kw_else)) {
            if (self.match(.kw_if)) {
                const nested = try self.parseIfStatement();
                const arr = try self.allocator.alloc(WgslStmt, 1);
                arr[0] = nested;
                else_stmts = arr;
            } else {
                _ = try self.expect(.lbrace);
                else_stmts = try self.parseBlockStatements();
            }
        }
        return .{
            .if_stmt = .{
                .condition = cond,
                .then_body = then_stmts,
                .else_body = else_stmts,
            },
        };
    }

    fn parseStatement(self: *WgslParser) anyerror!WgslStmt {
        if (self.match(.kw_let)) {
            const name = try self.expect(.identifier);
            if (self.match(.colon)) {
                _ = try self.parseScalarType();
            }
            _ = try self.expect(.op_assign);
            const expr = try self.parseExpression();
            _ = try self.expect(.semicolon);
            return .{ .let_decl = .{ .name = name.text, .init_expr = expr } };
        } else if (self.match(.kw_var)) {
            const name = try self.expect(.identifier);
            var dt: WgslDataType = .f32_t;
            if (self.match(.colon)) {
                dt = try self.parseScalarType();
            }
            var init_expr = WgslExpr{ .literal_float = 0.0 };
            if (self.match(.op_assign)) {
                init_expr = try self.parseExpression();
            }
            _ = try self.expect(.semicolon);
            return .{ .var_decl = .{ .name = name.text, .data_type = dt, .init_expr = init_expr } };
        } else if (self.match(.kw_if)) {
            return try self.parseIfStatement();
        } else if (self.match(.kw_for)) {
            _ = try self.expect(.lparen);
            _ = try self.expect(.kw_var);
            const var_name = try self.expect(.identifier);
            _ = try self.expect(.colon);
            if (!self.match(.kw_u32)) {
                _ = try self.expect(.kw_i32);
            }
            _ = try self.expect(.op_assign);
            const init_val = try self.expectU32();
            _ = try self.expect(.semicolon);

            _ = try self.expect(.identifier);
            _ = try self.expect(.op_less);
            const bound_val = try self.expectU32();
            _ = try self.expect(.semicolon);

            while (self.current.token_type != .rparen and self.current.token_type != .eof) self.advance();
            _ = try self.expect(.rparen);
            _ = try self.expect(.lbrace);
            const body = try self.parseBlockStatements();

            return .{
                .for_loop = .{
                    .init_var = var_name.text,
                    .init_val = @intCast(init_val),
                    .bound_val = @intCast(bound_val),
                    .body = body,
                },
            };
        } else if (self.match(.kw_return)) {
            _ = try self.expect(.semicolon);
            return .return_stmt;
        } else {
            const target_tok = try self.expect(.identifier);
            var index_expr: ?WgslExpr = null;
            if (self.match(.lbracket)) {
                index_expr = try self.parseExpression();
                _ = try self.expect(.rbracket);
            }
            _ = try self.expect(.op_assign);
            const val_expr = try self.parseExpression();
            _ = try self.expect(.semicolon);

            return .{
                .assign = .{
                    .target = target_tok.text,
                    .index_expr = index_expr,
                    .value_expr = val_expr,
                },
            };
        }
    }

    fn makeBinary(self: *WgslParser, op: BinaryOp, lhs: WgslExpr, rhs: WgslExpr) !WgslExpr {
        const p_lhs = try self.allocator.create(WgslExpr);
        p_lhs.* = lhs;
        const p_rhs = try self.allocator.create(WgslExpr);
        p_rhs.* = rhs;
        return .{ .binary = .{ .op = op, .lhs = p_lhs, .rhs = p_rhs } };
    }

    fn parseExpression(self: *WgslParser) anyerror!WgslExpr {
        return try self.parseLogicalOr();
    }

    fn parseLogicalOr(self: *WgslParser) anyerror!WgslExpr {
        var lhs = try self.parseLogicalAnd();
        while (self.match(.op_or_or)) {
            const rhs = try self.parseLogicalAnd();
            lhs = try self.makeBinary(.logical_or, lhs, rhs);
        }
        return lhs;
    }

    fn parseLogicalAnd(self: *WgslParser) anyerror!WgslExpr {
        var lhs = try self.parseBitOr();
        while (self.match(.op_and_and)) {
            const rhs = try self.parseBitOr();
            lhs = try self.makeBinary(.logical_and, lhs, rhs);
        }
        return lhs;
    }

    fn parseBitOr(self: *WgslParser) anyerror!WgslExpr {
        var lhs = try self.parseBitXor();
        while (self.match(.op_pipe)) {
            const rhs = try self.parseBitXor();
            lhs = try self.makeBinary(.bit_or, lhs, rhs);
        }
        return lhs;
    }

    fn parseBitXor(self: *WgslParser) anyerror!WgslExpr {
        var lhs = try self.parseBitAnd();
        while (self.match(.op_caret)) {
            const rhs = try self.parseBitAnd();
            lhs = try self.makeBinary(.bit_xor, lhs, rhs);
        }
        return lhs;
    }

    fn parseBitAnd(self: *WgslParser) anyerror!WgslExpr {
        var lhs = try self.parseEquality();
        while (self.match(.op_amp)) {
            const rhs = try self.parseEquality();
            lhs = try self.makeBinary(.bit_and, lhs, rhs);
        }
        return lhs;
    }

    fn parseEquality(self: *WgslParser) anyerror!WgslExpr {
        var lhs = try self.parseComparison();
        while (self.current.token_type == .op_eq or self.current.token_type == .op_not_eq) {
            const op: BinaryOp = if (self.current.token_type == .op_eq) .equal else .not_equal;
            self.advance();
            const rhs = try self.parseComparison();
            lhs = try self.makeBinary(op, lhs, rhs);
        }
        return lhs;
    }

    fn parseComparison(self: *WgslParser) anyerror!WgslExpr {
        var lhs = try self.parseShift();
        while (true) {
            const op: BinaryOp = switch (self.current.token_type) {
                .op_less => .less,
                .op_less_eq => .less_eq,
                .op_greater => .greater,
                .op_greater_eq => .greater_eq,
                else => break,
            };
            self.advance();
            const rhs = try self.parseShift();
            lhs = try self.makeBinary(op, lhs, rhs);
        }
        return lhs;
    }

    fn parseShift(self: *WgslParser) anyerror!WgslExpr {
        var lhs = try self.parseAdditive();
        while (self.current.token_type == .op_shl or self.current.token_type == .op_shr) {
            const op: BinaryOp = if (self.current.token_type == .op_shl) .shl else .shr;
            self.advance();
            const rhs = try self.parseAdditive();
            lhs = try self.makeBinary(op, lhs, rhs);
        }
        return lhs;
    }

    fn parseAdditive(self: *WgslParser) anyerror!WgslExpr {
        var lhs = try self.parseMultiplicative();
        while (self.current.token_type == .op_plus or self.current.token_type == .op_minus) {
            const op: BinaryOp = if (self.current.token_type == .op_plus) .add else .sub;
            self.advance();
            const rhs = try self.parseMultiplicative();
            lhs = try self.makeBinary(op, lhs, rhs);
        }
        return lhs;
    }

    fn parseMultiplicative(self: *WgslParser) anyerror!WgslExpr {
        var lhs = try self.parseUnary();
        while (self.current.token_type == .op_star or self.current.token_type == .op_slash or self.current.token_type == .op_percent) {
            const op: BinaryOp = switch (self.current.token_type) {
                .op_star => .mul,
                .op_slash => .div,
                .op_percent => .mod,
                else => unreachable,
            };
            self.advance();
            const rhs = try self.parseUnary();
            lhs = try self.makeBinary(op, lhs, rhs);
        }
        return lhs;
    }

    fn parseUnary(self: *WgslParser) anyerror!WgslExpr {
        if (self.match(.op_minus)) {
            const operand = try self.parseUnary();
            const p = try self.allocator.create(WgslExpr);
            p.* = operand;
            return .{ .unary = .{ .op = .neg, .operand = p } };
        }
        if (self.match(.op_bang)) {
            const operand = try self.parseUnary();
            const p = try self.allocator.create(WgslExpr);
            p.* = operand;
            return .{ .unary = .{ .op = .logical_not, .operand = p } };
        }
        return try self.parsePrimary();
    }

    fn parsePrimary(self: *WgslParser) anyerror!WgslExpr {
        if (self.current.token_type == .number_float) {
            const val = self.current.float_val;
            self.advance();
            return .{ .literal_float = val };
        } else if (self.current.token_type == .number_int) {
            const val = self.current.int_val;
            self.advance();
            return .{ .literal_int = val };
        } else if (self.match(.kw_true)) {
            return .{ .literal_bool = true };
        } else if (self.match(.kw_false)) {
            return .{ .literal_bool = false };
        } else if (self.current.token_type == .identifier) {
            const ident = self.current.text;
            self.advance();
            if (self.match(.dot)) {
                const member = try self.expect(.identifier);
                return .{ .member_access = .{ .base = ident, .member = member.text } };
            } else if (self.match(.lbracket)) {
                const idx = try self.parseExpression();
                _ = try self.expect(.rbracket);
                const p_idx = try self.allocator.create(WgslExpr);
                p_idx.* = idx;
                return .{ .array_index = .{ .array_name = ident, .index_expr = p_idx } };
            }
            return .{ .identifier = ident };
        } else if (self.match(.lparen)) {
            const inner = try self.parseExpression();
            _ = try self.expect(.rparen);
            return inner;
        }
        return error.InvalidExpression;
    }
};
