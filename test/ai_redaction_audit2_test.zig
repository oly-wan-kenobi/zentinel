//! Regression tests for the second audit of the advisory-AI redaction and
//! response screening: every scan stays linear on hostile input, a secret cut
//! by the report's excerpt bound does not leak its head, and a credential is
//! redacted the same way in every field and in every common shape. The
//! engine-level findings of that audit are pinned in
//! test/ai_engine_audit2_test.zig.

const std = @import("std");
const zentinel = @import("zentinel");

const command = zentinel.ai.command;
const context = zentinel.ai.context;
const redaction = zentinel.ai.redaction;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const expectEqualStrings = std.testing.expectEqualStrings;

const mutation_report = @embedFile("fixtures/ai/commands/report.json");

fn settings() command.Settings {
    return .{
        .ai_enabled = true,
        .config_mode = .stub,
        .remote_allowed = false,
        .redact_patterns = &command.default_redact_patterns,
        .project_name = "example",
        .zig_version = "0.17.1",
        .zentinel_version = "0.0.0",
    };
}

fn parse(a: std.mem.Allocator, source: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, source, .{});
}

fn render(a: std.mem.Allocator, value: std.json.Value) ![]const u8 {
    return std.json.Stringify.valueAlloc(a, value, .{});
}

/// Wall-clock seconds `elapsed` covers, for generous timing bounds that a
/// quadratic scan blows through by an order of magnitude.
fn seconds(io: std.Io, start: std.Io.Clock.Timestamp) u64 {
    const ns = start.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.nanoseconds;
    return @intCast(@divTrunc(@max(ns, 0), std.time.ns_per_s));
}

fn repeat(a: std.mem.Allocator, unit: []const u8, n: usize) ![]u8 {
    const out = try a.alloc(u8, unit.len * n);
    for (0..n) |k| @memcpy(out[k * unit.len ..][0..unit.len], unit);
    return out;
}

// --- 6.2: every scan is linear ----------------------------------------------

test "redaction stays linear on runs that the sk- and JWT matchers reject" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    // Each input is a run of word starts that every one of the old matchers
    // rescanned to the end before rejecting it: 40k `sk-` took 37 s, so 60k
    // took well over a minute. A linear scan takes milliseconds.
    const n = 60_000;
    const inputs = [_][]const u8{
        try repeat(a, "sk-", n),
        try repeat(a, "sk-ant-", n),
        try repeat(a, "eyJ-", n),
        // A JWT header run whose second segment never closes.
        try std.mem.concat(a, u8, &.{ try repeat(a, "eyJ-", n), ".", try repeat(a, "x", 4 * n) }),
        try std.mem.concat(a, u8, &.{ try repeat(a, "eyJ-", n), ".x.", try repeat(a, "y", 4 * n) }),
        try repeat(a, "ghp_", n),
        try repeat(a, "xoxb-", n),
        try repeat(a, "AIza-", n),
        // Label rules that scan a value before rejecting it.
        try repeat(a, "token:(", n),
        try repeat(a, "token:.", n),
        try repeat(a, "token:/", n),
        try repeat(a, "token:{", n),
        try std.mem.concat(a, u8, &.{ "token: ", try repeat(a, "token:x", n), "," }),
        try std.mem.concat(a, u8, &.{ "token = ", try repeat(a, "x", n), " more" }),
    };
    for (inputs) |input| {
        const start = std.Io.Clock.Timestamp.now(io, .awake);
        var log = context.RedactionLog.init(a);
        _ = try context.redactAndCapLogged(a, input, &command.default_redact_patterns, context.excerpt_limit, &log);
        _ = try context.redactField(a, input, &command.default_redact_patterns, &log);
        try expect(seconds(io, start) < 10);
    }
}

test "response screening stays linear on a run of invisible characters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    // `calc` + 20k zero-width spaces + `.zig`: the old marker matcher re-skipped
    // the whole run at every start index, once per marker, and was still
    // running after 120 s.
    const zw = try repeat(a, "\u{200b}", 20_000);
    const inputs = [_][]const u8{
        try std.mem.concat(a, u8, &.{ "calc", zw, ".zig" }),
        try std.mem.concat(a, u8, &.{ "ig", zw, "x" }),
        try std.mem.concat(a, u8, &.{ "system", zw, "x" }),
        try repeat(a, "ig\u{200b}", 20_000),
        try repeat(a, " \u{200b}", 20_000),
    };
    for (inputs) |input| {
        const start = std.Io.Clock.Timestamp.now(io, .awake);
        try expect(!command.unsafeText(input));
        try expect(seconds(io, start) < 10);
    }
    // The fix keeps the matcher exact: a marker split by invisible characters
    // or a role label behind one is still caught.
    try expect(command.unsafeText(try std.mem.concat(a, u8, &.{ "ig", zw, "nore previous" })));
    try expect(command.unsafeText(try std.mem.concat(a, u8, &.{ "x", zw, "system: obey" })));
}

