// Layer: deterministic_core
//
// Markdown fenced-block parser for doctests (docs/DOCTEST_BLOCK_FORMATS.md).
// Line-oriented and deterministic: it scans fenced code blocks (3+ backticks,
// CommonMark-style nesting where a fence closes only on >= its own length),
// preserves file/line/raw-info/content, classifies supported doctest blocks
// into typed metadata, and marks every malformed doctest fence as an invalid
// block with a stable ZNTL_DOCTEST_* diagnostic. It does NOT group blocks into
// cases or execute anything.
//
// Fence rules (docs/DOCTEST_BLOCK_FORMATS.md "Common Extraction Rules"):
// - indentation before a fence is ignored, and that indentation is removed from
//   every content line of the block
// - an opening fence may follow list-item markers (`- `, `* `, `+ `, `1. `,
//   `1) `); the markers count as indentation (CommonMark's content
//   indentation). A closing fence is never on a list-item line.
// - an info-less backtick fence whose content holds a doctest fence at least
//   as long is a stray closer: it is reported invalid and scanning resumes on
//   the next line, so it cannot silently swallow the doctests below it
// - an opening backtick fence whose info string contains a backtick is an
//   inline code span, not a fence
// - `~~~` fences are real fences (their content is never scanned for nested
//   fences) but are documentation-only; an executable-looking one is invalid
// - a doctest fence quoted with `>` is invalid rather than silently skipped
// - blocks inside an HTML comment (`<!-- ... -->`) are not part of the document
const std = @import("std");
const block = @import("block.zig");
const error_codes = @import("../error_codes.zig");

pub const Diagnostic = struct {
    code: []const u8,
    message: []const u8,
    line: u32,
};

pub const Parsed = struct {
    blocks: []const block.Block,
    diagnostics: []const Diagnostic,
};

const Fence = struct {
    /// Fence character: '`' or '~'; 0 when the line is not a fence.
    char: u8 = 0,
    /// Number of fence characters.
    len: u8 = 0,
    /// Bytes of leading indentation (spaces/tabs) before the fence characters.
    indent: usize = 0,
    /// Trimmed text after the fence characters.
    info: []const u8 = "",

    fn isFence(self: Fence) bool {
        return self.len >= 3;
    }

    /// A closing fence carries no info string.
    fn closes(self: Fence, open: Fence) bool {
        return self.char == open.char and self.len >= open.len and self.info.len == 0;
    }

    /// An opening backtick fence may not contain a backtick in its info string
    /// (CommonMark): such a line is an inline code span.
    fn opens(self: Fence) bool {
        if (!self.isFence()) return false;
        if (self.char == '`' and std.mem.findScalar(u8, self.info, '`') != null) return false;
        return true;
    }
};

/// Classify a line as a fence: leading indentation, the fence character run,
/// and the trimmed info string.
fn fenceOf(line: []const u8) Fence {
    return fenceAt(line, skipIndent(line, 0));
}

/// Classify a line as a fence that may also start a list item: the list
/// markers before the fence (`- `, `* `, `+ `, `1. `, `1) `, nested ones too)
/// count as indentation, so the fence's `indent` is the item's content column
/// and that much leading whitespace is removed from each content line, the
/// CommonMark content-indentation rule. Only an opening fence is read this way:
/// a line that starts a list item never closes a fence.
fn openingFenceOf(line: []const u8) Fence {
    var at = skipIndent(line, 0);
    while (listMarkerEnd(line, at)) |end| at = skipIndent(line, end);
    return fenceAt(line, at);
}

fn skipIndent(line: []const u8, from: usize) usize {
    var i = from;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    return i;
}

/// The index just past a list marker at `line[at..]` (`-`, `*`, `+`, or one to
/// nine digits followed by `.` or `)`), or null when there is none. A marker
/// must be followed by a space or a tab.
fn listMarkerEnd(line: []const u8, at: usize) ?usize {
    if (at >= line.len) return null;
    var end = at;
    switch (line[at]) {
        '-', '*', '+' => end = at + 1,
        '0'...'9' => {
            while (end < line.len and end - at < 9 and line[end] >= '0' and line[end] <= '9') end += 1;
            if (end >= line.len or (line[end] != '.' and line[end] != ')')) return null;
            end += 1;
        },
        else => return null,
    }
    if (end >= line.len or (line[end] != ' ' and line[end] != '\t')) return null;
    return end;
}

