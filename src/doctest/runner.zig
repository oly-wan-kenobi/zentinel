// Layer: deterministic_core
//
// Normal doctest execution for Zig, CLI, and config cases (docs/DOCTEST_SPEC.md,
// docs/DOCTEST_ARCHITECTURE.md "Execution Strategy"). No mutation support, no
// snapshot matching, no cache. Status is determined only by deterministic
// execution: Zig/CLI cases run their command through the injected `Executor`
// (the real process spawner is wired by the CLI; tests inject a mock), config
// cases validate through the in-tree config parser (no process). CLI examples
// may only invoke `zentinel` and must be one shell-free command line, or they
// are rejected with ZNTL_DOCTEST_COMMAND_REJECTED. Every command runs inside a
// workspace generated through the injected workspace provider -- a Zig case in a
// directory holding `src/doctest.zig`, a CLI case in a copy of the project --
// so repository files are never modified.
const std = @import("std");
const case = @import("case.zig");
const workspace = @import("workspace.zig");
const proc = @import("../runner.zig");
const command = @import("../command.zig");
const config = @import("../config.zig");
const error_codes = @import("../error_codes.zig");

/// Public doctest-policy diagnostic for a CLI doctest command that is not an
/// allowed `zentinel` shell-free invocation (docs/ERROR_CODES.md). The parser's
/// ZNTL_DOCTEST_* codes live in src/error_codes.zig; this command-policy code is
/// owned by the runner that enforces it.
pub const command_rejected_code = "ZNTL_DOCTEST_COMMAND_REJECTED";

/// Public diagnostic for a per-case workspace-creation failure (transient or
/// environmental: disk full, restrictive permissions, a pre-existing non-dir at
/// the content-addressed workspace path). The failure isolates to the one case as
/// `.invalid` rather than aborting the whole run -- symmetric with the mutation
/// path, which folds a workspace `create_failed` into an `invalid` mutant.
pub const workspace_failed_code = error_codes.doctest_workspace_failed;

/// Ordinary doctest statuses (docs/DOCTEST_SPEC.md). `expected_compile_error` is
/// a pass status for `zig compile_fail` only.
pub const Status = enum {
    passed,
    failed,
    compile_error,
    expected_compile_error,
    timeout,
    skipped,
    invalid,

    pub fn toString(self: Status) []const u8 {
        return @tagName(self);
    }
};

pub const Diagnostic = struct {
    code: []const u8,
    message: []const u8,
};

pub const CaseResult = struct {
    id: []const u8,
    kind: case.CaseKind,
    status: Status,
    /// Original command string when a command was executed, else null.
    command: ?[]const u8,
    argv: ?[]const []const u8,
    /// Process exit code; null on timeout/abnormal termination or non-command cases.
    exit_code: ?i64,
    timed_out: bool,
    /// Bounded excerpts for the report. Never match expectations against
    /// these: an excerpt is cut at `proc.excerpt_limit`.
    stdout_excerpt: []const u8,
    stderr_excerpt: []const u8,
    /// Skip reason for skipped cases, else null.
    skip_reason: ?[]const u8,
    diagnostics: []const Diagnostic,
    /// Full captured output (bounded only by the executor's capture limit).
    /// Expectation blocks are matched against these.
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    /// Project-relative workspace the command ran in; "" when the case ran no
    /// command.
    workspace_dir: []const u8 = "",
};

/// One process to run for a doctest case.
pub const Invocation = struct {
    /// Shell-free argv; `argv[0]` is `zig` or `zentinel`.
    argv: []const []const u8,
    /// Project-relative working directory: the case's generated workspace.
    cwd: []const u8,
};

/// Process execution abstraction for doctest commands. Unlike the shared
/// mutation `proc.Executor`, every doctest command carries its own working
/// directory (its generated workspace).
pub const Executor = struct {
    ctx: *anyopaque,
    runFn: *const fn (ctx: *anyopaque, inv: Invocation) proc.RawOutcome,

    pub fn run(self: Executor, inv: Invocation) proc.RawOutcome {
        return self.runFn(self.ctx, inv);
    }
};

