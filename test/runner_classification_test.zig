//! Command classification from evidence (docs/REPORT_FORMAT.md, Command Evidence).
//!
//! A command's verdict comes from what it printed and what it ran, never from how
//! the direct child process happened to end. The outputs below were captured from
//! the pinned Zig 0.17.1 (paths shortened); the comments say how each was made.
const std = @import("std");
const zentinel = @import("zentinel");
const runner = zentinel.runner;
const report = zentinel.report;
const command = zentinel.command;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn classify(a: std.mem.Allocator, original: []const u8, raw: runner.RawOutcome) !report.CommandResult {
    const parsed = try command.parse(a, original);
    return runner.classifyCommand(a, .mutant, original, parsed.ok, "<workspace>", raw);
}

/// The direct child ended without an exit status (a signal).
fn crashed(stdout: []const u8, stderr: []const u8) runner.RawOutcome {
    return .{ .exit_code = null, .timed_out = false, .crashed = true, .duration_ms = 0, .stdout = stdout, .stderr = stderr };
}

fn exited(code: i64, stderr: []const u8) runner.RawOutcome {
    return .{ .exit_code = code, .timed_out = false, .crashed = false, .duration_ms = 0, .stdout = "", .stderr = stderr };
}

fn expectVerdict(original: []const u8, raw: runner.RawOutcome, status: report.CommandStatus, kind: report.FailureKind) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cr = try classify(arena.allocator(), original, raw);
    try expectEqual(status, cr.status);
    try expectEqual(kind, cr.failure_kind);
}

// --- A crash of the code under test is a test failure ------------------------

// `zig run check.zig` where check.zig calls `sub(10, 250)` on a `u8` subtraction.
// `zig run` replaces itself with the compiled program, so the safety panic ends
// the DIRECT child with SIGABRT.
const zig_run_panic =
    \\thread 1119 panic: integer overflow
    \\/home/dev/p/calc.zig:3:14: 0x11e5724 in sub (check.zig)
    \\    return a - b;
    \\             ^
    \\/home/dev/p/check.zig:3:17: 0x11e4140 in main (check.zig)
    \\    if (calc.sub(10, 250) != 240) return error.Bad;
    \\                ^
    \\/home/dev/zig/lib/std/start.zig:788:64: 0x11e4746 in callMain (std.zig)
    \\    if (fn_info.param_types.len == 0) return wrapMain(root.main());
    \\                                                               ^
    \\
;

test "regression: a safety panic in a program run by `zig run` is a test failure, not a compiler crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cr = try classify(arena.allocator(), "zig run check.zig", crashed("", zig_run_panic));
    try expectEqual(report.CommandStatus.failed, cr.status);
    try expectEqual(report.FailureKind.test_failure, cr.failure_kind);
    // There is no exit status to record: the process ended on a signal.
    try expect(cr.exit_code == null);
    try expect(!cr.timed_out);
    try expectEqualStrings("ZNTL_RUNNER_COMMAND_FAILED", cr.evidence.failure_summary);
}

test "regression: a program run by `zig run` that printed before crashing is a test failure" {
    // Only the compiled program writes to stdout under `zig run`; the compiler
    // never does, so output there proves the program started.
    try expectVerdict("zig run check.zig", crashed("checking 3 cases\n", ""), .failed, .test_failure);
}

test "regression: a crash of a directly executed test binary is a test failure" {
    // No Zig compiler is involved at all: whatever crashed is the code under test.
    try expectVerdict("./zig-out/bin/calc-tests", crashed("", zig_run_panic), .failed, .test_failure);
    try expectVerdict("./zig-out/bin/calc-tests", crashed("", ""), .failed, .test_failure);
    try expectVerdict("sh test.sh", crashed("", ""), .failed, .test_failure);
}

