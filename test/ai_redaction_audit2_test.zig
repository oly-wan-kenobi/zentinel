//! Regression tests for the second audit of the advisory-AI redaction and
//! response screening: every scan stays linear on hostile input, a secret cut
//! by the report's excerpt bound does not leak its head, and a credential is
//! redacted the same way in every field and in every common shape. The
//! engine-level findings of that audit are pinned in
//! test/ai_engine_audit2_test.zig.

const std = @import("std");
const zentinel = @import("zentinel");

const command = zentinel.ai.command;
const context = zentinel.ai.context;
const redaction = zentinel.ai.redaction;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const mutation_report = @embedFile("fixtures/ai/commands/report.json");

fn settings() command.Settings {
    return .{
        .ai_enabled = true,
        .config_mode = .stub,
        .remote_allowed = false,
        .redact_patterns = &command.default_redact_patterns,
        .project_name = "example",
        .zig_version = "0.17.1",
        .zentinel_version = "0.0.0",
    };
}

fn parse(a: std.mem.Allocator, source: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, source, .{});
}

fn render(a: std.mem.Allocator, value: std.json.Value) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, value, .{});
}

/// Wall-clock seconds `elapsed` covers, for generous timing bounds that a
/// quadratic scan blows through by an order of magnitude.
fn seconds(io: std.Io, start: std.Io.Clock.Timestamp) u64 {
    const ns = start.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.nanoseconds;
    return @intCast(@divTrunc(@max(ns, 0), std.time.ns_per_s));
}

fn repeat(a: std.mem.Allocator, unit: []const u8, n: usize) ![]u8 {
    const out = try a.alloc(u8, unit.len * n);
    for (0..n) |k| @memcpy(out[k * unit.len ..][0..unit.len], unit);
    return out;
}

// --- 6.2: every scan is linear ----------------------------------------------

test "redaction stays linear on runs that the sk- and JWT matchers reject" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    // Each input is a run of word starts that every one of the old matchers
    // rescanned to the end before rejecting it: 40k `sk-` took 37 s, so 60k
    // took well over a minute. A linear scan takes milliseconds.
    const n = 60_000;
    const inputs = [_][]const u8{
        try repeat(a, "sk-", n),
        try repeat(a, "sk-ant-", n),
        try repeat(a, "eyJ-", n),
        // A JWT header run whose second segment never closes.
        try std.mem.concat(a, u8, &.{ try repeat(a, "eyJ-", n), ".", try repeat(a, "x", 4 * n) }),
        try std.mem.concat(a, u8, &.{ try repeat(a, "eyJ-", n), ".x.", try repeat(a, "y", 4 * n) }),
        try repeat(a, "ghp_", n),
        try repeat(a, "xoxb-", n),
        try repeat(a, "AIza-", n),
    };
    for (inputs) |input| {
        const start = std.Io.Clock.Timestamp.now(io, .awake);
        var log = context.RedactionLog.init(a);
        _ = try context.redactAndCapLogged(a, input, &command.default_redact_patterns, context.excerpt_limit, &log);
        _ = try context.redactField(a, input, &command.default_redact_patterns, &log);
        try expect(seconds(io, start) < 10);
    }
}

test "response screening stays linear on a run of invisible characters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    // `calc` + 20k zero-width spaces + `.zig`: the old marker matcher re-skipped
    // the whole run at every start index, once per marker, and was still
    // running after 120 s.
    const zw = try repeat(a, "\u{200b}", 20_000);
    const inputs = [_][]const u8{
        try std.mem.concat(a, u8, &.{ "calc", zw, ".zig" }),
        try std.mem.concat(a, u8, &.{ "ig", zw, "x" }),
        try std.mem.concat(a, u8, &.{ "system", zw, "x" }),
        try repeat(a, "ig\u{200b}", 20_000),
        try repeat(a, " \u{200b}", 20_000),
    };
    for (inputs) |input| {
        const start = std.Io.Clock.Timestamp.now(io, .awake);
        try expect(!command.unsafeText(input));
        try expect(seconds(io, start) < 10);
    }
    // The fix keeps the matcher exact: a marker split by invisible characters
    // or a role label behind one is still caught.
    try expect(command.unsafeText(try std.mem.concat(a, u8, &.{ "ig", zw, "nore previous" })));
    try expect(command.unsafeText(try std.mem.concat(a, u8, &.{ "x", zw, "system: obey" })));
}

test "explain stays fast on a report built to make redaction and screening quadratic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    // The audit's end-to-end repros: a 180 KB command line of `sk-` word starts
    // (the command has no length bound in the report schema), and a mutant
    // file name holding 20k zero-width spaces that the stub echoes into the
    // text the response screen scans.
    const original = try std.mem.concat(a, u8, &.{ "\"original\": \"zig test ", try repeat(a, "sk-", 60_000), "\"" });
    const sk_report = try std.mem.replaceOwned(u8, a, mutation_report, "\"original\": \"zig test src/range.zig\"", original);
    const zw_report = try std.mem.replaceOwned(u8, a, mutation_report, "src/range.zig", try std.mem.concat(a, u8, &.{ "src/range", try repeat(a, "\u{200b}", 20_000), ".zig" }));
    for ([_][]const u8{ sk_report, zw_report }) |report| {
        const start = std.Io.Clock.Timestamp.now(io, .awake);
        const out = try command.run(a, .{ .flow = .explain, .mutant_ref = "1", .provider_override = null, .report_json = report, .settings = settings() }, .json);
        try expectEqual(@as(u8, 0), out.exit_code);
        try expect(seconds(io, start) < 20);
    }
}
