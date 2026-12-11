// Layer: deterministic_core
//
// `zentinel doctest` orchestration (docs/DOCTEST_SPEC.md, docs/CLI_SPEC.md). It
// reuses the doctest parser, extractor, runner, normalizer, matcher, and
// snapshot modules to execute normal documentation doctests and assemble a
// deterministic zentinel.doctest.report.v1 report. Pure: process execution and
// workspace materialization are injected (the CLI wires the real adapters; tests
// inject mocks). `runMutate` is the mutation-aware entry point: the same normal
// pass first (preflight), then the mutation pass over the cases that passed.
// No cache, no AI.
const std = @import("std");
const builtin = @import("builtin");
const block = @import("doctest/block.zig");
const parser = @import("doctest/parser.zig");
const extractor = @import("doctest/extractor.zig");
const case_mod = @import("doctest/case.zig");
const runner = @import("doctest/runner.zig");
const proc = @import("runner.zig");
const workspace = @import("doctest/workspace.zig");
const normalizer = @import("doctest/normalizer.zig");
const matcher = @import("doctest/matcher.zig");
const snap = @import("doctest/snapshot.zig");
const doc_report = @import("doctest/report.zig");
const mutation = @import("doctest/mutation_experiment.zig");
const mutator_doctest = @import("doctest/mutator_doctest.zig");
const error_codes = @import("error_codes.zig");

pub const Format = enum { text, json };

pub const Options = struct {
    file: ?[]const u8 = null,
    format: Format = .text,
    case_ref: ?[]const u8 = null,
};

pub const ParseError = error{ MissingValue, UnknownOption, InvalidFormat, UnsupportedSubcommand, DuplicateOption };

/// Parse `zentinel doctest` arguments. AI/mutation subcommands (explain, suggest,
/// review-snapshot, suggest-missing, explain-survivor, --mutate) are not owned by
/// this task and are rejected as unsupported.
pub fn parseArgs(args: []const []const u8) ParseError!Options {
    var opts: Options = .{};
    var seen_file = false;
    var seen_format = false;
    var seen_case = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--file")) {
            if (seen_file) return error.DuplicateOption;
            seen_file = true;
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.file = args[i];
        } else if (std.mem.eql(u8, a, "--format")) {
            if (seen_format) return error.DuplicateOption;
            seen_format = true;
            i += 1;
            if (i >= args.len) return error.MissingValue;
            if (std.mem.eql(u8, args[i], "text")) {
                opts.format = .text;
            } else if (std.mem.eql(u8, args[i], "json")) {
                opts.format = .json;
            } else return error.InvalidFormat;
        } else if (std.mem.eql(u8, a, "--case")) {
            if (seen_case) return error.DuplicateOption;
            seen_case = true;
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.case_ref = args[i];
        } else if (std.mem.eql(u8, a, "--no-color")) {
            // Accepted for CLI uniformity (root.zig accepts `--no-color` globally
            // too), but a pure no-op: doctest renderers never emit ANSI color, so
            // there is nothing to suppress and nothing to store. Threading a
            // dead flag into renderText would only re-create an unused parameter.
        } else if (std.mem.startsWith(u8, a, "--")) {
            return error.UnknownOption;
        } else {
            // A bare token is an unsupported subcommand (explain/suggest/...).
            return error.UnsupportedSubcommand;
        }
    }
    return opts;
}

/// How a `zentinel doctest <args>` invocation dispatches. `mutate` is the
/// experimental flag mode; the named variants are the advisory-AI subcommands;
/// `parse` is the ordinary doctest run (handled by `parseArgs`).
pub const Route = enum { mutate, explain, suggest, review_snapshot, suggest_missing, explain_survivor, parse };