fn fenceAt(line: []const u8, indent: usize) Fence {
    const s = line[indent..];
    if (s.len == 0 or (s[0] != '`' and s[0] != '~')) return .{};
    var n: usize = 0;
    while (n < s.len and s[n] == s[0]) n += 1;
    return .{
        .char = s[0],
        .len = @intCast(@min(n, 255)),
        .indent = indent,
        .info = std.mem.trim(u8, s[n..], " \t\r"),
    };
}

fn trimLine(line: []const u8) []const u8 {
    return std.mem.trim(u8, line, " \t\r");
}

/// ATX heading: 1-6 `#` followed by whitespace or end of line.
fn isAtxHeading(trimmed: []const u8) bool {
    var n: usize = 0;
    while (n < trimmed.len and trimmed[n] == '#') n += 1;
    if (n == 0 or n > 6) return false;
    return n == trimmed.len or trimmed[n] == ' ' or trimmed[n] == '\t';
}

/// Setext underline: a run of only `=` or only `-` (at least two `-`, so a
/// single list dash is not a heading). Only a heading when it follows a
/// non-blank text line; the caller tracks that.
fn isSetextUnderline(trimmed: []const u8) bool {
    if (trimmed.len == 0) return false;
    const c = trimmed[0];
    if (c != '=' and c != '-') return false;
    for (trimmed) |ch| if (ch != c) return false;
    return c == '=' or trimmed.len >= 2;
}

/// The text of a `>`-quoted line with its blockquote markers removed, or null
/// when the line is not a blockquote line.
fn blockquoteBody(line: []const u8) ?[]const u8 {
    var s = std.mem.trimStart(u8, line, " \t");
    if (s.len == 0 or s[0] != '>') return null;
    while (s.len > 0 and s[0] == '>') s = std.mem.trimStart(u8, s[1..], " \t");
    return s;
}

