// Layer: deterministic_core
//
// Config-driven project model (docs/ARCHITECTURE.md lists "discovering source
// files" in the deterministic core). Provides pure glob matching and
// include/exclude eligibility, plus deterministic discovery of eligible source
// files over a directory. `zentinel run` derives the set of mutated files from
// these config rules rather than a hardcoded list.
const std = @import("std");

/// Match a project-relative `path` against a glob `pattern`. `*` matches any run
/// of characters within a single path segment; `**` matches zero or more whole
/// path segments. Nothing else is a wildcard (docs/CONFIG_SPEC.md).
///
/// Linear-time in practice: segments are compared left to right and a mismatch
/// rewinds only to the most recent `**`, which then absorbs one more segment
/// (the classic single-backtrack wildcard scan, O(pattern segments * path
/// segments) worst case). The earlier recursion retried every later `**` for
/// every suffix, which is exponential in the number of `**` segments. No
/// segment buffer is materialized, so a file nested arbitrarily deep is never
/// silently dropped from discovery.
pub fn matchGlob(pattern: []const u8, path: []const u8) bool {
    const p_done = pattern.len + 1;
    const s_done = path.len + 1;
    var pi: usize = 0;
    var si: usize = 0;
    var have_star = false;
    var star_next_pi: usize = 0;
    var star_si: usize = 0;
    while (si != s_done) {
        if (pi != p_done) {
            const pseg = segmentAt(pattern, pi);
            if (std.mem.eql(u8, pseg, "**")) {
                // Tentatively match zero segments; a later mismatch rewinds here.
                have_star = true;
                star_next_pi = nextSegment(pattern, pi);
                star_si = si;
                pi = star_next_pi;
                continue;
            }
            if (matchSegment(pseg, segmentAt(path, si))) {
                pi = nextSegment(pattern, pi);
                si = nextSegment(path, si);
                continue;
            }
        }
        if (!have_star) return false;
        star_si = nextSegment(path, star_si);
        si = star_si;
        pi = star_next_pi;
    }
    while (pi != p_done and std.mem.eql(u8, segmentAt(pattern, pi), "**")) pi = nextSegment(pattern, pi);
    return pi == p_done;
}

/// The `/`-delimited segment of `s` starting at byte offset `start`. Segments
/// mirror `std.mem.splitScalar`: `""` is one empty segment and `"a/"` is
/// `["a", ""]`.
fn segmentAt(s: []const u8, start: usize) []const u8 {
    const end = std.mem.findScalarPos(u8, s, start, '/') orelse s.len;
    return s[start..end];
}

/// Offset of the segment after the one at `start`, or `s.len + 1` (the
/// "no segments remain" sentinel) when that was the last one.
fn nextSegment(s: []const u8, start: usize) usize {
    const end = std.mem.findScalarPos(u8, s, start, '/') orelse return s.len + 1;
    return end + 1;
}

/// Match one segment: `*` in `pat` is always a wildcard for any run of
/// characters (including none). The wildcard is tested before the literal
/// comparison so a file name that itself contains `*` is still matched by a
/// pattern star instead of consuming it as a literal.
fn matchSegment(pat: []const u8, str: []const u8) bool {
    var pi: usize = 0;
    var si: usize = 0;
    var star_pi: ?usize = null;
    var star_si: usize = 0;
    while (si < str.len) {
        if (pi < pat.len and pat[pi] == '*') {
            star_pi = pi;
            star_si = si;
            pi += 1;
        } else if (pi < pat.len and pat[pi] == str[si]) {
            pi += 1;
            si += 1;
        } else if (star_pi) |sp| {
            pi = sp + 1;
            star_si += 1;
            si = star_si;
        } else {
            return false;
        }
    }
    while (pi < pat.len and pat[pi] == '*') pi += 1;
    return pi == pat.len;
}

/// A pattern with no wildcard names one file or one directory.
fn isLiteral(pattern: []const u8) bool {
    return std.mem.findScalar(u8, pattern, '*') == null;
}

fn isUnder(path: []const u8, dir: []const u8) bool {
    return path.len > dir.len and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/';
}

