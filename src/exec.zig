// Layer: side_effect_adapter

//! Wall-bounded process execution with process-group teardown.
//!
//! Exists because `std.process.run` is wrong for a mutation runner in two ways
//! that only appear when a mutant hangs:
//!
//! 1. `RunOptions.timeout` is forwarded to every `MultiReader.fill` call in the
//!    collection loop. An `Io.Timeout.duration` resolves with `.fromNow` at each
//!    use, so a child that writes anything before the limit expires restarts the
//!    clock. That is an idle timeout, not a wall-clock bound, and `zig build`
//!    emits progress continuously, so a mutant looping forever is never timed
//!    out. This module resolves the timeout to an absolute `.deadline` once,
//!    before the loop.
//!
//! 2. Teardown is `child.kill`, which signals only the DIRECT child. `zig build
//!    test` is three processes deep (zig -> build runner -> test binary), so the
//!    two that hold the memory are orphaned. `RunOptions` has no `pgid` field,
//!    so the stdlib helper cannot be configured out of this. Here the child is a
//!    new process-group leader and teardown signals the whole group.
//!
//! Because each child leads its own process group, a terminal's Ctrl-C (sent to
//! the FOREGROUND process group, i.e. zentinel's) no longer reaches it. So every
//! running child group is recorded in a process-wide registry, and
//! `installInterruptForwarding` makes SIGINT/SIGTERM/SIGHUP kill those groups
//! before zentinel itself terminates with the same signal.
//!
//! Two further properties were added after an audit of the port:
//!
//! 3. `std.process.run` FAILS the whole call (`error.StreamTooLong`) when a
//!    stream outgrows its limit, discarding the exit status with it. A baseline
//!    or mutant whose tests are merely noisy was then reported as a crash. Here
//!    a limit is a bound on what is KEPT: the start and the end of the stream
//!    survive, the middle is counted and dropped, the child is drained to the
//!    end and its real exit status is returned.
//!
//! 4. `std.process.run` applies the timeout only while it is reading. A child
//!    that closes or redirects its stdout/stderr ends the read loop at once and
//!    the unbounded `child.wait` that follows blocks for as long as the child
//!    lives. Here the same deadline also bounds the wait for the exit status,
//!    and what was captured before the deadline is returned with the timeout
//!    instead of being thrown away.
//!
//! The collection loop therefore no longer mirrors `std.process.run`; it still
//! uses `Io.File.MultiReader`, consuming each stream as it arrives.
//!
//! Wall-clock timeout and process-group teardown: ported from jaidaken's fork
//! (jaidaken/zentinel@b324a0f, 0.17 version from jaidaken/zentinel@0d3a914).

const std = @import("std");
const builtin = @import("builtin");

const Io = std.Io;
const Child = std.process.Child;
const posix = std.posix;

const Allocator = std.mem.Allocator;

/// Neither a timeout nor oversized output is an error here: both are reported
/// in `RunResult` together with whatever was captured.
pub const RunError = std.process.SpawnError || Io.File.MultiReader.UnendingError || Child.WaitError;

pub const RunResult = struct {
    /// How the direct child ended. Not meaningful when `timed_out` is set: the
    /// process group was killed at the deadline.
    term: Child.Term,
    stdout: []u8,
    stderr: []u8,
    /// The wall-clock deadline passed before the command finished. `stdout` and
    /// `stderr` hold what had been captured by then.
    timed_out: bool = false,
    /// Bytes dropped from the middle of each stream because it outgrew its
    /// limit (0 = complete). A truncated stream carries one `omission_marker`
    /// line where the bytes were dropped.
    stdout_omitted: u64 = 0,
    stderr_omitted: u64 = 0,
};

pub const RunOptions = struct {
    argv: []const []const u8,
    /// Upper bound on the bytes KEPT per stream, not on what the child may
    /// write: a longer stream keeps its first and last halves (whole lines
    /// where it has any) and the run still completes normally.
    stdout_limit: Io.Limit = .unlimited,
    stderr_limit: Io.Limit = .unlimited,
    /// Free space requested for each pipe read.
    reserve_amount: usize = 4096,
    cwd: Child.Cwd = .inherit,
    environ_map: ?*const std.process.Environ.Map = null,
    /// Bounds the TOTAL wall time of the command, not the gap between reads,
    /// and applies whether or not the child keeps its output pipes open.
    timeout: Io.Timeout = .none,
};

