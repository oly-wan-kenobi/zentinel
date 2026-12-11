const std = @import("std");
const zentinel = @import("zentinel");
const runner = zentinel.runner;
const report = zentinel.report;
const command = zentinel.command;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const command_snapshot = @embedFile("fixtures/runner/baseline_command.json");

fn outcome(exit: ?i64, timed_out: bool, crashed: bool, stdout: []const u8, stderr: []const u8) runner.RawOutcome {
    return .{ .exit_code = exit, .timed_out = timed_out, .crashed = crashed, .duration_ms = 0, .stdout = stdout, .stderr = stderr };
}

/// Deterministic mock executor: returns programmed outcomes in order without
/// spawning any process (tests do not depend on machine-specific commands).
const Mock = struct {
    outcomes: []const runner.RawOutcome,
    next: usize = 0,

    fn run(ctx: *anyopaque, argv: []const []const u8) runner.RawOutcome {
        _ = argv;
        const self: *Mock = @ptrCast(@alignCast(ctx));
        const o = self.outcomes[self.next];
        self.next += 1;
        return o;
    }
    fn exec(self: *Mock) runner.Executor {
        return .{ .ctx = self, .runFn = Mock.run };
    }
};

test "passing baseline command classifies as passed with structured evidence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const outs = [_]runner.RawOutcome{outcome(0, false, false, "", "")};
    var mock = Mock{ .outcomes = &outs };
    const res = try runner.runBaseline(a, mock.exec(), &.{"zig build test"}, "<project>");

    try expectEqual(report.BaselineStatus.passed, res.status);
    try expectEqual(@as(usize, 1), res.commands.len);
    const c = res.commands[0];
    try expectEqual(report.CommandStatus.passed, c.status);
    try expectEqual(report.FailureKind.none, c.failure_kind);
    try expectEqualStrings("zig build test", c.command.original);
    try expectEqual(@as(usize, 3), c.command.argv.len);
    try expectEqual(false, c.command.shell);
    try expect(c.command.environment_policy == .minimal);
    try expect(c.phase == .baseline);
    try expect(c.skip_reason == null);
}

test "failing baseline command classifies as failed with ZNTL_RUNNER_COMMAND_FAILED" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const outs = [_]runner.RawOutcome{outcome(1, false, false, "", "boom")};
    var mock = Mock{ .outcomes = &outs };
    const res = try runner.runBaseline(a, mock.exec(), &.{"zig build test"}, "<project>");

    try expectEqual(report.BaselineStatus.failed, res.status);
    try expectEqual(report.CommandStatus.failed, res.commands[0].status);
    try expectEqual(report.FailureKind.test_failure, res.commands[0].failure_kind);
    try expectEqualStrings("ZNTL_RUNNER_COMMAND_FAILED", runner.statusCode(.failed));
}

test "baseline timeout maps to baseline failure with null exit code" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const outs = [_]runner.RawOutcome{outcome(null, true, false, "", "")};
    var mock = Mock{ .outcomes = &outs };
    const res = try runner.runBaseline(a, mock.exec(), &.{"zig build test"}, "<project>");

    try expectEqual(report.BaselineStatus.failed, res.status);
    try expectEqual(report.CommandStatus.timeout, res.commands[0].status);
    try expect(res.commands[0].timed_out);
    try expect(res.commands[0].exit_code == null);
    try expectEqualStrings("ZNTL_RUNNER_TIMEOUT", runner.statusCode(.timeout));
}

test "baseline compiler crash maps to compiler_crash, not internal error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const outs = [_]runner.RawOutcome{outcome(null, false, true, "", "panic")};
    var mock = Mock{ .outcomes = &outs };
    const res = try runner.runBaseline(a, mock.exec(), &.{"zig build test"}, "<project>");

    try expectEqual(report.BaselineStatus.failed, res.status);
    try expectEqual(report.CommandStatus.compiler_crash, res.commands[0].status);
    try expectEqual(report.FailureKind.compiler_crash, res.commands[0].failure_kind);
    try expect(res.commands[0].exit_code == null);
}

