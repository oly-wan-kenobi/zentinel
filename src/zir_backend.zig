// Layer: deterministic_core
//
// Experimental ZIR backend prototype (docs/ZIR_BACKEND.md). The ZIR backend is
// disabled by default and reachable only through explicit config or CLI opt-in.
// The ZIR backend really lowers each source file to ZIR via `std.zig.AstGen`
// (`fromTree`/`listFromTrees`) and recognizes binary-operator mutation sites --
// comparison, short-circuit logical, and arithmetic -- from the instructions ZIR
// emits, mapping each back to its exact AST node and tagging it `backend = .zir`,
// `backend_stability = .experimental`. There is one code path: the legacy relabel
// adapter has been retired. Operators ZIR does not represent as a single
// instruction (literal and control-flow rewrites) are NOT emitted as mutants; they
// become out-of-report backend diagnostics so they never affect mutation score,
// survivor counts, or report v1 fields. Post-Sema (AIR) semantic analysis is out of
// scope here: report v1 stays closed. At CLI runtime the unsupported evidence is
// surfaced as stderr `note[...]` lines (src/cli.zig); the schema-versioned
// diagnostics artifact (`diagnosticsToJson` -> zentinel.experimental_backend_diagnostics.v1)
// is defined and tested but writing it to disk is not yet implemented.
// Targets the pinned Zig (zig_version.supported_version); the version-coupled `src_node` decoding is guarded by
// `toolchainSupported` -- `listFromTrees` declines (error.UnsupportedZigVersion) on
// any other toolchain. `fromTree` resolves instructions to distinct AST nodes by
// maximum bipartite matching (`matchInstructions`), so it recovers every site
// over `src/` (ZIR == AST); `differentialOracle` cross-checks ZIR against the AST
// recognizers and a test sweeps it over the tree to keep that parity honest.
const std = @import("std");
const mutant = @import("mutant.zig");
const config = @import("config.zig");
const ast_backend = @import("ast_backend.zig");
const source_map = @import("source_map.zig");
const run_command = @import("run_command.zig");
const zig_version = @import("zig_version.zig");
const optional = @import("mutators/optional.zig");
const logical = @import("mutators/logical.zig");

/// Internal deterministic backend contract string for the experimental ZIR
/// prototype under the pinned Zig. It participates in durable identity (so a ZIR
/// candidate never collides with the AST candidate at the same span) and is
/// distinct from `mutant.ast_backend_version`.
pub const backend_version = "zir.v1.zig-" ++ zig_version.supported_version;

/// Out-of-report backend diagnostic for a candidate the ZIR prototype cannot map
/// to an exact source span. It is never a report v1 field.
pub const Diagnostic = struct {
    code: []const u8 = "ZNTL_ZIR_UNSUPPORTED",
    file: []const u8,
    operator: []const u8,
    span_start: u64,
    span_end: u64,
    reason: []const u8,
};

pub const Result = struct {
    candidates: []const mutant.Mutant,
    diagnostics: []const Diagnostic,
};

/// Which recognizer saw a binary-operator mutation site the other missed.
/// `zir_only`: ZIR lowered a site the AST recognizers did not produce. `ast_only`:
/// the AST recognizers produced a binary-operator candidate ZIR did not lower.
pub const DivergenceSide = enum { zir_only, ast_only };

/// One `(operator, span)` the ZIR and AST binary-operator recognizers disagree on,
/// found by `differentialOracle`. It is a correctness signal about the recognizers,
/// never a mutant and never a report v1 field.
pub const Divergence = struct {
    file: []const u8,
    operator: []const u8,
    span_start: u64,
    span_end: u64,
    side: DivergenceSide,
};

// --- Real ZIR lowering -------------------------------------------
//
// `fromTree` lowers the source to ZIR via `std.zig.AstGen` and recognizes
// binary-operator mutation sites from the instructions ZIR emits -- `cmp_*`,
// `bool_br_and`/`bool_br_or`, and `add`/`sub`/`mul`/`div` -- mapping each back to
// its exact AST node. Candidate metadata mirrors the AST recognizers
// (src/mutators/{comparison,logical,arithmetic}.zig) so the two backends stay in
// differential parity -- the zir_backend parity test pins this. ZIR's real
// contributions: dropping AstGen-injected operators (for-bounds, switch ranges)
// that have no source operator, and comptime-context-aware `expected_compile`.
// Source mapping: `pl_node.src_node` is an offset from the enclosing declaration
// node, so the operator node `n` is the one whose `n - off` is itself a decl base
// (innermost wins); injected operators resolve to none.

pub const FromTreeError = error{BackendParseError} || std.mem.Allocator.Error;

/// The single AST node tag a recognized ZIR instruction maps back to. `cmp_*`
/// (comparison operators) and `bool_br_and`/`bool_br_or` (short-circuit `and`/`or`)
/// all carry a decl-relative `pl_node.src_node`, so the source node is recovered the
/// same way for every supported operator. (Boolean literals are intentionally absent:
/// `true`/`false` lower to operand refs, not instructions -- see listFromTrees.)
fn expectedAstTag(t: std.zig.Zir.Inst.Tag) ?std.zig.Ast.Node.Tag {
    return switch (t) {
        .cmp_eq => .equal_equal,
        .cmp_neq => .bang_equal,
        .cmp_lt => .less_than,
        .cmp_lte => .less_or_equal,
        .cmp_gt => .greater_than,
        .cmp_gte => .greater_or_equal,
        .bool_br_and => .bool_and,
        .bool_br_or => .bool_or,
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .div => .div,
        else => null,
    };
}

