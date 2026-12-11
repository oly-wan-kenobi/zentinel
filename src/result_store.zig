//! Adapter-side disk-backed result store enabling cross-run result reuse
//! (`run_command.ResultStore`). This is CLI-layer infrastructure -- the
//! deterministic core never touches the filesystem; it only consults the injected
//! store interface (I-022). Kept in its own module so the disk logic is unit
//! testable without spawning the binary.
//!
//! Content-addressed: each entry is `<dir_path>/<key>.json`, where `key` is the
//! 64-char lowercase SHA-256 hex from `cache.computeKey` (filename-safe). Reads
//! and writes are best-effort and never fail a run -- any I/O error is swallowed
//! (a read error => cache miss; a write error => not persisted). The core calls
//! `get`/`put` only from its serial read/write phases (never a worker thread), so
//! the store needs no synchronization.

const std = @import("std");
const run_command = @import("run_command.zig");

/// Hard upper bound on a single entry's size. Bounds memory when serving a hit
/// and prevents persisting an entry that could never be read back within the
/// bound. 16 MiB comfortably covers a mutant carrying many command invocations
/// (each bounded to a few KB of evidence) while keeping a single `get` allocation
/// sane. The previous fixed 1 MiB read limit silently missed large entries
/// (>~60 commands), making the cache look permanently cold for big runs.
const max_entry_bytes: usize = 16 << 20;

/// Number of entries `prune` keeps besides those the current run read or wrote:
/// it deletes the least recently used of the others beyond this count. Each
/// entry is a small JSON verdict, so a few thousand bounds the namespace to a
/// few MB, and a project with more mutants than this keeps all of its own
/// (docs/PERFORMANCE_STRATEGY.md).
pub const max_entries: usize = 4096;

pub const DiskResultStore = struct {
    io: std.Io,
    root_dir: std.Io.Dir,
    /// Project-relative directory holding entry files, e.g. `<cache.directory>/results`.
    dir_path: []const u8,
    /// Allocator backing the bytes returned by `get`; must outlive the read.
    gpa: std.mem.Allocator,
    made_dir: bool = false,
    /// Hold every `put` in memory until `commit` (or drop them with
    /// `discard`), for a run whose inputs can only be confirmed unchanged at
    /// its end (`project.workspace_siblings`, which workspaces read live).
    defer_writes: bool = false,
    pending: std.ArrayList(Pending) = .empty,
    /// Every key this run read an entry for or stored one under: `prune`
    /// never deletes these, whatever the entry count.
    used: std.StringHashMapUnmanaged(void) = .empty,

    const Pending = struct { key: []const u8, bytes: []const u8 };

    /// Erase into the core's injected store interface.
    pub fn store(self: *DiskResultStore) run_command.ResultStore {
        return .{ .ctx = self, .getFn = getTrampoline, .putFn = putTrampoline, .removeFn = removeTrampoline };
    }

    fn entryPath(self: *DiskResultStore, buf: []u8, key: []const u8) ?[]const u8 {
        return std.mem.print(buf, "{s}/{s}.json", .{ self.dir_path, key }) catch null;
    }

    pub fn get(self: *DiskResultStore, key: []const u8) ?[]const u8 {
        var buf: [512]u8 = undefined;
        const path = self.entryPath(&buf, key) orelse return null;
        // Stat first so a read uses a limit matching the actual file size (a
        // fixed 1 MiB limit silently missed larger entries), and so we can bound
        // memory by refusing oversized entries instead of failing the read.
        // `readFileAlloc` returns StreamTooLong when the limit is reached, so the
        // limit must be one past the byte count to read the file in full.
        const st = self.root_dir.statFile(self.io, path, .{}) catch return null;
        if (st.size == 0 or st.size > max_entry_bytes) return null;
        const limit = std.Io.Limit.limited(@intCast(st.size + 1));
        const bytes = self.root_dir.readFileAlloc(self.io, path, self.gpa, limit) catch return null;
        // A read is a use: `prune` evicts by modification time, so an entry
        // served on every run must look recent, or it is evicted while unused
        // ones stay. Best effort.
        setModifiedTime(self.io, self.root_dir, path, .now) catch {};
        self.markUsed(key);
        return bytes;
    }

    fn markUsed(self: *DiskResultStore, key: []const u8) void {
        if (self.used.contains(key)) return;
        const owned = self.gpa.dupe(u8, key) catch return;
        self.used.put(self.gpa, owned, {}) catch {};
    }

    /// `prune` this store's directory, keeping every entry this run used.
    pub fn prune(self: *DiskResultStore, scratch: std.mem.Allocator, max: usize) void {
        pruneKeeping(self.io, self.root_dir, self.dir_path, scratch, max, &self.used);
    }

    pub fn put(self: *DiskResultStore, key: []const u8, bytes: []const u8) void {
        // Never persist an entry that exceeds the size cap: it could never be
        // served by `get` (which refuses oversized entries), so writing it would
        // only waste disk and give a false impression of cache warmth.
        if (bytes.len > max_entry_bytes) return;
        if (self.defer_writes) {
            const owned_key = self.gpa.dupe(u8, key) catch return;
            const owned_bytes = self.gpa.dupe(u8, bytes) catch return;
            self.pending.append(self.gpa, .{ .key = owned_key, .bytes = owned_bytes }) catch return;
            return;
        }
        self.write(key, bytes);
    }

    /// Delete the entry under `key` (an entry the core found invalid).
    pub fn remove(self: *DiskResultStore, key: []const u8) void {
        var buf: [512]u8 = undefined;
        const path = self.entryPath(&buf, key) orelse return;
        self.root_dir.deleteFile(self.io, path) catch {};
    }

    /// Write every deferred entry (see `defer_writes`).
    pub fn commit(self: *DiskResultStore) void {
        self.defer_writes = false;
        for (self.pending.items) |entry| self.write(entry.key, entry.bytes);
        self.pending.clearRetainingCapacity();
    }

    /// Drop every deferred entry unwritten (see `defer_writes`).
    pub fn discard(self: *DiskResultStore) void {
        self.defer_writes = false;
        self.pending.clearRetainingCapacity();
    }

    fn write(self: *DiskResultStore, key: []const u8, bytes: []const u8) void {
        self.markUsed(key);
        // Create the results dir lazily on first write so an all-hit run (or one
        // that produces no cacheable verdict) touches no filesystem state.
        if (!self.made_dir) {
            self.root_dir.createDirPath(self.io, self.dir_path) catch return;
            self.made_dir = true;
        }
        var path_buf: [512]u8 = undefined;
        var tmp_buf: [512]u8 = undefined;
        const path = self.entryPath(&path_buf, key) orelse return;
        // Write to a process-unique temp file then atomically rename over the
        // target. The plain `writeFile` used previously was non-atomic: two
        // concurrent `zentinel run` invocations sharing a cache directory (common
        // in CI) could interleave partial writes on the same key file and leave a
        // corrupt entry. Rename is atomic on POSIX/Windows, so a reader always
        // sees either the previous complete entry or the new one, never a mix.
        // `tmp_buf` is distinct from `path_buf` so formatting does not alias.
        const tmp = std.mem.print(&tmp_buf, "{s}.{x}.tmp", .{ path, std.Thread.getCurrentId() }) catch return;
        self.root_dir.writeFile(self.io, .{ .sub_path = tmp, .data = bytes }) catch return;
        self.root_dir.rename(tmp, self.root_dir, path, self.io) catch {
            self.root_dir.deleteFile(self.io, tmp) catch {};
        };
    }

    fn getTrampoline(ctx: *anyopaque, key: []const u8) ?[]const u8 {
        const self: *DiskResultStore = @ptrCast(@alignCast(ctx));
        return self.get(key);
    }

    fn putTrampoline(ctx: *anyopaque, key: []const u8, bytes: []const u8) void {
        const self: *DiskResultStore = @ptrCast(@alignCast(ctx));
        self.put(key, bytes);
    }

    fn removeTrampoline(ctx: *anyopaque, key: []const u8) void {
        const self: *DiskResultStore = @ptrCast(@alignCast(ctx));
        self.remove(key);
    }
};

