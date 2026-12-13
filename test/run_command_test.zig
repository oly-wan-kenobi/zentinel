const std = @import("std");
const zentinel = @import("zentinel");

const rc = zentinel.run_command;
const config = zentinel.config;
const runner = zentinel.runner;
const mutant_runner = zentinel.mutant_runner;
const mutant = zentinel.mutant;
const report = zentinel.report;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

// --- Fixtures --------------------------------------------------------------

const calc_src = "pub fn add(a: i32, b: i32) i32 {\n    return a + b;\n}\n";
const helper_src = "pub fn double(x: i32) i32 {\n    return x * 2;\n}\n";

const cfg_toml =
    \\[project]
    \\name = "sample"
    \\
    \\[mutators]
    \\enabled = ["arithmetic_add_sub", "arithmetic_mul_div"]
    \\
    \\[test]
    \\commands = ["zig build test"]
    \\
;

fn loadCfg(a: std.mem.Allocator, toml: []const u8) config.Config {
    var diag: config.Diagnostic = .{};
    return config.load(a, toml, &diag) catch @panic("config did not parse");
}

fn observation() rc.Observation {
    return .{
        .run_id = "run_testfixture00000000",
        .started_at = "1970-01-01T00:00:00Z",
        .project_root = "<project>",
        .zentinel_version = "0.0.0",
        .zig_version = "0.17.1",
        .config_hash = "sha256:0000000000000000",
        .duration_ms = 0,
    };
}

test "backend parse error helper identifies the offending project-relative file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const files = [_]rc.FileSource{
        .{ .path = "src/ok.zig", .source = "pub fn ok() bool { return true; }\n" },
        .{ .path = "src/broken.zig", .source = "pub fn broken( {\n" },
    };
    const failed = (try rc.firstBackendParseError(a, &files)) orelse return error.TestUnexpectedResult;
    try expectEqualStrings("src/broken.zig", failed);
}

test "regression: the backend parse failure carries the first diagnostic's line, column and label" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const files = [_]rc.FileSource{
        .{ .path = "src/ok.zig", .source = "pub fn ok() bool { return true; }\n" },
        .{ .path = "src/broken.zig", .source = "pub fn f() void {\n    const x = ;\n}\n" },
        .{ .path = "src/later.zig", .source = "pub fn broken( {\n" },
    };
    const found = (try rc.firstBackendParseFailure(a, &files)) orelse return error.TestUnexpectedResult;
    try expectEqualStrings("src/broken.zig", found.path);
    try expectEqual(@as(u32, 2), found.line);
    try expectEqual(@as(u32, 15), found.column);
    try expectEqualStrings("expected_expr", found.message);

    const fine = [_]rc.FileSource{files[0]};
    try expect((try rc.firstBackendParseFailure(a, &fine)) == null);
}

fn pass() runner.RawOutcome {
    return .{ .exit_code = 0, .timed_out = false, .crashed = false, .duration_ms = 0, .stdout = "", .stderr = "" };
}
fn failure() runner.RawOutcome {
    return .{ .exit_code = 1, .timed_out = false, .crashed = false, .duration_ms = 0, .stdout = "", .stderr = "test failed" };
}
fn timedOut() runner.RawOutcome {
    return .{ .exit_code = null, .timed_out = true, .crashed = false, .duration_ms = 0, .stdout = "", .stderr = "" };
}

// Test harness: a baseline outcome and a per-mutant command outcome. The mutant
// runner reuses the real `mutant_runner.run` (real patch validation + real
// classification) over a mock command executor, so these tests exercise the
// orchestration and report assembly, not stubbed statuses.
const Env = struct {
    arena: std.mem.Allocator,
    cwd: []const u8 = "<project>",
    baseline_outcome: runner.RawOutcome,
    mutant_outcome: runner.RawOutcome,
    /// Serializes the mock's allocations from the shared arena so the parallel
    /// worker-pool tests exercise real threads without racing the test arena.
    lock: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
};

fn spinLock(flag: *std.atomic.Value(u32)) void {
    while (flag.cmpxchgWeak(0, 1, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
}
fn spinUnlock(flag: *std.atomic.Value(u32)) void {
    flag.store(0, .release);
}

fn baselineCmd(ctx: *anyopaque, argv: []const []const u8) runner.RawOutcome {
    _ = argv;
    const env: *Env = @ptrCast(@alignCast(ctx));
    return env.baseline_outcome;
}
fn mutantCmd(ctx: *anyopaque, argv: []const []const u8) runner.RawOutcome {
    _ = argv;
    const env: *Env = @ptrCast(@alignCast(ctx));
    return env.mutant_outcome;
}
fn mutantRunFn(ctx: *anyopaque, m: mutant.Mutant, source: []const u8, commands: []const []const u8, mode: report.Mode) mutant_runner.MutationResult {
    const env: *Env = @ptrCast(@alignCast(ctx));
    spinLock(&env.lock);
    defer spinUnlock(&env.lock);
    const ex = runner.Executor{ .ctx = env, .runFn = mutantCmd };
    return mutant_runner.run(env.arena, m, source, .created, commands, env.cwd, ex, mode) catch @panic("mutant run failed");
}

fn baselineExecutor(env: *Env) runner.Executor {
    return .{ .ctx = env, .runFn = baselineCmd };
}
fn mutantRunner(env: *Env) rc.MutantRunner {
    return .{ .ctx = env, .runFn = mutantRunFn };
}

// --- Safety-mode matrix harness ---------------------------------

const mode_matrix_cfg =
    \\[project]
    \\name = "sample"
    \\
    \\[zig]
    \\modes = ["Debug", "ReleaseFast"]
    \\
    \\[mutators]
    \\enabled = ["arithmetic_add_sub", "arithmetic_mul_div"]
    \\
    \\[test]
    \\commands = ["zig build test"]
    \\
;

/// A per-call command outcome so the mock can return a mode-dependent result
/// while still going through the real `mutant_runner.run` classification.
const ModeCmdCtx = struct { outcome: runner.RawOutcome };
fn modeCmd(ctx: *anyopaque, argv: []const []const u8) runner.RawOutcome {
    _ = argv;
    return @as(*ModeCmdCtx, @ptrCast(@alignCast(ctx))).outcome;
}

/// Mode-aware mutant runner: the mutant's test fails (killed) under Debug/
/// ReleaseSafe safety checks but passes (survived) under ReleaseFast where the
/// check is elided -- a Debug-vs-ReleaseFast safety-mode effect.
fn modeAwareRunFn(ctx: *anyopaque, m: mutant.Mutant, source: []const u8, commands: []const []const u8, mode: report.Mode) mutant_runner.MutationResult {
    const env: *Env = @ptrCast(@alignCast(ctx));
    spinLock(&env.lock);
    defer spinUnlock(&env.lock);
    var mc = ModeCmdCtx{ .outcome = if (mode == .ReleaseFast) pass() else failure() };
    const ex = runner.Executor{ .ctx = &mc, .runFn = modeCmd };
    return mutant_runner.run(env.arena, m, source, .created, commands, env.cwd, ex, mode) catch @panic("mutant run failed");
}

test "mode matrix records per-mode status, preserves result.mode, and flags mode effects" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};
    const mr = rc.MutantRunner{ .ctx = &env, .runFn = modeAwareRunFn };

    const outcome = try rc.run(a, loadCfg(a, mode_matrix_cfg), &files, .{}, baselineExecutor(&env), mr, observation());

    try expectEqual(report.RunStatus.completed, outcome.report.run.status);
    try expect(outcome.report.mutants.len > 0);
    const m0 = outcome.report.mutants[0];
    // result.mode stays the primary (first configured) mode, with the primary status.
    try expectEqual(report.Mode.Debug, m0.result.mode);
    try expectEqual(report.ResultStatus.killed, m0.result.status);
    // The additive matrix records both modes, sorted by canonical order.
    const mm = m0.result.mode_matrix orelse return error.TestUnexpectedResult;
    try expectEqual(@as(usize, 2), mm.len);
    try expectEqual(report.Mode.Debug, mm[0].mode);
    try expectEqual(report.ResultStatus.killed, mm[0].status);
    try expectEqual(report.Mode.ReleaseFast, mm[1].mode);
    try expectEqual(report.ResultStatus.survived, mm[1].status);
    try expect(zentinel.safety_modes.isModeDependent(mm));
    try expectEqual(report.Violation.ok, report.validate(outcome.report));
}

