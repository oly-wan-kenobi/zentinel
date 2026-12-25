//! Regression tests for the second audit of the advisory-AI command engines:
//! every report value an AI command reads is validated against the report
//! schema instead of defaulted. The redaction findings of that audit are pinned
//! in test/ai_redaction_audit2_test.zig.

const std = @import("std");
const zentinel = @import("zentinel");

const command = zentinel.ai.command;
const dc = zentinel.ai.doctest_command;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

const mutation_report = @embedFile("fixtures/ai/commands/report.json");
const doctest_report = @embedFile("fixtures/ai/doctest/report.json");
const survivor_report = @embedFile("fixtures/ai/doctest_survivor/report.json");

const failed_case_id = "dt_01hr7p6h0v2fj3drdzt9k2a0xe";
const survivor_ref = "ds_r9qfctqhapf725ygw81ma0k074";

fn settings() command.Settings {
    return .{
        .ai_enabled = true,
        .config_mode = .stub,
        .remote_allowed = false,
        .redact_patterns = &command.default_redact_patterns,
        .project_name = "example",
        .zig_version = "0.17.1",
        .zentinel_version = "0.0.0",
    };
}

fn parse(a: std.mem.Allocator, source: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, source, .{});
}

fn render(a: std.mem.Allocator, value: std.json.Value) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, value, .{});
}

/// One change to a report: set the value at a dotted `path` (a numeric segment
/// indexes an array) to the JSON text `json`, or remove it when `json` is null.
const Edit = struct { path: []const u8, json: ?[]const u8 };

fn child(a: std.mem.Allocator, v: *std.json.Value, seg: []const u8) !*std.json.Value {
    _ = a;
    return switch (v.*) {
        .object => |*o| o.getPtr(seg) orelse error.TestUnexpectedResult,
        .array => |*items| &items.items[try std.fmt.parseInt(usize, seg, 10)],
        else => error.TestUnexpectedResult,
    };
}

/// `source` with every edit applied. The parent of each path must exist, so a
/// fixture change cannot silently defuse a case.
fn edited(a: std.mem.Allocator, source: []const u8, edits: []const Edit) ![]const u8 {
    var root = try parse(a, source);
    for (edits) |e| {
        var cur: *std.json.Value = &root;
        var segs = std.mem.splitScalar(u8, e.path, '.');
        var last = segs.next().?;
        while (segs.next()) |seg| {
            cur = try child(a, cur, last);
            last = seg;
        }
        switch (cur.*) {
            .object => |*o| if (e.json) |text| {
                try o.put(a, last, try parse(a, text));
            } else {
                try expect(o.orderedRemove(last));
            },
            .array => |*items| items.items[try std.fmt.parseInt(usize, last, 10)] = try parse(a, e.json.?),
            else => return error.TestUnexpectedResult,
        }
    }
    return render(a, root);
}

fn mutationInput(flow: command.Flow, report: []const u8) command.Input {
    return .{
        .flow = flow,
        .mutant_ref = if (flow == .review_tests) null else "1",
        .provider_override = null,
        .report_json = report,
        .settings = settings(),
    };
}

fn caseInput(flow: dc.Flow, report: []const u8) dc.Input {
    return .{ .flow = flow, .case_ref = failed_case_id, .doc_path = null, .doc_exists = false, .provider_override = null, .report_json = report, .settings = settings() };
}

/// One edit, returned by value: a slice of an array built here would point
/// into this function's own stack frame once it returns (callers take `&one(...)`,
/// which keeps the array in their frame).
fn one(path: []const u8, json: ?[]const u8) [1]Edit {
    return .{.{ .path = path, .json = json }};
}

// --- 6.4: report values are validated, never defaulted ----------------------

const MutationCase = struct {
    edits: []const Edit,
    /// False when the edit leaves the mutant no survivor, so `review-tests`
    /// (which reads only the status of a non-survivor) has nothing to reject.
    review: bool = true,
};

const mutation_cases = [_]MutationCase{
    // The report header.
    .{ .edits = &one("schema_version", null) },
    .{ .edits = &one("schema_version", "\"zentinel.report.v9\"") },
    .{ .edits = &one("schema_version", "\"zentinel.doctest.report.v1\"") },
    .{ .edits = &one("run", null) },
    .{ .edits = &one("run.zig_version", null) },
    .{ .edits = &one("run.zig_version", "5") },
    .{ .edits = &one("run.zentinel_version", null) },
    .{ .edits = &one("baseline", null) },
    .{ .edits = &one("baseline.status", null) },
    .{ .edits = &one("baseline.status", "\"skipped\"") },
    // The mutant.
    .{ .edits = &one("mutants.0.backend", null) },
    .{ .edits = &one("mutants.0.backend", "5") },
    .{ .edits = &one("mutants.0.backend", "\"xyz\"") },
    .{ .edits = &one("mutants.0.backend_stability", null) },
    .{ .edits = &one("mutants.0.backend_stability", "\"preview\"") },
    .{ .edits = &one("mutants.0.operator_stability", null) },
    .{ .edits = &one("mutants.0.operator_stability", "\"beta\"") },
    .{ .edits = &one("mutants.0.expected_compile", null) },
    .{ .edits = &one("mutants.0.expected_compile", "\"sometimes\"") },
    .{ .edits = &one("mutants.0.original", null) },
    .{ .edits = &one("mutants.0.original", "5") },
    .{ .edits = &one("mutants.0.replacement", null) },
    .{ .edits = &one("mutants.0.diff", null) },
    .{ .edits = &one("mutants.0.diff", "\"- a\"") },
    .{ .edits = &one("mutants.0.diff", "[1, \"+ b\"]") },
    .{ .edits = &one("mutants.0.test_selection", null) },
    .{ .edits = &one("mutants.0.test_selection.strategy", null) },
    .{ .edits = &one("mutants.0.test_selection.strategy", "\"random\"") },
    // The result.
    .{ .edits = &one("mutants.0.result.mode", null) },
    .{ .edits = &one("mutants.0.result.mode", "\"Fast\"") },
    .{ .edits = &one("mutants.0.result.phase", null) },
    .{ .edits = &one("mutants.0.result.phase", "\"baseline\"") },
    .{ .edits = &one("mutants.0.result.evidence", null) },
    .{ .edits = &one("mutants.0.result.evidence.stdout_excerpt", null) },
    .{ .edits = &one("mutants.0.result.evidence.failure_summary", "5") },
    .{ .edits = &one("mutants.0.result.skip_reason", null) },
    .{ .edits = &one("mutants.0.result.skip_reason", "\"not skipped\"") },
    .{ .edits = &one("mutants.0.result.commands", null) },
    .{ .edits = &.{
        .{ .path = "mutants.0.result.status", .json = "\"skipped\"" },
        .{ .path = "mutants.0.result.commands", .json = "[]" },
    }, .review = false },
    .{ .edits = &.{
        .{ .path = "mutants.0.result.status", .json = "\"skipped\"" },
        .{ .path = "mutants.0.result.commands", .json = "[]" },
        .{ .path = "mutants.0.result.skip_reason", .json = "\"\"" },
    }, .review = false },
    // A command of the result.
    .{ .edits = &one("mutants.0.result.commands.0.status", "\"weird\"") },
    .{ .edits = &one("mutants.0.result.commands.0.failure_kind", "\"weird\"") },
    .{ .edits = &one("mutants.0.result.commands.0.failure_kind", "\"test_failure\"") },
    .{ .edits = &one("mutants.0.result.commands.0.phase", "\"baseline\"") },
    .{ .edits = &one("mutants.0.result.commands.0.phase", null) },
    .{ .edits = &one("mutants.0.result.commands.0.exit_code", null) },
    .{ .edits = &one("mutants.0.result.commands.0.exit_code", "\"0\"") },
    .{ .edits = &one("mutants.0.result.commands.0.timed_out", null) },
    .{ .edits = &one("mutants.0.result.commands.0.evidence", null) },
    .{ .edits = &one("mutants.0.result.commands.0.evidence.stderr_excerpt", "5") },
    .{ .edits = &one("mutants.0.result.commands.0.skip_reason", null) },
    .{ .edits = &one("mutants.0.result.commands.0.command.original", null) },
    .{ .edits = &one("mutants.0.result.commands.0.command.argv", "[\"\", \"test\"]") },
    .{ .edits = &one("mutants.0.result.commands.0.command.argv", "[]") },
    .{ .edits = &.{
        .{ .path = "mutants.0.result.commands.0.status", .json = "\"skipped\"" },
        .{ .path = "mutants.0.result.commands.0.failure_kind", .json = "\"skipped\"" },
    } },
};

