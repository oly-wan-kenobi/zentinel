# Invariants

This document is the authoritative list of properties that must hold across zentinel's deterministic core, reports, and AI boundaries.

## How This Document Works

Invariant numbers are stable and never reused. If an invariant is retired, mark it `[retired]` and leave its number in place.

Every invariant has:

- a stable number
- a single declarative statement
- a rationale
- a status
- an enforcement mechanism
- a failure mode

Statuses:

- `planned`: the invariant is intended but not yet mechanically checked.
- `documented`: the invariant is captured in specs and task requirements.
- `tested`: tests or fixtures exercise the invariant.
- `enforced`: the validator, schema, build, type system, or CI blocks violations.

When code, tests, or docs cite an invariant, use the exact number, for example:

```zig
// I-003: reports use canonical mutant order.
```

## Deterministic Core

**I-001.** A mutant result is determined only by deterministic command evidence.
- *Rationale.* Kill, survive, compile-error, compiler-crash, timeout, and invalid status must be reproducible and auditable.
- *Status.* documented.
- *Enforcement.* `docs/ARCHITECTURE.md`, `docs/MUTATOR_SPEC.md`, and runner tests.
- *Failure mode.* AI or heuristics override actual test evidence, making reports untrustworthy.

**I-002.** The same repository content, config, Zig version, backend, safety mode, and command produce the same candidate set and stable mutant IDs.
- *Rationale.* Reports, cache keys, and dogfood comparisons depend on reproducibility.
- *Status.* documented.
- *Enforcement.* Candidate-ordering and cache-key tests in future tasks.
- *Failure mode.* Repeated runs cannot be compared and cache entries become unsafe.

**I-003.** Reports sort mutants by canonical order before assigning display IDs and summary counts.
- *Rationale.* Parallelism and filesystem traversal must not change report meaning.
- *Status.* documented.
- *Enforcement.* Report snapshot and property tests.
- *Failure mode.* A run with the same inputs produces different display IDs or JSON ordering.

**I-004.** Advisory AI never writes or changes deterministic result fields.
- *Rationale.* AI output is optional, provider-dependent, and not a correctness oracle.
- *Status.* documented.
- *Enforcement.* AI schema tests and report contract tests.
- *Failure mode.* Remote text changes whether a mutant is killed, survived, skipped, or invalid.

**I-005.** AST is the stable default backend; ZIR is experimental opt-in backends.
- *Rationale.* Stable behavior must not depend on compiler-internal surfaces until source mapping and version coupling are proven.
- *Status.* documented.
- *Enforcement.* Config validation tests and backend selection tests.
- *Failure mode.* Default runs become version-fragile or emit unstable source spans.

**I-006.** zentinel supports exactly Zig `0.17.1` for this zentinel version.
- *Rationale.* Supporting multiple Zig versions multiplies parser, semantic, and fixture ambiguity; pinning one version keeps autonomous implementation reproducible.
- *Status.* documented.
- *Enforcement.* Zig version validation tests and ADR-0007.
- *Failure mode.* Agents implement compatibility branches that are not tested or documented.

**I-022.** Deterministic core modules do not import side-effect or advisory adapters.
- *Rationale.* Mutation semantics, stable IDs, source mapping, classification, and canonical ordering must stay independent of process execution, filesystem state, report rendering, and AI provider behavior.
- *Status.* enforced for source files with layer declarations once `src/` exists.
- *Enforcement.* ADR-0008 and the layer rules in `docs/INTERNAL_API_CONTRACTS.md`.
- *Failure mode.* Boundary adapters acquire domain authority, making deterministic behavior harder to audit and easier for agents to change accidentally.

## Mutation and Sandbox

**I-007.** zentinel never permanently mutates the user's working tree during a run.
- *Rationale.* Mutation testing must be reversible and safe in developer and CI workspaces.
- *Status.* documented.
- *Enforcement.* Sandbox tests and dogfood runs.
- *Failure mode.* A failed run leaves source files changed.

**I-008.** Applying a mutant validates that the source at the recorded span exactly matches the mutant's `original` text.
- *Rationale.* A stale span or changed file must not receive a wrong patch.
- *Status.* documented.
- *Enforcement.* Patch sandbox tests.
- *Failure mode.* zentinel tests a mutation different from the reported mutant.

