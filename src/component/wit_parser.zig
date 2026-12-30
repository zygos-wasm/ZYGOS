const std = @import("std");

pub const WitPrimitiveType = enum(u8) {
    u8 = 0,
    u16 = 1,
    u32 = 2,
    u64 = 3,
    s8 = 4,
    s16 = 5,
    s32 = 6,
    s64 = 7,
    f32 = 8,
    f64 = 9,
    bool = 10,
    char = 11,
    string = 12,
    stream = 13,
    future = 14,
    list = 15,
    option = 16,
    result = 17,
    custom = 18,

    pub fn parse(text: []const u8) WitPrimitiveType {
        if (std.mem.eql(u8, text, "u8")) return .u8;
        if (std.mem.eql(u8, text, "u16")) return .u16;
        if (std.mem.eql(u8, text, "u32")) return .u32;
        if (std.mem.eql(u8, text, "u64")) return .u64;
        if (std.mem.eql(u8, text, "s8")) return .s8;
        if (std.mem.eql(u8, text, "s16")) return .s16;
        if (std.mem.eql(u8, text, "s32")) return .s32;
        if (std.mem.eql(u8, text, "s64")) return .s64;
        if (std.mem.eql(u8, text, "f32") or std.mem.eql(u8, text, "float32")) return .f32;
        if (std.mem.eql(u8, text, "f64") or std.mem.eql(u8, text, "float64")) return .f64;
        if (std.mem.eql(u8, text, "bool")) return .bool;
        if (std.mem.eql(u8, text, "char")) return .char;
        if (std.mem.eql(u8, text, "string")) return .string;
        if (std.mem.startsWith(u8, text, "list<") or std.mem.eql(u8, text, "list")) return .list;
        if (std.mem.startsWith(u8, text, "option<") or std.mem.eql(u8, text, "option")) return .option;
        if (std.mem.startsWith(u8, text, "result<") or std.mem.eql(u8, text, "result")) return .result;
        if (std.mem.startsWith(u8, text, "stream<") or std.mem.eql(u8, text, "stream")) return .stream;
        if (std.mem.startsWith(u8, text, "future<") or std.mem.eql(u8, text, "future")) return .future;
        return .custom;
    }
};

pub const WitField = struct {
    name: []const u8,
    type_kind: WitPrimitiveType,
    type_name: []const u8 = "",
};

pub const WitFunction = struct {
    name: []const u8,
    params: []const WitField,
    results: []const WitPrimitiveType,
    result_names: []const []const u8 = &.{},
    is_async: bool,
};

pub const WitRecord = struct {
    name: []const u8,
    fields: []const WitField,
};

pub const WitVariantCase = struct {
    name: []const u8,
    payload_type: ?[]const u8 = null,
};

pub const WitVariant = struct {
    name: []const u8,
    cases: []const WitVariantCase,
};