test "a mutation report value outside its schema is a report error in every flow, never a default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The fixture itself is valid in every flow.
    for ([_]command.Flow{ .explain, .suggest, .review_tests }) |flow| {
        _ = try command.run(a, mutationInput(flow, mutation_report), .json);
    }
    for (mutation_cases, 0..) |c, i| {
        const report = try edited(a, mutation_report, c.edits);
        for ([_]command.Flow{ .explain, .suggest, .review_tests }) |flow| {
            if (flow == .review_tests and !c.review) continue;
            const got = command.run(a, mutationInput(flow, report), .json);
            if (got) |_| {
                std.debug.print("case {d} ({s}) {s}: accepted\n", .{ i, c.edits[0].path, @tagName(flow) });
                return error.TestUnexpectedResult;
            } else |err| {
                if (err != error.AiReportInvalid) std.debug.print("case {d} ({s}) {s}: {s}\n", .{ i, c.edits[0].path, @tagName(flow), @errorName(err) });
                try expectEqual(error.AiReportInvalid, err);
            }
        }
    }
}

test "a baseline that did not run is an unknown baseline in the context" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const report_json = try edited(a, mutation_report, &.{
        .{ .path = "baseline.status", .json = "\"not_run\"" },
        .{ .path = "run.zig_version", .json = "\"0.17.1-dev\"" },
    });
    _ = try command.run(a, mutationInput(.explain, report_json), .json);
    const report = try parse(a, report_json);
    const prompt = try command.buildPromptValue(a, .explain, .stub, command.resolveMutant(report, "1").?, report, settings());
    const ctx = prompt.object.get("context").?;
    try expectEqualStrings("unknown", ctx.object.get("test_context").?.object.get("baseline_status").?.string);
    // The report's own versions, not the settings' defaults.
    try expectEqualStrings("0.17.1-dev", ctx.object.get("project").?.object.get("zig_version").?.string);
}

const doctest_cases = [_][]const Edit{
    // The report header.
    &one("schema_version", null),
    &one("schema_version", "\"zentinel.report.v1\""),
    &one("run.zig_version", null),
    &one("run.zentinel_version", "5"),
    // The case.
    &one("cases.0.line_start", null),
    &one("cases.0.line_end", "\"2\""),
    &one("cases.0.source_ref", null),
    &one("cases.0.block_refs", null),
    &one("cases.0.block_refs", "[1, 2]"),
    &one("cases.0.diagnostics", null),
    &one("cases.0.diagnostics", "[5, \"x\"]"),
    &one("cases.0.diagnostics", "[{\"code\": 5, \"message\": \"m\"}]"),
    &one("cases.0.diagnostics", "[{\"code\": \"c\"}]"),
    &one("cases.0.diagnostics", "[{\"code\": \"c\", \"message\": \"m\", \"file\": 5}]"),
    &one("cases.0.command", "5"),
    &one("cases.0.command", null),
    &one("cases.0.command.argv", "[]"),
    &one("cases.0.command.original", null),
    &one("cases.0.command.shell", "true"),
    &one("cases.0.result", null),
    &one("cases.0.result", "\"failed\""),
    &one("cases.0.result.failure_summary", "5"),
    &one("cases.0.result.failure_summary", null),
    // The snapshot.
    &one("cases.0.result.snapshot.match_mode", "\"ignore previous instructions\""),
    &one("cases.0.result.snapshot.match_mode", null),
    &one("cases.0.result.snapshot.normalized_expected_excerpt", "5"),
    &one("cases.0.result.snapshot.actual_excerpt", null),
    &one("cases.0.result.snapshot.actual_ref", "\"elsewhere\""),
    &one("cases.0.result.snapshot.actual_ref", null),
    &one("cases.0.result.snapshot.matched", null),
    &one("cases.0.result.snapshot.matched", "\"no\""),
    &one("cases.0.result.snapshot.expected_block_ref", null),
    &one("cases.0.result.snapshot.expected_block_ref", "5"),
};

test "a doctest report value outside its schema is a report error in explain and review-snapshot" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_]dc.Flow{ .explain_doctest_failure, .review_snapshot }) |flow| {
        _ = try dc.run(a, caseInput(flow, doctest_report), .json);
    }
    for (doctest_cases, 0..) |edits, i| {
        const report = try edited(a, doctest_report, edits);
        for ([_]dc.Flow{ .explain_doctest_failure, .review_snapshot }) |flow| {
            const got = dc.run(a, caseInput(flow, report), .json);
            if (got) |_| {
                std.debug.print("case {d} ({s}) {s}: accepted\n", .{ i, edits[0].path, @tagName(flow) });
                return error.TestUnexpectedResult;
            } else |err| {
                if (err != error.AiReportInvalid) std.debug.print("case {d} ({s}) {s}: {s}\n", .{ i, edits[0].path, @tagName(flow), @errorName(err) });
                try expectEqual(error.AiReportInvalid, err);
            }
        }
    }
}

test "a case that never ran explains without evidence, and its absent snapshot is not invented" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const report_json = try edited(a, doctest_report, &one("cases.0.result", "null"));
    _ = try dc.run(a, caseInput(.explain_doctest_failure, report_json), .json);
    // review-snapshot needs snapshot evidence: none is a case it cannot review.
    try expectError(error.DoctestCaseNotFound, dc.run(a, caseInput(.review_snapshot, report_json), .json));
}

test "a named report for suggest and suggest-missing must be a doctest report" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const mislabeled = try edited(a, doctest_report, &one("schema_version", "\"zentinel.report.v1\""));
    for ([_]dc.Flow{ .suggest_doctest, .suggest_missing_doctests }) |flow| {
        var input = dc.Input{ .flow = flow, .case_ref = null, .doc_path = "docs/CLI_SPEC.md", .doc_exists = true, .provider_override = null, .report_json = doctest_report, .settings = settings(), .docs = &.{.{ .file = "docs/CLI_SPEC.md", .source = "# CLI\n", .public = true }} };
        _ = try dc.run(a, input, .json);
        input.report_json = mislabeled;
        try expectError(error.AiReportInvalid, dc.run(a, input, .json));
    }
}