/// AST node tags AstGen always uses as a source baseline (`GenZir.src_baseline`),
/// which a `pl_node.src_node` offset is measured from. Baselines that depend on
/// a node's position rather than its tag -- a container-level `comptime` block,
/// a container's first field, its backing/tag type argument -- are added by
/// `markContainerBaselines`.
fn isDeclBase(t: std.zig.Ast.Node.Tag) bool {
    return switch (t) {
        .root,
        .fn_proto_simple,
        .fn_proto_multi,
        .fn_proto_one,
        .fn_proto,
        .fn_decl,
        .container_decl,
        .container_decl_trailing,
        .container_decl_two,
        .container_decl_two_trailing,
        .container_decl_arg,
        .container_decl_arg_trailing,
        .tagged_union,
        .tagged_union_trailing,
        .tagged_union_two,
        .tagged_union_two_trailing,
        .tagged_union_enum_tag,
        .tagged_union_enum_tag_trailing,
        .test_decl,
        .simple_var_decl,
        .aligned_var_decl,
        .local_var_decl,
        .global_var_decl,
        => true,
        else => false,
    };
}

fn nodeIndex(node: std.zig.Ast.Node.Index) usize {
    return @intCast(@backingInt(node));
}

/// Mark the position-dependent baselines of one container's member list
/// (std.zig.AstGen, pinned Zig): every container-level `comptime` block is its
/// own baseline, and the FIRST field is the baseline for the type, alignment
/// and default-value expressions of ALL the container's fields. Records the
/// comptime-block members in `comptime_members` (they are comptime-evaluated
/// by definition, with no `block_comptime` instruction to confirm them).
fn markMemberBaselines(
    arena: std.mem.Allocator,
    tree: std.zig.Ast,
    members: []const std.zig.Ast.Node.Index,
    is_base: []bool,
    comptime_members: *std.ArrayList(std.zig.Ast.Node.Index),
) std.mem.Allocator.Error!void {
    var seen_field = false;
    for (members) |member| {
        switch (tree.nodeTag(member)) {
            .@"comptime" => {
                is_base[nodeIndex(member)] = true;
                try comptime_members.append(arena, member);
            },
            .container_field_init, .container_field_align, .container_field => {
                if (seen_field) continue;
                seen_field = true;
                is_base[nodeIndex(member)] = true;
            },
            else => {},
        }
    }
}

/// Complete `is_base` with the baselines `isDeclBase` cannot know from a tag
/// alone, for the file root and every container declaration: see
/// `markMemberBaselines`, plus the container's argument node (a packed struct's
/// backing integer, an enum's or union's tag type), which is the baseline for
/// that one expression. Without these, an operator in a field default
/// (`x: u32 = 1 + 2`), a field type (`[n - 1]u8`) or a container-level
/// `comptime { ... }` block resolved to no source node and was dropped as if it
/// were compiler-injected.
fn markContainerBaselines(
    arena: std.mem.Allocator,
    tree: std.zig.Ast,
    is_base: []bool,
    comptime_members: *std.ArrayList(std.zig.Ast.Node.Index),
) std.mem.Allocator.Error!void {
    try markMemberBaselines(arena, tree, tree.rootDecls(), is_base, comptime_members);
    var buf: [2]std.zig.Ast.Node.Index = undefined;
    var n: u32 = 0;
    while (n < tree.nodes.len) : (n += 1) {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(n));
        const decl = tree.fullContainerDecl(&buf, node) orelse continue;
        if (decl.ast.arg.unwrap()) |arg| is_base[nodeIndex(arg)] = true;
        try markMemberBaselines(arena, tree, decl.ast.members, is_base, comptime_members);
    }
}

fn nodeByteRange(tree: std.zig.Ast, node: std.zig.Ast.Node.Index) ByteRange {
    const first = tree.tokenStart(tree.firstToken(node));
    const last_tok = tree.lastToken(node);
    const end = tree.tokenStart(last_tok) + @as(u32, @intCast(tree.tokenSlice(last_tok).len));
    return .{ .start = first, .end = end };
}

/// A recognized binary-operator instruction and the decl-relative offset its source
/// node sits at (`expectedAstTag(t)` gave `want`).
const RecognizedInst = struct {
    inst: u32,
    want: std.zig.Ast.Node.Tag,
    off: i32,
};

/// Result of the maximum bipartite matching, parallel to the `recognized` list.
const Matching = struct {
    /// The AST node each recognized instruction is matched to, or null if unmatched.
    match_inst: []const ?u32,
    /// Whether the instruction had any candidate node (false = AstGen-injected).
    had_candidates: []const bool,
};

