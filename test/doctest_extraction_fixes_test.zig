// Regression tests for the doctest parser/extractor audit findings: fences that
// were mis-detected or silently skipped, unvalidated tags and labels, grouping
// rules the extractor did not implement, and refs that broke on a `:` in the
// documentation path.
const std = @import("std");
const zentinel = @import("zentinel");
const parser = zentinel.doctest.parser;
const extractor = zentinel.doctest.extractor;
const block = zentinel.doctest.block;
const dcase = zentinel.doctest.case;
const error_codes = zentinel.error_codes;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn doctestCount(p: parser.Parsed) usize {
    var n: usize = 0;
    for (p.blocks) |b| {
        if (b.is_doctest) n += 1;
    }
    return n;
}

fn firstDoctest(p: parser.Parsed) ?block.Block {
    for (p.blocks) |b| {
        if (b.is_doctest) return b;
    }
    return null;
}

fn hasInvalidMessage(ex: extractor.Extracted, needle: []const u8) bool {
    for (ex.invalid) |ic| {
        if (std.mem.find(u8, ic.message, needle) != null) return true;
    }
    return false;
}

// --- fence detection -------------------------------------------------------

test "a line that starts with an inline code span is not a fence opener" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // The first line begins with three backticks but closes them on the same
    // line: an inline code span. It used to open a fence that swallowed the
    // real doctest below it (0 cases, exit 0).
    const src =
        "```zig test``` is the tag for an executable snippet.\n" ++
        "\n" ++
        "```zig test\n" ++
        "test \"ok\" {}\n" ++
        "```\n";
    const p = try parser.parse(arena.allocator(), "doc.md", src);
    try expectEqual(@as(usize, 0), p.diagnostics.len);
    try expectEqual(@as(usize, 1), doctestCount(p));
    try expectEqual(@as(u32, 3), firstDoctest(p).?.line_start);
}

test "an indented fence is recognized and its indentation is removed from the content" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A fence inside a list item. With three spaces the content kept its
    // indentation (so an exact `text output` could never match); with four or
    // more the fence was not recognized at all.
    const three =
        "1. Step:\n" ++
        "   ```text output\n" ++
        "   hello\n" ++
        "     nested\n" ++
        "   ```\n";
    const p3 = try parser.parse(a, "doc.md", three);
    try expectEqual(@as(usize, 1), doctestCount(p3));
    try expectEqualStrings("hello\n  nested\n", firstDoctest(p3).?.content);

    const deep =
        "- outer\n" ++
        "    - inner\n" ++
        "\n" ++
        "      ```zig test\n" ++
        "      test \"ok\" {}\n" ++
        "      ```\n" ++
        "\t```zig test\n" ++
        "\ttest \"tab\" {}\n" ++
        "\t```\n";
    const pd = try parser.parse(a, "doc.md", deep);
    try expectEqual(@as(usize, 2), doctestCount(pd));
    try expectEqualStrings("test \"ok\" {}\n", pd.blocks[0].content);
    try expectEqualStrings("test \"tab\" {}\n", pd.blocks[1].content);
}