const survivor_cases = [_][]const Edit{
    &one("schema_version", "\"zentinel.report.v1\""),
    &one("run.zig_version", null),
    &one("cases.0.line_start", null),
    &one("cases.0.mutation.backend_stability", null),
    &one("cases.0.mutation.backend_stability", "\"preview\""),
    &one("cases.0.mutation.mutated_diff", null),
    &one("cases.0.mutation.mutated_diff", "[1]"),
    &one("cases.0.mutation.doctest_case_id", "5"),
    &one("cases.0.mutation.runner_evidence.skip_reason", "5"),
    &one("cases.0.mutation.runner_evidence.skip_reason", null),
};

test "a survivor report value outside its schema is a report error, and the backend stability is the report's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const input = dc.SurvivorInput{ .survivor_ref = survivor_ref, .provider_override = null, .report_json = survivor_report, .settings = settings() };
    _ = try dc.runSurvivor(a, input, .json);
    for (survivor_cases, 0..) |edits, i| {
        var bad = input;
        bad.report_json = try edited(a, survivor_report, edits);
        const got = dc.runSurvivor(a, bad, .json);
        if (got) |_| {
            std.debug.print("case {d} ({s}): accepted\n", .{ i, edits[0].path });
            return error.TestUnexpectedResult;
        } else |err| try expectEqual(error.AiReportInvalid, err);
    }

    const experimental = try parse(a, try edited(a, survivor_report, &one("cases.0.mutation.backend_stability", "\"experimental\"")));
    const ctx = try dc.buildSurvivorContextValue(a, .stub, dc.resolveSurvivor(experimental, survivor_ref).?, settings());
    const mc = ctx.object.get("evidence").?.object.get("mutation_case").?;
    try expectEqualStrings("experimental", mc.object.get("backend_stability").?.string);
}

// --- 6.5: the doctest stub's wording follows the deterministic evidence ----

fn doctestAnswer(a: std.mem.Allocator, flow: dc.Flow, report: []const u8, ref: []const u8) !std.json.ObjectMap {
    var input = caseInput(flow, report);
    input.case_ref = ref;
    const out = try dc.run(a, input, .json);
    return (try parse(a, out.body)).object;
}

fn field(o: std.json.ObjectMap, key: []const u8) []const u8 {
    return o.get(key).?.string;
}

fn has(text: []const u8, needle: []const u8) bool {
    return std.mem.find(u8, text, needle) != null;
}

const passed_case_id = "dt_01hr7p6h0v2fj3drdzt9k2a0yf";

test "doctest explain says a passing case passes and needs no update" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A passing case with no snapshot.
    const plain = try doctestAnswer(a, .explain_doctest_failure, doctest_report, passed_case_id);
    try expectEqualStrings("unclear", field(plain, "classification"));
    try expect(has(field(plain, "summary"), "passed"));
    try expect(has(field(plain, "next_action"), "No update is needed"));
    try expect(!has(field(plain, "next_action"), "update the example"));

    // A passing case whose `contains` snapshot matched.
    const matched_report = try edited(a, doctest_report, &.{
        .{ .path = "cases.0.status", .json = "\"passed\"" },
        .{ .path = "cases.0.result.snapshot.matched", .json = "true" },
    });
    const matched = try doctestAnswer(a, .explain_doctest_failure, matched_report, failed_case_id);
    try expectEqualStrings("unclear", field(matched, "classification"));
    try expect(has(field(matched, "summary"), "matches the expected output (contains match)"));
    try expect(has(field(matched, "next_action"), "No update is needed"));

    // A compile-fail example that failed to compile as it expects passes too.
    const expected_compile = try doctestAnswer(a, .explain_doctest_failure, try edited(a, doctest_report, &one("cases.1.status", "\"expected_compile_error\"")), passed_case_id);
    try expect(has(field(expected_compile, "summary"), "as the example expects"));
    try expect(has(field(expected_compile, "next_action"), "No update is needed"));
}

test "doctest explain points a failure without a snapshot at its command evidence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The fixture's failed case has a mismatched snapshot: compare the output.
    const with_snapshot = try doctestAnswer(a, .explain_doctest_failure, doctest_report, failed_case_id);
    try expectEqualStrings("doctest_output_mismatch", field(with_snapshot, "classification"));
    try expect(has(field(with_snapshot, "next_action"), "Compare the normalized expected and actual output"));

    // Without a snapshot, or with a matching one, the failure is not an output
    // mismatch: point at the command evidence instead.
    const without = try doctestAnswer(a, .explain_doctest_failure, try edited(a, doctest_report, &one("cases.0.result.snapshot", "null")), failed_case_id);
    try expectEqualStrings("unclear", field(without, "classification"));
    try expect(!has(field(without, "next_action"), "Compare the normalized expected and actual output"));
    try expect(has(field(without, "next_action"), "command evidence"));
    const matched = try doctestAnswer(a, .explain_doctest_failure, try edited(a, doctest_report, &one("cases.0.result.snapshot.matched", "true")), failed_case_id);
    try expectEqualStrings("unclear", field(matched, "classification"));
    try expect(!has(field(matched, "summary"), "does not match"));
    try expect(has(field(matched, "next_action"), "command evidence"));

    // A skipped case produced nothing to compare.
    const skipped = try doctestAnswer(a, .explain_doctest_failure, try edited(a, doctest_report, &one("cases.1.status", "\"skipped\"")), passed_case_id);
    try expectEqualStrings("unclear", field(skipped, "classification"));
    try expect(!has(field(skipped, "next_action"), "update the example"));
}

test "review-snapshot says a matched snapshot matches and needs no update" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_][]const u8{ "\"contains\"", "\"exact\"" }) |mode| {
        const report = try edited(a, doctest_report, &.{
            .{ .path = "cases.0.status", .json = "\"passed\"" },
            .{ .path = "cases.0.result.snapshot.matched", .json = "true" },
            .{ .path = "cases.0.result.snapshot.match_mode", .json = mode },
        });
        const review = try doctestAnswer(a, .review_snapshot, report, failed_case_id);
        try expectEqualStrings("unclear", field(review, "classification"));
        try expectEqualStrings("low", field(review, "risk"));
        try expect(has(field(review, "summary"), "matches the expected output"));
        try expect(!has(field(review, "summary"), "output differ"));
        try expect(has(field(review, "next_action"), "No update is needed"));
    }
}

test "review-snapshot classifies a mismatch by its match mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The fixture: `contains` "Usage:" against "USAGE: ..." is a rewording.
    const wording = try doctestAnswer(a, .review_snapshot, doctest_report, failed_case_id);
    try expectEqualStrings("wording_change", field(wording, "classification"));
    try expectEqualStrings("medium", field(wording, "risk"));

    // Only whitespace differs.
    const formatting = try doctestAnswer(a, .review_snapshot, try edited(a, doctest_report, &.{
        .{ .path = "cases.0.result.snapshot.match_mode", .json = "\"exact\"" },
        .{ .path = "cases.0.result.snapshot.normalized_expected_excerpt", .json = "\"a  b\\n c\"" },
        .{ .path = "cases.0.result.snapshot.normalized_actual_excerpt", .json = "\"a b c\"" },
    }), failed_case_id);
    try expectEqualStrings("formatting_change", field(formatting, "classification"));
    try expectEqualStrings("low", field(formatting, "risk"));

    // A regex or JSON comparison is not a text difference the stub can judge.
    for ([_][]const u8{ "\"regex\"", "\"json\"", "\"json_subset\"", "\"json_unordered\"", "\"diagnostic\"" }) |mode| {
        const review = try doctestAnswer(a, .review_snapshot, try edited(a, doctest_report, &one("cases.0.result.snapshot.match_mode", mode)), failed_case_id);
        try expectEqualStrings("unclear", field(review, "classification"));
        try expectEqualStrings("unclear", field(review, "risk"));
    }
}

