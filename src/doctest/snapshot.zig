// Layer: deterministic_core
//
// Doctest snapshot orchestration (docs/DOCTEST_SPEC.md "Snapshot Tests"). It
// normalizes actual output, matches it against an expectation block under the
// requested mode, and produces a structured result with bounded expected/actual
// evidence and -- on mismatch -- a ZNTL_DOCTEST_SNAPSHOT_MISMATCH diagnostic
// carrying the file, line, and durable case id. Snapshot updates are manual and
// task-scoped: nothing here rewrites expected blocks. No execution occurs.
const std = @import("std");
const normalizer = @import("normalizer.zig");
const matcher = @import("matcher.zig");
const runner = @import("runner.zig");
const proc = @import("../runner.zig");
const error_codes = @import("../error_codes.zig");
const mutation_report = @import("../report.zig");
const block = @import("block.zig");
const case_mod = @import("case.zig");
const doc_report = @import("report.zig");

pub const excerpt_limit = 4096;

pub const Diagnostic = struct {
    code: []const u8,
    message: []const u8,
    file: []const u8,
    line: u32,
    case_id: []const u8,
};

pub const Result = struct {
    matched: bool,
    mode: matcher.Mode,
    case_id: []const u8,
    file: []const u8,
    line: u32,
    expected_excerpt: []const u8,
    actual_excerpt: []const u8,
    normalized_expected: []const u8,
    normalized_actual: []const u8,
    /// ZNTL_DOCTEST_SNAPSHOT_MISMATCH diagnostic when `matched` is false, else null.
    diagnostic: ?Diagnostic,
};

/// Normalize `actual`, match it against `expected` under `mode`, and build a
/// structured result. A regex `expected` is treated as a pattern and is not
/// normalized; every other mode normalizes both sides identically.
pub fn compare(
    arena: std.mem.Allocator,
    case_id: []const u8,
    file: []const u8,
    line: u32,
    mode: matcher.Mode,
    expected: []const u8,
    actual: []const u8,
    opts: normalizer.Options,
) std.mem.Allocator.Error!Result {
    const norm_actual = try normalizer.normalize(arena, actual, opts);
    const norm_expected = if (mode == .regex)
        try arena.dupe(u8, expected)
    else
        try normalizer.normalize(arena, expected, opts);

    const matched = try matcher.match(arena, mode, norm_expected, norm_actual);

    var diag: ?Diagnostic = null;
    if (!matched) {
        diag = .{
            .code = error_codes.doctest_snapshot_mismatch,
            .message = "doctest output did not match the expected snapshot",
            .file = file,
            .line = line,
            .case_id = case_id,
        };
    }

    return .{
        .matched = matched,
        .mode = mode,
        .case_id = case_id,
        .file = file,
        .line = line,
        .expected_excerpt = try bounded(arena, expected),
        .actual_excerpt = try rawExcerpt(arena, actual),
        .normalized_expected = try bounded(arena, norm_expected),
        .normalized_actual = try bounded(arena, norm_actual),
        .diagnostic = diag,
    };
}

/// The match mode an expectation block declares.
pub fn matchModeFor(b: block.Block) matcher.Mode {
    // A `diagnostic expected` block matches a compiler/config/runtime diagnostic
    // with line/column numbers collapsed (matcher.diagnosticText), regardless of
    // the producer language.
    if (b.language == .diagnostic) return .diagnostic;
    if (b.language == .json) {
        return switch (b.match_mode) {
            .subset => .json_subset,
            .unordered => .json_unordered,
            else => .json,
        };
    }
    return switch (b.match_mode) {
        .contains => .contains,
        .regex => .regex,
        else => .exact,
    };
}

pub const ActualOutput = struct { text: []const u8, ref: doc_report.ActualRef };

/// Choose which captured stream an expectation block is matched against, plus the
/// `actual_ref` recorded in the report (docs/DOCTEST_BLOCK_FORMATS.md "Matched
/// stream"). Always the FULL stream, never the bounded excerpt.
///
/// - `diagnostic expected`: the config validation diagnostic for config cases,
///   stderr (compiler / runtime diagnostics) otherwise.
/// - Zig cases: the compiler and the `zig test` runner both write to stderr, and
///   so does `std.debug.print`, so text expectations match stderr. A JSON
///   expectation matches stdout, the only stream a snippet can keep free of
///   runner chatter.
/// - CLI cases: stdout (the command's report / output).
/// - Config cases: the validation diagnostic, which the runner puts on stdout.
pub fn actualOutputFor(kind: case_mod.CaseKind, mode: matcher.Mode, stdout: []const u8, stderr: []const u8) ActualOutput {
    const is_config = kind == .config or kind == .config_fail;
    if (mode == .diagnostic) {
        return .{ .text = if (is_config) stdout else stderr, .ref = .diagnostic };
    }
    const is_json = mode == .json or mode == .json_subset or mode == .json_unordered;
    return switch (kind) {
        .zig_compile_pass, .zig_test, .zig_compile_fail => if (is_json)
            .{ .text = stdout, .ref = .stdout }
        else
            .{ .text = stderr, .ref = .stderr },
        .cli, .config, .config_fail, .mutation => .{ .text = stdout, .ref = .stdout },
    };
}

/// The block a grouped ref points at. Resolved through the case's recorded
/// block lines; the ref text is only a fallback for hand-built cases.
pub fn blockOfRef(blocks: []const block.Block, c: case_mod.Case, index: usize) ?block.Block {
    const line = if (index < c.block_lines.len) c.block_lines[index] else case_mod.lineOfRef(c.block_refs[index]);
    return block.findByLine(blocks, line);
}