/// Kuhn's augmenting-path bipartite matcher: recognized instructions (left) to their
/// candidate AST nodes (right). `adj[ri]` lists candidate nodes for instruction `ri`;
/// `match_node[n]` is the instruction currently matched to node `n`.
const BipartiteMatcher = struct {
    adj: []const []const u32,
    match_node: []?u32,
    visited: []bool,

    fn augment(self: *BipartiteMatcher, ri: u32) bool {
        for (self.adj[ri]) |n| {
            if (self.visited[n]) continue;
            self.visited[n] = true;
            if (self.match_node[n] == null or self.augment(self.match_node[n].?)) {
                self.match_node[n] = ri;
                return true;
            }
        }
        return false;
    }
};

/// Resolve every recognized instruction to a DISTINCT source AST node via maximum
/// bipartite matching, maximizing the source sites recovered. An edge
/// (instruction, node) exists when `node`'s tag is the instruction's `want` and
/// `node - off` is a declaration base. This dominates the greedy claim-aware pass:
/// where greedy could strand a site by taking a higher-base node a later instruction
/// needed, the augmenting search re-routes the earlier instruction. Each node is reached
/// by at most one instruction (a bijection over matched nodes); over `src/` this recovers
/// every site (ZIR == AST, gap 0). Unmatched instructions with candidates are surplus
/// lowerings, not lost sites. The decl-relative offset is still version-coupled, hence
/// the 3a version guard remains.
fn matchInstructions(
    arena: std.mem.Allocator,
    tree: std.zig.Ast,
    is_base: []const bool,
    recognized: []const RecognizedInst,
    node_count: i64,
) std.mem.Allocator.Error!Matching {
    const node_tags = tree.nodes.items(.tag);
    // Pre-index nodes by tag ONCE, in ascending node order, so the adjacency build
    // below visits only nodes of the instruction's `want` tag -- O(N + total
    // candidates) instead of O(R*N) (rescanning every node per recognized
    // instruction). Buckets preserve ascending node index, so each adjacency list
    // (and therefore the matching result) is byte-identical to the prior full scan.
    var by_tag = std.AutoHashMap(std.zig.Ast.Node.Tag, std.ArrayList(u32)).init(arena);
    {
        var n: u32 = 0;
        while (n < node_count) : (n += 1) {
            const gop = try by_tag.getOrPut(node_tags[n]);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(arena, n);
        }
    }

    const adj = try arena.alloc([]const u32, recognized.len);
    const had_candidates = try arena.alloc(bool, recognized.len);
    for (recognized, 0..) |r, ri| {
        var cands: std.ArrayList(u32) = .empty;
        if (by_tag.get(r.want)) |bucket| {
            for (bucket.items) |n| {
                const base: i64 = @as(i64, n) - r.off;
                if (base < 0 or base >= node_count) continue;
                if (!is_base[@intCast(base)]) continue;
                try cands.append(arena, n);
            }
        }
        adj[ri] = try cands.toOwnedSlice(arena);
        had_candidates[ri] = adj[ri].len > 0;
    }

    const match_node = try arena.alloc(?u32, @intCast(node_count));
    @memset(match_node, null);
    const visited = try arena.alloc(bool, @intCast(node_count));
    var matcher = BipartiteMatcher{ .adj = adj, .match_node = match_node, .visited = visited };
    for (0..recognized.len) |ri| {
        @memset(visited, false);
        _ = matcher.augment(@intCast(ri));
    }

    const match_inst = try arena.alloc(?u32, recognized.len);
    @memset(match_inst, null);
    for (match_node, 0..) |mi, n| {
        if (mi) |ri| match_inst[ri] = @intCast(n);
    }
    return .{ .match_inst = match_inst, .had_candidates = had_candidates };
}

/// A half-open source byte range `[start, end)`.
const ByteRange = struct { start: u32, end: u32 };

/// Source byte-spans of the `comptime { ... }` regions in `tree`, confirmed against
/// the ZIR `block_comptime` instructions AstGen emits for comptime-forced code. This
/// is the one comptime signal recoverable in process from the public `Zir`: the AST
/// records the `comptime` keyword, but only AstGen decides which regions it actually
/// comptime-forces.
///
/// A `block_comptime`'s `src_node` is a decl-relative offset, like every `pl_node`.
/// Rather than resolve each instruction to a single node -- which mis-resolves when
/// two comptime blocks share an offset, since the innermost-base heuristic collapses
/// them onto one node -- we enumerate the unambiguous `.@"comptime"` AST nodes and
/// confirm each: a node is comptime-forced iff some `block_comptime` offset places it
/// on a declaration base. Same-offset blocks are then each confirmed independently.
///
/// Out of scope (left at the AST recognizers' runtime-context bucket): implicit
/// comptime contexts (container const initializers, array lengths) emit no
/// `block_comptime`, and the `comptime var` / inherited-comptime-block forms anchor
/// `block_comptime` to a non-`.@"comptime"` node. A missed region only forgoes the
/// refinement; it never mislabels a runtime site.
fn comptimeBlockSpans(
    arena: std.mem.Allocator,
    tree: std.zig.Ast,
    is_base: []const bool,
    inst_tags: []const std.zig.Zir.Inst.Tag,
    inst_datas: []const std.zig.Zir.Inst.Data,
    node_count: i64,
) std.mem.Allocator.Error![]ByteRange {
    var spans: std.ArrayList(ByteRange) = .empty;

    // Decl-relative offsets carried by the ZIR block_comptime instructions.
    var offsets: std.ArrayList(i32) = .empty;
    for (inst_tags, 0..) |t, i| {
        if (t == .block_comptime) try offsets.append(arena, @backingInt(inst_datas[i].pl_node.src_node));
    }
    if (offsets.items.len == 0) return spans.toOwnedSlice(arena);

    const node_tags = tree.nodes.items(.tag);
    var n: u32 = 0;
    while (n < node_count) : (n += 1) {
        if (node_tags[n] != .@"comptime") continue;
        // Confirm against ZIR: some block_comptime offset must place this comptime
        // node on a declaration base (the offsets are measured from the decl base).
        var confirmed = false;
        for (offsets.items) |off| {
            const base: i64 = @as(i64, n) - off;
            if (base >= 0 and base < node_count and is_base[@intCast(base)]) {
                confirmed = true;
                break;
            }
        }
        if (!confirmed) continue;
        const ni: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(n));
        try spans.append(arena, nodeByteRange(tree, ni));
    }
    return spans.toOwnedSlice(arena);
}

