// Layer: deterministic_core
//
// AST parsing adapter for Phase 1 candidate discovery (docs/AST_BACKEND.md).
// Wraps the pinned `std.zig.Ast` parser for Zig 0.17.1 behind zentinel's own
// interface so a future Zig pin change is isolated to this module. This spike
// only parses, maps locations, reports diagnostics, and exposes deterministic
// traversal; it does not generate mutants.
//
// Verified `std.zig.Ast` API surface (Zig 0.17.1):
//   - std.zig.Ast.parse(gpa, source: [:0]const u8, .{ .mode = .zig }) Allocator.Error!Ast
//     (0.17 replaced the bare `Mode` argument with `ParseOptions{ recover, mode }`;
//     `recover` keeps its default `true` so diagnostics match 0.16 behavior)
//   - Ast.deinit(gpa); Ast.source: [:0]const u8; Ast.errors: []const Ast.Error
//   - Ast.errorOffset(Error) u32 (offset within the error's token; add
//     Ast.tokenStart(Error.token) for a file offset); Ast.Error.tag (@tagName
//     for a stable label)
//   - Ast.nodes: MultiArrayList(Node).Slice; nodes.items(.tag) -> []Node.Tag
const std = @import("std");
const builtin = @import("builtin");
const source_map = @import("source_map.zig");
const mutant = @import("mutant.zig");

/// A parse diagnostic mapped to a file and 1-based location. `message` is the
/// stable `std.zig.Ast` error tag name; full human rendering is deferred.
pub const Diagnostic = struct {
    file: []const u8,
    byte_offset: u32,
    line: u32,
    column: u32,
    message: []const u8,
};

/// Owns the parsed tree, the null-terminated source it references, and any
/// diagnostics. Call `deinit` to release everything.
pub const Parsed = struct {
    tree: std.zig.Ast,
    owned_source: [:0]u8,
    file: []u8,
    diags: []Diagnostic,
    gpa: std.mem.Allocator,
    /// The source's expression depth bound (`scanDepth`); 0 for a refused file.
    /// Lowering the tree needs as much stack as parsing it: pass this to
    /// `runOnLargeStack`.
    depth_bound: u32 = 0,

    pub fn ok(self: Parsed) bool {
        return self.diags.len == 0;
    }

    pub fn diagnostics(self: Parsed) []const Diagnostic {
        return self.diags;
    }

    pub fn nodeCount(self: Parsed) usize {
        return self.tree.nodes.len;
    }

    /// Deterministic traversal signature: node tag names in node-index order,
    /// comma-separated. Identical for identical source, independent of any map
    /// or filesystem iteration.
    pub fn traversalSignature(self: Parsed, arena: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        var out: std.ArrayList(u8) = .empty;
        const tags = self.tree.nodes.items(.tag);
        for (tags, 0..) |tag, i| {
            if (i > 0) try out.append(arena, ',');
            try out.appendSlice(arena, @tagName(tag));
        }
        return out.toOwnedSlice(arena);
    }

    pub fn deinit(self: *Parsed) void {
        self.tree.deinit(self.gpa);
        self.gpa.free(self.owned_source);
        self.gpa.free(self.file);
        self.gpa.free(self.diags);
        self.* = undefined;
    }
};

/// Deepest `(` / `[` / `{` nesting a source file may have. `std.zig.Ast.parse`
/// (and AstGen after it) recurse once per nesting level. Real Zig nests a few
/// dozen levels; 256 leaves a wide margin and keeps the bracket stack of
/// `depthLimitHit` small.
pub const max_nesting_depth = 256;

/// Largest expression depth bound (`scanDepth`) a source file may have.
/// The parser, AstRlAnnotate and AstGen recurse once per level of an
/// expression (`a + a + ... + a`, `!!...!a`, `if (c) x else if ...`), so a
/// long enough chain overflows any stack. Parsing and lowering run on a thread
/// whose stack grows with the bound (`stackSizeFor`); a deeper file is refused
/// with `expression_too_deep` before it reaches the parser. `zig ast-check`
/// itself overflows its stack near 16,000 chained operators, so no file the
/// compiler accepts comes close to this limit.
pub const max_expression_depth = 32 * 1024;