// An over-long stream keeps its beginning and its end, with one marker line for
// the middle, all within `excerpt_limit` (docs/REPORT_FORMAT.md). The excerpt
// used to be the first 4096 bytes only, which dropped a failing command's final
// summary and the last frames of a panic.
test "captured output excerpts are bounded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const big = try a.alloc(u8, 5000);
    @memset(big, 'x');
    const outs = [_]runner.RawOutcome{outcome(0, false, false, big, big)};
    var mock = Mock{ .outcomes = &outs };
    const res = try runner.runBaseline(a, mock.exec(), &.{"zig build test"}, "<project>");
    // 4096 - 32 reserved for the marker line leaves 2032 bytes for each part.
    const part = big[0..2032];
    const want = try std.mem.concat(a, u8, &.{ part, "\n[zentinel: 936 bytes omitted]\n", part });
    try expectEqualStrings(want, res.commands[0].evidence.stdout_excerpt);
    try expectEqualStrings(want, res.commands[0].evidence.stderr_excerpt);
    try expect(want.len <= runner.excerpt_limit);
}

test "captured output excerpts are bounded on UTF-8 codepoint boundaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Three-byte characters only: neither part's byte budget is a multiple of 3.
    const big = try a.alloc(u8, 3 * 2000);
    for (0..2000) |i| @memcpy(big[3 * i ..][0..3], "€");

    const outs = [_]runner.RawOutcome{outcome(0, false, false, big, big)};
    var mock = Mock{ .outcomes = &outs };
    const res = try runner.runBaseline(a, mock.exec(), &.{"zig build test"}, "<project>");
    const excerpt = res.commands[0].evidence.stdout_excerpt;
    try expect(excerpt.len <= runner.excerpt_limit);
    try expect(std.unicode.utf8ValidateSlice(excerpt));
    try expect(std.unicode.utf8ValidateSlice(res.commands[0].evidence.stderr_excerpt));
    const marker = "\n[zentinel: 1938 bytes omitted]\n";
    const at = std.mem.find(u8, excerpt, marker) orelse return error.TestExpectedMarker;
    // 677 characters before the marker and 677 after it.
    try expectEqual(@as(usize, 3 * 677), at);
    try expectEqual(@as(usize, 3 * 677), excerpt.len - at - marker.len);
}

test "regression: an over-long excerpt keeps the end of the output, cut on line boundaries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var text: std.ArrayList(u8) = .empty;
    for (0..1000) |i| try text.print(a, "line {d:0>4} of the test output\n", .{i});
    try text.appendSlice(a, "0 passed; 0 skipped; 1 failed.\n");
    const outs = [_]runner.RawOutcome{outcome(1, false, false, "", text.items)};
    var mock = Mock{ .outcomes = &outs };
    const res = try runner.runBaseline(a, mock.exec(), &.{"zig build test"}, "<project>");
    const excerpt = res.commands[0].evidence.stderr_excerpt;

    try expect(excerpt.len <= runner.excerpt_limit);
    try expect(std.mem.startsWith(u8, excerpt, "line 0000 of the test output\n"));
    // The final summary survives: the first 4096 bytes alone did not hold it.
    try expect(std.mem.endsWith(u8, excerpt, "line 0999 of the test output\n0 passed; 0 skipped; 1 failed.\n"));
    // Every line around the marker is whole, and the marker's count is exact.
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, excerpt, "\n"), '\n');
    var kept: usize = 0;
    var omitted: ?usize = null;
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "[zentinel: ")) {
            try expect(omitted == null);
            try expect(std.mem.endsWith(u8, line, " bytes omitted]"));
            omitted = try std.fmt.parseInt(usize, line["[zentinel: ".len .. line.len - " bytes omitted]".len], 10);
            continue;
        }
        try expect(std.mem.startsWith(u8, line, "line ") or std.mem.startsWith(u8, line, "0 passed;"));
        try expect(std.mem.find(u8, text.items, line) != null);
        kept += line.len + 1;
    }
    try expectEqual(text.items.len, kept + omitted.?);
}

test "excerpts of every length stay within the bound and account for every byte" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const lengths = [_]usize{ runner.excerpt_limit, runner.excerpt_limit + 1, 9999, 10_000, 99_999, 100_000, 1 << 20 };
    for (lengths) |len| {
        const text = try a.alloc(u8, len);
        // Newlines at irregular places, so some cuts land on lines and some not.
        for (text, 0..) |*b, i| b.* = if (i % 97 == 0 or i % 1031 == 0) '\n' else 'a' + @as(u8, @intCast(i % 26));
        const excerpt = try runner.headTailExcerpt(a, text, runner.excerpt_limit);
        try expect(excerpt.len <= runner.excerpt_limit);
        if (len <= runner.excerpt_limit) {
            try expectEqualStrings(text, excerpt);
            continue;
        }
        const marker_start = std.mem.find(u8, excerpt, "\n[zentinel: ").? + 1;
        const marker_end = std.mem.indexOfScalarPos(u8, excerpt, marker_start, '\n').?;
        const count_text = excerpt[marker_start + "[zentinel: ".len .. marker_end - " bytes omitted]".len];
        const omitted = try std.fmt.parseInt(usize, count_text, 10);
        const head = excerpt[0..marker_start];
        const tail = excerpt[marker_end + 1 ..];
        try expect(std.mem.startsWith(u8, text, std.mem.trimEnd(u8, head, "\n")));
        try expect(std.mem.endsWith(u8, text, tail));
        // The head's trailing newline is the text's own or zentinel's.
        const head_bytes = if (std.mem.startsWith(u8, text, head)) head.len else head.len - 1;
        try expectEqual(len, head_bytes + omitted + tail.len);
    }
}

