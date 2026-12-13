//! Regression tests for CLI option routing, the command-local parsers, `init`
//! rendering and the `list-mutants` text listing. The binary-level
//! counterparts live in test/integration_cli_test.zig.
const std = @import("std");
const zentinel = @import("zentinel");

const config = zentinel.config;
const command = zentinel.command;
const lm = zentinel.list_mutants_command;
const run_command = zentinel.run_command;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

fn loadFails(a: std.mem.Allocator, toml: []const u8) !config.Diagnostic {
    var diag: config.Diagnostic = .{};
    if (config.load(a, toml, &diag)) |_| {
        std.debug.print("config unexpectedly loaded:\n{s}\n", .{toml});
        return error.TestUnexpectedResult;
    } else |err| switch (err) {
        error.Invalid => return diag,
        error.OutOfMemory => return err,
    }
}

fn loadOk(a: std.mem.Allocator, toml: []const u8) !config.Config {
    var diag: config.Diagnostic = .{};
    return config.load(a, toml, &diag) catch |err| {
        std.debug.print("config rejected: {s} [{s}.{s}]\n{s}\n", .{ diag.message, diag.section, diag.key, toml });
        return err;
    };
}

fn tag(r: zentinel.Route) std.meta.Tag(zentinel.Route) {
    return std.meta.activeTag(r);
}

// --- CLI routing --------------------------------------------------------------

test "check rejects an unknown option and a positional argument instead of ignoring them" {
    const unknown = zentinel.route(&.{ "check", "--frobnicate" });
    try expect(tag(unknown) == .usage_error);
    try expectEqualStrings("--frobnicate", unknown.usage_error.detail);

    const positional = zentinel.route(&.{ "check", "bogus" });
    try expect(tag(positional) == .usage_error);
    try expectEqualStrings("bogus", positional.usage_error.detail);

    // The plain forms still route to check.
    try expect(tag(zentinel.route(&.{"check"})) == .check);
    try expect(tag(zentinel.route(&.{ "check", "--no-color" })) == .check);
}

test "check accepts --config and --root after the subcommand" {
    const r = zentinel.route(&.{ "check", "--config", "ci/zentinel.toml", "--root", "proj" });
    try expect(tag(r) == .check);
    try expectEqualStrings("ci/zentinel.toml", r.check.config_path);
    try expect(r.check.config_explicit);
    try expectEqualStrings("proj", r.check.root);
    try expect(r.check.root_explicit);
}

test "the same global option before and after check is a usage error" {
    const both = zentinel.route(&.{ "--config", "a.toml", "check", "--config", "b.toml" });
    try expect(tag(both) == .usage_error);
    try expectEqualStrings("--config", both.usage_error.detail);

    const twice_after = zentinel.route(&.{ "check", "--root", "a", "--root", "b" });
    try expect(tag(twice_after) == .usage_error);
    try expectEqualStrings("--root", twice_after.usage_error.detail);
}

test "a repeated leading --config or --root is a usage error, never last-one-wins" {
    const cfg_twice = zentinel.route(&.{ "--config", "a.toml", "--config", "b.toml", "run" });
    try expect(tag(cfg_twice) == .usage_error);
    try expectEqualStrings("--config", cfg_twice.usage_error.detail);

    const root_twice = zentinel.route(&.{ "--root", "a", "--root", "b", "list-mutants" });
    try expect(tag(root_twice) == .usage_error);
    try expectEqualStrings("--root", root_twice.usage_error.detail);
}

test "mergeLocalGlobals folds command-local --config/--root and rejects a global-plus-local pair" {
    const merged = zentinel.mergeLocalGlobals(.{}, "c.toml", "r");
    try expect(merged == .globals);
    try expectEqualStrings("c.toml", merged.globals.config_path);
    try expect(merged.globals.config_explicit);
    try expectEqualStrings("r", merged.globals.root);

    const conflict = zentinel.mergeLocalGlobals(.{ .config_path = "a.toml", .config_explicit = true }, "b.toml", null);
    try expect(conflict == .usage_error);
    try expectEqualStrings("--config", conflict.usage_error.detail);

    const root_conflict = zentinel.mergeLocalGlobals(.{ .root = "a", .root_explicit = true }, null, "b");
    try expect(root_conflict == .usage_error);
    try expectEqualStrings("--root", root_conflict.usage_error.detail);
}

