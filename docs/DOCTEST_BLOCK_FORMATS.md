# Doctest Block Formats

This document defines every supported doctest fenced block format. Agents must use these formats for executable documentation. When executable examples are required and how their evidence is recorded are defined in `docs/DOCTEST_POLICY.md`, and the case kinds, identity, and report shape are in `docs/DOCTEST_SPEC.md`.

## Info String Grammar

```text
<language> [kind] [match-mode] [case:<label>] [zero-or-more key:value metadata entries]
```

Examples:

```text
zig test
zig compile_fail
json expected subset
text output contains
bash cli case:help
toml config
```

Unknown tags are invalid unless a future task updates this document.

Tag rules (a fence that breaks one is an `invalid` case, never silently treated as something else):

- at most one kind, one match mode, and one `case:<label>` per fence
- a label matches `^[a-z0-9][a-z0-9_-]*$`
- each language takes only its own kinds:

| Language | Kinds |
| --- | --- |
| `zig` | none (compile-pass), `test`, `compile_fail`, `before`, `after` |
| `bash` | `cli` |
| `toml` | `config`, `config_fail` |
| `json` | `expected` |
| `text` | `output` |
| `diagnostic` | `expected` |

- match modes belong to expectation blocks only: `text output` takes `exact`, `contains`, or `regex`; `json expected` takes `exact`, `subset`, or `unordered`
- `skip:<os>` takes `windows`, `macos`, or `linux`, at most once per fence, and only on a block that runs (see "Skipping on one platform")

## Common Extraction Rules

- fenced blocks must use backticks. A `~~~` fence is an ordinary Markdown code fence and documentation-only; a `~~~` fence that carries doctest tags is `invalid`.
- Supported doctest fences use exactly three or four backticks.
- opening and closing doctest fences must use the same supported length; a doctest fence closed by a longer fence, or never closed, is `invalid`
- longer backtick fences are documentation-only until a future task explicitly extends parser support
- a fence opens only when the backticks start the line (after optional indentation) and the info string contains no backtick, so an inline code span such as `` ```zig test`` `` in prose is not a fence
- indentation before a fence is ignored, whatever its depth (a fence inside a list item is still a fence). The same amount of leading whitespace, at most, is removed from each content line.
- a fence may also start a list item's line (`- ```zig test`, after `-`, `*`, `+`, `1.` or `1)` and at least one space). The marker and the spaces after it count as the fence's indentation, so the item's content indentation is removed from each content line, as CommonMark does. A list-item line never closes a fence.
- a fence with no info string that encloses a line opening a doctest fence at least as long as itself is `invalid`: it is a stray closing fence whose opener was not recognized, and as documentation it would hide that doctest. The line is reported and parsing continues right after it, so the doctests below still run. A longer info-less fence that shows a shorter doctest fence as an example is documentation.
- apart from that de-indentation, content is preserved exactly before normalization
- a fence inside a blockquote (`>`) is not supported: one that carries doctest tags is `invalid`
- fences inside an HTML comment (`<!-- ... -->`) are ignored
- block line numbers are 1-based
- cases are sorted by file path, line start, and durable case ID

Grouping:

- an unlabeled expectation block attaches to the nearest preceding producer block
- the implicit group ends at the next producer block, at a Markdown heading (ATX `#` or setext underline), and at any other fenced block
- an expectation block labeled `case:<label>` attaches to the preceding producer carrying the same label, wherever it is in the file
- an expectation block that reaches no producer is `invalid`

## Skipping on one platform

An example that cannot run on one platform declares it with `skip:<os>` on its producer block:

```text
bash cli skip:windows
```

On that platform the case is reported `skipped` and nothing is materialized or executed: the entry has no `command` or `result` evidence and one diagnostic, `ZNTL_DOCTEST_SKIPPED_ON_PLATFORM`, whose message names the token (`not run on windows (skip:windows)`). A skipped case does not fail the run. On every other platform the token has no effect: the case runs and its expectations are matched as usual.

Rules:

- the value is `windows`, `macos`, or `linux`; any other value is `invalid` (`ZNTL_DOCTEST_UNSUPPORTED_TAG`), so a misspelling never leaves the example running where it was meant to be skipped
- at most one `skip:` per fence
- only blocks that run take it: `zig`, `zig test`, `zig compile_fail`, `bash cli`, `toml config`, `toml config_fail`. On an expectation block, a `zig before`/`zig after` pair or a documentation-only fence it is `invalid`
- the token does not change the case's durable ID (`docs/DOCTEST_SPEC.md`)
- the prose next to the example says why it cannot run there

