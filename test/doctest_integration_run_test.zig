//! Real-binary integration tests for `zentinel doctest`.
//!
//! The doctest process and workspace adapters live in src/cli.zig, which the
//! `zentinel` module does not export, so they are only reachable by spawning
//! the built binary. build.zig wires this file explicitly (it is excluded from
//! the recursive `*_test.zig` discovery) so it receives the built binary's path
//! through the generated `integration_options` module.
//!
//! Every project lives in a throwaway directory. No doc here ever runs
//! `zentinel doctest` on itself: the recursion guard is exercised with a nested
//! call to a second, harmless doc, so a regression cannot spawn without bound.
const std = @import("std");
const builtin = @import("builtin");
const zentinel = @import("zentinel");
const options = @import("integration_options");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const read_limit = std.Io.Limit.limited(4 << 20);

fn rootDir(a: std.mem.Allocator) ![]const u8 {
    if (std.Io.Dir.path.isAbsolute(options.root_dir)) return options.root_dir;
    const cwd = try std.process.currentPathAlloc(std.testing.io, a);
    return std.Io.Dir.path.resolveAlloc(a, &.{ cwd, options.root_dir });
}

fn exePath(a: std.mem.Allocator) ![]const u8 {
    return if (std.Io.Dir.path.isAbsolute(options.zentinel_exe))
        options.zentinel_exe
    else
        try std.Io.Dir.path.resolveAlloc(a, &.{ try rootDir(a), options.zentinel_exe });
}

fn absTmpPath(a: std.mem.Allocator, tmp: std.testing.TmpDir, suffix: []const u8) ![]const u8 {
    return std.Io.Dir.path.join(a, &.{ try rootDir(a), ".zig-cache/tmp", tmp.sub_path[0..], suffix });
}

const project_config =
    \\[project]
    \\name = "doctest_integration"
    \\include = ["calc.zig"]
    \\
    \\[test]
    \\commands = ["zig test calc.zig"]
    \\
;

const calc_source =
    \\pub fn add(a: i64, b: i64) i64 {
    \\    return a + b;
    \\}
    \\
;

/// A project directory `proj` inside `tmp` holding a config, one source file
/// and `docs/<doc_name>` with `doc`.
fn writeProject(io: std.Io, tmp: std.testing.TmpDir, doc_name: []const u8, doc: []const u8, a: std.mem.Allocator) !std.Io.Dir {
    try tmp.dir.createDirPath(io, "proj/docs");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zentinel.toml", .data = project_config });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/calc.zig", .data = calc_source });
    try tmp.dir.writeFile(io, .{ .sub_path = try a.print("proj/docs/{s}", .{doc_name}), .data = doc });
    return tmp.dir.openDir(io, "proj", .{ .iterate = true });
}

/// The test process's environment with `first` (if any) and the built binary's
/// directory ahead of PATH. Putting the built binary on PATH as `zentinel` is
/// deliberate: a doctest must behave the same whether or not a `zentinel` is
/// installed, and it makes these tests independent of one another.
fn childEnv(a: std.mem.Allocator, first: ?[]const u8) !std.process.Environ.Map {
    var env = try std.testing.environ.createMap(a);
    const exe_dir = std.Io.Dir.path.dirname(try exePath(a)) orelse ".";
    const old = env.get("PATH") orelse "/usr/bin:/bin";
    // The platform's own list separator: joined with ':' on Windows, the binary's
    // directory and the first inherited entry would read as one nonexistent path.
    const sep = [_]u8{std.Io.Dir.path.delimiter};
    const path = if (first) |f|
        try std.mem.join(a, &sep, &.{ f, exe_dir, old })
    else
        try std.mem.join(a, &sep, &.{ exe_dir, old });
    try env.put("PATH", path);
    return env;
}

