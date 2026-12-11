// Layer: deterministic_core
//
// Error-path AST mutators (docs/MUTATOR_SPEC.md, Phase 2):
//   `error_catch_unreachable`: `expr catch handler` -> `expr catch unreachable`
//   `errdefer_remove`:         `errdefer statement` -> `errdefer {}`
// The catch candidate span is the handler expression; for a `catch |err| handler`
// form the span also covers the `|err|` capture, so the replacement `unreachable`
// produces the valid `catch unreachable` instead of orphaning the capture into
// `catch |err| unreachable` (an `unused capture` compile error). The errdefer
// candidate span is the whole `errdefer <body>` statement (including its
// terminating `;`), replaced wholesale with `errdefer {}` (an empty, no-op
// error-cleanup). Pure: emits candidates through the shared collector; no
// patching or execution.
const std = @import("std");
const ast_backend = @import("../ast_backend.zig");
const mutant = @import("../mutant.zig");
const source_map = @import("../source_map.zig");

pub const operator_catch_unreachable = "error_catch_unreachable";
pub const operator_errdefer_remove = "errdefer_remove";

const catch_risks = [_][]const u8{
    "error path never exercised",
    "handler already terminates",
};
const errdefer_risks = [_][]const u8{
    "error path untested",
    "cleanup not observable",
};

pub fn collect(
    collector: *ast_backend.Collector,
    parsed: ast_backend.Parsed,
    file: []const u8,
    test_ranges: []const ast_backend.ByteRange,
) std.mem.Allocator.Error!void {
    const node_tags = parsed.tree.nodes.items(.tag);
    const li = try source_map.LineIndex.init(collector.allocator, parsed.tree.source);
    for (node_tags, 0..) |tag, i| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(i));
        switch (tag) {
            .@"catch" => try collectCatch(collector, parsed, file, test_ranges, node, li),
            .@"errdefer" => try collectErrdefer(collector, parsed, file, test_ranges, node, li),
            else => {},
        }
    }
}

/// `expr catch handler` -> `expr catch unreachable`. Replaces only the handler
/// expression; skips an existing `catch unreachable`.
fn collectCatch(
    collector: *ast_backend.Collector,
    parsed: ast_backend.Parsed,
    file: []const u8,
    test_ranges: []const ast_backend.ByteRange,
    node: std.zig.Ast.Node.Index,
    li: source_map.LineIndex,
) std.mem.Allocator.Error!void {
    const tree = parsed.tree;
    const handler = tree.nodeData(node).node_and_node[1]; // catch right-hand side
    const token_tags = tree.tokens.items(.tag);
    const catch_tok = tree.nodeMainToken(node); // the `catch` keyword
    // A `catch |err| handler` binds the error into `|err|`, whose scope is ONLY
    // the handler. Replacing just the handler with `unreachable` orphans the
    // capture -> `catch |err| unreachable` -> `error: unused capture`, a
    // guaranteed compile_error that can never be killed. When a capture is present
    // (the token after `catch` is `|`), start the span at that `|` so the whole
    // `|err| handler` is replaced, producing the valid `catch unreachable`.
    const has_capture = catch_tok + 1 < token_tags.len and token_tags[catch_tok + 1] == .pipe;
    const first = if (has_capture) catch_tok + 1 else tree.firstToken(handler);
    const last = tree.lastToken(handler);
    const start = tree.tokenStart(first);
    const end = tree.tokenStart(last) + @as(u32, @intCast(tree.tokenSlice(last).len));
    if (ast_backend.inTestBody(test_ranges, start)) return;
    const original = tree.source[start..end];
    if (ast_backend.tokensSpell(tree, first, last, "unreachable")) return; // already catch unreachable (any spelling)
    const start_pos = li.locate(start) orelse return;
    const end_pos = li.locate(end) orelse return;
    try collector.add(.{
        .id = "",
        .backend = .ast,
        .backend_version = mutant.ast_backend_version,
        .backend_stability = .stable,
        .operator = operator_catch_unreachable,
        .operator_stability = .stable,
        .file = file,
        .span = .{ .byte_start = start, .byte_end = end, .line_start = start_pos.line, .column_start = start_pos.column, .line_end = end_pos.line, .column_end = end_pos.column },
        .original = original,
        .replacement = try ast_backend.separatedExpression(collector.allocator, tree.source, start, end, "unreachable"),
        .expected_compile = .may_fail,
        .equivalent_risks = &catch_risks,
    });
}

/// `errdefer <body>` -> `errdefer {}`. Spans the whole errdefer statement (the
/// `errdefer` keyword through the cleanup body) and replaces it with an empty
/// no-op errdefer; skips an existing `errdefer {}`. Compile expectation is
/// `may_fail`: removing the only use of a captured resource can make it unused.
fn collectErrdefer(
    collector: *ast_backend.Collector,
    parsed: ast_backend.Parsed,
    file: []const u8,
    test_ranges: []const ast_backend.ByteRange,
    node: std.zig.Ast.Node.Index,
    li: source_map.LineIndex,
) std.mem.Allocator.Error!void {
    const tree = parsed.tree;
    const kw = tree.nodeMainToken(node); // the `errdefer` keyword
    var last = tree.lastToken(node); // end of the cleanup BODY
    // The `.@"errdefer"` node's last token is the end of the cleanup, NOT the
    // statement-terminating `;` that an expression/assignment cleanup carries
    // (`errdefer alloc.destroy(p);`). Swallow that `;` into the span so replacing
    // the whole statement with `errdefer {}` does not orphan it into `errdefer {};`
    // -- "expected statement, found ';'", a guaranteed compile_error mutant that
    // MUTATOR_SPEC requires to be filtered, not emitted.
    //
    // The swallow is keyed on the NEXT token, never on what the cleanup ends
    // with: a cleanup ending in `}` is not necessarily a block (`errdefer x =
    // .{};`, `errdefer f() catch {};`, `errdefer if (c) { ... };`), and all of
    // those keep their `;`. A real block cleanup (`errdefer { ... }`) is never
    // followed by one in source that parses, since `errdefer {};` is itself a
    // syntax error, so no pure-formatting mutant can arise from the swallow.
    const token_tags = tree.tokens.items(.tag);
    if (last + 1 < token_tags.len and token_tags[last + 1] == .semicolon) last += 1;
    const start = tree.tokenStart(kw);
    const end = tree.tokenStart(last) + @as(u32, @intCast(tree.tokenSlice(last).len));
    if (ast_backend.inTestBody(test_ranges, start)) return;
    const original = tree.source[start..end];
    if (ast_backend.tokensSpell(tree, kw, last, "errdefer {}")) return; // already an empty errdefer (any spelling)
    const replacement = "errdefer {}";
    const start_pos = li.locate(start) orelse return;
    const end_pos = li.locate(end) orelse return;
    try collector.add(.{
        .id = "",
        .backend = .ast,
        .backend_version = mutant.ast_backend_version,
        .backend_stability = .stable,
        .operator = operator_errdefer_remove,
        .operator_stability = .stable,
        .file = file,
        .span = .{ .byte_start = start, .byte_end = end, .line_start = start_pos.line, .column_start = start_pos.column, .line_end = end_pos.line, .column_end = end_pos.column },
        .original = original,
        .replacement = replacement,
        .expected_compile = .may_fail,
        .equivalent_risks = &errdefer_risks,
    });
}
