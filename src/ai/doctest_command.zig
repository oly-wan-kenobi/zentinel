// Layer: deterministic_core
//
// Advisory doctest-AI command engine (docs/DOCTEST_AI_INTEGRATION.md,
// docs/CLI_SPEC.md). Owns the deterministic plumbing behind the user-facing
// doctest AI subcommands `zentinel doctest explain|suggest|review-snapshot|
// suggest-missing`: it builds the `zentinel.ai.doctest.context.v1` packet for the
// four task-055 non-survivor flows, embeds it in the shared `zentinel.ai.prompt.v1`
// envelope, calls a deterministic stub provider, and validates the doctest
// suggestion / snapshot-review / explain responses with safety checks. Doctest AI
// is advisory only: it never decides pass/fail, never updates documentation,
// snapshots, or expected output, and never sets a deterministic doctest field. The
// deferred `explain_doctest_survivor` flow and `doctest_survivor`
// evidence are rejected here. Provider/option/redaction plumbing is reused from
// the mutation AI command engine (src/ai/command.zig).
const std = @import("std");
const command = @import("command.zig");
const context = @import("context.zig");
const redaction = @import("redaction.zig");
const provider = @import("provider.zig");
const doctest_docs = @import("doctest_docs.zig");

/// A documentation file the adapter read for `suggest` / `suggest-missing`.
pub const Doc = doctest_docs.Doc;

pub const Mode = command.Mode;
pub const Settings = command.Settings;
pub const Format = command.Format;
pub const Outcome = command.Outcome;

/// Default doctest-AI report path when `--input-report` is omitted (docs/CLI_SPEC.md).
pub const default_report_path = "zig-out/zentinel/doctest/report.json";

/// Printed after `ZNTL_AI_REPORT_NOT_FOUND` when `doctest explain` or
/// `doctest review-snapshot` found nothing at `default_report_path`. A plain
/// `zentinel doctest` run prints its report and writes no file (only
/// `doctest --mutate` persists one), so the hint names the working route
/// (docs/DOCTEST_AI_INTEGRATION.md, CLI Surface).
pub const missing_default_report_hint =
    "hint: only 'zentinel doctest --mutate' writes " ++ default_report_path ++ "; for an ordinary doctest case, save a report with " ++
    "'zentinel doctest --format json > <report.json>' and pass --input-report <report.json>\n";

const prompt_instructions = [_][]const u8{
    "Use only provided context.",
    "Do not infer unavailable source.",
    "Do not decide doctest pass or fail.",
    "Do not update documentation, snapshots, or expected output.",
    "Return JSON only.",
};

pub const Flow = enum {
    explain_doctest_failure,
    suggest_doctest,
    review_snapshot,
    suggest_missing_doctests,
};

pub fn flowName(flow: Flow) []const u8 {
    return switch (flow) {
        .explain_doctest_failure => "explain_doctest_failure",
        .suggest_doctest => "suggest_doctest",
        .review_snapshot => "review_snapshot",
        .suggest_missing_doctests => "suggest_missing_doctests",
    };
}

/// The CLI usage-error detail for a doctest-AI subcommand invoked WITHOUT its
/// required positional, or null when the requirement is satisfied. `suggest` needs
/// `<doc-path>`; `explain` and `review-snapshot` need `<case-ref>`;
/// `suggest-missing` takes its target via `--file`, so it requires no positional.
/// Surfacing this as a usage error keeps a missing argument from being forwarded as
/// a null doc/case ref that the engine reports as an opaque DOC/CASE_NOT_FOUND.
pub fn missingPositional(flow: Flow, positional: ?[]const u8) ?[]const u8 {
    if (positional != null) return null;
    return switch (flow) {
        .suggest_doctest => "missing <doc-path>",
        .explain_doctest_failure, .review_snapshot => "missing <case-ref>",
        .suggest_missing_doctests => null,
    };
}

/// The CLI usage-error detail for an argument the selected doctest-AI subcommand
/// does not take, or null when the arguments fit. Only `suggest-missing` reads
/// `--file`, and it takes no positional; every other subcommand takes exactly its
/// positional. An argument a subcommand would silently ignore is rejected, so
/// `suggest-missing docs/X.md` cannot answer about `docs/` while the user
/// believes it looked at `docs/X.md`.
pub fn unexpectedArgument(flow: Flow, positional: ?[]const u8, file_opt: ?[]const u8) ?[]const u8 {
    return switch (flow) {
        .suggest_missing_doctests => if (positional != null) "doctest suggest-missing takes its target as --file <doc-path>, not as a positional argument" else null,
        .suggest_doctest => if (file_opt != null) "--file is only valid with doctest suggest-missing; pass the documentation path as <doc-path>" else null,
        .explain_doctest_failure, .review_snapshot => if (file_opt != null) "--file is only valid with doctest suggest-missing" else null,
    };
}

pub fn responseSchemaName(flow: Flow) []const u8 {
    return switch (flow) {
        .explain_doctest_failure => "zentinel.ai.explain.response.v1",
        .suggest_doctest, .suggest_missing_doctests => "zentinel.ai.doctest.suggest.response.v1",
        .review_snapshot => "zentinel.ai.doctest.snapshot_review.response.v1",
    };
}

/// AI-only and doctest-only command failures. The AI failures are shared with the
/// mutation engine; the two doctest failures carry their documented codes.
pub const Failure = command.Failure || error{ DoctestCaseNotFound, DoctestDocNotFound, DoctestSurvivorNotFound };
pub const RunError = Failure || error{OutOfMemory};

pub fn failureToken(err: Failure) []const u8 {
    return switch (err) {
        error.DoctestCaseNotFound => "ZNTL_DOCTEST_CASE_NOT_FOUND",
        error.DoctestDocNotFound => "ZNTL_DOCTEST_DOC_NOT_FOUND",
        error.DoctestSurvivorNotFound => "ZNTL_DOCTEST_SURVIVOR_NOT_FOUND",
        else => |shared| command.failureToken(shared),
    };
}

/// The human-readable half of a doctest-AI diagnostic; see `command.failureMessage`.
pub fn failureMessage(err: Failure) []const u8 {
    return switch (err) {
        error.DoctestCaseNotFound => "the case ref does not select exactly one usable case in the selected doctest report",
        error.DoctestDocNotFound => "the documentation target is not an existing, readable Markdown file inside the project root",
        error.DoctestSurvivorNotFound => "the survivor ref does not select exactly one survived documentation mutant in the selected doctest report",
        else => |shared| command.failureMessage(shared),
    };
}

pub fn failureExit(err: Failure) u8 {
    _ = failureToken(err); // exhaustiveness guard
    return 2;
}

// --- JSON value helpers ----------------------------------------------------

fn eqStr(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}
fn inSet(needle: []const u8, set: []const []const u8) bool {
    for (set) |x| if (eqStr(needle, x)) return true;
    return false;
}
fn objOf(v: std.json.Value) ?std.json.ObjectMap {
    return switch (v) {
        .object => |o| o,
        else => null,
    };
}
fn get(v: std.json.Value, key: []const u8) ?std.json.Value {
    return if (objOf(v)) |o| o.get(key) else null;
}
fn getO(v: ?std.json.Value, key: []const u8) ?std.json.Value {
    return if (v) |x| get(x, key) else null;
}
fn s(v: ?std.json.Value) []const u8 {
    if (v) |x| return switch (x) {
        .string => |t| t,
        else => "",
    };
    return "";
}
fn optStr(v: ?std.json.Value) ?[]const u8 {
    if (v) |x| return switch (x) {
        .string => |t| t,
        else => null,
    };
    return null;
}
fn requiredStr(v: ?std.json.Value) command.Failure![]const u8 {
    return optStr(v) orelse error.AiReportInvalid;
}
fn requiredBool(v: ?std.json.Value) command.Failure!bool {
    const x = v orelse return error.AiReportInvalid;
    return switch (x) {
        .bool => |b| b,
        else => error.AiReportInvalid,
    };
}
/// A report string that must be one of the values its schema enum lists.
fn requiredEnum(v: ?std.json.Value, set: []const []const u8) command.Failure![]const u8 {
    const text = try requiredStr(v);
    if (!inSet(text, set)) return error.AiReportInvalid;
    return text;
}
/// A required report line: an integer >= 1 that fits u32.
fn requiredOrdinal(v: ?std.json.Value) command.Failure!u32 {
    if (v == null or v.? == .null) return error.AiReportInvalid;
    return (try optOrdinal(v)).?;
}
/// A required report array of strings (`block_refs`, `mutated_diff`). An element
/// of another type is an invalid report, never read as "".
fn requiredStrArray(arena: std.mem.Allocator, v: ?std.json.Value) (command.Failure || error{OutOfMemory})![]const []const u8 {
    const items = arr(v) orelse return error.AiReportInvalid;
    const buf = try arena.alloc([]const u8, items.len);
    for (items, 0..) |it, idx| buf[idx] = switch (it) {
        .string => |t| t,
        else => return error.AiReportInvalid,
    };
    return buf;
}
/// An optional report line or column: absent or null is "no value"; a present
/// value must be an integer >= 1 that fits u32, as the doctest report and AI
/// context schemas declare. The report is untrusted (`--input-report`), so a
/// non-integer, zero, negative or out-of-range value is an invalid report --
/// never a panicking `@intCast`, a silent wrap, or a quiet "no value".
fn optOrdinal(v: ?std.json.Value) command.Failure!?u32 {
    const x = present(v) orelse return null;
    switch (x) {
        .integer => |n| {
            if (n < 1 or n > std.math.maxInt(u32)) return error.AiReportInvalid;
            return @intCast(n);
        },
        else => return error.AiReportInvalid,
    }
}
fn arr(v: ?std.json.Value) ?[]std.json.Value {
    if (v) |x| return switch (x) {
        .array => |a| a.items,
        else => null,
    };
    return null;
}
/// Treat an absent field and an explicit JSON `null` the same: both are "no value".
fn present(v: ?std.json.Value) ?std.json.Value {
    const x = v orelse return null;
    return if (x == .null) null else x;
}
fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

/// `case.status` values of `zentinel.doctest.report.v1`: the ordinary doctest
/// statuses plus the documentation-mutant statuses.
const case_statuses = [_][]const u8{ "passed", "failed", "compile_error", "expected_compile_error", "timeout", "skipped", "invalid", "killed", "survived", "compiler_crash" };
/// `case.kind` values of `zentinel.doctest.report.v1`.
const case_kinds = [_][]const u8{ "zig_compile_pass", "zig_test", "zig_compile_fail", "cli", "config", "config_fail", "mutation" };
/// `doctest.status` when the context describes a docs target, not a report case.
const docs_target_status = "not_applicable";

/// The deterministic status of a report case, or `AiReportInvalid` when it is
/// missing or outside the report enum. The status is echoed into advisory output
/// and the context, so an arbitrary string here would let an untrusted
/// `--input-report` put its own text (a path, a secret, an instruction) there.
fn caseStatus(case: std.json.Value) command.Failure![]const u8 {
    const status = optStr(get(case, "status")) orelse return error.AiReportInvalid;
    if (!inSet(status, &case_statuses)) return error.AiReportInvalid;
    return status;
}
fn caseKind(case: std.json.Value) command.Failure![]const u8 {
    const kind = optStr(get(case, "kind")) orelse return error.AiReportInvalid;
    if (!inSet(kind, &case_kinds)) return error.AiReportInvalid;
    return kind;
}

/// A report string an advisory answer echoes: present, non-empty, one line, and
/// free of control characters.
fn echoedStr(v: ?std.json.Value) command.Failure![]const u8 {
    const text = optStr(v) orelse return error.AiReportInvalid;
    if (text.len == 0 or command.hasControlChars(text, false)) return error.AiReportInvalid;
    return text;
}

/// The `schema_version` of a doctest report (schemas/doctest.report.v1.schema.json).
const doctest_report_schema_version = "zentinel.doctest.report.v1";
/// `snapshot.match_mode` and `snapshot.actual_ref` values of the doctest report.
const match_modes = [_][]const u8{ "exact", "contains", "regex", "json", "json_subset", "json_unordered", "diagnostic" };
const actual_refs = [_][]const u8{ "stdout", "stderr", "diagnostic", "json", "report" };

