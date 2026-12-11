// Layer: deterministic_core
//
// Privacy redaction for AI context (docs/AI_CONTEXT_SCHEMA.md "Privacy
// Requirements"). Pure and deterministic. Three mechanisms, all applied to every
// report-sourced string before it can reach a provider or the rendered output:
//
//   1. Configured LABEL patterns (`ai.redact_patterns`, default `(?i)api[_-]?key`
//      and `(?i)token`). A pattern names a secret-bearing KEY. It redacts the
//      VALUE assigned to a key that contains a match -- `API_KEY=abc`,
//      `token: "abc"`, `"apiKey": "abc"` -- and nothing else, so a file called
//      `src/tokenizer.zig` or a variable called `token` is left alone. See
//      `assignedValue` for the exact shapes.
//   2. Built-in secret VALUE shapes (`matchSecretValue`): GitHub tokens, the AWS
//      access-key id (`AKIA`/`ASIA`; the secret access key is intentionally NOT
//      shape-matched -- it is generic base64 and would over-redact), Anthropic
//      (`sk-ant-`) and OpenAI (`sk-`) keys, Slack (`xox?-`/`xapp-`) tokens, Google
//      API keys (`AIza`), JWTs, and PEM blocks. They match only at a word start so
//      an ordinary word that merely contains a prefix (`task-scheduler`) is not a
//      credential.
//   3. Absolute-path normalization (`normalizeAbsolutePaths`): POSIX, `~`/`~user`
//      home, Windows drive and UNC paths become the `<path>` placeholder.
//
// Redaction FAILS CLOSED -- an unsupported or malformed configured pattern
// returns `error.RedactionFailed` so the caller aborts the AI flow rather than
// risk leaking a secret it could not redact. `compilePattern` is the single
// definition of the supported pattern syntax; config validation calls it so
// `zentinel check` rejects what the AI commands could not use. The syntax is
// intentionally tiny (an optional `(?i)` case-insensitive flag, literal runs of
// key characters, and the single `[_-]?` optional-separator construct) so
// redaction stays auditable; anything richer is rejected, never silently ignored.
//
// Every scan here is linear in the input: a report is untrusted, so no input may
// make redaction quadratic.
const std = @import("std");

pub const Error = error{RedactionFailed} || std.mem.Allocator.Error;

pub const marker = "[REDACTED]";
pub const path_marker = "<path>";

pub const Redacted = struct {
    text: []const u8,
    /// The configured patterns (verbatim) that matched at least once, in
    /// configuration order. Recorded in the AI context `privacy.redactions_applied`.
    applied: []const []const u8,
    /// True if at least one built-in secret-VALUE shape matched (the full set is
    /// listed at `matchSecretValue`: GitHub, AWS access-key id, Anthropic/OpenAI,
    /// Slack, Google, JWT, PEM). Built-in matches are not configured patterns, so
    /// they are not in `applied`; the caller records them under a synthetic label
    /// so `redactions_applied` stays truthful about value scrubbing.
    builtin_matched: bool = false,
    /// True when the text ends inside a private-key PEM block whose `-----END`
    /// marker is missing (a truncated excerpt, or a key split across the elements
    /// of a line array). The block was redacted to the end of the text; a caller
    /// that redacts an array line by line must keep redacting the following lines
    /// until one carries the END marker (see `context.redactStrArray`).
    open_pem: bool = false,
};

// --- Absolute-path normalization ---------------------------------------------

/// How much of the input one absolute path may cover.
pub const PathMode = enum {
    /// Free text (an excerpt, a diff line, a command line): a path is one
    /// whitespace-delimited token, or the contents of a quoted string.
    text,
    /// The whole input is ONE value (an argv element, `cwd`, a file field): once
    /// an absolute path starts it runs to the end of the input, spaces included,
    /// and a single-segment path (`/workspace`) counts.
    token,
};

/// True for a byte that can appear inside a filesystem path token.
fn isPathByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '/' or c == '\\' or c == ':' or c == '.' or c == '_' or c == '-';
}

fn isLineBreak(c: u8) bool {
    return c == '\n' or c == '\r';
}

fn isPathSpace(c: u8) bool {
    return c == ' ' or c == '\t' or isLineBreak(c);
}

fn isQuote(c: u8) bool {
    return c == '"' or c == '\'';
}

fn isSeparator(c: u8) bool {
    return c == '/' or c == '\\';
}

/// A byte of a command-line option name (`-I`, `--cache-dir`).
fn isOptionByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

/// A byte of a path segment / host / user name.
fn isNameByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '.' or c == '_' or c == '-';
}

fn isWindowsAbsoluteAt(text: []const u8, i: usize) bool {
    return i + 2 < text.len and
        std.ascii.isAlphabetic(text[i]) and
        text[i + 1] == ':' and
        (text[i + 2] == '\\' or text[i + 2] == '/');
}

fn trimTrailingPathPunctuation(text: []const u8, start: usize, end_in: usize) usize {
    var end = end_in;
    while (end > start) {
        switch (text[end - 1]) {
            '.', ',', ';', ')' => end -= 1,
            else => break,
        }
    }
    return end;
}

