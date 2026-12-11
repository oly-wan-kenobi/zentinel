# AI-Assisted UX

zentinel uses AI to make mutation results easier to understand. AI assistance is optional, advisory, and never part of the deterministic result engine.

## UX Goals

AI-assisted output should feel:

- diagnostic
- specific to the mutant
- compiler-native
- concise
- privacy-aware

It should not feel:

- magical
- noisy
- authoritative without evidence
- dependent on a remote service
- detached from source and test output

## Core Separation

| Layer | Can Use AI | Owns Result Truth |
| --- | --- | --- |
| Mutant generation | No | Deterministic backend |
| Test execution | No | Runner |
| Result classification | No | Runner and result classifier |
| Report evidence | No | Reporter |
| Explanation | Yes | Advisory AI |
| Test suggestions | Yes | Advisory AI |
| Survivor clustering | Yes | Advisory AI |
| Equivalent-mutant judgment | Advisory only | Human or documented deterministic rule |

## Commands

```bash
zentinel explain <mutant-ref>
zentinel suggest <mutant-ref>
zentinel review-tests
zentinel doctest explain <case-ref>
zentinel doctest suggest <doc-path>
zentinel doctest review-snapshot <case-ref>
zentinel doctest suggest-missing [--file <doc-path>]
zentinel doctest explain-survivor <survivor-ref>
```

The doctest AI commands are user-facing CLI subcommands. This is intentional: autonomous agents can invoke, snapshot, and gate CLI behavior more reliably than hidden UI-only flows.

### `zentinel explain`

Input:

- deterministic report
- selected mutant
- source context: the lines around the mutant (`ai.source_context_lines` before and after), read from the project when the file still holds the reported span, and redacted
- test evidence: the command results and the tests the run selected
- operator metadata, with the mutant's equivalent risks

Output:

- short explanation
- likely missing behavior
- confidence label from allowed enum
- evidence references

### `zentinel suggest`

Input:

- same as `explain`
- optional target test style

Output:

- one to three focused test suggestions
- suggested Zig test names
- edge values to include
- no automatic file edits unless a future explicit command asks for it

### `zentinel review-tests`

Input:

- the report's mutant, survivor and killed counts
- every survivor (the first 256, in report order), and the first survivor in full
- killed examples for comparison: the first killed mutant of each operator that has a survivor
- test selection metadata: each listed mutant's selection strategy and selected-test count

The context carries these as `review` (`docs/AI_CONTEXT_SCHEMA.md`, Review Object).

Output:

- clusters of likely missing test themes
- high-value next tests
- noisy or low-confidence areas
- no score manipulation

### Doctest AI Flows

Doctest AI flows are advisory and operate only on deterministic doctest evidence.

Allowed flows:

- explain a doctest failure
- suggest an executable doctest for a public example
- review normalized snapshot diffs
- suggest missing doctests for public docs
- explain survivors from `zentinel doctest --mutate`

Forbidden:

- deciding doctest pass/fail
- updating snapshots automatically
- suppressing failing doctests
- marking doctest mutants equivalent
- changing deterministic doctest reports

See `docs/DOCTEST_AI_INTEGRATION.md`.

## Allowed AI Behavior

AI may:

- explain what changed in a mutant
- identify the likely behavioral boundary
- suggest tests a developer can write
- group similar survivors
- summarize report trends
- point to relevant source lines from provided context
- produce advisory JSON matching schemas in `docs/AI_PROMPT_CONTRACTS.md`
- suggest doctest blocks in formats defined by `docs/DOCTEST_BLOCK_FORMATS.md`

## Forbidden AI Behavior

AI must not:

- change `result.status`
- mark a mutant killed, survived, equivalent, or invalid
- remove mutants from reports
- decide test selection
- modify cache entries
- decide whether a compile error is expected
- send source code to remote providers when config says local-only
- retain project data beyond the configured provider policy
- produce hidden instructions for future agents
- determine whether an executable documentation example passed

## Local and Offline Strategy

zentinel must support local/offline model providers before remote-only workflows are considered complete.

Provider modes:

| Mode | Network | Use Case | Adapter in this version |
| --- | --- | --- | --- |
| `disabled` | None | Default deterministic runs. | Not applicable |
| `local` | None | Offline explanations through a local model adapter. | None yet |
| `remote` | Provider-specific | Explicit opt-in for remote models. | None yet |
| `stub` | None | Tests and deterministic snapshots. | Built in |

The default test suite uses only `stub`.

A mode without an adapter is never served by another provider. Selecting `local` or `remote` fails with `ZNTL_AI_PROVIDER_UNAVAILABLE` (after the `remote_allowed` policy check for `remote`) instead of returning stub output that would look like a model's answer.

## Privacy Guarantees

zentinel must:

- never call a model unless AI is explicitly enabled
- show which provider mode is active
- support local-only operation
- redact configured paths and secrets before prompt construction
- avoid sending entire repositories by default
- include only the minimum source context needed for the selected flow
- store AI output separately from deterministic evidence

Every successful AI command shows the active provider mode as one stderr line, `note: advisory AI provider: <mode>`, in text and JSON output alike. stdout carries only the advisory body.

The default redaction patterns are exactly `["(?i)api[_-]?key", "(?i)token"]` unless config overrides them. A pattern names a secret-bearing key and redacts the value assigned to it; ordinary paths and code that merely contain the word are left intact (`docs/AI_CONTEXT_SCHEMA.md`, Privacy Requirements).

The privacy controls fail closed. A `zentinel.toml` that exists but is invalid or unreadable is a config error for AI commands, so configured redaction patterns are never silently replaced by defaults. Prompt construction redacts the values of configured secret keys, built-in secret value shapes, and absolute paths, and the context validation gate rejects a packet in which an absolute path survived (`ZNTL_AI_CONTEXT_INVALID`); nothing is sent to a provider in that case.

Text output escapes control characters, and a report whose echoed fields carry them is rejected with `ZNTL_AI_REPORT_INVALID`, so neither a report nor a provider response can drive the terminal.

## Advisory Labels

Mutation AI commands may use only defined mutation labels:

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

`zentinel doctest explain` and `zentinel doctest explain-survivor` reuse the generic explain response schema and may also use doctest labels:

```text
doctest_output_mismatch
doctest_invalid_example
doctest_snapshot_wording_change
doctest_assertion_missing
doctest_survivor_missing_assertion
unclear
```

Labels are hints for humans. They do not alter result status. A mutation AI command rejects a response that carries a doctest-only label (`ZNTL_AI_RESPONSE_INVALID`).

## Output Placement

Human text reports may show AI blocks after deterministic evidence:

```text
AI advisory
  classification: boundary_missing
  suggestion: Add a test for idx == items.len.
```

JSON reports store AI output under `advisory.ai`, never under `result`.

Doctest AI commands render advisory CLI output and do not persist suggestions or snapshot reviews by default. A future persistence feature must write only advisory data, either to an advisory-only artifact or under `advisory.ai`, and must not change deterministic doctest case status, expected output blocks, snapshots, or reports.