/// Stack reserved per level of the expression depth bound. The costliest level
/// measured, one link of an `orelse` or `catch` chain parsed and lowered,
/// takes about 15 KiB in a Debug build and 7 KiB in ReleaseSafe; 32 KiB leaves
/// a 2x margin in Debug.
pub const stack_per_level: usize = 32 * 1024;

/// Stack of the parse-and-lower thread before any per-level share: the
/// default thread stack size.
const base_stack_size: usize = 16 * 1024 * 1024;

/// Largest depth bound that is lowered on the caller's own stack when the
/// thread cannot be started: 256 levels fit an 8 MiB stack with room to spare
/// in a Debug build.
const max_depth_on_caller_stack = 256;

/// Stack size of the thread that parses and lowers a file with expression
/// depth bound `depth_bound`: 16 MiB plus `stack_per_level` per level, about
/// 1 GiB at `max_expression_depth`. Only the pages a file actually uses are
/// touched; ordinary code stays near the base.
pub fn stackSizeFor(depth_bound: u32) usize {
    return base_stack_size + @as(usize, @min(depth_bound, max_expression_depth)) * stack_per_level;
}

/// Why a file is refused before parsing, and where.
pub const DepthLimitHit = struct {
    offset: u32,
    /// `nesting_too_deep` (brackets, `max_nesting_depth`) or
    /// `expression_too_deep` (`max_expression_depth`).
    message: []const u8,
};

/// Result of `scanDepth`: the first limit `source` exceeds, or its depth bound.
pub const DepthScan = union(enum) {
    hit: DepthLimitHit,
    bound: u32,
};

/// The first point at which `source` exceeds the bracket limit or the
/// expression depth limit, or null. See `scanDepth`.
pub fn depthLimitHit(source: [:0]const u8) ?DepthLimitHit {
    return switch (scanDepth(source)) {
        .hit => |hit| hit,
        .bound => null,
    };
}

/// The expression depth bound of `source`, or `max_expression_depth + 1` for a
/// file over either limit. See `scanDepth`.
pub fn depthBound(source: [:0]const u8) u32 {
    return switch (scanDepth(source)) {
        .hit => max_expression_depth + 1,
        .bound => |bound| bound,
    };
}