/// True when `text[..i]` ends with a command-line option glued to what follows
/// (`-I/abs`, `-L/abs`, `-isystem/abs`, `-IC:\abs`): one or two dashes, a
/// letter, then option bytes, starting at a token boundary. The path glued to
/// such an option is as absolute as one after a space. The backward scan stops at
/// the first non-option byte, so it never leaves the current path segment.
fn optionGluedBefore(text: []const u8, i: usize) bool {
    var t = i;
    while (t > 0 and isOptionByte(text[t - 1])) t -= 1;
    if (t == i) return false;
    if (t > 0 and isPathByte(text[t - 1])) return false;
    const opt = text[t..i];
    var dashes: usize = 0;
    while (dashes < opt.len and opt[dashes] == '-') dashes += 1;
    if (dashes == 0 or dashes > 2 or dashes >= opt.len) return false;
    return std.ascii.isAlphabetic(opt[dashes]);
}

/// True when the path segment `seg` ends in a file extension (`a.zig`,
/// `main.zig:7:3:`, `lib.so`). A space after such a segment ends the path: what
/// follows is the next argument, not the rest of a directory name.
fn hasFileExtension(seg: []const u8) bool {
    const dot = std.mem.findScalarLast(u8, seg, '.') orelse return false;
    if (dot == 0) return false;
    var ext = seg[dot + 1 ..];
    if (std.mem.findScalar(u8, ext, ':')) |colon| ext = ext[0..colon];
    if (ext.len == 0 or ext.len > 8) return false;
    for (ext) |c| if (!std.ascii.isAlphanumeric(c)) return false;
    return true;
}

/// Decide whether an unquoted absolute path continues across the whitespace at
/// `sp`. A path stops at whitespace, with one exception kept for directory names
/// that contain a space (`/Users/dev/My Project/src/main.zig`): the segment cut
/// by the space is non-empty and has no file extension, and the next token is a
/// relative continuation that itself contains a separator. A next token that
/// starts its own absolute path or an option is a new argument, never a
/// continuation, so `zig test /abs/a.zig src/b.zig` keeps `src/b.zig`.
fn pathSpaceContinues(text: []const u8, seg_start: usize, sp: usize) bool {
    if (isLineBreak(text[sp])) return false;
    const seg = text[seg_start..sp];
    if (seg.len == 0 or hasFileExtension(seg)) return false;
    var i = sp;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t')) i += 1;
    if (i >= text.len) return false;
    if (isSeparator(text[i]) or text[i] == '~' or text[i] == '-' or isWindowsAbsoluteAt(text, i)) return false;
    while (i < text.len) : (i += 1) {
        if (isPathSpace(text[i]) or isQuote(text[i])) return false;
        if (isSeparator(text[i])) return true;
    }
    return false;
}

/// End of the absolute path that starts at `start`, scanning from `body` (the
/// first byte after the root prefix). In `.token` mode the path is the rest of
/// the input. In `.text` mode it runs to the closing quote when the path is
/// quoted, otherwise to the next whitespace (see `pathSpaceContinues`).
fn spanEnd(text: []const u8, start: usize, body: usize, mode: PathMode, stop_at_quote: bool) usize {
    if (mode == .token) return text.len;
    const quote: ?u8 = if (start > 0 and isQuote(text[start - 1])) text[start - 1] else null;
    var seg_start = body;
    var end = body;
    while (end < text.len) : (end += 1) {
        const c = text[end];
        if (quote) |q| {
            if (c == q or isLineBreak(c)) break;
        } else if (isPathSpace(c)) {
            if (!pathSpaceContinues(text, seg_start, end)) break;
        } else if (stop_at_quote and isQuote(c)) break;
        if (isSeparator(c)) seg_start = end + 1;
    }
    return trimTrailingPathPunctuation(text, start, end);
}

/// A `/`-rooted path. A `/` starts one at a token boundary: start of text, after
/// a non-path byte, after a `:` (`label:/abs`, `scheme://abs`), or glued to an
/// option (`-I/abs`). A `//`-led run is a Zig comment marker (`//`, `///`,
/// `//!`), not a path -- unless a segment is glued straight to the slashes and
/// followed by another separator (`//home/alice/x`), which no comment looks like.
/// In free text an unquoted path needs a second separator, so the division
/// operator (`a / b`) is never a path.
fn posixPathEnd(text: []const u8, i: usize, mode: PathMode) ?usize {
    const prev_is_colon = i > 0 and text[i - 1] == ':';
    if (i > 0 and isPathByte(text[i - 1]) and !prev_is_colon and !optionGluedBefore(text, i)) return null;
    var lead: usize = 1;
    while (i + lead < text.len and text[i + lead] == '/') lead += 1;
    // A slash followed by whitespace is an operator or a comment marker in every
    // mode, never the root of a path.
    if (i + lead < text.len and isPathSpace(text[i + lead])) return null;
    if (lead >= 2 and !prev_is_colon) {
        var j = i + lead;
        if (j >= text.len or !(std.ascii.isAlphanumeric(text[j]) or text[j] == '.' or text[j] == '_')) return null;
        while (j < text.len and isNameByte(text[j])) j += 1;
        if (j >= text.len or text[j] != '/') return null;
    }
    const end = spanEnd(text, i, i + lead, mode, false);
    if (end <= i + 1) return null;
    if (mode == .token) return end;
    if (i > 0 and isQuote(text[i - 1])) return end;
    // A scheme separator (`file://`) counts its own second slash, as it always
    // has; any other root needs a separator after its first segment.
    const from = if (prev_is_colon) i + 1 else i + lead;
    if (from < end and std.mem.findScalarPos(u8, text[0..end], from, '/') != null) return end;
    return null;
}

/// A home-directory path: `~/...` or `~user/...` at a token boundary.
fn homePathEnd(text: []const u8, i: usize, mode: PathMode) ?usize {
    if (i > 0 and isPathByte(text[i - 1]) and !optionGluedBefore(text, i)) return null;
    var j = i + 1;
    while (j < text.len and isNameByte(text[j])) j += 1;
    if (j >= text.len or text[j] != '/') return null;
    return spanEnd(text, i, j + 1, mode, false);
}

