//! Regression tests for workspace fidelity: a per-mutant workspace has to be a
//! copy in which the project's tests behave as they do in the project, or every
//! mutant fails there for a reason unrelated to its mutation and is reported
//! `killed`. Covers what the copy reproduces (symlinks that stay inside the
//! project, empty directories), what it deliberately leaves out, the unmutated
//! baseline workspace, and the result-cache key that must cover the same set.
const std = @import("std");
const builtin = @import("builtin");
const zentinel = @import("zentinel");

const wp = zentinel.worker_pool;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Symlinks need privileges on Windows and do not exist on WASI.
const symlinks_available = switch (builtin.os.tag) {
    .windows, .wasi => false,
    else => true,
};

fn kindOf(io: std.Io, dir: std.Io.Dir, path: []const u8) ?std.Io.File.Kind {
    const st = dir.statFile(io, path, .{ .follow_symlinks = false }) catch return null;
    return st.kind;
}

fn treeDigest(io: std.Io, gpa: std.mem.Allocator, dir: std.Io.Dir, skip: []const []const u8) ![32]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    try wp.hashProjectTree(io, gpa, dir, wp.excludedCopyPath, skip, "", &h);
    var out: [32]u8 = undefined;
    h.final(&out);
    return out;
}

// --- linkSkipReason -----------------------------------------------------------

test "a relative link is reproducible exactly when its target stays inside the project" {
    // Stays inside, from the link's own directory.
    try expectEqual(@as(?wp.SkipReason, null), wp.linkSkipReason("testdata", "shared"));
    try expectEqual(@as(?wp.SkipReason, null), wp.linkSkipReason("a/b/link", "../c/file.txt"));
    try expectEqual(@as(?wp.SkipReason, null), wp.linkSkipReason("a/b/link", "../../top.txt"));
    try expectEqual(@as(?wp.SkipReason, null), wp.linkSkipReason("a/link", "./x/../y"));
    try expectEqual(@as(?wp.SkipReason, null), wp.linkSkipReason("link", "."));

    // Leaves the root, however it gets there.
    try expectEqual(@as(?wp.SkipReason, .escaping_symlink), wp.linkSkipReason("link", ".."));
    try expectEqual(@as(?wp.SkipReason, .escaping_symlink), wp.linkSkipReason("link", "../sibling"));
    try expectEqual(@as(?wp.SkipReason, .escaping_symlink), wp.linkSkipReason("a/link", "../../sibling/x"));
    // Climbs out and back in: lexically that passes through a directory that
    // is not the project root in a copy.
    try expectEqual(@as(?wp.SkipReason, .escaping_symlink), wp.linkSkipReason("a/link", "../../proj/a/x"));

    // Absolute targets keep pointing at the original location from a copy.
    try expectEqual(@as(?wp.SkipReason, .absolute_symlink), wp.linkSkipReason("link", "/etc/hosts"));
    try expectEqual(@as(?wp.SkipReason, .absolute_symlink), wp.linkSkipReason("a/link", "/home/dev/proj/a/x"));
}

// --- The copy -----------------------------------------------------------------

test "regression: the workspace copy recreates in-project symlinks instead of dropping them" {
    if (!symlinks_available) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // `testdata -> shared` (a directory link) and `src/limit.txt ->
    // ../shared/limit.txt` (a file link). The copy used to take regular files
    // only, so a test reading `testdata/limit.txt` passed in the project and
    // failed with FileNotFound in every mutant workspace.
    try tmp.dir.createDirPath(io, "proj/shared");
    try tmp.dir.createDirPath(io, "proj/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/shared/limit.txt", .data = "7\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.zig", .data = "pub const x = 1;\n" });
    try tmp.dir.symLink(io, "shared", "proj/testdata", .{});
    try tmp.dir.symLink(io, "../shared/limit.txt", "proj/src/limit.txt", .{});
    try tmp.dir.symLink(io, "missing-target", "proj/dangling", .{});

    var src = try tmp.dir.openDir(io, "proj", .{ .iterate = true });
    defer src.close(io);
    try tmp.dir.createDirPath(io, "out");
    var dst = try tmp.dir.openDir(io, "out", .{});
    defer dst.close(io);

    try wp.copyProjectTree(io, a, src, dst, wp.excludedCopyPath);

    // Recreated as links, with their targets verbatim...
    try expectEqual(@as(?std.Io.File.Kind, .sym_link), kindOf(io, dst, "testdata"));
    try expectEqual(@as(?std.Io.File.Kind, .sym_link), kindOf(io, dst, "src/limit.txt"));
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try expectEqualStrings("shared", buf[0..try dst.readLink(io, "testdata", &buf)]);
    try expectEqualStrings("../shared/limit.txt", buf[0..try dst.readLink(io, "src/limit.txt", &buf)]);
    // ...so they resolve to the COPY's files, not back into the project.
    try expectEqualStrings("7\n", try dst.readFileAlloc(io, "testdata/limit.txt", a, .limited(64)));
    try expectEqualStrings("7\n", try dst.readFileAlloc(io, "src/limit.txt", a, .limited(64)));
    try dst.writeFile(io, .{ .sub_path = "shared/limit.txt", .data = "8\n" });
    try expectEqualStrings("8\n", try dst.readFileAlloc(io, "testdata/limit.txt", a, .limited(64)));
    try expectEqualStrings("7\n", try src.readFileAlloc(io, "shared/limit.txt", a, .limited(64)));
    // A link that dangles in the project dangles the same way in the copy.
    try expectEqual(@as(?std.Io.File.Kind, .sym_link), kindOf(io, dst, "dangling"));
}

