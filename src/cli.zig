// Layer: presentation_adapter
const std = @import("std");
const builtin = @import("builtin");
const zentinel = @import("zentinel");
// Wall-bounded, process-group-aware execution for every test, doctest and git
// command (src/exec.zig). A separate module, not a root.zig export: the
// deterministic-core hub must not import a side-effect adapter (ADR-0009).
const exec = @import("zentinel_exec");

// Derive the adapter's config path from the core's single source of truth
// (`zentinel.config_default_path`) rather than a private duplicate literal, so
// `init`'s write path and the config-existence probe can never silently diverge
// from the path the rest of the system resolves config from.
const config_path = zentinel.config_default_path;
const read_limit = std.Io.Limit.limited(1 << 20);

/// Upper bound for ONE project source file read into memory, inclusive: a file
/// of exactly 64 MiB is read. Deliberately far above `read_limit` (which sizes
/// config and manifest reads): generated tables and amalgamated sources of
/// several MiB are ordinary Zig, and a file that `check` accepts must not abort
/// `run`/`list-mutants`. The bound only keeps a pathological input from
/// exhausting memory.
const source_read_limit_bytes: usize = 64 << 20;
/// `readFileAlloc` fails once its limit is reached, not only when it is
/// exceeded, so the reader's limit sits one byte above the inclusive bound.
const source_read_limit = std.Io.Limit.limited(source_read_limit_bytes + 1);

/// A project file name for a diagnostic: it comes from the checkout and may
/// hold a newline or an escape sequence (docs/REPORT_FORMAT.md, Text Output
/// Style).
const shownName = zentinel.report_text.escaped;

/// Print `ZNTL_BACKEND_PARSE_ERROR` for the first source file the backend
/// refused, with the location and label of its first diagnostic. A file nested
/// deeper than one of the backend's limits gets the limit spelled out: unlike a
/// syntax error, that is a file Zig itself may still accept.
fn reportBackendParseError(gpa: std.mem.Allocator, files: []const zentinel.run_command.FileSource, stderr: *std.Io.Writer) !void {
    const failure = (try zentinel.run_command.firstBackendParseFailure(gpa, files)) orelse {
        try stderr.writeAll("error[ZNTL_BACKEND_PARSE_ERROR]: could not parse one or more source files\n");
        return;
    };
    try stderr.print("error[ZNTL_BACKEND_PARSE_ERROR]: could not parse source file {f}:{d}:{d}: {s}", .{ shownName(failure.path), failure.line, failure.column, failure.message });
    if (std.mem.eql(u8, failure.message, "nesting_too_deep")) {
        try stderr.print(" (brackets nested deeper than {d} levels; list the file under `project.exclude` to skip it)", .{zentinel.ast_backend.max_nesting_depth});
    } else if (std.mem.eql(u8, failure.message, "expression_too_deep")) {
        try stderr.print(" (an expression or operator chain deeper than {d} levels; list the file under `project.exclude` to skip it)", .{zentinel.ast_backend.max_expression_depth});
    }
    try stderr.writeAll("\n");
}

/// Read one discovered source file, or print `ZNTL_SOURCE_READ_FAILED` and
/// return null. A file over the bound is named as such instead of surfacing the
/// reader's `StreamTooLong`.
fn readSourceFile(gpa: std.mem.Allocator, io: std.Io, root_dir: std.Io.Dir, rel: []const u8, stderr: *std.Io.Writer) !?[]u8 {
    return root_dir.readFileAlloc(io, rel, gpa, source_read_limit) catch |err| {
        if (err == error.StreamTooLong) {
            try stderr.print("error[ZNTL_SOURCE_READ_FAILED]: source file {f} is larger than the {d} MiB limit; list it under `project.exclude` in zentinel.toml\n", .{ shownName(rel), source_read_limit_bytes >> 20 });
        } else {
            try stderr.print("error[ZNTL_SOURCE_READ_FAILED]: could not read {f}: {s}\n", .{ shownName(rel), @errorName(err) });
        }
        return null;
    };
}

/// A documentation file read for `zentinel doctest`.
const DocRead = union(enum) {
    source: []u8,
    /// No file at the path; the caller decides whether that is an error.
    missing,
    /// Unreadable or over the bound; the diagnostic has been printed.
    failed,
};

/// Read one documentation file under the same bound as a source file. A file
/// that is there but cannot be read, or is over the bound, is reported as such
/// rather than as "not found".
fn readDocFile(gpa: std.mem.Allocator, io: std.Io, root_dir: std.Io.Dir, doc_file: []const u8, stderr: *std.Io.Writer) !DocRead {
    const source = root_dir.readFileAlloc(io, doc_file, gpa, source_read_limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return .missing,
        error.StreamTooLong => {
            try stderr.print("error: documentation file {s} is larger than the {d} MiB limit\n", .{ try zentinel.redactCliDiagnosticPath(gpa, doc_file), source_read_limit_bytes >> 20 });
            return .failed;
        },
        else => {
            try stderr.print("error: could not read documentation file {s}: {s}\n", .{ try zentinel.redactCliDiagnosticPath(gpa, doc_file), @errorName(err) });
            return .failed;
        },
    };
    return .{ .source = source };
}

/// Thin presentation adapter. Pure decision logic lives in the zentinel core:
/// `zentinel.route` decides how to handle argv, `zentinel.dispatch` owns the
/// frozen Phase 0 commands, and `zentinel.check_command`/`zentinel.zig_version`
/// own check and version-policy logic. The adapter performs the I/O the core
/// cannot: resolving config existence, reading config bytes, running
/// `zig version`, and writing output.
pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    parent_env: *const std.process.Environ.Map,
) !u8 {
    switch (zentinel.route(args)) {
        .passthrough => return runPassthrough(gpa, io, dir, args, stdout, stderr),
        .version => {
            // stdout names the zentinel version and the Zig `zig version`
            // reports, with the required one beside it when they differ; why a
            // Zig is unusable is environment information on stderr and never
            // makes `version` fatal.
            const zig = discoverZig(gpa, io, dir, parent_env);
            try stdout.print("zentinel {s}\n{s}\n", .{ zentinel.version, try zentinel.zig_version.versionLine(gpa, zig) });
            if (try zentinel.zig_version.statusLine(gpa, zig)) |line| {
                try stderr.print("{s}\n", .{line});
            }
            return 0;
        },
        .check => |globals| return runCheck(gpa, io, dir, globals, stdout, stderr, parent_env),
        .usage_error => |usage| {
            try printUsageError(stderr, usage);
            return 2;
        },
        .run => |inv| return runRun(gpa, io, dir, inv, stdout, stderr, parent_env),
        .list_mutants => |inv| return runListMutants(gpa, io, dir, inv, stdout, stderr, parent_env),
        .doctest => |inv| return runDoctest(gpa, io, dir, inv, stdout, stderr, parent_env),
        .explain => |inv| return runAiCommand(gpa, io, dir, inv, .explain, stdout, stderr, parent_env),
        .suggest => |inv| return runAiCommand(gpa, io, dir, inv, .suggest, stdout, stderr, parent_env),
        .review_tests => |inv| return runAiCommand(gpa, io, dir, inv, .review_tests, stdout, stderr, parent_env),
        .command_help => |topic| {
            // `<command> --help`: deterministic usage block on stdout, exit 0,
            // before any command-local option parsing (docs/CLI_SPEC.md).
            try stdout.writeAll(zentinel.commandHelpText(topic));
            return 0;
        },
    }
}

/// `error[ZNTL_CLI_INVALID_OPTION]: <detail>[: <reason>]`, the one shape every
/// routing-level usage error is printed in.
fn printUsageError(stderr: *std.Io.Writer, usage: zentinel.UsageError) !void {
    if (usage.reason.len > 0) {
        try stderr.print("error[ZNTL_CLI_INVALID_OPTION]: {s}: {s}\n", .{ usage.detail, usage.reason });
    } else {
        try stderr.print("error[ZNTL_CLI_INVALID_OPTION]: {s}\n", .{usage.detail});
    }
}

/// `zentinel check`: validate the config and the environment it will run in.
/// The pure checks live in `zentinel.check_command`; the adapter adds the ones
/// that need the filesystem (the config file itself, the project root, the
/// output and cache directories, workspace siblings).
fn runCheck(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    globals: zentinel.Globals,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    parent_env: *const std.process.Environ.Map,
) !u8 {
    const resolved = (try configPathOrReject(gpa, io, dir, globals, stderr)) orelse return 2;
    const config_source: ?[]const u8 = switch (readConfigFile(gpa, io, dir, resolved)) {
        .bytes => |bytes| bytes,
        .missing => null,
        .unreadable => |why| {
            try printConfigUnreadable(stderr, resolved, why);
            return 2;
        },
    };
    const result = try zentinel.check_command.run(gpa, .{
        .config_source = config_source,
        .config_path = resolved,
        // Validate the compiler the baseline will actually run: discovered
        // in the effective project root with the test environment.
        .zig = discoverZigInProject(gpa, io, dir, globals.root, configProjectRoot(gpa, config_source), parent_env),
    });
    // Once the config itself checks out, validate what only the filesystem can
    // answer, so `check` never passes a config `run` then refuses.
    if (result.exit_code == 0) {
        if (try checkProjectFilesystem(gpa, io, dir, globals.root, resolved, config_source, stderr)) |code| return code;
    }
    if (result.stdout.len > 0) try stdout.writeAll(result.stdout);
    if (result.code.len > 0) {
        try stderr.print("error[{s}]: {s}\n", .{ result.code, result.message });
    } else if (result.message.len > 0) {
        try stderr.print("{s}\n", .{result.message});
    }
    return result.exit_code;
}

/// Phase 0 commands (help/version-policy/init/unknown) plus the
/// invalid-option diagnostics owned by the frozen `dispatch`.
fn runPassthrough(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    const config_exists = blk: {
        dir.access(io, config_path, .{}) catch break :blk false;
        break :blk true;
    };

    const outcome = zentinel.dispatch(args, config_exists);

    // `init` announces "created zentinel.toml" only after the file is actually
    // written: a refused or failed write must not print the success line first.
    if (outcome.write_config) {
        if (try writeInitConfig(gpa, io, dir, outcome, stderr)) |code| return code;
    }

    if (outcome.stdout.len > 0) try stdout.writeAll(outcome.stdout);

    if (outcome.error_code != .none) {
        if (outcome.reason.len > 0) {
            try stderr.print("error[{s}]: {s}: {s}\n", .{ outcome.error_code.token(), outcome.detail, outcome.reason });
        } else {
            try stderr.print("error[{s}]: {s}\n", .{ outcome.error_code.token(), outcome.detail });
        }
    } else if (outcome.stderr.len > 0) {
        try stderr.writeAll(outcome.stderr);
    }

    return outcome.exit_code;
}

/// Render, validate and write the init config. Returns the exit code to stop
/// with (after printing the diagnostic) when nothing was written, else null.
fn writeInitConfig(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    outcome: zentinel.Outcome,
    stderr: *std.Io.Writer,
) !?u8 {
    // Reads follow an in-root symlink; this write never follows any symlink.
    if (zentinel.config.pathEscapesRoot(io, dir, config_path)) {
        try stderr.writeAll("error: zentinel.toml is a symlink; init does not write through a symlink\n");
        return 2;
    }
    const name = inferProjectName(gpa, io, dir, outcome.init_name);
    const text = try zentinel.initConfigText(gpa, outcome.init_test_command, name);
    // Never leave behind a config the next command rejects: the rendered text
    // must load and its test command must be valid shell-free argv.
    if (!try zentinel.initConfigIsValid(gpa, text)) {
        try stderr.writeAll("error[ZNTL_INTERNAL_INVARIANT]: init rendered a config that does not validate; nothing was written\n");
        return 4;
    }
    dir.writeFile(io, .{ .sub_path = config_path, .data = text }) catch |err| {
        try stderr.print("error[ZNTL_CONFIG_IO_FAILED]: could not write {s}: {s}\n", .{ config_path, @errorName(err) });
        return 2;
    };
    return null;
}

/// Basename of the effective project root (`selected_root` joined with
/// `project_root`), or null when it cannot be resolved. Best effort: the name is
/// a label, never a reason to fail a command.
fn projectRootBasename(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, selected_root: []const u8, project_root: []const u8) ?[]const u8 {
    var selected = dir.openDir(io, selected_root, .{}) catch return null;
    defer selected.close(io);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = selected.realPathFile(io, project_root, &buf) catch return null;
    const base = std.Io.Dir.path.basename(buf[0..len]);
    if (base.len == 0) return null;
    return gpa.dupe(u8, base) catch null;
}

/// Resolve the `[project] name` for a freshly written init config: an explicit
/// `--name` wins; otherwise the `.name` field of `build.zig.zon` in the project
/// root; otherwise the project root directory's basename. Returns null -- which
/// keeps the template's `"example"` -- when no candidate is embeddable in
/// the generated TOML (`projectNameEmbeddable`). Inference is best-effort: any read failure
/// falls through to the next source rather than failing `init`.
fn inferProjectName(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, explicit: ?[]const u8) ?[]const u8 {
    if (explicit) |name| return name; // dispatchInit already validated embeddability
    if (dir.readFileAlloc(io, "build.zig.zon", gpa, read_limit) catch null) |zon| {
        if (zentinel.projectNameFromZon(zon)) |name| {
            if (zentinel.projectNameEmbeddable(name)) return name;
        }
    }
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // Resolve "." relative to the handle rather than realPath on the handle
    // itself: the process-cwd handle is the AT_FDCWD pseudo-fd on POSIX, which
    // has no path of its own.
    const len = dir.realPathFile(io, ".", &buf) catch return null;
    const base = std.Io.Dir.path.basename(buf[0..len]);
    if (!zentinel.projectNameEmbeddable(base)) return null;
    return gpa.dupe(u8, base) catch null;
}

/// Resolve the config path, writing a clear error and returning null when the
/// selected root cannot be opened or an explicit `--config` escapes it (F-5).
/// The caller exits 2 on null.
///
/// The selected root is the user's own choice and may be any directory: absolute,
/// `..`-relative, or reached through a symlink. Containment applies to the config
/// path INSIDE that root, so it is checked against the opened root directory
/// whatever way the root was spelled -- checking the joined `root/config` string
/// against the process cwd would reject every `--root ../other` and every
/// symlinked root.
fn configPathOrReject(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, globals: zentinel.Globals, stderr: *std.Io.Writer) !?[]const u8 {
    const resolved = zentinel.resolveConfigPathForRoot(gpa, globals) catch |e| switch (e) {
        error.ConfigOutsideRoot => {
            try stderr.writeAll("error[ZNTL_CLI_INVALID_OPTION]: --config must stay within the project root\n");
            return null;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    var root_dir = (try openSelectedRoot(io, dir, globals.root, stderr)) orelse return null;
    defer root_dir.close(io);
    // A config reached through a symlink inside the root is read (a
    // `zentinel.toml` that links to `ci/zentinel.toml`); one that leads out of
    // the root is refused, under the name that reached it.
    if (zentinel.config.readPathEscapesRoot(io, root_dir, globals.config_path)) {
        if (globals.config_explicit) {
            try stderr.print("error[ZNTL_CLI_INVALID_OPTION]: --config must stay within the project root: a symlink in {s} leads outside it\n", .{globals.config_path});
        } else {
            try printConfigUnreadable(stderr, resolved, "it is a symlink that leads outside the project root");
        }
        return null;
    }
    return resolved;
}

/// Open the selected root (`--root`, default `.`), or print a usage error and
/// return null. Every project command funnels through this, so a root that does
/// not exist is a coded exit-2 diagnostic everywhere instead of an unhandled
/// error trace.
fn openSelectedRoot(io: std.Io, dir: std.Io.Dir, selected_root: []const u8, stderr: *std.Io.Writer) !?std.Io.Dir {
    if (selected_root.len == 0) {
        try stderr.writeAll("error[ZNTL_CLI_INVALID_OPTION]: --root: must not be empty\n");
        return null;
    }
    return dir.openDir(io, selected_root, .{ .iterate = true }) catch |err| {
        try stderr.print("error[ZNTL_CLI_INVALID_OPTION]: --root: could not open {s}: {s}\n", .{ selected_root, @errorName(err) });
        return null;
    };
}

/// Largest config file zentinel loads. A config is a few hundred bytes; a
/// larger file is refused with its own diagnostic rather than reported as
/// missing. Deliberately separate from the source-file `read_limit`.
const config_size_limit: usize = 1 << 20;

/// Outcome of reading the resolved config path. `missing` is the only case
/// reported as ZNTL_CONFIG_NOT_FOUND; a path that exists but is not a loadable
/// file (a directory, unreadable, oversized) is `unreadable` with the reason.
const ConfigRead = union(enum) {
    bytes: []const u8,
    missing,
    unreadable: []const u8,
};

/// Read the resolved config path.
///
/// Precondition: `path` MUST already have been validated by `configPathOrReject`
/// (every caller resolves through it), which checked the config component against
/// the opened selected root. `path` is that root joined with the component, so it
/// is read as is: a second containment check against `dir` is impossible for an
/// absolute or `..`-relative root (it would reject every such root).
fn readConfigFile(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) ConfigRead {
    const bytes = dir.readFileAlloc(io, path, gpa, .limited(config_size_limit + 1)) catch |err| return switch (err) {
        error.FileNotFound => .missing,
        error.StreamTooLong => .{ .unreadable = "file is larger than the 1 MiB config limit" },
        error.IsDir => .{ .unreadable = "path is a directory, not a file" },
        else => .{ .unreadable = @errorName(err) },
    };
    if (bytes.len > config_size_limit) return .{ .unreadable = "file is larger than the 1 MiB config limit" };
    config_read = .{ .config_path = path, .source = bytes };
    return .{ .bytes = bytes };
}

/// The config file this process read. Every command reads at most one, always
/// through `readConfigFile`. `project.root` is opened after loading by code that
/// is handed only the value (`openEffectiveProjectRoot`); this lets its
/// diagnostics name the file and line like every other config diagnostic
/// (docs/CONFIG_SPEC.md) without threading the origin through every command.
var config_read: ?zentinel.check_command.Origin = null;

/// Print `error[<code>]: <config path>:<line>: <message> [<section>.<key>]` for
/// a value of the config this process read. Without one the value is a default
/// and only the message and key are printed.
fn printConfigValueError(
    stderr: *std.Io.Writer,
    code: zentinel.config.Code,
    section: []const u8,
    key: []const u8,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    // An error path: a short-lived arena keeps the callers allocator-free.
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const message = try std.fmt.allocPrint(arena, fmt, args);
    const origin = config_read orelse {
        try stderr.print("error[{s}]: {s} [{s}.{s}]\n", .{ code.token(), message, section, key });
        return;
    };
    try stderr.print("error[{s}]: {s}\n", .{ code.token(), try zentinel.config.formatValueDiagnostic(arena, origin.config_path, origin.source, section, key, message) });
}

fn printConfigUnreadable(stderr: *std.Io.Writer, path: []const u8, why: []const u8) !void {
    try stderr.print("error[{s}]: could not read config {s}: {s}\n", .{ zentinel.config.Code.io_failed.token(), path, why });
}

/// Read the resolved config bytes, or null on any read failure. Same
/// precondition as `readConfigFile`; kept for callers that treat every failure
/// as "no config".
fn readResolvedConfig(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, path: []const u8) ?[]const u8 {
    return switch (readConfigFile(gpa, io, dir, path)) {
        .bytes => |bytes| bytes,
        .missing, .unreadable => null,
    };
}

/// A project config resolved, read and validated for a command.
const LoadedConfig = struct {
    /// Display path: the selected root joined with the config path.
    path: []const u8,
    bytes: []const u8,
    cfg: zentinel.config.Config,
};

/// Resolve, read and validate the project config for `run` / `list-mutants`.
/// Prints the diagnostic and returns null (the caller exits 2) on any failure.
/// Every config diagnostic goes through `config.formatDiagnostic`, so it names
/// the config path, the key and the line whichever command reports it.
fn loadProjectConfig(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, globals: zentinel.Globals, stderr: *std.Io.Writer) !?LoadedConfig {
    const path = (try configPathOrReject(gpa, io, dir, globals, stderr)) orelse return null;
    const bytes = switch (readConfigFile(gpa, io, dir, path)) {
        .bytes => |bytes| bytes,
        .missing => {
            try stderr.print("error[ZNTL_CONFIG_NOT_FOUND]: config not found at {s}\n", .{path});
            return null;
        },
        .unreadable => |why| {
            try printConfigUnreadable(stderr, path, why);
            return null;
        },
    };
    var diag: zentinel.config.Diagnostic = .{};
    const cfg = zentinel.config.load(gpa, bytes, &diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => {
            try stderr.print("error[{s}]: {s}\n", .{ diag.code.token(), try zentinel.config.formatDiagnostic(gpa, path, diag) });
            return null;
        },
    };
    return .{ .path = path, .bytes = bytes, .cfg = cfg };
}

/// The working directory to give a child that should run in `dir`.
///
/// The process's own working directory is passed as `.inherit`, never as a
/// directory handle: `std.Io.Dir.cwd()` is the `AT_FDCWD` pseudo-handle on
/// POSIX, and the Darwin spawn path hands the handle to
/// `posix_spawn_file_actions_addfchdir_np`, which rejects it with `EBADF`. That
/// was a panic in a Debug build and a spurious "zig not found" otherwise, for
/// `zentinel version` and for any command whose `--root` could not be opened.
fn childCwd(dir: std.Io.Dir) std.process.Child.Cwd {
    return if (dir.handle == std.Io.Dir.cwd().handle) .inherit else .{ .dir = dir };
}

/// Run `zig version` and classify the result. A `zig` that cannot be found is
/// `not_found`; one that starts but does not answer with a version (it times
/// out, exits non-zero, is killed, prints nothing or too much) is `failed` with
/// what happened, so the diagnostic says that instead of "not found".
///
/// Discovery runs Zig the way test commands run it: with cwd = `cwd_dir` (the
/// effective project root, where the baseline runs) and the minimal command
/// environment built from `parent_env` (docs/SANDBOX_SECURITY.md). Otherwise a
/// per-directory toolchain shim (asdf, mise, a `.zig-version` wrapper) or a
/// `--root` that differs from the process cwd could validate and record one
/// compiler while the tests run another, and the full developer environment would
/// leak into the probe.
///
/// It runs through `exec.run`, like every test command: the timeout is a
/// wall-clock deadline on the whole command, including a `zig` that has closed
/// its output and keeps running, and on expiry the probe's whole process group
/// is killed. (`std.process.run` applies its timeout per read and then waits
/// without bound.) Output is bounded: a version string is a few bytes.
fn discoverZig(gpa: std.mem.Allocator, io: std.Io, cwd_dir: std.Io.Dir, parent_env: *const std.process.Environ.Map) zentinel.zig_version.Discovery {
    var env = zentinel.runner.minimalEnviron(gpa, parent_env) catch return .{ .failed = .{ .start_failed = "OutOfMemory" } };
    defer env.deinit();
    const result = exec.run(gpa, io, .{
        .argv = &.{ "zig", "version" },
        .cwd = childCwd(cwd_dir),
        .environ_map = &env,
        .stdout_limit = .limited(zig_version_output_limit),
        .stderr_limit = .limited(zig_version_output_limit),
        .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(zig_discovery_timeout_ms), .clock = .awake } },
    }) catch |err| return switch (err) {
        error.FileNotFound => .not_found,
        else => .{ .failed = .{ .start_failed = @errorName(err) } },
    };
    if (result.timed_out) return .{ .failed = .{ .timed_out = zig_discovery_timeout_ms } };
    switch (result.term) {
        .exited => |code| if (code != 0) return .{ .failed = .{ .exited = .{ .code = code, .stderr = result.stderr } } },
        .signal => |sig| return .{ .failed = .{ .signaled = @backingInt(sig) } },
        else => return .{ .failed = .abnormal },
    }
    if (result.stdout_omitted > 0) return .{ .failed = .{ .output_too_large = zig_version_output_limit } };
    const trimmed = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (trimmed.len == 0) return .{ .failed = .no_output };
    return .{ .version = trimmed };
}

