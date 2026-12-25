//! Real-binary tests for the CLI surface the presentation adapter owns: option
//! routing, config loading and diagnostics, project-root resolution, `init`,
//! `check`, `list-mutants`, diff scoping and report artifacts.
//!
//! src/cli.zig is the executable's root and cannot be imported by a unit test,
//! so these behaviours are pinned by spawning the built `zentinel`. build.zig
//! wires this file explicitly (like integration_run_test.zig) so it receives
//! the binary's path through the generated `integration_options` module.
//! Wherever a mutation run is needed the test command is `true`: these tests
//! are about what the CLI selects and writes, not about verdicts.
const std = @import("std");
const builtin = @import("builtin");
const options = @import("integration_options");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const read_limit = std.Io.Limit.limited(4 << 20);
const is_posix = builtin.os.tag != .windows and builtin.os.tag != .wasi;

const calc_src =
    \\pub fn add(a: i32, b: i32) i32 {
    \\    return a + b;
    \\}
    \\
;

const mixed_src =
    \\pub fn less(a: i32, b: i32) bool {
    \\    return a + b < a * b;
    \\}
    \\
;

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

const Outcome = struct {
    code: u8,
    stdout: []const u8,
    stderr: []const u8,
};

fn spawn(a: std.mem.Allocator, cwd: std.Io.Dir, argv: []const []const u8) !Outcome {
    const result = try std.process.run(a, std.testing.io, .{
        .argv = argv,
        .cwd = .{ .dir = cwd },
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
    });
    switch (result.term) {
        .exited => |code| return .{ .code = code, .stdout = result.stdout, .stderr = result.stderr },
        else => {
            std.debug.print("child did not exit normally; argv[0]={s} stderr:\n{s}\n", .{ argv[0], result.stderr });
            return error.ChildCrashed;
        },
    }
}

/// Run the built zentinel with `args` from `cwd`.
fn zentinel(a: std.mem.Allocator, cwd: std.Io.Dir, args: []const []const u8) !Outcome {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(a, try exePath(a));
    try argv.appendSlice(a, args);
    return spawn(a, cwd, argv.items);
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) == null) {
        std.debug.print("expected to find:\n  {s}\nin:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

fn expectAbsent(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.find(u8, haystack, needle) != null) {
        std.debug.print("expected NOT to find:\n  {s}\nin:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedAbsent;
    }
}

/// A coded usage/config failure: the given exit code, one stderr line carrying
/// the code, and never a Zig error trace.
fn expectCoded(out: Outcome, exit_code: u8, code: []const u8) !void {
    if (out.code != exit_code) {
        std.debug.print("exit {d}, expected {d}; stdout:\n{s}\nstderr:\n{s}\n", .{ out.code, exit_code, out.stdout, out.stderr });
        return error.TestUnexpectedExit;
    }
    try expectContains(out.stderr, code);
    try expectNoTrace(out.stderr);
}

fn expectNoTrace(stderr: []const u8) !void {
    try expectAbsent(stderr, "error return trace");
    try expectAbsent(stderr, "panic");
    try expectAbsent(stderr, "src/cli.zig");
    try expectAbsent(stderr, "Unwind");
}

fn expectOk(out: Outcome) !void {
    if (out.code != 0) {
        std.debug.print("exit {d}, expected 0; stdout:\n{s}\nstderr:\n{s}\n", .{ out.code, out.stdout, out.stderr });
        return error.TestUnexpectedExit;
    }
}

fn exists(dir: std.Io.Dir, sub_path: []const u8) bool {
    dir.access(std.testing.io, sub_path, .{}) catch return false;
    return true;
}

/// A minimal project: one source file and a config whose test command is `true`.
fn writeProject(dir: std.Io.Dir, prefix: []const u8, a: std.mem.Allocator, config_text: []const u8) !void {
    const io = std.testing.io;
    try dir.createDirPath(io, try std.Io.Dir.path.join(a, &.{ prefix, "src" }));
    try dir.writeFile(io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ prefix, "src/calc.zig" }), .data = calc_src });
    try dir.writeFile(io, .{ .sub_path = try std.Io.Dir.path.join(a, &.{ prefix, "zentinel.toml" }), .data = config_text });
}

const true_config =
    \\[project]
    \\name = "cli"
    \\
    \\[mutators]
    \\enabled = ["arithmetic_add_sub"]
    \\
    \\[test]
    \\commands = ["true"]
    \\
;

/// The sorted, de-duplicated `file` values of a JSON report or listing.
fn mutantFiles(a: std.mem.Allocator, json: []const u8) ![]const []const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{}) catch |err| {
        std.debug.print("not valid JSON ({s}):\n{s}\n", .{ @errorName(err), json });
        return err;
    };
    var files: std.ArrayList([]const u8) = .empty;
    outer: for (parsed.object.get("mutants").?.array.items) |m| {
        const file = m.object.get("file").?.string;
        for (files.items) |seen| {
            if (std.mem.eql(u8, seen, file)) continue :outer;
        }
        try files.append(a, file);
    }
    std.mem.sort([]const u8, files.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .lt;
        }
    }.lt);
    return files.items;
}

fn mutantField(a: std.mem.Allocator, json: []const u8, field: []const u8) ![]const []const u8 {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    var values: std.ArrayList([]const u8) = .empty;
    for (parsed.object.get("mutants").?.array.items) |m| try values.append(a, m.object.get(field).?.string);
    return values.items;
}

/// True when this process can read a mode-000 directory anyway (root), which
/// makes a permission-based reproduction meaningless.
fn permissionsAreNotEnforced(dir: std.Io.Dir) !bool {
    const io = std.testing.io;
    try dir.createDirPath(io, "perm_probe");
    try dir.setFilePermissions(io, "perm_probe", std.Io.File.Permissions.fromMode(0), .{});
    defer dir.setFilePermissions(io, "perm_probe", std.Io.File.Permissions.fromMode(0o755), .{}) catch {};
    var opened = dir.openDir(io, "perm_probe", .{ .iterate = true }) catch return false;
    opened.close(io);
    return true;
}

// --- Option routing --------------------------------------------------------------

test "check and version reject arguments they do not own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, ".", a, true_config);

    const unknown = try zentinel(a, tmp.dir, &.{ "check", "--frobnicate" });
    try expectCoded(unknown, 2, "ZNTL_CLI_INVALID_OPTION");
    try expectContains(unknown.stderr, "--frobnicate");
    try expectEqualStrings("", unknown.stdout);

    const positional = try zentinel(a, tmp.dir, &.{ "check", "bogus" });
    try expectCoded(positional, 2, "ZNTL_CLI_INVALID_OPTION");
    try expectContains(positional.stderr, "bogus");

    for ([_][]const []const u8{ &.{ "version", "extra" }, &.{ "version", "--frobnicate" } }) |args| {
        const out = try zentinel(a, tmp.dir, args);
        try expectCoded(out, 2, "ZNTL_CLI_INVALID_OPTION");
        try expectContains(out.stderr, args[1]);
        try expectEqualStrings("", out.stdout);
    }

    // The option every command accepts for uniformity still works.
    try expectOk(try zentinel(a, tmp.dir, &.{ "version", "--no-color" }));
    try expectOk(try zentinel(a, tmp.dir, &.{ "check", "--no-color" }));
}

// `version` probes Zig from the process's own working directory. Handing that
// pseudo directory handle to the spawner panicked on macOS (Debug) or reported
// Zig as missing (release); Linux happened to tolerate it.
test "regression: version finds the Zig on PATH from the process's own directory" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const out = try zentinel(a, tmp.dir, &.{"version"});
    try expectOk(out);
    try expectContains(out.stdout, "zentinel ");
    try expectAbsent(out.stderr, "ZNTL_ZIG_NOT_FOUND");
    try expectNoTrace(out.stderr);
}

test "top-level -h prints help and an unknown short option is rejected as an option" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const help = try zentinel(a, tmp.dir, &.{"-h"});
    try expectOk(help);
    try expectContains(help.stdout, "Usage:\n  zentinel <command> [options]");

    const after_global = try zentinel(a, tmp.dir, &.{ "--config", "x.toml", "--help" });
    try expectOk(after_global);
    try expectContains(after_global.stdout, "Usage:\n  zentinel <command> [options]");

    const unknown = try zentinel(a, tmp.dir, &.{"-x"});
    try expectCoded(unknown, 2, "ZNTL_CLI_INVALID_OPTION");
    try expectAbsent(unknown.stderr, "ZNTL_CLI_UNKNOWN_COMMAND");
}

test "--config and --root are accepted after check, list-mutants and run" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, "proj", a, true_config);
    // The same config under a second name, so --config is observably honored.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "proj/alt.toml", .data = true_config });

    const check = try zentinel(a, tmp.dir, &.{ "check", "--root", "proj", "--config", "alt.toml" });
    try expectOk(check);
    try expectContains(check.stdout, "check: configuration and environment OK");

    const listing = try zentinel(a, tmp.dir, &.{ "list-mutants", "--config", "alt.toml", "--root", "proj", "--format", "json" });
    try expectOk(listing);
    const files = try mutantFiles(a, listing.stdout);
    try expectEqual(@as(usize, 1), files.len);
    try expectEqualStrings("src/calc.zig", files[0]);

    const run = try zentinel(a, tmp.dir, &.{ "run", "--root", "proj", "--config", "alt.toml", "--report", "json" });
    try expectOk(run);
    try expectEqual(@as(usize, 1), (try mutantFiles(a, run.stdout)).len);

    // A missing local config is reported under the path the user gave.
    const missing = try zentinel(a, tmp.dir, &.{ "list-mutants", "--root", "proj", "--config", "nope.toml" });
    try expectCoded(missing, 2, "ZNTL_CONFIG_NOT_FOUND");
    try expectContains(missing.stderr, "nope.toml");
}