fn runDoctest(a: std.mem.Allocator, io: std.Io, proj: std.Io.Dir, env: *const std.process.Environ.Map, args: []const []const u8) !std.process.RunResult {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, try exePath(a));
    try argv.append(a, "doctest");
    try argv.appendSlice(a, args);
    return std.process.run(a, io, .{
        .argv = argv.items,
        .cwd = .{ .dir = proj },
        .environ_map = env,
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
}

fn expectExit(result: std.process.RunResult, want: u8) !void {
    switch (result.term) {
        .exited => |code| {
            if (code != want) std.debug.print("stdout:\n{s}\nstderr:\n{s}\n", .{ result.stdout, result.stderr });
            try expectEqual(want, code);
        },
        else => return error.BinaryCrashed,
    }
}

fn reportCases(a: std.mem.Allocator, result: std.process.RunResult) ![]const std.json.Value {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, result.stdout, .{}) catch |err| {
        std.debug.print("doctest report was not valid JSON ({s}); stdout:\n{s}\nstderr:\n{s}\n", .{ @errorName(err), result.stdout, result.stderr });
        return err;
    };
    return parsed.object.get("cases").?.array.items;
}

fn status(c: std.json.Value) []const u8 {
    return c.object.get("status").?.string;
}

fn exists(io: std.Io, dir: std.Io.Dir, sub_path: []const u8) bool {
    dir.access(io, sub_path, .{}) catch return false;
    return true;
}

test "doctest reports an invalid block as an invalid case and exits non-zero" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const doc =
        \\# Broken
        \\
        \\```zig test compile_fail
        \\const x = 1;
        \\```
        \\
        \\## Orphan
        \\
        \\```text output
        \\nothing produced this
        \\```
        \\
    ;
    var proj = try writeProject(io, tmp, "invalid.md", doc, a);
    defer proj.close(io);
    var env = try childEnv(a, null);

    const result = try runDoctest(a, io, proj, &env, &.{ "--file", "docs/invalid.md", "--format", "json" });
    try expectExit(result, 1);
    const cases = try reportCases(a, result);
    try expectEqual(@as(usize, 2), cases.len);
    for (cases) |c| {
        try expectEqualStrings("invalid", status(c));
        try expect(c.object.get("diagnostics").?.array.items.len == 1);
    }
}

test "a CLI expectation is matched against output longer than the report excerpt" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const doc =
        \\# Listing
        \\
        \\```bash cli
        \\zentinel list-mutants --format json
        \\```
        \\
        \\```json expected subset
        \\{ "total": 16 }
        \\```
        \\
    ;
    var proj = try writeProject(io, tmp, "list.md", doc, a);
    defer proj.close(io);
    // Sixteen arithmetic mutants: the JSON listing is well past the 4096-byte
    // excerpt bound, so a matcher that only sees the excerpt cannot parse it.
    var source: std.ArrayList(u8) = .empty;
    for (0..16) |i| try source.print(a, "pub fn f{d}(a: i64, b: i64) i64 {{\n    return a + b;\n}}\n", .{i});
    try proj.writeFile(io, .{ .sub_path = "calc.zig", .data = source.items });
    var env = try childEnv(a, null);

    const result = try runDoctest(a, io, proj, &env, &.{ "--file", "docs/list.md", "--format", "json" });
    try expectExit(result, 0);
    const cases = try reportCases(a, result);
    try expectEqual(@as(usize, 1), cases.len);
    try expectEqualStrings("passed", status(cases[0]));
    const excerpt = cases[0].object.get("result").?.object.get("stdout_excerpt").?.string;
    try expect(excerpt.len <= 4096);
}

test "compile-pass analyses unused declarations and compile_fail needs a compiler error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const doc =
        \\# Unused but broken
        \\
        \\```zig
        \\fn broken() u8 {
        \\    return "not a u8";
        \\}
        \\```
        \\
        \\# Really fails to compile
        \\
        \\```zig compile_fail
        \\pub fn main() void {
        \\    const value: u8 = "wrong type";
        \\    _ = value;
        \\}
        \\```
        \\
        \\# Compiles, so it is not a compile failure
        \\
        \\```zig compile_fail
        \\const std = @import("std");
        \\
        \\test "fails only when run" {
        \\    try std.testing.expect(false);
        \\}
        \\```
        \\
    ;
    var proj = try writeProject(io, tmp, "zig.md", doc, a);
    defer proj.close(io);
    var env = try childEnv(a, null);

    const result = try runDoctest(a, io, proj, &env, &.{ "--file", "docs/zig.md", "--format", "json" });
    try expectExit(result, 1);
    const cases = try reportCases(a, result);
    try expectEqual(@as(usize, 3), cases.len);
    try expectEqualStrings("compile_error", status(cases[0]));
    try expectEqualStrings("expected_compile_error", status(cases[1]));
    try expectEqualStrings("failed", status(cases[2]));
}