/// Process groups are a POSIX concept. On targets without them the group
/// teardown degrades to the direct-child kill that `std.process.run` performs,
/// which is strictly no worse than the stdlib behaviour.
pub const process_groups_supported = switch (builtin.os.tag) {
    .windows, .wasi => false,
    else => true,
};

// --- Live child-group registry ----------------------------------------------

/// Slots for the process groups of children currently running. A slot holds a
/// group id (> 0) or 0 when free. Sized well above any `--jobs` count; when every
/// slot is taken a child simply runs untracked (it is still torn down on timeout,
/// only an interrupt during its run cannot reach it).
const registry_capacity = 256;
var registry: [registry_capacity]std.atomic.Value(i32) = @splat(.init(0));

/// Record `group` as live; returns its slot, or null when the registry is full.
fn track(group: i32) ?usize {
    for (&registry, 0..) |*slot, i| {
        if (slot.cmpxchgStrong(0, group, .acq_rel, .monotonic) == null) return i;
    }
    return null;
}

fn untrack(slot: ?usize) void {
    if (slot) |i| registry[i].store(0, .release);
}

/// Number of child groups currently recorded as live (observational; tests use it
/// to prove the registry is emptied after every run).
pub fn liveGroupCount() usize {
    var n: usize = 0;
    for (&registry) |*slot| {
        if (slot.load(.acquire) != 0) n += 1;
    }
    return n;
}

/// SIGKILL every recorded child group. Async-signal-safe: atomic loads and
/// `kill(2)` only.
fn killLiveGroups() void {
    for (&registry) |*slot| {
        const group = slot.load(.acquire);
        if (group > 0) posix.kill(-group, .KILL) catch {};
    }
}

const forwarded_signals = [_]posix.SIG{ .INT, .TERM, .HUP };

fn forwardInterrupt(sig: posix.SIG) callconv(.c) void {
    killLiveGroups();
    // Terminate the way the signal would have without the handler, so the exit
    // status a shell or CI runner sees is unchanged (130 for Ctrl-C, ...). The
    // re-raised signal is pending until this handler returns, then the restored
    // default disposition takes effect.
    const default: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(sig, &default, null);
    posix.raise(sig) catch {};
}

