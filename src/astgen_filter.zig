// Layer: deterministic_core
//
// AstGen pre-filter for candidates that can never compile
// (docs/MUTATOR_SPEC.md "Uncompilable candidates").
//
// Three control-flow operators replace an expression or a block with
// `unreachable` or `{}`:
//
//   optional_orelse_unreachable   `a orelse fallback`      -> `a orelse unreachable`
//   error_catch_unreachable       `x catch |e| handle(e)`  -> `x catch unreachable`
//   errdefer_remove               `errdefer gpa.free(buf)` -> `errdefer {}`
//
// The replaced text is sometimes the ONLY use of a parameter, capture, block
// label or local, and Zig rejects an unused one (or a `var` that is no longer
// mutated) in AstGen, before any semantic analysis. Such a mutant is a
// guaranteed `compile_error`: it costs a workspace copy and a compiler run and
// says nothing about the tests. On the Zig standard library about 3% of the
// candidates of these operators are of this kind; the other operators swap one
// operator or literal for another and produced none.
//
// So each candidate of these operators is applied in memory and lowered with
// the same `std.zig.AstGen` the compiler uses; a candidate whose mutated file
// no longer lowers is dropped at generation, for `run` and `list-mutants` alike.
// A file that does not lower even unmutated is left alone: the failure is then
// no evidence about the mutation.
//
// Lowering the whole mutated file per candidate cost (candidates x file size):
// 42 s for a 1.25 MB file with 2,000 fallbacks. AstGen lowers each top-level
// declaration on its own; what one declaration's lowering can see of the rest
// of the file is only the file's set of declaration names (an identifier must
// resolve, and a local must not shadow one). So once the whole file is known to
// lower, a candidate is checked by lowering just its enclosing top-level
// declaration, mutated, next to a one-line stand-in (`const name = 0;`) for
// every other top-level declaration whose name the declaration mentions. The
// verdict is the whole file's: the other declarations lower unchanged, and the
// mutated one sees the same names. If the unmutated declaration does not lower
// that way (a case the stand-ins do not model), the candidate falls back to
// lowering the whole mutated file.
//
// Parsing and lowering recurse once per expression level, so they run on a
// large stack (`ast_backend.runOnLargeStack`); a file over the backend's depth
// limit keeps its candidates unchecked, as `ast_backend.parse` refuses it anyway.
//
// Pure: in-memory parse and lowering only. No I/O, no `zig` process.
const std = @import("std");
const mutant = @import("mutant.zig");
const ast_backend = @import("ast_backend.zig");
const optional = @import("mutators/optional.zig");
const error_path = @import("mutators/error_path.zig");

const Ast = std.zig.Ast;

/// The operators whose candidates are checked. Kept to the operators that can
/// orphan a name: checking every candidate would multiply generation time by
/// the candidate count for no dropped mutant.
pub const checked_operators = [_][]const u8{
    optional.operator_orelse_unreachable,
    error_path.operator_catch_unreachable,
    error_path.operator_errdefer_remove,
};

pub fn isCheckedOperator(operator: []const u8) bool {
    for (checked_operators) |name| {
        if (std.mem.eql(u8, name, operator)) return true;
    }
    return false;
}

/// Whether `source` parses and lowers to ZIR without a compile error -- what
/// `zig ast-check` reports. Allocates only from `gpa`; pass an arena. Runs on a
/// large stack; a source over the AST backend's depth limits does not pass.
pub fn sourcePasses(gpa: std.mem.Allocator, source: []const u8) std.mem.Allocator.Error!bool {
    const owned = try gpa.dupeSentinel(u8, source, 0);
    const bound = switch (ast_backend.scanDepth(owned)) {
        .hit => return false,
        .bound => |bound| bound,
    };
    return ast_backend.runOnLargeStack(bound, lowers, .{ gpa, owned });
}

