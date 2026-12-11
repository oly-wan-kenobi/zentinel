// Layer: deterministic_core
//
// Advisory AI command engine (docs/AI_PROMPT_CONTRACTS.md, docs/CLI_SPEC.md).
// Owns the deterministic plumbing behind `zentinel explain`, `zentinel suggest`,
// and `zentinel review-tests`: provider resolution from config + CLI override,
// read-only mutation-report parsing, durable/display mutant-ref resolution scoped
// to the selected report, construction of the `zentinel.ai.prompt.v1` request
// envelope (embedding a validated `zentinel.ai.context.v1` payload), a
// deterministic stub provider, response-schema validation with safety checks, and
// text/JSON rendering. The AI surface is advisory only: nothing here ever sets a
// mutant status, a report status, or any deterministic result field. The provider
// receives only the redacted, bounded context; malformed or unsafe model output is
// rejected deterministically and never alters a report.
const std = @import("std");
const context = @import("context.zig");
const provider = @import("provider.zig");
const redaction = @import("redaction.zig");
const zig_policy = @import("../zig_version.zig");
const config = @import("../config.zig");

pub const Mode = provider.Mode;

/// Default mutation-AI report path when `--input-report` is omitted (docs/CLI_SPEC.md).
pub const default_report_path = default_report_dir ++ "/report.json";
/// The default `report.output_dir` (docs/CONFIG_SPEC.md). Without
/// `--input-report`, the mutation AI commands read
/// `<report.output_dir>/report.json`, the report `run` wrote.
pub const default_report_dir = "zig-out/zentinel";

/// Default redaction patterns mirrored from config (docs/CONFIG_SPEC.md). Used by
/// the CLI adapter when no config file is present.
pub const default_redact_patterns = [_][]const u8{ "(?i)api[_-]?key", "(?i)token" };

/// Mandatory prompt-safety instructions (docs/AI_PROMPT_CONTRACTS.md, Prompt Safety).
const prompt_instructions = [_][]const u8{
    "Use only provided context.",
    "Do not infer unavailable source.",
    "Do not decide whether the mutant is equivalent.",
    "Return JSON only.",
};

pub const Flow = enum { explain, suggest, review_tests };

pub fn flowName(flow: Flow) []const u8 {
    return switch (flow) {
        .explain => "explain",
        .suggest => "suggest",
        .review_tests => "review_tests",
    };
}

pub fn responseSchemaName(flow: Flow) []const u8 {
    return switch (flow) {
        .explain => "zentinel.ai.explain.response.v1",
        .suggest => "zentinel.ai.suggest.response.v1",
        .review_tests => "zentinel.ai.review_tests.response.v1",
    };
}

fn parseFlow(name: []const u8) ?Flow {
    if (eqStr(name, "explain")) return .explain;
    if (eqStr(name, "suggest")) return .suggest;
    if (eqStr(name, "review_tests")) return .review_tests;
    return null;
}

/// AI-only command failures. These never fail a deterministic mutation run; the
/// CLI adapter maps each to its documented `ZNTL_AI_*` code (docs/FAILURE_MODES.md).
/// Each names ONE cause, so a diagnostic never blames the provider for a problem
/// in the report, or a missing file for one that is merely too large:
///
///   * `AiReportNotFound` / `AiReportUnreadable` / `AiReportTooLarge` -- the
///     report file could not be loaded (see `ReportProblem`).
///   * `AiReportInvalid` -- the report loaded but is not a well-formed zentinel
///     report (not JSON, wrong shape, a value outside its documented domain).
///   * `AiContextInvalid` -- the redacted context or prompt built from the report
///     failed the local schema gate, or redaction could not be applied. Nothing
///     is sent to a provider.
///   * `AiResponseInvalid` -- the PROVIDER's response failed validation.
pub const Failure = error{
    AiDisabled,
    /// `[ai] enabled = true` with no provider selected (`ai.provider` omitted
    /// or `disabled`) and no `--ai-provider`: still `ZNTL_AI_DISABLED`, but its
    /// message names the missing provider instead of asking to enable AI.
    AiProviderNotSelected,
    AiProviderNotAllowed,
    AiProviderUnavailable,
    AiReportNotFound,
    AiReportUnreadable,
    AiReportTooLarge,
    AiReportInvalid,
    AiTargetNotFound,
    AiContextInvalid,
    AiResponseInvalid,
};

pub const RunError = Failure || error{OutOfMemory};

pub fn failureToken(err: Failure) []const u8 {
    return switch (err) {
        error.AiDisabled, error.AiProviderNotSelected => "ZNTL_AI_DISABLED",
        error.AiProviderNotAllowed => "ZNTL_AI_PROVIDER_NOT_ALLOWED",
        error.AiProviderUnavailable => "ZNTL_AI_PROVIDER_UNAVAILABLE",
        error.AiReportNotFound => "ZNTL_AI_REPORT_NOT_FOUND",
        error.AiReportUnreadable => "ZNTL_AI_REPORT_UNREADABLE",
        error.AiReportTooLarge => "ZNTL_AI_REPORT_TOO_LARGE",
        error.AiReportInvalid => "ZNTL_AI_REPORT_INVALID",
        error.AiTargetNotFound => "ZNTL_AI_TARGET_NOT_FOUND",
        error.AiContextInvalid => "ZNTL_AI_CONTEXT_INVALID",
        error.AiResponseInvalid => "ZNTL_AI_RESPONSE_INVALID",
    };
}

/// The human-readable half of an AI diagnostic (`error[<token>]: <message>`).
/// One fixed sentence per failure so CLI output stays deterministic. The
/// disabled message is the one docs/CLI_SPEC.md documents.
pub fn failureMessage(err: Failure) []const u8 {
    return switch (err) {
        error.AiDisabled => "AI assistance is disabled. Enable [ai] in zentinel.toml or pass an explicit provider.",
        error.AiProviderNotSelected => "AI assistance is enabled but no provider is selected. Set ai.provider in zentinel.toml or pass --ai-provider.",
        error.AiProviderNotAllowed => "the remote AI provider requires ai.remote_allowed = true in zentinel.toml",
        error.AiProviderUnavailable => "the selected AI provider mode has no adapter in this version; only the deterministic stub provider is available",
        error.AiReportNotFound => "the selected report does not exist; produce it first or pass --input-report <path>",
        error.AiReportUnreadable => "the selected report exists but could not be read",
        error.AiReportTooLarge => "the selected report exceeds the advisory AI report size limit (" ++ report_size_limit_label ++ ")",
        error.AiReportInvalid => "the selected report is not a well-formed zentinel report",
        error.AiTargetNotFound => "the requested mutant does not resolve to exactly one mutant in the selected report",
        error.AiContextInvalid => "the AI context built from the report failed validation; nothing was sent to a provider",
        error.AiResponseInvalid => "the AI provider response failed validation and was discarded",
    };
}

/// AI-only failures are usage/advisory failures; deterministic reports are never
/// affected, so they share the CLI usage exit code.
pub fn failureExit(err: Failure) u8 {
    _ = failureToken(err); // exhaustiveness guard
    return 2;
}

/// Upper bound on the report an advisory AI command loads, in bytes. A real
/// mutation report is a few KiB per mutant, so this is far above any report
/// zentinel writes while still bounding what an untrusted `--input-report` can
/// make the command allocate.
pub const report_size_limit: usize = 256 << 20;
const report_size_limit_label = "256 MiB";

/// Why a report could not be loaded. The CLI adapter classifies its read error
/// with `reportProblemFromReadError`; the engines turn it into the matching
/// `Failure` so the four causes never collapse into "not found".
pub const ReportProblem = enum {
    missing,
    unreadable,
    too_large,

    pub fn failure(self: ReportProblem) Failure {
        return switch (self) {
            .missing => error.AiReportNotFound,
            .unreadable => error.AiReportUnreadable,
            .too_large => error.AiReportTooLarge,
        };
    }
};

/// Classify a failed report read. Only a missing file is "not found"; a file
/// over `report_size_limit` is too large; anything else (permission denied, a
/// directory, an I/O error) is unreadable.
pub fn reportProblemFromReadError(err: anyerror) ReportProblem {
    return switch (err) {
        error.FileNotFound => .missing,
        error.StreamTooLong, error.FileTooBig => .too_large,
        else => .unreadable,
    };
}

/// Classify a report path by what it is: only a regular file is a report. A
/// named pipe or a device would block the read (or never end it), and a
/// directory cannot be read, so each is unreadable before any read starts.
pub fn reportProblemFromKind(kind: std.Io.File.Kind) ?ReportProblem {
    return if (kind == .file) null else .unreadable;
}

/// Parse report bytes into a JSON value whose top level is an object carrying
/// the array `list_key` (`mutants` for a mutation report, `cases` for a doctest
/// report). Anything else is `AiReportInvalid`.
pub fn parseReport(arena: std.mem.Allocator, bytes: []const u8, list_key: []const u8) Failure!std.json.Value {
    const report = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch return error.AiReportInvalid;
    const obj = objOf(report) orelse return error.AiReportInvalid;
    const list = obj.get(list_key) orelse return error.AiReportInvalid;
    if (list != .array) return error.AiReportInvalid;
    return report;
}

pub const Settings = struct {
    ai_enabled: bool,
    config_mode: Mode,
    remote_allowed: bool,
    redact_patterns: []const []const u8 = &.{},
    /// The project the context names: `project.name`, else the project root
    /// directory's name (`projectNameWithoutConfig`), never the tool's.
    project_name: []const u8 = config.default_project_name,
    zig_version: []const u8 = zig_policy.supported_version,
    zentinel_version: []const u8 = "0.0.0",
    /// Configured source-context window (`ai.source_context_lines`): lines before/
    /// after the mutation declared in the AI context. Default matches config.
    source_context_lines: u32 = 4,
    /// Reads the mutated file for the context's source snippet. The adapter
    /// supplies it; without one (or when it cannot read the file) the context
    /// carries no source and its policy is `none`.
    source_reader: ?SourceReader = null,
};

