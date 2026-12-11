// Layer: deterministic_core
//
// Baseline test-command runner (docs/REPORT_FORMAT.md, docs/SANDBOX_SECURITY.md).
// The runner parses configured command strings into argv with the shared
// src/command.zig parser, executes them through an injected `Executor`
// abstraction, and deterministically classifies each result and the overall
// baseline status. Process spawning itself is a side_effect_adapter concern: the
// real `Executor` is wired by the run command / binary, while unit tests inject
// a deterministic mock. This keeps classification pure and testable through the
// deterministic-core hub without depending on machine-specific commands.
const std = @import("std");
const builtin = @import("builtin");
const command = @import("command.zig");
const report = @import("report.zig");
const safety_modes = @import("safety_modes.zig");
const worker_pool = @import("worker_pool.zig");

/// Bound for normalized command output excerpts (docs/SANDBOX_SECURITY.md).
pub const excerpt_limit = 4096;

/// The exact keys copied from the parent environment into the minimal command
/// environment (docs/SANDBOX_SECURITY.md). Locale (`LC_ALL`/`LANG`) is forced to
/// `C` separately, so it is intentionally not in this copy list.
pub const env_allowlist = [_][]const u8{ "PATH", "HOME", "TMPDIR", "ZIG_GLOBAL_CACHE_DIR", "ZIG_LOCAL_CACHE_DIR" };

/// Keys copied on Windows only, on top of `env_allowlist`. `PATHEXT` is how a bare
/// command name resolves to a file there (`zig` to `zig.exe`), and the lookup reads
/// the environment of the process doing the spawning, not the one it hands its
/// child. A test command that itself starts a program by name (a nested `zentinel`
/// probing `zig version`, a build step running `git`) therefore finds nothing when
/// it is started without `PATHEXT`, even with `PATH` intact.
pub const windows_env_allowlist = [_][]const u8{"PATHEXT"};

/// The marker every process a doctest starts carries, so a `zentinel doctest`
/// started inside a doctest refuses to run (docs/DOCTEST_SPEC.md). It is copied
/// into the minimal command environment whenever zentinel itself has it: a CLI
/// doctest that runs `zentinel run` hands it on to that run's test commands, so
/// a suite that runs `zentinel doctest` cannot recurse through the run.
/// Outside a doctest it is absent and nothing is synthesized.
pub const doctest_active_env_var = "ZENTINEL_DOCTEST_ACTIVE";

/// The keys `os_tag` adds to `env_allowlist` (docs/SANDBOX_SECURITY.md).
pub fn platformEnvAllowlist(os_tag: std.Target.Os.Tag) []const []const u8 {
    return if (os_tag == .windows) &windows_env_allowlist else &.{};
}

/// Build the minimal command environment from a parent environment: copy only the
/// allowlisted keys that are present (absent keys are omitted, never synthesized;
/// the host platform's `platformEnvAllowlist` keys and `doctest_active_env_var`
/// count as allowlisted),
/// force `LC_ALL=C`/`LANG=C` for deterministic, locale-independent tool output, and
/// force a cwd-relative `ZIG_LOCAL_CACHE_DIR` (docs/SANDBOX_SECURITY.md). This makes
/// the report's `environment_policy = minimal` label truthful -- the real executor
/// passes exactly this restricted map, not the inherited developer environment.
///
/// The forced `ZIG_LOCAL_CACHE_DIR` enforces the documented per-worker cache
/// isolation regardless of host env: each test command runs with cwd = its own
/// per-mutant workspace, so a cwd-relative local cache resolves to THAT workspace's
/// `.zig-cache`. `ZIG_LOCAL_CACHE_DIR` is in the allowlist, so without this override
/// a host-set absolute value would be forwarded and collapse every parallel worker's
/// local cache into one shared directory -- violating docs/PERFORMANCE_STRATEGY.md
/// and docs/SANDBOX_SECURITY.md ("No two workers may write the same local cache").
/// Pure: it transforms one map into a new owned map and never spawns a process.
pub fn minimalEnviron(gpa: std.mem.Allocator, parent: *const std.process.Environ.Map) std.mem.Allocator.Error!std.process.Environ.Map {
    return minimalEnvironWith(gpa, parent, &.{});
}

