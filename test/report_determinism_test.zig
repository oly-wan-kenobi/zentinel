const std = @import("std");
const zentinel = @import("zentinel");

const rc = zentinel.run_command;
const runner = zentinel.runner;
const report = zentinel.report;
const mutant_runner = zentinel.mutant_runner;
const mutant = zentinel.mutant;
const config = zentinel.config;

const expectEqualStrings = std.testing.expectEqualStrings;
const expect = std.testing.expect;

// One arithmetic_add_sub mutant, no same-file tests (so selection does not narrow).
const add_src = "pub fn add(a: i32, b: i32) i32 {\n    return a + b;\n}\n";

const cfg_toml =
    \\[project]
    \\name = "det"
    \\
    \\[mutators]
    \\enabled = ["arithmetic_add_sub"]
    \\
    \\[test]
    \\commands = ["zig build test"]
    \\
;

// The mutant is killed; its stderr is a panic-style stack trace carrying an ASLR
// pointer address and an absolute machine path -- the two pieces that differ
// between real runs (and across machines) but must not make reports differ.
const RunEnv = struct { arena: std.mem.Allocator, stderr: []const u8, duration: u64 };

fn baselineCmd(ctx: *anyopaque, argv: []const []const u8) runner.RawOutcome {
    _ = ctx;
    _ = argv;
    return .{ .exit_code = 0, .timed_out = false, .crashed = false, .duration_ms = 1, .stdout = "", .stderr = "" };
}
fn mutantCmd(ctx: *anyopaque, argv: []const []const u8) runner.RawOutcome {
    _ = argv;
    const env: *RunEnv = @ptrCast(@alignCast(ctx));
    return .{ .exit_code = 1, .timed_out = false, .crashed = false, .duration_ms = env.duration, .stdout = "", .stderr = env.stderr };
}
fn mutantRunFn(ctx: *anyopaque, m: mutant.Mutant, source: []const u8, commands: []const []const u8, mode: report.Mode) mutant_runner.MutationResult {
    const env: *RunEnv = @ptrCast(@alignCast(ctx));
    const ex = runner.Executor{ .ctx = env, .runFn = mutantCmd };
    return mutant_runner.run(env.arena, m, source, .created, commands, "<project>", ex, mode) catch @panic("mutant run failed");
}

fn buildReport(a: std.mem.Allocator, env: *RunEnv, observation: rc.Observation) !report.Report {
    var diag: config.Diagnostic = .{};
    const cfg = try config.load(a, cfg_toml, &diag);
    const files = [_]rc.FileSource{.{ .path = "src/add.zig", .source = add_src }};
    const baseline_executor = runner.Executor{ .ctx = env, .runFn = baselineCmd };
    const mutant_executor = rc.MutantRunner{ .ctx = env, .runFn = mutantRunFn };
    const outcome = try rc.run(a, cfg, &files, .{}, baseline_executor, mutant_executor, observation);
    return outcome.report;
}

fn obs(run_id: []const u8, started_at: []const u8, duration: u64) rc.Observation {
    return .{ .run_id = run_id, .started_at = started_at, .project_root = "<project>", .zentinel_version = "0.0.0", .zig_version = "0.17.1", .config_hash = "sha256:0", .duration_ms = duration };
}

test "repeated runs whose excerpts differ only in addresses and absolute paths normalize equal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Two real runs of the same project on different machines / process layouts:
    // the killed mutant's stderr carries a different ASLR address and a different
    // absolute source path, plus different run id / timestamp / durations.
    // The two stderr strings differ ONLY in an ASLR pointer address and an
    // absolute source path (the two pieces the report normalizes); everything else
    // is identical, matching the audit repro.
    var env1 = RunEnv{
        .arena = a,
        .stderr = "thread 1 panic: reached unreachable code\n/home/alice/proj/src/add.zig:2:5: 0xaaaa1111 in add (test)\n    return a + b;\n",
        .duration = 7,
    };
    var env2 = RunEnv{
        .arena = a,
        .stderr = "thread 1 panic: reached unreachable code\n/Users/bob/checkout/src/add.zig:2:5: 0xbbbbbbbb2222 in add (test)\n    return a + b;\n",
        .duration = 113,
    };

    const r1 = try buildReport(a, &env1, obs("run_aaaaaaaaaaaaaaaaaaaa", "1970-01-01T00:00:00Z", 5));
    const r2 = try buildReport(a, &env2, obs("run_bbbbbbbbbbbbbbbbbbbb", "2026-05-31T12:34:56Z", 99));

    // Both runs killed the mutant; sanity-check the evidence is actually present
    // so the comparison is meaningful (not equal because excerpts are empty).
    try expect(r1.mutants.len == 1);
    try expect(r1.mutants[0].result.status == .killed);
    try expect(r1.mutants[0].result.commands.len >= 1);
    try expect(r1.mutants[0].result.commands[0].evidence.stderr_excerpt.len > 0);

    const n1 = try report.normalizeForComparison(a, try report.toJson(a, r1));
    const n2 = try report.normalizeForComparison(a, try report.toJson(a, r2));
    try expectEqualStrings(n1, n2);
}