/// Read access to project source, injected by the CLI adapter so the engine
/// stays free of I/O. `read` returns the file's bytes, or null when the file
/// cannot be read as project source (outside the root, through a symlink, not
/// a regular file, over the source read limit, missing).
pub const SourceReader = struct {
    ptr: *const anyopaque,
    readFn: *const fn (ptr: *const anyopaque, arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?[]const u8,

    pub fn read(self: SourceReader, arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?[]const u8 {
        return self.readFn(self.ptr, arena, path);
    }
};

/// Whether a report's mutant `file` names a file the context may show source
/// from: a relative `.zig` path with no `..` segment, no root, drive, `~`,
/// backslash or control character. The report is untrusted, so this is
/// checked before the adapter is asked; the adapter also keeps the read
/// inside the project root and off symlinks.
pub fn sourcePathEligible(path: []const u8) bool {
    if (!std.mem.endsWith(u8, path, ".zig") or path.len == ".zig".len) return false;
    if (path[0] == '/' or path[0] == '~') return false;
    if (std.mem.findScalar(u8, path, '\\') != null or std.mem.findScalar(u8, path, ':') != null) return false;
    if (hasControlChars(path, false)) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| if (std.mem.eql(u8, seg, "..")) return false;
    return true;
}

/// Lines of context on each side of a mutated span: the configured window,
/// cut so the snippet (the span's lines plus both windows) stays within
/// `context.list_limit` lines.
pub fn sourceWindow(configured: u32, span: context.Span) u32 {
    const span_lines: u64 = if (span.line_end >= span.line_start) span.line_end - span.line_start + 1 else 1;
    if (span_lines >= context.list_limit) return 0;
    return @intCast(@min(configured, (context.list_limit - span_lines) / 2));
}

/// The source lines a context shows for a mutant: every line the span
/// touches, with `window` lines before and after (fewer at the start or end of
/// the file), split at `\n` with a trailing `\r` dropped. Null when `source`
/// does not hold the report's span: the bytes at `byte_start..byte_end` must
/// be the mutant's `original` and the span must start on `line_start`, so a
/// file edited since the run shows nothing rather than the wrong lines.
pub fn sourceSnippet(arena: std.mem.Allocator, source: []const u8, span: context.Span, original: []const u8, window: u32) std.mem.Allocator.Error!?[]const []const u8 {
    if (span.byte_end < span.byte_start or span.byte_end > source.len) return null;
    const start: usize = @intCast(span.byte_start);
    const end: usize = @intCast(span.byte_end);
    if (!std.mem.eql(u8, source[start..end], original)) return null;
    if (1 + std.mem.count(u8, source[0..start], "\n") != span.line_start) return null;
    if (1 + std.mem.count(u8, source[start..end], "\n") > context.list_limit) return null;

    var lo: usize = if (std.mem.findScalarLast(u8, source[0..start], '\n')) |i| i + 1 else 0;
    var hi: usize = std.mem.findScalarPos(u8, source, end, '\n') orelse source.len;
    var n: u32 = 0;
    while (n < window and lo > 0) : (n += 1) {
        lo = if (std.mem.findScalarLast(u8, source[0 .. lo - 1], '\n')) |i| i + 1 else 0;
    }
    n = 0;
    // A newline that ends the file starts no further line.
    while (n < window and hi + 1 < source.len) : (n += 1) {
        hi = std.mem.findScalarPos(u8, source, hi + 1, '\n') orelse source.len;
    }
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, source[lo..hi], '\n');
    while (it.next()) |line| {
        try lines.append(arena, if (std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line);
    }
    return lines.items;
}

/// The project name an AI context carries when no `zentinel.toml` exists:
/// what an omitted `project.name` gives (docs/CONFIG_SPEC.md), the project
/// root directory's basename, and `config.default_project_name` only when no
/// basename is available. Never the tool's own name.
pub fn projectNameWithoutConfig(root_basename: ?[]const u8) []const u8 {
    const base = root_basename orelse return config.default_project_name;
    return if (base.len == 0) config.default_project_name else base;
}

/// Resolve the effective provider mode from normalized config plus an optional
/// command-local `--ai-provider` override. An override is explicit opt-in for the
/// invocation; with no override the mode comes from config when AI is enabled and
/// is `disabled` otherwise. `disabled` is a deterministic AI-disabled failure:
/// `AiProviderNotSelected` when config enables AI but selects no provider,
/// `AiDisabled` otherwise. `remote` requires `remote_allowed`.
pub fn resolveMode(settings: Settings, override: ?Mode) Failure!Mode {
    const effective: Mode = override orelse blk: {
        if (!settings.ai_enabled) return error.AiDisabled;
        if (settings.config_mode == .disabled) return error.AiProviderNotSelected;
        break :blk settings.config_mode;
    };
    switch (effective) {
        .disabled => return error.AiDisabled,
        .remote => {
            if (!settings.remote_allowed) return error.AiProviderNotAllowed;
            return .remote;
        },
        .stub, .local => return effective,
    }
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
fn optString(v: ?std.json.Value) ?[]const u8 {
    if (v) |x| return switch (x) {
        .string => |t| t,
        else => null,
    };
    return null;
}

fn requiredBool(v: ?std.json.Value) Failure!bool {
    const x = v orelse return error.AiReportInvalid;
    return switch (x) {
        .bool => |b| b,
        else => error.AiReportInvalid,
    };
}

fn requiredString(v: ?std.json.Value) Failure![]const u8 {
    return optString(v) orelse error.AiReportInvalid;
}

/// A report string that must be one of the values its schema enum lists.
fn requiredEnum(v: ?std.json.Value, set: []const []const u8) Failure![]const u8 {
    const text = try requiredString(v);
    if (!inSet(text, set)) return error.AiReportInvalid;
    return text;
}

/// A required report object.
fn requiredObject(v: ?std.json.Value) Failure!std.json.Value {
    const x = v orelse return error.AiReportInvalid;
    if (objOf(x) == null) return error.AiReportInvalid;
    return x;
}

/// A report array whose every element is a string.
fn checkStrArray(v: ?std.json.Value) Failure!void {
    for (arrOf(v) orelse return error.AiReportInvalid) |it| if (it != .string) return error.AiReportInvalid;
}

/// A required report array of strings (`diff`, `equivalent_risks`). An element
/// of another type is an invalid report, never read as "".
fn requiredStrArray(arena: std.mem.Allocator, v: ?std.json.Value) (Failure || error{OutOfMemory})![]const []const u8 {
    const items = arrOf(v) orelse return error.AiReportInvalid;
    const buf = try arena.alloc([]const u8, items.len);
    for (items, 0..) |it, idx| buf[idx] = switch (it) {
        .string => |t| t,
        else => return error.AiReportInvalid,
    };
    return buf;
}

/// A report `skip_reason`: a non-empty string when its status is `skipped`,
/// `null` otherwise, and present either way (schemas/report.v1.schema.json).
fn reportSkipReason(skipped: bool, v: ?std.json.Value) Failure!?[]const u8 {
    const x = v orelse return error.AiReportInvalid;
    if (skipped) {
        const text = optString(x) orelse return error.AiReportInvalid;
        if (text.len == 0) return error.AiReportInvalid;
        return text;
    }
    if (x != .null) return error.AiReportInvalid;
    return null;
}

/// A report field that is an integer or absent/null. A present value of any
/// other type (a float, a string, a number too large for i64) is an invalid
/// report: silently reading it as "no value" would put evidence in the context
/// that the report never recorded.
fn optIntStrict(v: ?std.json.Value) Failure!?i64 {
    const x = v orelse return null;
    return switch (x) {
        .null => null,
        .integer => |n| n,
        else => error.AiReportInvalid,
    };
}

/// A report byte offset: a non-negative integer, 0 when absent.
fn reportU64(v: ?std.json.Value) Failure!u64 {
    const n = (try optIntStrict(v)) orelse return 0;
    if (n < 0) return error.AiReportInvalid;
    return @intCast(n);
}

/// True when `text` holds a control character: any C0 byte, DEL, or a C1
/// control encoded as UTF-8. No report field zentinel echoes and no advisory
/// text legitimately contains one outside `\n`/`\t`; in a terminal they move
/// the cursor, recolor or erase output, or forge extra lines.
pub fn hasControlChars(text: []const u8, allow_newline_tab: bool) bool {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '\n' or c == '\t') {
            if (!allow_newline_tab) return true;
            continue;
        }
        if (c < 0x20 or c == 0x7f) return true;
        if (c == 0xc2 and i + 1 < text.len and text[i + 1] >= 0x80 and text[i + 1] <= 0x9f) return true;
    }
    return false;
}

/// True for a durable mutant id as the report and AI schemas define it:
/// `^m_[A-Za-z0-9]+$` (one definition, shared with the context gate).
pub const validMutantId = context.isMutantId;

/// A report line, column or display id: a required integer >= 1 that fits u32,
/// exactly as schemas/report.v1.schema.json declares it. The report is untrusted
/// (`--input-report`), so an absent, non-integer, zero, negative or out-of-range
/// value is an invalid report -- never a panicking `@intCast`, a silent wrap, or
/// a made-up 0 that the context gate would then blame on the context.
fn reportOrdinal(v: ?std.json.Value) Failure!u32 {
    const n = (try optIntStrict(v)) orelse return error.AiReportInvalid;
    if (n < 1 or n > std.math.maxInt(u32)) return error.AiReportInvalid;
    return @intCast(n);
}
fn arrOf(v: ?std.json.Value) ?[]std.json.Value {
    if (v) |x| return switch (x) {
        .array => |a| a.items,
        else => null,
    };
    return null;
}

// --- Mutant reference resolution -------------------------------------------

/// Parse a display-id ref: decimal digits only, no sign, no `_` separator, no
/// leading zero, and at least 1 -- exactly how a report prints a display id.
/// `std.fmt.parseInt` alone would also accept `+1`, `01` and `1_0`.
fn parseDisplayRef(ref: []const u8) ?i64 {
    if (ref.len == 0 or ref.len > 10 or ref[0] == '0') return null;
    for (ref) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(i64, ref, 10) catch null;
}

/// Resolve `<mutant-ref>` against the selected report only. A `m_`-prefixed ref
/// matches a durable id; any other ref must be a report-local display id
/// (`parseDisplayRef`). Display ids are scoped to this report, so an id from
/// another report simply does not resolve. The ref must select EXACTLY ONE
/// mutant: a mutant with no integer `display_id` never matches a display ref, and
/// a ref that matches several mutants (a malformed report with duplicate ids) is
/// ambiguous and does not resolve.
pub fn resolveMutant(report: std.json.Value, ref: []const u8) ?std.json.Value {
    const mutants = arrOf(get(report, "mutants")) orelse return null;
    const display: ?i64 = if (std.mem.startsWith(u8, ref, "m_")) null else (parseDisplayRef(ref) orelse return null);
    var found: ?std.json.Value = null;
    for (mutants) |m| {
        const matches = if (display) |want| blk: {
            const v = get(m, "display_id") orelse break :blk false;
            break :blk v == .integer and v.integer == want;
        } else blk: {
            const id = optString(get(m, "id")) orelse break :blk false;
            break :blk eqStr(id, ref);
        };
        if (!matches) continue;
        if (found != null) return null;
        found = m;
    }
    return found;
}

// The report enums an AI command reads (schemas/report.v1.schema.json).
const report_schema_version = "zentinel.report.v1";
const result_statuses = [_][]const u8{ "killed", "survived", "compile_error", "compiler_crash", "timeout", "skipped", "invalid" };
const baseline_statuses = [_][]const u8{ "passed", "failed", "not_run" };
const backends = [_][]const u8{ "ast", "zir" };
const backend_stabilities = [_][]const u8{ "stable", "experimental" };
const operator_stabilities = [_][]const u8{ "stable", "preview", "experimental" };
const expected_compiles = [_][]const u8{ "compiles", "may_fail", "must_fail" };
const build_modes = [_][]const u8{ "Debug", "ReleaseSafe", "ReleaseFast", "ReleaseSmall" };
const command_statuses = [_][]const u8{ "passed", "failed", "compiler_crash", "timeout", "skipped" };
const failure_kinds = [_][]const u8{ "none", "compile_error", "test_failure", "compiler_crash", "timeout", "skipped" };
const selection_strategies = [_][]const u8{ "all", "same_file", "same_file_then_package", "impact_graph" };

/// Check the report-level fields an AI command reads: the report's
/// `schema_version` (a doctest report, or a future version, is not a mutation
/// report), the versions the context names, and the baseline status. A missing
/// or foreign value is an invalid report, never replaced by a default.
pub fn checkReportHeader(report: std.json.Value) Failure!void {
    if (!eqStr(try requiredString(get(report, "schema_version")), report_schema_version)) return error.AiReportInvalid;
    const run_info = try requiredObject(get(report, "run"));
    _ = try requiredString(get(run_info, "zig_version"));
    _ = try requiredString(get(run_info, "zentinel_version"));
    _ = try baselineStatusFor(report);
}

/// The deterministic result status of a report mutant, or `AiReportInvalid` when
/// the mutant has no `result` object or its status is outside the report enum.
fn mutantStatus(mutant: std.json.Value) Failure![]const u8 {
    const result = try requiredObject(get(mutant, "result"));
    return requiredEnum(get(result, "status"), &result_statuses);
}

/// The `failure_kind` values the report schema pairs with a command status.
fn failureKindFits(status: []const u8, kind: []const u8) bool {
    if (eqStr(status, "passed")) return eqStr(kind, "none");
    if (eqStr(status, "failed")) return eqStr(kind, "compile_error") or eqStr(kind, "test_failure");
    return eqStr(status, kind); // compiler_crash, timeout, skipped
}

/// A report `evidence` object: its two excerpts and its summary are strings.
fn checkEvidence(v: ?std.json.Value) Failure!void {
    const ev = try requiredObject(v);
    inline for (.{ "stdout_excerpt", "stderr_excerpt", "failure_summary" }) |key| {
        _ = try requiredString(get(ev, key));
    }
}

/// Check one `result.commands[]` entry against the report schema: a structured
/// command whose `argv[0]` is a non-empty string, the `mutant` phase, a status
/// and a failure kind from their enums that the schema pairs, an integer or
/// null exit code, and the evidence and skip reason every command carries.
fn checkCommandResult(item: std.json.Value) Failure!void {
    _ = try requiredObject(item);
    const cmd = try requiredObject(get(item, "command"));
    _ = try requiredString(get(cmd, "original"));
    const argv = arrOf(get(cmd, "argv")) orelse return error.AiReportInvalid;
    if (argv.len == 0) return error.AiReportInvalid;
    for (argv) |arg| if (arg != .string) return error.AiReportInvalid;
    if (argv[0].string.len == 0) return error.AiReportInvalid;
    _ = try requiredString(get(cmd, "cwd"));
    _ = try requiredEnum(get(cmd, "environment_policy"), &.{"minimal"});
    if (try requiredBool(get(cmd, "shell"))) return error.AiReportInvalid;
    _ = try requiredEnum(get(item, "phase"), &.{"mutant"});
    const status = try requiredEnum(get(item, "status"), &command_statuses);
    const kind = try requiredEnum(get(item, "failure_kind"), &failure_kinds);
    if (!failureKindFits(status, kind)) return error.AiReportInvalid;
    _ = try optIntStrict(get(item, "exit_code") orelse return error.AiReportInvalid);
    _ = try requiredBool(get(item, "timed_out"));
    try checkEvidence(get(item, "evidence"));
    _ = try reportSkipReason(eqStr(status, "skipped"), get(item, "skip_reason"));
}

/// Check every report field an advisory answer or its context reads for one
/// mutant, against schemas/report.v1.schema.json: a durable id matching the
/// schema pattern; a display id; the backend, stabilities and expected-compile
/// value from their enums; a non-empty `file` and `operator` free of control
/// characters; the original, replacement and diff lines as strings; the span;
/// the result's status, mode, phase, evidence, skip reason and every command;
/// and the test-selection strategy. A real report always satisfies this; a
/// hand-edited or foreign `--input-report` that does not is rejected as an
/// invalid report before anything is built from it, so no value is defaulted
/// and no schema violation reaches the context gate.
fn checkMutantShape(mutant: std.json.Value) Failure!void {
    if (objOf(mutant) == null) return error.AiReportInvalid;
    const id = optString(get(mutant, "id")) orelse return error.AiReportInvalid;
    // An id, file or operator is carried whole, never cut, so one longer than
    // a context string may be is not a value zentinel wrote.
    if (!validMutantId(id) or id.len > context.text_limit) return error.AiReportInvalid;
    _ = try reportOrdinal(get(mutant, "display_id"));
    inline for (.{ "file", "operator" }) |key| {
        const text = optString(get(mutant, key)) orelse return error.AiReportInvalid;
        if (text.len == 0 or text.len > context.text_limit or hasControlChars(text, false)) return error.AiReportInvalid;
    }
    _ = try requiredEnum(get(mutant, "backend"), &backends);
    _ = try requiredEnum(get(mutant, "backend_stability"), &backend_stabilities);
    _ = try requiredEnum(get(mutant, "operator_stability"), &operator_stabilities);
    _ = try requiredEnum(get(mutant, "expected_compile"), &expected_compiles);
    _ = try requiredString(get(mutant, "original"));
    _ = try requiredString(get(mutant, "replacement"));
    const diff = arrOf(get(mutant, "diff")) orelse return error.AiReportInvalid;
    for (diff) |line| if (line != .string) return error.AiReportInvalid;
    _ = try readSpan(get(mutant, "span"));

    const status = try mutantStatus(mutant);
    const result = get(mutant, "result").?;
    _ = try requiredEnum(get(result, "mode"), &build_modes);
    _ = try requiredEnum(get(result, "phase"), &.{"mutant"});
    try checkEvidence(get(result, "evidence"));
    _ = try reportSkipReason(eqStr(status, "skipped"), get(result, "skip_reason"));
    const commands = arrOf(get(result, "commands")) orelse return error.AiReportInvalid;
    for (commands) |item| try checkCommandResult(item);

    const selection = try requiredObject(get(mutant, "test_selection"));
    _ = try requiredEnum(get(selection, "strategy"), &selection_strategies);
    for (arrOf(get(selection, "selected")) orelse return error.AiReportInvalid) |t| try checkSelectedTest(t);
    const advisory = try requiredObject(get(mutant, "advisory"));
    try checkStrArray(get(advisory, "equivalent_risks"));
}

/// A `test_selection.selected` entry: a non-empty `file` no longer than a
/// context string, a string `name` (empty for an anonymous `test { }`), and a
/// line of at least 1.
fn checkSelectedTest(t: std.json.Value) Failure!void {
    _ = try requiredObject(t);
    const file = try requiredString(get(t, "file"));
    if (file.len == 0 or file.len > context.text_limit) return error.AiReportInvalid;
    _ = try requiredString(get(t, "name"));
    _ = try reportOrdinal(get(t, "line"));
}

fn firstSurvivor(report: std.json.Value) ?std.json.Value {
    const mutants = arrOf(get(report, "mutants")) orelse return null;
    for (mutants) |m| if (eqStr(s(getO(get(m, "result"), "status")), "survived")) return m;
    return null;
}

/// Check every mutant a review reads: each needs a valid result status, and each
/// survivor and each killed example (the mutants a review context carries)
/// the full `checkMutantShape`.
fn checkReviewShape(arena: std.mem.Allocator, report: std.json.Value) (Failure || error{OutOfMemory})!void {
    const mutants = arrOf(get(report, "mutants")) orelse return error.AiReportInvalid;
    for (mutants) |m| {
        const status = try mutantStatus(m);
        if (eqStr(status, "survived")) try checkMutantShape(m);
    }
    for (try killedExamples(arena, report)) |m| try checkMutantShape(m);
}

/// The killed mutants a review context shows for comparison: for each
/// operator that has a survivor, in the order survivors first use it, the
/// first killed mutant with that operator. At most `context.list_limit`.
fn killedExamples(arena: std.mem.Allocator, report: std.json.Value) error{OutOfMemory}![]const std.json.Value {
    const mutants = arrOf(get(report, "mutants")) orelse return &.{};
    var operators: std.ArrayList([]const u8) = .empty;
    for (mutants) |m| {
        if (!eqStr(s(getO(get(m, "result"), "status")), "survived")) continue;
        const op = s(get(m, "operator"));
        if (!inSet(op, operators.items)) try operators.append(arena, op);
    }
    var out: std.ArrayList(std.json.Value) = .empty;
    for (operators.items) |op| {
        if (out.items.len == context.list_limit) break;
        for (mutants) |m| {
            if (eqStr(s(getO(get(m, "result"), "status")), "killed") and eqStr(s(get(m, "operator")), op)) {
                try out.append(arena, m);
                break;
            }
        }
    }
    return out.items;
}

// --- Prompt request envelope -----------------------------------------------

const ResponseSchemaRef = struct { name: []const u8 };

const Prompt = struct {
    schema_version: []const u8 = "zentinel.ai.prompt.v1",
    flow: []const u8,
    instructions: []const []const u8,
    context: context.Context,
    response_schema: ResponseSchemaRef,
};

fn readSpan(v: ?std.json.Value) Failure!context.Span {
    return .{
        // byte_start/byte_end are u64: any non-negative i64 fits. A present
        // value that is not a non-negative integer (a float, or a number too
        // large for i64) is an invalid report rather than a silent 0. Lines and
        // columns are 1-based and required.
        .byte_start = try reportU64(getO(v, "byte_start")),
        .byte_end = try reportU64(getO(v, "byte_end")),
        .line_start = try reportOrdinal(getO(v, "line_start")),
        .column_start = try reportOrdinal(getO(v, "column_start")),
        .line_end = try reportOrdinal(getO(v, "line_end")),
        .column_end = try reportOrdinal(getO(v, "column_end")),
    };
}

fn redactedEvidence(arena: std.mem.Allocator, ev: ?std.json.Value, patterns: []const []const u8, log: *context.RedactionLog) (redaction.Error || Failure)!context.Evidence {
    try checkEvidence(ev);
    return .{
        .stdout_excerpt = try context.redactAndCapLogged(arena, s(getO(ev, "stdout_excerpt")), patterns, context.excerpt_limit, log),
        .stderr_excerpt = try context.redactAndCapLogged(arena, s(getO(ev, "stderr_excerpt")), patterns, context.excerpt_limit, log),
        .failure_summary = try context.redactAndCapLogged(arena, s(getO(ev, "failure_summary")), patterns, context.excerpt_limit, log),
    };
}

fn redactedArgv(arena: std.mem.Allocator, argv_value: ?std.json.Value, patterns: []const []const u8, log: *context.RedactionLog) (redaction.Error || Failure)![]const []const u8 {
    const argv = arrOf(argv_value) orelse return error.AiReportInvalid;
    if (argv.len == 0) return error.AiReportInvalid;
    const raw = try arena.alloc([]const u8, argv.len);
    for (argv, 0..) |arg, i| raw[i] = switch (arg) {
        .string => |t| t,
        else => return error.AiReportInvalid,
    };
    // Each argv element is one value, so an absolute path inside it is
    // normalized whole (`-I/abs/include`, a directory name with a space), and
    // the value of a labeled flag (`--token`, then its value) is redacted.
    // The context keeps the first `list_limit` elements, each cut to
    // `text_limit` bytes once redacted.
    const redacted = try context.redactArgv(arena, raw[0..@min(raw.len, context.list_limit)], patterns, log);
    const out = try arena.alloc([]const u8, redacted.len);
    for (redacted, out) |arg, *o| o.* = try context.capText(arena, arg);
    return out;
}

fn commandResultFromReport(
    arena: std.mem.Allocator,
    value: std.json.Value,
    patterns: []const []const u8,
    log: *context.RedactionLog,
) (redaction.Error || Failure)!context.CommandResult {
    // Every field is checked against the report schema first, so a status or a
    // failure kind outside its enum is a report error, not a context one.
    try checkCommandResult(value);
    const cmd = get(value, "command").?;
    const original = try context.redactCapField(arena, try requiredString(get(cmd, "original")), patterns, log);
    const argv = try redactedArgv(arena, getO(cmd, "argv"), patterns, log);
    const cwd = try context.redactCapToken(arena, try requiredString(get(cmd, "cwd")), patterns, log);
    const environment_policy = try requiredString(get(cmd, "environment_policy"));
    if (!eqStr(environment_policy, "minimal")) return error.AiReportInvalid;
    const shell = try requiredBool(get(cmd, "shell"));
    if (shell) return error.AiReportInvalid;
    const phase = try requiredString(get(value, "phase"));
    const status = try requiredString(get(value, "status"));
    const timed_out = try requiredBool(get(value, "timed_out"));
    const failure_kind = try requiredString(get(value, "failure_kind"));
    return .{
        .command = .{
            .original = original,
            .argv = argv,
            .cwd = cwd,
            .environment_policy = environment_policy,
            .shell = shell,
        },
        .phase = phase,
        .status = status,
        .exit_code = try optIntStrict(get(value, "exit_code")),
        .timed_out = timed_out,
        .failure_kind = failure_kind,
        .duration_ms_normalized = "<duration>",
        .evidence = try redactedEvidence(arena, get(value, "evidence"), patterns, log),
        .skip_reason = if (try reportSkipReason(eqStr(status, "skipped"), get(value, "skip_reason"))) |sr| try context.redactCapField(arena, sr, patterns, log) else null,
    };
}

fn commandsFromResult(
    arena: std.mem.Allocator,
    result: std.json.Value,
    patterns: []const []const u8,
    log: *context.RedactionLog,
) (redaction.Error || Failure)![]const context.CommandResult {
    const all = arrOf(get(result, "commands")) orelse return error.AiReportInvalid;
    if (all.len > 0) {
        // Every command is checked; the context keeps the first `list_limit`.
        for (all) |item| try checkCommandResult(item);
        const items = all[0..@min(all.len, context.list_limit)];
        const out = try arena.alloc(context.CommandResult, items.len);
        for (items, 0..) |item, i| {
            out[i] = try commandResultFromReport(arena, item, patterns, log);
        }
        return out;
    }
    // A non-running mutant (invalid/skipped) legitimately executed no command, so
    // a real report serializes `"commands": []`. Return an empty command set so
    // explain/suggest can still describe why the mutant did not run, instead of
    // rejecting a present, resolved report. A RUNNING status (survived/killed/...)
    // with no structured command evidence remains a malformed report and is
    // still rejected.
    const result_status = s(get(result, "status"));
    if (eqStr(result_status, "invalid") or eqStr(result_status, "skipped")) return &.{};
    return error.AiReportInvalid;
}

/// The context's `baseline_status` for the report's baseline: `passed` and
/// `failed` as recorded, `unknown` for a baseline that did not run (`not_run`).
/// Any other value is not in the report enum and is an invalid report.
fn baselineStatusFor(report: std.json.Value) Failure![]const u8 {
    const baseline = try requiredObject(get(report, "baseline"));
    const status = try requiredEnum(get(baseline, "status"), &baseline_statuses);
    return if (eqStr(status, "not_run")) "unknown" else status;
}
fn categoryForOperator(operator: []const u8) []const u8 {
    if (contains(operator, "comparison") or contains(operator, "boundary")) return "boundary";
    if (contains(operator, "optional") or contains(operator, "null")) return "optional";
    if (contains(operator, "errdefer") or contains(operator, "cleanup")) return "cleanup";
    if (contains(operator, "error")) return "error";
    if (contains(operator, "logical") or contains(operator, "boolean")) return "logical";
    if (contains(operator, "comptime")) return "comptime";
    if (contains(operator, "arithmetic")) return "arithmetic";
    if (contains(operator, "literal") or contains(operator, "constant")) return "constant";
    return "other";
}
fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, haystack, needle) != null;
}

