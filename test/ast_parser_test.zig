const std = @import("std");
const zentinel = @import("zentinel");
const source_map = zentinel.source_map;
const ast_backend = zentinel.ast_backend;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const valid_src = @embedFile("fixtures/ast_parser/valid.zig");
// Stored as `.zig.txt` so `zig fmt` does not try to parse the deliberately
// invalid source; it is embedded as bytes and parsed under a representative name.
const invalid_src = @embedFile("fixtures/ast_parser/invalid.zig.txt");

test "source map round-trips byte offsets to 1-based line/column" {
    const src = "fn a() void {}\nconst x = 1;\n";
    const at0 = source_map.locate(src, 0).?;
    try expectEqual(@as(u32, 1), at0.line);
    try expectEqual(@as(u32, 1), at0.column);

    // Index 15 is the first character of line 2 (after the first newline at 14).
    const at15 = source_map.locate(src, 15).?;
    try expectEqual(@as(u32, 2), at15.line);
    try expectEqual(@as(u32, 1), at15.column);

    // Byte -> position -> byte round-trips for every offset including EOF.
    var i: usize = 0;
    while (i <= src.len) : (i += 1) {
        const pos = source_map.locate(src, i).?;
        try expectEqual(i, source_map.byteOf(src, pos).?);
    }
}

test "source map rejects out-of-range offsets and positions (F-008 guardrail)" {
    const src = "abc";
    try expect(source_map.locate(src, 3) != null); // EOF position is valid
    try expect(source_map.locate(src, 4) == null); // beyond end
    try expect(source_map.byteOf(src, .{ .line = 1, .column = 0 }) == null); // column is 1-based
    try expect(source_map.byteOf(src, .{ .line = 5, .column = 1 }) == null); // line beyond source
    try expect(source_map.byteOf(src, .{ .line = 1, .column = 9 }) == null); // column beyond line
}

test "LineIndex.locate is byte-for-byte equivalent to locate over every offset" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const samples = [_][]const u8{ valid_src, "", "\n", "no newline", "a\nbb\nccc\n", "\n\n\nx", "trailing\n", "\r\nwin\r\n" };
    for (samples) |src| {
        const li = try source_map.LineIndex.init(a, src);
        var i: usize = 0;
        while (i <= src.len) : (i += 1) {
            const want = source_map.locate(src, i).?;
            const got = li.locate(i).?;
            try expectEqual(want.line, got.line);
            try expectEqual(want.column, got.column);
        }
        // Out-of-range parity with the scalar locate.
        try expect(li.locate(src.len + 1) == null);
    }
}

test "parses valid Zig with no diagnostics and a non-empty node set" {
    var parsed = try ast_backend.parse(std.testing.allocator, "test/fixtures/ast_parser/valid.zig", valid_src);
    defer parsed.deinit();
    try expect(parsed.ok());
    try expectEqual(@as(usize, 0), parsed.diagnostics().len);
    try expect(parsed.nodeCount() > 0);
}

test "reports parse diagnostics with file and location on invalid Zig (F-007)" {
    var parsed = try ast_backend.parse(std.testing.allocator, "broken.zig", invalid_src);
    defer parsed.deinit();
    try expect(!parsed.ok());
    const diags = parsed.diagnostics();
    try expect(diags.len > 0);
    try expectEqualStrings("broken.zig", diags[0].file);
    try expect(diags[0].line >= 1);
    try expect(diags[0].column >= 1);
    try expect(diags[0].message.len > 0);
    try expect(diags[0].byte_offset <= invalid_src.len);
}

