// Layer: deterministic_core
//
// Deterministic doctest case extraction (docs/DOCTEST_ARCHITECTURE.md "Case
// Planning"). It groups parsed blocks into typed cases, assigns durable
// `dt_...` ids, and reports ambiguous/invalid groupings as
// ZNTL_DOCTEST_INVALID_BLOCK diagnostics. It executes nothing: no commands and
// no compiler invocations. Output is sorted and serializable for later reports.
const std = @import("std");
const block = @import("block.zig");
const case = @import("case.zig");
const parser = @import("parser.zig");
const error_codes = @import("../error_codes.zig");
const matcher = @import("matcher.zig");

pub const Diagnostic = struct {
    code: []const u8,
    message: []const u8,
    line: u32,
};

/// A doctest that cannot be executed: a malformed block or an invalid grouping.
/// It is reported as a `status = "invalid"` case carrying `code`/`message`
/// (docs/DOCTEST_SPEC.md "Invalid Doctests"), never silently dropped.
pub const InvalidCase = struct {
    case: case.Case,
    code: []const u8,
    message: []const u8,
};

pub const Extracted = struct {
    cases: []const case.Case,
    /// One entry per reported problem, sorted by line (a duplicate group lists
    /// every occurrence).
    diagnostics: []const Diagnostic,
    /// The same problems as report-ready invalid cases, one per distinct
    /// durable id, sorted like `cases`.
    invalid: []const InvalidCase = &.{},
};

/// The producer case kind a block can anchor, or null if the block is an
/// expectation/secondary block (or an unsupported standalone block).
fn producerKind(b: block.Block) ?case.CaseKind {
    return switch (b.kind) {
        .unit_test => .zig_test,
        .compile_fail => .zig_compile_fail,
        .cli => .cli,
        .config => .config,
        .config_fail => .config_fail,
        .before => .mutation,
        .none => if (b.language == .zig) .zig_compile_pass else null,
        else => null,
    };
}

/// The report kind for an invalid block. `case.kind` has no "invalid" member,
/// so an invalid entry takes the kind its fence would have produced; a block
/// that determines no producer kind (an orphan expectation block) falls back to
/// its language's producer, and to `cli` for expectation-only languages
/// (docs/DOCTEST_SPEC.md "Invalid Doctests").
fn invalidKind(b: block.Block) case.CaseKind {
    if (producerKind(b)) |k| return k;
    if (b.kind == .after) return .mutation;
    return switch (b.language) {
        .zig => .zig_compile_pass,
        .toml => .config,
        else => .cli,
    };
}

fn isExpectation(b: block.Block) bool {
    return b.kind == .expected or b.kind == .output;
}

const GroupBuilder = struct {
    kind: case.CaseKind,
    anchor_idx: usize,
    indices: std.ArrayList(usize),
    needs_after: bool,
    /// Set when the group cannot be executed; the whole group is reported as
    /// one invalid case.
    problem: ?[]const u8 = null,
};

/// Parse `source` then extract cases. Parser diagnostics are merged in.
pub fn extractSource(arena: std.mem.Allocator, file: []const u8, source: []const u8) std.mem.Allocator.Error!Extracted {
    const parsed = try parser.parse(arena, file, source);
    return extract(arena, file, parsed.blocks, parsed.diagnostics);
}

