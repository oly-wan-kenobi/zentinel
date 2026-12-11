//! Reports produced by the doctest command must validate against
//! schemas/doctest.report.v1.schema.json. These tests render real reports
//! (mock process execution) covering the shapes that used to violate the
//! schema: a rejected CLI command, output that is not UTF-8, a config case
//! with snapshot evidence, a `zig before`/`zig after` pair, invalid blocks,
//! and the mixed ordinary/mutation report of `doctest --mutate`.
const std = @import("std");
const zentinel = @import("zentinel");
const dc = zentinel.doctest_command;
const dreport = zentinel.doctest.report;
const workspace = zentinel.doctest.workspace;
const proc = zentinel.runner;
const Invocation = zentinel.doctest.runner.Invocation;
const json_schema = @import("support/json_schema.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

fn readSchema(a: std.mem.Allocator) !std.json.Value {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "schemas/doctest.report.v1.schema.json", a, std.Io.Limit.limited(1 << 20));
    return std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{});
}

fn outcome(code: i64, stdout: []const u8, stderr: []const u8) proc.RawOutcome {
    return .{ .exit_code = code, .timed_out = false, .crashed = false, .duration_ms = 0, .stdout = stdout, .stderr = stderr };
}

const Exec = struct {
    fn run(ctx: *anyopaque, inv: Invocation) proc.RawOutcome {
        _ = ctx;
        if (std.mem.eql(u8, inv.argv[0], "zentinel")) return outcome(0, "{\"total\": 3}\n", "");
        for (inv.argv) |arg| {
            // The compile_fail example.
            if (std.mem.eql(u8, arg, "--test-no-exec")) {
                return outcome(1, "", "src/doctest.zig:2:23: error: expected type 'u8', found '*const [5:0]u8'\n");
            }
        }
        // Output that is not valid UTF-8 (a lone continuation byte).
        return outcome(0, "", "All 1 tests passed. \x80\xff\n");
    }

    fn materialize(ctx: *anyopaque, plan: workspace.Plan) workspace.MaterializeError!void {
        _ = ctx;
        _ = plan;
    }

    /// Prints what `zig test` prints, so the example's `text output`
    /// expectation holds for the unmutated snippet in the mutation pass too.
    fn snippet(ctx: *anyopaque, mutated: []const u8) proc.RawOutcome {
        _ = ctx;
        const broke = std.mem.find(u8, mutated, "return a - b") != null;
        return outcome(if (broke) 1 else 0, "", if (broke) "1 failed.\n" else "All 1 tests passed.\n");
    }
};

var exec_ctx: u8 = 0;

fn deps() dc.Deps {
    return .{
        .executor = .{ .ctx = &exec_ctx, .runFn = Exec.run },
        .provider = .{ .ctx = &exec_ctx, .materializeFn = Exec.materialize },
    };
}

fn observation() dc.Observation {
    return .{
        .run_id = "doctest_run_19b2c3d4e5f_00aa11bb22cc33dd",
        .started_at = "2026-01-02T03:04:05Z",
        .zentinel_version = "0.0.0",
        .zig_version = "0.17.1",
        .project_root = "<project>",
        .command = "zentinel doctest --file docs/all.md --format json",
    };
}

