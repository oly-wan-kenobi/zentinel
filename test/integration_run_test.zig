//! Real-binary end-to-end integration test.
//!
//! Unlike the mock-executor unit tests, this spawns the actual built `zentinel`
//! binary against a committed fixture project, so the real presentation-adapter
//! I/O in src/cli.zig -- process execution (`std.process.run`), the per-mutant
//! workspace tree-copy (`setupWorkspace`), and JSON report writing -- is exercised
//! by `zig build test`. build.zig wires this test explicitly (it is excluded from
//! the recursive `*_test.zig` discovery) so it receives the built binary's path
//! and the fixture directory through the generated `integration_options` module.
const std = @import("std");
const zentinel = @import("zentinel");
const options = @import("integration_options");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const read_limit = std.Io.Limit.limited(1 << 20);

fn copyFixtureFile(io: std.Io, dst: std.Io.Dir, name: []const u8, a: std.mem.Allocator) !void {
    const src = try a.print("{s}/{s}", .{ options.fixture_dir, name });
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, src, a, read_limit);
    try dst.writeFile(io, .{ .sub_path = name, .data = bytes });
}

/// Absolute project root. The build system may hand the test a root relative to
/// the test runner's cwd (Zig 0.17 resolves build-root paths to `.`), so anchor
/// it to the process cwd before any child process runs with a different cwd.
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

fn tmpPath(a: std.mem.Allocator, tmp: std.testing.TmpDir, suffix: []const u8) ![]const u8 {
    return a.print(".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path[0..], suffix });
}

fn absTmpPath(a: std.mem.Allocator, tmp: std.testing.TmpDir, suffix: []const u8) ![]const u8 {
    return std.Io.Dir.path.join(a, &.{ try rootDir(a), try tmpPath(a, tmp, suffix) });
}

test "the built binary mutates a real fixture project and reports one killed and one surviving mutant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    // Copy the committed fixture into an isolated, writable workspace so the real
    // binary discovers, patches, and tests it without touching the repository.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try copyFixtureFile(io, tmp.dir, "calc.zig", a);
    try copyFixtureFile(io, tmp.dir, "zentinel.toml", a);

    // The built-binary path is relative to the project root, but the child runs
    // with cwd = the fixture copy, so resolve it to an absolute argv[0] first.
    const exe_path = try exePath(a);

    // Spawn the actual built binary with the fixture copy as its project root.
    // This drives the real execProcess / setupWorkspace / report-writing adapters.
    const result = std.process.run(a, io, .{
        .argv = &.{ exe_path, "--config", "zentinel.toml", "run", "--report", "json" },
        .cwd = .{ .dir = tmp.dir },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    }) catch |err| {
        std.debug.print("integration: spawning {s} failed: {s}\n", .{ exe_path, @errorName(err) });
        return err;
    };

    // The run completes normally and stdout carries the canonical JSON report.
    switch (result.term) {
        .exited => |code| try expectEqual(@as(u8, 0), code),
        else => {
            std.debug.print("integration: binary did not exit normally; stderr:\n{s}\n", .{result.stderr});
            return error.BinaryCrashed;
        },
    }

    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, result.stdout, .{}) catch |err| {
        std.debug.print("integration: report was not valid JSON ({s}); stdout:\n{s}\n", .{ @errorName(err), result.stdout });
        return err;
    };
    const summary = parsed.object.get("summary").?.object;
    const config_hash = parsed.object.get("run").?.object.get("config_hash").?.string;
    try expectEqual(@as(usize, "sha256:".len + 64), config_hash.len);
    try expect(std.mem.startsWith(u8, config_hash, "sha256:"));

    // The real run produced the fixture's two arithmetic mutants plus the
    // error-path mutant: add's is killed by the same-file test; mul's and
    // parsePositive's error_catch_unreachable mutant survive (no test exercises
    // them). `invalid` must be zero: previously the error_catch_unreachable
    // mutant's `original` borrowed the parsed tree's source and dangled past the
    // per-file `defer parsed.deinit()`. This is an END-TO-END smoke check that the
    // Collector.add() dup is wired through the real binary -- NOT the byte-level
    // teardown guard: the binary uses an ArenaAllocator whose `free` is a no-op
    // rewind that neither frees nor poisons `owned_source` (so no "0xAA" here).
    // The actual revert-catching guard is the GPA-backed teardown test in
    // test/sandbox_test.zig (F-1 plus the all-stable-operator case).
    try expectEqual(@as(i64, 3), summary.get("total").?.integer);
    try expectEqual(@as(i64, 1), summary.get("killed").?.integer);
    try expectEqual(@as(i64, 2), summary.get("survived").?.integer);
    try expectEqual(@as(i64, 0), summary.get("invalid").?.integer);

    // Bind the EXACT per-mutant kill/survive mapping, not just the fungible
    // aggregate counts: killed==1/survived==2 is invariant under an
    // add<->mul classification swap (add's mutant wrongly surviving while mul's is
    // wrongly killed leaves both totals unchanged), so only the per-mutant
    // (operator, span line, status) assertions below actually pin kill-detection
    // end-to-end. add's arithmetic_add_sub at calc.zig:13 (original `+`) is KILLED
    // by the same-file `add` test; mul's arithmetic_mul_div at calc.zig:17
    // (original `*`) SURVIVES (no test exercises it); parsePositive's
    // error_catch_unreachable at calc.zig:21 SURVIVES and its `original` is the
    // real handler text (`0`), not freed memory, never dropped to `invalid`
    // (regression coverage for the dangling-original fix).
    const mutants = parsed.object.get("mutants").?.array;
    var saw_add_sub = false;
    var saw_mul_div = false;
    var saw_error_catch = false;
    for (mutants.items) |entry| {
        const obj = entry.object;
        const operator = obj.get("operator").?.string;
        const status = obj.get("result").?.object.get("status").?.string;
        const line_start = obj.get("span").?.object.get("line_start").?.integer;
        if (std.mem.eql(u8, operator, "arithmetic_add_sub")) {
            saw_add_sub = true;
            try expectEqualStrings("calc.zig", obj.get("file").?.string);
            try expectEqual(@as(i64, 13), line_start);
            try expectEqualStrings("+", obj.get("original").?.string);
            try expectEqualStrings("killed", status);
        } else if (std.mem.eql(u8, operator, "arithmetic_mul_div")) {
            saw_mul_div = true;
            try expectEqualStrings("calc.zig", obj.get("file").?.string);
            try expectEqual(@as(i64, 17), line_start);
            try expectEqualStrings("*", obj.get("original").?.string);
            try expectEqualStrings("survived", status);
        } else if (std.mem.eql(u8, operator, "error_catch_unreachable")) {
            saw_error_catch = true;
            try expectEqual(@as(i64, 21), line_start);
            try expectEqualStrings("survived", status);
            try expectEqualStrings("0", obj.get("original").?.string);
        }
    }
    try expect(saw_add_sub);
    try expect(saw_mul_div);
    try expect(saw_error_catch);
}

test "zentinel init writes its config at zentinel.config_default_path, not a private duplicate" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const exe_path = try exePath(a);
    // `init` in an empty project writes the starter config into the cwd root.
    const result = try std.process.run(a, io, .{
        .argv = &.{ exe_path, "init" },
        .cwd = .{ .dir = tmp.dir },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    switch (result.term) {
        .exited => |code| try expectEqual(@as(u8, 0), code),
        else => {
            std.debug.print("integration: binary did not exit normally; stderr:\n{s}\n", .{result.stderr});
            return error.BinaryCrashed;
        },
    }

    // The adapter must write the config to the SAME path the core resolves it
    // from by default -- the single source of truth `zentinel.config_default_path`
    // (root.zig) -- not a private duplicate literal in cli.zig. Locating the
    // written file through the exported constant is what binds `init`'s write path
    // to that source of truth: if cli.zig carried an unlinked copy and the core
    // constant were renamed, `init` would write somewhere the rest of the system
    // never looks, and this access would fail with FileNotFound.
    try tmp.dir.access(io, zentinel.config_default_path, .{});
}

// --- Result-cache reuse must see every workspace input -----------------------
//
// A mutant's verdict depends on everything its workspace contains, not only on
// the mutated source: the tests, build.zig, helpers. The cache key previously
// hashed only the `project.include` sources, so strengthening a test that kills
// a surviving mutant still served the old `survived` from the cache.

fn runAndStatuses(a: std.mem.Allocator, io: std.Io, tmp: std.testing.TmpDir, extra: []const []const u8) ![]const u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ try exePath(a), "run", "--quiet" });
    try argv.appendSlice(a, extra);
    const result = try std.process.run(a, io, .{
        .argv = argv.items,
        .cwd = .{ .dir = tmp.dir },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    try expectExit(result, 0);
    const bytes = try tmp.dir.readFileAlloc(io, "zig-out/zentinel/report.json", a, read_limit);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
    const mutants = parsed.object.get("mutants").?.array.items;
    var out: std.ArrayList(u8) = .empty;
    for (mutants) |m| {
        try out.appendSlice(a, m.object.get("result").?.object.get("status").?.string);
        try out.append(a, ' ');
    }
    return out.items;
}

test "strengthening a test that is not a mutated source invalidates the cached verdict" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // Only lib.zig is mutated; the suite lives in tests.zig, outside `include`.
    try tmp.dir.writeFile(io, .{ .sub_path = "lib.zig", .data = "pub fn positive(x: i32) bool {\n    return x > 0;\n}\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "zentinel.toml",
        .data = "[project]\nname = \"p\"\ninclude = [\"lib.zig\"]\n\n[mutators]\nenabled = [\"comparison_boundary\"]\n\n[test]\ncommands = [\"zig test tests.zig\"]\n",
    });
    // Weak suite: `x > 0` -> `x >= 0` survives.
    try tmp.dir.writeFile(io, .{ .sub_path = "tests.zig", .data = "const std = @import(\"std\");\nconst lib = @import(\"lib.zig\");\ntest \"weak\" {\n    try std.testing.expect(lib.positive(5));\n}\n" });
    try expectEqualStrings("survived ", try runAndStatuses(a, io, tmp, &.{}));

    // Strengthen ONLY the test file; the mutated source is unchanged.
    try tmp.dir.writeFile(io, .{ .sub_path = "tests.zig", .data = "const std = @import(\"std\");\nconst lib = @import(\"lib.zig\");\ntest \"strong\" {\n    try std.testing.expect(lib.positive(5));\n    try std.testing.expect(!lib.positive(0));\n}\n" });
    try expectEqualStrings("killed ", try runAndStatuses(a, io, tmp, &.{}));

    // Unchanged inputs still reuse the cache: a third run is served, same verdict.
    try expectEqualStrings("killed ", try runAndStatuses(a, io, tmp, &.{}));
    const bytes = try tmp.dir.readFileAlloc(io, "zig-out/zentinel/report.json", a, read_limit);
    try expect(std.mem.find(u8, bytes, "\"hits\": 1") != null);
}

test "a successful run leaves no per-run workspace dir under .zig-cache/zentinel/workspaces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try copyFixtureFile(io, tmp.dir, "calc.zig", a);
    try copyFixtureFile(io, tmp.dir, "zentinel.toml", a);

    const exe_path = try exePath(a);
    const result = std.process.run(a, io, .{
        .argv = &.{ exe_path, "--config", "zentinel.toml", "run", "--report", "json" },
        .cwd = .{ .dir = tmp.dir },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    }) catch |err| {
        std.debug.print("integration: spawning {s} failed: {s}\n", .{ exe_path, @errorName(err) });
        return err;
    };
    switch (result.term) {
        .exited => |code| try expectEqual(@as(u8, 0), code),
        else => {
            std.debug.print("integration: binary did not exit normally; stderr:\n{s}\n", .{result.stderr});
            return error.BinaryCrashed;
        },
    }

    // setupWorkspace materialized .zig-cache/zentinel/workspaces/{run_id}/{m_id}
    // (via createDirPath) for each of the fixture's 3 mutants. mutantRunSpecsFn's
    // defer deleted each per-mutant leaf, but previously nothing removed the
    // {run_id} container, so every invocation leaked exactly one stale `run_<hex>`
    // dir under the controlled cache namespace. After a successful run the
    // workspaces dir must therefore contain NO `run_*` child.
    var ws = tmp.dir.openDir(io, ".zig-cache/zentinel/workspaces", .{ .iterate = true }) catch |err| switch (err) {
        // No workspaces dir at all also means nothing leaked.
        error.FileNotFound => return,
        else => return err,
    };
    defer ws.close(io);
    var it = ws.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, "run_")) {
            std.debug.print("integration: leaked per-run workspace dir: {s}\n", .{entry.name});
            try expect(false);
        }
    }
}

test "project.root moves discovery and command execution into the configured root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/pkg/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zentinel.toml", .data =
        \\[project]
        \\name = "nested"
        \\root = "pkg"
        \\
        \\[mutators]
        \\enabled = ["arithmetic_add_sub"]
        \\
        \\[test]
        \\commands = ["zig test src/calc.zig"]
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/pkg/src/calc.zig", .data =
        \\pub fn add(a: i32, b: i32) i32 {
        \\    return a + b;
        \\}
        \\
        \\test "add" {
        \\    try std.testing.expectEqual(@as(i32, 3), add(1, 2));
        \\}
        \\
        \\const std = @import("std");
        \\
    });

    const exe_path = try exePath(a);
    const root_abs = try absTmpPath(a, tmp, "proj");
    const result = try std.process.run(a, io, .{
        .argv = &.{ exe_path, "--root", root_abs, "run", "--report", "json" },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });

    switch (result.term) {
        .exited => |code| try expectEqual(@as(u8, 0), code),
        else => return error.BinaryCrashed,
    }
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, result.stdout, .{});
    try expectEqualStrings("completed", parsed.object.get("run").?.object.get("status").?.string);
    try expectEqual(@as(i64, 1), parsed.object.get("summary").?.object.get("total").?.integer);
    try expectEqualStrings("src/calc.zig", parsed.object.get("mutants").?.array.items[0].object.get("file").?.string);
}