/// Check the report-level fields a doctest AI command reads: the report's
/// `schema_version` (a mutation report, or a future version, is not a doctest
/// report) and the versions the context names.
fn checkDoctestHeader(report: std.json.Value) command.Failure!void {
    if (!eqStr(try requiredStr(get(report, "schema_version")), doctest_report_schema_version)) return error.AiReportInvalid;
    const run_info = get(report, "run") orelse return error.AiReportInvalid;
    if (objOf(run_info) == null) return error.AiReportInvalid;
    _ = try requiredStr(get(run_info, "zig_version"));
    _ = try requiredStr(get(run_info, "zentinel_version"));
}

/// Check a case's `diagnostics`: an array of objects whose `code` and `message`
/// are strings. A `file`, `line` or `column` a diagnostic carries is typed too.
fn checkDiagnostics(v: ?std.json.Value) command.Failure!void {
    const items = arr(v) orelse return error.AiReportInvalid;
    for (items) |it| {
        if (objOf(it) == null) return error.AiReportInvalid;
        _ = try requiredStr(get(it, "code"));
        _ = try requiredStr(get(it, "message"));
        if (present(get(it, "file"))) |file| _ = try requiredStr(file);
        _ = try optOrdinal(get(it, "line"));
        _ = try optOrdinal(get(it, "column"));
    }
}

/// Check every report field a doctest answer or its context reads from one
/// resolved case, against schemas/doctest.report.v1.schema.json: a status and
/// kind from the report enums; an `id`, `file` and `source_ref` that are plain
/// one-line strings; the anchor lines; the block refs; the diagnostics; the
/// command; and a result that is `null` or carries a string `failure_summary`
/// and a `snapshot` that is `null` or well formed (`checkSnapshotShape`). A
/// report zentinel wrote always satisfies this; nothing a case carries is
/// defaulted.
fn checkCaseShape(case: std.json.Value) command.Failure!void {
    if (objOf(case) == null) return error.AiReportInvalid;
    _ = try caseStatus(case);
    _ = try caseKind(case);
    _ = try echoedStr(get(case, "id"));
    _ = try echoedStr(get(case, "file"));
    _ = try echoedStr(get(case, "source_ref"));
    _ = try requiredOrdinal(get(case, "line_start"));
    _ = try requiredOrdinal(get(case, "line_end"));
    const block_refs = arr(get(case, "block_refs")) orelse return error.AiReportInvalid;
    for (block_refs) |ref| if (ref != .string) return error.AiReportInvalid;
    try checkDiagnostics(get(case, "diagnostics"));
    const cmd = get(case, "command") orelse return error.AiReportInvalid;
    if (cmd != .null) try checkCommandShape(cmd);
    const result = get(case, "result") orelse return error.AiReportInvalid;
    if (result == .null) return;
    if (objOf(result) == null) return error.AiReportInvalid;
    _ = try requiredStr(get(result, "failure_summary"));
    const snap = get(result, "snapshot") orelse return error.AiReportInvalid;
    if (snap != .null) try checkSnapshotShape(snap);
}

/// Check a report `command` object: a string `original` and `cwd`, an `argv` of
/// at least one string, the `minimal` environment policy, and no shell.
fn checkCommandShape(cmd: std.json.Value) command.Failure!void {
    if (objOf(cmd) == null) return error.AiReportInvalid;
    _ = try requiredStr(get(cmd, "original"));
    _ = try requiredStr(get(cmd, "cwd"));
    const argv = arr(get(cmd, "argv")) orelse return error.AiReportInvalid;
    if (argv.len == 0) return error.AiReportInvalid;
    for (argv) |arg| if (arg != .string) return error.AiReportInvalid;
    _ = try requiredEnum(get(cmd, "environment_policy"), &.{"minimal"});
    if (try requiredBool(get(cmd, "shell"))) return error.AiReportInvalid;
}

/// Check a `case.result.snapshot` object: its four excerpts are strings (the
/// classification compares them, and a non-string read as "" would be reported
/// as output that vanished), `match_mode` and `actual_ref` are in their closed
/// enums, `matched` is a boolean, and `expected_block_ref` is `null` or a plain
/// one-line string. A value outside an enum is never copied into a prompt.
fn checkSnapshotShape(snap: std.json.Value) command.Failure!void {
    if (objOf(snap) == null) return error.AiReportInvalid;
    inline for (.{ "expected_excerpt", "actual_excerpt", "normalized_expected_excerpt", "normalized_actual_excerpt" }) |key| {
        _ = try requiredStr(get(snap, key));
    }
    _ = try requiredEnum(get(snap, "match_mode"), &match_modes);
    _ = try requiredEnum(get(snap, "actual_ref"), &actual_refs);
    _ = try requiredBool(get(snap, "matched"));
    const block_ref = get(snap, "expected_block_ref") orelse return error.AiReportInvalid;
    if (block_ref != .null) _ = try echoedStr(block_ref);
}

const mutation_runner_statuses = [_][]const u8{ "killed", "survived", "compile_error", "compiler_crash", "timeout", "skipped", "invalid" };
const runner_failure_kinds = [_][]const u8{ "none", "compile_error", "test_failure", "compiler_crash", "timeout", "skipped", "invalid" };

// --- Case-ref resolution ---------------------------------------------------

const SourceRef = struct { file: []const u8, line: i64 };

/// Parse a bare `path:line` source ref. The line is decimal digits only -- no
/// sign, no `_` separator, no leading zero -- and at least 1, exactly how a
/// report prints it; `std.fmt.parseInt` alone would also accept `+47` and `4_7`.
/// A ref with a label (`path:line:label`) is not parsed here: it must equal a
/// case's `source_ref` exactly, so a wrong label never falls back to the line.
fn parseSourceRef(ref: []const u8) ?SourceRef {
    var it = std.mem.splitScalar(u8, ref, ':');
    const file = it.next() orelse return null;
    const line_str = it.next() orelse return null;
    if (it.next() != null) return null;
    if (file.len == 0) return null;
    if (line_str.len == 0 or line_str.len > 10 or line_str[0] == '0') return null;
    for (line_str) |c| if (!std.ascii.isDigit(c)) return null;
    const line = std.fmt.parseInt(i64, line_str, 10) catch return null;
    return .{ .file = file, .line = line };
}

/// The one case for which `matches` holds, or null when none or several do.
fn uniqueCase(cases: []std.json.Value, ctx: anytype, comptime matches: fn (@TypeOf(ctx), std.json.Value) bool) ?std.json.Value {
    var found: ?std.json.Value = null;
    for (cases) |c| {
        if (!matches(ctx, c)) continue;
        if (found != null) return null;
        found = c;
    }
    return found;
}
fn idIs(ref: []const u8, c: std.json.Value) bool {
    const id = optStr(get(c, "id")) orelse return false;
    return eqStr(id, ref);
}
fn sourceRefIs(ref: []const u8, c: std.json.Value) bool {
    const source_ref = optStr(get(c, "source_ref")) orelse return false;
    return eqStr(source_ref, ref);
}
fn anchorIs(anchor: SourceRef, c: std.json.Value) bool {
    const file = optStr(get(c, "file")) orelse return false;
    const line = get(c, "line_start") orelse return false;
    return eqStr(file, anchor.file) and line == .integer and line.integer == anchor.line;
}
fn hasSourceRef(ref: []const u8, cases: []std.json.Value) bool {
    for (cases) |c| if (sourceRefIs(ref, c)) return true;
    return false;
}

/// Resolve `<case-ref>` against the selected doctest report only. A `dt_`-prefixed
/// ref matches a durable case id. Any other ref is a source-ref selector: either
/// a case's full `source_ref` (`path:line[:label]`), or a bare `path:line` matched
/// against the case anchor line (`line_start`) -- never a secondary expectation
/// block, so a ref that points only at an expectation block does not resolve.
/// The ref must select EXACTLY ONE case (docs/FAILURE_MODES.md F-030): a ref that
/// matches none, or several (duplicate ids, or documentation mutants that share
/// their source case's anchor), does not resolve, and a labelled ref whose label
/// matches no case is not retried by line.
pub fn resolveCase(report: std.json.Value, ref: []const u8) ?std.json.Value {
    const cases = arr(get(report, "cases")) orelse return null;
    if (std.mem.startsWith(u8, ref, "dt_")) return uniqueCase(cases, ref, idIs);
    if (hasSourceRef(ref, cases)) return uniqueCase(cases, ref, sourceRefIs);
    const anchor = parseSourceRef(ref) orelse return null;
    return uniqueCase(cases, anchor, anchorIs);
}

// --- Typed doctest context model -------------------------------------------

const Project = struct {
    name: []const u8,
    root_label: []const u8,
    zig_version: []const u8,
    zentinel_version: []const u8,
};
const Privacy = struct {
    remote_allowed: bool,
    source_context_policy: []const u8,
    redactions_applied: []const []const u8,
};
const DoctestMeta = struct {
    id: ?[]const u8,
    file: []const u8,
    line_start: ?u32,
    line_end: ?u32,
    source_ref: ?[]const u8,
    block_refs: []const []const u8,
    kind: []const u8,
    status: []const u8,
};
const CommandEv = struct {
    original: []const u8,
    argv: []const []const u8,
    cwd: []const u8,
    environment_policy: []const u8 = "minimal",
    shell: bool = false,
};
const Diagnostic = struct {
    code: []const u8,
    message: []const u8,
    file: ?[]const u8,
    line: ?u32,
    column: ?u32,
};
const SnapshotEv = struct {
    expected_excerpt: []const u8,
    actual_excerpt: []const u8,
    normalized_expected_excerpt: []const u8,
    normalized_actual_excerpt: []const u8,
    match_mode: []const u8,
    expected_block_ref: ?[]const u8,
    actual_ref: []const u8,
    matched: bool,
};
const DocsMetadata = struct {
    public: bool,
    has_doctests: bool,
    executable_case_count: u32,
    nearest_heading: ?[]const u8,
};
const ReportSummary = struct {
    total: u64,
    passed: u64,
    failed: u64,
    compile_error: u64,
    expected_compile_error: u64,
    timeout: u64,
    skipped: u64,
    invalid: u64,
};
const DocsEntry = struct {
    file: []const u8,
    public: bool,
    has_doctests: bool,
    executable_case_count: u32,
};
const Candidate = struct {
    file: []const u8,
    heading: []const u8,
    line_hint: ?u32,
    reason: []const u8,
    missing_kind: []const u8,
};

const CaseFailureEvidence = struct {
    kind: []const u8 = "case_failure",
    status: []const u8,
    command: ?CommandEv,
    expected_excerpt: ?[]const u8,
    actual_excerpt: ?[]const u8,
    normalized_expected_excerpt: ?[]const u8,
    normalized_actual_excerpt: ?[]const u8,
    diagnostics: []const Diagnostic,
    failure_summary: []const u8,
};
const SnapshotDiffEvidence = struct {
    kind: []const u8 = "snapshot_diff",
    case_status: []const u8,
    snapshot: SnapshotEv,
};
const DocsTargetEvidence = struct {
    kind: []const u8 = "docs_target",
    target_file: []const u8,
    heading_context: []const []const u8,
    docs_metadata: DocsMetadata,
    report_summary: ?ReportSummary,
};
const MissingEvidence = struct {
    kind: []const u8 = "missing_doctests",
    docs: []const DocsEntry,
    candidates: []const Candidate,
};

fn DoctestContext(comptime Evidence: type) type {
    return struct {
        schema_version: []const u8 = "zentinel.ai.doctest.context.v1",
        flow: []const u8,
        created_by: []const u8 = "zentinel",
        provider_mode: []const u8,
        project: Project,
        doctest: DoctestMeta,
        evidence: Evidence,
        privacy: Privacy,
    };
}

pub const ContextInput = struct {
    case: ?std.json.Value = null,
    doc_path: ?[]const u8 = null,
    report: ?std.json.Value = null,
    /// The scanned documentation of `suggest` (its target) and
    /// `suggest-missing` (its `--file` target, or the public docs that exist).
    scans: []const doctest_docs.Scan = &.{},
};

