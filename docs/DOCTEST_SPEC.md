# Doctest Specification

Doctests are executable documentation cases extracted from Markdown fenced code blocks. They verify that documented examples compile, run, fail, or match expected output exactly as specified.

When doctests are required, and how their evidence is recorded, are defined in `docs/DOCTEST_POLICY.md`; the supported block formats are in `docs/DOCTEST_BLOCK_FORMATS.md`.

## Command Surface

Planned commands:

```bash
zentinel doctest
zentinel doctest --mutate --file docs/MUTATOR_SPEC.md
zentinel doctest --format json
zentinel doctest --file docs/CLI_SPEC.md
zentinel doctest --case dt_01hr7p6h0v2fj3drdzt9k2a0xe
zentinel doctest --case docs/CLI_SPEC.md:47:help-output
zentinel doctest explain-survivor ds_01hr7p6h0v2fj3drdzt9k2a0xe
```

`zentinel doctest` validates documentation examples. `--file <path>` selects one document. Without `--file` the command validates the default documentation set, the "Required Docs" of `docs/DOCTEST_POLICY.md`, in a single report: every one of those documents that exists in the project is read, a missing one is skipped, and the command exits `2` when none exists. `--case` resolves against the selected documents, so a source ref into a default document needs no `--file`.

Doctest commands run under the same process policy as mutation test commands (`docs/SANDBOX_SECURITY.md`): `test.timeout_ms` bounds the whole command, and each captured stream is bounded at 1 MiB without failing the command, so a case that prints more is still judged by its exit status and expectations are matched against the bounded capture.

A documentation file is read whole and may be at most 64 MiB, like a source file. A `--file` path that does not exist, one that exists but cannot be read (a directory, a permission error), and one over that bound are three different diagnostics; each exits `2`.

`zentinel doctest` needs no `zentinel.toml`: when there is none at the default path it runs with the config defaults. A config that is there is the project's config whether or not `--config` named it, so one that is invalid or cannot be read stops the command with the same `ZNTL_CONFIG_*` diagnostic and exit code `2` as `zentinel check`, instead of running the documentation under defaults the project did not choose.

`zentinel doctest --mutate` first validates examples normally, then uses mutation testing to check whether the examples are behaviorally strong enough to detect documented mutations. The normal pass is the same one `zentinel doctest` runs: its cases are in the report, and a failing or invalid case makes the command exit `1`. Only `zig test` cases that passed it are mutated. `--mutate` works on one document and requires `--file`, given once: a repeated `--file` is a usage error (`ZNTL_CLI_INVALID_OPTION`), not a silent choice of the last one.

`zentinel doctest` refuses to start from inside a doctest. Every process a doctest spawns carries `ZENTINEL_DOCTEST_ACTIVE` in its environment; when `zentinel doctest` or `zentinel doctest --mutate` sees it, it prints `ZNTL_DOCTEST_COMMAND_REJECTED` and exits `2`. A document therefore cannot doctest itself, directly, through another document, or through a `zentinel run` whose test commands run `zentinel doctest`: the minimal command environment a nested `zentinel run` gives its test commands keeps `ZENTINEL_DOCTEST_ACTIVE` (docs/SANDBOX_SECURITY.md). The advisory doctest AI subcommands are not affected.

## Supported Case Types

| Case type | Blocks | Purpose |
| --- | --- | --- |
| Zig compile-pass | `zig` | Code snippet must compile when wrapped if needed. |
| Zig test | `zig test` | Snippet must pass under `zig test`. |
| Zig compile-fail | `zig compile_fail` plus optional expected output | Snippet must fail compilation deterministically. |
| CLI example | `bash cli` plus `text output` or `json expected` | zentinel command example must match output. |
| Config example | `toml config` | Config must parse and validate. |
| Config failure example | `toml config_fail` plus optional expected output | Config must fail validation deterministically. |
| Expectation block | `text output`, `json expected`, or `diagnostic expected` | Secondary matching block attached to the preceding producer case. |
| Mutation example | `zig before` plus `zig after` | The documented transformation must be what a stable mutator produces. Validated by `zentinel doctest --mutate`; `skipped` in a normal run. |

## General Execution Semantics

Every doctest case has:

- stable durable case ID
- optional source ref selector
- source documentation path
- line range
- block type
- execution plan
- expected result
- normalization mode
- deterministic status