test "cleanup never follows a symlinked cache directory out of the project" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const doc =
        \\# One case
        \\
        \\```zig
        \\pub const answer: u8 = 42;
        \\```
        \\
    ;
    var proj = try writeProject(io, tmp, "one.md", doc, a);
    defer proj.close(io);
    // `.zig-cache/zentinel` points outside the project. The directory behind it
    // holds a `doctest/` tree that is not ours to write or delete.
    try tmp.dir.createDirPath(io, "outside/doctest");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/doctest/keep.txt", .data = "keep\n" });
    try proj.createDirPath(io, ".zig-cache");
    try proj.symLink(io, "../../outside", ".zig-cache/zentinel", .{});
    var env = try childEnv(a, null);

    const result = try runDoctest(a, io, proj, &env, &.{ "--file", "docs/one.md", "--format", "json" });
    // The workspace cannot be created inside the project, so the case is
    // invalid; what matters is that nothing outside was touched.
    try expectExit(result, 1);
    const cases = try reportCases(a, result);
    try expectEqualStrings("invalid", status(cases[0]));
    try expect(exists(io, tmp.dir, "outside/doctest/keep.txt"));
    var outside = try tmp.dir.openDir(io, "outside/doctest", .{ .iterate = true });
    defer outside.close(io);
    var it = outside.iterate();
    var entries: usize = 0;
    while (try it.next(io)) |_| entries += 1;
    try expectEqual(@as(usize, 1), entries);
}

test "a run removes only its own workspaces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const doc =
        \\# One case
        \\
        \\```zig
        \\pub const answer: u8 = 42;
        \\```
        \\
    ;
    var proj = try writeProject(io, tmp, "one.md", doc, a);
    defer proj.close(io);
    // A concurrent run's workspace, as this run would see it: its container is
    // locked by the process that owns it, here this one.
    const parent = zentinel.doctest.workspace.root;
    const other = parent ++ "/doctest_run_other";
    var container = try zentinel.worker_pool.RunContainer.acquire(io, a, proj, parent, "doctest_run_other");
    defer _ = container.release(io, proj);
    if (container.lock == null) return error.SkipZigTest; // no file locks on this filesystem
    try proj.createDirPath(io, other ++ "/case/src");
    try proj.writeFile(io, .{ .sub_path = other ++ "/case/src/doctest.zig", .data = "// in use\n" });
    var env = try childEnv(a, null);

    const result = try runDoctest(a, io, proj, &env, &.{ "--file", "docs/one.md", "--format", "json" });
    try expectExit(result, 0);
    try expect(exists(io, proj, other ++ "/case/src/doctest.zig"));
    // This run's own container is gone: only the other run's is left.
    var root = try proj.openDir(io, ".zig-cache/zentinel/doctest", .{ .iterate = true });
    defer root.close(io);
    var it = root.iterate();
    var entries: usize = 0;
    while (try it.next(io)) |entry| {
        try expect(std.mem.startsWith(u8, entry.name, "doctest_run_other"));
        entries += 1;
    }
    try expectEqual(@as(usize, 2), entries); // the container and its lock file
}

