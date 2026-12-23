// Regression tests for the doctest runner/report audit findings: invalid blocks
// that vanished from the report, expectations matched against a truncated
// excerpt, Zig verdicts that did not reflect what the compiler said, commands
// that ran in the repository instead of a generated workspace, and report
// fields that violated the report schema.
const std = @import("std");
const zentinel = @import("zentinel");
const dc = zentinel.doctest_command;
const dreport = zentinel.doctest.report;
const drunner = zentinel.doctest.runner;
const workspace = zentinel.doctest.workspace;
const proc = zentinel.runner;
const Invocation = zentinel.doctest.runner.Invocation;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Executor that returns one canned outcome and records what it was asked to run.
const Recorder = struct {
    out: proc.RawOutcome = ok(""),
    calls: usize = 0,
    last_argv: []const []const u8 = &.{},
    last_cwd: []const u8 = "",

    fn run(ctx: *anyopaque, inv: Invocation) proc.RawOutcome {
        const argv = inv.argv;
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.last_argv = argv;
        self.last_cwd = inv.cwd;
        return self.out;
    }
};

/// Provider that records every plan and release without touching disk.
const Plans = struct {
    materialized: usize = 0,
    released: usize = 0,
    last: workspace.Plan = .{ .dir = "", .files = &.{} },

    fn materialize(ctx: *anyopaque, plan: workspace.Plan) workspace.MaterializeError!void {
        const self: *Plans = @ptrCast(@alignCast(ctx));
        self.materialized += 1;
        self.last = plan;
    }

    fn release(ctx: *anyopaque, plan: workspace.Plan) void {
        _ = plan;
        const self: *Plans = @ptrCast(@alignCast(ctx));
        self.released += 1;
    }
};

fn ok(stdout: []const u8) proc.RawOutcome {
    return .{ .exit_code = 0, .timed_out = false, .crashed = false, .duration_ms = 0, .stdout = stdout, .stderr = "" };
}

fn exited(code: i64, stdout: []const u8, stderr: []const u8) proc.RawOutcome {
    return .{ .exit_code = code, .timed_out = false, .crashed = false, .duration_ms = 0, .stdout = stdout, .stderr = stderr };
}

fn depsOf(rec: *Recorder, plans: *Plans) dc.Deps {
    return .{
        .executor = .{ .ctx = rec, .runFn = Recorder.run },
        .provider = .{ .ctx = plans, .materializeFn = Plans.materialize, .releaseFn = Plans.release },
    };
}

fn obs() dc.Observation {
    return .{
        .run_id = "doctest_run_18f_00aa11bb22cc33dd",
        .started_at = "2026-01-01T00:00:00Z",
        .zentinel_version = "0.0.0",
        .zig_version = "0.17.1",
        .project_root = "<project>",
        .command = "zentinel doctest --file doc.md --format json",
    };
}

fn runDoc(a: std.mem.Allocator, rec: *Recorder, plans: *Plans, file: []const u8, src: []const u8) !dc.Output {
    return dc.run(a, .{ .format = .json }, file, src, obs(), depsOf(rec, plans));
}

// --- invalid blocks reach the report ---------------------------------------

test "invalid doctest blocks are reported as invalid cases and fail the run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Every block here is invalid. The run used to report `0 cases` and exit 0.
    const src =
        "```zig test bogus\n" ++ // 1
        "test {}\n" ++
        "```\n" ++
        "\n" ++
        "```json expected\n" ++ // 5
        "{}\n" ++
        "```\n" ++
        "\n" ++
        "```zig before\n" ++ // 9
        "const a = 1 + 2;\n" ++
        "```\n";
    var rec = Recorder{};
    var plans = Plans{};
    const out = try runDoc(a, &rec, &plans, "doc.md", src);

    try expectEqual(@as(u8, 1), out.exit_code);
    try expectEqual(@as(u64, 3), out.report.summary.total);
    try expectEqual(@as(u64, 3), out.report.summary.invalid);
    try expectEqual(dreport.Violation.ok, dreport.validate(out.report));
    try expectEqual(@as(usize, 0), rec.calls); // nothing invalid is ever executed

    const first = out.report.cases[0];
    try expectEqual(dreport.Status.invalid, first.status);
    try expectEqual(@as(u32, 1), first.line_start);
    try expectEqualStrings("doc.md:1", first.source_ref);
    try expectEqual(@as(usize, 1), first.diagnostics.len);
    try expectEqualStrings("ZNTL_DOCTEST_UNSUPPORTED_TAG", first.diagnostics[0].code);
    try expect(first.command == null and first.result == null and first.expectation == null);
    try expectEqualStrings("ZNTL_DOCTEST_INVALID_BLOCK", out.report.cases[1].diagnostics[0].code);
    try expectEqualStrings("ZNTL_DOCTEST_INVALID_BLOCK", out.report.cases[2].diagnostics[0].code);

    const text = try dc.renderText(a, out.report);
    try expect(std.mem.find(u8, text, "invalid=3") != null);
    try expect(std.mem.find(u8, text, "ZNTL_DOCTEST_UNSUPPORTED_TAG: unsupported executable doctest tag") != null);
}

