// Layer: deterministic_core
//
// `zentinel list-mutants` (docs/CLI_SPEC.md): generate the Phase 1 AST candidate
// set for the discovered source files and render it as a deterministic text or
// JSON listing. Pure and execution-free: it takes source bytes, never an
// executor, so listing candidates can never run a test command or patch a file.
const std = @import("std");
const config = @import("config.zig");
const ast_backend = @import("ast_backend.zig");
const mutant = @import("mutant.zig");
const arithmetic = @import("mutators/arithmetic.zig");
const comparison = @import("mutators/comparison.zig");
const logical = @import("mutators/logical.zig");
const boolean = @import("mutators/boolean.zig");
const optional = @import("mutators/optional.zig");
const error_path = @import("mutators/error_path.zig");
const integer_boundary = @import("mutators/integer_boundary.zig");
const loop_boundary = @import("mutators/loop_boundary.zig");
const run_command = @import("run_command.zig");
const astgen_filter = @import("astgen_filter.zig");

/// One eligible source file and its bytes (shared with the run command).
pub const FileSource = run_command.FileSource;

pub const Format = enum { text, json };

/// Candidate backend selected with `--backend`. `ast` is the stable default;
/// `zir` is experimental and opt-in (docs/ZIR_BACKEND.md).
pub const Backend = enum { ast, zir };

pub const Options = struct {
    operator_filter: ?[]const u8 = null,
    format: Format = .text,
    /// Explicit `--backend`; null selects the configured `backend.default`.
    backend: ?Backend = null,
    /// `--config <path>` / `--root <path>` written after `list-mutants`
    /// (docs/CLI_SPEC.md); the adapter folds them into the leading globals.
    local_config: ?[]const u8 = null,
    local_root: ?[]const u8 = null,
};

pub const ParseError = error{ MissingValue, UnknownOption, UnknownOperator, PreviewOperator, InvalidFormat, InvalidBackend, DuplicateOption };
pub const GenerateError = error{ BackendParseError, InvalidCandidate } || std.mem.Allocator.Error;

/// The argument a parse error is about (shared with `run`).
pub const ParseProblem = run_command.ParseProblem;

/// Pure parser for the documented `list-mutants` options. Every value-taking
/// option may appear at most once: a repeat is `DuplicateOption`, never a silent
/// last-one-wins.
pub fn parseArgs(args: []const []const u8) ParseError!Options {
    var problem: ParseProblem = .{};
    return parseArgsReporting(args, &problem);
}

/// Advance `i` to the value of the option at `args[i]` and return it, or report
/// the option's value as missing. An option-looking argument is not a value
/// (`run_command.looksLikeOption`).
fn optionValue(args: []const []const u8, i: *usize, problem: *ParseProblem) error{MissingValue}![]const u8 {
    const opt = args[i.*];
    i.* += 1;
    if (i.* >= args.len or run_command.looksLikeOption(args[i.*])) {
        problem.missing_value_for = opt;
        return error.MissingValue;
    }
    return args[i.*];
}

/// `parseArgs`, recording in `problem` the argument an error is about so the
/// adapter can name it.
pub fn parseArgsReporting(args: []const []const u8, problem: *ParseProblem) ParseError!Options {
    var opts: Options = .{};
    var seen_format = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--operator")) {
            if (opts.operator_filter != null) return error.DuplicateOption;
            const value = try optionValue(args, &i, problem);
            // Reject an unknown operator up front so a mistyped name is a usage
            // error, not a silent 0-mutant preview with exit 0. A preview operator
            // has no collector and could only ever list 0 mutants.
            if (!config.isKnownOperator(value)) return error.UnknownOperator;
            if (!config.isStableOperator(value)) return error.PreviewOperator;
            opts.operator_filter = value;
        } else if (std.mem.eql(u8, arg, "--format")) {
            if (seen_format) return error.DuplicateOption;
            seen_format = true;
            const value = try optionValue(args, &i, problem);
            if (std.mem.eql(u8, value, "text")) {
                opts.format = .text;
            } else if (std.mem.eql(u8, value, "json")) {
                opts.format = .json;
            } else {
                return error.InvalidFormat;
            }
        } else if (std.mem.eql(u8, arg, "--backend")) {
            if (opts.backend != null) return error.DuplicateOption;
            const value = try optionValue(args, &i, problem);
            opts.backend = std.meta.stringToEnum(Backend, value) orelse return error.InvalidBackend;
        } else if (std.mem.eql(u8, arg, "--config")) {
            if (opts.local_config != null) return error.DuplicateOption;
            opts.local_config = try optionValue(args, &i, problem);
        } else if (std.mem.eql(u8, arg, "--root")) {
            if (opts.local_root != null) return error.DuplicateOption;
            opts.local_root = try optionValue(args, &i, problem);
        } else if (std.mem.eql(u8, arg, "--no-color")) {
            // Accepted for CLI uniformity (root.zig, doctest, and run accept it
            // too); a pure no-op here because list-mutants renderers never emit
            // ANSI color. Rejecting it would make `--no-color` inconsistent
            // across subcommands.
        } else {
            problem.unknown_option = arg;
            return error.UnknownOption;
        }
    }
    return opts;
}