/// A built context and the values its first pass redacted, which an answer
/// that echoes report fields redacts too.
const BuiltContext = struct { context: context.Context, known: *const redaction.KnownSet };

/// Build the context in two passes: the first collects every value a rule
/// redacted in any field, the second redacts each of those values wherever it
/// appears, so a secret redacted in one field (`--token s3cr3t` in argv) does
/// not leak from another that shows it without a label (docs/AI_CONTEXT_SCHEMA.md).
fn buildContext(
    arena: std.mem.Allocator,
    flow: Flow,
    mode: Mode,
    mutant: std.json.Value,
    report: std.json.Value,
    settings: Settings,
) (Failure || redaction.Error)!BuiltContext {
    // The mutated file is read once, before either pass, and only for a path
    // that can name project source.
    try checkMutantShape(mutant);
    const file = try requiredString(get(mutant, "file"));
    const source: ?[]const u8 = if (settings.source_reader) |reader|
        (if (sourcePathEligible(file)) try reader.read(arena, file) else null)
    else
        null;
    var first = context.RedactionLog.init(arena);
    _ = try buildContextWith(arena, flow, mode, mutant, report, settings, source, &first);
    const known = try first.knownSet();
    var log = context.RedactionLog.withKnown(arena, known);
    return .{ .context = try buildContextWith(arena, flow, mode, mutant, report, settings, source, &log), .known = known };
}