test "a duplicated or global-plus-local --config/--root is a usage error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, ".", a, true_config);

    for ([_][]const []const u8{
        &.{ "--config", "zentinel.toml", "--config", "zentinel.toml", "check" },
        &.{ "--root", ".", "--root", ".", "list-mutants" },
        &.{ "--config", "zentinel.toml", "check", "--config", "zentinel.toml" },
        &.{ "--config", "zentinel.toml", "list-mutants", "--config", "zentinel.toml" },
        &.{ "--root", ".", "run", "--root", "." },
        &.{ "check", "--root", ".", "--root", "." },
        &.{ "list-mutants", "--backend", "ast", "--backend", "ast" },
        &.{ "init", "--force", "--name", "a", "--name", "b" },
    }) |args| {
        const out = try zentinel(a, tmp.dir, args);
        try expectCoded(out, 2, "ZNTL_CLI_INVALID_OPTION");
        try expectEqualStrings("", out.stdout);
    }
}

// --- Project root resolution --------------------------------------------------------

test "a --root that cannot be opened is a coded usage error for every project command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    for ([_][]const []const u8{
        &.{ "--root", "does/not/exist", "check" },
        &.{ "--root", "does/not/exist", "run" },
        &.{ "--root", "does/not/exist", "list-mutants" },
        &.{ "--root", "does/not/exist", "doctest" },
        &.{ "--root", "does/not/exist", "doctest", "suggest-missing" },
        &.{ "--root", "does/not/exist", "explain", "m_x" },
        &.{ "--root", "does/not/exist", "suggest", "m_x" },
        &.{ "--root", "does/not/exist", "review-tests" },
        &.{ "check", "--root", "does/not/exist" },
        &.{ "run", "--root", "does/not/exist" },
        &.{ "list-mutants", "--root", "does/not/exist" },
    }) |args| {
        const out = try zentinel(a, tmp.dir, args);
        try expectCoded(out, 2, "ZNTL_CLI_INVALID_OPTION");
        try expectContains(out.stderr, "--root");
        try expectContains(out.stderr, "does/not/exist");
        // The config path is not the problem and must not be blamed.
        try expectAbsent(out.stderr, "--config must stay within");
    }

    const empty = try zentinel(a, tmp.dir, &.{ "--root", "", "check" });
    try expectCoded(empty, 2, "ZNTL_CLI_INVALID_OPTION");
    try expectContains(empty.stderr, "--root");
    try expectAbsent(empty.stderr, "--config must stay within");
}

test "a relative --root with .. and a symlinked --root resolve to the project" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, "sub/proj", a, true_config);
    try tmp.dir.createDirPath(io, "elsewhere");
    var elsewhere = try tmp.dir.openDir(io, "elsewhere", .{});
    defer elsewhere.close(io);

    const dotdot = try zentinel(a, elsewhere, &.{ "--root", "../sub/proj", "check" });
    try expectOk(dotdot);
    const listed = try zentinel(a, elsewhere, &.{ "--root", "../sub/proj", "list-mutants", "--format", "json" });
    try expectOk(listed);
    try expectEqualStrings("src/calc.zig", (try mutantFiles(a, listed.stdout))[0]);

    if (!is_posix) return;
    try tmp.dir.symLink(io, "sub/proj", "link", .{ .is_directory = true });
    const linked = try zentinel(a, tmp.dir, &.{ "--root", "link", "check" });
    try expectOk(linked);

    // A config that really leaves the selected root is still refused.
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.toml", .data = true_config });
    const escaping = try zentinel(a, tmp.dir, &.{ "--root", "sub/proj", "--config", "../../outside.toml", "check" });
    try expect(escaping.code == 2);
    try expectContains(escaping.stderr, "--config must stay within the project root");
}

test "project.root is resolved against the selected root, wherever the config file lives" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ci");
    try tmp.dir.createDirPath(io, "pkg/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/src/calc.zig", .data = calc_src });
    // The config sits in ci/, but `root = "pkg"` names <selected root>/pkg, not
    // ci/pkg: the documented layout of the repository's own dogfood configs.
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/zentinel.toml", .data =
        \\[project]
        \\name = "nested"
        \\root = "pkg"
        \\
        \\[mutators]
        \\enabled = ["arithmetic_add_sub"]
        \\
        \\[test]
        \\commands = ["true"]
        \\
    });

    try expectOk(try zentinel(a, tmp.dir, &.{ "--config", "ci/zentinel.toml", "check" }));
    const listed = try zentinel(a, tmp.dir, &.{ "--config", "ci/zentinel.toml", "list-mutants", "--format", "json" });
    try expectOk(listed);
    const files = try mutantFiles(a, listed.stdout);
    try expectEqual(@as(usize, 1), files.len);
    try expectEqualStrings("src/calc.zig", files[0]);
}

// --- Config loading and diagnostics ----------------------------------------------------

test "a config that exists but cannot be read is not reported as missing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // A directory where the config file should be.
    try tmp.dir.createDirPath(io, "dir/zentinel.toml");
    var dir = try tmp.dir.openDir(io, "dir", .{});
    defer dir.close(io);
    for ([_][]const []const u8{ &.{"check"}, &.{"list-mutants"}, &.{"run"} }) |args| {
        const out = try zentinel(a, dir, args);
        try expectCoded(out, 2, "ZNTL_CONFIG_IO_FAILED");
        try expectContains(out.stderr, "zentinel.toml");
        try expectAbsent(out.stderr, "ZNTL_CONFIG_NOT_FOUND");
    }

    // A config over the 1 MiB limit.
    try tmp.dir.createDirPath(io, "big");
    const filler = try a.alloc(u8, (1 << 20) + 64);
    @memset(filler, '#');
    try tmp.dir.writeFile(io, .{ .sub_path = "big/zentinel.toml", .data = filler });
    var big = try tmp.dir.openDir(io, "big", .{});
    defer big.close(io);
    for ([_][]const []const u8{ &.{"check"}, &.{"list-mutants"} }) |args| {
        const out = try zentinel(a, big, args);
        try expectCoded(out, 2, "ZNTL_CONFIG_IO_FAILED");
        try expectContains(out.stderr, "1 MiB");
        try expectAbsent(out.stderr, "ZNTL_CONFIG_NOT_FOUND");
    }
}

test "every command renders a config error with the config path, line and key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ci");
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/zentinel.toml", .data = "[project]\nname = \"x\"\nbogus = 1\n" });

    for ([_][]const []const u8{
        &.{ "--config", "ci/zentinel.toml", "check" },
        &.{ "--config", "ci/zentinel.toml", "list-mutants" },
        &.{ "--config", "ci/zentinel.toml", "run" },
        &.{ "--config", "ci/zentinel.toml", "doctest" },
    }) |args| {
        const out = try zentinel(a, tmp.dir, args);
        try expectCoded(out, 2, "ZNTL_CONFIG_UNKNOWN_KEY");
        try expectContains(out.stderr, "ci/zentinel.toml:3: ");
        try expectContains(out.stderr, "[project.bogus]");
    }

    // A value error names its key and line the same way.
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/zentinel.toml", .data = "[project]\nname = \"x\"\n\n[test]\ntimeout_ms = 0\n" });
    const value = try zentinel(a, tmp.dir, &.{ "--config", "ci/zentinel.toml", "check" });
    try expectCoded(value, 2, "ZNTL_CONFIG_INVALID_VALUE");
    try expectContains(value.stderr, "ci/zentinel.toml:5: ");
    try expectContains(value.stderr, "[test.timeout_ms]");
}

test "check rejects what run and list-mutants would reject on the filesystem" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // project.root that does not exist.
    try tmp.dir.createDirPath(io, "noroot");
    try tmp.dir.writeFile(io, .{ .sub_path = "noroot/zentinel.toml", .data = "[project]\nname = \"x\"\nroot = \"nope\"\n" });
    var noroot = try tmp.dir.openDir(io, "noroot", .{});
    defer noroot.close(io);
    const missing = try zentinel(a, noroot, &.{"check"});
    try expectCoded(missing, 2, "ZNTL_CONFIG_INVALID_VALUE");
    try expectContains(missing.stderr, "project.root");
    try expectEqualStrings("", missing.stdout);
    // list-mutants refuses the same config, also without a trace.
    const listed = try zentinel(a, noroot, &.{"list-mutants"});
    try expect(listed.code == 2);
    try expectNoTrace(listed.stderr);

    // Values that normalise to the project root itself.
    for ([_][]const u8{
        "[report]\noutput_dir = \"\"\n",
        "[report]\noutput_dir = \".\"\n",
        "[cache]\ndirectory = \"\"\n",
        "[project]\nroot = \"\"\n",
    }) |toml| {
        try tmp.dir.writeFile(io, .{ .sub_path = "noroot/zentinel.toml", .data = toml });
        const out = try zentinel(a, noroot, &.{"check"});
        try expectCoded(out, 2, "ZNTL_CONFIG_INVALID_VALUE");
    }

    if (!is_posix) return;
    // report.output_dir that leaves the project through a symlink.
    try writeProject(tmp.dir, "proj", a,
        \\[project]
        \\name = "x"
        \\
        \\[test]
        \\commands = ["true"]
        \\
        \\[report]
        \\output_dir = "out"
        \\
    );
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.symLink(io, "../outside", "proj/out", .{ .is_directory = true });
    var proj = try tmp.dir.openDir(io, "proj", .{});
    defer proj.close(io);
    const symlinked = try zentinel(a, proj, &.{"check"});
    try expectCoded(symlinked, 2, "ZNTL_CONFIG_INVALID_VALUE");
    try expectContains(symlinked.stderr, "report.output_dir");
}

