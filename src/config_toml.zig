// Layer: deterministic_core
//
// Deterministic in-tree TOML subset parser for zentinel.toml.
// Supports exactly: `[section]` tables (each at most once, alone on its line),
// bare keys, double-quoted strings (with the TOML basic escapes
// `\\ \" \n \t \r`; any other escape is a parse error, as is a raw control
// byte other than tab), `true`/`false` booleans, base-10 integers without
// leading zeros, arrays of strings (single- or multi-line), and `#` comments.
// Anything outside this subset is a parse error. As in TOML, the file is UTF-8
// (an invalid byte sequence anywhere is a parse error), a comment holds no
// control character other than tab, and a carriage return appears only as
// part of a CRLF line ending.
// No external TOML dependency (docs/DEPENDENCY_POLICY.md).
const std = @import("std");

pub const Value = union(enum) {
    string: []const u8,
    boolean: bool,
    integer: i64,
    string_array: []const []const u8,
};

pub const Entry = struct {
    section: []const u8,
    key: []const u8,
    value: Value,
    line: usize,
};

/// A `[section]` header as written, including one that holds no keys.
pub const Section = struct {
    name: []const u8,
    line: usize,
};

pub const Document = struct {
    entries: []const Entry,
    /// Every table header in file order, so a consumer can reject an unknown
    /// table even when it is empty.
    sections: []const Section = &.{},
};

pub const Diagnostic = struct {
    line: usize = 0,
    message: []const u8 = "",
};

pub const ParseError = error{ParseError} || std.mem.Allocator.Error;

