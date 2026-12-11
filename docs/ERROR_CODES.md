# Error Codes

zentinel diagnostics should be compiler-like: direct, scoped, and actionable. Error codes make reports, tests, and autonomous debugging stable.

## Format

```text
ZNTL_<AREA>_<NAME>
```

Areas:

```text
CLI
CONFIG
ZIG
ZIR
DIFF
SOURCE
PROJECT
BACKEND
MUTATOR
SANDBOX
RUNNER
REPORT
CACHE
AI
DOCTEST
TASK
INTERNAL
```

## Core Error Codes

| Code | Phase | Meaning |
| --- | --- | --- |
| `ZNTL_CLI_UNKNOWN_COMMAND` | CLI | Command is not recognized. |
| `ZNTL_CLI_COMMAND_NOT_IMPLEMENTED` | CLI | _(reserved — not yet emitted)_ Command is recognized from the roadmap but not implemented in the current phase. Every command zentinel recognizes is implemented, so no command returns it. |
| `ZNTL_CLI_INVALID_OPTION` | CLI | Option is unknown, duplicated (including `--config`/`--root` given both before and after the command), missing a value (including one followed by another option, as in `run --config --quiet`), or carries a value the command cannot use: a `--root` that is empty or cannot be opened, an `--operator` that is unknown, preview-only or not enabled in `[mutators] enabled`, a `run --mutant` ID that names no mutant of the run, an `init --name`/`--test-command` that cannot be written. Also an argument a command does not take (`check bogus`, `version extra`), and a leading `--config`/`--root` with no command after it. |
| `ZNTL_CONFIG_NOT_FOUND` | Config | Config path does not exist. |
| `ZNTL_CONFIG_IO_FAILED` | Config | The config path exists but cannot be read (it is a directory, it is unreadable, it is larger than the 1 MiB config limit, or the default `zentinel.toml` is a symlink that leads outside the project root), or `init` could not write `zentinel.toml`. |
| `ZNTL_CONFIG_PARSE_ERROR` | Config | Config syntax is invalid. |
| `ZNTL_CONFIG_UNKNOWN_KEY` | Config | Config contains an unsupported section or key. |
| `ZNTL_CONFIG_INVALID_VALUE` | Config | Config value has wrong type or unsupported enum value. |
| `ZNTL_CONFIG_INVALID_COMMAND` | Config | Configured test command cannot be parsed by zentinel's shell-free command grammar. |
| `ZNTL_CONFIG_EXPERIMENTAL_BACKEND` | Config | ZIR selected without explicit experimental opt-in. |
| `ZNTL_ZIG_NOT_FOUND` | Zig version | Zig executable could not be found, or `zig version` did not answer with a version: it ran past the 5-second discovery deadline, exited non-zero, was killed, or printed nothing or more than 4096 bytes. The message says which. |
| `ZNTL_ZIG_UNSUPPORTED_VERSION` | Zig version | Discovered Zig version is not the pinned supported Zig version for this zentinel release. |
| `ZNTL_ZIR_UNSUPPORTED` | ZIR backend | Experimental ZIR backend cannot map an operator site to a ZIR instruction; emitted as an out-of-report diagnostic, never a mutant. |
| `ZNTL_DIFF_SCOPE_FAILED` | Diff scope | Changed files could not be derived from git (e.g. not a git repository, an unknown ref); the message names the git command and its reason. Pass `--scope-files` to supply an explicit list. |
| `ZNTL_DIFF_SCOPE_EMPTY` | Diff scope | Diff scope matched no eligible source files; the run proceeds with 0 mutants. Advisory note, not a failure. |
| `ZNTL_SOURCE_READ_FAILED` | Source | A source path could not be read, escapes the project root, or is larger than the 64 MiB per-file source limit; or a directory that may hold eligible sources could not be read during discovery. |
| `ZNTL_PROJECT_NO_SOURCES` | Project model | `project.include`/`project.exclude` select no source file: `run` fails with exit code `2` before the baseline. |
| `ZNTL_BACKEND_PARSE_ERROR` | Backend | Source could not be parsed or tokenized, nests brackets deeper than the backend's limit of 256 levels (`nesting_too_deep`), or holds an expression or operator chain deeper than its limit of 32768 levels (`expression_too_deep`). The message names the first failing file with the line and column of its first diagnostic: `could not parse source file <path>:<line>:<column>: <label>`. |
| `ZNTL_BACKEND_SOURCE_MAPPING_FAILED` | Backend | _(reserved — not yet emitted)_ Backend candidate lacks exact source mapping. |
| `ZNTL_MUTATOR_INVALID_CANDIDATE` | Mutator | Mutator generated a candidate violating its spec. |
| `ZNTL_SANDBOX_CREATE_FAILED` | Sandbox | Mutation workspace could not be created. For the unmutated workspace copy the baseline runs in, this stops the run with exit code `4`. |
| `ZNTL_SANDBOX_PATCH_MISMATCH` | Sandbox | Source at span does not match mutant original text. |
| `ZNTL_SANDBOX_PATCH_OUT_OF_RANGE` | Sandbox | Mutant span is outside source bounds. |
| `ZNTL_RUNNER_BASELINE_FAILED` | Runner | _(reserved — not yet emitted)_ Baseline tests failed before mutation execution; the run currently signals this structurally via `run.status = baseline_failed`. |
| `ZNTL_RUNNER_COMPILER_CRASH` | Runner | Zig compiler crashed, panicked, or terminated abnormally while compiling a mutant. A crash of the code under test is a test failure, not this (`docs/REPORT_FORMAT.md`, Command Evidence). |
| `ZNTL_RUNNER_TIMEOUT` | Runner | Test command exceeded timeout. |
| `ZNTL_RUNNER_COMMAND_FAILED` | Runner | Process failed in a non-mutant baseline context, including a baseline command that could not be started at all; stderr then names the program and the error. |
| `ZNTL_REPORT_SCHEMA_ERROR` | Report | _(reserved — not yet emitted)_ Report object cannot satisfy schema. |
| `ZNTL_CACHE_KEY_MISMATCH` | Cache | _(reserved — not yet emitted)_ Cache entry does not match current deterministic inputs. |
| `ZNTL_AI_DISABLED` | AI | AI command requested while AI is disabled, or while `[ai] enabled = true` selects no provider and no `--ai-provider` is given (the message says which). |
| `ZNTL_AI_PROVIDER_NOT_ALLOWED` | AI | Requested AI provider is not allowed by config, policy, or command options. |
| `ZNTL_AI_PROVIDER_UNAVAILABLE` | AI | The selected provider mode is allowed but has no adapter in this zentinel version (`local`, `remote`); the command fails instead of answering with stub output. |
| `ZNTL_AI_REPORT_NOT_FOUND` | AI | AI command requires a deterministic report path that does not exist. |
| `ZNTL_AI_REPORT_UNREADABLE` | AI | The selected report path exists but could not be read (for example a directory, a named pipe or other file that is not a regular file, or a permission error). |
| `ZNTL_AI_REPORT_TOO_LARGE` | AI | The selected report exceeds the advisory AI report size limit (256 MiB). |
| `ZNTL_AI_REPORT_INVALID` | AI | The selected report was read but is not a well-formed zentinel report of the kind the command reads: not JSON, a `schema_version` other than `zentinel.report.v1` (mutation commands) or `zentinel.doctest.report.v1` (doctest commands), missing the `mutants` / `cases` list, or carrying a field the command needs with a missing value, a wrong type, a value outside its enum, a value the report schema does not pair with another, a non-conforming ID, or control characters. Never defaulted, and never reported as `ZNTL_AI_CONTEXT_INVALID`. |
| `ZNTL_AI_TARGET_NOT_FOUND` | AI | AI command target, such as a mutant ref, does not resolve to exactly one entry in the selected report. |
| `ZNTL_AI_CONTEXT_INVALID` | AI | The context packet zentinel built from the report failed its own validation gate (for example an absolute path survived redaction, or a string or list is over its bound); nothing is sent to a provider. |
| `ZNTL_AI_RESPONSE_INVALID` | AI | Provider response failed schema or safety validation. Never used for a problem with the report or the context: a report path, id or ref the answer quotes back is not a safety violation even when it holds a marker word such as `jailbreak` (`docs/AI_PROMPT_CONTRACTS.md`, Validation Rules). |
| `ZNTL_DOCTEST_CASE_NOT_FOUND` | Doctest | Doctest case ref does not resolve to exactly one case in the selected report or extraction. |
| `ZNTL_DOCTEST_DOC_NOT_FOUND` | Doctest | Doctest suggestion target is not an existing, readable, project-relative Markdown documentation file (a directory or a `.zig` source is not one), or `doctest suggest-missing` without `--file` finds no readable document of the default documentation set. |
| `ZNTL_DOCTEST_SURVIVOR_NOT_FOUND` | Doctest | Doctest mutation survivor ref does not resolve to exactly one survived documentation mutant in the selected mutation-aware doctest report. |
| `ZNTL_DOCTEST_INVALID_BLOCK` | Doctest | Doctest block grouping or metadata is invalid. |
| `ZNTL_DOCTEST_UNSUPPORTED_TAG` | Doctest | Executable doctest fence uses an unsupported tag. |
| `ZNTL_DOCTEST_COMMAND_REJECTED` | Doctest | CLI doctest command is not allowed by doctest policy, or `zentinel doctest` was started from inside a doctest. |
| `ZNTL_DOCTEST_SNAPSHOT_MISMATCH` | Doctest | Actual doctest output did not match expected output, or a documented mutation example is not produced by a stable mutator. |
| `ZNTL_DOCTEST_WORKSPACE_FAILED` | Doctest | Doctest workspace could not be created or prepared, or the command of a case or of a documentation mutant could not be started in it; the case or mutant is `invalid`. |
| `ZNTL_DOCTEST_SKIPPED_ON_PLATFORM` | Doctest | Not an error: the case's producer block declares `skip:<os>` for the platform the run is on, so the case is `skipped` and its command is never started. The message names the token. |
| `ZNTL_INTERNAL_INVARIANT` | Internal | zentinel violated an internal invariant. Also the code of the single stderr line printed for an error no command handled (`unhandled error: <name>`, `out of memory`); the process exits `4`. |

Codes marked _(reserved — not yet emitted)_ are defined in the taxonomy for
forward compatibility but are not stamped by any current code path. Every other
code is emitted somewhere in `src/`. `test/error_code_parity_test.zig` enforces
this two-way contract: every emitted `ZNTL_…` literal must have a row here,
every non-reserved row must be emitted, and a reserved code must not appear in
`src/` at all, so the table cannot drift from the code.

## Diagnostic Shape

Human-readable diagnostics should follow:

```text
error[ZNTL_CONFIG_UNKNOWN_KEY]: unsupported config key
  --> zentinel.toml:12:1
   |
12 | unknown = true
   | ^^^^^^^ this key is not part of [project]
help: remove the key or add support through a documented config change
```

JSON diagnostics should include:

```json
{
  "code": "ZNTL_CONFIG_UNKNOWN_KEY",
  "phase": "config",
  "message": "unsupported config key",
  "path": "zentinel.toml",
  "line": 12,
  "column": 1,
  "help": "remove the key or add support through a documented config change"
}
```

## Stability

Error codes are public contract once they appear in reports or snapshots. Renaming an error code requires:

- documentation update
- snapshot update
- migration note
- compatibility decision in the active task