// --- init ----------------------------------------------------------------------------

test "init writes a config that check accepts for names and commands that need escaping" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const created = try zentinel(a, tmp.dir, &.{ "init", "--name", "my\\proj", "--test-command", "zig test 'src/a\\ b.zig'", "--no-color" });
    try expectOk(created);
    try expectEqualStrings("created zentinel.toml\n", created.stdout);
    const check = try zentinel(a, tmp.dir, &.{"check"});
    try expectOk(check);

    // A value the grammar cannot express is refused up front and nothing changes.
    const before = try tmp.dir.readFileAlloc(io, "zentinel.toml", a, read_limit);
    for ([_][]const u8{ "", "   ", "zig build test | tee log", "FOO=1 zig build test" }) |cmd| {
        const out = try zentinel(a, tmp.dir, &.{ "init", "--force", "--test-command", cmd });
        try expectCoded(out, 2, "ZNTL_CLI_INVALID_OPTION");
        try expectEqualStrings("", out.stdout);
    }
    try expectEqualStrings(before, try tmp.dir.readFileAlloc(io, "zentinel.toml", a, read_limit));

    if (!is_posix) return;
    // The inferred name comes from the directory, which may hold a backslash.
    try tmp.dir.createDirPath(io, "we\\ird");
    var weird = try tmp.dir.openDir(io, "we\\ird", .{});
    defer weird.close(io);
    try expectOk(try zentinel(a, weird, &.{"init"}));
    try expectOk(try zentinel(a, weird, &.{"check"}));
}

test "init reports a failed write with a code and never claims it created the file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // zentinel.toml is a directory: the write cannot succeed.
    try tmp.dir.createDirPath(io, "isdir/zentinel.toml");
    var isdir = try tmp.dir.openDir(io, "isdir", .{});
    defer isdir.close(io);
    const dir_out = try zentinel(a, isdir, &.{ "init", "--force" });
    try expectCoded(dir_out, 2, "ZNTL_CONFIG_IO_FAILED");
    try expectAbsent(dir_out.stdout, "created");

    if (!is_posix) return;
    // zentinel.toml is a symlink leaving the project: refused, nothing printed
    // to stdout, nothing written through the link.
    try tmp.dir.createDirPath(io, "linked");
    try tmp.dir.symLink(io, "../escaped.toml", "linked/zentinel.toml", .{});
    var linked = try tmp.dir.openDir(io, "linked", .{});
    defer linked.close(io);
    const link_out = try zentinel(a, linked, &.{ "init", "--force" });
    try expect(link_out.code == 2);
    try expectAbsent(link_out.stdout, "created");
    try expect(!exists(tmp.dir, "escaped.toml"));

    // A directory the user cannot write to.
    if (try permissionsAreNotEnforced(tmp.dir)) return;
    try tmp.dir.createDirPath(io, "readonly");
    try tmp.dir.setFilePermissions(io, "readonly", std.Io.File.Permissions.fromMode(0o555), .{});
    defer tmp.dir.setFilePermissions(io, "readonly", std.Io.File.Permissions.fromMode(0o755), .{}) catch {};
    var readonly = try tmp.dir.openDir(io, "readonly", .{});
    defer readonly.close(io);
    const ro_out = try zentinel(a, readonly, &.{"init"});
    try expectCoded(ro_out, 2, "ZNTL_CONFIG_IO_FAILED");
    try expectAbsent(ro_out.stdout, "created");
}

// --- Selection: operators, backends, scope ------------------------------------------------

test "--operator for an operator the config does not enable is an error, not an empty result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, ".", a, true_config);

    const Case = struct { args: []const []const u8, needle: []const u8 };
    for ([_]Case{
        .{ .args = &.{ "list-mutants", "--operator", "boolean_literal" }, .needle = "boolean_literal is not enabled" },
        .{ .args = &.{ "run", "--operator", "boolean_literal" }, .needle = "boolean_literal is not enabled" },
        // A preview operator has no collector at all.
        .{ .args = &.{ "list-mutants", "--operator", "defer_remove" }, .needle = "preview operator" },
        .{ .args = &.{ "run", "--operator", "defer_remove" }, .needle = "preview operator" },
    }) |case| {
        const out = try zentinel(a, tmp.dir, case.args);
        try expectCoded(out, 2, "ZNTL_CLI_INVALID_OPTION");
        try expectContains(out.stderr, case.needle);
        try expectEqualStrings("", out.stdout);
    }
    // The enabled operator still lists.
    const ok = try zentinel(a, tmp.dir, &.{ "list-mutants", "--operator", "arithmetic_add_sub" });
    try expectOk(ok);
    try expectContains(ok.stdout, "1 mutants");
}

test "the zir backend honors [mutators] enabled, --operator and backend.default" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/mixed.zig", .data = mixed_src });

    // enabled: only arithmetic_add_sub, although the file also holds `<` and `*`.
    try tmp.dir.writeFile(io, .{ .sub_path = "zentinel.toml", .data =
        \\[project]
        \\name = "zir"
        \\
        \\[mutators]
        \\enabled = ["arithmetic_add_sub"]
        \\
    });
    // `--backend zir` is the experimental CLI opt-in; no config opt-in needed.
    const enabled_only = try zentinel(a, tmp.dir, &.{ "list-mutants", "--backend", "zir", "--format", "json" });
    try expectOk(enabled_only);
    const enabled_ops = try mutantField(a, enabled_only.stdout, "operator");
    try expectEqual(@as(usize, 1), enabled_ops.len);
    try expectEqualStrings("arithmetic_add_sub", enabled_ops[0]);
    try expectEqualStrings("zir", (try mutantField(a, enabled_only.stdout, "backend"))[0]);

    // --operator narrows the zir listing like the stable one.
    try tmp.dir.writeFile(io, .{ .sub_path = "zentinel.toml", .data =
        \\[project]
        \\name = "zir"
        \\
        \\[backend]
        \\default = "zir"
        \\experimental = ["zir"]
        \\
    });
    const filtered = try zentinel(a, tmp.dir, &.{ "list-mutants", "--backend", "zir", "--operator", "comparison_boundary", "--format", "json" });
    try expectOk(filtered);
    const filtered_ops = try mutantField(a, filtered.stdout, "operator");
    try expect(filtered_ops.len > 0);
    for (filtered_ops) |op| try expectEqualStrings("comparison_boundary", op);

    // backend.default selects the backend when --backend is not given...
    const by_default = try zentinel(a, tmp.dir, &.{ "list-mutants", "--format", "json" });
    try expectOk(by_default);
    const default_backends = try mutantField(a, by_default.stdout, "backend");
    try expect(default_backends.len > 0);
    for (default_backends) |b| try expectEqualStrings("zir", b);
    // ...and an explicit --backend ast still wins.
    const explicit_ast = try zentinel(a, tmp.dir, &.{ "list-mutants", "--backend", "ast", "--format", "json" });
    try expectOk(explicit_ast);
    for (try mutantField(a, explicit_ast.stdout, "backend")) |b| try expectEqualStrings("ast", b);
}

fn git(a: std.mem.Allocator, cwd: std.Io.Dir, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ "git", "-c", "user.email=test@example.invalid", "-c", "user.name=test", "-c", "commit.gpgsign=false" });
    try argv.appendSlice(a, args);
    const out = try spawn(a, cwd, argv.items);
    if (out.code != 0) {
        std.debug.print("git failed ({d}): {s}\n", .{ out.code, out.stderr });
        return error.GitFailed;
    }
}

test "diff scope keeps files git would quote and includes untracked files" {
    if (!is_posix) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // No git, no diff scope to test.
    _ = spawn(a, tmp.dir, &.{ "git", "--version" }) catch return error.SkipZigTest;

    try writeProject(tmp.dir, "proj", a, true_config);
    var proj = try tmp.dir.openDir(io, "proj", .{});
    defer proj.close(io);
    // A non-ASCII name: git C-quotes it ("src/caf\303\251.zig") unless asked not to.
    try proj.writeFile(io, .{ .sub_path = "src/caf\xc3\xa9.zig", .data = calc_src });
    try proj.writeFile(io, .{ .sub_path = "src/untouched.zig", .data = calc_src });
    try proj.writeFile(io, .{ .sub_path = ".gitignore", .data = ".zig-cache/\nzig-out/\nsrc/ignored.zig\n" });
    try git(a, proj, &.{ "init", "-q", "." });
    try git(a, proj, &.{ "add", "-A" });
    try git(a, proj, &.{ "commit", "-q", "-m", "init" });

    // Change the quoted-name file, add an untracked file (with a space) and an
    // ignored one.
    try proj.writeFile(io, .{ .sub_path = "src/caf\xc3\xa9.zig", .data = calc_src ++ "// changed\n" });
    try proj.writeFile(io, .{ .sub_path = "src/new file.zig", .data = calc_src });
    try proj.writeFile(io, .{ .sub_path = "src/ignored.zig", .data = calc_src });

    for ([_][]const []const u8{
        &.{ "run", "--changed-only", "--report", "json" },
        &.{ "run", "--diff", "HEAD", "--report", "json" },
    }) |args| {
        const out = try zentinel(a, proj, args);
        try expectOk(out);
        const files = try mutantFiles(a, out.stdout);
        try expectEqual(@as(usize, 2), files.len);
        try expectEqualStrings("src/caf\xc3\xa9.zig", files[0]);
        try expectEqualStrings("src/new file.zig", files[1]);
    }
}

