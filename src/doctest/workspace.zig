// Layer: deterministic_core
//
// Isolated doctest workspace planning (docs/DOCTEST_ARCHITECTURE.md "Temporary
// Workspace Generation"). Every workspace of one doctest run lives under a
// per-run container `<root>/<run_id>/`, so concurrent runs never share (or
// delete) each other's files and a run removes only what it created. Inside the
// container the workspace directory name is a pure function of the durable case
// id, grouped content, Zig version, and doctest engine version, so different
// content never collides. Materialization (writing files, copying the project)
// is an injected side effect through the `Provider` abstraction: the CLI wires
// the real filesystem provider (a side_effect_adapter), while unit tests inject
// a mock so classification stays hermetic. Every planned file path is confined
// under the workspace directory, so running a doctest can never touch
// repository sources.
const std = @import("std");
const ast_backend = @import("../ast_backend.zig");

/// Doctest engine version; participates in the workspace path so a future engine
/// change cannot reuse a stale workspace. Derives from the single version source
/// of truth (src/version.zig) so it stays in lockstep with `zentinel version`.
pub const engine_version = @import("../version.zig").version;

const ws_namespace = "zentinel.doctest_workspace.v1";

/// Root under which all doctest workspaces are generated (project-relative).
pub const root = ".zig-cache/zentinel/doctest";

/// Lowercase Crockford base32 alphabet (excludes i, l, o, u). Matches src/mutant.zig.
const crockford_lower = "0123456789abcdefghjkmnpqrstvwxyz";

/// Deterministic 26-char workspace name from case identity. Same inputs produce
/// the same name; any change to id, content, Zig version, or engine version
/// changes it. The run id is not an input: it is the parent directory.
pub fn workspaceName(case_id: []const u8, content: []const u8, zig_version: []const u8) [26]u8 {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(ws_namespace);
    hasher.update("\n");
    hasher.update(case_id);
    hasher.update("\n");
    hasher.update(content);
    hasher.update("\n");
    hasher.update(zig_version);
    hasher.update("\n");
    hasher.update(engine_version);

    var digest: [32]u8 = undefined;
    hasher.final(&digest);

    var out: [26]u8 = undefined;
    var bits: u32 = 0;
    var nbits: u8 = 0;
    var di: usize = 0;
    var oi: usize = 0;
    while (oi < 26) : (oi += 1) {
        if (nbits < 5) {
            bits = (bits << 8) | digest[di];
            di += 1;
            nbits += 8;
        }
        nbits -= 5;
        out[oi] = crockford_lower[(bits >> @intCast(nbits)) & 0x1f];
    }
    return out;
}

/// Project-relative container for everything one doctest run generates:
/// `<root>/<run_id>`. An empty run id (unit tests that plan without a run)
/// degrades to `<root>`.
pub fn runDir(arena: std.mem.Allocator, run_id: []const u8) std.mem.Allocator.Error![]const u8 {
    if (run_id.len == 0) return arena.dupe(u8, root);
    return arena.print("{s}/{s}", .{ root, run_id });
}

/// Project-relative workspace directory for a case: `<root>/<run_id>/<name>`.
pub fn workspaceDir(arena: std.mem.Allocator, run_id: []const u8, case_id: []const u8, content: []const u8, zig_version: []const u8) std.mem.Allocator.Error![]const u8 {
    const name = workspaceName(case_id, content, zig_version);
    return arena.print("{s}/{s}", .{ try runDir(arena, run_id), name });
}

pub const GeneratedFile = struct {
    /// Project-relative path; always under the workspace directory.
    rel_path: []const u8,
    contents: []const u8,
};

pub const Plan = struct {
    /// Project-relative workspace directory.
    dir: []const u8,
    files: []const GeneratedFile,
    /// When true the workspace is a copy of the project tree (minus caches,
    /// build output, and VCS data): a CLI example runs against that copy, so
    /// the command can read the project but can never modify repository files.
    copy_project: bool = false,
};

/// Workspace-relative path of the generated Zig source; the Zig command runs
/// with the workspace as its working directory (`zig test src/doctest.zig`).
pub const zig_source_path = "src/doctest.zig";

/// Plan the files for a Zig doctest case: `source` goes to
/// `<dir>/src/doctest.zig`. The returned path is confined under `dir`. The
/// workspace name hashes the documented `snippet`, not the generated source.
pub fn zigPlan(arena: std.mem.Allocator, run_id: []const u8, case_id: []const u8, snippet: []const u8, zig_version: []const u8) std.mem.Allocator.Error!Plan {
    return zigPlanWithSource(arena, run_id, case_id, snippet, snippet, zig_version);
}

pub fn zigPlanWithSource(
    arena: std.mem.Allocator,
    run_id: []const u8,
    case_id: []const u8,
    snippet: []const u8,
    source: []const u8,
    zig_version: []const u8,
) std.mem.Allocator.Error!Plan {
    const dir = try workspaceDir(arena, run_id, case_id, snippet, zig_version);
    const src_path = try arena.print("{s}/{s}", .{ dir, zig_source_path });
    const files = try arena.alloc(GeneratedFile, 1);
    files[0] = .{ .rel_path = src_path, .contents = source };
    return .{ .dir = dir, .files = files };
}

