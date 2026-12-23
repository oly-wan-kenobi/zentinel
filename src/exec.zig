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
//! `installInterruptForwarding` makes SIGINT/SIGTERM/SIGHUP end those groups
//! before zentinel itself terminates with the same signal.
//!
//! Further properties added after audits of the port:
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
//! 5. A command ends when its direct child exits. A descendant that keeps the
//!    inherited pipes open, even one that keeps writing to them, is read for
//!    `exit_drain_grace_ms` more and then torn down with the group; it never
//!    stretches the command to its timeout.
//!
//! 6. Teardown is graceful: SIGTERM to the group, `term_grace_ms` for it to
//!    exit, then SIGKILL. A command that cleans up after itself on SIGTERM, such
//!    as a nested zentinel ending its own children's groups, gets to do so.
//!
//! 7. On Linux zentinel is a child subreaper, so a descendant that left its
//!    command's process group (`setsid`) and outlived it is re-parented to
//!    zentinel instead of to init, and is ended the next time no command is
//!    running (`endEscapedDescendants`). It does not take that role when it was
//!    started with children of its own (`adoptOrphans`).
//!
//! 8. On Windows, which has no process groups, each child runs in its own Job
//!    Object: teardown ends every process in the job, the timeout bounds the
//!    wait for the exit status, and a descendant holding the pipes cannot
//!    stretch the command either.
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
const linux = std.os.linux;
const windows = std.os.windows;

const Allocator = std.mem.Allocator;

const native_os = builtin.os.tag;
const is_windows = native_os == .windows;
const is_linux = native_os == .linux;

/// Neither a timeout nor oversized output is an error here: both are reported
/// in `RunResult` together with whatever was captured.
pub const RunError = std.process.SpawnError || Io.File.MultiReader.UnendingError || Child.WaitError;

pub const RunResult = struct {
    /// How the direct child ended. Not meaningful when `timed_out` is set: the
    /// process group was killed at the deadline. On Windows a process that ended
    /// by an exception (an exit status of 0xC0000000 or above, such as an access
    /// violation) is reported as `.unknown` with that status, not as an exit code.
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

/// Process groups are a POSIX concept. Windows uses a Job Object per command
/// instead (see `Job`); WASI cannot spawn processes at all.
pub const process_groups_supported = switch (native_os) {
    .windows, .wasi => false,
    else => true,
};

// --- Teardown timing ----------------------------------------------------------

/// After SIGTERM to a command's process group (at its deadline, or for
/// descendants still running when its direct child exits), how long the group
/// has to exit before it is sent SIGKILL (docs/SANDBOX_SECURITY.md).
pub const term_grace_ms = 1000;

/// On an interrupt, how long the running command groups have after SIGTERM
/// before SIGKILL. Shorter than `term_grace_ms`, so a nested zentinel that its
/// parent tears down finishes its own teardown within the parent's grace.
pub const interrupt_grace_ms = 500;

/// After SIGKILL, how long to wait for the direct child to be reaped before
/// giving up on it (a process in uninterruptible sleep cannot die sooner).
const kill_wait_max_ms = 5000;

/// After SIGKILL to a group, how long to wait for it to be empty. SIGKILL cannot
/// be caught, so this only waits for exited members to be reaped: by zentinel
/// for those it adopted, by init for the others (which an init that reaps
/// slowly, as in some containers, could otherwise stretch).
const kill_settle_ms = 1000;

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
        if (slot.cmpxchgStrong(0, group, .seq_cst, .monotonic) == null) return i;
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

// --- Signals (POSIX) --------------------------------------------------------------
//
// Everything a signal handler calls below is async-signal-safe: atomic loads,
// raw `kill`/`waitpid`/`nanosleep`/`open`/`read`/`getdents64` system calls,
// stack buffers. No allocation, no locks, no `Io`.

/// Send `sig` to `pid` (a negative `pid` names a process group), ignoring the
/// result: a target that is already gone is the expected case.
fn sendSignal(pid: posix.pid_t, sig: posix.SIG) void {
    _ = posix.system.kill(pid, sig);
}

/// Whether any process in group `gid` still exists (a zombie counts). A group
/// zentinel may not signal at all is treated as gone: nothing can be done to it.
fn groupExists(gid: posix.pid_t) bool {
    return switch (posix.errno(posix.system.kill(-gid, @fromBackingInt(0)))) {
        .SUCCESS => true,
        else => false,
    };
}

/// Reap, without blocking, every exited child of this process in group `gid`.
/// The group leader, when reaped here, has its status stored in `leader`.
fn reapGroup(gid: posix.pid_t, leader: ?*Running) void {
    while (true) {
        var status: if (builtin.link_libc) c_int else i32 = undefined;
        const rc = posix.system.waitpid(-gid, &status, posix.W.NOHANG);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return;
                if (leader) |r| {
                    if (r.term == null and @as(posix.pid_t, @intCast(rc)) == r.pid) {
                        r.term = Io.Threaded.statusToTerm(@bitCast(status));
                    }
                }
            },
            .INTR => continue,
            // ECHILD: no child of ours is left in the group (its members, if
            // any, belong to other parents).
            else => return,
        }
    }
}