/// A Windows drive path: `C:\...` or `C:/...` at a token boundary.
fn drivePathEnd(text: []const u8, i: usize, mode: PathMode) ?usize {
    if (!isWindowsAbsoluteAt(text, i)) return null;
    if (i > 0 and isPathByte(text[i - 1]) and text[i - 1] != ':' and !optionGluedBefore(text, i)) return null;
    return spanEnd(text, i, i + 3, mode, true);
}

/// A Windows UNC path: `\\host\share...`. The host needs two or more name bytes
/// so a Zig multiline-string line (`\\text`) is not mistaken for one.
fn uncPathEnd(text: []const u8, i: usize, mode: PathMode) ?usize {
    if (i + 1 >= text.len or text[i + 1] != '\\') return null;
    if (i > 0 and isPathByte(text[i - 1]) and !optionGluedBefore(text, i)) return null;
    const host = i + 2;
    var j = host;
    while (j < text.len and isNameByte(text[j])) j += 1;
    if (j - host < 2) return null;
    if (j + 1 >= text.len or text[j] != '\\' or !isNameByte(text[j + 1])) return null;
    return spanEnd(text, i, j + 1, mode, true);
}

/// End index of the absolute path starting at `text[i]`, or null when none does.
fn absolutePathEnd(text: []const u8, i: usize, mode: PathMode) ?usize {
    return switch (text[i]) {
        '/' => posixPathEnd(text, i, mode),
        '~' => homePathEnd(text, i, mode),
        '\\' => uncPathEnd(text, i, mode),
        else => drivePathEnd(text, i, mode),
    };
}

pub const Normalized = struct { text: []const u8, changed: bool };

/// Normalize absolute-path tokens in free text to the `<path>` placeholder so an
/// absolute developer path (which can itself embed a secret-looking segment)
/// never reaches a provider or the rendered AI output (docs/AI_CONTEXT_SCHEMA.md).
/// Relative paths (`src/x.zig`, `./x.zig`) and a lone division operator
/// (`a / b`) stay untouched, so the AI still sees the mutated code.
pub fn normalizeAbsolutePaths(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!Normalized {
    return normalizeAbsolutePathsMode(arena, text, .text);
}

/// `normalizeAbsolutePaths` with an explicit `PathMode`.
pub fn normalizeAbsolutePathsMode(arena: std.mem.Allocator, text: []const u8, mode: PathMode) std.mem.Allocator.Error!Normalized {
    var out: std.ArrayList(u8) = .empty;
    var changed = false;
    var i: usize = 0;
    while (i < text.len) {
        if (absolutePathEnd(text, i, mode)) |end| {
            try out.appendSlice(arena, path_marker);
            changed = true;
            i = end;
            continue;
        }
        try out.append(arena, text[i]);
        i += 1;
    }
    return .{ .text = try out.toOwnedSlice(arena), .changed = changed };
}

/// True when `text` still holds an absolute path `normalizeAbsolutePathsMode`
/// would rewrite. The context validators use it to reject a path that survived
/// redaction (a field that skipped it, or a new bypass), failing closed.
pub fn containsAbsolutePath(text: []const u8, mode: PathMode) bool {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (absolutePathEnd(text, i, mode) != null) return true;
    }
    return false;
}

// --- Configured label patterns -----------------------------------------------

const Segment = struct {
    literal: []const u8,
    /// True when an optional `_` or `-` separator may precede this segment.
    optional_sep_before: bool,
};

/// A compiled redaction pattern: an optional case-insensitive flag and a list of
/// literal segments joined by optional `[_-]?` separators.
pub const Pattern = struct {
    case_insensitive: bool,
    segments: []const Segment,
};

/// A byte of a key name: what a label pattern can match and what a key run is
/// made of.
fn isKeyByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

/// Compile one configured pattern, or fail closed on anything outside the
/// supported syntax:
///
///     pattern  = [ "(?i)" ] part { part }
///     part     = literal | "[_-]?"
///     literal  = one or more of A-Z a-z 0-9 _ -
///
/// A pattern must contain at least one literal and must not end in `[_-]?`. A
/// pattern names a key, so a byte that cannot appear in a key name (a space, a
/// dot, any other regex operator) can never match and is rejected rather than
/// accepted and ignored.
pub fn compilePattern(arena: std.mem.Allocator, pattern: []const u8) Error!Pattern {
    var rest = pattern;
    var ci = false;
    if (std.mem.startsWith(u8, rest, "(?i)")) {
        ci = true;
        rest = rest[4..];
    }
    if (rest.len == 0) return error.RedactionFailed;

    var segments: std.ArrayList(Segment) = .empty;
    var lit: std.ArrayList(u8) = .empty;
    var optional_sep_before = false;
    var i: usize = 0;
    while (i < rest.len) {
        if (std.mem.startsWith(u8, rest[i..], "[_-]?")) {
            // Flush the literal accumulated so far, then mark the next segment as
            // separable.
            if (lit.items.len > 0) {
                try segments.append(arena, .{ .literal = try arena.dupe(u8, lit.items), .optional_sep_before = optional_sep_before });
                lit.clearRetainingCapacity();
            }
            optional_sep_before = true;
            i += "[_-]?".len;
            continue;
        }
        if (!isKeyByte(rest[i])) return error.RedactionFailed;
        try lit.append(arena, rest[i]);
        i += 1;
    }
    if (lit.items.len > 0) {
        try segments.append(arena, .{ .literal = try arena.dupe(u8, lit.items), .optional_sep_before = optional_sep_before });
    } else if (optional_sep_before) {
        // A trailing optional separator with no following literal is malformed.
        return error.RedactionFailed;
    }
    if (segments.items.len == 0) return error.RedactionFailed;
    return .{ .case_insensitive = ci, .segments = try segments.toOwnedSlice(arena) };
}

