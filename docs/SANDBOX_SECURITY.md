# Sandbox Security

zentinel runs project test commands against mutated source. That is powerful and potentially dangerous. This document defines safety boundaries for autonomous implementation.

## Threat Model

zentinel must assume test commands can:

- read and write files inside the project
- execute arbitrary local code
- consume CPU and memory
- emit secrets accidentally present in environment variables
- interact with Zig cache directories

zentinel cannot fully sandbox arbitrary local code in Phase 1, but it must avoid making risk worse and must document what it executes.

## Phase 1 Safety Requirements

The runner must:

- execute only configured commands or authorized generated selected test commands
- use a controlled current working directory
- apply one mutant per isolated workspace
- avoid modifying the developer working tree
- enforce timeouts as a bound on each command's total wall time, not on the gap between reads of its output (a command that keeps printing must still time out) and not only while it holds its output open (a command that closes or redirects stdout/stderr and keeps running must still time out)
- end a command when its direct process exits: a descendant that still holds the output pipes, even one that keeps writing to them, is read for at most 200 ms more and then terminated with the group, not waited for until the timeout
- run each command as the leader of its own process group, and on timeout or teardown terminate the whole group, gracefully (see [Process Teardown](#process-teardown)), so descendants (`zig` -> build runner -> test binary) never outlive the command
- forward an interrupt (SIGINT, SIGTERM, SIGHUP) delivered to zentinel to every running command's process group before exiting, since a separate process group no longer receives the terminal's Ctrl-C
- bound captured stdout and stderr without failing the command: each stream is drained to its end, at most 1 MiB of it is held in memory (its start and its end, cut on line boundaries), and the dropped middle is replaced by one `[zentinel: <n> bytes of output omitted]` line; the command's real exit status still decides its result
- hold a command's captured output only until the command is classified: once its result and its bounded excerpts exist, the capture is freed, so a run's memory does not grow with the number of commands it executes or with how much each one writes
- record commands in reports
- not pass secret environment variables to AI prompts

The runner must not:

- run shell-expanded command strings through an implicit shell unless explicitly documented
- delete project cache directories
- mutate files outside the sandbox
- follow symlinks outside the project root for mutation targets
- execute AI-generated commands

## Process Teardown

A command is torn down at its deadline, and whenever its direct process has exited while other processes of its group are still running. On POSIX systems teardown is graceful: zentinel sends SIGTERM to the command's process group, gives it 1000 ms to exit, and then sends SIGKILL to whatever is left. A command that cleans up on SIGTERM can do so; in particular a nested zentinel (a CLI doctest that runs `zentinel run`) ends its own commands' process groups, which the outer group signal does not reach. A group that is already empty is sent nothing.

zentinel handles SIGTERM exactly like SIGINT and SIGHUP: it sends SIGTERM to every running command's process group, waits up to 500 ms for them to exit (less than the 1000 ms a parent zentinel grants, so a nested zentinel finishes inside its parent's grace), sends SIGKILL to what remains, and then terminates by the signal it received, so its exit status is the conventional one (`docs/CLI_SPEC.md`, Exit Codes). From the moment the signal arrives no further command is started, and no result is recorded for a command that was running: its end may only show the interrupt. A signal zentinel's parent set to be ignored stays ignored.

What teardown reaches, by platform:

- **Linux.** Every process in the command's process group. A descendant that left the group (`setsid`, a daemonizing server) is not reached by the group signal, but zentinel is a child subreaper (`PR_SET_CHILD_SUBREAPER`), so once its own parent exits such a descendant becomes zentinel's child instead of init's. zentinel ends all such descendants (SIGTERM, 1000 ms, SIGKILL, also to any group they lead) whenever no command is running: with `--jobs 1` right after the command that left it, with more jobs at the next moment no command is running, and at the latest when the run's last command ends. An interrupt also ends them. zentinel does not take the role when it already has a child as it starts: a process keeps its children across `exec`, so in `server & exec zentinel run` (a wrapper script, a container entrypoint) the server is zentinel's child, does not belong to any test command, and could not be told from an escaped descendant later. It is never signalled. Without the role, for this reason or because the kernel refuses it, escaped descendants outlive the command as on the other POSIX systems.
- **macOS and other POSIX systems.** Every process in the command's process group. A descendant that left the group is not reached and can outlive the command and zentinel.
- **Windows.** Each command runs in its own Job Object, which every process it starts joins and cannot leave. Teardown ends the whole job at once (`TerminateJobObject`); Windows has no counterpart to SIGTERM, so there is no grace period. The job is created with kill-on-close, so the command's processes also end when zentinel itself dies, including on Ctrl-C. The deadline bounds the wait for the command's exit status even after it closed its output, and a descendant holding the output open cannot stretch the command either. If Windows refuses a job (zentinel itself runs in a job that forbids nested ones), teardown reaches the direct process only. A process that ends by an exception (an exit status of `0xC0000000` or above, such as an access violation) is reported as ending abnormally, not as exiting with the low byte of that status.

## Command Execution Policy

Required command representation:

```text
argv array + cwd + environment policy
```

Config starts with string commands for UX, but zentinel must parse those strings into argv and execute the argv directly. Phase 1 must not use an implicit shell for configured test commands.

The command parser must support only the grammar documented in `docs/CONFIG_SPEC.md`. Unsupported shell syntax is a config error, not a best-effort execution request.

Generated same-file selected commands are authorized only by `docs/TEST_SELECTION.md`. They are built from normalized project-relative Zig source paths, rendered with quoting when path bytes need it, parsed or constructed into argv without a shell, and must pass unmutated preflight evidence before mutant execution can use them for classification. If zentinel cannot construct valid argv for a generated selected command, it must fall back to configured commands and record visible selection-preflight evidence.

Reports must record:

- original command string
- parsed argv
- cwd label
- environment policy label
- whether shell execution was used, which must be `false` for stable Phase 1 behavior
- phase label (`baseline`, `selection_preflight`, or `mutant`)

## Workspace Policy

Sandbox workspaces must live under a deterministic zentinel-controlled temp/cache location, such as:

```text
.zig-cache/zentinel/workspaces/
```

Rules:

- workspace paths are not included raw in stable snapshots
- workspaces are content-isolated by mutant/run identifier
- every `run` keeps its workspaces in one run container, `.zig-cache/zentinel/workspaces/<run_id>/`, and holds an exclusive OS file lock on `.zig-cache/zentinel/workspaces/<run_id>.lock` from before the container exists until after it is removed. At start, a run removes the `run_*` containers of runs that ended without cleaning up (SIGINT, a crash, SIGKILL): those whose lock it can take, and those with no lock file at all. A container whose lock another process holds belongs to a run in progress and is never touched, so two runs in one project (two shells, two CI jobs) do not delete each other's workspaces. Where the filesystem does not support file locks, a run still uses and removes its own container but cannot tell another run's container is abandoned, and leaves it in place. `doctest` keeps its workspaces in containers of the same kind, `.zig-cache/zentinel/doctest/<run_id>/`, with the same lock and the same removal of what interrupted doctest runs left behind
- concurrent workers use distinct writable workspace directories
- local `.zig-cache` and `zig-out` writes are isolated or namespaced per worker or mutant
- shared Zig compiler cache use is allowed only for content-addressed cache entries that cannot be corrupted by concurrent writes
- cleanup failures are warnings unless they risk source corruption
- patch application validates original text before replacement
- workspace, scratch, report, cache, config, and documentation paths are checked with the shared project-root containment guard before filesystem access; `cache.directory` is rejected at config load when absolute or containing `..`, and a cache directory reached through an escaping symlink gets no result store, because the store prunes (deletes) entries there
- a workspace copy reproduces the project's regular files, its directories (an empty directory exists in the copy too) and every symlink whose target is relative and, resolved from the link's own directory, stays inside the project root; such a link is recreated verbatim and so points at the corresponding entry of the copy
- a workspace copy leaves out: directories named `.zig-cache`, `zig-out` or `.git` at any depth; symlinks with an absolute target (from a copy they would still point at the original location, which for a target inside the project is the developer's working tree); relative symlinks whose target lies outside the project root (from the copy's location they would resolve elsewhere); entries that are not regular files, directories or symlinks; zentinel's own outputs (`cache.directory`, `report.output_dir`, an explicit `--output` file and its `<output>.<hex digits>.tmp` temporary files); and files and directories that zentinel's process may not read. Each unreadable entry is named on stderr (`warning: <path> is not readable; it is left out of every workspace copy`, at most 12, then a count); a test that needs one then fails the baseline. A discovered source that cannot be read, or a directory holding one, is not left out: `run` stops with `ZNTL_SOURCE_READ_FAILED` (exit `2`) naming it
- a run copies the project once, at its start, into `.zig-cache/zentinel/workspaces/<run_id>/snapshot`, and builds every workspace of the run from that snapshot, so an edit made during the run reaches none of them. The copy opens every directory and file through its parent directory without following a symlink, and keeps each file's permissions. A mutant's patched file is written as a new file with the copy's permissions and renamed over it, never opened for writing, so a read-only source is mutated like any other and keeps its executable bit
- the baseline runs in an unmutated workspace copy (`.zig-cache/zentinel/workspaces/<run_id>/baseline`), and each selection preflight in a fresh one (`.../<run_id>/preflight`, removed after it), never in the project root, so the developer's tree receives no test side effects and a test that depends on something a copy lacks fails the baseline instead of failing in every mutant workspace and being counted as a kill. When a baseline command fails in the copy, zentinel runs that one command once more in the project root; if it passes there, stderr says so and lists what the copy left out. The report and the exit code (`3`) are those of a failed baseline either way
- the result-cache key is the digest of the run's snapshot, computed while copying it, so it covers exactly what a copy reproduces: file contents and executable bits, symlink targets and empty directories
- workspaces are created only under the real `.zig-cache/zentinel/workspaces` of the project: when a component of that path is a symlink leading outside the project root, `run` stops with `ZNTL_SANDBOX_CREATE_FAILED` (exit `4`) before any command runs, and neither creates nor deletes anything through the link
- a workspace is a copy of the project root alone; a build input the package reads from `..` (a `build.zig.zon` path dependency, a `b.path("../x")`) reaches it only through `project.workspace_siblings`, as a relative symlink placed in the run container beside the workspaces, never by copying the sibling and never by widening the copy to the parent tree. The sibling is read through the link; the workspace's own `.zig-cache` and `zig-out` stay inside the workspace. `check` and `run` refuse an entry that is not present beside the project root. A sibling is therefore read live, not from the run's snapshot: the result-cache key covers all of it but `.git` and `.zig-cache`, and a run during which it changes stores no results (docs/PERFORMANCE_STRATEGY.md)

No two workers may write the same local cache, output, or temporary build artifact path. This includes `.zig-cache/`, `zig-out/`, generated doctest workspaces, and mutation runner scratch files.

## Allocator Mutation Boundary

Allocator-path mutators are high risk because they can crash the test runner or harness if they rewrite zentinel's own allocation path instead of the target project path.

Rules:

- allocator mutators may target only fixture-controlled code or target modules that receive an injected allocator wrapper explicitly
- the zentinel runner allocator, harness allocator, global allocator setup, and report writer allocator are forbidden mutation targets
- target modules must operate on allocator wrappers passed through the sandboxed command or fixture, not on hidden global state
- allocator failure evidence belongs to the target command evidence in the mutant report, never to runner or harness crash handling
- a crash in zentinel's runner or harness is an internal error, not a killed mutant

## Symlink Policy

Mutation targets must resolve inside the project root.

Allowed:

- ordinary in-tree files and directories
- recreating, inside a workspace copy, an in-tree symlink that stays inside the project (see Workspace Policy); the patched write still refuses any symlinked path component, so such a link can never redirect a mutation

Forbidden:

- mutating a symlink target outside the project root
- using symlink traversal to write outside the sandbox
- using symlink traversal to read config, docs, reports, workspaces, scratch files, or report outputs outside the project root

The containment guard refuses any symlinked path component (intermediate directory or final file) by no-follow-stat'ing each path prefix before a root-relative read or write (`config.outputPathHasSymlink` / `config.pathEscapesRoot`). The config file and `project.root` are the exception on the read side: a symlinked component there is resolved, and the path is accepted when every such link resolves inside the selected root's real path (`config.readPathEscapesRoot`), so a `zentinel.toml` that links to `ci/zentinel.toml` is read while one that links outside, or a dangling link, is refused. Nothing is ever written through such a link.

TOCTOU residue (Phase-1 limitation): this is a check-then-write guard, not an atomic open. A component verified here as a non-symlink could in principle be replaced with a symlink between the check and the subsequent write, which would then follow it. Phase 1 does not close that window — it does not rewrite the write path to use `openat`/`O_NOFOLLOW`. The guard's purpose is to defeat a *statically* planted in-tree symlink in an untrusted checkout, which is the realistic threat for a local mutation run; a live concurrent attacker on the same filesystem is out of scope for Phase 1.

## Environment Policy

Default runner environment must be minimal and deterministic:

- preserve only variables needed for Zig execution and local tool discovery
- normalize locale-related behavior with fixed `LC_ALL=C` and `LANG=C` unless the platform requires omitting them
- omit secrets from reports
- never include full environment in AI context

The default minimal environment allowlist is exactly `PATH`, `HOME`, `TMPDIR`, `ZIG_GLOBAL_CACHE_DIR`, `ZIG_LOCAL_CACHE_DIR`, `LC_ALL`, and `LANG`. If a variable is absent on the host, zentinel omits it rather than synthesizing a host-specific value; `LC_ALL` and `LANG` are always forced to `C` regardless of the inherited values.

On Windows the allowlist additionally holds `PATHEXT`, and nothing else differs. Windows resolves a bare command name to a file through `PATHEXT` (`zig` to `zig.exe`), and the lookup reads the environment of the process doing the spawning. A test command started without it can itself start nothing by name, however complete its `PATH`: a nested `zentinel` reports `ZNTL_ZIG_NOT_FOUND`, and a build step that runs `git` fails. On other platforms `PATHEXT` is not copied even when the host sets it. Any further variable a Windows suite depends on (`SystemRoot`, `TEMP`, `LOCALAPPDATA`) is named under `test.env_passthrough`.

`ZENTINEL_DOCTEST_ACTIVE`, the marker a doctest sets on every process it starts (docs/DOCTEST_SPEC.md), is copied too whenever zentinel itself was started with it. A CLI doctest that runs `zentinel run` thereby hands the marker to that run's baseline and mutant commands, and a suite that runs `zentinel doctest` refuses to start instead of recursing. Outside a doctest the variable is absent, nothing is synthesized, and an ordinary run's environment is unchanged.

This is implemented, not aspirational: the run command builds the allowlist with `runner.minimalEnviron` from the parent environment and passes it as the child `environ_map` for every baseline and mutant test command, and for the `zig version` discovery probe, which also runs in the effective project root (`src/cli.zig`, docs/ZIG_VERSION_POLICY.md). Because the executor actually restricts the environment to this allowlist, the `environment_policy = "minimal"` recorded in each command result is truthful — the full developer environment is not inherited. Phase 1 still cannot apply OS-level sandboxing (process isolation, filesystem jails); the minimal environment is the environment guarantee it does make.

`test.env_passthrough` (docs/CONFIG_SPEC.md) names further parent variables to copy, by name only: a project whose suite needs a database connection string declares its NAME there, and `runner.minimalEnviron` copies it exactly as it copies the allowlist (present in the parent: copied; absent: omitted; `ZIG_LOCAL_CACHE_DIR` never overridden). The default stays the bare allowlist, and every copied value enters the report's `environment_hash`, so a run with a different passthrough set never shares a result-cache key with one without it.

## Output Bounds

Command output excerpts are bounded to 4096 bytes per stream. The bound applies independently to normalized stdout and stderr excerpts before report writing or AI context construction. A longer stream's excerpt keeps its beginning and its end with one `[zentinel: N bytes omitted]` line between them, all within the bound (`docs/REPORT_FORMAT.md`, Command Evidence). Full unbounded command output must not be persisted in report v1 or sent to AI providers. The capture itself (at most 1 MiB per stream) is freed as soon as the command is classified, so only the excerpts stay in memory for the rest of the run: a run's peak memory depends on how many commands run at once (`--jobs`), not on how many it runs in total.

## AI Security Boundary

AI providers receive only privacy-filtered context from registered AI context schemas such as `docs/AI_CONTEXT_SCHEMA.md` for mutation AI and `docs/DOCTEST_AI_INTEGRATION.md` for doctest AI.

AI must not receive:

- full environment variables
- arbitrary files
- sandbox paths with user home directories
- command output beyond bounded excerpts
- secrets matching redaction patterns

AI output must never become a command to execute.

## Security Regression Tests

Future tasks must add tests for:

- patch cannot write outside project root
- symlink escape is rejected
- read-side symlink escape is rejected for docs, config, and AI report inputs
- command timeout is enforced, including for a command that closes its output pipes
- a command ends with its direct process, even when a descendant keeps writing to its output
- teardown sends SIGTERM before SIGKILL, zentinel handles SIGTERM like SIGINT, and a nested zentinel ends its own commands' process trees
- on Linux, a descendant that left its command's process group is ended once no command runs
- output beyond the capture bound truncates the capture and never changes the command's status
- output excerpts are bounded
- a command's captured output is released once it is classified, so a run's peak memory does not grow with every command's output
- secret-like environment content is not included in AI context
- original source tree remains unchanged after mutant execution
- the baseline runs in an unmutated workspace copy and leaves no test side effects in the project root
- a workspace copy reproduces in-project symlinks and empty directories, and a test that passes only outside a copy stops the run instead of killing every mutant