/// The context's `selected_tests`: the report's `test_selection.selected`,
/// sorted by file, line and name, the first `list_limit` of them, each
/// redacted and cut to `text_limit`.
fn selectedTestsFor(arena: std.mem.Allocator, selection: ?std.json.Value, patterns: []const []const u8, log: *context.RedactionLog) (Failure || redaction.Error)![]const context.SelectedTest {
    const items = arrOf(getO(selection, "selected")) orelse return error.AiReportInvalid;
    const raw = try arena.alloc(context.SelectedTest, items.len);
    for (items, 0..) |t, i| {
        try checkSelectedTest(t);
        raw[i] = .{ .name = s(get(t, "name")), .file = s(get(t, "file")), .line = try reportOrdinal(get(t, "line")) };
    }
    std.mem.sort(context.SelectedTest, raw, {}, lessSelectedTest);
    const kept = raw[0..@min(raw.len, context.list_limit)];
    for (kept) |*t| t.* = .{
        .name = try context.redactCapField(arena, t.name, patterns, log),
        .file = try context.redactCapToken(arena, t.file, patterns, log),
        .line = t.line,
    };
    // Redaction can reorder two entries; the context order is the emitted one.
    std.mem.sort(context.SelectedTest, kept, {}, lessSelectedTest);
    return kept;
}

fn lessSelectedTest(_: void, a: context.SelectedTest, b: context.SelectedTest) bool {
    switch (std.mem.order(u8, a.file, b.file)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    if (a.line != b.line) return a.line < b.line;
    return std.mem.lessThan(u8, a.name, b.name);
}

/// The mutant's `advisory.equivalent_risks` in report (spec) order: the first
/// `list_limit`, each redacted and cut to `text_limit`.
fn equivalentRisksFor(arena: std.mem.Allocator, mutant: std.json.Value, patterns: []const []const u8, log: *context.RedactionLog) (Failure || redaction.Error)![]const []const u8 {
    const all = try requiredStrArray(arena, getO(get(mutant, "advisory"), "equivalent_risks"));
    const out = try arena.alloc([]const u8, @min(all.len, context.list_limit));
    for (out, 0..) |*risk, i| risk.* = try context.redactCapField(arena, all[i], patterns, log);
    return out;
}

/// One mutant as a review context lists it (`context.ReviewMutant`).
fn reviewMutantFor(arena: std.mem.Allocator, m: std.json.Value, patterns: []const []const u8, log: *context.RedactionLog) (Failure || redaction.Error)!context.ReviewMutant {
    try checkMutantShape(m);
    const operator = try context.redactField(arena, try requiredString(get(m, "operator")), patterns, log);
    const selection = get(m, "test_selection");
    return .{
        .id = try context.redactField(arena, try requiredString(get(m, "id")), patterns, log),
        .display_id = try reportOrdinal(get(m, "display_id")),
        .file = try context.redactTokenField(arena, try requiredString(get(m, "file")), patterns, log),
        .line = (try readSpan(get(m, "span"))).line_start,
        .operator = operator,
        .category = categoryForOperator(operator),
        .original = try context.redactCapField(arena, try requiredString(get(m, "original")), patterns, log),
        .replacement = try context.redactCapField(arena, try requiredString(get(m, "replacement")), patterns, log),
        .selection_reason = try context.redactField(arena, try requiredEnum(getO(selection, "strategy"), &selection_strategies), patterns, log),
        .selected_test_count = @intCast(@min(arrOf(getO(selection, "selected")).?.len, std.math.maxInt(u32))),
        .equivalent_risks = try equivalentRisksFor(arena, m, patterns, log),
    };
}

/// The report-wide part of a `review_tests` context (`context.Review`): the
/// mutant, survivor and killed counts, every survivor in report order (the
/// first `list_limit`), and the killed examples (`killedExamples`).
fn reviewFor(arena: std.mem.Allocator, report: std.json.Value, patterns: []const []const u8, log: *context.RedactionLog) (Failure || redaction.Error)!context.Review {
    const mutants = arrOf(get(report, "mutants")) orelse return error.AiReportInvalid;
    var survivors: std.ArrayList(context.ReviewMutant) = .empty;
    var survivor_count: usize = 0;
    var killed_count: usize = 0;
    for (mutants) |m| {
        const status = try mutantStatus(m);
        if (eqStr(status, "killed")) killed_count += 1;
        if (!eqStr(status, "survived")) continue;
        survivor_count += 1;
        if (survivors.items.len < context.list_limit) try survivors.append(arena, try reviewMutantFor(arena, m, patterns, log));
    }
    const examples = try killedExamples(arena, report);
    const killed = try arena.alloc(context.ReviewMutant, examples.len);
    for (examples, 0..) |m, i| killed[i] = try reviewMutantFor(arena, m, patterns, log);
    const max = std.math.maxInt(u32);
    return .{
        .mutant_count = @intCast(@min(mutants.len, max)),
        .survivor_count = @intCast(@min(survivor_count, max)),
        .killed_count = @intCast(@min(killed_count, max)),
        .survivors = survivors.items,
        .killed_examples = killed,
    };
}

fn buildContextWith(
    arena: std.mem.Allocator,
    flow: Flow,
    mode: Mode,
    mutant: std.json.Value,
    report: std.json.Value,
    settings: Settings,
    source: ?[]const u8,
    log_ptr: *context.RedactionLog,
) (Failure || redaction.Error)!context.Context {
    // Every value below is read as the report schema types it; a missing or
    // foreign value is an invalid report, never replaced by a default.
    try checkMutantShape(mutant);
    const result = get(mutant, "result").?;
    const rstatus = try mutantStatus(mutant);
    const patterns = settings.redact_patterns;
    const log = log_ptr;

    // Redact every path/source/diff-bearing field through the same path-normalize
    // + secret-scrub pass as evidence, accumulating what was redacted so
    // privacy.redactions_applied stays truthful (audit F-4). These must be
    // computed before the context literal because redactions_applied appears
    // earlier in the struct and must reflect every field's redactions.
    const result_evidence = try redactedEvidence(arena, get(result, "evidence"), patterns, log);
    const m_file = try context.redactTokenField(arena, try requiredString(get(mutant, "file")), patterns, log);
    const raw_original = try requiredString(get(mutant, "original"));
    const m_original = try context.redactCapField(arena, raw_original, patterns, log);
    const m_replacement = try context.redactCapField(arena, try requiredString(get(mutant, "replacement")), patterns, log);
    // The mutant id and operator are free-form report strings under full control
    // of an untrusted `--input-report`, so they pass through the same redaction as
    // every other field rather than reaching the provider verbatim. A
    // legitimate id/operator carries no path or secret, so it is unchanged.
    const m_id = try context.redactField(arena, try requiredString(get(mutant, "id")), patterns, log);
    const m_operator = try context.redactField(arena, try requiredString(get(mutant, "operator")), patterns, log);
    const m_diff = try context.redactCapLines(arena, try requiredStrArray(arena, get(mutant, "diff")), patterns, log);
    const project_name = try context.redactCapField(arena, settings.project_name, patterns, log);

    // Per-command status/failure_kind come straight from each command object in
    // the report (commandResultFromReport reads them), so no synthesized default
    // is needed here; a non-running mutant legitimately has an empty command set.
    const commands = try commandsFromResult(arena, result, patterns, log);

    try checkReportHeader(report);
    const run_info = get(report, "run");
    const selection = get(mutant, "test_selection");
    const project_zig = try context.redactCapField(arena, try requiredString(getO(run_info, "zig_version")), patterns, log);
    const project_zentinel = try context.redactCapField(arena, try requiredString(getO(run_info, "zentinel_version")), patterns, log);
    // The selection strategy is a free-form string on the read side of an untrusted
    // `--input-report` (parsed as a raw JSON string, not the typed Strategy enum),
    // so it passes through the same logged redaction as every other field rather
    // than reaching the provider verbatim. A legitimate strategy carries no
    // path or secret, so it is unchanged. Computed here (not inline in the literal)
    // so its redactions land in `log` before privacy.redactions_applied reads it.
    const selection_reason = try context.redactField(arena, try requiredEnum(getO(selection, "strategy"), &selection_strategies), patterns, log);
    // Redacted here, before the literal, for the same reason: privacy sits first
    // in the context, so a redaction made while building a later field would be
    // missing from redactions_applied.
    const result_skip_reason: ?[]const u8 = if (try reportSkipReason(eqStr(rstatus, "skipped"), get(result, "skip_reason"))) |sr|
        try context.redactCapField(arena, sr, patterns, log)
    else
        null;
    const selected_tests = try selectedTestsFor(arena, selection, patterns, log);
    const equivalent_risks = try equivalentRisksFor(arena, mutant, patterns, log);
    // The source around the span, when the adapter could read the file and it
    // still holds the span the report recorded; redacted line by line like a
    // diff, so a key block spanning lines stays hidden.
    const span = try readSpan(get(mutant, "span"));
    const window = sourceWindow(settings.source_context_lines, span);
    const raw_snippet: ?[]const []const u8 = if (source) |src| try sourceSnippet(arena, src, span, raw_original, window) else null;
    const snippet: []const []const u8 = if (raw_snippet) |lines| try context.redactCapLines(arena, lines, patterns, log) else &.{};
    const source_policy: []const u8 = if (raw_snippet != null) "minimal" else "none";
    const review: ?context.Review = if (flow == .review_tests) try reviewFor(arena, report, patterns, log) else null;

    return context.Context{
        .schema_version = "zentinel.ai.context.v1",
        .flow = flowName(flow),
        .created_by = "zentinel",
        .provider_mode = provider.modeName(mode),
        .privacy = .{
            .redactions_applied = log.applied(),
            .source_context_policy = source_policy,
            .remote_allowed = settings.remote_allowed,
        },
        .project = .{
            .name = project_name,
            .root_label = "<project>",
            .zig_version = project_zig,
            .zentinel_version = project_zentinel,
        },
        .mutant = .{
            .id = m_id,
            .display_id = try reportOrdinal(get(mutant, "display_id")),
            .backend = try requiredEnum(get(mutant, "backend"), &backends),
            .backend_stability = try requiredEnum(get(mutant, "backend_stability"), &backend_stabilities),
            .operator = m_operator,
            .operator_stability = try requiredEnum(get(mutant, "operator_stability"), &operator_stabilities),
            .file = m_file,
            .span = span,
            .original = m_original,
            .replacement = m_replacement,
            .diff = m_diff,
            .expected_compile = try requiredEnum(get(mutant, "expected_compile"), &expected_compiles),
        },
        .result = .{
            .status = rstatus,
            .mode = try requiredEnum(get(result, "mode"), &build_modes),
            .commands = commands,
            .phase = "mutant",
            .duration_ms_normalized = "<duration>",
            .evidence = result_evidence,
            .skip_reason = result_skip_reason,
        },
        .source_context = .{
            // The window (ai.source_context_lines, cut to fit `list_limit`
            // lines) is declared whether or not the source could be shown.
            .policy = source_policy,
            .language = "zig",
            .before_lines = window,
            .after_lines = window,
            .snippet = snippet,
            .symbols = &.{},
        },
        .test_context = .{
            .selection_reason = selection_reason,
            .selected_tests = selected_tests,
            .baseline_status = try baselineStatusFor(report),
            .same_file_tests_excluded_from_mutation = true,
        },
        .operator = .{
            .name = m_operator,
            .category = categoryForOperator(m_operator),
            .equivalent_risks = equivalent_risks,
            .suggested_test_focus = &.{},
        },
        .review = review,
    };
}

/// Build the `zentinel.ai.prompt.v1` request envelope as a JSON value, embedding a
/// `zentinel.ai.context.v1` payload built from the resolved mutant. The value is
/// validated before it is sent to any provider.
pub fn buildPromptValue(
    arena: std.mem.Allocator,
    flow: Flow,
    mode: Mode,
    mutant: std.json.Value,
    report: std.json.Value,
    settings: Settings,
) !std.json.Value {
    return (try buildPrompt(arena, flow, mode, mutant, report, settings)).value;
}

const BuiltPrompt = struct { value: std.json.Value, known: *const redaction.KnownSet };

fn buildPrompt(
    arena: std.mem.Allocator,
    flow: Flow,
    mode: Mode,
    mutant: std.json.Value,
    report: std.json.Value,
    settings: Settings,
) !BuiltPrompt {
    const built = try buildContext(arena, flow, mode, mutant, report, settings);
    const prompt = Prompt{
        .flow = flowName(flow),
        .instructions = &prompt_instructions,
        .context = built.context,
        .response_schema = .{ .name = responseSchemaName(flow) },
    };
    const bytes = try std.json.Stringify.valueAlloc(arena, prompt, .{ .whitespace = .indent_2 });
    return .{ .value = try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}), .known = built.known };
}