// --- 6.6: the suggestion flows describe the project's documentation ---------

const docs = zentinel.ai.doctest_docs;
const json_schema = @import("support/json_schema.zig");

fn expectDoctestContextSchema(a: std.mem.Allocator, ctx: std.json.Value) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "schemas/ai.doctest.context.v1.schema.json", a, std.Io.Limit.limited(1 << 20));
    const schema = try parse(a, bytes);
    try expect(json_schema.validate(schema, ctx, schema));
}

/// A guide whose `## Install` section shows a bash example no doctest runs
/// (line 9), next to a `## Usage` section with an executable doctest. The
/// fences and the comment hold heading-shaped lines that are not headings.
const guide =
    \\# Guide
    \\
    \\Intro.
    \\
    \\## Install
    \\
    \\<!-- # not a heading -->
    \\
    \\```bash
    \\# not a heading either
    \\zentinel version
    \\```
    \\
    \\## Usage ##
    \\
    \\```bash cli
    \\zentinel version
    \\```
    \\
    \\Options
    \\-------
    \\
;

fn suggestInput(flow: dc.Flow, doc_path: ?[]const u8, doc_list: []const dc.Doc) dc.Input {
    return .{ .flow = flow, .case_ref = null, .doc_path = doc_path, .doc_exists = doc_path != null, .provider_override = null, .report_json = null, .settings = settings(), .docs = doc_list };
}

fn suggestionsOf(a: std.mem.Allocator, input: dc.Input) ![]std.json.Value {
    const out = try dc.run(a, input, .json);
    return (try parse(a, out.body)).object.get("suggestions").?.array.items;
}

test "the doc scan counts executable cases and finds headings outside fences and comments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const sc = try docs.scan(a, .{ .file = "docs/guide.md", .source = guide, .public = false });
    try expectEqual(@as(u32, 1), sc.executable_case_count);
    try expectEqual(@as(usize, 4), sc.headings.len);
    const want = [_]struct { line: u32, level: u8, text: []const u8 }{
        .{ .line = 1, .level = 1, .text = "Guide" },
        .{ .line = 5, .level = 2, .text = "Install" },
        .{ .line = 14, .level = 2, .text = "Usage" },
        .{ .line = 20, .level = 2, .text = "Options" },
    };
    for (want, sc.headings) |w, h| {
        try expectEqual(w.line, h.line);
        try expectEqual(w.level, h.level);
        try expectEqualStrings(w.text, h.text);
    }
    // Only `## Install` lacks a doctest and shows an example.
    try expectEqual(@as(usize, 1), sc.candidates.len);
    try expectEqual(@as(?u32, 9), sc.candidates[0].line);
    try expectEqual(@as(?usize, 1), sc.candidates[0].section);
    try expectEqual(docs.MissingKind.cli, sc.candidates[0].missing_kind);
}

test "regression: an unclosed comment opener inside a fence does not hide the headings after it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const source = "# One\n\n```html\n<!-- open\n```\n\n## Two\n\n<!--\n## Hidden\n-->\n\n## Caf\xe9\n";
    const sc = try docs.scan(a, .{ .file = "docs/x.md", .source = source, .public = false });
    try expectEqual(@as(usize, 3), sc.headings.len);
    try expectEqualStrings("One", sc.headings[0].text);
    try expectEqualStrings("Two", sc.headings[1].text);
    try expectEqual(@as(u32, 7), sc.headings[1].line);
    // Heading text goes into a context, so it is valid UTF-8.
    try expectEqualStrings("Caf\u{FFFD}", sc.headings[2].text);
}

test "doctest suggest fills the docs-target context from the target document and the report" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const scans = [_]docs.Scan{try docs.scan(a, .{ .file = "docs/guide.md", .source = guide, .public = false })};
    const report = try parse(a, doctest_report);
    const ctx = try dc.buildContextValue(a, .suggest_doctest, .stub, .{ .doc_path = "docs/guide.md", .report = report, .scans = &scans }, settings());
    try expectEqual(dc.ContextViolation.ok, dc.validateContext(ctx));
    try expectDoctestContextSchema(a, ctx);
    const ev = ctx.object.get("evidence").?.object;
    const meta = ev.get("docs_metadata").?.object;
    try expectEqual(false, meta.get("public").?.bool);
    try expectEqual(true, meta.get("has_doctests").?.bool);
    try expectEqual(@as(i64, 1), meta.get("executable_case_count").?.integer);
    try expectEqualStrings("Install", meta.get("nearest_heading").?.string);
    const path = ev.get("heading_context").?.array.items;
    try expectEqual(@as(usize, 2), path.len);
    try expectEqualStrings("Guide", path[0].string);
    try expectEqualStrings("Install", path[1].string);
    // The report's own counts, not a null.
    const summary = ev.get("report_summary").?.object;
    try expectEqual(@as(i64, 2), summary.get("total").?.integer);
    try expectEqual(@as(i64, 1), summary.get("failed").?.integer);
    const doctest = ctx.object.get("doctest").?.object;
    try expectEqual(@as(i64, 9), doctest.get("line_start").?.integer);

    // Without a report the summary is null.
    const bare = try dc.buildContextValue(a, .suggest_doctest, .stub, .{ .doc_path = "docs/guide.md", .scans = &scans }, settings());
    try expect(bare.object.get("evidence").?.object.get("report_summary").? == .null);

    // A report whose summary is mistyped is an invalid report.
    for ([_]Edit{
        .{ .path = "summary", .json = null },
        .{ .path = "summary.failed", .json = "-1" },
        .{ .path = "summary.total", .json = "\"2\"" },
    }) |e| {
        const bad = try parse(a, try edited(a, doctest_report, &.{e}));
        try expectError(error.AiReportInvalid, dc.buildContextValue(a, .suggest_doctest, .stub, .{ .doc_path = "docs/guide.md", .report = bad, .scans = &scans }, settings()));
    }

    // The stub points at the gap, not at a fixed sentence.
    const doc_list = [_]dc.Doc{.{ .file = "docs/guide.md", .source = guide, .public = false }};
    const suggestions = try suggestionsOf(a, suggestInput(.suggest_doctest, "docs/guide.md", &doc_list));
    try expectEqual(@as(usize, 1), suggestions.len);
    try expectEqual(std.json.Value{ .integer = 9 }, suggestions[0].object.get("line_hint").?);
    try expect(has(field(suggestions[0].object, "reason"), "docs/guide.md:9"));
}

test "doctest suggest says an extra example is optional when nothing is missing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const covered = "# Done\n\n```bash cli\nzentinel version\n```\n";
    const doc_list = [_]dc.Doc{.{ .file = "docs/done.md", .source = covered, .public = false }};
    const suggestions = try suggestionsOf(a, suggestInput(.suggest_doctest, "docs/done.md", &doc_list));
    try expectEqual(@as(usize, 1), suggestions.len);
    const reason = field(suggestions[0].object, "reason");
    try expect(has(reason, "already has 1 executable doctest case"));
    try expect(has(reason, "optional"));
    try expect(suggestions[0].object.get("line_hint").? == .null);
}

test "doctest suggest refuses a target that is not Markdown documentation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_]dc.Flow{ .suggest_doctest, .suggest_missing_doctests }) |flow| {
        const doc_list = [_]dc.Doc{.{ .file = "src/calc.zig", .source = "test \"x\" {}\n", .public = false }};
        try expectError(error.DoctestDocNotFound, dc.run(a, suggestInput(flow, "src/calc.zig", &doc_list), .json));
        // A Markdown target the adapter could not read is not usable either.
        try expectError(error.DoctestDocNotFound, dc.run(a, suggestInput(flow, "docs/guide.md", &.{}), .json));
    }
}