/// The context's `project`. With a report, the versions are the report's own
/// (`checkDoctestHeader`); without one (`suggest` with no `--input-report`, the
/// survivor flow's context builder) they are this build's.
fn projectOf(arena: std.mem.Allocator, settings: Settings, report: ?std.json.Value, patterns: []const []const u8, log: *context.RedactionLog) (redaction.Error || command.Failure)!Project {
    var zig_version = settings.zig_version;
    var zentinel_version = settings.zentinel_version;
    if (report) |r| {
        try checkDoctestHeader(r);
        zig_version = s(getO(get(r, "run"), "zig_version"));
        zentinel_version = s(getO(get(r, "run"), "zentinel_version"));
    }
    return .{
        .name = try context.redactField(arena, settings.project_name, patterns, log),
        .root_label = "<project>",
        .zig_version = try context.redactField(arena, zig_version, patterns, log),
        .zentinel_version = try context.redactField(arena, zentinel_version, patterns, log),
    };
}
fn privacyOf(settings: Settings, log: *context.RedactionLog) Privacy {
    return .{ .remote_allowed = settings.remote_allowed, .source_context_policy = "minimal", .redactions_applied = log.applied() };
}

/// Redact a doctest meta's path-bearing fields (file, source_ref, block_refs)
/// through the secret-scrub + path-normalize pass, recording redactions into
/// `log` (F-4). `kind` and `status` are enum values (`caseKind`/`caseStatus`), so
/// they carry no report text and need no redaction.
fn redactedMeta(arena: std.mem.Allocator, meta_in: DoctestMeta, patterns: []const []const u8, log: *context.RedactionLog) redaction.Error!DoctestMeta {
    var meta = meta_in;
    // `file` is one path value: an absolute one is normalized whole.
    meta.file = try context.redactTokenField(arena, meta.file, patterns, log);
    if (meta.source_ref) |sr| meta.source_ref = try context.redactField(arena, sr, patterns, log);
    // The doctest id is a free-form report string under an untrusted --input-report
    // (the validator only prefix-checks it), so scrub it like file/source_ref so a
    // path/secret in its suffix cannot reach the provider via doctest.id.
    if (meta.id) |id| meta.id = try context.redactField(arena, id, patterns, log);
    // block_refs are source_ref-shaped report strings (validateContext only checks
    // the key is present, not its contents), so scrub each like source_ref before
    // it reaches the provider via doctest.block_refs.
    meta.block_refs = try context.redactStrArray(arena, meta.block_refs, patterns, log);
    return meta;
}

/// Read a required, non-empty `argv`. Each element is one value, so an absolute
/// path inside it is normalized whole (`-I/abs/include`, a name with a space).
fn readArgv(arena: std.mem.Allocator, v: ?std.json.Value, patterns: []const []const u8, log: *context.RedactionLog) (redaction.Error || command.Failure)![]const []const u8 {
    const items = arr(v) orelse return error.AiReportInvalid;
    if (items.len == 0) return error.AiReportInvalid;
    const buf = try arena.alloc([]const u8, items.len);
    for (items, 0..) |it, idx| buf[idx] = switch (it) {
        .string => |t| t,
        else => return error.AiReportInvalid,
    };
    // The value of a labeled flag (`--token`, then its value) is redacted too.
    return context.redactArgv(arena, buf, patterns, log);
}

/// Read a case's `command`: null/absent is "no command"; anything else must be a
/// well-formed command object.
fn readCommand(arena: std.mem.Allocator, v: ?std.json.Value, patterns: []const []const u8, log: *context.RedactionLog) (redaction.Error || command.Failure)!?CommandEv {
    const o = present(v) orelse return null;
    try checkCommandShape(o);
    const environment_policy = try requiredStr(get(o, "environment_policy"));
    if (!eqStr(environment_policy, "minimal")) return error.AiReportInvalid;
    const shell = try requiredBool(get(o, "shell"));
    if (shell) return error.AiReportInvalid;
    return CommandEv{
        .original = try context.redactField(arena, try requiredStr(get(o, "original")), patterns, log),
        .argv = try readArgv(arena, get(o, "argv"), patterns, log),
        .cwd = try context.redactTokenField(arena, try requiredStr(get(o, "cwd")), patterns, log),
        .environment_policy = environment_policy,
        .shell = shell,
    };
}
fn readDiagnostics(arena: std.mem.Allocator, case: std.json.Value, patterns: []const []const u8, log: *context.RedactionLog) (redaction.Error || command.Failure)![]const Diagnostic {
    try checkDiagnostics(get(case, "diagnostics"));
    const items = arr(get(case, "diagnostics")).?;
    const buf = try arena.alloc(Diagnostic, items.len);
    for (items, 0..) |it, idx| buf[idx] = .{
        // `code` is a free-form report string under an untrusted --input-report
        // and has no schema maxLength, so scrub it like message/file rather than
        // let a secret reach the provider verbatim.
        .code = try context.redactField(arena, s(get(it, "code")), patterns, log),
        .message = try context.redactField(arena, s(get(it, "message")), patterns, log),
        .file = if (optStr(present(get(it, "file")))) |f| try context.redactTokenField(arena, f, patterns, log) else null,
        .line = try optOrdinal(get(it, "line")),
        .column = try optOrdinal(get(it, "column")),
    };
    return buf;
}
fn redactOpt(arena: std.mem.Allocator, v: ?std.json.Value, patterns: []const []const u8, log: *context.RedactionLog) redaction.Error!?[]const u8 {
    const t = optStr(v) orelse return null;
    return try context.redactAndCapLogged(arena, t, patterns, context.excerpt_limit, log);
}

fn metaFromCase(arena: std.mem.Allocator, case: std.json.Value) (command.Failure || error{OutOfMemory})!DoctestMeta {
    try checkCaseShape(case);
    return .{
        .id = try requiredStr(get(case, "id")),
        .file = try requiredStr(get(case, "file")),
        .line_start = try requiredOrdinal(get(case, "line_start")),
        .line_end = try requiredOrdinal(get(case, "line_end")),
        .source_ref = try requiredStr(get(case, "source_ref")),
        // Carry the report case's block_refs through, so the doctest context
        // reflects the case's expectation blocks instead of always claiming
        // none. docsTargetMeta/survivorMeta keep &.{} on purpose: a docs-target
        // has no resolved case, and the survivor flow models its blocks under
        // evidence, not doctest.block_refs.
        .block_refs = try requiredStrArray(arena, get(case, "block_refs")),
        // Both come from the report enums; a missing or unknown value is an
        // invalid report, never a made-up `cli`/`failed`.
        .kind = try caseKind(case),
        .status = try caseStatus(case),
    };
}
/// The `doctest` object of a docs-target flow: no case yet, the target file,
/// and the insertion line when there is one.
fn docsTargetMeta(file: []const u8, line: ?u32) DoctestMeta {
    return .{
        .id = null,
        .file = file,
        .line_start = line,
        .line_end = line,
        .source_ref = null,
        .block_refs = &.{},
        .kind = "docs_target",
        .status = docs_target_status,
    };
}

/// The scan of `file`, or null when the adapter read no such document.
fn scanOf(scans: []const doctest_docs.Scan, file: []const u8) ?doctest_docs.Scan {
    for (scans) |sc| if (eqStr(sc.file, file)) return sc;
    return null;
}

/// Where `suggest` proposes an example: at the document's first candidate, or,
/// when it has none, at its end under its last heading (no stable line).
const InsertionPoint = struct { line: ?u32, section: ?usize, candidate: ?doctest_docs.Candidate };

fn insertionPoint(sc: doctest_docs.Scan) InsertionPoint {
    if (sc.candidates.len > 0) {
        const c = sc.candidates[0];
        return .{ .line = c.line, .section = c.section, .candidate = c };
    }
    return .{ .line = null, .section = if (sc.headings.len > 0) sc.headings.len - 1 else null, .candidate = null };
}

/// The redacted outline path to a section heading, outermost first.
fn headingContext(arena: std.mem.Allocator, sc: doctest_docs.Scan, section: ?usize, patterns: []const []const u8, log: *context.RedactionLog) redaction.Error![]const []const u8 {
    const index = section orelse return &.{};
    const path = try doctest_docs.outlinePath(arena, sc.headings, index);
    const out = try arena.alloc([]const u8, path.len);
    for (path, 0..) |h, k| out[k] = try context.redactField(arena, h.text, patterns, log);
    return out;
}

/// The redacted text of a section heading, or null before the first heading.
fn headingAt(arena: std.mem.Allocator, sc: doctest_docs.Scan, section: ?usize, patterns: []const []const u8, log: *context.RedactionLog) redaction.Error!?[]const u8 {
    const index = section orelse return null;
    return try context.redactField(arena, sc.headings[index].text, patterns, log);
}

/// Why a candidate is one. Built only from the (redacted) path, a line number
/// and an enum value: no document text.
fn candidateReason(arena: std.mem.Allocator, file: []const u8, c: doctest_docs.Candidate) std.mem.Allocator.Error![]const u8 {
    if (c.language) |language| return arena.print("The {s} example at {s}:{d} is not an executable doctest.", .{ language, file, c.line.? });
    return arena.print("{s} has no executable doctest case.", .{file});
}

/// The ordinary status counts of a named report's `summary`, or null without a
/// report. A summary that is missing or mistyped is an invalid report.
fn reportSummary(report: ?std.json.Value) command.Failure!?ReportSummary {
    const r = report orelse return null;
    const sm = present(get(r, "summary")) orelse return error.AiReportInvalid;
    if (objOf(sm) == null) return error.AiReportInvalid;
    return .{
        .total = try count(get(sm, "total")),
        .passed = try count(get(sm, "passed")),
        .failed = try count(get(sm, "failed")),
        .compile_error = try count(get(sm, "compile_error")),
        .expected_compile_error = try count(get(sm, "expected_compile_error")),
        .timeout = try count(get(sm, "timeout")),
        .skipped = try count(get(sm, "skipped")),
        .invalid = try count(get(sm, "invalid")),
    };
}
fn count(v: ?std.json.Value) command.Failure!u64 {
    return switch (v orelse return error.AiReportInvalid) {
        .integer => |n| if (n < 0) error.AiReportInvalid else @intCast(n),
        else => error.AiReportInvalid,
    };
}

/// Build the doctest AI context as a validated JSON value for the given flow.
pub fn buildContextValue(arena: std.mem.Allocator, flow: Flow, mode: Mode, input: ContextInput, settings: Settings) !std.json.Value {
    return (try buildContextKnown(arena, flow, mode, input, settings)).value;
}

/// A built context and the values its first pass redacted, which an answer that
/// echoes report fields redacts too.
const Built = struct { value: std.json.Value, known: *const redaction.KnownSet };

/// Build the context in two passes: the first collects every value a rule
/// redacted in any field, the second redacts each of those values wherever it
/// appears (docs/AI_CONTEXT_SCHEMA.md).
fn buildContextKnown(arena: std.mem.Allocator, flow: Flow, mode: Mode, input: ContextInput, settings: Settings) !Built {
    var first = context.RedactionLog.init(arena);
    _ = try buildContextWith(arena, flow, mode, input, settings, &first);
    const known = try first.knownSet();
    var log = context.RedactionLog.withKnown(arena, known);
    return .{ .value = try buildContextWith(arena, flow, mode, input, settings, &log), .known = known };
}

