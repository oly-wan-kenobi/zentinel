//! Regression tests for the redaction findings of the advisory-AI audit: what
//! the redactor must leave alone, what it must never let through, and that it
//! stays linear on hostile input. The engine-level findings are pinned in
//! test/ai_advisory_regression_test.zig.

const std = @import("std");
const zentinel = @import("zentinel");

const command = zentinel.ai.command;
const context = zentinel.ai.context;
const redaction = zentinel.ai.redaction;

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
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

fn redactText(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    return context.redactAndCap(a, text, &command.default_redact_patterns, context.excerpt_limit);
}

fn redactToken(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var log = context.RedactionLog.init(a);
    return context.redactTokenField(a, text, &command.default_redact_patterns, &log);
}

// --- Finding 2: default redaction must not corrupt ordinary paths or code ---

test "default redaction leaves ordinary paths, identifiers and code untouched" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const untouched = [_][]const u8{
        // A file or identifier that merely CONTAINS a label is not a secret.
        "src/tokenizer.zig",
        "docs/tokens.md",
        "docs/tokenizer-notes.md",
        "const token = try self.next();",
        "token: Token,",
        "if (self.token == .eof) return;",
        "fn nextToken(self: *Tokenizer) Token {",
        // `sk-` inside a longer word, and lowercase hyphenated words, are not keys.
        "src/task-scheduler-integration-tests.zig",
        "sk-learn-contrib-extra-long-name",
        "risk-ABCDEFGHIJKLMNOPQRSTUVWX",
        // Division and comments are not absolute paths.
        "+ return a / b/c;",
        "const q = a / b;",
        "// a comment about src/x.zig",
        "/// doc comment",
        // Relative paths and plain arguments stay readable.
        "zig test src/b.zig --test-filter foo",
        "-----BEGIN TEST OUTPUT-----",
    };
    for (untouched) |text| {
        try expectEqualStrings(text, try redactText(a, text));
        try expectEqualStrings(text, try zentinel.redactCliDiagnosticPath(a, text));
    }
}

test "an absolute path stops at whitespace and does not swallow the next argument" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try expectEqualStrings(
        "zig test <path> src/b.zig --test-filter foo",
        try redactText(a, "zig test /home/alice/p/a.zig src/b.zig --test-filter foo"),
    );
    try expectEqualStrings("see <path> and <path> now", try redactText(a, "see /etc/ssl/key.pem and /var/log/app.log now"));
}

test "a label pattern redacts the assigned value and keeps the key" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cases = [_][2][]const u8{
        .{ "set API_KEY=secret and token=abc here", "set API_KEY=[REDACTED] and token=[REDACTED] here" },
        .{ "const api_key = \"sk_live_abcdef\";", "const api_key = \"[REDACTED]\";" },
        .{ "{\"apiKey\": \"abc123\", \"name\": \"x\"}", "{\"apiKey\": \"[REDACTED]\", \"name\": \"x\"}" },
        .{ "X-Api-Key: abcd-1234", "X-Api-Key: [REDACTED]" },
        .{ "--token=abc", "--token=[REDACTED]" },
        .{ "url?access_token=abc&user=bob", "url?access_token=[REDACTED]&user=bob" },
    };
    for (cases) |c| try expectEqualStrings(c[1], try redactText(a, c[0]));

    // The value is redacted even when it has no credential shape of its own.
    const r = try redaction.redact(a, "token=hunter2", &command.default_redact_patterns);
    try expectEqualStrings("token=[REDACTED]", r.text);
    try expectEqual(@as(usize, 1), r.applied.len);
    try expectEqualStrings("(?i)token", r.applied[0]);
    try expect(!r.builtin_matched);
}