/// A command-aware executor: the narrowed `zig test <file>` selection misses the
/// mutant (passes -> survived), but the configured `zig build test` suite catches
/// it (fails -> killed). Distinguishes the two by the presence of `build` in argv.
fn configuredKillsCmd(ctx: *anyopaque, argv: []const []const u8) runner.RawOutcome {
    _ = ctx;
    for (argv) |tok| if (std.mem.eql(u8, tok, "build")) return failure();
    return pass();
}
fn configuredKillsRunFn(ctx: *anyopaque, m: mutant.Mutant, source: []const u8, commands: []const []const u8, mode: report.Mode) mutant_runner.MutationResult {
    const env: *Env = @ptrCast(@alignCast(ctx));
    spinLock(&env.lock);
    defer spinUnlock(&env.lock);
    const ex = runner.Executor{ .ctx = env, .runFn = configuredKillsCmd };
    return mutant_runner.run(env.arena, m, source, .created, commands, env.cwd, ex, mode) catch @panic("mutant run failed");
}

test "non-primary mode-matrix columns re-verify narrowed survivors against the configured suite" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // reverify_src has a same-file test, so selection narrows to `zig test <file>`.
    // The narrowed run misses the mutant (survives) but the configured `zig build
    // test` suite kills it. Previously only the PRIMARY (Debug) column re-verified,
    // so the non-primary (ReleaseFast) column recorded the narrowed `survived` and
    // isModeDependent flipped true purely from the selection asymmetry. Now every
    // column re-verifies, so both record `killed` and there is no mode effect.
    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = reverify_src }};
    const mr = rc.MutantRunner{ .ctx = &env, .runFn = configuredKillsRunFn };

    const outcome = try rc.run(a, loadCfg(a, mode_matrix_cfg), &files, .{}, baselineExecutor(&env), mr, observation());

    try expect(outcome.report.mutants.len > 0);
    for (outcome.report.mutants) |mut| {
        // Primary status is reverified against the configured suite -> killed.
        try expectEqual(report.ResultStatus.killed, mut.result.status);
        const mm = mut.result.mode_matrix orelse return error.TestUnexpectedResult;
        try expectEqual(@as(usize, 2), mm.len);
        // BOTH columns are killed (the configured suite kills in every mode), so no
        // spurious mode-dependent signal from the narrowed-selection asymmetry.
        for (mm) |row| try expectEqual(report.ResultStatus.killed, row.status);
        try expect(!zentinel.safety_modes.isModeDependent(mm));
    }
}

test "single-mode runs do not populate result.mode_matrix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};
    const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());
    try expect(outcome.report.mutants[0].result.mode_matrix == null);
}

test "the --mode override yields a single-mode report in the chosen mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};
    // Config has two modes, but --mode forces a single mode (no matrix).
    const outcome = try rc.run(a, loadCfg(a, mode_matrix_cfg), &files, .{ .mode_override = .ReleaseFast }, baselineExecutor(&env), mutantRunner(&env), observation());
    try expectEqual(report.Mode.ReleaseFast, outcome.report.mutants[0].result.mode);
    try expect(outcome.report.mutants[0].result.mode_matrix == null);
}

// --- Baseline runs in every evaluated mode --------------------------------

/// Baseline executor whose unmutated suite is green in Debug but RED under
/// ReleaseFast (e.g. a test asserting `std.debug.runtime_safety`). It detects the
/// mode from the optimize flag zentinel injects (`-Ofast` / `-Doptimize=fast`).
fn redUnderFastBaseline(ctx: *anyopaque, argv: []const []const u8) runner.RawOutcome {
    _ = ctx;
    for (argv) |tok| {
        if (std.mem.eql(u8, tok, "-Ofast") or std.mem.eql(u8, tok, "-Doptimize=fast")) return failure();
    }
    return pass();
}

test "--mode baseline runs in that mode: a suite red only under ReleaseFast is baseline_failed, not all-killed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Every mutant command fails under ReleaseFast -- but so does the UNMUTATED
    // suite, so those failures are not evidence about any mutant. Previously the
    // baseline ran only in Debug, passed, and every mutant was reported `killed`.
    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};
    const bx = runner.Executor{ .ctx = &env, .runFn = redUnderFastBaseline };
    const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{ .mode_override = .ReleaseFast }, bx, mutantRunner(&env), observation());

    try expectEqual(@as(u8, 3), outcome.exit_code);
    try expectEqual(report.RunStatus.baseline_failed, outcome.report.run.status);
    try expectEqual(@as(usize, 0), outcome.report.mutants.len);
    // The failing evidence is the ReleaseFast baseline command, flag included.
    const cmds = outcome.report.baseline.commands;
    try expectEqual(@as(usize, 1), cmds.len);
    try expectEqualStrings("-Doptimize=fast", cmds[0].command.argv[cmds[0].command.argv.len - 1]);
    try expectEqual(report.Violation.ok, report.validate(outcome.report));
}

test "a mode-matrix baseline runs once per mode, mode-major in canonical order" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};
    const outcome = try rc.run(a, loadCfg(a, mode_matrix_cfg), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());

    try expectEqual(report.RunStatus.completed, outcome.report.run.status);
    const cmds = outcome.report.baseline.commands;
    try expectEqual(@as(usize, 2), cmds.len);
    // Debug: the configured command verbatim (no flag); ReleaseFast: flag inserted.
    try expectEqual(@as(usize, 3), cmds[0].command.argv.len);
    try expectEqualStrings("-Doptimize=fast", cmds[1].command.argv[3]);
    for (cmds) |c| try expectEqualStrings("zig build test", c.command.original);
    try expectEqual(report.Violation.ok, report.validate(outcome.report));
}

test "a mode-matrix baseline red in a later mode fails fast and records the executed prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};
    const bx = runner.Executor{ .ctx = &env, .runFn = redUnderFastBaseline };
    const outcome = try rc.run(a, loadCfg(a, mode_matrix_cfg), &files, .{}, bx, mutantRunner(&env), observation());

    try expectEqual(report.RunStatus.baseline_failed, outcome.report.run.status);
    const cmds = outcome.report.baseline.commands;
    try expectEqual(@as(usize, 2), cmds.len);
    try expectEqual(report.CommandStatus.passed, cmds[0].status);
    try expectEqual(report.CommandStatus.failed, cmds[1].status);
    try expectEqual(report.Violation.ok, report.validate(outcome.report));
}

// --- Selection preflight runs in every evaluated mode ----------------------

fn hasArg(argv: []const []const u8, want: []const u8) bool {
    for (argv) |tok| if (std.mem.eql(u8, tok, want)) return true;
    return false;
}

/// True for the generated same-file command (`zig test <file> ...`), as opposed
/// to the configured `zig build test` suite.
fn isGeneratedZigTest(argv: []const []const u8) bool {
    return argv.len >= 2 and std.mem.eql(u8, argv[0], "zig") and std.mem.eql(u8, argv[1], "test");
}

