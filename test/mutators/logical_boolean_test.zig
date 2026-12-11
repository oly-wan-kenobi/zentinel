const std = @import("std");
const zentinel = @import("zentinel");
const logical = zentinel.mutators.logical;
const boolean = zentinel.mutators.boolean;
const ast_backend = zentinel.ast_backend;
const mutant = zentinel.mutant;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

fn readOps(a: std.mem.Allocator) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, "test/fixtures/mutators/logical_boolean/ops.zig", a, std.Io.Limit.limited(1 << 20));
}

test "logical operators emit and<->or swaps in canonical order with exact spans" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ops_src = try readOps(a);
    var parsed = try ast_backend.parse(std.testing.allocator, "ops.zig", ops_src);
    defer parsed.deinit();
    const ranges = try ast_backend.testDeclRanges(parsed, a);
    var collector = ast_backend.Collector.init(a);
    try logical.collect(&collector, parsed, "ops.zig", ranges);
    const c = try collector.finish();

    try expectEqual(@as(usize, 3), c.len);
    try expectEqualStrings("logical_and_or", c[0].operator);
    try expectEqualStrings("and", c[0].original);
    try expectEqualStrings("or", c[0].replacement);
    // Short-circuit operator span is exactly the keyword.
    try expectEqual(@as(u64, 3), c[0].span.byte_end - c[0].span.byte_start);
    try expectEqualStrings("or", c[1].original);
    try expectEqualStrings("and", c[1].replacement);
    try expectEqualStrings("or", c[2].original);
    try expectEqual(mutant.ExpectedCompile.compiles, c[0].expected_compile);
    try expect(c[0].equivalent_risks.len > 0);
}

test "boolean literals emit true<->false swaps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ops_src = try readOps(a);
    var parsed = try ast_backend.parse(std.testing.allocator, "ops.zig", ops_src);
    defer parsed.deinit();
    const ranges = try ast_backend.testDeclRanges(parsed, a);
    var collector = ast_backend.Collector.init(a);
    try boolean.collect(&collector, parsed, "ops.zig", ranges);
    const c = try collector.finish();

    try expectEqual(@as(usize, 2), c.len);
    try expectEqualStrings("boolean_literal", c[0].operator);
    try expectEqualStrings("true", c[0].original);
    try expectEqualStrings("false", c[0].replacement);
    try expectEqualStrings("false", c[1].original);
    try expectEqualStrings("true", c[1].replacement);
    try expectEqual(mutant.ExpectedCompile.compiles, c[0].expected_compile);
}

test "boolean_literal skips enum field declarations named true/false" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `enum { true, false }` declares its members as tuple-like container fields
    // whose type_expr is a `true`/`false` identifier. Mutating a field NAME would
    // emit `enum { false, false }` -- a guaranteed `duplicate enum member name`
    // compile_error and a spec-Forbidden (field names) context. Only the genuine
    // boolean VALUE `return true` in b() may be mutated, so exactly ONE candidate
    // is emitted, not three.
    var parsed = try ast_backend.parse(std.testing.allocator, "e.zig",
        \\const E = enum { true, false };
        \\pub fn use() E {
        \\    return E.true;
        \\}
        \\pub fn b() bool {
        \\    return true;
        \\}
    );
    defer parsed.deinit();
    const ranges = try ast_backend.testDeclRanges(parsed, a);
    var collector = ast_backend.Collector.init(a);
    try boolean.collect(&collector, parsed, "e.zig", ranges);
    const c = try collector.finish();

    try expectEqual(@as(usize, 1), c.len);
    try expectEqualStrings("boolean_literal", c[0].operator);
    try expectEqualStrings("true", c[0].original);
    try expectEqualStrings("false", c[0].replacement);
    // The sole candidate is the value in b()'s body (line 6), never an enum field
    // name (line 1).
    try expectEqual(@as(u32, 6), c[0].span.line_start);
}