/// Plan the workspace for a CLI doctest case: a copy of the project tree the
/// command runs in. No generated files.
pub fn cliPlan(arena: std.mem.Allocator, run_id: []const u8, case_id: []const u8, command_line: []const u8, zig_version: []const u8) std.mem.Allocator.Error!Plan {
    const dir = try workspaceDir(arena, run_id, case_id, command_line, zig_version);
    return .{ .dir = dir, .files = &.{}, .copy_project = true };
}

/// Marker comment that separates a documented snippet from the generated
/// analysis block in `src/doctest.zig`.
pub const analysis_marker = "// zentinel doctest: force semantic analysis of every top-level declaration";

/// Source for a compile-pass / compile-fail snippet: the snippet as written
/// plus a generated `test` block that takes the address of every top-level
/// declaration. Zig analyzes declarations lazily, so without the references an
/// unused function with a type error compiles cleanly and a broken example
/// passes (or a `zig compile_fail` example "fails to fail"). Extern
/// declarations are skipped (referencing them would require linking the
/// symbol). A container field that ends the snippet without a comma gets one:
/// Zig requires it before the generated block. A snippet that does not parse,
/// or that is nested deeper than the AST backend's limits, is returned
/// unchanged; the compiler reports its syntax error.
pub fn analyzedSource(arena: std.mem.Allocator, snippet: []const u8) std.mem.Allocator.Error![]const u8 {
    const source_z = try arena.dupeSentinel(u8, snippet, 0);
    var tree = (try ast_backend.parseWithinLimits(arena, source_z)) orelse return snippet;
    defer tree.deinit(arena);
    if (tree.errors.len != 0) return snippet;

    var out: std.ArrayList(u8) = .empty;
    if (fieldEndWithoutComma(tree)) |field| {
        try out.appendSlice(arena, snippet[0..field.end]);
        // On the line of a multiline string the comma would be part of it.
        try out.appendSlice(arena, if (field.multiline_string) "\n," else ",");
        try out.appendSlice(arena, snippet[field.end..]);
    } else {
        try out.appendSlice(arena, snippet);
    }
    if (snippet.len > 0 and snippet[snippet.len - 1] != '\n') try out.append(arena, '\n');
    try out.appendSlice(arena, "\n" ++ analysis_marker ++ "\ntest {\n");
    var buf: [1]std.zig.Ast.Node.Index = undefined;
    for (tree.rootDecls()) |node| {
        var name_token: ?std.zig.Ast.TokenIndex = null;
        if (tree.fullVarDecl(node)) |var_decl| {
            if (var_decl.extern_export_token) |tok| {
                if (tree.tokenTag(tok) == .keyword_extern) continue;
            }
            name_token = var_decl.ast.mut_token + 1;
        } else if (tree.nodeTag(node) == .fn_decl) {
            if (tree.fullFnProto(&buf, node)) |proto| name_token = proto.name_token;
        }
        const tok = name_token orelse continue;
        try out.appendSlice(arena, "    _ = &");
        try out.appendSlice(arena, tree.tokenSlice(tok));
        try out.appendSlice(arena, ";\n");
    }
    try out.appendSlice(arena, "}\n");
    return out.toOwnedSlice(arena);
}

const FieldEnd = struct { end: usize, multiline_string: bool };

/// Where the snippet's last member ends when it is a container field with no
/// comma after it, else null.
fn fieldEndWithoutComma(tree: std.zig.Ast) ?FieldEnd {
    const decls = tree.rootDecls();
    if (decls.len == 0) return null;
    const node = decls[decls.len - 1];
    switch (tree.nodeTag(node)) {
        .container_field, .container_field_init, .container_field_align => {},
        else => return null,
    }
    const last = tree.lastToken(node);
    if (tree.tokenTag(last + 1) == .comma) return null;
    return .{
        .end = tree.tokenStart(last) + tree.tokenSlice(last).len,
        .multiline_string = tree.tokenTag(last) == .multiline_string_literal_line,
    };
}

/// True only if every planned file path is confined under `plan.dir` (and so can
/// never be a repository source file).
pub fn isConfined(plan: Plan) bool {
    for (plan.files) |f| {
        if (!std.mem.startsWith(u8, f.rel_path, plan.dir)) return false;
        if (f.rel_path.len <= plan.dir.len or f.rel_path[plan.dir.len] != '/') return false;
    }
    return true;
}

pub const MaterializeError = error{WorkspaceCreateFailed} || std.mem.Allocator.Error;

/// Workspace materialization abstraction. The runner never writes files
/// directly; the production provider (filesystem) is injected by the CLI, and
/// tests inject a mock that records the plan without touching disk. `release`
/// is called once the case has finished with its workspace so the provider can
/// reclaim it (optional: a provider without `releaseFn` keeps it until the
/// end-of-run cleanup).
pub const Provider = struct {
    ctx: *anyopaque,
    materializeFn: *const fn (ctx: *anyopaque, plan: Plan) MaterializeError!void,
    releaseFn: ?*const fn (ctx: *anyopaque, plan: Plan) void = null,

    pub fn materialize(self: Provider, plan: Plan) MaterializeError!void {
        return self.materializeFn(self.ctx, plan);
    }

    pub fn release(self: Provider, plan: Plan) void {
        if (self.releaseFn) |f| f(self.ctx, plan);
    }
};
