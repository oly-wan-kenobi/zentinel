# Doctest Architecture

zentinel doctests turn documentation into executable specifications. They validate examples, CLI snippets, config snippets, report schemas, and eventually mutation-aware documentation examples.

The doctest subsystem is deterministic core behavior. AI may help suggest or explain doctests, but AI must never decide whether a doctest passed.

## Goals

- Validate documentation examples with real Zig/compiler behavior.
- Keep docs and implementation contracts synchronized.
- Give AI agents executable documentation conventions.
- Provide snapshot-friendly output for CLI, JSON, and text examples.
- Prepare for mutation-aware doctests through `zentinel doctest --mutate`.

## Non-Goals

- Replacing `zig test`.
- Executing arbitrary shell tutorials without explicit `bash cli` blocks.
- Inferring expected behavior from prose.
- Using AI as a doctest oracle.
- Supporting nondeterministic examples by default.

## System Overview

```text
Markdown docs
  -> doctest extractor
  -> block parser
  -> case planner
  -> temporary workspace generator
  -> Zig/CLI/config/report executor
  -> normalizer
  -> matcher
  -> deterministic report
  -> optional AI advisory explanation
```

Doctests are not separate from zentinel's architecture. They use the same config, runner, reporting, cache, and AI boundary principles as mutation testing.

The Markdown input is one document (`--file`) or, when none is named, the default documentation set defined in `docs/DOCTEST_POLICY.md` ("Required Docs"). Each document is parsed and planned on its own; the cases of all selected documents are executed in one run and reported in one report, ordered by file and line.

```mermaid
flowchart TD
    A["Markdown Files"] --> B["Doctest Extractor"]
    B --> C["Block Parser"]
    C --> D["Doctest Case Planner"]
    D --> E["Temp Workspace Generator"]
    E --> F["Execution Engine"]
    F --> G["Normalizer"]
    G --> H["Matcher"]
    H --> I["Doctest Report"]
    I --> J["Mutation-Aware Doctest Engine (future)"]
    I --> K["AI Advisory Layer (optional)"]
```

## Module Placement

```text
zentinel
├─ CLI
│  └─ doctest command
├─ Docs / Doctest
│  ├─ extractor
│  ├─ block parser
│  ├─ case planner
│  ├─ workspace generator
│  ├─ normalizer
│  └─ matcher
├─ Runner
├─ Reporting
├─ Cache
├─ Mutation Engine
└─ AI Assistance Layer
```

Doctest modules may depend on:

- config
- runner
- report
- cache
- source/path normalization utilities

Doctest modules must not depend on:

- AI providers for pass/fail behavior
- experimental ZIR backends
- mutation execution unless `--mutate` is explicitly enabled

## Extraction Pipeline

1. Discover documentation files.
2. Read files as UTF-8.
3. Extract fenced code blocks with source location metadata.
4. Classify blocks by language and tag.
5. Group related blocks into doctest cases.
6. Validate each case has enough information to execute or match.
7. Produce a deterministic case list sorted by file path, block start line, and durable case ID.

A block or group that fails step 4, 5 or 6 is not dropped: extraction returns it as an invalid case with its location, a `ZNTL_DOCTEST_*` code and a message, and the command reports it as a `status = "invalid"` entry and exits `1`.

Extraction metadata:

```json
{
  "file": "docs/CLI_SPEC.md",
  "block_index": 3,
  "line_start": 47,
  "line_end": 52,
  "fence": "bash cli",
  "id": "dt_01hr7p6h0v2fj3drdzt9k2a0xe",
  "anchor_line": 47,
  "source_ref": "docs/CLI_SPEC.md:47:help-output",
  "block_refs": ["docs/CLI_SPEC.md:47:help-output", "docs/CLI_SPEC.md:54:help-output"]
}
```

`source_ref` is a case-level anchor, not a per-block identity. It always points at the first executable or producer block in the grouped case. Secondary expectation blocks are retained in `block_refs` for diagnostics and report display, but CLI source-ref selectors resolve only against the anchor line so expectation-line selectors cannot silently choose a producer. Examples use illustrative line numbers; executable fixtures must derive source refs from current extraction metadata rather than copying example line numbers.

## Parsing Strategy

Doctest parsing is Markdown-fence aware, not a full Markdown renderer.

Rules:

- Supported doctest fences use exactly three or four backticks.
- the opening fence info string is split into language plus tags
- a fence opens only at the start of a line (after optional indentation) and its info string contains no backtick, so an inline code span is never a fence
- indentation outside fences is ignored; the indentation of the opening fence is removed from each content line. A fence that starts a list item's line takes the item's content indentation (marker plus spaces) as its indentation
- apart from that de-indentation, fenced content is preserved exactly before normalization
- `~~~` fences are code fences but never doctests; fences inside blockquotes are not supported; fences inside HTML comments are ignored
- malformed fences (unterminated, mismatched fence length, unsupported tags or tag combinations, a doctest-tagged `~~~` or blockquoted fence, an info-less stray fence that would hide a doctest fence) are reported as invalid doctest cases

The parser must preserve:

- project-relative documentation path
- block line numbers
- raw info string
- raw content
- normalized language
- normalized tag set

## Case Planning

Blocks become cases through deterministic grouping.

Standalone executable blocks:

- `zig test`
- `zig compile_fail`
- `bash cli`

Paired expectation blocks:

- `zig compile_fail` followed by `text output` or `diagnostic expected`
- `zig test` followed by `text output`
- `bash cli` followed by `text output`
- command block followed by `json expected`
- `toml config_fail` followed by `text output` or `diagnostic expected`

`zig` followed by `text output` is invalid because plain compile-pass snippets have no stable stdout/stderr contract. `toml config` followed by an expectation block is invalid because a valid config produces no output. A mutation pair followed by an expectation block is invalid because the pair is its own expectation.

Mutation-spec blocks:

- `zig before` followed by `zig after`
- `zentinel doctest --mutate` validates these through mutator behavior; a normal run reports them `skipped`

Grouping rules:

1. A producer block with an explicit case label starts that label; an expectation block with a label joins the preceding producer that carries it, wherever it is in the file. A label no producer carries is an extraction error, and so is one whose producer is itself invalid; the diagnostic says which of the two it is.
2. Without a label, an executable block may consume immediately following expectation blocks.
3. A Markdown heading (ATX or setext) ends implicit grouping, and so does any other fenced block. An expectation block is never attached across a heading.
4. Ambiguous grouping is an extraction error.
5. Duplicate unlabeled cases in one file with the same case kind, normalized grouping metadata, and grouped-block content hash are an extraction error. Add explicit labels to distinguish intentionally repeated examples. Duplicate labels in one file are an extraction error too, counting producers that are invalid for another reason.

Every extraction error is reported as an invalid case (see "Extraction Pipeline").

## Execution Strategy

Doctest execution uses deterministic case types.

| Case type | Execution |
| --- | --- |
| Zig compile-pass | Write snippet plus a generated block that forces analysis of every top-level declaration, and run `zig test` on it. |
| Zig test | Write snippet into temp Zig file and run `zig test`. |
| Zig compile-fail | Compile snippet (same generated block, `zig test --test-no-exec`) and require a compiler error, matching expected diagnostics when provided. |
| CLI | Run the zentinel command, using the running binary, in a temp workspace that is a copy of the project. |
| Config | Parse/validate config with zentinel config module. |
| JSON expected | Compare normalized JSON from preceding command or report producer. |
| Text output | Compare normalized text from preceding command. |
| Mutation pair | `--mutate` only: the `after` block must be what one stable mutator produces from the `before` block. |

Expectations are compared against the complete captured output. The 4096-byte excerpts in the report are evidence, not the comparison input.

Execution must be serial first. Parallel doctest execution is allowed later only when report ordering remains deterministic.

## Temporary Workspace Generation

Each executable doctest runs in an isolated workspace.

Workspace layout:

```text
.zig-cache/zentinel/doctest/
└─ <run-id>/
   ├─ <case-hash>/            Zig case
   │  └─ src/
   │     └─ doctest.zig
   └─ <case-hash>/            CLI case
      └─ <copy of the project tree>
```

Rules:

- every run works under its own `<run-id>` directory, so concurrent runs in one project never share or delete each other's workspaces
- workspace name is derived from durable case ID, block content hash, Zig version, and doctest engine version
- a Zig case's command runs with the workspace as its working directory, so its recorded `argv` and its diagnostics use the stable path `src/doctest.zig`
- a CLI case's workspace is a copy of the project tree without `.zig-cache`, `zig-out` and `.git`; the command runs at its root
- original repository files are never modified: a CLI example that writes (for instance `zentinel init --force`) writes to its copy, and a CLI example with a path argument that would leave the copy (absolute, drive-prefixed, or with a `..` segment, such as `--root ../../..`) is rejected before it runs
- a workspace is removed as soon as its case has run, and the run removes its `<run-id>` directory when it ends; it never removes the shared `.zig-cache/zentinel/doctest/` parent or another run's directory. A run that is interrupted or killed leaves its directory behind, and the next `zentinel doctest` run removes it: each run holds an exclusive file lock beside its directory (`<run-id>.lock`), as `run` does for its workspaces (`docs/SANDBOX_SECURITY.md`), so only the directory of a run that has ended is removed, never one in use.
- generated workspaces are safe to delete
- absolute paths are normalized out of snapshots: the workspace path becomes `<workspace>` for a Zig case and `<project>` for a CLI case
- symlink escape rules from `docs/SANDBOX_SECURITY.md` apply to creation and to cleanup: a workspace path that leaves the project root through a symlink is neither written nor deleted, and the case is `invalid` with `ZNTL_DOCTEST_WORKSPACE_FAILED`
- every process a doctest spawns runs with the minimal command environment plus `ZENTINEL_DOCTEST_ACTIVE`, which makes a nested `zentinel doctest` refuse to start; the minimal environment keeps the marker whenever zentinel has it, so it also reaches the test commands of a `zentinel run` started from a CLI doctest

## Zig Compiler Integration

Default Zig commands:

```bash
zig test src/doctest.zig
zig build test
zig build-exe src/doctest.zig
```

Doctest cases may choose the command through block type, not arbitrary prose.

Rules:

- pinned Zig `0.17.1` only
- compiler output is captured and bounded
- compile failures are expected only for `zig compile_fail`
- optimization mode defaults to `Debug`
- other modes are explicit future extensions

## Snapshot Strategy

Doctest snapshots normalize:

- absolute paths
- temp workspace names
- run ids, panic thread ids, the test runner's seed, and stack-frame addresses
- durations
- Zig cache paths
- line endings
- color output
- JSON object key order where supported

Snapshot match modes:

| Mode | Meaning |
| --- | --- |
| exact | normalized output must match exactly |
| contains | normalized output must contain expected lines in order |
| regex | normalized text output must match the documented regular expression (syntax and anchoring: DOCTEST_BLOCK_FORMATS.md `text output`) |
| json | normalized JSON semantic comparison |
| json_subset | the expected object may omit keys of the actual object; an expected array must match the leading elements of the actual array |
| json_unordered | normalized JSON arrays or object entries may match without source-order significance where the block format permits it |
| diagnostic | compiler diagnostic comparison with normalized paths/lines |

Default:

```text
exact for text output
json for json expected
diagnostic for compile_fail diagnostics
```

## Deterministic Guarantees

Doctest runs must be reproducible for the same:

- repository content
- docs content
- Zig version
- zentinel version
- config
- command
- environment policy

Deterministic surfaces:

- case IDs
- case ordering
- workspace hash
- report ordering
- normalized output
- snapshot matching
- cache keys

## Caching Opportunities

Cache keys include:

- doctest engine version
- doc file path
- block line range
- block content hash
- grouped expectation hash
- Zig version
- command kind
- config hash

Cache entries may store:

- extraction results
- planned cases
- generated workspace metadata
- execution result
- normalized output

Cache entries must not store:

- AI advisory output as pass/fail evidence
- results from unsupported Zig versions
- outputs with unredacted secrets

## Future Mutation Integration

`zentinel doctest --mutate`:

1. Runs normal doctests, reports them, and exits `1` if one fails or is invalid.
2. Selects the `zig test` cases that passed, and validates `zig before`/`zig after` pairs.
3. Generates mutants for the selected snippets.
4. Executes the doctest assertions against each mutant, in its own generated workspace under the run directory, then matches a passing mutant's output against the case's expectation blocks with the ordinary matcher; a mismatch kills the mutant.
5. Reports killed/survived doctest mutants next to the ordinary entries.

The mutation-aware path must use the shared `Mutant` model and normal result semantics. It must not create a separate mutation truth system.

```mermaid
flowchart LR
    A["Doctest Case"] --> B["Normal Execution"]
    B --> C{"Passed?"}
    C -- "no" --> D["Report doctest failure"]
    C -- "yes" --> E["Generate Mutants"]
    E --> F["Run Doctest Assertions"]
    F --> G["Doctest Mutation Report"]
```
