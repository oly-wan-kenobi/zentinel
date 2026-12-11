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
// Pure: in-memory parse and lowering only. No I/O, no `zig` process.
const std = @import("std");
const mutant = @import("mutant.zig");
const ast_backend = @import("ast_backend.zig");
const optional = @import("mutators/optional.zig");
const error_path = @import("mutators/error_path.zig");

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
    return lowersBounded(gpa, owned);
}

/// `lowers` on a thread whose stack is sized for `source`: parsing and
/// lowering recurse once per expression level (`ast_backend.runOnLargeStack`).
fn lowersBounded(gpa: std.mem.Allocator, source: [:0]const u8) std.mem.Allocator.Error!bool {
    const bound = switch (ast_backend.scanDepth(source)) {
        .hit => return false,
        .bound => |bound| bound,
    };
    return ast_backend.runOnLargeStack(bound, lowers, .{ gpa, source });
}

fn lowers(gpa: std.mem.Allocator, source: [:0]const u8) std.mem.Allocator.Error!bool {
    const tree = try std.zig.Ast.parse(gpa, source, .{ .mode = .zig });
    // AstGen requires an error-free tree.
    if (tree.errors.len != 0) return false;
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

/// Whether `source` with `candidate` applied still lowers.
fn mutatedPasses(scratch: std.mem.Allocator, source: []const u8, candidate: mutant.Mutant) std.mem.Allocator.Error!bool {
    const start: usize = candidate.span.byte_start;
    const end: usize = candidate.span.byte_end;
    // A span outside the file is the patch validator's to report, not ours.
    if (start > end or end > source.len) return true;

    const mutated = try scratch.allocSentinel(u8, start + candidate.replacement.len + (source.len - end), 0);
    @memcpy(mutated[0..start], source[0..start]);
    @memcpy(mutated[start..][0..candidate.replacement.len], candidate.replacement);
    @memcpy(mutated[start + candidate.replacement.len ..], source[end..]);
    return lowersBounded(scratch, mutated);
}

/// Drop every candidate of a checked operator whose mutated file no longer
/// lowers, keeping the input order. `files` is any slice whose elements have
/// `path` and `source` fields (the commands' `FileSource` types). Deterministic:
/// the verdict depends only on the source bytes and the candidate.
pub fn dropUncompilable(arena: std.mem.Allocator, candidates: []const mutant.Mutant, files: anytype) std.mem.Allocator.Error![]mutant.Mutant {
    var kept: std.ArrayList(mutant.Mutant) = .empty;
    try kept.ensureTotalCapacity(arena, candidates.len);

    var sources = std.StringHashMap([]const u8).init(arena);
    // Per file: whether the unmutated source lowers. Computed on first need.
    var baseline = std.StringHashMap(bool).init(arena);

    // Each check parses and lowers a whole file. Reusing one scratch arena keeps
    // the peak at a single check instead of the sum over all candidates.
    var scratch_state = std.heap.ArenaAllocator.init(arena);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    for (candidates) |c| {
        if (!isCheckedOperator(c.operator)) {
            kept.appendAssumeCapacity(c);
            continue;
        }
        if (sources.count() == 0) {
            for (files) |f| try sources.put(f.path, f.source);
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
        const baseline_ok = baseline.get(c.file) orelse blk: {
            _ = scratch_state.reset(.retain_capacity);
            const ok = try sourcePasses(scratch, source);
            try baseline.put(c.file, ok);
            break :blk ok;
        };
        if (!baseline_ok) {
            kept.appendAssumeCapacity(c);
            continue;
        }
        _ = scratch_state.reset(.retain_capacity);
        if (try mutatedPasses(scratch, source, c)) kept.appendAssumeCapacity(c);
    }
    return kept.toOwnedSlice(arena);
}