test "an invalid block does not hide the valid cases next to it, and --case can select it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        "```bash cli\n" ++ // 1
        "zentinel version\n" ++
        "```\n" ++
        "\n" ++
        "## Next\n" ++
        "\n" ++
        "```text output\n" ++ // 7: orphan after the heading
        "x\n" ++
        "```\n";
    var rec = Recorder{};
    var plans = Plans{};
    const out = try runDoc(a, &rec, &plans, "doc.md", src);
    try expectEqual(@as(u64, 2), out.report.summary.total);
    try expectEqual(@as(u64, 1), out.report.summary.passed);
    try expectEqual(@as(u64, 1), out.report.summary.invalid);
    try expectEqual(@as(u8, 1), out.exit_code);

    // A focused run on the valid case reports only that case...
    const only_valid = try dc.run(a, .{ .format = .json, .case_ref = "doc.md:1" }, "doc.md", src, obs(), depsOf(&rec, &plans));
    try expectEqual(@as(u64, 1), only_valid.report.summary.total);
    try expectEqual(@as(u8, 0), only_valid.exit_code);
    // ...and the invalid block is selectable by its own anchor line and id.
    const only_invalid = try dc.run(a, .{ .format = .json, .case_ref = "doc.md:7" }, "doc.md", src, obs(), depsOf(&rec, &plans));
    try expectEqual(@as(u64, 1), only_invalid.report.summary.invalid);
    try expectEqual(@as(u8, 1), only_invalid.exit_code);
    const by_id = try dc.run(a, .{ .format = .json, .case_ref = only_invalid.report.cases[0].id }, "doc.md", src, obs(), depsOf(&rec, &plans));
    try expectEqual(@as(u32, 7), by_id.report.cases[0].line_start);
}

// --- matching uses the full output -----------------------------------------

fn bigOutput(a: std.mem.Allocator, lines: usize, tail: []const u8) ![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (0..lines) |i| try buf.appendSlice(a, try std.fmt.allocPrint(a, "line {d:0>4} of the documented output\n", .{i}));
    try buf.appendSlice(a, tail);
    return buf.toOwnedSlice(a);
}

test "an exact expectation equal to the first 4096 bytes does not match longer output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const actual = try bigOutput(a, 400, "REGRESSION: this line is not in the docs\n");
    try expect(actual.len > 2 * proc.excerpt_limit);
    // The documented output is exactly the first 4096 bytes of what the command
    // prints. Matching against the bounded excerpt made this a false pass.
    const src = try std.fmt.allocPrint(a, "```bash cli\nzentinel version\n```\n\n```text output\n{s}\n```\n", .{actual[0..proc.excerpt_limit]});
    var rec = Recorder{ .out = ok(actual) };
    var plans = Plans{};
    const out = try runDoc(a, &rec, &plans, "doc.md", src);
    try expectEqual(dreport.Status.failed, out.report.cases[0].status);
    try expect(!out.report.cases[0].result.?.snapshot.?.matched);
    try expectEqual(@as(u8, 1), out.exit_code);
}

test "expectations about output past 4096 bytes are matched, and report evidence stays bounded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const actual = try bigOutput(a, 400, "the very last line\n");

    // exact: the whole documented output equals the whole actual output.
    const exact_doc = try std.fmt.allocPrint(a, "```bash cli\nzentinel version\n```\n\n```text output\n{s}```\n", .{actual});
    var rec = Recorder{ .out = ok(actual) };
    var plans = Plans{};
    const exact = try runDoc(a, &rec, &plans, "doc.md", exact_doc);
    try expectEqual(dreport.Status.passed, exact.report.cases[0].status);

    // contains: a line that only appears after the excerpt limit.
    const contains_doc = "```bash cli\nzentinel version\n```\n\n```text output contains\nthe very last line\n```\n";
    const contains = try runDoc(a, &rec, &plans, "doc.md", contains_doc);
    try expectEqual(dreport.Status.passed, contains.report.cases[0].status);

    const result = contains.report.cases[0].result.?;
    try expect(result.stdout_excerpt.len <= proc.excerpt_limit);
    try expect(result.snapshot.?.actual_excerpt.len <= proc.excerpt_limit);
    try expect(result.snapshot.?.normalized_actual_excerpt.len <= proc.excerpt_limit);

    // json subset: a report larger than the excerpt limit must still parse.
    var json: std.ArrayList(u8) = .empty;
    try json.appendSlice(a, "{\"schema_version\":\"zentinel.report.v1\",\"padding\":[");
    for (0..600) |i| try json.appendSlice(a, try std.fmt.allocPrint(a, "{s}\"entry-{d:0>5}\"", .{ if (i == 0) "" else ",", i }));
    try json.appendSlice(a, "],\"run\":{\"status\":\"completed\"}}\n");
    try expect(json.items.len > proc.excerpt_limit);
    const json_doc = "```bash cli\nzentinel run --report json\n```\n\n```json expected subset\n{\"run\":{\"status\":\"completed\"}}\n```\n";
    var json_rec = Recorder{ .out = ok(json.items) };
    const subset = try runDoc(a, &json_rec, &plans, "doc.md", json_doc);
    try expectEqual(dreport.Status.passed, subset.report.cases[0].status);
}

