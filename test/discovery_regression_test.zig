//! Regression tests for source discovery: glob matching, literal directory
//! patterns, pruning before descent, and path canonicalisation.
const std = @import("std");
const builtin = @import("builtin");
const zentinel = @import("zentinel");

const pm = zentinel.project_model;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

// --- Source discovery -----------------------------------------------------------

fn repeated(a: std.mem.Allocator, unit: []const u8, count: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..count) |_| try out.appendSlice(a, unit);
    return out.toOwnedSlice(a);
}

test "glob matching stays fast with many ** segments" {
    // 24 `**` segments against a 40-segment path that does not match: the
    // recursive matcher explored every split (exponential); the iterative one
    // backtracks to a single saved position.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const stars = try repeated(a, "**/", 24);
    const pattern = try std.mem.concat(a, u8, &.{ stars, "nomatch.zig" });
    const matching = try std.mem.concat(a, u8, &.{ stars, "file.zig" });
    const path = try std.mem.concat(a, u8, &.{ try repeated(a, "a/", 40), "file.zig" });
    const io = std.testing.io;
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    try expect(!pm.matchGlob(pattern, path));
    try expect(pm.matchGlob(matching, path));
    const elapsed_ns = start.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.nanoseconds;
    try expect(elapsed_ns < 5 * std.time.ns_per_s);
}

test "a * in the pattern matches a path segment that itself contains *" {
    try expect(pm.matchGlob("src/*a.zig", "src/*ba.zig"));
    try expect(pm.matchGlob("src/*.zig", "src/*.zig"));
    try expect(!pm.matchGlob("src/*a.zig", "src/*bc.zig"));
}

test "a literal directory pattern covers the directory's whole subtree" {
    const include = [_][]const u8{"src/**/*.zig"};
    for ([_][]const u8{ "src/gen", "src/gen/**" }) |pattern| {
        const exclude = [_][]const u8{pattern};
        try expect(!pm.isEligible("src/gen/a.zig", &include, &exclude));
        try expect(!pm.isEligible("src/gen/deep/b.zig", &include, &exclude));
        try expect(pm.isEligible("src/main.zig", &include, &exclude));
        // A sibling that only shares the prefix is not covered.
        try expect(pm.isEligible("src/generic.zig", &include, &exclude));
    }
    // A literal include names a directory the same way.
    const dir_include = [_][]const u8{"src"};
    try expect(pm.isEligible("src/a/b.zig", &dir_include, &.{}));
    try expect(!pm.isEligible("lib/a.zig", &dir_include, &.{}));
}

test "mayHoldEligible prunes excluded and unreachable directories before descent" {
    const include = [_][]const u8{"src/**/*.zig"};
    const exclude = [_][]const u8{ "src/gen/**", "src/vendor" };
    try expect(pm.mayHoldEligible("src", &include, &exclude));
    try expect(pm.mayHoldEligible("src/core", &include, &exclude));
    try expect(!pm.mayHoldEligible("src/gen", &include, &exclude));
    try expect(!pm.mayHoldEligible("src/gen/deep", &include, &exclude));
    try expect(!pm.mayHoldEligible("src/vendor", &include, &exclude));
    // No include pattern reaches these trees.
    try expect(!pm.mayHoldEligible("docs", &include, &exclude));
    try expect(!pm.mayHoldEligible("node_modules/x", &include, &exclude));
}

