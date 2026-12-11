// Layer: deterministic_core
//
// JUnit XML report renderer (docs/REPORT_FORMAT.md "JUnit Output"). A CI
// integration format derived from the canonical report; it is NOT the canonical
// mutation report. Diagnostic mode never represents survivors as failures; only
// strict survivor-failing mode (the run command's --fail-on-survivors) emits
// <failure type="zentinel.survived">. Suite counts are derived from the emitted
// testcases. Pure: returns bytes, normalizes time to 0 for deterministic
// snapshots.
const std = @import("std");
const report = @import("report.zig");

/// Render the report as a JUnit testsuite. `strict` enables survivor-failing
/// mode (survived mutants additionally emit a <failure>).
pub fn render(arena: std.mem.Allocator, rep: report.Report, strict: bool) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;

    // Derive suite counts from what will be emitted.
    var tests: u32 = 0;
    var failures: u32 = 0;
    var errors: u32 = 0;
    var skipped: u32 = 0;
    if (rep.run.status == .baseline_failed or rep.run.status == .internal_error) {
        tests = 1;
        errors = 1;
    } else {
        for (rep.mutants) |m| {
            tests += 1;
            switch (m.result.status) {
                .survived => if (strict) {
                    failures += 1;
                },
                .timeout, .compiler_crash, .invalid => errors += 1,
                .skipped => skipped += 1,
                .killed, .compile_error => {},
            }
        }
    }

    try out.appendSlice(arena, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
    try out.print(arena, "<testsuite name=\"zentinel.mutation\" tests=\"{d}\" failures=\"{d}\" errors=\"{d}\" skipped=\"{d}\" time=\"0\">\n", .{ tests, failures, errors, skipped });

    if (rep.run.status == .baseline_failed) {
        try out.appendSlice(arena, "  <testcase classname=\"zentinel.run\" name=\"baseline\">\n");
        try out.appendSlice(arena, "    <error type=\"zentinel.baseline_failed\" message=\"baseline failed; no mutants run\"></error>\n");
        try emitBaselineEvidence(arena, &out, rep);
        try out.appendSlice(arena, "  </testcase>\n");
    } else if (rep.run.status == .internal_error) {
        // Mirror the baseline_failed run-level testcase: a single error testcase,
        // no mutant testcases. `validate` guarantees `run.error` is non-null; its
        // arbitrary message is escaped as an XML attribute value.
        try out.appendSlice(arena, "  <testcase classname=\"zentinel.run\" name=\"internal_error\">\n");
        const message = if (rep.run.@"error") |e| e.message else "internal error";
        try out.print(arena, "    <error type=\"zentinel.internal_error\" message=\"{s}\"></error>\n", .{try escapeAttr(arena, message)});
        try out.appendSlice(arena, "  </testcase>\n");
    } else {
        for (rep.mutants) |m| try emitMutant(arena, &out, m, strict);
    }

    try out.appendSlice(arena, "</testsuite>\n");
    return out.toOwnedSlice(arena);
}

