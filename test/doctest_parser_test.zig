const std = @import("std");
const zentinel = @import("zentinel");
const parser = zentinel.doctest.parser;
const block = zentinel.doctest.block;
const error_codes = zentinel.error_codes;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn parse(a: std.mem.Allocator, src: []const u8) !parser.Parsed {
    return parser.parse(a, "doc.md", src);
}

fn firstDoctest(p: parser.Parsed) ?block.Block {
    for (p.blocks) |b| {
        if (b.is_doctest) return b;
    }
    return null;
}

fn doctestCount(p: parser.Parsed) usize {
    var n: usize = 0;
    for (p.blocks) |b| {
        if (b.is_doctest) n += 1;
    }
    return n;
}

test "parses a supported `zig test` block with line numbers and raw content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const src =
        "# Title\n" ++ // 1
        "\n" ++ // 2
        "Some prose.\n" ++ // 3
        "\n" ++ // 4
        "```zig test\n" ++ // 5 opening fence
        "const x = 1;\n" ++ // 6
        "```\n"; // 7 closing fence

    const p = try parse(a, src);
    try expectEqual(@as(usize, 0), p.diagnostics.len);
    try expectEqual(@as(usize, 1), doctestCount(p));

    const b = firstDoctest(p).?;
    try expectEqual(block.Language.zig, b.language);
    try expectEqual(block.Kind.unit_test, b.kind);
    try expect(b.is_doctest);
    try expectEqualStrings("zig test", b.info);
    try expectEqualStrings("const x = 1;\n", b.content);
    try expectEqual(@as(u32, 5), b.line_start);
    try expectEqual(@as(u32, 7), b.line_end);
    try expectEqual(@as(u8, 3), b.fence_len);
}

test "unsupported executable doctest tag emits ZNTL_DOCTEST_UNSUPPORTED_TAG" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const src = "```zig frobnicate\nconst x = 1;\n```\n";
    const p = try parse(a, src);
    try expectEqual(@as(usize, 1), p.diagnostics.len);
    try expectEqualStrings(error_codes.doctest_unsupported_tag, p.diagnostics[0].code);
    try expectEqual(@as(u32, 1), p.diagnostics[0].line);
    try expectEqual(@as(usize, 0), doctestCount(p)); // not an executable doctest
}

test "ordinary non-doctest language blocks are documentation-only with no diagnostic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const src = "```python\nprint(1)\n```\n";
    const p = try parse(a, src);
    try expectEqual(@as(usize, 0), p.diagnostics.len);
    try expectEqual(@as(usize, 1), p.blocks.len);
    try expect(!p.blocks[0].is_doctest);
    try expectEqual(block.Language.other, p.blocks[0].language);
}

test "recognized language blocks without a kind tag are documentation-only" {
    // Regression: a recognized language (text/json/bash/toml/diagnostic) with no
    // doctest kind tag used to fall through to is_doctest = true, contradicting
    // docs/DOCTEST_BLOCK_FORMATS.md ("documentation-only unless explicitly tagged
    // with a supported doctest kind") and failing to end implicit grouping in the
    // extractor. Only a plain `zig` block (compile-pass shorthand) is executable
    // without a kind.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_][]const u8{ "text", "json", "bash", "toml", "diagnostic" }) |lang| {
        const src = try a.print("```{s}\nsome content\n```\n", .{lang});
        const p = try parse(a, src);
        try expectEqual(@as(usize, 0), p.diagnostics.len);
        try expectEqual(@as(usize, 1), p.blocks.len);
        try expect(!p.blocks[0].is_doctest); // documentation-only, no diagnostic
    }

    // A plain `zig` block (no kind) stays executable as the compile-pass shorthand.
    const zig_src = "```zig\nconst x = 1;\n```\n";
    const zp = try parse(a, zig_src);
    try expectEqual(@as(usize, 0), zp.diagnostics.len);
    try expectEqual(@as(usize, 1), doctestCount(zp));
    try expect(zp.blocks[0].is_doctest);
    try expectEqual(block.Language.zig, zp.blocks[0].language);
    try expectEqual(block.Kind.none, zp.blocks[0].kind);
}