const Builder = struct {
    arena: std.mem.Allocator,
    file: []const u8,
    blocks: []const block.Block,
    diags: std.ArrayList(Diagnostic) = .empty,
    invalid: std.ArrayList(InvalidCase) = .empty,

    fn diag(self: *Builder, code: []const u8, message: []const u8, line: u32) std.mem.Allocator.Error!void {
        try self.diags.append(self.arena, .{ .code = code, .message = message, .line = line });
    }

    /// Report one standalone block as an invalid case. Its durable id hashes
    /// the raw info string and content under an `invalid:` grouping, so it can
    /// never collide with a valid case.
    fn invalidBlock(self: *Builder, idx: usize, code: []const u8, message: []const u8, with_diag: bool) std.mem.Allocator.Error!void {
        const b = self.blocks[idx];
        if (with_diag) try self.diag(code, message, b.line_start);
        const kind = invalidKind(b);
        const indices = [_]usize{idx};
        const id_arr = case.computeId(.{
            .file = self.file,
            .kind = kind,
            .label = b.case_label orelse "",
            .grouping = try self.arena.print("invalid:{s}", .{b.info}),
            .content_hash = try contentHashHex(self.arena, self.blocks, &indices),
        });
        const ref = try formatRef(self.arena, self.file, b.line_start, b.case_label);
        try self.invalid.append(self.arena, .{
            .case = .{
                .id = try self.arena.dupe(u8, &id_arr),
                .file = self.file,
                .kind = kind,
                .label = b.case_label,
                .source_ref = ref,
                .block_refs = try self.arena.dupe([]const u8, &.{ref}),
                .line_start = b.line_start,
                .line_end = b.line_end,
                .anchor_line = b.line_start,
                .block_lines = try self.arena.dupe(u32, &.{b.line_start}),
            },
            .code = code,
            .message = message,
        });
    }

    fn groupCase(self: *Builder, g: GroupBuilder) std.mem.Allocator.Error!case.Case {
        const anchor = self.blocks[g.anchor_idx];
        const grouping = try groupingMetadata(self.arena, self.blocks, g.indices.items);
        const content_hash = try contentHashHex(self.arena, self.blocks, g.indices.items);
        const id_arr = case.computeId(.{
            .file = self.file,
            .kind = g.kind,
            .label = anchor.case_label orelse "",
            .grouping = grouping,
            .content_hash = content_hash,
        });

        const refs = try self.arena.alloc([]const u8, g.indices.items.len);
        const lines = try self.arena.alloc(u32, g.indices.items.len);
        var line_end: u32 = anchor.line_end;
        for (g.indices.items, 0..) |bi, n| {
            refs[n] = try formatRef(self.arena, self.file, self.blocks[bi].line_start, self.blocks[bi].case_label);
            lines[n] = self.blocks[bi].line_start;
            line_end = @max(line_end, self.blocks[bi].line_end);
        }

        return .{
            .id = try self.arena.dupe(u8, &id_arr),
            .file = self.file,
            .kind = g.kind,
            .label = anchor.case_label,
            .source_ref = try formatRef(self.arena, self.file, anchor.line_start, anchor.case_label),
            .block_refs = refs,
            .line_start = anchor.line_start,
            .line_end = line_end,
            .anchor_line = anchor.line_start,
            .block_lines = lines,
        };
    }
};

const invalid_code = error_codes.doctest_invalid_block;

/// Diagnostic for a `json expected` block whose content is not JSON.
pub const json_expected_message = "json expected block is not valid JSON";

/// Why a producer of `kind` cannot carry an expectation block, or null when it
/// can. An expectation that can never be checked must be reported, not attached
/// to a case that then fails (or passes) for an unrelated reason.
fn expectationProblem(kind: case.CaseKind) ?[]const u8 {
    return switch (kind) {
        // Plain compile-pass snippets have no stable output contract.
        .zig_compile_pass => "compile-pass block cannot take an expected-output block",
        // A valid config produces no output, and there is no normalized config
        // representation to compare a `json expected` block against.
        .config => "toml config block cannot take an expected-output block",
        // A before/after pair is its own expectation.
        .mutation => "mutation example cannot take an expected-output block",
        .zig_test, .zig_compile_fail, .cli, .config_fail => null,
    };
}

