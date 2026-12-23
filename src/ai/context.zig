// Layer: deterministic_core
//
// AI context construction and validation (docs/AI_CONTEXT_SCHEMA.md,
// schemas/ai.context.v1.schema.json). The context is the only payload a provider
// sees; it is built deterministically from the report model with privacy
// redaction and bounded source/evidence excerpts, and it carries no field the
// deterministic core derives in a way a provider could write back. This module
// owns the typed context model (serialized in canonical order for stable prompt
// snapshots), a UTF-8-safe excerpt cap applied before schema validation, the
// redact-then-cap helper that fails closed, and a structural validator that
// enforces the nested object shapes the schema requires.
const std = @import("std");
const redaction = @import("redaction.zig");
const report = @import("../report.zig");

/// Primary excerpt bound: stdout/stderr excerpts are capped to this many UTF-8
/// bytes on a safe character boundary before validation; the schema `maxLength`
/// is a secondary structural guard.
pub const excerpt_limit: usize = 4096;

/// Bound on every other string in a context (a diff or snippet line, a command
/// line, an argv element, a test name, an equivalent risk): a longer value is
/// cut at this many UTF-8 bytes once it is redacted, so redaction always sees
/// the whole value. The gate rejects any string over it (`text_too_long`).
pub const text_limit: usize = 4096;

/// Bound on every array in a context (diff lines, commands, argv, snippet lines,
/// selected tests, equivalent risks, review survivors): a builder keeps the
/// first `list_limit` items in their canonical order. The gate rejects any
/// longer array (`list_too_long`).
pub const list_limit: usize = 256;

// --- Typed context model (canonical field order) ---------------------------

pub const Span = struct {
    byte_start: u64,
    byte_end: u64,
    line_start: u32,
    column_start: u32,
    line_end: u32,
    column_end: u32,
};

pub const Evidence = struct {
    stdout_excerpt: []const u8,
    stderr_excerpt: []const u8,
    failure_summary: []const u8,
};

pub const CommandEvidence = struct {
    original: []const u8,
    argv: []const []const u8,
    cwd: []const u8,
    environment_policy: []const u8 = "minimal",
    shell: bool = false,
};

pub const CommandResult = struct {
    command: CommandEvidence,
    phase: []const u8 = "mutant",
    status: []const u8,
    exit_code: ?i64,
    timed_out: bool,
    failure_kind: []const u8,
    duration_ms_normalized: []const u8 = "<duration>",
    evidence: Evidence,
    skip_reason: ?[]const u8,
};

pub const MutantCtx = struct {
    id: []const u8,
    display_id: u32,
    backend: []const u8,
    backend_stability: []const u8,
    operator: []const u8,
    operator_stability: []const u8,
    file: []const u8,
    span: Span,
    original: []const u8,
    replacement: []const u8,
    diff: []const []const u8,
    expected_compile: []const u8,
};

pub const ResultCtx = struct {
    status: []const u8,
    mode: []const u8,
    commands: []const CommandResult,
    phase: []const u8 = "mutant",
    duration_ms_normalized: []const u8 = "<duration>",
    evidence: Evidence,
    skip_reason: ?[]const u8,
};

pub const SourceSymbol = struct {
    kind: []const u8,
    name: []const u8,
    line: u32,
};

pub const SourceContext = struct {
    policy: []const u8,
    language: []const u8 = "zig",
    before_lines: u32,
    after_lines: u32,
    snippet: []const []const u8,
    symbols: []const SourceSymbol,
};

pub const SelectedTest = struct {
    name: []const u8,
    file: []const u8,
    line: u32,
};

pub const TestContext = struct {
    selection_reason: []const u8,
    selected_tests: []const SelectedTest,
    baseline_status: []const u8,
    same_file_tests_excluded_from_mutation: bool,
};

pub const Operator = struct {
    name: []const u8,
    category: []const u8,
    equivalent_risks: []const []const u8,
    suggested_test_focus: []const []const u8,
};

pub const Privacy = struct {
    redactions_applied: []const []const u8,
    source_context_policy: []const u8,
    remote_allowed: bool,
};

pub const Project = struct {
    name: []const u8,
    root_label: []const u8,
    zig_version: []const u8,
    zentinel_version: []const u8,
};

/// One mutant as a `review_tests` context lists it: enough to cluster
/// survivors (where, which operator, what changed, which tests ran) without
/// the full evidence the anchor `mutant`/`result` carry.
pub const ReviewMutant = struct {
    id: []const u8,
    display_id: u32,
    file: []const u8,
    line: u32,
    operator: []const u8,
    category: []const u8,
    original: []const u8,
    replacement: []const u8,
    selection_reason: []const u8,
    selected_test_count: u32,
    equivalent_risks: []const []const u8,
};