test "discovery does not open a directory it cannot hold eligible files in" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/gen");
    try tmp.dir.createDirPath(io, "private");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = "pub const a = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/gen/g.zig", .data = "pub const g = 1;\n" });

    const none = std.Io.File.Permissions.fromMode(0);
    try tmp.dir.setFilePermissions(io, "src/gen", none, .{});
    try tmp.dir.setFilePermissions(io, "private", none, .{});
    defer {
        // Restore so cleanup can remove the tree.
        const rwx = std.Io.File.Permissions.fromMode(0o755);
        tmp.dir.setFilePermissions(io, "src/gen", rwx, .{}) catch {};
        tmp.dir.setFilePermissions(io, "private", rwx, .{}) catch {};
    }
    // A privileged user reads a mode-000 directory anyway, so the restriction
    // proves nothing there.
    if (tmp.dir.openDir(io, "private", .{ .iterate = true })) |opened| {
        var d = opened;
        d.close(io);
        return error.SkipZigTest;
    } else |_| {}

    const include = [_][]const u8{"src/**/*.zig"};
    const exclude = [_][]const u8{"src/gen/**"};
    const files = try pm.discover(a, io, tmp.dir, &include, &exclude);
    try expectEqual(@as(usize, 1), files.len);
    try expectEqualStrings("src/a.zig", files[0]);

    // A directory that may hold eligible files and cannot be read is an error
    // naming it, never a silent skip.
    var failure: pm.WalkFailure = .{};
    try expectError(error.WalkFailed, pm.discoverDetailed(a, io, tmp.dir, &include, &.{}, &failure));
    try expectEqualStrings("src/gen", failure.path);
}

test "a POSIX file name containing a backslash is discovered under its real name" {
    if (std.Io.Dir.path.sep == '\\') return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/we\\ird.zig", .data = "pub const x = 1;\n" });

    const include = [_][]const u8{"src/**/*.zig"};
    const files = try pm.discover(a, io, tmp.dir, &include, &.{});
    try expectEqual(@as(usize, 1), files.len);
    try expectEqualStrings("src/we\\ird.zig", files[0]);
    // The discovered path must be readable as returned.
    const bytes = try tmp.dir.readFileAlloc(io, files[0], a, std.Io.Limit.limited(1024));
    try expectEqualStrings("pub const x = 1;\n", bytes);
}

test "user-supplied scope paths are canonicalised and NUL-separated git output is split" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectEqualStrings("src/a.zig", try pm.canonicalRelativePath(a, "./src//a.zig"));
    try expectEqualStrings("src/a.zig", try pm.canonicalRelativePath(a, "src/./a.zig"));
    try expectEqualStrings("src", try pm.canonicalRelativePath(a, "src/"));

    // `git ... -z` output: verbatim names (spaces, quotes, non-ASCII), no C-quoting.
    const paths = try pm.splitNulPaths(a, "src/a b.zig\x00src/caf\xc3\xa9.zig\x00src/q\"uote.zig\x00");
    try expectEqual(@as(usize, 3), paths.len);
    try expectEqualStrings("src/a b.zig", paths[0]);
    try expectEqualStrings("src/caf\xc3\xa9.zig", paths[1]);
    try expectEqualStrings("src/q\"uote.zig", paths[2]);
    try expectEqual(@as(usize, 0), (try pm.splitNulPaths(a, "")).len);
}

// Symlinked `.zig` files and directories were skipped without a word, so code
// behind a link went unmutated silently. They are still not followed, but each
// one that would otherwise be eligible is reported for the CLI to name.
test "regression: a symlinked source file or source directory is reported as skipped" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // symlinks need privileges
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src/real");
    try tmp.dir.createDirPath(io, "src/gen");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/real/a.zig", .data = "pub const x = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "n\n" });
    try tmp.dir.symLink(io, "real/a.zig", "src/link.zig", .{});
    try tmp.dir.symLink(io, "real", "src/linked_dir", .{ .is_directory = true });
    try tmp.dir.symLink(io, "missing.zig", "src/dangling.zig", .{});
    // Not reported: not a source, excluded, or outside every include pattern.
    try tmp.dir.symLink(io, "../notes.txt", "src/notes.txt", .{});
    try tmp.dir.symLink(io, "../real/a.zig", "src/gen/skip.zig", .{});
    try tmp.dir.symLink(io, "src/real", "outside", .{ .is_directory = true });

    const include = [_][]const u8{"src/**/*.zig"};
    const exclude = [_][]const u8{"src/gen"};
    var failure: pm.WalkFailure = .{};
    const found = try pm.discoverReporting(a, io, tmp.dir, &include, &exclude, &failure);
    try expectEqual(@as(usize, 1), found.files.len);
    try expectEqualStrings("src/real/a.zig", found.files[0]);
    try expectEqual(@as(usize, 3), found.skipped.len);
    try expectEqualStrings("src/dangling.zig", found.skipped[0].path);
    try expectEqualStrings("src/link.zig", found.skipped[1].path);
    try expectEqualStrings("src/linked_dir", found.skipped[2].path);
    for (found.skipped) |skip| try expectEqual(pm.Skipped.Reason.symlink, skip.reason);
}

