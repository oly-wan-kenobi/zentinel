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
