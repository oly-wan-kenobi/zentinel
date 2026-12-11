// Layer: deterministic_core
//
// Integer literal boundary AST mutator (docs/MUTATOR_SPEC.md, Phase 2):
//   `integer_literal_boundary`: an integer literal that is an operand of a
//   comparison gets paired `+1` and `-1` boundary replacements.
// Allowlist by context: only literals that are direct operands of a comparison
// (`==`, `!=`, `<`, `<=`, `>`, `>=`) are mutated, so protected literals in
// declarations, enum tags, array lengths, and `align(...)` are naturally left
// alone. Only plain decimal literals are mutated (syntax-local; hex/binary/octal
// and underscore/suffix forms are skipped). The literal is parsed as u128
// (number_literal tokens are always non-negative); a decimal too large for u128 is
// skipped, and an individual +/-1 boundary unrepresentable in u128 (u128 max's +1,
// or `0`'s -1 underflow) is dropped while the other boundary is still emitted.
// Compile expectation is `may_fail` because a +/-1 can overflow the operand's
// integer type. Pure: emits candidates through the shared collector; no patching or
// execution.
const std = @import("std");
const ast_backend = @import("../ast_backend.zig");
const mutant = @import("../mutant.zig");
const source_map = @import("../source_map.zig");

pub const operator = "integer_literal_boundary";

const risks = [_][]const u8{
    "boundary values untested",
    "literal is not semantically a boundary",
};

/// The equivalent risk of the one `+1`/`-1` literal mutant of an ordered
/// comparison that, for integer operands, is the comparison_boundary swap of
/// the same comparison: `j < 10 -> j < 11` is `j < 10 -> j <= 10`. The AST
/// backend cannot tell an integer operand from a float, so both mutants stay
/// (docs/MUTATOR_SPEC.md "Operator Overlap and Precedence").
pub const same_as_comparison_swap = "same as the comparison_boundary swap of this comparison for integer operands";

const duplicate_risks = risks ++ [_][]const u8{same_as_comparison_swap};

const Delta = enum { plus, minus };

/// Which boundary of a literal operand of comparison `tag` repeats the
/// comparison_boundary swap for integer operands: `+1` for `x < N`, `x >= N`,
/// `N <= x` and `N > x`; `-1` for the other four. Null for `==` and `!=`.
fn duplicateDelta(tag: std.zig.Ast.Node.Tag, literal_is_rhs: bool) ?Delta {
    return switch (tag) {
        .less_than, .greater_or_equal => if (literal_is_rhs) .plus else .minus,
        .less_or_equal, .greater_than => if (literal_is_rhs) .minus else .plus,
        else => null,
    };
}

fn isComparison(tag: std.zig.Ast.Node.Tag) bool {
    return switch (tag) {
        .equal_equal, .bang_equal, .less_than, .less_or_equal, .greater_than, .greater_or_equal => true,
        else => false,
    };
}

fn isPlainDecimal(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |ch| if (ch < '0' or ch > '9') return false;
    return true;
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
    for (node_tags, 0..) |tag, i| {
        if (!isComparison(tag)) continue;
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(i));
        const operands = tree.nodeData(node).node_and_node;
        try emitForOperand(collector, parsed, file, test_ranges, node_tags, operands[0], duplicateDelta(tag, false), li);
        try emitForOperand(collector, parsed, file, test_ranges, node_tags, operands[1], duplicateDelta(tag, true), li);
    }
}

fn emitForOperand(
    collector: *ast_backend.Collector,
    parsed: ast_backend.Parsed,
    file: []const u8,
    test_ranges: []const ast_backend.ByteRange,
    node_tags: []const std.zig.Ast.Node.Tag,
    operand: std.zig.Ast.Node.Index,
    duplicate: ?Delta,
    li: source_map.LineIndex,
) std.mem.Allocator.Error!void {
    const idx = @backingInt(operand);
    if (idx >= node_tags.len or node_tags[idx] != .number_literal) return;
    const tree = parsed.tree;
    const tok = tree.nodeMainToken(operand);
    const start = tree.tokenStart(tok);
    if (ast_backend.inTestBody(test_ranges, start)) return;
    const text = tree.tokenSlice(tok);
    if (!isPlainDecimal(text)) return;
    // number_literal tokens are always non-negative, so parse as u128: an
    // out-of-width decimal that still fits u128 (e.g. a literal between i128 max
    // and u128 max) keeps its -1 boundary instead of being discarded wholesale,
    // and the overflow guards below skip just the unrepresentable boundary.
    const value = std.fmt.parseInt(u128, text, 10) catch return;
    const end = start + @as(u32, @intCast(text.len));
    const start_pos = li.locate(start) orelse return;
    const end_pos = li.locate(end) orelse return;
    const span: mutant.Span = .{
        .byte_start = start,
        .byte_end = end,
        .line_start = start_pos.line,
        .column_start = start_pos.column,
        .line_end = end_pos.line,
        .column_end = end_pos.column,
    };
    // Guard the boundary arithmetic against u128 overflow: a +/-1 boundary that is
    // unrepresentable in u128 (the literal at u128's max, or `0` whose -1 underflows)
    // is not a meaningful mutant, so skip just that boundary. Computing it unchecked
    // would be a checked illegal behavior -> `panic: integer overflow` that a `catch`
    // cannot intercept, aborting the whole in-process candidate pass. (The `0` -> -1
    // boundary is dropped here: a negative replacement is outside the non-negative
    // decimal-literal model and the -1 site is only reachable for signed operands.)
    if (std.math.add(u128, value, 1)) |plus| {
        try emit(collector, file, span, text, try collector.allocator.print("{d}", .{plus}), duplicate == .plus);
    } else |_| {}
    if (std.math.sub(u128, value, 1)) |minus| {
        try emit(collector, file, span, text, try collector.allocator.print("{d}", .{minus}), duplicate == .minus);
    } else |_| {}
}

fn emit(
    collector: *ast_backend.Collector,
    file: []const u8,
    span: mutant.Span,
    original: []const u8,
    replacement: []const u8,
    same_as_swap: bool,
) std.mem.Allocator.Error!void {
    try collector.add(.{
        .id = "",
        .backend = .ast,
        .backend_version = mutant.ast_backend_version,
        .backend_stability = .stable,
        .operator = operator,
        .operator_stability = .stable,
        .file = file,
        .span = span,
        .original = original,
        .replacement = replacement,
        .expected_compile = .may_fail,
        .equivalent_risks = if (same_as_swap) &duplicate_risks else &risks,
    });
}
