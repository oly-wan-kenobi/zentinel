const std = @import("std");
const zentinel = @import("zentinel");
const dc = zentinel.doctest_command;
const dreport = zentinel.doctest.report;
const workspace = zentinel.doctest.workspace;
const proc = zentinel.runner;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const pass_report_snapshot = @embedFile("fixtures/doctest/cli/pass.report.json");

// A routing mock executor: returns canned output keyed on the zentinel subcommand.
const MockExec = struct {
    fn run(ctx: *anyopaque, inv: zentinel.doctest.runner.Invocation) proc.RawOutcome {
        const argv = inv.argv;
        _ = ctx;
        const out = struct {
            fn r(s: []const u8) proc.RawOutcome {
                return .{ .exit_code = 0, .timed_out = false, .crashed = false, .duration_ms = 0, .stdout = s, .stderr = "" };
            }
        }.r;
        if (argv.len >= 2 and std.mem.eql(u8, argv[1], "version")) return out("zentinel 0.0.0\nzig 0.17.1\n");
        if (argv.len >= 2 and std.mem.eql(u8, argv[1], "--help")) return out("zentinel - Zig-native mutation testing\nUsage: zentinel <command>\n");
        return out("");
    }
};

// Real-version executor: emits the current `zentinel.version` for `zentinel
// version`, used only when doctesting the real docs/CLI_SPEC.md so its documented
// version block is checked against the product version. The synthetic MockExec
// (and the frozen pass.report.json golden snapshot) stay at "0.0.0".
const RealVersionExec = struct {
    fn run(ctx: *anyopaque, inv: zentinel.doctest.runner.Invocation) proc.RawOutcome {
        const argv = inv.argv;
        _ = ctx;
        const out = struct {
            fn r(s: []const u8) proc.RawOutcome {
                return .{ .exit_code = 0, .timed_out = false, .crashed = false, .duration_ms = 0, .stdout = s, .stderr = "" };
            }
        }.r;
        if (argv.len >= 2 and std.mem.eql(u8, argv[1], "version")) return out("zentinel " ++ zentinel.version ++ "\nzig 0.17.1\n");
        return out("");
    }
};

const MockProvider = struct {
    fn materialize(ctx: *anyopaque, plan: workspace.Plan) workspace.MaterializeError!void {
        _ = ctx;
        _ = plan;
    }
};

fn deps() dc.Deps {
    return .{
        .executor = .{ .ctx = undefined, .runFn = MockExec.run },
        .provider = .{ .ctx = undefined, .materializeFn = MockProvider.materialize },
    };
}

fn realVersionDeps() dc.Deps {
    return .{
        .executor = .{ .ctx = undefined, .runFn = RealVersionExec.run },
        .provider = .{ .ctx = undefined, .materializeFn = MockProvider.materialize },
    };
}

fn obs(command: []const u8) dc.Observation {
    return .{
        .run_id = "doctest_run_test",
        .started_at = "2026-05-31T00:00:00Z",
        .zentinel_version = "0.0.0",
        .zig_version = "0.17.1",
        .project_root = ".",
        .command = command,
    };
}

fn readFixture(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, a, std.Io.Limit.limited(1 << 20));
}

fn runFile(a: std.mem.Allocator, path: []const u8, options: dc.Options) !dc.Output {
    const src = try readFixture(a, path);
    return dc.run(a, options, path, src, obs("zentinel doctest"), deps());
}

fn runFileReal(a: std.mem.Allocator, path: []const u8, options: dc.Options) !dc.Output {
    const src = try readFixture(a, path);
    return dc.run(a, options, path, src, obs("zentinel doctest"), realVersionDeps());
}

test "zentinel doctest --file docs/CLI_SPEC.md finds and passes the version CLI case" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try runFileReal(a, "docs/CLI_SPEC.md", .{ .file = "docs/CLI_SPEC.md" });
    var found = false;
    for (out.report.cases) |c| {
        if (c.kind == .cli and c.command != null and std.mem.eql(u8, c.command.?.original, "zentinel version")) {
            try expectEqual(dreport.Status.passed, c.status);
            found = true;
        }
    }
    try expect(found);
    try expectEqual(@as(u8, 0), out.exit_code);
}

test "passing CLI doctest report matches the schema snapshot and validates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try runFile(a, "test/fixtures/doctest/cli/pass.md", .{ .file = "test/fixtures/doctest/cli/pass.md" });
    try expectEqual(@as(u8, 0), out.exit_code);
    try expectEqual(dreport.Violation.ok, dreport.validate(out.report));
    const json = try dreport.toJson(a, out.report);
    try expectEqualStrings(pass_report_snapshot, json);
}