test "normalizeExcerpt replaces hex addresses and absolute paths but keeps other text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const raw = "panic at /Users/oli/zentinel/src/x.zig:7:3: 0xdeadBEEF in f (line a + b)";
    const norm = try report.normalizeExcerpt(a, raw);
    // The address and the absolute path are gone; the surrounding prose stays.
    try expect(std.mem.find(u8, norm, "0xdeadBEEF") == null);
    try expect(std.mem.find(u8, norm, "/Users/oli") == null);
    try expect(std.mem.find(u8, norm, "0x<addr>") != null);
    try expect(std.mem.find(u8, norm, "<path>") != null);
    try expect(std.mem.find(u8, norm, "panic at ") != null);
    try expect(std.mem.find(u8, norm, "in f (line a + b)") != null);

    // Two excerpts differing only in the address and the absolute path normalize
    // to identical bytes.
    const other = try report.normalizeExcerpt(a, "panic at /home/ci/build/src/x.zig:7:3: 0x12 in f (line a + b)");
    try expectEqualStrings(norm, other);

    const spaced = try report.normalizeExcerpt(a, "panic at \"/Users/oli/My Project/src/x.zig:7:3\"");
    try expectEqualStrings("panic at \"<path>\"", spaced);
    const unquoted_spaced = try report.normalizeExcerpt(a, "panic at /Users/oli/My Project/src/x.zig:7:3");
    try expectEqualStrings("panic at <path>", unquoted_spaced);
    const windows = try report.normalizeExcerpt(a, "panic at C:\\Users\\oli\\My Project\\src\\x.zig:7:3");
    try expectEqualStrings("panic at <path>", windows);
}

test "normalizeExcerpt preserves Zig // and /// comment markers in stderr excerpts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A `//`-led run is a Zig comment marker, not an absolute path. Committed
    // report excerpts that quote source lines must keep the comment intact rather
    // than collapsing it to `<path>`.
    try expectEqualStrings("// boundary off-by-one", try report.normalizeExcerpt(a, "// boundary off-by-one"));
    try expectEqualStrings("/// doc comment", try report.normalizeExcerpt(a, "/// doc comment"));

    // A real absolute path on the same line is still redacted; the comment stays.
    try expectEqualStrings(
        "keep // and <path>",
        try report.normalizeExcerpt(a, "keep // and /home/ci/build/key"),
    );
}

test "normalizeExcerpt replaces invalid UTF-8 so report output stays valid" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A lone high byte / truncated multibyte / surrogate sequence in captured
    // output must not survive into the excerpt, or report.json is not valid UTF-8
    // (RFC 8259 8.1) and the JUnit <system-out> text is not well-formed XML.
    const dirty = "panic: \xff\xfe bad \xed\xa0\x80 end";
    const clean = try report.normalizeExcerpt(a, dirty);
    try expect(std.unicode.utf8ValidateSlice(clean));
    try expect(std.mem.find(u8, clean, "panic:") != null);
    try expect(std.mem.find(u8, clean, "bad") != null);
    try expect(std.mem.find(u8, clean, "end") != null);

    // Valid UTF-8, including multibyte text, passes through untouched.
    try expectEqualStrings("café ☕ works", try report.normalizeExcerpt(a, "café ☕ works"));
}

test "normalizeExcerpt redacts absolute paths after `=`/`:`/`>` and in scheme:// URIs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The boundary that introduces a `/`-rooted path is not only whitespace/quote/
    // bracket: build & test output routinely glues a path to a preceding `=`, `:`
    // or `>` (`key=/abs`, `note:/abs`, redirection `2>/abs`) or embeds it in a
    // `scheme://` URI. Each of these must collapse to `<path>` so the absolute
    // developer path never lands in the committed report and the excerpt bytes are
    // identical across machines.
    try expectEqualStrings("root=<path>", try report.normalizeExcerpt(a, "root=/Users/dev/secret/leak.zig"));
    try expectEqualStrings("note:<path>", try report.normalizeExcerpt(a, "note:/home/ci/build/x.zig"));
    try expectEqualStrings("wrote><path>", try report.normalizeExcerpt(a, "wrote>/Users/dev/out/leak.zig"));
    try expectEqualStrings("see file:<path> now", try report.normalizeExcerpt(a, "see file:///Users/dev/secret/leak.zig now"));

    // Determinism: the same line from two different machines normalizes to one
    // byte sequence (the whole point of normalizeExcerpt).
    const alice = try report.normalizeExcerpt(a, "cache_dir=/Users/alice/proj/.zig-cache failed");
    const bob = try report.normalizeExcerpt(a, "cache_dir=/Users/bob/work/.zig-cache failed");
    try expectEqualStrings("cache_dir=<path> failed", alice);
    try expectEqualStrings(alice, bob);

    // A lone division operator and a relative segment after `=` are NOT paths
    // (single segment / no leading slash): they survive unchanged.
    try expectEqualStrings("n=a/b", try report.normalizeExcerpt(a, "n=a/b"));
    try expectEqualStrings("x=/tmp", try report.normalizeExcerpt(a, "x=/tmp"));
}