/// Make SIGINT, SIGTERM and SIGHUP kill every running child process group before
/// zentinel terminates. Call once at startup. A signal the parent set to be
/// ignored (e.g. SIGINT for a background job) stays ignored. No-op where process
/// groups are not used.
pub fn installInterruptForwarding() void {
    if (!process_groups_supported) return;
    for (forwarded_signals) |sig| {
        var current: posix.Sigaction = undefined;
        posix.sigaction(sig, null, &current);
        if (current.handler.handler == posix.SIG.IGN) continue;
        const act: posix.Sigaction = .{
            .handler = .{ .handler = forwardInterrupt },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(sig, &act, null);
    }
}

// --- Bounded output capture -------------------------------------------------

/// Written on its own line where bytes were dropped from a truncated stream.
/// `{d}` is the number of bytes omitted.
pub const omission_marker = "[zentinel: {d} bytes of output omitted]\n";

/// Collects one output stream within a byte budget. Until the stream outgrows
/// `limit` everything is kept. After that the first `limit / 2` bytes are frozen
/// and the rest of the budget is a rolling window over the most recent bytes, so
/// both the first diagnostics and the final summary of a noisy command survive.
const Capture = struct {
    limit: ?usize,
    data: std.ArrayList(u8) = .empty,
    /// Set once the stream has outgrown `limit`: `data[0..headLen()]` is then
    /// frozen and `data[headLen()..]` is the rolling tail.
    rolling: bool = false,
    omitted: u64 = 0,

    fn deinit(c: *Capture, gpa: Allocator) void {
        c.data.deinit(gpa);
    }

    fn headLen(c: *const Capture) usize {
        return c.limit.? / 2;
    }

    fn tailCap(c: *const Capture) usize {
        return c.limit.? - c.headLen();
    }

    /// Move everything `reader` has buffered into the capture.
    fn take(c: *Capture, gpa: Allocator, reader: *Io.Reader) Allocator.Error!void {
        const bytes = reader.buffered();
        if (bytes.len == 0) return;
        try c.append(gpa, bytes);
        reader.toss(bytes.len);
    }

    fn append(c: *Capture, gpa: Allocator, bytes: []const u8) Allocator.Error!void {
        const limit = c.limit orelse return c.data.appendSlice(gpa, bytes);
        if (!c.rolling and c.data.items.len + bytes.len <= limit) return c.data.appendSlice(gpa, bytes);
        c.rolling = true;
        try c.data.appendSlice(gpa, bytes);
        // Let the window reach twice its final size before sliding it back, so
        // the copy is amortized over the bytes appended instead of being paid on
        // every read.
        if (c.data.items.len - c.headLen() > 2 * c.tailCap()) c.slide();
    }

    /// Drop the oldest bytes of the rolling window so it fits `tailCap()`.
    fn slide(c: *Capture) void {
        const head_len = c.headLen();
        const tail_cap = c.tailCap();
        const window = c.data.items[head_len..];
        if (window.len <= tail_cap) return;
        const drop = window.len - tail_cap;
        @memmove(window[0..tail_cap], window[drop..]);
        c.data.shrinkRetainingCapacity(head_len + tail_cap);
        c.omitted += drop;
    }

    const Finished = struct { bytes: []u8, omitted: u64 };

    /// The captured stream, caller-owned. A truncated stream is cut on line
    /// boundaries where it has any, so every line that survives is a line the
    /// command really wrote: output classification matches whole lines and must
    /// not see the back half of one as if it started in column 0.
    fn finish(c: *Capture, gpa: Allocator) Allocator.Error!Finished {
        if (!c.rolling) return .{ .bytes = try c.data.toOwnedSlice(gpa), .omitted = 0 };
        c.slide();
        const head_len = c.headLen();
        const head_all = c.data.items[0..head_len];
        const tail_all = c.data.items[head_len..];
        const head = head_all[0..wholePrefixLen(head_all)];
        const tail = tail_all[partialPrefixLen(tail_all)..];
        const omitted = c.omitted + (head_all.len - head.len) + (tail_all.len - tail.len);

        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        try out.ensureTotalCapacity(gpa, head.len + tail.len + omission_marker.len + 24);
        try out.appendSlice(gpa, head);
        if (head.len != 0 and head[head.len - 1] != '\n') try out.append(gpa, '\n');
        try out.print(gpa, omission_marker, .{omitted});
        try out.appendSlice(gpa, tail);
        c.data.clearAndFree(gpa);
        return .{ .bytes = try out.toOwnedSlice(gpa), .omitted = omitted };
    }
};

fn isUtf8Continuation(byte: u8) bool {
    return (byte & 0xC0) == 0x80;
}

/// Length of the longest prefix of `text` that ends on a line boundary, or, when
/// `text` holds no newline, on a UTF-8 sequence boundary.
fn wholePrefixLen(text: []const u8) usize {
    if (std.mem.lastIndexOfScalar(u8, text, '\n')) |i| return i + 1;
    // Step back over a trailing sequence that the cut left incomplete.
    var end = text.len;
    var back: usize = 0;
    while (end > 0 and back < 4) : (back += 1) {
        const byte = text[end - 1];
        if (isUtf8Continuation(byte)) {
            end -= 1;
            continue;
        }
        const need = std.unicode.utf8ByteSequenceLength(byte) catch return text.len;
        return if (need > text.len - (end - 1)) end - 1 else text.len;
    }
    return text.len;
}

/// Bytes to skip at the start of `text` so it begins on a line boundary, or, when
/// `text` holds no newline, on a UTF-8 sequence boundary.
fn partialPrefixLen(text: []const u8) usize {
    if (std.mem.indexOfScalar(u8, text, '\n')) |i| return i + 1;
    var skip: usize = 0;
    while (skip < text.len and skip < 3 and isUtf8Continuation(text[skip])) skip += 1;
    return skip;
}

// --- Deadline helpers -------------------------------------------------------

fn expired(io: Io, deadline: Io.Timeout) bool {
    return switch (deadline) {
        .none => false,
        .deadline => |at| at.durationFromNow(io).raw.nanoseconds <= 0,
        .duration => unreachable, // resolved by `toDeadline` before use
    };
}

/// `interval_ms` from now, or `deadline` if that comes first.
fn wakeBy(io: Io, deadline: Io.Timeout, interval_ms: i64) Io.Timeout {
    const interval = Io.Duration.fromMilliseconds(interval_ms);
    switch (deadline) {
        .none => return .{ .deadline = .fromNow(io, .{ .raw = interval, .clock = .awake }) },
        .deadline => |at| {
            const wake: Io.Clock.Timestamp = .fromNow(io, .{ .raw = interval, .clock = at.clock });
            return .{ .deadline = if (wake.compare(.lt, at)) wake else at };
        },
        .duration => unreachable, // resolved by `toDeadline` before use
    }
}

// --- Bounded execution --------------------------------------------------------

/// Whether the direct child's exit can be observed without blocking. Where it
/// cannot, the wait for the exit status falls back to the blocking
/// `Child.wait`, i.e. to what `std.process.run` does.
const can_poll_exit = process_groups_supported;

/// While output is being collected, how often to check whether the direct child
/// has already exited although something still holds its pipes open.
const exit_poll_interval_ms = 100;

/// After the direct child has exited with its pipes still held open by a
/// descendant: how long to keep reading what is already in flight.
const exit_drain_grace_ms = 200;

/// The spawned child plus what `run` needs to tear it down exactly once.
const Running = struct {
    child: *Child,
    /// Captured at spawn because `Child.kill`/`Child.wait` clear `child.id`, and
    /// the group id is the child's pid.
    group: ?Child.Id,
    /// Set once the direct child has been reaped.
    term: ?Child.Term = null,

    /// Non-blocking. True once the direct child has terminated; it has then been
    /// reaped and its pid must not be signalled again.
    fn pollExit(r: *Running) bool {
        if (r.term != null) return true;
        if (!can_poll_exit) return false;
        const pid = r.child.id orelse return false;
        var status: if (builtin.link_libc) c_int else i32 = undefined;
        while (true) {
            const rc = posix.system.waitpid(pid, &status, posix.W.NOHANG);
            switch (posix.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return false;
                    r.term = Io.Threaded.statusToTerm(@bitCast(status));
                    return true;
                },
                .INTR => continue,
                // The child cannot be waited for (e.g. the parent ignores
                // SIGCHLD and the kernel reaped it). Its status is gone;
                // report that rather than polling until the deadline.
                else => {
                    r.term = .{ .unknown = 0 };
                    return true;
                },
            }
        }
    }

    /// Wait for the direct child to exit, no longer than `deadline`. False when
    /// the deadline passed first.
    fn awaitExit(r: *Running, io: Io, deadline: Io.Timeout) Child.WaitError!bool {
        if (!can_poll_exit) {
            r.term = try r.child.wait(io);
            return true;
        }
        var pause_ms: i64 = 1;
        while (true) {
            if (r.pollExit()) return true;
            if (expired(io, deadline)) return false;
            try wakeBy(io, deadline, pause_ms).sleep(io);
            pause_ms = @min(pause_ms * 2, 50);
        }
    }

    /// Terminate the child and every descendant it left behind, then release it.
    ///
    /// The group is signalled FIRST so that descendants which have outlived the
    /// direct child (an orphaned build runner, a wedged test binary) are
    /// covered: once the direct child is reaped the group id is no longer
    /// recoverable from it. Signalling an already-empty group fails with
    /// `ProcessNotFound`, which is the expected outcome on the success path and
    /// is not an error worth surfacing.
    fn teardown(r: *Running, io: Io) void {
        if (process_groups_supported) {
            if (r.group) |gid| {
                // Teardown on a path that is already unwinding: a failure to
                // signal leaves nothing for the caller to act on.
                posix.kill(-gid, .KILL) catch {};
            }
        }
        if (r.term != null and r.child.id != null) {
            // Reaped by `pollExit`, so `Child.kill` must not run: it would
            // signal a pid the kernel is free to hand to another process. Only
            // the pipe ends are left to release.
            if (r.child.stdout) |file| file.close(io);
            if (r.child.stderr) |file| file.close(io);
            r.child.stdout = null;
            r.child.stderr = null;
            r.child.id = null;
            return;
        }
        r.child.kill(io);
    }
};