Allowed statuses:

```text
passed
failed
compile_error
expected_compile_error
timeout
skipped
invalid
```

`expected_compile_error` is a pass status for `zig compile_fail` only.

A case is `skipped` in a normal run when it is a `zig before`/`zig after` mutation example (validated by `--mutate`), or when its producer block declares `skip:<os>` for the platform the run is on (`docs/DOCTEST_BLOCK_FORMATS.md`, "Skipping on one platform").

Any ordinary doctest status other than `passed`, `skipped`, or `expected_compile_error` makes `zentinel doctest` exit `1`. Invalid CLI/config/case selector usage still exits `2`, and internal zentinel failures exit `4`.

## Doctest Case Kind Enum

`case.kind` in `zentinel.doctest.report.v1` must be one of exactly:

```text
zig_compile_pass
zig_test
zig_compile_fail
cli
config
config_fail
mutation
```

Expectation-only blocks do not produce standalone `case.kind` values. Blocks such as `text output`, `json expected`, `diagnostic expected`, and `zig after` are stored as expectation, snapshot, diagnostic, or secondary block evidence on the producer case.

`docs_target` is an AI-only kind used by `zentinel.ai.doctest.context.v1` for suggestion flows. It must never appear as a `zentinel.doctest.report.v1` case kind.

## Zig Compile-Pass Blocks

Plain Zig blocks are compile-pass examples unless tagged otherwise.

Example:

````md
```zig
const std = @import("std");

pub fn add(a: i32, b: i32) i32 {
    return a + b;
}
```
````

Execution:

1. Write the snippet into the generated `src/doctest.zig`, followed by a generated `test` block that takes the address of every top-level function, constant and variable the snippet declares. When the snippet ends in a struct field without a trailing comma, the comma Zig requires before the block is added.
2. Run `zig test src/doctest.zig` in the generated workspace.
3. Require successful compilation. A `test` block in the snippet is executed, and a failing one makes the case `failed`.

Zig analyses declarations lazily, so without the generated block an unused function with a type error would compile. The block forces analysis of every top-level declaration's body. It does not reach declarations nested inside a container, generic functions that are never instantiated, or `comptime` branches that are not taken; write a `zig test` block to cover those.

Statuses:

- `passed`: the compiler and any tests in the snippet succeeded
- `compile_error`: the compiler reported an error, or its process crashed
- `failed`: the snippet compiled but a test in it failed

Wrapping rule:

- snippets containing top-level declarations are written as-is, plus the generated analysis block
- expression-only snippets require an explicit future `zig expr` block and are not inferred
- a compile-pass block takes no expectation block; one that follows it makes the case `invalid`

## Zig Test Blocks

Use `zig test` for snippets with executable assertions.

Example:

````md
```zig test
const std = @import("std");

fn isBoundary(idx: usize, len: usize) bool {
    return idx >= len;
}

test "detects upper boundary" {
    try std.testing.expect(isBoundary(4, 4));
}
```
````

Execution:

```bash
zig test src/doctest.zig
```

Expected result:

- exit code `0`
- no timeout

A `zig test` snippet is written as-is. A compiler error makes the case `compile_error`; a failing test, or a process that crashes, makes it `failed`.

The compiler and the test runner write to stderr, so a `text output` or `diagnostic expected` block after a Zig block is matched against stderr. A `json expected` block is matched against stdout.

## Compile-Fail Blocks

Use `zig compile_fail` when docs intentionally show invalid code.

Example:

````md
```zig compile_fail
pub fn broken() void {
    return 1;
}
```

```text output contains
expected type 'void'
```
````

Execution:

- compile the snippet with `zig test --test-no-exec src/doctest.zig`, with the same generated analysis block a compile-pass snippet gets; nothing is executed
- require a compiler error: a non-zero exit with at least one located compiler diagnostic (`file:line:column: error: ...`) for the snippet
- normalize diagnostics
- match optional expected output

Statuses:

- `expected_compile_error`: the compiler rejected the snippet, and the expected output (if any) matched
- `compile_error`: the compiler rejected the snippet but the expected output did not match, or the compiler process crashed
- `failed`: the snippet compiled, or the command failed without a compiler diagnostic for the snippet

If no expected output block is present, any compiler error passes. Specs should prefer expected diagnostic snippets for public docs.