/// Whether an include or exclude `pattern` covers `path`: the glob matches, or
/// the pattern is a literal directory path and `path` lies beneath it. So
/// `exclude = ["src/gen"]` excludes `src/gen/a.zig`, where the glob alone would
/// match nothing and silently leave generated code in scope.
pub fn patternCovers(pattern: []const u8, path: []const u8) bool {
    if (matchGlob(pattern, path)) return true;
    return isLiteral(pattern) and isUnder(path, pattern);
}

/// A path is eligible when at least one include pattern covers it and no
/// exclude pattern does.
pub fn isEligible(path: []const u8, include: []const []const u8, exclude: []const []const u8) bool {
    var included = false;
    for (include) |pattern| {
        if (patternCovers(pattern, path)) {
            included = true;
            break;
        }
    }
    if (!included) return false;
    for (exclude) |pattern| {
        if (patternCovers(pattern, path)) return false;
    }
    return true;
}

/// Whether `pattern` excludes every path beneath directory `dir`: a literal
/// pattern naming `dir` or an ancestor, or a pattern ending in `**` that matches
/// `dir` (the trailing `**` then absorbs anything below).
fn excludesSubtree(pattern: []const u8, dir: []const u8) bool {
    if (isLiteral(pattern)) return std.mem.eql(u8, pattern, dir) or isUnder(dir, pattern);
    if (std.mem.eql(u8, pattern, "**") or std.mem.endsWith(u8, pattern, "/**")) return matchGlob(pattern, dir);
    return false;
}

/// Whether some path beneath directory `dir` could be covered by include
/// `pattern`. Segments before the first `**` pair one-to-one with directory
/// levels, so the answer needs no backtracking.
fn includeReaches(pattern: []const u8, dir: []const u8) bool {
    const p_done = pattern.len + 1;
    const d_done = dir.len + 1;
    var pi: usize = 0;
    var di: usize = 0;
    while (di != d_done) {
        // `dir` is deeper than the whole pattern: only a literal directory
        // include covers what lies below it.
        if (pi == p_done) return isLiteral(pattern);
        const pseg = segmentAt(pattern, pi);
        if (std.mem.eql(u8, pseg, "**")) return true;
        if (!matchSegment(pseg, segmentAt(dir, di))) return false;
        pi = nextSegment(pattern, pi);
        di = nextSegment(dir, di);
    }
    return pi != p_done or isLiteral(pattern);
}

/// Whether directory `dir` can hold an eligible file. Discovery descends only
/// into such directories, so an excluded tree (or one no include pattern can
/// reach) is never opened -- it costs nothing and cannot fail the walk.
pub fn mayHoldEligible(dir: []const u8, include: []const []const u8, exclude: []const []const u8) bool {
    for (exclude) |pattern| {
        if (excludesSubtree(pattern, dir)) return false;
    }
    for (include) |pattern| {
        if (includeReaches(pattern, dir)) return true;
    }
    return false;
}

fn lessThanPath(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Directory basenames whose entire subtree discovery never descends into, at
/// any depth and whatever `project.exclude` says: the build cache, the
/// build-output dir, and the VCS dir (docs/CONFIG_SPEC.md, Project Section).
/// Pruned by exact basename BEFORE entering, so a parallel run's transient
/// per-mutant workspaces under `.zig-cache` are never walked and the VCS/output
/// trees are never scanned. A sibling like `zig-outputs/` (basename
/// `zig-outputs`, not `zig-out`) is NOT pruned, matching
/// `worker_pool.excluded_descent_dirs`.
const excluded_descent_dirs = [_][]const u8{ ".zig-cache", "zig-out", ".git" };

fn isExcludedDescentDir(basename: []const u8) bool {
    for (excluded_descent_dirs) |name| {
        if (std.mem.eql(u8, basename, name)) return true;
    }
    return false;
}

/// Where and why a discovery walk stopped. `path` is the project-relative
/// directory that could not be read (`.` for the project root itself, empty
/// when the failing directory is not known).
pub const WalkFailure = struct {
    path: []const u8 = "",
    cause: anyerror = error.Unexpected,
};

pub const DiscoverError = error{WalkFailed} || std.mem.Allocator.Error;

/// A path that discovery leaves out on purpose and that the CLI names in a
/// note, so code is never left unmutated without a word.
pub const Skipped = struct {
    /// Project-relative, forward-slashed, raw bytes (see `displayPath`).
    path: []const u8,
    reason: Reason,

    pub const Reason = enum {
        /// A symbolic link to a `.zig` file or to a directory that may hold
        /// eligible sources. Discovery does not follow links.
        symlink,
        /// A file or directory whose path is not valid UTF-8. Mutant ids,
        /// reports and cache keys carry paths as UTF-8 text.
        not_utf8,
    };

    fn lessThan(_: void, a: Skipped, b: Skipped) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }
};