test "project.root moves list-mutants discovery into the configured root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/pkg/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zentinel.toml", .data =
        \\[project]
        \\name = "nested-list"
        \\root = "pkg"
        \\
        \\[mutators]
        \\enabled = ["arithmetic_add_sub"]
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/pkg/src/calc.zig", .data =
        \\pub fn add(a: i32, b: i32) i32 {
        \\    return a + b;
        \\}
        \\
    });

    const exe_path = try exePath(a);
    const root_abs = try absTmpPath(a, tmp, "proj");
    const result = try std.process.run(a, io, .{
        .argv = &.{ exe_path, "--root", root_abs, "list-mutants", "--format", "json" },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });

    switch (result.term) {
        .exited => |code| try expectEqual(@as(u8, 0), code),
        else => return error.BinaryCrashed,
    }
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, result.stdout, .{});
    try expectEqual(@as(i64, 1), parsed.object.get("total").?.integer);
    try expectEqualStrings("src/calc.zig", parsed.object.get("mutants").?.array.items[0].object.get("file").?.string);
}

test "project.root moves doctest mutation docs and command evidence into the configured root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/pkg/docs");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zentinel.toml", .data =
        \\[project]
        \\name = "nested-doctest"
        \\root = "pkg"
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/pkg/docs/killed.md", .data =
        \\# killed documentation mutant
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
    });

    const exe_path = try exePath(a);
    const root_abs = try absTmpPath(a, tmp, "proj");
    const result = try std.process.run(a, io, .{
        .argv = &.{ exe_path, "--root", root_abs, "doctest", "--mutate", "--file", "docs/killed.md" },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });

    switch (result.term) {
        .exited => |code| try expectEqual(@as(u8, 0), code),
        else => return error.BinaryCrashed,
    }
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, result.stdout, .{});
    const cases = parsed.object.get("cases").?.array.items;
    // The normal doctest pass runs first: its entry leads, the mutation entries
    // derived from it follow.
    const first = cases[0].object;
    try expectEqualStrings("zig_test", first.get("kind").?.string);
    try expectEqualStrings("passed", first.get("status").?.string);
    try expectEqualStrings("docs/killed.md", first.get("file").?.string);
    const mutant = cases[1].object;
    const command = mutant.get("mutation").?.object.get("runner_evidence").?.object.get("command").?.object;
    // A mutated snippet runs inside its own generated workspace, so the command
    // evidence is the stable workspace-relative one.
    try expectEqualStrings("zig test src/doctest.zig", command.get("original").?.string);
    try expectEqualStrings("<workspace>", command.get("cwd").?.string);
    try expectEqualStrings("docs/killed.md", mutant.get("file").?.string);
    // Scratch space and the persisted report live under the configured root,
    // and the run removed every workspace it generated.
    try tmp.dir.access(io, "proj/pkg/zig-out/zentinel/doctest/report.json", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "proj/.zig-cache", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "proj/pkg/.zig-cache/zentinel/doctest-mutate", .{}));
    var scratch = try tmp.dir.openDir(io, "proj/pkg/.zig-cache/zentinel/doctest", .{ .iterate = true });
    defer scratch.close(io);
    var it = scratch.iterate();
    try expect((try it.next(io)) == null);
}

test "explicit doctest config failures are rejected before missing docs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/docs");

    const exe_path = try exePath(a);
    const root_abs = try absTmpPath(a, tmp, "proj");
    const result = try std.process.run(a, io, .{
        .argv = &.{ exe_path, "--root", root_abs, "--config", "missing.toml", "doctest", "--file", "docs/missing.md", "--format", "json" },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });

    switch (result.term) {
        .exited => |code| try expectEqual(@as(u8, 2), code),
        else => return error.BinaryCrashed,
    }
    try expect(std.mem.find(u8, result.stderr, "config not found") != null);
    try expect(std.mem.find(u8, result.stderr, "documentation file not found") == null);
}

test "explicit doctest AI invalid config is rejected instead of silently falling back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/docs");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/bad.toml", .data = "[ai]\nprovider = \"remote\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/docs/x.md", .data = "# x\n" });

    const exe_path = try exePath(a);
    const root_abs = try absTmpPath(a, tmp, "proj");
    const result = try std.process.run(a, io, .{
        .argv = &.{
            exe_path,
            "--root",
            root_abs,
            "--config",
            "bad.toml",
            "doctest",
            "suggest",
            "--file",
            "docs/x.md",
            "--ai-provider",
            "stub",
            "--format",
            "json",
        },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });

    switch (result.term) {
        .exited => |code| try expectEqual(@as(u8, 2), code),
        else => return error.BinaryCrashed,
    }
    try expect(std.mem.find(u8, result.stderr, "ZNTL_CONFIG_INVALID_VALUE") != null);
    try expectEqual(@as(usize, 0), result.stdout.len);
}

test "the built binary rejects explicit doctest AI config paths that escape root" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/docs");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.toml", .data = zentinel.default_config });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/docs/x.md", .data = "# x\n" });

    const exe_path = try exePath(a);
    const root_abs = try absTmpPath(a, tmp, "proj");
    const result = try std.process.run(a, io, .{
        .argv = &.{
            exe_path,
            "--root",
            root_abs,
            "--config",
            "../outside.toml",
            "doctest",
            "suggest",
            "--file",
            "docs/x.md",
            "--ai-provider",
            "stub",
            "--format",
            "json",
        },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });

    switch (result.term) {
        .exited => |code| try expectEqual(@as(u8, 2), code),
        else => return error.BinaryCrashed,
    }
    try expect(std.mem.find(u8, result.stderr, "--config must stay within the project root") != null);
}

// --- Advisory AI commands through the real binary ---------------------------
//
// The AI engine is unit-tested in test/ai_*_test.zig; these cover what only the
// presentation adapter in src/cli.zig does: loading the report and the config
// from disk, validating command-local options, and choosing the stream each
// line goes to.

const ai_mutation_report = @embedFile("fixtures/ai/commands/report.json");
const ai_doctest_report = @embedFile("fixtures/ai/doctest/report.json");
const ai_failed_case_id = "dt_01hr7p6h0v2fj3drdzt9k2a0xe";
const ai_provider_note = "note: advisory AI provider: stub\n";
const ai_stub_config =
    \\[project]
    \\name = "example"
    \\[test]
    \\commands = ["zig build test"]
    \\[ai]
    \\enabled = true
    \\provider = "stub"
    \\
;

const CliRun = struct { code: u8, stdout: []const u8, stderr: []const u8 };

/// Run the built binary as `zentinel --root <tmp>/proj <args...>`.
fn runInProject(a: std.mem.Allocator, tmp: std.testing.TmpDir, args: []const []const u8) !CliRun {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ try exePath(a), "--root", try absTmpPath(a, tmp, "proj") });
    try argv.appendSlice(a, args);
    const result = try std.process.run(a, std.testing.io, .{
        .argv = argv.items,
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    return .{
        .code = switch (result.term) {
            .exited => |code| code,
            else => return error.BinaryCrashed,
        },
        .stdout = result.stdout,
        .stderr = result.stderr,
    };
}

/// A usage failure: exit 2, the code on stderr, and nothing on stdout.
fn expectAiFailure(run: CliRun, code_token: []const u8) !void {
    errdefer std.debug.print("expected {s}, got exit {d}\nstderr: {s}\nstdout: {s}\n", .{ code_token, run.code, run.stderr, run.stdout });
    try expectEqual(@as(u8, 2), run.code);
    try expect(std.mem.find(u8, run.stderr, code_token) != null);
    try expectEqual(@as(usize, 0), run.stdout.len);
}

test "an AI command reads a mutation report larger than 1 MiB" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/zig-out/zentinel");

    // A real report passes 1 MiB at a few hundred mutants. Pad the fixture with
    // an extra top-level key the reader ignores so it stays a valid report.
    const padding = try a.alloc(u8, (1 << 20) + (1 << 19));
    @memset(padding, 'a');
    const prefix = "{\n  \"schema_version\"";
    try expect(std.mem.startsWith(u8, ai_mutation_report, prefix));
    const big = try a.print("{{\n  \"x_padding\": \"{s}\",\n  \"schema_version\"{s}", .{ padding, ai_mutation_report[prefix.len..] });
    try expect(big.len > 1 << 20);
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zig-out/zentinel/report.json", .data = big });

    const run = try runInProject(a, tmp, &.{ "explain", "1", "--ai-provider", "stub", "--format", "json" });
    errdefer std.debug.print("stderr: {s}\n", .{run.stderr});
    try expectEqual(@as(u8, 0), run.code);
    try expect(std.mem.find(u8, run.stdout, "\"schema_version\": \"zentinel.ai.explain.response.v1\"") != null);
    try expect(std.mem.find(u8, run.stdout, "m_01hr7p6h0v2fj3drdzt9k2a0xe") != null);
}

test "AI commands tell a missing, an unreadable and a malformed report apart" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/reports/a_directory.json");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/reports/garbage.json", .data = "not json" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/reports/wrong_shape.json", .data = "{\"mutants\": 3, \"cases\": 3}" });

    const cases = [_]struct { report: []const u8, code_token: []const u8 }{
        .{ .report = "reports/missing.json", .code_token = "error[ZNTL_AI_REPORT_NOT_FOUND]" },
        .{ .report = "reports/a_directory.json", .code_token = "error[ZNTL_AI_REPORT_UNREADABLE]" },
        .{ .report = "reports/garbage.json", .code_token = "error[ZNTL_AI_REPORT_INVALID]" },
        .{ .report = "reports/wrong_shape.json", .code_token = "error[ZNTL_AI_REPORT_INVALID]" },
    };
    for (cases) |c| {
        const commands = [_][]const []const u8{
            &.{ "explain", "1", "--ai-provider", "stub", "--input-report", c.report },
            &.{ "review-tests", "--ai-provider", "stub", "--input-report", c.report },
            &.{ "doctest", "explain", ai_failed_case_id, "--ai-provider", "stub", "--input-report", c.report },
            &.{ "doctest", "explain-survivor", "ds_r9qfctqhapf725ygw81ma0k074", "--ai-provider", "stub", "--input-report", c.report },
        };
        for (commands) |argv| {
            const run = try runInProject(a, tmp, argv);
            try expectAiFailure(run, c.code_token);
            // A report problem is never blamed on the provider.
            try expect(std.mem.find(u8, run.stderr, "ZNTL_AI_RESPONSE_INVALID") == null);
        }
    }
}

test "a report that carries terminal control characters is rejected, not printed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/zig-out/zentinel");
    const needle = "\"operator\": \"comparison_boundary\"";
    try expect(std.mem.find(u8, ai_mutation_report, needle) != null);
    const hostile = try std.mem.replaceOwned(u8, a, ai_mutation_report, needle, "\"operator\": \"x\\u001b[2J\\u001b[31mowned\"");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zig-out/zentinel/report.json", .data = hostile });

    for ([_][]const []const u8{
        &.{ "explain", "1", "--ai-provider", "stub" },
        &.{ "suggest", "1", "--ai-provider", "stub" },
        &.{ "review-tests", "--ai-provider", "stub" },
    }) |argv| {
        const run = try runInProject(a, tmp, argv);
        try expectAiFailure(run, "error[ZNTL_AI_REPORT_INVALID]");
        try expect(std.mem.findScalar(u8, run.stderr, 0x1b) == null);
    }
}

test "an invalid implicit zentinel.toml is a config error for AI commands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/zig-out/zentinel/doctest");
    try tmp.dir.createDirPath(io, "proj/docs");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/docs/x.md", .data = "# x\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zig-out/zentinel/report.json", .data = ai_mutation_report });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zig-out/zentinel/doctest/report.json", .data = ai_doctest_report });
    // The project configured its own redaction pattern; a typo elsewhere in the
    // file must not make the AI commands run without it.
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/zentinel.toml",
        .data = ai_stub_config ++ "redact_patterns = [\"(?i)acme[_-]?internal\"]\n[report]\noutput_dirr = \"x\"\n",
    });

    for ([_][]const []const u8{
        &.{ "explain", "1", "--ai-provider", "stub" },
        &.{ "explain", "1" },
        &.{ "suggest", "1", "--ai-provider", "stub" },
        &.{ "review-tests", "--ai-provider", "stub" },
        &.{ "doctest", "explain", ai_failed_case_id, "--ai-provider", "stub" },
        &.{ "doctest", "suggest", "docs/x.md", "--ai-provider", "stub" },
        &.{ "doctest", "explain-survivor", "ds_r9qfctqhapf725ygw81ma0k074", "--ai-provider", "stub" },
    }) |argv| {
        try expectAiFailure(try runInProject(a, tmp, argv), "error[ZNTL_CONFIG_UNKNOWN_KEY]");
    }

    // The same file is what `check` rejects: the commands agree.
    const check = try runInProject(a, tmp, &.{"check"});
    try expectEqual(@as(u8, 2), check.code);
    try expect(std.mem.find(u8, check.stderr, "ZNTL_CONFIG_UNKNOWN_KEY") != null);
}

test "an implicit zentinel.toml that exists but cannot be read is a config error for AI commands" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/zig-out/zentinel");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zig-out/zentinel/report.json", .data = ai_mutation_report });
    // A directory at the config path: present, but not readable as a file.
    try tmp.dir.createDirPath(io, "proj/zentinel.toml");

    // The config loader owns the exact code; what matters here is that the AI
    // command stops with a config error instead of running on defaults.
    const run = try runInProject(a, tmp, &.{ "explain", "1", "--ai-provider", "stub" });
    try expectAiFailure(run, "error[ZNTL_CONFIG_");
    try expect(std.mem.find(u8, run.stderr, "zentinel.toml") != null);
}

test "without any zentinel.toml AI stays disabled and says how to enable it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/zig-out/zentinel");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zig-out/zentinel/report.json", .data = ai_mutation_report });

    const run = try runInProject(a, tmp, &.{ "explain", "1" });
    try expectAiFailure(run, "error[ZNTL_AI_DISABLED]");
    // The message docs/CLI_SPEC.md documents, word for word.
    try expectEqualStrings(
        "error[ZNTL_AI_DISABLED]: AI assistance is disabled. Enable [ai] in zentinel.toml or pass an explicit provider.\n",
        run.stderr,
    );
}