test "a fence on a list-item line is a fence and its closer does not open a phantom fence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `- ```zig test` was not recognised: its body was prose, its closer opened
    // a documentation fence that swallowed the next doctest, and the run said
    // "1 cases, passed=1" without running the failing example.
    const src =
        "# Lists\n" ++ // 1
        "\n" ++ // 2
        "- ```zig test\n" ++ // 3
        "  const std = @import(\"std\");\n" ++ // 4
        "  test \"same line list\" { try std.testing.expect(false); }\n" ++ // 5
        "  ```\n" ++ // 6
        "\n" ++ // 7
        "After list text.\n" ++ // 8
        "\n" ++ // 9
        "```zig test\n" ++ // 10
        "const std = @import(\"std\");\n" ++ // 11
        "test \"after\" { try std.testing.expect(true); }\n" ++ // 12
        "```\n"; // 13
    const p = try parser.parse(a, "doc.md", src);
    try expectEqual(@as(usize, 0), p.diagnostics.len);
    try expectEqual(@as(usize, 2), doctestCount(p));
    try expectEqual(@as(u32, 3), p.blocks[0].line_start);
    try expectEqual(@as(u32, 6), p.blocks[0].line_end);
    // The list item's content indentation (the marker and its space) is
    // removed from every content line, as CommonMark does.
    try expectEqualStrings("const std = @import(\"std\");\ntest \"same line list\" { try std.testing.expect(false); }\n", p.blocks[0].content);
    try expectEqual(@as(u32, 10), p.blocks[1].line_start);

    // Every list marker CommonMark knows: `-`, `*`, `+`, `1.` and `1)`, also
    // nested and with more than one space after the marker.
    const markers =
        "* ```zig test\n" ++
        "  test \"star\" {}\n" ++
        "  ```\n" ++
        "+ ```zig test\n" ++
        "  test \"plus\" {}\n" ++
        "  ```\n" ++
        "1. ```zig test\n" ++
        "   test \"dot\" {}\n" ++
        "   ```\n" ++
        "12) ```zig test\n" ++
        "    test \"paren\" {}\n" ++
        "    ```\n" ++
        "- outer\n" ++
        "  -   ```zig test\n" ++
        "      test \"nested\" {}\n" ++
        "      ```\n";
    const pm = try parser.parse(a, "doc.md", markers);
    try expectEqual(@as(usize, 0), pm.diagnostics.len);
    try expectEqual(@as(usize, 5), doctestCount(pm));
    const names = [_][]const u8{ "star", "plus", "dot", "paren", "nested" };
    for (names, 0..) |name, i| {
        try expectEqualStrings(try a.print("test \"{s}\" {{}}\n", .{name}), pm.blocks[i].content);
    }

    // A marker must be followed by a space: `-```zig` is prose, and so is a
    // line where the backticks are not right after the marker's spaces.
    const not_items =
        "-```zig test\n" ++
        "1.```zig test\n" ++
        "- text ```zig test\n";
    const pn = try parser.parse(a, "doc.md", not_items);
    try expectEqual(@as(usize, 0), pn.blocks.len);
}

test "an info-less fence that would swallow a doctest is reported, and the doctest still runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A stray closer (here after an opener the parser does not take as a fence)
    // opens an info-less fence. Its closing line is the next doctest's closer,
    // so the doctest in between used to vanish without a word.
    const src =
        "> ```zig\n" ++ // 1 a blockquoted opener: reported on its own
        "stray text\n" ++ // 2
        "```\n" ++ // 3 stray closer
        "\n" ++ // 4
        "```zig test\n" ++ // 5
        "test \"swallowed\" { try @import(\"std\").testing.expect(false); }\n" ++ // 6
        "```\n" ++ // 7
        "\n" ++ // 8
        "```zig test\n" ++ // 9
        "test \"next\" {}\n" ++ // 10
        "```\n"; // 11
    const ex = try extractor.extractSource(a, "doc.md", src);
    var stray = false;
    for (ex.diagnostics) |d| {
        if (d.line == 3) {
            stray = true;
            try expectEqualStrings(error_codes.doctest_invalid_block, d.code);
        }
    }
    try expect(stray);
    // Both doctests after the stray line are cases again.
    try expectEqual(@as(usize, 2), ex.cases.len);
    try expectEqual(@as(u32, 5), ex.cases[0].anchor_line);
    try expectEqual(@as(u32, 9), ex.cases[1].anchor_line);

    // An info-less fence that is just closed by its own closer is ordinary
    // documentation, and a longer info-less fence may show a doctest example.
    const fine =
        "```\n" ++
        "plain text\n" ++
        "```\n" ++
        "\n" ++
        "````\n" ++
        "```zig test\n" ++
        "test \"example only\" {}\n" ++
        "```\n" ++
        "````\n";
    const pf = try parser.parse(a, "doc.md", fine);
    try expectEqual(@as(usize, 0), pf.diagnostics.len);
    try expectEqual(@as(usize, 0), doctestCount(pf));

    // An unterminated info-less fence above a doctest swallows the rest of the
    // file; that is reported too.
    const open =
        "```\n" ++
        "never closed\n" ++
        "\n" ++
        "```zig test\n" ++
        "test \"hidden\" {}\n";
    const po = try parser.parse(a, "doc.md", open);
    try expect(po.diagnostics.len >= 1);
    try expectEqual(@as(u32, 1), po.diagnostics[0].line);
}