test "a quadruple-backtick block keeps a nested triple-backtick example as content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const src =
        "````md\n" ++ // 1 four-backtick open
        "```zig test\n" ++ // 2 nested triple-backtick (content)
        "const x = 1;\n" ++ // 3
        "```\n" ++ // 4 nested close (content)
        "````\n"; // 5 four-backtick close

    const p = try parse(a, src);
    // The nested zig test is content, not a separate block.
    try expectEqual(@as(usize, 0), doctestCount(p));
    try expectEqual(@as(usize, 1), p.blocks.len);
    const b = p.blocks[0];
    try expectEqual(@as(u8, 4), b.fence_len);
    try expectEqual(@as(u32, 1), b.line_start);
    try expectEqual(@as(u32, 5), b.line_end);
    try expect(std.mem.find(u8, b.content, "```zig test") != null);
    try expect(std.mem.find(u8, b.content, "const x = 1;") != null);
}

test "five-backtick fences are documentation-only even with a doctest tag" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const src = "`````zig test\nconst x = 1;\n`````\n";
    const p = try parse(a, src);
    try expectEqual(@as(usize, 0), p.diagnostics.len);
    try expectEqual(@as(usize, 0), doctestCount(p));
    try expectEqual(@as(usize, 1), p.blocks.len);
    try expect(!p.blocks[0].is_doctest);
    try expectEqual(@as(u8, 5), p.blocks[0].fence_len);
}

test "an unclosed doctest fence emits ZNTL_DOCTEST_INVALID_BLOCK" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const src = "```zig test\nconst x = 1;\n"; // never closed
    const p = try parse(a, src);
    try expectEqual(@as(usize, 1), p.diagnostics.len);
    try expectEqualStrings(error_codes.doctest_invalid_block, p.diagnostics[0].code);
}

test "info-string variants classify language, kind, and match mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const src =
        "```bash cli case:help\nzentinel --help\n```\n" ++
        "```json expected subset\n{}\n```\n" ++
        "```text output contains\nhi\n```\n" ++
        "```toml config\n[project]\n```\n" ++
        "```zig before\nreturn a + b;\n```\n" ++
        "```zig after\nreturn a - b;\n```\n";
    const p = try parse(a, src);
    try expectEqual(@as(usize, 0), p.diagnostics.len);
    try expectEqual(@as(usize, 6), doctestCount(p));

    try expectEqual(block.Language.bash, p.blocks[0].language);
    try expectEqual(block.Kind.cli, p.blocks[0].kind);
    try expectEqualStrings("help", p.blocks[0].case_label.?);
    try expectEqual(block.Language.json, p.blocks[1].language);
    try expectEqual(block.Kind.expected, p.blocks[1].kind);
    try expectEqual(block.MatchMode.subset, p.blocks[1].match_mode);
    try expectEqual(block.MatchMode.contains, p.blocks[2].match_mode);
    try expectEqual(block.Language.toml, p.blocks[3].language);
    try expectEqual(block.Kind.config, p.blocks[3].kind);
    try expectEqual(block.Kind.before, p.blocks[4].kind);
    try expectEqual(block.Kind.after, p.blocks[5].kind);
}

test "JSON-only match modes (subset/unordered) on a non-JSON block are unsupported tags, not silent exact" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `subset` and `unordered` are JSON-only match modes. Previously the parser
    // accepted them on a text block silently (match_mode = .subset/.unordered) and
    // matchModeFor then downgraded them to exact matching with no diagnostic. The
    // parser must instead emit doctest_unsupported_tag and refuse each block as a
    // doctest, so the author gets a clear error rather than a confusing false
    // mismatch. A JSON block with the same tag stays valid (see the info-string
    // tests).
    const src =
        "```text output subset\nhi\n```\n" ++ // opens at line 1
        "```text output unordered\nhi\n```\n"; // opens at line 4
    const p = try parse(a, src);

    try expectEqual(@as(usize, 0), doctestCount(p));
    try expectEqual(@as(usize, 2), p.diagnostics.len);
    try expectEqualStrings(error_codes.doctest_unsupported_tag, p.diagnostics[0].code);
    try expectEqual(@as(u32, 1), p.diagnostics[0].line);
    try expectEqualStrings(error_codes.doctest_unsupported_tag, p.diagnostics[1].code);
    try expectEqual(@as(u32, 4), p.diagnostics[1].line);
    // Both blocks are still classified (language recognized) but rejected as doctests.
    try expectEqual(block.Language.text, p.blocks[0].language);
    try expect(!p.blocks[0].is_doctest);
    try expect(!p.blocks[1].is_doctest);
}

