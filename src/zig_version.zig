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
    not_found,
    version: []const u8,
};

pub const Status = enum {
    supported,
    not_found,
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
        .version => |v| {
            const parsed = parseVersion(v) orelse return .malformed;
            return if (versionIsSupported(parsed)) .supported else .unsupported;
        },
    }
}

pub fn codeFor(status: Status) Code {
    return switch (status) {
        .supported => .none,
        .not_found => .not_found,
        .unsupported, .malformed => .unsupported,
    };
}

/// What to do about a Zig that is missing or not the pinned release
/// (docs/ZIG_VERSION_POLICY.md: the diagnostic includes remediation text).
pub const remediation = "install Zig " ++ supported_version ++ " and put `zig` on PATH, or use a zentinel release that supports your compiler";

/// Human diagnostic naming the detected version, the required policy and the
/// remedy, on one line.
pub fn message(arena: std.mem.Allocator, status: Status, detected: []const u8) std.mem.Allocator.Error![]const u8 {
    return switch (status) {
        .supported => arena.dupe(u8, ""),
        .not_found => arena.print("Zig executable not found; zentinel requires Zig {s}; {s}", .{ supported_version, remediation }),
        .unsupported => arena.print("unsupported Zig version {s}; zentinel requires Zig {s}; {s}", .{ detected, supported_version, remediation }),
        .malformed => arena.print("could not parse Zig version '{s}'; zentinel requires Zig {s}; {s}", .{ detected, supported_version, remediation }),
    };
}

/// Rendered stderr status line for `zentinel version`: null when Zig is
/// supported (nothing extra to report), otherwise an `error[CODE]: message`
/// line. `zentinel version` stays exit 0 regardless; `zentinel check` treats
/// the same conditions as fatal.
pub fn statusLine(arena: std.mem.Allocator, discovery: Discovery) std.mem.Allocator.Error!?[]const u8 {
    const status = classify(discovery);
    if (status == .supported) return null;
    const detected = switch (discovery) {
        .version => |v| v,
        .not_found => "",
    };
    const msg = try message(arena, status, detected);
    return try arena.print("error[{s}]: {s}", .{ codeFor(status).token(), msg });
}

/// Return the discovered version only when it is the pinned supported Zig. This
/// prevents execution reports from synthesizing the pinned version when Zig is
/// missing.
pub fn supportedLabel(discovery: Discovery) ?[]const u8 {
    return switch (discovery) {
        // Already inside the matched `.version` arm: check `v` directly via the
        // shared predicate rather than re-running `classify` over `discovery`.
        .version => |v| if (isSupported(v)) v else null,
        .not_found => null,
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
