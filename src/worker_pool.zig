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
    return arena.print(workspaces_parent ++ "/{s}", .{run_id});
}

/// The lock file of run `run_id`'s container: `{workspaces_parent}/{run_id}.lock`,
/// BESIDE the container rather than inside it, so it exists (and is held) before
/// the container does. A container is never visible without its lock already
/// held, which is what lets another run's sweep treat "lock can be taken" as
/// "owner is gone".
pub fn runLockPath(arena: std.mem.Allocator, run_id: []const u8) std.mem.Allocator.Error![]const u8 {
    return arena.print(workspaces_parent ++ "/{s}.lock", .{run_id});
}

/// One run's workspace container, held for the run's whole life through an
/// exclusive OS file lock (`flock` on POSIX, `LockFileEx` on Windows) on
/// `runLockPath`. The operating system releases the lock when the process ends
/// in any way, a crash or SIGKILL included, so "the lock can be taken" means
/// exactly "no live run owns this container". `sweepStaleRunContainers` relies
/// on that to remove only abandoned containers, never a sibling run's live one.
pub const RunContainer = struct {
    /// `workspaceRunBase(run_id)`, project-relative.
    rel: []const u8,
    /// `runLockPath(run_id)`, project-relative.
    lock_rel: []const u8,
    /// The held lock, or null where the filesystem does not support file locks.
    /// Without a lock the container is still created and removed as usual;
    /// another run's sweep then cannot tell it is live and leaves it alone.
    lock: ?std.Io.File,

    /// Create and lock run `run_id`'s container: first the lock file (taken
    /// exclusively), then the container directory, so no other run can see the
    /// directory before it is locked. Refuses a workspace parent reached through
    /// a symlink (`config.pathEscapesRoot`), like every workspace path.
    pub fn acquire(io: std.Io, arena: std.mem.Allocator, root_dir: std.Io.Dir, run_id: []const u8) !RunContainer {
        if (config.pathEscapesRoot(io, root_dir, workspaces_parent)) return error.WorkspaceCreateFailed;
        try root_dir.createDirPath(io, workspaces_parent);
        const rel = try workspaceRunBase(arena, run_id);
        const lock_rel = try runLockPath(arena, run_id);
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

/// Best-effort sweep of abandoned `run_*` workspace containers: those left by a
/// run that was interrupted (SIGINT, a crash, SIGKILL) before it removed its
/// own container, which otherwise accumulate one full-tree copy each. A
/// container is removed only when its owner is gone:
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
/// catch-ignored, so a sweep failure never affects the run; only `run_*`
/// directories are considered, so unrelated entries stay intact.
///
/// Deleting is all the sweep does, so it never follows a symlink: when any
/// component of the workspace parent is a symlink (a `.zig-cache` linked to a
/// shared cache outside the project), nothing is swept -- the `run_*` entries
/// there belong to whatever the link points at, not to this project.
pub fn sweepStaleRunContainers(io: std.Io, gpa: std.mem.Allocator, root_dir: std.Io.Dir, current_run_id: []const u8) void {
    if (config.pathEscapesRoot(io, root_dir, workspaces_parent)) return;
    var parent = root_dir.openDir(io, workspaces_parent, .{ .iterate = true }) catch return;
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
        if (!std.mem.startsWith(u8, entry.name, "run_")) continue;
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

    pub fn describe(reason: SkipReason) []const u8 {
        return switch (reason) {
            .excluded_directory => "cache, build-output or VCS directory",
            .absolute_symlink => "symlink with an absolute target",
            .escaping_symlink => "symlink to a path outside the project root",
            .special_file => "not a regular file",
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

/// Whether the symlink at project-relative `link_path` with target `target` can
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
///
/// A file whose path matches `copyExcluded` (a raw-prefix legacy filter owned by
/// the caller) is still skipped; an entry that escapes `src` by symlink is
/// rejected. `src` must be opened with `iterate = true`.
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
    const Copier = struct {
        io: std.Io,
        gpa: std.mem.Allocator,
        src: std.Io.Dir,
        dst: std.Io.Dir,
        skips: ?*CopySkips,
        fn file(self: @This(), path: []const u8) !void {
            try self.src.copyFile(path, self.dst, path, self.io, .{ .make_path = true });
        }
        fn dir(self: @This(), path: []const u8) !void {
            try self.dst.createDirPath(self.io, path);
        }
        fn link(self: @This(), path: []const u8, target: []const u8) !void {
            if (std.Io.Dir.path.dirname(path)) |parent| try self.dst.createDirPath(self.io, parent);
            try self.dst.symLink(self.io, target, path, .{});
        }
        fn skipped(self: @This(), path: []const u8, reason: SkipReason) !void {
            if (self.skips) |list| try list.note(self.gpa, path, reason);
        }
    };
    try walkCopyable(io, gpa, src, copyExcluded, Copier{ .io = io, .gpa = gpa, .src = src, .dst = dst, .skips = skips });
}

/// Visit exactly what `copyProjectTree` reproduces: descend into every directory
/// except `excluded_descent_dirs`, and report each directory, each regular file
/// and each in-project symlink that `copyExcluded` does not reject; everything
/// else is reported as skipped. An entry that escapes `src` by symlink is
/// rejected. Shared by the copy and by `hashProjectTree`, so the result-cache key
/// covers precisely what a mutant's workspace receives and the two can never
/// drift apart.
fn walkCopyable(
    io: std.Io,
    gpa: std.mem.Allocator,
    src: std.Io.Dir,
    copyExcluded: *const fn (path: []const u8) bool,
    visitor: anytype,
) !void {
    var walker = try src.walkSelectively(gpa);
    defer walker.deinit();
    var link_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    while (try walker.next(io)) |entry| {
        switch (entry.kind) {
            .directory => {
                // Descend only into non-excluded dirs: never enter the cache /
                // build output / VCS trees. This removes the sibling-teardown
                // race and the O(N^2) re-walk that a full `walk()` suffered.
                if (isExcludedDescentDir(entry.basename)) {
                    try visitor.skipped(entry.path, .excluded_directory);
                    continue;
                }
                if (!copyExcluded(entry.path)) try visitor.dir(entry.path);
                try walker.enter(io, entry);
            },
            .file => {
                if (copyExcluded(entry.path)) continue;
                if (config.pathEscapesRoot(io, src, entry.path)) return error.WorkspaceCreateFailed;
                try visitor.file(entry.path);
            },
            .sym_link => {
                if (copyExcluded(entry.path)) continue;
                const len = src.readLink(io, entry.path, &link_buf) catch return error.WorkspaceCreateFailed;
                const target = link_buf[0..len];
                if (linkSkipReason(entry.path, target)) |reason| {
                    try visitor.skipped(entry.path, reason);
                } else {
                    try visitor.link(entry.path, target);
                }
            },
            else => try visitor.skipped(entry.path, .special_file),
        }
    }
}

fn noneExcluded(_: []const u8) bool {
    return false;
}

/// Fold into `hasher` everything a workspace copy of `src` would contain (the
/// `walkCopyable` set), minus paths `skip` rejects, in sorted path order so the
/// digest is independent of directory iteration order:
///
/// - each regular file: its relative path (with `prefix` prepended) and the
///   SHA-256 of its content;
/// - each recreated symlink: its path and its target;
/// - each directory that would be EMPTY in the copy: its path. A directory with
///   content is already implied by the paths beneath it.
///
/// A file, link or empty directory that is added, removed or renamed, and a file
/// or link that is edited, changes the digest. `skip` exempts zentinel's own
/// output directories, which change on every run; their ancestors are not
/// treated as empty directories either, since zentinel itself creates them. Pass
/// `copyExcluded = null` for a tree that is linked rather than copied (a
/// workspace sibling), which still skips the excluded descent dirs.
pub fn hashProjectTree(
    io: std.Io,
    gpa: std.mem.Allocator,
    src: std.Io.Dir,
    copyExcluded: ?*const fn (path: []const u8) bool,
    skip: []const []const u8,
    prefix: []const u8,
    hasher: *std.crypto.hash.sha2.Sha256,
) !void {
    const Kind = enum { file, link, dir };
    const Item = struct { path: []const u8, kind: Kind, target: []const u8 = "" };
    const Collector = struct {
        gpa: std.mem.Allocator,
        items: *std.ArrayList(Item),
        /// Directories known to contain something the copy reproduces.
        occupied: *std.StringHashMapUnmanaged(void),
        skip: []const []const u8,

        fn isSkipped(self: @This(), path: []const u8) bool {
            for (self.skip) |skipped_dir| {
                if (skipped_dir.len == 0) continue;
                if (std.mem.eql(u8, path, skipped_dir)) return true;
                if (std.mem.startsWith(u8, path, skipped_dir) and path.len > skipped_dir.len and path[skipped_dir.len] == '/') return true;
            }
            return false;
        }
        /// Whether a skipped directory is `path` itself or lies beneath it.
        fn holdsSkipped(self: @This(), path: []const u8) bool {
            for (self.skip) |skipped_dir| {
                if (std.mem.startsWith(u8, skipped_dir, path) and skipped_dir.len > path.len and skipped_dir[path.len] == '/') return true;
            }
            return false;
        }
        fn add(self: @This(), native_path: []const u8, kind: Kind, target: []const u8) !void {
            const owned = try self.gpa.dupe(u8, native_path);
            errdefer self.gpa.free(owned);
            // The walker yields the platform's separator. The skip list, the
            // sort order and the digest use `/`, so a Windows path is rewritten;
            // on POSIX a backslash is an ordinary file-name byte and stays.
            if (std.Io.Dir.path.sep == '\\') std.mem.replaceScalar(u8, owned, '\\', '/');
            if (self.isSkipped(owned) or (kind == .dir and self.holdsSkipped(owned))) {
                self.gpa.free(owned);
                return;
            }
            // Reserve first: once the item is listed the caller frees its
            // strings, so nothing may fail after that.
            try self.items.ensureUnusedCapacity(self.gpa, 1);
            try self.occupied.ensureUnusedCapacity(self.gpa, 1);
            const owned_target = try self.gpa.dupe(u8, target);
            self.items.appendAssumeCapacity(.{ .path = owned, .kind = kind, .target = owned_target });
            // `owned` outlives the map (both are freed together by the caller).
            if (std.Io.Dir.path.dirname(owned)) |parent| self.occupied.putAssumeCapacity(parent, {});
        }
        fn file(self: @This(), path: []const u8) !void {
            try self.add(path, .file, "");
        }
        fn link(self: @This(), path: []const u8, target: []const u8) !void {
            try self.add(path, .link, target);
        }
        fn dir(self: @This(), path: []const u8) !void {
            try self.add(path, .dir, "");
        }
        fn skipped(_: @This(), _: []const u8, _: SkipReason) !void {}
    };
    var items: std.ArrayList(Item) = .empty;
    var occupied: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        occupied.deinit(gpa);
        for (items.items) |item| {
            gpa.free(item.path);
            gpa.free(item.target);
        }
        items.deinit(gpa);
    }
    try walkCopyable(io, gpa, src, copyExcluded orelse noneExcluded, Collector{ .gpa = gpa, .items = &items, .occupied = &occupied, .skip = skip });
    std.mem.sort(Item, items.items, {}, struct {
        fn lessThan(_: void, a: Item, b: Item) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);

    var numbuf: [20]u8 = undefined;
    var read_buf: [64 * 1024]u8 = undefined;
    var chunk: [64 * 1024]u8 = undefined;
    for (items.items) |item| {
        if (item.kind == .dir and occupied.contains(item.path)) continue;
        // A kind tag and length-prefixed fields keep the encoding injective.
        hasher.update(switch (item.kind) {
            .file => "F",
            .link => "L",
            .dir => "D",
        });
        const full_len = prefix.len + item.path.len;
        hasher.update(std.mem.print(&numbuf, "{d}", .{full_len}) catch unreachable);
        hasher.update("\n");
        hasher.update(prefix);
        hasher.update(item.path);

        switch (item.kind) {
            .dir => {},
            .link => {
                hasher.update(std.mem.print(&numbuf, "{d}", .{item.target.len}) catch unreachable);
                hasher.update("\n");
                hasher.update(item.target);
            },
            .file => {
                var file = try src.openFile(io, item.path, .{});
                defer file.close(io);
                var reader = file.reader(io, &read_buf);
                var content = std.crypto.hash.sha2.Sha256.init(.{});
                while (true) {
                    const n = try reader.interface.readSliceShort(&chunk);
                    content.update(chunk[0..n]);
                    if (n < chunk.len) break;
                }
                var digest: [32]u8 = undefined;
                content.final(&digest);
                hasher.update(&digest);
            },
        }
    }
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
    return createWorkspace(io, arena, root_dir, run_id, mutant_id, .{ .file = mutant_file, .bytes = patched }, cleanup_failures, siblings, null);
}

/// Workspace leaf name of the unmutated copy. Mutant ids are `m_...`, so it
/// cannot collide with a per-mutant workspace.
pub const baseline_workspace_name = "baseline";

/// Build the UNMUTATED workspace of a run: the same copy every mutant workspace
/// starts from, with no patch applied. The baseline and the selection preflight
/// run here rather than in the developer's tree, so "the tests pass without a
/// mutation" is established in exactly the environment mutants are judged in. A
/// test that depends on something the copy lacks then fails the baseline instead
/// of being counted as a kill of every mutant. `skips`, when given, receives what
/// the copy left out.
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
    for (siblings) |entry| {
        const name = config.siblingName(entry) orelse return error.WorkspaceCreateFailed;
        if (std.mem.eql(u8, name, baseline_workspace_name)) return error.WorkspaceCreateFailed;
    }
    return createWorkspace(io, arena, root_dir, run_id, baseline_workspace_name, null, cleanup_failures, siblings, skips);
}

const Patch = struct { file: []const u8, bytes: []const u8 };

fn createWorkspace(
    io: std.Io,
    arena: std.mem.Allocator,
    root_dir: std.Io.Dir,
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

    try copyProjectTreeNoting(io, arena, root_dir, dir, excludedCopyPath, skips);
    if (patch) |p| {
        // Refuses any symlinked component, so a link recreated by the copy can
        // never redirect the patched write.
        if (config.pathEscapesRoot(io, dir, p.file)) return error.WorkspaceCreateFailed;
        // Ensure the mutated file's parent dir exists before the patched write:
        // `writeFile` does not create parents, so a missing parent would otherwise
        // fail the write and misclassify a real mutant as `invalid`.
        if (std.Io.Dir.path.dirname(p.file)) |parent| try dir.createDirPath(io, parent);
        try dir.writeFile(io, .{ .sub_path = p.file, .data = p.bytes });
    }
    return .{ .rel = rel, .dir = dir };
}