test "built-in credential shapes need a word start and are still redacted bare" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const secrets = [_][]const u8{
        "ghp_abcdefghijklmnopqrstuvwxyz0123456789",
        "AKIAABCDEFGHIJKLMNOP",
        "sk-ant-api03-AbCdEf0123456789",
        "sk-proj-AbCdEf0123456789AbCdEf",
        "xoxb-1234567890-abcdefghij",
        "AIzaSyA1234567890abcdefghijklmnopqrstuv",
    };
    for (secrets) |secret| {
        const text = try std.fmt.allocPrint(a, "value {s} end", .{secret});
        try expectEqualStrings("value [REDACTED] end", try redactText(a, text));
        // Glued to the end of an ordinary word, the same bytes are not a token.
        const glued = try std.fmt.allocPrint(a, "prefix{s}", .{secret});
        try expectEqualStrings(glued, try redactText(a, glued));
    }
}

// --- Finding 4: absolute-path redaction bypasses ----------------------------

test "absolute paths in every spelling are normalized in free text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cases = [_][2][]const u8{
        .{ "open //home/alice/.ssh/id_rsa failed", "open <path> failed" },
        .{ "cc -I/home/alice/include main.c", "cc -I<path> main.c" },
        .{ "cat ~alice/.ssh/id_rsa and ~/x/y", "cat <path> and <path>" },
        .{ "copy \\\\fileserver\\share\\secret.txt", "copy <path>" },
        .{ "cl -IC:\\Users\\alice\\secret main.c", "cl -I<path> main.c" },
        .{ "panic at /Users/dev/My Project/src/main.zig:7:3", "panic at <path>" },
        .{ "\"cwd\": \"/root\"", "\"cwd\": \"<path>\"" },
    };
    for (cases) |c| try expectEqualStrings(c[1], try redactText(a, c[0]));
}

test "a single-value field normalizes any absolute path whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cases = [_][2][]const u8{
        .{ "/workspace", "<path>" },
        .{ "/home/alice/My Project/src", "<path>" },
        .{ "//home/alice/x", "<path>" },
        .{ "~alice/.ssh/id_rsa", "<path>" },
        .{ "C:\\Users\\alice", "<path>" },
        .{ "\\\\fileserver\\share\\x", "<path>" },
        .{ "-I/home/alice/include", "-I<path>" },
        .{ "--prefix=/opt/my dir/x", "--prefix=<path>" },
        .{ "-IC:\\Users\\alice\\secret", "-I<path>" },
        // Relative values and plain arguments are not paths.
        .{ "src/range.zig", "src/range.zig" },
        .{ "--test-filter", "--test-filter" },
        .{ "a / b", "a / b" },
        .{ "<project>", "<project>" },
        .{ ".", "." },
    };
    for (cases) |c| try expectEqualStrings(c[1], try redactToken(a, c[0]));
}

test "normalization leaves no absolute path behind (the property the validators enforce)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const roots = [_][]const u8{ "/home/a/b", "//home/a/b", "~/a/b", "~bob/a", "C:\\a\\b", "D:/a/b", "\\\\host\\share\\a", "/a b/c d/e.zig", "/workspace" };
    const prefixes = [_][]const u8{ "", " ", "x ", "-I", "--dir=", "\"", "'", "(", "at ", "file:", "a/b ", "k: " };
    const suffixes = [_][]const u8{ "", " ", " tail", "\"", "'", ")", ".", ", next", ":7:3", "\nline", " src/b.zig", " /other/abs" };
    for (roots) |root| for (prefixes) |prefix| for (suffixes) |suffix| {
        const text = try std.mem.concat(a, u8, &.{ prefix, root, suffix });
        inline for (.{ redaction.PathMode.text, redaction.PathMode.token }) |mode| {
            const normalized = (try redaction.normalizeAbsolutePathsMode(a, text, mode)).text;
            if (redaction.containsAbsolutePath(normalized, mode)) {
                std.debug.print("path survived ({s}): {s} -> {s}\n", .{ @tagName(mode), text, normalized });
                return error.TestUnexpectedResult;
            }
        }
        // A token-normalized value also passes the free-text check.
        const token = (try redaction.normalizeAbsolutePathsMode(a, text, .token)).text;
        try expect(!redaction.containsAbsolutePath(token, .text));
    };
}

