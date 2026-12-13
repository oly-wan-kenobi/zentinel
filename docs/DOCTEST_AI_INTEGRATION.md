# Doctest AI Integration

AI can make doctest failures and documentation survivors easier to understand. It remains advisory only.

## Allowed AI Flows

| Flow | User-facing CLI command |
| --- | --- |
| `explain_doctest_failure` | `zentinel doctest explain <case-ref>` |
| `suggest_doctest` | `zentinel doctest suggest <doc-path>` |
| `review_snapshot` | `zentinel doctest review-snapshot <case-ref>` |
| `suggest_missing_doctests` | `zentinel doctest suggest-missing [--file <doc-path>]` |
| `explain_doctest_survivor` | `zentinel doctest explain-survivor <survivor-ref>` |

## CLI Surface

Doctest AI exposes user-facing CLI subcommands so autonomous agents can invoke and test the flows directly:

```bash
zentinel doctest explain <case-ref> [--input-report <path>] [--ai-provider <disabled|stub|local|remote>]
zentinel doctest suggest <doc-path> [--input-report <path>] [--ai-provider <disabled|stub|local|remote>]
zentinel doctest review-snapshot <case-ref> [--input-report <path>] [--ai-provider <disabled|stub|local|remote>]
zentinel doctest suggest-missing [--file <doc-path>] [--input-report <path>] [--ai-provider <disabled|stub|local|remote>]
zentinel doctest explain-survivor <survivor-ref> [--input-report <path>] [--ai-provider <disabled|stub|local|remote>]
```

`explain` resolves `<case-ref>` against the selected deterministic doctest report, defaulting to `zig-out/zentinel/doctest/report.json` when `--input-report` is omitted. `<case-ref>` may be a durable `dt_...` doctest case ID or a source ref such as `docs/CLI_SPEC.md:47[:help-output]`; source refs are selectors only, resolve against the case anchor line, and must resolve to exactly one case in the selected report. A label in the ref must match: `docs/CLI_SPEC.md:47:help-output` selects only the case whose `source_ref` is exactly that string, and `docs/CLI_SPEC.md:47` selects the case anchored at line 47 whatever its label. A ref that matches no case, a ref with the wrong label, and a ref that matches more than one case (duplicate IDs, or two cases anchored at the same line) all fail with `ZNTL_DOCTEST_CASE_NOT_FOUND`; the first match is never chosen.

An ordinary `zentinel doctest` run prints its report and does not write the default report path; only `zentinel doctest --mutate` persists a report there. To explain or review an ordinary case, save the JSON report and name it:

```text
zentinel doctest --format json > doctest-report.json
zentinel doctest explain <case-ref> --input-report doctest-report.json
```

When `explain` or `review-snapshot` finds nothing at the default path, the `ZNTL_AI_REPORT_NOT_FOUND` error is followed by a `hint:` line on stderr naming this route.

`suggest` accepts a project-relative documentation path and does not require a report. When `--input-report` is provided, the report is optional context and must be validated before use: a named report that is missing, unreadable, or malformed fails the command instead of being ignored. `suggest-missing` scans deterministic public-docs metadata and optionally narrows candidates with `--file <doc-path>`. These commands are advisory-only and must not edit documentation, snapshots, or deterministic doctest reports.

Both commands describe the documentation they were given, read from the project: the doctest parser and extractor run on each scanned document (nothing is executed), so `has_doctests`, `executable_case_count`, the headings and the candidates below are the extractor's, never constants. `suggest` scans its target. `suggest-missing --file <doc-path>` scans that file; without `--file` it scans the public-docs set, the default documentation set of `zentinel doctest` (`docs/DOCTEST_POLICY.md`, "Required Docs"), reading every document of it that exists. When none exists, or one exists but cannot be read, `suggest-missing` fails with `ZNTL_DOCTEST_DOC_NOT_FOUND`, followed by a `hint:` line that names the set (or the unreadable document) and `--file`; it never answers about a directory such as `docs/`. A named `--input-report` is checked before the documentation is scanned.

The documentation target of `suggest <doc-path>` and `suggest-missing --file <doc-path>` must be an existing, readable regular Markdown file (`.md` or `.markdown`, the files doctests are extracted from) inside the project root; a directory, a missing path, a file that cannot be read, or a file that is not Markdown (a `.zig` source, say) fails with `ZNTL_DOCTEST_DOC_NOT_FOUND`. `--file` is valid only with `suggest-missing`, at most once; `suggest-missing` takes no positional argument, and `suggest`, `explain`, and `review-snapshot` reject `--file`. Each is a `ZNTL_CLI_INVALID_OPTION` usage error, never a silently ignored argument.