pub const Context = struct {
    arena: std.mem.Allocator,
    /// Project root / cwd label recorded in evidence.
    root: []const u8,
    zig_version: []const u8,
    executor: Executor,
    provider: workspace.Provider,
    /// Doctest run id; names the per-run workspace container so concurrent
    /// runs never share a workspace. Empty only in unit tests.
    run_id: []const u8 = "",
};

/// runCase never propagates a workspace-creation failure: runZig isolates it as
/// an `.invalid` case, so the only run-wide error a case can raise is OOM.
pub const RunError = std.mem.Allocator.Error;

/// 1 if any case has a status other than passed/skipped/expected_compile_error,
/// else 0 (docs/DOCTEST_SPEC.md exit semantics). Invalid CLI/selector usage
/// (exit 2) and internal errors (exit 4) are handled at the CLI layer.
pub fn exitCode(results: []const CaseResult) u8 {
    for (results) |r| {
        switch (r.status) {
            .passed, .skipped, .expected_compile_error => {},
            else => return 1,
        }
    }
    return 0;
}

pub fn runCase(ctx: Context, c: case.Case, content: []const u8) RunError!CaseResult {
    return switch (c.kind) {
        .config => runConfig(ctx, c, content, true),
        .config_fail => runConfig(ctx, c, content, false),
        .cli => runCli(ctx, c, content),
        .zig_compile_pass => runZig(ctx, c, content, .compile_pass),
        .zig_test => runZig(ctx, c, content, .zig_test),
        .zig_compile_fail => runZig(ctx, c, content, .compile_fail),
        // Mutation cases are validated only by `zentinel doctest --mutate`.
        .mutation => skipped(ctx, c, "mutation cases require doctest --mutate"),
    };
}

fn runConfig(ctx: Context, c: case.Case, content: []const u8, expect_pass: bool) RunError!CaseResult {
    var diag: config.Diagnostic = .{};
    const valid = if (config.load(ctx.arena, content, &diag)) |_| true else |err| switch (err) {
        error.Invalid => false,
        error.OutOfMemory => return error.OutOfMemory,
    };
    const status: Status = if (valid == expect_pass) .passed else .failed;
    // On a validation failure, surface the deterministic config diagnostic as the
    // case output so a `text output` expectation block can verify the documented
    // reason. A valid config has no diagnostic.
    const out: []const u8 = if (valid) "" else try ctx.arena.print("error[{s}]: {s}", .{ diag.code.token(), diag.message });
    var r = base(c, status, null, null, null, false, try bounded(ctx.arena, out), "", null, &.{});
    r.stdout = out;
    return r;
}

fn workspaceFailed(ctx: Context, c: case.Case) RunError!CaseResult {
    const diags = try ctx.arena.dupe(Diagnostic, &.{.{ .code = workspace_failed_code, .message = "could not create the doctest workspace for this case" }});
    return base(c, .invalid, null, null, null, false, "", "", null, diags);
}

/// The case's command could not be started in its workspace (the program is
/// missing, no processes are left), so nothing ran and the documentation was
/// not checked. Like a workspace that cannot be created, the case is
/// `invalid`: never `failed` or `compile_error`, which would blame the example.
fn couldNotRun(ctx: Context, c: case.Case, argv: []const []const u8, err_name: []const u8) RunError!CaseResult {
    const program = if (argv.len > 0) argv[0] else "";
    const message = try ctx.arena.print("could not run `{s}` in the doctest workspace: {s}", .{ program, err_name });
    const diags = try ctx.arena.dupe(Diagnostic, &.{.{ .code = workspace_failed_code, .message = message }});
    return base(c, .invalid, null, null, null, false, "", "", null, diags);
}