test "regression: a doctest run removes what an interrupted doctest run left behind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var proj = try writeProject(io, tmp, "one.md", "# One case\n\n```zig\npub const answer: u8 = 42;\n```\n", a);
    defer proj.close(io);
    var env = try childEnv(a, null);
    const parent = zentinel.doctest.workspace.root;

    // Ended by a signal: the lock file is there and no process holds it. Such a
    // directory, a whole project copy for a CLI example, used to stay for good.
    var stale = try zentinel.worker_pool.RunContainer.acquire(io, a, proj, parent, "doctest_run_stale");
    if (stale.lock == null) return error.SkipZigTest; // no file locks on this filesystem
    try proj.createDirPath(io, parent ++ "/doctest_run_stale/case/src");
    stale.lock.?.close(io);
    stale.lock = null;
    // Left by a zentinel that did not lock its container yet.
    try proj.createDirPath(io, parent ++ "/doctest_run_old/case/src");
    // Not a doctest run's.
    try proj.createDirPath(io, parent ++ "/notes");

    for ([_][]const []const u8{ &.{ "--file", "docs/one.md" }, &.{ "--mutate", "--file", "docs/one.md" } }) |args| {
        try expectExit(try runDoctest(a, io, proj, &env, args), 0);
        try expect(!exists(io, proj, parent ++ "/doctest_run_stale"));
        try expect(!exists(io, proj, parent ++ "/doctest_run_stale.lock"));
        try expect(!exists(io, proj, parent ++ "/doctest_run_old"));
        try expect(exists(io, proj, parent ++ "/notes"));
        var root = try proj.openDir(io, parent, .{ .iterate = true });
        defer root.close(io);
        var it = root.iterate();
        while (try it.next(io)) |entry| try expectEqualStrings("notes", entry.name);
        try proj.createDirPath(io, parent ++ "/doctest_run_old/case/src");
    }
}

test "a CLI doctest cannot modify the project it documents" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const doc =
        \\# Init
        \\
        \\```bash cli
        \\zentinel init --force
        \\```
        \\
    ;
    var proj = try writeProject(io, tmp, "init.md", doc, a);
    defer proj.close(io);
    var env = try childEnv(a, null);

    const result = try runDoctest(a, io, proj, &env, &.{ "--file", "docs/init.md", "--format", "json" });
    try expectExit(result, 0);
    const cases = try reportCases(a, result);
    try expectEqualStrings("passed", status(cases[0]));
    try expectEqualStrings("<project>", cases[0].object.get("command").?.object.get("cwd").?.string);
    // The command overwrote the config in its generated copy only.
    const after = try proj.readFileAlloc(io, "zentinel.toml", a, read_limit);
    try expectEqualStrings(project_config, after);
}

test "regression: a CLI doctest cannot point --root back at the real project" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // The copy lives at .zig-cache/zentinel/doctest/<run>/<case>, five levels
    // below the project: this `--root` named the real project and the report
    // replaced its README while the case passed.
    const doc =
        \\# Escape
        \\
        \\```bash cli
        \\zentinel --root ../../../../.. run --output README.md
        \\```
        \\
    ;
    var proj = try writeProject(io, tmp, "escape.md", doc, a);
    defer proj.close(io);
    try proj.writeFile(io, .{ .sub_path = "README.md", .data = "ORIGINAL README\n" });
    var env = try childEnv(a, null);

    const result = try runDoctest(a, io, proj, &env, &.{ "--file", "docs/escape.md", "--format", "json" });
    try expectExit(result, 1);
    const cases = try reportCases(a, result);
    try expectEqualStrings("invalid", status(cases[0]));
    const diag = cases[0].object.get("diagnostics").?.array.items[0].object;
    try expectEqualStrings("ZNTL_DOCTEST_COMMAND_REJECTED", diag.get("code").?.string);
    const readme = try proj.readFileAlloc(io, "README.md", a, read_limit);
    try expectEqualStrings("ORIGINAL README\n", readme);
}