// --- Zig verdicts ----------------------------------------------------------

const compiler_error = "src/doctest.zig:2:12: error: expected type 'void', found 'comptime_int'\n    return 1;\n           ^\n";
const test_failure = "1/1 doctest.test.t...FAIL (TestUnexpectedResult)\n0 passed; 0 skipped; 1 failed.\nerror: the following test command failed with exit code 1:\n";

fn statusOf(a: std.mem.Allocator, src: []const u8, outcome: proc.RawOutcome) !dreport.Status {
    var rec = Recorder{ .out = outcome };
    var plans = Plans{};
    const out = try runDoc(a, &rec, &plans, "doc.md", src);
    return out.report.cases[0].status;
}

test "a compile-pass snippet is generated so every top-level declaration is analyzed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `broken` is never called. Zig analyzes lazily, so the snippet compiled as
    // written and this compile-pass example "passed" with a type error in it.
    const snippet =
        "const std = @import(\"std\");\n" ++
        "pub fn broken() void {\n" ++
        "    return 1;\n" ++
        "}\n" ++
        "fn helper(x: u8) u8 {\n" ++
        "    return x;\n" ++
        "}\n" ++
        "extern fn c_symbol() void;\n" ++
        "var counter: u32 = 0;\n";
    const src = "```zig\n" ++ snippet ++ "```\n";
    var rec = Recorder{};
    var plans = Plans{};
    _ = try runDoc(a, &rec, &plans, "doc.md", src);

    const generated = plans.last.files[0].contents;
    try expect(std.mem.startsWith(u8, generated, snippet));
    try expect(std.mem.find(u8, generated, workspace.analysis_marker) != null);
    try expect(std.mem.find(u8, generated, "    _ = &std;\n") != null);
    try expect(std.mem.find(u8, generated, "    _ = &broken;\n") != null);
    try expect(std.mem.find(u8, generated, "    _ = &helper;\n") != null);
    try expect(std.mem.find(u8, generated, "    _ = &counter;\n") != null);
    // Referencing an extern declaration would demand the symbol at link time.
    try expect(std.mem.find(u8, generated, "c_symbol;") == null);

    // A `zig test` snippet is written exactly as documented.
    _ = try runDoc(a, &rec, &plans, "doc.md", "```zig test\ntest \"t\" {}\n```\n");
    try expectEqualStrings("test \"t\" {}\n", plans.last.files[0].contents);

    // A snippet that does not parse is left alone for the compiler to reject.
    try expectEqualStrings("fn (", try workspace.analyzedSource(a, "fn ("));
}

/// Whether `source` parses as a Zig file.
fn parses(a: std.mem.Allocator, source: []const u8) !bool {
    const tree = try std.zig.Ast.parse(a, try a.dupeSentinel(u8, source, 0), .{ .mode = .zig });
    return tree.errors.len == 0;
}

test "regression: a snippet that ends in a field without a comma still compiles with the generated block" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Zig wants a comma between the last field and the generated `test` block:
    // these valid examples were reported as compile_error.
    const plain = try workspace.analyzedSource(a, "name: []const u8,\nage: u8\n");
    try expect(std.mem.startsWith(u8, plain, "name: []const u8,\nage: u8,\n"));
    try expect(try parses(a, plain));
    // The comma goes after the field, not into a comment behind it or into a
    // multiline string.
    const commented = try workspace.analyzedSource(a, "age: u8 = 1 // years\n");
    try expect(std.mem.startsWith(u8, commented, "age: u8 = 1, // years\n"));
    try expect(try parses(a, commented));
    try expect(try parses(a, try workspace.analyzedSource(a, "text: []const u8 =\n    \\\\hello\n")));
    try expect(try parses(a, try workspace.analyzedSource(a, "age: u8")));
    // A field that has its comma, or that is not last, gets none.
    const complete = "age: u8,\n";
    try expect(std.mem.startsWith(u8, try workspace.analyzedSource(a, complete), complete ++ "\n"));
    const fn_last = "age: u8,\npub fn f() void {}\n";
    try expect(std.mem.startsWith(u8, try workspace.analyzedSource(a, fn_last), fn_last ++ "\n"));
}

