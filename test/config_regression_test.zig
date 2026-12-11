//! Regression tests for the config audit: the shell-free command grammar, the
//! strict TOML subset, and config validation and diagnostics. Each test pins
//! one behaviour that was wrong before its fix.
const std = @import("std");
const builtin = @import("builtin");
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

// --- Round 2: paths, containment, encoding, diagnostics ------------------------------

const backslash_is_separator = std.Io.Dir.path.sep == '\\';

test "regression: a backslash in a configured path is a separator only where the platform says so" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try loadOk(arena.allocator(),
        \\[project]
        \\root = "pkg\\sub"
        \\include = ["src\\gen\\*.zig"]
        \\exclude = ["src/gen\\x.zig"]
        \\
        \\[cache]
        \\directory = "cache\\z"
        \\
        \\[report]
        \\output_dir = "out\\reports"
        \\
    );
    if (backslash_is_separator) {
        try expectEqualStrings("pkg/sub", cfg.project_root);
        try expectEqualStrings("src/gen/*.zig", cfg.include[0]);
        try expectEqualStrings("src/gen/x.zig", cfg.exclude[0]);
        try expectEqualStrings("cache/z", cfg.cache_directory);
        try expectEqualStrings("out/reports", cfg.report_output_dir);
    } else {
        // On POSIX `\` is an ordinary file-name character (docs/CONFIG_SPEC.md).
        try expectEqualStrings("pkg\\sub", cfg.project_root);
        try expectEqualStrings("src\\gen\\*.zig", cfg.include[0]);
        try expectEqualStrings("src/gen\\x.zig", cfg.exclude[0]);
        try expectEqualStrings("cache\\z", cfg.cache_directory);
        try expectEqualStrings("out\\reports", cfg.report_output_dir);
    }
}

test "regression: on POSIX an exclude naming a file with a backslash excludes that file" {
    if (backslash_is_separator) return error.SkipZigTest; // `\` cannot be in a Windows file name
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/gen\\x.zig", .data = "pub fn f() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/keep.zig", .data = "pub fn f() void {}\n" });

    const excluded = try loadOk(a, "[project]\nexclude = [\"src/gen\\\\x.zig\"]\n");
    const kept = try zentinel.project_model.discover(a, io, tmp.dir, excluded.include, excluded.exclude);
    try expectEqual(@as(usize, 1), kept.len);
    try expectEqualStrings("src/keep.zig", kept[0]);

    const included = try loadOk(a, "[project]\ninclude = [\"src/gen\\\\x.zig\"]\n");
    const only = try zentinel.project_model.discover(a, io, tmp.dir, included.include, included.exclude);
    try expectEqual(@as(usize, 1), only.len);
    try expectEqualStrings("src/gen\\x.zig", only[0]);
}

test "regression: a drive-relative or rooted path is outside the project root on every platform" {
    // Windows resolves `C:out` against drive C's own current directory, ignoring
    // the directory handle the path is opened through, and `\out` against the
    // root of the current drive. Neither may pass an in-root check; the check is
    // the same on every platform, so a config `check` accepts on Linux CI is
    // contained on Windows too.
    for ([_][]const u8{ "C:out", "c:", "z:report.json", "C:/x", "C:\\x", "\\out", "\\\\server\\share", "/out", "\\", "/" }) |path| {
        if (!config.isOutsideRoot(path)) {
            std.debug.print("in-root check accepted {s}\n", .{path});
            return error.TestUnexpectedResult;
        }
    }
    for ([_][]const u8{ "out", "out/C:x", "zig-out/zentinel", "1:x", "::x", "ab:c" }) |path| {
        if (config.isOutsideRoot(path)) {
            std.debug.print("in-root check refused {s}\n", .{path});
            return error.TestUnexpectedResult;
        }
    }
}

test "regression: every configured and command-line path refuses a drive-relative path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "[report]\noutput_dir = \"C:out\"\n",
        "[cache]\ndirectory = \"d:cache\"\n",
        "[project]\nroot = \"C:pkg\"\n",
        "[report]\noutput_dir = \"\\\\out\"\n",
    }) |toml| {
        const diag = try loadFails(a, toml);
        try expectEqual(config.Code.invalid_value, diag.code);
    }
    // --config, --input-report and doctest --file.
    try std.testing.expectError(error.ConfigOutsideRoot, zentinel.resolveConfigPathForRoot(a, .{ .config_path = "C:ci.toml", .config_explicit = true }));
    try expectEqualStrings("--input-report", zentinel.readPathOutsideRootOption(&.{ "--input-report", "C:report.json" }).?);
    try expectEqualStrings("--file", zentinel.readPathOutsideRootOption(&.{ "--file", "D:README.md" }).?);
}