test "version rejects trailing arguments and still accepts --no-color" {
    try expect(tag(zentinel.route(&.{"version"})) == .version);
    try expect(tag(zentinel.route(&.{ "version", "--no-color" })) == .version);

    for ([_][]const []const u8{
        &.{ "version", "extra" },
        &.{ "version", "--frobnicate" },
    }) |argv| {
        try expect(tag(zentinel.route(argv)) == .passthrough);
        const out = zentinel.dispatch(argv, false);
        try expectEqual(@as(u8, 2), out.exit_code);
        try expect(out.error_code == .cli_invalid_option);
        try expectEqualStrings(argv[1], out.detail);
    }
}

test "top-level -h prints help and an unknown short option is an invalid option" {
    const help = zentinel.dispatch(&.{"-h"}, false);
    try expectEqual(@as(u8, 0), help.exit_code);
    try expectEqualStrings(zentinel.help_text, help.stdout);

    const unknown = zentinel.dispatch(&.{"-x"}, false);
    try expectEqual(@as(u8, 2), unknown.exit_code);
    try expect(unknown.error_code == .cli_invalid_option);
    try expectEqualStrings("-x", unknown.detail);
}

test "help wins after a leading global option" {
    const out = zentinel.dispatch(&.{ "--config", "x.toml", "--help" }, false);
    try expectEqual(@as(u8, 0), out.exit_code);
    try expectEqualStrings(zentinel.help_text, out.stdout);
}

test "init rejects a repeated option and accepts --no-color" {
    for ([_][]const []const u8{
        &.{ "init", "--name", "a", "--name", "b" },
        &.{ "init", "--test-command", "zig build test", "--test-command", "zig test x.zig" },
        &.{ "init", "--backend", "ast", "--backend", "ast" },
    }) |argv| {
        const out = zentinel.dispatch(argv, false);
        try expectEqual(@as(u8, 2), out.exit_code);
        try expect(out.error_code == .cli_invalid_option);
        try expect(!out.write_config);
        try expectEqualStrings(argv[1], out.detail);
    }
    const ok = zentinel.dispatch(&.{ "init", "--no-color" }, false);
    try expectEqual(@as(u8, 0), ok.exit_code);
    try expect(ok.write_config);
}

test "run and list-mutants parse --config and --root after the subcommand" {
    const run_opts = try run_command.parseArgs(&.{ "--config", "c.toml", "--root", "proj", "--quiet" });
    try expectEqualStrings("c.toml", run_opts.local_config.?);
    try expectEqualStrings("proj", run_opts.local_root.?);
    try expectError(error.DuplicateOption, run_command.parseArgs(&.{ "--config", "a", "--config", "b" }));
    try expectError(error.DuplicateOption, run_command.parseArgs(&.{ "--root", "a", "--root", "b" }));

    const list_opts = try lm.parseArgs(&.{ "--root", "proj", "--config", "c.toml" });
    try expectEqualStrings("c.toml", list_opts.local_config.?);
    try expectEqualStrings("proj", list_opts.local_root.?);
    try expectError(error.DuplicateOption, lm.parseArgs(&.{ "--config", "a", "--config", "b" }));
}

test "--operator naming a preview operator is rejected, not an empty selection" {
    try expectError(error.PreviewOperator, run_command.parseArgs(&.{ "--operator", "defer_remove" }));
    try expectError(error.PreviewOperator, lm.parseArgs(&.{ "--operator", "defer_remove" }));
    // A stable operator still parses.
    const ok = try run_command.parseArgs(&.{ "--operator", "boolean_literal" });
    try expectEqualStrings("boolean_literal", ok.operator_filter.?);
}

test "list-mutants parses --backend once and rejects a repeat or an unknown backend" {
    try expect((try lm.parseArgs(&.{})).backend == null);
    try expect((try lm.parseArgs(&.{ "--backend", "zir" })).backend.? == .zir);
    try expect((try lm.parseArgs(&.{ "--backend", "ast" })).backend.? == .ast);
    try expectError(error.DuplicateOption, lm.parseArgs(&.{ "--backend", "ast", "--backend", "zir" }));
    try expectError(error.InvalidBackend, lm.parseArgs(&.{ "--backend", "air" }));
}

// --- init rendering ---------------------------------------------------------------

test "init escapes the project name so the written config loads back to it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "my\\proj", "win\\new", "we\\ird", "plain" }) |name| {
        try expect(zentinel.projectNameEmbeddable(name));
        const text = try zentinel.initConfigText(a, null, name);
        try expect(try zentinel.initConfigIsValid(a, text));
        const cfg = try loadOk(a, text);
        try expectEqualStrings(name, cfg.project_name);
    }
}

