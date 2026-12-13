//! ast.zig — WGSL lexer and typed AST representation

const std = @import("std");

pub const WgslTokenType = enum {
    eof,
    token_error,
    identifier,
    number_int,
    number_float,
    kw_fn,
    kw_var,
    kw_let,
    kw_struct,
    kw_storage,
    kw_uniform,
    kw_read,
    kw_read_write,
    kw_array,
    kw_for,
    kw_while,
    kw_if,
    kw_else,
    kw_return,
    kw_f32,
    kw_u32,
    kw_i32,
    kw_bool,
    kw_true,
    kw_false,
    kw_vec3,
    attr_compute,
    attr_workgroup_size,
    attr_group,
    attr_binding,
    attr_builtin,
    op_plus,
    op_minus,
    op_star,
    op_slash,
    op_percent,
    op_amp,
    op_pipe,
    op_caret,
    op_shl,
    op_shr,
    op_and_and,
    op_or_or,
    op_bang,
    op_assign,
    op_less,
    op_greater,
    op_less_eq,
    op_greater_eq,
    op_eq,
    op_not_eq,
    lparen,
    rparen,
    lbrace,
    rbrace,
    lbracket,
    rbracket,
    colon,
    semicolon,
    comma,
    dot,
};

pub const WgslToken = struct {
    token_type: WgslTokenType,
    text: []const u8,
    int_val: i64 = 0,
    float_val: f64 = 0.0,
};