/// One document with every kind of case and every kind of problem.
const all_shapes =
    \\# Compile-pass
    \\
    \\```zig
    \\pub const answer: u8 = 42;
    \\```
    \\
    \\# Test with expected output
    \\
    \\```zig test
    \\const std = @import("std");
    \\
    \\fn add(a: i32, b: i32) i32 {
    \\    return a + b;
    \\}
    \\
    \\test "add" {
    \\    try std.testing.expect(add(2, 3) == 5);
    \\}
    \\```
    \\
    \\```text output contains
    \\All 1 tests passed.
    \\```
    \\
    \\# Compile failure
    \\
    \\```zig compile_fail
    \\pub fn main() void {
    \\    const value: u8 = "wrong";
    \\    _ = value;
    \\}
    \\```
    \\
    \\```diagnostic expected
    \\error: expected type 'u8'
    \\```
    \\
    \\# CLI
    \\
    \\```bash cli
    \\zentinel list-mutants --format json
    \\```
    \\
    \\```json expected subset
    \\{ "total": 3 }
    \\```
    \\
    \\# Rejected CLI command
    \\
    \\```bash cli
    \\rm -rf build
    \\```
    \\
    \\# Config
    \\
    \\```toml config
    \\[project]
    \\name = "example"
    \\```
    \\
    \\# Config failure with expected output
    \\
    \\```toml config_fail
    \\[backend]
    \\default = "zir"
    \\```
    \\
    \\```text output contains
    \\error
    \\```
    \\
    \\# Mutation example
    \\
    \\```zig before
    \\fn lt(a: i32, b: i32) bool {
    \\    return a < b;
    \\}
    \\```
    \\
    \\```zig after
    \\fn lt(a: i32, b: i32) bool {
    \\    return a <= b;
    \\}
    \\```
    \\
    \\# Invalid: after without before
    \\
    \\```zig after
    \\const x = 1;
    \\```
    \\
    \\# Invalid: unsupported tags
    \\
    \\```zig test compile_fail
    \\const y = 1;
    \\```
    \\
    \\# Invalid: orphan expectation
    \\
    \\```json expected
    \\{}
    \\```
    \\
;

test "a normal doctest report with every case shape validates against the schema" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const schema = try readSchema(a);

    const out = try dc.run(a, .{ .format = .json }, "docs/all.md", all_shapes, observation(), deps());
    // Every kind and every ordinary status the document was written to produce.
    try expectEqual(@as(usize, 11), out.report.cases.len);
    var statuses: std.EnumSet(dreport.Status) = .empty;
    var kinds: std.EnumSet(dreport.CaseKind) = .empty;
    for (out.report.cases) |c| {
        statuses.insert(c.status);
        kinds.insert(c.kind);
    }
    try expect(statuses.contains(.passed) and statuses.contains(.expected_compile_error));
    try expect(statuses.contains(.invalid) and statuses.contains(.skipped));
    try expectEqual(@as(usize, 7), kinds.count());

    const json = try dreport.toJson(a, out.report);
    const instance = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    try expect(json_schema.validate(schema, instance, schema));
    try expectEqual(dreport.Violation.ok, dreport.validate(out.report));
}

test "a mutation-aware doctest report validates against the schema" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const schema = try readSchema(a);

    const out = try dc.runMutate(a, "docs/all.md", all_shapes, observation(), deps(), .{ .ctx = &exec_ctx, .runFn = Exec.snippet });
    try expect(out.report.summary.mutation.total >= 1);
    try expect(out.report.summary.mutation.killed >= 1);
    const json = try dc.mutateToJson(a, out.report);
    const instance = try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
    try expect(json_schema.validate(schema, instance, schema));

    // The schema still tells the two entry shapes apart: a mutation object on
    // an ordinary entry is rejected, and so is a dm_ entry without one.
    const cases = instance.object.getPtr("cases").?.array.items;
    var ordinary: ?*std.json.Value = null;
    var mutant: ?*std.json.Value = null;
    for (cases) |*c| {
        if (std.mem.startsWith(u8, c.object.get("id").?.string, "dm_")) {
            if (mutant == null) mutant = c;
        } else if (ordinary == null) {
            ordinary = c;
        }
    }
    const moved = mutant.?.object.get("mutation").?;
    try ordinary.?.object.put(a, "mutation", moved);
    try expect(!json_schema.validate(schema, instance, schema));
    _ = ordinary.?.object.orderedRemove("mutation");
    try expect(json_schema.validate(schema, instance, schema));
    _ = mutant.?.object.orderedRemove("mutation");
    try expect(!json_schema.validate(schema, instance, schema));
}
