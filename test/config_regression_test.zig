//! Regression tests for the config audit: the shell-free command grammar, the
//! strict TOML subset, and config validation and diagnostics. Each test pins
//! one behaviour that was wrong before its fix.
const std = @import("std");
const zentinel = @import("zentinel");

const config = zentinel.config;
const command = zentinel.command;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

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

test "config.operatorEnabled reflects the expanded [mutators] enabled set" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try loadOk(arena.allocator(), "[mutators]\nenabled = [\"arithmetic_add_sub\"]\n");
    try expect(config.operatorEnabled(cfg, "arithmetic_add_sub"));
    try expect(!config.operatorEnabled(cfg, "boolean_literal"));
}

// --- Shell-free command grammar ------------------------------------------------

fn expectInvalid(a: std.mem.Allocator, source: []const u8) !void {
    const parsed = try command.parse(a, source);
    if (parsed != .invalid) {
        std.debug.print("command unexpectedly valid: {s}\n", .{source});
        return error.TestUnexpectedResult;
    }
    // The allocation-free validator and the parser are one scanner.
    try expectEqual(@as(?command.Reason, parsed.invalid), command.validate(source));
}

test "a command field is exactly one bare or one quoted token" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "zig bu\"il\"d test",
        "zig \"a\"'b'",
        "zig \"it's\"",
        "zig 'say \"hi\"'",
        "zig a\"b\"",
    }) |source| try expectInvalid(a, source);

    // The documented escape keeps the other delimiter expressible.
    const ok = try command.parse(a, "zig \"it\\'s\"");
    try expect(ok == .ok);
    try expectEqualStrings("it's", ok.ok[1]);
    try expect(command.validate("zig \"it\\'s\"") == null);
}

test "control bytes are not valid command text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "zig\x00build test",
        "zig build\x01 test",
        "zig build test\n",
        "zig 'a\x00b'",
        "zig build\x7f",
    }) |source| try expectInvalid(a, source);
}

test "only a NAME= prefix is an environment assignment" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const path = try command.parse(a, "./a=b/zig build test");
    try expect(path == .ok);
    try expectEqualStrings("./a=b/zig", path.ok[0]);

    const assign = try command.parse(a, "FOO=1 zig build test");
    try expect(assign == .invalid);
    try expectEqual(command.Reason.env_assignment, assign.invalid);
}

// --- TOML subset ----------------------------------------------------------------

test "an unknown section is rejected even when it holds no key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const diag = try loadFails(arena.allocator(), "[bogus]\n");
    try expectEqual(config.Code.unknown_key, diag.code);
    try expectEqual(@as(usize, 1), diag.line);
}

test "a key outside any section gets a message that says so" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const diag = try loadFails(arena.allocator(), "name = \"x\"\n");
    try expect(std.mem.find(u8, diag.message, "outside any [section]") != null);
}

test "TOML the subset does not define is a parse error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        // a key on the section header's line
        "[project] name = \"x\"\n",
        // the same table twice
        "[project]\nname = \"a\"\n[project]\nroot = \".\"\n",
        // integer with leading zeros
        "[test]\ntimeout_ms = 007\n",
        // raw control bytes inside a string
        "[project]\nname = \"a\x00b\"\n",
        "[project]\nname = \"a\x1bb\"\n",
    }) |toml| {
        const diag = try loadFails(a, toml);
        try expectEqual(config.Code.parse_error, diag.code);
        try expect(diag.line > 0);
    }
}

test "whitespace inside the section brackets is accepted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try loadOk(arena.allocator(), "[ project ]\nname = \"spaced\"\n");
    try expectEqualStrings("spaced", cfg.project_name);
}