test "AI enabled with no provider says a provider is missing, not that AI is off" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/zig-out/zentinel");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zig-out/zentinel/report.json", .data = ai_mutation_report });
    const want = "error[ZNTL_AI_DISABLED]: AI assistance is enabled but no provider is selected. Set ai.provider in zentinel.toml or pass --ai-provider.\n";

    // `ai.provider` omitted, and set to `disabled`: AI is on, nothing answers.
    for ([_][]const u8{ "[ai]\nenabled = true\n", "[ai]\nenabled = true\nprovider = \"disabled\"\n" }) |config| {
        try tmp.dir.writeFile(io, .{ .sub_path = "proj/zentinel.toml", .data = config });
        for ([_][]const []const u8{ &.{ "explain", "1" }, &.{"review-tests"}, &.{ "doctest", "explain", ai_failed_case_id } }) |args| {
            const run = try runInProject(a, tmp, args);
            try expectAiFailure(run, "error[ZNTL_AI_DISABLED]");
            try expectEqualStrings(want, run.stderr);
        }
    }
}

test "check rejects a redact pattern the AI commands cannot apply" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/zig-out/zentinel");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zig-out/zentinel/report.json", .data = ai_mutation_report });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zentinel.toml", .data = ai_stub_config ++ "redact_patterns = [\"(?i)pass(word)?\"]\n" });

    // `check` and the AI command report the same config error; the pattern is
    // never discovered only when a prompt is being built.
    for ([_][]const []const u8{ &.{"check"}, &.{ "explain", "1" } }) |argv| {
        const run = try runInProject(a, tmp, argv);
        errdefer std.debug.print("stderr: {s}\n", .{run.stderr});
        try expectEqual(@as(u8, 2), run.code);
        try expect(std.mem.find(u8, run.stderr, "error[ZNTL_CONFIG_INVALID_VALUE]") != null);
        try expect(std.mem.find(u8, run.stderr, "redact") != null);
        try expect(std.mem.find(u8, run.stderr, "ZNTL_AI_") == null);
    }

    // A supported pattern is usable by the AI command.
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zentinel.toml", .data = ai_stub_config ++ "redact_patterns = [\"(?i)pass[_-]?word\"]\n" });
    const explain = try runInProject(a, tmp, &.{ "explain", "1" });
    try expectEqual(@as(u8, 0), explain.code);
}

test "a provider mode with no adapter fails instead of answering as the stub" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/zig-out/zentinel/doctest");
    try tmp.dir.createDirPath(io, "proj/docs");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/docs/x.md", .data = "# x\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zig-out/zentinel/report.json", .data = ai_mutation_report });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zig-out/zentinel/doctest/report.json", .data = ai_doctest_report });

    for ([_][]const []const u8{
        &.{ "explain", "1", "--ai-provider", "local" },
        &.{ "suggest", "1", "--ai-provider", "local" },
        &.{ "review-tests", "--ai-provider", "local" },
        &.{ "doctest", "explain", ai_failed_case_id, "--ai-provider", "local" },
        &.{ "doctest", "suggest", "docs/x.md", "--ai-provider", "local" },
        &.{ "doctest", "suggest-missing", "--ai-provider", "local" },
    }) |argv| {
        try expectAiFailure(try runInProject(a, tmp, argv), "error[ZNTL_AI_PROVIDER_UNAVAILABLE]");
    }

    // `remote` selected and allowed in config has no adapter either.
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/zentinel.toml",
        .data = "[project]\nname = \"example\"\n[test]\ncommands = [\"zig build test\"]\n[ai]\nenabled = true\nprovider = \"remote\"\nremote_allowed = true\n",
    });
    try expectAiFailure(try runInProject(a, tmp, &.{ "explain", "1" }), "error[ZNTL_AI_PROVIDER_UNAVAILABLE]");
}

test "AI commands name the active provider mode on stderr and keep stdout to the advisory body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/zig-out/zentinel/doctest");
    try tmp.dir.createDirPath(io, "proj/docs");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/docs/x.md", .data = "# x\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zig-out/zentinel/report.json", .data = ai_mutation_report });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zig-out/zentinel/doctest/report.json", .data = ai_doctest_report });

    for ([_][]const []const u8{
        &.{ "explain", "1", "--ai-provider", "stub" },
        &.{ "review-tests", "--ai-provider", "stub", "--format", "json" },
        &.{ "doctest", "explain", ai_failed_case_id, "--ai-provider", "stub" },
        &.{ "doctest", "suggest", "docs/x.md", "--ai-provider", "stub", "--format", "json" },
    }) |argv| {
        const run = try runInProject(a, tmp, argv);
        errdefer std.debug.print("stderr: {s}\nstdout: {s}\n", .{ run.stderr, run.stdout });
        try expectEqual(@as(u8, 0), run.code);
        try expectEqualStrings(ai_provider_note, run.stderr);
        try expect(run.stdout.len > 0);
        try expect(std.mem.find(u8, run.stdout, "advisory AI provider") == null);
    }
}

test "doctest AI subcommands reject targets and options they cannot use" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/docs");
    try tmp.dir.createDirPath(io, "proj/src");
    try tmp.dir.createDirPath(io, "proj/reports");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/docs/x.md", .data = "# x\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/reports/doctest.json", .data = ai_doctest_report });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/reports/garbage.json", .data = "not json" });

    const cases = [_]struct { argv: []const []const u8, code_token: []const u8 }{
        // A directory is not a documentation file.
        .{ .argv = &.{ "doctest", "suggest", "src", "--ai-provider", "stub" }, .code_token = "error[ZNTL_DOCTEST_DOC_NOT_FOUND]" },
        .{ .argv = &.{ "doctest", "suggest-missing", "--file", "docs", "--ai-provider", "stub" }, .code_token = "error[ZNTL_DOCTEST_DOC_NOT_FOUND]" },
        // `suggest-missing` takes its target as `--file`, never positionally.
        .{ .argv = &.{ "doctest", "suggest-missing", "docs/x.md", "--ai-provider", "stub" }, .code_token = "error[ZNTL_CLI_INVALID_OPTION]" },
        // `--file` belongs to `suggest-missing` only.
        .{ .argv = &.{ "doctest", "suggest", "--file", "docs/x.md", "--ai-provider", "stub" }, .code_token = "error[ZNTL_CLI_INVALID_OPTION]" },
        .{ .argv = &.{ "doctest", "suggest", "docs/x.md", "--file", "docs/x.md", "--ai-provider", "stub" }, .code_token = "error[ZNTL_CLI_INVALID_OPTION]" },
        .{ .argv = &.{ "doctest", "explain", ai_failed_case_id, "--file", "docs/x.md", "--ai-provider", "stub", "--input-report", "reports/doctest.json" }, .code_token = "error[ZNTL_CLI_INVALID_OPTION]" },
        .{ .argv = &.{ "doctest", "suggest-missing", "--file", "docs/x.md", "--file", "docs/x.md", "--ai-provider", "stub" }, .code_token = "error[ZNTL_CLI_INVALID_OPTION]" },
        // A report the user named for `suggest` must load; it is not dropped.
        .{ .argv = &.{ "doctest", "suggest", "docs/x.md", "--ai-provider", "stub", "--input-report", "reports/missing.json" }, .code_token = "error[ZNTL_AI_REPORT_NOT_FOUND]" },
        .{ .argv = &.{ "doctest", "suggest", "docs/x.md", "--ai-provider", "stub", "--input-report", "reports/garbage.json" }, .code_token = "error[ZNTL_AI_REPORT_INVALID]" },
        .{ .argv = &.{ "doctest", "suggest-missing", "--ai-provider", "stub", "--input-report", "reports/garbage.json" }, .code_token = "error[ZNTL_AI_REPORT_INVALID]" },
        // Doctests come from Markdown: a source file is not documentation.
        .{ .argv = &.{ "doctest", "suggest", "src/main.zig", "--ai-provider", "stub" }, .code_token = "error[ZNTL_DOCTEST_DOC_NOT_FOUND]" },
        .{ .argv = &.{ "doctest", "suggest-missing", "--file", "src/main.zig", "--ai-provider", "stub" }, .code_token = "error[ZNTL_DOCTEST_DOC_NOT_FOUND]" },
        // Without --file, suggest-missing scans the public-docs set, and no
        // document of it exists yet (docs/x.md is not one).
        .{ .argv = &.{ "doctest", "suggest-missing", "--ai-provider", "stub" }, .code_token = "error[ZNTL_DOCTEST_DOC_NOT_FOUND]" },
    };
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/src/main.zig", .data = "test \"x\" {}\n" });
    for (cases) |c| try expectAiFailure(try runInProject(a, tmp, c.argv), c.code_token);

    // The valid forms still work, with and without the optional report.
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/docs/CLI_SPEC.md", .data = "# CLI\n" });
    for ([_][]const []const u8{
        &.{ "doctest", "suggest", "docs/x.md", "--ai-provider", "stub" },
        &.{ "doctest", "suggest", "docs/x.md", "--ai-provider", "stub", "--input-report", "reports/doctest.json" },
        &.{ "doctest", "suggest-missing", "--file", "docs/x.md", "--ai-provider", "stub" },
        &.{ "doctest", "suggest-missing", "--ai-provider", "stub" },
    }) |argv| {
        const run = try runInProject(a, tmp, argv);
        errdefer std.debug.print("stderr: {s}\n", .{run.stderr});
        try expectEqual(@as(u8, 0), run.code);
    }
}

test "mutation AI commands read the report from report.output_dir by default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/build/mutation");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zentinel.toml", .data = ai_stub_config ++ "[report]\noutput_dir = \"build/mutation\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/build/mutation/report.json", .data = ai_mutation_report });

    for ([_][]const []const u8{
        &.{ "explain", "1" },
        &.{ "suggest", "1" },
        &.{"review-tests"},
    }) |argv| {
        const run = try runInProject(a, tmp, argv);
        errdefer std.debug.print("argv: {s}\nstderr: {s}\n", .{ argv[0], run.stderr });
        try expectEqual(@as(u8, 0), run.code);
        try expectEqualStrings(ai_provider_note, run.stderr);
    }
}

test "an AI report path that is a FIFO is unreadable, not a hang" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/docs");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/docs/x.md", .data = "# x\n" });
    const fifo = try absTmpPath(a, tmp, "proj/report.fifo");
    const made = std.process.run(a, io, .{ .argv = &.{ "mkfifo", fifo } }) catch return error.SkipZigTest;
    if (made.term != .exited or made.term.exited != 0) return error.SkipZigTest;

    for ([_][]const []const u8{
        &.{ "explain", "1", "--ai-provider", "stub", "--input-report", "report.fifo" },
        &.{ "review-tests", "--ai-provider", "stub", "--input-report", "report.fifo" },
        &.{ "doctest", "explain", ai_failed_case_id, "--ai-provider", "stub", "--input-report", "report.fifo" },
        &.{ "doctest", "suggest", "docs/x.md", "--ai-provider", "stub", "--input-report", "report.fifo" },
        &.{ "doctest", "explain-survivor", "ds_r9qfctqhapf725ygw81ma0k074", "--ai-provider", "stub", "--input-report", "report.fifo" },
    }) |args| {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{ try exePath(a), "--root", try absTmpPath(a, tmp, "proj") });
        try argv.appendSlice(a, args);
        // A read that blocks on the FIFO would never end: bound the wait.
        const result = try std.process.run(a, io, .{
            .argv = argv.items,
            .stdout_limit = read_limit,
            .stderr_limit = read_limit,
            .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(20_000), .clock = .awake } },
        });
        try expectAiFailure(.{ .code = result.term.exited, .stdout = result.stdout, .stderr = result.stderr }, "error[ZNTL_AI_REPORT_UNREADABLE]");
    }
}

test "doctest suggest and suggest-missing point at the documentation's own gap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/docs");
    // `## Version` has an executable doctest; `## Help` shows a bash example
    // (line 11) that no doctest runs.
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/docs/CLI_SPEC.md",
        .data = "# CLI\n\n## Version\n\n```bash cli\nzentinel version\n```\n\n## Help\n\n```bash\nzentinel --help\n```\n",
    });

    for ([_][]const []const u8{
        &.{ "doctest", "suggest", "docs/CLI_SPEC.md", "--ai-provider", "stub", "--format", "json" },
        &.{ "doctest", "suggest-missing", "--ai-provider", "stub", "--format", "json" },
        &.{ "doctest", "suggest-missing", "--file", "docs/CLI_SPEC.md", "--ai-provider", "stub", "--format", "json" },
    }) |argv| {
        const run = try runInProject(a, tmp, argv);
        errdefer std.debug.print("argv: {s}\nstderr: {s}\nstdout: {s}\n", .{ argv[1], run.stderr, run.stdout });
        try expectEqual(@as(u8, 0), run.code);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, run.stdout, .{});
        const suggestions = parsed.object.get("suggestions").?.array.items;
        try expectEqual(@as(usize, 1), suggestions.len);
        const first = suggestions[0].object;
        try expectEqualStrings("docs/CLI_SPEC.md", first.get("target_file").?.string);
        try expectEqual(std.json.Value{ .integer = 11 }, first.get("line_hint").?);
        try expect(std.mem.find(u8, first.get("reason").?.string, "docs/CLI_SPEC.md:11") != null);
    }
}

test "doctest explain without a saved report says how to produce one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/reports");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/reports/doctest.json", .data = ai_doctest_report });

    for ([_][]const u8{ "explain", "review-snapshot" }) |sub| {
        // Nothing at the default path: the error comes with the working route.
        const missing = try runInProject(a, tmp, &.{ "doctest", sub, ai_failed_case_id, "--ai-provider", "stub" });
        try expectAiFailure(missing, "error[ZNTL_AI_REPORT_NOT_FOUND]");
        try expect(std.mem.find(u8, missing.stderr, "hint: ") != null);
        try expect(std.mem.find(u8, missing.stderr, "zentinel doctest --format json") != null);
        try expect(std.mem.find(u8, missing.stderr, "--input-report") != null);

        // A path the user named gets the plain error, without the hint.
        const named = try runInProject(a, tmp, &.{ "doctest", sub, ai_failed_case_id, "--ai-provider", "stub", "--input-report", "reports/missing.json" });
        try expectAiFailure(named, "error[ZNTL_AI_REPORT_NOT_FOUND]");
        try expect(std.mem.find(u8, named.stderr, "hint: ") == null);

        // The route the hint names works.
        const ok = try runInProject(a, tmp, &.{ "doctest", sub, ai_failed_case_id, "--ai-provider", "stub", "--input-report", "reports/doctest.json" });
        try expectEqual(@as(u8, 0), ok.code);
    }
}