// `Ast.errorOffset` is an offset WITHIN the error's token, not into the file.
// Treating it as a file offset put every parse diagnostic at 1:1, which the
// `>= 1` assertions above could not notice.
test "regression: a parse diagnostic points at the offending token, not at 1:1" {
    const src = "pub fn f() void {\n    const x = ;\n}\n";
    var parsed = try ast_backend.parse(std.testing.allocator, "bad.zig", src);
    defer parsed.deinit();
    const diags = parsed.diagnostics();
    try expectEqual(@as(usize, 1), diags.len);
    try expectEqualStrings("expected_expr", diags[0].message);
    // The `;` where an expression was expected: line 2, column 15.
    try expectEqual(@as(u32, 2), diags[0].line);
    try expectEqual(@as(u32, 15), diags[0].column);
    try expectEqual(@as(u32, @intCast(std.mem.findScalar(u8, src, ';').?)), diags[0].byte_offset);
}

test "traversal order is deterministic for the same source" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var first = try ast_backend.parse(std.testing.allocator, "f.zig", valid_src);
    defer first.deinit();
    var second = try ast_backend.parse(std.testing.allocator, "f.zig", valid_src);
    defer second.deinit();

    const sig1 = try first.traversalSignature(a);
    const sig2 = try second.traversalSignature(a);
    try expectEqualStrings(sig1, sig2);
    try expect(sig1.len > 0);
}

fn nestedSource(a: std.mem.Allocator, open: []const u8, close: []const u8, depth: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "pub fn f(a: i32, b: i32) i32 {\n    return ");
    for (0..depth) |_| try out.appendSlice(a, open);
    try out.appendSlice(a, "a + b");
    for (0..depth) |_| try out.appendSlice(a, close);
    try out.appendSlice(a, ";\n}\n");
    return out.toOwnedSlice(a);
}

// `std.zig.Ast.parse` recurses once per nesting level, so a file with a few
// thousand nested parentheses overflowed the stack and `run` / `list-mutants`
// died with a segmentation fault instead of a diagnostic. Before the guard this
// test crashes the test runner.
test "regression: absurdly deep nesting is a parse diagnostic, not a stack overflow" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const deep = try nestedSource(a, "(", ")", 100_000);
    var parsed = try ast_backend.parse(a, "src/deep.zig", deep);
    defer parsed.deinit();
    try expect(!parsed.ok());
    const diags = parsed.diagnostics();
    try expectEqual(@as(usize, 1), diags.len);
    try expectEqualStrings("nesting_too_deep", diags[0].message);
    try expectEqualStrings("src/deep.zig", diags[0].file);
    // The first bracket past the limit: line 2, after `    return ` and
    // `max_nesting_depth` opening parentheses (the function body's `{` is level 1).
    try expectEqual(@as(u32, 2), diags[0].line);
    try expectEqual(@as(u32, 12 + ast_backend.max_nesting_depth - 1), diags[0].column);

    // Square brackets and braces nest the same way.
    for ([_][2][]const u8{ .{ "[", "]" }, .{ "{", "}" } }) |pair| {
        var p = try ast_backend.parse(a, "src/deep.zig", try nestedSource(a, pair[0], pair[1], 50_000));
        defer p.deinit();
        try expect(!p.ok());
        try expectEqualStrings("nesting_too_deep", p.diagnostics()[0].message);
    }
}

test "nesting up to the limit parses normally, and brackets in strings and comments do not count" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The function body's `{` is one level; the rest of the budget is parentheses.
    const at_limit = try nestedSource(a, "(", ")", ast_backend.max_nesting_depth - 1);
    var parsed = try ast_backend.parse(a, "src/ok.zig", at_limit);
    defer parsed.deinit();
    try expect(parsed.ok());

    const over = try nestedSource(a, "(", ")", ast_backend.max_nesting_depth);
    var rejected = try ast_backend.parse(a, "src/over.zig", over);
    defer rejected.deinit();
    try expect(!rejected.ok());

    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "// ");
    for (0..1000) |_| try text.append(a, '(');
    try text.appendSlice(a, "\npub const s = \"");
    for (0..1000) |_| try text.append(a, '{');
    try text.appendSlice(a, "\";\n");
    var quoted = try ast_backend.parse(a, "src/text.zig", text.items);
    defer quoted.deinit();
    try expect(quoted.ok());
}