// The rejection said only "free of control characters" for a name that held a
// double quote and no control character at all.
test "init --name rejects a double quote and says that is the reason" {
    const out = zentinel.dispatch(&.{ "init", "--name", "a \"b\"" }, false);
    try expectEqual(@as(u8, 2), out.exit_code);
    try expect(!out.write_config);
    try expectEqualStrings("--name", out.detail);
    try expect(std.mem.find(u8, out.reason, "double quote") != null);
}

test "init accepts exactly the test commands check accepts, and writes them round-trippably" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_][]const u8{
        "",
        "   ",
        "zig build test | tee log",
        "FOO=1 zig build test",
        "zig build test > out.txt",
        "zig bu\"il\"d test",
    }) |cmd| {
        try expect(!zentinel.testCommandEmbeddable(cmd));
        const out = zentinel.dispatch(&.{ "init", "--test-command", cmd }, false);
        try expectEqual(@as(u8, 2), out.exit_code);
        try expect(!out.write_config);
    }

    // A quoted field with the documented space and backslash escapes.
    const cmd = "zig test 'src/a\\ b.zig' \"c\\\\d\"";
    try expect(zentinel.testCommandEmbeddable(cmd));
    const text = try zentinel.initConfigText(a, cmd, null);
    try expect(try zentinel.initConfigIsValid(a, text));
    const cfg = try loadOk(a, text);
    try expectEqualStrings(cmd, cfg.test_commands[0]);
    const argv = try command.parse(a, cfg.test_commands[0]);
    try expect(argv == .ok);
    try expectEqualStrings("src/a b.zig", argv.ok[2]);
    try expectEqualStrings("c\\d", argv.ok[3]);
}

test "initConfigIsValid refuses a rendering the next command would reject" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expect(try zentinel.initConfigIsValid(a, zentinel.default_config));
    try expect(!try zentinel.initConfigIsValid(a, "[project]\nname = \"a\\qb\"\n"));
    try expect(!try zentinel.initConfigIsValid(a, "[test]\ncommands = [\"zig build test | tee log\"]\n"));
}

test "project name inference reads only the top-level .name of build.zig.zon" {
    // A commented-out name and a dependency's name come first in the file.
    const zon =
        \\.{
        \\    // .name = .commented_out,
        \\    .dependencies = .{
        \\        .helper = .{
        \\            .name = "dep_name",
        \\            .path = "../helper",
        \\        },
        \\    },
        \\    .description = ".name = .in_a_string",
        \\    .name = .real_name,
        \\    .version = "0.1.0",
        \\}
        \\
    ;
    try expectEqualStrings("real_name", zentinel.projectNameFromZon(zon).?);

    // No top-level name at all: nothing is inferred from nested ones.
    const nested_only =
        \\.{
        \\    .dependencies = .{ .helper = .{ .name = "dep_name" } },
        \\}
        \\
    ;
    try expect(zentinel.projectNameFromZon(nested_only) == null);
}

// --- list-mutants text listing ------------------------------------------------------

test "the text listing is one line per mutant even when the original spans lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\const std = @import("std");
        \\pub fn make(gpa: std.mem.Allocator) ![]u8 {
        \\    const buf = try gpa.alloc(u8, 4);
        \\    errdefer {
        \\        gpa.free(buf);
        \\    }
        \\    try check(buf);
        \\    return buf;
        \\}
        \\fn check(buf: []u8) !void {
        \\    if (buf.len == 0) return error.Empty;
        \\}
        \\
    ;
    const cfg = try loadOk(a, "[mutators]\nenabled = [\"all_stable\"]\n");
    const files = [_]lm.FileSource{.{ .path = "src/make.zig", .source = src }};
    const candidates = try lm.generate(a, cfg, &files, null);
    var multiline = false;
    for (candidates) |c| {
        if (std.mem.findScalar(u8, c.original, '\n') != null) multiline = true;
    }
    try expect(multiline);

    const text = try lm.renderText(a, candidates);
    // One line per mutant plus the trailing count line.
    try expectEqual(candidates.len + 1, std.mem.count(u8, text, "\n"));
}

// --- Round 2: value positions, missing values, a global without a command --------

test "regression: --config or --root without a command is a usage error, not help" {
    for ([_][]const []const u8{
        &.{ "--config", "x.toml" },
        &.{ "--root", "sub" },
        &.{ "--no-color", "--root", "sub", "--no-color" },
    }) |argv| {
        try expect(std.meta.activeTag(zentinel.route(argv)) == .passthrough);
        const out = zentinel.dispatch(argv, false);
        try expectEqual(@as(u8, 2), out.exit_code);
        try expect(out.error_code == .cli_invalid_option);
        try expect(out.stdout.len == 0);
        try expect(std.mem.startsWith(u8, out.detail, "--"));
        try expect(std.mem.find(u8, out.reason, "command") != null);
    }
    // A help request still wins, and a bare --no-color is still just help.
    try expectEqualStrings(zentinel.help_text, zentinel.dispatch(&.{ "--config", "x.toml", "--help" }, false).stdout);
    try expectEqualStrings(zentinel.help_text, zentinel.dispatch(&.{"--no-color"}, false).stdout);
}