test "regression: the workspace copy recreates empty directories" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    // A test that writes into `out_tmp/` or merely checks that it exists passed
    // in the project and failed in every workspace: only files were copied, so
    // a directory without files never appeared.
    try tmp.dir.createDirPath(io, "proj/out_tmp");
    try tmp.dir.createDirPath(io, "proj/deep/empty/leaf");
    try tmp.dir.createDirPath(io, "proj/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.zig", .data = "pub const x = 1;\n" });

    var src = try tmp.dir.openDir(io, "proj", .{ .iterate = true });
    defer src.close(io);
    try tmp.dir.createDirPath(io, "out");
    var dst = try tmp.dir.openDir(io, "out", .{});
    defer dst.close(io);

    try wp.copyProjectTree(io, a, src, dst, wp.excludedCopyPath);

    try expectEqual(@as(?std.Io.File.Kind, .directory), kindOf(io, dst, "out_tmp"));
    try expectEqual(@as(?std.Io.File.Kind, .directory), kindOf(io, dst, "deep/empty/leaf"));
    try expectEqual(@as(?std.Io.File.Kind, .file), kindOf(io, dst, "src/main.zig"));
}

test "the copy leaves out links that would not mean the same thing in a copy, and says so" {
    if (!symlinks_available) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.txt", .data = "s\n" });
    try tmp.dir.createDirPath(io, "proj/src");
    try tmp.dir.createDirPath(io, "proj/.git");
    try tmp.dir.createDirPath(io, "proj/vendor/zig-out");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.zig", .data = "pub const x = 1;\n" });
    try tmp.dir.symLink(io, "../outside", "proj/escape", .{});
    try tmp.dir.symLink(io, "/", "proj/src/abs", .{});

    var src = try tmp.dir.openDir(io, "proj", .{ .iterate = true });
    defer src.close(io);
    try tmp.dir.createDirPath(io, "out");
    var dst = try tmp.dir.openDir(io, "out", .{});
    defer dst.close(io);

    var skips: wp.CopySkips = .{};
    try wp.copyProjectTreeNoting(io, a, src, dst, wp.excludedCopyPath, &skips);

    // Neither link exists in the copy: from there `../outside` would resolve to
    // a different directory, and an absolute target ignores the copy entirely.
    try expectEqual(@as(?std.Io.File.Kind, null), kindOf(io, dst, "escape"));
    try expectEqual(@as(?std.Io.File.Kind, null), kindOf(io, dst, "src/abs"));
    try expectEqual(@as(?std.Io.File.Kind, null), kindOf(io, dst, ".git"));
    try expectEqual(@as(?std.Io.File.Kind, null), kindOf(io, dst, "vendor/zig-out"));
    try expectEqual(@as(?std.Io.File.Kind, .directory), kindOf(io, dst, "vendor"));

    // Everything left out is reported, in path order, with its reason.
    try expectEqual(@as(usize, 4), skips.total);
    const entries = skips.sorted();
    try expectEqual(@as(usize, 4), entries.len);
    try expectEqualStrings(".git", entries[0].path);
    try expectEqual(wp.SkipReason.excluded_directory, entries[0].reason);
    try expectEqualStrings("escape", entries[1].path);
    try expectEqual(wp.SkipReason.escaping_symlink, entries[1].reason);
    try expectEqualStrings("src/abs", entries[2].path);
    try expectEqual(wp.SkipReason.absolute_symlink, entries[2].reason);
    try expectEqualStrings("vendor/zig-out", entries[3].path);
    try expectEqual(wp.SkipReason.excluded_directory, entries[3].reason);
}

