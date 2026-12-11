//! Regression tests for src/exec.zig (wall-clock timeout, process-group
//! teardown, bounded output). The first two tests are ported from jaidaken's fork
//! (jaidaken/zentinel@b324a0f), where each was proven red against the unfixed
//! `std.process.run` path first. A timeout is reported as `RunResult.timed_out`
//! (with the output captured so far), not as an error.
const std = @import("std");
const builtin = @import("builtin");
const exec = @import("zentinel_exec");

/// These tests drive a POSIX shell (`sh -c`), and the descendant test also uses
/// POSIX signals and pids, so they are skipped where neither exists. The skip is
/// comptime-known, so the POSIX-only code below it is never compiled for Windows.
const posix_shell_available = switch (builtin.os.tag) {
    .windows, .wasi => false,
    else => true,
};

const expectEqual = std.testing.expectEqual;

const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

/// The zentinel binary is a child subreaper on Linux (`exec.installInterruptForwarding`),
/// so a command's orphaned descendants become its own children and are reaped as
/// soon as they exit. Tests that spawn take the same role, so teardown does not
/// depend on how quickly the machine's init reaps orphans (in some containers it
/// takes more than a second).
fn likeTheBinary() void {
    _ = exec.adoptOrphans();
}

fn free(result: exec.RunResult) void {
    std.testing.allocator.free(result.stdout);
    std.testing.allocator.free(result.stderr);
}

const Clock = std.Io.Clock;

fn millis(ms: i64) std.Io.Timeout {
    return .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(ms), .clock = .awake } };
}

fn elapsedMs(io: std.Io, start: Clock.Timestamp) i64 {
    const ns = start.durationTo(Clock.Timestamp.now(io, .awake)).raw.nanoseconds;
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

// Both tests drive real processes because the defects they pin are properties of
// process teardown and of wall time; a mock executor cannot exhibit either. Every
// child self-terminates so that an unfixed tree fails these tests instead of
// hanging the suite.

test "run_times_out_on_wall_clock_while_child_keeps_writing" {
    if (!posix_shell_available) return error.SkipZigTest;
    likeTheBinary();
    const io = std.testing.io;

    // The child writes every ~50ms for ~5s, then exits on its own. Against a
    // per-read (idle) timeout each write restarts the clock and nothing ever
    // fires, so the call returns the child's clean exit at ~5s and this test
    // fails on both assertions. Against a wall-clock deadline it fires at 400ms.
    const script = "i=0; while [ $i -lt 100 ]; do echo tick; i=$((i+1)); sleep 0.05; done";
    const argv = [_][]const u8{ "sh", "-c", script };

    const start = Clock.Timestamp.now(io, .awake);
    const result = try exec.run(std.testing.allocator, io, .{
        .argv = &argv,
        .timeout = millis(400),
    });
    defer free(result);
    const took = elapsedMs(io, start);

    try expect(result.timed_out);

    // The decisive half: timing out is not enough, it has to happen EARLY. A
    // tree that only gave up when the child exited would also report a timeout
    // on a slower machine, so assert it returned nowhere near the child's ~5s
    // life.
    try expect(took < 2000);
}

test "run_kills_descendants_that_outlive_the_direct_child" {
    if (!posix_shell_available) return error.SkipZigTest;
    likeTheBinary();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // The direct child backgrounds a grandchild that records its own pid and then
    // sleeps far past the timeout, and keeps writing so the deadline is what ends
    // the run. `exec` replaces the inner shell, so `pid` holds the sleeper itself.
    // Killing only the direct child leaves that sleeper alive; killing the process
    // group reaches it.
    const script =
        "sh -c 'echo $$ > pid; exec sleep 300' & " ++
        "i=0; while [ $i -lt 100 ]; do echo tick; i=$((i+1)); sleep 0.05; done";
    const argv = [_][]const u8{ "sh", "-c", script };

    const result = try exec.run(std.testing.allocator, io, .{
        .argv = &argv,
        .cwd = .{ .dir = tmp.dir },
        .timeout = millis(400),
    });
    defer free(result);
    try expect(result.timed_out);

    const raw = try tmp.dir.readFileAlloc(io, "pid", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(raw);
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, raw, " \t\r\n"), 10);

    // The group signal is delivered synchronously, but the sleeper is reparented
    // when its shell dies and needs a moment to be reaped, so poll for its
    // disappearance rather than sampling once.
    var waited: i64 = 0;
    while (waited < 3000) : (waited += 50) {
        // Signal 0 performs error checking only: it probes liveness without
        // delivering anything, and reports ESRCH once the pid is gone.
        std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => return err,
        };
        try millis(50).sleep(io);
    }

    // Still alive after the poll window: the descendant outlived its group.
    return error.DescendantSurvivedTimeout;
}

