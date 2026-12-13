// Layer: deterministic_core
//
// Boolean literal AST mutator (docs/MUTATOR_SPEC.md): `boolean_literal` swaps
// `true`<->`false`. In Zig `true`/`false` are identifier expressions, so this
// recognizes `.identifier` nodes whose token text is exactly `true`/`false`.
// That excludes enum literals like `.true` (a `field_access` node) and literals
// inside comments or strings (which are not identifier nodes). It ALSO skips an
// enum field DECLARATION named `true`/`false` (e.g. `enum { true, false }`):
// MUTATOR_SPEC.md forbids mutating field names, and such a member parses as a
// tuple-like `container_field_*` whose `type_expr` is the `true`/`false`
// identifier -- mutating it would emit `enum { false, false }`, a guaranteed
// `duplicate enum member name` compile_error rather than a real boolean swap.
// Two more forbidden contexts (docs/MUTATOR_SPEC.md): a `true`/`false` switch
// prong item in a switch that lists both literals (`false => a, true => b`),
// whose swap always fails semantic analysis with "duplicate switch value"; and
// the clobber list of inline assembly (`::: .{ .memory = true }`), a compiler
// hint rather than a value the program computes, whose swap no test can
// observe.
// Pure: emits candidates through the shared collector.
const std = @import("std");
const ast_backend = @import("../ast_backend.zig");
const mutant = @import("../mutant.zig");
const source_map = @import("../source_map.zig");

pub const operator = "boolean_literal";

const risks = [_][]const u8{
    "literal used in dead code",
    "literal overwritten before observation",
};

fn replacementFor(text: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, text, "true")) return "false";
    if (std.mem.eql(u8, text, "false")) return "true";
    return null;
}

/// Collect the `type_expr` node of every tuple-like container field in the tree
/// (the nodes that are field NAMES, not boolean VALUES). A value-less member like
/// `enum { true, false }` parses as a tuple-like `container_field_*` whose
/// `type_expr` IS the `true`/`false` identifier; mutating it is forbidden
/// (MUTATOR_SPEC.md) and yields a guaranteed `duplicate member` compile_error.
/// Computed ONCE per `collect` so the per-literal skip check is O(1)
/// amortized rather than rescanning every node for each literal (O(n^2)). These
/// fields are rare, so the list is usually empty. A boolean value is never a
/// container-field type expression, so this never lists a real literal.
fn containerFieldNameNodes(
    alloc: std.mem.Allocator,
    tree: std.zig.Ast,
) std.mem.Allocator.Error![]const std.zig.Ast.Node.Index {
    var list: std.ArrayList(std.zig.Ast.Node.Index) = .empty;
    const tags = tree.nodes.items(.tag);
    for (tags, 0..) |tag, i| switch (tag) {
        .container_field, .container_field_init, .container_field_align => {
            const cf = tree.fullContainerField(@fromBackingInt(@intCast(i))) orelse continue;
            if (cf.ast.tuple_like) {
                if (cf.ast.type_expr.unwrap()) |te| try list.append(alloc, te);
            }
        },
        else => {},
    };
    return list.toOwnedSlice(alloc);
}

fn nodeInList(nodes: []const std.zig.Ast.Node.Index, node: std.zig.Ast.Node.Index) bool {
    for (nodes) |n| if (n == node) return true;
    return false;
}

fn literalText(tree: std.zig.Ast, node: std.zig.Ast.Node.Index) ?[]const u8 {
    if (tree.nodeTag(node) != .identifier) return null;
    const text = tree.tokenSlice(tree.nodeMainToken(node));
    return if (replacementFor(text) != null) text else null;
}