/// True when source byte `byte` falls inside any comptime block span.
fn inComptimeSpan(spans: []const ByteRange, byte: u32) bool {
    for (spans) |s| {
        if (byte >= s.start and byte < s.end) return true;
    }
    return false;
}

/// Comptime evaluation is strict: a binary-operator swap that compiles at runtime can
/// surface a *compile* error when comptime-evaluated (a `@compileError` path, a
/// comptime-only bound, or a comptime type mismatch the runtime path would defer), so
/// a `.compiles` site is downgraded to `.may_fail` inside a comptime block. Already
/// uncertain buckets (arithmetic's `.may_fail`, and `.must_fail`) are left unchanged.
fn comptimeAwareCompile(e: mutant.ExpectedCompile) mutant.ExpectedCompile {
    return switch (e) {
        .compiles => .may_fail,
        .may_fail => .may_fail,
        .must_fail => .must_fail,
    };
}

// Operator metadata mirrored from src/mutators/comparison.zig and logical.zig (files
// this task may not modify). The parity test guarantees these stay equivalent to the
// AST recognizers; a drift surfaces as a parity failure, not a silent divergence.
const equality_risks = [_][]const u8{
    "values known to differ in all tests",
    "dead branches",
    "comparisons guarded by identical previous checks",
};
const boundary_risks = [_][]const u8{
    "missing exact-boundary inputs",
    "floating-point NaN behavior",
    "values constrained away from boundary",
};
const logical_risks = [_][]const u8{
    "one operand constant",
    "guards where later code makes branches equivalent",
    "tests not covering short-circuit side effects",
};
// Arithmetic carries no equivalent_risks and `expected_compile = .may_fail` (an
// unsigned/comptime swap can fail to compile without type info) -- mirrored from
// src/mutators/arithmetic.zig, unlike comparison/logical which `.compiles`.
const no_risks = [_][]const u8{};
const Mutation = struct {
    operator: []const u8,
    replacement: []const u8,
    risks: []const []const u8,
    expected_compile: mutant.ExpectedCompile,
};

fn mutationFor(tag: std.zig.Ast.Node.Tag) ?Mutation {
    return switch (tag) {
        .equal_equal => .{ .operator = "equality_swap", .replacement = "!=", .risks = &equality_risks, .expected_compile = .compiles },
        .bang_equal => .{ .operator = "equality_swap", .replacement = "==", .risks = &equality_risks, .expected_compile = .compiles },
        .less_than => .{ .operator = "comparison_boundary", .replacement = "<=", .risks = &boundary_risks, .expected_compile = .compiles },
        .less_or_equal => .{ .operator = "comparison_boundary", .replacement = "<", .risks = &boundary_risks, .expected_compile = .compiles },
        .greater_than => .{ .operator = "comparison_boundary", .replacement = ">=", .risks = &boundary_risks, .expected_compile = .compiles },
        .greater_or_equal => .{ .operator = "comparison_boundary", .replacement = ">", .risks = &boundary_risks, .expected_compile = .compiles },
        .bool_and => .{ .operator = "logical_and_or", .replacement = "or", .risks = &logical_risks, .expected_compile = .compiles },
        .bool_or => .{ .operator = "logical_and_or", .replacement = "and", .risks = &logical_risks, .expected_compile = .compiles },
        .add => .{ .operator = "arithmetic_add_sub", .replacement = "-", .risks = &no_risks, .expected_compile = .may_fail },
        .sub => .{ .operator = "arithmetic_add_sub", .replacement = "+", .risks = &no_risks, .expected_compile = .may_fail },
        .mul => .{ .operator = "arithmetic_mul_div", .replacement = "/", .risks = &no_risks, .expected_compile = .may_fail },
        .div => .{ .operator = "arithmetic_mul_div", .replacement = "*", .risks = &no_risks, .expected_compile = .may_fail },
        else => null,
    };
}