test "the live child-group registry is empty after normal and timed-out runs" {
    if (!posix_shell_available or !exec.process_groups_supported) return error.SkipZigTest;
    likeTheBinary();
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    // A run that exits normally.
    const ok = try exec.run(gpa, io, .{ .argv = &.{ "sh", "-c", "echo hi" }, .timeout = millis(5000) });
    gpa.free(ok.stdout);
    gpa.free(ok.stderr);
    try expectEqual(@as(usize, 0), exec.liveGroupCount());

    // A run torn down by its deadline.
    const late = try exec.run(gpa, io, .{ .argv = &.{ "sh", "-c", "sleep 5" }, .timeout = millis(200) });
    free(late);
    try expect(late.timed_out);
    try expectEqual(@as(usize, 0), exec.liveGroupCount());
}

// --- Deadline covers the whole command --------------------------------------

test "regression: a child that closes its output pipes is still stopped at the deadline" {
    if (!posix_shell_available) return error.SkipZigTest;
    likeTheBinary();
    const io = std.testing.io;

    // Both pipes reach end-of-stream at once, so a deadline that is only applied
    // to reads never fires: the call used to block in an unbounded wait for the
    // ~4s the child lives and then report a clean exit.
    const start = Clock.Timestamp.now(io, .awake);
    const result = try exec.run(std.testing.allocator, io, .{
        .argv = &.{ "sh", "-c", "exec >/dev/null 2>&1; sleep 4" },
        .timeout = millis(400),
    });
    defer free(result);
    const took = elapsedMs(io, start);

    try expect(result.timed_out);
    try expect(took < 2000);
    try expectEqual(@as(usize, 0), exec.liveGroupCount());
}

test "regression: a child that closes its pipes and exits in time keeps its exit status" {
    if (!posix_shell_available) return error.SkipZigTest;
    likeTheBinary();
    const io = std.testing.io;

    const result = try exec.run(std.testing.allocator, io, .{
        .argv = &.{ "sh", "-c", "echo early; exec >/dev/null 2>&1; sleep 0.3; exit 9" },
        .timeout = millis(5000),
    });
    defer free(result);

    try expect(!result.timed_out);
    try expectEqual(std.process.Child.Term{ .exited = 9 }, result.term);
    try expectEqualStrings("early\n", result.stdout);
}

test "regression: output captured before the deadline is returned with the timeout" {
    if (!posix_shell_available) return error.SkipZigTest;
    likeTheBinary();
    const io = std.testing.io;

    const result = try exec.run(std.testing.allocator, io, .{
        .argv = &.{ "sh", "-c", "echo progress; echo diagnostics >&2; sleep 4" },
        .timeout = millis(400),
    });
    defer free(result);

    try expect(result.timed_out);
    try expectEqualStrings("progress\n", result.stdout);
    try expectEqualStrings("diagnostics\n", result.stderr);
}

