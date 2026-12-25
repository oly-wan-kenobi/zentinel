# CLI Specification

zentinel CLI output should be concise, compiler-native, and deterministic where possible.

## Command Overview

```text
zentinel --help
zentinel version
zentinel init
zentinel check
zentinel list-mutants
zentinel run
zentinel doctest
zentinel doctest explain <case-ref>
zentinel doctest suggest <doc-path>
zentinel doctest review-snapshot <case-ref>
zentinel doctest suggest-missing [--file <doc-path>]
zentinel doctest explain-survivor <survivor-ref>
zentinel explain <mutant-ref>
zentinel suggest <mutant-ref>
zentinel review-tests
```

Phase 0 implements the CLI shell incrementally:

- task 001 implements `--help`, `version`, `init`, and `init --force`
- task 002 adds config-aware `init --test-command` and `init --backend <ast>`
- task 005 adds `check`

Every command listed in `--help` is implemented. The frozen Phase 0 `dispatch` shell owns only `--help`, `version`, and `init`; the project commands (`check`, `run`, `list-mutants`, `doctest`) and the advisory AI commands are handled by the routing layer, so none of them is a "not implemented" roadmap stub anymore. A command that is not recognized fails deterministically with exit code `2` and `ZNTL_CLI_UNKNOWN_COMMAND`. The `ZNTL_CLI_COMMAND_NOT_IMPLEMENTED` code is reserved in the error taxonomy (docs/ERROR_CODES.md) for a future roadmap command added before its handler lands; no shipped command returns it.

## External Zig binary requirement

zentinel embeds the `std.zig.Ast` parser and the `std.zig.AstGen` lowering pass, so mutant *generation* never shells out to `zig`. The external `zig` binary is only needed to compile and run code. Each command falls into exactly one of three groups; a new command MUST be placed in one of them explicitly (this is the authoritative list — `FAILURE_MODES.md` F-001 references it):

- **Require the external `zig` binary** — the command aborts before project analysis when `zig` is absent or its version is outside the pinned `0.17.1` policy:
  - `check` — exits `2` with `ZNTL_ZIG_NOT_FOUND` before analysis; reporting the discovered Zig's compatibility is the command's whole job.
  - `run` — pre-flights the Zig version gate (`zig_version.fatalStatusLine`) before mutating, because it compiles and runs the test suite.
  - `doctest` and `doctest --mutate` — pre-flight the same gate, because they compile and run extracted documentation code.
- **Discover `zig` but never fatal on it** — informational status only; the command always proceeds and its exit code is independent of Zig:
  - `version` — prints the discovered-Zig status as non-fatal environment info on stderr and still exits `0`.
  - the advisory AI commands `explain`, `suggest`, `review-tests`, and the doctest AI subcommands (`doctest explain` / `suggest` / `review-snapshot` / `suggest-missing` / `explain-survivor`) — use the discovered Zig only as a `supported`/`unknown` label.
- **Do not use the external `zig` binary at all**:
  - `list-mutants` — the stable `ast` backend generates candidates with the embedded `std.zig.Ast` parser and filters uncompilable ones with the embedded `std.zig.AstGen` (`docs/MUTATOR_SPEC.md` "Uncompilable candidates"); it never invokes `zig`, so it runs even when no `zig` is on `PATH`. The one exception is the experimental `zir` backend (`--backend zir`, or `backend.default = "zir"`): its source mapping is coupled to the pinned compiler, so it discovers `zig` and declines with `ZNTL_ZIG_NOT_FOUND` / `ZNTL_ZIG_UNSUPPORTED_VERSION` (exit `2`) when the toolchain is missing or not the pinned release. See `docs/ZIR_BACKEND.md`.
  - `init` — writes `zentinel.toml`; no Zig is involved.

## Global Options

```text
--config <path>
--root <path>
--no-color
```

Global options parse before command dispatch. Unknown options fail with exit code `2` and `ZNTL_CLI_INVALID_OPTION`; that includes an unknown short option such as `-x` (anything beginning with `-` is an option, never a command name). `-h` is the short form of `--help` at the top level and after a command.

An option that takes a value never takes an argument that looks like an option (one that begins with `-` and is longer than a bare `-`) as that value. This holds for `--config` and `--root` wherever they are written and for every value-taking option of every command: `zentinel run --config --quiet` and `zentinel init --name -h` fail with exit code `2` and `ZNTL_CLI_INVALID_OPTION` (`--config: missing option value`) instead of reading a config file named `--quiet` or printing help, and a `-h`/`--help` in such a value position is not a help request. Write `./-name` for a path that begins with `-`. `run --jobs -1` is reported as not a positive integer. An unknown option after `run` or `list-mutants` is named in the error (`unknown list-mutants option: --frob`); an unknown `doctest` subcommand or bare argument is `unknown doctest subcommand or option`.