test "report.isoTimestamp formats epoch-ms as second-precision UTC ISO-8601" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The single formatter now shared by the run observation (run.started_at) and
    // the doctest run, replacing two byte-identical inline blocks in cli.zig.
    try expectEqualStrings("1970-01-01T00:00:00Z", try report.isoTimestamp(a, 0));
    try expectEqualStrings("2001-09-09T01:46:40Z", try report.isoTimestamp(a, 1_000_000_000_000));
    // Sub-second milliseconds truncate down to the whole second.
    try expectEqualStrings("1970-01-01T00:00:01Z", try report.isoTimestamp(a, 1_999));
    // A negative (pre-epoch / unset clock) input clamps to the epoch, never panics.
    try expectEqualStrings("1970-01-01T00:00:00Z", try report.isoTimestamp(a, -1_000));
}

test "normalizeForComparison only replaces the exact run id, not unrelated run_-prefixed strings" {
    // Regression: the normalizer used to scan for the literal `"run_` prefix and
    // replace the whole quoted token, so an unrelated quoted string starting
    // with `run_` (an argv entry, a file path, a test name) was collapsed to
    // "<run-id>", corrupting the deterministic comparison. The fix extracts the
    // exact run id from the `id` field and substitutes only that string.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const json =
        \\{
        \\  "run": {
        \\    "id": "run_aaaaaaaaaaaaaaaaaaaa",
        \\    "started_at": "2026-07-03T00:00:00Z"
        \\  },
        \\  "argv": ["run_specs", "--flag"],
        \\  "file": "src/run_utils/helpers.zig",
        \\  "duration_ms": 42
        \\}
    ;
    const norm = try report.normalizeForComparison(a, json);

    // The real run id is normalized everywhere (here only in run.id).
    try expect(std.mem.find(u8, norm, "run_aaaaaaaaaaaaaaaaaaaa") == null);
    try expect(std.mem.find(u8, norm, "\"id\": \"<run-id>\"") != null);

    // Unrelated `run_`-prefixed strings are preserved verbatim.
    try expect(std.mem.find(u8, norm, "\"run_specs\"") != null);
    try expect(std.mem.find(u8, norm, "src/run_utils/helpers.zig") != null);

    // duration_ms and started_at are still normalized.
    try expect(std.mem.find(u8, norm, "<duration>") != null);
    try expect(std.mem.find(u8, norm, "\"started_at\": \"<started-at>\"") != null);
}

test "regression: normalizeExcerpt replaces the OS thread id of a panic header" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Two real runs of the same killed mutant differed in exactly this id
    // (`thread 10558 panic` vs `thread 10728 panic`), which made the report
    // differ between runs although the spec promises identical excerpts for
    // mutants killed by a panic.
    const one = try report.normalizeExcerpt(a, "error: 'main.test.at' terminated with signal ABRT with stderr:\n       thread 10558 panic: index out of bounds: index 3, len 3\n");
    const two = try report.normalizeExcerpt(a, "error: 'main.test.at' terminated with signal ABRT with stderr:\n       thread 10728 panic: index out of bounds: index 3, len 3\n");
    try expectEqualStrings(one, two);
    try expectEqualStrings("error: 'main.test.at' terminated with signal ABRT with stderr:\n       thread <tid> panic: index out of bounds: index 3, len 3\n", one);
    // At the very start of the stream (direct `zig test`), too.
    try expectEqualStrings("thread <tid> panic: reached unreachable code\n", try report.normalizeExcerpt(a, "thread 7 panic: reached unreachable code\n"));

    // Only the panic header is touched: other numbers after the word `thread`,
    // and words that merely end in it, are the program's own text.
    try expectEqualStrings("thread 3 of 8 started", try report.normalizeExcerpt(a, "thread 3 of 8 started"));
    try expectEqualStrings("thread 12 panicked earlier", try report.normalizeExcerpt(a, "thread 12 panicked earlier"));
    try expectEqualStrings("multithread 5 panic: x", try report.normalizeExcerpt(a, "multithread 5 panic: x"));
    try expectEqualStrings("thread panic: x", try report.normalizeExcerpt(a, "thread panic: x"));
}