/// `return <head> <op> <head> <op> ... <head>;` with `n` operands inside a
/// function, plus an `orelse` fallback so `all_stable` has a candidate for the
/// AstGen filter to lower.
fn chainSource(a: std.mem.Allocator, op: []const u8, n: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "pub fn f(y: ?u8, z: u8, a: u32) u32 {\n    const q = y orelse z;\n    _ = q;\n    return a");
    for (1..n) |_| {
        try out.appendSlice(a, op);
        try out.append(a, 'a');
    }
    try out.appendSlice(a, ";\n}\n");
    return out.toOwnedSlice(a);
}

fn elseIfSource(a: std.mem.Allocator, n: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "pub fn f(x: u32) u32 {\n    return ");
    for (0..n) |i| try out.print(a, "if (x == {d}) {d} else ", .{ i, i });
    try out.appendSlice(a, "0;\n}\n");
    return out.toOwnedSlice(a);
}

// The parser, AstRlAnnotate and AstGen recurse once per level of an operator
// chain, so `return a + a + ... + a` with a few thousand terms (which
// `zig ast-check` accepts) overflowed the stack: `list-mutants` and `run` died
// with a segmentation fault, and a Debug build already did at 1,500 terms (in
// the parser on a 5,000-branch `else if`). Before the fix this test crashes the
// test runner.
test "regression: a long operator chain or else-if chain is parsed and lowered, not a segfault" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const chain = try chainSource(a, " + ", 8_000);
    var parsed = try ast_backend.parse(a, "src/chain.zig", chain);
    defer parsed.deinit();
    try expect(parsed.ok());
    // AstGen over the same file (the filter's check) runs on the large stack.
    try expect(try zentinel.astgen_filter.sourcePasses(a, chain));

    const elif = try elseIfSource(a, 6_000);
    var parsed_elif = try ast_backend.parse(a, "src/elif.zig", elif);
    defer parsed_elif.deinit();
    try expect(parsed_elif.ok());
    try expect(try zentinel.astgen_filter.sourcePasses(a, elif));

    // The whole generator, filter included, over every stable operator.
    var diag: zentinel.config.Diagnostic = .{};
    const cfg = try zentinel.config.load(a,
        \\[project]
        \\name = "deep"
        \\[mutators]
        \\enabled = ["all_stable"]
        \\[test]
        \\commands = ["zig build test"]
        \\
    , &diag);
    const files = [_]zentinel.list_mutants_command.FileSource{
        .{ .path = "src/chain.zig", .source = chain },
        .{ .path = "src/elif.zig", .source = elif },
    };
    const listed = try zentinel.list_mutants_command.generate(a, cfg, &files, null);
    try expect(listed.len > 8_000);
}

test "a chain deeper than the expression limit is refused with a located diagnostic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_][]const u8{ " + ", " and ", " orelse " }) |op| {
        const deep = try chainSource(a, op, ast_backend.max_expression_depth + 10);
        var parsed = try ast_backend.parse(a, "src/deep.zig", deep);
        defer parsed.deinit();
        try expect(!parsed.ok());
        const diags = parsed.diagnostics();
        try expectEqual(@as(usize, 1), diags.len);
        try expectEqualStrings("expression_too_deep", diags[0].message);
        // The statement holding the chain: `    return a + ...` on line 4.
        try expectEqual(@as(u32, 4), diags[0].line);
        try expectEqual(@as(u32, 5), diags[0].column);
    }

    // Prefix operators nest the same way.
    var bangs: std.ArrayList(u8) = .empty;
    try bangs.appendSlice(a, "pub fn f(b: bool) bool {\n    return ");
    for (0..ast_backend.max_expression_depth + 10) |_| try bangs.append(a, '!');
    try bangs.appendSlice(a, "b;\n}\n");
    var parsed = try ast_backend.parse(a, "src/bang.zig", bangs.items);
    defer parsed.deinit();
    try expectEqualStrings("expression_too_deep", parsed.diagnostics()[0].message);
}