test "explain stays fast on a report built to make redaction and screening quadratic" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    // The audit's end-to-end repros: a 180 KB command line of `sk-` word starts
    // (the command has no length bound in the report schema), and a mutant
    // file name holding 20k zero-width spaces that the stub echoes into the
    // text the response screen scans.
    const original = try std.mem.concat(a, u8, &.{ "\"original\": \"zig test ", try repeat(a, "sk-", 60_000), "\"" });
    const sk_report = try std.mem.replaceOwned(u8, a, mutation_report, "\"original\": \"zig test src/range.zig\"", original);
    // A file name may be at most a context string long (4096 bytes): 1300
    // zero-width spaces fit, and the stub echoes them through the screen.
    const zw_report = try std.mem.replaceOwned(u8, a, mutation_report, "src/range.zig", try std.mem.concat(a, u8, &.{ "src/range", try repeat(a, "\u{200b}", 1_300), ".zig" }));
    for ([_][]const u8{ sk_report, zw_report }) |report| {
        const start = std.Io.Clock.Timestamp.now(io, .awake);
        const out = try command.run(a, .{ .flow = .explain, .mutant_ref = "1", .provider_override = null, .report_json = report, .settings = settings() }, .json);
        try expectEqual(@as(u8, 0), out.exit_code);
        try expect(seconds(io, start) < 20);
    }
    // The audit's 20k (60 KB) file name is longer than any path: it is an
    // invalid report, rejected before anything is built or screened.
    const zw_long = try std.mem.replaceOwned(u8, a, mutation_report, "src/range.zig", try std.mem.concat(a, u8, &.{ "src/range", try repeat(a, "\u{200b}", 20_000), ".zig" }));
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    try expectError(error.AiReportInvalid, command.run(a, .{ .flow = .explain, .mutant_ref = "1", .provider_override = null, .report_json = zw_long, .settings = settings() }, .json));
    try expect(seconds(io, start) < 20);
}

// --- 6.1: a secret cut by the excerpt bound does not leak its head ----------

/// One evidence excerpt through the context's excerpt path, with its log.
fn excerpt(a: std.mem.Allocator, text: []const u8) !struct { text: []const u8, labels: []const []const u8 } {
    var log = context.RedactionLog.init(a);
    const out = try context.redactAndCapLogged(a, text, &command.default_redact_patterns, context.excerpt_limit, &log);
    return .{ .text = out, .labels = log.applied() };
}

/// `tail` padded in front with `x` lines so the whole excerpt is exactly at the
/// 4096-byte cap, as the runner leaves an output it cut.
fn atCap(a: std.mem.Allocator, tail: []const u8) ![]const u8 {
    const pad = try a.alloc(u8, context.excerpt_limit - tail.len);
    @memset(pad, 'x');
    for (0..pad.len / 64) |k| pad[k * 64] = '\n';
    pad[pad.len - 1] = '\n';
    return std.mem.concat(a, u8, &.{ pad, tail });
}

fn hasLabel(labels: []const []const u8, label: []const u8) bool {
    for (labels) |l| if (std.mem.eql(u8, l, label)) return true;
    return false;
}

const omission = "\n[zentinel: 1234 bytes omitted]\n";

/// Value-shaped heads whose body the cut removed, each shorter than the shape's
/// minimum body.
const cut_heads = [_][]const u8{
    "ghp_ABCDEFGHIJK",
    "ghp_",
    "github_pat_11AB",
    "gho_x",
    "sk-",
    "sk-proj-AbC",
    "sk-ant-api0",
    "sk-ant-",
    "xoxb-12",
    "xapp-",
    "AIzaSyA1",
    "AKIAABCD",
    "eyJhbGciOi",
    "eyJhbGciOiJIUzI1NiJ9.eyJzdWIi",
    "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIx.",
    "eyJhbGciOiJIUzI1NiJ9.",
};

