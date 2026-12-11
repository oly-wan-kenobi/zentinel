//! Regression tests for strict Zig version parsing and the remediation text
//! every version failure carries.
const std = @import("std");
const zentinel = @import("zentinel");

const zig_version = zentinel.zig_version;

const expect = std.testing.expect;

// --- Zig version ------------------------------------------------------------------

test "a version component is plain digits with no leading zero" {
    try expect(zig_version.parseVersion("0.17.1") != null);
    try expect(zig_version.parseVersion("0.1_7.1") == null);
    try expect(zig_version.parseVersion("00.017.001") == null);
    try expect(zig_version.parseVersion("+0.17.1") == null);
    try expect(zig_version.parseVersion("0.17.01") == null);
    try expect(zig_version.classify(.{ .version = "0.1_7.1" }) != .supported);
    try expect(zig_version.classify(.{ .version = "00.017.001" }) != .supported);
    try expect(zig_version.classify(.{ .version = "0.17.1" }) == .supported);
}

test "every Zig version failure tells the user how to fix it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]zig_version.Discovery{
        .not_found,
        .{ .version = "0.15.1" },
        .{ .version = "garbage" },
    }) |discovery| {
        const line = try zig_version.fatalStatusLine(a, discovery);
        try expect(std.mem.find(u8, line, zig_version.remediation) != null);
        try expect(std.mem.findScalar(u8, std.mem.trimEnd(u8, line, "\n"), '\n') == null);
    }
}

test "a zig version that fails is reported as what happened, still as ZNTL_ZIG_NOT_FOUND" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { failure: zig_version.Failure, text: []const u8 };
    for ([_]Case{
        .{ .failure = .{ .timed_out = 5000 }, .text = "`zig version` timed out after 5000 ms; zentinel requires Zig " },
        .{ .failure = .{ .exited = .{ .code = 1 } }, .text = "`zig version` exited 1; zentinel requires Zig " },
        .{ .failure = .{ .exited = .{ .code = 2, .stderr = "error: shim\nmore\n" } }, .text = "`zig version` exited 2: error: shim; zentinel requires Zig " },
        .{ .failure = .{ .signaled = 9 }, .text = "`zig version` was terminated by signal 9; " },
        .{ .failure = .no_output, .text = "`zig version` printed no version; " },
        .{ .failure = .{ .output_too_large = 4096 }, .text = "`zig version` printed more than 4096 bytes; " },
        .{ .failure = .{ .start_failed = "AccessDenied" }, .text = "could not run `zig version`: AccessDenied; " },
    }) |case| {
        const discovery: zig_version.Discovery = .{ .failed = case.failure };
        try expect(zig_version.classify(discovery) == .failed);
        try expect(zig_version.supportedLabel(discovery) == null);
        try std.testing.expectEqual(@as(u8, 2), zig_version.failureExit(discovery));
        const line = (try zig_version.statusLine(a, discovery)).?;
        try expect(std.mem.startsWith(u8, line, "error[ZNTL_ZIG_NOT_FOUND]: "));
        try expect(std.mem.find(u8, line, case.text) != null);
        try expect(std.mem.find(u8, line, "not found") == null);
        try expect(std.mem.endsWith(u8, line, zig_version.remediation));
        try expect(std.mem.findScalar(u8, line, '\n') == null);
    }
}

test "zig version output is quoted as its first line with control bytes escaped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const junk = try zig_version.discoveryMessage(a, .{ .version = "\x1b[31mwarning\x1b[0m: shim\n0.17.1" });
    try std.testing.expectEqualStrings(
        "could not parse Zig version '\\x1b[31mwarning\\x1b[0m: shim' (first of 2 output lines); zentinel requires Zig 0.17.1; " ++ zig_version.remediation,
        junk,
    );
    // A pre-release suffix is free text too.
    const odd = try zig_version.discoveryMessage(a, .{ .version = "0.17.0-\x07\xff\xc2\x9b" });
    try expect(std.mem.startsWith(u8, odd, "unsupported Zig version 0.17.0-\\x07\\xff\\xc2\\x9b; "));
    // Printable UTF-8 is kept; a long line is cut.
    try std.testing.expectEqualStrings("café", try zig_version.displayLine(a, "café\nx"));
    const xs: [500]u8 = @splat('x');
    const long = try zig_version.displayLine(a, &xs);
    try std.testing.expectEqual(@as(usize, 203), long.len);
    try expect(std.mem.endsWith(u8, long, "..."));
}

test "the version command's zig line names the detected and the required version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("zig 0.17.1", try zig_version.versionLine(a, .{ .version = "0.17.1" }));
    try std.testing.expectEqualStrings("zig 0.17.0 (zentinel requires 0.17.1)", try zig_version.versionLine(a, .{ .version = "0.17.0" }));
    try std.testing.expectEqualStrings("zig unavailable (zentinel requires 0.17.1)", try zig_version.versionLine(a, .not_found));
    try std.testing.expectEqualStrings("zig unavailable (zentinel requires 0.17.1)", try zig_version.versionLine(a, .{ .failed = .{ .timed_out = 5000 } }));
    try std.testing.expectEqualStrings("zig unavailable (zentinel requires 0.17.1)", try zig_version.versionLine(a, .{ .version = "garbage" }));
}