test "regression: a deeply nested snippet is left to the compiler instead of overflowing the stack" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 2,000 parentheses ended the whole doctest run with a segmentation fault.
    var deep: std.ArrayList(u8) = .empty;
    try deep.appendSlice(a, "const a = ");
    try deep.appendNTimes(a, '(', 2_000);
    try deep.append(a, '1');
    try deep.appendNTimes(a, ')', 2_000);
    try deep.appendSlice(a, ";\n");
    try expectEqualStrings(deep.items, try workspace.analyzedSource(a, deep.items));

    // A long operator chain is within the limits, and needs the large stack.
    var chain: std.ArrayList(u8) = .empty;
    try chain.appendSlice(a, "const a = 1");
    for (0..8_000) |_| try chain.appendSlice(a, " + 1");
    try chain.appendSlice(a, ";\n");
    const generated = try workspace.analyzedSource(a, chain.items);
    try expect(std.mem.startsWith(u8, generated, chain.items));
    try expect(std.mem.endsWith(u8, generated, "test {\n    _ = &a;\n}\n"));
}

test "a compile-fail snippet is compiled without running it and needs a compiler diagnostic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "```zig compile_fail\npub fn broken() void {\n    return 1;\n}\n```\n";

    var rec = Recorder{ .out = exited(1, "", compiler_error) };
    var plans = Plans{};
    const out = try runDoc(a, &rec, &plans, "doc.md", src);
    try expectEqual(dreport.Status.expected_compile_error, out.report.cases[0].status);
    try expectEqual(@as(usize, 4), rec.last_argv.len);
    try expectEqualStrings("--test-no-exec", rec.last_argv[2]);
    // The generated source forces analysis of `broken`, as for compile-pass.
    try expect(std.mem.find(u8, plans.last.files[0].contents, "    _ = &broken;\n") != null);

    // A failing test at runtime is not a compile error: this used to pass as
    // `expected_compile_error` because any non-zero exit counted.
    try expectEqual(dreport.Status.failed, try statusOf(a, src, exited(1, "", test_failure)));
    // Neither is a missing source file, nor a snippet that compiles.
    try expectEqual(dreport.Status.failed, try statusOf(a, src, exited(1, "", "src/doctest.zig:1:1: error: unable to load \"doctest.zig\": FileNotFound\n")));
    try expectEqual(dreport.Status.failed, try statusOf(a, src, ok("")));
}

test "zig statuses separate a compile error from a failing test" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const zig_test = "```zig test\ntest \"t\" {}\n```\n";
    const plain = "```zig\ntest \"t\" {}\n```\n";

    // `zig test` that does not compile was reported as `failed`.
    try expectEqual(dreport.Status.compile_error, try statusOf(a, zig_test, exited(1, "", compiler_error)));
    try expectEqual(dreport.Status.failed, try statusOf(a, zig_test, exited(1, "", test_failure)));
    // A failing test inside a plain `zig` block was reported as `compile_error`.
    try expectEqual(dreport.Status.failed, try statusOf(a, plain, exited(1, "", test_failure)));
    try expectEqual(dreport.Status.compile_error, try statusOf(a, plain, exited(1, "", compiler_error)));

    try expect(drunner.hasCompilerError("/abs/path/src/doctest.zig:10:3: error: use of undeclared identifier 'x'\n"));
    try expect(!drunner.hasCompilerError("error: the following test command failed with exit code 1:\n"));
    try expect(!drunner.hasCompilerError("/lib/std/testing.zig:584:14: 0x124ee49 in expect (std.zig)\n"));
    try expect(!drunner.hasCompilerError(""));
}

test "a zig test text expectation is matched against stderr, where the test runner writes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        "```zig test\n" ++
        "test \"t\" { @import(\"std\").debug.print(\"hello\\n\", .{}); }\n" ++
        "```\n" ++
        "\n" ++
        "```text output contains\n" ++
        "All 1 tests passed.\n" ++
        "```\n";
    // stdout is empty for a `zig test` run; comparing it made every such
    // expectation unsatisfiable.
    var rec = Recorder{ .out = exited(0, "", "hello\n1/1 doctest.test.t...OK\nAll 1 tests passed.\n") };
    var plans = Plans{};
    const out = try runDoc(a, &rec, &plans, "doc.md", src);
    try expectEqual(dreport.Status.passed, out.report.cases[0].status);
    try expectEqual(dreport.ActualRef.stderr, out.report.cases[0].result.?.snapshot.?.actual_ref);
}

// --- workspaces ------------------------------------------------------------