/// The report-wide part of a `review_tests` context: every survivor (up to
/// `list_limit`, in report order) and, for comparison, a killed mutant of each
/// operator that has a survivor. The counts cover the whole report, so a
/// capped list still says how many it left out.
pub const Review = struct {
    mutant_count: u32,
    survivor_count: u32,
    killed_count: u32,
    survivors: []const ReviewMutant,
    killed_examples: []const ReviewMutant,
};

pub const Context = struct {
    schema_version: []const u8 = "zentinel.ai.context.v1",
    flow: []const u8,
    created_by: []const u8 = "zentinel",
    provider_mode: []const u8,
    privacy: Privacy,
    project: Project,
    mutant: MutantCtx,
    result: ResultCtx,
    source_context: SourceContext,
    test_context: TestContext,
    operator: Operator,
    /// Present exactly in a `review_tests` context; omitted (not `null`) in
    /// every other flow.
    review: ?Review = null,

    /// Canonical field order, with `review` left out when it is null.
    pub fn jsonStringify(self: Context, jws: anytype) !void {
        try jws.beginObject();
        inline for (@typeInfo(Context).@"struct".field_names) |name| {
            const v = @field(self, name);
            if (comptime std.mem.eql(u8, name, "review")) {
                if (v) |r| {
                    try jws.objectField(name);
                    try jws.write(r);
                }
            } else {
                try jws.objectField(name);
                try jws.write(v);
            }
        }
        try jws.endObject();
    }
};

/// Deterministic pretty-printed JSON for a context, in canonical field order.
pub fn toJson(arena: std.mem.Allocator, ctx: Context) std.mem.Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(arena, ctx, .{ .whitespace = .indent_2 });
}

// --- Excerpt bounding + redaction integration ------------------------------

/// Cap `text` to at most `max_bytes` UTF-8 bytes on a character boundary, so an
/// excerpt is never truncated mid-codepoint before schema validation.
pub fn capExcerpt(arena: std.mem.Allocator, text: []const u8, max_bytes: usize) std.mem.Allocator.Error![]const u8 {
    if (text.len <= max_bytes) return arena.dupe(u8, text);
    var end = max_bytes;
    // Back up off any UTF-8 continuation byte (0b10xxxxxx) so we cut on a
    // codepoint boundary.
    while (end > 0 and (text[end] & 0xC0) == 0x80) end -= 1;
    // The excerpt is capped after redaction, and a marker can be longer than
    // the bytes it replaced (`sk-` becomes `[REDACTED]`): never leave half a
    // marker at the end.
    for ([_][]const u8{ redaction.marker, redaction.path_marker }) |m| {
        var at = end -| (m.len - 1);
        while (at < end) : (at += 1) {
            if (std.mem.startsWith(u8, text[at..], m)) {
                end = at;
                break;
            }
        }
    }
    return arena.dupe(u8, text[0..end]);
}

/// Redact then cap one evidence excerpt. Fails closed: if redaction cannot be
/// applied the whole AI flow must abort rather than risk leaking a secret.
pub fn redactAndCap(arena: std.mem.Allocator, text: []const u8, patterns: []const []const u8, max_bytes: usize) redaction.Error![]const u8 {
    const r = try redaction.redactExcerpt(arena, text, patterns, max_bytes);
    const np = try redaction.normalizeAbsolutePaths(arena, r.text);
    return capExcerpt(arena, np.text, max_bytes);
}

/// Synthetic `redactions_applied` labels for redaction kinds that are not
/// configured patterns (docs/AI_CONTEXT_SCHEMA.md). `absolute_path` marks an
/// absolute path normalized to `<path>`; `secret_value` marks a built-in
/// secret-VALUE shape scrubbed (GitHub/AWS/Anthropic/JWT/PEM).
pub const label_absolute_path = "absolute_path";
pub const label_secret_value = "secret_value";

/// Accumulates the redaction labels actually applied across every context field,
/// deduplicated in first-seen order, so `privacy.redactions_applied` is truthful:
/// non-empty exactly when at least one redaction occurred.
pub const RedactionLog = struct {
    arena: std.mem.Allocator,
    labels: std.ArrayList([]const u8) = .empty,
    /// Every value a rule redacted, collected by the first pass of a context
    /// build (`collecting`).
    found: std.ArrayList(redaction.KnownValue) = .empty,
    /// The values the first pass collected: the second pass redacts each of them
    /// wherever it appears, in every field (`withKnown`).
    known: ?*const redaction.KnownSet = null,

    pub fn init(arena: std.mem.Allocator) RedactionLog {
        return .{ .arena = arena };
    }

    /// A log for the second pass of a context build, or for an answer that
    /// echoes report fields: every occurrence of a value in `known` is redacted.
    pub fn withKnown(arena: std.mem.Allocator, known: ?*const redaction.KnownSet) RedactionLog {
        return .{ .arena = arena, .known = known };
    }

    /// The values this log's fields redacted, ready for the second pass.
    pub fn knownSet(self: RedactionLog) std.mem.Allocator.Error!*const redaction.KnownSet {
        const set = try self.arena.create(redaction.KnownSet);
        set.* = try redaction.KnownSet.build(self.arena, self.found.items);
        return set;
    }

    fn has(self: RedactionLog, label: []const u8) bool {
        for (self.labels.items) |l| {
            if (std.mem.eql(u8, l, label)) return true;
        }
        return false;
    }

    pub fn add(self: *RedactionLog, label: []const u8) std.mem.Allocator.Error!void {
        if (!self.has(label)) try self.labels.append(self.arena, label);
    }

    pub fn applied(self: RedactionLog) []const []const u8 {
        return self.labels.items;
    }
};