test "the record of what a copy left out is bounded but still counts everything" {
    if (!symlinks_available) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj");
    const wanted = wp.CopySkips.max_recorded + 9;
    for (0..wanted) |i| {
        try tmp.dir.symLink(io, "/", try std.fmt.allocPrint(a, "proj/abs{d}", .{i}), .{});
    }
    var src = try tmp.dir.openDir(io, "proj", .{ .iterate = true });
    defer src.close(io);
    try tmp.dir.createDirPath(io, "out");
    var dst = try tmp.dir.openDir(io, "out", .{});
    defer dst.close(io);

    var skips: wp.CopySkips = .{};
    try wp.copyProjectTreeNoting(io, a, src, dst, wp.excludedCopyPath, &skips);
    try expectEqual(wanted, skips.total);
    try expectEqual(wp.CopySkips.max_recorded, skips.entries.items.len);
}

// --- The unmutated baseline workspace -------------------------------------------

test "createBaselineWorkspace builds the same copy a mutant gets, without a patch" {
    if (!symlinks_available) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "shared");
    try tmp.dir.createDirPath(io, "scratch");
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "shared/limit.txt", .data = "7\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "pub const x = 1;\n" });
    try tmp.dir.symLink(io, "shared", "testdata", .{});

    var cleanup_failures = std.atomic.Value(u32).init(0);
    const run_id = "run_b1000000000000000000";
    var skips: wp.CopySkips = .{};
    const base = try wp.createBaselineWorkspace(io, a, tmp.dir, run_id, &cleanup_failures, &.{}, &skips);
    defer base.dir.close(io);
    const mutant = try wp.createMutantWorkspace(io, a, tmp.dir, run_id, "m_b1aaaaaaaaaaaaaaaaaaaaaa", "src/main.zig", "pub const x = 2;\n", &cleanup_failures, &.{});
    defer mutant.dir.close(io);

    try expectEqualStrings(try wp.workspaceRoot(a, run_id, wp.baseline_workspace_name), base.rel);
    // The baseline copy is unmutated; the mutant copy differs in the patch only.
    try expectEqualStrings("pub const x = 1;\n", try base.dir.readFileAlloc(io, "src/main.zig", a, .limited(64)));
    try expectEqualStrings("pub const x = 2;\n", try mutant.dir.readFileAlloc(io, "src/main.zig", a, .limited(64)));
    for ([_]std.Io.Dir{ base.dir, mutant.dir }) |ws| {
        try expectEqualStrings("7\n", try ws.readFileAlloc(io, "testdata/limit.txt", a, .limited(64)));
        try expectEqual(@as(?std.Io.File.Kind, .directory), kindOf(io, ws, "scratch"));
    }
    // The developer's tree is untouched.
    try expectEqualStrings("pub const x = 1;\n", try tmp.dir.readFileAlloc(io, "src/main.zig", a, .limited(64)));
}

test "createBaselineWorkspace refuses a sibling that would occupy the workspace's own path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/baseline");
    try tmp.dir.createDirPath(io, "repo/proj");
    var root = try tmp.dir.openDir(io, "repo/proj", .{ .iterate = true });
    defer root.close(io);

    var cleanup_failures = std.atomic.Value(u32).init(0);
    const result = wp.createBaselineWorkspace(io, a, root, "run_b2000000000000000000", &cleanup_failures, &.{"../baseline"}, null);
    try std.testing.expectError(error.WorkspaceCreateFailed, result);
}

// --- The cache key covers what the copy reproduces --------------------------------