/// Decide the doctest dispatch for `args`. A recognized named subcommand in the
/// FIRST positional slot wins BEFORE the `--mutate` flag scan, so e.g.
/// `doctest suggest --mutate` runs the suggest flow rather than being hijacked by
/// `--mutate` appearing later and rejected as a bogus mutate option.
pub fn route(args: []const []const u8) Route {
    if (args.len > 0 and !std.mem.startsWith(u8, args[0], "-")) {
        const sub = args[0];
        if (std.mem.eql(u8, sub, "explain")) return .explain;
        if (std.mem.eql(u8, sub, "suggest")) return .suggest;
        if (std.mem.eql(u8, sub, "review-snapshot")) return .review_snapshot;
        if (std.mem.eql(u8, sub, "suggest-missing")) return .suggest_missing;
        if (std.mem.eql(u8, sub, "explain-survivor")) return .explain_survivor;
    }
    // Experimental opt-in: `--mutate` anywhere (e.g. `doctest --mutate --file X`)
    // selects the mutation-aware doctest prototype -- but only when args[0] is not
    // a named subcommand (handled above).
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--mutate")) return .mutate;
    }
    return .parse;
}

pub const Observation = struct {
    run_id: []const u8,
    started_at: []const u8,
    zentinel_version: []const u8,
    zig_version: []const u8,
    /// Value recorded as `run.project_root` (the CLI records `<project>`).
    project_root: []const u8,
    command: []const u8,
    /// Absolute path of the project root, used only to normalize output (it is
    /// replaced with `<project>` before matching) and never written to the
    /// report. Empty disables the replacement.
    project_root_abs: []const u8 = "",
    /// Platform this run executes on: a case whose producer block declares
    /// `skip:<os>` for it is reported `skipped` instead of run. Tests name a
    /// platform; the CLI leaves the host's.
    host_os: std.Target.Os.Tag = builtin.os.tag,
};

pub const Deps = struct {
    executor: runner.Executor,
    provider: workspace.Provider,
};

pub const Output = struct {
    report: doc_report.Report,
    exit_code: u8,
};

// A per-case workspace-creation failure is isolated as an `.invalid` case by the
// runner, so it never reaches here; the only errors that abort the whole
// run are an unresolved `--case` selector and OOM.
pub const RunError = error{CaseNotFound} || std.mem.Allocator.Error;

/// Lexically normalize a `--file` documentation path so one file has one
/// spelling: `./docs/x.md`, `docs//x.md`, and `docs/./x.md` all become
/// `docs/x.md`. The path is an input to every durable `dt_...` id and to the
/// report's `file`/`source_ref` fields, so without this the same doc produced
/// different ids depending on how it was typed. `..` segments are left alone
/// (the CLI rejects paths that leave the project root).
pub fn normalizeDocPath(arena: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (std.mem.startsWith(u8, path, "/")) try out.append(arena, '/');
    var first = true;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |segment| {
        if (std.mem.eql(u8, segment, ".")) continue;
        if (!first) try out.append(arena, '/');
        first = false;
        try out.appendSlice(arena, segment);
    }
    if (out.items.len == 0) return arena.dupe(u8, path);
    return out.toOwnedSlice(arena);
}

/// Environment variable the CLI sets for every process a doctest spawns. A
/// nested `zentinel doctest` run sees it and refuses to start, so a document
/// that (directly or indirectly) doctests itself cannot recurse without bound.
pub const active_env_var = proc.doctest_active_env_var;

/// Whether a doctest invocation must be refused because it is itself running
/// inside a doctest (`active` is whether `active_env_var` is set). Only the
/// routes that execute documentation examples are refused; the advisory AI
/// subcommands read existing reports and stay available.
pub fn nestedRunRejected(r: Route, active: bool) bool {
    if (!active) return false;
    return switch (r) {
        .parse, .mutate => true,
        .explain, .suggest, .review_snapshot, .suggest_missing, .explain_survivor => false,
    };
}

/// One documentation file of a run: its normalized project-relative path and
/// its bytes.
pub const Doc = struct {
    file: []const u8,
    source: []const u8,
};