test "zentinel doctest refuses to run from inside a doctest" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // The nested target is a different, case-free doc, so even without the
    // guard the nesting stops after one level.
    const doc =
        \\# Nested
        \\
        \\```bash cli
        \\zentinel doctest --file docs/plain.md
        \\```
        \\
    ;
    var proj = try writeProject(io, tmp, "nested.md", doc, a);
    defer proj.close(io);
    try proj.writeFile(io, .{ .sub_path = "docs/plain.md", .data = "# Plain\n\nNo examples here.\n" });
    var env = try childEnv(a, null);

    const result = try runDoctest(a, io, proj, &env, &.{ "--file", "docs/nested.md", "--format", "json" });
    try expectExit(result, 1);
    const cases = try reportCases(a, result);
    try expectEqualStrings("failed", status(cases[0]));
    const res = cases[0].object.get("result").?.object;
    try expectEqual(@as(i64, 2), res.get("exit_code").?.integer);
    try expect(std.mem.find(u8, res.get("stderr_excerpt").?.string, "ZNTL_DOCTEST_COMMAND_REJECTED") != null);

    // The same refusal, seen directly: the marker a doctest sets on its children.
    try env.put(zentinel.doctest_command.active_env_var, "1");
    const direct = try runDoctest(a, io, proj, &env, &.{ "--file", "docs/plain.md" });
    try expectExit(direct, 2);
    try expect(std.mem.find(u8, direct.stderr, "ZNTL_DOCTEST_COMMAND_REJECTED") != null);
    const mutate = try runDoctest(a, io, proj, &env, &.{ "--mutate", "--file", "docs/plain.md" });
    try expectExit(mutate, 2);
}

test "regression: the recursion guard holds through a nested zentinel run" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // The doc runs `zentinel run`, whose test command runs `zentinel doctest`.
    // The run's minimal environment dropped the doctest marker, so the nested
    // doctest ran; with a suite that doctests the same doc this recursed
    // without bound. The nested target here is a case-free doc, so even
    // without the guard the chain stops after one level.
    const doc =
        \\# Chain
        \\
        \\```bash cli
        \\zentinel run --report json
        \\```
        \\
    ;
    var proj = try writeProject(io, tmp, "chain.md", doc, a);
    defer proj.close(io);
    try proj.writeFile(io, .{ .sub_path = "docs/plain.md", .data = "# Plain\n\nNo examples here.\n" });
    try proj.writeFile(io, .{ .sub_path = "zentinel.toml", .data =
        \\[project]
        \\name = "doctest_chain"
        \\include = ["calc.zig"]
        \\
        \\[test]
        \\commands = ["zentinel doctest --file docs/plain.md"]
        \\
    });
    var env = try childEnv(a, null);

    const result = try runDoctest(a, io, proj, &env, &.{ "--file", "docs/chain.md", "--format", "json" });
    try expectExit(result, 1);
    const cases = try reportCases(a, result);
    try expectEqualStrings("failed", status(cases[0]));
    const res = cases[0].object.get("result").?.object;
    // The nested run's baseline is refused (exit 3), and its report says why.
    try expectEqual(@as(i64, 3), res.get("exit_code").?.integer);
    try expect(std.mem.find(u8, res.get("stdout_excerpt").?.string, "ZNTL_DOCTEST_COMMAND_REJECTED") != null);
}

test "doctest --mutate validates normally first and fails on an invalid block" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const doc =
        \\# Strong example
        \\
        \\```zig test
        \\const std = @import("std");
        \\
        \\fn add(a: i32, b: i32) i32 {
        \\    return a + b;
        \\}
        \\
        \\test "add is correct" {
        \\    try std.testing.expect(add(2, 3) == 5);
        \\}
        \\```
        \\
        \\# Orphan expectation
        \\
        \\```json expected
        \\{}
        \\```
        \\
    ;
    var proj = try writeProject(io, tmp, "mutate.md", doc, a);
    defer proj.close(io);
    var env = try childEnv(a, null);

    const result = try runDoctest(a, io, proj, &env, &.{ "--mutate", "--file", "./docs/mutate.md" });
    // The mutation pass used to be the whole run: no normal validation, so the
    // invalid block was never reported and the command exited 0.
    try expectExit(result, 1);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, result.stdout, .{});
    const run = parsed.object.get("run").?.object;
    try expect(std.mem.startsWith(u8, run.get("id").?.string, "doctest_run_"));
    try expectEqualStrings(zentinel.version, run.get("zentinel_version").?.string);
    try expectEqualStrings("zentinel doctest --mutate --file docs/mutate.md", run.get("command").?.string);
    const summary = parsed.object.get("summary").?.object;
    try expectEqual(@as(i64, 2), summary.get("total").?.integer);
    try expectEqual(@as(i64, 1), summary.get("passed").?.integer);
    try expectEqual(@as(i64, 1), summary.get("invalid").?.integer);
    const mutation = summary.get("mutation").?.object;
    try expect(mutation.get("total").?.integer >= 1);
    try expectEqual(@as(i64, 1), mutation.get("killed").?.integer);
    // No scratch files are left behind, in the old location or the new one.
    try expect(!exists(io, proj, ".zig-cache/zentinel/doctest-mutate"));
    var scratch = try proj.openDir(io, ".zig-cache/zentinel/doctest", .{ .iterate = true });
    defer scratch.close(io);
    var it = scratch.iterate();
    try expect((try it.next(io)) == null);
}