const FieldResult = struct { text: []const u8, open_pem: bool };

/// The one redaction pass every context field goes through: scrub secret values
/// (configured labels + built-in shapes), then normalize absolute paths, recording
/// each redaction kind applied into `log`. Secrets go first so the text the path
/// pass sees is the text the validator re-checks (`validate` rejects any
/// absolute path that survives), and so a path-shaped secret value is hidden
/// whichever rule reaches it. Fails closed like `redact`.
fn redactLogged(arena: std.mem.Allocator, text: []const u8, patterns: []const []const u8, log: *RedactionLog, mode: redaction.PathMode) redaction.Error!FieldResult {
    return logRedacted(arena, try redaction.redact(arena, text, patterns), log, mode);
}

fn logRedacted(arena: std.mem.Allocator, r: redaction.Redacted, log: *RedactionLog, mode: redaction.PathMode) redaction.Error!FieldResult {
    var text = r.text;
    try log.found.appendSlice(log.arena, r.values);
    // A value redacted in any field is redacted here too, wherever it stands.
    if (log.known) |known| {
        const k = try known.apply(arena, text);
        text = k.text;
        for (k.matched) |v| try log.add(v.pattern orelse label_secret_value);
    }
    const np = try redaction.normalizeAbsolutePathsMode(arena, text, mode);
    if (np.changed) try log.add(label_absolute_path);
    for (r.applied) |p| try log.add(p);
    if (r.builtin_matched) try log.add(label_secret_value);
    return .{ .text = np.text, .open_pem = r.open_pem };
}

/// Redact a free-text context field (source, a diff line, a command line, a
/// message): normalize absolute paths to `<path>` and scrub secret-looking
/// tokens, recording every redaction kind applied into `log`. Fails closed like
/// `redact`. Used for the source, diff, and text fields that previously passed
/// through verbatim (audit F-4).
pub fn redactField(arena: std.mem.Allocator, text: []const u8, patterns: []const []const u8, log: *RedactionLog) redaction.Error![]const u8 {
    return (try redactLogged(arena, text, patterns, log, .text)).text;
}

/// Redact a context field that holds ONE value -- a file path, `cwd`, a single
/// argv element. An absolute path inside it runs to the end of the value, so a
/// directory name with a space, a single-segment root (`/workspace`) and an
/// option-glued path (`-I/abs/include`) are all normalized whole.
pub fn redactTokenField(arena: std.mem.Allocator, text: []const u8, patterns: []const []const u8, log: *RedactionLog) redaction.Error![]const u8 {
    return (try redactLogged(arena, text, patterns, log, .token)).text;
}

/// Redact an argv array: each element as one value (`redactTokenField`), and
/// the element after a flag whose name contains a configured label
/// (`--token`, `--api-key`) whole, since it is that flag's value. A value that
/// is itself a flag is not one.
pub fn redactArgv(arena: std.mem.Allocator, argv: []const []const u8, patterns: []const []const u8, log: *RedactionLog) redaction.Error![]const []const u8 {
    const out = try arena.alloc([]const u8, argv.len);
    var label: ?[]const u8 = null;
    for (argv, 0..) |arg, i| {
        if (label) |l| {
            if (arg.len > 0 and arg[0] != '-') {
                out[i] = redaction.marker;
                try log.add(l);
                try log.found.append(log.arena, .{ .text = arg, .pattern = l });
                label = null;
                continue;
            }
        }
        out[i] = try redactTokenField(arena, arg, patterns, log);
        label = try redaction.flagLabel(arena, arg, patterns);
    }
    return out;
}