pub const WitInterface = struct {
    name: []const u8,
    functions: std.ArrayList(WitFunction),
    records: std.ArrayList(WitRecord),
    variants: std.ArrayList(WitVariant),
    allocator: std.mem.Allocator,

    pub fn init(allocator: std.mem.Allocator, name: []const u8) !WitInterface {
        return .{
            .name = try allocator.dupe(u8, name),
            .functions = .empty,
            .records = .empty,
            .variants = .empty,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *WitInterface) void {
        self.allocator.free(self.name);
        for (self.functions.items) |func| {
            self.allocator.free(func.name);
            for (func.params) |p| {
                self.allocator.free(p.name);
                if (p.type_name.len > 0) self.allocator.free(p.type_name);
            }
            self.allocator.free(func.params);
            self.allocator.free(func.results);
            for (func.result_names) |rn| {
                if (rn.len > 0) self.allocator.free(rn);
            }
            if (func.result_names.len > 0) self.allocator.free(func.result_names);
        }
        self.functions.deinit(self.allocator);

        for (self.records.items) |rec| {
            self.allocator.free(rec.name);
            for (rec.fields) |f| {
                self.allocator.free(f.name);
                if (f.type_name.len > 0) self.allocator.free(f.type_name);
            }
            self.allocator.free(rec.fields);
        }
        self.records.deinit(self.allocator);

        for (self.variants.items) |v| {
            self.allocator.free(v.name);
            for (v.cases) |c| {
                self.allocator.free(c.name);
                if (c.payload_type) |pt| self.allocator.free(pt);
            }
            self.allocator.free(v.cases);
        }
        self.variants.deinit(self.allocator);
    }
};

pub const WitTokenType = enum {
    kw_interface,
    kw_type,
    kw_record,
    kw_variant,
    kw_func,
    kw_async,
    kw_list,
    kw_option,
    kw_result,
    identifier,
    string_literal,
    lbrace,
    rbrace,
    lparen,
    rparen,
    langle,
    rangle,
    colon,
    comma,
    semicolon,
    arrow,
    invalid,
    eof,
};

pub const WitToken = struct {
    type: WitTokenType,
    lexeme: []const u8,
};

pub const WitLexer = struct {
    source: []const u8,
    pos: usize = 0,

    pub fn init(source: []const u8) WitLexer {
        return .{ .source = source, .pos = 0 };
    }

    fn skipWhitespaceAndComments(self: *WitLexer) bool {
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.pos += 1;
            } else if (c == '/' and self.pos + 1 < self.source.len and self.source[self.pos + 1] == '/') {
                self.pos += 2;
                while (self.pos < self.source.len and self.source[self.pos] != '\n') {
                    self.pos += 1;
                }
            } else if (c == '/' and self.pos + 1 < self.source.len and self.source[self.pos + 1] == '*') {
                self.pos += 2;
                var closed = false;
                while (self.pos + 1 < self.source.len) {
                    if (self.source[self.pos] == '*' and self.source[self.pos + 1] == '/') {
                        self.pos += 2;
                        closed = true;
                        break;
                    }
                    self.pos += 1;
                }
                if (!closed) {
                    self.pos = self.source.len;
                    return false;
                }
            } else {
                break;
            }
        }
        return true;
    }

    pub fn next(self: *WitLexer) WitToken {
        if (!self.skipWhitespaceAndComments()) {
            return .{ .type = .invalid, .lexeme = "unterminated comment" };
        }
        if (self.pos >= self.source.len) {
            return .{ .type = .eof, .lexeme = "" };
        }

        const start = self.pos;
        const c = self.source[self.pos];

        if (c == '-' and self.pos + 1 < self.source.len and self.source[self.pos + 1] == '>') {
            self.pos += 2;
            return .{ .type = .arrow, .lexeme = self.source[start..self.pos] };
        }

        if (c == '"') {
            self.pos += 1;
            while (self.pos < self.source.len) {
                const sc = self.source[self.pos];
                if (sc == '\\') {
                    if (self.pos + 1 >= self.source.len) {
                        self.pos = self.source.len;
                        return .{ .type = .invalid, .lexeme = self.source[start..self.pos] };
                    }
                    self.pos += 2;
                    continue;
                }
                if (sc == '"') {
                    self.pos += 1;
                    return .{ .type = .string_literal, .lexeme = self.source[start..self.pos] };
                }
                if (sc == '\n' or sc == '\r') {
                    return .{ .type = .invalid, .lexeme = self.source[start..self.pos] };
                }
                self.pos += 1;
            }
            return .{ .type = .invalid, .lexeme = self.source[start..self.pos] };
        }

        switch (c) {
            '{' => {
                self.pos += 1;
                return .{ .type = .lbrace, .lexeme = "{" };
            },
            '}' => {
                self.pos += 1;
                return .{ .type = .rbrace, .lexeme = "}" };
            },
            '(' => {
                self.pos += 1;
                return .{ .type = .lparen, .lexeme = "(" };
            },
            ')' => {
                self.pos += 1;
                return .{ .type = .rparen, .lexeme = ")" };
            },
            '<' => {
                self.pos += 1;
                return .{ .type = .langle, .lexeme = "<" };
            },
            '>' => {
                self.pos += 1;
                return .{ .type = .rangle, .lexeme = ">" };
            },
            ':' => {
                self.pos += 1;
                return .{ .type = .colon, .lexeme = ":" };
            },
            ',' => {
                self.pos += 1;
                return .{ .type = .comma, .lexeme = "," };
            },
            ';' => {
                self.pos += 1;
                return .{ .type = .semicolon, .lexeme = ";" };
            },
            else => {},
        }

        if (isIdentStart(c)) {
            while (self.pos < self.source.len and isIdentPart(self.source[self.pos])) {
                self.pos += 1;
            }
            const lexeme = self.source[start..self.pos];
            const token_type: WitTokenType = if (std.mem.eql(u8, lexeme, "interface"))
                .kw_interface
            else if (std.mem.eql(u8, lexeme, "record"))
                .kw_record
            else if (std.mem.eql(u8, lexeme, "variant"))
                .kw_variant
            else if (std.mem.eql(u8, lexeme, "type"))
                .kw_type
            else if (std.mem.eql(u8, lexeme, "func"))
                .kw_func
            else if (std.mem.eql(u8, lexeme, "async"))
                .kw_async
            else if (std.mem.eql(u8, lexeme, "list"))
                .kw_list
            else if (std.mem.eql(u8, lexeme, "option"))
                .kw_option
            else if (std.mem.eql(u8, lexeme, "result"))
                .kw_result
            else
                .identifier;

            return .{ .type = token_type, .lexeme = lexeme };
        }

        self.pos += 1;
        return .{ .type = .invalid, .lexeme = self.source[start..self.pos] };
    }

    fn isIdentStart(c: u8) bool {
        return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_' or c == '%';
    }

    fn isIdentPart(c: u8) bool {
        return isIdentStart(c) or (c >= '0' and c <= '9') or c == '-' or c == '.' or c == '@' or c == '/';
    }
};

