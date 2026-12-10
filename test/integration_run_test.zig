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
    const first = parsed.object.get("cases").?.array.items[0].object;
    const command = first.get("mutation").?.object.get("runner_evidence").?.object.get("command").?.object;
    const original = command.get("original").?.string;
    try expect(std.mem.find(u8, original, ".zig-cache/zentinel/doctest-mutate/") != null);
    try expect(std.mem.find(u8, original, "src/doctest.zig") == null);
    try expectEqualStrings("docs/killed.md", first.get("file").?.string);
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
    };
    for (cases) |c| try expectAiFailure(try runInProject(a, tmp, c.argv), c.code_token);

    // The valid forms still work, with and without the optional report.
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
    // waits on it. The generous timeout means only the interrupt can end it.
    try tmp.dir.writeFile(io, .{ .sub_path = "hang.sh", .data = "sh -c 'echo $$ > sleeper.pid; exec sleep 300' &\nwait\n" });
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