fn eqByte(a: u8, b: u8, ci: bool) bool {
    if (a == b) return true;
    if (!ci) return false;
    return std.ascii.toLower(a) == std.ascii.toLower(b);
}

/// Try to match `pat` at `text[start..]`. Returns the end index on success.
fn matchAt(pat: Pattern, text: []const u8, start: usize) ?usize {
    var pos = start;
    for (pat.segments, 0..) |seg, idx| {
        if (idx > 0 and seg.optional_sep_before) {
            if (pos < text.len and (text[pos] == '_' or text[pos] == '-')) pos += 1;
        }
        if (pos + seg.literal.len > text.len) return null;
        for (seg.literal, 0..) |c, k| {
            if (!eqByte(text[pos + k], c, pat.case_insensitive)) return null;
        }
        pos += seg.literal.len;
    }
    return pos;
}

/// True when `pat` matches anywhere inside the key run `key`.
fn matchesInKey(pat: Pattern, key: []const u8) bool {
    var i: usize = 0;
    while (i < key.len) : (i += 1) {
        if (matchAt(pat, key, i) != null) return true;
    }
    return false;
}

const Span = struct { start: usize, end: usize };

/// A quote at `text[i]`, optionally backslash-escaped (`\"`, as JSON embedded in
/// a string prints it). Returns the index just past it.
fn quoteAt(text: []const u8, i: usize) ?struct { char: u8, after: usize, escaped: bool } {
    if (i < text.len and isQuote(text[i])) return .{ .char = text[i], .after = i + 1, .escaped = false };
    if (i + 1 < text.len and text[i] == '\\' and isQuote(text[i + 1])) return .{ .char = text[i + 1], .after = i + 2, .escaped = true };
    return null;
}

/// The contents of the quoted string whose opening quote ends at `open_after`:
/// up to the matching closing quote, or to the end of the line when it is
/// unterminated (fail closed).
fn quotedContents(text: []const u8, open_after: usize, char: u8, escaped: bool) Span {
    var j = open_after;
    while (j < text.len and !isLineBreak(text[j])) : (j += 1) {
        if (text[j] == '\\' and j + 1 < text.len and !isLineBreak(text[j + 1])) {
            // An escaped opening quote closes on the next escaped quote; inside a
            // plain string a backslash escapes the byte after it.
            if (escaped and text[j + 1] == char) break;
            j += 1;
            continue;
        }
        if (text[j] == char) break;
    }
    return .{ .start = open_after, .end = j };
}

/// The value assigned to the key run that ends at `key_end`, or null when the
/// run is not the key of an assignment. Three shapes count -- the ones a secret
/// is actually written in:
///
///   * `key=value`   -- `=` with no space on either side (shell, env, URL query,
///                      `--flag=value`). The value is quoted, or the bytes up to
///                      the next whitespace, quote or `&`.
///   * `key = "v"`, `key: "v"`, `"key": "v"` -- `=` or `:` with optional spaces
///                      and a QUOTED value (source, JSON, TOML, YAML).
///   * `key: value`  -- `:`, a space, and one bare token that ends the line
///                      (YAML, an HTTP header, a log line).
///
/// Everything else is left alone: `token == other`, `const token = next();`,
/// `token: Token,`, `expected token ';'`.
fn assignedValue(text: []const u8, key_start: usize, key_end: usize) ?Span {
    var j = key_end;
    // A quoted key (`"token": ...`) closes its quote before the separator.
    if (key_start > 0) {
        if (quoteAt(text, j)) |q| {
            if (text[key_start - 1] == q.char) j = q.after;
        }
    }
    const tight = j == key_end;
    while (j < text.len and (text[j] == ' ' or text[j] == '\t')) j += 1;
    if (j >= text.len) return null;
    const sep = text[j];
    if (sep != '=' and sep != ':') return null;
    const spaced_before = !(tight and j == key_end);
    var v = j + 1;
    if (v >= text.len) return null;
    // `==`, `=>`, `::` are operators, not assignments.
    if (text[v] == '=' or text[v] == '>' or text[v] == ':') return null;
    const sep_end = v;
    while (v < text.len and (text[v] == ' ' or text[v] == '\t')) v += 1;
    if (v >= text.len) return null;

    if (quoteAt(text, v)) |q| {
        const contents = quotedContents(text, q.after, q.char, q.escaped);
        return if (contents.end > contents.start) contents else null;
    }
    if (isLineBreak(text[v])) return null;

    if (sep == '=') {
        if (spaced_before or v != sep_end) return null;
        var end = v;
        while (end < text.len and !isPathSpace(text[end]) and !isQuote(text[end]) and text[end] != '&') end += 1;
        return if (end > v) .{ .start = v, .end = end } else null;
    }

    // `key: value` -- a bare token that ends the line.
    if (v == sep_end) return null;
    var end = v;
    while (end < text.len and !isPathSpace(text[end])) : (end += 1) {
        switch (text[end]) {
            ',', ';', '(', ')', '{', '}', '[', ']', '"', '\'' => return null,
            else => {},
        }
    }
    if (end < text.len and !isLineBreak(text[end])) return null;
    return .{ .start = v, .end = end };
}