test "regression: a help token where an init option expects its value is a missing value" {
    for ([_][]const []const u8{
        &.{ "init", "--name", "-h" },
        &.{ "init", "--name", "--help" },
        &.{ "init", "--test-command", "-h" },
        &.{ "init", "--backend", "--help" },
        &.{ "init", "--force", "--name", "--force" },
    }) |argv| {
        try expect(std.meta.activeTag(zentinel.route(argv)) == .passthrough);
        const out = zentinel.dispatch(argv, false);
        try expectEqual(@as(u8, 2), out.exit_code);
        try expect(!out.write_config);
        try expect(out.stdout.len == 0);
        try expectEqualStrings(argv[argv.len - 2], out.detail);
        try expectEqualStrings(zentinel.missing_value_reason, out.reason);
    }
    // A help token after a complete option still asks for help.
    const help = zentinel.route(&.{ "init", "--name", "demo", "-h" });
    try expect(std.meta.activeTag(help) == .command_help);
}

test "regression: a help token in a value position of check, run or list-mutants is not a help request" {
    const check = zentinel.route(&.{ "check", "--config", "-h" });
    try expectEqualStrings("--config", check.usage_error.detail);
    try expectEqualStrings(zentinel.missing_value_reason, check.usage_error.reason);
    try expect(std.meta.activeTag(zentinel.route(&.{ "run", "--config", "--help" })) == .run);
    try expect(std.meta.activeTag(zentinel.route(&.{ "run", "--output", "-h" })) == .run);
    try expect(std.meta.activeTag(zentinel.route(&.{ "list-mutants", "--format", "-h" })) == .list_mutants);
    // Help still wins anywhere else after the command.
    try expect(std.meta.activeTag(zentinel.route(&.{ "run", "--config", "ci.toml", "--help" })) == .command_help);
    try expect(std.meta.activeTag(zentinel.route(&.{ "run", "--quiet", "-h", "--config" })) == .command_help);
    try expect(std.meta.activeTag(zentinel.route(&.{ "list-mutants", "--frob", "-h" })) == .command_help);
}

const run_value_options = [_][]const u8{ "--operator", "--config", "--root", "--mutant", "--report", "--output", "--jobs", "--mode", "--diff", "--scope-files" };

test "regression: a run option followed by another option is missing its value, and the error names it" {
    for (run_value_options) |opt| {
        for ([_][]const []const u8{
            &.{opt},
            &.{ opt, "--quiet" },
            &.{ opt, "-h" },
            &.{ "--verbose", opt, "--no-cache" },
        }) |argv| {
            var problem: run_command.ParseProblem = .{};
            try expectError(error.MissingValue, run_command.parseArgsReporting(argv, &problem));
            try expectEqualStrings(opt, problem.missing_value_for.?);
        }
    }
    // A value that merely contains or is a single `-` is still a value.
    var problem: run_command.ParseProblem = .{};
    const opts = try run_command.parseArgsReporting(&.{ "--config", "./-odd.toml", "--output", "-" }, &problem);
    try expectEqualStrings("./-odd.toml", opts.local_config.?);
    try expectEqualStrings("-", opts.output.?);
    try expectError(error.UnknownOption, run_command.parseArgsReporting(&.{"--frob"}, &problem));
    try expectEqualStrings("--frob", problem.unknown_option.?);
}

test "regression: list-mutants names an unknown option and the option a value is missing for" {
    var problem: lm.ParseProblem = .{};
    try expectError(error.UnknownOption, lm.parseArgsReporting(&.{ "--format", "json", "--frob" }, &problem));
    try expectEqualStrings("--frob", problem.unknown_option.?);
    for ([_][]const u8{ "--operator", "--format", "--backend", "--config", "--root" }) |opt| {
        for ([_][]const []const u8{ &.{opt}, &.{ opt, "--no-color" }, &.{ opt, "-h" } }) |argv| {
            problem = .{};
            try expectError(error.MissingValue, lm.parseArgsReporting(argv, &problem));
            try expectEqualStrings(opt, problem.missing_value_for.?);
        }
    }
}