const Parser = struct {
    src: []const u8,
    i: usize = 0,
    line: usize = 1,
    arena: std.mem.Allocator,
    diag: *Diagnostic,

    fn fail(self: *Parser, message: []const u8) ParseError {
        self.diag.* = .{ .line = self.line, .message = message };
        return error.ParseError;
    }

    fn atEnd(self: *Parser) bool {
        return self.i >= self.src.len;
    }

    fn peek(self: *Parser) u8 {
        return self.src[self.i];
    }

    fn advance(self: *Parser) void {
        if (self.src[self.i] == '\n') self.line += 1;
        self.i += 1;
    }

    fn isBareChar(c: u8) bool {
        return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or
            (c >= '0' and c <= '9') or c == '_' or c == '-';
    }

    // Skip spaces, tabs, newlines, and comments.
    fn skipTrivia(self: *Parser) ParseError!void {
        while (!self.atEnd()) {
            const c = self.peek();
            if (c == ' ' or c == '\t' or c == '\n') {
                self.advance();
            } else if (c == '\r') {
                try self.skipCarriageReturn();
            } else if (c == '#') {
                try self.skipComment();
            } else break;
        }
    }

    // Skip only inline spaces and tabs (not newlines). The CR of a CRLF is
    // skipped too, leaving the LF for the caller.
    fn skipInline(self: *Parser) ParseError!void {
        while (!self.atEnd()) {
            const c = self.peek();
            if (c == ' ' or c == '\t') {
                self.advance();
            } else if (c == '\r') {
                try self.skipCarriageReturn();
            } else break;
        }
    }

    const stray_carriage_return = "carriage return not followed by a newline; use LF or CRLF line endings";

    /// TOML allows a CR only as the first half of a CRLF line ending. A lone
    /// CR (classic Mac line ending) is invisible in most editors yet ends the
    /// line for some readers, so `# note\r[project]` would hide a table from
    /// zentinel and show it to them.
    fn skipCarriageReturn(self: *Parser) ParseError!void {
        if (self.i + 1 >= self.src.len or self.src[self.i + 1] != '\n') return self.fail(stray_carriage_return);
        self.advance();
    }

    /// Skip a `#` comment up to (not including) its LF. TOML forbids control
    /// characters other than tab in a comment; an ESC sequence there would
    /// repaint the terminal of anyone who prints the file.
    fn skipComment(self: *Parser) ParseError!void {
        while (!self.atEnd() and self.peek() != '\n') {
            const c = self.peek();
            if (c == '\r') {
                try self.skipCarriageReturn();
            } else if (isRawControl(c)) {
                return self.fail("control character in comment; a comment may hold tab but no other control character");
            } else self.advance();
        }
    }

    fn readBare(self: *Parser) []const u8 {
        const start = self.i;
        while (!self.atEnd() and isBareChar(self.peek())) self.advance();
        return self.src[start..self.i];
    }

    fn readString(self: *Parser) ParseError![]const u8 {
        // Assumes current char is the opening quote.
        self.advance();
        const start = self.i;
        // Fast path: a basic string with no escape sequences is returned as a
        // zero-copy slice of the source. As soon as a backslash appears, switch to a
        // decoded arena copy so the TOML basic escapes (\\ \" \n \t \r) are honored
        // rather than passed through verbatim -- the prior loop kept "a\\b" as two
        // backslashes and terminated early on \".
        while (!self.atEnd()) {
            const c = self.peek();
            if (c == '"') {
                const text = self.src[start..self.i];
                self.advance();
                return text;
            }
            if (c == '\\') return try self.readStringEscaped(start);
            if (self.atLineEnd()) return self.fail("unterminated string");
            if (isRawControl(c)) return self.fail(control_in_string);
            self.advance();
        }
        return self.fail("unterminated string");
    }

    const control_in_string = "control character in string; write it as an escape (\\n, \\t, \\r)";

    /// TOML forbids raw control bytes other than tab inside a basic string. A
    /// stray NUL would otherwise survive into a command argv, which the OS
    /// truncates at the NUL.
    fn isRawControl(c: u8) bool {
        return (c < 0x20 and c != '\t') or c == 0x7f;
    }

    /// Whether the string being read runs into the end of its line (LF or CRLF).
    fn atLineEnd(self: *Parser) bool {
        const c = self.peek();
        if (c == '\n') return true;
        return c == '\r' and self.i + 1 < self.src.len and self.src[self.i + 1] == '\n';
    }

    /// Decode a basic string containing at least one escape. `start` is the first
    /// content byte; `self.i` points at the first backslash. Only the TOML 1.0 basic
    /// escapes are recognized; an unknown escape is a parse error, never silently
    /// kept.
    fn readStringEscaped(self: *Parser, start: usize) ParseError![]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        try buf.appendSlice(self.arena, self.src[start..self.i]); // bytes before the first escape
        while (!self.atEnd()) {
            const c = self.peek();
            if (c == '"') {
                self.advance();
                return try buf.toOwnedSlice(self.arena);
            }
            if (self.atLineEnd()) return self.fail("unterminated string");
            if (isRawControl(c)) return self.fail(control_in_string);
            if (c == '\\') {
                self.advance();
                if (self.atEnd()) return self.fail("unterminated string");
                const decoded: u8 = switch (self.peek()) {
                    '\\' => '\\',
                    '"' => '"',
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    else => return self.fail("invalid escape sequence in string"),
                };
                try buf.append(self.arena, decoded);
                self.advance();
                continue;
            }
            try buf.append(self.arena, c);
            self.advance();
        }
        return self.fail("unterminated string");
    }

    fn readValue(self: *Parser) ParseError!Value {
        const c = self.peek();
        if (c == '"') {
            return .{ .string = try self.readString() };
        }
        if (c == '[') {
            return try self.readArray();
        }
        if (c == 't' or c == 'f') {
            const word = self.readBare();
            if (std.mem.eql(u8, word, "true")) return .{ .boolean = true };
            if (std.mem.eql(u8, word, "false")) return .{ .boolean = false };
            return self.fail("invalid value");
        }
        if (c == '-' or (c >= '0' and c <= '9')) {
            const start = self.i;
            if (c == '-') self.advance();
            while (!self.atEnd() and self.peek() >= '0' and self.peek() <= '9') self.advance();
            const text = self.src[start..self.i];
            // TOML forbids leading zeros (`007`): they read as octal to some
            // tools and as decimal to others, so the value is ambiguous.
            const digits = if (c == '-') text[1..] else text;
            if (digits.len > 1 and digits[0] == '0') return self.fail("invalid integer: leading zeros are not allowed");
            const n = std.fmt.parseInt(i64, text, 10) catch return self.fail("invalid integer");
            return .{ .integer = n };
        }
        return self.fail("unsupported value syntax");
    }

    fn readArray(self: *Parser) ParseError!Value {
        self.advance(); // consume '['
        var items: std.ArrayList([]const u8) = .empty;
        while (true) {
            try self.skipTrivia();
            if (self.atEnd()) return self.fail("unterminated array");
            if (self.peek() == ']') {
                self.advance();
                break;
            }
            if (self.peek() != '"') return self.fail("array elements must be strings");
            const s = try self.readString();
            try items.append(self.arena, s);
            try self.skipTrivia();
            if (self.atEnd()) return self.fail("unterminated array");
            const c = self.peek();
            if (c == ',') {
                self.advance();
            } else if (c == ']') {
                self.advance();
                break;
            } else {
                return self.fail("expected ',' or ']' in array");
            }
        }
        return .{ .string_array = try items.toOwnedSlice(self.arena) };
    }
};