/// Redact every line of a string array (e.g. a `diff` or `mutated_diff`) through
/// `redactField`, accumulating into `log`. The lines are one text split at line
/// breaks, so a private-key PEM block opened on one line stays open on the next:
/// every following line is redacted whole until one carries the `-----END`
/// footer. Redacting each line in isolation would leave the key body verbatim.
pub fn redactStrArray(arena: std.mem.Allocator, lines: []const []const u8, patterns: []const []const u8, log: *RedactionLog) redaction.Error![]const []const u8 {
    const out = try arena.alloc([]const u8, lines.len);
    var in_pem = false;
    for (lines, 0..) |line, i| {
        if (in_pem) {
            try log.add(label_secret_value);
            const footer_end = redaction.pemFooterEnd(line) orelse {
                out[i] = redaction.marker;
                continue;
            };
            const rest = try redactLogged(arena, line[footer_end..], patterns, log, .text);
            out[i] = try std.mem.concat(arena, u8, &.{ redaction.marker, rest.text });
            in_pem = rest.open_pem;
            continue;
        }
        const r = try redactLogged(arena, line, patterns, log, .text);
        out[i] = r.text;
        in_pem = r.open_pem;
    }
    return out;
}

/// Cut `text` to `text_limit` bytes (`capExcerpt`).
pub fn capText(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    if (text.len <= text_limit) return text;
    return capExcerpt(arena, text, text_limit);
}

/// `redactField`, then `capText`: redaction sees the whole value, so the cut
/// cannot split a secret.
pub fn redactCapField(arena: std.mem.Allocator, text: []const u8, patterns: []const []const u8, log: *RedactionLog) redaction.Error![]const u8 {
    return capText(arena, try redactField(arena, text, patterns, log));
}

/// `redactTokenField`, then `capText`.
pub fn redactCapToken(arena: std.mem.Allocator, text: []const u8, patterns: []const []const u8, log: *RedactionLog) redaction.Error![]const u8 {
    return capText(arena, try redactTokenField(arena, text, patterns, log));
}

/// `redactStrArray` over at most `list_limit` lines, then `capText` on each.
pub fn redactCapLines(arena: std.mem.Allocator, lines: []const []const u8, patterns: []const []const u8, log: *RedactionLog) redaction.Error![]const []const u8 {
    const redacted = try redactStrArray(arena, lines[0..@min(lines.len, list_limit)], patterns, log);
    const out = try arena.alloc([]const u8, redacted.len);
    for (redacted, out) |line, *o| o.* = try capText(arena, line);
    return out;
}

/// The lines of `source[start..end]` as a source snippet shows them (split at
/// `\n`, a trailing `\r` dropped, at most `list_limit`), redacted with the whole
/// `source` in view: a value whose key is on the line before it, or a private
/// key whose header is further up, is recognized wherever the snippet starts.
/// Each line a secret touches keeps its own marker. Only what the snippet shows
/// is recorded in `log`. Invalid UTF-8 becomes U+FFFD, as in the reports: a
/// context string must be valid text. Then `capText` on each line.
pub fn redactCapSource(arena: std.mem.Allocator, source: []const u8, start: usize, end: usize, patterns: []const []const u8, log: *RedactionLog) redaction.Error![]const []const u8 {
    const spans = try redaction.replacedSpans(arena, source, patterns);
    var next: usize = 0;
    var lines: std.ArrayList([]const u8) = .empty;
    var line_start = start;
    while (lines.items.len < list_limit) {
        const line_break = std.mem.findScalarPos(u8, source[0..end], line_start, '\n') orelse end;
        const line_end = if (line_break > line_start and source[line_break - 1] == '\r') line_break - 1 else line_break;
        var out: std.ArrayList(u8) = .empty;
        var values: std.ArrayList(redaction.KnownValue) = .empty;
        var at = line_start;
        while (next < spans.len and spans[next].end <= line_start) next += 1;
        var k = next;
        while (k < spans.len and spans[k].start < line_end) : (k += 1) {
            const span = spans[k];
            if (span.start > at) try out.appendSlice(arena, source[at..span.start]);
            try out.appendSlice(arena, redaction.marker);
            at = @min(span.end, line_end);
            const pattern: ?[]const u8 = if (span.applied.len > 0) span.applied[0] else null;
            if (span.is_value) try values.append(arena, .{ .text = try report.sanitizeUtf8(arena, source[span.start..span.end]), .pattern = pattern });
            for (span.applied) |label| try log.add(label);
            if (span.applied.len == 0) try log.add(label_secret_value);
        }
        try out.appendSlice(arena, source[at..line_end]);
        const line = try logRedacted(arena, .{
            .text = try report.sanitizeUtf8(arena, out.items),
            .applied = &.{},
            .builtin_matched = false,
            .open_pem = false,
            .values = values.items,
        }, log, .text);
        try lines.append(arena, try capText(arena, line.text));
        if (line_break == end) break;
        line_start = line_break + 1;
    }
    return lines.items;
}