test "zig commands run inside a per-run workspace with a stable relative argv" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rec = Recorder{};
    var plans = Plans{};
    const out = try runDoc(a, &rec, &plans, "doc.md", "```zig test\ntest \"t\" {}\n```\n");

    // The run id is a directory of the workspace path: two concurrent runs of
    // the same document can no longer share (and delete) one workspace.
    const run_dir = workspace.root ++ "/doctest_run_18f_00aa11bb22cc33dd/";
    try expect(std.mem.startsWith(u8, plans.last.dir, run_dir));
    try expectEqualStrings(plans.last.dir, rec.last_cwd);
    try expect(std.mem.startsWith(u8, plans.last.files[0].rel_path, plans.last.dir));
    try expect(workspace.isConfined(plans.last));
    try expectEqual(@as(usize, 1), plans.released);

    // The recorded command is independent of the run id, so reports stay
    // deterministic; it used to be absent (`command: null`) for Zig cases.
    const command = out.report.cases[0].command.?;
    try expectEqualStrings("zig test src/doctest.zig", command.original);
    try expectEqual(@as(usize, 3), command.argv.len);
    try expectEqualStrings("src/doctest.zig", command.argv[2]);
    try expectEqualStrings("<workspace>", command.cwd);

    const other = try workspace.zigPlan(a, "doctest_run_other", out.report.cases[0].id, "test \"t\" {}\n", "0.17.1");
    try expect(!std.mem.eql(u8, other.dir, plans.last.dir));
    try expectEqualStrings(workspace.root ++ "/doctest_run_other", try workspace.runDir(a, "doctest_run_other"));
}

test "a CLI example runs in a generated copy of the project, not in the repository" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rec = Recorder{ .out = ok("created zentinel.toml\n") };
    var plans = Plans{};
    const out = try runDoc(a, &rec, &plans, "doc.md", "```bash cli\nzentinel init --force\n```\n");

    try expectEqual(@as(usize, 1), plans.materialized);
    try expect(plans.last.copy_project);
    try expect(std.mem.startsWith(u8, plans.last.dir, workspace.root ++ "/doctest_run_18f_00aa11bb22cc33dd/"));
    // The command's working directory is the copy.
    try expectEqualStrings(plans.last.dir, rec.last_cwd);
    try expectEqual(@as(usize, 1), plans.released);
    try expectEqualStrings("<project>", out.report.cases[0].command.?.cwd);
}

test "output is normalized against the real project root and the case workspace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var o = obs();
    o.project_root_abs = "/home/dev/proj";
    var plans = Plans{};

    // The CLI passes the label `<project>` as `run.project_root`; the absolute
    // root was therefore never replaced. A CLI example's own project root is
    // its workspace copy.
    const cli_doc =
        "```bash cli\nzentinel check\n```\n\n" ++
        "```text output\nconfig: <project>/zentinel.toml\ncache: <project>/.zig-cache\n```\n";
    var cli_rec = Recorder{};
    const first = try dc.run(a, .{}, "doc.md", cli_doc, o, depsOf(&cli_rec, &plans));
    const ws_abs = try std.fmt.allocPrint(a, "/home/dev/proj/{s}", .{plans.last.dir});
    cli_rec.out = ok(try std.fmt.allocPrint(a, "config: {s}/zentinel.toml\ncache: /home/dev/proj/.zig-cache\n", .{ws_abs}));
    const cli = try dc.run(a, .{}, "doc.md", cli_doc, o, depsOf(&cli_rec, &plans));
    try expectEqual(dreport.Status.failed, first.report.cases[0].status);
    try expectEqual(dreport.Status.passed, cli.report.cases[0].status);
    try expectEqualStrings("<project>", cli.report.run.project_root);
}

test "regression: a json expected block that is not JSON is invalid at planning time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The block is parsed as JSON during planning (docs/DOCTEST_BLOCK_FORMATS.md
    // `json expected`). A malformed one used to run the command and report a
    // plain `failed` with no diagnostic, as if the output were wrong.
    const bad = [_][]const u8{
        "{ \"total\": 3, }",
        "{ total: 3 }",
        "",
        "[1, 2",
    };
    for (bad) |body| {
        var rec = Recorder{ .out = ok("{\"total\": 3}\n") };
        var plans = Plans{};
        const src = try std.fmt.allocPrint(a, "```bash cli\nzentinel version\n```\n\n```json expected subset\n{s}\n```\n", .{body});
        const out = try runDoc(a, &rec, &plans, "doc.md", src);
        try expectEqual(@as(usize, 1), out.report.cases.len);
        const c = out.report.cases[0];
        try expectEqual(dreport.Status.invalid, c.status);
        try expectEqualStrings("ZNTL_DOCTEST_INVALID_BLOCK", c.diagnostics[0].code);
        try expect(std.mem.find(u8, c.diagnostics[0].message, "not valid JSON") != null);
        try expectEqual(@as(usize, 0), rec.calls);
        try expectEqual(@as(u8, 1), out.exit_code);
    }

    // Valid JSON, including a bare scalar, is still matched normally.
    for ([_][]const u8{ "{ \"total\": 3 }", "3" }) |body| {
        var rec = Recorder{ .out = ok("{\"total\": 3}\n") };
        var plans = Plans{};
        const src = try std.fmt.allocPrint(a, "```bash cli\nzentinel version\n```\n\n```json expected subset\n{s}\n```\n", .{body});
        const out = try runDoc(a, &rec, &plans, "doc.md", src);
        try expect(out.report.cases[0].status != .invalid);
        try expectEqual(@as(usize, 1), rec.calls);
    }
}