test "a tilde fence hides nested backtick fences and an executable-looking one is invalid" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A `~~~` block that shows a doctest as an example: the inner backtick
    // fence is content, not a doctest to execute.
    const showing =
        "~~~md\n" ++
        "```zig test\n" ++
        "test \"example only\" { unreachable; }\n" ++
        "```\n" ++
        "~~~\n";
    const p = try parser.parse(a, "doc.md", showing);
    try expectEqual(@as(usize, 0), doctestCount(p));
    try expectEqual(@as(usize, 0), p.diagnostics.len);

    // A doctest written with tildes used to be skipped without a word.
    const tilde =
        "~~~zig test\n" ++
        "test \"never ran\" {}\n" ++
        "~~~\n";
    const pt = try parser.parse(a, "doc.md", tilde);
    try expectEqual(@as(usize, 0), doctestCount(pt));
    try expectEqual(@as(usize, 1), pt.diagnostics.len);
    try expectEqualStrings(error_codes.doctest_invalid_block, pt.diagnostics[0].code);
    try expectEqualStrings("doctest fences must use backticks", pt.diagnostics[0].message);
}

test "a doctest fence inside a blockquote is reported, not silently skipped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src =
        "> ```zig test\n" ++
        "> test \"quoted\" {}\n" ++
        "> ```\n" ++
        "\n" ++
        "> ```text\n" ++
        "> plain quoted output is documentation\n" ++
        "> ```\n";
    const p = try parser.parse(arena.allocator(), "doc.md", src);
    try expectEqual(@as(usize, 0), doctestCount(p));
    try expectEqual(@as(usize, 1), p.diagnostics.len);
    try expectEqual(@as(u32, 1), p.diagnostics[0].line);
    try expectEqualStrings("doctest fences inside blockquotes are not supported", p.diagnostics[0].message);
}

test "a doctest inside an HTML comment is not executed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src =
        "<!--\n" ++
        "```zig test\n" ++
        "test \"commented out\" { unreachable; }\n" ++
        "```\n" ++
        "-->\n" ++
        "\n" ++
        "<!-- one-line comment -->\n" ++
        "```zig test\n" ++
        "test \"live\" {}\n" ++
        "```\n";
    const p = try parser.parse(arena.allocator(), "doc.md", src);
    try expectEqual(@as(usize, 0), p.diagnostics.len);
    try expectEqual(@as(usize, 1), doctestCount(p));
    try expectEqual(@as(u32, 8), firstDoctest(p).?.line_start);
}

test "a doctest fence closed with a different fence length is invalid" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src =
        "```zig test\n" ++
        "test \"ok\" {}\n" ++
        "````\n";
    const p = try parser.parse(arena.allocator(), "doc.md", src);
    try expectEqual(@as(usize, 0), doctestCount(p));
    try expectEqual(@as(usize, 1), p.diagnostics.len);
    try expectEqualStrings("opening and closing doctest fences must use the same length", p.diagnostics[0].message);
}

// --- tag and label validation ----------------------------------------------