/// Unmutated project: the configured `zig build test` suite is green in every
/// mode, but the generated same-file `zig test <file>` command is RED under
/// ReleaseFast (`-Ofast`) -- e.g. a same-file test relying on runtime safety.
fn generatedRedUnderFastBaseline(ctx: *anyopaque, argv: []const []const u8) runner.RawOutcome {
    _ = ctx;
    if (isGeneratedZigTest(argv) and hasArg(argv, "-Ofast")) return failure();
    return pass();
}

/// Mutant commands behave like the unmutated project: the generated command fails
/// under `-Ofast` for reasons unrelated to the mutation, and the configured suite
/// does not detect the mutant in any mode (it survives).
fn generatedRedUnderFastMutantCmd(ctx: *anyopaque, argv: []const []const u8) runner.RawOutcome {
    return generatedRedUnderFastBaseline(ctx, argv);
}
fn generatedRedUnderFastRunFn(ctx: *anyopaque, m: mutant.Mutant, source: []const u8, commands: []const []const u8, mode: report.Mode) mutant_runner.MutationResult {
    const env: *Env = @ptrCast(@alignCast(ctx));
    spinLock(&env.lock);
    defer spinUnlock(&env.lock);
    const ex = runner.Executor{ .ctx = env, .runFn = generatedRedUnderFastMutantCmd };
    return mutant_runner.run(env.arena, m, source, .created, commands, env.cwd, ex, mode) catch @panic("mutant run failed");
}

test "--mode selection preflight runs in that mode: a same-file command red only under ReleaseFast cannot classify" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // reverify_src has a same-file test, so selection would narrow to
    // `zig test src/calc.zig`. That command is red under ReleaseFast before any
    // mutation, so its failures say nothing about a mutant. Previously its
    // preflight ran only in Debug, passed, and every ReleaseFast mutant was
    // reported `killed` by the narrowed command.
    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = reverify_src }};
    const bx = runner.Executor{ .ctx = &env, .runFn = generatedRedUnderFastBaseline };
    const mr = rc.MutantRunner{ .ctx = &env, .runFn = generatedRedUnderFastRunFn };
    const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{ .mode_override = .ReleaseFast }, bx, mr, observation());

    try expectEqual(report.RunStatus.completed, outcome.report.run.status);
    try expect(outcome.report.mutants.len > 0);
    for (outcome.report.mutants) |m| {
        // Classified by the configured suite, which does not detect the mutant.
        try expectEqual(report.ResultStatus.survived, m.result.status);
        try expect(m.test_selection.fallback_used);
        try expectEqualStrings("zig build test", m.test_selection.commands[0]);
        // The failing preflight evidence is the ReleaseFast run, flag included.
        const pf = m.test_selection.preflight_commands;
        try expectEqual(@as(usize, 1), pf.len);
        try expectEqual(report.CommandStatus.failed, pf[0].status);
        try expect(hasArg(pf[0].command.argv, "-Ofast"));
    }
    try expectEqual(report.Violation.ok, report.validate(outcome.report));
}

test "a mode-matrix selection preflight red in a later mode falls back and records the executed prefix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = reverify_src }};
    const bx = runner.Executor{ .ctx = &env, .runFn = generatedRedUnderFastBaseline };
    const mr = rc.MutantRunner{ .ctx = &env, .runFn = generatedRedUnderFastRunFn };
    const outcome = try rc.run(a, loadCfg(a, mode_matrix_cfg), &files, .{}, bx, mr, observation());

    try expect(outcome.report.mutants.len > 0);
    for (outcome.report.mutants) |m| {
        try expect(m.test_selection.fallback_used);
        // Debug preflight passed (no flag), ReleaseFast preflight failed (-Ofast).
        const pf = m.test_selection.preflight_commands;
        try expectEqual(@as(usize, 2), pf.len);
        try expectEqual(report.CommandStatus.passed, pf[0].status);
        try expectEqual(@as(usize, 3), pf[0].command.argv.len);
        try expectEqual(report.CommandStatus.failed, pf[1].status);
        try expect(hasArg(pf[1].command.argv, "-Ofast"));
        // Every mode column is classified by the configured suite: no spurious
        // ReleaseFast kill, so no spurious safety-mode effect either.
        const mm = m.result.mode_matrix orelse return error.TestUnexpectedResult;
        for (mm) |row| try expectEqual(report.ResultStatus.survived, row.status);
        try expect(!zentinel.safety_modes.isModeDependent(mm));
    }
    try expectEqual(report.Violation.ok, report.validate(outcome.report));
}

test "a mode-matrix selection preflight green in every mode keeps the narrowed command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = reverify_src }};
    const outcome = try rc.run(a, loadCfg(a, mode_matrix_cfg), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());

    try expect(outcome.report.mutants.len > 0);
    for (outcome.report.mutants) |m| {
        try expect(!m.test_selection.fallback_used);
        try expectEqualStrings("zig test src/calc.zig", m.test_selection.commands[0]);
        // One passing preflight per mode, mode-major in canonical order.
        const pf = m.test_selection.preflight_commands;
        try expectEqual(@as(usize, 2), pf.len);
        for (pf) |c| try expectEqual(report.CommandStatus.passed, c.status);
        try expectEqual(@as(usize, 3), pf[0].command.argv.len);
        try expect(hasArg(pf[1].command.argv, "-Ofast"));
        try expectEqual(report.ResultStatus.killed, m.result.status);
    }
    try expectEqual(report.Violation.ok, report.validate(outcome.report));
}

// --- Selection preflight runs in a fresh workspace -------------------------

/// The baseline workspace after the configured commands ran: the generated
/// command passes there, because they left what it needs behind.
fn generatedGreenOnlyAfterBaseline(ctx: *anyopaque, argv: []const []const u8) runner.RawOutcome {
    const calls: *usize = @ptrCast(@alignCast(ctx));
    if (isGeneratedZigTest(argv)) calls.* += 1;
    return pass();
}

/// A fresh unmutated workspace: the generated command fails there, as it does
/// in every fresh mutant workspace.
fn generatedRedWhenFresh(ctx: *anyopaque, argv: []const []const u8) runner.RawOutcome {
    _ = ctx;
    if (isGeneratedZigTest(argv)) return failure();
    return pass();
}

const FreshWorkspaces = struct {
    can_create: bool,
    opened: usize = 0,
    closed: usize = 0,

    fn open(ctx: *anyopaque) ?runner.Executor {
        const self: *FreshWorkspaces = @ptrCast(@alignCast(ctx));
        if (!self.can_create) return null;
        self.opened += 1;
        return .{ .ctx = self, .runFn = generatedRedWhenFresh };
    }
    fn close(ctx: *anyopaque) void {
        const self: *FreshWorkspaces = @ptrCast(@alignCast(ctx));
        self.closed += 1;
    }
    fn workspaces(self: *FreshWorkspaces) rc.PreflightWorkspaces {
        return .{ .ctx = self, .openFn = open, .closeFn = close };
    }
};

test "regression: the selection preflight runs in a fresh workspace, never through the baseline executor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    var generated_in_baseline_dir: usize = 0;
    var fresh = FreshWorkspaces{ .can_create = true };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = reverify_src }};
    const bx = runner.Executor{ .ctx = &generated_in_baseline_dir, .runFn = generatedGreenOnlyAfterBaseline };
    const outcome = try rc.run(a, loadCfg(a, mode_matrix_cfg), &files, .{ .preflight_workspaces = fresh.workspaces() }, bx, mutantRunner(&env), observation());

    try expectEqual(@as(usize, 0), generated_in_baseline_dir);
    // One workspace for the file, shared by its modes like a mutant's, and removed.
    try expectEqual(@as(usize, 1), fresh.opened);
    try expectEqual(@as(usize, 1), fresh.closed);
    try expect(outcome.report.mutants.len > 0);
    for (outcome.report.mutants) |m| {
        try expect(m.test_selection.fallback_used);
        try expectEqualStrings("zig build test", m.test_selection.commands[0]);
        const pf = m.test_selection.preflight_commands;
        try expectEqual(@as(usize, 1), pf.len);
        try expectEqual(report.CommandStatus.failed, pf[0].status);
    }
    try expectEqual(report.Violation.ok, report.validate(outcome.report));
}

