//! Every report zentinel writes is valid UTF-8 (docs/REPORT_FORMAT.md, Text
//! Encoding), whatever bytes the project hands it: a file name, source text, a
//! configured command or captured output that is not valid UTF-8 is written
//! with each invalid byte replaced by U+FFFD. `std.json.Stringify` writes a
//! non-UTF-8 `[]const u8` as an array of numbers, so a single such field made
//! the whole report schema-invalid.
//!
//! The fixtures below are poisoned by reflection: every string field, at any
//! depth, gets the same invalid suffix, so a field added to the report model
//! later is covered without editing this file.
const std = @import("std");
const zentinel = @import("zentinel");

const report = zentinel.report;
const report_jsonl = zentinel.report_jsonl;
const lm = zentinel.list_mutants_command;
const mutant_model = zentinel.mutant;

const expect = std.testing.expect;
const expectEqualStrings = std.testing.expectEqualStrings;

/// Appended to every string of a fixture: two bytes that are not UTF-8 between
/// valid text, and a valid multi-byte character that must survive unchanged.
const poison_suffix = " caf\xe9 \xff \xc3\xa9";
/// What `poison_suffix` must become in the output.
const clean_suffix = " caf\u{FFFD} \u{FFFD} \u{e9}";

/// A copy of `value` with `poison_suffix` appended to every string.
fn poison(a: std.mem.Allocator, value: anytype) std.mem.Allocator.Error!@TypeOf(value) {
    const T = @TypeOf(value);
    switch (@typeInfo(T)) {
        .optional => return if (value) |v| try poison(a, v) else null,
        .@"struct" => |info| {
            var out = value;
            inline for (info.field_names, info.field_attrs) |name, attrs| {
                if (attrs.@"comptime") continue;
                @field(out, name) = try poison(a, @field(value, name));
            }
            return out;
        },
        .pointer => |info| {
            if (info.child == u8) return a.print("{s}{s}", .{ value, poison_suffix });
            const out = try a.alloc(info.child, value.len);
            for (value, out) |v, *o| o.* = try poison(a, v);
            return out;
        },
        else => return value,
    }
}

/// Fail unless every string field of type `T` in the parsed JSON `v` is a JSON
/// string ending in `clean_suffix` -- not an array of numbers. A field the
/// serializer omitted (a null `mode_matrix`) is skipped.
fn expectCleanStrings(comptime T: type, v: std.json.Value, path: []const u8) !void {
    switch (@typeInfo(T)) {
        .optional => |info| if (v != .null) try expectCleanStrings(info.child, v, path),
        .@"struct" => |info| {
            if (v != .object) return fail(path, "an object");
            inline for (info.field_names, info.field_types) |name, field_type| {
                if (v.object.get(name)) |field| try expectCleanStrings(field_type, field, name);
            }
        },
        .pointer => |info| {
            if (info.child == u8) {
                if (v != .string) return fail(path, "a string");
                if (!std.mem.endsWith(u8, v.string, clean_suffix)) {
                    std.debug.print("{s}: \"{s}\" does not end in the U+FFFD-replaced suffix\n", .{ path, v.string });
                    return error.TestUnexpectedReplacement;
                }
            } else {
                if (v != .array) return fail(path, "an array");
                for (v.array.items) |item| try expectCleanStrings(info.child, item, path);
            }
        },
        else => {},
    }
}

fn fail(path: []const u8, want: []const u8) error{TestExpectedString} {
    std.debug.print("field {s} is not {s}\n", .{ path, want });
    return error.TestExpectedString;
}

fn expectUtf8(bytes: []const u8) !void {
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.TestOutputNotUtf8;
}

// --- Fixture: one of every nested shape, every slice non-empty ---------------

fn command(phase: report.Phase) report.CommandResult {
    return .{
        .command = .{ .original = "zig test src/a.zig", .argv = &.{ "zig", "test", "src/a.zig" }, .cwd = "<project>" },
        .phase = phase,
        .status = .failed,
        .exit_code = 1,
        .timed_out = false,
        .failure_kind = .test_failure,
        .duration_ms = 0,
        .evidence = .{ .stdout_excerpt = "out", .stderr_excerpt = "err", .failure_summary = "failed" },
        .skip_reason = "not run",
    };
}

const baseline_cmds = [_]report.CommandResult{command(.baseline)};
const mutant_cmds = [_]report.CommandResult{command(.mutant)};
const preflight_cmds = [_]report.CommandResult{command(.selection_preflight)};
const mode_results = [_]report.ModeResult{ .{ .mode = .Debug, .status = .killed }, .{ .mode = .ReleaseSafe, .status = .survived } };