pub fn parse(arena: std.mem.Allocator, source: []const u8, diag: *Diagnostic) ParseError!Document {
    // TOML 1.0 permits a single leading U+FEFF BOM (UTF-8 bytes EF BB BF). Strip
    // it before parsing; otherwise the first `skipTrivia` byte 0xEF fails
    // isBareChar and the whole file reports "expected section header or key" at
    // line 1 with no hint about the BOM -- a confusing failure for a
    // Windows-edited config saved with a BOM.
    const src = if (source.len >= 3 and
        source[0] == 0xEF and source[1] == 0xBB and source[2] == 0xBF)
        source[3..]
    else
        source;
    // TOML is UTF-8. Check the whole file up front so a stray Latin-1 byte is
    // reported at its own line, wherever it is, instead of being copied into
    // a string or skipped inside a comment.
    if (firstInvalidUtf8(src)) |at| {
        diag.* = .{
            .line = 1 + std.mem.count(u8, src[0..at], "\n"),
            .message = try std.fmt.allocPrint(arena, "invalid UTF-8 byte 0x{X:0>2}; the config file must be UTF-8 encoded", .{src[at]}),
        };
        return error.ParseError;
    }
    var p = Parser{ .src = src, .arena = arena, .diag = diag };
    var entries: std.ArrayList(Entry) = .empty;
    var sections: std.ArrayList(Section) = .empty;
    var section: []const u8 = "";
    // Duplicate checks are hash lookups: a pairwise scan made a 30,000-key
    // file take over half a minute. A table is defined once, so its keys are
    // contiguous and `keys` only has to hold the current table's.
    var section_names: std.StringHashMapUnmanaged(void) = .empty;
    var keys: std.StringHashMapUnmanaged(void) = .empty;

    while (true) {
        try p.skipTrivia();
        if (p.atEnd()) break;

        const c = p.peek();
        if (c == '[') {
            const header_line = p.line;
            p.advance();
            // TOML allows whitespace around the table name (`[ project ]`).
            try p.skipInline();
            const name = p.readBare();
            if (name.len == 0) return p.fail("empty section name");
            try p.skipInline();
            if (p.atEnd() or p.peek() != ']') return p.fail("unterminated section header");
            p.advance();
            // A table header stands alone on its line: `[project] name = "x"` is
            // not TOML, and accepting it hides a missing newline.
            try p.skipInline();
            if (!p.atEnd() and p.peek() != '\n' and p.peek() != '#') {
                return p.fail("unexpected token after section header");
            }
            // TOML forbids defining a table twice; a second `[project]` far from
            // the first would silently merge two blocks the author thought were
            // separate.
            if ((try section_names.getOrPut(arena, name)).found_existing) return p.fail("duplicate section");
            try sections.append(arena, .{ .name = name, .line = header_line });
            section = name;
            keys.clearRetainingCapacity();
            continue;
        }

        if (!Parser.isBareChar(c)) return p.fail("expected section header or key");
        const key_line = p.line;
        const key = p.readBare();
        try p.skipInline();
        if (p.atEnd() or p.peek() != '=') return p.fail("expected '=' after key");
        // TOML forbids defining a key twice in the same table, and resolution is
        // first-wins, so a duplicate would silently drop the later value the author
        // wrote. Reject it with a parse error at the redefinition line.
        if ((try keys.getOrPut(arena, key)).found_existing) return p.fail("duplicate key");
        p.advance();
        try p.skipInline();
        if (p.atEnd()) return p.fail("missing value");
        const value = try p.readValue();
        // Nothing but trailing inline whitespace, a comment, a newline, or EOF may
        // follow a value. A second token on the line (e.g. `timeout_ms = 30 000`)
        // is a malformed value, reported as such here rather than surfacing later
        // as a confusing "expected '=' after key" when the next bare run is read.
        try p.skipInline();
        if (!p.atEnd() and p.peek() != '\n' and p.peek() != '#') {
            return p.fail("unexpected token after value");
        }
        try entries.append(arena, .{ .section = section, .key = key, .value = value, .line = key_line });
    }

    return .{ .entries = try entries.toOwnedSlice(arena), .sections = try sections.toOwnedSlice(arena) };
}

/// Offset of the first byte that does not start a well-formed UTF-8 sequence
/// (overlong forms and UTF-16 surrogates included), or null when `src` is
/// valid UTF-8.
fn firstInvalidUtf8(src: []const u8) ?usize {
    if (std.unicode.utf8ValidateSlice(src)) return null;
    var i: usize = 0;
    while (i < src.len) {
        if (src[i] < 0x80) {
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(src[i]) catch return i;
        if (i + n > src.len) return i;
        const ok = switch (n) {
            2 => if (std.unicode.utf8Decode2(src[i..][0..2].*)) |_| true else |_| false,
            3 => if (std.unicode.utf8Decode3(src[i..][0..3].*)) |_| true else |_| false,
            4 => if (std.unicode.utf8Decode4(src[i..][0..4].*)) |_| true else |_| false,
            else => false,
        };
        if (!ok) return i;
        i += n;
    }
    return null;
}