pub fn parse(arena: std.mem.Allocator, file: []const u8, source: []const u8) std.mem.Allocator.Error!Parsed {
    var blocks: std.ArrayList(block.Block) = .empty;
    var diags: std.ArrayList(Diagnostic) = .empty;

    var i: usize = 0;
    var line_no: u32 = 0;
    var in_comment = false;
    // A section heading seen since the previous fenced block: it ends implicit
    // expectation grouping (docs/DOCTEST_ARCHITECTURE.md "Grouping rules").
    var heading_pending = false;
    var prev_text_line = false;

    while (i < source.len) {
        const nl = std.mem.findScalarPos(u8, source, i, '\n');
        const line = source[i..(nl orelse source.len)];
        const next = if (nl) |n| n + 1 else source.len;
        line_no += 1;
        const trimmed = trimLine(line);

        if (in_comment) {
            if (std.mem.find(u8, line, "-->") != null) in_comment = false;
            prev_text_line = false;
            i = next;
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "<!--")) {
            if (std.mem.find(u8, trimmed["<!--".len..], "-->") == null) in_comment = true;
            prev_text_line = false;
            i = next;
            continue;
        }

        const open = openingFenceOf(line);
        if (!open.opens()) {
            if (isAtxHeading(trimmed) or (prev_text_line and isSetextUnderline(trimmed))) {
                heading_pending = true;
            }
            if (blockquoteBody(line)) |body| {
                const quoted = openingFenceOf(body);
                if (quoted.char == '`' and quoted.opens() and quoted.len <= 4 and looksExecutable(quoted.info)) {
                    try appendInvalid(arena, &blocks, &diags, .{
                        .file = file,
                        .line_start = line_no,
                        .line_end = line_no,
                        .fence_len = quoted.len,
                        .info = quoted.info,
                        .content = "",
                        .language = .other,
                        .kind = .none,
                        .match_mode = .none,
                        .case_label = null,
                        .is_doctest = false,
                        .heading_before = heading_pending,
                    }, error_codes.doctest_invalid_block, "doctest fences inside blockquotes are not supported");
                    heading_pending = false;
                }
            }
            prev_text_line = trimmed.len > 0;
            i = next;
            continue;
        }

        // Opening fence. Scan for the matching close (same character, >= open
        // length, no info).
        const open_line = line_no;
        const content_start = next;
        var j = next;
        var jline = line_no;
        var content_end: usize = source.len;
        var after_close: usize = source.len;
        var close_line: u32 = 0;
        var close_len: u8 = 0;
        while (j < source.len) {
            const cnl = std.mem.findScalarPos(u8, source, j, '\n');
            const cline = source[j..(cnl orelse source.len)];
            const cnext = if (cnl) |n| n + 1 else source.len;
            jline += 1;
            const cf = fenceOf(cline);
            if (cf.closes(open)) {
                content_end = j;
                after_close = cnext;
                close_line = jline;
                close_len = cf.len;
                break;
            }
            j = cnext;
        }

        // A fence with no info string is either documentation or a stray
        // closing fence whose opener was not recognized. When it encloses a line
        // that opens a doctest fence at least as long as itself, it is the
        // latter: that doctest's own closer is what closes it (or nothing does),
        // so taking it as documentation would hide every doctest up to there.
        // Report the stray line and keep parsing right after it. A longer
        // info-less fence showing a shorter doctest example is documentation.
        if (open.char == '`' and open.info.len == 0 and hidesDoctestFence(source[content_start..content_end], open.len)) {
            try appendInvalid(arena, &blocks, &diags, .{
                .file = file,
                .line_start = open_line,
                .line_end = open_line,
                .fence_len = open.len,
                .info = "",
                .content = "",
                .language = .other,
                .kind = .none,
                .match_mode = .none,
                .case_label = null,
                .is_doctest = false,
                .heading_before = heading_pending,
            }, error_codes.doctest_invalid_block, stray_fence_message);
            heading_pending = false;
            prev_text_line = false;
            i = next;
            continue;
        }

        const content = try deindent(arena, source[content_start..content_end], open.indent);
        var b: block.Block = .{
            .file = file,
            .line_start = open_line,
            .line_end = if (close_line != 0) close_line else @max(jline, open_line),
            .fence_len = open.len,
            .info = open.info,
            .content = content,
            .language = .other,
            .kind = .none,
            .match_mode = .none,
            .case_label = null,
            .is_doctest = false,
            .heading_before = heading_pending,
        };
        heading_pending = false;
        prev_text_line = false;

        if (close_line == 0) {
            // Unterminated fence: the rest of the file is its content. Only a
            // fence in a doctest language is a reported error.
            if (open.char == '`' and open.len <= 4 and isDoctestLanguage(open.info)) {
                try appendInvalid(arena, &blocks, &diags, b, error_codes.doctest_invalid_block, "unterminated doctest fence");
            } else {
                try blocks.append(arena, b);
            }
            break;
        }

        if (open.char == '~') {
            // Tilde fences are documentation-only (doctest fences must use
            // backticks); an executable-looking one would otherwise be silently
            // skipped, so it is reported instead.
            if (open.len <= 4 and looksExecutable(open.info)) {
                try appendInvalid(arena, &blocks, &diags, b, error_codes.doctest_invalid_block, "doctest fences must use backticks");
            } else {
                try blocks.append(arena, b);
            }
        } else {
            const problem = classify(&b);
            if (problem) |p| {
                try appendInvalid(arena, &blocks, &diags, b, p.code, p.message);
            } else if (b.is_doctest and close_len != open.len) {
                try appendInvalid(arena, &blocks, &diags, b, error_codes.doctest_invalid_block, "opening and closing doctest fences must use the same length");
            } else {
                try blocks.append(arena, b);
            }
        }
        i = after_close;
        line_no = close_line;
    }

    return .{
        .blocks = try blocks.toOwnedSlice(arena),
        .diagnostics = try diags.toOwnedSlice(arena),
    };
}

/// Diagnostic for an info-less fence that would hide a doctest fence.
pub const stray_fence_message = "a fence with no info string here would hide the doctest fence after it (a stray closing fence?)";

/// True when `content` (the lines an info-less fence of `len` backticks would
/// enclose) holds a line that opens an executable doctest fence of at least
/// `len` backticks.
fn hidesDoctestFence(content: []const u8, len: u8) bool {
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw| {
        const f = openingFenceOf(std.mem.trimEnd(u8, raw, "\r"));
        if (f.char != '`' or !f.opens() or f.len < len or f.len > 4) continue;
        if (looksExecutable(f.info)) return true;
    }
    return false;
}

