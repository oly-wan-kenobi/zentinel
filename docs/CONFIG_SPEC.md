# Config Specification

zentinel config is explicit, deterministic, and stable. The default config should work for conventional Zig projects while allowing advanced projects to opt into experimental behavior.

## File Name

Preferred config file:

```text
zentinel.toml
```

The CLI may accept an explicit path:

```bash
zentinel run --config path/to/zentinel.toml
```

`--config` may be written before or after `check`, `run` and `list-mutants` (`docs/CLI_SPEC.md`). The path is relative to the selected root (`--root`, default: the current directory) and must stay inside it. The file is read with a 1 MiB limit; a config that exists but cannot be read (a directory, an unreadable file, a larger file) fails with `ZNTL_CONFIG_IO_FAILED`.

## Minimal Config

```toml config
[project]
name = "example"

[test]
commands = ["zig build test"]
```

## TOML Subset

Phase 0 config parsing uses the deterministic in-tree TOML subset required by `docs/DEPENDENCY_POLICY.md`.

Supported syntax:

- tables such as `[project]` (whitespace inside the brackets is allowed: `[ project ]`)
- string values
- boolean values
- integer values
- arrays of strings
- comments beginning with `#`

The subset is strict where TOML is strict, so a config zentinel accepts means the same thing to any TOML reader:

- a table header stands alone on its line (`[project] name = "x"` is an error) and each table may be defined once;
- every key belongs to a table; a key before the first header is rejected;
- an unknown table is rejected even when it holds no key;
- an integer has no leading zeros (`007` is an error);
- the file is UTF-8 (an optional leading byte-order mark is skipped); an invalid UTF-8 byte sequence anywhere, comments included, is an error at its line;
- lines end in LF or CRLF; a carriage return that is not followed by a newline is an error;
- a comment holds no control character other than tab (no NUL, ESC, DEL, ...);
- a string holds no raw control character other than tab. A newline, tab or carriage return is written with the escape `\n`, `\t` or `\r`; the subset has no escape for any other control character (NUL, ESC, ...), so a string cannot contain one.

Unsupported TOML syntax must fail with `ZNTL_CONFIG_PARSE_ERROR` or `ZNTL_CONFIG_INVALID_VALUE`; agents must not add a TOML dependency only to support syntax outside this subset.

## Full Config Example

```toml config
# zentinel.toml - mutation testing config. See docs/CONFIG_SPEC.md.

# Project source set and identity.
[project]
# Human-readable project name (default: the project root directory name);
# the advisory AI commands use it, reports do not.
name = "example"
# Project root, relative to the directory zentinel runs in (or --root).
root = "."
# Glob patterns for source files eligible for mutation.
include = ["src/**/*.zig"]
# Paths excluded from mutation.
exclude = [".zig-cache/**", "zig-out/**", "test/**"]
# Siblings of the project root (`../<name>`) linked beside every per-mutant
# workspace, for a path dependency or a build input the package reads from `..`.
workspace_siblings = []

# Zig toolchain policy.
[zig]
# Only accepted Zig policy version for this zentinel release.
version = "0.17.1"
# Optimization/safety modes to run: Debug, ReleaseSafe, ReleaseFast, ReleaseSmall.
modes = ["Debug"]

# Mutation backend selection.
[backend]
# Backend `list-mutants` uses by default (`run` always uses ast).
default = "ast"
# Additional experimental backends to opt into (e.g. zir).
experimental = []

# Enabled mutation operators (see docs/MUTATOR_SPEC.md).
[mutators]
# Operator names, or a group: phase1, phase2, all_stable.
enabled = [
  "arithmetic_add_sub",
  "arithmetic_mul_div",
  "equality_swap",
  "comparison_boundary",
  "logical_and_or",
  "boolean_literal"
]

# Baseline and mutation test execution.
[test]
# Baseline and mutation test commands (parsed to argv, no shell).
commands = ["zig build test"]
# Parent environment variable NAMES copied into the minimal command environment
# on top of the fixed allowlist (a database DSN a suite needs).
env_passthrough = []
# Test selection: same_file_then_package, same_file, package, or all.
selection = "same_file_then_package"
# Per-command timeout in milliseconds.
timeout_ms = 30000
# Reserved baseline policy flag; report v1 requires baselines to run.
baseline_required = true

# Mutation run execution.
[run]
# Maximum worker count (1 is the deterministic serial default).
jobs = 1

# Deterministic result cache.
[cache]
# Enable cache reads and writes.
enabled = true
# Cache storage path.
directory = ".zig-cache/zentinel"

# Report output.
[report]
# Report files written to output_dir: text, json, jsonl, junit.
formats = ["text", "json"]
# Report artifact directory.
output_dir = "zig-out/zentinel"

# Advisory AI (opt-in; disabled by default).
[ai]
# Enable AI commands or advisory report enrichment.
enabled = false
# Provider: disabled, stub, local, or remote.
provider = "disabled"
# Must be true before persisted config may select provider = "remote".
remote_allowed = false
# Lines of source context before/after a mutant for prompts.
source_context_lines = 4
# Key-name patterns; the values assigned to matching keys are redacted from prompt payloads.
redact_patterns = ["(?i)api[_-]?key", "(?i)token"]
```

