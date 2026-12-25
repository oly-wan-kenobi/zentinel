# AI Context Schema

This document defines the normalized JSON context zentinel may pass to AI providers. The schema is deterministic, privacy-filtered, and advisory-only.

## Envelope

This example is a minimal valid payload shape. Do not use empty placeholder objects in fixtures or snapshots; every nested object must satisfy `schemas/ai.context.v1.schema.json`.

```json
{
  "schema_version": "zentinel.ai.context.v1",
  "flow": "explain",
  "created_by": "zentinel",
  "provider_mode": "stub",
  "privacy": {
    "redactions_applied": [],
    "source_context_policy": "minimal",
    "remote_allowed": false
  },
  "project": {
    "name": "example",
    "root_label": "<project>",
    "zig_version": "0.17.1",
    "zentinel_version": "0.1.0"
  },
  "mutant": {
    "id": "m_01hr7p6h0v2fj3drdzt9k2a0xe",
    "display_id": 42,
    "backend": "ast",
    "backend_stability": "stable",
    "operator": "comparison_boundary",
    "operator_stability": "stable",
    "file": "src/range.zig",
    "span": {
      "byte_start": 310,
      "byte_end": 312,
      "line_start": 12,
      "column_start": 13,
      "line_end": 12,
      "column_end": 15
    },
    "original": ">=",
    "replacement": ">",
    "diff": [
      "- if (idx >= items.len) return error.OutOfBounds;",
      "+ if (idx > items.len) return error.OutOfBounds;"
    ],
    "expected_compile": "compiles"
  },
  "result": {
    "status": "survived",
    "mode": "Debug",
    "commands": [
      {
        "command": {
          "original": "zig test src/range.zig",
          "argv": ["zig", "test", "src/range.zig"],
          "cwd": "<project>",
          "environment_policy": "minimal",
          "shell": false
        },
        "phase": "mutant",
        "status": "passed",
        "exit_code": 0,
        "timed_out": false,
        "failure_kind": "none",
        "duration_ms_normalized": "<duration>",
        "evidence": {
          "stdout_excerpt": "",
          "stderr_excerpt": "",
          "failure_summary": ""
        },
        "skip_reason": null
      }
    ],
    "phase": "mutant",
    "duration_ms_normalized": "<duration>",
    "evidence": {
      "stdout_excerpt": "",
      "stderr_excerpt": "",
      "failure_summary": ""
    },
    "skip_reason": null
  },
  "source_context": {
    "policy": "minimal",
    "language": "zig",
    "before_lines": 1,
    "after_lines": 1,
    "snippet": [
      "pub fn get(items: []const u8, idx: usize) !u8 {",
      "    if (idx >= items.len) return error.OutOfBounds;",
      "    return items[idx];"
    ],
    "symbols": [
      {
        "kind": "function",
        "name": "get",
        "line": 11
      }
    ]
  },
  "test_context": {
    "selection_reason": "same_file_target",
    "selected_tests": [
      {
        "name": "get returns element",
        "file": "src/range.zig",
        "line": 18
      }
    ],
    "baseline_status": "passed",
    "same_file_tests_excluded_from_mutation": true
  },
  "operator": {
    "name": "comparison_boundary",
    "category": "boundary",
    "equivalent_risks": [
      "boundary value not reachable",
      "tests do not exercise equality case"
    ],
    "suggested_test_focus": [
      "idx == items.len",
      "idx == items.len - 1"
    ]
  }
}
```

`project.name` is the config's `project.name`. When there is none (no `zentinel.toml`, or one that omits the key), it is the project root directory's name, and `example` only when no directory name is available, as `docs/CONFIG_SPEC.md` defines for `project.name`.

## Flow Values

Allowed `flow` values:

```text
explain
suggest
review_tests
```

## Mutant Object

```json
{
  "id": "m_01hr7p6h0v2fj3drdzt9k2a0xe",
  "display_id": 42,
  "backend": "ast",
  "backend_stability": "stable",
  "operator": "comparison_boundary",
  "operator_stability": "stable",
  "file": "src/range.zig",
  "span": {
    "byte_start": 310,
    "byte_end": 312,
    "line_start": 12,
    "column_start": 13,
    "line_end": 12,
    "column_end": 15
  },
  "original": ">=",
  "replacement": ">",
  "diff": [
    "- if (idx >= items.len) return error.OutOfBounds;",
    "+ if (idx > items.len) return error.OutOfBounds;"
  ],
  "expected_compile": "compiles"
}
```