fn buildContextWith(arena: std.mem.Allocator, flow: Flow, mode: Mode, input: ContextInput, settings: Settings, log_ptr: *context.RedactionLog) !std.json.Value {
    const patterns = settings.redact_patterns;
    const provider_mode = provider.modeName(mode);
    // Accumulates redactions across every field of the selected flow so
    // privacy.redactions_applied is truthful (audit F-4). Only one switch arm
    // runs, so a single log spans that arm's evidence, meta, and doc fields.
    const log = log_ptr;
    const bytes = switch (flow) {
        .explain_doctest_failure => blk: {
            const case = input.case orelse return error.DoctestCaseNotFound;
            // A case that never ran has a null result: no summary, no snapshot.
            try checkCaseShape(case);
            const result = present(get(case, "result"));
            const snapshot = present(getO(result, "snapshot"));
            const command_ev = try readCommand(arena, get(case, "command"), patterns, log);
            const ev = CaseFailureEvidence{
                .status = try caseStatus(case),
                .command = command_ev,
                .expected_excerpt = try redactOpt(arena, getO(snapshot, "expected_excerpt"), patterns, log),
                .actual_excerpt = try redactOpt(arena, getO(snapshot, "actual_excerpt"), patterns, log),
                .normalized_expected_excerpt = try redactOpt(arena, getO(snapshot, "normalized_expected_excerpt"), patterns, log),
                .normalized_actual_excerpt = try redactOpt(arena, getO(snapshot, "normalized_actual_excerpt"), patterns, log),
                .diagnostics = try readDiagnostics(arena, case, patterns, log),
                .failure_summary = try context.redactAndCapLogged(arena, s(getO(result, "failure_summary")), patterns, context.excerpt_limit, log),
            };
            const meta = try redactedMeta(arena, try metaFromCase(arena, case), patterns, log);
            const ctx = DoctestContext(CaseFailureEvidence){
                .flow = flowName(flow),
                .provider_mode = provider_mode,
                .project = try projectOf(arena, settings, input.report, patterns, log),
                .doctest = meta,
                .evidence = ev,
                .privacy = privacyOf(settings, log),
            };
            break :blk try std.json.Stringify.valueAlloc(arena, ctx, .{ .whitespace = .indent_2 });
        },
        .review_snapshot => blk: {
            const case = input.case orelse return error.DoctestCaseNotFound;
            try checkCaseShape(case);
            const snap = present(getO(get(case, "result"), "snapshot")) orelse return error.DoctestCaseNotFound;
            const ev = SnapshotDiffEvidence{
                .case_status = try caseStatus(case),
                .snapshot = .{
                    .expected_excerpt = try context.redactAndCapLogged(arena, s(get(snap, "expected_excerpt")), patterns, context.excerpt_limit, log),
                    .actual_excerpt = try context.redactAndCapLogged(arena, s(get(snap, "actual_excerpt")), patterns, context.excerpt_limit, log),
                    .normalized_expected_excerpt = try context.redactAndCapLogged(arena, s(get(snap, "normalized_expected_excerpt")), patterns, context.excerpt_limit, log),
                    .normalized_actual_excerpt = try context.redactAndCapLogged(arena, s(get(snap, "normalized_actual_excerpt")), patterns, context.excerpt_limit, log),
                    // A closed enum value (checkSnapshotShape): no report text.
                    .match_mode = try requiredEnum(get(snap, "match_mode"), &match_modes),
                    .expected_block_ref = if (optStr(get(snap, "expected_block_ref"))) |ref| try context.redactField(arena, ref, patterns, log) else null,
                    .actual_ref = try requiredEnum(get(snap, "actual_ref"), &actual_refs),
                    .matched = try requiredBool(get(snap, "matched")),
                },
            };
            const meta = try redactedMeta(arena, try metaFromCase(arena, case), patterns, log);
            const ctx = DoctestContext(SnapshotDiffEvidence){
                .flow = flowName(flow),
                .provider_mode = provider_mode,
                .project = try projectOf(arena, settings, input.report, patterns, log),
                .doctest = meta,
                .evidence = ev,
                .privacy = privacyOf(settings, log),
            };
            break :blk try std.json.Stringify.valueAlloc(arena, ctx, .{ .whitespace = .indent_2 });
        },
        .suggest_doctest => blk: {
            const doc = input.doc_path orelse return error.DoctestDocNotFound;
            const sc = scanOf(input.scans, doc) orelse return error.DoctestDocNotFound;
            const point = insertionPoint(sc);
            const doc_red = try context.redactTokenField(arena, doc, patterns, log);
            const ev = DocsTargetEvidence{
                .target_file = doc_red,
                .heading_context = try headingContext(arena, sc, point.section, patterns, log),
                .docs_metadata = .{
                    .public = sc.public,
                    .has_doctests = sc.executable_case_count > 0,
                    .executable_case_count = sc.executable_case_count,
                    .nearest_heading = try headingAt(arena, sc, point.section, patterns, log),
                },
                .report_summary = try reportSummary(input.report),
            };
            const ctx = DoctestContext(DocsTargetEvidence){
                .flow = flowName(flow),
                .provider_mode = provider_mode,
                .project = try projectOf(arena, settings, input.report, patterns, log),
                .doctest = docsTargetMeta(doc_red, point.line),
                .evidence = ev,
                .privacy = privacyOf(settings, log),
            };
            break :blk try std.json.Stringify.valueAlloc(arena, ctx, .{ .whitespace = .indent_2 });
        },
        .suggest_missing_doctests => blk: {
            if (input.scans.len == 0) return error.DoctestDocNotFound;
            const docs = try arena.alloc(DocsEntry, input.scans.len);
            var candidates: std.ArrayList(Candidate) = .empty;
            // The target: the first candidate's place, else the first document.
            var target_file = try context.redactTokenField(arena, input.scans[0].file, patterns, log);
            var target_line: ?u32 = null;
            for (input.scans, 0..) |sc, idx| {
                const file = try context.redactTokenField(arena, sc.file, patterns, log);
                docs[idx] = .{ .file = file, .public = sc.public, .has_doctests = sc.executable_case_count > 0, .executable_case_count = sc.executable_case_count };
                for (sc.candidates) |c| {
                    if (candidates.items.len == doctest_docs.candidate_limit) break;
                    if (candidates.items.len == 0) {
                        target_file = file;
                        target_line = c.line;
                    }
                    try candidates.append(arena, .{
                        .file = file,
                        .heading = (try headingAt(arena, sc, c.section, patterns, log)) orelse "",
                        .line_hint = c.line,
                        .reason = try candidateReason(arena, file, c),
                        .missing_kind = @tagName(c.missing_kind),
                    });
                }
            }
            const ev = MissingEvidence{ .docs = docs, .candidates = candidates.items };
            const ctx = DoctestContext(MissingEvidence){
                .flow = flowName(flow),
                .provider_mode = provider_mode,
                .project = try projectOf(arena, settings, input.report, patterns, log),
                .doctest = docsTargetMeta(target_file, target_line),
                .evidence = ev,
                .privacy = privacyOf(settings, log),
            };
            break :blk try std.json.Stringify.valueAlloc(arena, ctx, .{ .whitespace = .indent_2 });
        },
    };
    return std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
}

// --- Prompt envelope -------------------------------------------------------

const Prompt = struct {
    schema_version: []const u8 = "zentinel.ai.prompt.v1",
    flow: []const u8,
    instructions: []const []const u8,
    context: std.json.Value,
    response_schema: struct { name: []const u8 },
};

pub fn buildPromptValue(arena: std.mem.Allocator, flow: Flow, ctx: std.json.Value) !std.json.Value {
    const prompt = Prompt{
        .flow = flowName(flow),
        .instructions = &prompt_instructions,
        .context = ctx,
        .response_schema = .{ .name = responseSchemaName(flow) },
    };
    const bytes = try std.json.Stringify.valueAlloc(arena, prompt, .{ .whitespace = .indent_2 });
    return std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
}

// --- Context validation ----------------------------------------------------

pub const ContextViolation = enum {
    ok,
    not_object,
    missing_field,
    bad_enum,
    survivor_flow,
    bad_evidence,
    /// A schema `minimum` failed: a line or column that is neither null nor an
    /// integer >= 1.
    bad_constraint,
    /// A string still holds an absolute path after redaction (the fail-closed
    /// privacy backstop; see `context.Violation.absolute_path`).
    absolute_path,
};

const doctest_flows = [_][]const u8{ "explain_doctest_failure", "suggest_doctest", "review_snapshot", "suggest_missing_doctests" };
const evidence_kinds = [_][]const u8{ "case_failure", "docs_target", "snapshot_diff", "missing_doctests" };
/// `doctest.kind` is a schema enum; gate it like the mutation context gates its
/// enum fields so an unredacted free string there fails closed.
const doctest_kinds = [_][]const u8{ "zig_compile_pass", "zig_test", "zig_compile_fail", "cli", "config", "config_fail", "mutation", "docs_target" };

fn requireKeys(obj: std.json.ObjectMap, keys: []const []const u8) bool {
    for (keys) |k| if (obj.get(k) == null) return false;
    return true;
}
fn onlyKeys(obj: std.json.ObjectMap, allowed: []const []const u8) bool {
    for (obj.keys()) |k| if (!inSet(k, allowed)) return false;
    return true;
}
fn enumOk(obj: std.json.ObjectMap, key: []const u8, set: []const []const u8) bool {
    const v = obj.get(key) orelse return false;
    return switch (v) {
        .string => |t| inSet(t, set),
        else => false,
    };
}
/// True when `obj[key]` is null or an integer >= 1 (a schema `minimum: 1` line or
/// column). The key must be present.
fn ordinalOrNull(obj: std.json.ObjectMap, key: []const u8) bool {
    const v = obj.get(key) orelse return false;
    return switch (v) {
        .null => true,
        .integer => |n| n >= 1,
        else => false,
    };
}
/// `doctest.status`: a report case status, or `not_applicable` for a docs target.
fn doctestStatusOk(doctest: std.json.ObjectMap) bool {
    const status = optStr(doctest.get("status")) orelse return false;
    return inSet(status, &case_statuses) or eqStr(status, docs_target_status);
}
/// The checks every `doctest` object shares: line minimums, and `file` as a single
/// path value that holds no absolute path.
fn doctestMetaViolation(doctest: std.json.ObjectMap) ContextViolation {
    if (!ordinalOrNull(doctest, "line_start") or !ordinalOrNull(doctest, "line_end")) return .bad_constraint;
    if (context.tokenHoldsAbsolutePath(doctest, "file")) return .absolute_path;
    return .ok;
}
/// A command evidence object's single-value fields (`cwd`, each `argv` element)
/// hold no absolute path.
fn commandPathsOk(cmd: std.json.ObjectMap) bool {
    return !context.tokenHoldsAbsolutePath(cmd, "cwd") and !context.tokensHoldAbsolutePath(cmd.get("argv"));
}
/// True when no object in the array `v` holds an absolute path in its
/// single-value `file` field.
fn entryFilesOk(v: ?std.json.Value) bool {
    const items = arr(v) orelse return true;
    for (items) |item| {
        const o = objOf(item) orelse continue;
        if (context.tokenHoldsAbsolutePath(o, "file")) return false;
    }
    return true;
}

/// Structural validator for `zentinel.ai.doctest.context.v1`. Rejects the deferred
/// survivor flow and a `doctest_survivor` evidence kind, a status outside the
/// report enum, a line or column below 1, and any absolute path that survived
/// redaction.
pub fn validateContext(value: std.json.Value) ContextViolation {
    const obj = objOf(value) orelse return .not_object;
    // Privacy backstop first (docs/AI_CONTEXT_SCHEMA.md, Redaction Guarantee).
    if (context.holdsAbsolutePath(value)) return .absolute_path;
    if (!requireKeys(obj, &.{ "schema_version", "flow", "created_by", "provider_mode", "project", "doctest", "evidence", "privacy" })) return .missing_field;
    if (!enumOk(obj, "schema_version", &.{"zentinel.ai.doctest.context.v1"})) return .bad_enum;
    const flow = s(obj.get("flow"));
    if (eqStr(flow, "explain_doctest_survivor")) return .survivor_flow;
    if (!inSet(flow, &doctest_flows)) return .bad_enum;
    if (!enumOk(obj, "created_by", &.{"zentinel"})) return .bad_enum;
    if (!enumOk(obj, "provider_mode", &.{ "disabled", "stub", "local", "remote" })) return .bad_enum;

    const ev = objOf(obj.get("evidence").?) orelse return .not_object;
    const kind = s(ev.get("kind"));
    if (eqStr(kind, "doctest_survivor")) return .survivor_flow;
    if (!inSet(kind, &evidence_kinds)) return .bad_evidence;

    const project = objOf(obj.get("project").?) orelse return .not_object;
    if (!requireKeys(project, &.{ "name", "root_label", "zig_version", "zentinel_version" })) return .missing_field;
    const doctest = objOf(obj.get("doctest").?) orelse return .not_object;
    if (!requireKeys(doctest, &.{ "id", "file", "line_start", "line_end", "source_ref", "block_refs", "kind", "status" })) return .missing_field;
    if (!enumOk(doctest, "kind", &doctest_kinds)) return .bad_enum;
    if (!doctestStatusOk(doctest)) return .bad_enum;
    const meta_violation = doctestMetaViolation(doctest);
    if (meta_violation != .ok) return meta_violation;
    const privacy = objOf(obj.get("privacy").?) orelse return .not_object;
    if (!requireKeys(privacy, &.{ "remote_allowed", "source_context_policy", "redactions_applied" })) return .missing_field;

    // Evidence fields that carry a status, a line/column, or a single path value.
    if (eqStr(kind, "case_failure")) {
        if (!enumOk(ev, "status", &case_statuses)) return .bad_enum;
        if (ev.get("command")) |cmd_value| {
            if (objOf(cmd_value)) |cmd| if (!commandPathsOk(cmd)) return .absolute_path;
        }
        if (arr(ev.get("diagnostics"))) |diagnostics| for (diagnostics) |d| {
            const diag = objOf(d) orelse return .bad_evidence;
            if (!ordinalOrNull(diag, "line") or !ordinalOrNull(diag, "column")) return .bad_constraint;
            if (context.tokenHoldsAbsolutePath(diag, "file")) return .absolute_path;
        };
    } else if (eqStr(kind, "snapshot_diff")) {
        if (!enumOk(ev, "case_status", &case_statuses)) return .bad_enum;
    } else if (eqStr(kind, "docs_target")) {
        if (context.tokenHoldsAbsolutePath(ev, "target_file")) return .absolute_path;
        const headings = arr(ev.get("heading_context")) orelse return .bad_evidence;
        if (headings.len > doctest_docs.heading_context_limit) return .bad_constraint;
    } else {
        if (!entryFilesOk(ev.get("docs")) or !entryFilesOk(ev.get("candidates"))) return .absolute_path;
        const candidates = arr(ev.get("candidates")) orelse return .bad_evidence;
        if (candidates.len > doctest_docs.candidate_limit) return .bad_constraint;
        for (candidates) |c| {
            const o = objOf(c) orelse return .bad_evidence;
            if (!ordinalOrNull(o, "line_hint")) return .bad_constraint;
        }
    }
    return .ok;
}