/// Scan `source` once for the bracket limit and the expression depth limit.
/// Token-based, so brackets and operators in string literals and comments do
/// not count. Iterative: safe on any input.
///
/// The expression depth bound is an upper bound on the AST depth computed from
/// tokens alone, before anything recursive runs. Every token that can be the
/// main token of a node with operands counts one level: operators, keywords,
/// `.`, and each opening bracket (a call, index, group, block or initializer).
/// Identifiers, literals, separators and closing brackets count nothing. A
/// bracket's contents are a frame of their own whose depth adds to the
/// enclosing count; inside a frame, `;` and `,` end one element or statement
/// and start the next at zero, except for the `,` of a capture `|x, i|`. So does
/// a `}` followed by a token that cannot continue what the brace closed
/// (`startsElement`): functions, tests and block statements end without a
/// separator. The bound of a file is the largest sum along any chain of frames.
/// A long operator chain counts one per operator; a 100,000-element table or a
/// file of 100,000 functions counts almost nothing, since its elements are
/// siblings.
pub fn scanDepth(source: [:0]const u8) DepthScan {
    const Frame = struct {
        /// Counted tokens of the current element.
        count: u32 = 0,
        /// Deepest bracket frame inside the current element, plus one.
        child: u32 = 0,
        /// Deepest finished element of this frame.
        max: u32 = 0,
        /// Byte offset of the current element's first token.
        start: ?u32 = null,
        /// A `(` right after `if` / `while` / `for`: a capture may follow it.
        condition: bool = false,
        /// Inside a `|...|` capture, where `,` does not end the element.
        capture: bool = false,

        fn endElement(f: *@This()) void {
            f.max = @max(f.max, f.count + f.child);
            f.count = 0;
            f.child = 0;
            f.start = null;
            f.capture = false;
        }
    };
    var frames: [max_nesting_depth + 1]Frame = undefined;
    var top: usize = 0;
    frames[0] = .{};
    // Counted tokens of every enclosing element, plus one per open bracket.
    var outer: u32 = 0;
    var bound: u32 = 0;
    var prev: std.zig.Token.Tag = .invalid;
    var closed_condition = false;
    var tokenizer = std.zig.Tokenizer.init(source);
    while (true) {
        const token = tokenizer.next();
        const offset: u32 = @intCast(token.loc.start);
        const f = &frames[top];
        if (prev == .r_brace and startsElement(token.tag)) f.endElement();
        var closes_condition = false;
        switch (token.tag) {
            .eof => return .{ .bound = bound },
            .l_paren, .l_bracket, .l_brace => {
                if (top == max_nesting_depth) return .{ .hit = .{ .offset = offset, .message = "nesting_too_deep" } };
                if (f.start == null) f.start = offset;
                f.count += 1;
                outer += f.count + 1;
                top += 1;
                frames[top] = .{ .condition = token.tag == .l_paren and switch (prev) {
                    .keyword_if, .keyword_while, .keyword_for => true,
                    else => false,
                } };
            },
            .r_paren, .r_bracket, .r_brace => if (top > 0) {
                const inner = frames[top];
                top -= 1;
                const parent = &frames[top];
                outer -= parent.count + 1;
                parent.child = @max(parent.child, @max(inner.max, inner.count + inner.child) + 1);
                closes_condition = inner.condition;
            },
            .semicolon => f.endElement(),
            .comma => if (!f.capture) f.endElement(),
            .identifier,
            .number_literal,
            .char_literal,
            .string_literal,
            .multiline_string_literal_line,
            .doc_comment,
            .container_doc_comment,
            => if (f.start == null) {
                f.start = offset;
            },
            else => {
                if (f.start == null) f.start = offset;
                if (token.tag == .pipe and f.capture) {
                    f.capture = false;
                } else if (token.tag == .pipe and opensCapture(prev, closed_condition)) {
                    f.capture = true;
                } else {
                    f.count += 1;
                }
            },
        }
        // The depth of the current element so far is a lower bound of the
        // file's final bound, and the final bound is the largest of them.
        const g = &frames[top];
        bound = @max(bound, outer + g.count + g.child);
        if (bound > max_expression_depth) {
            return .{ .hit = .{ .offset = g.start orelse offset, .message = "expression_too_deep" } };
        }
        closed_condition = closes_condition;
        prev = token.tag;
    }
}

/// Whether `tag` right after a `}` begins the next declaration, field or
/// statement. Only tokens that can never continue the expression, type or
/// statement the brace belongs to: no `else`, `catch`, `orelse`, `and`, `or`, no
/// operator or type modifier, and none of `.` `(` `[` `{`, which may go either
/// way. Those are still counted as one element, so the bound stays an upper one.
fn startsElement(tag: std.zig.Token.Tag) bool {
    return switch (tag) {
        .identifier,
        .builtin,
        .number_literal,
        .char_literal,
        .string_literal,
        .multiline_string_literal_line,
        .doc_comment,
        .container_doc_comment,
        .keyword_asm,
        .keyword_break,
        .keyword_comptime,
        .keyword_const,
        .keyword_continue,
        .keyword_defer,
        .keyword_enum,
        .keyword_errdefer,
        .keyword_error,
        .keyword_export,
        .keyword_extern,
        .keyword_fn,
        .keyword_for,
        .keyword_if,
        .keyword_inline,
        .keyword_noinline,
        .keyword_nosuspend,
        .keyword_opaque,
        .keyword_packed,
        .keyword_pub,
        .keyword_resume,
        .keyword_return,
        .keyword_struct,
        .keyword_suspend,
        .keyword_switch,
        .keyword_test,
        .keyword_threadlocal,
        .keyword_try,
        .keyword_union,
        .keyword_unreachable,
        .keyword_var,
        .keyword_while,
        => true,
        else => false,
    };
}