test "a CLI diagnostic prints an ordinary path unchanged" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/docs");

    // `token` is a default redact pattern; a path that merely contains the
    // word is not a secret and must come back as the user typed it.
    for ([_][]const u8{ "docs/tokenizer-notes.md", "docs/api-key-rotation.md", "docs/task-list.md" }) |path| {
        const run = try runInProject(a, tmp, &.{ "doctest", "--file", path });
        errdefer std.debug.print("stderr: {s}\n", .{run.stderr});
        try expectEqual(@as(u8, 2), run.code);
        try expect(std.mem.find(u8, run.stderr, path) != null);
        try expect(std.mem.find(u8, run.stderr, "[REDACTED]") == null);
    }
}

test "the built binary accepts a valid absolute root for config loading" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zentinel.toml", .data = zentinel.default_config });

    const exe_path = try exePath(a);
    const root_abs = try absTmpPath(a, tmp, "proj");
    const result = try std.process.run(a, io, .{
        .argv = &.{ exe_path, "--root", root_abs, "check" },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });

    switch (result.term) {
        .exited => |code| try expectEqual(@as(u8, 0), code),
        else => return error.BinaryCrashed,
    }
}

test "cache.directory governs where cache.json is written, not report.output_dir" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zentinel.toml", .data =
        \\[project]
        \\name = "cachedir"
        \\
        \\[mutators]
        \\enabled = ["arithmetic_add_sub"]
        \\
        \\[test]
        \\commands = ["zig test src/calc.zig"]
        \\
        \\[cache]
        \\directory = "zig-out/custom-cache"
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/src/calc.zig", .data =
        \\pub fn add(a: i32, b: i32) i32 {
        \\    return a + b;
        \\}
        \\
        \\test "add" {
        \\    try std.testing.expectEqual(@as(i32, 3), add(1, 2));
        \\}
        \\
        \\const std = @import("std");
        \\
    });

    const exe_path = try exePath(a);
    const root_abs = try absTmpPath(a, tmp, "proj");
    const result = try std.process.run(a, io, .{
        .argv = &.{ exe_path, "--root", root_abs, "run", "--report", "json" },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    switch (result.term) {
        .exited => |code| try expectEqual(@as(u8, 0), code),
        else => return error.BinaryCrashed,
    }

    // cache.json lands under the configured cache.directory...
    const in_cache_dir = try tmpPath(a, tmp, "proj/zig-out/custom-cache/cache.json");
    try std.Io.Dir.cwd().access(io, in_cache_dir, .{});
    // ...and NOT in the default report output dir (zig-out/zentinel).
    const in_report_dir = try tmpPath(a, tmp, "proj/zig-out/zentinel/cache.json");
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, in_report_dir, .{}));
}

test "the built binary rejects explicit config symlink escapes through the adapter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.toml", .data = zentinel.default_config });
    try tmp.dir.symLink(io, "../outside.toml", "proj/link.toml", .{});

    const exe_path = try exePath(a);
    const root_rel = try tmpPath(a, tmp, "proj");
    const result = try std.process.run(a, io, .{
        .argv = &.{ exe_path, "--root", root_rel, "--config", "link.toml", "check" },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });

    switch (result.term) {
        .exited => |code| try expectEqual(@as(u8, 2), code),
        else => return error.BinaryCrashed,
    }
    try expect(std.mem.find(u8, result.stderr, "--config must stay within the project root") != null);
}

// --- Interrupt forwarding to child process groups ----------------------------
//
// Every test command runs in its own process group so a timeout can kill its
// whole tree (src/exec.zig). That also takes it out of the terminal's foreground
// process group, so a Ctrl-C would no longer reach it; zentinel forwards
// SIGINT/SIGTERM/SIGHUP to the live child groups. This test reproduces a terminal
// Ctrl-C exactly: zentinel runs as its own process group (as a foreground job
// does) and SIGINT is sent to that GROUP, while the baseline command has left a
// long-lived grandchild behind. Without forwarding the grandchild, sitting in the
// child's group, would survive zentinel.

test "Ctrl-C (SIGINT to zentinel's process group) also kills the running test command's process tree" {
    const builtin = @import("builtin");
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "calc.zig", .data = "pub fn add(a: i32, b: i32) i32 {\n    return a + b;\n}\n" });
    // The baseline command backgrounds a sleeper that records its own pid, then
    // waits on it. The generous timeout means only the interrupt can end it. The
    // pid file is named by absolute path: the baseline runs in an unmutated
    // workspace copy, so a cwd-relative file would land there, not in `tmp`.
    const pid_file = try absTmpPath(a, tmp, "sleeper.pid");
    try tmp.dir.writeFile(io, .{ .sub_path = "hang.sh", .data = try std.fmt.allocPrint(a, "sh -c 'echo $$ > \"{s}\"; exec sleep 300' &\nwait\n", .{pid_file}) });
    try tmp.dir.writeFile(io, .{
        .sub_path = "zentinel.toml",
        .data = "[project]\nname = \"p\"\ninclude = [\"calc.zig\"]\n\n[test]\ncommands = [\"sh hang.sh\"]\ntimeout_ms = 120000\n",
    });

    var child = try std.process.spawn(io, .{
        .argv = &.{ try exePath(a), "run" },
        .cwd = .{ .dir = tmp.dir },
        .pgid = 0, // its own process group, like a terminal's foreground job
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const zentinel_pgid = child.id.?;
    var reaped = false;
    // Never leave the job behind, whatever the outcome.
    defer if (!reaped) {
        std.posix.kill(-zentinel_pgid, .KILL) catch {};
        _ = child.wait(io) catch {};
    };

    // Wait for the baseline's grandchild to exist.
    const pid = blk: {
        var waited: u32 = 0;
        while (waited < 20_000) : (waited += 50) {
            if (tmp.dir.readFileAlloc(io, "sleeper.pid", a, .limited(64))) |raw| {
                const trimmed = std.mem.trim(u8, raw, " \t\r\n");
                if (trimmed.len > 0) break :blk try std.fmt.parseInt(std.posix.pid_t, trimmed, 10);
            } else |_| {}
            try std.Io.sleep(io, .fromMilliseconds(50), .awake);
        }
        return error.SleeperNeverStarted;
    };

    // Ctrl-C: the terminal signals the foreground process GROUP.
    try std.posix.kill(-zentinel_pgid, .INT);

    // zentinel must terminate by the forwarded SIGINT (exit status unchanged)...
    const term = try child.wait(io);
    reaped = true;
    try std.testing.expect(term == .signal and term.signal == .INT);

    // ...and the grandchild in the test command's own process group must be gone.
    var waited: u32 = 0;
    while (waited < 3000) : (waited += 50) {
        std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => return err,
        };
        try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    }
    std.posix.kill(pid, .KILL) catch {};
    return error.DescendantSurvivedInterrupt;
}

// SIGTERM is how a supervisor (a CI job's timeout, `kill`, an outer zentinel
// tearing down a command) stops zentinel. zentinel handles it like Ctrl-C, and
// gracefully: the running command's group gets SIGTERM first, so a command that
// cleans up on it can, then SIGKILL; zentinel then ends by SIGTERM itself (exit
// status 143 in a shell).
test "regression: SIGTERM to zentinel gives the running command SIGTERM first and ends its process tree" {
    const builtin = @import("builtin");
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "calc.zig", .data = "pub fn add(a: i32, b: i32) i32 {\n    return a + b;\n}\n" });
    const pid_file = try absTmpPath(a, tmp, "sleeper.pid");
    const marker = try absTmpPath(a, tmp, "cleaned");
    try tmp.dir.writeFile(io, .{ .sub_path = "hang.sh", .data = try std.fmt.allocPrint(a,
        \\trap 'echo cleaned > "{s}"; exit 0' TERM
        \\sh -c 'echo $$ > "{s}"; exec sleep 300' &
        \\wait
        \\
    , .{ marker, pid_file }) });
    try tmp.dir.writeFile(io, .{
        .sub_path = "zentinel.toml",
        .data = "[project]\nname = \"p\"\ninclude = [\"calc.zig\"]\n\n[test]\ncommands = [\"sh hang.sh\"]\ntimeout_ms = 120000\n",
    });

    var child = try std.process.spawn(io, .{
        .argv = &.{ try exePath(a), "run" },
        .cwd = .{ .dir = tmp.dir },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    var reaped = false;
    defer if (!reaped) {
        std.posix.kill(child.id.?, .KILL) catch {};
        _ = child.wait(io) catch {};
    };

    const pid = blk: {
        var waited: u32 = 0;
        while (waited < 20_000) : (waited += 50) {
            if (tmp.dir.readFileAlloc(io, "sleeper.pid", a, .limited(64))) |raw| {
                const trimmed = std.mem.trim(u8, raw, " \t\r\n");
                if (trimmed.len > 0) break :blk try std.fmt.parseInt(std.posix.pid_t, trimmed, 10);
            } else |_| {}
            try std.Io.sleep(io, .fromMilliseconds(50), .awake);
        }
        return error.SleeperNeverStarted;
    };
    defer std.posix.kill(pid, .KILL) catch {};

    // Like `kill <pid>`: to zentinel alone, not to its group.
    try std.posix.kill(child.id.?, .TERM);
    const term = try child.wait(io);
    reaped = true;
    try std.testing.expect(term == .signal and term.signal == .TERM);

    // The command saw SIGTERM: it used to be sent SIGKILL at once.
    const cleaned = try tmp.dir.readFileAlloc(io, "cleaned", a, .limited(64));
    try expectEqualStrings("cleaned\n", cleaned);

    // And nothing of its tree survived.
    var waited: u32 = 0;
    while (waited < 5000) : (waited += 50) {
        std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => return err,
        };
        try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    }
    return error.DescendantSurvivedTerm;
}

// The handler runs on one thread and waits for the running commands to exit; the
// workers of a `--jobs` run used to go on meanwhile. They reported the commands
// the signal had ended as `killed` and started the next ones, which never saw
// SIGTERM, only the final SIGKILL.
test "regression: an interrupted run with several jobs starts no further command and reports no false result" {
    const builtin = @import("builtin");
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // Six mutants for two workers.
    try tmp.dir.writeFile(io, .{ .sub_path = "calc.zig", .data = "pub fn f(a: i32, b: i32) i32 {\n    return a + b + a + b + a + b + a;\n}\n" });
    const baseline = try absTmpPath(a, tmp, "baseline");
    const log = try absTmpPath(a, tmp, "log");
    // The first command is the baseline and passes. Every later one runs until
    // SIGTERM, on which it exits 1, like a failing test. It ends by itself after
    // about 30 s, so a broken build fails here instead of leaving it behind.
    try tmp.dir.writeFile(io, .{ .sub_path = "t.sh", .data = try std.fmt.allocPrint(a,
        \\mkdir "{s}" 2>/dev/null && exit 0
        \\trap 'exit 1' TERM
        \\echo start >> "{s}"
        \\i=0
        \\while [ $i -lt 600 ]; do sleep 0.05; i=$((i+1)); done
        \\
    , .{ baseline, log }) });
    try tmp.dir.writeFile(io, .{
        .sub_path = "zentinel.toml",
        .data = "[project]\nname = \"p\"\ninclude = [\"calc.zig\"]\n\n[mutators]\nenabled = [\"arithmetic_add_sub\"]\n\n[test]\ncommands = [\"sh t.sh\"]\ntimeout_ms = 120000\n",
    });

    var child = try std.process.spawn(io, .{
        .argv = &.{ "sh", "-c", "exec \"$1\" run --jobs 2 2>err.txt", "sh", try exePath(a) },
        .cwd = .{ .dir = tmp.dir },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    var reaped = false;
    defer if (!reaped) {
        std.posix.kill(child.id.?, .KILL) catch {};
        _ = child.wait(io) catch {};
    };

    // Both workers are running a command.
    var waited: u32 = 0;
    while (true) : (waited += 50) {
        if (waited >= 20_000) return error.CommandsNeverStarted;
        const seen = tmp.dir.readFileAlloc(io, "log", a, .limited(4096)) catch "";
        if (std.mem.count(u8, seen, "start\n") == 2) break;
        try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    }
    try std.posix.kill(child.id.?, .TERM);
    const term = try child.wait(io);
    reaped = true;
    try std.testing.expect(term == .signal and term.signal == .TERM);

    const started = try tmp.dir.readFileAlloc(io, "log", a, .limited(4096));
    try expectEqualStrings("start\nstart\n", started);
    const err = try tmp.dir.readFileAlloc(io, "err.txt", a, .limited(1 << 16));
    try expect(std.mem.find(u8, err, "killed") == null);
}

// On Linux zentinel adopts what escapes a command's process group and ends it. A
// process that a wrapper starts before it `exec`s zentinel is zentinel's child
// too, and it was ended with the first command.
test "regression: a background process of the wrapper that execs zentinel is left alone" {
    const builtin = @import("builtin");
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = try std.process.run(a, io, .{
        .argv = &.{ "sh", "-c", "sleep 300 </dev/null >/dev/null 2>&1 & echo $! > pid; exec \"$1\" version", "sh", try exePath(a) },
        .cwd = .{ .dir = tmp.dir },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    const raw = try tmp.dir.readFileAlloc(io, "pid", a, .limited(64));
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, raw, " \t\r\n"), 10);
    defer std.posix.kill(pid, .KILL) catch {};
    try std.testing.expect(result.term == .exited and result.term.exited == 0);
    // `version` ran one command (`zig version`), after which nothing else runs.
    try std.posix.kill(pid, @fromBackingInt(@intCast(0)));
}

// A doctest can run zentinel itself as its command. When that command times
// out, the outer zentinel tears it down; the nested zentinel must get to end its
// own children's process groups, which the outer group signal does not reach.
test "regression: a nested zentinel that times out ends its own test command's process tree" {
    const builtin = @import("builtin");
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "outer");
    try tmp.dir.createDirPath(io, "inner");
    const calc = "pub fn add(a: i32, b: i32) i32 {\n    return a + b;\n}\n";
    const pid_file = try absTmpPath(a, tmp, "sleeper.pid");
    // The inner project's baseline hangs, leaving a sleeper in its own group.
    try tmp.dir.writeFile(io, .{ .sub_path = "inner/calc.zig", .data = calc });
    try tmp.dir.writeFile(io, .{ .sub_path = "inner/hang.sh", .data = try std.fmt.allocPrint(a, "sh -c 'echo $$ > \"{s}\"; exec sleep 300' &\nwait\n", .{pid_file}) });
    try tmp.dir.writeFile(io, .{
        .sub_path = "inner/zentinel.toml",
        .data = "[project]\nname = \"inner\"\ninclude = [\"calc.zig\"]\n\n[test]\ncommands = [\"sh hang.sh\"]\ntimeout_ms = 120000\n",
    });
    // The outer project's baseline is the inner run, with a timeout that ends it.
    try tmp.dir.writeFile(io, .{ .sub_path = "outer/calc.zig", .data = calc });
    try tmp.dir.writeFile(io, .{ .sub_path = "outer/nested.sh", .data = try std.fmt.allocPrint(a, "cd \"{s}\" && exec \"{s}\" run --quiet >/dev/null 2>&1\n", .{ try absTmpPath(a, tmp, "inner"), try exePath(a) }) });
    try tmp.dir.writeFile(io, .{
        .sub_path = "outer/zentinel.toml",
        .data = "[project]\nname = \"outer\"\ninclude = [\"calc.zig\"]\n\n[test]\ncommands = [\"sh nested.sh\"]\ntimeout_ms = 10000\n",
    });

    var outer = try tmp.dir.openDir(io, "outer", .{ .iterate = true });
    defer outer.close(io);
    const result = try std.process.run(a, io, .{
        .argv = &.{ try exePath(a), "run", "--quiet", "--report", "json" },
        .cwd = .{ .dir = outer },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    try expectExit(result, 3);
    const report = try std.json.parseFromSliceLeaky(std.json.Value, a, result.stdout, .{});
    try expectEqualStrings("timeout", baselineCommand(report).get("status").?.string);

    const raw = tmp.dir.readFileAlloc(io, "sleeper.pid", a, .limited(64)) catch return error.SleeperNeverStarted;
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, raw, " \t\r\n"), 10);
    var waited: u32 = 0;
    while (waited < 5000) : (waited += 50) {
        std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => return err,
        };
        try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    }
    std.posix.kill(pid, .KILL) catch {};
    return error.NestedDescendantSurvived;
}