/// The documents a bare `zentinel doctest` (no `--file`) validates: the public
/// contract docs that docs/DOCTEST_POLICY.md "Required Docs" lists. Kept sorted
/// so it reads in report order. A project need not have all of them; the CLI
/// validates the ones that exist.
pub const default_doc_files = [_][]const u8{
    "docs/AI_CONTEXT_SCHEMA.md",
    "docs/AI_PROMPT_CONTRACTS.md",
    "docs/CLI_SPEC.md",
    "docs/CONFIG_SPEC.md",
    "docs/DOCTEST_AI_INTEGRATION.md",
    "docs/DOCTEST_SPEC.md",
    "docs/MUTATOR_SPEC.md",
    "docs/REPORT_FORMAT.md",
};

/// Execute normal doctests over `doc_source` and assemble the report. Malformed
/// blocks and invalid groupings are part of the result: each becomes a
/// `status = "invalid"` case, which makes the run exit non-zero.
pub fn run(
    arena: std.mem.Allocator,
    options: Options,
    doc_file: []const u8,
    doc_source: []const u8,
    obs: Observation,
    deps: Deps,
) RunError!Output {
    return runPass(arena, options, &.{.{ .file = doc_file, .source = doc_source }}, obs, deps, .normal);
}

/// `run` over several documents: one report whose cases are ordered by file and
/// line. A `--case` selector resolves against all of them.
pub fn runDocs(
    arena: std.mem.Allocator,
    options: Options,
    docs: []const Doc,
    obs: Observation,
    deps: Deps,
) RunError!Output {
    return runPass(arena, options, docs, obs, deps, .normal);
}

/// `normal` leaves `zig before`/`zig after` pairs `skipped`; `mutate` (the
/// preflight of `zentinel doctest --mutate`) validates them against the stable
/// mutators.
const Pass = enum { normal, mutate };

fn runPass(
    arena: std.mem.Allocator,
    options: Options,
    docs: []const Doc,
    obs: Observation,
    deps: Deps,
    pass: Pass,
) RunError!Output {
    // `run.project_root` is a label (`<project>` from the CLI); only an absolute
    // path can be normalized out of command output.
    const project_root_abs = if (obs.project_root_abs.len > 0)
        obs.project_root_abs
    else if (std.mem.startsWith(u8, obs.project_root, "/"))
        obs.project_root
    else
        "";

    var cases: std.ArrayList(doc_report.Case) = .empty;
    var selector_resolved = false;
    for (docs) |doc| {
        const parsed = try parser.parse(arena, doc.file, doc.source);
        const extracted = try extractor.extract(arena, doc.file, parsed.blocks, parsed.diagnostics);

        var selected: []const case_mod.Case = extracted.cases;
        var invalid: []const extractor.InvalidCase = extracted.invalid;
        if (options.case_ref) |ref| {
            // The selector names exactly one case: look for it document by
            // document and run nothing from a document that does not hold it.
            const picked = selectByRef(extracted, ref) catch |err| switch (err) {
                error.CaseNotFound => continue,
                error.OutOfMemory => return error.OutOfMemory,
            };
            selector_resolved = true;
            selected = if (picked.valid) |c| try arena.dupe(case_mod.Case, &.{c}) else &.{};
            invalid = if (picked.invalid) |ic| try arena.dupe(extractor.InvalidCase, &.{ic}) else &.{};
        }

        for (selected) |c| {
            if (pass == .mutate and c.kind == .mutation) {
                try cases.append(arena, try pairCase(arena, c, parsed.blocks));
                continue;
            }
            try cases.append(arena, try runCase(arena, c, parsed.blocks, deps, project_root_abs, obs));
        }
        for (invalid) |ic| try cases.append(arena, try invalidCase(arena, ic));
        if (selector_resolved) break;
    }
    if (options.case_ref != null and !selector_resolved) return error.CaseNotFound;
    const case_slice = try cases.toOwnedSlice(arena);
    doc_report.sortCases(case_slice);

    const report: doc_report.Report = .{
        .run = .{
            .id = obs.run_id,
            .status = .completed,
            .@"error" = null,
            .zentinel_version = obs.zentinel_version,
            .zig_version = obs.zig_version,
            .command = obs.command,
            .project_root = obs.project_root,
            .started_at = obs.started_at,
            .duration_ms = 0,
        },
        .summary = doc_report.summarize(case_slice),
        .cases = case_slice,
    };
    return .{ .report = report, .exit_code = doc_report.exitCode(report) };
}