test "commands execute in config order as parsed argv without a shell" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const outs = [_]runner.RawOutcome{ outcome(0, false, false, "", ""), outcome(0, false, false, "", "") };
    var mock = Mock{ .outcomes = &outs };
    const res = try runner.runBaseline(a, mock.exec(), &.{ "zig build test", "zig test src/main.zig" }, "<project>");

    try expectEqual(@as(usize, 2), res.commands.len);
    try expectEqualStrings("zig build test", res.commands[0].command.original);
    try expectEqualStrings("zig test src/main.zig", res.commands[1].command.original);
    // Runner reuses the shared command parser argv shape (same as `zentinel check`).
    const parsed = try command.parse(a, "zig test src/main.zig");
    try expect(parsed == .ok);
    try expectEqual(parsed.ok.len, res.commands[1].command.argv.len);
    try expectEqualStrings(parsed.ok[2], res.commands[1].command.argv[2]);
    for (res.commands) |c| try expectEqual(false, c.command.shell);
}

/// An executor whose outcomes own their captured output, as the real one's do:
/// each run copies its programmed output into the testing allocator and only
/// `release` frees it. A run whose output is never released leaks (the testing
/// allocator fails the test), a second release double-frees, and an excerpt
/// still pointing into released output would read poisoned memory.
const OwningMock = struct {
    outcomes: []const runner.RawOutcome,
    runs: usize = 0,
    releases: usize = 0,

    fn run(ctx: *anyopaque, argv: []const []const u8) runner.RawOutcome {
        _ = argv;
        const self: *OwningMock = @ptrCast(@alignCast(ctx));
        var o = self.outcomes[self.runs];
        self.runs += 1;
        o.stdout = std.testing.allocator.dupe(u8, o.stdout) catch @panic("out of memory");
        o.stderr = std.testing.allocator.dupe(u8, o.stderr) catch @panic("out of memory");
        return o;
    }
    fn release(ctx: *anyopaque, raw: runner.RawOutcome) void {
        const self: *OwningMock = @ptrCast(@alignCast(ctx));
        self.releases += 1;
        std.testing.allocator.free(raw.stdout);
        std.testing.allocator.free(raw.stderr);
    }
    fn exec(self: *OwningMock) runner.Executor {
        return .{ .ctx = self, .runFn = OwningMock.run, .releaseFn = OwningMock.release };
    }
};

// Each command's full output (up to 1 MiB per stream) used to stay allocated for
// the whole run; only the bounded excerpts need to outlive classification.
test "regression: every baseline command's captured output is released once it is classified" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const passing = [_]runner.RawOutcome{
        outcome(0, false, false, "out 1\n", "err 1\n"),
        outcome(0, false, false, "out 2\n", "err 2\n"),
        outcome(0, false, false, "out 3\n", "err 3\n"),
        outcome(0, false, false, "out 4\n", "err 4\n"),
    };
    var all = OwningMock{ .outcomes = &passing };
    const res = try runner.runBaselineModes(a, all.exec(), &.{ "zig build test", "zig test src/main.zig" }, "<project>", &.{ .Debug, .ReleaseFast });
    try expectEqual(@as(usize, 4), all.runs);
    try expectEqual(@as(usize, 4), all.releases);
    // The evidence is the report's own copy, intact after the release.
    try expectEqualStrings("out 1\n", res.commands[0].evidence.stdout_excerpt);
    try expectEqualStrings("err 4\n", res.commands[3].evidence.stderr_excerpt);

    // A failing command ends the baseline early; its output is released too.
    const failing = [_]runner.RawOutcome{
        outcome(0, false, false, "out 1\n", "err 1\n"),
        outcome(1, false, false, "out 2\n", "boom\n"),
    };
    var early = OwningMock{ .outcomes = &failing };
    const failed = try runner.runBaseline(a, early.exec(), &.{ "zig build test", "zig test src/main.zig", "zig test src/other.zig" }, "<project>");
    try expectEqual(report.BaselineStatus.failed, failed.status);
    try expectEqual(@as(usize, 2), early.runs);
    try expectEqual(@as(usize, 2), early.releases);
    try expectEqualStrings("boom\n", failed.commands[1].evidence.stderr_excerpt);
}

