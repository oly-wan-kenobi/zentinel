// Layer: deterministic_core
//
// Typed doctest block metadata (docs/DOCTEST_BLOCK_FORMATS.md). The parser
// (src/doctest/parser.zig) produces these; case grouping/extraction is a later
// task. Explicit enums for language, kind, and match mode keep block
// classification deterministic.
const std = @import("std");

pub const Language = enum { zig, bash, json, text, toml, diagnostic, other };

/// Block kind from the info string. `unit_test` is the `test` tag (renamed to
/// avoid the Zig keyword); `none` is a plain language block (e.g. `zig`).
pub const Kind = enum { none, unit_test, compile_fail, expected, output, config, config_fail, before, after, cli };

pub const MatchMode = enum { none, subset, contains, exact, unordered, regex };

pub const Block = struct {
    file: []const u8,
    /// 1-based line of the opening fence.
    line_start: u32,
    /// 1-based line of the closing fence.
    line_end: u32,
    /// Backtick count of the fence (3 or 4 for doctests; 5+ is documentation-only).
    fence_len: u8,
    /// Raw info string (trimmed) after the opening backticks.
    info: []const u8,
    /// Content bytes between the fences, preserved exactly except that the
    /// opening fence's own indentation is removed from each line.
    content: []const u8,
    language: Language,
    kind: Kind,
    match_mode: MatchMode,
    case_label: ?[]const u8,
    /// True only for a recognized, supported executable doctest block.
    is_doctest: bool,
    /// Platform this block's case is not run on (`skip:<os>`); null when the
    /// block runs everywhere. On that platform the case is reported `skipped`
    /// (docs/DOCTEST_BLOCK_FORMATS.md "Skipping on one platform").
    skip_on: ?std.Target.Os.Tag = null,
    /// True when a section heading separates this block from the previous
    /// fenced block; a heading ends implicit expectation grouping
    /// (docs/DOCTEST_ARCHITECTURE.md "Grouping rules").
    heading_before: bool = false,
    /// Set when the fence looks like a doctest but is malformed (unsupported
    /// tag, bad label, unterminated, ...). Such a block is never executed; the
    /// extractor reports it as an `invalid` case.
    invalid: ?Invalid = null,
};

/// Why a doctest-looking block is invalid: a stable ZNTL_DOCTEST_* code plus a
/// deterministic message.
pub const Invalid = struct {
    code: []const u8,
    message: []const u8,
};

/// First block whose `line_start` equals `line`, or null. Shared by the doctest,
/// mutation-experiment, and mutator-doctest modules so the linear scan lives in
/// one place (the indexed `cache.buildBlockIndex` remains the O(1) path for
/// hot loops).
pub fn findByLine(blocks: []const Block, line: u32) ?Block {
    for (blocks) |b| {
        if (b.line_start == line) return b;
    }
    return null;
}

pub fn languageFromToken(tok: []const u8) Language {
    if (std.mem.eql(u8, tok, "zig")) return .zig;
    if (std.mem.eql(u8, tok, "bash")) return .bash;
    if (std.mem.eql(u8, tok, "json")) return .json;
    if (std.mem.eql(u8, tok, "text")) return .text;
    if (std.mem.eql(u8, tok, "toml")) return .toml;
    // `diagnostic expected` blocks pin a compiler / config / runtime diagnostic.
    // The matcher's `.diagnostic` mode (line/column-insensitive containment)
    // applies; matchModeFor maps language `.diagnostic` to it.
    if (std.mem.eql(u8, tok, "diagnostic")) return .diagnostic;
    return .other;
}

pub fn kindFromToken(tok: []const u8) ?Kind {
    if (std.mem.eql(u8, tok, "test")) return .unit_test;
    if (std.mem.eql(u8, tok, "compile_fail")) return .compile_fail;
    if (std.mem.eql(u8, tok, "expected")) return .expected;
    if (std.mem.eql(u8, tok, "output")) return .output;
    if (std.mem.eql(u8, tok, "config")) return .config;
    if (std.mem.eql(u8, tok, "config_fail")) return .config_fail;
    if (std.mem.eql(u8, tok, "before")) return .before;
    if (std.mem.eql(u8, tok, "after")) return .after;
    if (std.mem.eql(u8, tok, "cli")) return .cli;
    return null;
}

/// The platform a `skip:<os>` value names: `windows`, `macos` or `linux`
/// (`std.Target.Os.Tag` names). Any other value is not a platform zentinel
/// runs on, so the fence is invalid rather than silently run everywhere.
pub fn skipOsFromValue(value: []const u8) ?std.Target.Os.Tag {
    if (std.mem.eql(u8, value, "windows")) return .windows;
    if (std.mem.eql(u8, value, "macos")) return .macos;
    if (std.mem.eql(u8, value, "linux")) return .linux;
    return null;
}

/// Whether a block of this language and kind runs something in a normal
/// doctest run, and so may carry `skip:<os>`: a Zig snippet (compile-pass,
/// `test`, `compile_fail`), a `bash cli` command or a `toml config`/`config_fail`
/// validation. Expectation blocks and `zig before`/`after` pairs never run.
pub fn kindRuns(language: Language, kind: Kind) bool {
    return switch (language) {
        .zig => kind == .none or kind == .unit_test or kind == .compile_fail,
        .bash => kind == .cli,
        .toml => kind == .config or kind == .config_fail,
        else => false,
    };
}

pub fn matchModeFromToken(tok: []const u8) ?MatchMode {
    if (std.mem.eql(u8, tok, "subset")) return .subset;
    if (std.mem.eql(u8, tok, "contains")) return .contains;
    if (std.mem.eql(u8, tok, "exact")) return .exact;
    // `unordered` selects order-insensitive JSON array matching (mapped to the
    // matcher's `json_unordered` mode in doctest_command.matchModeFor). Without
    // this entry the documented tag was rejected as unsupported, leaving the
    // implemented json_unordered match logic unreachable.
    if (std.mem.eql(u8, tok, "unordered")) return .unordered;
    // `regex` selects the matcher's pure backtracking regex engine on a text
    // expectation (matchModeFor maps it to matcher.Mode.regex). Without this entry
    // the documented tag was rejected as unsupported, leaving the regex engine
    // unreachable.
    if (std.mem.eql(u8, tok, "regex")) return .regex;
    return null;
}