/// Report entry for a doctest that could not be planned: never executed, no
/// command or result evidence, one diagnostic with the ZNTL_DOCTEST_* code.
fn invalidCase(arena: std.mem.Allocator, ic: extractor.InvalidCase) std.mem.Allocator.Error!doc_report.Case {
    const diags = try arena.dupe(doc_report.Diagnostic, &.{.{ .code = ic.code, .message = ic.message }});
    return .{
        .id = ic.case.id,
        .file = ic.case.file,
        .line_start = ic.case.line_start,
        .line_end = ic.case.line_end,
        .source_ref = ic.case.source_ref,
        .block_refs = ic.case.block_refs,
        .kind = ic.case.kind,
        .status = .invalid,
        .expectation = null,
        .command = null,
        .result = null,
        .diagnostics = diags,
        .advisory = .{},
    };
}

/// Validate a `zig before` + `zig after` pair: the documented `after` must be
/// exactly what one stable mutator produces from `before`
/// (docs/DOCTEST_MUTATION_STRATEGY.md "Mutation-Aware Documentation"). Nothing
/// is executed, so the entry carries no command or result evidence.
fn pairCase(arena: std.mem.Allocator, c: case_mod.Case, blocks: []const block.Block) std.mem.Allocator.Error!doc_report.Case {
    var status: doc_report.Status = .invalid;
    var diag: ?doc_report.Diagnostic = .{ .code = error_codes.doctest_invalid_block, .message = "mutation example is missing its before or after block" };
    if (c.block_refs.len >= 2) {
        if (blockOfRef(blocks, c, 0)) |before| {
            if (blockOfRef(blocks, c, 1)) |after| {
                const res = try mutator_doctest.validatePair(arena, before.content, after.content);
                if (res.matched) {
                    status = .passed;
                    diag = null;
                } else if (res.parse_error) {
                    diag = .{ .code = "ZNTL_BACKEND_PARSE_ERROR", .message = "could not parse the before block of the mutation example" };
                } else if (res.invalid_candidate) {
                    diag = .{ .code = "ZNTL_MUTATOR_INVALID_CANDIDATE", .message = "a mutator generated an invalid candidate for the before block" };
                } else {
                    status = .failed;
                    diag = .{ .code = error_codes.doctest_snapshot_mismatch, .message = "documented transformation is not produced by any stable mutator" };
                }
            }
        }
    }
    return .{
        .id = c.id,
        .file = c.file,
        .line_start = c.line_start,
        .line_end = c.line_end,
        .source_ref = c.source_ref,
        .block_refs = c.block_refs,
        .kind = c.kind,
        .status = status,
        .expectation = if (c.block_refs.len >= 2) .{ .mode = .exact, .block_ref = c.block_refs[1] } else null,
        .command = null,
        .result = null,
        .diagnostics = if (diag) |d| try arena.dupe(doc_report.Diagnostic, &.{d}) else &.{},
        .advisory = .{},
    };
}

// --- `zentinel doctest --mutate` -------------------------------------------

/// One entry of a mutation-aware report: an ordinary (preflight) doctest case
/// or a `dm_...` mutation entry. Each serializes as its own object shape.
pub const MutateCase = union(enum) {
    ordinary: doc_report.Case,
    mutation: mutation.StableMutationCase,

    pub fn jsonStringify(self: MutateCase, jw: anytype) !void {
        switch (self) {
            inline else => |v| try jw.write(v),
        }
    }

    fn file(self: MutateCase) []const u8 {
        return switch (self) {
            inline else => |v| v.file,
        };
    }

    fn line(self: MutateCase) u32 {
        return switch (self) {
            inline else => |v| v.line_start,
        };
    }

    fn id(self: MutateCase) []const u8 {
        return switch (self) {
            inline else => |v| v.id,
        };
    }
};