fn runCli(ctx: Context, c: case.Case, content: []const u8) RunError!CaseResult {
    // A CLI doctest is a single command line; fenced block content carries a
    // trailing newline that is not an argv delimiter, so trim it first.
    const cmd_line = std.mem.trim(u8, content, " \t\r\n");
    // More than one line is not one command: the argv parser only splits on
    // spaces and tabs, so a newline would be embedded in an argument.
    if (std.mem.findAny(u8, cmd_line, "\r\n") != null) {
        return rejected(ctx, c, "doctest CLI block must contain exactly one command line");
    }
    const parsed = try command.parse(ctx.arena, cmd_line);
    const argv = switch (parsed) {
        .ok => |a| a,
        .invalid => return rejected(ctx, c, "doctest CLI command is not valid shell-free argv"),
    };
    if (argv.len == 0 or !std.mem.eql(u8, argv[0], "zentinel")) {
        return rejected(ctx, c, "doctest CLI command must invoke zentinel");
    }
    // The copy is the only tree the command may touch, and zentinel resolves
    // its paths against `--root` (or the working directory). A path argument
    // that leaves the copy -- `--root ../../..`, `--output /abs` -- would
    // read or overwrite the real repository, so it is refused before anything
    // runs (docs/DOCTEST_SPEC.md "CLI Example Tests").
    for (argv[1..]) |arg| {
        if (escapingPathIn(arg)) |path| {
            return rejected(ctx, c, try ctx.arena.print(
                "doctest CLI argument `{s}` leaves the project copy: a path in a CLI doctest must be relative and stay inside the copy (no absolute path, drive prefix or `..` segment)",
                .{path},
            ));
        }
    }

    // The command runs in a generated copy of the project, never in the
    // repository itself (docs/DOCTEST_SPEC.md "CLI Example Tests").
    const plan = try workspace.cliPlan(ctx.arena, ctx.run_id, c.id, cmd_line, ctx.zig_version);
    ctx.provider.materialize(plan) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.WorkspaceCreateFailed => return workspaceFailed(ctx, c),
    };
    const raw = ctx.executor.run(.{ .argv = argv, .cwd = plan.dir });
    ctx.provider.release(plan);
    if (raw.spawn_error) |err_name| return couldNotRun(ctx, c, argv, err_name);

    var r = base(
        c,
        classifyCommand(raw),
        cmd_line,
        argv,
        if (raw.timed_out or raw.crashed) null else raw.exit_code,
        raw.timed_out,
        try bounded(ctx.arena, raw.stdout),
        try bounded(ctx.arena, raw.stderr),
        null,
        &.{},
    );
    r.stdout = raw.stdout;
    r.stderr = raw.stderr;
    r.workspace_dir = plan.dir;
    return r;
}

/// The part of one CLI doctest argument that names a path outside the
/// project copy, or null. Every argument is treated as a possible path, so a
/// path option added later is covered without a list to keep in sync: the
/// whole argument, the value of an `--option=value` spelling, and each entry
/// of a comma-separated list (`--scope-files a,b`). A path leaves the copy
/// when it is absolute (`/x`, `\\x`, `C:\x`), carries a drive prefix
/// (`C:x`), or has a `..` segment anywhere; the copy's own symlinks never
/// point out of it (worker_pool.copyProjectTree), so no other spelling can.
pub fn escapingPathIn(arg: []const u8) ?[]const u8 {
    var parts = std.mem.splitAny(u8, arg, "=,");
    while (parts.next()) |part| {
        if (leavesCopy(part)) return part;
    }
    return null;
}

fn leavesCopy(path: []const u8) bool {
    if (path.len == 0) return false;
    if (path[0] == '/' or path[0] == '\\') return true;
    if (path.len >= 2 and std.ascii.isAlphabetic(path[0]) and path[1] == ':') return true;
    var segments = std.mem.tokenizeAny(u8, path, "/\\");
    while (segments.next()) |seg| {
        if (std.mem.eql(u8, seg, "..")) return true;
    }
    return false;
}

const ZigMode = enum { compile_pass, zig_test, compile_fail };