/// Best-effort LRU bound on the disk store: when entries exceed `max`, delete the
/// oldest (by mtime) back down to `max`. Run once per invocation, AFTER the run
/// has persisted this run's entries. Fully catch-ignored: a prune failure must
/// never affect the run. `gpa` is a scratch allocator for the listing (caller
/// owns its lifetime / reset).
/// Set the modification time of the file at `path`. Through an open handle:
/// `Dir.setTimestamps` panics on Windows in Zig 0.17.1 ("TODO implement
/// dirSetTimestamps windows"), while `File.setTimestamps` is implemented on
/// every platform zentinel supports.
pub fn setModifiedTime(io: std.Io, dir: std.Io.Dir, path: []const u8, time: std.Io.File.SetTimestamp) !void {
    var file = try dir.openFile(io, path, .{ .mode = .write_only, .allow_directory = false });
    defer file.close(io);
    try file.setTimestamps(io, .{ .modify_timestamp = time });
}

pub fn prune(io: std.Io, root_dir: std.Io.Dir, dir_path: []const u8, gpa: std.mem.Allocator, max: usize) void {
    pruneKeeping(io, root_dir, dir_path, gpa, max, null);
}

/// `prune`, never deleting the entry of a key in `keep` (the keys the current
/// run read or wrote) and not counting those toward `max`. Without this a
/// project with more than `max` mutants evicted, on every run, entries that
/// run had just served, and stayed partly cold forever.
pub fn pruneKeeping(io: std.Io, root_dir: std.Io.Dir, dir_path: []const u8, gpa: std.mem.Allocator, max: usize, keep: ?*const std.StringHashMapUnmanaged(void)) void {
    var d = root_dir.openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer d.close(io);
    const Entry = struct { name: []const u8, mtime: i96 };
    var list: std.ArrayList(Entry) = .empty;
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .file) continue;
        if (keep) |kept| {
            if (std.mem.endsWith(u8, e.name, ".json") and kept.contains(e.name[0 .. e.name.len - ".json".len])) continue;
        }
        // `e.name` slices the iterator buffer; dupe it before the next `next`.
        const name = gpa.dupe(u8, e.name) catch return;
        const st = d.statFile(io, name, .{}) catch continue;
        list.append(gpa, .{ .name = name, .mtime = st.mtime.nanoseconds }) catch return;
    }
    if (list.items.len <= max) return;
    const lessThan = struct {
        fn lt(_: void, a: Entry, b: Entry) bool {
            return a.mtime < b.mtime;
        }
    }.lt;
    std.mem.sort(Entry, list.items, {}, lessThan);
    const remove = list.items.len - max;
    for (list.items[0..remove]) |e| d.deleteFile(io, e.name) catch {};
}