/// The ordinary doctest summary keys plus the separate `mutation` partition
/// (docs/DOCTEST_SPEC.md "Mutation-Aware Doctest Reports").
pub const MutateSummary = struct {
    total: u64,
    passed: u64,
    failed: u64,
    compile_error: u64,
    expected_compile_error: u64,
    timeout: u64,
    skipped: u64,
    invalid: u64,
    mutation: mutation.StableMutationSummary,
};

pub const MutateReport = struct {
    schema_version: []const u8 = doc_report.schema_version,
    run: doc_report.Run,
    summary: MutateSummary,
    cases: []const MutateCase,
};

pub const MutateOutput = struct {
    report: MutateReport,
    /// 1 when the normal (preflight) pass has a failing or invalid case, like
    /// `zentinel doctest`. Surviving documentation mutants are reported and do
    /// not change the exit code.
    exit_code: u8,
};

/// File, anchor line, then the ordinary entry ahead of the mutation entries
/// derived from it, then durable id.
fn lessMutateCase(_: void, a: MutateCase, b: MutateCase) bool {
    switch (std.mem.order(u8, a.file(), b.file())) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    if (a.line() != b.line()) return a.line() < b.line();
    const a_mut = a == .mutation;
    const b_mut = b == .mutation;
    if (a_mut != b_mut) return b_mut;
    return std.mem.order(u8, a.id(), b.id()) == .lt;
}

/// `zentinel doctest --mutate`: validate every example normally, then mutate
/// the `zig test` examples that passed. The report holds both the ordinary
/// entries and the mutation entries; `summary` counts the ordinary entries and
/// `summary.mutation` the mutation entries.
pub fn runMutate(
    arena: std.mem.Allocator,
    doc_file: []const u8,
    doc_source: []const u8,
    obs: Observation,
    deps: Deps,
    snippet_runner: mutation.SnippetRunner,
) std.mem.Allocator.Error!MutateOutput {
    const normal = runPass(arena, .{ .file = doc_file, .format = .json }, &.{.{ .file = doc_file, .source = doc_source }}, obs, deps, .mutate) catch |err| switch (err) {
        error.CaseNotFound => unreachable, // no --case selector on this path
        error.OutOfMemory => return error.OutOfMemory,
    };

    var passed: std.ArrayList([]const u8) = .empty;
    for (normal.report.cases) |c| {
        if (c.status == .passed) try passed.append(arena, c.id);
    }
    const mutated = try mutation.stableMutationCases(arena, doc_file, doc_source, snippet_runner, .{ .passed_case_ids = passed.items });

    var cases: std.ArrayList(MutateCase) = .empty;
    for (normal.report.cases) |c| try cases.append(arena, .{ .ordinary = c });
    for (mutated.cases) |c| try cases.append(arena, .{ .mutation = c });
    const case_slice = try cases.toOwnedSlice(arena);
    std.mem.sort(MutateCase, case_slice, {}, lessMutateCase);

    const s = normal.report.summary;
    return .{
        .report = .{
            .run = normal.report.run,
            .summary = .{
                .total = s.total,
                .passed = s.passed,
                .failed = s.failed,
                .compile_error = s.compile_error,
                .expected_compile_error = s.expected_compile_error,
                .timeout = s.timeout,
                .skipped = s.skipped,
                .invalid = s.invalid,
                .mutation = mutated.summary,
            },
            .cases = case_slice,
        },
        .exit_code = normal.exit_code,
    };
}

pub fn mutateToJson(arena: std.mem.Allocator, report: MutateReport) std.mem.Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(arena, report, .{ .whitespace = .indent_2 });
}