/// Bound for `zig version` output in bytes: a version string is a few dozen
/// bytes, so anything larger is not a Zig version.
const zig_version_output_limit: usize = 4096;

/// Wall-clock bound on one `zig version` probe (docs/ZIG_VERSION_POLICY.md).
const zig_discovery_timeout_ms: u64 = 5000;

/// `discoverZig` in the effective project root (`selected_root` joined with the
/// config's `project_root`) for commands that need the version before, or without,
/// opening the root themselves. Best effort: when a directory cannot be opened it
/// falls back to the nearest one that can (the command reports the open failure
/// itself), so discovery never turns a config problem into a Zig problem.
fn discoverZigInProject(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    selected_root: []const u8,
    project_root: []const u8,
    parent_env: *const std.process.Environ.Map,
) zentinel.zig_version.Discovery {
    var selected = dir.openDir(io, selected_root, .{}) catch return discoverZig(gpa, io, dir, parent_env);
    defer selected.close(io);
    if (std.mem.eql(u8, project_root, ".") or zentinel.config.readPathEscapesRoot(io, selected, project_root)) {
        return discoverZig(gpa, io, selected, parent_env);
    }
    var nested = selected.openDir(io, project_root, .{}) catch return discoverZig(gpa, io, selected, parent_env);
    defer nested.close(io);
    return discoverZig(gpa, io, nested, parent_env);
}

/// The `project.root` a config declares, or "." when there is no config or it does
/// not parse (the command itself reports that).
fn configProjectRoot(gpa: std.mem.Allocator, config_source: ?[]const u8) []const u8 {
    const bytes = config_source orelse return ".";
    var diag: zentinel.config.Diagnostic = .{};
    const cfg = zentinel.config.load(gpa, bytes, &diag) catch return ".";
    return cfg.project_root;
}

// --- `zentinel run` (Phase 1) ----------------------------------------------

const run_output_limit = std.Io.Limit.limited(1 << 20);

/// Above this mutant count, a serial (`--jobs 1`) run is slow enough that the
/// one-line `--jobs` discoverability hint is worth emitting on stderr. Advisory
/// only; the configured `run.jobs` default stays 1.
const jobs_hint_threshold: u64 = 50;

/// Side-effect context shared by the real baseline and mutant executors. The
/// deterministic orchestration (zentinel.run_command) stays pure; this adapter
/// provides the process execution and per-mutant filesystem workspaces that
/// docs/SANDBOX_SECURITY.md mandates.
const RunCtx = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    root_dir: std.Io.Dir,
    /// Stable cwd label recorded in the report (never a raw workspace path).
    root_label: []const u8,
    run_id: []const u8,
    timeout: std.Io.Timeout,
    /// `project.workspace_siblings`, linked beside every per-mutant workspace.
    siblings: []const []const u8,
    /// The minimal command environment actually passed to every spawned test
    /// command (docs/SANDBOX_SECURITY.md). This is what makes the report's
    /// `environment_policy = minimal` label truthful.
    env: *const std.process.Environ.Map,
    cleanup_failures: std.atomic.Value(u32),
    /// The unmutated workspace copy the baseline runs in; set before any
    /// command runs.
    baseline_dir: ?std.Io.Dir = null,
    /// The run's snapshot of the project (worker_pool.createSnapshot): every
    /// workspace of the run is copied from it.
    snapshot_dir: ?std.Io.Dir = null,
    /// The fresh workspace the current selection preflight runs in
    /// (`openPreflightWorkspace`); preflights run one at a time.
    preflight: ?WorkspaceCtx = null,
    preflight_rel: []const u8 = "",
    /// The first command that could not be run at all, for the stderr
    /// diagnostic after a failed baseline. Claimed once; read after the run.
    spawn_failure_claimed: std.atomic.Value(bool) = .init(false),
    spawn_failure: SpawnFailure = .{},

    const SpawnFailure = struct {
        program_buf: [256]u8 = undefined,
        program_len: usize = 0,
        err_name: []const u8 = "",

        fn program(f: *const SpawnFailure) []const u8 {
            return f.program_buf[0..f.program_len];
        }
    };

    fn noteSpawnFailure(rt: *RunCtx, argv: []const []const u8, err: anyerror) void {
        if (rt.spawn_failure_claimed.cmpxchgStrong(false, true, .acq_rel, .monotonic) != null) return;
        const program = if (argv.len > 0) argv[0] else "";
        const n = @min(program.len, rt.spawn_failure.program_buf.len);
        @memcpy(rt.spawn_failure.program_buf[0..n], program[0..n]);
        rt.spawn_failure.program_len = n;
        rt.spawn_failure.err_name = @errorName(err);
    }
};

/// Run one configured command via direct argv (no shell), honoring the
/// configured timeout. Spawn/exec failures and timeouts are mapped onto the
/// runner's raw-outcome contract so the deterministic classifier owns the verdict.
/// Wall-clock milliseconds elapsed since `start_ms` (a real-clock millisecond
/// reading). Clamped to >= 0 so a backward clock step can never produce a negative
/// or huge unsigned duration. Report comparisons normalize durations
/// (docs/REPORT_FORMAT.md "Repeated-Run Comparison"), so real timings here stay
/// deterministic for snapshot/dogfood checks.
fn elapsedMs(io: std.Io, start_ms: i64) u64 {
    const now_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
    return @intCast(@max(0, now_ms - start_ms));
}

/// Where `execProcess` keeps a command's captured output: an allocator that
/// returns memory (unlike the run arena behind `rt.gpa`) and is safe to use from
/// the parallel workers. The output lives until `releaseOutput`, called once the
/// outcome is classified (`runner.Executor.release`).
const output_allocator = std.heap.smp_allocator;

/// `runner.Executor.releaseFn` for every executor backed by `execProcess`.
fn releaseOutput(ctx: *anyopaque, raw: zentinel.runner.RawOutcome) void {
    _ = ctx;
    freeOutput(raw);
}

fn freeOutput(raw: zentinel.runner.RawOutcome) void {
    output_allocator.free(raw.stdout);
    output_allocator.free(raw.stderr);
}

fn execProcess(rt: *RunCtx, argv: []const []const u8, cwd: std.process.Child.Cwd) zentinel.runner.RawOutcome {
    const start_ms = std.Io.Timestamp.now(rt.io, .real).toMilliseconds();
    const result = exec.run(output_allocator, rt.io, .{
        .argv = argv,
        .cwd = cwd,
        .stdout_limit = run_output_limit,
        .stderr_limit = run_output_limit,
        .timeout = rt.timeout,
        // Restrict each test command to the documented minimal allowlist
        // (PATH/HOME/TMPDIR/ZIG caches + LC_ALL=C/LANG=C), so the report's
        // `environment_policy = minimal` label is truthful
        // (docs/SANDBOX_SECURITY.md). Phase 1 still cannot fully OS-sandbox.
        .environ_map = rt.env,
    }) catch |err| {
        // The command could not be started (FileNotFound for a program that is
        // not installed) or its output could not be read. It never ran, so it
        // is neither a pass nor a crash: the classifier records a failed
        // command whose evidence names the error.
        rt.noteSpawnFailure(argv, err);
        return .{ .exit_code = null, .timed_out = false, .crashed = false, .spawn_error = @errorName(err), .duration_ms = elapsedMs(rt.io, start_ms), .stdout = "", .stderr = "" };
    };
    return rawOutcome(result, elapsedMs(rt.io, start_ms));
}

/// Map a finished `exec.run` onto the runner's raw-outcome contract. Output
/// beyond `run_output_limit` was truncated by `exec.run`, never treated as a
/// failure, and a timeout keeps the output captured before the deadline, so both
/// reach the report's evidence excerpts.
fn rawOutcome(result: exec.RunResult, duration_ms: u64) zentinel.runner.RawOutcome {
    if (result.timed_out) return .{
        .exit_code = null,
        .timed_out = true,
        .crashed = false,
        .duration_ms = duration_ms,
        .stdout = result.stdout,
        .stderr = result.stderr,
    };
    return switch (result.term) {
        .exited => |code| .{
            .exit_code = @as(i64, code),
            .timed_out = false,
            .crashed = false,
            .duration_ms = duration_ms,
            .stdout = result.stdout,
            .stderr = result.stderr,
        },
        // A signal/stop/unknown termination: the direct child ended without an
        // exit status. Whether that was the compiler or the code under test is
        // the classifier's call, made from the evidence (runner.classifyCommand).
        else => .{
            .exit_code = null,
            .timed_out = false,
            .crashed = true,
            .duration_ms = duration_ms,
            .stdout = result.stdout,
            .stderr = result.stderr,
        },
    };
}

/// Baseline commands run in the unmutated workspace copy, never in the
/// developer's tree: a mutant is judged in a copy, so "the tests pass without a
/// mutation" has to be established in a copy too. Otherwise a test that needs
/// something the copy lacks passes here, fails in every mutant workspace, and
/// every mutant is reported `killed`. Selection preflights do not run here (see
/// `openPreflightWorkspace`).
fn baselineRunFn(ctx: *anyopaque, argv: []const []const u8) zentinel.runner.RawOutcome {
    const rt: *RunCtx = @ptrCast(@alignCast(ctx));
    return execProcess(rt, argv, .{ .dir = rt.baseline_dir.? });
}

/// Create the run's unmutated workspace from the run's snapshot, retrying a
/// transient failure like `setupWorkspaceRetrying` does for mutant workspaces.
fn setupBaselineWorkspace(rt: *RunCtx) !Workspace {
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        return zentinel.worker_pool.createWorkspaceFromSnapshot(rt.io, rt.gpa, rt.root_dir, rt.snapshot_dir.?, rt.run_id, zentinel.worker_pool.baseline_workspace_name, null, &rt.cleanup_failures, rt.siblings) catch |err| {
            if (attempt + 1 >= workspace_setup_attempts) return err;
            std.Thread.yield() catch {};
            continue;
        };
    }
}

/// `run_command.PreflightWorkspaces.openFn`: a fresh unmutated workspace for
/// one selection preflight, copied from the run's snapshot like a mutant
/// workspace. Not the baseline workspace, where the configured commands have
/// already left their outputs: a generated command that passes only because of
/// them would fail in every mutant workspace and "kill" every mutant of its
/// file. Null when the copy fails; the selection then falls back.
fn openPreflightWorkspace(ctx: *anyopaque) ?zentinel.runner.Executor {
    const rt: *RunCtx = @ptrCast(@alignCast(ctx));
    std.debug.assert(rt.preflight == null);
    var attempt: usize = 0;
    const ws = while (true) : (attempt += 1) {
        break zentinel.worker_pool.createWorkspaceFromSnapshot(rt.io, rt.gpa, rt.root_dir, rt.snapshot_dir.?, rt.run_id, zentinel.worker_pool.preflight_workspace_name, null, &rt.cleanup_failures, rt.siblings) catch {
            if (attempt + 1 >= workspace_setup_attempts) return null;
            std.Thread.yield() catch {};
            continue;
        };
    };
    rt.preflight = .{ .rt = rt, .dir = ws.dir };
    rt.preflight_rel = ws.rel;
    return .{ .ctx = &rt.preflight.?, .runFn = workspaceRunFn, .releaseFn = releaseOutput };
}

/// `run_command.PreflightWorkspaces.closeFn`: remove the preflight workspace.
fn closePreflightWorkspace(ctx: *anyopaque) void {
    const rt: *RunCtx = @ptrCast(@alignCast(ctx));
    const w = rt.preflight orelse return;
    w.dir.close(rt.io);
    rt.root_dir.deleteTree(rt.io, rt.preflight_rel) catch {
        _ = rt.cleanup_failures.fetchAdd(1, .monotonic);
    };
    rt.preflight = null;
}

/// After a baseline failure in the unmutated workspace: run the failing command
/// once more in the project root itself. If it passes there, the project's tests
/// are fine and the COPY is what differs, which is worth saying outright -- the
/// report alone would read as "your tests are broken". Advisory stderr output
/// only; the report and the exit code are unchanged.
fn explainWorkspaceOnlyFailure(
    rt: *RunCtx,
    failed: zentinel.report.CommandResult,
    skips: *zentinel.worker_pool.CopySkips,
    stderr: *std.Io.Writer,
) !void {
    const in_root = execProcess(rt, failed.command.argv, .{ .dir = rt.root_dir });
    defer freeOutput(in_root);
    const passes_in_root = !in_root.timed_out and !in_root.crashed and in_root.exit_code != null and in_root.exit_code.? == 0;
    if (!passes_in_root) return;
    try stderr.print(
        \\note: `{s}` passes in the project root but fails in an unmutated workspace copy of it.
        \\note: mutants are tested in such copies, so every one of them would fail for the same reason and be reported as killed; the run stops instead.
        \\
    , .{failed.command.original});
    if (skips.total == 0) {
        try stderr.writeAll("note: nothing inside the project root was left out of the copy.\n");
    } else {
        try stderr.print("note: {d} project {s} not copied into workspaces:\n", .{ skips.total, if (skips.total == 1) "entry is" else "entries are" });
        for (skips.sorted()) |entry| {
            try stderr.print("note:   {f} ({s})\n", .{ shownName(entry.path), entry.reason.describe() });
        }
        if (skips.total > skips.entries.items.len) {
            try stderr.print("note:   ... and {d} more\n", .{skips.total - skips.entries.items.len});
        }
    }
    // Whatever was left out inside the root, an input beside it is a cause too.
    try stderr.writeAll("note: a workspace holds a copy of the project root only: an input beside the root reaches it only through `project.workspace_siblings`, and `.zig-cache`, `zig-out` and `.git` directories are never copied.\n");
}

/// A placeholder executor for paths where the deterministic runner returns
/// before executing any command (invalid patch / workspace-creation failure).
fn unusedRunFn(ctx: *anyopaque, argv: []const []const u8) zentinel.runner.RawOutcome {
    _ = ctx;
    _ = argv;
    return .{ .exit_code = null, .timed_out = false, .crashed = true, .duration_ms = 0, .stdout = "", .stderr = "" };
}

const WorkspaceCtx = struct { rt: *RunCtx, dir: std.Io.Dir };

fn workspaceRunFn(ctx: *anyopaque, argv: []const []const u8) zentinel.runner.RawOutcome {
    const w: *WorkspaceCtx = @ptrCast(@alignCast(ctx));
    return execProcess(w.rt, argv, .{ .dir = w.dir });
}

const Workspace = zentinel.worker_pool.Workspace;

/// Build an isolated per-mutant workspace under the zentinel-controlled cache
/// location: copy the run's snapshot of the project, then overwrite the
/// mutated file with the patched bytes. Isolated by run + content-addressed
/// mutant id, so the developer working tree is never modified. The workspace
/// lifecycle (creation + failure-path unwind) lives in worker_pool beside
/// the workspace path helpers; on success the caller owns `ws.dir`/`ws.rel`.
fn setupWorkspace(rt: *RunCtx, m: zentinel.mutant.Mutant, patched: []const u8) !Workspace {
    return zentinel.worker_pool.createWorkspaceFromSnapshot(rt.io, rt.gpa, rt.root_dir, rt.snapshot_dir.?, rt.run_id, m.id, .{ .file = m.file, .bytes = patched }, &rt.cleanup_failures, rt.siblings);
}

/// Number of times to attempt the per-mutant workspace copy before giving up.
const workspace_setup_attempts: usize = 3;

/// Materialize the workspace, retrying a transient failure a few times. The
/// per-mutant whole-tree copy can hit transient FS pressure (EMFILE/ENFILE from
/// many concurrent workers, a racing external process); the failed attempt
/// already unwinds its partial dir, so a retry starts clean. Between attempts we
/// yield so sibling workers can finish/close their handles. Only after the
/// attempts are exhausted does the caller classify the mutant `invalid` -- without
/// this a momentary FS hiccup silently drops a would-be survivor.
fn setupWorkspaceRetrying(rt: *RunCtx, m: zentinel.mutant.Mutant, patched: []const u8) !Workspace {
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        return setupWorkspace(rt, m, patched) catch |err| {
            if (attempt + 1 >= workspace_setup_attempts) return err;
            std.Thread.yield() catch {};
            continue;
        };
    }
}