test "a selection preflight whose workspace cannot be created is recorded skipped and falls back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    var fresh = FreshWorkspaces{ .can_create = false };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = reverify_src }};
    const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{ .preflight_workspaces = fresh.workspaces() }, baselineExecutor(&env), mutantRunner(&env), observation());

    try expectEqual(@as(usize, 0), fresh.closed);
    try expect(outcome.report.mutants.len > 0);
    for (outcome.report.mutants) |m| {
        try expect(m.test_selection.fallback_used);
        try expectEqualStrings("zig build test", m.test_selection.commands[0]);
        const pf = m.test_selection.preflight_commands;
        try expectEqual(@as(usize, 1), pf.len);
        try expectEqual(report.CommandStatus.skipped, pf[0].status);
        try expectEqualStrings(rc.preflight_workspace_skip_reason, pf[0].skip_reason.?);
        try expectEqualStrings("zig test src/calc.zig", pf[0].command.original);
    }
    try expectEqual(report.Violation.ok, report.validate(outcome.report));
}

// --- Orchestration / classification ---------------------------------------

test "baseline failure exits 3 with a baseline_failed report and no mutants" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = failure(), .mutant_outcome = pass() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};

    const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());

    try expectEqual(@as(u8, 3), outcome.exit_code);
    try expectEqual(report.RunStatus.baseline_failed, outcome.report.run.status);
    try expectEqual(report.BaselineStatus.failed, outcome.report.baseline.status);
    try expectEqual(@as(usize, 0), outcome.report.mutants.len);
    try expectEqual(@as(u32, 0), outcome.report.summary.total);
    try expectEqual(report.Violation.ok, report.validate(outcome.report));
}

test "a failing test kills the mutant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};

    const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());

    try expectEqual(@as(u8, 0), outcome.exit_code);
    try expectEqual(report.RunStatus.completed, outcome.report.run.status);
    try expectEqual(@as(usize, 1), outcome.report.mutants.len);
    try expectEqual(report.ResultStatus.killed, outcome.report.mutants[0].result.status);
    try expectEqual(@as(u32, 1), outcome.report.summary.killed);
    try expectEqual(@as(u32, 0), outcome.report.summary.survived);
    try expectEqualStrings("arithmetic_add_sub", outcome.report.mutants[0].operator);
    try expectEqual(report.Violation.ok, report.validate(outcome.report));
}

test "a passing test leaves the mutant surviving" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};

    const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());

    try expectEqual(@as(u8, 0), outcome.exit_code);
    try expectEqual(report.ResultStatus.survived, outcome.report.mutants[0].result.status);
    try expectEqual(@as(u32, 1), outcome.report.summary.survived);
    try expectEqual(report.Violation.ok, report.validate(outcome.report));
}

// A source with a same-file test (so selection narrows to `zig test <file>`,
// triggering configured reverification) and two mutable production sites.
const reverify_src =
    \\pub fn f(a: i32, b: i32) i32 {
    \\    return a + b;
    \\}
    \\pub fn g(a: i32, b: i32) i32 {
    \\    return a * b;
    \\}
    \\test "t" {
    \\    _ = f(1, 2);
    \\    _ = g(1, 2);
    \\}
;

test "configured reverification specs are parsed once per run, not once per surviving mutant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Both mutants survive (mock passes) and both need configured reverification
    // (the same-file selection narrowed away from `zig build test`), so Phase B.5
    // reverifies twice -- but the configured specs are constant across the loop.
    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = reverify_src }};

    rc.configured_specs_parse_count = 0;
    const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());

    try expectEqual(@as(u32, 2), outcome.report.summary.survived);
    // Hoisted: parsed once for the whole run, not once per surviving mutant.
    try expectEqual(@as(usize, 1), rc.configured_specs_parse_count);
}

test "selection specs are built once per file, not once per mutant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Two mutants share one source file; the selection commands are identical for
    // both, so the per-file selection specs must be built once.
    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = reverify_src }};

    rc.selection_specs_build_count = 0;
    const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());

    try expectEqual(@as(u32, 2), outcome.report.summary.total);
    // Memoized per file: built once, not once per mutant.
    try expectEqual(@as(usize, 1), rc.selection_specs_build_count);
}

test "the source index is built once per run, not scanned once per mutant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Two mutants over one source file: the path->source index is built ONCE for
    // the whole run, so each mutant's source lookup is an O(1) map get rather than
    // a fresh linear scan of `files` per candidate (the old O(M*F) behavior).
    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = reverify_src }};

    rc.source_index_builds.store(0, .monotonic);
    const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());

    try expectEqual(@as(u32, 2), outcome.report.summary.total);
    try expectEqual(@as(usize, 1), rc.source_index_builds.load(.monotonic));
}

test "each file's result-cache source hash is computed once per file, not once per mutant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Two mutants over one source file: the SHA-256 source hash is a pure function
    // of the file bytes (identical for both mutants), so Phase C computes it ONCE for
    // the file and reuses it, rather than re-hashing the whole file per mutant.
    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = reverify_src }};

    rc.source_hash_count.store(0, .monotonic);
    const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());

    try expectEqual(@as(u32, 2), outcome.report.summary.total);
    try expectEqual(@as(usize, 1), rc.source_hash_count.load(.monotonic));
}

test "each source file's AST is parsed once per run, not re-parsed for same-file selection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // One source file, two mutants, default same_file_then_package selection (the
    // file has a same-file test, so selection narrows). generateCandidates parses
    // the file to find candidates; the same-file selection must reuse that parse
    // via the per-file table instead of parsing the file a second time.
    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = reverify_src }};

    rc.ast_parse_count = 0;
    const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());

    try expectEqual(@as(u32, 2), outcome.report.summary.total);
    // Parsed exactly once for the single file, not once in generateCandidates and
    // again in selectionForFile.
    try expectEqual(@as(usize, 1), rc.ast_parse_count);
}

test "the enabled-operator set is scanned once per run, not once per raw candidate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // reverify_src yields two raw arithmetic candidates (f's `a + b`, g's `a * b`),
    // both enabled in cfg_toml. The prior code called enabled() once per raw
    // candidate, re-scanning cfg.mutators_enabled each time (O(M*E)). The membership
    // structure is now built once per run and reused for an O(1) check, so the scan
    // count must be 1 regardless of candidate count -- not 2 (one per candidate).
    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = reverify_src }};

    rc.enabled_operator_scan_count = 0;
    const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());

    try expectEqual(@as(u32, 2), outcome.report.summary.total);
    try expectEqual(@as(usize, 1), rc.enabled_operator_scan_count);
}

test "--fail-on-survivors exits 1 when a mutant survives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};

    const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{ .fail_on_survivors = true }, baselineExecutor(&env), mutantRunner(&env), observation());

    try expectEqual(@as(u8, 1), outcome.exit_code);
    try expectEqual(report.RunStatus.completed, outcome.report.run.status);
}