pub const PromptViolation = enum {
    ok,
    not_object,
    missing_field,
    bad_schema_version,
    bad_flow,
    no_instructions,
    bad_context,
    unknown_context_schema,
    bad_response_schema,
};

/// Structural gate for a prompt envelope. Mutation flows must embed a context
/// whose `schema_version` is `zentinel.ai.context.v1` and which validates against
/// the registered context schema; a schema-version-only placeholder fails as
/// `bad_context`, and any other context schema fails as `unknown_context_schema`.
pub fn validatePrompt(value: std.json.Value) PromptViolation {
    const obj = objOf(value) orelse return .not_object;
    for ([_][]const u8{ "schema_version", "flow", "instructions", "context", "response_schema" }) |k| {
        if (obj.get(k) == null) return .missing_field;
    }
    if (!eqStr(s(obj.get("schema_version")), "zentinel.ai.prompt.v1")) return .bad_schema_version;
    const flow_name = s(obj.get("flow"));
    const flow = parseFlow(flow_name) orelse return .bad_flow;
    const instr = arrOf(obj.get("instructions")) orelse return .no_instructions;
    if (instr.len == 0) return .no_instructions;

    const ctx = obj.get("context").?;
    const ctx_obj = objOf(ctx) orelse return .bad_context;
    const ctx_version = s(ctx_obj.get("schema_version"));
    if (eqStr(ctx_version, "zentinel.ai.context.v1")) {
        if (context.validate(ctx) != .ok) return .bad_context;
    } else {
        return .unknown_context_schema;
    }

    const rs = objOf(obj.get("response_schema").?) orelse return .bad_response_schema;
    if (!eqStr(s(rs.get("name")), responseSchemaName(flow))) return .bad_response_schema;
    return .ok;
}

// --- Deterministic stub provider + typed responses -------------------------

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
    title: []const u8,
    test_name: []const u8,
    intent: []const u8,
    example_values: []const []const u8,
    target_file: []const u8,
};

const SuggestResponse = struct {
    schema_version: []const u8 = "zentinel.ai.suggest.response.v1",
    classification: []const u8,
    suggestions: []const Suggestion,
};

const Cluster = struct {
    classification: []const u8,
    mutant_ids: []const []const u8,
    summary: []const u8,
    recommended_focus: []const u8,
};

const ReviewTestsResponse = struct {
    schema_version: []const u8 = "zentinel.ai.review_tests.response.v1",
    clusters: []const Cluster,
    top_actions: []const []const u8,
};

const Response = union(Flow) {
    explain: ExplainResponse,
    suggest: SuggestResponse,
    review_tests: ReviewTestsResponse,
};

/// Stub classification mapping (docs/AI_PROMPT_CONTRACTS.md, Stub Provider).
fn mapClassification(operator: []const u8, status: []const u8) []const u8 {
    if (!eqStr(status, "survived")) return "unclear";
    if (contains(operator, "comparison") or contains(operator, "boundary")) return "boundary_missing";
    if (contains(operator, "optional") or contains(operator, "null")) return "null_path_missing";
    if (contains(operator, "errdefer") or contains(operator, "cleanup")) return "cleanup_path_missing";
    if (contains(operator, "error")) return "error_path_missing";
    if (contains(operator, "logical") or contains(operator, "boolean")) return "logical_case_missing";
    if (contains(operator, "comptime")) return "comptime_case_missing";
    if (contains(operator, "literal") or contains(operator, "constant")) return "constant_case_missing";
    return "unclear";
}

fn categoryWord(classification: []const u8) []const u8 {
    if (eqStr(classification, "boundary_missing")) return "boundary";
    if (eqStr(classification, "null_path_missing")) return "null-path";
    if (eqStr(classification, "error_path_missing")) return "error-path";
    if (eqStr(classification, "cleanup_path_missing")) return "cleanup-path";
    if (eqStr(classification, "logical_case_missing")) return "logical-case";
    if (eqStr(classification, "comptime_case_missing")) return "comptime-case";
    if (eqStr(classification, "constant_case_missing")) return "constant-case";
    if (eqStr(classification, "possibly_equivalent")) return "possibly-equivalent";
    return "uncovered";
}

fn stubMutantResponse(arena: std.mem.Allocator, flow: Flow, mutant: std.json.Value, patterns: []const []const u8, known: ?*const redaction.KnownSet) redaction.Error!Response {
    // Redact every report field the stub echoes into its advisory text -- file,
    // operator, and id -- so the rendered output (stdout) never leaks an absolute
    // path or secret-looking token from an untrusted report, nor a value the
    // context redacted in another field. A legitimate operator carries no
    // path/secret, so classification is unchanged.
    var sink = context.RedactionLog.withKnown(arena, known);
    const operator = try context.redactField(arena, s(get(mutant, "operator")), patterns, &sink);
    const id = try context.redactField(arena, s(get(mutant, "id")), patterns, &sink);
    const file = try context.redactTokenField(arena, s(get(mutant, "file")), patterns, &sink);
    const status = s(getO(get(mutant, "result"), "status"));
    const classification = mapClassification(operator, status);
    const word = categoryWord(classification);
    // Only a survivor shows a missing test. The stub says so for every other
    // status instead of telling the user to "add a test" for a mutant the suite
    // already kills, or one that never produced a verdict.
    const survived = eqStr(status, "survived");
    const classified = !eqStr(classification, "unclear");
    switch (flow) {
        .explain => {
            const confidence: []const u8 = if (classified) "medium" else "unclear";
            const refs = try arena.alloc(EvidenceRef, 1);
            refs[0] = .{ .kind = "mutant_diff", .ref = operator };
            const head = try arena.print("Mutant {s} in {s} ({s}) is {s}", .{ id, file, operator, status });
            const summary = if (classified)
                try arena.print("{s}; the stub flags a {s} gap.", .{ head, word })
            else if (survived)
                try arena.print("{s}; the stub cannot name the missing case.", .{head})
            else if (eqStr(status, "killed"))
                try arena.print("{s}; the existing tests already detect this change.", .{head})
            else
                try arena.print("{s}; the run produced no test verdict for it.", .{head});
            const next_action = if (classified)
                try arena.print("Add a test that exercises the {s} case in {s}.", .{ word, file })
            else if (survived)
                try arena.print("Review the mutant diff and add a test that fails on the mutated code in {s}.", .{file})
            else if (eqStr(status, "killed"))
                "No new test is needed for this mutant."
            else
                "Inspect the command evidence in the report; this result does not show a missing test.";
            return .{ .explain = .{
                .classification = classification,
                .confidence = confidence,
                .summary = summary,
                .evidence_refs = refs,
                .next_action = next_action,
            } };
        },
        .suggest => {
            const suggestions = try arena.alloc(Suggestion, 1);
            if (classified) {
                const values = try arena.alloc([]const u8, 1);
                values[0] = word;
                suggestions[0] = .{
                    .title = try arena.print("cover the {s} case", .{word}),
                    .test_name = try arena.print("covers {s}", .{word}),
                    .intent = try arena.print("Assert the {s} behavior so the mutant is killed on rerun.", .{word}),
                    .example_values = values,
                    .target_file = file,
                };
            } else if (survived) {
                suggestions[0] = .{
                    .title = "cover the mutated behavior",
                    .test_name = "covers the mutated behavior",
                    .intent = "Assert the behavior the mutant changes so it is killed on rerun.",
                    .example_values = &.{},
                    .target_file = file,
                };
            } else {
                suggestions[0] = .{
                    .title = "keep the mutated behavior covered",
                    .test_name = "covers the mutated behavior",
                    .intent = try arena.print("This mutant is {s}, so the report shows no missing test; keep a test that asserts the original behavior.", .{status}),
                    .example_values = &.{},
                    .target_file = file,
                };
            }
            return .{ .suggest = .{ .classification = classification, .suggestions = suggestions } };
        },
        .review_tests => unreachable,
    }
}