`id` is the canonical mutant reference. `display_id` is included only for human-readable correlation with the selected report and must not be treated as durable. `backend_stability` describes only the backend (`stable` or `experimental`). `operator_stability` describes the mutator operator (`stable`, `preview`, or `experimental`) and follows `docs/MUTATOR_SPEC.md`.

`backend_version` is intentionally omitted from AI context v1. It is internal identity/cache evidence and must not be sent to AI providers without a versioned schema change.

## Result Object

```json
{
  "status": "survived",
  "mode": "Debug",
  "commands": [
    {
      "command": {
        "original": "zig test src/range.zig",
        "argv": ["zig", "test", "src/range.zig"],
        "cwd": "<project>",
        "environment_policy": "minimal",
        "shell": false
      },
      "phase": "mutant",
      "status": "passed",
      "exit_code": 0,
      "timed_out": false,
      "failure_kind": "none",
      "duration_ms_normalized": "<duration>",
      "evidence": {
        "stdout_excerpt": "",
        "stderr_excerpt": "",
        "failure_summary": ""
      },
      "skip_reason": null
    }
  ],
  "phase": "mutant",
  "duration_ms_normalized": "<duration>",
  "evidence": {
    "stdout_excerpt": "",
    "stderr_excerpt": "",
    "failure_summary": ""
  },
  "skip_reason": null
}
```

Allowed `status` values:

```text
killed
survived
compile_error
compiler_crash
timeout
skipped
invalid
```

AI receives status as read-only evidence.

`result.skip_reason` is required and non-null when `result.status = "skipped"`; all other result statuses set it to `null`.

The `commands` array mirrors mutant command results from the canonical report schema with snapshot-normalized durations. Each command entry requires `failure_kind`. Each entry includes the original display command, parsed argv with non-empty `argv[0]`, normalized cwd label, `environment_policy: "minimal"`, `shell: false`, `phase: "mutant"`, command status, `failure_kind`, exit evidence, and `skip_reason`. AI mutant context uses `phase: "mutant"` because baseline failures are represented at report run level instead of as mutant results.

`stdout_excerpt` and `stderr_excerpt` are capped at 4096 UTF-8 bytes before AI context construction, matching `docs/SANDBOX_SECURITY.md` and the report command-evidence bound. Truncation must occur at a safe character boundary so emitted JSON remains valid UTF-8.

## Source Context

```json
{
  "policy": "minimal",
  "language": "zig",
  "before_lines": 1,
  "after_lines": 1,
  "snippet": [
    "pub fn get(items: []const u8, idx: usize) !u8 {",
    "    if (idx >= items.len) return error.OutOfBounds;",
    "    return items[idx];"
  ],
  "symbols": [
    {
      "kind": "function",
      "name": "get",
      "line": 11
    }
  ]
}
```

`source_context` shows the source around the mutant, read from the project when the AI command runs. The mutated file is read only when its report `file` is a relative `.zig` path with no `..` segment and no root, drive, `~`, backslash or control character, and only as a regular file inside the project root, reached without a symlinked component, within the 64 MiB source read limit. Its bytes at `span.byte_start..byte_end` must still be the mutant's `original`, and the span must still start on `span.line_start`: a file edited since the run shows nothing rather than the wrong lines.

The snippet holds every line the span touches, `before_lines` lines before it and `after_lines` after it (fewer at the start or end of the file), each without its line break and with a trailing `\r` dropped, so its first line is line `max(1, span.line_start - before_lines)`. `before_lines` and `after_lines` are both `ai.source_context_lines`, cut so the snippet stays within 256 lines. The snippet is redacted with the whole file in view, so a secret is recognized wherever the snippet starts: a value whose key is on the line before it, or the body of a private key whose header is above the snippet (a private-key header with no footer hides everything after it). Every line such a secret touches shows `[REDACTED]`. Bytes that are not valid UTF-8 are written as U+FFFD, as in the reports. Each line is then cut to 4096 bytes. Redactions of the lines shown count in `privacy.redactions_applied`; those elsewhere in the file do not.

`policy` and `privacy.source_context_policy` are the same: `minimal` when the snippet shows source, `none` when no source can be shown (the file is not eligible, cannot be read, or no longer holds the span). A `none` context has an empty `snippet` and still declares the window. zentinel v1 does not extract symbols, so it always sends `symbols` empty; the examples show its shape.

