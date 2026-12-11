// Layer: deterministic_core
//
// AI provider mode (docs/AI_ASSISTED_UX.md "Local and Offline Strategy",
// docs/AI_PROMPT_CONTRACTS.md "Provider Interface"). This file owns the provider
// `Mode` enum, its config-string conversions, and the one fact the command
// engines need about adapters: which modes have one. The command engines
// (src/ai/command.zig, src/ai/doctest_command.zig) own provider resolution, the
// deterministic stub responses, and validation. AI is ADVISORY ONLY: a provider
// can never influence mutant classification, report statuses, or any
// deterministic-core decision. `disabled` yields no advisory; `stub` is
// deterministic so prompt/response snapshots are stable and default tests never
// call a live model. `local` and `remote` are valid, policy-checked mode names
// with NO adapter in this version: selecting one fails with
// `ZNTL_AI_PROVIDER_UNAVAILABLE` instead of silently answering with stub output.
const std = @import("std");

pub const Mode = enum { disabled, stub, local, remote };

pub fn modeFromName(name: []const u8) ?Mode {
    if (std.mem.eql(u8, name, "disabled")) return .disabled;
    if (std.mem.eql(u8, name, "stub")) return .stub;
    if (std.mem.eql(u8, name, "local")) return .local;
    if (std.mem.eql(u8, name, "remote")) return .remote;
    return null;
}

pub fn modeName(mode: Mode) []const u8 {
    return @tagName(mode);
}

/// True when this build can actually answer in `mode`. Only the deterministic
/// stub has an adapter; `local` and `remote` are reserved names (see the file
/// header). A mode without an adapter must fail loudly -- returning stub output
/// under another mode's name would misreport where an answer came from.
pub fn hasAdapter(mode: Mode) bool {
    return mode == .stub;
}
