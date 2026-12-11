// Layer: deterministic_core
//
// Logical AST mutator (docs/MUTATOR_SPEC.md): `logical_and_or` swaps the
// short-circuit boolean keywords `and`<->`or` on `.bool_and`/`.bool_or` nodes.
// Bitwise `&`/`|` and unary `!` are not these node tags and are never
// recognized. Pure: emits candidates through the shared collector.
//
// `and` binds tighter than `or`, so swapping one keyword can re-associate the
// expression around it: the outer `or` of `a or b or c` (`(a or b) or c`)
// becomes `a or b and c`, which Zig reads as `a or (b and c)`. The mutant must
// swap exactly the node it names (docs/ZIG_SEMANTICS.md "Source Formatting"),
// so where the new keyword would bind differently `edit` adds the parentheses
// that keep the tree's shape: `(a or b) and c`. The ZIR backend emits the same
// edit through `edit`.
const std = @import("std");
const ast_backend = @import("../ast_backend.zig");
const mutant = @import("../mutant.zig");
const source_map = @import("../source_map.zig");

pub const operator = "logical_and_or";

pub const risks = [_][]const u8{
    "one operand constant",
    "guards where later code makes branches equivalent",
    "tests not covering short-circuit side effects",
};

pub fn replacementFor(tag: std.zig.Ast.Node.Tag) ?[]const u8 {
    return switch (tag) {
        .bool_and => "or",
        .bool_or => "and",
        else => null,
    };
}

/// Where a node sits relative to a short-circuit parent. Only `and`/`or`
/// parents matter: every other binary operator binds tighter than both, so an
/// unparenthesized `and`/`or` is never its operand.
pub const Context = enum(u8) { other, lhs_of_and, rhs_of_and, lhs_of_or, rhs_of_or };

/// The `Context` of every node of `tree`, indexed by node. One pass, no
/// recursion.
pub fn contexts(arena: std.mem.Allocator, tree: std.zig.Ast) std.mem.Allocator.Error![]Context {
    const node_tags = tree.nodes.items(.tag);
    const out = try arena.alloc(Context, node_tags.len);
    @memset(out, .other);
    for (node_tags, 0..) |tag, i| {
        const sides: [2]Context = switch (tag) {
            .bool_and => .{ .lhs_of_and, .rhs_of_and },
            .bool_or => .{ .lhs_of_or, .rhs_of_or },
            else => continue,
        };
        const operands = tree.nodeData(@fromBackingInt(@intCast(i))).node_and_node;
        out[@backingInt(operands[0])] = sides[0];
        out[@backingInt(operands[1])] = sides[1];
    }
    return out;
}

/// One contiguous source edit: replace `[start, end)` with `replacement`.
pub const Edit = struct { start: u32, end: u32, replacement: []const u8 };

fn nodeStart(tree: std.zig.Ast, node: std.zig.Ast.Node.Index) u32 {
    return tree.tokenStart(tree.firstToken(node));
}

fn nodeEnd(tree: std.zig.Ast, node: std.zig.Ast.Node.Index) u32 {
    const last = tree.lastToken(node);
    return tree.tokenStart(last) + @as(u32, @intCast(tree.tokenSlice(last).len));
}

fn isShortCircuit(tree: std.zig.Ast, node: std.zig.Ast.Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .bool_and, .bool_or => true,
        else => false,
    };
}