// --- cache.directory cannot escape the project through a symlink -------------
//
// The config check rejects `..` and absolute cache directories; this covers the
// other route out: an in-tree path whose component is a symlink to a directory
// outside the project. The result store writes and prunes entries there, so it
// must refuse such a directory rather than follow the link.

test "a symlinked cache.directory that leaves the project is never written through" {
    const builtin = @import("builtin");
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest; // symlinks need privileges on Windows
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.createDirPath(io, "proj");
    // proj/escape -> ../outside: an in-tree name that resolves outside the project.
    try tmp.dir.symLink(io, "../outside", "proj/escape", .{ .is_directory = true });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/calc.zig", .data = "pub fn add(a: i32, b: i32) i32 {\n    return a + b;\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/ok.sh", .data = "exit 0\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/zentinel.toml",
        .data = "[project]\nname = \"p\"\ninclude = [\"calc.zig\"]\n\n[mutators]\nenabled = [\"arithmetic_add_sub\"]\n\n[test]\ncommands = [\"sh ok.sh\"]\n\n[cache]\ndirectory = \"escape/cache\"\n",
    });

    const result = try std.process.run(a, io, .{
        .argv = &.{ try exePath(a), "--root", "proj", "run", "--quiet" },
        .cwd = .{ .dir = tmp.dir },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    switch (result.term) {
        .exited => |code| try expectEqual(@as(u8, 0), code),
        else => return error.BinaryCrashed,
    }
    // Nothing may have been created behind the link.
    var outside = try tmp.dir.openDir(io, "outside", .{ .iterate = true });
    defer outside.close(io);
    var it = outside.iterate();
    if (try it.next(io)) |entry| {
        std.debug.print("unexpected entry outside the project: {s}\n", .{entry.name});
        return error.CacheEscapedProjectRoot;
    }
}

test "run --help prints the run usage block on stdout and exits 0 without a config" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    // An empty dir: per-command help must work before any config loading.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const exe_path = try exePath(a);
    const result = try std.process.run(a, io, .{
        .argv = &.{ exe_path, "run", "--help" },
        .cwd = .{ .dir = tmp.dir },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    switch (result.term) {
        .exited => |code| try expectEqual(@as(u8, 0), code),
        else => return error.BinaryCrashed,
    }
    try expect(std.mem.find(u8, result.stdout, "Usage:\n  zentinel [global options] run [options]") != null);
    try expect(std.mem.find(u8, result.stdout, "--fail-on-survivors") != null);
    try expect(std.mem.find(u8, result.stdout, "--report <text|json|jsonl|junit>") != null);
    try expectEqual(@as(usize, 0), result.stderr.len);
}

test "a run emits per-mutant progress on stderr and keeps the stdout report intact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try copyFixtureFile(io, tmp.dir, "calc.zig", a);
    try copyFixtureFile(io, tmp.dir, "zentinel.toml", a);

    const exe_path = try exePath(a);
    const result = try std.process.run(a, io, .{
        .argv = &.{ exe_path, "--config", "zentinel.toml", "run", "--report", "json" },
        .cwd = .{ .dir = tmp.dir },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    switch (result.term) {
        .exited => |code| try expectEqual(@as(u8, 0), code),
        else => {
            std.debug.print("integration: binary did not exit normally; stderr:\n{s}\n", .{result.stderr});
            return error.BinaryCrashed;
        },
    }

    // One progress line per fixture mutant, on stderr only, in completion order.
    try expect(std.mem.find(u8, result.stderr, "[1/3] ") != null);
    try expect(std.mem.find(u8, result.stderr, "[2/3] ") != null);
    try expect(std.mem.find(u8, result.stderr, "[3/3] ") != null);
    // Specific outcomes, not counts: the killed add mutant's line carries its
    // status, operator, and file:line (calc.zig:13, see the fixture).
    try expect(std.mem.find(u8, result.stderr, "killed arithmetic_add_sub calc.zig:13") != null);
    try expect(std.mem.find(u8, result.stderr, "survived arithmetic_mul_div calc.zig:17") != null);

    // stdout stays the pure JSON report: progress never leaks into it.
    try expect(std.mem.find(u8, result.stdout, "[1/3]") == null);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, result.stdout, .{});
    try expectEqual(@as(i64, 3), parsed.object.get("summary").?.object.get("total").?.integer);
}

test "run --quiet suppresses the stderr progress lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try copyFixtureFile(io, tmp.dir, "calc.zig", a);
    try copyFixtureFile(io, tmp.dir, "zentinel.toml", a);

    const exe_path = try exePath(a);
    const result = try std.process.run(a, io, .{
        .argv = &.{ exe_path, "--config", "zentinel.toml", "run", "--quiet", "--report", "json" },
        .cwd = .{ .dir = tmp.dir },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    switch (result.term) {
        .exited => |code| try expectEqual(@as(u8, 0), code),
        else => return error.BinaryCrashed,
    }
    try expect(std.mem.find(u8, result.stderr, "[1/3]") == null);
    // The report itself is unchanged by --quiet (json rendering is canonical).
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, result.stdout, .{});
    try expectEqual(@as(i64, 3), parsed.object.get("summary").?.object.get("total").?.integer);
}

test "init infers the project name from build.zig.zon" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data =
        \\.{
        \\    .name = .inferred_project,
        \\    .version = "0.0.1",
        \\    .fingerprint = 0x1234,
        \\}
        \\
    });

    const exe_path = try exePath(a);
    const result = try std.process.run(a, io, .{
        .argv = &.{ exe_path, "init" },
        .cwd = .{ .dir = tmp.dir },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    switch (result.term) {
        .exited => |code| try expectEqual(@as(u8, 0), code),
        else => return error.BinaryCrashed,
    }
    const toml = try tmp.dir.readFileAlloc(io, zentinel.config_default_path, a, read_limit);
    try expect(std.mem.find(u8, toml, "name = \"inferred_project\"") != null);
    try expect(std.mem.find(u8, toml, "name = \"example\"") == null);
}

test "init without build.zig.zon infers the project name from the cwd basename" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();

    const exe_path = try exePath(a);
    const result = try std.process.run(a, io, .{
        .argv = &.{ exe_path, "init" },
        .cwd = .{ .dir = tmp.dir },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    switch (result.term) {
        .exited => |code| try expectEqual(@as(u8, 0), code),
        else => return error.BinaryCrashed,
    }
    // The cwd is the tmp dir, so the inferred name is its random basename
    // (base64-url alphabet: always TOML-embeddable).
    const expected = try a.print("name = \"{s}\"", .{tmp.sub_path[0..]});
    const toml = try tmp.dir.readFileAlloc(io, zentinel.config_default_path, a, read_limit);
    try expect(std.mem.find(u8, toml, expected) != null);
}

test "init --name overrides any inference in the written config" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig.zon", .data = ".{ .name = .ignored_zon_name }\n" });

    const exe_path = try exePath(a);
    const result = try std.process.run(a, io, .{
        .argv = &.{ exe_path, "init", "--name", "explicit_name" },
        .cwd = .{ .dir = tmp.dir },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    switch (result.term) {
        .exited => |code| try expectEqual(@as(u8, 0), code),
        else => return error.BinaryCrashed,
    }
    const toml = try tmp.dir.readFileAlloc(io, zentinel.config_default_path, a, read_limit);
    try expect(std.mem.find(u8, toml, "name = \"explicit_name\"") != null);
    try expect(std.mem.find(u8, toml, "ignored_zon_name") == null);
}

// --- Zig discovery runs the way test commands run ---------------------------
//
// `zig version` must be discovered the way test commands run Zig: from the
// effective project root, with the minimal command environment. Otherwise a
// per-directory toolchain shim (asdf, mise, a `.zig-version` wrapper) or a
// `--root` that differs from the process cwd validates and records one compiler
// while the tests run another. These tests put a stub `zig` first on PATH that
// reports the pinned version only when its cwd holds a marker file (else an
// unsupported one), and that fails outright when a canary variable from the
// parent environment reaches it. Ported from SamiSoftB/zentinel@17378c4.

const stub_marker = ".stub-zig-pinned";

const stub_zig_script =
    \\#!/bin/sh
    \\# Stub `zig` for discovery tests (test/integration_run_test.zig).
    \\if [ -n "$ZNTL_DISCOVERY_CANARY" ]; then
    \\  echo "parent environment leaked into zig discovery" >&2
    \\  exit 1
    \\fi
    \\if [ "$1" = "version" ]; then
    \\  if [ -f ./.stub-zig-pinned ]; then echo "$ZNTL_STUB_PINNED"; else echo 0.16.0; fi
    \\  exit 0
    \\fi
    \\exit 1
    \\
;

/// Install the stub `zig` under `<tmp>/bin` and return a child environment whose
/// PATH resolves it first. With `canary`, the environment also carries a variable
/// that must never reach discovery.
fn stubZigEnv(a: std.mem.Allocator, io: std.Io, tmp: std.testing.TmpDir, canary: bool) !std.process.Environ.Map {
    try tmp.dir.createDirPath(io, "bin");
    // The pinned version is baked into the script (ZNTL_STUB_PINNED would itself
    // be filtered out of the minimal environment).
    const script = try std.mem.replaceOwned(u8, a, stub_zig_script, "$ZNTL_STUB_PINNED", zentinel.zig_version.supported_version);
    try tmp.dir.writeFile(io, .{
        .sub_path = "bin/zig",
        .data = script,
        .flags = .{ .permissions = .executable_file },
    });
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", try a.print("{s}:/usr/bin:/bin", .{try absTmpPath(a, tmp, "bin")}));
    if (canary) try env.put("ZNTL_DISCOVERY_CANARY", "1");
    return env;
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

test "check discovers Zig in the --root project, not the process cwd" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX stub script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var env = try stubZigEnv(a, io, tmp, false);

    // Only `proj` carries the marker, so the stub reports the pinned version only
    // when discovery runs there; from the process cwd (tmp) it reports 0.16.0.
    try tmp.dir.createDirPath(io, "proj");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/" ++ stub_marker, .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/zentinel.toml", .data = "[project]\nname = \"p\"\n" });

    const result = try std.process.run(a, io, .{
        .argv = &.{ try exePath(a), "--root", "proj", "check" },
        .cwd = .{ .dir = tmp.dir },
        .environ_map = &env,
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    try expectExit(result, 0);
}

test "run discovers Zig in the --root project and records that version" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX stub script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var env = try stubZigEnv(a, io, tmp, false);

    // The suite is a no-op script so the run needs no real compiler: what is under
    // test is which `zig version` the run validates and records.
    try tmp.dir.createDirPath(io, "proj");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/" ++ stub_marker, .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/calc.zig", .data = "pub fn add(a: i32, b: i32) i32 {\n    return a + b;\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/ok.sh", .data = "exit 0\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "proj/zentinel.toml",
        .data = "[project]\nname = \"p\"\ninclude = [\"calc.zig\"]\n\n[mutators]\nenabled = [\"arithmetic_add_sub\"]\n\n[test]\ncommands = [\"sh ok.sh\"]\n\n[report]\nformats = [\"json\"]\n",
    });

    const result = try std.process.run(a, io, .{
        .argv = &.{ try exePath(a), "--root", "proj", "run", "--report", "json" },
        .cwd = .{ .dir = tmp.dir },
        .environ_map = &env,
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    try expectExit(result, 0);
    const want = try a.print("\"zig_version\": \"{s}\"", .{zentinel.zig_version.supported_version});
    try expect(std.mem.indexOf(u8, result.stdout, want) != null);
}

test "zig discovery runs with the minimal environment, not the parent's" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX stub script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // The canary is in zentinel's own environment; the stub fails if it sees it.
    var env = try stubZigEnv(a, io, tmp, true);
    try tmp.dir.writeFile(io, .{ .sub_path = stub_marker, .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "zentinel.toml", .data = "[project]\nname = \"p\"\n" });

    const result = try std.process.run(a, io, .{
        .argv = &.{ try exePath(a), "check" },
        .cwd = .{ .dir = tmp.dir },
        .environ_map = &env,
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    try expectExit(result, 0);
}

// --- Command execution bounds (real binary) ---------------------------------

const ScriptRun = struct { exit_code: u8, took_ms: i64, report: std.json.Value, stderr: []const u8 };

/// Write a one-source project whose only test command is `sh tools/check.sh`
/// with the given script body and per-command timeout.
fn writeScriptProject(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, script: []const u8, timeout_ms: u32) !void {
    try dir.createDirPath(io, "src");
    try dir.createDirPath(io, "tools");
    try dir.writeFile(io, .{ .sub_path = "zentinel.toml", .data = try std.fmt.allocPrint(a,
        \\[project]
        \\name = "script-bounds"
        \\
        \\[mutators]
        \\enabled = ["arithmetic_add_sub"]
        \\
        \\[test]
        \\commands = ["sh tools/check.sh"]
        \\selection = "all"
        \\timeout_ms = {d}
        \\
    , .{timeout_ms}) });
    try dir.writeFile(io, .{ .sub_path = "src/calc.zig", .data =
        \\pub fn add(a: i32, b: i32) i32 {
        \\    return a + b;
        \\}
        \\
    });
    try dir.writeFile(io, .{ .sub_path = "tools/check.sh", .data = script });
}

/// Run the built binary (`run --report json`) with `dir` as its project root.
fn runProjectIn(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !ScriptRun {
    return runProjectAs(a, io, dir, &.{});
}

/// `runProjectIn`, with the binary started through `prefix` (see
/// `permissionsEnforcedPrefix`).
fn runProjectAs(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, prefix: []const []const u8) !ScriptRun {
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, prefix);
    try argv.appendSlice(a, &.{ try exePath(a), "run", "--report", "json" });
    const result = try std.process.run(a, io, .{
        .argv = argv.items,
        .cwd = .{ .dir = dir },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    const took_ns = start.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.nanoseconds;
    const exit_code: u8 = switch (result.term) {
        .exited => |code| code,
        else => {
            std.debug.print("integration: binary did not exit normally; stderr:\n{s}\n", .{result.stderr});
            return error.BinaryCrashed;
        },
    };
    const report = std.json.parseFromSliceLeaky(std.json.Value, a, result.stdout, .{}) catch |err| {
        std.debug.print("integration: report was not valid JSON ({s}); stdout:\n{s}\nstderr:\n{s}\n", .{ @errorName(err), result.stdout, result.stderr });
        return err;
    };
    return .{ .exit_code = exit_code, .took_ms = @intCast(@divTrunc(took_ns, std.time.ns_per_ms)), .report = report, .stderr = result.stderr };
}

/// The argv prefix that starts the built binary as a process for which file
/// permissions hold, so that a read-only or unreadable file behaves as it does
/// for any ordinary user: none when they already hold for this process, and
/// `capsh` dropping the capabilities that let root ignore them otherwise (tests
/// running as root in a container). Null when neither is possible.
fn permissionsEnforcedPrefix(io: std.Io, dir: std.Io.Dir) !?[]const []const u8 {
    try dir.writeFile(io, .{ .sub_path = "perm_probe", .data = "" });
    defer dir.deleteFile(io, "perm_probe") catch {};
    try dir.setFilePermissions(io, "perm_probe", std.Io.File.Permissions.fromMode(0), .{});
    if (dir.openFile(io, "perm_probe", .{})) |f| {
        f.close(io);
    } else |_| return &.{};
    const capsh = "/usr/sbin/capsh";
    if (@import("builtin").os.tag != .linux) return null;
    std.Io.Dir.accessAbsolute(io, capsh, .{}) catch return null;
    return &.{ capsh, "--drop=cap_dac_override,cap_dac_read_search", "--", "-c", "exec \"$0\" \"$@\"" };
}

fn runScriptProject(a: std.mem.Allocator, io: std.Io, script: []const u8, timeout_ms: u32) !ScriptRun {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeScriptProject(a, io, tmp.dir, script, timeout_ms);
    return runProjectIn(a, io, tmp.dir);
}

fn baselineCommand(report: std.json.Value) std.json.ObjectMap {
    return report.object.get("baseline").?.object.get("commands").?.array.items[0].object;
}

test "regression: a test command that prints more than the capture limit is judged by its exit status" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // ~1.6 MiB on each stream, above the 1 MiB capture bound. This used to abort
    // the capture, which reported a passing baseline as `compiler_crash` and the
    // whole run as `baseline_failed` (exit 3) with empty evidence.
    const run = try runScriptProject(a, std.testing.io,
        \\i=0
        \\while [ $i -lt 30000 ]; do
        \\  echo "stdout noise $i ........................................"
        \\  echo "stderr noise $i ........................................" >&2
        \\  i=$((i+1))
        \\done
        \\exit 0
        \\
    , 60000);

    try expectEqual(@as(u8, 0), run.exit_code);
    try expectEqualStrings("completed", run.report.object.get("run").?.object.get("status").?.string);
    const baseline = baselineCommand(run.report);
    try expectEqualStrings("passed", baseline.get("status").?.string);
    try expectEqual(@as(i64, 0), baseline.get("exit_code").?.integer);
    try expect(std.mem.startsWith(u8, baseline.get("evidence").?.object.get("stdout_excerpt").?.string, "stdout noise 0 "));

    // The mutant ran the same noisy command to completion and was judged on it.
    const summary = run.report.object.get("summary").?.object;
    try expectEqual(@as(i64, 1), summary.get("total").?.integer);
    try expectEqual(@as(i64, 1), summary.get("survived").?.integer);
}

test "regression: timeout_ms bounds a test command that closes its output and keeps running" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // With both pipes closed the old executor stopped reading at once and then
    // waited, unbounded, for the full 20s; the hung command was recorded as
    // `passed`.
    const run = try runScriptProject(a, std.testing.io,
        \\exec >/dev/null 2>&1
        \\sleep 20
        \\exit 0
        \\
    , 500);

    try expectEqual(@as(u8, 3), run.exit_code);
    try expectEqualStrings("baseline_failed", run.report.object.get("run").?.object.get("status").?.string);
    const baseline = baselineCommand(run.report);
    try expectEqualStrings("timeout", baseline.get("status").?.string);
    try expect(baseline.get("timed_out").?.bool);
    try expect(run.took_ms < 10_000);
}

test "regression: a timed-out command keeps the output it produced before the deadline" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const run = try runScriptProject(a, std.testing.io,
        \\echo "about to hang in step 3"
        \\echo "last diagnostic before the hang" >&2
        \\sleep 20
        \\
    , 500);

    try expectEqual(@as(u8, 3), run.exit_code);
    const baseline = baselineCommand(run.report);
    try expectEqualStrings("timeout", baseline.get("status").?.string);
    const evidence = baseline.get("evidence").?.object;
    try expectEqualStrings("about to hang in step 3\n", evidence.get("stdout_excerpt").?.string);
    try expectEqualStrings("last diagnostic before the hang\n", evidence.get("stderr_excerpt").?.string);
}

// --- Workspace fidelity (real binary) -----------------------------------------

fn onlyMutantStatus(report: std.json.Value) ![]const u8 {
    const mutants = report.object.get("mutants").?.array;
    try expectEqual(@as(usize, 1), mutants.items.len);
    return mutants.items[0].object.get("result").?.object.get("status").?.string;
}

test "regression: a test that reads through an in-project symlink does not kill every mutant" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // symlinks, POSIX shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // The check passes whatever `add` does, so its one mutant must SURVIVE. It
    // reads a fixture through `testdata -> shared`; workspaces used to lack the
    // link, the check failed there with "No such file", and the mutant was
    // reported killed.
    try writeScriptProject(a, io, tmp.dir,
        \\test "$(cat testdata/limit.txt)" = 7 || exit 1
        \\exit 0
        \\
    , 30000);
    try tmp.dir.createDirPath(io, "shared");
    try tmp.dir.writeFile(io, .{ .sub_path = "shared/limit.txt", .data = "7\n" });
    try tmp.dir.symLink(io, "shared", "testdata", .{});

    const run = try runProjectIn(a, io, tmp.dir);
    try expectEqual(@as(u8, 0), run.exit_code);
    try expectEqualStrings("completed", run.report.object.get("run").?.object.get("status").?.string);
    try expectEqualStrings("survived", try onlyMutantStatus(run.report));
}

test "regression: a test that needs an empty project directory does not kill every mutant" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeScriptProject(a, io, tmp.dir,
        \\test -d out_tmp || { echo "out_tmp is missing" >&2; exit 1; }
        \\exit 0
        \\
    , 30000);
    try tmp.dir.createDirPath(io, "out_tmp");

    const run = try runProjectIn(a, io, tmp.dir);
    try expectEqual(@as(u8, 0), run.exit_code);
    try expectEqualStrings("survived", try onlyMutantStatus(run.report));
}