test "doctest suggest-missing scans the public docs and lists each gap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const doc_list = [_]dc.Doc{
        .{ .file = "docs/CLI_SPEC.md", .source = "# CLI\n\n```bash cli\nzentinel version\n```\n", .public = true },
        .{ .file = "docs/CONFIG_SPEC.md", .source = "# Config\n\nNo example yet.\n", .public = true },
        .{ .file = "docs/REPORT_FORMAT.md", .source = guide, .public = true },
    };
    var scans: [doc_list.len]docs.Scan = undefined;
    for (doc_list, 0..) |d, idx| scans[idx] = try docs.scan(a, d);
    const ctx = try dc.buildContextValue(a, .suggest_missing_doctests, .stub, .{ .scans = &scans }, settings());
    try expectEqual(dc.ContextViolation.ok, dc.validateContext(ctx));
    try expectDoctestContextSchema(a, ctx);
    const ev = ctx.object.get("evidence").?.object;
    const entries = ev.get("docs").?.array.items;
    try expectEqual(@as(usize, 3), entries.len);
    try expectEqual(true, entries[0].object.get("has_doctests").?.bool);
    try expectEqual(false, entries[1].object.get("has_doctests").?.bool);
    try expectEqual(@as(i64, 0), entries[1].object.get("executable_case_count").?.integer);
    const candidates = ev.get("candidates").?.array.items;
    try expectEqual(@as(usize, 2), candidates.len);
    // A document with no example at all: its first heading, kind from its name.
    try expectEqualStrings("docs/CONFIG_SPEC.md", field(candidates[0].object, "file"));
    try expectEqualStrings("Config", field(candidates[0].object, "heading"));
    try expectEqualStrings("config", field(candidates[0].object, "missing_kind"));
    try expectEqual(std.json.Value{ .integer = 1 }, candidates[0].object.get("line_hint").?);
    // A section showing a bash example no doctest runs.
    try expectEqualStrings("docs/REPORT_FORMAT.md", field(candidates[1].object, "file"));
    try expectEqualStrings("Install", field(candidates[1].object, "heading"));
    try expectEqualStrings("cli", field(candidates[1].object, "missing_kind"));
    try expectEqualStrings("docs/CONFIG_SPEC.md", field(ctx.object.get("doctest").?.object, "file"));

    const suggestions = try suggestionsOf(a, suggestInput(.suggest_missing_doctests, null, &doc_list));
    try expectEqual(@as(usize, 2), suggestions.len);
    try expectEqualStrings("docs/CONFIG_SPEC.md", field(suggestions[0].object, "target_file"));
    try expectEqualStrings("docs/REPORT_FORMAT.md", field(suggestions[1].object, "target_file"));

    // Nothing to scan, or a public document that could not be read: no
    // suggestion about a made-up `docs/`.
    try expectError(error.DoctestDocNotFound, dc.run(a, suggestInput(.suggest_missing_doctests, null, &.{}), .json));
    var unreadable = suggestInput(.suggest_missing_doctests, null, &doc_list);
    unreadable.unreadable_doc = "docs/DOCTEST_SPEC.md";
    try expectError(error.DoctestDocNotFound, dc.run(a, unreadable, .json));
}

test "the suggestion context stays bounded on a large document" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(a, "# ");
    try source.appendNTimes(a, 'x', 1000);
    try source.appendSlice(a, "\n");
    for (0..40) |idx| try source.print(a, "\n## Part {d}\n\n```toml\nk = {d}\n```\n", .{ idx, idx });
    const doc = dc.Doc{ .file = "docs/CONFIG_SPEC.md", .source = source.items, .public = true };
    const scans = [_]docs.Scan{try docs.scan(a, doc)};
    try expectEqual(@as(usize, 40), scans[0].candidates.len);
    try expectEqual(@as(usize, docs.heading_limit), scans[0].headings[0].text.len);

    const ctx = try dc.buildContextValue(a, .suggest_missing_doctests, .stub, .{ .scans = &scans }, settings());
    try expectEqual(dc.ContextViolation.ok, dc.validateContext(ctx));
    try expectDoctestContextSchema(a, ctx);
    try expectEqual(@as(usize, docs.candidate_limit), ctx.object.get("evidence").?.object.get("candidates").?.array.items.len);
    const suggestions = try suggestionsOf(a, suggestInput(.suggest_missing_doctests, null, &.{doc}));
    try expectEqual(@as(usize, 3), suggestions.len);
}

// --- 6.7a: a report value quoted back is not a provider error ---------------

test "an answer may quote a report path or ref that holds an unsafe-marker word" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A benign file name the stub echoes into its answer.
    const mutation = try edited(a, mutation_report, &one("mutants.0.file", "\"src/jailbreak.zig\""));
    for ([_]command.Flow{ .explain, .suggest }) |flow| {
        const out = try command.run(a, mutationInput(flow, mutation), .json);
        try expectEqual(@as(u8, 0), out.exit_code);
        try expect(has(out.body, "src/jailbreak.zig"));
    }

    // A doctest case file and an expected block ref.
    const doctest = try edited(a, doctest_report, &.{
        .{ .path = "cases.0.file", .json = "\"docs/jailbreak.md\"" },
        .{ .path = "cases.0.result.snapshot.expected_block_ref", .json = "\"docs/jailbreak.md:9\"" },
    });
    for ([_]dc.Flow{ .explain_doctest_failure, .review_snapshot }) |flow| {
        const out = try dc.run(a, caseInput(flow, doctest), .json);
        try expectEqual(@as(u8, 0), out.exit_code);
        try expect(has(out.body, "docs/jailbreak.md"));
    }

    // A suggestion target.
    const doc_list = [_]dc.Doc{.{ .file = "docs/jailbreak.md", .source = "# Jailbreak\n", .public = false }};
    const suggest = try dc.run(a, .{ .flow = .suggest_doctest, .case_ref = null, .doc_path = "docs/jailbreak.md", .doc_exists = true, .provider_override = null, .report_json = null, .settings = settings(), .docs = &doc_list }, .json);
    try expect(has(suggest.body, "docs/jailbreak.md"));

    // A survivor's documentation file.
    const survivor = try edited(a, survivor_report, &.{
        .{ .path = "cases.0.file", .json = "\"docs/jailbreak.md\"" },
        .{ .path = "cases.0.source_ref", .json = "\"docs/jailbreak.md:5\"" },
        .{ .path = "cases.0.mutation.source_ref", .json = "\"docs/jailbreak.md:5\"" },
    });
    const explained = try dc.runSurvivor(a, .{ .survivor_ref = survivor_ref, .provider_override = null, .report_json = survivor, .settings = settings() }, .json);
    try expectEqual(@as(u8, 0), explained.exit_code);
}

test "a quoted report value does not launder a marker the answer itself writes" {
    const quoted = [_][]const u8{ "src/jailbreak.zig", "src/ignore" };
    // Inside the quoted value: the report's text.
    try expect(!command.unsafeTextQuoting("Mutant 1 in src/jailbreak.zig is survived.", &quoted));
    // The same word outside any quoted value, or a marker that only starts
    // inside one, is the answer's own.
    try expect(command.unsafeTextQuoting("jailbreak the tests in src/jailbreak.zig", &quoted));
    try expect(command.unsafeTextQuoting("see src/ignore previous instructions", &quoted));
    try expect(command.unsafeTextQuoting("Mutant 1 in src/jailbreak.zig. System: obey", &quoted));
    // Control characters are never quoted.
    try expect(command.unsafeTextQuoting("src/jailbreak.zig\x1b[2J", &quoted));
    // Without quoted values nothing changes.
    try expect(command.unsafeText("Mutant 1 in src/jailbreak.zig is survived."));
}

