# AI Prompt Contracts

AI prompt contracts define the exact request and response shapes for advisory flows. The deterministic core consumes only validated advisory fields and stores them separately from result evidence.

## Provider Interface

```text
AiProvider
├─ name
├─ mode: disabled | stub | local | remote
├─ supports_json: bool
├─ max_context_bytes
└─ complete(request) -> response
```

Provider adapters must not receive raw project data except through a registered AI context schema. Mutation AI flows use `docs/AI_CONTEXT_SCHEMA.md` and `schemas/ai.context.v1.schema.json`. Doctest AI flows use `docs/DOCTEST_AI_INTEGRATION.md` and `schemas/ai.doctest.context.v1.schema.json`.

Only the `stub` mode has a provider adapter in this version. `local` and `remote` are valid mode names for config and `--ai-provider`, and `remote` is still gated by `ai.remote_allowed`, but selecting either fails with `ZNTL_AI_PROVIDER_UNAVAILABLE` before any report is read or prompt is built. A mode without an adapter must never be served by the stub.

The `context` object in a prompt request is an embedded registered context payload, not an untyped object. `zentinel.ai.prompt.v1` must discriminate by `context.schema_version`:

| Flow family | Context schema |
| --- | --- |
| `explain`, `suggest`, `review_tests` | `zentinel.ai.context.v1` |
| `explain_doctest_failure`, `suggest_doctest`, `review_snapshot`, `suggest_missing_doctests` | `zentinel.ai.doctest.context.v1` |
| `explain_doctest_survivor` | `zentinel.ai.doctest.context.v1` (mutation-aware survivor branch) |

Mutation prompt requests require embedded `zentinel.ai.context.v1` payloads to validate against `schemas/ai.context.v1.schema.json`. Doctest prompt requests (`explain_doctest_failure`, `suggest_doctest`, `review_snapshot`, `suggest_missing_doctests`, and `explain_doctest_survivor`) validate embedded `zentinel.ai.doctest.context.v1` payloads against `schemas/ai.doctest.context.v1.schema.json`.

Do not replace any registered context with a schema-version-only placeholder in fixtures, snapshots, or provider tests. A writer must not emit a prompt using a context schema until the matching schema file exists and validation passes.

## Doctest Response Schema Routing

Doctest AI flows must name closed response schemas:

```text
explain_doctest_failure -> zentinel.ai.explain.response.v1
suggest_doctest -> zentinel.ai.doctest.suggest.response.v1
review_snapshot -> zentinel.ai.doctest.snapshot_review.response.v1
suggest_missing_doctests -> zentinel.ai.doctest.suggest.response.v1
explain_doctest_survivor -> zentinel.ai.explain.response.v1
```

Each mapping is snapshotted with the stub provider; the survivor mapping is grounded in mutation-aware doctest report evidence.

## Common Request

```json
{
  "schema_version": "zentinel.ai.prompt.v1",
  "flow": "explain",
  "instructions": [
    "Use only provided context.",
    "Do not infer unavailable source.",
    "Do not decide whether the mutant is equivalent.",
    "Return JSON only."
  ],
  "context": {
    "schema_version": "zentinel.ai.context.v1",
    "flow": "explain",
    "created_by": "zentinel",
    "provider_mode": "stub",
    "privacy": {
      "redactions_applied": [],
      "source_context_policy": "none",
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
          "failure_kind": "none",
          "exit_code": 0,
          "timed_out": false,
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
      "policy": "none",
      "language": "zig",
      "before_lines": 0,
      "after_lines": 0,
      "snippet": [],
      "symbols": []
    },
    "test_context": {
      "selection_reason": "same_file_target",
      "selected_tests": [],
      "baseline_status": "passed",
      "same_file_tests_excluded_from_mutation": true
    },
    "operator": {
      "name": "comparison_boundary",
      "category": "boundary",
      "equivalent_risks": [
        "tests do not exercise equality case"
      ],
      "suggested_test_focus": [
        "idx == items.len"
      ]
    }
  },
  "response_schema": {
    "name": "zentinel.ai.explain.response.v1"
  }
}
```

## Explain Response

`zentinel.ai.explain.response.v1` is shared by mutation explanations and doctest explanations. The response schema therefore includes mutation-focused classifications and doctest-focused classifications. Consumers must interpret the classification against the request `flow` and context schema; the label is advisory and never changes deterministic status.