/// Group an already-parsed block list into typed cases. `parse_diags` are
/// folded into the result so callers see parser and extraction problems
/// together.
///
/// Grouping (docs/DOCTEST_ARCHITECTURE.md "Grouping rules"):
/// 1. a secondary block with an explicit `case:` label joins the producer that
///    carries that label, wherever it is in the file;
/// 2. an unlabeled secondary block joins the immediately preceding producer;
/// 3. a documentation-only block or a section heading ends that implicit
///    grouping;
/// 4. anything else is reported as an invalid case.
pub fn extract(
    arena: std.mem.Allocator,
    file: []const u8,
    blocks: []const block.Block,
    parse_diags: []const parser.Diagnostic,
) std.mem.Allocator.Error!Extracted {
    var bld: Builder = .{ .arena = arena, .file = file, .blocks = blocks };
    for (parse_diags) |d| try bld.diag(d.code, d.message, d.line);

    var groups: std.ArrayList(GroupBuilder) = .empty;
    var current: ?usize = null;
    // Labels held by producers that are reported invalid. A label names one
    // case per file whether or not that case can run, so a valid producer
    // sharing one is a duplicate too.
    var invalid_holder_labels: std.ArrayList([]const u8) = .empty;

    for (blocks, 0..) |b, idx| {
        if (b.invalid) |problem| {
            // The parser already recorded the diagnostic for this block.
            try bld.invalidBlock(idx, problem.code, problem.message, false);
            if (b.case_label) |label| {
                if (!isExpectation(b) and b.kind != .after) try invalid_holder_labels.append(arena, label);
            }
            current = null;
            continue;
        }
        if (!b.is_doctest) {
            // A documentation-only block ends implicit grouping.
            current = null;
            continue;
        }
        if (b.heading_before) current = null;

        if (producerKind(b)) |k| {
            var indices: std.ArrayList(usize) = .empty;
            try indices.append(arena, idx);
            try groups.append(arena, .{
                .kind = k,
                .anchor_idx = idx,
                .indices = indices,
                .needs_after = (b.kind == .before),
            });
            current = groups.items.len - 1;
            continue;
        }

        const secondary = isExpectation(b) or b.kind == .after;
        if (!secondary) {
            // Any other recognized doctest block ends implicit grouping.
            current = null;
            continue;
        }

        // Resolve the producer this secondary block belongs to.
        var target: ?usize = null;
        if (b.case_label) |label| {
            var gi = groups.items.len;
            while (gi > 0) {
                gi -= 1;
                const gl = blocks[groups.items[gi].anchor_idx].case_label orelse continue;
                if (std.mem.eql(u8, gl, label)) {
                    target = gi;
                    break;
                }
            }
            if (target == null) {
                // The label may name a producer that is itself rejected; saying
                // that it matches nothing would send the reader to the wrong block.
                const message = for (invalid_holder_labels.items) |held| {
                    if (std.mem.eql(u8, held, label)) break "the producer case with this block label is invalid";
                } else "block label does not match a preceding producer case";
                try bld.invalidBlock(idx, invalid_code, message, true);
                continue;
            }
        } else {
            target = current;
        }

        const ti = target orelse {
            const message = if (b.kind == .after) "zig after without a preceding zig before" else "expectation block has no preceding producer";
            try bld.invalidBlock(idx, invalid_code, message, true);
            continue;
        };
        const g = &groups.items[ti];

        if (b.kind == .after) {
            if (g.needs_after) {
                try g.indices.append(arena, idx);
                g.needs_after = false;
            } else {
                try bld.invalidBlock(idx, invalid_code, "zig after without a preceding zig before", true);
            }
        } else if (expectationProblem(g.kind)) |message| {
            try bld.diag(invalid_code, message, b.line_start);
            try g.indices.append(arena, idx);
            g.problem = message;
            if (current == ti) current = null;
        } else if (b.language == .json and !matcher.isJson(arena, b.content)) {
            // A `json expected` block is parsed as JSON during planning
            // (docs/DOCTEST_BLOCK_FORMATS.md): a malformed one would fail
            // every match and read as wrong output, so the case is invalid
            // and its producer never runs.
            try bld.diag(invalid_code, json_expected_message, b.line_start);
            try g.indices.append(arena, idx);
            if (g.problem == null) g.problem = json_expected_message;
        } else {
            try g.indices.append(arena, idx);
        }
    }

    // Finalize groups into candidate cases.
    var candidates: std.ArrayList(case.Case) = .empty;
    for (groups.items) |g| {
        const c = try bld.groupCase(g);
        if (g.problem) |message| {
            try bld.invalid.append(arena, .{ .case = c, .code = invalid_code, .message = message });
            if (c.label) |label| try invalid_holder_labels.append(arena, label);
            continue;
        }
        if (g.needs_after) {
            const message = "zig before without a matching zig after";
            try bld.diag(invalid_code, message, c.anchor_line);
            try bld.invalid.append(arena, .{ .case = c, .code = invalid_code, .message = message });
            if (c.label) |label| try invalid_holder_labels.append(arena, label);
            continue;
        }
        try candidates.append(arena, c);
    }

    // Duplicate labels in one file are invalid (docs/DOCTEST_SPEC.md "Case
    // Labels"), and duplicate unlabeled identical cases share a durable id;
    // reject all of them as ambiguous instead of minting occurrence-based ids.
    var cases: std.ArrayList(case.Case) = .empty;
    for (candidates.items, 0..) |c, i| {
        var duplicate_id = false;
        var duplicate_label = false;
        for (candidates.items, 0..) |c2, j| {
            if (i == j) continue;
            if (std.mem.eql(u8, c.id, c2.id)) duplicate_id = true;
            if (c.label != null and c2.label != null and std.mem.eql(u8, c.label.?, c2.label.?)) duplicate_label = true;
        }
        if (c.label) |label| {
            for (invalid_holder_labels.items) |held| {
                if (std.mem.eql(u8, label, held)) duplicate_label = true;
            }
        }
        // The label is part of the durable id, so identical cases with the same
        // label are duplicates both ways: the label is what the reader can fix.
        if (duplicate_label) {
            const message = "duplicate case label in one file";
            try bld.diag(invalid_code, message, c.anchor_line);
            try bld.invalid.append(arena, .{ .case = c, .code = invalid_code, .message = message });
        } else if (duplicate_id) {
            const message = "duplicate unlabeled identical doctest cases; add explicit case labels";
            try bld.diag(invalid_code, message, c.anchor_line);
            try bld.invalid.append(arena, .{ .case = c, .code = invalid_code, .message = message });
        } else {
            try cases.append(arena, c);
        }
    }

    const case_slice = try cases.toOwnedSlice(arena);
    std.mem.sort(case.Case, case_slice, {}, caseLessThan);
    const diag_slice = try bld.diags.toOwnedSlice(arena);
    std.mem.sort(Diagnostic, diag_slice, {}, diagLessThan);

    return .{
        .cases = case_slice,
        .diagnostics = diag_slice,
        .invalid = try mergeInvalid(arena, bld.invalid.items),
    };
}