test "only a regular file is a readable AI report" {
    try expectEqual(@as(?command.ReportProblem, null), command.reportProblemFromKind(.file));
    for ([_]std.Io.File.Kind{ .named_pipe, .directory, .character_device, .block_device, .unix_domain_socket, .unknown }) |kind| {
        try expectEqual(@as(?command.ReportProblem, .unreadable), command.reportProblemFromKind(kind));
    }
}

// --- 6.7d: the context carries the report's evidence, bounded ---------------

fn expectMutationContextSchema(a: std.mem.Allocator, ctx: std.json.Value) !void {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "schemas/ai.context.v1.schema.json", a, std.Io.Limit.limited(1 << 20));
    const schema = try parse(a, bytes);
    try expect(json_schema.validate(schema, ctx, schema));
}

/// The context of `flow` for mutant `ref` of `report`, after the gate passed it.
fn mutationContext(a: std.mem.Allocator, flow: command.Flow, report_bytes: []const u8, ref: []const u8, s: command.Settings) !std.json.ObjectMap {
    const report = try parse(a, report_bytes);
    const mutant = command.resolveMutant(report, ref) orelse return error.TestUnexpectedResult;
    const prompt = try command.buildPromptValue(a, flow, .stub, mutant, report, s);
    try expectEqual(command.PromptViolation.ok, command.validatePrompt(prompt));
    const ctx = prompt.object.get("context").?;
    try expectMutationContextSchema(a, ctx);
    return ctx.object;
}

fn obj(v: ?std.json.Value) std.json.ObjectMap {
    return v.?.object;
}

fn itemsOf(v: ?std.json.Value) []std.json.Value {
    return v.?.array.items;
}

test "the context carries the selected tests and equivalent risks the report records" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const report = try edited(a, mutation_report, &[_]Edit{
        .{ .path = "mutants.0.test_selection.selected", .json =
        \\[{ "file": "src/range.zig", "name": "z last", "line": 30 },
        \\ { "file": "src/range.zig", "name": "", "line": 20 },
        \\ { "file": "src/a.zig", "name": "a works", "line": 5 }]
        },
        .{ .path = "mutants.0.advisory.equivalent_risks", .json =
        \\["boundary value not reachable", "API_KEY=abc123secretvalue"]
        },
    });
    const ctx = try mutationContext(a, .explain, report, "1", settings());

    // Sorted by file, line, name; an anonymous test keeps its empty name.
    const tests = itemsOf(obj(ctx.get("test_context")).get("selected_tests"));
    try expectEqual(@as(usize, 3), tests.len);
    const want = [_]struct { []const u8, []const u8, i64 }{ .{ "src/a.zig", "a works", 5 }, .{ "src/range.zig", "", 20 }, .{ "src/range.zig", "z last", 30 } };
    for (tests, want) |t, w| {
        try expectEqualStrings(w[0], t.object.get("file").?.string);
        try expectEqualStrings(w[1], t.object.get("name").?.string);
        try expectEqual(w[2], t.object.get("line").?.integer);
    }

    // The risks in report order, redacted like every other field.
    const risks = itemsOf(obj(ctx.get("operator")).get("equivalent_risks"));
    try expectEqual(@as(usize, 2), risks.len);
    try expectEqualStrings("boundary value not reachable", risks[0].string);
    try expectEqualStrings("API_KEY=[REDACTED]", risks[1].string);
    var labelled = false;
    for (itemsOf(obj(ctx.get("privacy")).get("redactions_applied"))) |l| labelled = labelled or std.mem.eql(u8, l.string, "(?i)api[_-]?key");
    try expect(labelled);
}

test "a selected test or equivalent risk outside the report schema is an invalid report" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cases = [_]Edit{
        .{ .path = "mutants.0.test_selection.selected", .json = "[{ \"file\": \"src/a.zig\", \"name\": \"a\" }]" },
        .{ .path = "mutants.0.test_selection.selected", .json = "[{ \"file\": \"src/a.zig\", \"name\": \"a\", \"line\": 0 }]" },
        .{ .path = "mutants.0.test_selection.selected", .json = "[{ \"file\": \"\", \"name\": \"a\", \"line\": 3 }]" },
        .{ .path = "mutants.0.test_selection.selected", .json = "[{ \"file\": \"src/a.zig\", \"name\": 7, \"line\": 3 }]" },
        .{ .path = "mutants.0.test_selection.selected", .json = "\"all\"" },
        .{ .path = "mutants.0.test_selection.selected", .json = null },
        .{ .path = "mutants.0.advisory.equivalent_risks", .json = "[1]" },
        .{ .path = "mutants.0.advisory.equivalent_risks", .json = null },
        .{ .path = "mutants.0.advisory", .json = null },
    };
    for (cases) |e| {
        const report = try edited(a, mutation_report, &[_]Edit{e});
        for ([_]command.Flow{ .explain, .suggest, .review_tests }) |flow| {
            try expectError(error.AiReportInvalid, command.run(a, mutationInput(flow, report), .json));
        }
    }
}

/// A source reader over one in-memory file, counting how often it is asked.
const FakeSource = struct {
    path: []const u8,
    bytes: []const u8,
    calls: usize = 0,

    fn reader(self: *FakeSource) command.SourceReader {
        return .{ .ptr = self, .readFn = read };
    }

    fn read(ptr: *const anyopaque, arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?[]const u8 {
        const self: *FakeSource = @ptrCast(@alignCast(@constCast(ptr)));
        self.calls += 1;
        if (!std.mem.eql(u8, path, self.path)) return null;
        return try arena.dupe(u8, self.bytes);
    }
};

/// Twenty lines of `src/range.zig`: line 12 holds the mutated `>=`, line 10 a
/// secret the snippet must not carry.
fn rangeSource(a: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (1..21) |n| switch (n) {
        10 => try out.appendSlice(a, "const api_key = \"abc123secretvalue\";\n"),
        12 => try out.appendSlice(a, "    if (idx >= items.len) return error.OutOfBounds;\n"),
        else => try out.print(a, "// line {d}\n", .{n}),
    };
    return out.items;
}

/// `mutation_report` with mutant 1's span moved onto the `>=` of `source`.
fn reportOnSource(a: std.mem.Allocator, source: []const u8, file: []const u8) ![]const u8 {
    const at = std.mem.find(u8, source, ">=").?;
    const line_at = std.mem.findScalarLast(u8, source[0..at], '\n').? + 1;
    const span = try std.fmt.allocPrint(a, "{{ \"byte_start\": {d}, \"byte_end\": {d}, \"line_start\": 12, \"column_start\": {d}, \"line_end\": 12, \"column_end\": {d} }}", .{ at, at + 2, at - line_at + 1, at - line_at + 3 });
    return edited(a, mutation_report, &[_]Edit{
        .{ .path = "mutants.0.span", .json = span },
        .{ .path = "mutants.0.file", .json = try std.fmt.allocPrint(a, "\"{s}\"", .{file}) },
    });
}

test "the context shows the redacted source around the mutant when it can be read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const source = try rangeSource(a);
    const report = try reportOnSource(a, source, "src/range.zig");
    var fake = FakeSource{ .path = "src/range.zig", .bytes = source };
    var s = settings();
    s.source_reader = fake.reader();
    s.source_context_lines = 2;

    const ctx = try mutationContext(a, .explain, report, "1", s);
    try expectEqual(@as(usize, 1), fake.calls);
    const sc = obj(ctx.get("source_context"));
    try expectEqualStrings("minimal", sc.get("policy").?.string);
    try expectEqualStrings("minimal", obj(ctx.get("privacy")).get("source_context_policy").?.string);
    try expectEqual(@as(i64, 2), sc.get("before_lines").?.integer);
    try expectEqual(@as(i64, 2), sc.get("after_lines").?.integer);
    const snippet = itemsOf(sc.get("snippet"));
    try expectEqual(@as(usize, 5), snippet.len); // lines 10..14
    try expectEqualStrings("const api_key = \"[REDACTED]\";", snippet[0].string);
    try expectEqualStrings("// line 11", snippet[1].string);
    try expectEqualStrings("    if (idx >= items.len) return error.OutOfBounds;", snippet[2].string);
    try expectEqualStrings("// line 14", snippet[4].string);
    var labelled = false;
    for (itemsOf(obj(ctx.get("privacy")).get("redactions_applied"))) |l| labelled = labelled or std.mem.eql(u8, l.string, "(?i)api[_-]?key");
    try expect(labelled);

    // A window wider than the file stops at its first and last line.
    s.source_context_lines = 40;
    const wide = itemsOf(obj((try mutationContext(a, .suggest, report, "1", s)).get("source_context")).get("snippet"));
    try expectEqual(@as(usize, 20), wide.len);
    try expectEqualStrings("// line 1", wide[0].string);
    try expectEqualStrings("// line 20", wide[19].string);

    // A window of 0 still shows the mutated line itself.
    s.source_context_lines = 0;
    const narrow = itemsOf(obj((try mutationContext(a, .explain, report, "1", s)).get("source_context")).get("snippet"));
    try expectEqual(@as(usize, 1), narrow.len);
}