// --- CLI command policy ----------------------------------------------------

test "a multi-line bash cli block is rejected instead of embedding a newline in argv" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rec = Recorder{};
    var plans = Plans{};
    const out = try runDoc(a, &rec, &plans, "doc.md", "```bash cli\nzentinel version\nzentinel --help\n```\n");
    try expectEqual(dreport.Status.invalid, out.report.cases[0].status);
    try expectEqualStrings(drunner.command_rejected_code, out.report.cases[0].diagnostics[0].code);
    try expectEqual(@as(usize, 0), rec.calls);

    // CRLF line endings and surrounding blank lines are still one command.
    const crlf = try runDoc(a, &rec, &plans, "doc.md", "```bash cli\r\n\r\nzentinel version\r\n\r\n```\r\n");
    try expectEqual(dreport.Status.passed, crlf.report.cases[0].status);
    try expectEqual(@as(usize, 2), rec.last_argv.len);
    try expectEqualStrings("version", rec.last_argv[1]);
}

test "a rejected CLI command records no command evidence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rec = Recorder{};
    var plans = Plans{};
    // `command.argv` was emitted as `[]`, which the schema forbids (minItems 1).
    const out = try runDoc(a, &rec, &plans, "doc.md", "```bash cli\nrm -rf build\n```\n");
    const c = out.report.cases[0];
    try expectEqual(dreport.Status.invalid, c.status);
    try expect(c.command == null);
    try expectEqual(@as(usize, 0), plans.materialized);
    const json = try dreport.toJson(a, out.report);
    try expect(std.mem.find(u8, json, "\"argv\": []") == null);
}

test "a CLI doctest path argument that leaves the project copy is rejected and never run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `--root ../../../../..` from the copy under .zig-cache/zentinel/doctest/
    // named the real project, so `run --output README.md` overwrote the
    // repository's README with a report while the case passed.
    const escapes = [_][]const u8{
        "zentinel --root ../../../../.. run --output README.md",
        "zentinel run --output /tmp/report.json",
        "zentinel --config ../zentinel.toml check",
        "zentinel run --root=../..",
        "zentinel doctest --file docs/../../x.md",
        "zentinel explain m_1 --input-report \"..\\\\..\\\\report.json\"",
        "zentinel run --scope-files src/a.zig,../b.zig",
        "zentinel run --scope-files src/a.zig,/etc/b.zig",
        "zentinel run --output \"C:\\\\report.json\"",
        "zentinel run --output C:report.json",
        "zentinel run --output \"\\\\\\\\server\\\\share\\\\r.json\"",
        "zentinel doctest suggest ../docs/x.md",
    };
    for (escapes) |line| {
        var rec = Recorder{};
        var plans = Plans{};
        const src = try std.fmt.allocPrint(a, "```bash cli\n{s}\n```\n", .{line});
        const out = try runDoc(a, &rec, &plans, "doc.md", src);
        const c = out.report.cases[0];
        expectEqual(dreport.Status.invalid, c.status) catch |err| {
            std.debug.print("not rejected: {s}\n", .{line});
            return err;
        };
        try expectEqualStrings(drunner.command_rejected_code, c.diagnostics[0].code);
        expect(std.mem.find(u8, c.diagnostics[0].message, "project copy") != null) catch |err| {
            std.debug.print("{s}: {s}\n", .{ line, c.diagnostics[0].message });
            return err;
        };
        try expectEqual(@as(usize, 0), rec.calls);
        try expectEqual(@as(usize, 0), plans.materialized);
        try expect(c.command == null);
    }

    // Paths that stay inside the copy, and arguments that only look like
    // paths, still run.
    const inside = [_][]const u8{
        "zentinel --root . run --output out/report.json",
        "zentinel --config ./ci/zentinel.toml check",
        "zentinel run --scope-files src/a.zig,./src/b.zig",
        "zentinel run --diff HEAD~1",
        "zentinel doctest --case docs/x.md:3",
        "zentinel run --root=sub/dir",
    };
    for (inside) |line| {
        var rec = Recorder{};
        var plans = Plans{};
        const src = try std.fmt.allocPrint(a, "```bash cli\n{s}\n```\n", .{line});
        const out = try runDoc(a, &rec, &plans, "doc.md", src);
        expectEqual(dreport.Status.passed, out.report.cases[0].status) catch |err| {
            std.debug.print("rejected: {s}\n", .{line});
            return err;
        };
        try expectEqual(@as(usize, 1), rec.calls);
    }
}