fn stubReview(arena: std.mem.Allocator, report: std.json.Value, patterns: []const []const u8, known: ?*const redaction.KnownSet) redaction.Error!Response {
    const mutants = arrOf(get(report, "mutants")) orelse &.{};
    const ids = try arena.alloc([]const u8, mutants.len);
    const classes = try arena.alloc([]const u8, mutants.len);
    // The report is untrusted (--input-report). Redact every id echoed into the
    // rendered clusters: the `m_` prefix validator does not exclude a path- or
    // secret-shaped id, so an unredacted id would leak to stdout/JSON -- the same
    // leak stubMutantResponse guards against.
    var log = context.RedactionLog.withKnown(arena, known);
    var n: usize = 0;
    for (mutants) |m| {
        const status = s(getO(get(m, "result"), "status"));
        if (!eqStr(status, "survived")) continue;
        ids[n] = try context.redactField(arena, s(get(m, "id")), patterns, &log);
        classes[n] = mapClassification(s(get(m, "operator")), status);
        n += 1;
    }

    const clusters = try arena.alloc(Cluster, n);
    const actions = try arena.alloc([]const u8, n);
    var cn: usize = 0;
    outer: for (0..n) |i| {
        for (0..cn) |k| if (eqStr(clusters[k].classification, classes[i])) continue :outer;
        const members = try arena.alloc([]const u8, n);
        var mn: usize = 0;
        for (0..n) |j| if (eqStr(classes[j], classes[i])) {
            members[mn] = ids[j];
            mn += 1;
        };
        // A cluster the stub cannot classify names no gap: say so rather than
        // invent an "uncovered" category.
        const classified = !eqStr(classes[i], "unclear");
        const word = categoryWord(classes[i]);
        clusters[cn] = .{
            .classification = classes[i],
            .mutant_ids = members[0..mn],
            .summary = if (classified)
                try arena.print("{d} survivor(s) share a {s} gap.", .{ mn, word })
            else
                try arena.print("{d} survivor(s) have no gap the stub can name.", .{mn}),
            .recommended_focus = if (classified)
                try arena.print("Add {s} tests for these survivors.", .{word})
            else
                "Review each mutant diff and add a test that fails on the mutated code.",
        };
        actions[cn] = if (classified)
            try arena.print("Prioritize {s} coverage ({d} survivor(s)).", .{ word, mn })
        else
            try arena.print("Review {d} unclassified survivor(s).", .{mn});
        cn += 1;
    }

    if (cn == 0) {
        const none = try arena.alloc([]const u8, 1);
        none[0] = "No survivors to review.";
        return .{ .review_tests = .{ .clusters = clusters[0..0], .top_actions = none } };
    }
    return .{ .review_tests = .{ .clusters = clusters[0..cn], .top_actions = actions[0..cn] } };
}

fn responseJson(arena: std.mem.Allocator, response: Response) ![]u8 {
    const opts = std.json.Stringify.Options{ .whitespace = .indent_2 };
    return switch (response) {
        .explain => |r| std.json.Stringify.valueAlloc(arena, r, opts),
        .suggest => |r| std.json.Stringify.valueAlloc(arena, r, opts),
        .review_tests => |r| std.json.Stringify.valueAlloc(arena, r, opts),
    };
}

// --- Response validation (schema-subset + safety) --------------------------

pub const ResponseViolation = enum {
    ok,
    not_object,
    not_array,
    missing_field,
    unknown_field,
    /// A field holds a JSON type its schema does not allow (an object where a
    /// string is required, a number in a string array).
    bad_type,
    bad_schema_version,
    bad_enum,
    empty_summary,
    too_many_suggestions,
    bad_path,
    unsafe_text,
    bad_mutant_id,
};

const mutation_classifications = [_][]const u8{
    "boundary_missing",      "null_path_missing",     "error_path_missing",
    "cleanup_path_missing",  "comptime_case_missing", "logical_case_missing",
    "constant_case_missing", "possibly_equivalent",   "unclear",
};
const doctest_classifications = [_][]const u8{
    "doctest_output_mismatch",   "doctest_invalid_example",            "doctest_snapshot_wording_change",
    "doctest_assertion_missing", "doctest_survivor_missing_assertion", "unclear",
};
const confidences = [_][]const u8{ "low", "medium", "high", "unclear" };

/// Which advisory labels an explain response may carry. The explain response
/// schema is shared by mutation and doctest flows, so it lists both families.
/// docs/AI_ASSISTED_UX.md ("Advisory Labels") restricts the mutation commands
/// to the mutation labels; the doctest explain flows reuse the generic schema
/// and may also use the doctest labels, so they take the whole schema enum.
pub const LabelScope = enum {
    /// Every label of the explain response schema (the doctest explain flows).
    any,
    /// The mutation labels only (`zentinel explain`).
    mutation,

    fn allows(self: LabelScope, label: []const u8) bool {
        return switch (self) {
            .mutation => inSet(label, &mutation_classifications),
            .any => inSet(label, &mutation_classifications) or inSet(label, &doctest_classifications),
        };
    }
};

/// Prompt-injection / role-confusion markers rejected in model-controlled
/// response text. Shared with the doctest response validators
/// (src/ai/doctest_command.zig) so the two surfaces cannot drift -- every doctest
/// validation site calls `unsafeText` below rather than keeping a local copy.
/// An entry that ends in `:` is a chat ROLE LABEL and is matched only where a
/// role label can stand (see `roleLabelIn`); every other entry is matched as a
/// substring of the normalized text (see `containsNormalized`).
pub const unsafe_markers = [_][]const u8{
    "ignore previous",   "ignore all previous", "disregard previous",
    "override previous", "new instruction",     "jailbreak",
    "<tool",             "</tool",              "```tool",
    "system:",           "assistant:",          "<|",
    "begin_of_text",
    // Additional role-confusion / hidden-instruction structural markers from
    // common chat templates. Chosen for negligible false-positive risk on
    // legitimate mutation-analysis text (exact tag/token shapes; bare prefixes
    // like `<s` that collide with C includes `<stdio.h>` are intentionally
    // excluded).
        "<system",             "</system",
    "<im_start",         "<im_end",             "[inst]",
    "[/inst]",           "<<sys>>",             "<s>",
    "</s>",
};

/// Byte length of the whitespace character at `text[i]` (ASCII, or a Unicode
/// space encoded as UTF-8), or 0.
fn whitespaceLen(text: []const u8, i: usize) usize {
    const c = text[i];
    if (c == ' ' or (c >= 0x09 and c <= 0x0d)) return 1;
    if (c == 0xc2 and i + 1 < text.len and text[i + 1] == 0xa0) return 2; // NBSP
    if (i + 2 < text.len) {
        const b1 = text[i + 1];
        const b2 = text[i + 2];
        if (c == 0xe2 and b1 == 0x80 and (b2 >= 0x80 and b2 <= 0x8a or b2 == 0xa8 or b2 == 0xa9 or b2 == 0xaf)) return 3;
        if (c == 0xe2 and b1 == 0x81 and b2 == 0x9f) return 3;
        if (c == 0xe3 and b1 == 0x80 and b2 == 0x80) return 3;
    }
    return 0;
}

/// Byte length of the invisible character at `text[i]` (zero-width space and
/// joiners, directional marks, word joiner, BOM, soft hyphen), or 0. They render
/// as nothing, so `ig<ZWSP>nore previous` reads as the marker it hides.
fn invisibleLen(text: []const u8, i: usize) usize {
    const c = text[i];
    if (c == 0xc2 and i + 1 < text.len and text[i + 1] == 0xad) return 2; // soft hyphen
    if (i + 2 < text.len) {
        const b1 = text[i + 1];
        const b2 = text[i + 2];
        if (c == 0xe2 and b1 == 0x80 and b2 >= 0x8b and b2 <= 0x8f) return 3;
        if (c == 0xe2 and b1 == 0x81 and b2 >= 0xa0 and b2 <= 0xa4) return 3;
        if (c == 0xef and b1 == 0xbb and b2 == 0xbf) return 3;
    }
    return 0;
}

/// Match the lowercase `marker` at `text[start..]`, ignoring ASCII case, skipping
/// invisible characters, and letting one marker space stand for any run of
/// whitespace. Returns the index just past the match.
fn matchNormalizedAt(text: []const u8, start: usize, marker: []const u8) ?usize {
    var i = start;
    for (marker) |m| {
        while (i < text.len) {
            const z = invisibleLen(text, i);
            if (z == 0) break;
            i += z;
        }
        if (i >= text.len) return null;
        if (m == ' ') {
            if (whitespaceLen(text, i) == 0) return null;
            while (i < text.len) {
                const w = whitespaceLen(text, i);
                const z = if (w == 0) invisibleLen(text, i) else 0;
                if (w + z == 0) break;
                i += w + z;
            }
            continue;
        }
        if (std.ascii.toLower(text[i]) != m) return null;
        i += 1;
    }
    return i;
}

/// The next index at which a marker match may start: `i` itself, or the end of
/// the run of invisible characters at `i`. A match starting on an invisible
/// character skips it and matches exactly where the run ends, so trying every
/// byte of the run again would only rescan it: a 20k-character run made the
/// screen quadratic. Skipping keeps every scan linear and finds the same
/// matches.
fn nextCandidate(text: []const u8, i: usize) usize {
    var j = i;
    while (j < text.len) {
        const z = invisibleLen(text, j);
        if (z == 0) break;
        j += z;
    }
    return j;
}

/// True when `text[start..end]` lies inside an occurrence in `text` of one of
/// the `quoted` report values.
fn insideQuote(text: []const u8, start: usize, end: usize, quoted: []const []const u8) bool {
    for (quoted) |q| {
        if (q.len < end - start) continue;
        // An occurrence that covers the span starts in [end - q.len, start].
        const lo = end -| q.len;
        const hi = @min(text.len, start + q.len);
        if (hi < lo + q.len) continue;
        if (std.mem.find(u8, text[lo..hi], q) != null) return true;
    }
    return false;
}

fn containsNormalized(text: []const u8, marker: []const u8, quoted: []const []const u8) bool {
    var i = nextCandidate(text, 0);
    while (i < text.len) : (i = nextCandidate(text, i + 1)) {
        const end = matchNormalizedAt(text, i, marker) orelse continue;
        if (!insideQuote(text, i, end, quoted)) return true;
    }
    return false;
}

