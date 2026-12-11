// Layer: presentation_adapter
const std = @import("std");
const cli = @import("cli.zig");
const exec = @import("zentinel_exec");

/// Exit code for a failure no command handled (docs/CLI_SPEC.md: internal
/// zentinel error).
const internal_error_exit: u8 = 4;

pub fn main(init: std.process.Init) u8 {
    // Every test command runs in its own process group (so a timeout can kill its
    // whole tree), which also takes it out of the terminal's foreground group. So
    // Ctrl-C, SIGTERM and SIGHUP are forwarded to the live child groups before
    // zentinel exits on them (src/exec.zig).
    exec.installInterruptForwarding();

    const io = init.io;

    // Streaming, not positional: a positional writer writes from offset 0, so
    // with both streams redirected to one file (`> f 2>&1`), or to a file that
    // already holds output (`(echo x; zentinel version) > f`), each overwrote
    // the other. A streaming writer appends at the descriptor's own offset.
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &stdout_buffer);
    const stdout = &stdout_writer.interface;

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writerStreaming(io, &stderr_buffer);
    const stderr = &stderr_writer.interface;

    const code = runCli(init, stdout, stderr) catch |err| return reportUnhandled(err, &stdout_writer, stderr);
    stdout.flush() catch |err| return reportUnhandled(err, &stdout_writer, stderr);
    stderr.flush() catch return internal_error_exit;
    return code;
}

fn runCli(init: std.process.Init, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !u8 {
    const arena = init.arena.allocator();
    const raw_args = try init.minimal.args.toSlice(arena);
    var arg_slices = try arena.alloc([]const u8, raw_args.len);
    for (raw_args, 0..) |arg, idx| arg_slices[idx] = arg;
    // Drop the program name; dispatch operates on the remaining argv.
    const cli_args: []const []const u8 = if (arg_slices.len > 1) arg_slices[1..] else arg_slices[0..0];

    // The parent environment is threaded into the CLI so the run command can
    // restrict each test command to the documented minimal allowlist;
    // it is the only portable source of the parent env under the Io model.
    return cli.run(arena, init.io, std.Io.Dir.cwd(), cli_args, stdout, stderr, init.environ_map);
}

/// Last resort for an error no command turned into a diagnostic. A user never
/// sees a Zig error-return trace: the failure is one stderr line and the
/// documented internal-error exit code. Commands are expected to report their
/// own failures with a specific code; reaching this is itself a defect, except
/// for the one failure no command can handle -- its own output stream going
/// away.
fn reportUnhandled(err: anyerror, stdout_writer: *std.Io.File.Writer, stderr: *std.Io.Writer) u8 {
    if (err == error.WriteFailed) {
        // The reader of stdout went away (`zentinel list-mutants | head -1`):
        // stop quietly, as a pipeline writer does. Any other stdout failure
        // (a full disk behind a redirect) is named. When it was stderr that
        // failed there is nowhere left to say so.
        if (stdout_writer.err) |cause| {
            if (cause != error.BrokenPipe) {
                stderr.print("error: could not write to stdout: {s}\n", .{@errorName(cause)}) catch {};
            }
        }
        stderr.flush() catch {};
        return internal_error_exit;
    }
    if (err == error.OutOfMemory) {
        stderr.writeAll("error[ZNTL_INTERNAL_INVARIANT]: out of memory\n") catch {};
    } else {
        stderr.print("error[ZNTL_INTERNAL_INVARIANT]: unhandled error: {s}\n", .{@errorName(err)}) catch {};
    }
    stderr.flush() catch {};
    return internal_error_exit;
}