test "nested doctest runs are refused only for the routes that execute examples" {
    try expect(dc.nestedRunRejected(.parse, true));
    try expect(dc.nestedRunRejected(.mutate, true));
    try expect(!dc.nestedRunRejected(.parse, false));
    try expect(!dc.nestedRunRejected(.mutate, false));
    try expect(!dc.nestedRunRejected(.explain, true));
    try expect(!dc.nestedRunRejected(.suggest, true));
    try expect(!dc.nestedRunRejected(.explain_survivor, true));
    try expectEqualStrings("ZENTINEL_DOCTEST_ACTIVE", dc.active_env_var);
}

// --- report determinism ----------------------------------------------------

/// Executor that prints what a panicking `zig test` prints: the absolute path
/// of the workspace it ran in (which holds the run id), the OS thread id, a
/// stack-frame address and the test runner's random seed.
const PanicExec = struct {
    root: []const u8,
    tid: []const u8,
    seed: []const u8,
    arena: std.mem.Allocator,

    fn run(ctx: *anyopaque, inv: Invocation) proc.RawOutcome {
        const self: *PanicExec = @ptrCast(@alignCast(ctx));
        const err = std.fmt.allocPrint(self.arena, "1/1 doctest.test.oob...thread {s} panic: index out of bounds: index 5, len 2\n" ++
            "{s}/{s}/src/doctest.zig:2:46: 0x124eee7 in idx (doctest.zig)\n" ++
            "error: the following test command terminated with signal ABRT:\n" ++
            ".zig-cache/o/fc792cb4fab76245b5b52687c6cd2b5f/test --seed=0x{s}\n", .{ self.tid, self.root, inv.cwd, self.seed }) catch unreachable;
        const out = std.fmt.allocPrint(self.arena, "wrote {s}/{s}/out.txt\n", .{ self.root, inv.cwd }) catch unreachable;
        return .{ .exit_code = null, .timed_out = false, .crashed = true, .duration_ms = 0, .stdout = out, .stderr = err };
    }
};

test "regression: an ordinary doctest report is the same on every run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The report kept the absolute workspace path (with the run id) in the raw
    // excerpts, and the thread id and test-runner seed in every excerpt, so
    // two runs of one document never produced the same report.
    const src =
        "```zig test\nconst std = @import(\"std\");\ntest \"oob\" {}\n```\n\n" ++
        "```text output contains\nnever printed\n```\n";
    const runs = [_]struct { root: []const u8, run_id: []const u8, tid: []const u8, seed: []const u8 }{
        .{ .root = "/home/dev/proj", .run_id = "doctest_run_18f_00aa11bb22cc33dd", .tid = "9249", .seed = "5e469035" },
        .{ .root = "/srv/ci/build-77/checkout", .run_id = "doctest_run_1a0_99ee88dd77cc66bb", .tid = "131", .seed = "68186afe" },
    };
    var cases_json: [runs.len][]const u8 = undefined;
    for (runs, 0..) |r, i| {
        var exec = PanicExec{ .root = r.root, .tid = r.tid, .seed = r.seed, .arena = a };
        var plans = Plans{};
        var o = obs();
        o.run_id = r.run_id;
        o.project_root_abs = r.root;
        const deps: dc.Deps = .{
            .executor = .{ .ctx = &exec, .runFn = PanicExec.run },
            .provider = .{ .ctx = &plans, .materializeFn = Plans.materialize, .releaseFn = Plans.release },
        };
        const out = try dc.run(a, .{ .format = .json }, "doc.md", src, o, deps);
        try expectEqual(dreport.Status.failed, out.report.cases[0].status);
        var rep = out.report;
        rep.run.id = "<run-id>";
        const json = try dreport.toJson(a, rep);
        for ([_][]const u8{ r.root, r.run_id, r.tid, r.seed }) |volatile_text| {
            if (std.mem.find(u8, json, volatile_text) != null) {
                std.debug.print("report still holds `{s}`:\n{s}\n", .{ volatile_text, json });
                return error.TestUnexpectedResult;
            }
        }
        cases_json[i] = json;
    }
    try expectEqualStrings(cases_json[0], cases_json[1]);
}

// --- report conformance ----------------------------------------------------