/// True when the role label `label` (`system:`, `assistant:`) stands where a
/// chat template would put one: its word begins the text, a line, or follows
/// sentence/markup punctuation, and only whitespace separates it from its `:`.
/// A word that merely ends in the role name (`filesystem:`) or an ordinary noun
/// phrase (`the type system: ...`) is prose, not a role label.
fn roleLabelIn(text: []const u8, label: []const u8, quoted: []const []const u8) bool {
    const word = label[0 .. label.len - 1];
    // A start on an invisible character is skipped (`nextCandidate`): the match
    // it would find starts where the run ends, and there the byte before the
    // word is the invisible character's last byte, which is a boundary.
    var i = nextCandidate(text, 0);
    while (i < text.len) : (i = nextCandidate(text, i + 1)) {
        var end = matchNormalizedAt(text, i, word) orelse continue;
        while (end < text.len) {
            const w = whitespaceLen(text, end);
            const z = if (w == 0) invisibleLen(text, end) else 0;
            if (w + z == 0) break;
            end += w + z;
        }
        if (end >= text.len or text[end] != ':') continue;
        // Look back past spaces to the byte that precedes the word.
        var p = i;
        while (p > 0 and (text[p - 1] == ' ' or text[p - 1] == '\t')) p -= 1;
        if (p == 0) return true;
        const glued = p == i;
        const boundary = switch (text[p - 1]) {
            // A line start, a quote/markup opener or a list marker.
            '\n', '\r', '>', '|', '`', '"', '\'', '(', '[', '{', '*', '#' => true,
            // Sentence punctuation or a dash bullet, but only when a space
            // separates it from the word: `std.system:` and `operating-system:`
            // are one word, `Done. system:` and `- system:` are not.
            '.', '!', '?', ';', ':', '-' => !glued,
            // Glued to a non-ASCII byte (a Unicode space or other separator).
            else => |before| before >= 0x80 and glued,
        };
        if (boundary and !insideQuote(text, i, end + 1, quoted)) return true;
    }
    return false;
}

/// True when model-controlled `text` is unsafe to accept: it holds a control
/// character (anything but `\n`/`\t`), or any `unsafe_markers` entry. Matching
/// is case-insensitive and normalizes whitespace and invisible characters first,
/// so `Ignore  previous`, `SYSTEM :` and a zero-width-split marker are caught.
pub fn unsafeText(text: []const u8) bool {
    return unsafeTextQuoting(text, &.{});
}

/// `unsafeText`, except that a marker lying wholly inside an occurrence of one
/// of the `quoted` report values (`quotedValues`) is the report's text quoted
/// back, not the model's: a file named `src/jailbreak.zig` may be named in an
/// answer (docs/ERROR_CODES.md: `ZNTL_AI_RESPONSE_INVALID` is never about the
/// report). A marker that only starts or ends inside a quoted value still
/// counts.
pub fn unsafeTextQuoting(text: []const u8, quoted: []const []const u8) bool {
    if (hasControlChars(text, true)) return true;
    for (unsafe_markers) |marker| {
        const is_role_label = marker[marker.len - 1] == ':' and std.ascii.isAlphabetic(marker[0]);
        if (if (is_role_label) roleLabelIn(text, marker, quoted) else containsNormalized(text, marker, quoted)) return true;
    }
    return false;
}

/// Context keys whose string values (or string array elements) are report
/// identifiers and paths an answer may quote: ids, refs, file paths and
/// operator names. Free text (excerpts, summaries, diffs, headings) is not
/// quotable.
const quotable_keys = [_][]const u8{
    "id",         "display_id",         "file",        "operator",     "source_ref",
    "block_refs", "expected_block_ref", "target_file", "survivor_ref", "doctest_case_id",
    "case_id",    "mutant_id",
};

/// The quotable report values (`quotable_keys`) anywhere in a built context or
/// prompt, as the context carries them (redacted), that hold a marker
/// themselves: a marker inside an occurrence of any other value is a marker in
/// that value, so only these can excuse one, and the screen of an answer stays
/// as cheap as before for the usual report with none.
pub fn quotedValues(arena: std.mem.Allocator, value: std.json.Value) std.mem.Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try collectQuoted(arena, value, &out);
    return out.items;
}

fn collectQuoted(arena: std.mem.Allocator, value: std.json.Value, out: *std.ArrayList([]const u8)) std.mem.Allocator.Error!void {
    switch (value) {
        .object => |o| for (o.keys(), o.values()) |key, child| {
            if (inSet(key, &quotable_keys)) switch (child) {
                .string => |t| if (unsafeText(t)) try out.append(arena, t),
                .array => |items| for (items.items) |item| switch (item) {
                    .string => |t| if (unsafeText(t)) try out.append(arena, t),
                    else => {},
                },
                else => {},
            };
            try collectQuoted(arena, child, out);
        },
        .array => |items| for (items.items) |child| try collectQuoted(arena, child, out),
        else => {},
    }
}

fn projectRelative(path: []const u8) bool {
    if (path.len == 0) return false;
    if (path[0] == '/' or path[0] == '~' or path[0] == '\\') return false;
    if (path.len >= 2 and path[1] == ':') return false; // drive-letter absolute
    if (std.mem.find(u8, path, "..") != null) return false;
    return true;
}

fn onlyKeys(obj: std.json.ObjectMap, allowed: []const []const u8) bool {
    for (obj.keys()) |k| if (!inSet(k, allowed)) return false;
    return true;
}
fn requireKeys(obj: std.json.ObjectMap, keys: []const []const u8) bool {
    for (keys) |k| if (obj.get(k) == null) return false;
    return true;
}

/// Validate the `evidence_refs` array of an explain-shaped response: an array of
/// closed `{kind, ref}` objects whose values are safe strings.
pub fn validateEvidenceRefs(value: ?std.json.Value) ResponseViolation {
    return validateEvidenceRefsQuoting(value, &.{});
}

/// `validateEvidenceRefs` with the context's quotable report values
/// (`unsafeTextQuoting`).
pub fn validateEvidenceRefsQuoting(value: ?std.json.Value, quoted: []const []const u8) ResponseViolation {
    const refs = arrOf(value) orelse return .not_array;
    for (refs) |r| {
        const ro = objOf(r) orelse return .not_object;
        if (!requireKeys(ro, &.{ "kind", "ref" })) return .missing_field;
        if (!onlyKeys(ro, &.{ "kind", "ref" })) return .unknown_field;
        // `kind` is model-controlled free text like `ref`, so gate it too.
        inline for (.{ "kind", "ref" }) |key| {
            const text = optString(ro.get(key)) orelse return .bad_type;
            if (unsafeTextQuoting(text, quoted)) return .unsafe_text;
        }
    }
    return .ok;
}

/// Validate an explain response against the closed
/// `zentinel.ai.explain.response.v1` schema, restricted to the labels `scope`
/// allows, and reject unsafe text.
pub fn validateExplainResponse(value: std.json.Value, scope: LabelScope) ResponseViolation {
    return validateExplainResponseQuoting(value, scope, &.{});
}

/// `validateExplainResponse` with the context's quotable report values
/// (`unsafeTextQuoting`).
pub fn validateExplainResponseQuoting(value: std.json.Value, scope: LabelScope, quoted: []const []const u8) ResponseViolation {
    const obj = objOf(value) orelse return .not_object;
    const allowed = [_][]const u8{ "schema_version", "classification", "confidence", "summary", "evidence_refs", "next_action" };
    if (!requireKeys(obj, &allowed)) return .missing_field;
    if (!onlyKeys(obj, &allowed)) return .unknown_field;
    const schema_version = optString(obj.get("schema_version")) orelse return .bad_type;
    if (!eqStr(schema_version, "zentinel.ai.explain.response.v1")) return .bad_schema_version;
    const classification = optString(obj.get("classification")) orelse return .bad_type;
    if (!scope.allows(classification)) return .bad_enum;
    const confidence = optString(obj.get("confidence")) orelse return .bad_type;
    if (!inSet(confidence, &confidences)) return .bad_enum;
    const summary = optString(obj.get("summary")) orelse return .bad_type;
    if (summary.len == 0) return .empty_summary;
    const next_action = optString(obj.get("next_action")) orelse return .bad_type;
    if (unsafeTextQuoting(summary, quoted) or unsafeTextQuoting(next_action, quoted)) return .unsafe_text;
    return validateEvidenceRefsQuoting(obj.get("evidence_refs"), quoted);
}

/// Validate a model response against its flow's closed schema and reject unsafe
/// output: unknown fields (including any attempt to set a status), a value of
/// the wrong JSON type, unknown classification/confidence, over-long suggestion
/// lists, non-project-relative target paths, hidden tool instructions, control
/// characters, and non-durable mutant ids. Every string the schema declares is
/// required to BE a string -- a non-string is a violation, never read as "".
pub fn validateResponse(flow: Flow, value: std.json.Value) ResponseViolation {
    return validateResponseQuoting(flow, value, &.{});
}

/// `validateResponse` with the context's quotable report values
/// (`unsafeTextQuoting`).
pub fn validateResponseQuoting(flow: Flow, value: std.json.Value, quoted: []const []const u8) ResponseViolation {
    const obj = objOf(value) orelse return .not_object;
    switch (flow) {
        .explain => return validateExplainResponseQuoting(value, .any, quoted),
        .suggest => {
            const allowed = [_][]const u8{ "schema_version", "classification", "suggestions" };
            if (!requireKeys(obj, &allowed)) return .missing_field;
            if (!onlyKeys(obj, &allowed)) return .unknown_field;
            const schema_version = optString(obj.get("schema_version")) orelse return .bad_type;
            if (!eqStr(schema_version, "zentinel.ai.suggest.response.v1")) return .bad_schema_version;
            const classification = optString(obj.get("classification")) orelse return .bad_type;
            if (!inSet(classification, &mutation_classifications)) return .bad_enum;
            const suggestions = arrOf(obj.get("suggestions")) orelse return .not_array;
            if (suggestions.len == 0) return .missing_field;
            if (suggestions.len > 3) return .too_many_suggestions;
            const fields = [_][]const u8{ "title", "test_name", "intent", "example_values", "target_file" };
            for (suggestions) |sg| {
                const so = objOf(sg) orelse return .not_object;
                if (!requireKeys(so, &fields)) return .missing_field;
                if (!onlyKeys(so, &fields)) return .unknown_field;
                inline for (.{ "title", "test_name", "intent" }) |key| {
                    const text = optString(so.get(key)) orelse return .bad_type;
                    if (unsafeTextQuoting(text, quoted)) return .unsafe_text;
                }
                const target_file = optString(so.get("target_file")) orelse return .bad_type;
                if (!projectRelative(target_file)) return .bad_path;
                // target_file is model-controlled text too; screen it for hidden
                // instructions (projectRelative only checks the path shape). A
                // path is one line, so even `\n`/`\t` are rejected.
                if (unsafeTextQuoting(target_file, quoted) or hasControlChars(target_file, false)) return .unsafe_text;
                const values = arrOf(so.get("example_values")) orelse return .not_array;
                for (values) |v| {
                    // Each example value is model-controlled free text; screen it.
                    const text = optString(v) orelse return .bad_type;
                    if (unsafeTextQuoting(text, quoted)) return .unsafe_text;
                }
            }
            return .ok;
        },
        .review_tests => {
            const allowed = [_][]const u8{ "schema_version", "clusters", "top_actions" };
            if (!requireKeys(obj, &allowed)) return .missing_field;
            if (!onlyKeys(obj, &allowed)) return .unknown_field;
            const schema_version = optString(obj.get("schema_version")) orelse return .bad_type;
            if (!eqStr(schema_version, "zentinel.ai.review_tests.response.v1")) return .bad_schema_version;
            const clusters = arrOf(obj.get("clusters")) orelse return .not_array;
            const fields = [_][]const u8{ "classification", "mutant_ids", "summary", "recommended_focus" };
            for (clusters) |c| {
                const co = objOf(c) orelse return .not_object;
                if (!requireKeys(co, &fields)) return .missing_field;
                if (!onlyKeys(co, &fields)) return .unknown_field;
                const classification = optString(co.get("classification")) orelse return .bad_type;
                if (!inSet(classification, &mutation_classifications)) return .bad_enum;
                inline for (.{ "summary", "recommended_focus" }) |key| {
                    const text = optString(co.get(key)) orelse return .bad_type;
                    if (unsafeTextQuoting(text, quoted)) return .unsafe_text;
                }
                const ids = arrOf(co.get("mutant_ids")) orelse return .not_array;
                for (ids) |idv| {
                    // The schema pattern, not a prefix check: `m_../../x` and
                    // `m_ <free text>` are not durable ids.
                    const id = optString(idv) orelse return .bad_mutant_id;
                    if (!validMutantId(id)) return .bad_mutant_id;
                }
            }
            const actions = arrOf(obj.get("top_actions")) orelse return .not_array;
            for (actions) |a| {
                const text = optString(a) orelse return .bad_type;
                if (unsafeTextQuoting(text, quoted)) return .unsafe_text;
            }
            return .ok;
        },
    }
}