/// The block a grouped ref points at. Resolved through the case's recorded
/// block lines; the ref text is only a fallback for hand-built cases.
fn blockOfRef(blocks: []const block.Block, c: case_mod.Case, index: usize) ?block.Block {
    const line = if (index < c.block_lines.len) c.block_lines[index] else case_mod.lineOfRef(c.block_refs[index]);
    return block.findByLine(blocks, line);
}

fn runCase(
    arena: std.mem.Allocator,
    c: case_mod.Case,
    blocks: []const block.Block,
    deps: Deps,
    project_root_abs: []const u8,
    obs: Observation,
) RunError!doc_report.Case {
    const producer = block.findByLine(blocks, c.anchor_line) orelse blocks[0];
    const ctx = runner.Context{
        .arena = arena,
        .root = ".",
        // The workspace path identity incorporates the Zig version
        // (workspace.workspaceName hashes it), so it MUST agree with the version
        // recorded in the report (run.zig_version).
        .zig_version = obs.zig_version,
        .executor = deps.executor,
        .provider = deps.provider,
        .run_id = obs.run_id,
    };
    // A producer that declares `skip:<os>` for this platform is not run at all;
    // a diagnostic names the token so the report says why.
    const cr = if (producer.skip_on != null and producer.skip_on.? == obs.host_os)
        try runner.skippedOnPlatform(ctx, c, obs.host_os)
    else
        try runner.runCase(ctx, c, producer.content);

    // Output is normalized per case: the absolute path of the case's workspace
    // is replaced before the project root that contains it. A CLI example runs
    // in a copy of the project, so its workspace IS its project root.
    var norm_opts = normalizer.Options{ .project_root = project_root_abs };
    if (project_root_abs.len > 0 and cr.workspace_dir.len > 0) {
        norm_opts.workspace_root = try arena.print("{s}/{s}", .{ std.mem.trimEnd(u8, project_root_abs, "/"), cr.workspace_dir });
        norm_opts.workspace_placeholder = if (c.kind == .cli) "<project>" else "<workspace>";
    }

    var status = cr.status;
    var snapshot: ?doc_report.Snapshot = null;
    var expectation: ?doc_report.Expectation = null;

    // Match EVERY following expectation block (a case may carry more than one,
    // e.g. `text output` plus `diagnostic expected`). All must match; the first
    // mismatch -- or, if all match, the first expectation -- is recorded as the
    // snapshot evidence. Each block is matched against the FULL captured stream
    // appropriate for the case kind / mode (see actualOutputFor); only the
    // evidence stored in the report is bounded. Matching a bounded excerpt
    // false-passes an exact expectation that equals the excerpt and false-fails
    // every expectation about output past the limit.
    if (c.block_refs.len > 1 and status != .invalid and status != .skipped) {
        var all_matched = true;
        for (c.block_refs[1..], 1..) |ref, ref_index| {
            const exp = blockOfRef(blocks, c, ref_index) orelse {
                // An expectation that cannot be resolved must never be skipped
                // silently: that would pass the case without checking it.
                all_matched = false;
                continue;
            };
            const mode = matchModeFor(exp);
            const actual = actualOutputFor(c.kind, mode, cr);
            const sr = try snap.compare(arena, c.id, c.file, c.anchor_line, mode, exp.content, actual.text, norm_opts);
            // Default to recording the first expectation; once a mismatch is seen,
            // capture that one instead so the report points at the actual failure.
            if (snapshot == null or (all_matched and !sr.matched)) {
                expectation = .{ .mode = mode, .block_ref = ref };
                snapshot = .{
                    .expected_excerpt = try doc_report.sanitizeUtf8(arena, sr.expected_excerpt),
                    .actual_excerpt = try doc_report.sanitizeUtf8(arena, sr.actual_excerpt),
                    .normalized_expected_excerpt = try doc_report.sanitizeUtf8(arena, sr.normalized_expected),
                    .normalized_actual_excerpt = try doc_report.sanitizeUtf8(arena, sr.normalized_actual),
                    .match_mode = mode,
                    .expected_block_ref = ref,
                    .actual_ref = actual.ref,
                    .matched = sr.matched,
                };
            }
            if (!sr.matched) all_matched = false;
        }
        // A mismatch demotes a passing verdict. A `zig compile_fail` case passes
        // as `expected_compile_error`; a non-matching expected diagnostic must
        // demote it to `compile_error` (docs/DOCTEST_SPEC.md), not stay green.
        // Other passing cases (including config_fail, which passes when validation
        // fails as expected) demote to `failed`.
        if (!all_matched) status = switch (status) {
            .expected_compile_error => .compile_error,
            .passed => .failed,
            else => status,
        };
    }

    const diags = try arena.alloc(doc_report.Diagnostic, cr.diagnostics.len);
    for (cr.diagnostics, 0..) |d, i| diags[i] = .{ .code = d.code, .message = d.message };

    // Command evidence exists only when a command was executed (a rejected CLI
    // example never ran). Zig commands run inside the case workspace; a CLI
    // example runs at the root of its project copy.
    var command: ?doc_report.Command = null;
    if (cr.command) |orig| {
        if (cr.argv) |argv| {
            const safe_argv = try arena.alloc([]const u8, argv.len);
            for (argv, 0..) |arg, i| safe_argv[i] = try doc_report.sanitizeUtf8(arena, arg);
            command = .{
                .original = try doc_report.sanitizeUtf8(arena, orig),
                .argv = safe_argv,
                .cwd = if (c.kind == .cli) "<project>" else "<workspace>",
            };
        }
    }

    // Snapshot evidence lives in `result`, so a case with an expectation always
    // has one -- including config cases, which run no process. A skipped case
    // ran nothing and matched nothing, so it has none.
    const result: ?doc_report.Result = if (status != .skipped and (cr.command != null or producesResult(c.kind) or snapshot != null)) .{
        .exit_code = cr.exit_code,
        .timed_out = cr.timed_out,
        .duration_ms = 0,
        // Excerpts are taken from the full streams, masked or normalized
        // first and bounded after, so neither the absolute workspace path
        // (with its run id) nor its length reaches the report.
        .stdout_excerpt = try doc_report.sanitizeUtf8(arena, try snap.rawExcerpt(arena, cr.stdout)),
        .stderr_excerpt = try doc_report.sanitizeUtf8(arena, try snap.rawExcerpt(arena, cr.stderr)),
        .normalized_stdout_excerpt = try doc_report.sanitizeUtf8(arena, try snap.normalizedExcerpt(arena, cr.stdout, norm_opts)),
        .normalized_stderr_excerpt = try doc_report.sanitizeUtf8(arena, try snap.normalizedExcerpt(arena, cr.stderr, norm_opts)),
        .snapshot = snapshot,
        .failure_summary = failureSummary(status),
    } else null;

    return .{
        .id = c.id,
        .file = c.file,
        .line_start = c.line_start,
        .line_end = c.line_end,
        .source_ref = c.source_ref,
        .block_refs = c.block_refs,
        .kind = c.kind,
        .status = status,
        .expectation = expectation,
        .command = command,
        .result = result,
        .diagnostics = diags,
        .advisory = .{},
    };
}