test "candidate order is stable with mixed logical and boolean candidates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ops_src = try readOps(a);
    var parsed = try ast_backend.parse(std.testing.allocator, "ops.zig", ops_src);
    defer parsed.deinit();
    const ranges = try ast_backend.testDeclRanges(parsed, a);
    var collector = ast_backend.Collector.init(a);
    try logical.collect(&collector, parsed, "ops.zig", ranges);
    try boolean.collect(&collector, parsed, "ops.zig", ranges);
    const c = try collector.finish();

    // Byte order interleaves: `and`, `true`, `or`, `false`, `or`.
    try expectEqual(@as(usize, 5), c.len);
    try expectEqualStrings("logical_and_or", c[0].operator);
    try expectEqualStrings("boolean_literal", c[1].operator);
    try expectEqualStrings("logical_and_or", c[2].operator);
    try expectEqualStrings("boolean_literal", c[3].operator);
    try expectEqualStrings("logical_and_or", c[4].operator);
    var i: usize = 1;
    while (i < c.len) : (i += 1) try expect(c[i - 1].span.byte_start < c[i].span.byte_start);
}

test "boolean literals in comments and strings are not mutated" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try ast_backend.parse(std.testing.allocator, "textonly.zig",
        \\pub fn f() []const u8 {
        \\    // true and false
        \\    return "true or false";
        \\}
    );
    defer parsed.deinit();
    const ranges = try ast_backend.testDeclRanges(parsed, a);
    var collector = ast_backend.Collector.init(a);
    try boolean.collect(&collector, parsed, "ops.zig", ranges);
    const c = try collector.finish();
    try expectEqual(@as(usize, 0), c.len);
}

/// Half-open byte extent of every node of `tree` except those lying wholly
/// inside `[lo, hi)`, with offsets at or after `shift_from` moved back by
/// `shift`, sorted. Two trees whose lists are equal have the same shape outside
/// an edit.
fn extentsOutside(a: std.mem.Allocator, tree: std.zig.Ast, lo: u32, hi: u32, shift_from: u32, shift: i64) ![]const [2]i64 {
    var list: std.ArrayList([2]i64) = .empty;
    var i: usize = 1; // skip the root
    while (i < tree.nodes.len) : (i += 1) {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(i));
        const last = tree.lastToken(node);
        const s = tree.tokenStart(tree.firstToken(node));
        const e = tree.tokenStart(last) + @as(u32, @intCast(tree.tokenSlice(last).len));
        if (s >= lo and e <= hi) continue;
        var ext: [2]i64 = .{ s, e };
        if (s >= shift_from) ext[0] -= shift;
        if (e >= shift_from) ext[1] -= shift;
        try list.append(a, ext);
    }
    const out = try list.toOwnedSlice(a);
    std.mem.sort([2]i64, out, {}, struct {
        fn lessThan(_: void, x: [2]i64, y: [2]i64) bool {
            return x[0] < y[0] or (x[0] == y[0] and x[1] < y[1]);
        }
    }.lessThan);
    return out;
}

/// Apply `m` to `source`, re-parse, and require that no node outside the edit
/// changed: the mutant swaps exactly the node it names and re-associates
/// nothing around it (docs/ZIG_SEMANTICS.md "Source Formatting").
fn expectSwapsOnlyItsNode(a: std.mem.Allocator, source: []const u8, m: mutant.Mutant) !void {
    const bs: u32 = @intCast(m.span.byte_start);
    const be: u32 = @intCast(m.span.byte_end);
    try expectEqualStrings(source[bs..be], m.original);
    const before_src = try a.dupeSentinel(u8, source, 0);
    const after_src = try std.mem.concatWithSentinel(a, u8, &.{ source[0..bs], m.replacement, source[be..] }, 0);
    const before = try std.zig.Ast.parse(a, before_src, .{ .mode = .zig });
    const after = try std.zig.Ast.parse(a, after_src, .{ .mode = .zig });
    try expectEqual(@as(usize, 0), after.errors.len);
    const after_end: u32 = bs + @as(u32, @intCast(m.replacement.len));
    const delta = @as(i64, @intCast(m.replacement.len)) - @as(i64, @intCast(be - bs));
    const x = try extentsOutside(a, before, bs, be, be, 0);
    const y = try extentsOutside(a, after, bs, after_end, after_end, delta);
    try expectEqual(x.len, y.len);
    for (x, y) |p, q| {
        if (p[0] != q[0] or p[1] != q[1]) {
            std.debug.print("mutant `{s}` -> `{s}` changed the tree outside its edit\n", .{ m.original, m.replacement });
            return error.TestUnexpectedResult;
        }
    }
}