fn invalidLessThan(_: void, a: InvalidCase, b: InvalidCase) bool {
    return caseLessThan({}, a.case, b.case);
}

/// One invalid case per durable id: occurrences that share an id (duplicate
/// identical cases, or identical malformed blocks) are merged into the first
/// occurrence, which lists every occurrence's block refs. Report case ids stay
/// unique without putting line numbers or occurrence indexes into the id.
fn mergeInvalid(arena: std.mem.Allocator, items: []const InvalidCase) std.mem.Allocator.Error![]const InvalidCase {
    const sorted = try arena.dupe(InvalidCase, items);
    std.mem.sort(InvalidCase, sorted, {}, invalidLessThan);

    var out: std.ArrayList(InvalidCase) = .empty;
    for (sorted) |item| {
        var merged = false;
        for (out.items) |*existing| {
            if (!std.mem.eql(u8, existing.case.id, item.case.id)) continue;
            existing.case.block_refs = try std.mem.concat(arena, []const u8, &.{ existing.case.block_refs, item.case.block_refs });
            existing.case.block_lines = try std.mem.concat(arena, u32, &.{ existing.case.block_lines, item.case.block_lines });
            merged = true;
            break;
        }
        if (!merged) try out.append(arena, item);
    }
    return out.toOwnedSlice(arena);
}

