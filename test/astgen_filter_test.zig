// AstGen pre-filter (docs/MUTATOR_SPEC.md "Uncompilable candidates"): three
// control-flow operators replace an expression or a block with `unreachable` /
// `{}`, which can leave a parameter, capture, label or local without its only
// use. Zig rejects that before semantic analysis, so such a mutant can only ever
// be a `compile_error`. These tests pin that the candidate is dropped at
// generation, identically for `run` and `list-mutants`, and that nothing else is.
const std = @import("std");
const zentinel = @import("zentinel");

const astgen_filter = zentinel.astgen_filter;
const lm = zentinel.list_mutants_command;
const rc = zentinel.run_command;
const config = zentinel.config;
const mutant = zentinel.mutant;
const runner = zentinel.runner;
const mutant_runner = zentinel.mutant_runner;
const report = zentinel.report;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

const cfg_toml =
    \\[project]
    \\name = "sample"
    \\
    \\[mutators]
    \\enabled = ["optional_orelse_unreachable", "error_catch_unreachable", "errdefer_remove", "arithmetic_add_sub"]
    \\
    \\[test]
    \\commands = ["zig build test"]
    \\
;

fn loadCfg(a: std.mem.Allocator) config.Config {
    var diag: config.Diagnostic = .{};
    return config.load(a, cfg_toml, &diag) catch @panic("config did not parse");
}

fn listed(a: std.mem.Allocator, source: []const u8) ![]mutant.Mutant {
    const fs = [_]lm.FileSource{.{ .path = "src/a.zig", .source = source }};
    return lm.generate(a, loadCfg(a), &fs, null);
}

/// The mutated file exactly as a workspace would contain it.
fn applied(a: std.mem.Allocator, source: []const u8, m: mutant.Mutant) ![]u8 {
    return std.mem.concat(a, u8, &.{ source[0..m.span.byte_start], m.replacement, source[m.span.byte_end..] });
}

test "regression: orelse -> unreachable is not generated when it orphans a parameter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `a orelse unreachable` leaves `fallback` unused: "unused function parameter".
    const orphaning =
        \\pub fn pick(a: ?u8, fallback: u8) u8 {
        \\    return a orelse fallback;
        \\}
        \\
    ;
    try expectEqual(@as(usize, 0), (try listed(a, orphaning)).len);

    // The same operator on a literal fallback compiles and is kept.
    const fine =
        \\pub fn pick(a: ?u8) u8 {
        \\    return a orelse 0;
        \\}
        \\
    ;
    const kept = try listed(a, fine);
    try expectEqual(@as(usize, 1), kept.len);
    try expectEqualStrings("optional_orelse_unreachable", kept[0].operator);
    try expectEqualStrings("unreachable", kept[0].replacement);
}

test "regression: catch -> unreachable is not generated when it orphans a parameter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const orphaning =
        \\pub fn get(x: anyerror!u8, fallback: u8) u8 {
        \\    return x catch fallback;
        \\}
        \\
    ;
    try expectEqual(@as(usize, 0), (try listed(a, orphaning)).len);

    const fine =
        \\pub fn get(x: anyerror!u8) u8 {
        \\    return x catch 0;
        \\}
        \\
    ;
    const kept = try listed(a, fine);
    try expectEqual(@as(usize, 1), kept.len);
    try expectEqualStrings("error_catch_unreachable", kept[0].operator);
}

test "regression: errdefer removal is not generated when the errdefer is a local's only use" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Without the errdefer body `buf` is an "unused local constant".
    const orphaning =
        \\const std = @import("std");
        \\pub fn probe(gpa: std.mem.Allocator) !void {
        \\    const buf = try gpa.alloc(u8, 4);
        \\    errdefer gpa.free(buf);
        \\    return error.Nope;
        \\}
        \\
    ;
    try expectEqual(@as(usize, 0), (try listed(a, orphaning)).len);

    const fine =
        \\const std = @import("std");
        \\pub fn make(gpa: std.mem.Allocator, n: usize) ![]u8 {
        \\    const buf = try gpa.alloc(u8, n);
        \\    errdefer gpa.free(buf);
        \\    if (n == 0) return error.Empty;
        \\    return buf;
        \\}
        \\
    ;
    const kept = try listed(a, fine);
    try expectEqual(@as(usize, 1), kept.len);
    try expectEqualStrings("errdefer_remove", kept[0].operator);
}