/// Lower `source` to ZIR and emit the experimental ZIR candidate set for the
/// binary-operator mutations ZIR represents as a single instruction: comparison
/// (`equality_swap`, `comparison_boundary`), short-circuit logical (`logical_and_or`),
/// and arithmetic (`arithmetic_add_sub`, `arithmetic_mul_div`). Candidates are
/// byte-for-byte the AST recognizers', re-tagged `backend = .zir`; AstGen-injected
/// arithmetic/comparisons (for-bounds, array indexing, switch ranges) become
/// out-of-report diagnostics, never mutants. The one refinement over the AST set:
/// a candidate inside a `comptime { ... }` block (located via the ZIR `block_comptime`
/// instructions) carries a comptime-aware `expected_compile` -- `.compiles` is
/// downgraded to `.may_fail` because comptime evaluation is strict.
pub fn fromTree(arena: std.mem.Allocator, file: []const u8, source: []const u8) FromTreeError!Result {
    const parsed = ast_backend.parse(arena, file, source) catch return error.BackendParseError;
    if (!parsed.ok()) return error.BackendParseError;
    const tree = parsed.tree;
    const test_ranges = try ast_backend.testDeclRanges(parsed, arena);
    const node_tags = tree.nodes.items(.tag);

    const is_base = try arena.alloc(bool, tree.nodes.len);
    for (node_tags, 0..) |t, i| is_base[i] = isDeclBase(t);
    if (is_base.len > 0) is_base[0] = true; // root is always a base
    var comptime_members: std.ArrayList(std.zig.Ast.Node.Index) = .empty;
    try markContainerBaselines(arena, tree, is_base, &comptime_members);

    // AstGen records semantic errors (e.g. undeclared identifiers, type
    // mismatches) without throwing; a syntactically valid source can still lower
    // to a partial/empty ZIR instruction stream. Any compile errors make the
    // instruction set unreliable for candidate extraction, so treat them as a
    // parse failure instead of producing a wrong/different candidate set.
    // AstGen recurses once per expression level: lower on the large stack the
    // parse used (ast_backend.runOnLargeStack).
    const code = ast_backend.runOnLargeStack(parsed.depth_bound, std.zig.AstGen.generate, .{ arena, tree }) catch return error.BackendParseError;
    if (code.loweringFailed() or code.hasCompileErrors()) return error.BackendParseError;
    const inst_tags = code.instructions.items(.tag);
    const inst_datas = code.instructions.items(.data);
    const node_count: i64 = @intCast(tree.nodes.len);

    // Comptime-forced regions (from the ZIR `block_comptime` instructions): an
    // operator inside one is comptime-evaluated, where evaluation is strict.
    // A container-level `comptime { ... }` block is comptime-evaluated by
    // definition and is lowered as its own declaration body, so it is taken from
    // the AST directly.
    var comptime_span_list: std.ArrayList(ByteRange) = .empty;
    try comptime_span_list.appendSlice(arena, try comptimeBlockSpans(arena, tree, is_base, inst_tags, inst_datas, node_count));
    for (comptime_members.items) |member| try comptime_span_list.append(arena, nodeByteRange(tree, member));
    const comptime_spans = comptime_span_list.items;

    var collector = ast_backend.Collector.init(arena);
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    // AstGen-injected comparisons (for-bounds, switch ranges) have no source
    // operator and are dropped, but one span-less note per instruction floods
    // stderr on real files. Count them and emit exactly ONE aggregate diagnostic
    // after the loop instead.
    var injected_count: usize = 0;

    // Resolve recognized instructions to DISTINCT source nodes via maximum bipartite
    // matching, then emit a candidate per matched node. Maximizing the matching
    // recovers same-/cross-offset collision sites the greedy heuristic stranded.
    var recognized: std.ArrayList(RecognizedInst) = .empty;
    for (inst_tags, 0..) |t, i| {
        const want = expectedAstTag(t) orelse continue;
        try recognized.append(arena, .{
            .inst = @intCast(i),
            .want = want,
            .off = @backingInt(inst_datas[i].pl_node.src_node),
        });
    }
    const matching = try matchInstructions(arena, tree, is_base, recognized.items, node_count);
    const li = try source_map.LineIndex.init(arena, tree.source);
    var logical_ctx: ?[]logical.Context = null;

    for (recognized.items, 0..) |_, ri| {
        const n = matching.match_inst[ri] orelse {
            // Unmatched. Under a maximum matching an instruction whose candidate nodes are
            // all claimed is a SURPLUS lowering (AstGen emitted more instructions than the
            // operator has source nodes) -- its node is already mutated via another
            // instruction, so no site is lost; drop it silently. An instruction with NO
            // candidate node is AstGen-injected (for-bounds / switch range) and is the only
            // case worth an out-of-report diagnostic. (Completeness is guarded at the
            // suite level by the differential oracle and its full-tree sweep, which
            // assert ZIR == AST.) Count it here; one aggregate note is emitted below.
            if (!matching.had_candidates[ri]) injected_count += 1;
            continue;
        };
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(n));
        const mut = mutationFor(node_tags[n]) orelse continue; // matching guarantees a supported tag
        const op_tok = tree.nodeMainToken(node);
        const op_start = tree.tokenStart(op_tok);
        // Parity with the AST recognizers: skip operators inside test bodies, and
        // leave `x == null` / `null == x` (incl. `(null)`) to optional_null_check.
        // Uses the SHARED node-based recognizer so the ZIR skip side cannot disagree
        // with optional's emit side on parenthesized null operands.
        if (ast_backend.inTestBody(test_ranges, op_start)) continue;
        if (std.mem.eql(u8, mut.operator, "equality_swap")) {
            const operands = tree.nodeData(node).node_and_node;
            if (optional.isNullOperand(tree, operands[0]) or
                optional.isNullOperand(tree, operands[1])) continue;
        }
        // The edit is the operator token, except for an `and`/`or` swap that
        // needs parentheses to keep the tree's shape: that one comes from the
        // AST recognizer's own `logical.edit`, so both backends emit the same
        // span and replacement.
        var edit: logical.Edit = .{
            .start = op_start,
            .end = op_start + @as(u32, @intCast(tree.tokenSlice(op_tok).len)),
            .replacement = mut.replacement,
        };
        if (std.mem.eql(u8, mut.operator, logical.operator)) {
            if (logical_ctx == null) logical_ctx = try logical.contexts(arena, tree);
            edit = (try logical.edit(arena, tree, logical_ctx.?, node)).?;
        }
        const start_pos = li.locate(edit.start) orelse continue;
        const end_pos = li.locate(edit.end) orelse continue;
        // The one refinement ZIR adds over the AST recognizers: a site inside a
        // comptime block gets a comptime-aware `expected_compile` (strict evaluation),
        // not the AST's runtime-context bucket.
        const expected_compile = if (inComptimeSpan(comptime_spans, op_start))
            comptimeAwareCompile(mut.expected_compile)
        else
            mut.expected_compile;
        try collector.add(.{
            .id = "",
            .backend = .zir,
            .backend_version = backend_version,
            .backend_stability = .experimental,
            .operator = mut.operator,
            .operator_stability = .stable,
            .file = file,
            .span = .{
                .byte_start = edit.start,
                .byte_end = edit.end,
                .line_start = start_pos.line,
                .column_start = start_pos.column,
                .line_end = end_pos.line,
                .column_end = end_pos.column,
            },
            .original = tree.source[edit.start..edit.end],
            .replacement = edit.replacement,
            .expected_compile = expected_compile,
            .equivalent_risks = mut.risks,
        });
    }

    // One aggregate note for the dropped compiler-injected comparisons, with the
    // count embedded in the reason, instead of a span-less duplicate per instruction.
    if (injected_count > 0) {
        try diagnostics.append(arena, .{
            .file = file,
            .operator = "injected",
            .span_start = 0,
            .span_end = 0,
            .reason = try arena.print(
                "{d} ZIR instruction(s) with no source operator dropped (compiler-injected bounds/range checks)",
                .{injected_count},
            ),
        });
    }

    return .{
        .candidates = try collector.finish(),
        .diagnostics = try diagnostics.toOwnedSlice(arena),
    };
}