pub const WitParser = struct {
    lexer: WitLexer,
    allocator: std.mem.Allocator,
    current_token: WitToken,

    pub fn init(allocator: std.mem.Allocator) WitParser {
        return .{
            .lexer = WitLexer.init(""),
            .allocator = allocator,
            .current_token = .{ .type = .eof, .lexeme = "" },
        };
    }

    fn advance(self: *WitParser) void {
        self.current_token = self.lexer.next();
    }

    fn ensureValidToken(self: *const WitParser) !void {
        if (self.current_token.type == .invalid) {
            return error.InvalidToken;
        }
    }

    fn expect(self: *WitParser, token_type: WitTokenType) !void {
        try self.ensureValidToken();
        if (self.current_token.type != token_type) {
            return error.UnexpectedToken;
        }
        self.advance();
    }

    fn expectToken(self: *WitParser, token_type: WitTokenType) !WitToken {
        try self.ensureValidToken();
        if (self.current_token.type != token_type) {
            return error.UnexpectedToken;
        }
        const tok = self.current_token;
        self.advance();
        return tok;
    }

    pub fn parseInterface(self: *WitParser, wit_source: []const u8) !WitInterface {
        self.lexer = WitLexer.init(wit_source);
        self.advance();
        try self.ensureValidToken();

        var iface_name_buf = std.ArrayList(u8).empty;
        defer iface_name_buf.deinit(self.allocator);

        var has_interface_block = false;
        if (self.current_token.type == .kw_interface) {
            has_interface_block = true;
            self.advance();
            try self.ensureValidToken();

            while (self.current_token.type != .lbrace) {
                try self.ensureValidToken();
                switch (self.current_token.type) {
                    .identifier, .colon => {
                        try iface_name_buf.appendSlice(self.allocator, self.current_token.lexeme);
                        self.advance();
                    },
                    else => return error.UnexpectedToken,
                }
            }
            if (iface_name_buf.items.len == 0) return error.UnexpectedToken;
            try self.expect(.lbrace);
        }

        const iface_name = if (iface_name_buf.items.len > 0) iface_name_buf.items else "unnamed";
        var iface = try WitInterface.init(self.allocator, iface_name);
        errdefer iface.deinit();

        while (self.current_token.type != .eof and self.current_token.type != .rbrace) {
            try self.ensureValidToken();
            switch (self.current_token.type) {
                .kw_record => {
                    self.advance();
                    const rname_tok = try self.expectToken(.identifier);
                    try self.expect(.lbrace);

                    var fields = std.ArrayList(WitField).empty;
                    defer fields.deinit(self.allocator);
                    errdefer {
                        for (fields.items) |f| {
                            self.allocator.free(f.name);
                            if (f.type_name.len > 0) self.allocator.free(f.type_name);
                        }
                    }

                    while (self.current_token.type != .rbrace) {
                        try self.ensureValidToken();
                        if (self.current_token.type == .eof) return error.UnexpectedEOF;
                        const fname_tok = try self.expectToken(.identifier);
                        try self.expect(.colon);
                        const ftype = try self.parseTypeString();
                        defer self.allocator.free(ftype);
                        if (self.current_token.type == .comma or self.current_token.type == .semicolon) {
                            self.advance();
                        } else if (self.current_token.type != .rbrace) {
                            return error.UnexpectedToken;
                        }
                        const fname_dup = try self.allocator.dupe(u8, fname_tok.lexeme);
                        errdefer self.allocator.free(fname_dup);
                        const ftype_dup = try self.allocator.dupe(u8, ftype);
                        errdefer self.allocator.free(ftype_dup);
                        try fields.append(self.allocator, .{
                            .name = fname_dup,
                            .type_kind = WitPrimitiveType.parse(ftype),
                            .type_name = ftype_dup,
                        });
                    }
                    try self.expect(.rbrace);

                    const rname_dup = try self.allocator.dupe(u8, rname_tok.lexeme);
                    errdefer self.allocator.free(rname_dup);
                    const owned_fields = try fields.toOwnedSlice(self.allocator);
                    errdefer {
                        for (owned_fields) |f| {
                            self.allocator.free(f.name);
                            if (f.type_name.len > 0) self.allocator.free(f.type_name);
                        }
                        self.allocator.free(owned_fields);
                    }
                    try iface.records.append(self.allocator, .{
                        .name = rname_dup,
                        .fields = owned_fields,
                    });
                },
                .kw_variant => {
                    self.advance();
                    const vname_tok = try self.expectToken(.identifier);
                    try self.expect(.lbrace);

                    var cases = std.ArrayList(WitVariantCase).empty;
                    defer cases.deinit(self.allocator);
                    errdefer {
                        for (cases.items) |c| {
                            self.allocator.free(c.name);
                            if (c.payload_type) |pt| self.allocator.free(pt);
                        }
                    }

                    while (self.current_token.type != .rbrace) {
                        try self.ensureValidToken();
                        if (self.current_token.type == .eof) return error.UnexpectedEOF;
                        const cname_tok = try self.expectToken(.identifier);
                        var payload: ?[]const u8 = null;
                        errdefer if (payload) |p| self.allocator.free(p);
                        if (self.current_token.type == .lparen) {
                            self.advance();
                            payload = try self.parseTypeString();
                            try self.expect(.rparen);
                        }
                        if (self.current_token.type == .comma or self.current_token.type == .semicolon) {
                            self.advance();
                        } else if (self.current_token.type != .rbrace) {
                            return error.UnexpectedToken;
                        }
                        const cname_dup = try self.allocator.dupe(u8, cname_tok.lexeme);
                        errdefer self.allocator.free(cname_dup);
                        try cases.append(self.allocator, .{
                            .name = cname_dup,
                            .payload_type = payload,
                        });
                        payload = null;
                    }
                    try self.expect(.rbrace);

                    const vname_dup = try self.allocator.dupe(u8, vname_tok.lexeme);
                    errdefer self.allocator.free(vname_dup);
                    const owned_cases = try cases.toOwnedSlice(self.allocator);
                    errdefer {
                        for (owned_cases) |c| {
                            self.allocator.free(c.name);
                            if (c.payload_type) |pt| self.allocator.free(pt);
                        }
                        self.allocator.free(owned_cases);
                    }
                    try iface.variants.append(self.allocator, .{
                        .name = vname_dup,
                        .cases = owned_cases,
                    });
                },
                .identifier => {
                    const func_name = self.current_token.lexeme;
                    self.advance();
                    try self.expect(.colon);
                    var is_async = false;
                    if (self.current_token.type == .kw_async) {
                        is_async = true;
                        self.advance();
                    }
                    try self.expect(.kw_func);

                    var params = std.ArrayList(WitField).empty;
                    defer params.deinit(self.allocator);
                    errdefer {
                        for (params.items) |p| {
                            self.allocator.free(p.name);
                            if (p.type_name.len > 0) self.allocator.free(p.type_name);
                        }
                    }

                    try self.expect(.lparen);
                    while (self.current_token.type != .rparen) {
                        try self.ensureValidToken();
                        if (self.current_token.type == .eof) return error.UnexpectedEOF;
                        const pname_tok = try self.expectToken(.identifier);
                        try self.expect(.colon);
                        const ptype = try self.parseTypeString();
                        var param_transferred = false;
                        errdefer if (!param_transferred) self.allocator.free(ptype);
                        const pname_dup = try self.allocator.dupe(u8, pname_tok.lexeme);
                        errdefer if (!param_transferred) self.allocator.free(pname_dup);
                        try params.append(self.allocator, .{
                            .name = pname_dup,
                            .type_kind = WitPrimitiveType.parse(ptype),
                            .type_name = ptype,
                        });
                        param_transferred = true;
                        if (self.current_token.type == .comma) {
                            self.advance();
                        } else if (self.current_token.type != .rparen) {
                            return error.UnexpectedToken;
                        }
                    }
                    try self.expect(.rparen);

                    var results = std.ArrayList(WitPrimitiveType).empty;
                    defer results.deinit(self.allocator);
                    var result_names = std.ArrayList([]const u8).empty;
                    defer result_names.deinit(self.allocator);
                    errdefer {
                        for (result_names.items) |rn| {
                            if (rn.len > 0) self.allocator.free(rn);
                        }
                    }

                    if (self.current_token.type == .arrow) {
                        self.advance();
                        const rtype = try self.parseTypeString();
                        errdefer self.allocator.free(rtype);
                        try results.append(self.allocator, WitPrimitiveType.parse(rtype));
                        try result_names.append(self.allocator, rtype);
                    }

                    if (self.current_token.type == .semicolon) {
                        self.advance();
                    }

                    const fname_dup = try self.allocator.dupe(u8, func_name);
                    errdefer self.allocator.free(fname_dup);
                    const owned_params = try params.toOwnedSlice(self.allocator);
                    errdefer {
                        for (owned_params) |p| {
                            self.allocator.free(p.name);
                            if (p.type_name.len > 0) self.allocator.free(p.type_name);
                        }
                        self.allocator.free(owned_params);
                    }
                    const owned_results = try results.toOwnedSlice(self.allocator);
                    errdefer self.allocator.free(owned_results);
                    const owned_result_names = try result_names.toOwnedSlice(self.allocator);
                    errdefer {
                        for (owned_result_names) |rn| {
                            if (rn.len > 0) self.allocator.free(rn);
                        }
                        self.allocator.free(owned_result_names);
                    }

                    try iface.functions.append(self.allocator, .{
                        .name = fname_dup,
                        .params = owned_params,
                        .results = owned_results,
                        .result_names = owned_result_names,
                        .is_async = is_async,
                    });
                },
                else => return error.UnexpectedToken,
            }
        }

        if (has_interface_block) {
            try self.expect(.rbrace);
        }
        try self.ensureValidToken();
        if (self.current_token.type != .eof) {
            return error.UnexpectedToken;
        }

        return iface;
    }

    fn parseTypeString(self: *WitParser) ![]const u8 {
        try self.ensureValidToken();
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(self.allocator);

        var angle_depth: usize = 0;
        var paren_depth: usize = 0;

        while (self.current_token.type != .eof) {
            try self.ensureValidToken();
            const tok = self.current_token;
            switch (tok.type) {
                .langle => {
                    angle_depth += 1;
                    try buf.append(self.allocator, '<');
                    self.advance();
                },
                .lparen => {
                    paren_depth += 1;
                    try buf.append(self.allocator, '(');
                    self.advance();
                },
                .rangle => {
                    if (angle_depth == 0) return error.UnexpectedToken;
                    angle_depth -= 1;
                    try buf.append(self.allocator, '>');
                    self.advance();
                    if (angle_depth == 0 and paren_depth == 0) break;
                },
                .rparen => {
                    if (paren_depth == 0) {
                        if (angle_depth > 0) return error.UnclosedGenericType;
                        break;
                    }
                    paren_depth -= 1;
                    try buf.append(self.allocator, ')');
                    self.advance();
                    if (angle_depth == 0 and paren_depth == 0) break;
                },
                .comma => {
                    if (angle_depth == 0 and paren_depth == 0) break;
                    try buf.appendSlice(self.allocator, ", ");
                    self.advance();
                },
                .semicolon, .rbrace => {
                    if (angle_depth > 0 or paren_depth > 0) return error.UnclosedGenericType;
                    break;
                },
                .identifier, .kw_list, .kw_option, .kw_result, .kw_async => {
                    try buf.appendSlice(self.allocator, tok.lexeme);
                    self.advance();
                    if (angle_depth == 0 and paren_depth == 0) {
                        if (self.current_token.type != .langle and self.current_token.type != .lparen) {
                            break;
                        }
                    }
                },
                else => return error.UnexpectedToken,
            }
        }

        if (angle_depth != 0 or paren_depth != 0) return error.UnclosedGenericType;
        if (buf.items.len == 0) return error.ExpectedType;
        return buf.toOwnedSlice(self.allocator);
    }
};