/// `minimalEnviron` plus the `test.env_passthrough` names: each named variable the
/// parent has is copied into the map, exactly like an allowlisted key.
pub fn minimalEnvironWith(gpa: std.mem.Allocator, parent: *const std.process.Environ.Map, passthrough: []const []const u8) std.mem.Allocator.Error!std.process.Environ.Map {
    return minimalEnvironFor(gpa, parent, passthrough, builtin.os.tag);
}

/// `minimalEnvironWith` for a named platform, which decides the platform keys
/// alone. The production callers pass the host; a test names each platform, so
/// the Windows policy is checked on every host.
pub fn minimalEnvironFor(gpa: std.mem.Allocator, parent: *const std.process.Environ.Map, passthrough: []const []const u8, os_tag: std.Target.Os.Tag) std.mem.Allocator.Error!std.process.Environ.Map {
    var out = std.process.Environ.Map.init(gpa);
    errdefer out.deinit();
    for (env_allowlist) |key| {
        if (parent.get(key)) |value| try out.put(key, value);
    }
    for (platformEnvAllowlist(os_tag)) |key| {
        if (parent.get(key)) |value| try out.put(key, value);
    }
    // `test.env_passthrough`: named keys the project declares its suite needs (a
    // database DSN). Copied exactly like the allowlist, absent keys omitted, and
    // hashed into the report's environment_hash like everything else in this map.
    for (passthrough) |key| {
        if (parent.get(key)) |value| try out.put(key, value);
    }
    if (parent.get(doctest_active_env_var)) |value| try out.put(doctest_active_env_var, value);
    try out.put("LC_ALL", "C");
    try out.put("LANG", "C");
    // Override any forwarded ZIG_LOCAL_CACHE_DIR with the cwd-relative per-workspace
    // cache (worker_pool.cacheDirIn, the canonical workspace cache-path builder), so
    // each worker's own workspace owns its `.zig-cache` independent of host env.
    try out.put("ZIG_LOCAL_CACHE_DIR", try worker_pool.cacheDirIn(gpa, "."));
    return out;
}

/// Raw outcome of executing one command, produced by an injected `Executor`.
/// `exit_code` is null on timeout or abnormal termination.
pub const RawOutcome = struct {
    exit_code: ?i64,
    timed_out: bool,
    crashed: bool,
    duration_ms: u64,
    stdout: []const u8,
    stderr: []const u8,
};

/// Command execution abstraction. The runner never spawns processes directly;
/// the production executor (std.process-based, side_effect_adapter) is injected
/// by the run command, and tests inject a deterministic mock.
pub const Executor = struct {
    ctx: *anyopaque,
    runFn: *const fn (ctx: *anyopaque, argv: []const []const u8) RawOutcome,

    pub fn run(self: Executor, argv: []const []const u8) RawOutcome {
        return self.runFn(self.ctx, argv);
    }
};

pub const BaselineError = error{InvalidCommand} || std.mem.Allocator.Error;

pub const BaselineResult = struct {
    status: report.BaselineStatus,
    commands: []const report.CommandResult,
};

/// Public ZNTL diagnostic code for a non-passed baseline command status
/// (docs/ERROR_CODES.md). Returns "" for a passed command.
pub fn statusCode(status: report.CommandStatus) []const u8 {
    return switch (status) {
        .passed => "",
        .failed => "ZNTL_RUNNER_COMMAND_FAILED",
        .timeout => "ZNTL_RUNNER_TIMEOUT",
        .compiler_crash => "ZNTL_RUNNER_COMPILER_CRASH",
        .skipped => "",
    };
}

