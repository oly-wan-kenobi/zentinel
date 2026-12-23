const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The shared root module other modules and tests import as "zentinel".
    const zentinel_mod = b.addModule("zentinel", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // build.zig.zon is the single source of truth for the version string (it is
    // also the published package version). Embed it, extract `.version`, and
    // inject it as a build option so the runtime `zentinel version`, the cache
    // key, and the doctest engine-version (workspace path identity) all derive
    // from one declaration and can never drift. test/version_parity_test.zig
    // pins the three together.
    const version_opts = b.addOptions();
    version_opts.addOption([]const u8, "version", manifestVersion());
    zentinel_mod.addImport("zentinel_build_options", version_opts.createModule());

    // The process-execution side-effect adapter (wall-clock timeouts, process-group
    // teardown, interrupt forwarding) is its own module rather than a root.zig
    // export: the deterministic-core hub must not import adapters (ADR-0009,
    // docs/INTERNAL_API_CONTRACTS.md). The CLI and the tests import it directly.
    const exec_mod = b.addModule("zentinel_exec", .{
        .root_source_file = b.path("src/exec.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "zentinel",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zentinel", .module = zentinel_mod },
                .{ .name = "zentinel_exec", .module = exec_mod },
            },
        }),
    });
    b.installArtifact(exe);

    // Deterministic recursive test discovery: every `test/**/*_test.zig` file is
    // run by `zig build test` without per-file build.zig edits. Discovery is
    // sorted so test wiring order is reproducible across machines. Only files
    // ending in `_test.zig` are test entrypoints; other fixture sources are
    // excluded by that suffix convention.
    const test_step = b.step("test", "Run all test/**/*_test.zig files");
    addDiscoveredTests(b, test_step, zentinel_mod, exec_mod, target, optimize);

    // Task 004: prove the minimal mutation fixture project compiles "through a
    // test command". Fixture project sources do not end in `_test.zig`, so the
    // recursive discovery above intentionally ignores them; they are compiled
    // and tested only through this explicit wiring. The no-eligible-sources
    // fixture (failure mode F-006) has no compilable entrypoint and is omitted.
    addFixtureCheck(b, test_step, "test/fixtures/projects/arithmetic_kill/calc.zig", target, optimize);

    // Task 111: real-binary integration test. Spawns the BUILT binary against a
    // committed fixture project so the real presentation-adapter I/O in
    // src/cli.zig (process execution, per-mutant workspace tree-copy, JSON report
    // writing) is exercised by `zig build test`, not only the mock-executor unit
    // tests. It is wired explicitly (and excluded from the recursive discovery
    // above) so it can receive the built binary's path.
    addIntegrationTest(b, test_step, zentinel_mod, exe, target, optimize, "test/integration_run_test.zig");
    // Real-binary CLI surface tests (option routing, config loading, project
    // root resolution, init, list-mutants): the adapter in src/cli.zig is not
    // importable by unit tests, so its behavior is pinned through the binary.
    addIntegrationTest(b, test_step, zentinel_mod, exe, target, optimize, "test/integration_cli_test.zig");
    // The doctest adapters (process execution in a generated workspace, project
    // copy, per-run cleanup) are likewise only reachable through the binary.
    addIntegrationTest(b, test_step, zentinel_mod, exe, target, optimize, "test/doctest_integration_run_test.zig");
}

// Wire the real-binary integration test: it imports a generated options module
// carrying the built binary's path (so it can spawn it) and the fixture project
// directory. `addOptionPath` also makes the test depend on the binary being built
// before it runs.
fn addIntegrationTest(
    b: *std.Build,
    test_step: *std.Build.Step,
    zentinel_mod: *std.Build.Module,
    exe: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
    root_source_file: []const u8,
) void {
    const opts = b.addOptions();
    opts.addOptionPath("zentinel_exe", exe.getEmittedBin());
    // The fixture directory is a tracked input: editing a fixture file re-runs
    // the integration test instead of serving a stale cached result.
    opts.addOptionPathDirectory("fixture_dir", b.path("test/fixtures/integration/sample"));
    // The emitted-binary path may be relative to the build root; pass the root
    // so the test can resolve it regardless of the spawned child's cwd. Only the
    // path string is needed (the root's contents are not an input).
    opts.addOptionPathUntracked("root_dir", b.path("."));

    const integration_test = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path(root_source_file),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zentinel", .module = zentinel_mod },
                .{ .name = "integration_options", .module = opts.createModule() },
            },
        }),
    });
    const run_integration = b.addRunArtifact(integration_test);
    test_step.dependOn(&run_integration.step);
}