test "non-UTF-8 output is stored as strings, never as byte arrays" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rec = Recorder{ .out = exited(0, "ok \xff\xfe bytes\n", "warn \xc3\x28\n") };
    var plans = Plans{};
    const src = "```bash cli\nzentinel version\n```\n\n```text output contains\nok\n```\n";
    const out = try runDoc(a, &rec, &plans, "doc.md", src);
    const result = out.report.cases[0].result.?;
    try expect(std.unicode.utf8ValidateSlice(result.stdout_excerpt));
    try expect(std.unicode.utf8ValidateSlice(result.stderr_excerpt));
    try expect(std.unicode.utf8ValidateSlice(result.normalized_stdout_excerpt));
    try expect(std.unicode.utf8ValidateSlice(result.snapshot.?.actual_excerpt));
    try expectEqualStrings("ok \u{FFFD}\u{FFFD} bytes\n", result.stdout_excerpt);

    const json = try dreport.toJson(a, out.report);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const case0 = parsed.object.get("cases").?.array.items[0].object;
    try expect(case0.get("result").?.object.get("stdout_excerpt").? == .string);
    try expect(case0.get("result").?.object.get("stderr_excerpt").? == .string);

    try expectEqualStrings("plain", try dreport.sanitizeUtf8(a, "plain"));
    // Each byte of a truncated sequence is replaced on its own.
    try expectEqualStrings("\u{FFFD}\u{FFFD}", try dreport.sanitizeUtf8(a, "\xe2\x82"));
}

test "a config case with an expectation keeps its snapshot evidence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rec = Recorder{};
    var plans = Plans{};
    const src =
        "```toml config_fail\n" ++
        "[backend]\n" ++
        "default = \"zir\"\n" ++
        "```\n" ++
        "\n" ++
        "```text output contains\n" ++
        "this text is not in the diagnostic\n" ++
        "```\n";
    const out = try runDoc(a, &rec, &plans, "doc.md", src);
    const c = out.report.cases[0];
    try expectEqual(dreport.Status.failed, c.status);
    // `result` was null for config cases, so a mismatch had no evidence at all.
    try expect(c.result != null);
    try expect(!c.result.?.snapshot.?.matched);
    try expect(c.result.?.snapshot.?.actual_excerpt.len > 0);
    try expect(c.command == null);
}

test "expectations are matched for a documentation path that contains a colon" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rec = Recorder{ .out = ok("actual output\n") };
    var plans = Plans{};
    const src = "```bash cli\nzentinel version\n```\n\n```text output\ndocumented output\n```\n";
    // The expectation ref was parsed at the path's first colon, resolved to no
    // block, and was skipped: the case passed without being checked.
    const out = try runDoc(a, &rec, &plans, "docs/release:2026.md", src);
    try expectEqual(dreport.Status.failed, out.report.cases[0].status);
    try expect(out.report.cases[0].result.?.snapshot != null);

    const selected = try dc.run(a, .{ .case_ref = "docs/release:2026.md:1" }, "docs/release:2026.md", src, obs(), depsOf(&rec, &plans));
    try expectEqual(@as(u64, 1), selected.report.summary.total);
}

test "the documentation path is normalized to one spelling" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectEqualStrings("docs/x.md", try dc.normalizeDocPath(a, "./docs/x.md"));
    try expectEqualStrings("docs/x.md", try dc.normalizeDocPath(a, "docs//x.md"));
    try expectEqualStrings("docs/x.md", try dc.normalizeDocPath(a, "docs/./x.md"));
    try expectEqualStrings("docs/x.md", try dc.normalizeDocPath(a, "docs/x.md"));
    try expectEqualStrings("/abs/x.md", try dc.normalizeDocPath(a, "/abs//x.md"));
    try expectEqualStrings("../x.md", try dc.normalizeDocPath(a, "../x.md"));
}

test "regression: a --case source ref selects the case however its file part is spelled" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rec = Recorder{ .out = ok("") };
    var plans = Plans{};
    const src = "```bash cli\nzentinel version\n```\n\n```bash cli case:second\nzentinel version\n```\n";
    const doc = [_]dc.Doc{.{ .file = "docs/x.md", .source = src }};
    // `--file ./docs/x.md` and `docs/x.md` name one document, so the case's
    // own `source_ref` (docs/x.md:5:second) must be reachable through the
    // same spellings. The file part was compared byte for byte, so
    // `./docs/x.md:5` was "case not found".
    for ([_][]const u8{ "./docs/x.md:5", "docs//x.md:5", "docs/./x.md:5:second" }) |ref| {
        const out = try dc.runDocs(a, .{ .format = .json, .case_ref = ref }, &doc, obs(), depsOf(&rec, &plans));
        try expectEqual(@as(u64, 1), out.report.summary.total);
        try expectEqualStrings("docs/x.md:5:second", out.report.cases[0].source_ref);
    }
    try std.testing.expectError(error.CaseNotFound, dc.runDocs(a, .{ .case_ref = "./docs/x.md:3" }, &doc, obs(), depsOf(&rec, &plans)));
}