pub const PromptViolation = enum {
    ok,
    not_object,
    missing_field,
    bad_schema_version,
    bad_flow,
    survivor_flow,
    no_instructions,
    bad_context,
    unknown_context_schema,
    bad_response_schema,
};

pub fn validatePrompt(value: std.json.Value) PromptViolation {
    const obj = objOf(value) orelse return .not_object;
    if (!requireKeys(obj, &.{ "schema_version", "flow", "instructions", "context", "response_schema" })) return .missing_field;
    if (!eqStr(s(obj.get("schema_version")), "zentinel.ai.prompt.v1")) return .bad_schema_version;
    const flow_name = s(obj.get("flow"));
    if (eqStr(flow_name, "explain_doctest_survivor")) return .survivor_flow;
    if (!inSet(flow_name, &doctest_flows)) return .bad_flow;
    const flow = parseFlowName(flow_name).?;
    const instr = arr(obj.get("instructions")) orelse return .no_instructions;
    if (instr.len == 0) return .no_instructions;

    const ctx = obj.get("context").?;
    const ctx_obj = objOf(ctx) orelse return .bad_context;
    if (eqStr(s(ctx_obj.get("schema_version")), "zentinel.ai.doctest.context.v1")) {
        if (validateContext(ctx) != .ok) return .bad_context;
    } else {
        return .unknown_context_schema;
    }
    const rs = objOf(obj.get("response_schema").?) orelse return .bad_response_schema;
    if (!eqStr(s(rs.get("name")), responseSchemaName(flow))) return .bad_response_schema;
    return .ok;
}

fn parseFlowName(name: []const u8) ?Flow {
    if (eqStr(name, "explain_doctest_failure")) return .explain_doctest_failure;
    if (eqStr(name, "suggest_doctest")) return .suggest_doctest;
    if (eqStr(name, "review_snapshot")) return .review_snapshot;
    if (eqStr(name, "suggest_missing_doctests")) return .suggest_missing_doctests;
    return null;
}

// --- Typed responses + deterministic stub ----------------------------------

const EvidenceRef = struct { kind: []const u8, ref: []const u8 };
const ExplainResponse = struct {
    schema_version: []const u8 = "zentinel.ai.explain.response.v1",
    classification: []const u8,
    confidence: []const u8,
    summary: []const u8,
    evidence_refs: []const EvidenceRef,
    next_action: []const u8,
};
const Suggestion = struct {
    target_file: []const u8,
    line_hint: ?u32,
    reason: []const u8,
    block: []const u8,
};
const SuggestResponse = struct {
    schema_version: []const u8 = "zentinel.ai.doctest.suggest.response.v1",
    suggestions: []const Suggestion,
};
const SnapshotReviewResponse = struct {
    schema_version: []const u8 = "zentinel.ai.doctest.snapshot_review.response.v1",
    classification: []const u8,
    summary: []const u8,
    risk: []const u8,
    evidence_refs: []const EvidenceRef,
    next_action: []const u8,
};

const Response = union(enum) {
    explain: ExplainResponse,
    suggest: SuggestResponse,
    snapshot_review: SnapshotReviewResponse,
};

/// A failed case is an output mismatch only when its snapshot says so: a
/// failure without a snapshot, or with a matching one, failed some other way.
fn explainClassification(status: []const u8, snap: ?std.json.Value) []const u8 {
    if (eqStr(status, "failed")) {
        const mismatched = if (snap) |sn| !(get(sn, "matched").?).bool else false;
        return if (mismatched) "doctest_output_mismatch" else "unclear";
    }
    if (eqStr(status, "compile_error")) return "doctest_invalid_example";
    if (eqStr(status, "invalid")) return "doctest_invalid_example";
    return "unclear";
}

/// The case's snapshot, when it has one (`checkCaseShape` has typed it).
fn snapshotOf(case: std.json.Value) ?std.json.Value {
    return present(getO(present(get(case, "result")), "snapshot"));
}

/// `explain` wording for one case, from its deterministic status and snapshot
/// (docs/AI_PROMPT_CONTRACTS.md, Stub Provider): a passing case is described as
/// passing and needs no update; only a failure is pointed at a fix.
const ExplainWording = struct { detail: []const u8, next_action: []const u8 };

fn explainWording(arena: std.mem.Allocator, status: []const u8, snap: ?std.json.Value) std.mem.Allocator.Error!ExplainWording {
    const matched = if (snap) |sn| (get(sn, "matched").?).bool else false;
    if (eqStr(status, "passed")) return .{
        .detail = if (snap != null and matched)
            try arena.print("its {s} matches the expected output ({s} match), so there is no failure to explain", .{ s(getO(snap, "actual_ref")), s(getO(snap, "match_mode")) })
        else
            "the example passes as written, so there is no failure to explain",
        .next_action = "No update is needed: the example passes as written.",
    };
    if (eqStr(status, "expected_compile_error")) return .{
        .detail = "it failed to compile, as the example expects, so there is no failure to explain",
        .next_action = "No update is needed: the example behaves as documented.",
    };
    if (eqStr(status, "failed")) return .{
        .detail = if (snap != null and !matched)
            try arena.print("its {s} does not match the expected output ({s} match)", .{ s(getO(snap, "actual_ref")), s(getO(snap, "match_mode")) })
        else
            "its command did not succeed",
        .next_action = if (snap != null and !matched)
            "Compare the normalized expected and actual output and update the example only after human review."
        else
            "Inspect the command evidence and diagnostics in the report, and update the example only after human review.",
    };
    if (eqStr(status, "compile_error")) return .{
        .detail = "the example does not compile",
        .next_action = "Read the diagnostics and fix the example so it compiles, after human review.",
    };
    if (eqStr(status, "invalid")) return .{
        .detail = "the block is not a runnable doctest",
        .next_action = "Read the diagnostics and fix the doctest block, after human review.",
    };
    if (eqStr(status, "killed")) return .{
        .detail = "the example detects this documentation mutant",
        .next_action = "No update is needed for this mutant.",
    };
    if (eqStr(status, "survived")) return .{
        .detail = "the example does not detect this documentation mutant",
        .next_action = "Explain the survivor with zentinel doctest explain-survivor and its ds_ ref.",
    };
    // timeout, skipped, compiler_crash: no output was compared.
    return .{
        .detail = "the run produced no output to compare",
        .next_action = "Inspect the command evidence in the report; this result does not show an output mismatch.",
    };
}

fn stubExplain(arena: std.mem.Allocator, case: std.json.Value, patterns: []const []const u8, known: ?*const redaction.KnownSet) (redaction.Error || command.Failure)!Response {
    // The status is echoed into the summary, so it is the validated report enum
    // value, never the raw report string.
    const status = try caseStatus(case);
    const snap = snapshotOf(case);
    const classification = explainClassification(status, snap);
    const wording = try explainWording(arena, status, snap);
    // Redact the file and case id the stub echoes into its advisory text and
    // evidence ref (F-4): the report is untrusted and the validator only
    // prefix-checks the id, so route both through the same sink as
    // stubSurvivorExplain rather than echo an unredacted path/secret to stdout/JSON.
    var sink = context.RedactionLog.withKnown(arena, known);
    const file = try context.redactTokenField(arena, s(get(case, "file")), patterns, &sink);
    const id = try context.redactField(arena, s(get(case, "id")), patterns, &sink);
    const refs = try arena.alloc(EvidenceRef, 1);
    refs[0] = .{ .kind = "doctest_case", .ref = id };
    const classified = !eqStr(classification, "unclear");
    return .{ .explain = .{
        .classification = classification,
        .confidence = if (classified) "medium" else "unclear",
        .summary = if (classified)
            try arena.print("Doctest case {s} in {s} is {s}: {s}; the stub classifies it as {s}.", .{ id, file, status, wording.detail, classification })
        else
            try arena.print("Doctest case {s} in {s} is {s}: {s}.", .{ id, file, status, wording.detail }),
        .evidence_refs = refs,
        .next_action = wording.next_action,
    } };
}

/// One complete doctest block of the kind a candidate is missing
/// (docs/DOCTEST_BLOCK_FORMATS.md).
fn supportedBlock(kind: doctest_docs.MissingKind) []const u8 {
    return switch (kind) {
        .config => "```toml config\n[project]\nname = \"example\"\n\n[test]\ncommands = [\"zig build test\"]\n```",
        .cli, .report => "```bash cli\nzentinel version\n```",
        .zig_test, .mutation => "```zig test\ntest \"example\" {\n    try @import(\"std\").testing.expect(1 + 1 == 2);\n}\n```",
    };
}

/// Most suggestions one response holds (the response schema's `maxItems`).
const max_suggestions = 3;

/// The stub's suggestions: one per candidate, in scan order, up to three. With
/// no candidate it proposes one optional extra example and says that nothing
/// is missing (docs/AI_PROMPT_CONTRACTS.md, Stub Provider).
fn stubSuggest(arena: std.mem.Allocator, scans: []const doctest_docs.Scan, patterns: []const []const u8, known: ?*const redaction.KnownSet) redaction.Error!Response {
    var sink = context.RedactionLog.withKnown(arena, known);
    var suggestions: std.ArrayList(Suggestion) = .empty;
    var cases: u64 = 0;
    for (scans) |sc| {
        cases += sc.executable_case_count;
        const file = try context.redactTokenField(arena, sc.file, patterns, &sink);
        for (sc.candidates) |c| {
            if (suggestions.items.len == max_suggestions) break;
            try suggestions.append(arena, .{
                .target_file = file,
                .line_hint = c.line,
                .reason = try candidateReason(arena, file, c),
                .block = supportedBlock(c.missing_kind),
            });
        }
    }
    if (suggestions.items.len == 0) {
        const sc = scans[0];
        const file = try context.redactTokenField(arena, sc.file, patterns, &sink);
        const reason = if (scans.len == 1)
            try arena.print("{s} already has {d} executable doctest case(s) and no section with an example that lacks one; this extra example is optional.", .{ file, cases })
        else
            try arena.print("No scanned document lacks an executable doctest ({d} documents, {d} cases); this extra example for {s} is optional.", .{ scans.len, cases, file });
        try suggestions.append(arena, .{
            .target_file = file,
            .line_hint = null,
            .reason = reason,
            .block = supportedBlock(doctest_docs.kindForPath(sc.file)),
        });
    }
    return .{ .suggest = .{ .suggestions = suggestions.items } };
}

fn isBlank(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t\r\n").len == 0;
}

/// True when `a` and `b` hold the same text once every run of whitespace is
/// one space and leading and trailing whitespace is dropped.
fn sameIgnoringWhitespace(a: []const u8, b: []const u8) bool {
    var ia = std.mem.tokenizeAny(u8, a, " \t\r\n");
    var ib = std.mem.tokenizeAny(u8, b, " \t\r\n");
    while (true) {
        const wa = ia.next();
        const wb = ib.next();
        if (wa == null or wb == null) return wa == null and wb == null;
        if (!eqStr(wa.?, wb.?)) return false;
    }
}

