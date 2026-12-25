// Layer: deterministic_core
//
// Bounded worker pool for parallel mutant execution (docs/PERFORMANCE_STRATEGY.md).
// The pool maps work-item indices [0, count)
// to results by INDEX, never by completion order, so the worker count changes
// only concurrency and never which result belongs to which item. The run command
// sorts the report into canonical order afterward, so serial and parallel runs
// produce equivalent reports except for normalized durations. jobs == 1 runs
// inline with no threads -- the conservative default. Per-unit workspace paths
// are content-addressed so concurrent workers never share a writable workspace,
// local .zig-cache, or zig-out directory. Pure scheduling: process execution and
// filesystem I/O are performed by the injected task, not by this module.
const std = @import("std");
const config = @import("config.zig");

/// Hard upper bound on concurrent workers, independent of any configured value,
/// so an over-large `--jobs` / `run.jobs` can never spawn unbounded threads.
pub const max_jobs: usize = 64;

/// A lock-guarded allocator wrapper. The parallel mutant phase (`run` with
/// `--jobs > 1`) has multiple worker threads allocate through one underlying
/// allocator -- in production that is the process arena (`std.heap.ArenaAllocator`),
/// which is NOT thread-safe. Serializing every allocator call makes concurrent
/// allocation sound. Subprocess execution (zig build/test) dominates wall time,
/// so the guard is not a contention bottleneck.
///
/// The guard is an atomic test-and-set spinlock rather than a mutex: Zig 0.16
/// removed `std.heap.ThreadSafeAllocator` (still absent in 0.17), and `std.Io.Mutex.lock` needs an `Io`
/// handle the allocator vtable cannot reach. Critical sections are a single arena
/// bump, so spinning is appropriate.
pub const LockedAllocator = struct {
    child: std.mem.Allocator,
    locked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Count of critical sections entered (one per guarded vtable call). Purely
    /// observational: it lets a test assert the guard actually ran, so silently
    /// deleting the lock (and reintroducing the data race) trips the assertion.
    acquisitions: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn allocator(self: *LockedAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    fn lock(self: *LockedAllocator) void {
        while (self.locked.swap(true, .acquire)) std.atomic.spinLoopHint();
        _ = self.acquisitions.fetchAdd(1, .monotonic);
    }
    fn unlock(self: *LockedAllocator) void {
        self.locked.store(false, .release);
    }

    const vtable = std.mem.Allocator.VTable{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        return self.child.rawAlloc(len, alignment, ret_addr);
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *LockedAllocator = @ptrCast(@alignCast(ctx));
        self.lock();
        defer self.unlock();
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

/// A unit of work: process item `index`, optionally using worker lane `slot`
/// (in [0, jobs)) for per-worker scratch. The task writes its own result through
/// the shared `ctx`; the pool never interprets the result.
pub const Task = *const fn (ctx: *anyopaque, index: usize, slot: usize) void;

/// Clamp a requested worker count to `[1, min(count, max_jobs)]`. A zero-work or
/// non-positive request collapses to a single inline worker (conservative).
pub fn effectiveJobs(requested: usize, count: usize) usize {
    if (count == 0) return 1;
    const capped = @min(requested, max_jobs);
    return @max(@as(usize, 1), @min(capped, count));
}

const Shared = struct {
    next: std.atomic.Value(usize),
    count: usize,
    ctx: *anyopaque,
    task: Task,
};

/// Pull item indices off the shared counter until exhausted. Each index is
/// claimed by exactly one worker via an atomic fetch-add, so no item is run
/// twice or skipped regardless of how many workers participate.
fn drain(shared: *Shared, slot: usize) void {
    while (true) {
        const index = shared.next.fetchAdd(1, .seq_cst);
        if (index >= shared.count) return;
        shared.task(shared.ctx, index, slot);
    }
}

/// Run `count` tasks across at most `jobs` workers (after clamping). Each index
/// is processed exactly once and `run` returns only after every task completes,
/// so the caller's result buffer is fully populated. Deterministic in output:
/// the index->result mapping is independent of worker count and scheduling.
pub fn run(jobs: usize, count: usize, ctx: *anyopaque, task: Task) void {
    const workers = effectiveJobs(jobs, count);
    if (workers <= 1 or count <= 1) {
        var i: usize = 0;
        while (i < count) : (i += 1) task(ctx, i, 0);
        return;
    }

    var shared = Shared{
        .next = std.atomic.Value(usize).init(0),
        .count = count,
        .ctx = ctx,
        .task = task,
    };

    var threads: [max_jobs]std.Thread = undefined;
    var spawned: usize = 0;
    var slot: usize = 1;
    while (slot < workers) : (slot += 1) {
        // A spawn failure degrades to fewer workers; correctness is preserved
        // because the calling thread (lane 0) still drains every remaining item.
        threads[spawned] = std.Thread.spawn(.{}, drain, .{ &shared, slot }) catch break;
        spawned += 1;
    }

    drain(&shared, 0);

    var j: usize = 0;
    while (j < spawned) : (j += 1) threads[j].join();
}

/// The parent of every run's workspace container. Every run's
/// `workspaceRunBase` is a direct child, beside the lock file that marks it live
/// (`runLockPath`).
pub const workspaces_parent = ".zig-cache/zentinel/workspaces";

/// The per-run workspace container holding every per-mutant workspace for one
/// run: `.zig-cache/zentinel/workspaces/{run_id}`. setupWorkspace materializes it
/// (via createDirPath of a nested `workspaceRoot`), but the per-mutant cleanup
/// only removes the content-addressed leaf, so the caller must deleteTree this
/// base after the run or it leaks one stale `run_<x>` dir per invocation.
/// Every `workspaceRoot` for the run is nested under it, so a single deleteTree
/// reclaims all leaves.
pub fn workspaceRunBase(arena: std.mem.Allocator, run_id: []const u8) std.mem.Allocator.Error![]const u8 {
    return arena.print("{s}/{s}", .{ workspaces_parent, run_id });
}

/// The lock file of run `run_id`'s container in `parent`: `{parent}/{run_id}.lock`,
/// BESIDE the container rather than inside it, so it exists (and is held) before
/// the container does. A container is never visible without its lock already
/// held, which is what lets another run's sweep treat "lock can be taken" as
/// "owner is gone".
pub fn runLockPath(arena: std.mem.Allocator, parent: []const u8, run_id: []const u8) std.mem.Allocator.Error![]const u8 {
    return arena.print("{s}/{s}.lock", .{ parent, run_id });
}

/// One run's workspace container, held for the run's whole life through an
/// exclusive OS file lock (`flock` on POSIX, `LockFileEx` on Windows) on
/// `runLockPath`. The operating system releases the lock when the process ends
/// in any way, a crash or SIGKILL included, so "the lock can be taken" means
/// exactly "no live run owns this container". `sweepStaleRunContainers` relies
/// on that to remove only abandoned containers, never a sibling run's live one.
/// `run` keeps its containers in `workspaces_parent`, `doctest` in
/// `doctest/workspace.zig`'s `root`.
pub const RunContainer = struct {
    /// `<parent>/<run_id>`, project-relative.
    rel: []const u8,
    /// `runLockPath(parent, run_id)`, project-relative.
    lock_rel: []const u8,
    /// The held lock, or null where the filesystem does not support file locks.
    /// Without a lock the container is still created and removed as usual;
    /// another run's sweep then cannot tell it is live and leaves it alone.
    lock: ?std.Io.File,

    /// Create and lock run `run_id`'s container in `parent`: first the lock file (taken
    /// exclusively), then the container directory, so no other run can see the
    /// directory before it is locked. Refuses a workspace parent reached through
    /// a symlink (`config.pathEscapesRoot`), like every workspace path.
    pub fn acquire(io: std.Io, arena: std.mem.Allocator, root_dir: std.Io.Dir, parent: []const u8, run_id: []const u8) !RunContainer {
        if (config.pathEscapesRoot(io, root_dir, parent)) return error.WorkspaceCreateFailed;
        try root_dir.createDirPath(io, parent);
        const rel = try arena.print("{s}/{s}", .{ parent, run_id });
        const lock_rel = try runLockPath(arena, parent, run_id);
        if (config.pathEscapesRoot(io, root_dir, lock_rel)) return error.WorkspaceCreateFailed;
        const lock: ?std.Io.File = root_dir.createFile(io, lock_rel, .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |err| switch (err) {
            error.FileLocksUnsupported => blk: {
                // Keep the file so the container is not mistaken for one left
                // by an older zentinel; nothing holds it.
                const plain = try root_dir.createFile(io, lock_rel, .{ .truncate = false });
                plain.close(io);
                break :blk null;
            },
            else => |e| return e,
        };
        errdefer if (lock) |held| {
            root_dir.deleteFile(io, lock_rel) catch {};
            held.close(io);
        };
        try root_dir.createDirPath(io, rel);
        return .{ .rel = rel, .lock_rel = lock_rel, .lock = lock };
    }

    /// Remove the container and its lock file. The container is deleted while
    /// the lock is still held, so no other run's sweep can race the removal;
    /// only then is the lock released and its file removed. Returns false when
    /// the container could not be removed (the caller counts a cleanup
    /// failure); a later run's sweep reclaims it once the lock is gone.
    pub fn release(self: *RunContainer, io: std.Io, root_dir: std.Io.Dir) bool {
        var removed = true;
        root_dir.deleteTree(io, self.rel) catch {
            removed = false;
        };
        if (self.lock) |held| {
            held.close(io);
            self.lock = null;
        }
        // Another run's sweep may have taken the released lock and removed the
        // file first; either way it is gone.
        root_dir.deleteFile(io, self.lock_rel) catch {};
        return removed;
    }
};

/// Best-effort sweep of abandoned run containers in `parent_rel`, the
/// directories whose name starts with `prefix` (`run_`, `doctest_run_`): those
/// left by a run that was interrupted (SIGINT, a crash, SIGKILL) before it
/// removed its own container, which otherwise accumulate one full-tree copy
/// each. A container is removed only when its owner is gone:
///
/// - its lock file can be locked: the owning process has ended (the OS dropped
///   its lock), so the container and the lock file are removed, while holding
///   the lock;
/// - it has no lock file at all: it was left by a zentinel that predates the
///   lock, or its owner already released the lock after a failed cleanup.
///
/// A container whose lock is held by another process (a run in progress in the
/// same project, from another shell or CI job) is never touched, and neither is
/// one whose lock state cannot be determined (an unsupported or failing lock
/// call): leaking an abandoned copy is harmless, deleting a live one turns its
/// survivors into false kills. `current_run_id` is skipped. Every step is
/// catch-ignored, so a sweep failure never affects the run; only `prefix*`
/// directories are considered, so unrelated entries stay intact.
///
/// Deleting is all the sweep does, so it never follows a symlink: when any
/// component of the workspace parent is a symlink (a `.zig-cache` linked to a
/// shared cache outside the project), nothing is swept -- the entries
/// there belong to whatever the link points at, not to this project.
pub fn sweepStaleRunContainers(io: std.Io, gpa: std.mem.Allocator, root_dir: std.Io.Dir, parent_rel: []const u8, prefix: []const u8, current_run_id: []const u8) void {
    if (config.pathEscapesRoot(io, root_dir, parent_rel)) return;
    var parent = root_dir.openDir(io, parent_rel, .{ .iterate = true }) catch return;
    defer parent.close(io);

    // Collect the candidates first: deleting while iterating would invalidate
    // the iterator's buffer.
    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |name| gpa.free(name);
        names.deinit(gpa);
    }
    var it = parent.iterate();
    while (it.next(io) catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, prefix)) continue;
        if (std.mem.eql(u8, entry.name, current_run_id)) continue;
        const kind = if (entry.kind == .unknown)
            (parent.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue).kind
        else
            entry.kind;
        if (kind != .directory) continue;
        const name = gpa.dupe(u8, entry.name) catch return;
        names.append(gpa, name) catch {
            gpa.free(name);
            return;
        };
    }

    var lock_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    for (names.items) |name| {
        const lock_name = std.fmt.bufPrint(&lock_buf, "{s}.lock", .{name}) catch continue;
        const lock = parent.openFile(io, lock_name, .{ .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
            // No lock file: nobody can own this container.
            error.FileNotFound => {
                parent.deleteTree(io, name) catch {};
                continue;
            },
            // Held by a live run (WouldBlock), or undeterminable: leave it.
            else => continue,
        };
        // The container goes while the lock is held; the lock file after it is
        // closed (Windows cannot delete a file that is still open).
        parent.deleteTree(io, name) catch {};
        lock.close(io);
        parent.deleteFile(io, lock_name) catch {};
    }
}

/// Dedicated, content-addressed writable workspace root for one mutant run,
/// isolated by run id and mutant id so two concurrent workers never share a
/// directory. The developer working tree is never mutated in place. Built as
/// `{workspaceRunBase}/{mutant_id}` so the run-base deleteTree reclaims it.
pub fn workspaceRoot(arena: std.mem.Allocator, run_id: []const u8, mutant_id: []const u8) std.mem.Allocator.Error![]const u8 {
    const base = try workspaceRunBase(arena, run_id);
    return arena.print("{s}/{s}", .{ base, mutant_id });
}

/// Relative target for the link `{workspaceRunBase}/{name}` that stands in for the
/// project's sibling `../{name}`: one `..` per run-base segment climbs back to the
/// project root, one more reaches its parent. Relative, so a checkout can move.
pub fn siblingLinkTarget(arena: std.mem.Allocator, name: []const u8) std.mem.Allocator.Error![]const u8 {
    const base = try workspaceRunBase(arena, "run");
    const depth = std.mem.count(u8, base, "/") + 1;
    var out: std.ArrayList(u8) = .empty;
    for (0..depth + 1) |_| try out.appendSlice(arena, "../");
    try out.appendSlice(arena, name);
    return out.toOwnedSlice(arena);
}

/// The local Zig build cache for a workspace root, nested inside the root so a
/// worker's `zig build` / `zig test` cache cannot collide with another worker's.
/// Wired into the runner: `runner.minimalEnviron` sets `ZIG_LOCAL_CACHE_DIR =
/// cacheDirIn(".")` (cwd-relative), so each spawned command's cwd (= its per-mutant
/// workspace) owns its `.zig-cache` independent of host env -- this is what makes
/// the per-worker local-cache isolation contract true rather than aspirational.
pub fn cacheDirIn(arena: std.mem.Allocator, root: []const u8) std.mem.Allocator.Error![]const u8 {
    return arena.print("{s}/.zig-cache", .{root});
}

/// The local Zig output directory for a workspace root, nested inside the root so a
/// worker's `zig-out` cannot collide with another worker's. Unlike the local cache,
/// `zig-out` needs no env override: Zig defaults the install prefix to
/// build-root/`zig-out` (cwd-relative), and each command's cwd is its own workspace,
/// so output isolation is inherent. This builder is the canonical path used by tests
/// and tools asserting that invariant.
pub fn outDirIn(arena: std.mem.Allocator, root: []const u8) std.mem.Allocator.Error![]const u8 {
    return arena.print("{s}/zig-out", .{root});
}

/// Directories whose entire subtree is excluded from a per-mutant workspace copy:
/// the zentinel-controlled build cache, the build-output dir, and the VCS dir.
/// Matched by exact path SEGMENT (a sibling like `zig-outputs/` is NOT excluded).
const excluded_descent_dirs = [_][]const u8{ ".zig-cache", "zig-out", ".git" };

fn isExcludedDescentDir(basename: []const u8) bool {
    for (excluded_descent_dirs) |name| {
        if (std.mem.eql(u8, basename, name)) return true;
    }
    return false;
}

/// Whether a project-relative `path` is excluded from the workspace copy because
/// its FIRST path segment is a cache / build-output / VCS dir. Segment-based (not
/// a raw byte prefix), so a sibling like `zig-outputs/foo.zig` (first segment
/// `zig-outputs`, not `zig-out`) or `.github/workflows/x.zig` is NOT excluded --
/// the prior `startsWith` check wrongly dropped such discovered sources, which
/// then failed the patched write and misclassified the mutant `invalid`.
pub fn excludedCopyPath(path: []const u8) bool {
    const first = path[0 .. std.mem.findScalar(u8, path, '/') orelse path.len];
    return isExcludedDescentDir(first);
}

/// Why a project entry is absent from a workspace copy.
pub const SkipReason = enum {
    /// A `.zig-cache`, `zig-out` or `.git` directory (at any depth).
    excluded_directory,
    /// A symlink with an absolute target: in a copy it would still point at the
    /// original location, which for a target inside the project is the
    /// developer's working tree rather than the copy.
    absolute_symlink,
    /// A relative symlink whose target lies outside the project root: from the
    /// copy's location it would resolve somewhere else.
    escaping_symlink,
    /// Neither a regular file, a directory nor a symlink (socket, FIFO, device).
    special_file,
    /// A file or directory this process may not read (not a discovered
    /// source, whose unreadability fails the run instead).
    unreadable,

    pub fn describe(reason: SkipReason) []const u8 {
        return switch (reason) {
            .excluded_directory => "cache, build-output or VCS directory",
            .absolute_symlink => "symlink with an absolute target",
            .escaping_symlink => "symlink to a path outside the project root",
            .special_file => "not a regular file",
            .unreadable => "not readable",
        };
    }
};

/// What a workspace copy left out, recorded so a failure that only happens in
/// the copy can be explained. Bounded: at most `max_recorded` paths are kept,
/// `total` counts all of them.
pub const CopySkips = struct {
    pub const max_recorded = 12;
    pub const Entry = struct { path: []const u8, reason: SkipReason };

    entries: std.ArrayList(Entry) = .empty,
    total: usize = 0,

    fn note(skips: *CopySkips, gpa: std.mem.Allocator, path: []const u8, reason: SkipReason) std.mem.Allocator.Error!void {
        // The root `.zig-cache` holds the run's own workspaces, so it is there
        // in every run: listing it would explain nothing.
        if (std.mem.eql(u8, path, ".zig-cache")) return;
        skips.total += 1;
        if (skips.entries.items.len >= max_recorded) return;
        try skips.entries.append(gpa, .{ .path = try gpa.dupe(u8, path), .reason = reason });
    }

    /// Recorded entries in path order (directory iteration order is not stable).
    pub fn sorted(skips: *CopySkips) []const Entry {
        std.mem.sort(Entry, skips.entries.items, {}, struct {
            fn lessThan(_: void, a: Entry, b: Entry) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.lessThan);
        return skips.entries.items;
    }
};

/// Where a copy or digest walk failed: the project-relative path (`/`
/// separators; `.` for the root) and the error, so a diagnostic can name the
/// entry rather than print a bare error name. Holds its own copy of the path.
pub const CopyFailure = struct {
    buf: [std.Io.Dir.max_path_bytes]u8 = undefined,
    len: usize = 0,
    cause: anyerror = error.Unexpected,

    pub fn path(failure: *const CopyFailure) []const u8 {
        return failure.buf[0..failure.len];
    }

    fn set(failure: *CopyFailure, at: []const u8, err: anyerror) void {
        const n = @min(at.len, failure.buf.len);
        @memcpy(failure.buf[0..n], at[0..n]);
        failure.len = n;
        failure.cause = err;
    }
};

/// Record `err` at `at` in `failure` (when given) and return it.
fn failAt(failure: ?*CopyFailure, at: []const u8, err: anyerror) anyerror {
    if (failure) |f| f.set(at, err);
    return err;
}

/// Whether `path` names a temporary file of an atomic write to `out_file`:
/// `<out_file>.<random hex>.tmp` (docs/REPORT_FORMAT.md, Report Types).
fn isTemporaryOf(path: []const u8, out_file: []const u8) bool {
    if (!std.mem.startsWith(u8, path, out_file)) return false;
    const rest = path[out_file.len..];
    if (rest.len < ".0.tmp".len or rest[0] != '.' or !std.mem.endsWith(u8, rest, ".tmp")) return false;
    for (rest[1 .. rest.len - ".tmp".len]) |c| {
        if (!std.ascii.isHex(c)) return false;
    }
    return true;
}

/// What a walk leaves out besides the `excluded_descent_dirs` (which it never
/// enters) and the entries it cannot reproduce (`SkipReason`).
pub const WalkRules = struct {
    /// A raw filter owned by the caller (`excludedCopyPath`).
    copy_excluded: *const fn (path: []const u8) bool = noneExcluded,
    /// zentinel's own output directories (`cache.directory`,
    /// `report.output_dir`), project-relative with `/` separators: never
    /// entered, so neither copied nor hashed, and not reported as skipped.
    output_dirs: []const []const u8 = &.{},
    /// zentinel's own output files (an explicit `--output`). Each is left out
    /// together with the temporary files a killed write leaves beside it
    /// (`isTemporaryOf`). Any other file whose name extends it (`report.txt`
    /// beside `--output report`) is the project's.
    output_files: []const []const u8 = &.{},
    /// Paths an output rule never removes (the discovered sources). A
    /// directory holding one is entered even when it is an output directory.
    required: ?*const std.StringHashMapUnmanaged(void) = null,
    /// Receives the path and cause of a failure.
    failure: ?*CopyFailure = null,

    fn isOutput(rules: WalkRules, path: []const u8, is_dir: bool) bool {
        var hit = false;
        for (rules.output_dirs) |out_dir| {
            if (out_dir.len == 0) continue;
            if (std.mem.eql(u8, path, out_dir) or isBeneath(path, out_dir)) hit = true;
        }
        if (!is_dir) for (rules.output_files) |out_file| {
            if (out_file.len == 0) continue;
            if (std.mem.eql(u8, path, out_file) or isTemporaryOf(path, out_file)) hit = true;
        };
        if (!hit) return false;
        const required = rules.required orelse return true;
        if (!is_dir) return !required.contains(path);
        var it = required.keyIterator();
        while (it.next()) |kept| {
            if (isBeneath(kept.*, path)) return false;
        }
        return true;
    }

    /// Whether an output lies beneath directory `dir`: zentinel creates such a
    /// directory itself, so it does not count as an (empty) input.
    fn holdsOutput(rules: WalkRules, dir: []const u8) bool {
        for (rules.output_dirs) |o| {
            if (isBeneath(o, dir)) return true;
        }
        for (rules.output_files) |o| {
            if (isBeneath(o, dir)) return true;
        }
        return false;
    }
};

/// Whether `path` lies strictly beneath directory `dir` (both `/`-separated).
fn isBeneath(path: []const u8, dir: []const u8) bool {
    return dir.len > 0 and path.len > dir.len and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/';
}

/// One entry of a walk: its project-relative `path` (`/` separators), and the
/// open directory holding it with its `name` there. Every access goes through
/// `parent`, never through `path`, so no path component is ever followed as a
/// symlink.
pub const WalkEntry = struct {
    parent: std.Io.Dir,
    name: []const u8,
    path: []const u8,
};

/// The kind of a directory entry, statted (without following a link) when the
/// filesystem does not report it (`DT_UNKNOWN`: some network, FUSE and older
/// filesystems), so such an entry is copied as what it is instead of dropped.
pub fn effectiveKind(io: std.Io, parent: std.Io.Dir, name: []const u8, reported: std.Io.File.Kind) !std.Io.File.Kind {
    if (reported != .unknown) return reported;
    const st = try parent.statFile(io, name, .{ .follow_symlinks = false });
    return st.kind;
}

/// Visit exactly what a workspace copy reproduces: descend into every directory
/// except `excluded_descent_dirs` and zentinel's own output directories, and
/// report each directory, each regular file and each in-project symlink that the
/// rules keep; everything else is reported as skipped. Shared by the copy, the
/// run snapshot and `hashProjectTree`, so the result-cache key covers precisely
/// what a mutant's workspace receives and the two can never drift apart.
///
/// The walk opens every directory and file through its parent's handle without
/// following a symlink, so an entry swapped for a link during the walk is
/// refused rather than followed out of `src`. It iterates its own handle on
/// `src`, so concurrent walks of one directory (parallel workspace copies) do
/// not share a directory read position. A directory or file the process may not
/// read is passed to `visitor.unreadable`, which decides whether that is fatal.
/// Any other failure is recorded in `rules.failure` with its path.
fn walkCopyable(
    io: std.Io,
    gpa: std.mem.Allocator,
    src: std.Io.Dir,
    rules: WalkRules,
    visitor: anytype,
) !void {
    const Frame = struct { dir: std.Io.Dir, iter: std.Io.Dir.Iterator, path_len: usize };
    var stack: std.ArrayList(Frame) = .empty;
    var path: std.ArrayList(u8) = .empty;
    defer {
        for (stack.items) |frame| frame.dir.close(io);
        stack.deinit(gpa);
        path.deinit(gpa);
    }
    {
        const root = src.openDir(io, ".", .{ .iterate = true }) catch |err| return failAt(rules.failure, ".", err);
        stack.append(gpa, .{ .dir = root, .iter = root.iterate(), .path_len = 0 }) catch |err| {
            root.close(io);
            return err;
        };
    }
    var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        const maybe = top.iter.next(io) catch |err|
            return failAt(rules.failure, if (top.path_len == 0) "." else path.items[0..top.path_len], err);
        const raw = maybe orelse {
            const done = stack.pop().?;
            done.dir.close(io);
            continue;
        };
        path.shrinkRetainingCapacity(top.path_len);
        if (top.path_len != 0) try path.append(gpa, '/');
        try path.appendSlice(gpa, raw.name);
        const rel = path.items;
        // `raw.name` lives in the iterator inside `stack`: use it before any
        // push can move the stack.
        const entry = WalkEntry{ .parent = top.dir, .name = raw.name, .path = rel };
        const kind = effectiveKind(io, top.dir, raw.name, raw.kind) catch |err| return failAt(rules.failure, rel, err);
        switch (kind) {
            .directory => {
                // Never enter the cache / build output / VCS trees, nor
                // zentinel's own output directories.
                if (isExcludedDescentDir(raw.name)) {
                    visitor.skipped(rel, .excluded_directory) catch |err| return failAt(rules.failure, rel, err);
                    continue;
                }
                if (rules.isOutput(rel, true)) continue;
                const sub = top.dir.openDir(io, raw.name, .{ .iterate = true, .follow_symlinks = false }) catch |err| {
                    if (!isAccessError(err)) return failAt(rules.failure, rel, err);
                    visitor.unreadable(entry, .directory, err) catch |e| return failAt(rules.failure, rel, e);
                    continue;
                };
                if (!rules.copy_excluded(rel)) visitor.dir(entry) catch |err| {
                    sub.close(io);
                    return failAt(rules.failure, rel, err);
                };
                stack.append(gpa, .{ .dir = sub, .iter = sub.iterate(), .path_len = path.items.len }) catch |err| {
                    sub.close(io);
                    return err;
                };
            },
            .file => {
                if (rules.copy_excluded(rel) or rules.isOutput(rel, false)) continue;
                visitor.file(entry) catch |err| {
                    if (!isAccessError(err)) return failAt(rules.failure, rel, err);
                    visitor.unreadable(entry, .file, err) catch |e| return failAt(rules.failure, rel, e);
                };
            },
            .sym_link => {
                if (rules.copy_excluded(rel) or rules.isOutput(rel, false)) continue;
                const len = top.dir.readLink(io, raw.name, &link_buf) catch |err| return failAt(rules.failure, rel, err);
                const target = link_buf[0..len];
                if (linkSkipReason(rel, target)) |reason| {
                    visitor.skipped(rel, reason) catch |err| return failAt(rules.failure, rel, err);
                } else {
                    visitor.link(entry, target) catch |err| return failAt(rules.failure, rel, err);
                }
            },
            else => visitor.skipped(rel, .special_file) catch |err| return failAt(rules.failure, rel, err),
        }
    }
}

/// Whether `err` says the process may not read an entry (as opposed to the
/// entry being missing or the walk failing).
fn isAccessError(err: anyerror) bool {
    return err == error.AccessDenied or err == error.PermissionDenied;
}

fn noneExcluded(_: []const u8) bool {
    return false;
}

/// Whether symlink at project-relative `link_path` with target `target` can
/// be recreated verbatim in a copy of the project and still mean the same thing
/// there: the target must be relative and, resolved lexically from the link's
/// own directory, must stay inside the project root. Such a link points at the
/// corresponding entry of the copy. Returns the reason it cannot otherwise.
pub fn linkSkipReason(link_path: []const u8, target: []const u8) ?SkipReason {
    if (std.Io.Dir.path.isAbsolute(target)) return .absolute_symlink;
    if (target.len >= 2 and std.ascii.isAlphabetic(target[0]) and target[1] == ':') return .absolute_symlink;
    // Depth of the directory holding the link, then walk the target from there.
    var depth: usize = 0;
    var segments = std.mem.tokenizeAny(u8, link_path, "/\\");
    while (segments.next()) |_| depth += 1;
    depth -|= 1; // the link's own name is not a directory level
    var parts = std.mem.tokenizeAny(u8, target, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (depth == 0) return .escaping_symlink;
            depth -= 1;
        } else depth += 1;
    }
    return null;
}

/// Copy one regular file `entry` to `rel` under `dst`, with the source's
/// permissions (so an executable script stays executable and a read-only file
/// stays read-only). The source is opened through its parent without following
/// a link. When `content` is given, every byte written is also fed to it, so a
/// digest describes exactly the bytes of the copy even if the source changes
/// meanwhile. Returns the copied file's permissions.
fn copyRegular(
    io: std.Io,
    entry: WalkEntry,
    dst: std.Io.Dir,
    rel: []const u8,
    buf: []u8,
    content: ?*std.crypto.hash.sha2.Sha256,
) !std.Io.File.Permissions {
    const src_file = try entry.parent.openFile(io, entry.name, .{ .follow_symlinks = false });
    defer src_file.close(io);
    const st = try src_file.stat(io);
    var atomic = dst.createFileAtomic(io, rel, .{ .permissions = st.permissions, .make_path = true, .replace = true }) catch |err| return destinationError(err);
    defer atomic.deinit(io);
    var offset: u64 = 0;
    while (true) {
        const n = try src_file.readPositional(io, &.{buf}, offset);
        if (n == 0) break;
        if (content) |h| h.update(buf[0..n]);
        atomic.file.writePositionalAll(io, buf[0..n], offset) catch |err| return destinationError(err);
        offset += n;
    }
    atomic.replace(io) catch |err| return destinationError(err);
    return st.permissions;
}

/// A failure to write the copy. An access error there is about the workspace,
/// not about the source, so it must not read as an unreadable source entry
/// (which a walk may skip): it is reported as `error.WorkspaceNotWritable`.
fn destinationError(err: anyerror) anyerror {
    return if (isAccessError(err)) error.WorkspaceNotWritable else err;
}

/// Whether permissions mark a file executable (POSIX only; Windows has no
/// executable bit).
fn isExecutable(permissions: std.Io.File.Permissions) bool {
    if (comptime !std.Io.File.Permissions.has_executable_bit) return false;
    return permissions.toMode() & 0o111 != 0;
}

const copy_buffer_len = 64 * 1024;

/// Copy the project tree from `src` into `dst`, descending into every directory
/// EXCEPT `excluded_descent_dirs`. The walker never enters those dirs, which is
/// what keeps a parallel run's per-mutant workspace builders from racing sibling
/// workers tearing down their workspaces under `.zig-cache/zentinel/workspaces`
/// (a transient openDir/copyFile failure there was collapsed into a spurious
/// `invalid` mutant, hiding survivors) and avoids the O(N^2) re-walk of every
/// other worker's copied tree.
///
/// Besides regular files the copy recreates every directory (so an empty one
/// exists in the workspace too) and every symlink that stays inside the project
/// (`linkSkipReason`); tests that reach fixtures through such a link or expect a
/// scratch directory to exist then behave in the copy as they do in the project.
/// Files keep their permissions.
///
/// A file whose path matches `copyExcluded` (a raw-prefix legacy filter owned by
/// the caller) is still skipped. `src` must be opened with `iterate = true`.
pub fn copyProjectTree(
    io: std.Io,
    gpa: std.mem.Allocator,
    src: std.Io.Dir,
    dst: std.Io.Dir,
    copyExcluded: *const fn (path: []const u8) bool,
) !void {
    return copyProjectTreeNoting(io, gpa, src, dst, copyExcluded, null);
}

/// `copyProjectTree`, additionally recording in `skips` what was left out.
pub fn copyProjectTreeNoting(
    io: std.Io,
    gpa: std.mem.Allocator,
    src: std.Io.Dir,
    dst: std.Io.Dir,
    copyExcluded: *const fn (path: []const u8) bool,
    skips: ?*CopySkips,
) !void {
    return copyTree(io, gpa, src, dst, .{ .copy_excluded = copyExcluded }, skips);
}

fn copyTree(
    io: std.Io,
    gpa: std.mem.Allocator,
    src: std.Io.Dir,
    dst: std.Io.Dir,
    rules: WalkRules,
    skips: ?*CopySkips,
) !void {
    const buf = try gpa.alloc(u8, copy_buffer_len);
    defer gpa.free(buf);
    const Copier = struct {
        io: std.Io,
        gpa: std.mem.Allocator,
        dst: std.Io.Dir,
        skips: ?*CopySkips,
        buf: []u8,
        fn file(self: @This(), e: WalkEntry) !void {
            _ = try copyRegular(self.io, e, self.dst, e.path, self.buf, null);
        }
        fn dir(self: @This(), e: WalkEntry) !void {
            try self.dst.createDirPath(self.io, e.path);
        }
        fn link(self: @This(), e: WalkEntry, target: []const u8) !void {
            if (std.Io.Dir.path.dirname(e.path)) |parent| try self.dst.createDirPath(self.io, parent);
            try self.dst.symLink(self.io, target, e.path, .{});
        }
        fn skipped(self: @This(), path: []const u8, reason: SkipReason) !void {
            if (self.skips) |list| try list.note(self.gpa, path, reason);
        }
        fn unreadable(_: @This(), _: WalkEntry, _: std.Io.File.Kind, err: anyerror) !void {
            return err;
        }
    };
    try walkCopyable(io, gpa, src, rules, Copier{ .io = io, .gpa = gpa, .dst = dst, .skips = skips, .buf = buf });
}

/// The digest of what a copy of a tree contains, assembled from the entries a
/// walk reports and folded in sorted path order, so it does not depend on
/// directory iteration order:
///
/// - each regular file: its path, whether it is executable, and the SHA-256 of
///   its content;
/// - each recreated symlink: its path and its target;
/// - each directory that is EMPTY in the copy: its path. A directory with
///   content is implied by the paths beneath it, and a directory that holds
///   only zentinel's own outputs is created by zentinel, not an input.
const TreeDigest = struct {
    const Kind = enum { file, link, dir };
    const Item = struct {
        path: []const u8,
        kind: Kind,
        target: []const u8 = "",
        content: [32]u8 = @splat(0),
        executable: bool = false,
    };

    gpa: std.mem.Allocator,
    rules: WalkRules,
    items: std.ArrayList(Item) = .empty,
    /// Directories known to contain something the copy reproduces.
    occupied: std.StringHashMapUnmanaged(void) = .empty,

    fn deinit(td: *TreeDigest) void {
        td.occupied.deinit(td.gpa);
        for (td.items.items) |item| {
            td.gpa.free(item.path);
            td.gpa.free(item.target);
        }
        td.items.deinit(td.gpa);
    }

    fn add(td: *TreeDigest, path: []const u8, item: Item) !void {
        if (item.kind == .dir and td.rules.holdsOutput(path)) return;
        const owned = try td.gpa.dupe(u8, path);
        errdefer td.gpa.free(owned);
        // Reserve first: once the item is listed `deinit` frees its strings,
        // so nothing may fail after that.
        try td.items.ensureUnusedCapacity(td.gpa, 1);
        try td.occupied.ensureUnusedCapacity(td.gpa, 1);
        const owned_target = try td.gpa.dupe(u8, item.target);
        var listed = item;
        listed.path = owned;
        listed.target = owned_target;
        td.items.appendAssumeCapacity(listed);
        // `owned` outlives the map (both are freed together in `deinit`).
        if (std.Io.Dir.path.dirname(owned)) |parent| td.occupied.putAssumeCapacity(parent, {});
    }

    /// Whether `item` is a directory the copy holds with nothing in it.
    fn isEmptyDir(td: *const TreeDigest, item: Item) bool {
        return item.kind == .dir and !td.occupied.contains(item.path);
    }

    fn sort(td: *TreeDigest) void {
        std.mem.sort(Item, td.items.items, {}, struct {
            fn lessThan(_: void, a: Item, b: Item) bool {
                return std.mem.lessThan(u8, a.path, b.path);
            }
        }.lessThan);
    }

    /// Fold every item into `hasher`, with `prefix` prepended to each path.
    fn fold(td: *TreeDigest, prefix: []const u8, hasher: *std.crypto.hash.sha2.Sha256) void {
        td.sort();
        var numbuf: [20]u8 = undefined;
        for (td.items.items) |item| {
            if (item.kind == .dir and !td.isEmptyDir(item)) continue;
            // A kind tag and length-prefixed fields keep the encoding injective.
            hasher.update(switch (item.kind) {
                .file => if (item.executable) "X" else "F",
                .link => "L",
                .dir => "D",
            });
            const full_len = prefix.len + item.path.len;
            hasher.update(std.fmt.bufPrint(&numbuf, "{d}", .{full_len}) catch unreachable);
            hasher.update("\n");
            hasher.update(prefix);
            hasher.update(item.path);
            switch (item.kind) {
                .dir => {},
                .link => {
                    hasher.update(std.fmt.bufPrint(&numbuf, "{d}", .{item.target.len}) catch unreachable);
                    hasher.update("\n");
                    hasher.update(item.target);
                },
                .file => hasher.update(&item.content),
            }
        }
    }
};

/// Fold into `hasher` everything a workspace copy of `src` would contain (the
/// `walkCopyable` set), minus the directories `skip` names, as `TreeDigest`
/// describes. A file, link or empty directory that is added, removed or
/// renamed, and a file or link that is edited, changes the digest. `skip`
/// exempts zentinel's own output directories, which change on every run; their
/// ancestors are not treated as empty directories either, since zentinel
/// itself creates them. A run keys its cache on the digest its snapshot
/// computes while copying (`createSnapshot`), which equals this digest of the
/// snapshot's source taken at the same moment.
pub fn hashProjectTree(
    io: std.Io,
    gpa: std.mem.Allocator,
    src: std.Io.Dir,
    copyExcluded: ?*const fn (path: []const u8) bool,
    skip: []const []const u8,
    prefix: []const u8,
    hasher: *std.crypto.hash.sha2.Sha256,
) !void {
    const rules = WalkRules{ .copy_excluded = copyExcluded orelse noneExcluded, .output_dirs = skip };
    var td = TreeDigest{ .gpa = gpa, .rules = rules };
    defer td.deinit();
    const buf = try gpa.alloc(u8, copy_buffer_len);
    defer gpa.free(buf);
    const Collector = struct {
        io: std.Io,
        td: *TreeDigest,
        buf: []u8,
        fn file(self: @This(), e: WalkEntry) !void {
            const f = try e.parent.openFile(self.io, e.name, .{ .follow_symlinks = false });
            defer f.close(self.io);
            const st = try f.stat(self.io);
            var content = std.crypto.hash.sha2.Sha256.init(.{});
            var offset: u64 = 0;
            while (true) {
                const n = try f.readPositional(self.io, &.{self.buf}, offset);
                if (n == 0) break;
                content.update(self.buf[0..n]);
                offset += n;
            }
            var item: TreeDigest.Item = .{ .path = "", .kind = .file, .executable = isExecutable(st.permissions) };
            content.final(&item.content);
            try self.td.add(e.path, item);
        }
        fn link(self: @This(), e: WalkEntry, target: []const u8) !void {
            try self.td.add(e.path, .{ .path = "", .kind = .link, .target = target });
        }
        fn dir(self: @This(), e: WalkEntry) !void {
            try self.td.add(e.path, .{ .path = "", .kind = .dir });
        }
        fn skipped(_: @This(), _: []const u8, _: SkipReason) !void {}
        fn unreadable(_: @This(), _: WalkEntry, _: std.Io.File.Kind, err: anyerror) !void {
            return err;
        }
    };
    try walkCopyable(io, gpa, src, rules, Collector{ .io = io, .td = &td, .buf = buf });
    td.fold(prefix, hasher);
}

/// Directories `siblingsDigest` does not read: VCS metadata and Zig's build
/// cache, which change constantly without being a test input. Everything else a
/// test can read through a sibling link counts, `zig-out` included.
const sibling_skipped_dirs = [_][]const u8{ ".git", ".zig-cache" };

/// How many symlinks to a directory outside its sibling `siblingsDigest`
/// follows inside one another before giving up (a cycle ends here too).
pub const sibling_link_depth_max = 8;

/// Upper bound on the entries `siblingsDigest` reads for one run. A sibling
/// with a link to a large tree (a home directory, `/`) stops the hashing, and so
/// the result cache, instead of the run.
pub const sibling_entries_max: usize = 1_000_000;

/// Digest of everything a test can read through the run's
/// `project.workspace_siblings` links. Siblings are linked into the run
/// container, not copied, so every workspace reads them live: the digest
/// covers each sibling tree in full -- every regular file's path, content and
/// executable bit, every directory, every symlink's target and what it resolves
/// to, every special file's path -- except directories named `.git` or
/// `.zig-cache` at any depth (`sibling_skipped_dirs`). A symlink that resolves
/// to a file adds that file's content; one that resolves to a directory outside
/// its sibling adds that directory's digest, followed at most
/// `sibling_link_depth_max` levels deep. An entry that cannot be read fails the
/// digest (recorded in `failure`), and so the result cache for the run: a key
/// must never miss an input. Because the links are live, the caller re-checks
/// the digest at the end of the run and stores no result when it changed.
pub fn siblingsDigest(
    io: std.Io,
    gpa: std.mem.Allocator,
    root_dir: std.Io.Dir,
    siblings: []const []const u8,
    failure: ?*CopyFailure,
) ![32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("zentinel.workspace-siblings.v1\n");
    var budget: usize = sibling_entries_max;
    var numbuf: [20]u8 = undefined;
    for (siblings) |entry| {
        h.update("sibling\n");
        h.update(std.fmt.bufPrint(&numbuf, "{d}", .{entry.len}) catch unreachable);
        h.update("\n");
        h.update(entry);
        // An entry is one directory or one file beside the project root.
        const st = root_dir.statFile(io, entry, .{}) catch |err| return failAt(failure, entry, err);
        switch (st.kind) {
            .directory => {
                const dir = root_dir.openDir(io, entry, .{ .iterate = true }) catch |err| return failAt(failure, entry, err);
                defer dir.close(io);
                h.update("D");
                h.update(&(try siblingTreeDigest(io, gpa, dir, entry, 0, &budget, failure)));
            },
            .file => {
                const file = root_dir.openFile(io, entry, .{}) catch |err| return failAt(failure, entry, err);
                defer file.close(io);
                h.update("F");
                h.update(&(fileDigest(io, file) catch |err| return failAt(failure, entry, err)));
            },
            else => h.update("S"),
        }
    }
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

/// SHA-256 of an open file's content.
fn fileDigest(io: std.Io, file: std.Io.File) ![32]u8 {
    var content = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [16 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const n = try file.readPositional(io, &.{&buf}, offset);
        if (n == 0) break;
        content.update(buf[0..n]);
        offset += n;
    }
    var out: [32]u8 = undefined;
    content.final(&out);
    return out;
}

/// The digest of one directory tree read through a sibling link (see
/// `siblingsDigest`). `display` names `dir` in a failure.
fn siblingTreeDigest(
    io: std.Io,
    gpa: std.mem.Allocator,
    dir: std.Io.Dir,
    display: []const u8,
    depth: usize,
    budget: *usize,
    failure: ?*CopyFailure,
) anyerror![32]u8 {
    const Item = struct {
        path: []const u8,
        tag: u8,
        target: []const u8 = "",
        content: ?[32]u8 = null,
    };
    var items: std.ArrayList(Item) = .empty;
    defer {
        for (items.items) |item| {
            gpa.free(item.path);
            gpa.free(item.target);
        }
        items.deinit(gpa);
    }
    const Frame = struct { dir: std.Io.Dir, iter: std.Io.Dir.Iterator, path_len: usize };
    var stack: std.ArrayList(Frame) = .empty;
    var path: std.ArrayList(u8) = .empty;
    defer {
        for (stack.items) |frame| frame.dir.close(io);
        stack.deinit(gpa);
        path.deinit(gpa);
    }
    var where: std.ArrayList(u8) = .empty;
    defer where.deinit(gpa);
    {
        const root = dir.openDir(io, ".", .{ .iterate = true }) catch |err| return failAt(failure, display, err);
        stack.append(gpa, .{ .dir = root, .iter = root.iterate(), .path_len = 0 }) catch |err| {
            root.close(io);
            return err;
        };
    }
    var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        const maybe = top.iter.next(io) catch |err| {
            where.clearRetainingCapacity();
            try where.print(gpa, "{s}/{s}", .{ display, path.items[0..top.path_len] });
            return failAt(failure, where.items, err);
        };
        const raw = maybe orelse {
            const done = stack.pop().?;
            done.dir.close(io);
            continue;
        };
        path.shrinkRetainingCapacity(top.path_len);
        if (top.path_len != 0) try path.append(gpa, '/');
        try path.appendSlice(gpa, raw.name);
        const rel = path.items;
        where.clearRetainingCapacity();
        try where.print(gpa, "{s}/{s}", .{ display, rel });
        if (budget.* == 0) return failAt(failure, where.items, error.SiblingTreeTooLarge);
        budget.* -= 1;
        const kind = effectiveKind(io, top.dir, raw.name, raw.kind) catch |err| return failAt(failure, where.items, err);
        var item: Item = .{ .path = "", .tag = 'S' };
        switch (kind) {
            .directory => {
                var skipped = false;
                for (sibling_skipped_dirs) |name| {
                    if (std.mem.eql(u8, raw.name, name)) skipped = true;
                }
                if (skipped) continue;
                const sub = top.dir.openDir(io, raw.name, .{ .iterate = true, .follow_symlinks = false }) catch |err| return failAt(failure, where.items, err);
                stack.append(gpa, .{ .dir = sub, .iter = sub.iterate(), .path_len = path.items.len }) catch |err| {
                    sub.close(io);
                    return err;
                };
                item.tag = 'D';
            },
            .file => {
                const file = top.dir.openFile(io, raw.name, .{ .follow_symlinks = false }) catch |err| return failAt(failure, where.items, err);
                defer file.close(io);
                const st = file.stat(io) catch |err| return failAt(failure, where.items, err);
                item.tag = if (isExecutable(st.permissions)) 'X' else 'F';
                item.content = fileDigest(io, file) catch |err| return failAt(failure, where.items, err);
            },
            .sym_link => {
                const len = top.dir.readLink(io, raw.name, &link_buf) catch |err| return failAt(failure, where.items, err);
                const target = link_buf[0..len];
                item.tag = 'L';
                item.target = target;
                // What a test reads through the link: a file's content, or a
                // directory outside this tree. A link that stays inside the
                // tree is covered where its target is hashed; a dangling link
                // reads nothing.
                if (top.dir.statFile(io, raw.name, .{})) |resolved| switch (resolved.kind) {
                    .file => {
                        const file = top.dir.openFile(io, raw.name, .{}) catch |err| return failAt(failure, where.items, err);
                        defer file.close(io);
                        item.content = fileDigest(io, file) catch |err| return failAt(failure, where.items, err);
                    },
                    .directory => if (linkSkipReason(rel, target) != null) {
                        if (depth + 1 > sibling_link_depth_max) return failAt(failure, where.items, error.SymLinkLoop);
                        const sub = top.dir.openDir(io, raw.name, .{ .iterate = true }) catch |err| return failAt(failure, where.items, err);
                        defer sub.close(io);
                        const nested = try gpa.dupe(u8, where.items);
                        defer gpa.free(nested);
                        item.content = try siblingTreeDigest(io, gpa, sub, nested, depth + 1, budget, failure);
                    },
                    else => {},
                } else |err| switch (err) {
                    error.FileNotFound => {},
                    else => return failAt(failure, where.items, err),
                }
            },
            else => {},
        }
        // `raw.name` may have moved with the stack; only `rel` is used below.
        const owned = try gpa.dupe(u8, rel);
        errdefer gpa.free(owned);
        const owned_target = try gpa.dupe(u8, item.target);
        errdefer gpa.free(owned_target);
        item.path = owned;
        item.target = owned_target;
        try items.append(gpa, item);
    }
    std.mem.sort(Item, items.items, {}, struct {
        fn lessThan(_: void, a: Item, b: Item) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var numbuf: [20]u8 = undefined;
    for (items.items) |item| {
        h.update(&[_]u8{item.tag});
        h.update(std.fmt.bufPrint(&numbuf, "{d}", .{item.path.len}) catch unreachable);
        h.update("\n");
        h.update(item.path);
        h.update(std.fmt.bufPrint(&numbuf, "{d}", .{item.target.len}) catch unreachable);
        h.update("\n");
        h.update(item.target);
        if (item.content) |content| {
            h.update("+");
            h.update(&content);
        } else h.update("-");
    }
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

/// Leaf name of a run's snapshot of the project (`createSnapshot`). Mutant ids
/// are `m_...`, so it cannot collide with a per-mutant workspace.
pub const snapshot_name = "snapshot";

/// Leaf name of the fresh workspace a selection preflight runs in.
pub const preflight_workspace_name = "preflight";

/// Names inside a run container that a `project.workspace_siblings` link may
/// not take.
const reserved_leaf_names = [_][]const u8{ snapshot_name, baseline_workspace_name, preflight_workspace_name };

fn checkSiblingNames(siblings: []const []const u8) !void {
    for (siblings) |entry| {
        const name = config.siblingName(entry) orelse return error.WorkspaceCreateFailed;
        for (reserved_leaf_names) |reserved| {
            if (std.mem.eql(u8, name, reserved)) return error.WorkspaceCreateFailed;
        }
    }
}

pub const SnapshotOptions = struct {
    /// zentinel's own output directories (`cache.directory`,
    /// `report.output_dir`): left out of the snapshot and its digest.
    output_dirs: []const []const u8 = &.{},
    /// zentinel's own output files (an explicit `--output`), with the temporary
    /// files a killed write leaves beside them.
    output_files: []const []const u8 = &.{},
    /// Paths that must be in the snapshot (the discovered sources): no output
    /// rule removes one.
    required: []const []const u8 = &.{},
    /// Compute `Snapshot.digest` (needed only for the result cache).
    digest: bool = true,
    /// Receives what the snapshot left out, which every workspace then lacks.
    skips: ?*CopySkips = null,
    /// Receives, in addition, each file or directory left out because this
    /// process may not read it, so the caller can warn about each one. An
    /// unreadable `required` path, or a directory holding one, fails the
    /// snapshot instead.
    unreadable: ?*CopySkips = null,
    /// Receives the path and cause when the snapshot fails.
    failure: ?*CopyFailure = null,
};

/// A run's copy of the project, taken once at the start of the run. Every
/// workspace of the run (baseline, selection preflight, mutants) is copied from
/// it, and the result-cache key is computed from it, so a file edited, added or
/// removed in the project while the run is going reaches neither.
pub const Snapshot = struct {
    /// `{workspaceRunBase}/snapshot`, project-relative.
    rel: []const u8,
    dir: std.Io.Dir,
    /// `TreeDigest` of exactly what the snapshot holds (zero when not asked).
    digest: [32]u8,
};

/// Copy the project at `root_dir` into run `run_id`'s container, as a workspace
/// copy would (`walkCopyable`) minus zentinel's own outputs, and compute in the
/// same pass the digest of what was copied: the content hash of each file is
/// taken from the bytes written, so key and copy cannot disagree even if the
/// project changes during the copy. Directories are created only where the
/// digest lists them (empty) or something is copied into them.
pub fn createSnapshot(
    io: std.Io,
    arena: std.mem.Allocator,
    root_dir: std.Io.Dir,
    run_id: []const u8,
    siblings: []const []const u8,
    options: SnapshotOptions,
) !Snapshot {
    // A sibling link of a reserved name would occupy a workspace's own path.
    try checkSiblingNames(siblings);
    const rel = try workspaceRoot(arena, run_id, snapshot_name);
    if (config.pathEscapesRoot(io, root_dir, rel)) return error.WorkspaceCreateFailed;
    try root_dir.createDirPath(io, rel);
    errdefer root_dir.deleteTree(io, rel) catch {};
    var snap_dir = try root_dir.openDir(io, rel, .{ .iterate = true });
    errdefer snap_dir.close(io);

    var required: std.StringHashMapUnmanaged(void) = .empty;
    defer required.deinit(arena);
    for (options.required) |path| try required.put(arena, path, {});
    const rules = WalkRules{
        .copy_excluded = excludedCopyPath,
        .output_dirs = options.output_dirs,
        .output_files = options.output_files,
        .required = &required,
        .failure = options.failure,
    };
    var td = TreeDigest{ .gpa = arena, .rules = rules };
    defer td.deinit();
    const buf = try arena.alloc(u8, copy_buffer_len);
    defer arena.free(buf);

    const Snapshotter = struct {
        io: std.Io,
        gpa: std.mem.Allocator,
        dst: std.Io.Dir,
        td: *TreeDigest,
        skips: ?*CopySkips,
        unreadable_list: ?*CopySkips,
        required: *const std.StringHashMapUnmanaged(void),
        buf: []u8,
        digest: bool,
        fn file(self: @This(), e: WalkEntry) !void {
            var content = std.crypto.hash.sha2.Sha256.init(.{});
            const permissions = try copyRegular(self.io, e, self.dst, e.path, self.buf, if (self.digest) &content else null);
            var item: TreeDigest.Item = .{ .path = "", .kind = .file, .executable = isExecutable(permissions) };
            content.final(&item.content);
            try self.td.add(e.path, item);
        }
        fn link(self: @This(), e: WalkEntry, target: []const u8) !void {
            if (std.Io.Dir.path.dirname(e.path)) |parent| try self.dst.createDirPath(self.io, parent);
            try self.dst.symLink(self.io, target, e.path, .{});
            try self.td.add(e.path, .{ .path = "", .kind = .link, .target = target });
        }
        fn dir(self: @This(), e: WalkEntry) !void {
            // Created after the walk, only if it ends up empty (see below).
            try self.td.add(e.path, .{ .path = "", .kind = .dir });
        }
        fn skipped(self: @This(), path: []const u8, reason: SkipReason) !void {
            if (self.skips) |list| try list.note(self.gpa, path, reason);
        }
        /// Not in the snapshot, so in no workspace and not in the key: a test
        /// could not read it in the project either. A source that cannot be
        /// read cannot be mutated, so that fails the run.
        fn unreadable(self: @This(), e: WalkEntry, kind: std.Io.File.Kind, err: anyerror) !void {
            if (self.required.contains(e.path)) return err;
            if (kind == .directory) {
                var it = self.required.keyIterator();
                while (it.next()) |kept| if (isBeneath(kept.*, e.path)) return err;
            }
            if (self.skips) |list| try list.note(self.gpa, e.path, .unreadable);
            if (self.unreadable_list) |list| try list.note(self.gpa, e.path, .unreadable);
        }
    };
    try walkCopyable(io, arena, root_dir, rules, Snapshotter{
        .io = io,
        .gpa = arena,
        .dst = snap_dir,
        .td = &td,
        .skips = options.skips,
        .unreadable_list = options.unreadable,
        .required = &required,
        .buf = buf,
        .digest = options.digest,
    });
    for (td.items.items) |item| {
        if (td.isEmptyDir(item)) snap_dir.createDirPath(io, item.path) catch |err| return failAt(options.failure, item.path, err);
    }
    var digest: [32]u8 = @splat(0);
    if (options.digest) {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        td.fold("", &h);
        h.final(&digest);
    }
    return .{ .rel = rel, .dir = snap_dir, .digest = digest };
}

/// An isolated per-mutant workspace: the project-relative `rel` path and an open
/// handle `dir` to it. On success the caller owns both (close `dir`, deleteTree
/// `rel`).
pub const Workspace = struct { rel: []const u8, dir: std.Io.Dir };

/// Build an isolated per-mutant workspace under the run base: create the
/// content-addressed `{run_id}/{mutant_id}` dir, copy the project tree (minus
/// caches/VCS), and overwrite `mutant_file` with `patched`. Isolated by run +
/// content-addressed mutant id, so the developer working tree is never modified.
///
/// On ANY failure after the directory is created, the partial workspace is
/// unwound -- the fd is closed and the on-disk tree removed -- so no orphaned
/// `{mutant_id}` dir is left behind; if that removal itself fails, `cleanup_failures`
/// is bumped so the end-of-run warning stays truthful. Without this unwind the
/// caller's success-only cleanup defer never fired on the failure path, silently
/// leaking a partial dir and undercounting cleanup failures.
pub fn createMutantWorkspace(
    io: std.Io,
    arena: std.mem.Allocator,
    root_dir: std.Io.Dir,
    run_id: []const u8,
    mutant_id: []const u8,
    mutant_file: []const u8,
    patched: []const u8,
    cleanup_failures: *std.atomic.Value(u32),
    siblings: []const []const u8,
) !Workspace {
    return createWorkspace(io, arena, root_dir, root_dir, run_id, mutant_id, .{ .file = mutant_file, .bytes = patched }, cleanup_failures, siblings, null);
}

/// Workspace leaf name of the unmutated copy. Mutant ids are `m_...`, so it
/// cannot collide with a per-mutant workspace.
pub const baseline_workspace_name = "baseline";

/// Build the UNMUTATED workspace of a run: the same copy every mutant workspace
/// starts from, with no patch applied. The baseline runs here rather than in the
/// developer's tree, so "the tests pass without a mutation" is established in
/// exactly the environment mutants are judged in. A test that depends on
/// something the copy lacks then fails the baseline instead of being counted as
/// a kill of every mutant. `skips`, when given, receives what the copy left out.
pub fn createBaselineWorkspace(
    io: std.Io,
    arena: std.mem.Allocator,
    root_dir: std.Io.Dir,
    run_id: []const u8,
    cleanup_failures: *std.atomic.Value(u32),
    siblings: []const []const u8,
    skips: ?*CopySkips,
) !Workspace {
    // A sibling link of the same name would occupy the workspace's own path.
    try checkSiblingNames(siblings);
    return createWorkspace(io, arena, root_dir, root_dir, run_id, baseline_workspace_name, null, cleanup_failures, siblings, skips);
}

/// Build workspace `leaf` of run `run_id` as a copy of the run's `snapshot`
/// (`createSnapshot`), with `patch` applied when given: the baseline
/// (`baseline_workspace_name`), a selection preflight
/// (`preflight_workspace_name`) or a mutant (its id). Same lifecycle as
/// `createMutantWorkspace`.
pub fn createWorkspaceFromSnapshot(
    io: std.Io,
    arena: std.mem.Allocator,
    root_dir: std.Io.Dir,
    snapshot: std.Io.Dir,
    run_id: []const u8,
    leaf: []const u8,
    patch: ?Patch,
    cleanup_failures: *std.atomic.Value(u32),
    siblings: []const []const u8,
) !Workspace {
    try checkSiblingNames(siblings);
    return createWorkspace(io, arena, root_dir, snapshot, run_id, leaf, patch, cleanup_failures, siblings, null);
}

/// The mutated file of a workspace and its new content.
pub const Patch = struct { file: []const u8, bytes: []const u8 };

fn createWorkspace(
    io: std.Io,
    arena: std.mem.Allocator,
    root_dir: std.Io.Dir,
    source: std.Io.Dir,
    run_id: []const u8,
    leaf: []const u8,
    patch: ?Patch,
    cleanup_failures: *std.atomic.Value(u32),
    siblings: []const []const u8,
    skips: ?*CopySkips,
) !Workspace {
    const rel = try workspaceRoot(arena, run_id, leaf);
    if (config.pathEscapesRoot(io, root_dir, rel)) return error.WorkspaceCreateFailed;
    try root_dir.createDirPath(io, rel);
    // Unwind the on-disk workspace on ANY failure below. createDirPath just
    // materialized {rel}; the caller's deleteTree/cleanup defer is armed only
    // after this returns successfully, so without this a copyProjectTree /
    // containment / writeFile / openDir error would orphan a partial {leaf}
    // dir and leave it uncounted. A failed removal still bumps
    // cleanup_failures so the end-of-run warning stays truthful. errdefers unwind
    // in reverse, so the fd (closed just below) is released before this deleteTree.
    errdefer root_dir.deleteTree(io, rel) catch {
        _ = cleanup_failures.fetchAdd(1, .monotonic);
    };
    var dir = try root_dir.openDir(io, rel, .{});
    errdefer dir.close(io);

    // `project.workspace_siblings`: one link per entry in the run container, beside
    // every workspace of the run, so `../name` resolves from inside a copy. A sibling
    // worker may have placed it first, and the run-container deleteTree unlinks it
    // without following it.
    const run_base = try workspaceRunBase(arena, run_id);
    for (siblings) |entry| {
        const name = config.siblingName(entry) orelse return error.WorkspaceCreateFailed;
        const link = try arena.print("{s}/{s}", .{ run_base, name });
        root_dir.symLink(io, try siblingLinkTarget(arena, name), link, .{}) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return error.WorkspaceCreateFailed,
        };
    }

    try copyProjectTreeNoting(io, arena, source, dir, excludedCopyPath, skips);
    if (patch) |p| {
        // Refuses any symlinked component, so a link recreated by the copy can
        // never redirect the patched write.
        if (config.pathEscapesRoot(io, dir, p.file)) return error.WorkspaceCreateFailed;
        try writePatched(io, dir, p);
    }
    return .{ .rel = rel, .dir = dir };
}

/// Put the patched bytes at `p.file` in a workspace. The copy keeps the
/// source's permissions, so a read-only source is read-only in the workspace
/// too and could not be opened for writing: that made every mutant of it
/// `invalid`. The bytes go to a new file beside it, created with the copy's
/// permissions (the executable bit included), and that file is renamed over
/// the copy. A missing parent directory is created.
fn writePatched(io: std.Io, dir: std.Io.Dir, p: Patch) !void {
    const permissions: std.Io.File.Permissions = if (dir.statFile(io, p.file, .{ .follow_symlinks = false })) |st|
        st.permissions
    else |err| switch (err) {
        error.FileNotFound => .default_file,
        else => return err,
    };
    var atomic = try dir.createFileAtomic(io, p.file, .{ .permissions = permissions, .make_path = true, .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writePositionalAll(io, p.bytes, 0);
    try atomic.replace(io);
}
