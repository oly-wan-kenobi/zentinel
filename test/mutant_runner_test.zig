const std = @import("std");
const zentinel = @import("zentinel");
const mutant_runner = zentinel.mutant_runner;
const runner = zentinel.runner;
const mutant = zentinel.mutant;
const report = zentinel.report;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const target_path = "test/fixtures/mutant_runner/target.zig";

fn readTarget(a: std.mem.Allocator) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, target_path, a, std.Io.Limit.limited(1 << 20));
}

fn plusMutant(source: []const u8, original: []const u8) mutant.Mutant {
    const at: u32 = @intCast(std.mem.find(u8, source, "a + b").? + 2);
    return .{
        .id = "m_demo",
        .backend = .ast,
        .backend_version = mutant.ast_backend_version,
        .backend_stability = .stable,
        .operator = "arithmetic_add_sub",
        .operator_stability = .stable,
        .file = "target.zig",
        .span = .{ .byte_start = at, .byte_end = at + 1, .line_start = 2, .column_start = 14, .line_end = 2, .column_end = 15 },
        .original = original,
        .replacement = "-",
        .expected_compile = .may_fail,
    };
}

fn outcome(exit: ?i64, timed_out: bool, crashed: bool) runner.RawOutcome {
    return .{ .exit_code = exit, .timed_out = timed_out, .crashed = crashed, .duration_ms = 0, .stdout = "", .stderr = "" };
}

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

fn classify(a: std.mem.Allocator, source: []const u8, original: []const u8, workspace: mutant_runner.WorkspaceOutcome, commands: []const []const u8, outs: []const runner.RawOutcome) !mutant_runner.MutationResult {
    var mock = Mock{ .outcomes = outs };
    return mutant_runner.run(a, plusMutant(source, original), source, workspace, commands, "<project>", mock.exec(), .Debug);
}

fn outcomeErr(exit: ?i64, stderr: []const u8) runner.RawOutcome {
    return .{ .exit_code = exit, .timed_out = false, .crashed = false, .duration_ms = 0, .stdout = "", .stderr = stderr };
}

test "mutant whose tests fail is classified killed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try readTarget(a);
    const res = try classify(a, src, "+", .created, &.{"zig build test"}, &.{outcome(1, false, false)});
    try expectEqual(report.ResultStatus.killed, res.status);
    try expect(res.classifier_source == .runner_command_evidence);
    try expect(res.commands[0].phase == .mutant);
    try expect(res.commands[0].command.argv.len == 3); // structured argv, not a display string
}

test "mutant whose project fails to compile is classified compile_error, not killed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try readTarget(a);
    // A pinned-Zig-0.17.1 compile diagnostic with no test-runner summary: the mutated
    // project never compiled, so the tests cannot have caught it (audit F-2, I-010).
    const diag =
        \\target.zig:2:14: error: expected type 'i64', found 'bool'
        \\    return a - b;
        \\           ^
    ;
    const res = try classify(a, src, "+", .created, &.{"zig build test"}, &.{outcomeErr(1, diag)});
    try expectEqual(report.ResultStatus.compile_error, res.status);
    try expect(res.classifier_source == .runner_command_evidence);
    try expectEqual(report.FailureKind.compile_error, res.commands[0].failure_kind);
}

test "mutant whose tests pass is classified survived" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try readTarget(a);
    const res = try classify(a, src, "+", .created, &.{"zig build test"}, &.{outcome(0, false, false)});
    try expectEqual(report.ResultStatus.survived, res.status);
}

fn commandWithKind(status: report.CommandStatus, kind: report.FailureKind) report.CommandResult {
    return .{
        .command = .{ .original = "zig build test", .argv = &.{ "zig", "build", "test" }, .cwd = "<project>" },
        .phase = .mutant,
        .status = status,
        .exit_code = if (status == .failed) 1 else null,
        .timed_out = false,
        .failure_kind = kind,
        .duration_ms = 0,
        .evidence = .{},
        .skip_reason = null,
    };
}

test "compile-error command is compile_error; test failure is killed (failure_kind distinguishes)" {
    // A non-zero exit caused by a compile error classifies as compile_error,
    // while a non-zero exit caused by a test/assertion failure classifies as
    // killed; the difference is the command result's failure_kind, not a single
    // non-zero exit bucket (I-010).
    const compile = mutant_runner.classifyFromCommands("m_demo", .Debug, &.{commandWithKind(.failed, .compile_error)});
    try expectEqual(report.ResultStatus.compile_error, compile.status);
    const killed = mutant_runner.classifyFromCommands("m_demo", .Debug, &.{commandWithKind(.failed, .test_failure)});
    try expectEqual(report.ResultStatus.killed, killed.status);
}