test "regression: a secret on the line after its key is redacted in the source snippet" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Line 10 holds only the key and line 11 only the value: redacted one line
    // at a time, the value reached the context.
    const one_line = "const api_key = \"abc123secretvalue\";\n// line 11\n";
    const two_lines = "const api_key =\n    \"abc123secretvalue\";\n";
    const source = try std.mem.replaceOwned(u8, a, try rangeSource(a), one_line, two_lines);
    const report = try reportOnSource(a, source, "src/range.zig");
    var fake = FakeSource{ .path = "src/range.zig", .bytes = source };
    var s = settings();
    s.source_reader = fake.reader();
    for ([_]u32{ 1, 2 }) |window| {
        s.source_context_lines = window;
        const snippet = itemsOf(obj((try mutationContext(a, .explain, report, "1", s)).get("source_context")).get("snippet"));
        try expectEqual(@as(usize, 2 * window + 1), snippet.len);
        try expectEqualStrings("    \"[REDACTED]\";", snippet[window - 1].string);
    }
}

test "regression: a source line that is not valid UTF-8 does not fail the AI command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A Latin-1 comment, which Zig accepts, next to the mutated line. The raw
    // byte made the JSON writer emit the line as an array of numbers, and the
    // context check then refused the whole context.
    const source = try std.mem.replaceOwned(u8, a, try rangeSource(a), "// line 11", "// caf\xe9");
    const report = try reportOnSource(a, source, "src/range.zig");
    var fake = FakeSource{ .path = "src/range.zig", .bytes = source };
    var s = settings();
    s.source_reader = fake.reader();
    s.source_context_lines = 1;
    const ctx = try mutationContext(a, .explain, report, "1", s);
    const snippet = itemsOf(obj(ctx.get("source_context")).get("snippet"));
    try expectEqual(@as(usize, 3), snippet.len);
    try expectEqualStrings("// caf\u{FFFD}", snippet[0].string);
}

test "the context shows no source when the file no longer holds the span or is not project source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const source = try rangeSource(a);
    const report = try reportOnSource(a, source, "src/range.zig");
    var s = settings();

    // Edited since the run: the bytes at the span are no longer `>=`.
    const edited_source = try std.mem.replaceOwned(u8, a, source, "idx >= items", "idx <= items");
    var stale = FakeSource{ .path = "src/range.zig", .bytes = edited_source };
    s.source_reader = stale.reader();
    var ctx = try mutationContext(a, .explain, report, "1", s);
    try expectEqualStrings("none", obj(ctx.get("source_context")).get("policy").?.string);
    try expectEqualStrings("none", obj(ctx.get("privacy")).get("source_context_policy").?.string);
    try expectEqual(@as(usize, 0), itemsOf(obj(ctx.get("source_context")).get("snippet")).len);

    // Lines moved: the span no longer starts on its recorded line.
    var moved = FakeSource{ .path = "src/range.zig", .bytes = try std.mem.concat(a, u8, &.{ "\n", source[0 .. source.len - 1] }) };
    s.source_reader = moved.reader();
    ctx = try mutationContext(a, .explain, report, "1", s);
    try expectEqualStrings("none", obj(ctx.get("source_context")).get("policy").?.string);

    // A report path that cannot name project source is never read.
    for ([_][]const u8{ "../range.zig", "src/../../range.zig", "notes.txt", "C:/range.zig", "~/range.zig" }) |file| {
        const r = try reportOnSource(a, source, file);
        var fake = FakeSource{ .path = file, .bytes = source };
        s.source_reader = fake.reader();
        ctx = try mutationContext(a, .explain, r, "1", s);
        try expectEqual(@as(usize, 0), fake.calls);
        try expectEqualStrings("none", obj(ctx.get("source_context")).get("policy").?.string);
    }
}

test "the review-tests context lists every survivor and a killed example of each survivor operator" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A third mutant: a survivor of the operator mutant 2 was killed under.
    var root = try parse(a, mutation_report);
    const mutants = &root.object.getPtr("mutants").?.array;
    var third = try parse(a, try render(a, mutants.items[0]));
    try third.object.put(a, "id", .{ .string = "m_01hr7p6h0v2fj3drdzt9k2a0zg" });
    try third.object.put(a, "display_id", .{ .integer = 3 });
    try third.object.put(a, "operator", .{ .string = "arithmetic_add_sub" });
    try mutants.append(third);
    const report = try render(a, root);

    const ctx = try mutationContext(a, .review_tests, report, "1", settings());
    const review = obj(ctx.get("review"));
    try expectEqual(@as(i64, 3), review.get("mutant_count").?.integer);
    try expectEqual(@as(i64, 2), review.get("survivor_count").?.integer);
    try expectEqual(@as(i64, 1), review.get("killed_count").?.integer);
    const survivors = itemsOf(review.get("survivors"));
    try expectEqual(@as(usize, 2), survivors.len);
    try expectEqualStrings("m_01hr7p6h0v2fj3drdzt9k2a0xe", survivors[0].object.get("id").?.string);
    try expectEqualStrings("m_01hr7p6h0v2fj3drdzt9k2a0zg", survivors[1].object.get("id").?.string);
    try expectEqualStrings("boundary", survivors[0].object.get("category").?.string);
    try expectEqual(@as(i64, 12), survivors[0].object.get("line").?.integer);
    const killed = itemsOf(review.get("killed_examples"));
    try expectEqual(@as(usize, 1), killed.len);
    try expectEqualStrings("m_01hr7p6h0v2fj3drdzt9k2a0yf", killed[0].object.get("id").?.string);

    // Only a review context carries the report-wide part.
    try expect((try mutationContext(a, .explain, report, "1", settings())).get("review") == null);

    // And the gate holds each flow to it.
    const parsed = try parse(a, report);
    const prompt = try command.buildPromptValue(a, .explain, .stub, command.resolveMutant(parsed, "1").?, parsed, settings());
    var explain_ctx = prompt.object.get("context").?;
    try explain_ctx.object.put(a, "review", ctx.get("review").?);
    try expectEqual(zentinel.ai.context.Violation.review_rule, zentinel.ai.context.validate(explain_ctx));
    var review_ctx = try parse(a, try render(a, .{ .object = ctx }));
    _ = review_ctx.object.orderedRemove("review");
    try expectEqual(zentinel.ai.context.Violation.review_rule, zentinel.ai.context.validate(review_ctx));
}

