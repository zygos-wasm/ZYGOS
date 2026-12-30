const std = @import("std");

/// Writes `raw` inside a C block comment (`/* ... */`), neutralizing `*/` and
/// `/*`, line breaks, control bytes, and non-ASCII bytes (including Unicode
/// line separators and bidirectional override characters).
pub fn writeCBlockComment(w: *std.Io.Writer, raw: []const u8) !void {
    var prev: u8 = 0;
    for (raw) |b| {
        if (b == '/' and prev == '*') {
            try w.writeAll("\\/");
            prev = '/';
        } else if (b == '*' and prev == '/') {
            try w.writeAll("\\*");
            prev = '*';
        } else if (b == '\n') {
            try w.writeAll("\\n");
            prev = 'n';
        } else if (b == '\r') {
            try w.writeAll("\\r");
            prev = 'r';
        } else if (b == '\t') {
            try w.writeAll("\\t");
            prev = 't';
        } else if (b < 0x20 or b >= 0x7F) {
            try w.print("\\x{x:0>2}", .{b});
            prev = '0';
        } else {
            try w.writeByte(b);
            prev = b;
        }
    }
}

/// Writes `raw` inside a single-line comment (`# ...` or `// ...`), escaping
/// newlines, control bytes, and non-ASCII bytes so the comment cannot break
/// onto a new source line or introduce bidirectional control sequences.
pub fn writeLineComment(w: *std.Io.Writer, raw: []const u8) !void {
    for (raw) |b| {
        switch (b) {
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => {
                if (b < 0x20 or b >= 0x7F) {
                    try w.print("\\x{x:0>2}", .{b});
                } else {
                    try w.writeByte(b);
                }
            },
        }
    }
}

/// Writes `raw` inside a C double-quoted string literal (`"..."`).
/// Uses fixed 3-digit octal escapes for control/non-ASCII bytes so escapes are
/// never greedy when followed by hex digits, and breaks `??` trigraph prefixes.
pub fn writeCString(w: *std.Io.Writer, raw: []const u8) !void {
    var prev: u8 = 0;
    for (raw) |b| {
        switch (b) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            '?' => {
                if (prev == '?') {
                    try w.writeAll("\\?");
                } else {
                    try w.writeByte('?');
                }
            },
            else => {
                if (b < 0x20 or b >= 0x7F) {
                    try w.print("\\{o:0>3}", .{b});
                } else {
                    try w.writeByte(b);
                }
            },
        }
        prev = b;
    }
}

/// Writes `raw` inside a Python bytes literal (`b"..."`), keeping the literal
/// strictly printable ASCII while preserving the exact runtime byte sequence.
pub fn writePythonBytes(w: *std.Io.Writer, raw: []const u8) !void {
    for (raw) |b| {
        switch (b) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => {
                if (b < 0x20 or b >= 0x7F) {
                    try w.print("\\x{x:0>2}", .{b});
                } else {
                    try w.writeByte(b);
                }
            },
        }
    }
}

/// Writes `raw` inside a Rust string literal (`"..."`).
/// Uses 7-bit `\xHH` for ASCII controls and `\u{...}` for non-ASCII Unicode
/// scalar values so UTF-8 content is preserved without raw BiDi or line-break
/// code points. Invalid UTF-8 bytes fall back to `\u{fffd}`.
pub fn writeRustString(w: *std.Io.Writer, raw: []const u8) !void {
    var i: usize = 0;
    while (i < raw.len) {
        const b = raw[i];
        if (b < 0x80) {
            switch (b) {
                '"' => try w.writeAll("\\\""),
                '\\' => try w.writeAll("\\\\"),
                '\n' => try w.writeAll("\\n"),
                '\r' => try w.writeAll("\\r"),
                '\t' => try w.writeAll("\\t"),
                0 => try w.writeAll("\\0"),
                else => {
                    if (b < 0x20 or b == 0x7F) {
                        try w.print("\\x{x:0>2}", .{b});
                    } else {
                        try w.writeByte(b);
                    }
                },
            }
            i += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
            try w.writeAll("\\u{fffd}");
            i += 1;
            continue;
        };
        if (i + seq_len > raw.len) {
            try w.writeAll("\\u{fffd}");
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(raw[i .. i + seq_len]) catch {
            try w.writeAll("\\u{fffd}");
            i += 1;
            continue;
        };
        try w.print("\\u{{{x}}}", .{cp});
        i += seq_len;
    }
}

/// Writes `raw` inside a Go interpreted string literal (`"..."`).
/// `\xHH` always consumes exactly two hex digits in Go and accepts `0x00..0xFF`,
/// preserving exact runtime UTF-8 bytes.
pub fn writeGoString(w: *std.Io.Writer, raw: []const u8) !void {
    for (raw) |b| {
        switch (b) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            else => {
                if (b < 0x20 or b >= 0x7F) {
                    try w.print("\\x{x:0>2}", .{b});
                } else {
                    try w.writeByte(b);
                }
            },
        }
    }
}

const python_keywords = [_][]const u8{
    "False",  "None",   "True",    "and",      "as",       "assert", "async",
    "await",  "break",  "class",   "continue", "def",      "del",    "elif",
    "else",   "except", "finally", "for",      "from",     "global", "if",
    "import", "in",     "is",      "lambda",   "nonlocal", "not",    "or",
    "pass",   "raise",  "return",  "try",      "while",    "with",   "yield",
};

const rust_keywords = [_][]const u8{
    "_",      "as",      "async",   "await", "break",    "const",  "continue",
    "crate",  "dyn",     "else",    "enum",  "extern",   "false",  "fn",
    "for",    "if",      "impl",    "in",    "let",      "loop",   "match",
    "mod",    "move",    "mut",     "pub",   "ref",      "return", "self",
    "Self",   "static",  "struct",  "super", "trait",    "true",   "type",
    "unsafe", "use",     "where",   "while", "abstract", "become", "box",
    "do",     "final",   "gen",     "macro", "override", "priv",   "try",
    "typeof", "unsized", "virtual", "yield",
};

const go_keywords = [_][]const u8{
    "_",       "break", "case",   "chan",        "const",     "continue",
    "default", "defer", "else",   "fallthrough", "for",       "func",
    "go",      "goto",  "if",     "import",      "interface", "map",
    "package", "range", "return", "select",      "struct",    "switch",
    "type",    "var",
};

fn isKeyword(list: []const []const u8, ident: []const u8) bool {
    for (list) |kw| {
        if (std.mem.eql(u8, kw, ident)) return true;
    }
    return false;
}

pub fn writePythonIdent(w: *std.Io.Writer, ident: []const u8) !void {
    try w.writeAll(ident);
    if (isKeyword(&python_keywords, ident)) try w.writeByte('_');
}

pub fn writeRustIdent(w: *std.Io.Writer, ident: []const u8) !void {
    try w.writeAll(ident);
    if (isKeyword(&rust_keywords, ident)) try w.writeByte('_');
}

pub fn writeGoIdent(w: *std.Io.Writer, ident: []const u8) !void {
    try w.writeAll(ident);
    if (isKeyword(&go_keywords, ident)) try w.writeByte('_');
}