## Validation Failures

Selecting an experimental backend without an explicit opt-in is rejected:

```toml config_fail
[backend]
default = "zir"
```

```text output contains
ZNTL_CONFIG_EXPERIMENTAL_BACKEND
```

An unknown section or key is rejected:

```toml config_fail
[project]
bogus = "x"
```

```text output contains
ZNTL_CONFIG_UNKNOWN_KEY
```

## Project Section

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `name` | string | directory name | Human-readable project name. When omitted, the name is the basename of the project root directory (`example` only when no directory name is available). It is the `project.name` of the context the advisory AI commands build (`docs/AI_CONTEXT_SCHEMA.md`) and is used nowhere else: mutation and doctest reports, mutant and case ids, the result cache and test commands do not read it. Like any edit to the file, changing it changes the report's `config_hash`, so earlier cached results are not reused. |
| `root` | string | `.` | Project root, relative to the selected root: the directory given by `--root`, by default the directory zentinel runs in. Must not be empty, and must stay inside the selected root: a symlink that resolves inside it is followed, one that leads outside is refused with `ZNTL_CONFIG_INVALID_VALUE`. |
| `include` | list(string) | `["src/**/*.zig"]` | Source files eligible for mutation. |
| `exclude` | list(string) | `[".zig-cache/**", "zig-out/**", "test/**"]` | Paths excluded from mutation. |
| `workspace_siblings` | list(string) | `[]` | Entries of the exact form `../<name>`: one directory or file beside the project root that the package's build reads through `..` (a `build.zig.zon` path dependency, a `b.path("../x")`). Each per-mutant workspace is a copy of the project root alone, so without this such a build fails in every workspace. zentinel links each entry beside the run's workspaces (a relative symlink, never a copy) so `../<name>` resolves from inside every copy; `zentinel check` and `zentinel run` refuse with `ZNTL_CONFIG_INVALID_VALUE` when an entry is not present beside the project root, and a link that cannot be made classifies the mutant `invalid`, never `killed`. Tests read a sibling live through the link, so the result-cache key covers everything in it except `.git` and `.zig-cache` directories, and a run during which it changes stores no results (docs/PERFORMANCE_STRATEGY.md, "What the project hash covers"). Any other shape (`core`, `../../x`, `../x/y`, `..`, an absolute path) is rejected. |

Paths are interpreted relative to project root and normalized to `/`. A backslash is rewritten to `/` only on Windows, where it is the path separator; on POSIX it is an ordinary file-name character and is kept, so a pattern or directory name matches the file name discovery reports.

`project.root` is resolved against the selected root, not against the directory that holds the config file. In the default layout (`zentinel.toml` in the directory zentinel runs in, no `--root`) the two are the same directory. They differ only when `--config` names a file in a subdirectory: `zentinel --config ci/zentinel.toml run` with `root = "."` mutates the current directory, not `ci/`. This is what lets one repository keep several configs (a dogfood config under `test/fixtures/`, a CI config under `ci/`) that all describe the same tree.

Pattern syntax for `include` and `exclude`:

- `*` matches any run of characters inside one path segment; `**` as a whole segment matches any number of segments, including none. Nothing else is a wildcard.
- `?`, `[`, `]`, `{` and `}` are rejected with `ZNTL_CONFIG_INVALID_VALUE`, as is an empty pattern: zentinel does not implement those glob forms and will not match them literally by surprise.
- a pattern without a wildcard names a file or a directory; a directory pattern covers everything below it, so `exclude = ["src/gen"]` and `exclude = ["src/gen/**"]` exclude the same files.
- patterns are stored in canonical form: `./src/x`, `src//x` and `src/x/` are all `src/x`. On POSIX a backslash is an ordinary file-name character, not a separator.