fn producesResult(kind: case_mod.CaseKind) bool {
    return switch (kind) {
        .zig_compile_pass, .zig_test, .zig_compile_fail, .cli => true,
        .config, .config_fail, .mutation => false,
    };
}

fn failureSummary(status: doc_report.Status) []const u8 {
    return switch (status) {
        .passed, .expected_compile_error, .skipped => "",
        .failed => "doctest output or command failed",
        .compile_error => "doctest compilation failed",
        .timeout => "doctest timed out",
        .invalid => "invalid doctest case",
    };
}

/// Derive a matcher mode from an expectation block's tags. text output defaults
/// to exact; json expected defaults to json; subset/contains/unordered refine it.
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

const ActualOutput = struct { text: []const u8, ref: doc_report.ActualRef };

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
/// - CLI and config cases: stdout (the runner places the config validation
///   diagnostic in the stdout slot).
///
/// Matching the wrong stream is a false-pass or an unsatisfiable expectation: a
/// compile-fail diagnostic compared against the (empty) stdout would vacuously
/// satisfy an empty expectation and could never satisfy a real one.
fn actualOutputFor(kind: case_mod.CaseKind, mode: matcher.Mode, cr: runner.CaseResult) ActualOutput {
    const is_config = kind == .config or kind == .config_fail;
    if (mode == .diagnostic) {
        return .{ .text = if (is_config) cr.stdout else cr.stderr, .ref = .diagnostic };
    }
    const is_json = mode == .json or mode == .json_subset or mode == .json_unordered;
    return switch (kind) {
        .zig_compile_pass, .zig_test, .zig_compile_fail => if (is_json)
            .{ .text = cr.stdout, .ref = .stdout }
        else
            .{ .text = cr.stderr, .ref = .stderr },
        .cli, .config, .config_fail, .mutation => .{ .text = cr.stdout, .ref = .stdout },
    };
}