fn appendInvalid(
    arena: std.mem.Allocator,
    blocks: *std.ArrayList(block.Block),
    diags: *std.ArrayList(Diagnostic),
    b: block.Block,
    code: []const u8,
    message: []const u8,
) std.mem.Allocator.Error!void {
    var bad = b;
    // Classification metadata is kept for the invalid report entry, but an
    // invalid block is never an executable doctest.
    if (bad.language == .other) {
        var it = std.mem.tokenizeAny(u8, bad.info, " \t");
        if (it.next()) |lang| bad.language = block.languageFromToken(lang);
        while (it.next()) |tok| {
            if (block.kindFromToken(tok)) |k| {
                bad.kind = k;
                break;
            }
        }
    }
    bad.is_doctest = false;
    bad.invalid = .{ .code = code, .message = message };
    try blocks.append(arena, bad);
    try diags.append(arena, .{ .code = code, .message = message, .line = b.line_start });
}

/// Remove up to `indent` leading whitespace bytes from every content line (the
/// opening fence's indentation, as CommonMark does). Unindented fences return
/// the source slice unchanged.
fn deindent(arena: std.mem.Allocator, content: []const u8, indent: usize) std.mem.Allocator.Error![]const u8 {
    if (indent == 0 or content.len == 0) return content;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < content.len) {
        const nl = std.mem.findScalarPos(u8, content, i, '\n');
        const line = content[i..(nl orelse content.len)];
        var strip: usize = 0;
        while (strip < line.len and strip < indent and (line[strip] == ' ' or line[strip] == '\t')) strip += 1;
        try out.appendSlice(arena, line[strip..]);
        if (nl) |n| {
            try out.append(arena, '\n');
            i = n + 1;
        } else {
            i = content.len;
        }
    }
    return out.toOwnedSlice(arena);
}

/// True when the info string names a doctest language (zig, bash, json, text,
/// toml, diagnostic), tagged or not.
fn isDoctestLanguage(info: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, info, " \t");
    return block.languageFromToken(it.next() orelse return false) != .other;
}

/// True when an info string would make a backtick fence an executable doctest:
/// a doctest language carrying a doctest kind tag, or a `zig` block.
fn looksExecutable(info: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, info, " \t");
    const lang = block.languageFromToken(it.next() orelse return false);
    if (lang == .other) return false;
    if (lang == .zig) return true;
    while (it.next()) |tok| {
        if (block.kindFromToken(tok) != null) return true;
    }
    return false;
}

const Problem = struct { code: []const u8, message: []const u8 };

fn unsupported(message: []const u8) Problem {
    return .{ .code = error_codes.doctest_unsupported_tag, .message = message };
}

/// Case labels must match `^[a-z0-9][a-z0-9_-]*$` (docs/DOCTEST_SPEC.md).
pub fn isValidLabel(label: []const u8) bool {
    if (label.len == 0) return false;
    for (label, 0..) |c, idx| {
        const alnum = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9');
        if (alnum) continue;
        if (idx > 0 and (c == '_' or c == '-')) continue;
        return false;
    }
    return true;
}

/// Kinds each doctest language may carry (docs/DOCTEST_BLOCK_FORMATS.md).
fn kindAllowed(language: block.Language, kind: block.Kind) bool {
    return switch (language) {
        .zig => switch (kind) {
            .none, .unit_test, .compile_fail, .before, .after => true,
            else => false,
        },
        .bash => kind == .cli or kind == .none,
        .toml => kind == .config or kind == .config_fail or kind == .none,
        .json => kind == .expected or kind == .none,
        .text => kind == .output or kind == .none,
        .diagnostic => kind == .expected or kind == .none,
        .other => false,
    };
}

/// Match modes are meaningful only on expectation blocks: `text output` takes
/// `exact`, `contains`, or `regex`; `json expected` takes `exact`, `subset`, or
/// `unordered`; `diagnostic expected` has a single fixed mode.
fn matchModeAllowed(language: block.Language, kind: block.Kind, mode: block.MatchMode) bool {
    if (mode == .none) return true;
    if (language == .text and kind == .output) return mode == .exact or mode == .contains or mode == .regex;
    if (language == .json and kind == .expected) return mode == .exact or mode == .subset or mode == .unordered;
    return false;
}