/// The edit that swaps the keyword of the `and`/`or` node `node` and keeps
/// every other node of the tree as it is. Precedence decides the parentheses
/// (`or` is the loosest binary operator, `and` the next; both associate left):
///
///   `and` -> `or`: the node itself is wrapped when it is the left operand of
///   an `and` (`a and b and c` -> `(a or b) and c`) or the right operand of an
///   `or` (`x or a and b` -> `x or (a or b)`).
///   `or` -> `and`: an `or` left operand is wrapped (`a or b or c` ->
///   `(a or b) and c`), and so is an `and` right operand (`x or a and b` ->
///   `x and (a and b)`).
///
/// Otherwise the edit is the keyword alone. The span runs from the first
/// inserted parenthesis to the last, so `original` is exactly the source text
/// the replacement stands for. `ctx` comes from `contexts`.
pub fn edit(
    arena: std.mem.Allocator,
    tree: std.zig.Ast,
    ctx: []const Context,
    node: std.zig.Ast.Node.Index,
) std.mem.Allocator.Error!?Edit {
    const tag = tree.nodeTag(node);
    const keyword = replacementFor(tag) orelse return null;
    const src = tree.source;
    const op_tok = tree.nodeMainToken(node);
    const op_start = tree.tokenStart(op_tok);
    const op_end = op_start + @as(u32, @intCast(tree.tokenSlice(op_tok).len));

    if (tag == .bool_and) {
        const wrap_self = switch (ctx[@backingInt(node)]) {
            .lhs_of_and, .rhs_of_and, .rhs_of_or => true,
            .lhs_of_or, .other => false,
        };
        if (!wrap_self) return .{ .start = op_start, .end = op_end, .replacement = keyword };
        const start = nodeStart(tree, node);
        const end = nodeEnd(tree, node);
        return .{
            .start = start,
            .end = end,
            .replacement = try std.mem.concat(arena, u8, &.{ "(", src[start..op_start], keyword, src[op_end..end], ")" }),
        };
    }

    // `or` -> `and`.
    const operands = tree.nodeData(node).node_and_node;
    const lhs = operands[0];
    const rhs = operands[1];
    const wrap_lhs = tree.nodeTag(lhs) == .bool_or;
    const wrap_rhs = isShortCircuit(tree, rhs);
    if (!wrap_lhs and !wrap_rhs) return .{ .start = op_start, .end = op_end, .replacement = keyword };
    var parts: std.ArrayList([]const u8) = .empty;
    var start = op_start;
    var end = op_end;
    if (wrap_lhs) {
        start = nodeStart(tree, lhs);
        const lhs_end = nodeEnd(tree, lhs);
        try parts.appendSlice(arena, &.{ "(", src[start..lhs_end], ")", src[lhs_end..op_start] });
    }
    try parts.append(arena, keyword);
    if (wrap_rhs) {
        const rhs_start = nodeStart(tree, rhs);
        end = nodeEnd(tree, rhs);
        try parts.appendSlice(arena, &.{ src[op_end..rhs_start], "(", src[rhs_start..end], ")" });
    }
    return .{ .start = start, .end = end, .replacement = try std.mem.concat(arena, u8, parts.items) };
}

pub fn collect(
    collector: *ast_backend.Collector,
    parsed: ast_backend.Parsed,
    file: []const u8,
    test_ranges: []const ast_backend.ByteRange,
) std.mem.Allocator.Error!void {
    const tree = parsed.tree;
    const node_tags = tree.nodes.items(.tag);
    const li = try source_map.LineIndex.init(collector.allocator, tree.source);
    var ctx: ?[]Context = null;
    for (node_tags, 0..) |tag, i| {
        if (replacementFor(tag) == null) continue;
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(i));
        const op_start = tree.tokenStart(tree.nodeMainToken(node));
        if (ast_backend.inTestBody(test_ranges, op_start)) continue;
        if (ctx == null) ctx = try contexts(collector.allocator, tree);
        const e = (try edit(collector.allocator, tree, ctx.?, node)).?;
        const start_pos = li.locate(e.start) orelse continue;
        const end_pos = li.locate(e.end) orelse continue;
        try collector.add(.{
            .id = "",
            .backend = .ast,
            .backend_version = mutant.ast_backend_version,
            .backend_stability = .stable,
            .operator = operator,
            .operator_stability = .stable,
            .file = file,
            .span = .{
                .byte_start = e.start,
                .byte_end = e.end,
                .line_start = start_pos.line,
                .column_start = start_pos.column,
                .line_end = end_pos.line,
                .column_end = end_pos.column,
            },
            .original = tree.source[e.start..e.end],
            .replacement = e.replacement,
            .expected_compile = .compiles,
            .equivalent_risks = &risks,
        });
    }
}