const chains_src =
    \\pub fn f(a: bool, b: bool, c: bool, d: bool) bool {
    \\    const x = a or b or c;
    \\    const y = a and b and c;
    \\    const z = a or b and c;
    \\    const w = a and b or c and d;
    \\    return x and y or z and w or (a or b) and !(c and d);
    \\}
;

fn findEdit(c: []const mutant.Mutant, original: []const u8) !mutant.Mutant {
    for (c) |m| if (std.mem.eql(u8, m.original, original)) return m;
    std.debug.print("no logical_and_or mutant spans `{s}`\n", .{original});
    return error.TestUnexpectedResult;
}

test "regression: logical_and_or parenthesizes instead of re-associating a chain" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var parsed = try ast_backend.parse(std.testing.allocator, "chains.zig", chains_src);
    defer parsed.deinit();
    var collector = ast_backend.Collector.init(a);
    try logical.collect(&collector, parsed, "chains.zig", &.{});
    const c = try collector.finish();

    // `a or b or c` is `(a or b) or c`: swapping the outer `or` must give
    // `(a or b) and c`, not `a or b and c` (= `a or (b and c)`).
    const outer_or = try findEdit(c, "a or b or");
    try expectEqualStrings("(a or b) and", outer_or.replacement);
    try expectEqual(@as(u32, 2), outer_or.span.line_start);
    try expectEqual(@as(u32, 15), outer_or.span.column_start);
    // `a and b and c` is `(a and b) and c`: the first `and` becomes `(a or b)`.
    try expectEqualStrings("(a or b)", (try findEdit(c, "a and b")).replacement);
    // `a or b and c` is `a or (b and c)`: both swaps keep that shape.
    try expectEqualStrings("and (b and c)", (try findEdit(c, "or b and c")).replacement);
    try expectEqualStrings("(b or c)", (try findEdit(c, "b and c")).replacement);
    // A swap that binds the same way stays a one-keyword edit.
    var keyword_only: usize = 0;
    for (c) |m| {
        if (std.mem.eql(u8, m.original, "and") or std.mem.eql(u8, m.original, "or")) keyword_only += 1;
    }
    try expect(keyword_only > 0);

    for (c) |m| try expectSwapsOnlyItsNode(a, chains_src, m);
}

test "regression: boolean_literal skips a bool switch prong whose swap duplicates the other, and asm clobbers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `false => ..., true => ...`: swapping either prong always fails semantic
    // analysis with "duplicate switch value". A lone `true =>` beside `else`
    // swaps cleanly and stays. An inline-assembly clobber flag is a compiler
    // hint, not a value the program computes (docs/MUTATOR_SPEC.md
    // `boolean_literal` forbidden contexts).
    var parsed = try ast_backend.parse(std.testing.allocator, "s.zig",
        \\pub fn f(b: bool) u8 {
        \\    return switch (b) {
        \\        false => 0,
        \\        true => 1,
        \\    };
        \\}
        \\pub fn both(b: bool) u8 {
        \\    return switch (b) {
        \\        true, false => 1,
        \\    };
        \\}
        \\pub fn g(b: bool) u8 {
        \\    return switch (b) {
        \\        true => 1,
        \\        else => 0,
        \\    };
        \\}
        \\pub fn h() void {
        \\    asm volatile ("" ::: .{ .memory = true });
        \\}
        \\pub fn k() bool {
        \\    return true;
        \\}
        \\
    );
    defer parsed.deinit();
    var collector = ast_backend.Collector.init(a);
    try boolean.collect(&collector, parsed, "s.zig", &.{});
    const c = try collector.finish();
    try expectEqual(@as(usize, 2), c.len);
    try expectEqual(@as(u32, 14), c[0].span.line_start); // g's `true =>`
    try expectEqual(@as(u32, 22), c[1].span.line_start); // k's `return true`
}