/// Whether a `|` after `prev` opens a capture (`catch |e|`, `=> |v, i|`,
/// `else |e|`, `errdefer |e|`, `if (x) |v|`) rather than being a bitwise or.
fn opensCapture(prev: std.zig.Token.Tag, after_condition: bool) bool {
    return switch (prev) {
        .equal_angle_bracket_right, .keyword_catch, .keyword_else, .keyword_errdefer => true,
        .r_paren => after_condition,
        else => false,
    };
}

fn ReturnOf(comptime function: anytype) type {
    return @typeInfo(@TypeOf(function)).@"fn".return_type.?;
}

/// Call `function` with `args` on a thread with `stackSizeFor(depth_bound)`
/// bytes of stack and return its result: the parser and AstGen recurse once
/// per expression level, and the caller's stack (8 MiB on a typical main
/// thread) holds only a few hundred levels in a Debug build. `depth_bound` is
/// the input's `scanDepth` bound; when the thread cannot be started, an input
/// shallow enough for the caller's stack is handled there and a deeper one is
/// `error.OutOfMemory`, so the result never depends on where it ran.
pub fn runOnLargeStack(depth_bound: u32, comptime function: anytype, args: anytype) ReturnOf(function) {
    if (builtin.single_threaded) {
        if (depth_bound > max_depth_on_caller_stack) return error.OutOfMemory;
        return @call(.auto, function, args);
    }
    const Context = struct {
        args: @TypeOf(args),
        result: ReturnOf(function) = undefined,

        fn run(ctx: *@This()) void {
            ctx.result = @call(.auto, function, ctx.args);
        }
    };
    var ctx: Context = .{ .args = args };
    const thread = std.Thread.spawn(.{ .stack_size = stackSizeFor(depth_bound) }, Context.run, .{&ctx}) catch {
        if (depth_bound > max_depth_on_caller_stack) return error.OutOfMemory;
        return @call(.auto, function, args);
    };
    thread.join();
    return ctx.result;
}

fn parseTree(gpa: std.mem.Allocator, source: [:0]const u8) std.mem.Allocator.Error!std.zig.Ast {
    return std.zig.Ast.parse(gpa, source, .{ .mode = .zig });
}

/// The tree of `source`, parsed on a large stack, or null for a file over
/// `max_nesting_depth` or `max_expression_depth`, which the parser may not
/// survive. The tree references `source`.
pub fn parseWithinLimits(gpa: std.mem.Allocator, source: [:0]const u8) std.mem.Allocator.Error!?std.zig.Ast {
    return switch (scanDepth(source)) {
        .hit => null,
        .bound => |bound| try runOnLargeStack(bound, parseTree, .{ gpa, source }),
    };
}