// `zig build test` with the same overflow in a test: the build runner reports the
// crashed test and exits 1 (the direct child does not crash).
const zig_build_test_panic =
    \\test
    \\+- run test 0 pass, 1 crash (1 total)
    \\error: 'calc.test.sub' terminated with signal ABRT with stderr:
    \\       thread 1592 panic: integer overflow
    \\       /home/dev/p/calc.zig:3:14: 0x124efb4 in sub (calc.zig)
    \\           return a - b;
    \\                    ^
    \\failed command: ./.zig-cache/o/ce79b5fbea5516f68b5463e5cad237ef/test --cache-dir=./.zig-cache --seed=0x2bcb74a4 --listen=-
    \\
    \\Build Summary: 1/3 steps succeeded (1 failed); 0/1 tests passed (1 crashed)
    \\test transitive failure
    \\+- run test 0 pass, 1 crash (1 total)
    \\
;

// `zig test calc.zig` with the same test: the driver reports the crashed test
// binary and exits 1.
const zig_test_panic =
    \\1/1 calc.test.sub...thread 1116 panic: integer overflow
    \\/home/dev/p/calc.zig:3:14: 0x124efb4 in sub (calc.zig)
    \\    return a - b;
    \\             ^
    \\error: the following test command terminated with signal ABRT:
    \\/home/dev/.cache/zig/o/ce79b5fbea5516f68b5463e5cad237ef/test --seed=0x68e2f9b0
    \\
;

test "a crashing test under zig test and zig build test stays a test failure" {
    try expectVerdict("zig test calc.zig", exited(1, zig_test_panic), .failed, .test_failure);
    try expectVerdict("zig build test", exited(1, zig_build_test_panic), .failed, .test_failure);
}

// --- A crash of the Zig compiler stays compiler_crash -------------------------

// A real Zig 0.17.1 compiler crash: a source file with two million nested
// parentheses overflows the compiler's stack. Under `zig build test` the build
// runner reports the compile step's signal and exits 1.
const zig_build_test_compiler_crash =
    \\test
    \\+- run test
    \\   +- compile test debug native failure
    \\error: process terminated with signal SEGV
    \\failed command: /home/dev/zig/zig test -Mroot=calc.zig --cache-dir .zig-cache --global-cache-dir /home/dev/.cache/zig --build-root . --name test --zig-lib-dir /home/dev/zig/lib/ --listen=-
    \\
    \\Build Summary: 0/3 steps succeeded (1 failed)
    \\test transitive failure
    \\+- run test transitive failure
    \\   +- compile test debug native failure
    \\
;

test "regression: a Zig compiler crash under zig build test is compiler_crash, not a kill" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cr = try classify(arena.allocator(), "zig build test", exited(1, zig_build_test_compiler_crash));
    try expectEqual(report.CommandStatus.compiler_crash, cr.status);
    try expectEqual(report.FailureKind.compiler_crash, cr.failure_kind);
    try expectEqualStrings("ZNTL_RUNNER_COMPILER_CRASH", cr.evidence.failure_summary);
    // The build runner itself exited normally; its status is kept.
    try expectEqual(@as(?i64, 1), cr.exit_code);
}

test "a compile step that stopped or ended without a status under zig build is compiler_crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const unexpected = try std.mem.replaceOwned(u8, a, zig_build_test_compiler_crash, "terminated with signal SEGV", "terminated unexpectedly");
    try expectVerdict("zig build test", exited(1, unexpected), .compiler_crash, .compiler_crash);
    const stop = try std.mem.replaceOwned(u8, a, zig_build_test_compiler_crash, "terminated with signal SEGV", "stopped with signal STOP");
    try expectVerdict("zig build test", exited(1, stop), .compiler_crash, .compiler_crash);
    // A Windows-style compiler path is the compiler too.
    const windows = try std.mem.replaceOwned(u8, a, zig_build_test_compiler_crash, "/home/dev/zig/zig test", "C:\\zig\\zig.exe test");
    try expectVerdict("zig build test", exited(1, windows), .compiler_crash, .compiler_crash);
}