/// Normalize then bound a captured command-output excerpt. Normalization happens
/// BEFORE truncation so the cut point is itself deterministic: ASLR addresses of
/// different widths would otherwise shift the truncation boundary between runs.
/// The normalizer (report.normalizeExcerpt) replaces hex pointer addresses and
/// absolute machine paths with stable placeholders so repeated runs over the same
/// project produce identical excerpts (docs/REPORT_FORMAT.md).
pub fn utf8BoundaryLen(text: []const u8, max_bytes: usize) usize {
    if (text.len <= max_bytes) return text.len;
    var end = max_bytes;
    while (end > 0 and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
    return end;
}

/// Normalize-then-bound a captured stream into a long-lived excerpt without
/// retaining the full (up to ~1 MiB) normalized buffer in `arena`. Normalization
/// is done in a caller-provided `scratch` allocator (reset per command, see
/// `classifyCommand`); only the bounded `<= excerpt_limit` slice is duped into the
/// long-lived `arena`. Keeping normalize-before-truncate preserves the
/// deterministic cut point (see the `utf8BoundaryLen` doc comment above).
fn boundedExcerpt(arena: std.mem.Allocator, scratch: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    const normalized = try report.normalizeExcerpt(scratch, text);
    const len = utf8BoundaryLen(normalized, excerpt_limit);
    return arena.dupe(u8, normalized[0..len]);
}

/// What a command's captured output says about how far it got, read from pinned
/// Zig 0.17.1 `zig test` / `zig build test` output (docs/REPORT_FORMAT.md, I-010).
///
/// Every signal is a whole LINE that starts in column 0, never a substring. The
/// Zig driver and the build runner write their own verdict lines flush left,
/// while the two things that can imitate them do not:
///
///   - the compiler echoes the offending SOURCE line under each diagnostic, and
///     source is free to contain `passed;` or `tests passed`; that text sits in
///     the middle of a line, never forms the whole runner-summary line;
///   - under `zig build`, a failing test's own output is attached to the step
///     error and indented, so a compile-failure line a test quotes is not flush
///     left.
const OutputSignals = struct {
    /// `failed command: ...` or `Build Summary: ...`: the build runner
    /// (`zig build`) produced this output.
    build_runner: bool = false,
    /// `error: N compilation errors`: a build step failed to compile.
    build_compile_failed: bool = false,
    /// The test binary was built and started: the driver's `error: the following
    /// test command ...` line, or the runner's own completion summary
    /// (`N passed; M skipped; K failed.` / `All N tests passed.`).
    test_binary_ran: bool = false,
    /// `<path>:<line>:<col>: error: ...`: a compiler diagnostic.
    compile_diagnostic: bool = false,
};

fn skipDigits(text: []const u8, from: usize) usize {
    var i = from;
    while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
    return i;
}

/// Match `text` against `pattern`, where each `#` in the pattern stands for one
/// or more ASCII digits and every other byte is literal. The whole of `text`
/// must be consumed.
fn matchesWithNumbers(text: []const u8, comptime pattern: []const u8) bool {
    var i: usize = 0;
    inline for (pattern) |p| {
        if (p == '#') {
            const end = skipDigits(text, i);
            if (end == i) return false;
            i = end;
        } else {
            if (i >= text.len or text[i] != p) return false;
            i += 1;
        }
    }
    return i == text.len;
}

/// `<path>:<line>:<col>: error: ...` starting in column 0. The path may itself
/// contain `:` (a Windows drive letter), so the location is read backwards from
/// the first `: error: `.
fn isCompileDiagnosticLine(line: []const u8) bool {
    const marker = ": error: ";
    const at = std.mem.find(u8, line, marker) orelse return false;
    const location = line[0..at];
    // Trailing `:<col>`, then `:<line>`, with a non-empty path before them.
    var end = location.len;
    inline for (0..2) |_| {
        var digits_start = end;
        while (digits_start > 0 and std.ascii.isDigit(location[digits_start - 1])) digits_start -= 1;
        if (digits_start == end) return false;
        if (digits_start == 0 or location[digits_start - 1] != ':') return false;
        end = digits_start - 1;
    }
    return end > 0;
}

fn scanSignals(text: []const u8, signals: *OutputSignals) void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0 or std.ascii.isWhitespace(line[0])) continue;
        if (std.mem.startsWith(u8, line, "failed command: ") or std.mem.startsWith(u8, line, "Build Summary: ")) {
            signals.build_runner = true;
        } else if (matchesWithNumbers(line, "error: # compilation errors") or matchesWithNumbers(line, "error: # compilation error")) {
            signals.build_compile_failed = true;
        } else if (std.mem.startsWith(u8, line, "error: the following test command ")) {
            signals.test_binary_ran = true;
        } else if (matchesWithNumbers(line, "# passed; # skipped; # failed.") or matchesWithNumbers(line, "All # tests passed.")) {
            signals.test_binary_ran = true;
        } else if (isCompileDiagnosticLine(line)) {
            signals.compile_diagnostic = true;
        }
    }
}