fn runZig(ctx: Context, c: case.Case, content: []const u8, mode: ZigMode) RunError!CaseResult {
    // Compile-pass and compile-fail snippets get a generated block that forces
    // semantic analysis of every top-level declaration; `zig test` snippets are
    // written as-is (their tests reference what they exercise).
    const source = switch (mode) {
        .zig_test => content,
        .compile_pass, .compile_fail => try workspace.analyzedSource(ctx.arena, content),
    };
    const plan = try workspace.zigPlanWithSource(ctx.arena, ctx.run_id, c.id, content, source, ctx.zig_version);
    // A per-case workspace-creation failure isolates to THIS case as `.invalid`
    // (symmetric with the mutation path, where mutant_runner folds a workspace
    // create_failed into an `invalid` mutant), never aborting the whole run --
    // which would discard every other case's verdict and emit no report.
    // OutOfMemory is a genuine run-wide error and still propagates.
    ctx.provider.materialize(plan) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.WorkspaceCreateFailed => return workspaceFailed(ctx, c),
    };

    // The command runs with the workspace as its working directory, so the
    // recorded argv and every compiler diagnostic use the stable relative path
    // `src/doctest.zig` regardless of the run id in the workspace path. A
    // compile-fail snippet is compiled but never executed (`--test-no-exec`): a
    // runtime test failure can then never be mistaken for a compiler error.
    const argv = try ctx.arena.dupe([]const u8, switch (mode) {
        .compile_fail => &.{ "zig", "test", "--test-no-exec", workspace.zig_source_path },
        .compile_pass, .zig_test => &.{ "zig", "test", workspace.zig_source_path },
    });
    const raw = ctx.executor.run(.{ .argv = argv, .cwd = plan.dir });
    ctx.provider.release(plan);
    if (raw.spawn_error) |err_name| return couldNotRun(ctx, c, argv, err_name);

    var r = base(
        c,
        classifyZig(raw, mode),
        try std.mem.join(ctx.arena, " ", argv),
        argv,
        if (raw.timed_out or raw.crashed) null else raw.exit_code,
        raw.timed_out,
        try bounded(ctx.arena, raw.stdout),
        try bounded(ctx.arena, raw.stderr),
        null,
        &.{},
    );
    r.stdout = raw.stdout;
    r.stderr = raw.stderr;
    r.workspace_dir = plan.dir;
    return r;
}

fn classifyCommand(raw: proc.RawOutcome) Status {
    if (raw.timed_out) return .timeout;
    if (raw.crashed) return .failed;
    if (raw.exit_code) |code| return if (code == 0) .passed else .failed;
    return .failed;
}

/// True when `stderr` carries a source-located Zig compiler diagnostic
/// (`<path>:<line>:<column>: error: ...`). This is what separates "the snippet
/// did not compile" from every other non-zero `zig test` exit (a failing test,
/// a crashed test binary). A missing root source file is reported by Zig in the
/// same shape (`unable to load ...`) but says nothing about the snippet's code,
/// so it does not count.
pub fn hasCompilerError(stderr: []const u8) bool {
    const marker = ": error: ";
    var lines = std.mem.splitScalar(u8, stderr, '\n');
    while (lines.next()) |line| {
        const at = std.mem.find(u8, line, marker) orelse continue;
        if (std.mem.startsWith(u8, line[at + marker.len ..], "unable to load ")) continue;
        // Require `:<digits>:<digits>` immediately before the marker.
        var i = at;
        var groups: usize = 0;
        while (groups < 2) : (groups += 1) {
            const digits_end = i;
            while (i > 0 and line[i - 1] >= '0' and line[i - 1] <= '9') i -= 1;
            if (i == digits_end or i == 0 or line[i - 1] != ':') break;
            i -= 1;
        }
        if (groups == 2) return true;
    }
    return false;
}