pub fn parseWitFile(allocator: std.mem.Allocator, content: []const u8) !WitInterface {
    var parser = WitParser.init(allocator);
    return parser.parseInterface(content);
}

test "WitParser: rejects unclosed generics, invalid tokens, and excludes comments from iface_name" {
    const allocator = std.testing.allocator;

    const comment_iface =
        \\ interface foo:bar/baz // trailing comment
        \\ {
        \\     ping: func(x: u32) -> result<u32, string>;
        \\ }
    ;
    var parsed = try parseWitFile(allocator, comment_iface);
    defer parsed.deinit();
    try std.testing.expectEqualStrings("foo:bar/baz", parsed.name);
    try std.testing.expectEqual(@as(usize, 1), parsed.functions.items.len);
    try std.testing.expectEqualStrings("result<u32, string>", parsed.functions.items[0].result_names[0]);

    const unclosed_generic = "interface bad { f: func() -> list<u32; }";
    try std.testing.expectError(error.UnclosedGenericType, parseWitFile(allocator, unclosed_generic));

    const bad_token = "interface bad { f: func() -> $; }";
    try std.testing.expectError(error.InvalidToken, parseWitFile(allocator, bad_token));

    const unterminated_str = "interface bad { \"unterminated }";
    try std.testing.expectError(error.InvalidToken, parseWitFile(allocator, unterminated_str));
}