/// Parse Zig `source` for project-relative `file`. The adapter owns a
/// null-terminated copy of the source that the returned tree references.
/// A file over `max_nesting_depth` or `max_expression_depth` is not handed to
/// the parser: the result has the single diagnostic `nesting_too_deep` or
/// `expression_too_deep` and an empty tree. Parsing runs on a large stack
/// (`runOnLargeStack`).
pub fn parse(gpa: std.mem.Allocator, file: []const u8, source: []const u8) !Parsed {
    const owned_source = try gpa.dupeSentinel(u8, source, 0);
    errdefer gpa.free(owned_source);
    const file_owned = try gpa.dupe(u8, file);
    errdefer gpa.free(file_owned);

    const bound = switch (scanDepth(owned_source)) {
        .bound => |bound| bound,
        .hit => |hit| {
            var empty_tree = try std.zig.Ast.parse(gpa, "", .{ .mode = .zig });
            errdefer empty_tree.deinit(gpa);
            const pos = source_map.locate(owned_source, hit.offset) orelse source_map.Position{ .line = 1, .column = 1 };
            const diags = try gpa.alloc(Diagnostic, 1);
            diags[0] = .{
                .file = file_owned,
                .byte_offset = hit.offset,
                .line = pos.line,
                .column = pos.column,
                .message = hit.message,
            };
            return .{ .tree = empty_tree, .owned_source = owned_source, .file = file_owned, .diags = diags, .gpa = gpa };
        },
    };

    var tree = try runOnLargeStack(bound, parseTree, .{ gpa, owned_source });
    errdefer tree.deinit(gpa);

    var diags: std.ArrayList(Diagnostic) = .empty;
    errdefer diags.deinit(gpa);
    for (tree.errors) |parse_error| {
        if (parse_error.is_note) continue; // primary errors carry the location
        // `errorOffset` is relative to the error's token (non-zero only when
        // the error sits just after the previous token), so the file offset is
        // the token's start plus it.
        const offset = tree.tokenStart(parse_error.token) + tree.errorOffset(parse_error);
        const pos = source_map.locate(owned_source, offset) orelse source_map.Position{ .line = 1, .column = 1 };
        try diags.append(gpa, .{
            .file = file_owned,
            .byte_offset = offset,
            .line = pos.line,
            .column = pos.column,
            .message = @tagName(parse_error.tag),
        });
    }
    const diags_owned = try diags.toOwnedSlice(gpa);

    return .{
        .tree = tree,
        .owned_source = owned_source,
        .file = file_owned,
        .diags = diags_owned,
        .gpa = gpa,
        .depth_bound = bound,
    };
}

/// Whether tokens `first` through `last` of `tree` are exactly the tokens of
/// `canonical`, once any parentheses wrapping the whole range are dropped.
/// Comments and whitespace are not tokens, so `( // why` + newline +
/// `unreachable)` spells `unreachable` and `errdefer { // none }` spells
/// `errdefer {}`. Mutators use this to skip a site that already is their
/// replacement: re-mutating it would emit a mutant that changes nothing.
pub fn tokensSpell(tree: std.zig.Ast, first: std.zig.Ast.TokenIndex, last: std.zig.Ast.TokenIndex, canonical: [:0]const u8) bool {
    const tags = tree.tokens.items(.tag);
    var lo = first;
    var hi = last;
    while (lo < hi and tags[lo] == .l_paren and tags[hi] == .r_paren and parenMatches(tags, lo, hi)) {
        lo += 1;
        hi -= 1;
    }
    var tokenizer = std.zig.Tokenizer.init(canonical);
    var t = lo;
    while (true) : (t += 1) {
        const want = tokenizer.next();
        if (want.tag == .eof) return t == hi + 1;
        if (t > hi or tags[t] != want.tag) return false;
        if (!std.mem.eql(u8, tree.tokenSlice(t), canonical[want.loc.start..want.loc.end])) return false;
    }
}

/// Whether the `(` at token `open` is closed by the `)` at token `close`.
fn parenMatches(tags: []const std.zig.Token.Tag, open: u32, close: u32) bool {
    var depth: u32 = 0;
    var t = open;
    while (t <= close) : (t += 1) {
        switch (tags[t]) {
            .l_paren => depth += 1,
            .r_paren => {
                depth -= 1;
                if (depth == 0) return t == close;
            },
            else => {},
        }
    }
    return false;
}

fn isIdentifierByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// The expression `expr` as a replacement for the source bytes `[start, end)`:
/// parenthesized where it would otherwise fuse with a neighbouring keyword or
/// name into one token. In code that never went through `zig fmt`,
/// `(x)orelse(0)` must become `(x)orelse(unreachable)`: `(x)orelseunreachable`
/// is one identifier, and a space would leave `orelse` with whitespace on one
/// side only, which Zig rejects.
pub fn separatedExpression(
    arena: std.mem.Allocator,
    source: []const u8,
    start: usize,
    end: usize,
    expr: []const u8,
) std.mem.Allocator.Error![]const u8 {
    if (expr.len == 0) return expr;
    const fuses_before = start > 0 and isIdentifierByte(source[start - 1]) and isIdentifierByte(expr[0]);
    const fuses_after = end < source.len and isIdentifierByte(source[end]) and isIdentifierByte(expr[expr.len - 1]);
    if (!fuses_before and !fuses_after) return expr;
    return std.mem.concat(arena, u8, &.{ "(", expr, ")" });
}