fn signalLiveGroups(sig: posix.SIG) void {
    for (&registry) |*slot| {
        // Sequentially consistent with `interrupted`: see `run`.
        const group = slot.load(.seq_cst);
        if (group > 0) sendSignal(-group, sig);
    }
}

/// Whether every recorded group is gone, reaping what has exited.
fn liveGroupsGone() bool {
    var gone = true;
    for (&registry) |*slot| {
        const group = slot.load(.acquire);
        if (group <= 0) continue;
        reapGroup(group, null);
        if (groupExists(group)) gone = false;
    }
    return gone;
}

fn sleepMsUnsafe(ms: u32) void {
    var request: posix.timespec = .{ .sec = 0, .nsec = @as(@FieldType(posix.timespec, "nsec"), ms) * std.time.ns_per_ms };
    _ = posix.system.nanosleep(&request, null);
}

const forwarded_signals = [_]posix.SIG{ .INT, .TERM, .HUP };

/// Poll step while a signal handler waits for the command groups to exit.
const interrupt_poll_ms = 10;

/// Set first thing by `forwardInterrupt`: zentinel is about to end. The handler
/// runs on one thread while the workers of a `--jobs` run carry on, so without
/// it they start further commands and report the ones the interrupt ended as
/// results. `run` stops there instead (`parkIfInterrupted`).
var interrupted: std.atomic.Value(bool) = .init(false);

/// Once zentinel has been interrupted, never return: the process ends, by the
/// signal it received, as soon as the handler is done with the running commands.
fn parkIfInterrupted() void {
    if (!process_groups_supported) return;
    while (interrupted.load(.seq_cst)) sleepMsUnsafe(100);
}

fn forwardInterrupt(sig: posix.SIG) callconv(.c) void {
    interrupted.store(true, .seq_cst);
    // Ask first, then insist: a command that ends cleanly on SIGTERM (a nested
    // zentinel tearing down its own children's groups) gets the chance to.
    signalLiveGroups(.TERM);
    if (is_linux and orphans_adopted.load(.acquire)) signalChildren(.TERM);
    var waited: u32 = 0;
    while (waited < interrupt_grace_ms and !liveGroupsGone()) : (waited += interrupt_poll_ms) {
        sleepMsUnsafe(interrupt_poll_ms);
    }
    signalLiveGroups(.KILL);
    // Descendants that left their command's group and were adopted by zentinel.
    if (is_linux and orphans_adopted.load(.acquire)) signalChildren(.KILL);
    // Terminate the way the signal would have without the handler, so the exit
    // status a shell or CI runner sees is unchanged (130 for Ctrl-C, 143 for
    // SIGTERM, 129 for SIGHUP). The re-raised signal is pending until this
    // handler returns, then the restored default disposition takes effect.
    const default: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(sig, &default, null);
    posix.raise(sig) catch {};
}

