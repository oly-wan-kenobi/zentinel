// Layer: deterministic_core
//
// Test selection (docs/TEST_SELECTION.md): the default `same_file_then_package`
// strategy prefers a generated `zig test <file>` command for a mutated file and
// falls back to the configured package/build commands. Pure: it decides the
// selection from discovered same-file tests, the configured commands, and the
// (already-executed) per-mode preflight results; the preflight itself is run by
// the orchestrator/adapter. Selection never uses AI and never hides a mutant from
// the report (I-012).
const std = @import("std");
const report = @import("report.zig");
const ast_backend = @import("ast_backend.zig");

pub const Strategy = report.Strategy;

/// Discover the same-file tests for a parsed file, as report SelectedTests sorted
/// deterministically by file, line, then name.
pub fn sameFileTests(arena: std.mem.Allocator, parsed: ast_backend.Parsed, file: []const u8) std.mem.Allocator.Error![]report.SelectedTest {
    const decls = try ast_backend.testDecls(parsed, arena);
    var list: std.ArrayList(report.SelectedTest) = .empty;
    for (decls) |d| {
        try list.append(arena, .{ .file = file, .name = d.name, .line = d.line });
    }
    const items = try list.toOwnedSlice(arena);
    std.mem.sort(report.SelectedTest, items, {}, lessSelected);
    return items;
}

fn lessSelected(_: void, a: report.SelectedTest, b: report.SelectedTest) bool {
    switch (std.mem.order(u8, a.file, b.file)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    if (a.line != b.line) return a.line < b.line;
    return std.mem.lessThan(u8, a.name, b.name);
}

fn generatedNeedsQuote(file: []const u8) bool {
    for (file) |c| {
        if (c == ' ' or c == '\t' or c == '"' or c == '\\') return true;
        switch (c) {
            '*', '?', '[', ']', '{', '}', '(', ')' => return true,
            else => {},
        }
    }
    return false;
}

fn quoteGeneratedPath(arena: std.mem.Allocator, file: []const u8) std.mem.Allocator.Error![]const u8 {
    if (!generatedNeedsQuote(file)) return arena.dupe(u8, file);
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '"');
    for (file) |c| {
        if (c == '"' or c == '\\') try out.append(arena, '\\');
        try out.append(arena, c);
    }
    try out.append(arena, '"');
    return out.toOwnedSlice(arena);
}

/// The generated same-file command for a file, rendered for report evidence.
pub fn generatedCommand(arena: std.mem.Allocator, file: []const u8) std.mem.Allocator.Error![]const u8 {
    return arena.print("zig test {s}", .{try quoteGeneratedPath(arena, file)});
}

/// Shell-free argv for the generated same-file command. The path is never
/// re-parsed from a shell-like string by selection logic.
pub fn generatedCommandArgv(arena: std.mem.Allocator, file: []const u8) std.mem.Allocator.Error![]const []const u8 {
    const file_arg = try arena.dupe(u8, file);
    return arena.dupe([]const u8, &.{ "zig", "test", file_arg });
}

pub const Resolution = struct {
    /// Report metadata for this mutant's selection.
    selection: report.TestSelection,
    /// The commands to actually run for the mutant.
    commands: []const []const u8,
};

/// True when the generated command's preflight evidence authorizes it to classify
/// mutants: at least one preflight ran and every executed one passed. The
/// orchestrator runs one preflight per evaluated mode and stops at the first
/// non-passing mode, so "all executed passed" means "passed in every mode".
pub fn preflightsPassed(preflights: []const report.CommandResult) bool {
    if (preflights.len == 0) return false;
    for (preflights) |p| {
        if (p.status != .passed) return false;
    }
    return true;
}

/// Resolve the selection for one mutated file. `preflights` are the results of
/// running the generated command against the unmutated project, one per
/// evaluated mode in canonical order, ending early at the first non-passing mode
/// (empty when no generated command was run, e.g. it was already a baseline
/// command, or the file has no same-file tests). The selection is shared by every
/// mode, so the generated command classifies mutants only when it passed in
/// every mode; otherwise selection falls back to the configured commands, which
/// the baseline verified in every mode. `generated_in_baseline` is true when the
/// generated command is already in the configured baseline set and so needs no
/// separate preflight.
pub fn resolve(
    arena: std.mem.Allocator,
    strategy: Strategy,
    file: []const u8,
    same_file_tests: []const report.SelectedTest,
    configured_commands: []const []const u8,
    preflights: []const report.CommandResult,
    generated_in_baseline: bool,
) std.mem.Allocator.Error!Resolution {
    // `impact_graph` is reserved / not-yet-implemented: it currently resolves as an
    // EXACT alias of same_file_then_package (same-file tests as the impact set,
    // conservative fallback to the configured suite). Because that would record a
    // misleading `impact_graph` strategy for same-file-then-package behavior,
    // config validation rejects `selection = "impact_graph"`, so it cannot reach
    // here from user config; the variant and this branch are kept only for
    // forward-compat until a real impact-graph resolver lands
    // (docs/TEST_SELECTION.md).
    const same_file_enabled = strategy == .same_file or strategy == .same_file_then_package or strategy == .impact_graph;

    if (same_file_enabled and same_file_tests.len > 0) {
        if (generated_in_baseline or preflightsPassed(preflights)) {
            const generated = try generatedCommand(arena, file);
            const commands = try arena.dupe([]const u8, &.{generated});
            const evidence: []const report.CommandResult = if (generated_in_baseline)
                &.{}
            else
                try arena.dupe(report.CommandResult, preflights);
            return .{
                .selection = .{
                    .strategy = strategy,
                    .selected = same_file_tests,
                    .commands = commands,
                    .preflight_commands = evidence,
                    .fallback_used = false,
                },
                .commands = commands,
            };
        }
        // Same-file tests exist but the generated command failed its preflight in
        // some mode: record the evidence and fall back to the configured commands.
        return .{
            .selection = .{
                .strategy = strategy,
                .selected = same_file_tests,
                .commands = configured_commands,
                .preflight_commands = try arena.dupe(report.CommandResult, preflights),
                .fallback_used = true,
            },
            .commands = configured_commands,
        };
    }

    // `all`/`package` run the configured commands directly; a same-file strategy
    // with no discovered tests falls back to them.
    return .{
        .selection = .{
            .strategy = strategy,
            .selected = &.{},
            .commands = configured_commands,
            .preflight_commands = &.{},
            .fallback_used = same_file_enabled,
        },
        .commands = configured_commands,
    };
}

/// True when `commands` is a narrowed selection distinct from the full configured
/// command set, so a `survived` verdict produced by running only `commands` is
/// unsound until it is re-verified against the configured commands
/// (docs/TEST_SELECTION.md soundness guarantee). A generated `zig test <file>`
/// command can miss a mutant that a sibling test in the configured suite kills,
/// so a same-file `survived` must be escalated to the configured commands before
/// it is recorded. When the selection already runs the configured set (the `all`
/// strategy, or a same-file fallback), no re-verification is needed.
pub fn needsConfiguredReverification(commands: []const []const u8, configured_commands: []const []const u8) bool {
    return !commandsEqual(commands, configured_commands);
}

fn commandsEqual(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}