## CLI Example Tests

Use `bash cli` for zentinel command examples.

Example:

````md
```bash cli
zentinel --help
```

```text output
zentinel - Zig-native mutation testing

Usage:
  zentinel <command> [options]
```
````

Rules:

- command must begin with `zentinel`
- the block holds exactly one command line
- no shell pipes by default
- no network commands
- output is normalized before matching
- the command runs in a generated workspace that is a copy of the project (without `.zig-cache`, `zig-out` and `.git`), so it reads the project but can never modify a repository file. The copy's path is reported and normalized as `<project>`.
- every argument is checked as a possible path before the command runs: one that is absolute (`/x`, `\\server\x`, `C:\x`), carries a drive prefix (`C:x`) or has a `..` segment would leave the copy, so the command is rejected. This covers each option value (`--root`, `--config`, `--output`, `--input-report`, `--file`, ...), the value of an `--option=value` spelling, each entry of a comma-separated list (`--scope-files`) and positional paths. Write paths relative to the project, without `..`.
- `zentinel` is the binary that is running the doctest, not whatever `zentinel` is on `PATH`
- a command that breaks these rules is `invalid` with `ZNTL_DOCTEST_COMMAND_REJECTED`; it is never executed and records no command evidence

## JSON Output Tests

Use `json expected` to match JSON output from a previous CLI block or report-producing doctest.

Example:

````md
```bash cli
zentinel --config test/fixtures/arithmetic/zentinel.toml run --report json
```

```json expected subset
{
  "schema_version": "zentinel.report.v1",
  "summary": {
    "survived": 1
  }
}
```
````

Matching:

- parse actual and expected JSON; the whole captured output is parsed, not the bounded excerpt stored in the report
- expected JSON may be a subset only when tagged `subset`
- object key order is ignored
- arrays are order-sensitive unless tagged `unordered`
- schema version must match exactly

## Config Example Tests

Use `toml config` for config snippets.

Example:

````md
```toml config
[project]
name = "example"

[test]
commands = ["zig build test"]
```
````

Execution:

- parse the snippet through the zentinel config parser
- validate defaults
- require no validation errors

A valid config produces no output, so a `toml config` block takes no expectation block; one that follows it makes the case `invalid`. There is no normalized config representation to match a `json expected` block against yet.

Invalid config examples use:

````md
```toml config_fail
[backend]
default = "zir"
```

```text output contains
experimental backend
```
````

## Snapshot Tests

Snapshot blocks use `text output`, `json expected`, or `diagnostic expected`.

Snapshot normalization is defined in `docs/DOCTEST_ARCHITECTURE.md`.

Expectations are matched against the complete captured output. The excerpts stored in a report are bounded (4096 bytes) and are evidence only; they never decide a verdict.

Snapshot updates are never automatic in default doctest runs. Agents must review semantic diffs before updating expected blocks.

## Case Labels

Blocks may include labels:

````md
```zig test case:boundary-check
```
````

Rules:

- labels are project-local identifiers
- labels must match `^[a-z0-9][a-z0-9_-]*$`; a block may carry at most one
- duplicate labels in one file are invalid, also when the other producer holding the label is itself invalid (a label on a stray expectation block holds no case)
- labels appear in reports
- an expectation block labeled `case:<label>` attaches to the preceding producer with that label, wherever it is in the file; a label no producer carries makes the block `invalid`

## Case Grouping

An unlabeled expectation block attaches to the nearest preceding producer block. The implicit group ends at the next producer block, at a Markdown heading, and at any other fenced block. An expectation block with no producer in reach is `invalid`; it is never attached across a heading to an unrelated example.

## Case Identity

Durable doctest case IDs use the `dt_` prefix. The documentation path is lexically normalized first (`./docs/x.md` and `docs//x.md` are `docs/x.md`), so the spelling of `--file` does not change an ID. IDs are derived from project-relative documentation path, case kind, explicit label when present, normalized block grouping metadata, and a content hash of the grouped blocks. Line numbers are evidence and source-ref selectors, not durable ID inputs, so adding unrelated prose outside the case must not change the durable ID.

Duplicate unlabeled cases in the same file are invalid when they have the same case kind, normalized grouping metadata, and grouped-block content hash. The extractor must report them as ambiguous instead of adding line numbers or occurrence indexes to the durable ID. Authors should add explicit case labels when two examples are intentionally identical.

