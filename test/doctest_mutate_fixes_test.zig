//! Regression tests for `zentinel doctest --mutate` (doctest_command.runMutate):
//! the normal doctest pass runs first and gates mutation, its cases and counts
//! are in the report, the run metadata is real, and before/after pairs are
//! validated.
const std = @import("std");
const zentinel = @import("zentinel");
const dc = zentinel.doctest_command;
const dreport = zentinel.doctest.report;
const me = zentinel.doctest.mutation_experiment;
const workspace = zentinel.doctest.workspace;
const proc = zentinel.runner;
const Invocation = zentinel.doctest.runner.Invocation;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn outcome(code: i64, stdout: []const u8, stderr: []const u8) proc.RawOutcome {
    return .{ .exit_code = code, .timed_out = false, .crashed = false, .duration_ms = 0, .stdout = stdout, .stderr = stderr };
}

/// Normal-pass executor: `zentinel ...` commands fail when `cli_fails`, Zig
/// commands pass and print `zig_stderr`.
const Normal = struct {
    cli_fails: bool = false,
    zig_stderr: []const u8 = "All 1 tests passed.\n",
    calls: usize = 0,

    fn run(ctx: *anyopaque, inv: Invocation) proc.RawOutcome {
        const self: *Normal = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        if (std.mem.eql(u8, inv.argv[0], "zentinel")) {
            return if (self.cli_fails) outcome(1, "", "error: boom\n") else outcome(0, "ok\n", "");
        }
        return outcome(0, "", self.zig_stderr);
    }

    fn materialize(ctx: *anyopaque, plan: workspace.Plan) workspace.MaterializeError!void {
        _ = ctx;
        _ = plan;
    }
};

/// Mutation-pass snippet runner: a snippet mutated to `a - b` fails its test
/// (killed); anything else passes (the original, and surviving mutants).
const Snippets = struct {
    calls: usize = 0,

    fn run(ctx: *anyopaque, mutated: []const u8) proc.RawOutcome {
        const self: *Snippets = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        const broke = std.mem.find(u8, mutated, "return a - b") != null;
        return outcome(if (broke) 1 else 0, "", if (broke) "1 failed.\n" else "");
    }
};

fn observation() dc.Observation {
    return .{
        .run_id = "doctest_run_19b2c3d4e5f_00aa11bb22cc33dd",
        .started_at = "2026-01-02T03:04:05Z",
        .zentinel_version = "9.9.9",
        .zig_version = "0.17.1",
        .project_root = "<project>",
        .command = "zentinel doctest --mutate --file docs/m.md",
    };
}

fn runMutate(a: std.mem.Allocator, normal: *Normal, snippets: *Snippets, src: []const u8) !dc.MutateOutput {
    return dc.runMutate(a, "docs/m.md", src, observation(), .{
        .executor = .{ .ctx = normal, .runFn = Normal.run },
        .provider = .{ .ctx = normal, .materializeFn = Normal.materialize },
    }, .{ .ctx = snippets, .runFn = Snippets.run });
}

const add_test =
    \\```zig test
    \\const std = @import("std");
    \\
    \\fn add(a: i32, b: i32) i32 {
    \\    return a + b;
    \\}
    \\
    \\test "add is correct" {
    \\    try std.testing.expect(add(2, 3) == 5);
    \\}
    \\```
    \\
;

fn ordinaryCount(cases: []const dc.MutateCase) usize {
    var n: usize = 0;
    for (cases) |c| {
        if (c == .ordinary) n += 1;
    }
    return n;
}

test "doctest --mutate runs the normal doctests, reports them, and fails when one fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = "# Doc\n\n```bash cli\nzentinel check\n```\n\n## Example\n\n" ++ add_test;
    var normal = Normal{ .cli_fails = true };
    var snippets = Snippets{};
    const out = try runMutate(a, &normal, &snippets, src);

    // The failing CLI example used to be ignored entirely: `--mutate` reported
    // `summary.total = 0` and exited 0.
    try expectEqual(@as(u8, 1), out.exit_code);
    try expectEqual(@as(u64, 2), out.report.summary.total);
    try expectEqual(@as(u64, 1), out.report.summary.failed);
    try expectEqual(@as(u64, 1), out.report.summary.passed);
    try expectEqual(@as(usize, 2), ordinaryCount(out.report.cases));
    // The passing `zig test` example is still mutated.
    try expect(out.report.summary.mutation.total >= 1);
    try expectEqual(@as(u64, 1), out.report.summary.mutation.killed);
    try expectEqual(out.report.cases.len, 2 + out.report.summary.mutation.total);
}