/// A candidate is a shared mutant whose durable id is assigned during collection.
pub const Candidate = mutant.Mutant;

/// Collects AST backend candidates and produces a deterministic, deduplicated
/// candidate set. Recognizers feed candidates through `add`; this
/// spike only provides the collection/ordering interface and enables no
/// operators itself.
pub const Collector = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Candidate),
    invalid_count: usize = 0,

    pub fn init(allocator: std.mem.Allocator) Collector {
        return .{ .allocator = allocator, .items = .empty };
    }

    pub fn add(self: *Collector, candidate: Candidate) std.mem.Allocator.Error!void {
        if (!candidate.hasValidEditShape()) {
            self.invalid_count += 1;
            return;
        }
        // Own `original` in the collector's long-lived allocator so it outlives
        // the parsed tree. The stable operators capture `original` as a borrowed
        // slice of `parsed.owned_source` (e.g. `tree.source[start..end]` or
        // `tokenSlice`), but `run_command.generateCandidates` runs
        // `defer parsed.deinit()` per file, freeing that source before
        // `sandbox.apply` reads `original`. Duping here -- while `parsed` is still
        // alive -- captures the correct bytes, so any candidate with a valid
        // patch is executed and classified rather than silently dropped to
        // `invalid` (adversarial audit F-1; I-011). `original` is the only field
        // that borrows the parsed tree: `file` is the caller's long-lived slice,
        // and `replacement`/`operator`/`backend_version`/`equivalent_risks` are
        // static or already allocator-owned.
        var owned = candidate;
        owned.original = try self.allocator.dupe(u8, candidate.original);
        // If the append fails after the dupe succeeded, free the orphaned copy
        // so it cannot leak on a non-arena allocator (arena-backed callers are
        // unaffected: arena free is a no-op, and a successful append transfers
        // ownership of `original` to the collector for the candidates' lifetime).
        errdefer self.allocator.free(owned.original);
        try self.items.append(self.allocator, owned);
    }

    pub fn invalidCount(self: Collector) usize {
        return self.invalid_count;
    }

    /// Assign durable ids, sort by canonical candidate order, and remove
    /// exact-identity duplicates.
    pub fn finish(self: *Collector) std.mem.Allocator.Error![]mutant.Mutant {
        const raw = try self.finishRaw();
        return mutant.sortAndDedupe(self.allocator, raw);
    }

    /// Assign durable ids and return every valid candidate without physical-edit
    /// dedupe. Callers that apply config/operator filters must use this first and
    /// dedupe only the kept set, otherwise a disabled operator can erase the
    /// enabled representative of the same physical edit.
    pub fn finishRaw(self: *Collector) std.mem.Allocator.Error![]mutant.Mutant {
        for (self.items.items) |*candidate| try mutant.assignId(self.allocator, candidate);
        return self.allocator.dupe(mutant.Mutant, self.items.items);
    }

    pub fn deinit(self: *Collector) void {
        // NOTE: the duped `original` slices are intentionally NOT freed here.
        // `finish`/`finishRaw` return candidates (a `dupe` of `items`) whose
        // `original` fields point into these collector-owned bytes, so freeing
        // them at deinit would dangle every finished candidate. Ownership of the
        // bytes therefore follows the allocator's lifetime: arena-backed callers
        // (every production site) reclaim them when the arena deinits, and the
        // `errdefer` in `add` is the only place a transient dupe is reclaimed.
        self.items.deinit(self.allocator);
    }
};

/// Half-open byte range `[start, end)` of a source region.
pub const ByteRange = struct { start: u32, end: u32 };