test "regression: the workspace-inputs hash changes when a link or an empty directory changes" {
    if (!symlinks_available) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a");
    try tmp.dir.createDirPath(io, "b");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/data.txt", .data = "A\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b/data.txt", .data = "B\n" });
    try tmp.dir.symLink(io, "a", "current", .{});

    const base = try treeDigest(io, gpa, tmp.dir, &.{});
    try expectEqual(base, try treeDigest(io, gpa, tmp.dir, &.{}));

    // Retargeting a link changes what the tests read through it, with no file
    // edited. Hashing regular files only served the stale verdict.
    try tmp.dir.deleteFile(io, "current");
    try tmp.dir.symLink(io, "b", "current", .{});
    const retargeted = try treeDigest(io, gpa, tmp.dir, &.{});
    try expect(!std.mem.eql(u8, &base, &retargeted));

    // An empty directory appearing is a change the copy reproduces.
    try tmp.dir.createDirPath(io, "scratch");
    const with_dir = try treeDigest(io, gpa, tmp.dir, &.{});
    try expect(!std.mem.eql(u8, &retargeted, &with_dir));

    // Removing the link is a change too.
    try tmp.dir.deleteFile(io, "current");
    const without_link = try treeDigest(io, gpa, tmp.dir, &.{});
    try expect(!std.mem.eql(u8, &with_dir, &without_link));
}

test "the workspace-inputs hash ignores zentinel's own output directories and their parents" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "pub const x = 1;\n" });
    const skip = [_][]const u8{ "build/cache", "reports/zentinel" };

    const before = try treeDigest(io, gpa, tmp.dir, &skip);

    // The first run creates the report and cache directories (and their
    // parents). If that changed the key, the second run could never reuse the
    // first run's results.
    try tmp.dir.createDirPath(io, "build/cache/results");
    try tmp.dir.writeFile(io, .{ .sub_path = "build/cache/results/r1.json", .data = "{}" });
    try tmp.dir.createDirPath(io, "reports/zentinel");
    try tmp.dir.writeFile(io, .{ .sub_path = "reports/zentinel/report.json", .data = "{}" });
    try expectEqual(before, try treeDigest(io, gpa, tmp.dir, &skip));

    // A real input next to them still counts.
    try tmp.dir.writeFile(io, .{ .sub_path = "reports/notes.txt", .data = "n\n" });
    const after = try treeDigest(io, gpa, tmp.dir, &skip);
    try expect(!std.mem.eql(u8, &before, &after));
}

test "the workspace-inputs hash does not depend on whether a directory is implied or listed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // `a/` holding only `a/f` and a tree where `a/f` is replaced by an empty
    // `a/f/` directory must not collide, and a non-empty directory must hash
    // like the same tree with the directory entry merely implied.
    var one = std.testing.tmpDir(.{ .iterate = true });
    defer one.cleanup();
    try one.dir.createDirPath(io, "a");
    try one.dir.writeFile(io, .{ .sub_path = "a/f", .data = "" });

    var two = std.testing.tmpDir(.{ .iterate = true });
    defer two.cleanup();
    try two.dir.createDirPath(io, "a/f");

    const file_digest = try treeDigest(io, gpa, one.dir, &.{});
    const dir_digest = try treeDigest(io, gpa, two.dir, &.{});
    try expect(!std.mem.eql(u8, &file_digest, &dir_digest));
}

// --- The run snapshot -----------------------------------------------------------

fn snapshotHas(io: std.Io, snap: std.Io.Dir, path: []const u8) bool {
    return kindOf(io, snap, path) != null;
}