| Option | Applies to | Notes |
| --- | --- | --- |
| `--no-color` | every command | zentinel output carries no ANSI color, so the flag changes nothing; it is accepted before the command and after it (`init`, `version`, `check`, `run`, `list-mutants`, `doctest`) so scripts can pass it uniformly. |
| `--config <path>` | `check`, `run`, `list-mutants`, `doctest`, and the advisory AI commands | Path of the config file, relative to the selected root. It must stay inside the selected root (`..` segments, an absolute path, a leading `\`, a drive prefix such as `C:` — drive-relative `C:ci.toml` included — and a symlink leading outside are refused; `docs/CONFIG_SPEC.md`, Validation Rules). A symlink that resolves inside the selected root is followed, for `--config` and for the default `zentinel.toml` alike; when the default `zentinel.toml` is a symlink leading outside, the error is `ZNTL_CONFIG_IO_FAILED` naming that file, not `--config`. |
| `--root <path>` | `check`, `run`, `list-mutants`, `doctest`, and the advisory AI commands | The selected root: the directory the config path and `project.root` are resolved against. Default: the current directory. Any spelling that names an existing directory is accepted (relative, absolute, with `..`, or a symlink). |

Placement and repetition:

- `--config` and `--root` may be written before the command (`zentinel --config ci.toml run`) or, for `check`, `run` and `list-mutants`, after it (`zentinel run --config ci.toml`). Both spellings mean the same thing.
- Each may be given at most once. A repeat on either side of the command, or the same option on both sides, fails with exit code `2` and `ZNTL_CLI_INVALID_OPTION` — never a silent last-one-wins.
- A command that does not own them (`init`, `version`) rejects them with `ZNTL_CLI_INVALID_OPTION`.
- Without a command (`zentinel --config ci.toml`) they fail with exit code `2` and `ZNTL_CLI_INVALID_OPTION` (`--config: given without a command`) instead of printing help and exiting `0`; `zentinel --config ci.toml --help` still prints help.
- A `--root` that is empty or cannot be opened fails with exit code `2` and `ZNTL_CLI_INVALID_OPTION` (`--root: could not open <path>: <reason>`) for every command, before any config is read.

`--verbose` and `--quiet` are **not** global options: they are command-local to `zentinel run` (parsed after the subcommand, e.g. `zentinel run --verbose`) and select the text-report verbosity; `--quiet` additionally suppresses the per-mutant progress lines on stderr. They must not change deterministic JSON fields or hide errors/required evidence. See the `run` section below.

`--format` is not a global option in v1. It is command-local where documented, such as `zentinel doctest --format <text|json>`. `doctest` output is `text` or `json` only; streaming `jsonl` and `junit` are mutation-run report formats, not doctest formats. Mutation runs use `--report <text|json|jsonl|junit>` to avoid ambiguity.

## Exit Codes

| Code | Meaning |
| --- | --- |
| `0` | Command completed successfully. |
| `1` | Deterministic command completed but found failing evidence, including mutation survivors under fail-on-survivors or doctest failures. |
| `2` | CLI usage or config error. |
| `3` | Baseline tests failed. |
| `4` | Internal zentinel error or invalid mutant generation. |

For `zentinel run`, a completed run's exit code is decided by the report summary alone:

- `4` when at least one mutant is `invalid` (zentinel could not generate or apply it). This applies with or without `--fail-on-survivors` and outranks `1`: a run that could not judge every mutant must not read as a clean result. The report is still written, and one `error:` line on stderr names the count.
- `1` when `--fail-on-survivors` is set and at least one mutant `survived`.
- `0` otherwise. `timeout`, `compile_error`, `compiler_crash`, and `skipped` mutants never change the exit code: a timeout is a detected mutant, and a mutant that does not compile is not evidence about the tests either way. They are counted in the JSON `summary` and named in the text summary line.

A run that can only be empty does not complete: when `project.include`/`project.exclude` select no source file (`ZNTL_PROJECT_NO_SOURCES`) or `--mutant` names no mutant of the run (`ZNTL_CLI_INVALID_OPTION`), `run` exits `2` before the baseline. A run whose selection is legitimately empty completes with `0 mutants` and exit code `0`: a diff scope that matches no eligible source (`ZNTL_DIFF_SCOPE_EMPTY`), an enabled `--operator` with no site in the sources, or sources with no mutation site at all.

On SIGINT (Ctrl-C), SIGTERM or SIGHUP, zentinel ends every running test command's process tree and then terminates by the signal it received, so a shell reports the conventional status: `130` for SIGINT, `143` for SIGTERM, `129` for SIGHUP. No report is written for the interrupted run, no further test command is started, and a command the signal ended is not reported as a result. See `docs/SANDBOX_SECURITY.md`, Process Teardown.

An error no command handles ends the process with exit code `4` and exactly one stderr line, `error[ZNTL_INTERNAL_INVARIANT]: unhandled error: <name>` (or `...: out of memory`), never a Zig error trace. A failed write to stdout is reported as `error: could not write to stdout: <reason>` with the same exit code; when the reader simply closed the pipe (`zentinel list-mutants | head -1`) nothing is printed.

AI-only commands never have their own exit code. An AI failure is a
usage/advisory failure — it never alters a deterministic report — so it exits `2`
(the CLI usage code) and is distinguished only by its `ZNTL_AI_*` stderr token
(for example `ZNTL_AI_PROVIDER_NOT_ALLOWED` or `ZNTL_AI_RESPONSE_INVALID`).

## `--help`

```text
zentinel - Zig-native mutation testing

Usage:
  zentinel <command> [options]

Commands:
  init           create zentinel.toml
  version        print version information
  check          validate config and environment
  list-mutants   list generated mutants without running tests
  run            run mutation testing
  doctest        validate executable documentation
  explain        explain one mutant using advisory AI
  suggest        suggest tests for one mutant using advisory AI
  review-tests   review survivors using advisory AI

Doctest subcommands (advisory AI is opt-in):
  doctest explain <case-ref>            explain a failing doctest case
  doctest suggest <doc-path>            suggest examples for a doc
  doctest review-snapshot <case-ref>    review snapshot differences
  doctest suggest-missing [--file ...]  list public docs needing examples
  doctest explain-survivor <ref>        explain a mutation-aware survivor
  doctest --mutate --file <doc-path>    run the mutation-aware doctest pass

Report formats:
  run --report <text|json|jsonl|junit>
  doctest --format <text|json>

Run 'zentinel <command> --help' for command-specific options.
```

Help output is snapshot-tested and lists the doctest subcommands and report formats so `--help` agrees with the implemented CLI surface.

## Per-command `--help`

Every command with a documented option surface — `run`, `init`, `check`, `list-mutants`, `doctest`, `explain`, `suggest`, `review-tests`, and `version` — accepts `--help` (or `-h`) after the command name. It prints that command's usage block to stdout and exits `0`. Each block contains a one-line description, a usage line, and the command's options with one-line explanations; option lists mirror the owning parsers exactly, so a flag must exist in the parser before it is documented in help.

A help request anywhere after the command name takes precedence over option parsing, so `zentinel run --report json --help` prints help instead of running and `zentinel run --help` never fails with `ZNTL_CLI_INVALID_OPTION`. The one exception is a help token where an option of `init`, `check`, `run` or `list-mutants` expects its value (`init --name -h`): that is the option's missing value (Global Options above). Per-command help is deterministic plain text (no ANSI) and is routed before config loading, so it works without a `zentinel.toml`. An unknown command keeps its deterministic `ZNTL_CLI_UNKNOWN_COMMAND` failure even when `--help` follows it.

## `version`

```bash cli
zentinel version
```

```text output
zentinel 0.1.0
zig 0.17.1
```

The second line names the Zig that `zig version` reports on `PATH` (probed with the minimal command environment, see `docs/ZIG_VERSION_POLICY.md`), not the pinned version: `zig 0.17.1` when it is the pinned release, `zig 0.17.0 (zentinel requires 0.17.1)` when it is another one, and `zig unavailable (zentinel requires 0.17.1)` when no version could be read. `zentinel version` reports discovered Zig status as environment information, while `zentinel check` treats unsupported or missing Zig as a fatal environment validation failure.

When Zig is missing, `zentinel version` exits `0`, prints the zentinel version and the `zig unavailable` line on stdout, and reports `ZNTL_ZIG_NOT_FOUND` on stderr because Zig is not required to print the tool version. When Zig is unsupported, `zentinel version` still exits `0` and reports `ZNTL_ZIG_UNSUPPORTED_VERSION` with detected and required versions on stderr.

When Zig is missing, `zentinel check` exits `2` with `ZNTL_ZIG_NOT_FOUND`. When Zig is unsupported, `zentinel check` exits `2` with `ZNTL_ZIG_UNSUPPORTED_VERSION`.

`version` takes no argument. Anything after it other than `--no-color` (`zentinel version extra`, `zentinel version --frobnicate`), and a leading `--config`/`--root`, fails with exit code `2` and `ZNTL_CLI_INVALID_OPTION` instead of being ignored.

## `init`

Creates `zentinel.toml` in the project root.

Default output:

```text
created zentinel.toml
```

If the file exists, fail unless `--force` is provided.

Options:

```text
--force
--name <name>
--test-command <command>
--backend <ast>
--no-color
```

`--name`, `--test-command` and `--backend` may each be given at most once; a repeat fails with exit code `2` and `ZNTL_CLI_INVALID_OPTION`.

`--force` is part of the initial CLI shell. `--test-command` and `--backend <ast>` are implemented after the config parser exists so their output can be validated against `docs/CONFIG_SPEC.md`. Before task 002, task 001 may reject those two options with `ZNTL_CLI_INVALID_OPTION`.

The generated `[project] name` is inferred rather than hardcoded. Precedence:

1. an explicit `--name <name>`;
2. the top-level `.name` field of `build.zig.zon` in the project root, recognizing the forms Zig writes (`.name = .foo`, `.name = .@"foo"`, and the legacy `.name = "foo"`); the zon read is best-effort and lexical, never a dependency on zon validity, but it skips comments and string literals and ignores a `.name` nested in another struct (a dependency's name is not the project's);
3. the project root directory's basename;
4. the template default `"example"`, used only when none of the above yields a usable name.

A candidate name is usable when it is non-empty and holds no `"` and no control bytes. An inferred candidate that fails the constraint falls through to the next source; an explicit `--name` that fails it is rejected with exit code `2` and `ZNTL_CLI_INVALID_OPTION`, and no config is written.

`--test-command` must be a command `zentinel check` accepts: valid in the shell-free grammar of `docs/CONFIG_SPEC.md` (so not empty, not blank, and free of pipes, redirects and `NAME=value` prefixes) and free of control bytes. Anything else is rejected with exit code `2` and `ZNTL_CLI_INVALID_OPTION`, and no config is written.

`init` never writes a config the next command rejects:

- the name and the command are written as TOML basic strings with `\` and `"` escaped, so a name such as `my\proj` or a command such as `zig test 'src/a\ b.zig'` reads back as exactly the given value;
- the rendered file is validated with the config loader and the command grammar before it is written; a rendering that does not validate is an internal error (exit code `4`, `ZNTL_INTERNAL_INVARIANT`) and nothing is written;
- `created zentinel.toml` is printed only after the file was written. A write that fails (`zentinel.toml` is a directory, the project root is not writable) exits `2` with `ZNTL_CONFIG_IO_FAILED`, and a `zentinel.toml` that is a symlink is refused (`init` never writes through a symlink, even one that stays inside the project root, although the other commands read a config through one), in both cases without the success line.

`init` must not enable AI or experimental backends by default.

## `check`

Validates:

- config file
- Zig version policy
- test commands
- include/exclude globs
- report output directory
- what only the filesystem can answer: `project.root` names a directory that can be opened, `report.output_dir` does not leave the project root through a symlink and does not name or sit below an existing file, no report file `run` writes there (`report.json` and each `report.formats` artifact) is an existing directory, and every `project.workspace_siblings` entry exists

It does not generate or run mutants. `check` passes only a config `run` and `list-mutants` accept: a config that those commands refuse must fail `check` with the same code.

`check` takes only the global options `--config <path>`, `--root <path>` and `--no-color`, before or after the command name. Any other option and any positional argument (`zentinel check --frobnicate`, `zentinel check bogus`) fails with exit code `2` and `ZNTL_CLI_INVALID_OPTION` instead of being ignored.

A config that exists but cannot be read — it is a directory, it is unreadable, or it is larger than the 1 MiB config limit — fails with `ZNTL_CONFIG_IO_FAILED`, not `ZNTL_CONFIG_NOT_FOUND`. Every command that loads the config reports these the same way, and every config diagnostic names the config path, the line and the key (`docs/CONFIG_SPEC.md`, Validation Rules), including the ones `check` and `run` make after loading (a test command the grammar rejects, a missing workspace sibling, a `project.root` that cannot be opened).

## `list-mutants`

Generates candidates and prints them without executing tests.

Useful options:

```text
--backend <ast|zir>
--operator <name>
--format <text|json>
--config <path>
--root <path>
--no-color
```

Each value-taking option may be given at most once; a repeat fails with exit code `2` and `ZNTL_CLI_INVALID_OPTION`.

`--operator <name>` must name an operator the selection can produce. An unknown name, a preview operator (documented in `docs/MUTATOR_SPEC.md` but not emitted yet) and a stable operator that `[mutators] enabled` does not include all fail with exit code `2` and `ZNTL_CLI_INVALID_OPTION`; none of them is reported as `0 mutants` with exit code `0`. The same rule applies to `run --operator`.

The text listing is one line per mutant followed by the count line. Line breaks and other control characters in a file name, an original or a replacement are written as escapes (`\n`, `\r`, `\t`, `\xNN`, `\u{NN}` for a C1 control), and bytes that are not valid UTF-8 as U+FFFD, exactly as in the text report (`docs/REPORT_FORMAT.md`, Text Output Style), so a multi-line original (an `errdefer` block) cannot break the line-oriented format. `--format json` carries the exact text, with only bytes that are not valid UTF-8 replaced by U+FFFD (`docs/REPORT_FORMAT.md`, Text Encoding).

Source discovery opens only directories that can hold an eligible file: a directory `project.exclude` covers, or that no `project.include` pattern reaches, is never read. A directory that may hold eligible sources and cannot be read fails `list-mutants` and `run` with exit code `2` and `ZNTL_SOURCE_READ_FAILED` naming it; it is never skipped silently.

Experimental backends require explicit opt-in.

`list-mutants --backend zir` selects the experimental ZIR backend; `--backend ast` remains the stable path. Without `--backend`, the listing uses `backend.default` from the config. Passing `--backend zir` is itself the explicit opt-in; `backend.default = "zir"` additionally requires `backend.experimental` to list `zir` (`docs/CONFIG_SPEC.md`). (The `air` backend was retired: AIR-level mutation mapping is infeasible without Zig's `Sema` stage.)

`--backend` is **`list-mutants`-only**. `--backend zir` does **real ZIR lowering for every binary-operator mutation** (task 056, Phases 1-3): it lowers each source file to ZIR via `std.zig.AstGen` and recognizes `equality_swap`/`comparison_boundary` (from `cmp_*`), `logical_and_or` (from `bool_br_and`/`bool_br_or`), and `arithmetic_add_sub`/`arithmetic_mul_div` (from `add`/`sub`/`mul`/`div`) sites, checked against the AST recognizers by the differential oracle; every other operator and every AstGen-injected operator is an out-of-report diagnostic, never a mutant. The ZIR listing honors the same selection as the stable one (`[mutators] enabled` and `--operator`). It is never silently shorter than the stable listing: a site the AST backend lists that ZIR did not recover, and a file AstGen rejects (which then contributes no ZIR candidates), are each reported as a diagnostic (`docs/ZIR_BACKEND.md`). The remaining operators are AST-only **by principle**: literal mutations (`boolean_literal`, `integer_literal_boundary`) lower to operand refs (no instruction), and control-flow ones (`error_catch_unreachable`, `optional_orelse_unreachable`, `errdefer_remove`, `loop_boundary`) desugar into multi-instruction patterns the AST node recognizes more cleanly. ZIR is `experimental`, opt-in, and affects only the `list-mutants` listing — never `run`.

## `run`

Runs mutation testing.

Useful options:

```text
--config <path>
--root <path>
--operator <name>
--mutant <id>
--mode <Debug|ReleaseSafe|ReleaseFast|ReleaseSmall>
--jobs <n>
--fail-on-survivors
--report <text|json|jsonl|junit>
--output <path>
--no-cache
--changed-only
--diff <ref>
--scope-files <list>
--verbose
--quiet
```

`--verbose` and `--quiet` are command-local to `run` and select the text-report verbosity (`--quiet` prints only the compact summary; `--verbose` lists every mutant). They are mutually exclusive, affect only text rendering and stderr progress, and never change the canonical JSON. They are parsed after the `run` subcommand (`zentinel run --verbose`), not as leading global options.

### Run progress

`run` prints one progress line per mutant to **stderr** as each result completes:

```text
[3/12] killed arithmetic_add_sub src/foo.zig:42
```

The fields are the completion counter over the total mutant count, the mutant's primary-mode status as classified in the parallel mutant phase, its operator, and its `file:line` location. Progress lines:

- go to stderr only; stdout stays reserved for the selected `--report` rendering, byte-for-byte unchanged by progress;
- are emitted in completion order — under `--jobs > 1` the counter reflects whichever mutant finished, while report ordering stays deterministic and index-addressed;
- are suppressed by `--quiet`;
- are plain text: no ANSI, no spinner, no terminal-width or TTY behavior. The operator and the file name are escaped like the text report's values (`docs/REPORT_FORMAT.md`, Text Output Style), so a file name holding a newline or an escape sequence stays on its line and cannot drive the terminal;
- are advisory output, never part of any report, exit code, or `--output` artifact.

`run` always uses the stable AST backend and does **not** accept `--backend`: `zentinel run --backend <...>` is rejected deterministically with exit code `2` and a clear message that `--backend` is `list-mutants`-only (it is not a silently ignored no-op). The experimental ZIR backend never participates in a run.

## Run Options

A documented option must not be silently ignored; command dispatch must reject unsupported run options deterministically with exit code `2`.

| Option | Notes |
| --- | --- |
| `--config <path>` | Reuses the shared config-path parser; accepted before or after `run`, at most once. |
| `--root <path>` | The selected root; accepted before or after `run`, at most once. |
| `--operator <name>` | Filters candidates to one documented operator. The operator must be stable and enabled in `[mutators] enabled`; otherwise the run fails with exit code `2` and `ZNTL_CLI_INVALID_OPTION` (see `list-mutants`). |
| `--mutant <id>` | Runs one durable mutant ID (`m_...`, as `list-mutants` prints it) after candidate generation. An ID that names no mutant of the run, after `--operator` and the diff scope (a typo, or the display number a report shows), fails with exit code `2` and `ZNTL_CLI_INVALID_OPTION` naming it, before the baseline runs. |
| `--fail-on-survivors` | Changes the run command exit code to `1` when survivors are present. Only `survived` mutants count; see "Exit Codes" for the other statuses. |
| `--report <text|json|jsonl|junit>` | Selects the stdout report rendering. |
| `--output <path>` | Writes the **canonical JSON** report to the configured or explicit output path (this is the durable machine artifact that `--input-report` consumers read back). `--report` selects only the **stdout** rendering; it does not change the format written to `--output`. So `--output ci.json --report junit` writes canonical JSON to `ci.json` and prints JUnit to stdout. The file, and the temporary files of a write beside it (`<path>.<hex digits>.tmp`), are zentinel's output: never copied into a workspace and never part of the result-cache key. Any other file whose name extends the path (`report.txt` beside `--output report`) belongs to the project and is copied. |
| `--no-cache` | Disables zentinel result-cache reads and writes for the invocation; Zig build-cache isolation is handled by the runner and worker pool. |
| `--jobs <n>` | Overrides normalized `run.jobs` for the invocation. |
| `--mode <Debug|ReleaseSafe|ReleaseFast|ReleaseSmall>` | Overrides configured `zig.modes` for a single-mode run. The baseline also runs in that mode, so a suite that fails only in that mode is reported as `baseline_failed` (exit `3`), not as killed mutants. |
| `--changed-only` | Restricts the run to source files changed in the working tree relative to `HEAD`, derived from git, plus untracked files git does not ignore. |
| `--diff <ref>` | Restricts the run to source files changed relative to the given git ref (e.g. a branch or commit), plus untracked files git does not ignore. |
| `--scope-files <list>` | Restricts the run to an explicit comma-separated list of source files. Entries are project-relative and compared in canonical form, so `./src/a.zig` and `src/a.zig` name the same file. An entry that matches no eligible source file is announced with a stderr note. |

`--changed-only`, `--diff <ref>`, and `--scope-files <list>` are three mutually exclusive ways to derive a single diff scope. Combining any two of them is ambiguous (which base or list wins?) and is rejected deterministically with exit code `2`. When a derived scope matches no eligible source files, the run proceeds with 0 mutants and emits the advisory `ZNTL_DIFF_SCOPE_EMPTY` note on stderr; when changed files cannot be derived from git, it fails with `ZNTL_DIFF_SCOPE_FAILED` and exit code `2`, naming the git command and why it failed (its exit code and the first line git printed, a timeout after 10 s, or a listing over 64 MiB).

The git-derived scopes read file names exactly as git stores them (NUL-separated, never C-quoted), so a path with a space, a quote or a non-ASCII character stays in scope. A new file is part of a change before it is ever staged, so untracked files are included unless `.gitignore` (or another git exclude) covers them. Only an eligible file can be in scope, so git is asked only about `.zig` files outside `.zig-cache` and `zig-out` directories (pathspecs `:(glob)**/*.zig`, `:(exclude,glob)**/.zig-cache/**`, `:(exclude,glob)**/zig-out/**`): an untracked build cache with tens of thousands of files never reaches the listing.

`run` writes the canonical JSON report to `report.output_dir` (or `--output`), plus one artifact file per format listed in `report.formats` (`docs/CONFIG_SPEC.md`, Report Section). Each report file, and `cache.json`, is replaced atomically through a temporary file and a rename in the same directory, so a failed write (`error: could not write report to <path>: <reason>`, exit `2`) leaves the previous file whole (`docs/REPORT_FORMAT.md`, Report Types). `--report` selects only what is printed to stdout. When `backend.default` is not `ast`, `run` says on stderr that it uses the stable AST backend regardless.

Default text output emphasizes survivors and diagnostics, not percentages.

Explicit `--output <path>` inherits the same project-root restriction as `report.output_dir`; paths outside the project root are rejected unless a future policy explicitly allows them.

Every report path a run writes is checked before the baseline runs, not after the run when the report is written, so a destination that can never be written does not cost the results of every mutant. The checks are static (nothing is created or written) and exit `2`:

- An `--output` that is empty, leaves the project root, ends in a path separator, names an existing directory, or sits below an existing file is rejected with `ZNTL_CLI_INVALID_OPTION`. So is an `--output` that names a file the run also writes: a `report.formats` artifact in `report.output_dir` (`report.txt`, `report.jsonl`, `report.junit.xml`) or `cache.json` in `cache.directory`, compared in canonical form (`./out//report.txt` is `out/report.txt`) and without regard to case on Windows and macOS. Naming `report.json` in `report.output_dir` is allowed: with `--output`, `run` does not write that file.
- When the run writes into `report.output_dir` (always without `--output`; with it, only when `report.formats` lists a format other than `json`), a `report.output_dir` that leaves the project root through a symlink, names or sits below an existing file, or whose report file (`report.json`, or a listed artifact) is an existing directory is rejected with `ZNTL_CONFIG_INVALID_VALUE`, naming `report.output_dir`. `check` applies the same rule.

## AI Commands

AI commands require `ai.enabled = true` or explicit CLI opt-in:

```bash
zentinel explain 42 --input-report zig-out/zentinel/report.json --ai-provider stub
zentinel suggest m_01hr7p6h0v2fj3drdzt9k2a0xe --ai-provider stub
zentinel review-tests --input-report zig-out/zentinel/report.json
zentinel doctest explain dt_01hr7p6h0v2fj3drdzt9k2a0xe --ai-provider stub
zentinel doctest suggest docs/CLI_SPEC.md --ai-provider stub
zentinel doctest review-snapshot docs/CLI_SPEC.md:47:help-output --ai-provider stub
zentinel doctest suggest-missing --file docs/CLI_SPEC.md --ai-provider stub
zentinel doctest explain-survivor ds_01hr7p6h0v2fj3drdzt9k2a0xe --ai-provider stub
```

AI command-local options:

```text
--ai-provider <disabled|stub|local|remote>
--input-report <path>
```

`--ai-provider` is command-local to advisory AI commands. Passing `stub`, `local`, or `remote` is explicit CLI opt-in for that invocation. `remote` additionally requires normalized config to set `ai.remote_allowed = true`; otherwise command dispatch fails with `ZNTL_AI_PROVIDER_NOT_ALLOWED`. `disabled` is valid so tests and scripts can assert the disabled path deterministically.

Only the deterministic `stub` provider has an adapter in this version. Selecting `local` or `remote` (and, for `remote`, passing the `remote_allowed` check) fails with `ZNTL_AI_PROVIDER_UNAVAILABLE` and exit code `2` before the report is read; a mode without an adapter never answers with stub output. Every successful AI command names the active provider mode in one stderr line, `note: advisory AI provider: <mode>`, in both output formats. stdout carries only the advisory body, so `--format json` output stays a single JSON document.

AI commands load the config exactly like `check` and `run`. Without `--config`, an absent `zentinel.toml` keeps the defaults (AI disabled). A `zentinel.toml` that exists but is invalid or cannot be read is a config error with the config's own `ZNTL_CONFIG_*` code and exit code `2`: the config carries `ai.redact_patterns` and `ai.remote_allowed`, so an AI command never runs with a broken config silently replaced by defaults.

For mutation AI commands, `--input-report <path>` points to a deterministic mutation report and defaults, when omitted, to `<report.output_dir>/report.json` (`zig-out/zentinel/report.json` without a config or with the default `report.output_dir`): the canonical report `run` writes. A report `run` wrote elsewhere with `--output <path>` is named with `--input-report`. A missing default mutation report is a usage error, not an AI provider error.

Report loading failures are distinct, for mutation and doctest AI commands alike, and all exit `2`:

| Condition | Code |
| --- | --- |
| The report path does not exist. | `ZNTL_AI_REPORT_NOT_FOUND` |
| The path exists but cannot be read (a directory, a named pipe or other file that is not a regular file, a permission error). The path is checked before it is opened, so a FIFO fails at once instead of blocking. | `ZNTL_AI_REPORT_UNREADABLE` |
| The report is larger than the 256 MiB advisory read limit. | `ZNTL_AI_REPORT_TOO_LARGE` |
| The report is not JSON, is not the report the command reads (a `schema_version` other than `zentinel.report.v1` for `explain`/`suggest`/`review-tests`, or other than `zentinel.doctest.report.v1` for the doctest commands), lacks the `mutants` / `cases` list, or a value the command reads (the run versions, the baseline status, or a field of the selected mutant or case and of its result, commands, evidence, test selection and advisory; an identifier longer than 4096 bytes) is missing, has a wrong type, is outside its enum, breaks a rule the report schema pairs with it (a `failure_kind` that does not fit the command `status`, a `skip_reason` on a status that is not `skipped`), is a non-conforming ID, or holds control characters in a field that is echoed. | `ZNTL_AI_REPORT_INVALID` |

A report problem is never reported as `ZNTL_AI_RESPONSE_INVALID`; that code is reserved for provider output. Report values are validated instead of defaulted: a missing or mistyped field is not replaced by `0`, `""`, or a default status. Text output escapes control characters, so nothing from a report or a provider can drive the terminal.

`<mutant-ref>` accepts either a durable mutant ID such as `m_01hr7p6h0v2fj3drdzt9k2a0xe` or the display ID from the selected report, such as `42`. Display IDs are scoped to the report named by `--input-report` and must not be persisted in reports or AI context as durable references. A display ID is written as plain decimal digits without sign, leading zero, or separators (`42`, not `042`, `+42`, or `4_2`) and is at least `1`. A ref must resolve to exactly one mutant: a ref that matches none, or a report in which two mutants share the ID or display ID, fails with `ZNTL_AI_TARGET_NOT_FOUND`.

For doctest AI commands, `--input-report <path>` points to a deterministic doctest report. `zentinel doctest explain <case-ref>` and `zentinel doctest review-snapshot <case-ref>` require the selected report and default to `zig-out/zentinel/doctest/report.json` when omitted; a missing default report is a usage error. `zentinel doctest suggest <doc-path>` and `zentinel doctest suggest-missing [--file <doc-path>]` do not require a report; when `--input-report` is provided, the report is optional context and must be validated before use, so a named report that is missing, unreadable, or malformed fails with the report codes above instead of being ignored. `zentinel doctest explain-survivor <survivor-ref>` requires a mutation-aware doctest report and resolves a `ds_...` survivor from it; it defaults to the same `zig-out/zentinel/doctest/report.json` path when `--input-report` is omitted. All `--input-report`, doctest `--file`, and documentation positional read paths must remain project-relative and must not traverse symlinked components.

`zentinel doctest --mutate --file <doc-path>` runs the mutation-aware doctest pass over the documentation file: it first runs every doctest in the file exactly as `zentinel doctest --file <doc-path>` does, then mutates each `zig test` doctest snippet that passed, runs it, and writes the stable `zentinel.doctest.report.v1` report (the ordinary entries, plus mutation entries with durable `dm_...` mutation ids and `ds_...` survivor refs) to `zig-out/zentinel/doctest/report.json` (the default `explain-survivor` path), as well as to stdout. That file is replaced atomically, like the `run` reports, so `explain-survivor` never reads a half-written report. `zig before`/`zig after` pairs in the file are validated against the stable mutators. The input doc path, generated workspaces, and persisted report path use the shared project-root containment guard before filesystem access; the workspaces live under the run's own `.zig-cache/zentinel/doctest/<run-id>/` directory and are removed when the run ends. Passing `--mutate` is the explicit opt-in. Besides `--mutate` it takes `--file <doc-path>`, exactly once, and `--no-color`; a second `--file`, a `--file` without a value, or any other option (`--case`, `--format`) fails with exit code `2` and `ZNTL_CLI_INVALID_OPTION` before anything runs. The command exits `1` when a normal doctest fails or is invalid, as `zentinel doctest` does; surviving documentation mutants are reported, not a failure, and are resolved advisorily via `zentinel doctest explain-survivor <ds_...>`. So the end-to-end path — `doctest --mutate` to produce the report, then `doctest explain-survivor` to resolve a survivor — is reachable; the subcommand never dead-ends with no possible input.

An ordinary `zentinel doctest` run prints its report and does not write the default report path. To explain or review an ordinary case, save the JSON report and name it:

```text
zentinel doctest --format json > doctest-report.json
zentinel doctest explain <case-ref> --input-report doctest-report.json
```

When `doctest explain` or `doctest review-snapshot` finds nothing at the default path, the `ZNTL_AI_REPORT_NOT_FOUND` error is followed by a `hint:` line on stderr that names this route.

The documentation target of `doctest suggest <doc-path>` and `doctest suggest-missing --file <doc-path>` must be an existing, readable regular Markdown file (`.md` or `.markdown`) inside the project root; a directory, a missing path, an unreadable file, or a file that is not Markdown fails with `ZNTL_DOCTEST_DOC_NOT_FOUND`. Without `--file`, `doctest suggest-missing` scans the default documentation set of `zentinel doctest` (every document of it that exists); when none exists, or one exists but cannot be read, it fails with `ZNTL_DOCTEST_DOC_NOT_FOUND` and a `hint:` line naming the set or the document. `--file` is valid only with `doctest suggest-missing` and at most once. `doctest suggest-missing` takes no positional argument, and `doctest suggest`, `doctest explain`, and `doctest review-snapshot` reject `--file`; each is a `ZNTL_CLI_INVALID_OPTION` usage error rather than an ignored argument.

`<case-ref>` accepts either a durable doctest case ID such as `dt_01hr7p6h0v2fj3drdzt9k2a0xe` or a source ref such as `docs/CLI_SPEC.md:47[:help-output]` resolved against the current extraction or selected doctest report. Doctest source-ref examples are illustrative; executable fixtures must derive source refs from current extraction metadata instead of copying hard-coded line numbers from this document. Source refs resolve only against the case anchor line, which is the first executable or producer block in the grouped case. Lines that point only at secondary expectation blocks must fail with `ZNTL_DOCTEST_CASE_NOT_FOUND` instead of guessing the producer. Source refs are selectors, not durable references, and must not be persisted in reports or AI context as canonical IDs. When a source ref carries a label, the label must match the case: `docs/CLI_SPEC.md:47:help-output` selects only the case whose `source_ref` is exactly that string, and a wrong label fails instead of falling back to the line. The line is plain decimal digits and at least `1`. A ref that matches more than one case in the selected report (duplicate IDs, or two cases anchored at the same line) is ambiguous and fails with `ZNTL_DOCTEST_CASE_NOT_FOUND`; zentinel never picks the first match. The same exactly-one rule applies to `<survivor-ref>` with `ZNTL_DOCTEST_SURVIVOR_NOT_FOUND`.

Doctest AI subcommands are user-facing CLI commands. `zentinel doctest explain <case-ref>` explains a failing doctest case from the selected doctest report. `zentinel doctest suggest <doc-path>` suggests executable examples for one project-relative docs path, from that document's own doctests and headings. `zentinel doctest review-snapshot <case-ref>` summarizes normalized expected/actual snapshot differences from exact `case.result.snapshot` evidence for one report case. `zentinel doctest suggest-missing [--file <doc-path>]` suggests the places in the public docs (or the `--file` document) that show an example no doctest runs, or that have no executable example at all. `zentinel doctest explain-survivor <survivor-ref>` explains a mutation-aware doctest survivor. None of these commands edit documentation, snapshots, or deterministic doctest reports.

If AI is disabled, commands fail with a clear message:

```text
AI assistance is disabled. Enable [ai] in zentinel.toml or pass an explicit provider.
```

The message is printed on stderr as one diagnostic line with its code, `error[ZNTL_AI_DISABLED]: AI assistance is disabled. Enable [ai] in zentinel.toml or pass an explicit provider.` Every AI command failure has this shape: `error[<CODE>]: <message>`, exit code `2`, and nothing on stdout.

When `[ai] enabled = true` but no provider is selected (`ai.provider` omitted or `disabled`) and no `--ai-provider` is given, AI is on but nothing can answer. The command fails with the same code and a message that names the missing provider instead:

```text
error[ZNTL_AI_DISABLED]: AI assistance is enabled but no provider is selected. Set ai.provider in zentinel.toml or pass --ai-provider.
```

AI command failures must not alter deterministic report files.

## `doctest`

Validates executable documentation examples.

Useful options:

```text
--file <path>
--case <case-ref>
--format <text|json>
--mutate
--no-color
```

Default behavior:

- extract doctest blocks from the selected documentation: the file named by `--file`, or, without `--file`, every document of the default set that exists in the project. The default set is the "Required Docs" list of `docs/DOCTEST_POLICY.md`; a missing document is skipped, and the command exits `2` when none of them exists
- resolve `--case` against the selected documentation
- run normal executable documentation cases
- normalize output before matching
- fail on invalid or failing doctests
- avoid mutation behavior unless `--mutate` is explicit

`--mutate` is experimental until `docs/DOCTEST_MUTATION_STRATEGY.md` stabilization tasks are complete.

## Output Determinism

CLI output that is snapshot-tested must normalize:

- absolute paths
- durations
- Zig version discovery when mocked
- color codes when `--no-color` is used