test "every generated candidate of a checked operator passes AstGen once applied" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A mix: some sites orphan a name (dropped), some do not (kept).
    const source =
        \\const std = @import("std");
        \\
        \\pub fn first(a: ?u8, b: ?u8, fallback: u8) u8 {
        \\    const x = a orelse 1;
        \\    const y = b orelse fallback;
        \\    return x + y;
        \\}
        \\
        \\pub fn labelled(items: []const ?u8) u8 {
        \\    var total: u8 = 0;
        \\    outer: for (items) |item| {
        \\        const v = item orelse continue :outer;
        \\        total += v;
        \\    }
        \\    return total;
        \\}
        \\
        \\pub fn parse(text: []const u8, default: u8) u8 {
        \\    const n = std.fmt.parseInt(u8, text, 10) catch |err| switch (err) {
        \\        error.Overflow => 255,
        \\        error.InvalidCharacter => default,
        \\    };
        \\    return n;
        \\}
        \\
    ;
    try expect(try astgen_filter.sourcePasses(a, source));

    const candidates = try listed(a, source);
    var checked: usize = 0;
    for (candidates) |m| {
        if (!astgen_filter.isCheckedOperator(m.operator)) continue;
        checked += 1;
        try expect(try astgen_filter.sourcePasses(a, try applied(a, source, m)));
    }
    // `a orelse 1` survives the filter; `b orelse fallback` (orphans `fallback`),
    // `item orelse continue :outer` (orphans the label) and the `catch` (orphans
    // `default`) do not.
    try expectEqual(@as(usize, 1), checked);
    // Operators outside the checked set are never filtered: `x + y` is listed.
    var arithmetic: usize = 0;
    for (candidates) |m| {
        if (std.mem.eql(u8, m.operator, "arithmetic_add_sub")) arithmetic += 1;
    }
    try expectEqual(@as(usize, 1), arithmetic);
}

test "only text that names something is lowered" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Parameters, captures, locals and labels: a use that can be orphaned.
    try expect(try astgen_filter.namesSomething(a, "fallback"));
    try expect(try astgen_filter.namesSomething(a, "|err| handle(err)"));
    try expect(try astgen_filter.namesSomething(a, "break :blk 0"));
    try expect(try astgen_filter.namesSomething(a, "gpa.free(buf)"));
    try expect(try astgen_filter.namesSomething(a, "{\n    list.deinit(gpa);\n}"));
    // Conservative: a file-scope name is a name.
    try expect(try astgen_filter.namesSomething(a, "default_capacity"));

    // Nothing to orphan: literals, keywords, primitives, field names, builtins.
    try expect(!(try astgen_filter.namesSomething(a, "@as(u8, 0)")));
    try expect(!(try astgen_filter.namesSomething(a, "undefined")));
    try expect(!(try astgen_filter.namesSomething(a, "0")));
    try expect(!(try astgen_filter.namesSomething(a, "return null")));
    try expect(!(try astgen_filter.namesSomething(a, "return error.Invalid")));
    try expect(!(try astgen_filter.namesSomething(a, "continue")));
    try expect(!(try astgen_filter.namesSomething(a, ".none")));
    try expect(!(try astgen_filter.namesSomething(a, "@panic(\"fallback\")")));
    try expect(!(try astgen_filter.namesSomething(a, "\"err\" // buf")));
    try expect(!(try astgen_filter.namesSomething(a, "")));
}

test "a file that fails AstGen on its own keeps its candidates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `unused` already breaks this file before any mutation, so a failing
    // mutant says nothing about the mutation: the filter must not blame it.
    const source =
        \\pub fn pick(a: ?u8, fallback: u8) u8 {
        \\    const unused = 1;
        \\    return a orelse fallback;
        \\}
        \\
    ;
    try expect(!(try astgen_filter.sourcePasses(a, source)));
    try expectEqual(@as(usize, 1), (try listed(a, source)).len);
}

// --- run and list-mutants agree ---------------------------------------------

const Env = struct { arena: std.mem.Allocator };