// A build step that runs the project's OWN program (`b.addRunArtifact(exe)`)
// reports the same signal wording; its failed command is that program.
const zig_build_run_step_crash =
    \\run
    \\+- run exe app failure
    \\thread 4242 panic: integer overflow
    \\error: process terminated with signal ABRT
    \\failed command: ./zig-out/bin/app
    \\
    \\Build Summary: 3/5 steps succeeded (1 failed)
    \\
;

test "a crashing build step that runs the project's own program stays test_failure" {
    try expectVerdict("zig build run", exited(1, zig_build_run_step_crash), .failed, .test_failure);
}

test "a compile error outranks a compiler crash in another build step" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const both = try std.mem.concat(arena.allocator(), u8, &.{
        "src/a.zig:2:19: error: unused function parameter\n",
        "error: 1 compilation errors\n",
        "failed command: zig test -Mroot=src/a.zig --listen=-\n\n",
        zig_build_test_compiler_crash,
    });
    try expectVerdict("zig build test", exited(1, both), .failed, .compile_error);
}

test "a Zig compiler that crashes while compiling stays compiler_crash" {
    // The same crash under `zig test` / `zig build-exe`: the compiler is the
    // direct child and dies by the signal, printing nothing.
    try expectVerdict("zig test calc.zig", crashed("", ""), .compiler_crash, .compiler_crash);
    try expectVerdict("zig build test", crashed("", ""), .compiler_crash, .compiler_crash);
    try expectVerdict("zig build-exe calc.zig", crashed("", ""), .compiler_crash, .compiler_crash);
    // Under `zig run` with no sign that the program started, the crash is the
    // compiler's: a compiler panic prints no source-located stack frame.
    try expectVerdict("zig run check.zig", crashed("", ""), .compiler_crash, .compiler_crash);
    try expectVerdict("zig run check.zig", crashed("", "thread 77 panic: reached unreachable code\n???:?:?: 0x1 in ??? (???)\n"), .compiler_crash, .compiler_crash);
    // An absolute or Windows path to the compiler is still the compiler.
    try expectVerdict("/opt/zig/zig test calc.zig", crashed("", ""), .compiler_crash, .compiler_crash);
    try expectVerdict("\"C:\\\\zig\\\\zig.exe\" test calc.zig", crashed("", ""), .compiler_crash, .compiler_crash);
}

// --- A command that cannot be started -----------------------------------------

test "regression: a test command that cannot be started is a failed command, not a compiler crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const raw: runner.RawOutcome = .{ .exit_code = null, .timed_out = false, .crashed = false, .spawn_error = "FileNotFound", .duration_ms = 0, .stdout = "", .stderr = "" };
    const cr = try classify(arena.allocator(), "ziggy test calc.zig", raw);
    try expectEqual(report.CommandStatus.failed, cr.status);
    try expectEqual(report.FailureKind.test_failure, cr.failure_kind);
    try expect(cr.exit_code == null);
    try expectEqualStrings("ZNTL_RUNNER_COMMAND_FAILED", cr.evidence.failure_summary);
    // The evidence says what happened; a command that never ran has no output.
    try expectEqualStrings("zentinel: could not run `ziggy`: FileNotFound\n", cr.evidence.stderr_excerpt);
}

const Mock = struct {
    outcomes: []const runner.RawOutcome,
    next: usize = 0,
    fn run(ctx: *anyopaque, argv: []const []const u8) runner.RawOutcome {
        _ = argv;
        const self: *Mock = @ptrCast(@alignCast(ctx));
        defer self.next += 1;
        return self.outcomes[self.next];
    }
    fn exec(self: *Mock) runner.Executor {
        return .{ .ctx = self, .runFn = Mock.run };
    }
};