test "failing CLI doctest reports a failed case and exits 1" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try runFile(a, "test/fixtures/doctest/cli/fail.md", .{ .file = "test/fixtures/doctest/cli/fail.md" });
    try expectEqual(@as(u8, 1), out.exit_code);
    try expectEqual(@as(usize, 1), out.report.cases.len);
    try expectEqual(dreport.Status.failed, out.report.cases[0].status);
    // Snapshot evidence is present and records the mismatch.
    try expect(out.report.cases[0].result != null);
    try expect(out.report.cases[0].result.?.snapshot != null);
    try expect(!out.report.cases[0].result.?.snapshot.?.matched);
}

test "invalid CLI doctest reports an invalid case with a stable diagnostic code" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try runFile(a, "test/fixtures/doctest/cli/invalid.md", .{ .file = "test/fixtures/doctest/cli/invalid.md" });
    try expectEqual(@as(u8, 1), out.exit_code);
    try expectEqual(@as(usize, 1), out.report.cases.len);
    try expectEqual(dreport.Status.invalid, out.report.cases[0].status);
    try expectEqual(@as(usize, 1), out.report.cases[0].diagnostics.len);
    try expectEqualStrings(zentinel.doctest.runner.command_rejected_code, out.report.cases[0].diagnostics[0].code);
}

test "internal_error doctest report requires a run.error object" {
    const ok_report = dreport.Report{
        .run = .{ .id = "doctest_run_x", .status = .completed, .@"error" = null, .zentinel_version = "0.0.0", .zig_version = "0.17.1", .command = "zentinel doctest", .project_root = ".", .started_at = "<t>", .duration_ms = 0 },
        .summary = .{},
        .cases = &.{},
    };
    try expectEqual(dreport.Violation.ok, dreport.validate(ok_report));

    var bad = ok_report;
    bad.run.status = .internal_error;
    try expectEqual(dreport.Violation.internal_error_requires_error, dreport.validate(bad));
}

test "exit code is 1 for failing statuses and 0 for successful ones" {
    inline for (.{ dreport.Status.failed, dreport.Status.compile_error, dreport.Status.timeout, dreport.Status.invalid }) |st| {
        const r = oneCaseReport(st);
        try expectEqual(@as(u8, 1), dreport.exitCode(r));
    }
    inline for (.{ dreport.Status.passed, dreport.Status.expected_compile_error, dreport.Status.skipped }) |st| {
        const r = oneCaseReport(st);
        try expectEqual(@as(u8, 0), dreport.exitCode(r));
    }
}

fn oneCaseReport(status: dreport.Status) dreport.Report {
    const cases = &[_]dreport.Case{.{
        .id = "dt_x",
        .file = "doc.md",
        .line_start = 1,
        .line_end = 1,
        .source_ref = "doc.md:1",
        .block_refs = &.{"doc.md:1"},
        .kind = .cli,
        .status = status,
        .expectation = null,
        .command = null,
        .result = null,
        .diagnostics = &.{},
        .advisory = .{},
    }};
    return .{
        .run = .{ .id = "doctest_run_x", .status = .completed, .@"error" = null, .zentinel_version = "0.0.0", .zig_version = "0.17.1", .command = "zentinel doctest", .project_root = ".", .started_at = "<t>", .duration_ms = 0 },
        .summary = dreport.summarize(cases),
        .cases = cases,
    };
}

test "--case selects by durable id and by anchor-line source ref; expectation lines are rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const all = try runFile(a, "test/fixtures/doctest/cli/select.md", .{ .file = "test/fixtures/doctest/cli/select.md" });
    try expectEqual(@as(usize, 2), all.report.cases.len);
    const first = all.report.cases[0];

    // Select by durable dt_ id.
    const by_id = try runFile(a, "test/fixtures/doctest/cli/select.md", .{ .file = "test/fixtures/doctest/cli/select.md", .case_ref = first.id });
    try expectEqual(@as(usize, 1), by_id.report.cases.len);
    try expectEqualStrings(first.id, by_id.report.cases[0].id);

    // Select by anchor-line source ref.
    const anchor_ref = try a.print("test/fixtures/doctest/cli/select.md:{d}", .{first.line_start});
    const by_ref = try runFile(a, "test/fixtures/doctest/cli/select.md", .{ .file = "test/fixtures/doctest/cli/select.md", .case_ref = anchor_ref });
    try expectEqual(@as(usize, 1), by_ref.report.cases.len);
    try expectEqualStrings(first.id, by_ref.report.cases[0].id);

    // A source ref pointing at the expectation block line (anchor + 4) resolves nothing.
    const exp_ref = try a.print("test/fixtures/doctest/cli/select.md:{d}", .{first.line_start + 4});
    const src = try readFixture(a, "test/fixtures/doctest/cli/select.md");
    try std.testing.expectError(error.CaseNotFound, dc.run(a, .{ .file = "x", .case_ref = exp_ref }, "test/fixtures/doctest/cli/select.md", src, obs("zentinel doctest"), deps()));
}