// Compile and run a standalone fixture project source as a test so `zig build
// test` verifies it compiles. Fixture sources are std-only and do not import
// the zentinel module.
fn addFixtureCheck(
    b: *std.Build,
    test_step: *std.Build.Step,
    path: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) void {
    const fixture_test = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_fixture_test = b.addRunArtifact(fixture_test);
    test_step.dependOn(&run_fixture_test.step);
}

fn addDiscoveredTests(
    b: *std.Build,
    test_step: *std.Build.Step,
    zentinel_mod: *std.Build.Module,
    exec_mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) void {
    const io = b.graph.io;
    // A missing/unreadable test/ must fail the build, not silently skip every unit
    // test -- `catch return` turned a wrong build root or partial checkout into a
    // green `zig build test` that ran zero discovered tests. Consistent with the
    // walk-failure panics below.
    var test_dir = b.root.openDir(io, "test", .{ .iterate = true }) catch
        @panic("test/ directory not found or unreadable -- zig build test cannot discover unit tests");
    defer test_dir.close(io);

    // The configure phase is cached since Zig 0.17. Discovery reads directory
    // listings, so declare every walked directory as a configure input; adding,
    // removing, or renaming a test file anywhere under test/ then re-runs this
    // discovery instead of reusing a stale test list.
    b.dependOnDirectoryContents(b.path("test"));

    var paths_buf: [512][]const u8 = undefined;
    var count: usize = 0;
    var walker = test_dir.walk(b.allocator) catch @panic("failed to walk test/");
    defer walker.deinit();
    while (walker.next(io) catch @panic("failed to walk test/")) |entry| {
        if (entry.kind == .directory) {
            b.dependOnDirectoryContents(b.path(b.fmt("test/{s}", .{entry.path})));
            continue;
        }
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, "_test.zig")) continue;
        // The real-binary integration tests are wired explicitly (addIntegrationTest)
        // so they can receive the built binary's path; keep them out of generic discovery.
        // Exact names: a new test file is discovered until it is wired by hand.
        if (std.mem.eql(u8, entry.basename, "integration_run_test.zig")) continue;
        if (std.mem.eql(u8, entry.basename, "integration_cli_test.zig")) continue;
        if (std.mem.eql(u8, entry.basename, "doctest_integration_run_test.zig")) continue;
        if (count >= paths_buf.len) @panic("too many test/**/*_test.zig files");
        paths_buf[count] = b.dupe(entry.path);
        count += 1;
    }
    // Discovering zero unit tests means a wrong build root or a partial checkout, not
    // a passing suite; fail loudly rather than letting `zig build test` exit 0 having
    // run none of them.
    if (count == 0) @panic("no test/**/*_test.zig files discovered -- check the build root / working directory");

    std.mem.sort([]const u8, paths_buf[0..count], {}, struct {
        fn lessThan(_: void, a: []const u8, c: []const u8) bool {
            return std.mem.lessThan(u8, a, c);
        }
    }.lessThan);

    for (paths_buf[0..count]) |name| {
        const path = b.fmt("test/{s}", .{name});
        const unit_test = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(path),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "zentinel", .module = zentinel_mod },
                    .{ .name = "zentinel_exec", .module = exec_mod },
                },
            }),
        });
        const run_unit_test = b.addRunArtifact(unit_test);
        test_step.dependOn(&run_unit_test.step);
    }
}

// Extract the `.version` field from build.zig.zon at build time so the manifest
// is the single source of truth for the version string. build.zig.zon lives next
// to this file, so @embedFile resolves it directly.
fn manifestVersion() []const u8 {
    const zon = @embedFile("build.zig.zon");
    const needle = ".version = \"";
    const start = std.mem.find(u8, zon, needle) orelse
        @panic("build.zig.zon has no .version field");
    const value_start = start + needle.len;
    const value_end = std.mem.findScalarPos(u8, zon, value_start, '"') orelse
        @panic("build.zig.zon .version field has no closing quote");
    return zon[value_start..value_end];
}