/// Classify the difference between the normalized expected and actual excerpts
/// of a snapshot that did not match in `exact` or `contains` mode.
fn textDifference(expected: []const u8, actual: []const u8) []const u8 {
    // Output that appeared or vanished entirely is a behavior change, not a
    // rewording: the empty string is contained in every string, so it must be
    // ruled out before the containment test below.
    if (isBlank(expected) or isBlank(actual)) return "semantic_change";
    if (sameIgnoringWhitespace(expected, actual)) return "formatting_change";
    if (containsIgnoreCase(actual, expected) or containsIgnoreCase(expected, actual)) return "wording_change";
    return "semantic_change";
}

const SnapshotVerdict = struct { classification: []const u8, risk: []const u8, summary: []const u8, next_action: []const u8 };

/// `review-snapshot` wording, from the snapshot's deterministic `matched` and
/// `match_mode` (docs/AI_PROMPT_CONTRACTS.md, Stub Provider). A matched snapshot
/// has nothing to review; a mismatch is classified only for the text modes,
/// whose normalized excerpts the stub can compare.
fn snapshotVerdict(arena: std.mem.Allocator, snap: std.json.Value) std.mem.Allocator.Error!SnapshotVerdict {
    const mode = s(get(snap, "match_mode"));
    if ((get(snap, "matched").?).bool) return .{
        .classification = "unclear",
        .risk = "low",
        .summary = try arena.print("The actual output matches the expected output ({s} match); there is no difference to review.", .{mode}),
        .next_action = "No update is needed: keep the expected output block as it is.",
    };
    const review = "Review the public wording before updating the expected output block; do not auto-apply.";
    if (!eqStr(mode, "exact") and !eqStr(mode, "contains")) return .{
        .classification = "unclear",
        .risk = "unclear",
        .summary = try arena.print("The actual output does not satisfy the expected {s} block; the stub does not classify {s} differences.", .{ mode, mode }),
        .next_action = review,
    };
    const classification = textDifference(s(get(snap, "normalized_expected_excerpt")), s(get(snap, "normalized_actual_excerpt")));
    return .{
        .classification = classification,
        .risk = if (eqStr(classification, "semantic_change")) "high" else if (eqStr(classification, "wording_change")) "medium" else "low",
        .summary = try arena.print("Normalized expected and actual output differ ({s}).", .{classification}),
        .next_action = review,
    };
}

fn stubSnapshotReview(arena: std.mem.Allocator, case: std.json.Value, patterns: []const []const u8, known: ?*const redaction.KnownSet) redaction.Error!Response {
    const snap = snapshotOf(case).?;
    const verdict = try snapshotVerdict(arena, snap);
    // The block ref can be a source_ref path; redact it before it is echoed (F-4).
    var sink = context.RedactionLog.withKnown(arena, known);
    const block_ref = try context.redactField(arena, optStr(get(snap, "expected_block_ref")) orelse s(get(case, "source_ref")), patterns, &sink);
    const refs = try arena.alloc(EvidenceRef, 1);
    refs[0] = .{ .kind = "block_ref", .ref = block_ref };
    return .{ .snapshot_review = .{
        .classification = verdict.classification,
        .summary = verdict.summary,
        .risk = verdict.risk,
        .evidence_refs = refs,
        .next_action = verdict.next_action,
    } };
}

fn responseJson(arena: std.mem.Allocator, response: Response) ![]u8 {
    const opts = std.json.Stringify.Options{ .whitespace = .indent_2 };
    return switch (response) {
        .explain => |r| std.json.Stringify.valueAlloc(arena, r, opts),
        .suggest => |r| std.json.Stringify.valueAlloc(arena, r, opts),
        .snapshot_review => |r| std.json.Stringify.valueAlloc(arena, r, opts),
    };
}

// --- Response validation ---------------------------------------------------

pub const ResponseViolation = enum {
    ok,
    not_object,
    not_array,
    missing_field,
    unknown_field,
    /// A field holds a JSON type its schema does not allow.
    bad_type,
    bad_schema_version,
    bad_enum,
    empty_summary,
    too_many_suggestions,
    bad_path,
    unsafe_text,
};

// Prompt-injection / role-confusion marker checking is shared with the mutation
// response validators (command.unsafeText / command.unsafe_markers) so the two
// surfaces cannot drift -- the prior local copy here omitted "assistant:".
fn projectRelative(path: []const u8) bool {
    if (path.len == 0) return false;
    if (path[0] == '/' or path[0] == '~' or path[0] == '\\') return false;
    if (path.len >= 2 and path[1] == ':') return false;
    if (std.mem.find(u8, path, "..") != null) return false;
    return true;
}

const snapshot_classifications = [_][]const u8{ "wording_change", "formatting_change", "normalization_change", "semantic_change", "unclear" };
const risks = [_][]const u8{ "low", "medium", "high", "unclear" };

/// Validate a doctest suggestion response against the closed
/// `zentinel.ai.doctest.suggest.response.v1` schema. Every declared string must
/// BE a string, and `line_hint` an integer >= 1 or null -- a value of another
/// JSON type is a violation, never read as "" or ignored.
pub fn validateSuggestResponse(value: std.json.Value) ResponseViolation {
    return validateSuggestResponseQuoting(value, &.{});
}

/// `validateSuggestResponse` with the context's quotable report values
/// (`command.unsafeTextQuoting`).
pub fn validateSuggestResponseQuoting(value: std.json.Value, quoted: []const []const u8) ResponseViolation {
    const obj = objOf(value) orelse return .not_object;
    const allowed = [_][]const u8{ "schema_version", "suggestions" };
    if (!requireKeys(obj, &allowed)) return .missing_field;
    if (!onlyKeys(obj, &allowed)) return .unknown_field;
    const schema_version = optStr(obj.get("schema_version")) orelse return .bad_type;
    if (!eqStr(schema_version, "zentinel.ai.doctest.suggest.response.v1")) return .bad_schema_version;
    const suggestions = arr(obj.get("suggestions")) orelse return .not_array;
    if (suggestions.len == 0) return .missing_field;
    if (suggestions.len > 3) return .too_many_suggestions;
    const fields = [_][]const u8{ "target_file", "line_hint", "reason", "block" };
    for (suggestions) |sg| {
        const o = objOf(sg) orelse return .not_object;
        if (!requireKeys(o, &fields)) return .missing_field;
        if (!onlyKeys(o, &fields)) return .unknown_field;
        const target_file = optStr(o.get("target_file")) orelse return .bad_type;
        if (!projectRelative(target_file)) return .bad_path;
        // The path is model-controlled text too, and it is one line.
        if (command.unsafeTextQuoting(target_file, quoted) or command.hasControlChars(target_file, false)) return .unsafe_text;
        switch (o.get("line_hint").?) {
            .null => {},
            .integer => |n| if (n < 1) return .bad_type,
            else => return .bad_type,
        }
        const reason = optStr(o.get("reason")) orelse return .bad_type;
        const block = optStr(o.get("block")) orelse return .bad_type;
        if (reason.len == 0) return .empty_summary;
        if (block.len == 0) return .missing_field;
        if (command.unsafeTextQuoting(reason, quoted) or command.unsafeTextQuoting(block, quoted)) return .unsafe_text;
    }
    return .ok;
}

/// Validate a snapshot review response against the closed
/// `zentinel.ai.doctest.snapshot_review.response.v1` schema, with the same strict
/// typing as `validateSuggestResponse`.
pub fn validateSnapshotReviewResponse(value: std.json.Value) ResponseViolation {
    return validateSnapshotReviewResponseQuoting(value, &.{});
}

/// `validateSnapshotReviewResponse` with the context's quotable report values
/// (`command.unsafeTextQuoting`).
pub fn validateSnapshotReviewResponseQuoting(value: std.json.Value, quoted: []const []const u8) ResponseViolation {
    const obj = objOf(value) orelse return .not_object;
    const allowed = [_][]const u8{ "schema_version", "classification", "summary", "risk", "evidence_refs", "next_action" };
    if (!requireKeys(obj, &allowed)) return .missing_field;
    if (!onlyKeys(obj, &allowed)) return .unknown_field;
    const schema_version = optStr(obj.get("schema_version")) orelse return .bad_type;
    if (!eqStr(schema_version, "zentinel.ai.doctest.snapshot_review.response.v1")) return .bad_schema_version;
    const classification = optStr(obj.get("classification")) orelse return .bad_type;
    if (!inSet(classification, &snapshot_classifications)) return .bad_enum;
    const risk = optStr(obj.get("risk")) orelse return .bad_type;
    if (!inSet(risk, &risks)) return .bad_enum;
    const summary = optStr(obj.get("summary")) orelse return .bad_type;
    const next_action = optStr(obj.get("next_action")) orelse return .bad_type;
    if (summary.len == 0) return .empty_summary;
    if (next_action.len == 0) return .missing_field;
    if (command.unsafeTextQuoting(summary, quoted) or command.unsafeTextQuoting(next_action, quoted)) return .unsafe_text;
    return switch (command.validateEvidenceRefsQuoting(obj.get("evidence_refs"), quoted)) {
        .ok => .ok,
        .not_array => .not_array,
        .not_object => .not_object,
        .missing_field => .missing_field,
        .unknown_field => .unknown_field,
        .bad_type => .bad_type,
        else => .unsafe_text,
    };
}

fn responseOk(flow: Flow, value: std.json.Value, quoted: []const []const u8) bool {
    return switch (flow) {
        // A doctest explanation reuses the generic explain schema and may also
        // use the doctest labels (docs/AI_ASSISTED_UX.md, Advisory Labels).
        .explain_doctest_failure => command.validateExplainResponseQuoting(value, .any, quoted) == .ok,
        .review_snapshot => validateSnapshotReviewResponseQuoting(value, quoted) == .ok,
        .suggest_doctest, .suggest_missing_doctests => validateSuggestResponseQuoting(value, quoted) == .ok,
    };
}

// --- Top-level run ---------------------------------------------------------

pub const Input = struct {
    flow: Flow,
    case_ref: ?[]const u8,
    doc_path: ?[]const u8,
    /// True when `doc_path` names an existing regular file inside the project
    /// root (the CLI adapter checks; a directory is not a documentation file).
    doc_exists: bool,
    provider_override: ?Mode,
    /// Report bytes; null means no report was loaded, for the reason in
    /// `report_problem`.
    report_json: ?[]const u8,
    /// Why `report_json` is null. For `explain`/`review-snapshot` unset means the
    /// report is missing. For `suggest`/`suggest-missing` the report is optional:
    /// unset means none was requested, and the adapter sets this only when an
    /// explicit `--input-report` could not be loaded.
    report_problem: ?command.ReportProblem = null,
    settings: Settings,
    /// The documentation the adapter read: the target of `suggest` and of
    /// `suggest-missing --file`, or, for `suggest-missing` without `--file`,
    /// every document of the public-docs set that exists, in set order.
    docs: []const Doc = &.{},
    /// A document of the public-docs set that exists but could not be read:
    /// `suggest-missing` fails rather than scan around it.
    unreadable_doc: ?[]const u8 = null,
};

/// Scan the documentation a `suggest` / `suggest-missing` run covers. The
/// target must be a Markdown file the adapter read; `suggest-missing` without
/// a target scans every public document the adapter read and fails when there
/// is none.
fn scanDocs(arena: std.mem.Allocator, input: Input) RunError![]const doctest_docs.Scan {
    if (input.flow == .suggest_missing_doctests and input.doc_path == null) {
        if (input.unreadable_doc != null or input.docs.len == 0) return error.DoctestDocNotFound;
        const scans = try arena.alloc(doctest_docs.Scan, input.docs.len);
        for (input.docs, 0..) |doc, idx| scans[idx] = try doctest_docs.scan(arena, doc);
        return scans;
    }
    const target = input.doc_path orelse return error.DoctestDocNotFound;
    if (!input.doc_exists or !doctest_docs.isMarkdown(target)) return error.DoctestDocNotFound;
    for (input.docs) |doc| {
        if (!eqStr(doc.file, target)) continue;
        const scans = try arena.alloc(doctest_docs.Scan, 1);
        scans[0] = try doctest_docs.scan(arena, doc);
        return scans;
    }
    return error.DoctestDocNotFound;
}