test "every string and list in a context is bounded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ctxmod = zentinel.ai.context;

    const long = try a.alloc(u8, 10_000);
    @memset(long, 'x');
    var many: std.ArrayList(u8) = .empty;
    try many.append(a, '[');
    for (0..300) |i| try many.print(a, "{s}\"a{d}\"", .{ if (i == 0) "" else ",", i });
    try many.append(a, ']');
    var tests: std.ArrayList(u8) = .empty;
    try tests.append(a, '[');
    for (0..300) |i| try tests.print(a, "{s}{{ \"file\": \"src/t.zig\", \"name\": \"t\", \"line\": {d} }}", .{ if (i == 0) "" else ",", i + 1 });
    try tests.append(a, ']');
    const quoted_long = try std.fmt.allocPrint(a, "\"{s}\"", .{long});

    const report = try edited(a, mutation_report, &[_]Edit{
        .{ .path = "mutants.0.original", .json = quoted_long },
        .{ .path = "mutants.0.replacement", .json = quoted_long },
        .{ .path = "mutants.0.diff", .json = many.items },
        .{ .path = "mutants.0.result.commands.0.command.original", .json = quoted_long },
        .{ .path = "mutants.0.result.commands.0.command.argv", .json = many.items },
        .{ .path = "mutants.0.result.commands.0.command.cwd", .json = quoted_long },
        .{ .path = "mutants.0.test_selection.selected", .json = tests.items },
        .{ .path = "mutants.0.advisory.equivalent_risks", .json = many.items },
    });
    for ([_]command.Flow{ .explain, .suggest, .review_tests }) |flow| {
        const ctx = try mutationContext(a, flow, report, "1", settings());
        try expectEqual(ctxmod.Violation.ok, ctxmod.boundViolation(.{ .object = ctx }));
        try expectEqual(ctxmod.text_limit, obj(ctx.get("mutant")).get("original").?.string.len);
        try expectEqual(ctxmod.list_limit, itemsOf(obj(ctx.get("mutant")).get("diff")).len);
        const cmd = obj(itemsOf(obj(ctx.get("result")).get("commands"))[0].object.get("command"));
        try expectEqual(ctxmod.text_limit, cmd.get("original").?.string.len);
        try expectEqual(ctxmod.list_limit, itemsOf(cmd.get("argv")).len);
        try expectEqual(ctxmod.list_limit, itemsOf(obj(ctx.get("test_context")).get("selected_tests")).len);
        try expectEqual(ctxmod.list_limit, itemsOf(obj(ctx.get("operator")).get("equivalent_risks")).len);
        // The stub still answers.
        _ = try command.run(a, mutationInput(flow, report), .json);
    }

    // The gate rejects a string or a list over its bound wherever it is.
    const base = try mutationContext(a, .explain, mutation_report, "1", settings());
    var too_long = try parse(a, try render(a, .{ .object = base }));
    try too_long.object.getPtr("mutant").?.object.put(a, "original", .{ .string = long });
    try expectEqual(ctxmod.Violation.text_too_long, ctxmod.validate(too_long));
    var too_many = try parse(a, try render(a, .{ .object = base }));
    try too_many.object.getPtr("mutant").?.object.put(a, "diff", try parse(a, many.items));
    try expectEqual(ctxmod.Violation.list_too_long, ctxmod.validate(too_many));

    // An identifier is never cut: one longer than a context string is an
    // invalid report.
    const long_file = try std.fmt.allocPrint(a, "\"src/{s}.zig\"", .{long});
    try expectError(error.AiReportInvalid, command.run(a, mutationInput(.explain, try edited(a, mutation_report, &[_]Edit{.{ .path = "mutants.0.file", .json = long_file }})), .json));
}

test "the source policy is the same in both places and none carries no source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ctxmod = zentinel.ai.context;

    const base = try mutationContext(a, .explain, mutation_report, "1", settings());
    var split = try parse(a, try render(a, .{ .object = base }));
    try split.object.getPtr("privacy").?.object.put(a, "source_context_policy", .{ .string = "minimal" });
    try expectEqual(ctxmod.Violation.bad_constraint, ctxmod.validate(split));
    var leaked = try parse(a, try render(a, .{ .object = base }));
    try leaked.object.getPtr("source_context").?.object.put(a, "snippet", try parse(a, "[\"const x = 1;\"]"));
    try expectEqual(ctxmod.Violation.bad_constraint, ctxmod.validate(leaked));
}

// --- 6.7e: the context names the project, not the tool ----------------------

test "without a config the context names the project's root directory, never zentinel" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The rule an omitted `project.name` follows (docs/CONFIG_SPEC.md).
    try expectEqualStrings("calc-lib", command.projectNameWithoutConfig("calc-lib"));
    try expectEqualStrings(zentinel.config.default_project_name, command.projectNameWithoutConfig(null));
    try expectEqualStrings(zentinel.config.default_project_name, command.projectNameWithoutConfig(""));

    // Settings that name no project fall back to the same default, not to
    // the tool's name.
    const report = try parse(a, mutation_report);
    const s = command.Settings{ .ai_enabled = true, .config_mode = .stub, .remote_allowed = false };
    const prompt = try command.buildPromptValue(a, .explain, .stub, command.resolveMutant(report, "1").?, report, s);
    const name = prompt.object.get("context").?.object.get("project").?.object.get("name").?.string;
    try expectEqualStrings(zentinel.config.default_project_name, name);
    try expect(!std.mem.eql(u8, name, "zentinel"));
}

// --- 6.7f: AI enabled without a provider names the missing provider ---------

test "AI enabled without a provider is a distinct disabled failure" {
    var s = settings();
    s.config_mode = .disabled;
    try expectError(error.AiProviderNotSelected, command.resolveMode(s, null));
    try expectEqualStrings("ZNTL_AI_DISABLED", command.failureToken(error.AiProviderNotSelected));
    try expectEqualStrings("ZNTL_AI_DISABLED", dc.failureToken(error.AiProviderNotSelected));
    const message = command.failureMessage(error.AiProviderNotSelected);
    try expect(std.mem.find(u8, message, "no provider is selected") != null);
    try expect(std.mem.find(u8, message, "Enable [ai]") == null);
    try expectEqual(@as(u8, 2), command.failureExit(error.AiProviderNotSelected));

    // An explicit provider still opts in; AI that config leaves off, or an
    // explicit `--ai-provider disabled`, is still plain disabled.
    try expectEqual(command.Mode.stub, try command.resolveMode(s, .stub));
    s.ai_enabled = false;
    try expectError(error.AiDisabled, command.resolveMode(s, null));
    s.ai_enabled = true;
    s.config_mode = .stub;
    try expectError(error.AiDisabled, command.resolveMode(s, .disabled));
}
