//! Regression tests for doctest expectation matching and output normalization
//! (the matcher and normalizer fixes from the doctest audit).
const std = @import("std");
const zentinel = @import("zentinel");
const matcher = zentinel.doctest.matcher;
const normalizer = zentinel.doctest.normalizer;
const workspace = zentinel.doctest.workspace;
const dreport = zentinel.doctest.report;
const dc = zentinel.doctest_command;
const proc = zentinel.runner;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn norm(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    return normalizer.normalize(a, text, .{});
}

// --- regex expectations -------------------------------------------------------

test "a regex block's final newline is not part of the pattern" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Fence content always ends with a newline. It used to be compiled into the
    // pattern, so the match needed a newline exactly where the pattern stopped.
    try expect(try matcher.match(a, .regex, "zentinel \\d+\n", "zentinel 0.1.0\n"));
    try expect(try matcher.match(a, .regex, "mutants: \\d+\n", "mutants: 12 (3 survived)\n"));
    try expect(!try matcher.match(a, .regex, "mutants: \\d+ killed\n", "mutants: 12 (3 survived)\n"));
}

test "a trailing $ in a regex block anchors at the end of the output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The `$` was followed by the fence newline, so it compiled as a literal.
    try expect(try matcher.match(a, .regex, "^zentinel \\d+\\.\\d+\\.\\d+$\n", "zentinel 0.1.0\n"));
    try expect(try matcher.match(a, .regex, "^zentinel \\d+\\.\\d+\\.\\d+$\n", "zentinel 0.1.0"));
    try expect(!try matcher.match(a, .regex, "^zentinel \\d+$\n", "zentinel 0.1.0\n"));
    // `$` is the end of the whole output, not of a line.
    try expect(!try matcher.match(a, .regex, "^zentinel 0\\.1\\.0$\n", "zentinel 0.1.0\nzig 0.17.1\n"));
    try expect(try matcher.match(a, .regex, "zig 0\\.17\\.1$\n", "zentinel 0.1.0\nzig 0.17.1\n"));
}

test "a regex block in a CRLF document matches LF output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expect(try matcher.match(a, .regex, "^ok$\r\n", "ok\n"));
    try expect(try matcher.match(a, .regex, "first\r\nsecond \\d\r\n", "first\nsecond 2\n"));
}

test "an empty regex block only matches empty output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expect(try matcher.match(a, .regex, "\n", "\n"));
    try expect(!try matcher.match(a, .regex, "\n", "anything\n"));
}

const Fixed = struct {
    stdout: []const u8,

    fn run(ctx: *anyopaque, inv: zentinel.doctest.runner.Invocation) proc.RawOutcome {
        _ = inv;
        const self: *Fixed = @ptrCast(@alignCast(ctx));
        return .{ .exit_code = 0, .timed_out = false, .crashed = false, .duration_ms = 1, .stdout = self.stdout, .stderr = "" };
    }

    fn materialize(ctx: *anyopaque, plan: workspace.Plan) workspace.MaterializeError!void {
        _ = ctx;
        _ = plan;
    }
};

test "an anchored regex expectation passes through the doctest command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const doc =
        \\```bash cli
        \\zentinel check
        \\```
        \\
        \\```text output regex
        \\^config: ok \(\d+ files\)$
        \\```
        \\
    ;
    var fixed = Fixed{ .stdout = "config: ok (12 files)\n" };
    const out = try dc.run(a, .{ .format = .json }, "doc.md", doc, .{
        .run_id = "doctest_run_18f_00aa11bb22cc33dd",
        .started_at = "2026-01-01T00:00:00Z",
        .zentinel_version = "0.0.0",
        .zig_version = "0.17.1",
        .project_root = "<project>",
        .command = "zentinel doctest --file doc.md --format json",
    }, .{
        .executor = .{ .ctx = &fixed, .runFn = Fixed.run },
        .provider = .{ .ctx = &fixed, .materializeFn = Fixed.materialize },
    });
    try expectEqual(dreport.Status.passed, out.report.cases[0].status);
    try expectEqual(@as(u8, 0), out.exit_code);
}

// --- regex engine bounds ------------------------------------------------------

test "a pattern with thousands of quantifiers is rejected instead of overflowing the stack" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tokens = 200_000;
    const pattern = try a.alloc(u8, 2 * tokens);
    for (0..tokens) |i| {
        pattern[2 * i] = 'a';
        pattern[2 * i + 1] = '?';
    }
    // The search recursed once per token, so enough optional tokens crashed
    // the process. Over the quantifier bound the pattern simply does not match.
    try expect(!try matcher.match(a, .regex, pattern, "aaaa"));
}

test "a long literal pattern matches without recursing per character" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try a.alloc(u8, 400_000);
    @memset(text, 'x');
    try expect(try matcher.match(a, .regex, text, text));
}

test "a regex is found at the end of megabytes of output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The fixed step budget was spent on start positions alone, so a match
    // past the first million bytes was reported as a mismatch.
    var text: std.ArrayList(u8) = .empty;
    try text.appendNTimes(a, '.', 2 << 20);
    try text.appendSlice(a, "summary: 3 survived\n");
    try expect(try matcher.match(a, .regex, "summary: \\d+ survived$\n", text.items));
}

// --- JSON subset --------------------------------------------------------------

test "json subset arrays match the leading elements in order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Pins the documented rule (docs/DOCTEST_BLOCK_FORMATS.md `json expected`):
    // objects may omit keys, arrays stay order-sensitive and may omit only
    // trailing elements.
    try expect(try matcher.match(a, .json_subset, "{\"m\":[{\"id\":1}]}", "{\"m\":[{\"id\":1,\"x\":0},{\"id\":2}],\"n\":0}"));
    try expect(!try matcher.match(a, .json_subset, "{\"m\":[{\"id\":2}]}", "{\"m\":[{\"id\":1},{\"id\":2}]}"));
    try expect(!try matcher.match(a, .json_subset, "[1,2,3]", "[1,2]"));
}