test "doctest --mutate exits 0 when every normal doctest passes, survivors included" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var normal = Normal{};
    var snippets = Snippets{};
    const out = try runMutate(a, &normal, &snippets, add_test);
    try expectEqual(@as(u8, 0), out.exit_code);
    try expectEqual(@as(u64, 1), out.report.summary.passed);
    try expect(out.report.summary.mutation.total >= 1);
}

test "a zig test whose expectation fails is not mutated" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The snippet itself passes `zig test`; only its expectation block fails.
    // The mutation pass used to look at the snippet alone and mutate it.
    const src = add_test ++ "\n```text output contains\nthis line is never printed\n```\n";
    var normal = Normal{};
    var snippets = Snippets{};
    const out = try runMutate(a, &normal, &snippets, src);

    try expectEqual(@as(u8, 1), out.exit_code);
    try expectEqual(@as(u64, 1), out.report.summary.failed);
    try expectEqual(@as(u64, 1), out.report.summary.mutation.total);
    try expectEqual(@as(u64, 1), out.report.summary.mutation.skipped);
    try expectEqual(@as(usize, 0), snippets.calls);
    const m = out.report.cases[1].mutation;
    try expectEqualStrings("skipped", m.status);
    try expectEqualStrings("normal_doctest_did_not_pass", m.mutation.runner_evidence.skip_reason.?);
    // A mutation entry copies every grouped block ref, not only the anchor.
    try expectEqual(@as(usize, 2), m.block_refs.len);
    try expectEqualStrings("docs/m.md:13", m.block_refs[1]);
}

test "a mutation-aware report records the real run, not placeholder metadata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var normal = Normal{};
    var snippets = Snippets{};
    const out = try runMutate(a, &normal, &snippets, add_test);
    // These were hard-coded: id "doctest_mutation_run", version "0.0.0",
    // started_at 1970-01-01, command "zentinel doctest --mutate".
    try expectEqualStrings("doctest_run_19b2c3d4e5f_00aa11bb22cc33dd", out.report.run.id);
    try expectEqualStrings("9.9.9", out.report.run.zentinel_version);
    try expectEqualStrings("2026-01-02T03:04:05Z", out.report.run.started_at);
    try expectEqualStrings("zentinel doctest --mutate --file docs/m.md", out.report.run.command);
}

test "mutation-aware cases are ordered by line, each ordinary case before its mutants" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Three independent examples; with id-only ordering their mutants
    // interleave by hash instead of following the document.
    const second = try std.mem.replaceOwned(u8, a, add_test, "add", "sum");
    const third = try std.mem.replaceOwned(u8, a, add_test, "add", "plus");
    const src = try std.mem.concat(a, u8, &.{ add_test, "\n# Two\n\n", second, "\n# Three\n\n", third });
    var normal = Normal{};
    var snippets = Snippets{};
    const out = try runMutate(a, &normal, &snippets, src);

    var last_line: u32 = 0;
    var ordinary_seen: usize = 0;
    for (out.report.cases) |c| {
        const line = switch (c) {
            inline else => |v| v.line_start,
        };
        try expect(line >= last_line);
        if (c == .ordinary) {
            // The first entry at a new line is the ordinary case.
            try expect(line > last_line);
            ordinary_seen += 1;
        } else {
            try expectEqual(last_line, line);
        }
        last_line = line;
    }
    try expectEqual(@as(usize, 3), ordinary_seen);
}