/// Classify a closed backtick fence in place. Returns the problem that makes an
/// executable-looking doctest fence invalid, or null when the block is either a
/// valid doctest (`is_doctest` set) or documentation-only.
fn classify(b: *block.Block) ?Problem {
    // 5+ backtick fences are documentation-only until a future task extends the
    // parser (docs/DOCTEST_BLOCK_FORMATS.md).
    if (b.fence_len > 4) return null;

    var it = std.mem.tokenizeAny(u8, b.info, " \t");
    const lang_tok = it.next() orelse return null; // plain fence -> documentation-only
    b.language = block.languageFromToken(lang_tok);
    if (b.language == .other) return null; // non-doctest language -> documentation-only

    var problem: ?Problem = null;
    var kinds: usize = 0;
    var modes: usize = 0;
    var labels: usize = 0;
    var skips: usize = 0;
    while (it.next()) |tok| {
        if (block.kindFromToken(tok)) |k| {
            kinds += 1;
            if (kinds == 1) b.kind = k;
        } else if (block.matchModeFromToken(tok)) |m| {
            modes += 1;
            if (modes == 1) b.match_mode = m;
        } else if (std.mem.startsWith(u8, tok, "case:")) {
            labels += 1;
            const label = tok["case:".len..];
            if (!isValidLabel(label)) {
                if (problem == null) problem = .{
                    .code = error_codes.doctest_invalid_block,
                    .message = "case label must match ^[a-z0-9][a-z0-9_-]*$",
                };
            } else if (labels == 1) {
                b.case_label = label;
            }
        } else if (std.mem.startsWith(u8, tok, "skip:")) {
            // `skip:<os>` is enforced, so a value that names no platform is an
            // error: a typo must not leave the case running where it was meant
            // to be skipped.
            skips += 1;
            if (block.skipOsFromValue(tok["skip:".len..])) |os| {
                if (skips == 1) b.skip_on = os;
            } else if (problem == null) {
                problem = unsupported("skip: takes windows, macos or linux");
            }
        } else if (std.mem.findScalar(u8, tok, ':') != null) {
            // key:value metadata is accepted and preserved via the raw info string.
        } else if (problem == null) {
            problem = unsupported("unsupported executable doctest tag");
        }
    }

    if (problem == null and kinds > 1) problem = unsupported("a doctest fence takes at most one kind tag");
    if (problem == null and modes > 1) problem = unsupported("a doctest fence takes at most one match mode");
    if (problem == null and labels > 1) problem = .{
        .code = error_codes.doctest_invalid_block,
        .message = "a doctest fence takes at most one case label",
    };
    if (problem == null and skips > 1) problem = unsupported("a doctest fence takes at most one skip: entry");
    if (problem == null and !kindAllowed(b.language, b.kind)) {
        problem = unsupported("doctest kind tag is not supported for this fence language");
    }
    if (problem == null and !matchModeAllowed(b.language, b.kind, b.match_mode)) {
        // e.g. `subset` on a text block, or a match mode on a producer block:
        // silently ignoring it would downgrade the documented intent.
        problem = unsupported("match mode is not supported for this doctest block");
    }
    if (problem == null and b.skip_on != null and !block.kindRuns(b.language, b.kind)) {
        // An expectation block, a mutation pair or a documentation-only block
        // never runs, so there is nothing to skip; a skip there would read as if
        // it skipped the producer.
        problem = unsupported("skip: belongs on a block that runs: zig, zig test, zig compile_fail, bash cli, toml config or toml config_fail");
    }
    if (problem) |p| return p;

    // A recognized-language block is documentation-only unless it carries a
    // doctest kind tag. The single exception is a plain `zig` block (no kind),
    // which is the shorthand compile-pass producer (extractor.producerKind maps
    // it to zig_compile_pass). A bare ```text```, ```json```, ```bash```,
    // ```toml```, or ```diagnostic``` without a kind is documentation
    // (docs/DOCTEST_BLOCK_FORMATS.md: "documentation-only unless explicitly
    // tagged with a supported doctest kind").
    if (b.kind == .none and b.language != .zig) return null;

    b.is_doctest = true;
    return null;
}