/// Make SIGINT, SIGTERM and SIGHUP end every running child process group before
/// zentinel terminates, gracefully (SIGTERM, `interrupt_grace_ms`, then
/// SIGKILL), and on Linux make zentinel a child subreaper (`adoptOrphans`).
/// Call once at startup. A signal the parent set to be ignored (e.g. SIGINT for
/// a background job) stays ignored. No-op where process groups are not used.
pub fn installInterruptForwarding() void {
    if (!process_groups_supported) return;
    _ = adoptOrphans();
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

// --- Escaped descendants (Linux) ------------------------------------------------
//
// Killing a command's process group does not reach a descendant that moved to
// a group of its own (`setsid`, a daemonizing server). When its parent exits it
// is re-parented to the nearest child subreaper, normally init. With zentinel a
// subreaper, it becomes zentinel's child instead, so it can be found (by listing
// zentinel's children) and ended. It is ended when no command is running: then
// every child of zentinel is such a descendant, and none belongs to a command
// in flight. Two facts make that true: every process zentinel starts goes
// through `run`, and zentinel had no child when it took the role. A process can
// have children it never started: they are kept across `exec`, so in
// `server & exec zentinel run` the server is zentinel's child from the start.
// zentinel does not take the role then (`adoptOrphans`).

var orphans_adopted: std.atomic.Value(bool) = .init(false);
/// Whether the kernel lists each thread's children in
/// `/proc/self/task/<tid>/children` (CONFIG_PROC_CHILDREN). Otherwise children
/// are found by scanning every process's parent pid.
var children_files: std.atomic.Value(bool) = .init(false);

/// Commands in flight, and the lock that makes "no command is running" and
/// "a command is about to start" exclusive while escaped descendants are ended.
var activity_lock: Io.Mutex = .init;
var commands_running: usize = 0;

/// Make zentinel the child subreaper for its descendants (Linux only). Returns
/// whether it is one. It is not when the process already has a child, which it
/// then inherited across `exec`: such a child belongs to whoever started it, and
/// could not be told from an escaped descendant later. Called by
/// `installInterruptForwarding` before any command runs; public so tests can
/// enable it in the test process.
pub fn adoptOrphans() bool {
    if (is_linux) {
        if (orphans_adopted.load(.acquire)) return true;
        if (openRaw("/proc/thread-self/children", .{ .CLOEXEC = true })) |fd| {
            _ = linux.close(fd);
            children_files.store(true, .release);
        }
        var inherited: [1]linux.pid_t = undefined;
        if (listChildren(&inherited) != 0) return false;
        const rc = linux.prctl(@backingInt(linux.PR.SET_CHILD_SUBREAPER), 1, 0, 0, 0);
        if (linux.errno(rc) != .SUCCESS) return false;
        orphans_adopted.store(true, .release);
        return true;
    } else {
        return false;
    }
}

fn beginCommand(io: Io) void {
    activity_lock.lockUncancelable(io);
    defer activity_lock.unlock(io);
    commands_running += 1;
}

fn endCommand(io: Io) void {
    activity_lock.lockUncancelable(io);
    defer activity_lock.unlock(io);
    commands_running -= 1;
    if (is_linux and commands_running == 0 and orphans_adopted.load(.acquire)) endEscapedDescendants(io);
}

/// Most children handled per listing; more are handled by the next round.
const max_listed_children = 256;

/// End every child of zentinel: at this point (no command running) each one is
/// a descendant that escaped its command's process group. SIGTERM to it and to
/// the group it leads, `term_grace_ms`, then SIGKILL; a few rounds, because
/// ending one re-parents its own children to zentinel.
fn endEscapedDescendants(io: Io) void {
    var pids: [max_listed_children]linux.pid_t = undefined;
    for (0..4) |_| {
        reapChildren();
        const n = listChildren(&pids);
        if (n == 0) return;
        for (pids[0..n]) |pid| signalTree(pid, .TERM);
        if (waitChildrenGone(io, term_grace_ms)) continue;
        const left = listChildren(&pids);
        for (pids[0..left]) |pid| signalTree(pid, .KILL);
        _ = waitChildrenGone(io, kill_settle_ms);
    }
}

/// Signal a process and, if it leads one, its process group. A group whose id
/// is `pid` can only have been created by that process: the kernel does not
/// reuse a pid while a group of that id exists.
fn signalTree(pid: linux.pid_t, sig: posix.SIG) void {
    sendSignal(pid, sig);
    sendSignal(-pid, sig);
}

fn signalChildren(sig: posix.SIG) void {
    var pids: [max_listed_children]linux.pid_t = undefined;
    const n = listChildren(&pids);
    for (pids[0..n]) |pid| signalTree(pid, sig);
}

/// Reap every exited child without blocking. Only when no command is running.
fn reapChildren() void {
    while (true) {
        var status: i32 = undefined;
        const rc = linux.waitpid(-1, &status, linux.W.NOHANG);
        switch (linux.errno(rc)) {
            .SUCCESS => if (rc == 0) return,
            .INTR => continue,
            else => return,
        }
    }
}

fn waitChildrenGone(io: Io, max_ms: i64) bool {
    var pids: [max_listed_children]linux.pid_t = undefined;
    const give_up = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromMilliseconds(max_ms), .clock = .awake });
    while (true) {
        reapChildren();
        if (listChildren(&pids) == 0) return true;
        if (give_up.durationFromNow(io).raw.nanoseconds <= 0) return false;
        Io.sleep(io, .fromMilliseconds(10), .awake) catch {};
    }
}