test "regression: the run snapshot leaves zentinel's outputs out and its digest describes exactly what it holds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "pub const x = 1;\n" });
    // `report.output_dir = "reports"`: a test reading reports/limit.txt used to
    // see it in every workspace while the cache key ignored it, so editing it
    // served a stale verdict.
    try tmp.dir.createDirPath(io, "reports");
    try tmp.dir.writeFile(io, .{ .sub_path = "reports/limit.txt", .data = "5\n" });
    try tmp.dir.createDirPath(io, "reports-old");
    try tmp.dir.writeFile(io, .{ .sub_path = "reports-old/keep.txt", .data = "k\n" });
    // `--output ci.json`, and a temporary file a write of it left behind.
    try tmp.dir.writeFile(io, .{ .sub_path = "ci.json", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci.json.1a2b.tmp", .data = "{" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci.jsonl", .data = "not ours\n" });
    // Names that extend the output's with a dot are the project's: `--output
    // build` used to drop `build.zig` from every workspace.
    for ([_][]const u8{ "ci.json.txt", "ci.json.tmp", "ci.json.notes.tmp", "ci.json.1a2b" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "not ours\n" });
    }
    // A discovered source under an output directory is still copied.
    try tmp.dir.createDirPath(io, "gen");
    try tmp.dir.writeFile(io, .{ .sub_path = "gen/table.zig", .data = "pub const t = 0;\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "gen/other.txt", .data = "o\n" });
    try tmp.dir.createDirPath(io, "scratch");

    const options: wp.SnapshotOptions = .{
        .output_dirs = &.{ "reports", "gen" },
        .output_files = &.{"ci.json"},
        .required = &.{ "src/main.zig", "gen/table.zig" },
    };
    const first = try wp.createSnapshot(io, a, tmp.dir, "run_s1000000000000000000", &.{}, options);
    defer first.dir.close(io);

    try expect(snapshotHas(io, first.dir, "src/main.zig"));
    try expect(snapshotHas(io, first.dir, "reports-old/keep.txt"));
    try expect(snapshotHas(io, first.dir, "ci.jsonl"));
    for ([_][]const u8{ "ci.json.txt", "ci.json.tmp", "ci.json.notes.tmp", "ci.json.1a2b" }) |name| {
        try expect(snapshotHas(io, first.dir, name));
    }
    try expect(snapshotHas(io, first.dir, "gen/table.zig"));
    try expectEqual(@as(?std.Io.File.Kind, .directory), kindOf(io, first.dir, "scratch"));
    try expect(!snapshotHas(io, first.dir, "reports"));
    try expect(!snapshotHas(io, first.dir, "ci.json"));
    try expect(!snapshotHas(io, first.dir, "ci.json.1a2b.tmp"));
    try expect(!snapshotHas(io, first.dir, "gen/other.txt"));
    // The run's own container is under .zig-cache and never copied into itself.
    try expect(!snapshotHas(io, first.dir, ".zig-cache"));

    // The key is the digest of exactly what the snapshot holds.
    try expectEqual(try treeDigest(io, std.testing.allocator, first.dir, &.{}), first.digest);

    // A later run's outputs do not change the key...
    try tmp.dir.writeFile(io, .{ .sub_path = "reports/report.json", .data = "{}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci.json", .data = "{\"run\": 2}" });
    const second = try wp.createSnapshot(io, a, tmp.dir, "run_s2000000000000000000", &.{}, options);
    defer second.dir.close(io);
    try expectEqual(first.digest, second.digest);
    // ...an input does.
    try tmp.dir.writeFile(io, .{ .sub_path = "reports-old/keep.txt", .data = "changed\n" });
    const third = try wp.createSnapshot(io, a, tmp.dir, "run_s3000000000000000000", &.{}, options);
    defer third.dir.close(io);
    try expect(!std.mem.eql(u8, &first.digest, &third.digest));
}

test "the run snapshot keeps a file's executable bit, and the key covers it" {
    if (comptime !std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "tools");
    try tmp.dir.writeFile(io, .{ .sub_path = "tools/check.sh", .data = "exit 0\n" });
    const plain = try wp.createSnapshot(io, a, tmp.dir, "run_x1000000000000000000", &.{}, .{});
    defer plain.dir.close(io);

    try tmp.dir.setFilePermissions(io, "tools/check.sh", std.Io.File.Permissions.fromMode(0o755), .{});
    const executable = try wp.createSnapshot(io, a, tmp.dir, "run_x2000000000000000000", &.{}, .{});
    defer executable.dir.close(io);
    const st = try executable.dir.statFile(io, "tools/check.sh", .{});
    try expect(st.permissions.toMode() & 0o111 != 0);
    try expect(!std.mem.eql(u8, &plain.digest, &executable.digest));
}

test "a patched file keeps its permissions in the mutant workspace, the read-only and executable bits included" {
    if (comptime !std.Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "pub const x = 1;\n" });
    try tmp.dir.setFilePermissions(io, "src/main.zig", std.Io.File.Permissions.fromMode(0o555), .{});

    var cleanup_failures = std.atomic.Value(u32).init(0);
    const run_id = "run_p1000000000000000000";
    const snapshot = try wp.createSnapshot(io, a, tmp.dir, run_id, &.{}, .{ .digest = false });
    defer snapshot.dir.close(io);
    const ws = try wp.createWorkspaceFromSnapshot(io, a, tmp.dir, snapshot.dir, run_id, "m_p1aaaaaaaaaaaaaaaaaaaaaa", .{ .file = "src/main.zig", .bytes = "pub const x = 2;\n" }, &cleanup_failures, &.{});
    defer ws.dir.close(io);

    try expectEqualStrings("pub const x = 2;\n", try ws.dir.readFileAlloc(io, "src/main.zig", a, .limited(64)));
    const st = try ws.dir.statFile(io, "src/main.zig", .{});
    try expectEqual(@as(std.posix.mode_t, 0o555), st.permissions.toMode() & 0o777);
    // The snapshot every other workspace is copied from is untouched.
    try expectEqualStrings("pub const x = 1;\n", try snapshot.dir.readFileAlloc(io, "src/main.zig", a, .limited(64)));
}