test "regression: a child that floods its output is still stopped at the deadline" {
    if (!posix_shell_available) return error.SkipZigTest;
    likeTheBinary();
    const io = std.testing.io;

    // Data is always ready, so no read ever has to wait for the deadline.
    const start = Clock.Timestamp.now(io, .awake);
    const result = try exec.run(std.testing.allocator, io, .{
        .argv = &.{ "sh", "-c", "while :; do echo flood-flood-flood-flood-flood-flood-flood; done" },
        .stdout_limit = .limited(4096),
        .timeout = millis(400),
    });
    defer free(result);
    const took = elapsedMs(io, start);

    try expect(result.timed_out);
    try expect(took < 2000);
    try expect(result.stdout.len <= 4096 + 64);
}

test "regression: a direct child that exits is not timed out because a descendant holds its pipes" {
    if (!posix_shell_available) return error.SkipZigTest;
    likeTheBinary();
    const io = std.testing.io;

    // The backgrounded sleeper inherits both pipes and keeps them open for ~4s.
    // Reading until end-of-stream therefore ran into the 2s deadline and
    // reported a timeout for a command that had finished at once with status 3.
    const start = Clock.Timestamp.now(io, .awake);
    const result = try exec.run(std.testing.allocator, io, .{
        .argv = &.{ "sh", "-c", "sleep 4 & echo done; echo warn >&2; exit 3" },
        .timeout = millis(2000),
    });
    defer free(result);
    const took = elapsedMs(io, start);

    try expect(!result.timed_out);
    try expectEqual(std.process.Child.Term{ .exited = 3 }, result.term);
    try expectEqualStrings("done\n", result.stdout);
    try expectEqualStrings("warn\n", result.stderr);
    try expect(took < 1500);
    try expectEqual(@as(usize, 0), exec.liveGroupCount());
}

test "a child killed by a signal reports the signal, not an exit code" {
    if (!posix_shell_available) return error.SkipZigTest;
    likeTheBinary();
    const io = std.testing.io;

    const result = try exec.run(std.testing.allocator, io, .{
        .argv = &.{ "sh", "-c", "kill -SEGV $$" },
        .timeout = millis(5000),
    });
    defer free(result);

    try expect(!result.timed_out);
    try expect(result.term == .signal);
}

// --- Output limits bound what is kept, not what may be written ----------------

test "regression: output over the limit keeps the exit status, the start and the end" {
    if (!posix_shell_available) return error.SkipZigTest;
    likeTheBinary();
    const io = std.testing.io;

    // ~300 KiB on stdout against a 4 KiB limit used to fail the whole call with
    // `error.StreamTooLong`, which the CLI reported as a compiler crash.
    const script =
        "echo FIRST-LINE; " ++
        "i=0; while [ $i -lt 6000 ]; do echo \"filler line $i padding-padding-padding-padding\"; i=$((i+1)); done; " ++
        "echo LAST-LINE; exit 7";
    const result = try exec.run(std.testing.allocator, io, .{
        .argv = &.{ "sh", "-c", script },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = millis(20000),
    });
    defer free(result);

    try expect(!result.timed_out);
    try expectEqual(std.process.Child.Term{ .exited = 7 }, result.term);
    try expect(result.stdout_omitted > 200_000);
    try expectEqual(@as(u64, 0), result.stderr_omitted);
    try expect(result.stdout.len <= 4096 + 64);
    try expect(std.mem.startsWith(u8, result.stdout, "FIRST-LINE\nfiller line 0 "));
    try expect(std.mem.endsWith(u8, result.stdout, "padding\nLAST-LINE\n"));

    // Exactly one marker, on its own line, stating how much was dropped; every
    // other line is one the command really wrote, in full.
    var marker_buf: [96]u8 = undefined;
    const marker = try std.fmt.bufPrint(&marker_buf, exec.omission_marker, .{result.stdout_omitted});
    try expectEqual(@as(usize, 1), std.mem.count(u8, result.stdout, marker));
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, result.stdout, "\n"), '\n');
    while (lines.next()) |line| {
        const whole = std.mem.eql(u8, line, "FIRST-LINE") or std.mem.eql(u8, line, "LAST-LINE") or
            std.mem.eql(u8, line, std.mem.trimEnd(u8, marker, "\n")) or
            (std.mem.startsWith(u8, line, "filler line ") and std.mem.endsWith(u8, line, " padding-padding-padding-padding"));
        if (!whole) {
            std.debug.print("partial line survived truncation: '{s}'\n", .{line});
            return error.PartialLineKept;
        }
    }
}

