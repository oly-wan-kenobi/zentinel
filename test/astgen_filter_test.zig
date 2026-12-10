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