/// Deterministically decide whether a non-zero (non-timeout, non-crash) command
/// outcome is a Zig compile failure rather than a post-compile test failure. The
/// signal is taken only from captured command output -- AI never influences
/// `failure_kind` or `status` (I-001).
///
/// Under the build runner (`zig build test`, the default command) the verdict is
/// the runner's own `error: N compilation errors` line. It is decisive in BOTH
/// directions: present, the mutant does not compile, even if another test
/// artifact still built and its tests passed (the Build Summary then carries a
/// `tests passed` clause, which says nothing about the artifact that failed to
/// build); absent, the failure happened after compilation, however many
/// diagnostic-shaped lines a failing test printed.
///
/// For a direct `zig test`, evidence that the test binary ran is decisive: a
/// failing or panicking test may legitimately print a `path:line:col: error:`
/// line (parser/lint/diagnostic tests). Without it, a compiler diagnostic means
/// compile_error; with neither (for example a custom non-Zig command) the result
/// conservatively stays a test failure.
fn isCompileFailure(stdout: []const u8, stderr: []const u8) bool {
    var signals: OutputSignals = .{};
    scanSignals(stderr, &signals);
    scanSignals(stdout, &signals);
    if (signals.build_runner) return signals.build_compile_failed;
    if (signals.test_binary_ran) return false;
    return signals.compile_diagnostic or signals.build_compile_failed;
}