// Some filesystems (XFS without ftype, some FUSE and network filesystems)
// report every entry's kind as unknown. The walk dropped such entries, so a
// workspace copy of a project there was empty.
test "an entry whose kind the filesystem does not report is statted, not dropped" {
    if (!symlinks_available) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "file.txt", .data = "x" });
    try tmp.dir.symLink(io, "sub", "link", .{});

    try expectEqual(std.Io.File.Kind.directory, try wp.effectiveKind(io, tmp.dir, "sub", .unknown));
    try expectEqual(std.Io.File.Kind.file, try wp.effectiveKind(io, tmp.dir, "file.txt", .unknown));
    // A link is reported as a link, never followed.
    try expectEqual(std.Io.File.Kind.sym_link, try wp.effectiveKind(io, tmp.dir, "link", .unknown));
    // A reported kind is taken as is.
    try expectEqual(std.Io.File.Kind.file, try wp.effectiveKind(io, tmp.dir, "sub", .file));
}

// --- Workspace siblings: the key covers what a test reads through the link -----

fn siblingDigest(io: std.Io, a: std.mem.Allocator, root: std.Io.Dir) ![32]u8 {
    return wp.siblingsDigest(io, a, root, &.{"../shared"}, null);
}

test "regression: the sibling digest covers everything a test can read through the link" {
    if (!symlinks_available) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/proj");
    try tmp.dir.createDirPath(io, "repo/shared/zig-out");
    try tmp.dir.createDirPath(io, "repo/shared/.zig-cache");
    try tmp.dir.createDirPath(io, "repo/shared/.git");
    try tmp.dir.createDirPath(io, "repo/elsewhere");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/shared/build.zig", .data = "b\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/shared/zig-out/n.txt", .data = "1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/shared/.zig-cache/h", .data = "c\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/shared/.git/HEAD", .data = "ref\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/elsewhere/v.txt", .data = "v\n" });
    try tmp.dir.symLink(io, "../elsewhere", "repo/shared/data", .{ .is_directory = true });
    var root = try tmp.dir.openDir(io, "repo/proj", .{ .iterate = true });
    defer root.close(io);

    const base = try siblingDigest(io, a, root);
    try expectEqual(base, try siblingDigest(io, a, root));

    // `zig-out` of a sibling is read through the link like any other file; the
    // digest used to skip it, so editing it served a stale verdict.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/shared/zig-out/n.txt", .data = "2\n" });
    const zig_out = try siblingDigest(io, a, root);
    try expect(!std.mem.eql(u8, &base, &zig_out));

    // A directory a sibling links to outside itself is read through the link too.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/elsewhere/v.txt", .data = "w\n" });
    const followed = try siblingDigest(io, a, root);
    try expect(!std.mem.eql(u8, &zig_out, &followed));

    // `.git` and `.zig-cache` are the documented exceptions.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/shared/.zig-cache/h", .data = "d\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/shared/.git/HEAD", .data = "other\n" });
    try expectEqual(followed, try siblingDigest(io, a, root));
}

test "a sibling link cycle stops the sibling digest instead of looping" {
    if (!symlinks_available) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/proj");
    try tmp.dir.createDirPath(io, "repo/shared");
    try tmp.dir.createDirPath(io, "repo/loop");
    // shared/out -> ../loop, loop/back -> ../shared: each leaves its tree.
    try tmp.dir.symLink(io, "../loop", "repo/shared/out", .{ .is_directory = true });
    try tmp.dir.symLink(io, "../shared", "repo/loop/back", .{ .is_directory = true });
    var root = try tmp.dir.openDir(io, "repo/proj", .{ .iterate = true });
    defer root.close(io);

    var failure: wp.CopyFailure = .{};
    try std.testing.expectError(error.SymLinkLoop, wp.siblingsDigest(io, a, root, &.{"../shared"}, &failure));
    try expect(std.mem.startsWith(u8, failure.path(), "../shared/out"));
}
