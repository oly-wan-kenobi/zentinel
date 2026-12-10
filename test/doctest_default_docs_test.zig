// Regression tests for the coverage of a bare `zentinel doctest`: it used to
// validate `docs/CLI_SPEC.md` only, while docs/DOCTEST_POLICY.md requires
// doctests for eight public documents and names the bare command as their
// verification step.
const std = @import("std");
const zentinel = @import("zentinel");
const dc = zentinel.doctest_command;
const workspace = zentinel.doctest.workspace;
const proc = zentinel.runner;
const Invocation = zentinel.doctest.runner.Invocation;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

/// Executor that succeeds and counts what it was asked to run.
const Counter = struct {
    calls: usize = 0,

    fn run(ctx: *anyopaque, inv: Invocation) proc.RawOutcome {
        _ = inv;
        const self: *Counter = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        return .{ .exit_code = 0, .timed_out = false, .crashed = false, .duration_ms = 0, .stdout = "", .stderr = "" };
    }
};

fn materialize(ctx: *anyopaque, plan: workspace.Plan) workspace.MaterializeError!void {
    _ = ctx;
    _ = plan;
}

fn release(ctx: *anyopaque, plan: workspace.Plan) void {
    _ = ctx;
    _ = plan;
}

var provider_ctx: u8 = 0;

fn depsOf(counter: *Counter) dc.Deps {
    return .{
        .executor = .{ .ctx = counter, .runFn = Counter.run },
        .provider = .{ .ctx = &provider_ctx, .materializeFn = materialize, .releaseFn = release },
    };
}

fn obs() dc.Observation {
    return .{
        .run_id = "doctest_run_18f_00aa11bb22cc33dd",
        .started_at = "2026-01-01T00:00:00Z",
        .zentinel_version = "0.0.0",
        .zig_version = "0.17.1",
        .project_root = "<project>",
        .command = "zentinel doctest --format json",
    };
}

const first_doc =
    "# A\n" ++
    "\n" ++
    "```zig\n" ++ // 3
    "const a = 1;\n" ++
    "```\n" ++
    "\n" ++
    "```zig test\n" ++ // 7
    "test \"a\" {}\n" ++
    "```\n";

const second_doc =
    "# B\n" ++
    "\n" ++
    "```zig test case:picked\n" ++ // 3
    "test \"b\" {}\n" ++
    "```\n" ++
    "\n" ++
    "## Orphan\n" ++
    "\n" ++
    "```json expected\n" ++ // 9: an expectation with no producer in its section
    "{}\n" ++
    "```\n";

// Listed out of order on purpose: the report order must not depend on it.
const docs = [_]dc.Doc{
    .{ .file = "docs/b.md", .source = second_doc },
    .{ .file = "docs/a.md", .source = first_doc },
};

test "the default documentation set is the DOCTEST_POLICY required docs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const policy = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "docs/DOCTEST_POLICY.md", a, std.Io.Limit.limited(1 << 20));
    const heading = "## Required Docs\n";
    const start = (std.mem.find(u8, policy, heading) orelse return error.RequiredDocsSectionMissing) + heading.len;
    const end = std.mem.findPos(u8, policy, start, "\n## ") orelse policy.len;

    var required: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, policy[start..end], '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "- `")) continue;
        const close = std.mem.findScalarPos(u8, line, 3, '`') orelse continue;
        try required.append(a, line[3..close]);
    }
    std.mem.sort([]const u8, required.items, {}, lessString);

    // Bare `zentinel doctest` used to cover one of these documents.
    try expectEqual(required.items.len, dc.default_doc_files.len);
    for (required.items, dc.default_doc_files) |want, got| try expectEqualStrings(want, got);
    try expect(required.items.len > 1);
}

fn lessString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

test "a run over several documents reports every case ordered by file and line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var counter = Counter{};
    const out = try dc.runDocs(a, .{ .format = .json }, &docs, obs(), depsOf(&counter));

    // Two executable cases in a.md, one in b.md, plus b.md's invalid orphan.
    try expectEqual(@as(usize, 3), counter.calls);
    try expectEqual(@as(u64, 4), out.report.summary.total);
    try expectEqual(@as(u64, 3), out.report.summary.passed);
    try expectEqual(@as(u64, 1), out.report.summary.invalid);
    try expectEqual(@as(u8, 1), out.exit_code);

    const cases = out.report.cases;
    try expectEqualStrings("docs/a.md", cases[0].file);
    try expectEqual(@as(u32, 3), cases[0].line_start);
    try expectEqualStrings("docs/a.md", cases[1].file);
    try expectEqual(@as(u32, 7), cases[1].line_start);
    try expectEqualStrings("docs/b.md", cases[2].file);
    try expectEqual(@as(u32, 3), cases[2].line_start);
    try expectEqualStrings("docs/b.md", cases[3].file);
    try expectEqual(@as(u32, 9), cases[3].line_start);
    try expectEqual(zentinel.doctest.report.Violation.ok, zentinel.doctest.report.validate(out.report));
}

test "a case selector resolves in whichever document holds the case and runs only it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var all_counter = Counter{};
    const all = try dc.runDocs(a, .{ .format = .json }, &docs, obs(), depsOf(&all_counter));
    const wanted_id = all.report.cases[2].id;

    // A source ref into the second document on disk (the first one listed).
    var by_ref_counter = Counter{};
    const by_ref = try dc.runDocs(a, .{ .format = .json, .case_ref = "docs/a.md:7" }, &docs, obs(), depsOf(&by_ref_counter));
    try expectEqual(@as(usize, 1), by_ref_counter.calls);
    try expectEqual(@as(usize, 1), by_ref.report.cases.len);
    try expectEqualStrings("docs/a.md", by_ref.report.cases[0].file);
    try expectEqual(@as(u32, 7), by_ref.report.cases[0].line_start);

    // A durable id and a labelled source ref into the other document.
    var by_id_counter = Counter{};
    const by_id = try dc.runDocs(a, .{ .format = .json, .case_ref = wanted_id }, &docs, obs(), depsOf(&by_id_counter));
    try expectEqual(@as(usize, 1), by_id_counter.calls);
    try expectEqual(@as(usize, 1), by_id.report.cases.len);
    try expectEqualStrings("docs/b.md", by_id.report.cases[0].file);

    var by_label_counter = Counter{};
    const by_label = try dc.runDocs(a, .{ .format = .json, .case_ref = "docs/b.md:3:picked" }, &docs, obs(), depsOf(&by_label_counter));
    try expectEqualStrings(wanted_id, by_label.report.cases[0].id);

    // An invalid entry stays selectable, and nothing is executed for it.
    var invalid_counter = Counter{};
    const invalid = try dc.runDocs(a, .{ .format = .json, .case_ref = "docs/b.md:9" }, &docs, obs(), depsOf(&invalid_counter));
    try expectEqual(@as(usize, 0), invalid_counter.calls);
    try expectEqual(@as(u64, 1), invalid.report.summary.invalid);
    try expectEqual(@as(u8, 1), invalid.exit_code);

    // A selector no document holds resolves to nothing and runs nothing.
    var missing_counter = Counter{};
    try expectError(error.CaseNotFound, dc.runDocs(a, .{ .format = .json, .case_ref = "docs/c.md:3" }, &docs, obs(), depsOf(&missing_counter)));
    try expectError(error.CaseNotFound, dc.runDocs(a, .{ .format = .json, .case_ref = "docs/a.md:4" }, &docs, obs(), depsOf(&missing_counter)));
    try expectEqual(@as(usize, 0), missing_counter.calls);
}