// With no .gitignore, `git ls-files --others` listed every untracked file of
// the project, `.zig-cache` included. Past 1 MiB of listing the diff scope
// failed with a bare `GitFailed`, blaming the repository.
test "regression: a large untracked .zig-cache does not fail the diff scope" {
    if (!is_posix) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    _ = spawn(a, tmp.dir, &.{ "git", "--version" }) catch return error.SkipZigTest;

    try writeProject(tmp.dir, "proj", a, true_config);
    var proj = try tmp.dir.openDir(io, "proj", .{});
    defer proj.close(io);
    try proj.writeFile(io, .{ .sub_path = "src/other.zig", .data = calc_src });
    try git(a, proj, &.{ "init", "-q", "." });
    try git(a, proj, &.{ "add", "-A" });
    try git(a, proj, &.{ "commit", "-q", "-m", "init" });
    try proj.writeFile(io, .{ .sub_path = "src/calc.zig", .data = calc_src ++ "// changed\n" });
    // Over 1 MiB of untracked paths, none of them a source.
    try proj.createDirPath(io, ".zig-cache/o");
    const long: [200]u8 = @splat('x');
    for (0..5500) |i| {
        try proj.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, ".zig-cache/o/{s}{d}", .{ &long, i }), .data = "" });
    }

    const out = try zentinel(a, proj, &.{ "run", "--changed-only", "--report", "json" });
    try expectOk(out);
    const files = try mutantFiles(a, out.stdout);
    try expectEqual(@as(usize, 1), files.len);
    try expectEqualStrings("src/calc.zig", files[0]);
}

test "a failed git query names the command and git's own reason" {
    if (!is_posix) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    _ = spawn(a, tmp.dir, &.{ "git", "--version" }) catch return error.SkipZigTest;

    try writeProject(tmp.dir, "proj", a, true_config);
    var proj = try tmp.dir.openDir(io, "proj", .{});
    defer proj.close(io);
    try git(a, proj, &.{ "init", "-q", "." });
    try git(a, proj, &.{ "add", "-A" });
    try git(a, proj, &.{ "commit", "-q", "-m", "init" });

    const out = try zentinel(a, proj, &.{ "run", "--diff", "no-such-ref" });
    try expectCoded(out, 2, "ZNTL_DIFF_SCOPE_FAILED");
    try expectContains(out.stderr, "`git -c core.quotePath=false diff");
    try expectContains(out.stderr, "exited with code 128: fatal:");
    try expectContains(out.stderr, "no-such-ref");
}

// A run with nothing to mutate reported "0 mutants" and exit code 0, even
// with --fail-on-survivors, after running the baseline.
test "regression: a run whose include rules select no source fails before the baseline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, ".", a, true_config);
    // The only source sits outside the default include (`src/**/*.zig`).
    try tmp.dir.rename("src/calc.zig", tmp.dir, "calc.zig", io);

    const out = try zentinel(a, tmp.dir, &.{ "run", "--fail-on-survivors" });
    try expectCoded(out, 2, "ZNTL_PROJECT_NO_SOURCES");
    try expect(!exists(tmp.dir, "zig-out/zentinel/report.json"));
}

test "regression: run --mutant with an ID no mutant has is a usage error naming it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, ".", a, true_config);

    const typo = try zentinel(a, tmp.dir, &.{ "run", "--mutant", "m_nosuchmutant", "--fail-on-survivors" });
    try expectCoded(typo, 2, "ZNTL_CLI_INVALID_OPTION");
    try expectContains(typo.stderr, "m_nosuchmutant");
    // A display number is not an ID; say so.
    const number = try zentinel(a, tmp.dir, &.{ "run", "--mutant", "1" });
    try expectCoded(number, 2, "ZNTL_CLI_INVALID_OPTION");
    try expectContains(number.stderr, "not the number a report shows");
}

test "--scope-files entries are matched in canonical form and a miss is announced" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, ".", a, true_config);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/other.zig", .data = calc_src });

    const out = try zentinel(a, tmp.dir, &.{ "run", "--scope-files", "./src/calc.zig,src/missing.zig", "--report", "json" });
    try expectOk(out);
    const files = try mutantFiles(a, out.stdout);
    try expectEqual(@as(usize, 1), files.len);
    try expectEqualStrings("src/calc.zig", files[0]);
    try expectContains(out.stderr, "src/missing.zig");
}

// --- Report artifacts ----------------------------------------------------------------------

test "report.formats lists the artifact files a run writes to report.output_dir" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, ".", a, true_config ++
        \\
        \\[report]
        \\formats = ["text", "jsonl", "junit"]
        \\output_dir = "out/reports"
        \\
    );

    try expectOk(try zentinel(a, tmp.dir, &.{ "run", "--quiet" }));
    // The canonical JSON report is always written; each listed format adds a file.
    for ([_][]const u8{ "report.json", "report.txt", "report.jsonl", "report.junit.xml" }) |name| {
        const path = try std.Io.Dir.path.join(a, &.{ "out/reports", name });
        if (!exists(tmp.dir, path)) {
            std.debug.print("missing report artifact: {s}\n", .{path});
            return error.TestMissingArtifact;
        }
    }
    const junit = try tmp.dir.readFileAlloc(io, "out/reports/report.junit.xml", a, read_limit);
    try expectContains(junit, "<testsuite");
    const jsonl = try tmp.dir.readFileAlloc(io, "out/reports/report.jsonl", a, read_limit);
    try expectContains(jsonl, "zentinel.report.v1");

    // A format that is not listed is not written.
    try tmp.dir.deleteTree(io, "out");
    try tmp.dir.writeFile(io, .{ .sub_path = "zentinel.toml", .data = true_config ++
        \\
        \\[report]
        \\formats = ["json"]
        \\output_dir = "out/reports"
        \\
    });
    try expectOk(try zentinel(a, tmp.dir, &.{ "run", "--quiet" }));
    try expect(exists(tmp.dir, "out/reports/report.json"));
    try expect(!exists(tmp.dir, "out/reports/report.txt"));
    try expect(!exists(tmp.dir, "out/reports/report.junit.xml"));
}

// --- Filesystem safety -----------------------------------------------------------------------

test "the stale-workspace sweep never deletes through a symlinked .zig-cache" {
    if (!is_posix) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, "proj", a, true_config);
    // Another project's (or a shared cache's) run workspaces, outside this one.
    try tmp.dir.createDirPath(io, "shared/zentinel/workspaces/run_0000000000_other");
    try tmp.dir.writeFile(io, .{ .sub_path = "shared/zentinel/workspaces/run_0000000000_other/keep.txt", .data = "not ours\n" });
    try tmp.dir.symLink(io, "../shared", "proj/.zig-cache", .{ .is_directory = true });

    var proj = try tmp.dir.openDir(io, "proj", .{});
    defer proj.close(io);
    const out = try zentinel(a, proj, &.{ "run", "--quiet" });
    try expectNoTrace(out.stderr);
    try expect(exists(tmp.dir, "shared/zentinel/workspaces/run_0000000000_other/keep.txt"));
}

test "an unreadable directory is a coded error only when it may hold sources" {
    if (!is_posix) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    if (try permissionsAreNotEnforced(tmp.dir)) return error.SkipZigTest;

    try writeProject(tmp.dir, "proj", a, true_config);
    var proj = try tmp.dir.openDir(io, "proj", .{});
    defer proj.close(io);
    const none = std.Io.File.Permissions.fromMode(0);
    const rwx = std.Io.File.Permissions.fromMode(0o755);

    // Outside the include set: never opened, so it cannot fail the command.
    try proj.createDirPath(io, "private");
    try proj.setFilePermissions(io, "private", none, .{});
    defer proj.setFilePermissions(io, "private", rwx, .{}) catch {};
    const pruned = try zentinel(a, proj, &.{"list-mutants"});
    try expectOk(pruned);
    try expectContains(pruned.stdout, "1 mutants");

    // Inside the include set: the listing would be incomplete, so say so.
    try proj.createDirPath(io, "src/locked");
    try proj.setFilePermissions(io, "src/locked", none, .{});
    defer proj.setFilePermissions(io, "src/locked", rwx, .{}) catch {};
    for ([_][]const []const u8{ &.{"list-mutants"}, &.{"run"} }) |args| {
        const out = try zentinel(a, proj, args);
        try expectCoded(out, 2, "ZNTL_SOURCE_READ_FAILED");
        try expectContains(out.stderr, "src/locked");
    }
}