test "baseline command evidence matches the documented snapshot shape" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const outs = [_]runner.RawOutcome{outcome(0, false, false, "", "")};
    var mock = Mock{ .outcomes = &outs };
    const res = try runner.runBaseline(a, mock.exec(), &.{"zig build test"}, "<project>");
    const json = try std.json.Stringify.valueAlloc(a, res.commands[0], .{ .whitespace = .indent_2 });
    try expectEqualStrings(command_snapshot, json);
}

// --- Compile error vs test failure classification (audit F-2) -----
//
// On pinned Zig 0.17.1 a `zig test`/`zig build` invocation that fails to compile
// emits compiler diagnostics (`<path>:<line>:<col>: error: ...`) and never runs
// the test binary, so the test-runner completion summary
// (`N passed; M skipped; K failed.`) is absent. A post-compile assertion failure
// always prints that summary. The runner must classify the former as
// `compile_error` and the latter as `test_failure`, so a compile-broken mutant is
// reported `compile_error` (I-010), not credited to the tests as `killed`.

const zig_compile_diagnostic =
    \\calc.zig:13:14: error: use of undeclared identifier 'gone'
    \\    return a + gone;
    \\             ^~~~
;

const zig_test_failure =
    \\1/1 calc.test.add...expected 5, found -1
    \\FAIL (TestExpectedEqual)
    \\0 passed; 0 skipped; 1 failed.
    \\error: the following test command failed with exit code 1:
;

fn classifyOne(a: std.mem.Allocator, raw: runner.RawOutcome) !report.CommandResult {
    const parsed = try command.parse(a, "zig test calc.zig");
    return runner.classifyCommand(a, .mutant, "zig test calc.zig", parsed.ok, "<workspace>", raw);
}

test "a non-zero command carrying a Zig compile diagnostic classifies as compile_error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cr = try classifyOne(a, outcome(1, false, false, "", zig_compile_diagnostic));
    try expectEqual(report.CommandStatus.failed, cr.status);
    try expectEqual(report.FailureKind.compile_error, cr.failure_kind);
}

test "a post-compile assertion failure stays test_failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cr = try classifyOne(a, outcome(1, false, false, "", zig_test_failure));
    try expectEqual(report.CommandStatus.failed, cr.status);
    try expectEqual(report.FailureKind.test_failure, cr.failure_kind);
}

test "a bare non-zero exit with no compile diagnostic stays test_failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // No compile diagnostic and no test-runner summary: conservatively keep the
    // existing test_failure classification rather than over-claiming compile_error.
    const cr = try classifyOne(a, outcome(1, false, false, "", "boom"));
    try expectEqual(report.FailureKind.test_failure, cr.failure_kind);
}

// --- `zig build test` summary form ------------------------------------
//
// The default configured command is `zig build test`, which uses the `--listen=-`
// build protocol. Ground truth (captured on Zig 0.16, re-verified unchanged on the
// pinned Zig 0.17.1): the per-binary
// `N passed; M skipped; K failed.` summary is NEVER forwarded under `zig build`;
// instead the aggregated `Build Summary: .../.. tests passed (K failed|crashed)`
// line carries the result. A runtime test failure can also legitimately print a
// compiler-shaped `path:line:col: error:` line in its asserted output (any
// parser/lint/diagnostic test). With only the old `passed;` + `: error: ` markers
// such a genuine KILL was mis-bucketed as compile_error, deflating the score.

// Faithful excerpt of real `zig build test` stderr for a RUNTIME assertion
// failure whose asserted text contains `path:line:col: error:` (captured Zig
// 0.16, format re-verified on 0.17.1, --listen=-): no `passed;`, a `: error: ` token, a `tests passed` clause.
const zig_build_test_runtime_failure_with_diagnostic =
    \\test
    \\+- run test 0 pass, 1 fail (1 total)
    \\error: 'main.test.asserts on a compiler-style diagnostic string' failed:
    \\       ====== expected this output: =========
    \\       src/foo.zig:3:5: warning: nope
    \\       ======== instead found this: =========
    \\       src/foo.zig:3:5: error: expected type 'u8'
    \\       ======================================
    \\Build Summary: 1/3 steps succeeded (1 failed); 0/1 tests passed (1 failed)