Discovery rules that do not depend on the patterns:

- `.zig-cache`, `zig-out` and `.git` directories are never descended into, at any depth, whatever `include` says. zentinel's own per-mutant workspace copies live under `.zig-cache`; mutating them, or racing their teardown, is never what a config means. This is a fixed rule of discovery, separate from the editable `exclude` default below.
- a directory that `exclude` covers, or that no `include` pattern can reach, is not opened at all, so an unreadable directory outside the source set cannot fail a command.
- a directory that may hold eligible sources and cannot be read fails the command with `ZNTL_SOURCE_READ_FAILED`.
- symbolic links are not followed. A link that would otherwise be an eligible source (a `.zig` path the patterns select) or lead to a directory that may hold eligible sources is skipped with a note on stderr naming it: `note: skipped symlink <path>: source discovery does not follow symbolic links`. List the link under `exclude` to silence the note, or point `include` at its target.
- a file or directory whose path is not valid UTF-8 is skipped with a note naming it, with every byte outside printable ASCII written as `\xNN`: `note: skipped src/caf\xe9.zig: the path is not valid UTF-8`. Mutant ids, reports and cache keys carry paths as UTF-8 text (docs/ARCHITECTURE.md), so such a file cannot be mutated; rename it to include it.
- an entry whose type the file system does not report (some network and FUSE mounts, XFS without `ftype`) is classified with `lstat` before these rules apply.

Each eligible source file is read whole. One file may be at most 64 MiB (a file of exactly 64 MiB is read); `run` and `list-mutants` reject a larger one with `ZNTL_SOURCE_READ_FAILED` and exit `2`. Large generated sources up to that bound are mutated like any other file; list a file under `exclude` to keep it out. A file that does not parse, that nests brackets deeper than 256 levels, or that holds an expression or operator chain deeper than 32768 levels stops both commands with `ZNTL_BACKEND_PARSE_ERROR` and exit `2`, naming the file, line and column (`docs/FAILURE_MODES.md` F-007).

The default exclude list is exact for v1. Agents must not silently add or remove defaults such as `.git/**` without an explicit task or ADR, because exclude expansion changes candidate discovery and cache keys.

## Zig Section

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `version` | string | `0.17.1` | Only accepted policy value for this zentinel version. |
| `modes` | list(enum) | `["Debug"]` | Zig optimization/safety modes to execute. |

Allowed modes:

```text
Debug
ReleaseSafe
ReleaseFast
ReleaseSmall
```

Multiple `zig.modes` entries are accepted and drive the safety-mode matrix. The baseline runs once per configured mode (docs/REPORT_FORMAT.md), so every mode must have a green unmutated suite. An explicit empty `modes = []` is rejected with `ZNTL_CONFIG_INVALID_VALUE` (omitting `modes` keeps the `Debug` default).

## Backend Section

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `default` | enum | `ast` | The backend `list-mutants` uses when `--backend` is not given. `run` always uses the stable `ast` backend and prints a stderr note when this key names another one. |
| `experimental` | list(enum) | `[]` | Additional experimental backends. |

Allowed backend values:

```text
ast
zir
```