test "the `unordered` json block tag wires through to the json_unordered matcher mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const block = zentinel.doctest.block;
    const parser = zentinel.doctest.parser;
    const matcher = zentinel.doctest.matcher;

    // 1. The tag is recognized (it returned null before, so the parser rejected
    //    `unordered` as an unsupported tag).
    try expectEqual(@as(?block.MatchMode, .unordered), block.matchModeFromToken("unordered"));

    // 2. End-to-end through the parser: a json expectation block tagged
    //    `unordered` is a VALID doctest block carrying match_mode = .unordered.
    const src =
        \\# doc
        \\
        \\```json expected unordered
        \\[1, 2, 3]
        \\```
        \\
    ;
    const parsed = try parser.parse(a, "d.md", src);
    var json_block: ?block.Block = null;
    for (parsed.blocks) |b| {
        if (b.language == .json and b.kind == .expected) json_block = b;
    }
    try expect(json_block != null);
    try expectEqual(block.MatchMode.unordered, json_block.?.match_mode);
    try expect(json_block.?.is_doctest);

    // 3. matchModeFor maps it to the json_unordered matcher mode -- not the
    //    exact-order .json that the `else` branch produced before -- so the
    //    already-implemented order-insensitive array match is finally reachable.
    try expectEqual(matcher.Mode.json_unordered, dc.matchModeFor(json_block.?));
}

test "--case with an out-of-range numeric ref yields CaseNotFound, not an overflow panic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const src = try readFixture(a, "test/fixtures/doctest/cli/select.md");
    // A line number past maxInt(u32): the hand-rolled `n = n*10 + d` accumulator
    // overflowed, aborting the whole process with `panic: integer overflow`
    // (Debug/ReleaseSafe) or wrapping to a wrong line (ReleaseFast). A malformed
    // or typo'd `--case` ref must deterministically resolve to nothing.
    const overflow_ref = "test/fixtures/doctest/cli/select.md:99999999999";
    try std.testing.expectError(error.CaseNotFound, dc.run(a, .{ .file = "x", .case_ref = overflow_ref }, "test/fixtures/doctest/cli/select.md", src, obs("zentinel doctest"), deps()));
}

test "property: --file selection preserves case ordering by anchor line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const out = try runFile(a, "test/fixtures/doctest/cli/select.md", .{ .file = "test/fixtures/doctest/cli/select.md" });
    try expect(out.report.cases.len >= 2);
    var prev: u32 = 0;
    for (out.report.cases) |c| {
        try expect(c.line_start >= prev);
        prev = c.line_start;
    }
}

test "property: repeated runs are equivalent except normalized observation metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try readFixture(a, "test/fixtures/doctest/cli/pass.md");
    const r1 = try dc.run(a, .{ .file = "x" }, "test/fixtures/doctest/cli/pass.md", src, .{ .run_id = "doctest_run_aaa", .started_at = "2026-01-01T00:00:00Z", .zentinel_version = "0.0.0", .zig_version = "0.17.1", .project_root = ".", .command = "zentinel doctest" }, deps());
    const r2 = try dc.run(a, .{ .file = "x" }, "test/fixtures/doctest/cli/pass.md", src, .{ .run_id = "doctest_run_bbb", .started_at = "2026-12-31T23:59:59Z", .zentinel_version = "0.0.0", .zig_version = "0.17.1", .project_root = ".", .command = "zentinel doctest" }, deps());
    const j1 = try dreport.normalizeForComparison(a, try dreport.toJson(a, r1.report));
    const j2 = try dreport.normalizeForComparison(a, try dreport.toJson(a, r2.report));
    try expectEqualStrings(j1, j2);
}

test "property: --no-color is accepted as a pure no-op and never changes doctest output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // --no-color must parse WITHOUT error (it is accepted for CLI uniformity), and
    // since doctest renderers emit no ANSI color it stores nothing -- so the run
    // with the flag yields byte-identical output to the run without it.
    const with = try dc.parseArgs(&.{ "--file", "x", "--no-color" });
    const without = try dc.parseArgs(&.{ "--file", "x" });
    const colored = try runFile(a, "test/fixtures/doctest/cli/fail.md", with);
    const plain = try runFile(a, "test/fixtures/doctest/cli/fail.md", without);
    try expectEqualStrings(try dc.renderText(a, colored.report), try dc.renderText(a, plain.report));
}