fn lowers(gpa: std.mem.Allocator, source: [:0]const u8) std.mem.Allocator.Error!bool {
    const tree = try Ast.parse(gpa, source, .{ .mode = .zig });
    // AstGen requires an error-free tree.
    if (tree.errors.len != 0) return false;
    return treeLowers(gpa, tree);
}

fn treeLowers(gpa: std.mem.Allocator, tree: Ast) std.mem.Allocator.Error!bool {
    const code = try std.zig.AstGen.generate(gpa, tree);
    return !(code.loweringFailed() or code.hasCompileErrors());
}

/// Whether `text` names anything that could be left without a use: an
/// identifier that is not a field name (`.len`, `error.Full`, an enum literal).
/// This is what a parameter, capture, local or label reference looks like
/// (`fallback`, `err`, `break :blk`). Replacing text that names nothing cannot
/// orphan a name, so such a candidate needs no lowering -- on the standard
/// library that is nearly half of them (`orelse return null`, `catch return
/// error.Invalid`, `orelse 0`), and none of those was uncompilable.
/// Primitives (`null`, `true`, `u8`, ...) are identifiers to the tokenizer but
/// can never be a local, so they do not count. Conservative otherwise: a
/// file-scope name counts as a name.
pub fn namesSomething(scratch: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!bool {
    const owned = try scratch.dupeSentinel(u8, text, 0);
    var tokenizer = std.zig.Tokenizer.init(owned);
    var previous: std.zig.Token.Tag = .invalid;
    while (true) {
        const token = tokenizer.next();
        switch (token.tag) {
            .eof => return false,
            .identifier => {
                const name = owned[token.loc.start..token.loc.end];
                if (previous != .period and !std.zig.primitives.isPrimitive(name)) return true;
            },
            else => {},
        }
        previous = token.tag;
    }
}

/// `source` with `[start, end)` replaced by `replacement`, null-terminated.
fn spliced(scratch: std.mem.Allocator, source: []const u8, start: usize, end: usize, replacement: []const u8) std.mem.Allocator.Error![:0]u8 {
    const out = try scratch.allocSentinel(u8, start + replacement.len + (source.len - end), 0);
    @memcpy(out[0..start], source[0..start]);
    @memcpy(out[start..][0..replacement.len], replacement);
    @memcpy(out[start + replacement.len ..], source[end..]);
    return out;
}

/// A top-level member of a file: its source text (through a trailing `;` or
/// `,`) and the name it declares, if any.
const Member = struct {
    start: u32,
    end: u32,
    /// The name token's text as written (`foo` or `@"foo"`); null for a test,
    /// a `comptime` block or a field, which declare no name in the namespace.
    name_token: ?[]const u8,
    /// A container field with no `,` of its own (the last member before the
    /// declarations): the stand-ins after it need one.
    needs_comma: bool,
    /// Whether the unmutated member lowers next to its stand-ins; computed on
    /// first need.
    reduced_ok: ?bool = null,
};

/// What `dropUncompilable` knows about one file. Built on the first checked
/// candidate of the file that names something.
const FileState = struct {
    source: []const u8,
    /// Whether the unmutated file lowers. A file that does not keeps all its
    /// candidates; so does a file over the depth limits (`lowerable` false).
    lowerable: bool,
    tree: Ast = undefined,
    members: []Member = &.{},
    /// Top-level declaration name -> index into `members`.
    names: std.StringHashMapUnmanaged(u32) = .empty,
};

/// The identifier `text` (`foo` or `@"foo"`) names, as AstGen resolves it.
fn identifierName(scratch: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    if (text.len < 3 or text[0] != '@') return text;
    return std.zig.string_literal.parseAlloc(scratch, text[1..]) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // A malformed quoted identifier never reaches here: the file parsed.
        else => text,
    };
}

fn tokenEnd(tree: Ast, token: Ast.TokenIndex) u32 {
    return tree.tokenStart(token) + @as(u32, @intCast(tree.tokenSlice(token).len));
}