test "regression: doctest --mutate rejects a repeated --file and accepts --no-color" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var proj = try writeProject(io, tmp, "plain.md", "# Plain\n\nNo examples here.\n", a);
    defer proj.close(io);
    try proj.writeFile(io, .{ .sub_path = "docs/other.md", .data = "# Other\n" });
    var env = try childEnv(a, null);

    // The second --file used to replace the first without a word.
    const twice = try runDoctest(a, io, proj, &env, &.{ "--mutate", "--file", "docs/plain.md", "--file", "docs/other.md" });
    try expectExit(twice, 2);
    try expect(std.mem.find(u8, twice.stderr, "error[ZNTL_CLI_INVALID_OPTION]: --file may be given only once") != null);
    try expectEqualStrings("", twice.stdout);
    try expect(!exists(io, proj, "zig-out/zentinel/doctest/report.json"));

    // --no-color is accepted after every command; --mutate rejected it.
    const no_color = try runDoctest(a, io, proj, &env, &.{ "--mutate", "--no-color", "--file", "docs/plain.md" });
    try expectExit(no_color, 0);
    try expectEqual(@as(usize, 0), (try reportCases(a, no_color)).len);
}

test "a CLI doctest runs the binary under test, not the zentinel on PATH" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // POSIX stub script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const doc =
        \\# Version
        \\
        \\```bash cli
        \\zentinel version
        \\```
        \\
        \\```text output contains
        \\zig
        \\```
        \\
    ;
    var proj = try writeProject(io, tmp, "version.md", doc, a);
    defer proj.close(io);
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.writeFile(io, .{
        .sub_path = "bin/zentinel",
        .data = "#!/bin/sh\necho 'impostor on PATH'\nexit 0\n",
        .flags = .{ .permissions = .executable_file },
    });
    var env = try childEnv(a, try absTmpPath(a, tmp, "bin"));

    const result = try runDoctest(a, io, proj, &env, &.{ "--file", "docs/version.md", "--format", "json" });
    try expectExit(result, 0);
    const cases = try reportCases(a, result);
    try expectEqualStrings("passed", status(cases[0]));
    const out = cases[0].object.get("result").?.object.get("stdout_excerpt").?.string;
    try expect(std.mem.find(u8, out, "impostor") == null);
    try expect(std.mem.startsWith(u8, out, "zentinel "));
}

test "a bare doctest run covers every default document the project has" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const passing =
        \\# CLI
        \\
        \\```zig test
        \\test "holds" {}
        \\```
        \\
    ;
    const failing =
        \\# Report
        \\
        \\```zig test
        \\test "does not hold" {
        \\    return error.Documented;
        \\}
        \\```
        \\
    ;
    var proj = try writeProject(io, tmp, "CLI_SPEC.md", passing, a);
    defer proj.close(io);
    // Only two of the default documents exist; the run used to stop at the
    // first one and exit 0 without ever reading the second.
    try proj.writeFile(io, .{ .sub_path = "docs/REPORT_FORMAT.md", .data = failing });
    var env = try childEnv(a, null);

    const result = try runDoctest(a, io, proj, &env, &.{ "--format", "json" });
    try expectExit(result, 1);
    const cases = try reportCases(a, result);
    try expectEqual(@as(usize, 2), cases.len);
    try expectEqualStrings("docs/CLI_SPEC.md", cases[0].object.get("file").?.string);
    try expectEqualStrings("passed", status(cases[0]));
    try expectEqualStrings("docs/REPORT_FORMAT.md", cases[1].object.get("file").?.string);
    try expectEqualStrings("failed", status(cases[1]));
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, result.stdout, .{});
    try expectEqualStrings("zentinel doctest --format json", parsed.object.get("run").?.object.get("command").?.string);

    // A source ref into a default document still needs no --file.
    const one = try runDoctest(a, io, proj, &env, &.{ "--case", "docs/REPORT_FORMAT.md:3", "--format", "json" });
    try expectExit(one, 1);
    try expectEqual(@as(usize, 1), (try reportCases(a, one)).len);
}