fn emitMutant(arena: std.mem.Allocator, out: *std.ArrayList(u8), m: report.Mutant, strict: bool) std.mem.Allocator.Error!void {
    const name = try arena.print("{d} {s} {s}:{d}", .{ m.display_id, m.operator, m.file, m.span.line_start });
    try out.print(arena, "  <testcase classname=\"zentinel.mutant\" name=\"{s}\">\n", .{try escapeAttr(arena, name)});

    // Properties: mutant + per-command structured evidence.
    try out.appendSlice(arena, "    <properties>\n");
    try prop(arena, out, "mutant_id", m.id);
    try prop(arena, out, "backend", @tagName(m.backend));
    try prop(arena, out, "backend_stability", @tagName(m.backend_stability));
    try prop(arena, out, "operator", m.operator);
    try prop(arena, out, "operator_stability", @tagName(m.operator_stability));
    try prop(arena, out, "status", @tagName(m.result.status));
    // SEM-1c: the compiler's actual verdict for this mutant (empirical once it has
    // run; the per-operator heuristic for the list-mutants preview). Metadata bag,
    // so it sits alongside backend/operator rather than in the status element.
    try prop(arena, out, "expected_compile", @tagName(m.expected_compile));
    try prop(arena, out, "phase", @tagName(m.result.phase));
    try prop(arena, out, "command_count", try arena.print("{d}", .{m.result.commands.len}));
    for (m.result.commands, 0..) |c, i| {
        try prop(arena, out, try arena.print("command_{d}_original", .{i}), c.command.original);
        try prop(arena, out, try arena.print("command_{d}_argv", .{i}), try joinArgv(arena, c.command.argv));
        try prop(arena, out, try arena.print("command_{d}_cwd", .{i}), c.command.cwd);
        try prop(arena, out, try arena.print("command_{d}_environment_policy", .{i}), @tagName(c.command.environment_policy));
        try prop(arena, out, try arena.print("command_{d}_shell", .{i}), if (c.command.shell) "true" else "false");
        try prop(arena, out, try arena.print("command_{d}_status", .{i}), @tagName(c.status));
        try prop(arena, out, try arena.print("command_{d}_phase", .{i}), @tagName(c.phase));
        try prop(arena, out, try arena.print("command_{d}_skip_reason", .{i}), c.skip_reason orelse "");
    }
    try out.appendSlice(arena, "    </properties>\n");

    // Status element per docs/REPORT_FORMAT.md mapping.
    switch (m.result.status) {
        .killed, .compile_error => {},
        .survived => if (strict) {
            try out.appendSlice(arena, "    <failure type=\"zentinel.survived\" message=\"mutant survived\"></failure>\n");
        },
        .compiler_crash => try out.appendSlice(arena, "    <error type=\"zentinel.compiler_crash\" message=\"compiler crash\"></error>\n"),
        .timeout => try out.appendSlice(arena, "    <error type=\"zentinel.timeout\" message=\"timed out\"></error>\n"),
        .invalid => try out.appendSlice(arena, "    <error type=\"zentinel.invalid\" message=\"invalid candidate\"></error>\n"),
        .skipped => try out.appendSlice(arena, "    <skipped message=\"deterministically skipped\"></skipped>\n"),
    }

    try emitEvidence(arena, out, decidingEvidence(m.result));
    try out.appendSlice(arena, "  </testcase>\n");
}

/// The output a mutant's testcase shows. A result that carries output of its own
/// shows that. Otherwise the output is on the command results, and the one that
/// matters is the command that DECIDED the result: the first executed command
/// that did not pass (the failing test run of a killed mutant, the compile error,
/// the timeout, the crash). A mutant whose every command passed -- a survivor --
/// has no deciding failure, and the output of passing tests is not evidence of
/// anything.
fn decidingEvidence(result: report.Result) report.Evidence {
    if (result.evidence.stdout_excerpt.len > 0 or result.evidence.stderr_excerpt.len > 0) return result.evidence;
    for (result.commands) |c| {
        if (c.status == .passed or c.status == .skipped) continue;
        return c.evidence;
    }
    return result.evidence;
}

fn emitEvidence(arena: std.mem.Allocator, out: *std.ArrayList(u8), evidence: report.Evidence) std.mem.Allocator.Error!void {
    if (evidence.stdout_excerpt.len > 0) {
        try out.print(arena, "    <system-out>{s}</system-out>\n", .{try escapeText(arena, evidence.stdout_excerpt)});
    }
    if (evidence.stderr_excerpt.len > 0) {
        try out.print(arena, "    <system-err>{s}</system-err>\n", .{try escapeText(arena, evidence.stderr_excerpt)});
    }
}

fn emitBaselineEvidence(arena: std.mem.Allocator, out: *std.ArrayList(u8), rep: report.Report) std.mem.Allocator.Error!void {
    var stdout_buf: std.ArrayList(u8) = .empty;
    var stderr_buf: std.ArrayList(u8) = .empty;
    // Only non-passed baseline commands belong here: a multi-command baseline
    // where some passed and some failed would otherwise list the passed commands
    // in the error stream, misleading CI consumers. Matches the text renderer's
    // `if (c.status != .passed)` filter. Each is named with its status, followed
    // by what it printed, so the testcase says why the baseline failed.
    for (rep.baseline.commands) |c| {
        if (c.status == .passed) continue;
        try stderr_buf.print(arena, "{s} {s}\n", .{ @tagName(c.status), c.command.original });
        try appendLines(arena, &stderr_buf, c.evidence.stderr_excerpt);
        try appendLines(arena, &stdout_buf, c.evidence.stdout_excerpt);
    }
    if (stdout_buf.items.len > 0) {
        try out.print(arena, "    <system-out>{s}</system-out>\n", .{try escapeText(arena, stdout_buf.items)});
    }
    if (stderr_buf.items.len > 0) {
        try out.print(arena, "    <system-err>{s}</system-err>\n", .{try escapeText(arena, stderr_buf.items)});
    }
}