test "doctest parseArgs rejects unsupported subcommands and unknown options" {
    try std.testing.expectError(error.UnsupportedSubcommand, dc.parseArgs(&.{"explain"}));
    try std.testing.expectError(error.UnknownOption, dc.parseArgs(&.{"--mutate"}));
    try std.testing.expectError(error.InvalidFormat, dc.parseArgs(&.{ "--format", "yaml" }));
    // --no-color is accepted (no error), parsed alongside the real options, and
    // stores nothing -- it is a pure no-op.
    const ok = try dc.parseArgs(&.{ "--file", "docs/CLI_SPEC.md", "--format", "json", "--no-color" });
    try expectEqual(dc.Format.json, ok.format);
    try expectEqualStrings("docs/CLI_SPEC.md", ok.file.?);
}

test "doctest route: a named AI subcommand wins over a later --mutate flag" {
    // A recognized subcommand in the first slot routes to its AI flow even when
    // `--mutate` appears later -- otherwise the flag scan hijacks dispatch and
    // rejects e.g. `suggest` as a bogus mutate option instead of running it.
    try expectEqual(dc.Route.suggest, dc.route(&.{ "suggest", "docs/CLI_SPEC.md", "--mutate" }));
    try expectEqual(dc.Route.explain, dc.route(&.{ "explain", "doc.md:1", "--mutate" }));
    try expectEqual(dc.Route.review_snapshot, dc.route(&.{ "review-snapshot", "doc.md:1", "--mutate" }));
    try expectEqual(dc.Route.suggest_missing, dc.route(&.{ "suggest-missing", "--mutate" }));
    try expectEqual(dc.Route.explain_survivor, dc.route(&.{ "explain-survivor", "m_x", "--mutate" }));

    // The experimental flag mode still wins when no named subcommand is first:
    // `--mutate` selects mutate whether first or later in the (subcommand-free) args.
    try expectEqual(dc.Route.mutate, dc.route(&.{"--mutate"}));
    try expectEqual(dc.Route.mutate, dc.route(&.{ "--mutate", "--file", "docs/X.md" }));
    try expectEqual(dc.Route.mutate, dc.route(&.{ "--file", "docs/X.md", "--mutate" }));

    // No subcommand and no --mutate -> ordinary doctest run (parseArgs path).
    try expectEqual(dc.Route.parse, dc.route(&.{ "--file", "docs/X.md", "--format", "json" }));
    try expectEqual(dc.Route.parse, dc.route(&.{}));
}

test "regression: doctest --mutate rejects a repeated --file and accepts --no-color" {
    var bad: []const u8 = "";
    // A second --file silently replaced the first, so `--file a --file b`
    // mutated only b and nothing said a was dropped.
    try std.testing.expectError(error.DuplicateOption, dc.parseMutateArgs(&.{ "--mutate", "--file", "docs/a.md", "--file", "docs/b.md" }, &bad));
    try expectEqualStrings("--file", bad);
    // --no-color is accepted after the command by every command (CLI_SPEC
    // "Global options"); `doctest --mutate` rejected it as unsupported.
    const ok = try dc.parseMutateArgs(&.{ "--mutate", "--no-color", "--file", "docs/a.md", "--no-color" }, &bad);
    try expectEqualStrings("docs/a.md", ok.file.?);
    // Unchanged: a missing value and an option --mutate does not take.
    try std.testing.expectError(error.MissingValue, dc.parseMutateArgs(&.{ "--mutate", "--file" }, &bad));
    try expectEqualStrings("--file", bad);
    try std.testing.expectError(error.UnknownOption, dc.parseMutateArgs(&.{ "--mutate", "--file", "docs/a.md", "--format", "json" }, &bad));
    try expectEqualStrings("--format", bad);
    try expect((try dc.parseMutateArgs(&.{"--mutate"}, &bad)).file == null);
}

test "regression: an option is never taken as the value of a doctest option" {
    // `doctest --file $DOC --no-color` with an empty variable looked for a file
    // named `--no-color`.
    for ([_][]const []const u8{
        &.{ "--file", "--no-color" },
        &.{ "--file", "docs/a.md", "--case", "--no-color" },
        &.{ "--format", "--no-color" },
        &.{ "--case", "-x" },
    }) |args| try std.testing.expectError(error.MissingValue, dc.parseArgs(args));
    var bad: []const u8 = "";
    try std.testing.expectError(error.MissingValue, dc.parseMutateArgs(&.{ "--mutate", "--file", "--no-color" }, &bad));
    try std.testing.expectEqualStrings("--file", bad);
    // A path that begins with a dash can still be named.
    try std.testing.expectEqualStrings("./-x.md", (try dc.parseArgs(&.{ "--file", "./-x.md" })).file.?);
}