test "kind tags are only accepted on the fence language they belong to" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Each of these used to be accepted: `text compile_fail` "passed" without
    // compiling anything, `json cli` executed JSON as a command line, and a
    // second kind tag silently replaced the first.
    const nonsense = [_][]const u8{
        "```text compile_fail\nx\n```\n",
        "```bash config_fail\nx\n```\n",
        "```json cli\nzentinel version\n```\n",
        "```toml test\nx = 1\n```\n",
        "```zig cli\nzentinel version\n```\n",
        "```zig test compile_fail\ntest {}\n```\n",
        "```zig test contains\ntest {}\n```\n",
        "```text output contains regex\nx\n```\n",
        "```json expected contains\n{}\n```\n",
        "```diagnostic expected contains\nerror: x\n```\n",
        "```text contains\nx\n```\n",
    };
    for (nonsense) |src| {
        const p = try parser.parse(a, "doc.md", src);
        try expectEqual(@as(usize, 0), doctestCount(p));
        try expectEqual(@as(usize, 1), p.diagnostics.len);
        try expectEqualStrings(error_codes.doctest_unsupported_tag, p.diagnostics[0].code);
        try expect(p.blocks[0].invalid != null);
    }

    // The documented combinations stay valid.
    const valid = [_][]const u8{
        "```zig\nconst x = 1;\n```\n",
        "```zig test\ntest {}\n```\n",
        "```zig compile_fail\nconst x: u8 = \"\";\n```\n",
        "```bash cli\nzentinel version\n```\n",
        "```toml config\n[project]\n```\n",
        "```toml config_fail\n[project]\n```\n",
        "```text output\nx\n```\n",
        "```text output exact\nx\n```\n",
        "```text output contains\nx\n```\n",
        "```text output regex\nx\n```\n",
        "```json expected\n{}\n```\n",
        "```json expected subset\n{}\n```\n",
        "```json expected unordered\n{}\n```\n",
        "```diagnostic expected\nerror: x\n```\n",
        "```bash cli exit:0 cwd:fixture\nzentinel version\n```\n",
    };
    for (valid) |src| {
        const p = try parser.parse(a, "doc.md", src);
        try expectEqual(@as(usize, 0), p.diagnostics.len);
        try expectEqual(@as(usize, 1), doctestCount(p));
    }
}

test "case labels must match the documented pattern" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bad = [_][]const u8{
        "```zig test case:\ntest {}\n```\n",
        "```zig test case:Upper\ntest {}\n```\n",
        "```zig test case:-leading\ntest {}\n```\n",
        "```zig test case:has.dot\ntest {}\n```\n",
        "```zig test case:a case:b\ntest {}\n```\n",
    };
    for (bad) |src| {
        const p = try parser.parse(a, "doc.md", src);
        try expectEqual(@as(usize, 0), doctestCount(p));
        try expectEqual(@as(usize, 1), p.diagnostics.len);
        try expectEqualStrings(error_codes.doctest_invalid_block, p.diagnostics[0].code);
    }
    const ok = try parser.parse(a, "doc.md", "```zig test case:boundary-check_2\ntest {}\n```\n");
    try expectEqual(@as(usize, 0), ok.diagnostics.len);
    try expectEqualStrings("boundary-check_2", firstDoctest(ok).?.case_label.?);
    try expect(parser.isValidLabel("a"));
    try expect(!parser.isValidLabel("_a"));
}

test "two producer cases with the same label in one file are invalid" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src =
        "```bash cli case:dup\n" ++
        "zentinel version\n" ++
        "```\n" ++
        "\n" ++
        "```bash cli case:dup\n" ++
        "zentinel --help\n" ++
        "```\n";
    const ex = try extractor.extractSource(arena.allocator(), "doc.md", src);
    try expectEqual(@as(usize, 0), ex.cases.len);
    try expectEqual(@as(usize, 2), ex.invalid.len);
    try expect(hasInvalidMessage(ex, "duplicate case label"));
}