/// A mutant runner whose workspace could never be created: the real
/// `mutant_runner.run` classifies every mutant `invalid` (F-010).
fn invalidRunFn(ctx: *anyopaque, m: mutant.Mutant, source: []const u8, commands: []const []const u8, mode: report.Mode) mutant_runner.MutationResult {
    const env: *Env = @ptrCast(@alignCast(ctx));
    spinLock(&env.lock);
    defer spinUnlock(&env.lock);
    const ex = runner.Executor{ .ctx = env, .runFn = mutantCmd };
    return mutant_runner.run(env.arena, m, source, .create_failed, commands, env.cwd, ex, mode) catch @panic("mutant run failed");
}

// docs/CLI_SPEC.md "Exit Codes": `4` is "internal zentinel error or invalid
// mutant generation". The run used to look only at `summary.survived`, so a run
// in which zentinel could not judge a single mutant exited 0.
test "regression: a run with invalid mutants exits 4, with or without --fail-on-survivors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};
    const invalid_runner = rc.MutantRunner{ .ctx = &env, .runFn = invalidRunFn };

    for ([_]bool{ false, true }) |strict| {
        const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{ .fail_on_survivors = strict }, baselineExecutor(&env), invalid_runner, observation());
        try expectEqual(@as(u64, 1), outcome.report.summary.invalid);
        try expectEqual(@as(u8, 4), outcome.exit_code);
        // The run still completed and still reports every mutant.
        try expectEqual(report.RunStatus.completed, outcome.report.run.status);
        try expectEqual(@as(usize, 1), outcome.report.mutants.len);
    }
}

// The explicit decision for the other non-verdict statuses: only `survived`
// fails a strict run. A timeout is a detected mutant, and a compile error or
// compiler crash is not test evidence either way; they are named in the text
// summary instead of changing the exit code.
test "--fail-on-survivors is decided by survivors only: timeouts and kills exit 0" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};
    for ([_]runner.RawOutcome{ timedOut(), failure() }) |mutant_outcome| {
        var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = mutant_outcome };
        const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{ .fail_on_survivors = true }, baselineExecutor(&env), mutantRunner(&env), observation());
        try expectEqual(@as(u64, 0), outcome.report.summary.survived);
        try expectEqual(@as(u8, 0), outcome.exit_code);
    }
}

const multiline_src =
    \\const std = @import("std");
    \\
    \\pub fn make(gpa: std.mem.Allocator, n: usize) ![]u8 {
    \\    const buf = try gpa.alloc(u8, n);
    \\    errdefer {
    \\        gpa.free(buf);
    \\    }
    \\    if (n == 0) return error.Empty;
    \\    return buf;
    \\}
    \\
;

const multiline_cfg =
    \\[project]
    \\name = "sample"
    \\
    \\[mutators]
    \\enabled = ["errdefer_remove"]
    \\
    \\[test]
    \\commands = ["zig build test"]
    \\
;

// `diff` is documented as an array of lines. A span that crosses lines used to
// put the whole original into ONE element with only its first line prefixed:
// `"- errdefer {\n        gpa.free(buf);\n    }"`, which the text report then
// printed as unprefixed, unindented source lines.
test "regression: a multi-line mutation produces one prefixed diff element per line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    const files = [_]rc.FileSource{.{ .path = "src/make.zig", .source = multiline_src }};
    const outcome = try rc.run(a, loadCfg(a, multiline_cfg), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());

    try expectEqual(@as(usize, 1), outcome.report.mutants.len);
    const diff = outcome.report.mutants[0].diff;
    try expectEqual(@as(usize, 4), diff.len);
    try expectEqualStrings("-     errdefer {", diff[0]);
    try expectEqualStrings("-         gpa.free(buf);", diff[1]);
    try expectEqualStrings("-     }", diff[2]);
    try expectEqualStrings("+     errdefer {}", diff[3]);
    for (diff) |line| try expect(std.mem.findScalar(u8, line, '\n') == null);

    // Rendered text: every diff line is indented and prefixed.
    const text = try zentinel.report_text.render(a, outcome.report, .normal);
    try expect(std.mem.find(u8, text, "  -     errdefer {\n  -         gpa.free(buf);\n  -     }\n  +     errdefer {}\n") != null);
}

// A CRLF source split on `\n` alone left the `\r` of every line ending in the
// diff elements, which the text report then printed as a raw carriage return.
test "regression: diff lines of a CRLF source carry no carriage return" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    const crlf_src = try std.mem.replaceOwned(u8, a, multiline_src, "\n", "\r\n");
    const files = [_]rc.FileSource{.{ .path = "src/make.zig", .source = crlf_src }};
    const outcome = try rc.run(a, loadCfg(a, multiline_cfg), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());

    try expectEqual(@as(usize, 1), outcome.report.mutants.len);
    const diff = outcome.report.mutants[0].diff;
    try expectEqual(@as(usize, 4), diff.len);
    try expectEqualStrings("-     errdefer {", diff[0]);
    try expectEqualStrings("-         gpa.free(buf);", diff[1]);
    try expectEqualStrings("-     }", diff[2]);
    try expectEqualStrings("+     errdefer {}", diff[3]);
    // `original` keeps the exact source bytes, line endings included.
    try expect(std.mem.find(u8, outcome.report.mutants[0].original, "\r\n") != null);
}

test "a single-line mutation keeps the two-element diff" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};
    const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());

    const diff = outcome.report.mutants[0].diff;
    try expectEqual(@as(usize, 2), diff.len);
    try expectEqualStrings("-     return a + b;", diff[0]);
    try expectEqualStrings("+     return a - b;", diff[1]);
}

test "--operator filter narrows candidates to one operator" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const files = [_]rc.FileSource{
        .{ .path = "src/calc.zig", .source = calc_src },
        .{ .path = "src/helper.zig", .source = helper_src },
    };

    // Without a filter, both files contribute one candidate each.
    const all = try rc.run(a, loadCfg(a, cfg_toml), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());
    try expectEqual(@as(usize, 2), all.report.mutants.len);

    // With the filter, only the `*`->`/` candidate in helper.zig remains.
    const filtered = try rc.run(a, loadCfg(a, cfg_toml), &files, .{ .operator_filter = "arithmetic_mul_div" }, baselineExecutor(&env), mutantRunner(&env), observation());
    try expectEqual(@as(usize, 1), filtered.report.mutants.len);
    try expectEqualStrings("arithmetic_mul_div", filtered.report.mutants[0].operator);
    try expectEqualStrings("src/helper.zig", filtered.report.mutants[0].file);
}

test "enabled operator filtering happens before physical-edit dedupe in run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cfg =
        \\[project]
        \\name = "loop-only"
        \\
        \\[mutators]
        \\enabled = ["loop_boundary"]
        \\
        \\[test]
        \\commands = ["zig build test"]
        \\
    ;
    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const files = [_]rc.FileSource{.{
        .path = "src/loop.zig",
        .source =
        \\pub fn count(n: usize) usize {
        \\    var i: usize = 0;
        \\    while (i < n) : (i += 1) {}
        \\    return i;
        \\}
        ,
    }};

    const outcome = try rc.run(a, loadCfg(a, cfg), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());
    try expectEqual(@as(usize, 1), outcome.report.mutants.len);
    try expectEqualStrings("loop_boundary", outcome.report.mutants[0].operator);
    try expectEqual(report.ResultStatus.killed, outcome.report.mutants[0].result.status);
    try expectEqual(report.Violation.ok, report.validate(outcome.report));
}

test "--mutant filter selects exactly one durable id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const files = [_]rc.FileSource{
        .{ .path = "src/calc.zig", .source = calc_src },
        .{ .path = "src/helper.zig", .source = helper_src },
    };

    const all = try rc.run(a, loadCfg(a, cfg_toml), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());
    const chosen = all.report.mutants[0].id;

    const filtered = try rc.run(a, loadCfg(a, cfg_toml), &files, .{ .mutant_filter = chosen }, baselineExecutor(&env), mutantRunner(&env), observation());
    try expectEqual(@as(usize, 1), filtered.report.mutants.len);
    try expectEqualStrings(chosen, filtered.report.mutants[0].id);
}