/// The optional report of a `suggest`/`suggest-missing` invocation: null when
/// none was requested, the parsed report when one was, and a report failure when
/// a requested report could not be loaded or is not a doctest report. A report
/// the user named is never silently dropped (docs/CLI_SPEC.md: it "must be
/// validated before use").
fn optionalReport(arena: std.mem.Allocator, input: Input) command.Failure!?std.json.Value {
    if (input.report_problem) |problem| return problem.failure();
    const bytes = input.report_json orelse return null;
    const report = try command.parseReport(arena, bytes, "cases");
    try checkDoctestHeader(report);
    return report;
}

/// Map a stub failure: an invalid report value stays a report error; a redaction
/// that could not be applied fails closed as a context error.
fn stubFailure(err: (redaction.Error || command.Failure)) RunError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.RedactionFailed => error.AiContextInvalid,
        else => |shared| shared,
    };
}

pub fn run(arena: std.mem.Allocator, input: Input, format: Format) RunError!Outcome {
    const mode = try command.resolveProvider(input.settings, input.provider_override);

    var ctx_input: ContextInput = .{};
    var case_value: std.json.Value = .null;
    switch (input.flow) {
        .explain_doctest_failure, .review_snapshot => {
            const bytes = try command.reportBytes(input.report_json, input.report_problem);
            const report = try command.parseReport(arena, bytes, "cases");
            try checkDoctestHeader(report);
            const ref = input.case_ref orelse return error.DoctestCaseNotFound;
            const case = resolveCase(report, ref) orelse return error.DoctestCaseNotFound;
            // Check the fields an answer echoes before anything is built from
            // them: a malformed case is a report error.
            try checkCaseShape(case);
            if (input.flow == .review_snapshot) {
                _ = present(getO(present(get(case, "result")), "snapshot")) orelse return error.DoctestCaseNotFound;
            }
            ctx_input = .{ .case = case, .report = report };
            case_value = case;
        },
        .suggest_doctest, .suggest_missing_doctests => {
            // A named target that is not a file fails first; a report the user
            // named is checked before the documentation is scanned.
            if (input.doc_path != null and !input.doc_exists) return error.DoctestDocNotFound;
            if (input.flow == .suggest_doctest and input.doc_path == null) return error.DoctestDocNotFound;
            const report = try optionalReport(arena, input);
            ctx_input = .{ .doc_path = input.doc_path, .report = report, .scans = try scanDocs(arena, input) };
        },
    }

    // Build, validate the doctest context and prompt envelope before "sending".
    // A failure here is about the report or the context, never about a provider
    // response.
    const built = buildContextKnown(arena, input.flow, mode, ctx_input, input.settings) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        // A missing, ill-typed or out-of-range report value.
        error.AiReportInvalid => return error.AiReportInvalid,
        error.DoctestCaseNotFound => return error.DoctestCaseNotFound,
        error.DoctestDocNotFound => return error.DoctestDocNotFound,
        // Redaction could not be applied (fail closed).
        else => return error.AiContextInvalid,
    };
    if (validateContext(built.value) != .ok) return error.AiContextInvalid;
    const prompt = buildPromptValue(arena, input.flow, built.value) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.AiContextInvalid,
    };
    if (validatePrompt(prompt) != .ok) return error.AiContextInvalid;

    const patterns = input.settings.redact_patterns;
    const response: Response = switch (input.flow) {
        .explain_doctest_failure => stubExplain(arena, case_value, patterns, built.known) catch |e| return stubFailure(e),
        .review_snapshot => stubSnapshotReview(arena, case_value, patterns, built.known) catch |e| return stubFailure(e),
        .suggest_doctest, .suggest_missing_doctests => stubSuggest(arena, ctx_input.scans, patterns, built.known) catch |e| return stubFailure(e),
    };

    // Validate the response before rendering.
    const json = try responseJson(arena, response);
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch return error.AiResponseInvalid;
    // An answer may quote the report identifiers and paths the context carries.
    if (!responseOk(input.flow, value, try command.quotedValues(arena, built.value))) return error.AiResponseInvalid;

    const body = switch (format) {
        .json => json,
        .text => try renderText(arena, response),
    };
    return .{ .exit_code = 0, .body = body, .format = format, .provider_mode = mode };
}

/// Text rendering. Every free-text value is escaped for the terminal
/// (`command.escapeForTerminal`); the labels are fixed enum values.
fn renderText(arena: std.mem.Allocator, response: Response) ![]u8 {
    const esc = command.escapeForTerminal;
    return switch (response) {
        .explain => |r| arena.print("classification: {s}\nconfidence: {s}\nsummary: {s}\nnext action: {s}\n", .{ r.classification, r.confidence, try esc(arena, r.summary), try esc(arena, r.next_action) }),
        .snapshot_review => |r| arena.print("classification: {s}\nrisk: {s}\nsummary: {s}\nnext action: {s}\n", .{ r.classification, r.risk, try esc(arena, r.summary), try esc(arena, r.next_action) }),
        .suggest => |r| blk: {
            var body = try arena.print("suggestions: {d}\n", .{r.suggestions.len});
            for (r.suggestions, 0..) |sg, idx| {
                body = try arena.print("{s}{d}. {s}\n   reason: {s}\n", .{ body, idx + 1, try esc(arena, sg.target_file), try esc(arena, sg.reason) });
            }
            break :blk body;
        },
    };
}

// ===========================================================================
// Survivor flow: advisory explanation for a mutation-aware doctest
// survivor. This is a SEPARATE path from the four task-055 non-survivor flows.
// `validateContext`/`validatePrompt`/`run`/`Flow` are intentionally unchanged
// and still treat `explain_doctest_survivor` as their out-of-scope flow; the
// functions below own the survivor flow. AI stays advisory only: this reads
// deterministic `zentinel doctest --mutate` report evidence and never changes a
// survivor's status, the report, a snapshot, or any documentation.
// ===========================================================================

const RunnerEvidence = struct {
    status: []const u8,
    command: ?CommandEv,
    exit_code: ?i64,
    timed_out: bool,
    failure_kind: []const u8,
    stdout_excerpt: []const u8,
    stderr_excerpt: []const u8,
    failure_summary: []const u8,
    skip_reason: ?[]const u8,
};
const SourceCase = struct {
    doctest_case_id: ?[]const u8,
    file: []const u8,
    source_ref: ?[]const u8,
};
const MutationCase = struct {
    case_id: []const u8,
    mutant_id: []const u8,
    operator: []const u8,
    mutated_diff: []const []const u8,
    backend_stability: []const u8,
    runner_evidence: RunnerEvidence,
};
const SurvivorEvidence = struct {
    kind: []const u8 = "doctest_survivor",
    survivor_ref: []const u8,
    source_case: SourceCase,
    mutation_case: MutationCase,
};

/// Resolve `<survivor-ref>` against the selected mutation-aware doctest report.
/// Matches only a `survived` case whose `mutation.survivor_ref` is a non-null
/// `ds_` value equal to `ref`; killed, skipped, invalid, compile-error,
/// compiler-crash, and timeout documentation mutants never resolve.
pub fn resolveSurvivor(report: std.json.Value, ref: []const u8) ?std.json.Value {
    const cases = arr(get(report, "cases")) orelse return null;
    return uniqueCase(cases, ref, survivorRefIs);
}
/// A `survived` case whose non-null `mutation.survivor_ref` equals `ref`. The ref
/// must select exactly one such case, like every other ref (`uniqueCase`).
fn survivorRefIs(ref: []const u8, c: std.json.Value) bool {
    if (!eqStr(s(get(c, "status")), "survived")) return false;
    const mutation = present(get(c, "mutation")) orelse return false;
    const sref = optStr(present(get(mutation, "survivor_ref"))) orelse return false;
    return eqStr(sref, ref);
}

const backend_stabilities = [_][]const u8{ "stable", "experimental" };

/// Check the report fields a survivor explanation reads: the case id, the
/// mutation operator and the survivor ref must be plain one-line strings, the
/// anchor lines integers of at least `1`, the source case id a string, the
/// backend stability from its enum, and the mutated diff an array of strings.
fn checkSurvivorShape(case: std.json.Value) command.Failure!void {
    const mutation = present(get(case, "mutation")) orelse return error.AiReportInvalid;
    if (objOf(mutation) == null) return error.AiReportInvalid;
    _ = try echoedStr(get(case, "id"));
    _ = try echoedStr(get(case, "file"));
    _ = try echoedStr(get(case, "source_ref"));
    _ = try requiredOrdinal(get(case, "line_start"));
    _ = try requiredOrdinal(get(case, "line_end"));
    _ = try echoedStr(get(mutation, "survivor_ref"));
    _ = try echoedStr(get(mutation, "operator"));
    _ = try echoedStr(get(mutation, "mutant_id"));
    _ = try requiredStr(get(mutation, "doctest_case_id"));
    _ = try requiredEnum(get(mutation, "backend_stability"), &backend_stabilities);
    const diff = arr(get(mutation, "mutated_diff")) orelse return error.AiReportInvalid;
    for (diff) |line| if (line != .string) return error.AiReportInvalid;
}

fn readRunnerEvidence(arena: std.mem.Allocator, mutation: std.json.Value, patterns: []const []const u8, log: *context.RedactionLog) !RunnerEvidence {
    const re = present(get(mutation, "runner_evidence")) orelse return error.AiReportInvalid;
    const cmd = try readCommand(arena, get(re, "command"), patterns, log) orelse return error.AiReportInvalid;
    const status = try requiredStr(get(re, "status"));
    const timed_out = try requiredBool(get(re, "timed_out"));
    const failure_kind = try requiredStr(get(re, "failure_kind"));
    if (!inSet(status, &mutation_runner_statuses)) return error.AiReportInvalid;
    if (!inSet(failure_kind, &runner_failure_kinds)) return error.AiReportInvalid;
    const stdout_excerpt = try requiredStr(get(re, "stdout_excerpt"));
    const stderr_excerpt = try requiredStr(get(re, "stderr_excerpt"));
    const failure_summary = try requiredStr(get(re, "failure_summary"));
    const exit_code_value = get(re, "exit_code") orelse return error.AiReportInvalid;
    const skip_reason_value = get(re, "skip_reason") orelse return error.AiReportInvalid;
    if (skip_reason_value != .null and skip_reason_value != .string) return error.AiReportInvalid;
    return RunnerEvidence{
        .status = status,
        .command = cmd,
        .exit_code = switch (exit_code_value) {
            .integer => |n| n,
            .null => null,
            else => return error.AiReportInvalid,
        },
        .timed_out = timed_out,
        .failure_kind = failure_kind,
        .stdout_excerpt = try context.redactAndCapLogged(arena, stdout_excerpt, patterns, context.excerpt_limit, log),
        .stderr_excerpt = try context.redactAndCapLogged(arena, stderr_excerpt, patterns, context.excerpt_limit, log),
        .failure_summary = try context.redactAndCapLogged(arena, failure_summary, patterns, context.excerpt_limit, log),
        .skip_reason = if (optStr(skip_reason_value)) |sr| try context.redactField(arena, sr, patterns, log) else null,
    };
}

fn survivorMeta(case: std.json.Value) command.Failure!DoctestMeta {
    try checkSurvivorShape(case);
    return .{
        .id = try requiredStr(get(case, "id")),
        .file = try requiredStr(get(case, "file")),
        .line_start = try requiredOrdinal(get(case, "line_start")),
        .line_end = try requiredOrdinal(get(case, "line_end")),
        .source_ref = try requiredStr(get(case, "source_ref")),
        .block_refs = &.{},
        .kind = "mutation",
        .status = "survived",
    };
}

const SurvivorContextT = struct {
    schema_version: []const u8 = "zentinel.ai.doctest.context.v1",
    flow: []const u8 = "explain_doctest_survivor",
    created_by: []const u8 = "zentinel",
    provider_mode: []const u8,
    project: Project,
    doctest: DoctestMeta,
    evidence: SurvivorEvidence,
    privacy: Privacy,
};

/// Build the survivor context as a validated JSON value from a survived case.
pub fn buildSurvivorContextValue(arena: std.mem.Allocator, mode: Mode, case: std.json.Value, settings: Settings) !std.json.Value {
    return (try buildSurvivorContextKnown(arena, mode, case, settings)).value;
}

/// `buildContextKnown` for the survivor context.
fn buildSurvivorContextKnown(arena: std.mem.Allocator, mode: Mode, case: std.json.Value, settings: Settings) !Built {
    var first = context.RedactionLog.init(arena);
    _ = try buildSurvivorContextWith(arena, mode, case, settings, &first);
    const known = try first.knownSet();
    var log = context.RedactionLog.withKnown(arena, known);
    return .{ .value = try buildSurvivorContextWith(arena, mode, case, settings, &log), .known = known };
}