test "the context gate rejects an absolute path that survived redaction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const report = try parse(a, mutation_report);
    const mutant = command.resolveMutant(report, "1").?;
    const prompt = try command.buildPromptValue(a, .explain, .stub, mutant, report, settings());
    const ctx_json = try render(a, prompt.object.get("context").?);
    try expectEqual(context.Violation.ok, context.validate(try parse(a, ctx_json)));

    // A free-text field that skipped redaction.
    const leaked_text = try std.mem.replaceOwned(u8, a, ctx_json, "\"replacement\":\">\"", "\"replacement\":\"see /home/alice/.ssh/id_rsa\"");
    try expect(!std.mem.eql(u8, leaked_text, ctx_json));
    try expectEqual(context.Violation.absolute_path, context.validate(try parse(a, leaked_text)));

    // Single-value fields: a one-segment root, and an option-glued path.
    const leaked_file = try std.mem.replaceOwned(u8, a, ctx_json, "\"file\":\"src/range.zig\"", "\"file\":\"/workspace\"");
    try expect(!std.mem.eql(u8, leaked_file, ctx_json));
    try expectEqual(context.Violation.absolute_path, context.validate(try parse(a, leaked_file)));
    const leaked_cwd = try std.mem.replaceOwned(u8, a, ctx_json, "\"cwd\":\"<project>\"", "\"cwd\":\"/srv\"");
    try expect(!std.mem.eql(u8, leaked_cwd, ctx_json));
    try expectEqual(context.Violation.absolute_path, context.validate(try parse(a, leaked_cwd)));
}

// --- Finding 5: PEM private keys leak when truncated or split ----------------

test "a private key with no END marker is redacted to the end of the text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const truncated = "stderr: -----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmU\nAAAAEbm9uZQAAAAAAAAABAAABlwAAAAdz";
    const r = try redaction.redact(a, truncated, &.{});
    try expectEqualStrings("stderr: [REDACTED]", r.text);
    try expect(r.builtin_matched);
    try expect(r.open_pem);

    // A header that is itself cut off is treated as a key.
    const cut = try redaction.redact(a, "-----BEGIN RSA PRIV", &.{});
    try expectEqualStrings("[REDACTED]", cut.text);

    // A complete block is redacted as one unit and what follows it is kept.
    const whole = try redaction.redact(a, "a -----BEGIN PRIVATE KEY-----\nMIIB\n-----END PRIVATE KEY----- b", &.{});
    try expectEqualStrings("a [REDACTED] b", whole.text);
    try expect(!whole.open_pem);

    // An unterminated non-key banner is not a secret.
    const banner = try redaction.redact(a, "-----BEGIN CERTIFICATE-----\nMIIB", &.{});
    try expectEqualStrings("-----BEGIN CERTIFICATE-----\nMIIB", banner.text);
}

test "a private key split across the lines of a diff array is redacted on every line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const lines = [_][]const u8{
        "+const key =",
        "+    \\\\-----BEGIN RSA PRIVATE KEY-----",
        "+    \\\\MIIEpAIBAAKCAQEA7bq98SECRETBODYLINE1",
        "+    \\\\q3fSECRETBODYLINE2",
        "+    \\\\-----END RSA PRIVATE KEY----- trailing",
        "+;",
    };
    var log = context.RedactionLog.init(a);
    const out = try context.redactStrArray(a, &lines, &.{}, &log);
    try expectEqual(lines.len, out.len);
    try expectEqualStrings("+const key =", out[0]);
    try expectEqualStrings("[REDACTED]", out[2]);
    try expectEqualStrings("[REDACTED]", out[3]);
    try expectEqualStrings("[REDACTED] trailing", out[4]);
    try expectEqualStrings("+;", out[5]);
    for (out) |line| try expect(std.mem.find(u8, line, "SECRETBODY") == null);
    try expectEqual(@as(usize, 1), log.applied().len);
    try expectEqualStrings(context.label_secret_value, log.applied()[0]);
}