pub const WgslLexer = struct {
    source: []const u8,
    pos: usize = 0,

    pub fn init(source: []const u8) WgslLexer {
        return .{ .source = source, .pos = 0 };
    }

    fn skipWhitespaceAndComments(self: *WgslLexer) void {
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.pos += 1;
            } else if (c == '/' and self.pos + 1 < self.source.len and self.source[self.pos + 1] == '/') {
                self.pos += 2;
                while (self.pos < self.source.len and self.source[self.pos] != '\n') {
                    self.pos += 1;
                }
            } else {
                break;
            }
        }
    }

    pub fn nextToken(self: *WgslLexer) WgslToken {
        while (true) {
            self.skipWhitespaceAndComments();
            if (self.pos >= self.source.len) {
                return .{ .token_type = .eof, .text = "" };
            }

            const start = self.pos;
            const c = self.source[self.pos];

            if (c == '@') {
                self.pos += 1;
                const ident_start = self.pos;
                while (self.pos < self.source.len and (std.ascii.isAlphanumeric(self.source[self.pos]) or self.source[self.pos] == '_')) {
                    self.pos += 1;
                }
                const attr_name = self.source[ident_start..self.pos];
                if (std.mem.eql(u8, attr_name, "compute")) return .{ .token_type = .attr_compute, .text = self.source[start..self.pos] };
                if (std.mem.eql(u8, attr_name, "workgroup_size")) return .{ .token_type = .attr_workgroup_size, .text = self.source[start..self.pos] };
                if (std.mem.eql(u8, attr_name, "group")) return .{ .token_type = .attr_group, .text = self.source[start..self.pos] };
                if (std.mem.eql(u8, attr_name, "binding")) return .{ .token_type = .attr_binding, .text = self.source[start..self.pos] };
                if (std.mem.eql(u8, attr_name, "builtin")) return .{ .token_type = .attr_builtin, .text = self.source[start..self.pos] };
                return .{ .token_type = .identifier, .text = self.source[start..self.pos] };
            }

            if (std.ascii.isAlphabetic(c) or c == '_') {
                while (self.pos < self.source.len and (std.ascii.isAlphanumeric(self.source[self.pos]) or self.source[self.pos] == '_')) {
                    self.pos += 1;
                }
                const txt = self.source[start..self.pos];
                if (std.mem.eql(u8, txt, "fn")) return .{ .token_type = .kw_fn, .text = txt };
                if (std.mem.eql(u8, txt, "var")) return .{ .token_type = .kw_var, .text = txt };
                if (std.mem.eql(u8, txt, "let")) return .{ .token_type = .kw_let, .text = txt };
                if (std.mem.eql(u8, txt, "struct")) return .{ .token_type = .kw_struct, .text = txt };
                if (std.mem.eql(u8, txt, "storage")) return .{ .token_type = .kw_storage, .text = txt };
                if (std.mem.eql(u8, txt, "uniform")) return .{ .token_type = .kw_uniform, .text = txt };
                if (std.mem.eql(u8, txt, "read")) return .{ .token_type = .kw_read, .text = txt };
                if (std.mem.eql(u8, txt, "read_write")) return .{ .token_type = .kw_read_write, .text = txt };
                if (std.mem.eql(u8, txt, "array")) return .{ .token_type = .kw_array, .text = txt };
                if (std.mem.eql(u8, txt, "for")) return .{ .token_type = .kw_for, .text = txt };
                if (std.mem.eql(u8, txt, "while")) return .{ .token_type = .kw_while, .text = txt };
                if (std.mem.eql(u8, txt, "if")) return .{ .token_type = .kw_if, .text = txt };
                if (std.mem.eql(u8, txt, "else")) return .{ .token_type = .kw_else, .text = txt };
                if (std.mem.eql(u8, txt, "return")) return .{ .token_type = .kw_return, .text = txt };
                if (std.mem.eql(u8, txt, "f32")) return .{ .token_type = .kw_f32, .text = txt };
                if (std.mem.eql(u8, txt, "u32")) return .{ .token_type = .kw_u32, .text = txt };
                if (std.mem.eql(u8, txt, "i32")) return .{ .token_type = .kw_i32, .text = txt };
                if (std.mem.eql(u8, txt, "bool")) return .{ .token_type = .kw_bool, .text = txt };
                if (std.mem.eql(u8, txt, "true")) return .{ .token_type = .kw_true, .text = txt };
                if (std.mem.eql(u8, txt, "false")) return .{ .token_type = .kw_false, .text = txt };
                if (std.mem.eql(u8, txt, "vec3")) return .{ .token_type = .kw_vec3, .text = txt };
                return .{ .token_type = .identifier, .text = txt };
            }

            if (std.ascii.isDigit(c)) {
                var is_float = false;
                if (c == '0' and self.pos + 1 < self.source.len and (self.source[self.pos + 1] == 'x' or self.source[self.pos + 1] == 'X')) {
                    self.pos += 2;
                    while (self.pos < self.source.len and std.ascii.isHex(self.source[self.pos])) {
                        self.pos += 1;
                    }
                    const hex_txt = self.source[start + 2 .. self.pos];
                    if (self.pos < self.source.len and (self.source[self.pos] == 'u' or self.source[self.pos] == 'i')) {
                        self.pos += 1;
                    }
                    const val = std.fmt.parseInt(i64, hex_txt, 16) catch {
                        return .{ .token_type = .token_error, .text = self.source[start..self.pos] };
                    };
                    return .{ .token_type = .number_int, .text = self.source[start..self.pos], .int_val = val };
                }

                while (self.pos < self.source.len and (std.ascii.isDigit(self.source[self.pos]) or self.source[self.pos] == '.')) {
                    if (self.source[self.pos] == '.') is_float = true;
                    self.pos += 1;
                }
                const num_end = self.pos;
                if (self.pos < self.source.len and (self.source[self.pos] == 'u' or self.source[self.pos] == 'i' or self.source[self.pos] == 'f')) {
                    if (self.source[self.pos] == 'f') is_float = true;
                    self.pos += 1;
                }
                const txt = self.source[start..num_end];
                if (is_float) {
                    const val = std.fmt.parseFloat(f64, txt) catch {
                        return .{ .token_type = .token_error, .text = self.source[start..self.pos] };
                    };
                    return .{ .token_type = .number_float, .text = self.source[start..self.pos], .float_val = val };
                } else {
                    const val = std.fmt.parseInt(i64, txt, 10) catch {
                        return .{ .token_type = .token_error, .text = self.source[start..self.pos] };
                    };
                    return .{ .token_type = .number_int, .text = self.source[start..self.pos], .int_val = val };
                }
            }

            self.pos += 1;
            switch (c) {
                '+' => return .{ .token_type = .op_plus, .text = "+" },
                '-' => return .{ .token_type = .op_minus, .text = "-" },
                '*' => return .{ .token_type = .op_star, .text = "*" },
                '/' => return .{ .token_type = .op_slash, .text = "/" },
                '%' => return .{ .token_type = .op_percent, .text = "%" },
                '^' => return .{ .token_type = .op_caret, .text = "^" },
                '&' => {
                    if (self.pos < self.source.len and self.source[self.pos] == '&') {
                        self.pos += 1;
                        return .{ .token_type = .op_and_and, .text = "&&" };
                    }
                    return .{ .token_type = .op_amp, .text = "&" };
                },
                '|' => {
                    if (self.pos < self.source.len and self.source[self.pos] == '|') {
                        self.pos += 1;
                        return .{ .token_type = .op_or_or, .text = "||" };
                    }
                    return .{ .token_type = .op_pipe, .text = "|" };
                },
                '!' => {
                    if (self.pos < self.source.len and self.source[self.pos] == '=') {
                        self.pos += 1;
                        return .{ .token_type = .op_not_eq, .text = "!=" };
                    }
                    return .{ .token_type = .op_bang, .text = "!" };
                },
                '=' => {
                    if (self.pos < self.source.len and self.source[self.pos] == '=') {
                        self.pos += 1;
                        return .{ .token_type = .op_eq, .text = "==" };
                    }
                    return .{ .token_type = .op_assign, .text = "=" };
                },
                '<' => {
                    if (self.pos < self.source.len and self.source[self.pos] == '=') {
                        self.pos += 1;
                        return .{ .token_type = .op_less_eq, .text = "<=" };
                    }
                    if (self.pos < self.source.len and self.source[self.pos] == '<') {
                        self.pos += 1;
                        return .{ .token_type = .op_shl, .text = "<<" };
                    }
                    return .{ .token_type = .op_less, .text = "<" };
                },
                '>' => {
                    if (self.pos < self.source.len and self.source[self.pos] == '=') {
                        self.pos += 1;
                        return .{ .token_type = .op_greater_eq, .text = ">=" };
                    }
                    if (self.pos < self.source.len and self.source[self.pos] == '>') {
                        self.pos += 1;
                        return .{ .token_type = .op_shr, .text = ">>" };
                    }
                    return .{ .token_type = .op_greater, .text = ">" };
                },
                '(' => return .{ .token_type = .lparen, .text = "(" },
                ')' => return .{ .token_type = .rparen, .text = ")" },
                '{' => return .{ .token_type = .lbrace, .text = "{" },
                '}' => return .{ .token_type = .rbrace, .text = "}" },
                '[' => return .{ .token_type = .lbracket, .text = "[" },
                ']' => return .{ .token_type = .rbracket, .text = "]" },
                ':' => return .{ .token_type = .colon, .text = ":" },
                ';' => return .{ .token_type = .semicolon, .text = ";" },
                ',' => return .{ .token_type = .comma, .text = "," },
                '.' => return .{ .token_type = .dot, .text = "." },
                else => continue,
            }
        }
    }
};

