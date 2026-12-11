// Layer: deterministic_core
//
// Zig version policy (docs/ZIG_VERSION_POLICY.md, ADR-0007). This is the single
// version-policy module: it owns the compiled-in pinned supported version and
// the pure classification of a discovered version. Discovery itself (running
// `zig version`) is a side effect performed by the presentation adapter, which
// passes the result in as `Discovery` data so this module stays pure and
// testable without invoking the real Zig binary.
const std = @import("std");

/// The one compiled-in supported Zig version for this zentinel release.
pub const supported_version = "0.17.1";

/// Result of attempting to discover the local Zig version. Produced by the
/// adapter; consumed by the pure classification below.
pub const Discovery = union(enum) {
    /// No `zig` executable could be started: none is on PATH.
    not_found,
    /// A `zig` was started but `zig version` did not answer with a version.
    failed: Failure,
    /// What `zig version` printed, trimmed of surrounding whitespace. Raw
    /// output: it may be several lines or carry control bytes, which is why
    /// every diagnostic renders it through `displayLine`.
    version: []const u8,
};

/// How a started `zig version` failed to answer (docs/ZIG_VERSION_POLICY.md:
/// classified as Zig not found, but said as what happened).
pub const Failure = union(enum) {
    /// Still running at the discovery deadline (milliseconds); its whole
    /// process group was killed.
    timed_out: u64,
    /// Exited with a non-zero status. `stderr` is what it printed there (raw).
    exited: struct { code: u32, stderr: []const u8 = "" },
    /// Terminated by a signal.
    signaled: u32,
    /// Ended in a way that is neither an exit nor a signal (stopped, unknown).
    abnormal,
    /// Exited 0 without printing anything.
    no_output,
    /// Printed more than the discovery output bound (bytes).
    output_too_large: usize,
    /// Could not be started (for a reason other than not being found) or
    /// waited for; the error name, e.g. `AccessDenied`.
    start_failed: []const u8,
};

pub const Status = enum {
    supported,
    not_found,
    /// `zig version` was started but did not answer (`Discovery.failed`).
    failed,
    unsupported,
    malformed,
};

/// Public diagnostic codes for Zig version failures (docs/ERROR_CODES.md).
pub const Code = enum {
    none,
    not_found,
    unsupported,

    pub fn token(self: Code) []const u8 {
        return switch (self) {
            .none => "",
            .not_found => "ZNTL_ZIG_NOT_FOUND",
            .unsupported => "ZNTL_ZIG_UNSUPPORTED_VERSION",
        };
    }
};

pub const Version = struct {
    major: u16,
    minor: u16,
    patch: u16,
    /// True when the string carries a pre-release or build suffix (`-`/`+`),
    /// e.g. a nightly `0.17.1-dev.*`. Such builds are never the pinned release.
    pre: bool,
};

/// Parse `MAJOR.MINOR.PATCH` with an optional `-pre`/`+build` suffix. Returns
/// null for anything that is not three numeric components.
pub fn parseVersion(s: []const u8) ?Version {
    var core = s;
    var pre = false;
    if (std.mem.findAny(u8, s, "-+")) |idx| {
        core = s[0..idx];
        pre = true;
    }
    var it = std.mem.splitScalar(u8, core, '.');
    const maj = it.next() orelse return null;
    const min = it.next() orelse return null;
    const pat = it.next() orelse return null;
    if (it.next() != null) return null;
    const major = parseComponent(maj) orelse return null;
    const minor = parseComponent(min) orelse return null;
    const patch = parseComponent(pat) orelse return null;
    return .{ .major = major, .minor = minor, .patch = patch, .pre = pre };
}

/// One numeric version component: ASCII digits only, no leading zero unless it
/// is exactly `0` (semver). `std.fmt.parseInt` alone also accepts `_`
/// separators and a sign, so `0.1_7.1` or `00.017.001` would otherwise read as
/// the pinned release.
fn parseComponent(text: []const u8) ?u16 {
    if (text.len == 0) return null;
    if (text.len > 1 and text[0] == '0') return null;
    for (text) |c| {
        if (c < '0' or c > '9') return null;
    }
    return std.fmt.parseInt(u16, text, 10) catch null;
}

/// `supported_version` parsed at compile time, so the numeric comparison below
/// can never drift from the pinned string (a pin bump is a one-line change).
const pinned: Version = blk: {
    const v = parseVersion(supported_version) orelse
        @compileError("supported_version is not MAJOR.MINOR.PATCH: " ++ supported_version);
    if (v.pre) @compileError("supported_version must be a release, not a pre-release: " ++ supported_version);
    break :blk v;
};