test "the expression bound counts nesting, not length: a huge table and many statements parse" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 200,000 table elements and 50,000 statements: siblings, not nesting.
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(a, "pub const table = [_]u32{\n");
    for (0..200_000) |i| try src.print(a, "    {d} | 1,\n", .{i});
    try src.appendSlice(a, "};\npub fn f(x: u32) u32 {\n    var y = x;\n");
    for (0..50_000) |_| try src.appendSlice(a, "    y = y + 1;\n");
    try src.appendSlice(a, "    return y;\n}\n");
    const bound = ast_backend.depthBound(try a.dupeSentinel(u8, src.items, 0));
    try expect(bound < 16);
    var parsed = try ast_backend.parse(a, "src/table.zig", src.items);
    defer parsed.deinit();
    try expect(parsed.ok());

    // A capture's comma does not end the element: nested `for` loops with
    // two captures each still count one level per loop.
    var loops: std.ArrayList(u8) = .empty;
    try loops.appendSlice(a, "pub fn f(s: []const u8) void {\n    ");
    for (0..1000) |_| try loops.appendSlice(a, "for (s, 0..) |c, i| ");
    try loops.appendSlice(a, "{ _ = c; _ = i; }\n}\n");
    try expect(ast_backend.depthBound(try a.dupeSentinel(u8, loops.items, 0)) >= 1000);
}

test "regression: a file of many functions is not counted as one deep expression" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Functions, tests and brace-ended statements follow each other without a
    // separator. Their depths used to add up: 12,000 small functions were
    // refused as `expression_too_deep`.
    var src: std.ArrayList(u8) = .empty;
    for (0..12_000) |i| try src.print(a, "pub fn f{d}(a: u32) bool {{\n    return a < 1;\n}}\n", .{i});
    for (0..4_000) |i| try src.print(a, "/// Doc.\nconst S{d} = struct {{ x: u32 }};\ntest \"t{d}\" {{}}\ncomptime {{}}\n", .{ i, i });
    try src.appendSlice(a, "fn g(x: u32) void {\n");
    for (0..12_000) |_| try src.appendSlice(a, "    if (x > 1) {} else {}\n    while (x > 1) {}\n    {}\n    _ = x;\n");
    try src.appendSlice(a, "}\n");
    try expect(ast_backend.depthBound(try a.dupeSentinel(u8, src.items, 0)) < 32);
    var parsed = try ast_backend.parse(a, "src/many.zig", src.items);
    defer parsed.deinit();
    try expect(parsed.ok());
}

test "a brace that the expression continues after does not hide the depth" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Every link holds a brace, and the next one continues it: an `else if`
    // chain, operators over initializers, error set unions, `catch` blocks.
    const Chain = struct { head: []const u8, link: []const u8, tail: []const u8 };
    for ([_]Chain{
        .{ .head = "fn f(x: u32) void {\n    if (x == 0) {}", .link = " else if (x == 1) {}", .tail = "\n}\n" },
        .{ .head = "const a = T{}", .link = " ++ T{}", .tail = ";\n" },
        .{ .head = "const E = error{A}", .link = " || error{B}", .tail = ";\n" },
        .{ .head = "const a = x", .link = " catch b: {} catch y", .tail = ";\n" },
        .{ .head = "const a = T{}", .link = ".b", .tail = ";\n" },
    }) |chain| {
        var src: std.ArrayList(u8) = .empty;
        try src.appendSlice(a, chain.head);
        for (0..1_000) |_| try src.appendSlice(a, chain.link);
        try src.appendSlice(a, chain.tail);
        try expect(ast_backend.depthBound(try a.dupeSentinel(u8, src.items, 0)) >= 1_000);
    }
}