;

// Faithful excerpt of real `zig build test` stderr for a runtime PANIC/crash
// (captured Zig 0.16, re-verified on 0.17.1): the `tests passed` clause reports `1 crashed`. The test
// also printed a compiler-shaped `: error: ` line before panicking, so this
// exercises the same override path -- the crash is still a KILL, not a compile.
const zig_build_test_runtime_crash =
    \\test
    \\+- run test 0 pass, 1 crash (1 total)
    \\src/x.zig:1:1: error: diagnostic printed before the panic
    \\thread panic: index out of bounds: index 6, len 2
    \\Build Summary: 1/3 steps succeeded (1 failed); 0/1 tests passed (1 crashed)
;

// Faithful excerpt of real `zig build test` stderr for a COMPILE failure
// (captured Zig 0.16, re-verified on 0.17.1): a `: error: ` diagnostic and a Build Summary with NO
// `tests passed` clause, because no test binary ran.
const zig_build_test_compile_failure =
    \\test
    \\+- run test
    \\   +- compile test Debug native 1 errors
    \\src/main.zig:3:19: error: use of undeclared identifier 'gone_identifier'
    \\    const x: u8 = gone_identifier;
    \\                  ^~~~~~~~~~~~~~~
    \\error: 1 compilation errors
    \\Build Summary: 0/3 steps succeeded (1 failed)
;

test "a zig build test runtime failure with a diagnostic-shaped assertion stays test_failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The `tests passed` aggregate is decisive evidence the binary compiled and
    // ran, so the `: error: ` in the asserted text must NOT win: this is a KILL.
    const cr = try classifyOne(a, outcome(1, false, false, "", zig_build_test_runtime_failure_with_diagnostic));
    try expectEqual(report.CommandStatus.failed, cr.status);
    try expectEqual(report.FailureKind.test_failure, cr.failure_kind);
}

test "a zig build test runtime panic stays test_failure, not compile_error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cr = try classifyOne(a, outcome(1, false, false, "", zig_build_test_runtime_crash));
    try expectEqual(report.FailureKind.test_failure, cr.failure_kind);
}

test "a zig build test compile failure stays compile_error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Guard the other direction: a genuine compile failure (no `tests passed`
    // clause) must remain compile_error so the fix does not over-credit kills.
    const cr = try classifyOne(a, outcome(1, false, false, "", zig_build_test_compile_failure));
    try expectEqual(report.FailureKind.compile_error, cr.failure_kind);
}

// --- Line-anchored classification (multi-artifact builds, echoed source) ---
//
// The markers used to be bare substrings (`passed;`, `tests passed`,
// `: error: `) searched anywhere in the output. Two real Zig 0.17.1 shapes
// defeat that, both crediting a mutant that does not compile to the tests:
//
//   1. `zig build test` with more than one test artifact: the mutated artifact
//      fails to compile while another still builds and passes, so the Build
//      Summary carries a `tests passed` clause next to the compile failure.
//   2. The compiler echoes the offending SOURCE line under each diagnostic, and
//      source text is free to contain `passed;`.
//
// And one shape the other way: a direct `zig test` that panics prints no runner
// summary at all, so a diagnostic-shaped line the test itself wrote made a real
// kill look like a compile error.