/// Append `text`, terminating its last line if it is not already terminated.
fn appendLines(arena: std.mem.Allocator, buf: *std.ArrayList(u8), text: []const u8) std.mem.Allocator.Error!void {
    if (text.len == 0) return;
    try buf.appendSlice(arena, text);
    if (text[text.len - 1] != '\n') try buf.append(arena, '\n');
}

fn joinArgv(arena: std.mem.Allocator, argv: []const []const u8) std.mem.Allocator.Error![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (argv, 0..) |a, i| {
        if (i > 0) try buf.append(arena, ' ');
        try buf.appendSlice(arena, a);
    }
    return buf.toOwnedSlice(arena);
}

fn prop(arena: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8, value: []const u8) std.mem.Allocator.Error!void {
    try out.print(arena, "      <property name=\"{s}\" value=\"{s}\"/>\n", .{ name, try escapeAttr(arena, value) });
}

/// Escape XML special characters in element TEXT content (`<system-out>` etc.),
/// where tab/LF/CR are valid literal characters and preserved verbatim.
fn escapeText(arena: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error![]const u8 {
    return escapeImpl(arena, s, false);
}

/// Escape XML special characters in ATTRIBUTE values (`name="..."`,
/// `value="..."`). XML attribute-value normalization replaces a literal tab/LF/CR
/// with a space in a conforming parser, so a value carrying one (e.g. a
/// `command_N_argv` with an embedded newline) would survive as well-formed XML
/// but be silently altered. Encode them as numeric character references so the
/// attribute round-trips byte-for-byte.
fn escapeAttr(arena: std.mem.Allocator, s: []const u8) std.mem.Allocator.Error![]const u8 {
    return escapeImpl(arena, s, true);
}

/// Written in place of anything an XML 1.0 document cannot hold.
const replacement_char = "\u{FFFD}";

/// Every value in the document -- attribute or text, report data or captured
/// output -- goes through here, so the output is always well-formed XML 1.0
/// (docs/REPORT_FORMAT.md, Text Encoding): the five markup characters are
/// escaped, and each byte that is not part of a valid UTF-8 sequence and each
/// character XML 1.0 forbids becomes U+FFFD.
fn escapeImpl(arena: std.mem.Allocator, s: []const u8, attr: bool) std.mem.Allocator.Error![]const u8 {
    var buf: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c >= 0x80) {
            // A multi-byte sequence: kept when it is valid UTF-8 and encodes a
            // character XML allows. U+FFFE and U+FFFF are the only valid UTF-8
            // characters >= 0x80 that XML 1.0 forbids (surrogates are not valid
            // UTF-8). An invalid byte is replaced on its own, so the next byte
            // starts a fresh attempt.
            const len = std.unicode.utf8ByteSequenceLength(c) catch 0;
            const seq = if (len != 0 and i + len <= s.len) s[i .. i + len] else s[i .. i + 1];
            const cp = if (len != 0 and seq.len == len) std.unicode.utf8Decode(seq) catch null else null;
            if (cp) |code_point| {
                if (code_point == 0xFFFE or code_point == 0xFFFF) {
                    try buf.appendSlice(arena, replacement_char);
                } else {
                    try buf.appendSlice(arena, seq);
                }
                i += len;
            } else {
                try buf.appendSlice(arena, replacement_char);
                i += 1;
            }
            continue;
        }
        switch (c) {
            '&' => try buf.appendSlice(arena, "&amp;"),
            '<' => try buf.appendSlice(arena, "&lt;"),
            '>' => try buf.appendSlice(arena, "&gt;"),
            '"' => try buf.appendSlice(arena, "&quot;"),
            '\'' => try buf.appendSlice(arena, "&apos;"),
            // Tab, LF, and CR are the only control characters XML 1.0 permits. In TEXT
            // content they are preserved verbatim; in ATTRIBUTE values they must be
            // numeric character references to survive attribute-value normalization.
            '\t' => if (attr) try buf.appendSlice(arena, "&#9;") else try buf.append(arena, c),
            '\n' => if (attr) try buf.appendSlice(arena, "&#10;") else try buf.append(arena, c),
            '\r' => if (attr) try buf.appendSlice(arena, "&#13;") else try buf.append(arena, c),
            // Every other C0 control byte (ANSI ESC \x1b, BEL \x07, ...) is illegal
            // in XML 1.0; captured Zig output is routinely ANSI-colored, so emitting
            // them verbatim would make a strict CI parser reject the whole
            // testsuite. DEL is legal but invisible; it is replaced too.
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f, 0x7f => try buf.appendSlice(arena, replacement_char),
            else => try buf.append(arena, c),
        }
        i += 1;
    }
    return buf.toOwnedSlice(arena);
}