/// The per-run workspace container parent: every run's `workspaceRunBase`
/// (`.zig-cache/zentinel/workspaces/{run_id}`) is a direct child. Mirrors the
/// `zig_cache_namespace` label in `buildObservation`.
const workspaces_parent = zentinel.worker_pool.workspaces_parent;

/// Best-effort sweep of `run_*` workspace containers abandoned by interrupted
/// runs (a SIGINT/crash before the end-of-run release), which otherwise
/// accumulate one full-tree copy each under the controlled cache namespace.
/// Only containers whose run lock can be taken are removed -- their owner has
/// exited -- so a run in progress in the same project (another shell, another
/// CI job) keeps its workspaces. See `worker_pool.sweepStaleRunContainers`.
fn sweepStaleRunWorkspaces(io: std.Io, gpa: std.mem.Allocator, root_dir: std.Io.Dir, current_run_id: []const u8) void {
    zentinel.worker_pool.sweepStaleRunContainers(io, gpa, root_dir, workspaces_parent, "run_", current_run_id);
}

/// Terminal `.invalid` result for a single mutant when this worker hits OOM
/// (C3). A worker task that `@panic`s aborts the whole process and skips every
/// deferred workspace cleanup; classifying the one mutant `.invalid` instead
/// lets the run finish and its cleanup defers fire. The `sandbox:` prefix
/// satisfies the report validator's `.invalid` failure-summary contract
/// (report.zig invalidSummaryOk); the static summary needs no allocation, which
/// is exactly what an OOM path must avoid. `runModesFn` mirrors this with
/// `out[k] = .invalid`.
fn oomInvalidResult(m: zentinel.mutant.Mutant, mode: zentinel.report.Mode) zentinel.mutant_runner.MutationResult {
    return .{
        .mutant_id = m.id,
        .status = .invalid,
        .mode = mode,
        .classifier_source = .sandbox_validation,
        .commands = &.{},
        .evidence = .{ .failure_summary = "sandbox: out of memory while running mutant" },
        .skip_reason = null,
    };
}

/// The `runFn` entry the `MutantRunner` contract requires as a mandatory field.
/// UNREACHABLE in the binary: the adapter always supplies `runSpecsFn` and
/// `runModesFn` too (see the `MutantRunner` built in `runRun`), and
/// `run_command.MutantRunner.runSpecs`/`runModes` only fall back to `runFn` when
/// those are null. It exists to satisfy the mandatory field and to back
/// runFn-only test executors that drive the parse-then-runSpecs path. It parses
/// each command string to argv, then delegates to `mutantRunSpecsFn`.
fn mutantRunFn(
    ctx: *anyopaque,
    m: zentinel.mutant.Mutant,
    source: []const u8,
    commands: []const []const u8,
    mode: zentinel.report.Mode,
) zentinel.mutant_runner.MutationResult {
    const rt: *RunCtx = @ptrCast(@alignCast(ctx));
    var specs: std.ArrayList(zentinel.command.Spec) = .empty;
    for (commands) |original| {
        const argv = switch (zentinel.command.parse(rt.gpa, original) catch return oomInvalidResult(m, mode)) {
            .ok => |a| a,
            .invalid => return zentinel.mutant_runner.run(rt.gpa, m, source, .created, commands, rt.root_label, zentinel.runner.Executor{ .ctx = rt, .runFn = unusedRunFn }, mode) catch return oomInvalidResult(m, mode),
        };
        specs.append(rt.gpa, .{ .original = original, .argv = argv }) catch return oomInvalidResult(m, mode);
    }
    return mutantRunSpecsFn(ctx, m, source, specs.items, mode);
}

fn mutantRunSpecsFn(
    ctx: *anyopaque,
    m: zentinel.mutant.Mutant,
    source: []const u8,
    commands: []const zentinel.command.Spec,
    mode: zentinel.report.Mode,
) zentinel.mutant_runner.MutationResult {
    const rt: *RunCtx = @ptrCast(@alignCast(ctx));
    const disabled = zentinel.runner.Executor{ .ctx = rt, .runFn = unusedRunFn };

    // Compute patched bytes up front; an invalid patch is classified by the
    // deterministic runner (which re-validates and returns without executing).
    // An OOM in any classification step is downgraded to a single `.invalid`
    // mutant (oomInvalidResult) instead of a process-aborting panic (C3).
    const patched = zentinel.sandbox.apply(rt.gpa, source, m) catch {
        return zentinel.mutant_runner.runSpecs(rt.gpa, m, source, .created, commands, rt.root_label, disabled, mode) catch return oomInvalidResult(m, mode);
    };
    const ws = setupWorkspaceRetrying(rt, m, patched) catch {
        return zentinel.mutant_runner.runSpecs(rt.gpa, m, source, .create_failed, commands, rt.root_label, disabled, mode) catch return oomInvalidResult(m, mode);
    };
    defer {
        ws.dir.close(rt.io);
        rt.root_dir.deleteTree(rt.io, ws.rel) catch {
            _ = rt.cleanup_failures.fetchAdd(1, .monotonic);
        };
    }
    var wctx = WorkspaceCtx{ .rt = rt, .dir = ws.dir };
    const executor = zentinel.runner.Executor{ .ctx = &wctx, .runFn = workspaceRunFn, .releaseFn = releaseOutput };
    return zentinel.mutant_runner.runSpecs(rt.gpa, m, source, .created, commands, rt.root_label, executor, mode) catch return oomInvalidResult(m, mode);
}

/// Run one mutant across `modes` in a SINGLE materialized workspace: the
/// patched source is build-mode-independent, so the workspace (and its copied
/// tree) is created once and every mode -- plus an optional per-mode configured
/// reverification -- executes against it, instead of re-copying the project tree
/// per mode. Mirrors `mutantRunSpecsFn`'s validate/create/cleanup contract; called
/// once per mutant under the worker pool, so workspaces stay content-addressed and
/// isolated exactly as in Phase B. `out.len == modes.len`.
fn mutantRunModesFn(
    ctx: *anyopaque,
    m: zentinel.mutant.Mutant,
    source: []const u8,
    specs: []const zentinel.command.Spec,
    reverify_specs: []const zentinel.command.Spec,
    modes: []const zentinel.report.Mode,
    out: []zentinel.report.ResultStatus,
) void {
    const rt: *RunCtx = @ptrCast(@alignCast(ctx));
    const disabled = zentinel.runner.Executor{ .ctx = rt, .runFn = unusedRunFn };
    // An OOM in any per-mode classification writes `.invalid` for that mode and
    // returns normally (C3), so a worker never aborts the process and the
    // workspace-cleanup defer still fires. Mirrors oomInvalidResult's status.
    const patched = zentinel.sandbox.apply(rt.gpa, source, m) catch {
        // Invalid patch: the runner re-validates and classifies each mode invalid.
        for (modes, 0..) |mode, k| out[k] = if (zentinel.mutant_runner.runSpecs(rt.gpa, m, source, .created, specs, rt.root_label, disabled, mode)) |r| r.status else |_| .invalid;
        return;
    };
    const ws = setupWorkspaceRetrying(rt, m, patched) catch {
        for (modes, 0..) |mode, k| out[k] = if (zentinel.mutant_runner.runSpecs(rt.gpa, m, source, .create_failed, specs, rt.root_label, disabled, mode)) |r| r.status else |_| .invalid;
        return;
    };
    defer {
        ws.dir.close(rt.io);
        rt.root_dir.deleteTree(rt.io, ws.rel) catch {
            _ = rt.cleanup_failures.fetchAdd(1, .monotonic);
        };
    }
    var wctx = WorkspaceCtx{ .rt = rt, .dir = ws.dir };
    const executor = zentinel.runner.Executor{ .ctx = &wctx, .runFn = workspaceRunFn, .releaseFn = releaseOutput };
    for (modes, 0..) |mode, k| {
        const narrowed = zentinel.mutant_runner.runSpecs(rt.gpa, m, source, .created, specs, rt.root_label, executor, mode) catch {
            out[k] = .invalid;
            continue;
        };
        out[k] = if (narrowed.status == .survived and reverify_specs.len > 0)
            (if (zentinel.mutant_runner.runSpecs(rt.gpa, m, source, .created, reverify_specs, rt.root_label, executor, mode)) |r| r.status else |_| .invalid)
        else
            narrowed.status;
    }
}

/// Hex SHA-256 of every input a mutant's workspace can observe beyond the
/// discovered sources (`run_command.Observation.workspace_inputs_hash`): the
/// digest of the run's snapshot of the project (`worker_pool.createSnapshot`:
/// exactly what every workspace is copied from, so the key and the copies agree
/// by construction), and the digest of everything readable through the
/// `project.workspace_siblings` links (`worker_pool.siblingsDigest`).
fn workspaceInputsHash(gpa: std.mem.Allocator, snapshot_digest: [32]u8, siblings_digest: [32]u8) ![]const u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update("zentinel.workspace-inputs.v3\n");
    h.update(&snapshot_digest);
    h.update(&siblings_digest);
    var out: [32]u8 = undefined;
    h.final(&out);
    return gpa.dupe(u8, &std.fmt.bytesToHex(out, .lower));
}

/// Build the run observation metadata (run id, ISO timestamp, config hash).
fn buildObservation(gpa: std.mem.Allocator, io: std.Io, cfg_bytes: []const u8, zig_label: []const u8, root_label: []const u8) !zentinel.run_command.Observation {
    const ts = std.Io.Timestamp.now(io, .real).toMilliseconds();
    const run_id = try zentinel.allocRunId(gpa, io, "run", ts);

    const started_at = try zentinel.report.isoTimestamp(gpa, ts);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(cfg_bytes, &digest, .{});
    const config_hash = try gpa.print("sha256:{s}", .{std.fmt.bytesToHex(digest, .lower)});

    return .{
        .run_id = run_id,
        .started_at = started_at,
        .project_root = root_label,
        .zentinel_version = zentinel.version,
        .zig_version = zig_label,
        .config_hash = config_hash,
        // Normalized Zig cache namespace label: per-mutant workspaces are
        // isolated under this controlled location (docs/SANDBOX_SECURITY.md).
        .zig_cache_namespace = ".zig-cache/zentinel/workspaces",
        // Unknown until the run ends; `runRun` fills in the measured value.
        .duration_ms = 0,
    };
}

fn timeoutFromMs(ms: i64) std.Io.Timeout {
    if (ms <= 0) return .none;
    // `.awake` excludes suspend time; `exec.run` resolves this duration to an
    // absolute deadline once, so it bounds wall time and not per-read idle time.
    return .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(ms), .clock = .awake } };
}

const EffectiveProjectRoot = struct {
    selected: std.Io.Dir,
    nested: ?std.Io.Dir = null,

    fn dir(self: EffectiveProjectRoot) std.Io.Dir {
        return self.nested orelse self.selected;
    }

    fn close(self: *EffectiveProjectRoot, io: std.Io) void {
        if (self.nested) |*nested| nested.close(io);
        self.selected.close(io);
    }
};

/// Open the effective project root: the selected root (`--root`, default the
/// current directory) joined with the config's `project.root`
/// (docs/CONFIG_SPEC.md). Prints a coded diagnostic and returns null when either
/// directory cannot be opened or `project.root` leaves the selected root.
fn openEffectiveProjectRoot(
    io: std.Io,
    dir: std.Io.Dir,
    selected_root: []const u8,
    project_root: []const u8,
    stderr: *std.Io.Writer,
) !?EffectiveProjectRoot {
    var selected = (try openSelectedRoot(io, dir, selected_root, stderr)) orelse return null;
    errdefer selected.close(io);
    if (std.mem.eql(u8, project_root, ".")) return .{ .selected = selected };
    // Like the config file, `project.root` may be an in-root symlink.
    if (zentinel.config.readPathEscapesRoot(io, selected, project_root)) {
        try printConfigValueError(stderr, .invalid_value, "project", "root", "project.root must stay within the selected root: {s}", .{project_root});
        selected.close(io);
        return null;
    }
    const nested = selected.openDir(io, project_root, .{ .iterate = true }) catch |err| {
        try printConfigValueError(stderr, .invalid_value, "project", "root", "could not open project.root {s}: {s}", .{ project_root, @errorName(err) });
        selected.close(io);
        return null;
    };
    return .{ .selected = selected, .nested = nested };
}

/// Filesystem-backed `check_command.SiblingProbe`: does `../name` exist beside
/// the effective project root.
const SiblingFsProbe = struct {
    io: std.Io,
    root_dir: std.Io.Dir,

    fn exists(ctx: *anyopaque, path: []const u8) bool {
        const self: *SiblingFsProbe = @ptrCast(@alignCast(ctx));
        self.root_dir.access(self.io, path, .{}) catch return false;
        return true;
    }
};

/// The filesystem half of `zentinel check`: returns an exit code (after printing
/// the diagnostic) when the config names something that is not usable on disk,
/// else null. Runs only after the config passed every pure check, so an
/// unparsable config never reaches it. Covers what `run` would otherwise refuse
/// only later -- some of it after executing every mutant:
///
/// - `project.root` must open and stay inside the selected root;
/// - `report.output_dir` must not be reached through a symlink, must not name
///   or sit below an existing non-directory, and no report file the run writes
///   there may be an existing directory -- the same check `run` makes before
///   its baseline. `cache.directory` is not checked here: `run` degrades to no
///   result cache with a note instead;
/// - every `project.workspace_siblings` entry must exist beside the root.
fn checkProjectFilesystem(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    selected_root: []const u8,
    resolved_config: []const u8,
    config_source: ?[]const u8,
    stderr: *std.Io.Writer,
) !?u8 {
    const bytes = config_source orelse return null;
    const origin: zentinel.check_command.Origin = .{ .config_path = resolved_config, .source = bytes };
    var diag: zentinel.config.Diagnostic = .{};
    const cfg = zentinel.config.load(gpa, bytes, &diag) catch return null;
    var roots = (try openEffectiveProjectRoot(io, dir, selected_root, cfg.project_root, stderr)) orelse return 2;
    defer roots.close(io);
    if (try refuseUnusableOutputDir(gpa, io, roots.dir(), cfg, true, stderr)) |code| return code;
    if (cfg.workspace_siblings.len == 0) return null;
    var fs_probe: SiblingFsProbe = .{ .io = io, .root_dir = roots.dir() };
    const probe: zentinel.check_command.SiblingProbe = .{ .ctx = &fs_probe, .existsFn = SiblingFsProbe.exists };
    if (try zentinel.check_command.missingSibling(gpa, cfg, probe, origin)) |failure| {
        try stderr.print("error[{s}]: {s}\n", .{ failure.code, failure.message });
        return failure.exit_code;
    }
    return null;
}