/// The single source of truth for "is this exactly the pinned supported release":
/// `supported_version` with no pre-release/build suffix. Operates on an
/// already-parsed `Version` so `classify` (which parses to detect `malformed`
/// first) does not parse twice.
fn versionIsSupported(parsed: Version) bool {
    return parsed.major == pinned.major and parsed.minor == pinned.minor and
        parsed.patch == pinned.patch and !parsed.pre;
}

/// Whether a discovered version string is exactly the pinned supported release.
/// Returns false for a malformed or non-matching string. Lets `supportedLabel`
/// decide directly inside its already-matched `.version` arm without re-running
/// the full `classify` over the `Discovery`.
fn isSupported(v: []const u8) bool {
    const parsed = parseVersion(v) orelse return false;
    return versionIsSupported(parsed);
}

/// Classify a discovery result against the pinned supported version.
pub fn classify(discovery: Discovery) Status {
    switch (discovery) {
        .not_found => return .not_found,
        .failed => return .failed,
        .version => |v| {
            const parsed = parseVersion(v) orelse return .malformed;
            return if (versionIsSupported(parsed)) .supported else .unsupported;
        },
    }
}

pub fn codeFor(status: Status) Code {
    return switch (status) {
        .supported => .none,
        // A `zig version` that timed out or failed counts as Zig not found
        // (docs/ZIG_VERSION_POLICY.md); the message says which it was.
        .not_found, .failed => .not_found,
        .unsupported, .malformed => .unsupported,
    };
}

/// What to do about a Zig that is missing or not the pinned release
/// (docs/ZIG_VERSION_POLICY.md: the diagnostic includes remediation text).
pub const remediation = "install Zig " ++ supported_version ++ " and put `zig` on PATH, or use a zentinel release that supports your compiler";

/// Longest stretch of tool output a diagnostic quotes, in bytes.
const display_limit = 200;

/// The first line of `text`, made safe for one line of terminal output: every
/// control byte (ESC, CR, ...) and every byte that is not part of valid UTF-8
/// becomes a visible `\xNN` escape, and the line is cut at `display_limit`
/// bytes with `...`. Whatever an external `zig` prints can then neither drive
/// the terminal nor break the one-line diagnostic.
pub fn displayLine(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    const end = std.mem.findAny(u8, text, "\r\n") orelse text.len;
    const line = text[0..end];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        if (i >= display_limit) {
            try out.appendSlice(arena, "...");
            break;
        }
        const c = line[i];
        if (c >= 0x20 and c < 0x7f) {
            try out.append(arena, c);
            i += 1;
            continue;
        }
        if (c >= 0x80) {
            if (std.unicode.utf8ByteSequenceLength(c)) |n| {
                if (i + n <= line.len) {
                    if (std.unicode.utf8Decode(line[i .. i + n])) |cp| {
                        // C1 controls (U+0080..U+009F) act like ESC sequences on
                        // some terminals.
                        if (cp >= 0xa0) {
                            try out.appendSlice(arena, line[i .. i + n]);
                            i += n;
                            continue;
                        }
                    } else |_| {}
                }
            } else |_| {}
        }
        try out.print(arena, "\\x{x:0>2}", .{c});
        i += 1;
    }
    return out.toOwnedSlice(arena);
}

/// Number of lines in `text` (which `discoverZig` already trimmed).
fn lineCount(text: []const u8) usize {
    if (text.len == 0) return 0;
    return std.mem.count(u8, text, "\n") + 1;
}