test "regression: a duplicate label is found when the other holder is invalid" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The duplicate check only compared valid cases, so a label also held by
    // an invalid producer (here: an unsupported tag, or an expectation-taking
    // problem) went unnoticed and the valid holder ran.
    const holders = [_][]const u8{
        "```zig test bogus case:dup\ntest {}\n```\n",
        "```zig case:dup\npub const a = 1;\n```\n\n```text output\nx\n```\n",
        "```bash cli case:dup\nzentinel version\n```\n\n```json expected\n{ nope }\n```\n",
    };
    for (holders, 0..) |invalid_holder, n| {
        const src = try std.fmt.allocPrint(a, "{s}\n# Next\n\n```bash cli case:dup\nzentinel --help\n```\n", .{invalid_holder});
        const ex = try extractor.extractSource(a, "doc.md", src);
        expectEqual(@as(usize, 0), ex.cases.len) catch |err| {
            std.debug.print("holder {d} not detected\n", .{n});
            return err;
        };
        try expect(hasInvalidMessage(ex, "duplicate case label"));
    }

    // A label on a stray expectation block names no case of its own: it is
    // not a second holder.
    const stray = "```text output case:dup\nx\n```\n\n```bash cli case:dup\nzentinel --help\n```\n";
    const ex = try extractor.extractSource(a, "doc.md", stray);
    try expectEqual(@as(usize, 1), ex.cases.len);
    try expect(!hasInvalidMessage(ex, "duplicate case label"));
}

// --- grouping --------------------------------------------------------------

test "a labeled expectation joins the producer with that label, not the adjacent one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src =
        "```bash cli case:alpha\n" ++ // 1
        "zentinel version\n" ++
        "```\n" ++
        "\n" ++
        "```bash cli case:beta\n" ++ // 5
        "zentinel --help\n" ++
        "```\n" ++
        "\n" ++
        "```text output contains case:alpha\n" ++ // 9
        "zentinel\n" ++
        "```\n";
    const ex = try extractor.extractSource(arena.allocator(), "doc.md", src);
    try expectEqual(@as(usize, 0), ex.invalid.len);
    try expectEqual(@as(usize, 2), ex.cases.len);
    // The expectation is adjacent to `beta` but labeled `alpha`.
    try expectEqualStrings("alpha", ex.cases[0].label.?);
    try expectEqual(@as(usize, 2), ex.cases[0].block_refs.len);
    try expectEqualStrings("doc.md:9:alpha", ex.cases[0].block_refs[1]);
    try expectEqual(@as(usize, 1), ex.cases[1].block_refs.len);
}

test "an expectation labeled for a case that does not exist is invalid" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src =
        "```bash cli case:alpha\n" ++
        "zentinel version\n" ++
        "```\n" ++
        "\n" ++
        "```text output case:other\n" ++
        "zentinel\n" ++
        "```\n";
    const ex = try extractor.extractSource(arena.allocator(), "doc.md", src);
    try expectEqual(@as(usize, 1), ex.cases.len);
    try expectEqual(@as(usize, 1), ex.cases[0].block_refs.len);
    try expectEqual(@as(usize, 1), ex.invalid.len);
    try expect(hasInvalidMessage(ex, "does not match a preceding producer"));
}

test "a section heading ends implicit expectation grouping" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const atx =
        "```bash cli\n" ++
        "zentinel version\n" ++
        "```\n" ++
        "\n" ++
        "## Unrelated section\n" ++
        "\n" ++
        "```text output\n" ++
        "something else entirely\n" ++
        "```\n";
    const ex = try extractor.extractSource(a, "doc.md", atx);
    try expectEqual(@as(usize, 1), ex.cases.len);
    try expectEqual(@as(usize, 1), ex.cases[0].block_refs.len);
    try expectEqual(@as(usize, 1), ex.invalid.len);
    try expect(hasInvalidMessage(ex, "no preceding producer"));

    const setext =
        "```bash cli\n" ++
        "zentinel version\n" ++
        "```\n" ++
        "\n" ++
        "Unrelated section\n" ++
        "-----------------\n" ++
        "\n" ++
        "```text output\n" ++
        "x\n" ++
        "```\n";
    const ex2 = try extractor.extractSource(a, "doc.md", setext);
    try expectEqual(@as(usize, 1), ex2.cases[0].block_refs.len);
    try expectEqual(@as(usize, 1), ex2.invalid.len);

    // Prose without a heading does not end the grouping, and a `#` line inside
    // a fenced block is not a heading.
    const prose =
        "```bash cli\n" ++
        "zentinel version\n" ++
        "```\n" ++
        "\n" ++
        "It prints:\n" ++
        "\n" ++
        "```text output contains\n" ++
        "# not a heading\n" ++
        "```\n";
    const ex3 = try extractor.extractSource(a, "doc.md", prose);
    try expectEqual(@as(usize, 0), ex3.invalid.len);
    try expectEqual(@as(usize, 2), ex3.cases[0].block_refs.len);
}