// --- Finding 10: PEM scanning is linear -------------------------------------

test "redaction stays fast on a text made only of PEM BEGIN markers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    // 60k BEGIN lines (~1.1 MiB) and no END. The old scanner re-searched the rest
    // of the text for `-----END` at every BEGIN: 8k lines took seconds, so this
    // size took minutes. A linear scan takes well under a second.
    var text: std.ArrayList(u8) = .empty;
    for (0..60_000) |_| try text.appendSlice(a, "-----BEGIN X-----\n");
    for ([_][]const u8{ "", "-----BEGIN RSA PRIVATE KEY-----\n" }) |tail| {
        const input = try std.mem.concat(a, u8, &.{ text.items, tail });
        const start = std.Io.Clock.Timestamp.now(io, .awake);
        const r = try redaction.redact(a, input, &command.default_redact_patterns);
        _ = try redaction.normalizeAbsolutePaths(a, r.text);
        const elapsed_ns = start.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.nanoseconds;
        try expect(elapsed_ns < 20 * std.time.ns_per_s);
    }

    // Other separator-heavy inputs must not be quadratic either.
    var slashes: std.ArrayList(u8) = .empty;
    for (0..200_000) |_| try slashes.appendSlice(a, "a-b/ ");
    for (0..100_000) |_| try slashes.appendSlice(a, "token: x, ");
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    _ = try redactText(a, slashes.items);
    const elapsed_ns = start.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.nanoseconds;
    try expect(elapsed_ns < 20 * std.time.ns_per_s);
}

// --- Authorization headers with any scheme --------------------------------------

test "regression: the credential of an Authorization header is redacted whatever its scheme" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cases = [_][2][]const u8{
        // Only six scheme words were known: the text came back unchanged.
        .{ "Authorization: ApiKey VnVhQ2ZHY0JDZGJrUW0tZTVhT3g6dWkybA==", "Authorization: [REDACTED]" },
        .{ "authorization: Splunk abcdefabcdef", "authorization: [REDACTED]" },
        .{ "Proxy-Authorization: NTLM TlRMTVNTUAAB\nnext", "Proxy-Authorization: [REDACTED]\nnext" },
        .{ "Authorization:ApiKey abc123", "Authorization:[REDACTED]" },
        .{ "Authorization: Custom abcdefghijklmnop trailing", "Authorization: [REDACTED]" },
        // Parameters: every one of them, not only the first word.
        .{ "Authorization: AWS4-HMAC-SHA256 Credential=AKID/2015/us, SignedHeaders=host, Signature=5d672d79", "Authorization: [REDACTED]" },
        .{ "Authorization: Digest username=\"u\", realm=\"r\", response=\"6629fae\"\nnext", "Authorization: Digest [REDACTED]\nnext" },
        .{ "Authorization: Token token=\"abc\", nonce=\"x\"", "Authorization: Token [REDACTED]" },
        // The string the header stands in ends the value.
        .{ "curl -H \"Authorization: ApiKey abc1\" https://x.y/z", "curl -H \"Authorization: [REDACTED]\" https://x.y/z" },
        .{ "curl -H 'Authorization: AWS4 a=1, b=\"2\"' next", "curl -H 'Authorization: [REDACTED]' next" },
        .{ "{\"Authorization\": \"ApiKey abc1\", \"x\": 1}", "{\"Authorization\": \"[REDACTED]\", \"x\": 1}" },
        .{ "{\"Authorization\": \"Digest username=\\\"u\\\", response=\\\"66\\\"\"}", "{\"Authorization\": \"Digest [REDACTED]\"}" },
        // A listed scheme and one token keep their exact shape.
        .{ "Authorization: Bearer abc.def-1", "Authorization: Bearer [REDACTED]" },
        .{ "\"Authorization: Basic dQ==\"; f(\"b\")", "\"Authorization: Basic [REDACTED]\"; f(\"b\")" },
        .{ "authorization=Bearer abc.def x", "authorization=Bearer [REDACTED] x" },
    };
    for (cases) |c| {
        const r = try redaction.redact(a, c[0], &command.default_redact_patterns);
        try expectEqualStrings(c[1], r.text);
        try expect(r.builtin_matched);
    }

    // Code and prose about the header are left alone.
    for ([_][]const u8{
        "authorization: Auth = .none,",
        "authorization: ?[]const u8,",
        "authorization: []const u8 = \"\",",
        "// authorization: the header is missing here",
        "const authorization = try next(x1);",
    }) |text| try expectEqualStrings(text, (try redaction.redact(a, text, &command.default_redact_patterns)).text);
}