test "regression: a baseline command that cannot be started fails the baseline as a failed command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const outs = [_]runner.RawOutcome{.{ .exit_code = null, .timed_out = false, .crashed = false, .spawn_error = "FileNotFound", .duration_ms = 0, .stdout = "", .stderr = "" }};
    var mock = Mock{ .outcomes = &outs };
    const res = try runner.runBaseline(arena.allocator(), mock.exec(), &.{"ziggy build test"}, "<project>");
    try expectEqual(report.BaselineStatus.failed, res.status);
    try expectEqual(report.CommandStatus.failed, res.commands[0].status);
    try expectEqualStrings("ZNTL_RUNNER_COMMAND_FAILED", res.commands[0].evidence.failure_summary);
}

// --- Multi-step commands: a step that failed to compile decides ---------------

// Captured from Zig 0.17.1: `sh test.sh` running `zig test add_test.zig`
// (passes) and then `zig test mul_test.zig`, which the `*` -> `/` mutant
// breaks at compile time.
const passed_then_compile_error =
    \\1/1 add_test.test.add...OK
    \\All 1 tests passed.
    \\calc.zig:5:14: error: division with 'i64' and 'i64': signed integers must use @divTrunc, @divFloor, @divCeil, or @divExact
    \\    return a / b;
    \\           ~~^~~
    \\referenced by:
    \\    test.mul: mul_test.zig:3:63
    \\
;

// The same two steps in the other order with `set -e`: the compile error comes
// first and stops the script before the passing step.
const compile_error_first =
    \\calc.zig:5:14: error: division with 'i64' and 'i64': signed integers must use @divTrunc, @divFloor, @divCeil, or @divExact
    \\    return a / b;
    \\           ~~^~~
    \\referenced by:
    \\    test.mul: mul_test.zig:3:63
    \\
;

// Captured from Zig 0.17.1: the same two steps in the other order in a script
// that runs every step and fails if any failed, so the passing step's summary
// comes AFTER the compile error.
const compile_error_then_passed =
    \\calc.zig:5:14: error: division with 'i64' and 'i64': signed integers must use @divTrunc, @divFloor, @divCeil, or @divExact
    \\    return a / b;
    \\           ~~^~~
    \\referenced by:
    \\    test.mul: mul_test.zig:3:63
    \\1/1 add_test.test.add...OK
    \\All 1 tests passed.
    \\
;

test "regression: a compile error in a later step of a multi-step command is compile_error, not a kill" {
    try expectVerdict("sh test.sh", exited(1, passed_then_compile_error), .failed, .compile_error);
}

test "regression: the multi-step verdict does not depend on which step comes first" {
    try expectVerdict("sh test.sh", exited(1, compile_error_first), .failed, .compile_error);
    try expectVerdict("sh test.sh", exited(1, passed_then_compile_error), .failed, .compile_error);
    try expectVerdict("sh test.sh", exited(1, compile_error_then_passed), .failed, .compile_error);
}

test "a diagnostic-shaped line a test prints between its own progress line and summary stays test_failure" {
    // Not on the progress line itself: on a line of its own, inside the binary's
    // output, and followed by a later step that passed.
    const text =
        \\1/2 main.test.lints...input rejected:
        \\src/input.zig:1:1: error: expected identifier
        \\FAIL (TestUnexpectedResult)
        \\2/2 main.test.other...OK
        \\1 passed; 0 skipped; 1 failed.
        \\error: the following test command failed with exit code 1:
        \\.zig-cache/o/0123456789abcdef0123456789abcdef/test --seed=0x1
        \\1/1 add_test.test.add...OK
        \\All 1 tests passed.
        \\
    ;
    try expectVerdict("sh test.sh", exited(1, text), .failed, .test_failure);
}