fn passCmd(_: *anyopaque, _: []const []const u8) runner.RawOutcome {
    return .{ .exit_code = 0, .timed_out = false, .crashed = false, .duration_ms = 0, .stdout = "", .stderr = "" };
}
fn mutantRunFn(ctx: *anyopaque, m: mutant.Mutant, source: []const u8, commands: []const []const u8, mode: report.Mode) mutant_runner.MutationResult {
    const env: *Env = @ptrCast(@alignCast(ctx));
    const ex = runner.Executor{ .ctx = env, .runFn = passCmd };
    return mutant_runner.run(env.arena, m, source, .created, commands, "<project>", ex, mode) catch @panic("mutant run failed");
}

test "regression: run and list-mutants drop the same uncompilable candidates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const source =
        \\pub fn pick(a: ?u8, fallback: u8) u8 {
        \\    return a orelse fallback;
        \\}
        \\
        \\pub fn plain(a: ?u8) u8 {
        \\    return a orelse 7;
        \\}
        \\
    ;
    const listing = try listed(a, source);
    try expectEqual(@as(usize, 1), listing.len);

    var env = Env{ .arena = a };
    const files = [_]rc.FileSource{.{ .path = "src/a.zig", .source = source }};
    const outcome = try rc.run(a, loadCfg(a), &files, .{}, .{ .ctx = &env, .runFn = passCmd }, .{ .ctx = &env, .runFn = mutantRunFn }, .{
        .run_id = "run_testfixture00000000",
        .started_at = "1970-01-01T00:00:00Z",
        .project_root = "<project>",
        .zentinel_version = "0.0.0",
        .zig_version = "0.17.1",
        .config_hash = "sha256:0000000000000000",
        .duration_ms = 0,
    });
    try expectEqual(@as(usize, 1), outcome.report.mutants.len);
    try expectEqualStrings(listing[0].id, outcome.report.mutants[0].id);
    try expectEqual(@as(u32, 6), outcome.report.mutants[0].span.line_start);
}

// --- Per-declaration checking -------------------------------------------------

/// Every candidate of the three checked operators in `source`, unfiltered.
fn rawChecked(a: std.mem.Allocator, source: []const u8) ![]mutant.Mutant {
    // Not deinitialized: candidates point into the parsed source, and `a` is an
    // arena that outlives them.
    const parsed = try zentinel.ast_backend.parse(a, "src/a.zig", source);
    try expect(parsed.ok());
    const test_ranges = try zentinel.ast_backend.testDeclRanges(parsed, a);
    var collector = zentinel.ast_backend.Collector.init(a);
    try zentinel.mutators.optional.collect(&collector, parsed, "src/a.zig", test_ranges);
    try zentinel.mutators.error_path.collect(&collector, parsed, "src/a.zig", test_ranges);
    var out: std.ArrayList(mutant.Mutant) = .empty;
    for (try collector.finish()) |c| {
        if (astgen_filter.isCheckedOperator(c.operator)) try out.append(a, c);
    }
    return out.toOwnedSlice(a);
}

/// The filter's documented verdict, computed the slow way: lower the whole
/// mutated file.
fn keptByWholeFile(a: std.mem.Allocator, source: []const u8, c: mutant.Mutant) !bool {
    if (!(try astgen_filter.namesSomething(a, c.original))) return true;
    if (!(try astgen_filter.sourcePasses(a, source))) return true;
    return astgen_filter.sourcePasses(a, try applied(a, source, c));
}