Report and provider failures use the shared AI codes (`docs/ERROR_CODES.md`): `ZNTL_AI_REPORT_NOT_FOUND` (missing), `ZNTL_AI_REPORT_UNREADABLE` (exists but cannot be read, or is not a regular file: a named pipe fails at once rather than blocking), `ZNTL_AI_REPORT_TOO_LARGE` (over the 256 MiB advisory read limit), `ZNTL_AI_REPORT_INVALID` (not a well-formed doctest report: a `schema_version` other than `zentinel.doctest.report.v1`, run versions that are not strings, or a selected case whose `status` or `kind` is missing or outside the report enum, whose `line_start`, `line_end`, `source_ref`, `block_refs`, `diagnostics` (objects with string `code` and `message`), `command` or `result` (`null`, or a string `failure_summary` and a `snapshot`) is missing or mistyped, whose snapshot has a non-string excerpt, a `match_mode` or `actual_ref` outside its enum, a non-boolean `matched` or a mistyped `expected_block_ref`, or with control characters in an echoed field; `explain` and `review-snapshot` check the same case the same way, and a survivor's `backend_stability`, `mutated_diff` and runner evidence are checked like it), `ZNTL_AI_CONTEXT_INVALID` (the built context failed its validation gate), and `ZNTL_AI_PROVIDER_UNAVAILABLE` (`local` / `remote` have no adapter). `ZNTL_AI_RESPONSE_INVALID` is reserved for provider output.

`review-snapshot` resolves `<case-ref>` like `explain` and requires the selected report. It is valid only for a case whose report entry contains exact `case.result.snapshot` evidence. It returns `zentinel.ai.doctest.snapshot_review.response.v1` and must not approve or apply snapshot updates.

`explain-survivor` resolves `<survivor-ref>` against a mutation-aware doctest report produced by `zentinel doctest --mutate`. `doctest --mutate` persists that stable report to the default `zig-out/zentinel/doctest/report.json` path, so `explain-survivor` resolves a real survivor end-to-end without `--input-report`. It resolves only a non-null `case.mutation.survivor_ref` (`ds_...`) on a `survived` documentation mutant and never resolves killed, skipped, invalid, compile-error, compiler-crash, or timeout mutants. It returns an advisory `zentinel.ai.explain.response.v1` and never changes a survivor's status, the report, snapshots, or documentation. Missing reports use `ZNTL_AI_REPORT_NOT_FOUND` and unresolved refs use `ZNTL_DOCTEST_SURVIVOR_NOT_FOUND`.

An unresolved `<survivor-ref>` fails with `ZNTL_DOCTEST_SURVIVOR_NOT_FOUND`. So does a ref that more than one survived entry in the report carries: a survivor ref must select exactly one entry.

`zentinel doctest explain` reuses `zentinel.ai.explain.response.v1` for provider responses. That schema includes doctest-specific classification labels, while doctest-specific evidence belongs in the doctest AI context packet rather than a separate explain response schema.

Every successful doctest AI command names the active provider mode in one stderr line, `note: advisory AI provider: <mode>`; stdout carries only the advisory body.

## Forbidden AI Behavior

AI must not:

- decide doctest pass/fail status
- update documentation examples automatically
- approve snapshot changes
- mark doctest mutants equivalent
- suppress failing doctests
- execute commands
- decide mutation correctness

## AI Context Shape

Doctest AI context extends the existing advisory pattern. `zentinel.ai.doctest.context.v1` covers the non-survivor flows `explain_doctest_failure`, `suggest_doctest`, `review_snapshot`, and `suggest_missing_doctests`, plus the `explain_doctest_survivor` branch over stable mutation-aware doctest report fields. The schema file must not accept schema-version-only placeholders.

```json
{
  "schema_version": "zentinel.ai.doctest.context.v1",
  "flow": "explain_doctest_failure",
  "created_by": "zentinel",
  "provider_mode": "stub",
  "project": {
    "name": "example",
    "root_label": "<project>",
    "zig_version": "0.17.1",
    "zentinel_version": "0.1.0"
  },
  "doctest": {
    "id": "dt_01hr7p6h0v2fj3drdzt9k2a0xe",
    "file": "docs/CLI_SPEC.md",
    "line_start": 47,
    "line_end": 54,
    "source_ref": "docs/CLI_SPEC.md:47:help-output",
    "block_refs": ["docs/CLI_SPEC.md:47:help-output", "docs/CLI_SPEC.md:54:help-output"],
    "kind": "cli",
    "status": "failed"
  },
  "evidence": {
    "kind": "case_failure",
    "command": {
      "original": "zentinel --help",
      "argv": ["zentinel", "--help"],
      "cwd": "<project>",
      "environment_policy": "minimal",
      "shell": false
    },
    "status": "failed",
    "expected_excerpt": "Usage:",
    "actual_excerpt": "USAGE:",
    "normalized_expected_excerpt": "Usage:",
    "normalized_actual_excerpt": "USAGE:",
    "diagnostics": [],
    "failure_summary": "stdout did not contain expected text"
  },
  "privacy": {
    "remote_allowed": false,
    "source_context_policy": "minimal",
    "redactions_applied": []
  }
}
```

Required top-level fields:

| Field | Rule |
| --- | --- |
| `schema_version` | Constant `zentinel.ai.doctest.context.v1`. |
| `flow` | One of `explain_doctest_failure`, `suggest_doctest`, `review_snapshot`, `suggest_missing_doctests`, or `explain_doctest_survivor`. |
| `created_by` | Constant `zentinel`. |
| `provider_mode` | `disabled`, `stub`, `local`, or `remote`. |
| `project` | Same privacy-filtered project summary shape as mutation AI context. |
| `doctest` | Selected case metadata or docs-target metadata, depending on flow. |
| `evidence` | Bounded deterministic evidence for the selected flow. |
| `privacy` | Redaction and remote-provider policy metadata. |

`doctest` fields for case-based flows:

| Field | Rule |
| --- | --- |
| `id` | Durable `dt_...` case ID from the selected report or extraction. Required for case-based flows. |
| `file` | Project-relative docs path. |
| `line_start`, `line_end` | Display-only line evidence, both one-based integers. The report case must carry both as integers of at least `1`; a missing value, `0`, a negative number, or a non-integer is `ZNTL_AI_REPORT_INVALID`, never coerced. |
| `source_ref` | Anchor-line source ref, never a secondary expectation block. |
| `block_refs` | Secondary block refs retained for diagnostics and display. |
| `kind` | Exact doctest report case kind: `zig_compile_pass`, `zig_test`, `zig_compile_fail`, `cli`, `config`, `config_fail`, or `mutation`. Expectation-only blocks do not appear as doctest `kind` values. |
| `status` | Deterministic status from the report or extraction, validated against the report enum: `passed`, `failed`, `compile_error`, `expected_compile_error`, `timeout`, `skipped`, `invalid`, `killed`, `survived`, or `compiler_crash`. A case whose `status` is missing or outside the enum is rejected with `ZNTL_AI_REPORT_INVALID`; the value is never defaulted or echoed. |

For `explain_doctest_survivor`, the top-level `doctest` object is the selected mutation-aware report case and must have `kind = "mutation"` and `status = "survived"`. Metadata for the original preflight doctest case lives in `evidence.source_case`; agents must not overload one `case` object to mean both the original passing doctest and the survived mutation entry.

`doctest` fields for docs-target flows such as `suggest_doctest` and `suggest_missing_doctests`:

| Field | Rule |
| --- | --- |
| `id` | `null`, because there is no selected case yet. |
| `file` | Existing project-relative docs path: the target of `suggest` or `suggest-missing --file`; for `suggest-missing` without `--file`, the document of the first candidate, or the first scanned document when there is no candidate. |
| `line_start`, `line_end` | One-based insertion range when known (both the line of the first candidate), otherwise `null`. |
| `source_ref` | `null`, because source refs select existing cases only. |
| `block_refs` | Empty array unless optional report context identifies nearby cases. |
| `kind` | Constant `docs_target`. |
| `status` | Constant `not_applicable`. |

`evidence` variants use an exact `kind` discriminant.

| Flow | Evidence `kind` | Evidence required |
| --- | --- | --- |
| `explain_doctest_failure` | `case_failure` | Structured command evidence when available, normalized expected/actual excerpts, diagnostics, and deterministic status. |
| `suggest_doctest` | `docs_target` | `target_file`, `heading_context`, `docs_metadata`, and nullable `report_summary`. |
| `review_snapshot` | `snapshot_diff` | `snapshot` copied from `case.result.snapshot`, selected `case_status`, and no AI-computed match result. |
| `suggest_missing_doctests` | `missing_doctests` | Deterministic public-docs metadata and `candidates` with `file`, `heading`, `reason`, and `missing_kind`. |
| `explain_doctest_survivor` | `doctest_survivor` | `survivor_ref`, `source_case`, selected `mutation_case`, `mutated_diff`, `operator`, and deterministic runner evidence from the mutation-aware doctest report. |

Closed evidence object rules:

| Evidence `kind` | Required fields | Nullable or optional fields |
| --- | --- | --- |
| `case_failure` | `kind`, `status`, `command`, `expected_excerpt`, `actual_excerpt`, `normalized_expected_excerpt`, `normalized_actual_excerpt`, `diagnostics`, `failure_summary` | `command`, `expected_excerpt`, `actual_excerpt`, `normalized_expected_excerpt`, and `normalized_actual_excerpt` may be `null` only when the selected case did not produce that evidence. |
| `docs_target` | `kind`, `target_file`, `heading_context`, `docs_metadata`, `report_summary` | `report_summary` is `null` when no report context is supplied. |
| `snapshot_diff` | `kind`, `case_status`, `snapshot` | None. `snapshot` is copied exactly from `case.result.snapshot`. |
| `missing_doctests` | `kind`, `docs`, `candidates` | `candidate.line_hint` may be `null`. |
| `doctest_survivor` | `kind`, `survivor_ref`, `source_case` (`doctest_case_id`, `file`, `source_ref`), `mutation_case` (`case_id`, `mutant_id`, `operator`, `mutated_diff`, `backend_stability`, `runner_evidence`) | An additive variant of the same schema. `source_case` is the original ordinary doctest; `mutation_case` and `runner_evidence` are copied from the survived `case.mutation` entry of a `zentinel doctest --mutate` report. |

`docs_metadata` is a closed object with:

| Field | Rule |
| --- | --- |
| `public` | Boolean saying whether the docs path (lexically normalized) is in the public-docs set, the default documentation set of `zentinel doctest`. |
| `has_doctests` | Boolean from deterministic extraction metadata: `executable_case_count > 0`. |
| `executable_case_count` | Non-negative integer count of the doctest cases the extractor finds in the target file; an invalid block is not counted. |
| `nearest_heading` | The heading of the section that holds the insertion point, or `null` before the first heading or in a document without headings. |

The insertion point of `suggest` is the target's first candidate (below); a target without a candidate has no stable insertion line, so the point is its end, under its last heading. `heading_context` is the outline path to `nearest_heading`: each enclosing heading of a lower level, outermost first, then `nearest_heading` itself (at most 6 entries, empty without a heading). A heading is a Markdown ATX (`#` to `######`) or setext heading outside fenced blocks and HTML comments; its text is trimmed, a closing `#` run is dropped, control characters become spaces, and it carries at most 256 bytes of the document's text, redacted like every other context string.

`report_summary`, when non-null, is a closed object with the ordinary doctest status count keys `total`, `passed`, `failed`, `compile_error`, `expected_compile_error`, `timeout`, `skipped`, and `invalid`, copied from the `summary` of the report named with `--input-report`. A named report whose `summary` is missing or holds a value that is not a non-negative integer for one of those keys is `ZNTL_AI_REPORT_INVALID`.

`diagnostics` entries are closed objects with required `code` and `message` fields plus nullable `file`, `line`, and `column` fields. Paths are project-relative and line/column values are one-based integers when present.

`missing_doctests.docs` entries are closed objects with `file`, `public`, `has_doctests`, and `executable_case_count`, one per scanned document in scan order. `missing_doctests.candidates` entries are closed objects with `file`, `heading`, `line_hint`, `reason`, and `missing_kind`, where `missing_kind` is one of `cli`, `config`, `report`, `mutation`, or `zig_test`.

A candidate is a place where an executable doctest is missing, found deterministically. A document is split into sections at its headings (the text before the first heading is a section too). A section without any doctest case that shows an example in a language a doctest producer takes, a documentation-only `bash`, `toml`, `json` or `zig` fence, is a candidate at that example's opening line, with `missing_kind` `cli`, `config`, `report` or `zig_test` respectively. A document with no doctest case and no such example is one candidate at its first heading (`line_hint` `null` without one), with `missing_kind` from its name (`config`, `cli`, `report`, `mutator` → `mutation`, else `zig_test`). `heading` is the section's heading, or `""` before the first heading. `reason` names only the path, the line and the language. Candidates are listed by document, then by line, at most 32 per context.

The `doctest_survivor.source_case` object is a compact closed reference to the original ordinary doctest: `doctest_case_id`, `file`, and `source_ref`. The `doctest_survivor.mutation_case` object is a compact closed reference to the selected survived mutation entry: `case_id`, `mutant_id`, `operator`, `mutated_diff`, `backend_stability`, and `runner_evidence`. `runner_evidence` is copied from `case.mutation.runner_evidence` in the selected mutation-aware doctest report. It is closed and contains `status`, non-null `command`, `exit_code`, `timed_out`, `failure_kind`, `stdout_excerpt`, `stderr_excerpt`, `failure_summary`, and `skip_reason`. Mutation-aware doctest runner evidence must include `command` and `failure_kind` so AI prompts never infer runner command or outcome class from prose; mutation-aware doctest runner evidence is the source of truth for survivor assistance. Examples use illustrative line numbers; executable fixtures must derive source refs from current extraction metadata rather than copying example line numbers.

Minimal evidence examples:

```json
{ "kind": "case_failure", "status": "failed", "command": { "original": "zentinel --help", "argv": ["zentinel", "--help"], "cwd": "<project>", "environment_policy": "minimal", "shell": false }, "expected_excerpt": "Usage:", "actual_excerpt": "USAGE:", "normalized_expected_excerpt": "Usage:", "normalized_actual_excerpt": "USAGE:", "diagnostics": [], "failure_summary": "stdout did not contain expected text" }
```

```json
{ "kind": "docs_target", "target_file": "docs/CLI_SPEC.md", "heading_context": ["AI Commands"], "docs_metadata": { "public": true, "has_doctests": true, "executable_case_count": 3, "nearest_heading": "AI Commands" }, "report_summary": null }
```

```json
{ "kind": "snapshot_diff", "case_status": "failed", "snapshot": { "expected_excerpt": "Usage:", "actual_excerpt": "USAGE:", "normalized_expected_excerpt": "Usage:", "normalized_actual_excerpt": "USAGE:", "match_mode": "contains", "expected_block_ref": "docs/CLI_SPEC.md:54:help-output", "actual_ref": "stdout", "matched": false } }
```

```json
{ "kind": "missing_doctests", "docs": [{ "file": "docs/CONFIG_SPEC.md", "public": true, "has_doctests": false, "executable_case_count": 0 }], "candidates": [{ "file": "docs/CONFIG_SPEC.md", "heading": "Minimal Config", "line_hint": 19, "reason": "Public config contract lacks an executable block.", "missing_kind": "config" }] }
```

```json
{ "kind": "doctest_survivor", "survivor_ref": "ds_01hr7p6h0v2fj3drdzt9k2a0xe", "source_case": { "doctest_case_id": "dt_01hr7p6h0v2fj3drdzt9k2a0xe", "file": "docs/MUTATOR_SPEC.md", "source_ref": "docs/MUTATOR_SPEC.md:120:range-boundary" }, "mutation_case": { "case_id": "dm_01hr7p6h0v2fj3drdzt9k2a0xe", "mutant_id": "m_01hr7p6h0v2fj3drdzt9k2a0xe", "operator": "comparison_boundary", "mutated_diff": ["- try expect(idx < len);", "+ try expect(idx <= len);"], "backend_stability": "stable", "runner_evidence": { "status": "survived", "command": { "original": "zig test src/doctest.zig", "argv": ["zig", "test", "src/doctest.zig"], "cwd": "<workspace>", "environment_policy": "minimal", "shell": false }, "exit_code": 0, "timed_out": false, "failure_kind": "none", "stdout_excerpt": "", "stderr_excerpt": "", "failure_summary": "", "skip_reason": null } } }
```

The schema must set `additionalProperties: false` for top-level objects and nested objects unless a nested object is explicitly documented as an open map. The context must contain only:

- selected doctest blocks
- normalized output excerpts
- deterministic status
- relevant docs path and line numbers
- privacy metadata

It must not contain:

- full documentation files by default
- unbounded command output
- user home directory paths
- source refs as canonical IDs when a durable `dt_...` ID exists
- AI-generated classifications as deterministic evidence

## AI-Generated Example Suggestions

AI may suggest blocks in supported formats.

Example advisory output:

````json
{
  "schema_version": "zentinel.ai.doctest.suggest.response.v1",
  "suggestions": [
    {
      "target_file": "docs/CONFIG_SPEC.md",
      "line_hint": 19,
      "reason": "The minimal config example should be executable.",
      "block": "```toml config\n[project]\nname = \"example\"\n\n[test]\ncommands = [\"zig build test\"]\n```"
    }
  ]
}
````

Response schema target:

| Field | Rule |
| --- | --- |
| `schema_version` | Constant `zentinel.ai.doctest.suggest.response.v1`. |
| `suggestions` | Array with `minItems: 1` and `maxItems: 3`. |

Each suggestion requires:

| Field | Rule |
| --- | --- |
| `target_file` | Existing project-relative documentation path for `zentinel doctest suggest <doc-path>`. |
| `line_hint` | One-based integer or `null` when no stable insertion point exists. |
| `reason` | Non-empty advisory rationale. |
| `block` | One complete doctest block in a supported format from `docs/DOCTEST_BLOCK_FORMATS.md`. |

The response schema must use `additionalProperties: false`. It must reject absolute paths, paths outside the project, full-document rewrites, more than three suggestions, and fields that attempt to set doctest status.

Agents may use suggestions as drafts, but tests and human-readable docs remain repository-owned artifacts. Doctest AI suggestions are returned as advisory CLI output and are not persisted by default. If a future task adds persistence, it must use an advisory-only artifact or `advisory.ai`, never deterministic doctest result fields.

## Snapshot Review

AI may compare normalized expected and actual output:

```json
{
  "schema_version": "zentinel.ai.doctest.snapshot_review.response.v1",
  "classification": "wording_change",
  "summary": "The help heading changed from 'Usage' to 'USAGE'.",
  "risk": "medium",
  "evidence_refs": [
    {
      "kind": "block_ref",
      "ref": "docs/CLI_SPEC.md:54:help-output"
    }
  ],
  "next_action": "Review the public CLI wording before updating the expected output block."
}
```

Response schema target:

| Field | Rule |
| --- | --- |
| `schema_version` | Constant `zentinel.ai.doctest.snapshot_review.response.v1`. |
| `classification` | One of `wording_change`, `formatting_change`, `normalization_change`, `semantic_change`, `unclear`. |
| `summary` | Non-empty advisory summary grounded in provided expected/actual evidence. |
| `risk` | One of `low`, `medium`, `high`, `unclear`. |
| `evidence_refs` | Array of `{ "kind": string, "ref": string }` objects pointing only to provided case, block, or report refs. |
| `next_action` | Non-empty advisory recommendation. |

The schema must use `additionalProperties: false` and reject any field that approves, applies, or suppresses a snapshot update.

AI must not update snapshots itself.

## Missing Doctest Suggestions

AI may scan deterministic docs metadata and suggest missing doctests:

- public CLI commands without `bash cli`
- config examples not tagged `toml config`
- report examples not tagged `json expected`
- mutator transformations not expressed as `zig before`/`zig after`

The actual missing-doctest list must be validated by deterministic extraction where possible.

## Doctest Survivor Explanation

For `doctest --mutate`, AI may explain:

- which documentation example survived mutation
- what behavioral assertion appears weak
- which edge case might be missing

Example:

```text
The doctest checks idx < len but does not check idx == len. Add an executable example that expects error.OutOfBounds when idx equals len.
```

This is advisory. The survivor status is determined only by running the mutated doctest.

## Privacy

Doctest AI follows `docs/AI_ASSISTED_UX.md` privacy rules.

Additional doctest rules:

- do not send entire documentation files by default
- send only the failing case and nearby heading context
- redact command output, command evidence (`original`, `argv`, `cwd`), runner skip reasons, and absolute paths before prompt construction
- treat `file`, `cwd`, and each `argv` element as single values: an absolute path in one is normalized to its end, spaces included
- reject, in the context validation gate, a packet in which an absolute path survived, a `status` is outside its enum, or a line number is below `1`
- never send generated temp workspace paths without normalization

## Executable Example

This contract is executable documentation (`docs/DOCTEST_POLICY.md`). The advisory `suggest_doctest` flow returns a registered response envelope; `zentinel doctest` runs the stub-provider command and validates its `schema_version` as a supported subset (`json expected subset`), keeping the advisory JSON contract auditable without sending anything to a remote provider.

```bash cli
zentinel doctest suggest docs/CLI_SPEC.md --ai-provider stub --format json
```

```json expected subset
{
  "schema_version": "zentinel.ai.doctest.suggest.response.v1"
}
```
