// Layer: deterministic_core
//
// Shared, shell-free command-string parser (docs/CONFIG_SPEC.md, docs/INTERNAL_API_CONTRACTS.md).
// Turns a configured command string into a deterministic argv array without
// invoking a shell. `zentinel check` validates with it; the runner
// must execute exactly the argv this returns and must not fork a second parser.
// Pure: allocates only into the caller-provided arena.
const std = @import("std");

/// Why a command string is not valid argv. Used for diagnostics; `zentinel check`
/// maps any invalid result to ZNTL_CONFIG_INVALID_COMMAND.
pub const Reason = enum {
    empty,
    empty_argv0,
    unmatched_quote,
    trailing_escape,
    unsupported_escape,
    backslash_outside_quote,
    metacharacter,
    env_assignment,
    /// A control byte (NUL, newline, ...). The OS argv is NUL-terminated, so a
    /// NUL would silently truncate the argument the config shows.
    control_character,
    /// A field that is not exactly one `bare`, `single_quoted` or
    /// `double_quoted` token: `bu"il"d`, `a"b"`, `"a"'b'`, or an unescaped
    /// quote delimiter inside a quoted field (`"it's"`).
    mixed_field,
};

pub const Result = union(enum) {
    ok: []const []const u8,
    invalid: Reason,
};

pub const Spec = struct {
    original: []const u8,
    argv: []const []const u8,
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// Control bytes other than tab. Tab is spacing between fields and a literal
/// character inside a quoted field; every other control byte is rejected.
fn isControl(c: u8) bool {
    return (c < 0x20 and c != '\t') or c == 0x7f;
}

/// Shell metacharacters rejected in every field, including quoted fields. The
/// configured command grammar is intentionally stricter than argv execution so
/// glob-like text never gains a second interpretation in config review.
fn isMeta(c: u8) bool {
    return switch (c) {
        '|', '<', '>', '$', '`', '*', '?', '[', ']', '{', '}', '(', ')', '&', ';' => true,
        else => false,
    };
}

/// Incremental shape of the field being scanned: its length and whether it is a
/// shell environment assignment (`NAME=...`, NAME being
/// `[A-Za-z_][A-Za-z0-9_]*`). A path that merely contains `=` (`./a=b/zig`) is
/// a program name, not an assignment. Tracked by the scanner itself so the
/// allocating and the allocation-free entry points cannot disagree.
const FieldShape = struct {
    len: usize = 0,
    name_shape: bool = true,
    seen_eq: bool = false,
    assignment: bool = false,

    fn note(self: *FieldShape, c: u8) void {
        if (!self.seen_eq) {
            if (c == '=') {
                self.seen_eq = true;
                self.assignment = self.name_shape and self.len > 0;
            } else {
                const alpha = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
                const digit = c >= '0' and c <= '9';
                if (!(alpha or (digit and self.len > 0))) self.name_shape = false;
            }
        }
        self.len += 1;
    }
};

/// Receives the scanned fields. `Builder` allocates the argv; `Probe` discards
/// them, so `validate` allocates nothing and both entry points share one
/// scanner (no second parser).
const Builder = struct {
    arena: std.mem.Allocator,
    fields: std.ArrayList([]const u8) = .empty,
    buf: std.ArrayList(u8) = .empty,

    fn byte(self: *Builder, c: u8) std.mem.Allocator.Error!void {
        try self.buf.append(self.arena, c);
    }
    fn endField(self: *Builder) std.mem.Allocator.Error!void {
        try self.fields.append(self.arena, try self.buf.toOwnedSlice(self.arena));
        self.buf = .empty;
    }
};

const Probe = struct {
    fn byte(_: *Probe, _: u8) std.mem.Allocator.Error!void {}
    fn endField(_: *Probe) std.mem.Allocator.Error!void {}
};

/// The single scanner behind `parse` and `validate`. Returns the reason the
/// source is not a valid command, or null when every field was delivered to
/// `sink`.
fn scan(source: []const u8, sink: anytype) std.mem.Allocator.Error!?Reason {
    var i: usize = 0;
    var field_count: usize = 0;
    while (i < source.len and isSpace(source[i])) i += 1;
    if (i >= source.len) return .empty;

    while (i < source.len) {
        var shape: FieldShape = .{};
        const first = source[i];
        if (first == '"' or first == '\'') {
            // A quoted field is exactly one quoted token: it ends at its closing
            // delimiter and must be followed by spacing or the end of input.
            const quote = first;
            i += 1;
            var closed = false;
            while (i < source.len) {
                const q = source[i];
                if (q == quote) {
                    i += 1;
                    closed = true;
                    break;
                }
                if (q == '\\') {
                    i += 1;
                    if (i >= source.len) return .trailing_escape;
                    switch (source[i]) {
                        '\\', '\'', '"', ' ' => {
                            shape.note(source[i]);
                            try sink.byte(source[i]);
                            i += 1;
                        },
                        else => return .unsupported_escape,
                    }
                    continue;
                }
                // The other quote delimiter must be escaped inside a quoted field
                // (docs/CONFIG_SPEC.md: quoted_char excludes quote delimiters).
                if (q == '"' or q == '\'') return .mixed_field;
                if (isControl(q)) return .control_character;
                // Metacharacters are rejected uniformly, quoted or not (the
                // isMeta docstring): a quoted field gets no second interpretation.
                if (isMeta(q)) return .metacharacter;
                shape.note(q);
                try sink.byte(q);
                i += 1;
            }
            if (!closed) return .unmatched_quote;
            if (i < source.len and !isSpace(source[i])) {
                return if (isControl(source[i])) .control_character else .mixed_field;
            }
        } else {
            while (i < source.len and !isSpace(source[i])) {
                const c = source[i];
                if (c == '"' or c == '\'') return .mixed_field;
                if (c == '\\') return .backslash_outside_quote;
                if (isControl(c)) return .control_character;
                if (isMeta(c)) return .metacharacter;
                shape.note(c);
                try sink.byte(c);
                i += 1;
            }
        }

        if (field_count == 0) {
            // argv[0] must be a non-empty program name and may not be an
            // environment-variable assignment prefix such as `FOO=bar`.
            if (shape.len == 0) return .empty_argv0;
            if (shape.assignment) return .env_assignment;
        }
        try sink.endField();
        field_count += 1;
        while (i < source.len and isSpace(source[i])) i += 1;
    }

    if (field_count == 0) return .empty;
    return null;
}

pub fn parse(arena: std.mem.Allocator, source: []const u8) std.mem.Allocator.Error!Result {
    var builder: Builder = .{ .arena = arena };
    if (try scan(source, &builder)) |reason| return .{ .invalid = reason };
    return .{ .ok = try builder.fields.toOwnedSlice(arena) };
}

/// Allocation-free validation with the same scanner as `parse`: null when
/// `source` is a valid command, else the reason `parse` would report.
pub fn validate(source: []const u8) ?Reason {
    var probe: Probe = .{};
    return scan(source, &probe) catch unreachable; // Probe never allocates
}
