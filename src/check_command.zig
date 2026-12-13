// Layer: deterministic_core
//
// `zentinel check` orchestration (docs/CLI_SPEC.md): validates config, Zig
// version policy, include/exclude paths, configured command syntax, and report
// output directory. Pure and deterministic: it receives already-gathered inputs
// (config bytes and a Zig discovery result) and never reads files, runs Zig, or
// executes configured commands. The presentation adapter performs that I/O.
const std = @import("std");
const config = @import("config.zig");
const command = @import("command.zig");
const zig_version = @import("zig_version.zig");

/// Injected existence probe for `project.workspace_siblings` entries (paths
/// relative to the project root). The adapter answers from the filesystem; tests
/// inject a deterministic mock. Absent, the entries are shape-checked only.
pub const SiblingProbe = struct {
    ctx: *anyopaque,
    existsFn: *const fn (ctx: *anyopaque, path: []const u8) bool,

    pub fn exists(self: SiblingProbe, path: []const u8) bool {
        return self.existsFn(self.ctx, path);
    }
};

pub const Input = struct {
    /// Bytes of the resolved config file, or null when it does not exist.
    config_source: ?[]const u8,
    /// Resolved config path, used only for diagnostics.
    config_path: []const u8,
    zig: zig_version.Discovery,
    sibling_probe: ?SiblingProbe = null,
};

pub const Result = struct {
    exit_code: u8,
    stdout: []const u8 = "",
    /// Public ZNTL error code token, or "" on success.
    code: []const u8 = "",
    message: []const u8 = "",
};

fn fail(code: []const u8, message: []const u8) Result {
    return .{ .exit_code = 2, .code = code, .message = message };
}

pub fn run(arena: std.mem.Allocator, input: Input) std.mem.Allocator.Error!Result {
    // 1. Config file presence.
    const source = input.config_source orelse {
        const msg = try arena.print("config file not found: {s}", .{input.config_path});
        return fail(config.Code.not_found.token(), msg);
    };

    // 2. Config parse + validation (covers unknown keys, invalid values, the
    //    experimental-backend opt-in, and report output_dir containment).
    var cdiag: config.Diagnostic = .{};
    const cfg = config.load(arena, source, &cdiag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The one rendering every command prints: path, line and key.
        error.Invalid => return fail(cdiag.code.token(), try config.formatDiagnostic(arena, input.config_path, cdiag)),
    };

    // 3. Zig version policy: missing or unsupported Zig is a fatal environment error.
    const zstatus = zig_version.classify(input.zig);
    if (zstatus != .supported) {
        return fail(zig_version.codeFor(zstatus).token(), try zig_version.discoveryMessage(arena, input.zig));
    }

    // Every diagnostic below names the config path, line and key, as a load
    // error does (docs/CONFIG_SPEC.md).
    const origin: Origin = .{ .config_path = input.config_path, .source = source };

    // 4. Include/exclude paths must stay within the project root.
    for (cfg.include) |p| {
        if (config.isOutsideRoot(p)) {
            return fail(config.Code.invalid_value.token(), try origin.render(arena, "project", "include", try arena.print("include path escapes the project root: {s}", .{p})));
        }
    }
    for (cfg.exclude) |p| {
        if (config.isOutsideRoot(p)) {
            return fail(config.Code.invalid_value.token(), try origin.render(arena, "project", "exclude", try arena.print("exclude path escapes the project root: {s}", .{p})));
        }
    }

    // 5. Configured test command syntax, validated with the shared parser but
    //    never executed.
    if (try invalidCommand(arena, cfg, origin)) |failure| return failure;

    // 6. Every configured workspace sibling must exist beside the project root,
    //    or each mutant's workspace links to nothing and every build fails there.
    if (input.sibling_probe) |probe| {
        if (try missingSibling(arena, cfg, probe, origin)) |failure| return failure;
    }

    return .{ .exit_code = 0, .stdout = "check: configuration and environment OK\n" };
}

/// Where a loaded config came from, so a diagnostic about one of its values
/// names the file and the line (`config.formatValueDiagnostic`).
pub const Origin = struct {
    config_path: []const u8,
    /// The config file's bytes.
    source: []const u8,

    fn render(self: Origin, arena: std.mem.Allocator, section: []const u8, key: []const u8, message: []const u8) std.mem.Allocator.Error![]const u8 {
        return config.formatValueDiagnostic(arena, self.config_path, self.source, section, key, message);
    }
};

/// The failing check result for the first `test.commands` entry the shared
/// command grammar rejects, or null when every entry parses. Shared by `check`
/// (step 5) and `run`, which refuses before it reads any source.
pub fn invalidCommand(arena: std.mem.Allocator, cfg: config.Config, origin: Origin) std.mem.Allocator.Error!?Result {
    for (cfg.test_commands) |c| {
        switch (try command.parse(arena, c)) {
            .ok => {},
            .invalid => |reason| {
                const msg = try arena.print("invalid test command syntax ({s}): {s}", .{ @tagName(reason), c });
                return fail(config.Code.invalid_command.token(), try origin.render(arena, "test", "commands", msg));
            },
        }
    }
    return null;
}

/// The failing check result for the first `project.workspace_siblings` entry
/// `probe` reports missing, or null when every entry is present. Shared by `check`
/// (step 6), the CLI adapter, which probes after the rest of the check passed,
/// and `run`.
pub fn missingSibling(arena: std.mem.Allocator, cfg: config.Config, probe: SiblingProbe, origin: Origin) std.mem.Allocator.Error!?Result {
    for (cfg.workspace_siblings) |entry| {
        if (!probe.exists(entry)) {
            const msg = try arena.print("workspace sibling not found beside the project root: {s}", .{entry});
            return fail(config.Code.invalid_value.token(), try origin.render(arena, "project", "workspace_siblings", msg));
        }
    }
    return null;
}