// --- Built-in secret VALUE shapes ------------------------------------------
//
// Configured patterns (above) redact a value by the NAME it is assigned to. They
// cannot catch a secret that appears with no key at all. These built-in matchers
// close that gap: each recognizes the *shape* of a common credential and redacts
// the value itself, wherever it stands. They are hardcoded, not user input, so
// they have no compile step and cannot be malformed -- the fail-closed contract
// applies only to the configured patterns. A built-in match emits the same
// `marker`; it is not added to `Redacted.applied`, which records only the
// configured patterns that matched.
//
// Every prefix-keyed matcher requires a word start (`atWordStart`): the byte
// before the prefix is not alphanumeric. A credential is always its own token --
// after `=`, `:`, a quote, a slash, whitespace -- while an ordinary word that
// merely contains a prefix (`task-scheduler-…`, `desk-…`) is not one.

fn atWordStart(text: []const u8, start: usize) bool {
    return start == 0 or !std.ascii.isAlphanumeric(text[start - 1]);
}

fn isUpperAlnum(c: u8) bool {
    return (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9');
}

/// GitHub / JWT / Anthropic value bodies: URL-safe base64 plus `_` and `-`.
fn isTokenBody(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

/// Length of the run of bytes at `text[start..]` for which `pred` holds.
fn runLen(text: []const u8, start: usize, comptime pred: fn (u8) bool) usize {
    var n: usize = 0;
    while (start + n < text.len and pred(text[start + n])) n += 1;
    return n;
}

fn isDigitOrUpper(c: u8) bool {
    return std.ascii.isDigit(c) or std.ascii.isUpper(c);
}

/// A run of token-body bytes `text[start..end]` that ends where the maximal run
/// ends, with the index of its last digit or uppercase letter. Every prefix a
/// matcher keys on is made of token-body bytes, so a value body starting inside
/// the run ends at `end`, and it holds a digit or an uppercase letter exactly
/// when `last_upper_or_digit >= body`.
const TokenRun = struct {
    start: usize = 0,
    end: usize = 0,
    last_upper_or_digit: ?usize = null,

    fn hasDigitOrUpperFrom(self: TokenRun, body: usize) bool {
        const last = self.last_upper_or_digit orelse return false;
        return last >= body;
    }
};

/// Per-`redact` scan state that keeps every built-in matcher linear. Word starts
/// are visited in increasing order and every word start inside one token-body
/// run shares the run's end, so the run is scanned once and reused, instead of
/// once per word start (`sk-sk-sk-...` and `eyJ-eyJ-...` would otherwise be
/// quadratic: each candidate rescans to the end of the run before rejecting it).
const Scan = struct {
    pem: PemScan = .{},
    run: TokenRun = .{},
    /// The JWT verdict for the header run ending at `jwt_header_end`: every
    /// `eyJ` start inside one run reaches the same `.payload.signature` tail.
    jwt_header_end: ?usize = null,
    jwt_end: ?usize = null,

    /// The token-body run holding `at` (which must be a token-body byte at or
    /// after every earlier query).
    fn runAt(self: *Scan, text: []const u8, at: usize) TokenRun {
        if (at >= self.run.start and at < self.run.end) return self.run;
        var end = at;
        var last: ?usize = null;
        while (end < text.len and isTokenBody(text[end])) : (end += 1) {
            if (isDigitOrUpper(text[end])) last = end;
        }
        self.run = .{ .start = at, .end = end, .last_upper_or_digit = last };
        return self.run;
    }
};

const github_prefixes = [_][]const u8{ "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_" };

/// A GitHub token: a `gh*_`/`github_pat_` prefix and >= 20 token-body bytes.
fn matchGithub(text: []const u8, start: usize, run: TokenRun) ?usize {
    for (github_prefixes) |pfx| {
        if (std.mem.startsWith(u8, text[start..], pfx)) {
            if (run.end - (start + pfx.len) >= 20) return run.end;
        }
    }
    return null;
}

const aws_prefixes = [_][]const u8{ "AKIA", "ASIA" };

/// An AWS access key id: `AKIA`/`ASIA` and >= 16 uppercase alphanumerics. Its
/// body run stops at the first byte that is not an uppercase alphanumeric, and a
/// word start needs a byte that is not alphanumeric, so the bodies scanned from
/// successive word starts never overlap.
fn matchAws(text: []const u8, start: usize) ?usize {
    for (aws_prefixes) |pfx| {
        if (std.mem.startsWith(u8, text[start..], pfx)) {
            const body = start + pfx.len;
            const n = runLen(text, body, isUpperAlnum);
            if (n >= 16) return body + n;
        }
    }
    return null;
}

/// An Anthropic API key: `sk-ant-` and >= 8 token-body bytes holding a digit or
/// an uppercase letter.
fn matchAnthropic(text: []const u8, start: usize, run: TokenRun) ?usize {
    const pfx = "sk-ant-";
    if (!std.mem.startsWith(u8, text[start..], pfx)) return null;
    const body = start + pfx.len;
    return if (run.end - body >= 8 and run.hasDigitOrUpperFrom(body)) run.end else null;
}

/// An OpenAI-style key: `sk-` and >= 20 token-body bytes holding a digit or an
/// uppercase letter. Broader than `matchAnthropic` (which keys on `sk-ant-`) so
/// `sk-`, `sk-proj-`, and other OpenAI shapes are scrubbed too; the longest-match
/// rule in `matchSecretValue` keeps overlap with the Anthropic matcher harmless.
fn matchOpenai(text: []const u8, start: usize, run: TokenRun) ?usize {
    const pfx = "sk-";
    if (!std.mem.startsWith(u8, text[start..], pfx)) return null;
    const body = start + pfx.len;
    return if (run.end - body >= 20 and run.hasDigitOrUpperFrom(body)) run.end else null;
}

const slack_prefixes = [_][]const u8{ "xoxb-", "xoxp-", "xoxa-", "xoxr-", "xoxs-", "xoxe-", "xapp-" };

/// A Slack token: an `xox?-`/`xapp-` prefix and >= 10 token-body bytes.
fn matchSlack(text: []const u8, start: usize, run: TokenRun) ?usize {
    for (slack_prefixes) |pfx| {
        if (std.mem.startsWith(u8, text[start..], pfx)) {
            if (run.end - (start + pfx.len) >= 10) return run.end;
        }
    }
    return null;
}

/// A Google API key: `AIza` and >= 30 token-body bytes (the real shape is 39
/// chars total).
fn matchGoogleApiKey(text: []const u8, start: usize, run: TokenRun) ?usize {
    const pfx = "AIza";
    if (!std.mem.startsWith(u8, text[start..], pfx)) return null;
    return if (run.end - (start + pfx.len) >= 30) run.end else null;
}

/// A JSON Web Token: `eyJ`-prefixed header `.` payload `.` signature, each a
/// non-empty base64url run. The verdict depends only on where the header run
/// ends, so it is computed once per run (`Scan.jwt_header_end`).
fn matchJwt(text: []const u8, start: usize, run: TokenRun, scan: *Scan) ?usize {
    if (!std.mem.startsWith(u8, text[start..], "eyJ")) return null;
    if (scan.jwt_header_end) |header_end| {
        if (header_end == run.end) return scan.jwt_end;
    }
    var pos: ?usize = run.end; // header segment (includes eyJ)
    inline for (0..2) |_| {
        if (pos) |p| {
            if (p >= text.len or text[p] != '.') {
                pos = null;
            } else {
                const seg = runLen(text, p + 1, isTokenBody);
                pos = if (seg == 0) null else p + 1 + seg;
            }
        }
    }
    scan.jwt_header_end = run.end;
    scan.jwt_end = pos;
    return pos;
}

const pem_begin = "-----BEGIN";
const pem_end = "-----END";
const pem_dashes = "-----";
/// Longest PEM header/footer label scanned. Bounding it keeps `matchPem`
/// constant-time per candidate even on a line made only of `-----BEGIN`.
const pem_label_window: usize = 64;

/// Where the last `-----END` in a text starts, computed once per `redact` call
/// so a text with many `-----BEGIN` and no END answers each candidate in O(1)
/// instead of rescanning to the end every time.
const PemScan = struct {
    computed: bool = false,
    last_end: ?usize = null,

    fn endExistsAfter(self: *PemScan, text: []const u8, from: usize) bool {
        if (!self.computed) {
            self.last_end = std.mem.findLast(u8, text, pem_end);
            self.computed = true;
        }
        const last = self.last_end orelse return false;
        return last >= from;
    }
};

const PemMatch = struct { end: usize, open: bool };

/// A PEM block: `-----BEGIN <label>-----` ... `-----END <label>-----`, redacted
/// as one unit. When the END marker is missing, a block whose label names a KEY
/// (or whose header is itself cut off) is redacted to the end of the text and
/// reported as open: a truncated private key must not leak its body. Any other
/// unterminated `-----BEGIN` (a certificate, a log banner) is left alone.
fn matchPem(text: []const u8, start: usize, scan: *PemScan) ?PemMatch {
    if (!std.mem.startsWith(u8, text[start..], pem_begin)) return null;
    const label_start = start + pem_begin.len;
    const window = text[label_start..@min(text.len, label_start + pem_label_window)];
    const label_len = std.mem.find(u8, window, pem_dashes);
    const header_cut = label_len == null and window.len < pem_label_window and std.mem.findAny(u8, window, "\r\n") == null;
    const label = window[0..(label_len orelse window.len)];
    const is_key = header_cut or std.mem.find(u8, label, "KEY") != null;

    if (!scan.endExistsAfter(text, label_start)) {
        return if (is_key) .{ .end = text.len, .open = true } else null;
    }
    const end_at = std.mem.findPos(u8, text, label_start, pem_end).?;
    const footer_start = end_at + pem_end.len;
    const footer = text[footer_start..@min(text.len, footer_start + pem_label_window)];
    if (std.mem.find(u8, footer, pem_dashes)) |closing| {
        return .{ .end = footer_start + closing + pem_dashes.len, .open = false };
    }
    // A footer with no closing dashes: the block ends with the footer line.
    const line_end = std.mem.findAny(u8, footer, "\r\n") orelse footer.len;
    return .{ .end = footer_start + line_end, .open = false };
}

/// The index just past a PEM `-----END <label>-----` footer in `text`, or null
/// when it has none. Lets a line-array caller close a block opened by an earlier
/// line.
pub fn pemFooterEnd(text: []const u8) ?usize {
    const end_at = std.mem.find(u8, text, pem_end) orelse return null;
    const footer_start = end_at + pem_end.len;
    const footer = text[footer_start..@min(text.len, footer_start + pem_label_window)];
    if (std.mem.find(u8, footer, pem_dashes)) |closing| return footer_start + closing + pem_dashes.len;
    return footer_start + (std.mem.findAny(u8, footer, "\r\n") orelse footer.len);
}

/// Try every built-in secret-value matcher at `text[start..]`; return the end
/// index of the longest match, or null when none match.
fn matchSecretValue(text: []const u8, start: usize, scan: *Scan, open_pem: *bool) ?usize {
    var best: ?usize = null;
    if (atWordStart(text, start) and isTokenBody(text[start])) {
        const run = scan.runAt(text, start);
        const candidates = [_]?usize{
            matchGithub(text, start, run),
            matchAws(text, start),
            matchAnthropic(text, start, run),
            matchOpenai(text, start, run),
            matchSlack(text, start, run),
            matchGoogleApiKey(text, start, run),
            matchJwt(text, start, run, scan),
        };
        for (candidates) |candidate| {
            if (candidate) |end| {
                if (best == null or end > best.?) best = end;
            }
        }
    }
    if (matchPem(text, start, &scan.pem)) |pem| {
        if (best == null or pem.end > best.?) {
            best = pem.end;
            open_pem.* = pem.open;
        }
    }
    return best;
}

/// Redact `text` with the configured `patterns` plus the built-in secret-value
/// shapes. Each match is replaced by `marker`. Returns the rewritten text and
/// the configured patterns that matched. Fails closed when any configured
/// pattern is unsupported or malformed.
pub fn redact(arena: std.mem.Allocator, text: []const u8, patterns: []const []const u8) Error!Redacted {
    return redactCut(arena, text, patterns, .{});
}

// --- Excerpts cut by the report's bound --------------------------------------
//
// The runner bounds every excerpt it records (src/runner.zig) BEFORE any AI
// command sees it, and it does not redact. A cut can therefore split a secret:
// the head that is kept is shorter than its shape's minimum body (`ghp_ABC`),
// or the rest of a value whose head was cut away starts the text after the
// cut. An excerpt is cut at its end when it fills the 4096-byte cap, and in the
// middle where the runner kept a head and a tail and put one omission line
// between them, `[zentinel: N bytes omitted]`, with a newline before and after
// it. `redactExcerpt` treats both as the end of a value.

const omission_open = "\n[zentinel: ";
const omission_close = " bytes omitted]";

/// The end of the omission line whose leading newline is at `text[i]`
/// (including its trailing newline), or null when `text[i..]` is not one.
fn omissionLineEnd(text: []const u8, i: usize) ?usize {
    if (!std.mem.startsWith(u8, text[i..], omission_open)) return null;
    var j = i + omission_open.len;
    const digits = j;
    while (j < text.len and std.ascii.isDigit(text[j])) j += 1;
    if (j == digits or !std.mem.startsWith(u8, text[j..], omission_close)) return null;
    j += omission_close.len;
    if (j == text.len) return j;
    return if (text[j] == '\n') j + 1 else null;
}

/// Where a segment of an excerpt was cut.
pub const Cut = struct {
    /// The segment starts right after an omission line: its first bytes may be
    /// the rest of a value whose head was omitted.
    at_start: bool = false,
    /// The segment ends at a cut: a value running up to its end may have lost
    /// its body.
    at_end: bool = false,
};

/// Every prefix a built-in value shape starts with (`sk-` covers `sk-ant-`).
const cut_prefixes = github_prefixes ++ aws_prefixes ++ slack_prefixes ++ [_][]const u8{ "sk-", "AIza", "eyJ" };

/// Where the value-shaped head that a cut at the end of `text` leaves starts:
/// the first built-in prefix inside the trailing run of token-body bytes (and
/// the dots of a JWT) that reaches the cut, or null. No minimum body and no word
/// start are required: past a cut nothing shows what the value would have been,
/// so its shape is assumed.
fn cutHeadStart(text: []const u8) ?usize {
    var t = text.len;
    while (t > 0 and (isTokenBody(text[t - 1]) or text[t - 1] == '.')) t -= 1;
    var p = t;
    while (p < text.len) : (p += 1) {
        for (cut_prefixes) |pfx| {
            if (std.mem.startsWith(u8, text[p..], pfx)) return p;
        }
    }
    return null;
}

/// A byte of an encoded secret: base64 (standard and URL-safe), padding, and
/// the dots of a JWT.
fn isSecretByte(c: u8) bool {
    return isTokenBody(c) or c == '+' or c == '/' or c == '=' or c == '.';
}

/// The minimum length of an unlabeled fragment after an omission line that is
/// redacted as the rest of a secret (`cutTailEnd`).
const cut_tail_min = 8;

/// Where the rest of a secret that starts `text` (a segment after an omission
/// line) ends, or null when nothing at its start can be one:
///
///   * a private-key PEM footer with no `-----BEGIN` before it: the header was
///     omitted, so every byte up to the footer is inside the key;
///   * otherwise a leading run of at least `cut_tail_min` encoded-secret bytes
///     holding a digit or an uppercase letter, glued to the omission line: the
///     tail of a token whose prefix was omitted.
fn cutTailEnd(text: []const u8) ?usize {
    if (std.mem.find(u8, text, pem_end)) |end_at| {
        if (std.mem.find(u8, text[0..end_at], pem_begin) == null) {
            const footer_start = end_at + pem_end.len;
            const footer = text[footer_start..@min(text.len, footer_start + pem_label_window)];
            const label_end = std.mem.find(u8, footer, pem_dashes) orelse (std.mem.findAny(u8, footer, "\r\n") orelse footer.len);
            if (std.mem.find(u8, footer[0..label_end], "KEY") != null) return pemFooterEnd(text);
        }
    }
    if (std.mem.startsWith(u8, text, pem_dashes)) return null;
    var end: usize = 0;
    var holds_digit_or_upper = false;
    while (end < text.len and isSecretByte(text[end])) : (end += 1) {
        if (isDigitOrUpper(text[end])) holds_digit_or_upper = true;
    }
    return if (end >= cut_tail_min and holds_digit_or_upper) end else null;
}

/// Redact an evidence excerpt that the report may have cut (see above): the
/// segments between omission lines are redacted like `redact` with their cuts
/// marked, and the omission lines are kept. `cap` is the excerpt bound; an
/// excerpt within 3 bytes of it (a cut backs off a split UTF-8 character) was
/// cut at its end.
pub fn redactExcerpt(arena: std.mem.Allocator, text: []const u8, patterns: []const []const u8, cap: usize) Error!Redacted {
    var out: std.ArrayList(u8) = .empty;
    const applied_flags = try arena.alloc(bool, patterns.len);
    @memset(applied_flags, false);
    var builtin_matched = false;
    var open_pem = false;
    var seg_start: usize = 0;
    var after_omission = false;
    var search: usize = 0;
    while (true) {
        var line: ?Span = null;
        while (std.mem.findPos(u8, text, search, omission_open)) |at| {
            if (omissionLineEnd(text, at)) |end| {
                line = .{ .start = at, .end = end };
                break;
            }
            search = at + 1;
        }
        const seg_end = if (line) |l| l.start else text.len;
        const cut: Cut = .{ .at_start = after_omission, .at_end = line != null or text.len + 3 >= cap };
        const r = try redactCut(arena, text[seg_start..seg_end], patterns, cut);
        try out.appendSlice(arena, r.text);
        for (r.applied) |a| {
            for (patterns, 0..) |p, pi| {
                if (a.ptr == p.ptr and a.len == p.len) applied_flags[pi] = true;
            }
        }
        builtin_matched = builtin_matched or r.builtin_matched;
        open_pem = r.open_pem;
        const l = line orelse break;
        try out.appendSlice(arena, text[l.start..l.end]);
        seg_start = l.end;
        search = l.end;
        after_omission = true;
    }
    var applied: std.ArrayList([]const u8) = .empty;
    for (patterns, 0..) |p, pi| {
        if (applied_flags[pi]) try applied.append(arena, p);
    }
    return .{
        .text = try out.toOwnedSlice(arena),
        .applied = try applied.toOwnedSlice(arena),
        .builtin_matched = builtin_matched,
        .open_pem = open_pem,
    };
}

/// `redact` for one segment of a cut excerpt (`redactExcerpt`).
fn redactCut(arena: std.mem.Allocator, text: []const u8, patterns: []const []const u8, cut: Cut) Error!Redacted {
    var compiled: std.ArrayList(Pattern) = .empty;
    for (patterns) |p| try compiled.append(arena, try compilePattern(arena, p));

    var applied_flags = try arena.alloc(bool, patterns.len);
    @memset(applied_flags, false);

    var out: std.ArrayList(u8) = .empty;
    var builtin_matched = false;
    var open_pem = false;
    var scan: Scan = .{};
    // The value span of the labeled assignment being scanned, if any. The key
    // and separator before it are still emitted byte by byte, so a built-in
    // shape inside them is redacted as usual.
    var pending: ?Span = null;
    // Every key run is analyzed once, at its first byte, so a long run with many
    // label matches stays linear.
    var analyzed_until: usize = 0;
    var i: usize = 0;
    // The rest of a secret whose head an omission line replaced.
    if (cut.at_start) {
        if (cutTailEnd(text)) |end| {
            try out.appendSlice(arena, marker);
            builtin_matched = true;
            i = end;
        }
    }
    // The head of a secret whose body the cut removed.
    const cut_head: ?usize = if (cut.at_end) cutHeadStart(text) else null;
    var last_marker_end: ?usize = if (i > 0) i else null;
    while (i < text.len) {
        if (cut_head) |head| {
            if (i >= head) {
                if (last_marker_end != i) try out.appendSlice(arena, marker);
                builtin_matched = true;
                break;
            }
        }
        if (pending) |span| {
            if (i >= span.end) {
                pending = null;
            } else if (i >= span.start) {
                try out.appendSlice(arena, marker);
                i = span.end;
                last_marker_end = i;
                pending = null;
                continue;
            }
        }
        if (compiled.items.len > 0 and i >= analyzed_until and isKeyByte(text[i])) {
            var key_end = i;
            while (key_end < text.len and isKeyByte(text[key_end])) key_end += 1;
            analyzed_until = key_end;
            const key = text[i..key_end];
            var labeled = false;
            for (compiled.items) |pat| {
                if (matchesInKey(pat, key)) {
                    labeled = true;
                    break;
                }
            }
            if (labeled) {
                if (assignedValue(text, i, key_end)) |span| {
                    pending = span;
                    for (compiled.items, 0..) |pat, pi| {
                        if (matchesInKey(pat, key)) applied_flags[pi] = true;
                    }
                }
            }
        }
        var pem_open_here = false;
        if (matchSecretValue(text, i, &scan, &pem_open_here)) |end| {
            if (end > i) {
                try out.appendSlice(arena, marker);
                i = end;
                last_marker_end = i;
                builtin_matched = true;
                if (pem_open_here) open_pem = true;
                continue;
            }
        }
        try out.append(arena, text[i]);
        i += 1;
    }

    var applied: std.ArrayList([]const u8) = .empty;
    for (patterns, 0..) |p, pi| {
        if (applied_flags[pi]) try applied.append(arena, p);
    }
    return .{
        .text = try out.toOwnedSlice(arena),
        .applied = try applied.toOwnedSlice(arena),
        .builtin_matched = builtin_matched,
        .open_pem = open_pem,
    };
}