fn buildFileState(arena: std.mem.Allocator, source: []const u8) std.mem.Allocator.Error!FileState {
    const owned = try arena.dupeSentinel(u8, source, 0);
    if (ast_backend.depthLimitHit(owned) != null) return .{ .source = source, .lowerable = false };
    const tree = try Ast.parse(arena, owned, .{ .mode = .zig });
    if (tree.errors.len != 0 or !(try treeLowers(arena, tree))) return .{ .source = source, .lowerable = false };

    const token_tags = tree.tokens.items(.tag);
    const decls = tree.rootDecls();
    const members = try arena.alloc(Member, decls.len);
    var names: std.StringHashMapUnmanaged(u32) = .empty;
    for (decls, members, 0..) |decl, *member, i| {
        var last = tree.lastToken(decl);
        if (last + 1 < token_tags.len and (token_tags[last + 1] == .semicolon or token_tags[last + 1] == .comma)) last += 1;
        var buffer: [1]Ast.Node.Index = undefined;
        const name_tok: ?Ast.TokenIndex = if (tree.fullVarDecl(decl)) |var_decl|
            var_decl.ast.mut_token + 1
        else if (tree.fullFnProto(&buffer, decl)) |proto|
            proto.name_token
        else
            null;
        const is_field = switch (tree.nodeTag(decl)) {
            .container_field, .container_field_init, .container_field_align => true,
            else => false,
        };
        member.* = .{
            .start = tree.tokenStart(tree.firstToken(decl)),
            .end = tokenEnd(tree, last),
            .name_token = if (name_tok) |t| tree.tokenSlice(t) else null,
            .needs_comma = is_field and token_tags[last] != .comma,
        };
        if (member.name_token) |text| try names.put(arena, try identifierName(arena, text), @intCast(i));
    }
    return .{ .source = source, .lowerable = true, .tree = tree, .members = members, .names = names };
}

/// Index of the top-level member whose text holds `[start, end)`, or null.
fn memberHolding(members: []const Member, start: u64, end: u64) ?usize {
    var lo: usize = 0;
    var hi: usize = members.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (members[mid].end <= start) lo = mid + 1 else hi = mid;
    }
    if (lo < members.len and members[lo].start <= start and end <= members[lo].end) return lo;
    return null;
}

/// Whether member `index` of `state`, with `[start, end)` (file offsets inside
/// it) replaced by `replacement`, lowers next to a stand-in for every other
/// top-level declaration it mentions.
fn reducedLowers(
    scratch: std.mem.Allocator,
    state: *const FileState,
    index: usize,
    start: usize,
    end: usize,
    replacement: []const u8,
) std.mem.Allocator.Error!bool {
    const member = state.members[index];
    const tree = state.tree;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(scratch, state.source[member.start..start]);
    try out.appendSlice(scratch, replacement);
    try out.appendSlice(scratch, state.source[end..member.end]);
    try out.appendSlice(scratch, if (member.needs_comma) ",\n" else "\n");

    // One stand-in per other declaration whose name appears as an identifier
    // in the member: that is every name AstGen can resolve, or test a local
    // against, while lowering it.
    var stubbed: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const token_tags = tree.tokens.items(.tag);
    var token = tree.firstToken(state.tree.rootDecls()[index]);
    while (token < token_tags.len and tree.tokenStart(token) < member.end) : (token += 1) {
        if (token_tags[token] != .identifier) continue;
        const name = try identifierName(scratch, tree.tokenSlice(token));
        const other = state.names.get(name) orelse continue;
        if (other == index) continue;
        const gop = try stubbed.getOrPut(scratch, other);
        if (gop.found_existing) continue;
        try out.print(scratch, "const {s} = 0;\n", .{state.members[other].name_token.?});
    }
    return lowers(scratch, try out.toOwnedSliceSentinel(scratch, 0));
}

