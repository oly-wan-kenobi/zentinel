//! Regression tests for the experimental ZIR backend audit findings: source
//! mapping for declaration contexts AstGen bases offsets on (container fields,
//! container-level `comptime`), the `[mutators] enabled` / `--operator`
//! selection, the CLI opt-in, and the per-file lowering fallback.
const std = @import("std");
const zentinel = @import("zentinel");

const ast_backend = zentinel.ast_backend;
const comparison = zentinel.mutators.comparison;
const logical = zentinel.mutators.logical;
const arithmetic = zentinel.mutators.arithmetic;
const zir = zentinel.zir_backend;
const mutant = zentinel.mutant;
const config = zentinel.config;
const lm = zentinel.list_mutants_command;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const expectError = std.testing.expectError;

const pinned = zentinel.zig_version.Discovery{ .version = zentinel.zig_version.supported_version };

/// The AST candidates for the operators the ZIR backend lowers.
fn astLoweredOf(arena: std.mem.Allocator, file: []const u8, source: []const u8) ![]mutant.Mutant {
    const parsed = try ast_backend.parse(arena, file, source);
    const ranges = try ast_backend.testDeclRanges(parsed, arena);
    var collector = ast_backend.Collector.init(arena);
    try comparison.collect(&collector, parsed, file, ranges);
    try logical.collect(&collector, parsed, file, ranges);
    try arithmetic.collect(&collector, parsed, file, ranges);
    return collector.finish();
}

fn loadCfg(a: std.mem.Allocator, toml: []const u8) !config.Config {
    var diag: config.Diagnostic = .{};
    return config.load(a, toml, &diag);
}

fn expectParity(arena: std.mem.Allocator, src: []const u8) !void {
    const file = "p.zig";
    const ast = try astLoweredOf(arena, file, src);
    // Every fixture holds at least one real operator: an empty AST set would
    // make the parity check vacuous.
    try expect(ast.len > 0);
    const result = try zir.fromTree(arena, file, src);
    if (ast.len != result.candidates.len) {
        std.debug.print("AST lists {d} site(s), ZIR recovered {d} for:\n{s}\n", .{ ast.len, result.candidates.len, src });
        return error.TestUnexpectedResult;
    }
    for (ast, result.candidates) |a, z| {
        try expectEqualStrings(a.operator, z.operator);
        try expectEqual(a.span.byte_start, z.span.byte_start);
        try expectEqual(a.span.byte_end, z.span.byte_end);
        try expectEqualStrings(a.original, z.original);
        try expectEqualStrings(a.replacement, z.replacement);
    }
    // And the independent oracle agrees: no site only one side recognized.
    const divergences = try zir.differentialOracle(arena, file, src, ast);
    try expectEqual(@as(usize, 0), divergences.len);
}

test "ZIR recovers operators in container field defaults, field types and container-level comptime" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fixtures = [_][]const u8{
        // struct field default
        "pub const S = struct {\n    x: u32 = 1 + 2,\n    y: u32 = 3,\n};\n",
        // a later field's default is based on the FIRST field of the container
        "pub const S = struct {\n    a: u8,\n    b: u8 = 4 * 2,\n    c: u8 = 9 - 1,\n};\n",
        // field type expression
        "const n = 4;\npub const S = struct {\n    buf: [n - 1]u8,\n    len: usize,\n};\n",
        // union field type expression
        "pub const U = union(enum) {\n    small: [2 + 1]u8,\n    none,\n};\n",
        // container-level comptime block
        "const N = 5;\ncomptime {\n    if (N == 5) {\n        _ = N + 1;\n    }\n}\npub fn f() u32 {\n    return N;\n}\n",
        // container-level comptime nested in a struct, beside a function
        "pub const S = struct {\n    const K = 3;\n    comptime {\n        if (K != 3) @compileError(\"k\");\n    }\n    pub fn g(a: u32) u32 {\n        return a * K;\n    }\n};\n",
        // root-level fields (a file is a struct) next to a function
        "count: u32 = 2 + 3,\npub fn h(a: u32, b: u32) bool {\n    return a < b;\n}\n",
    };
    for (fixtures) |src| try expectParity(arena, src);
}

test "the ZIR listing honors [mutators] enabled" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src = "pub fn f(a: i32, b: i32) bool {\n    return a + b < a * b;\n}\n";
    const files = [_]lm.FileSource{.{ .path = "p.zig", .source = src }};
    const cfg = try loadCfg(arena, "[backend]\nexperimental = [\"zir\"]\n\n[mutators]\nenabled = [\"arithmetic_add_sub\"]\n");
    const ast = try lm.generate(arena, cfg, &files, null);
    try expectEqual(@as(usize, 1), ast.len);

    const listing = try zir.listFromTrees(arena, cfg, pinned, &files, ast, "zir");
    try expectEqual(@as(usize, 1), listing.candidates.len);
    try expectEqualStrings("arithmetic_add_sub", listing.candidates[0].operator);
    try expectEqual(ast[0].span.byte_start, listing.candidates[0].span.byte_start);
}