pub const WgslDataType = enum {
    f32_t,
    u32_t,
    i32_t,
    bool_t,
    vec3_u32,
    array_f32,
    array_u32,
    array_i32,
    struct_t,
};

pub const StorageAccess = enum {
    read_only,
    read_write,
};

pub const AddressSpace = enum {
    storage,
    uniform,
};

pub const WgslStructField = struct {
    name: []const u8,
    data_type: WgslDataType,
    offset_bytes: usize,
};

pub const WgslStructDef = struct {
    name: []const u8,
    fields: []WgslStructField,
};

pub const WgslBufferBinding = struct {
    group: u32,
    binding: u32,
    name: []const u8,
    access: StorageAccess,
    address_space: AddressSpace = .storage,
    element_type: WgslDataType,
    struct_name: []const u8 = "",
};

pub const UnaryOp = enum {
    neg,
    logical_not,
};

pub const BinaryOp = enum {
    add,
    sub,
    mul,
    div,
    mod,
    bit_and,
    bit_or,
    bit_xor,
    shl,
    shr,
    less,
    less_eq,
    greater,
    greater_eq,
    equal,
    not_equal,
    logical_and,
    logical_or,
};

pub const WgslExpr = union(enum) {
    identifier: []const u8,
    literal_int: i64,
    literal_float: f64,
    literal_bool: bool,
    member_access: struct {
        base: []const u8,
        member: []const u8,
    },
    array_index: struct {
        array_name: []const u8,
        index_expr: *WgslExpr,
    },
    unary: struct {
        op: UnaryOp,
        operand: *WgslExpr,
    },
    binary: struct {
        op: BinaryOp,
        lhs: *WgslExpr,
        rhs: *WgslExpr,
    },
};

pub const WgslStmt = union(enum) {
    let_decl: struct {
        name: []const u8,
        init_expr: WgslExpr,
    },
    var_decl: struct {
        name: []const u8,
        data_type: WgslDataType,
        init_expr: WgslExpr,
    },
    assign: struct {
        target: []const u8,
        index_expr: ?WgslExpr,
        value_expr: WgslExpr,
    },
    if_stmt: struct {
        condition: WgslExpr,
        then_body: []WgslStmt,
        else_body: []WgslStmt,
    },
    for_loop: struct {
        init_var: []const u8,
        init_val: i64,
        bound_val: i64,
        body: []WgslStmt,
    },
    return_stmt,
};

pub const WgslComputeFunction = struct {
    name: []const u8,
    workgroup_size: [3]u32,
    param_name: []const u8,
    local_param_name: []const u8 = "",
    workgroup_param_name: []const u8 = "",
    statements: []WgslStmt,
};

pub const WgslModule = struct {
    arena: *std.heap.ArenaAllocator,
    structs: []WgslStructDef = &.{},
    bindings: []WgslBufferBinding,
    entry_point: WgslComputeFunction,

    pub fn deinit(self: *WgslModule) void {
        const child = self.arena.child_allocator;
        self.arena.deinit();
        child.destroy(self.arena);
    }
};