test "a stdout write failure ends with one diagnostic line and the internal-error exit code" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, ".", a, true_config);

    // /dev/full accepts the open and fails every write with ENOSPC.
    const out = try spawn(a, tmp.dir, &.{ "sh", "-c", "\"$0\" list-mutants > /dev/full", try exePath(a) });
    try expectEqual(@as(u8, 4), out.code);
    try expectNoTrace(out.stderr);
    try expectContains(out.stderr, "could not write to stdout");
    try expectEqual(@as(usize, 1), std.mem.count(u8, out.stderr, "\n"));
}

// A shell redirect hands zentinel a file descriptor that may already hold
// output (`(echo BEFORE; zentinel version) > f`) or that it shares between
// stdout and stderr (`> f 2>&1`). zentinel must append at the descriptor's
// offset; writing each stream from offset 0 lost the earlier text.
test "regression: stdout and stderr redirected to one file keep each other's output" {
    if (!is_posix) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, ".", a, true_config);
    const exe = try exePath(a);

    try expectOk(try spawn(a, tmp.dir, &.{ "sh", "-c", "(echo BEFORE; \"$0\" version) > version.txt", exe }));
    const version = try tmp.dir.readFileAlloc(io, "version.txt", a, read_limit);
    if (!std.mem.startsWith(u8, version, "BEFORE\nzentinel ")) {
        std.debug.print("version.txt:\n{s}\n", .{version});
        return error.TestEarlierOutputLost;
    }

    try expectOk(try spawn(a, tmp.dir, &.{ "sh", "-c", "\"$0\" run > both.txt 2>&1", exe }));
    const both = try tmp.dir.readFileAlloc(io, "both.txt", a, read_limit);
    // The progress line (stderr) and the text report (stdout) are both there.
    try expectContains(both, "[1/1] survived arithmetic_add_sub src/calc.zig:2\n");
    try expectContains(both, "1 mutant: 0 killed, 1 survived\n");
}

// A source file name is project data: printed raw, a name holding a newline and
// an escape sequence forged a summary line on stderr and in the text report.
test "regression: progress lines and the text report escape a file name's control characters" {
    if (!is_posix) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "src/x.zig:1\n0 mutants: 0 killed, 0 survived\n\x1b[2Ky.zig",
        .data = "pub fn less(a: i32, b: i32) bool {\n    return a < b;\n}\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "zentinel.toml", .data =
        \\[project]
        \\name = "cli"
        \\include = ["src/**"]
        \\
        \\[mutators]
        \\enabled = ["comparison_boundary"]
        \\
        \\[test]
        \\commands = ["true"]
        \\selection = "all"
        \\
    });

    const out = try zentinel(a, tmp.dir, &.{"run"});
    try expectOk(out);
    const shown = "src/x.zig:1\\n0 mutants: 0 killed, 0 survived\\n\\x1b[2Ky.zig:2";
    try expectEqualStrings(try std.fmt.allocPrint(a, "[1/1] survived comparison_boundary {s}\n", .{shown}), out.stderr);
    try expectContains(out.stdout, try std.fmt.allocPrint(a, "survived 1 comparison_boundary {s}\n", .{shown}));
    // No raw escape byte, and no line that starts like a summary but the real one.
    try expect(std.mem.findScalar(u8, out.stdout, 0x1b) == null);
    try expectAbsent(out.stdout, "\n0 mutants: ");
    try expect(std.mem.endsWith(u8, out.stdout, "\n1 mutant: 0 killed, 1 survived\n"));
    const text_artifact = try tmp.dir.readFileAlloc(io, "zig-out/zentinel/report.txt", a, read_limit);
    try expectEqualStrings(out.stdout, text_artifact);
}

test "regression: stderr messages escape the project file names they print" {
    if (!is_posix) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    // A symlink source discovery skips and the workspace copy leaves out; the
    // baseline passes only in the project root, so the note lists what was left
    // out. Its name forged an error line and drove the terminal.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, ".", a, try std.mem.replaceOwned(u8, a, true_config, "\"true\"", "\"test -d .git\""));
    try tmp.dir.createDirPath(io, ".git");
    try tmp.dir.symLink(io, "/nonexistent", "src/abs\x1b[31m\nerror: forged.zig", .{});
    const failed = try zentinel(a, tmp.dir, &.{"run"});
    const shown = "src/abs\\x1b[31m\\nerror: forged.zig";
    try expectContains(failed.stderr, "note: skipped symlink " ++ shown ++ ": source discovery does not follow symbolic links\n");
    try expectContains(failed.stderr, "note:   " ++ shown ++ " (");
    try expect(std.mem.findScalar(u8, failed.stderr, 0x1b) == null);
    try expectAbsent(failed.stderr, "\nerror: forged");

    // A source file that does not parse.
    var broken = std.testing.tmpDir(.{});
    defer broken.cleanup();
    try writeProject(broken.dir, ".", a, true_config);
    try broken.dir.writeFile(io, .{ .sub_path = "src/b\x1b[31m\nforged.zig", .data = "const x = ;\n" });
    for ([_][]const []const u8{ &.{"list-mutants"}, &.{"run"} }) |args| {
        const out = try zentinel(a, broken.dir, args);
        try expectCoded(out, 2, "ZNTL_BACKEND_PARSE_ERROR");
        try expectContains(out.stderr, "could not parse source file src/b\\x1b[31m\\nforged.zig:1:11: expected_expr\n");
        try expect(std.mem.findScalar(u8, out.stderr, 0x1b) == null);
    }
}

test "regression: run names an unknown option and rejects an unusable --output before running" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, ".", a, true_config);

    const unknown = try zentinel(a, tmp.dir, &.{ "run", "--frobnicate" });
    try expectCoded(unknown, 2, "ZNTL_CLI_INVALID_OPTION");
    try expectContains(unknown.stderr, "unknown run option: --frobnicate");

    // These used to run every mutant and only then fail to write the report.
    const Case = struct { output: []const u8, needle: []const u8 };
    for ([_]Case{
        .{ .output = "", .needle = "--output: must not be empty" },
        .{ .output = "src", .needle = "--output: src is a directory" },
    }) |case| {
        const out = try zentinel(a, tmp.dir, &.{ "run", "--output", case.output });
        try expectCoded(out, 2, "ZNTL_CLI_INVALID_OPTION");
        try expectContains(out.stderr, case.needle);
        // No mutant ran: no progress line, no report.
        try expectAbsent(out.stderr, "[1/");
        try expectEqualStrings("", out.stdout);
        try expect(!exists(tmp.dir, "zig-out/zentinel/report.json"));
    }

    // A usable explicit path still works.
    const ok = try zentinel(a, tmp.dir, &.{ "run", "--output", "out/ci.json" });
    try expectOk(ok);
    try expect(exists(tmp.dir, "out/ci.json"));
}

/// A project whose only test command appends to `<tmp>/baseline-ran` (an
/// absolute path: commands run in a workspace copy), so a test can tell
/// whether the baseline started.
fn writeMarkerProject(a: std.mem.Allocator, tmp: std.testing.TmpDir, report_section: []const u8) !void {
    const io = std.testing.io;
    const marker = try std.Io.Dir.path.join(a, &.{ try rootDir(a), ".zig-cache/tmp", &tmp.sub_path, "baseline-ran" });
    try tmp.dir.writeFile(io, .{ .sub_path = "mark.sh", .data = try std.fmt.allocPrint(a, "echo ran >> \"{s}\"\n", .{marker}) });
    try writeProject(tmp.dir, ".", a, try std.fmt.allocPrint(a,
        \\[project]
        \\name = "cli"
        \\
        \\[mutators]
        \\enabled = ["arithmetic_add_sub"]
        \\
        \\[test]
        \\commands = ["sh mark.sh"]
        \\
        \\{s}
    , .{report_section}));
}

fn expectRefusedBeforeBaseline(tmp: std.testing.TmpDir, out: Outcome, code: []const u8, needle: []const u8) !void {
    try expectCoded(out, 2, code);
    try expectContains(out.stderr, needle);
    try expectEqualStrings("", out.stdout);
    if (exists(tmp.dir, "baseline-ran")) {
        std.debug.print("the baseline ran before the refusal; stderr:\n{s}\n", .{out.stderr});
        return error.TestBaselineRan;
    }
}