test "regression: tests that only pass outside a workspace copy stop the run instead of killing mutants" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // `.git` is never copied into a workspace. The baseline used to run in the
    // project root, where this check passes, and every mutant then "failed" in
    // its workspace: a 100% mutation score for a check that tests nothing.
    try writeScriptProject(a, io, tmp.dir,
        \\test -e .git/HEAD || { echo "not a checkout" >&2; exit 1; }
        \\exit 0
        \\
    , 30000);
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/heads/main\n" });

    const run = try runProjectIn(a, io, tmp.dir);

    // Nothing was judged: the unmutated copy already fails.
    try expectEqual(@as(u8, 3), run.exit_code);
    try expectEqualStrings("baseline_failed", run.report.object.get("run").?.object.get("status").?.string);
    try expectEqual(@as(usize, 0), run.report.object.get("mutants").?.array.items.len);
    try expectEqualStrings("not a checkout\n", baselineCommand(run.report).get("evidence").?.object.get("stderr_excerpt").?.string);
    // And the user is told it is the copy, not their tests, with what was left out.
    try expect(std.mem.indexOf(u8, run.stderr, "passes in the project root but fails in an unmutated workspace copy") != null);
    try expect(std.mem.indexOf(u8, run.stderr, ".git (cache, build-output or VCS directory)") != null);
}

test "a baseline that fails everywhere is reported without blaming the workspace copy" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const run = try runScriptProject(a, std.testing.io,
        \\echo "assertion failed" >&2
        \\exit 1
        \\
    , 30000);
    try expectEqual(@as(u8, 3), run.exit_code);
    try expect(std.mem.indexOf(u8, run.stderr, "workspace copy") == null);
}

test "regression: the baseline runs in an unmutated copy and leaves the project tree alone" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // Every execution of the check drops a marker into its working directory.
    try writeScriptProject(a, io, tmp.dir,
        \\echo ran > check-ran-here.txt
        \\exit 0
        \\
    , 30000);

    const run = try runProjectIn(a, io, tmp.dir);
    try expectEqual(@as(u8, 0), run.exit_code);
    try expectEqualStrings("passed", baselineCommand(run.report).get("status").?.string);
    try expectEqualStrings("survived", try onlyMutantStatus(run.report));

    // Baseline and mutant both ran, but neither in the developer's tree.
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "check-ran-here.txt", .{}));
    // The run container (baseline workspace included) is gone afterwards.
    var workspaces = try tmp.dir.openDir(io, ".zig-cache/zentinel/workspaces", .{ .iterate = true });
    defer workspaces.close(io);
    var it = workspaces.iterate();
    try expect((try it.next(io)) == null);
}

// `run.duration_ms` was written as a literal 0 when the run started and never
// updated, so every report claimed the run took no time.
test "regression: run.duration_ms covers the baseline and every mutant" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    const run = try runScriptProject(a, io,
        \\sleep 0.3
        \\exit 0
        \\
    , 30000);
    try expectEqual(@as(u8, 0), run.exit_code);
    try expectEqualStrings("survived", try onlyMutantStatus(run.report));

    const run_ms = run.report.object.get("run").?.object.get("duration_ms").?.integer;
    const baseline_ms = baselineCommand(run.report).get("duration_ms").?.integer;
    const mutant_ms = run.report.object.get("mutants").?.array.items[0].object.get("result").?.object.get("duration_ms").?.integer;
    // One baseline command and one mutant command, each sleeping 300 ms.
    try expect(baseline_ms >= 300 and mutant_ms >= 300);
    try expect(run_ms >= baseline_ms + mutant_ms);
    // The run cannot have taken longer than the process that performed it.
    try expect(run_ms <= run.took_ms);
}