fn groupingMetadata(arena: std.mem.Allocator, blocks: []const block.Block, indices: []const usize) std.mem.Allocator.Error![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (indices, 0..) |bi, n| {
        if (n != 0) try buf.append(arena, ';');
        try buf.appendSlice(arena, @tagName(blocks[bi].kind));
        try buf.append(arena, ':');
        try buf.appendSlice(arena, @tagName(blocks[bi].match_mode));
    }
    return buf.toOwnedSlice(arena);
}

fn contentHashHex(arena: std.mem.Allocator, blocks: []const block.Block, indices: []const usize) std.mem.Allocator.Error![]const u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for (indices) |bi| {
        h.update(@tagName(blocks[bi].kind));
        h.update("\x00");
        // Hash line-ending-normalized content so a doctest checked out with CRLF
        // (e.g. git core.autocrlf on Windows) derives the SAME durable case id as
        // the LF-only version -- without this, the same doc yields different
        // dt_... ids across machines. LF-only content (no CR) hashes identically.
        hashNormalizedContent(&h, blocks[bi].content);
        h.update("\x00");
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    return hexLower(arena, &digest);
}

/// Stream `content` into `h` with `\r\n` and a bare `\r` rewritten to a single
/// `\n`, without allocating. Mirrors the line-ending normalization the doctest
/// normalizer applies to snapshot matching, but here for durable id derivation.
fn hashNormalizedContent(h: *std.crypto.hash.sha2.Sha256, content: []const u8) void {
    var i: usize = 0;
    var run_start: usize = 0;
    while (i < content.len) {
        if (content[i] == '\r') {
            if (i > run_start) h.update(content[run_start..i]);
            h.update("\n");
            if (i + 1 < content.len and content[i + 1] == '\n') i += 2 else i += 1;
            run_start = i;
        } else {
            i += 1;
        }
    }
    if (i > run_start) h.update(content[run_start..i]);
}