test "run rejects invalid configured commands instead of misclassifying them" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bad_command_cfg =
        \\[project]
        \\name = "bad-command"
        \\
        \\[mutators]
        \\enabled = ["arithmetic_add_sub"]
        \\
        \\[test]
        \\commands = ["zig test 'unterminated"]
        \\
    ;
    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};

    try expectError(error.InvalidCommand, rc.run(a, loadCfg(a, bad_command_cfg), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation()));
}

test "--output outside the project root is rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};

    try expectError(error.OutputOutsideRoot, rc.run(a, loadCfg(a, cfg_toml), &files, .{ .output = "../escape.json" }, baselineExecutor(&env), mutantRunner(&env), observation()));
}

test "run reports parse failures instead of silently dropping a source file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    const files = [_]rc.FileSource{.{ .path = "src/broken.zig", .source = "pub fn broken(\n" }};

    try expectError(error.BackendParseError, rc.run(a, loadCfg(a, cfg_toml), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation()));
}

// A source with several arithmetic operators so a run produces multiple mutants
// to actually schedule across workers.
const three_ops_src = "pub fn f(a: i32, b: i32) i32 {\n    return a + b - a * b + b;\n}\n";

const jobs_toml =
    \\[project]
    \\name = "sample"
    \\
    \\[mutators]
    \\enabled = ["arithmetic_add_sub", "arithmetic_mul_div"]
    \\
    \\[test]
    \\commands = ["zig build test"]
    \\
    \\[run]
    \\jobs = 4
    \\
;

fn crashed() runner.RawOutcome {
    return .{ .exit_code = null, .timed_out = false, .crashed = true, .duration_ms = 0, .stdout = "", .stderr = "" };
}

test "normalized run.jobs > 1 enables the worker pool instead of being rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const files = [_]rc.FileSource{.{ .path = "src/f.zig", .source = three_ops_src }};

    // After this task, run.jobs = 4 runs the worker pool rather than returning an error.
    const outcome = try rc.run(a, loadCfg(a, jobs_toml), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());
    try expectEqual(report.RunStatus.completed, outcome.report.run.status);
    try expect(outcome.report.mutants.len >= 3);
    try expectEqual(report.Violation.ok, report.validate(outcome.report));
}

test "worker count does not change report mutant order, ids, or statuses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const files = [_]rc.FileSource{.{ .path = "src/f.zig", .source = three_ops_src }};

    var env1 = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const serial = try rc.run(a, loadCfg(a, cfg_toml), &files, .{ .jobs = 1 }, baselineExecutor(&env1), mutantRunner(&env1), observation());

    var env8 = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const parallel = try rc.run(a, loadCfg(a, cfg_toml), &files, .{ .jobs = 8 }, baselineExecutor(&env8), mutantRunner(&env8), observation());

    try expect(serial.report.mutants.len >= 3); // several mutants actually scheduled
    try expectEqual(serial.report.mutants.len, parallel.report.mutants.len);
    for (serial.report.mutants, parallel.report.mutants) |s, p| {
        try expectEqualStrings(s.id, p.id);
        try expectEqual(s.display_id, p.display_id);
        try expectEqualStrings(s.operator, p.operator);
        try expectEqualStrings(s.file, p.file);
        try expectEqual(s.result.status, p.result.status);
    }
    try expectEqual(serial.report.summary.killed, parallel.report.summary.killed);
    try expectEqual(serial.report.summary.survived, parallel.report.summary.survived);
    try expectEqual(report.Violation.ok, report.validate(parallel.report));
}

test "--jobs parses, defaults to null, and rejects non-positive or non-numeric values" {
    try expectEqual(@as(?usize, 4), (try rc.parseArgs(&.{ "--jobs", "4" })).jobs);
    try expect((try rc.parseArgs(&.{})).jobs == null);
    try expectError(error.InvalidJobs, rc.parseArgs(&.{ "--jobs", "0" }));
    try expectError(error.InvalidJobs, rc.parseArgs(&.{ "--jobs", "-1" }));
    try expectError(error.InvalidJobs, rc.parseArgs(&.{ "--jobs", "abc" }));
    try expectError(error.MissingValue, rc.parseArgs(&.{"--jobs"}));
}

test "--jobs overrides run.jobs and stays bounded for huge values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const files = [_]rc.FileSource{.{ .path = "src/f.zig", .source = three_ops_src }};

    // jobs_toml requests run.jobs = 4, but an explicit --jobs of 1 forces serial
    // execution, and a huge --jobs is clamped rather than spawning unbounded
    // threads; both still produce a valid report.
    var env_serial = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const serial = try rc.run(a, loadCfg(a, jobs_toml), &files, .{ .jobs = 1 }, baselineExecutor(&env_serial), mutantRunner(&env_serial), observation());
    try expectEqual(report.Violation.ok, report.validate(serial.report));

    var env_huge = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const huge = try rc.run(a, loadCfg(a, jobs_toml), &files, .{ .jobs = 100000 }, baselineExecutor(&env_huge), mutantRunner(&env_huge), observation());
    try expectEqual(serial.report.mutants.len, huge.report.mutants.len);
    try expectEqual(report.Violation.ok, report.validate(huge.report));
}

test "a crashing mutant command propagates its terminal status under parallel execution" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const files = [_]rc.FileSource{.{ .path = "src/f.zig", .source = three_ops_src }};

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = crashed() };
    const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{ .jobs = 8 }, baselineExecutor(&env), mutantRunner(&env), observation());
    try expect(outcome.report.mutants.len >= 3);
    for (outcome.report.mutants) |m| {
        try expectEqual(report.ResultStatus.compiler_crash, m.result.status);
    }
    try expectEqual(report.Violation.ok, report.validate(outcome.report));
}

// --- Option parsing --------------------------------------------------------

test "parseArgs reads every documented run option" {
    const args = [_][]const u8{ "--operator", "arithmetic_add_sub", "--mutant", "m_abc", "--fail-on-survivors", "--report", "json", "--output", "out/report.json" };
    const opts = try rc.parseArgs(&args);
    try expectEqualStrings("arithmetic_add_sub", opts.operator_filter.?);
    try expectEqualStrings("m_abc", opts.mutant_filter.?);
    try expect(opts.fail_on_survivors);
    try expectEqual(rc.ReportFormat.json, opts.report_format);
    try expectEqualStrings("out/report.json", opts.output.?);
}

test "parseArgs defaults are conservative" {
    const opts = try rc.parseArgs(&.{});
    try expect(opts.operator_filter == null);
    try expect(opts.mutant_filter == null);
    try expect(!opts.fail_on_survivors);
    try expectEqual(rc.ReportFormat.text, opts.report_format);
    try expect(opts.output == null);
}

test "parseArgs rejects unknown options and missing values instead of ignoring them" {
    try expectError(error.UnknownOption, rc.parseArgs(&.{"--nope"}));
    try expectError(error.MissingValue, rc.parseArgs(&.{"--operator"}));
    try expectError(error.MissingValue, rc.parseArgs(&.{"--output"}));
    try expectError(error.InvalidReportFormat, rc.parseArgs(&.{ "--report", "yaml" }));
    // --no-color is accepted as a no-op for CLI uniformity (CLI_SPEC: applies to
    // "all terminal output"); it must not be an unknown option.
    _ = try rc.parseArgs(&.{"--no-color"});
}