Each case has a canonical anchor line. The anchor line is the first executable or producer block in the group: `zig test`, `zig compile_fail`, `bash cli`, `toml config`, `toml config_fail`, `zig before`, or the producer block paired with `text output` or `json expected`. Expectation-only blocks such as `text output`, `json expected`, and `zig after` are secondary block refs, not source-ref anchors.

Source refs have the form `docs/path.md:line[:label]`. The `line` component resolves only against the case anchor line. The path component is normalized like a `--file` path before it is compared, so `./docs/path.md:3`, `docs//path.md:3` and `docs/path.md:3` select the same case. A label may consist of digits only: `docs/path.md:3:34` is the case labeled `34` at line 3, and only when there is no such case line 34 of a file named `docs/path.md:3`. They are accepted by CLI selectors such as `--case <case-ref>` and `doctest explain <case-ref>` when they resolve to exactly one case in the current extraction or selected doctest report. Examples in this file use illustrative line numbers; executable fixtures must derive source refs from current extraction metadata rather than copying example line numbers. A line pointing only to a secondary expectation block must fail with a case-ref diagnostic instead of guessing the producer case. Reports must store durable `id` values, the anchor `source_ref`, and may also store secondary `block_refs`, source location fields, and labels for display.

### Doctest Mutation Entry IDs

Mutation-aware doctest entry IDs use the `dm_...` prefix. They are durable IDs for individual `case.kind = "mutation"` report entries across killed, survived, skipped, invalid, compile-error, compiler-crash, and timeout outcomes.

For mutation-aware entries, `case.id` is a durable `dm_...` ID. The original ordinary doctest case remains available as `case.mutation.doctest_case_id = "dt_..."`. Mutation-aware entries must not reuse the ordinary `dt_...` value in `case.id`, because one ordinary doctest case may produce multiple documentation mutants and non-survived entries have `case.mutation.survivor_ref = null`.

The deterministic derivation is:

```text
dm_ + first_26_chars(lowercase_unpadded_crockford_base32(sha256(canonical_mutation_case_bytes)))
```

`canonical_mutation_case_bytes` is UTF-8 text with `\n` separators and this exact field order:

```text
zentinel.doctest_mutation_case.v1
doctest_case_id
mutant_id
operator
doc_file
source_ref
normalized_mutated_diff
```

The derivation must not include display order, wall-clock time, absolute paths, command output, result duration, result status, or AI output. `normalized_mutated_diff` uses the same normalization rules as survivor refs. A mutation-aware doctest report must not contain duplicate `dm_...` case IDs.

`source_ref` is part of the derivation and contains the case's anchor line. A `dm_...` ID, and the `ds_...` survivor ref below, therefore identify a documentation mutant within one revision of the document: moving the example to another line changes both, while the `dt_...` ID in `doctest_case_id` stays the same. Use `doctest_case_id` to follow an example across edits.

### Doctest Survivor Refs

Mutation-aware doctest survivor refs use the `ds_` prefix. They are durable selectors for survived documentation mutants inside a selected `zentinel doctest --mutate` report and are consumed by `zentinel doctest explain-survivor <survivor-ref>`.

`survivor_ref` is emitted only when `case.kind = "mutation"` and `case.status = "survived"`. Killed, skipped, invalid, compile-error, compiler-crash, and timeout documentation mutants set `survivor_ref` to `null` and are not valid `explain-survivor` targets.

The deterministic derivation is:

```text
ds_ + first_26_chars(lowercase_unpadded_crockford_base32(sha256(canonical_survivor_bytes)))
```

`canonical_survivor_bytes` is UTF-8 text with `\n` separators and this exact field order:

```text
zentinel.doctest_survivor.v1
doctest_case_id
mutant_id
operator
doc_file
source_ref
normalized_mutated_diff
```

The derivation must not include display order, wall-clock time, absolute paths, command output, result duration, or AI output. `normalized_mutated_diff` uses project-relative paths and `/` separators, with trailing whitespace stripped from each diff line before hashing. A mutation-aware doctest report must not contain duplicate non-null `survivor_ref` values.

## Doctest Reports

`zentinel.doctest.report.v1` is the exact schema target. JSON doctest reports must be deterministic, use project-relative paths, and normalize observation metadata in snapshots.

