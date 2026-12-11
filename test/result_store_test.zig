//! Unit tests for the disk-backed result store (src/result_store.zig), the CLI
//! adapter that makes M1 cross-run result reuse real: round-trip get/put, a miss
//! on an absent key, lazy directory creation, reuse through the erased
//! `run_command.ResultStore` interface, and the best-effort LRU entry-count bound.
//! Real filesystem I/O via std.testing.tmpDir + std.testing.io.
const std = @import("std");
const zentinel = @import("zentinel");

const rstore = zentinel.result_store;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn countFiles(io: std.Io, dir: std.Io.Dir, sub: []const u8) usize {
    var d = dir.openDir(io, sub, .{ .iterate = true }) catch return 0;
    defer d.close(io);
    var n: usize = 0;
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind == .file) n += 1;
    }
    return n;
}

test "result store: put then get round-trips; absent key misses; dir is lazy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    var s = rstore.DiskResultStore{ .io = io, .root_dir = tmp.dir, .dir_path = "results", .gpa = a };

    // Absent key (and absent dir) is a miss, not an error, and creates nothing.
    try expect(s.get("missing") == null);
    try expectEqual(@as(usize, 0), countFiles(io, tmp.dir, "results"));

    const payload = "{\"status\":\"killed\"}";
    s.put("abc123", payload);
    const got = s.get("abc123") orelse return error.ExpectedHit;
    try expectEqualStrings(payload, got);

    // A different key is still a miss.
    try expect(s.get("def456") == null);
}

test "result store: reuse through the erased ResultStore interface" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    var s = rstore.DiskResultStore{ .io = io, .root_dir = tmp.dir, .dir_path = "results", .gpa = a };
    const iface = s.store();

    try expect(iface.get("k") == null);
    iface.put("k", "payload-bytes");
    const got = iface.get("k") orelse return error.ExpectedHit;
    try expectEqualStrings("payload-bytes", got);
}

test "result store: prune bounds the entry count and is a no-op under the cap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    var s = rstore.DiskResultStore{ .io = io, .root_dir = tmp.dir, .dir_path = "results", .gpa = a };

    var i: usize = 0;
    while (i < 5) : (i += 1) {
        var kb: [16]u8 = undefined;
        const key = std.mem.print(&kb, "k{d}", .{i}) catch unreachable;
        s.put(key, "x");
    }
    try expectEqual(@as(usize, 5), countFiles(io, tmp.dir, "results"));

    // A cap at or above the count leaves every entry in place.
    rstore.prune(io, tmp.dir, "results", a, 10);
    try expectEqual(@as(usize, 5), countFiles(io, tmp.dir, "results"));

    // A cap below the count deletes down to exactly the cap.
    rstore.prune(io, tmp.dir, "results", a, 2);
    try expectEqual(@as(usize, 2), countFiles(io, tmp.dir, "results"));
}

test "result store: prune on a missing directory is a harmless no-op" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    rstore.prune(std.testing.io, tmp.dir, "does_not_exist", a, 4);
}

test "result store: a large entry above the legacy 1 MiB read cap round-trips" {
    // Regression: the read side previously used a fixed 1 MiB limit, so an entry
    // larger than 1 MiB (a mutant with many command invocations) silently missed
    // on every subsequent run. The store now sizes the read from the file's stat
    // (up to a 16 MiB cap), so a >1 MiB entry round-trips.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    var s = rstore.DiskResultStore{ .io = io, .root_dir = tmp.dir, .dir_path = "results", .gpa = a };

    const big_size: usize = (1 << 20) + 4096; // just over the old 1 MiB cap
    const payload = try a.alloc(u8, big_size);
    @memset(payload, 'x');
    s.put("bigkey", payload);
    const got = s.get("bigkey") orelse return error.ExpectedHit;
    try expectEqual(big_size, got.len);
    try expectEqualStrings(payload, got);
}

test "result store: remove deletes an entry, so a later get misses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    var s = rstore.DiskResultStore{ .io = io, .root_dir = tmp.dir, .dir_path = "results", .gpa = a };
    const store = s.store();
    store.put("k1", "{}");
    store.put("k2", "{}");
    store.remove("k1");
    try expect(store.get("k1") == null);
    try expect(store.get("k2") != null);
    // Removing an absent entry is not an error.
    store.remove("k1");
    try expectEqual(@as(usize, 1), countFiles(io, tmp.dir, "results"));
}

fn setAge(io: std.Io, dir: std.Io.Dir, path: []const u8, seconds: i96) !void {
    try zentinel.result_store.setModifiedTime(io, dir, path, .{ .new = .{ .nanoseconds = seconds * std.time.ns_per_s } });
}

fn exists(io: std.Io, dir: std.Io.Dir, path: []const u8) bool {
    dir.access(io, path, .{}) catch return false;
    return true;
}

// Prune evicts the oldest entries by modification time, but a hit only read
// the entry: an entry served on every run kept its first write time and was
// evicted ahead of entries nobody used.
test "regression: a served entry counts as recently used when the store is pruned" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    var earlier = rstore.DiskResultStore{ .io = io, .root_dir = tmp.dir, .dir_path = "results", .gpa = a };
    earlier.put("served", "x");
    earlier.put("unused", "x");
    try setAge(io, tmp.dir, "results/served.json", 1000);
    try setAge(io, tmp.dir, "results/unused.json", 2000);

    var later = rstore.DiskResultStore{ .io = io, .root_dir = tmp.dir, .dir_path = "results", .gpa = a };
    try expect(later.get("served") != null);
    rstore.prune(io, tmp.dir, "results", a, 1);
    try expect(exists(io, tmp.dir, "results/served.json"));
    try expect(!exists(io, tmp.dir, "results/unused.json"));
}

// A project with more mutants than the cap lost, on every run, entries that
// run had just served or written, and stayed partly cold forever.
test "regression: prune keeps every entry the current run read or wrote, beyond the cap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;

    var earlier = rstore.DiskResultStore{ .io = io, .root_dir = tmp.dir, .dir_path = "results", .gpa = a };
    for ([_][]const u8{ "old0", "old1", "old2", "hit0", "hit1", "hit2" }) |key| earlier.put(key, "x");

    var current = rstore.DiskResultStore{ .io = io, .root_dir = tmp.dir, .dir_path = "results", .gpa = a };
    for ([_][]const u8{ "hit0", "hit1", "hit2" }) |key| try expect(current.get(key) != null);
    current.put("new0", "x");
    current.prune(a, 2);

    // This run's four entries stay, and two of the others: the cap.
    for ([_][]const u8{ "hit0", "hit1", "hit2", "new0" }) |key| {
        try expect(exists(io, tmp.dir, try std.fmt.allocPrint(a, "results/{s}.json", .{key})));
    }
    try expectEqual(@as(usize, 6), countFiles(io, tmp.dir, "results"));
}