// Captured from `zig build test` (0.17.1) with two test artifacts, where the
// mutant made a parameter of `src/a.zig` unused and `src/b.zig` still passed.
const zig_build_test_compile_failure_other_artifact_passes =
    \\test
    \\+- run test
    \\   +- compile test debug native 1 errors
    \\src/a.zig:2:19: error: unused function parameter
    \\pub fn f(a: ?u32, b: u32) u32 {
    \\                  ^
    \\error: 1 compilation errors
    \\failed command: zig test -Odebug -Mroot=src/a.zig --cache-dir .zig-cache --name test --listen=-
    \\
    \\Build Summary: 2/5 steps succeeded (1 failed); 1/1 tests passed
    \\test transitive failure
    \\+- run test transitive failure
    \\   +- compile test debug native 1 errors
;

// The same failure under `zig build test --summary none`: no Build Summary line.
const zig_build_test_compile_failure_no_summary =
    \\test
    \\+- run test
    \\   +- compile test debug native 1 errors
    \\src/a.zig:2:19: error: unused function parameter
    \\pub fn f(a: ?u32, b: u32) u32 {
    \\                  ^
    \\error: 1 compilation errors
    \\failed command: zig test -Odebug -Mroot=src/a.zig --cache-dir .zig-cache --name test --listen=-
;

// Captured from direct `zig test` (0.17.1): the echoed source line holds `passed;`.
const zig_test_compile_error_echoing_passed =
    \\src/main.zig:6:11: error: unused local constant
    \\    const fallback = s.passed;
    \\          ^~~~~~~~
;

// A `@compileError` whose message carries the build-summary wording.
const zig_test_compile_error_message_says_tests_passed =
    \\src/main.zig:3:5: error: 0 tests passed the comptime gate
    \\    @compileError("0 tests passed the comptime gate");
    \\    ^~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~~
;

// Captured shape of a direct `zig test` (0.17.1) PANIC: no runner summary, only
// the driver's "terminated with signal" line. The test wrote a diagnostic-shaped
// line of its own before it panicked.
const zig_test_panic_after_printing_diagnostic =
    \\1/1 main.test.lints...src/input.zig:1:1: error: expected identifier
    \\thread 4242 panic: reached unreachable code
    \\/home/dev/p/src/main.zig:9:5: 0x1234 in lint (main.zig)
    \\    unreachable;
    \\    ^
    \\error: the following test command terminated with signal ABRT:
    \\.zig-cache/o/0123456789abcdef0123456789abcdef/test --seed=0x1
;

// A direct `zig test` where every test passed but an error was logged, so the
// process still exits non-zero. The summary is the "All N tests passed." form.
const zig_test_all_passed_but_error_logged =
    \\1/1 main.test.logs...[default] (err): src/input.zig:1:1: error: expected identifier
    \\OK
    \\All 1 tests passed.
    \\1 errors were logged.
    \\error: the following test command failed with exit code 1:
    \\.zig-cache/o/0123456789abcdef0123456789abcdef/test --seed=0x1
;

// Captured from `zig build test` (0.17.1): a FAILING test's own output is
// attached to the step error and indented, so a compile-failure line inside it
// is the test's text, not the build runner's verdict.
const zig_build_test_failure_quoting_compile_lines =
    \\test
    \\+- run test 0 pass, 1 fail (1 total)
    \\error: 'a.test.compares captured compiler output' failed:
    \\       src/x.zig:1:2: error: forged diagnostic
    \\       error: 1 compilation errors
    \\       Build Summary: 0/3 steps succeeded (1 failed)
    \\failed command: ./.zig-cache/o/abb38ff90a8eaafe99bf9c4868343af3/test --cache-dir=./.zig-cache --seed=0x1 --listen=-
    \\
    \\Build Summary: 3/5 steps succeeded (1 failed); 0/1 tests passed (1 failed)
    \\test transitive failure
    \\+- run test 0 pass, 1 fail (1 total)
;

fn expectKind(text: []const u8, want: report.FailureKind) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cr = try classifyOne(arena.allocator(), outcome(1, false, false, "", text));
    try expectEqual(report.CommandStatus.failed, cr.status);
    try expectEqual(want, cr.failure_kind);
}

test "regression: a compile failure in one test artifact is compile_error even when another artifact's tests passed" {
    try expectKind(zig_build_test_compile_failure_other_artifact_passes, .compile_error);
}

test "a zig build compile failure is compile_error without a Build Summary line" {
    try expectKind(zig_build_test_compile_failure_no_summary, .compile_error);
}

test "regression: a compile error whose echoed source line contains `passed;` is compile_error" {
    try expectKind(zig_test_compile_error_echoing_passed, .compile_error);
}

test "regression: a compile error whose message says `tests passed` is compile_error" {
    try expectKind(zig_test_compile_error_message_says_tests_passed, .compile_error);
}

test "regression: a direct zig test panic stays test_failure when the test printed a diagnostic-shaped line" {
    try expectKind(zig_test_panic_after_printing_diagnostic, .test_failure);
}

test "a direct zig test that passed every test but logged an error stays test_failure" {
    try expectKind(zig_test_all_passed_but_error_logged, .test_failure);
}

test "a failing test that quotes compile-failure lines under zig build stays test_failure" {
    try expectKind(zig_build_test_failure_quoting_compile_lines, .test_failure);
}

test "classification reads CRLF output the same as LF output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const crlf = try std.mem.replaceOwned(u8, a, zig_build_test_compile_failure_other_artifact_passes, "\n", "\r\n");
    try expectKind(crlf, .compile_error);
    const crlf_ran = try std.mem.replaceOwned(u8, a, zig_test_failure, "\n", "\r\n");
    try expectKind(crlf_ran, .test_failure);
}