## `zig`

````md
```zig
pub fn add(a: i32, b: i32) i32 {
    return a + b;
}
```
````

Semantics:

- compile-pass snippet
- no test assertions required
- fails if compiler rejects the generated file

Execution:

- write to `src/doctest.zig` in a generated workspace, followed by a generated `test` block that references every top-level declaration so the compiler analyses each one (Zig would otherwise skip unused declarations)
- run `zig test src/doctest.zig` with the workspace as the working directory

Matching:

- success is exit code `0`
- a compiler error is `compile_error`; a failing `test` block inside the snippet is `failed`
- Plain `zig` compile-pass blocks must not consume `text output`; use `zig test` or `bash cli` when expected output is part of the example.

## `zig test`

````md
```zig test
const std = @import("std");

test "example" {
    try std.testing.expect(true);
}
```
````

Semantics:

- executable Zig test snippet
- must pass under `zig test`

Execution:

```bash
zig test src/doctest.zig
```

Matching:

- success is exit code `0`
- a compiler error is `compile_error`; a failing test is `failed`
- output may be matched by following `text output`. The Zig compiler and test runner write to stderr, so a text or diagnostic expectation after any Zig block is matched against stderr; a `json expected` block is matched against stdout.

## `zig compile_fail`

````md
```zig compile_fail
pub fn broken() void {
    return 1;
}
```
````

Semantics:

- snippet must fail compilation

Execution:

- compile with the same wrapper as `zig`, without executing anything (`zig test --test-no-exec src/doctest.zig`)
- require a compiler error: a non-zero exit together with a located compiler diagnostic for the snippet

Matching:

- any compiler error passes (`expected_compile_error`) if no expected block follows
- a snippet that compiles, and a command that fails for another reason (no compiler diagnostic), is `failed`
- following `text output` or `diagnostic expected` may constrain diagnostics; a mismatch is `compile_error`

## `zig before`

````md
```zig before
fn inBounds(idx: usize, len: usize) bool {
    return idx < len;
}
```
````

Semantics:

- source before mutation
- used by mutator spec and `doctest --mutate`
- must be complete top-level Zig (declarations), because the mutators work on a parsed file

Execution:

- no normal execution by itself: a normal `zentinel doctest` run reports the pair `skipped`
- must pair with `zig after`

Matching:

- `zentinel doctest --mutate` verifies that one stable mutator applied to this block produces the `zig after` block

## `zig after`

````md
```zig after
fn inBounds(idx: usize, len: usize) bool {
    return idx <= len;
}
```
````

Semantics:

- expected source after mutation
- must follow a matching `zig before`

Matching:

- exact source comparison against the mutator's output, ignoring leading and trailing whitespace
- a pair takes no further expectation block

## `json expected`

````md
```json expected
{
  "schema_version": "zentinel.report.v1"
}
```
````

Semantics:

- expected JSON output from preceding executable block

Execution:

- no direct execution
- parses as JSON during doctest planning: a block that is not valid JSON makes its case `invalid` with `ZNTL_DOCTEST_INVALID_BLOCK` (`json expected block is not valid JSON`), and the producer is not run

Matching:

- exact semantic JSON by default
- `subset` allows an expected object to omit keys the actual object has
- arrays remain order-sensitive unless tagged `unordered`; under `subset` an expected array must match the leading elements of the actual array, which may have more

Normalization:

- key order ignored
- whitespace ignored
- numbers compare as JSON numbers

## `text output`

````md
```text output
created zentinel.toml
```
````

Semantics:

- expected stdout/stderr output from preceding executable block: stdout for a CLI example and for the diagnostic of a `toml config_fail` block, stderr for a Zig block
- the whole captured output is matched; the excerpt stored in the report is bounded and never decides the verdict

Matching modes:

| Tag | Rule |
| --- | --- |
| none | exact normalized text match |
| `contains` | expected lines appear in order |
| `regex` | expected content is a regular expression |

Default is exact.

Regex rules:

- the pattern is the block content without its final newline; a multi-line block is one pattern whose lines are joined by `\n`
- the pattern is searched anywhere in the normalized output unless anchored
- `^` at the start of the pattern anchors at the start of the output; `$` at the end of the pattern anchors at the end of the output, where the output's trailing newlines do not count. Neither is a per-line anchor.
- supported syntax: literals, `.` (any byte but newline), `\d`, `\w`, `\s`, `\` before any other byte for a literal, classes `[a-z]` and `[^a-z]`, and the quantifiers `*`, `+`, `?` on a single atom. There are no groups or alternation.
- a pattern with more than 256 quantifiers, or one that exhausts the matcher's step budget, does not match
- an empty pattern matches only empty output

Normalization:

- line endings to `\n`
- trim trailing whitespace on every line (trailing whitespace is volatile across editors; applied unconditionally)
- replace absolute project root with `<project>`
- replace temp directories with `<tmp>`
- always strip ANSI color escape sequences

## `diagnostic expected`

````md
```diagnostic expected
error[ZNTL_CONFIG_UNKNOWN_KEY]: unsupported config key
```
````

Semantics:

- expected compiler-like diagnostic
- primarily for compile-fail and config-fail cases

Matching:

- normalized path and line comparison
- exact error code comparison when present

## `bash cli`

````md
```bash cli
zentinel version
```
````

Semantics:

- zentinel CLI example

Execution:

- run through doctest CLI executor, as direct argv with no shell
- command must start with `zentinel`; the binary executed is the one running the doctest
- the block is exactly one command line
- shell metacharacters are invalid by default
- `zentinel doctest` cannot be run from inside a doctest (see `docs/DOCTEST_SPEC.md`, "Command Surface")

Matching:

- following `text output`, `json expected`, or exit-code metadata

Reserved metadata (parsed but **not yet enforced** — these tokens are accepted
without error but currently have no effect on matching or execution):

```text
exit:0
exit:2
cwd:fixture
```

A `cli` block today asserts only on stdout matching; its exit code is interpreted
by the runner (non-zero is `failed`) rather than pinned by an `exit:` token.

The command runs at the root of a generated copy of the project (everything but
`.zig-cache`, `zig-out` and `.git`), never in the repository itself. It sees the
project's files and config, and anything it writes lands in the copy, which is
removed when the case finishes. Directories listed in `project.workspace_siblings`
are not linked next to the copy.

## `toml config`

````md
```toml config
[project]
name = "example"

[test]
commands = ["zig build test"]
```
````

Semantics:

- valid zentinel config example

Execution:

- parse and validate through config module

Matching:

- pass when valid
- takes no expectation block: a valid config produces no output, and there is no normalized config representation yet. A `json expected` or `text output` block after `toml config` makes the case `invalid`.

## `toml config_fail`

````md
```toml config_fail
[backend]
default = "zir"
```
````

Semantics:

- invalid config example

Execution:

- parse and validate
- require diagnostic failure

Matching:

- following `text output contains` or `diagnostic expected` should match error (`error[<code>]: <message>`)

## Unsupported Blocks

The following are documentation-only unless explicitly tagged with a supported doctest kind:

```text
text
json
bash
diff
mermaid
```

Rationale:

- ordinary docs should remain readable
- executable behavior must be explicit
- no agent should infer execution from prose

## Normalization Rules

All doctest matching applies:

- forward slash `/` is the canonical path separator in normalized output; backslash path separators are NOT converted (content such as regex escapes may legitimately contain backslashes, and the temp-directory matchers are Unix-only)
- project root replaced with `<project>`
- temporary directories replaced with `<tmp>`: an absolute path that starts with `/tmp/`, `/var/folders/` or `/private/var/folders/`. A relative or project path that merely contains a `tmp` component (`src/tmp/a.zig`, `<project>/tmp/a.zig`) is left alone.
- duration values replaced with `<duration>`: an integer or decimal count of `ns`, `us` or `ms` (`12ms`, `1.25ms`), or a decimal count of seconds (`1.5s`), standing as its own word (not after a letter, digit, `_` or `.`, and not followed by a letter, digit or `_`). A whole number followed by `s` (`5s`, `1990s`) is kept, because it is as likely a count or a decade as a time, and so is a version such as `0.17.1s`; match a whole-second timing with a `regex` expectation.
- run IDs replaced with `<run-id>`: a whole `doctest_run_...` id, and a mutation run id of the form `run_<hex>_<16 hex>`
- a panic header's thread id replaced with `<tid>`: `thread 9249 panic:` becomes `thread <tid> panic:`
- the Zig test runner's random seed replaced with `<seed>`: `--seed=0x5e469035` becomes `--seed=<seed>`
- a stack-trace frame address replaced with `0x<addr>`: `: 0x124eee7 in idx` becomes `: 0x<addr> in idx`. Other hex values are kept.
- generated doctest workspace paths replaced with `.zig-cache/zentinel/doctest/<workspace>`
- ANSI color escape sequences are always stripped

Nothing else is rewritten. A date, an ISO timestamp, or any other number a program prints is part of its output; match a value that changes between runs with a `regex` or `contains` expectation.