/// Redact + cap one evidence excerpt while recording the redactions into `log`,
/// so evidence-sourced secrets are reflected in `redactions_applied` too. The
/// report may already have cut the excerpt (at the `max_bytes` cap, or around
/// an omission line); `redaction.redactExcerpt` treats each cut as the end of a
/// value, so a secret the cut split does not leak its head or its tail.
pub fn redactAndCapLogged(arena: std.mem.Allocator, text: []const u8, patterns: []const []const u8, max_bytes: usize, log: *RedactionLog) redaction.Error![]const u8 {
    const r = try logRedacted(arena, try redaction.redactExcerpt(arena, text, patterns, max_bytes), log, .text);
    return capExcerpt(arena, r.text, max_bytes);
}

// --- Structural validation (schema-subset, JSON level) ---------------------

pub const Violation = enum {
    ok,
    not_object,
    missing_field,
    bad_enum,
    bad_argv0,
    bad_environment_policy,
    bad_shell,
    skip_reason_rule,
    excerpt_too_long,
    legacy_command_shape,
    /// A schema pattern/minimum constraint failed (e.g. `mutant.id` not matching
    /// `^m_[A-Za-z0-9]+$`, `display_id < 1`, or a `minLength: 1` field empty).
    /// The in-process gate enforces these so an untrusted `--input-report`
    /// cannot produce a context that passes locally but is invalid against the
    /// published schema.
    bad_constraint,
    /// A string still holds an absolute path after redaction. Every context
    /// field is path-normalized while it is built, so this is the fail-closed
    /// backstop: a field that skipped normalization, or a path shape the
    /// normalizer missed, stops the flow instead of reaching a provider.
    absolute_path,
    /// A string is longer than `text_limit` bytes.
    text_too_long,
    /// An array has more than `list_limit` items.
    list_too_long,
    /// A `review_tests` context without its `review` part, or another flow
    /// with one.
    review_rule,
};

fn asObject(v: std.json.Value) ?std.json.ObjectMap {
    return switch (v) {
        .object => |o| o,
        else => null,
    };
}
fn asString(v: std.json.Value) ?[]const u8 {
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}
fn fieldStr(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    return if (obj.get(key)) |v| asString(v) else null;
}
fn inSet(needle: []const u8, set: []const []const u8) bool {
    for (set) |s| {
        if (std.mem.eql(u8, needle, s)) return true;
    }
    return false;
}
fn enumOk(obj: std.json.ObjectMap, key: []const u8, set: []const []const u8) bool {
    const s = fieldStr(obj, key) orelse return false;
    return inSet(s, set);
}
fn requireAll(obj: std.json.ObjectMap, keys: []const []const u8) bool {
    for (keys) |k| {
        if (obj.get(k) == null) return false;
    }
    return true;
}

/// True if `obj[key]` is a string with length >= `min` (schema `minLength`).
fn minLengthOk(obj: std.json.ObjectMap, key: []const u8, min: usize) bool {
    const s = fieldStr(obj, key) orelse return false;
    return s.len >= min;
}

/// True if `obj[key]` is an integer >= `min` (schema `minimum`).
fn intAtLeast(obj: std.json.ObjectMap, key: []const u8, min: i64) bool {
    const v = obj.get(key) orelse return false;
    return switch (v) {
        .integer => |n| n >= min,
        else => false,
    };
}

/// True for a durable mutant id as the context schema defines it:
/// `^m_[A-Za-z0-9]+$`. A redaction placeholder is NOT an id: an id that needed
/// redacting is not a real id, so the context is rejected rather than sent with
/// a value the published schema forbids.
pub fn isMutantId(id: []const u8) bool {
    if (id.len < 3 or !std.mem.startsWith(u8, id, "m_")) return false;
    for (id[2..]) |c| {
        if (!std.ascii.isAlphanumeric(c)) return false;
    }
    return true;
}

/// True when any string anywhere inside `value` still holds an absolute path
/// (`redaction.containsAbsolutePath`, free-text rules). Object keys are schema
/// names, not data, and are not inspected.
pub fn holdsAbsolutePath(value: std.json.Value) bool {
    return switch (value) {
        .string => |s| redaction.containsAbsolutePath(s, .text),
        .array => |arr| for (arr.items) |item| {
            if (holdsAbsolutePath(item)) break true;
        } else false,
        .object => |obj| for (obj.values()) |item| {
            if (holdsAbsolutePath(item)) break true;
        } else false,
        else => false,
    };
}

/// The first bound `value` breaks: a string longer than `text_limit` bytes or an
/// array of more than `list_limit` items, anywhere inside it.
pub fn boundViolation(value: std.json.Value) Violation {
    switch (value) {
        .string => |s| if (s.len > text_limit) return .text_too_long,
        .array => |arr| {
            if (arr.items.len > list_limit) return .list_too_long;
            for (arr.items) |item| {
                const v = boundViolation(item);
                if (v != .ok) return v;
            }
        },
        .object => |obj| for (obj.values()) |item| {
            const v = boundViolation(item);
            if (v != .ok) return v;
        },
        else => {},
    }
    return .ok;
}