/// Byte ranges of every `test` declaration in the parsed source. Mutation
/// excludes candidates inside these ranges by default so it does not target test
/// bodies (docs/INVARIANTS.md I-009).
pub fn testDeclRanges(parsed: Parsed, arena: std.mem.Allocator) std.mem.Allocator.Error![]ByteRange {
    var out: std.ArrayList(ByteRange) = .empty;
    const node_tags = parsed.tree.nodes.items(.tag);
    const token_tags = parsed.tree.tokens.items(.tag);
    for (node_tags, 0..) |tag, i| {
        if (tag != .test_decl) continue;
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(i));
        const first_tok = parsed.tree.firstToken(node); // the `test` keyword
        const start = parsed.tree.tokenStart(first_tok);
        // Span the whole declaration through its body's matching close brace.
        // Token-scan brace matching is robust and avoids depending on parser
        // node-data layout for body extraction.
        var t: u32 = first_tok;
        while (t < token_tags.len and token_tags[t] != .l_brace) t += 1;
        var depth: u32 = 0;
        var end: u32 = start;
        while (t < token_tags.len) : (t += 1) {
            switch (token_tags[t]) {
                .l_brace => depth += 1,
                .r_brace => {
                    depth -= 1;
                    if (depth == 0) {
                        end = parsed.tree.tokenStart(t) + 1; // `}` is one byte
                        break;
                    }
                },
                else => {},
            }
        }
        try out.append(arena, .{ .start = start, .end = end });
    }
    return out.toOwnedSlice(arena);
}

/// A `test` declaration's name and 1-based line, for same-file test selection
/// (docs/TEST_SELECTION.md). `name` is the test's string-literal or identifier
/// name, or empty for an anonymous `test { ... }`.
pub const TestDecl = struct {
    name: []const u8,
    line: u32,
    byte_start: u32,
};

/// Names and locations of every `test` declaration in the parsed source, in
/// source order. Used by test selection to discover same-file tests.
pub fn testDecls(parsed: Parsed, arena: std.mem.Allocator) std.mem.Allocator.Error![]TestDecl {
    var out: std.ArrayList(TestDecl) = .empty;
    const node_tags = parsed.tree.nodes.items(.tag);
    const token_tags = parsed.tree.tokens.items(.tag);
    const li = try source_map.LineIndex.init(arena, parsed.tree.source);
    for (node_tags, 0..) |tag, i| {
        if (tag != .test_decl) continue;
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(i));
        const test_tok = parsed.tree.firstToken(node); // the `test` keyword
        const name_tok = test_tok + 1;
        const name: []const u8 = if (name_tok < token_tags.len) switch (token_tags[name_tok]) {
            .string_literal => stripQuotes(parsed.tree.tokenSlice(name_tok)),
            .identifier => parsed.tree.tokenSlice(name_tok),
            else => "", // anonymous `test { ... }`
        } else "";
        const start = parsed.tree.tokenStart(test_tok);
        const pos = li.locate(start) orelse source_map.Position{ .line = 1, .column = 1 };
        try out.append(arena, .{ .name = try arena.dupe(u8, name), .line = pos.line, .byte_start = start });
    }
    return out.toOwnedSlice(arena);
}

fn stripQuotes(s: []const u8) []const u8 {
    if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') return s[1 .. s.len - 1];
    return s;
}

/// True if byte offset `at` lies within any test declaration range.
pub fn inTestBody(ranges: []const ByteRange, at: u32) bool {
    for (ranges) |r| {
        if (at >= r.start and at < r.end) return true;
    }
    return false;
}

/// Drop candidates whose site falls inside a `test` declaration, keeping
/// production candidates in the same file. Deterministic and kept separate from
/// test selection.
pub fn excludeTestBodyCandidates(arena: std.mem.Allocator, candidates: []const Candidate, ranges: []const ByteRange) std.mem.Allocator.Error![]Candidate {
    var out: std.ArrayList(Candidate) = .empty;
    for (candidates) |candidate| {
        if (!inTestBody(ranges, @intCast(candidate.span.byte_start))) try out.append(arena, candidate);
    }
    return out.toOwnedSlice(arena);
}