/// zentinel's children (live or exited but not yet reaped), as listed by the
/// kernel in `/proc/self/task/<tid>/children`, or, where the kernel does not
/// provide those files, found by their parent pid in `/proc/<pid>/stat`.
fn listChildren(out: []linux.pid_t) usize {
    if (!children_files.load(.acquire)) return listChildrenByStat(out);
    const tasks = openRaw("/proc/self/task", .{ .DIRECTORY = true, .CLOEXEC = true }) orelse return 0;
    defer _ = linux.close(tasks);
    var n: usize = 0;
    var dents: [2048]u8 align(8) = undefined;
    while (true) {
        const len = linux.getdents64(tasks, &dents, dents.len);
        if (linux.errno(len) != .SUCCESS or len == 0) break;
        var off: usize = 0;
        while (off < len) {
            const entry: *align(1) const linux.dirent64 = @ptrCast(&dents[off]);
            off += entry.reclen;
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.name)), 0);
            const tid = std.fmt.parseInt(linux.pid_t, name, 10) catch continue;
            var path_buf: [64]u8 = undefined;
            const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/self/task/{d}/children", .{tid}, 0) catch continue;
            // A thread that ended since the listing has no children left.
            n = appendPidsFrom(path, out, n) orelse continue;
        }
    }
    return n;
}

/// Append the space-separated pids in file `path` to `out[n..]`. Null when the
/// file cannot be opened.
fn appendPidsFrom(path: [*:0]const u8, out: []linux.pid_t, n_in: usize) ?usize {
    const fd = openRaw(path, .{ .CLOEXEC = true }) orelse return null;
    defer _ = linux.close(fd);
    var buf: [4096]u8 = undefined;
    var used: usize = 0;
    while (used < buf.len) {
        const got = linux.read(fd, buf[used..].ptr, buf.len - used);
        if (linux.errno(got) != .SUCCESS or got == 0) break;
        used += got;
    }
    var n = n_in;
    var words = std.mem.tokenizeScalar(u8, buf[0..used], ' ');
    while (words.next()) |word| {
        if (n == out.len) break;
        out[n] = std.fmt.parseInt(linux.pid_t, std.mem.trim(u8, word, "\n"), 10) catch continue;
        n += 1;
    }
    return n;
}

fn listChildrenByStat(out: []linux.pid_t) usize {
    const proc = openRaw("/proc", .{ .DIRECTORY = true, .CLOEXEC = true }) orelse return 0;
    defer _ = linux.close(proc);
    const self = linux.getpid();
    var n: usize = 0;
    var dents: [4096]u8 align(8) = undefined;
    while (n < out.len) {
        const len = linux.getdents64(proc, &dents, dents.len);
        if (linux.errno(len) != .SUCCESS or len == 0) break;
        var off: usize = 0;
        while (off < len and n < out.len) {
            const entry: *align(1) const linux.dirent64 = @ptrCast(&dents[off]);
            off += entry.reclen;
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.name)), 0);
            const pid = std.fmt.parseInt(linux.pid_t, name, 10) catch continue;
            if (parentOf(pid) == self) {
                out[n] = pid;
                n += 1;
            }
        }
    }
    return n;
}