const fixture_mutant = report.Mutant{
    .id = "m_0000000000000000000000000a",
    .display_id = 1,
    .backend = .ast,
    .backend_stability = .stable,
    .operator = "comparison_boundary",
    .operator_stability = .stable,
    .file = "src/a.zig",
    .span = .{ .byte_start = 1, .byte_end = 2, .line_start = 1, .column_start = 2, .line_end = 1, .column_end = 3 },
    .original = "<",
    .replacement = "<=",
    .diff = &.{ "- a < b", "+ a <= b" },
    .expected_compile = .compiles,
    .result = .{
        .status = .killed,
        .mode = .Debug,
        .commands = &mutant_cmds,
        .duration_ms = 0,
        .evidence = .{ .stdout_excerpt = "out", .stderr_excerpt = "err", .failure_summary = "failed" },
        .skip_reason = "reason",
        .mode_matrix = &mode_results,
    },
    .test_selection = .{
        .strategy = .same_file,
        .selected = &.{.{ .file = "src/a.zig", .name = "a test", .line = 3 }},
        .commands = &.{"zig test src/a.zig"},
        .preflight_commands = &preflight_cmds,
        .fallback_used = false,
    },
    .advisory = .{ .equivalent_risks = &.{"a risk"}, .ai = null },
};
const fixture_mutants = [_]report.Mutant{fixture_mutant};

const fixture_report = report.Report{
    .run = .{
        .id = "run_0000000000",
        .status = .internal_error,
        .@"error" = .{ .code = "ZNTL_INTERNAL_INVARIANT", .message = "message", .phase = .internal, .details = &.{"detail"} },
        .zentinel_version = "0.1.0",
        .zig_version = "0.17.1",
        .command = "zentinel run",
        .config_hash = "sha256:00",
        .project_root = "<project>",
        .started_at = "1970-01-01T00:00:00Z",
        .duration_ms = 0,
    },
    .baseline = .{ .status = .passed, .commands = &baseline_cmds },
    .summary = .{ .total = 1, .killed = 1 },
    .mutants = &fixture_mutants,
};

test "regression: every string in report.json is valid UTF-8, never an array of numbers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bytes = try report.toJson(a, try poison(a, fixture_report));
    try expectUtf8(bytes);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
    try expectCleanStrings(report.Report, parsed, "report");
}

test "regression: every string in the JSONL report is valid UTF-8, never an array of numbers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bytes = try report_jsonl.render(a, try poison(a, fixture_report));
    try expectUtf8(bytes);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, bytes, "\n"), '\n');
    const header = try std.json.parseFromSliceLeaky(std.json.Value, a, lines.next().?, .{});
    try expectCleanStrings(report.Report, header, "header");
    var mutant_lines: usize = 0;
    while (lines.next()) |line| : (mutant_lines += 1) {
        const m = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        try expectCleanStrings(report.Mutant, m, "mutant");
    }
    try std.testing.expectEqual(@as(usize, 1), mutant_lines);
}

test "regression: list-mutants --format json writes non-UTF-8 source text as U+FFFD, not numbers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const candidate = mutant_model.Mutant{
        .id = "m_0000000000000000000000000a",
        .backend = .ast,
        .backend_version = "ast-0.17.1",
        .backend_stability = .stable,
        .operator = "optional_orelse_unreachable",
        .operator_stability = .stable,
        .file = "src/a.zig",
        .span = .{ .byte_start = 1, .byte_end = 2, .line_start = 1, .column_start = 2, .line_end = 1, .column_end = 3 },
        .original = "\"x\"",
        .replacement = "unreachable",
        .expected_compile = .compiles,
        .equivalent_risks = &.{"a risk"},
    };
    const bytes = try lm.renderJson(a, &.{try poison(a, candidate)});
    try expectUtf8(bytes);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
    const mutants = parsed.object.get("mutants").?;
    try expect(mutants.array.items.len == 1);
    try expectCleanStrings(mutant_model.Mutant, mutants.array.items[0], "mutant");
}

test "valid UTF-8 is written unchanged and an invalid byte becomes exactly one U+FFFD" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try expectEqualStrings("caf\u{e9} \u{1F600}", try report.sanitizeUtf8(a, "caf\u{e9} \u{1F600}"));
    // A truncated sequence, a lone continuation byte, an overlong encoding and
    // an encoded surrogate: one U+FFFD per byte that is not part of a valid
    // sequence.
    try expectEqualStrings("a\u{FFFD}\u{FFFD}b", try report.sanitizeUtf8(a, "a\xe2\x82b"));
    try expectEqualStrings("\u{FFFD}x", try report.sanitizeUtf8(a, "\x80x"));
    try expectEqualStrings("\u{FFFD}\u{FFFD}", try report.sanitizeUtf8(a, "\xc0\xaf"));
    try expectEqualStrings("\u{FFFD}\u{FFFD}\u{FFFD}", try report.sanitizeUtf8(a, "\xed\xa0\x80"));
    try expectEqualStrings("end\u{FFFD}", try report.sanitizeUtf8(a, "end\xf0"));

    // A report without invalid bytes serializes exactly as before.
    const plain = try report.toJson(a, fixture_report);
    try expect(std.mem.find(u8, plain, "\u{FFFD}") == null);
    try expectEqualStrings(plain, try std.json.Stringify.valueAlloc(a, fixture_report, .{ .whitespace = .indent_2 }));
}