fn defaultLoadedConfig(arena: std.mem.Allocator) !zentinel.config.Config {
    var diag: zentinel.config.Diagnostic = .{};
    return zentinel.config.load(arena, "", &diag) catch |err| switch (err) {
        error.Invalid => unreachable,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

fn doctestConfigOrDefault(
    arena: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    globals: zentinel.Globals,
    stderr: *std.Io.Writer,
) !?zentinel.config.Config {
    const resolved = (try configPathOrReject(arena, io, dir, globals, stderr)) orelse return null;
    const bytes = switch (readConfigFile(arena, io, dir, resolved)) {
        .bytes => |bytes| bytes,
        .missing => {
            if (globals.config_explicit) {
                try stderr.print("error[ZNTL_CONFIG_NOT_FOUND]: config not found at {s}\n", .{resolved});
                return null;
            }
            // `doctest` needs no config: without one at the default path it
            // runs with the defaults.
            return try defaultLoadedConfig(arena);
        },
        // A config that is there is the project's config, whether or not
        // `--config` named it. Falling back to the defaults for one that is
        // unreadable or invalid would run the documentation under a timeout
        // and a Zig pin the project never chose, without saying so.
        .unreadable => |why| {
            try printConfigUnreadable(stderr, resolved, why);
            return null;
        },
    };
    var diag: zentinel.config.Diagnostic = .{};
    return zentinel.config.load(arena, bytes, &diag) catch |err| switch (err) {
        error.Invalid => {
            try stderr.print("error[{s}]: {s}\n", .{ diag.code.token(), try zentinel.config.formatDiagnostic(arena, resolved, diag) });
            return null;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
}

/// Per-mutant progress sink for `zentinel run` (docs/CLI_SPEC.md): one line per
/// completed mutant on STDERR only, so stdout stays reserved for the selected
/// `--report` rendering. Worker threads notify concurrently under `--jobs > 1`,
/// so writes are serialized with the same spinlock discipline as
/// worker_pool.LockedAllocator (std.Io.Writer is not thread-safe). Each line is
/// flushed immediately -- progress that sits in a 4 KiB buffer until process
/// exit would defeat its purpose.
const ProgressSink = struct {
    stderr: *std.Io.Writer,
    locked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn notify(ctx: *anyopaque, completed: usize, total: usize, event: zentinel.run_command.ProgressEvent) void {
        const self: *ProgressSink = @ptrCast(@alignCast(ctx));
        while (self.locked.swap(true, .acquire)) std.atomic.spinLoopHint();
        defer self.locked.store(false, .release);
        // Progress is advisory; a write failure must never affect the run.
        // The operator and file name are escaped like the text report's
        // values, so a file name cannot forge a line or drive the terminal.
        const escaped = zentinel.report_text.escaped;
        self.stderr.print("[{d}/{d}] {s} {f} {f}:{d}\n", .{
            completed,
            total,
            @tagName(event.status),
            escaped(event.operator),
            escaped(event.file),
            event.line,
        }) catch return;
        self.stderr.flush() catch return;
    }
};

/// Split a comma-separated `--scope-files` value into trimmed, non-empty
/// project-relative paths in the canonical form discovery emits (`./src/a.zig`
/// and `src//a.zig` both name `src/a.zig`), so an entry is never dropped for
/// its spelling alone.
fn splitScopeCsv(gpa: std.mem.Allocator, csv: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |raw| {
        const p = std.mem.trim(u8, raw, " \t\r\n");
        if (p.len == 0) continue;
        try list.append(gpa, try zentinel.project_model.canonicalRelativePath(gpa, p));
    }
    return list.toOwnedSlice(gpa);
}

/// Bound on one git listing of the diff scope. The listings are already
/// limited to `.zig` files outside `.zig-cache` and `zig-out` by pathspec, so
/// this is far above any real project; a listing that exceeds it fails the
/// command rather than silently narrowing the scope.
const git_output_limit_bytes = 64 << 20;
const git_timeout_ms = 10000;

/// The pathspecs of every diff-scope git query: only a `.zig` file can be an
/// eligible source, and discovery never enters `.zig-cache` or `zig-out`, so
/// git need not list anything else (an untracked `.zig-cache` alone can hold
/// tens of thousands of files).
const git_scope_pathspecs = [_][]const u8{ "--", ":(glob)**/*.zig", ":(exclude,glob)**/.zig-cache/**", ":(exclude,glob)**/zig-out/**" };

/// Why a git query of the diff scope gave no usable listing: the command and
/// what went wrong, for the diagnostic.
const GitFailure = struct {
    command: []const u8 = "git",
    cause: []const u8 = "",
};

/// Append `text` to `out` with control characters (and, in text that is not
/// valid UTF-8, every non-ASCII byte) written as `\xNN`, so text from git or a
/// user-supplied ref cannot drive the terminal.
fn appendEscaped(gpa: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    const utf8 = std.unicode.utf8ValidateSlice(text);
    for (text) |c| {
        if (c < 0x20 or c == 0x7f or (!utf8 and c >= 0x80)) {
            try out.print(gpa, "\\x{x:0>2}", .{c});
        } else try out.append(gpa, c);
    }
}

/// Run one git query in the project root and return its stdout. Every git
/// invocation of the diff scope goes through here, so the handling of the
/// process result lives in exactly one place: any failure to get a complete
/// listing is an error, never a shorter listing, and `failure` says what it was.
fn gitOutput(gpa: std.mem.Allocator, io: std.Io, root_dir: std.Io.Dir, argv: []const []const u8, failure: *GitFailure) ![]const u8 {
    var command: std.ArrayList(u8) = .empty;
    for (argv, 0..) |arg, i| {
        if (i != 0) try command.append(gpa, ' ');
        try appendEscaped(gpa, &command, arg);
    }
    failure.command = command.items;
    const result = exec.run(gpa, io, .{
        .argv = argv,
        .cwd = .{ .dir = root_dir },
        .stdout_limit = .limited(git_output_limit_bytes),
        .stderr_limit = run_output_limit,
        .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(git_timeout_ms), .clock = .awake } },
    }) catch |err| {
        failure.cause = try gpa.print("git could not be started ({s})", .{@errorName(err)});
        return error.GitUnavailable;
    };
    // A list cut short by the timeout or by the output limit would silently
    // narrow the mutation scope, so neither is accepted as an answer.
    if (result.timed_out) {
        failure.cause = try gpa.print("it did not finish within {d} s", .{git_timeout_ms / 1000});
        return error.GitFailed;
    }
    if (result.stdout_omitted != 0) {
        failure.cause = try gpa.print("its listing exceeded {d} MiB", .{git_output_limit_bytes >> 20});
        return error.GitFailed;
    }
    const code: u32 = switch (result.term) {
        .exited => |code| code,
        else => {
            failure.cause = "it was terminated by a signal";
            return error.GitFailed;
        },
    };
    if (code != 0) {
        var cause: std.ArrayList(u8) = .empty;
        try cause.print(gpa, "it exited with code {d}", .{code});
        // git's own reason is the first line it printed ("fatal: not a git
        // repository", "fatal: bad revision 'main'").
        var lines = std.mem.tokenizeAny(u8, result.stderr, "\r\n");
        if (lines.next()) |line| {
            try cause.appendSlice(gpa, ": ");
            try appendEscaped(gpa, &cause, line[0..@min(line.len, 300)]);
        }
        failure.cause = cause.items;
        return error.GitFailed;
    }
    return result.stdout;
}

/// Changed project-relative files per git. `base` is the comparison point:
/// "HEAD" for working-tree+index changes (`--changed-only`) or an explicit ref
/// (`--diff <ref>`). `--relative` makes git emit paths relative to the project
/// root so they match discovered source paths.
///
/// Paths are read NUL-separated (`-z`) with `core.quotePath=false`: the default
/// newline listing C-quotes any path holding a non-ASCII byte, a quote or a
/// control character (`"src/caf\303\251.zig"`), which then matches no
/// discovered file and silently drops it from the scope. Untracked files that
/// are not ignored are part of the working tree's changes too, but `git diff`
/// never lists them, so they are added from `git ls-files --others`.
fn gitChangedFiles(gpa: std.mem.Allocator, io: std.Io, root_dir: std.Io.Dir, base: []const u8, failure: *GitFailure) ![]const []const u8 {
    // `--end-of-options` immediately before `base` stops git from interpreting
    // a ref that begins with `-` as an option. The `--` that follows it only
    // separates the pathspecs (`git_scope_pathspecs`) from the revision.
    const tracked = try gitOutput(gpa, io, root_dir, &(.{ "git", "-c", "core.quotePath=false", "diff", "--name-only", "-z", "--relative", "--end-of-options", base } ++ git_scope_pathspecs), failure);
    const untracked = try gitOutput(gpa, io, root_dir, &(.{ "git", "-c", "core.quotePath=false", "ls-files", "--others", "--exclude-standard", "-z" } ++ git_scope_pathspecs), failure);
    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(gpa, try zentinel.project_model.splitNulPaths(gpa, tracked));
    try list.appendSlice(gpa, try zentinel.project_model.splitNulPaths(gpa, untracked));
    return list.toOwnedSlice(gpa);
}

/// Keep the discovered source paths that appear in `changed`. A changed file
/// outside the include globs (a doc, a build script) has no candidates anyway, so
/// intersecting against discovered files is what bounds mutation to eligible code.
fn intersectScope(gpa: std.mem.Allocator, changed: []const []const u8, sources: []const []const u8) ![]const []const u8 {
    var set = std.StringHashMap(void).init(gpa);
    defer set.deinit();
    for (changed) |c| try set.put(c, {});
    var list: std.ArrayList([]const u8) = .empty;
    for (sources) |path| {
        if (set.contains(path)) try list.append(gpa, path);
    }
    return list.toOwnedSlice(gpa);
}

/// Whether `at` is one of `paths` or a directory holding one of them.
fn holdsPath(paths: []const []const u8, at: []const u8) bool {
    for (paths) |p| {
        if (std.mem.eql(u8, p, at)) return true;
        if (p.len > at.len and std.mem.startsWith(u8, p, at) and p[at.len] == '/') return true;
    }
    return false;
}

/// Resolve the diff-scope CLI inputs into `opts.scope_files` (the project-relative
/// set the deterministic core filters candidates by). Git runs HERE in the adapter,
/// never in the core (I-022). Returns a non-null exit code the caller should return
/// on a git error; null means resolution succeeded -- the scope set was set, or left
/// null when no scope flag was given so the run stays unscoped (today's behavior).
fn resolveScopeFiles(
    gpa: std.mem.Allocator,
    io: std.Io,
    root_dir: std.Io.Dir,
    opts: *zentinel.run_command.Options,
    sources: []const []const u8,
    stderr: *std.Io.Writer,
) !?u8 {
    var scope: []const []const u8 = undefined;
    if (opts.scope_files_csv) |csv| {
        const requested = try splitScopeCsv(gpa, csv);
        scope = try intersectScope(gpa, requested, sources);
        // An explicit entry that names no eligible source file is most often a
        // typo; say so instead of silently running a narrower scope.
        for (requested) |entry| {
            var found = false;
            for (scope) |kept| {
                if (std.mem.eql(u8, kept, entry)) found = true;
            }
            if (!found) try stderr.print("note: --scope-files entry matches no eligible source file: {s}\n", .{entry});
        }
    } else if (opts.changed_only or opts.diff_base != null) {
        const base = opts.diff_base orelse "HEAD";
        var failure: GitFailure = .{};
        const changed = gitChangedFiles(gpa, io, root_dir, base, &failure) catch |err| {
            if (err == error.OutOfMemory) return err;
            try stderr.print("error[ZNTL_DIFF_SCOPE_FAILED]: could not derive changed files from git: `{s}` failed: {s}; use --scope-files to pass an explicit list\n", .{ failure.command, failure.cause });
            try stderr.flush();
            return 2;
        };
        scope = try intersectScope(gpa, changed, sources);
    } else {
        return null; // no diff-scope requested -> full run
    }
    opts.scope_files = scope;
    // An empty scope is a legitimate outcome (nothing eligible changed), so report
    // it clearly and run 0 mutants rather than silently exiting as if a full run
    // found no survivors. Flush so the note is emitted intact before the per-mutant
    // progress sink (which also flushes) starts writing to the same stderr.
    if (scope.len == 0) {
        try stderr.writeAll("note[ZNTL_DIFF_SCOPE_EMPTY]: diff scope matched no eligible source files; running 0 mutants\n");
    } else {
        try stderr.print("note: diff scope -> {d} eligible file(s)\n", .{scope.len});
    }
    try stderr.flush();
    return null;
}

/// Discover the eligible source files of the project, or print a coded
/// diagnostic and return null (the caller exits 2) when a directory that may
/// hold eligible files cannot be read. Directories the config excludes, or that
/// no include pattern reaches, are never opened, so an unreadable tree outside
/// the source set does not fail the command. Each symlink and non-UTF-8 path
/// discovery leaves out is named in a note.
fn discoverSources(
    gpa: std.mem.Allocator,
    io: std.Io,
    root_dir: std.Io.Dir,
    cfg: zentinel.config.Config,
    stderr: *std.Io.Writer,
) !?[][]const u8 {
    var failure: zentinel.project_model.WalkFailure = .{};
    const found = zentinel.project_model.discoverReporting(gpa, io, root_dir, cfg.include, cfg.exclude, &failure) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.WalkFailed => {
            const where: []const u8 = if (failure.path.len == 0) "a directory under the project root" else try zentinel.project_model.displayPath(gpa, failure.path);
            try stderr.print("error[ZNTL_SOURCE_READ_FAILED]: could not read directory {f}: {s}\n", .{ shownName(where), @errorName(failure.cause) });
            return null;
        },
    };
    for (found.skipped) |skip| {
        const shown = try zentinel.project_model.displayPath(gpa, skip.path);
        switch (skip.reason) {
            .symlink => try stderr.print("note: skipped symlink {f}: source discovery does not follow symbolic links\n", .{shownName(shown)}),
            .not_utf8 => try stderr.print("note: skipped {f}: the path is not valid UTF-8\n", .{shownName(shown)}),
        }
    }
    if (found.skipped.len > 0) try stderr.flush();
    return found.files;
}

/// `zentinel run`: load config, validate Zig, discover eligible source files
/// from config globs, run the deterministic Phase 1 flow over real executors,
/// then write the JSON report and a concise survivor-focused summary.
fn runRun(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    inv: zentinel.RunInvocation,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    parent_env: *const std.process.Environ.Map,
) !u8 {
    var problem: zentinel.run_command.ParseProblem = .{};
    var options = zentinel.run_command.parseArgsReporting(inv.args, &problem) catch |err| {
        const detail = switch (err) {
            error.MissingValue => {
                try printUsageError(stderr, .{ .detail = problem.missing_value_for orelse "", .reason = zentinel.missing_value_reason });
                return 2;
            },
            error.UnknownOption => {
                try stderr.print("error[ZNTL_CLI_INVALID_OPTION]: unknown run option: {s}\n", .{problem.unknown_option orelse ""});
                return 2;
            },
            error.UnknownOperator => "--operator is not a known operator name; see docs/MUTATOR_SPEC.md for the operator list",
            error.PreviewOperator => "--operator names a preview operator that is not emitted yet; see docs/MUTATOR_SPEC.md for the stable operators",
            error.ConflictingOptions => "--verbose/--quiet are mutually exclusive, and --changed-only/--diff/--scope-files are mutually exclusive diff-scope inputs",
            error.DuplicateOption => "a value-taking option was given more than once; specify each of --config/--root/--operator/--mutant/--report/--output/--jobs/--mode/--diff/--scope-files at most once",
            error.InvalidReportFormat => "--report must be text, json, jsonl, or junit",
            error.InvalidJobs => "--jobs must be a positive integer",
            error.InvalidMode => "--mode must be Debug, ReleaseSafe, ReleaseFast, or ReleaseSmall",
            error.BackendNotInRun => "--backend is list-mutants-only; run always uses the stable AST backend (the experimental ZIR backend lists candidates and never takes part in a run)",
        };
        try stderr.print("error[ZNTL_CLI_INVALID_OPTION]: {s}\n", .{detail});
        return 2;
    };

    // `--config`/`--root` may follow the subcommand (docs/CLI_SPEC.md); giving one
    // on both sides of `run` is a duplicate.
    const globals = switch (zentinel.mergeLocalGlobals(inv.globals, options.local_config, options.local_root)) {
        .globals => |g| g,
        .usage_error => |usage| {
            try printUsageError(stderr, usage);
            return 2;
        },
    };

    const loaded = (try loadProjectConfig(gpa, io, dir, globals, stderr)) orelse return 2;
    const cfg = loaded.cfg;
    const cfg_bytes = loaded.bytes;
    const origin: zentinel.check_command.Origin = .{ .config_path = loaded.path, .source = cfg_bytes };
    // A test command the grammar rejects is refused before anything runs, with
    // the config line, as `check` reports it.
    if (try zentinel.check_command.invalidCommand(gpa, cfg, origin)) |failure| {
        try stderr.print("error[{s}]: {s}\n", .{ failure.code, failure.message });
        return failure.exit_code;
    }

    // A known operator the config does not enable can match no candidate; that
    // is a mistake in the invocation, not a clean run with 0 mutants.
    if (options.operator_filter) |operator| {
        if (!zentinel.config.operatorEnabled(cfg, operator)) {
            try stderr.print("error[ZNTL_CLI_INVALID_OPTION]: --operator {s} is not enabled in [mutators] enabled ({s})\n", .{ operator, loaded.path });
            return 2;
        }
    }
    // `backend.default` selects the listing backend only; say so rather than
    // let a configured `zir` look like it shaped the run.
    if (!std.mem.eql(u8, cfg.backend_default, "ast")) {
        try stderr.print("note: backend.default = \"{s}\" applies to list-mutants only; run always uses the stable AST backend\n", .{cfg.backend_default});
    }

    var roots = (try openEffectiveProjectRoot(io, dir, globals.root, cfg.project_root, stderr)) orelse return 2;
    defer roots.close(io);
    const root_dir = roots.dir();

    // Every report path this run will write is checked now, not when the
    // report is written after every mutant has run.
    if (try refuseUnusableReportPaths(gpa, io, root_dir, cfg, options.output, stderr)) |code| return code;

    // Discover Zig exactly as the baseline will run it (cwd = the effective
    // project root, minimal command environment), so the version validated and
    // recorded in the report is the compiler the tests actually use.
    const zig = discoverZig(gpa, io, root_dir, parent_env);
    const fatal_zig = try zentinel.zig_version.fatalStatusLine(gpa, zig);
    if (fatal_zig.len > 0) {
        try stderr.print("{s}\n", .{fatal_zig});
        return zentinel.zig_version.failureExit(zig);
    }
    const zig_label = zentinel.zig_version.supportedLabel(zig).?;

    const discovered = (try discoverSources(gpa, io, root_dir, cfg, stderr)) orelse return 2;
    // Nothing to mutate is a configuration problem, not a clean run: say so
    // before the baseline spends a test run on it (docs/FAILURE_MODES.md F-006).
    if (discovered.len == 0) {
        try stderr.writeAll("error[ZNTL_PROJECT_NO_SOURCES]: project.include and project.exclude select no .zig source file under the project root; nothing to mutate\n");
        return 2;
    }
    for (discovered) |rel| {
        if (zentinel.config.pathEscapesRoot(io, root_dir, rel)) {
            try stderr.print("error[ZNTL_SOURCE_READ_FAILED]: source path must stay within the project root: {f}\n", .{shownName(rel)});
            return 2;
        }
    }

    // Resolve opt-in diff-scoping (--changed-only/--diff/--scope-files) into the
    // project-relative set the deterministic core filters candidates by. Git lives
    // here in the adapter, never in the core (I-022); no scope flag leaves the run
    // unscoped (today's behavior, byte-for-byte).
    if (try resolveScopeFiles(gpa, io, root_dir, &options, discovered, stderr)) |code| return code;

    // A sibling that is not there makes every workspace link dangle and every
    // mutant fail to build, which the gate reads as nothing decided; refuse first.
    var sibling_probe: SiblingFsProbe = .{ .io = io, .root_dir = root_dir };
    const probe: zentinel.check_command.SiblingProbe = .{ .ctx = &sibling_probe, .existsFn = SiblingFsProbe.exists };
    if (try zentinel.check_command.missingSibling(gpa, cfg, probe, origin)) |failure| {
        try stderr.print("error[{s}]: {s}\n", .{ failure.code, failure.message });
        return failure.exit_code;
    }

    // Build the minimal command environment once; every test command this run
    // spawns is restricted to it (docs/SANDBOX_SECURITY.md).
    var minimal_env = try zentinel.runner.minimalEnvironWith(gpa, parent_env, cfg.test_env_passthrough);
    defer minimal_env.deinit();
    // `run.duration_ms` is measured from here -- the instant `started_at` is
    // taken -- until the run has produced its report data.
    const run_start_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
    var obs = try buildObservation(gpa, io, cfg_bytes, zig_label, "<project>");
    obs.environment_hash = try zentinel.cache.environmentHash(gpa, &minimal_env);

    // The parallel mutant phase (worker_pool.run with --jobs > 1) has worker
    // threads allocate concurrently through rt.gpa (sandbox.apply, mutant_runner).
    // `gpa` here is the process arena, which is NOT thread-safe, so route rt.gpa
    // through a mutex-guarded wrapper. Serial phases (baseline, reverification,
    // report building) keep using the wrapped allocator too -- the lock is
    // uncontended off the parallel phase. A test command's captured output does
    // not go through it: the arena never frees, so the capture lives in
    // `output_allocator` until the command is classified (`releaseOutput`).
    var locked_gpa = zentinel.worker_pool.LockedAllocator{ .child = gpa };
    var rt = RunCtx{
        .gpa = locked_gpa.allocator(),
        .io = io,
        .root_dir = root_dir,
        .root_label = "<project>",
        .run_id = obs.run_id,
        .timeout = timeoutFromMs(cfg.test_timeout_ms),
        .siblings = cfg.workspace_siblings,
        .env = &minimal_env,
        .cleanup_failures = std.atomic.Value(u32).init(0),
    };
    // This run's workspace container, created and locked before any workspace
    // exists and held until the end of the run: a concurrent run's sweep sees
    // the lock and leaves every workspace in it alone. Without it no workspace
    // can be made, so a failure stops the run (docs/FAILURE_MODES.md F-010).
    var container = zentinel.worker_pool.RunContainer.acquire(io, gpa, root_dir, workspaces_parent, rt.run_id) catch |err| {
        // Workspaces are never created through a symlink that leaves the project
        // (an untrusted checkout must not direct writes elsewhere), and for the
        // same reason nothing is cleaned up through one. Name that cause: the
        // bare error says only that creation failed.
        if (zentinel.config.pathEscapesRoot(io, root_dir, workspaces_parent)) {
            try stderr.print("error[ZNTL_SANDBOX_CREATE_FAILED]: could not create the unmutated workspace copy of the project: {s} leaves the project root through a symlink\n", .{workspaces_parent});
            return 4;
        }
        try stderr.print("error[ZNTL_SANDBOX_CREATE_FAILED]: could not create the workspace container {s} ({s})\n", .{ workspaces_parent, @errorName(err) });
        return 4;
    };
    // Released on every path out of this function; the success path below
    // releases it itself, with accounting.
    var container_live = true;
    defer if (container_live) {
        _ = container.release(io, root_dir);
    };
    // Best-effort sweep of `run_*` containers abandoned by interrupted runs
    // (skips this run's own). Done before the deterministic run creates any
    // workspace, so an aborted run's full-tree copies cannot accumulate under
    // the cache namespace; a live run's container is locked and kept.
    sweepStaleRunWorkspaces(io, gpa, root_dir, rt.run_id);

    // One snapshot of the project, taken now: every workspace of this run (the
    // baseline, each selection preflight, each mutant) is copied from it, the
    // sources are read from it, and the result-cache key is its digest. A file
    // saved while the run is going therefore reaches no workspace and cannot be
    // cached under a key that does not describe it. zentinel's own outputs are
    // left out of both copy and key (docs/PERFORMANCE_STRATEGY.md).
    const output_dirs = [_][]const u8{ cfg.cache_directory, cfg.report_output_dir };
    var output_file_buf: [1][]const u8 = undefined;
    var output_files: []const []const u8 = &.{};
    if (options.output) |out| {
        output_file_buf[0] = try zentinel.project_model.canonicalRelativePath(gpa, out);
        output_files = output_file_buf[0..1];
    }
    const want_digest = !options.no_cache and cfg.cache_enabled;
    var copy_skips: zentinel.worker_pool.CopySkips = .{};
    var snapshot_failure: zentinel.worker_pool.CopyFailure = .{};
    var unreadable: zentinel.worker_pool.CopySkips = .{};
    const snapshot = zentinel.worker_pool.createSnapshot(io, gpa, root_dir, rt.run_id, cfg.workspace_siblings, .{
        .output_dirs = &output_dirs,
        .output_files = output_files,
        .required = discovered,
        .digest = want_digest,
        .skips = &copy_skips,
        .unreadable = &unreadable,
        .failure = &snapshot_failure,
    }) catch |err| {
        const at = snapshot_failure.path();
        if (at.len != 0 and holdsPath(discovered, at)) {
            try stderr.print("error[ZNTL_SOURCE_READ_FAILED]: could not read {f}: {s}\n", .{ shownName(at), @errorName(snapshot_failure.cause) });
            return 2;
        }
        if (at.len != 0) {
            try stderr.print("error[ZNTL_SANDBOX_CREATE_FAILED]: could not copy the project for this run: {f}: {s}\n", .{ shownName(at), @errorName(snapshot_failure.cause) });
        } else {
            try stderr.print("error[ZNTL_SANDBOX_CREATE_FAILED]: could not copy the project for this run ({s})\n", .{@errorName(err)});
        }
        return 4;
    };
    rt.snapshot_dir = snapshot.dir;
    // Left out of every workspace: a test that needs one fails the baseline,
    // whose note then lists it again (docs/SANDBOX_SECURITY.md).
    for (unreadable.sorted()) |entry| {
        try stderr.print("warning: {f} is not readable; it is left out of every workspace copy\n", .{shownName(entry.path)});
    }
    if (unreadable.total > unreadable.entries.items.len) {
        try stderr.print("warning: ... and {d} more unreadable project entries are left out\n", .{unreadable.total - unreadable.entries.items.len});
    }
    // Closed before the container is removed (the success path closes it itself).
    var snapshot_open = true;
    defer if (snapshot_open) snapshot.dir.close(io);

    var files: std.ArrayList(zentinel.run_command.FileSource) = .empty;
    for (discovered) |rel| {
        const bytes = (try readSourceFile(gpa, io, snapshot.dir, rel, stderr)) orelse return 2;
        try files.append(gpa, .{ .path = rel, .source = bytes });
    }

    // The result-cache key must cover everything a mutant's workspace can observe,
    // not only the mutated sources: tests, build.zig, helpers and sibling trees.
    // If any input cannot be read, the run gets no result cache at all (neither
    // reuse nor persistence) rather than a key that might miss a change.
    // Siblings are linked, not copied: workspaces read them live, so their
    // digest is taken now and checked again when the run ends.
    var siblings_at_start: ?[32]u8 = null;
    if (want_digest) {
        var siblings_failure: zentinel.worker_pool.CopyFailure = .{};
        if (zentinel.worker_pool.siblingsDigest(io, gpa, root_dir, cfg.workspace_siblings, &siblings_failure)) |digest| {
            siblings_at_start = digest;
            obs.workspace_inputs_hash = try workspaceInputsHash(gpa, snapshot.digest, digest);
        } else |err| {
            options.no_cache = true;
            const at = siblings_failure.path();
            if (!options.quiet) stderr.print("note: result cache disabled for this run: could not hash the workspace inputs: {s}: {s}\n", .{ if (at.len != 0) at else "project.workspace_siblings", @errorName(if (at.len != 0) siblings_failure.cause else err) }) catch {};
        }
    }
    const baseline_executor = zentinel.runner.Executor{ .ctx = &rt, .runFn = baselineRunFn, .releaseFn = releaseOutput };
    options.preflight_workspaces = .{ .ctx = &rt, .openFn = openPreflightWorkspace, .closeFn = closePreflightWorkspace };
    const mutant_executor = zentinel.run_command.MutantRunner{ .ctx = &rt, .runFn = mutantRunFn, .runSpecsFn = mutantRunSpecsFn, .runModesFn = mutantRunModesFn };

    // Per-mutant progress on stderr as results complete; `--quiet` suppresses
    // it. The sink outlives the run call and is shared by all worker threads.
    var progress_sink = ProgressSink{ .stderr = stderr };
    if (!options.quiet) {
        options.progress = .{ .ctx = &progress_sink, .notifyFn = ProgressSink.notify };
    }

    // Cross-run result reuse (M1): wire a disk-backed, content-addressed result
    // store so a mutant whose every soundness input is unchanged is served from a
    // prior run's terminal verdict instead of recompiling+retesting. Active only
    // when the cache is enabled and --no-cache was not passed; the deterministic
    // core additionally restricts reuse to single-mode runs and terminal
    // post-reverify verdicts (src/run_command.zig). `result_store` must outlive the
    // run call, so it lives in this scope.
    var cache_active = cfg.cache_enabled and !options.no_cache;
    var result_store: zentinel.result_store.DiskResultStore = undefined;
    var results_dir_path: []const u8 = "";
    if (cache_active) {
        results_dir_path = try gpa.print("{s}/results", .{cfg.cache_directory});
        // Symlink-safe containment: config validation already rejects `..` and
        // absolute cache directories, but an in-tree component that is a symlink
        // could still lead outside the project, and the store both writes and
        // prunes (deletes) entries there. Such a directory gets no result store;
        // the run itself proceeds, as the cache is best-effort.
        if (zentinel.config.pathEscapesRoot(io, root_dir, results_dir_path)) {
            cache_active = false;
            // Reported as disabled (diagnostics.cache.mode), not read_write.
            options.no_cache = true;
            if (!options.quiet) stderr.print("note: result cache disabled: cache.directory {s} leaves the project root through a symlink\n", .{cfg.cache_directory}) catch {};
        } else {
            // With workspace siblings, results are held back until the end of
            // the run confirms the siblings did not change meanwhile.
            result_store = .{ .io = io, .root_dir = root_dir, .dir_path = results_dir_path, .gpa = gpa, .defer_writes = cfg.workspace_siblings.len > 0 };
            options.result_cache = result_store.store();
        }
    }

    // The unmutated workspace the baseline runs in. Without it nothing can be
    // judged, so a failure here stops the run (docs/FAILURE_MODES.md F-010).
    const baseline_ws = setupBaselineWorkspace(&rt) catch |err| {
        try stderr.print("error[ZNTL_SANDBOX_CREATE_FAILED]: could not create the unmutated workspace copy of the project ({s})\n", .{@errorName(err)});
        return 4;
    };
    rt.baseline_dir = baseline_ws.dir;
    // Released on every path out of this function: the handle first, then the
    // run container (the success path below does both itself, with accounting).
    var baseline_dir_open = true;
    defer if (baseline_dir_open) baseline_ws.dir.close(io);

    var outcome = zentinel.run_command.run(gpa, cfg, files.items, options, baseline_executor, mutant_executor, obs) catch |err| switch (err) {
        error.OutputOutsideRoot => {
            try stderr.writeAll("error: --output must stay within the project root\n");
            return 2;
        },
        error.BackendParseError => {
            try reportBackendParseError(gpa, files.items, stderr);
            return 2;
        },
        error.InvalidCandidate => {
            try stderr.writeAll("error[ZNTL_INTERNAL_INVARIANT]: AST backend emitted an invalid mutation candidate\n");
            return 4;
        },
        error.InvalidCommand => {
            // Unreachable in practice: every command was parsed up front.
            try printConfigValueError(stderr, .invalid_command, "test", "commands", "configured test command cannot be parsed", .{});
            return 2;
        },
        error.SourceFileMissing => {
            try stderr.writeAll("error[ZNTL_INTERNAL_INVARIANT]: generated mutant references a missing source file\n");
            return 4;
        },
        error.UnknownMutant => {
            const id = options.mutant_filter.?;
            var escaped: std.ArrayList(u8) = .empty;
            try appendEscaped(gpa, &escaped, id);
            try stderr.print("error[ZNTL_CLI_INVALID_OPTION]: --mutant {s} names no mutant of this run; `zentinel list-mutants` prints the mutant IDs\n", .{escaped.items});
            if (id.len != 0 and std.mem.indexOfNone(u8, id, "0123456789") == null) {
                try stderr.writeAll("note: --mutant takes a mutant ID (`m_...`), not the number a report shows before it\n");
            }
            return 2;
        },
        error.OutOfMemory => return err,
    };
    // Observation metadata, like the per-command durations: real in the report,
    // normalized before any comparison (docs/REPORT_FORMAT.md).
    outcome.report.run.duration_ms = elapsedMs(io, run_start_ms);

    // Workspaces read the siblings live, through their links. The results of
    // this run are stored only if the siblings are still what the key
    // describes; otherwise some verdicts may come from different content.
    if (cache_active and result_store.defer_writes) {
        var unchanged = false;
        if (siblings_at_start) |before| {
            if (zentinel.worker_pool.siblingsDigest(io, gpa, root_dir, cfg.workspace_siblings, null)) |after| {
                unchanged = std.mem.eql(u8, &before, &after);
            } else |_| {}
        }
        if (unchanged) {
            result_store.commit();
        } else {
            result_store.discard();
            if (!options.quiet) stderr.writeAll("note: a project.workspace_siblings entry changed during the run; its results were not stored in the result cache\n") catch {};
        }
    }

    // The baseline stops at its first failing command, and no command ran before
    // it failed to start, so a recorded spawn failure is that command's.
    const baseline_not_started = outcome.report.run.status == .baseline_failed and rt.spawn_failure_claimed.load(.acquire);
    if (baseline_not_started) {
        const executed = outcome.report.baseline.commands;
        const original = if (executed.len != 0) executed[executed.len - 1].command.original else "";
        const failure = &rt.spawn_failure;
        try stderr.print("error[ZNTL_RUNNER_COMMAND_FAILED]: baseline command `{s}` could not be run: `{s}`: {s}\n", .{ original, failure.program(), failure.err_name });
        if (std.mem.eql(u8, failure.err_name, "FileNotFound")) {
            try stderr.print("note: `{s}` was not found; check that it is installed and on PATH, or that the path is right relative to the project root\n", .{failure.program()});
        }
    } else if (outcome.report.run.status == .baseline_failed and !options.quiet) {
        const executed = outcome.report.baseline.commands;
        if (executed.len != 0) explainWorkspaceOnlyFailure(&rt, executed[executed.len - 1], &copy_skips, stderr) catch {};
    }

    // Remove the per-run workspace container (.zig-cache/zentinel/workspaces/
    // {run_id}) and release its lock. mutantRunSpecsFn deletes each
    // content-addressed per-mutant leaf; the container also holds the unmutated
    // baseline workspace. Best-effort and counted like the per-mutant cleanup so
    // a failure surfaces in the warning below.
    {
        baseline_ws.dir.close(io);
        baseline_dir_open = false;
        snapshot.dir.close(io);
        snapshot_open = false;
        container_live = false;
        if (!container.release(rt.io, rt.root_dir)) {
            _ = rt.cleanup_failures.fetchAdd(1, .monotonic);
        }
    }

    try zentinel.emitCleanupWarningIfNeeded(rt.cleanup_failures.load(.monotonic), stderr);

    // Discoverability hint (advisory, stderr-only): a large mutant set ran
    // serially because the effective worker count resolved to 1. `run.jobs`
    // stays 1 by default; this only nudges toward --jobs. Suppressed under
    // --quiet, and never affects stdout, the report, or the exit code.
    if (!options.quiet) {
        const total = outcome.report.summary.total;
        const requested: usize = options.jobs orelse @intCast(@max(@as(i64, 1), cfg.run_jobs));
        const count: usize = std.math.cast(usize, total) orelse std.math.maxInt(usize);
        if (total > jobs_hint_threshold and zentinel.worker_pool.effectiveJobs(requested, count) == 1) {
            stderr.print("note: ran {d} mutants on a single worker; pass --jobs <n> to run them in parallel\n", .{total}) catch {};
            stderr.flush() catch {};
        }
    }

    // Write the JSON report to the resolved output path (under the project root).
    const json = try zentinel.report.toJson(gpa, outcome.report);
    const out_path = options.output orelse try gpa.print("{s}/report.json", .{cfg.report_output_dir});
    // Symlink-safe containment (F-3): the string-level --output check
    // (run_command.run -> OutputOutsideRoot) already rejected absolute and `..`
    // paths, but `writeFile` follows symlinks in the sub-path, so an in-tree
    // symlink that leaves the project tree could redirect the report outside the
    // root. Refuse a symlinked output component before creating any directory or
    // writing, so an untrusted checkout cannot escape the analyzed project.
    // Checked before the baseline too; this repeat catches a symlink planted
    // while the mutants ran, and names whichever setting chose the path.
    if (zentinel.config.pathEscapesRoot(io, root_dir, out_path)) {
        if (options.output != null) {
            try stderr.writeAll("error[ZNTL_CLI_INVALID_OPTION]: --output must stay within the project root\n");
        } else {
            _ = try outputDirProblem(stderr, out_path, .escapes);
        }
        return 2;
    }
    if (std.Io.Dir.path.dirname(out_path)) |parent| {
        root_dir.createDirPath(io, parent) catch {};
    }
    writeFileAtomic(gpa, io, root_dir, out_path, json) catch |err| {
        try stderr.print("error: could not write report to {s}: {s}\n", .{ out_path, @errorName(err) });
        return 2;
    };
    // `report.formats`: every listed format is emitted as an artifact in
    // `report.output_dir` (docs/CONFIG_SPEC.md, Report Section).
    if (try writeFormatArtifacts(gpa, io, root_dir, cfg, outcome.report, options.fail_on_survivors, stderr)) |code| return code;

    // Emit deterministic cache metadata alongside the report (best-effort). The
    // cache write shares the symlink containment guard; an escape is skipped
    // rather than fatal because the cache is best-effort.
    const cache_json = try zentinel.cache.toJson(gpa, outcome.cache);
    // The cache artifact goes under the configured cache.directory, not the
    // report output dir; the symlink-containment guard and parent-dir creation
    // below keep the write safe and best-effort.
    const cache_path = try gpa.print("{s}/cache.json", .{cfg.cache_directory});
    if (!zentinel.config.pathEscapesRoot(io, root_dir, cache_path)) {
        if (std.Io.Dir.path.dirname(cache_path)) |parent| root_dir.createDirPath(io, parent) catch {};
        writeFileAtomic(gpa, io, root_dir, cache_path, cache_json) catch {};
    }

    // Bound the disk result store (best-effort LRU): every entry this run read
    // or wrote is kept, and of the others the most recently used up to the cap.
    // Runs once, after this run persisted its own entries.
    if (cache_active) result_store.prune(gpa, zentinel.result_store.max_entries);

    // The canonical JSON report is always written to the output path; --report
    // selects only the stdout rendering, so the canonical report data is the same
    // regardless of format. --verbose/--quiet affect only the text rendering.
    const verbosity: zentinel.report_text.Verbosity =
        if (options.quiet) .quiet else if (options.verbose) .verbose else .normal;
    const rendered = switch (options.report_format) {
        .text => try zentinel.report_text.render(gpa, outcome.report, verbosity),
        .json => json,
        .jsonl => try zentinel.report_jsonl.render(gpa, outcome.report),
        .junit => try zentinel.report_junit.render(gpa, outcome.report, options.fail_on_survivors),
    };
    try stdout.writeAll(rendered);
    // Canonical JSON has no trailing newline; the other renderers already end in one.
    if (options.report_format == .json) try stdout.writeAll("\n");
    // An `invalid` mutant is zentinel's own failure and exits 4 (CLI_SPEC "Exit
    // Codes"). Say so on stderr -- also under --quiet, which must not hide
    // errors -- because nothing else explains a non-zero exit after a report
    // that lists kills and survivors.
    if (outcome.report.summary.invalid > 0) {
        try stderr.print("error: {d} of {d} mutants could not be generated or applied (status `invalid`); see each one's `failure_summary` in {s}\n", .{
            outcome.report.summary.invalid, outcome.report.summary.total, out_path,
        });
        try stderr.flush();
    }
    return outcome.exit_code;
}

/// Emit the `report.formats` artifacts: for each listed format one file in
/// `report.output_dir` (`report.txt`, `report.jsonl`, `report.junit.xml`). The
/// canonical `report.json` is written by the caller whether or not `json` is
/// listed, because `--input-report` consumers and `--output` depend on it.
/// These files are independent of `--report`, which selects only the stdout
/// rendering. Each path gets the same symlink-containment guard as the JSON
/// report. Returns the exit code to stop with after printing a diagnostic, or
/// null when every artifact was written.
fn writeFormatArtifacts(
    gpa: std.mem.Allocator,
    io: std.Io,
    root_dir: std.Io.Dir,
    cfg: zentinel.config.Config,
    rep: zentinel.report.Report,
    fail_on_survivors: bool,
    stderr: *std.Io.Writer,
) !?u8 {
    for (cfg.report_formats) |format| {
        const kind = zentinel.config.reportArtifact(format) orelse continue;
        const rendered: []const u8 = switch (kind) {
            .json => continue, // the canonical report, written by the caller
            .text => try zentinel.report_text.render(gpa, rep, .normal),
            .jsonl => try zentinel.report_jsonl.render(gpa, rep),
            .junit => try zentinel.report_junit.render(gpa, rep, fail_on_survivors),
        };
        const path = try gpa.print("{s}/{s}", .{ cfg.report_output_dir, kind.fileName() });
        if (zentinel.config.pathEscapesRoot(io, root_dir, path)) return try outputDirProblem(stderr, path, .escapes);
        root_dir.createDirPath(io, cfg.report_output_dir) catch {};
        writeFileAtomic(gpa, io, root_dir, path, rendered) catch |err| {
            try stderr.print("error: could not write report artifact {s}: {s}\n", .{ path, @errorName(err) });
            return 2;
        };
    }
    return null;
}

/// Replace the file at `path` (relative to `root_dir`) with `data` atomically,
/// as `DiskResultStore.put` does: the bytes go to a new temporary file beside
/// it (`<path>.<random hex>.tmp`, created exclusively, so nothing existing is
/// written through), which is then renamed over the target. A write that fails
/// part-way -- a full disk, a file size limit -- removes the temporary file and
/// leaves the previous file whole, and a reader never sees a partial file.
fn writeFileAtomic(gpa: std.mem.Allocator, io: std.Io, root_dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const tmp = try gpa.print("{s}.{x:0>16}.tmp", .{ path, std.mem.readInt(u64, &nonce, .little) });
    root_dir.writeFile(io, .{ .sub_path = tmp, .data = data, .flags = .{ .exclusive = true } }) catch |err| {
        // A name that already existed is not ours to delete.
        if (err != error.PathAlreadyExists) root_dir.deleteFile(io, tmp) catch {};
        return err;
    };
    root_dir.rename(tmp, root_dir, path, io) catch |err| {
        root_dir.deleteFile(io, tmp) catch {};
        return err;
    };
}

/// Why a report destination can never be written.
const DestinationProblem = union(enum) {
    /// The path leaves the project root, lexically or through a symlink.
    escapes,
    /// This existing prefix of the path (or, for a directory destination, the
    /// path itself) is not a directory.
    not_directory: []const u8,
    /// A file destination that is an existing directory.
    is_directory,
    /// A file destination that ends in a path separator.
    trailing_separator,
};

/// A static check of one report destination: no-follow stats only, nothing is
/// created or written, so `check` can share it and stays read-only. A prefix
/// that does not exist yet is fine (the write creates it); a stat error other
/// than not-found is left for the write to report.
fn destinationProblem(io: std.Io, root_dir: std.Io.Dir, path: []const u8, kind: enum { file, dir }) ?DestinationProblem {
    if (zentinel.config.pathEscapesRoot(io, root_dir, path)) return .escapes;
    // A backslash separates components only where it is the platform separator.
    const separators = if (std.Io.Dir.path.sep == '\\') "/\\" else "/";
    if (kind == .file and path.len > 0 and std.mem.findScalar(u8, separators, path[path.len - 1]) != null) return .trailing_separator;
    var start: usize = 0;
    while (start < path.len) {
        const end = std.mem.findAnyPos(u8, path, start, separators) orelse path.len;
        defer start = end + 1;
        if (end == start) continue;
        const prefix = path[0..end];
        // pathEscapesRoot refused every symlinked component, so no-follow
        // stats see what the write would traverse.
        const st = root_dir.statFile(io, prefix, .{ .follow_symlinks = false }) catch return null;
        if (end < path.len or kind == .dir) {
            if (st.kind != .directory) return .{ .not_directory = prefix };
        } else if (st.kind == .directory) {
            return .is_directory;
        }
    }
    return null;
}

/// Two spellings of one report path name the same file: compared after
/// canonicalisation, and without regard to case where the usual filesystem
/// ignores it.
fn samePath(a: []const u8, b: []const u8) bool {
    return switch (builtin.os.tag) {
        .windows, .macos, .ios => std.ascii.eqlIgnoreCase(a, b),
        else => std.mem.eql(u8, a, b),
    };
}

/// Check `report.output_dir` and every report file a run writes into it (the
/// canonical `report.json` when `with_canonical_json`, and each non-JSON
/// `report.formats` artifact). Prints a `ZNTL_CONFIG_INVALID_VALUE` diagnostic
/// naming `report.output_dir` and returns the exit code when one can never be
/// written, else null. `run` calls this before the baseline and `check` calls
/// it too, so a destination that would fail is refused before any mutant runs.
fn refuseUnusableOutputDir(
    gpa: std.mem.Allocator,
    io: std.Io,
    root_dir: std.Io.Dir,
    cfg: zentinel.config.Config,
    with_canonical_json: bool,
    stderr: *std.Io.Writer,
) !?u8 {
    const dir = cfg.report_output_dir;
    if (destinationProblem(io, root_dir, dir, .dir)) |problem| return try outputDirProblem(stderr, dir, problem);
    for (cfg.report_formats) |format| {
        const kind = zentinel.config.reportArtifact(format) orelse continue;
        if (kind == .json) continue; // the canonical report, checked below
        const path = try gpa.print("{s}/{s}", .{ dir, kind.fileName() });
        if (destinationProblem(io, root_dir, path, .file)) |problem| return try outputDirProblem(stderr, path, problem);
    }
    if (with_canonical_json) {
        const path = try gpa.print("{s}/report.json", .{dir});
        if (destinationProblem(io, root_dir, path, .file)) |problem| return try outputDirProblem(stderr, path, problem);
    }
    return null;
}

fn outputDirProblem(stderr: *std.Io.Writer, path: []const u8, problem: DestinationProblem) !u8 {
    // Located like every other config value error: `<config>:<line>: ... [report.output_dir]`.
    switch (problem) {
        .escapes => try printConfigValueError(stderr, .invalid_value, "report", "output_dir", "report.output_dir must stay within the project root (a path component is a symlink): {s}", .{path}),
        .not_directory => |at| if (std.mem.eql(u8, at, path))
            try printConfigValueError(stderr, .invalid_value, "report", "output_dir", "report.output_dir: {s} is not a directory", .{at})
        else
            try printConfigValueError(stderr, .invalid_value, "report", "output_dir", "report.output_dir: {s} is not a directory, so {s} cannot be created", .{ at, path }),
        .is_directory, .trailing_separator => try printConfigValueError(stderr, .invalid_value, "report", "output_dir", "report.output_dir: {s} is a directory; the run writes a report file there", .{path}),
    }
    return 2;
}

/// Refuse, before the baseline, every report path this run would fail to
/// write after running every mutant: an unusable `--output`
/// (`ZNTL_CLI_INVALID_OPTION`), an `--output` naming a file the run also
/// writes (a `report.formats` artifact or `cache.json`, which would silently
/// replace the canonical report), and an unusable `report.output_dir` or
/// artifact path (`ZNTL_CONFIG_INVALID_VALUE`). `report.output_dir` is checked
/// only when the run writes into it.
fn refuseUnusableReportPaths(
    gpa: std.mem.Allocator,
    io: std.Io,
    root_dir: std.Io.Dir,
    cfg: zentinel.config.Config,
    output: ?[]const u8,
    stderr: *std.Io.Writer,
) !?u8 {
    const out = output orelse return refuseUnusableOutputDir(gpa, io, root_dir, cfg, true, stderr);
    if (out.len == 0) {
        try stderr.writeAll("error[ZNTL_CLI_INVALID_OPTION]: --output: must not be empty\n");
        return 2;
    }
    if (destinationProblem(io, root_dir, out, .file)) |problem| {
        switch (problem) {
            .escapes => try stderr.writeAll("error[ZNTL_CLI_INVALID_OPTION]: --output must stay within the project root\n"),
            .is_directory => try stderr.print("error[ZNTL_CLI_INVALID_OPTION]: --output: {s} is a directory; name the report file\n", .{out}),
            .trailing_separator => try stderr.print("error[ZNTL_CLI_INVALID_OPTION]: --output: {s} ends in a path separator; name the report file\n", .{out}),
            .not_directory => |at| try stderr.print("error[ZNTL_CLI_INVALID_OPTION]: --output: {s} is not a directory, so {s} cannot be created\n", .{ at, out }),
        }
        return 2;
    }
    const canonical = try zentinel.project_model.canonicalRelativePath(gpa, out);
    var writes_output_dir = false;
    for (cfg.report_formats) |format| {
        const kind = zentinel.config.reportArtifact(format) orelse continue;
        if (kind == .json) continue; // with --output, report.json is not written
        writes_output_dir = true;
        const artifact = try gpa.print("{s}/{s}", .{ cfg.report_output_dir, kind.fileName() });
        if (samePath(canonical, artifact)) {
            try stderr.print("error[ZNTL_CLI_INVALID_OPTION]: --output: {s} is {s}, the \"{s}\" artifact of report.formats; name another file\n", .{ out, artifact, format });
            return 2;
        }
    }
    const cache_json = try gpa.print("{s}/cache.json", .{cfg.cache_directory});
    if (samePath(canonical, cache_json)) {
        try stderr.print("error[ZNTL_CLI_INVALID_OPTION]: --output: {s} is {s}, the run's cache metadata; name another file\n", .{ out, cache_json });
        return 2;
    }
    if (writes_output_dir) return refuseUnusableOutputDir(gpa, io, root_dir, cfg, false, stderr);
    return null;
}

// --- `zentinel list-mutants` (Phase 1) -------------------------------------

/// `zentinel list-mutants`: load config, discover eligible files from config
/// globs, generate the stable AST candidate set, and render a deterministic
/// text or JSON listing. No baseline, no executor, no workspace: listing never
/// patches a file or runs a test command.
fn runListMutants(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    inv: zentinel.RunInvocation,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    parent_env: *const std.process.Environ.Map,
) !u8 {
    var problem: zentinel.list_mutants_command.ParseProblem = .{};
    const options = zentinel.list_mutants_command.parseArgsReporting(inv.args, &problem) catch |err| {
        const detail = switch (err) {
            error.MissingValue => {
                try printUsageError(stderr, .{ .detail = problem.missing_value_for orelse "", .reason = zentinel.missing_value_reason });
                return 2;
            },
            error.UnknownOption => {
                try stderr.print("error[ZNTL_CLI_INVALID_OPTION]: unknown list-mutants option: {s}\n", .{problem.unknown_option orelse ""});
                return 2;
            },
            error.UnknownOperator => "--operator is not a known operator name; see docs/MUTATOR_SPEC.md for the operator list",
            error.PreviewOperator => "--operator names a preview operator that is not emitted yet; see docs/MUTATOR_SPEC.md for the stable operators",
            error.DuplicateOption => "a value-taking option was given more than once; specify each of --config/--root/--operator/--format/--backend at most once",
            error.InvalidFormat => "--format must be 'text' or 'json'",
            error.InvalidBackend => "--backend must be 'ast' or 'zir'",
        };
        try stderr.print("error[ZNTL_CLI_INVALID_OPTION]: {s}\n", .{detail});
        return 2;
    };

    // `--config`/`--root` may follow the subcommand (docs/CLI_SPEC.md); giving one
    // on both sides of `list-mutants` is a duplicate.
    const globals = switch (zentinel.mergeLocalGlobals(inv.globals, options.local_config, options.local_root)) {
        .globals => |g| g,
        .usage_error => |usage| {
            try printUsageError(stderr, usage);
            return 2;
        },
    };

    const loaded = (try loadProjectConfig(gpa, io, dir, globals, stderr)) orelse return 2;
    const cfg = loaded.cfg;

    // A known operator the config does not enable can match no candidate; that
    // is a mistake in the invocation, not a clean listing of 0 mutants.
    if (options.operator_filter) |operator| {
        if (!zentinel.config.operatorEnabled(cfg, operator)) {
            try stderr.print("error[ZNTL_CLI_INVALID_OPTION]: --operator {s} is not enabled in [mutators] enabled ({s})\n", .{ operator, loaded.path });
            return 2;
        }
    }

    // `--backend` wins; without it the configured `backend.default` selects the
    // listing backend (config validation already required `backend.experimental`
    // to list a non-stable default).
    const use_zir = if (options.backend) |selected| selected == .zir else std.mem.eql(u8, cfg.backend_default, "zir");

    var roots = (try openEffectiveProjectRoot(io, dir, globals.root, cfg.project_root, stderr)) orelse return 2;
    defer roots.close(io);
    const root_dir = roots.dir();

    const discovered = (try discoverSources(gpa, io, root_dir, cfg, stderr)) orelse return 2;
    var files: std.ArrayList(zentinel.list_mutants_command.FileSource) = .empty;
    for (discovered) |rel| {
        if (zentinel.config.pathEscapesRoot(io, root_dir, rel)) {
            try stderr.print("error[ZNTL_SOURCE_READ_FAILED]: source path must stay within the project root: {f}\n", .{shownName(rel)});
            return 2;
        }
        const bytes = (try readSourceFile(gpa, io, root_dir, rel, stderr)) orelse return 2;
        try files.append(gpa, .{ .path = rel, .source = bytes });
    }

    const candidates = zentinel.list_mutants_command.generate(gpa, cfg, files.items, options.operator_filter) catch |err| switch (err) {
        error.BackendParseError => {
            try reportBackendParseError(gpa, files.items, stderr);
            return 2;
        },
        error.InvalidCandidate => {
            try stderr.writeAll("error[ZNTL_INTERNAL_INVARIANT]: AST backend emitted an invalid mutation candidate\n");
            return 4;
        },
        error.OutOfMemory => return err,
    };

    // Experimental backend (zir). The stable AST default is unchanged; the ZIR
    // listing is opt-in and emits out-of-report diagnostics for operators with
    // no exact source mapping.
    if (use_zir) {
        // Real ZIR lowering: each source file is lowered to ZIR and its
        // binary-operator mutation sites recognized from the instructions; other
        // operators become out-of-report diagnostics. The stable AST default and the
        // `run` path are unaffected. This is the one listing path that consults
        // the external `zig`: the source mapping is coupled to the pinned
        // toolchain, so it declines on any other (docs/ZIR_BACKEND.md).
        const backend = "zir";
        const zig_disc = discoverZig(gpa, io, root_dir, parent_env);
        const listing = zentinel.zir_backend.listFromTreesWith(gpa, cfg, zig_disc, files.items, candidates, backend, .{
            .cli_opt_in = options.backend != null,
            .operator_filter = options.operator_filter,
        }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.ExperimentalBackendNotEnabled => {
                try stderr.print("error[ZNTL_CONFIG_EXPERIMENTAL_BACKEND]: backend '{s}' requires explicit opt-in via [backend] experimental\n", .{backend});
                return 2;
            },
            error.BackendNotImplemented => {
                try stderr.print("error[ZNTL_CLI_INVALID_OPTION]: backend '{s}' is not implemented yet\n", .{backend});
                return 2;
            },
            error.BackendParseError => {
                try reportBackendParseError(gpa, files.items, stderr);
                return 2;
            },
            error.UnsupportedZigVersion => {
                // The ZIR path's src_node decoding is version-coupled (zir_backend.backend_version); a
                // different toolchain would silently mis-resolve, so it declines.
                switch (zig_disc) {
                    .version => |detected| try stderr.print("error[{s}]: the zir backend requires Zig {s}; detected {s} (the ZIR backend's source mapping is version-coupled)\n", .{ zentinel.zig_version.Code.unsupported.token(), zentinel.zig_version.supported_version, try zentinel.zig_version.displayLine(gpa, detected) }),
                    .not_found => try stderr.print("error[{s}]: the zir backend requires Zig {s} on PATH to confirm the toolchain its source mapping is coupled to; none was found (the stable ast backend needs no zig)\n", .{ zentinel.zig_version.Code.not_found.token(), zentinel.zig_version.supported_version }),
                    .failed => try stderr.print("error[{s}]: the zir backend requires Zig {s} on PATH to confirm the toolchain its source mapping is coupled to; {s} (the stable ast backend needs no zig)\n", .{ zentinel.zig_version.Code.not_found.token(), zentinel.zig_version.supported_version, try zentinel.zig_version.describe(gpa, zig_disc) }),
                }
                return 2;
            },
        };
        const rendered = switch (options.format) {
            .text => try zentinel.list_mutants_command.renderText(gpa, listing.candidates),
            .json => try zentinel.list_mutants_command.renderJson(gpa, listing.candidates),
        };
        try stdout.writeAll(rendered);
        if (options.format == .json) try stdout.writeAll("\n");
        // Out-of-report backend diagnostics: stderr only, never report fields.
        for (listing.diagnostics) |d| {
            try stderr.writeAll(try zentinel.zir_backend.renderDiagnosticNote(gpa, d));
        }
        return 0;
    }

    const rendered = switch (options.format) {
        .text => try zentinel.list_mutants_command.renderText(gpa, candidates),
        .json => try zentinel.list_mutants_command.renderJson(gpa, candidates),
    };
    try stdout.writeAll(rendered);
    if (options.format == .json) try stdout.writeAll("\n");
    return 0;
}

// --- `zentinel doctest` (Phase 1, normal doctests) -------------------------

const DoctestCtx = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    root_dir: std.Io.Dir,
    timeout: std.Io.Timeout,
    env: *const std.process.Environ.Map,
    /// Absolute path of the running zentinel binary. A CLI doctest executes
    /// THIS binary, not whatever `zentinel` resolves to on PATH, so the docs
    /// are checked against the build under test.
    self_exe: []const u8,
};