// The report destination used to be checked only when the report was written,
// after every mutant had run: a report.output_dir naming a file failed with an
// uncoded `NotDir`, and a symlinked zig-out was blamed on an `--output` that was
// never passed. All results were lost either way.
test "regression: an unusable report.output_dir stops run before the baseline and fails check" {
    if (!is_posix) return error.SkipZigTest; // sh marker script, symlink
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "not a directory\n" });
    try tmp.dir.createDirPath(io, "out/report.txt");
    try tmp.dir.createDirPath(io, "elsewhere");

    const Case = struct { report: []const u8, needle: []const u8 };
    for ([_]Case{
        // An existing file, or a path below one.
        .{ .report = "[report]\noutput_dir = \"notes.txt\"\n", .needle = "notes.txt is not a directory" },
        .{ .report = "[report]\noutput_dir = \"notes.txt/reports\"\n", .needle = "notes.txt is not a directory" },
        // An artifact the run writes there is an existing directory.
        .{ .report = "[report]\noutput_dir = \"out\"\nformats = [\"text\", \"json\"]\n", .needle = "out/report.txt is a directory" },
    }) |case| {
        try writeMarkerProject(a, tmp, case.report);
        const run = try zentinel(a, tmp.dir, &.{"run"});
        try expectRefusedBeforeBaseline(tmp, run, "ZNTL_CONFIG_INVALID_VALUE", "report.output_dir");
        try expectContains(run.stderr, case.needle);
        // `check` refuses the same config with the same code.
        const check = try zentinel(a, tmp.dir, &.{"check"});
        try expectCoded(check, 2, "ZNTL_CONFIG_INVALID_VALUE");
        try expectContains(check.stderr, "report.output_dir");
        try expectContains(check.stderr, case.needle);
    }

    // The default report.output_dir, through a zig-out that leaves the project.
    try writeMarkerProject(a, tmp, "");
    try tmp.dir.symLink(io, "elsewhere", "zig-out", .{ .is_directory = true });
    const escaped = try zentinel(a, tmp.dir, &.{"run"});
    try expectRefusedBeforeBaseline(tmp, escaped, "ZNTL_CONFIG_INVALID_VALUE", "report.output_dir");
    try expectAbsent(escaped.stderr, "--output");
    try tmp.dir.deleteFile(io, "zig-out");

    // An --output below a file is the option's fault, not the config's.
    const below_file = try zentinel(a, tmp.dir, &.{ "run", "--output", "notes.txt/ci.json" });
    try expectRefusedBeforeBaseline(tmp, below_file, "ZNTL_CLI_INVALID_OPTION", "--output: notes.txt is not a directory");

    // Only what this run writes is checked: with --output and only the JSON
    // format, nothing goes to report.output_dir.
    try writeMarkerProject(a, tmp, "[report]\noutput_dir = \"notes.txt\"\nformats = [\"json\"]\n");
    try expectOk(try zentinel(a, tmp.dir, &.{ "run", "--quiet", "--output", "ci.json" }));
    try expect(exists(tmp.dir, "ci.json"));
}

// `--output` naming one of the artifacts the run also writes silently replaced
// the canonical JSON with that artifact, and `explain` then rejected it.
test "regression: --output naming a file the run also writes is a usage error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, ".", a, true_config ++
        \\
        \\[report]
        \\formats = ["text", "junit"]
        \\output_dir = "out"
        \\
    );

    const Case = struct { output: []const u8, needle: []const u8 };
    for ([_]Case{
        .{ .output = "out/report.junit.xml", .needle = "out/report.junit.xml" },
        .{ .output = "./out//report.txt", .needle = "out/report.txt" },
        .{ .output = ".zig-cache/zentinel/cache.json", .needle = ".zig-cache/zentinel/cache.json" },
    }) |case| {
        const out = try zentinel(a, tmp.dir, &.{ "run", "--output", case.output });
        try expectCoded(out, 2, "ZNTL_CLI_INVALID_OPTION");
        try expectContains(out.stderr, case.needle);
        try expectAbsent(out.stderr, "[1/");
        try expectEqualStrings("", out.stdout);
        try expect(!exists(tmp.dir, "out"));
    }

    // An artifact path whose format is not listed is free to use, and so is
    // the default canonical path itself.
    try expectOk(try zentinel(a, tmp.dir, &.{ "run", "--quiet", "--output", "out/report.jsonl" }));
    try expectOk(try zentinel(a, tmp.dir, &.{ "run", "--quiet", "--output", "out/report.json" }));
}

/// `count` functions with one `+` each: a project whose report is large.
fn writeManyMutantsProject(a: std.mem.Allocator, dir: std.Io.Dir, count: usize, config_text: []const u8) !void {
    const io = std.testing.io;
    var src: std.ArrayList(u8) = .empty;
    for (0..count) |i| try src.print(a, "pub fn f{d}(x: i32) i32 {{\n    return x + {d};\n}}\n", .{ i, i });
    try dir.createDirPath(io, "src");
    try dir.writeFile(io, .{ .sub_path = "src/calc.zig", .data = src.items });
    try dir.writeFile(io, .{ .sub_path = "zentinel.toml", .data = config_text });
}

// Report files were rewritten in place (truncate, then write), so a write that
// failed part-way -- a full disk, a file size limit -- left a truncated
// report.json that `explain` could not read, beside the previous run's other
// artifacts.
test "regression: a report write that fails leaves the previous report whole" {
    if (!is_posix) return error.SkipZigTest; // sh, ulimit, SIGXFSZ
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const config_text = true_config ++ "\n[report]\nformats = [\"text\", \"json\"]\n";
    try writeManyMutantsProject(a, tmp.dir, 48, config_text);
    try expectOk(try zentinel(a, tmp.dir, &.{ "run", "--quiet", "--jobs", "4" }));
    const before_json = try tmp.dir.readFileAlloc(io, "zig-out/zentinel/report.json", a, read_limit);
    const before_text = try tmp.dir.readFileAlloc(io, "zig-out/zentinel/report.txt", a, read_limit);
    // `ulimit -f 16` is 8 KiB or 16 KiB depending on the shell's block size:
    // below the report, above every other file the run writes.
    try expect(before_json.len > 32 * 1024);

    // A different project, so a partial write could not pass for the old file.
    try writeManyMutantsProject(a, tmp.dir, 49, config_text);
    const limited = try spawn(a, tmp.dir, &.{ "sh", "-c", "trap '' XFSZ; ulimit -f 16; exec \"$0\" run --quiet --jobs 4", try exePath(a) });
    try expectEqual(@as(u8, 2), limited.code);
    try expectContains(limited.stderr, "could not write report to zig-out/zentinel/report.json");

    try expectEqualStrings(before_json, try tmp.dir.readFileAlloc(io, "zig-out/zentinel/report.json", a, read_limit));
    try expectEqualStrings(before_text, try tmp.dir.readFileAlloc(io, "zig-out/zentinel/report.txt", a, read_limit));
    var reports = try tmp.dir.openDir(io, "zig-out/zentinel", .{ .iterate = true });
    defer reports.close(io);
    var it = reports.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.endsWith(u8, entry.name, ".tmp")) {
            std.debug.print("temporary file left behind: {s}\n", .{entry.name});
            return error.TestTemporaryFileLeft;
        }
    }
}

// --- Source files the backend refuses ---------------------------------------------

test "regression: a source file that does not parse is reported with its real line and column" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, ".", a, true_config);
    // The `;` where an expression is expected is at line 2, column 15. Every
    // parse diagnostic used to be reported at 1:1.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/broken.zig", .data = "pub fn f() void {\n    const x = ;\n}\n" });

    for ([_][]const []const u8{
        &.{"list-mutants"},
        &.{"run"},
        &.{ "list-mutants", "--backend", "zir" },
    }) |args| {
        const out = try zentinel(a, tmp.dir, args);
        try expectCoded(out, 2, "ZNTL_BACKEND_PARSE_ERROR");
        try expectContains(out.stderr, "could not parse source file src/broken.zig:2:15: expected_expr\n");
    }
}

test "regression: a source file nested past the backend's limit is refused, not a crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, ".", a, true_config);
    // 20,000 nested parentheses overflowed the parser's stack: the binary died
    // on a signal instead of reporting anything.
    const depth = 20_000;
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(a, "pub fn f() u32 {\n    return ");
    try src.appendNTimes(a, '(', depth);
    try src.append(a, '1');
    try src.appendNTimes(a, ')', depth);
    try src.appendSlice(a, ";\n}\n");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/deep.zig", .data = src.items });

    for ([_][]const []const u8{
        &.{"list-mutants"},
        &.{"run"},
        &.{ "list-mutants", "--backend", "zir" },
    }) |args| {
        const out = try zentinel(a, tmp.dir, args);
        try expectCoded(out, 2, "ZNTL_BACKEND_PARSE_ERROR");
        // The function body's `{` is level 1 and `    return ` is 11 columns,
        // so the first bracket past 256 levels is the 256th `(`: column 267.
        try expectContains(out.stderr, "could not parse source file src/deep.zig:2:267: nesting_too_deep (brackets nested deeper than 256 levels;");
        try expectContains(out.stderr, "project.exclude");
    }

    // Excluding the file, as the message says, lets the rest of the project run.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "zentinel.toml", .data =
        \\[project]
        \\name = "cli"
        \\exclude = ["src/deep.zig"]
        \\
        \\[mutators]
        \\enabled = ["arithmetic_add_sub"]
        \\
        \\[test]
        \\commands = ["true"]
        \\
    });
    const ok = try zentinel(a, tmp.dir, &.{"list-mutants"});
    try expectOk(ok);
    try expectContains(ok.stdout, "1 mutants");
}

// --- Zig discovery: bounded, and precise about what went wrong -------------------
//
// A stub `zig` first on PATH stands in for the compiler. Discovery runs it with
// the minimal command environment, so the stub cannot be steered through
// variables; everything it needs is baked into the script.

fn tmpAbs(a: std.mem.Allocator, tmp: std.testing.TmpDir, suffix: []const u8) ![]const u8 {
    return std.Io.Dir.path.join(a, &.{ try rootDir(a), ".zig-cache/tmp", tmp.sub_path[0..], suffix });
}