test "mutant compiler crash is compiler_crash, not compile_error or invalid" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try readTarget(a);
    const res = try classify(a, src, "+", .created, &.{"zig build test"}, &.{outcome(null, false, true)});
    try expectEqual(report.ResultStatus.compiler_crash, res.status);
}

test "mutant timeout is classified timeout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try readTarget(a);
    const res = try classify(a, src, "+", .created, &.{"zig build test"}, &.{outcome(null, true, false)});
    try expectEqual(report.ResultStatus.timeout, res.status);
}

test "invalid patch is classified invalid with sandbox classifier source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try readTarget(a);
    // original "X" does not match the source at the span -> sandbox patch mismatch.
    const res = try classify(a, src, "X", .created, &.{"zig build test"}, &.{});
    try expectEqual(report.ResultStatus.invalid, res.status);
    try expect(res.classifier_source == .sandbox_validation);
    try expect(std.mem.startsWith(u8, res.evidence.failure_summary, "sandbox:"));
}

test "workspace creation failure is classified invalid (F-010)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try readTarget(a);
    const res = try classify(a, src, "+", .create_failed, &.{"zig build test"}, &.{});
    try expectEqual(report.ResultStatus.invalid, res.status);
    try expect(res.classifier_source == .sandbox_validation);
    try expect(std.mem.find(u8, res.evidence.failure_summary, "workspace") != null);
}

/// An executor mock that records the exact argv it was handed, so a test can
/// assert that the optimize mode actually reaches the spawned command (the
/// existing `Mock` discards argv, which is why a dropped optimize-mode flag was
/// invisible to tests).
const ArgvCaptureMock = struct {
    result: runner.RawOutcome,
    last_argv: []const []const u8 = &.{},
    fn run(ctx: *anyopaque, argv: []const []const u8) runner.RawOutcome {
        const self: *ArgvCaptureMock = @ptrCast(@alignCast(ctx));
        self.last_argv = argv;
        return self.result;
    }
    fn exec(self: *ArgvCaptureMock) runner.Executor {
        return .{ .ctx = self, .runFn = ArgvCaptureMock.run };
    }
};

fn containsArg(argv: []const []const u8, needle: []const u8) bool {
    for (argv) |arg| if (std.mem.eql(u8, arg, needle)) return true;
    return false;
}

test "the optimize mode reaches the executor as a real argv element, not just a label" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try readTarget(a);

    // A ReleaseFast run of a generated `zig test <file>` command: the spawned argv
    // must carry `-Ofast`, otherwise every `--mode` silently runs Debug and
    // `result.mode` is an untruthful label.
    var mock = ArgvCaptureMock{ .result = outcome(0, false, false) };
    const res = try mutant_runner.run(a, plusMutant(src, "+"), src, .created, &.{"zig test target.zig"}, "<project>", mock.exec(), .ReleaseFast);
    try expectEqual(report.Mode.ReleaseFast, res.mode);
    try expect(containsArg(mock.last_argv, "-Ofast"));
    // The recorded report argv is truthful about what actually ran.
    try expect(containsArg(res.commands[0].command.argv, "-Ofast"));

    // A configured `zig build test` uses the build-system optimize form
    // (`zig build` rejects `-O<mode>`; verified on pinned Zig 0.17.1).
    var mock2 = ArgvCaptureMock{ .result = outcome(0, false, false) };
    _ = try mutant_runner.run(a, plusMutant(src, "+"), src, .created, &.{"zig build test"}, "<project>", mock2.exec(), .ReleaseSafe);
    try expect(containsArg(mock2.last_argv, "-Doptimize=safe"));

    // Debug is the compiler default: no optimize flag is injected, so the
    // default/no-`--mode` path stays byte-for-byte identical to before.
    var mock3 = ArgvCaptureMock{ .result = outcome(0, false, false) };
    _ = try mutant_runner.run(a, plusMutant(src, "+"), src, .created, &.{"zig test target.zig"}, "<project>", mock3.exec(), .Debug);
    try expectEqual(@as(usize, 3), mock3.last_argv.len);
    try expect(!containsArg(mock3.last_argv, "-ODebug"));
}