## Test Context

```json
{
  "selection_reason": "same_file_target",
  "selected_tests": [
    {
      "name": "get returns element",
      "file": "src/range.zig",
      "line": 18
    }
  ],
  "baseline_status": "passed",
  "same_file_tests_excluded_from_mutation": true
}
```

`selected_tests` are the mutant's `test_selection.selected` from the report, sorted by file, line and name, the first 256 of them. A test's `name` is empty for an anonymous `test { }`, as the report records it. Each name and file is redacted.

Allowed `baseline_status` values are `passed`, `failed`, and `unknown`. `passed` and `failed` copy the report's `baseline.status`; `unknown` stands for a baseline that did not run (`not_run`). Report v1 does not allow skipped baselines, so AI context must not emit `skipped` for baseline status, and a report whose baseline status is anything else is `ZNTL_AI_REPORT_INVALID`.

## Operator Context

```json
{
  "name": "comparison_boundary",
  "category": "boundary",
  "equivalent_risks": [
    "boundary value not reachable",
    "tests do not exercise equality case"
  ],
  "suggested_test_focus": [
    "idx == items.len",
    "idx == items.len - 1"
  ]
}
```

`equivalent_risks` are the mutant's `advisory.equivalent_risks` from the report, in report order (the mutator spec's order), the first 256 of them, each redacted. zentinel v1 has no source for `suggested_test_focus`, so it always sends it empty; the examples show its shape.

## Review Object

A `review_tests` context, and only that one, also carries `review`: the report-wide view a review clusters. `mutant` and `result` hold the report's first survivor in full, as before. Every other flow omits the key.

```json
{
  "mutant_count": 2,
  "survivor_count": 1,
  "killed_count": 1,
  "survivors": [
    {
      "id": "m_01hr7p6h0v2fj3drdzt9k2a0xe",
      "display_id": 42,
      "file": "src/range.zig",
      "line": 12,
      "operator": "comparison_boundary",
      "category": "boundary",
      "original": ">=",
      "replacement": ">",
      "selection_reason": "same_file_then_package",
      "selected_test_count": 1,
      "equivalent_risks": [
        "boundary value not reachable"
      ]
    }
  ],
  "killed_examples": []
}
```

The counts cover the whole report. `survivors` lists every survivor in report order, the first 256 of them, so a capped list still shows how many it left out. `killed_examples` holds, for each operator that has a survivor (in the order the survivors first use it), the first killed mutant with that operator, for comparison. Each entry carries the mutant's id, display id, file, first line, operator and its category, `original` and `replacement`, its test-selection strategy and the number of tests it selected, and its equivalent risks, redacted and bounded like the rest of the context. Every survivor and every killed example is checked against the report schema like the anchor mutant.

## Bounds

Every string in a context is at most 4096 UTF-8 bytes, and every array has at most 256 items. A longer free-text value (an excerpt, a diff or snippet line, `original`, `replacement`, a command line, an argv element, `cwd`, a skip reason, a test name, an equivalent risk) is cut at 4096 bytes after it is redacted, so redaction always sees the whole value, and a redaction marker the cut would split is dropped whole. A longer list keeps its first 256 items in its canonical order. An identifier is never cut: a report whose mutant `id`, `file`, `operator`, or selected-test `file` is longer than 4096 bytes is `ZNTL_AI_REPORT_INVALID`. The context gate rejects any string or array over its bound (`ZNTL_AI_CONTEXT_INVALID`), and the schema states the same bounds as `maxLength` and `maxItems`.

## Privacy Requirements

Before building AI context, zentinel must:

- normalize absolute paths to the `<path>` placeholder
- remove environment variables
- redact the values assigned to configured secret labels, and value-shaped secrets
- cap source context line counts
- omit unrelated files
- mark whether remote transmission is allowed

If redaction fails, the AI flow must fail closed.

### Redaction Guarantee (labels vs values)

Redaction (`src/ai/redaction.zig`) operates at three levels, applied to **every** path-, source-, and diff-bearing context field — `mutant.file`/`original`/`replacement`/`diff`, the doctest `file`/`source_ref`/`mutated_diff`, command `argv`/`cwd`, diagnostic file/message fields, `result.skip_reason`, and every evidence excerpt — before it enters the context, not only to evidence. Secrets are redacted first and paths are normalized second, so a secret inside an absolute path is gone before the path collapses to its placeholder.