test "parseArgs rejects a duplicated value-taking option instead of letting the last value win" {
    // Regression: ZNTL_CLI_INVALID_OPTION covers duplicated options
    // (docs/ERROR_CODES.md), but value-taking flags previously silently kept
    // the last value (--jobs 2 --jobs 4 -> 4). Boolean/idempotent flags
    // (--quiet) are excluded: repeating them is harmless.
    try expectError(error.DuplicateOption, rc.parseArgs(&.{ "--jobs", "2", "--jobs", "4" }));
    try expectError(error.DuplicateOption, rc.parseArgs(&.{ "--report", "json", "--report", "text" }));
    try expectError(error.DuplicateOption, rc.parseArgs(&.{ "--operator", "arithmetic_add_sub", "--operator", "logical_and_or" }));
    try expectError(error.DuplicateOption, rc.parseArgs(&.{ "--output", "a.json", "--output", "b.json" }));
    // A single occurrence of each still parses.
    _ = try rc.parseArgs(&.{ "--jobs", "2", "--report", "json" });
}

test "parseArgs rejects an unknown --operator name instead of silently matching nothing" {
    // A mistyped operator must be a usage error, not a clean run over 0 mutants.
    try expectError(error.UnknownOperator, rc.parseArgs(&.{ "--operator", "not_a_real_operator_name" }));
    try expectError(error.UnknownOperator, rc.parseArgs(&.{ "--operator", "arithmetic_add" })); // truncated real name
    // A registered operator (including a Phase-2 one) still round-trips unchanged.
    try expectEqualStrings("loop_boundary", (try rc.parseArgs(&.{ "--operator", "loop_boundary" })).operator_filter.?);
}

test "parseArgs accepts jsonl and junit report formats" {
    try expectEqual(rc.ReportFormat.jsonl, (try rc.parseArgs(&.{ "--report", "jsonl" })).report_format);
    try expectEqual(rc.ReportFormat.junit, (try rc.parseArgs(&.{ "--report", "junit" })).report_format);
}

test "report format selection does not change canonical report data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};

    const as_text = try rc.run(a, loadCfg(a, cfg_toml), &files, .{ .report_format = .text }, baselineExecutor(&env), mutantRunner(&env), observation());
    const as_junit = try rc.run(a, loadCfg(a, cfg_toml), &files, .{ .report_format = .junit }, baselineExecutor(&env), mutantRunner(&env), observation());

    // The report data (and its canonical JSON) is identical regardless of the
    // chosen render format; --report only selects the renderer in the adapter.
    try expectEqualStrings(try report.toJson(a, as_text.report), try report.toJson(a, as_junit.report));
}

test "--verbose and --quiet parse as run options without affecting report data" {
    const verbose = try rc.parseArgs(&.{"--verbose"});
    try expect(verbose.verbose);
    try expect(!verbose.quiet);

    const quiet = try rc.parseArgs(&.{"--quiet"});
    try expect(quiet.quiet);
    try expect(!quiet.verbose);

    // Passing both is a usage error, not a silent quiet-wins; order does not
    // matter.
    try expectError(error.ConflictingOptions, rc.parseArgs(&.{ "--verbose", "--quiet" }));
    try expectError(error.ConflictingOptions, rc.parseArgs(&.{ "--quiet", "--verbose" }));

    // Verbosity is not an input to the deterministic run: identical reports.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};
    const loud = try rc.run(a, loadCfg(a, cfg_toml), &files, .{ .verbose = true }, baselineExecutor(&env), mutantRunner(&env), observation());
    const hushed = try rc.run(a, loadCfg(a, cfg_toml), &files, .{ .quiet = true }, baselineExecutor(&env), mutantRunner(&env), observation());
    try expectEqualStrings(try report.toJson(a, loud.report), try report.toJson(a, hushed.report));
}

test "--no-cache parses as a run option" {
    try expect((try rc.parseArgs(&.{"--no-cache"})).no_cache);
    try expect(!(try rc.parseArgs(&.{})).no_cache);
}

test "--no-cache disables the result cache but keeps build-cache isolation and report data" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};

    const cached = try rc.run(a, loadCfg(a, cfg_toml), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());
    const uncached = try rc.run(a, loadCfg(a, cfg_toml), &files, .{ .no_cache = true }, baselineExecutor(&env), mutantRunner(&env), observation());

    // Default: metadata-only key computation, result keys present, no reuse.
    try expectEqual(report.CacheMode.metadata_only, cached.cache.mode);
    try expect(cached.cache.enabled);
    try expectEqual(@as(usize, 1), cached.cache.result_keys.len);

    // --no-cache: result cache disabled with no result keys, but the Zig
    // build-cache isolation metadata is still present.
    try expectEqual(report.CacheMode.disabled, uncached.cache.mode);
    try expect(!uncached.cache.enabled);
    try expectEqual(@as(usize, 0), uncached.cache.result_keys.len);
    try expect(uncached.cache.build_cache.isolated);

    // Cache policy never changes mutant correctness: the reports are equivalent
    // up to the determinism-volatile fields (`duration_ms` and `diagnostics.cache`,
    // which legitimately differs -- metadata_only vs disabled -- by cache policy).
    try expect(report.equivalentIgnoringTiming(cached.report, uncached.report));
}

const cfg_cache_off =
    \\[project]
    \\name = "sample"
    \\
    \\[mutators]
    \\enabled = ["arithmetic_add_sub", "arithmetic_mul_div"]
    \\
    \\[test]
    \\commands = ["zig build test"]
    \\
    \\[cache]
    \\enabled = false
    \\
;

test "cache.enabled = false in config disables the result cache like --no-cache" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};

    // No --no-cache flag; the disable comes purely from the config field, which
    // was previously parsed and then ignored.
    const outcome = try rc.run(a, loadCfg(a, cfg_cache_off), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());
    try expectEqual(report.CacheMode.disabled, outcome.cache.mode);
    try expect(!outcome.cache.enabled);
    try expectEqual(@as(usize, 0), outcome.cache.result_keys.len);
}

// --- Deterministic JSON snapshots ------------------------------------------

fn checkSnapshot(a: std.mem.Allocator, path: []const u8, actual: []const u8) !void {
    const io = std.testing.io;
    const existing = std.Io.Dir.cwd().readFileAlloc(io, path, a, std.Io.Limit.limited(1 << 20)) catch |err| switch (err) {
        error.FileNotFound => return err,
        else => return err,
    };
    try expectEqualStrings(existing, actual);
}

test "snapshot: completed run with one killed mutant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};

    const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());
    const json = try report.toJson(a, outcome.report);
    try checkSnapshot(a, "test/snapshots/run_command_completed.json", json);
}

test "snapshot: baseline failure" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = failure(), .mutant_outcome = pass() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};

    const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());
    const json = try report.toJson(a, outcome.report);
    try checkSnapshot(a, "test/snapshots/run_command_baseline_failed.json", json);
}

test "snapshot: baseline timeout" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = timedOut(), .mutant_outcome = pass() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};

    const outcome = try rc.run(a, loadCfg(a, cfg_toml), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());
    try expectEqual(report.RunStatus.baseline_failed, outcome.report.run.status);
    const json = try report.toJson(a, outcome.report);
    try checkSnapshot(a, "test/snapshots/run_command_baseline_timeout.json", json);
}

// --- `run --backend` is list-mutants-only -----------------------

fn readDoc(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, a, std.Io.Limit.limited(1 << 20));
}