// Mutant ids, reports and cache keys carry paths as UTF-8 text; a file name
// that is not valid UTF-8 was discovered anyway and broke every report that
// named it. It is skipped and reported instead.
test "regression: a source path that is not valid UTF-8 is skipped and reported" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // names are WTF-16 there
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/ok.zig", .data = "pub const x = 1;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/caf\xc3\xa9.zig", .data = "pub const x = 1;\n" });
    // A file system that only stores UTF-8 names (APFS) refuses these.
    tmp.dir.writeFile(io, .{ .sub_path = "src/caf\xe9.zig", .data = "pub const x = 1;\n" }) catch return error.SkipZigTest;
    try tmp.dir.createDirPath(io, "src/d\xff");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/d\xff/inner.zig", .data = "pub const x = 1;\n" });

    const include = [_][]const u8{"src/**/*.zig"};
    var failure: pm.WalkFailure = .{};
    const found = try pm.discoverReporting(a, io, tmp.dir, &include, &.{}, &failure);
    try expectEqual(@as(usize, 2), found.files.len);
    try expectEqualStrings("src/caf\xc3\xa9.zig", found.files[0]);
    try expectEqualStrings("src/ok.zig", found.files[1]);
    try expectEqual(@as(usize, 2), found.skipped.len);
    try expectEqualStrings("src/caf\xe9.zig", found.skipped[0].path);
    try expectEqualStrings("src/d\xff", found.skipped[1].path);
    for (found.skipped) |skip| try expectEqual(pm.Skipped.Reason.not_utf8, skip.reason);

    // The CLI names them escaped; valid UTF-8 is shown as is.
    try expectEqualStrings("src/caf\\xe9.zig", try pm.displayPath(a, found.skipped[0].path));
    try expectEqualStrings("src/d\\xff", try pm.displayPath(a, found.skipped[1].path));
    try expectEqualStrings("src/caf\xc3\xa9.zig", try pm.displayPath(a, found.files[0]));
}

// Some file systems (XFS without `ftype`, some FUSE mounts) report every
// directory entry as DT_UNKNOWN. Discovery kept only entries reported as files
// or directories, so on such a mount it found no sources at all.
test "regression: a directory entry of unknown type is classified with lstat" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // symlinks need privileges
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "dir");
    try tmp.dir.writeFile(io, .{ .sub_path = "file.zig", .data = "pub const x = 1;\n" });
    try tmp.dir.symLink(io, "file.zig", "link.zig", .{});

    const cases = [_]struct { name: [:0]const u8, kind: ?std.Io.File.Kind }{
        .{ .name = "file.zig", .kind = .file },
        .{ .name = "dir", .kind = .directory },
        .{ .name = "link.zig", .kind = .sym_link },
        .{ .name = "gone.zig", .kind = null },
    };
    for (cases) |case| {
        const entry: std.Io.Dir.Walker.Entry = .{ .dir = tmp.dir, .basename = case.name, .path = case.name, .kind = .unknown };
        try expectEqual(case.kind, try pm.entryKind(io, entry));
    }
    // A reported kind is taken as is.
    const reported: std.Io.Dir.Walker.Entry = .{ .dir = tmp.dir, .basename = "dir", .path = "dir", .kind = .file };
    try expectEqual(@as(?std.Io.File.Kind, .file), try pm.entryKind(io, reported));
}