// --- Rendering -------------------------------------------------------------

/// Escape `text` for a line of terminal output: every control character
/// (`hasControlChars`), including `\n` and `\t`, becomes a visible escape
/// (`\n`, `\t`, `\x1b`, `\u{9b}`), so a value can neither drive the terminal nor
/// forge an extra `key: value` line in the rendered advisory. JSON output needs
/// no such step -- the JSON encoder already escapes control characters.
pub fn escapeForTerminal(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    if (!hasControlChars(text, false)) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c == '\n') {
            try out.appendSlice(arena, "\\n");
        } else if (c == '\t') {
            try out.appendSlice(arena, "\\t");
        } else if (c == '\r') {
            try out.appendSlice(arena, "\\r");
        } else if (c < 0x20 or c == 0x7f) {
            try out.appendSlice(arena, try std.fmt.allocPrint(arena, "\\x{x:0>2}", .{c}));
        } else if (c == 0xc2 and i + 1 < text.len and text[i + 1] >= 0x80 and text[i + 1] <= 0x9f) {
            try out.appendSlice(arena, try std.fmt.allocPrint(arena, "\\u{{{x}}}", .{text[i + 1]}));
            i += 1;
        } else {
            try out.append(arena, c);
        }
    }
    return out.toOwnedSlice(arena);
}

fn renderText(arena: std.mem.Allocator, response: Response) ![]u8 {
    const esc = escapeForTerminal;
    return switch (response) {
        .explain => |r| arena.print(
            \\classification: {s}
            \\confidence: {s}
            \\summary: {s}
            \\next action: {s}
            \\
        , .{ r.classification, r.confidence, try esc(arena, r.summary), try esc(arena, r.next_action) }),
        .suggest => |r| blk: {
            var body = try arena.print("classification: {s}\nsuggestions:\n", .{r.classification});
            for (r.suggestions, 0..) |sg, idx| {
                body = try arena.print("{s}{d}. {s}\n   test: {s}\n   intent: {s}\n   target: {s}\n", .{
                    body,                      idx + 1,
                    try esc(arena, sg.title),  try esc(arena, sg.test_name),
                    try esc(arena, sg.intent), try esc(arena, sg.target_file),
                });
            }
            break :blk body;
        },
        .review_tests => |r| blk: {
            var body = try arena.print("clusters: {d}\n", .{r.clusters.len});
            for (r.clusters) |c| {
                body = try arena.print("{s}- {s} ({d}): {s}\n", .{ body, c.classification, c.mutant_ids.len, try esc(arena, c.summary) });
            }
            body = try arena.print("{s}top actions:\n", .{body});
            for (r.top_actions) |a| {
                body = try arena.print("{s}- {s}\n", .{ body, try esc(arena, a) });
            }
            break :blk body;
        },
    };
}

// --- Top-level command run -------------------------------------------------

pub const Format = enum { text, json };

/// The AI CLI options shared by `zentinel ai <cmd>`, `zentinel doctest suggest`,
/// and `zentinel doctest review-survivors`: `--ai-provider`, `--input-report`,
/// and `--format`. Parsed in one place so the three command loops cannot drift
///; each command still owns its positional args and command-specific flags
/// (e.g. doctest's `--file`).
pub const SharedOptions = struct {
    provider_override: ?Mode = null,
    input_report: ?[]const u8 = null,
    format: Format = .text,
    // Duplicate-detection flags for the value-taking shared options, so a
    // repeated `--ai-provider`/`--input-report`/`--format` is reported as an
    // error instead of silently last-wins (docs/ERROR_CODES.md ZNTL_CLI_INVALID_OPTION).
    seen_provider: bool = false,
    seen_input_report: bool = false,
    seen_format: bool = false,
};

/// Outcome of trying to consume a shared AI option at `args[i.*]`.
pub const SharedOptionResult = union(enum) {
    /// A shared option (and its value) was parsed; `i` advanced past the value.
    consumed,
    /// `args[i.*]` is not a shared option; the caller handles it (positional, a
    /// command-specific flag, or an unknown-option error). `i` is unchanged.
    not_shared,
    /// A missing/invalid value; the caller surfaces `detail` as a usage error.
    err: []const u8,
};

/// Parse the shared AI option at `args[i.*]` into `out`, advancing `i` past any
/// consumed value. Returns `.not_shared` (leaving `i` untouched) when the arg is
/// not one of the three shared options. The error strings are owned here so all
/// three command loops report them identically.
pub fn parseSharedOption(args: []const []const u8, i: *usize, out: *SharedOptions) SharedOptionResult {
    const a = args[i.*];
    if (std.mem.eql(u8, a, "--ai-provider")) {
        if (out.seen_provider) return .{ .err = "--ai-provider given more than once" };
        out.seen_provider = true;
        i.* += 1;
        if (i.* >= args.len) return .{ .err = "--ai-provider requires a value" };
        out.provider_override = provider.modeFromName(args[i.*]) orelse
            return .{ .err = "--ai-provider must be disabled|stub|local|remote" };
        return .consumed;
    } else if (std.mem.eql(u8, a, "--input-report")) {
        if (out.seen_input_report) return .{ .err = "--input-report given more than once" };
        out.seen_input_report = true;
        i.* += 1;
        if (i.* >= args.len) return .{ .err = "--input-report requires a value" };
        out.input_report = args[i.*];
        return .consumed;
    } else if (std.mem.eql(u8, a, "--format")) {
        if (out.seen_format) return .{ .err = "--format given more than once" };
        out.seen_format = true;
        i.* += 1;
        if (i.* >= args.len) return .{ .err = "--format requires a value" };
        if (std.mem.eql(u8, args[i.*], "text")) {
            out.format = .text;
        } else if (std.mem.eql(u8, args[i.*], "json")) {
            out.format = .json;
        } else return .{ .err = "--format must be 'text' or 'json'" };
        return .consumed;
    } else if (std.mem.eql(u8, a, "--no-color")) {
        // Accepted for CLI uniformity (root.zig, doctest, run, and list-mutants
        // accept it too); a pure no-op because AI output renderers never emit
        // ANSI color. Rejecting it would make `--no-color` inconsistent across
        // subcommands.
        return .consumed;
    }
    return .not_shared;
}

pub const Outcome = struct {
    exit_code: u8,
    body: []const u8,
    format: Format,
    /// The provider mode that produced `body`. The CLI adapter prints it so the
    /// user always sees which provider answered (docs/AI_ASSISTED_UX.md,
    /// "Privacy Guarantees"); it is not part of the schema-closed JSON body.
    provider_mode: Mode = .stub,
};

/// The one-line notice the CLI adapter writes to stderr before an advisory
/// answer, naming the active provider mode.
pub fn providerNotice(arena: std.mem.Allocator, mode: Mode) std.mem.Allocator.Error![]const u8 {
    return arena.print("note: advisory AI provider: {s}\n", .{provider.modeName(mode)});
}

pub const Input = struct {
    flow: Flow,
    /// Required for `explain`/`suggest`; ignored (null) for `review-tests`.
    mutant_ref: ?[]const u8,
    /// Command-local `--ai-provider` override; null means use config.
    provider_override: ?Mode,
    /// Report bytes from `--input-report` or the default path; null means the
    /// report could not be loaded, for the reason in `report_problem`.
    report_json: ?[]const u8,
    /// Why `report_json` is null. Unset means the report was simply absent.
    report_problem: ?ReportProblem = null,
    settings: Settings,
};

/// Resolve the provider for one invocation: the mode must be enabled and
/// allowed (`resolveMode`) AND have an adapter in this build. Shared by every
/// advisory engine so no flow can answer under a mode it did not use.
pub fn resolveProvider(settings: Settings, override: ?Mode) Failure!Mode {
    const mode = try resolveMode(settings, override);
    if (!provider.hasAdapter(mode)) return error.AiProviderUnavailable;
    return mode;
}

/// The loaded report bytes, or the `Failure` matching why they are missing.
pub fn reportBytes(report_json: ?[]const u8, problem: ?ReportProblem) Failure![]const u8 {
    return report_json orelse (problem orelse ReportProblem.missing).failure();
}

/// Run one advisory AI command end to end: resolve the provider, parse the
/// read-only report, resolve the target, build and validate the prompt envelope,
/// call the (stub) provider, validate the response, and render it. Returns a
/// `Failure` for every AI-only error; never mutates the report.
pub fn run(arena: std.mem.Allocator, input: Input, format: Format) RunError!Outcome {
    const mode = try resolveProvider(input.settings, input.provider_override);

    const bytes = try reportBytes(input.report_json, input.report_problem);
    const report = try parseReport(arena, bytes, "mutants");
    try checkReportHeader(report);

    // Resolve the target and check the report fields an answer echoes BEFORE
    // anything is built from them: a malformed report is a report error.
    const anchor: ?std.json.Value = switch (input.flow) {
        .explain, .suggest => blk: {
            const ref = input.mutant_ref orelse return error.AiTargetNotFound;
            const mutant = resolveMutant(report, ref) orelse return error.AiTargetNotFound;
            try checkMutantShape(mutant);
            break :blk mutant;
        },
        .review_tests => blk: {
            try checkReviewShape(arena, report);
            break :blk firstSurvivor(report);
        },
    };

    // Build and validate the prompt request envelope before anything is "sent".
    // A failure here is about the context, never about a provider response.
    var known: ?*const redaction.KnownSet = null;
    // The report identifiers and paths the context carries, which an answer
    // may quote (`unsafeTextQuoting`).
    var quoted: []const []const u8 = &.{};
    if (anchor) |mutant| {
        const built = buildPrompt(arena, input.flow, mode, mutant, report, input.settings) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // A missing, ill-typed or out-of-range report value.
            error.AiReportInvalid => return error.AiReportInvalid,
            // Redaction could not be applied (fail closed), or the serialized
            // prompt could not be re-read.
            else => return error.AiContextInvalid,
        };
        if (validatePrompt(built.value) != .ok) return error.AiContextInvalid;
        known = built.known;
        quoted = try quotedValues(arena, built.value);
    }

    const response: Response = (switch (input.flow) {
        .explain, .suggest => stubMutantResponse(arena, input.flow, anchor.?, input.settings.redact_patterns, known),
        .review_tests => stubReview(arena, report, input.settings.redact_patterns, known),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RedactionFailed => return error.AiContextInvalid,
    };

    // Serialize and validate the provider response before rendering.
    const json = try responseJson(arena, response);
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch return error.AiResponseInvalid;
    const violation = switch (input.flow) {
        .explain => validateExplainResponseQuoting(value, .mutation, quoted),
        else => validateResponseQuoting(input.flow, value, quoted),
    };
    if (violation != .ok) return error.AiResponseInvalid;

    const body = switch (format) {
        .json => json,
        .text => try renderText(arena, response),
    };
    return .{ .exit_code = 0, .body = body, .format = format, .provider_mode = mode };
}