// Source files were read with the 1 MiB limit meant for config files, so one
// large (typically generated) source aborted `run` and `list-mutants` with
// `ZNTL_SOURCE_READ_FAILED ... StreamTooLong` while `check` reported the project
// as fine.
test "regression: a valid source file larger than 1 MiB is mutated, not rejected" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeScriptProject(a, io, tmp.dir, "exit 0\n", 30000);

    // One mutable function followed by a generated table of about 1.5 MiB.
    var big: std.ArrayList(u8) = .empty;
    try big.appendSlice(a, "pub fn add(a: i32, b: i32) i32 {\n    return a + b;\n}\n\npub const table = [_]u32{\n");
    var i: u32 = 0;
    while (big.items.len < 3 * (1 << 19)) : (i += 1) try big.print(a, "    0x{x:0>8},\n", .{i});
    try big.appendSlice(a, "};\n");
    try expect(big.items.len > 1 << 20);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/calc.zig", .data = big.items });

    const listed = try std.process.run(a, io, .{
        .argv = &.{ try exePath(a), "list-mutants" },
        .cwd = .{ .dir = tmp.dir },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    try expectEqualStrings("", listed.stderr);
    try expectExit(listed, 0);
    try expect(std.mem.endsWith(u8, listed.stdout, " arithmetic_add_sub src/calc.zig:2:14 + -> -\n1 mutants\n"));

    const run = try runProjectIn(a, io, tmp.dir);
    try expect(std.mem.find(u8, run.stderr, "error") == null);
    try expectEqual(@as(u8, 0), run.exit_code);
    try expectEqualStrings("survived", try onlyMutantStatus(run.report));
}

// The per-file source limit is "at most 64 MiB" (CONFIG_SPEC), but the reader
// failed once it *reached* the limit, so a file of exactly 64 MiB was rejected.
test "regression: a source file of exactly 64 MiB is read; one byte more is rejected" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeScriptProject(a, io, tmp.dir, "exit 0\n", 30000);

    // One mutable function, then a single comment line padding the file to
    // exactly 64 MiB (a comment keeps parsing cheap).
    const limit: usize = 64 << 20;
    const head = "pub fn add(a: i32, b: i32) i32 {\n    return a + b;\n}\n// ";
    const big = try a.alloc(u8, limit + 1);
    @memcpy(big[0..head.len], head);
    @memset(big[head.len..], 'x');
    big[limit - 1] = '\n';
    big[limit] = '\n';

    try tmp.dir.writeFile(io, .{ .sub_path = "src/calc.zig", .data = big[0..limit] });
    const listed = try std.process.run(a, io, .{
        .argv = &.{ try exePath(a), "list-mutants" },
        .cwd = .{ .dir = tmp.dir },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    try expectEqualStrings("", listed.stderr);
    try expectExit(listed, 0);
    try expect(std.mem.endsWith(u8, listed.stdout, " arithmetic_add_sub src/calc.zig:2:14 + -> -\n1 mutants\n"));

    try tmp.dir.writeFile(io, .{ .sub_path = "src/calc.zig", .data = big });
    const over = try std.process.run(a, io, .{
        .argv = &.{ try exePath(a), "list-mutants" },
        .cwd = .{ .dir = tmp.dir },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    try expectExit(over, 2);
    try expect(std.mem.find(u8, over.stderr, "error[ZNTL_SOURCE_READ_FAILED]: source file src/calc.zig is larger than the 64 MiB limit") != null);
}

// Discovery skipped symlinked sources silently, and took a file name that is
// not valid UTF-8 into ids and reports that must be UTF-8 text. Both are left
// out, and each is named in a note.
test "regression: list-mutants names each symlink and non-UTF-8 path discovery skips" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell script, symlinks
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeScriptProject(a, io, tmp.dir, "exit 0\n", 30000);
    try tmp.dir.symLink(io, "calc.zig", "src/alias.zig", .{});
    // A file system that only stores UTF-8 names (APFS) refuses this one.
    tmp.dir.writeFile(io, .{ .sub_path = "src/caf\xe9.zig", .data = "pub fn f(a: i32) i32 {\n    return a + 1;\n}\n" }) catch return error.SkipZigTest;

    const listed = try std.process.run(a, io, .{
        .argv = &.{ try exePath(a), "list-mutants" },
        .cwd = .{ .dir = tmp.dir },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    try expectExit(listed, 0);
    try expectEqualStrings(
        "note: skipped symlink src/alias.zig: source discovery does not follow symbolic links\n" ++
            "note: skipped src/caf\\xe9.zig: the path is not valid UTF-8\n",
        listed.stderr,
    );
    try expect(std.mem.endsWith(u8, listed.stdout, "\n1 mutants\n"));
    try expect(std.mem.find(u8, listed.stdout, "src/calc.zig") != null);
}

// With `.zig-cache` pointing out of the project no workspace may be created
// (and nothing deleted) through it. The run stops before the baseline; it used
// to continue, classify every mutant `invalid`, and exit 0.
test "regression: a .zig-cache symlink that leaves the project stops the run and is named" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // symlinks
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/keep.txt", .data = "keep" });
    var project = try tmp.dir.openDir(io, "project", .{ .iterate = true });
    defer project.close(io);
    try writeScriptProject(a, io, project, "exit 0\n", 30000);
    try project.symLink(io, try absTmpPath(a, tmp, "outside"), ".zig-cache", .{});

    const result = try std.process.run(a, io, .{
        .argv = &.{ try exePath(a), "run", "--report", "json" },
        .cwd = .{ .dir = project },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    try expectExit(result, 4);
    try expect(std.mem.find(u8, result.stderr, "error[ZNTL_SANDBOX_CREATE_FAILED]") != null);
    try expect(std.mem.find(u8, result.stderr, ".zig-cache/zentinel/workspaces leaves the project root through a symlink") != null);
    // No report claims a result, and the directory behind the link is untouched.
    try expectEqualStrings("", result.stdout);
    var outside = try tmp.dir.openDir(io, "outside", .{ .iterate = true });
    defer outside.close(io);
    var it = outside.iterate();
    var entries: usize = 0;
    while (try it.next(io)) |entry| {
        entries += 1;
        try expectEqualStrings("keep.txt", entry.name);
    }
    try expectEqual(@as(usize, 1), entries);
}

// --- Concurrent runs in one project -----------------------------------------------

/// Poll until `path` exists under `dir`, or fail after `limit_ms`.
fn waitForFile(io: std.Io, dir: std.Io.Dir, path: []const u8, limit_ms: u32) !void {
    var waited: u32 = 0;
    while (waited < limit_ms) : (waited += 50) {
        if (dir.access(io, path, .{})) |_| return else |_| {}
        try std.Io.sleep(io, .fromMilliseconds(50), .awake);
    }
    return error.MarkerNeverAppeared;
}

// A starting run used to delete every other `run_*` workspace container,
// including one whose commands were still running in it. The first run's
// commands then failed in a deleted directory: its baseline failed, or its
// mutants were reported `killed` and the false kills were cached.
test "regression: a second run in the same project leaves the first run's workspaces alone" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project");
    try tmp.dir.createDirPath(io, "signals");
    var project = try tmp.dir.openDir(io, "project", .{ .iterate = true });
    defer project.close(io);

    // The first run's suite says it has started, waits for the go-ahead, then
    // reads a file from its working directory. Its result does not depend on
    // the mutation, so its one mutant survives -- unless the workspace it runs
    // in disappears underneath it.
    const started = try absTmpPath(a, tmp, "signals/started");
    const go = try absTmpPath(a, tmp, "signals/go");
    try writeScriptProject(a, io, project, try a.print(
        \\touch "{s}"
        \\while [ ! -f "{s}" ]; do sleep 0.05; done
        \\test -f data.txt
        \\
    , .{ started, go }), 120000);
    try project.writeFile(io, .{ .sub_path = "data.txt", .data = "x\n" });
    // The second run uses a suite that finishes at once.
    try project.writeFile(io, .{ .sub_path = "quick.toml", .data = "[project]\nname = \"q\"\n\n[mutators]\nenabled = [\"arithmetic_add_sub\"]\n\n[test]\ncommands = [\"true\"]\nselection = \"all\"\n" });

    const exe = try exePath(a);
    var first = try std.process.spawn(io, .{
        .argv = &.{ exe, "run", "--quiet", "--output", "first.json" },
        .cwd = .{ .dir = project },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    var reaped = false;
    // Whatever happens, let the first run finish and reap it.
    defer if (!reaped) {
        tmp.dir.writeFile(io, .{ .sub_path = "signals/go", .data = "" }) catch {};
        _ = first.wait(io) catch {};
    };

    // The first run's baseline is now running inside its workspace container.
    try waitForFile(io, tmp.dir, "signals/started", 60_000);

    // A complete second run in the same project, while the first is in flight.
    const second = try std.process.run(a, io, .{
        .argv = &.{ exe, "--config", "quick.toml", "run", "--quiet", "--output", "second.json" },
        .cwd = .{ .dir = project },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    try expectExit(second, 0);

    try tmp.dir.writeFile(io, .{ .sub_path = "signals/go", .data = "" });
    const term = try first.wait(io);
    reaped = true;
    try expect(term == .exited);
    const bytes = try project.readFileAlloc(io, "first.json", a, read_limit);
    const report = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
    try expectEqualStrings("passed", baselineCommand(report).get("status").?.string);
    try expectEqualStrings("survived", try onlyMutantStatus(report));
    try expectEqual(@as(u8, 0), term.exited);
}

// Every workspace used to be copied from the live project when it was created,
// while the cache key was computed once at the start. A file saved during a run
// (an editor, a `git checkout`) reached every later mutant workspace, and the
// verdicts it produced were cached under the key of the tree before the edit.
test "regression: a file edited while a run is going reaches none of its workspaces" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project");
    try tmp.dir.createDirPath(io, "signals");
    var project = try tmp.dir.openDir(io, "project", .{ .iterate = true });
    defer project.close(io);

    // The suite passes while data.txt holds 1, whatever the mutation does, so
    // its one mutant survives -- in a copy of the tree the run started with.
    const started = try absTmpPath(a, tmp, "signals/started");
    const go = try absTmpPath(a, tmp, "signals/go");
    try writeScriptProject(a, io, project, try a.print(
        \\touch "{s}"
        \\while [ ! -f "{s}" ]; do sleep 0.05; done
        \\test "$(cat data.txt)" = 1
        \\
    , .{ started, go }), 120000);
    try project.writeFile(io, .{ .sub_path = "data.txt", .data = "1\n" });

    const exe = try exePath(a);
    var run = try std.process.spawn(io, .{
        .argv = &.{ exe, "run", "--quiet", "--output", "out.json" },
        .cwd = .{ .dir = project },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    var reaped = false;
    defer if (!reaped) {
        tmp.dir.writeFile(io, .{ .sub_path = "signals/go", .data = "" }) catch {};
        _ = run.wait(io) catch {};
    };

    // The baseline is running; the mutant's workspace does not exist yet.
    try waitForFile(io, tmp.dir, "signals/started", 60_000);
    try project.writeFile(io, .{ .sub_path = "data.txt", .data = "2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "signals/go", .data = "" });

    const term = try run.wait(io);
    reaped = true;
    try expect(term == .exited);
    const bytes = try project.readFileAlloc(io, "out.json", a, read_limit);
    const report = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
    try expectEqualStrings("passed", baselineCommand(report).get("status").?.string);
    try expectEqualStrings("survived", try onlyMutantStatus(report));
    try expectEqual(@as(u8, 0), term.exited);
}

// `--output ci.json` inside the project put the previous run's report into the
// tree the cache key was computed from, so every run had a new key and the
// cache never hit, the example docs/CLI_SPEC.md gives included.
test "regression: a report written with --output inside the project does not defeat the result cache" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeScriptProject(a, io, tmp.dir, "exit 0\n", 30000);
    const exe = try exePath(a);
    for (0..2) |_| {
        const result = try std.process.run(a, io, .{
            .argv = &.{ exe, "run", "--quiet", "--output", "ci.json" },
            .cwd = .{ .dir = tmp.dir },
            .stdout_limit = read_limit,
            .stderr_limit = read_limit,
        });
        try expectExit(result, 0);
    }
    const bytes = try tmp.dir.readFileAlloc(io, "ci.json", a, read_limit);
    try expect(std.mem.find(u8, bytes, "\"hits\": 1") != null);
}

/// A project whose suite reads `../shared/zig-out/mode` through
/// `project.workspace_siblings`: in `strict` mode it checks the source, so the
/// one `+` -> `-` mutant is killed; otherwise it passes, and the mutant survives.
fn writeSiblingProject(a: std.mem.Allocator, io: std.Io, repo: std.Io.Dir, script_tail: []const u8) !void {
    try repo.createDirPath(io, "shared/zig-out");
    try repo.createDirPath(io, "proj");
    var proj = try repo.openDir(io, "proj", .{});
    defer proj.close(io);
    try writeScriptProject(a, io, proj, try a.print(
        \\if [ "$(cat ../shared/zig-out/mode)" = strict ]; then grep -q "a + b" src/calc.zig || exit 1; fi
        \\{s}
        \\exit 0
        \\
    , .{script_tail}), 30000);
    try proj.writeFile(io, .{ .sub_path = "zentinel.toml", .data =
        \\[project]
        \\name = "siblings"
        \\workspace_siblings = ["../shared"]
        \\
        \\[mutators]
        \\enabled = ["arithmetic_add_sub"]
        \\
        \\[test]
        \\commands = ["sh tools/check.sh"]
        \\selection = "all"
        \\
    });
}

fn runSiblingProject(a: std.mem.Allocator, io: std.Io, repo: std.Io.Dir) !std.json.Value {
    var proj = try repo.openDir(io, "proj", .{});
    defer proj.close(io);
    const result = try std.process.run(a, io, .{
        .argv = &.{ try exePath(a), "run" },
        .cwd = .{ .dir = proj },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    try expectExit(result, 0);
    const bytes = try proj.readFileAlloc(io, "zig-out/zentinel/report.json", a, read_limit);
    return std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
}

fn cacheHits(report: std.json.Value) i64 {
    return report.object.get("diagnostics").?.object.get("cache").?.object.get("hits").?.integer;
}

// The key hashed a workspace sibling the way a workspace copy is made, skipping
// its `zig-out`, but the sibling is linked, not copied: a test reads all of it.
test "regression: a change under a workspace sibling's zig-out invalidates the cached verdict" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeSiblingProject(a, io, tmp.dir, "");
    try tmp.dir.writeFile(io, .{ .sub_path = "shared/zig-out/mode", .data = "lax\n" });
    try expectEqualStrings("survived", try onlyMutantStatus(try runSiblingProject(a, io, tmp.dir)));

    try tmp.dir.writeFile(io, .{ .sub_path = "shared/zig-out/mode", .data = "strict\n" });
    const strict = try runSiblingProject(a, io, tmp.dir);
    try expectEqualStrings("killed", try onlyMutantStatus(strict));
    try expectEqual(@as(i64, 0), cacheHits(strict));
}

// Workspaces read a sibling live, so a sibling that changes during a run makes
// its verdicts come from content the key, taken at the start, does not
// describe. Such a run stores nothing.
test "regression: a run during which a workspace sibling changes stores no results" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // Every command run appends to a file in the sibling.
    try writeSiblingProject(a, io, tmp.dir, "echo ran >> ../shared/runs.log");
    try tmp.dir.writeFile(io, .{ .sub_path = "shared/zig-out/mode", .data = "lax\n" });
    _ = try runSiblingProject(a, io, tmp.dir);

    // The sibling is back to the state the first run started from, so a stored
    // verdict would be served under the same key.
    try tmp.dir.deleteFile(io, "shared/runs.log");
    try expectEqual(@as(i64, 0), cacheHits(try runSiblingProject(a, io, tmp.dir)));
}

// The same-file preflight ran in the baseline workspace, after the configured
// command had left its outputs there. The narrowed `zig test` passed only
// because of them, then failed in every fresh mutant workspace, so the mutant
// of `untested`, which no test covers, was reported killed.
test "regression: the same-file selection preflight runs in a fresh workspace, not where the baseline ran" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.createDirPath(io, "tools");
    try tmp.dir.writeFile(io, .{ .sub_path = "zentinel.toml", .data =
        \\[project]
        \\name = "preflight-fresh"
        \\include = ["src/**/*.zig"]
        \\
        \\[mutators]
        \\enabled = ["arithmetic_add_sub", "arithmetic_mul_div"]
        \\
        \\[test]
        \\commands = ["sh tools/build.sh"]
        \\selection = "same_file_then_package"
        \\
    });
    // Like a build step that installs a fixture before running the tests.
    try tmp.dir.writeFile(io, .{ .sub_path = "tools/build.sh", .data =
        \\mkdir -p zig-out && echo 5 > zig-out/data.txt || exit 1
        \\exec zig test src/calc.zig
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/calc.zig", .data =
        \\const std = @import("std");
        \\pub fn add(a: i64, b: i64) i64 {
        \\    return a + b;
        \\}
        \\pub fn untested(a: i64, b: i64) i64 {
        \\    return a * b;
        \\}
        \\test "add" {
        \\    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "zig-out/data.txt", std.testing.allocator, .limited(100));
        \\    defer std.testing.allocator.free(text);
        \\    const want = try std.fmt.parseInt(i64, std.mem.trim(u8, text, "\n"), 10);
        \\    try std.testing.expectEqual(want, add(2, 3));
        \\}
        \\
    });

    const run = try runProjectIn(a, io, tmp.dir);
    try expectEqual(@as(u8, 0), run.exit_code);
    var killed: usize = 0;
    var survived: usize = 0;
    for (run.report.object.get("mutants").?.array.items) |m| {
        const status = m.object.get("result").?.object.get("status").?.string;
        if (std.mem.eql(u8, status, "killed")) killed += 1;
        if (std.mem.eql(u8, status, "survived")) survived += 1;
        // The narrowed command failed its preflight in a fresh workspace, so
        // the configured command classified the mutant.
        const selection = m.object.get("test_selection").?.object;
        try expect(selection.get("fallback_used").?.bool);
        const preflight = selection.get("preflight_commands").?.array.items[0].object;
        try expectEqualStrings("failed", preflight.get("status").?.string);
    }
    try expectEqual(@as(usize, 1), killed);
    try expectEqual(@as(usize, 1), survived);
}

// The workspace copy keeps a source's permissions, and the patched bytes were
// written by opening that copy for writing: a read-only source made every one
// of its mutants `invalid` and the run exit 4.
test "regression: a read-only source is mutated in its workspace copy, not reported invalid" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX permissions and shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const prefix = (try permissionsEnforcedPrefix(io, tmp.dir)) orelse return error.SkipZigTest;
    // The check fails once the source no longer says `a + b`: the mutant is
    // killed only if its patched bytes reached the workspace.
    try writeScriptProject(a, io, tmp.dir,
        \\grep -q 'a + b' src/calc.zig || exit 1
        \\exit 0
        \\
    , 30000);
    try tmp.dir.setFilePermissions(io, "src/calc.zig", std.Io.File.Permissions.fromMode(0o444), .{});

    const run = try runProjectAs(a, io, tmp.dir, prefix);
    try expectEqual(@as(u8, 0), run.exit_code);
    try expectEqualStrings("killed", try onlyMutantStatus(run.report));
}

// One unreadable file or directory anywhere in the project stopped the run
// with exit 4 and a bare `AccessDenied`. Outside the sources it is now left
// out, with a warning naming it; a test that needs it fails the baseline.
test "regression: an unreadable file or directory outside the sources is left out with a warning naming it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX permissions and shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const prefix = (try permissionsEnforcedPrefix(io, tmp.dir)) orelse return error.SkipZigTest;
    try writeScriptProject(a, io, tmp.dir, "exit 0\n", 30000);
    const none = std.Io.File.Permissions.fromMode(0);
    try tmp.dir.createDirPath(io, "docs");
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/private.txt", .data = "secret\n" });
    try tmp.dir.setFilePermissions(io, "docs/private.txt", none, .{});
    try tmp.dir.createDirPath(io, "locked/inner");
    try tmp.dir.setFilePermissions(io, "locked", none, .{});
    defer tmp.dir.setFilePermissions(io, "locked", std.Io.File.Permissions.fromMode(0o755), .{}) catch {};

    const run = try runProjectAs(a, io, tmp.dir, prefix);
    try expectEqual(@as(u8, 0), run.exit_code);
    try expectEqualStrings("survived", try onlyMutantStatus(run.report));
    try expect(std.mem.indexOf(u8, run.stderr, "warning: docs/private.txt is not readable") != null);
    try expect(std.mem.indexOf(u8, run.stderr, "warning: locked is not readable") != null);
}

test "an unreadable source stops the run with a coded error naming it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX permissions and shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const prefix = (try permissionsEnforcedPrefix(io, tmp.dir)) orelse return error.SkipZigTest;
    try writeScriptProject(a, io, tmp.dir, "exit 0\n", 30000);
    try tmp.dir.setFilePermissions(io, "src/calc.zig", std.Io.File.Permissions.fromMode(0), .{});

    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, prefix);
    try argv.appendSlice(a, &.{ try exePath(a), "run" });
    const result = try std.process.run(a, io, .{ .argv = argv.items, .cwd = .{ .dir = tmp.dir }, .stdout_limit = read_limit, .stderr_limit = read_limit });
    try expectEqual(std.process.Child.Term{ .exited = 2 }, result.term);
    try expect(std.mem.indexOf(u8, result.stderr, "ZNTL_SOURCE_READ_FAILED") != null);
    try expect(std.mem.indexOf(u8, result.stderr, "src/calc.zig") != null);
}

// The hint that names `project.workspace_siblings` was printed only when the
// copy left nothing out, which never happened: the root `.zig-cache` holding
// the run's own workspaces was always listed as left out instead.
test "regression: a test that reads beside the project root is pointed at project.workspace_siblings" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "beside.txt", .data = "7\n" });
    try tmp.dir.createDirPath(io, "proj");
    var proj = try tmp.dir.openDir(io, "proj", .{ .iterate = true });
    defer proj.close(io);
    try writeScriptProject(a, io, proj, "test -f ../beside.txt || exit 1\n", 30000);

    const run = try runProjectIn(a, io, proj);
    try expectEqual(@as(u8, 3), run.exit_code);
    try expect(std.mem.indexOf(u8, run.stderr, "passes in the project root but fails in an unmutated workspace copy") != null);
    try expect(std.mem.indexOf(u8, run.stderr, "nothing inside the project root was left out of the copy") != null);
    try expect(std.mem.indexOf(u8, run.stderr, "`project.workspace_siblings`") != null);
}

// A safety panic in the code under test kills the program `zig run` executes:
// zig execs it, so the direct child dies by SIGABRT. That is the test failing,
// and the mutant is killed. It used to be reported as `compiler_crash`.
test "regression: a mutant that panics under `zig run` is killed, not a compiler crash" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX signals
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "zentinel.toml", .data =
        \\[project]
        \\name = "zig-run-panic"
        \\include = ["calc.zig"]
        \\
        \\[mutators]
        \\enabled = ["arithmetic_add_sub"]
        \\
        \\[test]
        \\commands = ["zig run check.zig"]
        \\selection = "all"
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "calc.zig", .data =
        \\pub fn sub(a: u8, b: u8) u8 {
        \\    return a - b;
        \\}
        \\
    });
    // The mutant computes 250 + 10, which overflows u8 and panics.
    try tmp.dir.writeFile(io, .{ .sub_path = "check.zig", .data =
        \\const std = @import("std");
        \\const calc = @import("calc.zig");
        \\pub fn main() void {
        \\    var b: u8 = 10;
        \\    _ = &b;
        \\    if (calc.sub(250, b) != 240) std.process.exit(1);
        \\}
        \\
    });

    const run = try runProjectIn(a, io, tmp.dir);
    try expectEqual(@as(u8, 0), run.exit_code);
    try expectEqualStrings("killed", try onlyMutantStatus(run.report));
    const result = run.report.object.get("mutants").?.array.items[0].object.get("result").?.object;
    const command = result.get("commands").?.array.items[0].object;
    try expectEqualStrings("failed", command.get("status").?.string);
    try expectEqualStrings("test_failure", command.get("failure_kind").?.string);
    try expect(command.get("exit_code").? == .null);
}