fn arrayItems(v: ?std.json.Value) ?[]std.json.Value {
    return switch (v orelse return null) {
        .array => |arr| arr.items,
        else => null,
    };
}

fn allStrings(v: ?std.json.Value) bool {
    const items = arrayItems(v) orelse return false;
    for (items) |item| if (asString(item) == null) return false;
    return true;
}

/// A `test_context.selected_tests` entry: a non-empty file, a name (empty for
/// an anonymous `test { }`), and a line of at least 1.
fn validateSelectedTest(v: std.json.Value) Violation {
    const t = asObject(v) orelse return .not_object;
    if (!requireAll(t, &.{ "name", "file", "line" })) return .missing_field;
    if (fieldStr(t, "name") == null) return .missing_field;
    if (!minLengthOk(t, "file", 1) or !intAtLeast(t, "line", 1)) return .bad_constraint;
    if (tokenHoldsAbsolutePath(t, "file")) return .absolute_path;
    return .ok;
}

fn validateReviewMutant(v: std.json.Value) Violation {
    const m = asObject(v) orelse return .not_object;
    if (!requireAll(m, &.{ "id", "display_id", "file", "line", "operator", "category", "original", "replacement", "selection_reason", "selected_test_count", "equivalent_risks" })) return .missing_field;
    if (!isMutantId(fieldStr(m, "id") orelse return .bad_constraint)) return .bad_constraint;
    if (!intAtLeast(m, "display_id", 1) or !intAtLeast(m, "line", 1) or !intAtLeast(m, "selected_test_count", 0)) return .bad_constraint;
    inline for (.{ "file", "operator", "category", "selection_reason" }) |k| {
        if (!minLengthOk(m, k, 1)) return .bad_constraint;
    }
    if (fieldStr(m, "original") == null or fieldStr(m, "replacement") == null) return .missing_field;
    if (tokenHoldsAbsolutePath(m, "file")) return .absolute_path;
    if (!allStrings(m.get("equivalent_risks"))) return .missing_field;
    return .ok;
}

fn validateReview(v: std.json.Value) Violation {
    const r = asObject(v) orelse return .not_object;
    if (!requireAll(r, &.{ "mutant_count", "survivor_count", "killed_count", "survivors", "killed_examples" })) return .missing_field;
    inline for (.{ "mutant_count", "survivor_count", "killed_count" }) |k| {
        if (!intAtLeast(r, k, 0)) return .bad_constraint;
    }
    inline for (.{ "survivors", "killed_examples" }) |k| {
        const items = arrayItems(r.get(k)) orelse return .missing_field;
        for (items) |item| {
            const rv = validateReviewMutant(item);
            if (rv != .ok) return rv;
        }
    }
    return .ok;
}

/// True when the single-value string `obj[key]` (a file path, a `cwd`) holds an
/// absolute path under the stricter one-value rules. A non-string is not a path.
pub fn tokenHoldsAbsolutePath(obj: std.json.ObjectMap, key: []const u8) bool {
    const s = fieldStr(obj, key) orelse return false;
    return redaction.containsAbsolutePath(s, .token);
}

/// True when any string element of the array `v` (an `argv`) holds an absolute
/// path under the one-value rules.
pub fn tokensHoldAbsolutePath(v: ?std.json.Value) bool {
    const items = switch (v orelse return false) {
        .array => |arr| arr.items,
        else => return false,
    };
    for (items) |item| {
        const s = asString(item) orelse continue;
        if (redaction.containsAbsolutePath(s, .token)) return true;
    }
    return false;
}

const result_statuses = [_][]const u8{ "killed", "survived", "compile_error", "compiler_crash", "timeout", "skipped", "invalid" };
const command_statuses = [_][]const u8{ "passed", "failed", "compiler_crash", "timeout", "skipped" };
const failure_kinds = [_][]const u8{ "none", "compile_error", "test_failure", "compiler_crash", "timeout", "skipped" };
const modes = [_][]const u8{ "Debug", "ReleaseSafe", "ReleaseFast", "ReleaseSmall" };

fn validateEvidence(v: std.json.Value) Violation {
    const ev = asObject(v) orelse return .not_object;
    if (!requireAll(ev, &.{ "stdout_excerpt", "stderr_excerpt", "failure_summary" })) return .missing_field;
    inline for (.{ "stdout_excerpt", "stderr_excerpt" }) |k| {
        const s = fieldStr(ev, k) orelse return .missing_field;
        if (s.len > excerpt_limit) return .excerpt_too_long;
    }
    return .ok;
}