- **Configured label patterns.** The `ai.redact_patterns` from config (default `(?i)api[_-]?key` and `(?i)token`) name secret-bearing *keys*. A key is a run of `A-Z a-z 0-9 _ -`; a pattern redacts the **value** assigned to any key whose name contains a match and keeps the key, in exactly these shapes:

  | Shape | Example | Result |
  | --- | --- | --- |
  | `key=value` with no space around `=` (shell, env, URL query, `--flag=value`); a bare value runs to the next whitespace, quote, or `&` | `API_KEY=abc123`, `?access_token=abc&user=bob` | `API_KEY=[REDACTED]`, `?access_token=[REDACTED]&user=bob` |
  | `key:value` with no space around `:` (compact JSON, a log line); a bare value runs to the next whitespace, quote, `,`, `;`, `&`, `)`, `}` or `]`, and does not start with `/` or `\` | `{"token":123456,"x":1}` | `{"token":[REDACTED],"x":1}` |
  | `key = "value"`, `key: "value"`, `"key": "value"`: `=` or `:` and a quoted value, on the same line or at the start of the next (source, JSON, TOML, YAML; backslash-escaped quotes included) | `"authToken": "abc123"`, `const api_key =` then `"abc123";` on the next line | `"authToken": "[REDACTED]"`, `"[REDACTED]";` |
  | `key = value` with a space around `=` and one bare value that ends the line or the enclosing quoted string and does not end in `;` or `,` | `API_KEY = abc123` | `API_KEY = [REDACTED]` |
  | `key: value` with a space after `:` and one bare value that ends the line or the enclosing quoted string (YAML, an HTTP header, a log line) | `X-Api-Key: abc123`, `curl -H "X-Api-Key: abc123"` | `X-Api-Key: [REDACTED]` |
  | `key: value` followed by more text, when the bare value holds a digit and is not a Zig number type (`u8`, `i64`, `f32`) | `token: abc123, user: bob`, `{"token": 123456789012, "x": 1}` | `token: [REDACTED], user: bob` |
  | `KEY<TAB>value`: tabs and one bare value that ends the line | `TOKEN<TAB>abc123` | `TOKEN<TAB>[REDACTED]` |
  | `--key value`, `-key value`: a command-line flag (one or two dashes and a letter, at a token boundary) and the next argument, quoted or bare, that is not itself a flag; in an `argv` array, the element after such a flag element | `--token abc123`, `["--api-key", "abc123"]` | `--token [REDACTED]`, `["--api-key", "[REDACTED]"]` |

  A bare value is never code: one that holds `(`, `{` or `[`, or starts with `.`, `@`, `&`, `*`, `!`, `?` or `$`, is kept. A quoted key only has to contain the key run (`"auth.token": "abc123"`, `"my token": "abc123"`). After any separator, an HTTP auth scheme word (`Bearer`, `Basic`, `Token`, `Digest`, `Negotiate`, `Bot`, any case) followed by a credential that starts with a letter or digit keeps the scheme word, and the credential is the value (`X-Auth-Token: Bearer [REDACTED]`). An HTTP `Authorization` or `Proxy-Authorization` header name is a key whatever patterns are configured, so `Authorization: Bearer abc123` and `Authorization: Basic dXNlcjpwYXNz` become `Authorization: Bearer [REDACTED]` and `Authorization: Basic [REDACTED]` (recorded as `secret_value`). When parameters follow one of these scheme words (`Digest username="u", response="abc123"`, `Token token="abc123"`), everything after it is the value, to the end of the line or of the quoted string the header is in. Any other first word after `Authorization:` is redacted together with the rest (`Authorization: ApiKey abc123` and `Authorization: AWS4-HMAC-SHA256 Credential=..., Signature=...` become `Authorization: [REDACTED]`) when the second word starts with a letter or digit and reads as a credential: it ends the line or the quoted string, is at least 16 bytes long, or holds a digit or a `=`. Code and prose do not (`authorization: Auth = .none,`, `authorization: the header is missing`).

  Every other occurrence of the word is left alone: `src/tokenizer.zig`, `const token = next();`, `const token = other;`, `token == other`, `token: Token,`, `token: u32,`, `fn f(token: Token) void`, and `expected token ';'` are not rewritten, so redaction does not corrupt ordinary paths or code. The supported pattern syntax is intentionally tiny — an optional `(?i)` case-insensitive flag, literal runs of `A-Z a-z 0-9 _ -`, and the single `[_-]?` optional-separator construct (`docs/CONFIG_SPEC.md`, AI Section) — so it stays auditable. Config validation rejects an unsupported pattern with `ZNTL_CONFIG_INVALID_VALUE`; if one still reaches redaction the AI flow **fails closed** (`error.RedactionFailed`) and it is never silently ignored.
- **Built-in value shapes.** Independently of configuration, a fixed set of matchers redacts the secret *values* themselves by shape: GitHub tokens (`ghp_`/`gho_`/`ghu_`/`ghs_`/`ghr_`/`github_pat_`), AWS access key ids (`AKIA`/`ASIA`), Anthropic API keys (`sk-ant-`), OpenAI-style keys (`sk-`, `sk-proj-`), Slack tokens (`xoxb-`/`xoxp-`/`xoxa-`/`xoxr-`/`xoxs-`/`xoxe-`/`xapp-`), Google API keys (`AIza`), JSON Web Tokens, and PEM blocks. This catches a credential that carries no configured label. Each prefix matches only at a word start (the preceding byte is not a letter or digit) and requires the shape's minimum body, and an `sk-` body must contain a digit or an uppercase letter, so an ordinary word such as `task-scheduler-configuration` is not a credential.
- **PEM blocks.** A complete `-----BEGIN <label>-----` … `-----END <label>-----` block is redacted as one unit. A block with no `-----END` marker is redacted to the end of the text when its label names a `KEY` or its header is itself cut off, so a private key truncated by an excerpt cap does not leak its body; an unterminated non-key `-----BEGIN` (a certificate, a log banner) is left alone. When a key is split across the elements of a line array (`mutant.diff`, doctest `mutated_diff`), every following line is redacted until the one carrying the `-----END` marker.
- **The same value in every field.** A context is built in two passes. The first collects every value a label, a flag, an `Authorization` header or a built-in token shape redacted, in any field; the second redacts every occurrence of each collected value in every field, whether or not anything marks it there, so a token redacted in `argv` does not leak from `command.original`, an excerpt or a diagnostic that shows it without a key. A collected value counts when it is 6 to 1024 bytes on one line and holds none of `[`, `]`, `<` or `>`. The stub's answer redacts the report fields it echoes (mutant id, file and operator; doctest case id, file and refs) the same way. `redactions_applied` records the label each such value was redacted under.
- **Absolute-path normalization.** An absolute path is replaced by the `<path>` placeholder, so an absolute developer path never reaches a provider or the rendered output. Recognized roots are POSIX (`/home/alice/x`, including `//home/alice/x`), home (`~/x`, `~alice/x`), Windows drive (`C:\Users\alice`, `C:/Users/alice`), and UNC (`\\host\share\x`), at a token boundary, after a `:` (`file:///abs`, `label:/abs`), or glued to a command-line option (`-I/abs/include`, `-IC:\abs`). Two modes apply:
  - *Free text* (excerpts, diff and source lines, messages): a path is one whitespace-delimited token or the contents of a quoted string, and an unquoted POSIX path needs a second separator. Relative paths (`src/x.zig`, `./x.zig`), the division operator (`a / b`, `a / b/c`), and Zig comment markers (`//`, `///`, `//!`) are left intact, and the argument after an absolute path is kept (`zig test /abs/a.zig src/b.zig` keeps `src/b.zig`). One exception keeps a directory name that contains a space together: when the segment cut by the space has no file extension and the next token is a relative continuation containing a separator (`/Users/dev/My Project/src/main.zig`), the path continues across the space.
  - *Single values* (`mutant.file`, doctest `file`, command `cwd`, each `argv` element, a diagnostic `file`): the field holds one value, so an absolute path runs to the end of the value, spaces included, and a single-segment root (`/workspace`) counts.

Each match is replaced by a fixed marker (`<path>` for a normalized path, `[REDACTED]` for a value). `privacy.redactions_applied` records every redaction kind actually applied across all fields, including `result.skip_reason`: each configured label pattern that matched (verbatim, in configuration order), the synthetic label `absolute_path` when a path was normalized, and the synthetic label `secret_value` when a built-in value shape was scrubbed. It is therefore non-empty exactly when at least one redaction occurred. Redaction is applied before the context's own 4096 UTF-8 byte excerpt cap, so that cap cannot split a secret; a redaction marker the cap would cut in half is dropped whole. Every redaction scan is linear in its input; a report is untrusted and cannot make redaction quadratic.

**Excerpts the report already cut.** The runner bounds every excerpt it records before any AI command reads it, and it does not redact, so a cut can split a secret. An excerpt is cut at its end when it fills the 4096-byte cap (it is within 3 bytes of it; a cut backs off a split UTF-8 character), and in the middle where one line that reads exactly `[zentinel: N bytes omitted]`, with a newline before and after it, replaces the omitted bytes. Every evidence excerpt (command and result `stdout_excerpt`/`stderr_excerpt`/`failure_summary`, the doctest result and snapshot excerpts, and the survivor runner evidence) is redacted with each cut treated as the end of a value, and the omission line is kept:

- *Before a cut* (the end of an excerpt at the cap, or the text right before an omission line): a built-in value prefix — a GitHub, AWS, `sk-`, Slack or Google prefix, or `eyJ` — inside the run of token bytes (letters, digits, `_`, `-`, and the dots of a JWT) that reaches the cut is redacted from the prefix to the cut, whatever the length of the body that is left and even when the prefix is glued to the bytes before it. A PEM block whose header or key body reaches the cut is redacted to the cut.
- *After an omission line*: a private-key PEM footer with no `-----BEGIN` before it is redacted together with every byte before it (the header was omitted, so they are key lines); otherwise a leading run of at least 8 base64 or token bytes (letters, digits, `_`, `-`, `+`, `/`, `=`, `.`) that holds a digit or an uppercase letter is redacted as the rest of a token whose prefix was omitted.

A shorter fragment after an omission line, or the rest of a value whose configured label was omitted, carries no recognizable shape and is kept.

The context validation gate re-checks the result and fails closed: a context in which any string still holds an absolute path is rejected (`absolute_path`), the command fails with `ZNTL_AI_CONTEXT_INVALID`, and nothing is sent to a provider. The gate is as strict as the published schemas: `mutant.id` must match `^m_[A-Za-z0-9]+$` (a redaction placeholder is not an ID), doctest `status` values must be in their enum, and line and column numbers must be integers of at least `1`. A report that cannot satisfy these (a non-conforming ID, a status outside the enum, a mistyped number) is rejected up front with `ZNTL_AI_REPORT_INVALID` rather than having the offending value echoed, defaulted, or redacted into a placeholder.

Every report value the context is built from is checked against the report schema before anything is built, so `ZNTL_AI_CONTEXT_INVALID` is left for a problem in the context itself. The report must be the kind the command reads (`schema_version` `zentinel.report.v1` for the mutation commands, `zentinel.doctest.report.v1` for the doctest commands), and `run.zig_version` and `run.zentinel_version` are strings the context copies. For a mutation report, the `baseline.status` must be `passed`, `failed`, or `not_run` (which the context records as `unknown`); and the selected mutant (for `review-tests`, every survivor and every killed example) must carry its `backend`, `backend_stability`, `operator_stability`, `expected_compile`, result `mode` and `phase`, every command's `phase`, `status` and `failure_kind`, and its `test_selection.strategy` from their enums, each `test_selection.selected` entry with a non-empty string `file`, a string `name` and a `line` of at least `1`, an `advisory.equivalent_risks` array of strings, a `failure_kind` the schema pairs with its command's `status`, a string `original` and `replacement`, `diff` lines that are strings, evidence objects whose excerpts and summary are strings, an integer or `null` `exit_code`, a non-empty `argv[0]`, and a `skip_reason` that is a non-empty string exactly when its status is `skipped` and `null` otherwise. A doctest case is checked the same way (`docs/DOCTEST_AI_INTEGRATION.md`). A missing or foreign value is `ZNTL_AI_REPORT_INVALID`; it is never replaced by a default such as `ast`, `stable`, `compiles`, `Debug`, or the build's own versions.

The value filter is a targeted credential matcher for the shapes above, not a general-purpose data-loss-prevention engine; configured patterns and the fail-closed contract remain the primary control. A configured pattern is not a way to mask an arbitrary word wherever it appears: it redacts assigned values only.

## Deterministic Ordering

Arrays must be sorted by stable keys:

- `selected_tests`: file, line, name
- `symbols`: line, kind, name
- `result.commands`: canonical report command order
- `equivalent_risks`: spec order
- `suggested_test_focus`: spec order
- `review.survivors`: report order
- `review.killed_examples`: the order survivors first use each operator

This allows prompt snapshots to be stable.