const Collected = enum {
    /// Both pipes reached their end.
    end_of_stream,
    /// The direct child exited while a descendant kept the pipes open.
    child_exited,
    /// The deadline passed first.
    deadline,
};

/// Read both pipes into `out`/`err` until they end, the direct child is found to
/// have exited, or `deadline` passes. The `MultiReader` and its pending reads are
/// gone when this returns, so the pipe ends can be closed afterwards.
fn collect(
    gpa: Allocator,
    io: Io,
    running: *Running,
    deadline: Io.Timeout,
    reserve_amount: usize,
    out: *Capture,
    err: *Capture,
) RunError!Collected {
    var multi_reader_buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: Io.File.MultiReader = undefined;
    multi_reader.init(gpa, io, multi_reader_buffer.toStreams(), &.{ running.child.stdout.?, running.child.stderr.? });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);

    // Set once the direct child is known to have exited: reading then stops at
    // this point in time even if a descendant keeps writing.
    var drain_until: ?Io.Timeout = null;

    while (true) {
        const wake = drain_until orelse wakeBy(io, deadline, exit_poll_interval_ms);
        if (multi_reader.fill(@max(reserve_amount, 1), wake)) |_| {
            try out.take(gpa, stdout_reader);
            try err.take(gpa, stderr_reader);
            // A stream that always has data ready never lets `fill` report a
            // timeout, so the clock is also checked after every successful read.
            if (drain_until) |until| {
                if (expired(io, until)) return .child_exited;
            } else if (expired(io, deadline)) return .deadline;
        } else |fill_err| switch (fill_err) {
            error.EndOfStream => {
                try out.take(gpa, stdout_reader);
                try err.take(gpa, stderr_reader);
                try multi_reader.checkAnyError();
                return .end_of_stream;
            },
            error.Timeout => {
                if (drain_until != null) return .child_exited;
                if (expired(io, deadline)) return .deadline;
                if (running.pollExit()) drain_until = wakeBy(io, deadline, exit_drain_grace_ms);
            },
            else => |e| return e,
        }
    }
}