/// A doctest command that could not be started: its workspace could not be
/// entered, or the program could not be spawned. Nothing ran, so the runner
/// reports the case (or the documentation mutant) as `invalid` rather than
/// treating a crash it never saw as evidence.
fn doctestNotRun(err_name: []const u8, duration_ms: u64) zentinel.runner.RawOutcome {
    return .{ .exit_code = null, .timed_out = false, .crashed = false, .spawn_error = err_name, .duration_ms = duration_ms, .stdout = "", .stderr = "" };
}

/// Execute one doctest command (`zig ...`, or `zentinel ...` already validated
/// by the runner) via direct argv, no shell, inside the case's generated
/// workspace. The deterministic runner owns the verdict.
fn doctestExecFn(ctx: *anyopaque, inv: zentinel.doctest.runner.Invocation) zentinel.runner.RawOutcome {
    const rt: *DoctestCtx = @ptrCast(@alignCast(ctx));
    if (zentinel.config.pathEscapesRoot(rt.io, rt.root_dir, inv.cwd)) return doctestNotRun("WorkspaceEscapesRoot", 0);
    var cwd_dir = rt.root_dir.openDir(rt.io, inv.cwd, .{}) catch |err| return doctestNotRun(@errorName(err), 0);
    defer cwd_dir.close(rt.io);
    var argv = inv.argv;
    if (argv.len > 0 and std.mem.eql(u8, argv[0], "zentinel")) {
        const own = rt.gpa.dupe([]const u8, argv) catch |err| return doctestNotRun(@errorName(err), 0);
        own[0] = rt.self_exe;
        argv = own;
    }
    const start_ms = std.Io.Timestamp.now(rt.io, .real).toMilliseconds();
    const result = exec.run(rt.gpa, rt.io, .{
        .argv = argv,
        .cwd = .{ .dir = cwd_dir },
        .stdout_limit = run_output_limit,
        .stderr_limit = run_output_limit,
        .timeout = rt.timeout,
        .environ_map = rt.env,
    }) catch |err| return doctestNotRun(@errorName(err), elapsedMs(rt.io, start_ms));
    return rawOutcome(result, elapsedMs(rt.io, start_ms));
}