test "a bare doctest run in a project without any default document is an error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var proj = try writeProject(io, tmp, "guide.md", "# Guide\n", a);
    defer proj.close(io);
    var env = try childEnv(a, null);

    const result = try runDoctest(a, io, proj, &env, &.{});
    try expectExit(result, 2);
    try expectEqual(@as(usize, 0), result.stdout.len);
    try expect(std.mem.find(u8, result.stderr, "no documentation file found") != null);
    try expect(std.mem.find(u8, result.stderr, "--file") != null);
}

/// Run the built binary in the repository itself and return its JSON report.
fn runInRepository(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, args: []const []const u8) !std.json.Value {
    var repo = try std.Io.Dir.cwd().openDir(io, try rootDir(a), .{ .iterate = true });
    defer repo.close(io);
    const result = try runDoctest(a, io, repo, env, args);
    try expectExit(result, 0);
    return std.json.parseFromSliceLeaky(std.json.Value, a, result.stdout, .{});
}

// `doctest` needs no config, so a missing one means the defaults. A config that
// is there but invalid or unreadable used to mean the defaults too: the docs
// then ran under a timeout and a Zig pin the project never chose, silently.
test "regression: doctest stops on a zentinel.toml it cannot use instead of running with defaults" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const doc =
        \\# Doc
        \\
        \\```zig test
        \\test "holds" {}
        \\```
        \\
    ;
    var proj = try writeProject(io, tmp, "a.md", doc, a);
    defer proj.close(io);
    var env = try childEnv(a, null);

    try proj.writeFile(io, .{ .sub_path = "zentinel.toml", .data = "[project\nname = \"x\"\n" });
    for ([_][]const []const u8{
        &.{ "--file", "docs/a.md" },
        &.{ "--mutate", "--file", "docs/a.md" },
    }) |args| {
        const result = try runDoctest(a, io, proj, &env, args);
        try expectExit(result, 2);
        try expect(std.mem.find(u8, result.stderr, "error[ZNTL_CONFIG_PARSE_ERROR]: zentinel.toml:1") != null);
        try expectEqualStrings("", result.stdout);
    }

    // A config path that is a directory is unreadable, not absent.
    try proj.deleteFile(io, "zentinel.toml");
    try proj.createDirPath(io, "zentinel.toml");
    const unreadable = try runDoctest(a, io, proj, &env, &.{ "--file", "docs/a.md" });
    try expectExit(unreadable, 2);
    try expect(std.mem.find(u8, unreadable.stderr, "ZNTL_CONFIG_IO_FAILED") != null);

    // No config at all is still fine.
    try proj.deleteDir(io, "zentinel.toml");
    const defaults = try runDoctest(a, io, proj, &env, &.{ "--file", "docs/a.md", "--format", "json" });
    try expectExit(defaults, 0);
    try expectEqual(@as(usize, 1), (try reportCases(a, defaults)).len);
}

