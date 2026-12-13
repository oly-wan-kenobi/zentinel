const std = @import("std");
const zentinel = @import("zentinel");

const dreport = zentinel.doctest.report;

// A documentation file name, a diagnostic and a command may hold bytes that
// are not UTF-8. `std.json` writes such a `[]const u8` as an array of
// integers, which breaks the doctest report schema (`"type": "string"`), so
// the doctest report is serialized through the same UTF-8 pass as the
// mutation report (docs/REPORT_FORMAT.md, Text Encoding).
test "regression: a doctest report holding non-UTF-8 bytes serializes every string as UTF-8" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const argv = [_][]const u8{ "zentinel", "run", "--output", "caf\xe9.json" };
    const diagnostics = [_]dreport.Diagnostic{.{ .code = "ZNTL_DOCTEST_CASE_FAILED", .message = "bad byte \xff here" }};
    const refs = [_][]const u8{"docs/caf\xe9.md:3"};
    const cases = [_]dreport.Case{.{
        .id = "dt_x",
        .file = "docs/caf\xe9.md",
        .line_start = 3,
        .line_end = 5,
        .source_ref = "docs/caf\xe9.md:3",
        .block_refs = &refs,
        .kind = .cli,
        .status = .failed,
        .expectation = null,
        .command = .{ .original = "zentinel run --output caf\xe9.json", .argv = &argv, .cwd = "<workspace>" },
        .result = null,
        .diagnostics = &diagnostics,
    }};
    const report: dreport.Report = .{
        .run = .{
            .id = "doctest_run_x",
            .status = .failed,
            .@"error" = null,
            .zentinel_version = "0.1.0",
            .zig_version = "0.17.1",
            .command = "zentinel doctest",
            .project_root = "<project>",
            .started_at = "<timestamp>",
            .duration_ms = 0,
        },
        .summary = .{ .total = 1, .failed = 1 },
        .cases = &cases,
    };

    const json = try dreport.toJson(a, report);
    try std.testing.expect(std.unicode.utf8ValidateSlice(json));

    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    const case = parsed.object.get("cases").?.array.items[0].object;
    try std.testing.expectEqualStrings("docs/caf\u{FFFD}.md", case.get("file").?.string);
    try std.testing.expectEqualStrings("bad byte \u{FFFD} here", case.get("diagnostics").?.array.items[0].object.get("message").?.string);
    try std.testing.expectEqualStrings("caf\u{FFFD}.json", case.get("command").?.object.get("argv").?.array.items[3].string);
}

// The `doctest --mutate` report lists ordinary and mutation cases as a tagged
// union; the UTF-8 pass cleans the active payload and keeps the tag.
test "regression: the UTF-8 pass cleans strings inside a tagged union and keeps its tag" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const Entry = union(enum) {
        name: []const u8,
        pair: struct { left: []const u8, right: u32 },
        none: void,
    };
    const entries = [_]Entry{
        .{ .name = "caf\xe9" },
        .{ .pair = .{ .left = "x\xffy", .right = 7 } },
        .none,
        .{ .name = "plain" },
    };
    const cleaned = try zentinel.report.toValidUtf8(a, @as([]const Entry, &entries));
    try std.testing.expectEqual(@as(usize, 4), cleaned.len);
    try std.testing.expectEqualStrings("caf\u{FFFD}", cleaned[0].name);
    try std.testing.expectEqualStrings("x\u{FFFD}y", cleaned[1].pair.left);
    try std.testing.expectEqual(@as(u32, 7), cleaned[1].pair.right);
    try std.testing.expect(cleaned[2] == .none);
    try std.testing.expectEqualStrings("plain", cleaned[3].name);
    // The input is left as it was.
    try std.testing.expectEqualStrings("caf\xe9", entries[0].name);
}