// A test command that cannot be started never produced any evidence about the
// code. The baseline fails as a failed command with a diagnostic that names the
// program; it used to be recorded as a `compiler_crash`.
test "regression: a baseline command that cannot be started is named and fails the run with exit 3" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // shares the script-project helper
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeScriptProject(a, io, tmp.dir, "exit 0\n", 30000);
    try tmp.dir.writeFile(io, .{ .sub_path = "zentinel.toml", .data =
        \\[project]
        \\name = "missing-runner"
        \\
        \\[mutators]
        \\enabled = ["arithmetic_add_sub"]
        \\
        \\[test]
        \\commands = ["zentinel-no-such-test-runner run"]
        \\selection = "all"
        \\
    });

    const run = try runProjectIn(a, io, tmp.dir);
    try expectEqual(@as(u8, 3), run.exit_code);
    try expectEqualStrings("baseline_failed", run.report.object.get("run").?.object.get("status").?.string);
    const baseline = baselineCommand(run.report);
    try expectEqualStrings("failed", baseline.get("status").?.string);
    try expect(baseline.get("exit_code").? == .null);
    try expectEqualStrings("test_failure", baseline.get("failure_kind").?.string);
    const evidence = baseline.get("evidence").?.object;
    try expectEqualStrings("zentinel: could not run `zentinel-no-such-test-runner`: FileNotFound\n", evidence.get("stderr_excerpt").?.string);
    try expect(std.mem.find(u8, run.stderr, "error[ZNTL_RUNNER_COMMAND_FAILED]: baseline command `zentinel-no-such-test-runner run` could not be run") != null);
    try expect(std.mem.find(u8, run.stderr, "compiler") == null);
}

// Each test command's full captured output (up to 1 MiB per stream) used to be
// allocated in the run's never-freed arena, so a run's memory grew with every
// command it executed: 60 mutants writing 3 MB of stderr each peaked at about
// 260 MB, against about 25 MB now that the output is released once the
// command is classified and only its bounded excerpts are kept.
test "regression: a run's peak memory does not grow with the output of every command it executes" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // POSIX shell test command
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const mutant_count = 60;
    var source: std.ArrayList(u8) = .empty;
    for (0..mutant_count) |i| try source.print(a, "pub fn g{d}(a: i32, b: i32) i32 {{\n    return a + b;\n}}\n\n", .{i});
    try tmp.dir.writeFile(io, .{ .sub_path = "calc.zig", .data = source.items });
    // Every command writes 3 MB to stderr; a mutant (`a - b`) then fails it.
    try tmp.dir.writeFile(io, .{ .sub_path = "t.sh", .data =
        \\head -c 3000000 /dev/zero | tr '\0' 'x' | fold -w 100 >&2
        \\if grep -q 'a - b' calc.zig; then exit 1; fi
        \\exit 0
        \\
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "zentinel.toml", .data =
        \\[project]
        \\name = "loud"
        \\include = ["calc.zig"]
        \\
        \\[mutators]
        \\enabled = ["arithmetic_add_sub"]
        \\
        \\[test]
        \\commands = ["sh t.sh"]
        \\selection = "all"
        \\timeout_ms = 60000
        \\
    });

    var child = try std.process.spawn(io, .{
        .argv = &.{ try exePath(a), "run", "--jobs", "4", "--no-cache", "--quiet", "--report", "json", "--output", "report.json" },
        .cwd = .{ .dir = tmp.dir },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .request_resource_usage_statistics = true,
    });
    const term = try child.wait(io);
    switch (term) {
        .exited => |code| try expectEqual(@as(u8, 0), code),
        else => return error.BinaryCrashed,
    }

    // Every mutant really ran its command (nothing came from a cache).
    const report_bytes = try tmp.dir.readFileAlloc(io, "report.json", a, read_limit);
    const report = try std.json.parseFromSliceLeaky(std.json.Value, a, report_bytes, .{});
    const summary = report.object.get("summary").?.object;
    try expectEqual(@as(i64, mutant_count), summary.get("total").?.integer);
    try expectEqual(@as(i64, mutant_count), summary.get("killed").?.integer);

    // The peak covers zentinel and the commands it reaped. 60 commands' worth
    // of retained output is far above the bound; the run's real working set
    // (4 parallel commands' capture buffers plus the zig version probe) is far
    // below it.
    const max_rss = child.resource_usage_statistics.getMaxRss() orelse return error.SkipZigTest;
    if (max_rss >= 128 * 1024 * 1024) {
        std.debug.print("integration: peak RSS {d} bytes\n", .{max_rss});
        return error.PeakMemoryGrewWithOutput;
    }
}