// Documentation was read with the 1 MiB bound meant for configs, and any read
// failure was reported as "documentation file not found".
test "regression: a documentation file larger than 1 MiB is validated" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var doc: std.ArrayList(u8) = .empty;
    try doc.appendSlice(a, "# Big\n\n");
    while (doc.items.len < (1 << 20) + 4096) try doc.appendSlice(a, "A long reference table row that carries no executable example.\n");
    try doc.appendSlice(a, "\n```zig test\ntest \"holds\" {}\n```\n");
    var proj = try writeProject(io, tmp, "big.md", doc.items, a);
    defer proj.close(io);
    var env = try childEnv(a, null);

    const result = try runDoctest(a, io, proj, &env, &.{ "--file", "docs/big.md", "--format", "json" });
    try expectExit(result, 0);
    const cases = try reportCases(a, result);
    try expectEqual(@as(usize, 1), cases.len);
    try expectEqualStrings("passed", status(cases[0]));

    // A path that is there but is not a readable file says so.
    try proj.createDirPath(io, "docs/dir.md");
    const not_a_file = try runDoctest(a, io, proj, &env, &.{ "--file", "docs/dir.md" });
    try expectExit(not_a_file, 2);
    try expect(std.mem.find(u8, not_a_file.stderr, "could not read documentation file docs/dir.md") != null);
    try expect(std.mem.find(u8, not_a_file.stderr, "not found") == null);
}

// A doctest command that printed more than the 1 MiB capture bound failed the
// capture itself and was reported as crashed, whatever its exit status.
test "regression: a doctest that prints more than the capture bound is judged by its exit status" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const doc =
        \\# Loud
        \\
        \\```zig test
        \\const std = @import("std");
        \\test "prints a lot and passes" {
        \\    var i: usize = 0;
        \\    while (i < 40000) : (i += 1) std.debug.print("line {d} of noise that fills the capture buffer well past its bound\\n", .{i});
        \\}
        \\```
        \\
    ;
    var proj = try writeProject(io, tmp, "loud.md", doc, a);
    defer proj.close(io);
    var env = try childEnv(a, null);

    const result = try runDoctest(a, io, proj, &env, &.{ "--file", "docs/loud.md", "--format", "json" });
    try expectExit(result, 0);
    const cases = try reportCases(a, result);
    try expectEqual(@as(usize, 1), cases.len);
    try expectEqualStrings("passed", status(cases[0]));
}

test "the repository's own documentation passes with the real runner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var env = try childEnv(a, null);

    // The mock-driven public-docs tests passed while four of these documents
    // failed for real, so this goes through the binary. A bare run covers the
    // documents docs/DOCTEST_POLICY.md requires doctests for.
    const bare = try runInRepository(a, io, &env, &.{ "--format", "json" });
    var covered = std.StringHashMap(void).init(a);
    for (bare.object.get("cases").?.array.items) |c| {
        try covered.put(c.object.get("file").?.string, {});
        const s = status(c);
        try expect(std.mem.eql(u8, s, "passed") or std.mem.eql(u8, s, "skipped") or std.mem.eql(u8, s, "expected_compile_error"));
    }
    for ([_][]const u8{ "docs/CLI_SPEC.md", "docs/CONFIG_SPEC.md", "docs/DOCTEST_AI_INTEGRATION.md", "docs/MUTATOR_SPEC.md", "docs/REPORT_FORMAT.md" }) |file| {
        try expect(covered.contains(file));
    }
    try expect(bare.object.get("summary").?.object.get("passed").?.integer >= 7);

    // Every other document under docs/ is held to the same bar through --file.
    var names: std.ArrayList([]const u8) = .empty;
    {
        var repo = try std.Io.Dir.cwd().openDir(io, try rootDir(a), .{});
        defer repo.close(io);
        var docs = try repo.openDir(io, "docs", .{ .iterate = true });
        defer docs.close(io);
        var it = docs.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".md")) continue;
            const file = try a.print("docs/{s}", .{entry.name});
            for (zentinel.doctest_command.default_doc_files) |default_file| {
                if (std.mem.eql(u8, default_file, file)) break;
            } else try names.append(a, file);
        }
    }
    try expect(names.items.len > 0);
    for (names.items) |file| {
        _ = runInRepository(a, io, &env, &.{ "--file", file, "--format", "json" }) catch |err| {
            std.debug.print("doctest failed for {s}\n", .{file});
            return err;
        };
    }
}
