// Layer: deterministic_core
//
// Documentation metadata for the doctest suggestion flows `suggest_doctest`
// and `suggest_missing_doctests` (docs/DOCTEST_AI_INTEGRATION.md, AI Context
// Shape). It runs the doctest parser and extractor over documentation bytes
// the CLI adapter read, and reports how many executable doctest cases each
// document has, its headings, and the sections that show an example no doctest
// executes. It reads, runs and decides nothing: the counts are the extractor's,
// and a candidate is only a place where an example is not executable.
const std = @import("std");
const parser = @import("../doctest/parser.zig");
const extractor = @import("../doctest/extractor.zig");
const block = @import("../doctest/block.zig");
const report = @import("../report.zig");

/// One documentation file the adapter read: its project-relative path as the
/// user gave it, its bytes, and whether it is in the public-docs set (the
/// default documentation set of `zentinel doctest`, docs/DOCTEST_POLICY.md
/// "Required Docs").
pub const Doc = struct {
    file: []const u8,
    source: []const u8,
    public: bool,
};

/// Longest heading text carried into a context, in bytes (a longer heading is
/// cut at a UTF-8 boundary).
pub const heading_limit = 256;
/// Most headings in a `heading_context`: the outline path has at most one
/// heading per Markdown level.
pub const heading_context_limit = 6;
/// Most candidates one `missing_doctests` context carries.
pub const candidate_limit = 32;

pub const Heading = struct {
    /// 1-based line of the heading (of its text line, for a setext heading).
    line: u32,
    /// 1 to 6.
    level: u8,
    /// The heading text: trimmed, closing `#`s dropped, control bytes as
    /// spaces, at most `heading_limit` bytes.
    text: []const u8,
};

pub const MissingKind = enum { cli, config, report, mutation, zig_test };

/// A place in a document where an executable doctest is missing.
pub const Candidate = struct {
    /// Index in `Scan.headings` of the heading whose section holds the
    /// candidate, or null before the first heading.
    section: ?usize,
    /// 1-based line of the example's opening fence, or of the section heading
    /// for a document with no example; null when there is neither.
    line: ?u32,
    missing_kind: MissingKind,
    /// The fence language of an example that is not executable, or null when
    /// the candidate is a whole document with no executable case and no such
    /// example.
    language: ?[]const u8,
};

pub const Scan = struct {
    file: []const u8,
    public: bool,
    /// Extracted doctest cases that run (invalid blocks are not counted).
    executable_case_count: u32,
    headings: []const Heading,
    /// In line order.
    candidates: []const Candidate,
};

/// True when `path` names a Markdown file, the only documentation doctests are
/// extracted from (docs/DOCTEST_SPEC.md).
pub fn isMarkdown(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".md") or std.ascii.endsWithIgnoreCase(path, ".markdown");
}

/// The doctest kind a document's name suggests, for a document with no
/// example to go by.
pub fn kindForPath(path: []const u8) MissingKind {
    if (std.ascii.findIgnoreCase(path, "config") != null) return .config;
    if (std.ascii.findIgnoreCase(path, "cli") != null) return .cli;
    if (std.ascii.findIgnoreCase(path, "report") != null) return .report;
    if (std.ascii.findIgnoreCase(path, "mutator") != null) return .mutation;
    return .zig_test;
}

/// The doctest kind that would make an example in `language` executable, or
/// null for a language no doctest producer takes.
fn kindForLanguage(language: block.Language) ?MissingKind {
    return switch (language) {
        .bash => .cli,
        .toml => .config,
        .json => .report,
        .zig => .zig_test,
        else => null,
    };
}

/// Scan one document.
pub fn scan(arena: std.mem.Allocator, doc: Doc) std.mem.Allocator.Error!Scan {
    const parsed = try parser.parse(arena, doc.file, doc.source);
    const extracted = try extractor.extract(arena, doc.file, parsed.blocks, parsed.diagnostics);
    const headings = try scanHeadings(arena, doc.source, parsed.blocks);

    // Sections: slot 0 is the preamble before the first heading, slot k + 1 the
    // section of `headings[k]`, which runs to the next heading of any level.
    const slots = headings.len + 1;
    const has_case = try arena.alloc(bool, slots);
    @memset(has_case, false);
    const example = try arena.alloc(?usize, slots);
    @memset(example, null);
    for (extracted.cases) |c| has_case[slotOf(headings, c.line_start)] = true;
    for (parsed.blocks, 0..) |b, idx| {
        if (b.is_doctest or b.invalid != null or kindForLanguage(b.language) == null) continue;
        const slot = slotOf(headings, b.line_start);
        if (example[slot] == null) example[slot] = idx;
    }

    var candidates: std.ArrayList(Candidate) = .empty;
    for (0..slots) |slot| {
        if (has_case[slot]) continue;
        const b = parsed.blocks[example[slot] orelse continue];
        try candidates.append(arena, .{
            .section = if (slot == 0) null else slot - 1,
            .line = b.line_start,
            .missing_kind = kindForLanguage(b.language).?,
            .language = @tagName(b.language),
        });
    }
    if (extracted.cases.len == 0 and candidates.items.len == 0) {
        try candidates.append(arena, .{
            .section = if (headings.len > 0) 0 else null,
            .line = if (headings.len > 0) headings[0].line else null,
            .missing_kind = kindForPath(doc.file),
            .language = null,
        });
    }
    return .{
        .file = doc.file,
        .public = doc.public,
        .executable_case_count = @intCast(@min(extracted.cases.len, std.math.maxInt(u32))),
        .headings = headings,
        .candidates = candidates.items,
    };
}