// --- Truthful minimal environment -------------------------------
//
// The report labels every command `environment_policy = minimal`; the real
// executor (src/cli.zig) now actually passes runner.minimalEnviron, so the label
// is truthful. This asserts the restriction the executor applies.
test "minimalEnviron restricts the command environment to the documented allowlist" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A parent environment with two allowlisted keys, a non-C locale, and a
    // non-allowlisted secret that must not leak into a spawned command. TMPDIR
    // and the ZIG_* caches are intentionally absent.
    var parent = std.process.Environ.Map.init(a);
    defer parent.deinit();
    try parent.put("PATH", "/usr/bin");
    try parent.put("HOME", "/home/dev");
    try parent.put("LANG", "en_US.UTF-8");
    try parent.put("ZNTL_SECRET", "leak");

    var minimal = try runner.minimalEnviron(a, &parent);
    defer minimal.deinit();

    // Allowlisted keys present in the parent are copied through unchanged.
    try expectEqualStrings("/usr/bin", minimal.get("PATH").?);
    try expectEqualStrings("/home/dev", minimal.get("HOME").?);
    // Locale is forced to C (not the inherited en_US.UTF-8) for deterministic,
    // locale-independent tool output.
    try expect(minimal.get("LC_ALL") != null);
    try expectEqualStrings("C", minimal.get("LC_ALL").?);
    try expectEqualStrings("C", minimal.get("LANG").?);
    // Absent allowlisted keys are omitted, never synthesized.
    try expect(minimal.get("TMPDIR") == null);
    try expect(minimal.get("ZIG_GLOBAL_CACHE_DIR") == null);
    // A non-allowlisted parent variable is dropped -- the inherited developer
    // environment does NOT pass through, so `environment_policy = minimal` is true.
    try expect(minimal.get("ZNTL_SECRET") == null);
    // Exactly the allowlisted-present keys (PATH, HOME) plus the two forced locale
    // keys plus the forced per-workspace local cache (ZIG_LOCAL_CACHE_DIR).
    try expectEqual(@as(usize, 5), minimal.keys().len);
    try expectEqualStrings("./.zig-cache", minimal.get("ZIG_LOCAL_CACHE_DIR").?);
}

// Regression (Windows CI): a doctest CLI case ran `zentinel run`, and that nested
// zentinel answered ZNTL_ZIG_NOT_FOUND although `zig.exe` was on its PATH. Windows
// resolves a bare command name through PATHEXT, read from the environment of the
// process doing the spawning, and the minimal environment the nested zentinel had
// been started with carried PATH but no PATHEXT.
test "the minimal environment keeps PATHEXT on Windows, and only there" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parent = std.process.Environ.Map.init(a);
    defer parent.deinit();
    try parent.put("PATH", "C:\\zig");
    try parent.put("PATHEXT", ".COM;.EXE;.BAT;.CMD");
    try parent.put("ZNTL_SECRET", "leak");

    var windows = try runner.minimalEnvironFor(a, &parent, &.{}, .windows);
    defer windows.deinit();
    try expectEqualStrings(".COM;.EXE;.BAT;.CMD", windows.get("PATHEXT").?);
    try expect(windows.get("ZNTL_SECRET") == null);
    // PATH, PATHEXT, LC_ALL, LANG, ZIG_LOCAL_CACHE_DIR: nothing else.
    try expectEqual(@as(usize, 5), windows.keys().len);

    // Elsewhere the name means nothing, so a host that happens to set it does not
    // get it copied into commands (or into the report's environment hash).
    for ([_]std.Target.Os.Tag{ .linux, .macos }) |os_tag| {
        var posix = try runner.minimalEnvironFor(a, &parent, &.{}, os_tag);
        defer posix.deinit();
        try expect(posix.get("PATHEXT") == null);
        try expectEqual(@as(usize, 4), posix.keys().len);
    }

    // A Windows host without the variable gets none synthesized.
    var bare = std.process.Environ.Map.init(a);
    defer bare.deinit();
    try bare.put("PATH", "C:\\zig");
    var without = try runner.minimalEnvironFor(a, &bare, &.{}, .windows);
    defer without.deinit();
    try expect(without.get("PATHEXT") == null);

    // The host's own builder is the same function for the host's platform.
    var host = try runner.minimalEnviron(a, &parent);
    defer host.deinit();
    try expectEqual(@import("builtin").os.tag == .windows, host.get("PATHEXT") != null);
}