test "fail-fast records later commands as skipped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try readTarget(a);
    // First command kills; the second must be recorded as skipped, not executed.
    const res = try classify(a, src, "+", .created, &.{ "zig build test", "zig test src/main.zig" }, &.{outcome(1, false, false)});
    try expectEqual(report.ResultStatus.killed, res.status);
    try expectEqual(@as(usize, 2), res.commands.len);
    try expectEqual(report.CommandStatus.failed, res.commands[0].status);
    try expectEqual(report.CommandStatus.skipped, res.commands[1].status);
    try expect(res.commands[1].skip_reason != null);
    try expect(res.commands[1].skip_reason.?.len > 0);
}

test "regression: a mutant whose test command cannot be started is invalid, not killed or compiler_crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try readTarget(a);
    // The same command started for the baseline, so failing to start it now
    // (out of processes, the program removed mid-run) says nothing about the
    // tests: zentinel could not judge the mutant.
    const not_started: runner.RawOutcome = .{ .exit_code = null, .timed_out = false, .crashed = false, .spawn_error = "SystemResources", .duration_ms = 0, .stdout = "", .stderr = "" };
    const res = try classify(a, src, "+", .created, &.{ "zig build test", "zig test src/main.zig" }, &.{not_started});
    try expectEqual(report.ResultStatus.invalid, res.status);
    try expect(res.classifier_source == .sandbox_validation);
    try expectEqualStrings("sandbox: test command `zig build test` could not be run (SystemResources)", res.evidence.failure_summary);
    // The command that could not be run is kept as evidence; nothing after it ran.
    try expectEqual(@as(usize, 1), res.commands.len);
    try expectEqual(report.CommandStatus.failed, res.commands[0].status);
}

/// An executor whose outcomes own their captured output, as the real one's do:
/// each run copies its programmed output into the testing allocator and only
/// `release` frees it. A run whose output is never released leaks (the testing
/// allocator fails the test), and an excerpt still pointing into released
/// output would read poisoned memory.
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

// Each mutant command's full output (up to 1 MiB per stream) used to stay
// allocated for the whole run; only the bounded excerpts need to outlive
// classification. Covers every way out of the command loop.
test "regression: every mutant command's captured output is released once it is classified" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src = try readTarget(a);
    const commands: []const []const u8 = &.{ "zig build test", "zig test src/main.zig" };

    // Every command runs (the mutant survives).
    const both_pass = [_]runner.RawOutcome{
        .{ .exit_code = 0, .timed_out = false, .crashed = false, .duration_ms = 0, .stdout = "1 passed\n", .stderr = "log 1\n" },
        .{ .exit_code = 0, .timed_out = false, .crashed = false, .duration_ms = 0, .stdout = "2 passed\n", .stderr = "log 2\n" },
    };
    var survived = OwningMock{ .outcomes = &both_pass };
    const res = try mutant_runner.run(a, plusMutant(src, "+"), src, .created, commands, "<project>", survived.exec(), .Debug);
    try expectEqual(report.ResultStatus.survived, res.status);
    try expectEqual(@as(usize, 2), survived.runs);
    try expectEqual(@as(usize, 2), survived.releases);
    // The evidence is the report's own copy, intact after the release.
    try expectEqualStrings("2 passed\n", res.commands[1].evidence.stdout_excerpt);

    // The first command decides the mutant; the second is skipped, not run.
    const kills = [_]runner.RawOutcome{
        .{ .exit_code = 1, .timed_out = false, .crashed = false, .duration_ms = 0, .stdout = "out\n", .stderr = "expected 5, found -1\n" },
    };
    var killed = OwningMock{ .outcomes = &kills };
    const k = try mutant_runner.run(a, plusMutant(src, "+"), src, .created, commands, "<project>", killed.exec(), .Debug);
    try expectEqual(report.ResultStatus.killed, k.status);
    try expectEqual(@as(usize, 1), killed.runs);
    try expectEqual(@as(usize, 1), killed.releases);
    try expectEqualStrings("expected 5, found -1\n", k.commands[0].evidence.stderr_excerpt);

    // A command that could not be started ends the mutant as invalid.
    const not_started = [_]runner.RawOutcome{
        .{ .exit_code = null, .timed_out = false, .crashed = false, .spawn_error = "SystemResources", .duration_ms = 0, .stdout = "partial\n", .stderr = "partial\n" },
    };
    var invalid = OwningMock{ .outcomes = &not_started };
    const inv = try mutant_runner.run(a, plusMutant(src, "+"), src, .created, commands, "<project>", invalid.exec(), .Debug);
    try expectEqual(report.ResultStatus.invalid, inv.status);
    try expectEqual(@as(usize, 1), invalid.runs);
    try expectEqual(@as(usize, 1), invalid.releases);
}