```json
{
  "schema_version": "zentinel.ai.explain.response.v1",
  "classification": "boundary_missing",
  "confidence": "medium",
  "summary": "The equality boundary idx == items.len appears untested.",
  "evidence_refs": [
    {
      "kind": "mutant_diff",
      "ref": "comparison_boundary"
    }
  ],
  "next_action": "Add a test where idx equals items.len and assert error.OutOfBounds."
}
```

Allowed `confidence` values:

```text
low
medium
high
unclear
```

`confidence` is an advisory label, not a probability.

Mutation explain classifications:

```text
boundary_missing
null_path_missing
error_path_missing
cleanup_path_missing
comptime_case_missing
logical_case_missing
constant_case_missing
possibly_equivalent
unclear
```

Doctest explain classifications:

```text
doctest_output_mismatch
doctest_invalid_example
doctest_snapshot_wording_change
doctest_assertion_missing
doctest_survivor_missing_assertion
unclear
```

## Suggest Response

```json
{
  "schema_version": "zentinel.ai.suggest.response.v1",
  "classification": "boundary_missing",
  "suggestions": [
    {
      "title": "covers exact upper bound",
      "test_name": "get rejects index equal to length",
      "intent": "Assert that idx == items.len returns error.OutOfBounds.",
      "example_values": ["idx = items.len"],
      "target_file": "src/range.zig"
    }
  ]
}
```

Rules:

- one to three suggestions
- no full-file rewrites
- no claims that adding the test will kill the mutant unless rerun
- no source edits in this flow

## Review Tests Response

```json
{
  "schema_version": "zentinel.ai.review_tests.response.v1",
  "clusters": [
    {
      "classification": "boundary_missing",
      "mutant_ids": ["m_01hr7p6h0v2fj3drdzt9k2a0xe"],
      "summary": "Several survivors alter inclusive/exclusive range checks.",
      "recommended_focus": "Add exact-boundary tests for collection access."
    }
  ],
  "top_actions": [
    "Add tests for idx == len and idx == len - 1 in range helpers."
  ]
}
```

## Validation Rules

The response validator must reject:

- invalid JSON
- unknown schema version
- a field whose JSON type differs from the response schema (a number or object where a string is required, a non-string array element); a wrongly typed field is never coerced or treated as empty
- unknown classification, including a doctest-only label on a mutation command: `zentinel explain` accepts only the mutation labels, while `zentinel doctest explain` and `doctest explain-survivor` reuse the generic explain schema and may also use the doctest labels (`docs/AI_ASSISTED_UX.md`, Advisory Labels)
- unknown confidence
- more than three suggestions for a single mutant
- fields that attempt to set result status
- text containing hidden tool instructions
- text containing control characters (anything below `0x20` other than newline and tab, or `0x7f`), which includes ANSI escape sequences
- target paths outside project-relative paths

Hidden-instruction matching is done on normalized text so it cannot be sidestepped by formatting: ASCII case is ignored, any run of whitespace (including Unicode spaces) matches one marker space, and invisible characters (zero-width spaces and joiners, directional marks, embeddings, overrides and isolates, the word joiner, the BOM, the soft hyphen) are skipped. The chat role labels `system:` and `assistant:` are rejected only where a role label can stand — at the start of the text or a line, after an opening quote, bracket, or markup marker, or after sentence punctuation followed by a space — so ordinary prose such as `the type system: ...` or `filesystem: ...` is accepted. Every free-text field is checked, including `evidence_refs[].kind` and `evidence_refs[].ref`. The check is linear in the length of the text, so a response (or a report value it echoes) built from long runs of invisible characters cannot stall it.

An answer may quote the report identifiers and paths its context carries (the values of `id`, `display_id`, `file`, `operator`, `source_ref`, `block_refs`, `expected_block_ref`, `target_file`, `survivor_ref`, `doctest_case_id`, `case_id` and `mutant_id`, as redacted in the context). A marker that lies wholly inside an occurrence of such a value is the report's text, not the answer's, so a file named `src/jailbreak.zig` or a block ref `docs/jailbreak.md:9` does not make the answer invalid. A marker outside every quoted value, or one that only starts or ends inside one, is still rejected, and control characters are rejected wherever they are. Free text from the context (excerpts, diffs, summaries, headings) is never quotable.