/// Whether the file of `state` with `candidate` applied still lowers.
fn candidateLowers(scratch: std.mem.Allocator, state: *FileState, candidate: mutant.Mutant) std.mem.Allocator.Error!bool {
    const start: usize = @intCast(candidate.span.byte_start);
    const end: usize = @intCast(candidate.span.byte_end);
    if (memberHolding(state.members, start, end)) |index| {
        const member = &state.members[index];
        const reduced_ok = member.reduced_ok orelse blk: {
            const ok = try reducedLowers(scratch, state, index, member.start, member.start, "");
            member.reduced_ok = ok;
            break :blk ok;
        };
        if (reduced_ok) return reducedLowers(scratch, state, index, start, end, candidate.replacement);
    }
    return lowers(scratch, try spliced(scratch, state.source, start, end, candidate.replacement));
}

/// One source file as `dropUncompilable` sees it.
const SourceFile = struct { path: []const u8, source: []const u8 };

/// Drop every candidate of a checked operator whose mutated file no longer
/// lowers, keeping the input order. `files` is any slice whose elements have
/// `path` and `source` fields (the commands' `FileSource` types). Deterministic:
/// the verdict depends only on the source bytes and the candidate. Runs on a
/// large stack (`ast_backend.runOnLargeStack`).
pub fn dropUncompilable(arena: std.mem.Allocator, candidates: []const mutant.Mutant, files: anytype) std.mem.Allocator.Error![]mutant.Mutant {
    var checked_files: std.StringHashMapUnmanaged(void) = .empty;
    for (candidates) |c| {
        if (isCheckedOperator(c.operator)) try checked_files.put(arena, c.file, {});
    }
    if (checked_files.count() == 0) return arena.dupe(mutant.Mutant, candidates);
    // The deepest file a check may lower decides whether the caller's stack
    // would do if the large-stack thread cannot be started.
    const sources = try arena.alloc(SourceFile, files.len);
    var bound: u32 = 0;
    for (files, sources) |f, *s| {
        s.* = .{ .path = f.path, .source = f.source };
        if (!checked_files.contains(f.path)) continue;
        const owned = try arena.dupeSentinel(u8, f.source, 0);
        bound = @max(bound, ast_backend.depthBound(owned));
        arena.free(owned);
    }
    return ast_backend.runOnLargeStack(bound, dropUncompilableImpl, .{ arena, candidates, sources });
}

fn dropUncompilableImpl(arena: std.mem.Allocator, candidates: []const mutant.Mutant, files: []const SourceFile) std.mem.Allocator.Error![]mutant.Mutant {
    var kept: std.ArrayList(mutant.Mutant) = .empty;
    try kept.ensureTotalCapacity(arena, candidates.len);

    var sources = std.StringHashMap([]const u8).init(arena);
    for (files) |f| try sources.put(f.path, f.source);
    // Per file: its parse, declarations and baseline verdict. Built on first need.
    var states = std.StringHashMap(FileState).init(arena);

    // Each check parses and lowers one declaration (or, as a fallback, a whole
    // file). Reusing one scratch arena keeps the peak at a single check instead
    // of the sum over all candidates.
    var scratch_state = std.heap.ArenaAllocator.init(arena);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    for (candidates) |c| {
        if (!isCheckedOperator(c.operator)) {
            kept.appendAssumeCapacity(c);
            continue;
        }
        const source = sources.get(c.file) orelse {
            kept.appendAssumeCapacity(c);
            continue;
        };
        _ = scratch_state.reset(.retain_capacity);
        if (!(try namesSomething(scratch, c.original))) {
            kept.appendAssumeCapacity(c);
            continue;
        }
        const gop = try states.getOrPut(c.file);
        if (!gop.found_existing) gop.value_ptr.* = try buildFileState(arena, source);
        const state = gop.value_ptr;
        // A span outside the file is the patch validator's to report, not ours.
        if (!state.lowerable or c.span.byte_start > c.span.byte_end or c.span.byte_end > source.len) {
            kept.appendAssumeCapacity(c);
            continue;
        }
        _ = scratch_state.reset(.retain_capacity);
        if (try candidateLowers(scratch, state, c)) kept.appendAssumeCapacity(c);
    }
    return kept.toOwnedSlice(arena);
}