test "the ZIR listing honors the --operator filter" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src = "pub fn f(a: i32, b: i32) bool {\n    return a + b < a * b;\n}\n";
    const files = [_]lm.FileSource{.{ .path = "p.zig", .source = src }};
    const cfg = try loadCfg(arena, "[backend]\nexperimental = [\"zir\"]\n");
    const ast = try lm.generate(arena, cfg, &files, "comparison_boundary");

    const listing = try zir.listFromTreesWith(arena, cfg, pinned, &files, ast, "zir", .{ .operator_filter = "comparison_boundary" });
    try expect(listing.candidates.len > 0);
    for (listing.candidates) |c| try expectEqualStrings("comparison_boundary", c.operator);
    try expectEqual(ast.len, listing.candidates.len);
}

test "--backend zir is itself the opt-in; without it the config must opt in" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src = "pub fn f(a: i32, b: i32) bool {\n    return a < b;\n}\n";
    const files = [_]lm.FileSource{.{ .path = "p.zig", .source = src }};
    const cfg = try loadCfg(arena, "[project]\nname = \"plain\"\n");
    const ast = try lm.generate(arena, cfg, &files, null);

    try expectError(error.ExperimentalBackendNotEnabled, zir.listFromTrees(arena, cfg, pinned, &files, ast, "zir"));
    const listing = try zir.listFromTreesWith(arena, cfg, pinned, &files, ast, "zir", .{ .cli_opt_in = true });
    try expectEqual(@as(usize, 1), listing.candidates.len);
    // The toolchain gate still applies to the CLI opt-in.
    try expectError(error.UnsupportedZigVersion, zir.listFromTreesWith(arena, cfg, .not_found, &files, ast, "zir", .{ .cli_opt_in = true }));
}

test "a file AstGen rejects gets a diagnostic naming it and the other files still list" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const good = "pub fn f(a: i32, b: i32) bool {\n    return a < b;\n}\n";
    // Parses, but AstGen reports an unused local constant.
    const rejected = "pub fn g(a: i32, b: i32) bool {\n    const unused = a + b;\n    return a > b;\n}\n";
    const files = [_]lm.FileSource{
        .{ .path = "src/bad.zig", .source = rejected },
        .{ .path = "src/good.zig", .source = good },
    };
    const cfg = try loadCfg(arena, "[backend]\nexperimental = [\"zir\"]\n");
    const ast = try lm.generate(arena, cfg, &files, null);

    const listing = try zir.listFromTrees(arena, cfg, pinned, &files, ast, "zir");
    for (listing.candidates) |c| try expectEqualStrings("src/good.zig", c.file);
    try expectEqual(@as(usize, 1), listing.candidates.len);

    var named: usize = 0;
    for (listing.diagnostics) |d| {
        if (std.mem.eql(u8, d.file, "src/bad.zig")) {
            named += 1;
            try expectEqualStrings("lowering", d.operator);
        }
    }
    // Exactly one note for the rejected file: its missing sites are explained
    // once, not once per AST candidate.
    try expectEqual(@as(usize, 1), named);

    // A file that does not parse at all is still a hard error.
    const broken = [_]lm.FileSource{.{ .path = "src/broken.zig", .source = "pub fn (" }};
    try expectError(error.BackendParseError, zir.listFromTrees(arena, cfg, pinned, &broken, &.{}, "zir"));
}

test "a site the AST backend lists and ZIR does not recover is reported, never dropped" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src = "pub fn f(a: i32, b: i32) bool {\n    return a < b;\n}\n";
    const files = [_]lm.FileSource{.{ .path = "p.zig", .source = src }};
    const cfg = try loadCfg(arena, "[backend]\nexperimental = [\"zir\"]\n");
    const real = try lm.generate(arena, cfg, &files, null);
    try expectEqual(@as(usize, 1), real.len);

    // Hand the listing an AST candidate at a span ZIR has no instruction for,
    // standing in for a source-mapping gap.
    var phantom = real[0];
    phantom.span.byte_start += 1;
    phantom.span.byte_end += 1;
    const ast = [_]mutant.Mutant{ real[0], phantom };

    const listing = try zir.listFromTrees(arena, cfg, pinned, &files, &ast, "zir");
    try expectEqual(@as(usize, 1), listing.candidates.len);
    var reported = false;
    for (listing.diagnostics) |d| {
        if (d.span_start == phantom.span.byte_start and std.mem.eql(u8, d.operator, phantom.operator)) reported = true;
    }
    try expect(reported);
}

test "regression: ZIR emits the same parenthesized and/or edit as the AST backend" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A swapped keyword that binds differently from its neighbours gets
    // parentheses (docs/MUTATOR_SPEC.md `logical_and_or`); both backends share
    // `logical.edit`, so the ZIR candidate is byte-for-byte the AST one.
    const src =
        \\pub fn f(a: bool, b: bool, c: bool, d: bool) bool {
        \\    return (a or b or c) and (a and b and d) and (a or b and c);
        \\}
        \\
    ;
    try expectParity(arena, src);
    const result = try zir.fromTree(arena, "p.zig", src);
    var wrapped: usize = 0;
    for (result.candidates) |c| {
        if (std.mem.eql(u8, c.original, "a or b or")) {
            try expectEqualStrings("(a or b) and", c.replacement);
            wrapped += 1;
        } else if (std.mem.eql(u8, c.original, "a and b")) {
            try expectEqualStrings("(a or b)", c.replacement);
            wrapped += 1;
        }
        // Arithmetic and logical metadata come from the AST recognizers too.
        try expect(c.equivalent_risks.len > 0);
    }
    try expectEqual(@as(usize, 2), wrapped);
}