const DoctestWsCtx = struct { gpa: std.mem.Allocator, io: std.Io, root_dir: std.Io.Dir };

/// Materialize a doctest workspace under the zentinel-controlled cache location.
/// Every planned path is confined under the workspace dir, so repository sources
/// are never written. A CLI example's workspace is a copy of the project tree
/// (the same copy a mutant workspace gets), so the command sees the project but
/// writes only to the copy.
fn doctestWsFn(ctx: *anyopaque, plan: zentinel.doctest.workspace.Plan) zentinel.doctest.workspace.MaterializeError!void {
    const w: *DoctestWsCtx = @ptrCast(@alignCast(ctx));
    if (!zentinel.doctest.workspace.isConfined(plan)) return error.WorkspaceCreateFailed;
    if (zentinel.config.pathEscapesRoot(w.io, w.root_dir, plan.dir)) return error.WorkspaceCreateFailed;
    w.root_dir.createDirPath(w.io, plan.dir) catch return error.WorkspaceCreateFailed;
    if (plan.copy_project) {
        var dst = w.root_dir.openDir(w.io, plan.dir, .{}) catch return error.WorkspaceCreateFailed;
        defer dst.close(w.io);
        zentinel.worker_pool.copyProjectTree(w.io, w.gpa, w.root_dir, dst, zentinel.worker_pool.excludedCopyPath) catch {
            doctestWsReleaseFn(ctx, plan);
            return error.WorkspaceCreateFailed;
        };
    }
    for (plan.files) |f| {
        if (zentinel.config.pathEscapesRoot(w.io, w.root_dir, f.rel_path)) return error.WorkspaceCreateFailed;
        if (std.Io.Dir.path.dirname(f.rel_path)) |parent| {
            w.root_dir.createDirPath(w.io, parent) catch return error.WorkspaceCreateFailed;
        }
        w.root_dir.writeFile(w.io, .{ .sub_path = f.rel_path, .data = f.contents }) catch return error.WorkspaceCreateFailed;
    }
}

/// Reclaim one case's workspace as soon as the case is done with it. The path
/// is re-checked for symlink escape first: `deleteTree` follows a symlinked
/// parent component, so an unguarded delete could remove files outside the
/// project root.
fn doctestWsReleaseFn(ctx: *anyopaque, plan: zentinel.doctest.workspace.Plan) void {
    const w: *DoctestWsCtx = @ptrCast(@alignCast(ctx));
    doctestDeleteGenerated(w.io, w.root_dir, plan.dir);
}

/// The container of one doctest run, `.zig-cache/zentinel/doctest/<run_id>`:
/// everything the run generates lives in it (the Zig compiler also writes a
/// `.zig-cache` inside each workspace). Locked like the container of a `run`, so
/// that a later doctest run can tell an interrupted run's leftovers, which it
/// removes here, from the workspaces of a run in progress, which it keeps.
const DoctestContainer = struct {
    dir: []const u8,
    /// Null when the container could not be created: every workspace in it then
    /// fails too, and each case reports that itself.
    held: ?zentinel.worker_pool.RunContainer,

    fn open(gpa: std.mem.Allocator, io: std.Io, root_dir: std.Io.Dir, run_id: []const u8) !DoctestContainer {
        const parent = zentinel.doctest.workspace.root;
        const held: ?zentinel.worker_pool.RunContainer = zentinel.worker_pool.RunContainer.acquire(io, gpa, root_dir, parent, run_id) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
        zentinel.worker_pool.sweepStaleRunContainers(io, gpa, root_dir, parent, "doctest_run_", run_id);
        return .{ .dir = try zentinel.doctest.workspace.runDir(gpa, run_id), .held = held };
    }

    /// Remove exactly this container, never the shared parent, which a
    /// concurrent run is using. Best-effort: a cleanup failure must not change
    /// the exit code.
    fn close(self: *DoctestContainer, io: std.Io, root_dir: std.Io.Dir) void {
        if (self.held) |*held| {
            _ = held.release(io, root_dir);
        } else {
            doctestDeleteGenerated(io, root_dir, self.dir);
        }
    }
};

/// Best-effort removal of a directory a doctest run generated, refusing any
/// path that leaves the project root lexically or through a symlink.
fn doctestDeleteGenerated(io: std.Io, root_dir: std.Io.Dir, rel: []const u8) void {
    if (zentinel.config.pathEscapesRoot(io, root_dir, rel)) return;
    root_dir.deleteTree(io, rel) catch {};
}

/// Absolute path of `dir`, or "" when it cannot be resolved (output is then
/// simply not project-root-normalized).
fn doctestRootPath(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) []const u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    // Resolve "." relative to the handle (see inferProjectName).
    const len = dir.realPathFile(io, ".", &buf) catch return "";
    return gpa.dupe(u8, buf[0..len]) catch "";
}