/// The first clause of a version diagnostic: what discovery found, in words.
/// Empty for the supported version.
pub fn describe(arena: std.mem.Allocator, discovery: Discovery) std.mem.Allocator.Error![]const u8 {
    return switch (discovery) {
        .not_found => arena.dupe(u8, "Zig executable not found"),
        .failed => |failure| switch (failure) {
            .timed_out => |ms| arena.print("`zig version` timed out after {d} ms", .{ms}),
            .exited => |e| blk: {
                const why = std.mem.trim(u8, e.stderr, " \t\r\n");
                if (why.len == 0) break :blk arena.print("`zig version` exited {d}", .{e.code});
                break :blk arena.print("`zig version` exited {d}: {s}", .{ e.code, try displayLine(arena, why) });
            },
            .signaled => |sig| arena.print("`zig version` was terminated by signal {d}", .{sig}),
            .abnormal => arena.dupe(u8, "`zig version` ended abnormally"),
            .no_output => arena.dupe(u8, "`zig version` printed no version"),
            .output_too_large => |limit| arena.print("`zig version` printed more than {d} bytes", .{limit}),
            .start_failed => |name| arena.print("could not run `zig version`: {s}", .{name}),
        },
        .version => |v| switch (classify(discovery)) {
            .supported => arena.dupe(u8, ""),
            .unsupported => arena.print("unsupported Zig version {s}", .{try displayLine(arena, v)}),
            else => blk: {
                const lines = lineCount(v);
                if (lines <= 1) break :blk arena.print("could not parse Zig version '{s}'", .{try displayLine(arena, v)});
                break :blk arena.print("could not parse Zig version '{s}' (first of {d} output lines)", .{ try displayLine(arena, v), lines });
            },
        },
    };
}

/// Human diagnostic naming what was detected, the required policy and the
/// remedy, on one line. Empty for the supported version.
pub fn discoveryMessage(arena: std.mem.Allocator, discovery: Discovery) std.mem.Allocator.Error![]const u8 {
    if (classify(discovery) == .supported) return arena.dupe(u8, "");
    return arena.print("{s}; zentinel requires Zig {s}; {s}", .{ try describe(arena, discovery), supported_version, remediation });
}

/// `discoveryMessage` for a status and a detected version string, for callers
/// that hold no `Discovery`. A `failed` status has no details here; it reads as
/// "`zig version` failed".
pub fn message(arena: std.mem.Allocator, status: Status, detected: []const u8) std.mem.Allocator.Error![]const u8 {
    return switch (status) {
        .supported => arena.dupe(u8, ""),
        .not_found => discoveryMessage(arena, .not_found),
        .failed => arena.print("`zig version` failed; zentinel requires Zig {s}; {s}", .{ supported_version, remediation }),
        .unsupported, .malformed => discoveryMessage(arena, .{ .version = detected }),
    };
}

/// Rendered stderr status line for `zentinel version`: null when Zig is
/// supported (nothing extra to report), otherwise an `error[CODE]: message`
/// line. `zentinel version` stays exit 0 regardless; `zentinel check` treats
/// the same conditions as fatal.
pub fn statusLine(arena: std.mem.Allocator, discovery: Discovery) std.mem.Allocator.Error!?[]const u8 {
    const status = classify(discovery);
    if (status == .supported) return null;
    const msg = try discoveryMessage(arena, discovery);
    return try arena.print("error[{s}]: {s}", .{ codeFor(status).token(), msg });
}

/// The `zig` line `zentinel version` prints on stdout: the discovered version
/// when there is one, with the required version beside it when they differ.
/// `zig 0.17.1` for the pinned release, `zig 0.17.0 (zentinel requires 0.17.1)`
/// for another one, `zig unavailable (zentinel requires 0.17.1)` when no version
/// was discovered (the stderr status line says why).
pub fn versionLine(arena: std.mem.Allocator, discovery: Discovery) std.mem.Allocator.Error![]const u8 {
    return switch (classify(discovery)) {
        .supported => arena.print("zig {s}", .{discovery.version}),
        .unsupported => arena.print("zig {s} (zentinel requires {s})", .{ try displayLine(arena, discovery.version), supported_version }),
        .not_found, .failed, .malformed => arena.print("zig unavailable (zentinel requires {s})", .{supported_version}),
    };
}

/// Return the discovered version only when it is the pinned supported Zig. This
/// prevents execution reports from synthesizing the pinned version when Zig is
/// missing.
pub fn supportedLabel(discovery: Discovery) ?[]const u8 {
    return switch (discovery) {
        // Already inside the matched `.version` arm: check `v` directly via the
        // shared predicate rather than re-running `classify` over `discovery`.
        .version => |v| if (isSupported(v)) v else null,
        .not_found, .failed => null,
    };
}

/// Fatal execution-path diagnostic line. Empty string means the discovered Zig
/// is supported; non-empty lines should be printed to stderr and exit 2.
pub fn fatalStatusLine(arena: std.mem.Allocator, discovery: Discovery) std.mem.Allocator.Error![]const u8 {
    return (try statusLine(arena, discovery)) orelse "";
}

pub fn failureExit(discovery: Discovery) u8 {
    return if (classify(discovery) == .supported) 0 else 2;
}