/// Where a literal is not a mutable boolean value: the prong items of switches
/// that list both `true` and `false` (a swap duplicates the other prong), and
/// the token ranges of inline-assembly clobber lists. Usually empty.
const Forbidden = struct {
    prong_items: std.AutoHashMapUnmanaged(std.zig.Ast.Node.Index, void) = .empty,
    clobbers: std.ArrayList([2]std.zig.Ast.TokenIndex) = .empty,

    fn compute(alloc: std.mem.Allocator, tree: std.zig.Ast) std.mem.Allocator.Error!Forbidden {
        var out: Forbidden = .{};
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(i));
            switch (tag) {
                .@"switch", .switch_comma => {
                    const sw = tree.fullSwitch(node).?;
                    var has_true = false;
                    var has_false = false;
                    for (sw.ast.cases) |case| {
                        for (tree.fullSwitchCase(case).?.ast.values) |item| {
                            const text = literalText(tree, item) orelse continue;
                            if (text[0] == 't') has_true = true else has_false = true;
                        }
                    }
                    if (!(has_true and has_false)) continue;
                    for (sw.ast.cases) |case| {
                        for (tree.fullSwitchCase(case).?.ast.values) |item| {
                            if (literalText(tree, item) != null) try out.prong_items.put(alloc, item, {});
                        }
                    }
                },
                .asm_simple, .@"asm" => {
                    const clobbers = tree.fullAsm(node).?.ast.clobbers.unwrap() orelse continue;
                    try out.clobbers.append(alloc, .{ tree.firstToken(clobbers), tree.lastToken(clobbers) });
                },
                else => {},
            }
        }
        // Clobber lists never overlap: sorted by start, a binary search finds
        // the one that could hold a token.
        std.mem.sort([2]std.zig.Ast.TokenIndex, out.clobbers.items, {}, struct {
            fn lessThan(_: void, x: [2]std.zig.Ast.TokenIndex, y: [2]std.zig.Ast.TokenIndex) bool {
                return x[0] < y[0];
            }
        }.lessThan);
        return out;
    }

    fn contains(self: Forbidden, node: std.zig.Ast.Node.Index, token: std.zig.Ast.TokenIndex) bool {
        if (self.prong_items.contains(node)) return true;
        const ranges = self.clobbers.items;
        var lo: usize = 0;
        var hi: usize = ranges.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (ranges[mid][0] <= token) lo = mid + 1 else hi = mid;
        }
        return lo > 0 and token <= ranges[lo - 1][1];
    }
};

pub fn collect(
    collector: *ast_backend.Collector,
    parsed: ast_backend.Parsed,
    file: []const u8,
    test_ranges: []const ast_backend.ByteRange,
) std.mem.Allocator.Error!void {
    // Precompute the forbidden field-name nodes ONCE (rare; usually empty) so the
    // per-literal skip check below is O(1) amortized instead of O(n) per literal.
    const field_name_nodes = try containerFieldNameNodes(collector.allocator, parsed.tree);
    const forbidden = try Forbidden.compute(collector.allocator, parsed.tree);
    const node_tags = parsed.tree.nodes.items(.tag);
    const li = try source_map.LineIndex.init(collector.allocator, parsed.tree.source);
    for (node_tags, 0..) |tag, i| {
        if (tag != .identifier) continue;
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(i));
        const tok = parsed.tree.nodeMainToken(node);
        const text = parsed.tree.tokenSlice(tok);
        const replacement = replacementFor(text) orelse continue;
        const start = parsed.tree.tokenStart(tok);
        if (ast_backend.inTestBody(test_ranges, start)) continue;
        // A `true`/`false` enum field DECLARATION is a forbidden context: mutating
        // the name would emit a guaranteed `duplicate enum member` compile_error,
        // not a real boolean swap.
        if (nodeInList(field_name_nodes, node)) continue;
        if (forbidden.contains(node, tok)) continue;
        const end = start + @as(u32, @intCast(text.len));
        const start_pos = li.locate(start) orelse continue;
        const end_pos = li.locate(end) orelse continue;
        try collector.add(.{
            .id = "",
            .backend = .ast,
            .backend_version = mutant.ast_backend_version,
            .backend_stability = .stable,
            .operator = operator,
            .operator_stability = .stable,
            .file = file,
            .span = .{
                .byte_start = start,
                .byte_end = end,
                .line_start = start_pos.line,
                .column_start = start_pos.column,
                .line_end = end_pos.line,
                .column_end = end_pos.column,
            },
            .original = text,
            .replacement = replacement,
            .expected_compile = .compiles,
            .equivalent_risks = &risks,
        });
    }
}