Minimal valid JSON shape:

```json
{
  "schema_version": "zentinel.doctest.report.v1",
  "run": {
    "id": "doctest_run_01hr7pc9qdyj2f3d7z7me3x1rk",
    "status": "completed",
    "zentinel_version": "0.1.0",
    "zig_version": "0.17.1",
    "command": "zentinel doctest --file docs/CLI_SPEC.md --format json",
    "project_root": "<project>",
    "started_at": "<normalized>",
    "duration_ms": 0
  },
  "summary": {
    "total": 1,
    "passed": 1,
    "failed": 0,
    "compile_error": 0,
    "expected_compile_error": 0,
    "timeout": 0,
    "skipped": 0,
    "invalid": 0
  },
  "cases": [
    {
      "id": "dt_01hr7p6h0v2fj3drdzt9k2a0xe",
      "file": "docs/CLI_SPEC.md",
      "line_start": 47,
      "line_end": 54,
      "source_ref": "docs/CLI_SPEC.md:47:help-output",
      "block_refs": ["docs/CLI_SPEC.md:47:help-output", "docs/CLI_SPEC.md:54:help-output"],
      "kind": "cli",
      "status": "passed",
      "expectation": {
        "mode": "contains",
        "block_ref": "docs/CLI_SPEC.md:54:help-output"
      },
      "command": {
        "original": "zentinel --help",
        "argv": ["zentinel", "--help"],
        "cwd": "<project>",
        "environment_policy": "minimal",
        "shell": false
      },
	      "result": {
	        "exit_code": 0,
	        "timed_out": false,
	        "duration_ms": 0,
	        "stdout_excerpt": "zentinel - Zig-native mutation testing",
	        "stderr_excerpt": "",
	        "normalized_stdout_excerpt": "zentinel - Zig-native mutation testing",
	        "normalized_stderr_excerpt": "",
	        "snapshot": {
	          "expected_excerpt": "zentinel - Zig-native mutation testing",
	          "actual_excerpt": "zentinel - Zig-native mutation testing",
	          "normalized_expected_excerpt": "zentinel - Zig-native mutation testing",
	          "normalized_actual_excerpt": "zentinel - Zig-native mutation testing",
	          "match_mode": "contains",
	          "expected_block_ref": "docs/CLI_SPEC.md:54:help-output",
	          "actual_ref": "stdout",
	          "matched": true
	        },
	        "failure_summary": ""
	      },
      "diagnostics": [],
      "advisory": {
        "ai": null
      }
    }
  ]
}
```

Report field rules (every string in the report is valid UTF-8: a byte of a file name, command, diagnostic or captured output that is not part of a valid UTF-8 sequence is written as U+FFFD, as in the mutation report, `docs/REPORT_FORMAT.md`, Text Encoding):