/// True when config opts the named backend into the experimental set.
pub fn backendOptedIn(cfg: config.Config, name: []const u8) bool {
    for (cfg.backend_experimental) |b| {
        if (std.mem.eql(u8, b, name)) return true;
    }
    return false;
}

pub const ListError = error{ ExperimentalBackendNotEnabled, BackendNotImplemented, BackendParseError, UnsupportedZigVersion } || std.mem.Allocator.Error;

/// 3a version guard: the ZIR path decodes `pl_node.src_node` offsets whose meaning is
/// coupled to the exact Zig version (`backend_version` embeds the pin) -- a different
/// toolchain shifts AstGen's node/instruction layout and would silently mis-resolve.
/// True only when the discovered toolchain is exactly the pinned `supported_version`;
/// `listFromTrees` declines with `error.UnsupportedZigVersion` otherwise. Pure and
/// injectable: the adapter discovers the version, this classifies it.
pub fn toolchainSupported(discovery: zig_version.Discovery) bool {
    return zig_version.classify(discovery) == .supported;
}

/// Operators the ZIR backend lowers to real candidates (those ZIR represents as a
/// single instruction): the binary-operator mutations -- comparison, short-circuit
/// logical, and arithmetic (Phases 1-3). Literal and control-flow operators are
/// AST-only by principle (see listFromTrees / docs/ZIR_BACKEND.md).
fn isZirLoweredOperator(op: []const u8) bool {
    return std.mem.eql(u8, op, "equality_swap") or
        std.mem.eql(u8, op, "comparison_boundary") or
        std.mem.eql(u8, op, "logical_and_or") or
        std.mem.eql(u8, op, "arithmetic_add_sub") or
        std.mem.eql(u8, op, "arithmetic_mul_div");
}

/// How `list-mutants` reached the ZIR backend and what it asked for.
pub const ListOptions = struct {
    /// True when the user passed `--backend zir`: the experimental CLI flag is
    /// itself the explicit opt-in (docs/CONFIG_SPEC.md, docs/ZIR_BACKEND.md).
    /// False requires `backend.experimental` to list `zir`.
    cli_opt_in: bool = false,
    /// `--operator <name>`: keep only this operator's candidates.
    operator_filter: ?[]const u8 = null,
};