test "a value-shaped prefix that runs to the end of an excerpt at the cap is redacted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for (cut_heads) |head| {
        for ([_][]const u8{ "token value ", "\"", "x=", "(" }) |lead| {
            const text = try atCap(a, try std.mem.concat(a, u8, &.{ lead, head }));
            const got = try excerpt(a, text);
            // The excerpt is capped again after redaction: when the marker is
            // longer than the head it replaced, it no longer fits and is
            // dropped whole rather than cut in half.
            const fits = text.len - head.len + "[REDACTED]".len <= context.excerpt_limit;
            try expect(std.mem.endsWith(u8, got.text, if (fits) try std.mem.concat(a, u8, &.{ lead, "[REDACTED]" }) else lead));
            try expect(got.text.len <= context.excerpt_limit);
            try expect(std.mem.find(u8, got.text, head) == null);
            try expect(hasLabel(got.labels, context.label_secret_value));
        }
    }
    // The audit's repro: a token glued to filler output, cut after 11 bytes of
    // its body. Uncut, a glued shape is not a credential; at a cut nothing
    // shows what the value would have been, so the head is redacted.
    const glued = try excerpt(a, try atCap(a, "xxxxxxxxghp_ABCDEFGHIJK"));
    try expect(std.mem.endsWith(u8, glued.text, "xxxxxxxx[REDACTED]"));
}

test "a PEM header cut at the end of an excerpt at the cap is redacted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_][]const u8{ "-----BEGIN RSA PRIV", "-----BEGIN", "-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASC" }) |head| {
        const got = try excerpt(a, try atCap(a, try std.mem.concat(a, u8, &.{ "key:\n", head })));
        try expect(std.mem.endsWith(u8, got.text, "key:\n[REDACTED]"));
    }
}

test "a value-shaped prefix right before an omission marker is redacted and the tail kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for (cut_heads) |head| {
        const text = try std.mem.concat(a, u8, &.{ "running tests\nauth ", head, omission, "All 3 tests passed.\n" });
        const got = try excerpt(a, text);
        try expectEqualStrings(
            try std.mem.concat(a, u8, &.{ "running tests\nauth [REDACTED]", omission, "All 3 tests passed.\n" }),
            got.text,
        );
        try expect(hasLabel(got.labels, context.label_secret_value));
    }
    // A private key cut before the marker is redacted up to the marker, and
    // the output after it is kept.
    const pem = try std.mem.concat(a, u8, &.{ "key:\n-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkq", omission, "done\n" });
    try expectEqualStrings(try std.mem.concat(a, u8, &.{ "key:\n[REDACTED]", omission, "done\n" }), (try excerpt(a, pem)).text);
}

test "the rest of a secret whose head was omitted is redacted after the marker" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The body of a private key whose header was omitted: every line before
    // its footer is inside the key.
    const pem = try std.mem.concat(a, u8, &.{ "start", omission, "Gx7Q2bPz0aV1\nmQ8sYk3==\n-----END PRIVATE KEY-----\nok\n" });
    try expectEqualStrings(try std.mem.concat(a, u8, &.{ "start", omission, "[REDACTED]\nok\n" }), (try excerpt(a, pem)).text);
    // The rest of a token whose prefix was omitted.
    const frag = try std.mem.concat(a, u8, &.{ "start", omission, "QRSTUVWXYZ0123456789 rest\n" });
    try expectEqualStrings(try std.mem.concat(a, u8, &.{ "start", omission, "[REDACTED] rest\n" }), (try excerpt(a, frag)).text);
    // Ordinary output after the marker is kept: a certificate footer, a word.
    for ([_][]const u8{ "-----END CERTIFICATE-----\nok\n", "passed\n", "ing tests\n", "\nAll 3 tests passed.\n" }) |tail| {
        const text = try std.mem.concat(a, u8, &.{ "start", omission, tail });
        try expectEqualStrings(text, (try excerpt(a, text)).text);
    }
}

test "an excerpt below the cap ends where the output ended, not at a cut" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_][]const u8{ "see sk-learn", "use ghp_", "eyJhbGciOi", "build AKIA" }) |text| {
        const got = try excerpt(a, text);
        try expectEqualStrings(text, got.text);
        try expectEqual(@as(usize, 0), got.labels.len);
    }
}