// --- normalizer ---------------------------------------------------------------

test "normalizer only treats /tmp/ as a temp directory at the start of a path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A project directory named `tmp` is not the OS temp directory.
    try expectEqualStrings("src/tmp/a.zig:1:1: error: x", try norm(a, "src/tmp/a.zig:1:1: error: x"));
    try expectEqualStrings("<project>/tmp/a.zig", try norm(a, "<project>/tmp/a.zig"));
    try expectEqualStrings("./tmp/out.json", try norm(a, "./tmp/out.json"));
    try expectEqualStrings("a/var/folders/x", try norm(a, "a/var/folders/x"));
    // Real temp paths are still rewritten.
    try expectEqualStrings("wrote <tmp>", try norm(a, "wrote /tmp/zentinel/work"));
    try expectEqualStrings("--out=<tmp>", try norm(a, "--out=/tmp/zentinel/work"));
    try expectEqualStrings("\"<tmp>\"", try norm(a, "\"/private/var/folders/ab/T/x\""));
    try expectEqualStrings("<tmp>:5:9: error", try norm(a, "/tmp/z/out.zig:5:9: error"));
}

test "normalizer replaces whole run ids, nonce included, with <run-id>" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The nonce after the second underscore used to survive normalization.
    try expectEqualStrings("id <run-id> done", try norm(a, "id doctest_run_19b2c3d4e5f_00aa11bb22cc33dd done"));
    try expectEqualStrings("\"id\": \"<run-id>\"", try norm(a, "\"id\": \"run_19b2c3d4e5f_00aa11bb22cc33dd\""));
    try expectEqualStrings("<run-id>", try norm(a, "doctest_run_01hr7pc9qdyj2f3d7z7me3x1rk"));
    // Not run ids: ordinary identifiers that start with `run_`.
    try expectEqualStrings("run_tests ok", try norm(a, "run_tests ok"));
    try expectEqualStrings("run_19b_00aa", try norm(a, "run_19b_00aa"));
    try expectEqualStrings("dry_run_19b2c3d4e5f_00aa11bb22cc33dd", try norm(a, "dry_run_19b2c3d4e5f_00aa11bb22cc33dd"));
}

test "normalizer collapses a per-run workspace path to one placeholder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try workspace.workspaceDir(a, "doctest_run_19b2c3d4e5f_00aa11bb22cc33dd", "dt_x", "const a = 1;\n", "0.17.1");
    const line = try a.print("{s}/src/doctest.zig:1:1: error: x", .{dir});
    try expectEqualStrings(".zig-cache/zentinel/doctest/<workspace>/src/doctest.zig:1:1: error: x", try norm(a, line));
    // Idempotent: normalized text normalizes to itself.
    const once = try norm(a, "doctest_run_19b2c3d4e5f_00aa11bb22cc33dd at /tmp/x in .zig-cache/zentinel/doctest/doctest_run_1_00aa11bb22cc33dd/abc");
    try expectEqualStrings(once, try norm(a, once));
    try expectEqualStrings("<run-id> at <tmp> in .zig-cache/zentinel/doctest/<workspace>", once);
}

test "normalizer masks a panic's thread id, the test runner's seed and frame addresses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Each differs between runs of the same test.
    try expectEqualStrings("1/1 t...thread <tid> panic: boom", try norm(a, "1/1 t...thread 9249 panic: boom"));
    try expectEqualStrings("test --seed=<seed>\n", try norm(a, "test --seed=0x5e469035\n"));
    try expectEqualStrings("src/doctest.zig:2:46: 0x<addr> in idx (doctest.zig)", try norm(a, "src/doctest.zig:2:46: 0x124eee7 in idx (doctest.zig)"));
    // Only those shapes: a program's own numbers and hex values are kept.
    try expectEqualStrings("thread 4 started", try norm(a, "thread 4 started"));
    try expectEqualStrings("value: 0x1f", try norm(a, "value: 0x1f"));
    try expectEqualStrings("mythread 12 panic:", try norm(a, "mythread 12 panic:"));
    try expectEqualStrings("--seed=42", try norm(a, "--seed=42"));
    // Idempotent.
    const once = try norm(a, "thread 7 panic: x\nf.zig:1:1: 0xabc in f (f.zig)\n--seed=0x1");
    try expectEqualStrings(once, try norm(a, once));
}

test "regression: the normalizer rewrites only durations the spec lists and never a year, version or time of day" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Not durations: a decade, a whole-second count, a version ending in s,
    // a number glued to a word, and an ISO date-time (the spec lists no
    // timestamp rule, so a time a program prints is part of its output).
    for ([_][]const u8{
        "the 1990s were loud",
        "wait 5s",
        "zig 0.17.1s",
        "version 1.2.3ms",
        "v2ms x12ms 3ms_total 12.ms",
        "at 2026-12-11T07:45:00Z and 2026-12-11T07:45:00.5+01:00",
    }) |text| try expectEqualStrings(text, try norm(a, text));
    // Durations: an integer or decimal count of ns, us or ms, and a decimal
    // count of seconds, standing as their own word.
    try expectEqualStrings("test 1 pass <duration> MaxRSS:1M", try norm(a, "test 1 pass 12ms MaxRSS:1M"));
    try expectEqualStrings("<duration>, <duration>, <duration>, <duration>.", try norm(a, "500ns, 3us, 1.25ms, 0.5s."));
    try expectEqualStrings("(<duration>)", try norm(a, "(1.5s)"));
}