/// `listFromTreesWith` with no CLI opt-in and no operator filter: the config
/// must list `zir` in `backend.experimental`.
pub fn listFromTrees(
    arena: std.mem.Allocator,
    cfg: config.Config,
    zig: zig_version.Discovery,
    files: []const run_command.FileSource,
    ast_candidates: []const mutant.Mutant,
    backend: []const u8,
) ListError!Result {
    return listFromTreesWith(arena, cfg, zig, files, ast_candidates, backend, .{});
}

/// Build the experimental ZIR listing by REALLY lowering each source file to ZIR
/// (`fromTree`), not relabeling the AST candidate set. Binary operators become
/// genuine ZIR candidates; every other AST operator and every AstGen-injected
/// instruction becomes an out-of-report diagnostic, so a previously-listed
/// operator is never silently dropped. Requires an explicit opt-in (the
/// `--backend zir` flag or `backend.experimental` listing `zir`) and the
/// discovered toolchain `zig` to be the pinned Zig version (3a
/// `toolchainSupported`). This is the path `list-mutants --backend zir` uses.
///
/// The listing honors the same selection as the stable backend: only operators
/// in `[mutators] enabled` are listed, narrowed by `options.operator_filter`.
/// `ast_candidates` is the AST listing for the same selection; it is the
/// reference the ZIR set is checked against, so a site the AST backend lists
/// and ZIR did not recover is reported as a diagnostic, never dropped silently.
/// A file AstGen rejects (a semantic error such as an unused local) yields a
/// diagnostic naming it and no ZIR candidates, and the other files still list.
pub fn listFromTreesWith(
    arena: std.mem.Allocator,
    cfg: config.Config,
    zig: zig_version.Discovery,
    files: []const run_command.FileSource,
    ast_candidates: []const mutant.Mutant,
    backend: []const u8,
    options: ListOptions,
) ListError!Result {
    if (!std.mem.eql(u8, backend, "zir")) return error.BackendNotImplemented;
    if (!options.cli_opt_in and !backendOptedIn(cfg, "zir")) return error.ExperimentalBackendNotEnabled;
    // 3a: the version-coupled src_node decoding only holds on the pinned toolchain.
    if (!toolchainSupported(zig)) return error.UnsupportedZigVersion;

    var candidates: std.ArrayList(mutant.Mutant) = .empty;
    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    // Files AstGen rejected: their one "lowering failed" note already explains
    // every missing site, so they are skipped by the gap check below.
    var unlowered: std.ArrayList([]const u8) = .empty;
    for (files) |f| {
        const r = fromTree(arena, f.path, f.source) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BackendParseError => {
                // A file that does not even parse is a hard error (the stable
                // backend refuses it too). One that parses but that AstGen
                // rejects falls back to no ZIR candidates, with a diagnostic.
                const parsed = ast_backend.parse(arena, f.path, f.source) catch return error.BackendParseError;
                if (!parsed.ok()) return error.BackendParseError;
                try diagnostics.append(arena, .{
                    .file = f.path,
                    .operator = "lowering",
                    .span_start = 0,
                    .span_end = 0,
                    .reason = "ZIR lowering failed (AstGen reported compile errors); no ZIR candidates for this file",
                });
                try unlowered.append(arena, f.path);
                continue;
            },
        };
        for (r.candidates) |c| {
            if (!config.operatorEnabled(cfg, c.operator)) continue;
            if (options.operator_filter) |op| {
                if (!std.mem.eql(u8, c.operator, op)) continue;
            }
            try candidates.append(arena, c);
        }
        try diagnostics.appendSlice(arena, r.diagnostics);
    }
    // Operators the ZIR backend does not lower are surfaced as out-of-report
    // diagnostics rather than silently omitted. `boolean_literal` is a principled
    // boundary, not a TODO: `true`/`false` lower to operand refs, never ZIR
    // instructions, so it has no ZIR representation (handled by the AST backend).
    for (ast_candidates) |c| {
        if (isZirLoweredOperator(c.operator)) {
            // A lowered operator the AST backend lists at a span ZIR did not
            // recover is a source-mapping gap. Say so: the listing must never
            // be shorter than the stable one without a visible reason.
            var recovered = false;
            for (unlowered.items) |path| {
                if (std.mem.eql(u8, path, c.file)) recovered = true;
            }
            for (candidates.items) |z| {
                if (std.mem.eql(u8, z.file, c.file) and sameOperatorSpan(z, c)) {
                    recovered = true;
                    break;
                }
            }
            if (!recovered) try diagnostics.append(arena, .{
                .file = c.file,
                .operator = c.operator,
                .span_start = c.span.byte_start,
                .span_end = c.span.byte_end,
                .reason = "the AST backend lists this site but the ZIR backend did not recover it (no source mapping for its instruction)",
            });
            continue;
        }
        const reason: []const u8 = if (std.mem.eql(u8, c.operator, "boolean_literal"))
            "boolean_literal has no ZIR representation: `true`/`false` lower to operand refs (bool_true/bool_false), not instructions -- it is a lexical mutation handled by the AST backend"
        else
            "operator is not yet lowered by the ZIR backend (lowered: comparison, logical, and arithmetic operators)";
        try diagnostics.append(arena, .{
            .file = c.file,
            .operator = c.operator,
            .span_start = c.span.byte_start,
            .span_end = c.span.byte_end,
            .reason = reason,
        });
    }
    return .{
        .candidates = try mutant.sortAndDedupe(arena, candidates.items),
        .diagnostics = try diagnostics.toOwnedSlice(arena),
    };
}