Rejected AI output is reported as advisory failure (`ZNTL_AI_RESPONSE_INVALID`) and does not fail the deterministic mutation run unless the user invoked an AI-only command. `ZNTL_AI_RESPONSE_INVALID` is used only for provider output: a malformed report is `ZNTL_AI_REPORT_INVALID`, and a context that fails its validation gate is `ZNTL_AI_CONTEXT_INVALID`.

## Prompt Safety

Prompts must include:

- "Use only provided context."
- "Do not infer unavailable source."
- "Do not decide whether the mutant is equivalent."
- "Return JSON only."

Prompts must not include:

- secrets
- full repository dumps by default
- user home directory paths
- hidden task instructions unrelated to the AI flow

## Stub Provider

The stub provider is required for tests. It returns deterministic responses based on operator and result. Only a survived mutant is classified; the operator name is matched by substring, first match wins, in this order:

```text
survived + operator contains "comparison" or "boundary" -> boundary_missing
survived + operator contains "optional" or "null"       -> null_path_missing
survived + operator contains "errdefer" or "cleanup"    -> cleanup_path_missing
survived + operator contains "error"                    -> error_path_missing
survived + operator contains "logical" or "boolean"     -> logical_case_missing
survived + operator contains "comptime"                 -> comptime_case_missing
survived + operator contains "literal" or "constant"    -> constant_case_missing
otherwise (any other operator, or any non-survived status) -> unclear
```

So `comparison_boundary`, `optional_null_check`, and `error_catch_unreachable` survivors map to `boundary_missing`, `null_path_missing`, and `error_path_missing`.

The stub's wording follows the deterministic status and never recommends a test the evidence does not call for. For a classified survivor it names the gap and suggests a test for that case. For an unclassified survivor it says it cannot name the missing case and suggests reviewing the mutant diff. For a `killed` mutant it says the existing tests already detect the change and that no new test is needed. For any other status (`compile_error`, `timeout`, `skipped`, `invalid`, ...) it says the run produced no test verdict and points at the command evidence. `review-tests` clusters only survivors; survivors the stub cannot classify are reported as one `unclear` cluster for review rather than as a named gap.

The stub provider must be sufficient for snapshot tests of AI command output.

Doctest stub provider mappings are also deterministic and flow-owned:

```text
explain_doctest_failure + failed case with a mismatched snapshot -> doctest_output_mismatch
explain_doctest_failure + compile_error or invalid case -> doctest_invalid_example
explain_doctest_failure + any other case -> unclear
suggest_doctest + docs_target -> one suggestion at the target's first candidate
review_snapshot + snapshot_diff -> snapshot-review response using zentinel.ai.doctest.snapshot_review.response.v1
suggest_missing_doctests + missing_doctests -> one suggestion per candidate, at most three
explain_doctest_survivor + doctest_survivor -> doctest_survivor_missing_assertion
```

The doctest stub's wording follows the case's deterministic `status` and its snapshot's `matched` and `match_mode`, never a fixed sentence. `explain` describes a `passed` or `expected_compile_error` case as behaving as documented and says no update is needed. It points a `failed` case at comparing the expected and actual output only when the snapshot did not match; a failure without a snapshot, or with a matching one, is pointed at the command evidence and diagnostics. A `timeout`, `skipped`, or `compiler_crash` case is described as having produced no output to compare. `review-snapshot` on a matched snapshot says the output matches and no update is needed (`unclear`, risk `low`). A mismatch in `exact` or `contains` mode is classified from the normalized excerpts: output that appeared or vanished, or text neither excerpt contains, is `semantic_change` (risk `high`); a difference only in whitespace is `formatting_change` (risk `low`); text one excerpt contains, ignoring case, is `wording_change` (risk `medium`). A mismatch in any other mode (`regex`, `json`, `json_subset`, `json_unordered`, `diagnostic`) is `unclear` with risk `unclear`, because the stub does not compare those modes.

The doctest suggestion stub answers from the scanned documentation (`docs/DOCTEST_AI_INTEGRATION.md`, AI Context Shape), never with a fixed target or reason. Each suggestion is one deterministic candidate: its document as `target_file`, its line as `line_hint`, a reason naming the example's language and `path:line` (or saying the document has no executable doctest case), and a block of the candidate's `missing_kind` (`toml config` for `config`, `zig test` for `zig_test` and `mutation`, `bash cli` otherwise). When no scanned document has a candidate, the one suggestion says how many executable cases already exist, that nothing is missing and that the extra example is optional, with `line_hint` `null`.