test "minimalEnviron forces a cwd-relative ZIG_LOCAL_CACHE_DIR, overriding a host absolute value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parent = std.process.Environ.Map.init(a);
    defer parent.deinit();
    try parent.put("PATH", "/usr/bin");
    // A host ZIG_LOCAL_CACHE_DIR pointing at one shared absolute dir would, if
    // forwarded, route EVERY parallel worker's local Zig cache into that single
    // directory -- violating the documented per-worker isolation contract
    // (docs/SANDBOX_SECURITY.md, docs/PERFORMANCE_STRATEGY.md). The minimal env must
    // OVERRIDE it with the cwd-relative workspace cache so each command's own
    // working directory (= its per-mutant workspace) owns its `.zig-cache`.
    try parent.put("ZIG_LOCAL_CACHE_DIR", "/tmp/shared-zig-cache");

    var minimal = try runner.minimalEnviron(a, &parent);
    defer minimal.deinit();

    // Overridden to the cwd-relative cache, NOT the forwarded host absolute value.
    try expectEqualStrings("./.zig-cache", minimal.get("ZIG_LOCAL_CACHE_DIR").?);
    try expect(!std.mem.eql(u8, minimal.get("ZIG_LOCAL_CACHE_DIR").?, "/tmp/shared-zig-cache"));
}

test "minimalEnvironWith copies exactly the configured passthrough keys that the parent holds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parent = std.process.Environ.Map.init(a);
    defer parent.deinit();
    try parent.put("PATH", "/usr/bin");
    try parent.put("KC_TEST_DB_URI", "postgresql://kc@127.0.0.1:5/kitcrew");
    try parent.put("ZNTL_SECRET", "leak");

    // A named key present in the parent crosses with its value; a named key the
    // parent lacks is omitted, never synthesized; an unnamed key stays out.
    var minimal = try runner.minimalEnvironWith(a, &parent, &.{ "KC_TEST_DB_URI", "KC_TEST_RLS_DB_URI" });
    defer minimal.deinit();
    try expectEqualStrings("postgresql://kc@127.0.0.1:5/kitcrew", minimal.get("KC_TEST_DB_URI").?);
    try expect(minimal.get("KC_TEST_RLS_DB_URI") == null);
    try expect(minimal.get("ZNTL_SECRET") == null);
    // PATH, LC_ALL, LANG, ZIG_LOCAL_CACHE_DIR, KC_TEST_DB_URI: nothing else.
    try expectEqual(@as(usize, 5), minimal.keys().len);

    // A passthrough name cannot override the forced per-workspace cache.
    var parent2 = std.process.Environ.Map.init(a);
    defer parent2.deinit();
    try parent2.put("ZIG_LOCAL_CACHE_DIR", "/tmp/shared-zig-cache");
    var minimal2 = try runner.minimalEnvironWith(a, &parent2, &.{"ZIG_LOCAL_CACHE_DIR"});
    defer minimal2.deinit();
    try expectEqualStrings("./.zig-cache", minimal2.get("ZIG_LOCAL_CACHE_DIR").?);
}

// Regression: a CLI doctest ran `zentinel run`, whose test command ran
// `zentinel doctest`. The run built its commands' environment from the
// allowlist alone, so the doctest marker was dropped and the nested doctest
// did not know it was nested: a doc whose suite documents itself recursed
// without bound.
test "the minimal environment carries the doctest recursion marker when zentinel has it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parent = std.process.Environ.Map.init(a);
    defer parent.deinit();
    try parent.put("PATH", "/usr/bin");
    try parent.put(runner.doctest_active_env_var, "1");
    for ([_]std.Target.Os.Tag{ .linux, .macos, .windows }) |os_tag| {
        var nested = try runner.minimalEnvironFor(a, &parent, &.{}, os_tag);
        defer nested.deinit();
        try expectEqualStrings("1", nested.get(runner.doctest_active_env_var).?);
    }
    try expectEqualStrings("ZENTINEL_DOCTEST_ACTIVE", runner.doctest_active_env_var);
    try expectEqualStrings(runner.doctest_active_env_var, zentinel.doctest_command.active_env_var);

    // Outside a doctest nothing is synthesized, so an ordinary run's command
    // environment (and its environment hash) is unchanged.
    var bare = std.process.Environ.Map.init(a);
    defer bare.deinit();
    try bare.put("PATH", "/usr/bin");
    var plain = try runner.minimalEnviron(a, &bare);
    defer plain.deinit();
    try expect(plain.get(runner.doctest_active_env_var) == null);
}