test "a diagnostic-shaped line only on stdout does not outweigh a test binary that ran" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw: runner.RawOutcome = .{
        .exit_code = 1,
        .timed_out = false,
        .crashed = false,
        .duration_ms = 1,
        .stdout = "src/input.zig:1:1: error: expected identifier\n",
        .stderr = "1/1 main.test.lints...FAIL (TestUnexpectedResult)\n0 passed; 0 skipped; 1 failed.\nerror: the following test command failed with exit code 1:\n.zig-cache/o/0123456789abcdef0123456789abcdef/test --seed=0x1\n",
    };
    const cr = try classify(a, "zig test src/main.zig", raw);
    try expectEqual(report.FailureKind.test_failure, cr.failure_kind);
}

test "a later step's compile error after a build runner's summary is compile_error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text = try std.mem.concat(arena.allocator(), u8, &.{ zig_build_test_panic, compile_error_first });
    try expectVerdict("sh test.sh", exited(1, text), .failed, .compile_error);
}

test "a diagnostic-shaped line a test prints before its own summary stays test_failure" {
    // The line belongs to the invocation whose test binary then ran and failed.
    const text =
        \\1/1 main.test.lints...src/input.zig:1:1: error: expected identifier
        \\FAIL (TestUnexpectedResult)
        \\0 passed; 0 skipped; 1 failed.
        \\error: the following test command failed with exit code 1:
        \\.zig-cache/o/0123456789abcdef0123456789abcdef/test --seed=0x1
        \\
    ;
    try expectVerdict("sh test.sh", exited(1, text), .failed, .test_failure);
}

test "a step that passed and a later step whose tests failed is test_failure" {
    const text = "All 1 tests passed.\n" ++
        \\1/1 mul.test.mul...expected 6, found 1
        \\FAIL (TestExpectedEqual)
        \\0 passed; 0 skipped; 1 failed.
        \\error: the following test command failed with exit code 1:
        \\.zig-cache/o/0123456789abcdef0123456789abcdef/test --seed=0x1
        \\
    ;
    try expectVerdict("sh test.sh", exited(1, text), .failed, .test_failure);
}

// --- The build runner's racy split of a failing test's stderr ----------------
//
// Zig 0.17.1's build runner reads a test binary's stderr and its result
// messages from two pipes at once, and gives a failed test the stderr it has
// read when the result arrives. The rest is printed later, unindented, with the
// step's unattributed output above the `error:` lines. Where the split falls
// differs between runs, so the excerpt of such a command is not byte-repeatable
// (docs/REPORT_FORMAT.md, Evidence excerpt normalization). Its verdict must be.
//
// Both captured from `zig build test` on one project whose test `f` fails and
// whose later test `h` prints `cwd-ish output: hello` (the same build, two runs).

const build_test_failure_intact =
    \\test
    \\+- run test 2 pass, 1 fail (3 total)
    \\cwd-ish output: hello
    \\error: 'a.test.f' failed:
    \\       /home/dev/zig/lib/std/testing.zig:584:14: 0x1250b39 in expect (std.zig)
    \\           if (!ok) return error.TestUnexpectedResult;
    \\                    ^
    \\       /home/dev/p/src/a.zig:17:5: 0x1250c1e in test.f (a.zig)
    \\           try std.testing.expect(!f(3));
    \\           ^
    \\failed command: ./.zig-cache/o/76ad07b337f41a287ce02a46a5fe94ea/test --cache-dir=./.zig-cache --seed=0xdfd52067 --listen=-
    \\
    \\Build Summary: 1/3 steps succeeded (1 failed); 2/3 tests passed (1 failed)
    \\test transitive failure
    \\+- run test 2 pass, 1 fail (3 total)
    \\
    \\
;

