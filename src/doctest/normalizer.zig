// Layer: deterministic_core
//
// Pure, idempotent normalization of volatile doctest output before snapshot
// matching (docs/DOCTEST_ARCHITECTURE.md "Snapshot Strategy"). It rewrites
// absolute project paths, OS temp directories, generated workspace paths,
// run ids (`<run-id>`), panic thread ids, the test runner's seed, stack-frame
// addresses, ISO timestamps, durations, ANSI color, and line endings to stable
// placeholders, and strips trailing whitespace per line while preserving line
// order. Re-normalizing already-normalized text is a no-op.
const std = @import("std");

pub const Options = struct {
    /// Absolute project root replaced with `<project>`; ignored when empty.
    project_root: []const u8 = "",
    /// Absolute path of the case's generated workspace, replaced with
    /// `workspace_placeholder` BEFORE the project root (the workspace lives
    /// under it); ignored when empty.
    workspace_root: []const u8 = "",
    /// `<workspace>` for a Zig case; `<project>` for a CLI case, whose
    /// workspace is the copy of the project the command runs in.
    workspace_placeholder: []const u8 = "<workspace>",
};

const Match = struct { len: usize, repl: []const u8 };

/// Walk `s` and replace every span matched by `matchFn` with its replacement.
fn transform(arena: std.mem.Allocator, s: []const u8, matchFn: *const fn (s: []const u8, i: usize) ?Match) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        if (matchFn(s, i)) |m| {
            try out.appendSlice(arena, m.repl);
            i += m.len;
        } else {
            try out.append(arena, s[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(arena);
}

pub fn normalize(arena: std.mem.Allocator, input: []const u8, opts: Options) std.mem.Allocator.Error![]const u8 {
    var s = try transform(arena, input, matchLineEnding);
    s = try transform(arena, s, matchAnsi);
    if (opts.workspace_root.len > 0) s = try replaceAll(arena, s, opts.workspace_root, opts.workspace_placeholder);
    if (opts.project_root.len > 0) s = try replaceAll(arena, s, opts.project_root, "<project>");
    s = try transform(arena, s, matchTempDir);
    s = try transform(arena, s, matchWorkspace);
    s = try transform(arena, s, matchRunId);
    s = try transform(arena, s, matchPanicThread);
    s = try transform(arena, s, matchSeed);
    s = try transform(arena, s, matchFrameAddress);
    s = try transform(arena, s, matchTimestamp);
    s = try transform(arena, s, matchDuration);
    s = try stripTrailingWhitespace(arena, s);
    return s;
}

fn replaceAll(arena: std.mem.Allocator, s: []const u8, needle: []const u8, repl: []const u8) std.mem.Allocator.Error![]const u8 {
    if (needle.len == 0) return s;
    const size = std.mem.replacementSize(u8, s, needle, repl);
    const out = try arena.alloc(u8, size);
    _ = std.mem.replace(u8, s, needle, repl, out);
    return out;
}

fn matchLineEnding(s: []const u8, i: usize) ?Match {
    if (s[i] == '\r') {
        if (i + 1 < s.len and s[i + 1] == '\n') return .{ .len = 2, .repl = "\n" };
        return .{ .len = 1, .repl = "\n" };
    }
    return null;
}

fn matchAnsi(s: []const u8, i: usize) ?Match {
    // CSI sequence: ESC '[' ... final byte in '@'..'~'.
    if (s[i] != 0x1b or i + 1 >= s.len or s[i + 1] != '[') return null;
    var j = i + 2;
    while (j < s.len) : (j += 1) {
        if (s[j] >= '@' and s[j] <= '~') return .{ .len = j - i + 1, .repl = "" };
    }
    return null;
}

fn isPathChar(c: u8) bool {
    return switch (c) {
        // `:` is excluded so a temp-dir match stops before a trailing
        // `:line:column` compiler-diagnostic reference (e.g.
        // `/var/folders/.../foo.zig:5:9: error`). Previously `:` was treated as
        // a path char, so the whole `...foo.zig:5:9:` was collapsed to `<tmp>`,
        // destroying the line/column info diagnostic matching needs. The temp-dir
        // prefixes are Unix-only (no drive-letter `:`), so excluding `:` is safe.
        ' ', '\t', '\n', '\r', '"', '\'', '`', ')', ']', '}', ',', ';', ':' => false,
        else => true,
    };
}

/// True when `s[i]` starts a path rather than continuing one. A temp-directory
/// prefix only counts at the START of an absolute path: `src/tmp/a.zig`,
/// `<project>/tmp/a.zig` and `./tmp/a.zig` name project directories that merely
/// contain a `tmp` component.
fn atPathStart(s: []const u8, i: usize) bool {
    if (i == 0) return true;
    const prev = s[i - 1];
    if (isAlnum(prev)) return false;
    return switch (prev) {
        '/', '.', '_', '-', '~', '>' => false,
        else => true,
    };
}

fn matchTempDir(s: []const u8, i: usize) ?Match {
    if (s[i] != '/' or !atPathStart(s, i)) return null;
    const prefixes = [_][]const u8{ "/private/var/folders/", "/var/folders/", "/tmp/" };
    for (prefixes) |p| {
        if (std.mem.startsWith(u8, s[i..], p)) {
            var j = i + p.len;
            while (j < s.len and isPathChar(s[j])) j += 1;
            return .{ .len = j - i, .repl = "<tmp>" };
        }
    }
    return null;
}

fn isAlnum(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}

fn isLowerHex(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
}

fn isIdentChar(c: u8) bool {
    return isAlnum(c) or c == '_';
}

/// A generated doctest workspace path. Workspaces live at
/// `.zig-cache/zentinel/doctest/<run_id>/<name>`; the whole run-and-name tail
/// is volatile and collapses to one `<workspace>` placeholder. A path with no
/// run-id component (`.../doctest/<name>`) collapses the same way.
fn matchWorkspace(s: []const u8, i: usize) ?Match {
    const prefix = ".zig-cache/zentinel/doctest/";
    if (!std.mem.startsWith(u8, s[i..], prefix)) return null;
    const start = i + prefix.len;
    var j = start;
    while (j < s.len and isIdentChar(s[j])) j += 1;
    if (j == start) return null;
    if (std.mem.startsWith(u8, s[start..j], doctest_run_prefix) and j + 1 < s.len and s[j] == '/' and isAlnum(s[j + 1])) {
        j += 1;
        while (j < s.len and isAlnum(s[j])) j += 1;
    }
    return .{ .len = j - i, .repl = ".zig-cache/zentinel/doctest/<workspace>" };
}

const doctest_run_prefix = "doctest_run_";
const mutation_run_prefix = "run_";
const nonce_len = 16;

/// Length of a `_<16 lowercase hex>` nonce suffix at `s[j..]` that ends at an
/// identifier boundary, or 0.
fn nonceSuffix(s: []const u8, j: usize) usize {
    if (j + 1 + nonce_len > s.len or s[j] != '_') return 0;
    for (s[j + 1 .. j + 1 + nonce_len]) |c| {
        if (!isLowerHex(c)) return 0;
    }
    const end = j + 1 + nonce_len;
    if (end < s.len and isIdentChar(s[end])) return 0;
    return 1 + nonce_len;
}

/// Run ids are `<prefix>_<hex ms timestamp>_<16 hex nonce>` (root.zig
/// `runIdWithNonce`): `doctest_run_...` for a doctest run, `run_...` for a
/// mutation run. The whole id, nonce included, becomes `<run-id>`. A
/// `doctest_run_` id is also accepted without a nonce (the form older reports
/// and the spec examples use). The bare `run_` prefix is only an id in the full
/// timestamp-plus-nonce shape, so identifiers such as `run_tests` are untouched.
fn matchRunId(s: []const u8, i: usize) ?Match {
    if (i > 0 and isIdentChar(s[i - 1])) return null;
    if (std.mem.startsWith(u8, s[i..], doctest_run_prefix)) {
        const start = i + doctest_run_prefix.len;
        var j = start;
        while (j < s.len and isAlnum(s[j])) j += 1;
        if (j == start) return null;
        j += nonceSuffix(s, j);
        return .{ .len = j - i, .repl = "<run-id>" };
    }
    if (std.mem.startsWith(u8, s[i..], mutation_run_prefix)) {
        const start = i + mutation_run_prefix.len;
        var j = start;
        while (j < s.len and isLowerHex(s[j])) j += 1;
        if (j == start) return null;
        const nonce = nonceSuffix(s, j);
        if (nonce == 0) return null;
        return .{ .len = j + nonce - i, .repl = "<run-id>" };
    }
    return null;
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isHex(c: u8) bool {
    return isDigit(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}

/// The panic header `thread <id> panic:`: the id is an OS thread id, a
/// different number on every run. Matches the form mutation evidence masks
/// (report.normalizeExcerpt).
fn matchPanicThread(s: []const u8, i: usize) ?Match {
    const lead = "thread ";
    if (i > 0 and isIdentChar(s[i - 1])) return null;
    if (!std.mem.startsWith(u8, s[i..], lead)) return null;
    var j = i + lead.len;
    while (j < s.len and isDigit(s[j])) j += 1;
    if (j == i + lead.len) return null;
    if (!std.mem.startsWith(u8, s[j..], " panic:")) return null;
    return .{ .len = j - i, .repl = "thread <tid>" };
}

/// The Zig test runner's `--seed=0x<hex>`, which it picks at random on every
/// run and prints when a test fails or crashes.
fn matchSeed(s: []const u8, i: usize) ?Match {
    const lead = "--seed=0x";
    if (!std.mem.startsWith(u8, s[i..], lead)) return null;
    var j = i + lead.len;
    while (j < s.len and isHex(s[j])) j += 1;
    if (j == i + lead.len) return null;
    if (j < s.len and isIdentChar(s[j])) return null;
    return .{ .len = j - i, .repl = "--seed=<seed>" };
}

/// A stack-trace frame address, `: 0x<hex> in <function>`: it depends on how
/// the binary was linked and loaded. Only this frame shape is rewritten, so a
/// hex value a program prints is left alone.
fn matchFrameAddress(s: []const u8, i: usize) ?Match {
    const lead = ": 0x";
    if (!std.mem.startsWith(u8, s[i..], lead)) return null;
    var j = i + lead.len;
    while (j < s.len and isHex(s[j])) j += 1;
    if (j == i + lead.len) return null;
    if (!std.mem.startsWith(u8, s[j..], " in ")) return null;
    return .{ .len = j - i, .repl = ": 0x<addr>" };
}

fn matchTimestamp(s: []const u8, i: usize) ?Match {
    // YYYY-MM-DDTHH:MM:SS with optional fractional seconds and zone.
    if (i + 19 > s.len) return null;
    const t = s[i..];
    if (!(isDigit(t[0]) and isDigit(t[1]) and isDigit(t[2]) and isDigit(t[3]) and
        t[4] == '-' and isDigit(t[5]) and isDigit(t[6]) and t[7] == '-' and
        isDigit(t[8]) and isDigit(t[9]) and t[10] == 'T' and
        isDigit(t[11]) and isDigit(t[12]) and t[13] == ':' and
        isDigit(t[14]) and isDigit(t[15]) and t[16] == ':' and
        isDigit(t[17]) and isDigit(t[18]))) return null;
    var j: usize = 19;
    if (j < t.len and t[j] == '.') {
        j += 1;
        while (j < t.len and isDigit(t[j])) j += 1;
    }
    if (j < t.len and t[j] == 'Z') {
        j += 1;
    } else if (j < t.len and (t[j] == '+' or t[j] == '-')) {
        var k = j + 1;
        while (k < t.len and (isDigit(t[k]) or t[k] == ':')) k += 1;
        j = k;
    }
    return .{ .len = j, .repl = "<timestamp>" };
}

fn matchDuration(s: []const u8, i: usize) ?Match {
    // A number (optionally fractional) immediately followed by a time unit, at a
    // non-alphanumeric left boundary and a non-letter right boundary.
    if (i > 0 and isIdentChar(s[i - 1])) return null;
    if (!isDigit(s[i])) return null;
    var j = i;
    while (j < s.len and isDigit(s[j])) j += 1;
    if (j < s.len and s[j] == '.') {
        j += 1;
        while (j < s.len and isDigit(s[j])) j += 1;
    }
    const units = [_][]const u8{ "ms", "us", "ns", "s" };
    for (units) |u| {
        if (std.mem.startsWith(u8, s[j..], u)) {
            const after = j + u.len;
            if (after < s.len and ((s[after] >= 'a' and s[after] <= 'z') or (s[after] >= 'A' and s[after] <= 'Z'))) continue;
            return .{ .len = after - i, .repl = "<duration>" };
        }
    }
    return null;
}

fn stripTrailingWhitespace(arena: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, s, '\n');
    var first = true;
    while (it.next()) |line| {
        if (!first) try out.append(arena, '\n');
        first = false;
        const trimmed = std.mem.trimEnd(u8, line, " \t");
        try out.appendSlice(arena, trimmed);
    }
    return out.toOwnedSlice(arena);
}