/// Result of `discoverReporting`.
pub const Discovery = struct {
    /// Eligible source files, sorted.
    files: [][]const u8,
    /// Paths left out on purpose, sorted by path.
    skipped: []Skipped,
};

/// `path` as printable text: unchanged when it is valid UTF-8, otherwise every
/// byte outside printable ASCII written as `\xNN`.
pub fn displayPath(arena: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error![]const u8 {
    if (std.unicode.utf8ValidateSlice(path)) return path;
    return std.fmt.allocPrint(arena, "{f}", .{std.ascii.hexEscape(path, .lower)});
}

/// The kind of a walked entry. Some file systems (XFS without `ftype`, some
/// FUSE mounts) report every directory entry as `.unknown`; such an entry is
/// classified with `lstat`, so a source file or directory is not dropped. Null
/// when the entry disappeared between listing and `lstat`.
pub fn entryKind(io: std.Io, entry: std.Io.Dir.Walker.Entry) std.Io.Dir.StatFileError!?std.Io.File.Kind {
    if (entry.kind != .unknown) return entry.kind;
    const stat = entry.dir.statFile(io, entry.basename, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    return stat.kind;
}

/// Whether the symbolic link `entry` points at a directory.
fn linksToDirectory(io: std.Io, entry: std.Io.Dir.Walker.Entry) bool {
    const stat = entry.dir.statFile(io, entry.basename, .{}) catch return false;
    return stat.kind == .directory;
}

/// Discover eligible `.zig` source files under `dir`, returned as forward-slashed
/// project-relative paths sorted lexicographically (deterministic).
///
/// Uses `walkSelectively` so a directory that cannot hold an eligible file is
/// pruned BEFORE descent rather than walked-then-filtered: the fixed
/// `.zig-cache`/`zig-out`/`.git` set, every tree `exclude` covers, and every
/// tree no `include` pattern reaches. The cache tree holds a parallel run's
/// transient per-mutant workspaces, so descending it both wastes work and
/// races sibling teardown; and an unreadable directory outside the source set
/// must not fail the walk. A directory that MAY hold eligible files and cannot
/// be read is an error (`error.WalkFailed`, details in `failure`), never a
/// silent skip: skipping it would leave code unmutated without saying so.
///
/// For the same reason, the two kinds of path discovery leaves out on purpose
/// are returned in `skipped` when they would otherwise be eligible: symbolic
/// links (to a `.zig` file, or to a directory that may hold eligible files),
/// which are never followed, and paths that are not valid UTF-8. An entry
/// whose type the file system does not report is classified with `lstat`.
pub fn discoverReporting(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    include: []const []const u8,
    exclude: []const []const u8,
    failure: *WalkFailure,
) DiscoverError!Discovery {
    var list: std.ArrayList([]const u8) = .empty;
    var skipped: std.ArrayList(Skipped) = .empty;
    var walker = dir.walkSelectively(arena) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        failure.* = .{ .path = ".", .cause = err };
        return error.WalkFailed;
    };
    defer walker.deinit();
    while (true) {
        const maybe_entry = walker.next(io) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            failure.* = .{ .path = "", .cause = err };
            return error.WalkFailed;
        };
        var entry = maybe_entry orelse break;
        entry.kind = (entryKind(io, entry) catch |err| {
            failure.* = .{ .path = try normalizeSlashes(arena, entry.path), .cause = err };
            return error.WalkFailed;
        }) orelse continue;
        switch (entry.kind) {
            .directory => {
                if (isExcludedDescentDir(entry.basename)) continue;
                const dir_path = try normalizeSlashes(arena, entry.path);
                if (!mayHoldEligible(dir_path, include, exclude)) continue;
                if (!std.unicode.utf8ValidateSlice(dir_path)) {
                    try skipped.append(arena, .{ .path = dir_path, .reason = .not_utf8 });
                    continue;
                }
                walker.enter(io, entry) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    failure.* = .{ .path = dir_path, .cause = err };
                    return error.WalkFailed;
                };
            },
            .sym_link => {
                const path = try normalizeSlashes(arena, entry.path);
                const names_source = std.mem.endsWith(u8, path, ".zig") and isEligible(path, include, exclude);
                const names_tree = !names_source and !isExcludedDescentDir(entry.basename) and
                    mayHoldEligible(path, include, exclude) and linksToDirectory(io, entry);
                if (names_source or names_tree) try skipped.append(arena, .{ .path = path, .reason = .symlink });
            },
            .file => {
                if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;
                const path = try normalizeSlashes(arena, entry.path);
                if (!isEligible(path, include, exclude)) continue;
                if (!std.unicode.utf8ValidateSlice(path)) {
                    try skipped.append(arena, .{ .path = path, .reason = .not_utf8 });
                    continue;
                }
                try list.append(arena, path);
            },
            else => {},
        }
    }
    std.mem.sort([]const u8, list.items, {}, lessThanPath);
    std.mem.sort(Skipped, skipped.items, {}, Skipped.lessThan);
    return .{ .files = try list.toOwnedSlice(arena), .skipped = try skipped.toOwnedSlice(arena) };
}