fn buildSurvivorContextWith(arena: std.mem.Allocator, mode: Mode, case: std.json.Value, settings: Settings, log_ptr: *context.RedactionLog) !std.json.Value {
    const patterns = settings.redact_patterns;
    const log = log_ptr;
    const mutation = present(get(case, "mutation")) orelse return error.DoctestSurvivorNotFound;
    try checkSurvivorShape(case);
    // Every report-sourced id/operator string under an untrusted --input-report is
    // routed through the same path-normalize + secret-scrub pass as .file/.source_ref,
    // so a path or secret smuggled in survivor_ref / doctest_case_id / case_id /
    // mutant_id / operator (whose validator prefix checks leave the suffix free) cannot
    // reach the provider, and redactions_applied stays truthful (mirroring the
    // same guard in the mutation AI flows).
    const ev = SurvivorEvidence{
        .survivor_ref = try context.redactField(arena, s(get(mutation, "survivor_ref")), patterns, log),
        .source_case = .{
            .doctest_case_id = try context.redactField(arena, try requiredStr(get(mutation, "doctest_case_id")), patterns, log),
            .file = try context.redactTokenField(arena, s(get(case, "file")), patterns, log),
            .source_ref = try context.redactField(arena, try requiredStr(get(case, "source_ref")), patterns, log),
        },
        .mutation_case = .{
            .case_id = try context.redactField(arena, s(get(case, "id")), patterns, log),
            .mutant_id = try context.redactField(arena, s(get(mutation, "mutant_id")), patterns, log),
            .operator = try context.redactField(arena, s(get(mutation, "operator")), patterns, log),
            // The mutated diff is source the AI is meant to see; path-normalize and
            // secret-scrub it (F-4) without redacting the code itself.
            .mutated_diff = try context.redactStrArray(arena, try requiredStrArray(arena, get(mutation, "mutated_diff")), patterns, log),
            // The report's own value from its enum, never a made-up `stable`.
            .backend_stability = try requiredEnum(get(mutation, "backend_stability"), &backend_stabilities),
            .runner_evidence = try readRunnerEvidence(arena, mutation, patterns, log),
        },
    };
    const meta = try redactedMeta(arena, try survivorMeta(case), patterns, log);
    const ctx = SurvivorContextT{
        .provider_mode = provider.modeName(mode),
        .project = try projectOf(arena, settings, null, patterns, log),
        .doctest = meta,
        .evidence = ev,
        .privacy = privacyOf(settings, log),
    };
    const bytes = try std.json.Stringify.valueAlloc(arena, ctx, .{ .whitespace = .indent_2 });
    return std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
}

/// Structural validator for the survivor `zentinel.ai.doctest.context.v1` value.
pub fn validateSurvivorContext(value: std.json.Value) ContextViolation {
    const obj = objOf(value) orelse return .not_object;
    // Privacy backstop first (docs/AI_CONTEXT_SCHEMA.md, Redaction Guarantee).
    if (context.holdsAbsolutePath(value)) return .absolute_path;
    if (!requireKeys(obj, &.{ "schema_version", "flow", "created_by", "provider_mode", "project", "doctest", "evidence", "privacy" })) return .missing_field;
    if (!enumOk(obj, "schema_version", &.{"zentinel.ai.doctest.context.v1"})) return .bad_enum;
    if (!enumOk(obj, "flow", &.{"explain_doctest_survivor"})) return .bad_enum;
    if (!enumOk(obj, "created_by", &.{"zentinel"})) return .bad_enum;
    if (!enumOk(obj, "provider_mode", &.{ "disabled", "stub", "local", "remote" })) return .bad_enum;

    const doctest = objOf(obj.get("doctest").?) orelse return .not_object;
    if (!requireKeys(doctest, &.{ "id", "file", "line_start", "line_end", "source_ref", "block_refs", "kind", "status" })) return .missing_field;
    if (!enumOk(doctest, "kind", &.{"mutation"})) return .bad_enum;
    if (!enumOk(doctest, "status", &.{"survived"})) return .bad_enum;
    const meta_violation = doctestMetaViolation(doctest);
    if (meta_violation != .ok) return meta_violation;

    const ev = objOf(obj.get("evidence").?) orelse return .not_object;
    if (!enumOk(ev, "kind", &.{"doctest_survivor"})) return .bad_evidence;
    if (!requireKeys(ev, &.{ "kind", "survivor_ref", "source_case", "mutation_case" })) return .bad_evidence;
    if (!std.mem.startsWith(u8, s(ev.get("survivor_ref")), "ds_")) return .bad_evidence;
    const sc = objOf(ev.get("source_case").?) orelse return .bad_evidence;
    if (!requireKeys(sc, &.{ "doctest_case_id", "file", "source_ref" })) return .bad_evidence;
    if (context.tokenHoldsAbsolutePath(sc, "file")) return .absolute_path;
    const mc = objOf(ev.get("mutation_case").?) orelse return .bad_evidence;
    if (!requireKeys(mc, &.{ "case_id", "mutant_id", "operator", "mutated_diff", "backend_stability", "runner_evidence" })) return .bad_evidence;
    if (!std.mem.startsWith(u8, s(mc.get("case_id")), "dm_")) return .bad_evidence;
    if (!std.mem.startsWith(u8, s(mc.get("mutant_id")), "m_")) return .bad_evidence;
    const re = objOf(mc.get("runner_evidence").?) orelse return .bad_evidence;
    if (!requireKeys(re, &.{ "status", "command", "exit_code", "timed_out", "failure_kind", "stdout_excerpt", "stderr_excerpt", "failure_summary", "skip_reason" })) return .bad_evidence;
    if (!enumOk(re, "status", &mutation_runner_statuses)) return .bad_evidence;
    if (!enumOk(re, "failure_kind", &runner_failure_kinds)) return .bad_evidence;
    const cmd = objOf(re.get("command").?) orelse return .bad_evidence;
    if (!requireKeys(cmd, &.{ "original", "argv", "cwd", "environment_policy", "shell" })) return .bad_evidence;
    if (!enumOk(cmd, "environment_policy", &.{"minimal"})) return .bad_evidence;
    switch (cmd.get("shell").?) {
        .bool => |shell| if (shell) return .bad_evidence,
        else => return .bad_evidence,
    }
    if (!commandPathsOk(cmd)) return .absolute_path;

    const project = objOf(obj.get("project").?) orelse return .not_object;
    if (!requireKeys(project, &.{ "name", "root_label", "zig_version", "zentinel_version" })) return .missing_field;
    const privacy = objOf(obj.get("privacy").?) orelse return .not_object;
    if (!requireKeys(privacy, &.{ "remote_allowed", "source_context_policy", "redactions_applied" })) return .missing_field;
    return .ok;
}

pub fn buildSurvivorPromptValue(arena: std.mem.Allocator, ctx: std.json.Value) !std.json.Value {
    const prompt = Prompt{
        .flow = "explain_doctest_survivor",
        .instructions = &prompt_instructions,
        .context = ctx,
        .response_schema = .{ .name = "zentinel.ai.explain.response.v1" },
    };
    const bytes = try std.json.Stringify.valueAlloc(arena, prompt, .{ .whitespace = .indent_2 });
    return std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{});
}

/// Validate the survivor prompt envelope.
pub fn validateSurvivorPrompt(value: std.json.Value) PromptViolation {
    const obj = objOf(value) orelse return .not_object;
    if (!requireKeys(obj, &.{ "schema_version", "flow", "instructions", "context", "response_schema" })) return .missing_field;
    if (!eqStr(s(obj.get("schema_version")), "zentinel.ai.prompt.v1")) return .bad_schema_version;
    if (!eqStr(s(obj.get("flow")), "explain_doctest_survivor")) return .bad_flow;
    const instr = arr(obj.get("instructions")) orelse return .no_instructions;
    if (instr.len == 0) return .no_instructions;
    const ctx = obj.get("context").?;
    const ctx_obj = objOf(ctx) orelse return .bad_context;
    if (!eqStr(s(ctx_obj.get("schema_version")), "zentinel.ai.doctest.context.v1")) return .unknown_context_schema;
    if (validateSurvivorContext(ctx) != .ok) return .bad_context;
    const rs = objOf(obj.get("response_schema").?) orelse return .bad_response_schema;
    if (!eqStr(s(rs.get("name")), "zentinel.ai.explain.response.v1")) return .bad_response_schema;
    return .ok;
}

fn stubSurvivorExplain(arena: std.mem.Allocator, case: std.json.Value, patterns: []const []const u8, known: ?*const redaction.KnownSet) redaction.Error!Response {
    const mutation = get(case, "mutation");
    // The report is untrusted: redact every field echoed into the rendered
    // advisory (summary + evidence refs) so a path- or secret-shaped survivor_ref/
    // id/operator cannot leak to stdout, matching stubExplain/stubSuggest (F-4).
    var sink = context.RedactionLog.withKnown(arena, known);
    const survivor_ref = try context.redactField(arena, s(getO(mutation, "survivor_ref")), patterns, &sink);
    const dm = try context.redactField(arena, s(get(case, "id")), patterns, &sink);
    const operator = try context.redactField(arena, s(getO(mutation, "operator")), patterns, &sink);
    const refs = try arena.alloc(EvidenceRef, 2);
    refs[0] = .{ .kind = "doctest_survivor", .ref = survivor_ref };
    refs[1] = .{ .kind = "mutation_case", .ref = dm };
    return .{ .explain = .{
        .classification = "doctest_survivor_missing_assertion",
        .confidence = "medium",
        .summary = try arena.print("Documentation mutant {s} ({s}) survived: the example does not assert the mutated behavior. Survivor ref {s}.", .{ dm, operator, survivor_ref }),
        .evidence_refs = refs,
        .next_action = "Strengthen the documentation example to assert the mutated behavior, then re-run zentinel doctest --mutate; do not mark the survivor equivalent, killed, or skipped without human review.",
    } };
}

pub const SurvivorInput = struct {
    survivor_ref: ?[]const u8,
    provider_override: ?Mode,
    /// Report bytes; null means the report could not be loaded, for the reason
    /// in `report_problem` (unset: it is missing).
    report_json: ?[]const u8,
    report_problem: ?command.ReportProblem = null,
    settings: Settings,
};

/// Advisory survivor explanation. Reads the deterministic mutation-aware doctest
/// report, resolves the `ds_` survivor ref, builds + validates the context and
/// prompt, runs the deterministic stub, validates the explain response, and
/// renders it. Never writes a report, status, snapshot, or documentation.
pub fn runSurvivor(arena: std.mem.Allocator, input: SurvivorInput, format: Format) RunError!Outcome {
    const mode = try command.resolveProvider(input.settings, input.provider_override);
    const bytes = try command.reportBytes(input.report_json, input.report_problem);
    const report = try command.parseReport(arena, bytes, "cases");
    try checkDoctestHeader(report);
    const ref = input.survivor_ref orelse return error.DoctestSurvivorNotFound;
    const case = resolveSurvivor(report, ref) orelse return error.DoctestSurvivorNotFound;
    try checkSurvivorShape(case);

    const built = buildSurvivorContextKnown(arena, mode, case, input.settings) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        // A missing, ill-typed or out-of-range report value.
        error.AiReportInvalid => return error.AiReportInvalid,
        error.DoctestSurvivorNotFound => return error.DoctestSurvivorNotFound,
        // Redaction could not be applied (fail closed).
        else => return error.AiContextInvalid,
    };
    if (validateSurvivorContext(built.value) != .ok) return error.AiContextInvalid;
    const prompt = buildSurvivorPromptValue(arena, built.value) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.AiContextInvalid,
    };
    if (validateSurvivorPrompt(prompt) != .ok) return error.AiContextInvalid;

    const response = stubSurvivorExplain(arena, case, input.settings.redact_patterns, built.known) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RedactionFailed => return error.AiContextInvalid,
    };
    const json = try responseJson(arena, response);
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch return error.AiResponseInvalid;
    if (command.validateExplainResponseQuoting(value, .any, try command.quotedValues(arena, built.value)) != .ok) return error.AiResponseInvalid;

    const body = switch (format) {
        .json => json,
        .text => try renderText(arena, response),
    };
    return .{ .exit_code = 0, .body = body, .format = format, .provider_mode = mode };
}