/// Classify one raw outcome into a `CommandResult` for the given phase. Status is
/// derived only from the command outcome (runner evidence authority, I-001); AI
/// cannot influence it. Reused for baseline and mutant command classification.
pub fn classifyCommand(
    arena: std.mem.Allocator,
    phase: report.Phase,
    original: []const u8,
    argv: []const []const u8,
    cwd: []const u8,
    raw: RawOutcome,
) std.mem.Allocator.Error!report.CommandResult {
    var status: report.CommandStatus = .passed;
    var failure_kind: report.FailureKind = .none;
    var exit_code: ?i64 = raw.exit_code;

    if (raw.timed_out) {
        status = .timeout;
        failure_kind = .timeout;
        exit_code = null;
    } else if (raw.crashed) {
        status = .compiler_crash;
        failure_kind = .compiler_crash;
        exit_code = null;
    } else if (raw.exit_code) |code| {
        if (code == 0) {
            status = .passed;
            failure_kind = .none;
        } else {
            status = .failed;
            // A compile failure is a normal Zig compile diagnostic with no test
            // run; a post-compile assertion failure stays `test_failure`. This
            // keeps `compile_error` out of the headline kill count (I-010, F-2).
            failure_kind = if (isCompileFailure(raw.stdout, raw.stderr)) .compile_error else .test_failure;
        }
    } else {
        // No exit code without timeout/crash: treat as a command failure.
        status = .failed;
        failure_kind = .test_failure;
    }

    const failure_summary: []const u8 = if (status == .passed) "" else statusCode(status);

    // Normalize each captured stream (up to ~1 MiB) in a per-command scratch arena
    // that is released here, so only the bounded `<= excerpt_limit` excerpts duped
    // into the long-lived `arena` survive. Without this the full normalized buffers
    // would be retained in the never-reset run arena (one per command), growing run
    // memory unboundedly. Backed by the page allocator so deinit returns the pages.
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const scratch_alloc = scratch.allocator();

    return .{
        .command = .{
            .original = original,
            .argv = argv,
            .cwd = cwd,
            .environment_policy = .minimal,
            .shell = false,
        },
        .phase = phase,
        .status = status,
        .exit_code = exit_code,
        .timed_out = raw.timed_out,
        .failure_kind = failure_kind,
        .duration_ms = raw.duration_ms,
        .evidence = .{
            .stdout_excerpt = try boundedExcerpt(arena, scratch_alloc, raw.stdout),
            .stderr_excerpt = try boundedExcerpt(arena, scratch_alloc, raw.stderr),
            .failure_summary = failure_summary,
        },
        .skip_reason = null,
    };
}

/// Run each configured command in order through `executor`, classify it, and
/// derive the baseline status. The baseline passes only if every command passed;
/// any failure, timeout, or compiler crash is a baseline failure (which blocks
/// later mutation execution at the run/report layer). Runs in the compiler's
/// default (Debug) mode; see `runBaselineModes` for mode-matrix runs.
pub fn runBaseline(
    arena: std.mem.Allocator,
    executor: Executor,
    commands: []const []const u8,
    cwd: []const u8,
) BaselineError!BaselineResult {
    return runBaselineModes(arena, executor, commands, cwd, &.{.Debug});
}

/// `runBaseline` for every mode a run will evaluate mutants in. A mutant can only
/// be `killed` in mode M if the unmutated tests pass in mode M -- otherwise a
/// suite that is already red under, say, ReleaseFast (a test relying on runtime
/// safety checks) would report every mutant as killed. So the baseline runs each
/// configured command once per mode, mode-major in the given (canonical) order,
/// with the same optimize flag the mutant commands receive
/// (`safety_modes.argvForMode`). Debug adds no flag, so a default single-mode
/// run executes and records exactly the configured commands, as before.
pub fn runBaselineModes(
    arena: std.mem.Allocator,
    executor: Executor,
    commands: []const []const u8,
    cwd: []const u8,
    modes: []const report.Mode,
) BaselineError!BaselineResult {
    var results: std.ArrayList(report.CommandResult) = .empty;
    for (modes) |mode| {
        for (commands) |original| {
            // Parsed lazily (per command, in execution order) so a failing earlier
            // command still reports `baseline_failed` before a later invalid one.
            const parsed = try command.parse(arena, original);
            const base_argv = switch (parsed) {
                .ok => |a| a,
                .invalid => return error.InvalidCommand,
            };
            const argv = try safety_modes.argvForMode(arena, base_argv, mode);
            const raw = executor.run(argv);
            const result = try classifyCommand(arena, .baseline, original, argv, cwd, raw);
            try results.append(arena, result);
            // Fail-fast: a non-passing baseline command blocks the whole run, so the
            // remaining baseline commands are not executed. Baseline commands are
            // never recorded as `skipped` (report invariant), so the run shortens by
            // truncation -- only the executed prefix ending at the failure is kept.
            if (result.status != .passed) {
                return .{ .status = .failed, .commands = try results.toOwnedSlice(arena) };
            }
        }
    }
    return .{
        .status = .passed,
        .commands = try results.toOwnedSlice(arena),
    };
}