/// `skipped` status requires a non-empty string skip_reason; any other status
/// requires skip_reason to be null.
fn validateSkip(obj: std.json.ObjectMap) Violation {
    const status = fieldStr(obj, "status") orelse return .missing_field;
    const sr = obj.get("skip_reason") orelse return .missing_field;
    if (std.mem.eql(u8, status, "skipped")) {
        const s = asString(sr) orelse return .skip_reason_rule;
        if (s.len == 0) return .skip_reason_rule;
    } else {
        if (sr != .null) return .skip_reason_rule;
    }
    return .ok;
}

fn validateCommand(v: std.json.Value) Violation {
    const c = asObject(v) orelse return .not_object;
    if (!requireAll(c, &.{ "command", "phase", "status", "exit_code", "timed_out", "failure_kind", "duration_ms_normalized", "evidence", "skip_reason" })) return .missing_field;
    if (!enumOk(c, "status", &command_statuses)) return .bad_enum;
    if (!enumOk(c, "failure_kind", &failure_kinds)) return .bad_enum;
    if (!enumOk(c, "phase", &.{"mutant"})) return .bad_enum;

    const cmd = asObject(c.get("command").?) orelse return .not_object;
    if (!requireAll(cmd, &.{ "original", "argv", "cwd", "environment_policy", "shell" })) return .missing_field;
    if (!enumOk(cmd, "environment_policy", &.{"minimal"})) return .bad_environment_policy;
    const shell = cmd.get("shell").?;
    if (shell != .bool or shell.bool != false) return .bad_shell;
    const argv = switch (cmd.get("argv").?) {
        .array => |arr| arr.items,
        else => return .bad_argv0,
    };
    if (argv.len == 0) return .bad_argv0;
    const argv0 = asString(argv[0]) orelse return .bad_argv0;
    if (argv0.len == 0) return .bad_argv0;
    // `cwd` and each argv element are single values: an absolute path in one of
    // them must have been normalized whole.
    if (tokenHoldsAbsolutePath(cmd, "cwd") or tokensHoldAbsolutePath(cmd.get("argv"))) return .absolute_path;

    const sv = validateSkip(c);
    if (sv != .ok) return sv;
    return validateEvidence(c.get("evidence").?);
}