// The split fell inside `if (!ok) return ...`: the test's block ends mid-line
// and the remainder of its trace leads the step's unattributed output.
const build_test_failure_split =
    \\test
    \\+- run test 2 pass, 1 fail (3 total)
    \\) return error.TestUnexpectedResult;
    \\             ^
    \\/home/dev/p/src/a.zig:17:5: 0x1250c1e in test.f (a.zig)
    \\    try std.testing.expect(!f(3));
    \\    ^
    \\cwd-ish output: hello
    \\error: 'a.test.f' failed:
    \\       /home/dev/zig/lib/std/testing.zig:584:14: 0x1250b39 in expect (std.zig)
    \\           if (!ok
    \\failed command: ./.zig-cache/o/76ad07b337f41a287ce02a46a5fe94ea/test --cache-dir=./.zig-cache --seed=0x64f360ec --listen=-
    \\
    \\Build Summary: 1/3 steps succeeded (1 failed); 2/3 tests passed (1 failed)
    \\test transitive failure
    \\+- run test 2 pass, 1 fail (3 total)
    \\
    \\
;

test "a failing test's stderr split differently by the build runner gets the same verdict" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const intact = try classify(a, "zig build test", exited(1, build_test_failure_intact));
    const split = try classify(a, "zig build test", exited(1, build_test_failure_split));
    try expectEqual(report.CommandStatus.failed, intact.status);
    try expectEqual(report.FailureKind.test_failure, intact.failure_kind);
    try expectEqual(intact.status, split.status);
    try expectEqual(intact.failure_kind, split.failure_kind);
    try expectEqual(intact.exit_code, split.exit_code);
    try expectEqualStrings(intact.evidence.failure_summary, split.evidence.failure_summary);
    // The excerpts differ, as documented: same bytes, another place.
    try expect(!std.mem.eql(u8, intact.evidence.stderr_excerpt, split.evidence.stderr_excerpt));
}

test "a diagnostic-shaped line of a failing test that the build runner prints unattributed stays test_failure" {
    // A parser test printing the diagnostic it checks for; the split moved that
    // line out of the test's indented block to column 0.
    try expectVerdict("zig build test", exited(1,
        \\test
        \\+- run test 0 pass, 1 fail (1 total)
        \\src/parse.zig:3:7: error: expected ';', found '}'
        \\error: 'parse.test.reports a missing semicolon' failed:
        \\       expected 1 diagnostic, found 2
        \\failed command: ./.zig-cache/o/0b1c/test --cache-dir=./.zig-cache --seed=0x1 --listen=-
        \\
        \\Build Summary: 1/3 steps succeeded (1 failed); 0/1 tests passed (1 failed)
        \\test transitive failure
        \\+- run test 0 pass, 1 fail (1 total)
        \\
    ), .failed, .test_failure);
}

test "regression: a script's own `N/M` line does not hide the compile error after it" {
    // `1/2 building the tests` used to open a test binary's output region, so
    // the compile error counted as something a test printed: a kill.
    const compile_error =
        \\src/a.zig:3:5: error: expected type 'u8', found 'bool'
        \\error: 1 compilation errors
        \\failed command: zig test
        \\
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "1/2 building the tests\n", "1/2 building the tests...\n", "2/2 a.test_x...\n", "1/2 .test.x...\n", "1/2 \n" }) |line| {
        const text = try std.mem.concat(arena.allocator(), u8, &.{ line, compile_error });
        try expectVerdict("sh test.sh", exited(1, text), .failed, .compile_error);
    }
}

test "every form of the test runner's progress line starts a test binary's output" {
    // A named test, one in a container, an unnamed one, a decltest, and a name
    // that holds the `...` that ends the line.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "main.test.adds two", "main.S.test.in struct", "main.test_0", "main.decltest.add", "sub dir/main.test.a...b" }) |name| {
        const text = try arena.allocator().print(
            \\1/1 {s}...input rejected:
            \\src/input.zig:1:1: error: expected identifier
            \\FAIL (TestUnexpectedResult)
            \\0 passed; 0 skipped; 1 failed.
            \\error: the following test command failed with exit code 1:
            \\.zig-cache/o/0123456789abcdef0123456789abcdef/test --seed=0x1
            \\
        , .{name});
        try expectVerdict("sh test.sh", exited(1, text), .failed, .test_failure);
    }
}