/// `zentinel doctest`: read the target doc, execute its normal doctests through
/// real process/workspace adapters, and emit a deterministic text or JSON
/// zentinel.doctest.report.v1 report.
/// Adapter for the advisory AI commands `explain`, `suggest`, and `review-tests`.
/// Parses command-local options, reads normalized config and the
/// selected mutation report read-only, then delegates to the deterministic
/// `ai.command` engine. AI-only failures print their documented `ZNTL_AI_*` code
/// and never touch a report.
fn runAiCommand(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    inv: zentinel.RunInvocation,
    flow: zentinel.ai.command.Flow,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    parent_env: *const std.process.Environ.Map,
) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var mutant_ref: ?[]const u8 = null;
    var ai_opts = zentinel.ai.command.SharedOptions{};
    var i: usize = 0;
    while (i < inv.args.len) : (i += 1) {
        const a = inv.args[i];
        switch (zentinel.ai.command.parseSharedOption(inv.args, &i, &ai_opts)) {
            .consumed => continue,
            .err => |detail| return aiOptionError(stderr, detail),
            .not_shared => {},
        }
        if (std.mem.startsWith(u8, a, "--")) {
            return aiOptionError(stderr, "unknown AI command option");
        } else if (flow != .review_tests and mutant_ref == null) {
            mutant_ref = a;
        } else {
            return aiOptionError(stderr, "unexpected positional argument");
        }
    }
    const provider_override = ai_opts.provider_override;
    const input_report = ai_opts.input_report;
    const format = ai_opts.format;
    if (flow != .review_tests and mutant_ref == null) {
        return aiOptionError(stderr, "missing <mutant-ref>");
    }
    // Read-side path containment (F-5): an out-of-root --input-report escapes the
    // project root, so reject it like the write-side --output guard.
    if (zentinel.readPathOutsideRootOption(inv.args)) |opt| {
        return aiOptionError(stderr, try arena.print("{s} must stay within the project root", .{opt}));
    }

    const ai_cfg = (try aiSettings(arena, gpa, io, dir, inv.globals, stderr, parent_env)) orelse return 2;

    var roots = (try openEffectiveProjectRoot(io, dir, inv.globals.root, ai_cfg.project_root, stderr)) orelse return 2;
    defer roots.close(io);
    const root_dir = roots.dir();
    // The default is the report `run` wrote: `<report.output_dir>/report.json`.
    const report_path = input_report orelse try arena.print("{s}/report.json", .{ai_cfg.report_output_dir});
    if (zentinel.config.pathEscapesRoot(io, root_dir, report_path)) {
        return aiOptionError(stderr, "--input-report must stay within the project root");
    }
    const report = try loadAiReport(arena, io, root_dir, report_path);

    // The context shows the source around the mutant, read from the project.
    const source_reader = AiSourceReader{ .io = io, .root_dir = root_dir };
    var settings = ai_cfg.settings;
    settings.source_reader = source_reader.reader();

    const input = zentinel.ai.command.Input{
        .flow = flow,
        .mutant_ref = mutant_ref,
        .provider_override = provider_override,
        .report_json = report.bytes,
        .report_problem = report.problem,
        .settings = settings,
    };

    const out = zentinel.ai.command.run(arena, input, format) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => |f| {
            try stderr.print("error[{s}]: {s}\n", .{ zentinel.ai.command.failureToken(f), zentinel.ai.command.failureMessage(f) });
            return zentinel.ai.command.failureExit(f);
        },
    };

    return emitAiOutput(arena, stdout, stderr, out);
}

/// Reads project source for the mutation AI context's snippet
/// (`ai.command.SourceReader`): a regular file inside the project root,
/// reached without a symlinked component, within the source read limit. The
/// engine asks only for a path `ai.command.sourcePathEligible` accepts.
const AiSourceReader = struct {
    io: std.Io,
    root_dir: std.Io.Dir,

    fn reader(self: *const AiSourceReader) zentinel.ai.command.SourceReader {
        return .{ .ptr = self, .readFn = read };
    }

    fn read(ptr: *const anyopaque, arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}!?[]const u8 {
        const self: *const AiSourceReader = @ptrCast(@alignCast(ptr));
        if (zentinel.config.pathEscapesRoot(self.io, self.root_dir, path)) return null;
        // Look before reading: a FIFO would block the read.
        const st = self.root_dir.statFile(self.io, path, .{}) catch return null;
        if (st.kind != .file) return null;
        return readAiDoc(arena, self.io, self.root_dir, path);
    }
};

/// Read a documentation file for a doctest AI command, or null when it cannot
/// be read (the engine reports it as `ZNTL_DOCTEST_DOC_NOT_FOUND`).
fn readAiDoc(arena: std.mem.Allocator, io: std.Io, root_dir: std.Io.Dir, path: []const u8) error{OutOfMemory}!?[]const u8 {
    return root_dir.readFileAlloc(io, path, arena, source_read_limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

/// Whether `path` is in the public-docs set: the default documentation set of
/// `zentinel doctest` (docs/DOCTEST_POLICY.md "Required Docs").
fn isPublicDoc(arena: std.mem.Allocator, path: []const u8) error{OutOfMemory}!bool {
    const normalized = try zentinel.doctest_command.normalizeDocPath(arena, path);
    for (zentinel.doctest_command.default_doc_files) |doc_file| {
        if (std.mem.eql(u8, normalized, doc_file)) return true;
    }
    return false;
}

fn aiOptionError(stderr: *std.Io.Writer, detail: []const u8) !u8 {
    try stderr.print("error[ZNTL_CLI_INVALID_OPTION]: {s}\n", .{detail});
    return 2;
}

/// Read limit for the report an advisory AI command loads. Separate from
/// `read_limit` (config and source files): a real mutation report is a few KiB
/// per mutant and passes 1 MiB at a few hundred mutants.
const ai_report_read_limit = std.Io.Limit.limited(zentinel.ai.command.report_size_limit);

/// The report an advisory AI command selected: its bytes, or why they could not
/// be loaded. The engine turns `problem` into the matching diagnostic, so a
/// missing report, an unreadable one and an over-limit one are never confused.
const AiReport = struct {
    bytes: ?[]const u8 = null,
    problem: ?zentinel.ai.command.ReportProblem = null,
};

fn loadAiReport(arena: std.mem.Allocator, io: std.Io, root_dir: std.Io.Dir, path: []const u8) error{OutOfMemory}!AiReport {
    // Look before reading: a FIFO at the report path would block the read
    // forever, so only a regular file is read.
    const st = root_dir.statFile(io, path, .{}) catch |err| return .{ .problem = zentinel.ai.command.reportProblemFromReadError(err) };
    if (zentinel.ai.command.reportProblemFromKind(st.kind)) |problem| return .{ .problem = problem };
    const bytes = root_dir.readFileAlloc(io, path, arena, ai_report_read_limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |e| return .{ .problem = zentinel.ai.command.reportProblemFromReadError(e) },
    };
    return .{ .bytes = bytes };
}

/// Emit an advisory-AI command result and return its exit code. The doctest-AI
/// `Outcome` is an alias of `ai.command.Outcome`, so this single helper serves
/// `runAiCommand`, `runDoctestAi`, and `runDoctestSurvivorAi` identically: name
/// the active provider mode on stderr (docs/AI_ASSISTED_UX.md, Privacy
/// Guarantees), write the body to stdout, then the JSON renderings' single
/// trailing newline. The notice goes to stderr so stdout stays exactly the
/// advisory body in both formats.
fn emitAiOutput(arena: std.mem.Allocator, stdout: *std.Io.Writer, stderr: *std.Io.Writer, out: zentinel.ai.command.Outcome) !u8 {
    try stderr.writeAll(try zentinel.ai.command.providerNotice(arena, out.provider_mode));
    try stdout.writeAll(out.body);
    if (out.format == .json) try stdout.writeAll("\n");
    return out.exit_code;
}

const AiCliSettings = struct {
    settings: zentinel.ai.command.Settings,
    project_root: []const u8,
    /// `report.output_dir`, where `run` writes the mutation report the AI
    /// commands read by default.
    report_output_dir: []const u8 = zentinel.ai.command.default_report_dir,
};

/// Build advisory AI settings from normalized config. Only a config that does not
/// exist at the implicit default path keeps the defaults (AI disabled). A config
/// that exists but is invalid or unreadable is a config error whether the path
/// was implicit or passed with `--config`, exactly as for `check` and `run`: the
/// config carries the privacy controls (`ai.redact_patterns`,
/// `ai.remote_allowed`), so ignoring a broken one would run the command with the
/// project's redaction rules silently dropped. It fails closed instead.
fn aiSettings(
    arena: std.mem.Allocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    globals: zentinel.Globals,
    stderr: *std.Io.Writer,
    parent_env: *const std.process.Environ.Map,
) !?AiCliSettings {
    // Advisory label only: AI commands never run Zig. Discovered in the selected
    // root with the test environment, like every other probe.
    const zig_label: []const u8 = zentinel.zig_version.supportedLabel(discoverZigInProject(gpa, io, dir, globals.root, ".", parent_env)) orelse "unknown";
    var settings = zentinel.ai.command.Settings{
        .ai_enabled = false,
        .config_mode = .disabled,
        .remote_allowed = false,
        .redact_patterns = &zentinel.ai.command.default_redact_patterns,
        .zig_version = zig_label,
        .zentinel_version = zentinel.version,
    };
    const resolved = (try configPathOrReject(arena, io, dir, globals, stderr)) orelse return null;
    const bytes = switch (readConfigFile(arena, io, dir, resolved)) {
        .bytes => |bytes| bytes,
        .missing => {
            if (globals.config_explicit) {
                try stderr.print("error[ZNTL_CONFIG_NOT_FOUND]: config not found at {s}\n", .{resolved});
                return null;
            }
            // No config at the default path is the documented "AI disabled"
            // default. With no `project.name`, the project is named after
            // its root directory, as with a config that omits it.
            settings.project_name = zentinel.ai.command.projectNameWithoutConfig(projectRootBasename(arena, io, dir, globals.root, "."));
            return .{ .settings = settings, .project_root = "." };
        },
        // One that is there but could not be read is not: it fails like it
        // does for `check` and `run`.
        .unreadable => |why| {
            try printConfigUnreadable(stderr, resolved, why);
            return null;
        },
    };
    var diag: zentinel.config.Diagnostic = .{};
    const cfg = zentinel.config.load(arena, bytes, &diag) catch |err| switch (err) {
        error.Invalid => {
            try stderr.print("error[{s}]: {s}\n", .{ diag.code.token(), try zentinel.config.formatDiagnostic(arena, resolved, diag) });
            return null;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    settings.ai_enabled = cfg.ai_enabled;
    settings.config_mode = zentinel.ai.provider.modeFromName(cfg.ai_provider) orelse .disabled;
    settings.remote_allowed = cfg.ai_remote_allowed;
    settings.redact_patterns = cfg.ai_redact_patterns;
    // `project.name` defaults to the project root directory's name
    // (docs/CONFIG_SPEC.md); only the adapter can see that directory.
    settings.project_name = zentinel.config.effectiveProjectName(cfg, projectRootBasename(arena, io, dir, globals.root, cfg.project_root));
    // ai.source_context_lines is validated >= 0; clamp to u32 for the context
    // window so a huge configured value cannot overflow the cast.
    settings.source_context_lines = @intCast(@min(cfg.ai_source_context_lines, @as(i64, std.math.maxInt(u32))));
    return .{ .settings = settings, .project_root = cfg.project_root, .report_output_dir = cfg.report_output_dir };
}

/// Adapter for the advisory doctest-AI subcommands. Parses
/// command-local options, reads config and the selected doctest report or docs
/// path read-only, then delegates to the deterministic `ai.doctest_command`
/// engine. Doctest AI is advisory only and never edits docs, snapshots, or
/// reports; AI/doctest failures print their documented codes.
fn runDoctestAi(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    inv: zentinel.RunInvocation,
    flow: zentinel.ai.doctest_command.Flow,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    parent_env: *const std.process.Environ.Map,
) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var positional: ?[]const u8 = null;
    var file_opt: ?[]const u8 = null;
    var ai_opts = zentinel.ai.command.SharedOptions{};

    var i: usize = 1; // skip the subcommand token at inv.args[0]
    while (i < inv.args.len) : (i += 1) {
        const a = inv.args[i];
        // `--file` is doctest-specific; the rest are the shared AI options.
        if (std.mem.eql(u8, a, "--file")) {
            if (file_opt != null) return aiOptionError(stderr, "--file may be given only once");
            file_opt = zentinel.run_command.nextOptionValue(inv.args, &i) orelse return aiOptionError(stderr, "--file requires a value");
            continue;
        }
        switch (zentinel.ai.command.parseSharedOption(inv.args, &i, &ai_opts)) {
            .consumed => continue,
            .err => |detail| return aiOptionError(stderr, detail),
            .not_shared => {},
        }
        if (std.mem.startsWith(u8, a, "--")) {
            return aiOptionError(stderr, "unknown doctest AI option");
        } else if (positional == null) {
            positional = a;
        } else {
            return aiOptionError(stderr, "unexpected positional argument");
        }
    }
    const input_report = ai_opts.input_report;
    const provider_override = ai_opts.provider_override;
    const format = ai_opts.format;

    const flow_is_case = (flow == .explain_doctest_failure or flow == .review_snapshot);
    const doc_path: ?[]const u8 = switch (flow) {
        .suggest_doctest => positional,
        .suggest_missing_doctests => file_opt,
        else => null,
    };
    const case_ref: ?[]const u8 = if (flow_is_case) positional else null;

    // Read-side path containment (F-5): reject an out-of-root --input-report,
    // --file, or positional documentation path so reads honor the write-side
    // root-containment contract.
    if (zentinel.readPathOutsideRootOption(inv.args)) |opt| {
        return aiOptionError(stderr, try arena.print("{s} must stay within the project root", .{opt}));
    }
    if (doc_path) |d| {
        if (zentinel.config.isOutsideRoot(d)) return aiOptionError(stderr, "documentation path must stay within the project root");
    }

    const ai_cfg = (try aiSettings(arena, gpa, io, dir, inv.globals, stderr, parent_env)) orelse return 2;

    // A required positional missing (doc-path for suggest, case-ref for explain /
    // review-snapshot) is a CLI usage error, surfaced like the top-level AI commands'
    // `missing <mutant-ref>`/`missing <survivor-ref>` guards instead of being
    // forwarded as a null ref the engine reports as an opaque DOC/CASE_NOT_FOUND.
    // Checked after config/--config validation so a bad --config still wins.
    // An argument the subcommand does not take is rejected first: it explains a
    // missing positional better than "missing <doc-path>" does (`suggest --file`).
    if (zentinel.ai.doctest_command.unexpectedArgument(flow, positional, file_opt)) |detail| {
        return aiOptionError(stderr, detail);
    }
    if (zentinel.ai.doctest_command.missingPositional(flow, positional)) |detail| {
        return aiOptionError(stderr, detail);
    }

    var roots = (try openEffectiveProjectRoot(io, dir, inv.globals.root, ai_cfg.project_root, stderr)) orelse return 2;
    defer roots.close(io);
    const root_dir = roots.dir();

    if (doc_path) |d| {
        if (zentinel.config.pathEscapesRoot(io, root_dir, d)) return aiOptionError(stderr, "documentation path must stay within the project root");
    }

    // The documentation target must be an existing regular FILE: a directory
    // (or any other non-file) is not a documentation file (F-031).
    var doc_exists = blk: {
        const d = doc_path orelse break :blk false;
        const st = root_dir.statFile(io, d, .{}) catch break :blk false;
        break :blk st.kind == .file;
    };
    // The documentation `suggest` / `suggest-missing` scan, read here and
    // scanned by the engine: the named target, or, for `suggest-missing`
    // without `--file`, every document of the public-docs set (the default set
    // of `zentinel doctest`) that exists. A target that cannot be read is not a
    // usable documentation file; a public document that cannot be read fails
    // `suggest-missing` instead of leaving a silent gap in what it covers.
    var docs: std.ArrayList(zentinel.ai.doctest_command.Doc) = .empty;
    var unreadable_doc: ?[]const u8 = null;
    if (doc_path) |d| {
        if (doc_exists) {
            if (try readAiDoc(arena, io, root_dir, d)) |source| {
                try docs.append(arena, .{ .file = d, .source = source, .public = try isPublicDoc(arena, d) });
            } else doc_exists = false;
        }
    } else if (flow == .suggest_missing_doctests) {
        for (zentinel.doctest_command.default_doc_files) |doc_file| {
            if (zentinel.config.pathEscapesRoot(io, root_dir, doc_file)) {
                unreadable_doc = doc_file;
                break;
            }
            const st = root_dir.statFile(io, doc_file, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => {
                    unreadable_doc = doc_file;
                    break;
                },
            };
            const source = (if (st.kind == .file) try readAiDoc(arena, io, root_dir, doc_file) else null) orelse {
                unreadable_doc = doc_file;
                break;
            };
            try docs.append(arena, .{ .file = doc_file, .source = source, .public = true });
        }
    }
    // `explain` / `review-snapshot` require the report and default its path.
    // `suggest` / `suggest-missing` take one only as optional context, but a
    // report the user named must load: it is never silently dropped.
    const report_path: ?[]const u8 = if (flow_is_case) (input_report orelse zentinel.ai.doctest_command.default_report_path) else input_report;
    const report: AiReport = blk: {
        const rp = report_path orelse break :blk .{};
        if (zentinel.config.pathEscapesRoot(io, root_dir, rp)) return aiOptionError(stderr, "--input-report must stay within the project root");
        break :blk try loadAiReport(arena, io, root_dir, rp);
    };

    const out = zentinel.ai.doctest_command.run(arena, .{
        .flow = flow,
        .case_ref = case_ref,
        .doc_path = doc_path,
        .doc_exists = doc_exists,
        .provider_override = provider_override,
        .report_json = report.bytes,
        .report_problem = report.problem,
        .settings = ai_cfg.settings,
        .docs = docs.items,
        .unreadable_doc = unreadable_doc,
    }, format) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => |f| {
            try stderr.print("error[{s}]: {s}\n", .{ zentinel.ai.doctest_command.failureToken(f), zentinel.ai.doctest_command.failureMessage(f) });
            if (f == error.DoctestDocNotFound and flow == .suggest_missing_doctests and doc_path == null) {
                if (unreadable_doc) |doc_file| {
                    try stderr.print("hint: {s}, a document of the default documentation set, exists but could not be read\n", .{doc_file});
                } else {
                    try stderr.writeAll("hint: without --file, suggest-missing scans the default documentation set and none of it exists here:");
                    for (zentinel.doctest_command.default_doc_files) |doc_file| try stderr.print(" {s}", .{doc_file});
                    try stderr.writeAll("; pass --file <doc-path> to scan another document\n");
                }
            }
            // A plain `zentinel doctest` run prints its report and persists
            // nothing, so the default path is empty unless `doctest --mutate`
            // wrote it. Say how to get a report instead of leaving a dead end.
            if (f == error.AiReportNotFound and flow_is_case and input_report == null) {
                try stderr.writeAll(zentinel.ai.doctest_command.missing_default_report_hint);
            }
            return zentinel.ai.doctest_command.failureExit(f);
        },
    };

    return emitAiOutput(arena, stdout, stderr, out);
}

/// Adapter for `zentinel doctest explain-survivor <survivor-ref>`.
/// Reads config and the selected mutation-aware doctest report read-only and
/// delegates to the deterministic survivor engine. Advisory only: it never
/// changes a survivor's status, the report, snapshots, or documentation.
fn runDoctestSurvivorAi(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    inv: zentinel.RunInvocation,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    parent_env: *const std.process.Environ.Map,
) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var survivor_ref: ?[]const u8 = null;
    var ai_opts = zentinel.ai.command.SharedOptions{};

    var i: usize = 1; // skip the subcommand token at inv.args[0]
    while (i < inv.args.len) : (i += 1) {
        const a = inv.args[i];
        switch (zentinel.ai.command.parseSharedOption(inv.args, &i, &ai_opts)) {
            .consumed => continue,
            .err => |detail| return aiOptionError(stderr, detail),
            .not_shared => {},
        }
        if (std.mem.startsWith(u8, a, "--")) {
            return aiOptionError(stderr, "unknown doctest AI option");
        } else if (survivor_ref == null) {
            survivor_ref = a;
        } else {
            return aiOptionError(stderr, "unexpected positional argument");
        }
    }
    const input_report = ai_opts.input_report;
    const provider_override = ai_opts.provider_override;
    const format = ai_opts.format;
    if (survivor_ref == null) return aiOptionError(stderr, "missing <survivor-ref>");
    // Read-side path containment (F-5): reject an out-of-root --input-report.
    if (zentinel.readPathOutsideRootOption(inv.args)) |opt| {
        return aiOptionError(stderr, try arena.print("{s} must stay within the project root", .{opt}));
    }

    const ai_cfg = (try aiSettings(arena, gpa, io, dir, inv.globals, stderr, parent_env)) orelse return 2;

    var roots = (try openEffectiveProjectRoot(io, dir, inv.globals.root, ai_cfg.project_root, stderr)) orelse return 2;
    defer roots.close(io);
    const root_dir = roots.dir();
    const report_path = input_report orelse zentinel.ai.doctest_command.default_report_path;
    if (zentinel.config.pathEscapesRoot(io, root_dir, report_path)) {
        return aiOptionError(stderr, "--input-report must stay within the project root");
    }
    const report = try loadAiReport(arena, io, root_dir, report_path);

    const out = zentinel.ai.doctest_command.runSurvivor(arena, .{
        .survivor_ref = survivor_ref,
        .provider_override = provider_override,
        .report_json = report.bytes,
        .report_problem = report.problem,
        .settings = ai_cfg.settings,
    }, format) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => |f| {
            try stderr.print("error[{s}]: {s}\n", .{ zentinel.ai.doctest_command.failureToken(f), zentinel.ai.doctest_command.failureMessage(f) });
            return zentinel.ai.doctest_command.failureExit(f);
        },
    };

    return emitAiOutput(arena, stdout, stderr, out);
}