/// Spawn `options.argv`, collect stdout/stderr, and return the result.
///
/// Differs from `std.process.run` in the properties this module exists for: the
/// timeout is an absolute wall-clock deadline that also covers a child which has
/// closed its pipes, teardown reaches the whole process group, the group is
/// registered for interrupt forwarding while it runs, and neither a timeout nor
/// oversized output loses the result (see `RunResult`). Caller owns
/// `stdout`/`stderr` on success.
pub fn run(gpa: Allocator, io: Io, options: RunOptions) RunError!RunResult {
    var child = try std.process.spawn(io, .{
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = options.environ_map,

        // Make the child a process-group leader so its whole tree can be
        // signalled by group id. `0` means "new group whose id is the child pid".
        .pgid = if (process_groups_supported) 0 else null,

        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });

    var running: Running = .{ .child = &child, .group = child.id };
    // Registered for interrupt forwarding until it is torn down. Deferred in this
    // order, untrack runs AFTER teardown: an interrupt arriving mid-teardown
    // still finds the group.
    const slot: ?usize = if (process_groups_supported)
        (if (running.group) |gid| track(gid) else null)
    else
        null;
    defer untrack(slot);
    defer running.teardown(io);

    // THE FIX FOR (1). Resolve the timeout to an absolute timestamp ONCE, here,
    // rather than letting each read below re-resolve a duration from "now".
    const deadline = options.timeout.toDeadline(io);

    var out: Capture = .{ .limit = options.stdout_limit.toInt() };
    defer out.deinit(gpa);
    var err: Capture = .{ .limit = options.stderr_limit.toInt() };
    defer err.deinit(gpa);

    const timed_out = switch (try collect(gpa, io, &running, deadline, options.reserve_amount, &out, &err)) {
        .deadline => true,
        .child_exited => false,
        // THE FIX FOR (4). The pipes are closed but the child may live on.
        .end_of_stream => !(try running.awaitExit(io, deadline)),
    };

    const stdout = try out.finish(gpa);
    errdefer gpa.free(stdout.bytes);
    const stderr = try err.finish(gpa);

    return .{
        .term = if (timed_out) .{ .unknown = 0 } else running.term.?,
        .stdout = stdout.bytes,
        .stderr = stderr.bytes,
        .timed_out = timed_out,
        .stdout_omitted = stdout.omitted,
        .stderr_omitted = stderr.omitted,
    };
}