/// The parent pid in `/proc/<pid>/stat` (`pid (comm) state ppid ...`; `comm`
/// may itself hold spaces and parentheses, so read from the last `)`).
fn parentOf(pid: linux.pid_t) ?linux.pid_t {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/stat", .{pid}, 0) catch return null;
    const fd = openRaw(path, .{ .CLOEXEC = true }) orelse return null;
    defer _ = linux.close(fd);
    var buf: [512]u8 = undefined;
    const got = linux.read(fd, &buf, buf.len);
    if (linux.errno(got) != .SUCCESS) return null;
    const text = buf[0..got];
    const close_paren = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, text[close_paren + 1 ..], ' ');
    _ = fields.next() orelse return null; // state
    return std.fmt.parseInt(linux.pid_t, fields.next() orelse return null, 10) catch null;
}

fn openRaw(path: [*:0]const u8, flags: linux.O) ?linux.fd_t {
    const rc = linux.openat(linux.AT.FDCWD, path, flags, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    return @intCast(rc);
}

// --- Job Objects (Windows) ------------------------------------------------------

const win32 = struct {
    const HANDLE = windows.HANDLE;
    const BOOL = windows.BOOL;
    const DWORD = windows.DWORD;

    const INFINITE: DWORD = 0xFFFFFFFF;
    const WAIT_OBJECT_0: DWORD = 0;
    const WAIT_TIMEOUT: DWORD = 0x102;
    const JobObjectExtendedLimitInformation: c_int = 9;
    const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: DWORD = 0x2000;

    const JOBOBJECT_BASIC_LIMIT_INFORMATION = extern struct {
        PerProcessUserTimeLimit: i64 = 0,
        PerJobUserTimeLimit: i64 = 0,
        LimitFlags: DWORD = 0,
        MinimumWorkingSetSize: usize = 0,
        MaximumWorkingSetSize: usize = 0,
        ActiveProcessLimit: DWORD = 0,
        Affinity: usize = 0,
        PriorityClass: DWORD = 0,
        SchedulingClass: DWORD = 0,
    };

    const IO_COUNTERS = extern struct {
        ReadOperationCount: u64 = 0,
        WriteOperationCount: u64 = 0,
        OtherOperationCount: u64 = 0,
        ReadTransferCount: u64 = 0,
        WriteTransferCount: u64 = 0,
        OtherTransferCount: u64 = 0,
    };

    const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
        BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION = .{},
        IoInfo: IO_COUNTERS = .{},
        ProcessMemoryLimit: usize = 0,
        JobMemoryLimit: usize = 0,
        PeakProcessMemoryUsed: usize = 0,
        PeakJobMemoryUsed: usize = 0,
    };

    extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
    extern "kernel32" fn SetInformationJobObject(job: HANDLE, class: c_int, info: *anyopaque, len: DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn AssignProcessToJobObject(job: HANDLE, process: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn TerminateJobObject(job: HANDLE, exit_code: c_uint) callconv(.winapi) BOOL;
    extern "kernel32" fn TerminateProcess(process: HANDLE, exit_code: c_uint) callconv(.winapi) BOOL;
    extern "kernel32" fn ResumeThread(thread: HANDLE) callconv(.winapi) DWORD;
    extern "kernel32" fn WaitForSingleObject(handle: HANDLE, milliseconds: DWORD) callconv(.winapi) DWORD;
    extern "kernel32" fn GetExitCodeProcess(process: HANDLE, exit_code: *DWORD) callconv(.winapi) BOOL;
};

/// A Job Object holding a command's process and, by inheritance, every process
/// it starts. Closing the last handle to it kills them all
/// (KILL_ON_JOB_CLOSE), so even zentinel's own death ends the tree.
const Job = struct {
    handle: win32.HANDLE,

    /// A job with `process` assigned to it, or null when the system refuses one
    /// (a job zentinel runs in that forbids nested jobs). Then teardown reaches
    /// the direct child only.
    fn adopt(process: win32.HANDLE) ?Job {
        const handle = win32.CreateJobObjectW(null, null) orelse return null;
        var limits: win32.JOBOBJECT_EXTENDED_LIMIT_INFORMATION = .{};
        limits.BasicLimitInformation.LimitFlags = win32.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
        if (!win32.SetInformationJobObject(handle, win32.JobObjectExtendedLimitInformation, &limits, @sizeOf(@TypeOf(limits))).toBool() or
            !win32.AssignProcessToJobObject(handle, process).toBool())
        {
            windows.CloseHandle(handle);
            return null;
        }
        return .{ .handle = handle };
    }
};

/// The exit status of an ended Windows process as a `Child.Term`. Statuses of
/// 0xC0000000 and above are NTSTATUS error codes: the process died of an
/// exception (access violation, stack overflow, a fail-fast abort), which is
/// the counterpart of a POSIX signal and is reported as `.unknown`. The
/// standard library truncates them to their low byte, so 0xC0000005 read as
/// a plain exit code 5. Other codes above 255 keep a non-zero exit code.
fn windowsTerm(process: win32.HANDLE) Child.Term {
    var code: win32.DWORD = undefined;
    if (!win32.GetExitCodeProcess(process, &code).toBool()) return .{ .unknown = 0 };
    if (code <= 255) return .{ .exited = @intCast(code) };
    if (code >= 0xC0000000) return .{ .unknown = code };
    return .{ .exited = 255 };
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

/// While output is being collected, how often to check whether the direct child
/// has already exited although something still holds its pipes open.
const exit_poll_interval_ms = 100;

/// After the direct child has exited with its pipes still held open by a
/// descendant: how long to keep reading what is already in flight, even when
/// the descendant keeps writing.
pub const exit_drain_grace_ms = 200;

/// The spawned child plus what `run` needs to tear it down exactly once.
const Running = struct {
    child: *Child,
    /// The child's pid, captured at spawn because releasing the child clears
    /// `child.id`. Also its process-group id (POSIX).
    pid: if (is_windows) void else posix.pid_t,
    /// Its process group, when it leads one (POSIX; always null on Windows).
    /// The registry's type: `pid_t` is `i32` on every POSIX target.
    group: ?i32,
    /// The Job Object holding it and its descendants (Windows).
    job: if (is_windows) ?Job else void,
    /// Set once the direct child has ended (and, on POSIX, been reaped).
    term: ?Child.Term = null,

    /// Non-blocking. True once the direct child has terminated; on POSIX it has
    /// then been reaped and its pid must not be signalled again.
    fn pollExit(r: *Running) bool {
        if (r.term != null) return true;
        if (is_windows) {
            const handle = r.child.id orelse return false;
            return switch (win32.WaitForSingleObject(handle, 0)) {
                win32.WAIT_OBJECT_0 => blk: {
                    r.term = windowsTerm(handle);
                    break :blk true;
                },
                win32.WAIT_TIMEOUT => false,
                // WAIT_FAILED: the handle cannot be waited on. Report that
                // rather than polling until the deadline.
                else => blk: {
                    r.term = .{ .unknown = 0 };
                    break :blk true;
                },
            };
        } else if (!process_groups_supported) {
            return false;
        } else {
            return r.pollExitPosix();
        }
    }

    fn pollExitPosix(r: *Running) bool {
        var status: if (builtin.link_libc) c_int else i32 = undefined;
        while (true) {
            const rc = posix.system.waitpid(r.pid, &status, posix.W.NOHANG);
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
        if (is_windows) {
            const handle = r.child.id.?;
            while (true) {
                if (r.pollExit()) return true;
                if (expired(io, deadline)) return false;
                // A bounded wait on the process handle, not `Child.wait`.
                _ = win32.WaitForSingleObject(handle, millisUntil(io, deadline));
            }
        } else if (!process_groups_supported) {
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

    /// Reap what has exited and report whether the process group is empty.
    fn groupGone(r: *Running, gid: posix.pid_t) bool {
        _ = r.pollExit();
        reapGroup(gid, r);
        return !groupExists(gid);
    }

    /// Wait up to `max_ms` for the group to be empty.
    fn awaitGroupGone(r: *Running, io: Io, gid: posix.pid_t, max_ms: i64) bool {
        const give_up = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromMilliseconds(max_ms), .clock = .awake });
        var pause_ms: i64 = 1;
        while (true) {
            if (r.groupGone(gid)) return true;
            if (give_up.durationFromNow(io).raw.nanoseconds <= 0) return false;
            Io.sleep(io, .fromMilliseconds(pause_ms), .awake) catch {};
            pause_ms = @min(pause_ms * 2, 20);
        }
    }

    /// Terminate the child and every descendant it left behind, then release it.
    ///
    /// POSIX: the GROUP is signalled, not just the direct child, so that
    /// descendants which have outlived it (an orphaned build runner, a wedged
    /// test binary) are covered; the group id stays valid after the leader is
    /// reaped. SIGTERM first and SIGKILL after `term_grace_ms`, so a command
    /// that cleans up on SIGTERM can. On the success path the group is usually
    /// already empty and nothing is sent. The direct child is reaped here, never
    /// through `Child.wait`/`Child.kill`: their wait treats a pid that is
    /// already reaped as a bug, and the group wait may reap it first.
    fn teardown(r: *Running, io: Io) void {
        if (is_windows) {
            r.teardownWindows(io);
        } else if (!process_groups_supported) {
            r.child.kill(io);
        } else {
            r.teardownPosix(io);
        }
    }

    fn teardownPosix(r: *Running, io: Io) void {
        if (r.group) |gid| {
            if (!r.groupGone(gid)) {
                sendSignal(-gid, .TERM);
                if (r.term == null) sendSignal(r.pid, .TERM);
                if (!r.awaitGroupGone(io, gid, term_grace_ms)) {
                    sendSignal(-gid, .KILL);
                    if (r.term == null) sendSignal(r.pid, .KILL);
                    _ = r.awaitGroupGone(io, gid, kill_settle_ms);
                }
            }
        }
        if (r.term == null) {
            // Not in its group any more, or not reaped yet: end it directly.
            sendSignal(r.pid, .KILL);
            const give_up = Io.Clock.Timestamp.fromNow(io, .{ .raw = .fromMilliseconds(kill_wait_max_ms), .clock = .awake });
            while (!r.pollExit() and give_up.durationFromNow(io).raw.nanoseconds > 0) {
                Io.sleep(io, .fromMilliseconds(5), .awake) catch {};
            }
        }
        // Only the pipe ends are left to release.
        if (r.child.stdout) |file| file.close(io);
        if (r.child.stderr) |file| file.close(io);
        r.child.stdout = null;
        r.child.stderr = null;
        r.child.id = null;
    }

    /// Windows: end every process in the job (the direct child, or with no job
    /// the direct child alone), wait for the direct child, then release it.
    fn teardownWindows(r: *Running, io: Io) void {
        const handle = r.child.id orelse return;
        if (r.job) |job| {
            _ = win32.TerminateJobObject(job.handle, 1);
        } else if (r.term == null) {
            _ = win32.TerminateProcess(handle, 1);
        }
        const ended = r.term != null or win32.WaitForSingleObject(handle, kill_wait_max_ms) == win32.WAIT_OBJECT_0;
        if (ended) {
            // The process has ended, so this returns at once; it closes the
            // process, thread and pipe handles. Its exit code is not used: it
            // truncates exception statuses (see `windowsTerm`).
            _ = r.child.wait(io) catch {};
        } else {
            windows.CloseHandle(handle);
            windows.CloseHandle(r.child.thread_handle);
            if (r.child.stdout) |file| file.close(io);
            if (r.child.stderr) |file| file.close(io);
            r.child.stdout = null;
            r.child.stderr = null;
            r.child.id = null;
        }
        if (r.job) |job| windows.CloseHandle(job.handle);
        r.job = null;
    }
};

/// Milliseconds until `deadline`, for a Windows wait (INFINITE for none).
fn millisUntil(io: Io, deadline: Io.Timeout) u32 {
    return switch (deadline) {
        .none => 0xFFFFFFFF,
        .deadline => |at| blk: {
            const ms = @divTrunc(at.durationFromNow(io).raw.nanoseconds, std.time.ns_per_ms);
            break :blk @intCast(std.math.clamp(ms, 0, 0xFFFFFFFE));
        },
        .duration => unreachable, // resolved by `toDeadline` before use
    };
}

const Collected = enum {
    /// Both pipes reached their end.
    end_of_stream,
    /// The direct child exited while a descendant kept the pipes open.
    child_exited,
    /// The deadline passed first.
    deadline,
};

/// Read both pipes into `out`/`err` until they end, the direct child is found to
/// have exited (then for `exit_drain_grace_ms` more), or `deadline` passes. The
/// `MultiReader` and its pending reads are gone when this returns, so the pipe
/// ends can be closed afterwards.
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
    // When to next check for the direct child's exit while reads keep
    // succeeding.
    var next_exit_poll = wakeBy(io, .none, exit_poll_interval_ms);

    while (true) {
        const wake = drain_until orelse wakeBy(io, deadline, exit_poll_interval_ms);
        if (multi_reader.fill(@max(reserve_amount, 1), wake)) |_| {
            try out.take(gpa, stdout_reader);
            try err.take(gpa, stderr_reader);
            // A stream that always has data ready never lets `fill` report a
            // timeout, so the clock is also checked after every successful read.
            if (drain_until) |until| {
                if (expired(io, until)) return .child_exited;
            } else if (expired(io, deadline)) {
                return .deadline;
            } else if (expired(io, next_exit_poll)) {
                // For the same reason the direct child's exit is checked here
                // too: a descendant that keeps writing to the inherited pipes
                // would otherwise hold the command open until its deadline.
                if (running.pollExit()) {
                    drain_until = wakeBy(io, deadline, exit_drain_grace_ms);
                } else {
                    next_exit_poll = wakeBy(io, .none, exit_poll_interval_ms);
                }
            }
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
/// closed its pipes, teardown reaches the whole process group (the Job Object on
/// Windows), the group is registered for interrupt forwarding while it runs, and
/// neither a timeout nor oversized output loses the result (see `RunResult`).
/// Once zentinel has been interrupted no command is started, and the result of
/// one that was running is not returned: it may only show the interrupt.
/// Caller owns `stdout`/`stderr` on success.
pub fn run(gpa: Allocator, io: Io, options: RunOptions) RunError!RunResult {
    // Counted from before the spawn to after the teardown, so descendants that
    // escaped earlier commands are only ended while none is running.
    beginCommand(io);
    defer endCommand(io);

    parkIfInterrupted();
    const result = runCommand(gpa, io, options);
    parkIfInterrupted();
    return result;
}

fn runCommand(gpa: Allocator, io: Io, options: RunOptions) RunError!RunResult {
    var child = try std.process.spawn(io, .{
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = options.environ_map,

        // Make the child a process-group leader so its whole tree can be
        // signalled by group id. `0` means "new group whose id is the child pid".
        .pgid = if (process_groups_supported) 0 else null,
        // On Windows the child is put in its Job Object before it runs a single
        // instruction, so nothing it starts can escape the job.
        .start_suspended = is_windows,

        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });

    var running: Running = .{
        .child = &child,
        .pid = if (is_windows) {} else child.id.?,
        .group = if (process_groups_supported) child.id.? else null,
        .job = if (is_windows) Job.adopt(child.id.?) else {},
    };
    if (is_windows) {
        if (win32.ResumeThread(child.thread_handle) == 0xFFFFFFFF) {
            running.teardown(io);
            return error.Unexpected;
        }
    }
    // Registered for interrupt forwarding until it is torn down. Deferred in this
    // order, untrack runs AFTER teardown: an interrupt arriving mid-teardown
    // still finds the group.
    const slot: ?usize = if (running.group) |gid| track(gid) else null;
    defer untrack(slot);
    defer running.teardown(io);
    // The handler sets `interrupted` and then signals every recorded group, so
    // an interrupt that arrived between the check in `run` and `track` missed
    // this one. Ask it to end here; the handler is waiting for it by now.
    if (process_groups_supported and interrupted.load(.seq_cst)) sendSignal(-running.pid, .TERM);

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