fn runDoctest(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    inv: zentinel.RunInvocation,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    parent_env: *const std.process.Environ.Map,
) !u8 {
    // A recognized named AI subcommand in the first slot dispatches BEFORE the
    // experimental `--mutate` flag scan, so `doctest suggest --mutate` runs the
    // suggest flow instead of being hijacked by `--mutate`.
    const route = zentinel.doctest_command.route(inv.args);
    // Recursion guard: every process a doctest spawns carries
    // `active_env_var`. A doctest whose command re-enters `zentinel doctest`
    // would otherwise spawn itself without bound.
    if (zentinel.doctest_command.nestedRunRejected(route, parent_env.get(zentinel.doctest_command.active_env_var) != null)) {
        try stderr.writeAll("error[ZNTL_DOCTEST_COMMAND_REJECTED]: zentinel doctest cannot run from inside a doctest\n");
        return 2;
    }
    switch (route) {
        .mutate => return runDoctestMutate(gpa, io, dir, inv, stdout, stderr, parent_env),
        .explain => return runDoctestAi(gpa, io, dir, inv, .explain_doctest_failure, stdout, stderr, parent_env),
        .suggest => return runDoctestAi(gpa, io, dir, inv, .suggest_doctest, stdout, stderr, parent_env),
        .review_snapshot => return runDoctestAi(gpa, io, dir, inv, .review_snapshot, stdout, stderr, parent_env),
        .suggest_missing => return runDoctestAi(gpa, io, dir, inv, .suggest_missing_doctests, stdout, stderr, parent_env),
        .explain_survivor => return runDoctestSurvivorAi(gpa, io, dir, inv, stdout, stderr, parent_env),
        .parse => {},
    }

    const options = zentinel.doctest_command.parseArgs(inv.args) catch |err| {
        const detail = switch (err) {
            error.MissingValue => "missing option value",
            error.UnknownOption => "unknown doctest option",
            error.InvalidFormat => "--format must be 'text' or 'json'",
            error.DuplicateOption => "a value-taking option was given more than once; specify each of --file/--format/--case at most once",
            error.UnsupportedSubcommand => "unknown doctest subcommand or option",
        };
        try stderr.print("error[ZNTL_CLI_INVALID_OPTION]: {s}\n", .{detail});
        return 2;
    };

    // One spelling per file: the path feeds every durable `dt_...` id.
    const explicit_file: ?[]const u8 = if (options.file) |f| try zentinel.doctest_command.normalizeDocPath(gpa, f) else null;
    const cfg = (try doctestConfigOrDefault(gpa, io, dir, inv.globals, stderr)) orelse return 2;

    var roots = (try openEffectiveProjectRoot(io, dir, inv.globals.root, cfg.project_root, stderr)) orelse return 2;
    defer roots.close(io);
    const root_dir = roots.dir();

    // Discover Zig the way the doctest commands will run it (cwd = the effective
    // project root, minimal command environment).
    const zig = discoverZig(gpa, io, root_dir, parent_env);
    const fatal_zig = try zentinel.zig_version.fatalStatusLine(gpa, zig);
    if (fatal_zig.len > 0) {
        try stderr.print("{s}\n", .{fatal_zig});
        return zentinel.zig_version.failureExit(zig);
    }
    const zig_label = zentinel.zig_version.supportedLabel(zig).?;

    var docs: std.ArrayList(zentinel.doctest_command.Doc) = .empty;
    if (explicit_file) |doc_file| {
        if (zentinel.config.pathEscapesRoot(io, root_dir, doc_file)) {
            try stderr.writeAll("error[ZNTL_CLI_INVALID_OPTION]: --file must stay within the project root\n");
            return 2;
        }
        const source = switch (try readDocFile(gpa, io, root_dir, doc_file, stderr)) {
            .source => |source| source,
            .missing => {
                try stderr.print("error: documentation file not found at {s}\n", .{try zentinel.redactCliDiagnosticPath(gpa, doc_file)});
                return 2;
            },
            .failed => return 2,
        };
        try docs.append(gpa, .{ .file = doc_file, .source = source });
    } else {
        // No `--file`: the default documentation set (docs/DOCTEST_POLICY.md
        // "Required Docs"). A project need not hold every one of them, so a
        // missing document is skipped; one that cannot be read safely is an
        // error, never a silent gap in what the run covers.
        for (zentinel.doctest_command.default_doc_files) |doc_file| {
            if (zentinel.config.pathEscapesRoot(io, root_dir, doc_file)) {
                try stderr.print("error: documentation file {s} must stay within the project root\n", .{doc_file});
                return 2;
            }
            const source = switch (try readDocFile(gpa, io, root_dir, doc_file, stderr)) {
                .source => |source| source,
                .missing => continue,
                .failed => return 2,
            };
            try docs.append(gpa, .{ .file = doc_file, .source = source });
        }
        if (docs.items.len == 0) {
            try stderr.writeAll("error: no documentation file found; the default set is");
            for (zentinel.doctest_command.default_doc_files) |doc_file| try stderr.print(" {s}", .{doc_file});
            try stderr.writeAll(" (pass --file <path> to validate another document)\n");
            return 2;
        }
    }

    const ts = std.Io.Timestamp.now(io, .real).toMilliseconds();
    // Same collision guard as the mutation run id: append a random nonce so two
    // doctest runs within 1 ms get distinct ids (and distinct workspace paths).
    const run_id = try zentinel.allocRunId(gpa, io, "doctest_run", ts);
    const started_at = try zentinel.report.isoTimestamp(gpa, ts);
    const fmt_label: []const u8 = switch (options.format) {
        .text => "text",
        .json => "json",
    };
    const command = if (explicit_file) |doc_file|
        try gpa.print("zentinel doctest --file {s} --format {s}", .{ doc_file, fmt_label })
    else
        try gpa.print("zentinel doctest --format {s}", .{fmt_label});

    var minimal_env = try zentinel.runner.minimalEnvironWith(gpa, parent_env, cfg.test_env_passthrough);
    defer minimal_env.deinit();
    try minimal_env.put(zentinel.doctest_command.active_env_var, "1");

    const self_exe = std.process.executablePathAlloc(io, gpa) catch |err| {
        try stderr.print("error: could not resolve the running zentinel executable: {s}\n", .{@errorName(err)});
        return 4;
    };

    var dctx = DoctestCtx{
        .gpa = gpa,
        .io = io,
        .root_dir = root_dir,
        .timeout = timeoutFromMs(cfg.test_timeout_ms),
        .env = &minimal_env,
        .self_exe = self_exe,
    };
    var wctx = DoctestWsCtx{ .gpa = gpa, .io = io, .root_dir = root_dir };
    const deps = zentinel.doctest_command.Deps{
        .executor = .{ .ctx = &dctx, .runFn = doctestExecFn },
        .provider = .{ .ctx = &wctx, .materializeFn = doctestWsFn, .releaseFn = doctestWsReleaseFn },
    };
    const obs = zentinel.doctest_command.Observation{
        .run_id = run_id,
        .started_at = started_at,
        .zentinel_version = zentinel.version,
        .zig_version = zig_label,
        .project_root = "<project>",
        .command = command,
        .project_root_abs = doctestRootPath(gpa, io, root_dir),
    };

    var container = try DoctestContainer.open(gpa, io, root_dir, run_id);
    defer container.close(io, root_dir);

    const out = zentinel.doctest_command.runDocs(gpa, options, docs.items, obs, deps) catch |err| switch (err) {
        error.CaseNotFound => {
            try stderr.print("error[ZNTL_DOCTEST_CASE_NOT_FOUND]: --case did not resolve to exactly one case\n", .{});
            return 2;
        },
        // A per-case workspace-creation failure no longer reaches here: the runner
        // isolates it as an `.invalid` case so the run still produces a report.
        // Only OOM remains as a run-wide internal error.
        error.OutOfMemory => return err,
    };

    const rendered = switch (options.format) {
        .text => try zentinel.doctest_command.renderText(gpa, out.report),
        .json => try zentinel.doctest.report.toJson(gpa, out.report),
    };
    try stdout.writeAll(rendered);
    if (options.format == .json) try stdout.writeAll("\n");
    return out.exit_code;
}

// --- `zentinel doctest --mutate` (experimental) ------------------------------

const DoctestMutateCtx = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    root_dir: std.Io.Dir,
    timeout: std.Io.Timeout,
    env: *const std.process.Environ.Map,
    /// The run id: every mutated snippet's workspace lives under this run's
    /// own container, which the run removes when it ends.
    run_id: []const u8,
    zig_version: []const u8,
    /// Absolute project root ("" when unknown): output is normalized against
    /// it, and against the mutant's workspace inside it, before expectation
    /// blocks are matched, exactly as in an ordinary doctest run.
    project_root_abs: []const u8 = "",
};

const doctest_mutate_argv = [_][]const u8{ "zig", "test", zentinel.doctest.workspace.zig_source_path };

/// Normalization options for a mutated snippet's output: the same
/// placeholders an ordinary run of the example gets (`<workspace>` for the
/// workspace it ran in, `<project>` for the project root).
fn doctestMutateNormalizeFn(ctx: *anyopaque, mutated_source: []const u8) zentinel.doctest.normalizer.Options {
    const rt: *DoctestMutateCtx = @ptrCast(@alignCast(ctx));
    var opts: zentinel.doctest.normalizer.Options = .{ .project_root = rt.project_root_abs };
    if (rt.project_root_abs.len == 0) return opts;
    const plan = zentinel.doctest.workspace.zigPlan(rt.gpa, rt.run_id, "mutant", mutated_source, rt.zig_version) catch return opts;
    opts.workspace_root = rt.gpa.print("{s}/{s}", .{ std.mem.trimEnd(u8, rt.project_root_abs, "/"), plan.dir }) catch return opts;
    opts.workspace_placeholder = "<workspace>";
    return opts;
}

/// Command evidence for a mutated snippet. The snippet is always written to
/// the same workspace-relative path, so the recorded command is stable across
/// runs and mutants.
fn doctestMutateCommandFn(ctx: *anyopaque, mutated_source: []const u8) zentinel.doctest.mutation_experiment.StableCommand {
    _ = ctx;
    _ = mutated_source;
    return .{ .original = "zig test " ++ zentinel.doctest.workspace.zig_source_path, .argv = &doctest_mutate_argv, .cwd = "<workspace>" };
}

/// Real snippet runner for the mutation pass: write the mutated snippet into a
/// generated workspace under this run's container and run `zig test` there.
/// The workspace (and the compiler cache inside it) is removed as soon as the
/// command returns, so the documentation file and the project are never
/// modified and nothing is left behind.
fn doctestMutateRunFn(ctx: *anyopaque, mutated_source: []const u8) zentinel.runner.RawOutcome {
    const rt: *DoctestMutateCtx = @ptrCast(@alignCast(ctx));
    const plan = zentinel.doctest.workspace.zigPlan(rt.gpa, rt.run_id, "mutant", mutated_source, rt.zig_version) catch |err| return doctestNotRun(@errorName(err), 0);
    var wctx = DoctestWsCtx{ .gpa = rt.gpa, .io = rt.io, .root_dir = rt.root_dir };
    doctestWsFn(&wctx, plan) catch |err| return doctestNotRun(@errorName(err), 0);
    defer doctestDeleteGenerated(rt.io, rt.root_dir, plan.dir);
    var cwd_dir = rt.root_dir.openDir(rt.io, plan.dir, .{}) catch |err| return doctestNotRun(@errorName(err), 0);
    defer cwd_dir.close(rt.io);
    const start_ms = std.Io.Timestamp.now(rt.io, .real).toMilliseconds();
    const result = exec.run(rt.gpa, rt.io, .{
        .argv = &doctest_mutate_argv,
        .cwd = .{ .dir = cwd_dir },
        .stdout_limit = run_output_limit,
        .stderr_limit = run_output_limit,
        .timeout = rt.timeout,
        .environ_map = rt.env,
    }) catch |err| return doctestNotRun(@errorName(err), elapsedMs(rt.io, start_ms));
    return rawOutcome(result, elapsedMs(rt.io, start_ms));
}

fn runDoctestMutate(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    inv: zentinel.RunInvocation,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
    parent_env: *const std.process.Environ.Map,
) !u8 {
    var bad_arg: []const u8 = "";
    const mutate_opts = zentinel.doctest_command.parseMutateArgs(inv.args, &bad_arg) catch |err| {
        switch (err) {
            error.MissingValue => try stderr.writeAll("error[ZNTL_CLI_INVALID_OPTION]: --file requires a value\n"),
            error.DuplicateOption => try stderr.writeAll("error[ZNTL_CLI_INVALID_OPTION]: --file may be given only once\n"),
            error.UnknownOption => try stderr.print("error[ZNTL_CLI_INVALID_OPTION]: unsupported doctest --mutate option {s}\n", .{try zentinel.redactCliDiagnosticPath(gpa, bad_arg)}),
        }
        return 2;
    };

    const raw_doc = mutate_opts.file orelse {
        try stderr.writeAll("error[ZNTL_CLI_INVALID_OPTION]: doctest --mutate requires --file\n");
        return 2;
    };
    // One spelling per file: the path feeds every durable id in the report.
    const doc = try zentinel.doctest_command.normalizeDocPath(gpa, raw_doc);
    // Read-side path containment (F-5): reject an out-of-root --file.
    if (zentinel.config.isOutsideRoot(doc)) {
        try stderr.writeAll("error[ZNTL_CLI_INVALID_OPTION]: --file must stay within the project root\n");
        return 2;
    }
    const cfg = (try doctestConfigOrDefault(gpa, io, dir, inv.globals, stderr)) orelse return 2;
    // Opt-in: passing `--mutate` explicitly is the opt-in (the hardcoded
    // fixtures-only gate was retired, so it now runs over any --file documentation).

    var roots = (try openEffectiveProjectRoot(io, dir, inv.globals.root, cfg.project_root, stderr)) orelse return 2;
    defer roots.close(io);
    const root_dir = roots.dir();

    // Discover Zig the way the mutated doctests will run it (cwd = the effective
    // project root, minimal command environment).
    const zig = discoverZig(gpa, io, root_dir, parent_env);
    const fatal_zig = try zentinel.zig_version.fatalStatusLine(gpa, zig);
    if (fatal_zig.len > 0) {
        try stderr.print("{s}\n", .{fatal_zig});
        return zentinel.zig_version.failureExit(zig);
    }
    const zig_label = zentinel.zig_version.supportedLabel(zig).?;
    if (zentinel.config.pathEscapesRoot(io, root_dir, doc)) {
        try stderr.writeAll("error[ZNTL_CLI_INVALID_OPTION]: --file must stay within the project root\n");
        return 2;
    }
    const source = switch (try readDocFile(gpa, io, root_dir, doc, stderr)) {
        .source => |source| source,
        .missing => {
            try stderr.print("error: documentation file not found at {s}\n", .{try zentinel.redactCliDiagnosticPath(gpa, doc)});
            return 2;
        },
        .failed => return 2,
    };

    const ts = std.Io.Timestamp.now(io, .real).toMilliseconds();
    const run_id = try zentinel.allocRunId(gpa, io, "doctest_run", ts);

    var minimal_env = try zentinel.runner.minimalEnvironWith(gpa, parent_env, cfg.test_env_passthrough);
    defer minimal_env.deinit();
    try minimal_env.put(zentinel.doctest_command.active_env_var, "1");

    const self_exe = std.process.executablePathAlloc(io, gpa) catch |err| {
        try stderr.print("error: could not resolve the running zentinel executable: {s}\n", .{@errorName(err)});
        return 4;
    };

    // The normal (preflight) pass uses the same adapters as `zentinel doctest`.
    var dctx = DoctestCtx{
        .gpa = gpa,
        .io = io,
        .root_dir = root_dir,
        .timeout = timeoutFromMs(cfg.test_timeout_ms),
        .env = &minimal_env,
        .self_exe = self_exe,
    };
    var wctx = DoctestWsCtx{ .gpa = gpa, .io = io, .root_dir = root_dir };
    const deps = zentinel.doctest_command.Deps{
        .executor = .{ .ctx = &dctx, .runFn = doctestExecFn },
        .provider = .{ .ctx = &wctx, .materializeFn = doctestWsFn, .releaseFn = doctestWsReleaseFn },
    };
    const obs = zentinel.doctest_command.Observation{
        .run_id = run_id,
        .started_at = try zentinel.report.isoTimestamp(gpa, ts),
        .zentinel_version = zentinel.version,
        .zig_version = zig_label,
        .project_root = "<project>",
        .command = try gpa.print("zentinel doctest --mutate --file {s}", .{doc}),
        .project_root_abs = doctestRootPath(gpa, io, root_dir),
    };

    var ctx = DoctestMutateCtx{
        .gpa = gpa,
        .io = io,
        .root_dir = root_dir,
        .timeout = timeoutFromMs(cfg.test_timeout_ms),
        .env = &minimal_env,
        .run_id = run_id,
        .zig_version = zig_label,
        .project_root_abs = obs.project_root_abs,
    };
    const sr = zentinel.doctest.mutation_experiment.SnippetRunner{ .ctx = &ctx, .runFn = doctestMutateRunFn, .commandFn = doctestMutateCommandFn, .normalizeFn = doctestMutateNormalizeFn };

    // Everything either pass generates lives under this run's own container.
    var container = try DoctestContainer.open(gpa, io, root_dir, run_id);
    defer container.close(io, root_dir);

    // Normal doctests first, then the mutation pass over the `zig test` cases
    // that passed. The STABLE report (ordinary entries plus `dm_` mutation
    // entries with `ds_` survivor refs) is PERSISTED to the survivor report
    // path so `doctest explain-survivor` can resolve a real survivor.
    const out = try zentinel.doctest_command.runMutate(gpa, doc, source, obs, deps, sr);
    const json = try zentinel.doctest_command.mutateToJson(gpa, out.report);
    const out_path = zentinel.ai.doctest_command.default_report_path;
    if (zentinel.config.pathEscapesRoot(io, root_dir, out_path)) {
        try stderr.writeAll("error: doctest mutation report path must stay within the project root\n");
        return 2;
    }
    if (std.Io.Dir.path.dirname(out_path)) |parent| root_dir.createDirPath(io, parent) catch {};
    // Replaced whole or not at all, like the run reports: `doctest
    // explain-survivor` must never read a half-written report.
    writeFileAtomic(gpa, io, root_dir, out_path, json) catch |err| {
        try stderr.print("error: could not write doctest mutation report to {s}: {s}\n", .{ out_path, @errorName(err) });
        return 2;
    };
    try stdout.writeAll(json);
    try stdout.writeAll("\n");
    // A failing or invalid normal doctest fails the command, exactly as it does
    // without `--mutate`. Surviving documentation mutants are reported but do
    // not fail it; they are resolved advisorily via `doctest explain-survivor`.
    return out.exit_code;
}