test "a config diagnostic carries the line and renders path, line and key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const unknown = try loadFails(a, "[project]\nname = \"x\"\nbogus = 1\n");
    try expectEqual(@as(usize, 3), unknown.line);
    const rendered = try config.formatDiagnostic(a, "ci/zentinel.toml", unknown);
    try expect(std.mem.startsWith(u8, rendered, "ci/zentinel.toml:3: "));
    try expect(std.mem.endsWith(u8, rendered, " [project.bogus]"));

    // A value error points at the key's own line too.
    const value = try loadFails(a, "[project]\nname = \"x\"\n\n[test]\ntimeout_ms = 0\n");
    try expectEqual(@as(usize, 5), value.line);
    try expectEqualStrings("timeout_ms", value.key);
}

// --- Config validation ----------------------------------------------------------

test "output and cache directories may not be the project root itself" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "[report]\noutput_dir = \"\"\n",
        "[report]\noutput_dir = \".\"\n",
        "[report]\noutput_dir = \"./\"\n",
        "[cache]\ndirectory = \"\"\n",
        "[cache]\ndirectory = \".\"\n",
    }) |toml| {
        const diag = try loadFails(a, toml);
        try expectEqual(config.Code.invalid_value, diag.code);
    }
}

test "configured directories and patterns are stored in canonical form" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try loadOk(arena.allocator(),
        \\[project]
        \\root = "./pkg/"
        \\include = ["./src/**/*.zig", "lib//*.zig"]
        \\exclude = ["./src/gen/", "test/**"]
        \\
        \\[cache]
        \\directory = "./.zig-cache/zentinel/"
        \\
        \\[report]
        \\output_dir = "./zig-out//zentinel/"
        \\
    );
    try expectEqualStrings("pkg", cfg.project_root);
    try expectEqualStrings("src/**/*.zig", cfg.include[0]);
    try expectEqualStrings("lib/*.zig", cfg.include[1]);
    try expectEqualStrings("src/gen", cfg.exclude[0]);
    try expectEqualStrings(".zig-cache/zentinel", cfg.cache_directory);
    try expectEqualStrings("zig-out/zentinel", cfg.report_output_dir);
}

test "an empty project.root is rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const diag = try loadFails(arena.allocator(), "[project]\nroot = \"\"\n");
    try expectEqual(config.Code.invalid_value, diag.code);
    try expectEqualStrings("root", diag.key);
}

test "glob syntax zentinel does not implement is rejected instead of matched literally" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "[project]\ninclude = [\"src/?.zig\"]\n",
        "[project]\ninclude = [\"src/[ab].zig\"]\n",
        "[project]\nexclude = [\"src/{a,b}.zig\"]\n",
        "[project]\nexclude = [\"\"]\n",
    }) |toml| {
        const diag = try loadFails(a, toml);
        try expectEqual(config.Code.invalid_value, diag.code);
    }
}

test "report.formats may not be empty and each format names one artifact file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const diag = try loadFails(arena.allocator(), "[report]\nformats = []\n");
    try expectEqual(config.Code.invalid_value, diag.code);

    try expectEqualStrings("report.txt", config.reportArtifact("text").?.fileName());
    try expectEqualStrings("report.json", config.reportArtifact("json").?.fileName());
    try expectEqualStrings("report.jsonl", config.reportArtifact("jsonl").?.fileName());
    try expectEqualStrings("report.junit.xml", config.reportArtifact("junit").?.fileName());
    try expect(config.reportArtifact("html") == null);
}

test "an omitted project.name defaults to the project root directory name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const unnamed = try loadOk(a, "[test]\ncommands = [\"zig build test\"]\n");
    try expect(!unnamed.project_name_set);
    try expectEqualStrings("widgets", config.effectiveProjectName(unnamed, "widgets"));
    // No directory name available: the documented fallback literal.
    try expectEqualStrings("example", config.effectiveProjectName(unnamed, null));
    try expectEqualStrings("example", config.effectiveProjectName(unnamed, ""));

    const named = try loadOk(a, "[project]\nname = \"chosen\"\n");
    try expect(named.project_name_set);
    try expectEqualStrings("chosen", config.effectiveProjectName(named, "widgets"));
}