/// The number of headings at or before `line` (`headings` is in line order):
/// 0 before the first heading, else one more than the index of the heading
/// whose section holds the line.
fn slotOf(headings: []const Heading, line: u32) usize {
    var lo: usize = 0;
    var hi: usize = headings.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (headings[mid].line <= line) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// The heading whose section holds `line` (the last heading at or before it),
/// or null before the first heading.
pub fn sectionOf(headings: []const Heading, line: u32) ?usize {
    const slot = slotOf(headings, line);
    return if (slot == 0) null else slot - 1;
}

/// The outline path to `headings[index]`: each enclosing heading of a lower
/// level, outermost first, then the heading itself.
pub fn outlinePath(arena: std.mem.Allocator, headings: []const Heading, index: usize) std.mem.Allocator.Error![]const Heading {
    var reversed: [heading_context_limit]Heading = undefined;
    var n: usize = 0;
    var level = headings[index].level;
    reversed[n] = headings[index];
    n += 1;
    var j = index;
    while (j > 0 and level > 1 and n < heading_context_limit) {
        j -= 1;
        if (headings[j].level < level) {
            level = headings[j].level;
            reversed[n] = headings[j];
            n += 1;
        }
    }
    const out = try arena.alloc(Heading, n);
    for (out, 0..) |*h, k| h.* = reversed[n - 1 - k];
    return out;
}

fn trimLine(line: []const u8) []const u8 {
    return std.mem.trim(u8, line, " \t\r");
}

/// ATX heading level (1-6 `#` followed by whitespace or the end of the line),
/// or 0. The same rule as the doctest parser's.
fn atxLevel(trimmed: []const u8) u8 {
    var n: usize = 0;
    while (n < trimmed.len and trimmed[n] == '#') n += 1;
    if (n == 0 or n > 6) return 0;
    if (n == trimmed.len or trimmed[n] == ' ' or trimmed[n] == '\t') return @intCast(n);
    return 0;
}

/// Setext underline level: 1 for a run of `=`, 2 for a run of at least two
/// `-`, else 0. The same rule as the doctest parser's.
fn setextLevel(trimmed: []const u8) u8 {
    if (trimmed.len == 0) return 0;
    const c = trimmed[0];
    if (c != '=' and c != '-') return 0;
    for (trimmed) |ch| if (ch != c) return 0;
    if (c == '=') return 1;
    return if (trimmed.len >= 2) 2 else 0;
}

/// ATX heading text: the `#` run, an optional closing `#` sequence and the
/// surrounding whitespace removed.
fn atxText(trimmed: []const u8, level: u8) []const u8 {
    var text = std.mem.trim(u8, trimmed[level..], " \t");
    const without_hashes = std.mem.trimEnd(u8, text, "#");
    if (without_hashes.len == 0) return "";
    const last = without_hashes[without_hashes.len - 1];
    if (without_hashes.len < text.len and (last == ' ' or last == '\t')) text = std.mem.trimEnd(u8, without_hashes, " \t");
    return text;
}

/// `text` with control bytes as spaces and invalid UTF-8 as U+FFFD (a context
/// string must be valid UTF-8), cut to `heading_limit` bytes at a UTF-8 boundary.
fn headingText(arena: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error![]const u8 {
    const text = try report.sanitizeUtf8(arena, raw);
    var end = @min(text.len, heading_limit);
    if (end < text.len) {
        while (end > 0 and (text[end] & 0xc0) == 0x80) end -= 1;
    }
    const out = try arena.dupe(u8, text[0..end]);
    for (out) |*c| {
        if (c.* < 0x20 or c.* == 0x7f) c.* = ' ';
    }
    return out;
}

/// The document's headings, in line order. Lines inside a fenced block (as the
/// doctest parser found them) and inside an HTML comment are not headings.
fn scanHeadings(arena: std.mem.Allocator, source: []const u8, blocks: []const block.Block) std.mem.Allocator.Error![]const Heading {
    var out: std.ArrayList(Heading) = .empty;
    var next_block: usize = 0;
    var in_comment = false;
    // The previous line, when it was paragraph text a setext underline can
    // turn into a heading.
    var prev_text: ?[]const u8 = null;
    var line_no: u32 = 0;
    var i: usize = 0;
    while (i < source.len) {
        const nl = std.mem.findScalarPos(u8, source, i, '\n');
        const line = source[i..(nl orelse source.len)];
        i = if (nl) |n| n + 1 else source.len;
        line_no += 1;
        const trimmed = trimLine(line);

        // Fenced blocks first, as the parser found them: a `<!--` inside one is
        // example text, and the parser reports no block inside a comment.
        while (next_block < blocks.len and blocks[next_block].line_end < line_no) next_block += 1;
        if (next_block < blocks.len and blocks[next_block].line_start <= line_no) {
            in_comment = false;
            prev_text = null;
            continue;
        }
        if (in_comment) {
            if (std.mem.find(u8, line, "-->") != null) in_comment = false;
            prev_text = null;
            continue;
        }
        if (std.mem.startsWith(u8, trimmed, "<!--")) {
            if (std.mem.find(u8, trimmed["<!--".len..], "-->") == null) in_comment = true;
            prev_text = null;
            continue;
        }

        const atx = atxLevel(trimmed);
        if (atx != 0) {
            try out.append(arena, .{ .line = line_no, .level = atx, .text = try headingText(arena, atxText(trimmed, atx)) });
            prev_text = null;
            continue;
        }
        const setext = setextLevel(trimmed);
        if (setext != 0) {
            if (prev_text) |text| {
                try out.append(arena, .{ .line = line_no - 1, .level = setext, .text = try headingText(arena, text) });
                prev_text = null;
                continue;
            }
        }
        prev_text = if (trimmed.len > 0) trimmed else null;
    }
    return out.items;
}