fn classifyZig(raw: proc.RawOutcome, mode: ZigMode) Status {
    if (raw.timed_out) return .timeout;
    const compiler_error = hasCompilerError(raw.stderr);
    switch (mode) {
        .compile_fail => {
            // The snippet must be rejected by the compiler. A crashed compiler
            // is not an expected diagnostic, and a non-zero exit without a
            // compiler diagnostic (environment failure, missing file) is not a
            // compile error of the documented code.
            if (raw.crashed) return .compile_error;
            const code = raw.exit_code orelse return .compile_error;
            if (code == 0) return .failed;
            return if (compiler_error) .expected_compile_error else .failed;
        },
        .compile_pass => {
            if (raw.crashed) return .compile_error;
            const code = raw.exit_code orelse return .compile_error;
            if (code == 0) return .passed;
            // Tests inside a plain `zig` block still run; a failing one is a
            // failed example, not a compile error.
            return if (compiler_error) .compile_error else .failed;
        },
        .zig_test => {
            // A crash during a `zig test` invocation is a test failure, not a
            // compile error. `zig test` compiles then runs the test binary; a
            // crash (compiler crash during compilation OR test-binary crash at
            // runtime) means the snippet's tests did not pass, so `.failed` is
            // the accurate verdict. This matches `classifyCommand`, which also
            // maps a crash to `.failed`. The Status enum has no
            // `compiler_crash` variant.
            if (raw.crashed) return .failed;
            const code = raw.exit_code orelse return .failed;
            if (code == 0) return .passed;
            return if (compiler_error) .compile_error else .failed;
        },
    }
}

/// A rejected CLI example never executes, so it records no command evidence
/// (`case.command` is null); the diagnostic carries the reason.
fn rejected(ctx: Context, c: case.Case, message: []const u8) RunError!CaseResult {
    const diags = try ctx.arena.dupe(Diagnostic, &.{.{ .code = command_rejected_code, .message = message }});
    return base(c, .invalid, null, null, null, false, "", "", null, diags);
}

fn skipped(ctx: Context, c: case.Case, reason: []const u8) RunError!CaseResult {
    _ = ctx;
    return base(c, .skipped, null, null, null, false, "", "", reason, &.{});
}

/// Public diagnostic on a case whose producer block declares `skip:<os>` for the
/// platform the run is on (docs/DOCTEST_BLOCK_FORMATS.md "Skipping on one
/// platform"). It carries the reason into the report, which has no other place
/// for it; the case is `skipped`, not failed.
pub const skipped_on_platform_code = "ZNTL_DOCTEST_SKIPPED_ON_PLATFORM";

/// A case not run because its producer declares `skip:<os>` for `os`: nothing
/// is materialized or executed.
pub fn skippedOnPlatform(ctx: Context, c: case.Case, os: std.Target.Os.Tag) RunError!CaseResult {
    const reason = try ctx.arena.print("not run on {s} (skip:{s})", .{ @tagName(os), @tagName(os) });
    const diags = try ctx.arena.dupe(Diagnostic, &.{.{ .code = skipped_on_platform_code, .message = reason }});
    return base(c, .skipped, null, null, null, false, "", "", reason, diags);
}

fn base(
    c: case.Case,
    status: Status,
    cmd: ?[]const u8,
    argv: ?[]const []const u8,
    exit_code: ?i64,
    timed_out: bool,
    stdout_excerpt: []const u8,
    stderr_excerpt: []const u8,
    skip_reason: ?[]const u8,
    diagnostics: []const Diagnostic,
) CaseResult {
    return .{
        .id = c.id,
        .kind = c.kind,
        .status = status,
        .command = cmd,
        .argv = argv,
        .exit_code = exit_code,
        .timed_out = timed_out,
        .stdout_excerpt = stdout_excerpt,
        .stderr_excerpt = stderr_excerpt,
        .skip_reason = skip_reason,
        .diagnostics = diagnostics,
    };
}

fn bounded(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    const len = proc.utf8BoundaryLen(text, proc.excerpt_limit);
    return arena.dupe(u8, text[0..len]);
}