const LineCase = struct { toml: []const u8, line: usize };

fn expectParseErrorAt(a: std.mem.Allocator, cases: []const LineCase, needle: []const u8) !void {
    for (cases) |case| {
        const diag = try loadFails(a, case.toml);
        try expectEqual(config.Code.parse_error, diag.code);
        if (case.line != diag.line or std.mem.find(u8, diag.message, needle) == null) {
            std.debug.print("line {d} \"{s}\" for:\n{s}\n", .{ diag.line, diag.message, case.toml });
            return error.TestUnexpectedResult;
        }
    }
}

test "regression: zentinel.toml must be UTF-8, reported at the line of the first bad byte" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectParseErrorAt(a, &.{
        // a Latin-1 e-acute inside a string
        .{ .toml = "[project]\nname = \"caf\xe9\"\n", .line = 2 },
        // junk in a comment
        .{ .toml = "# \xff\xfe\n[project]\n", .line = 1 },
        // an overlong encoding of '/'
        .{ .toml = "[project]\n\n# ok\nname = \"x\" # \xc0\xaf\n", .line = 4 },
        // a UTF-16 surrogate encoded as UTF-8
        .{ .toml = "[project]\nname = \"\xed\xa0\x80\"\n", .line = 2 },
        // a sequence cut short
        .{ .toml = "[project]\nname = \"\xe2\x82\"\n", .line = 2 },
        // a lone continuation byte after a BOM
        .{ .toml = "\xef\xbb\xbf[project]\n\x80\n", .line = 2 },
    }, "UTF-8");
    // Well-formed multi-byte UTF-8 still loads, in strings and comments.
    const cfg = try loadOk(a, "# caf\xc3\xa9 \xe2\x9c\x93\n[project]\nname = \"caf\xc3\xa9\"\n");
    try expectEqualStrings("caf\xc3\xa9", cfg.project_name);
}

test "regression: a comment may not hold a control character other than tab" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectParseErrorAt(a, &.{
        .{ .toml = "# a\x00b\n[project]\n", .line = 1 },
        .{ .toml = "[project]\n# \x1b[31mred\x1b[0m\n", .line = 2 },
        .{ .toml = "[project]\nname = \"x\" # \x7f\n", .line = 2 },
        .{ .toml = "[project]\n#\x0c\n", .line = 2 },
    }, "control character in comment");
    // A tab in a comment is fine.
    _ = try loadOk(a, "#\tindented\n[project]\nname = \"x\"\t# trailing\tcomment\n");
}

test "regression: a carriage return is accepted only as part of CRLF" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectParseErrorAt(a, &.{
        .{ .toml = "[project]\nname\r= \"x\"\n", .line = 2 },
        .{ .toml = "[project]\rname = \"x\"\n", .line = 1 },
        .{ .toml = "[project]\nname = \"x\"\r\r\n", .line = 2 },
        .{ .toml = "[project]\nname = \"x\"\rroot = \".\"\n", .line = 2 },
        // A lone CR in a comment would hide the header after it.
        .{ .toml = "# comment\r[project]\n", .line = 1 },
        .{ .toml = "[project]\ninclude = [\r\"src/**/*.zig\"]\n", .line = 2 },
        .{ .toml = "[project]\r", .line = 1 },
    }, "carriage return");
    // CRLF line endings load as before, comments and arrays included.
    const cfg = try loadOk(a, "# zentinel\r\n[project]\r\nname = \"crlf\" # c\r\n\r\ninclude = [\r\n  \"src/**/*.zig\", # first\r\n]\r\n");
    try expectEqualStrings("crlf", cfg.project_name);
    try expectEqual(@as(usize, 1), cfg.include.len);
}