/// Validate a parsed AI context JSON value against the v1 nested object shapes.
/// Returns `.ok` or the first violation. This is the deterministic structural
/// gate that backs the schema; it rejects generic objects, legacy single-command
/// result shapes, empty argv[0], non-`minimal` environment policy, a shell
/// command, malformed skip reasons, over-long excerpts, `preview` used as a
/// backend stability, a mutant id outside the schema pattern, and any absolute
/// path that survived redaction.
pub fn validate(value: std.json.Value) Violation {
    const obj = asObject(value) orelse return .not_object;
    // Privacy backstop first: no string anywhere in the context may still hold an
    // absolute path (docs/AI_CONTEXT_SCHEMA.md, Redaction Guarantee).
    if (holdsAbsolutePath(value)) return .absolute_path;
    if (!requireAll(obj, &.{ "schema_version", "flow", "created_by", "provider_mode", "privacy", "project", "mutant", "result", "source_context", "test_context", "operator" })) return .missing_field;
    if (!enumOk(obj, "schema_version", &.{"zentinel.ai.context.v1"})) return .bad_enum;
    if (!enumOk(obj, "flow", &.{ "explain", "suggest", "review_tests" })) return .bad_enum;
    if (!enumOk(obj, "created_by", &.{"zentinel"})) return .bad_enum;
    if (!enumOk(obj, "provider_mode", &.{ "disabled", "stub", "local", "remote" })) return .bad_enum;

    // privacy / project
    const privacy = asObject(obj.get("privacy").?) orelse return .not_object;
    if (!requireAll(privacy, &.{ "redactions_applied", "source_context_policy", "remote_allowed" })) return .missing_field;
    if (!enumOk(privacy, "source_context_policy", &.{ "minimal", "none" })) return .bad_enum;
    const project = asObject(obj.get("project").?) orelse return .not_object;
    if (!requireAll(project, &.{ "name", "root_label", "zig_version", "zentinel_version" })) return .missing_field;

    // mutant: distinct backend vs operator stability
    const m = asObject(obj.get("mutant").?) orelse return .not_object;
    if (!requireAll(m, &.{ "id", "display_id", "backend", "backend_stability", "operator", "operator_stability", "file", "span", "original", "replacement", "diff", "expected_compile" })) return .missing_field;
    if (!enumOk(m, "backend", &.{ "ast", "zir" })) return .bad_enum;
    if (!enumOk(m, "backend_stability", &.{ "stable", "experimental" })) return .bad_enum; // rejects `preview`
    if (!enumOk(m, "operator_stability", &.{ "stable", "preview", "experimental" })) return .bad_enum; // accepts `preview`
    if (!enumOk(m, "expected_compile", &.{ "compiles", "may_fail", "must_fail" })) return .bad_enum;
    // Schema constraints the structural gate must enforce so an untrusted
    // --input-report cannot pass locally while violating the published schema:
    // mutant.id pattern, display_id >= 1, file/operator non-empty. The id must
    // match the schema pattern exactly; a redaction placeholder in its place
    // (`m_[REDACTED]`, `<path>`) is rejected, not waved through.
    const mutant_id = fieldStr(m, "id") orelse return .bad_constraint;
    if (!isMutantId(mutant_id)) return .bad_constraint;
    if (!intAtLeast(m, "display_id", 1)) return .bad_constraint;
    if (!minLengthOk(m, "file", 1)) return .bad_constraint;
    if (tokenHoldsAbsolutePath(m, "file")) return .absolute_path;
    // mutant.operator is a minLength:1 string (distinct from the top-level
    // operator object, which is checked below).
    if (!minLengthOk(m, "operator", 1)) return .bad_constraint;
    // span coordinates are minimum: 1 in the schema.
    const span = asObject(m.get("span").?) orelse return .not_object;
    if (!(intAtLeast(span, "line_start", 1) and intAtLeast(span, "line_end", 1) and
        intAtLeast(span, "column_start", 1) and intAtLeast(span, "column_end", 1))) return .bad_constraint;

    // result: structured commands array, no legacy single-command shapes
    const r = asObject(obj.get("result").?) orelse return .not_object;
    if (r.get("command") != null or r.get("test_command") != null) return .legacy_command_shape;
    if (!requireAll(r, &.{ "status", "mode", "commands", "phase", "duration_ms_normalized", "evidence", "skip_reason" })) return .missing_field;
    if (!enumOk(r, "status", &result_statuses)) return .bad_enum;
    if (!enumOk(r, "mode", &modes)) return .bad_enum;
    if (!enumOk(r, "phase", &.{"mutant"})) return .bad_enum;
    const rsv = validateSkip(r);
    if (rsv != .ok) return rsv;
    const rev = validateEvidence(r.get("evidence").?);
    if (rev != .ok) return rev;
    const commands = switch (r.get("commands").?) {
        .array => |arr| arr.items,
        else => return .missing_field,
    };
    for (commands) |c| {
        const cv = validateCommand(c);
        if (cv != .ok) return cv;
    }

    // source_context / test_context / operator
    const sc = asObject(obj.get("source_context").?) orelse return .not_object;
    if (!requireAll(sc, &.{ "policy", "language", "before_lines", "after_lines", "snippet", "symbols" })) return .missing_field;
    if (!enumOk(sc, "policy", &.{ "minimal", "none" })) return .bad_enum;
    // The two policy fields say the same thing, and `none` sends no source.
    const policy = fieldStr(sc, "policy").?;
    if (!std.mem.eql(u8, policy, fieldStr(privacy, "source_context_policy").?)) return .bad_constraint;
    if (!allStrings(sc.get("snippet"))) return .missing_field;
    if (std.mem.eql(u8, policy, "none") and arrayItems(sc.get("snippet")).?.len != 0) return .bad_constraint;
    if (!enumOk(sc, "language", &.{"zig"})) return .bad_enum;
    const tc = asObject(obj.get("test_context").?) orelse return .not_object;
    if (!requireAll(tc, &.{ "selection_reason", "selected_tests", "baseline_status", "same_file_tests_excluded_from_mutation" })) return .missing_field;
    if (!enumOk(tc, "baseline_status", &.{ "passed", "failed", "unknown" })) return .bad_enum;
    if (!minLengthOk(tc, "selection_reason", 1)) return .bad_constraint;
    for (arrayItems(tc.get("selected_tests")) orelse return .missing_field) |t| {
        const tv = validateSelectedTest(t);
        if (tv != .ok) return tv;
    }
    const op = asObject(obj.get("operator").?) orelse return .not_object;
    if (!requireAll(op, &.{ "name", "category", "equivalent_risks", "suggested_test_focus" })) return .missing_field;
    // operator.name and operator.category are minLength: 1 in the schema.
    if (!minLengthOk(op, "name", 1) or !minLengthOk(op, "category", 1)) return .bad_constraint;
    if (!allStrings(op.get("equivalent_risks")) or !allStrings(op.get("suggested_test_focus"))) return .missing_field;

    // review: the report-wide survivor list, exactly in a review_tests context.
    const is_review = std.mem.eql(u8, fieldStr(obj, "flow").?, "review_tests");
    if (obj.get("review")) |review| {
        if (!is_review) return .review_rule;
        const rv = validateReview(review);
        if (rv != .ok) return rv;
    } else if (is_review) return .review_rule;

    // Every string and every array is bounded, wherever it is.
    return boundViolation(value);
}