/// `discoverReporting` for callers that do not report skipped paths.
pub fn discoverDetailed(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    include: []const []const u8,
    exclude: []const []const u8,
    failure: *WalkFailure,
) DiscoverError![][]const u8 {
    return (try discoverReporting(arena, io, dir, include, exclude, failure)).files;
}

/// `discoverDetailed` for callers that only need the underlying error.
pub fn discover(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    include: []const []const u8,
    exclude: []const []const u8,
) ![][]const u8 {
    var failure: WalkFailure = .{};
    return discoverDetailed(arena, io, dir, include, exclude, &failure) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.WalkFailed => failure.cause,
    };
}

/// Project-relative paths use `/`. Only a platform whose native separator is
/// `\` needs rewriting; on POSIX a backslash is an ordinary file-name byte, and
/// rewriting it would point at a path that does not exist.
fn normalizeSlashes(arena: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error![]const u8 {
    const out = try arena.dupe(u8, s);
    if (std.Io.Dir.path.sep != '\\') return out;
    for (out) |*c| {
        if (c.* == '\\') c.* = '/';
    }
    return out;
}

/// Canonical project-relative form of a user-supplied path: `/` separators (a
/// `\` is rewritten only where it is the platform separator), no `.` segments
/// and no empty segments. `./src/a.zig`, `src//a.zig` and `src/a.zig` are one
/// path, and discovery emits the last form.
pub fn canonicalRelativePath(arena: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error![]const u8 {
    const slashed = try normalizeSlashes(arena, raw);
    var out: std.ArrayList(u8) = .empty;
    // An absolute path stays absolute (and so matches no project-relative path).
    if (slashed.len > 0 and slashed[0] == '/') try out.append(arena, '/');
    var it = std.mem.tokenizeScalar(u8, slashed, '/');
    var first = true;
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (!first) try out.append(arena, '/');
        try out.appendSlice(arena, seg);
        first = false;
    }
    return out.toOwnedSlice(arena);
}

/// Split a NUL-separated path list (`git ... -z`) into its non-empty entries.
/// NUL is the one byte a path cannot contain, so this is exact for every file
/// name -- spaces, quotes, newlines and non-ASCII bytes included -- where a
/// newline-separated listing needs git's C-style quoting undone.
pub fn splitNulPaths(arena: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, bytes, 0);
    while (it.next()) |entry| {
        if (entry.len == 0) continue;
        try list.append(arena, try arena.dupe(u8, entry));
    }
    return list.toOwnedSlice(arena);
}