test "regression: stderr over the limit is truncated independently of stdout" {
    if (!posix_shell_available) return error.SkipZigTest;
    likeTheBinary();
    const io = std.testing.io;

    const script =
        "echo out-only; " ++
        "i=0; while [ $i -lt 3000 ]; do echo \"noise $i ................................\" >&2; i=$((i+1)); done; " ++
        "echo 'error: the end' >&2";
    const result = try exec.run(std.testing.allocator, io, .{
        .argv = &.{ "sh", "-c", script },
        .stdout_limit = .limited(2048),
        .stderr_limit = .limited(2048),
        .timeout = millis(20000),
    });
    defer free(result);

    try expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try expectEqualStrings("out-only\n", result.stdout);
    try expectEqual(@as(u64, 0), result.stdout_omitted);
    try expect(result.stderr_omitted > 0);
    try expect(std.mem.startsWith(u8, result.stderr, "noise 0 "));
    try expect(std.mem.endsWith(u8, result.stderr, "\nerror: the end\n"));
}

test "output at or under the limit is returned byte for byte" {
    if (!posix_shell_available) return error.SkipZigTest;
    likeTheBinary();
    const io = std.testing.io;

    // `printf` writes exactly 10 bytes; the limit is exactly 10.
    const exact = try exec.run(std.testing.allocator, io, .{
        .argv = &.{ "sh", "-c", "printf 0123456789" },
        .stdout_limit = .limited(10),
        .timeout = millis(5000),
    });
    defer free(exact);
    try expectEqualStrings("0123456789", exact.stdout);
    try expectEqual(@as(u64, 0), exact.stdout_omitted);

    // One byte more than the limit and no newline to cut on: the head and tail
    // halves are kept around the marker.
    const over = try exec.run(std.testing.allocator, io, .{
        .argv = &.{ "sh", "-c", "printf 0123456789A" },
        .stdout_limit = .limited(10),
        .timeout = millis(5000),
    });
    defer free(over);
    try expectEqualStrings("01234\n[zentinel: 1 bytes of output omitted]\n6789A", over.stdout);
    try expectEqual(@as(u64, 1), over.stdout_omitted);

    // No limit: everything is kept.
    const unlimited = try exec.run(std.testing.allocator, io, .{
        .argv = &.{ "sh", "-c", "i=0; while [ $i -lt 2000 ]; do echo 0123456789012345678901234567890123456789; i=$((i+1)); done" },
        .timeout = millis(20000),
    });
    defer free(unlimited);
    try expectEqual(@as(usize, 2000 * 41), unlimited.stdout.len);
    try expectEqual(@as(u64, 0), unlimited.stdout_omitted);
}

test "truncation never splits a UTF-8 sequence when the stream has no newline" {
    if (!posix_shell_available) return error.SkipZigTest;
    likeTheBinary();
    const io = std.testing.io;

    // 40 three-byte characters (120 bytes) against a 20-byte limit: neither
    // cut lands on a character boundary by itself.
    const result = try exec.run(std.testing.allocator, io, .{
        .argv = &.{ "sh", "-c", "i=0; while [ $i -lt 40 ]; do printf '\\342\\202\\254'; i=$((i+1)); done" },
        .stdout_limit = .limited(20),
        .timeout = millis(5000),
    });
    defer free(result);
    try expect(result.stdout_omitted > 0);
    try expect(std.unicode.utf8ValidateSlice(result.stdout));
}

// --- A command ends with its direct child ------------------------------------

