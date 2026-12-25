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
/// `exit_code` is null on timeout, when the direct child ended without an exit
/// status, and when the command could not be run at all.
pub const RawOutcome = struct {
    exit_code: ?i64,
    timed_out: bool,
    /// The direct child ended without an exit status (killed by a signal,
    /// stopped, or an unknown termination). This alone does not say WHAT
    /// crashed: `classifyCommand` decides that from the evidence.
    crashed: bool,
    /// Set when the command could not be run at all (it could not be started,
    /// or its output could not be read): the name of the error. The command
    /// produced no evidence, so it can neither pass nor be a crash.
    spawn_error: ?[]const u8 = null,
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
    /// Gives back the captured output of an outcome `runFn` returned. Called by
    /// every caller of `run` once the outcome has been classified: only the
    /// bounded excerpts outlive classification, so a run's memory does not grow
    /// with the number of commands it executes (up to 1 MiB per stream each).
    /// Null for an executor whose outcomes own nothing (test mocks).
    releaseFn: ?*const fn (ctx: *anyopaque, raw: RawOutcome) void = null,

    pub fn run(self: Executor, argv: []const []const u8) RawOutcome {
        return self.runFn(self.ctx, argv);
    }

    /// Release `raw`'s captured output; `raw.stdout`/`raw.stderr` are invalid
    /// afterwards.
    pub fn release(self: Executor, raw: RawOutcome) void {
        if (self.releaseFn) |f| f(self.ctx, raw);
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

/// Length of the longest prefix of `text` that is at most `max_bytes` long and
/// does not end inside a UTF-8 sequence: the cut walks back off continuation
/// bytes, so the kept prefix is well-formed.
pub fn utf8BoundaryLen(text: []const u8, max_bytes: usize) usize {
    if (text.len <= max_bytes) return text.len;
    var end = max_bytes;
    while (end > 0 and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
    return end;
}

/// The line that stands for the middle of an over-long excerpt; `{d}` is the
/// number of bytes left out (docs/REPORT_FORMAT.md, Command Evidence). It always
/// stands on a line of its own.
pub const excerpt_omission_marker = "[zentinel: {d} bytes omitted]";

/// `text` bounded to `limit` bytes, keeping its beginning AND its end: a failing
/// command's first diagnostics and its final summary (or the last frames of a
/// panic) are both evidence. When `text` is longer than `limit` the middle is
/// replaced by one `excerpt_omission_marker` line, with a newline before and after
/// it, and the result, marker included, is at most `limit` bytes.
///
/// Each kept part is cut on a line boundary when that keeps at least half of the
/// part's budget, otherwise on a UTF-8 sequence boundary. When the kept beginning
/// does not end with a newline, the newline before the marker is zentinel's: the
/// text right before the marker is a cut point, like the end of an excerpt cut at
/// `limit` by other code. Deterministic: the cut depends only on `text`.
pub fn headTailExcerpt(arena: std.mem.Allocator, text: []const u8, limit: usize) std.mem.Allocator.Error![]const u8 {
    if (text.len <= limit) return arena.dupe(u8, text);
    // The marker's byte count is below text.len, so text.len's digit count
    // bounds it; the newlines before and after are reserved too.
    const marker_max = "\n[zentinel: ".len + decimalDigits(text.len) + " bytes omitted]\n".len;
    if (limit <= marker_max) return arena.dupe(u8, text[0..utf8BoundaryLen(text, limit)]);
    const budget = limit - marker_max;
    const head_budget = budget / 2;
    const tail_budget = budget - head_budget;

    var head_len = utf8BoundaryLen(text, head_budget);
    if (std.mem.lastIndexOfScalar(u8, text[0..head_budget], '\n')) |nl| {
        if (nl + 1 >= head_budget / 2) head_len = nl + 1;
    }
    var tail_start = text.len - tail_budget;
    if (std.mem.indexOfScalar(u8, text[tail_start..], '\n')) |nl| {
        if (nl + 1 <= tail_budget / 2) {
            tail_start += nl + 1;
        } else {
            tail_start = skipUtf8Continuation(text, tail_start);
        }
    } else {
        tail_start = skipUtf8Continuation(text, tail_start);
    }
    const head = text[0..head_len];
    const tail = text[tail_start..];
    const omitted = text.len - head.len - tail.len;

    var out: std.ArrayList(u8) = try .initCapacity(arena, limit);
    out.appendSliceAssumeCapacity(head);
    if (head.len != 0 and head[head.len - 1] != '\n') out.appendAssumeCapacity('\n');
    try out.print(arena, excerpt_omission_marker ++ "\n", .{omitted});
    try out.appendSlice(arena, tail);
    std.debug.assert(out.items.len <= limit);
    return out.items;
}

fn decimalDigits(n: usize) usize {
    var digits: usize = 1;
    var rest = n / 10;
    while (rest != 0) : (rest /= 10) digits += 1;
    return digits;
}

/// `at` moved forward past at most three UTF-8 continuation bytes, so a tail
/// starting there begins on a sequence boundary.
fn skipUtf8Continuation(text: []const u8, at: usize) usize {
    var i = at;
    while (i < text.len and i < at + 3 and (text[i] & 0xC0) == 0x80) i += 1;
    return i;
}

/// Normalize, then bound, a captured stream into a long-lived excerpt.
/// Normalization (report.normalizeExcerpt: hex pointer addresses and absolute
/// machine paths replaced with stable placeholders) happens BEFORE the cut, so
/// the cut points are themselves deterministic: ASLR addresses of different
/// widths would otherwise move them between runs (docs/REPORT_FORMAT.md). The
/// normalized stream (up to ~1 MiB) lives in the caller's `scratch` allocator,
/// reset per command (see `classifyCommand`); only the bounded `<= excerpt_limit`
/// excerpt is copied into the long-lived `arena`.
fn boundedExcerpt(arena: std.mem.Allocator, scratch: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    const normalized = try report.normalizeExcerpt(scratch, text);
    return headTailExcerpt(arena, normalized, excerpt_limit);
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
    /// A build step that ran the Zig compiler ended abnormally: the runner's
    /// `error: process terminated with signal X` (or `... stopped with signal
    /// X`, `... terminated unexpectedly`) for the step, followed by its
    /// `failed command: ` line naming `zig` (lib/compiler/Maker/Step.zig,
    /// `handleChildProcessTerm`). A crashed TEST is reported differently
    /// (`'<test name>' terminated with signal X`), and a crashed run step names
    /// the project's own program as its failed command.
    build_compiler_crashed: bool = false,
    /// The test binary was built and started: the driver's `error: the following
    /// test command ...` line, or the runner's own completion summary
    /// (`N passed; M skipped; K failed.` / `All N tests passed.`).
    test_binary_ran: bool = false,
    /// `<path>:<line>:<col>: error: ...`: a compiler diagnostic.
    compile_diagnostic: bool = false,
    /// Compile evidence (a compiler diagnostic or `error: N compilation errors`)
    /// that belongs to a different invocation than the one whose tests ran: a
    /// multi-step command (a script running `zig test a.zig` and then
    /// `zig test b.zig`) in which one invocation failed to compile. It is set
    /// for a compile line outside any test binary's output (see
    /// `isTestProgressLine`) in a stream where a test binary's summary or the
    /// driver's test-command line also appears, whichever came first, and for
    /// a compile line after a stream's last `Build Summary`. A line a test
    /// prints itself is inside its own binary's output and never counts.
    compile_in_other_invocation: bool = false,
    /// A source-located stack-trace frame, `<path>:<line>:<col>: 0x<hex> in
    /// <function> (<module>)`: compiled code with debug information ran and
    /// printed a trace (a panic or a segmentation fault report). The pinned
    /// Zig compiler is a stripped release build and cannot print one.
    stack_frame: bool = false,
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
    return isLocation(line[0..at]);
}

/// `<path>:<line>:<col>: 0x<hex> in ` starting in column 0: one frame of a Zig
/// stack trace with source information. `???:?:?: 0x... in ???` (a frame
/// without debug information) does not count.
fn isStackFrameLine(line: []const u8) bool {
    const marker = ": 0x";
    const at = std.mem.find(u8, line, marker) orelse return false;
    if (!isLocation(line[0..at])) return false;
    var i = at + marker.len;
    const hex_start = i;
    while (i < line.len and std.ascii.isHex(line[i])) i += 1;
    if (i == hex_start) return false;
    return std.mem.startsWith(u8, line[i..], " in ");
}

/// `<path>:<line>:<col>` with a non-empty path: a trailing `:<col>`, then
/// `:<line>`, read backwards so the path may itself hold `:` (a Windows drive
/// letter).
fn isLocation(location: []const u8) bool {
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

/// The build runner's message for a step whose child process ended without an
/// exit status: `error: process terminated with signal SEGV`, `error: process
/// stopped with signal STOP` or `error: process terminated unexpectedly`
/// (`std.process.Child.Term.format`). The whole line must match: a run step that
/// expected a status appends `(expected ...)`, and a crashed test is reported as
/// `'<name>' terminated with signal X`.
fn isAbnormalStepEnd(line: []const u8) bool {
    if (std.mem.eql(u8, line, "error: process terminated unexpectedly")) return true;
    inline for (.{ "error: process terminated with signal ", "error: process stopped with signal " }) |prefix| {
        if (std.mem.startsWith(u8, line, prefix)) {
            const name = line[prefix.len..];
            if (name.len == 0) return false;
            for (name) |c| if (!(std.ascii.isUpper(c) or std.ascii.isDigit(c) or c == '_')) return false;
            return true;
        }
    }
    return false;
}

/// Whether `path` names the Zig compiler: its last path component is `zig`
/// (`zig.exe` on Windows, in any letter case).
fn isZigExecutable(path: []const u8) bool {
    const sep = std.mem.lastIndexOfAny(u8, path, "/\\");
    const base = if (sep) |i| path[i + 1 ..] else path;
    return std.mem.eql(u8, base, "zig") or std.ascii.eqlIgnoreCase(base, "zig.exe");
}

/// The first word of a command line the build runner printed
/// (`std.zig.allocPrintCmd`: a word holding a space or another special byte is
/// double-quoted).
fn firstCommandWord(cmd: []const u8) []const u8 {
    if (cmd.len > 0 and cmd[0] == '"') {
        var i: usize = 1;
        while (i < cmd.len) : (i += 1) {
            if (cmd[i] == '\\') {
                i += 1;
            } else if (cmd[i] == '"') {
                return cmd[1..i];
            }
        }
        return cmd[1..];
    }
    const end = std.mem.indexOfScalar(u8, cmd, ' ') orelse cmd.len;
    return cmd[0..end];
}

/// The test runner's line for a test it starts, `N/M <test name>...`, printed
/// when its stderr is not a terminal (zentinel always captures it through a
/// pipe; lib/compiler/test_runner.zig, `mainTerminal`). The test's own output
/// follows on the same line, so everything from here to the binary's summary
/// is the test binary's output, not the compiler's.
///
/// The name is the test's fully qualified one, `<file>.test.<name>`,
/// `<file>.test_<n>` for an unnamed test or `<file>.decltest.<name>`, and it is
/// required: a build script counts its own steps the same way (`1/2 building
/// the tests...`), and what the compiler prints after such a line is still the
/// compiler's.
fn isTestProgressLine(line: []const u8) bool {
    const slash = skipDigits(line, 0);
    if (slash == 0 or slash >= line.len or line[slash] != '/') return false;
    const space = skipDigits(line, slash + 1);
    if (space == slash + 1 or space >= line.len or line[space] != ' ') return false;
    const name = line[space + 1 ..];
    const dots = std.mem.indexOf(u8, name, "...") orelse return false;
    return isTestName(name[0..dots]);
}

/// Whether `name` starts as a fully qualified test name does. The file part may
/// hold dots and spaces, the test's own name anything at all.
fn isTestName(name: []const u8) bool {
    for ([_][]const u8{ ".test.", ".decltest." }) |infix| {
        if (std.mem.indexOf(u8, name, infix)) |at| {
            if (at > 0) return true;
        }
    }
    const unnamed = ".test_";
    const at = std.mem.lastIndexOf(u8, name, unnamed) orelse return false;
    const number = name[at + unnamed.len ..];
    return at > 0 and number.len > 0 and skipDigits(number, 0) == number.len;
}

fn isTestSummaryLine(line: []const u8) bool {
    return matchesWithNumbers(line, "# passed; # skipped; # failed.") or matchesWithNumbers(line, "All # tests passed.");
}

fn scanSignals(text: []const u8, signals: *OutputSignals) void {
    // Lines between a test binary's first progress line and its summary (or
    // the driver's line about it) are that binary's output: what a test
    // prints there is never compiler or build-runner evidence.
    var in_test_output = false;
    // A test binary's summary or the driver's test-command line was seen in
    // this stream, and compile evidence appeared outside any test output.
    var saw_test_verdict = false;
    var compile_outside_test_output = false;
    // Compile evidence after this stream's last `Build Summary`.
    var saw_build_summary = false;
    var compile_since_build_summary = false;
    // The step reported by the lines being read ended abnormally; its
    // `failed command: ` line says whether that step was the compiler.
    var step_ended_abnormally = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0 or std.ascii.isWhitespace(line[0])) continue;
        if (std.mem.startsWith(u8, line, "error: the following test command ") or isTestSummaryLine(line)) {
            signals.test_binary_ran = true;
            saw_test_verdict = true;
            in_test_output = false;
        } else if (std.mem.startsWith(u8, line, "Build Summary: ")) {
            signals.build_runner = true;
            saw_build_summary = true;
            compile_since_build_summary = false;
            step_ended_abnormally = false;
            in_test_output = false;
        } else if (in_test_output) {
            if (isStackFrameLine(line)) signals.stack_frame = true;
        } else if (isTestProgressLine(line)) {
            in_test_output = true;
        } else if (std.mem.startsWith(u8, line, "failed command: ")) {
            signals.build_runner = true;
            if (step_ended_abnormally and isZigExecutable(firstCommandWord(line["failed command: ".len..]))) {
                signals.build_compiler_crashed = true;
            }
            step_ended_abnormally = false;
        } else if (isAbnormalStepEnd(line)) {
            step_ended_abnormally = true;
        } else if (matchesWithNumbers(line, "error: # compilation errors") or matchesWithNumbers(line, "error: # compilation error")) {
            signals.build_compile_failed = true;
            compile_outside_test_output = true;
            compile_since_build_summary = true;
        } else if (isCompileDiagnosticLine(line)) {
            signals.compile_diagnostic = true;
            compile_outside_test_output = true;
            compile_since_build_summary = true;
        } else if (isStackFrameLine(line)) {
            signals.stack_frame = true;
        }
    }
    if ((saw_test_verdict and compile_outside_test_output) or (saw_build_summary and compile_since_build_summary)) {
        signals.compile_in_other_invocation = true;
    }
}

fn outputSignals(stdout: []const u8, stderr: []const u8) OutputSignals {
    var signals: OutputSignals = .{};
    scanSignals(stderr, &signals);
    scanSignals(stdout, &signals);
    return signals;
}

/// Deterministically decide whether a non-zero (non-timeout, non-crash) command
/// outcome is a Zig compile failure rather than a post-compile test failure. The
/// signal is taken only from captured command output -- AI never influences
/// `failure_kind` or `status` (I-001).
///
/// Compile evidence that belongs to another invocation than the one whose tests
/// ran (`compile_in_other_invocation`) means one step of a multi-step command
/// failed to compile: that is a compile failure, in whatever order the steps
/// ran.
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
fn isCompileFailure(signals: OutputSignals) bool {
    if (signals.compile_in_other_invocation) return true;
    if (signals.build_runner) return signals.build_compile_failed;
    if (signals.test_binary_ran) return false;
    return signals.compile_diagnostic or signals.build_compile_failed;
}

/// Whether the direct child that ended without an exit status (`RawOutcome.crashed`)
/// was the Zig compiler crashing, rather than the code under test.
///
/// How the process ended says nothing about which program crashed: `zig run`
/// replaces itself with the compiled program, so a safety panic in the program
/// kills the direct child exactly like a compiler crash would. So the answer comes
/// from what ran:
///
///   - a direct child that is not the Zig compiler (a test binary, a script)
///     cannot be a compiler crash: the code under test crashed;
///   - `zig test`, `zig build` and the `zig build-*` commands keep the compiled
///     code in a child process and report its crash themselves, so a Zig
///     compiler that dies by a signal crashed itself;
///   - under `zig run` the compiled program has run when it wrote to stdout (the
///     compiler never does) or printed a source-located stack frame (the pinned
///     compiler is stripped and cannot); otherwise the compiler crashed before
///     the program started.
fn isCompilerCrash(argv: []const []const u8, stdout: []const u8, signals: OutputSignals) bool {
    if (argv.len == 0 or !isZigExecutable(argv[0])) return false;
    const subcommand = if (argv.len > 1) argv[1] else "";
    if (!std.mem.eql(u8, subcommand, "run")) return true;
    const program_ran = stdout.len != 0 or signals.stack_frame;
    return !program_ran;
}

/// The evidence recorded for a command that could not be run at all.
fn spawnFailureNote(arena: std.mem.Allocator, argv: []const []const u8, err_name: []const u8) std.mem.Allocator.Error![]const u8 {
    const program = if (argv.len > 0) argv[0] else "";
    return std.fmt.allocPrint(arena, "zentinel: could not run `{s}`: {s}\n", .{ program, err_name });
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
    const signals = outputSignals(raw.stdout, raw.stderr);

    if (raw.timed_out) {
        status = .timeout;
        failure_kind = .timeout;
        exit_code = null;
    } else if (raw.spawn_error != null) {
        // Nothing ran, so there is nothing to classify: a failed command
        // (ZNTL_RUNNER_COMMAND_FAILED), never a compiler crash or a pass.
        status = .failed;
        failure_kind = .test_failure;
        exit_code = null;
    } else if (raw.crashed) {
        exit_code = null;
        if (isCompilerCrash(argv, raw.stdout, signals)) {
            status = .compiler_crash;
            failure_kind = .compiler_crash;
        } else {
            // The code under test crashed (a safety panic, a segmentation
            // fault): its tests failed.
            status = .failed;
            failure_kind = .test_failure;
        }
    } else if (raw.exit_code) |code| {
        if (code == 0) {
            status = .passed;
            failure_kind = .none;
        } else if (isCompileFailure(signals)) {
            // A compile failure is a normal Zig compile diagnostic with no test
            // run; a post-compile assertion failure stays `test_failure`. This
            // keeps `compile_error` out of the headline kill count (I-010, F-2).
            status = .failed;
            failure_kind = .compile_error;
        } else if (signals.build_runner and signals.build_compiler_crashed) {
            // The build runner exited normally, reporting that the compiler
            // it ran for a step crashed (I-021).
            status = .compiler_crash;
            failure_kind = .compiler_crash;
        } else {
            status = .failed;
            failure_kind = .test_failure;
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
            // A command that could not be run wrote nothing; its evidence is
            // zentinel's own account of why.
            .stderr_excerpt = if (raw.spawn_error) |err_name|
                try boundedExcerpt(arena, scratch_alloc, try spawnFailureNote(scratch_alloc, argv, err_name))
            else
                try boundedExcerpt(arena, scratch_alloc, raw.stderr),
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
            defer executor.release(raw);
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