`zir` is rejected unless explicitly listed in `experimental` or selected by an experimental CLI flag. The experimental CLI backend flag is `list-mutants --backend zir`: passing it is the opt-in for that invocation, with or without `experimental = ["zir"]`. `default = "zir"` in a config always needs `experimental = ["zir"]` beside it. (The `air` backend was retired: AIR-level mutation mapping is infeasible without Zig's `Sema` stage.)

## Mutators Section

`enabled` is a list of operator names from `docs/MUTATOR_SPEC.md`.

Special values:

```text
phase1
phase2
all_stable
```

Expansion must be deterministic and tested.

`phase2` expands only to stable Phase 2 operators. Preview Phase 2 operators are **not yet enableable**: they have no pipeline collector, so config validation rejects any non-stable operator — whether named directly or pulled in by a group. `all_stable` means every stable operator whose owning implementation is complete.

## Test Section

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `commands` | list(string) | `["zig build test"]` | Baseline and mutation test commands. |
| `env_passthrough` | list(string) | `[]` | Parent environment variable NAMES copied into the minimal command environment for every baseline and mutant command, on top of the fixed allowlist in `docs/SANDBOX_SECURITY.md` (a suite that needs a database connection string). Names only: an entry that is empty or carries `=` is rejected with `ZNTL_CONFIG_INVALID_VALUE`. A named variable the parent lacks is omitted, never synthesized; `ZIG_LOCAL_CACHE_DIR` stays forced to the per-workspace cache whatever is named. The copied values are part of the report's `environment_hash`. |
| `selection` | enum | `same_file_then_package` | Test selection strategy: one of `same_file_then_package`, `same_file`, `package`, `all`. |
| `timeout_ms` | integer | `30000` | Per-command timeout in milliseconds, bounding the command's TOTAL wall time rather than the gap between reads of its output, whether or not the command keeps its stdout/stderr open. On expiry the command's whole process group is terminated, so descendants (a `zig build` runner and the test binary it spawned) cannot outlive it; the output captured before expiry is kept as evidence. Must be a positive integer (`<= 0` is rejected: a value of 0 disables the timeout and would leave hung tests unbounded). |
| `baseline_required` | bool | `true` | Reserved baseline policy flag; report v1 requires baselines to run. |

Command strings are parsed by zentinel into argv without invoking a shell. The shared parser belongs to the deterministic core module `src/command.zig`; `zentinel check` validates with it, and the runner executes exactly the argv shape it returns.

Config parsing validates that `test.commands` is a non-empty list of non-empty strings; full command grammar validation lives in `src/command.zig`. Command strings are preserved after shape validation rather than re-parsed by a second parser.

`impact_graph` is **reserved but not yet accepted** as a `test.selection` value: config validation currently rejects it. Its planned deterministic impact-set semantics are described in `docs/TEST_SELECTION.md`; until the resolver lands, use one of the accepted strategies above.

The shared command parser accepts this grammar:

```text
command        = spacing? field (spacing+ field)* spacing?
field          = bare | single_quoted | double_quoted
bare           = bare_char+
bare_char      = any non-spacing character except quotes, backslash, or rejected shell metacharacters
single_quoted  = "'" quoted_part* "'"
double_quoted  = '"' quoted_part* '"'
quoted_part    = quoted_char | escape
quoted_char    = any character except quote delimiters, backslash, or rejected shell metacharacters
escape         = backslash escaped_char
escaped_char   = backslash | single_quote | double_quote | space
spacing        = one or more ASCII spaces or tabs
```

Semantics:

- parsing produces a non-empty argv array
- `argv[0]` must be non-empty
- empty quoted fields are valid only after `argv[0]`
- quoting only groups literal text; it does not enable shell expansion
- backslash escaping is valid only inside quoted fields and only for `\`, `'`, `"`, and a literal space
- unmatched quotes, trailing escapes, and unsupported escapes are invalid command syntax
- a field is exactly one `bare`, one `single_quoted` or one `double_quoted` token, as the grammar says: `bu"il"d`, `"a"'b'` and an unescaped quote of the other kind inside a quoted field (`"it's"`) are invalid. Write `"it\'s"`.
- control bytes (NUL, newline, carriage return, DEL, ...) are invalid everywhere; a tab is spacing between fields and literal text inside a quoted field. The operating system's argv is NUL-terminated, so a NUL would silently truncate the argument the config shows.

The parser rejects shell features instead of approximating them:

- pipes: `|`
- redirects: `<`, `>`
- command substitution or variable expansion: `$`, backtick
- glob expansion: `*`, `?`, `[`, `]`, `{`, `}`
- environment-variable assignment prefixes such as `FOO=bar zig test`: a first field of the form `NAME=...` where `NAME` is a valid variable name (`[A-Za-z_][A-Za-z0-9_]*`). A path that merely contains `=` (`./a=b/zig`) is an ordinary command.
- command grouping or subshell syntax: `(`, `)`
- command chaining such as `&&`, `||`, or `;`

Rejected shell metacharacters are invalid even when quoted or escaped. The goal is deterministic argv construction, not shell compatibility.

`zentinel check` validates command strings with this parser but does not execute them. The baseline and mutant runners must not implement alternate shell-like parsing.

`baseline_required = false` is reserved for a future cache-backed baseline-skip policy. Until a later ADR or task defines the required fresh-cache proof and report schema, config validation must reject `false` with `ZNTL_CONFIG_INVALID_VALUE`. Report v1 writers must run the baseline or emit `run.status = "baseline_failed"` when it fails.

## Run Section

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `jobs` | integer | `1` | Maximum zentinel worker count for mutation execution. |

`jobs = 1` is the deterministic serial default. Values greater than `1` request bounded parallel mutation execution on the worker pool. The command-line `--jobs <n>` option overrides normalized `run.jobs` only for the current invocation.

Config validation must reject non-positive worker counts with `ZNTL_CONFIG_INVALID_VALUE`.

## Cache Section

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `enabled` | bool | `true` | Enables deterministic cache. The result store keeps every entry the latest run used plus at most 4096 others (docs/PERFORMANCE_STRATEGY.md). |
| `directory` | string | `.zig-cache/zentinel` | Cache storage path, relative to the project root, stored in canonical form (`./x/` is `x`). Must stay within the project root and must not be the project root itself: an absolute path, a `..` segment, an empty value or `.` is rejected with `ZNTL_CONFIG_INVALID_VALUE`, because the result store writes and prunes (deletes) entries under `<directory>/results`. If a component of an in-tree path is a symlink leading outside the project, `run` uses no result cache for that run (a stderr note, `diagnostics.cache.mode = "disabled"`) rather than following the link. |

## Report Section

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `formats` | list(enum) | `["text", "json"]` | Report artifact files `run` writes to `output_dir`, one per listed format: `text` → `report.txt`, `json` → `report.json`, `jsonl` → `report.jsonl`, `junit` → `report.junit.xml`. Must not be empty. |
| `output_dir` | string | `zig-out/zentinel` | Report artifact directory, relative to the project root, stored in canonical form. Must stay within the project root and must not be the project root itself (an empty value or `.` is rejected with `ZNTL_CONFIG_INVALID_VALUE`). On disk it must not leave the root through a symlink, must not name or sit below an existing file, and no report file `run` writes there may be an existing directory; `run` refuses such a value before its baseline and `check` refuses it too, both with `ZNTL_CONFIG_INVALID_VALUE`. The mutation AI commands read `<output_dir>/report.json` when `--input-report` is omitted. |

What `formats` does and does not control:

- The canonical JSON report (`report.json`) is always written, whether or not `json` is listed: `--input-report` consumers and the advisory AI commands read it back.
- Each other listed format is written beside it under its fixed file name. The text artifact is the default (neither `--verbose` nor `--quiet`) rendering.
- `--report <format>` selects only what `run` prints to stdout; it neither adds nor removes an artifact file.
- `--output <path>` relocates the canonical JSON report only. The other artifacts stay in `output_dir`, and `--output` must not name one of them (`ZNTL_CLI_INVALID_OPTION`, `docs/CLI_SPEC.md`).

## AI Section

| Key | Type | Default | Meaning |
| --- | --- | --- | --- |
| `enabled` | bool | `false` | Enables AI commands or advisory report enrichment. |
| `provider` | enum | `disabled` | `disabled`, `stub`, `local`, or `remote`. |
| `remote_allowed` | bool | `false` | Must be `true` before persisted config may select `provider = "remote"`. |
| `source_context_lines` | integer | `4` | Lines before/after mutant for prompts. The AI context shows them, read from the mutated file and redacted, when the file still holds the reported span; the window is cut so the snippet stays within 256 lines (`docs/AI_CONTEXT_SCHEMA.md`, Source Context). |
| `redact_patterns` | list(string) | `["(?i)api[_-]?key", "(?i)token"]` | Key-name patterns whose assigned values are redacted from prompt payloads. |

The v1 redaction default list is exact. Omitted `redact_patterns` normalizes to `["(?i)api[_-]?key", "(?i)token"]`; agents must not silently add broader patterns without an explicit docs and snapshot update because redaction changes prompt payloads.

`redact_patterns` entries use a small, fixed subset of regex syntax, not a general regex engine:

```text
pattern = [ "(?i)" ] part { part }
part    = literal | "[_-]?"
literal = one or more of A-Z a-z 0-9 _ -
```

`(?i)` makes the pattern case-insensitive and `[_-]?` matches an optional `_` or `-`. A pattern must contain at least one literal and must not end in `[_-]?`. Groups, alternation, quantifiers, anchors, character classes other than `[_-]?`, escapes, `.`, and whitespace are not supported. Config validation compiles every entry and rejects an unsupported one with `ZNTL_CONFIG_INVALID_VALUE` on `ai.redact_patterns`, so `zentinel check` never accepts a pattern the AI commands cannot apply.

A pattern names a secret-bearing key, not a secret value. It redacts the value assigned to any key whose name contains a match (`API_KEY=...`, `token: "..."`, `"authToken": "..."`, `--token ...`), keeps the key, and leaves every other occurrence of the word alone, so `src/tokenizer.zig` or a variable named `token` is not rewritten. The exact assignment shapes, the built-in secret-value shapes that need no configuration, and absolute-path normalization are specified in `docs/AI_CONTEXT_SCHEMA.md` (Privacy Requirements).

## Validation Rules

Config validation must reject:

- unknown top-level sections, including an empty one
- unknown keys, and keys outside any section
- unsupported Zig version values
- experimental backend without opt-in
- negative timeouts
- `baseline_required = false`
- empty test command list
- invalid test command syntax
- an `ai.redact_patterns` entry outside the supported pattern syntax, reported as `ZNTL_CONFIG_INVALID_VALUE`
- `ai.provider = "remote"` unless `ai.remote_allowed = true`, reported as `ZNTL_CONFIG_INVALID_VALUE`
- output directory outside project root unless explicitly allowed by future policy
- cache directory outside project root (`cache.directory` absolute or containing `..`)
- an output or cache directory that is the project root itself (empty or `.`)
- an empty `project.root`
- an `include` or `exclude` pattern that is empty or uses `?`, `[`, `]`, `{` or `}`
- an empty `report.formats`
- mutator names not defined in `MUTATOR_SPEC.md`
- non-positive worker counts
- a `test.env_passthrough` entry that is empty or carries `=`
- a `project.workspace_siblings` entry that is not exactly `../<name>`

A path is outside the project root when it is absolute, starts with `/` or `\`, starts with a drive prefix `<letter>:` (including a drive-relative path such as `C:out`, which Windows resolves against that drive's own current directory), or has a `..` segment. The rule is the same on every platform, so a config `check` accepts on one platform stays contained on Windows.

The CLI `--output <path>` override inherits this same project-root restriction as `report.output_dir`; CLI and config output paths must not diverge on sandbox boundary behavior.

Validation errors include the config path, the line and the key. Every command that loads the config prints the same single line:

```text
error[<CODE>]: <config path>[:<line>]: <message>[ [<section>.<key>]]
```

for example `error[ZNTL_CONFIG_UNKNOWN_KEY]: ci/zentinel.toml:3: unknown config section or key [project.bogus]`. The line is the line of the offending key, table header or token.

The checks made after loading use the same line, with the line of the key whose value failed: an `include`/`exclude` pattern that escapes the project root, a test command the shell-free grammar rejects (`ZNTL_CONFIG_INVALID_COMMAND`, reported by `check` and by `run` before anything runs), a `project.root` that cannot be opened or leaves the selected root, a `report.output_dir` reached through a symlink, and a missing `project.workspace_siblings` entry. For example `error[ZNTL_CONFIG_INVALID_VALUE]: ci/zentinel.toml:3: could not open project.root nope: FileNotFound [project.root]`.

Some rules can only be answered by the filesystem. `zentinel check` applies them too, so it never passes a config that `run` refuses: `project.root` must name a directory that can be opened and must not leave the selected root through a symlink, `report.output_dir` must not leave the project root through a symlink nor name or sit below an existing file, no report file written there (`report.json` and each `report.formats` artifact) may be an existing directory, and every `project.workspace_siblings` entry must exist. `run` applies the `report.output_dir` rules before its baseline, so an unusable destination never costs a whole run.

AI command-line overrides are validated after config normalization. Passing `--ai-provider remote` while the normalized config has `remote_allowed = false` fails with `ZNTL_AI_PROVIDER_NOT_ALLOWED`; a persisted config that directly selects `provider = "remote"` with `remote_allowed = false` fails config validation with `ZNTL_CONFIG_INVALID_VALUE`.