// --- invalid cases ---------------------------------------------------------

test "every extraction problem is also a report-ready invalid case" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src =
        "```zig test bogus\n" ++ // 1: unsupported tag
        "test {}\n" ++
        "```\n" ++
        "\n" ++
        "```json expected\n" ++ // 5: orphan expectation
        "{}\n" ++
        "```\n" ++
        "\n" ++
        "```zig before\n" ++ // 9: before without after
        "const a = 1 + 2;\n" ++
        "```\n" ++
        "\n" ++
        "```zig\n" ++ // 13: compile-pass with expectation
        "const b = 1;\n" ++
        "```\n" ++
        "\n" ++
        "```text output\n" ++ // 17
        "x\n" ++
        "```\n";
    const ex = try extractor.extractSource(arena.allocator(), "doc.md", src);
    try expectEqual(@as(usize, 0), ex.cases.len);
    try expectEqual(@as(usize, 4), ex.invalid.len);

    try expectEqual(@as(u32, 1), ex.invalid[0].case.line_start);
    try expectEqual(dcase.CaseKind.zig_test, ex.invalid[0].case.kind);
    try expectEqualStrings(error_codes.doctest_unsupported_tag, ex.invalid[0].code);

    // An orphan expectation determines no producer kind; it is reported as `cli`.
    try expectEqual(@as(u32, 5), ex.invalid[1].case.line_start);
    try expectEqual(dcase.CaseKind.cli, ex.invalid[1].case.kind);
    try expectEqualStrings(error_codes.doctest_invalid_block, ex.invalid[1].code);

    try expectEqual(dcase.CaseKind.mutation, ex.invalid[2].case.kind);
    try expectEqualStrings("zig before without a matching zig after", ex.invalid[2].message);

    // The compile-pass group keeps both blocks as evidence.
    try expectEqual(dcase.CaseKind.zig_compile_pass, ex.invalid[3].case.kind);
    try expectEqual(@as(usize, 2), ex.invalid[3].case.block_refs.len);
    try expectEqual(@as(u32, 19), ex.invalid[3].case.line_end);

    for (ex.invalid) |ic| {
        try expect(std.mem.startsWith(u8, ic.case.id, "dt_"));
        try expectEqual(@as(usize, dcase.id_len), ic.case.id.len);
    }
}

test "duplicate identical cases become one invalid case that lists every occurrence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src =
        "```bash cli\n" ++ // 1
        "zentinel version\n" ++
        "```\n" ++
        "\n" ++
        "```bash cli\n" ++ // 5
        "zentinel version\n" ++
        "```\n";
    const ex = try extractor.extractSource(arena.allocator(), "doc.md", src);
    try expectEqual(@as(usize, 0), ex.cases.len);
    // One diagnostic per occurrence, but a single report entry: report case ids
    // must stay unique without putting a line number into the durable id.
    try expectEqual(@as(usize, 2), ex.diagnostics.len);
    try expectEqual(@as(usize, 1), ex.invalid.len);
    try expectEqual(@as(u32, 1), ex.invalid[0].case.line_start);
    try expectEqual(@as(usize, 2), ex.invalid[0].case.block_refs.len);
    try expectEqualStrings("doc.md:1", ex.invalid[0].case.block_refs[0]);
    try expectEqualStrings("doc.md:5", ex.invalid[0].case.block_refs[1]);
}

// --- refs for a path that contains a colon ----------------------------------