**I-009.** Zig `test` declaration bodies are excluded from normal mutation targets by default.
- *Rationale.* Mutating tests measures test fragility instead of production behavior.
- *Status.* documented.
- *Enforcement.* AST traversal fixture tests.
- *Failure mode.* Reports include mutants whose survival says nothing about protected production behavior.

**I-010.** `compile_error` is a normal deterministic result for syntactically valid mutants that fail Zig compilation.
- *Rationale.* Some meaningful Zig mutations expose type, comptime, or safety-mode boundaries by not compiling.
- *Status.* documented.
- *Enforcement.* Runner classification tests.
- *Failure mode.* Valid candidates are mislabeled as zentinel bugs.

**I-011.** `invalid` is reserved for zentinel contract violations, malformed patches, or out-of-range spans.
- *Rationale.* Invalid mutants are tool defects and must not be mixed with normal compile errors.
- *Status.* documented.
- *Enforcement.* Mutator contract tests and sandbox tests.
- *Failure mode.* Tool bugs are hidden inside ordinary mutation outcomes.

**I-021.** `compiler_crash` is reserved for abnormal Zig compiler termination while compiling a syntactically valid mutant.
- *Rationale.* Compiler panics and crashes are neither normal type-checking failures nor zentinel patch defects, and they need separate evidence for triage.
- *Status.* documented.
- *Enforcement.* Runner classification tests.
- *Failure mode.* Compiler defects are hidden as `compile_error`, or zentinel tool defects are hidden as compiler crashes.

**I-012.** Test selection may reduce execution cost, but it must never hide an executed mutant from the final report.
- *Rationale.* The report is the audit trail for every generated and filtered candidate.
- *Status.* documented.
- *Enforcement.* Test-selection and report tests.
- *Failure mode.* Survivors disappear because a selection strategy skipped them silently.

## Reports, Cache, and Schemas

**I-013.** Cache keys include every deterministic input that can affect candidates, selected tests, execution, or report output. For what a test can read in its workspace, the key is the digest of the run's snapshot of the project, from which every workspace of the run is copied in one walk with one exclusion list, plus everything readable through each `project.workspace_siblings` link except `.git` and `.zig-cache` directories; a run whose siblings changed before it ended stores no results (docs/PERFORMANCE_STRATEGY.md, "What the project hash covers").
- *Rationale.* Reusing stale results is worse than not caching.
- *Status.* documented.
- *Enforcement.* Cache-key property tests.
- *Failure mode.* zentinel reports a result from incompatible source, config, Zig version, backend, safety mode, or command inputs.

**I-014.** Public machine-readable artifacts emit the documented schema version exactly.
- *Rationale.* Agents and integrations need stable parse contracts.
- *Status.* documented, enforced for registry presence.
- *Enforcement.* `docs/SCHEMA_REGISTRY.md` and the JSON schemas under `schemas/`.
- *Failure mode.* A report cannot be safely consumed by future agents.

**I-015.** Snapshot outputs normalize absolute paths, durations, and nondeterministic ordering, exactly as the doctest normalization rules list them (docs/DOCTEST_BLOCK_FORMATS.md, Normalization Rules); any other value that changes between runs, such as a date or timestamp, is matched with a `regex` or `contains` expectation rather than rewritten.
- *Rationale.* Snapshots are tests only if they are stable across machines.
- *Status.* documented.
- *Enforcement.* Snapshot tests and review.
- *Failure mode.* CI or dogfood fails for machine-local reasons.

**I-016.** Doctest case IDs and extraction order are deterministic.
- *Rationale.* Public docs become executable contracts and must not drift by parser traversal order.
- *Status.* documented.
- *Enforcement.* Doctest parser and extraction tests.
- *Failure mode.* Documentation test reports change without doc changes.

## Development Workflow

**I-019.** Behavior changes start with failing evidence before implementation.
- *Rationale.* Tests specify intended behavior; a regression test must fail before the fix that makes it pass.
- *Status.* documented.
- *Enforcement.* Code review.
- *Failure mode.* Implementation and tests encode the same unreviewed mistake.

(I-017, I-018, and I-020 covered a retired internal task-tracking workflow and are intentionally absent; invariant numbers are stable and never reused.)