/// One expectation block's comparison.
pub const Checked = struct {
    block_ref: []const u8,
    actual_ref: doc_report.ActualRef,
    result: Result,
};

pub const Expectations = struct {
    /// Every expectation block resolved and matched (true when there are none).
    all_matched: bool,
    /// The first expectation that did not match, or the first expectation
    /// when all matched; null when the case has none that resolved.
    recorded: ?Checked,
    /// The ref of the first expectation that did not match, including one
    /// whose block could not be resolved; null when all matched.
    first_mismatch_ref: ?[]const u8,
};

/// Match EVERY expectation block of `c` (a case may carry more than one, e.g.
/// `text output` plus `diagnostic expected`) against the captured streams.
/// All must match. Each block is matched against the full stream its case kind
/// and mode select (actualOutputFor); only the evidence is bounded. This is
/// the one matcher both an ordinary doctest run and the mutation pass use, so
/// a documentation mutant is judged against its example's expectations
/// exactly as the example itself is (docs/DOCTEST_SPEC.md).
pub fn checkExpectations(
    arena: std.mem.Allocator,
    c: case_mod.Case,
    blocks: []const block.Block,
    stdout: []const u8,
    stderr: []const u8,
    opts: normalizer.Options,
) std.mem.Allocator.Error!Expectations {
    var out: Expectations = .{ .all_matched = true, .recorded = null, .first_mismatch_ref = null };
    if (c.block_refs.len <= 1) return out;
    for (c.block_refs[1..], 1..) |ref, ref_index| {
        const exp = blockOfRef(blocks, c, ref_index) orelse {
            // An expectation that cannot be resolved must never be skipped
            // silently: that would pass the case without checking it.
            if (out.all_matched) out.first_mismatch_ref = ref;
            out.all_matched = false;
            continue;
        };
        const mode = matchModeFor(exp);
        const actual = actualOutputFor(c.kind, mode, stdout, stderr);
        const sr = try compare(arena, c.id, c.file, c.anchor_line, mode, exp.content, actual.text, opts);
        // Default to recording the first expectation; once a mismatch is seen,
        // capture that one instead so the report points at the actual failure.
        if (out.recorded == null or (out.all_matched and !sr.matched)) {
            out.recorded = .{ .block_ref = ref, .actual_ref = actual.ref, .result = sr };
        }
        if (!sr.matched) {
            if (out.all_matched) out.first_mismatch_ref = ref;
            out.all_matched = false;
        }
    }
    return out;
}

/// Compare a doctest case's actual stdout (from the runner) against an
/// expectation block.
pub fn matchResultOutput(
    arena: std.mem.Allocator,
    result: runner.CaseResult,
    file: []const u8,
    line: u32,
    mode: matcher.Mode,
    expected: []const u8,
    opts: normalizer.Options,
) std.mem.Allocator.Error!Result {
    return compare(arena, result.id, file, line, mode, expected, result.stdout_excerpt, opts);
}

/// Deterministic multi-line mismatch report for diagnostics and snapshots.
pub fn renderDiagnostic(arena: std.mem.Allocator, r: Result) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    if (r.diagnostic) |d| {
        try out.appendSlice(arena, try arena.print("{s} at {s}:{d} ({s})\n", .{ d.code, d.file, d.line, d.case_id }));
    } else {
        try out.appendSlice(arena, try arena.print("match at {s}:{d} ({s})\n", .{ r.file, r.line, r.case_id }));
    }
    try out.appendSlice(arena, try arena.print("mode: {s}\n", .{r.mode.toString()}));
    try out.appendSlice(arena, "--- expected (normalized) ---\n");
    try out.appendSlice(arena, std.mem.trimEnd(u8, r.normalized_expected, "\n"));
    try out.appendSlice(arena, "\n--- actual (normalized) ---\n");
    try out.appendSlice(arena, std.mem.trimEnd(u8, r.normalized_actual, "\n"));
    try out.appendSlice(arena, "\n");
    return out.toOwnedSlice(arena);
}

/// The report's raw excerpt of captured output: machine- and run-specific
/// text masked exactly as mutation command evidence masks it (absolute paths
/// become `<path>`, `0x` addresses `0x<addr>`, a panic's thread id `<tid>`),
/// then bounded. Masking first keeps the cut point independent of how long
/// the project's absolute path is, so the excerpt is the same on every run
/// and machine (docs/DOCTEST_SPEC.md "Doctest Reports"). Verdicts never read
/// it: expectations are matched against the full, doctest-normalized output.
pub fn rawExcerpt(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    return bounded(arena, try mutation_report.normalizeExcerpt(arena, text));
}

/// The report's normalized excerpt: the full output after doctest
/// normalization, then bounded.
pub fn normalizedExcerpt(arena: std.mem.Allocator, text: []const u8, opts: normalizer.Options) std.mem.Allocator.Error![]const u8 {
    return bounded(arena, try normalizer.normalize(arena, text, opts));
}

fn bounded(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    // Cut on a UTF-8 codepoint boundary, not a raw byte index: a multibyte
    // character straddling `excerpt_limit` would otherwise be sliced mid-sequence
    // and yield an invalid-UTF-8 excerpt in the report. utf8BoundaryLen walks back
    // off any continuation byte so the kept prefix is always well-formed.
    const len = proc.utf8BoundaryLen(text, excerpt_limit);
    return arena.dupe(u8, text[0..len]);
}