test "doctest --mutate validates before/after pairs; a normal run leaves them skipped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\```zig before
        \\fn add(a: i32, b: i32) i32 {
        \\    return a + b;
        \\}
        \\```
        \\
        \\```zig after
        \\fn add(a: i32, b: i32) i32 {
        \\    return a - b;
        \\}
        \\```
        \\
        \\# Not a mutation any stable operator produces
        \\
        \\```zig before
        \\fn add(a: i32, b: i32) i32 {
        \\    return a + b;
        \\}
        \\```
        \\
        \\```zig after
        \\fn add(a: i32, b: i32) i32 {
        \\    return a + b + 1;
        \\}
        \\```
        \\
    ;
    var normal = Normal{};
    var snippets = Snippets{};
    const out = try runMutate(a, &normal, &snippets, src);
    try expectEqual(@as(u8, 1), out.exit_code);
    try expectEqual(@as(usize, 2), out.report.cases.len);
    const good = out.report.cases[0].ordinary;
    const drift = out.report.cases[1].ordinary;
    try expectEqual(dreport.CaseKind.mutation, good.kind);
    try expectEqual(dreport.Status.passed, good.status);
    try expectEqual(dreport.Status.failed, drift.status);
    try expectEqualStrings("ZNTL_DOCTEST_SNAPSHOT_MISMATCH", drift.diagnostics[0].code);
    try expect(good.command == null and good.result == null);
    // Nothing is executed for a pair.
    try expectEqual(@as(usize, 0), normal.calls);
    try expectEqual(@as(usize, 0), snippets.calls);

    const plain = try dc.run(a, .{ .format = .json }, "docs/m.md", src, observation(), .{
        .executor = .{ .ctx = &normal, .runFn = Normal.run },
        .provider = .{ .ctx = &normal, .materializeFn = Normal.materialize },
    });
    for (plain.report.cases) |c| try expectEqual(dreport.Status.skipped, c.status);
    try expectEqual(@as(u8, 0), plain.exit_code);
}

test "doctest --mutate reports invalid blocks and fails" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = add_test ++ "\n# Orphan\n\n```json expected\n{}\n```\n";
    var normal = Normal{};
    var snippets = Snippets{};
    const out = try runMutate(a, &normal, &snippets, src);
    try expectEqual(@as(u8, 1), out.exit_code);
    try expectEqual(@as(u64, 1), out.report.summary.invalid);
    try expectEqual(@as(u64, 2), out.report.summary.total);
}

test "the mutation-aware JSON keeps ordinary and mutation entries in their own shapes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var normal = Normal{};
    var snippets = Snippets{};
    const out = try runMutate(a, &normal, &snippets, add_test);
    const json = try dc.mutateToJson(a, out.report);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    try expectEqualStrings("zentinel.doctest.report.v1", parsed.object.get("schema_version").?.string);
    const summary = parsed.object.get("summary").?.object;
    try expectEqual(@as(i64, 1), summary.get("total").?.integer);
    try expect(summary.get("mutation").?.object.get("total").?.integer >= 1);
    const cases = parsed.object.get("cases").?.array.items;
    try expect(cases.len >= 2);
    for (cases) |c| {
        const id = c.object.get("id").?.string;
        if (std.mem.startsWith(u8, id, "dm_")) {
            try expectEqualStrings("mutation", c.object.get("kind").?.string);
            const m = c.object.get("mutation").?.object;
            try expect(std.mem.startsWith(u8, m.get("doctest_case_id").?.string, "dt_"));
        } else {
            try expect(std.mem.startsWith(u8, id, "dt_"));
            try expectEqualStrings("zig_test", c.object.get("kind").?.string);
            try expect(c.object.get("mutation") == null);
            try expectEqualStrings("passed", c.object.get("status").?.string);
        }
    }
}

fn mutationCases(a: std.mem.Allocator, cases: []const dc.MutateCase) ![]const me.StableMutationCase {
    var out: std.ArrayList(me.StableMutationCase) = .empty;
    for (cases) |c| switch (c) {
        .mutation => |m| try out.append(a, m),
        .ordinary => {},
    };
    return out.items;
}

test "regression: mutated_diff shows whole source lines, so two mutants on one line differ" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Both `>` of this line used to be reported as the same `["- >", "+ >="]`,
    // with the same doc_line, so the reader could not tell which one survived.
    const src =
        \\```zig test
        \\const std = @import("std");
        \\
        \\fn inRange(x: u32, lo: u32, hi: u32) bool {
        \\    return x > lo and hi > x;
        \\}
        \\
        \\test "in range" {
        \\    try std.testing.expect(inRange(5, 1, 9));
        \\}
        \\```
        \\
    ;
    var normal = Normal{};
    var snippets = Snippets{};
    const out = try runMutate(a, &normal, &snippets, src);
    var seen_first = false;
    var seen_second = false;
    for (try mutationCases(a, out.report.cases)) |m| {
        const diff = m.mutation.mutated_diff;
        if (!std.mem.eql(u8, m.mutation.operator, "comparison_boundary")) continue;
        try expectEqual(@as(usize, 2), diff.len);
        // The whole line, without the snippet's indentation.
        try expectEqualStrings("- return x > lo and hi > x;", diff[0]);
        if (std.mem.eql(u8, diff[1], "+ return x >= lo and hi > x;")) seen_first = true;
        if (std.mem.eql(u8, diff[1], "+ return x > lo and hi >= x;")) seen_second = true;
    }
    try expect(seen_first);
    try expect(seen_second);
}

/// Snippet runner that "runs" the label example: it evaluates
/// `label(<arg>)` against the snippet's `if (n <op> <k>)` and prints the
/// result the way `std.debug.print` would (on stderr), then passes.
const LabelPrinter = struct {
    calls: usize = 0,
    buf: [64]u8 = undefined,

    fn run(ctx: *anyopaque, mutated: []const u8) proc.RawOutcome {
        const self: *LabelPrinter = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        const cond = std.mem.find(u8, mutated, "return if (n ").? + "return if (n ".len;
        const op_end = std.mem.findScalarPos(u8, mutated, cond, ' ').?;
        const op = mutated[cond..op_end];
        const k_end = std.mem.findScalarPos(u8, mutated, op_end + 1, ')').?;
        const k = std.fmt.parseInt(u32, mutated[op_end + 1 .. k_end], 10) catch unreachable;
        const call = std.mem.find(u8, mutated, ".{label(").? + ".{label(".len;
        const arg_end = std.mem.findScalarPos(u8, mutated, call, ')').?;
        const n = std.fmt.parseInt(u32, mutated[call..arg_end], 10) catch unreachable;
        const big = if (std.mem.eql(u8, op, ">")) n > k else if (std.mem.eql(u8, op, ">=")) n >= k else if (std.mem.eql(u8, op, "<")) n < k else n <= k;
        const out = std.fmt.bufPrint(&self.buf, "label={s}\nAll 1 tests passed.\n", .{if (big) "big" else "small"}) catch unreachable;
        return outcome(0, "", out);
    }
};

test "regression: --mutate kills a mutant whose output no longer matches the example's expectation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The snippet's own test asserts nothing about `label`; the documented
    // output does. `n > 3` -> `n >= 3` prints `label=big`, which the
    // expectation rejects, yet the mutant was reported as survived because
    // the mutation pass never looked at expectation blocks.
    const src =
        \\```zig test case:printer
        \\const std = @import("std");
        \\
        \\fn label(n: u32) []const u8 {
        \\    return if (n > 3) "big" else "small";
        \\}
        \\
        \\test "prints" {
        \\    std.debug.print("label={s}\n", .{label(3)});
        \\    try std.testing.expect(true);
        \\}
        \\```
        \\
        \\```text output contains case:printer
        \\label=small
        \\```
        \\
    ;
    var normal = Normal{ .zig_stderr = "label=small\nAll 1 tests passed.\n" };
    var printer = LabelPrinter{};
    const out = try dc.runMutate(a, "docs/m.md", src, observation(), .{
        .executor = .{ .ctx = &normal, .runFn = Normal.run },
        .provider = .{ .ctx = &normal, .materializeFn = Normal.materialize },
    }, .{ .ctx = &printer, .runFn = LabelPrinter.run });
    try expectEqual(@as(u8, 0), out.exit_code);
    try expectEqual(@as(u64, 1), out.report.summary.passed);

    var boundary_killed = false;
    for (try mutationCases(a, out.report.cases)) |m| {
        const diff = m.mutation.mutated_diff;
        if (diff.len == 2 and std.mem.eql(u8, diff[1], "+ return if (n >= 3) \"big\" else \"small\";")) {
            try expectEqualStrings("killed", m.status);
            const ev = m.mutation.runner_evidence;
            try expectEqualStrings("test_failure", ev.failure_kind);
            // The evidence names the expectation that rejected the output.
            try expect(std.mem.find(u8, ev.failure_summary, "ZNTL_DOCTEST_SNAPSHOT_MISMATCH") != null);
            try expect(std.mem.find(u8, ev.failure_summary, "docs/m.md:14:printer") != null);
            boundary_killed = true;
        }
        // A mutant whose output still matches survives.
        if (diff.len == 2 and std.mem.eql(u8, diff[1], "+ return if (n > 4) \"big\" else \"small\";")) {
            try expectEqualStrings("survived", m.status);
        }
    }
    try expect(boundary_killed);
}

test "regression: --mutate does not generate a mutant AstGen rejects, as run does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `x orelse d` -> `x orelse unreachable` leaves the parameter `d` unused,
    // which Zig rejects before semantic analysis. `run` and `list-mutants`
    // drop that candidate (docs/MUTATOR_SPEC.md "Uncompilable candidates");
    // `--mutate` generated it and reported a guaranteed compile_error.
    const src =
        \\```zig test
        \\const std = @import("std");
        \\fn pick(x: ?u8, d: u8) u8 {
        \\    return x orelse d;
        \\}
        \\test "pick" {
        \\    try std.testing.expectEqual(@as(u8, 7), pick(null, 7));
        \\}
        \\```
        \\
        \\The same mutation, documented as a before/after pair, is not one
        \\zentinel makes either.
        \\
        \\```zig before
        \\fn pick(x: ?u8, d: u8) u8 {
        \\    return x orelse d;
        \\}
        \\```
        \\
        \\```zig after
        \\fn pick(x: ?u8, d: u8) u8 {
        \\    return x orelse unreachable;
        \\}
        \\```
        \\
    ;
    var normal = Normal{};
    var snippets = Snippets{};
    const out = try runMutate(a, &normal, &snippets, src);
    for (try mutationCases(a, out.report.cases)) |m| {
        try expect(!std.mem.eql(u8, m.mutation.operator, "optional_orelse_unreachable"));
    }
    var pair_seen = false;
    for (out.report.cases) |c| switch (c) {
        .ordinary => |o| if (o.kind == .mutation) {
            try expectEqual(dreport.Status.failed, o.status);
            pair_seen = true;
        },
        .mutation => {},
    };
    try expect(pair_seen);
}

test "regression: std.debug.assert, return error and an expectation block are behavioral assertions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Each of these examples fails when the code it documents is wrong, but
    // only `try` and `expect*` were counted, so they were skipped as
    // `no_behavioral_assertion` and never mutated.
    const examples = [_][]const u8{
        \\```zig test
        \\const std = @import("std");
        \\fn inc(x: u32) u32 {
        \\    return x + 1;
        \\}
        \\test "inc" {
        \\    std.debug.assert(inc(3) == 4);
        \\}
        \\```
        \\
        ,
        \\```zig test
        \\fn inc(x: u32) u32 {
        \\    return x + 1;
        \\}
        \\test "inc" {
        \\    if (inc(3) != 4) return error.WrongResult;
        \\}
        \\```
        \\
        ,
        \\```zig test
        \\const std = @import("std");
        \\fn inc(x: u32) u32 {
        \\    return x + 1;
        \\}
        \\test "inc" {
        \\    std.debug.print("{d}\n", .{inc(3)});
        \\}
        \\```
        \\
        \\```text output contains
        \\4
        \\```
        \\
    };
    for (examples, 0..) |src, n| {
        var normal = Normal{ .zig_stderr = "4\nAll 1 tests passed.\n" };
        var snippets = Snippets{};
        const printing = struct {
            fn run(ctx: *anyopaque, mutated: []const u8) proc.RawOutcome {
                _ = ctx;
                _ = mutated;
                return outcome(0, "", "4\nAll 1 tests passed.\n");
            }
        };
        const out = try dc.runMutate(a, "docs/m.md", src, observation(), .{
            .executor = .{ .ctx = &normal, .runFn = Normal.run },
            .provider = .{ .ctx = &normal, .materializeFn = Normal.materialize },
        }, .{ .ctx = &snippets, .runFn = printing.run });
        for (try mutationCases(a, out.report.cases)) |m| {
            if (m.mutation.runner_evidence.skip_reason) |reason| {
                std.debug.print("example {d} skipped: {s}\n", .{ n, reason });
                return error.TestUnexpectedResult;
            }
        }
        try expect(out.report.summary.mutation.total >= 1);
    }

    // A test that asserts nothing is still skipped.
    const weak =
        \\```zig test
        \\fn inc(x: u32) u32 {
        \\    return x + 1;
        \\}
        \\test "inc" {
        \\    _ = inc(3);
        \\}
        \\```
        \\
    ;
    var normal = Normal{};
    var snippets = Snippets{};
    const out = try runMutate(a, &normal, &snippets, weak);
    const m = (try mutationCases(a, out.report.cases))[0];
    try expectEqualStrings("no_behavioral_assertion", m.mutation.runner_evidence.skip_reason.?);
}

fn notStarted(err_name: []const u8) proc.RawOutcome {
    return .{ .exit_code = null, .timed_out = false, .crashed = false, .spawn_error = err_name, .duration_ms = 0, .stdout = "", .stderr = "" };
}

/// Normal-pass executor whose commands can never be started (the program is
/// missing, no processes are left).
const Unstartable = struct {
    fn run(ctx: *anyopaque, inv: Invocation) proc.RawOutcome {
        _ = ctx;
        _ = inv;
        return notStarted("FileNotFound");
    }
};

test "regression: a doctest whose command cannot be started is invalid, not failed or a compile error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A CLI example, a `zig test` example and a compile-pass `zig` example.
    // None of them ran, so none says anything about the documentation: they
    // were `failed`, `failed` and `compile_error`.
    const src = "# Doc\n\n```bash cli\nzentinel check\n```\n\n" ++ add_test ++
        "\n```zig\nfn one() u8 {\n    return 1;\n}\n```\n";
    var normal = Normal{};
    var snippets = Snippets{};
    const out = try dc.runMutate(a, "docs/m.md", src, observation(), .{
        .executor = .{ .ctx = &normal, .runFn = Unstartable.run },
        .provider = .{ .ctx = &normal, .materializeFn = Normal.materialize },
    }, .{ .ctx = &snippets, .runFn = Snippets.run });

    try expectEqual(@as(u8, 1), out.exit_code);
    try expectEqual(@as(u64, 3), out.report.summary.total);
    try expectEqual(@as(u64, 3), out.report.summary.invalid);
    try expectEqual(@as(u64, 0), out.report.summary.failed);
    try expectEqual(@as(u64, 0), out.report.summary.compile_error);
    for (out.report.cases) |c| switch (c) {
        .ordinary => |o| {
            try expectEqual(dreport.Status.invalid, o.status);
            try expectEqual(@as(usize, 1), o.diagnostics.len);
            try expectEqualStrings("ZNTL_DOCTEST_WORKSPACE_FAILED", o.diagnostics[0].code);
            // The message names the program and the error.
            try expect(std.mem.find(u8, o.diagnostics[0].message, "FileNotFound") != null);
        },
        .mutation => {},
    };
    // The `zig test` example did not pass, so none of its mutants ran.
    try expectEqual(@as(usize, 0), snippets.calls);
}

/// Mutation-pass snippet runner that runs the unmutated snippet but cannot
/// start a mutated one.
const MutantsUnstartable = struct {
    fn run(ctx: *anyopaque, mutated: []const u8) proc.RawOutcome {
        _ = ctx;
        if (std.mem.find(u8, mutated, "return a + b;") != null and std.mem.find(u8, mutated, "add(2, 3) == 5") != null) {
            return outcome(0, "", "All 1 tests passed.\n");
        }
        return notStarted("SystemResources");
    }
};

test "regression: a doctest mutant that cannot be started is invalid, never killed or a compiler crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var normal = Normal{};
    var runner = MutantsUnstartable{};
    const out = try dc.runMutate(a, "docs/m.md", add_test, observation(), .{
        .executor = .{ .ctx = &normal, .runFn = Normal.run },
        .provider = .{ .ctx = &normal, .materializeFn = Normal.materialize },
    }, .{ .ctx = &runner, .runFn = MutantsUnstartable.run });

    const mutation = out.report.summary.mutation;
    try expect(mutation.total >= 1);
    // A command that never ran used to count as a kill.
    try expectEqual(@as(u64, 0), mutation.killed);
    try expectEqual(@as(u64, 0), mutation.compiler_crash);
    try expectEqual(mutation.total, mutation.invalid);
    for (try mutationCases(a, out.report.cases)) |m| {
        try expectEqualStrings("invalid", m.status);
        const ev = m.mutation.runner_evidence;
        try expectEqualStrings("invalid", ev.status);
        try expectEqualStrings("invalid", ev.failure_kind);
        try expectEqual(@as(?i64, null), ev.exit_code);
        try expect(m.mutation.survivor_ref == null);
        try expect(std.mem.find(u8, ev.failure_summary, "ZNTL_DOCTEST_WORKSPACE_FAILED") != null);
        try expect(std.mem.find(u8, ev.failure_summary, "SystemResources") != null);
    }
    try expectEqual(@as(u8, 0), out.exit_code);
}