test "block lines are recorded so a colon in the doc path cannot hide an expectation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src =
        "```bash cli\n" ++
        "zentinel version\n" ++
        "```\n" ++
        "\n" ++
        "```text output\n" ++
        "zentinel 0.0.0\n" ++
        "```\n";
    const ex = try extractor.extractSource(arena.allocator(), "docs/release:2026.md", src);
    try expectEqual(@as(usize, 1), ex.cases.len);
    const c = ex.cases[0];
    try expectEqual(@as(usize, 2), c.block_lines.len);
    try expectEqual(@as(u32, 1), c.block_lines[0]);
    try expectEqual(@as(u32, 5), c.block_lines[1]);
    // The ref text itself now parses back to the same line.
    try expectEqual(@as(u32, 5), dcase.lineOfRef(c.block_refs[1]));
}

// --- producers that cannot carry an expectation ------------------------------

test "an expectation after toml config or after a mutation pair is an invalid case" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A valid config produces no output, so a `json expected` block after
    // `toml config` could only ever fail with an unrelated snapshot mismatch.
    const config_src =
        "```toml config\n" ++
        "[project]\n" ++
        "name = \"x\"\n" ++
        "```\n" ++
        "\n" ++
        "```json expected\n" ++
        "{\"project\":{\"name\":\"x\"}}\n" ++
        "```\n";
    const config = try extractor.extractSource(a, "doc.md", config_src);
    try expectEqual(@as(usize, 0), config.cases.len);
    try expectEqual(@as(usize, 1), config.invalid.len);
    try expect(hasInvalidMessage(config, "toml config block cannot take an expected-output block"));
    try expectEqual(dcase.CaseKind.config, config.invalid[0].case.kind);

    // `toml config_fail` still takes its expected diagnostic.
    const fail_src =
        "```toml config_fail\n" ++
        "[backend]\n" ++
        "default = \"zir\"\n" ++
        "```\n" ++
        "\n" ++
        "```text output contains\n" ++
        "backend\n" ++
        "```\n";
    const fail = try extractor.extractSource(a, "doc.md", fail_src);
    try expectEqual(@as(usize, 1), fail.cases.len);
    try expectEqual(@as(usize, 0), fail.invalid.len);

    const pair_src =
        "```zig before\n" ++
        "const a = 1;\n" ++
        "```\n" ++
        "\n" ++
        "```zig after\n" ++
        "const a = 2;\n" ++
        "```\n" ++
        "\n" ++
        "```text output\n" ++
        "x\n" ++
        "```\n";
    const pair = try extractor.extractSource(a, "doc.md", pair_src);
    try expectEqual(@as(usize, 0), pair.cases.len);
    try expect(hasInvalidMessage(pair, "mutation example cannot take an expected-output block"));
}

// --- diagnostics that name the actual problem --------------------------------

fn extractFrom(a: std.mem.Allocator, src: []const u8) !extractor.Extracted {
    const p = try parser.parse(a, "doc.md", src);
    return extractor.extract(a, "doc.md", p.blocks, p.diagnostics);
}

test "regression: identical cases that share a label are reported as duplicate labels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const case_a = "```zig test case:a\ntest \"t\" {}\n```\n\n";
    const labeled = try extractFrom(a, case_a ++ case_a);
    try expectEqual(@as(usize, 0), labeled.cases.len);
    try expect(hasInvalidMessage(labeled, "duplicate case label in one file"));
    // The advice for unlabeled duplicates was "add explicit case labels".
    try expect(!hasInvalidMessage(labeled, "unlabeled"));

    const plain = "```zig test\ntest \"t\" {}\n```\n\n";
    const unlabeled = try extractFrom(a, plain ++ plain);
    try expect(hasInvalidMessage(unlabeled, "duplicate unlabeled identical doctest cases"));
}

test "regression: an expectation for a rejected producer says the producer is invalid" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rejected = try extractFrom(a, "```bash cli case:a bogus\nzentinel version\n```\n\n```text output case:a\nx\n```\n");
    try expectEqual(@as(usize, 2), rejected.invalid.len);
    try expect(hasInvalidMessage(rejected, "the producer case with this block label is invalid"));
    try expect(!hasInvalidMessage(rejected, "does not match a preceding producer"));

    const unknown = try extractFrom(a, "```text output case:b\nx\n```\n");
    try expect(hasInvalidMessage(unknown, "block label does not match a preceding producer case"));
}