| Field | Rule |
| --- | --- |
| `schema_version` | Constant `zentinel.doctest.report.v1`. |
| `run.status` | `completed`, `failed`, or `internal_error`. |
| `run.command` | The invocation in canonical form: `zentinel doctest --file <doc> --format <text\|json>` for one document, `zentinel doctest --format <text\|json>` for the default documentation set, and `zentinel doctest --mutate --file <doc>` for a mutation-aware run. |
| `run.error` | `run.error` is required and null for `completed` or `failed`; for `internal_error` it is a closed object with required `code`, `message`, and `phase`, optional bounded `details`, and no AI-generated explanation. |
| `summary` | For normal `zentinel doctest`, counts every entry in `cases` and includes every ordinary doctest status key; `total` equals the sum of ordinary status-count fields. For `zentinel doctest --mutate`, this same top-level summary counts only the ordinary (preflight) entries, while mutation-aware entries (`dm_...` IDs) are counted only in `summary.mutation`. |
| `cases` | Sorted by project-relative file path, anchor line, and durable case ID. In a `--mutate` report an ordinary entry precedes the mutation-aware entries derived from it. |
| `case.id` | Durable `dt_...` ID for ordinary cases; durable `dm_...` ID for mutation-aware entries. |
| `case.source_ref` | Anchor-line source ref for selectors. |
| `case.block_refs` | All grouped block refs, including secondary expectation blocks. |
| `case.kind` | One of the exact values from the Doctest Case Kind Enum. |
| `case.status` | One of the allowed statuses listed above. |
| `case.command` | Structured command evidence when the case executes a command, otherwise `null`. `cwd` is `<project>` for a CLI example (its copy of the project) and `<workspace>` for a Zig case, whose `argv` is the stable workspace-relative `zig test src/doctest.zig`. A rejected CLI command was not executed and has `null`. `argv` is never empty. |
| `case.result` | Bounded deterministic execution, normalization, and mismatch evidence when available. Present whenever a command ran or snapshot evidence exists, including config cases. Excerpts are strings: bytes of captured output that are not valid UTF-8 are replaced with U+FFFD. Every excerpt is taken from the full captured stream and bounded last, so it is the same on every run and machine: `stdout_excerpt`, `stderr_excerpt` and `snapshot.actual_excerpt` mask run- and machine-specific text as mutation command evidence does (an absolute path becomes `<path>`, a `0x` address `0x<addr>`, a panic's thread id `<tid>`), and the `normalized_*` excerpts apply the doctest normalization rules (`docs/DOCTEST_BLOCK_FORMATS.md`). |
| `case.result.snapshot` | Required when output matching or snapshot evidence exists; otherwise `null`. Non-null snapshot objects require `expected_excerpt`, `actual_excerpt`, `normalized_expected_excerpt`, `normalized_actual_excerpt`, `match_mode`, `expected_block_ref`, `actual_ref`, and `matched`. |
| `case.diagnostics` | Array of compiler-like diagnostics with stable error codes for invalid or failing cases. A case skipped by `skip:<os>` carries one `ZNTL_DOCTEST_SKIPPED_ON_PLATFORM` entry naming the token, and has `null` `command` and `result`. |
| `case.advisory.ai` | Optional advisory AI payload; never required for deterministic doctest execution. |

`additionalProperties` should be false for the report envelope, run object, summary object, case object, command object, result object, diagnostic object, and advisory object unless a future schema version explicitly opens a field.

Snapshot field rules:

| Field | Rule |
| --- | --- |
| `snapshot.expected_excerpt` | Bounded excerpt from the expected output block or diagnostic expectation. |
| `snapshot.actual_excerpt` | Bounded excerpt from the actual command output, compiler diagnostic, JSON output, or report field. |
| `snapshot.normalized_expected_excerpt` | Expected excerpt after doctest normalization. |
| `snapshot.normalized_actual_excerpt` | Actual excerpt after doctest normalization. |
| `snapshot.match_mode` | One of `exact`, `contains`, `regex`, `json`, `json_subset`, `json_unordered`, or `diagnostic`. |
| `snapshot.expected_block_ref` | Secondary block ref for the expected block, or `null` only when the expectation is implicit. |
| `snapshot.actual_ref` | One of `stdout`, `stderr`, `diagnostic`, `json`, or `report`. |
| `snapshot.matched` | Boolean result of deterministic matching. |

Failure report rules:

- Invalid blocks are emitted as `status = "invalid"` with a diagnostic using the documented doctest error code. They have no command, result, or expectation evidence. See "Invalid Doctests" for the entry's `kind` and ID.
- Snapshot mismatches are emitted as `status = "failed"` with `case.result.snapshot.matched = false` plus expected, actual, and normalized excerpts in the snapshot object.
- Compile failures in `zig compile_fail` cases are `expected_compile_error` when they match the expected diagnostic and `compile_error` when they do not. `expected_compile_error` is counted under its own summary key and is successful for CLI exit behavior.
- Timeouts include `timed_out = true`, a `null` exit code, and bounded output excerpts.
- Doctest reports must not include AI-generated explanations unless the user invoked an AI command or a future task explicitly adds advisory report enrichment.

## Mutation-Aware Doctest Reports

The stable `zentinel doctest --mutate` report extension keeps `schemas/doctest.report.v1.schema.json` and the report fixtures synchronized with the exact contract in this section.

Normal `zentinel doctest` reports use the ordinary doctest statuses listed above. Mutation-aware entries use `case.kind = "mutation"` and a shared mutation-result status:

```text
killed
survived
compile_error
compiler_crash
timeout
skipped
invalid
```

For `zentinel doctest --mutate`, `cases` contains the ordinary preflight doctest entries (every case of the document, exactly as a normal run reports them, invalid entries included) and the mutation entries. The run metadata is the real run: `run.id`, versions, `started_at`, and `command` (`zentinel doctest --mutate --file <doc>`). `summary` keeps the normal doctest status keys for the preflight doctest run and adds a `mutation` object at `summary.mutation` with these integer keys:

```text
total
killed
survived
compile_error
compiler_crash
timeout
skipped
invalid
```

`summary.total` equals the number of ordinary non-mutation doctest entries in `cases`. It must not include mutation entries. `summary.mutation.total` equals the number of entries where `case.kind = "mutation"`. It must not include preflight entries. The ordinary status-count fields and the mutation status-count fields are separate partitions; a case is counted in exactly one of them.

A mutation-aware entry is an entry with `case.kind = "mutation"` and a `dm_...` ID. `case.mutation` is required and non-null for it, and absent for every ordinary entry. The object is closed with `additionalProperties: false` and contains:

| Field | Rule |
| --- | --- |
| `mutant_id` | Durable `m_...` shared mutant ID for the documentation mutant. |
| `doctest_case_id` | Durable `dt_...` ID of the normal doctest case that was mutated. |
| `survivor_ref` | Durable `ds_...` survivor ref when `case.status = "survived"`; otherwise `null`. |
| `operator` | Stable mutator operator name from `docs/MUTATOR_SPEC.md`. |
| `operator_stability` | `stable`, `preview`, or `experimental`. |
| `backend` | `ast` for stable doctest mutation; `zir` remains experimental only. |
| `backend_stability` | `stable` or `experimental`. |
| `doc_file` | Project-relative documentation path that owns the doctest case. |
| `doc_line` | One-based anchor line for display and diagnostics only. |
| `source_ref` | Anchor-line source ref for the selected doctest case. |
| `mutated_diff` | Line-level diff of the documentation mutant, one array element per line: every snippet line the mutated span touches, each prefixed `- `, then the same lines with the replacement applied, each prefixed `+ ` (`["- if (idx >= len) return error.OutOfBounds;", "+ if (idx > len) return error.OutOfBounds;"]`). The indentation those lines share is removed and trailing whitespace is stripped, so two mutants of one line have different diffs. |
| `runner_evidence` | Closed object copied from deterministic mutated-doctest command evidence. |

`case.mutation.runner_evidence` contains:

| Field | Rule |
| --- | --- |
| `status` | Same value as `case.status`. |
| `command` | Structured command evidence or `null` when the mutant was skipped before command execution. |
| `exit_code` | Integer process exit code or `null` for timeout/skipped/no process. |
| `timed_out` | Boolean timeout evidence. |
| `failure_kind` | Runner outcome class copied from deterministic command evidence: `none`, `compile_error`, `test_failure`, `compiler_crash`, `timeout`, `skipped`, or `invalid` (the snippet could not be turned into mutants, or the mutated snippet could not be run; no command ran). Survivor assistance reads this field instead of inferring the outcome class from prose. |
| `stdout_excerpt`, `stderr_excerpt`, `failure_summary` | Bounded normalized excerpts. |
| `skip_reason` | Stable skip reason string for skipped mutation entries; otherwise `null`. |

Mutation-aware case entries must not reuse the ordinary `dt_...` value in `case.id`. They must copy the ordinary case location fields (`file`, `source_ref`, `block_refs`, `line_start`, and `line_end`) and preserve the original ordinary case ID in `case.mutation.doctest_case_id` so selectors and AI evidence can join normal doctest results to documentation mutants without line-number-derived IDs.

Which cases are mutated:

- only `zig test` cases, and only those whose ordinary entry is `passed` (expectation blocks included)
- a `zig test` case that did not pass yields one `skipped` mutation entry with `skip_reason = "normal_doctest_did_not_pass"`; no mutant is executed for it
- a case with no behavioral assertion yields one `skipped` entry with `skip_reason = "no_behavioral_assertion"`. A snippet has one when it declares a `test` and uses `try`, an `expect`-prefixed call, an `assert` call (`std.debug.assert`), `return error.X`, `@panic` or `unreachable`, or when the case has an expectation block (`docs/DOCTEST_MUTATION_STRATEGY.md`, "Behavioral Assertions")

Each mutated snippet runs as `zig test src/doctest.zig` in its own generated workspace (`cwd` `<workspace>`), which is removed when the command returns. Snippet mutants are generated as `run` generates them, including its AstGen filter: a candidate that would leave a name unused is not generated (`docs/MUTATOR_SPEC.md`, "Uncompilable candidates"). The same candidates are what a `zig before`/`zig after` pair is validated against, so a pair documenting such a mutation is `failed`.

How a mutant is judged:

- the unmutated snippet is run first under the same runner; if its test fails or its output no longer satisfies every expectation block, the case yields one `skipped` entry (`normal_doctest_did_not_pass`)
- a mutant whose `zig test` fails is `killed` (or `compile_error`, `timeout`, ... from the command evidence)
- a mutant whose snippet could not be run at all (its workspace could not be created, `zig` could not be started) is `invalid`, never `killed`: `failure_kind` is `invalid`, `exit_code` is `null`, and `failure_summary` reads `ZNTL_DOCTEST_WORKSPACE_FAILED: the mutated snippet could not be run: <error>`
- a mutant whose `zig test` passes is matched against every expectation block of the case (`text output`, `json expected`, `diagnostic expected`), with the same streams, normalization and match modes an ordinary run uses. If one does not match, the mutant is `killed`: `failure_kind` is `test_failure` and `failure_summary` reads `ZNTL_DOCTEST_SNAPSHOT_MISMATCH: output does not match the expectation block at <block ref>`. Only a mutant that passes its test and matches every expectation is `survived`.

### Mutation examples

A `zig before` + `zig after` pair is an ordinary case with `case.kind = "mutation"`: it keeps a `dt_...` ID, uses the ordinary statuses, and has no `case.mutation` object.

- In a normal `zentinel doctest` run the pair is `skipped`.
- In a `zentinel doctest --mutate` run the pair is validated: `passed` when one stable mutator applied to the `before` block produces exactly the `after` block (trailing whitespace ignored), `failed` with `ZNTL_DOCTEST_SNAPSHOT_MISMATCH` when none does, and `invalid` when the `before` block is not parseable Zig. Nothing is executed. Both blocks must be complete top-level Zig (declarations, not bare statements).

Exit code: `zentinel doctest --mutate` exits `1` when an ordinary entry has a status other than `passed`, `skipped`, or `expected_compile_error`, exactly like `zentinel doctest`. Surviving documentation mutants are reported and do not change the exit code.

## Invalid Doctests

Invalid doctests include:

- ambiguous expectation grouping
- duplicate unlabeled identical cases in the same file
- duplicate case labels in the same file, and labels that do not match the label pattern
- unsupported fence tags, more than one kind or match mode on a fence, and a kind or match mode the fence language does not take (see `docs/DOCTEST_BLOCK_FORMATS.md`)
- a doctest fence that is unterminated, closed with a different fence length, written with `~~~`, or placed inside a blockquote
- a fence with no info string that would hide a doctest fence after it (a stray closing fence; see `docs/DOCTEST_BLOCK_FORMATS.md`)
- a `json expected` block whose content is not valid JSON
- CLI blocks that do not start with `zentinel`, or that hold more than one command line
- expectation blocks without a producer, and expectation blocks whose `case:` label matches no producer
- an expectation block after a producer that takes none (`zig`, `toml config`, a mutation example)
- mutation `before` without matching `after`, and `after` without `before`
- a case whose workspace could not be created, or whose command could not be started in it (`ZNTL_DOCTEST_WORKSPACE_FAILED`, the message names the program and the error): nothing ran, so the case is never `failed` or `compile_error`
- nondeterministic examples without explicit normalization

Invalid doctests fail the doctest command: each one is a `status = "invalid"` entry in `cases`, counted in `summary.invalid`, and the command exits `1`. None of them is dropped or skipped silently.

An invalid entry is located like any other case (`file`, `line_start`, `line_end`, `source_ref`, `block_refs`) and can be selected with `--case`. Its `kind` is the kind its producer block would have had; an expectation block with no producer is reported with the kind of its language's producer (`zig_compile_pass`, `config`, `mutation` for a stray `zig after`) or `cli` for `text`, `json` and `diagnostic` blocks. Its `dt_...` ID is derived from the same inputs as a valid case's. Identical duplicate cases share one ID and are reported as one invalid entry whose `block_refs` list every occurrence.

Fenced blocks inside an HTML comment are not documentation and are ignored.