fn operatorEnabled(cfg: config.Config, operator: []const u8) bool {
    for (cfg.mutators_enabled) |op| {
        if (std.mem.eql(u8, op, operator)) return true;
    }
    return false;
}

/// Generate the deterministic, deduplicated, canonically-ordered candidate set
/// for the stable AST backend over `files`, keeping only operators enabled in
/// config and matching the optional operator filter. No patching, no execution.
pub fn generate(
    arena: std.mem.Allocator,
    cfg: config.Config,
    files: []const FileSource,
    operator_filter: ?[]const u8,
) GenerateError![]mutant.Mutant {
    var collector = ast_backend.Collector.init(arena);
    for (files) |f| {
        var parsed = try ast_backend.parse(arena, f.path, f.source);
        defer parsed.deinit();
        if (!parsed.ok()) return error.BackendParseError;
        const test_ranges = try ast_backend.testDeclRanges(parsed, arena);
        try arithmetic.collect(&collector, parsed, f.path, test_ranges);
        try comparison.collect(&collector, parsed, f.path, test_ranges);
        try logical.collect(&collector, parsed, f.path, test_ranges);
        try boolean.collect(&collector, parsed, f.path, test_ranges);
        // Phase-2 stable collectors: kept in lockstep with the run
        // command's generator so `list-mutants` previews exactly the operators a
        // run will emit.
        try optional.collect(&collector, parsed, f.path, test_ranges);
        try error_path.collect(&collector, parsed, f.path, test_ranges);
        try integer_boundary.collect(&collector, parsed, f.path, test_ranges);
        try loop_boundary.collect(&collector, parsed, f.path, test_ranges);
    }
    if (collector.invalidCount() > 0) return error.InvalidCandidate;
    const all = try collector.finishRaw();

    var kept: std.ArrayList(mutant.Mutant) = .empty;
    for (all) |c| {
        if (!operatorEnabled(cfg, c.operator)) continue;
        if (operator_filter) |op| {
            if (!std.mem.eql(u8, c.operator, op)) continue;
        }
        try kept.append(arena, c);
    }
    // Same final step as the run command's generator, so the listing previews
    // exactly the mutants a run executes: candidates whose mutated file cannot
    // pass AstGen are dropped.
    const compilable = try astgen_filter.dropUncompilable(arena, kept.items, files);
    return mutant.sortAndDedupe(arena, compilable);
}

/// `text` with every control byte written as an escape (`\n`, `\r`, `\t`,
/// `\xNN`), so it occupies exactly one line. Text without control bytes is
/// returned unchanged.
fn oneLine(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    var needs_escape = false;
    for (text) |c| {
        if (c < 0x20 or c == 0x7f) needs_escape = true;
    }
    if (!needs_escape) return text;
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| {
        switch (c) {
            '\n' => try out.appendSlice(arena, "\\n"),
            '\r' => try out.appendSlice(arena, "\\r"),
            '\t' => try out.appendSlice(arena, "\\t"),
            else => if (c < 0x20 or c == 0x7f) {
                try out.print(arena, "\\x{x:0>2}", .{c});
            } else {
                try out.append(arena, c);
            },
        }
    }
    return out.toOwnedSlice(arena);
}

/// Compact, deterministic text listing: exactly one line per candidate plus a
/// count line. A multi-line `original` (an `errdefer { ... }` block) is shown
/// with its line breaks escaped; the JSON listing carries the exact text.
pub fn renderText(arena: std.mem.Allocator, candidates: []const mutant.Mutant) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (candidates) |m| {
        try out.print(arena, "{s} {s} {s}:{d}:{d} {s} -> {s}\n", .{
            m.id,
            m.operator,
            try oneLine(arena, m.file),
            m.span.line_start,
            m.span.column_start,
            try oneLine(arena, m.original),
            try oneLine(arena, m.replacement),
        });
    }
    try out.print(arena, "{d} mutants\n", .{candidates.len});
    return out.toOwnedSlice(arena);
}

/// JSON listing wrapper. Reuses the shared mutant model fields directly so the
/// durable id, operator, span, and patch text match every other report surface.
const Listing = struct {
    total: usize,
    mutants: []const mutant.Mutant,
};

/// Deterministic, pretty-printed JSON listing of the candidate set.
pub fn renderJson(arena: std.mem.Allocator, candidates: []const mutant.Mutant) std.mem.Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(arena, Listing{ .total = candidates.len, .mutants = candidates }, .{ .whitespace = .indent_2 });
}