test "parses a fixture markdown file into the expected doctest blocks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const path = "test/fixtures/doctest/parser/sample.md";
    const src = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, a, std.Io.Limit.limited(1 << 20));
    const p = try parser.parse(a, path, src);

    try expectEqual(@as(usize, 0), p.diagnostics.len);
    try expectEqual(@as(usize, 2), doctestCount(p)); // zig test + bash cli; python is doc-only
    const dt = firstDoctest(p).?;
    try expectEqual(block.Language.zig, dt.language);
    try expectEqual(block.Kind.unit_test, dt.kind);
    try expectEqualStrings(path, dt.file);
}

test "parsing is deterministic and prose-invariant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bare = "```zig test\nconst x = 1;\n```\n";
    const surrounded = "lead prose\n\n## heading\n\n" ++ bare ++ "\ntrailing prose\n";

    const r1 = try parse(a, bare);
    const r2 = try parse(a, bare);
    try expectEqual(r1.blocks.len, r2.blocks.len);
    for (r1.blocks, r2.blocks) |x, y| {
        try expectEqualStrings(x.content, y.content);
        try expectEqual(x.line_start, y.line_start);
        try expectEqualStrings(x.info, y.info);
    }

    // Prose around the fence does not change extracted content.
    const rs = try parse(a, surrounded);
    const db = firstDoctest(rs).?;
    try expectEqualStrings("const x = 1;\n", db.content);
}

// `skip:<os>` is enforced (docs/DOCTEST_BLOCK_FORMATS.md "Skipping on one
// platform"), unlike the reserved `exit:`/`cwd:` metadata: it is parsed into the
// block, and anything that would make it silently ineffective is invalid.
test "skip:<os> names the platform a runnable block is not run on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const runs = [_][]const u8{
        "```bash cli skip:windows\nzentinel version\n```\n",
        "```zig skip:macos\nconst x = 1;\n```\n",
        "```zig test skip:linux\ntest \"t\" {}\n```\n",
        "```zig compile_fail skip:windows\nconst x: u8 = -1;\n```\n",
        "```toml config skip:windows\n[project]\nname = \"x\"\n```\n",
        "```toml config_fail case:bad skip:linux\n[nope]\n```\n",
    };
    const want = [_]std.Target.Os.Tag{ .windows, .macos, .linux, .windows, .windows, .linux };
    for (runs, want) |src, os| {
        const p = try parse(a, src);
        try expectEqual(@as(usize, 0), p.diagnostics.len);
        const b = firstDoctest(p) orelse return error.NoDoctest;
        try expectEqual(os, b.skip_on.?);
    }

    // Without the token a block runs everywhere.
    const plain = try parse(a, "```bash cli\nzentinel version\n```\n");
    try expect(firstDoctest(plain).?.skip_on == null);
}

test "a skip:<os> that could not take effect makes the fence invalid" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const rejected = [_][]const u8{
        // Not a platform name (a typo must not quietly run the case).
        "```bash cli skip:win\nzentinel version\n```\n",
        "```bash cli skip:\nzentinel version\n```\n",
        // Two platforms on one fence.
        "```bash cli skip:windows skip:macos\nzentinel version\n```\n",
        // Blocks that never run: an expectation, a mutation pair, a
        // documentation-only fence.
        "```text output skip:windows\nzentinel 0.1.0\n```\n",
        "```json expected subset skip:windows\n{}\n```\n",
        "```zig before skip:windows\nconst x = 1 + 2;\n```\n",
        "```zig after skip:windows\nconst x = 1 - 2;\n```\n",
        "```bash skip:windows\nls\n```\n",
    };
    for (rejected) |src| {
        const p = try parse(a, src);
        try expectEqual(@as(usize, 1), p.diagnostics.len);
        try expectEqualStrings(error_codes.doctest_unsupported_tag, p.diagnostics[0].code);
        try expectEqual(@as(usize, 0), doctestCount(p));
    }
}