/// Install `script` as `<tmp>/bin/zig` and return an environment whose PATH
/// resolves it first.
fn stubZig(a: std.mem.Allocator, tmp: std.testing.TmpDir, script: []const u8) !std.process.Environ.Map {
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/zig", .data = script, .flags = .{ .permissions = .executable_file } });
    var env = std.process.Environ.Map.init(a);
    try env.put("PATH", try a.print("{s}:/usr/bin:/bin", .{try tmpAbs(a, tmp, "bin")}));
    return env;
}

/// `spawn` with an explicit environment and a per-read timeout, so a zentinel
/// that hangs fails the test instead of hanging it.
fn spawnEnv(a: std.mem.Allocator, cwd: std.Io.Dir, argv: []const []const u8, env: *const std.process.Environ.Map) !Outcome {
    const result = try std.process.run(a, std.testing.io, .{
        .argv = argv,
        .cwd = .{ .dir = cwd },
        .environ_map = env,
        .stdout_limit = read_limit,
        .stderr_limit = read_limit,
        .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromSeconds(60), .clock = .awake } },
    });
    switch (result.term) {
        .exited => |code| return .{ .code = code, .stdout = result.stdout, .stderr = result.stderr },
        else => return error.ChildCrashed,
    }
}

/// True while `pid` names a live (not zombie) process. Linux only.
fn processAlive(a: std.mem.Allocator, pid: []const u8) bool {
    const stat = std.Io.Dir.cwd().readFileAlloc(std.testing.io, a.print("/proc/{s}/stat", .{pid}) catch return false, a, .limited(4096)) catch return false;
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return false;
    return stat.len > close + 2 and stat[close + 2] != 'Z';
}

test "regression: a zig that prints a version and then hangs is killed at the discovery deadline" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // POSIX stub, /proc liveness check
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, ".", a, true_config);

    // The stub answers, closes the pipes zentinel reads and hangs, with a
    // background child of its own. Only a wall-clock deadline ends that, and
    // only a process-group kill reaches the background child.
    const pid_file = try tmpAbs(a, tmp, "zig.pids");
    const script = try a.print(
        \\#!/bin/sh
        \\echo 0.17.1
        \\exec >/dev/null 2>&1
        \\sleep 600 &
        \\echo $! > '{s}'
        \\echo $$ >> '{s}'
        \\exec sleep 600
        \\
    , .{ pid_file, pid_file });
    var env = try stubZig(a, tmp, script);

    const start = std.Io.Timestamp.now(std.testing.io, .awake);
    const out = try spawnEnv(a, tmp.dir, &.{ try exePath(a), "check" }, &env);
    const elapsed_ms = start.durationTo(std.Io.Timestamp.now(std.testing.io, .awake)).toMilliseconds();
    try expectCoded(out, 2, "ZNTL_ZIG_NOT_FOUND");
    try expectContains(out.stderr, "`zig version` timed out after 5000 ms");
    try expectAbsent(out.stderr, "Zig executable not found");
    try expect(elapsed_ms < 30_000);

    // Both the stub and its background child are gone.
    const pids = try tmp.dir.readFileAlloc(std.testing.io, "zig.pids", a, .limited(256));
    var it = std.mem.tokenizeAny(u8, pids, " \n");
    var seen: usize = 0;
    while (it.next()) |pid| : (seen += 1) {
        if (processAlive(a, pid)) {
            std.debug.print("zig discovery left process {s} running\n", .{pid});
            return error.TestUnexpectedResult;
        }
    }
    try expectEqual(@as(usize, 2), seen);
}

test "regression: a zig that fails or prints junk is reported as such, on one escaped line" {
    if (!is_posix) return error.SkipZigTest; // POSIX stub script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, ".", a, true_config);

    const Case = struct { script: []const u8, code: []const u8, needle: []const u8 };
    for ([_]Case{
        // A non-zero exit is not a missing executable.
        .{
            .script = "#!/bin/sh\necho 'error: no toolchain selected' >&2\nexit 3\n",
            .code = "ZNTL_ZIG_NOT_FOUND",
            .needle = "`zig version` exited 3: error: no toolchain selected; zentinel requires Zig ",
        },
        // A warning line before the version, with terminal escapes: only the
        // first line is shown, its control bytes escaped.
        .{
            .script = "#!/bin/sh\nprintf '\\033[31mwarning: shim\\033[0m\\n0.17.1\\n'\n",
            .code = "ZNTL_ZIG_UNSUPPORTED_VERSION",
            .needle = "could not parse Zig version '\\x1b[31mwarning: shim\\x1b[0m' (first of 2 output lines); zentinel requires Zig ",
        },
    }) |case| {
        var env = try stubZig(a, tmp, case.script);
        for ([_][]const u8{ "check", "version" }) |command| {
            const out = try spawnEnv(a, tmp.dir, &.{ try exePath(a), command }, &env);
            try expectContains(out.stderr, case.code);
            try expectContains(out.stderr, case.needle);
            try expectAbsent(out.stderr, "Zig executable not found");
            try expectAbsent(out.stderr, "\x1b");
            // One diagnostic line.
            try expectEqual(@as(usize, 1), std.mem.count(u8, out.stderr, "\n"));
        }
    }
}

test "regression: version prints the Zig on PATH, and the required one when they differ" {
    if (!is_posix) return error.SkipZigTest; // POSIX stub script
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const Case = struct { script: []const u8, line: []const u8, stderr_code: ?[]const u8 };
    for ([_]Case{
        .{ .script = "#!/bin/sh\necho 0.17.1\n", .line = "zig 0.17.1\n", .stderr_code = null },
        .{ .script = "#!/bin/sh\necho 0.17.0\n", .line = "zig 0.17.0 (zentinel requires 0.17.1)\n", .stderr_code = "ZNTL_ZIG_UNSUPPORTED_VERSION" },
        .{ .script = "#!/bin/sh\nexit 1\n", .line = "zig unavailable (zentinel requires 0.17.1)\n", .stderr_code = "ZNTL_ZIG_NOT_FOUND" },
    }) |case| {
        var env = try stubZig(a, tmp, case.script);
        const out = try spawnEnv(a, tmp.dir, &.{ try exePath(a), "version" }, &env);
        try expectOk(out);
        try expect(std.mem.startsWith(u8, out.stdout, "zentinel "));
        try expect(std.mem.endsWith(u8, out.stdout, case.line));
        try expectEqual(@as(usize, 2), std.mem.count(u8, out.stdout, "\n"));
        if (case.stderr_code) |code| try expectContains(out.stderr, code) else try expectEqualStrings("", out.stderr);
    }
}

// --- Option parsing: name the option, a value position is not a help request ------

test "regression: option errors name the option, and an option is never taken as a value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, ".", a, true_config);

    const Case = struct { argv: []const []const u8, needle: []const u8 };
    for ([_]Case{
        .{ .argv = &.{ "list-mutants", "--frob" }, .needle = "unknown list-mutants option: --frob" },
        .{ .argv = &.{ "list-mutants", "--config", "--no-color" }, .needle = "--config: missing option value" },
        .{ .argv = &.{ "run", "--config", "--quiet" }, .needle = "--config: missing option value" },
        .{ .argv = &.{ "run", "--output", "-h" }, .needle = "--output: missing option value" },
        .{ .argv = &.{ "run", "--jobs" }, .needle = "--jobs: missing option value" },
        .{ .argv = &.{ "check", "--config", "-h" }, .needle = "--config: missing option value" },
        .{ .argv = &.{ "--config", "zentinel.toml" }, .needle = "--config: given without a command" },
        .{ .argv = &.{ "--root", "." }, .needle = "--root: given without a command" },
        .{ .argv = &.{ "doctest", "frob" }, .needle = "unknown doctest subcommand or option" },
        .{ .argv = &.{ "doctest", "-x" }, .needle = "unknown doctest subcommand or option" },
        .{ .argv = &.{ "doctest", "--file", "--no-color" }, .needle = "missing option value" },
        .{ .argv = &.{ "doctest", "--mutate", "--file", "--no-color" }, .needle = "--file requires a value" },
        .{ .argv = &.{ "doctest", "suggest-missing", "--file", "--no-color" }, .needle = "--file requires a value" },
        .{ .argv = &.{ "explain", "1", "--input-report", "--no-color" }, .needle = "--input-report requires a value" },
    }) |case| {
        const out = try zentinel(a, tmp.dir, case.argv);
        try expectCoded(out, 2, "ZNTL_CLI_INVALID_OPTION");
        try expectContains(out.stderr, case.needle);
        try expectEqualStrings("", out.stdout);
    }

    // `init --name -h` is a missing name, not a request for help, and writes nothing.
    var empty = std.testing.tmpDir(.{});
    defer empty.cleanup();
    const init = try zentinel(a, empty.dir, &.{ "init", "--name", "-h" });
    try expectCoded(init, 2, "ZNTL_CLI_INVALID_OPTION");
    try expectContains(init.stderr, "--name: missing option value");
    try expectEqualStrings("", init.stdout);
    try expect(!exists(empty.dir, "zentinel.toml"));
}

// --- Read paths through in-root symlinks -------------------------------------------