test "run rejects --backend with a dedicated error and the backend docs state the honest re-tag, list-mutants-only scope" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The experimental ZIR backend is reachable only from `list-mutants` (it
    // re-tags AST candidates and does no IR analysis). `run --backend <...>` is
    // rejected with a dedicated error -- not the generic UnknownOption, and never
    // silently ignored. The rejection is value-agnostic.
    try expectError(error.BackendNotInRun, rc.parseArgs(&.{ "--backend", "zir" }));
    try expectError(error.BackendNotInRun, rc.parseArgs(&.{ "--backend", "ast" }));
    // A real run option still parses (the dedicated rejection is specific to --backend).
    _ = try rc.parseArgs(&.{"--fail-on-survivors"});

    // The ZIR backend doc describes the prototype honestly: it re-tags AST
    // candidates and `--backend` is list-mutants-only (no IR-level analysis).
    // (The AIR backend was retired -- see docs/ZIR_BACKEND.md / root.zig.)
    {
        const text = try readDoc(a, "docs/ZIR_BACKEND.md");
        try expect(std.mem.find(u8, text, "re-tag") != null);
        try expect(std.mem.find(u8, text, "list-mutants") != null);
    }
}

test "regression: an unknown run option is handed back so the adapter can name it" {
    var unknown: ?[]const u8 = null;
    try expectError(error.UnknownOption, rc.parseArgsNoting(&.{ "--fail-on-survivors", "--frobnicate", "--quiet" }, &unknown));
    try expectEqualStrings("--frobnicate", unknown.?);

    // Any other failure, and success, leave it unset.
    unknown = null;
    try expectError(error.MissingValue, rc.parseArgsNoting(&.{"--jobs"}, &unknown));
    try expect(unknown == null);
    _ = try rc.parseArgsNoting(&.{"--quiet"}, &unknown);
    try expect(unknown == null);
}

test "joinCommands is injective: distinct command vectors never collide into one key field" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The classic ambiguity the prior " && " join produced: one command that
    // literally contains " && " vs two separate commands. Length-prefixing keeps
    // them distinct.
    const one = try rc.joinCommands(a, &.{"a && b"});
    const two = try rc.joinCommands(a, &.{ "a", "b" });
    try expect(!std.mem.eql(u8, one, two));

    // Deterministic and stable for the same input.
    const again = try rc.joinCommands(a, &.{ "a", "b" });
    try expectEqualStrings(two, again);

    // Empty vs a single empty command are distinct, too.
    const none = try rc.joinCommands(a, &.{});
    const empty1 = try rc.joinCommands(a, &.{""});
    try expect(!std.mem.eql(u8, none, empty1));
}

// --- Per-mutant progress (docs/CLI_SPEC.md "Run progress") ------------------

const ProgressRecord = struct {
    completed: usize,
    total: usize,
    status: report.ResultStatus,
    operator: []const u8,
    file: []const u8,
    line: u32,
};

/// Collecting progress sink for tests. Single-threaded here (run.jobs = 1), so
/// the arena append needs no locking.
const ProgressCollector = struct {
    arena: std.mem.Allocator,
    events: std.ArrayList(ProgressRecord) = .empty,

    fn notify(ctx: *anyopaque, completed: usize, total: usize, ev: rc.ProgressEvent) void {
        const self: *ProgressCollector = @ptrCast(@alignCast(ctx));
        self.events.append(self.arena, .{
            .completed = completed,
            .total = total,
            .status = ev.status,
            .operator = ev.operator,
            .file = ev.file,
            .line = ev.line,
        }) catch @panic("out of memory");
    }
};

test "run notifies the progress sink once per mutant with completion counts and concrete facts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    const cfg = loadCfg(a, cfg_toml);
    // One add and one mul mutation site, both on line 2.
    const src = "pub fn calc(a: i32, b: i32) i32 {\n    return (a + b) * 2;\n}\n";
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = src }};

    var collector = ProgressCollector{ .arena = a };
    var options = rc.Options{};
    options.progress = .{ .ctx = &collector, .notifyFn = ProgressCollector.notify };

    const out = try rc.run(a, cfg, &files, options, baselineExecutor(&env), mutantRunner(&env), observation());
    try expectEqual(@as(u64, 2), out.report.summary.total);

    // Exactly one event per mutant; serial completion counts are 1..N in order.
    try expectEqual(@as(usize, 2), collector.events.items.len);
    try expectEqual(@as(usize, 1), collector.events.items[0].completed);
    try expectEqual(@as(usize, 2), collector.events.items[1].completed);

    var saw_add_sub = false;
    var saw_mul_div = false;
    for (collector.events.items) |ev| {
        try expectEqual(@as(usize, 2), ev.total);
        // The passing mock test command means each mutant survives; the event
        // carries that concrete Phase B status, not a placeholder.
        try expectEqual(report.ResultStatus.survived, ev.status);
        try expectEqualStrings("src/calc.zig", ev.file);
        try expectEqual(@as(u32, 2), ev.line);
        if (std.mem.eql(u8, ev.operator, "arithmetic_add_sub")) {
            try expect(!saw_add_sub);
            saw_add_sub = true;
        } else if (std.mem.eql(u8, ev.operator, "arithmetic_mul_div")) {
            try expect(!saw_mul_div);
            saw_mul_div = true;
        } else {
            return error.TestUnexpectedResult;
        }
    }
    try expect(saw_add_sub);
    try expect(saw_mul_div);
}

test "a baseline failure emits no progress events because no mutant runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = failure(), .mutant_outcome = pass() };
    const cfg = loadCfg(a, cfg_toml);
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};

    var collector = ProgressCollector{ .arena = a };
    var options = rc.Options{};
    options.progress = .{ .ctx = &collector, .notifyFn = ProgressCollector.notify };

    const out = try rc.run(a, cfg, &files, options, baselineExecutor(&env), mutantRunner(&env), observation());
    try expectEqual(@as(u8, 3), out.exit_code);
    try expectEqual(@as(usize, 0), collector.events.items.len);
}

test "a null progress sink (the --quiet wiring) is simply never called" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = pass() };
    const cfg = loadCfg(a, cfg_toml);
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};

    // Options default to progress == null; the run must complete identically.
    const out = try rc.run(a, cfg, &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());
    try expectEqual(@as(u8, 0), out.exit_code);
    try expectEqual(@as(u64, 1), out.report.summary.total);
}

// --- An empty --mutant selection is a usage error ------------------------------

fn countingBaseline(ctx: *anyopaque, argv: []const []const u8) runner.RawOutcome {
    _ = argv;
    const calls: *usize = @ptrCast(@alignCast(ctx));
    calls.* += 1;
    return pass();
}

// `run --mutant <unknown id>` ran the baseline and reported "0 mutants" with
// exit code 0, even under --fail-on-survivors.
test "regression: --mutant naming no mutant fails before the baseline runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    var baseline_calls: usize = 0;
    const bx = runner.Executor{ .ctx = &baseline_calls, .runFn = countingBaseline };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};
    for ([_][]const u8{ "m_00000000000000000000000000", "1" }) |id| {
        try expectError(error.UnknownMutant, rc.run(a, loadCfg(a, cfg_toml), &files, .{ .mutant_filter = id, .fail_on_survivors = true }, bx, mutantRunner(&env), observation()));
    }
    try expectEqual(@as(usize, 0), baseline_calls);
}

test "--mutant naming a real mutant runs exactly that mutant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var env = Env{ .arena = a, .baseline_outcome = pass(), .mutant_outcome = failure() };
    const files = [_]rc.FileSource{.{ .path = "src/calc.zig", .source = calc_src }};
    const all = try rc.run(a, loadCfg(a, cfg_toml), &files, .{}, baselineExecutor(&env), mutantRunner(&env), observation());
    try expect(all.report.mutants.len > 0);
    const id = all.report.mutants[0].id;
    const one = try rc.run(a, loadCfg(a, cfg_toml), &files, .{ .mutant_filter = id }, baselineExecutor(&env), mutantRunner(&env), observation());
    try expectEqual(@as(usize, 1), one.report.mutants.len);
    try expectEqualStrings(id, one.report.mutants[0].id);
}