// The filter checked a candidate by re-lowering the whole mutated file, so a
// large file cost (checked candidates x file size). It now lowers only the
// candidate's top-level declaration beside stand-ins for the names it uses;
// the verdict must be exactly the whole-file one, including where a stand-in
// could matter (a top-level name used only by the mutated text, shadowing,
// fields, nested containers, `comptime` and `test` blocks).
test "regression: checking one declaration keeps and drops exactly what lowering the whole file does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const source =
        \\//! A file-level doc comment.
        \\const std = @import("std");
        \\const limit: u8 = 9;
        \\var counter: u8 = 0;
        \\fallback_field: u8 = 3,
        \\other: u8,
        \\
        \\/// Only use of the parameter: dropped.
        \\pub fn param(a: ?u8, fallback: u8) u8 {
        \\    return a orelse fallback;
        \\}
        \\
        \\/// A top-level name used only in the fallback: an unused top-level
        \\/// declaration is fine, so this is kept.
        \\pub fn topLevel(a: ?u8) u8 {
        \\    return a orelse limit;
        \\}
        \\
        \\pub fn usesVar(a: ?u8) u8 {
        \\    return a orelse counter;
        \\}
        \\
        \\pub fn later(a: ?u8) u8 {
        \\    return a orelse helper();
        \\}
        \\
        \\fn helper() u8 {
        \\    return 1;
        \\}
        \\
        \\pub fn capture(x: anyerror!u8) u8 {
        \\    return x catch |e| switch (e) {
        \\        error.OutOfMemory => 1,
        \\        else => 2,
        \\    };
        \\}
        \\
        \\pub fn label(x: anyerror!u8) u8 {
        \\    return blk: {
        \\        const v = x catch break :blk 0;
        \\        break :blk v;
        \\    };
        \\}
        \\
        \\pub fn local(a: ?u8) u8 {
        \\    const d: u8 = 4;
        \\    return a orelse d;
        \\}
        \\
        \\pub fn cleanup(gpa: std.mem.Allocator) ![]u8 {
        \\    const buf = try gpa.alloc(u8, 4);
        \\    errdefer gpa.free(buf);
        \\    if (buf.len == 0) return error.Empty;
        \\    return buf;
        \\}
        \\
        \\pub fn onlyMutation(x: anyerror!void) !void {
        \\    var n: u8 = 0;
        \\    errdefer n += 1;
        \\    try x;
        \\}
        \\
        \\pub const Nested = struct {
        \\    value: ?u8,
        \\    pub fn get(self: Nested, fallback: u8) u8 {
        \\        return self.value orelse fallback;
        \\    }
        \\    pub fn first(self: Nested) u8 {
        \\        return self.value orelse limit;
        \\    }
        \\};
        \\
        \\comptime {
        \\    const maybe: ?u8 = null;
        \\    _ = maybe orelse limit;
        \\}
        \\
        \\pub fn shadowFree(a: ?u8) u8 {
        \\    const @"limit2" = limit;
        \\    return a orelse @"limit2";
        \\}
        \\
        \\test "uses param" {
        \\    _ = param(null, 1);
        \\}
        \\
    ;
    const raw = try rawChecked(a, source);
    try expect(raw.len >= 12);
    var want: std.ArrayList([]const u8) = .empty;
    var dropped: usize = 0;
    for (raw) |c| {
        if (try keptByWholeFile(a, source, c)) try want.append(a, c.id) else dropped += 1;
    }
    // The fixture exercises both verdicts.
    try expect(dropped >= 4 and want.items.len >= 4);

    const files = [_]lm.FileSource{.{ .path = "src/a.zig", .source = source }};
    const got = try astgen_filter.dropUncompilable(a, raw, &files);
    try expectEqual(want.items.len, got.len);
    for (want.items, got) |id, c| try expectEqualStrings(id, c.id);
}

test "regression: filter cost does not grow with file size times candidates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 400 fallbacks that are the only use of a parameter, beside a table of
    // about 300 KB. Lowering the whole file per candidate took well over ten
    // seconds here in a Debug build; one declaration at a time takes a small
    // fraction of one.
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(a, "pub const table = [_]u32{\n");
    for (0..24_000) |i| try src.print(a, "    {d},\n", .{i});
    try src.appendSlice(a, "};\n");
    for (0..400) |i| try src.print(a, "pub fn pick{d}(a: ?u8, w: u8) u8 {{\n    return a orelse w;\n}}\n", .{i});
    try expect(src.items.len > 250_000);

    const raw = try rawChecked(a, src.items);
    try expectEqual(@as(usize, 400), raw.len);
    const files = [_]lm.FileSource{.{ .path = "src/a.zig", .source = src.items }};
    const io = std.testing.io;
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    const kept = try astgen_filter.dropUncompilable(a, raw, &files);
    const elapsed_ns = start.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.nanoseconds;
    try expectEqual(@as(usize, 0), kept.len);
    try expect(elapsed_ns < 5 * std.time.ns_per_s);
}