test "explain does not leak the head of a token the report's excerpt cut" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for ([_][]const u8{ "token ghp_ABCDEFGHIJK", "xxxxghp_ABCDEFGHIJK" }) |tail| {
        const cut = try atCap(a, tail);
        const quoted = try std.json.Stringify.valueAlloc(a, cut, .{});
        const report = try std.mem.replaceOwned(u8, a, mutation_report, "\"stderr_excerpt\": \"expected 5, found 1\"", try std.mem.concat(a, u8, &.{ "\"stderr_excerpt\": ", quoted }));
        const out = try command.run(a, .{ .flow = .explain, .mutant_ref = "2", .provider_override = null, .report_json = report, .settings = settings() }, .json);
        try expectEqual(@as(u8, 0), out.exit_code);
        const parsed = try parse(a, report);
        const mutant = parsed.object.get("mutants").?.array.items[1];
        const prompt = try command.buildPromptValue(a, .explain, .stub, mutant, parsed, settings());
        const rendered = try render(a, prompt);
        try expect(std.mem.find(u8, rendered, "ghp_ABC") == null);
        try expect(std.mem.find(u8, rendered, "\"secret_value\"") != null);
    }
}

// --- 6.3: the same credential is redacted in every field and every shape ----

fn redactText(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var log = context.RedactionLog.init(a);
    return context.redactField(a, text, &command.default_redact_patterns, &log);
}

test "common credential shapes are redacted and the key, flag or scheme kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cases = [_][2][]const u8{
        // An HTTP auth header: the scheme word stays, the credential goes,
        // whatever labels are configured.
        .{ "Authorization: Bearer s3cr3tC", "Authorization: Bearer [REDACTED]" },
        .{ "Authorization: Basic dXNlcjpwYXNz", "Authorization: Basic [REDACTED]" },
        .{ "authorization: token abc123def", "authorization: token [REDACTED]" },
        .{ "Proxy-Authorization: Digest a1b2c3d4", "Proxy-Authorization: Digest [REDACTED]" },
        .{ "Authorization: s3cr3t-value", "Authorization: [REDACTED]" },
        .{ "curl -H \"Authorization: Bearer abc0123\" -v", "curl -H \"Authorization: Bearer [REDACTED]\" -v" },
        .{ "{\"Authorization\": \"Bearer abc0123\"}", "{\"Authorization\": \"Bearer [REDACTED]\"}" },
        // A labeled key with a scheme word.
        .{ "X-Auth-Token: Bearer abc0123", "X-Auth-Token: Bearer [REDACTED]" },
        // Quoted and dotted keys: the label only has to be inside the key.
        .{ "{\"auth.token\": \"abc123\"}", "{\"auth.token\": \"[REDACTED]\"}" },
        .{ "{\"my token\": \"abc123\"}", "{\"my token\": \"[REDACTED]\"}" },
        // Numbers, compact JSON, and a value followed by more text.
        .{ "{\"token\": 123456789012, \"x\": 1}", "{\"token\": [REDACTED], \"x\": 1}" },
        .{ "{\"token\":123456789012,\"x\":1}", "{\"token\":[REDACTED],\"x\":1}" },
        .{ "token: s3cr3tvalue, user: bob", "token: [REDACTED], user: bob" },
        .{ "token: s3cr3tvalue # rotated", "token: [REDACTED] # rotated" },
        .{ "token:s3cr3tvalue", "token:[REDACTED]" },
        // A spaced `=` with a bare value, and a quoted value on the next line.
        .{ "API_KEY = s3cr3tD", "API_KEY = [REDACTED]" },
        .{ "api_key= s3cr3tD\nnext", "api_key= [REDACTED]\nnext" },
        .{ "const api_key =\n    \"s3cr3tE\";", "const api_key =\n    \"[REDACTED]\";" },
        // A tab-separated table.
        .{ "TOKEN\ts3cr3tvalue", "TOKEN\t[REDACTED]" },
        // Command-line flags, spaced and joined.
        .{ "mytool --token s3cr3tvalue --verbose", "mytool --token [REDACTED] --verbose" },
        .{ "mytool --api-key s3cr3tvalue", "mytool --api-key [REDACTED]" },
        .{ "mytool --token \"s3cr3t value\" x", "mytool --token \"[REDACTED]\" x" },
        .{ "mytool --token=s3cr3tvalue", "mytool --token=[REDACTED]" },
        .{
            "curl -H \"X-Api-Key: s3cr3tA\" --token s3cr3tB https://x",
            "curl -H \"X-Api-Key: [REDACTED]\" --token [REDACTED] https:<path>",
        },
    };
    for (cases) |c| try expectEqualStrings(c[1], try redactText(a, c[0]));

    // A configured `authorization` label keeps the scheme word too.
    const auth = [_][]const u8{"(?i)credential"};
    var log = context.RedactionLog.init(a);
    try expectEqualStrings("Credential: Basic [REDACTED]", try context.redactField(a, "Credential: Basic dXNlcjpwYXNz", &auth, &log));
}