fn hexLower(arena: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error![]const u8 {
    const hex = "0123456789abcdef";
    const out = try arena.alloc(u8, bytes.len * 2);
    for (bytes, 0..) |byte, i| {
        out[i * 2] = hex[byte >> 4];
        out[i * 2 + 1] = hex[byte & 0x0f];
    }
    return out;
}

fn formatRef(arena: std.mem.Allocator, file: []const u8, line: u32, label: ?[]const u8) std.mem.Allocator.Error![]const u8 {
    if (label) |l| return arena.print("{s}:{d}:{s}", .{ file, line, l });
    return arena.print("{s}:{d}", .{ file, line });
}

fn caseLessThan(_: void, a: case.Case, b: case.Case) bool {
    const f = std.mem.order(u8, a.file, b.file);
    if (f != .eq) return f == .lt;
    if (a.anchor_line != b.anchor_line) return a.anchor_line < b.anchor_line;
    if (a.line_start != b.line_start) return a.line_start < b.line_start;
    return std.mem.order(u8, a.id, b.id) == .lt;
}

fn diagLessThan(_: void, a: Diagnostic, b: Diagnostic) bool {
    if (a.line != b.line) return a.line < b.line;
    const c = std.mem.order(u8, a.code, b.code);
    if (c != .eq) return c == .lt;
    return std.mem.order(u8, a.message, b.message) == .lt;
}

/// Render a deterministic JSON inventory of the extraction. Durable `id`, the
/// anchor `source_ref`, secondary `block_refs`, and display-only location
/// fields are kept as separate fields. Serializable for future reports.
pub fn renderInventory(arena: std.mem.Allocator, ex: Extracted) std.mem.Allocator.Error![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(arena, "{\n  \"cases\": [");
    for (ex.cases, 0..) |c, i| {
        try buf.appendSlice(arena, if (i == 0) "\n" else ",\n");
        try buf.appendSlice(arena, "    {\n");
        try jsonField(arena, &buf, "id", c.id, true);
        try jsonField(arena, &buf, "file", c.file, true);
        try jsonField(arena, &buf, "kind", c.kind.toString(), true);
        try buf.appendSlice(arena, "      \"label\": ");
        if (c.label) |l| {
            try jsonString(arena, &buf, l);
        } else {
            try buf.appendSlice(arena, "null");
        }
        try buf.appendSlice(arena, ",\n");
        try jsonField(arena, &buf, "source_ref", c.source_ref, true);
        try buf.appendSlice(arena, "      \"block_refs\": [");
        for (c.block_refs, 0..) |r, j| {
            if (j != 0) try buf.appendSlice(arena, ", ");
            try jsonString(arena, &buf, r);
        }
        try buf.appendSlice(arena, "],\n");
        try jsonNumberField(arena, &buf, "line_start", c.line_start);
        try jsonNumberField(arena, &buf, "line_end", c.line_end);
        try jsonNumberFieldLast(arena, &buf, "anchor_line", c.anchor_line);
        try buf.appendSlice(arena, "    }");
    }
    try buf.appendSlice(arena, if (ex.cases.len == 0) "],\n" else "\n  ],\n");

    try buf.appendSlice(arena, "  \"diagnostics\": [");
    for (ex.diagnostics, 0..) |d, i| {
        try buf.appendSlice(arena, if (i == 0) "\n" else ",\n");
        try buf.appendSlice(arena, "    {\n");
        try jsonField(arena, &buf, "code", d.code, true);
        try jsonNumberField(arena, &buf, "line", d.line);
        try buf.appendSlice(arena, "      \"message\": ");
        try jsonString(arena, &buf, d.message);
        try buf.appendSlice(arena, "\n    }");
    }
    try buf.appendSlice(arena, if (ex.diagnostics.len == 0) "]\n}\n" else "\n  ]\n}\n");

    return buf.toOwnedSlice(arena);
}

fn jsonField(arena: std.mem.Allocator, buf: *std.ArrayList(u8), name: []const u8, value: []const u8, comptime trailing: bool) std.mem.Allocator.Error!void {
    try buf.appendSlice(arena, "      \"");
    try buf.appendSlice(arena, name);
    try buf.appendSlice(arena, "\": ");
    try jsonString(arena, buf, value);
    try buf.appendSlice(arena, if (trailing) ",\n" else "\n");
}

fn jsonNumberField(arena: std.mem.Allocator, buf: *std.ArrayList(u8), name: []const u8, value: u32) std.mem.Allocator.Error!void {
    try buf.appendSlice(arena, "      \"");
    try buf.appendSlice(arena, name);
    try buf.appendSlice(arena, "\": ");
    try buf.appendSlice(arena, try arena.print("{d}", .{value}));
    try buf.appendSlice(arena, ",\n");
}

fn jsonNumberFieldLast(arena: std.mem.Allocator, buf: *std.ArrayList(u8), name: []const u8, value: u32) std.mem.Allocator.Error!void {
    try buf.appendSlice(arena, "      \"");
    try buf.appendSlice(arena, name);
    try buf.appendSlice(arena, "\": ");
    try buf.appendSlice(arena, try arena.print("{d}", .{value}));
    try buf.appendSlice(arena, "\n");
}

fn jsonString(arena: std.mem.Allocator, buf: *std.ArrayList(u8), s: []const u8) std.mem.Allocator.Error!void {
    try buf.append(arena, '"');
    for (s) |ch| {
        switch (ch) {
            '"' => try buf.appendSlice(arena, "\\\""),
            '\\' => try buf.appendSlice(arena, "\\\\"),
            '\n' => try buf.appendSlice(arena, "\\n"),
            '\t' => try buf.appendSlice(arena, "\\t"),
            '\r' => try buf.appendSlice(arena, "\\r"),
            else => try buf.append(arena, ch),
        }
    }
    try buf.append(arena, '"');
}
