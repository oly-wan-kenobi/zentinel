# Doctest Policy

Doctests are executable documentation contracts.

## Mandatory Points

Doctests become mandatory when:

- `zentinel doctest` normal execution exists
- public CLI docs change
- public config docs change
- public report examples change
- AI prompt or response examples change
- stable mutator transformations are documented

Mutation-aware doctests become mandatory when `zentinel doctest --mutate` is stabilized for the relevant scope.

## Required Docs

These docs require doctests after support exists:

- `docs/CLI_SPEC.md`
- `docs/CONFIG_SPEC.md`
- `docs/REPORT_FORMAT.md`
- `docs/MUTATOR_SPEC.md`
- `docs/AI_CONTEXT_SCHEMA.md`
- `docs/AI_PROMPT_CONTRACTS.md`
- `docs/DOCTEST_AI_INTEGRATION.md`
- `docs/DOCTEST_SPEC.md`

This list is the default documentation set: a bare `zentinel doctest` validates every one of these documents that exists in the project, in one report. A test keeps the list built into the binary identical to this section.

## Authoring Rules

Anyone adding public examples must:

- use supported block formats
- keep examples deterministic
- include expected output when behavior matters
- avoid hidden setup in prose
- update doctests in the same change as public behavior changes

## Verification

Verification runs:

```bash
zentinel doctest
zentinel doctest --file <changed-doc>
```

`zentinel doctest` covers the required docs above. `--file` selects one document, and is how a changed document outside that list is verified.

When mutation-aware doctests apply:

```bash
zentinel doctest --mutate --file <changed-doc>
```

`--mutate` takes one document (`--file` is required). It runs that document's doctests normally first, so a failing or invalid example fails the mutation-aware run as well; it is also the run that validates `zig before` / `zig after` mutation examples.

Doctest failures block completion unless the change is explicitly updating expected docs and the new deterministic output is reviewed.

## Block Formats and Spec

Doctest cases use the block formats in `docs/DOCTEST_BLOCK_FORMATS.md` and the case kinds, identity, and report shape in `docs/DOCTEST_SPEC.md`. The canonical `case.kind` values are `zig_compile_pass`, `zig_test`, `zig_compile_fail`, `cli`, `config`, `config_fail`, and `mutation`; expectation blocks (`text output`, `json expected`, `diagnostic expected`) are snapshot evidence on the producer case, not standalone kinds.

## Snapshot Update Rules

- Snapshot updates are never automatic in a default `zentinel doctest` run.
- A changed expected block (`snapshot` status `updated`) requires recorded approval: the semantic diff is recorded and reviewed before the evidence is accepted.
- A `mismatch` snapshot is a failing case and blocks completion.

## Doctest Evidence

Doctest evidence is recorded as a machine-readable report using the durable `zentinel.doctest.report.v1` JSON Schema from `docs/DOCTEST_SPEC.md`. A failing doctest case or an unreviewed snapshot update blocks acceptance of the change that introduced it.

## Public Docs Coverage

A bare `zentinel doctest` run reads every required doc. Four of them carry executable examples today: `docs/CLI_SPEC.md` (CLI), `docs/CONFIG_SPEC.md` (config), `docs/REPORT_FORMAT.md` (report JSON; skipped on Windows, where the example exceeds the path-length limit), and `docs/DOCTEST_AI_INTEGRATION.md` (doctest AI JSON). `docs/MUTATOR_SPEC.md` carries `zig before` / `zig after` mutation examples, which a normal run reports as `skipped` and `zentinel doctest --mutate --file docs/MUTATOR_SPEC.md` validates against the stable mutators. `docs/AI_CONTEXT_SCHEMA.md`, `docs/AI_PROMPT_CONTRACTS.md`, and `docs/DOCTEST_SPEC.md` contain only illustrative fences and contribute no cases yet; an example added to one of them is picked up without further configuration.

JSON examples are validated as supported subsets (`json expected subset`) rather than full schema validation, so the documented `schema_version` and key fields cannot silently drift. Coverage fixtures live under `test/fixtures/doctest/public_docs/`, so public-docs executability is auditable from the recorded doctest report. The repository's own documents are additionally run through the built binary by the test suite: the bare default set, and every other document under `docs/` through `--file`.
