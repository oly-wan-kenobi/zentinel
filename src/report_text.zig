// Layer: deterministic_core
//
// Human text report renderer (docs/REPORT_FORMAT.md "Text Output Style"). Default
// output prioritizes actionable survivors over a percentage headline. Pure: takes
// the canonical report and returns bytes; verbosity affects only what is shown,
// never the deterministic report data. Every value from the report is written
// through `escaped`, so the output is one line per item and valid UTF-8.
const std = @import("std");
const report = @import("report.zig");

pub const Verbosity = enum { quiet, normal, verbose };

/// `text` for one line of terminal output (docs/REPORT_FORMAT.md, Text Output
/// Style), formatted with `{f}`. Every value the text report, the `run`
/// progress lines and the `list-mutants` text listing print from report data
/// -- file names, operators, diff lines, commands, messages -- comes from the
/// project and may hold any bytes. Written raw, a newline forges a line (a fake
/// summary) and an escape sequence drives the terminal. So:
///
/// - line feed, carriage return and tab are written `\n`, `\r`, `\t`;
/// - every other C0 control and DEL is written `\xNN` (two lowercase hex digits);
/// - a C1 control (U+0080-U+009F; U+009B is a one-byte CSI to some
///   terminals) is written `\u{NN}`;
/// - each byte that is not part of a valid UTF-8 sequence is written as
///   U+FFFD, as in the JSON reports;
/// - everything else is written unchanged.
///
/// Deterministic, and it allocates nothing, so a worker thread can use it.
pub fn escaped(text: []const u8) Escaped {
    return .{ .text = text };
}

pub const Escaped = struct {
    text: []const u8,

    pub fn format(self: Escaped, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const text = self.text;
        var i: usize = 0;
        while (i < text.len) {
            const c = text[i];
            if (c >= 0x80) {
                const len = std.unicode.utf8ByteSequenceLength(c) catch 0;
                if (len == 0 or i + len > text.len or !std.unicode.utf8ValidateSlice(text[i .. i + len])) {
                    try w.writeAll("\u{FFFD}");
                    i += 1;
                    continue;
                }
                if (c == 0xc2 and text[i + 1] <= 0x9f) {
                    try w.print("\\u{{{x}}}", .{text[i + 1]});
                } else {
                    try w.writeAll(text[i .. i + len]);
                }
                i += len;
                continue;
            }
            switch (c) {
                '\n' => try w.writeAll("\\n"),
                '\r' => try w.writeAll("\\r"),
                '\t' => try w.writeAll("\\t"),
                else => if (c < 0x20 or c == 0x7f) {
                    try w.print("\\x{x:0>2}", .{c});
                } else {
                    try w.writeByte(c);
                },
            }
            i += 1;
        }
    }
};

/// Render the report as survivor-focused text. `quiet` prints only the compact
/// summary (and run-level failures); `verbose` lists every mutant; `normal`
/// lists survivors. The summary line names every status that decided at least
/// one mutant, so its parts add up to the total.
pub fn render(arena: std.mem.Allocator, rep: report.Report, verbosity: Verbosity) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;

    if (rep.run.status == .baseline_failed) {
        try out.appendSlice(arena, "baseline failed; no mutants run\n");
        for (rep.baseline.commands) |c| {
            if (c.status != .passed) {
                try out.print(arena, "  baseline {s}: {f}\n", .{ @tagName(c.status), escaped(c.command.original) });
            }
        }
        return out.toOwnedSlice(arena);
    }

    if (rep.run.status == .internal_error) {
        // Mirror the baseline_failed early return: a run-level failure with no
        // mutant listing. `validate` guarantees `run.error` is non-null here, so
        // surface its stable code and message.
        if (rep.run.@"error") |e| {
            try out.print(arena, "internal error[{f}]: {f}\n", .{ escaped(e.code), escaped(e.message) });
        } else {
            try out.appendSlice(arena, "internal error\n");
        }
        return out.toOwnedSlice(arena);
    }

    if (verbosity != .quiet) {
        for (rep.mutants) |m| {
            const show = verbosity == .verbose or m.result.status == .survived;
            if (!show) continue;
            try out.print(arena, "{s} {d} {f} {f}:{d}\n", .{
                @tagName(m.result.status), m.display_id, escaped(m.operator), escaped(m.file), m.span.line_start,
            });
            for (m.diff) |line| try out.print(arena, "  {f}\n", .{escaped(line)});
            if (m.test_selection.commands.len > 0) {
                // Status-neutral label: in verbose mode this line is printed for
                // every mutant (killed/timeout/compile_error included), so it must
                // not claim the selected tests "passed".
                try out.appendSlice(arena, "  selected tests:");
                for (m.test_selection.commands) |cmd| try out.print(arena, " {f}", .{escaped(cmd)});
                try out.append(arena, '\n');
            }
            if (m.advisory.equivalent_risks.len > 0) {
                // The field semantically describes mutation-equivalence risks for
                // this survivor, not a test-focus suggestion (the AI context keeps
                // those as separate fields). Label it to match the field meaning.
                try out.print(arena, "  equivalent risk: {f}\n", .{escaped(m.advisory.equivalent_risks[0])});
            }
        }
    }

    const s = rep.summary;
    const noun = if (s.total == 1) "mutant" else "mutants";
    try out.print(arena, "{d} {s}: {d} killed, {d} survived", .{ s.total, noun, s.killed, s.survived });
    // Every mutant is accounted for: a status that decided at least one mutant is
    // named, so the parts always add up to the total. Statuses with no mutants
    // are omitted, which keeps the common line short.
    const others = [_]struct { count: u64, status: report.ResultStatus }{
        .{ .count = s.compile_error, .status = .compile_error },
        .{ .count = s.compiler_crash, .status = .compiler_crash },
        .{ .count = s.timeout, .status = .timeout },
        .{ .count = s.skipped, .status = .skipped },
        .{ .count = s.invalid, .status = .invalid },
    };
    for (others) |o| {
        if (o.count == 0) continue;
        try out.print(arena, ", {d} {s}", .{ o.count, @tagName(o.status) });
    }
    try out.append(arena, '\n');
    return out.toOwnedSlice(arena);
}
