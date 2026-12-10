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

## Common Extraction Rules

- fenced blocks must use backticks
- Supported doctest fences use exactly three or four backticks.
- opening and closing doctest fences must use the same supported length
- longer backtick fences are documentation-only until a future task explicitly extends parser support
- content is preserved exactly before normalization
- block line numbers are 1-based
- cases are sorted by file path, line start, and block index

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

- write to `src/doctest.zig`
- compile with deterministic Zig command

Matching:

- success is exit code `0`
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
- output may be matched by following `text output`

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

- compile with the same wrapper as `zig`
- require non-zero compiler exit

Matching:

- any compile failure passes if no expected block follows
- following `text output` or `diagnostic expected` may constrain diagnostics

## `zig before`

````md
```zig before
if (idx >= len) return error.OutOfBounds;
```
````

Semantics:

- source before mutation
- used by mutator spec and future `doctest --mutate`

Execution:

- no normal execution by itself
- must pair with `zig after`

Matching:

- future mutation-aware mode verifies documented transformation exists

## `zig after`

````md
```zig after
if (idx > len) return error.OutOfBounds;
```
````

Semantics:

- expected source after mutation
- must follow a matching `zig before`

Matching:

- exact normalized source comparison for mutation output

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
- parses as JSON during doctest planning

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

- expected stdout/stderr output from preceding executable block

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

- run through doctest CLI executor
- command must start with `zentinel`
- shell metacharacters are invalid by default

Matching:

- following `text output`, `json expected`, or exit-code metadata

Reserved metadata (parsed but **not yet enforced** — these tokens are accepted
without error but currently have no effect on matching or execution):

```text
exit:0
exit:2
cwd:fixture
```

A `cli` block today asserts only on stdout/stderr matching; the command runs from
the project root and its exit code is interpreted by the runner rather than
pinned by an `exit:` token.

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
- optional following `json expected` may match normalized config representation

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

- following `text output contains` or `diagnostic expected` should match error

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
- duration values replaced with `<duration>`
- run IDs replaced with `<run-id>`: a whole `doctest_run_...` id, and a mutation run id of the form `run_<hex>_<16 hex>`
- generated doctest workspace paths replaced with `.zig-cache/zentinel/doctest/<workspace>`
- ANSI color escape sequences are always stripped