/// True when two candidates name the same operator at the same byte span -- the key
/// the differential oracle compares the two recognizers on.
fn sameOperatorSpan(a: mutant.Mutant, b: mutant.Mutant) bool {
    return std.mem.eql(u8, a.operator, b.operator) and
        a.span.byte_start == b.span.byte_start and
        a.span.byte_end == b.span.byte_end;
}

fn divergenceLessThan(_: void, a: Divergence, b: Divergence) bool {
    if (a.span_start != b.span_start) return a.span_start < b.span_start;
    if (a.span_end != b.span_end) return a.span_end < b.span_end;
    return std.mem.order(u8, a.operator, b.operator) == .lt;
}

/// Differential correctness oracle: independently lower `source` to ZIR and compare the
/// binary-operator mutation set ZIR recognizes against `ast_candidates` (the AST
/// backend's candidates for the same file, narrowed to the operators ZIR lowers).
/// Every `(operator, byte_start, byte_end)` only one path recognized is returned as a
/// `Divergence`; agreement yields an empty slice. This produces NO mutants -- it is a
/// check that two independent recognizers agree, so a regression in either (an
/// AST-mutator bug, or Zig-version drift in ZIR's version-coupled `src_node` offsets)
/// surfaces as a divergence instead of a silent mutation-score change. Findings are
/// sorted by (span_start, span_end, operator) for a deterministic report.
pub fn differentialOracle(
    arena: std.mem.Allocator,
    file: []const u8,
    source: []const u8,
    ast_candidates: []const mutant.Mutant,
) FromTreeError![]Divergence {
    const zir = try fromTree(arena, file, source);
    var out: std.ArrayList(Divergence) = .empty;

    // zir_only: a site ZIR lowered with no matching AST binary-operator candidate.
    for (zir.candidates) |z| {
        var matched = false;
        for (ast_candidates) |a| {
            if (isZirLoweredOperator(a.operator) and sameOperatorSpan(z, a)) {
                matched = true;
                break;
            }
        }
        if (!matched) try out.append(arena, .{
            .file = file,
            .operator = z.operator,
            .span_start = z.span.byte_start,
            .span_end = z.span.byte_end,
            .side = .zir_only,
        });
    }

    // ast_only: an AST binary-operator candidate ZIR did not lower at that span. Only
    // operators ZIR lowers are in scope -- literal/control-flow operators legitimately
    // have no ZIR candidate (see isZirLoweredOperator) and are not divergences.
    for (ast_candidates) |a| {
        if (!isZirLoweredOperator(a.operator)) continue;
        var matched = false;
        for (zir.candidates) |z| {
            if (sameOperatorSpan(a, z)) {
                matched = true;
                break;
            }
        }
        if (!matched) try out.append(arena, .{
            .file = file,
            .operator = a.operator,
            .span_start = a.span.byte_start,
            .span_end = a.span.byte_end,
            .side = .ast_only,
        });
    }

    std.mem.sort(Divergence, out.items, {}, divergenceLessThan);
    return out.toOwnedSlice(arena);
}

/// The out-of-report diagnostics artifact (a separate schema, never report v1).
/// Intended for a future on-disk diagnostics file; that write is not yet
/// implemented -- the serializer below is ready and tested for it.
const DiagnosticsArtifact = struct {
    schema_version: []const u8 = "zentinel.experimental_backend_diagnostics.v1",
    backend: []const u8 = "zir",
    backend_stability: []const u8 = "experimental",
    zig_version: []const u8 = zig_version.supported_version,
    unsupported: []const Diagnostic,
};

/// Serialize the unsupported-operator diagnostics to deterministic JSON for the
/// out-of-report task-scoped artifact. Ready and byte-pinned by tests, but NOT
/// yet wired to an on-disk write: at CLI runtime these diagnostics are surfaced
/// as stderr `note[...]` lines, not this artifact.
pub fn diagnosticsToJson(arena: std.mem.Allocator, diagnostics: []const Diagnostic) std.mem.Allocator.Error![]u8 {
    const artifact = DiagnosticsArtifact{ .unsupported = diagnostics };
    return std.json.Stringify.valueAlloc(arena, artifact, .{ .whitespace = .indent_2 });
}

/// The human-facing stderr `note[...]` line for one out-of-report diagnostic --
/// the CLI surface for unsupported operators. Kept here (not inline in cli.zig)
/// so the note format is directly testable rather than only reachable end-to-end
/// through the binary.
pub fn renderDiagnosticNote(arena: std.mem.Allocator, d: Diagnostic) std.mem.Allocator.Error![]u8 {
    return arena.print("note[{s}]: {s} at {s}:{d}..{d} ({s})\n", .{ d.code, d.operator, d.file, d.span_start, d.span_end, d.reason });
}
