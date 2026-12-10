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