test "regression: duplicate detection is not quadratic: 30,000 keys and 30,000 tables parse quickly" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const toml = zentinel.config_toml;
    const n = 30_000;
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(a, "[project]\n");
    for (0..n) |i| try src.print(a, "k{d} = \"v\"\n", .{i});
    for (0..n) |i| try src.print(a, "[t{d}]\nk{d} = 1\n", .{ i, i });

    const io = std.testing.io;
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    var diag: toml.Diagnostic = .{};
    const doc = try toml.parse(a, src.items, &diag);
    const elapsed_ns = start.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.nanoseconds;
    try expectEqual(@as(usize, 2 * n), doc.entries.len);
    try expectEqual(@as(usize, n + 1), doc.sections.len);
    // The pairwise scan took over half a minute here in a Debug build.
    try expect(elapsed_ns < 5 * std.time.ns_per_s);

    // Duplicates are still found, at the line that repeats them, and the same
    // key in two tables is not a duplicate.
    var dup: toml.Diagnostic = .{};
    try std.testing.expectError(error.ParseError, toml.parse(a, "[a]\nk = 1\n[b]\nk = 1\nj = 2\nk = 3\n", &dup));
    try expectEqual(@as(usize, 6), dup.line);
    try expectEqualStrings("duplicate key", dup.message);
    try std.testing.expectError(error.ParseError, toml.parse(a, "[a]\n[b]\n[ a ]\n", &dup));
    try expectEqual(@as(usize, 3), dup.line);
    try expectEqualStrings("duplicate section", dup.message);
}

test "regression: a read path may pass an in-root symlink, never one that leaves the root" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // symlinks need privileges there
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "proj/ci");
    try tmp.dir.createDirPath(io, "proj/pkg");
    try tmp.dir.writeFile(io, .{ .sub_path = "proj/ci/zentinel.toml", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "out.toml", .data = "" });
    var proj = try tmp.dir.openDir(io, "proj", .{});
    defer proj.close(io);
    try proj.symLink(io, "ci/zentinel.toml", "zentinel.toml", .{});
    try proj.symLink(io, "ci", "cilink", .{ .is_directory = true });
    try proj.symLink(io, "pkg", "pkglink", .{ .is_directory = true });
    try proj.symLink(io, "../out.toml", "escape.toml", .{});
    try proj.symLink(io, "..", "up", .{ .is_directory = true });
    try proj.symLink(io, "nothere", "dangling", .{});
    // A link whose name shares the root's prefix but lies beside it.
    try tmp.dir.createDirPath(io, "projx");
    try proj.symLink(io, "../projx", "beside", .{ .is_directory = true });

    for ([_][]const u8{ "zentinel.toml", "cilink/zentinel.toml", "pkglink", "ci/zentinel.toml", "ci/missing.toml", "cilink/missing.toml" }) |inside| {
        if (config.readPathEscapesRoot(io, proj, inside)) {
            std.debug.print("refused in-root path {s}\n", .{inside});
            return error.TestUnexpectedResult;
        }
    }
    for ([_][]const u8{ "escape.toml", "up", "up/out.toml", "dangling", "beside", "../out.toml", "/etc/hosts" }) |outside| {
        if (!config.readPathEscapesRoot(io, proj, outside)) {
            std.debug.print("accepted escaping path {s}\n", .{outside});
            return error.TestUnexpectedResult;
        }
    }
    // Writes stay strict: any symlinked component is refused.
    try expect(config.pathEscapesRoot(io, proj, "zentinel.toml"));
    try expect(config.pathEscapesRoot(io, proj, "pkglink"));
}

test "regression: a value diagnostic made after loading carries the path, the key's line and the key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "# ci\n[project]\nname = \"x\"\nroot = \"nope\"\n";
    try expectEqualStrings(
        "ci/zentinel.toml:4: could not open project.root nope: FileNotFound [project.root]",
        try config.formatValueDiagnostic(a, "ci/zentinel.toml", source, "project", "root", "could not open project.root nope: FileNotFound"),
    );
    // A default value has no line; the section header's line is used when only
    // the table is there, and nothing when the source does not parse.
    try expectEqual(@as(usize, 2), try config.keyLine(a, source, "project", "include"));
    try expectEqual(@as(usize, 0), try config.keyLine(a, source, "test", "commands"));
    try expectEqual(@as(usize, 0), try config.keyLine(a, "[project\n", "project", "root"));
    try expectEqualStrings(
        "zentinel.toml: m [test.commands]",
        try config.formatValueDiagnostic(a, "zentinel.toml", source, "test", "commands", "m"),
    );
}