test "regression: a config or project.root reached through an in-root symlink is read" {
    if (!is_posix) return;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, ".", a, true_config);
    try tmp.dir.createDirPath(io, "ci");
    try tmp.dir.rename("zentinel.toml", tmp.dir, "ci/zentinel.toml", io);
    try tmp.dir.symLink(io, "ci/zentinel.toml", "zentinel.toml", .{});
    try tmp.dir.symLink(io, "ci", "cilink", .{ .is_directory = true });
    try tmp.dir.createDirPath(io, "pkg/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/src/calc.zig", .data = calc_src });
    try tmp.dir.symLink(io, "pkg", "pkglink", .{ .is_directory = true });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/pkg.toml", .data = "[project]\nroot = \"pkglink\"\n\n[test]\ncommands = [\"true\"]\n" });

    // The default zentinel.toml is a link to ci/zentinel.toml.
    try expectOk(try zentinel(a, tmp.dir, &.{"check"}));
    try expectOk(try zentinel(a, tmp.dir, &.{ "list-mutants", "--format", "json" }));
    // --config through a symlinked directory inside the root.
    try expectOk(try zentinel(a, tmp.dir, &.{ "--config", "cilink/zentinel.toml", "check" }));
    // project.root names an in-root link to pkg/.
    try expectOk(try zentinel(a, tmp.dir, &.{ "--config", "ci/pkg.toml", "check" }));
    const listed = try zentinel(a, tmp.dir, &.{ "--config", "ci/pkg.toml", "list-mutants", "--format", "json" });
    try expectOk(listed);
    try expectEqualStrings("src/calc.zig", (try mutantFiles(a, listed.stdout))[0]);

    // Writing is stricter than reading: init never writes through the link.
    const init = try zentinel(a, tmp.dir, &.{ "init", "--force" });
    try expectEqual(@as(u8, 2), init.code);
    try expectContains(init.stderr, "init does not write through a symlink");
    try expectEqualStrings(true_config, try tmp.dir.readFileAlloc(io, "ci/zentinel.toml", a, read_limit));
}

test "regression: a symlink that leads out of the root is refused under the name that reached it" {
    if (!is_posix) return;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, "proj", a, "[project]\nroot = \"up\"\n\n[test]\ncommands = [\"true\"]\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.toml", .data = true_config });
    var proj = try tmp.dir.openDir(io, "proj", .{});
    defer proj.close(io);
    try proj.symLink(io, "../outside.toml", "escape.toml", .{});
    try proj.symLink(io, "..", "up", .{ .is_directory = true });

    // --config was given: the option is named.
    const explicit = try zentinel(a, proj, &.{ "--config", "escape.toml", "check" });
    try expectCoded(explicit, 2, "ZNTL_CLI_INVALID_OPTION");
    try expectContains(explicit.stderr, "--config");
    try expectContains(explicit.stderr, "escape.toml");

    // The default zentinel.toml is the link: --config is not mentioned.
    try proj.deleteFile(io, "zentinel.toml");
    try proj.symLink(io, "../outside.toml", "zentinel.toml", .{});
    const default = try zentinel(a, proj, &.{"check"});
    try expectCoded(default, 2, "ZNTL_CONFIG_IO_FAILED");
    try expectContains(default.stderr, "zentinel.toml");
    try expectContains(default.stderr, "symlink");
    try expectAbsent(default.stderr, "--config");

    // project.root through a link to the parent directory.
    try proj.deleteFile(io, "zentinel.toml");
    try proj.writeFile(io, .{ .sub_path = "zentinel.toml", .data = "[project]\nroot = \"up\"\n\n[test]\ncommands = [\"true\"]\n" });
    for ([_][]const []const u8{ &.{"check"}, &.{"list-mutants"} }) |argv| {
        const rooted = try zentinel(a, proj, argv);
        try expectCoded(rooted, 2, "ZNTL_CONFIG_INVALID_VALUE");
        try expectContains(rooted.stderr, "project.root must stay within the selected root");
    }
}

// --- Diagnostics from checks made after loading name the config line too ----------

test "regression: project.root, sibling and test command errors name the config path, line and key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, ".", a, true_config);
    try tmp.dir.createDirPath(io, "ci");

    // A project.root that cannot be opened, for every command that opens it.
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/zentinel.toml", .data = "[project]\nname = \"x\"\nroot = \"nope\"\n\n[test]\ncommands = [\"true\"]\n" });
    for ([_][]const []const u8{
        &.{ "--config", "ci/zentinel.toml", "check" },
        &.{ "--config", "ci/zentinel.toml", "list-mutants" },
        &.{ "--config", "ci/zentinel.toml", "run" },
        &.{ "--config", "ci/zentinel.toml", "doctest" },
    }) |args| {
        const out = try zentinel(a, tmp.dir, args);
        try expectCoded(out, 2, "ZNTL_CONFIG_INVALID_VALUE");
        try expectContains(out.stderr, "ci/zentinel.toml:3: could not open project.root nope: FileNotFound [project.root]");
    }

    // A missing workspace sibling, from check and from run.
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/zentinel.toml", .data = "[project]\nname = \"x\"\n\nworkspace_siblings = [\"../absent\"]\n\n[test]\ncommands = [\"true\"]\n" });
    for ([_][]const []const u8{
        &.{ "--config", "ci/zentinel.toml", "check" },
        &.{ "--config", "ci/zentinel.toml", "run" },
    }) |args| {
        const out = try zentinel(a, tmp.dir, args);
        try expectCoded(out, 2, "ZNTL_CONFIG_INVALID_VALUE");
        try expectContains(out.stderr, "ci/zentinel.toml:4: workspace sibling not found beside the project root: ../absent [project.workspace_siblings]");
    }

    // A test command the grammar rejects, from check and from run.
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/zentinel.toml", .data = "[project]\nname = \"x\"\n\n[test]\ncommands = [\"true\", \"zig build test | tee log\"]\n" });
    for ([_][]const []const u8{
        &.{ "--config", "ci/zentinel.toml", "check" },
        &.{ "--config", "ci/zentinel.toml", "run" },
    }) |args| {
        const out = try zentinel(a, tmp.dir, args);
        try expectCoded(out, 2, "ZNTL_CONFIG_INVALID_COMMAND");
        try expectContains(out.stderr, "ci/zentinel.toml:5: invalid test command syntax (metacharacter): zig build test | tee log [test.commands]");
        try expectAbsent(out.stderr, "[1/");
    }

    // report.output_dir reached through a symlink, from check.
    if (!is_posix) return;
    try tmp.dir.createDirPath(io, "elsewhere");
    try tmp.dir.symLink(io, "elsewhere", "outlink", .{ .is_directory = true });
    try tmp.dir.writeFile(io, .{ .sub_path = "ci/zentinel.toml", .data = "[project]\nname = \"x\"\n\n[report]\noutput_dir = \"outlink/r\"\n\n[test]\ncommands = [\"true\"]\n" });
    const out = try zentinel(a, tmp.dir, &.{ "--config", "ci/zentinel.toml", "check" });
    try expectCoded(out, 2, "ZNTL_CONFIG_INVALID_VALUE");
    try expectContains(out.stderr, "ci/zentinel.toml:5: report.output_dir must stay within the project root (a path component is a symlink): outlink/r [report.output_dir]");
}

/// `pub fn f` returning `q + a + ... + a` with `terms` operands after an
/// `orelse` (whose candidate the AstGen filter lowers), and `pub fn g` with an
/// `else if` chain of `branches` links.
fn longChainSource(a: std.mem.Allocator, terms: usize, branches: usize) ![]const u8 {
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(a, "pub fn f(a: u32, y: ?u32) u32 {\n    const q = y orelse a;\n    return q");
    for (0..terms) |_| try src.appendSlice(a, " + a");
    try src.appendSlice(a, ";\n}\n\npub fn g(x: u32) u32 {\n    return if (x == 0) 0");
    for (1..branches) |i| try src.print(a, " else if (x == {d}) {d}", .{ i, i });
    try src.appendSlice(a, " else 1;\n}\n");
    return src.items;
}

test "regression: a long operator chain or else-if chain is listed, not a segfault; one past the limit is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeProject(tmp.dir, ".", a,
        \\[project]
        \\name = "cli"
        \\
        \\[mutators]
        \\enabled = ["arithmetic_add_sub", "optional_orelse_unreachable"]
        \\
        \\[test]
        \\commands = ["true"]
        \\
    );
    // `zig ast-check` accepts both chains. The AstGen filter (and the parser,
    // for the else-if chain in a Debug build) recursed once per link on the
    // main thread's stack and died on SIGSEGV.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/chain.zig", .data = try longChainSource(a, 6000, 5000) });
    const listed = try zentinel(a, tmp.dir, &.{"list-mutants"});
    try expectOk(listed);
    // calc.zig's one `+`, the chain's 6,000 and the `orelse`.
    try expectContains(listed.stdout, "\n6002 mutants\n");
    const zir = try zentinel(a, tmp.dir, &.{ "list-mutants", "--backend", "zir" });
    try expectOk(zir);
    try expectContains(zir.stdout, "\n6001 mutants\n");

    // Past the expression depth limit the file is refused with a location and
    // the limit, before anything recursive runs.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/chain.zig", .data = try longChainSource(a, 40_000, 2) });
    for ([_][]const []const u8{
        &.{"list-mutants"},
        &.{"run"},
        &.{ "list-mutants", "--backend", "zir" },
    }) |args| {
        const out = try zentinel(a, tmp.dir, args);
        try expectCoded(out, 2, "ZNTL_BACKEND_PARSE_ERROR");
        try expectContains(out.stderr, "could not parse source file src/chain.zig:3:5: expression_too_deep (an expression or operator chain deeper than 32768 levels;");
        try expectContains(out.stderr, "project.exclude");
    }
}