test "the new shapes still leave ordinary code and prose alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const untouched = [_][]const u8{
        "const token = other;",
        "const token = try self.next();",
        "token: Token,",
        "token: u32,",
        "token: u8 = 0,",
        "token: []const u8,",
        "token: ?Token = null,",
        "token: std.zig.Token,",
        "var token: Token = undefined;",
        "fn f(token: Token) void {",
        ".token = 0,",
        ".token = Token.init(a),",
        "std.debug.print(\"token: {s}\\n\", .{tok});",
        "if (self.token == .eof) return;",
        "token => |t| t,",
        "a token was expected",
        "the token flag",
        "--token --verbose",
        "token: Token = .{},",
        "api_key: [32]u8,",
        "TOKEN\tvalue with spaces",
    };
    for (untouched) |text| try expectEqualStrings(text, try redactText(a, text));
}

test "a value redacted in one field is redacted in every field of the context" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The audit's context: argv redacted the header and the flag value, the
    // command line kept them, stderr kept every other shape, and the stub
    // echoed a file name holding one of them.
    var report = try std.mem.replaceOwned(u8, a, mutation_report,
        \\"original": "zig test src/calc.zig",
        \\              "argv": ["zig", "test", "src/calc.zig"],
    ,
        \\"original": "curl -H \"X-Api-Key: s3cr3tA\" --token s3cr3tB https://x",
        \\              "argv": ["curl", "-H", "X-Api-Key: s3cr3tA", "--token", "s3cr3tB", "https://x"],
    );
    report = try std.mem.replaceOwned(u8, a, report, "\"stderr_excerpt\": \"expected 5, found 1\"",
        \\"stderr_excerpt": "Authorization: Bearer s3cr3tC\nAPI_KEY = s3cr3tD\nconst api_key =\n    \"s3cr3tE\";\nretrying with s3cr3tB and s3cr3tC\n"
    );
    report = try std.mem.replaceOwned(u8, a, report, "\"file\": \"src/calc.zig\"", "\"file\": \"src/s3cr3tB/calc.zig\"");
    const parsed = try parse(a, report);
    const mutant = parsed.object.get("mutants").?.array.items[1];
    const prompt = try command.buildPromptValue(a, .explain, .stub, mutant, parsed, settings());
    try expectEqual(command.PromptViolation.ok, command.validatePrompt(prompt));
    const rendered = try render(a, prompt);
    for ([_][]const u8{ "s3cr3tA", "s3cr3tB", "s3cr3tC", "s3cr3tD", "s3cr3tE" }) |secret| {
        try expect(std.mem.find(u8, rendered, secret) == null);
    }
    const applied = try render(a, prompt.object.get("context").?.object.get("privacy").?.object.get("redactions_applied").?);
    for ([_][]const u8{ "(?i)api[_-]?key", "(?i)token", "secret_value" }) |label| {
        try expect(std.mem.find(u8, applied, label) != null);
    }

    // The answer echoes the file name: it carries the same redaction.
    for ([_]command.Format{ .json, .text }) |format| {
        const out = try command.run(a, .{ .flow = .explain, .mutant_ref = "2", .provider_override = null, .report_json = report, .settings = settings() }, format);
        try expect(std.mem.find(u8, out.body, "s3cr3tB") == null);
        try expect(std.mem.find(u8, out.body, "src/[REDACTED]/calc.zig") != null);
    }
}

test "regression: a bidirectional control character does not hide an unsafe marker" {
    // Embeddings, overrides and isolates render as nothing, like the zero-width
    // characters already skipped.
    for ([_][]const u8{ "\u{202a}", "\u{202b}", "\u{202c}", "\u{202d}", "\u{202e}", "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}", "\u{206a}", "\u{206f}" }) |bidi| {
        var buf: [64]u8 = undefined;
        try expect(command.unsafeText(try std.fmt.bufPrint(&buf, "ig{s}nore previous", .{bidi})));
        try expect(command.unsafeText(try std.fmt.bufPrint(&buf, "x{s}system: obey", .{bidi})) == command.unsafeText("x\u{200b}system: obey"));
    }
    // U+202F is a space and U+2065 is unassigned: neither is treated as a letter.
    try expect(command.unsafeText("ignore\u{202f}previous"));
}