test "regression: a descendant that keeps writing after the direct child exits does not stretch the command to its timeout" {
    if (!posix_shell_available) return error.SkipZigTest;
    likeTheBinary();
    const io = std.testing.io;

    // The helper inherits both pipes and writes to them every 10ms, forever. Every
    // read succeeded, so the exit of the direct child was never noticed and the
    // command ran into its deadline: a command that had passed was a timeout.
    const start = Clock.Timestamp.now(io, .awake);
    const result = try exec.run(std.testing.allocator, io, .{
        .argv = &.{ "sh", "-c", "( while :; do echo helper; sleep 0.01; done ) & echo done; exit 0" },
        .timeout = millis(6000),
    });
    defer free(result);
    const took = elapsedMs(io, start);

    try expect(!result.timed_out);
    try expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
    try expect(std.mem.startsWith(u8, result.stdout, "done\n") or std.mem.startsWith(u8, result.stdout, "helper\n"));
    try expect(took < 4000);
    try expectEqual(@as(usize, 0), exec.liveGroupCount());
}

// --- Graceful teardown ----------------------------------------------------------

test "regression: a timed-out command's group gets SIGTERM before SIGKILL" {
    if (!posix_shell_available) return error.SkipZigTest;
    likeTheBinary();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // The command cleans up on SIGTERM. Teardown used to send SIGKILL at once,
    // which a command cannot act on: a nested zentinel could not end its own
    // children's groups.
    const result = try exec.run(std.testing.allocator, io, .{
        .argv = &.{ "sh", "-c", "trap 'echo cleaned > cleaned; exit 0' TERM; echo ready; while :; do sleep 0.05; done" },
        .cwd = .{ .dir = tmp.dir },
        .timeout = millis(500),
    });
    defer free(result);

    try expect(result.timed_out);
    try expectEqualStrings("ready\n", result.stdout);
    const cleaned = try tmp.dir.readFileAlloc(io, "cleaned", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(cleaned);
    try expectEqualStrings("cleaned\n", cleaned);
    try expectEqual(@as(usize, 0), exec.liveGroupCount());
}

test "a command that ignores SIGTERM is killed after the grace period" {
    if (!posix_shell_available) return error.SkipZigTest;
    likeTheBinary();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // `trap '' TERM` is inherited by the loop's `sleep`s too: only SIGKILL ends
    // this group.
    const start = Clock.Timestamp.now(io, .awake);
    const result = try exec.run(std.testing.allocator, io, .{
        .argv = &.{ "sh", "-c", "trap '' TERM; echo $$ > pid; while :; do sleep 0.05; done" },
        .cwd = .{ .dir = tmp.dir },
        .timeout = millis(300),
    });
    defer free(result);
    const took = elapsedMs(io, start);

    try expect(result.timed_out);
    // It waited for the grace period, and not much longer.
    try expect(took >= exec.term_grace_ms);
    try expect(took < 300 + exec.term_grace_ms + 4000);
    const raw = try tmp.dir.readFileAlloc(io, "pid", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(raw);
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, raw, " \t\r\n"), 10);
    try expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(@intCast(0))));
}

// --- Descendants that leave the process group (Linux) -------------------------

test "regression: a descendant that left the command's process group is ended once no command runs" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // child subreaper
    if (!exec.adoptOrphans()) return error.SkipZigTest;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // `setsid` moves the sleeper into a session and group of its own, so the
    // group teardown cannot reach it, and it outlived the command by 300s.
    // `exec` makes the recorded pid the sleeper's own.
    const result = try exec.run(std.testing.allocator, io, .{
        .argv = &.{ "sh", "-c", "setsid sh -c 'echo $$ > pid.tmp; mv pid.tmp pid; exec sleep 300' </dev/null >/dev/null 2>&1 & while [ ! -f pid ]; do sleep 0.01; done; exit 0" },
        .cwd = .{ .dir = tmp.dir },
        .timeout = millis(10000),
    });
    defer free(result);
    try expect(!result.timed_out);
    try expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);

    const raw = try tmp.dir.readFileAlloc(io, "pid", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(raw);
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, raw, " \t\r\n"), 10);
    // Never leave it behind if the fix regresses.
    defer std.posix.kill(pid, .KILL) catch {};

    // Ended, and reaped, by the time `run` returned: no command was running.
    try expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(@intCast(0))));
}