const Selected = struct {
    valid: ?case_mod.Case = null,
    invalid: ?extractor.InvalidCase = null,
};

/// Resolve a `--case` selector: a durable `dt_...` id or an anchor-line
/// `file:line[:label]` source ref. Source refs resolve against a case anchor
/// line, so a line pointing only at a secondary expectation block does not match
/// any case and yields CaseNotFound. When the selector carries a `:label`
/// suffix, the label must also equal the case's label; a mismatched label is
/// rejected (CaseNotFound) rather than silently ignored, so `file:line:other`
/// cannot resolve to the case labeled differently at that line. An invalid
/// doctest is selectable the same way, so a focused run still reports it.
fn selectByRef(extracted: extractor.Extracted, ref: []const u8) RunError!Selected {
    if (std.mem.startsWith(u8, ref, "dt_")) {
        for (extracted.cases) |c| {
            if (std.mem.eql(u8, c.id, ref)) return .{ .valid = c };
        }
        for (extracted.invalid) |ic| {
            if (std.mem.eql(u8, ic.case.id, ref)) return .{ .invalid = ic };
        }
        return error.CaseNotFound;
    }
    const want = case_mod.parseRef(ref) orelse return error.CaseNotFound;
    for (extracted.cases) |c| {
        if (refSelects(want, c)) return .{ .valid = c };
    }
    for (extracted.invalid) |ic| {
        if (refSelects(want, ic.case)) return .{ .invalid = ic };
    }
    return error.CaseNotFound;
}

fn refSelects(want: case_mod.Ref, c: case_mod.Case) bool {
    if (!std.mem.eql(u8, c.file, want.file) or c.anchor_line != want.line) return false;
    // A `:label` suffix must match the case's label exactly. The selector
    // labeling a case that has none (or a different one) does not resolve.
    if (want.label) |wl| {
        const cl = c.label orelse return false;
        if (!std.mem.eql(u8, cl, wl)) return false;
    }
    return true;
}

// --- Text rendering --------------------------------------------------------

pub fn renderText(arena: std.mem.Allocator, report: doc_report.Report) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, try arena.print("doctest: {d} cases\n", .{report.summary.total}));
    try out.appendSlice(arena, try arena.print(
        "  passed={d} failed={d} compile_error={d} expected_compile_error={d} timeout={d} skipped={d} invalid={d}\n",
        .{ report.summary.passed, report.summary.failed, report.summary.compile_error, report.summary.expected_compile_error, report.summary.timeout, report.summary.skipped, report.summary.invalid },
    ));
    for (report.cases) |c| {
        switch (c.status) {
            .passed, .skipped, .expected_compile_error => continue,
            else => {},
        }
        try out.appendSlice(arena, try arena.print("  {s} {s} {s}\n", .{ c.status.toString(), c.id, c.source_ref }));
        for (c.diagnostics) |d| {
            try out.appendSlice(arena, try arena.print("    {s}: {s}\n", .{ d.code, d.message }));
        }
    }
    return out.toOwnedSlice(arena);
}