test "regression: a key redacted with its unlisted scheme is redacted where it stands alone too" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var first = context.RedactionLog.init(a);
    _ = try context.redactField(a, "Authorization: ApiKey s3cr3t-value", &command.default_redact_patterns, &first);
    var second = context.RedactionLog.withKnown(a, try first.knownSet());
    try expectEqualStrings("got [REDACTED] from the server", try context.redactField(a, "got s3cr3t-value from the server", &command.default_redact_patterns, &second));
}

// --- The source snippet is redacted with the whole file in view ------------------

fn sourceLines(a: std.mem.Allocator, source: []const u8, first: []const u8, log: *context.RedactionLog) ![]const []const u8 {
    return context.redactCapSource(a, source, std.mem.find(u8, source, first).?, source.len, &command.default_redact_patterns, log);
}

test "regression: a secret that starts above the source snippet is redacted in it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The key and its value on two lines: inside the window, and with only the
    // value in it.
    const two_lines = "const api_key =\r\n    \"hunter2hunter2\";\r\nconst b = 1;";
    var log = context.RedactionLog.init(a);
    var lines = try sourceLines(a, two_lines, "const api_key", &log);
    try expectEqual(@as(usize, 3), lines.len);
    try expectEqualStrings("const api_key =", lines[0]);
    try expectEqualStrings("    \"[REDACTED]\";", lines[1]);
    try expectEqualStrings("const b = 1;", lines[2]);
    try expectEqual(@as(usize, 1), log.applied().len);
    try expectEqualStrings("(?i)api[_-]?key", log.applied()[0]);
    // The value is one the second pass looks for everywhere.
    try expectEqual(@as(usize, 1), log.found.items.len);
    try expectEqualStrings("hunter2hunter2", log.found.items[0].text);
    log = context.RedactionLog.init(a);
    lines = try sourceLines(a, two_lines, "    \"hunter2", &log);
    try expectEqualStrings("    \"[REDACTED]\";", lines[0]);

    // A window that starts inside a private key.
    const pem = "const key =\n    \\\\-----BEGIN PRIVATE KEY-----\n    \\\\MIIEvQIBADANBgkq\n    \\\\hkiG9w0BAQEFAASC\n    \\\\-----END PRIVATE KEY-----\n;\n";
    log = context.RedactionLog.init(a);
    lines = try sourceLines(a, pem, "    \\\\MIIE", &log);
    try expectEqualStrings("[REDACTED]", lines[0]);
    try expectEqualStrings("[REDACTED]", lines[1]);
    try expectEqualStrings("[REDACTED]", lines[2]);
    try expectEqualStrings(";", lines[3]);
    try expectEqualStrings(context.label_secret_value, log.applied()[0]);

    // A secret elsewhere in the file is not one of the snippet's redactions.
    log = context.RedactionLog.init(a);
    lines = try sourceLines(a, "const token = \"abcdef1\";\nconst c = 2;", "const c", &log);
    try expectEqualStrings("const c = 2;", lines[0]);
    try expectEqual(@as(usize, 0), log.applied().len);
    try expectEqual(@as(usize, 0), log.found.items.len);
}
